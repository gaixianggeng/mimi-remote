import { expect, test } from "bun:test";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { createHistoryHandlers } from "@mimi/appserver-kit/server/history.ts";
import { AgyHistoryStore, type AgyCatalog, type AgySessionBackend } from "../src/agy/catalog.ts";
import { cursorOrigin, registerOrigins } from "../src/agy/cursorOrigins.ts";
import type { PersistedToolMapping, TurnAttemptRecord } from "../src/agy/overlay.ts";
import { toolItemOutputFingerprint } from "../src/agy/tools.ts";

const threadId = "history";
const params = { threadId, itemsView: "full", limit: 2 };

function turn(ordinal: number, label: string): Turn {
  const id = `${threadId}:turn:${ordinal}`;
  return {
    id, rootTurnId: null, itemsView: "full", status: "completed", error: null,
    startedAt: null, completedAt: null, durationMs: null,
    items: [{ type: "plan", id: `${id}:plan`, text: label }],
  };
}

function command(id: string, command: string, output: string): Turn["items"][number] {
  return {
    type: "commandExecution", id, command, aggregatedOutput: output,
    pluginId: null, scriptPath: null, cwd: "/test", processId: null, source: "agent",
    status: "completed", commandActions: [], exitCode: 0, durationMs: 10,
  };
}

function projectedIDs(items: Turn["items"], mappings: PersistedToolMapping[]) {
  const store = new AgyHistoryStore(
    {} as AgyCatalog, {} as AgySessionBackend, undefined, undefined, undefined, undefined, () => mappings,
  );
  const native = { ...turn(1, "tools"), items };
  return store.projectHistory(threadId, [native]).turns[0]!.items.map((item) => item.id);
}

test("exact IDs consume matching records in original order before grouping by command", () => {
  const items = [
    command("tmp-a", "a", ""), command("tmp-b", "b", ""), command("known", "a", ""),
  ];
  const mappings: PersistedToolMapping[] = ["a", "b"].map((key) => ({
    rawToolCallId: key, itemId: "known", itemType: "commandExecution", fingerprint: "cmd:" + key,
  }));
  expect(projectedIDs(items, mappings)).toEqual(["tmp-a", "known", "known"]);
  expect(projectedIDs([...items, items[2]!], mappings)).toEqual(["tmp-a", "tmp-b", "known", "known"]);
});

test("reverse completion restores unique outputs but never guesses between concurrent duplicates", () => {
  const items = Array.from({ length: 128 }, (_, i) =>
    command("tmp-" + i, "run", i < 2 ? "same" : "output-" + i),
  );
  const mappings: PersistedToolMapping[] = items.map((item, i) => ({
    rawToolCallId: String(i), itemId: "stable-" + i, itemType: "commandExecution",
    fingerprint: "cmd:run", outputFingerprint: toolItemOutputFingerprint(item), overlappedConcurrent: true,
  }));
  expect(projectedIDs(items, mappings.reverse())).toEqual(
    items.map((item, i) => i < 2 ? item.id : "stable-" + i),
  );
});

function fixture() {
  const native = [turn(1, "A"), turn(2, "B"), turn(3, "C")];
  const attempt: TurnAttemptRecord = {
    attemptId: "second", turnId: native[1]!.id, promptText: "not recorded", createdAt: 1,
    status: "inProgress", afterPersistedTurnCount: 1,
  };
  let live: Turn[] | undefined;
  const store = new AgyHistoryStore(
    { get: async () => ({ cwd: "unused", origin: "cli" }) } as unknown as AgyCatalog,
    {
      diskRevision: async () => ({ signature: "same", transcriptPath: "fixture", mtimeMs: 1 }),
      loadTranscriptTurns: async () => native,
    } as unknown as AgySessionBackend,
    () => live, undefined, undefined, () => [attempt],
  );
  return {
    handlers: createHistoryHandlers(store, (t) => t),
    startLive() {
      live = [native[0]!, turn(2, "pending")];
      registerOrigins(live, new Map([[attempt.turnId, { attempt: attempt.attemptId }]]));
    },
    settle() {
      live = undefined;
      attempt.status = "failed";
      attempt.persisted = false;
      attempt.syntheticTurn = { ...turn(2, "failed"), status: "failed" };
      store.invalidate(threadId);
    },
  };
}

