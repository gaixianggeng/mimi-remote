import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { mkdtemp, mkdir, rm, stat, utimes, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import { serveConnection } from "@mimi/appserver-kit/server/connection.ts";
import { SessionRegistry } from "@mimi/appserver-kit/session/registry.ts";
import type { TranscriptActivityInfo } from "../src/agy/transcript.ts";
import { createApp } from "../src/app.ts";
import { desktopOwnerSummary } from "../src/handlers/threads.ts";
import {
  ExternalActivityWatcher,
  transcriptRevisionOf,
  type ExternalActivityEvent,
} from "../src/runtime/externalWatcher.ts";
import { FakeAgyWorld } from "./support/fake-agy.ts";

describe("gh-1240: AGY external activity & transcript growth live sync", () => {
  let tempRoot = "";
  let fakeHome = "";
  let workspaceDir = "";
  let stateDir = "";

  beforeEach(async () => {
    tempRoot = await mkdtemp(path.join(os.tmpdir(), "mimi-agy-gh1240-"));
    fakeHome = path.join(tempRoot, "home");
    workspaceDir = path.join(tempRoot, "workspace");
    stateDir = path.join(tempRoot, "state");
    await mkdir(path.join(fakeHome, ".gemini", "antigravity-cli", "conversations"), { recursive: true });
    await mkdir(workspaceDir, { recursive: true });
  });

  afterEach(async () => {
    if (tempRoot) {
      await rm(tempRoot, { recursive: true, force: true });
    }
  });

  async function writeTranscript(sessionId: string, steps: readonly Record<string, unknown>[]): Promise<string> {
    const logsDir = path.join(fakeHome, ".gemini", "antigravity-cli", "brain", sessionId, ".system_generated", "logs");
    await mkdir(logsDir, { recursive: true });
    const filePath = path.join(logsDir, "transcript_full.jsonl");
    await writeFile(filePath, `${steps.map((s) => JSON.stringify(s)).join("\n")}\n`, "utf8");
    return filePath;
  }

  test("unit: desktopOwnerSummary uses epoch ms integer and transcriptRevisionOf stays opaque", () => {
    const summary = desktopOwnerSummary(1_765_000_123_456.78, 9911);
    expect(summary.statusUpdatedAt).toBe(1_765_000_123_456);
    expect(typeof summary.statusUpdatedAt).toBe("number");
    expect(summary.pid).toBe(9911);

    const rev = transcriptRevisionOf(4096, 1_765_000_123_456.9);
    expect(rev).toBe("v1:4096:1765000123456");
    expect(rev).not.toContain("/");
    expect(rev).not.toContain("9911");
  });

  test("unit: ExternalActivityWatcher handles start, throttled growth, zero-push idle/touch, release, own-turn skip, and cleanup", async () => {
    let clock = 1_765_000_000_000;
    const subscribed = new Set<string>(["s1"]);
    let ownBusy = false;
    let currentInfo: TranscriptActivityInfo | undefined = {
      path: path.join(tempRoot, "s1", "transcript_full.jsonl"),
      size: 100,
      mtimeMs: clock,
      externallyBusy: false,
    };
    const events: ExternalActivityEvent[] = [];
    const watcher = new ExternalActivityWatcher({
      subscribedThreads: () => subscribed,
      hasOwnActiveTurn: () => ownBusy,
      hasBroadcast: () => false,
      inspect: async () => currentInfo,
      onEvent: (event) => events.push(event),
      log: () => {},
      pollMs: 60_000,
      growthThrottleMs: 1_500,
      fsDebounceMs: 10,
      now: () => clock,
    });

    try {
      // Initial baseline while idle -> 0 events.
      watcher.syncTracked();
      await watcher.scanNow();
      expect(events).toHaveLength(0);

      // Pure mtime touch while idle -> 0 events.
      clock += 500;
      currentInfo = { ...currentInfo!, mtimeMs: clock };
      await watcher.scanNow();
      expect(events).toHaveLength(0);

      // External start -> ownership event.
      clock += 500;
      const startTs = clock;
      currentInfo = { ...currentInfo!, size: 220, mtimeMs: startTs, externallyBusy: true, holderPid: 4321 };
      await watcher.scanNow();
      expect(events).toHaveLength(1);
      expect(events[0]).toMatchObject({
        threadId: "s1",
        reason: "ownership",
        externalActivity: "busy",
        externallyBusy: true,
        holderPid: 4321,
        ownerStatusUpdatedAt: startTs,
        transcriptRevision: `v1:220:${startTs}`,
        transcriptUpdatedAt: startTs,
      });

      // Unchanged size while busy -> 0 push (even if mtime touched).
      clock += 2_000;
      currentInfo = { ...currentInfo!, mtimeMs: clock };
      await watcher.scanNow();
      expect(events).toHaveLength(1);

      // Growth after throttle window -> immediate leading transcript_growth, ownerStatusUpdatedAt unchanged.
      clock += 100;
      const growth1Ts = clock;
      currentInfo = { ...currentInfo!, size: 350, mtimeMs: growth1Ts };
      await watcher.scanNow();
      expect(events).toHaveLength(2);
      expect(events[1]).toMatchObject({
        reason: "transcript_growth",
        externalActivity: "busy",
        ownerStatusUpdatedAt: startTs,
        transcriptRevision: `v1:350:${growth1Ts}`,
        transcriptUpdatedAt: growth1Ts,
      });

      // Rapid burst within throttle window (1500ms) -> coalesced (not immediately emitted).
      clock += 200;
      currentInfo = { ...currentInfo!, size: 420, mtimeMs: clock };
      await watcher.scanNow();
      clock += 200;
      const growth2Ts = clock;
      currentInfo = { ...currentInfo!, size: 510, mtimeMs: growth2Ts };
      await watcher.scanNow();
      expect(events).toHaveLength(2);

      // External release cancels pending throttle and emits released immediately.
      clock += 100;
      const releaseTs = clock;
      currentInfo = { ...currentInfo!, size: 640, mtimeMs: releaseTs, externallyBusy: false, holderPid: null };
      await watcher.scanNow();
      expect(events).toHaveLength(3);
      expect(events[2]).toMatchObject({
        reason: "released",
        externalActivity: "idle",
        externallyBusy: false,
        holderPid: null,
        ownerStatusUpdatedAt: null,
        transcriptRevision: `v1:640:${releaseTs}`,
        transcriptUpdatedAt: releaseTs,
      });

      // Own turn active -> completely skipped.
      ownBusy = true;
      clock += 2_000;
      currentInfo = { ...currentInfo!, size: 900, mtimeMs: clock, externallyBusy: true };
      await watcher.scanNow();
      expect(events).toHaveLength(3);
      ownBusy = false;

      // Unsubscribe clears tracked threads & poll timer completely.
      subscribed.clear();
      watcher.syncTracked();
      expect(watcher.stats()).toEqual({ trackedThreads: 0, activeFileWatchers: 0, pollActive: false });
    } finally {
      watcher.stop();
    }
  });

  test("unit: observe() during already-busy state (e.g. thread/list or thread/read) does NOT swallow transcript_growth", async () => {
    let clock = 1_765_000_000_000;
    const subscribed = new Set<string>(["s-observe"]);
    const fakePath = path.join(tempRoot, "s-observe", "transcript_full.jsonl");
    let currentInfo: TranscriptActivityInfo = {
      path: fakePath,
      size: 200,
      mtimeMs: clock,
      externallyBusy: true,
      holderPid: 1111,
    };
    const events: ExternalActivityEvent[] = [];
    const watcher = new ExternalActivityWatcher({
      subscribedThreads: () => subscribed,
      hasOwnActiveTurn: () => false,
      hasBroadcast: () => true,
      inspect: async () => currentInfo,
      onEvent: (event) => events.push(event),
      log: () => {},
      pollMs: 60_000,
      growthThrottleMs: 1_500,
      fsDebounceMs: 10,
      now: () => clock,
    });

    try {
      // Seed initial busy state via observe() (simulating thread/resume).
      watcher.observe("s-observe", currentInfo);
      expect(events).toHaveLength(0);

      // Past throttle window, computer appends bytes and a concurrent thread/list/read calls observe() with the grown info.
      clock += 2_000;
      const grownTs = clock;
      currentInfo = { ...currentInfo, size: 480, mtimeMs: grownTs };
      watcher.observe("s-observe", currentInfo);

      // Next scan MUST still detect the growth and emit transcript_growth (not swallowed by observe()).
      await watcher.scanNow();
      expect(events).toHaveLength(1);
      expect(events[0]).toMatchObject({
        threadId: "s-observe",
        reason: "transcript_growth",
        externalActivity: "busy",
        transcriptRevision: `v1:480:${grownTs}`,
        transcriptUpdatedAt: grownTs,
      });

      // Within throttle window, another append schedules pendingGrowth; an interleaved observe() must NOT swallow trailing emit.
      clock += 100;
      const burst1Ts = clock;
      currentInfo = { ...currentInfo, size: 600, mtimeMs: burst1Ts };
      await watcher.scanNow();
      expect(events).toHaveLength(1);

      clock += 100;
      const burst2Ts = clock;
      currentInfo = { ...currentInfo, size: 720, mtimeMs: burst2Ts };
      watcher.observe("s-observe", currentInfo);
      await watcher.scanNow();
      expect(events).toHaveLength(1);

      // Advance clock past throttle window and trigger another scan -> must emit latest revision.
      clock += 1_500;
      const burst3Ts = clock;
      currentInfo = { ...currentInfo, size: 840, mtimeMs: burst3Ts };
      await watcher.scanNow();
      expect(events).toHaveLength(2);
      expect(events[1]).toMatchObject({
        reason: "transcript_growth",
        transcriptRevision: `v1:840:${burst3Ts}`,
      });
    } finally {
      watcher.stop();
    }
  });

  async function createTwoClientHarness(world: FakeAgyWorld) {
    let appRef: ReturnType<typeof createApp> | undefined;
    const registry = new SessionRegistry({
      idleTtlMs: 60_000,
      onExpire: (session) => appRef?.manager.unsubscribeSession(session),
    });
    const app = createApp({
      stateDir,
      log: () => {},
      agyExecutable: () => "/usr/local/bin/fake-agy",
      probeAgy: async () => ({ version: "1.5.14" }),
      spawnTransport: world.spawnTransport,
      env: () => ({ HOME: fakeHome }),
      broadcast: (frame, subscribers) => registry.publishAll(frame, subscribers),
      externalActivityPollMs: 40,
      transcriptGrowthThrottleMs: 120,
      transcriptWatchDebounceMs: 15,
    });
    appRef = app;
    registry.onCreate = (session) => session.setBusyCheck(() => app.manager.isSessionBusy(session));

    const connectClient = async (sessionKey?: string) => {
      const clientIn = new PassThrough();
      const clientOut = new PassThrough();
      let seq = 0;
      const pending = new Map<number, { resolve: (v: unknown) => void; reject: (e: Error) => void }>();
      const notifications: Array<Record<string, unknown>> = [];

      let buffer = "";
      clientOut.on("data", (chunk: Buffer) => {
        buffer += chunk.toString("utf8");
        while (true) {
          const idx = buffer.indexOf("\n");
          if (idx < 0) break;
          const line = buffer.slice(0, idx).trim();
          buffer = buffer.slice(idx + 1);
          if (!line) continue;
          const frame = JSON.parse(line) as { id?: number; method?: string; result?: unknown; error?: { message: string } };
          if (typeof frame.id === "number" && !frame.method) {
            const waiter = pending.get(frame.id);
            if (waiter) {
              pending.delete(frame.id);
              if (frame.error) waiter.reject(new Error(frame.error.message));
              else waiter.resolve(frame.result);
            }
          } else {
            notifications.push(frame as Record<string, unknown>);
          }
        }
      });

      const served = serveConnection(clientIn, clientOut, {
        registry,
        router: app.router,
        log: () => {},
        onClientResponse: (session, generation, frame) => app.manager.handleClientResponse(session, generation, frame),
        onAnonymousSessionEnd: (session) => app.manager.unsubscribeSession(session),
      });

      const rpc = <T = unknown>(method: string, params: Record<string, unknown> = {}): Promise<T> =>
        new Promise<T>((resolve, reject) => {
          const id = ++seq;
          pending.set(id, { resolve: resolve as (v: unknown) => void, reject });
          clientIn.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
        });

      if (sessionKey) {
        clientIn.write(`${JSON.stringify({ jsonrpc: "2.0", method: "_alleycat/attach", params: { sessionKey } })}\n`);
      }
      await rpc("initialize", { clientInfo: { name: "test", version: "1.0.0" } });

      return {
        rpc,
        notifications,
        async disconnect() {
          clientIn.end();
          await served.catch(() => {});
        },
      };
    };

    return { app, registry, connectClient };
  }

  async function waitForNotification(
    notifications: Array<Record<string, unknown>>,
    predicate: (frame: Record<string, unknown>) => boolean,
    label: string,
  ): Promise<Record<string, unknown>> {
    for (let i = 0; i < 150; i += 1) {
      const found = notifications.find(predicate);
      if (found) return found;
      await new Promise((r) => setTimeout(r, 20));
    }
    throw new Error(`timed out waiting for ${label}; got=${JSON.stringify(notifications)}`);
  }

  test("e2e: AGY pushes ownership, throttled subscriber-only transcript_growth, and released with opaque revision & cleanup", async () => {
    const sessionId = "gh1240-agy-e2e";
    await writeFile(path.join(fakeHome, ".gemini", "antigravity-cli", "conversations", `${sessionId}.db`), "db");
    const filePath = await writeTranscript(sessionId, [
      { step_index: 0, type: "USER_INPUT", status: "DONE", content: "<USER_REQUEST>\nseed\n</USER_REQUEST>" },
      { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "seed reply" },
    ]);

    const world = new FakeAgyWorld({
      sessions: [
        {
          sessionId,
          cwd: workspaceDir,
          title: "AGY Live Sync Session",
          updatedAt: new Date().toISOString(),
          modeId: "default",
          model: "gemini-4-carbon",
          thoughtLevel: "medium",
          replayUpdates: [],
        },
      ],
    });

    const harness = await createTwoClientHarness(world);
    const viewer = await harness.connectClient(); // anonymous viewer subscribing to thread
    const listClient = await harness.connectClient("list-ipad"); // attached list client (never subscribes)

    try {
      const resumed = await viewer.rpc<{ thread: { canAcceptDirectInput: boolean } }>("thread/resume", {
        threadId: sessionId,
        cwd: workspaceDir,
      });
      expect(resumed.thread.canAcceptDirectInput).toBe(true);
      expect(harness.app.manager.externalWatcherStats().activeFileWatchers).toBe(1);

      // 1) Computer starts a new turn -> both viewer & listClient receive ownership.
      const baseSteps: Record<string, unknown>[] = [
        { step_index: 0, type: "USER_INPUT", status: "DONE", content: "<USER_REQUEST>\nseed\n</USER_REQUEST>" },
        { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "seed reply" },
        { step_index: 2, type: "USER_INPUT", status: "DONE", content: "<USER_REQUEST>\ndesktop run\n</USER_REQUEST>" },
      ];
      await writeTranscript(sessionId, baseSteps);

      const ownershipFrame = await waitForNotification(
        viewer.notifications,
        (f) => f.method === "thread/status/changed" && (f.params as { externalSyncReason?: string })?.externalSyncReason === "ownership",
        "viewer ownership",
      );
      const ownershipParams = ownershipFrame.params as Record<string, unknown>;
      expect(ownershipParams).toMatchObject({
        threadId: sessionId,
        status: { type: "active", activeFlags: [] },
        canAcceptDirectInput: false,
        externalActivity: "busy",
        externalSyncReason: "ownership",
      });
      const ownerStatusUpdatedAt = (ownershipParams.claudeOwner as { statusUpdatedAt?: unknown }).statusUpdatedAt;
      expect(typeof ownerStatusUpdatedAt).toBe("number");
      expect(typeof ownershipParams.transcriptRevision).toBe("string");
      expect(String(ownershipParams.transcriptRevision)).toMatch(/^v1:\d+:\d+$/);
      expect(JSON.stringify(ownershipParams)).not.toContain(fakeHome);

      await waitForNotification(
        listClient.notifications,
        (f) => f.method === "thread/status/changed" && (f.params as { externalSyncReason?: string })?.externalSyncReason === "ownership",
        "listClient ownership",
      );

      // Wait past throttle window, then append tool steps -> viewer receives transcript_growth, listClient does NOT.
      await new Promise((r) => setTimeout(r, 150));
      const toolSteps = [
        ...baseSteps,
        { step_index: 3, type: "PLANNER_RESPONSE", status: "DONE", tool_calls: [{ id: "tc-1", name: "run_command", args: { CommandLine: "echo hi" } }] },
        { step_index: 4, type: "GENERIC", status: "RUNNING", content: "running echo..." },
      ];
      await writeTranscript(sessionId, toolSteps);

      const growthFrame = await waitForNotification(
        viewer.notifications,
        (f) => f.method === "thread/status/changed" && (f.params as { externalSyncReason?: string })?.externalSyncReason === "transcript_growth",
        "viewer transcript_growth",
      );
      const growthParams = growthFrame.params as Record<string, unknown>;
      expect(growthParams).toMatchObject({
        threadId: sessionId,
        canAcceptDirectInput: false,
        externalActivity: "busy",
        externalSyncReason: "transcript_growth",
      });
      expect((growthParams.claudeOwner as { statusUpdatedAt?: unknown }).statusUpdatedAt).toBe(ownerStatusUpdatedAt);
      expect(growthParams.transcriptRevision).not.toBe(ownershipParams.transcriptRevision);
      expect(typeof growthParams.transcriptUpdatedAt).toBe("number");
      expect(JSON.stringify(growthParams)).not.toContain(fakeHome);

      // List client MUST NOT receive transcript_growth.
      expect(
        listClient.notifications.some(
          (f) => f.method === "thread/status/changed" && (f.params as { externalSyncReason?: string })?.externalSyncReason === "transcript_growth",
        ),
      ).toBe(false);

      // Pure mtime touch without size change -> 0 additional transcript_growth pushes.
      const growthCountBeforeTouch = viewer.notifications.filter(
        (f) => f.method === "thread/status/changed" && (f.params as { externalSyncReason?: string })?.externalSyncReason === "transcript_growth",
      ).length;
      const touchSec = (Date.now() + 2_000) / 1000;
      await utimes(filePath, touchSec, touchSec);
      await new Promise((r) => setTimeout(r, 180));
      const growthCountAfterTouch = viewer.notifications.filter(
        (f) => f.method === "thread/status/changed" && (f.params as { externalSyncReason?: string })?.externalSyncReason === "transcript_growth",
      ).length;
      expect(growthCountAfterTouch).toBe(growthCountBeforeTouch);

      // 3) Computer completes turn -> both viewer & listClient receive released.
      await writeTranscript(sessionId, [
        ...toolSteps,
        { step_index: 5, type: "SYSTEM_MESSAGE", status: "DONE", content: "command exited 0" },
        { step_index: 6, type: "PLANNER_RESPONSE", status: "DONE", content: "desktop finished!" },
      ]);

      const releasedFrame = await waitForNotification(
        viewer.notifications,
        (f) => f.method === "thread/status/changed" && (f.params as { externalSyncReason?: string })?.externalSyncReason === "released",
        "viewer released",
      );
      expect(releasedFrame.params).toMatchObject({
        threadId: sessionId,
        canAcceptDirectInput: true,
        claudeOwner: null,
        externalActivity: "idle",
        externalSyncReason: "released",
      });
      await waitForNotification(
        listClient.notifications,
        (f) => f.method === "thread/status/changed" && (f.params as { externalSyncReason?: string })?.externalSyncReason === "released",
        "listClient released",
      );

      // Latest turn history reflects the finished external reply immediately.
      const turnsPage = await viewer.rpc<{ data: Array<{ id: string; status: string }> }>("thread/turns/list", {
        threadId: sessionId,
        limit: 1,
        itemsView: "full",
      });
      expect(turnsPage.data).toHaveLength(1);
      expect(turnsPage.data[0]?.status).toBe("completed");

      // Disconnecting viewer immediately closes file watchers and stops polling.
      await viewer.disconnect();
      expect(harness.app.manager.externalWatcherStats()).toEqual({
        trackedThreads: 0,
        activeFileWatchers: 0,
        pollActive: false,
      });
    } finally {
      await viewer.disconnect().catch(() => {});
      await listClient.disconnect().catch(() => {});
      await harness.app.close();
    }
  });

  test("e2e: own interrupted AGY turn with trailing flush does NOT emit false external ownership or transcript_growth", async () => {
    const sessionId = "gh1240-own-watermark";
    await writeFile(path.join(fakeHome, ".gemini", "antigravity-cli", "conversations", `${sessionId}.db`), "db");
    await writeTranscript(sessionId, [
      { step_index: 0, type: "USER_INPUT", status: "DONE", content: "<USER_REQUEST>\nbase\n</USER_REQUEST>" },
      { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "base ok" },
    ]);

    let resolvePromptStarted: (() => void) | undefined;
    const promptStarted = new Promise<void>((resolve) => {
      resolvePromptStarted = resolve;
    });

    const world = new FakeAgyWorld({
      sessions: [
        {
          sessionId,
          cwd: workspaceDir,
          title: "Own Watermark Guard",
          updatedAt: new Date().toISOString(),
          modeId: "default",
          model: "gemini-4-carbon",
          thoughtLevel: "medium",
          replayUpdates: [],
        },
      ],
      onPrompt: async ({ signal }) => {
        await writeTranscript(sessionId, [
          { step_index: 0, type: "USER_INPUT", status: "DONE", content: "<USER_REQUEST>\nbase\n</USER_REQUEST>" },
          { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "base ok" },
          { step_index: 2, type: "USER_INPUT", status: "DONE", content: "<USER_REQUEST>\nmy phone task\n</USER_REQUEST>" },
          { step_index: 3, type: "PLANNER_RESPONSE", status: "DONE", tool_calls: [{ name: "run_command" }] },
          { step_index: 4, type: "GENERIC", status: "RUNNING", content: "still running" },
        ]);
        resolvePromptStarted?.();
        await new Promise<void>((resolve) => {
          if (signal.aborted) return resolve();
          signal.addEventListener("abort", () => resolve(), { once: true });
        });
        return { stopReason: "cancelled" };
      },
    });

    const harness = await createTwoClientHarness(world);
    const viewer = await harness.connectClient();
    try {
      const started = await viewer.rpc<{ turn: { id: string } }>("turn/start", {
        threadId: sessionId,
        cwd: workspaceDir,
        input: [{ type: "text", text: "my phone task" }],
      });
      await promptStarted;
      await viewer.rpc("turn/interrupt", { threadId: sessionId, turnId: started.turn.id });

      await waitForNotification(
        viewer.notifications,
        (f) => f.method === "thread/status/changed" && (f.params as { status?: { type?: string } })?.status?.type === "idle",
        "own turn idle",
      );

      // Simulate trailing GENERIC flush from own cancelled agy acp 50ms later.
      const filePath = await writeTranscript(sessionId, [
        { step_index: 0, type: "USER_INPUT", status: "DONE", content: "<USER_REQUEST>\nbase\n</USER_REQUEST>" },
        { step_index: 1, type: "PLANNER_RESPONSE", status: "DONE", content: "base ok" },
        { step_index: 2, type: "USER_INPUT", status: "DONE", content: "<USER_REQUEST>\nmy phone task\n</USER_REQUEST>" },
        { step_index: 3, type: "PLANNER_RESPONSE", status: "DONE", tool_calls: [{ name: "run_command" }] },
        { step_index: 4, type: "GENERIC", status: "RUNNING", content: "still running" },
        { step_index: 5, type: "GENERIC", status: "DONE", content: "cancelled output" },
      ]);
      const info = await stat(filePath);
      expect(info.size).toBeGreaterThan(0);

      await new Promise((r) => setTimeout(r, 200));
      const externalEvents = viewer.notifications.filter(
        (f) => f.method === "thread/status/changed" && Boolean((f.params as { externalSyncReason?: string })?.externalSyncReason),
      );
      expect(externalEvents).toHaveLength(0);
    } finally {
      await viewer.disconnect().catch(() => {});
      await harness.app.close();
    }
  });
});
