import { deferredMediaInputs, hydrateMediaInputs, type TranscriptMedia } from "./historyMedia.ts";
import { projectSwarmHistory, refreshHistoryRosters } from "./swarmTracker.ts";
import { parseAgyChildToolCallId, swarmAddChildSessionIds, type AgySwarmMember } from "./swarm.ts";
import { execFile } from "node:child_process";
import type { Stats } from "node:fs";
import { open, readFile, stat } from "node:fs/promises";
import path from "node:path";
import { StringDecoder } from "node:string_decoder";
import { promisify } from "node:util";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import type { TurnStatus } from "@mimi/appserver-kit/protocol/codex/v2/TurnStatus.ts";
import type { UserInput } from "@mimi/appserver-kit/protocol/codex/v2/UserInput.ts";
import { normalizePromptForIdentity, PROMPT_PREVIEW_MAX_CHARS } from "../runtime/userInput.ts";
import { isSafeSessionId, resolveAgyDataPaths, type AgySessionOrigin } from "./env.ts";
import { ProcessSnapshotCache, type SystemProcess } from "./processSnapshot.ts";
import { acpToolToThreadItem, stableToolItemId, type AcpToolState } from "./tools.ts";

const execFileAsync = promisify(execFile);

const EXTERNAL_BUSY_WINDOW_MS = 90_000;
const EXTERNAL_RUNNING_TOOL_WINDOW_MS = 10 * 60_000;
const POST_CANCEL_FLUSH_GRACE_MS = 5_000;
const TAIL_READ_BYTES = 64 * 1024;
const LARGE_TAIL_READ_BYTES = 256 * 1024;
export const PREVIEW_HEAD_CHUNK_BYTES = 16 * 1024;
export const PREVIEW_HEAD_MAX_BYTES = 256 * 1024;

interface TranscriptToolCall {
  id?: string;
  call_id?: string;
  name?: string;
  args?: Record<string, unknown>;
}

interface TranscriptStep {
  step_index?: number;
  source?: string;
  type?: string;
  status?: string;
  created_at?: string;
  content?: string;
  thinking?: string;
  tool_calls?: TranscriptToolCall[];
  media?: TranscriptMedia[];
}

export interface TranscriptActivityInfo {
  path: string;
  size: number;
  mtimeMs: number;
  externallyBusy: boolean;
  holderPid?: number | null;
}

export interface TranscriptTurnSnapshot {
  path: string;
  size: number;
  mtimeMs: number;
  userInputs: string[];
  userInputStepIndices?: Array<number | null>;
  lastStepIndex?: number | null;
  plannerResponseCount: number;
  stepCount: number;
}

export interface OwnTurnTranscriptWatermark {
  status: "completed" | "failed" | "interrupted";
  completedAtMs: number;
  /** 结束时观测到的 transcript 文件字节数；尚未落盘时为 0。 */
  size: number;
  /** 结束时观测到的 transcript mtime（毫秒）；尚未落盘时为 0。 */
  mtimeMs: number;
  /** 结束时最后一轮 USER_INPUT 的 step_index；缺失时为 null。 */
  lastUserStepIndex: number | null;
  /** 结束时整个 transcript 最后一条步骤的 step_index；缺失时为 null。 */
  lastStepIndex: number | null;
  /** 结束时本轮是否已确认落盘；false 表示刚中断时该轮 USER_INPUT 尚未刷盘。 */
  persistedAtSettlement?: boolean;
  /** 本轮用户提示词预览，仅用于在尚未落盘或 provisional 阶段核对是否仍属本轮。 */
  expectedPromptText?: string;
  /** 仅内存态：runPrompt 刚结束、afterInspection 尚未完成的毫秒级窗口内为 true，不落盘。 */
  provisional?: boolean;
  /** 仅内存态：provisional 阶段记录本轮启动前最后的 USER_INPUT step_index。 */
  beforeLastUserStepIndex?: number | null;
}

export interface NativeToolStepLifecycle {
  callStepOrder: number;
  callBatchSize: number;
  hadInFlightAtCall: boolean;
  endStepOrder: number | null;
}

export interface NativeTranscriptTurnMeta {
  userStepIndex?: number;
  userCreatedAtMs?: number;
}

const nativeTurnMetaMap = new WeakMap<Turn, NativeTranscriptTurnMeta>();
const nativeToolLifecycleMap = new WeakMap<ThreadItem, NativeToolStepLifecycle>();

export function getNativeTranscriptTurnMeta(turn: Turn): NativeTranscriptTurnMeta | undefined {
  return nativeTurnMetaMap.get(turn);
}

export function copyNativeTranscriptTurnMeta(from: Turn, to: Turn): void {
  const meta = nativeTurnMetaMap.get(from);
  if (meta) {
    nativeTurnMetaMap.set(to, meta);
  }
}

export function copyNativeToolStepLifecycle(from: ThreadItem, to: ThreadItem): void {
  const lifecycle = nativeToolLifecycleMap.get(from);
  if (lifecycle) {
    nativeToolLifecycleMap.set(to, lifecycle);
  }
}

/**
 * 基于原生 transcript 步骤证据判断一组工具项是否严格串行（无并发重叠，B15 round5）：
 * 仅当每个工具都来自单工具 PLANNER_RESPONSE、发起时无在途工具、且前一个工具在后一个发起前
 * 已收到终态 GENERIC 结果时返回 true。只有此时旧版按完成顺序记录的 toolMappings 才必然与
 * transcript 顺序一致，不会把逆序完成的旧并发工具错绑到彼此 ID。
 */
export function areNativeToolsProvablySerial(items: readonly ThreadItem[]): boolean {
  if (items.length < 2) return true;
  let prev: NativeToolStepLifecycle | undefined;
  for (const item of items) {
    const lifecycle = nativeToolLifecycleMap.get(item);
    if (!lifecycle) return false;
    if (lifecycle.callBatchSize !== 1 || lifecycle.hadInFlightAtCall) {
      return false;
    }
    if (prev) {
      if (prev.callStepOrder >= lifecycle.callStepOrder) return false;
      if (prev.endStepOrder === null || prev.endStepOrder >= lifecycle.callStepOrder) return false;
    }
    prev = lifecycle;
  }
  return true;
}

export type TranscriptSnapshotResult =
  | { kind: "present"; snapshot: TranscriptTurnSnapshot }
  | { kind: "missing" }
  | { kind: "error"; reason: string; error?: string };

export interface ExternalWriteBaseline {
  userInputCount: number;
  expectedPromptText: string;
  /** 本回合内由当前适配器经 `turn/steer` 追加的预期用户输入文本（按发送顺序，不含首条 `expectedPromptText`）。 */
  expectedSteerPrompts?: string[];
  hasTranscript?: boolean;
  initialReadFailed?: boolean;
  approvalUserInputCount?: number;
  approvalPlannerResponseCount?: number;
}

export interface ExternalWriteDetection {
  detected: boolean;
  reason?: string;
}

function brainDirForOrigin(origin: AgySessionOrigin, env: NodeJS.ProcessEnv): string {
  const paths = resolveAgyDataPaths(env);
  const root = origin === "other" ? paths.otherAppDataRoot : paths.appDataRoot;
  return path.join(root, "brain");
}

function isNotExistError(error: unknown): boolean {
  const code = (error as { code?: unknown } | null)?.code;
  return code === "ENOENT" || code === "ENOTDIR";
}