for (const sortDirection of ["asc", "desc"] as const) {
  const request = { ...params, sortDirection };
  const remaining = sortDirection === "asc" ? ["C"] : ["failed", "A"];
  test(`turn pagination follows the original native turn after a failed attempt settles (${sortDirection})`, async () => {
    const { handlers, settle } = fixture();
    const first = await handlers.turns(request);
    expect(first.data.at(-1)?.items[0]).toMatchObject({ text: "B" });
    settle();
    const next = await handlers.turns({ ...request, cursor: first.nextCursor });
    expect(next.data.map((t) => t.items[0])).toMatchObject(remaining.map((text) => ({ text })));
  });

  test(`item pagination follows the original native item after a failed attempt settles (${sortDirection})`, async () => {
    const { handlers, settle } = fixture();
    const first = await handlers.items(request);
    expect(first.data.at(-1)?.item).toMatchObject({ text: "B" });
    settle();
    const next = await handlers.items({ ...request, cursor: first.nextCursor });
    expect(next.data.map((entry) => entry.item)).toMatchObject(remaining.map((text) => ({ text })));
  });
}

test("a live attempt cursor resolves to its synthetic entry and not the competing native turn", async () => {
  const { handlers, startLive, settle } = fixture();
  startLive();
  const live = await handlers.items({ ...params, sortDirection: "desc", limit: 1 });
  expect(live.data[0]?.item).toMatchObject({ text: "pending" });
  settle();
  const next = await handlers.items({ ...params, sortDirection: "desc", cursor: live.nextCursor });
  expect(next.data.map((entry) => entry.item)).toMatchObject([{ text: "A" }]);
});

test("a scoped cursor cannot rebind to another turn that reuses its visible ID", async () => {
  const { handlers, settle } = fixture();
  const request = { ...params, turnId: turn(2, "B").id };
  const first = await handlers.items(request);
  settle();
  await expect(handlers.items({ ...request, cursor: first.backwardsCursor })).rejects.toMatchObject({
    message: "分页游标已失效",
  });
});

test("backwards cursors include the original anchor despite a reused public ordinal", async () => {
  const { handlers, settle } = fixture();
  const first = await handlers.turns({ ...params, sortDirection: "desc", limit: 1 });
  const items = await handlers.items({ ...params, sortDirection: "desc", limit: 1 });
  settle();
  const reversed = await handlers.turns({ ...params, sortDirection: "asc", cursor: first.backwardsCursor });
  expect(reversed.data.map((t) => t.items[0])).toMatchObject([{ text: "C" }]);
  const reversedItems = await handlers.items({ ...params, sortDirection: "asc", cursor: items.backwardsCursor });
  expect(reversedItems.data.map((entry) => entry.item)).toMatchObject([{ text: "C" }]);
});

test("legacy cursors retain ID fallback but an unresolvable origin never silently rebinds", async () => {
  const { handlers, settle } = fixture();
  const id = turn(2, "B").id;
  const cursor = (origin?: unknown) => Buffer.from(JSON.stringify({ id, pos: 999, origin })).toString("base64url");
  const first = await handlers.turns({ ...params, cursor: cursor() });
  expect(first.data.map((t) => t.items[0])).toMatchObject([{ text: "A" }]);
  settle();
  for (const origin of ["missing", null, {}]) {
    await expect(handlers.turns({ ...params, cursor: cursor(origin) })).rejects.toMatchObject({
      message: "分页游标已失效",
    });
  }
});

test("unscoped item pages read just the anchor and requested entries in long histories", async () => {
  let reads = 0;
  const turns = Array.from({ length: 100 }, (_, i) => {
    const t = turn(i + 1, String(i));
    t.items = new Proxy(Array.from({ length: 100 }, (_, j) => ({
      type: "plan" as const, id: `${t.id}:plan:${j}`, text: `${i}-${j}`,
    })), {
      get(target, key, receiver) {
        if (typeof key === "string" && /^\d+$/.test(key)) reads++;
        return Reflect.get(target, key, receiver);
      },
    });
    return t;
  });
  const handlers = createHistoryHandlers({ turns: async () => turns, cursorOrigin }, (entry) => entry);
  for (const sortDirection of ["asc", "desc"] as const) {
    const request = { ...params, limit: 99, sortDirection };
    const first = await handlers.items(request);
    reads = 0;
    const next = await handlers.items({ ...request, cursor: first.nextCursor });
    expect(reads).toBeLessThanOrEqual(request.limit + 1);
    expect(next.data.slice(0, 2).map(({ item }) => item)).toMatchObject(
      sortDirection === "asc" ? [{ text: "0-99" }, { text: "1-0" }] : [{ text: "99-0" }, { text: "98-99" }],
    );
  }
});
