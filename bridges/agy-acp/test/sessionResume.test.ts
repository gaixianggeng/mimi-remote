import { afterEach, expect, test } from "bun:test";
import { appendFileSync, writeFileSync } from "node:fs";
import { appendFile, mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { Session } from "@mimi/appserver-kit/session/session.ts";
import { createApp, type App } from "../src/app.ts";
import { FakeAgyWorld, type FakeAgyBehavior } from "./support/fake-agy.ts";

const threadId = "resume-fixture";
const cli = "antigravity-cli";
const desktop = "antigravity";
let home: string;
let app: App;
let finishPrompt: () => void;

afterEach(async () => {
  finishPrompt?.();
  await app?.close();
  if (home) await rm(home, { recursive: true, force: true });
});

async function setup(behavior: FakeAgyBehavior = {}, origin = cli, transcript = true) {
  home = await mkdtemp(path.join(os.tmpdir(), "agy-resume-"));
  const cwd = path.join(home, "workspace");
  await mkdir(cwd);
  const root = path.join(home, ".gemini", origin);
  await mkdir(path.join(root, "conversations"), { recursive: true });
  const db = path.join(root, "conversations", `${threadId}.db`);
  await writeFile(db, "fixture");
  const logs = path.join(root, "brain", threadId, ".system_generated", "logs");
  if (transcript) {
    await mkdir(logs, { recursive: true });
    const lines = ["first question", "first answer", "second question", "second answer"].map((content, step_index) =>
      JSON.stringify({ step_index, type: step_index % 2 ? "PLANNER_RESPONSE" : "USER_INPUT", status: "DONE", content }),
    );
    await writeFile(path.join(logs, "transcript_full.jsonl"), lines.join("\n"));
  }
  const pending = new Promise<void>((resolve) => { finishPrompt = resolve; });
  const world = new FakeAgyWorld({
    sessions: [{
      sessionId: threadId, cwd, appDataDirName: origin, title: "Example", updatedAt: "2026-01-01T00:00:00Z",
      modeId: "accept-edits", model: "gemini-4-carbon", thoughtLevel: "medium",
      replayUpdates: [{ sessionUpdate: "user_message_chunk", content: { type: "text", text: "old question" } }],
      postLoadReplayUpdates: [{
        delayMs: 15, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "old tail" } },
      }],
    }],
    sessionCapabilities: (dir) => dir === origin ? { resume: {} } : undefined,
    onPrompt: async ({ emitUpdate }) => {
      emitUpdate({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: "fresh reply" } });
      await pending;
      return { stopReason: "end_turn" };
    },
    ...behavior,
  });
  app = createApp({
    stateDir: path.join(home, "state"), log: () => {}, env: () => ({ HOME: home }),
    agyExecutable: () => "fake-agy", probeAgy: async () => ({ version: "1.5.10" }),
    spawnTransport: world.spawnTransport, fetchRateLimits: async () => null,
  });
  const session = new Session("test");
  const events: unknown[] = [];
  const { generation } = session.attach(undefined, (frame) => events.push(frame), false);
  let id = 0;
  async function rpc<T>(method: string, params = {}) {
    const frame = await app.router.dispatch({ id: ++id, method, params: { threadId, ...params } }, { session, generation });
    if ("error" in frame) throw new Error(JSON.stringify(frame.error));
    return frame.result as T;
  }
  const start = (params = {}) => rpc<{ turn: Turn }>("turn/start", {
    input: [{ type: "text", text: "continue", text_elements: [] }], clientUserMessageId: "new-local", ...params,
  });
  const history = async () => (await rpc<{ data: Turn[] }>("thread/turns/list", { itemsView: "full", sortDirection: "asc" })).data;
  const calls = () => world.calls.filter(({ params }) => params.sessionId === threadId);
  const methods = () => calls().map(({ method }) => method);
  return { cwd, db, logs, rpc, start, history, calls, methods, events, world };
}

test("desktop resume uses its own transcript and mode and sends just one prompt", async () => {
  const h = await setup({}, desktop);
  await h.rpc("thread/resume");
  expect(h.methods()).toEqual([]);
  const { turn } = await h.start();
  expect(h.methods()).toEqual(["session/resume", "session/prompt"]);
  expect(h.calls()[0]).toEqual({
    appDataDirName: desktop, method: "session/resume", params: { sessionId: threadId, cwd: h.cwd, mcpServers: [] },
  });
  expect(h.calls()[1]?.appDataDirName).toBe(desktop);
  expect(app.manager.get(threadId)?.effectiveMode).toBe("accept-edits");
  expect(turn.id).toBe(`${threadId}:turn:3`);
  await expect(h.start()).rejects.toThrow("已有进行中的回合");
  const live = await h.history();
  expect(live.map((t) => t.id)).toEqual([1, 2, 3].map((n) => `${threadId}:turn:${n}`));
  expect(live[0]?.items).toMatchObject([{ content: [{ text: "first question" }] }, { text: "first answer" }]);
  expect(live[1]?.items).toMatchObject([{ content: [{ text: "second question" }] }, { text: "second answer" }]);
  expect(live[2]?.items[0]).toMatchObject({ clientId: "new-local", content: [{ text: "continue" }] });
  expect(JSON.stringify(live[2])).toContain("fresh reply");
  expect(JSON.stringify(h.events)).not.toContain("old tail");
  expect(h.methods()).toEqual(["session/resume", "session/prompt"]);
});

