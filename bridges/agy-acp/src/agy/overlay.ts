import type { AcpPlanEntry } from "../acp/types.ts";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import type { PersistedSessionPermissions } from "../runtime/settings.ts";
import type { OwnTurnTranscriptWatermark } from "./transcript.ts";

export interface TurnOutcomeRecord {
  status: "completed" | "failed" | "interrupted";
  error?: string | null;
}

export interface PersistedToolMapping {
  rawToolCallId: string;
  itemId: string;
  itemType: "commandExecution" | "fileChange" | "dynamicToolCall";
  fingerprint: string;
  /** 本回合内该工具的启动/调用顺序（非完成顺序），用于同签名工具对齐（B15/C05）。 */
  invocationIndex?: number;
  /** 规范化结果输出指纹，用于逆序完成且缺少原生 toolCallId 时精确区分同签名调用（B15/C05）。 */
  outputFingerprint?: string;
  /** 若该调用在执行期间与同回合其他并发工具重叠则为 true；输出不可区分时避免误绑。 */
  overlappedConcurrent?: boolean;
}

export interface TurnAttemptRecord {
  attemptId: string;
  turnId: string;
  promptText: string;
  /** 规范化完整用户提示词的 SHA-256 摘要，避免长提示词 240 字符截断边界失配（B10 round5）。 */
  promptHash?: string;
  /** 显式标记 promptText 是否因 240 字符预览上限被截断（B10 round5）。 */
  promptTruncated?: boolean;
  /** 持久化客户端用户消息关联 ID，确保成功/失败/中断回合在冷重开后均保留 clientId（B10 round6）。 */
  clientId?: string;
  afterPersistedTurnCount: number;
  status: "inProgress" | "completed" | "failed" | "interrupted";
  error?: string | null;
  /** 若明确确认未落盘（如写用户消息前早失败），为 false；成功落盘为 true；未知（如无 transcript 文件）为 undefined。 */
  persisted?: boolean;
  /** 若结束时确认已落盘到原生 transcript，记录对应的 USER_INPUT step_index 以建立精确身份（B10 round5）。 */
  nativeUserStepIndex?: number;
  /** 尝试开始与结束的毫秒时间戳，用于校验延迟落盘与独立重试（B10 round5）。 */
  startedAtMs?: number;
  completedAtMs?: number;
  /** 仅针对未落盘的失败/中断尝试保存完整快照，以便冷读历史时保留（B10）。 */
  syntheticTurn?: Turn;
  planEntries?: AcpPlanEntry[];
  createdAt: number;
}

interface OverlayEntry {
  customTitle?: string;
  preview?: string;
  createdAt?: number;
  updatedAt?: number;
  cwd?: string;
  archived?: boolean;
  nextTurnOrdinal?: number;
  nextAttemptSeq?: number;
  turnOutcomes?: Record<string, TurnOutcomeRecord>;
  /** 超出活跃窗口后紧凑化归档的历史身份映射与未落盘合成回合，避免历史回放丢失 turnId/clientId 与失败记录。 */
  archivedTurnAttempts?: TurnAttemptRecord[];
  turnAttempts?: TurnAttemptRecord[];
  toolMappings?: Record<string, PersistedToolMapping[]>;
  permissions?: PersistedSessionPermissions;
  /** 最近一次由本适配器正常/中断/失败结束且无外部冲突的 transcript 水印，防止重启或刷新时误判为电脑端运行。 */
  ownTurnWatermark?: OwnTurnTranscriptWatermark;
}

const MAX_TURN_OUTCOMES_PER_SESSION = 200;
const MAX_TURN_ATTEMPTS_PER_SESSION = 200;

