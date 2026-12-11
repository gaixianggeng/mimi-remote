import type { CollabAgentStatus } from "@mimi/appserver-kit/protocol/codex/v2/CollabAgentStatus.ts";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import type { TurnStatus } from "@mimi/appserver-kit/protocol/codex/v2/TurnStatus.ts";
import type { UserInput } from "@mimi/appserver-kit/protocol/codex/v2/UserInput.ts";
import type { AcpPromptResult, AcpSessionUpdate } from "../acp/types.ts";
import {
  buildSwarmCollabItem,
  collabStatusForTool,
  identifyAgySwarmTool,
  parseAgyChildToolCallId,
  swarmAddChildSessionIds,
  swarmMemberActivityMessage,
  swarmWorkerLabel,
} from "../agy/swarm.ts";
import {
  acpToolToThreadItem,
  formatPlanMarkdown,
  mergeToolState,
  stableToolItemId,
  toolItemFingerprint,
  toolItemOutputFingerprint,
  type AcpToolState,
} from "../agy/tools.ts";
import type { PersistedToolMapping } from "../agy/overlay.ts";

export type Emit = (method: string, params: Record<string, unknown>) => void;

export interface TurnUsage {
  inputTokens: number;
  cachedInputTokens: number;
  cacheWriteInputTokens: number;
  outputTokens: number;
  reasoningOutputTokens: number;
  totalTokens: number;
}

const nowSeconds = () => Math.floor(Date.now() / 1000);

export class LiveTurn {
  status: TurnStatus = "inProgress";
  finished = false;
  explicitlyInterrupted = false;
  private readonly startedAt = nowSeconds();
  private completedAt: number | null = null;
  private userSeq = 0;
  private reasoningSeq = 0;
  private msgSeq = 0;
  private toolSeq = 0;
  private openThought: { id: string; text: string } | null = null;
  private openMessage: { id: string; text: string } | null = null;
  private planItem: { id: string; text: string } | null = null;
  private readonly toolItemIds = new Map<string, string>();
  private readonly rawIdByItemId = new Map<string, string>();
  private readonly toolStates = new Map<string, AcpToolState>();
  /** worker 前缀工具单独存放，绝不能进入父会话 snapshot/时间线。 */
  private readonly childToolStates = new Map<string, AcpToolState>();
  private readonly toolInvocationIndex = new Map<string, number>();
  private readonly overlappedToolItemIds = new Set<string>();
  private nextToolInvocationIndex = 0;
  private readonly completedItems: ThreadItem[] = [];
  private contextWindow: number | null = null;
  private contextUsed: number | null = null;
  /** 已知 swarm / 子代理成员会话 ID，用于 demux `childId:callId`。 */
  private readonly knownChildSessionIds = new Set<string>();
  private readonly memberLabels = new Map<string, string>();
  private readonly memberActivity = new Map<string, { status: CollabAgentStatus; message: string | null }>();
  private readonly openChildToolIds = new Set<string>();
  private readonly awaitingApprovalChildIds = new Set<string>();
  private swarmRosterItemId: string | null = null;
  private swarmRosterFingerprint: string | null = null;
  private swarmWaitOpen = false;
  private swarmActive = false;

  constructor(
    readonly id: string,
    private readonly threadId: string,
    private readonly cwd: string,
    private readonly emit: Emit,
  ) {}

  knownSwarmChildIds(): ReadonlySet<string> {
    return this.knownChildSessionIds;
  }

  memberLabel(childSessionId: string): string | undefined {
    return this.memberLabels.get(childSessionId);
  }

  noteMemberApproval(childSessionId: string, pending: boolean): void {
    if (!this.knownChildSessionIds.has(childSessionId)) return;
    if (pending) this.awaitingApprovalChildIds.add(childSessionId);
    else this.awaitingApprovalChildIds.delete(childSessionId);
    const label = this.memberLabels.get(childSessionId) ?? `@${childSessionId.slice(0, 8)}`;
    this.memberActivity.set(childSessionId, {
      status: pending ? "running" : (this.memberActivity.get(childSessionId)?.status ?? "running"),
      message: pending ? `${label} awaiting approval` : (this.memberActivity.get(childSessionId)?.message ?? label),
    });
    this.publishSwarmRoster();
  }