type TranscriptPathLookupResult =
  | { kind: "present"; path: string; info: Stats }
  | { kind: "missing" }
  | { kind: "error"; reason: string; error?: string };

async function resolveTranscriptPathDetailed(
  sessionId: string,
  origin: AgySessionOrigin,
  env: NodeJS.ProcessEnv = process.env,
): Promise<TranscriptPathLookupResult> {
  if (!isSafeSessionId(sessionId)) {
    return { kind: "error", reason: "invalid_session_id" };
  }
  const logsDir = path.join(brainDirForOrigin(origin, env), sessionId, ".system_generated", "logs");
  for (const name of ["transcript_full.jsonl", "transcript.jsonl"]) {
    const candidate = path.join(logsDir, name);
    try {
      const info = await stat(candidate);
      if (!info.isFile()) {
        return { kind: "error", reason: "transcript_not_a_file" };
      }
      if (info.size > 0) return { kind: "present", path: candidate, info };
    } catch (error) {
      if (isNotExistError(error)) {
        continue;
      }
      return {
        kind: "error",
        reason: "transcript_stat_failed",
        error: error instanceof Error ? error.message : String(error),
      };
    }
  }
  return { kind: "missing" };
}

export async function resolveTranscriptPath(
  sessionId: string,
  origin: AgySessionOrigin,
  env: NodeJS.ProcessEnv = process.env,
): Promise<string | undefined> {
  const resolved = await resolveTranscriptPathDetailed(sessionId, origin, env);
  return resolved.kind === "present" ? resolved.path : undefined;
}

async function readTailSteps(filePath: string, fileSize: number, maxBytes = TAIL_READ_BYTES): Promise<TranscriptStep[]> {
  const handle = await open(filePath, "r");
  try {
    const start = Math.max(0, fileSize - maxBytes);
    const length = fileSize - start;
    const buffer = Buffer.alloc(length);
    await handle.read(buffer, 0, length, start);
    let text = buffer.toString("utf8");
    if (start > 0) {
      const firstNewline = text.indexOf("\n");
      if (firstNewline >= 0) text = text.slice(firstNewline + 1);
    }
    const steps: TranscriptStep[] = [];
    for (const rawLine of text.split("\n")) {
      const trimmed = rawLine.trim();
      if (!trimmed) continue;
      try {
        steps.push(JSON.parse(trimmed) as TranscriptStep);
      } catch {
        // 文件尾部可能正在追加写，忽略未写完的半行。
      }
    }
    return steps;
  } finally {
    await handle.close();
  }
}

function isInterruptedStatus(status: string): boolean {
  return status === "CANCELLED" || status === "CANCELED" || status === "INTERRUPTED";
}

function isStepIndicatingExternalActivity(step: TranscriptStep | undefined): boolean {
  if (!step) return false;
  const status = typeof step.status === "string" ? step.status.toUpperCase() : "";
  if (status === "RUNNING" || status === "IN_PROGRESS" || status === "PENDING") return true;
  if (step.type === "USER_INPUT" || step.type === "SYSTEM_MESSAGE") return true;
  if (step.type === "GENERIC") return true;
  if (step.type === "PLANNER_RESPONSE") {
    if (Array.isArray(step.tool_calls) && step.tool_calls.length > 0) return true;
    // 未产出正文就中断的外部回合没有本地水印，不能因回复为空再判忙 90 秒。
    if (isInterruptedStatus(status)) return false;
    const hasReplyText = typeof step.content === "string" && step.content.trim().length > 0;
    return !hasReplyText;
  }
  return false;
}

/**
 * 分析最新一轮（最后一个 `USER_INPUT` 之后）的原生 transcript 步骤，判断是否存在未结束的外部持有状态（C11）：
 * 真实 `agy` 在长命令（例如 `sleep 55`）执行期间，会先追加 `GENERIC (RUNNING)`，随后在命令尚未退出时
 * 写一条中间 `PLANNER_RESPONSE (DONE, "Waiting for sleep 55 to finish.")`，直到命令退出才追加
 * `SYSTEM_MESSAGE` 与最终 `PLANNER_RESPONSE`。仅看最后一条 `PLANNER_RESPONSE` 会提前误判为空闲，
 * 必须结合尚未收到完成信号的 `RUNNING` 步骤共同判定。
 */
export function analyzeLatestTurnExternalBusy(steps: readonly TranscriptStep[]): {
  busy: boolean;
  hasUnresolvedRunningTool: boolean;
} {
  let lastUserIdx = -1;
  for (let i = steps.length - 1; i >= 0; i -= 1) {
    if (steps[i]?.type === "USER_INPUT") {
      lastUserIdx = i;
      break;
    }
  }
  const turnSteps = lastUserIdx >= 0 ? steps.slice(lastUserIdx) : steps;
  let runningToolActive = false;
  let toolCompletionSignaled = false;
  const unresolvedRunningStepIndices = new Set<number>();

  for (const step of turnSteps) {
    const status = typeof step.status === "string" ? step.status.toUpperCase() : "";
    const isTerminalStatus =
      status === "DONE"
      || status === "COMPLETED"
      || status === "ERROR"
      || status === "FAILED"
      || isInterruptedStatus(status);

    if (status === "RUNNING" || status === "IN_PROGRESS" || status === "PENDING") {
      runningToolActive = true;
      toolCompletionSignaled = false;
      if (typeof step.step_index === "number") {
        unresolvedRunningStepIndices.add(step.step_index);
      }
      continue;
    }

    if (typeof step.step_index === "number" && unresolvedRunningStepIndices.has(step.step_index) && isTerminalStatus) {
      unresolvedRunningStepIndices.delete(step.step_index);
      if (unresolvedRunningStepIndices.size === 0) {
        runningToolActive = false;
      }
    }

    if (step.type === "SYSTEM_MESSAGE" && runningToolActive) {
      toolCompletionSignaled = true;
      continue;
    }

    if (step.type === "ERROR_MESSAGE" || isInterruptedStatus(status)) {
      runningToolActive = false;
      toolCompletionSignaled = false;
      unresolvedRunningStepIndices.clear();
      continue;
    }

    if (step.type === "PLANNER_RESPONSE") {
      const hasToolCalls = Array.isArray(step.tool_calls) && step.tool_calls.length > 0;
      const hasReplyText = typeof step.content === "string" && step.content.trim().length > 0;
      const isDone = status === "DONE" || status === "COMPLETED";
      if (hasToolCalls) {
        toolCompletionSignaled = false;
      } else if (isDone && hasReplyText && runningToolActive && toolCompletionSignaled) {
        runningToolActive = false;
        toolCompletionSignaled = false;
        unresolvedRunningStepIndices.clear();
      }
    }
  }

  if (runningToolActive) {
    return { busy: true, hasUnresolvedRunningTool: true };
  }
  const lastMeaningful = [...turnSteps].reverse().find((s) => s.type !== "CHECKPOINT");
  return {
    busy: isStepIndicatingExternalActivity(lastMeaningful),
    hasUnresolvedRunningTool: false,
  };
}

const processSnapshots = new ProcessSnapshotCache(scanSystemProcesses);

