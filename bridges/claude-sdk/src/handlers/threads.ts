import type { createHandoffHandlers } from "./handoff.ts";
import type { Thread } from "@mimi/appserver-kit/protocol/codex/v2/Thread.ts";
import type { ThreadListResponse } from "@mimi/appserver-kit/protocol/codex/v2/ThreadListResponse.ts";
import type { ThreadLoadedListResponse } from "@mimi/appserver-kit/protocol/codex/v2/ThreadLoadedListResponse.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { RpcError } from "../rpc/frames.ts";
import type { Catalog, HistoryStore, SessionRecord } from "../claude/catalog.ts";
import { decodeCursor, encodeCursor, readDirection, readLimit, type Direction } from "../util/cursor.ts";
import { isHolderWorking, liveThreadStatus, ownerSummary, type SessionHolder } from "../runtime/holders.ts";
import { USER_AGENT } from "../version.ts";
import { logger } from "../util/logging.ts";

/**
 * 旧 bridge 在 Thread 上附带的扩展字段，iOS 与 gateway 依赖它判断能否直接发送。
 * `spawnedFromThreadId` 是 Claude 桌面版"主会话派生会话"的父会话 ID，只用于列表分组。
 * 不复用 `parentThreadId`：协议里它专指子 Agent，网关会据此把会话强制成只读。
 */
export type AdapterThread = Thread & {
  canAcceptDirectInput: boolean;
  claudeOwner?: Record<string, unknown>;
  spawnedFromThreadId?: string;
};

export interface LiveState {
  canAcceptDirectInput: boolean;
  status?: Thread["status"];
  claudeOwner?: Record<string, unknown>;
}

export function toThread(
  record: SessionRecord,
  turns: Turn[] = [],
  live: LiveState = { canAcceptDirectInput: false },
): AdapterThread {
  return {
    id: record.id,
    sessionId: record.id,
    forkedFromId: null,
    parentThreadId: null,
    preview: record.preview,
    ephemeral: false,
    section: null,
    sectionEnteredAt: null,
    projectId: null,
    historyMode: "paginated",
    modelProvider: "anthropic",
    model: null,
    reasoningEffort: null,
    createdAt: record.createdAt,
    updatedAt: record.updatedAt,
    recencyAt: null,
    status: live.status ?? { type: "notLoaded" },
    path: record.path,
    cwd: record.cwd,
    cliVersion: USER_AGENT,
    originator: null,
    source: "appServer",
    threadSource: null,
    agentNickname: null,
    agentRole: null,
    gitInfo: record.gitBranch ? { sha: null, branch: record.gitBranch, originUrl: null } : null,
    name: record.name,
    turns,
    canAcceptDirectInput: live.canAcceptDirectInput,
    ...(live.claudeOwner ? { claudeOwner: live.claudeOwner } : {}),
    ...(record.spawnedFromId ? { spawnedFromThreadId: record.spawnedFromId } : {}),
  };
}

type Params = Record<string, unknown>;

function asParams(value: unknown): Params {
  if (value && typeof value === "object" && !Array.isArray(value)) return value as Params;
  throw RpcError.invalidParams("params 必须是对象");
}

function readDirs(value: unknown): string[] | undefined {
  if (value === undefined || value === null) return undefined;
  const list = Array.isArray(value) ? value : [value];
  if (!list.every((entry) => typeof entry === "string" && entry.trim() !== "")) {
    throw RpcError.invalidParams("cwd 必须是非空字符串或字符串数组");
  }
  return list.map((entry) => (entry as string).trim());
}

interface ListCursor extends Record<string, unknown> {
  v: number;
  id: string;
  incl?: boolean;
}

function compare(a: [number, string], b: [number, string]): number {
  return a[0] - b[0] || (a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0);
}

export function findCursorStartIndex(
  records: readonly SessionRecord[],
  key: (record: SessionRecord) => [number, string],
  sign: 1 | -1,
  cursor: ListCursor,
  allFiniteTimes: boolean,
): number {
  const matches = (record: SessionRecord): boolean => {
    const order = sign * compare(key(record), [cursor.v, cursor.id]);
    return cursor.incl ? order >= 0 : order > 0;
  };
  const monotonic =
    allFiniteTimes &&
    typeof cursor.v === "number" &&
    Number.isFinite(cursor.v) &&
    typeof cursor.id === "string";
  if (!monotonic) {
    return records.findIndex(matches);
  }
  let low = 0;
  let high = records.length;
  while (low < high) {
    const mid = low + ((high - low) >> 1);
    if (matches(records[mid]!)) {
      high = mid;
    } else {
      low = mid + 1;
    }
  }
  return low < records.length ? low : -1;
}

/** 会话的实时状态来源：占用登记与本适配器的运行时。缺省（只读模式）一律不可直接发送。 */
export interface LiveSource {
  handoff?: ReturnType<typeof createHandoffHandlers>;
  holders(): Promise<Map<string, SessionHolder>>;
  activeTurnId(threadId: string): string | undefined;
  hasLiveProcess(threadId: string): boolean;
  loadedThreadIds(): string[];
}

