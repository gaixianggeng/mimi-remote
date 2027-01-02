import { nextFreshnessMark } from "../util/freshness.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import type { DesktopSpawnIndex } from "./desktopSpawns.ts";
import type { ClaudeTaskProgress } from "./taskProgress.ts";
import { projectHistory, withRuntimeProgress, type HistoryProjection } from "./history.ts";
import type { Overlay } from "./overlay.ts";
import type { ClaudeSessions, SessionInfo } from "./sdk.ts";
import type { ActivityClock, TranscriptIndex, WorkingDirectories } from "./transcripts.ts";

export interface SessionRecord {
  id: string;
  /** 协议要求是字符串；确实读不到时为空串，网关和 iOS 都按缺失处理。 */
  cwd: string;
  name: string | null;
  preview: string;
  /** Unix 秒。 */
  createdAt: number;
  /** Unix 秒；最后一条对话消息的时间，不是文件修改时间。 */
  updatedAt: number;
  gitBranch: string | null;
  path: string | null;
  archived: boolean;
  /** Claude 桌面版记录的派生来源（父会话 ID）；只用于列表分组展示，不参与权限。 */
  spawnedFromId: string | null;
}

export interface CatalogDeps {
  sessions: ClaudeSessions;
  transcripts: TranscriptIndex;
  activity: ActivityClock;
  directories: WorkingDirectories;
  overlay: Overlay;
  /** 缺省时不读桌面版元数据，所有会话都没有派生来源。 */
  desktopSpawns?: DesktopSpawnIndex;
}

const toSeconds = (ms: number) => Math.floor(ms / 1000);

/** 会话目录：每次都从 Claude Code 自己的数据读取，不保存第二份目录。 */
export class Catalog {
  constructor(private readonly deps: CatalogDeps) {}

  /**
   * `dirs` 为空时列出全部会话；否则按仓库列出——目录在 Git 仓库内时包含同仓
   * 所有 worktree 的会话（与 SDK `listSessions({ dir })` 的语义一致）。
   */
  async list(dirs: readonly string[] | undefined, archived?: boolean): Promise<SessionRecord[]> {
    await this.prepare();
    const infos = dirs?.length
      ? (await Promise.all(dirs.map((dir) => this.deps.sessions.list({ dir })))).flat()
      : await this.deps.sessions.list({});
    const unique = new Map<string, SessionInfo>();
    for (const info of infos) {
      if (archived !== undefined && this.isArchived(info) !== archived) continue;
      if (!unique.has(info.sessionId)) unique.set(info.sessionId, info);
    }
    return Promise.all([...unique.values()].map((info) => this.toRecord(info)));
  }

  async get(sessionId: string, fresh = false): Promise<SessionRecord | undefined> {
    if (fresh) await this.deps.transcripts.refreshSince(nextFreshnessMark());
    await this.prepare();
    const info = await this.deps.sessions.info(sessionId);
    return info ? this.toRecord(info) : undefined;
  }

  private async prepare(): Promise<void> {
    await Promise.all([this.deps.overlay.load(), this.deps.transcripts.refresh(), this.deps.desktopSpawns?.refresh()]);
  }

  /** SDK 0.3.353 起支持原生 archived 标记；存在明确值时优先遵循，否则回退 Mimi 本地覆盖层。 */
  private isArchived(info: SessionInfo): boolean {
    if (typeof info.archived === "boolean") return info.archived;
    return this.deps.overlay.isArchived(info.sessionId);
  }

  private async toRecord(info: SessionInfo): Promise<SessionRecord> {
    const file = this.deps.transcripts.get(info.sessionId);
    const activityMs = file ? await this.deps.activity.lastActivityMs(file) : undefined;
    const updatedMs = activityMs ?? info.lastModified;
    // SDK 不带 dir 时只看 transcript 头部，首条消息带图会漏掉 cwd（#722）。
    const cwd = info.cwd || (file ? await this.deps.directories.firstCwd(file) : undefined);
    return {
      id: info.sessionId,
      cwd: cwd ?? "",
      // customTitle 同时涵盖 /rename 与 Claude 自动生成的标题；没有标题时 summary
      // 退化为提问原文，只能当 preview，不能冒充标题。
      name: info.customTitle?.trim() || null,
      preview: info.firstPrompt?.trim() || info.summary?.trim() || "",
      createdAt: toSeconds(info.createdAt ?? updatedMs),
      updatedAt: toSeconds(updatedMs),
      gitBranch: info.gitBranch ?? null,
      path: file?.path ?? null,
      archived: this.isArchived(info),
      spawnedFromId: this.deps.overlay.spawnedFrom(info.sessionId)
        ?? this.deps.desktopSpawns?.parentOf(info.sessionId)
        ?? null,
    };
  }
}