async function scanSystemProcesses(): Promise<SystemProcess[]> {
  const { stdout } = await execFileAsync("ps", ["-eo", "pid=,args="], { timeout: 1_000, maxBuffer: 2 * 1024 * 1024 });
  const lines: SystemProcess[] = [];
  for (const raw of stdout.split("\n")) {
    const trimmed = raw.trim();
    if (!trimmed) continue;
    const match = /^(\d+)\s+([\s\S]+)$/.exec(trimmed);
    if (!match) continue;
    const pid = Number(match[1]);
    if (Number.isInteger(pid) && pid > 0) {
      lines.push({ pid, args: match[2]! });
    }
  }
  return lines;
}

export async function findExternalAgyHolderPid(
  sessionId: string,
  ownPids: ReadonlySet<number> = new Set(),
  options?: { bypassCache?: boolean },
): Promise<number | null> {
  if (process.platform === "win32" || !isSafeSessionId(sessionId) || sessionId.length < 4) return null;
  const procs = await processSnapshots.read(options?.bypassCache);
  for (const proc of procs) {
    if (proc.pid === process.pid || ownPids.has(proc.pid)) continue;
    if (!proc.args.includes(sessionId)) continue;
    if (
      proc.args.includes(`--conversation ${sessionId}`)
      || proc.args.includes(`--conversation=${sessionId}`)
      || /\bagy\b/.test(proc.args)
    ) {
      return proc.pid;
    }
  }
  return null;
}

export interface InspectExternalActivityOptions {
  nowMs?: number;
  ownPids?: ReadonlySet<number>;
  /** 写路径与回合预留前绕过 300ms 进程快照缓存，实时复核当前外部持有者（C11 round5）。 */
  bypassProcessCache?: boolean;
  /** 本适配器刚主动结束（中断/失败/完成）该会话回合时的 transcript 水印，用于避免把自身残留尾步误判为电脑端运行。 */
  ownSettledWatermark?: OwnTurnTranscriptWatermark;
  findExternalHolderPid?: (
    sessionId: string,
    ownPids: ReadonlySet<number>,
    options?: { bypassCache?: boolean },
  ) => Promise<number | null>;
}

function promptsRoughlyMatch(observed: string, expectedRaw: string | undefined): boolean {
  const expected = normalizePromptCompare(expectedRaw ?? "");
  if (!expected || !observed) return false;
  return observed === expected || observed.includes(expected) || expected.includes(observed);
}

function extractTailWatermarkMeta(steps: readonly TranscriptStep[]): {
  lastUserIdx: number;
  lastUserStepIndex: number | null;
  lastUserPrompt: string;
  lastStepIndex: number | null;
  userInputCountInTail: number;
  hasPlannerResponse: boolean;
} {
  let lastUserIdx = -1;
  let lastUserStepIndex: number | null = null;
  let lastUserPrompt = "";
  let lastStepIndex: number | null = null;
  let userInputCountInTail = 0;
  let hasPlannerResponse = false;
  for (let i = 0; i < steps.length; i += 1) {
    const step = steps[i]!;
    if (typeof step.step_index === "number") {
      lastStepIndex = step.step_index;
    }
    if (step.type === "USER_INPUT") {
      lastUserIdx = i;
      userInputCountInTail += 1;
      lastUserStepIndex = typeof step.step_index === "number" ? step.step_index : null;
      lastUserPrompt = normalizePromptCompare(formatTranscriptUserText(step.content ?? ""));
    } else if (step.type === "PLANNER_RESPONSE") {
      hasPlannerResponse = true;
    }
  }
  return { lastUserIdx, lastUserStepIndex, lastUserPrompt, lastStepIndex, userInputCountInTail, hasPlannerResponse };
}

function isSuppressedByOwnTurnWatermark(
  watermark: OwnTurnTranscriptWatermark,
  info: { size: number; mtimeMs: number },
  tailSteps: readonly TranscriptStep[],
): boolean {
  const meta = extractTailWatermarkMeta(tailSteps);

  if (watermark.provisional) {
    if (info.mtimeMs > watermark.completedAtMs + POST_CANCEL_FLUSH_GRACE_MS) {
      return false;
    }
    if (meta.lastUserIdx < 0) {
      return true;
    }
    if (
      watermark.beforeLastUserStepIndex !== undefined
      && watermark.beforeLastUserStepIndex !== null
      && meta.lastUserStepIndex === watermark.beforeLastUserStepIndex
    ) {
      return true;
    }
    if (watermark.expectedPromptText) {
      return promptsRoughlyMatch(meta.lastUserPrompt, watermark.expectedPromptText);
    }
    return true;
  }

  // Case 1: 自本机回合结束以来 transcript 没有任何新字节/新步骤写入。
  if (watermark.size > 0 && info.size <= watermark.size) {
    if (
      watermark.lastUserStepIndex !== null
      && meta.lastUserStepIndex !== null
      && meta.lastUserStepIndex !== watermark.lastUserStepIndex
    ) {
      return false;
    }
    if (
      watermark.lastStepIndex !== null
      && meta.lastStepIndex !== null
      && meta.lastStepIndex !== watermark.lastStepIndex
    ) {
      return false;
    }
    return true;
  }

  // Case 2: 本机中断/失败后极短窗口内（<= 5s），agy acp 异步刷出本轮残留尾步（不含新 PLANNER_RESPONSE 或外部 USER_INPUT）。
  if (
    (watermark.status === "interrupted" || watermark.status === "failed")
    && info.mtimeMs <= watermark.completedAtMs + POST_CANCEL_FLUSH_GRACE_MS
  ) {
    // 2a: 中断/失败时 transcript 尚未创建，随后仅落盘本轮自身 USER_INPUT。
    if (watermark.size === 0) {
      return (
        meta.userInputCountInTail === 1
        && !meta.hasPlannerResponse
        && promptsRoughlyMatch(meta.lastUserPrompt, watermark.expectedPromptText)
      );
    }

    if (watermark.lastStepIndex === null || meta.lastStepIndex === null) {
      return false;
    }
    const appendedSteps = tailSteps.filter(
      (step) => typeof step.step_index === "number" && step.step_index > watermark.lastStepIndex!,
    );
    if (appendedSteps.some((step) => step.type === "PLANNER_RESPONSE")) {
      return false;
    }

    // 2b: 中断/失败时本轮 USER_INPUT 尚未落盘，随后延迟补写了一条匹配的 USER_INPUT（无 PLANNER_RESPONSE）。
    if (watermark.persistedAtSettlement === false) {
      const appendedUserInputs = appendedSteps.filter((step) => step.type === "USER_INPUT");
      if (appendedUserInputs.length === 1) {
        const prompt = normalizePromptCompare(formatTranscriptUserText(appendedUserInputs[0]?.content ?? ""));
        return promptsRoughlyMatch(prompt, watermark.expectedPromptText);
      }
      if (appendedUserInputs.length > 1) {
        return false;
      }
    }

    if (appendedSteps.some((step) => step.type === "USER_INPUT")) {
      return false;
    }
    if (meta.lastUserStepIndex !== null) {
      if (watermark.lastUserStepIndex !== null) {
        return meta.lastUserStepIndex === watermark.lastUserStepIndex;
      }
      return promptsRoughlyMatch(meta.lastUserPrompt, watermark.expectedPromptText);
    }
    // 超长单回合尾部未包含 USER_INPUT 时，仅当能完整看到 watermark.lastStepIndex 之后的追加步骤才放行。
    return tailSteps.some((step) => step.step_index === watermark.lastStepIndex);
  }

  return false;
}