  registerKnownChildren(members: ReadonlyArray<{ conversationId: string; name: string; status: CollabAgentStatus; statusMessage: string }>): void {
    for (const member of members) {
      this.knownChildSessionIds.add(member.conversationId);
      this.memberLabels.set(member.conversationId, member.name.startsWith("@") ? member.name : `@${member.name}`);
      this.memberActivity.set(member.conversationId, {
        status: member.status,
        message: member.statusMessage,
      });
    }
    if (members.length > 0) this.publishSwarmRoster();
  }

  /** coordinator prompt 已返回但 swarm worker / swarm_wait 仍在进行时保持后台活跃。 */
  hasBackgroundWork(): boolean {
    if (this.swarmWaitOpen) return true;
    if (this.openChildToolIds.size > 0) return true;
    if (this.awaitingApprovalChildIds.size > 0) return true;
    for (const activity of this.memberActivity.values()) {
      if (activity.status === "running" || activity.status === "pendingInit") return true;
    }
    return false;
  }

  private publishSwarmRoster(): void {
    const childIds = [...this.knownChildSessionIds].filter((id) => !id.startsWith("swarm-pending:"));
    if (childIds.length === 0) return;
    const labels = Object.fromEntries(
      childIds.map((id) => [id, this.memberLabels.get(id) ?? `@${id.slice(0, 8)}`]),
    );
    const activityByChild = Object.fromEntries(
      childIds.map((id) => [
        id,
        this.memberActivity.get(id) ?? { status: "running" as const, message: labels[id] ?? null },
      ]),
    );
    const anyRunning = childIds.some((id) => {
      const status = activityByChild[id]?.status;
      return status === "running" || status === "pendingInit" || this.awaitingApprovalChildIds.has(id);
    });
    const fingerprint = JSON.stringify({
      childIds,
      labels,
      activityByChild,
      status: anyRunning ? "inProgress" : "completed",
    });
    if (fingerprint === this.swarmRosterFingerprint) return;
    this.swarmRosterFingerprint = fingerprint;
    const itemId = this.swarmRosterItemId ?? `${this.id}:swarm-roster`;
    const isNew = this.swarmRosterItemId === null;
    this.swarmRosterItemId = itemId;
    const item = buildSwarmCollabItem({
      itemId,
      senderThreadId: this.threadId,
      childIds,
      labels,
      status: anyRunning ? "inProgress" : "completed",
      activityByChild,
    });
    if (isNew) {
      this.emitStarted(item);
      this.completedItems.push(item);
      return;
    }
    this.upsertCompleted(item);
  }

  private upsertCompleted(item: ThreadItem): void {
    const existingIndex = this.completedItems.findIndex((entry) => entry.id === item.id);
    if (existingIndex >= 0) this.completedItems[existingIndex] = item;
    else this.completedItems.push(item);
    this.emit("item/completed", this.scoped({ item }));
  }

  private rememberChildrenFromItem(item: ThreadItem, state: AcpToolState): void {
    if (item.type !== "collabAgentToolCall") return;
    item.receiverThreadIds.forEach((childId, index) => {
      if (childId.startsWith("swarm-pending:")) return;
      this.knownChildSessionIds.add(childId);
      const label = swarmWorkerLabel(state, childId, index);
      this.memberLabels.set(childId, label);
      const agentState = item.agentsStates[childId];
      this.memberActivity.set(childId, {
        status: agentState?.status ?? "running",
        message: agentState?.message ?? label,
      });
    });
  }

