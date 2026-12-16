// 针对「当前有 App 订阅且处于电脑端持有态」的 Claude 会话，轻量监听其 transcript 文件增长：
// fs.watch 负责毫秒级响应，轻量 stat 轮询兜底，防抖 + 节流合并突发写入；文件字节数未变时 0 推送。
import { watch, type FSWatcher } from "node:fs";
import { stat } from "node:fs/promises";

export interface TranscriptFileMeta {
  path: string;
  size: number;
  mtimeMs: number;
}

export interface TranscriptGrowthEvent {
  threadId: string;
  path: string;
  size: number;
  mtimeMs: number;
  transcriptRevision: string;
  transcriptUpdatedAt: number;
}

export interface TranscriptGrowthWatcherOptions {
  /** 解析会话对应的 transcript 文件路径与元数据。 */
  resolveFile(threadId: string, forceRefresh?: boolean): Promise<TranscriptFileMeta | undefined>;
  /** 文件字节数发生变化并经过节流窗口后的回调。 */
  onGrowth(event: TranscriptGrowthEvent): Promise<void> | void;
  log(message: string): void;
  /** 轻量 stat 兜底轮询间隔（毫秒），默认 2000ms。 */
  pollMs?: number;
  /** 推送节流间隔（毫秒），默认 1800ms（符合 1.5s–2s 约定）。 */
  throttleMs?: number;
  /** fs.watch 突发写入防抖窗口（毫秒），默认 80ms。 */
  debounceMs?: number;
  /** 测试可注入时钟。 */
  now?: () => number;
}

interface WatchedTranscriptEntry {
  filePath: string | undefined;
  initialized: boolean;
  lastSize: number;
  lastMtimeMs: number;
  lastEmittedRevision: string | undefined;
  lastEmitAt: number;
  pendingEmit: boolean;
  watcher: FSWatcher | undefined;
  pollTimer: ReturnType<typeof setInterval> | undefined;
  debounceTimer: ReturnType<typeof setTimeout> | undefined;
  throttleTimer: ReturnType<typeof setTimeout> | undefined;
  checking: Promise<void> | undefined;
  recheck: boolean;
}

const DEFAULT_POLL_MS = 2_000;
const DEFAULT_THROTTLE_MS = 1_800;
const DEFAULT_DEBOUNCE_MS = 80;

/** 仅由字节数与修改时间戳组成的不透明变更令牌，严禁包含本机路径、PID 或正文。 */
export function transcriptRevisionOf(size: number, mtimeMs: number): string {
  const safeSize = Number.isFinite(size) && size > 0 ? Math.floor(size) : 0;
  const safeMtime = Number.isFinite(mtimeMs) && mtimeMs > 0 ? Math.floor(mtimeMs) : 0;
  return `v1:${safeSize}:${safeMtime}`;
}

export class TranscriptGrowthWatcher {
  private readonly entries = new Map<string, WatchedTranscriptEntry>();
  private stopped = false;

  constructor(private readonly options: TranscriptGrowthWatcherOptions) {}

  private now(): number {
    return this.options.now ? this.options.now() : Date.now();
  }

  private pollMs(): number {
    return this.options.pollMs ?? DEFAULT_POLL_MS;
  }

  private throttleMs(): number {
    return this.options.throttleMs ?? DEFAULT_THROTTLE_MS;
  }

  private debounceMs(): number {
    return this.options.debounceMs ?? DEFAULT_DEBOUNCE_MS;
  }

  /** 开始（或同步基线）监听某个已订阅且被外部持有的会话 transcript。 */
  watch(threadId: string, baseline?: Partial<TranscriptFileMeta>): void {
    if (this.stopped) return;
    const existing = this.entries.get(threadId);
    if (existing) {
      if (baseline?.path && baseline.size !== undefined && baseline.mtimeMs !== undefined) {
        this.applyBaseline(threadId, existing, {
          path: baseline.path,
          size: baseline.size,
          mtimeMs: baseline.mtimeMs,
        });
      }
      return;
    }

    const entry: WatchedTranscriptEntry = {
      filePath: undefined,
      initialized: false,
      lastSize: 0,
      lastMtimeMs: 0,
      lastEmittedRevision: undefined,
      lastEmitAt: 0,
      pendingEmit: false,
      watcher: undefined,
      pollTimer: undefined,
      debounceTimer: undefined,
      throttleTimer: undefined,
      checking: undefined,
      recheck: false,
    };
    this.entries.set(threadId, entry);

    if (baseline?.path && baseline.size !== undefined && baseline.mtimeMs !== undefined) {
      this.applyBaseline(threadId, entry, {
        path: baseline.path,
        size: baseline.size,
        mtimeMs: baseline.mtimeMs,
      });
    } else {
      void this.checkEntry(threadId, entry);
    }

    entry.pollTimer = setInterval(() => {
      void this.checkEntry(threadId, entry);
    }, this.pollMs());
    entry.pollTimer.unref?.();
  }