export async function inspectTranscriptActivity(
  sessionId: string,
  origin: AgySessionOrigin,
  env: NodeJS.ProcessEnv = process.env,
  nowMsOrOptions: number | InspectExternalActivityOptions = Date.now(),
): Promise<TranscriptActivityInfo | undefined> {
  const opts: InspectExternalActivityOptions =
    typeof nowMsOrOptions === "number" ? { nowMs: nowMsOrOptions } : nowMsOrOptions;
  const nowMs = opts.nowMs ?? Date.now();
  const ownPids = opts.ownPids ?? new Set<number>();
  const pidFinder = opts.findExternalHolderPid ?? findExternalAgyHolderPid;
  const holderPid = await pidFinder(sessionId, ownPids, {
    ...(opts.bypassProcessCache ? { bypassCache: true } : {}),
  }).catch(() => null);

  const filePath = await resolveTranscriptPath(sessionId, origin, env);
  if (!filePath) {
    if (holderPid !== null) {
      return {
        path: "",
        size: 0,
        mtimeMs: nowMs,
        externallyBusy: true,
        holderPid,
      };
    }
    return undefined;
  }
  try {
    const info = await stat(filePath);
    let externallyBusy = holderPid !== null;
    if (!externallyBusy && nowMs - info.mtimeMs <= EXTERNAL_RUNNING_TOOL_WINDOW_MS) {
      let tailSteps = await readTailSteps(filePath, info.size, TAIL_READ_BYTES);
      if (info.size > TAIL_READ_BYTES && !tailSteps.some((step) => step.type === "USER_INPUT")) {
        tailSteps = await readTailSteps(filePath, info.size, LARGE_TAIL_READ_BYTES);
      }
      const analysis = analyzeLatestTurnExternalBusy(tailSteps);
      const ageMs = nowMs - info.mtimeMs;
      if (analysis.hasUnresolvedRunningTool) {
        externallyBusy = ageMs <= EXTERNAL_RUNNING_TOOL_WINDOW_MS;
      } else {
        externallyBusy = analysis.busy && ageMs <= EXTERNAL_BUSY_WINDOW_MS;
      }
      if (externallyBusy && opts.ownSettledWatermark && isSuppressedByOwnTurnWatermark(opts.ownSettledWatermark, info, tailSteps)) {
        externallyBusy = false;
      }
    }
    return {
      path: filePath,
      size: info.size,
      mtimeMs: info.mtimeMs,
      externallyBusy,
      ...(holderPid !== null ? { holderPid } : {}),
    };
  } catch {
    if (holderPid !== null) {
      return {
        path: filePath,
        size: 0,
        mtimeMs: nowMs,
        externallyBusy: true,
        holderPid,
      };
    }
    return undefined;
  }
}

function normalizePromptCompare(text: string): string {
  return text.replace(/\s+/g, " ").trim();
}

interface SnapshotEntry {
  info: Stats;
  bytes: Buffer;
  snapshot: TranscriptTurnSnapshot;
}

function sameFile(a: Stats, b: Stats): boolean {
  return a.dev === b.dev && a.ino === b.ino && a.birthtimeMs === b.birthtimeMs;
}

function sameVersion(a: Stats, b: Stats): boolean {
  return sameFile(a, b) && a.size === b.size && a.mtimeMs === b.mtimeMs && a.ctimeMs === b.ctimeMs;
}

const MAX_SNAPSHOT_BYTES = 64 * 1024 * 1024;

/** 仅普通后台轮询使用。保留原始字节验证追加前缀，不能仅凭文件变大推断旧行没改。 */
export class TranscriptPollCache {
  private readonly entries = new Map<string, SnapshotEntry>();
  private total = 0;

  get(file: string): SnapshotEntry | undefined {
    return this.entries.get(file);
  }

  forget(file: string): void {
    const old = this.entries.get(file);
    if (old) this.total -= old.bytes.length;
    this.entries.delete(file);
  }

  remember(file: string, entry: SnapshotEntry): void {
    this.forget(file);
    if (entry.bytes.length > MAX_SNAPSHOT_BYTES) return;
    while (this.entries.size >= 8 || this.total + entry.bytes.length > MAX_SNAPSHOT_BYTES) {
      const oldest = this.entries.keys().next().value;
      if (!oldest) break;
      this.forget(oldest);
    }
    this.entries.set(file, entry);
    this.total += entry.bytes.length;
  }
}

function parseSnapshot(filePath: string, info: Stats, bytes: Buffer, prior?: SnapshotEntry): TranscriptSnapshotResult {
  const prefix = prior && sameFile(prior.info, info) && bytes.length > prior.bytes.length &&
    prior.bytes.at(-1) === 10 && bytes.subarray(0, prior.bytes.length).equals(prior.bytes) ? prior : undefined;
  const snapshot: TranscriptTurnSnapshot = {
    path: filePath,
    size: info.size,
    mtimeMs: info.mtimeMs,
    userInputs: prefix?.snapshot.userInputs.slice() ?? [],
    userInputStepIndices: prefix?.snapshot.userInputStepIndices?.slice() ?? [],
    lastStepIndex: prefix?.snapshot.lastStepIndex ?? null,
    plannerResponseCount: prefix?.snapshot.plannerResponseCount ?? 0,
    stepCount: prefix?.snapshot.stepCount ?? 0,
  };
  for (const line of bytes.toString("utf8", prefix?.bytes.length ?? 0).split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    let step: TranscriptStep;
    try {
      step = JSON.parse(trimmed);
    } catch {
      return { kind: "error", reason: "malformed_transcript" };
    }
    if (!step || typeof step !== "object" || Array.isArray(step)) {
      return { kind: "error", reason: "malformed_transcript" };
    }
    snapshot.stepCount++;
    if (typeof step.step_index === "number") snapshot.lastStepIndex = step.step_index;
    if (step.type === "USER_INPUT") {
      snapshot.userInputs.push(normalizePromptCompare(formatTranscriptUserText(step.content ?? "")));
      snapshot.userInputStepIndices!.push(typeof step.step_index === "number" ? step.step_index : null);
    } else if (step.type === "PLANNER_RESPONSE") {
      snapshot.plannerResponseCount++;
    }
  }
  return { kind: "present", snapshot };
}

export async function snapshotTranscriptStateDetailed(
  sessionId: string,
  origin: AgySessionOrigin,
  env: NodeJS.ProcessEnv = process.env,
  pollCache?: TranscriptPollCache,
): Promise<TranscriptSnapshotResult> {
  for (let attempt = 0; attempt < 2; attempt++) {
    const resolved = await resolveTranscriptPathDetailed(sessionId, origin, env);
    if (resolved.kind !== "present") return resolved;
    const { path: file, info } = resolved;
    const prior = pollCache?.get(file);
    if (prior && sameVersion(prior.info, info)) return { kind: "present", snapshot: prior.snapshot };
    pollCache?.forget(file);
    try {
      const bytes = await readFile(file);
      if (bytes.length !== info.size || !sameVersion(info, await stat(file))) continue;
      const result = parseSnapshot(file, info, bytes, prior);
      if (result.kind === "present") pollCache?.remember(file, { info, bytes, snapshot: result.snapshot });
      return result;
    } catch (error) {
      if (isNotExistError(error)) continue;
      return { kind: "error", reason: "transcript_read_failed" };
    }
  }
  return { kind: "error", reason: "transcript_changed_during_read" };
}

