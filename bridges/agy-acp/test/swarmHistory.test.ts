import { expect, spyOn, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { AgyCatalog, AgyHistoryStore, type AgySessionBackend } from "../src/agy/catalog.ts";
import { GitRepoIndex } from "../src/agy/git.ts";
import { AgyOverlay } from "../src/agy/overlay.ts";
import { readTranscriptTurns } from "../src/agy/transcript.ts";
import type { AgySwarmMember } from "../src/agy/swarm.ts";
import { updatesToTurns } from "../src/agy/history.ts";
import { LiveTurn } from "../src/runtime/liveTurn.ts";

function worker(turns: Turn[]) {
  const item = turns.at(-1)?.items.find((item) => item.id.endsWith(":swarm-roster"));
  if (item?.type !== "collabAgentToolCall") throw new Error("missing roster");
  return item.agentsStates.worker;
}

test.each([false, true])("cached roster refresh preserves the evidenced turn, trailing plain turn = %p", async (trailing) => {
  const row: AgySwarmMember = { conversationId: "worker", name: "review", memberStatus: "running" };
  let replayCount = 0;
  let readable = true;
  const backend: AgySessionBackend = {
    listSummaries: async () => ({
      summaries: [{ sessionId: "root", cwd: "", title: "Example" }],
      listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] },
    }),
    resolveSessionOrigin: async () => "cli",
    diskRevision: async () => ({ signature: "same", mtimeMs: 1 }),
    conversationFilePath: () => null,
    swarmRoster: async () => readable
      ? { availability: "available", members: [row] }
      : { availability: "unreadable", members: [] },
    loadReplay: async () => {
      replayCount++;
      return [
        { sessionUpdate: "user_message_chunk", content: { type: "text", text: "/swarm" } },
        { sessionUpdate: "tool_call", toolCallId: "worker:test", kind: "execute", title: "Run tests", status: "completed" },
        ...(trailing ? [{ sessionUpdate: "user_message_chunk", content: { type: "text", text: "ordinary" } } as const] : []),
      ];
    },
  };
  const overlay = new AgyOverlay("fixture");
  spyOn(overlay, "load").mockResolvedValue(undefined);
  const catalog = new AgyCatalog({ backend, overlay, git: new GitRepoIndex() });
  const history = new AgyHistoryStore(catalog, backend);
  function original(turns: Turn[]) {
    expect(turns).toHaveLength(trailing ? 2 : 1);
    if (trailing) expect(turns[1]?.items.map(item => item.type)).toEqual(["userMessage"]);
    return worker(turns.slice(0, 1));
  }
  const before = await history.turns("root");
  expect(original(before)).toMatchObject({ memberStatus: "running", activity: "Run tests" });
  expect(await history.turns("root")).toBe(before);
  readable = false;
  const stale = await history.turns("root");
  expect(original(stale)).toMatchObject({ memberStatus: "unknown", statusSource: "rosterUnavailable" });
  expect(stale[0]!.items.some((item) => item.type === "commandExecution")).toBe(false);
  readable = true;
  row.memberStatus = "completed";
  row.result = "Verified";
  const after = await history.turns("root");
  expect(original(after)).toMatchObject({ memberStatus: "completed", result: "Verified", activity: "Run tests" });
  expect(original(before)).toMatchObject({ memberStatus: "running" });
  row.memberStatus = "running";
  expect(original(await history.turns("root"))).toMatchObject({ memberStatus: "completed" });
  expect(replayCount).toBe(1);
});

