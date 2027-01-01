import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import { serveConnection } from "@mimi/appserver-kit/server/connection.ts";
import { SessionRegistry } from "@mimi/appserver-kit/session/registry.ts";
import type { AcpTransport } from "../src/acp/client.ts";
import type { AcpContentBlock, AcpPermissionOption, AcpPromptResult, AcpSessionUpdate } from "../src/acp/types.ts";
import { AgyHistoryStore, type AgyCatalog, type AgySessionBackend } from "../src/agy/catalog.ts";
import { AgyOverlay } from "../src/agy/overlay.ts";
import { detectExternalConcurrentWrite, readTranscriptTurns, type ExternalWriteBaseline, type TranscriptTurnSnapshot } from "../src/agy/transcript.ts";
import { capabilityDeclaration, createApp, type App } from "../src/app.ts";

interface Deferred<T> {
  promise: Promise<T>;
  resolve: (value: T) => void;
  reject: (error: Error) => void;
}

function deferred<T>(): Deferred<T> {
  let resolve!: (value: T) => void;
  let reject!: (error: Error) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

interface RecordedPromptCall {
  id: string | number;
  sessionId: string;
  prompt: AcpContentBlock[];
  text: string;
  resolve: (res: AcpPromptResult) => void;
  reject: (err: { code: number; message: string; data?: unknown }) => void;
  settled: boolean;
}

class SteerableFakeAcpServer {
  readonly promptCalls: RecordedPromptCall[] = [];
  readonly cancelledSessions: string[] = [];
  private nextSessionNum = 1;
  private nextServerReqId = 900;
  private readonly pendingServerReqs = new Map<string | number, (value: unknown) => void>();
  private sendFrameFn?: (frame: Record<string, unknown>) => void;
  private dropTransportFn?: () => void;
  private readonly sessions = new Set<string>();
  listedSessions: Array<{ sessionId: string; cwd: string; title?: string; updatedAt?: string }> = [];
  replayUpdatesBySession = new Map<string, AcpSessionUpdate[]>();
  onPromptArrived?: (call: RecordedPromptCall, server: SteerableFakeAcpServer) => void;
  onCancelArrived?: (sessionId: string, server: SteerableFakeAcpServer) => void;

  emitUpdate(sessionId: string, update: AcpSessionUpdate): void {
    this.sendFrameFn?.({ jsonrpc: "2.0", method: "session/update", params: { sessionId, update } });
  }

  requestPermission(
    sessionId: string,
    toolCall: { toolCallId: string; title?: string; kind?: string; rawInput?: Record<string, unknown> },
    options: AcpPermissionOption[],
  ): Promise<unknown> {
    const reqId = `steer-perm-${++this.nextServerReqId}`;
    return new Promise((resolve) => {
      this.pendingServerReqs.set(reqId, resolve);
      this.sendFrameFn?.({
        jsonrpc: "2.0",
        id: reqId,
        method: "session/request_permission",
        params: { sessionId, toolCall, options },
      });
    });
  }

  activePromptsFor(sessionId: string): RecordedPromptCall[] {
    return this.promptCalls.filter((call) => call.sessionId === sessionId && !call.settled);
  }

  dropTransport(): void {
    this.dropTransportFn?.();
  }

  readonly spawnTransport = (): AcpTransport => {
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    const sendFrame = (frame: Record<string, unknown>) => {
      if (!stdout.destroyed) stdout.write(`${JSON.stringify(frame)}\n`);
    };
    this.sendFrameFn = sendFrame;
    this.dropTransportFn = () => {
      if (!stdout.destroyed) stdout.end();
      if (!stdin.destroyed) stdin.end();
    };

    let buffer = "";
    stdin.on("data", (chunk: Buffer | string) => {
      buffer += typeof chunk === "string" ? chunk : chunk.toString("utf8");
      let idx = buffer.indexOf("\n");
      while (idx >= 0) {
        const line = buffer.slice(0, idx).trim();
        buffer = buffer.slice(idx + 1);
        idx = buffer.indexOf("\n");
        if (!line) continue;
        const msg = JSON.parse(line) as Record<string, unknown>;
        if (typeof msg.method !== "string" && "id" in msg) {
          const resolver = this.pendingServerReqs.get(msg.id as string | number);
          if (resolver) {
            this.pendingServerReqs.delete(msg.id as string | number);
            resolver(msg.result);
          }
          continue;
        }
        const id = msg.id as string | number | undefined;
        const method = String(msg.method ?? "");
        const params = (msg.params ?? {}) as Record<string, unknown>;

        if (method === "session/cancel") {
          const sid = String(params.sessionId ?? "");
          this.cancelledSessions.push(sid);
          this.onCancelArrived?.(sid, this);
          continue;
        }
        if (id === undefined) continue;

        if (method === "initialize") {
          sendFrame({
            jsonrpc: "2.0",
            id,
            result: {
              protocolVersion: 1,
              agentInfo: { name: "Antigravity ACP Server", version: "1.6.1" },
              agentCapabilities: { loadSession: true, promptCapabilities: { image: true, embeddedContext: true } },
            },
          });
          continue;
        }
        if (method === "session/new") {
          const sessionId = `steer-agy-session-${this.nextSessionNum++}`;
          this.sessions.add(sessionId);
          sendFrame({
            jsonrpc: "2.0",
            id,
            result: {
              sessionId,
              models: { availableModels: [{ modelId: "gemini-4-neon-high", name: "Gemini Neon (High)" }], currentModelId: "gemini-4-neon-high" },
              modes: { currentModeId: "default", availableModes: [{ id: "default", name: "Default" }] },
              configOptions: [],
            },
          });
          continue;
        }
        if (method === "session/list") {
          sendFrame({ jsonrpc: "2.0", id, result: { sessions: this.listedSessions } });
          continue;
        }
        if (method === "session/load") {
          const sid = String(params.sessionId ?? "");
          for (const update of this.replayUpdatesBySession.get(sid) ?? []) {
            sendFrame({ jsonrpc: "2.0", method: "session/update", params: { sessionId: sid, update } });
          }
          sendFrame({
            jsonrpc: "2.0",
            id,
            result: {
              models: { availableModels: [{ modelId: "gemini-4-neon-high", name: "Gemini Neon (High)" }], currentModelId: "gemini-4-neon-high" },
              modes: { currentModeId: "default", availableModes: [{ id: "default", name: "Default" }] },
              configOptions: [],
            },
          });
          continue;
        }
        if (method === "session/set_mode" || method === "session/set_config_option" || method === "session/close") {
          sendFrame({ jsonrpc: "2.0", id, result: {} });
          continue;
        }
        if (method === "session/prompt") {
          const sessionId = String(params.sessionId ?? "");
          const prompt = (params.prompt ?? []) as AcpContentBlock[];
          const text = prompt.find((b): b is { type: "text"; text: string } => b.type === "text")?.text ?? "";
          const call: RecordedPromptCall = {
            id,
            sessionId,
            prompt,
            text,
            settled: false,
            resolve: (res) => {
              if (call.settled) return;
              call.settled = true;
              sendFrame({ jsonrpc: "2.0", id, result: res });
            },
            reject: (err) => {
              if (call.settled) return;
              call.settled = true;
              sendFrame({ jsonrpc: "2.0", id, error: err });
            },
          };
          this.promptCalls.push(call);
          this.onPromptArrived?.(call, this);
        }
      }
    });

    return {
      stdin,
      stdout,
      pid: 45_001,
      async close() {
        stdin.end();
        stdout.end();
      },
    };
  };
}

interface RpcResponseError {
  code: number;
  message: string;
  data?: Record<string, unknown>;
}

async function connectClient(app: App, registry: SessionRegistry, sessionKey = "ios-steer-test") {
  const input = new PassThrough();
  const output = new PassThrough();
  const pending = new Map<number, { resolve: (v: unknown) => void; reject: (e: RpcResponseError) => void }>();
  const notifications: Array<{ method: string; params: Record<string, unknown> }> = [];
  const serverRequests: Array<{ id: string | number; method: string; params: Record<string, unknown> }> = [];
  let nextId = 1;

  let buffer = "";
  output.on("data", (chunk: Buffer | string) => {
    buffer += typeof chunk === "string" ? chunk : chunk.toString("utf8");
    let idx = buffer.indexOf("\n");
    while (idx >= 0) {
      const line = buffer.slice(0, idx).trim();
      buffer = buffer.slice(idx + 1);
      idx = buffer.indexOf("\n");
      if (!line) continue;
      const frame = JSON.parse(line) as Record<string, unknown>;
      if (typeof frame.method === "string" && "id" in frame) {
        serverRequests.push({
          id: frame.id as string | number,
          method: frame.method,
          params: (frame.params ?? {}) as Record<string, unknown>,
        });
      } else if (typeof frame.method === "string") {
        notifications.push({
          method: frame.method,
          params: (frame.params ?? {}) as Record<string, unknown>,
        });
      } else if (typeof frame.id === "number") {
        const entry = pending.get(frame.id);
        if (!entry) continue;
        pending.delete(frame.id);
        if (frame.error && typeof frame.error === "object") {
          entry.reject(frame.error as RpcResponseError);
        } else {
          entry.resolve(frame.result);
        }
      }
    }
  });

  const connPromise = serveConnection(input, output, {
    router: app.router,
    registry,
    log: () => {},
    onClientResponse: (session, generation, frame) => app.manager.handleClientResponse(session, generation, frame),
    onAnonymousSessionEnd: (session) => app.manager.unsubscribeSession(session),
  });
  input.write(`${JSON.stringify({ jsonrpc: "2.0", method: "_alleycat/attach", params: { sessionKey } })}\n`);

  const rpc = <T = Record<string, unknown>>(method: string, params?: Record<string, unknown>): Promise<T> => {
    const id = nextId++;
    return new Promise<T>((resolve, reject) => {
      pending.set(id, { resolve: resolve as (v: unknown) => void, reject });
      input.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, ...(params !== undefined ? { params } : {}) })}\n`);
    });
  };

  const replyServerRequest = (id: string | number, result: Record<string, unknown>) => {
    input.write(`${JSON.stringify({ jsonrpc: "2.0", id, result })}\n`);
  };

  const waitForNotification = async (
    predicate: (n: { method: string; params: Record<string, unknown> }) => boolean,
    timeoutMs = 3_000,
  ) => {
    const start = Date.now();
    while (Date.now() - start < timeoutMs) {
      const found = notifications.find(predicate);
      if (found) return found;
      await Bun.sleep(10);
    }
    throw new Error(`Timed out waiting for notification; saw: ${notifications.map((n) => n.method).join(", ")}`);
  };

  const waitForServerRequest = async (method: string, timeoutMs = 3_000) => {
    const start = Date.now();
    while (Date.now() - start < timeoutMs) {
      const found = serverRequests.find((r) => r.method === method);
      if (found) return found;
      await Bun.sleep(10);
    }
    throw new Error(`Timed out waiting for server request ${method}`);
  };

  await rpc("initialize", { clientInfo: { name: "test", version: "1.0.0" } });

  return {
    rpc,
    notifications,
    serverRequests,
    replyServerRequest,
    waitForNotification,
    waitForServerRequest,
    async disconnect() {
      input.end();
      await connPromise;
    },
  };
}

describe("mimi-agy-adapter turn/steer (#1579)", () => {
  let tempRoot = "";
  let fakeHome = "";
  let workspaceDir = "";
  let stateDir = "";

  beforeEach(async () => {
    tempRoot = await mkdtemp(path.join(os.tmpdir(), "mimi-agy-steer-"));
    fakeHome = path.join(tempRoot, "home");
    workspaceDir = path.join(tempRoot, "workspace");
    stateDir = path.join(tempRoot, "state");
    await mkdir(path.join(fakeHome, ".gemini", "antigravity-cli", "conversations"), { recursive: true });
    await mkdir(workspaceDir, { recursive: true });
  });

  afterEach(async () => {
    if (tempRoot) await rm(tempRoot, { recursive: true, force: true });
  });

  async function writeConversationDb(sessionId: string) {
    const dbPath = path.join(fakeHome, ".gemini", "antigravity-cli", "conversations", `${sessionId}.db`);
    await writeFile(dbPath, "", "utf8");
  }

  async function waitForOverlayCondition(
    predicate: (data: Record<string, unknown>) => boolean,
    timeoutMs = 3_000,
  ) {
    const overlayPath = path.join(stateDir, "overlay.json");
    const start = Date.now();
    while (Date.now() - start < timeoutMs) {
      try {
        const raw = await readFile(overlayPath, "utf8");
        const parsed = JSON.parse(raw) as Record<string, unknown>;
        if (predicate(parsed)) return parsed;
      } catch {
        // 等待落盘完成。
      }
      await Bun.sleep(10);
    }
    throw new Error("Timed out waiting for overlay.json settlement condition");
  }

  async function writeTranscriptSteps(sessionId: string, steps: Array<Record<string, unknown>>) {
    const logsDir = path.join(fakeHome, ".gemini", "antigravity-cli", "brain", sessionId, ".system_generated", "logs");
    await mkdir(logsDir, { recursive: true });
    const lines = steps.map((s) => JSON.stringify(s)).join("\n") + "\n";
    await writeFile(path.join(logsDir, "transcript.jsonl"), lines, "utf8");
  }

  async function setup(
    server: SteerableFakeAcpServer,
    extra: { externalWritePollMs?: number; steerHandoffTimeoutMs?: number } = {},
  ) {
    const app = createApp({
      stateDir,
      log: () => {},
      agyExecutable: () => "/usr/local/bin/fake-agy",
      probeAgy: async () => ({ version: "1.6.1" }),
      spawnTransport: server.spawnTransport,
      // The mock transport has no OS process. External changes are written to its real temporary transcript.
      findExternalHolderPid: async () => null,
      env: () => ({ HOME: fakeHome }),
      ...(extra.externalWritePollMs !== undefined ? { externalWritePollMs: extra.externalWritePollMs } : {}),
      ...(extra.steerHandoffTimeoutMs !== undefined ? { steerHandoffTimeoutMs: extra.steerHandoffTimeoutMs } : {}),
    });
    const registry = new SessionRegistry({
      idleTtlMs: 60_000,
      onExpire: (session) => app.manager.unsubscribeSession(session),
    });
    const client = await connectClient(app, registry);
    return {
      app,
      client,
      async close() {
        await client.disconnect();
        await app.close();
      },
    };
  }

  test("declares turn/steer in adapter capabilities", async () => {
    const server = new SteerableFakeAcpServer();
    const h = await setup(server);
    try {
      const caps = capabilityDeclaration(h.app.router);
      expect(caps.methods).toContain("turn/steer");
    } finally {
      await h.close();
    }
  });

  test("steers an active turn via concurrent ACP session/prompt handoff and keeps a single live turn", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
        server.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Working on step 1..." },
        });
      } else if (server.promptCalls.length === 2) {
        // 模拟真实 agy 1.6.1 acp：并发 prompt 到达后立即结算旧 prompt 并将回合归属移交到新 prompt。
        server.promptCalls[0]!.resolve({ stopReason: "end_turn" });
        p2Seen.resolve(call);
      }
    };

    const h = await setup(server);
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;

      const turnStart = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Run step 1 then step 2" }],
        clientUserMessageId: "msg-1",
      });
      const turnId = turnStart.turn.id;
      await p1Seen.promise;

      const steered = await h.client.rpc<{ turnId: string }>("turn/steer", {
        threadId,
        expectedTurnId: turnId,
        input: [{ type: "text", text: "Skip step 2 and summarize" }],
        clientUserMessageId: "msg-steer-1",
      });
      expect(steered.turnId).toBe(turnId);

      const p2 = await p2Seen.promise;
      expect(p2.text).toBe("Skip step 2 and summarize");
      // 旧 prompt 已结算但回合仍在运行，未提前发 turn/completed。
      expect(h.client.notifications.some((n) => n.method === "turn/completed")).toBe(false);

      // 实时时间线快照中已按顺序包含引导消息。
      const completedUserItems = h.client.notifications
        .filter((n) => n.method === "item/completed" && (n.params.item as { type?: string })?.type === "userMessage")
        .map((n) => n.params.item as { id: string; clientId: string | null; type: string; content: unknown[] });
      expect(completedUserItems).toEqual([
        { id: `${turnId}:user`, clientId: "msg-1", type: "userMessage", content: [{ type: "text", text: "Run step 1 then step 2" }] },
        { id: `${turnId}:user:2`, clientId: "msg-steer-1", type: "userMessage", content: [{ type: "text", text: "Skip step 2 and summarize" }] },
      ]);

      server.emitUpdate(threadId, {
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "Summary only." },
      });
      p2.resolve({
        stopReason: "end_turn",
        usage: { inputTokens: 1000, outputTokens: 120, thoughtTokens: 30, totalTokens: 1150 },
      });

      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { id: string; status: string }).id).toBe(turnId);
      expect((done.params.turn as { id: string; status: string }).status).toBe("completed");
      expect(h.client.notifications.filter((n) => n.method === "turn/completed")).toHaveLength(1);
    } finally {
      await h.close();
    }
  });

  test("serializes back-to-back double steer and settles only on the final prompt", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p3Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      const idx = server.promptCalls.length;
      if (idx === 1) {
        p1Seen.resolve(call);
      } else if (idx === 2) {
        server.promptCalls[0]!.resolve({ stopReason: "end_turn" });
      } else if (idx === 3) {
        server.promptCalls[1]!.resolve({ stopReason: "end_turn" });
        p3Seen.resolve(call);
      }
    };

    const h = await setup(server);
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Initial task" }],
        clientUserMessageId: "u-0",
      });
      await p1Seen.promise;

      const [s1, s2] = await Promise.all([
        h.client.rpc<{ turnId: string }>("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "Steer 1" }],
          clientUserMessageId: "u-1",
        }),
        h.client.rpc<{ turnId: string }>("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "Steer 2" }],
          clientUserMessageId: "u-2",
        }),
      ]);
      expect(s1.turnId).toBe(turn.id);
      expect(s2.turnId).toBe(turn.id);

      const p3 = await p3Seen.promise;
      expect(server.promptCalls.map((c) => c.text)).toEqual(["Initial task", "Steer 1", "Steer 2"]);
      expect(h.client.notifications.some((n) => n.method === "turn/completed")).toBe(false);

      p3.resolve({ stopReason: "end_turn" });
      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("completed");
    } finally {
      await h.close();
    }
  });

  test("cancelling after steer interrupts the latest prompt and finishes as interrupted", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
      } else if (server.promptCalls.length === 2) {
        server.promptCalls[0]!.resolve({ stopReason: "end_turn" });
        p2Seen.resolve(call);
      }
    };
    server.onCancelArrived = (sid) => {
      for (const active of server.activePromptsFor(sid)) {
        active.resolve({ stopReason: "cancelled" });
      }
    };

    const h = await setup(server);
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Long task" }],
      });
      await p1Seen.promise;

      await h.client.rpc("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: "Change direction" }],
      });
      await p2Seen.promise;

      await h.client.rpc("turn/interrupt", { threadId, turnId: turn.id });
      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("interrupted");
      expect(server.cancelledSessions).toContain(threadId);
    } finally {
      await h.close();
    }
  });

  test("rejects steer with accepted=false when idle, turnId mismatches, approval is pending, or upstream rejects", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
      } else if (server.promptCalls.length === 2) {
        // 模拟上游在审批/提问竞态下拒绝并发 prompt，且保持原 prompt 继续运行。
        call.reject({
          code: -32603,
          message: "Can't add this prompt to session: the running prompt is waiting for a permission or question answer; answer it or send session/cancel, then send this prompt again",
        });
      }
    };

    const h = await setup(server);
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;

      // 1) 无运行中回合
      await expect(
        h.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: `${threadId}:turn:1`,
          input: [{ type: "text", text: "hello" }],
        }),
      ).rejects.toMatchObject({ code: -32602, data: { accepted: false, reason: "no_active_turn" } });

      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Run command" }],
        clientUserMessageId: "u-start",
      });
      const p1 = await p1Seen.promise;

      // 2) expectedTurnId 不匹配
      await expect(
        h.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: `${threadId}:turn:999`,
          input: [{ type: "text", text: "wrong turn" }],
        }),
      ).rejects.toMatchObject({ code: -32602, data: { accepted: false, reason: "turn_id_mismatch", activeTurnId: turn.id } });

      // 3) 上游拒绝并发 prompt 时返回 accepted:false、不发假 userMessage 气泡且不破坏原回合
      await expect(
        h.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "upstream rejected steer" }],
          clientUserMessageId: "u-rejected-upstream",
        }),
      ).rejects.toMatchObject({ code: -32602, data: { accepted: false, reason: "waiting_on_approval" } });

      const userClientIds = h.client.notifications
        .filter((n) => n.method === "item/completed" && (n.params.item as { type?: string })?.type === "userMessage")
        .map((n) => (n.params.item as { clientId: string | null }).clientId);
      expect(userClientIds).toEqual(["u-start"]);
      expect(h.client.notifications.some((n) => n.method === "turn/completed")).toBe(false);

      // 4) 本地已有挂起审批时前置拒绝，不再向 ACP 发送额外 session/prompt
      const permPromise = server.requestPermission(
        threadId,
        { toolCallId: "cmd-1", kind: "execute", title: "Run echo hi" },
        [{ optionId: "allow", name: "Allow once", kind: "allow_once" }],
      );
      const approvalReq = await h.client.waitForServerRequest("item/commandExecution/requestApproval");
      const promptCountBeforeLocalGuard = server.promptCalls.length;
      await expect(
        h.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "local approval guard" }],
        }),
      ).rejects.toMatchObject({ code: -32602, data: { accepted: false, reason: "waiting_on_approval" } });
      expect(server.promptCalls.length).toBe(promptCountBeforeLocalGuard);

      // 回答原审批后原回合正常完成
      h.client.replyServerRequest(approvalReq.id, { decision: "accept" });
      await permPromise;
      p1.resolve({ stopReason: "end_turn" });
      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("completed");
    } finally {
      await h.close();
    }
  });

  test("external concurrent write detection accepts own steered inputs and still flags unexpected external writes", () => {
    const baseline: ExternalWriteBaseline = {
      userInputCount: 1,
      expectedPromptText: "Initial prompt",
      expectedSteerPrompts: ["First steer", "Second steer"],
    };
    const ownSteeredSnapshot: TranscriptTurnSnapshot = {
      path: "/tmp/transcript.jsonl",
      size: 512,
      mtimeMs: Date.now(),
      userInputs: ["old prompt", "Initial prompt", "First steer", "Second steer"],
      userInputStepIndices: [0, 3, 5, 6],
      lastStepIndex: 7,
      plannerResponseCount: 2,
      stepCount: 8,
    };
    expect(detectExternalConcurrentWrite(baseline, ownSteeredSnapshot)).toEqual({ detected: false });

    const extraExternalSnapshot: TranscriptTurnSnapshot = {
      ...ownSteeredSnapshot,
      userInputs: [...ownSteeredSnapshot.userInputs, "untracked desktop prompt"],
    };
    expect(detectExternalConcurrentWrite(baseline, extraExternalSnapshot)).toEqual({
      detected: true,
      reason: "multiple_user_inputs_during_active_turn",
    });

    const mismatchedSnapshot: TranscriptTurnSnapshot = {
      ...ownSteeredSnapshot,
      userInputs: ["old prompt", "Initial prompt", "someone else wrote this"],
    };
    expect(detectExternalConcurrentWrite(baseline, mismatchedSnapshot)).toEqual({
      detected: true,
      reason: "mismatched_user_input_during_active_turn",
    });
  });

  test("steered turn with live transcript updates and subsequent approval does not trigger false external-write conflict", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
      } else if (server.promptCalls.length === 2) {
        server.promptCalls[0]!.resolve({ stopReason: "end_turn" });
        p2Seen.resolve(call);
      }
    };

    const h = await setup(server, { externalWritePollMs: 40 });
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;

      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "First prompt" }],
      });
      await p1Seen.promise;
      await writeTranscriptSteps(threadId, [
        { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nFirst prompt\n</USER_REQUEST>" },
      ]);

      await h.client.rpc("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: "Second steered prompt" }],
      });
      const p2 = await p2Seen.promise;

      // 写入包含引导 USER_INPUT 的原生 transcript，并等待外部并发写轮询运行数次。
      await writeTranscriptSteps(threadId, [
        { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nFirst prompt\n</USER_REQUEST>" },
        { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "step 1" },
        { step_index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\nSecond steered prompt\n</USER_REQUEST>" },
      ]);
      await Bun.sleep(120);
      expect(h.client.notifications.some((n) => n.method === "turn/completed")).toBe(false);

      // 引导后触发权限审批：approvalBaseline 必须继承 expectedSteerPrompts，不能误报外部冲突。
      const permPromise = server.requestPermission(
        threadId,
        { toolCallId: "cmd-after-steer", kind: "execute", title: "Run after steer" },
        [{ optionId: "allow", name: "Allow once", kind: "allow_once" }],
      );
      const approvalReq = await h.client.waitForServerRequest("item/commandExecution/requestApproval");
      h.client.replyServerRequest(approvalReq.id, { decision: "accept" });
      const permRes = await permPromise;
      expect(permRes).toEqual({ outcome: { outcome: "selected", optionId: "allow" } });

      p2.resolve({ stopReason: "end_turn" });
      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("completed");
    } finally {
      await h.close();
    }
  });

  test("waits past 500ms for delayed upstream rejection, rolls back baseline, and preserves original turn", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
      } else if (server.promptCalls.length === 2) {
        // 模拟上游超过 500ms 后才返回审批阻塞拒绝（覆盖 PR #1582 P2 意见 1）。
        setTimeout(() => {
          call.reject({
            code: -32603,
            message: "Can't add this prompt to session: the running prompt is waiting for a permission or question answer",
          });
        }, 650);
      }
    };

    const h = await setup(server, { externalWritePollMs: 40 });
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Original prompt" }],
        clientUserMessageId: "u-orig",
      });
      const p1 = await p1Seen.promise;
      await writeTranscriptSteps(threadId, [
        { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nOriginal prompt\n</USER_REQUEST>" },
      ]);

      await expect(
        h.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "Delayed rejected steer" }],
          clientUserMessageId: "u-delayed-reject",
        }),
      ).rejects.toMatchObject({ code: -32602, data: { accepted: false, reason: "waiting_on_approval" } });

      // 未误发引导用户气泡，且原回合保持运行中。
      const userClientIds = h.client.notifications
        .filter((n) => n.method === "item/completed" && (n.params.item as { type?: string })?.type === "userMessage")
        .map((n) => (n.params.item as { clientId: string | null }).clientId);
      expect(userClientIds).toEqual(["u-orig"]);
      expect(h.client.notifications.some((n) => n.method === "turn/completed")).toBe(false);

      p1.resolve({ stopReason: "end_turn" });
      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("completed");
    } finally {
      await h.close();
    }
  });

  test("keeps handoff timeout distinct from acceptance, rolls back on late rejection, and preserves original turn", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();
    const p3Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      const idx = server.promptCalls.length;
      if (idx === 1) {
        p1Seen.resolve(call);
      } else if (idx === 2) {
        p2Seen.resolve(call);
        // 超过 steerHandoffTimeoutMs(60ms) 后才拒绝。
        setTimeout(() => {
          call.reject({
            code: -32603,
            message: "Can't add this prompt to session: the running prompt is waiting for a permission or question answer",
          });
        }, 140);
      } else if (idx === 3) {
        // 后续在迟到拒绝完成回滚后的新一轮合法引导应当正常成功。
        server.promptCalls[0]!.resolve({ stopReason: "end_turn" });
        p3Seen.resolve(call);
      }
    };

    const h = await setup(server, { steerHandoffTimeoutMs: 60, externalWritePollMs: 30 });
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Base prompt" }],
        clientUserMessageId: "u-base",
      });
      await p1Seen.promise;
      await writeTranscriptSteps(threadId, [
        { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nBase prompt\n</USER_REQUEST>" },
      ]);

      // 超时返回不确定错误（-32603，不带 accepted:false，不提前发 userMessage）。
      await expect(
        h.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "Timed out then rejected" }],
          clientUserMessageId: "u-timeout-reject",
        }),
      ).rejects.toMatchObject({ code: -32603, data: { reason: "steer_handoff_timeout" } });
      await p2Seen.promise;

      const userIdsAfterTimeout = h.client.notifications
        .filter((n) => n.method === "item/completed" && (n.params.item as { type?: string })?.type === "userMessage")
        .map((n) => (n.params.item as { clientId: string | null }).clientId);
      expect(userIdsAfterTimeout).toEqual(["u-base"]);

      // 等迟到拒绝到达并完成回滚；原回合不得因迟到拒绝失败。
      await Bun.sleep(160);
      expect(h.client.notifications.some((n) => n.method === "turn/completed")).toBe(false);

      // 迟到拒绝后，新的合法引导可以正常接管；同时验证前一条被拒文本已从 externalWriteBaseline 回滚。
      const followUp = await h.client.rpc<{ turnId: string }>("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: "Recovered valid steer" }],
        clientUserMessageId: "u-recovered",
      });
      expect(followUp.turnId).toBe(turn.id);
      const p3 = await p3Seen.promise;

      // 若此前被拒文本未回滚，写入与“被拒文本 + 合法引导”同时存在的 transcript 会被放过；
      // 正确回滚后，仅写入合法引导应不报冲突，回合可正常完成。
      await writeTranscriptSteps(threadId, [
        { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nBase prompt\n</USER_REQUEST>" },
        { step_index: 1, type: "USER_INPUT", content: "<USER_REQUEST>\nRecovered valid steer\n</USER_REQUEST>" },
      ]);
      await Bun.sleep(90);
      expect(h.client.notifications.some((n) => n.method === "turn/completed")).toBe(false);

      p3.resolve({ stopReason: "end_turn" });
      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("completed");
    } finally {
      await h.close();
    }
  });

  test("waits for a timed-out steer to finish before settling if upstream actually handed off late", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
      } else if (server.promptCalls.length === 2) {
        p2Seen.resolve(call);
        setTimeout(() => {
          server.promptCalls[0]!.resolve({ stopReason: "end_turn" });
        }, 100);
      }
    };

    const h = await setup(server, { steerHandoffTimeoutMs: 50 });
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Slow handoff base" }],
      });
      await p1Seen.promise;

      await expect(
        h.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "Late confirmed steer" }],
          clientUserMessageId: "u-late-ok",
        }),
      ).rejects.toMatchObject({ code: -32603, data: { reason: "steer_handoff_timeout" } });

      const p2 = await p2Seen.promise;
      // p1 在 100ms 结算，但 p2 仍在运行；runPrompt 必须等 p2 结束才发 turn/completed。
      await Bun.sleep(130);
      expect(h.client.notifications.some((n) => n.method === "turn/completed")).toBe(false);

      p2.resolve({
        stopReason: "end_turn",
        usage: { inputTokens: 500, outputTokens: 80, thoughtTokens: 10, totalTokens: 590 },
      });
      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("completed");
    } finally {
      await h.close();
    }
  });

  test("preserves FIFO order when a localImage steer is immediately followed by a text-only steer", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p3Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      const idx = server.promptCalls.length;
      if (idx === 1) {
        p1Seen.resolve(call);
      } else if (idx === 2) {
        server.promptCalls[0]!.resolve({ stopReason: "end_turn" });
      } else if (idx === 3) {
        server.promptCalls[1]!.resolve({ stopReason: "end_turn" });
        p3Seen.resolve(call);
      }
    };

    const imagePath = path.join(workspaceDir, "screenshot.png");
    // 写入稍大的文件以确保 readFile 异步 I/O 跨过事件循环，稳定复现并发先后竞争（PR #1582 P2 意见 2）。
    await writeFile(imagePath, Buffer.alloc(512 * 1024, 0x89));

    const h = await setup(server);
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Initial task" }],
        clientUserMessageId: "u-0",
      });
      await p1Seen.promise;

      const [s1, s2] = await Promise.all([
        h.client.rpc<{ turnId: string }>("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [
            { type: "text", text: "First steer with image" },
            { type: "localImage", path: imagePath },
          ],
          clientUserMessageId: "u-img-1",
        }),
        h.client.rpc<{ turnId: string }>("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "Second text-only correction" }],
          clientUserMessageId: "u-txt-2",
        }),
      ]);
      expect(s1.turnId).toBe(turn.id);
      expect(s2.turnId).toBe(turn.id);

      const p3 = await p3Seen.promise;
      expect(server.promptCalls.map((c) => c.text)).toEqual([
        "Initial task",
        "First steer with image",
        "Second text-only correction",
      ]);
      expect(server.promptCalls[1]!.prompt.some((b) => b.type === "image")).toBe(true);

      const completedUserItems = h.client.notifications
        .filter((n) => n.method === "item/completed" && (n.params.item as { type?: string })?.type === "userMessage")
        .map((n) => ({
          id: (n.params.item as { id: string }).id,
          clientId: (n.params.item as { clientId: string | null }).clientId,
        }));
      expect(completedUserItems).toEqual([
        { id: `${turn.id}:user`, clientId: "u-0" },
        { id: `${turn.id}:user:2`, clientId: "u-img-1" },
        { id: `${turn.id}:user:3`, clientId: "u-txt-2" },
      ]);

      p3.resolve({ stopReason: "end_turn" });
      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("completed");
    } finally {
      await h.close();
    }
  });

  test("buffers post-handoff assistant updates until steer userMessage is appended without merging into pre-steer message", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
        server.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Pre-steer start" },
        });
      } else if (server.promptCalls.length === 2) {
        // 先发出一条交接前增量（应留在引导前消息中），再同步结算旧 prompt 并立刻发出引导后回复（覆盖 PR #1582 新 P2）。
        server.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: " + pre-handoff tail" },
        });
        server.promptCalls[0]!.resolve({ stopReason: "end_turn" });
        server.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Post-steer reply" },
        });
        p2Seen.resolve(call);
      }
    };

    const h = await setup(server);
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Initial question" }],
        clientUserMessageId: "u-init",
      });
      await p1Seen.promise;

      const steered = await h.client.rpc<{ turnId: string }>("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: "Redirect now" }],
        clientUserMessageId: "u-redirect",
      });
      expect(steered.turnId).toBe(turn.id);

      const p2 = await p2Seen.promise;
      p2.resolve({ stopReason: "end_turn" });
      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("completed");

      const completedTimeline = h.client.notifications
        .filter((n) => n.method === "item/completed")
        .map((n) => {
          const item = n.params.item as { type: string; id: string; clientId?: string | null; text?: string };
          return item.type === "agentMessage"
            ? { type: item.type, id: item.id, text: item.text }
            : { type: item.type, id: item.id, clientId: item.clientId };
        });

      expect(completedTimeline).toEqual([
        { type: "userMessage", id: `${turn.id}:user`, clientId: "u-init" },
        { type: "agentMessage", id: `${turn.id}:msg:1`, text: "Pre-steer start + pre-handoff tail" },
        { type: "userMessage", id: `${turn.id}:user:2`, clientId: "u-redirect" },
        { type: "agentMessage", id: `${turn.id}:msg:2`, text: "Post-steer reply" },
      ]);
    } finally {
      await h.close();
    }
  });

  test("preserves steer userMessage before reply even when handoff, update, and next prompt completion arrive synchronously", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
        server.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Before steer" },
        });
      } else if (server.promptCalls.length === 2) {
        server.promptCalls[0]!.resolve({ stopReason: "end_turn" });
        server.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Instant steered answer" },
        });
        call.resolve({
          stopReason: "end_turn",
          usage: { inputTokens: 300, outputTokens: 40, thoughtTokens: 5, totalTokens: 345 },
        });
      }
    };

    const h = await setup(server);
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Start work" }],
        clientUserMessageId: "u-start-sync",
      });
      await p1Seen.promise;

      const steered = await h.client.rpc<{ turnId: string }>("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: "Finish immediately" }],
        clientUserMessageId: "u-finish-sync",
      });
      expect(steered.turnId).toBe(turn.id);

      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("completed");

      const completedTimeline = h.client.notifications
        .filter((n) => n.method === "item/completed")
        .map((n) => {
          const item = n.params.item as { type: string; id: string; clientId?: string | null; text?: string };
          return item.type === "agentMessage"
            ? { type: item.type, id: item.id, text: item.text }
            : { type: item.type, id: item.id, clientId: item.clientId };
        });

      expect(completedTimeline).toEqual([
        { type: "userMessage", id: `${turn.id}:user`, clientId: "u-start-sync" },
        { type: "agentMessage", id: `${turn.id}:msg:1`, text: "Before steer" },
        { type: "userMessage", id: `${turn.id}:user:2`, clientId: "u-finish-sync" },
        { type: "agentMessage", id: `${turn.id}:msg:2`, text: "Instant steered answer" },
      ]);
    } finally {
      await h.close();
    }
  });

  test("persists accepted steer clientUserMessageId across refresh and adapter restart with transcript history", async () => {
    const server1 = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();
    const p3Seen = deferred<RecordedPromptCall>();
    const longSteerPrompt = `${"Please keep the existing API contract intact and also update the pagination cursor tests ".repeat(4)}tail-marker`;
    expect(longSteerPrompt.length).toBeGreaterThan(240);

    server1.onPromptArrived = (call) => {
      const idx = server1.promptCalls.length;
      if (idx === 1) {
        p1Seen.resolve(call);
        server1.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Working on initial task" },
        });
      } else if (idx === 2) {
        server1.promptCalls[0]!.resolve({ stopReason: "end_turn" });
        server1.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Handling first steer" },
        });
        p2Seen.resolve(call);
      } else if (idx === 3) {
        server1.promptCalls[1]!.resolve({ stopReason: "end_turn" });
        server1.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Handling long second steer" },
        });
        p3Seen.resolve(call);
      }
    };

    const h1 = await setup(server1);
    let threadId = "";
    try {
      const started = await h1.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      threadId = started.thread.id;
      const { turn } = await h1.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Initial task" }],
        clientUserMessageId: "client-initial",
      });
      await p1Seen.promise;

      await h1.client.rpc<{ turnId: string }>("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: "Steer one" }],
        clientUserMessageId: "client-steer-1",
      });
      await p2Seen.promise;

      await h1.client.rpc<{ turnId: string }>("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: longSteerPrompt }],
        clientUserMessageId: "client-steer-long-2",
      });
      const p3 = await p3Seen.promise;

      // 模拟原生 transcript 将初始输入和两次引导拆分为 3 个独立 USER_INPUT 回合落盘。
      await writeConversationDb(threadId);
      await writeTranscriptSteps(threadId, [
        { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>Initial task</USER_REQUEST>", created_at: "2026-12-21T08:00:00.000Z" },
        { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "Working on initial task", created_at: "2026-12-21T08:00:01.000Z" },
        { step_index: 2, type: "USER_INPUT", content: "<USER_REQUEST>Steer one</USER_REQUEST>", created_at: "2026-12-21T08:00:02.000Z" },
        { step_index: 3, type: "PLANNER_RESPONSE", status: "DONE", content: "Handling first steer", created_at: "2026-12-21T08:00:03.000Z" },
        { step_index: 4, type: "USER_INPUT", content: `<USER_REQUEST>${longSteerPrompt}</USER_REQUEST>`, created_at: "2026-12-21T08:00:04.000Z" },
        { step_index: 5, type: "PLANNER_RESPONSE", status: "DONE", content: "Handling long second steer", created_at: "2026-12-21T08:00:05.000Z" },
      ]);
      server1.listedSessions = [{ sessionId: threadId, cwd: workspaceDir, title: "Steered session", updatedAt: "2026-12-21T08:00:05.000Z" }];

      p3.resolve({ stopReason: "end_turn" });
      const done = await h1.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("completed");

      // 1) 同进程刷新（thread/items/list）：即使在落盘完成前后也必须保留全部 3 条 clientId。
      const sameProcessItems = await h1.client.rpc<{
        data: Array<{ turnId: string; item: { type: string; clientId?: string | null } }>;
      }>("thread/items/list", { threadId, limit: 20 });
      const sameProcessUsers = sameProcessItems.data
        .filter((entry) => entry.item.type === "userMessage")
        .map((entry) => ({ turnId: entry.turnId, clientId: entry.item.clientId }));
      expect(sameProcessUsers).toEqual([
        { turnId: `${threadId}:turn:1`, clientId: "client-initial" },
        { turnId: `${threadId}:turn:2`, clientId: "client-steer-1" },
        { turnId: `${threadId}:turn:3`, clientId: "client-steer-long-2" },
      ]);

      await waitForOverlayCondition((data) => {
        const sessions = data.sessions as Record<string, { turnAttempts?: Array<{ status?: string; steerIdentities?: Array<{ nativeUserStepIndex?: number }> }> }> | undefined;
        const attempt = sessions?.[threadId]?.turnAttempts?.[0];
        return attempt?.status === "completed"
          && attempt.steerIdentities?.length === 2
          && attempt.steerIdentities[0]?.nativeUserStepIndex === 2
          && attempt.steerIdentities[1]?.nativeUserStepIndex === 4;
      });
    } finally {
      await h1.close();
    }

    // 2) 模拟适配器重启：全新 createApp 复用同一 stateDir 与 transcript，核对冷投影恢复。
    const server2 = new SteerableFakeAcpServer();
    server2.listedSessions = [{ sessionId: threadId, cwd: workspaceDir, title: "Steered session", updatedAt: "2026-12-21T08:00:05.000Z" }];
    const h2 = await setup(server2);
    try {
      const reopenedItems = await h2.client.rpc<{
        data: Array<{ turnId: string; item: { type: string; clientId?: string | null } }>;
      }>("thread/items/list", { threadId, limit: 20 });
      const reopenedUsers = reopenedItems.data
        .filter((entry) => entry.item.type === "userMessage")
        .map((entry) => ({ turnId: entry.turnId, clientId: entry.item.clientId }));
      expect(reopenedUsers).toEqual([
        { turnId: `${threadId}:turn:1`, clientId: "client-initial" },
        { turnId: `${threadId}:turn:2`, clientId: "client-steer-1" },
        { turnId: `${threadId}:turn:3`, clientId: "client-steer-long-2" },
      ]);
    } finally {
      await h2.close();
    }
  });

  test("restores steer clientId after restart via ACP replay without misbinding identical-text steers lacking clientId", async () => {
    const server1 = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();
    const p3Seen = deferred<RecordedPromptCall>();

    server1.onPromptArrived = (call) => {
      const idx = server1.promptCalls.length;
      if (idx === 1) {
        p1Seen.resolve(call);
        server1.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Reply 0" },
        });
      } else if (idx === 2) {
        server1.promptCalls[0]!.resolve({ stopReason: "end_turn" });
        server1.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Reply 1" },
        });
        p2Seen.resolve(call);
      } else if (idx === 3) {
        server1.promptCalls[1]!.resolve({ stopReason: "end_turn" });
        server1.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Reply 2" },
        });
        p3Seen.resolve(call);
      }
    };

    const h1 = await setup(server1);
    let threadId = "";
    try {
      const started = await h1.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      threadId = started.thread.id;
      const { turn } = await h1.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "continue" }],
        clientUserMessageId: "c-init",
      });
      await p1Seen.promise;

      // 第一条引导不带 clientUserMessageId，第二条引导与第一条文本完全相同但带 clientUserMessageId。
      await h1.client.rpc<{ turnId: string }>("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: "continue" }],
      });
      await p2Seen.promise;

      await h1.client.rpc<{ turnId: string }>("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: "continue" }],
        clientUserMessageId: "c-steer-2",
      });
      const p3 = await p3Seen.promise;
      await writeConversationDb(threadId);
      p3.resolve({ stopReason: "end_turn" });
      await h1.client.waitForNotification((n) => n.method === "turn/completed");
      await waitForOverlayCondition((data) => {
        const sessions = data.sessions as Record<string, { turnAttempts?: Array<{ status?: string; steerIdentities?: Array<{ clientId?: string }> }> }> | undefined;
        const attempt = sessions?.[threadId]?.turnAttempts?.[0];
        return attempt?.status === "completed"
          && attempt.steerIdentities?.length === 1
          && attempt.steerIdentities[0]?.clientId === "c-steer-2";
      });
    } finally {
      await h1.close();
    }

    // 无 transcript 文件，仅通过 ACP session/load 回放投影历史。
    const server2 = new SteerableFakeAcpServer();
    server2.listedSessions = [{ sessionId: threadId, cwd: workspaceDir, title: "Replay session", updatedAt: "2026-12-21T08:10:00.000Z" }];
    server2.replayUpdatesBySession.set(threadId, [
      { sessionUpdate: "user_message_chunk", content: { type: "text", text: "continue" } },
      { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Reply 0" } },
      { sessionUpdate: "user_message_chunk", content: { type: "text", text: "continue" } },
      { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Reply 1" } },
      { sessionUpdate: "user_message_chunk", content: { type: "text", text: "continue" } },
      { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Reply 2" } },
    ]);

    const h2 = await setup(server2);
    try {
      const items = await h2.client.rpc<{
        data: Array<{ turnId: string; item: { type: string; clientId?: string | null } }>;
      }>("thread/items/list", { threadId, limit: 20 });
      const users = items.data
        .filter((entry) => entry.item.type === "userMessage")
        .map((entry) => ({ turnId: entry.turnId, clientId: entry.item.clientId }));
      expect(users).toEqual([
        { turnId: `${threadId}:turn:1`, clientId: "c-init" },
        { turnId: `${threadId}:turn:2`, clientId: null },
        { turnId: `${threadId}:turn:3`, clientId: "c-steer-2" },
      ]);
    } finally {
      await h2.close();
    }
  });

  test("persists late-confirmed timed-out steer clientId and never persists rejected steer clientId", async () => {
    const server1 = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();
    const p3Seen = deferred<RecordedPromptCall>();

    server1.onPromptArrived = (call) => {
      const idx = server1.promptCalls.length;
      if (idx === 1) {
        p1Seen.resolve(call);
      } else if (idx === 2) {
        // 拒绝本次引导：绝不能持久化其 clientId。
        call.reject({ code: -32603, message: "waiting for a permission" });
        p2Seen.resolve(call);
      } else if (idx === 3) {
        // 交接超时后才迟到确认：必须持久化其 clientId 供客户端对账。
        p3Seen.resolve(call);
        setTimeout(() => server1.promptCalls[0]!.resolve({ stopReason: "end_turn" }), 90);
      }
    };

    const h1 = await setup(server1, { steerHandoffTimeoutMs: 40 });
    let threadId = "";
    try {
      const started = await h1.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      threadId = started.thread.id;
      const { turn } = await h1.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Initial work" }],
        clientUserMessageId: "c-base",
      });
      await p1Seen.promise;

      await expect(
        h1.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "Same text steer" }],
          clientUserMessageId: "c-rejected-must-not-persist",
        }),
      ).rejects.toMatchObject({ code: -32602, data: { accepted: false, reason: "waiting_on_approval" } });
      await p2Seen.promise;

      await expect(
        h1.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "Same text steer" }],
          clientUserMessageId: "c-late-confirmed",
        }),
      ).rejects.toMatchObject({ code: -32603, data: { reason: "steer_handoff_timeout" } });

      const p3 = await p3Seen.promise;
      await writeConversationDb(threadId);
      await writeTranscriptSteps(threadId, [
        { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>Initial work</USER_REQUEST>", created_at: "2026-12-21T08:20:00.000Z" },
        { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "Part 1", created_at: "2026-12-21T08:20:01.000Z" },
        { step_index: 2, type: "USER_INPUT", content: "<USER_REQUEST>Same text steer</USER_REQUEST>", created_at: "2026-12-21T08:20:02.000Z" },
        { step_index: 3, type: "PLANNER_RESPONSE", status: "DONE", content: "Part 2", created_at: "2026-12-21T08:20:03.000Z" },
      ]);
      await Bun.sleep(110);
      p3.resolve({ stopReason: "end_turn" });
      await h1.client.waitForNotification((n) => n.method === "turn/completed");
      await waitForOverlayCondition((data) => {
        const sessions = data.sessions as Record<string, { turnAttempts?: Array<{ status?: string; steerIdentities?: Array<{ clientId?: string; nativeUserStepIndex?: number }> }> }> | undefined;
        const attempt = sessions?.[threadId]?.turnAttempts?.[0];
        return attempt?.status === "completed"
          && attempt.steerIdentities?.length === 1
          && attempt.steerIdentities[0]?.clientId === "c-late-confirmed"
          && attempt.steerIdentities[0]?.nativeUserStepIndex === 2;
      });
    } finally {
      await h1.close();
    }

    const server2 = new SteerableFakeAcpServer();
    server2.listedSessions = [{ sessionId: threadId, cwd: workspaceDir, title: "Late confirm", updatedAt: "2026-12-21T08:20:03.000Z" }];
    const h2 = await setup(server2);
    try {
      const items = await h2.client.rpc<{
        data: Array<{ turnId: string; item: { type: string; clientId?: string | null } }>;
      }>("thread/items/list", { threadId, limit: 20 });
      const users = items.data
        .filter((entry) => entry.item.type === "userMessage")
        .map((entry) => ({ turnId: entry.turnId, clientId: entry.item.clientId }));
      expect(users).toEqual([
        { turnId: `${threadId}:turn:1`, clientId: "c-base" },
        { turnId: `${threadId}:turn:2`, clientId: "c-late-confirmed" },
      ]);
    } finally {
      await h2.close();
    }
  });

  test("retains steer clientId after mid-turn crash before settlement and after archivedTurnAttempts compaction", async () => {
    const overlayPath = path.join(stateDir, "overlay.json");
    const sessionId = "crash-and-archive-session";
    const overlay1 = new AgyOverlay(overlayPath);

    // 1) 回合尚处于 inProgress（模拟接受引导后进程崩溃未执行结算）时，新加载的 overlay 仍能恢复引导 clientId。
    const reserved = await overlay1.reserveTurnAttempt(sessionId, {
      minTurnOrdinal: 1,
      afterPersistedTurnCount: 0,
      promptText: "First message",
      clientId: "c-first",
      startedAtMs: 1_000,
    });
    await overlay1.recordSession(sessionId, {
      steerIdentityUpdate: {
        attemptId: reserved.attemptId,
        turnId: reserved.turnId,
        afterPersistedTurnCount: 0,
        entry: {
          steerOrder: 1,
          clientId: "c-crash-steer",
          promptText: "First message",
          afterPersistedTurnCount: 1,
          startedAtMs: 1_500,
        },
      },
    });
    await overlay1.flush();

    // 写入与初始提示词完全同文本的引导转写，验证不会错绑到原生下标 0。
    await writeTranscriptSteps(sessionId, [
      { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>First message</USER_REQUEST>", created_at: "2026-12-21T08:30:00.000Z" },
      { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "Part A", created_at: "2026-12-21T08:30:01.000Z" },
      { step_index: 2, type: "USER_INPUT", content: "<USER_REQUEST>First message</USER_REQUEST>", created_at: "2026-12-21T08:30:02.000Z" },
      { step_index: 3, type: "PLANNER_RESPONSE", status: "DONE", content: "Part B", created_at: "2026-12-21T08:30:03.000Z" },
    ]);
    const transcriptPath = path.join(fakeHome, ".gemini", "antigravity-cli", "brain", sessionId, ".system_generated", "logs", "transcript.jsonl");
    const nativeTurns = await readTranscriptTurns(sessionId, workspaceDir, transcriptPath, false, false);

    const overlayReloaded = new AgyOverlay(overlayPath);
    await overlayReloaded.load();
    const store1 = new AgyHistoryStore(
      {} as AgyCatalog,
      {} as AgySessionBackend,
      undefined,
      undefined,
      undefined,
      (sid) => overlayReloaded.getTurnAttempts(sid),
    );
    const projectedCrash = store1.projectHistory(sessionId, nativeTurns);
    expect(
      projectedCrash.turns.map((t) => t.items.find((i) => i.type === "userMessage")?.clientId ?? null),
    ).toEqual([null, "c-crash-steer"]);

    // 2) 追加超过 200 条后续回合触发 archivedTurnAttempts 紧凑化后，原引导 clientId 仍保留。
    for (let i = 0; i < 205; i += 1) {
      const next = await overlayReloaded.reserveTurnAttempt(sessionId, {
        minTurnOrdinal: i + 3,
        afterPersistedTurnCount: i + 2,
        promptText: `Later prompt ${i}`,
        clientId: `c-later-${i}`,
      });
      await overlayReloaded.recordSession(sessionId, {
        turnAttemptUpdate: {
          attemptId: next.attemptId,
          turnId: next.turnId,
          status: "completed",
        },
      });
    }
    await overlayReloaded.flush();

    const overlayAfterArchive = new AgyOverlay(overlayPath);
    await overlayAfterArchive.load();
    const store2 = new AgyHistoryStore(
      {} as AgyCatalog,
      {} as AgySessionBackend,
      undefined,
      undefined,
      undefined,
      (sid) => overlayAfterArchive.getTurnAttempts(sid),
    );
    const projectedArchived = store2.projectHistory(sessionId, nativeTurns);
    expect(
      projectedArchived.turns.map((t) => t.items.find((i) => i.type === "userMessage")?.clientId ?? null),
    ).toEqual([null, "c-crash-steer"]);
  });

  test("propagates replacement failure and preserves steer identity after a timed-out steer hands off late", async () => {
    const server1 = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();

    server1.onPromptArrived = (call) => {
      const idx = server1.promptCalls.length;
      if (idx === 1) {
        p1Seen.resolve(call);
        server1.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Pre-handoff output" },
        });
      } else if (idx === 2) {
        p2Seen.resolve(call);
        // 超过 steerHandoffTimeoutMs(40ms) 后原 prompt 才完成交接，并紧接着发出一条引导后增量。
        setTimeout(() => {
          server1.promptCalls[0]!.resolve({ stopReason: "end_turn" });
          server1.emitUpdate(call.sessionId, {
            sessionUpdate: "agent_message_chunk",
            content: { type: "text", text: "Post-handoff partial" },
          });
        }, 90);
      }
    };

    const h1 = await setup(server1, { steerHandoffTimeoutMs: 40, externalWritePollMs: 30 });
    let threadId = "";
    let turnId = "";
    try {
      const started = await h1.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      threadId = started.thread.id;
      const { turn } = await h1.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Initial task" }],
        clientUserMessageId: "u-late-handoff-init",
      });
      turnId = turn.id;
      await p1Seen.promise;

      await expect(
        h1.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "Late handed-off steer" }],
          clientUserMessageId: "u-late-handoff-steer",
        }),
      ).rejects.toMatchObject({ code: -32603, data: { reason: "steer_handoff_timeout" } });

      const p2 = await p2Seen.promise;
      // 等原 prompt 在 90ms 完成迟到交接；此时引导用户消息应已插入且位于引导后回复之前。
      await h1.client.waitForNotification(
        (n) =>
          n.method === "item/completed"
          && (n.params.item as { type?: string; clientId?: string | null })?.type === "userMessage"
          && (n.params.item as { clientId?: string | null }).clientId === "u-late-handoff-steer",
      );

      // 模拟原生 transcript 已写入两条 USER_INPUT，验证不会误报外部并发写冲突。
      await writeConversationDb(threadId);
      await writeTranscriptSteps(threadId, [
        { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>Initial task</USER_REQUEST>", created_at: "2026-12-21T09:00:00.000Z" },
        { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "Pre-handoff output", created_at: "2026-12-21T09:00:01.000Z" },
        { step_index: 2, type: "USER_INPUT", content: "<USER_REQUEST>Late handed-off steer</USER_REQUEST>", created_at: "2026-12-21T09:00:02.000Z" },
        { step_index: 3, type: "ERROR_MESSAGE", content: "replacement prompt failed upstream", created_at: "2026-12-21T09:00:03.000Z" },
      ]);
      await Bun.sleep(60);
      expect(h1.client.notifications.some((n) => n.method === "turn/completed")).toBe(false);

      // 替代 prompt 随后报错失败：必须传播失败终态，绝不能沿用原 prompt 的 end_turn 报 completed。
      p2.reject({ code: -32603, message: "replacement prompt failed upstream" });
      const done = await h1.client.waitForNotification((n) => n.method === "turn/completed");
      const finishedTurn = done.params.turn as { status: string; error: { message: string } | null };
      expect(finishedTurn.status).toBe("failed");
      expect(finishedTurn.error?.message).toContain("replacement prompt failed upstream");

      // 核对迟到交接同样保证 userMessage 位于引导后增量之前。
      const completedTimeline = h1.client.notifications
        .filter((n) => n.method === "item/completed")
        .map((n) => {
          const item = n.params.item as { type: string; id: string; clientId?: string | null; text?: string };
          return item.type === "agentMessage"
            ? { type: item.type, id: item.id, text: item.text }
            : { type: item.type, id: item.id, clientId: item.clientId };
        });
      expect(completedTimeline).toEqual([
        { type: "userMessage", id: `${turnId}:user`, clientId: "u-late-handoff-init" },
        { type: "agentMessage", id: `${turnId}:msg:1`, text: "Pre-handoff output" },
        { type: "userMessage", id: `${turnId}:user:2`, clientId: "u-late-handoff-steer" },
        { type: "agentMessage", id: `${turnId}:msg:2`, text: "Post-handoff partial" },
      ]);

      await waitForOverlayCondition((data) => {
        const sessions = data.sessions as Record<string, { turnAttempts?: Array<{ status?: string; steerIdentities?: Array<{ clientId?: string; nativeUserStepIndex?: number }> }> }> | undefined;
        const attempt = sessions?.[threadId]?.turnAttempts?.[0];
        return attempt?.status === "failed"
          && attempt.steerIdentities?.length === 1
          && attempt.steerIdentities[0]?.clientId === "u-late-handoff-steer"
          && attempt.steerIdentities[0]?.nativeUserStepIndex === 2;
      });
    } finally {
      await h1.close();
    }

    // 适配器重启后，失败的迟到交接引导依然能按 clientId 恢复身份。
    const server2 = new SteerableFakeAcpServer();
    server2.listedSessions = [{ sessionId: threadId, cwd: workspaceDir, title: "Failed late handoff", updatedAt: "2026-12-21T09:00:03.000Z" }];
    const h2 = await setup(server2);
    try {
      const items = await h2.client.rpc<{
        data: Array<{ turnId: string; item: { type: string; clientId?: string | null } }>;
      }>("thread/items/list", { threadId, limit: 20 });
      const users = items.data
        .filter((entry) => entry.item.type === "userMessage")
        .map((entry) => ({ turnId: entry.turnId, clientId: entry.item.clientId }));
      expect(users).toEqual([
        { turnId: `${threadId}:turn:1`, clientId: "u-late-handoff-init" },
        { turnId: `${threadId}:turn:2`, clientId: "u-late-handoff-steer" },
      ]);
    } finally {
      await h2.close();
    }
  });

  test("marks turn failed when ACP transport closes after a timed-out steer hands off late", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
      } else if (server.promptCalls.length === 2) {
        p2Seen.resolve(call);
        setTimeout(() => server.promptCalls[0]!.resolve({ stopReason: "end_turn" }), 90);
      }
    };

    const h = await setup(server, { steerHandoffTimeoutMs: 40 });
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Start before disconnect" }],
        clientUserMessageId: "u-disc-init",
      });
      await p1Seen.promise;

      await expect(
        h.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "Steer before disconnect" }],
          clientUserMessageId: "u-disc-steer",
        }),
      ).rejects.toMatchObject({ code: -32603, data: { reason: "steer_handoff_timeout" } });

      await p2Seen.promise;
      await h.client.waitForNotification(
        (n) =>
          n.method === "item/completed"
          && (n.params.item as { type?: string; clientId?: string | null })?.type === "userMessage"
          && (n.params.item as { clientId?: string | null }).clientId === "u-disc-steer",
      );

      // 迟到交接后 ACP 连接意外断开：不得静默报 completed。
      server.dropTransport();
      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      const finishedTurn = done.params.turn as { status: string; error: { message: string } | null };
      expect(finishedTurn.status).toBe("failed");
      expect(finishedTurn.error?.message).toBeTruthy();
    } finally {
      await h.close();
    }
  });

  test("does not fabricate late steer acceptance when turn is interrupted before handoff", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
      } else if (server.promptCalls.length === 2) {
        p2Seen.resolve(call);
      }
    };
    server.onCancelArrived = () => {
      // 用户中断导致原 prompt 与在途引导先后以 cancelled 结束，并非交接。
      server.promptCalls[0]?.resolve({ stopReason: "cancelled" });
      setTimeout(() => server.promptCalls[1]?.resolve({ stopReason: "cancelled" }), 40);
    };

    const h = await setup(server, { steerHandoffTimeoutMs: 40 });
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Interruptible task" }],
        clientUserMessageId: "u-int-init",
      });
      await p1Seen.promise;

      await expect(
        h.client.rpc("turn/steer", {
          threadId,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: "Cancelled before handoff" }],
          clientUserMessageId: "u-int-steer",
        }),
      ).rejects.toMatchObject({ code: -32603, data: { reason: "steer_handoff_timeout" } });
      await p2Seen.promise;

      await h.client.rpc("turn/interrupt", { threadId, turnId: turn.id });
      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("interrupted");

      const userClientIds = h.client.notifications
        .filter((n) => n.method === "item/completed" && (n.params.item as { type?: string })?.type === "userMessage")
        .map((n) => (n.params.item as { clientId: string | null }).clientId);
      expect(userClientIds).toEqual(["u-int-init"]);

      const overlayData = await waitForOverlayCondition((data) => {
        const sessions = data.sessions as Record<string, { turnAttempts?: Array<{ status?: string }> }> | undefined;
        return sessions?.[threadId]?.turnAttempts?.[0]?.status === "interrupted";
      });
      const sessions = overlayData.sessions as Record<string, { turnAttempts?: Array<{ steerIdentities?: unknown[] }> }>;
      expect(sessions[threadId]?.turnAttempts?.[0]?.steerIdentities).toBeUndefined();
    } finally {
      await h.close();
    }
  });

  test("rejects steer confirmation when turn/interrupt cancels pending prompts before handoff", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();
    let p2ResolvedAt = 0;

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
      } else if (server.promptCalls.length === 2) {
        p2Seen.resolve(call);
      }
    };
    server.onCancelArrived = () => {
      // 模拟中断在引导确认窗口内到达，上游先后以 cancelled 结束两条 pending prompt。
      server.promptCalls[0]?.resolve({ stopReason: "cancelled" });
      setTimeout(() => {
        p2ResolvedAt = Date.now();
        server.promptCalls[1]?.resolve({ stopReason: "cancelled" });
      }, 60);
    };

    const h = await setup(server, { steerHandoffTimeoutMs: 5_000 });
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Original prompt" }],
        clientUserMessageId: "u-cancel-init",
      });
      await p1Seen.promise;

      const steerPromise = h.client.rpc("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: "Cancelled during confirmation" }],
        clientUserMessageId: "u-cancel-steer",
      });
      await p2Seen.promise;

      await h.client.rpc("turn/interrupt", { threadId, turnId: turn.id });
      await expect(steerPromise).rejects.toMatchObject({
        code: -32602,
        data: { accepted: false, reason: "no_active_turn" },
      });

      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("interrupted");
      // runPrompt 必须等待在途已取消引导结算后再结束回合，保护共享 ACP 连接租约。
      expect(p2ResolvedAt).toBeGreaterThan(0);

      const userClientIds = h.client.notifications
        .filter((n) => n.method === "item/completed" && (n.params.item as { type?: string })?.type === "userMessage")
        .map((n) => (n.params.item as { clientId: string | null }).clientId);
      expect(userClientIds).toEqual(["u-cancel-init"]);

      const overlayData = await waitForOverlayCondition((data) => {
        const sessions = data.sessions as Record<string, { preview?: string; turnAttempts?: Array<{ status?: string }> }> | undefined;
        return sessions?.[threadId]?.turnAttempts?.[0]?.status === "interrupted";
      });
      const sessions = overlayData.sessions as Record<string, { preview?: string; turnAttempts?: Array<{ steerIdentities?: unknown[] }> }>;
      expect(sessions[threadId]?.preview).toBe("Original prompt");
      expect(sessions[threadId]?.turnAttempts?.[0]?.steerIdentities).toBeUndefined();
    } finally {
      await h.close();
    }
  });

  test("rejects steer confirmation when external write conflict stops the turn during confirmation", async () => {
    const server = new SteerableFakeAcpServer();
    const p1Seen = deferred<RecordedPromptCall>();
    const p2Seen = deferred<RecordedPromptCall>();

    server.onPromptArrived = (call) => {
      if (server.promptCalls.length === 1) {
        p1Seen.resolve(call);
      } else if (server.promptCalls.length === 2) {
        p2Seen.resolve(call);
      }
    };
    server.onCancelArrived = () => {
      // 外部冲突触发 session/cancel 后，即便原 prompt 返回 end_turn，也不能把引导判为已接受。
      server.promptCalls[0]?.resolve({ stopReason: "end_turn" });
      server.promptCalls[1]?.resolve({ stopReason: "cancelled" });
    };

    const h = await setup(server, { steerHandoffTimeoutMs: 5_000, externalWritePollMs: 30 });
    try {
      const started = await h.client.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      const threadId = started.thread.id;
      const { turn } = await h.client.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Initial turn" }],
        clientUserMessageId: "u-ext-init",
      });
      await p1Seen.promise;

      const steerPromise = h.client.rpc("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: "Steer during conflict" }],
        clientUserMessageId: "u-ext-steer",
      });
      await p2Seen.promise;

      // 写入不匹配的外部用户输入触发 externalWriteConflict。
      await writeTranscriptSteps(threadId, [
        { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>Initial turn</USER_REQUEST>" },
        { step_index: 1, type: "USER_INPUT", content: "<USER_REQUEST>Unexpected desktop prompt</USER_REQUEST>" },
      ]);

      await expect(steerPromise).rejects.toMatchObject({
        code: -32602,
        data: { accepted: false, reason: "no_active_turn" },
      });

      const done = await h.client.waitForNotification((n) => n.method === "turn/completed");
      expect((done.params.turn as { status: string }).status).toBe("failed");

      const overlayData = await waitForOverlayCondition((data) => {
        const sessions = data.sessions as Record<string, { turnAttempts?: Array<{ status?: string }> }> | undefined;
        return sessions?.[threadId]?.turnAttempts?.[0]?.status === "failed";
      });
      const sessions = overlayData.sessions as Record<string, { turnAttempts?: Array<{ steerIdentities?: unknown[] }> }>;
      expect(sessions[threadId]?.turnAttempts?.[0]?.steerIdentities).toBeUndefined();
    } finally {
      await h.close();
    }
  });
});
