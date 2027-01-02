import { randomUUID } from "node:crypto";
import type { RequestContext } from "../server/router.ts";
import { RpcError } from "../rpc/frames.ts";
import type { ThreadRuntime } from "./threadRuntime.ts";
import { strictHolderState } from "./holders.ts";

export function refused(reason: string) {
  return new RpcError(-32602, "Claude 会话尚未安全交接。请刷新后重试。", { accepted: false, reason });
}

interface Reservation extends RequestContext {
  id: string;
  timer?: ReturnType<typeof setTimeout>;
}

export interface PrepareRequest {
  threadId: string;
  revision: string;
  turnId?: string;
  target: "desktop" | "terminal";
  cwd: string;
}

export interface HandoffHost {
  get(threadId: string): ThreadRuntime | undefined;
  ownPids: ReadonlySet<number>;
  hasPendingRequest(threadId: string): boolean;
}

/** 每个线程单独保留。先同步占位，再做任何异步检查；同一连接用随机保留号结束。 */
export class HandoffManager {
  private readonly holds = new Map<string, Reservation>();
  private readonly writers = new Map<string, number>();
  private readonly coldRevision = randomUUID();

  constructor(
    private readonly host: HandoffHost,
    private readonly timeoutMs = 8_000,
    private readonly holdMs = 20_000,
  ) {}

  isHeld(threadId: string): boolean {
    return this.holds.has(threadId);
  }

  assertWritable(threadId: string) {
    if (this.isHeld(threadId)) throw refused("handoff_in_progress");
  }

  async write<T>(threadId: string, action: () => Promise<T>): Promise<T> {
    this.assertWritable(threadId);
    this.writers.set(threadId, (this.writers.get(threadId) ?? 0) + 1);
    try {
      return await action();
    } finally {
      const left = this.writers.get(threadId)! - 1;
      if (left) this.writers.set(threadId, left);
      else this.writers.delete(threadId);
    }
  }

  state(threadId: string) {
    const runtime = this.host.get(threadId);
    return {
      revision: runtime?.handoffRevision ?? this.coldRevision,
      interruptibleTurnId: runtime?.interruptibleTurnId ?? null,
      reserved: this.isHeld(threadId),
      ...(runtime?.handoffState ?? {
        queryState: "closed", backgroundTaskCount: 0, pendingInput: false, continuing: false, writesLost: false,
      }),
    };
  }

  async prepare(request: PrepareRequest, context: RequestContext, verifyRecord: () => Promise<void>) {
    const { threadId, revision, turnId } = request;
    this.assertWritable(threadId);
    if (this.writers.has(threadId)) throw refused("handoff_busy");
    const reservation: Reservation = { ...context, id: randomUUID() };
    this.holds.set(threadId, reservation);
    const deadline = performance.now() + this.timeoutMs;
    const runtime = this.host.get(threadId);
    const check = () => {
      if (!context.session.isCurrent(context.generation)) throw refused("handoff_disconnected");
      if (performance.now() >= deadline || this.holds.get(threadId) !== reservation) {
        throw refused(runtime?.handoffState.backgroundTaskCount ? "background_tasks" : "handoff_timeout");
      }
      if (revision !== this.state(threadId).revision || this.host.get(threadId) !== runtime) throw refused("handoff_changed");
    };
    const checkHolders = async () => {
      const status = await strictHolderState(threadId, this.host.ownPids);
      if (status !== "free") throw refused(status === "external" ? "owned_elsewhere" : "holder_unknown");
      check();
    };
    const release = async () => {
      check();
      await verifyRecord();
      await checkHolders();
      if (runtime?.cwd !== undefined && runtime.cwd !== request.cwd) throw refused("handoff_changed");
      if (runtime?.activeTurnId !== turnId || runtime?.interruptibleTurnId !== turnId) throw refused("handoff_changed");
      if (runtime?.handoffState.pendingInput) throw refused("queued_input");
      if (runtime?.handoffState.writesLost) throw refused("transcript_unavailable");
      // SDK 未声明单任务停止控件时，普通中断也会停止后台代理。先让已知任务自然结束，
      // 不为 Mac 交接改变所有客户端的 interrupt 语义。任务等待与后续收尾共用一个期限。
      if (turnId && runtime) {
        while (runtime.handoffState.backgroundTaskCount) {
          await new Promise((resolve) => setTimeout(resolve, 40));
          check();
          if (!runtime.handoffState.backgroundTaskCount) {
            await verifyRecord();
            await checkHolders();
          }
        }
        if (runtime.handoffState.pendingInput) throw refused("queued_input");
        if (runtime.handoffState.writesLost) throw refused("transcript_unavailable");
        if (runtime.activeTurnId || runtime.lastResultTurnId !== turnId) await runtime.interruptForHandoff(turnId);
      }
      // 结束事件只证明目标回合收尾。后台任务的完成通知还能开启下一轮。
      while (runtime) {
        check();
        const state = runtime.handoffState;
        if (state.writesLost) throw refused("transcript_unavailable");
        if (state.pendingInput) throw refused("queued_input");
        if (!runtime.isBusy() && !state.backgroundTaskCount && !state.continuing && !this.host.hasPendingRequest(threadId)) {
          if (turnId && runtime.lastResultTurnId !== turnId) throw refused("handoff_changed");
          await runtime.closeForHandoff();
          break;
        }
        await new Promise((resolve) => setTimeout(resolve, 40));
      }
      check();
      await verifyRecord();
      await checkHolders();
      if (runtime?.handoffState.writesLost) throw refused("transcript_unavailable");
      if (runtime && (!runtime.releasedForHandoff || this.host.hasPendingRequest(threadId))) throw refused("handoff_busy");
    };
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      await Promise.race([
        release(),
        new Promise<never>((_, reject) => {
          timer = setTimeout(() => reject(refused(runtime?.handoffState.backgroundTaskCount ? "background_tasks" : "handoff_timeout")), this.timeoutMs);
        }),
      ]);
      check();
      reservation.timer = setTimeout(() => this.holds.delete(threadId), this.holdMs);
      reservation.timer.unref?.();
      return { released: true, handoffId: reservation.id, holdMs: this.holdMs };
    } catch (error) {
      this.holds.delete(threadId);
      throw error instanceof RpcError ? error : refused("handoff_failed");
    } finally {
      clearTimeout(timer);
    }
  }

  finish(threadId: string, handoffId: string, context: RequestContext) {
    const held = this.holds.get(threadId);
    if (!held?.timer || held.id !== handoffId || held.session !== context.session ||
        held.generation !== context.generation || !context.session.isCurrent(context.generation)) {
      throw refused("handoff_expired");
    }
    clearTimeout(held.timer);
    this.holds.delete(threadId);
    return { finished: true };
  }
}
