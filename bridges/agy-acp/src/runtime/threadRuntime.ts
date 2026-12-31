import type { AcpPlanEntry } from "../acp/types.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import type { UserInput } from "@mimi/appserver-kit/protocol/codex/v2/UserInput.ts";
import { ErrorCode, RpcError } from "@mimi/appserver-kit/rpc/frames.ts";
import { errorText, logger } from "../util/logging.ts";
import type { AcpClient } from "../acp/client.ts";
import type {
  AcpAvailableCommand,
  AcpElicitationResult,
  AcpPromptResult,
  AcpPromptUsage,
  AcpRequestPermissionParams,
  AcpRequestPermissionResult,
  AcpSessionOpenResult,
  AcpSessionUpdate,
} from "../acp/types.ts";
import { updatesToTurns } from "../agy/history.ts";
import type { ResumeHistory } from "../agy/catalog.ts";
import { registerOrigins, type CursorOrigins } from "../agy/cursorOrigins.ts";
import type { PersistedToolMapping, SteerIdentityRecord } from "../agy/overlay.ts";
import { isAgySuspension } from "../agy/suspension.ts";
import { setTimeout as wait } from "node:timers/promises";
import { parseAgyChildToolCallId, type SwarmSnapshot } from "../agy/swarm.ts";
import {
  detectExternalConcurrentWrite,
  type ExternalWriteBaseline,
  type OwnTurnTranscriptWatermark,
  type TranscriptActivityInfo,
  type TranscriptSnapshotResult,
  type TranscriptTurnSnapshot,
} from "../agy/transcript.ts";
import { desktopOwnerSummary } from "../handlers/threads.ts";
import { selectPermissionOption, serverApprovalFor } from "./approvals.ts";
import { transcriptRevisionOf } from "./externalWatcher.ts";
import { LiveTurn, type TurnUsage } from "./liveTurn.ts";
import { isAgyModeId, type AgyModeId, type AgyRunSettings } from "./settings.ts";
import { elicitationForm } from "./elicitation.ts";
import { SessionModels } from "./sessionModels.ts";
import { hashNormalizedPrompt, toAcpPromptBlocks } from "./userInput.ts";

export const EXTERNAL_WRITE_CONFLICT_MESSAGE =
  "Another Antigravity process on this computer wrote to this session; this turn and any pending approval were stopped to avoid conflicting changes. Refresh to view the latest messages.";

export const EXTERNAL_WRITE_VERIFY_UNKNOWN_MESSAGE =
  "Could not verify whether another Antigravity process modified this session before applying your approval; the approval was cancelled to protect session state. Refresh to view the latest messages.";

type ExternalWriteCheckResult = "ok" | "conflict" | "unknown";

interface PendingInteraction {
  flag: "waitingOnApproval" | "waitingOnUserInput";
  turn: LiveTurn | undefined;
  abortController: AbortController;
  baseline?: ExternalWriteBaseline;
}

function normalizeTranscriptInspection(
  raw: TranscriptSnapshotResult | TranscriptTurnSnapshot | undefined,
): TranscriptSnapshotResult {
  if (raw === undefined) {
    return { kind: "missing" };
  }
  if ("kind" in raw && (raw.kind === "present" || raw.kind === "missing" || raw.kind === "error")) {
    return raw;
  }
  return { kind: "present", snapshot: raw as TranscriptTurnSnapshot };
}

const DEFAULT_EXTERNAL_WRITE_POLL_MS = 500;
const DEFAULT_STEER_HANDOFF_TIMEOUT_MS = 10_000;
const INTERRUPT_GRACE_MS = 3_000;
const SWARM_BACKGROUND_POLL_MS = 1_500;
const SWARM_BACKGROUND_MAX_WAIT_MS = 30 * 60_000;

interface AcceptedSteerMeta {
  readonly steerOrder: number;
  readonly clientId?: string;
  readonly promptText: string;
  readonly promptHash?: string;
  readonly promptTruncated: boolean;
  readonly afterPersistedTurnCount: number;
  readonly startedAtMs: number;
}

interface UnconfirmedSteer {
  readonly prevSeq: number;
  readonly nextSeq: number;
  readonly promise: Promise<AcpPromptResult>;
  readonly baseline: ExternalWriteBaseline | undefined;
  readonly baselineToken: symbol | undefined;
  readonly attempt: { attemptId: string; turnId: string; afterPersistedTurnCount: number } | undefined;
  readonly preview: string;
  readonly promptHash?: string;
  readonly promptTruncated: boolean;
  readonly startedAtMs: number;
  readonly clientUserMessageId: string | null;
  readonly input: UserInput[];
  state: "timed_out" | "handed_off" | "rejected";
}

interface ActivePromptChain {
  readonly turn: LiveTurn;
  readonly client: AcpClient;
  readonly promptAbort: AbortController;
  latestSeq: number;
  settledSeq: number;
  latestPromise: Promise<AcpPromptResult>;
  pendingHandoff?: Promise<boolean>;
  handoffBufferingArmed: boolean;
  readonly unconfirmedSteers: Set<UnconfirmedSteer>;
  readonly drainingSteers: Set<Promise<AcpPromptResult>>;
  steerTail: Promise<void>;
  steeredCount: number;
  readonly acceptedSteers: AcceptedSteerMeta[];
  lastSteeredPrompt?: string;
  lastObservedUsage?: AcpPromptUsage;
}

function normalizeSteerUpstreamError(error: unknown): unknown {
  if (isAgySuspension(error)) return error;
  const text = errorText(error);
  const lower = text.toLowerCase();
  if (lower.includes("waiting for a permission") || lower.includes("question answer")) {
    return new RpcError(
      ErrorCode.invalidParams,
      "当前回合正在等待权限审批或提问回复，请先处理审批或中断后再引导。",
      { accepted: false, reason: "waiting_on_approval" },
    );
  }
  if (error instanceof RpcError && error.code === ErrorCode.invalidParams) {
    const data = error.data && typeof error.data === "object" && !Array.isArray(error.data)
      ? { ...(error.data as Record<string, unknown>), accepted: false }
      : { accepted: false, reason: "steer_rejected" };
    return new RpcError(ErrorCode.invalidParams, error.message, data);
  }
  return new RpcError(ErrorCode.invalidParams, text || "Antigravity 当前无法接受回合中引导。", {
    accepted: false,
    reason: "steer_rejected",
  });
}

export interface RuntimeHost {
  swarmRoster?(sessionId: string, appDataDirName?: string): Promise<SwarmSnapshot>;
  swarmClock?: { now(): number; pause(signal: AbortSignal): Promise<void> };
  publish(threadId: string, method: string, params: Record<string, unknown>): void;
  request(threadId: string, method: string, params: Record<string, unknown>, signal: AbortSignal): Promise<unknown>;
  acquireClient(appDataDirName?: string, replaySessionId?: string): Promise<AcpClient>;
  releaseClient?(client: AcpClient, appDataDirName?: string): void;
  retireClient?(client: AcpClient, appDataDirName?: string): Promise<void>;
  idleCloseMs: number;
  externalWritePollMs?: number;
  steerHandoffTimeoutMs?: number;
  onSessionOpen?(openResult: AcpSessionOpenResult): void;
  onAvailableCommands?(cwd: string, commands: AcpAvailableCommand[]): void;
  onTitleUpdated?(threadId: string, title: string): void;
  onOwnTurnWatermark?(threadId: string, watermark: OwnTurnTranscriptWatermark | null): void;
  onTurnPersisted?(
    threadId: string,
    patch: {
      preview?: string;
      updatedAt?: number;
      turnOutcome?: { turnId: string; status: "failed" | "interrupted"; error?: string | null };
      steerIdentityUpdate?: {
        attemptId: string;
        turnId: string;
        afterPersistedTurnCount: number;
        entry: SteerIdentityRecord;
      };
      turnAttemptUpdate?: {
        attemptId: string;
        turnId: string;
        promptText?: string;
        promptHash?: string;
        promptTruncated?: boolean;
        clientId?: string;
        afterPersistedTurnCount?: number;
        status: "completed" | "failed" | "interrupted";
        error?: string | null;
        persisted?: boolean;
        nativeUserStepIndex?: number;
        startedAtMs?: number;
        completedAtMs?: number;
        syntheticTurn?: Turn;
        planEntries?: AcpPlanEntry[];
        steerIdentities?: SteerIdentityRecord[];
      };
      toolMappings?: { turnId: string; entries: PersistedToolMapping[] };
      ownTurnWatermark?: OwnTurnTranscriptWatermark | null;
    },
  ): void;
  reserveTurnAttempt?(
    threadId: string,
    info: {
      minTurnOrdinal: number;
      afterPersistedTurnCount: number;
      promptText: string;
      promptHash?: string;
      promptTruncated?: boolean;
      clientId?: string;
      startedAtMs?: number;
    },
  ): Promise<{ turnId: string; attemptId: string }>;
  projectReplay?(threadId: string, nativeTurns: Turn[]): { turns: Turn[]; origins: CursorOrigins };
  historyForResume?(
    threadId: string, cwd: string, appDataDirName: string | undefined, roster: SwarmSnapshot,
    previous?: ResumeHistory,
  ): Promise<ResumeHistory | undefined>;
  existingTurnCount?(threadId: string, cwd: string, appDataDirName?: string): Promise<number>;
  existingTurnInfo?(threadId: string, cwd: string, appDataDirName?: string): Promise<{ nativeTurnCount: number; maxTurnOrdinal: number }>;
  recordTurnClientId?(turnId: string, clientId: string): void;
  inspectTranscriptState?(threadId: string, poll?: boolean): Promise<TranscriptSnapshotResult | TranscriptTurnSnapshot | undefined>;
  externalActivity?(threadId: string, options?: { bypassProcessCache?: boolean }): Promise<TranscriptActivityInfo | undefined>;
  onExternalActivityObserved?(threadId: string, info: TranscriptActivityInfo): void;
  onOwnTurnSettled?(threadId: string): void;
}

export interface TurnStartRequest {
  input: UserInput[];
  clientUserMessageId: string | null;
  settings: Partial<AgyRunSettings>;
  /** 为 true 时沿用会话原有权限/模式，不主动下发 session/set_mode 覆盖上游状态（#1177）。 */
  preservePermissions?: boolean;
  /** 单轮协作模式为 plan；只影响本轮，不覆盖会话基础权限。 */
  planMode?: boolean;
}

export interface TurnSteerRequest {
  expectedTurnId: string;
  input: UserInput[];
  clientUserMessageId: string | null;
}

