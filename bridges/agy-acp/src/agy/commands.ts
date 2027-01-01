import { isAgySuspension } from "./suspension.ts";
import { errorText, logger } from "../util/logging.ts";
import type { AcpAvailableCommand } from "../acp/types.ts";
import { SharedReadonlyAcp } from "./binary.ts";

export interface CommandEntry {
  name: string;
  description: string;
  argumentHint: string | null;
  aliases: string[];
}

/**
 * 与 Mimi 自身会话生命周期或 TUI 退出冲突的命令不暴露在 `/` 菜单中：
 * - `exit` / `quit` / `logout` / `login`：终端交互式退出或登录；
 * - `clear` / `new`：会在同一通道内切换会话 ID；
 * - `model` / `mode`：由 Mimi 输入框的模型网格与权限菜单统一管理。
 */
const FILTERED_COMMANDS = new Set(["exit", "quit", "clear", "new", "login", "logout", "model", "mode"]);
const DESCRIPTION_LIMIT = 300;

function typeable(name: string): boolean {
  return /^[^\s/]+$/.test(name) && !name.startsWith("__");
}

function shorten(text: string): string {
  const normalized = text.trim().replace(/\s+/g, " ");
  return normalized.length > DESCRIPTION_LIMIT ? `${normalized.slice(0, DESCRIPTION_LIMIT - 1)}…` : normalized;
}

export function catalogAgyCommands(commands: readonly AcpAvailableCommand[]): CommandEntry[] {
  const seen = new Set<string>();
  const out: CommandEntry[] = [];
  for (const cmd of commands) {
    const rawName = (cmd.name ?? "").trim().replace(/^\/+/, "");
    if (!typeable(rawName) || FILTERED_COMMANDS.has(rawName.toLowerCase()) || seen.has(rawName)) {
      continue;
    }
    seen.add(rawName);
    const hint = cmd.input?.hint?.trim();
    out.push({
      name: rawName,
      description: shorten(cmd.description ?? ""),
      argumentHint: hint ? hint : null,
      aliases: [],
    });
  }
  return out;
}

export type DiscoverAgyCommands = (cwd: string, sandbox: boolean) => Promise<AcpAvailableCommand[]>;

export function acpCommandDiscovery(sharedAcp: SharedReadonlyAcp): DiscoverAgyCommands {
  return async (cwd, _sandbox) =>
    sharedAcp.use(async (client) => {
      // session/new 的通知可以早于回执。共享进程上其他会话也会在此时推送命令。
      const early = new Map<string, AcpAvailableCommand[]>();
      let target: string | undefined;
      let timer: ReturnType<typeof setTimeout> | undefined;
      const pending = Promise.withResolvers<AcpAvailableCommand[]>();
      const unsubscribe = sharedAcp.subscribeUpdates((id, update) => {
        if (update.sessionUpdate !== "available_commands_update" || !Array.isArray(update.availableCommands)) return;
        if (target === undefined) early.set(id, update.availableCommands);
        else if (id === target) pending.resolve(update.availableCommands);
      });
      try {
        target = (await client.sessionNew(cwd)).sessionId;
        const commands = early.get(target);
        early.clear();
        if (commands) return commands;
        timer = setTimeout(() => pending.resolve([]), 800);
        return await pending.promise;
      } finally {
        unsubscribe();
        if (timer) clearTimeout(timer);
        if (target) await client.sessionClose(target).catch(() => {});
      }
    });
}

export interface CommandCatalogOptions {
  discover: DiscoverAgyCommands;
  live?: (cwd: string) => AcpAvailableCommand[] | undefined;
  ttlMs?: number;
  log?: (message: string) => void;
}

interface CommandCacheEntry {
  commands: AcpAvailableCommand[];
  fetchedAt: number;
  revision: number;
  inflight?: Promise<AcpAvailableCommand[]>;
}

export class CommandCatalog {
  private readonly cache = new Map<string, CommandCacheEntry>();
  private nextRevision = 0;

  constructor(private readonly options: CommandCatalogOptions) {}

  observeLiveCommands(cwd: string, commands: AcpAvailableCommand[]): void {
    const revision = ++this.nextRevision;
    const fetchedAt = Date.now();
    this.cache.set(`full:${cwd}`, { commands, fetchedAt, revision });
    this.cache.set(`sandbox:${cwd}`, { commands, fetchedAt, revision });
  }

  async list(cwd: string, sandbox: boolean, forceReload = false): Promise<CommandEntry[]> {
    if (!forceReload) {
      const live = this.options.live?.(cwd);
      if (live && live.length > 0) {
        return catalogAgyCommands(live);
      }
    }
    const ttlMs = this.options.ttlMs ?? 300_000;
    const key = `${sandbox ? "sandbox" : "full"}:${cwd}`;
    const existing = this.cache.get(key);
    const now = Date.now();
    if (!forceReload && existing && now - existing.fetchedAt < ttlMs && existing.commands.length > 0) {
      return catalogAgyCommands(existing.commands);
    }
    if (!forceReload && existing?.inflight) {
      return catalogAgyCommands(await existing.inflight);
    }
    const flightRevision = ++this.nextRevision;
    const fallbackCommands = existing?.commands ?? [];
    const entry: CommandCacheEntry = {
      commands: fallbackCommands,
      fetchedAt: existing?.fetchedAt ?? 0,
      revision: flightRevision,
    };
    let discovery: Promise<AcpAvailableCommand[]>;
    try {
      discovery = Promise.resolve(this.options.discover(cwd, sandbox));
    } catch (error) {
      discovery = Promise.reject(error);
    }
    const inflight = discovery
      .then((commands) => {
        const current = this.cache.get(key);
        if (current?.revision === flightRevision) {
          this.cache.set(key, { commands, fetchedAt: Date.now(), revision: flightRevision });
          return commands;
        }
        return current?.commands ?? commands;
      })
      .catch((error) => {
        if (!isAgySuspension(error)) {
          logger.debug("agy.commands.failed", { error: errorText(error) });
          this.options.log?.(`agy command discovery failed: ${errorText(error)}`);
        }
        const current = this.cache.get(key);
        if (current?.revision === flightRevision && current.inflight === inflight) {
          this.cache.set(key, {
            commands: current.commands,
            fetchedAt: current.fetchedAt,
            revision: flightRevision,
          });
        }
        return current && current.revision > flightRevision ? current.commands : fallbackCommands;
      });
    entry.inflight = inflight;
    this.cache.set(key, entry);
    return catalogAgyCommands(await inflight);
  }
}
