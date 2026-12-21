import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { serveConnection } from "@mimi/appserver-kit/server/connection.ts";
import { SessionRegistry } from "@mimi/appserver-kit/session/registry.ts";
import type { AcpTransport } from "../src/acp/client.ts";
import type { AcpContentBlock, AcpPromptResult, AcpSessionUpdate } from "../src/acp/types.ts";
import { AgyHistoryStore, type AgyCatalog, type AgySessionBackend } from "../src/agy/catalog.ts";
import type { TurnAttemptRecord } from "../src/agy/overlay.ts";
import { readTranscriptTurns } from "../src/agy/transcript.ts";
import { createApp, type App } from "../src/app.ts";
import { hashNormalizedPrompt } from "../src/runtime/userInput.ts";

function formatItem(item: Turn["items"][number]): string {
  if (item.type === "agentMessage") return item.text;
  if (item.type === "userMessage") return `userMessage:${item.clientId}`;
  return item.type;
}

function makeStore(attempts: TurnAttemptRecord[]): AgyHistoryStore {
  return new AgyHistoryStore(
    {} as AgyCatalog,
    {} as AgySessionBackend,
    undefined,
    undefined,
    undefined,
    () => attempts,
  );
}

function userTurn(sessionId: string, ordinal: number, userText: string, agentText?: string): Turn {
  const id = `${sessionId}:turn:${ordinal}`;
  const items: Turn["items"] = [
    {
      type: "userMessage",
      id: `${id}:user`,
      clientId: null,
      content: [{ type: "text", text: userText, text_elements: [] }],
    },
  ];
  if (agentText !== undefined) {
    items.push({
      type: "agentMessage",
      id: `${id}:msg:1`,
      text: agentText,
      phase: null,
      memoryCitation: null,
      delivery: null,
      questions: null,
    });
  }
  return {
    id,
    rootTurnId: null,
    items,
    itemsView: "full",
    status: "completed",
    error: null,
    startedAt: 100 + ordinal,
    completedAt: 101 + ordinal,
    durationMs: 1000,
  };
}

