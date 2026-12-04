import { execFile } from "node:child_process";
import { open, readFile, stat } from "node:fs/promises";
import path from "node:path";
import { StringDecoder } from "node:string_decoder";
import { promisify } from "node:util";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import type { TurnStatus } from "@mimi/appserver-kit/protocol/codex/v2/TurnStatus.ts";
import type { UserInput } from "@mimi/appserver-kit/protocol/codex/v2/UserInput.ts";
import { normalizePromptForIdentity, PROMPT_PREVIEW_MAX_CHARS } from "../runtime/userInput.ts";
import { resolveAgyDataPaths, type AgySessionOrigin } from "./env.ts";
import { ProcessSnapshotCache, type SystemProcess } from "./processSnapshot.ts";
import { acpToolToThreadItem, stableToolItemId, type AcpToolState } from "./tools.ts";

const execFileAsync = promisify(execFile);

const SAFE_SESSION_ID = /^[A-Za-z0-9._-]+$/;
const EXTERNAL_BUSY_WINDOW_MS = 90_000;
const EXTERNAL_RUNNING_TOOL_WINDOW_MS = 10 * 60_000;
const POST_CANCEL_FLUSH_GRACE_MS = 5_000;
const MAX_MEDIA_BYTES = 4 * 1024 * 1024;
const TAIL_READ_BYTES = 64 * 1024;
const LARGE_TAIL_READ_BYTES = 256 * 1024;
export const PREVIEW_HEAD_CHUNK_BYTES = 16 * 1024;
export const PREVIEW_HEAD_MAX_BYTES = 256 * 1024;

interface TranscriptToolCall {
  id?: string;
  call_id?: string;
  name?: string;
  args?: Record<string, unknown>;
}

interface TranscriptMedia {
  mime_type?: string;
  uri?: string;
}

interface TranscriptStep {
  step_index?: number;
  source?: string;
  type?: string;
  status?: string;
  created_at?: string;
  content?: string;
  thinking?: string;
  tool_calls?: TranscriptToolCall[];
  media?: TranscriptMedia[];
}

export interface TranscriptActivityInfo {
  path: string;
  size: number;
  mtimeMs: number;
  externallyBusy: boolean;
  holderPid?: number | null;
}

export interface TranscriptTurnSnapshot {
  path: string;
  size: number;
  mtimeMs: number;
  userInputs: string[];
  userInputStepIndices?: Array<number | null>;
  lastStepIndex?: number | null;
  plannerResponseCount: number;
  stepCount: number;
}

export interface OwnTurnTranscriptWatermark {
  status: "completed" | "failed" | "interrupted";
  completedAtMs: number;
  /** 结束时观测到的 transcript 文件字节数；尚未落盘时为 0。 */
  size: number;
  /** 结束时观测到的 transcript mtime（毫秒）；尚未落盘时为 0。 */
  mtimeMs: number;
  /** 结束时最后一轮 USER_INPUT 的 step_index；缺失时为 null。 */
  lastUserStepIndex: number | null;
  /** 结束时整个 transcript 最后一条步骤的 step_index；缺失时为 null。 */
  lastStepIndex: number | null;
  /** 结束时本轮是否已确认落盘；false 表示刚中断时该轮 USER_INPUT 尚未刷盘。 */
  persistedAtSettlement?: boolean;
  /** 本轮用户提示词预览，仅用于在尚未落盘或 provisional 阶段核对是否仍属本轮。 */
  expectedPromptText?: string;
  /** 仅内存态：runPrompt 刚结束、afterInspection 尚未完成的毫秒级窗口内为 true，不落盘。 */
  provisional?: boolean;
  /** 仅内存态：provisional 阶段记录本轮启动前最后的 USER_INPUT step_index。 */
  beforeLastUserStepIndex?: number | null;
}

export interface NativeToolStepLifecycle {
  callStepOrder: number;
  callBatchSize: number;
  hadInFlightAtCall: boolean;
  endStepOrder: number | null;
}

export interface NativeTranscriptTurnMeta {
  userStepIndex?: number;
  userCreatedAtMs?: number;
}

const nativeTurnMetaMap = new WeakMap<Turn, NativeTranscriptTurnMeta>();
const nativeToolLifecycleMap = new WeakMap<ThreadItem, NativeToolStepLifecycle>();

export function getNativeTranscriptTurnMeta(turn: Turn): NativeTranscriptTurnMeta | undefined {
  return nativeTurnMetaMap.get(turn);
}

export function copyNativeTranscriptTurnMeta(from: Turn, to: Turn): void {
  const meta = nativeTurnMetaMap.get(from);
  if (meta) {
    nativeTurnMetaMap.set(to, meta);
  }
}

export function copyNativeToolStepLifecycle(from: ThreadItem, to: ThreadItem): void {
  const lifecycle = nativeToolLifecycleMap.get(from);
  if (lifecycle) {
    nativeToolLifecycleMap.set(to, lifecycle);
  }
}

/**
 * 基于原生 transcript 步骤证据判断一组工具项是否严格串行（无并发重叠，B15 round5）：
 * 仅当每个工具都来自单工具 PLANNER_RESPONSE、发起时无在途工具、且前一个工具在后一个发起前
 * 已收到终态 GENERIC 结果时返回 true。只有此时旧版按完成顺序记录的 toolMappings 才必然与
 * transcript 顺序一致，不会把逆序完成的旧并发工具错绑到彼此 ID。
 */
export function areNativeToolsProvablySerial(items: readonly ThreadItem[]): boolean {
  if (items.length < 2) return true;
  let prev: NativeToolStepLifecycle | undefined;
  for (const item of items) {
    const lifecycle = nativeToolLifecycleMap.get(item);
    if (!lifecycle) return false;
    if (lifecycle.callBatchSize !== 1 || lifecycle.hadInFlightAtCall) {
      return false;
    }
    if (prev) {
      if (prev.callStepOrder >= lifecycle.callStepOrder) return false;
      if (prev.endStepOrder === null || prev.endStepOrder >= lifecycle.callStepOrder) return false;
    }
    prev = lifecycle;
  }
  return true;
}

export type TranscriptSnapshotResult =
  | { kind: "present"; snapshot: TranscriptTurnSnapshot }
  | { kind: "missing" }
  | { kind: "error"; reason: string; error?: string };

export interface ExternalWriteBaseline {
  userInputCount: number;
  expectedPromptText: string;
  hasTranscript?: boolean;
  initialReadFailed?: boolean;
  approvalUserInputCount?: number;
  approvalPlannerResponseCount?: number;
}

export interface ExternalWriteDetection {
  detected: boolean;
  reason?: string;
}

function brainDirForOrigin(origin: AgySessionOrigin, env: NodeJS.ProcessEnv): string {
  const paths = resolveAgyDataPaths(env);
  const root = origin === "other" ? paths.otherAppDataRoot : paths.appDataRoot;
  return path.join(root, "brain");
}

function isNotExistError(error: unknown): boolean {
  const code = (error as { code?: unknown } | null)?.code;
  return code === "ENOENT" || code === "ENOTDIR";
}

type TranscriptPathLookupResult =
  | { kind: "present"; path: string }
  | { kind: "missing" }
  | { kind: "error"; reason: string; error?: string };

async function resolveTranscriptPathDetailed(
  sessionId: string,
  origin: AgySessionOrigin,
  env: NodeJS.ProcessEnv = process.env,
): Promise<TranscriptPathLookupResult> {
  if (!SAFE_SESSION_ID.test(sessionId)) {
    return { kind: "error", reason: "invalid_session_id" };
  }
  const logsDir = path.join(brainDirForOrigin(origin, env), sessionId, ".system_generated", "logs");
  for (const name of ["transcript_full.jsonl", "transcript.jsonl"]) {
    const candidate = path.join(logsDir, name);
    try {
      const info = await stat(candidate);
      if (!info.isFile()) {
        return { kind: "error", reason: "transcript_not_a_file" };
      }
      if (info.size > 0) return { kind: "present", path: candidate };
    } catch (error) {
      if (isNotExistError(error)) {
        continue;
      }
      return {
        kind: "error",
        reason: "transcript_stat_failed",
        error: error instanceof Error ? error.message : String(error),
      };
    }
  }
  return { kind: "missing" };
}

