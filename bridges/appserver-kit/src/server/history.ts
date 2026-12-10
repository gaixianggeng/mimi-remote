import type { ThreadItem } from "../protocol/codex/v2/ThreadItem.ts";
import type { ThreadItemEntry } from "../protocol/codex/v2/ThreadItemEntry.ts";
import type { ThreadItemsListResponse } from "../protocol/codex/v2/ThreadItemsListResponse.ts";
import type { ThreadTurnsListResponse } from "../protocol/codex/v2/ThreadTurnsListResponse.ts";
import type { Turn } from "../protocol/codex/v2/Turn.ts";
import { RpcError } from "../rpc/frames.ts";
import { decodeCursor, encodeCursor, readDirection, readLimit, type Direction } from "../util/cursor.ts";

type Params = Record<string, unknown>;

function threadIdOf(raw: unknown, method: string): { params: Params; threadId: string } {
  const params = raw && typeof raw === "object" ? (raw as Params) : {};
  const threadId = params.threadId;
  if (typeof threadId !== "string" || !threadId) throw RpcError.invalidParams(`${method}.threadId 不能为空`);
  return { params, threadId };
}

interface PositionCursor extends Record<string, unknown> {
  id: string;
  /** 游标用请求方向中的下标，同一个 ID 出现多次时仍能定位到具体条目。 */
  pos?: number;
  incl?: boolean;
}

function startAfter<T>(
  entries: readonly T[],
  idOf: (entry: T) => string,
  direction: Direction,
  cursor: PositionCursor | undefined,
): number {
  if (!cursor) return 0;
  const position = cursor.pos;
  const ascending = direction === "asc";
  if (typeof position === "number" && Number.isInteger(position) && position >= 0 && position < entries.length) {
    const index = ascending ? position : entries.length - 1 - position;
    if (idOf(entries[index]!) === cursor.id) return cursor.incl ? position : position + 1;
  }

  // 位置过期或客户端只提供 ID 时，沿当前翻页方向查找第一个匹配项。
  const matches = (entry: T) => idOf(entry) === cursor.id;
  const index = ascending ? entries.findIndex(matches) : entries.findLastIndex(matches);
  if (index < 0) throw RpcError.invalidParams("分页游标已失效");
  const orderedPosition = ascending ? index : entries.length - 1 - index;
  return cursor.incl ? orderedPosition : orderedPosition + 1;
}

function paginate<T>(
  entries: readonly T[],
  idOf: (entry: T) => string,
  direction: Direction,
  limit: number,
  cursor: PositionCursor | undefined,
): { data: T[]; nextCursor: string | null; backwardsCursor: string | null } {
  const start = startAfter(entries, idOf, direction, cursor);
  const end = Math.min(start + limit, entries.length);
  // 倒序请求只反转当前页的副本。
  const data = direction === "asc"
    ? entries.slice(start, end)
    : entries.slice(entries.length - end, entries.length - start).reverse();
  if (data.length === 0) return { data, nextCursor: null, backwardsCursor: null };
  return {
    data,
    nextCursor: end < entries.length ? encodeCursor({ id: idOf(data[data.length - 1]!), pos: end - 1 }) : null,
    backwardsCursor: encodeCursor({ id: idOf(data[0]!), pos: entries.length - 1 - start, incl: true }),
  };
}

function itemEntry(turnId: string, item: ThreadItem): ThreadItemEntry {
  return { turnId, item, startedAtMs: null, completedAtMs: null };
}

export function createHistoryHandlers(
  history: { turns(threadId: string, running: boolean, holderActive: boolean): Promise<readonly Turn[]> },
  summarizeTurn: (turn: Turn) => Turn,
  isRunning: (threadId: string) => boolean = () => false,
  isHolderActive: (threadId: string) => Promise<boolean> = async () => false,
) {
  const turnsOf = async (threadId: string) => {
    const running = isRunning(threadId);
    return history.turns(threadId, running, !running && (await isHolderActive(threadId)));
  };
  const viewOf = (turn: Turn, view: unknown): Turn => {
    if (view === "full") return turn;
    if (view === "notLoaded") return { ...turn, items: [], itemsView: "notLoaded" };
    return summarizeTurn(turn);
  };

  return {
    async turns(raw: unknown): Promise<ThreadTurnsListResponse> {
      const { params, threadId } = threadIdOf(raw, "thread/turns/list");
      const limit = readLimit(params.limit, 10, 100);
      const direction = readDirection(params.sortDirection, "desc");
      const cursor = decodeCursor<PositionCursor>(params.cursor, "thread/turns/list.cursor");
      const page = paginate(await turnsOf(threadId), (turn) => turn.id, direction, limit, cursor);
      return { ...page, data: page.data.map((turn) => viewOf(turn, params.itemsView)) };
    },

    async items(raw: unknown): Promise<ThreadItemsListResponse> {
      const { params, threadId } = threadIdOf(raw, "thread/items/list");
      const limit = readLimit(params.limit, 50, 200);
      const direction = readDirection(params.sortDirection, "asc");
      const turnId = typeof params.turnId === "string" && params.turnId ? params.turnId : undefined;
      const all = await turnsOf(threadId);
      const turns = turnId ? all.filter((turn) => turn.id === turnId) : all;
      if (turnId && turns.length === 0) throw RpcError.invalidParams(`找不到 turn ${turnId}`);

      let cursor: PositionCursor | undefined;
      const rawCursor = params.cursor;
      if (rawCursor && typeof rawCursor === "object") {
        const anchor = rawCursor as { type?: unknown; itemId?: unknown };
        if (anchor.type !== "item" || typeof anchor.itemId !== "string") throw RpcError.invalidParams("cursor 锚点无效");
        if (!turnId) throw RpcError.invalidParams("按 item 锚点翻页时必须指定 turnId");
        cursor = { id: anchor.itemId };
      } else {
        cursor = decodeCursor<PositionCursor>(rawCursor, "thread/items/list.cursor");
      }

      if (turnId && turns.length === 1) {
        const page = paginate(turns[0]!.items, (item) => item.id, direction, limit, cursor);
        return { ...page, data: page.data.map((item) => itemEntry(turnId, item)) };
      }

      const entries = turns.flatMap((turn) => turn.items.map((item) => itemEntry(turn.id, item)));
      return paginate(entries, (entry) => entry.item.id, direction, limit, cursor);
    },
  };
}
