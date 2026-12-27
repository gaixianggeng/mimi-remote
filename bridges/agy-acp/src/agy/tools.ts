import { createHash } from "node:crypto";
import type { JsonValue } from "@mimi/appserver-kit/protocol/codex/serde_json/JsonValue.ts";
import type { CommandAction } from "@mimi/appserver-kit/protocol/codex/v2/CommandAction.ts";
import type { FileUpdateChange } from "@mimi/appserver-kit/protocol/codex/v2/FileUpdateChange.ts";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { AcpPlanEntry, AcpToolCallContent, AcpToolCallLocation, AcpToolCallStatus } from "../acp/types.ts";
import {
  buildSwarmCollabItem,
  dispatchFacts,
  memberProjection,
  identifyAgySwarmTool,
  isAgySubagentLaunchTool,
  normalizeAgySwarmToolState,
  swarmAddChildSessionIds,
} from "./swarm.ts";

const SAFE_TOOL_CALL_ID = /^[A-Za-z0-9._-]{1,80}$/;

/**
 * 基于稳定原生 toolCallId 构造与顺序无关的确定性工具项目 ID（B15/C05）。
 * 审批先到、多工具交错或 ACP 回放顺序与实时不一致时，同一原生工具始终映射到同一 ID。
 */
export function stableToolItemId(turnId: string, rawToolCallId: string): string {
  const trimmed = rawToolCallId.trim();
  const token = SAFE_TOOL_CALL_ID.test(trimmed)
    ? trimmed
    : createHash("sha256").update(trimmed).digest("hex").slice(0, 16);
  return `${turnId}:tool:${token}`;
}

export function toolItemFingerprint(item: ThreadItem): string | undefined {
  if (item.type === "commandExecution") {
    const cmd = item.command.replace(/\s+/g, " ").trim();
    return cmd ? `cmd:${cmd}` : undefined;
  }
  if (item.type === "fileChange") {
    const paths = item.changes
      .map((change) => change.path.trim().replace(/\/+$/, ""))
      .filter(Boolean)
      .sort();
    return paths.length > 0 ? `file:${paths.join("|")}` : undefined;
  }
  if (item.type === "dynamicToolCall") {
    const name = item.tool.trim();
    return name ? `dyn:${name}` : undefined;
  }
  return undefined;
}

function normalizeOutputForFingerprint(text: string | null | undefined): string {
  if (!text) return "";
  return text.replace(/\r\n/g, "\n").trim();
}

/**
 * 基于工具结果内容生成规范化输出指纹，用于在无原生 toolCallId 的 transcript 冷读中
 * 精确区分同命令逆序完成的多个调用（B15/C05）。
 */
export function toolItemOutputFingerprint(item: ThreadItem): string | undefined {
  if (item.type === "commandExecution") {
    const out = normalizeOutputForFingerprint(item.aggregatedOutput);
    if (!out) return undefined;
    return createHash("sha256").update(`cmd-out:${item.status}:${out}`).digest("hex").slice(0, 16);
  }
  if (item.type === "fileChange") {
    const diffs = item.changes
      .map((change) => `${change.path.trim().replace(/\/+$/, "")}:${normalizeOutputForFingerprint(change.diff)}`)
      .filter((entry) => !entry.endsWith(":"))
      .sort();
    if (diffs.length === 0) return undefined;
    return createHash("sha256").update(`file-out:${item.status}:${diffs.join("\n")}`).digest("hex").slice(0, 16);
  }
  if (item.type === "dynamicToolCall") {
    const texts = (item.contentItems ?? [])
      .map((entry) => (entry.type === "inputText" ? normalizeOutputForFingerprint(entry.text) : ""))
      .filter(Boolean);
    if (texts.length === 0) return undefined;
    return createHash("sha256").update(`dyn-out:${item.status}:${texts.join("\n")}`).digest("hex").slice(0, 16);
  }
  return undefined;
}

export interface AcpToolState {
  nativeToolCallId?: string;
  confirmedReceivers?: string[];
  toolCallId: string;
  title?: string;
  kind?: string;
  status?: AcpToolCallStatus;
  content?: AcpToolCallContent[];
  locations?: AcpToolCallLocation[];
  rawInput?: Record<string, unknown>;
  rawOutput?: unknown;
}

