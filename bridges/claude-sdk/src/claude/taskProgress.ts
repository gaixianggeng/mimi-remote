import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import { ClaudeChecklist, checklistNames, identifier, object, preview, type Plan } from "./checklist.ts";

type Data = Record<string, unknown>;
type Dispatch = { turn: string; name: string; input: Data };
export type Member = {
  id: string;
  nickname?: string;
  role?: string;
  assignment?: string;
  status: "running" | "pendingInit" | "dispatched" | "completed" | "failed" | "stopped" | "paused" | "unknown";
  message?: string;
  background?: boolean;
  taskId?: string;
  runId?: string;
  parentTaskId?: string;
  reason?: "worker_restart";
};
type Execution = { turn: string; member: Member };
export type ClaudeProgressSnapshot = { checklist?: Plan; members?: Member[] };

const terminal = (member: Member) => ["completed", "failed", "stopped"].includes(member.status);
export const agentTools = new Set(["Agent", "Task"]);
const isTracked = (name: string) => agentTools.has(name) || checklistNames.has(name);

function blocks(message: unknown): Data[] {
  const content = object(message)?.content;
  return Array.isArray(content) ? content.filter(item => object(item) !== undefined) : [];
}

// The native task id identifies a worker, not a readable thread. Keep the
// legacy receiver used by the collab item for each invocation. No SDK output
// path, session URL, question body or child transcript belongs in this view.
export class ClaudeTaskProgress {
  private readonly checklist = new ClaudeChecklist();
  private readonly checklistSources = new Map<string, string>();
  private readonly calls = new Map<string, Dispatch>();
  private readonly byTool = new Map<string, Execution>();
  private readonly byTask = new Map<string, Execution>();
  private readonly byAgent = new Map<string, Execution>();
  private readonly byChildTool = new Map<string, Execution>();
  private readonly turns = new Map<string, { checklist?: Plan; members: Map<string, Member> }>();
  private readonly pending = new Map<string, Data[]>();
  revision = 0;

  constructor(private readonly publish?: (turn: string, delta: ClaudeProgressSnapshot) => void) {}

  needsTaskState(message: unknown): boolean {
    return blocks(message).some(block => block.type === "tool_use" && typeof block.name === "string"
      && checklistNames.has(block.name) && block.name !== "TodoWrite");
  }

  restoreTasks(plan?: Plan): void {
    this.checklist.restore(plan);
  }

  private view(turn: string) {
    let view = this.turns.get(turn);
    if (!view) this.turns.set(turn, view = { members: new Map() });
    return view;
  }

  isTaskOnly(member: Member): boolean {
    return !!member.taskId && this.byTask.get(member.taskId)?.member === member
      && !this.byTool.has(member.id.slice("subagent-".length));
  }

  hasVisibleChecklist(turn: string, items: readonly ThreadItem[]): boolean {
    const id = this.checklistSources.get(turn);
    return !!id && items.some(item => item.type === "dynamicToolCall" && item.id === id && item.success === true);
  }

  snapshot(turn: string): ClaudeProgressSnapshot | undefined {
    const view = this.turns.get(turn);
    if (!view) return;
    return { checklist: view.checklist, members: [...view.members.values()] };
  }

  private change(execution: Execution, patch: Partial<Member>): void {
    const next = { ...execution.member, ...patch };
    const view = this.view(execution.turn);
    const prior = view.members.get(next.id);
    if (prior && Object.keys(patch).every(key => prior[key as keyof Member] === next[key as keyof Member])) return;
    execution.member = next;
    view.members.set(next.id, next);
    if (terminal(next)) {
      for (const [id, owner] of this.byChildTool) if (owner === execution) this.byChildTool.delete(id);
    }
    this.revision++;
    this.publish?.(execution.turn, { members: [next] });
  }

  tool(turn: string, block: Data): void {
    const id = identifier(block.id);
    const name = identifier(block.name);
    if (!id || !name || !isTracked(name) || this.calls.has(id) || this.byTool.has(id)) return;
    const input = object(block.input) ?? {};
    this.calls.set(id, { turn, name, input: agentTools.has(name) ? {} : input });
    if (!agentTools.has(name)) return;
    const member: Member = {
      id: "subagent-" + id, status: "pendingInit", nickname: preview(input.name) ?? preview(input.subagent_type),
      role: preview(input.subagent_type), assignment: preview(input.description) ?? preview(input.prompt),
      background: input.run_in_background === true ? true : undefined,
    };
    const execution = { turn, member };
    this.byTool.set(id, execution);
    this.change(execution, member);
    for (const record of this.pending.get(id) ?? []) this.event(record, turn);
    this.pending.delete(id);
  }

  assistant(turn: string, message: unknown): void {
    for (const block of blocks(message)) if (block.type === "tool_use") this.tool(turn, block);
  }

  user(message: unknown, result: unknown): void {
    const replies = blocks(message).filter(block => block.type === "tool_result");
    // The outer result has no tool id. Never share it across sibling replies.
    for (const reply of replies) this.result(reply, replies.length === 1 ? result : undefined);
  }

