import { expect, test } from "bun:test";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { LiveTurn } from "../src/runtime/liveTurn.ts";
import { updatesToTurns } from "../src/agy/history.ts";

// 合成 ACP 序列。只模拟协议形状，未从真实会话、账号或命令环境采集。
const launch = {
  sessionUpdate: "tool_call",
  toolCallId: "add",
  kind: "other",
  title: "Running swarm",
  status: "completed",
  rawInput: { action: "add", name: "checker", task: "Check layout" },
  rawOutput: { conversation_id: "worker" },
} as const;
const tool = {
  sessionUpdate: "tool_call",
  toolCallId: "worker:step-1",
  title: "Check snapshots",
  kind: "execute",
  status: "in_progress",
} as const;
const finish = {
  sessionUpdate: "tool_call_update",
  toolCallId: tool.toolCallId,
  status: "failed",
} as const;

function state(turn: Turn, child = "worker") {
  const item = turn.items.find((item): item is Extract<ThreadItem, { type: "collabAgentToolCall" }> =>
    item.type === "collabAgentToolCall" && item.id.endsWith(":swarm-roster"));
  expect(item).toBeDefined();
  return item!.agentsStates[child] as Record<string, unknown>;
}

test("launch receipt and individual tool outcomes never finish the worker", () => {
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  turn.onUpdate(launch);
  expect(state(turn.snapshot(true))).toMatchObject({
    status: "pendingInit", memberStatus: "dispatched", nickname: "@checker", task: "Check layout",
  });
  turn.onUpdate(tool);
  turn.onUpdate({ ...tool, toolCallId: "worker:step-2", title: "Build" });
  turn.onUpdate(finish);
  expect(state(turn.snapshot(true))).toMatchObject({ memberStatus: "running", activity: "Build" });
  turn.onUpdate({ ...finish, toolCallId: "worker:step-2", status: "completed" });
  expect(state(turn.snapshot(true))).toMatchObject({ memberStatus: "running", activityStatus: "completed" });
  expect(turn.hasBackgroundWork()).toBe(true);
});

test("cold ACP replay does not reintroduce child commands to the parent", () => {
  const [turn] = updatesToTurns("root", "/workspace", [launch, tool, finish]);
  expect(turn!.items.some((item) => item.type === "commandExecution")).toBe(false);
  expect(state(turn!)).toMatchObject({ activity: "Check snapshots", activityStatus: "failed", memberStatus: "unknown" });
});

test("a missing, invalid or self receiver is not a navigable member or an approval owner", () => {
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  turn.onUpdate({
    ...launch,
    rawInput: { action: "add", tasks: [{ conversation_id: "requested", task: "Not confirmed" }] },
    rawOutput: { conversation_ids: ["root", " ", "swarm-pending:false", "../invalid"] },
  });
  turn.onUpdate({ ...tool, toolCallId: "other:call", status: "completed" });
  expect(turn.knownSwarmChildIds().size).toBe(0);
  expect(turn.snapshot(true).items.map((item) => item.type)).toEqual(["dynamicToolCall", "commandExecution"]);
});

test("events preceding the add receipt stay off the parent and bind only on real identity", () => {
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  turn.onUpdate({ ...launch, rawOutput: undefined, status: "in_progress" });
  turn.onUpdate(tool);
  expect(turn.knownSwarmChildIds().size).toBe(0);
  expect(turn.snapshot(true).items.map((item) => item.type)).toEqual(["dynamicToolCall"]);
  turn.onUpdate({ ...launch, sessionUpdate: "tool_call_update" });
  expect(state(turn.snapshot(true))).toMatchObject({ memberStatus: "running", activity: "Check snapshots" });
  expect(turn.snapshot(true).items.some((item) => item.type === "commandExecution")).toBe(false);
});