export async function resolveTranscriptPath(
  sessionId: string,
  origin: AgySessionOrigin,
  env: NodeJS.ProcessEnv = process.env,
): Promise<string | undefined> {
  const resolved = await resolveTranscriptPathDetailed(sessionId, origin, env);
  return resolved.kind === "present" ? resolved.path : undefined;
}

async function readTailSteps(filePath: string, fileSize: number, maxBytes = TAIL_READ_BYTES): Promise<TranscriptStep[]> {
  const handle = await open(filePath, "r");
  try {
    const start = Math.max(0, fileSize - maxBytes);
    const length = fileSize - start;
    const buffer = Buffer.alloc(length);
    await handle.read(buffer, 0, length, start);
    let text = buffer.toString("utf8");
    if (start > 0) {
      const firstNewline = text.indexOf("\n");
      if (firstNewline >= 0) text = text.slice(firstNewline + 1);
    }
    const steps: TranscriptStep[] = [];
    for (const rawLine of text.split("\n")) {
      const trimmed = rawLine.trim();
      if (!trimmed) continue;
      try {
        steps.push(JSON.parse(trimmed) as TranscriptStep);
      } catch {
        // 文件尾部可能正在追加写，忽略未写完的半行。
      }
    }
    return steps;
  } finally {
    await handle.close();
  }
}

function isStepIndicatingExternalActivity(step: TranscriptStep | undefined): boolean {
  if (!step) return false;
  const status = typeof step.status === "string" ? step.status.toUpperCase() : "";
  if (status === "RUNNING" || status === "IN_PROGRESS" || status === "PENDING") return true;
  if (step.type === "USER_INPUT" || step.type === "SYSTEM_MESSAGE") return true;
  if (step.type === "GENERIC") return true;
  if (step.type === "PLANNER_RESPONSE") {
    if (Array.isArray(step.tool_calls) && step.tool_calls.length > 0) return true;
    const hasReplyText = typeof step.content === "string" && step.content.trim().length > 0;
    return !hasReplyText;
  }
  return false;
}

/**
 * 分析最新一轮（最后一个 `USER_INPUT` 之后）的原生 transcript 步骤，判断是否存在未结束的外部持有状态（C11）：
 * 真实 `agy` 在长命令（例如 `sleep 55`）执行期间，会先追加 `GENERIC (RUNNING)`，随后在命令尚未退出时
 * 写一条中间 `PLANNER_RESPONSE (DONE, "Waiting for sleep 55 to finish.")`，直到命令退出才追加
 * `SYSTEM_MESSAGE` 与最终 `PLANNER_RESPONSE`。仅看最后一条 `PLANNER_RESPONSE` 会提前误判为空闲，
 * 必须结合尚未收到完成信号的 `RUNNING` 步骤共同判定。
 */
export function analyzeLatestTurnExternalBusy(steps: readonly TranscriptStep[]): {
  busy: boolean;
  hasUnresolvedRunningTool: boolean;
} {
  let lastUserIdx = -1;
  for (let i = steps.length - 1; i >= 0; i -= 1) {
    if (steps[i]?.type === "USER_INPUT") {
      lastUserIdx = i;
      break;
    }
  }
  const turnSteps = lastUserIdx >= 0 ? steps.slice(lastUserIdx) : steps;
  let runningToolActive = false;
  let toolCompletionSignaled = false;
  const unresolvedRunningStepIndices = new Set<number>();

  for (const step of turnSteps) {
    const status = typeof step.status === "string" ? step.status.toUpperCase() : "";
    const isTerminalStatus =
      status === "DONE"
      || status === "COMPLETED"
      || status === "ERROR"
      || status === "FAILED"
      || status === "CANCELLED"
      || status === "CANCELED"
      || status === "INTERRUPTED";

    if (status === "RUNNING" || status === "IN_PROGRESS" || status === "PENDING") {
      runningToolActive = true;
      toolCompletionSignaled = false;
      if (typeof step.step_index === "number") {
        unresolvedRunningStepIndices.add(step.step_index);
      }
      continue;
    }

    if (typeof step.step_index === "number" && unresolvedRunningStepIndices.has(step.step_index) && isTerminalStatus) {
      unresolvedRunningStepIndices.delete(step.step_index);
      if (unresolvedRunningStepIndices.size === 0) {
        runningToolActive = false;
      }
    }

    if (step.type === "SYSTEM_MESSAGE" && runningToolActive) {
      toolCompletionSignaled = true;
      continue;
    }

    if (
      step.type === "ERROR_MESSAGE"
      || status === "CANCELLED"
      || status === "CANCELED"
      || status === "INTERRUPTED"
    ) {
      runningToolActive = false;
      toolCompletionSignaled = false;
      unresolvedRunningStepIndices.clear();
      continue;
    }

    if (step.type === "PLANNER_RESPONSE") {
      const hasToolCalls = Array.isArray(step.tool_calls) && step.tool_calls.length > 0;
      const hasReplyText = typeof step.content === "string" && step.content.trim().length > 0;
      const isDone = status === "DONE" || status === "COMPLETED";
      if (hasToolCalls) {
        toolCompletionSignaled = false;
      } else if (isDone && hasReplyText && runningToolActive && toolCompletionSignaled) {
        runningToolActive = false;
        toolCompletionSignaled = false;
        unresolvedRunningStepIndices.clear();
      }
    }
  }

  if (runningToolActive) {
    return { busy: true, hasUnresolvedRunningTool: true };
  }
  const lastMeaningful = [...turnSteps].reverse().find((s) => s.type !== "CHECKPOINT");
  return {
    busy: isStepIndicatingExternalActivity(lastMeaningful),
    hasUnresolvedRunningTool: false,
  };
}

const processSnapshots = new ProcessSnapshotCache(scanSystemProcesses);

async function scanSystemProcesses(): Promise<SystemProcess[]> {
  const { stdout } = await execFileAsync("ps", ["-eo", "pid=,args="], { timeout: 1_000, maxBuffer: 2 * 1024 * 1024 });
  const lines: SystemProcess[] = [];
  for (const raw of stdout.split("\n")) {
    const trimmed = raw.trim();
    if (!trimmed) continue;
    const match = /^(\d+)\s+([\s\S]+)$/.exec(trimmed);
    if (!match) continue;
    const pid = Number(match[1]);
    if (Number.isInteger(pid) && pid > 0) {
      lines.push({ pid, args: match[2]! });
    }
  }
  return lines;
}

export async function findExternalAgyHolderPid(
  sessionId: string,
  ownPids: ReadonlySet<number> = new Set(),
  options?: { bypassCache?: boolean },
): Promise<number | null> {
  if (process.platform === "win32" || !SAFE_SESSION_ID.test(sessionId) || sessionId.length < 4) return null;
  const procs = await processSnapshots.read(options?.bypassCache);
  for (const proc of procs) {
    if (proc.pid === process.pid || ownPids.has(proc.pid)) continue;
    if (!proc.args.includes(sessionId)) continue;
    if (
      proc.args.includes(`--conversation ${sessionId}`)
      || proc.args.includes(`--conversation=${sessionId}`)
      || /\bagy\b/.test(proc.args)
    ) {
      return proc.pid;
    }
  }
  return null;
}