function compactHistoricalAttempt(attempt: TurnAttemptRecord): TurnAttemptRecord | undefined {
  // 长期停留在 inProgress 的僵尸尝试不会被历史合并使用，序号已由 nextTurnOrdinal 保护，可直接丢弃。
  if (attempt.status === "inProgress") {
    return undefined;
  }
  const hasPromptHash = Boolean(attempt.promptHash);
  const base: TurnAttemptRecord = {
    attemptId: attempt.attemptId,
    turnId: attempt.turnId,
    promptText: hasPromptHash ? "" : attempt.promptText,
    ...(hasPromptHash ? { promptHash: attempt.promptHash } : {}),
    ...(!hasPromptHash && attempt.promptTruncated !== undefined ? { promptTruncated: attempt.promptTruncated } : {}),
    ...(attempt.clientId ? { clientId: attempt.clientId } : {}),
    afterPersistedTurnCount: attempt.afterPersistedTurnCount,
    status: attempt.status,
    ...(attempt.persisted !== undefined ? { persisted: attempt.persisted } : {}),
    ...(attempt.nativeUserStepIndex !== undefined ? { nativeUserStepIndex: attempt.nativeUserStepIndex } : {}),
    ...(attempt.planEntries ? { planEntries: attempt.planEntries } : {}),
    createdAt: attempt.createdAt,
  };
  if (attempt.status === "completed") {
    return base;
  }
  return {
    ...base,
    ...(attempt.error !== undefined ? { error: attempt.error } : {}),
    ...(attempt.persisted !== true && attempt.startedAtMs !== undefined ? { startedAtMs: attempt.startedAtMs } : {}),
    ...(attempt.persisted !== true && attempt.completedAtMs !== undefined ? { completedAtMs: attempt.completedAtMs } : {}),
    ...(attempt.syntheticTurn ? { syntheticTurn: attempt.syntheticTurn } : {}),
  };
}

function pruneTurnAttempts(
  archivedInput: readonly TurnAttemptRecord[] | undefined,
  active: TurnAttemptRecord[],
): { archived: TurnAttemptRecord[] | undefined; active: TurnAttemptRecord[] } {
  const archived = [...(archivedInput ?? [])];
  while (active.length > MAX_TURN_ATTEMPTS_PER_SESSION) {
    const evicted = active.shift();
    if (!evicted) break;
    const compacted = compactHistoricalAttempt(evicted);
    if (!compacted) continue;
    const existingIdx = archived.findIndex((entry) => entry.attemptId === compacted.attemptId);
    if (existingIdx >= 0) {
      archived[existingIdx] = compacted;
    } else {
      archived.push(compacted);
    }
  }
  return {
    archived: archived.length > 0 ? archived : undefined,
    active,
  };
}

export function parseTurnOrdinal(sessionId: string, turnId: string): number {
  const prefix = `${sessionId}:turn:`;
  if (!turnId.startsWith(prefix)) return 0;
  const raw = turnId.slice(prefix.length);
  if (!/^\d+$/.test(raw)) return 0;
  const parsed = Number(raw);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : 0;
}

function maxRecordedTurnOrdinal(sessionId: string, entry: OverlayEntry | undefined): number {
  if (!entry) return 0;
  let maxOrd = entry.nextTurnOrdinal ?? 0;
  for (const key of Object.keys(entry.turnOutcomes ?? {})) {
    maxOrd = Math.max(maxOrd, parseTurnOrdinal(sessionId, key));
  }
  for (const attempt of entry.archivedTurnAttempts ?? []) {
    maxOrd = Math.max(maxOrd, parseTurnOrdinal(sessionId, attempt.turnId));
  }
  for (const attempt of entry.turnAttempts ?? []) {
    maxOrd = Math.max(maxOrd, parseTurnOrdinal(sessionId, attempt.turnId));
  }
  return maxOrd;
}

interface OverlayData {
  version: 1;
  sessions: Record<string, OverlayEntry>;
}

/**
 * Mimi 本地的轻量元数据覆盖层（存放在 `stateDir/overlay.json`）：
 * - 保存 `thread/name/set` 自定义标题（优先于 `agy` 自动标题）；
 * - 记录首次观测到的 `createdAt` 与首条用户提问 `preview`（ACP `session/list` 只给 `title` 和 `updatedAt`）；
 * - 保存归档标记 `archived`。
 */
