import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { hashNormalizedPrompt } from "../runtime/userInput.ts";
import type { CursorOrigins } from "./cursorOrigins.ts";
import { parseTurnOrdinal, type SteerIdentityRecord, type TurnAttemptRecord } from "./overlay.ts";
import { remapSwarmReferences } from "./swarmTracker.ts";
import { agyPlanSnapshot } from "./tools.ts";
import {
  copyNativeToolStepLifecycle,
  copyNativeTranscriptTurnMeta,
  getNativeTranscriptTurnMeta,
  type NativeTranscriptTurnMeta,
} from "./transcript.ts";

type UserMessageItem = Extract<ThreadItem, { type: "userMessage" }>;

export interface SyntheticTurnSegment {
  /** 0 = 初始 turn/start 段；>= 1 = 对应 1-based steerOrder 的引导段。 */
  readonly segmentIndex: number;
  readonly userItem: UserMessageItem | undefined;
  readonly prompt: string;
  readonly items: Turn["items"];
}

function normalizePromptText(text: string): string {
  return text.replace(/\s+/g, " ").trim();
}

export function extractUserMessagePrompt(item: UserMessageItem): string {
  const parts: string[] = [];
  for (const part of item.content) {
    if (part.type === "text" && part.text) {
      parts.push(part.text);
    }
  }
  return normalizePromptText(parts.join(" "));
}

/**
 * 按 `userMessage` 边界将单条含引导的 `syntheticTurn` 切分为初始段与各引导段：
 * - 非引导回合返回长度为 1 的单段数组；
 * - 含 N 次引导的失败/中断回合返回 `1 + N` 段，段下标 `k >= 1` 对应 1-based `steerOrder`。
 */
export function partitionSyntheticTurn(turn: Turn): SyntheticTurnSegment[] {
  const segments: Array<{
    segmentIndex: number;
    userItem: UserMessageItem | undefined;
    items: Turn["items"];
  }> = [];

  for (const item of turn.items) {
    if (item.type === "userMessage") {
      segments.push({
        segmentIndex: segments.length,
        userItem: item,
        items: [item],
      });
    } else if (segments.length === 0) {
      segments.push({
        segmentIndex: 0,
        userItem: undefined,
        items: [item],
      });
    } else {
      segments[segments.length - 1]!.items.push(item);
    }
  }

  if (segments.length === 0) {
    return [{ segmentIndex: 0, userItem: undefined, prompt: "", items: [] }];
  }

  return segments.map((seg) => ({
    segmentIndex: seg.segmentIndex,
    userItem: seg.userItem,
    prompt: seg.userItem ? extractUserMessagePrompt(seg.userItem) : "",
    items: seg.items,
  }));
}

/**
 * 将切分后的某一段重映射为目标 `turnId` 下的独立 `Turn` 快照：
 * 引导段（`segmentIndex > 0`）在原生历史中各自独立编号，因此按段重排 `user`/`msg`/`reasoning`/`plan`
 * 顺序 ID，使合并原生部分落盘回复时可按同 ID 精确去重与保留更完整的流式前缀。
 */