test("only an interrupted attempt with the same dispatch restores an unconfirmed member's cancellation", () => {
  const parent = "root";
  const launch = { sessionUpdate: "tool_call", toolCallId: "start", title: "invoke_subagent",
    kind: "other", status: "completed", rawOutput: { conversation_id: "worker" } } as const;
  const live = new LiveTurn("root:turn:1", parent, "/workspace", () => {});
  live.onUpdate(launch);
  const syntheticTurn = live.finish({ stopReason: "cancelled" }).turn;
  const backend = {} as AgySessionBackend;
  const overlay = new AgyOverlay("fixture");
  const catalog = new AgyCatalog({ backend, overlay, git: new GitRepoIndex() });
  const history = new AgyHistoryStore(catalog, backend, undefined, undefined, undefined, () => [{
    turnId: syntheticTurn.id, attemptId: "try", promptText: "delegate", afterPersistedTurnCount: 0,
    status: "interrupted", persisted: true, createdAt: 1, syntheticTurn,
  }]);
  for (const toolCallId of ["start", "retry"]) {
    const replay = updatesToTurns(parent, "/workspace", [
      { sessionUpdate: "user_message_chunk", content: { type: "text", text: "delegate" } },
      { ...launch, toolCallId },
    ]);
    const { turns } = history.projectHistory(parent, replay);
    expect(turns).toHaveLength(1);
    expect(worker(turns)).toMatchObject(toolCallId === "start"
      ? { memberStatus: "cancelled", statusSource: "interrupt" }
      : { memberStatus: "unknown", statusSource: "rosterUnavailable" });
  }
});

