import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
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
  TASK_PREVIEW_LIMIT,
  type AgySwarmMember,
  type MemberFacts,
  type MemberStatus,
} from "./swarm.ts";

type Activity = { title: string; status: string };
type PriorTasks = Set<string | undefined>;
type Observation = { row: AgySwarmMember; initial: AgySwarmMember; firstSeen: number };
interface Member {
  facts: MemberFacts;
  approvals: Set<string>;
  activeTools: Map<string, Activity>;
  lastTool?: Activity;
  launchOrder?: number;
  ordinary?: boolean;
  baseline?: AgySwarmMember;
  priorTasks?: PriorTasks;
  confirmed?: boolean;
}

function terminal(status: MemberStatus): boolean {
  return status === "completed" || status === "failed" || status === "cancelled" || status === "stopped";
}

function matchesAssignment(facts: MemberFacts, row: AgySwarmMember, prior?: PriorTasks): boolean {
  if (!facts.dispatchItemId) return true;
  // A repeated or truncated preview cannot distinguish two launches. Do not
  // close a current call from a stale members.json result in either replay path.
  if (prior && (!facts.task || !row.task || facts.task.length > TASK_PREVIEW_LIMIT
    || prior.has(undefined) || prior.has(facts.task))) return false;
  if (facts.task && row.task) return facts.task === row.task;
  return true;
}

export type TrackingEnd = "interrupt" | "timeout" | "processExit" | "rosterUnavailable" | "failure";

// 每个回合一份。花名册、工具和待批是不同来源，不让一种变化清掉另一种。
// 不缓存工具输出、命令或审批参数，保留上游可见的短摘要。
export class SwarmTracker {
  private readonly members = new Map<string, Member>();
  private readonly endedTools = new Set<string>();
  private readonly launches = new Map<string, number>();
  private readonly directory = new Map<string, Observation>();
  private readonly boardSources = new Map<string, { sender: string; dispatch?: string }>();
  private readonly waits = new Set<string>();
  private dirty = false;

  constructor(private readonly root: string, private readonly turnId: string, private readonly known = new Set<string>()) {}

  get ids(): ReadonlySet<string> {
    return this.known;
  }

  // A session directory authorizes demultiplexing. Its presence alone does
  // not mean an old worker has joined this turn or is still doing work.
  seedRoster(rows: readonly AgySwarmMember[]): void {
    for (const row of rows) {
      if (row.conversationId === this.root) continue;
      this.known.add(row.conversationId);
      const initial = { ...row };
      this.directory.set(row.conversationId, { row: initial, initial, firstSeen: 0 });
    }
  }

  learnReceivers(rows: readonly AgySwarmMember[]): void {
    for (const row of rows) {
      if (row.conversationId !== this.root) this.known.add(row.conversationId);
    }
  }