function sanitizePersistedWatermark(watermark: OwnTurnTranscriptWatermark): OwnTurnTranscriptWatermark {
  return {
    status: watermark.status,
    completedAtMs: watermark.completedAtMs,
    size: watermark.size,
    mtimeMs: watermark.mtimeMs,
    lastUserStepIndex: watermark.lastUserStepIndex,
    lastStepIndex: watermark.lastStepIndex,
    ...(watermark.persistedAtSettlement !== undefined ? { persistedAtSettlement: watermark.persistedAtSettlement } : {}),
    ...(watermark.expectedPromptText ? { expectedPromptText: watermark.expectedPromptText } : {}),
  };
}

export class AgyOverlay {
  private loaded = false;
  private data: OverlayData = { version: 1, sessions: {} };
  private readonly ephemeralWatermarks = new Map<string, OwnTurnTranscriptWatermark | null>();
  private mutationChain: Promise<void> = Promise.resolve();
  private writeChain: Promise<void> = Promise.resolve();
  private tmpSeq = 0;
  private loading: Promise<void> | undefined;

  constructor(
    private readonly filePath: string,
    private readonly readText: (filePath: string) => Promise<string> = (target) => readFile(target, "utf8"),
  ) {}

  /**
   * 列表、打开会话与回合预留可能同时冷加载。并发调用共享同一次读取：
   * 晚到的旧文件镜像不能覆盖已经确认的回合预留（TLA+ AgyOverlayColdLoad）。
   */
  load(): Promise<void> {
    if (this.loaded) return Promise.resolve();
    this.loading ??= this.readInitial();
    return this.loading;
  }

  private async readInitial(): Promise<void> {
    try {
      const raw = await this.readText(this.filePath);
      const parsed = JSON.parse(raw) as Partial<OverlayData>;
      if (parsed && typeof parsed === "object" && parsed.sessions && typeof parsed.sessions === "object") {
        this.data = { version: 1, sessions: { ...parsed.sessions } };
      }
    } catch {
      // 文件尚未创建或为空时使用空表。
    }
    this.loaded = true;
  }

  get(sessionId: string): OverlayEntry | undefined {
    return this.data.sessions[sessionId];
  }

  isArchived(sessionId: string): boolean {
    return this.data.sessions[sessionId]?.archived === true;
  }

  getTurnOutcome(sessionId: string, turnId: string): TurnOutcomeRecord | undefined {
    return this.data.sessions[sessionId]?.turnOutcomes?.[turnId];
  }

  getTurnAttempts(sessionId: string): TurnAttemptRecord[] {
    const entry = this.data.sessions[sessionId];
    const archived = entry?.archivedTurnAttempts;
    const active = entry?.turnAttempts;
    if (!archived?.length) return active ?? [];
    if (!active?.length) return archived;
    return [...archived, ...active];
  }

  getToolMappings(sessionId: string, turnId: string): PersistedToolMapping[] {
    return this.data.sessions[sessionId]?.toolMappings?.[turnId] ?? [];
  }

  /** 同步写入/清除会话的即时内存水印，消除回合结束到磁盘持久化之间的竞态窗口。 */
  setEphemeralOwnTurnWatermark(sessionId: string, watermark: OwnTurnTranscriptWatermark | null): void {
    this.ephemeralWatermarks.set(sessionId, watermark);
  }

  getOwnTurnWatermark(sessionId: string): OwnTurnTranscriptWatermark | undefined {
    if (this.ephemeralWatermarks.has(sessionId)) {
      return this.ephemeralWatermarks.get(sessionId) ?? undefined;
    }
    return this.data.sessions[sessionId]?.ownTurnWatermark;
  }

