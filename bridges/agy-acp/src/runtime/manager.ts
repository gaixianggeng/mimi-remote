import type { AcpPlanEntry } from "../acp/types.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { notificationFrame, RpcError, type OutboundFrame } from "@mimi/appserver-kit/rpc/frames.ts";
import type { Session } from "@mimi/appserver-kit/session/session.ts";
import { logger } from "../util/logging.ts";
import { isSafeSessionId, type AgySessionOrigin } from "../agy/env.ts";
import { SessionModels } from "./sessionModels.ts";
import type { AcpClient } from "../acp/client.ts";
import type { AcpAvailableCommand, AcpSessionOpenResult } from "../acp/types.ts";
import type { PersistedToolMapping, SteerIdentityRecord } from "../agy/overlay.ts";
import { unavailableAgyRateLimits } from "../agy/rateLimits.ts";
import type { OwnTurnTranscriptWatermark, TranscriptActivityInfo, TranscriptSnapshotResult, TranscriptTurnSnapshot } from "../agy/transcript.ts";
import { desktopOwnerSummary } from "../handlers/threads.ts";
import { ExternalActivityWatcher, type ExternalActivityEvent } from "./externalWatcher.ts";
import type { AgyRunSettings } from "./settings.ts";
import { ThreadRuntime, type RuntimeHost } from "./threadRuntime.ts";

export { unavailableAgyRateLimits };

interface PendingRequest {
  threadId: string;
  method: string;
  params: Record<string, unknown>;
  resolve(value: unknown): void;
  reject(error: Error): void;
}

export interface ManagerOptions {
  swarmRoster?: RuntimeHost["swarmRoster"];
  acquireClient(appDataDirName?: string, replaySessionId?: string): Promise<AcpClient>;
  releaseClient(client: AcpClient, appDataDirName?: string): void;
  retireClient(client: AcpClient, appDataDirName?: string): Promise<void>;
  idleCloseMs?: number;
  externalWritePollMs?: number;
  steerHandoffTimeoutMs?: number;
  onSessionOpen?: (openResult: AcpSessionOpenResult) => void;
  onAvailableCommands?: (cwd: string, commands: AcpAvailableCommand[]) => void;
  onOwnTurnWatermark?: (threadId: string, watermark: OwnTurnTranscriptWatermark | null) => void;
  onTurnPersisted?: (
    threadId: string,
    patch: {
      preview?: string;
      updatedAt?: number;
      turnOutcome?: { turnId: string; status: "failed" | "interrupted"; error?: string | null };
      steerIdentityUpdate?: {
        attemptId: string;
        turnId: string;
        afterPersistedTurnCount: number;
        entry: SteerIdentityRecord;
      };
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
        steerIdentities?: SteerIdentityRecord[];
      };
      toolMappings?: { turnId: string; entries: PersistedToolMapping[] };
      ownTurnWatermark?: OwnTurnTranscriptWatermark | null;
    },
  ) => void;
  reserveTurnAttempt?: (
    threadId: string,
    info: {
      minTurnOrdinal: number;
      afterPersistedTurnCount: number;
      promptText: string;
      promptHash?: string;
      promptTruncated?: boolean;
      clientId?: string;
      startedAtMs?: number;
    },
  ) => Promise<{ turnId: string; attemptId: string }>;
  projectReplay?: RuntimeHost["projectReplay"];
  historyForResume?: RuntimeHost["historyForResume"];
  existingTurnCount?: RuntimeHost["existingTurnCount"];
  existingTurnInfo?: RuntimeHost["existingTurnInfo"];
  hasCustomTitle?: (threadId: string) => boolean;
  inspectTranscriptState?: (threadId: string, poll?: boolean) => Promise<TranscriptSnapshotResult | TranscriptTurnSnapshot | undefined>;
  externalActivity?: (threadId: string, options?: { bypassProcessCache?: boolean }) => Promise<TranscriptActivityInfo | undefined>;
  /** 面向全部已附着连接的广播通道（常驻模式下由 main 接到 SessionRegistry.publishAll）。 */
  broadcast?: (frame: OutboundFrame, subscribers: Iterable<Session>) => void;
  log?: (message: string) => void;
  /** 外部占用与 transcript 变化兜底轮询间隔（毫秒）。 */
  externalActivityPollMs?: number;
  /** 外部 transcript_growth 通知节流窗口（毫秒）。 */
  transcriptGrowthThrottleMs?: number;
  /** fs.watch 事件防抖窗口（毫秒）。 */
  transcriptWatchDebounceMs?: number;
}