  result(reply: Data, structured: unknown): void {
    const id = identifier(reply.tool_use_id);
    const call = id && this.calls.get(id);
    if (!id || !call) return;
    this.calls.delete(id);
    const data = object(structured);
    if (checklistNames.has(call.name)) {
      if (!data || reply.is_error === true) return;
      const plan = this.checklist.apply(call.name, call.input, data);
      if (!plan) return;
      const view = this.view(call.turn);
      if (JSON.stringify(view.checklist) === JSON.stringify(plan)) return;
      if (call.name === "TodoWrite" || call.name === "TaskList") this.checklistSources.set(call.turn, id);
      else this.checklistSources.delete(call.turn);
      view.checklist = plan;
      this.revision++;
      this.publish?.(call.turn, { checklist: plan });
      return;
    }
    const execution = this.byTool.get(id);
    if (!execution) return;
    const agent = identifier(data?.agentId);
    if (agent && !this.byAgent.has(agent)) this.byAgent.set(agent, execution);
    const member = execution.member;
    if (terminal(member)) return;
    if (reply.is_error === true) {
      const text = blocks(reply).find(b => b.type === "text")?.text;
      this.change(execution, { status: "failed", message: preview(text ?? reply.content) });
    } else if (data?.status === "completed") {
      const report = blocks(data).find(b => b.type === "text");
      this.change(execution, { status: "completed", message: preview(report?.text) });
    } else if (data?.status === "async_launched" || data?.status === "remote_launched") {
      const task = identifier(data.taskId);
      if (task && !this.byTask.has(task)) this.byTask.set(task, execution);
      this.change(execution, { background: true, status: member.status === "pendingInit" ? "dispatched" : member.status });
    } else if (member.status === "pendingInit") {
      this.change(execution, { status: "unknown" });
    }
  }

  child(record: Data): void {
    const parent = identifier(record.parent_tool_use_id);
    const execution = parent && this.byTool.get(parent);
    if (!execution || terminal(execution.member)) return;
    const agent = identifier(record.agent_id);
    if (agent && this.byTask.has(agent) && this.byTask.get(agent) !== execution) return;
    for (const block of blocks(record.message)) {
      if (record.type === "user" && block.type === "tool_result") {
        const id = identifier(block.tool_use_id);
        if (id && this.byChildTool.get(id) === execution) this.byChildTool.delete(id);
        continue;
      }
      if (record.type !== "assistant") continue;
      const id = identifier(block.id);
      if (block.type !== "tool_use" || !id) continue;
      this.byChildTool.set(id, execution);
      this.change(execution, {
        status: execution.member.status === "paused" ? "paused" : "running", message: preview(block.name),
      });
    }
  }

  approval(agentId: unknown, toolUseId: string): Member | undefined {
    const agent = identifier(agentId);
    const byTask = agent ? this.byTask.get(agent) : undefined;
    const direct = agent ? this.byAgent.get(agent) : undefined;
    if (direct && byTask && direct !== byTask) return;
    const byAgent = direct ?? byTask;
    const byCall = this.byChildTool.get(toolUseId);
    if (byAgent && byCall && byAgent !== byCall) return;
    const execution = byAgent ?? byCall;
    if (!execution || terminal(execution.member) || execution.member.status === "unknown") return;
    const task = execution.member.taskId;
    if (task && this.byTask.get(task) !== execution) return;
    return execution.member;
  }

  savedNotification(origin: unknown, content: unknown): void {
    const source = object(origin);
    const run = identifier(source?.runId);
    if (!run || source?.kind !== "task-notification" || source.subkind !== undefined
        || (source.producer !== undefined && source.producer !== "session-task") || typeof content !== "string") return;
    // Only consider the harness envelope, not markup nested in a model
    // summary. A notification never creates a member on its own.
    const outer = /^<task-notification>\s*([\s\S]*?)\s*<\/task-notification>$/.exec(content.trim())?.[1];
    if (!outer || outer.length > 16384 || outer.includes("<task-notification")) return;
    const fields = new Map<string, string>();
    let rest = outer;
    while (rest) {
      const item = /^<([a-z-]+)>([^<>]*)<\/\1>\s*/.exec(rest);
      if (!item || fields.has(item[1]!)) return;
      fields.set(item[1]!, item[2]!);
      rest = rest.slice(item[0].length);
    }
    const task = identifier(fields.get("task-id"));
    if (!task) return;
    const key = identifier(fields.get("tool-use-id"));
    const fromTool = key ? this.byTool.get(key) : undefined;
    const known = this.byTask.get(task) ?? this.byAgent.get(task);
    if (!known || (key && fromTool !== known) || !known.member.background) return;
    if (known.member.taskId && known.member.taskId !== task) return;
    this.byTask.set(task, known);
    this.event({ subtype: "task_notification", task_id: task, run_id: run, status: fields.get("status"),
      summary: preview(fields.get("summary")) });
  }