describe("mimi-agy-adapter steer failed/interrupted snapshot projection (#1579)", () => {
  let tempRoot = "";
  let fakeHome = "";
  let workspaceDir = "";
  let stateDir = "";

  beforeEach(async () => {
    tempRoot = await mkdtemp(path.join(os.tmpdir(), "mimi-agy-steer-hist-"));
    fakeHome = path.join(tempRoot, "home");
    workspaceDir = path.join(tempRoot, "workspace");
    stateDir = path.join(tempRoot, "state");
    await mkdir(path.join(fakeHome, ".gemini", "antigravity-cli", "conversations"), { recursive: true });
    await mkdir(workspaceDir, { recursive: true });
  });

  afterEach(async () => {
    if (tempRoot) await rm(tempRoot, { recursive: true, force: true });
  });

  async function writeTranscriptSteps(sessionId: string, steps: Array<Record<string, unknown>>): Promise<string> {
    const logsDir = path.join(fakeHome, ".gemini", "antigravity-cli", "brain", sessionId, ".system_generated", "logs");
    await mkdir(logsDir, { recursive: true });
    const filePath = path.join(logsDir, "transcript.jsonl");
    await writeFile(filePath, steps.map((s) => JSON.stringify(s)).join("\n") + "\n", "utf8");
    return filePath;
  }

  test("splits failed syntheticTurn at steer boundaries without duplicating or reordering post-steer output", async () => {
    const sessionId = "split-failed-basic";
    const transcriptPath = await writeTranscriptSteps(sessionId, [
      { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>Initial prompt</USER_REQUEST>", created_at: "2026-12-21T10:00:00.000Z" },
      { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "Pre-steer reply", created_at: "2026-12-21T10:00:01.000Z" },
      { step_index: 2, type: "USER_INPUT", content: "<USER_REQUEST>Steer prompt</USER_REQUEST>", created_at: "2026-12-21T10:00:02.000Z" },
      { step_index: 3, type: "PLANNER_RESPONSE", status: "DONE", content: "Post-steer reply", created_at: "2026-12-21T10:00:03.000Z" },
    ]);
    const nativeTurns = await readTranscriptTurns(sessionId, workspaceDir, transcriptPath, false, false);

    const turnId = `${sessionId}:turn:1`;
    const syntheticTurn: Turn = {
      id: turnId,
      rootTurnId: null,
      itemsView: "full",
      status: "failed",
      error: { message: "upstream failed after steer", codexErrorInfo: null, additionalDetails: null, misalignment: null },
      startedAt: 1000,
      completedAt: 1003,
      durationMs: 3000,
      items: [
        { type: "userMessage", id: `${turnId}:user`, clientId: "c-init", content: [{ type: "text", text: "Initial prompt", text_elements: [] }] },
        { type: "agentMessage", id: `${turnId}:msg:1`, text: "Pre-steer reply", phase: null, memoryCitation: null, delivery: null, questions: null },
        { type: "userMessage", id: `${turnId}:user:2`, clientId: "c-steer", content: [{ type: "text", text: "Steer prompt", text_elements: [] }] },
        { type: "agentMessage", id: `${turnId}:msg:2`, text: "Post-steer reply", phase: null, memoryCitation: null, delivery: null, questions: null },
      ],
    };

    const store = makeStore([
      {
        attemptId: `${sessionId}:attempt:1`,
        turnId,
        promptText: "Initial prompt",
        promptHash: hashNormalizedPrompt("Initial prompt"),
        promptTruncated: false,
        clientId: "c-init",
        afterPersistedTurnCount: 0,
        status: "failed",
        error: "upstream failed after steer",
        persisted: true,
        nativeUserStepIndex: 0,
        syntheticTurn,
        steerIdentities: [
          {
            steerOrder: 1,
            clientId: "c-steer",
            promptText: "Steer prompt",
            promptHash: hashNormalizedPrompt("Steer prompt"),
            promptTruncated: false,
            afterPersistedTurnCount: 1,
            nativeUserStepIndex: 2,
            persisted: true,
          },
        ],
        createdAt: 1000,
      },
    ]);

    const { turns } = store.projectHistory(sessionId, nativeTurns);
    expect(turns.length).toBe(2);
    expect(turns[0]!.status).toBe("completed");
    expect(turns[0]!.error).toBeNull();
    expect(turns[0]!.items.map(formatItem)).toEqual([
      "userMessage:c-init",
      "Pre-steer reply",
    ]);

    expect(turns[1]!.status).toBe("failed");
    expect(turns[1]!.error?.message).toBe("upstream failed after steer");
    expect(turns[1]!.items.map(formatItem)).toEqual([
      "userMessage:c-steer",
      "Post-steer reply",
    ]);
  });

  test("upgrades truncated native post-steer reply in place without duplicating when interrupted", async () => {
    const sessionId = "split-interrupted-prefix";
    const transcriptPath = await writeTranscriptSteps(sessionId, [
      { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>Initial prompt</USER_REQUEST>", created_at: "2026-12-21T10:01:00.000Z" },
      { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "Pre-steer reply", created_at: "2026-12-21T10:01:01.000Z" },
      { step_index: 2, type: "USER_INPUT", content: "<USER_REQUEST>Steer prompt</USER_REQUEST>", created_at: "2026-12-21T10:01:02.000Z" },
      { step_index: 3, type: "PLANNER_RESPONSE", status: "CANCELLED", content: "Post-steer", created_at: "2026-12-21T10:01:03.000Z" },
    ]);
    const nativeTurns = await readTranscriptTurns(sessionId, workspaceDir, transcriptPath, false, false);

    const turnId = `${sessionId}:turn:1`;
    const syntheticTurn: Turn = {
      id: turnId,
      rootTurnId: null,
      itemsView: "full",
      status: "interrupted",
      error: null,
      startedAt: 2000,
      completedAt: 2003,
      durationMs: 3000,
      items: [
        { type: "userMessage", id: `${turnId}:user`, clientId: "c-init", content: [{ type: "text", text: "Initial prompt", text_elements: [] }] },
        { type: "agentMessage", id: `${turnId}:msg:1`, text: "Pre-steer reply", phase: null, memoryCitation: null, delivery: null, questions: null },
        { type: "userMessage", id: `${turnId}:user:2`, clientId: "c-steer", content: [{ type: "text", text: "Steer prompt", text_elements: [] }] },
        { type: "agentMessage", id: `${turnId}:msg:2`, text: "Post-steer fuller streamed output", phase: null, memoryCitation: null, delivery: null, questions: null },
      ],
    };

    const store = makeStore([
      {
        attemptId: `${sessionId}:attempt:1`,
        turnId,
        promptText: "Initial prompt",
        promptHash: hashNormalizedPrompt("Initial prompt"),
        promptTruncated: false,
        clientId: "c-init",
        afterPersistedTurnCount: 0,
        status: "interrupted",
        error: null,
        persisted: true,
        nativeUserStepIndex: 0,
        syntheticTurn,
        steerIdentities: [
          {
            steerOrder: 1,
            clientId: "c-steer",
            promptText: "Steer prompt",
            promptHash: hashNormalizedPrompt("Steer prompt"),
            promptTruncated: false,
            afterPersistedTurnCount: 1,
            nativeUserStepIndex: 2,
            persisted: true,
          },
        ],
        createdAt: 2000,
      },
    ]);

    const { turns } = store.projectHistory(sessionId, nativeTurns);
    expect(turns.length).toBe(2);
    expect(turns[0]!.items.filter((i) => i.type === "agentMessage").map((i) => i.text)).toEqual(["Pre-steer reply"]);
    expect(turns[1]!.status).toBe("interrupted");
    expect(turns[1]!.items.map(formatItem)).toEqual([
      "userMessage:c-steer",
      "Post-steer fuller streamed output",
    ]);
  });

  test("handles multi-steer without clientId and inserts unpersisted final steer segment before later turns", () => {
    const sessionId = "split-multi-unpersisted";
    // 原生历史落盘了初始回合、无 clientId 的 steer #1 以及后续的新回合，但未落盘中断前的 steer #2。
    const nativeTurns = [
      userTurn(sessionId, 1, "Init", "A0"),
      userTurn(sessionId, 2, "Steer 1 no clientId", "A1"),
      userTurn(sessionId, 3, "Next turn", "A3"),
    ];

    const turn1Id = `${sessionId}:turn:1`;
    const syntheticTurn: Turn = {
      id: turn1Id,
      rootTurnId: null,
      itemsView: "full",
      status: "interrupted",
      error: null,
      startedAt: 3000,
      completedAt: 3005,
      durationMs: 5000,
      items: [
        { type: "userMessage", id: `${turn1Id}:user`, clientId: "c-0", content: [{ type: "text", text: "Init", text_elements: [] }] },
        { type: "agentMessage", id: `${turn1Id}:msg:1`, text: "A0", phase: null, memoryCitation: null, delivery: null, questions: null },
        { type: "userMessage", id: `${turn1Id}:user:2`, clientId: null, content: [{ type: "text", text: "Steer 1 no clientId", text_elements: [] }] },
        { type: "agentMessage", id: `${turn1Id}:msg:2`, text: "A1", phase: null, memoryCitation: null, delivery: null, questions: null },
        { type: "userMessage", id: `${turn1Id}:user:3`, clientId: "c-2", content: [{ type: "text", text: "Steer 2 unpersisted", text_elements: [] }] },
        { type: "agentMessage", id: `${turn1Id}:msg:3`, text: "A2 partial", phase: null, memoryCitation: null, delivery: null, questions: null },
      ],
    };

    const store = makeStore([
      {
        attemptId: `${sessionId}:attempt:1`,
        turnId: turn1Id,
        promptText: "Init",
        promptHash: hashNormalizedPrompt("Init"),
        promptTruncated: false,
        clientId: "c-0",
        afterPersistedTurnCount: 0,
        status: "interrupted",
        error: null,
        persisted: true,
        syntheticTurn,
        steerIdentities: [
          {
            steerOrder: 2,
            clientId: "c-2",
            promptText: "Steer 2 unpersisted",
            promptHash: hashNormalizedPrompt("Steer 2 unpersisted"),
            promptTruncated: false,
            afterPersistedTurnCount: 2,
            persisted: false,
          },
        ],
        createdAt: 3000,
      },
      {
        attemptId: `${sessionId}:attempt:2`,
        turnId: `${sessionId}:turn:3`,
        promptText: "Next turn",
        promptHash: hashNormalizedPrompt("Next turn"),
        promptTruncated: false,
        clientId: "c-3",
        afterPersistedTurnCount: 2,
        status: "completed",
        persisted: true,
        createdAt: 3010,
      },
    ]);

    const { turns } = store.projectHistory(sessionId, nativeTurns);
    expect(
      turns.map((t) => ({
        status: t.status,
        items: t.items.map(formatItem),
      })),
    ).toEqual([
      { status: "completed", items: ["userMessage:c-0", "A0"] },
      { status: "completed", items: ["userMessage:null", "A1"] },
      { status: "interrupted", items: ["userMessage:c-2", "A2 partial"] },
      { status: "completed", items: ["userMessage:c-3", "A3"] },
    ]);
    // 所有回合 ID 唯一，未落盘引导段不与后续回合碰撞。
    expect(new Set(turns.map((t) => t.id)).size).toBe(4);
  });

  test("does not leak steer clientId onto later external turns when parent attempt was emitted as unpersisted syntheticTurn", () => {
    const sessionId = "unpersisted-no-leak";
    const nativeTurns = [userTurn(sessionId, 1, "Steer text", "External reply")];
    const turnId = `${sessionId}:turn:1`;
    const syntheticTurn: Turn = {
      id: turnId,
      rootTurnId: null,
      itemsView: "full",
      status: "failed",
      error: { message: "failed before disk write", codexErrorInfo: null, additionalDetails: null, misalignment: null },
      startedAt: 4000,
      completedAt: 4001,
      durationMs: 1000,
      items: [
        { type: "userMessage", id: `${turnId}:user`, clientId: "c-init", content: [{ type: "text", text: "Unpersisted init", text_elements: [] }] },
        { type: "userMessage", id: `${turnId}:user:2`, clientId: "c-steer", content: [{ type: "text", text: "Steer text", text_elements: [] }] },
        { type: "agentMessage", id: `${turnId}:msg:1`, text: "Partial steer reply", phase: null, memoryCitation: null, delivery: null, questions: null },
      ],
    };

    const store = makeStore([
      {
        attemptId: `${sessionId}:attempt:1`,
        turnId,
        promptText: "Unpersisted init",
        promptHash: hashNormalizedPrompt("Unpersisted init"),
        promptTruncated: false,
        clientId: "c-init",
        afterPersistedTurnCount: 0,
        status: "failed",
        error: "failed before disk write",
        persisted: false,
        syntheticTurn,
        steerIdentities: [
          {
            steerOrder: 1,
            clientId: "c-steer",
            promptText: "Steer text",
            promptHash: hashNormalizedPrompt("Steer text"),
            promptTruncated: false,
            afterPersistedTurnCount: 1,
            persisted: false,
          },
        ],
        createdAt: 4000,
      },
    ]);

    const { turns } = store.projectHistory(sessionId, nativeTurns);
    expect(turns.length).toBe(2);
    expect(turns[0]!.status).toBe("failed");
    expect(turns[0]!.items.filter((i) => i.type === "userMessage").map((i) => i.clientId)).toEqual(["c-init", "c-steer"]);
    expect(turns[1]!.status).toBe("completed");
    expect(turns[1]!.items.filter((i) => i.type === "userMessage").map((i) => i.clientId)).toEqual([null]);
  });

  test("end-to-end: reopening an interrupted steered session after restart keeps post-steer output ordered and deduplicated", async () => {
    interface PromptCall {
      id: string | number;
      sessionId: string;
      resolve: (res: AcpPromptResult) => void;
    }

    const createFakeAcp = (listed: Array<{ sessionId: string; cwd: string; title?: string; updatedAt?: string }> = []) => {
      const promptCalls: PromptCall[] = [];
      let sendFrameFn: ((frame: Record<string, unknown>) => void) | undefined;
      let onPrompt: ((call: PromptCall) => void) | undefined;
      let onCancel: (() => void) | undefined;
      let sessionCounter = 0;

      const emitUpdate = (sessionId: string, update: AcpSessionUpdate) => {
        sendFrameFn?.({ jsonrpc: "2.0", method: "session/update", params: { sessionId, update } });
      };

      const spawnTransport = (): AcpTransport => {
        const stdin = new PassThrough();
        const stdout = new PassThrough();
        const sendFrame = (frame: Record<string, unknown>) => {
          if (!stdout.destroyed) stdout.write(`${JSON.stringify(frame)}\n`);
        };
        sendFrameFn = sendFrame;

        let buf = "";
        stdin.on("data", (chunk: Buffer | string) => {
          buf += typeof chunk === "string" ? chunk : chunk.toString("utf8");
          let idx = buf.indexOf("\n");
          while (idx >= 0) {
            const line = buf.slice(0, idx).trim();
            buf = buf.slice(idx + 1);
            idx = buf.indexOf("\n");
            if (!line) continue;
            const msg = JSON.parse(line) as Record<string, unknown>;
            const method = String(msg.method ?? "");
            const params = (msg.params ?? {}) as Record<string, unknown>;
            const id = msg.id as string | number | undefined;

            if (method === "session/cancel") {
              onCancel?.();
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
                  agentCapabilities: { loadSession: true },
                },
              });
            } else if (method === "session/new") {
              sendFrame({
                jsonrpc: "2.0",
                id,
                result: {
                  sessionId: `e2e-split-session-${++sessionCounter}`,
                  models: { availableModels: [{ modelId: "gemini-4-neon-high", name: "Gemini" }], currentModelId: "gemini-4-neon-high" },
                  modes: { currentModeId: "default", availableModes: [{ id: "default", name: "Default" }] },
                  configOptions: [],
                },
              });
            } else if (method === "session/list") {
              sendFrame({ jsonrpc: "2.0", id, result: { sessions: listed } });
            } else if (method === "session/set_mode" || method === "session/set_config_option" || method === "session/close") {
              sendFrame({ jsonrpc: "2.0", id, result: {} });
            } else if (method === "session/prompt") {
              const call: PromptCall = {
                id,
                sessionId: String(params.sessionId ?? ""),
                resolve: (res) => sendFrame({ jsonrpc: "2.0", id, result: res }),
              };
              promptCalls.push(call);
              onPrompt?.(call);
            }
          }
        });

        return {
          stdin,
          stdout,
          pid: 45_002,
          async close() {
            stdin.end();
            stdout.end();
          },
        };
      };

      return {
        promptCalls,
        emitUpdate,
        spawnTransport,
        setOnPrompt(fn: (call: PromptCall) => void) {
          onPrompt = fn;
        },
        setOnCancel(fn: () => void) {
          onCancel = fn;
        },
      };
    };

    const connect = async (app: App) => {
      const registry = new SessionRegistry({ idleTtlMs: 60_000, onExpire: (s) => app.manager.unsubscribeSession(s) });
      const input = new PassThrough();
      const output = new PassThrough();
      const pending = new Map<number, { resolve: (v: unknown) => void; reject: (e: unknown) => void }>();
      const notifications: Array<{ method: string; params: Record<string, unknown> }> = [];
      let nextId = 1;
      let buf = "";
      output.on("data", (chunk: Buffer | string) => {
        buf += typeof chunk === "string" ? chunk : chunk.toString("utf8");
        let idx = buf.indexOf("\n");
        while (idx >= 0) {
          const line = buf.slice(0, idx).trim();
          buf = buf.slice(idx + 1);
          idx = buf.indexOf("\n");
          if (!line) continue;
          const frame = JSON.parse(line) as Record<string, unknown>;
          if (typeof frame.method === "string") {
            notifications.push({ method: frame.method, params: (frame.params ?? {}) as Record<string, unknown> });
          } else if (typeof frame.id === "number") {
            const entry = pending.get(frame.id);
            if (!entry) continue;
            pending.delete(frame.id);
            if (frame.error) entry.reject(frame.error);
            else entry.resolve(frame.result);
          }
        }
      });
      const conn = serveConnection(input, output, {
        router: app.router,
        registry,
        log: () => {},
        onClientResponse: (s, g, f) => app.manager.handleClientResponse(s, g, f),
        onAnonymousSessionEnd: (s) => app.manager.unsubscribeSession(s),
      });
      input.write(`${JSON.stringify({ jsonrpc: "2.0", method: "_alleycat/attach", params: { sessionKey: "split-e2e" } })}\n`);
      const rpc = <T = Record<string, unknown>>(method: string, params?: Record<string, unknown>) =>
        new Promise<T>((resolve, reject) => {
          const id = nextId++;
          pending.set(id, { resolve: resolve as (v: unknown) => void, reject });
          input.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, ...(params !== undefined ? { params } : {}) })}\n`);
        });
      await rpc("initialize", { clientInfo: { name: "test", version: "1.0.0" } });
      return {
        rpc,
        notifications,
        async waitTurnCompleted() {
          const start = Date.now();
          while (Date.now() - start < 3_000) {
            const hit = notifications.find((n) => n.method === "turn/completed");
            if (hit) return hit;
            await Bun.sleep(10);
          }
          throw new Error("Timed out waiting for turn/completed");
        },
        async disconnect() {
          input.end();
          await conn;
        },
      };
    };

    const acp1 = createFakeAcp();
    let p1Ready!: () => void;
    const p1Promise = new Promise<void>((r) => {
      p1Ready = r;
    });
    let p2Ready!: () => void;
    const p2Promise = new Promise<void>((r) => {
      p2Ready = r;
    });
    acp1.setOnPrompt((call) => {
      if (acp1.promptCalls.length === 1) {
        acp1.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "Before steer answer" },
        });
        p1Ready();
      } else if (acp1.promptCalls.length === 2) {
        acp1.promptCalls[0]!.resolve({ stopReason: "end_turn" });
        acp1.emitUpdate(call.sessionId, {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "After steer partial answer" },
        });
        p2Ready();
      }
    });
    acp1.setOnCancel(() => {
      acp1.promptCalls[1]?.resolve({ stopReason: "cancelled" });
    });

    const app1 = createApp({
      stateDir,
      log: () => {},
      agyExecutable: () => "/usr/local/bin/fake-agy",
      probeAgy: async () => ({ version: "1.6.1" }),
      spawnTransport: acp1.spawnTransport,
      env: () => ({ HOME: fakeHome }),
    });
    const client1 = await connect(app1);
    let threadId = "";
    try {
      const started = await client1.rpc<{ thread: { id: string } }>("thread/start", { cwd: workspaceDir });
      threadId = started.thread.id;
      const { turn } = await client1.rpc<{ turn: { id: string } }>("turn/start", {
        threadId,
        input: [{ type: "text", text: "Start work" }],
        clientUserMessageId: "e2e-c0",
      });
      await p1Promise;

      await client1.rpc("turn/steer", {
        threadId,
        expectedTurnId: turn.id,
        input: [{ type: "text", text: "Change direction" }],
        clientUserMessageId: "e2e-c1",
      });
      await p2Promise;

      await writeFile(path.join(fakeHome, ".gemini", "antigravity-cli", "conversations", `${threadId}.db`), "", "utf8");
      await writeTranscriptSteps(threadId, [
        { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>Start work</USER_REQUEST>", created_at: "2026-12-21T10:10:00.000Z" },
        { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "Before steer answer", created_at: "2026-12-21T10:10:01.000Z" },
        { step_index: 2, type: "USER_INPUT", content: "<USER_REQUEST>Change direction</USER_REQUEST>", created_at: "2026-12-21T10:10:02.000Z" },
        { step_index: 3, type: "PLANNER_RESPONSE", status: "CANCELLED", content: "After steer partial answer", created_at: "2026-12-21T10:10:03.000Z" },
      ]);

      await client1.rpc("turn/interrupt", { threadId, turnId: turn.id });
      await client1.waitTurnCompleted();

      const overlayPath = path.join(stateDir, "overlay.json");
      const start = Date.now();
      while (Date.now() - start < 3_000) {
        try {
          const parsed = JSON.parse(await readFile(overlayPath, "utf8")) as {
            sessions?: Record<string, { turnAttempts?: Array<{ status?: string }> }>;
          };
          if (parsed.sessions?.[threadId]?.turnAttempts?.[0]?.status === "interrupted") break;
        } catch {
          // 等待落盘。
        }
        await Bun.sleep(10);
      }
    } finally {
      await client1.disconnect();
      await app1.close();
    }

    // 适配器重启后重开会话，核对完整项目顺序：无重复、无倒序、双 clientId 与终态准确。
    const acp2 = createFakeAcp([{ sessionId: threadId, cwd: workspaceDir, title: "Split E2E", updatedAt: "2026-12-21T10:10:03.000Z" }]);
    const app2 = createApp({
      stateDir,
      log: () => {},
      agyExecutable: () => "/usr/local/bin/fake-agy",
      probeAgy: async () => ({ version: "1.6.1" }),
      spawnTransport: acp2.spawnTransport,
      env: () => ({ HOME: fakeHome }),
    });
    const client2 = await connect(app2);
    try {
      const turnsRes = await client2.rpc<{ data: Turn[] }>("thread/turns/list", { threadId, limit: 10, sortDirection: "asc" });
      expect(turnsRes.data.map((t) => t.status)).toEqual(["completed", "interrupted"]);
      const itemsRes = await client2.rpc<{
        data: Array<{ turnId: string; item: { type: string; clientId?: string | null; text?: string } }>;
      }>("thread/items/list", { threadId, limit: 20, sortDirection: "asc" });
      expect(
        itemsRes.data.map((entry) =>
          entry.item.type === "agentMessage"
            ? { turnId: entry.turnId, type: entry.item.type, text: entry.item.text }
            : { turnId: entry.turnId, type: entry.item.type, clientId: entry.item.clientId },
        ),
      ).toEqual([
        { turnId: `${threadId}:turn:1`, type: "userMessage", clientId: "e2e-c0" },
        { turnId: `${threadId}:turn:1`, type: "agentMessage", text: "Before steer answer" },
        { turnId: `${threadId}:turn:2`, type: "userMessage", clientId: "e2e-c1" },
        { turnId: `${threadId}:turn:2`, type: "agentMessage", text: "After steer partial answer" },
      ]);
    } finally {
      await client2.disconnect();
      await app2.close();
    }
  });
});