// Swarm / xcodebuild 等长跑工具常产出远大于 16KB 的日志；保留更多正文，
// 仍设硬顶避免单条事件撑爆手机端与 WS 帧。截断文案必须可读。
const MAX_TOOL_OUTPUT_CHARS = 256 * 1024;
const MAX_DIFF_CHARS = 64 * 1024;
const MAX_ARG_STRING_CHARS = 8 * 1024;

function truncateText(text: string, limit: number): string {
  if (text.length <= limit) return text;
  return `${text.slice(0, limit)}\n…（内容过长，已截断 ${text.length - limit} 字符）`;
}

function sanitizeToolArguments(raw: Record<string, unknown> | undefined): Record<string, unknown> {
  if (!raw) return {};
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(raw)) {
    if (typeof v === "string") {
      out[k] = truncateText(v, MAX_ARG_STRING_CHARS);
    } else if (Array.isArray(v)) {
      out[k] = v.slice(0, 20).map((entry) => (typeof entry === "string" ? truncateText(entry, MAX_ARG_STRING_CHARS) : entry));
    } else {
      out[k] = v;
    }
  }
  return out;
}

function baseName(filePath: string): string {
  return filePath.split(/[\\/]/).filter(Boolean).pop() ?? "file";
}

function unifiedHunk(oldText: string, newText: string): string {
  const removed = oldText === "" ? [] : oldText.split("\n");
  const added = newText === "" ? [] : newText.split("\n");
  const body = [...removed.map((line) => `-${line}`), ...added.map((line) => `+${line}`)].join("\n");
  return truncateText(`@@ -1,${removed.length} +1,${added.length} @@\n${body}\n`, MAX_DIFF_CHARS);
}

function strField(input: Record<string, unknown> | undefined, ...keys: string[]): string | undefined {
  if (!input) return undefined;
  for (const key of keys) {
    const val = input[key];
    if (typeof val === "string" && val.trim()) return val.trim();
  }
  return undefined;
}

export function extractDiffChanges(state: AcpToolState): FileUpdateChange[] {
  const diffs: FileUpdateChange[] = [];
  for (const part of state.content ?? []) {
    if (part.type === "diff" && part.path) {
      const oldText = part.oldText ?? "";
      const newText = part.newText ?? "";
      diffs.push({
        path: part.path,
        kind: part.oldText === null || part.oldText === undefined ? { type: "add" } : { type: "update", move_path: null },
        diff: unifiedHunk(oldText, newText),
      });
    }
  }
  if (diffs.length > 0) return diffs;

  const pathFromInput =
    strField(state.rawInput, "Path", "path", "file_path", "TargetFile") ?? state.locations?.[0]?.path;
  if (!pathFromInput) return [];
  if (state.kind === "delete") {
    return [{ path: pathFromInput, kind: { type: "delete" }, diff: "" }];
  }
  const oldStr = strField(state.rawInput, "Target", "old_string", "oldText") ?? "";
  const newStr = strField(state.rawInput, "Replacement", "Content", "new_string", "newText") ?? "";
  return [
    {
      path: pathFromInput,
      kind: oldStr === "" && state.rawInput?.Content !== undefined ? { type: "add" } : { type: "update", move_path: null },
      diff: unifiedHunk(oldStr, newStr),
    },
  ];
}

function extractTextOutput(state: AcpToolState): string | null {
  const chunks: string[] = [];
  for (const part of state.content ?? []) {
    if (part.type === "content" && part.content?.type === "text" && typeof part.content.text === "string") {
      chunks.push(part.content.text);
    }
  }
  if (chunks.length > 0) return truncateText(chunks.join("\n"), MAX_TOOL_OUTPUT_CHARS);
  if (typeof state.rawOutput === "string" && state.rawOutput.trim()) return truncateText(state.rawOutput, MAX_TOOL_OUTPUT_CHARS);
  if (state.rawOutput && typeof state.rawOutput === "object") {
    const out = (state.rawOutput as Record<string, unknown>).output;
    if (typeof out === "string" && out) return truncateText(out, MAX_TOOL_OUTPUT_CHARS);
  }
  return null;
}

