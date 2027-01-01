import { expect, test } from "bun:test";
import { mkdir, writeFile } from "node:fs/promises";
import path from "node:path";
import { SharedReadonlyAcp } from "../src/agy/binary.ts";
import { AgyCatalog, AgyHistoryStore, type AgyListSummariesResult, type AgySessionBackend } from "../src/agy/catalog.ts";
import { GitRepoIndex } from "../src/agy/git.ts";
import { AgyOverlay } from "../src/agy/overlay.ts";
import { summarizeTurn, updatesToTurns } from "../src/agy/history.ts";
import { createThreadHandlers, type AgyThreadListResponse } from "../src/handlers/threads.ts";
import { FakeAgyWorld } from "./support/fake-agy.ts";
import { routerFixture } from "./support/router-fixture.ts";

function result(...ids: string[]): AgyListSummariesResult {
  return {
    summaries: ids.map((sessionId) => ({ sessionId, title: sessionId })),
    listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] },
  };
}

function localCatalog(home: string, overrides: Partial<AgySessionBackend>) {
  const backend: AgySessionBackend = {
    listSummaries: async () => result("cli"),
    loadReplay: async () => [],
    resolveSessionOrigin: async () => "cli",
    conversationFilePath: () => null,
    ...overrides,
  };
  const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay: new AgyOverlay(path.join(home, "test.json")) });
  const history = new AgyHistoryStore(catalog, backend);
  return { catalog, history, handlers: createThreadHandlers(catalog, history) };
}

test("two sources share cold work while CLI detail and text history bypass a slow desktop list", async () => {
  const desktop = Promise.withResolvers<void>();
  const f = await routerFixture({
    beforeListReply: async (dir) => { if (dir === "antigravity") await desktop.promise; },
  }, { AGY_ADAPTER_OTHER_LIST_TIMEOUT_MS: "120", AGY_ADAPTER_OTHER_LIST_HARD_TIMEOUT_MS: "5000" });
  try {
    for (const [sessionId, appDataDirName] of [["cli", "antigravity-cli"], ["other", "antigravity"]] as const) {
      const dir = path.join(f.home, ".gemini", appDataDirName, "conversations");
      await mkdir(dir, { recursive: true });
      await writeFile(path.join(dir, sessionId + ".db"), "fixture");
      f.world.sessions.set(sessionId, {
        sessionId, appDataDirName, cwd: f.cwd, title: sessionId, updatedAt: "2026-01-01T00:00:00Z",
        model: "gemini-4-carbon", modeId: "default", thoughtLevel: "medium", replayUpdates: [],
      });
    }
    const logs = path.join(f.home, ".gemini", "antigravity-cli", "brain", "cli", ".system_generated", "logs");
    await mkdir(logs, { recursive: true });
    await writeFile(path.join(logs, "transcript_full.jsonl"), Array.from({ length: 20 }, (_, step_index) =>
      JSON.stringify({ step_index, content: String(step_index), type: step_index % 2 ? "PLANNER_RESPONSE" : "USER_INPUT", status: "DONE" })
    ).join("\n") + "\n");
    const list = () => f.rpc<AgyThreadListResponse>("thread/list", { cwd: f.cwd });
    const first = await Promise.all([list(), list(), list(), list()]);
    expect(first.every((row) => !row.listMeta.complete && row.data.length === 1)).toBe(true);
    const started = performance.now();
    await f.rpc("thread/read", { threadId: "cli", includeTurns: false });
    const page = await f.rpc<{ data: { itemsView: string }[] }>("thread/turns/list", { threadId: "cli", itemsView: "summary" });
    expect(page.data).toHaveLength(10);
    expect(page.data.every((turn) => turn.itemsView === "full")).toBe(true);
    expect((await list()).listMeta.complete).toBe(false);
    expect(performance.now() - started).toBeLessThan(300);
    const calls = () => f.world.calls.filter((c) => c.method === "session/list");
    expect(calls()).toHaveLength(2);
    desktop.resolve();
    let recovered = await list();
    for (let i = 0; !recovered.listMeta.complete && i < 10; i++) {
      await Bun.sleep(5);
      recovered = await list();
    }
    expect(recovered.listMeta.complete).toBe(true);
    expect(recovered.data.map((t) => t.id).sort()).toEqual(["cli", "other"]);
    expect(calls()).toHaveLength(2);
  } finally {
    desktop.resolve();
    await f.close();
  }
});

