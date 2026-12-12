import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { AcpToolState } from "./tools.ts";
import {
  buildSwarmCollabItem,
  dispatchFacts,
  identifyAgySwarmTool,
  isRecord,
  isAgySubagentLaunchTool,
  memberProjection,
  parseAgyChildToolCallId,
  preview,
  swarmAddChildSessionIds,
  type AgySwarmMember,
  type MemberFacts,
  type MemberStatus,
} from "./swarm.ts";

type Activity = { title: string; status: string };
interface Member {
  facts: MemberFacts;
  approvals: Set<string>;
  activeTools: Map<string, Activity>;
  lastTool?: Activity;
  launchOrder?: number;
  ordinary?: boolean;
}

function terminal(status: MemberStatus): boolean {
  return status === "completed" || status === "failed" || status === "cancelled" || status === "stopped";
}

export type TrackingEnd = "interrupt" | "timeout" | "processExit" | "rosterUnavailable" | "failure";

// 每个回合一份。花名册、工具和待批是不同来源，不让一种变化清掉另一种。
// 不缓存工具输出、命令或审批参数，保留上游可见的短摘要。
export class SwarmTracker {
  private readonly members = new Map<string, Member>();
  private readonly endedTools = new Set<string>();
  private readonly launches = new Map<string, number>();
  private readonly rosterIDs = new Set<string>();
  private readonly waits = new Set<string>();
  private dirty = false;

  constructor(private readonly root: string, private readonly turnId: string, private readonly known = new Set<string>()) {}

  get ids(): ReadonlySet<string> {
    return this.known;
  }

  private member(id: string): Member {
    let entry = this.members.get(id);
    if (!entry) {
      entry = {
        facts: { memberStatus: "unknown", statusSource: "roster" },
        approvals: new Set(),
        activeTools: new Map(),
      };
      this.members.set(id, entry);
      this.known.add(id);
      this.dirty = true;
    }
    return entry;
  }

  label(id: string): string | undefined {
    return this.members.get(id)?.facts.nickname;
  }

  restore(item: Extract<ThreadItem, { type: "collabAgentToolCall" }>): void {
    // 仅恢复本实例代码生成的内存投影，不从磁盘或用户消息重建审批。
    for (const id of item.receiverThreadIds) {
      const state = item.agentsStates[id] as ReturnType<typeof memberProjection> | undefined;
      if (!state?.memberStatus) continue;
      const { status, message, pendingApprovalCount, ...facts } = state;
      this.member(id).facts = facts;
    }
  }

  applyRoster(members: readonly AgySwarmMember[]): void {
    for (const row of members) {
      if (row.conversationId === this.root) continue;
      const entry = this.member(row.conversationId);
      this.rosterIDs.add(row.conversationId);
      if (entry.ordinary) {
        entry.ordinary = false;
        this.dirty = true;
      }
      const facts = entry.facts;
      const nickname = row.name.startsWith("@") ? row.name : "@" + row.name;
      const role = row.role ?? facts.role;
      const task = row.task ?? facts.task;
      const result = facts.resultSourceItemId ? facts.result : row.result ?? facts.result;
      if (nickname !== facts.nickname || role !== facts.role || task !== facts.task || result !== facts.result) {
        Object.assign(facts, { nickname, role, task, result });
        this.dirty = true;
      }
      if (terminal(facts.memberStatus) || row.memberStatus === "unknown" || row.memberStatus === facts.memberStatus) continue;
      facts.memberStatus = row.memberStatus;
      facts.statusSource = "roster";
      this.dirty = true;
      if (terminal(row.memberStatus)) entry.activeTools.clear();
    }
  }

  noteApproval(id: string, requestKey: string, pending: boolean): void {
    if (!this.known.has(id)) return;
    const entry = this.member(id);
    if (pending === entry.approvals.has(requestKey)) return;
    this.dirty = true;
    if (pending) entry.approvals.add(requestKey);
    else entry.approvals.delete(requestKey);
  }