export class ThreadRuntime {
  private client: AcpClient | undefined;
  private unsubSession: (() => void) | undefined;
  private unsubPromptFulfilled: (() => void) | undefined;
  private unsubForm: (() => void) | undefined;
  private unsubPermission: (() => void) | undefined;
  private steerUpdateBuffer: AcpSessionUpdate[] | undefined;
  private appliedMode: string | undefined;
  private sessionModels = new SessionModels();
  private lastPublishedModel?: string;

  get agyModel() { return this.sessionModels.snapshot; }

  // 首次发送前手机只拿到副本回执和 thread/read。仅同步已确认的模型，权限仍按新会话处理。
  initializeForkModel(open: AcpSessionOpenResult): void {
    this.sessionModels = new SessionModels(open);
    this.settings = { ...this.settings, model: this.sessionModels.model, effort: this.sessionModels.effort };
  }

  private publishModel(): void {
    const model = this.agyModel;
    if (!model) return;
    const key = JSON.stringify(model);
    if (this.lastPublishedModel === key) return;
    this.lastPublishedModel = key;
    this.host.publish(this.threadId, "_mimi/agy/modelChanged", { threadId: this.threadId, ...model });
  }
  private preserveExistingMode: boolean;
  private baseMode: AgyModeId | undefined;
  private transientPlanMode = false;
  private currentTurn: LiveTurn | undefined;
  private activePromptChain: ActivePromptChain | undefined;
  private cancelPendingPrompt: (() => void) | undefined;
  private stopBackgroundWait: (() => void) | undefined;
  private currentAttempt:
    | {
        attemptId: string;
        turnId: string;
        promptText: string;
        promptHash?: string;
        promptTruncated: boolean;
        clientId?: string;
        afterPersistedTurnCount: number;
        startedAtMs: number;
      }
    | undefined;
  private startingTurn = false;
  private turnGeneration = 0;
  private totalUsage: TurnUsage | undefined;
  private idleTimer: ReturnType<typeof setTimeout> | undefined;
  private externalWriteTimer: ReturnType<typeof setInterval> | undefined;
  private externalWriteCheckInFlight: {
    turn: LiveTurn;
    seq: number;
    promise: Promise<ExternalWriteCheckResult>;
  } | undefined;
  private externalWriteCheckSeq = 0;
  private externalWriteBaseline: ExternalWriteBaseline | undefined;
  private externalWriteSteerEntries: Array<{ token: symbol; text: string }> = [];
  private externalWriteConflict: string | undefined;
  private readonly pendingInteractions = new Map<string, PendingInteraction>();
  private approvalRequestSeq = 0;
  private historyTurns: Turn[] | undefined;
  private liveOrigins: CursorOrigins = new Map();
  // ACP 回放中的原生数量加随后成功的回合，不受合成失败项或终态回填影响。
  private historyNativeCount = 0;
  // 失败会清空目录缓存。重试也要核对上一次完整回放的原生回合数。
  private pendingReplayFloor = 0;
  private availableCommands: AcpAvailableCommand[] | undefined;
  readonly createdAt: number;
  updatedAt: number;
  title: string | null;

  constructor(
    public threadId: string,
    readonly cwd: string,
    private readonly host: RuntimeHost,
    private settings: AgyRunSettings,
    private persisted: boolean,
    initialTitle: string | null = null,
    readonly appDataDirName?: string,
    initialTimestamps?: { createdAt?: number; updatedAt?: number },
    preserveExistingMode = false,
  ) {
    const nowSec = Math.floor(Date.now() / 1000);
    this.createdAt = initialTimestamps?.createdAt ?? nowSec;
    this.updatedAt = initialTimestamps?.updatedAt ?? this.createdAt;
    this.title = initialTitle;
    this.preserveExistingMode = preserveExistingMode;
    this.baseMode = preserveExistingMode ? undefined : settings.mode;
  }

  get activeTurnId(): string | undefined {
    return this.currentTurn?.id;
  }

  get currentSettings(): AgyRunSettings {
    return {
      ...this.settings,
      model: this.sessionModels.model ?? this.settings.model,
      effort: this.sessionModels.model ? this.sessionModels.effort : this.settings.effort,
    };
  }

  get effectiveMode(): AgyModeId {
    if (isAgyModeId(this.appliedMode)) return this.appliedMode;
    return this.baseMode ?? this.settings.mode;
  }

  isBusy(): boolean {
    return this.currentTurn !== undefined || this.startingTurn;
  }

  isLoaded(): boolean {
    return this.client !== undefined || this.isBusy();
  }

  hasLiveProcess(): boolean {
    return this.client !== undefined && !this.client.isClosed;
  }

  liveCommands(): AcpAvailableCommand[] | undefined {
    return this.availableCommands;
  }

  liveHistoryTurns(): Turn[] | undefined {
    if (!this.historyTurns) return undefined;
    if (this.currentTurn) {
      const turns = [...this.historyTurns, this.currentTurn.snapshot(true)];
      registerOrigins(turns, this.liveOrigins);
      return turns;
    }
    // 已落盘的会话在空闲时优先走磁盘/transcript 读取，避免桌面端或终端追加的新消息被旧内存快照遮蔽。
    if (this.persisted) return undefined;
    registerOrigins(this.historyTurns, this.liveOrigins);
    return this.historyTurns;
  }

  /**
   * 为 `thread/start` 在常驻共享 `agy acp` 实例上创建新会话并取得原生分配的 `sessionId`。
   */
  async initializeNewSession(): Promise<string> {
    const client = await this.host.acquireClient(this.appDataDirName);
    try {
      const open = await client.sessionNew(this.cwd);
      this.threadId = open.sessionId;
      this.attachClient(client, this.threadId);
      this.historyTurns = [];
      // 已创建的会话照常保留，旧代次的结果不能刷新账户级模型与额度信息。
      this.recordSessionMeta(open, client.canPublishAccountMetadata);
      await this.applySessionControls(client, this.settings);
      this.scheduleIdleClose();
      return this.threadId;
    } catch (error) {
      await this.closeClient();
      throw error;
    } finally {
      this.host.releaseClient?.(client, this.appDataDirName);
    }
  }

  private async restoreForTurn(client: AcpClient, roster?: SwarmSnapshot) {
    if (client.supportsSessionResume && roster && this.pendingReplayFloor === 0) {
      const history = await this.host.historyForResume?.(this.threadId, this.cwd, this.appDataDirName, roster)
        .catch(() => undefined);
      if (history && history.nativeTurnCount >= this.historyNativeCount) {
        const { model, effort } = this.settings;
        const changingSelection = (model !== undefined && model !== this.sessionModels.model)
          || (effort !== undefined && effort !== this.sessionModels.effort);
        if (history.replayOnly && changingSelection) {
          // 切换模型或档位可能改写数据库，使 resume 依赖的版本失效。用一次 load 取回完整历史再设置。
          this.pendingReplayFloor = history.nativeTurnCount;
        } else {
          const result = await client.sessionResume(this.threadId, this.cwd);
          if (result) return { result, history, resumed: true as const };
        }
      }
    }

    // 没有独立的完整历史时，一次 load 同时负责回放和恢复。断连或鉴权失败不能在这里重试。
    const { result, updates } = await client.sessionLoadWithReplay(this.threadId, this.cwd);
    const nativeTurns = updatesToTurns(this.threadId, this.cwd, updates, false, roster?.members);
    if (nativeTurns.length < this.pendingReplayFloor) {
      await client.sessionClose(this.threadId).catch(() => {});
      throw new RpcError(ErrorCode.internalError, "Incomplete history after session/load. Refresh and retry.", {
        accepted: false, retryable: true,
      });
    }
    const projected = this.host.projectReplay?.(this.threadId, nativeTurns);
    this.pendingReplayFloor = 0;
    const history = {
      turns: projected?.turns ?? nativeTurns,
      origins: projected?.origins ?? new Map(),
      nativeTurnCount: nativeTurns.length,
    };
    return { result, history, resumed: false as const };
  }

