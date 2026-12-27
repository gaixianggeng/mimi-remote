import { expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { LiveTurn } from "../src/runtime/liveTurn.ts";
import { updatesToTurns } from "../src/agy/history.ts";
import { readTranscriptTurns } from "../src/agy/transcript.ts";

// Synthetic ACP input. Only explicit receiver fields can identify members.
const launch = {
  sessionUpdate: "tool_call", title: "Running start_subagent", toolCallId: "launch", kind: "other",
  status: "in_progress", rawInput: { prompt: "group", tasks: [
    { child_session_id: "bravo", task: "Check" }, { conversation_id: "alpha", task: "Plan" },
  ] }, rawOutput: { conversation_id: "alpha" },
} as const;
const result = {
  sessionUpdate: "tool_call_update", toolCallId: "launch", status: "completed",
  rawOutput: { conversation_ids: ["bravo", "bravo", "root", "../unsafe"] },
} as const;

function live() {
  return new LiveTurn("root:turn:1", "root", "/workspace", () => {});
}

function projection(turn: Turn) {
  return turn.items.filter(item => item.type === "collabAgentToolCall");
}

test("incremental receivers accumulate once, match by exact identity, replay without false completion", () => {
  const turn = live();
  const updates = [launch, launch, result, result, launch];
  for (const event of updates) turn.onUpdate(event);
  expect(turn.hasBackgroundWork()).toBe(false);
  expect(turn.needsRosterConfirmation([])).toBe(false);
  const [call, roster] = projection(turn.snapshot(true));
  expect(call?.receiverThreadIds).toEqual(["alpha", "bravo"]);
  expect(roster?.agentsStates.alpha).toMatchObject({ task: "Plan", memberStatus: "dispatched" });
  expect(roster?.agentsStates.bravo).toMatchObject({ task: "Check", memberStatus: "dispatched" });
  const finished = turn.finish({ stopReason: "end_turn" }).turn;
  const [cold] = updatesToTurns("root", "/workspace", updates);
  expect(projection(finished)).toHaveLength(2);
  expect(projection(cold!)).toEqual(projection(finished));
  expect(projection(finished)[1]?.agentsStates.alpha).toMatchObject({ memberStatus: "unknown" });
});

test("ordinary active tools and approvals hold the parent until resolved, roster evidence wins", () => {
  const turn = live();
  turn.onUpdate({ ...launch, title: "invoke_subagent", status: "completed" });
  turn.noteMemberApproval("alpha", "req", true);
  expect(turn.hasBackgroundWork()).toBe(true);
  turn.onUpdate({ sessionUpdate: "tool_call", toolCallId: "alpha:one", title: "Verify", status: "in_progress" });
  turn.noteMemberApproval("alpha", "req", false);
  expect(turn.hasBackgroundWork()).toBe(true);
  turn.onUpdate({ sessionUpdate: "tool_call_update", toolCallId: "alpha:one", status: "completed" });
  expect(turn.hasBackgroundWork()).toBe(false);
  turn.registerKnownChildren([{ conversationId: "alpha", name: "Tester", memberStatus: "running" }]);
  expect(turn.hasBackgroundWork()).toBe(true);
  turn.registerKnownChildren([{ conversationId: "alpha", name: "Tester", memberStatus: "completed", result: "Verified" }]);
  const finished = turn.finish({ stopReason: "end_turn" }).turn;
  expect(projection(finished)[1]?.agentsStates.alpha).toMatchObject({ memberStatus: "completed", result: "Verified" });
});

test("untrusted calls never create identities, and interrupt does not imply success", () => {
  for (const patch of [
    { title: "MCP start_subagent" }, { rawInput: { _meta: { is_mcp_tool_call: true } } },
    { rawOutput: { result: "alpha" } }, { status: "failed" }, { kind: "execute" },
  ]) {
    const events: unknown[] = [];
    const turn = new LiveTurn("t", "root", "/workspace", (_, params) => events.push(params.item));
    turn.onUpdate({ ...launch, ...patch });
    expect(turn.knownSwarmChildIds().size).toBe(0);
    expect(JSON.stringify(events)).not.toContain("receiverThreadIds");
  }
  const turn = live();
  turn.onUpdate({ ...launch, status: "completed" });
  const finished = turn.finish({ stopReason: "cancelled" }).turn;
  expect(projection(finished)[1]?.agentsStates.alpha).toMatchObject({ memberStatus: "cancelled" });
});

test("an overlapping invoke cannot release live work or be superseded by an older response", () => {
  const turn = live();
  turn.onUpdate(launch);
  turn.onUpdate({ sessionUpdate: "tool_call", toolCallId: "alpha:one", title: "Verify", status: "in_progress" });
  turn.onUpdate({ ...launch, title: "invoke_subagent", toolCallId: "again", rawInput: { task: "Review" }, status: "completed" });
  turn.onUpdate(result);
  expect(turn.hasBackgroundWork()).toBe(true);
  expect(projection(turn.snapshot(true)).at(-1)?.agentsStates.alpha).toMatchObject({ task: "Review", activity: "Verify" });
  turn.onUpdate({ sessionUpdate: "tool_call_update", toolCallId: "alpha:one", status: "completed" });
  expect(turn.hasBackgroundWork()).toBe(false);
});

test("a confirmed timeout or exit survives finalization", () => {
  for (const reason of ["timeout", "processExit"] as const) {
    const turn = live();
    turn.onUpdate({ ...launch, status: "completed" });
    turn.endTracking(reason);
    const failed = turn.finish(undefined, "interrupted").turn;
    expect(projection(failed)[1]?.agentsStates.alpha).toMatchObject({ statusSource: reason });
  }
});

test("partial receivers survive failed and cancelled launches without exposing child commands on reload", () => {
  for (const status of ["failed", "cancelled"]) {
    const turn = live();
    const events = [launch, { sessionUpdate: "tool_call", toolCallId: "alpha:check", kind: "execute",
      status: "completed", title: "Check", rawInput: { CommandLine: "private child command" } },
      { ...result, status, rawOutput: { conversation_id: "not-confirmed" } }] as const;
    for (const event of events) turn.onUpdate(event);
    const done = turn.finish({ stopReason: "end_turn" }).turn;
    const [cold] = updatesToTurns("root", "/workspace", events);
    for (const replay of [done, cold!]) {
      expect(projection(replay)[0]?.receiverThreadIds).toEqual(["alpha"]);
      expect(projection(replay)[1]?.agentsStates.alpha).toMatchObject({ memberStatus: "unknown", activity: "Check" });
      expect(JSON.stringify(replay)).not.toContain("private child command");
      expect(JSON.stringify(replay)).not.toContain("not-confirmed");
    }
  }
});

test("overlapping transcript results with no call ID cannot identify members by FIFO", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "ordinary-"));
  const file = path.join(dir, "example.jsonl");
  try {
    const calls = ["alpha", "bravo"].map(id => ({ name: "invoke_subagent", id, args: { prompt: id } }));
    for (const batch of [[calls], calls.map(call => [call])]) {
      const steps = [
        { type: "USER_INPUT", content: "start" },
        ...batch.map(tool_calls => ({ type: "PLANNER_RESPONSE", tool_calls })),
        ...["bravo", "alpha"].map(conversation_id => ({ type: "GENERIC", content: JSON.stringify({ conversation_id }) })),
      ];
      await writeFile(file, steps.map((step, i) => JSON.stringify({ step_index: i, status: "DONE", ...step })).join("\n"));
      const [cold] = await readTranscriptTurns("root", dir, file);
      expect(projection(cold!)).toHaveLength(0);
      expect(cold!.items.filter(item => item.type === "dynamicToolCall")).toHaveLength(2);
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("a GENERIC with unverified identity, uncertain status or earlier unfinished call grants no receiver", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "ordinary-"));
  const file = path.join(dir, "test.jsonl");
  try {
    const call = (id: string, name = "invoke_subagent") => ({
      type: "PLANNER_RESPONSE", tool_calls: [{ id, name, args: { toolSummary: "invoke_subagent" } }],
    });
    const output = (status: string) => ({
      type: "GENERIC", status, content: JSON.stringify({ conversation_id: "target" }),
    });
    for (const steps of [
      [call("a", "other"), output("DONE")],
      [call("a"), output("RUNNING"), call("b"), output("DONE")],
      ...["CANCELLED", "INTERRUPTED", "FAILED", "ERROR", "UNKNOWN"].map(status => [call("a"), output(status)]),
    ]) {
      const rows = [{ type: "USER_INPUT", content: "start" }, ...steps];
      await writeFile(file, rows.map((step, i) => JSON.stringify({ step_index: i, ...step })).join("\n"));
      const [cold] = await readTranscriptTurns("root", dir, file);
      expect(projection(cold!)).toHaveLength(0);
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