export interface InspectExternalActivityOptions {
  nowMs?: number;
  ownPids?: ReadonlySet<number>;
  /** 写路径与回合预留前绕过 300ms 进程快照缓存，实时复核当前外部持有者（C11 round5）。 */
  bypassProcessCache?: boolean;
  /** 本适配器刚主动结束（中断/失败/完成）该会话回合时的 transcript 水印，用于避免把自身残留尾步误判为电脑端运行。 */
  ownSettledWatermark?: OwnTurnTranscriptWatermark;
  findExternalHolderPid?: (
    sessionId: string,
    ownPids: ReadonlySet<number>,
    options?: { bypassCache?: boolean },
  ) => Promise<number | null>;
}

function promptsRoughlyMatch(observed: string, expectedRaw: string | undefined): boolean {
  const expected = normalizePromptCompare(expectedRaw ?? "");
  if (!expected || !observed) return false;
  return observed === expected || observed.includes(expected) || expected.includes(observed);
}

function extractTailWatermarkMeta(steps: readonly TranscriptStep[]): {
  lastUserIdx: number;
  lastUserStepIndex: number | null;
  lastUserPrompt: string;
  lastStepIndex: number | null;
  userInputCountInTail: number;
  hasPlannerResponse: boolean;
} {
  let lastUserIdx = -1;
  let lastUserStepIndex: number | null = null;
  let lastUserPrompt = "";
  let lastStepIndex: number | null = null;
  let userInputCountInTail = 0;
  let hasPlannerResponse = false;
  for (let i = 0; i < steps.length; i += 1) {
    const step = steps[i]!;
    if (typeof step.step_index === "number") {
      lastStepIndex = step.step_index;
    }
    if (step.type === "USER_INPUT") {
      lastUserIdx = i;
      userInputCountInTail += 1;
      lastUserStepIndex = typeof step.step_index === "number" ? step.step_index : null;
      lastUserPrompt = normalizePromptCompare(formatTranscriptUserText(step.content ?? ""));
    } else if (step.type === "PLANNER_RESPONSE") {
      hasPlannerResponse = true;
    }
  }
  return { lastUserIdx, lastUserStepIndex, lastUserPrompt, lastStepIndex, userInputCountInTail, hasPlannerResponse };
}

function isSuppressedByOwnTurnWatermark(
  watermark: OwnTurnTranscriptWatermark,
  info: { size: number; mtimeMs: number },
  tailSteps: readonly TranscriptStep[],
): boolean {
  const meta = extractTailWatermarkMeta(tailSteps);

  if (watermark.provisional) {
    if (info.mtimeMs > watermark.completedAtMs + POST_CANCEL_FLUSH_GRACE_MS) {
      return false;
    }
    if (meta.lastUserIdx < 0) {
      return true;
    }
    if (
      watermark.beforeLastUserStepIndex !== undefined
      && watermark.beforeLastUserStepIndex !== null
      && meta.lastUserStepIndex === watermark.beforeLastUserStepIndex
    ) {
      return true;
    }
    if (watermark.expectedPromptText) {
      return promptsRoughlyMatch(meta.lastUserPrompt, watermark.expectedPromptText);
    }
    return true;
  }

  // Case 1: 自本机回合结束以来 transcript 没有任何新字节/新步骤写入。
  if (watermark.size > 0 && info.size <= watermark.size) {
    if (
      watermark.lastUserStepIndex !== null
      && meta.lastUserStepIndex !== null
      && meta.lastUserStepIndex !== watermark.lastUserStepIndex
    ) {
      return false;
    }
    if (
      watermark.lastStepIndex !== null
      && meta.lastStepIndex !== null
      && meta.lastStepIndex !== watermark.lastStepIndex
    ) {
      return false;
    }
    return true;
  }

  // Case 2: 本机中断/失败后极短窗口内（<= 5s），agy acp 异步刷出本轮残留尾步（不含新 PLANNER_RESPONSE 或外部 USER_INPUT）。
  if (
    (watermark.status === "interrupted" || watermark.status === "failed")
    && info.mtimeMs <= watermark.completedAtMs + POST_CANCEL_FLUSH_GRACE_MS
  ) {
    // 2a: 中断/失败时 transcript 尚未创建，随后仅落盘本轮自身 USER_INPUT。
    if (watermark.size === 0) {
      return (
        meta.userInputCountInTail === 1
        && !meta.hasPlannerResponse
        && promptsRoughlyMatch(meta.lastUserPrompt, watermark.expectedPromptText)
      );
    }

    if (watermark.lastStepIndex === null || meta.lastStepIndex === null) {
      return false;
    }
    const appendedSteps = tailSteps.filter(
      (step) => typeof step.step_index === "number" && step.step_index > watermark.lastStepIndex!,
    );
    if (appendedSteps.some((step) => step.type === "PLANNER_RESPONSE")) {
      return false;
    }

    // 2b: 中断/失败时本轮 USER_INPUT 尚未落盘，随后延迟补写了一条匹配的 USER_INPUT（无 PLANNER_RESPONSE）。
    if (watermark.persistedAtSettlement === false) {
      const appendedUserInputs = appendedSteps.filter((step) => step.type === "USER_INPUT");
      if (appendedUserInputs.length === 1) {
        const prompt = normalizePromptCompare(formatTranscriptUserText(appendedUserInputs[0]?.content ?? ""));
        return promptsRoughlyMatch(prompt, watermark.expectedPromptText);
      }
      if (appendedUserInputs.length > 1) {
        return false;
      }
    }

    if (appendedSteps.some((step) => step.type === "USER_INPUT")) {
      return false;
    }
    if (meta.lastUserStepIndex !== null) {
      if (watermark.lastUserStepIndex !== null) {
        return meta.lastUserStepIndex === watermark.lastUserStepIndex;
      }
      return promptsRoughlyMatch(meta.lastUserPrompt, watermark.expectedPromptText);
    }
    // 超长单回合尾部未包含 USER_INPUT 时，仅当能完整看到 watermark.lastStepIndex 之后的追加步骤才放行。
    return tailSteps.some((step) => step.step_index === watermark.lastStepIndex);
  }

  return false;
}

export async function inspectTranscriptActivity(
  sessionId: string,
  origin: AgySessionOrigin,
  env: NodeJS.ProcessEnv = process.env,
  nowMsOrOptions: number | InspectExternalActivityOptions = Date.now(),
): Promise<TranscriptActivityInfo | undefined> {
  const opts: InspectExternalActivityOptions =
    typeof nowMsOrOptions === "number" ? { nowMs: nowMsOrOptions } : nowMsOrOptions;
  const nowMs = opts.nowMs ?? Date.now();
  const ownPids = opts.ownPids ?? new Set<number>();
  const pidFinder = opts.findExternalHolderPid ?? findExternalAgyHolderPid;
  const holderPid = await pidFinder(sessionId, ownPids, {
    ...(opts.bypassProcessCache ? { bypassCache: true } : {}),
  }).catch(() => null);

  const filePath = await resolveTranscriptPath(sessionId, origin, env);
  if (!filePath) {
    if (holderPid !== null) {
      return {
        path: "",
        size: 0,
        mtimeMs: nowMs,
        externallyBusy: true,
        holderPid,
      };
    }
    return undefined;
  }
  try {
    const info = await stat(filePath);
    let externallyBusy = holderPid !== null;
    if (!externallyBusy && nowMs - info.mtimeMs <= EXTERNAL_RUNNING_TOOL_WINDOW_MS) {
      let tailSteps = await readTailSteps(filePath, info.size, TAIL_READ_BYTES);
      if (info.size > TAIL_READ_BYTES && !tailSteps.some((step) => step.type === "USER_INPUT")) {
        tailSteps = await readTailSteps(filePath, info.size, LARGE_TAIL_READ_BYTES);
      }
      const analysis = analyzeLatestTurnExternalBusy(tailSteps);
      const ageMs = nowMs - info.mtimeMs;
      if (analysis.hasUnresolvedRunningTool) {
        externallyBusy = ageMs <= EXTERNAL_RUNNING_TOOL_WINDOW_MS;
      } else {
        externallyBusy = analysis.busy && ageMs <= EXTERNAL_BUSY_WINDOW_MS;
      }
      if (externallyBusy && opts.ownSettledWatermark && isSuppressedByOwnTurnWatermark(opts.ownSettledWatermark, info, tailSteps)) {
        externallyBusy = false;
      }
    }
    return {
      path: filePath,
      size: info.size,
      mtimeMs: info.mtimeMs,
      externallyBusy,
      ...(holderPid !== null ? { holderPid } : {}),
    };
  } catch {
    if (holderPid !== null) {
      return {
        path: filePath,
        size: 0,
        mtimeMs: nowMs,
        externallyBusy: true,
        holderPid,
      };
    }
    return undefined;
  }
}

