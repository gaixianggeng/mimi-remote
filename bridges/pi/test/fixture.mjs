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
if (!existsSync(file)) writeFileSync(file, JSON.stringify(header) + "\n");
const entries = readFileSync(file, "utf8").trim().split("\n").map(JSON.parse);
const sessionId = entries[0].id;
let leaf = entries.at(-1).type === "session" ? null : entries.at(-1).id;
let counter = entries.length;
const handlers = new Map();
const rpc = arg("--mode") === "rpc";
let resumeInput;
let deferredInput;
const ctx = {
  mode: "tui", cwd, isIdle: () => true, shutdown: () => process.exit(4), ui: { notify() {} },
  sessionManager: {
    getSessionId: () => sessionId, getSessionFile: () => file, getHeader: () => entries[0], getLeafId: () => leaf,
  },
};
const output = (frame) => console.log(JSON.stringify(frame));
const emit = (type, fields = {}) => {
  const event = { type, ...fields };
  if (rpc) output(event);
  else handlers.get(type)?.(event, ctx);
};
function prompt(text) {
  for (const role of ["user", "assistant"]) {
    const message = { role, timestamp: 1700000000000 + counter, content: role === "user" ? text : `reply ${text}` };
    emit("message_start", { message });
    if (role === "assistant") {
      for (const delta of ["reply ", text]) {
        emit("message_update", { message, assistantMessageEvent: { type: "text_delta", delta } });
      }
    }
    const entry = { type: "message", id: String(counter++), parentId: leaf, message };
    leaf = entry.id;
    appendFileSync(file, JSON.stringify(entry) + "\n");
    emit("message_end", { message });
  }
  emit("agent_settled");
}
if (!rpc) {
  const { default: extension } = await import(pathToFileURL(process.env.TEST_PI_EXTENSION));
  extension({
    on: (type, handler) => handlers.set(type, handler),
    sendUserMessage(text) {
      // Pi returns void and emits no turn events when an input hook handles the prompt.
      if (text === "handled by extension") return;
      if (deferredInput) return deferredInput(text);
      if (text === "wait for desktop") {
        const gate = Promise.withResolvers();
        resumeInput = gate.resolve;
        gate.promise.then(() => prompt("transformed by extension"));
        // Pi drains input queued during agent_settled in the previous run's context.
        const settled = Promise.withResolvers();
        deferredInput = settled.resolve;
        settled.promise.then(() => {
          emit("input", { text: "during settle", source: "extension" });
          prompt("during settle");
          console.log("drained");
        });
        console.log("waiting");
      } else prompt(text);
    },
  });
  await handlers.get("session_start")({}, ctx);
  console.log("ready");
}
for await (const line of createInterface({ input: process.stdin })) {
  if (!rpc) {
    prompt(line);
    resumeInput?.();
    continue;
  }
  const { id, type, message } = JSON.parse(line);
  if (type === "get_state") output({ type: "response", id, success: true, data: { sessionId, sessionFile: file } });
  if (type === "prompt") {
    if (existsSync(`${cwd}/reject`)) {
      output({ type: "response", id, success: false, error: "no model configured" });
      continue;
    }
    output({ type: "response", id, success: true });
    prompt(message);
  }
}
handlers.get("session_shutdown")?.({}, ctx);