  private updateChildActivityFromTool(childSessionId: string, state: AcpToolState, terminal: boolean): void {
    const label = this.memberLabels.get(childSessionId) ?? `@${childSessionId.slice(0, 8)}`;
    const message = `${label}: ${swarmMemberActivityMessage(state)}`;
    this.memberActivity.set(childSessionId, {
      status: collabStatusForTool(state, !terminal),
      message,
    });
    if (terminal) this.openChildToolIds.delete(`${childSessionId}:${state.toolCallId}`);
    else this.openChildToolIds.add(`${childSessionId}:${state.toolCallId}`);
    this.publishSwarmRoster();
  }

  private nextUserItemId(): string {
    this.userSeq += 1;
    return this.userSeq === 1 ? `${this.id}:user` : `${this.id}:user:${this.userSeq}`;
  }

  private nextReasoningItemId(): string {
    this.reasoningSeq += 1;
    return `${this.id}:reasoning:${this.reasoningSeq}`;
  }

  private nextMessageItemId(): string {
    this.msgSeq += 1;
    return `${this.id}:msg:${this.msgSeq}`;
  }

  /** 为工具调用分配与审批、流式及 ACP 回放顺序无关的确定性 ID（B15/C05）。 */
  itemIdForToolCall(rawToolCallId: string): string {
    const existing = this.toolItemIds.get(rawToolCallId);
    if (existing) return existing;
    const itemId = rawToolCallId.trim()
      ? stableToolItemId(this.id, rawToolCallId)
      : `${this.id}:tool:${++this.toolSeq}`;
    this.toolItemIds.set(rawToolCallId, itemId);
    this.rawIdByItemId.set(itemId, rawToolCallId);
    return itemId;
  }

  /** 导出本回合已观测到的工具映射（按调用顺序并携带输出指纹），供缺原生 ID 的 transcript 冷读精确关联（B15/C05）。 */
  toolMappings(): PersistedToolMapping[] {
    const mappings: PersistedToolMapping[] = [];
    const seen = new Set<string>();
    for (const item of this.completedItems) {
      if (item.type !== "commandExecution" && item.type !== "fileChange" && item.type !== "dynamicToolCall") {
        continue;
      }
      if (seen.has(item.id)) continue;
      seen.add(item.id);
      const fingerprint = toolItemFingerprint(item);
      if (!fingerprint) continue;
      const outputFingerprint = toolItemOutputFingerprint(item);
      const invocationIndex = this.toolInvocationIndex.get(item.id);
      mappings.push({
        rawToolCallId: this.rawIdByItemId.get(item.id) ?? item.id,
        itemId: item.id,
        itemType: item.type,
        fingerprint,
        ...(invocationIndex !== undefined ? { invocationIndex } : {}),
        ...(outputFingerprint ? { outputFingerprint } : {}),
        ...(this.overlappedToolItemIds.has(item.id) ? { overlappedConcurrent: true } : {}),
      });
    }
    mappings.sort((a, b) => (a.invocationIndex ?? Number.MAX_SAFE_INTEGER) - (b.invocationIndex ?? Number.MAX_SAFE_INTEGER));
    return mappings;
  }

  private scoped(params: Record<string, unknown>): Record<string, unknown> {
    return { threadId: this.threadId, turnId: this.id, ...params };
  }

  private emitStarted(item: ThreadItem): void {
    this.emit("item/started", this.scoped({ item }));
  }

  private emitCompleted(item: ThreadItem): void {
    this.completedItems.push(item);
    this.emit("item/completed", this.scoped({ item }));
  }

  private closeOpenText(): void {
    if (this.openThought) {
      const thought = this.openThought;
      this.openThought = null;
      this.emitCompleted({
        type: "reasoning",
        id: thought.id,
        summary: [],
        content: thought.text ? [thought.text] : [],
      });
    }
    if (this.openMessage) {
      const msg = this.openMessage;
      this.openMessage = null;
      this.emitCompleted({
        type: "agentMessage",
        id: msg.id,
        text: msg.text,
        phase: null,
        memoryCitation: null,
        delivery: null,
        questions: null,
      });
    }
  }