function normalizePromptCompare(text: string): string {
  return text.replace(/\s+/g, " ").trim();
}

export async function snapshotTranscriptStateDetailed(
  sessionId: string,
  origin: AgySessionOrigin,
  env: NodeJS.ProcessEnv = process.env,
): Promise<TranscriptSnapshotResult> {
  const resolved = await resolveTranscriptPathDetailed(sessionId, origin, env);
  if (resolved.kind !== "present") {
    return resolved;
  }
  const filePath = resolved.path;
  try {
    const [info, raw] = await Promise.all([stat(filePath), readFile(filePath, "utf8")]);
    if (!info.isFile()) {
      return { kind: "error", reason: "transcript_not_a_file" };
    }
    const userInputs: string[] = [];
    const userInputStepIndices: Array<number | null> = [];
    let lastStepIndex: number | null = null;
    let plannerResponseCount = 0;
    let stepCount = 0;
    for (const line of raw.split("\n")) {
      const trimmed = line.trim();
      if (!trimmed) continue;
      let parsed: unknown;
      try {
        parsed = JSON.parse(trimmed);
      } catch (error) {
        return {
          kind: "error",
          reason: "malformed_transcript",
          error: error instanceof Error ? error.message : String(error),
        };
      }
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
        return { kind: "error", reason: "malformed_transcript" };
      }
      const step = parsed as TranscriptStep;
      stepCount += 1;
      if (typeof step.step_index === "number") {
        lastStepIndex = step.step_index;
      }
      if (step.type === "USER_INPUT") {
        userInputs.push(normalizePromptCompare(formatTranscriptUserText(step.content ?? "")));
        userInputStepIndices.push(typeof step.step_index === "number" ? step.step_index : null);
      } else if (step.type === "PLANNER_RESPONSE") {
        plannerResponseCount += 1;
      }
    }
    return {
      kind: "present",
      snapshot: {
        path: filePath,
        size: info.size,
        mtimeMs: info.mtimeMs,
        userInputs,
        userInputStepIndices,
        lastStepIndex,
        plannerResponseCount,
        stepCount,
      },
    };
  } catch (error) {
    if (isNotExistError(error)) {
      return { kind: "missing" };
    }
    return {
      kind: "error",
      reason: "transcript_read_failed",
      error: error instanceof Error ? error.message : String(error),
    };
  }
}

export async function snapshotTranscriptState(
  sessionId: string,
  origin: AgySessionOrigin,
  env: NodeJS.ProcessEnv = process.env,
): Promise<TranscriptTurnSnapshot | undefined> {
  const result = await snapshotTranscriptStateDetailed(sessionId, origin, env);
  return result.kind === "present" ? result.snapshot : undefined;
}

export function detectExternalConcurrentWrite(
  baseline: ExternalWriteBaseline,
  current: TranscriptTurnSnapshot | undefined,
): ExternalWriteDetection {
  if (!current) return { detected: false };
  const newUserInputs = current.userInputs.slice(baseline.userInputCount);
  if (newUserInputs.length > 1) {
    return { detected: true, reason: "multiple_user_inputs_during_active_turn" };
  }
  const expected = normalizePromptCompare(baseline.expectedPromptText);
  if (newUserInputs.length === 1 && expected) {
    const observed = newUserInputs[0] ?? "";
    if (observed && observed !== expected && !observed.includes(expected) && !expected.includes(observed)) {
      return { detected: true, reason: "mismatched_user_input_during_active_turn" };
    }
  }
  if (
    baseline.approvalUserInputCount !== undefined
    && current.userInputs.length > baseline.approvalUserInputCount
  ) {
    return { detected: true, reason: "external_user_input_during_pending_approval" };
  }
  return { detected: false };
}

interface ParsedMention {
  label: string;
  kind: string;
  body: string;
}

function parseMentionBlocks(metadata: string): ParsedMention[] {
  const marker = "The user has mentioned some items in the form @[ITEM].";
  const markerIndex = metadata.indexOf(marker);
  if (markerIndex < 0) return [];
  const afterMarker = metadata.slice(markerIndex);
  const firstBreak = afterMarker.indexOf("\n\n");
  if (firstBreak < 0) return [];
  const section = afterMarker.slice(firstBreak + 2).trim();
  if (!section) return [];

  const headerRegex = /^@\[([^\]]+)\]\s+is\s+a\s+\[([^\]]+)\]:\s*$/gm;
  const matches: Array<{ index: number; end: number; label: string; kind: string }> = [];
  let match: RegExpExecArray | null;
  while ((match = headerRegex.exec(section)) !== null) {
    matches.push({
      index: match.index,
      end: match.index + match[0].length,
      label: match[1]!.trim(),
      kind: match[2]!.trim(),
    });
  }
  const results: ParsedMention[] = [];
  for (let i = 0; i < matches.length; i += 1) {
    const current = matches[i]!;
    const nextStart = i + 1 < matches.length ? matches[i + 1]!.index : section.length;
    const rawBody = section.slice(current.end, nextStart).trim();
    const cleanedBody = rawBody
      .replace(/\nThe user has uploaded \d+ image\(s\):[\s\S]*$/i, "")
      .replace(/\nYou can embed this image[\s\S]*$/i, "")
      .trim();
    if (cleanedBody) {
      results.push({ label: current.label, kind: current.kind, body: cleanedBody });
    }
  }
  return results;
}

/**
 * 提取 `<USER_REQUEST>` 正文并把 `<ADDITIONAL_METADATA>` 中的 `@[Quote]` / `@[ITEM]` 引用展开为
 * Markdown 引用块，确保桌面端引用内容在 Mimi 中完整可见。
 */
export function formatTranscriptUserText(rawContent: string): string {
  const reqMatch = /<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/i.exec(rawContent);
  let body = (reqMatch ? reqMatch[1]! : rawContent).trim();
  const metaMatch = /<ADDITIONAL_METADATA>\s*([\s\S]*?)\s*<\/ADDITIONAL_METADATA>/i.exec(rawContent);
  const mentions = metaMatch ? parseMentionBlocks(metaMatch[1]!) : [];
  if (mentions.length === 0) return body;

  const quoteBlocks: string[] = [];
  for (const mention of mentions) {
    const token = `@[${mention.label}]`;
    const isQuote = mention.label.toLowerCase() === "quote" || mention.kind.toLowerCase() === "text block";
    const lines = mention.body.split("\n").map((line) => `> ${line}`);
    if (isQuote) {
      quoteBlocks.push(lines.join("\n"));
      if (body.startsWith(token)) {
        body = body.slice(token.length).trim();
      }
    } else {
      quoteBlocks.push([`> **${mention.label}** (${mention.kind})`, ...lines].join("\n"));
    }
  }
  if (quoteBlocks.length === 0) return body;
  return body ? `${quoteBlocks.join("\n\n")}\n\n${body}` : quoteBlocks.join("\n\n");
}