export function createThreadHandlers(catalog: Catalog, history: HistoryStore, liveSource?: LiveSource) {
  // 持有方正在执行时也报 active：列表里它是"进行中"，不是历史；持有方空闲报 idle。
  const liveStateOf = (threadId: string, holder: SessionHolder | undefined): LiveState => {
    if (!liveSource) return { canAcceptDirectInput: false };
    return {
      canAcceptDirectInput: !holder,
      status: liveThreadStatus({
        ownTurnActive: liveSource.activeTurnId(threadId) !== undefined,
        ownProcessLive: liveSource.hasLiveProcess(threadId),
        holder,
      }),
      ...(holder ? { claudeOwner: ownerSummary(holder) } : {}),
    };
  };
  const readHolders = async () => (liveSource ? await liveSource.holders() : new Map<string, SessionHolder>());
  const liveStates = async () => {
    const holders = await readHolders();
    return (threadId: string): LiveState => liveStateOf(threadId, holders.get(threadId));
  };
  return {
    async list(raw: unknown): Promise<ThreadListResponse> {
      const params = asParams(raw);
      const limit = readLimit(params.limit, 25, 200);
      const direction: Direction = readDirection(params.sortDirection, "desc");
      // 协议约定省略 sortKey 时按创建时间排序（旧 bridge 同样如此）。
      const byCreated = params.sortKey === undefined || params.sortKey === null || params.sortKey === "created_at";
      const cursor = decodeCursor<ListCursor>(params.cursor, "thread/list.cursor");
      const archived = params.archived === true;
      const search = typeof params.searchTerm === "string" ? params.searchTerm.trim().toLowerCase() : "";

      const key = (record: SessionRecord): [number, string] => [byCreated ? record.createdAt : record.updatedAt, record.id];
      const sign = direction === "desc" ? -1 : 1;
      let allFiniteTimes = true;
      const records: SessionRecord[] = [];
      for (const record of await catalog.list(readDirs(params.cwd), archived)) {
        if (record.archived !== archived) continue;
        if (search && !`${record.name ?? ""}\n${record.preview}`.toLowerCase().includes(search)) continue;
        if (!Number.isFinite(byCreated ? record.createdAt : record.updatedAt)) allFiniteTimes = false;
        records.push(record);
      }
      records.sort((a, b) => sign * compare(key(a), key(b)));

      const start = cursor ? findCursorStartIndex(records, key, sign, cursor, allFiniteTimes) : 0;
      const page = start < 0 ? [] : records.slice(start, start + limit);
      logger.debug("thread.list", {
        cwd: typeof params.cwd === "string" ? params.cwd : null,
        matched: records.length,
        returned: page.length,
        sort: byCreated ? "created_at" : "updated_at",
        search: search ? true : undefined,
        cursor: cursor ? true : undefined,
      });
      const last = page[page.length - 1];
      const first = page[0];
      const hasMore = start >= 0 && start + limit < records.length;
      const stateOf = await liveStates();
      const summary = await liveSource?.handoff?.summary();
      return {
        data: page.map((record) => ({ ...toThread(record, [], stateOf(record.id)), ...summary?.(record) })),
        nextCursor: hasMore && last ? encodeCursor({ v: key(last)[0], id: last.id }) : null,
        backwardsCursor: first ? encodeCursor({ v: key(first)[0], id: first.id, incl: true }) : null,
      };
    },

    async read(raw: unknown): Promise<{ thread: AdapterThread }> {
      const params = asParams(raw);
      const threadId = params.threadId;
      if (typeof threadId !== "string" || !threadId) throw RpcError.invalidParams("thread/read.threadId 不能为空");
      const record = await catalog.get(threadId);
      if (!record) throw RpcError.invalidParams(`找不到 Claude 会话 ${threadId}`);
      const holder = (await readHolders()).get(threadId);
      // 只有本适配器自己在跑的 turn 才把最后一轮标成进行中。别处持有方执行时不合成进行中的 turn：
      // 客户端会把它记成自己的活跃 turn，持有方的空闲 / 退出推送一旦错过（断线超过会话保留期），
      // 列表快照又不带 turns，就会一直显示「处理中」。电脑端在跑由 status 与 claudeOwner 表达。
      const running = liveSource?.activeTurnId(threadId) !== undefined;
      const holderActive = !running && isHolderWorking(holder);
      const turns = params.includeTurns === true ? await history.turns(threadId, running, holderActive) : [];
      const summary = await liveSource?.handoff?.summary();
      const thread = {
        ...toThread(record, turns, liveStateOf(threadId, holder)),
        ...summary?.(record),
        claudeHandoff: liveSource?.handoff?.state(threadId),
      };
      return { thread };
    },

    loaded(): ThreadLoadedListResponse {
      return { data: liveSource?.loadedThreadIds() ?? [], nextCursor: null };
    },
  };
}
