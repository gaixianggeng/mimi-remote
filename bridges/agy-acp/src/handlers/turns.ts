import { realpath } from "node:fs/promises";
import type { UserInput } from "@mimi/appserver-kit/protocol/codex/v2/UserInput.ts";
import { ErrorCode, RpcError } from "@mimi/appserver-kit/rpc/frames.ts";
import type { RequestContext } from "@mimi/appserver-kit/server/router.ts";
import type { AgyCatalog, AgyHistoryStore, SessionRecord } from "../agy/catalog.ts";
import { appDataDirForOrigin } from "../agy/env.ts";
import { directoryExists } from "../agy/git.ts";
import type { AgyOverlay } from "../agy/overlay.ts";
import { isAgySuspension } from "../agy/suspension.ts";
import type { ThreadManager } from "../runtime/manager.ts";
import {
  collaborationModeName,
  hasExplicitPermissionParams,
  permissionMetaFor,
  persistedPermissionsFor,
  runSettingsFor,
} from "../runtime/settings.ts";
import type { ThreadRuntime } from "../runtime/threadRuntime.ts";
import { errorText } from "../util/logging.ts";
import { desktopOwnerSummary, toThread, type AdapterThread } from "./threads.ts";

function normalizeAcpAuthError(error: unknown): unknown {
  if (isAgySuspension(error)) return error;
  const text = errorText(error).toLowerCase();
  if (
    text.includes("authentication required")
    || text.includes("please sign in")
    || text.includes("not logged in")
    || text.includes("credentials expired")
  ) {
    return new RpcError(
      ErrorCode.invalidParams,
      "Antigravity CLI is not signed in. Please run `agy` in Terminal on your computer to sign in, then try again.",
      { code: "agy_authentication_required", loginCommand: "agy" },
    );
  }
  return error;
}

type Params = Record<string, unknown>;

export interface TurnHandlerDeps {
  manager: ThreadManager;
  catalog: AgyCatalog;
  history: AgyHistoryStore;
  overlay: AgyOverlay;
  agyGate: { ensure(): Promise<string> };
  assertNewSessionAvailable?: () => void;
  env?: () => NodeJS.ProcessEnv;
}

function asParams(value: unknown): Params {
  if (value && typeof value === "object" && !Array.isArray(value)) return value as Params;
  throw RpcError.invalidParams("params 必须是对象");
}

function requireString(params: Params, key: string, method: string): string {
  const value = params[key];
  if (typeof value !== "string" || !value.trim()) throw RpcError.invalidParams(`${method}.${key} 不能为空`);
  return value.trim();
}

function inputOf(params: Params, method: string): UserInput[] {
  if (!Array.isArray(params.input) || params.input.length === 0) {
    throw RpcError.invalidParams(`${method}.input 不能为空`);
  }
  return params.input as UserInput[];
}

function newRecord(threadId: string, cwd: string): SessionRecord {
  const now = Math.floor(Date.now() / 1000);
  return { id: threadId, cwd, cwdMissing: false, name: null, preview: "", createdAt: now, updatedAt: now, gitBranch: null, path: null, archived: false, origin: "cli" };
}

function sessionResponse(thread: AdapterThread, runtime: ThreadRuntime, params: Params) {
  const settings = runtime.currentSettings;
  const meta = permissionMetaFor(settings.executionPolicy, runtime.effectiveMode);
  const hasExplicit = hasExplicitPermissionParams(params);
  return {
    thread: { ...thread, agyModel: runtime.agyModel },
    model: settings.model ?? "",
    modelProvider: "google",
    serviceTier: null,
    disabledPluginIds: [],
    cwd: runtime.cwd,
    instructionSources: [],
    approvalPolicy: hasExplicit ? (params.approvalPolicy ?? meta.approvalPolicy) : meta.approvalPolicy,
    approvalsReviewer: hasExplicit ? (params.approvalsReviewer ?? meta.approvalsReviewer) : meta.approvalsReviewer,
    sandbox: meta.sandbox,
    reasoningEffort: settings.effort ?? null,
    permissionProfile: { type: "disabled" },
    activePermissionProfile: null,
  };
}