test("a complete turn appended during resume is visible before reserving the next turn", async () => {
  const h = await setup({
    onResume: () => {
      appendFileSync(path.join(h.logs, "transcript_full.jsonl"), [
        "",
        JSON.stringify({ step_index: 4, type: "USER_INPUT", status: "DONE", content: "third question" }),
        JSON.stringify({ step_index: 5, type: "PLANNER_RESPONSE", status: "DONE", content: "third answer" }),
      ].join("\n"));
      return { result: {} };
    },
  }, desktop);
  const before = await h.history();
  expect(before).toHaveLength(2);
  const { turn } = await h.start({ sandbox: "read-only" });
  const live = await h.history();
  expect(h.methods()).toEqual(["session/resume", "session/set_mode", "session/prompt"]);
  expect(live.slice(0, 2)).toEqual(before);
  expect({ newId: turn.id, visible: live.map((t) => t.id) }).toEqual({
    newId: `${threadId}:turn:4`, visible: [1, 2, 3, 4].map((n) => `${threadId}:turn:${n}`),
  });
  expect(live[2]?.items).toMatchObject([{ content: [{ text: "third question" }] }, { text: "third answer" }]);
  expect(live[3]?.items[0]).toMatchObject({ clientId: "new-local", content: [{ text: "continue" }] });
  expect(JSON.stringify(h.events)).not.toContain("third answer");
  const overlay = JSON.parse(await readFile(path.join(home, "state", "overlay.json"), "utf8"));
  expect(overlay.sessions[threadId].turnAttempts).toMatchObject([{ turnId: turn.id, afterPersistedTurnCount: 3 }]);
});

test("a truncated transcript during resume rejects before sending and a retry restores again", async () => {
  let truncate = true;
  const h = await setup({
    onResume: () => {
      if (truncate) {
        truncate = false;
        writeFileSync(path.join(h.logs, "transcript_full.jsonl"), [
          JSON.stringify({ step_index: 0, type: "USER_INPUT", status: "DONE", content: "first question" }),
          JSON.stringify({ step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "first answer" }),
        ].join("\n"));
      }
      return { result: {} };
    },
  });
  const transcript = path.join(h.logs, "transcript_full.jsonl");
  const original = await readFile(transcript);
  await expect(h.start()).rejects.toThrow('"accepted":false');
  expect(h.methods()).toEqual(["session/resume", "session/close"]);
  expect(JSON.stringify(h.events)).not.toContain("turn/started");
  await writeFile(transcript, original);
  const { turn } = await h.start();
  expect(turn.id).toBe(`${threadId}:turn:3`);
  expect((await h.history())[1]?.items.at(-1)).toMatchObject({ text: "second answer" });
  expect(h.methods()).toEqual(["session/resume", "session/close", "session/resume", "session/prompt"]);
});

test("a database-only cache invalidated during resume cannot reserve a stale ordinal", async () => {
  const h = await setup({
    onResume: () => {
      appendFileSync(h.db, "external write");
      return { result: {} };
    },
  }, cli, false);
  await h.history();
  await expect(h.start()).rejects.toThrow('"retryable":true');
  expect(h.methods()).toEqual(["session/load", "session/close", "session/resume", "session/close"]);
  expect(JSON.stringify(h.events)).not.toContain("turn/started");
});

test("a shorter replay during a database-only model change closes before setting or sending", async () => {
  const h = await setup({}, cli, false);
  expect(await h.history()).toHaveLength(1);
  const stored = h.world.sessions.get(threadId)!;
  const original = stored.replayUpdates;
  stored.replayUpdates = [];
  stored.postLoadReplayUpdates = [];
  const request = { model: "gemini-4-hydrogen", effort: "low" };
  await expect(h.start(request)).rejects.toThrow('"accepted":false');
  await expect(h.start(request)).rejects.toThrow('"accepted":false');
  expect(h.methods()).toEqual(["session/load", "session/close", "session/load", "session/close", "session/load", "session/close"]);
  expect(JSON.stringify(h.events)).not.toContain("turn/started");

  stored.replayUpdates = original;
  const { turn } = await h.start(request);
  expect(turn.id).toBe(`${threadId}:turn:2`);
  expect(h.methods().filter((m) => m === "session/prompt")).toHaveLength(1);
});