  snapshot(includeItems = false): Turn {
    const done = this.status !== "inProgress";
    const end = done ? (this.completedAt ?? nowSeconds()) : null;
    const liveItems: ThreadItem[] = includeItems ? [...this.completedItems] : [];
    if (includeItems) {
      if (this.openThought) {
        liveItems.push({ type: "reasoning", id: this.openThought.id, summary: [], content: [this.openThought.text] });
      }
      if (this.openMessage) {
        liveItems.push({
          type: "agentMessage",
          id: this.openMessage.id,
          text: this.openMessage.text,
          phase: null,
          memoryCitation: null,
          delivery: null,
          questions: null,
        });
      }
      // 只投影父会话工具；childToolStates 已 demux，不得出现在 coordinator 快照。
      for (const state of this.toolStates.values()) {
        liveItems.push(acpToolToThreadItem(state, this.cwd, !done, this.threadId));
      }
    }
    return {
      id: this.id,
      rootTurnId: null,
      items: liveItems,
      itemsView: "full",
      status: this.status,
      error: null,
      startedAt: this.startedAt,
      completedAt: end,
      durationMs: end === null ? null : (end - this.startedAt) * 1000,
    };
  }

  begin(clientId: string | null, input: UserInput[]): void {
    this.emit("turn/started", { threadId: this.threadId, turn: this.snapshot(false) });
    const userItem: ThreadItem = {
      type: "userMessage",
      id: this.nextUserItemId(),
      clientId,
      content: input,
    };
    this.emitStarted(userItem);
    this.emitCompleted(userItem);
  }

