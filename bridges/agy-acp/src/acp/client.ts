import type { Readable, Writable } from "node:stream";
import { classifyFrame, ErrorCode, errorFrame, resultFrame, RpcError, type RequestId } from "@mimi/appserver-kit/rpc/frames.ts";
import { readLines } from "@mimi/appserver-kit/rpc/lines.ts";
import { isAgySuspension } from "../agy/suspension.ts";
import type {
  AcpClientInfo,
  AcpConfigOption,
  AcpContentBlock,
  AcpElicitationResult,
  AcpInitializeResult,
  AcpPromptResult,
  AcpRequestPermissionParams,
  AcpRequestPermissionResult,
  AcpSessionOpenResult,
  AcpSessionRestoreResult,
  AcpSessionSummary,
  AcpSessionUpdate,
} from "./types.ts";

export interface AcpTransport {
  readonly stdin: Writable;
  readonly stdout: Readable;
  readonly pid?: number;
  close(): Promise<void>;
}

export interface AcpClientOptions {
  clientInfo: AcpClientInfo;
  clientCapabilities?: Record<string, unknown>;
  onSessionUpdate?: (sessionId: string, update: AcpSessionUpdate) => void;
  onRequestPermission?: (params: AcpRequestPermissionParams, signal: AbortSignal) => Promise<AcpRequestPermissionResult>;
  onClose?: (error?: Error) => void;
  onAccountSuspended?: () => void;
  assertAccountAvailable?: () => void;
  canPublishAccountMetadata?: () => boolean;
  log?: (message: string) => void;
  /** `session/load` 响应返回后等待尾部异步历史回放静默的窗口（毫秒），默认 200ms。 */
  replaySettleMs?: number;
}

interface PendingCall {
  method: string;
  sessionId?: string;
  resolve: (value: unknown) => void;
  reject: (error: Error) => void;
  timer?: ReturnType<typeof setTimeout>;
  cleanup?: () => void;
}

interface ReplayCapture {
  updates: AcpSessionUpdate[];
  onUpdate?: () => void;
  onClose?: () => void;
}

interface ReplayResult {
  result: AcpSessionOpenResult;
  updates: AcpSessionUpdate[];
}

interface ReplayLoad {
  method: "session/load" | "session/resume";
  cwd: string;
  servers: string;
  retainedBy: number;
  closing: boolean;
}

export const DEFAULT_ACP_INITIALIZE_TIMEOUT_MS = 15_000;
const DEFAULT_REPLAY_SETTLE_MS = 200;
const MAX_REPLAY_SETTLE_MS = 5_000;

export class AcpClient {
  private nextId = 1;
  private closed = false;
  private resumeSupported = false;
  private forkSupported = false;
  private readonly pending = new Map<RequestId, PendingCall>();
  private readonly inboundControllers = new Set<AbortController>();
  private readonly sessionListeners = new Map<string, Set<(update: AcpSessionUpdate) => void>>();
  private readonly promptFulfilledListeners = new Map<string, Set<() => void>>();
  private readonly replayCaptures = new Map<string, ReplayCapture>();
  private readonly replayLoads = new Map<string, { load: ReplayLoad; result: Promise<ReplayResult> }>();
  private readonly abandonedReplaySessions = new Set<string>();
  private readonly prompting = new Map<string, number>();
  private readonly replayShutdown = new AbortController();
  private readonly formHandlers = new Map<
    string,
    (params: Record<string, unknown>, signal: AbortSignal) => Promise<AcpElicitationResult>
  >();
  private readonly permissionHandlers = new Map<
    string,
    (params: AcpRequestPermissionParams, signal: AbortSignal) => Promise<AcpRequestPermissionResult>
  >();
  private readonly readerDone: Promise<void>;
  private closePromise: Promise<void> | undefined;

  constructor(
    private readonly transport: AcpTransport,
    private readonly options: AcpClientOptions,
  ) {
    this.readerDone = this.pumpStdout();
  }

  get pid(): number | undefined {
    return this.transport.pid;
  }