  /**
   * 发布回合前预留不可复用的回合序号与尝试 ID（B10）：
   * 即使本次尝试在用户消息落盘前失败，下一次成功尝试也不会复用同一 turnId。
   */
  reserveTurnAttempt(
    sessionId: string,
    info: {
      minTurnOrdinal: number;
      afterPersistedTurnCount: number;
      promptText: string;
      promptHash?: string;
      promptTruncated?: boolean;
      clientId?: string;
      startedAtMs?: number;
    },
  ): Promise<{ turnId: string; attemptId: string }> {
    return this.enqueueMutation(async () => {
      await this.load();
      const current = this.data.sessions[sessionId] ?? {};
      const existingMaxOrdinal = maxRecordedTurnOrdinal(sessionId, current);
      // 未落盘的失败/中断尝试在历史中各自占有一个独立回合位，因此后续外部原生追加回合会占用
      // `afterPersistedTurnCount + unpersistedCount` 之前的序号；新尝试必须从其后分配，绝不抢占外部回合 ID（B10）。
      const allAttempts = [...(current.archivedTurnAttempts ?? []), ...(current.turnAttempts ?? [])];
      const unpersistedCount = allAttempts.filter(
        (entry) => entry.status !== "completed" && entry.status !== "inProgress" && entry.persisted !== true && Boolean(entry.syntheticTurn),
      ).length;
      const minVisibleOrdinal = info.afterPersistedTurnCount + unpersistedCount + 1;
      const ordinal = Math.max(info.minTurnOrdinal, existingMaxOrdinal + 1, minVisibleOrdinal);
      const attemptSeq = (current.nextAttemptSeq ?? 0) + 1;
      const turnId = `${sessionId}:turn:${ordinal}`;
      const attemptId = `${sessionId}:attempt:${attemptSeq}`;
      const attempts = [...(current.turnAttempts ?? [])];
      attempts.push({
        attemptId,
        turnId,
        promptText: info.promptText,
        ...(info.promptHash ? { promptHash: info.promptHash } : {}),
        ...(info.promptTruncated !== undefined ? { promptTruncated: info.promptTruncated } : {}),
        ...(info.clientId ? { clientId: info.clientId } : {}),
        ...(info.startedAtMs !== undefined ? { startedAtMs: info.startedAtMs } : {}),
        afterPersistedTurnCount: info.afterPersistedTurnCount,
        status: "inProgress",
        createdAt: Math.floor(Date.now() / 1000),
      });
      const pruned = pruneTurnAttempts(current.archivedTurnAttempts, attempts);
      this.data.sessions[sessionId] = {
        ...current,
        nextTurnOrdinal: ordinal,
        nextAttemptSeq: attemptSeq,
        ...(pruned.archived ? { archivedTurnAttempts: pruned.archived } : {}),
        turnAttempts: pruned.active,
      };
      await this.persist();
      return { turnId, attemptId };
    });
  }