type MetadataTagName = "ADDITIONAL_METADATA" | "USER_SETTINGS_CHANGE";
type PreviewTagName = MetadataTagName | "USER_REQUEST";

const LEADING_USER_REQUEST_OPEN = /^\s*<USER_REQUEST(?:\s[^>]*)?>/i;
const LEADING_META_OPEN = /^\s*<(ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)(?:\s[^>]*)?>/i;
const MAX_TRAILING_META_BLOCKS = 16;

function findAllPreviewClosingTags(
  text: string,
  tagName: PreviewTagName,
  fromIndex: number,
): Array<{ start: number; end: number }> {
  const closeRegex = new RegExp(`</${tagName}\\s*>`, "gi");
  closeRegex.lastIndex = fromIndex;
  const matches: Array<{ start: number; end: number }> = [];
  let match: RegExpExecArray | null;
  while ((match = closeRegex.exec(text)) !== null) {
    matches.push({ start: match.index, end: match.index + match[0].length });
  }
  return matches;
}

type TrailingMetadataResult =
  | { readonly ok: true; readonly metadataSections: string[]; readonly allClosed: boolean }
  | { readonly ok: false };

/**
 * 解析必须完全由 0 个或多个尾部原生元数据块（`<ADDITIONAL_METADATA>` / `<USER_SETTINGS_CHANGE>`）构成的后缀：
 * - 优先从最后一个候选闭合标签往前匹配，只有位于末尾（允许尾随空白）或衔接闭合后续元数据块的闭合标签才算块结束，
 *   避免附件正文中的字面量 `</ADDITIONAL_METADATA>` 提前截断元数据块；
 * - 若不存在完整闭合到末尾的候选，则把当前元数据块视为未闭合块直达结尾。
 */
function parseTrailingMetadataSequence(
  text: string,
  startIndex: number,
  memo: Map<number, TrailingMetadataResult>,
  depth = 0,
): TrailingMetadataResult {
  const cached = memo.get(startIndex);
  if (cached) return cached;
  if (depth > MAX_TRAILING_META_BLOCKS) {
    return { ok: false };
  }

  const slice = text.slice(startIndex);
  if (slice.trim().length === 0) {
    const empty: TrailingMetadataResult = { ok: true, metadataSections: [], allClosed: true };
    memo.set(startIndex, empty);
    return empty;
  }

  const openMatch = LEADING_META_OPEN.exec(slice);
  if (!openMatch) {
    const failed: TrailingMetadataResult = { ok: false };
    memo.set(startIndex, failed);
    return failed;
  }

  const tagName = openMatch[1]!.toUpperCase() as MetadataTagName;
  const openEnd = startIndex + openMatch[0].length;
  const closings = findAllPreviewClosingTags(text, tagName, openEnd);

  for (let i = closings.length - 1; i >= 0; i -= 1) {
    const closing = closings[i]!;
    const tail = parseTrailingMetadataSequence(text, closing.end, memo, depth + 1);
    if (tail.ok && tail.allClosed) {
      const metadataSections =
        tagName === "ADDITIONAL_METADATA"
          ? [text.slice(openEnd, closing.start), ...tail.metadataSections]
          : [...tail.metadataSections];
      const result: TrailingMetadataResult = { ok: true, metadataSections, allClosed: true };
      memo.set(startIndex, result);
      return result;
    }
  }

  if (tagName === "USER_SETTINGS_CHANGE") {
    for (let i = closings.length - 1; i >= 0; i -= 1) {
      const closing = closings[i]!;
      const tail = parseTrailingMetadataSequence(text, closing.end, memo, depth + 1);
      if (tail.ok) {
        const result: TrailingMetadataResult = {
          ok: true,
          metadataSections: [...tail.metadataSections],
          allClosed: false,
        };
        memo.set(startIndex, result);
        return result;
      }
    }
  }

  const unclosed: TrailingMetadataResult = {
    ok: true,
    metadataSections: tagName === "ADDITIONAL_METADATA" ? [text.slice(openEnd)] : [],
    allClosed: false,
  };
  memo.set(startIndex, unclosed);
  return unclosed;
}

interface MarkdownCodeFence {
  readonly char: "`" | "~";
  readonly length: number;
}

const CODE_FENCE_OPEN_RE = /^[ \t]*(`{3,}|~{3,})(.*)$/;
const CODE_FENCE_CLOSE_RE = /^[ \t]*(`{3,}|~{3,})[ \t]*$/;

function matchCodeFenceOpen(line: string): MarkdownCodeFence | null {
  const match = CODE_FENCE_OPEN_RE.exec(line);
  if (!match) return null;
  const marker = match[1]!;
  const char = marker[0] as "`" | "~";
  const info = match[2] ?? "";
  // 反引号围栏的 info string 不能包含反引号，避免把单行内联代码（如 ```code```）误判为开启围栏。
  if (char === "`" && info.includes("`")) {
    return null;
  }
  return { char, length: marker.length };
}

function isCodeFenceClose(line: string, activeFence: MarkdownCodeFence): boolean {
  const match = CODE_FENCE_CLOSE_RE.exec(line);
  if (!match) return false;
  const marker = match[1]!;
  return marker[0] === activeFence.char && marker.length >= activeFence.length;
}

function findTrailingMetadataStartInUnwrapped(rawContent: string): {
  start: number;
  metadataSections: string[];
} | null {
  const openRegex = /<(ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)(?:\s[^>]*)?>/gi;
  const memo = new Map<number, TrailingMetadataResult>();
  let activeFence: MarkdownCodeFence | null = null;
  let lineStart = 0;

  while (lineStart <= rawContent.length) {
    const nextNewline = rawContent.indexOf("\n", lineStart);
    const lineEndWithCr = nextNewline >= 0 ? nextNewline : rawContent.length;
    const lineEnd =
      lineEndWithCr > lineStart && rawContent[lineEndWithCr - 1] === "\r"
        ? lineEndWithCr - 1
        : lineEndWithCr;
    const line = rawContent.slice(lineStart, lineEnd);

    if (activeFence) {
      if (isCodeFenceClose(line, activeFence)) {
        activeFence = null;
      }
    } else {
      const openedFence = matchCodeFenceOpen(line);
      if (openedFence) {
        activeFence = openedFence;
      } else {
        openRegex.lastIndex = 0;
        let match: RegExpExecArray | null;
        while ((match = openRegex.exec(line)) !== null) {
          const start = lineStart + match.index;
          const openEnd = start + match[0].length;
          const atLineStart = lineStart > 0 && line.slice(0, match.index).trim().length === 0;
          const followedByNewline =
            rawContent[openEnd] === "\n" || (rawContent[openEnd] === "\r" && rawContent[openEnd + 1] === "\n");

          if (atLineStart) {
            const parsed = parseTrailingMetadataSequence(rawContent, start, memo);
            if (parsed.ok) {
              return { start, metadataSections: parsed.metadataSections };
            }
            continue;
          }

          if (followedByNewline) {
            const parsed = parseTrailingMetadataSequence(rawContent, start, memo);
            if (parsed.ok && parsed.allClosed) {
              return { start, metadataSections: parsed.metadataSections };
            }
          }
        }
      }
    }

    if (nextNewline < 0) break;
    lineStart = nextNewline + 1;
  }
  return null;
}

type LeadingMetadataBeforeRequestResult =
  | {
      readonly ok: true;
      readonly body: string;
      readonly metadataSections: string[];
    }
  | { readonly ok: false };

