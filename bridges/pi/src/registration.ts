import { createHash } from "node:crypto";
import { once } from "node:events";
import { lstatSync, mkdirSync, realpathSync, renameSync, writeFileSync } from "node:fs";
import { createServer, type Socket } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";

// Store pointers, never a second copy of Pi's conversations. Do not enumerate
// unregistered sessions: their terminal might still be writing without a lease.
export interface Registration {
  id: string;
  nativeId: string;
  cwd: string;
  file?: string;
  created: number;
}

export const directory = join(homedir(), ".mimi-pi");
export const promptStartTimeoutMs = 15_000;

// All thread handles have the same byte length. Detect an unusable socket
// namespace at startup so a successful preflight can never lead to a dead draft.
export class SocketPathTooLong extends Error {
  constructor() {
    super("Pi socket path too long. Use a shorter home directory shared by Pi and Mimi.");
  }
}

function socketPath(id: string) {
  const path = `${base(id)}.sock`;
  if (Buffer.byteLength(path) > 102) throw new SocketPathTooLong();
  return path;
}

export function prepareDirectory() {
  socketPath("pi-" + "0".repeat(32));
  mkdirSync(directory, { mode: 0o700, recursive: true });
  const stat = lstatSync(directory);
  if (!stat.isDirectory() || stat.uid !== process.getuid?.() || (stat.mode & 0o077)) {
    throw new Error("~/.mimi-pi must be private to its owner (0700)");
  }
}

// Pi resolves --session-id relative to the project. Never expose that name as
// a global thread handle or use it as a filesystem component (even for locks).
export function threadId(cwd: string, nativeId: string) {
  if (typeof nativeId !== "string" || !nativeId) throw new Error("Missing Pi session ID");
  return "pi-" + createHash("sha256").update(JSON.stringify([realpathSync(cwd), nativeId])).digest("hex").slice(0, 32);
}

export function base(id: string) {
  if (!/^pi-[0-9a-f]{32}$/.test(id)) throw new Error("Invalid Pi thread ID");
  return join(directory, id);
}

export function register(session: Registration) {
  if (threadId(session.cwd, session.nativeId) !== session.id) throw new Error("Pi workspace changed");
  const name = `${base(session.id)}.json`;
  const tmp = `${name}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify({ ...session, cwd: realpathSync(session.cwd) }), { mode: 0o600 });
  renameSync(tmp, name);
}

// bind(2) elects exactly one writer across the TUI, RPC and multiple agentd
// processes. Never unlink an occupied endpoint to make a new writer fit.
export async function claim(id: string, accept: (socket: Socket) => void) {
  const path = socketPath(id);
  const server = createServer(accept);
  server.listen(path);
  await once(server, "listening");
  return server;
}