  get isClosed(): boolean {
    return this.closed;
  }

  get supportsSessionResume(): boolean {
    return !this.closed && this.resumeSupported;
  }

  get hasPendingWork(): boolean {
    return this.pending.size > 0 || this.inboundControllers.size > 0 || this.replayLoads.size > 0;
  }

  hasAbandonedReplay(sessionId: string): boolean {
    return this.abandonedReplaySessions.has(sessionId);
  }

  assertReplayAvailable(sessionId: string): void {
    if (this.hasAbandonedReplay(sessionId)) {
      throw new RpcError(
        ErrorCode.internalError,
        "ACP session needs to reconnect after session setup timed out. Retry once other active conversations finish.",
        { reason: "replay_recovery_required", accepted: false, retryable: true },
      );
    }
  }

  onSession(sessionId: string, listener: (update: AcpSessionUpdate) => void): () => void {
    let set = this.sessionListeners.get(sessionId);
    if (!set) {
      set = new Set();
      this.sessionListeners.set(sessionId, set);
    }
    set.add(listener);
    return () => {
      const existing = this.sessionListeners.get(sessionId);
      if (!existing) return;
      existing.delete(listener);
      if (existing.size === 0) this.sessionListeners.delete(sessionId);
    };
  }

  /**
   * 在 `pumpStdout` 解析到该会话的 `session/prompt` 成功响应时同步回调（早于后续同块 `session/update` 派发），
   * 供运行时在交接边界缓冲后续流式更新，直到引导用户消息已插入时间线。
   */
  onPromptFulfilled(sessionId: string, listener: () => void): () => void {
    let set = this.promptFulfilledListeners.get(sessionId);
    if (!set) {
      set = new Set();
      this.promptFulfilledListeners.set(sessionId, set);
    }
    set.add(listener);
    return () => {
      const existing = this.promptFulfilledListeners.get(sessionId);
      if (!existing) return;
      existing.delete(listener);
      if (existing.size === 0) this.promptFulfilledListeners.delete(sessionId);
    };
  }

  onElicitation(
    sessionId: string,
    handler: (params: Record<string, unknown>, signal: AbortSignal) => Promise<AcpElicitationResult>,
  ): () => void {
    this.formHandlers.set(sessionId, handler);
    return () => {
      if (this.formHandlers.get(sessionId) === handler) this.formHandlers.delete(sessionId);
    };
  }

  onPermission(
    sessionId: string,
    handler: (params: AcpRequestPermissionParams, signal: AbortSignal) => Promise<AcpRequestPermissionResult>,
  ): () => void {
    this.permissionHandlers.set(sessionId, handler);
    return () => {
      if (this.permissionHandlers.get(sessionId) === handler) {
        this.permissionHandlers.delete(sessionId);
      }
    };
  }

  async initialize(timeoutMs = DEFAULT_ACP_INITIALIZE_TIMEOUT_MS, signal?: AbortSignal): Promise<AcpInitializeResult> {
    const result = (await this.call(
      "initialize",
      {
        protocolVersion: 1,
        clientCapabilities: this.options.clientCapabilities ?? {},
        clientInfo: this.options.clientInfo,
      },
      timeoutMs,
      signal,
    )) as AcpInitializeResult;
    const fork = result?.agentCapabilities?.sessionCapabilities?.fork;
    this.forkSupported = result?.protocolVersion === 1 && !!fork && typeof fork === "object" && !Array.isArray(fork);
    const resume = result?.agentCapabilities?.sessionCapabilities?.resume;
    this.resumeSupported = result?.protocolVersion === 1 && !!resume && typeof resume === "object" && !Array.isArray(resume);
    return result;
  }

