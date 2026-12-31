import { open } from "node:fs/promises";
import path from "node:path";
import type { CollabAgentStatus } from "@mimi/appserver-kit/protocol/codex/v2/CollabAgentStatus.ts";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { AgySessionOrigin } from "./env.ts";
import { isSafeSessionId, resolveAgyDataPaths } from "./env.ts";
import type { AcpToolState } from "./tools.ts";

const NATIVE_ID = /^[A-Za-z0-9-]{1,64}$/;
const MAX_MEMBERS_FILE_BYTES = 512 * 1024;

export const AGY_SWARM_TOOLS = new Set(["swarm", "post_message", "read_board", "swarm_wait"] as const);
export type AgySwarmToolName = "swarm" | "post_message" | "read_board" | "swarm_wait";

const LEGACY_SWARM_TITLE_TO_TOOL = new Map<string, AgySwarmToolName>([
  ["swarm", "swarm"],
  ["read_board", "read_board"],
  ["post_message", "post_message"],
  ["swarm_wait", "swarm_wait"],
  ["Running swarm", "swarm"],
  ["Run swarm?", "swarm"],
  ["Run swarm", "swarm"],
  ["Running post_message", "post_message"],
  ["Run post_message?", "post_message"],
  ["Run post_message", "post_message"],
  ["Running read_board", "read_board"],
  ["Run read_board?", "read_board"],
  ["Run read_board", "read_board"],
  ["Running swarm_wait", "swarm_wait"],
  ["Run swarm_wait?", "swarm_wait"],
  ["Run swarm_wait", "swarm_wait"],
]);

const SUBAGENT_TITLES = new Set([
  "start_subagent",
  "invoke_subagent",
  "Run start_subagent",
  "Running start_subagent",
  "Run start_subagent?",
  "Running invoke_subagent",
  "Run invoke_subagent?",
  "Run invoke_subagent",
]);

export type AgySwarmIdentity = {
  tool: AgySwarmToolName;
  action?: string;
  mcp: boolean;
};

export type MemberStatus = "dispatched" | "running" | "parked" | "stopped" | "completed" | "failed" | "cancelled" | "unknown";

export interface MemberFacts {
  nickname?: string;
  role?: string;
  task?: string;
  activity?: string;
  activityStatus?: string;
  result?: string;
  resultSourceItemId?: string;
  selected?: boolean;
  memberStatus: MemberStatus;
  statusSource: "dispatch" | "roster" | "tool" | "interrupt" | "timeout" | "processExit" | "rosterUnavailable" | "failure";
  dispatchItemId?: string;
}

export interface AgySwarmMember {
  conversationId: string;
  name: string;
  role?: string;
  task?: string;
  result?: string;
  memberStatus: MemberStatus;
}

export type SwarmSnapshot = {
  availability: "available" | "missing" | "unreadable";
  members: AgySwarmMember[];
};

export const TASK_PREVIEW_LIMIT = 256;

export function preview(value: unknown, limit = TASK_PREVIEW_LIMIT): string | undefined {
  if (typeof value !== "string") return undefined;
  const text = value.trim();
  return text.length > limit ? text.slice(0, limit) + "…" : text || undefined;
}

export function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function cleanHandle(value: unknown): string {
  return typeof value === "string" ? value.trim().replace(/^@/, "") : "";
}

