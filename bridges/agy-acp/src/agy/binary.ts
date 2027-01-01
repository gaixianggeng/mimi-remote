import os from "node:os";
import { execFile, spawn } from "node:child_process";
import { once } from "node:events";
import { promisify } from "node:util";
import { ErrorCode, RpcError } from "@mimi/appserver-kit/rpc/frames.ts";
import { readLines } from "@mimi/appserver-kit/rpc/lines.ts";
import { AcpClient, DEFAULT_ACP_INITIALIZE_TIMEOUT_MS, type AcpClientOptions, type AcpTransport } from "../acp/client.ts";
import type { AcpSessionSummary, AcpSessionUpdate } from "../acp/types.ts";
import { MINIMUM_AGY_VERSION, ADAPTER_NAME, ADAPTER_VERSION } from "../version.ts";
import { resolveAgyDataPaths, sanitizeAgyEnv } from "./env.ts";
import { isAgySuspension, type AgyAccountSuspension } from "./suspension.ts";

const execFileAsync = promisify(execFile);

export interface AgyProbeResult {
  version: string;
}

export type ProbeAgy = (executable: string, env?: NodeJS.ProcessEnv) => Promise<AgyProbeResult>;

function parseSemver(raw: string): [number, number, number] | undefined {
  const match = /(\d+)\.(\d+)\.(\d+)/.exec(raw);
  if (!match) return undefined;
  return [Number(match[1]), Number(match[2]), Number(match[3])];
}

export function compareSemver(a: string, b: string): number {
  const pa = parseSemver(a);
  const pb = parseSemver(b);
  if (!pa || !pb) return 0;
  for (let i = 0; i < 3; i += 1) {
    const diff = pa[i]! - pb[i]!;
    if (diff !== 0) return diff;
  }
  return 0;
}

export async function defaultProbeAgy(executable: string, baseEnv: NodeJS.ProcessEnv = process.env): Promise<AgyProbeResult> {
  const { stdout, stderr } = await execFileAsync(executable, ["--version"], {
    env: sanitizeAgyEnv(baseEnv),
    timeout: 8_000,
  });
  const combined = `${stdout}\n${stderr}`.trim();
  const match = /(\d+\.\d+\.\d+)/.exec(combined);
  if (!match) {
    throw new Error(`无法从 agy --version 解析版本号：${combined.slice(0, 120)}`);
  }
  return { version: match[1]! };
}

export class AgyVersionGate {
  private checkedVersion: string | undefined;
  private inflight: Promise<string> | undefined;

  constructor(
    private readonly executable: () => string,
    private readonly probe: ProbeAgy = defaultProbeAgy,
    private readonly env: () => NodeJS.ProcessEnv = () => process.env,
  ) {}

  async ensure(): Promise<string> {
    if (this.checkedVersion) return this.checkedVersion;
    if (this.inflight) return this.inflight;
    const run = this.check();
    this.inflight = run;
    try {
      const version = await run;
      this.checkedVersion = version;
      return version;
    } finally {
      if (this.inflight === run) this.inflight = undefined;
    }
  }

  private async check(): Promise<string> {
    const bin = this.executable();
    let probeResult: AgyProbeResult;
    try {
      probeResult = await this.probe(bin, this.env());
    } catch (error) {
      throw new RpcError(
        ErrorCode.invalidParams,
        `无法启动 Antigravity CLI (${bin})：${error instanceof Error ? error.message : String(error)}`,
      );
    }
    if (compareSemver(probeResult.version, MINIMUM_AGY_VERSION) < 0) {
      throw new RpcError(
        ErrorCode.invalidParams,
        `Antigravity CLI 版本过低（当前 ${probeResult.version}，至少需要 ${MINIMUM_AGY_VERSION}）`,
      );
    }
    return probeResult.version;
  }
}

export interface SpawnAgyAcpOptions {
  executable: string;
  cwd: string;
  sandbox?: boolean;
  skipPermissions?: boolean;
  addDirs?: readonly string[];
  appDataDirName?: string;
  env?: NodeJS.ProcessEnv;
  onAccountSuspended?: () => void;
}

export type SpawnAgyTransport = (options: SpawnAgyAcpOptions) => AcpTransport | Promise<AcpTransport>;