  event(record: Data, activeTurn?: string): void {
    const task = identifier(record.task_id);
    const tool = identifier(record.tool_use_id);
    const run = identifier(record.run_id);
    const started = record.subtype === "task_started";
    if (!task || record.ambient || record.skip_transcript || (record.task_type && record.task_type !== "local_agent")) return;
    const known = this.byTask.get(task);
    if (known?.member.runId) {
      if (run && run < known.member.runId) return;
      if (run && run !== known.member.runId && !started) return;
      if (!run) return;
    }
    const fromCall = tool ? this.byTool.get(tool) : undefined;
    if (tool && !fromCall) {
      // task_started may precede the complete assistant block.
      if (this.pending.size < 64 && (started || this.pending.has(tool))) {
        const queue = this.pending.get(tool) ?? [];
        const buffered: Data = {};
        for (const key of ["subtype", "task_type", "task_id", "run_id", "tool_use_id", "subagent_type",
          "is_backgrounded", "parent_task_id", "description", "last_tool_name", "summary", "reason", "status"]) {
          const value = record[key];
          if (typeof value === "boolean" || (typeof value === "string" && value.length <= 512)) buffered[key] = value;
        }
        if (queue.length < 8) queue.push(buffered);
        else queue[7] = buffered;
        this.pending.set(tool, queue);
      }
      return;
    }
    let execution = fromCall ?? known;
    if (!execution && activeTurn && started && record.task_type === "local_agent") {
      execution = { turn: activeTurn, member: { id: "subagent-task:" + task, status: "pendingInit" } };
    }
    if (!execution || (execution.member.taskId && execution.member.taskId !== task)) return;
    if (known && execution !== known && (!started || !run || run === known.member.runId)) return;
    if (known && execution !== known) {
      if (!terminal(known.member)) this.change(known, { status: "unknown" });
      this.byAgent.delete(task);
    }
    const member = execution.member;
    const resumed = Boolean(started && run && member.runId && run > member.runId);
    if (terminal(member) && !resumed && record.subtype !== "task_notification") return;
    const ids = { taskId: task, runId: run ?? member.runId };
    switch (record.subtype) {
      case "task_started":
        if (resumed) {
          for (const [id, owner] of this.byChildTool) if (owner === execution) this.byChildTool.delete(id);
        }
        if (member.runId && !resumed && member.runId === run && member.taskId === task) return;
        this.byTask.set(task, execution);
        this.change(execution, {
          ...ids, status: "running", nickname: member.nickname ?? preview(record.subagent_type),
          role: member.role ?? preview(record.subagent_type), assignment: preview(record.description) ?? member.assignment,
          background: typeof record.is_backgrounded === "boolean" ? record.is_backgrounded : member.background,
          parentTaskId: identifier(record.parent_task_id), message: undefined, reason: undefined,
        });
        break;
      case "task_progress":
        this.byTask.set(task, execution);
        this.change(execution, { ...ids, status: member.status === "paused" ? "paused" : "running",
          message: preview(record.summary) ?? preview(record.last_tool_name) ?? member.message });
        break;
      case "task_updated": {
        const patch = object(record.patch);
        if (!patch) return;
        const status = patch.status;
        const mapped = status === "killed" ? "stopped" : status === "pending" ? "pendingInit"
          : status === "running" || status === "paused" || status === "completed" || status === "failed" ? status : member.status;
        this.change(execution, { ...ids, status: mapped, assignment: preview(patch.description) ?? member.assignment,
          message: preview(patch.error) ?? member.message,
          background: typeof patch.is_backgrounded === "boolean" ? patch.is_backgrounded : member.background });
        break;
      }
      case "task_notification":
        if (record.status !== "completed" && record.status !== "failed" && record.status !== "stopped") return;
        if (terminal(member) && member.status !== record.status) return;
        this.change(execution, { ...ids, status: record.status, message: preview(record.summary) ?? member.message,
          reason: record.reason === "worker_restart" ? "worker_restart" : undefined });
        break;
    }
  }

  // Keep the old tool item for older clients. Do not let the tool's
  // successful launch or the parent turn's completion settle its worker.
  decorate(item: ThreadItem): ThreadItem {
    if (item.type !== "collabAgentToolCall") return item;
    const member = this.byTool.get(item.id)?.member;
    if (!member) return item;
    const status = member.status === "failed" ? "errored" : member.status === "stopped" ? "interrupted"
      : member.status === "completed" || member.status === "running" ? member.status : "pendingInit";
    return { ...item, agentsStates: { [member.id]: {
      status, message: member.message ?? null, ...{ claudeMember: member },
    } } };
  }

  stop(): void {
    for (const execution of new Set([...this.byTask.values(), ...this.byTool.values()])) {
      if (!terminal(execution.member)) this.change(execution, { status: "unknown" });
    }
    this.byTask.clear();
    this.byTool.clear();
    this.pending.clear();
    this.byChildTool.clear();
    this.byAgent.clear();
    this.calls.clear();
  }
}
