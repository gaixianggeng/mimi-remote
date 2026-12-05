import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { appendFileSync, mkdirSync, mkdtempSync, realpathSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { createApp } from "../src/app.ts";
import type { OutboundFrame } from "../src/rpc/frames.ts";
import { externalActivityOf, type SessionHolder } from "../src/runtime/holders.ts";
import {
  TranscriptGrowthWatcher,
  transcriptRevisionOf,
  type TranscriptGrowthEvent,
} from "../src/runtime/transcriptWatcher.ts";
import { Session } from "../src/session/session.ts";

describe("gh-1240: Claude external transcript growth live sync", () => {
  let root = "";
  let previousConfig: string | undefined;
  let previousLegacy: string | undefined;

  beforeEach(() => {
    root = realpathSync(mkdtempSync(path.join(os.tmpdir(), "mimi-claude-gh1240-")));
    previousConfig = process.env.CLAUDE_CONFIG_DIR;
    previousLegacy = process.env.MIMI_CLAUDE_LEGACY_INDEX;
    process.env.CLAUDE_CONFIG_DIR = root;
    process.env.MIMI_CLAUDE_LEGACY_INDEX = "";
  });

  afterEach(() => {
    if (previousConfig === undefined) delete process.env.CLAUDE_CONFIG_DIR;
    else process.env.CLAUDE_CONFIG_DIR = previousConfig;
    if (previousLegacy === undefined) delete process.env.MIMI_CLAUDE_LEGACY_INDEX;
    else process.env.MIMI_CLAUDE_LEGACY_INDEX = previousLegacy;
    if (root) rmSync(root, { recursive: true, force: true });
  });

  test("unit: externalActivityOf and transcriptRevisionOf follow protocol contract", () => {
    const base: SessionHolder = {
      pid: 3333,
      entrypoint: "cli",
      kind: "interactive",
      status: "busy",
      version: "2",
      startedAt: 1000,
      statusUpdatedAt: 2000,
    };
    expect(externalActivityOf(undefined)).toBe("idle");
    expect(externalActivityOf({ ...base, status: "busy" })).toBe("busy");
    expect(externalActivityOf({ ...base, status: "shell" })).toBe("busy");
    expect(externalActivityOf({ ...base, status: "waiting", waitingFor: "permission prompt" })).toBe("waiting");
    expect(externalActivityOf({ ...base, status: "idle" })).toBe("idle");

    const rev = transcriptRevisionOf(1024, 1_765_000_111_222.8);
    expect(rev).toBe("v1:1024:1765000111222");
    expect(rev).not.toContain("/");
    expect(rev).not.toContain("3333");
  });

  test("unit: TranscriptGrowthWatcher ignores unchanged/mtime-only touch, throttles bursts, and cleans up on unwatch", async () => {
    const filePath = path.join(root, "thread-unit.jsonl");
    writeFileSync(filePath, '{"type":"user","timestamp":"2026-01-01T00:00:00.000Z"}\n');

    let clock = 1_765_000_000_000;
    const events: TranscriptGrowthEvent[] = [];
    const watcher = new TranscriptGrowthWatcher({
      resolveFile: async () => ({ path: filePath, size: 0, mtimeMs: 0 }),
      onGrowth: (event) => {
        events.push(event);
      },
      log: () => {},
      pollMs: 60_000,
      throttleMs: 1_500,
      debounceMs: 10,
      now: () => clock,
    });

    try {
      // Initial baseline -> 0 push.
      watcher.watch("thread-unit");
      await watcher.checkNow("thread-unit");
      expect(events).toHaveLength(0);
      expect(watcher.stats().watchedThreads).toBe(1);
      expect(watcher.stats().activeFileWatchers).toBe(1);

      // Pure mtime touch without size change -> 0 push (#653).
      clock += 2_000;
      const touchSec = clock / 1000;
      utimesSync(filePath, touchSec, touchSec);
      await watcher.checkNow("thread-unit");
      expect(events).toHaveLength(0);

      // Append after throttle window -> immediate leading emit.
      appendFileSync(filePath, '{"type":"assistant","timestamp":"2026-01-01T00:00:01.000Z","message":{"content":"step 1"}}\n');
      await watcher.checkNow("thread-unit");
      expect(events).toHaveLength(1);
      expect(events[0]?.transcriptRevision).toMatch(/^v1:\d+:\d+$/);
      expect(events[0]?.transcriptRevision).not.toContain(root);

      // Two rapid appends within throttle window -> coalesced, no immediate second emit.
      clock += 200;
      appendFileSync(filePath, '{"type":"assistant","timestamp":"2026-01-01T00:00:02.000Z","message":{"content":"step 2"}}\n');
      await watcher.checkNow("thread-unit");
      clock += 200;
      appendFileSync(filePath, '{"type":"assistant","timestamp":"2026-01-01T00:00:03.000Z","message":{"content":"step 3"}}\n');
      await watcher.checkNow("thread-unit");
      expect(events).toHaveLength(1);

      // Unwatch immediately releases fs.watch, poll timer, and pending trailing timer.
      watcher.unwatch("thread-unit");
      expect(watcher.stats()).toEqual({ watchedThreads: 0, activeFileWatchers: 0, activePollTimers: 0 });
    } finally {
      watcher.stopAll();
    }
  });

  test("e2e: subscribed held Claude thread gets subscriber-only throttled transcript_growth preserving statusUpdatedAt, and zero leaks on release/unsubscribe", async () => {
    const threadId = "claude-live-sync-1";
    const projectDir = path.join(root, "projects", "synthetic");
    mkdirSync(projectDir, { recursive: true });
    const filePath = path.join(projectDir, `${threadId}.jsonl`);
    const baseMs = 1_800_000_000_000;

    const line = (type: "user" | "assistant", offsetMs: number, text: string) =>
      `${JSON.stringify({
        type,
        timestamp: new Date(baseMs + offsetMs).toISOString(),
        message: { role: type, content: text },
      })}\n`;
    writeFileSync(filePath, line("user", 0, "hello") + line("assistant", 1_000, "initial reply"));

    const subscriberFrames: OutboundFrame[] = [];
    const listFrames: OutboundFrame[] = [];

    const subscriber = new Session("viewer");
    subscriber.attach(undefined, (frame) => subscriberFrames.push(frame), false);
    const listSession = new Session("list-only");
    listSession.attach(undefined, (frame) => listFrames.push(frame), false);

    const busySince = baseMs + 500;
    let holders = new Map<string, SessionHolder>();

    const app = createApp({
      stateDir: path.join(root, "state"),
      log: () => {},
      ownership: {
        ownershipPollMs: 60_000,
        transcriptPollMs: 40,
        transcriptGrowthThrottleMs: 120,
        transcriptWatchDebounceMs: 15,
      },
      broadcast: (frame, subs) => {
        const seen = new Set<Session>([listSession]);
        listSession.publish(frame);
        for (const s of subs) {
          if (!seen.has(s)) s.publish(frame);
        }
      },
    });
    app.manager.holders = async () => holders;
    const ownership = (app.manager as unknown as { ownership: { scanNow(): Promise<void> } }).ownership;

    try {
      // 1) Holder becomes busy before any client subscribes -> broadcast ownership with externalActivity: "busy".
      holders = new Map([
        [
          threadId,
          {
            pid: 5555,
            entrypoint: "cli",
            kind: "interactive",
            status: "busy",
            version: "2",
            startedAt: baseMs,
            statusUpdatedAt: busySince,
          },
        ],
      ]);
      await ownership.scanNow();

      expect(listFrames).toHaveLength(1);
      expect(listFrames[0]?.params).toMatchObject({
        threadId,
        canAcceptDirectInput: false,
        externalActivity: "busy",
        externalSyncReason: "ownership",
        claudeOwner: { pid: 5555, status: "busy", statusUpdatedAt: busySince },
      });
      expect(typeof (listFrames[0]?.params as { transcriptRevision?: unknown }).transcriptRevision).toBe("string");
      expect(JSON.stringify(listFrames[0]?.params)).not.toContain(root);
      // No subscriber yet -> transcript watcher MUST NOT be running.
      expect(app.manager.transcriptWatcherStats().watchedThreads).toBe(0);

      // 2) App subscribes to the already-held thread -> transcript watcher arms immediately with 0 spurious push.
      app.manager.subscribe(threadId, subscriber);
      await app.manager.checkTranscriptGrowthNow(threadId);
      expect(app.manager.transcriptWatcherStats().watchedThreads).toBe(1);
      expect(app.manager.transcriptWatcherStats().activeFileWatchers).toBe(1);
      expect(subscriberFrames).toHaveLength(0);

      // 3) Pure mtime touch without size change -> 0 push.
      const touchSec = (Date.now() + 2_000) / 1000;
      utimesSync(filePath, touchSec, touchSec);
      await app.manager.checkTranscriptGrowthNow(threadId);
      expect(subscriberFrames).toHaveLength(0);

      // 4) Computer appends new step after throttle window -> ONLY subscriber gets transcript_growth, statusUpdatedAt preserved!
      await new Promise((r) => setTimeout(r, 150));
      appendFileSync(filePath, line("assistant", 3_000, "computer progress 1"));
      for (let i = 0; i < 60 && subscriberFrames.length === 0; i += 1) {
        await new Promise((r) => setTimeout(r, 15));
      }
      expect(subscriberFrames.length).toBeGreaterThanOrEqual(1);
      const growth1 = subscriberFrames[0]!.params as Record<string, unknown>;
      expect(growth1).toMatchObject({
        threadId,
        canAcceptDirectInput: false,
        externalActivity: "busy",
        externalSyncReason: "transcript_growth",
        claudeOwner: { pid: 5555, status: "busy", statusUpdatedAt: busySince },
        updatedAt: Math.floor((baseMs + 3_000) / 1000),
      });
      expect(String(growth1.transcriptRevision)).toMatch(/^v1:\d+:\d+$/);
      expect(typeof growth1.transcriptUpdatedAt).toBe("number");
      expect(JSON.stringify(growth1)).not.toContain(root);

      // List-only client MUST NOT receive transcript_growth.
      expect(listFrames).toHaveLength(1);

      // 5) Holder switches to waiting -> ownership notification carries externalActivity: "waiting".
      const waitSince = busySince + 2_000;
      holders = new Map([
        [
          threadId,
          {
            pid: 5555,
            entrypoint: "cli",
            kind: "interactive",
            status: "waiting",
            waitingFor: "permission prompt",
            version: "2",
            startedAt: baseMs,
            statusUpdatedAt: waitSince,
          },
        ],
      ]);
      await ownership.scanNow();
      const waitingFrame = subscriberFrames.at(-1)!.params as Record<string, unknown>;
      expect(waitingFrame).toMatchObject({
        externalActivity: "waiting",
        externalSyncReason: "ownership",
        claudeOwner: { waitingKind: "permission", statusUpdatedAt: waitSince },
      });

      // 6) Unsubscribe while still held -> transcript watcher immediately cleaned up, further appends emit 0 frames.
      app.manager.unsubscribeSession(subscriber);
      expect(app.manager.transcriptWatcherStats()).toEqual({
        watchedThreads: 0,
        activeFileWatchers: 0,
        activePollTimers: 0,
      });
      const countBeforeUnsubAppend = subscriberFrames.length;
      await new Promise((r) => setTimeout(r, 150));
      appendFileSync(filePath, line("assistant", 5_000, "after unsubscribe"));
      await new Promise((r) => setTimeout(r, 100));
      expect(subscriberFrames.length).toBe(countBeforeUnsubAppend);

      // 7) Re-subscribe, then holder releases -> ownership broadcasts released and cleans up watcher!
      app.manager.subscribe(threadId, subscriber);
      expect(app.manager.transcriptWatcherStats().watchedThreads).toBe(1);
      holders = new Map();
      await ownership.scanNow();
      expect(app.manager.transcriptWatcherStats()).toEqual({
        watchedThreads: 0,
        activeFileWatchers: 0,
        activePollTimers: 0,
      });
      const releasedFrame = subscriberFrames.at(-1)!.params as Record<string, unknown>;
      expect(releasedFrame).toMatchObject({
        threadId,
        canAcceptDirectInput: true,
        claudeOwner: null,
        externalActivity: "idle",
        externalSyncReason: "released",
      });
    } finally {
      await app.manager.closeAll();
    }
  });
});