export async function snapshotTranscriptState(
  sessionId: string,
  origin: AgySessionOrigin,
  env: NodeJS.ProcessEnv = process.env,
): Promise<TranscriptTurnSnapshot | undefined> {
  const result = await snapshotTranscriptStateDetailed(sessionId, origin, env);
  return result.kind === "present" ? result.snapshot : undefined;
}

export function detectExternalConcurrentWrite(
  baseline: ExternalWriteBaseline,
  current: TranscriptTurnSnapshot | undefined,
): ExternalWriteDetection {
  if (!current) return { detected: false };
  const expectedPrompts = [baseline.expectedPromptText, ...(baseline.expectedSteerPrompts ?? [])];
  const newUserInputs = current.userInputs.slice(baseline.userInputCount);
  if (newUserInputs.length > expectedPrompts.length) {
    return { detected: true, reason: "multiple_user_inputs_during_active_turn" };
  }
  for (let i = 0; i < newUserInputs.length; i += 1) {
    const expected = normalizePromptCompare(expectedPrompts[i] ?? "");
    const observed = newUserInputs[i] ?? "";
    if (expected && observed && observed !== expected && !observed.includes(expected) && !expected.includes(observed)) {
      return { detected: true, reason: "mismatched_user_input_during_active_turn" };
    }
  }
  if (
    baseline.approvalUserInputCount !== undefined
    && current.userInputs.length > baseline.approvalUserInputCount
  ) {
    return { detected: true, reason: "external_user_input_during_pending_approval" };
  }
  return { detected: false };
}

interface ParsedMention {
  label: string;
  kind: string;
  body: string;
}

function parseMentionBlocks(metadata: string): ParsedMention[] {
  const marker = "The user has mentioned some items in the form @[ITEM].";
  const markerIndex = metadata.indexOf(marker);
  if (markerIndex < 0) return [];
  const afterMarker = metadata.slice(markerIndex);
  const firstBreak = afterMarker.indexOf("\n\n");
  if (firstBreak < 0) return [];
  const section = afterMarker.slice(firstBreak + 2).trim();
  if (!section) return [];

  const headerRegex = /^@\[([^\]]+)\]\s+is\s+a\s+\[([^\]]+)\]:\s*$/gm;
  const matches: Array<{ index: number; end: number; label: string; kind: string }> = [];
  let match: RegExpExecArray | null;
  while ((match = headerRegex.exec(section)) !== null) {
    matches.push({
      index: match.index,
      end: match.index + match[0].length,
      label: match[1]!.trim(),
      kind: match[2]!.trim(),
    });
  }
  const results: ParsedMention[] = [];
  for (let i = 0; i < matches.length; i += 1) {
    const current = matches[i]!;
    const nextStart = i + 1 < matches.length ? matches[i + 1]!.index : section.length;
    const rawBody = section.slice(current.end, nextStart).trim();
    const cleanedBody = rawBody
      .replace(/\nThe user has uploaded \d+ image\(s\):[\s\S]*$/i, "")
      .replace(/\nYou can embed this image[\s\S]*$/i, "")
      .trim();
    if (cleanedBody) {
      results.push({ label: current.label, kind: current.kind, body: cleanedBody });
    }
  }
  return results;
}

/**
 * 提取 `<USER_REQUEST>` 正文并把 `<ADDITIONAL_METADATA>` 中的 `@[Quote]` / `@[ITEM]` 引用展开为
 * Markdown 引用块，确保桌面端引用内容在 Mimi 中完整可见。
 */
export function formatTranscriptUserText(rawContent: string): string {
  const reqMatch = /<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/i.exec(rawContent);
  let body = (reqMatch ? reqMatch[1]! : rawContent).trim();
  const metaMatch = /<ADDITIONAL_METADATA>\s*([\s\S]*?)\s*<\/ADDITIONAL_METADATA>/i.exec(rawContent);
  const mentions = metaMatch ? parseMentionBlocks(metaMatch[1]!) : [];
  if (mentions.length === 0) return body;

  const quoteBlocks: string[] = [];
  for (const mention of mentions) {
    const token = `@[${mention.label}]`;
    const isQuote = mention.label.toLowerCase() === "quote" || mention.kind.toLowerCase() === "text block";
    const lines = mention.body.split("\n").map((line) => `> ${line}`);
    if (isQuote) {
      quoteBlocks.push(lines.join("\n"));
      if (body.startsWith(token)) {
        body = body.slice(token.length).trim();
      }
    } else {
      quoteBlocks.push([`> **${mention.label}** (${mention.kind})`, ...lines].join("\n"));
    }
  }
  if (quoteBlocks.length === 0) return body;
  return body ? `${quoteBlocks.join("\n\n")}\n\n${body}` : quoteBlocks.join("\n\n");
}