  onUpdate(update: AcpSessionUpdate): void {
    switch (update.sessionUpdate) {
      case "agent_thought_chunk": {
        const delta = update.content?.type === "text" ? (update.content.text ?? "") : "";
        if (!delta) return;
        if (this.openMessage) this.closeOpenText();
        if (!this.openThought) {
          const id = this.nextReasoningItemId();
          this.openThought = { id, text: "" };
          this.emitStarted({ type: "reasoning", id, summary: [], content: [] });
        }
        this.openThought.text += delta;
        this.emit("item/reasoning/textDelta", this.scoped({ itemId: this.openThought.id, contentIndex: 0, delta }));
        return;
      }

      case "agent_message_chunk": {
        const delta = update.content?.type === "text" ? (update.content.text ?? "") : "";
        if (!delta) return;
        if (this.openThought) this.closeOpenText();
        if (!this.openMessage) {
          const id = this.nextMessageItemId();
          this.openMessage = { id, text: "" };
          this.emitStarted({
            type: "agentMessage",
            id,
            text: "",
            phase: null,
            memoryCitation: null,
            delivery: null,
            questions: null,
          });
        }
        this.openMessage.text += delta;
        this.emit("item/agentMessage/delta", this.scoped({ itemId: this.openMessage.id, delta }));
        return;
      }

      case "tool_call":
      case "tool_call_update": {
        const rawToolCallId = typeof update.toolCallId === "string" ? update.toolCallId : "";
        if (!rawToolCallId) return;
        this.closeOpenText();

        // Worker 工具复用 coordinator sessionId，且以 `childId:bareId` 前缀复用；
        // 不得泄漏到主时间线，只更新对应成员状态。
        const childCall = parseAgyChildToolCallId(rawToolCallId, this.knownChildSessionIds, {
          rootSessionId: this.threadId,
          swarmActive: this.swarmActive,
        });
        if (childCall) {
          this.swarmActive = true;
          this.knownChildSessionIds.add(childCall.childSessionId);
          if (!this.memberLabels.has(childCall.childSessionId)) {
            this.memberLabels.set(childCall.childSessionId, `@${childCall.childSessionId.slice(0, 8)}`);
          }
          const childRawId = `${childCall.childSessionId}:${childCall.bareToolCallId}`;
          const itemId = this.itemIdForToolCall(childRawId);
          const merged = mergeToolState(this.childToolStates.get(childRawId), {
            toolCallId: itemId,
            title: typeof update.title === "string" ? update.title : undefined,
            kind: typeof update.kind === "string" ? update.kind : undefined,
            status: typeof update.status === "string" ? update.status : undefined,
            content: Array.isArray(update.content) ? update.content : undefined,
            locations: Array.isArray(update.locations) ? update.locations : undefined,
            rawInput: update.rawInput && typeof update.rawInput === "object" ? (update.rawInput as Record<string, unknown>) : undefined,
            rawOutput: update.rawOutput,
          });
          const terminal = merged.status === "completed" || merged.status === "failed";
          if (terminal) this.childToolStates.delete(childRawId);
          else this.childToolStates.set(childRawId, merged);
          this.updateChildActivityFromTool(childCall.childSessionId, merged, terminal);
          return;
        }

        const itemId = this.itemIdForToolCall(rawToolCallId);
        const isFirst = !this.toolStates.has(rawToolCallId);
        const merged = mergeToolState(this.toolStates.get(rawToolCallId), {
          toolCallId: itemId,
          title: typeof update.title === "string" ? update.title : undefined,
          kind: typeof update.kind === "string" ? update.kind : undefined,
          status: typeof update.status === "string" ? update.status : undefined,
          content: Array.isArray(update.content) ? update.content : undefined,
          locations: Array.isArray(update.locations) ? update.locations : undefined,
          rawInput: update.rawInput && typeof update.rawInput === "object" ? (update.rawInput as Record<string, unknown>) : undefined,
          rawOutput: update.rawOutput,
        });
        const terminal = merged.status === "completed" || merged.status === "failed";
        const item = acpToolToThreadItem(merged, this.cwd, !terminal, this.threadId);
        const swarm = identifyAgySwarmTool(merged);
        if (swarm) this.swarmActive = true;
        if (swarm?.tool === "swarm_wait") {
          this.swarmWaitOpen = !terminal;
        }
        if (isFirst) {
          if (!this.toolInvocationIndex.has(itemId)) {
            this.toolInvocationIndex.set(itemId, this.nextToolInvocationIndex++);
          }
          if (this.toolStates.size > 0) {
            this.overlappedToolItemIds.add(itemId);
            for (const otherState of this.toolStates.values()) {
              this.overlappedToolItemIds.add(otherState.toolCallId);
            }
          }
          this.toolStates.set(rawToolCallId, merged);
          const started = acpToolToThreadItem({ ...merged, status: "in_progress" }, this.cwd, true, this.threadId);
          this.rememberChildrenFromItem(started, merged);
          this.emitStarted(started);
        } else {
          this.toolStates.set(rawToolCallId, merged);
        }
        if (terminal) {
          this.toolStates.delete(rawToolCallId);
          this.rememberChildrenFromItem(item, merged);
          // swarm add 完成后用真实 conversation_id 刷新花名册。
          for (const childId of swarmAddChildSessionIds(merged)) {
            this.knownChildSessionIds.add(childId);
          }
          if (item.type === "collabAgentToolCall") this.publishSwarmRoster();
          this.emitCompleted(item);
        }
        return;
      }

      case "plan": {
        const entries = Array.isArray(update.entries) ? update.entries : [];
        const markdown = formatPlanMarkdown(entries);
        if (!markdown) return;
        this.closeOpenText();
        const id = this.planItem?.id ?? `${this.id}:plan`;
        const isNew = !this.planItem;
        this.planItem = { id, text: markdown };
        const item: ThreadItem = { type: "plan", id, text: markdown };
        if (isNew) this.emitStarted(item);
        this.emitCompleted(item);
        return;
      }

      case "usage_update": {
        if (typeof update.size === "number" && update.size > 0) {
          this.contextWindow = update.size;
        }
        if (typeof update.used === "number" && update.used >= 0) {
          this.contextUsed = update.used;
        }
        if (this.contextWindow !== null && this.contextUsed !== null) {
          const snapshot: TurnUsage = {
            inputTokens: this.contextUsed,
            cachedInputTokens: 0,
            cacheWriteInputTokens: 0,
            outputTokens: 0,
            reasoningOutputTokens: 0,
            totalTokens: this.contextUsed,
          };
          this.emit(
            "thread/tokenUsage/updated",
            this.scoped({ tokenUsage: { last: snapshot, total: snapshot, modelContextWindow: this.contextWindow } }),
          );
        }
        return;
      }
    }
  }