export function createTurnHandlers(deps: TurnHandlerDeps) {
  const { manager, catalog, history, overlay } = deps;

  async function openExisting(threadId: string, cwd: string | undefined, params: Params) {
    await overlay.load();
    const existingRuntime = manager.get(threadId);
    const env = deps.env?.() ?? process.env;
    // 活跃回合可能持有正在回收的 CLI 进程。恢复必须先能接手待审批请求。
    const record = (existingRuntime?.isBusy()
      ? await catalog.getForRuntime(
          threadId,
          existingRuntime,
          existingRuntime.appDataDirName === appDataDirForOrigin("other", env) ? "other" : "cli",
        )
      : await catalog.get(threadId)) ?? (existingRuntime ? newRecord(threadId, existingRuntime.cwd) : undefined);
    if (!record) {
      throw RpcError.invalidParams(`找不到 Antigravity 会话 ${threadId}`);
    }
    const explicitPermissions = hasExplicitPermissionParams(params);
    const savedPermissions = overlay.get(threadId)?.permissions;
    const baseSettings = runSettingsFor(params);
    const initialSettings =
      !explicitPermissions && savedPermissions
        ? {
            ...baseSettings,
            mode: savedPermissions.mode,
            executionPolicy: savedPermissions.executionPolicy,
          }
        : baseSettings;
    const preserveExistingMode = !explicitPermissions && !savedPermissions;
    const runtime = manager.openExisting(
      threadId,
      cwd ?? record.cwd,
      initialSettings,
      record.name,
      appDataDirForOrigin(record.origin, env),
      { createdAt: record.createdAt, updatedAt: record.updatedAt },
      preserveExistingMode,
    );
    return { record, runtime };
  }

  return {
    async threadStart(raw: unknown, context: RequestContext) {
      const params = asParams(raw);
      const cwd = requireString(params, "cwd", "thread/start");
      deps.assertNewSessionAvailable?.();
      await deps.agyGate.ensure();
      const startSettings = runSettingsFor(params);
      let runtime: ThreadRuntime;
      try {
        runtime = await manager.createNew(cwd, startSettings);
      } catch (error) {
        throw normalizeAcpAuthError(error);
      }
      catalog.invalidate();
      await overlay.recordSession(runtime.threadId, {
        cwd,
        createdAt: runtime.createdAt,
        updatedAt: runtime.updatedAt,
        permissions: persistedPermissionsFor(params, startSettings.executionPolicy),
      });
      manager.subscribe(runtime.threadId, context.session);
      const thread = toThread(newRecord(runtime.threadId, cwd), [], {
        canAcceptDirectInput: true,
        status: runtime.activeTurnId ? { type: "active", activeFlags: [] } : { type: "idle" },
      });
      return sessionResponse(thread, runtime, params);
    },

    async threadFork(raw: unknown, context: RequestContext) {
      const params = asParams(raw);
      const sourceId = requireString(params, "threadId", "thread/fork");
      const cwd = requireString(params, "cwd", "thread/fork");
      if (params.lastTurnId !== undefined || params.forkPoint !== undefined || params.cursor !== undefined) {
        throw RpcError.invalidParams("Antigravity 仅支持复制完整的 CLI 会话。");
      }
      deps.assertNewSessionAvailable?.();
      await deps.agyGate.ensure();
      const settings = runSettingsFor({});
      const runtime = await manager.forkCli(sourceId, cwd, settings, async () => {
        const source = await catalog.get(sourceId);
        if (!source || source.origin !== "cli" || !source.cwd || source.cwdMissing || !(await directoryExists(cwd)) ||
            await realpath(cwd) !== await realpath(source.cwd)) {
          throw RpcError.invalidParams("只允许在原工作区复制 Antigravity CLI 会话。");
        }
        if ((await catalog.externalActivity(sourceId, { bypassProcessCache: true }))?.externallyBusy) {
          throw RpcError.invalidParams("当前会话仍在电脑上运行，请等待结束后再复制。");
        }
      });
      catalog.invalidate();
      await overlay.recordSession(runtime.threadId, {
        cwd, forkedFromId: sourceId, createdAt: runtime.createdAt, updatedAt: runtime.updatedAt,
        permissions: persistedPermissionsFor({}, settings.executionPolicy),
      });
      manager.subscribe(runtime.threadId, context.session);
      return sessionResponse(toThread({ ...newRecord(runtime.threadId, cwd), forkedFromId: sourceId }), runtime, {});
    },

    async threadResume(raw: unknown, context: RequestContext) {
      const params = asParams(raw);
      const threadId = requireString(params, "threadId", "thread/resume");
      const cwd = typeof params.cwd === "string" && params.cwd.trim() ? params.cwd.trim() : undefined;
      const { record, runtime } = await openExisting(threadId, cwd, params);
      const ext = runtime.activeTurnId ? undefined : await catalog.externalActivity(threadId, { bypassProcessCache: true });
      manager.subscribe(threadId, context.session, ext);
      const live = runtime.activeTurnId
        ? { canAcceptDirectInput: true, status: { type: "active" as const, activeFlags: [] } }
        : ext?.externallyBusy
          ? {
              canAcceptDirectInput: false,
              status: { type: "active" as const, activeFlags: [] },
              claudeOwner: desktopOwnerSummary(ext.mtimeMs, ext.holderPid ?? null),
            }
          : { canAcceptDirectInput: true, status: { type: "idle" as const } };
      const preview = await catalog.resolveListPreview(record);
      const thread = toThread(preview === record.preview ? record : { ...record, preview }, [], live);
      return {
        ...sessionResponse(thread, runtime, params),
        collaborationMode: null,
        turnsBackwardsCursor: null,
        itemsBackwardsCursor: null,
      };
    },

    async turnStart(raw: unknown, context: RequestContext) {
      const params = asParams(raw);
      const threadId = requireString(params, "threadId", "turn/start");
      const input = inputOf(params, "turn/start");
      await deps.agyGate.ensure();
      const cwd = typeof params.cwd === "string" && params.cwd.trim() ? params.cwd.trim() : undefined;
      const runtime = manager.get(threadId) ?? (await openExisting(threadId, cwd, params)).runtime;
      if (!(await directoryExists(runtime.cwd))) {
        throw RpcError.invalidParams(
          "The original workspace directory for this session no longer exists on your computer (it may have been moved or deleted). History remains available read-only.",
        );
      }
      if (!runtime.isBusy()) {
        const ext = await catalog.externalActivity(threadId, { bypassProcessCache: true });
        if (ext?.externallyBusy) {
          throw RpcError.invalidParams(
            "Another Antigravity process on this computer is currently active on this session. Wait for it to finish and refresh before sending.",
          );
        }
      }
      manager.subscribe(threadId, context.session);
      const settings = runSettingsFor(params);
      const explicitPermissions = hasExplicitPermissionParams(params);
      const persisted = explicitPermissions ? persistedPermissionsFor(params, settings.executionPolicy) : undefined;
      const planMode = collaborationModeName(params.collaborationMode) === "plan";
      try {
        manager.assertNotForking(threadId);
        const turn = await runtime.startTurn({
          input,
          clientUserMessageId: typeof params.clientUserMessageId === "string" ? params.clientUserMessageId : null,
          preservePermissions: !explicitPermissions,
          planMode,
          settings: {
            ...(settings.model ? { model: settings.model } : {}),
            ...(settings.effort ? { effort: settings.effort } : {}),
            ...(persisted ? { mode: persisted.mode, executionPolicy: persisted.executionPolicy } : {}),
          },
        });
        if (persisted) {
          await overlay.recordSession(threadId, { permissions: persisted });
        }
        history.invalidate(threadId);
        return { turn };
      } catch (error) {
        history.invalidate(threadId);
        throw normalizeAcpAuthError(error);
      }
    },

    async turnSteer(raw: unknown, context: RequestContext) {
      const params = asParams(raw);
      const threadId = requireString(params, "threadId", "turn/steer");
      const expectedTurnId = requireString(params, "expectedTurnId", "turn/steer");
      const input = inputOf(params, "turn/steer");
      const runtime = manager.get(threadId);
      if (!runtime?.isBusy()) {
        const ext = await catalog.externalActivity(threadId, { bypassProcessCache: true });
        if (ext?.externallyBusy) {
          throw new RpcError(
            ErrorCode.invalidParams,
            "Another Antigravity process on this computer is currently active on this session and cannot be steered remotely. Wait for it to finish and refresh.",
            { accepted: false, reason: "owned_elsewhere" },
          );
        }
        throw new RpcError(ErrorCode.invalidParams, `Antigravity 会话 ${threadId} 当前没有运行中的回合`, {
          accepted: false,
          reason: "no_active_turn",
        });
      }
      manager.subscribe(threadId, context.session);
      try {
        return await runtime.steerTurn({
          expectedTurnId,
          input,
          clientUserMessageId: typeof params.clientUserMessageId === "string" ? params.clientUserMessageId : null,
        });
      } catch (error) {
        throw normalizeAcpAuthError(error);
      }
    },

    async turnInterrupt(raw: unknown) {
      const params = asParams(raw);
      const threadId = requireString(params, "threadId", "turn/interrupt");
      const runtime = manager.get(threadId);
      if (!runtime?.isBusy()) {
        const ext = await catalog.externalActivity(threadId, { bypassProcessCache: true });
        if (ext?.externallyBusy) {
          throw RpcError.invalidParams(
            "Another Antigravity process on this computer is currently active on this session and cannot be interrupted remotely. Wait for it to finish and refresh.",
          );
        }
        return {};
      }
      const turnId = typeof params.turnId === "string" && params.turnId.trim() ? params.turnId.trim() : undefined;
      return runtime.interrupt(turnId);
    },

    async threadSetName(raw: unknown) {
      const params = asParams(raw);
      const threadId = requireString(params, "threadId", "thread/name/set");
      const name = typeof params.name === "string" ? params.name.trim() : "";
      if (!name) {
        throw RpcError.invalidParams("thread/name/set.name 不能为空");
      }
      const record = await catalog.get(threadId);
      if (!record) {
        throw RpcError.invalidParams(`找不到 Antigravity 会话 ${threadId}`);
      }
      await overlay.setCustomTitle(threadId, name);
      catalog.invalidate();
      manager.titleChanged(threadId, name);
      return {};
    },
  };
}
