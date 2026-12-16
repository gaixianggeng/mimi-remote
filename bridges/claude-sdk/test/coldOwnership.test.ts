import { expect, test } from "bun:test";
import type { SessionHolder } from "../src/runtime/holders.ts";
import { ThreadManager, type ManagerOptions } from "../src/runtime/manager.ts";
import type { OwnershipWatcher } from "../src/runtime/ownership.ts";
import { runSettingsFor } from "../src/runtime/settings.ts";
import { ScriptedQuery } from "./support/scripted-query.ts";

test("processReady rechecks an unchanged external holder observed during cold startup", async () => {
  const ready = Promise.withResolvers<{ pid: number }>();
  const readyScan = Promise.withResolvers<void>();
  const query = new ScriptedQuery();
  query.initializationResult = () => ready.promise;
  const manager = new ThreadManager({
    claudeExecutable: () => "unused",
    log: () => {},
    startQuery: (() => query) as unknown as ManagerOptions["startQuery"],
  });
  const holder: SessionHolder = {
    pid: 42, entrypoint: "claude-desktop", kind: "interactive", status: "busy",
    version: "2", startedAt: 100, statusUpdatedAt: 200,
  };
  const watcher = (manager as unknown as { ownership: OwnershipWatcher }).ownership;
  const scan = watcher.scanNow.bind(watcher);
  let reads = 0;
  manager.holders = async () => {
    reads++;
    return new Map([["thread", holder]]);
  };
  const runtime = manager.open("thread", process.cwd(), runSettingsFor({ sandbox: "dangerFullAccess" }));
  // Never send a process signal for the scripted SDK.
  let yields = 0;
  runtime.yieldToHolder = async () => {
    yields++;
    await runtime.close();
  };
  try {
    const pending = runtime.startTurn({
      input: [{ type: "text", text: "test", text_elements: [] }],
      clientUserMessageId: null, settings: {},
    });
    await watcher.scanNow();
    watcher.scanNow = () => {
      const scanned = scan();
      readyScan.resolve(scanned);
      return scanned;
    };
    await pending;
    expect(reads).toBe(1);
    expect(runtime.hasLiveProcess()).toBe(true);
    ready.resolve({ pid: 43 });
    await readyScan.promise;
    expect(reads).toBe(3);
    expect(yields).toBe(1);
    expect(runtime.hasLiveProcess()).toBe(false);
    await watcher.scanNow();
    expect(yields).toBe(1);
  } finally {
    await manager.closeAll();
  }
});