export async function defaultSpawnAgyTransport(options: SpawnAgyAcpOptions): Promise<AcpTransport> {
  const cleanEnv = sanitizeAgyEnv(options.env ?? process.env);
  const paths = resolveAgyDataPaths(options.env ?? process.env);
  const effectiveAppDataDir = options.appDataDirName?.trim() || paths.appDataDirName;
  const args = ["acp", "--stdio"];
  if (paths.geminiDirName !== ".gemini") {
    args.push("--gemini-dir", paths.geminiDirName);
  }
  if (effectiveAppDataDir !== "antigravity-cli") {
    args.push("--app-data-dir", effectiveAppDataDir);
  }
  if (options.sandbox) {
    args.push("--sandbox");
  }
  if (options.skipPermissions) {
    args.push("--dangerously-skip-permissions");
  }
  for (const dir of options.addDirs ?? []) {
    if (dir && dir !== options.cwd) {
      args.push("--add-dir", dir);
    }
  }

  const child = spawn(options.executable, args, {
    cwd: options.cwd,
    env: cleanEnv,
    stdio: ["pipe", "pipe", "pipe"],
  });
  // ENOENT 等启动失败从 ChildProcess 的 error 事件返回，连接 ACP 前先等启动结果。
  await once(child, "spawn");

  if (child.stderr) {
    void (async () => {
      try {
        for await (const event of readLines(child.stderr, 64 * 1024)) {
          if (event.type === "line" && isAgySuspension(event.text)) {
            options.onAccountSuspended?.();
          }
        }
      } catch {
        // stderr 随子进程关闭。
      }
    })();
  }

  let closePromise: Promise<void> | undefined;
  return {
    stdin: child.stdin,
    stdout: child.stdout,
    get pid() {
      return child.pid;
    },
    close() {
      if (closePromise) return closePromise;
      closePromise = new Promise<void>((resolve) => {
        if (child.pid === undefined || child.exitCode !== null || child.signalCode !== null) {
          resolve();
          return;
        }
        const killTimer = setTimeout(() => {
          try {
            child.kill("SIGKILL");
          } catch {
            // 已退出。
          }
        }, 2_000);
        child.once("exit", () => {
          clearTimeout(killTimer);
          resolve();
        });
        try { child.stdin.end(); } catch {
          // The write side may already have been closed.
        }
        try { child.kill("SIGTERM"); } catch {
          // Signal failure is not process exit. The timer and exit wait remain armed.
        }
      });
      return closePromise;
    },
  };
}

export async function startAgyAcpClient(
  spawnTransport: SpawnAgyTransport,
  spawnOptions: SpawnAgyAcpOptions,
  clientOptions: Omit<AcpClientOptions, "clientInfo"> = {},
  initOptions?: { timeoutMs?: number; signal?: AbortSignal },
): Promise<AcpClient> {
  if (initOptions?.signal?.aborted) {
    throw new RpcError(ErrorCode.internalError, "ACP startup aborted");
  }
  const spawned = spawnTransport(spawnOptions);
  const transport = spawned instanceof Promise ? await spawned : spawned;
  const client = new AcpClient(transport, {
    ...clientOptions,
    clientInfo: { name: ADAPTER_NAME, version: ADAPTER_VERSION },
    // 固定不声明 fs / terminal 反向委托（D6）。
    clientCapabilities: { elicitation: { form: {} } },
  });
  try {
    await client.initialize(initOptions?.timeoutMs, initOptions?.signal);
    return client;
  } catch (error) {
    await client.close().catch(() => {});
    throw error;
  }
}

type AcquireOptions = { timeoutMs?: number; signal?: AbortSignal; trackTurn?: boolean; replaySessionId?: string };

/**
 * 每个 `appDataDir`（`antigravity-cli` / `antigravity`）只维护唯一一个常驻 `agy acp` 服务进程，
 * 复用于目录查询、历史回放、模型/命令发现以及所有活跃对话回合。
 * 多个 `agy acp` 并发访问同一 `conversations/` 会触发 SQLite `database is locked` 导致新建会话丢失索引；
 * 统一复用单实例后既彻底消除锁冲突，又把 `thread/start` 与 `thread/list` 冷启动耗时从 ~5s 降至 ~30ms。
 */
export class SharedReadonlyAcp {
  private client: AcpClient | undefined;
  private connecting: { ready: Promise<AcpClient>; controller: AbortController; waiters: Set<symbol> } | undefined;
  private retiring: { client: AcpClient; exited: Promise<void> } | undefined;
  private readonly turnUsers = new Map<AcpClient, { count: number; onIdle?: () => void }>();
  private readonly operationUsers = new Map<AcpClient, number>();
  private disposed = false;
  private readonly updateListeners = new Set<(sessionId: string, update: AcpSessionUpdate) => void>();

  constructor(
    private readonly executable: () => string,
    private readonly spawnTransport: SpawnAgyTransport,
    private readonly env: () => NodeJS.ProcessEnv = () => process.env,
    private readonly appDataDirName?: string,
    private readonly hasActiveTurn: () => boolean = () => false,
    private readonly accountSuspension?: AgyAccountSuspension,
  ) {}

