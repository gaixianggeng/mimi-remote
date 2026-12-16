import { watch, type FSWatcher } from "node:fs";
import path from "node:path";
import type { TranscriptActivityInfo } from "../agy/transcript.ts";

export type ExternalActivityState = "busy" | "waiting" | "idle";
export type ExternalSyncReason = "ownership" | "transcript_growth" | "released";

export interface ExternalActivityEvent {
  threadId: string;
  reason: ExternalSyncReason;
  externalActivity: ExternalActivityState;
  externallyBusy: boolean;
  holderPid: number | null;
  ownerStatusUpdatedAt: number | null;
  transcriptRevision?: string;
  transcriptUpdatedAt?: number;
  updatedAt?: number;
}

export interface ExternalActivityWatcherOptions {
  /** 当前有客户端订阅的会话集合。 */
  subscribedThreads(): Iterable<string>;
  /** 本适配器自身正在执行回合时跳过外部活动判定，避免与自有流式回合竞争。 */
  hasOwnActiveTurn(threadId: string): boolean;
  /** 是否存在面向全连接的广播通道（常驻模式下即使无订阅也要在释放时通知列表页）。 */
  hasBroadcast?: () => boolean;
  /** 查询会话的外部活动状态（内部已结合 OwnTurnTranscriptWatermark 与进程快照缓存）。 */
  inspect(threadId: string): Promise<TranscriptActivityInfo | undefined>;
  /** 推送外部持有/进度/释放事件。 */
  onEvent(event: ExternalActivityEvent): void;
  log(message: string): void;
  /** 兜底轮询间隔（毫秒），默认 2000ms。 */
  pollMs?: number;
  /** transcript_growth 节流间隔（毫秒），默认 1800ms（符合 1.5s–2s 约定）。 */
  growthThrottleMs?: number;
  /** fs.watch 事件防抖窗口（毫秒），默认 80ms。 */
  fsDebounceMs?: number;
  /** 测试可注入时钟。 */
  now?: () => number;
}

interface WatchedThreadState {
  externallyBusy: boolean;
  observedExternallyBusy: boolean;
  holderPid: number | null;
  ownerStatusUpdatedAt: number | null;
  transcriptPath: string | undefined;
  lastSize: number;
  lastMtimeMs: number;
  lastEmittedRevision: string | undefined;
  lastGrowthEmitAt: number;
  pendingGrowth: boolean;
  throttleTimer: ReturnType<typeof setTimeout> | undefined;
  fileWatcher: FSWatcher | undefined;
  watchedDir: string | undefined;
  fsDebounceTimer: ReturnType<typeof setTimeout> | undefined;
  scanning: Promise<void> | undefined;
  rescan: boolean;
}

const DEFAULT_POLL_MS = 2_000;
const DEFAULT_GROWTH_THROTTLE_MS = 1_800;
const DEFAULT_FS_DEBOUNCE_MS = 80;

/** 仅由字节数与修改时间戳组成的不透明变更令牌，严禁包含本机路径、PID 或正文。 */
export function transcriptRevisionOf(size: number, mtimeMs: number): string {
  const safeSize = Number.isFinite(size) && size > 0 ? Math.floor(size) : 0;
  const safeMtime = Number.isFinite(mtimeMs) && mtimeMs > 0 ? Math.floor(mtimeMs) : 0;
  return `v1:${safeSize}:${safeMtime}`;
}

function isTranscriptFilename(filename: string | Buffer | null | undefined): boolean {
  if (!filename) return true;
  const name = typeof filename === "string" ? filename : filename.toString("utf8");
  return name === "transcript_full.jsonl" || name === "transcript.jsonl";
}

export class ExternalActivityWatcher {
  private readonly entries = new Map<string, WatchedThreadState>();
  private pollTimer: ReturnType<typeof setInterval> | undefined;
  private stopped = false;

  constructor(private readonly options: ExternalActivityWatcherOptions) {}

  private now(): number {
    return this.options.now ? this.options.now() : Date.now();
  }

  private pollMs(): number {
    return this.options.pollMs ?? DEFAULT_POLL_MS;
  }

