import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import type { TurnStatus } from "@mimi/appserver-kit/protocol/codex/v2/TurnStatus.ts";
import type { UserInput } from "@mimi/appserver-kit/protocol/codex/v2/UserInput.ts";
import type { AcpPromptResult, AcpSessionUpdate } from "../acp/types.ts";
import { identifyAgySwarmTool, isAgySubagentLaunchTool, lacksSwarmReceiver, type AgySwarmMember } from "../agy/swarm.ts";
import { SwarmTracker, type TrackingEnd } from "../agy/swarmTracker.ts";
import {
  acpToolToThreadItem,
  agyPlanSnapshot,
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
  private planSeq = 0;
  private currentSegmentIndex = 0;
  private openThought: { id: string; text: string } | null = null;
  private openMessage: { id: string; text: string } | null = null;
  private planIndex?: number;
  private planItemId?: string;
  private readonly planBySegment = new Map<number, ReturnType<typeof agyPlanSnapshot>>();

  // Persist only ACP plan entries for the requested segment, not the turn's messages or tools.
  planEntries(segmentIndex = 0) {
    return this.planBySegment.get(segmentIndex)?.agyPlan.map(({ step, status, priority, rawStatus }) => ({
      content: step, priority,
      status: status === "inProgress" ? "in_progress" : status === "unknown" ? rawStatus : status,
    }));
  }
  private planSignature?: string;
  private readonly toolItemIds = new Map<string, string>();
  private readonly rawIdByItemId = new Map<string, string>();
  private readonly toolOriginSegment = new Map<string, number>();
  private readonly toolStates = new Map<string, AcpToolState>();
  // launch 完成前到达的前缀工具先等身份确认。没有确认时只保留普通工具行为。
  private readonly pendingPrefixedTools = new Map<string, AcpToolState>();
  private readonly pendingLaunches = new Set<string>();
  private readonly completedSwarmCalls = new Set<string>();
  private awaitingRoster = false;
  private readonly toolInvocationIndex = new Map<string, number>();
  private readonly overlappedToolItemIds = new Set<string>();
  private nextToolInvocationIndex = 0;
  private readonly completedItems: ThreadItem[] = [];
  private contextWindow: number | null = null;
  private contextUsed: number | null = null;
  private readonly swarm: SwarmTracker;
  private rosterIndex?: number;

  constructor(
    readonly id: string,
    private readonly threadId: string,
    private readonly cwd: string,
    private readonly emit: Emit,
  ) {
    this.swarm = new SwarmTracker(threadId, id);
  }

  knownSwarmChildIds(): ReadonlySet<string> {
    return this.swarm.ids;
  }

  memberLabel(childSessionId: string): string | undefined {
    return this.swarm.label(childSessionId);
  }

  noteMemberApproval(childSessionId: string, key: string, pending: boolean): void {
    if (this.finished) return;
    this.swarm.noteApproval(childSessionId, key, pending);
    this.publishSwarmRoster();
  }

  registerKnownChildren(members: readonly AgySwarmMember[], mode: "attach" | "refresh" = "attach"): void {
    if (this.finished) return;
    const launch = this.awaitingRoster && members.some(row => !this.swarm.ids.has(row.conversationId));
    if (launch) this.awaitingRoster = false;
    this.swarm.learnReceivers(members);
    this.flushPrefixedTools();
    this.swarm.applyRoster(members, launch ? "launch" : mode);
    this.publishSwarmRoster();
  }

  seedKnownChildren(members: readonly AgySwarmMember[]): void {
    this.swarm.seedRoster(members);
  }

  hasBackgroundWork(): boolean {
    return this.awaitingRoster || this.swarm.hasWork();
  }

  needsRosterConfirmation(members: readonly AgySwarmMember[]): boolean {
    return this.awaitingRoster || this.swarm.needsRosterConfirmation(members);
  }

  endTracking(reason: TrackingEnd, confirmed?: ReadonlySet<string>): void {
    this.awaitingRoster = false;
    this.swarm.end(reason, confirmed);
    this.publishSwarmRoster();
  }

  private flushPrefixedTools(final = false): void {
    for (const [id, state] of this.pendingPrefixedTools) {
      if (this.swarm.observeChild(id, state)) {
        this.pendingPrefixedTools.delete(id);
      } else if (final) {
        const item = acpToolToThreadItem(state, this.cwd, false, this.threadId);
        this.emitCompleted(item, this.toolOriginSegment.get(item.id));
        this.pendingPrefixedTools.delete(id);
      }
    }
  }

  private publishSwarmRoster(): void {
    const item = this.swarm.snapshot(true);
    if (!item) return;
    if (this.rosterIndex === undefined) {
      this.rosterIndex = this.completedItems.length;
      this.completedItems.push(item);
      this.emitStarted(item);
    } else {
      this.completedItems[this.rosterIndex] = item;
      this.emit("item/completed", this.scoped({ item }));
    }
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
    if (!this.toolOriginSegment.has(itemId)) {
      this.toolOriginSegment.set(itemId, this.currentSegmentIndex);
    }
    return itemId;
  }

  /** 导出本回合（或指定段）已观测到的工具映射（按调用顺序并携带输出指纹），供缺原生 ID 的 transcript 冷读精确关联（B15/C05）。 */
  toolMappings(segmentIndex?: number): PersistedToolMapping[] {
    const mappings: PersistedToolMapping[] = [];
    const seen = new Set<string>();
    for (const item of this.completedItems) {
      if (item.type !== "commandExecution" && item.type !== "fileChange" && item.type !== "dynamicToolCall") {
        continue;
      }
      if (segmentIndex !== undefined && (this.toolOriginSegment.get(item.id) ?? 0) !== segmentIndex) {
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

  private segmentInsertionIndex(items: readonly ThreadItem[], segmentIndex: number): number {
    if (segmentIndex >= this.currentSegmentIndex) {
      return items.length;
    }
    let seenUsers = 0;
    for (let i = 0; i < items.length; i += 1) {
      if (items[i]!.type === "userMessage") {
        if (seenUsers === segmentIndex + 1) {
          return i;
        }
        seenUsers += 1;
      }
    }
    return items.length;
  }

  private emitCompleted(item: ThreadItem, originSegment?: number): void {
    if (originSegment !== undefined && originSegment < this.currentSegmentIndex) {
      const insertAt = this.segmentInsertionIndex(this.completedItems, originSegment);
      this.completedItems.splice(insertAt, 0, item);
      if (this.planIndex !== undefined && this.planIndex >= insertAt) {
        this.planIndex += 1;
      }
      if (this.rosterIndex !== undefined && this.rosterIndex >= insertAt) {
        this.rosterIndex += 1;
      }
    } else {
      this.completedItems.push(item);
    }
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
      // 已分流的成员工具不会写入父会话工具表；跨引导仍在执行的工具归位到其发起段末尾。
      let liveRosterIndex = this.rosterIndex;
      for (const state of this.toolStates.values()) {
        const toolItem = acpToolToThreadItem(state, this.cwd, !done, this.threadId);
        const originSegment = this.toolOriginSegment.get(toolItem.id);
        if (originSegment !== undefined && originSegment < this.currentSegmentIndex) {
          const insertAt = this.segmentInsertionIndex(liveItems, originSegment);
          liveItems.splice(insertAt, 0, toolItem);
          if (liveRosterIndex !== undefined && liveRosterIndex >= insertAt) {
            liveRosterIndex += 1;
          }
        } else {
          liveItems.push(toolItem);
        }
      }
      // 逆序历史投影先读到最新花名册，不被更晚落盘的派发回执覆盖。
      if (liveRosterIndex !== undefined && liveRosterIndex !== liveItems.length - 1) {
        liveItems.push(...liveItems.splice(liveRosterIndex, 1));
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

  /** 将 `turn/steer` 追加的用户引导消息按时间线顺序并入当前运行中的回合。 */
  appendUserMessage(clientId: string | null, input: UserInput[]): void {
    if (this.finished || this.explicitlyInterrupted) return;
    this.closeOpenText();
    this.currentSegmentIndex += 1;
    // 保留上一段已展示的计划项，为新的引导段开启独立的计划状态与项 ID。
    this.planIndex = undefined;
    this.planSignature = undefined;
    this.planItemId = undefined;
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
    if (this.finished || this.explicitlyInterrupted) return;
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
        if (!rawToolCallId || this.completedSwarmCalls.has(rawToolCallId)) return;

        const itemId = this.itemIdForToolCall(rawToolCallId);
        const isFirst = !this.toolStates.has(rawToolCallId);
        const merged = mergeToolState(this.toolStates.get(rawToolCallId) ?? this.pendingPrefixedTools.get(rawToolCallId), {
          toolCallId: itemId,
          title: typeof update.title === "string" ? update.title : undefined,
          kind: typeof update.kind === "string" ? update.kind : undefined,
          status: typeof update.status === "string" ? update.status : undefined,
          content: Array.isArray(update.content) ? update.content : undefined,
          locations: Array.isArray(update.locations) ? update.locations : undefined,
          rawInput: update.rawInput && typeof update.rawInput === "object" ? (update.rawInput as Record<string, unknown>) : undefined,
          rawOutput: update.rawOutput,
        });
        if (this.swarm.observeChild(rawToolCallId, merged)) {
          this.publishSwarmRoster();
          return;
        }
        if (this.pendingPrefixedTools.has(rawToolCallId)
          || ((this.pendingLaunches.size || this.awaitingRoster) && rawToolCallId.includes(":")
            && !this.pendingLaunches.has(rawToolCallId) && !this.toolStates.has(rawToolCallId))) {
          this.pendingPrefixedTools.set(rawToolCallId, merged);
          return;
        }
        this.closeOpenText();
        const terminal = merged.status === "completed" || merged.status === "failed" || merged.status === "cancelled";
        if (!terminal && isAgySubagentLaunchTool(merged)) this.pendingLaunches.add(rawToolCallId);
        if (terminal) this.pendingLaunches.delete(rawToolCallId);
        const item = acpToolToThreadItem(merged, this.cwd, !terminal, this.threadId);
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
          // A synthetic started frame must never turn a failed receipt into a receiver.
          const start = { ...merged, status: "in_progress" };
          if (terminal && isAgySubagentLaunchTool(merged)) start.rawOutput = undefined;
          const started = acpToolToThreadItem(start, this.cwd, true, this.threadId);
          this.emitStarted(started);
        } else {
          this.toolStates.set(rawToolCallId, merged);
        }
        if (terminal) {
          this.toolStates.delete(rawToolCallId);
          const identity = identifyAgySwarmTool(merged);
          if ((identity && !identity.mcp) || isAgySubagentLaunchTool(merged)) {
            this.completedSwarmCalls.add(rawToolCallId);
          }
          if (merged.status === "completed" && identity?.tool === "swarm" && isAgySubagentLaunchTool(merged)
            && lacksSwarmReceiver(merged.rawOutput)) {
            this.awaitingRoster = true;
          }
          this.emitCompleted(item, this.toolOriginSegment.get(item.id));
        }
        this.swarm.observeParent(merged);
        this.flushPrefixedTools();
        this.publishSwarmRoster();
        return;
      }

      case "plan": {
        const snapshot = agyPlanSnapshot(update.entries);
        if (!snapshot) return;
        const signature = JSON.stringify(snapshot.agyPlan);
        if (this.planSignature === signature) return;
        this.planSignature = signature;
        this.planBySegment.set(this.currentSegmentIndex, snapshot);
        this.closeOpenText();
        if (!this.planItemId) {
          this.planSeq += 1;
          this.planItemId = this.planSeq === 1 ? `${this.id}:plan` : `${this.id}:plan:${this.planSeq}`;
        }
        const item = { ...snapshot, id: this.planItemId };
        if (this.planIndex === undefined) {
          this.planIndex = this.completedItems.length;
          this.emitStarted(item);
        }
        this.completedItems[this.planIndex] = item;
        this.emit("item/completed", this.scoped({ item }));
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
      const item = acpToolToThreadItem(state, this.cwd, false, this.threadId);
      this.emitCompleted(item, this.toolOriginSegment.get(item.id));
    }
    this.toolStates.clear();
    this.flushPrefixedTools(true);

    const stopReason = result?.stopReason;
    if (this.explicitlyInterrupted || (!errorMessage && stopReason === "cancelled")) {
      this.status = "interrupted";
      this.endTracking("interrupt");
    } else if (errorMessage) {
      this.status = "failed";
      if (this.hasBackgroundWork()) this.endTracking("failure");
      else this.swarm.finishUnconfirmedDelegates();
      this.publishSwarmRoster();
    } else {
      this.status = "completed";
      this.swarm.finishUnconfirmedDelegates();
      this.publishSwarmRoster();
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
