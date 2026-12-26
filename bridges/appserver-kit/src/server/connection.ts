import type { Readable, Writable } from "node:stream";
import { ErrorCode, classifyFrame, errorFrame, type OutboundFrame } from "../rpc/frames.ts";
import { readLines } from "../rpc/lines.ts";
import { SessionRegistry } from "../session/registry.ts";
import { Session, type AttachOutcome } from "../session/session.ts";
import type { AdapterLogger } from "../util/logging.ts";
import { AttachReplay } from "./attachReplay.ts";
import type { Logger, Router } from "./router.ts";

export const ATTACH_METHOD = "_alleycat/attach";
export const ATTACHED_METHOD = "_alleycat/attached";

interface AttachParams {
  sessionKey: string;
  lastSeen?: number;
}

function parseAttach(value: unknown): AttachParams | undefined {
  if (value === null || typeof value !== "object") return undefined;
  const frame = value as Record<string, unknown>;
  if (frame.method !== ATTACH_METHOD) return undefined;
  const params = (frame.params ?? {}) as Record<string, unknown>;
  const sessionKey = params.sessionKey;
  if (typeof sessionKey !== "string" || sessionKey === "") return undefined;
  const lastSeen = params.lastSeen;
  return {
    sessionKey,
    ...(typeof lastSeen === "number" && Number.isInteger(lastSeen) && lastSeen >= 0 ? { lastSeen } : {}),
  };
}

function parseLine(text: string): { ok: true; value: unknown } | { ok: false } {
  try {
    return { ok: true, value: JSON.parse(text) };
  } catch {
    return { ok: false };
  }
}

export interface ConnectionDeps {
  registry: SessionRegistry;
  prioritizeStartupRPC?: boolean;
  router: Router;
  log: Logger;
  structuredLogger?: Pick<AdapterLogger, "debug">;
  /** 客户端对服务端请求（审批、提问）的答复，带上连接代数以便只认当前连接。 */
  onClientResponse?: (session: Session, generation: number, frame: Record<string, unknown>) => void;
  /** 匿名连接结束：它的会话不在注册表里，不会被过期回收，需要在这里撤销订阅。 */
  onAnonymousSessionEnd?: (session: Session) => void;
}

/**
 * 服务一条连接。首帧若是 `_alleycat/attach` 就绑定到具名会话（断线可续传）；
 * 否则是 agentd 内部任务用的匿名连接，会话随连接结束而丢弃。
 */
export async function serveConnection(input: Readable, output: Writable, deps: ConnectionDeps): Promise<void> {
  const write = (frame: OutboundFrame) => {
    if (!output.writableEnded && !output.destroyed) output.write(`${JSON.stringify(frame)}\n`);
  };
  const lines = readLines(input);
  let session: Session | undefined;
  let outcome: AttachOutcome | undefined;
  let replay: AttachReplay | undefined;
  let pendingFirst: unknown;
  let hasPendingFirst = false;

  const first = await lines.next();
  if (first.done) return;
  if (first.value.type === "line") {
    const parsed = parseLine(first.value.text);
    const attach = parsed.ok ? parseAttach(parsed.value) : undefined;
    if (attach) {
      const resolved = deps.registry.resolve(attach.sessionKey);
      session = resolved.session;
      outcome = session.attach(attach.lastSeen, write, resolved.existed);
      write({
        jsonrpc: "2.0",
        method: ATTACHED_METHOD,
        params: {
          sessionKey: attach.sessionKey,
          kind: outcome.kind,
          currentSeq: outcome.currentSeq,
          floorSeq: outcome.floorSeq,
        },
      });
      if (deps.prioritizeStartupRPC && AttachReplay.needed(outcome.backlog)) {
        const { generation } = outcome;
        replay = new AttachReplay(output, () => resolved.session.detach(generation));
        session.deferNotifications(replay);
      }
      session.flushBacklog(outcome.backlog, outcome.generation);
      session.sendReplay(outcome.generation);
      deps.structuredLogger?.debug("connection.attach", {
        session: attach.sessionKey,
        kind: outcome.kind,
        lastSeen: attach.lastSeen ?? null,
        currentSeq: outcome.currentSeq,
        backlog: outcome.backlog.length,
      });
      // 当前连接可能数小时不关闭，不保留已经入队的回放快照。
      outcome.backlog.length = 0;
    } else {
      const claimsAttach = parsed.ok && (parsed.value as { method?: unknown })?.method === ATTACH_METHOD;
      if (claimsAttach) deps.log("ignoring malformed attach preamble; serving an isolated session");
      else {
        pendingFirst = parsed.ok ? parsed.value : undefined;
        hasPendingFirst = true;
        if (!parsed.ok) write(errorFrame(null, { code: ErrorCode.parseError, message: "invalid JSON" }));
      }
    }
  }
  const anonymous = !session || !outcome;
  if (!session || !outcome) {
    session = new Session("anonymous");
    outcome = session.attach(undefined, write, false);
    deps.structuredLogger?.debug("connection.anonymous");
  }

  const active = session;
  const generation = outcome.generation;
  const inflight = new Set<Promise<void>>();
  const handle = (value: unknown) => {
    // An old input iterator may still have frames buffered after a handoff.
    // Keep work already admitted, but do not dispatch newly dequeued frames.
    if (!active.isCurrent(generation)) return;
    const classified = classifyFrame(value);
    switch (classified.kind) {
      case "request": {
        const finishRequest = active.beginClientRequest();
        // 只调度应答，绝不延迟分派写操作；连接换代后不能再执行排队的旧请求。
        const priority = replay?.prioritizeReply(classified.frame.method) ?? false;
        const task = deps.router
          .dispatch(classified.frame, { session: active, generation })
          .then((response) => {
            active.respond(response, generation, priority);
            if (priority) replay?.afterPriorityReply(classified.frame.method);
          });
        inflight.add(task);
        const settled = () => {
          inflight.delete(task);
          finishRequest();
        };
        void task.then(settled, settled);
        return;
      }
      case "response":
        deps.onClientResponse?.(active, generation, value as Record<string, unknown>);
        return;
      case "notification":
        // `initialized` 等通知无需处理。
        return;
      case "invalid":
        active.respond(errorFrame(null, { code: ErrorCode.invalidRequest, message: classified.reason }), generation);
    }
  };

  try {
    if (hasPendingFirst && pendingFirst !== undefined) handle(pendingFirst);
    for await (const event of lines) {
      if (event.type === "oversize") {
        active.respond(errorFrame(null, { code: ErrorCode.invalidRequest, message: "frame too large" }), generation);
        continue;
      }
      const parsed = parseLine(event.text);
      if (!parsed.ok) {
        active.respond(errorFrame(null, { code: ErrorCode.parseError, message: "invalid JSON" }), generation);
        continue;
      }
      handle(parsed.value);
    }
    await Promise.allSettled([...inflight]);
    // 双工 socket 的 EOF 表示客户端已经离开，直接退休。独立的 stdio 管道仍须排空输出。
    if (replay && !Object.is(input, output)) await replay.finish();
  } finally {
    deps.structuredLogger?.debug("connection.end", { session: active.key, inflight: inflight.size });
    active.detach(generation);
    if (anonymous) {
      // A read error bypasses the orderly EOF drain. A handler can still
      // subscribe before it settles, so final cleanup must follow the drain.
      await Promise.allSettled([...inflight]);
      deps.onAnonymousSessionEnd?.(active);
    }
  }
}