export class ThreadManager {
  private readonly forking = new Set<string>();
  private readonly runtimes = new Map<string, ThreadRuntime>();
  private readonly subscribers = new Map<string, Set<Session>>();
  private readonly subscriptions = new Map<Session, Set<string>>();
  private readonly pending = new Map<string, PendingRequest>();
  private readonly turnClientIds = new Map<string, string>();
  private counter = 0;
  private readonly host: RuntimeHost;
  private readonly externalWatcher: ExternalActivityWatcher;

  constructor(private readonly options: ManagerOptions) {
    this.host = {
      swarmRoster: options.swarmRoster,
      publish: (threadId, method, params) => this.publish(threadId, method, params),
      request: (threadId, method, params, signal) => this.request(threadId, method, params, signal),
      acquireClient: options.acquireClient,
      releaseClient: options.releaseClient,
      retireClient: options.retireClient,
      idleCloseMs: options.idleCloseMs ?? 10 * 60_000,
      ...(options.externalWritePollMs !== undefined ? { externalWritePollMs: options.externalWritePollMs } : {}),
      ...(options.steerHandoffTimeoutMs !== undefined ? { steerHandoffTimeoutMs: options.steerHandoffTimeoutMs } : {}),
      onSessionOpen: options.onSessionOpen,
      onAvailableCommands: options.onAvailableCommands,
      onTitleUpdated: (threadId, title) => {
        if (!this.options.hasCustomTitle?.(threadId)) {
          this.titleChanged(threadId, title);
        }
      },
      onOwnTurnWatermark: options.onOwnTurnWatermark,
      onTurnPersisted: options.onTurnPersisted,
      reserveTurnAttempt: options.reserveTurnAttempt,
      projectReplay: options.projectReplay,
      historyForResume: options.historyForResume,
      existingTurnCount: options.existingTurnCount,
      existingTurnInfo: options.existingTurnInfo,
      recordTurnClientId: (turnId, clientId) => this.recordTurnClientId(turnId, clientId),
      inspectTranscriptState: options.inspectTranscriptState,
      externalActivity: options.externalActivity,
      onExternalActivityObserved: (threadId, info) => this.observeExternalActivity(threadId, info),
      onOwnTurnSettled: (threadId) => this.externalWatcher.onOwnTurnSettled(threadId),
    };
    this.externalWatcher = new ExternalActivityWatcher({
      subscribedThreads: () => this.subscribedThreadIds(),
      hasOwnActiveTurn: (threadId) => this.runtimes.get(threadId)?.isBusy() ?? false,
      hasBroadcast: () => Boolean(this.options.broadcast),
      inspect: (threadId) => this.options.externalActivity?.(threadId) ?? Promise.resolve(undefined),
      onEvent: (event) => this.handleExternalActivityEvent(event),
      log: options.log ?? ((message) => logger.debug("agy.external_watcher", { message })),
      ...(options.externalActivityPollMs !== undefined ? { pollMs: options.externalActivityPollMs } : {}),
      ...(options.transcriptGrowthThrottleMs !== undefined ? { growthThrottleMs: options.transcriptGrowthThrottleMs } : {}),
      ...(options.transcriptWatchDebounceMs !== undefined ? { fsDebounceMs: options.transcriptWatchDebounceMs } : {}),
    });
  }

  clientIdForTurn(turnId: string): string | undefined {
    return this.turnClientIds.get(turnId);
  }

  private recordTurnClientId(turnId: string, clientId: string): void {
    this.turnClientIds.delete(turnId);
    this.turnClientIds.set(turnId, clientId);
    while (this.turnClientIds.size > 500) {
      const oldest = this.turnClientIds.keys().next().value;
      if (!oldest) break;
      this.turnClientIds.delete(oldest);
    }
  }

  get(threadId: string): ThreadRuntime | undefined {
    return this.runtimes.get(threadId);
  }

  inMemorySessionSnapshots(originFor: (dir?: string) => AgySessionOrigin) {
    const out = new Map<string, Pick<ThreadRuntime, "cwd" | "createdAt" | "updatedAt" | "title"> & { origin: AgySessionOrigin }>();
    for (const [id, runtime] of this.runtimes) {
      out.set(id, {
        origin: originFor(runtime.appDataDirName),
        cwd: runtime.cwd,
        createdAt: runtime.createdAt,
        updatedAt: runtime.updatedAt,
        title: runtime.title,
      });
    }
    return out;
  }

  liveTurns(threadId: string): Turn[] | undefined {
    return this.runtimes.get(threadId)?.liveHistoryTurns();
  }

  liveCommands(cwd: string): AcpAvailableCommand[] | undefined {
    for (const runtime of this.runtimes.values()) {
      if (runtime.cwd === cwd) {
        const cmds = runtime.liveCommands();
        if (cmds && cmds.length > 0) return cmds;
      }
    }
    return undefined;
  }