test("assignments use explicit IDs rather than array order and board claims need a known sender", () => {
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  turn.onUpdate({
    ...launch,
    rawInput: {
      action: "add", name: "any",
      tasks: [
        { conversation_id: "other", name: "review", task: "Inspect code" },
        { conversation_id: "worker", name: "review", task: "Verify snapshots", role: "tester" },
        { name: "nobody", task: "Not assigned" },
      ],
    },
    rawOutput: { conversation_ids: ["worker", "other", "third", "worker"] },
  });
  expect(state(turn.snapshot(true))).toMatchObject({ nickname: "@review", task: "Verify snapshots", role: "tester" });
  expect(state(turn.snapshot(true), "other").task).toBe("Inspect code");
  expect(state(turn.snapshot(true), "third").task).toBeUndefined();
  turn.onUpdate({
    ...launch, toolCallId: "board", title: "Running read_board", kind: "read", rawInput: {},
    rawOutput: {
      selected_message_id: "answer",
      messages: [
        { id: "ignored", sender_conversation_id: "unknown", result: "No identity" },
        { id: "answer", sender_conversation_id: "worker", result: "Layout reviewed" },
        { id: "update", sender_conversation_id: "other", result: "No diff" },
        { id: "note", text: "@review was selected" },
      ],
    },
  });
  expect(state(turn.snapshot(true))).toMatchObject({
    result: "Layout reviewed", selected: true, resultSourceItemId: "root:turn:1:tool:board", memberStatus: "dispatched",
  });
  expect(state(turn.snapshot(true), "other").selected).toBeUndefined();
  expect(turn.knownSwarmChildIds().size).toBe(3);
});

test("1000 repeated rosters do not grow a 100-member snapshot or remove the last member's requests", () => {
  let emitted = 0;
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => { emitted++; });
  const rows = Array.from({ length: 100 }, (_, i) => ({
    conversationId: "worker-" + i, name: "review", memberStatus: "running" as const,
  }));
  turn.registerKnownChildren(rows);
  turn.noteMemberApproval("worker-99", "one", true);
  turn.noteMemberApproval("worker-99", "two", true);
  for (let i = 0; i < 1000; i++) turn.registerKnownChildren(rows);
  expect(emitted).toBe(3);
  turn.noteMemberApproval("worker-99", "one", false);
  turn.noteMemberApproval("worker-99", "one", false);
  const snapshot = turn.snapshot(true);
  expect(emitted).toBe(4);
  expect(snapshot.items).toHaveLength(1);
  expect(state(snapshot, "worker-99").pendingApprovalCount).toBe(1);
});

test("member failure is sticky until a distinct dispatch, partial snapshots and late tools cannot reopen it", () => {
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  turn.onUpdate(launch);
  turn.onUpdate(tool);
  turn.registerKnownChildren([{ conversationId: "worker", name: "checker", role: "tester", memberStatus: "failed" }]);
  turn.registerKnownChildren([{ conversationId: "worker", name: "checker", memberStatus: "running" }]);
  turn.onUpdate(finish);
  turn.onUpdate(launch);
  expect(state(turn.snapshot(true))).toMatchObject({ memberStatus: "failed", role: "tester" });
  expect(turn.hasBackgroundWork()).toBe(false);
  turn.onUpdate({ ...launch, toolCallId: "retry" });
  expect(state(turn.snapshot(true))).toMatchObject({ memberStatus: "dispatched", dispatchItemId: "root:turn:1:tool:retry" });
});

test("the last visible activity survives roster completion without claiming a tool outcome", () => {
  for (const memberStatus of ["completed", "failed", "cancelled", "stopped"] as const) {
    const rows = [{ conversationId: "worker", name: "tester", memberStatus }];
    const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
    const receipt = { ...launch, rawOutput: {} };
    turn.onUpdate(receipt);
    turn.onUpdate(tool);
    turn.registerKnownChildren([{ ...rows[0]!, memberStatus: "running" }]);
    turn.registerKnownChildren(rows);
    const [reopened] = updatesToTurns("root", "/workspace", [receipt, tool], false, rows);
    expect(turn.hasBackgroundWork()).toBe(false);
    for (const snapshot of [turn.snapshot(true), reopened!]) {
      expect(state(snapshot)).toMatchObject({ memberStatus, activity: "Check snapshots" });
      expect(state(snapshot).activityStatus).toBeUndefined();
    }
  }
});

test("a terminal roster preserves a separately confirmed tool failure", () => {
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  turn.onUpdate(launch);
  turn.onUpdate(tool);
  turn.onUpdate(finish);
  turn.registerKnownChildren([{ conversationId: "worker", name: "checker", memberStatus: "completed" }]);
  expect(state(turn.snapshot(true))).toMatchObject({
    memberStatus: "completed", activity: "Check snapshots", activityStatus: "failed",
  });
});