  async sessionList(timeoutMs = 15_000, signal?: AbortSignal): Promise<AcpSessionSummary[]> {
    const deadline = performance.now() + timeoutMs;
    const sessions = new Map<string, AcpSessionSummary>();
    const seen = new Set<string>();
    let cursor: string | undefined;
    do {
      const remaining = Math.ceil(deadline - performance.now());
      if (remaining <= 0) throw new RpcError(ErrorCode.internalError, "ACP session/list timed out");
      const res = await this.call("session/list", cursor ? { cursor } : {}, remaining, signal) as {
        sessions?: AcpSessionSummary[];
        nextCursor?: string | null;
      } | null;
      if (!Array.isArray(res?.sessions)) throw new RpcError(ErrorCode.internalError, "Invalid ACP session/list response");
      for (const item of res.sessions) {
        if (item.sessionId && !sessions.has(item.sessionId)) sessions.set(item.sessionId, item);
      }
      cursor = res.nextCursor ?? undefined;
      if (cursor !== undefined && (typeof cursor !== "string" || seen.has(cursor))) {
        throw new RpcError(ErrorCode.internalError, "Invalid ACP session/list cursor");
      }
      if (cursor) seen.add(cursor);
    } while (cursor);
    return [...sessions.values()];
  }

  get canPublishAccountMetadata(): boolean {
    return this.options.canPublishAccountMetadata?.() ?? true;
  }

  async sessionNew(cwd: string, mcpServers: unknown[] = [], timeoutMs = 20_000): Promise<AcpSessionOpenResult> {
    return (await this.call("session/new", { cwd, mcpServers }, timeoutMs)) as AcpSessionOpenResult;
  }

  async sessionFork(sessionId: string, cwd: string): Promise<AcpSessionOpenResult> {
    if (!this.forkSupported) throw RpcError.invalidParams("当前 Antigravity CLI 不支持复制会话。");
    try {
      return await this.call("session/fork", { sessionId, cwd, mcpServers: [] }, 30_000) as AcpSessionOpenResult;
    } catch (error) {
      if (error instanceof RpcError && error.code === ErrorCode.methodNotFound) {
        this.forkSupported = false;
        throw RpcError.invalidParams("当前 Antigravity CLI 不支持复制会话。");
      }
      throw error;
    }
  }

  /** ACP v1 的 resume 只恢复连接。仅方法确实不可用时允许调用方改用 load。 */
  async sessionResume(
    sessionId: string, cwd: string, mcpServers: unknown[] = [], timeoutMs = 30_000,
  ): Promise<AcpSessionOpenResult | undefined> {
    if (!this.resumeSupported) return undefined;
    try {
      const { result } = await this.openExistingSession("session/resume", sessionId, cwd, mcpServers, timeoutMs);
      return result;
    } catch (error) {
      if (error instanceof RpcError && error.code === ErrorCode.methodNotFound) {
        this.resumeSupported = false;
        return undefined;
      }
      throw error;
    }
  }

  /**
   * 加载已有会话并收集全部历史回放 `session/update` 帧。
   * 实测 `agy acp` 的 `session/load` 会在 JSON-RPC 响应返回后继续由后台 goroutine 异步冲出剩余
   * 历史帧（大型会话可持续数十至数百毫秒）；这里在响应返回后继续捕获直到流静默，确保历史尾部
   * 不会泄漏到紧随其后的新 `session/prompt` 回合里。
   */
  async sessionLoadWithReplay(
    sessionId: string,
    cwd: string,
    mcpServers: unknown[] = [],
    timeoutMs = 30_000,
    closeAfterReplay?: () => boolean,
  ): Promise<ReplayResult> {
    return this.openExistingSession("session/load", sessionId, cwd, mcpServers, timeoutMs, closeAfterReplay);
  }