  observeParent(state: AcpToolState): void {
    const identity = identifyAgySwarmTool(state);
    if (identity?.mcp) return;
    if (identity?.tool === "swarm_wait") {
      const previous = this.waits.size;
      if (state.status === "completed" || state.status === "failed") this.waits.delete(state.toolCallId);
      else this.waits.add(state.toolCallId);
      this.dirty ||= previous !== this.waits.size;
    }
    if (isAgySubagentLaunchTool(state)) {
      const ids = swarmAddChildSessionIds(state, this.root);
      const order = this.launches.get(state.toolCallId) ?? this.launches.size;
      this.launches.set(state.toolCallId, order);
      for (const id of ids) {
        const entry = this.member(id);
        if (entry.launchOrder !== undefined && entry.launchOrder > order) {
          // A late dispatch receipt must be followed by the authoritative roster.
          this.dirty = true;
          continue;
        }
        entry.launchOrder = order;
        entry.ordinary = !identity && !this.rosterIDs.has(id);
        const dispatch = dispatchFacts(state, id, ids.length === 1);
        if (entry.facts.dispatchItemId && entry.facts.dispatchItemId !== state.toolCallId) {
          // A second invoke can overlap the previous operation. Only its own
          // terminal tool event (or confirmed roster end) releases that work.
          entry.lastTool = undefined;
          entry.facts = dispatch;
          this.dirty = true;
        } else {
          const facts = entry.facts;
          if (facts.dispatchItemId !== state.toolCallId || (!facts.nickname && dispatch.nickname)
            || (!facts.task && dispatch.task) || (!facts.role && dispatch.role)) this.dirty = true;
          facts.dispatchItemId = state.toolCallId;
          facts.nickname ??= dispatch.nickname;
          facts.task ??= dispatch.task;
          facts.role ??= dispatch.role;
          if (facts.memberStatus === "unknown") {
            facts.memberStatus = "dispatched";
            facts.statusSource = "dispatch";
          }
        }
      }
    }
    if (identity?.tool === "read_board" && state.status === "completed") this.observeBoard(state);
  }

  private observeBoard(state: AcpToolState): void {
    // 仅采用结构化结果和精确的发送者 ID。普通文本、@提及、同名成员都不建立关联。
    const output = state.rawOutput;
    if (!isRecord(output) || !Array.isArray(output.messages)) return;
    for (const message of output.messages) {
      if (!isRecord(message) || typeof message.sender_conversation_id !== "string") continue;
      const id = message.sender_conversation_id;
      const result = preview(message.result, 512);
      if (!result || !this.known.has(id)) continue;
      const facts = this.member(id).facts;
      const selected = typeof message.id === "string" && message.id.length > 0 && message.id === output.selected_message_id;
      if (facts.selected && !selected) continue;
      if (facts.result === result && facts.resultSourceItemId === state.toolCallId && !!facts.selected === selected) continue;
      this.dirty = true;
      facts.result = result;
      facts.resultSourceItemId = state.toolCallId;
      if (selected) facts.selected = true;
    }
  }

  observeChild(rawId: string, state: AcpToolState): boolean {
    const child = parseAgyChildToolCallId(rawId, this.known, this.root);
    if (!child) return false;
    const entry = this.member(child.childSessionId);
    if (this.endedTools.has(rawId) || terminal(entry.facts.memberStatus)) return true;
    const existing = entry.activeTools.get(rawId);
    const activity = {
      title: preview(state.title) ?? existing?.title ?? preview(state.kind) ?? "Working",
      status: state.status ?? existing?.status ?? "in_progress",
    };
    if (existing?.title === activity.title && existing.status === activity.status) return true;
    this.dirty = true;
    if (activity.status === "completed" || activity.status === "failed" || activity.status === "cancelled") {
      entry.activeTools.delete(rawId);
      this.endedTools.add(rawId);
      entry.lastTool = activity;
    } else {
      entry.activeTools.set(rawId, activity);
      entry.facts.memberStatus = "running";
      entry.facts.statusSource = "tool";
    }
    return true;
  }

  hasWork(): boolean {
    if (this.waits.size > 0) return true;
    for (const { facts, approvals, activeTools, ordinary } of this.members.values()) {
      if (approvals.size || activeTools.size) return true;
      if (!ordinary && (facts.memberStatus === "running" || facts.memberStatus === "dispatched")) return true;
    }
    return false;
  }

  // A plain start/invoke is not a promise that a swarm roster will appear.
  // Preserve the last action but never infer the member outcome from the parent.
  finishUnconfirmedDelegates(): void {
    for (const entry of this.members.values()) {
      if (!entry.ordinary || entry.approvals.size || entry.activeTools.size) continue;
      if (entry.facts.memberStatus !== "dispatched" && entry.facts.memberStatus !== "running") continue;
      entry.facts.memberStatus = "unknown";
      entry.facts.statusSource = "rosterUnavailable";
      this.dirty = true;
    }
  }

  needsRosterConfirmation(members: readonly AgySwarmMember[]): boolean {
    const confirmed = new Set(members.filter((m) => m.memberStatus !== "unknown").map((m) => m.conversationId));
    for (const [id, entry] of this.members) {
      if (entry.ordinary || entry.approvals.size || entry.activeTools.size || confirmed.has(id)) continue;
      if (entry.facts.memberStatus === "running" || entry.facts.memberStatus === "dispatched") return true;
    }
    return false;
  }