export function buildSegmentSyntheticTurn(baseTurn: Turn, segment: SyntheticTurnSegment, targetTurnId: string): Turn {
  const oldPrefix = `${baseTurn.id}:`;
  let userSeq = 0;
  let msgSeq = 0;
  let reasoningSeq = 0;
  let fallbackToolSeq = 0;
  const items = segment.items.map((item) => {
    let nextId = item.id;
    if (segment.segmentIndex > 0) {
      if (item.type === "userMessage") {
        userSeq += 1;
        nextId = userSeq === 1 ? `${targetTurnId}:user` : `${targetTurnId}:user:${userSeq}`;
      } else if (item.type === "agentMessage") {
        msgSeq += 1;
        nextId = `${targetTurnId}:msg:${msgSeq}`;
      } else if (item.type === "reasoning") {
        reasoningSeq += 1;
        nextId = `${targetTurnId}:reasoning:${reasoningSeq}`;
      } else if (item.type === "plan") {
        nextId = `${targetTurnId}:plan`;
      } else if (item.id.startsWith(oldPrefix)) {
        const suffix = item.id.slice(oldPrefix.length);
        if (/^tool:\d+$/.test(suffix)) {
          fallbackToolSeq += 1;
          nextId = `${targetTurnId}:tool:${fallbackToolSeq}`;
        } else {
          nextId = `${targetTurnId}:${suffix}`;
        }
      }
    } else if (item.id.startsWith(oldPrefix)) {
      nextId = `${targetTurnId}:${item.id.slice(oldPrefix.length)}`;
    }
    if (nextId === item.id && baseTurn.id === targetTurnId) {
      return item;
    }
    const cloned = { ...item, id: nextId };
    remapSwarmReferences(cloned, oldPrefix, `${targetTurnId}:`);
    copyNativeToolStepLifecycle(item, cloned);
    return cloned;
  });
  return {
    ...baseTurn,
    id: targetTurnId,
    items,
  };
}

function applyTerminalStatusToTurn(turn: Turn, attempt: TurnAttemptRecord): Turn {
  if (turn.status === "inProgress") return turn;
  if (attempt.status === "failed") {
    const updated: Turn = {
      ...turn,
      status: "failed",
      error: turn.error ?? {
        message: attempt.error ?? "Antigravity turn failed",
        codexErrorInfo: null,
        additionalDetails: null,
        misalignment: null,
      },
    };
    copyNativeTranscriptTurnMeta(turn, updated);
    return updated;
  }
  if (attempt.status === "interrupted" && turn.status === "completed") {
    const updated: Turn = {
      ...turn,
      status: "interrupted",
      error: null,
    };
    copyNativeTranscriptTurnMeta(turn, updated);
    return updated;
  }
  return turn;
}

export interface SteerProjectionDeps {
  sessionId: string;
  turns: Turn[];
  outNativeIndices: readonly (number | undefined)[];
  attemptControlledIds: ReadonlySet<string>;
  matchedNativeIndexByAttemptId: ReadonlyMap<string, number>;
  matchedOutIndexByAttemptId: ReadonlyMap<string, number>;
  emittedSyntheticAttemptIds: ReadonlySet<string>;
  attempts: readonly TurnAttemptRecord[];
  origins?: CursorOrigins;
  extractTurnUserPrompt: (turn: Turn) => string;
  promptsMatchAttempt: (
    attempt: Pick<TurnAttemptRecord, "promptText" | "promptHash" | "promptTruncated">,
    candidatePrompt: string,
  ) => boolean;
  applyUserMessageClientId: (turn: Turn, clientId: string | undefined) => Turn;
  mergeVisibleTurnItems: (aligned: Turn, synthetic: Turn, attemptClientId?: string) => Turn["items"];
}

/**
 * 在 `mergeTurnsWithAttempts` 之后统一执行两项引导投影：
 * 1. 为拆分后的原生引导回合恢复持久化的 `clientId`；
 * 2. 对失败/中断的引导回合，按引导边界将 `syntheticTurn` 的各引导段分别并入对应原生引导回合
 *    （或在该引导未落盘时紧接前一段插入合成引导回合），避免引导后回复重复出现在初始回合中。
 */
