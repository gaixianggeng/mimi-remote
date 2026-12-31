import { expect, test } from "bun:test";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { ErrorCode } from "@mimi/appserver-kit/rpc/frames.ts";
import { createHistoryHandlers } from "@mimi/appserver-kit/server/history.ts";

type Direction = "asc" | "desc";
type PositionCursor = { id: string; pos?: number; incl?: boolean };

function cursorToken(cursor: PositionCursor): string {
  return Buffer.from(JSON.stringify(cursor), "utf8").toString("base64url");
}

function turn(id: string, position: number): Turn {
  return {
    id,
    rootTurnId: null,
    items: [{ type: "plan", id, text: String(position) }],
    itemsView: "full",
    status: "completed",
    error: null,
    startedAt: position,
    completedAt: null,
    durationMs: null,
  };
}

function legacyPage<T>(
  entries: readonly T[],
  idOf: (entry: T) => string,
  direction: Direction,
  limit: number,
  cursor: PositionCursor | undefined,
) {
  const ordered = direction === "asc" ? entries : [...entries].reverse();
  let start = 0;
  if (cursor) {
    const position = cursor.pos;
    const entry = position === undefined ? undefined : ordered[position];
    const index = position !== undefined && entry !== undefined && idOf(entry) === cursor.id
      ? position
      : ordered.findIndex((candidate) => idOf(candidate) === cursor.id);
    start = index + (cursor.incl ? 0 : 1);
  }
  const data = ordered.slice(start, start + limit);
  return {
    data,
    nextCursor: data.length > 0 && start + limit < ordered.length
      ? cursorToken({ id: idOf(data[data.length - 1]!), pos: start + data.length - 1 })
      : null,
    backwardsCursor: data.length > 0
      ? cursorToken({ id: idOf(data[0]!), pos: ordered.length - 1 - start, incl: true })
      : null,
  };
}

test("history pagination matches the legacy reverse-and-slice behavior for generated catalogs", async () => {
  for (let length = 0; length <= 5; length++) {
    // Enumerate every binary ID sequence. Position markers distinguish occurrences of a repeated ID.
    for (let pattern = 0; pattern < 2 ** length; pattern++) {
      const turns = Array.from({ length }, (_, index) => turn(String((pattern >> index) & 1), index));
      const items = turns.map((entry) => ({ turnId: entry.id, item: entry.items[0]!, startedAtMs: null, completedAtMs: null }));
      const handlers = createHistoryHandlers({ turns: async () => turns }, (entry) => entry);
      for (const direction of ["asc", "desc"] as const) {
        const ordered = direction === "asc" ? turns : [...turns].reverse();
        const cursors: Array<PositionCursor | undefined> = [undefined];
        for (const [position, entry] of ordered.entries()) {
          cursors.push({ id: entry.id, pos: position }, { id: entry.id, pos: position, incl: true });
          // Fall back by ID when positions are absent, stale, or outside the response.
          cursors.push({ id: entry.id }, { id: entry.id, pos: (position + 1) % length }, { id: entry.id, pos: length });
        }
        for (const limit of [1, 2, length + 1]) {
          for (const cursor of cursors) {
            const params = { threadId: "test-thread", sortDirection: direction, limit, cursor: cursor && cursorToken(cursor) };
            const turnPage = await handlers.turns({ ...params, itemsView: "full" });
            const itemPage = await handlers.items(params);
            expect(turnPage).toEqual(legacyPage(turns, (entry) => entry.id, direction, limit, cursor));
            expect(itemPage).toEqual(legacyPage(items, (entry) => entry.item.id, direction, limit, cursor));
            if (turnPage.backwardsCursor && itemPage.backwardsCursor) {
              const opposite = direction === "asc" ? "desc" : "asc";
              const reverseParams = { ...params, sortDirection: opposite, limit: 1 };
              const reverseTurn = await handlers.turns({ ...reverseParams, cursor: turnPage.backwardsCursor, itemsView: "full" });
              const reverseItem = await handlers.items({ ...reverseParams, cursor: itemPage.backwardsCursor });
              expect(reverseTurn.data).toEqual(turnPage.data.slice(0, 1));
              expect(reverseItem.data).toEqual(itemPage.data.slice(0, 1));
            }
          }
        }
      }
      expect(turns.map((entry) => entry.startedAt)).toEqual(Array.from({ length }, (_, index) => index));
    }
  }
});