  async startTurn(req: TurnStartRequest): Promise<Turn> {
    if (this.isBusy()) {
      throw RpcError.invalidParams(`会话 ${this.threadId} 已有进行中的回合`);
    }
    this.startingTurn = true;
    this.cancelIdleClose();

    let client: AcpClient | undefined;
    let resumeInfo: ResumeHistory | undefined;
    try {
      const changingModel = req.settings.model && req.settings.model !== this.currentSettings.model;
      const effort = req.settings.effort ?? (changingModel ? undefined : this.settings.effort);
      const preservingPermissions = req.preservePermissions === true;
      const planMode = req.planMode === true;
      if (!preservingPermissions) {
        this.preserveExistingMode = false;
        const nextExecutionPolicy = req.settings.executionPolicy ?? this.settings.executionPolicy;
        const nextBaseMode = req.settings.mode ?? this.baseMode ?? this.settings.mode;
        this.baseMode = nextBaseMode;
        this.transientPlanMode = planMode && nextBaseMode !== "plan";
        this.settings = {
          model: req.settings.model ?? this.settings.model,
          effort,
          mode: planMode ? "plan" : nextBaseMode,
          executionPolicy: nextExecutionPolicy,
        };
      } else {
        this.settings = {
          ...this.settings,
          model: req.settings.model ?? this.settings.model,
          effort,
        };
      }
      const { blocks, preview, promptHash, promptTruncated } = await toAcpPromptBlocks(req.input);

      // 缓存客户端也要重新登记，避免回合加入正在回收的进程。
      client = await this.host.acquireClient(this.appDataDirName, this.threadId);
      const roster = this.persisted ? await this.readRoster() : undefined;
      if (client !== this.client) {
        this.detachSessionHandlers();
        const { result, history, resumed } = await this.restoreForTurn(client, roster);
        this.attachClient(client, this.threadId);
        if (resumed) {
          resumeInfo = history;
        } else {
          this.historyTurns = history.turns;
          this.liveOrigins = history.origins;
          this.historyNativeCount = history.nativeTurnCount;
        }
        this.recordSessionMeta(result, false);
      }

      let modeToApply: AgyModeId | undefined;
      if (!preservingPermissions) {
        modeToApply = this.settings.mode;
      } else if (planMode) {
        this.transientPlanMode = true;
        modeToApply = "plan";
      } else if (this.transientPlanMode) {
        this.transientPlanMode = false;
        modeToApply = this.baseMode;
      } else if (!this.preserveExistingMode) {
        modeToApply = this.baseMode ?? this.settings.mode;
      }
      if (modeToApply) {
        this.settings = { ...this.settings, mode: modeToApply };
      }

      await this.applySessionControls(client, this.settings, { modeToApply });

      // 预留不可复用回合序号与发布回合之前，绕过 300ms 进程缓存重新确认当前持有者（C11 round5），
      // 防止恢复会话的异步窗口内已被外部进程抢先接手。
      if (this.host.externalActivity) {
        const freshExt = await this.host.externalActivity(this.threadId, { bypassProcessCache: true });
        if (freshExt?.externallyBusy) {
          throw RpcError.invalidParams(
            "Another Antigravity process on this computer is currently active on this session. Wait for it to finish and refresh before sending.",
          );
        }
      }

      // resume 和设置权限期间可能有完整的新回合落盘。预留编号前按同一版本更新历史与原生计数。
      if (resumeInfo && roster) {
        const current = await this.host.historyForResume?.(this.threadId, this.cwd, this.appDataDirName, roster, resumeInfo)
          .catch(() => undefined);
        if (!current || current.nativeTurnCount < resumeInfo.nativeTurnCount) {
          throw new RpcError(ErrorCode.internalError, "Cannot verify history after session/resume. Refresh and retry.", {
            accepted: false, retryable: true,
          });
        }
        this.historyTurns = current.turns;
        this.liveOrigins = current.origins;
        this.historyNativeCount = current.nativeTurnCount;
        resumeInfo = current;
      }
      const diskInfo = this.persisted
        ? resumeInfo ?? (await this.host.existingTurnInfo?.(this.threadId, this.cwd, this.appDataDirName).catch(() => undefined))
          ?? {
            nativeTurnCount: (await this.host.existingTurnCount?.(this.threadId, this.cwd, this.appDataDirName).catch(() => 0)) ?? 0,
            maxTurnOrdinal: 0,
          }
        : { nativeTurnCount: 0, maxTurnOrdinal: 0 };
      if (client.isClosed) {
        throw new RpcError(ErrorCode.internalError, "ACP connection closed before starting turn", {
          accepted: false, retryable: true,
        });
      }
      const persistedBefore = Math.max(this.historyNativeCount, diskInfo.nativeTurnCount);
      const nextTurnIndex = Math.max(this.historyTurns?.length ?? 0, diskInfo.nativeTurnCount, diskInfo.maxTurnOrdinal) + 1;
      const startedAtMs = Date.now();
      const clientId = req.clientUserMessageId?.trim() ? req.clientUserMessageId : undefined;
      const reserved = await this.host.reserveTurnAttempt?.(this.threadId, {
        minTurnOrdinal: nextTurnIndex,
        afterPersistedTurnCount: persistedBefore,
        promptText: preview,
        ...(promptHash ? { promptHash } : {}),
        promptTruncated,
        ...(clientId ? { clientId } : {}),
        startedAtMs,
      });
      const turnId = reserved?.turnId ?? `${this.threadId}:turn:${nextTurnIndex}`;
      const attemptMeta = {
        attemptId: reserved?.attemptId ?? `${turnId}:attempt`,
        turnId,
        promptText: preview,
        ...(promptHash ? { promptHash } : {}),
        promptTruncated,
        ...(clientId ? { clientId } : {}),
        afterPersistedTurnCount: persistedBefore,
        startedAtMs,
      };
      if (clientId) {
        this.host.recordTurnClientId?.(turnId, clientId);
      }
      const turn = new LiveTurn(turnId, this.threadId, this.cwd, (method, params) => {
        this.host.publish(this.threadId, method, params);
      });
      const turnGeneration = ++this.turnGeneration;
      this.currentTurn = turn;
      this.currentAttempt = attemptMeta;
      this.liveOrigins.set(turnId, { attempt: attemptMeta.attemptId });
      this.startingTurn = false;

      this.host.onOwnTurnWatermark?.(this.threadId, null);
      this.host.publish(this.threadId, "thread/status/changed", {
        threadId: this.threadId,
        status: { type: "active", activeFlags: [] },
      });
      turn.begin(req.clientUserMessageId, req.input);
      if (roster?.members.length) turn.seedKnownChildren(roster.members);
      this.updatedAt = Math.floor(Date.now() / 1000);
      this.host.onTurnPersisted?.(this.threadId, {
        ...(preview ? { preview } : {}),
        updatedAt: this.updatedAt,
        ownTurnWatermark: null,
      });

      const initialInspection = await this.inspectTranscript();
      const initialSnapshot = initialInspection.kind === "present" ? initialInspection.snapshot : undefined;
      this.externalWriteConflict = undefined;
      this.externalWriteCheckInFlight = undefined;
      this.externalWriteSteerEntries = [];
      this.externalWriteBaseline = {
        userInputCount: initialSnapshot?.userInputs.length ?? 0,
        expectedPromptText: preview,
        hasTranscript: initialInspection.kind === "present",
        ...(initialInspection.kind === "error" ? { initialReadFailed: true } : {}),
      };
      this.startExternalWriteMonitor(turn);

      void this.runPrompt(client, turn, turnGeneration, blocks, attemptMeta, initialSnapshot);
      client = undefined;
      return turn.snapshot(false);
    } catch (error) {
      // 预留之前失败时重新恢复，避免下一次直接复用尚未核实历史的连接。
      if (resumeInfo && client === this.client) await this.closeClient();
      if (client) this.host.releaseClient?.(client, this.appDataDirName);
      this.stopExternalWriteMonitor();
      this.externalWriteBaseline = undefined;
      this.externalWriteSteerEntries = [];
      this.externalWriteConflict = undefined;
      this.startingTurn = false;
      this.currentTurn = undefined;
      this.currentAttempt = undefined;
      this.scheduleIdleClose();
      throw error;
    }
  }

  private assertSteerable(expectedTurnId: string): { turn: LiveTurn; chain: ActivePromptChain } {
    const turn = this.currentTurn;
    const chain = this.activePromptChain;
    if (!turn || turn.finished || turn.explicitlyInterrupted || this.externalWriteConflict || !chain || chain.turn !== turn) {
      throw new RpcError(ErrorCode.invalidParams, `Antigravity 会话 ${this.threadId} 当前没有运行中的回合`, {
        accepted: false,
        reason: "no_active_turn",
      });
    }
    if (turn.id !== expectedTurnId) {
      throw new RpcError(ErrorCode.invalidParams, `active turn is ${turn.id}, not ${expectedTurnId}`, {
        accepted: false,
        reason: "turn_id_mismatch",
        activeTurnId: turn.id,
      });
    }
    if ([...this.pendingInteractions.values()].some((entry) => entry.turn === turn)) {
      throw new RpcError(
        ErrorCode.invalidParams,
        "当前回合正在等待权限审批或提问回复，请先处理审批或中断后再引导。",
        { accepted: false, reason: "waiting_on_approval" },
      );
    }
    if (chain.unconfirmedSteers.size > 0) {
      throw new RpcError(ErrorCode.invalidParams, "上一条引导仍在等待 Antigravity 确认，请稍后再试。", {
        accepted: false,
        reason: "steer_pending_confirmation",
      });
    }
    if (chain.client.isClosed || chain.settledSeq >= chain.latestSeq) {
      throw new RpcError(ErrorCode.invalidParams, `Antigravity 会话 ${this.threadId} 当前回合正在收尾，请等待完成后再发送。`, {
        accepted: false,
        reason: "no_active_turn",
      });
    }
    return { turn, chain };
  }

  private registerExpectedSteerPrompt(baseline: ExternalWriteBaseline | undefined, text: string): symbol | undefined {
    if (!baseline) return undefined;
    const token = Symbol("steer_prompt");
    this.externalWriteSteerEntries.push({ token, text });
    if (this.externalWriteBaseline === baseline) {
      baseline.expectedSteerPrompts = this.externalWriteSteerEntries.map((entry) => entry.text);
    }
    return token;
  }

  private rollbackExpectedSteerPrompt(baseline: ExternalWriteBaseline | undefined, token: symbol | undefined): void {
    if (!baseline || !token) return;
    const index = this.externalWriteSteerEntries.findIndex((entry) => entry.token === token);
    if (index >= 0) {
      this.externalWriteSteerEntries.splice(index, 1);
    }
    if (this.externalWriteBaseline === baseline) {
      baseline.expectedSteerPrompts = this.externalWriteSteerEntries.map((entry) => entry.text);
    }
  }

  private recordAcceptedSteer(
    chain: ActivePromptChain,
    turn: LiveTurn,
    attempt: { attemptId: string; turnId: string; afterPersistedTurnCount: number } | undefined,
    info: {
      preview: string;
      promptHash?: string;
      promptTruncated: boolean;
      clientUserMessageId: string | null;
      startedAtMs: number;
    },
  ): {
    attemptId: string;
    turnId: string;
    afterPersistedTurnCount: number;
    entry: SteerIdentityRecord;
  } | undefined {
    chain.steeredCount += 1;
    const steerOrder = chain.steeredCount;
    if (info.preview) chain.lastSteeredPrompt = info.preview;
    const clientId = info.clientUserMessageId?.trim() ? info.clientUserMessageId : undefined;
    const basePersistedCount = attempt?.afterPersistedTurnCount ?? this.historyNativeCount;
    const afterPersistedTurnCount = basePersistedCount + steerOrder;
    chain.acceptedSteers.push({
      steerOrder,
      ...(clientId ? { clientId } : {}),
      promptText: info.preview,
      ...(info.promptHash ? { promptHash: info.promptHash } : {}),
      promptTruncated: info.promptTruncated,
      afterPersistedTurnCount,
      startedAtMs: info.startedAtMs,
    });
    if (!clientId) return undefined;
    return {
      attemptId: attempt?.attemptId ?? `${turn.id}:attempt`,
      turnId: attempt?.turnId ?? turn.id,
      afterPersistedTurnCount: basePersistedCount,
      entry: {
        steerOrder,
        clientId,
        promptText: info.preview,
        ...(info.promptHash ? { promptHash: info.promptHash } : {}),
        promptTruncated: info.promptTruncated,
        afterPersistedTurnCount,
        startedAtMs: info.startedAtMs,
      },
    };
  }