  private growthThrottleMs(): number {
    return this.options.growthThrottleMs ?? DEFAULT_GROWTH_THROTTLE_MS;
  }

  private fsDebounceMs(): number {
    return this.options.fsDebounceMs ?? DEFAULT_FS_DEBOUNCE_MS;
  }

  private hasBroadcast(): boolean {
    return this.options.hasBroadcast?.() ?? false;
  }

  private subscribedSet(): Set<string> {
    return new Set(this.options.subscribedThreads());
  }

  private createEntry(): WatchedThreadState {
    return {
      externallyBusy: false,
      observedExternallyBusy: false,
      holderPid: null,
      ownerStatusUpdatedAt: null,
      transcriptPath: undefined,
      lastSize: 0,
      lastMtimeMs: 0,
      lastEmittedRevision: undefined,
      lastGrowthEmitAt: 0,
      pendingGrowth: false,
      throttleTimer: undefined,
      fileWatcher: undefined,
      watchedDir: undefined,
      fsDebounceTimer: undefined,
      scanning: undefined,
      rescan: false,
    };
  }

  /**
   * 对齐订阅集合与监听状态：
   * - 新订阅的会话立即进入跟踪，必要时拉一次基线以挂上 logs 目录监听；
   * - 失去所有订阅者的会话立即关闭文件监听与节流计时器；若无广播或不在外部占用态则彻底清理。
   */
  syncTracked(): void {
    if (this.stopped) return;
    const subscribed = this.subscribedSet();
    const newlyTracked: string[] = [];

    for (const threadId of subscribed) {
      let entry = this.entries.get(threadId);
      if (!entry) {
        entry = this.createEntry();
        this.entries.set(threadId, entry);
        newlyTracked.push(threadId);
      } else if (entry.transcriptPath && !entry.fileWatcher) {
        this.ensureDirWatch(threadId, entry, entry.transcriptPath);
      }
    }

    for (const [threadId, entry] of [...this.entries]) {
      if (subscribed.has(threadId)) continue;
      this.clearEntryWatchAndTimers(entry);
      if (!entry.observedExternallyBusy || !this.hasBroadcast()) {
        this.entries.delete(threadId);
      }
    }

    this.syncPollTimer();

    for (const threadId of newlyTracked) {
      void this.scanThread(threadId);
    }
  }

  /**
   * 从 `thread/resume`、`thread/read`、`thread/list` 或并发写冲突中注入已观测到的外部活动状态，
   * 避免重复推送已随 RPC 返回的初始占用态，并立即为活跃会话挂上增量与释放监听。
   */
  observe(threadId: string, info: TranscriptActivityInfo | undefined): void {
    if (this.stopped || !info) return;
    const subscribed = this.subscribedSet().has(threadId);
    const hasFile = Boolean(info.path && info.size > 0);
    const mtimeMs = hasFile && Number.isFinite(info.mtimeMs) && info.mtimeMs > 0 ? Math.floor(info.mtimeMs) : 0;
    const revision = hasFile ? transcriptRevisionOf(info.size, mtimeMs) : undefined;

    if (info.externallyBusy) {
      if (!subscribed && !this.hasBroadcast()) return;
      let entry = this.entries.get(threadId);
      if (!entry) {
        entry = this.createEntry();
        this.entries.set(threadId, entry);
      }
      const wasExternallyBusy = entry.externallyBusy;
      entry.externallyBusy = true;
      entry.observedExternallyBusy = true;
      entry.holderPid = info.holderPid ?? entry.holderPid;
      if (entry.ownerStatusUpdatedAt === null) {
        entry.ownerStatusUpdatedAt = mtimeMs > 0 ? mtimeMs : this.now();
      }
      if (!wasExternallyBusy) {
        if (hasFile) {
          entry.transcriptPath = info.path;
          entry.lastSize = info.size;
          entry.lastMtimeMs = mtimeMs;
          entry.lastEmittedRevision = revision;
        }
        entry.lastGrowthEmitAt = Math.max(entry.lastGrowthEmitAt, this.now());
      } else if (info.path) {
        entry.transcriptPath = info.path;
      }
      if (subscribed && info.path) {
        this.ensureDirWatch(threadId, entry, info.path);
      }
      this.syncPollTimer();
      return;
    }

    // 空闲基线仅对已订阅且当前未处于外部占用态的会话补充路径监听，不吞掉待发出的 released 转换。
    if (!subscribed) return;
    let entry = this.entries.get(threadId);
    if (!entry) {
      entry = this.createEntry();
      this.entries.set(threadId, entry);
    }
    if (!entry.externallyBusy && info.path) {
      entry.transcriptPath = info.path;
      if (hasFile) {
        entry.lastSize = info.size;
        entry.lastMtimeMs = mtimeMs;
      }
      this.ensureDirWatch(threadId, entry, info.path);
    }
    this.syncPollTimer();
  }