test("a descending turn page with a valid position reads only its anchor and page", async () => {
  const length = 1_000;
  let reads = 0;
  const turns = new Proxy(Array.from({ length }, (_, index) => turn(String(index), index)), {
    get(target, property, receiver) {
      if (typeof property === "string" && /^[0-9]+$/.test(property)) reads++;
      return Reflect.get(target, property, receiver);
    },
  });
  const handlers = createHistoryHandlers({ turns: async () => turns }, (entry) => entry);
  const limit = 3;
  const page = await handlers.turns({
    threadId: "test-thread",
    cursor: cursorToken({ id: "899", pos: 100 }),
    limit,
    itemsView: "full",
  });
  expect(page.data.map((entry) => entry.id)).toEqual(["898", "897", "896"]);
  expect(reads).toBeLessThanOrEqual(limit + 1);
});

test("legacy item anchors are exclusive and require a known turn", async () => {
  const turns = [{
    ...turn("turn", 0),
    items: ["old", "anchor", "new"].map((id) => ({ type: "plan" as const, id, text: id })),
  }];
  const handlers = createHistoryHandlers({ turns: async () => turns }, (entry) => entry);
  const cursor = { type: "item", itemId: "anchor" };
  const params = { threadId: "test-thread", turnId: "turn", cursor };
  expect((await handlers.items(params)).data.map((entry) => entry.item.id)).toEqual(["new"]);
  expect((await handlers.items({ ...params, sortDirection: "desc" })).data.map((entry) => entry.item.id)).toEqual(["old"]);
  await expect(handlers.items({ ...params, turnId: undefined })).rejects.toMatchObject({
    code: ErrorCode.invalidParams,
    message: "按 item 锚点翻页时必须指定 turnId",
  });
  await expect(handlers.items({ ...params, cursor: {} })).rejects.toMatchObject({
    code: ErrorCode.invalidParams,
    message: "cursor 锚点无效",
  });
  await expect(handlers.items({ ...params, cursor: {}, turnId: "missing" })).rejects.toMatchObject({
    code: ErrorCode.invalidParams,
    message: "找不到 turn missing",
  });
  await expect(handlers.turns({ ...params, cursor: cursorToken({ id: "missing" }) })).rejects.toMatchObject({
    code: ErrorCode.invalidParams,
    message: "分页游标已失效",
  });
});

test("history passes runtime activity and summary projection through", async () => {
  const historyCalls: Array<[string, boolean, boolean]> = [];
  const holderReads: string[] = [];
  const original = turn("turn", 0);
  const summary = { ...original, itemsView: "summary" as const };
  const handlers = createHistoryHandlers(
    { turns: async (threadId, running, holderActive) => {
      historyCalls.push([threadId, running, holderActive]);
      return [original];
    } },
    () => summary,
    (threadId) => threadId === "local",
    async (threadId) => {
      holderReads.push(threadId);
      return true;
    },
  );

  await expect(handlers.turns({ threadId: "invalid", cursor: {} })).rejects.toMatchObject({
    code: ErrorCode.invalidParams,
    message: "thread/turns/list.cursor 必须是非空字符串",
  });
  expect((await handlers.turns({ threadId: "local" })).data).toEqual([summary]);
  expect((await handlers.turns({ threadId: "remote", itemsView: "full" })).data).toEqual([original]);
  expect((await handlers.turns({ threadId: "remote", itemsView: "notLoaded" })).data).toEqual([
    { ...original, items: [], itemsView: "notLoaded" },
  ]);
  expect(historyCalls).toEqual([["local", true, false], ["remote", false, true], ["remote", false, true]]);
  expect(holderReads).toEqual(["remote", "remote"]);
});