  retireForAccountRecheck(abortStartup = false): void {
    if (this.client) void this.retire(this.client);
    if (abortStartup) this.connecting?.controller.abort();
  }

  subscribeUpdates(listener: (sessionId: string, update: AcpSessionUpdate) => void): () => void {
    this.updateListeners.add(listener);
    return () => {
      this.updateListeners.delete(listener);
    };
  }

  get pid(): number | undefined {
    return this.retiring?.client.pid ?? (this.client && !this.client.isClosed ? this.client.pid : undefined);
  }

  acquire(options?: AcquireOptions): Promise<AcpClient> {
    return this.acquireClient(options);
  }

  private async acquireClient(options?: AcquireOptions, allowRetiringList = false, trackOperation = false): Promise<AcpClient> {
    this.accountSuspension?.assertAvailable();
    if (this.disposed) {
      throw new RpcError(ErrorCode.internalError, "SharedReadonlyAcp has been closed");
    }
    const signal = options?.signal;
    if (signal?.aborted) {
      throw new RpcError(ErrorCode.internalError, "SharedReadonlyAcp acquire aborted");
    }
    if (this.retiring) {
      const { client, exited } = this.retiring;
      // 只有列表可复用仍由回合持有的旧客户端。最后一个回合释放后，所有请求都要等退出。
      if (allowRetiringList && this.turnUsers.has(client) && !client.isClosed) {
        return this.claimClient(client, false, trackOperation);
      }
      await this.waitForAcquire(exited, signal);
      return this.acquireClient(options, allowRetiringList, trackOperation);
    }
    const client = this.client;
    if (client && !client.isClosed) {
      if (options?.replaySessionId && client.hasAbandonedReplay(options.replaySessionId)) {
        if (this.turnUsers.has(client) || this.operationUsers.has(client) || client.hasPendingWork) {
          client.assertReplayAvailable(options.replaySessionId);
        }
        // Wait for the process to exit before loading the quarantined session
        // into a fresh transport. A healthy session never forces this restart.
        await this.waitForAcquire(this.retire(client), signal);
        return this.acquireClient(options, allowRetiringList, trackOperation);
      }
      return this.claimClient(client, options?.trackTurn === true, trackOperation);
    }
    if (!this.connecting) {
      const controller = new AbortController();
      const ready = this.connect(controller, options?.timeoutMs).finally(() => {
        this.connecting = undefined;
      });
      this.connecting = { ready, controller, waiters: new Set() };
    }
    const flight = this.connecting;
    if (flight.controller.signal.aborted) {
      await this.waitForAcquire(flight.ready.catch(() => {}), signal);
      return this.acquireClient(options, allowRetiringList, trackOperation);
    }
    const waiter = Symbol();
    flight.waiters.add(waiter);
    try {
      await this.waitForAcquire(flight.ready, signal, () => {
        flight.waiters.delete(waiter);
        if (flight.waiters.size === 0 && !this.hasActiveTurn()) {
          // 列表立即返回，初始化在后台完成回收，退出前继续占用 connecting。
          flight.controller.abort();
        }
      });
    } finally {
      flight.waiters.delete(waiter);
    }
    // 初始化完成后重新检查回收状态，并在交给回合前登记该客户端。
    return this.acquireClient(options, allowRetiringList, trackOperation);
  }

  private claimClient(client: AcpClient, trackTurn: boolean, trackOperation: boolean): AcpClient {
    if (trackTurn) {
      const users = this.turnUsers.get(client);
      if (users) users.count++;
      else this.turnUsers.set(client, { count: 1 });
    }
    if (trackOperation) this.operationUsers.set(client, (this.operationUsers.get(client) ?? 0) + 1);
    return client;
  }

  private async waitForAcquire<T>(pending: Promise<T>, signal?: AbortSignal, onCancel?: () => void): Promise<T> {
    if (!signal) return pending;
    let onAbort!: () => void;
    try {
      return await new Promise<T>((resolve, reject) => {
        onAbort = () => {
          reject(new RpcError(ErrorCode.internalError, "SharedReadonlyAcp acquire aborted"));
          onCancel?.();
        };
        void pending.then(resolve, reject);
        if (signal.aborted) onAbort();
        else signal.addEventListener("abort", onAbort, { once: true });
      });
    } finally {
      signal.removeEventListener("abort", onAbort);
    }
  }

  release(client: AcpClient): void {
    const users = this.turnUsers.get(client);
    if (!users || --users.count > 0) return;
    this.turnUsers.delete(client);
    users.onIdle?.();
  }

