#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, readdirSync, realpathSync, statSync, watch } from "node:fs";
import { createServer } from "node:net";
import { isAbsolute } from "node:path";
import type { Thread } from "@mimi/appserver-kit/protocol/codex/v2/Thread.ts";
import { notificationFrame, RpcError } from "@mimi/appserver-kit/rpc/frames.ts";
import { serveConnection } from "@mimi/appserver-kit/server/connection.ts";
import { createHistoryHandlers } from "@mimi/appserver-kit/server/history.ts";
import { Router, type Handler } from "@mimi/appserver-kit/server/router.ts";
import { SessionRegistry } from "@mimi/appserver-kit/session/registry.ts";
import type { Session } from "@mimi/appserver-kit/session/session.ts";
import { decodeCursor, encodeCursor, readDirection, readLimit } from "@mimi/appserver-kit/util/cursor.ts";
import { base, directory, prepareDirectory, register } from "./registration.ts";
import { history, lookup, type Wire } from "./history.ts";
import { LiveSession } from "./live.ts";

const args = process.argv.slice(2);
const pi = args.includes("--pi") ? args[args.indexOf("--pi") + 1] : "pi";
if (!pi) throw new Error("Missing --pi executable");
const version = execFileSync(pi, ["--version"], { encoding: "utf8", timeout: 3000 }).trim();
const [major, minor] = version.split(".").map(Number);
if (major !== 1 || !(minor! >= 10)) throw new Error("Requires Pi 1.10 or later (1.x)");
prepareDirectory();
if (args.includes("--check")) {
  console.log("ready");
  process.exit(0);
}

const sessions = new Map<string, LiveSession>();
const listedDirectories = new Map<Session, Set<string>>();
function unsubscribe(session: Session) {
  listedDirectories.delete(session);
  for (const live of sessions.values()) live.subscribers.delete(session);
}
const registry = new SessionRegistry({ idleTtlMs: 600_000, onExpire: unsubscribe });
registry.onCreate = (session) => session.setBusyCheck(() =>
  Array.from(sessions.values()).some((live) => live.turn && live.subscribers.has(session)));
registry.startReaper();

function sessionFor(id: string, cwd?: string, subscriber?: Session) {
  const record = lookup(id, cwd);
  let live = sessions.get(id);
  if (!live) {
    live = new LiveSession(id, pi!, registry);
    sessions.set(id, live);
  }
  if (subscriber) live.subscribers.add(subscriber);
  return { record, live };
}

function notifyDiscovery(cwd: string) {
  for (const [session, dirs] of listedDirectories) {
    if (dirs.has(cwd)) session.publish(notificationFrame("_mimi/pi/threadListChanged", { cwd }));
  }
}

// A new terminal has no thread subscriber yet. Listen for its first prompt
// in directories a client has listed, including an initially empty list.
const watcher = watch(directory, (_, file) => {
  if (!file?.endsWith(".json")) return;
  const id = file.slice(0, -5);
  try {
    const { cwd } = lookup(id);
    const known = sessions.get(id);
    if (!known?.subscribers.size && !Array.from(listedDirectories.values()).some((dirs) => dirs.has(cwd))) return;
    const { live } = sessionFor(id);
    if (!known) live.onDiscover = () => notifyDiscovery(cwd);
    // Reattach an open conversation when a desktop resumes a mobile session.
    void live.connect().catch(() => live.status());
  } catch { /* The registration was removed or is no longer readable. */ }
});

async function readThread(id: string, includeTurns = false, cwd?: string, subscriber?: Session) {
  const { record, live } = sessionFor(id, cwd, subscriber);
  await live.connect();
  const snapshot = await history(record, live.leaf);
  const { turns, name, updated } = snapshot;
  let preview = snapshot.preview;
  if (live.turn) {
    const start = turns.findIndex((turn) => turn.id === live.turn!.id);
    if (start >= 0) turns.splice(start);
    turns.push(live.turn);
    const user = live.turn.items.find((item) => item.type === "userMessage");
    if (!preview && user) preview = user.content.find((part) => part.type === "text")?.text.slice(0, 240) ?? "";
  }
  return {
    id, sessionId: id, cwd: record.cwd, name, preview, path: null,
    forkedFromId: null, parentThreadId: null, ephemeral: false, section: null, sectionEnteredAt: null,
    projectId: null, modelProvider: "pi", model: "pi-default", reasoningEffort: null, historyMode: "paginated",
    createdAt: Math.floor(record.created / 1000), updatedAt: Math.floor(Math.max(updated, Number(live.turn?.id ?? 0)) / 1000),
    recencyAt: null, status: live.turn ? { type: "active", activeFlags: [] } : { type: "idle" },
    cliVersion: "mimi-pi-adapter", originator: null, source: "cli", threadSource: null,
    agentNickname: null, agentRole: null, gitInfo: null, canAcceptDirectInput: true,
    turns: includeTurns ? turns : [],
  } satisfies Thread & { canAcceptDirectInput: boolean };
}