  private async openExistingSession(
    method: ReplayLoad["method"],
    sessionId: string,
    cwd: string,
    mcpServers: unknown[],
    timeoutMs: number,
    closeAfterReplay?: () => boolean,
  ): Promise<ReplayResult> {
    // Updates identify the session, so at most one RPC per session can
    // own its replay. Equivalent calls can read the same completed capture.
    this.assertReplayAvailable(sessionId);
    const servers = JSON.stringify(mcpServers);
    const shutdown = this.replayShutdown.signal;
    let waitSignal: AbortSignal | undefined;
    for (let active = this.replayLoads.get(sessionId); active; active = this.replayLoads.get(sessionId)) {
      waitSignal ??= timeoutMs > 0 ? AbortSignal.any([shutdown, AbortSignal.timeout(timeoutMs)]) : shutdown;
      if (active.load.method === method && !active.load.closing && active.load.cwd === cwd && active.load.servers === servers) {
        const keepOpen = closeAfterReplay === undefined;
        if (keepOpen) active.load.retainedBy += 1;
        try {
          return await this.waitForReplayLoad(active.result, waitSignal);
        } catch (error) {
          if (keepOpen) active.load.retainedBy -= 1;
          throw error;
        }
      }
      await this.waitForReplayLoad(active.result.then(() => {}, () => {}), waitSignal);
    }
    if (this.closed) throw new RpcError(ErrorCode.internalError, `ACP connection closed before ${method}`);
    if (waitSignal?.aborted) throw new RpcError(ErrorCode.internalError, `ACP ${method} timed out in replay queue`);
    this.assertReplayAvailable(sessionId);
    if (this.isPrompting(sessionId)) {
      throw new RpcError(ErrorCode.invalidParams, "ACP session is already prompting; retry the history request after it finishes");
    }

    const load: ReplayLoad = { method, cwd, servers, retainedBy: closeAfterReplay === undefined ? 1 : 0, closing: false };
    const result = Promise.resolve()
      .then(() => this.restoreSession(sessionId, load, mcpServers, timeoutMs, closeAfterReplay))
      .finally(() => {
        if (this.replayLoads.get(sessionId)?.load === load) this.replayLoads.delete(sessionId);
      });
    this.replayLoads.set(sessionId, { load, result });
    return result;
  }

  private async restoreSession(
    sessionId: string,
    load: ReplayLoad,
    mcpServers: unknown[],
    timeoutMs: number,
    closeAfterReplay?: () => boolean,
  ): Promise<ReplayResult> {
    const capture: ReplayCapture = { updates: [] };
    this.replayCaptures.set(sessionId, capture);
    try {
      const result = (await this.call(
        load.method,
        { sessionId, cwd: load.cwd, mcpServers },
        timeoutMs,
        undefined,
        () => {
          // Frames carry a session ID but no load ID. Even a late reply
          // cannot certify that the outstanding replay has finished.
          this.abandonedReplaySessions.add(sessionId);
          capture.updates.length = 0;
        },
      )) as AcpSessionRestoreResult;
      if (load.method === "session/load") {
        await this.waitForReplayQuiescence(capture);
        if (!this.closed && !load.retainedBy && closeAfterReplay?.()) {
          // Keep ownership until closing completes. New callers cannot join a
          // load whose temporary session is already being closed.
          load.closing = true;
          await this.sessionClose(sessionId).catch(() => {});
        }
      }
      if (this.closed) throw new RpcError(ErrorCode.internalError, `ACP connection closed during ${load.method}`);
      if (!result || typeof result !== "object" || Array.isArray(result)
        || (result.sessionId !== undefined && result.sessionId !== sessionId)) {
        throw new RpcError(ErrorCode.internalError, `Invalid ACP ${load.method} response`);
      }
      return { result: { ...result, sessionId }, updates: capture.updates };
    } finally {
      capture.onUpdate = undefined;
      capture.onClose = undefined;
      this.replayCaptures.delete(sessionId);
    }
  }

  private waitForReplayLoad<T>(result: Promise<T>, signal: AbortSignal, message = "ACP session setup timed out in replay queue"): Promise<T> {
    return new Promise<T>((resolve, reject) => {
      const stopped = () => reject(new RpcError(
        ErrorCode.internalError,
        this.closed ? "ACP connection closed before replay recovery" : message,
      ));
      if (signal.aborted) {
        stopped();
        return;
      }
      signal.addEventListener("abort", stopped, { once: true });
      void result.then(
        (value) => { signal.removeEventListener("abort", stopped); resolve(value); },
        (error: unknown) => { signal.removeEventListener("abort", stopped); reject(error); },
      );
    });
  }

