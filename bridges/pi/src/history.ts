import { createHash } from "node:crypto";
import { appendFileSync, createReadStream, existsSync, lstatSync, readFileSync, realpathSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import { RpcError } from "@mimi/appserver-kit/rpc/frames.ts";
import { readLines } from "@mimi/appserver-kit/rpc/lines.ts";
import { base, threadId, type Registration } from "./registration.ts";

export type Wire = Record<string, any>;

// Never forward the Pi model object: it also carries transport settings.
export function modelInfo(model: Wire | undefined, source: "live" | "history" | "default") {
  if (typeof model?.id !== "string" || !model.id.trim()) return undefined;
  return { id: model.id.trim(), source,
    name: typeof model.name === "string" ? model.name.trim() : undefined,
    provider: typeof model.provider === "string" ? model.provider.trim() : undefined };
}

export function defaultModel() {
  // A draft has no session. Report only the configured default, without
  // launching extensions, opening a transcript or guessing a provider.
  const dir = process.env.PI_CODING_AGENT_DIR || join(homedir(), ".pi", "agent");
  try {
    const settings = JSON.parse(readFileSync(join(dir.replace(/^~(?=\/|$)/, homedir()), "settings.json"), "utf8"));
    return modelInfo({ id: settings.defaultModel, provider: settings.defaultProvider }, "default");
  } catch { return undefined; }
}

export interface Receipt {
  id: string;
  signature: string;
  turn: string;
  timestamp?: number;
}

export function inputSignature(steer: boolean, message: string, turnId?: string) {
  return createHash("sha256").update(JSON.stringify([steer, message, steer ? turnId : undefined])).digest("hex");
}

export function receipts(id: string): Receipt[] {
  const path = `${base(id)}.receipts`;
  return existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : [];
}

export function updateReceipt(id: string, receipt: Receipt, action: "save" | "remove" = "save") {
  const path = `${base(id)}.receipts`;
  const tmp = `${path}.${process.pid}.tmp`;
  const recent = receipts(id).filter((entry) => entry.id !== receipt.id);
  if (action === "save") recent.push(receipt);
  writeFileSync(tmp, JSON.stringify(recent.slice(-128)), { mode: 0o600 });
  renameSync(tmp, path);
}

// A native terminal steer has no phone receipt. Store just the two native
// timestamps, without evicting mobile retry IDs or changing Pi's transcript.
export function recordContinuation(id: string, timestamp: number, turn: number) {
  if (!Number.isSafeInteger(timestamp) || !Number.isSafeInteger(turn) || timestamp === turn) return;
  // Start a fresh line even if the previous process stopped during its last append.
  appendFileSync(base(id) + ".continuations", "\n" + timestamp + " " + turn + "\n", { mode: 0o600 });
}

function continuations(id: string) {
  const path = base(id) + ".continuations";
  const result = new Map<number, string>();
  if (existsSync(path)) {
    for (const line of readFileSync(path, "utf8").split("\n")) {
      const pair = /^(\d+) (\d+)$/.exec(line);
      if (pair) result.set(Number(pair[1]), pair[2]!);
    }
  }
  return result;
}

export function lookup(id: string, cwd?: string): Registration {
  try {
    const record: Registration = JSON.parse(readFileSync(`${base(id)}.json`, "utf8"));
    if (record.id === id && threadId(record.cwd, record.nativeId) === id && realpathSync(record.cwd) === record.cwd &&
        (cwd === undefined || realpathSync(cwd) === record.cwd)) return record;
  } catch { /* do not disclose local paths */ }
  throw RpcError.invalidParams("Pi 会话不存在或不属于此工作区");
}

export function textOf(message: Wire): string {
  if (typeof message.content === "string") return message.content;
  if (!Array.isArray(message.content)) return "";
  return message.content.filter((c: Wire) => c.type === "text").map((c: Wire) => c.text).join("");
}

// iOS only projects live userMessage events with a clientId. A desktop
// prompt has no phone-generated ID, so derive one identically on replay.
export function messageItem(message: Wire, clientId = `pi-native-${message.timestamp}`): ThreadItem {
  const text = textOf(message);
  return message.role === "user"
    ? { type: "userMessage", id: `u-${message.timestamp}`, clientId, content: [{ type: "text", text, text_elements: [] }] }
    : { type: "agentMessage", id: `a-${message.timestamp}`, text, phase: null, memoryCitation: null, delivery: null, questions: null };
}

export function toolItem(id: string, name: string, result?: Wire, failed = false): ThreadItem {
  return { type: "dynamicToolCall", id, namespace: "pi", tool: name, arguments: {},
    status: result ? (failed ? "failed" : "completed") : "inProgress",
    success: result ? !failed : null, durationMs: null,
    contentItems: result ? [{ type: "inputText", text: textOf(result).slice(0, 8192) }] : null };
}

export function newTurn(timestamp: number): Turn {
  return { id: String(timestamp), rootTurnId: null, items: [], itemsView: "full", status: "inProgress",
    error: null, startedAt: Math.floor(timestamp / 1000), completedAt: null, durationMs: null };
}

export const unconfirmedReply = "Pi 未确认本轮最终回复，请先在电脑上核对历史和工具执行结果";

export function finish(turn: Turn, status: Turn["status"], end: number | undefined, failure?: string) {
  turn.status = status;
  // Losing a writer proves neither that the model finished nor when it did.
  turn.completedAt = end === undefined ? null : Math.floor(end / 1000);
  turn.durationMs = end === undefined ? null : Math.max(0, end - Number(turn.id));
  if (status === "failed") {
    turn.error = { message: failure ?? "Pi 执行失败，请在电脑上检查模型和登录状态", codexErrorInfo: null,
      additionalDetails: null, misalignment: null };
  }
}

// A selection is identified by both its parent and the log tail at selection
// time. Only the fork appended directly from that pair can inherit its queue.
export function selectedBranch(leaf: string | null, tail: string | null) {
  return leaf === tail ? undefined : `leaf:${leaf}:${tail}`;
}

export function branchIdentity(entries: Iterable<Wire>, leaf?: string | null) {
  let tail: string | null = null;
  let id = "root";
  let from: string | undefined;
  for (const entry of entries) {
    if (entry.parentId !== tail) {
      id = `fork:${entry.id}`;
      from = selectedBranch(entry.parentId, tail);
    }
    tail = entry.id;
  }
  const selected = leaf === undefined ? undefined : selectedBranch(leaf, tail);
  return selected ? { id: selected, from: undefined } : { id, from };
}

// A Pi JSONL file is an append-only tree. Only the live leaf (or Pi's
// last persisted entry on cold open) and its ancestors belong to this chat.
export async function history(record: Registration, leaf?: string | null) {
  const turns: Turn[] = [];
  let preview = "", name: string | null = null, updated = record.created;
  let model: ReturnType<typeof modelInfo>;
  if (!record.file || !existsSync(record.file)) {
    return { turns, preview, name, updated, branch: branchIdentity([]), model: record.file ? undefined : defaultModel() };
  }
  if (!lstatSync(record.file).isFile()) throw RpcError.invalidParams("Pi 会话文件不可用");
  let header = false;
  const entries = new Map<string, Wire>();
  let tail: string | null = null;
  const invalid = RpcError.invalidParams("Pi 会话记录与工作区不匹配或不完整");
  for await (const line of readLines(createReadStream(record.file))) {
    if (line.type !== "line") throw invalid;
    let entry: Wire;
    try { entry = JSON.parse(line.text); } catch { throw invalid; }
    if (!header) {
      if (entry.type !== "session" || entry.id !== record.nativeId || realpathSync(entry.cwd) !== record.cwd) throw invalid;
      header = true;
      continue;
    }
    if (!entry.id) continue;
    if (entry.type === "session_info" && typeof entry.name === "string") name = entry.name;
    tail = entry.id;
    entries.set(entry.id, entry);
  }
  if (!header) throw invalid;
  const selected = branchIdentity(entries.values(), leaf);
  const branch: Wire[] = [];
  for (let id = leaf === undefined ? tail : leaf; id;) {
    const entry = entries.get(id);
    if (!entry) throw invalid;
    entries.delete(id);
    if (entry.type === "model_change") model ??= modelInfo({ id: entry.modelId, provider: entry.provider }, "history");
    if (entry.message?.role === "assistant") {
      model ??= modelInfo({ id: entry.message.model, provider: entry.message.provider }, "history");
    }
    if (entry.type === "message" && entry.message) branch.push(entry);
    id = entry.parentId;
  }
  const continued = continuations(record.id);
  const submitted = new Map(receipts(record.id).map((receipt) => [receipt.timestamp, receipt]));
  // Native files are appended before the agent settles. A user message or a
  // tool result alone says nothing about successful completion. readThread
  // replaces an active turn with the live state, including after reconnect.
  let terminal: Turn["status"] | undefined;
  let lastStep = 0;
  function closeTurn() {
    const turn = turns.at(-1);
    if (!turn) return;
    if (terminal) finish(turn, terminal, lastStep);
    else finish(turn, "failed", undefined, unconfirmedReply);
  }
  for (const entry of branch.reverse()) {
    const msg = entry.message;
    if (!Number.isFinite(msg.timestamp)) continue;
    // Pi timestamps a message at start, then appends the entry when it
    // finishes. Keep message IDs stable while replaying the actual end time.
    const recorded = typeof entry.timestamp === "string" ? Date.parse(entry.timestamp) : NaN;
    const step = Number.isFinite(recorded) && recorded >= msg.timestamp ? recorded : msg.timestamp;
    updated = Math.max(updated, step);
    const client = msg.role === "user" ? submitted.get(msg.timestamp) : undefined;
    if (msg.role === "user") {
      preview ||= textOf(msg).slice(0, 240);
      const origin = client?.turn ?? continued.get(msg.timestamp);
      if (!origin || origin !== turns.at(-1)?.id) {
        closeTurn();
        turns.push(newTurn(msg.timestamp));
      }
    }
    const turn = turns.at(-1);
    if (!turn) continue;
    if ((msg.role === "user" || msg.role === "assistant") && textOf(msg)) turn.items.push(messageItem(msg, client?.id));
    if (msg.role === "toolResult") turn.items.push(toolItem(msg.toolCallId, msg.toolName, msg, msg.isError));
    if (msg.role === "user" || msg.role === "toolResult") {
      terminal = undefined;
    } else if (msg.role === "assistant") {
      if (msg.stopReason === "aborted") terminal = "interrupted";
      else if (msg.stopReason === "error") terminal = "failed";
      else if (msg.stopReason === "toolUse" ||
        (Array.isArray(msg.content) && msg.content.some((item: Wire) => item?.type === "toolCall"))) {
        terminal = undefined;
      } else terminal = "completed";
    } else continue;
    lastStep = step;
  }
  closeTurn();
  return { turns, preview, name, updated, branch: selected, model };
}