  private async connect(controller: AbortController, timeoutMs?: number): Promise<AcpClient> {
    const { signal } = controller;
    let createdClient: AcpClient | undefined;
    const generation = this.accountSuspension?.generation;
    const onAccountSuspended = () => {
      if (generation !== undefined) this.accountSuspension?.report(generation);
    };
    createdClient = await startAgyAcpClient(
      this.spawnTransport,
      {
        executable: this.executable(),
        cwd: os.tmpdir(),
        sandbox: false,
        ...(this.appDataDirName ? { appDataDirName: this.appDataDirName } : {}),
        env: this.env(),
        onAccountSuspended: () => {
          onAccountSuspended();
          // stderr 可能是 CLI 初始化时的唯一应答，不必继续等 initialize 超时。
          if (!createdClient && this.accountSuspension?.suspended) controller.abort();
        },
      },
      {
        onAccountSuspended,
        assertAccountAvailable: () => this.accountSuspension?.assertAvailable(generation),
        canPublishAccountMetadata: () => this.accountSuspension?.isAvailable(generation) ?? true,
        onSessionUpdate: (sessionId, update) => {
          for (const listener of this.updateListeners) {
            listener(sessionId, update);
          }
        },
        onClose: () => {
          if (createdClient && this.client === createdClient) {
            void this.retire(createdClient);
          }
        },
      },
      { signal, timeoutMs: Math.max(timeoutMs ?? 0, DEFAULT_ACP_INITIALIZE_TIMEOUT_MS) },
    );
    if (this.disposed || signal.aborted || createdClient.isClosed || this.accountSuspension?.suspended) {
      await createdClient.close().catch(() => {});
      throw new RpcError(ErrorCode.internalError, "SharedReadonlyAcp closed while connecting");
    }
    this.client = createdClient;
    return createdClient;
  }

  async retire(client: AcpClient): Promise<void> {
    if (this.client !== client) return;
    // 立即停止分配旧客户端，等它的最后一个使用者结束后再关闭进程。
    this.client = undefined;
    const users = this.turnUsers.get(client);
    const idle = users ? new Promise<void>((resolve) => { users.onIdle = resolve; }) : Promise.resolve();
    const exited = idle.then(() => client.close()).catch(() => {}).finally(() => {
      this.retiring = undefined;
    });
    this.retiring = { client, exited };
    await exited;
  }

  async sessionList(timeoutMs: number): Promise<AcpSessionSummary[]> {
    // 同一个时限覆盖取客户端、等待旧进程退出、RPC 和断线重试。
    const signal = AbortSignal.timeout(timeoutMs);
    try {
      return await this.useClient(
        (client) => client.sessionList(timeoutMs, signal),
        () => this.acquireClient({ timeoutMs, signal }, true, true),
      );
    } catch (error) {
      if (!signal.aborted) throw error;
      throw new RpcError(ErrorCode.internalError, `ACP session/list timed out after ${timeoutMs}ms`);
    }
  }

  use<T>(fn: (client: AcpClient) => Promise<T>, options?: Omit<AcquireOptions, "trackTurn">): Promise<T> {
    return this.useClient(fn, () => this.acquireClient(options, false, true), options?.signal);
  }

  private async useClient<T>(
    fn: (client: AcpClient) => Promise<T>,
    acquire: () => Promise<AcpClient>,
    retireOnAbort?: AbortSignal,
  ): Promise<T> {
    for (let attempt = 0; ; attempt++) {
      const client = await acquire();
      try {
        return await fn(client);
      } catch (error) {
        if (retireOnAbort?.aborted) {
          if (!this.hasActiveTurn() && !this.turnUsers.has(client) &&
              this.operationUsers.get(client) === 1 && !client.hasPendingWork) void this.retire(client);
          throw error;
        }
        // 保留触发停用的原始 RPC 错误，不能用关闭后的重连错误覆盖它。
        if (attempt > 0 || !client.isClosed || this.disposed || this.accountSuspension?.suspended || isAgySuspension(error)) {
          throw error;
        }
      } finally {
        const operations = this.operationUsers.get(client) ?? 0;
        if (operations > 1) this.operationUsers.set(client, operations - 1);
        else this.operationUsers.delete(client);
      }
    }
  }

  async close(): Promise<void> {
    this.disposed = true;
    this.connecting?.controller.abort();
    await this.connecting?.ready.catch(() => {});
    const retiring = this.retiring;
    if (retiring) {
      this.turnUsers.get(retiring.client)?.onIdle?.();
      await retiring.exited;
    }
    const current = this.client;
    this.client = undefined;
    if (current) {
      await current.close().catch(() => {});
    }
  }
}