test("empty resume result still applies explicit restrictions and model controls before prompt", async () => {
  let outcome: unknown;
  const h = await setup({
    onResume: () => ({ result: {} }),
    onPrompt: async ({ requestPermission }) => {
      outcome = await requestPermission({ toolCallId: "edit", kind: "edit" }, [
        { optionId: "yes", name: "Yes", kind: "allow_once" },
        { optionId: "no", name: "No", kind: "reject_once" },
      ]);
      return { stopReason: "end_turn" };
    },
  });
  await h.start({ sandbox: "read-only", model: "gemini-4-hydrogen", effort: "high" });
  for (let i = 0; i < 100 && !outcome; i++) await Bun.sleep(5);
  expect(outcome).toEqual({ outcome: { outcome: "selected", optionId: "no" } });
  expect(h.methods()).toEqual([
    "session/resume", "session/set_mode", "session/set_config_option", "session/set_config_option", "session/prompt",
  ]);
  expect(h.calls().slice(1, 4).map((c) => c.params)).toMatchObject([
    { modeId: "plan" }, { configId: "model", value: "gemini-4-hydrogen" }, { configId: "thought_level", value: "high" },
  ]);
});

test("a history-only load drains and closes, then resume reuses that exact database revision", async () => {
  const h = await setup({}, cli, false);
  const before = await h.history();
  expect(before[0]?.items.at(-1)).toMatchObject({ text: "old tail" });
  expect(h.methods()).toEqual(["session/load", "session/close"]);
  const { turn } = await h.start();
  expect(h.methods()).toEqual(["session/load", "session/close", "session/resume", "session/prompt"]);
  expect(turn.id).toBe(`${threadId}:turn:2`);
  const live = await h.history();
  expect(live[0]).toEqual(before[0]!);
  expect(JSON.stringify(live[1])).not.toContain("old tail");
  expect(JSON.stringify(h.events)).not.toContain("old tail");
});

test("a changed database requires fresh history and one load also opens the session", async () => {
  const h = await setup({}, cli, false);
  await h.history();
  await appendFile(h.db, "updated");
  await h.start();
  expect(h.methods()).toEqual(["session/load", "session/close", "session/load", "session/prompt"]);
  expect((await h.history())[0]?.items.at(-1)).toMatchObject({ text: "old tail" });
});

test("a partial transcript cannot replace the replay of an existing session", async () => {
  const h = await setup();
  await appendFile(path.join(h.logs, "transcript_full.jsonl"), '\n{"step_index":');
  await h.start();
  expect(h.methods()).toEqual(["session/load", "session/prompt"]);
  expect((await h.history())[0]?.items.at(-1)).toMatchObject({ text: "old tail" });
});

test("a dropped resume never dispatches a prompt and a new transport negotiates capabilities again", async () => {
  let connections = 0;
  const h = await setup({
    sessionCapabilities: () => ++connections === 1 ? { resume: {} } : undefined,
    onResume: () => "disconnect",
  });
  await expect(h.start()).rejects.toThrow("closed");
  expect(h.methods()).toEqual(["session/resume"]);
  expect(app.manager.get(threadId)?.isBusy()).toBe(false);
  expect(JSON.stringify(h.events)).not.toContain("turn/started");
  await h.start();
  expect(connections).toBe(2);
  expect(h.methods()).toEqual(["session/resume", "session/load", "session/prompt"]);
  expect(JSON.stringify(h.events)).not.toContain("old tail");
});

test("only method-not-found falls back before sending the first message", async () => {
  const h = await setup({ onResume: () => ({ error: { code: -32601, message: "Unsupported" } }) });
  await h.start();
  expect(h.methods()).toEqual(["session/resume", "session/load", "session/prompt"]);
  expect(JSON.stringify(h.events)).not.toContain("old tail");
});

test("EOF just after resume is not reported as an accepted turn", async () => {
  const h = await setup({ onResume: () => "disconnectAfterReply" });
  await expect(h.start()).rejects.toThrow("closed");
  expect(h.methods()).toEqual(["session/resume"]);
  expect(JSON.stringify(h.events)).not.toContain("turn/started");
});

test("resume denial does not open another session or retry the prompt", async () => {
  const h = await setup({ onResume: () => ({ error: { code: -32000, message: "Authentication required" } }) });
  await expect(h.start()).rejects.toThrow("agy_authentication_required");
  expect(h.methods()).toEqual(["session/resume"]);
});

test("a mismatched session identity cannot receive the new prompt", async () => {
  const h = await setup({ onResume: () => ({ result: { sessionId: "different" } }) });
  await expect(h.start()).rejects.toThrow("Invalid ACP session/resume response");
  expect(h.methods()).toEqual(["session/resume"]);
});