  async createNew(cwd: string, settings: AgyRunSettings): Promise<ThreadRuntime> {
    const runtime = new ThreadRuntime("", cwd, this.host, settings, false, null);
    const sessionId = await runtime.initializeNewSession();
    this.runtimes.set(sessionId, runtime);
    return runtime;
  }

  assertNotForking(id: string): void {
    if (this.forking.has(id)) throw RpcError.invalidParams("正在复制 Antigravity 会话，请稍后重试。");
  }

  async forkCli(sourceId: string, cwd: string, settings: AgyRunSettings, verifySource: () => Promise<void>): Promise<ThreadRuntime> {
    this.assertNotForking(sourceId);
    this.forking.add(sourceId);
    try {
      // fork 可能已经产生副作用，不能通过带断线重试的只读 use() 重发。
      const client = await this.host.acquireClient();
      try {
        await verifySource();
        if (this.runtimes.get(sourceId)?.isBusy()) throw RpcError.invalidParams("请等待当前回合结束后再复制。");
        const opened = await client.sessionFork(sourceId, cwd);
        const id = opened?.sessionId;
        if (!id || typeof id !== "string" || !isSafeSessionId(id) || id === sourceId || this.runtimes.has(id)) {
          throw RpcError.invalidParams("未确认 Antigravity 副本，请刷新会话列表。");
        }
        const selected = new SessionModels(opened);
        // fork 不回放历史。以已落盘会话登记，历史照常走 transcript 或一次 load，不能把空数组当成完整历史。
        const runtime = this.openExisting(id, cwd, {
          ...settings, model: selected.model, effort: selected.effort,
        }, null);
        await client.sessionClose(id).catch(() => {});
        return runtime;
      } finally {
        this.host.releaseClient?.(client);
      }
    } finally {
      this.forking.delete(sourceId);
    }
  }

  openExisting(
    threadId: string,
    cwd: string,
    settings: AgyRunSettings,
    title: string | null,
    appDataDirName?: string,
    initialTimestamps?: { createdAt?: number; updatedAt?: number },
    preserveExistingMode = false,
  ): ThreadRuntime {
    const existing = this.runtimes.get(threadId);
    if (existing) {
      if (title && !existing.title) existing.title = title;
      return existing;
    }
    const created = new ThreadRuntime(
      threadId,
      cwd,
      this.host,
      settings,
      true,
      title,
      appDataDirName,
      initialTimestamps,
      preserveExistingMode,
    );
    this.runtimes.set(threadId, created);
    return created;
  }

  subscribe(threadId: string, session: Session, initialExternalActivity?: TranscriptActivityInfo): void {
    let subs = this.subscribers.get(threadId);
    if (!subs) {
      subs = new Set();
      this.subscribers.set(threadId, subs);
    }
    const alreadySubscribed = subs.has(session);
    subs.add(session);
    let threads = this.subscriptions.get(session);
    if (!threads) {
      threads = new Set();
      this.subscriptions.set(session, threads);
    }
    threads.add(threadId);

    if (!alreadySubscribed) {
      for (const [id, pending] of this.pending) {
        if (pending.threadId === threadId) {
          session.publishRequest(id, pending.method, pending.params);
        }
      }
    }
    if (initialExternalActivity) {
      this.externalWatcher.observe(threadId, initialExternalActivity);
    }
    this.externalWatcher.syncTracked();
  }

  unsubscribeSession(session: Session): void {
    const threads = this.subscriptions.get(session);
    if (!threads) return;
    this.subscriptions.delete(session);
    for (const threadId of threads) {
      const subs = this.subscribers.get(threadId);
      if (!subs) continue;
      subs.delete(session);
      if (subs.size === 0) this.subscribers.delete(threadId);
    }
    this.externalWatcher.syncTracked();
  }

  observeExternalActivity(threadId: string, info: TranscriptActivityInfo | undefined): void {
    this.externalWatcher.observe(threadId, info);
  }

  scanExternalActivityNow(): Promise<void> {
    return this.externalWatcher.scanNow();
  }

  externalWatcherStats(): { trackedThreads: number; activeFileWatchers: number; pollActive: boolean } {
    return this.externalWatcher.stats();
  }

  private *subscribedThreadIds(): Iterable<string> {
    for (const [threadId, subs] of this.subscribers) {
      if (subs.size > 0) yield threadId;
    }
  }