  /** 本适配器自身回合正常收尾时重置外部占用态与待发节流，避免把自身写入误报为外部增长。 */
  onOwnTurnSettled(threadId: string): void {
    const entry = this.entries.get(threadId);
    if (!entry) return;
    if (entry.throttleTimer) {
      clearTimeout(entry.throttleTimer);
      entry.throttleTimer = undefined;
    }
    entry.pendingGrowth = false;
    entry.externallyBusy = false;
    entry.observedExternallyBusy = false;
    entry.holderPid = null;
    entry.ownerStatusUpdatedAt = null;
    entry.lastEmittedRevision = undefined;
  }

  /** 立即扫描当前所有被跟踪会话（主要供测试及状态刷新调用）。 */
  async scanNow(): Promise<void> {
    if (this.stopped) return;
    const ids = [...this.entries.keys()];
    await Promise.all(ids.map((id) => this.scanThread(id)));
  }

  stats(): { trackedThreads: number; activeFileWatchers: number; pollActive: boolean } {
    let activeFileWatchers = 0;
    for (const entry of this.entries.values()) {
      if (entry.fileWatcher) activeFileWatchers += 1;
    }
    return {
      trackedThreads: this.entries.size,
      activeFileWatchers,
      pollActive: this.pollTimer !== undefined,
    };
  }

  stop(): void {
    this.stopped = true;
    if (this.pollTimer) {
      clearInterval(this.pollTimer);
      this.pollTimer = undefined;
    }
    for (const entry of this.entries.values()) {
      this.clearEntryWatchAndTimers(entry);
    }
    this.entries.clear();
  }

  private syncPollTimer(): void {
    if (this.stopped || this.entries.size === 0) {
      if (this.pollTimer) {
        clearInterval(this.pollTimer);
        this.pollTimer = undefined;
      }
      return;
    }
    if (this.pollTimer) return;
    this.pollTimer = setInterval(() => {
      void this.scanNow();
    }, this.pollMs());
    this.pollTimer.unref?.();
  }

  private clearEntryWatchAndTimers(entry: WatchedThreadState): void {
    if (entry.fsDebounceTimer) {
      clearTimeout(entry.fsDebounceTimer);
      entry.fsDebounceTimer = undefined;
    }
    if (entry.throttleTimer) {
      clearTimeout(entry.throttleTimer);
      entry.throttleTimer = undefined;
    }
    entry.pendingGrowth = false;
    if (entry.fileWatcher) {
      try {
        entry.fileWatcher.close();
      } catch {
        // 忽略关闭时的平台瞬时错误。
      }
      entry.fileWatcher = undefined;
      entry.watchedDir = undefined;
    }
  }

