import type { Thread } from "@mimi/appserver-kit/protocol/codex/v2/Thread.ts";
import type { ThreadListResponse } from "@mimi/appserver-kit/protocol/codex/v2/ThreadListResponse.ts";
import type { ThreadLoadedListResponse } from "@mimi/appserver-kit/protocol/codex/v2/ThreadLoadedListResponse.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { RpcError } from "@mimi/appserver-kit/rpc/frames.ts";
import { decodeCursor, encodeCursor, readDirection, readLimit, type Direction } from "@mimi/appserver-kit/util/cursor.ts";
import type { AgyCatalog, AgyHistoryStore, AgyThreadListMeta, SessionRecord } from "../agy/catalog.ts";
import type { TranscriptActivityInfo } from "../agy/transcript.ts";
import { hydrateTurns } from "../agy/historyMedia.ts";
import type { SessionModels } from "../runtime/sessionModels.ts";
import { USER_AGENT } from "../version.ts";

export type AdapterThread = Thread & {
  agyModel?: SessionModels["snapshot"];
  canAcceptDirectInput: boolean;
  cwdMissing?: boolean;
  claudeOwner?: Record<string, unknown>;
  /** 仅用于 Go 网关全局搜索与适配器本地过滤对齐的内部字段，不透传给客户端。 */
  searchPreview?: string;
};

export type AgyThreadListResponse = Omit<ThreadListResponse, "data"> & {
  data: AdapterThread[];
  listMeta: AgyThreadListMeta;
};

export interface LiveState {
  canAcceptDirectInput: boolean;
  cwdMissing?: boolean;
  status?: Thread["status"];
  claudeOwner?: Record<string, unknown>;
}

export function desktopOwnerSummary(mtimeMs: number, pid: number | null = null): Record<string, unknown> {
  const statusUpdatedAt = Number.isFinite(mtimeMs) && mtimeMs > 0 ? Math.floor(mtimeMs) : null;
  return {
    entrypoint: "desktop",
    kind: "desktop",
    status: "busy",
    pid,
    statusUpdatedAt,
    waitingKind: null,
  };
}