test("scoped item pages match whole-history projection before pagination", async () => {
  const threadId = "test-thread";
  const plan = (id: string, text: string) => ({ type: "plan" as const, id, text });
  const other = { ...turn("other", 1), items: [plan("0", "other-0"), plan("1", "other-1")] };
  const duplicate = { ...turn("target", 2), items: [plan("0", "duplicate-0")] };

  for (let length = 0; length <= 5; length++) {
    for (let pattern = 0; pattern < 2 ** length; pattern++) {
      const items = Array.from({ length }, (_, index) => plan(String((pattern >> index) & 1), `target-${index}`));
      const target = { ...turn("target", 0), items };
      const cases = [
        { turns: [target, other], turnId: "target" },
        { turns: [target, other, duplicate], turnId: "target" },
        { turns: [target, other, duplicate], turnId: undefined },
      ];
      for (const { turns, turnId } of cases) {
        const handlers = createHistoryHandlers({ turns: async () => turns }, (entry) => entry);
        const scoped = turnId ? turns.filter((entry) => entry.id === turnId) : turns;
        const entries = scoped.flatMap((entry) =>
          entry.items.map((item) => ({ turnId: entry.id, item, startedAtMs: null, completedAtMs: null })),
        );
        for (const direction of ["asc", "desc"] as const) {
          const ordered = direction === "asc" ? entries : [...entries].reverse();
          const cursors: Array<{ raw: unknown; model?: PositionCursor }> = [{ raw: undefined }, { raw: null }];
          for (const [position, entry] of ordered.entries()) {
            const id = entry.item.id;
            const models = [
              { id, pos: position }, { id, pos: position, incl: true }, { id },
              { id, pos: (position + 1) % ordered.length }, { id, pos: ordered.length }, { id, pos: 0.5 },
            ];
            for (const model of models) cursors.push({ raw: cursorToken(model), model });
            if (turnId) cursors.push({ raw: { type: "item", itemId: id }, model: { id } });
          }

          for (const limit of [1, 2, ordered.length + 1]) {
            for (const { raw, model } of cursors) {
              const page = await handlers.items({ threadId, turnId, sortDirection: direction, limit, cursor: raw });
              expect(page).toEqual(legacyPage(entries, (entry) => entry.item.id, direction, limit, model));
            }
          }
        }
      }
    }
  }
});

test("scoped item pagination preserves cursor errors and their precedence", async () => {
  const target = turn("target", 0);
  const handlers = createHistoryHandlers({ turns: async () => [target] }, (entry) => entry);
  const params = { threadId: "test-thread", turnId: target.id };
  const cases = [
    { params: { cursor: "" }, message: "thread/items/list.cursor 必须是非空字符串" },
    { params: { cursor: "!!" }, message: "thread/items/list.cursor 无效" },
    { params: { cursor: { type: "item", itemId: 0 } }, message: "cursor 锚点无效" },
    { params: { cursor: cursorToken({ id: "absent", pos: 0 }) }, message: "分页游标已失效" },
    { params: { cursor: { type: "item", itemId: "absent" } }, message: "分页游标已失效" },
    { params: { cursor: "", turnId: "missing" }, message: "找不到 turn missing" },
    { params: { cursor: "", turnId: "missing", limit: 0 }, message: "limit 必须是正整数" },
  ];
  for (const { params: overrides, message } of cases) {
    await expect(handlers.items({ ...params, ...overrides })).rejects.toMatchObject({
      code: ErrorCode.invalidParams,
      message,
    });
  }
});

test("a scoped item page with a valid position reads only its anchor and page", async () => {
  let reads = 0;
  const items = Array.from({ length: 1_000 }, (_, index) => ({ type: "plan" as const, id: String(index), text: "" }));
  const target = { ...turn("target", 0), items: new Proxy(items, {
    get(target, property, receiver) {
      if (typeof property === "string" && /^[0-9]+$/.test(property)) reads++;
      return Reflect.get(target, property, receiver);
    },
  }) };
  const handlers = createHistoryHandlers({ turns: async () => [target] }, (entry) => entry);
  const limit = 3;
  for (const [sortDirection, expected] of [
    ["asc", ["501", "502", "503"]],
    ["desc", ["498", "497", "496"]],
  ] as const) {
    reads = 0;
    const page = await handlers.items({
      threadId: "test-thread",
      turnId: target.id,
      cursor: cursorToken({ id: sortDirection === "asc" ? "500" : "499", pos: 500 }),
      limit,
      sortDirection,
    });
    expect(page.data.map((entry) => entry.item.id)).toEqual([...expected]);
    expect(reads).toBeLessThanOrEqual(limit + 1);
  }
});