  private ensureDirWatch(threadId: string, entry: WatchedThreadState, transcriptPath: string): void {
    if (this.stopped || !transcriptPath) return;
    const dir = path.dirname(transcriptPath);
    if (entry.fileWatcher && entry.watchedDir === dir) return;
    if (entry.fileWatcher) {
      try {
        entry.fileWatcher.close();
      } catch {
        // 忽略旧 watcher 关闭异常。
      }
      entry.fileWatcher = undefined;
      entry.watchedDir = undefined;
    }
    try {
      const watcher = watch(dir, (_eventType, filename) => {
        if (!isTranscriptFilename(filename)) return;
        this.scheduleFsScan(threadId);
      });
      watcher.on("error", () => {
        if (entry.fileWatcher === watcher) {
          try {
            watcher.close();
          } catch {
            // ignore
          }
          entry.fileWatcher = undefined;
          entry.watchedDir = undefined;
        }
      });
      entry.fileWatcher = watcher;
      entry.watchedDir = dir;
    } catch {
      // 目录暂不存在时依赖兜底轮询，待目录出现后再补挂。
      entry.fileWatcher = undefined;
      entry.watchedDir = undefined;
    }
  }

  private scheduleFsScan(threadId: string): void {
    if (this.stopped) return;
    const entry = this.entries.get(threadId);
    if (!entry || entry.fsDebounceTimer) return;
    entry.fsDebounceTimer = setTimeout(() => {
      entry.fsDebounceTimer = undefined;
      void this.scanThread(threadId);
    }, this.fsDebounceMs());
    entry.fsDebounceTimer.unref?.();
  }

  private async scanThread(threadId: string): Promise<void> {
    const entry = this.entries.get(threadId);
    if (!entry || this.stopped) return;
    if (entry.scanning) {
      entry.rescan = true;
      await entry.scanning;
      if (entry.scanning) await entry.scanning;
      return;
    }
    const run = this.performScan(threadId, entry).finally(() => {
      entry.scanning = undefined;
      if (!this.stopped && this.entries.get(threadId) === entry && entry.rescan) {
        entry.rescan = false;
        void this.scanThread(threadId);
      }
    });
    entry.scanning = run;
    await run;
  }

  private async performScan(threadId: string, entry: WatchedThreadState): Promise<void> {
    if (this.stopped || this.entries.get(threadId) !== entry) return;
    if (this.options.hasOwnActiveTurn(threadId)) return;

    let info: TranscriptActivityInfo | undefined;
    try {
      info = await this.options.inspect(threadId);
    } catch (error) {
      this.options.log(`agy external activity scan failed thread=${threadId}: ${error instanceof Error ? error.message : String(error)}`);
      return;
    }

    if (this.stopped || this.entries.get(threadId) !== entry) return;
    if (this.options.hasOwnActiveTurn(threadId)) return;

    const isSubscribed = this.subscribedSet().has(threadId);
    const isBusy = Boolean(info?.externallyBusy);
    const hasFile = Boolean(info && info.path && info.size > 0);
    const mtimeMs = hasFile && Number.isFinite(info!.mtimeMs) && info!.mtimeMs > 0 ? Math.floor(info!.mtimeMs) : 0;
    const revision = hasFile ? transcriptRevisionOf(info!.size, mtimeMs) : undefined;

    if (isSubscribed && info?.path) {
      entry.transcriptPath = info.path;
      this.ensureDirWatch(threadId, entry, info.path);
    }

    // 1) 空闲 -> 外部占用开始
    if (!entry.externallyBusy && isBusy) {
      entry.externallyBusy = true;
      entry.observedExternallyBusy = true;
      entry.holderPid = info?.holderPid ?? null;
      entry.ownerStatusUpdatedAt = mtimeMs > 0 ? mtimeMs : this.now();
      if (hasFile) {
        entry.lastSize = info!.size;
        entry.lastMtimeMs = mtimeMs;
        entry.lastEmittedRevision = revision;
      }
      if (entry.throttleTimer) {
        clearTimeout(entry.throttleTimer);
        entry.throttleTimer = undefined;
      }
      entry.pendingGrowth = false;
      entry.lastGrowthEmitAt = this.now();
      this.options.onEvent({
        threadId,
        reason: "ownership",
        externalActivity: "busy",
        externallyBusy: true,
        holderPid: entry.holderPid,
        ownerStatusUpdatedAt: entry.ownerStatusUpdatedAt,
        ...(revision ? { transcriptRevision: revision } : {}),
        ...(mtimeMs > 0 ? { transcriptUpdatedAt: mtimeMs, updatedAt: Math.floor(mtimeMs / 1000) } : {}),
      });
      return;
    }

    // 2) 外部占用 -> 释放
    if (entry.externallyBusy && !isBusy) {
      if (entry.throttleTimer) {
        clearTimeout(entry.throttleTimer);
        entry.throttleTimer = undefined;
      }
      entry.pendingGrowth = false;
      entry.externallyBusy = false;
      entry.observedExternallyBusy = false;
      entry.holderPid = null;
      entry.ownerStatusUpdatedAt = null;
      if (hasFile) {
        entry.lastSize = info!.size;
        entry.lastMtimeMs = mtimeMs;
        entry.lastEmittedRevision = revision;
      }
      this.options.onEvent({
        threadId,
        reason: "released",
        externalActivity: "idle",
        externallyBusy: false,
        holderPid: null,
        ownerStatusUpdatedAt: null,
        ...(revision ? { transcriptRevision: revision } : {}),
        ...(mtimeMs > 0 ? { transcriptUpdatedAt: mtimeMs, updatedAt: Math.floor(mtimeMs / 1000) } : {}),
      });
      if (!isSubscribed) {
        this.clearEntryWatchAndTimers(entry);
        this.entries.delete(threadId);
        this.syncPollTimer();
      }
      return;
    }

    // 3) 持续外部占用：仅在文件字节数变化且存在订阅者时，节流推送 transcript_growth
    if (entry.externallyBusy && isBusy) {
      if (info?.holderPid !== undefined) {
        entry.holderPid = info.holderPid;
      }
      if (hasFile && info!.size !== entry.lastSize) {
        entry.lastSize = info!.size;
        entry.lastMtimeMs = mtimeMs;
        if (isSubscribed && revision && revision !== entry.lastEmittedRevision) {
          this.scheduleOrEmitGrowth(threadId, entry);
        }
      }
      return;
    }

    // 4) 持续空闲：只刷新静默基线，0 推送
    if (hasFile) {
      entry.lastSize = info!.size;
      entry.lastMtimeMs = mtimeMs;
    }
  }

