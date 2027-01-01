import os from "node:os";
import path from "node:path";
import { createHistoryHandlers } from "@mimi/appserver-kit/server/history.ts";
import type { InitializeResponse } from "@mimi/appserver-kit/protocol/codex/InitializeResponse.ts";
import type { OutboundFrame } from "@mimi/appserver-kit/rpc/frames.ts";
import { Router, type Handler, type Logger } from "@mimi/appserver-kit/server/router.ts";
import type { Session } from "@mimi/appserver-kit/session/session.ts";
import {
  AgyVersionGate,
  defaultProbeAgy,
  defaultSpawnAgyTransport,
  SharedReadonlyAcp,
  type ProbeAgy,
  type SpawnAgyTransport,
} from "./agy/binary.ts";
import { AgyCatalog, AgyHistoryStore, createAcpSessionBackend, type AgySessionBackend, type OtherListDiagnostic } from "./agy/catalog.ts";
import { acpCommandDiscovery, CommandCatalog, type DiscoverAgyCommands } from "./agy/commands.ts";
import { appDataDirForOrigin, defaultAgyExecutable } from "./agy/env.ts";
import { GitRepoIndex } from "./agy/git.ts";
import { hydrateItemEntries, hydrateTurns } from "./agy/historyMedia.ts";
import type { InspectExternalActivityOptions } from "./agy/transcript.ts";
import { summarizeTurn } from "./agy/history.ts";
import { acpModelDiscovery, ModelCatalog, type DiscoverAgyModels } from "./agy/models.ts";
import { AgyOverlay } from "./agy/overlay.ts";
import { AgyRateLimitCatalog, createCliRateLimitsFetcher, type FetchAgyRateLimits } from "./agy/rateLimits.ts";
import { AGY_ACCOUNT_PROBE_METHOD, AgyAccountSuspension } from "./agy/suspension.ts";
import { createAccountHandlers } from "./handlers/account.ts";
import { createCommandHandlers } from "./handlers/commands.ts";
import { createThreadHandlers } from "./handlers/threads.ts";
import { createTurnHandlers } from "./handlers/turns.ts";
import { ThreadManager } from "./runtime/manager.ts";
import { ADAPTER_NAME, ADAPTER_VERSION, MINIMUM_AGY_VERSION, USER_AGENT } from "./version.ts";

export interface CapabilityDeclaration {
  name: string;
  version: string;
  methods: string[];
  fullAccess: boolean;
  preserveThreadPermissions: boolean;
  agy: { minimumVersion: string };
}

const ACCEPTED_NOTIFICATIONS = ["initialized"];

export function capabilityDeclaration(router: Router): CapabilityDeclaration {
  const methods = [...router.methods().filter((method) => method !== AGY_ACCOUNT_PROBE_METHOD), ...ACCEPTED_NOTIFICATIONS].sort();
  return {
    name: ADAPTER_NAME,
    version: ADAPTER_VERSION,
    methods,
    fullAccess: true,
    preserveThreadPermissions: true,
    agy: { minimumVersion: MINIMUM_AGY_VERSION },
  };
}

export function defaultStateDir(env: NodeJS.ProcessEnv = process.env): string {
  if (env.MIMI_AGY_ADAPTER_STATE_DIR) return env.MIMI_AGY_ADAPTER_STATE_DIR;
  if (process.platform === "darwin") {
    return path.join(os.homedir(), "Library", "Application Support", "mimi-remote", "agy-adapter");
  }
  if (process.platform === "win32") {
    return path.join(env.APPDATA ?? path.join(os.homedir(), "AppData", "Roaming"), "mimi-remote", "agy-adapter");
  }
  return path.join(env.XDG_STATE_HOME ?? path.join(os.homedir(), ".local", "state"), "mimi-remote", "agy-adapter");
}

export interface AppOptions {
  stateDir?: string;
  log: Logger;
  agyExecutable?: () => string;
  spawnTransport?: SpawnAgyTransport;
  probeAgy?: ProbeAgy;
  sessionBackend?: AgySessionBackend;
  findExternalHolderPid?: InspectExternalActivityOptions["findExternalHolderPid"];
  discoverModels?: DiscoverAgyModels;
  discoverCommands?: DiscoverAgyCommands;
  fetchRateLimits?: FetchAgyRateLimits;
  env?: () => NodeJS.ProcessEnv;
  idleCloseMs?: number;
  externalWritePollMs?: number;
  steerHandoffTimeoutMs?: number;
  externalActivityPollMs?: number;
  transcriptGrowthThrottleMs?: number;
  transcriptWatchDebounceMs?: number;
  broadcast?: (frame: OutboundFrame, subscribers: Iterable<Session>) => void;
  onOtherListDiagnostic?: (diag: OtherListDiagnostic) => void;
  onAccountSuspended?: (generation: number) => void;
  startupAccountGeneration?: number;
  startupAccountSuspended?: boolean;
  startupAccountModelsSuspended?: boolean;
}