  private promoteUnconfirmedSteer(chain: ActivePromptChain, unconfirmed: UnconfirmedSteer): boolean {
    if (unconfirmed.state !== "timed_out") return false;
    const turn = chain.turn;
    if (this.currentTurn !== turn || turn.finished || turn.explicitlyInterrupted || this.externalWriteConflict) {
      return false;
    }
    unconfirmed.state = "handed_off";
    chain.unconfirmedSteers.delete(unconfirmed);
    chain.latestSeq = Math.max(chain.latestSeq, unconfirmed.nextSeq);
    chain.latestPromise = unconfirmed.promise;
    const steerIdentityUpdate = this.recordAcceptedSteer(chain, turn, unconfirmed.attempt, {
      preview: unconfirmed.preview,
      ...(unconfirmed.promptHash ? { promptHash: unconfirmed.promptHash } : {}),
      promptTruncated: unconfirmed.promptTruncated,
      clientUserMessageId: unconfirmed.clientUserMessageId,
      startedAtMs: unconfirmed.startedAtMs,
    });
    if (this.currentTurn === turn && !turn.finished && !turn.explicitlyInterrupted) {
      turn.appendUserMessage(unconfirmed.clientUserMessageId, unconfirmed.input);
    }
    this.flushSteerUpdateBuffer(this.threadId);
    if (steerIdentityUpdate || unconfirmed.preview) {
      this.updatedAt = Math.max(this.updatedAt, Math.floor(Date.now() / 1000));
      this.host.onTurnPersisted?.(this.threadId, {
        ...(unconfirmed.preview ? { preview: unconfirmed.preview } : {}),
        updatedAt: this.updatedAt,
        ...(steerIdentityUpdate ? { steerIdentityUpdate } : {}),
      });
    }
    return true;
  }

  /**
   * 运行中引导：先同步占好 FIFO 队位再在队内做异步附件转换，随后通过 ACP 并发 `session/prompt`
   * 将补充输入注入当前活跃回合的下一步边界；必须观测到上游交接证据后才确认接受，超时与接受严格区分并保留回滚能力。
   */
  steerTurn(req: TurnSteerRequest): Promise<{ turnId: string }> {
    const initial = this.assertSteerable(req.expectedTurnId);

    const runSteer = async (): Promise<{ turnId: string }> => {
      this.assertSteerable(req.expectedTurnId);
      const { blocks, preview, promptHash, promptTruncated } = await toAcpPromptBlocks(req.input);
      const { turn, chain } = this.assertSteerable(req.expectedTurnId);
      const attempt = this.currentAttempt;
      const startedAtMs = Date.now();
      const prevSeq = chain.latestSeq;
      const prevPromise = chain.latestPromise;
      const nextSeq = prevSeq + 1;

      // 在发包前先登记预期引导文本（带唯一 token），防止外部并发写轮询误报，并在任何拒绝（含延迟拒绝）时精确回滚。
      const baseline = this.externalWriteBaseline;
      const baselineToken = this.registerExpectedSteerPrompt(baseline, preview);

      let resolveHandoff!: (accepted: boolean) => void;
      const handoffPromise = new Promise<boolean>((resolve) => {
        resolveHandoff = resolve;
      });
      chain.pendingHandoff = handoffPromise;
      chain.handoffBufferingArmed = true;

      let nextPromise: Promise<AcpPromptResult>;
      try {
        nextPromise = chain.client.sessionPromptSteer(this.threadId, blocks, chain.promptAbort.signal);
      } catch (error) {
        chain.handoffBufferingArmed = false;
        this.rollbackExpectedSteerPrompt(baseline, baselineToken);
        this.flushSteerUpdateBuffer(this.threadId);
        if (chain.pendingHandoff === handoffPromise) chain.pendingHandoff = undefined;
        resolveHandoff(false);
        throw normalizeSteerUpstreamError(error);
      }
      // 防止 nextPromise 在交接前拒绝或后续迟到拒绝时触发未处理 rejection。
      void nextPromise.catch(() => {});

      const timeoutMs = this.host.steerHandoffTimeoutMs ?? DEFAULT_STEER_HANDOFF_TIMEOUT_MS;
      let timeoutTimer: ReturnType<typeof setTimeout> | undefined;
      type SteerOutcome =
        | { kind: "prev_fulfilled"; result: AcpPromptResult }
        | { kind: "next_fulfilled"; result: AcpPromptResult }
        | { kind: "next_rejected"; error: unknown }
        | { kind: "handoff_timeout" };

      const prevFulfilled: Promise<SteerOutcome> = prevPromise.then(
        (result) => ({ kind: "prev_fulfilled" as const, result }),
        // 前一条 prompt 异常（如连接断开）不算引导被接受，交由 nextPromise 的拒绝分支决策。
        () => new Promise<SteerOutcome>(() => {}),
      );
      const nextSettled: Promise<SteerOutcome> = nextPromise.then(
        (result) => ({ kind: "next_fulfilled" as const, result }),
        (error: unknown) => ({ kind: "next_rejected" as const, error }),
      );
      const handoffTimedOut: Promise<SteerOutcome> = new Promise<SteerOutcome>((resolve) => {
        timeoutTimer = setTimeout(() => resolve({ kind: "handoff_timeout" }), Math.max(1, timeoutMs));
        timeoutTimer.unref?.();
      });

      let outcome: SteerOutcome;
      try {
        outcome = await Promise.race([prevFulfilled, nextSettled, handoffTimedOut]);
      } finally {
        if (timeoutTimer !== undefined) clearTimeout(timeoutTimer);
      }

      chain.handoffBufferingArmed = false;

      const rejectUnacceptedSteer = (err: unknown, drainNextPrompt: boolean): never => {
        this.rollbackExpectedSteerPrompt(baseline, baselineToken);
        this.flushSteerUpdateBuffer(this.threadId);
        if (drainNextPrompt) {
          chain.drainingSteers.add(nextPromise);
        }
        if (chain.pendingHandoff === handoffPromise) chain.pendingHandoff = undefined;
        resolveHandoff(false);
        throw err;
      };

      if (outcome.kind === "next_rejected") {
        rejectUnacceptedSteer(normalizeSteerUpstreamError(outcome.error), false);
      }

      const turnUnavailable =
        turn.explicitlyInterrupted
        || turn.finished
        || Boolean(this.externalWriteConflict)
        || this.currentTurn !== turn;

      if (
        turnUnavailable
        || ((outcome.kind === "prev_fulfilled" || outcome.kind === "next_fulfilled")
          && outcome.result.stopReason === "cancelled")
      ) {
        rejectUnacceptedSteer(
          new RpcError(ErrorCode.invalidParams, `Antigravity 会话 ${this.threadId} 当前回合已中断或结束，无法接受引导。`, {
            accepted: false,
            reason: "no_active_turn",
          }),
          outcome.kind !== "next_fulfilled",
        );
      }

      if (outcome.kind === "handoff_timeout") {
        // 未观测到上游交接或拒绝：不伪造已接受、不提前发用户气泡、不覆写 latestPromise；
        // 若在原 prompt 结算前迟到拒绝则回滚 baseline，一旦原 prompt 结算交接则由 runPrompt 提升并如实传播替代 prompt 的终态。
        const unconfirmed: UnconfirmedSteer = {
          prevSeq,
          nextSeq,
          promise: nextPromise,
          baseline,
          baselineToken,
          attempt,
          preview,
          ...(promptHash ? { promptHash } : {}),
          promptTruncated,
          startedAtMs,
          clientUserMessageId: req.clientUserMessageId,
          input: req.input,
          state: "timed_out",
        };
        chain.unconfirmedSteers.add(unconfirmed);
        void nextPromise.then(
          (lateRes) => {
            if (lateRes?.usage) chain.lastObservedUsage = lateRes.usage;
            if (unconfirmed.state !== "timed_out") return;
            if (
              lateRes.stopReason !== "cancelled"
              && !turn.explicitlyInterrupted
              && !this.externalWriteConflict
              && !turn.finished
            ) {
              this.promoteUnconfirmedSteer(chain, unconfirmed);
            } else {
              unconfirmed.state = "rejected";
              chain.unconfirmedSteers.delete(unconfirmed);
              this.rollbackExpectedSteerPrompt(baseline, baselineToken);
              this.flushSteerUpdateBuffer(this.threadId);
            }
          },
          () => {
            if (unconfirmed.state !== "timed_out") return;
            unconfirmed.state = "rejected";
            chain.unconfirmedSteers.delete(unconfirmed);
            this.rollbackExpectedSteerPrompt(baseline, baselineToken);
            this.flushSteerUpdateBuffer(this.threadId);
          },
        );
        if (chain.pendingHandoff === handoffPromise) chain.pendingHandoff = undefined;
        resolveHandoff(false);
        throw new RpcError(
          ErrorCode.internalError,
          "等待 Antigravity 确认回合中引导超时，结果不确定，请稍后刷新会话状态。",
          { reason: "steer_handoff_timeout" },
        );
      }

      chain.latestSeq = nextSeq;
      chain.latestPromise = nextPromise;
      const steerIdentityUpdate = this.recordAcceptedSteer(chain, turn, attempt, {
        preview,
        ...(promptHash ? { promptHash } : {}),
        promptTruncated,
        clientUserMessageId: req.clientUserMessageId,
        startedAtMs,
      });

      // 先插入引导用户消息，再按到达顺序回放交接边界后缓冲的 session/update，最后放行 runPrompt，
      // 防止上游在结算旧 prompt 后立即发来的助手增量抢先落入引导前的消息气泡。
      turn.appendUserMessage(req.clientUserMessageId, req.input);
      this.flushSteerUpdateBuffer(this.threadId);
      if (chain.pendingHandoff === handoffPromise) chain.pendingHandoff = undefined;
      resolveHandoff(true);

      this.updatedAt = Math.max(this.updatedAt, Math.floor(Date.now() / 1000));
      this.host.onTurnPersisted?.(this.threadId, {
        ...(preview ? { preview } : {}),
        updatedAt: this.updatedAt,
        ...(steerIdentityUpdate ? { steerIdentityUpdate } : {}),
      });
      return { turnId: turn.id };
    };

    const previousTail = initial.chain.steerTail;
    const resultPromise = previousTail.then(runSteer, runSteer);
    initial.chain.steerTail = resultPromise.then(() => undefined, () => undefined);
    return resultPromise;
  }

  interrupt(turnId?: string): Record<string, never> {
    const active = this.currentTurn;
    if (!active || active.finished) return {};
    if (turnId && active.id !== turnId) {
      throw RpcError.invalidParams(`回合 ${turnId} 已不在运行`);
    }
    active.markInterrupted();
    this.cancelPendingPrompt?.();
    // 收到本地中断时立即撤销该回合全部挂起审批，避免等待上游结束期间继续响应旧卡片（C12 round4）。
    for (const entry of [...this.pendingInteractions.values()]) {
      if (entry.turn === active) {
        entry.abortController.abort();
      }
    }
    return {};
  }