function extractExitCode(state: AcpToolState): number | null {
  if (state.rawOutput && typeof state.rawOutput === "object") {
    const code = (state.rawOutput as Record<string, unknown>).exitCode;
    if (typeof code === "number" && Number.isInteger(code)) return code;
  }
  if (state.status === "completed") return 0;
  if (state.status === "failed") return 1;
  return null;
}

function commandStatusOf(status: AcpToolCallStatus | undefined, stillRunning: boolean) {
  if (status === "completed") return "completed" as const;
  if (status === "failed") return "failed" as const;
  return stillRunning ? ("inProgress" as const) : ("declined" as const);
}

function patchStatusOf(status: AcpToolCallStatus | undefined, stillRunning: boolean) {
  if (status === "completed") return "completed" as const;
  if (status === "failed") return "failed" as const;
  return stillRunning ? ("inProgress" as const) : ("declined" as const);
}

function dynamicStatusOf(status: AcpToolCallStatus | undefined, stillRunning: boolean) {
  if (status === "completed") return "completed" as const;
  if (status === "failed") return "failed" as const;
  return stillRunning ? ("inProgress" as const) : ("failed" as const);
}

export function mergeToolState(prev: AcpToolState | undefined, next: Partial<AcpToolState> & { toolCallId: string }): AcpToolState {
  if (!prev) {
    return { ...next };
  }
  // A launch can send receivers in several updates. Once terminal it cannot be
  // reopened by a replayed delta with the same native call ID.
  if ((prev.status === "completed" || prev.status === "failed" || prev.status === "cancelled")
      && isAgySubagentLaunchTool(prev)) return prev;
  const merged: AcpToolState = {
    toolCallId: next.toolCallId,
    title: next.title ?? prev.title,
    kind: next.kind ?? prev.kind,
    status: next.status ?? prev.status,
    content: next.content ?? prev.content,
    locations: next.locations ?? prev.locations,
    rawInput: next.rawInput ?? prev.rawInput,
    rawOutput: next.rawOutput ?? prev.rawOutput,
  };
  if (isAgySubagentLaunchTool(merged)) {
    const prior = swarmAddChildSessionIds(prev);
    if (merged.status === "failed" || merged.status === "cancelled") {
      // A later failure cannot retract receivers confirmed by an earlier
      // update. It also cannot establish new ones.
      merged.confirmedReceivers = prior;
    } else if (prior.length && next.rawOutput != null) {
      const output = typeof next.rawOutput === "object" ? next.rawOutput : {};
      const ids = new Set([...prior, ...swarmAddChildSessionIds(merged)]);
      merged.rawOutput = { ...output, conversation_id: undefined, conversation_ids: [...ids] };
    }
  }
  return merged;
}