export function toThread(
  record: SessionRecord,
  turns: Turn[] = [],
  live: LiveState = { canAcceptDirectInput: true },
  searchPreview?: string,
): AdapterThread {
  return {
    id: record.id,
    sessionId: record.id,
    forkedFromId: record.forkedFromId ?? null,
    parentThreadId: null,
    preview: record.preview,
    ephemeral: false,
    section: null,
    sectionEnteredAt: null,
    projectId: null,
    historyMode: "paginated",
    modelProvider: "google",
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
    source: record.origin === "other" ? { custom: "other" } : "cli",
    threadSource: null,
    agentNickname: null,
    agentRole: null,
    gitInfo: record.gitBranch ? { sha: null, branch: record.gitBranch, originUrl: null } : null,
    name: record.name,
    turns,
    canAcceptDirectInput: record.cwdMissing ? false : live.canAcceptDirectInput,
    cwdMissing: Boolean(record.cwdMissing || live.cwdMissing),
    ...(live.claudeOwner ? { claudeOwner: live.claudeOwner } : {}),
    ...(searchPreview !== undefined ? { searchPreview } : {}),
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

export interface LiveSource {
  agyModel?(threadId: string): SessionModels["snapshot"];
  activeTurnId(threadId: string): string | undefined;
  hasLiveProcess(threadId: string): boolean;
  loadedThreadIds(): string[];
  onExternalActivity?(threadId: string, info: TranscriptActivityInfo): void;
}

export function createThreadHandlers(catalog: AgyCatalog, history: AgyHistoryStore, liveSource?: LiveSource) {
  // 仅保留排序键。即使第二页的次序不变，也只从本次已通过目录筛选的记录中取值。
  let lastOrder: { sign: number; keys: [number, string][] } | undefined;
  const liveStateOf = async (threadId: string): Promise<{ live: LiveState; holderActive: boolean }> => {
    if (liveSource?.activeTurnId(threadId) !== undefined) {
      return {
        live: { canAcceptDirectInput: true, status: { type: "active", activeFlags: [] } },
        holderActive: false,
      };
    }
    const ext = await catalog.externalActivity(threadId);
    if (ext?.externallyBusy) {
      liveSource?.onExternalActivity?.(threadId, ext);
      return {
        live: {
          canAcceptDirectInput: false,
          status: { type: "active", activeFlags: [] },
          claudeOwner: desktopOwnerSummary(ext.mtimeMs, ext.holderPid ?? null),
        },
        holderActive: true,
      };
    }
    if (liveSource?.hasLiveProcess(threadId)) {
      return {
        live: { canAcceptDirectInput: true, status: { type: "idle" } },
        holderActive: false,
      };
    }
    return {
      live: { canAcceptDirectInput: true, status: { type: "notLoaded" } },
      holderActive: false,
    };
  };

  return {
    async list(raw: unknown): Promise<AgyThreadListResponse> {
      const params = asParams(raw);
      const limit = readLimit(params.limit, 25, 200);
      const direction: Direction = readDirection(params.sortDirection, "desc");
      const byCreated = params.sortKey === undefined || params.sortKey === null || params.sortKey === "created_at";
      const cursor = decodeCursor<ListCursor>(params.cursor, "thread/list.cursor");
      const archived = params.archived === true;
      const search = typeof params.searchTerm === "string" ? params.searchTerm.trim().toLowerCase() : "";

      const key = (record: SessionRecord): [number, string] => [byCreated ? record.createdAt : record.updatedAt, record.id];
      const sign = direction === "desc" ? -1 : 1;
      const dirs = readDirs(params.cwd);
      const select = async (continuing: boolean) => {
        const { records: candidates, listMeta } = await catalog.list(dirs, archived, continuing);
        const matching = candidates.filter((record) => record.archived === archived &&
          (!search || `${record.name ?? ""}\n${record.preview}`.toLowerCase().includes(search)));
        const order = continuing ? lastOrder : undefined;
        const byId = new Map(matching.map((record) => [record.id, record]));
        let records: SessionRecord[];
        if (order && sign === order.sign && order.keys.length === matching.length &&
          order.keys.every(([value, id]) => {
            const row = byId.get(id);
            return row && key(row)[0] === value;
          })) {
          records = order.keys.map(([, id]) => byId.get(id)!);
        } else {
          records = matching.sort((a, b) => sign * compare(key(a), key(b)));
          lastOrder = { sign, keys: records.map(key) };
        }
        const start = cursor
          ? records.findIndex((record) => {
              const order = sign * compare(key(record), [cursor.v, cursor.id]);
              return cursor.incl ? order >= 0 : order > 0;
            })
          : 0;
        const page = start < 0 ? [] : records.slice(start, start + limit);
        return { page, hasMore: start >= 0 && start + limit < records.length, listMeta };
      };
      let selected = await select(Boolean(cursor));
      if (cursor && await catalog.listPageChanged(selected.page)) selected = await select(false);
      const { page, hasMore, listMeta } = selected;
      const last = page[page.length - 1];
      const first = page[0];

      const data = await Promise.all(
        page.map(async (record) => {
          const [{ live }, preview] = await Promise.all([
            liveStateOf(record.id),
            catalog.resolveListPreview(record),
          ]);
          return toThread(
            preview === record.preview ? record : { ...record, preview },
            [],
            live,
            record.preview,
          );
        }),
      );

      return {
        data,
        nextCursor: hasMore && last ? encodeCursor({ v: key(last)[0], id: last.id }) : null,
        backwardsCursor: first ? encodeCursor({ v: key(first)[0], id: first.id, incl: true }) : null,
        listMeta,
      };
    },

    async read(raw: unknown): Promise<{ thread: AdapterThread }> {
      const params = asParams(raw);
      const threadId = params.threadId;
      if (typeof threadId !== "string" || !threadId) {
        throw RpcError.invalidParams("thread/read.threadId 不能为空");
      }
      const record = await catalog.get(threadId);
      if (!record) {
        throw RpcError.invalidParams(`找不到 Antigravity 会话 ${threadId}`);
      }
      const running = liveSource?.activeTurnId(threadId) !== undefined;
      const [{ live, holderActive }, preview] = await Promise.all([
        liveStateOf(threadId),
        catalog.resolveListPreview(record),
      ]);
      const turns = params.includeTurns === true ? await hydrateTurns(await history.turns(threadId, running, holderActive)) : [];
      const thread = toThread(preview === record.preview ? record : { ...record, preview }, turns, live);
      if (!holderActive) thread.agyModel = liveSource?.agyModel?.(threadId);
      return { thread };
    },

    loaded(): ThreadLoadedListResponse {
      return { data: liveSource?.loadedThreadIds() ?? [], nextCursor: null };
    },
  };
}