test("a failed add cannot publish a receiver through its synthetic start", () => {
  const items: ThreadItem[] = [];
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", (_, params) => {
    if (params.item) items.push(params.item as ThreadItem);
  });
  turn.onUpdate({ ...launch, status: "failed" });
  expect(items.map(item => item.type)).toEqual(["dynamicToolCall", "dynamicToolCall"]);
  expect(turn.knownSwarmChildIds().size).toBe(0);
  expect(turn.hasBackgroundWork()).toBe(false);
});

test("an add receipt without receiver fields buffers activity until the roster confirms its owner", () => {
  for (const rawOutput of [{}, "ok", { message: "ok" }, { conversation_ids: [] }, { conversation_id: null }]) {
    const items: ThreadItem[] = [];
    const turn = new LiveTurn("root:turn:1", "root", "/workspace", (_, params) => {
      if (params.item) items.push(params.item as ThreadItem);
    });
    turn.onUpdate({ ...launch, rawOutput });
    turn.onUpdate(tool);
    turn.registerKnownChildren([]);
    expect(turn.snapshot(true).items.map(item => item.type)).toEqual(["dynamicToolCall"]);
    expect(turn.hasBackgroundWork()).toBe(true);
    expect(turn.knownSwarmChildIds().size).toBe(0);
    turn.registerKnownChildren([{ conversationId: "worker", name: "tester", memberStatus: "running" }]);
    turn.onUpdate(finish);
    expect(state(turn.snapshot(true))).toMatchObject({
      nickname: "@tester", activity: "Check snapshots", activityStatus: "failed", memberStatus: "running",
    });
    expect(items.some(item => item.type === "commandExecution")).toBe(false);
    expect(turn.snapshot(true).items.some(item => item.type === "commandExecution")).toBe(false);
  }
});

test("an unconfirmed prefix falls back to a normal tool exactly once when the turn ends", () => {
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  turn.onUpdate({ ...launch, rawOutput: {} });
  turn.onUpdate(tool);
  turn.onUpdate(finish);
  turn.endTracking("rosterUnavailable");
  expect(turn.hasBackgroundWork()).toBe(false);
  const { turn: snapshot } = turn.finish({ stopReason: "end_turn" });
  expect(snapshot.items.map(item => item.type)).toEqual(["dynamicToolCall", "commandExecution"]);
  expect(turn.knownSwarmChildIds().size).toBe(0);
});

test("a delayed roster can identify a worker without an ID in the dispatch response", () => {
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  turn.onUpdate({ ...launch, rawOutput: undefined });
  expect(turn.hasBackgroundWork()).toBe(true);
  expect(turn.knownSwarmChildIds().size).toBe(0);
  turn.onUpdate(tool);
  turn.registerKnownChildren([{ conversationId: "worker", name: "from-roster", memberStatus: "running" }]);
  expect(state(turn.snapshot(true))).toMatchObject({ nickname: "@from-roster", activity: "Check snapshots" });
  turn.onUpdate(finish);
  turn.registerKnownChildren([{ conversationId: "worker", name: "from-roster", memberStatus: "stopped" }]);
  expect(turn.hasBackgroundWork()).toBe(false);
  expect(state(turn.snapshot(true)).memberStatus).toBe("stopped");
});

test("a prior roster identifies tools but never joins a plain turn or finishes a fresh dispatch", () => {
  for (const memberStatus of ["completed", "failed", "running", "parked"] as const) {
    const turn = new LiveTurn("root:turn:2", "root", "/workspace", () => {});
    const old = [{ conversationId: "worker", name: "tester", memberStatus, task: "Previous", result: "Old" }];
    turn.seedKnownChildren(old);
    turn.registerKnownChildren(old);
    expect(turn.hasBackgroundWork()).toBe(false);
    expect(turn.snapshot(true).items).toEqual([]);
    expect(turn.memberLabel("worker")).toBe("@tester");
    turn.onUpdate({ ...launch, title: "invoke_subagent", rawInput: { prompt: "New review" } });
    turn.registerKnownChildren(old);
    turn.onUpdate(tool);
    turn.registerKnownChildren(old);
    expect(turn.hasBackgroundWork()).toBe(true);
    const active = state(turn.snapshot(true));
    expect(active).toMatchObject({ task: "New review", memberStatus: "running", activity: "Check snapshots" });
    expect(active.result).toBeUndefined();
    turn.onUpdate(finish);
    expect(turn.hasBackgroundWork()).toBe(false);
    turn.registerKnownChildren([{ ...old[0]!, memberStatus: "completed", task: "New review", result: "New result" }]);
    expect(state(turn.snapshot(true))).toMatchObject({ memberStatus: "completed", result: "New result" });
  }
});