  markInterrupted(): void {
    this.explicitlyInterrupted = true;
  }

  finish(result: AcpPromptResult | undefined, errorMessage?: string, totalUsage?: TurnUsage): { turn: Turn; usage?: TurnUsage } {
    this.finished = true;
    this.completedAt = nowSeconds();
    this.closeOpenText();
    for (const state of this.toolStates.values()) {
      this.emitCompleted(acpToolToThreadItem(state, this.cwd, false, this.threadId));
    }
    this.toolStates.clear();
    for (const [rawId, state] of this.childToolStates.entries()) {
      const childCall = parseAgyChildToolCallId(rawId, this.knownChildSessionIds, {
        rootSessionId: this.threadId,
        swarmActive: this.swarmActive,
      });
      if (childCall) this.updateChildActivityFromTool(childCall.childSessionId, state, true);
    }
    this.childToolStates.clear();
    this.swarmWaitOpen = false;
    this.openChildToolIds.clear();

    const stopReason = result?.stopReason;
    if (this.explicitlyInterrupted) {
      this.status = "interrupted";
      for (const [childId, activity] of this.memberActivity) {
        if (activity.status === "running" || activity.status === "pendingInit") {
          this.memberActivity.set(childId, { status: "interrupted", message: activity.message });
        }
      }
      if (this.knownChildSessionIds.size > 0) this.publishSwarmRoster();
    } else if (errorMessage) {
      this.status = "failed";
    } else if (stopReason === "cancelled") {
      this.status = "interrupted";
    } else {
      this.status = "completed";
    }

    let lastUsage: TurnUsage | undefined;
    if (result?.usage) {
      const u = result.usage;
      const num = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : 0);
      const inputTokens = num(u.inputTokens);
      const cachedInputTokens = num(u.cachedReadTokens);
      const cacheWriteInputTokens = num(u.cachedWriteTokens);
      const outputTokens = num(u.outputTokens);
      const reasoningOutputTokens = num(u.thoughtTokens);
      const totalTokens = num(u.totalTokens) || inputTokens + cachedInputTokens + cacheWriteInputTokens + outputTokens + reasoningOutputTokens;
      lastUsage = {
        inputTokens,
        cachedInputTokens,
        cacheWriteInputTokens,
        outputTokens,
        reasoningOutputTokens,
        totalTokens,
      };
      const combinedTotal = totalUsage
        ? {
            inputTokens: totalUsage.inputTokens + lastUsage.inputTokens,
            cachedInputTokens: totalUsage.cachedInputTokens + lastUsage.cachedInputTokens,
            cacheWriteInputTokens: totalUsage.cacheWriteInputTokens + lastUsage.cacheWriteInputTokens,
            outputTokens: totalUsage.outputTokens + lastUsage.outputTokens,
            reasoningOutputTokens: totalUsage.reasoningOutputTokens + lastUsage.reasoningOutputTokens,
            totalTokens: totalUsage.totalTokens + lastUsage.totalTokens,
          }
        : lastUsage;
      this.emit(
        "thread/tokenUsage/updated",
        this.scoped({
          tokenUsage: {
            last: lastUsage,
            total: combinedTotal,
            modelContextWindow: this.contextWindow ?? 1_048_576,
          },
        }),
      );
      lastUsage = combinedTotal;
    }

    const turn = this.snapshot(true);
    if (this.status === "failed") {
      turn.error = {
        message: errorMessage ?? "Antigravity turn failed",
        codexErrorInfo: null,
        additionalDetails: null,
        misalignment: null,
      };
    }
    this.emit("turn/completed", { threadId: this.threadId, turn: { ...turn, items: [] } });
    return { turn, usage: lastUsage };
  }
}