  private handleExternalActivityEvent(event: ExternalActivityEvent): void {
    if (this.runtimes.get(event.threadId)?.isBusy()) return;
    const subscribers = this.subscribers.get(event.threadId) ?? new Set<Session>();
    let params: Record<string, unknown>;
    if (event.externallyBusy) {
      const ownerTs = event.ownerStatusUpdatedAt ?? event.transcriptUpdatedAt ?? Date.now();
      params = {
        threadId: event.threadId,
        status: { type: "active", activeFlags: [] },
        canAcceptDirectInput: false,
        claudeOwner: desktopOwnerSummary(ownerTs, event.holderPid),
        externalActivity: event.externalActivity,
        externalSyncReason: event.reason,
        ...(event.transcriptRevision ? { transcriptRevision: event.transcriptRevision } : {}),
        ...(event.transcriptUpdatedAt !== undefined ? { transcriptUpdatedAt: event.transcriptUpdatedAt } : {}),
        ...(event.updatedAt !== undefined ? { updatedAt: event.updatedAt } : {}),
      };
    } else {
      const hasLive = this.runtimes.get(event.threadId)?.hasLiveProcess() ?? false;
      params = {
        threadId: event.threadId,
        status: hasLive ? { type: "idle" } : { type: "notLoaded" },
        canAcceptDirectInput: true,
        claudeOwner: null,
        externalActivity: "idle",
        externalSyncReason: "released",
        ...(event.transcriptRevision ? { transcriptRevision: event.transcriptRevision } : {}),
        ...(event.transcriptUpdatedAt !== undefined ? { transcriptUpdatedAt: event.transcriptUpdatedAt } : {}),
        ...(event.updatedAt !== undefined ? { updatedAt: event.updatedAt } : {}),
      };
    }
    const frame = notificationFrame("thread/status/changed", params);
    if (event.reason === "transcript_growth") {
      for (const session of subscribers) {
        session.publish(frame);
      }
      return;
    }
    if (this.options.broadcast) {
      this.options.broadcast(frame, subscribers);
    } else {
      for (const session of subscribers) {
        session.publish(frame);
      }
    }
  }

  titleChanged(threadId: string, title: string): void {
    const runtime = this.runtimes.get(threadId);
    if (runtime) runtime.title = title;
    this.publish(threadId, "thread/name/updated", { threadId, threadName: title });
  }

  loadedThreadIds(): string[] {
    return [...this.runtimes.values()]
      .filter((runtime) => runtime.isLoaded())
      .map((runtime) => runtime.threadId)
      .sort();
  }

  hasBusyTurnInDirectory(appDataDirName: string): boolean {
    for (const runtime of this.runtimes.values()) {
      if (runtime.appDataDirName === appDataDirName && runtime.isBusy()) return true;
    }
    return false;
  }

  isSessionBusy(session: Session): boolean {
    for (const threadId of this.subscriptions.get(session) ?? []) {
      if (this.runtimes.get(threadId)?.isBusy()) return true;
    }
    return false;
  }

  publish(threadId: string, method: string, params: Record<string, unknown>): void {
    const frame = notificationFrame(method, params);
    for (const session of this.subscribers.get(threadId) ?? []) {
      session.publish(frame);
    }
  }

  broadcast(method: string, params: Record<string, unknown>): void {
    const frame = notificationFrame(method, params);
    for (const session of this.subscriptions.keys()) {
      session.publish(frame);
    }
  }

  private request(threadId: string, method: string, params: Record<string, unknown>, signal: AbortSignal): Promise<unknown> {
    const id = `mimi-agy-${++this.counter}`;
    logger.debug("agy.approval.request", { id, method, thread: threadId });
    return new Promise((resolve, reject) => {
      this.pending.set(id, { threadId, method, params, resolve, reject });
      for (const session of this.subscribers.get(threadId) ?? []) {
        session.publishRequest(id, method, params);
      }
      signal.addEventListener("abort", () => this.settle(id, { error: new Error("request aborted") }), { once: true });
    });
  }

  handleClientResponse(session: Session, generation: number, frame: Record<string, unknown>): void {
    const id = String(frame.id);
    if (!this.pending.has(id) || !session.isCurrent(generation) || !session.hasOutstanding(id)) {
      return;
    }
    if ("error" in frame) this.settle(id, { error: new Error(JSON.stringify(frame.error)) });
    else this.settle(id, { result: frame.result });
  }

  private settle(id: string, outcome: { result?: unknown; error?: Error }): void {
    const req = this.pending.get(id);
    if (!req) return;
    this.pending.delete(id);
    for (const session of this.subscribers.get(req.threadId) ?? []) {
      session.resolveRequest(id);
    }
    if (outcome.error) req.reject(outcome.error);
    else req.resolve(outcome.result);
    this.publish(req.threadId, "serverRequest/resolved", { threadId: req.threadId, requestId: id });
  }

  async closeAll(): Promise<void> {
    this.externalWatcher.stop();
    await Promise.all([...this.runtimes.values()].map((runtime) => runtime.close()));
    this.runtimes.clear();
  }
}