const LEADING_USER_REQUEST_OPEN_RE = /^\s*<USER_REQUEST>/i;
const USER_REQUEST_CLOSE_RE = /<\/USER_REQUEST>/gi;
const PREVIEW_ANY_TAG_RE = /<\/?(?:USER_REQUEST|ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)/i;
const LEADING_SINGLE_META_OPEN_RE = /^<(ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)>/i;
const TRAILING_META_CLOSE_RES: Readonly<Record<"ADDITIONAL_METADATA" | "USER_SETTINGS_CHANGE", RegExp>> = {
  ADDITIONAL_METADATA: /<\/ADDITIONAL_METADATA>/i,
  USER_SETTINGS_CHANGE: /<\/USER_SETTINGS_CHANGE>/i,
};
const PREVIEW_CODE_FENCE_LINE_RE = /(?:^|[\r\n])[ \t]*(?:`{3,}|~{3,})/;
const PREVIEW_QUOTE_PLACEHOLDER_RE = /@\[quote(?:\s[^\]]*)?\]/i;
const PREVIEW_TEXT_BLOCK_META_RE = /^@\[[^\]]+\]\s+is\s+a\s+\[Text Block\]:\s*$/im;

function hasAmbiguousPreviewBody(text: string): boolean {
  return (
    PREVIEW_ANY_TAG_RE.test(text)
    || PREVIEW_CODE_FENCE_LINE_RE.test(text)
    || PREVIEW_QUOTE_PLACEHOLDER_RE.test(text)
  );
}

/**
 * 仅接受两种无歧义的「干净」结构提取用户正文用于会话列表预览，其余任何歧义结构一律返回空串回退标题：
 * - 结构 A：以（允许前导空白）`<USER_REQUEST>` 开头，恰好一个 `</USER_REQUEST>` 闭合；
 *   正文完全不含保留标签（`<USER_REQUEST` / `</USER_REQUEST` / `<ADDITIONAL_METADATA` / `</ADDITIONAL_METADATA` /
 *   `<USER_SETTINGS_CHANGE` / `</USER_SETTINGS_CHANGE`）、不含 Markdown 代码围栏行（含缩进）、不含 `@[Quote]`
 *   引用占位符；闭合后只能是空白，或一个或多个以空白分隔、独立闭合且内部不含上述保留标签
 *   （且 `<ADDITIONAL_METADATA>` 不含 `[Text Block]` 引用声明）的尾部元数据块。
 * - 结构 B：无包装正文，完全不含上述任何标签、不含 Markdown 代码围栏行（含缩进）、不含 `@[Quote]` 引用占位符。
 * 保持 `formatTranscriptUserText` 在历史/回合展示中的既有引用展开行为不变。
 */
export function extractTranscriptUserPreviewText(rawContent: string): string {
  const openMatch = LEADING_USER_REQUEST_OPEN_RE.exec(rawContent);
  if (openMatch) {
    const afterOpen = rawContent.slice(openMatch[0].length);
    const closeMatches = Array.from(afterOpen.matchAll(USER_REQUEST_CLOSE_RE));
    if (closeMatches.length !== 1) return "";
    const closeMatch = closeMatches[0]!;
    const closeIndex = closeMatch.index ?? -1;
    if (closeIndex < 0) return "";

    const body = afterOpen.slice(0, closeIndex);
    if (hasAmbiguousPreviewBody(body)) {
      return "";
    }

    // Antigravity 新会话首条消息常连续附加多个尾部元数据块（如 <ADDITIONAL_METADATA> 后紧跟
    // <USER_SETTINGS_CHANGE>），按顺序逐块消费并保持单块无保留标签嵌套和无 Text Block 引用校验。
    let remainingTail = afterOpen.slice(closeIndex + closeMatch[0].length).trim();
    while (remainingTail.length > 0) {
      const metaOpen = LEADING_SINGLE_META_OPEN_RE.exec(remainingTail);
      if (!metaOpen) return "";
      const tagName = metaOpen[1]!.toUpperCase() as "ADDITIONAL_METADATA" | "USER_SETTINGS_CHANGE";
      const afterMetaOpen = remainingTail.slice(metaOpen[0].length);
      const metaClose = TRAILING_META_CLOSE_RES[tagName].exec(afterMetaOpen);
      if (!metaClose || metaClose.index === undefined) {
        return "";
      }
      const metaInner = afterMetaOpen.slice(0, metaClose.index);
      if (PREVIEW_ANY_TAG_RE.test(metaInner)) {
        return "";
      }
      if (tagName === "ADDITIONAL_METADATA" && PREVIEW_TEXT_BLOCK_META_RE.test(metaInner)) {
        return "";
      }
      remainingTail = afterMetaOpen.slice(metaClose.index + metaClose[0].length).trim();
    }

    return body.trim();
  }

  if (hasAmbiguousPreviewBody(rawContent)) {
    return "";
  }
  return rawContent.trim();
}

export type TranscriptFirstUserPreviewResult =
  | { readonly kind: "found"; readonly preview: string }
  | { readonly kind: "empty" }
  | { readonly kind: "missing" }
  | { readonly kind: "error"; readonly error: string };

/**
 * 检查单行 transcript 记录：
 * - 非 `USER_INPUT`（如 `CHECKPOINT`）或非合法 JSON 对象 → 返回 `null`（跳过，继续向后找最早的一条）；
 * - 遇到最早的一条 `USER_INPUT` → 若 `content` 缺失或非字符串直接返回 `empty`；若 `content` 为字符串，
 *   按收窄规则提取出非空正文返回 `found`，否则（歧义结构或空正文）直接返回 `empty`，不再继续扫描后续 `USER_INPUT`。
 */
function inspectFirstUserPreviewLine(
  rawLine: string,
): Extract<TranscriptFirstUserPreviewResult, { kind: "found" | "empty" }> | null {
  const trimmed = rawLine.trim();
  if (!trimmed) return null;
  let parsed: unknown;
  try {
    parsed = JSON.parse(trimmed);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return null;
  }
  const step = parsed as TranscriptStep;
  if (step.type !== "USER_INPUT") {
    return null;
  }
  if (typeof step.content !== "string") {
    return { kind: "empty" };
  }
  const normalized = normalizePromptForIdentity(extractTranscriptUserPreviewText(step.content));
  if (!normalized) {
    return { kind: "empty" };
  }
  if (normalized.length <= PROMPT_PREVIEW_MAX_CHARS) {
    return { kind: "found", preview: normalized };
  }
  const cut = normalized.slice(0, PROMPT_PREVIEW_MAX_CHARS);
  const lastCode = cut.charCodeAt(cut.length - 1);
  return {
    kind: "found",
    preview: lastCode >= 0xd800 && lastCode <= 0xdbff ? cut.slice(0, -1) : cut,
  };
}

/**
 * 以有界分块方式仅读取原生 transcript 头部，只检查最早的一条 `USER_INPUT` 作为列表预览：
 * 若 `content` 为字符串且能按干净结构提取非空正文返回 `found`，否则（`content` 缺失/非字符串、歧义结构或空正文）
 * 直接返回 `empty` 回退标题，不向后回退到后续轮次。
 * 返回可判别结果以区分「找到正文 / 确认无正文 / 文件不存在」与「读取过程 I/O 出错」。
 */
export async function readTranscriptFirstUserPreview(
  transcriptPath: string,
  options?: { maxBytes?: number; chunkBytes?: number; openFile?: typeof open },
): Promise<TranscriptFirstUserPreviewResult> {
  const maxBytes = Math.max(1, options?.maxBytes ?? PREVIEW_HEAD_MAX_BYTES);
  const chunkBytes = Math.max(1, Math.min(options?.chunkBytes ?? PREVIEW_HEAD_CHUNK_BYTES, maxBytes));
  const openFile = options?.openFile ?? open;
  let handle: Awaited<ReturnType<typeof open>> | undefined;
  try {
    handle = await openFile(transcriptPath, "r");
    const info = await handle.stat();
    if (!info.isFile() || info.size <= 0) {
      return { kind: "empty" };
    }
    const buffer = Buffer.allocUnsafe(chunkBytes);
    const decoder = new StringDecoder("utf8");
    let totalRead = 0;
    let remainder = "";
    let reachedEof = false;

    while (totalRead < maxBytes) {
      const toRead = Math.min(chunkBytes, maxBytes - totalRead);
      const { bytesRead } = await handle.read(buffer, 0, toRead, totalRead);
      if (bytesRead <= 0) {
        reachedEof = true;
        break;
      }
      totalRead += bytesRead;
      remainder += decoder.write(buffer.subarray(0, bytesRead));

      let lineStart = 0;
      let newlineIdx = remainder.indexOf("\n", lineStart);
      while (newlineIdx >= 0) {
        const line = remainder.slice(lineStart, newlineIdx);
        lineStart = newlineIdx + 1;
        const result = inspectFirstUserPreviewLine(line);
        if (result) {
          return result;
        }
        newlineIdx = remainder.indexOf("\n", lineStart);
      }
      if (lineStart > 0) {
        remainder = remainder.slice(lineStart);
      }
    }

    const tail = remainder + decoder.end();
    if (tail && (reachedEof || totalRead >= maxBytes)) {
      const result = inspectFirstUserPreviewLine(tail);
      if (result) {
        return result;
      }
    }
    return { kind: "empty" };
  } catch (error) {
    if (isNotExistError(error)) {
      return { kind: "missing" };
    }
    if ((error as { code?: unknown } | null)?.code === "EISDIR") {
      return { kind: "empty" };
    }
    return {
      kind: "error",
      error: error instanceof Error ? error.message : String(error),
    };
  } finally {
    await handle?.close().catch(() => {});
  }
}

function decodeToolArgs(rawArgs: Record<string, unknown> | undefined): Record<string, unknown> {
  if (!rawArgs) return {};
  const decoded: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(rawArgs)) {
    if (typeof value === "string") {
      try {
        decoded[key] = JSON.parse(value);
        continue;
      } catch {
        // 保留原始字符串。
      }
    }
    decoded[key] = value;
  }
  return decoded;
}

function toolKindForName(name: string): string {
  const lower = name.toLowerCase();
  if (lower === "run_command" || lower === "command_status" || lower === "send_command_input") return "execute";
  if (lower === "edit_file" || lower === "write_file" || lower === "replace_file_content" || lower === "multi_replace_file_content") {
    return "edit";
  }
  if (lower === "read_file" || lower === "view_file" || lower === "view_file_outline" || lower === "view_code_item") {
    return "read";
  }
  if (lower === "search_web" || lower === "grep_search" || lower === "find_by_name") return "search";
  return "other";
}

function toolTitleForCall(name: string, args: Record<string, unknown>): string {
  const summary = typeof args.toolSummary === "string" ? args.toolSummary.trim() : "";
  if (summary) return summary;
  const targetPath = [args.Path, args.TargetFile, args.path, args.file_path].find(
    (v): v is string => typeof v === "string" && v.trim().length > 0,
  );
  if (targetPath) {
    const base = targetPath.split(/[\\/]/).filter(Boolean).pop() ?? targetPath;
    return `${name} ${base}`;
  }
  return name;
}

function parseIsoMs(iso: string | undefined): number | null {
  if (!iso) return null;
  const ms = Date.parse(iso);
  return Number.isFinite(ms) ? ms : null;
}

function genericStatus(step: TranscriptStep): string {
  switch (typeof step.status === "string" ? step.status.toUpperCase() : "") {
    case "DONE": case "COMPLETED": return "completed";
    case "ERROR": case "FAILED": return "failed";
    case "INTERRUPTED": case "CANCELLED": case "CANCELED": return "cancelled";
    case "RUNNING": return "in_progress";
    default: return "unknown";
  }
}

interface PendingToolSlot {
  nativeName: string;
  turnIndex: number;
  itemIndex: number;
  state: AcpToolState;
  lifecycle: NativeToolStepLifecycle;
}

export async function readTranscriptTurns(
  sessionId: string,
  cwd: string,
  transcriptPath: string,
  running = false,
  holderActive = false,
  members: readonly AgySwarmMember[] = [],
  requireComplete = false,
  deferMedia = false,
): Promise<Turn[]> {
  const raw = await readFile(transcriptPath, "utf8");
  const steps: TranscriptStep[] = [];
  for (const line of raw.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    try {
      steps.push(JSON.parse(trimmed) as TranscriptStep);
    } catch {
      if (requireComplete) throw new Error("Incomplete transcript for session resume");
      // 忽略正在写入的末尾半行。
    }
  }

  interface TurnDraft {
    id: string;
    items: ThreadItem[];
    userSeq: number;
    reasoningSeq: number;
    msgSeq: number;
    toolSeq: number;
    startedAtMs: number | null;
    completedAtMs: number | null;
    userStepIndex?: number;
    toolStates: Map<string, AcpToolState>;
    overlapping: string[][];
    toolLifecyclesByItemIndex: Map<number, NativeToolStepLifecycle>;
    terminalStatus?: "failed" | "interrupted";
    errorMessage?: string;
  }

  const turns: TurnDraft[] = [];
  let current: TurnDraft | undefined;
  const pendingTools: PendingToolSlot[] = [];
  let batch: string[] = [];
  let ambiguousGeneric = false;

  const nextTurn = (startedAtMs: number | null): TurnDraft => {
    const index = turns.length + 1;
    const draft: TurnDraft = {
      id: `${sessionId}:turn:${index}`,
      items: [],
      userSeq: 0,
      reasoningSeq: 0,
      msgSeq: 0,
      toolSeq: 0,
      startedAtMs,
      completedAtMs: startedAtMs,
      toolStates: new Map(),
      overlapping: [],
      toolLifecyclesByItemIndex: new Map(),
    };
    turns.push(draft);
    current = draft;
    return draft;
  };

  for (let stepOrder = 0; stepOrder < steps.length; stepOrder += 1) {
    const step = steps[stepOrder]!;
    const stepMs = parseIsoMs(step.created_at);
    if (step.type === "USER_INPUT") {
      pendingTools.length = 0;
      ambiguousGeneric = false;
      const draft = nextTurn(stepMs);
      if (typeof step.step_index === "number") {
        draft.userStepIndex = step.step_index;
      }
      const text = formatTranscriptUserText(step.content ?? "");
      const mediaInputs = deferredMediaInputs(step.media);
      const content: UserInput[] = [];
      if (text) content.push({ type: "text", text, text_elements: [] });
      content.push(...(deferMedia ? mediaInputs : await hydrateMediaInputs(mediaInputs)));
      if (content.length > 0) {
        draft.userSeq += 1;
        draft.items.push({
          type: "userMessage",
          id: draft.userSeq === 1 ? `${draft.id}:user` : `${draft.id}:user:${draft.userSeq}`,
          clientId: null,
          content,
        });
      }
      continue;
    }

    if (step.type === "PLANNER_RESPONSE") {
      const draft = current ?? nextTurn(stepMs);
      if (stepMs !== null) draft.completedAtMs = stepMs;
      const normalizedStatus = typeof step.status === "string" ? step.status.toUpperCase() : "";
      const isCancelledPlanner = isInterruptedStatus(normalizedStatus);
      const isErrorPlanner = normalizedStatus === "ERROR" || normalizedStatus === "FAILED";
      const hasToolCalls = Array.isArray(step.tool_calls) && step.tool_calls.length > 0;
      const hasReplyText = typeof step.content === "string" && step.content.trim().length > 0;
      const isReliableTerminalSuccess =
        (normalizedStatus === "DONE" || normalizedStatus === "COMPLETED")
        && !hasToolCalls
        && hasReplyText;
      if (isCancelledPlanner && draft.terminalStatus !== "failed") {
        draft.terminalStatus = "interrupted";
      } else if (
        !isCancelledPlanner
        && !isErrorPlanner
        && draft.terminalStatus === "failed"
        && isReliableTerminalSuccess
      ) {
        // 仅在收到可靠的原生终态成功标记（DONE/COMPLETED 且含最终回复文本、无未完成工具调用）时，
        // 才清除先前的可恢复中间 ERROR_MESSAGE；非终态/流式/带工具调用的 planner 文本绝不清除失败态（B10）。
        draft.terminalStatus = undefined;
        draft.errorMessage = undefined;
      }
      if (typeof step.thinking === "string" && step.thinking.trim()) {
        draft.reasoningSeq += 1;
        draft.items.push({
          type: "reasoning",
          id: `${draft.id}:reasoning:${draft.reasoningSeq}`,
          summary: [],
          content: [step.thinking.trim()],
        });
      }
      if (typeof step.content === "string" && step.content.trim()) {
        draft.msgSeq += 1;
        draft.items.push({
          type: "agentMessage",
          id: `${draft.id}:msg:${draft.msgSeq}`,
          text: step.content,
          phase: null,
          memoryCitation: null,
          delivery: null,
          questions: null,
        });
      }
      if (Array.isArray(step.tool_calls) && step.tool_calls.length > 0) {
        const turnIndex = turns.length - 1;
        const callBatchSize = step.tool_calls.length;
        const hadInFlightAtCall = pendingTools.length > 0;
        for (const call of step.tool_calls) {
          const name = call.name?.trim() || "tool";
          const args = decodeToolArgs(call.args);
          draft.toolSeq += 1;
          const nativeId = (typeof call.id === "string" && call.id.trim()) || (typeof call.call_id === "string" && call.call_id.trim()) || "";
          const toolCallId = nativeId ? stableToolItemId(draft.id, nativeId) : `${draft.id}:tool:${draft.toolSeq}`;
          const targetPath = [args.Path, args.TargetFile, args.path, args.file_path].find(
            (v): v is string => typeof v === "string" && v.trim().length > 0,
          );
          const state: AcpToolState = {
            toolCallId,
            nativeToolCallId: nativeId,
            title: ["swarm", "start_subagent", "invoke_subagent", "read_board", "swarm_wait", "post_message"].includes(name)
              ? name : toolTitleForCall(name, args),
            kind: toolKindForName(name),
            status: "in_progress",
            rawInput: args,
            ...(targetPath ? { locations: [{ path: targetPath }] } : {}),
          };
          draft.toolStates.set(toolCallId, state);
          const itemIndex = draft.items.length;
          const lifecycle: NativeToolStepLifecycle = {
            callStepOrder: stepOrder,
            callBatchSize,
            hadInFlightAtCall,
            endStepOrder: null,
          };
          draft.toolLifecyclesByItemIndex.set(itemIndex, lifecycle);
          draft.items.push(acpToolToThreadItem(state, cwd, true));
          if (!pendingTools.length) batch = [];
          batch.push(toolCallId);
          if (batch.length === 2) draft.overlapping.push(batch);
          pendingTools.push({ nativeName: name, turnIndex, itemIndex, state, lifecycle });
        }
      }
      continue;
    }

    if (step.type === "GENERIC") {
      if (current && stepMs !== null) current.completedAtMs = stepMs;
      const status = genericStatus(step);
      const terminal = status !== "unknown" && status !== "in_progress";
      if (!terminal) ambiguousGeneric = true;
      const slot = terminal ? pendingTools.shift() : pendingTools[0];
      if (!slot) continue;
      const draft = turns[slot.turnIndex];
      if (!draft) continue;
      if (terminal) {
        slot.lifecycle.endStepOrder = stepOrder;
      }
      const updated: AcpToolState = {
        ...slot.state,
        status,
        rawOutput: typeof step.content === "string" ? step.content : slot.state.rawOutput,
      };
      // GENERIC lacks a call ID. FIFO may preserve the legacy text, but cannot
      // establish a receiver or attribute a board result when calls overlapped.
      const serial = !ambiguousGeneric && slot.lifecycle.callBatchSize === 1
        && !slot.lifecycle.hadInFlightAtCall && !pendingTools.length;
      const delegate = ["swarm", "read_board", "start_subagent", "invoke_subagent"].includes(slot.nativeName);
      if (serial && status === "completed" && delegate && typeof updated.rawOutput === "string") {
        try {
          updated.rawOutput = JSON.parse(updated.rawOutput);
        } catch {
          // 普通输出只在原工具记录展示。
        }
      }
      draft.toolStates.set(updated.toolCallId, updated);
      draft.items[slot.itemIndex] = acpToolToThreadItem(updated, cwd, status === "in_progress");
      continue;
    }

    if (step.type === "ERROR_MESSAGE") {
      const draft = current ?? nextTurn(stepMs);
      if (stepMs !== null) draft.completedAtMs = stepMs;
      draft.terminalStatus = "failed";
      const errText = typeof step.content === "string" ? step.content.trim() : "";
      if (errText) {
        draft.errorMessage = errText;
      }
      continue;
    }

    const normalizedStepStatus = typeof step.status === "string" ? step.status.toUpperCase() : "";
    if (
      current
      && isInterruptedStatus(normalizedStepStatus)
      && current.terminalStatus !== "failed"
    ) {
      current.terminalStatus = "interrupted";
    }
  }

  const lastTurn = turns[turns.length - 1];
  const known = new Set(members.map((row) => row.conversationId));
  const projected = turns.map((draft) => {
    // GENERIC responses have no call ID. Decide ownership only after every
    // receipt in this turn is available, including delayed member discovery.
    if (draft.overlapping.length) {
      const receivers = new Set(known);
      for (const state of draft.toolStates.values()) {
        for (const id of swarmAddChildSessionIds(state, sessionId)) receivers.add(id);
      }
      for (const group of draft.overlapping) {
        const calls = group.map(id => draft.toolStates.get(id)!);
        if (!calls.some(call => parseAgyChildToolCallId(call.nativeToolCallId ?? "", receivers, sessionId))) continue;
        const sameStatus = calls.every(call => call.status === calls[0]!.status);
        for (const call of calls) {
          call.rawOutput = undefined;
          if (!sameStatus) call.status = "unknown";
        }
      }
    }
    const isLastTurn = draft === lastTurn;
    const isActiveTurn = isLastTurn && (running || holderActive);
    const toolsPending = isActiveTurn;
    const finalizedItems = draft.items.map((item, itemIndex) => {
      const state = draft.toolStates.get(item.id);
      const finalized = state ? acpToolToThreadItem(state, cwd, toolsPending, sessionId) : item;
      const lifecycle = draft.toolLifecyclesByItemIndex.get(itemIndex);
      if (lifecycle) {
        nativeToolLifecycleMap.set(finalized, lifecycle);
      }
      return finalized;
    });
    const status: TurnStatus = isActiveTurn ? "inProgress" : (draft.terminalStatus ?? "completed");
    const error =
      !isActiveTurn && status === "failed"
        ? {
            message: draft.errorMessage ?? "Antigravity turn failed",
            codexErrorInfo: null,
            additionalDetails: null,
            misalignment: null,
          }
        : null;
    const startedAt = draft.startedAtMs !== null ? Math.floor(draft.startedAtMs / 1000) : null;
    const completedAt = !isActiveTurn && draft.completedAtMs !== null ? Math.floor(draft.completedAtMs / 1000) : null;
    const durationMs =
      !isActiveTurn && draft.startedAtMs !== null && draft.completedAtMs !== null && draft.completedAtMs >= draft.startedAtMs
        ? draft.completedAtMs - draft.startedAtMs
        : null;
    const turn: Turn = {
      id: draft.id,
      rootTurnId: null,
      items: projectSwarmHistory(sessionId, draft.id, finalizedItems, draft.toolStates, known, isActiveTurn),
      itemsView: "full",
      status,
      error,
      startedAt,
      completedAt,
      durationMs,
    };
    const meta: NativeTranscriptTurnMeta = {
      ...(draft.userStepIndex !== undefined ? { userStepIndex: draft.userStepIndex } : {}),
      ...(draft.startedAtMs !== null ? { userCreatedAtMs: draft.startedAtMs } : {}),
    };
    nativeTurnMetaMap.set(turn, meta);
    return turn;
  });
  return refreshHistoryRosters(sessionId, projected, members, false, copyNativeTranscriptTurnMeta);
}