  recordSession(
    sessionId: string,
    patch: {
      cwd?: string;
      preview?: string;
      createdAt?: number;
      updatedAt?: number;
      customTitle?: string;
      turnOutcome?: { turnId: string; status: "failed" | "interrupted"; error?: string | null };
      turnAttemptUpdate?: {
        attemptId: string;
        turnId: string;
        promptText?: string;
        promptHash?: string;
        promptTruncated?: boolean;
        clientId?: string;
        afterPersistedTurnCount?: number;
        status: "completed" | "failed" | "interrupted";
        error?: string | null;
        persisted?: boolean;
        nativeUserStepIndex?: number;
        startedAtMs?: number;
        completedAtMs?: number;
        syntheticTurn?: Turn;
        planEntries?: AcpPlanEntry[];
      };
      toolMappings?: { turnId: string; entries: PersistedToolMapping[] };
      permissions?: PersistedSessionPermissions;
      ownTurnWatermark?: OwnTurnTranscriptWatermark | null;
    },
  ): Promise<void> {
    return this.enqueueMutation(async () => {
      await this.load();
    const current = this.data.sessions[sessionId] ?? {};
    let turnOutcomes = current.turnOutcomes;
    if (patch.turnOutcome) {
      const nextOutcomes: Record<string, TurnOutcomeRecord> = { ...(current.turnOutcomes ?? {}) };
      delete nextOutcomes[patch.turnOutcome.turnId];
      nextOutcomes[patch.turnOutcome.turnId] = {
        status: patch.turnOutcome.status,
        ...(patch.turnOutcome.error ? { error: patch.turnOutcome.error } : {}),
      };
      const keys = Object.keys(nextOutcomes);
      while (keys.length > MAX_TURN_OUTCOMES_PER_SESSION) {
        const oldest = keys.shift();
        if (oldest) delete nextOutcomes[oldest];
      }
      turnOutcomes = nextOutcomes;
    }
    let archivedTurnAttempts = current.archivedTurnAttempts;
    let turnAttempts = current.turnAttempts;
    if (patch.turnAttemptUpdate) {
      const update = patch.turnAttemptUpdate;
      const nextAttempts = [...(current.turnAttempts ?? [])];
      let nextArchived = current.archivedTurnAttempts ? [...current.archivedTurnAttempts] : undefined;
      const idx = nextAttempts.findIndex((entry) => entry.attemptId === update.attemptId);
      if (idx >= 0) {
        const existing = nextAttempts[idx]!;
        nextAttempts[idx] = {
          ...existing,
          status: update.status,
          ...(update.promptHash ? { promptHash: update.promptHash } : {}),
          ...(update.promptTruncated !== undefined ? { promptTruncated: update.promptTruncated } : {}),
          ...(update.clientId ? { clientId: update.clientId } : {}),
          ...(update.error !== undefined ? { error: update.error } : {}),
          ...(update.persisted !== undefined ? { persisted: update.persisted } : {}),
          ...(update.nativeUserStepIndex !== undefined ? { nativeUserStepIndex: update.nativeUserStepIndex } : {}),
          ...(update.startedAtMs !== undefined ? { startedAtMs: update.startedAtMs } : {}),
          ...(update.completedAtMs !== undefined ? { completedAtMs: update.completedAtMs } : {}),
          ...(update.syntheticTurn ? { syntheticTurn: update.syntheticTurn } : {}),
          ...(update.planEntries ? { planEntries: update.planEntries } : {}),
        };
      } else {
        const archivedIdx = nextArchived?.findIndex((entry) => entry.attemptId === update.attemptId) ?? -1;
        if (archivedIdx >= 0 && nextArchived) {
          const existing = nextArchived[archivedIdx]!;
          const merged: TurnAttemptRecord = {
            ...existing,
            status: update.status,
            ...(update.promptHash ? { promptHash: update.promptHash } : {}),
            ...(update.promptTruncated !== undefined ? { promptTruncated: update.promptTruncated } : {}),
            ...(update.clientId ? { clientId: update.clientId } : {}),
            ...(update.error !== undefined ? { error: update.error } : {}),
            ...(update.persisted !== undefined ? { persisted: update.persisted } : {}),
            ...(update.nativeUserStepIndex !== undefined ? { nativeUserStepIndex: update.nativeUserStepIndex } : {}),
            ...(update.startedAtMs !== undefined ? { startedAtMs: update.startedAtMs } : {}),
            ...(update.completedAtMs !== undefined ? { completedAtMs: update.completedAtMs } : {}),
            ...(update.syntheticTurn ? { syntheticTurn: update.syntheticTurn } : {}),
            ...(update.planEntries ? { planEntries: update.planEntries } : {}),
          };
          const compacted = compactHistoricalAttempt(merged);
          if (compacted) {
            nextArchived[archivedIdx] = compacted;
          }
        } else {
          nextAttempts.push({
            attemptId: update.attemptId,
            turnId: update.turnId,
            promptText: update.promptText ?? "",
            ...(update.promptHash ? { promptHash: update.promptHash } : {}),
            ...(update.promptTruncated !== undefined ? { promptTruncated: update.promptTruncated } : {}),
            ...(update.clientId ? { clientId: update.clientId } : {}),
            afterPersistedTurnCount: update.afterPersistedTurnCount ?? 0,
            status: update.status,
            ...(update.error !== undefined ? { error: update.error } : {}),
            ...(update.persisted !== undefined ? { persisted: update.persisted } : {}),
            ...(update.nativeUserStepIndex !== undefined ? { nativeUserStepIndex: update.nativeUserStepIndex } : {}),
            ...(update.startedAtMs !== undefined ? { startedAtMs: update.startedAtMs } : {}),
            ...(update.completedAtMs !== undefined ? { completedAtMs: update.completedAtMs } : {}),
            ...(update.syntheticTurn ? { syntheticTurn: update.syntheticTurn } : {}),
            ...(update.planEntries ? { planEntries: update.planEntries } : {}),
            createdAt: Math.floor(Date.now() / 1000),
          });
        }
      }
      const pruned = pruneTurnAttempts(nextArchived, nextAttempts);
      archivedTurnAttempts = pruned.archived;
      turnAttempts = pruned.active;
    }
    let toolMappings = current.toolMappings;
    if (patch.toolMappings && patch.toolMappings.entries.length > 0) {
      const nextMappings: Record<string, PersistedToolMapping[]> = { ...(current.toolMappings ?? {}) };
      delete nextMappings[patch.toolMappings.turnId];
      nextMappings[patch.toolMappings.turnId] = patch.toolMappings.entries;
      const keys = Object.keys(nextMappings);
      while (keys.length > MAX_TURN_OUTCOMES_PER_SESSION) {
        const oldest = keys.shift();
        if (oldest) delete nextMappings[oldest];
      }
      toolMappings = nextMappings;
    }
    const next: OverlayEntry = {
      ...current,
      ...(patch.cwd ? { cwd: patch.cwd } : {}),
      ...(patch.preview && !current.preview ? { preview: patch.preview } : {}),
      ...(patch.createdAt !== undefined && current.createdAt === undefined ? { createdAt: patch.createdAt } : {}),
      ...(patch.updatedAt !== undefined ? { updatedAt: Math.max(current.updatedAt ?? 0, patch.updatedAt) } : {}),
      ...(patch.customTitle !== undefined ? { customTitle: patch.customTitle } : {}),
      ...(turnOutcomes ? { turnOutcomes } : {}),
      ...(archivedTurnAttempts ? { archivedTurnAttempts } : {}),
      ...(turnAttempts ? { turnAttempts } : {}),
      ...(toolMappings ? { toolMappings } : {}),
      ...(patch.permissions ? { permissions: patch.permissions } : {}),
    };
    if (patch.ownTurnWatermark === null) {
      delete next.ownTurnWatermark;
      if (this.ephemeralWatermarks.get(sessionId) === null) {
        this.ephemeralWatermarks.delete(sessionId);
      }
    } else if (patch.ownTurnWatermark !== undefined && !patch.ownTurnWatermark.provisional) {
      next.ownTurnWatermark = sanitizePersistedWatermark(patch.ownTurnWatermark);
      if (this.ephemeralWatermarks.get(sessionId) === patch.ownTurnWatermark) {
        this.ephemeralWatermarks.delete(sessionId);
      }
    }
      this.data.sessions[sessionId] = next;
      await this.persist();
    });
  }

  async setCustomTitle(sessionId: string, title: string): Promise<void> {
    await this.recordSession(sessionId, { customTitle: title });
  }

  async flush(): Promise<void> {
    await this.mutationChain;
    await this.writeChain;
  }

  private enqueueMutation<T>(fn: () => Promise<T>): Promise<T> {
    const run = this.mutationChain.catch(() => {}).then(fn);
    this.mutationChain = run.then(() => undefined, () => undefined);
    return run;
  }

  private persist(): Promise<void> {
    const snapshot = JSON.stringify(this.data, null, 2);
    const seq = ++this.tmpSeq;
    const run = this.writeChain.catch(() => {}).then(async () => {
      await mkdir(path.dirname(this.filePath), { recursive: true });
      const tmp = `${this.filePath}.tmp.${process.pid}.${seq}`;
      await writeFile(tmp, snapshot, "utf8");
      await rename(tmp, this.filePath);
    });
    this.writeChain = run.then(() => undefined, () => undefined);
    return run;
  }
}