export interface App {
  router: Router;
  manager: ThreadManager;
  models: ModelCatalog;
  rateLimits: AgyRateLimitCatalog;
  close(): Promise<void>;
}

function tierNameFromSessionMeta(meta: Record<string, unknown> | undefined): string | undefined {
  const antigravity = meta?.antigravity;
  if (!antigravity || typeof antigravity !== "object") return undefined;
  const tier = (antigravity as Record<string, unknown>).tier;
  if (!tier || typeof tier !== "object") return undefined;
  const name = (tier as Record<string, unknown>).name;
  return typeof name === "string" && name.trim() ? name.trim() : undefined;
}

export function createApp(options: AppOptions): App {
  const env = options.env ?? (() => process.env);
  const stateDir = options.stateDir ?? defaultStateDir(env());
  const agyExecutable = options.agyExecutable ?? (() => defaultAgyExecutable(env()));
  const spawnTransport = options.spawnTransport ?? defaultSpawnAgyTransport;
  const agyGate = new AgyVersionGate(agyExecutable, options.probeAgy ?? defaultProbeAgy, env);
  const overlay = new AgyOverlay(path.join(stateDir, "overlay.json"));
  let closed = false;
  const git = new GitRepoIndex();
  const cliAppDataDir = appDataDirForOrigin("cli", env());
  const cliSuspension = new AgyAccountSuspension((generation) => {
    cliSharedAcp.retireForAccountRecheck();
    options.onAccountSuspended?.(generation);
  }, options.startupAccountGeneration, options.startupAccountSuspended, options.startupAccountModelsSuspended);
  const cliSharedAcp = new SharedReadonlyAcp(agyExecutable, spawnTransport, env, cliAppDataDir, undefined, cliSuspension);
  let managerRef: ThreadManager | undefined;
  const otherAppDataDir = appDataDirForOrigin("other", env());
  // Other 的错误只停用它自己的会话目录，不能令 CLI 账户的额度失效。
  const otherSuspension = otherAppDataDir === cliAppDataDir ? cliSuspension : new AgyAccountSuspension(() => {
    otherSharedAcp.retireForAccountRecheck();
    options.log("agy other account probe category=tos_suspended");
  });
  const otherSharedAcp = new SharedReadonlyAcp(
    agyExecutable, spawnTransport, env, otherAppDataDir,
    () => managerRef?.hasBusyTurnInDirectory(otherAppDataDir) ?? false,
    otherSuspension,
  );
  let catalogRef: AgyCatalog | undefined;
  let historyRef: AgyHistoryStore | undefined;
  const backend =
    options.sessionBackend ??
    createAcpSessionBackend(
      cliSharedAcp,
      otherSharedAcp,
      env,
      (sessionId) => {
        const runtime = managerRef?.get(sessionId);
        return runtime?.isBusy() === true || runtime?.hasLiveProcess() === true;
      },
      options.onOtherListDiagnostic,
      undefined,
      options.findExternalHolderPid,
    );

  const discoverModels = options.discoverModels ?? acpModelDiscovery(cliSharedAcp);
  const models = new ModelCatalog({ discover: discoverModels, log: options.log });

  const commands = new CommandCatalog({
    discover: options.discoverCommands ?? acpCommandDiscovery(cliSharedAcp),
    live: (cwd) => managerRef?.liveCommands(cwd),
    log: options.log,
  });

  const rateLimits = new AgyRateLimitCatalog({
    fetch: options.fetchRateLimits ?? createCliRateLimitsFetcher(agyExecutable, env, undefined, () => agyGate.ensure()),
    log: options.log,
    accountSuspension: cliSuspension,
    onUpdated: (snapshot) => managerRef?.broadcast("account/rateLimits/updated", { rateLimits: snapshot }),
  });

  const originFor = (appDataDirName?: string): "other" | "cli" =>
    otherAppDataDir !== cliAppDataDir && appDataDirName === otherAppDataDir ? "other" : "cli";
  const sharedAcpFor = (appDataDirName?: string) =>
    otherSuspension !== cliSuspension && originFor(appDataDirName) === "other" ? otherSharedAcp : cliSharedAcp;
  const manager = new ThreadManager({
    swarmRoster: (sessionId, appDataDirName) => backend.swarmRoster?.(sessionId, originFor(appDataDirName))
      ?? Promise.resolve({ availability: "missing", members: [] }),
    acquireClient: (appDataDirName, replaySessionId) => sharedAcpFor(appDataDirName).acquire({ trackTurn: true, replaySessionId }),
    releaseClient: (client, appDataDirName) => sharedAcpFor(appDataDirName).release(client),
    retireClient: (client, appDataDirName) => sharedAcpFor(appDataDirName).retire(client),
    ...(options.idleCloseMs !== undefined ? { idleCloseMs: options.idleCloseMs } : {}),
    ...(options.externalWritePollMs !== undefined ? { externalWritePollMs: options.externalWritePollMs } : {}),
    ...(options.steerHandoffTimeoutMs !== undefined ? { steerHandoffTimeoutMs: options.steerHandoffTimeoutMs } : {}),
    ...(options.externalActivityPollMs !== undefined ? { externalActivityPollMs: options.externalActivityPollMs } : {}),
    ...(options.transcriptGrowthThrottleMs !== undefined ? { transcriptGrowthThrottleMs: options.transcriptGrowthThrottleMs } : {}),
    ...(options.transcriptWatchDebounceMs !== undefined ? { transcriptWatchDebounceMs: options.transcriptWatchDebounceMs } : {}),
    ...(options.broadcast ? { broadcast: options.broadcast } : {}),
    log: options.log,
    onSessionOpen: (open) => {
      models.observeSessionOpen(open);
      rateLimits.observePlanType(tierNameFromSessionMeta(open._meta));
    },
    onAvailableCommands: (cwd, cmds) => commands.observeLiveCommands(cwd, cmds),
    onOwnTurnWatermark: (threadId, watermark) => overlay.setEphemeralOwnTurnWatermark(threadId, watermark),
    onTurnPersisted: (threadId, patch) => {
      if (closed) return;
      catalogRef?.invalidate();
      historyRef?.invalidate(threadId);
      if (patch.turnAttemptUpdate || patch.turnOutcome) {
        rateLimits.invalidateAfterTurn();
      }
      void overlay.recordSession(threadId, patch).catch((err) => {
        options.log(`overlay.recordSession failed thread=${threadId}: ${err instanceof Error ? err.message : String(err)}`);
      });
    },
    reserveTurnAttempt: (threadId, info) => overlay.reserveTurnAttempt(threadId, info),
    projectReplay: (threadId, nativeTurns) => history.projectHistory(threadId, nativeTurns),
    historyForResume: (threadId, cwd, appDataDirName, roster, previous) =>
      history.historyForResume(threadId, cwd, originFor(appDataDirName), roster, previous),
    existingTurnCount: (threadId, cwd, appDataDirName) =>
      historyRef?.persistedTurnCount(threadId, cwd, originFor(appDataDirName)) ?? Promise.resolve(0),
    existingTurnInfo: (threadId, cwd, appDataDirName) =>
      historyRef?.persistedTurnInfo(threadId, cwd, originFor(appDataDirName))
      ?? Promise.resolve({ nativeTurnCount: 0, maxTurnOrdinal: 0 }),
    hasCustomTitle: (threadId) => Boolean(overlay.get(threadId)?.customTitle?.trim()),
    inspectTranscriptState: (threadId, poll) => catalogRef?.transcriptStateDetailed(threadId, poll) ?? Promise.resolve({ kind: "missing" as const }),
    externalActivity: (threadId, opts) => catalogRef?.externalActivity(threadId, opts) ?? Promise.resolve(undefined),
  });
  managerRef = manager;

  const catalog = new AgyCatalog({
    backend,
    git,
    overlay,
    inMemorySessions: () => manager.inMemorySessionSnapshots(originFor),
  });
  catalogRef = catalog;
  const history: AgyHistoryStore = new AgyHistoryStore(
    catalog,
    backend,
    (sessionId) => manager.liveTurns(sessionId),
    (turnId) => manager.clientIdForTurn(turnId),
    (sessionId, turnId) => overlay.getTurnOutcome(sessionId, turnId),
    (sessionId) => overlay.getTurnAttempts(sessionId),
    (sessionId, turnId) => overlay.getToolMappings(sessionId, turnId),
  );
  historyRef = history;

  const activeTurnId = (threadId: string) => manager.get(threadId)?.activeTurnId;
  const threads = createThreadHandlers(catalog, history, {
    activeTurnId,
    agyModel: (threadId) => manager.get(threadId)?.agyModel,
    hasLiveProcess: (threadId) => manager.get(threadId)?.hasLiveProcess() ?? false,
    loadedThreadIds: () => manager.loadedThreadIds(),
    onExternalActivity: (threadId, info) => manager.observeExternalActivity(threadId, info),
  });
  const historyHandlers = createHistoryHandlers(
    history,
    summarizeTurn,
    (threadId) => activeTurnId(threadId) !== undefined,
    async (threadId) => Boolean((await catalog.externalActivity(threadId))?.externallyBusy),
  );
  const turns = createTurnHandlers({
    manager, catalog, history, overlay, agyGate, env,
    assertNewSessionAvailable: () => cliSuspension.assertAvailable(),
  });
  const account = createAccountHandlers(models, () => rateLimits.read());
  const commandHandlers = createCommandHandlers(commands);

  const initialize: Handler = (): InitializeResponse => ({
    userAgent: USER_AGENT,
    codexHome: stateDir,
    platformFamily: process.platform === "win32" ? "windows" : "unix",
    platformOs: process.platform === "darwin" ? "macos" : process.platform,
  });

  const handlers = new Map<string, Handler>([
    // 仅宿主通过常驻适配器的本机连接调用。网关白名单和能力声明均不公开此方法。
    [AGY_ACCOUNT_PROBE_METHOD, (params) => {
      const { generation, recoveryGeneration, suspended, quotaOnly, alignOnly } =
        (params as { generation?: number; recoveryGeneration?: number; suspended?: boolean; quotaOnly?: boolean; alignOnly?: boolean } | null) ?? {};
      // 即使暂停尚未同步，宿主读取缓存时也不能触发 /usage。
      if (quotaOnly === true) return { rateLimits: rateLimits.cachedOrUnavailable() };
      if (typeof generation !== "number" || !Number.isSafeInteger(generation) || generation < 0) return {};
      if (alignOnly === true) {
        cliSuspension.syncGeneration(generation);
        return { generation: cliSuspension.generation, suspensionSource: cliSuspension.source };
      }
      if (suspended === true) {
        if (generation >= cliSuspension.generation) {
          cliSuspension.syncGeneration(generation);
          cliSuspension.report(generation, "models");
        }
        return { generation: cliSuspension.generation };
      }
      if (suspended !== false) return {};
      if (otherSuspension !== cliSuspension && otherSuspension.suspended) {
        otherSharedAcp.retireForAccountRecheck(true);
        otherSuspension.recheck(otherSuspension.generation + 1);
      }
      if (cliSuspension.suspended) {
        if (generation > 0) {
          const target =
            typeof recoveryGeneration === "number" && Number.isSafeInteger(recoveryGeneration) && recoveryGeneration > generation
              ? recoveryGeneration
              : generation;
          const nextGeneration = Math.max(target, cliSuspension.generation + 1);
          const recheckAcp = cliSuspension.source === "acp";
          cliSharedAcp.retireForAccountRecheck(true);
          rateLimits.clearAccountCache();
          cliSuspension.recheck(nextGeneration);
          // models 可以正常而 ACP 已停用，复查也需要走一次 ACP。
          if (recheckAcp) void discoverModels().catch(() => {});
          return { generation: nextGeneration };
        }
        return { generation: cliSuspension.generation };
      }
      // 健康同账户刷新保留已有共享 ACP 客户端与有效代次，仅在需要时单调对齐代次编号。
      if (generation > 0) {
        cliSuspension.syncGeneration(generation);
      }
      return { generation: cliSuspension.generation };
    }],
    ["initialize", initialize],
    ["thread/list", (params) => threads.list(params)],
    ["thread/read", (params) => threads.read(params)],
    ["thread/loaded/list", () => threads.loaded()],
    ["thread/turns/list", async (params) => {
      const page = await historyHandlers.turns(params);
      return { ...page, data: await hydrateTurns(page.data) };
    }],
    ["thread/items/list", async (params) => {
      const page = await historyHandlers.items(params);
      return { ...page, data: await hydrateItemEntries(page.data) };
    }],
    ["thread/start", (params, context) => turns.threadStart(params, context)],
    ["thread/resume", (params, context) => turns.threadResume(params, context)],
    ["thread/fork", (params, context) => turns.threadFork(params, context)],
    ["turn/start", (params, context) => turns.turnStart(params, context)],
    ["turn/steer", (params, context) => turns.turnSteer(params, context)],
    ["turn/interrupt", (params) => turns.turnInterrupt(params)],
    ["thread/name/set", (params) => turns.threadSetName(params)],
    ["model/list", () => account.modelList()],
    ["slashCommand/list", (params) => commandHandlers.list(params)],
    ["account/rateLimits/read", () => account.rateLimitsRead()],
  ]);

  return {
    router: new Router(handlers, options.log),
    manager,
    models,
    rateLimits,
    async close() {
      await Promise.allSettled([manager.closeAll(), cliSharedAcp.close(), otherSharedAcp.close()]);
      closed = true;
      rateLimits.close();
      await overlay.flush().catch(() => {});
    },
  };
}
