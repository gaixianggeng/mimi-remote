import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { mkdtemp, mkdir, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import { serveConnection } from "@mimi/appserver-kit/server/connection.ts";
import { SessionRegistry } from "@mimi/appserver-kit/session/registry.ts";
import type { AcpTransport } from "../src/acp/client.ts";
import type { AcpContentBlock, AcpPermissionOption, AcpPromptResult, AcpSessionUpdate } from "../src/acp/types.ts";
import { detectExternalConcurrentWrite, type ExternalWriteBaseline, type TranscriptTurnSnapshot } from "../src/agy/transcript.ts";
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
  private readonly sessions = new Set<string>();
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

  readonly spawnTransport = (): AcpTransport => {
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    const sendFrame = (frame: Record<string, unknown>) => {
      if (!stdout.destroyed) stdout.write(`${JSON.stringify(frame)}\n`);
    };
    this.sendFrameFn = sendFrame;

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
          sendFrame({ jsonrpc: "2.0", id, result: { sessions: [] } });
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
});
