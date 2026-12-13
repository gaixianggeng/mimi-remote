import { expect, test } from "bun:test";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import { AcpClient } from "../src/acp/client.ts";
import type { MemberStatus, SwarmSnapshot } from "../src/agy/swarm.ts";
import { ThreadRuntime, type RuntimeHost } from "../src/runtime/threadRuntime.ts";
import { FakeAgyWorld } from "./support/fake-agy.ts";

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((r) => { resolve = r; });
  return { promise, resolve };
}

function roster(status: MemberStatus): SwarmSnapshot {
  return {
    availability: "available",
    members: [{ conversationId: "worker", name: "review", memberStatus: status, role: "Reviewer" }],
  };
}

// 通过真实 ACP framing 连接进程内的合成数据源。测试时钟只在测试显式放行时前进。
async function harness(scenario: "normal" | "requests" | "delayedRoster" = "normal") {
  const delayedRoster = scenario === "delayedRoster";
  const approvals = new Map<string, { params: Record<string, unknown>; decide: (value: unknown) => void }>();
  const pending = deferred<void>();
  const approved = deferred<unknown>();
  const rejected = deferred<unknown>();
  const world = new FakeAgyWorld({
    onPrompt: async ({ emitUpdate, requestPermission }) => {
      emitUpdate({
        sessionUpdate: "tool_call", toolCallId: "add", kind: "other", title: "Run swarm",
        status: "completed", rawInput: { action: "add", name: "review" },
        rawOutput: delayedRoster ? {} : { conversation_id: "worker" },
      });
      if (delayedRoster) {
        emitUpdate({
          sessionUpdate: "tool_call", toolCallId: "worker:step", kind: "execute",
          title: "Check snapshots", status: "in_progress",
        });
      }
      if (scenario === "requests") {
        for (const command of ["first", "second"]) {
          void requestPermission({
            toolCallId: "worker:" + command, title: "Run " + command, kind: "execute", rawInput: { command },
          }, [
            { optionId: "yes-" + command, name: "Allow once", kind: "allow_once" },
            { optionId: "no-" + command, name: "Reject", kind: "reject_once" },
          ]).then((result) => (command === "first" ? approved : rejected).resolve(result));
        }
      }
      return { stopReason: "end_turn" };
    },
  });
  const transport = await world.spawnTransport({ executable: "fake-agy", cwd: "/workspace" });
  const client = new AcpClient(transport, { clientInfo: { name: "test", version: "1" } });
  await client.initialize();
  let now = 0;
  let current: SwarmSnapshot = delayedRoster ? { availability: "missing", members: [] } : roster("running");
  let paused = deferred<void>();
  let clockTick = deferred<void>();
  const completed = deferred<string>();
  let latest: Record<string, unknown> = {};
  let releaseCount = 0;
  const host: RuntimeHost = {
    idleCloseMs: 0,
    acquireClient: async () => client,
    releaseClient: () => { releaseCount++; },
    swarmRoster: async () => current,
    swarmClock: {
      now: () => now,
      pause: async (signal) => {
        const resume = () => clockTick.resolve();
        signal.addEventListener("abort", resume, { once: true });
        paused.resolve();
        await clockTick.promise;
        signal.removeEventListener("abort", resume);
      },
    },
    publish: (_tid, method, params) => {
      const item = params.item as ThreadItem | undefined;
      if (item?.type === "collabAgentToolCall" && item.id.endsWith(":swarm-roster")) {
        latest = item.agentsStates.worker as Record<string, unknown>;
      }
      if (method === "turn/completed") completed.resolve((params.turn as { status: string }).status);
    },
    request: async (_tid, _method, params, signal) => new Promise((resolve, reject) => {
      approvals.set(String(params.command), { params, decide: resolve });
      signal.addEventListener("abort", () => reject(new Error("aborted")), { once: true });
      if (approvals.size === 2) pending.resolve();
    }),
  };
  const runtime = new ThreadRuntime("", "/workspace", host,
    { mode: "default", model: undefined, effort: undefined, executionPolicy: { type: "workspaceWrite", networkAccess: false } }, false);
  const root = await runtime.initializeNewSession();
  await runtime.startTurn({
    input: [{ type: "text", text: "/swarm", text_elements: [] }], clientUserMessageId: null, settings: {},
  });
  await Promise.race([paused.promise, completed.promise]);
  return {
    runtime, root, client, approvals, pending, approved, rejected,
    latest: () => latest,
    released: () => releaseCount,
    completed: completed.promise,
    tick(next: SwarmSnapshot, elapsed = 1500) {
      current = next;
      now += elapsed;
      paused = deferred<void>();
      clockTick.resolve();
      clockTick = deferred<void>();
      return Promise.race([paused.promise, completed.promise]);
    },
    async close() {
      await runtime.close();
      await client.close();
    },
  };
}