test("a cancelled wait releases its lease and cannot be reopened by a repeated start", () => {
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  const wait = { ...tool, toolCallId: "wait", title: "Running swarm_wait", kind: "think" };
  turn.onUpdate(wait);
  expect(turn.hasBackgroundWork()).toBe(true);
  turn.onUpdate({ ...wait, sessionUpdate: "tool_call_update", status: "cancelled" });
  turn.onUpdate(wait);
  expect(turn.hasBackgroundWork()).toBe(false);
});

test("a late terminal for a prior task cannot settle, overwrite or release a reused worker", () => {
  const turn = new LiveTurn("root:turn:2", "root", "/workspace", () => {});
  const old = { conversationId: "worker", name: "review", memberStatus: "running", task: "Prior" } as const;
  turn.seedKnownChildren([old]);
  turn.onUpdate(launch);
  turn.onUpdate(tool);
  const stale = [{ ...old, memberStatus: "completed", result: "Previous answer" }] as const;
  for (const update of [stale, [{ ...old, task: "Check layout" }], stale]) {
    turn.registerKnownChildren(update);
    expect(turn.hasBackgroundWork()).toBe(true);
    const current = state(turn.snapshot(true));
    expect(current).toMatchObject({ memberStatus: "running", task: "Check layout", activity: "Check snapshots" });
    expect(current.result).toBeUndefined();
  }
  turn.onUpdate(finish);
  expect(turn.needsRosterConfirmation(stale)).toBe(true);
  turn.registerKnownChildren([{ ...old, task: "Check layout", memberStatus: "completed", result: "New" }]);
  expect(turn.hasBackgroundWork()).toBe(false);
  expect(state(turn.snapshot(true))).toMatchObject({ memberStatus: "completed", result: "New" });
});

test("an identical or truncated retry cannot inherit a prior outcome even across intervening dispatches", () => {
  for (const task of ["Check layout", "x".repeat(256) + "…"]) {
    const turn = new LiveTurn("root:turn:2", "root", "/workspace", () => {});
    const old = { conversationId: "worker", name: "review", memberStatus: "running", task } as const;
    turn.seedKnownChildren([old]);
    turn.onUpdate({ ...launch, rawInput: { ...launch.rawInput, task } });
    turn.onUpdate(tool);
    const stale = [{ ...old, memberStatus: "completed", result: "Previous answer" }] as const;
    turn.registerKnownChildren(stale);
    expect(turn.hasBackgroundWork()).toBe(true);
    expect(state(turn.snapshot(true)).result).toBeUndefined();
    turn.onUpdate(finish);
    expect(turn.needsRosterConfirmation(stale)).toBe(true);
    turn.onUpdate({ ...launch, toolCallId: "middle", rawInput: { ...launch.rawInput, task: "Other" } });
    turn.onUpdate({ ...launch, toolCallId: "again", rawInput: { ...launch.rawInput, task } });
    turn.registerKnownChildren(stale);
    expect(state(turn.snapshot(true)).memberStatus).toBe("dispatched");
    turn.endTracking("rosterUnavailable", new Set(["worker"]));
    expect(state(turn.snapshot(true)).memberStatus).toBe("unknown");
    expect(turn.hasBackgroundWork()).toBe(false);
  }
});