  /** 停止监听并彻底释放 fs.watch 与全部计时器。 */
  unwatch(threadId: string): void {
    const entry = this.entries.get(threadId);
    if (!entry) return;
    this.entries.delete(threadId);
    this.disposeEntry(entry);
  }

  /** 立即执行一次 stat 检查（供测试和显式刷新使用）。 */
  async checkNow(threadId?: string): Promise<void> {
    if (this.stopped) return;
    if (threadId !== undefined) {
      const entry = this.entries.get(threadId);
      if (entry) await this.checkEntry(threadId, entry);
      return;
    }
    await Promise.all([...this.entries.entries()].map(([id, entry]) => this.checkEntry(id, entry)));
  }

  stats(): { watchedThreads: number; activeFileWatchers: number; activePollTimers: number } {
    let activeFileWatchers = 0;
    let activePollTimers = 0;
    for (const entry of this.entries.values()) {
      if (entry.watcher) activeFileWatchers += 1;
      if (entry.pollTimer) activePollTimers += 1;
    }
    return {
      watchedThreads: this.entries.size,
      activeFileWatchers,
      activePollTimers,
    };
  }

  stopAll(): void {
    this.stopped = true;
    for (const entry of this.entries.values()) {
      this.disposeEntry(entry);
    }
    this.entries.clear();
  }

  private applyBaseline(threadId: string, entry: WatchedTranscriptEntry, meta: TranscriptFileMeta): void {
    const mtimeMs = Number.isFinite(meta.mtimeMs) && meta.mtimeMs > 0 ? Math.floor(meta.mtimeMs) : 0;
    entry.filePath = meta.path;
    entry.lastSize = meta.size;
    entry.lastMtimeMs = mtimeMs;
    entry.lastEmittedRevision = meta.size > 0 ? transcriptRevisionOf(meta.size, mtimeMs) : undefined;
    entry.lastEmitAt = Math.max(entry.lastEmitAt, this.now());
    entry.initialized = true;
    if (entry.throttleTimer) {
      clearTimeout(entry.throttleTimer);
      entry.throttleTimer = undefined;
    }
    entry.pendingEmit = false;
    this.attachFileWatch(threadId, entry, meta.path);
  }

  private disposeEntry(entry: WatchedTranscriptEntry): void {
    if (entry.pollTimer) {
      clearInterval(entry.pollTimer);
      entry.pollTimer = undefined;
    }
    if (entry.debounceTimer) {
      clearTimeout(entry.debounceTimer);
      entry.debounceTimer = undefined;
    }
    if (entry.throttleTimer) {
      clearTimeout(entry.throttleTimer);
      entry.throttleTimer = undefined;
    }
    entry.pendingEmit = false;
    this.closeWatcher(entry);
  }

  private closeWatcher(entry: WatchedTranscriptEntry): void {
    if (!entry.watcher) return;
    try {
      entry.watcher.close();
    } catch {
      // ignore
    }
    entry.watcher = undefined;
  }

  private attachFileWatch(threadId: string, entry: WatchedTranscriptEntry, filePath: string): void {
    if (this.stopped || this.entries.get(threadId) !== entry) return;
    if (entry.watcher && entry.filePath === filePath) return;
    this.closeWatcher(entry);
    try {
      const watcher = watch(filePath, (eventType) => {
        if (eventType === "rename") {
          // 原子替换场景：关闭失效句柄，下一轮 stat/resolve 重新挂载。
          if (entry.watcher === watcher) this.closeWatcher(entry);
        }
        this.scheduleCheck(threadId, entry);
      });
      watcher.on("error", () => {
        if (entry.watcher === watcher) this.closeWatcher(entry);
      });
      entry.watcher = watcher;
    } catch {
      entry.watcher = undefined;
    }
  }

  private scheduleCheck(threadId: string, entry: WatchedTranscriptEntry): void {
    if (this.stopped || this.entries.get(threadId) !== entry || entry.debounceTimer) return;
    entry.debounceTimer = setTimeout(() => {
      entry.debounceTimer = undefined;
      void this.checkEntry(threadId, entry);
    }, this.debounceMs());
    entry.debounceTimer.unref?.();
  }