const HISTORY_CACHE_SIZE = 8;

/** 历史按 transcript 大小缓存：文件没变就不重新解析，分页请求不会反复读大文件。 */
export class HistoryStore {
  private readonly cache = new Map<string, { size: number; running: boolean; holderActive: boolean; history: HistoryProjection }>();
  /** 同一会话、同一文件大小与状态的在途读取；并发的冷请求共用一次读取和投影（#913）。 */
  private readonly inflight = new Map<string, Promise<HistoryProjection>>();
  private readonly projections = new WeakMap<Turn[], {
    runtime: WeakRef<ClaudeTaskProgress>; revision: number; turns: Turn[];
  }>();

  constructor(private readonly deps: Pick<CatalogDeps, "sessions" | "transcripts" | "overlay"> & {
    progress?: (session: string) => ClaudeTaskProgress | undefined;
  }) {}

  /**
   * `running`：会话仍有 turn 在运行，最后一轮没有结果的工具调用显示为进行中。
   * `holderActive`：别处持有方正在执行或等确认，只让这些工具调用保持进行中，不改回合状态。
   */
  async turns(sessionId: string, running = false, holderActive = false): Promise<Turn[]> {
    const { turns } = await this.cachedHistory(sessionId, running, holderActive);
    const runtime = this.deps.progress?.(sessionId);
    if (!runtime?.revision) return turns;
    const cached = this.projections.get(turns);
    if (cached && cached.runtime.deref() === runtime && cached.revision === runtime.revision) return cached.turns;
    const projected = withRuntimeProgress(turns, runtime);
    this.projections.set(turns, { runtime: new WeakRef(runtime), revision: runtime.revision, turns: projected });
    return projected;
  }

  async previousTasks(sessionId: string) {
    return (await this.cachedHistory(sessionId, false, false)).tasks;
  }

  private async cachedHistory(sessionId: string, running: boolean, holderActive: boolean): Promise<HistoryProjection> {
    await Promise.all([this.deps.transcripts.refresh(), this.deps.overlay.load()]);
    const size = this.deps.transcripts.get(sessionId)?.size ?? -1;
    const cached = this.cache.get(sessionId);
    if (cached && cached.size === size && cached.running === running && cached.holderActive === holderActive && size >= 0) {
      this.cache.delete(sessionId);
      this.cache.set(sessionId, cached);
      return cached.history;
    }
    const key = JSON.stringify([sessionId, size, running, holderActive]);
    const pending = this.inflight.get(key);
    if (pending) return pending;
    const load = this.load(sessionId, size, running, holderActive);
    this.inflight.set(key, load);
    try {
      return await load;
    } finally {
      // 失败也要清掉，下一次请求重新读取。
      if (this.inflight.get(key) === load) this.inflight.delete(key);
    }
  }

  private async load(sessionId: string, size: number, running: boolean, holderActive: boolean): Promise<HistoryProjection> {
    const messages = await this.deps.sessions.messages(sessionId);
    const history = projectHistory(messages, {
      sessionId,
      running,
      holderActive,
      isMimiTaskProposal: (proposalId) => this.deps.overlay.isTaskProposal(sessionId, proposalId),
    });
    // 文件变长后发起的读取可能先完成；迟到的旧版本结果只返回给自己的调用方，不覆盖缓存。
    const current = this.cache.get(sessionId);
    if (current && current.size > size) return history;
    this.cache.delete(sessionId);
    this.cache.set(sessionId, { size, running, holderActive, history });
    while (this.cache.size > HISTORY_CACHE_SIZE) {
      const oldest = this.cache.keys().next().value;
      if (oldest === undefined) break;
      this.cache.delete(oldest);
    }
    return history;
  }
}