test("a roster refresh between add and its receipt cannot replace the pre-launch task", () => {
  const turn = new LiveTurn("root:turn:2", "root", "/workspace", () => {});
  const old = { conversationId: "worker", name: "review", memberStatus: "running", task: "Old" } as const;
  const row = { ...old, task: "Check layout" };
  turn.seedKnownChildren([old]);
  turn.onUpdate({ ...launch, rawOutput: undefined, status: "in_progress" });
  turn.registerKnownChildren([row], "refresh");
  turn.onUpdate({ ...launch, sessionUpdate: "tool_call_update" });
  turn.onUpdate(tool);
  turn.registerKnownChildren([{ ...row, memberStatus: "completed", result: "New" }]);
  expect(turn.hasBackgroundWork()).toBe(false);
  expect(state(turn.snapshot(true))).toMatchObject({ memberStatus: "completed", result: "New" });
});

test("approval discovery during add is not evidence of a prior dispatch", () => {
  for (const early of [true, false]) {
    const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
    const row = { conversationId: "worker", name: "review", memberStatus: "running" } as const;
    const done = [{ ...row, memberStatus: "completed", result: "First" }] as const;
    turn.onUpdate({ ...launch, rawOutput: undefined, status: "in_progress" });
    turn.registerKnownChildren([row], "refresh");
    turn.noteMemberApproval("worker", "request", true);
    turn.noteMemberApproval("worker", "request", false);
    if (early) turn.registerKnownChildren(done, "refresh");
    turn.onUpdate({ ...launch, sessionUpdate: "tool_call_update" });
    turn.onUpdate(tool);
    if (!early) turn.registerKnownChildren(done, "refresh");
    expect(turn.hasBackgroundWork()).toBe(false);
    expect(state(turn.snapshot(true))).toMatchObject({ memberStatus: "completed", result: "First", task: "Check layout" });
  }
});

test("a fast worker can already be complete when the first roster identifies its buffered call", () => {
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  turn.onUpdate({ ...launch, rawOutput: undefined });
  turn.onUpdate(tool);
  turn.registerKnownChildren([{ conversationId: "worker", name: "review", memberStatus: "completed", result: "Done" }]);
  expect(turn.hasBackgroundWork()).toBe(false);
  expect(state(turn.snapshot(true))).toMatchObject({ memberStatus: "completed", result: "Done" });
  expect(turn.snapshot(true).items.some(item => item.type === "commandExecution")).toBe(false);
});

test("a late directory alone does not create work but an outstanding launch accepts a quick result", () => {
  const plain = new LiveTurn("root:turn:2", "root", "/workspace", () => {});
  const member = { conversationId: "worker", name: "review", memberStatus: "running" } as const;
  plain.registerKnownChildren([member], "refresh");
  expect(plain.hasBackgroundWork()).toBe(false);
  expect(plain.snapshot(true).items).toEqual([]);
  const delegated = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  delegated.onUpdate({ ...launch, rawOutput: undefined });
  delegated.registerKnownChildren([{ ...member, memberStatus: "completed", result: "Done" }], "refresh");
  expect(state(delegated.snapshot(true))).toMatchObject({ memberStatus: "completed", result: "Done" });
  expect(delegated.hasBackgroundWork()).toBe(false);
});

test("board selection requires one message owner from the same dispatch", () => {
  const turn = new LiveTurn("root:turn:1", "root", "/workspace", () => {});
  turn.onUpdate({ ...launch, rawOutput: { conversation_ids: ["worker", "second"] } });
  const board = (toolCallId: string, id: string, members: string[]) => ({
    ...launch, toolCallId, title: "Running read_board", kind: "read", rawInput: {},
    rawOutput: { selected_message_id: id, messages: members.map(sender_conversation_id => ({
      id, sender_conversation_id, result: "Result " + id,
    })) },
  });
  turn.onUpdate(board("check", "ambiguous", ["worker", "second"]));
  for (const name of ["worker", "second"]) expect(state(turn.snapshot(true), name).selected).toBeUndefined();
  turn.onUpdate(board("first", "old", ["worker"]));
  expect(state(turn.snapshot(true))).toMatchObject({ result: "Result old", selected: true });
  turn.onUpdate({ ...launch, toolCallId: "retry" });
  turn.onUpdate(board("repeat", "old", ["worker"]));
  expect(state(turn.snapshot(true)).selected).toBeUndefined();
  expect(state(turn.snapshot(true)).result).toBeUndefined();
  turn.onUpdate(board("last", "new", ["worker"]));
  expect(state(turn.snapshot(true))).toMatchObject({ selected: true, result: "Result new" });
});
