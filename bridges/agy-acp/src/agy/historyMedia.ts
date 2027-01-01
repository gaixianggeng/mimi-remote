import { constants } from "node:fs";
import { open } from "node:fs/promises";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { ThreadItemEntry } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItemEntry.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import type { UserInput } from "@mimi/appserver-kit/protocol/codex/v2/UserInput.ts";

const MAX_MEDIA_BYTES = 4 * 1024 * 1024;

export interface TranscriptMedia {
  mime_type?: string;
  uri?: string;
}

// 路径只留在进程内部。重排、客户端消息 ID 回填和子代理投影均保留 content 元素引用。
const deferred = new WeakMap<UserInput, TranscriptMedia>();

function inferImageMime(uri: string, declared?: string): string {
  const lower = uri.toLowerCase();
  if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
  if (lower.endsWith(".webp")) return "image/webp";
  if (lower.endsWith(".gif")) return "image/gif";
  if (lower.endsWith(".png")) return "image/png";
  return declared && /^image\/[\w.+-]+$/i.test(declared) ? declared : "image/png";
}

export function deferredMediaInputs(mediaList: readonly TranscriptMedia[] | undefined): UserInput[] {
  const out: UserInput[] = [];
  for (const entry of mediaList ?? []) {
    if (!entry?.uri?.trim()) continue;
    const placeholder: UserInput = { type: "image", url: "" };
    deferred.set(placeholder, entry);
    out.push(placeholder);
  }
  return out;
}

export async function hydrateMediaInputs(content: UserInput[]): Promise<UserInput[]> {
  if (!content.some((part) => deferred.has(part))) return content;
  const out: UserInput[] = [];
  for (const part of content) {
    const entry = deferred.get(part);
    const uri = entry?.uri?.trim();
    if (!entry || !uri) {
      out.push(part);
      continue;
    }
    try {
      const file = await open(uri, constants.O_RDONLY | constants.O_NONBLOCK);
      try {
        const info = await file.stat();
        if (!info.isFile() || info.size <= 0 || info.size > MAX_MEDIA_BYTES) continue;
        const bytes = Buffer.allocUnsafe(info.size);
        const { bytesRead } = await file.read(bytes, 0, info.size, 0);
        if (bytesRead !== info.size) continue;
        const mime = inferImageMime(uri, entry.mime_type);
        out.push({ type: "image", url: `data:${mime};base64,${bytes.toString("base64")}` });
      } finally {
        await file.close();
      }
    } catch {
      // 缺失的附件不影响文字、消息身份与分页。
    }
  }
  return out;
}

async function hydrateItem(item: ThreadItem): Promise<ThreadItem> {
  if (item.type !== "userMessage") return item;
  const content = await hydrateMediaInputs(item.content);
  return content === item.content ? item : { ...item, content };
}

// 保持同一请求内串行读取，避免 thread/read(includeTurns=true) 打开整个会话的文件。
export async function hydrateTurns(turns: Turn[]): Promise<Turn[]> {
  const result: Turn[] = [];
  for (const turn of turns) {
    if (!turn.items.some((item) => item.type === "userMessage" && item.content.some((part) => deferred.has(part)))) {
      result.push(turn);
      continue;
    }
    const items: ThreadItem[] = [];
    for (const item of turn.items) items.push(await hydrateItem(item));
    result.push({ ...turn, items });
  }
  return result;
}

export async function hydrateItemEntries(entries: ThreadItemEntry[]): Promise<ThreadItemEntry[]> {
  const out: ThreadItemEntry[] = [];
  for (const row of entries) {
    const item = await hydrateItem(row.item);
    out.push(item === row.item ? row : { ...row, item });
  }
  return out;
}