test("native transcript filters verified child tools while preserving the adjacent parent command and result", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "swarm-transcript-"));
  const file = path.join(dir, "example.jsonl");
  try {
    const steps = [
      { type: "USER_INPUT", content: "start" },
      { type: "PLANNER_RESPONSE", tool_calls: [{ name: "swarm", id: "add", args: { action: "add", name: "review" } }] },
      { type: "GENERIC", content: JSON.stringify({ conversation_id: "worker" }) },
      { type: "PLANNER_RESPONSE", tool_calls: [
        { name: "run_command", id: "worker:check", args: { CommandLine: "child", toolSummary: "Verify docs" } },
      ] },
      { type: "GENERIC", content: "child output" },
      { type: "PLANNER_RESPONSE", tool_calls: [
        { name: "run_command", id: "other:check", args: { CommandLine: "parent" } },
      ] },
      { type: "GENERIC", content: "parent output" },
    ];
    await writeFile(file, steps.map((step, i) => JSON.stringify({ step_index: i, status: "DONE", ...step })).join("\n"));
    const cold = await readTranscriptTurns("root", dir, file);
    const commands = cold[0]!.items.filter((item) => item.type === "commandExecution");
    expect(commands).toHaveLength(1);
    expect(commands[0]).toMatchObject({ command: "parent", aggregatedOutput: "parent output" });
    expect(worker(cold)).toMatchObject({ memberStatus: "unknown", activity: "Verify docs" });
    expect(JSON.stringify(cold)).not.toContain("child output");
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("an unkeyed mixed batch cannot assign either child's result to the parent, even when reversed", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "mixed-output-"));
  const file = path.join(dir, "example.jsonl");
  try {
    for (const outputs of [["child output", "parent output"], ["parent output", "child output"]]) {
      const steps = [
        { type: "USER_INPUT", content: "delegate" },
        { type: "PLANNER_RESPONSE", tool_calls: [{ name: "swarm", id: "add", args: { action: "add" } }] },
        { type: "GENERIC", content: JSON.stringify({ conversation_id: "worker" }) },
        { type: "PLANNER_RESPONSE", tool_calls: [
          { name: "run_command", id: "worker:check", args: { CommandLine: "child" } },
          { name: "run_command", id: "other:check", args: { CommandLine: "parent" } },
        ] },
        ...outputs.map(content => ({ type: "GENERIC", content })),
      ];
      const late = [...steps.slice(0, 1), ...steps.slice(3), ...steps.slice(1, 3)];
      for (const order of [steps, late]) {
        await writeFile(file, order.map((step, i) => JSON.stringify({ step_index: i, status: "DONE", ...step })).join("\n"));
        const turns = await readTranscriptTurns("root", dir, file);
        const commands = turns[0]!.items.filter(item => item.type === "commandExecution");
        expect(commands).toHaveLength(1);
        expect(commands[0]).toMatchObject({ command: "parent", status: "completed", aggregatedOutput: null });
        expect(JSON.stringify(turns)).not.toContain("child output");
        expect(worker(turns)).toMatchObject({ memberStatus: "unknown" });
      }
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("the roster follows its evidenced turn on both history paths, including failed and cancelled tools", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "two-turns-"));
  const file = path.join(dir, "example.jsonl");
  const rows: AgySwarmMember[] = [{ name: "review", conversationId: "worker", memberStatus: "completed" }];
  try {
    for (const status of ["failed", "cancelled"]) {
      const steps = [
        { type: "USER_INPUT", content: "delegate" },
        { type: "PLANNER_RESPONSE", tool_calls: [
          { name: "run_command", id: "worker:check", args: { CommandLine: "child" } },
        ] },
        { type: "GENERIC", status: status.toUpperCase(), content: "child output" },
        { type: "USER_INPUT", content: "ordinary" },
      ];
      await writeFile(file, steps.map((step, i) => JSON.stringify({ step_index: i, status: "DONE", ...step })).join("\n"));
      const turns = await readTranscriptTurns("root", dir, file, false, false, rows);
      const replay = updatesToTurns("root", dir, [
        { sessionUpdate: "user_message_chunk", content: { type: "text", text: "delegate" } },
        { sessionUpdate: "tool_call", toolCallId: "worker:check", kind: "execute", title: "Check", status },
        { sessionUpdate: "user_message_chunk", content: { type: "text", text: "ordinary" } },
      ], false, rows);
      for (const history of [turns, replay]) {
        expect(history).toHaveLength(2);
        expect(worker(history.slice(0, 1))).toMatchObject({ memberStatus: "completed", activityStatus: status });
        expect(history[1]!.items.map(item => item.type)).toEqual(["userMessage"]);
      }
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test.each([
  { first: "Original", second: "Retry", task: undefined },
  { first: "Retry", second: "Retry", task: "Retry" },
  { first: "x".repeat(256) + "A", second: "x".repeat(256) + "B", task: "x".repeat(256) + "…" },
])("a receiver cannot lend an ambiguous result to a new invoke on cold read %p", async ({ first, second, task }) => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "reused-worker-"));
  const file = path.join(dir, "example.jsonl");
  const receiver = { conversation_id: "worker" };
  const rows: AgySwarmMember[] = [{ conversationId: "worker", name: "test", memberStatus: "completed", result: "Old", task }];
  const prompts = [first, second];
  try {
    const steps = prompts.flatMap(prompt => [
      { type: "USER_INPUT", content: prompt },
      { type: "PLANNER_RESPONSE", tool_calls: [{ name: "invoke_subagent", id: "call", args: { prompt } }] },
      { type: "GENERIC", content: JSON.stringify(receiver) },
    ]);
    await writeFile(file, steps.map((step, i) => JSON.stringify({ step_index: i, status: "DONE", ...step })).join("\n"));
    const turns = await readTranscriptTurns("root", dir, file, false, false, rows);
    const replay = updatesToTurns("root", dir, prompts.flatMap(prompt => [
      { sessionUpdate: "user_message_chunk", content: { type: "text", text: prompt } } as const,
      { sessionUpdate: "tool_call", toolCallId: "call", title: "invoke_subagent", status: "completed",
        rawInput: { prompt }, rawOutput: receiver } as const,
    ]), false, rows);
    for (const history of [turns, replay]) {
      expect(worker(history)).toMatchObject({ memberStatus: "unknown", task: task ?? second });
      expect(JSON.stringify(history[1])).not.toContain("Old");
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("a still-running older worker retains the last action without reopening its parent", () => {
  const turns = updatesToTurns("root", "/workspace", [
    { sessionUpdate: "user_message_chunk", content: { type: "text", text: "first" } },
    { sessionUpdate: "tool_call", toolCallId: "worker:check", title: "Verify", kind: "execute", status: "in_progress" },
    { sessionUpdate: "user_message_chunk", content: { type: "text", text: "second" } },
  ], false, [{ name: "A", conversationId: "worker", memberStatus: "running" }]);
  expect(worker(turns.slice(0, 1))).toMatchObject({ memberStatus: "running", activity: "Verify", activityStatus: "in_progress" });
  expect(turns.map(turn => turn.status)).toEqual(["completed", "completed"]);
  expect(turns[1]?.items.map(item => item.type)).toEqual(["userMessage"]);
});