test("late list responses cannot overwrite the snapshot after invalidation", async () => {
  const f = await routerFixture();
  try {
    const entered = Promise.withResolvers<void>();
    const slow = Promise.withResolvers<AgyListSummariesResult>();
    let calls = 0;
    const { catalog } = localCatalog(f.home, {
      listSummaries: async () => {
        if (++calls > 1) return result("new");
        entered.resolve();
        return slow.promise;
      },
    });
    const old = catalog.list();
    await entered.promise;
    catalog.invalidate();
    expect((await catalog.list()).records[0]?.id).toBe("new");
    slow.resolve(result("stale"));
    await old;
    expect((await catalog.list()).records[0]?.id).toBe("new");
    expect(calls).toBe(2);
  } finally { await f.close(); }
});

test("four pages recheck visible revisions and refresh changed rows without rescanning every page", async () => {
  const f = await routerFixture();
  try {
    let reads = 0;
    let change = false;
    const ids = Array.from({ length: 1000 }, (_, i) => String(1000 + i));
    const { handlers } = localCatalog(f.home, {
      listSummaries: async () => result(...ids),
      diskRevision: async (id) => {
        reads++;
        const changed = change && id === "1974";
        return { signature: changed ? "new" : "initial", mtimeMs: changed ? 1000 : Number(id) * 1000 };
      },
    });
    const query = { limit: 25, sortKey: "updated_at" };
    const first = await handlers.list(query);
    let current = first;
    for (let i = 1; i < 4; i++) current = await handlers.list({ ...query, cursor: current.nextCursor });
    expect(current.data[0]?.id).toBe("1924");
    expect(reads).toBe(1075);
    change = true;
    const changed = await handlers.list({ ...query, cursor: first.nextCursor });
    expect(changed.data[0]?.id).toBe("1973");
    expect(reads).toBe(2100);
  } finally { await f.close(); }
});

test("same history revision shares replay, with fresh work after invalidation", async () => {
  const f = await routerFixture();
  try {
    let calls = 0;
    const { history } = localCatalog(f.home, {
      loadReplay: async () => {
        const index = ++calls;
        await Bun.sleep(20);
        return [{ sessionUpdate: "user_message_chunk", content: { type: "text", text: String(index) } }];
      },
    });
    const [first, second] = await Promise.all([history.turns("cli"), history.turns("cli")]);
    expect(first).toBe(second);
    expect(calls).toBe(1);
    history.invalidate("cli");
    await history.turns("cli");
    expect(calls).toBe(2);
  } finally { await f.close(); }
});

test("summary cannot promote active, partial or filtered turns to full", () => {
  const [turn] = updatesToTurns("cli", "", [
    { sessionUpdate: "user_message_chunk", content: { type: "text", text: "question" } },
    { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "reasoning" } },
  ]);
  const summary = summarizeTurn(turn!);
  expect(summary.itemsView).toBe("summary");
  expect(summarizeTurn(summary).itemsView).toBe("summary");
  expect(summarizeTurn({ ...summary, status: "inProgress", itemsView: "full" }).itemsView).toBe("summary");
});

test("ACP pagination deduplicates sessions and fails on repeated cursors", async () => {
  let cycle = false;
  const world = new FakeAgyWorld({
    listPage: (cursor) => cursor
      ? { sessions: result("cli", "second").summaries, nextCursor: cycle ? "page" : undefined }
      : { sessions: result("cli").summaries, nextCursor: "page" },
  });
  const shared = new SharedReadonlyAcp(() => "fake-agy", world.spawnTransport, () => ({}));
  try {
    expect((await shared.sessionList(500)).map((s) => s.sessionId)).toEqual(["cli", "second"]);
    cycle = true;
    await expect(shared.sessionList(500)).rejects.toThrow("cursor");
  } finally { await shared.close(); }
});
