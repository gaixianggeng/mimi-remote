import type { Server, Socket } from "node:net";
import { realpathSync } from "node:fs";
import { readLines } from "@mimi/appserver-kit/rpc/lines.ts";
import { claim, prepareDirectory, register } from "./registration.ts";

// Structural subset of Pi's extension API. The extension is loaded by the
// user's installed Pi; it must not ship another copy of the agent or SDK.
interface Context {
  mode: string;
  cwd: string;
  isIdle(): boolean;
  abort(): void;
  shutdown(): void;
  ui: { notify(message: string, type: string): void };
  sessionManager: {
    getSessionId(): string;
    getSessionFile(): string | undefined;
    getLeafId(): string | null;
    getHeader(): { cwd: string; timestamp: string } | null;
  };
}

interface Api {
  on(event: string, handler: (event: Record<string, any>, ctx: Context) => unknown): void;
  sendUserMessage(message: string, options?: { deliverAs: "steer" }): void;
}

export default function mimi(pi: Api) {
  let server: Server | undefined;
  const clients = new Set<Socket>();
  let running: number | undefined;
  let user: unknown;
  let partial: unknown;
  let starting = false;

  pi.on("session_start", async (_, ctx) => {
    if (ctx.mode !== "tui") return;
    const sm = ctx.sessionManager;
    const id = sm.getSessionId();
    const file = sm.getSessionFile();
    const header = sm.getHeader();
    if (!header || !file || realpathSync(header.cwd) !== realpathSync(ctx.cwd)) return;
    try {
      prepareDirectory();
      server = await claim(id, (socket) => {
        clients.add(socket);
        socket.on("close", () => clients.delete(socket));
        socket.on("error", () => socket.destroy());
        const send = (value: unknown) => socket.write(`${JSON.stringify(value)}\n`);
        void (async () => {
          for await (const frame of readLines(socket, 1 << 20)) {
            if (frame.type !== "line" || !clients.has(socket)) break;
            const cmd = JSON.parse(frame.text);
            const reply = (success: boolean, data?: unknown) => send({ type: "response", id: cmd.id, success, data });
            if (cmd.type === "get_state") {
              reply(true, { sessionId: id, sessionFile: file, cwd: ctx.cwd, running, user, partial, leafId: sm.getLeafId() });
            } else if (cmd.type === "abort" && running && cmd.turnId === String(running)) {
              ctx.abort();
              reply(true);
            } else if (typeof cmd.message === "string" && cmd.message.trim() &&
              ((cmd.type === "prompt" && ctx.isIdle() && !starting) ||
                (cmd.type === "steer" && running && cmd.turnId === String(running) && !ctx.isIdle()))) {
              const steer = cmd.type === "steer";
              starting = !steer;
              try {
                pi.sendUserMessage(cmd.message, steer ? { deliverAs: "steer" } : undefined);
                reply(true, { disposition: steer ? "queued" : "started" });
              } catch {
                starting = false;
                reply(false);
              }
            } else reply(false);
          }
        })().catch(() => socket.destroy());
      });
      register({ id, file, cwd: ctx.cwd, created: Date.parse(header.timestamp) });
    } catch {
      ctx.ui.notify("Mimi: Pi session already open or unavailable. Reopen after the other writer finishes.", "error");
      ctx.shutdown();
    }
  });

  for (const type of ["message_start", "message_update", "message_end", "tool_execution_start", "tool_execution_end", "agent_settled", "session_tree"]) {
    pi.on(type, (event, ctx) => {
      if (!server) return;
      if (type === "message_start" && event.message.role === "user") {
        running ??= event.message.timestamp;
        user ??= event.message;
        starting = false;
      }
      if (type === "message_update" || (type === "message_start" && event.message.role === "assistant")) {
        partial = event.message;
      }
      if (type === "message_end") partial = undefined;
      if (type === "agent_settled") {
        running = undefined;
        user = undefined;
        starting = false;
        partial = undefined;
      }
      if (!clients.size) return;
      const frame = type === "message_update"
        ? { type, assistantMessageEvent: { type: event.assistantMessageEvent.type, delta: event.assistantMessageEvent.delta } }
        : { ...event, type, leafId: ctx.sessionManager.getLeafId() };
      const line = `${JSON.stringify(frame)}\n`;
      for (const socket of clients) socket.write(line);
    });
  }
  pi.on("session_shutdown", () => {
    for (const socket of clients) socket.destroy();
    clients.clear();
    server?.close();
    server = undefined;
    running = undefined;
    user = undefined;
    partial = undefined;
    starting = false;
  });
}
