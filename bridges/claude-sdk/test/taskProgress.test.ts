import { describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { HistoryStore } from "../src/claude/catalog.ts";
import { ClaudeTaskProgress } from "../src/claude/taskProgress.ts";
import { ClaudeChecklist } from "../src/claude/checklist.ts";
import { withTaskEvidence } from "../src/claude/taskEvidence.ts";
import { messagesToTurns, summarizeTurn, withRuntimeProgress, type HistoryMessage } from "../src/claude/history.ts";
import { serverRequestFor } from "../src/runtime/approvals.ts";
import { TranscriptBuilder } from "./support/transcripts.ts";

const spawn = (id: string) => ({ type: "tool_use", id, name: "Agent", input: { description: "check", subagent_type: "review" } });
const reply = (id: string) => ({ type: "tool_result", tool_use_id: id, content: "started" });
const start = (call: string, run: string, task = "task") => ({
  subtype: "task_started", task_type: "local_agent", tool_use_id: call, run_id: run, task_id: task,
});
const notice = (run: string, status: string) => ({ subtype: "task_notification", task_id: "task", run_id: run, status });
const messages: HistoryMessage[] = [
  { type: "user", uuid: "turn", message: { content: "hello" } },
  { type: "assistant", uuid: "call", message: { content: [spawn("a")] } },
  { type: "user", uuid: "reply", message: { content: [reply("a")] } },
];
const launch = { status: "async_launched", agentId: "task", outputFile: "hidden" };

describe("Claude progress", () => {
  test("tool success, background launch and actual worker settlement are separate", () => {
    const progress = new ClaudeTaskProgress();
    progress.assistant("turn", { content: [spawn("a"), spawn("b")] });
    progress.user({ content: [reply("a")] }, launch);
    progress.user({ content: [reply("b")] }, { status: "completed", content: [{ type: "text", text: "ok" }] });
    const snapshot = () => progress.snapshot("turn")?.members;
    expect(snapshot()?.map(m => m.status)).toEqual(["dispatched", "completed"]);
    expect(JSON.stringify(snapshot())).not.toContain("hidden");
    progress.event(start("a", "01"));
    progress.child({ type: "assistant", parent_tool_use_id: "a", message: { content: [
      { type: "text", text: "child text" }, { type: "tool_use", name: "Read", id: "nested", input: { path: "hidden" } },
    ] } });
    expect(snapshot()?.[0]).toMatchObject({ status: "running", message: "Read" });
    expect(JSON.stringify(snapshot())).not.toContain("child text");
    progress.event({ subtype: "task_progress", task_id: "task", run_id: "01", summary: "checking" });
    const revision = progress.revision;
    progress.event({ subtype: "task_progress", task_id: "task", run_id: "01", summary: "checking" });
    expect(progress.revision).toBe(revision);
    progress.event({ subtype: "task_updated", task_id: "task", run_id: "01", patch: { status: "paused", is_backgrounded: true } });
    expect(snapshot()?.[0]).toMatchObject({ status: "paused", background: true });
    progress.event({ ...notice("01", "stopped"), reason: "worker_restart" });
    expect(snapshot()?.[0]).toMatchObject({ status: "stopped", reason: "worker_restart" });
    progress.event(start("a", "02"));
    progress.event(notice("01", "completed"));
    expect(snapshot()?.[0]?.status).toBe("running");
    progress.event(notice("02", "failed"));
    expect(snapshot()?.[0]?.status).toBe("failed");
  });

  test("resumed task uses the new call, including out of order start; approvals retain the coordinator", () => {
    const progress = new ClaudeTaskProgress();
    progress.tool("old", spawn("a"));
    progress.event(start("a", "01"));
    progress.result(reply("a"), launch);
    progress.event(start("b", "02"));
    progress.tool("new", spawn("b"));
    progress.event(notice("01", "failed"));
    const member = progress.approval("task", "nested");
    expect(member?.id).toBe("subagent-b");
    const request = serverRequestFor({ toolName: "Bash", input: { command: "pwd" }, toolUseID: "nested", member },
      { threadId: "parent", turnId: "new", cwd: "project" });
    expect(request.params).toMatchObject({ threadId: "parent", itemId: "nested",
      sourceKind: "claude_agent", claudeMemberId: "subagent-b", availableDecisions: ["accept", "decline"] });
    const question = serverRequestFor({ toolName: "AskUserQuestion", input: { questions: [] }, toolUseID: "ask", member },
      { threadId: "parent", turnId: "new", cwd: "project" });
    expect(question.params).toMatchObject({ threadId: "parent", itemId: "ask",
      sourceKind: "claude_agent", claudeMemberId: "subagent-b" });
    const plain = serverRequestFor({ toolName: "AskUserQuestion", input: { questions: [] }, toolUseID: "ask" },
      { threadId: "parent", turnId: "new", cwd: "project" });
    expect(plain.params).not.toHaveProperty("claudeMemberId");
    progress.stop();
    expect(progress.approval("task", "nested")).toBeUndefined();
    expect(progress.snapshot("new")?.members?.[0]?.status).toBe("unknown");
  });

  test("shell, ambient, unrelated task and batched results cannot invent a finished worker", () => {
    const p = new ClaudeTaskProgress();
    for (const fields of [{ task_type: "local_bash" }, { ambient: true }, { skip_transcript: true }, { task_type: "workflow" }]) {
      p.event({ ...start("a", "run"), ...fields }, "t");
    }
    p.event(notice("run", "completed"), "t");
    expect(p.snapshot("t")).toBeUndefined();
    p.assistant("t", { content: [spawn("a"), spawn("b")] });
    p.user({ content: [reply("a"), reply("b")] }, { status: "completed" });
    expect(p.snapshot("t")?.members?.map(m => m.status)).toEqual(["unknown", "unknown"]);
  });

  test("partial task mutations, complete lists, dependencies, failed updates and explicit clearing", () => {
    const list = new ClaudeChecklist();
    const task = { id: "1", subject: "check" };
    expect(list.apply("TaskCreate", {}, { task })?.isCompleteList).toBe(false);
    expect(list.apply("TaskGet", { taskId: "wrong" }, { task })).toBeUndefined();
    const tasks = [{ ...task, status: "in_progress" }, { id: "2", subject: "ship", status: "pending" }];
    expect(list.apply("TaskList", {}, { tasks })?.isCompleteList).toBe(true);
    const input = { taskId: "1", subject: "review", status: "completed", addBlocks: ["2"], owner: "name" };
    const change = { taskId: "1", success: true, updatedFields: ["subject", "status", "blocks", "owner"] };
    expect(list.apply("TaskUpdate", input, { ...change, success: false })).toBeUndefined();
    expect(list.apply("TaskUpdate", input, { ...change, taskId: "2" })).toBeUndefined();
    const plan = list.apply("TaskUpdate", input, change);
    expect(plan?.plan[0]).toMatchObject({ step: "review", status: "completed", owner: "name" });
    expect(plan?.plan[1]?.dependencies).toEqual(["1"]);
    expect(list.apply("TaskUpdate", { taskId: "1", status: "deleted" }, change)?.plan[0]?.dependencies).toEqual([]);
    expect(list.apply("TaskList", {}, { tasks: [] })?.plan).toEqual([]);
    expect(list.apply("TodoWrite", {}, { newTodos: [{ content: "write", status: "in_progress" }] })?.plan[0]?.status).toBe("inProgress");
    expect(list.apply("TodoWrite", {}, { newTodos: [] })?.plan).toEqual([]);
  });

  test("native deletion removes the task and its links before another TaskList, live and on replay", () => {
    const progress = new ClaudeTaskProgress();
    const records: HistoryMessage[] = [messages[0]!];
    function run(id: string, name: string, input: object, result: object) {
      const request = { content: [{ type: "tool_use", name, id, input }] };
      const response = { content: [reply(id)] };
      progress.assistant("turn", request);
      progress.user(response, result);
      records.push({ type: "assistant", uuid: id, message: request },
        { type: "user", uuid: id + "-result", message: response, tool_use_result: result });
    }
    const tasks = [{ id: "1", subject: "review", status: "completed", blockedBy: [] },
      { id: "2", subject: "ship", status: "pending", blockedBy: ["1"] }];
    run("list", "TaskList", {}, { tasks });
    const input = { taskId: "1", status: "deleted" };
    const result = { taskId: "1", success: true, updatedFields: ["deleted"],
      statusChange: { from: "completed", to: "deleted" } };
    run("remove", "TaskUpdate", input, result);
    const expected = { isCompleteList: true, source: "tasks" as const,
      plan: [{ taskId: "2", step: "ship", status: "pending", dependencies: [] }] };
    expect(progress.snapshot("turn")?.checklist).toEqual(expected);
    const replay = () => summarizeTurn(messagesToTurns(records, { sessionId: "s", running: false })[0]!);
    expect(replay()).toMatchObject({ claudeProgress: { checklist: expected } });
    run("last", "TaskUpdate", { ...input, taskId: "2" }, { ...result, taskId: "2",
      statusChange: { from: "pending", to: "deleted" } });
    expect(progress.snapshot("turn")?.checklist?.plan).toEqual([]);
    expect(replay()).toMatchObject({ claudeProgress: { checklist: { plan: [], isCompleteList: true } } });
  });

  test("partial lists drop only confirmed deleted dependencies, even without the removed row", () => {
    const list = new ClaudeChecklist();
    const task = { id: "3", subject: "ship", status: "pending", blockedBy: ["1", "2"] };
    list.apply("TaskGet", { taskId: "3" }, { task });
    const input = { taskId: "1", status: "deleted" };
    const result = { success: true, taskId: "1", updatedFields: ["deleted"] };
    expect(list.apply("TaskUpdate", { taskId: "1", status: "completed" }, result)).toBeUndefined();
    for (const invalid of [{ taskId: "2" }, { success: false }, { statusChange: { to: "completed" } }]) {
      expect(list.apply("TaskUpdate", input, { ...result, ...invalid })).toBeUndefined();
    }
    expect(list.apply("TaskUpdate", input, result)).toMatchObject({
      isCompleteList: false, plan: [{ taskId: "3", dependencies: ["2"] }],
    });
    expect(list.apply("TaskUpdate", input, result)).toBeUndefined();
  });

  test("only identical visible tool results on the selected session are eligible", async () => {
    const row = { type: "user", sessionId: "s", uuid: "reply", message: messages[2]?.message, toolUseResult: launch };
    const key = { sessionId: "s", projectKey: "work" };
    const enhanced = await withTaskEvidence("s", messages, async (_, store, options) => {
      expect(options.includeSubagents).toBe(false);
      await store.append(key, [row]);
    });
    const turns = messagesToTurns(enhanced, { sessionId: "s", running: false });
    expect(summarizeTurn(turns[0]!)).toMatchObject({ claudeProgress: { members: [{ status: "dispatched" }] } });
    const active = new ClaudeTaskProgress();
    active.tool("turn", spawn("a"));
    active.event(start("a", "01"));
    active.event(notice("01", "completed"));
    const visible = withRuntimeProgress(turns, active);
    expect(visible[0]).toMatchObject({ claudeProgress: { members: [{ status: "completed" }] } });
    expect(turns[0]).toMatchObject({ claudeProgress: { members: [{ status: "dispatched" }] } });
    for (const candidate of [{ isSidechain: true }, { sessionId: "other" }, { isMeta: true },
      { uuid: "other" }, { teamName: "team" }, { message: { content: [reply("other")] } }]) {
      expect(await withTaskEvidence("s", messages, async (_, store) => {
        await store.append(key, [{ ...row, ...candidate }]);
        await store.append({ ...key, subpath: "worker" }, [row]);
      })).toEqual(messages);
    }
    expect(await withTaskEvidence("s", messages, async (_, store) => {
      await store.append(key, [row, row]);
    })).toEqual(messages);
    expect(await withTaskEvidence("s", messages, async (_, store) => {
      await store.append(key, [row]);
      throw new Error("incomplete");
    })).toEqual(messages);
    let reads = 0;
    for (const source of [messages.slice(0, 1), [...messages, messages[2]!]]) {
      await withTaskEvidence("s", source, async () => { reads++; });
    }
    expect(reads).toBe(0);
  });

  test("real SDK reads structured results from a synthetic main transcript, with no network or CLI", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "mimi-claude-evidence-"));
    const prior = process.env.CLAUDE_CONFIG_DIR;
    process.env.CLAUDE_CONFIG_DIR = dir;
    try {
      const { sdkSessions } = await import("../src/claude/sdk.ts");
      const sessionId = crypto.randomUUID();
      const builder = new TranscriptBuilder(sessionId, dir);
      builder.user("check");
      builder.assistant([spawn("a")]);
      builder.user([reply("a")], { toolUseResult: launch });
      builder.assistant([{ type: "tool_use", id: "list", name: "TaskList", input: {} }]);
      builder.user([reply("list")], { toolUseResult: { tasks: [{ id: "1", subject: "review", status: "completed" }] } });
      builder.write(dir);
      const turns = messagesToTurns(await sdkSessions.messages(sessionId), { sessionId, running: false });
      expect(turns).toHaveLength(1);
      expect(summarizeTurn(turns[0]!)).toMatchObject({ claudeProgress: { members: [{ status: "dispatched" }],
        checklist: { plan: [{ step: "review", status: "completed" }] } } });
      expect(JSON.stringify(turns)).not.toContain("outputFile");
    } finally {
      if (prior === undefined) delete process.env.CLAUDE_CONFIG_DIR;
      else process.env.CLAUDE_CONFIG_DIR = prior;
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

test("a later TodoWrite cannot bring deleted tasks back on resume", async () => {
  const records: HistoryMessage[] = [messages[0]!];
  const add = (id: string, name: string, input: object, result: object) => {
    records.push({ type: "assistant", uuid: id, message: { content: [{ type: "tool_use", id, name, input }] } },
      { type: "user", uuid: id + "-result", message: { content: [reply(id)] }, tool_use_result: result });
  };
  add("list", "TaskList", {}, { tasks: [{ id: "1", subject: "build", status: "pending", blockedBy: [] }] });
  records.push({ type: "user", uuid: "next", message: { content: "switch lists" } });
  add("remove", "TaskUpdate", { taskId: "1", status: "deleted" },
    { taskId: "1", success: true, updatedFields: ["deleted"], statusChange: { from: "pending", to: "deleted" } });
  add("todo", "TodoWrite", {}, { newTodos: [{ content: "review", status: "pending" }] });
  let reads = 0;
  const store = new HistoryStore({
    sessions: { messages: async () => { reads++; return records; } } as never,
    transcripts: { refresh: async () => {}, get: () => ({ size: 100 }) } as never,
    overlay: { load: async () => {}, isTaskProposal: () => false } as never,
  });
  const [turns, tasks] = await Promise.all([store.turns("s"), store.previousTasks("s")]);
  expect(turns[0]).toMatchObject({ claudeProgress: { checklist: { plan: [{ step: "build" }] } } });
  expect(turns[1]).toMatchObject({ claudeProgress: { checklist: { source: "todos", plan: [{ step: "review" }] } } });
  expect(tasks).toEqual({ source: "tasks", plan: [], isCompleteList: true });
  const next = new ClaudeTaskProgress();
  next.restoreTasks(await store.previousTasks("s"));
  next.tool("resume", { id: "create", name: "TaskCreate" });
  next.result(reply("create"), { task: { id: "2", subject: "ship" } });
  expect(next.snapshot("resume")?.checklist?.plan.map(row => row.taskId)).toEqual(["2"]);
  expect(reads).toBe(1);
});

test("cold task update restores known tasks and handles deletion and tool errors", async () => {
  let reads = 0;
  const resumed = new ClaudeTaskProgress();
  const store = new HistoryStore({
    sessions: { messages: async () => {
      reads++;
      return [
        ...messages,
        { type: "assistant", uuid: "list", message: { content: [{ type: "tool_use", id: "l", name: "TaskList" }] } },
        { type: "user", uuid: "lr", message: { content: [reply("l")] },
          tool_use_result: { tasks: [{ id: "7", subject: "check", status: "in_progress" }] } },
      ];
    } } as never,
    transcripts: { refresh: async () => {}, get: () => ({ size: 100 }) } as never,
    overlay: { load: async () => {}, isTaskProposal: () => false } as never,
    progress: () => resumed,
  });
  const changes = (id: string, status: string) => {
    resumed.tool("next", { id, name: "TaskUpdate", input: { taskId: "7", status } });
    resumed.result(reply(id), { taskId: "7", success: true, updatedFields: ["status"] });
  };
  resumed.restoreTasks(await store.previousTasks("s"));
  changes("change", "completed");
  expect(resumed.snapshot("next")?.checklist?.plan).toMatchObject([{ step: "check", status: "completed" }]);
  changes("delete", "deleted");
  expect(resumed.snapshot("next")?.checklist?.plan).toEqual([]);
  resumed.tool("turn", spawn("a"));
  const initial = await store.turns("s");
  expect(await store.turns("s")).toBe(initial);
  resumed.result({ ...reply("a"), content: [{ type: "text", text: "restricted" }], is_error: true }, {});
  const latest = await store.turns("s");
  expect(latest).not.toBe(initial);
  expect(latest[0]).toMatchObject({ claudeProgress: { members: [{ status: "failed", message: "restricted" }] } });
  expect(reads).toBe(1);
});

test("saved task notices require an explicit SDK origin and known background worker", () => {
  const prefix = [...messages.slice(0, 2), { ...messages[2]!, tool_use_result: launch }];
  const origin = { kind: "task-notification", producer: "session-task", runId: "run" };
  const content = "<task-notification>\n<task-id>task</task-id>\n<status>completed</status>\n<summary>done</summary>\n</task-notification>";
  const replay = (text: string, source?: unknown) => messagesToTurns([
    ...prefix, { type: "user", uuid: "notice", origin: source, isQueuedCommand: true, message: { content: text } },
  ], { sessionId: "s", running: false });
  expect(replay(content, origin)).toHaveLength(1);
  expect(replay(content, origin)[0]).toMatchObject({ claudeProgress: { members: [{ status: "completed", message: "done" }] } });
  for (const turns of [replay(content), replay(content, { ...origin, subkind: "peer-send-message" }),
    replay(content.replace(">task<", ">shell<"), origin), replay(content.replace("done", "<status>failed</status>"), origin)]) {
    expect(turns[0]).toMatchObject({ claudeProgress: { members: [{ status: "dispatched" }] } });
  }
});

test("reopening the visible turn restores a native local agent without exposing detached tool calls", () => {
  const progress = new ClaudeTaskProgress();
  progress.event({ task_id: "worker", task_type: "local_agent", subtype: "task_started" }, "turn");
  progress.tool("turn", spawn("cut"));
  progress.event({ task_id: "hidden", task_type: "local_agent", subtype: "task_started" }, "other");
  const history = messagesToTurns(messages.slice(0, 1), { sessionId: "s", running: false });
  const projected = withRuntimeProgress(history, progress);
  expect(projected[0]).toMatchObject({ claudeProgress: { members: [{ id: "subagent-task:worker", status: "running" }] } });
  expect(JSON.stringify(projected)).not.toContain("subagent-cut");
  expect(JSON.stringify(projected)).not.toContain("subagent-task:hidden");
  expect(JSON.stringify(history)).not.toContain("claudeProgress");
});