export function acpToolToThreadItem(
  state: AcpToolState,
  cwd: string,
  stillRunning = true,
  senderThreadId?: string,
): ThreadItem {
  const normalized = normalizeAgySwarmToolState(state);
  if (isAgySubagentLaunchTool(normalized)) {
    const childIds = swarmAddChildSessionIds(normalized, senderThreadId);
    const terminal = normalized.status === "completed" || normalized.status === "failed" || normalized.status === "cancelled";
    // 尚无真实 conversation_id 时不写入可导航 receiver，避免留下 swarm-pending 幽灵成员。
    if (childIds.length > 0) {
      return buildSwarmCollabItem({
        itemId: normalized.toolCallId,
        senderThreadId: senderThreadId ?? "",
        agentsStates: Object.fromEntries(childIds.map((id) => [
          id, memberProjection(id, dispatchFacts(normalized, id, childIds.length === 1)),
        ])),
        status: normalized.status === "cancelled" || (!stillRunning && !terminal)
          ? "interrupted"
          : normalized.status === "failed"
            ? "failed"
            : terminal
              ? "completed"
              : "inProgress",
        prompt: childIds.length === 1 ? dispatchFacts(normalized, childIds[0]!, true).task ?? null : null,
        model: strField(
          (normalized.rawOutput && typeof normalized.rawOutput === "object"
            ? (normalized.rawOutput as Record<string, unknown>)
            : undefined) ?? normalized.rawInput,
          "model",
        ) ?? null,
      });
    }
  }

  const swarm = identifyAgySwarmTool(normalized);
  const kind = normalized.kind ?? "other";
  const hasDiff = (normalized.content ?? []).some((entry) => entry.type === "diff");

  if (kind === "edit" || kind === "delete" || kind === "move" || hasDiff) {
    return {
      type: "fileChange",
      id: normalized.toolCallId,
      changes: extractDiffChanges(normalized),
      status: patchStatusOf(normalized.status, stillRunning),
    };
  }

  if (kind === "execute" || kind === "read" || kind === "search") {
    const locPath = normalized.locations?.[0]?.path ?? strField(normalized.rawInput, "Path", "path", "file_path");
    const cmdLine =
      strField(normalized.rawInput, "CommandLine", "command")
      ?? normalized.title
      ?? (locPath ? `${kind} ${locPath}` : kind);
    const actions: CommandAction[] =
      kind === "read" && locPath
        ? [{ type: "read", command: cmdLine, name: baseName(locPath), path: locPath }]
        : kind === "search"
          ? [
              {
                type: "search",
                command: cmdLine,
                query: strField(normalized.rawInput, "query", "pattern", "Query") ?? cmdLine,
                path: locPath ?? null,
              },
            ]
          : [];
    return {
      type: "commandExecution",
      id: normalized.toolCallId,
      pluginId: null,
      scriptPath: null,
      command: cmdLine,
      cwd,
      processId: null,
      source: "agent",
      status: commandStatusOf(normalized.status, stillRunning),
      commandActions: actions,
      aggregatedOutput: extractTextOutput(normalized),
      exitCode: normalized.status === "completed" || normalized.status === "failed" ? extractExitCode(normalized) : null,
      durationMs: null,
    };
  }

  const output = extractTextOutput(normalized);
  const status = dynamicStatusOf(normalized.status, stillRunning);
  const toolName = swarm
    ? swarm.tool
    : normalized.title?.trim() || kind;
  return {
    type: "dynamicToolCall",
    id: normalized.toolCallId,
    namespace: swarm ? "antigravity.swarm" : "antigravity",
    tool: toolName,
    arguments: (sanitizeToolArguments(normalized.rawInput) as unknown) as JsonValue,
    status,
    contentItems: output ? [{ type: "inputText", text: output }] : null,
    success: status === "completed" ? true : status === "failed" ? false : null,
    durationMs: null,
  };
}

interface AgyPlanStep {
  step: string;
  status: "completed" | "inProgress" | "pending" | "unknown";
  priority?: string;
  rawStatus?: string;
}

// Only an explicit [] clears the current snapshot. Keep text for older clients.
export function agyPlanSnapshot(entries: readonly AcpPlanEntry[] | undefined) {
  if (!Array.isArray(entries)) return;
  const agyPlan: AgyPlanStep[] = [];
  for (const entry of entries) {
    if (!entry || typeof entry.content !== "string" || !entry.content.trim()
      || (entry.status !== undefined && typeof entry.status !== "string")
      || (entry.priority !== undefined && typeof entry.priority !== "string")) return;
    const raw = entry.status?.trim();
    const status = raw === "in_progress" ? "inProgress"
      : raw === "pending" || raw === "completed" ? raw : "unknown";
    const priority = entry.priority?.trim();
    agyPlan.push({
      step: entry.content.trim(), status,
      ...(priority ? { priority } : {}),
      ...(status === "unknown" && raw ? { rawStatus: raw } : {}),
    });
  }
  return { type: "plan" as const, text: formatPlanMarkdown(entries), agyPlan };
}

export function formatPlanMarkdown(entries: readonly AcpPlanEntry[]): string {
  return entries
    .map((entry) => {
      const mark = entry.status === "completed" ? "x" : entry.status === "in_progress" ? "-" : " ";
      return `- [${mark}] ${entry.content.trim()}`;
    })
    .filter((line) => line.length > 6)
    .join("\n");
}
