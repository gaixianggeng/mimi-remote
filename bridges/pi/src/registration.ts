import { once } from "node:events";
import { lstatSync, mkdirSync, realpathSync, renameSync, writeFileSync } from "node:fs";
import { createServer, type Socket } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";

// Store pointers, never a second copy of Pi's conversations. Do not enumerate
// unregistered sessions: their terminal might still be writing without a lease.
export interface Registration {
  id: string;
  cwd: string;
  file?: string;
  created: number;
}

export const directory = join(homedir(), ".mimi-pi");
export const promptStartTimeoutMs = 15_000;

export function prepareDirectory() {
  mkdirSync(directory, { mode: 0o700, recursive: true });
  const stat = lstatSync(directory);
  if (!stat.isDirectory() || stat.uid !== process.getuid?.() || (stat.mode & 0o077)) {
    throw new Error("~/.mimi-pi must be private to its owner (0700)");
  }
}

export function base(id: string) {
  if (!/^[a-zA-Z0-9_-]{1,64}$/.test(id)) throw new Error("Invalid Pi session ID");
  return join(directory, id);
}

export function register(session: Registration) {
  const name = `${base(session.id)}.json`;
  const tmp = `${name}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify({ ...session, cwd: realpathSync(session.cwd) }), { mode: 0o600 });
  renameSync(tmp, name);
}

// bind(2) elects exactly one writer across the TUI, RPC and multiple agentd
// processes. Never unlink an occupied endpoint to make a new writer fit.
export async function claim(id: string, accept: (socket: Socket) => void) {
  const path = `${base(id)}.sock`;
  if (Buffer.byteLength(path) > 102) throw new Error("Pi socket path is too long");
  const server = createServer(accept);
  server.listen(path);
  await once(server, "listening");
  return server;
}
