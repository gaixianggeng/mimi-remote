import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";

// 只记录重排和本地尝试。元数据跟随具体快照释放，不写回协议对象或转写文件。
type Origin = { native: string; attempt?: string } | { native?: undefined; attempt: string };
export type CursorOrigins = Map<string, Origin>;
const bySnapshot = new WeakMap<readonly Turn[], CursorOrigins>();

export function registerOrigins(turns: readonly Turn[], origins: CursorOrigins): void {
  if (origins.size) bySnapshot.set(turns, origins);
}

export function cursorOrigin(turns: readonly Turn[], turnId: string, itemId?: string, previous?: string): string {
  const origin = bySnapshot.get(turns)?.get(turnId);
  // rewriteTurnId 只替换回合前缀。保留原生条目的后缀，独立工具 ID 也须绑定回合。
  const suffix = itemId === undefined ? "" : itemId.startsWith(`${turnId}:`)
    ? `/item/${itemId.slice(turnId.length + 1)}`
    : `/raw/${itemId}`;
  if (!origin) return turnId + suffix;
  // 一次尝试由内存快照转为原生转写时，两边签发的游标都能续读。
  if (origin.native && (!origin.attempt || previous === origin.native + suffix)) return origin.native + suffix;
  return `attempt/${origin.attempt}${suffix}`;
}