  async close(): Promise<void> {
    this.turnGeneration += 1;
    this.stopBackgroundWait?.();
    this.stopBackgroundWait = undefined;
    this.activePromptChain = undefined;
    this.steerUpdateBuffer = undefined;
    this.cancelPendingPrompt = undefined;
    this.cancelIdleClose();
    this.stopExternalWriteMonitor();
    for (const entry of this.pendingInteractions.values()) {
      entry.abortController.abort();
    }
    this.pendingInteractions.clear();
    if (this.currentTurn && !this.currentTurn.finished) {
      this.currentTurn.markInterrupted();
      const { turn } = this.currentTurn.finish(undefined, "session closed", this.totalUsage);
      this.historyTurns = [...(this.historyTurns ?? []), turn];
      const attempt = this.currentAttempt;
      this.host.onTurnPersisted?.(this.threadId, {
        updatedAt: Math.floor(Date.now() / 1000),
        ...(attempt
          ? {
              turnAttemptUpdate: {
                attemptId: attempt.attemptId,
                turnId: turn.id,
                promptText: attempt.promptText,
                ...(attempt.promptHash ? { promptHash: attempt.promptHash } : {}),
                promptTruncated: attempt.promptTruncated,
                ...(attempt.clientId ? { clientId: attempt.clientId } : {}),
                afterPersistedTurnCount: attempt.afterPersistedTurnCount,
                status: "interrupted",
                error: null,
                startedAtMs: attempt.startedAtMs,
                completedAtMs: Date.now(),
                syntheticTurn: turn,
              },
            }
          : { turnOutcome: { turnId: turn.id, status: "interrupted" } }),
      });
      this.currentTurn = undefined;
      this.currentAttempt = undefined;
    }
    await this.closeClient();
  }

  private async runPrompt(
    client: AcpClient,
    turn: LiveTurn,
    turnGeneration: number,
    blocks: Parameters<AcpClient["sessionPrompt"]>[1],
    attemptMeta: {
      attemptId: string;
      turnId: string;
      promptText: string;
      promptHash?: string;
      promptTruncated: boolean;
      clientId?: string;
      afterPersistedTurnCount: number;
      startedAtMs: number;
    },
    initialSnapshot: TranscriptTurnSnapshot | undefined,
  ): Promise<void> {
    let finishedTurn: Turn | undefined;
    let interruptTimer: ReturnType<typeof setTimeout> | undefined;
    let steeredCount = 0;
    let acceptedSteers: AcceptedSteerMeta[] = [];
    let lastSteeredPrompt: string | undefined;
    try {
      let res: AcpPromptResult | undefined;
      // 中断可能发生在读取初始转写时，此时无需再发送 prompt。
      if (!turn.explicitlyInterrupted) {
        const promptAbort = new AbortController();
        this.cancelPendingPrompt = () => {
          if (interruptTimer !== undefined) return;
          interruptTimer = setTimeout(() => {
            if (this.currentTurn !== turn || turn.finished || this.client !== client || client.isClosed) return;
            // 先阻止新回合使用旧进程，再停止本回合的等待和监听。其他会话仍可继续。
            void this.host.retireClient?.(client, this.appDataDirName).catch(() => {});
            this.detachSessionHandlers();
            promptAbort.abort();
          }, INTERRUPT_GRACE_MS);
          interruptTimer.unref?.();
          try {
            client.sessionCancel(this.threadId);
          } catch {
            // 取消帧写入失败时仍由同一个期限结束等待，保留中断或外部冲突的原始原因。
          }
        };
        const initialPrompt = client.sessionPrompt(this.threadId, blocks, promptAbort.signal);
        void initialPrompt.catch(() => {});
        const chain: ActivePromptChain = {
          turn,
          client,
          promptAbort,
          latestSeq: 1,
          settledSeq: 0,
          latestPromise: initialPrompt,
          handoffBufferingArmed: false,
          unconfirmedSteers: new Set(),
          drainingSteers: new Set(),
          steerTail: Promise.resolve(),
          steeredCount: 0,
          acceptedSteers: [],
        };
        this.activePromptChain = chain;
        let lastObservedUsage: AcpPromptUsage | undefined;
        try {
          while (true) {
            const awaitedSeq = chain.latestSeq;
            const awaitedPromise = chain.latestPromise;
            const currentRes = await awaitedPromise;
            chain.settledSeq = Math.max(chain.settledSeq, awaitedSeq);
            if (currentRes?.usage) {
              lastObservedUsage = currentRes.usage;
              chain.lastObservedUsage = currentRes.usage;
            }
            if (chain.pendingHandoff) {
              await chain.pendingHandoff;
            }
            if (chain.latestSeq !== awaitedSeq) {
              continue;
            }
            // 原 prompt 正常完成时若仍有超时未决的替代 prompt 在途，说明上游已完成迟到交接：
            // 立即提升为当前活跃 prompt 并继续等待，以如实传播其后续成功或失败结果（含断连/报错）。
            const lateHandoff = [...chain.unconfirmedSteers].find(
              (entry) => entry.state === "timed_out" && entry.prevSeq === awaitedSeq,
            );
            if (lateHandoff) {
              if (
                currentRes.stopReason !== "cancelled"
                && !turn.explicitlyInterrupted
                && !this.externalWriteConflict
                && this.promoteUnconfirmedSteer(chain, lateHandoff)
              ) {
                continue;
              }
              // 若因显式中断/冲突在交接前收尾，先终止未确认状态再等待在途请求自然结算以保护连接租约，绝不伪造已接受。
              if (lateHandoff.state === "timed_out") {
                lateHandoff.state = "rejected";
                chain.unconfirmedSteers.delete(lateHandoff);
                this.rollbackExpectedSteerPrompt(lateHandoff.baseline, lateHandoff.baselineToken);
                this.flushSteerUpdateBuffer(this.threadId);
              }
              await lateHandoff.promise.catch(() => {});
            }
            const resolvedUsage = currentRes?.usage ?? lastObservedUsage ?? chain.lastObservedUsage;
            res = currentRes?.usage || !resolvedUsage
              ? currentRes
              : { ...currentRes, usage: resolvedUsage };
            break;
          }
        } finally {
          if (chain.drainingSteers.size > 0) {
            const draining = [...chain.drainingSteers];
            chain.drainingSteers.clear();
            await Promise.allSettled(draining);
          }
          steeredCount = chain.steeredCount;
          acceptedSteers = [...chain.acceptedSteers];
          lastSteeredPrompt = chain.lastSteeredPrompt;
          if (this.activePromptChain === chain) {
            this.activePromptChain = undefined;
          }
        }
        this.persisted = true;
        // coordinator prompt 返回后 worker 可能仍在跑；结算前继续跟踪花名册与子工具。
        if (res.stopReason !== "cancelled" && !turn.explicitlyInterrupted && !this.externalWriteConflict) {
          this.stopBackgroundWait = () => promptAbort.abort();
          this.cancelPendingPrompt = () => {
            if (promptAbort.signal.aborted) return;
            promptAbort.abort();
            try {
              client.sessionCancel(this.threadId);
            } catch {
              // 后台等待已解除。ACP 进程退出时也保留中断或冲突的原始原因。
            }
          };
          await this.awaitSwarmBackgroundWork(turn, promptAbort.signal, client);
        }
      }
      if (turn.finished) return;
      this.flushSteerUpdateBuffer(this.threadId);
      const conflict = this.externalWriteConflict;
      const finished = turn.finish(res, conflict, this.totalUsage);
      finishedTurn = finished.turn;
      if (finished.usage) this.totalUsage = finished.usage;
      this.historyTurns = [...(this.historyTurns ?? []), finished.turn];
    } catch (error) {
      if (turn.finished) return;
      this.flushSteerUpdateBuffer(this.threadId);
      const conflict = this.externalWriteConflict;
      if (conflict) this.persisted = true;
      if (client.isClosed && !turn.explicitlyInterrupted) turn.endTracking("processExit");
      const finished = turn.finish(undefined, conflict ?? errorText(error), this.totalUsage);
      finishedTurn = finished.turn;
      this.historyTurns = [...(this.historyTurns ?? []), finished.turn];
    } finally {
      clearTimeout(interruptTimer);
      if (this.currentTurn === turn) this.stopBackgroundWait = undefined;
      for (const request of this.pendingInteractions.values()) {
        if (request.turn === turn) request.abortController.abort();
      }
      this.host.releaseClient?.(client, this.appDataDirName);
      // close() 已结算的回合不再写入转写水位和回合终态。
      if (!finishedTurn) return;
      if (finishedTurn.status === "completed") this.historyNativeCount += 1 + steeredCount;
      const isCurrentTurn = this.currentTurn === turn;
      const hadConflict = isCurrentTurn && Boolean(this.externalWriteConflict);
      const savedBaseline = isCurrentTurn ? this.externalWriteBaseline : undefined;
      const completedAtMs = Date.now();
      const watermarkPromptText = lastSteeredPrompt ?? attemptMeta.promptText;
      const attemptStatus: "completed" | "failed" | "interrupted" =
        finishedTurn?.status === "failed"
          ? "failed"
          : finishedTurn?.status === "interrupted"
            ? "interrupted"
            : "completed";
      if (isCurrentTurn) {
        if (hadConflict) {
          this.host.onOwnTurnWatermark?.(this.threadId, null);
        } else {
          const beforeLastUserStepIndex = initialSnapshot?.userInputStepIndices?.length
            ? (initialSnapshot.userInputStepIndices[initialSnapshot.userInputStepIndices.length - 1] ?? null)
            : null;
          this.host.onOwnTurnWatermark?.(this.threadId, {
            status: attemptStatus,
            completedAtMs,
            size: initialSnapshot?.size ?? 0,
            mtimeMs: initialSnapshot?.mtimeMs ?? 0,
            lastUserStepIndex: null,
            lastStepIndex: initialSnapshot?.lastStepIndex ?? null,
            ...(watermarkPromptText ? { expectedPromptText: watermarkPromptText } : {}),
            provisional: true,
            beforeLastUserStepIndex,
          });
        }
        this.stopExternalWriteMonitor();
        this.externalWriteBaseline = undefined;
        this.externalWriteSteerEntries = [];
        this.externalWriteCheckInFlight = undefined;
        this.externalWriteConflict = undefined;
        this.activePromptChain = undefined;
        this.cancelPendingPrompt = undefined;
        this.currentTurn = undefined;
        this.currentAttempt = undefined;
      }
      this.updatedAt = Math.max(this.updatedAt, Math.floor(completedAtMs / 1000));
      const afterInspection = await this.inspectTranscript();
      const afterSnapshot = afterInspection.kind === "present" ? afterInspection.snapshot : undefined;
      let attemptPersisted: boolean | undefined;
      let nativeUserStepIndex: number | undefined;
      const beforeCount = initialSnapshot?.userInputs.length ?? attemptMeta.afterPersistedTurnCount;
      if (finishedTurn?.status === "completed") {
        attemptPersisted = true;
      } else if (initialSnapshot !== undefined && afterSnapshot !== undefined) {
        attemptPersisted = afterSnapshot.userInputs.length > initialSnapshot.userInputs.length;
      } else if (afterSnapshot !== undefined && afterSnapshot.userInputs.length > attemptMeta.afterPersistedTurnCount) {
        attemptPersisted = true;
      }
      if (
        attemptPersisted === true
        && afterSnapshot !== undefined
        && afterSnapshot.userInputs.length >= beforeCount + 1
        && afterSnapshot.userInputs.length <= beforeCount + 1 + steeredCount
        && afterSnapshot.userInputStepIndices
      ) {
        const idx = afterSnapshot.userInputStepIndices[beforeCount];
        if (typeof idx === "number") {
          nativeUserStepIndex = idx;
        }
      }
      const finalExternalWriteConflict =
        hadConflict
        || (
          savedBaseline !== undefined
          && afterSnapshot !== undefined
          && detectExternalConcurrentWrite(savedBaseline, afterSnapshot).detected
        );
      let settledWatermark: OwnTurnTranscriptWatermark | null | undefined;
      if (this.turnGeneration === turnGeneration) {
        if (finalExternalWriteConflict || afterInspection.kind === "error") {
          settledWatermark = null;
        } else if (afterSnapshot !== undefined) {
          const lastUserStepIndex = afterSnapshot.userInputStepIndices?.length
            ? (afterSnapshot.userInputStepIndices[afterSnapshot.userInputStepIndices.length - 1] ?? null)
            : null;
          settledWatermark = {
            status: attemptStatus,
            completedAtMs,
            size: afterSnapshot.size,
            mtimeMs: afterSnapshot.mtimeMs,
            lastUserStepIndex,
            lastStepIndex: afterSnapshot.lastStepIndex ?? null,
            ...(attemptPersisted !== undefined ? { persistedAtSettlement: attemptPersisted } : {}),
            ...(watermarkPromptText ? { expectedPromptText: watermarkPromptText } : {}),
          };
        } else {
          settledWatermark = {
            status: attemptStatus,
            completedAtMs,
            size: 0,
            mtimeMs: 0,
            lastUserStepIndex: null,
            lastStepIndex: null,
            persistedAtSettlement: false,
            ...(watermarkPromptText ? { expectedPromptText: watermarkPromptText } : {}),
          };
        }
        this.host.onOwnTurnWatermark?.(this.threadId, settledWatermark);
      }
      const settledSteerIdentities: SteerIdentityRecord[] = [];
      for (const steer of acceptedSteers) {
        if (!steer.clientId) continue;
        let steerPersisted: boolean | undefined;
        let steerNativeUserStepIndex: number | undefined;
        const slot = beforeCount + steer.steerOrder;
        if (
          !finalExternalWriteConflict
          && afterSnapshot !== undefined
          && afterSnapshot.userInputs.length <= beforeCount + 1 + steeredCount
        ) {
          if (slot < afterSnapshot.userInputs.length) {
            const observed = afterSnapshot.userInputs[slot] ?? "";
            const exactCountMatch = afterSnapshot.userInputs.length === beforeCount + 1 + steeredCount;
            const promptMatchesObserved = steer.promptHash
              ? Boolean(observed) && hashNormalizedPrompt(observed) === steer.promptHash
              : steer.promptText === ""
                ? observed === ""
                : observed === steer.promptText || (steer.promptTruncated && observed.startsWith(steer.promptText));
            if (exactCountMatch || promptMatchesObserved) {
              steerPersisted = true;
              const stepIdx = afterSnapshot.userInputStepIndices?.[slot];
              if (typeof stepIdx === "number") {
                steerNativeUserStepIndex = stepIdx;
              }
            }
          } else if (finishedTurn.status !== "completed") {
            steerPersisted = false;
          }
        } else if (finishedTurn.status === "completed") {
          steerPersisted = true;
        }
        const steerPlanEntries =
          attemptStatus === "completed"
          && !finalExternalWriteConflict
          && steerNativeUserStepIndex !== undefined
          && steer.promptHash
            ? turn.planEntries(steer.steerOrder)
            : undefined;
        settledSteerIdentities.push({
          steerOrder: steer.steerOrder,
          clientId: steer.clientId,
          promptText: steer.promptText,
          ...(steer.promptHash ? { promptHash: steer.promptHash } : {}),
          promptTruncated: steer.promptTruncated,
          afterPersistedTurnCount: slot,
          ...(steerNativeUserStepIndex !== undefined ? { nativeUserStepIndex: steerNativeUserStepIndex } : {}),
          ...(steerPersisted !== undefined ? { persisted: steerPersisted } : {}),
          startedAtMs: steer.startedAtMs,
          completedAtMs,
          ...(steerPlanEntries ? { planEntries: steerPlanEntries } : {}),
        });
      }
      const toolEntries = turn.toolMappings(0);
      const planEntries = attemptStatus === "completed" && !finalExternalWriteConflict
        && nativeUserStepIndex !== undefined && attemptMeta.promptHash ? turn.planEntries(0) : undefined;
      this.host.onTurnPersisted?.(this.threadId, {
        updatedAt: this.updatedAt,
        turnAttemptUpdate: {
          attemptId: attemptMeta.attemptId,
          turnId: finishedTurn?.id ?? attemptMeta.turnId,
          promptText: attemptMeta.promptText,
          ...(attemptMeta.promptHash ? { promptHash: attemptMeta.promptHash } : {}),
          promptTruncated: attemptMeta.promptTruncated,
          ...(attemptMeta.clientId ? { clientId: attemptMeta.clientId } : {}),
          afterPersistedTurnCount: attemptMeta.afterPersistedTurnCount,
          status: attemptStatus,
          error: finishedTurn?.error?.message ?? null,
          ...(attemptPersisted !== undefined ? { persisted: attemptPersisted } : {}),
          ...(nativeUserStepIndex !== undefined ? { nativeUserStepIndex } : {}),
          startedAtMs: attemptMeta.startedAtMs,
          completedAtMs,
          ...(planEntries ? { planEntries } : {}),
          ...(settledSteerIdentities.length > 0 ? { steerIdentities: settledSteerIdentities } : {}),
          ...(attemptStatus !== "completed" && finishedTurn ? { syntheticTurn: finishedTurn } : {}),
        },
        ...(toolEntries.length > 0 ? { toolMappings: { turnId: finishedTurn?.id ?? attemptMeta.turnId, entries: toolEntries } } : {}),
        ...(settledWatermark !== undefined ? { ownTurnWatermark: settledWatermark } : {}),
      });
      // 若在异步收尾期间已有新回合启动或会话已关闭，不得发布旧回合的终态覆盖新状态。
      if (this.turnGeneration !== turnGeneration) {
        return;
      }
      const ext = finalExternalWriteConflict
        ? await this.host.externalActivity?.(this.threadId).catch(() => undefined)
        : undefined;
      if (this.turnGeneration !== turnGeneration) {
        return;
      }
      if (ext?.externallyBusy) {
        const hasFile = Boolean(ext.path && ext.size > 0);
        const mtimeMs = hasFile && Number.isFinite(ext.mtimeMs) && ext.mtimeMs > 0 ? Math.floor(ext.mtimeMs) : 0;
        const revision = hasFile ? transcriptRevisionOf(ext.size, mtimeMs) : undefined;
        this.host.onExternalActivityObserved?.(this.threadId, ext);
        this.host.publish(this.threadId, "thread/status/changed", {
          threadId: this.threadId,
          status: { type: "active", activeFlags: [] },
          canAcceptDirectInput: false,
          claudeOwner: desktopOwnerSummary(ext.mtimeMs, ext.holderPid ?? null),
          externalActivity: "busy",
          externalSyncReason: "ownership",
          ...(revision ? { transcriptRevision: revision } : {}),
          ...(mtimeMs > 0 ? { transcriptUpdatedAt: mtimeMs, updatedAt: Math.floor(mtimeMs / 1000) } : {}),
        });
      } else {
        this.host.onOwnTurnSettled?.(this.threadId);
        this.host.publish(this.threadId, "thread/status/changed", {
          threadId: this.threadId,
          status: { type: "idle" },
        });
      }
      if (!this.isBusy()) {
        this.scheduleIdleClose();
      }
    }
  }