  end(reason: TrackingEnd, confirmedIds?: ReadonlySet<string>, cold = false): void {
    if (!confirmedIds || cold) this.waits.clear();
    for (const [id, entry] of this.members) {
      const facts = entry.facts;
      if (confirmedIds?.has(id)) continue;
      if (!cold && confirmedIds && (entry.approvals.size || entry.activeTools.size)) continue;
      this.dirty ||= entry.approvals.size > 0 || entry.activeTools.size > 0;
      entry.approvals.clear();
      entry.activeTools.clear();
      if (terminal(facts.memberStatus) || facts.memberStatus === "parked") continue;
      this.dirty = true;
      facts.memberStatus = reason === "interrupt" ? "cancelled" : "unknown";
      facts.statusSource = reason;
    }
  }

  snapshot(changesOnly = false): ThreadItem | undefined {
    if (!this.members.size || (changesOnly && !this.dirty)) return undefined;
    this.dirty = false;
    const states = Object.fromEntries(Array.from(this.members, ([id, entry]) => {
      const facts = { ...entry.facts };
      const activity = entry.activeTools.values().next().value ?? entry.lastTool;
      if (activity) {
        facts.activity = activity.title;
        facts.activityStatus = activity.status;
      }
      if (entry.activeTools.size && !terminal(facts.memberStatus)) {
        facts.memberStatus = "running";
        facts.statusSource = "tool";
      }
      return [id, memberProjection(id, facts, entry.approvals.size)];
    }));
    const status = this.hasWork() ? "inProgress" : "completed";
    return buildSwarmCollabItem({
      itemId: this.turnId + ":swarm-roster", senderThreadId: this.root, status, agentsStates: states,
    });
  }
}

// ACP session/load 与 transcript 先确定 receiver，再用原生调用 ID 分流。
// 只有最新回合可以读取当前花名册，不能用它覆盖旧回合的终态。
export function projectSwarmHistory(
  root: string, turnId: string, items: ThreadItem[], tools: ReadonlyMap<string, AcpToolState>,
  known: Set<string>, rows: readonly AgySwarmMember[], active: boolean,
): ThreadItem[] {
  for (const item of items) {
    if (item.type === "collabAgentToolCall") {
      const rawId = tools.get(item.id)?.nativeToolCallId;
      if (rawId && parseAgyChildToolCallId(rawId, known, root)) continue;
      for (const receiver of item.receiverThreadIds) known.add(receiver);
    }
  }
  if (!known.size && !rows.length) return items;
  const tracker = new SwarmTracker(root, turnId, known);
  const result = items.filter((item) => {
    const state = tools.get(item.id);
    if (!state) return true;
    if (state.nativeToolCallId && tracker.observeChild(state.nativeToolCallId, state)) return false;
    tracker.observeParent(state);
    return true;
  });
  tracker.applyRoster(rows);
  if (!active) {
    const confirmed = new Set(rows.filter((row) => row.memberStatus !== "unknown").map((row) => row.conversationId));
    tracker.end("rosterUnavailable", confirmed, true);
  }
  const roster = tracker.snapshot();
  if (roster) result.push(roster);
  return result;
}

// 同一原生历史版本、同一组 receiver，成员状态变化无需重新读取全部 transcript 或发起 ACP session/load。
export function refreshHistoryRoster(
  root: string, turnId: string, items: ThreadItem[], rows: readonly AgySwarmMember[], unavailable: boolean,
): ThreadItem[] {
  const index = items.findIndex((item) => item.type === "collabAgentToolCall" && item.id === turnId + ":swarm-roster");
  const previous = items[index];
  if (previous?.type !== "collabAgentToolCall") return items;
  const tracker = new SwarmTracker(root, turnId);
  tracker.restore(previous);
  if (unavailable) tracker.end("rosterUnavailable");
  else tracker.applyRoster(rows);
  const updated = tracker.snapshot();
  if (!updated) return items;
  const result = items.slice();
  result[index] = updated;
  return result;
}

export function remapSwarmReferences(item: ThreadItem, oldPrefix: string, newPrefix: string): void {
  if (item.type !== "collabAgentToolCall") return;
  item.agentsStates = Object.fromEntries(Object.entries(item.agentsStates).map(([id, state]) => {
    const remapped = { ...state } as ReturnType<typeof memberProjection>;
    for (const key of ["dispatchItemId", "resultSourceItemId"] as const) {
      const ref = remapped[key];
      if (typeof ref === "string" && ref.startsWith(oldPrefix)) remapped[key] = newPrefix + ref.slice(oldPrefix.length);
    }
    return [id, remapped];
  }));
}