async function list(params: Wire, session: Session) {
  const limit = readLimit(params.limit, 25, 200);
  const cursor = decodeCursor<{ id: string; incl?: boolean }>(params.cursor, "thread/list.cursor");
  const dirs = params.cwd == null ? undefined : [params.cwd].flat().map((dir) => realpathSync(dir));
  if (dirs && !params.archived) {
    const listed = listedDirectories.get(session) ?? new Set<string>();
    for (const dir of dirs) listed.add(dir);
    listedDirectories.set(session, listed);
  }
  const search = String(params.searchTerm ?? "").trim().toLowerCase();
  const records = [];
  for (const file of readdirSync(directory)) {
    if (params.archived || !file.endsWith(".json")) continue;
    const id = file.slice(0, -5);
    try {
      const record = lookup(id);
      if (dirs && !dirs.includes(record.cwd)) continue;
      // Pi creates the transcript lazily. An abandoned empty TUI (or a
      // removed file) should not accumulate as a permanent blank chat.
      if ((!record.file || !existsSync(record.file)) && !existsSync(`${base(id)}.sock`)) continue;
      const thread = await readThread(id);
      // The terminal may have registered before the first list request.
      if (!thread.preview && !thread.name && thread.status.type === "idle") {
        const live = sessions.get(id);
        if (live?.driver?.terminal) live.onDiscover = () => notifyDiscovery(record.cwd);
        continue;
      }
      if (!search || `${thread.name ?? ""}\n${thread.preview}`.toLowerCase().includes(search)) records.push(thread);
    } catch { /* One unavailable or corrupt session must not hide other projects. */ }
  }
  const key = params.sortKey === "updated_at" ? "updatedAt" : "createdAt";
  const sign = readDirection(params.sortDirection, "desc") === "asc" ? 1 : -1;
  records.sort((a, b) => sign * (a[key] - b[key] || a.id.localeCompare(b.id)));
  const index = cursor ? records.findIndex((r) => r.id === cursor.id) : 0;
  if (index < 0) throw RpcError.invalidParams("Pi 会话列表已改变，请刷新");
  const start = cursor && !cursor.incl ? index + 1 : index;
  const data = records.slice(start, start + limit);
  return { data, nextCursor: start + limit < records.length ? encodeCursor({ id: data.at(-1)!.id }) : null,
    backwardsCursor: data.length ? encodeCursor({ id: data[0]!.id, incl: true }) : null };
}

async function resume(id: string, cwd: string | undefined, session: Session) {
  const thread = await readThread(id, false, cwd, session);
  return { thread, model: thread.model, modelProvider: "pi", cwd: thread.cwd, reasoningEffort: null,
    approvalPolicy: "never", approvalsReviewer: "user", sandbox: { type: "dangerFullAccess" },
    serviceTier: null, disabledPluginIds: [], instructionSources: [], activePermissionProfile: null,
    collaborationMode: null, turnsBackwardsCursor: null, itemsBackwardsCursor: null };
}

const pages = createHistoryHandlers({ turns: async (id) => (await readThread(id, true)).turns },
  (turn) => ({ ...turn, itemsView: "summary", items: turn.items.filter((item) => item.type === "userMessage" || item.type === "agentMessage") }));
const handlers = new Map<string, Handler>([
  ["initialize", () => ({ userAgent: "mimi-pi-adapter", platformFamily: "unix", platformOs: process.platform, codexHome: directory })],
  ["model/list", () => ({ data: [{ id: "pi-default", model: "pi-default", displayName: "Pi", description: "Pi CLI",
    isDefault: true, hidden: false, inputModalities: ["text"], supportedReasoningEfforts: [], defaultReasoningEffort: "none" }], nextCursor: null })],
  ["thread/list", (raw, { session }) => list(raw as Wire, session)],
  ["thread/read", async (raw) => {
    const p = raw as Wire;
    return { thread: await readThread(p.threadId, p.includeTurns === true, p.cwd) };
  }],
  ["thread/turns/list", pages.turns],
  ["thread/items/list", pages.items],
  ["thread/start", (raw, { session }) => {
    const { cwd } = raw as Wire;
    if (typeof cwd !== "string" || !isAbsolute(cwd) || !statSync(cwd).isDirectory()) throw RpcError.invalidParams("请选择工作区");
    const id = randomUUID();
    register({ id, cwd, created: Date.now() });
    return resume(id, cwd, session);
  }],
  ["thread/resume", (raw, { session }) => resume((raw as Wire).threadId, (raw as Wire).cwd, session)],
  ["turn/interrupt", (raw) => {
    const p = raw as Wire;
    return sessionFor(p.threadId).live.interrupt(p.turnId);
  }],
]);
for (const method of ["turn/start", "turn/steer"]) {
  handlers.set(method, (raw, { session }) => {
    const p = raw as Wire;
    return sessionFor(p.threadId, p.cwd, session).live.submit(p, method === "turn/steer");
  });
}
const log = () => {};
const router = new Router(handlers, log, { adapterName: "Pi" });
if (!args.includes("--socket")) throw new Error("Missing --socket");
const server = createServer((socket) => {
  socket.on("error", () => socket.destroy());
  void serveConnection(socket, socket, { registry, router, log, onAnonymousSessionEnd: unsubscribe })
    .catch(() => socket.destroy()).finally(() => socket.end());
});
process.umask(0o077);
server.listen(args[args.indexOf("--socket") + 1]);
function shutdown() {
  watcher.close();
  server.close();
  for (const live of sessions.values()) live.driver?.close();
}
process.once("SIGTERM", shutdown);
process.once("SIGINT", shutdown);
