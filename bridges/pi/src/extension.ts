import { randomUUID } from "node:crypto";
import type { Server, Socket } from "node:net";
import { existsSync, readFileSync, realpathSync } from "node:fs";
import { readLines } from "@mimi/appserver-kit/rpc/lines.ts";
import { branchIdentity, inputSignature, lookup, modelInfo, receipts, recordContinuation, selectedBranch, textOf, updateReceipt, type Receipt } from "./history.ts";
import { base, claim, prepareDirectory, SocketPathTooLong, promptStartTimeoutMs, register, threadId } from "./registration.ts";

// Structural subset of Pi's extension API. The extension is loaded by the
// user's installed Pi; it must not ship another copy of the agent or SDK.
interface Context {
  mode: string;
  cwd: string;
  model?: { id: string; name: string; provider: string };
  isIdle(): boolean;
  hasPendingMessages(): boolean;
  abort(): void;
  shutdown(): void;
  ui: { notify(message: string, type: string): void };
  sessionManager: {
    getSessionId(): string;
    getSessionFile(): string | undefined;
    getLeafId(): string | null;
    getEntries(): { id: string; parentId: string | null; type: string }[];
    getHeader(): { cwd: string; timestamp: string } | null;
  };
}

interface Api {
  on(event: string, handler: (event: Record<string, any>, ctx: Context) => unknown): void;
  registerCommand(name: string, command: { description: string; handler(args: string, ctx: Context): Promise<void> }): void;
  getCommands(): { name: string; source: string }[];
  sendUserMessage(message: string, options?: { deliverAs?: "steer"; expandPromptTemplates?: boolean }): void;
}

function selection(sm: Context["sessionManager"]) {
  const leafId = sm.getLeafId();
  const entries = sm.getEntries();
  const tail = entries.at(-1)?.id ?? null;
  // Pi can append --name before an opening terminal loads extensions.
  // Publish the same branch identity that will be checked at dispatch.
  return { leafId, selectedBranch: selectedBranch(leafId, tail), writerBranch: branchIdentity(entries, leafId).id };
}

