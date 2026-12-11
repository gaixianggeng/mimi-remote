import { readFile } from "node:fs/promises";
import path from "node:path";
import type { CollabAgentStatus } from "@mimi/appserver-kit/protocol/codex/v2/CollabAgentStatus.ts";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import type { AgySessionOrigin } from "./env.ts";
import { isSafeSessionId, resolveAgyDataPaths } from "./env.ts";
import type { AcpToolState } from "./tools.ts";

const NATIVE_ID = /^[A-Za-z0-9-]{1,64}$/;
const MAX_MEMBERS_FILE_BYTES = 512 * 1024;

export const AGY_SWARM_TOOLS = new Set(["swarm", "post_message", "read_board", "swarm_wait"] as const);
export type AgySwarmToolName = "swarm" | "post_message" | "read_board" | "swarm_wait";

const LEGACY_SWARM_TITLE_TO_TOOL = new Map<string, AgySwarmToolName>([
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

export type AgySwarmMember = {
  conversationId: string;
  name: string;
  role: string;
  status: CollabAgentStatus;
  statusMessage: string;
  killed: boolean;
  parked: boolean;
  stopped: boolean;
  working: boolean;
  awaitingApproval: boolean;
};

function isRecord(value: unknown): value is Record<string, unknown> {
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

export function swarmAddChildSessionId(state: AcpToolState): string | undefined {
  const output = state.rawOutput;
  if (!isRecord(output) || typeof output.conversation_id !== "string") return undefined;
  const id = output.conversation_id.trim();
  return NATIVE_ID.test(id) ? id : undefined;
}

export function swarmAddChildSessionIds(state: AcpToolState): string[] {
  const single = swarmAddChildSessionId(state);
  const output = state.rawOutput;
  const ids: string[] = [];
  if (single) ids.push(single);
  if (isRecord(output) && Array.isArray(output.conversation_ids)) {
    for (const entry of output.conversation_ids) {
      if (typeof entry !== "string") continue;
      const id = entry.trim();
      if (NATIVE_ID.test(id) && !ids.includes(id)) ids.push(id);
    }
  }
  if (Array.isArray(state.rawInput?.tasks)) {
    for (const task of state.rawInput.tasks) {
      if (!isRecord(task)) continue;
      const id =
        typeof task.conversation_id === "string"
          ? task.conversation_id.trim()
          : typeof task.child_session_id === "string"
            ? task.child_session_id.trim()
            : "";
      if (NATIVE_ID.test(id) && !ids.includes(id)) ids.push(id);
    }
  }
  return ids;
}

export function swarmWorkerLabel(state: AcpToolState, childId: string, index = 0): string {
  const name = cleanHandle(state.rawInput?.name);
  if (name) {
    const count = swarmAddChildSessionIds(state).length;
    return count > 1 ? `@${name}-${index + 1}` : `@${name}`;
  }
  return `@${childId.slice(0, 8)}`;
}

/**
 * 解析 agy 1.5.x 复用到 coordinator 的 worker 前缀 toolCallId：`<childSessionId>:<bareId>`。
 * 优先命中已知成员集合；swarm 已激活时，对「不同于根会话且符合 NATIVE_ID」的前缀也接受，
 * 以便 worker 工具早于 members.json / add 完成到达时仍能 demux。
 */
export function parseAgyChildToolCallId(
  rawToolCallId: string,
  knownChildSessionIds: ReadonlySet<string>,
  options?: { rootSessionId?: string; swarmActive?: boolean },
): { childSessionId: string; bareToolCallId: string } | undefined {
  const trimmed = rawToolCallId.trim();
  const splitAt = trimmed.indexOf(":");
  if (splitAt <= 0 || splitAt >= trimmed.length - 1) return undefined;
  const childSessionId = trimmed.slice(0, splitAt);
  const bareToolCallId = trimmed.slice(splitAt + 1);
  if (!NATIVE_ID.test(childSessionId) || !bareToolCallId.trim()) return undefined;
  if (options?.rootSessionId && childSessionId === options.rootSessionId) return undefined;
  if (knownChildSessionIds.has(childSessionId)) {
    return { childSessionId, bareToolCallId };
  }
  if (options?.swarmActive) {
    return { childSessionId, bareToolCallId };
  }
  return undefined;
}

export function swarmMemberActivityMessage(state: AcpToolState): string {
  const title = state.title?.trim();
  if (title) return title;
  const kind = state.kind?.trim();
  if (kind) return kind;
  return "Working";
}

export function collabStatusForTool(state: AcpToolState, stillRunning: boolean): CollabAgentStatus {
  if (state.status === "failed") return "errored";
  if (state.status === "completed") return "completed";
  if (!stillRunning) return "completed";
  return "running";
}

export function buildSwarmCollabItem(params: {
  itemId: string;
  senderThreadId: string;
  childIds: string[];
  labels: Record<string, string>;
  status: "inProgress" | "completed" | "failed" | "interrupted";
  prompt?: string | null;
  model?: string | null;
  activityByChild?: Record<string, { status: CollabAgentStatus; message: string | null }>;
}): ThreadItem {
  const agentsStates: { [key: string]: { status: CollabAgentStatus; message: string | null } } = {};
  for (const childId of params.childIds) {
    const activity = params.activityByChild?.[childId];
    agentsStates[childId] = {
      status: activity?.status ?? (params.status === "failed" ? "errored" : params.status === "completed" ? "completed" : "running"),
      message: activity?.message ?? params.labels[childId] ?? null,
    };
  }
  return {
    type: "collabAgentToolCall",
    id: params.itemId,
    tool: "spawnAgent",
    status: params.status,
    senderThreadId: params.senderThreadId,
    receiverThreadIds: params.childIds,
    prompt: params.prompt ?? null,
    model: params.model ?? null,
    reasoningEffort: null,
    agentsStates,
  };
}

function brainRoot(origin: AgySessionOrigin, env: NodeJS.ProcessEnv): string {
  const paths = resolveAgyDataPaths(env);
  return path.join(origin === "other" ? paths.otherAppDataRoot : paths.appDataRoot, "brain");
}

function memberStatus(member: {
  killed: boolean;
  parked: boolean;
  stopped: boolean;
  working: boolean;
}): CollabAgentStatus {
  if (member.killed || member.stopped) return "errored";
  if (member.working) return "running";
  if (member.parked) return "completed";
  return "completed";
}

function memberMessage(member: {
  name: string;
  role: string;
  killed: boolean;
  parked: boolean;
  stopped: boolean;
  working: boolean;
}): string {
  const handle = member.name.startsWith("@") ? member.name : `@${member.name}`;
  if (member.killed) return `${handle} cancelled`;
  if (member.stopped) return `${handle} stopped`;
  if (member.working) return `${handle} running`;
  if (member.parked) return `${handle} waiting`;
  return `${handle} completed`;
}

export async function readAgySwarmMembers(params: {
  rootSessionId: string;
  origin: AgySessionOrigin;
  env?: NodeJS.ProcessEnv;
}): Promise<AgySwarmMember[]> {
  const { rootSessionId, origin, env = process.env } = params;
  if (!isSafeSessionId(rootSessionId) || !NATIVE_ID.test(rootSessionId)) return [];
  const filePath = path.join(
    brainRoot(origin, env),
    rootSessionId,
    ".system_generated",
    "swarm",
    "members.json",
  );
  let raw: string;
  try {
    const handle = Bun.file(filePath);
    if (!(await handle.exists())) return [];
    if (handle.size > MAX_MEMBERS_FILE_BYTES) return [];
    raw = await handle.text();
  } catch {
    try {
      raw = await readFile(filePath, "utf8");
    } catch {
      return [];
    }
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return [];
  }
  if (!isRecord(parsed) || !isRecord(parsed.members)) return [];

  const out: AgySwarmMember[] = [];
  for (const [name, entry] of Object.entries(parsed.members)) {
    if (!isRecord(entry)) continue;
    const conversationId =
      typeof entry.conversation_id === "string" ? entry.conversation_id.trim() : "";
    if (!NATIVE_ID.test(conversationId) || conversationId === rootSessionId) continue;
    const role = typeof entry.role === "string" && entry.role.trim() ? entry.role.trim() : "worker";
    if (role === "coordinator") continue;
    const killed =
      entry.killed === true || entry.desired_state === "KILLED" || entry.phase === "KILLED";
    const stopped = entry.desired_state === "STOPPED" || entry.phase === "STOPPED";
    const parked = entry.wake_mode === "mentions" || entry.wake_mode === "anything";
    const working =
      !killed
      && entry.wake_mode === "working"
      && (entry.desired_state === undefined || entry.desired_state === "RUNNING")
      && (entry.phase === undefined || entry.phase === "RUNNING");
    const member = {
      conversationId,
      name: name.trim() || conversationId.slice(0, 8),
      role,
      killed,
      parked,
      stopped,
      working,
      awaitingApproval: false,
    };
    out.push({
      ...member,
      status: memberStatus(member),
      statusMessage: memberMessage(member),
    });
  }
  return out;
}

export function swarmMembersHaveBackgroundWork(members: readonly AgySwarmMember[]): boolean {
  return members.some((member) => member.working || member.awaitingApproval);
}

export function attributionPrefix(memberLabel: string): string {
  const handle = memberLabel.startsWith("@") ? memberLabel : `@${memberLabel}`;
  return `[Swarm ${handle}]`;
}

export function withSwarmApprovalAttribution(
  title: string | undefined,
  memberLabel: string | undefined,
): string | undefined {
  if (!memberLabel) return title;
  const prefix = attributionPrefix(memberLabel);
  const base = title?.trim() || "Request approval";
  if (base.startsWith(prefix)) return base;
  return `${prefix} ${base}`;
}

/** 把磁盘花名册投影为最后一回合的 collabAgentToolCall，供重连/冷读恢复成员状态。 */
export async function appendSwarmRosterToTurns(params: {
  rootSessionId: string;
  origin: AgySessionOrigin;
  turns: Turn[];
  env?: NodeJS.ProcessEnv;
}): Promise<Turn[]> {
  const members = await readAgySwarmMembers({
    rootSessionId: params.rootSessionId,
    origin: params.origin,
    env: params.env,
  });
  if (members.length === 0 || params.turns.length === 0) return params.turns;
  const childIds = members.map((member) => member.conversationId);
  const labels = Object.fromEntries(
    members.map((member) => [
      member.conversationId,
      member.name.startsWith("@") ? member.name : `@${member.name}`,
    ]),
  );
  const activityByChild = Object.fromEntries(
    members.map((member) => [
      member.conversationId,
      { status: member.status, message: member.statusMessage },
    ]),
  );
  const anyRunning = members.some((member) => member.working || member.awaitingApproval);
  const last = params.turns[params.turns.length - 1]!;
  const rosterItem = buildSwarmCollabItem({
    itemId: `${params.rootSessionId}:swarm-roster`,
    senderThreadId: params.rootSessionId,
    childIds,
    labels,
    status: anyRunning ? "inProgress" : "completed",
    activityByChild,
  });
  const withoutOldRoster = last.items.filter((item) => item.id !== rosterItem.id);
  const nextLast: Turn = {
    ...last,
    items: [...withoutOldRoster, rosterItem],
    status: anyRunning && last.status === "completed" ? "inProgress" : last.status,
  };
  return [...params.turns.slice(0, -1), nextLast];
}
