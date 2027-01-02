import { expect, test } from "bun:test";
import { mkdtemp, mkdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import type { Options, SpawnedProcess } from "@anthropic-ai/claude-agent-sdk";
import { classifyProvider, configuredProvider } from "../src/claude/providerEnv.ts";
import { Session } from "../src/session/session.ts";
import { HandoffManager } from "../src/runtime/handoff.ts";
import { ThreadManager, type ManagerOptions } from "../src/runtime/manager.ts";
import { runSettingsFor } from "../src/runtime/settings.ts";
import { ScriptedQuery } from "./support/scripted-query.ts";

async function fixture({ withChild = false, idleCloseMs }: { withChild?: boolean; idleCloseMs?: number } = {}) {
  const root = await mkdtemp(path.join(tmpdir(), "mimi-release-"));
  const previous = process.env.CLAUDE_CONFIG_DIR;
  process.env.CLAUDE_CONFIG_DIR = root;
  await mkdir(path.join(root, "sessions"));
  class DrainingQuery extends ScriptedQuery {
    tail?: Record<string, unknown>;
    override attach(prompt: AsyncIterable<unknown>) {
      void (async () => {
        for await (const _ of prompt) { /* consume until EOF */ }
        if (this.tail) this.emit(this.tail);
        this.close();
      })();
    }
  }
  let script: DrainingQuery;
  let child: SpawnedProcess | undefined;
  let exited: Promise<void> | undefined;
  const exitChild = async () => {
    if (child && child.exitCode === null) child.stdin.end();
    await exited;
  };
  const manager = new ThreadManager({
    claudeExecutable: () => "unused",
    log: () => {},
    idleCloseMs,
    startQuery: (({ prompt, options }: { prompt: AsyncIterable<unknown>; options: Options }) => {
      // 首代进程只等待 stdin EOF，让测试分别控制 pump 收尾和真实 exit。
      if (withChild && !child) {
        const processHandle = options.spawnClaudeCodeProcess!({
          command: process.execPath, args: ["-e", "await Bun.stdin.text()"], cwd: root,
          env: {}, signal: new AbortController().signal,
        });
        child = processHandle;
        exited = new Promise<void>((resolve) => processHandle.once("exit", () => resolve()));
      }
      script = new DrainingQuery();
      script.attach(prompt);
      return script;
    }) as unknown as ManagerOptions["startQuery"],
  });
  const runtime = manager.create(root, runSettingsFor({ sandbox: "dangerFullAccess" }));
  const request = { input: [{ type: "text" as const, text: "test", text_elements: [] }], clientUserMessageId: null, settings: {} };
  const turn = await runtime.startTurn(request);
  const session = new Session("fixture");
  const generation = session.attach(undefined, () => {}, false).generation;
  const context = { session, generation };
  const handoffs = new HandoffManager(manager, 300, 80);
  const threadId = runtime.threadId;
  const params = { threadId, revision: runtime.handoffRevision, turnId: turn.id, target: "terminal" as const, cwd: root };
  const prepare = (verify = async () => {}) => handoffs.prepare(params, context, verify);
  const result = () => script.emit({ type: "result", subtype: "success", user_message_uuids: [turn.id] });
  const tasks = (active: boolean) => script.emit({
    type: "system", subtype: "background_tasks_changed", tasks: active ? [{ task_id: "job", task_type: "local_agent" }] : [],
  });
  const interrupted = async () => {
    for (let i = 0; i < 60 && !script.interrupts; i++) await Bun.sleep(2);
    expect(script.interrupts).toBe(1);
  };
  const holder = (content = JSON.stringify({ sessionId: threadId, pid: process.pid })) =>
    writeFile(path.join(root, "sessions", "test.json"), content);
  return {
    runtime, handoffs, params, context, request, get script() { return script; },
    prepare, result, tasks, interrupted, holder, exitChild,
    async [Symbol.asyncDispose]() {
      await exitChild();
      await manager.closeAll();
      if (previous === undefined) delete process.env.CLAUDE_CONFIG_DIR;
      else process.env.CLAUDE_CONFIG_DIR = previous;
      await rm(root, { recursive: true, force: true });
    },
  };
}

const reason = (reason: string) => ({ data: { reason, accepted: false } });

test("result before background completion keeps the query live, then releases and expires", async () => {
  await using f = await fixture();
  const pending = f.prepare();
  await f.interrupted();
  f.tasks(true);
  f.result();
  await Bun.sleep(55);
  expect(f.runtime.handoffState).toMatchObject({ queryState: "running", backgroundTaskCount: 1 });
  await expect(f.prepare()).rejects.toMatchObject(reason("handoff_in_progress"));
  f.tasks(false);
  const release = await pending;
  expect(release.released).toBe(true);
  expect(f.runtime.releasedForHandoff).toBe(true);
  await Bun.sleep(release.holdMs + 20);
  expect(f.handoffs.isHeld(f.runtime.threadId)).toBe(false);
});

test("timeout preserves a live subagent and cancels handoff", async () => {
  await using f = await fixture();
  f.tasks(true);
  const pending = f.prepare();
  await expect(pending).rejects.toMatchObject(reason("background_tasks"));
  expect(f.script.interrupts).toBe(0);
  expect(f.runtime.handoffState.backgroundTaskCount).toBe(1);
  expect(f.runtime.hasLiveProcess()).toBe(true);
  expect(f.handoffs.isHeld(f.runtime.threadId)).toBe(false);
});

test("an interrupt receipt is not a terminal result, neither is a pump crash", async () => {
  await using f = await fixture();
  const pending = f.prepare();
  await f.interrupted();
  f.script.close();
  await expect(pending).rejects.toMatchObject(reason("handoff_changed"));
});

test("still_queued blocks release even if the interrupted result follows", async () => {
  await using f = await fixture();
  Object.assign(f.script, { interrupt: async () => {
    f.result();
    return { still_queued: ["next"] };
  } });
  await expect(f.prepare()).rejects.toMatchObject(reason("queued_input"));
  expect(f.runtime.hasLiveProcess()).toBe(true);
});

test("queued input blocks a drained pump until child exit, then a replacement query idles and hands off", async () => {
  await using f = await fixture({ withChild: true, idleCloseMs: 20 });
  Object.assign(f.script, { interrupt: async () => ({ still_queued: ["unconsumed"] }) });
  await f.runtime.interrupt(f.params.turnId);
  f.result();
  await f.runtime.close();
  expect(f.runtime.handoffState).toMatchObject({ queryState: "closing", pendingInput: true });
  const prepareIdle = () => f.handoffs.prepare(
    { ...f.params, revision: f.runtime.handoffRevision, turnId: undefined }, f.context, async () => {},
  );
  await expect(prepareIdle()).rejects.toMatchObject(reason("queued_input"));
  await f.exitChild();
  expect(f.runtime.handoffState).toMatchObject({ queryState: "closed", pendingInput: false });

  const next = await f.runtime.startTurn(f.request);
  f.script.emit({ type: "result", subtype: "success", user_message_uuids: [next.id], queued_turn_count: 0 });
  for (let i = 0; i < 100 && f.runtime.handoffState.queryState !== "closed"; i++) await Bun.sleep(5);
  expect(f.runtime.lastResultTurnId).toBe(next.id);
  expect(f.runtime.handoffState).toMatchObject({ queryState: "closed", pendingInput: false });
  expect((await prepareIdle()).released).toBe(true);
});

test("an interrupt receipt arriving after exit cannot resurrect input in the replacement query", async () => {
  await using f = await fixture({ withChild: true });
  const receipt = Promise.withResolvers<{ still_queued: string[] }>();
  Object.assign(f.script, { interrupt: () => receipt.promise });
  const stopped = f.runtime.interrupt(f.params.turnId);
  expect(f.runtime.handoffState.pendingInput).toBe(true);
  await f.exitChild();
  expect(f.runtime.handoffState.pendingInput).toBe(false);
  await f.runtime.close();
  const next = await f.runtime.startTurn(f.request);
  const currentReceipt = Promise.withResolvers<void>();
  Object.assign(f.script, { interrupt: () => currentReceipt.promise });
  const currentStop = f.runtime.interrupt(next.id);
  receipt.resolve({ still_queued: ["late"] });
  await stopped;
  expect(f.runtime.handoffState.pendingInput).toBe(true);
  currentReceipt.resolve();
  await currentStop;
  expect(f.runtime.handoffState.pendingInput).toBe(false);
});

test("pump exit without a spawned child retires queued turns and outstanding interrupt receipts", async () => {
  await using f = await fixture();
  const receipt = Promise.withResolvers<{ still_queued: string[] }>();
  Object.assign(f.script, { interrupt: () => receipt.promise });
  const stopped = f.runtime.interrupt(f.params.turnId);
  f.script.emit({ type: "result", subtype: "success", queued_turn_count: 1, user_message_uuids: [f.params.turnId] });
  await f.runtime.close();
  expect(f.runtime.handoffState.pendingInput).toBe(false);
  receipt.resolve({ still_queued: ["late"] });
  await stopped;
  expect(f.runtime.releasedForHandoff).toBe(true);
});

test("a task notification followed by continuation is never interrupted a second time", async () => {
  await using f = await fixture();
  const pending = f.prepare();
  await f.interrupted();
  f.tasks(true);
  f.result();
  f.script.emit({ type: "system", subtype: "task_notification", run_id: "later" });
  f.tasks(false);
  f.script.emit({ type: "system", subtype: "init" });
  await expect(pending).rejects.toMatchObject(reason("handoff_changed"));
  expect(f.runtime.activeTurnId).toBeDefined();
  expect(f.script.interrupts).toBe(1);
});

test("fresh holder after close and unreadable registry both fail closed", async () => {
  await using f = await fixture();
  let scans = 0;
  const pending = f.prepare(async () => { if (++scans === 2) await f.holder(); });
  await f.interrupted();
  f.result();
  await expect(pending).rejects.toMatchObject(reason("owned_elsewhere"));
  await f.holder("not-json");
  await expect(f.prepare()).rejects.toMatchObject(reason("holder_unknown"));
});

test("explicit holder, stale confirmation, changed connection or writer prevent interruption", async () => {
  await using f = await fixture();
  const { threadId } = f.params;
  await expect(f.handoffs.write(threadId, () => f.prepare())).rejects.toMatchObject(reason("handoff_busy"));
  await expect(f.handoffs.prepare({ ...f.params, turnId: "stale" }, f.context, async () => {}))
    .rejects.toMatchObject(reason("handoff_changed"));
  await f.holder();
  await expect(f.prepare()).rejects.toMatchObject(reason("owned_elsewhere"));
  f.context.session.detach(f.context.generation);
  await expect(f.prepare()).rejects.toMatchObject(reason("handoff_disconnected"));
  expect(f.script.interrupts).toBe(0);
});

test("a reserved start during model change cannot be confirmed as an active turn", async () => {
  await using f = await fixture();
  f.result();
  await Bun.sleep(1);
  const gate = Promise.withResolvers<void>();
  f.script.settingsGate = gate.promise;
  const next = f.runtime.startTurn({ ...f.request, settings: { model: "other" } });
  try {
    expect(f.runtime.activeTurnId).toBeDefined();
    expect(f.runtime.interruptibleTurnId).toBeUndefined();
    await expect(f.prepare()).rejects.toMatchObject(reason("handoff_changed"));
    expect(f.script.interrupts).toBe(0);
  } finally {
    gate.resolve();
    await next;
  }
});

test("provider summaries expose only categories and respect explicit process routing", async () => {
  await using f = await fixture();
  const root = f.params.cwd;
  const custom = { ANTHROPIC_BASE_URL: "https://gateway.invalid" };
  expect(classifyProvider({})).toBe("officialCandidate");
  expect(classifyProvider({ CLAUDE_CODE_USE_VERTEX: "true" })).toBe("thirdPartyProvider");
  expect(classifyProvider(custom)).toBe("customEndpoint");
  await writeFile(path.join(root, "settings.json"), JSON.stringify({ env: custom }));
  expect(await configuredProvider(root, {})).toBe("customEndpoint");
  expect(await configuredProvider(root, { ANTHROPIC_BASE_URL: "https://api.anthropic.com" })).toBe("officialCandidate");
  await writeFile(path.join(root, "settings.json"), "{");
  expect(await configuredProvider(root, {})).toBe("unknown");
});

test("a result with queued turns blocks handoff without a still_queued receipt", async () => {
  await using f = await fixture();
  const pending = f.prepare();
  await f.interrupted();
  f.script.emit({ type: "result", subtype: "success", queued_turn_count: 1, user_message_uuids: [f.params.turnId] });
  await expect(pending).rejects.toMatchObject(reason("queued_input"));
  expect(f.runtime.hasLiveProcess()).toBe(true);
});

test("normal interrupt still awaiting a receipt blocks handoff after an early result", async () => {
  await using f = await fixture();
  const receipt = Promise.withResolvers<{ still_queued: string[] }>();
  Object.assign(f.script, { interrupt: () => receipt.promise });
  const stopped = f.runtime.interrupt(f.params.turnId);
  f.result();
  await Bun.sleep(1);
  const idle = { ...f.params, turnId: undefined };
  await expect(f.handoffs.prepare(idle, f.context, async () => {})).rejects.toMatchObject(reason("queued_input"));
  receipt.resolve({ still_queued: [f.params.turnId] });
  await stopped;
  expect(f.runtime.handoffState.pendingInput).toBe(false);
});

test("the target can finish naturally while waiting for a known background agent", async () => {
  await using f = await fixture();
  f.tasks(true);
  const pending = f.prepare();
  await Bun.sleep(45);
  expect(f.script.interrupts).toBe(0);
  f.result();
  f.tasks(false);
  expect((await pending).released).toBe(true);
  expect(f.script.interrupts).toBe(0);
});

test("a final write-loss frame after EOF prevents a misleading release", async () => {
  await using f = await fixture();
  f.script.tail = { type: "system", subtype: "session_writes_lost", lost: ["transcript"], transcript_session_ids: [f.params.threadId] };
  const pending = f.prepare();
  await f.interrupted();
  f.result();
  await expect(pending).rejects.toMatchObject(reason("transcript_unavailable"));
});