  private waitForReplayQuiescence(capture: ReplayCapture): Promise<void> {
    const settleMs = this.options.replaySettleMs ?? DEFAULT_REPLAY_SETTLE_MS;
    if (settleMs <= 0 || this.closed) return Promise.resolve();
    return new Promise((resolve) => {
      let finished = false;
      let quietTimer: ReturnType<typeof setTimeout> | undefined;
      const done = () => {
        if (finished) return;
        finished = true;
        if (quietTimer) clearTimeout(quietTimer);
        clearTimeout(maxTimer);
        capture.onUpdate = undefined;
        capture.onClose = undefined;
        resolve();
      };
      const armQuiet = () => {
        if (quietTimer) clearTimeout(quietTimer);
        quietTimer = setTimeout(done, settleMs);
      };
      const maxTimer = setTimeout(done, MAX_REPLAY_SETTLE_MS);
      capture.onUpdate = armQuiet;
      capture.onClose = done;
      armQuiet();
    });
  }

  async sessionClose(sessionId: string, timeoutMs = 5_000): Promise<void> {
    await this.call("session/close", { sessionId }, timeoutMs);
  }

  async sessionSetMode(sessionId: string, modeId: string, timeoutMs = 10_000): Promise<void> {
    await this.call("session/set_mode", { sessionId, modeId }, timeoutMs);
  }

  async sessionSetConfigOption(
    sessionId: string,
    configId: string,
    value: string,
    timeoutMs = 10_000,
  ): Promise<{ configOptions?: AcpConfigOption[] }> {
    return ((await this.call("session/set_config_option", { sessionId, configId, value }, timeoutMs)) ?? {}) as {
      configOptions?: AcpConfigOption[];
    };
  }

  private isPrompting(sessionId: string): boolean {
    return (this.prompting.get(sessionId) ?? 0) > 0;
  }

  private async dispatchSessionPrompt(
    sessionId: string,
    prompt: AcpContentBlock[],
    signal?: AbortSignal,
  ): Promise<AcpPromptResult> {
    this.prompting.set(sessionId, (this.prompting.get(sessionId) ?? 0) + 1);
    try {
      return (await this.call("session/prompt", { sessionId, prompt }, undefined, signal, undefined, sessionId)) as AcpPromptResult;
    } finally {
      const remaining = (this.prompting.get(sessionId) ?? 1) - 1;
      if (remaining <= 0) this.prompting.delete(sessionId);
      else this.prompting.set(sessionId, remaining);
    }
  }

  async sessionPrompt(sessionId: string, prompt: AcpContentBlock[], signal?: AbortSignal): Promise<AcpPromptResult> {
    this.assertReplayAvailable(sessionId);
    // An ordinary load may still be draining history after its reply.
    for (let active = this.replayLoads.get(sessionId); active; active = this.replayLoads.get(sessionId)) {
      // 历史读取可以独立失败，恢复连接失败则不能继续发送。
      const settled = active.load.method === "session/resume" ? active.result : active.result.catch(() => {});
      if (signal) await this.waitForReplayLoad(settled, signal, "ACP session/prompt aborted");
      else await settled;
      this.assertReplayAvailable(sessionId);
    }
    if (this.isPrompting(sessionId)) {
      throw new RpcError(ErrorCode.invalidParams, "ACP session is already prompting");
    }
    return this.dispatchSessionPrompt(sessionId, prompt, signal);
  }