function cleanChannel(value: unknown): string {
  return typeof value === "string" ? value.trim().replace(/^#/, "") : "";
}

function readMeta(state: AcpToolState): Record<string, unknown> | undefined {
  const meta = state.rawInput?._meta;
  if (isRecord(meta)) return meta;
  return undefined;
}

function isSwarmToolName(value: unknown): value is AgySwarmToolName {
  return typeof value === "string" && AGY_SWARM_TOOLS.has(value as AgySwarmToolName);
}

export function identifyAgySwarmTool(state: AcpToolState): AgySwarmIdentity | undefined {
  const meta = readMeta(state);
  const mcp = Boolean(meta && meta.is_mcp_tool_call === true);
  const antigravity = isRecord(meta?.antigravity) ? meta.antigravity : undefined;
  const swarmMeta = isRecord(antigravity?.swarm) ? antigravity.swarm : undefined;
  const metaTool = swarmMeta?.tool;
  const title = state.title?.trim();
  const tool = isSwarmToolName(metaTool)
    ? metaTool
    : title
      ? LEGACY_SWARM_TITLE_TO_TOOL.get(title)
      : undefined;
  if (!tool) return undefined;

  const kind = state.kind;
  if ((tool === "swarm" || tool === "post_message") && kind !== undefined && kind !== "other") {
    return undefined;
  }
  if (tool === "read_board" && kind !== undefined && kind !== "other" && kind !== "read") {
    return undefined;
  }
  if (tool === "swarm_wait" && kind !== undefined && kind !== "other" && kind !== "think") {
    return undefined;
  }

  const metaAction = typeof swarmMeta?.action === "string" ? swarmMeta.action.trim() : "";
  const inputAction = typeof state.rawInput?.action === "string" ? state.rawInput.action.trim() : "";
  const action = metaAction || inputAction || undefined;
  return { tool, mcp, ...(action ? { action } : {}) };
}

export function isAgySubagentLaunchTool(state: AcpToolState): boolean {
  const kind = state.kind;
  if (kind !== undefined && kind !== "other") return false;
  const swarm = identifyAgySwarmTool(state);
  if (swarm) {
    if (swarm.mcp || swarm.tool !== "swarm") return false;
    return swarm.action?.toLowerCase() === "add";
  }
  const title = state.title?.trim();
  if (!title || !SUBAGENT_TITLES.has(title)) return false;
  const meta = readMeta(state);
  return !(meta && meta.is_mcp_tool_call === true);
}

// 成功回执可能只有提示文案，成员身份稍后才写入名单。显式返回的
// 非空编号仍由 swarmAddChildSessionIds 校验，不能把无效编号当成派发。
export function lacksSwarmReceiver(output: unknown): boolean {
  if (!isRecord(output)) return true;
  const ids = output.conversation_ids;
  return output.conversation_id == null && (ids == null || (Array.isArray(ids) && ids.length === 0));
}

export function formatAgySwarmToolTitle(
  tool: AgySwarmToolName,
  action: string | undefined,
  rawInput: Record<string, unknown> | undefined,
): { kind: string; title: string } {
  const name = cleanHandle(rawInput?.name);
  const channel = cleanChannel(rawInput?.channel);
  switch (tool) {
    case "swarm": {
      switch (action?.toLowerCase()) {
        case "add": {
          const tasks = Array.isArray(rawInput?.tasks) ? rawInput.tasks.length : 0;
          const n = typeof rawInput?.n === "number" && Number.isFinite(rawInput.n) ? Math.trunc(rawInput.n) : 0;
          const count = Math.max(tasks, n);
          if (count > 1 && name) return { kind: "other", title: `Add ${count} swarm workers (@${name}-1..${count})` };
          if (count > 1) return { kind: "other", title: `Add ${count} swarm workers` };
          return { kind: "other", title: name ? `Add swarm worker @${name}` : "Add swarm worker" };
        }
        case "kill":
          return { kind: "other", title: name ? `Stop swarm worker @${name}` : "Stop swarm worker" };
        case "status":
          return { kind: "other", title: "Check swarm status" };
        case "models":
          return { kind: "other", title: "List swarm models" };
        case "model": {
          const model = typeof rawInput?.model === "string" ? rawInput.model.trim() : "";
          if (name && model) return { kind: "other", title: `Switch @${name} model to ${model}` };
          if (name) return { kind: "other", title: `Switch swarm model for @${name}` };
          if (model) return { kind: "other", title: `Switch swarm model to ${model}` };
          return { kind: "other", title: "Switch swarm model" };
        }
        case "title": {
          const title = typeof rawInput?.title === "string" ? rawInput.title.trim() : "";
          return { kind: "other", title: title ? `Set swarm title "${title}"` : "Set swarm title" };
        }
        case "channel": {
          const op = typeof rawInput?.op === "string" ? rawInput.op.trim() : "";
          if (op && channel) return { kind: "other", title: `Swarm channel ${op} #${channel}` };
          return { kind: "other", title: op ? `Swarm channel ${op}` : "Manage swarm channels" };
        }
        case "join": {
          const swarm = typeof rawInput?.swarm === "string" ? rawInput.swarm.trim() : "";
          return { kind: "other", title: swarm ? `Join swarm ${swarm}` : "Join swarm" };
        }
        default:
          return { kind: "other", title: "Run swarm" };
      }
    }
    case "post_message":
      return {
        kind: "other",
        title: channel && channel !== "main" ? `Post to #${channel}` : "Post to swarm board",
      };
    case "read_board":
      if (rawInput?.status === true) return { kind: "other", title: "Read swarm status" };
      return {
        kind: "other",
        title: channel && channel !== "main" && channel !== "*" ? `Read #${channel}` : "Read swarm board",
      };
    case "swarm_wait":
      return { kind: "think", title: "Wait for swarm board" };
  }
}

export function normalizeAgySwarmToolState(state: AcpToolState): AcpToolState {
  const swarm = identifyAgySwarmTool(state);
  if (!swarm || swarm.mcp) return state;
  const presentation = formatAgySwarmToolTitle(swarm.tool, swarm.action, state.rawInput);
  const existingMeta = isRecord(state.rawInput?._meta) ? state.rawInput._meta : {};
  const existingAntigravity = isRecord(existingMeta.antigravity) ? existingMeta.antigravity : {};
  return {
    ...state,
    kind: presentation.kind,
    title: presentation.title,
    rawInput: {
      ...(state.rawInput ?? {}),
      _meta: {
        ...existingMeta,
        antigravity: {
          ...existingAntigravity,
          swarm: {
            tool: swarm.tool,
            ...(swarm.action ? { action: swarm.action } : {}),
          },
        },
      },
    },
  };
}

// 只有上游确认的目标才可作为 receiver。请求中的 tasks 只是分工说明。
export function swarmAddChildSessionIds(state: AcpToolState, sender?: string): string[] {
  if (!isAgySubagentLaunchTool(state)) return [];
  if (state.status === "failed" || state.status === "cancelled") {
    return state.confirmedReceivers?.filter(id => id !== sender && NATIVE_ID.test(id)) ?? [];
  }
  const output = state.rawOutput;
  if (!isRecord(output)) return [];
  const ids = new Set<string>();
  const multiple = Array.isArray(output.conversation_ids) ? output.conversation_ids : [];
  for (const id of [output.conversation_id, ...multiple]) {
    if (typeof id === "string" && NATIVE_ID.test(id) && id !== sender) ids.add(id);
  }
  return [...ids];
}

export function dispatchFacts(state: AcpToolState, childId: string, single: boolean): MemberFacts {
  const input = state.rawInput;
  const task = Array.isArray(input?.tasks) ? input.tasks.find((entry) => isRecord(entry)
    && (entry.conversation_id === childId || entry.child_session_id === childId)) : undefined;
  const singleAssignment = single && !Array.isArray(input?.tasks) && state.status === "completed";
  const assignment = isRecord(task) ? task : singleAssignment ? input : undefined;
  const handle = cleanHandle(assignment?.name);
  return {
    memberStatus: "dispatched",
    statusSource: "dispatch",
    dispatchItemId: state.toolCallId,
    nickname: handle ? "@" + preview(handle, 80) : undefined,
    task: preview(assignment?.task ?? assignment?.prompt ?? assignment?.Prompt),
    role: preview(assignment?.role, 80),
  };
}

// 单凭字符串前缀（例如普通工具的命名空间）不授予子会话身份。
export function parseAgyChildToolCallId(
  rawToolCallId: string,
  knownChildSessionIds: ReadonlySet<string>,
  rootSessionId: string,
): { childSessionId: string; bareToolCallId: string } | undefined {
  const splitAt = rawToolCallId.indexOf(":");
  if (splitAt <= 0) return undefined;
  const childSessionId = rawToolCallId.slice(0, splitAt);
  const bareToolCallId = rawToolCallId.slice(splitAt + 1);
  if (!bareToolCallId.trim() || rootSessionId === childSessionId || !knownChildSessionIds.has(childSessionId)) {
    return undefined;
  }
  return { childSessionId, bareToolCallId };
}

const legacyStatus: Record<MemberStatus, CollabAgentStatus> = {
  running: "running", dispatched: "pendingInit", parked: "pendingInit", stopped: "shutdown",
  completed: "completed", failed: "errored", cancelled: "interrupted", unknown: "notFound",
};

export function memberProjection(id: string, facts: MemberFacts, pendingApprovalCount = 0) {
  const label = facts.nickname || "@" + id.slice(0, 8);
  const detail = pendingApprovalCount ? "awaiting approval"
    : facts.memberStatus === "running" && facts.activity ? facts.activity : facts.memberStatus;
  return {
    ...facts,
    pendingApprovalCount,
    status: legacyStatus[facts.memberStatus],
    message: label + " " + detail,
  };
}

export function buildSwarmCollabItem(params: {
  itemId: string;
  senderThreadId: string;
  status: "inProgress" | "completed" | "failed" | "interrupted";
  prompt?: string | null;
  model?: string | null;
  agentsStates: Record<string, ReturnType<typeof memberProjection>>;
}): ThreadItem {
  return {
    type: "collabAgentToolCall",
    id: params.itemId,
    tool: "spawnAgent",
    status: params.status,
    senderThreadId: params.senderThreadId,
    receiverThreadIds: Object.keys(params.agentsStates),
    prompt: params.prompt ?? null,
    model: params.model ?? null,
    reasoningEffort: null,
    agentsStates: params.agentsStates,
  };
}

function memberStatus(entry: Record<string, unknown>): MemberStatus {
  const phase = entry.phase;
  if (entry.killed === true || entry.desired_state === "KILLED" || phase === "KILLED"
    || phase === "CANCELLED" || phase === "CANCELED") return "cancelled";
  if (phase === "FAILED" || phase === "ERROR") return "failed";
  if (phase === "COMPLETED" || phase === "DONE") return "completed";
  if (entry.desired_state === "STOPPED" || phase === "STOPPED") return "stopped";
  if (entry.wake_mode === "mentions" || entry.wake_mode === "anything") return "parked";
  if (entry.wake_mode === "working" && (entry.desired_state === undefined || entry.desired_state === "RUNNING")
    && (phase === undefined || phase === "RUNNING")) return "running";
  return "unknown";
}

export async function readAgySwarmRoster(params: {
  rootSessionId: string;
  origin: AgySessionOrigin;
  env?: NodeJS.ProcessEnv;
}): Promise<SwarmSnapshot> {
  const { rootSessionId, origin, env = process.env } = params;
  const unavailable: SwarmSnapshot = { availability: "unreadable", members: [] };
  if (!isSafeSessionId(rootSessionId) || !NATIVE_ID.test(rootSessionId)) return unavailable;
  const paths = resolveAgyDataPaths(env);
  const root = origin === "other" ? paths.otherAppDataRoot : paths.appDataRoot;
  const filePath = path.join(root, "brain", rootSessionId, ".system_generated", "swarm", "members.json");
  let parsed: unknown;
  try {
    const file = await open(filePath, "r");
    try {
      const stat = await file.stat();
      if (!stat.isFile() || stat.size > MAX_MEMBERS_FILE_BYTES) return unavailable;
      const raw = Buffer.alloc(stat.size + 1);
      const { bytesRead } = await file.read(raw, 0, raw.length, 0);
      if (bytesRead !== stat.size) return unavailable;
      parsed = JSON.parse(raw.toString("utf8", 0, bytesRead));
    } finally {
      await file.close();
    }
  } catch (error) {
    return isRecord(error) && error.code === "ENOENT" ? { availability: "missing", members: [] } : unavailable;
  }
  if (!isRecord(parsed) || !isRecord(parsed.members)) return unavailable;
  const members = new Map<string, AgySwarmMember>();
  for (const [name, entry] of Object.entries(parsed.members)) {
    if (!isRecord(entry)) continue;
    const conversationId = entry.conversation_id;
    if (typeof conversationId !== "string" || !NATIVE_ID.test(conversationId) || conversationId === rootSessionId) continue;
    const role = preview(entry.role, 80);
    if (role?.toLowerCase() === "coordinator") continue;
    members.set(conversationId, {
      conversationId,
      name: preview(cleanHandle(name), 80) ?? conversationId.slice(0, 8),
      role,
      memberStatus: memberStatus(entry),
      task: preview(entry.task),
      result: preview(entry.result, 512),
    });
  }
  return { availability: "available", members: [...members.values()] };
}

export function withSwarmApprovalAttribution(
  title: string | undefined,
  memberLabel: string | undefined,
): string | undefined {
  if (!memberLabel) return title;
  const prefix = "[Swarm " + (memberLabel.startsWith("@") ? memberLabel : "@" + memberLabel) + "]";
  const base = title?.trim() || "Request approval";
  if (base.startsWith(prefix)) return base;
  return prefix + " " + base;
}