function extractWrappedUserRequestBody(
  rawContent: string,
  startIndex: number,
  trailingMemo: Map<number, TrailingMetadataResult>,
): { body: string; metadataSections: string[] } | null {
  const leadingReq = LEADING_USER_REQUEST_OPEN.exec(rawContent.slice(startIndex));
  if (!leadingReq) return null;
  const openEnd = startIndex + leadingReq[0].length;
  const closings = findAllPreviewClosingTags(rawContent, "USER_REQUEST", openEnd);
  for (const closing of closings) {
    const trailing = parseTrailingMetadataSequence(rawContent, closing.end, trailingMemo);
    if (!trailing.ok) continue;
    return {
      body: rawContent.slice(openEnd, closing.start).trim(),
      metadataSections: trailing.metadataSections,
    };
  }
  return null;
}

/**
 * 解析 1 个或多个完整闭合的前置原生元数据块，且其后必须紧跟（允许空白）可完整解析到结尾的顶层 `<USER_REQUEST>`：
 * - 从最后一个候选闭合标签往前匹配，只有闭合后紧跟下一前置元数据块或顶层 `<USER_REQUEST>`（并合法闭合至末尾）的标签才算块结束，
 *   避免前置元数据内部的字面量闭合标签或 `<USER_REQUEST>` 示例提前截断。
 */
function parseLeadingMetadataBeforeUserRequest(
  rawContent: string,
  startIndex: number,
  leadingMemo: Map<number, LeadingMetadataBeforeRequestResult>,
  trailingMemo: Map<number, TrailingMetadataResult>,
  depth = 0,
): LeadingMetadataBeforeRequestResult {
  const cached = leadingMemo.get(startIndex);
  if (cached) return cached;
  if (depth > MAX_TRAILING_META_BLOCKS) {
    return { ok: false };
  }

  const slice = rawContent.slice(startIndex);
  const openMatch = LEADING_META_OPEN.exec(slice);
  if (!openMatch) {
    const failed: LeadingMetadataBeforeRequestResult = { ok: false };
    leadingMemo.set(startIndex, failed);
    return failed;
  }

  const tagName = openMatch[1]!.toUpperCase() as MetadataTagName;
  const openEnd = startIndex + openMatch[0].length;
  const closings = findAllPreviewClosingTags(rawContent, tagName, openEnd);

  for (let i = closings.length - 1; i >= 0; i -= 1) {
    const closing = closings[i]!;
    const wrapped = extractWrappedUserRequestBody(rawContent, closing.end, trailingMemo);
    if (wrapped) {
      const metadataSections =
        tagName === "ADDITIONAL_METADATA"
          ? [rawContent.slice(openEnd, closing.start), ...wrapped.metadataSections]
          : [...wrapped.metadataSections];
      const result: LeadingMetadataBeforeRequestResult = {
        ok: true,
        body: wrapped.body,
        metadataSections,
      };
      leadingMemo.set(startIndex, result);
      return result;
    }

    const nextMeta = parseLeadingMetadataBeforeUserRequest(
      rawContent,
      closing.end,
      leadingMemo,
      trailingMemo,
      depth + 1,
    );
    if (nextMeta.ok) {
      const metadataSections =
        tagName === "ADDITIONAL_METADATA"
          ? [rawContent.slice(openEnd, closing.start), ...nextMeta.metadataSections]
          : [...nextMeta.metadataSections];
      const result: LeadingMetadataBeforeRequestResult = {
        ok: true,
        body: nextMeta.body,
        metadataSections,
      };
      leadingMemo.set(startIndex, result);
      return result;
    }
  }

  const failed: LeadingMetadataBeforeRequestResult = { ok: false };
  leadingMemo.set(startIndex, failed);
  return failed;
}

function stripLeadingQuotePlaceholders(body: string, metadataSections: readonly string[]): string {
  let result = body;
  for (const section of metadataSections) {
    const mentions = parseMentionBlocks(section);
    for (const mention of mentions) {
      const isQuote = mention.label.toLowerCase() === "quote" || mention.kind.toLowerCase() === "text block";
      if (!isQuote) continue;
      const token = `@[${mention.label}]`;
      if (result.startsWith(token)) {
        result = result.slice(token.length).trim();
      }
    }
  }
  return result;
}

/**
 * 仅提取用户自身编写的正文用于会话列表预览：
 * - 只有以（允许前导空白）`<USER_REQUEST>` 开头，或以 1 个及以上完整闭合前置元数据块紧跟顶层 `<USER_REQUEST>` 时，
 *   才视为顶层请求包装，匹配后续仅剩合法尾部元数据块（或空白）的闭合标签；结构不明确返回空串回退标题；
 * - 其余以 `<ADDITIONAL_METADATA>` / `<USER_SETTINGS_CHANGE>` 开头（未闭合或后续非顶层 `<USER_REQUEST>`）视作纯元数据记录，返回空串；
 * - 其余情况视为无包装正文，不在正文中间搜索 `<USER_REQUEST>`，跟踪 Markdown 代码围栏跳过围栏内字面标签，
 *   剥离围栏外尾部元数据块后同样移除元数据确认的前导引用占位符。
 * 保持 `formatTranscriptUserText` 在历史/回合展示中的既有引用展开行为不变。
 */
export function extractTranscriptUserPreviewText(rawContent: string): string {
  const trailingMemo = new Map<number, TrailingMetadataResult>();
  if (LEADING_USER_REQUEST_OPEN.test(rawContent)) {
    const wrapped = extractWrappedUserRequestBody(rawContent, 0, trailingMemo);
    if (!wrapped || !wrapped.body) return "";
    return stripLeadingQuotePlaceholders(wrapped.body, wrapped.metadataSections);
  }

  if (LEADING_META_OPEN.test(rawContent)) {
    const leadingMemo = new Map<number, LeadingMetadataBeforeRequestResult>();
    const afterLeadingMeta = parseLeadingMetadataBeforeUserRequest(rawContent, 0, leadingMemo, trailingMemo);
    if (!afterLeadingMeta.ok || !afterLeadingMeta.body) return "";
    return stripLeadingQuotePlaceholders(afterLeadingMeta.body, afterLeadingMeta.metadataSections);
  }

  const trailingMeta = findTrailingMetadataStartInUnwrapped(rawContent);
  const body = (trailingMeta ? rawContent.slice(0, trailingMeta.start) : rawContent).trim();
  if (!body) return "";
  return trailingMeta ? stripLeadingQuotePlaceholders(body, trailingMeta.metadataSections) : body;
}

export type TranscriptFirstUserPreviewResult =
  | { readonly kind: "found"; readonly preview: string }
  | { readonly kind: "empty" }
  | { readonly kind: "missing" }
  | { readonly kind: "error"; readonly error: string };

function extractUserPreviewFromLine(rawLine: string): string | null {
  const trimmed = rawLine.trim();
  if (!trimmed) return null;
  let parsed: unknown;
  try {
    parsed = JSON.parse(trimmed);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return null;
  }
  const step = parsed as TranscriptStep;
  if (step.type !== "USER_INPUT" || typeof step.content !== "string") {
    return null;
  }
  const normalized = normalizePromptForIdentity(extractTranscriptUserPreviewText(step.content));
  if (!normalized) return null;
  if (normalized.length <= PROMPT_PREVIEW_MAX_CHARS) return normalized;
  const cut = normalized.slice(0, PROMPT_PREVIEW_MAX_CHARS);
  const lastCode = cut.charCodeAt(cut.length - 1);
  return lastCode >= 0xd800 && lastCode <= 0xdbff ? cut.slice(0, -1) : cut;
}

/**
 * 以有界分块方式仅读取原生 transcript 头部，提取最早的一条非空用户正文 `USER_INPUT` 作为列表预览。
 * 返回可判别结果以区分「找到正文 / 确认无正文 / 文件不存在」与「读取过程 I/O 出错」。
 */