  private attachClient(client: AcpClient, sessionId: string): void {
    this.detachSessionHandlers();
    this.client = client;
    this.appliedMode = undefined;
    this.sessionModels = new SessionModels();
    this.unsubSession = client.onSession(sessionId, (update) => this.handleSessionUpdate(sessionId, update));
    this.unsubPromptFulfilled = client.onPromptFulfilled?.(sessionId, () => {
      const chain = this.activePromptChain;
      if (chain && (chain.handoffBufferingArmed || chain.unconfirmedSteers.size > 0) && !this.steerUpdateBuffer) {
        this.steerUpdateBuffer = [];
      }
    });
    this.unsubForm = client.onElicitation?.(sessionId, (params, signal) => this.handleForm(params, signal));
    this.unsubPermission = client.onPermission(sessionId, (params, signal) => this.handlePermissionRequest(params, signal));
  }

  private detachSessionHandlers(): void {
    this.unsubSession?.();
    this.unsubSession = undefined;
    this.unsubPromptFulfilled?.();
    this.unsubPromptFulfilled = undefined;
    this.unsubForm?.();
    this.unsubForm = undefined;
    this.unsubPermission?.();
    this.unsubPermission = undefined;
    this.steerUpdateBuffer = undefined;
  }

  private flushSteerUpdateBuffer(sessionId: string): void {
    const buffered = this.steerUpdateBuffer;
    if (!buffered) return;
    this.steerUpdateBuffer = undefined;
    for (const update of buffered) {
      this.handleSessionUpdate(sessionId, update);
    }
  }

  private async applySessionControls(
    client: AcpClient,
    settings: AgyRunSettings,
    options?: { modeToApply?: AgyModeId | undefined },
  ): Promise<void> {
    const desiredMode = options && "modeToApply" in options ? options.modeToApply : settings.mode;
    if (desiredMode && desiredMode !== this.appliedMode) {
      await client.sessionSetMode(this.threadId, desiredMode);
      this.appliedMode = desiredMode;
    }
    try {
      await this.sessionModels.apply(client, this.threadId, settings);
    } catch (error) {
      // 如果只成功应用了前半部分，重试时不沿用被拒绝的选择。
      this.settings = { ...this.settings, model: this.sessionModels.model, effort: this.sessionModels.effort };
      throw error;
    } finally {
      this.publishModel();
    }
  }

