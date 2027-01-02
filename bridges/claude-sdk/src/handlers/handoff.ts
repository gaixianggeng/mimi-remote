import { lstat, stat } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { Catalog, SessionRecord } from "../claude/catalog.ts";
import { blocksDesktop, configuredProvider, type ClaudeProvider } from "../claude/providerEnv.ts";
import { claudeConfigDir } from "../claude/transcripts.ts";
import { RpcError } from "../rpc/frames.ts";
import { refused } from "../runtime/handoff.ts";
import type { ThreadManager } from "../runtime/manager.ts";
import type { RequestContext } from "../server/router.ts";

const uuid = /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i;

function paramsOf(value: unknown) {
  const p = value as Record<string, unknown>;
  if (!p || typeof p.threadId !== "string" || p.threadId.length !== 36 || !uuid.test(p.threadId) || !/[1-9a-f]/i.test(p.threadId)) throw RpcError.invalidParams("无效的 Claude 会话 ID");
  return { threadId: p.threadId, p };
}

function providerFor(manager: ThreadManager, id: string, configured: ClaudeProvider) {
  const active = manager.get(id)?.provider;
  if (active && blocksDesktop(active)) return active;
  return active === "unknown" && !blocksDesktop(configured) ? "unknown" : configured;
}

export function createHandoffHandlers(manager: ThreadManager, catalog: Catalog) {
  const summary = async () => {
    const dir = claudeConfigDir();
    const configured = await configuredProvider(dir);
    const shared = path.resolve(dir) === path.join(os.homedir(), ".claude");
    return (record: SessionRecord) => ({
      claudeProvider: providerFor(manager, record.id, configured),
      claudeDesktopHistoryVisible: shared && !!record.path,
    });
  };
  return {
    summary,
    state: (threadId: string) => manager.handoffs.state(threadId),
    async prepare(raw: unknown, context: RequestContext) {
      const { threadId, p } = paramsOf(raw);
      const { revision, target, turnId, cwd } = p;
      if (typeof revision !== "string" || !uuid.test(revision) || (target !== "desktop" && target !== "terminal")
        || typeof cwd !== "string" || !path.isAbsolute(cwd)
        || (turnId !== undefined && (typeof turnId !== "string" || !turnId.trim() || turnId.length > 256))) {
        throw RpcError.invalidParams("无效的 Claude 交接请求");
      }
      return manager.handoffs.prepare({ threadId, cwd, revision, target, turnId }, context, async () => {
        const record = await catalog.get(threadId, true);
        if (!record || record.id !== threadId || record.cwd !== cwd || !(await stat(cwd).catch(() => null))?.isDirectory()) {
          throw refused("cwd_unavailable");
        }
        if (!record.path || !(await lstat(record.path).catch(() => null))?.isFile()) throw refused("transcript_unavailable");
        if (target === "desktop") {
          const info = (await summary())(record);
          if (!info.claudeDesktopHistoryVisible) throw refused("transcript_unavailable");
          if (blocksDesktop(info.claudeProvider)) throw refused("desktop_provider");
        }
      });
    },
    finish(raw: unknown, context: RequestContext) {
      const { threadId, p } = paramsOf(raw);
      if (typeof p.handoffId !== "string" || !uuid.test(p.handoffId)) throw RpcError.invalidParams("无效的交接保留号");
      return manager.handoffs.finish(threadId, p.handoffId, context);
    },
  };
}