export default function mimi(pi: Api) {
  let server: Server | undefined;
  let activeId: string | undefined;
  let refused = false;
  const clients = new Set<Socket>();
  let running: number | undefined;
  let user: unknown;
  let partial: unknown;
  let dispatching: Receipt | undefined;
  let runReceipt: Receipt | undefined;
  // Pi delivers steers in order, without a before_agent_start callback.
  // Count desktop occurrences too: matching a pending receipt by text alone
  // would acknowledge a phone copy before it leaves the queue.
  const steers: { signature: string; receipt?: Receipt }[] = [];
  let inputs = new WeakMap<object, Receipt>();
  let starting: {
    receipt: Receipt;
    until: number;
    queued?: { ticket: string; branch: string; message: string; reply(success: boolean, data?: unknown): void };
  } | undefined;

  // Pi 1.10 passes the input's images array through text rewrites to
  // before_agent_start. An empty array identifies this text-only preflight
  // without adding anything to the prompt or transcript. Never tag a later
  // callback: another input hook can submit even identical text recursively.
  pi.on("input", (event, ctx) => {
    // shutdown() requests an exit. Pi can still dispatch the CLI prompt
    // before it finishes closing the TUI.
    if (refused) return { action: "handled" };
    if (running && event.streamingBehavior === "steer") {
      // Editing all queued messages empties Pi's queue without settling
      // the turn. A resubmitted draft is a new input, even if unchanged.
      if (!ctx.hasPendingMessages()) steers.length = 0;
      const signature = inputSignature(true, event.text, String(running));
      const receipt = event.source === "extension" && dispatching?.signature === signature ? dispatching : undefined;
      steers.push({ signature, receipt });
      dispatching = undefined;
      return;
    }
    if (!dispatching || event.source !== "extension" || event.images) return;
    const images: never[] = [];
    inputs.set(images, dispatching);
    dispatching = undefined;
    return { action: "transform", text: event.text, images };
  });
  pi.on("before_agent_start", (event) => {
    runReceipt = event.messageType === "user" ? inputs.get(event.images) : undefined;
    if (runReceipt) inputs.delete(event.images);
  });

  // Pi defers prompts during agent_settled, before it locks tree navigation.
  // Dispatch only an opaque ticket through that queue. Check the branch when
  // Pi drains it, then enter normal prompt preflight without yielding.
  const command = "mimi-dispatch";
  pi.registerCommand(command, {
    description: "Internal Mimi prompt dispatch",
    async handler(ticket, ctx) {
      if (!activeId || !starting || starting.queued?.ticket !== ticket) return;
      const { receipt, until, queued: { branch, message, reply } } = starting;
      starting.queued = undefined;
      try {
        const sm = ctx.sessionManager;
        const current = branchIdentity(sm.getEntries(), sm.getLeafId());
        const branchChanged = branch !== current.id && branch !== current.from;
        if (branchChanged || performance.now() >= until || running || !ctx.isIdle() ||
            receipts(activeId).some((entry) => entry.id === receipt.id)) {
          starting = undefined;
          reply(false, { branchChanged });
          return;
        }
        updateReceipt(activeId, receipt);
        dispatching = receipt;
        pi.sendUserMessage(message);
        reply(true, { disposition: "submitted" });
        if (dispatching) {
          ctx.ui.notify("Mimi: Cannot confirm this input. Check history before retrying and load Mimi before other input extensions.", "warning");
        }
      } catch {
        starting = undefined;
        reply(false);
      } finally {
        dispatching = undefined;
      }
    },
  });

  pi.on("session_start", async (_, ctx) => {
    refused = false;
    if (ctx.mode !== "tui") return;
    const sm = ctx.sessionManager;
    const nativeId = sm.getSessionId();
    const file = sm.getSessionFile();
    const header = sm.getHeader();
    if (!header || !file || realpathSync(header.cwd) !== realpathSync(ctx.cwd)) return;
    try {
      prepareDirectory();
      const id = threadId(ctx.cwd, nativeId);
      server = await claim(id, "terminal", (socket) => {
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
              reply(true, { sessionId: nativeId, sessionFile: file, cwd: ctx.cwd, running, user, partial,
                ...selection(sm), model: modelInfo(ctx.model, "live"), promptReceipts: true });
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
                const signature = inputSignature(steer, cmd.message, cmd.turnId);
                const receipt: Receipt = { id: cmd.clientId, signature, turn: "" };
                if (steer) {
                  if (receipts(id).some((entry) => entry.id === receipt.id)) {
                    reply(false);
                    continue;
                  }
                  updateReceipt(id, receipt);
                  dispatching = receipt;
                  try {
                    pi.sendUserMessage(cmd.message, { deliverAs: "steer" });
                  } finally {
                    dispatching = undefined;
                  }
                  reply(true, { disposition: "queued" });
                } else if (pi.getCommands().some((c) => c.source === "extension" && c.name === command)) {
                  const ticket = randomUUID();
                  starting = { receipt, until: performance.now() + promptStartTimeoutMs,
                    queued: { ticket, branch: cmd.piBranchId, message: cmd.message, reply } };
                  pi.sendUserMessage(`/${command} ${ticket}`, { expandPromptTemplates: true });
                } else reply(false); // Pi renames colliding commands. Never send a missing command to the model.
              } catch {
                if (!steer) starting = undefined;
                reply(false);
              }
            } else reply(false);
          }
        })().catch(() => socket.destroy());
      });
      // Pi reads the transcript *before* loading extensions. A phone may have
      // finished another turn before we acquired the lease. Compare the log,
      // not just the selected leaf (which can intentionally be on a branch).
      const previous = existsSync(`${base(id)}.json`) ? lookup(id).file : undefined;
      if (previous && previous !== file && existsSync(previous)) throw new Error("Different transcript");
      const entries = sm.getEntries();
      if (existsSync(file)) {
        const lines = readFileSync(file, "utf8").trimEnd().split("\n");
        const disk = JSON.parse(lines[0]!);
        if (disk.type !== "session" || disk.id !== nativeId || disk.timestamp !== header.timestamp ||
            realpathSync(disk.cwd) !== realpathSync(ctx.cwd) || lines.length !== entries.length + 1 ||
            entries.some((entry, i) => {
              const saved = JSON.parse(lines[i + 1]!);
              return saved.id !== entry.id || saved.parentId !== entry.parentId;
            })) throw new Error("Stale transcript");
      } else if (entries.some((entry) => entry.type === "message")) throw new Error("Missing transcript");
      register({ id, nativeId, file, cwd: ctx.cwd, created: Date.parse(header.timestamp) });
      activeId = id;
    } catch (error) {
      refused = true;
      server?.close();
      server = undefined;
      const message = error instanceof SocketPathTooLong ? error.message
        : "Pi session is busy, changed or unavailable. Reopen it to load the latest history.";
      ctx.ui.notify("Mimi: " + message, "error");
      ctx.shutdown();
    }
  });

  for (const type of ["message_start", "message_update", "message_end", "tool_execution_start", "tool_execution_end",
    "agent_settled", "session_tree", "session_info_changed", "model_select"]) {
    pi.on(type, (event, ctx) => {
      if (!activeId) return;
      let clientId: string | undefined;
      if (type === "message_start" && event.message.role === "user") {
        const id = activeId;
        let receipt: Receipt | undefined;
        if (!running) {
          running = event.message.timestamp;
          user = event.message;
          receipt = runReceipt;
          runReceipt = undefined;
        } else {
          recordContinuation(id, event.message.timestamp, running);
          const signature = inputSignature(true, textOf(event.message), String(running));
          const next = steers.shift();
          // If an extension rewrote or consumed input, do not guess at a
          // later copy with the same text.
          if (next?.signature === signature) receipt = next.receipt;
          else steers.length = 0;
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
        steers.length = 0;
        user = undefined;
        partial = undefined;
      }
      if (!clients.size) return;
      const frame = type === "message_update"
        ? { type, assistantMessageEvent: { type: event.assistantMessageEvent.type, delta: event.assistantMessageEvent.delta } }
        : type === "model_select" || type === "session_info_changed" || type === "session_tree" || type === "agent_settled"
        ? { type, ...selection(ctx.sessionManager), model: modelInfo(ctx.model, "live"), aborted: event.aborted }
        : { ...event, type, clientId };
      const line = `${JSON.stringify(frame)}\n`;
      for (const socket of clients) socket.write(line);
    });
  }
  pi.on("session_shutdown", () => {
    for (const socket of clients) socket.destroy();
    clients.clear();
    server?.close();
    server = undefined;
    activeId = undefined;
    running = undefined;
    user = undefined;
    partial = undefined;
    steers.length = 0;
    inputs = new WeakMap();
    runReceipt = undefined;
    starting = undefined;
  });
}