  private recordSessionMeta(open: AcpSessionOpenResult, updateGlobalModelCatalog: boolean): void {
    // 仅 `session/new` 返回运行时全局默认模型；load/resume 的 currentValue 是该历史会话固定的模型，
    // 不能覆写全局 ModelCatalog 的 isDefault（B20）。
    if (updateGlobalModelCatalog) {
      this.host.onSessionOpen?.(open);
    }
    if (open.modes?.currentModeId) {
      this.appliedMode = open.modes.currentModeId;
      if (this.preserveExistingMode && !this.transientPlanMode && isAgyModeId(open.modes.currentModeId)) {
        this.baseMode = open.modes.currentModeId;
        this.settings = { ...this.settings, mode: open.modes.currentModeId };
      }
    }
    this.sessionModels = new SessionModels(open);
  }

  private handleSessionUpdate(sessionId: string, update: AcpSessionUpdate): void {
    if (this.threadId && sessionId !== this.threadId) return;
    if (this.steerUpdateBuffer) {
      this.steerUpdateBuffer.push(update);
      return;
    }
    if (update.sessionUpdate === "available_commands_update" && Array.isArray(update.availableCommands)) {
      this.availableCommands = update.availableCommands;
      this.host.onAvailableCommands?.(this.cwd, update.availableCommands);
      return;
    }
    if (update.sessionUpdate === "config_option_update" && Array.isArray(update.configOptions)) {
      this.sessionModels.observe(update.configOptions);
      const { model, effort } = this.sessionModels;
      this.settings = { ...this.settings, model, effort };
      this.publishModel();
      return;
    }
    if (update.sessionUpdate === "session_info_update") {
      const nextTitle = typeof update.title === "string" ? update.title.trim() : "";
      if (nextTitle && nextTitle !== this.title) {
        this.title = nextTitle;
        this.host.onTitleUpdated?.(this.threadId, nextTitle);
      }
      return;
    }
    if (update.sessionUpdate === "current_mode_update" && typeof update.currentModeId === "string") {
      this.appliedMode = update.currentModeId;
      if (this.preserveExistingMode && !this.transientPlanMode && isAgyModeId(update.currentModeId)) {
        this.baseMode = update.currentModeId;
        this.settings = { ...this.settings, mode: update.currentModeId };
      }
      return;
    }
    this.currentTurn?.onUpdate(update);
  }

  private async handlePermissionRequest(
    params: AcpRequestPermissionParams,
    signal: AbortSignal,
  ): Promise<AcpRequestPermissionResult> {
    const boundTurn = this.currentTurn;
    if (signal.aborted || (boundTurn && (boundTurn.finished || boundTurn.explicitlyInterrupted))) {
      return { outcome: { outcome: "cancelled" } };
    }
    if (this.settings.executionPolicy.type === "dangerFullAccess") {
      const once = selectPermissionOption(params.options, "allow_once");
      if (once.outcome.outcome === "selected") {
        if (!boundTurn || await this.checkExternalWriteConflict(boundTurn, { requireFresh: true, failClosedOnUnknown: true }) !== "ok"
          || signal.aborted || this.currentTurn !== boundTurn || boundTurn.finished || boundTurn.explicitlyInterrupted) {
          return { outcome: { outcome: "cancelled" } };
        }
        return once;
      }
      // 只提供记忆选项时沿用手动审批流程，让用户明确决定是否保存规则。
    }
    if (this.settings.executionPolicy.type === "readOnly") {
      const kind = params.toolCall.kind ?? "";
      if (kind === "edit" || kind === "delete" || kind === "move" || kind === "execute") {
        return selectPermissionOption(params.options, "reject_once");
      }
    }
    const approvalId = params.toolCall.toolCallId;
    let childCall = boundTurn && parseAgyChildToolCallId(approvalId, boundTurn.knownSwarmChildIds(), this.threadId);
    if (boundTurn && !childCall && approvalId.includes(":")) {
      // 成员审批有时早于 add 回执。允许名单先补齐真实身份，不凭前缀认领。
      const roster = await this.readRoster();
      if (signal.aborted || this.currentTurn !== boundTurn || boundTurn.finished || boundTurn.explicitlyInterrupted) {
        return { outcome: { outcome: "cancelled" } };
      }
      boundTurn.registerKnownChildren(roster.members, "refresh");
      childCall = parseAgyChildToolCallId(approvalId, boundTurn.knownSwarmChildIds(), this.threadId);
    }
    const requestKey = `${approvalId || "approval"}:${++this.approvalRequestSeq}`;
    if (childCall) boundTurn?.noteMemberApproval(childCall.childSessionId, requestKey, true);
    try {
      return await this.requestApproval(params, signal, boundTurn, requestKey, childCall?.childSessionId);
    } finally {
      if (childCall) boundTurn?.noteMemberApproval(childCall.childSessionId, requestKey, false);
    }
  }

  private async requestApproval(
    params: AcpRequestPermissionParams,
    signal: AbortSignal,
    boundTurn: LiveTurn | undefined,
    requestKey: string,
    swarmMemberId?: string,
  ): Promise<AcpRequestPermissionResult> {
    const boundTurnId = boundTurn?.id ?? `${this.threadId}:approval`;
    const approvalId = params.toolCall.toolCallId;
    const swarmMemberLabel = swarmMemberId
      ? (boundTurn?.memberLabel(swarmMemberId) ?? `@${swarmMemberId.slice(0, 8)}`)
      : undefined;
    const itemId = boundTurn?.itemIdForToolCall(approvalId);
    const spec = serverApprovalFor(params, {
      threadId: this.threadId,
      turnId: boundTurnId,
      cwd: this.cwd,
      ...(itemId ? { itemId } : {}),
      ...(swarmMemberLabel ? { swarmMemberLabel, swarmMemberId } : {}),
    });

    const response = await this.requestInteraction(spec, signal, boundTurn, requestKey, "waitingOnApproval");
    return response === undefined ? { outcome: { outcome: "cancelled" } } : spec.toAcpResult(response);
  }

  private async handleForm(params: Record<string, unknown>, signal: AbortSignal): Promise<AcpElicitationResult> {
    const turn = this.currentTurn;
    if (signal.aborted || !turn || turn.finished || turn.explicitlyInterrupted) return { action: "cancel" };
    const form = elicitationForm(params, this.threadId, turn.id);
    if (!form) return { action: "cancel" };
    const key = `form:${++this.approvalRequestSeq}`;
    return form.answer(await this.requestInteraction(form, signal, turn, key, "waitingOnUserInput"));
  }

  private publishWaitingState(turn?: LiveTurn): void {
    const activeFlags = new Set<string>();
    for (const pending of this.pendingInteractions.values()) {
      if (pending.turn === turn) activeFlags.add(pending.flag);
    }
    this.host.publish(this.threadId, "thread/status/changed", {
      threadId: this.threadId, status: { type: "active", activeFlags: [...activeFlags] },
    });
  }

  private async requestInteraction(
    spec: { method: string; params: Record<string, unknown> },
    signal: AbortSignal,
    boundTurn: LiveTurn | undefined,
    requestKey: string,
    flag: PendingInteraction["flag"],
  ): Promise<unknown> {
    const boundTurnId = boundTurn?.id ?? `${this.threadId}:approval`;
    const localAbort = new AbortController();
    const isStillOwned = (): boolean => {
      if (signal.aborted || localAbort.signal.aborted || this.externalWriteConflict) return false;
      if (boundTurn && (this.currentTurn !== boundTurn || boundTurn.finished || boundTurn.explicitlyInterrupted)) return false;
      return true;
    };

    let approvalBaseline: ExternalWriteBaseline | undefined;
    if (boundTurn) {
      const preCheck = await this.checkExternalWriteConflict(boundTurn, { requireFresh: true, failClosedOnUnknown: true });
      if (preCheck !== "ok" || !isStillOwned()) {
        return undefined;
      }
      if (this.externalWriteBaseline && this.host.inspectTranscriptState) {
        const preInspection = await this.inspectTranscript();
        if (!isStillOwned()) {
          return undefined;
        }
        if (preInspection.kind === "error") {
          this.triggerExternalWriteFailure(boundTurn, boundTurnId, EXTERNAL_WRITE_VERIFY_UNKNOWN_MESSAGE, preInspection.reason);
          return undefined;
        }
        if (this.externalWriteBaseline.hasTranscript && preInspection.kind === "missing") {
          this.triggerExternalWriteFailure(boundTurn, boundTurnId, EXTERNAL_WRITE_VERIFY_UNKNOWN_MESSAGE, "pre_approval_transcript_missing");
          return undefined;
        }
        approvalBaseline = {
          userInputCount: this.externalWriteBaseline.userInputCount,
          expectedPromptText: this.externalWriteBaseline.expectedPromptText,
          ...(this.externalWriteBaseline.expectedSteerPrompts?.length
            ? { expectedSteerPrompts: [...this.externalWriteBaseline.expectedSteerPrompts] }
            : {}),
          hasTranscript: this.externalWriteBaseline.hasTranscript || preInspection.kind === "present",
          ...(this.externalWriteBaseline.initialReadFailed ? { initialReadFailed: true } : {}),
          ...(preInspection.kind === "present"
            ? {
                approvalUserInputCount: preInspection.snapshot.userInputs.length,
                approvalPlannerResponseCount: preInspection.snapshot.plannerResponseCount,
              }
            : {}),
        };
        if (preInspection.kind === "present") {
          this.externalWriteBaseline.hasTranscript = true;
        }
      }
    }

    const onUpstreamAbort = () => localAbort.abort();
    signal.addEventListener("abort", onUpstreamAbort, { once: true });
    this.pendingInteractions.set(requestKey, {
      flag,
      turn: boundTurn,
      abortController: localAbort,
      ...(approvalBaseline ? { baseline: approvalBaseline } : {}),
    });
    this.publishWaitingState(boundTurn);
    try {
      const response = await this.host.request(this.threadId, spec.method, spec.params, localAbort.signal);
      if (!isStillOwned() || !this.pendingInteractions.has(requestKey)) {
        return undefined;
      }
      if (boundTurn) {
        const postCheck = await this.checkExternalWriteConflict(boundTurn, {
          requireFresh: true,
          failClosedOnUnknown: true,
          approvalBaseline,
        });
        if (postCheck !== "ok" || !isStillOwned() || !this.pendingInteractions.has(requestKey)) {
          return undefined;
        }
      }
      return response;
    } catch {
      return undefined;
    } finally {
      signal.removeEventListener("abort", onUpstreamAbort);
      this.pendingInteractions.delete(requestKey);
      const sameActiveTurn = !boundTurn || (this.currentTurn === boundTurn && !boundTurn.finished);
      if (sameActiveTurn && this.currentTurn && !this.currentTurn.finished && !this.externalWriteConflict) {
        this.publishWaitingState(boundTurn);
      }
    }
  }