export async function readTranscriptFirstUserPreview(
  transcriptPath: string,
  options?: { maxBytes?: number; chunkBytes?: number; openFile?: typeof open },
): Promise<TranscriptFirstUserPreviewResult> {
  const maxBytes = Math.max(1, options?.maxBytes ?? PREVIEW_HEAD_MAX_BYTES);
  const chunkBytes = Math.max(1, Math.min(options?.chunkBytes ?? PREVIEW_HEAD_CHUNK_BYTES, maxBytes));
  const openFile = options?.openFile ?? open;
  let handle: Awaited<ReturnType<typeof open>> | undefined;
  try {
    handle = await openFile(transcriptPath, "r");
    const info = await handle.stat();
    if (!info.isFile() || info.size <= 0) {
      return { kind: "empty" };
    }
    const buffer = Buffer.allocUnsafe(chunkBytes);
    const decoder = new StringDecoder("utf8");
    let totalRead = 0;
    let remainder = "";
    let reachedEof = false;

    while (totalRead < maxBytes) {
      const toRead = Math.min(chunkBytes, maxBytes - totalRead);
      const { bytesRead } = await handle.read(buffer, 0, toRead, totalRead);
      if (bytesRead <= 0) {
        reachedEof = true;
        break;
      }
      totalRead += bytesRead;
      remainder += decoder.write(buffer.subarray(0, bytesRead));

      let lineStart = 0;
      let newlineIdx = remainder.indexOf("\n", lineStart);
      while (newlineIdx >= 0) {
        const line = remainder.slice(lineStart, newlineIdx);
        lineStart = newlineIdx + 1;
        const preview = extractUserPreviewFromLine(line);
        if (preview) {
          return { kind: "found", preview };
        }
        newlineIdx = remainder.indexOf("\n", lineStart);
      }
      if (lineStart > 0) {
        remainder = remainder.slice(lineStart);
      }
    }

    const tail = remainder + decoder.end();
    if (tail && (reachedEof || totalRead >= maxBytes)) {
      const preview = extractUserPreviewFromLine(tail);
      if (preview) {
        return { kind: "found", preview };
      }
    }
    return { kind: "empty" };
  } catch (error) {
    if (isNotExistError(error)) {
      return { kind: "missing" };
    }
    if ((error as { code?: unknown } | null)?.code === "EISDIR") {
      return { kind: "empty" };
    }
    return {
      kind: "error",
      error: error instanceof Error ? error.message : String(error),
    };
  } finally {
    await handle?.close().catch(() => {});
  }
}

function inferImageMime(uri: string, declared?: string): string {
  const lower = uri.toLowerCase();
  if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
  if (lower.endsWith(".webp")) return "image/webp";
  if (lower.endsWith(".gif")) return "image/gif";
  if (lower.endsWith(".png")) return "image/png";
  return declared && declared.startsWith("image/") ? declared : "image/png";
}

async function loadMediaInputs(mediaList: readonly TranscriptMedia[] | undefined): Promise<UserInput[]> {
  if (!mediaList || mediaList.length === 0) return [];
  const out: UserInput[] = [];
  for (const entry of mediaList) {
    const uri = entry.uri?.trim();
    if (!uri) continue;
    try {
      const info = await stat(uri);
      if (!info.isFile() || info.size <= 0 || info.size > MAX_MEDIA_BYTES) continue;
      const bytes = await readFile(uri);
      const mime = inferImageMime(uri, entry.mime_type);
      out.push({ type: "image", url: `data:${mime};base64,${bytes.toString("base64")}` });
    } catch {
      // 附件已被清理或不可读时跳过，不阻塞整段历史加载。
    }
  }
  return out;
}

function decodeToolArgs(rawArgs: Record<string, unknown> | undefined): Record<string, unknown> {
  if (!rawArgs) return {};
  const decoded: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(rawArgs)) {
    if (typeof value === "string") {
      try {
        decoded[key] = JSON.parse(value);
        continue;
      } catch {
        // 保留原始字符串。
      }
    }
    decoded[key] = value;
  }
  return decoded;
}

function toolKindForName(name: string): string {
  const lower = name.toLowerCase();
  if (lower === "run_command" || lower === "command_status" || lower === "send_command_input") return "execute";
  if (lower === "edit_file" || lower === "write_file" || lower === "replace_file_content" || lower === "multi_replace_file_content") {
    return "edit";
  }
  if (lower === "read_file" || lower === "view_file" || lower === "view_file_outline" || lower === "view_code_item") {
    return "read";
  }
  if (lower === "search_web" || lower === "grep_search" || lower === "find_by_name") return "search";
  return "other";
}

function toolTitleForCall(name: string, args: Record<string, unknown>): string {
  const summary = typeof args.toolSummary === "string" ? args.toolSummary.trim() : "";
  if (summary) return summary;
  const targetPath = [args.Path, args.TargetFile, args.path, args.file_path].find(
    (v): v is string => typeof v === "string" && v.trim().length > 0,
  );
  if (targetPath) {
    const base = targetPath.split(/[\\/]/).filter(Boolean).pop() ?? targetPath;
    return `${name} ${base}`;
  }
  return name;
}

function parseIsoMs(iso: string | undefined): number | null {
  if (!iso) return null;
  const ms = Date.parse(iso);
  return Number.isFinite(ms) ? ms : null;
}

interface PendingToolSlot {
  turnIndex: number;
  itemIndex: number;
  state: AcpToolState;
  lifecycle: NativeToolStepLifecycle;
}