  /**
   * 在已有 `session/prompt` 运行期间并发发送一条引导 `session/prompt`。
   * 上游 `agy acp` 会立即结算前一条 prompt 并把本回合终态归属移交到新请求；
   * 若当前回合正等待权限审批或提问回复，上游会拒绝新请求并保持原 prompt 不受影响。
   */
  async sessionPromptSteer(sessionId: string, prompt: AcpContentBlock[], signal?: AbortSignal): Promise<AcpPromptResult> {
    this.assertReplayAvailable(sessionId);
    if (!this.isPrompting(sessionId)) {
      throw new RpcError(ErrorCode.invalidParams, "ACP session has no active prompt to steer", {
        accepted: false,
        reason: "no_active_turn",
      });
    }
    return this.dispatchSessionPrompt(sessionId, prompt, signal);
  }

  sessionCancel(sessionId: string): void {
    if (this.closed) return;
    this.writeFrame({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } });
  }

  async close(): Promise<void> {
    this.failAll(new Error("ACP client closed"));
    // stdout 可能先于进程退出关闭。回收仍需等待 transport 确认进程退出。
    this.closePromise ??= (async () => {
      await this.transport.close();
      await this.readerDone;
    })();
    await this.closePromise;
  }

  private call(
    method: string,
    params: unknown,
    timeoutMs?: number,
    signal?: AbortSignal,
    onTimeout?: () => void,
    sessionId?: string,
  ): Promise<unknown> {
    if (method === "session/new" || method === "session/fork" || method === "session/load" || method === "session/resume" || method === "session/prompt") {
      this.options.assertAccountAvailable?.();
    }
    if (this.closed) {
      return Promise.reject(new RpcError(ErrorCode.internalError, `ACP connection closed before ${method}`));
    }
    if (signal?.aborted) {
      return Promise.reject(new RpcError(ErrorCode.internalError, `ACP ${method} aborted`));
    }
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const pending: PendingCall = { method, ...(sessionId ? { sessionId } : {}), resolve, reject };
      const finishReject = (err: Error) => {
        if (!this.pending.delete(id)) return;
        if (pending.timer) clearTimeout(pending.timer);
        pending.cleanup?.();
        reject(err);
      };
      if (timeoutMs !== undefined && timeoutMs > 0) {
        pending.timer = setTimeout(() => {
          onTimeout?.();
          finishReject(new RpcError(ErrorCode.internalError, `ACP ${method} timed out after ${timeoutMs}ms`));
        }, timeoutMs);
      }
      if (signal) {
        const onAbort = () => {
          finishReject(new RpcError(ErrorCode.internalError, `ACP ${method} aborted`));
        };
        signal.addEventListener("abort", onAbort, { once: true });
        pending.cleanup = () => signal.removeEventListener("abort", onAbort);
      }
      this.pending.set(id, pending);
      try {
        this.writeFrame({ jsonrpc: "2.0", id, method, params });
      } catch (error) {
        finishReject(error instanceof Error ? error : new Error(String(error)));
      }
    });
  }

  private writeFrame(frame: Record<string, unknown>): void {
    this.transport.stdin.write(`${JSON.stringify(frame)}\n`);
  }

  private async pumpStdout(): Promise<void> {
    let streamError: Error | undefined;
    try {
      for await (const event of readLines(this.transport.stdout)) {
        if (event.type === "oversize") {
          this.options.log?.("dropped oversize ACP frame");
          continue;
        }
        let parsed: unknown;
        try {
          parsed = JSON.parse(event.text);
        } catch {
          this.options.log?.("ignored malformed ACP JSON line");
          continue;
        }
        const classified = classifyFrame(parsed);
        switch (classified.kind) {
          case "response": {
            const raw = parsed as { result?: unknown; error?: { code?: unknown; message?: unknown; data?: unknown } };
            const pending = this.pending.get(classified.id);
            if (!pending) break;
            this.pending.delete(classified.id);
            if (pending.timer) clearTimeout(pending.timer);
            pending.cleanup?.();
            if (raw.error && typeof raw.error === "object") {
              const code = typeof raw.error.code === "number" ? raw.error.code : ErrorCode.internalError;
              const message = typeof raw.error.message === "string" ? raw.error.message : `ACP ${pending.method} failed`;
              const error = new RpcError(code, message, raw.error.data);
              if (isAgySuspension(error)) this.options.onAccountSuspended?.();
              pending.reject(error);
            } else {
              if (pending.method === "session/prompt" && pending.sessionId) {
                const listeners = this.promptFulfilledListeners.get(pending.sessionId);
                if (listeners) {
                  for (const listener of [...listeners]) listener();
                }
              }
              pending.resolve(raw.result);
            }
            break;
          }
          case "notification": {
            if (!this.closed && classified.frame.method === "session/update") {
              const params = classified.frame.params as { sessionId?: unknown; update?: AcpSessionUpdate } | undefined;
              const sessionId = typeof params?.sessionId === "string" ? params.sessionId : "";
              const update = params?.update;
              if (sessionId && !this.hasAbandonedReplay(sessionId) && update && typeof update === "object" && typeof update.sessionUpdate === "string") {
                const capture = this.replayCaptures.get(sessionId);
                if (capture) {
                  capture.updates.push(update);
                  capture.onUpdate?.();
                } else {
                  const listeners = this.sessionListeners.get(sessionId);
                  if (listeners) {
                    for (const listener of [...listeners]) listener(update);
                  }
                  this.options.onSessionUpdate?.(sessionId, update);
                }
              }
            }
            break;
          }
          case "request": {
            void this.handleServerRequest(classified.frame.id, classified.frame.method, classified.frame.params);
            break;
          }
          case "invalid":
            break;
        }
      }
    } catch (error) {
      streamError = error instanceof Error ? error : new Error(String(error));
    } finally {
      this.failAll(streamError ?? new Error("ACP stdout closed"));
      this.options.onClose?.(streamError);
    }
  }

  private async handleServerRequest(id: RequestId, method: string, params: unknown): Promise<void> {
    const controller = new AbortController();
    this.inboundControllers.add(controller);
    try {
      if (method === "elicitation/create") {
        const request = params as Record<string, unknown>;
        const sessionId = request?.sessionId;
        const handler = typeof sessionId === "string" && this.isPrompting(sessionId)
          ? this.formHandlers.get(sessionId) : undefined;
        const result = handler ? await handler(request, controller.signal) : { action: "cancel" };
        if (!this.closed) this.writeFrame(resultFrame(id, result));
        return;
      }
      if (method === "session/request_permission") {
        const reqParams = params as AcpRequestPermissionParams;
        const handler = (reqParams?.sessionId ? this.permissionHandlers.get(reqParams.sessionId) : undefined)
          ?? this.options.onRequestPermission;
        if (!handler) {
          this.writeFrame(resultFrame(id, { outcome: { outcome: "cancelled" } } satisfies AcpRequestPermissionResult));
          return;
        }
        const res = await handler(reqParams, controller.signal);
        if (!this.closed) this.writeFrame(resultFrame(id, res));
        return;
      }
      if (!this.closed) {
        this.writeFrame(errorFrame(id, { code: ErrorCode.methodNotFound, message: `Unsupported client method: ${method}` }));
      }
    } catch (error) {
      if (!this.closed) {
        const rpc = error instanceof RpcError ? error : new RpcError(ErrorCode.internalError, error instanceof Error ? error.message : String(error));
        this.writeFrame(errorFrame(id, { code: rpc.code, message: rpc.message, ...(rpc.data !== undefined ? { data: rpc.data } : {}) }));
      }
    } finally {
      this.inboundControllers.delete(controller);
    }
  }

  private failAll(error: Error): void {
    if (this.closed) return;
    this.closed = true;
    this.replayShutdown.abort();
    this.replayLoads.clear();
    this.abandonedReplaySessions.clear();
    this.prompting.clear();
    for (const capture of this.replayCaptures.values()) capture.onClose?.();
    this.replayCaptures.clear();
    for (const controller of this.inboundControllers) controller.abort();
    this.inboundControllers.clear();
    for (const [, pending] of this.pending) {
      if (pending.timer) clearTimeout(pending.timer);
      pending.cleanup?.();
      pending.reject(error);
    }
    this.pending.clear();
  }
}