  private async inspectTranscript(poll = false): Promise<TranscriptSnapshotResult> {
    if (!this.host.inspectTranscriptState) {
      return { kind: "missing" };
    }
    try {
      const raw = await this.host.inspectTranscriptState(this.threadId, poll);
      return normalizeTranscriptInspection(raw);
    } catch (error) {
      return {
        kind: "error",
        reason: "transcript_inspect_error",
        error: error instanceof Error ? error.message : String(error),
      };
    }
  }

  private startExternalWriteMonitor(boundTurn: LiveTurn): void {
    this.stopExternalWriteMonitor();
    if (!this.host.inspectTranscriptState) return;
    const pollMs = this.host.externalWritePollMs ?? DEFAULT_EXTERNAL_WRITE_POLL_MS;
    if (pollMs <= 0) return;
    this.externalWriteTimer = setInterval(() => {
      void this.checkExternalWriteConflict(boundTurn);
    }, pollMs);
    this.externalWriteTimer.unref?.();
  }

  private stopExternalWriteMonitor(): void {
    if (this.externalWriteTimer) {
      clearInterval(this.externalWriteTimer);
      this.externalWriteTimer = undefined;
    }
  }

  private triggerExternalWriteFailure(
    boundTurn: LiveTurn,
    boundTurnId: string,
    message: string,
    reason: string,
  ): void {
    if (this.currentTurn !== boundTurn || boundTurn.finished) return;
    if (!this.externalWriteConflict) {
      this.externalWriteConflict = message;
    }
    logger.info("agy.concurrent_write.detected", {
      thread: this.threadId,
      turn: boundTurnId,
      reason,
    });
    this.stopExternalWriteMonitor();
    for (const entry of [...this.pendingInteractions.values()]) {
      if (entry.turn === boundTurn) {
        entry.abortController.abort();
      }
    }
    // 复用中断的超时退役机制，但保留外部冲突的失败语义。
    this.cancelPendingPrompt?.();
  }

  private async checkExternalWriteConflict(
    boundTurn: LiveTurn,
    options: { requireFresh?: boolean; failClosedOnUnknown?: boolean; approvalBaseline?: ExternalWriteBaseline } = {},
  ): Promise<ExternalWriteCheckResult> {
    if (this.currentTurn !== boundTurn || boundTurn.finished) {
      return "ok";
    }
    if (this.externalWriteConflict) return "conflict";
    const baseline = this.externalWriteBaseline;
    if (!baseline || !this.host.inspectTranscriptState) {
      return "ok";
    }

    const boundTurnId = boundTurn.id;
    if (baseline.initialReadFailed || options.approvalBaseline?.initialReadFailed) {
      if (options.failClosedOnUnknown) {
        this.triggerExternalWriteFailure(boundTurn, boundTurnId, EXTERNAL_WRITE_VERIFY_UNKNOWN_MESSAGE, "initial_transcript_inspect_error");
      }
      return "unknown";
    }

    // 用单调递增序号判定“本次检查是否严格晚于请求发起”，绝不依赖毫秒级墙钟（C12）。
    const requestedSeq = ++this.externalWriteCheckSeq;
    while (true) {
      const inFlight = this.externalWriteCheckInFlight;
      if (!inFlight || inFlight.turn !== boundTurn) {
        break;
      }
      const existingResult = await inFlight.promise;
      if (this.currentTurn !== boundTurn || boundTurn.finished) {
        return "ok";
      }
      if (existingResult === "conflict") {
        return "conflict";
      }
      if (existingResult === "unknown") {
        if (options.failClosedOnUnknown) {
          this.triggerExternalWriteFailure(boundTurn, boundTurnId, EXTERNAL_WRITE_VERIFY_UNKNOWN_MESSAGE, "transcript_inspect_unknown");
        }
        return "unknown";
      }
      if (!options.requireFresh || inFlight.seq > requestedSeq) {
        return "ok";
      }
    }

    const runSeq = ++this.externalWriteCheckSeq;
    const runCheck = async (): Promise<ExternalWriteCheckResult> => {
      const inspection = await this.inspectTranscript(!options.failClosedOnUnknown && !options.requireFresh);
      if (this.currentTurn !== boundTurn || boundTurn.finished) {
        return "ok";
      }
      if (inspection.kind === "error") {
        if (options.failClosedOnUnknown) {
          this.triggerExternalWriteFailure(boundTurn, boundTurnId, EXTERNAL_WRITE_VERIFY_UNKNOWN_MESSAGE, inspection.reason);
        }
        return "unknown";
      }
      const currentBaseline = this.externalWriteBaseline ?? baseline;
      const expectedTranscript =
        currentBaseline.hasTranscript === true
        || options.approvalBaseline?.hasTranscript === true
        || [...this.pendingInteractions.values()].some((entry) => entry.turn === boundTurn && entry.baseline?.hasTranscript === true);
      if (expectedTranscript && inspection.kind === "missing") {
        if (options.failClosedOnUnknown) {
          this.triggerExternalWriteFailure(boundTurn, boundTurnId, EXTERNAL_WRITE_VERIFY_UNKNOWN_MESSAGE, "transcript_missing_unexpectedly");
        }
        return "unknown";
      }
      if (inspection.kind === "missing") {
        return "ok";
      }
      const current = inspection.snapshot;
      const baselinesToCheck: ExternalWriteBaseline[] = [currentBaseline];
      if (options.approvalBaseline) {
        baselinesToCheck.push(options.approvalBaseline);
      }
      for (const entry of this.pendingInteractions.values()) {
        if (entry.turn === boundTurn && entry.baseline) {
          baselinesToCheck.push(entry.baseline);
        }
      }
      for (const candidateBaseline of baselinesToCheck) {
        const detection = detectExternalConcurrentWrite(candidateBaseline, current);
        if (detection.detected) {
          this.triggerExternalWriteFailure(
            boundTurn,
            boundTurnId,
            EXTERNAL_WRITE_CONFLICT_MESSAGE,
            detection.reason ?? "external_write",
          );
          return "conflict";
        }
      }
      // 本地多工具回合正常推进也会增加 plannerResponseCount；仅在观测到独立外部进程 PID 时才将其视为外部冲突（C12 round4）。
      const plannerIncreasedDuringApproval = baselinesToCheck.some(
        (b) => b.approvalPlannerResponseCount !== undefined && current.plannerResponseCount > b.approvalPlannerResponseCount,
      );
      if (plannerIncreasedDuringApproval && this.host.externalActivity) {
        const ext = await this.host.externalActivity(this.threadId, { bypassProcessCache: true }).catch(() => undefined);
        if (this.currentTurn !== boundTurn || boundTurn.finished) {
          return "ok";
        }
        if (ext?.holderPid != null) {
          this.triggerExternalWriteFailure(
            boundTurn,
            boundTurnId,
            EXTERNAL_WRITE_CONFLICT_MESSAGE,
            "external_holder_during_pending_approval",
          );
          return "conflict";
        }
      }
      if (this.externalWriteBaseline) {
        this.externalWriteBaseline.hasTranscript = true;
      }
      return "ok";
    };

    const promise = runCheck();
    const entry = { turn: boundTurn, seq: runSeq, promise };
    this.externalWriteCheckInFlight = entry;
    try {
      return await promise;
    } finally {
      if (this.externalWriteCheckInFlight === entry) {
        this.externalWriteCheckInFlight = undefined;
      }
    }
  }

  private async readRoster(): Promise<SwarmSnapshot> {
    if (!this.host.swarmRoster) return { availability: "missing", members: [] };
    return this.host.swarmRoster(this.threadId, this.appDataDirName)
      .catch(() => ({ availability: "unreadable" as const, members: [] }));
  }

  private async awaitSwarmBackgroundWork(turn: LiveTurn, signal: AbortSignal, client: AcpClient): Promise<void> {
    const clock = this.host.swarmClock ?? {
      now: () => performance.now(),
      pause: (signal: AbortSignal) => wait(SWARM_BACKGROUND_POLL_MS, undefined, { signal, ref: false }),
    };
    const started = clock.now();
    let missingSince: number | undefined;
    while (!signal.aborted && !turn.explicitlyInterrupted && !this.externalWriteConflict && !turn.finished) {
      const roster = await this.readRoster();
      if (turn.finished || signal.aborted || turn.explicitlyInterrupted || this.externalWriteConflict) return;
      turn.registerKnownChildren(roster.members, "refresh");
      if (!turn.hasBackgroundWork()) return;
      if (client.isClosed) {
        turn.endTracking("processExit");
        throw new Error("Antigravity disconnected during background work.");
      }
      const now = clock.now();
      if (now - started >= SWARM_BACKGROUND_MAX_WAIT_MS) {
        turn.endTracking("timeout");
        throw new Error("Timed out while confirming Antigravity background work. Refresh to check member status.");
      }
      // 名单可能在 add 回执后才创建，也可能短暂读到半写文件。只在无活动证据时降级。
      if (!turn.needsRosterConfirmation(roster.members)) {
        missingSince = undefined;
      } else if (now - (missingSince ??= now) >= 3 * SWARM_BACKGROUND_POLL_MS) {
        const confirmed = new Set(roster.members.filter((m) => m.memberStatus !== "unknown").map((m) => m.conversationId));
        turn.endTracking("rosterUnavailable", confirmed);
        if (!turn.hasBackgroundWork()) return;
      }
      await clock.pause(signal).catch((error) => {
        if (!signal.aborted) throw error;
      });
    }
  }

  private scheduleIdleClose(): void {
    this.cancelIdleClose();
    if (this.host.idleCloseMs <= 0) return;
    this.idleTimer = setTimeout(() => {
      if (!this.isBusy()) {
        void this.closeClient();
      }
    }, this.host.idleCloseMs);
    this.idleTimer.unref?.();
  }

  private cancelIdleClose(): void {
    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = undefined;
    }
  }

  private async closeClient(): Promise<void> {
    this.detachSessionHandlers();
    const client = this.client;
    this.client = undefined;
    this.appliedMode = undefined;
    this.sessionModels = new SessionModels();
    if (!client || client.isClosed) return;
    if (this.threadId) {
      await client.sessionClose(this.threadId).catch(() => {});
    }
  }
}