export async function readTranscriptTurns(
  sessionId: string,
  cwd: string,
  transcriptPath: string,
  running = false,
  holderActive = false,
): Promise<Turn[]> {
  const raw = await readFile(transcriptPath, "utf8");
  const steps: TranscriptStep[] = [];
  for (const line of raw.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    try {
      steps.push(JSON.parse(trimmed) as TranscriptStep);
    } catch {
      // 忽略正在写入的末尾半行。
    }
  }

  interface TurnDraft {
    id: string;
    items: ThreadItem[];
    userSeq: number;
    reasoningSeq: number;
    msgSeq: number;
    toolSeq: number;
    startedAtMs: number | null;
    completedAtMs: number | null;
    userStepIndex?: number;
    toolStates: Map<string, AcpToolState>;
    toolLifecyclesByItemIndex: Map<number, NativeToolStepLifecycle>;
    terminalStatus?: "failed" | "interrupted";
    errorMessage?: string;
  }

  const turns: TurnDraft[] = [];
  let current: TurnDraft | undefined;
  const pendingTools: PendingToolSlot[] = [];

  const nextTurn = (startedAtMs: number | null): TurnDraft => {
    const index = turns.length + 1;
    const draft: TurnDraft = {
      id: `${sessionId}:turn:${index}`,
      items: [],
      userSeq: 0,
      reasoningSeq: 0,
      msgSeq: 0,
      toolSeq: 0,
      startedAtMs,
      completedAtMs: startedAtMs,
      toolStates: new Map(),
      toolLifecyclesByItemIndex: new Map(),
    };
    turns.push(draft);
    current = draft;
    return draft;
  };

  for (let stepOrder = 0; stepOrder < steps.length; stepOrder += 1) {
    const step = steps[stepOrder]!;
    const stepMs = parseIsoMs(step.created_at);
    if (step.type === "USER_INPUT") {
      pendingTools.length = 0;
      const draft = nextTurn(stepMs);
      if (typeof step.step_index === "number") {
        draft.userStepIndex = step.step_index;
      }
      const text = formatTranscriptUserText(step.content ?? "");
      const mediaInputs = await loadMediaInputs(step.media);
      const content: UserInput[] = [];
      if (text) content.push({ type: "text", text, text_elements: [] });
      content.push(...mediaInputs);
      if (content.length > 0) {
        draft.userSeq += 1;
        draft.items.push({
          type: "userMessage",
          id: draft.userSeq === 1 ? `${draft.id}:user` : `${draft.id}:user:${draft.userSeq}`,
          clientId: null,
          content,
        });
      }
      continue;
    }

    if (step.type === "PLANNER_RESPONSE") {
      const draft = current ?? nextTurn(stepMs);
      if (stepMs !== null) draft.completedAtMs = stepMs;
      const normalizedStatus = typeof step.status === "string" ? step.status.toUpperCase() : "";
      const isCancelledPlanner =
        normalizedStatus === "CANCELLED" || normalizedStatus === "CANCELED" || normalizedStatus === "INTERRUPTED";
      const isErrorPlanner = normalizedStatus === "ERROR" || normalizedStatus === "FAILED";
      const hasToolCalls = Array.isArray(step.tool_calls) && step.tool_calls.length > 0;
      const hasReplyText = typeof step.content === "string" && step.content.trim().length > 0;
      const isReliableTerminalSuccess =
        (normalizedStatus === "DONE" || normalizedStatus === "COMPLETED")
        && !hasToolCalls
        && hasReplyText;
      if (isCancelledPlanner && draft.terminalStatus !== "failed") {
        draft.terminalStatus = "interrupted";
      } else if (
        !isCancelledPlanner
        && !isErrorPlanner
        && draft.terminalStatus === "failed"
        && isReliableTerminalSuccess
      ) {
        // 仅在收到可靠的原生终态成功标记（DONE/COMPLETED 且含最终回复文本、无未完成工具调用）时，
        // 才清除先前的可恢复中间 ERROR_MESSAGE；非终态/流式/带工具调用的 planner 文本绝不清除失败态（B10）。
        draft.terminalStatus = undefined;
        draft.errorMessage = undefined;
      }
      if (typeof step.thinking === "string" && step.thinking.trim()) {
        draft.reasoningSeq += 1;
        draft.items.push({
          type: "reasoning",
          id: `${draft.id}:reasoning:${draft.reasoningSeq}`,
          summary: [],
          content: [step.thinking.trim()],
        });
      }
      if (typeof step.content === "string" && step.content.trim()) {
        draft.msgSeq += 1;
        draft.items.push({
          type: "agentMessage",
          id: `${draft.id}:msg:${draft.msgSeq}`,
          text: step.content,
          phase: null,
          memoryCitation: null,
          delivery: null,
          questions: null,
        });
      }
      if (Array.isArray(step.tool_calls) && step.tool_calls.length > 0) {
        const turnIndex = turns.length - 1;
        const callBatchSize = step.tool_calls.length;
        const hadInFlightAtCall = pendingTools.length > 0;
        for (const call of step.tool_calls) {
          const name = call.name?.trim() || "tool";
          const args = decodeToolArgs(call.args);
          draft.toolSeq += 1;
          const nativeId = (typeof call.id === "string" && call.id.trim()) || (typeof call.call_id === "string" && call.call_id.trim()) || "";
          const toolCallId = nativeId ? stableToolItemId(draft.id, nativeId) : `${draft.id}:tool:${draft.toolSeq}`;
          const targetPath = [args.Path, args.TargetFile, args.path, args.file_path].find(
            (v): v is string => typeof v === "string" && v.trim().length > 0,
          );
          const state: AcpToolState = {
            toolCallId,
            title: toolTitleForCall(name, args),
            kind: toolKindForName(name),
            status: "in_progress",
            rawInput: args,
            ...(targetPath ? { locations: [{ path: targetPath }] } : {}),
          };
          draft.toolStates.set(toolCallId, state);
          const itemIndex = draft.items.length;
          const lifecycle: NativeToolStepLifecycle = {
            callStepOrder: stepOrder,
            callBatchSize,
            hadInFlightAtCall,
            endStepOrder: null,
          };
          draft.toolLifecyclesByItemIndex.set(itemIndex, lifecycle);
          draft.items.push(acpToolToThreadItem(state, cwd, true));
          pendingTools.push({ turnIndex, itemIndex, state, lifecycle });
        }
      }
      continue;
    }

    if (step.type === "GENERIC") {
      if (current && stepMs !== null) current.completedAtMs = stepMs;
      const slot = pendingTools.shift();
      if (!slot) continue;
      const draft = turns[slot.turnIndex];
      if (!draft) continue;
      const status = step.status === "ERROR" ? "failed" : step.status === "RUNNING" ? "in_progress" : "completed";
      if (status === "completed" || status === "failed") {
        slot.lifecycle.endStepOrder = stepOrder;
      }
      const updated: AcpToolState = {
        ...slot.state,
        status,
        rawOutput: typeof step.content === "string" ? step.content : slot.state.rawOutput,
      };
      draft.toolStates.set(updated.toolCallId, updated);
      draft.items[slot.itemIndex] = acpToolToThreadItem(updated, cwd, status === "in_progress");
      continue;
    }

    if (step.type === "ERROR_MESSAGE") {
      const draft = current ?? nextTurn(stepMs);
      if (stepMs !== null) draft.completedAtMs = stepMs;
      draft.terminalStatus = "failed";
      const errText = typeof step.content === "string" ? step.content.trim() : "";
      if (errText) {
        draft.errorMessage = errText;
      }
      continue;
    }

    const normalizedStepStatus = typeof step.status === "string" ? step.status.toUpperCase() : "";
    if (
      current
      && (normalizedStepStatus === "CANCELLED" || normalizedStepStatus === "CANCELED" || normalizedStepStatus === "INTERRUPTED")
      && current.terminalStatus !== "failed"
    ) {
      current.terminalStatus = "interrupted";
    }
  }

  const lastTurn = turns[turns.length - 1];
  return turns.map((draft) => {
    const isLastTurn = draft === lastTurn;
    const isActiveTurn = isLastTurn && (running || holderActive);
    const toolsPending = isActiveTurn;
    const finalizedItems = draft.items.map((item, itemIndex) => {
      const state = draft.toolStates.get(item.id);
      const finalized = state ? acpToolToThreadItem(state, cwd, toolsPending) : item;
      const lifecycle = draft.toolLifecyclesByItemIndex.get(itemIndex);
      if (lifecycle) {
        nativeToolLifecycleMap.set(finalized, lifecycle);
      }
      return finalized;
    });
    const status: TurnStatus = isActiveTurn ? "inProgress" : (draft.terminalStatus ?? "completed");
    const error =
      !isActiveTurn && status === "failed"
        ? {
            message: draft.errorMessage ?? "Antigravity turn failed",
            codexErrorInfo: null,
            additionalDetails: null,
            misalignment: null,
          }
        : null;
    const startedAt = draft.startedAtMs !== null ? Math.floor(draft.startedAtMs / 1000) : null;
    const completedAt = !isActiveTurn && draft.completedAtMs !== null ? Math.floor(draft.completedAtMs / 1000) : null;
    const durationMs =
      !isActiveTurn && draft.startedAtMs !== null && draft.completedAtMs !== null && draft.completedAtMs >= draft.startedAtMs
        ? draft.completedAtMs - draft.startedAtMs
        : null;
    const turn: Turn = {
      id: draft.id,
      rootTurnId: null,
      items: finalizedItems,
      itemsView: "full",
      status,
      error,
      startedAt,
      completedAt,
      durationMs,
    };
    const meta: NativeTranscriptTurnMeta = {
      ...(draft.userStepIndex !== undefined ? { userStepIndex: draft.userStepIndex } : {}),
      ...(draft.startedAtMs !== null ? { userCreatedAtMs: draft.startedAtMs } : {}),
    };
    nativeTurnMetaMap.set(turn, meta);
    return turn;
  });
}