  private scheduleOrEmitGrowth(threadId: string, entry: WatchedThreadState): void {
    const now = this.now();
    const throttleMs = this.growthThrottleMs();
    const elapsed = now - entry.lastGrowthEmitAt;
    if (elapsed >= throttleMs) {
      this.emitGrowthNow(threadId, entry);
      return;
    }
    entry.pendingGrowth = true;
    if (entry.throttleTimer) return;
    const delay = Math.max(1, throttleMs - elapsed);
    entry.throttleTimer = setTimeout(() => {
      entry.throttleTimer = undefined;
      if (this.stopped || this.entries.get(threadId) !== entry) return;
      if (!entry.pendingGrowth || !entry.externallyBusy) return;
      if (this.options.hasOwnActiveTurn(threadId) || !this.subscribedSet().has(threadId)) return;
      this.emitGrowthNow(threadId, entry);
    }, delay);
    entry.throttleTimer.unref?.();
  }

  private emitGrowthNow(threadId: string, entry: WatchedThreadState): void {
    if (entry.throttleTimer) {
      clearTimeout(entry.throttleTimer);
      entry.throttleTimer = undefined;
    }
    entry.pendingGrowth = false;
    if (entry.lastSize <= 0) return;
    const revision = transcriptRevisionOf(entry.lastSize, entry.lastMtimeMs);
    if (revision === entry.lastEmittedRevision) return;
    entry.lastEmittedRevision = revision;
    entry.lastGrowthEmitAt = this.now();
    this.options.onEvent({
      threadId,
      reason: "transcript_growth",
      externalActivity: "busy",
      externallyBusy: true,
      holderPid: entry.holderPid,
      ownerStatusUpdatedAt: entry.ownerStatusUpdatedAt,
      transcriptRevision: revision,
      ...(entry.lastMtimeMs > 0
        ? { transcriptUpdatedAt: entry.lastMtimeMs, updatedAt: Math.floor(entry.lastMtimeMs / 1000) }
        : {}),
    });
  }
}
