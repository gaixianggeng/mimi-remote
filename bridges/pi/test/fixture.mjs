#!/usr/bin/env node
// A deterministic Pi CLI double for the built adapter and TUI extension.
// Both modes append to the same native, parent-linked transcript.
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";

const args = process.argv.slice(2);
if (args.includes("--version")) {
  console.log(process.env.TEST_PI_VERSION ?? "1.10.0");
  process.exit(0);
}
const arg = (key) => args.includes(key) ? args[args.indexOf(key) + 1] : undefined;
const cwd = process.cwd();
const file = arg("--session") ?? `${cwd}/${arg("--session-id")}.jsonl`;
const header = { type: "session", cwd, id: arg("--session-id"), timestamp: new Date().toISOString() };
// Pi first persists its header with the first message, not on get_state.
const entries = existsSync(file) ? readFileSync(file, "utf8").trim().split("\n").map(JSON.parse) : [header];
const sessionId = entries[0].id;
let leaf = entries.at(-1).type === "session" ? null : entries.at(-1).id;
let counter = entries.length;
const handlers = new Map();
const rpc = arg("--mode") === "rpc";
let shutdownRequested = false;
let resumeInput;
let deferredInput;
let afterTree;
let running = false;
const queued = [];
const ctx = {
  mode: "tui", cwd, isIdle: () => !running, shutdown: () => { shutdownRequested = true; },
  hasPendingMessages: () => queued.length > 0,
  ui: { notify(message) { console.error(message); } },
  model: { id: "initial", name: "Initial model", provider: "fixture", baseUrl: "local-only" },
  sessionManager: {
    getSessionId: () => sessionId, getSessionFile: () => file, getHeader: () => entries[0], getLeafId: () => leaf,
    getEntries: () => entries.slice(1),
  },
};
const output = (frame) => console.log(JSON.stringify(frame));
const emit = (type, fields = {}) => {
  const event = { type, ...fields };
  if (rpc) output(event);
  else return handlers.get(type)?.(event, ctx);
};
function prompt(text, images, more = false) {
  if (!rpc) emit("before_agent_start", { messageType: "user", prompt: text, images });
  if (!existsSync(file)) writeFileSync(file, JSON.stringify(header) + "\n");
  for (const role of ["user", "assistant"]) {
    const message = { role, timestamp: 1700000000000 + counter, content: role === "user" ? text : `reply ${text}` };
    if (role === "assistant") Object.assign(message, { model: ctx.model.id, provider: ctx.model.provider });
    if (role === "assistant" && text === "interrupted turn") message.stopReason = "aborted";
    if (role === "assistant" && text === "failed turn") message.stopReason = "error";
    emit("message_start", { message });
    if (role === "assistant") {
      for (const delta of ["reply ", text]) {
        emit("message_update", { message, assistantMessageEvent: { type: "text_delta", delta } });
      }
    }
    if (rpc && text === "rename during RPC" && role === "assistant") {
      // Pi writes --name before the second terminal gets to the extension.
      appendFileSync(file, JSON.stringify({ type: "session_info", id: "title", parentId: leaf, name: "Office" }) + "\n");
    }
    const entry = { type: "message", id: String(counter++), parentId: leaf, message };
    leaf = entry.id;
    entries.push(entry);
    appendFileSync(file, JSON.stringify(entry) + "\n");
    emit("message_end", { message });
    if (role === "user" && text === "wait for crash") return;
  }
  running = text === "wait for steer" || more;
  if (!running) emit("agent_settled", { aborted: text === "interrupted turn" });
}
if (!rpc) {
  const { default: extension } = await import(pathToFileURL(process.env.TEST_PI_EXTENSION));
  const commands = new Map();
  if (process.env.TEST_DEFER_UNTIL_TREE) {
    deferredInput = (resume) => {
      afterTree = resume;
      console.log("deferred");
    };
  }
  extension({
    on: (type, handler) => handlers.set(type, handler),
    registerCommand: (name, command) => commands.set(name, command),
    getCommands: () => [...commands.keys()].map((name) => ({ name, source: "extension" })),
    sendUserMessage(text, options) {
      if (deferredInput) return deferredInput(() => this.sendUserMessage(text, options));
      if (options?.expandPromptTemplates && text.startsWith("/")) {
        const [name, args] = text.slice(1).split(" ");
        if (commands.has(name)) return void commands.get(name).handler(args, ctx);
      }
      const input = emit("input", { text, source: "extension", streamingBehavior: options?.deliverAs });
      if (options?.deliverAs === "steer") {
        queued.push(text);
        return;
      }
      // Pi returns void and emits no turn events when an input hook handles the prompt.
      if (text === "handled by extension" || text === "during settle") return;
      if (text === "wait for desktop") {
        const gate = Promise.withResolvers();
        resumeInput = gate.resolve;
        gate.promise.then(() => {
          // A second extension starts and finishes its own prompt inside the
          // phone's input hook, then transforms the original to identical text.
          this.sendUserMessage("transformed by extension");
          prompt("transformed by extension", input?.images);
        });
        // Pi drains input queued during agent_settled in the previous run's context.
        const settled = Promise.withResolvers();
        settled.promise.then((resume) => {
          deferredInput = undefined;
          emit("input", { text: "during settle", source: "extension" });
          prompt("during settle");
          resume();
          console.log("drained");
        });
        gate.promise.then(() => { deferredInput = settled.resolve; });
        console.log("waiting");
      } else prompt(text, input?.images);
    },
  });
  if (process.env.TEST_PAUSE_BEFORE_CLAIM) {
    console.log("loaded");
    await new Promise((resolve) => process.stdin.once("data", resolve));
  }
  await handlers.get("session_start")({}, ctx);
  // Pi 1.10 can process the first CLI prompt before acting on ctx.shutdown().
  if (shutdownRequested) {
    const text = process.env.TEST_INITIAL_PROMPT;
    if (text && emit("input", { text, source: "interactive" })?.action !== "handled") prompt(text);
    process.exit(4);
  }
  console.log("ready");
}
for await (const line of createInterface({ input: process.stdin })) {
  if (!rpc) {
    if (line === "/restore") {
      queued.length = 0;
      continue;
    }
    if (line.startsWith("/enqueue ")) {
      const text = line.slice("/enqueue ".length);
      emit("input", { text, source: "interactive", streamingBehavior: "steer" });
      queued.push(text);
      console.log("enqueued");
      continue;
    }
    if (line === "/drain") {
      while (queued.length) {
        const text = queued.shift();
        if (text === "interrupted turn") queued.length = 0;
        prompt(text, undefined, queued.length > 0);
      }
      continue;
    }
    if (line === "/tree") {
      leaf = entries[2].id;
      emit("session_tree");
      deferredInput = undefined;
      afterTree?.();
      continue;
    }
    if (line === "/model" || line === "/name") {
      const change = line === "/model";
      if (change) ctx.model = { ...ctx.model, id: "alternate", name: "Alternate model" };
      const fields = change ? { type: "model_change", modelId: ctx.model.id, provider: ctx.model.provider }
                            : { type: "session_info", name: "Renamed" };
      const entry = { ...fields, id: String(counter++), parentId: leaf };
      entries.push(entry);
      leaf = entry.id;
      appendFileSync(file, JSON.stringify(entry) + "\n");
      emit(change ? "model_select" : "session_info_changed");
      continue;
    }
    prompt(line);
    resumeInput?.();
    continue;
  }
  const { id, type, message } = JSON.parse(line);
  if (type === "get_state") {
    output({ type: "response", id, success: true, data: { sessionId, sessionFile: file, model: ctx.model, isStreaming: false } });
  }
  if (type === "steer") {
    if (message === "remember the train") {
      prompt(message);
      output({ type: "response", id, success: true, data: { disposition: "queued" } });
      continue;
    }
    // Pi is already idle. An asynchronous extension can delay the settled event past the ACK.
    output({ type: "response", id, success: true, data: { disposition: "queued" } });
    setTimeout(() => emit("agent_settled"), 100);
  }
  if (type === "prompt") {
    if (existsSync(`${cwd}/reject`)) {
      output({ type: "response", id, success: false, error: "no model configured" });
      continue;
    }
    if (message === "handled by RPC hook") {
      // An input hook can start its own run before reporting that it consumed ours.
      prompt(message);
      output({ type: "response", id, success: true, data: { disposition: "handled" } });
      continue;
    }
    if (message === "transform after hook") {
      prompt("independent run");
      // Pi shuts down on stdin EOF, including during an async input hook.
      process.stdin.once("end", () => process.exit(0));
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    output({ type: "response", id, success: true, data: { disposition: "started" } });
    prompt(message === "rewrite me" || message === "transform after hook" ? "immediate follow-up" : message);
  }
}
handlers.get("session_shutdown")?.({}, ctx);
