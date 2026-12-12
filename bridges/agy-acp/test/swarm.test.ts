import { expect, test, afterEach } from "bun:test";
import { mkdir, mkdtemp, writeFile, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import {
  identifyAgySwarmTool,
  isAgySubagentLaunchTool,
  normalizeAgySwarmToolState,
  parseAgyChildToolCallId,
  readAgySwarmRoster,
  withSwarmApprovalAttribution,
} from "../src/agy/swarm.ts";
import { acpToolToThreadItem, type AcpToolState } from "../src/agy/tools.ts";
import { serverApprovalFor } from "../src/runtime/approvals.ts";
import { updatesToTurns } from "../src/agy/history.ts";
import { LiveTurn } from "../src/runtime/liveTurn.ts";

function tool(partial: Partial<AcpToolState> & { toolCallId: string }): AcpToolState {
  return partial;
}

test("identifies legacy swarm tool titles and formats presentation", () => {
  const state = tool({
    toolCallId: "swarm-1",
    title: "Run swarm",
    kind: "other",
    rawInput: { action: "add", name: "explorer", n: 2 },
  });
  expect(identifyAgySwarmTool(state)).toEqual({ tool: "swarm", action: "add", mcp: false });
  expect(isAgySubagentLaunchTool(state)).toBe(true);
  expect(normalizeAgySwarmToolState(state).title).toBe("Add 2 swarm workers (@explorer-1..2)");
});

test("projects swarm add as collabAgentToolCall with receiver ids", () => {
  const state = tool({
    toolCallId: "item-swarm-add",
    title: "Running swarm",
    kind: "other",
    status: "completed",
    rawInput: { action: "add", name: "coder" },
    rawOutput: { conversation_id: "child-abc" },
  });
  const item = acpToolToThreadItem(state, "/workspace", false, "root-session");
  expect(item.type).toBe("collabAgentToolCall");
  if (item.type !== "collabAgentToolCall") return;
  expect(item.receiverThreadIds).toEqual(["child-abc"]);
  expect(item.agentsStates["child-abc"]?.message).toContain("@coder");
  expect(item.status).toBe("completed");
});

test("in-progress swarm add without conversation_id stays dynamicToolCall", () => {
  const state = tool({
    toolCallId: "item-swarm-pending",
    title: "Running swarm",
    kind: "other",
    status: "in_progress",
    rawInput: { action: "add", name: "coder" },
  });
  const item = acpToolToThreadItem(state, "/workspace", true, "root-session");
  expect(item.type).toBe("dynamicToolCall");
  if (item.type === "collabAgentToolCall") {
    expect(item.receiverThreadIds.every((id) => !id.startsWith("swarm-pending:"))).toBe(true);
  }
});

test("child tool states stay out of parent snapshots and roster upserts in place", () => {
  const emitted: Array<{ method: string; params: Record<string, unknown> }> = [];
  const turn = new LiveTurn("root:turn:2", "root-session", "/workspace", (method, params) => {
    emitted.push({ method, params });
  });
  turn.registerKnownChildren([
    {
      conversationId: "worker-1",
      name: "explorer",
      memberStatus: "running",
    },
  ]);

  turn.onUpdate({
    sessionUpdate: "tool_call",
    toolCallId: "worker-1:tc-a",
    title: "List files",
    kind: "execute",
    status: "in_progress",
    rawInput: { CommandLine: "ls" },
  });
  turn.onUpdate({
    sessionUpdate: "tool_call_update",
    toolCallId: "worker-1:tc-a",
    title: "List files",
    kind: "execute",
    status: "in_progress",
    content: [{ type: "content", content: { type: "text", text: "a.txt" } }],
  });

  const snapshot = turn.snapshot(true);
  expect(snapshot.items.some((item) => item.type === "commandExecution")).toBe(false);
  const rosterItems = snapshot.items.filter((item) => item.type === "collabAgentToolCall");
  expect(rosterItems).toHaveLength(1);
  const completedRoster = emitted.filter(
    (entry) =>
      entry.method === "item/completed" &&
      (entry.params.item as { id?: string; type?: string })?.type === "collabAgentToolCall",
  );
  expect(completedRoster.length).toBeLessThanOrEqual(2);
});

test("demuxes child-prefixed tool calls onto swarm roster instead of parent timeline", () => {
  const emitted: Array<{ method: string; params: Record<string, unknown> }> = [];
  const turn = new LiveTurn("root:turn:1", "root-session", "/workspace", (method, params) => {
    emitted.push({ method, params });
  });
  turn.registerKnownChildren([
    {
      conversationId: "worker-1",
      name: "explorer",
      memberStatus: "running",
    },
  ]);

  turn.onUpdate({
    sessionUpdate: "tool_call",
    toolCallId: "worker-1:tc-9",
    title: "Run tests",
    kind: "execute",
    status: "in_progress",
    rawInput: { CommandLine: "bun test" },
  });

  expect(
    emitted.some((entry) => (entry.params.item as { type?: string })?.type === "commandExecution"),
  ).toBe(false);
  const rosterUpdates = emitted
    .map((entry) => entry.params.item as { type?: string; agentsStates?: Record<string, { message?: string | null }> })
    .filter((item) => item?.type === "collabAgentToolCall");
  const latest = rosterUpdates[rosterUpdates.length - 1];
  expect(latest?.agentsStates?.["worker-1"]?.message).toContain("Run tests");
  expect(turn.hasBackgroundWork()).toBe(true);
});

test("a prefix needs confirmed membership and cannot refer to the root", () => {
  const ids = new Set(["root", "worker-1"]);
  expect(parseAgyChildToolCallId("worker-1:call", ids, "root")).toEqual({
    childSessionId: "worker-1",
    bareToolCallId: "call",
  });
  expect(parseAgyChildToolCallId("unknown:call", ids, "root")).toBeUndefined();
  expect(parseAgyChildToolCallId("root:call", ids, "root")).toBeUndefined();
});

test("approval params attribute swarm member and keep command readable", () => {
  const approval = serverApprovalFor(
    {
      sessionId: "root",
      toolCall: {
        toolCallId: "worker-1:cmd",
        kind: "execute",
        title: "Run pwd",
        rawInput: { CommandLine: "pwd" },
      },
      options: [{ optionId: "allow", name: "Allow once", kind: "allow_once" }],
    },
    {
      threadId: "root",
      turnId: "root:turn:1",
      cwd: "/workspace",
      swarmMemberLabel: "@explorer",
      swarmMemberId: "worker-1",
    },
  );
  expect(approval.params.swarmMember).toBe("@explorer");
  expect(approval.params.agentNickname).toBe("@explorer");
  expect(approval.params.sourceKind).toBe("swarm_member");
  expect(approval.params.command).toBe("pwd");
  expect(approval.params.swarmMemberId).toBe("worker-1");
  expect(approval.params.threadId).toBe("root");
  expect(String(approval.params.toolName)).toContain("[Swarm @explorer]");
});

test("withSwarmApprovalAttribution is idempotent", () => {
  expect(withSwarmApprovalAttribution("Run pwd", "@w1")).toBe("[Swarm @w1] Run pwd");
  expect(withSwarmApprovalAttribution("[Swarm @w1] Run pwd", "@w1")).toBe("[Swarm @w1] Run pwd");
});

let temporaryHome: string | undefined;
afterEach(async () => {
  if (temporaryHome) await rm(temporaryHome, { recursive: true, force: true });
  temporaryHome = undefined;
});

test("cold replay restores running and parked members without reopening a finished coordinator", async () => {
  const home = await mkdtemp(path.join(os.tmpdir(), "agy-swarm-"));
  temporaryHome = home;
  const sessionId = "sess-swarm-1";
  const swarmDir = path.join(home, ".gemini", "antigravity-cli", "brain", sessionId, ".system_generated", "swarm");
  await mkdir(swarmDir, { recursive: true });
  await writeFile(
    path.join(swarmDir, "members.json"),
    JSON.stringify({
      members: {
        explorer: {
          conversation_id: "child-1",
          role: "Swarm Worker (explorer)",
          wake_mode: "working",
          desired_state: "RUNNING",
          phase: "RUNNING",
        },
        reviewer: {
          conversation_id: "child-2",
          role: "Swarm Worker (reviewer)",
          wake_mode: "mentions",
          killed: false,
        },
        coordinator: {
          conversation_id: sessionId,
          role: "coordinator",
          wake_mode: "working",
        },
      },
    }),
  );

  const env = { HOME: home };
  const { members } = await readAgySwarmRoster({ rootSessionId: sessionId, origin: "cli", env });
  expect(members.map((member) => member.conversationId).sort()).toEqual(["child-1", "child-2"]);
  expect(members.find((member) => member.conversationId === "child-1")?.memberStatus).toBe("running");
  expect(members.find((member) => member.conversationId === "child-2")?.memberStatus).toBe("parked");
  const turns = updatesToTurns(sessionId, "/workspace", [
    { sessionUpdate: "user_message_chunk", content: { type: "text", text: "/swarm" } },
  ], false, members);
  const roster = turns[0]?.items.find((item) => item.type === "collabAgentToolCall");
  expect(roster?.type).toBe("collabAgentToolCall");
  if (roster?.type !== "collabAgentToolCall") return;
  expect(roster.receiverThreadIds).toEqual(["child-1", "child-2"]);
  expect(roster.status).toBe("inProgress");
  expect(turns[0]?.status).toBe("completed");
});