  private member(id: string): Member {
    let entry = this.members.get(id);
    if (!entry) {
      const baseline = this.directory.get(id)?.row;
      entry = {
        facts: { memberStatus: "unknown", statusSource: "roster", role: baseline?.role, nickname: this.label(id) },
        baseline,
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
    const name = this.directory.get(id)?.row.name;
    return this.members.get(id)?.facts.nickname ?? (name && !name.startsWith("@") ? "@" + name : name);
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

  applyRoster(members: readonly AgySwarmMember[], discovery: "attach" | "refresh" | "launch" = "attach"): void {
    for (const row of members) {
      if (row.conversationId === this.root) continue;
      const id = row.conversationId;
      const prior = this.directory.get(id);
      const current = { ...row };
      const observation = {
        row: current, initial: prior?.initial ?? current, firstSeen: prior?.firstSeen ?? this.launches.size,
      };
      if (!this.members.has(id) && (prior || discovery === "refresh" || (discovery === "attach" && terminal(row.memberStatus)))) {
        this.known.add(id);
        this.directory.set(id, observation);
        continue;
      }
      const entry = this.member(id);
      this.directory.set(id, observation);
      const baseline = entry.baseline;
      const facts = entry.facts;
      entry.confirmed = false;
      if (!matchesAssignment(facts, row, entry.priorTasks)) continue;
      if (baseline) {
        if (baseline.memberStatus === row.memberStatus && (!row.task || row.task === baseline.task)
          && (!row.result || row.result === baseline.result)) continue;
        if (row.memberStatus === "unknown") continue;
      }
      entry.confirmed = row.memberStatus !== "unknown";
      if (entry.ordinary) {
        entry.ordinary = false;
        this.dirty = true;
      }
      const nickname = row.name.startsWith("@") ? row.name : "@" + row.name;
      const role = row.role ?? facts.role;
      const task = row.task && row.task !== baseline?.task ? row.task : facts.task;
      const result = !facts.resultSourceItemId && row.result && row.result !== baseline?.result ? row.result : facts.result;
      if (nickname !== facts.nickname || role !== facts.role || task !== facts.task || result !== facts.result) {
        Object.assign(facts, { nickname, role, task, result });
        this.dirty = true;
      }
      if (terminal(facts.memberStatus) || row.memberStatus === "unknown" || row.memberStatus === facts.memberStatus) continue;
      facts.memberStatus = row.memberStatus;
      facts.statusSource = "roster";
      this.dirty = true;
      if (terminal(row.memberStatus) && entry.activeTools.size) {
        // Preserve the action shown just before the roster closed the member.
        entry.lastTool = entry.activeTools.values().next().value;
        entry.activeTools.clear();
      }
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
      if (state.status === "completed" || state.status === "failed" || state.status === "cancelled") this.waits.delete(state.toolCallId);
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
        const dispatch = dispatchFacts(state, id, ids.length === 1);
        const fresh = entry.facts.dispatchItemId !== state.toolCallId;
        if (fresh) {
          entry.ordinary = !identity;
          // An approval can reveal this very worker between add and its
          // receipt. Only an observation preceding the launch is a baseline.
          const row = this.directory.get(id);
          entry.baseline = row && row.firstSeen <= order ? row.initial : undefined;
          if (entry.facts.dispatchItemId || entry.baseline) {
            entry.priorTasks ??= new Set();
            entry.priorTasks.add(entry.facts.dispatchItemId ? entry.facts.task : entry.baseline?.task);
          }
          entry.confirmed = false;
        }
        const taskChanged = dispatch.task && entry.facts.task && dispatch.task !== entry.facts.task;
        const resetRoster = entry.facts.statusSource === "roster"
          && (entry.baseline || entry.facts.memberStatus === "unknown" || taskChanged);
        if (fresh && (entry.facts.dispatchItemId || resetRoster)) {
          // A second invoke can overlap the previous operation. Only its own
          // terminal tool event (or confirmed roster end) releases that work.
          entry.lastTool = undefined;
          dispatch.nickname ??= entry.facts.nickname;
          dispatch.role ??= entry.facts.role;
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
    const seen = new Set<string>();
    const ambiguous = new Set<string>();
    for (const message of output.messages) {
      if (!isRecord(message) || typeof message.id !== "string" || !message.id) continue;
      if (seen.has(message.id)) ambiguous.add(message.id);
      seen.add(message.id);
    }
    for (const message of output.messages) {
      if (!isRecord(message) || typeof message.sender_conversation_id !== "string") continue;
      const id = message.sender_conversation_id;
      const result = preview(message.result, 512);
      if (!result || !this.known.has(id)) continue;
      const messageID = typeof message.id === "string" ? message.id : "";
      if (!messageID || ambiguous.has(messageID)) continue;
      const dispatch = this.members.get(id)?.facts.dispatchItemId;
      const source = this.boardSources.get(messageID);
      if (source && (source.sender !== id || source.dispatch !== dispatch)) continue;
      if (!source) this.boardSources.set(messageID, { sender: id, dispatch });
      const facts = this.member(id).facts;
      const selected = messageID === output.selected_message_id;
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
    if (activity.status === "completed" || activity.status === "failed" || activity.status === "cancelled"
        || activity.status === "unknown") {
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
      if (entry.ordinary || entry.approvals.size || entry.activeTools.size) continue;
      if (confirmed.has(id) && entry.confirmed) continue;
      if (entry.facts.memberStatus === "running" || entry.facts.memberStatus === "dispatched") return true;
    }
    return false;
  }

  end(reason: TrackingEnd, confirmedIds?: ReadonlySet<string>, cold = false): void {
    if (!confirmedIds || cold) this.waits.clear();
    for (const [id, entry] of this.members) {
      const facts = entry.facts;
      if (confirmedIds?.has(id) && entry.confirmed) continue;
      if (!cold && confirmedIds && (entry.approvals.size || entry.activeTools.size)) continue;
      this.dirty ||= entry.approvals.size > 0 || entry.activeTools.size > 0;
      entry.approvals.clear();
      if (cold && entry.activeTools.size) entry.lastTool = entry.activeTools.values().next().value;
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
      // A roster can end the member without saying how its last tool ended.
      // Apply the same rule to tools restored from a cached snapshot.
      if (terminal(facts.memberStatus) && facts.activityStatus !== "completed"
        && facts.activityStatus !== "failed" && facts.activityStatus !== "cancelled") {
        delete facts.activityStatus;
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
// 先还原有本轮证据的活动，再按各成员的最后归属轮次补名单。
export function projectSwarmHistory(
  root: string, turnId: string, items: ThreadItem[], tools: ReadonlyMap<string, AcpToolState>,
  known: Set<string>, active: boolean,
): ThreadItem[] {
  for (const item of items) {
    if (item.type === "collabAgentToolCall") {
      const rawId = tools.get(item.id)?.nativeToolCallId;
      if (rawId && parseAgyChildToolCallId(rawId, known, root)) continue;
      for (const receiver of item.receiverThreadIds) known.add(receiver);
    }
  }
  if (!known.size) return items;
  const tracker = new SwarmTracker(root, turnId, known);
  const result = items.filter((item) => {
    const state = tools.get(item.id);
    if (!state) return true;
    if (state.nativeToolCallId && tracker.observeChild(state.nativeToolCallId, state)) return false;
    tracker.observeParent(state);
    return true;
  });
  if (!active) tracker.end("rosterUnavailable", undefined, true);
  const roster = tracker.snapshot();
  if (roster) result.push(roster);
  return result;
}

// 同一原生历史版本、同一组 receiver，成员状态变化无需重新读取全部 transcript 或发起 ACP session/load。
export function refreshHistoryRosters(
  root: string, turns: Turn[], rows: readonly AgySwarmMember[], unavailable = false,
  copyMeta?: (previous: Turn, updated: Turn) => void,
): Turn[] {
  if (!turns.length || (!unavailable && !rows.length)) return turns;
  const owner = new Map<string, number>();
  const dispatched = new Map<string, string | undefined>();
  const priorTasks = new Map<string, PriorTasks>();
  // The synthetic roster is always appended last by projectSwarmHistory.
  const rosters = turns.map((turn, index) => {
    const last = turn.items.at(-1);
    if (last?.type !== "collabAgentToolCall" || last.id !== turn.id + ":swarm-roster") return;
    for (const item of turn.items) {
      if (item === last || item.type !== "collabAgentToolCall") continue;
      for (const id of item.receiverThreadIds) {
        if (dispatched.has(id) || owner.has(id)) {
          const prior = priorTasks.get(id) ?? new Set<string | undefined>();
          prior.add(dispatched.get(id));
          priorTasks.set(id, prior);
        }
        dispatched.set(id, (item.agentsStates[id] as MemberFacts | undefined)?.task);
      }
    }
    for (const id of last.receiverThreadIds) owner.set(id, index);
    return last;
  });
  const groups = new Map<number, AgySwarmMember[]>();
  for (const row of rows) {
    const position = owner.get(row.conversationId);
    // With only one turn the existing roster-only recovery is unambiguous.
    if (position == null && (turns.length !== 1 || !["running", "parked"].includes(row.memberStatus))) continue;
    const index = position ?? 0;
    const facts = rosters[index]?.agentsStates[row.conversationId] as MemberFacts | undefined;
    // An old snapshot can outlive a new dispatch of the same receiver.
    if (facts && !matchesAssignment(facts, row, priorTasks.get(row.conversationId))) continue;
    const group = groups.get(index) ?? [];
    group.push(row);
    groups.set(index, group);
  }
  if (unavailable) for (const index of owner.values()) groups.set(index, []);
  const next = turns.slice();
  for (const [index, members] of groups) {
    const turn = turns[index]!;
    const previous = rosters[index];
    const tracker = new SwarmTracker(root, turn.id);
    if (previous) tracker.restore(previous);
    if (unavailable) tracker.end("rosterUnavailable");
    else tracker.applyRoster(members);
    const updated = tracker.snapshot();
    if (!updated) continue;
    const items = previous ? turn.items.slice(0, -1) : turn.items.slice();
    items.push(updated);
    next[index] = { ...turn, items };
    copyMeta?.(turn, next[index]!);
  }
  return next;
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

// Interrupted turns have a local terminal observation that ACP session/load
// may omit. Only the same dispatch on the same parent can supply that fact.
export function restoreInterruptedMembers(native: ThreadItem, recorded: ThreadItem): ThreadItem {
  if (native.type !== "collabAgentToolCall" || recorded.type !== "collabAgentToolCall"
      || native.id !== recorded.id || !native.id.endsWith(":swarm-roster")
      || native.senderThreadId !== recorded.senderThreadId) return native;
  const states = { ...native.agentsStates };
  let changed = false;
  for (const id of native.receiverThreadIds) {
    const current = native.agentsStates[id] as ReturnType<typeof memberProjection> | undefined;
    const prior = recorded.agentsStates[id] as ReturnType<typeof memberProjection> | undefined;
    if (current?.memberStatus !== "unknown" || !current.dispatchItemId || prior?.memberStatus !== "cancelled"
        || prior.statusSource !== "interrupt" || current.dispatchItemId !== prior.dispatchItemId) continue;
    states[id] = memberProjection(id, { ...current, memberStatus: "cancelled", statusSource: "interrupt" });
    changed = true;
  }
  return changed ? { ...native, agentsStates: states } : native;
}