test("a late roster after an empty add receipt keeps the turn open without exposing the worker command", async () => {
  const h = await harness("delayedRoster");
  try {
    expect(h.runtime.isBusy()).toBe(true);
    const before = h.runtime.liveHistoryTurns()!.at(-1)!;
    expect(before.items.some(item => item.type === "commandExecution" || item.type === "collabAgentToolCall")).toBe(false);
    await h.tick(roster("running"));
    expect(h.latest()).toMatchObject({ memberStatus: "running", activity: "Check snapshots", nickname: "@review" });
    const after = h.runtime.liveHistoryTurns()!.at(-1)!;
    expect(after.items.some(item => item.type === "commandExecution")).toBe(false);
    await h.tick(roster("completed"));
    expect(await h.completed).toBe("completed");
    expect(h.latest()).toMatchObject({ memberStatus: "completed", activity: "Check snapshots" });
    expect(h.latest().activityStatus).toBeUndefined();
  } finally {
    await h.close();
  }
});

test("coordinator returns first, two approvals survive a roster refresh and resolve independently", async () => {
  const h = await harness("requests");
  try {
    await h.pending.promise;
    expect(h.runtime.isBusy()).toBe(true);
    expect(h.released()).toBe(1);
    const first = h.approvals.get("first")!;
    const second = h.approvals.get("second")!;
    expect(first.params).toMatchObject({
      threadId: h.root, sourceKind: "swarm_member", swarmMemberId: "worker", command: "first",
    });
    expect(second.params.itemId).not.toEqual(first.params.itemId);
    await h.tick(roster("parked"));
    expect(h.latest()).toMatchObject({ pendingApprovalCount: 2, role: "Reviewer", memberStatus: "parked" });
    first.decide({ decision: "accept" });
    expect(await h.approved.promise).toEqual({ outcome: { outcome: "selected", optionId: "yes-first" } });
    expect(h.latest().pendingApprovalCount).toBe(1);
    expect(h.latest().message).toContain("awaiting approval");
    second.decide({ decision: "decline" });
    expect(await h.rejected.promise).toEqual({ outcome: { outcome: "selected", optionId: "no-second" } });
    expect(h.latest().pendingApprovalCount).toBe(0);
    expect(h.latest().message).not.toContain("approval");
    await h.tick(roster("completed"));
    expect(await h.completed).toBe("completed");
    expect(h.latest().memberStatus).toBe("completed");
    expect(h.released()).toBe(2);
  } finally {
    await h.close();
  }
});

test("background Stop wakes the waiter and cancels only unfinished work", async () => {
  const h = await harness("requests");
  try {
    await h.pending.promise;
    h.runtime.interrupt(h.runtime.activeTurnId);
    expect(await h.completed).toBe("interrupted");
    expect(h.latest()).toMatchObject({ memberStatus: "cancelled", pendingApprovalCount: 0, statusSource: "interrupt" });
    expect(await h.approved.promise).toEqual({ outcome: { outcome: "cancelled" } });
  } finally {
    await h.close();
  }
});

test("a transient unreadable roster can recover, prolonged loss leaves outcome unconfirmed", async () => {
  const h = await harness();
  try {
    await h.tick({ availability: "unreadable", members: [] });
    expect(h.runtime.isBusy()).toBe(true);
    await h.tick(roster("running"));
    await h.tick({ availability: "missing", members: [] });
    await h.tick({ availability: "missing", members: [] }, 4500);
    expect(await h.completed).toBe("completed");
    expect(h.latest()).toMatchObject({ memberStatus: "unknown", statusSource: "rosterUnavailable" });
  } finally {
    await h.close();
  }
});

for (const reason of ["timeout", "processExit"] as const) {
  test("background " + reason + " is observable without claiming worker success", async () => {
    const h = await harness();
    try {
      if (reason === "processExit") await h.client.close();
      await h.tick(roster("running"), 30 * 60_000);
      expect(await h.completed).toBe("failed");
      expect(h.latest()).toMatchObject({ memberStatus: "unknown", statusSource: reason });
    } finally {
      await h.close();
    }
  });
}