  private async checkEntry(threadId: string, entry: WatchedTranscriptEntry): Promise<void> {
    if (this.stopped || this.entries.get(threadId) !== entry) return;
    if (entry.checking) {
      entry.recheck = true;
      await entry.checking;
      if (entry.checking) await entry.checking;
      return;
    }
    const run = this.performCheck(threadId, entry).finally(() => {
      entry.checking = undefined;
      if (!this.stopped && this.entries.get(threadId) === entry && entry.recheck) {
        entry.recheck = false;
        void this.checkEntry(threadId, entry);
      }
    });
    entry.checking = run;
    await run;
  }

  private async performCheck(threadId: string, entry: WatchedTranscriptEntry): Promise<void> {
    if (this.stopped || this.entries.get(threadId) !== entry) return;

    if (!entry.filePath) {
      let resolved: TranscriptFileMeta | undefined;
      try {
        resolved = await this.options.resolveFile(threadId, !entry.initialized);
      } catch (error) {
        this.options.log(`transcript resolve failed for ${threadId.slice(0, 8)}: ${error instanceof Error ? error.message : String(error)}`);
        return;
      }
      if (this.stopped || this.entries.get(threadId) !== entry) return;
      if (!resolved?.path) {
        entry.initialized = true;
        return;
      }
      entry.filePath = resolved.path;
    }

    const filePath = entry.filePath;
    const info = await stat(filePath).catch(() => undefined);
    if (this.stopped || this.entries.get(threadId) !== entry) return;
    if (!info?.isFile()) {
      this.closeWatcher(entry);
      entry.filePath = undefined;
      return;
    }

    if (!entry.watcher) {
      this.attachFileWatch(threadId, entry, filePath);
    }

    const mtimeMs = Number.isFinite(info.mtimeMs) && info.mtimeMs > 0 ? Math.floor(info.mtimeMs) : 0;
    if (!entry.initialized) {
      entry.initialized = true;
      entry.lastSize = info.size;
      entry.lastMtimeMs = mtimeMs;
      entry.lastEmittedRevision = info.size > 0 ? transcriptRevisionOf(info.size, mtimeMs) : undefined;
      entry.lastEmitAt = this.now();
      return;
    }

    // 仅在字节数变化时触发通知：Claude 桌面端只读打开导致的 mtime touch（#653）必须 0 推送。
    if (info.size === entry.lastSize || info.size <= 0) {
      return;
    }

    entry.lastSize = info.size;
    entry.lastMtimeMs = mtimeMs;
    const revision = transcriptRevisionOf(info.size, mtimeMs);
    if (revision === entry.lastEmittedRevision) return;

    await this.scheduleOrEmitGrowth(threadId, entry);
  }

  private async scheduleOrEmitGrowth(threadId: string, entry: WatchedTranscriptEntry): Promise<void> {
    const now = this.now();
    const throttleMs = this.throttleMs();
    const elapsed = now - entry.lastEmitAt;
    if (elapsed >= throttleMs) {
      await this.emitGrowthNow(threadId, entry);
      return;
    }
    entry.pendingEmit = true;
    if (entry.throttleTimer) return;
    const delay = Math.max(1, throttleMs - elapsed);
    entry.throttleTimer = setTimeout(() => {
      entry.throttleTimer = undefined;
      if (this.stopped || this.entries.get(threadId) !== entry || !entry.pendingEmit) return;
      void this.emitGrowthNow(threadId, entry);
    }, delay);
    entry.throttleTimer.unref?.();
  }

  private async emitGrowthNow(threadId: string, entry: WatchedTranscriptEntry): Promise<void> {
    if (entry.throttleTimer) {
      clearTimeout(entry.throttleTimer);
      entry.throttleTimer = undefined;
    }
    entry.pendingEmit = false;
    if (this.stopped || this.entries.get(threadId) !== entry) return;
    if (!entry.filePath || entry.lastSize <= 0) return;
    const revision = transcriptRevisionOf(entry.lastSize, entry.lastMtimeMs);
    if (revision === entry.lastEmittedRevision) return;
    entry.lastEmittedRevision = revision;
    entry.lastEmitAt = this.now();
    try {
      await this.options.onGrowth({
        threadId,
        path: entry.filePath,
        size: entry.lastSize,
        mtimeMs: entry.lastMtimeMs,
        transcriptRevision: revision,
        transcriptUpdatedAt: entry.lastMtimeMs,
      });
    } catch (error) {
      this.options.log(`transcript growth notify failed for ${threadId.slice(0, 8)}: ${error instanceof Error ? error.message : String(error)}`);
    }
  }
}