export function applySteerProjections(deps: SteerProjectionDeps): Turn[] {
  const {
    sessionId,
    turns,
    outNativeIndices,
    attemptControlledIds,
    matchedNativeIndexByAttemptId,
    matchedOutIndexByAttemptId,
    emittedSyntheticAttemptIds,
    attempts,
    origins,
    extractTurnUserPrompt,
    promptsMatchAttempt,
    applyUserMessageClientId,
    mergeVisibleTurnItems,
  } = deps;

  interface SteerProjectionTask {
    readonly attemptIndex: number;
    readonly attempt: TurnAttemptRecord;
    readonly steerOrder: number;
    readonly parentNativeIndex: number | undefined;
    readonly parentOutIndex: number | undefined;
    readonly prevMatchedNativeIndex: number | undefined;
    readonly nextMatchedNativeIndex: number | undefined;
    readonly steerIdentity: SteerIdentityRecord | undefined;
    readonly syntheticSegment: SyntheticTurnSegment | undefined;
    readonly isFinalSyntheticSegment: boolean;
    readonly clientId: string | undefined;
    readonly promptMatcher: Pick<TurnAttemptRecord, "promptText" | "promptHash" | "promptTruncated">;
    readonly afterPersistedTurnCount: number;
  }

  const tasks: SteerProjectionTask[] = [];
  for (let i = 0; i < attempts.length; i += 1) {
    const attempt = attempts[i]!;
    // 若该尝试因完全未落盘而已整体以 syntheticTurn 输出，则其引导段与 clientId 已在合成回合内，不得再重复匹配到后续原生回合。
    if (emittedSyntheticAttemptIds.has(attempt.attemptId)) continue;
    const parentNativeIndex = matchedNativeIndexByAttemptId.get(attempt.attemptId);
    const parentOutIndex = matchedOutIndexByAttemptId.get(attempt.attemptId);
    const steerByOrder = new Map<number, SteerIdentityRecord>();
    for (const entry of attempt.steerIdentities ?? []) {
      steerByOrder.set(entry.steerOrder, entry);
    }

    // 仅当父回合匹配到了原生回合时才拆分其 syntheticTurn 的引导段；
    // 若父回合完全未落盘，mergeTurnsWithAttempts 已完整输出整条 syntheticTurn，不得重复拆分。
    const segmentByOrder = new Map<number, SyntheticTurnSegment>();
    let maxSegmentIndex = 0;
    if (parentNativeIndex !== undefined && attempt.syntheticTurn) {
      const segments = partitionSyntheticTurn(attempt.syntheticTurn);
      if (segments.length > 1) {
        maxSegmentIndex = segments.length - 1;
        for (let s = 1; s < segments.length; s += 1) {
          segmentByOrder.set(s, segments[s]!);
        }
      }
    }

    const orders = [...new Set([...steerByOrder.keys(), ...segmentByOrder.keys()])].sort((a, b) => a - b);
    if (orders.length === 0) continue;

    let prevMatchedNativeIndex: number | undefined;
    for (let j = i - 1; j >= 0; j -= 1) {
      const matched = matchedNativeIndexByAttemptId.get(attempts[j]!.attemptId);
      if (matched !== undefined) {
        prevMatchedNativeIndex = matched;
        break;
      }
    }
    let nextMatchedNativeIndex: number | undefined;
    for (let j = i + 1; j < attempts.length; j += 1) {
      const matched = matchedNativeIndexByAttemptId.get(attempts[j]!.attemptId);
      if (matched !== undefined) {
        nextMatchedNativeIndex = matched;
        break;
      }
    }

    for (const steerOrder of orders) {
      const steerIdentity = steerByOrder.get(steerOrder);
      const syntheticSegment = segmentByOrder.get(steerOrder);
      const rawClientId = steerIdentity?.clientId?.trim() || syntheticSegment?.userItem?.clientId?.trim() || "";
      const clientId = rawClientId || undefined;
      if (!clientId && !syntheticSegment) continue;

      const promptMatcher: Pick<TurnAttemptRecord, "promptText" | "promptHash" | "promptTruncated"> = steerIdentity
        ? steerIdentity
        : {
            promptText: syntheticSegment?.prompt ?? "",
            ...(syntheticSegment?.prompt ? { promptHash: hashNormalizedPrompt(syntheticSegment.prompt) } : {}),
            promptTruncated: false,
          };

      tasks.push({
        attemptIndex: i,
        attempt,
        steerOrder,
        parentNativeIndex,
        parentOutIndex,
        prevMatchedNativeIndex,
        nextMatchedNativeIndex,
        steerIdentity,
        syntheticSegment,
        isFinalSyntheticSegment: Boolean(syntheticSegment && steerOrder === maxSegmentIndex),
        clientId,
        promptMatcher,
        afterPersistedTurnCount: steerIdentity?.afterPersistedTurnCount ?? (attempt.afterPersistedTurnCount + steerOrder),
      });
    }
  }
  if (tasks.length === 0) return turns;

  interface NativeSlot {
    readonly outIndex: number;
    readonly nativeIndex: number;
    readonly prompt: string;
    readonly meta: NativeTranscriptTurnMeta | undefined;
  }

  const eligibleSlots: NativeSlot[] = [];
  for (let outIndex = 0; outIndex < turns.length; outIndex += 1) {
    const nativeIndex = outNativeIndices[outIndex];
    if (nativeIndex === undefined) continue;
    const turn = turns[outIndex]!;
    if (attemptControlledIds.has(turn.id)) continue;
    const hasUnassignedUser = turn.items.some((item) => item.type === "userMessage" && !item.clientId);
    if (!hasUnassignedUser) continue;
    eligibleSlots.push({
      outIndex,
      nativeIndex,
      prompt: extractTurnUserPrompt(turn),
      meta: getNativeTranscriptTurnMeta(turn),
    });
  }

  const matchedOutIndexByTask = new Map<number, number>();
  const matchedNativeIndexByTask = new Map<number, number>();
  const usedOutIndices = new Set<number>();

  const isTimingCompatible = (steer: SteerIdentityRecord | undefined, slot: NativeSlot): boolean => {
    if (!steer || steer.persisted !== false) return true;
    if (
      steer.startedAtMs !== undefined
      && steer.completedAtMs !== undefined
      && slot.meta?.userCreatedAtMs !== undefined
    ) {
      return (
        slot.meta.userCreatedAtMs >= steer.startedAtMs - 2_000
        && slot.meta.userCreatedAtMs <= steer.completedAtMs + 2_000
      );
    }
    return true;
  };

  const boundsForTask = (task: SteerProjectionTask): { minNative: number; maxNativeExclusive: number } => {
    const minNative =
      task.parentNativeIndex !== undefined
        ? task.parentNativeIndex + task.steerOrder
        : Math.max(
            task.afterPersistedTurnCount,
            task.prevMatchedNativeIndex !== undefined
              ? task.prevMatchedNativeIndex + 1 + task.steerOrder
              : 0,
          );
    const maxNativeExclusive = task.nextMatchedNativeIndex ?? Number.POSITIVE_INFINITY;
    return { minNative, maxNativeExclusive };
  };

  // Phase 1：结算时已确认 nativeUserStepIndex 的引导，优先按精确 step_index + 提示词身份绑定。
  for (let taskIdx = 0; taskIdx < tasks.length; taskIdx += 1) {
    const task = tasks[taskIdx]!;
    const stepIndex = task.steerIdentity?.nativeUserStepIndex;
    if (stepIndex === undefined) continue;
    const { maxNativeExclusive } = boundsForTask(task);
    const minStrictAfterParent =
      task.parentNativeIndex !== undefined ? task.parentNativeIndex + 1 : 0;
    const slot = eligibleSlots.find(
      (candidate) =>
        !usedOutIndices.has(candidate.outIndex)
        && candidate.meta?.userStepIndex === stepIndex
        && candidate.nativeIndex >= minStrictAfterParent
        && candidate.nativeIndex < maxNativeExclusive
        && promptsMatchAttempt(task.promptMatcher, candidate.prompt),
    );
    if (slot) {
      usedOutIndices.add(slot.outIndex);
      matchedOutIndexByTask.set(taskIdx, slot.outIndex);
      matchedNativeIndexByTask.set(taskIdx, slot.nativeIndex);
    }
  }

  // Phase 2：对无 step_index 的回放（如 session/load）、无 clientId 引导段或崩溃未结算记录，按父回合界限、顺序与提示词身份绑定。
  let minSequentialNativeIndex = 0;
  for (let taskIdx = 0; taskIdx < tasks.length; taskIdx += 1) {
    const phase1Matched = matchedNativeIndexByTask.get(taskIdx);
    if (phase1Matched !== undefined) {
      minSequentialNativeIndex = Math.max(minSequentialNativeIndex, phase1Matched + 1);
      continue;
    }
    const task = tasks[taskIdx]!;
    const { minNative, maxNativeExclusive } = boundsForTask(task);
    let nextPhase1Bound = Number.POSITIVE_INFINITY;
    for (let j = taskIdx + 1; j < tasks.length; j += 1) {
      const laterMatched = matchedNativeIndexByTask.get(j);
      if (laterMatched !== undefined) {
        nextPhase1Bound = laterMatched;
        break;
      }
    }
    const lowerBound = Math.max(minNative, minSequentialNativeIndex);
    const upperBound = Math.min(maxNativeExclusive, nextPhase1Bound);
    const slot = eligibleSlots.find((candidate) => {
      if (usedOutIndices.has(candidate.outIndex)) return false;
      if (candidate.nativeIndex < lowerBound || candidate.nativeIndex >= upperBound) return false;
      const stepIndexMismatch =
        task.steerIdentity?.nativeUserStepIndex !== undefined
        && candidate.meta?.userStepIndex !== undefined
        && task.steerIdentity.nativeUserStepIndex !== candidate.meta.userStepIndex;
      if (stepIndexMismatch) return false;
      if (!promptsMatchAttempt(task.promptMatcher, candidate.prompt)) return false;
      return isTimingCompatible(task.steerIdentity, candidate);
    });
    if (slot) {
      usedOutIndices.add(slot.outIndex);
      matchedOutIndexByTask.set(taskIdx, slot.outIndex);
      matchedNativeIndexByTask.set(taskIdx, slot.nativeIndex);
      minSequentialNativeIndex = slot.nativeIndex + 1;
    }
  }

  // Phase A：就地更新已匹配到原生引导回合的条目（保留原下标，避免偏移）。
  const updatedTurns = [...turns];
  let mutated = false;
  for (let taskIdx = 0; taskIdx < tasks.length; taskIdx += 1) {
    const matchedOutIndex = matchedOutIndexByTask.get(taskIdx);
    if (matchedOutIndex === undefined) continue;
    const task = tasks[taskIdx]!;
    const current = updatedTurns[matchedOutIndex]!;
    if (task.syntheticSegment && task.attempt.syntheticTurn) {
      const segSynth = buildSegmentSyntheticTurn(task.attempt.syntheticTurn, task.syntheticSegment, current.id);
      const mergedItems = mergeVisibleTurnItems(current, segSynth, task.clientId);
      let nextTurn = current;
      if (
        mergedItems !== current.items
        || (current.startedAt === null && segSynth.startedAt !== null)
        || (current.completedAt === null && segSynth.completedAt !== null)
      ) {
        nextTurn = {
          ...current,
          items: mergedItems,
          startedAt: current.startedAt ?? segSynth.startedAt,
          completedAt: current.completedAt ?? segSynth.completedAt,
          durationMs: current.durationMs ?? segSynth.durationMs,
        };
        copyNativeTranscriptTurnMeta(current, nextTurn);
      }
      if (task.isFinalSyntheticSegment) {
        nextTurn = applyTerminalStatusToTurn(nextTurn, task.attempt);
      }
      if (nextTurn !== current) {
        updatedTurns[matchedOutIndex] = nextTurn;
        mutated = true;
      }
    } else if (task.clientId || task.steerIdentity?.planEntries) {
      let nextTurn = task.clientId ? applyUserMessageClientId(current, task.clientId) : current;
      const steer = task.steerIdentity;
      if (
        steer?.planEntries
        && steer.promptHash
        && steer.nativeUserStepIndex !== undefined
        && steer.nativeUserStepIndex === getNativeTranscriptTurnMeta(nextTurn)?.userStepIndex
        && !nextTurn.items.some((item) => item.type === "plan")
      ) {
        const snapshot = agyPlanSnapshot(steer.planEntries);
        if (snapshot) {
          const restored: Turn = {
            ...nextTurn,
            items: [...nextTurn.items, { ...snapshot, id: `${nextTurn.id}:plan` }],
          };
          copyNativeTranscriptTurnMeta(nextTurn, restored);
          nextTurn = restored;
        }
      }
      if (nextTurn !== current) {
        updatedTurns[matchedOutIndex] = nextTurn;
        mutated = true;
      }
    }
  }

  // Phase B：对未落盘的失败/中断引导段，在对应父回合或前一个已落盘引导段之后插入合成引导回合。
  const usedIds = new Set(updatedTurns.map((t) => t.id));
  let nextFallbackOrdinal = 1;
  for (const t of updatedTurns) {
    nextFallbackOrdinal = Math.max(nextFallbackOrdinal, parseTurnOrdinal(sessionId, t.id) + 1);
  }
  const allocateUniqueTurnId = (): string => {
    while (usedIds.has(`${sessionId}:turn:${nextFallbackOrdinal}`)) {
      nextFallbackOrdinal += 1;
    }
    const id = `${sessionId}:turn:${nextFallbackOrdinal}`;
    nextFallbackOrdinal += 1;
    usedIds.add(id);
    return id;
  };

  const insertAfterOutIndex = new Map<number, Turn[]>();
  const anchorByAttemptIndex = new Map<number, number>();
  for (let taskIdx = 0; taskIdx < tasks.length; taskIdx += 1) {
    const task = tasks[taskIdx]!;
    const matchedOutIndex = matchedOutIndexByTask.get(taskIdx);
    if (matchedOutIndex !== undefined) {
      anchorByAttemptIndex.set(task.attemptIndex, matchedOutIndex);
      continue;
    }
    if (!task.syntheticSegment || !task.attempt.syntheticTurn) continue;
    const anchor = anchorByAttemptIndex.get(task.attemptIndex) ?? task.parentOutIndex;
    if (anchor === undefined) continue;

    const uniqueId = allocateUniqueTurnId();
    const baseSynth = buildSegmentSyntheticTurn(task.attempt.syntheticTurn, task.syntheticSegment, uniqueId);
    const synthTurn: Turn = {
      ...baseSynth,
      status: task.isFinalSyntheticSegment ? task.attempt.status : "completed",
      error:
        task.isFinalSyntheticSegment && task.attempt.status === "failed"
          ? (baseSynth.error ?? {
              message: task.attempt.error ?? "Antigravity turn failed",
              codexErrorInfo: null,
              additionalDetails: null,
              misalignment: null,
            })
          : null,
    };
    origins?.set(uniqueId, { attempt: `${task.attempt.attemptId}:steer:${task.steerOrder}` });
    const list = insertAfterOutIndex.get(anchor) ?? [];
    list.push(synthTurn);
    insertAfterOutIndex.set(anchor, list);
    mutated = true;
  }

  if (!mutated) return turns;
  if (insertAfterOutIndex.size === 0) return updatedTurns;

  const result: Turn[] = [];
  for (let outIndex = 0; outIndex < updatedTurns.length; outIndex += 1) {
    result.push(updatedTurns[outIndex]!);
    const extras = insertAfterOutIndex.get(outIndex);
    if (extras?.length) {
      result.push(...extras);
    }
  }
  return result;
}
