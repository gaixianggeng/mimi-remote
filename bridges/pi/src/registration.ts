import { createHash } from "node:crypto";
import { once } from "node:events";
import { existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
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

// A crashed TUI leaves the socket name bound on disk. PID alone is not a
// lease: a successor can already own a different socket at that path.
function socketIdentity(path: string) {
  const stat = lstatSync(path, { bigint: true });
  if (!stat.isSocket() || stat.uid !== BigInt(process.getuid!())) throw new Error("Invalid Pi socket");
  return [stat.dev, stat.ino, stat.ctimeNs].join(":");
}

function deadTerminal(path: string) {
  if (!lstatSync(path + ".owner").isFile()) return false;
  const owner = JSON.parse(readFileSync(path + ".owner", "utf8"));
  if (!Number.isSafeInteger(owner?.pid) || owner.pid <= 0) return false;
  try {
    process.kill(owner.pid, 0);
    return false;
  } catch (error) {
    // Check the inode *after* ESRCH. A live owner might close, exit and
    // hand the path to another writer while we were fetching its PID.
    return (error as NodeJS.ErrnoException).code === "ESRCH" && owner.identity === socketIdentity(path);
  }
}

export function recoverTerminal(id: string) {
  const path = socketPath(id);
  try {
    if (!deadTerminal(path)) return false;
    // Serialize the check and unlink across *all* recovery contenders. The
    // kernel releases the SQLite file lock even if recovery itself crashes.
    // Load SQLite only for an apparent orphan, never in the normal TUI path.
    const sqlite = process.getBuiltinModule("node:sqlite") as typeof import("node:sqlite") | undefined;
    if (!sqlite) return false;
    const guard = new sqlite.DatabaseSync(join(directory, "recovery.sqlite"));
    try {
      // Reserve the single writer slot without upgrading two simultaneous
      // readers to exclusive locks. A brief overlap should still elect one
      // successor. If another process keeps the reservation, fail closed.
      guard.exec("PRAGMA busy_timeout = 250; BEGIN IMMEDIATE");
      if (!deadTerminal(path)) return false;
      unlinkSync(path);
      return true;
    } finally {
      guard.close();
    }
  } catch {
    // Missing evidence, busy guard, inaccessible PID or a non-socket: fail closed.
    return false;
  }
}

// bind(2) remains the only writer election. Never infer abandonment from
// ECONNREFUSED: bind can succeed before the new process calls listen.
export async function claim(id: string, kind: "terminal" | "rpc", accept: (socket: Socket) => void) {
  const path = socketPath(id);
  if (kind === "terminal" && existsSync(path)) recoverTerminal(id);
  const server = createServer(accept);
  server.listen(path);
  await once(server, "listening");
  try {
    // RPC has a separate child writer. Adapter death alone must never allow
    // taking over that child's transcript.
    const owner = kind === "terminal" ? { pid: process.pid, identity: socketIdentity(path) } : {};
    const tmp = path + "." + process.pid + ".tmp";
    writeFileSync(tmp, JSON.stringify(owner), { mode: 0o600 });
    renameSync(tmp, path + ".owner");
    return server;
  } catch (error) {
    server.close();
    throw error;
  }
}
