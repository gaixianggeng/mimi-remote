import { AsyncLocalStorage } from "node:async_hooks";
import type { Server, Socket } from "node:net";
import { realpathSync } from "node:fs";
import { readLines } from "@mimi/appserver-kit/rpc/lines.ts";
import { inputSignature, receipts, textOf, updateReceipt, type Receipt } from "./history.ts";
import { claim, prepareDirectory, promptStartTimeoutMs, register } from "./registration.ts";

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
  const prompts = new AsyncLocalStorage<Receipt>();
  let starting: { receipt: Receipt; until: number } | undefined;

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
              reply(true, { sessionId: id, sessionFile: file, cwd: ctx.cwd, running, user, partial,
                leafId: sm.getLeafId(), promptReceipts: true });
            } else if (cmd.type === "abort" && running && cmd.turnId === String(running)) {
              ctx.abort();
              reply(true);
            } else if (typeof cmd.message === "string" && cmd.message.trim() &&
              typeof cmd.clientId === "string" && cmd.clientId && cmd.clientId.length <= 256 &&
              ((cmd.type === "prompt" && !running && ctx.isIdle() && (!starting || performance.now() >= starting.until)) ||
                (cmd.type === "steer" && running && cmd.turnId === String(running) && !ctx.isIdle()))) {
              const steer = cmd.type === "steer";
              try {
                // 多个适配器可以同时监听，只有终端持有写入权。先登记再提交，断线也不重发。
                if (receipts(id).some((entry) => entry.id === cmd.clientId)) {
                  reply(false);
                  continue;
                }
                const signature = inputSignature(steer, cmd.message, cmd.turnId);
                const receipt: Receipt = { id: cmd.clientId, signature, turn: steer ? cmd.turnId : "" };
                updateReceipt(id, receipt);
                if (steer) pi.sendUserMessage(cmd.message, { deliverAs: "steer" });
                else {
                  // input 扩展处理完可能没有任何事件，也可能仍在异步等待。超时只释放占用，不取消原请求。
                  starting = { receipt, until: performance.now() + promptStartTimeoutMs };
                  prompts.run(receipt, () => pi.sendUserMessage(cmd.message));
                }
                reply(true, { disposition: steer ? "queued" : "submitted" });
              } catch {
                if (!steer) starting = undefined;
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
      let clientId: string | undefined;
      if (type === "message_start" && event.message.role === "user") {
        const id = ctx.sessionManager.getSessionId();
        let receipt: Receipt | undefined;
        if (!running) {
          running = event.message.timestamp;
          user = event.message;
          // Pi 在 agent_settled 后延迟执行的输入可能沿用上一轮的上下文。
          // 其他扩展也能提交同文消息，无法确认归属时不能按文本推断成功。
          const origin = prompts.getStore();
          if (origin && !origin.turn) receipt = origin;
        } else {
          const signature = inputSignature(true, textOf(event.message), String(running));
          receipt = receipts(id).find((entry) => entry.timestamp === undefined && entry.turn === String(running) && entry.signature === signature);
        }
        if (receipt) {
          if (receipt === starting?.receipt) starting = undefined;
          receipt.turn = String(running);
          receipt.timestamp = event.message.timestamp;
          updateReceipt(id, receipt);
          clientId = receipt.id;
        }
      }
      if (type === "message_update" || (type === "message_start" && event.message.role === "assistant")) {
        partial = event.message;
      }
      if (type === "message_end") partial = undefined;
      if (type === "agent_settled") {
        running = undefined;
        user = undefined;
        partial = undefined;
      }
      if (!clients.size) return;
      const frame = type === "message_update"
        ? { type, assistantMessageEvent: { type: event.assistantMessageEvent.type, delta: event.assistantMessageEvent.delta } }
        : { ...event, type, clientId, leafId: ctx.sessionManager.getLeafId() };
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
    starting = undefined;
  });
}
