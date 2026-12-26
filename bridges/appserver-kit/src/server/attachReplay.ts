import type { Writable } from "node:stream";
import type { SequencedFrame } from "../session/ring.ts";
import type { DeliveryQueue } from "../session/session.ts";

// 首帧是 agentd 的本地 attach，手机的 initialize 要等 attach 应答后才会被转发。
// 观察者可以只 attach 而不发业务请求，任何等待都必须有截止时间。
const HANDSHAKE_GRACE_MS = 1_000;
const FIRST_PAGE_GRACE_MS = 1_500;
const FIRST_PAGE_PENDING_MS = 5_000;
const BATCH_BYTES = 32 * 1024;
const BATCH_FRAMES = 32;

// attach 时最多有一个 2048 帧 / 16 MiB 的环。允许再积压同等规模的实时通知。
// 慢端突破此界限时显式断开，不在连接内部静默跳帧或推进消费游标。
const MAX_PENDING_BYTES = 32 * 1024 * 1024;
const MAX_PENDING_FRAMES = 4_096;

interface Pending {
  bytes: number;
  send: () => void;
}

/**
 * 仅在有积压的具名连接启动期间使用。按 FIFO 保留历史、审批快照及后续实时事件。
 * 只有握手和首个列表响应允许提前发送。恢复会话的响应必须排在旧事件之后。
 */
export class AttachReplay implements DeliveryQueue {
  static needed(backlog: readonly SequencedFrame[]): boolean {
    // 足够小、可以一批发完的尾部仍即时补发，避免给健康连接和审批引入额外等待。
    return backlog.length > BATCH_FRAMES || backlog.reduce((total, item) => total + item.bytes, 0) > BATCH_BYTES;
  }

  private readonly pending: Pending[] = [];
  private bytes = 0;
  private firstListSeen = false;
  private phase: "attach" | "initialized" | "listing" | "streaming" | "done" = "attach";
  private timer?: ReturnType<typeof setTimeout>;
  readonly done: Promise<void>;
  private resolve!: () => void;

  constructor(private readonly output: Writable, private readonly detach: () => void) {
    this.done = new Promise((resolve) => { this.resolve = resolve; });
    this.output.once("close", this.disconnect);
    this.arm(HANDSHAKE_GRACE_MS);
  }

  enqueue(bytes: number, send: () => void): void {
    if (this.phase === "done") return send();
    if (this.pending.length >= MAX_PENDING_FRAMES || this.bytes + bytes > MAX_PENDING_BYTES) {
      this.disconnect();
      this.output.destroy();
      return;
    }
    this.pending.push({ bytes, send });
    this.bytes += bytes;
  }

  /** 按请求到达顺序预留优先权，避免并发分页中抢先结束的后页越过历史。 */
  prioritizeReply(method: string): boolean {
    if (method === "initialize") return true;
    if (method === "thread/list") {
      if (this.firstListSeen) return false;
      this.firstListSeen = true;
      if (this.phase === "attach" || this.phase === "initialized") {
        this.phase = "listing";
        this.arm(FIRST_PAGE_PENDING_MS);
      }
      return true;
    }
    // 直接恢复会话或写请求不等列表宽限期。审批可能是请求完成的前置条件，
    // 因此在分派时开始排空，不能等处理器返回后再发待审批通知。
    this.startStreaming();
    return false;
  }

  afterPriorityReply(method: string): void {
    if (method === "initialize" && this.phase === "attach") {
      this.phase = "initialized";
      this.arm(FIRST_PAGE_GRACE_MS);
    } else if (method === "thread/list") {
      this.startStreaming();
    }
  }

  private startStreaming(): void {
    if (this.phase === "done" || this.phase === "streaming") return;
    this.phase = "streaming";
    this.arm(0);
  }

  // 输入是有限的 stdio 管道时，EOF 后不再等待下一次请求。
  finish(): Promise<void> {
    this.startStreaming();
    return this.done;
  }

  // 输出失效时立即退休这一代，避免同一轮的后续通知推进未投递的游标。
  private disconnect = (): void => {
    this.cancel();
    this.detach();
  };

  cancel = (): void => {
    if (this.phase === "done") return;
    this.phase = "done";
    clearTimeout(this.timer);
    this.output.off("close", this.disconnect);
    this.output.off("drain", this.flush);
    this.pending.length = 0;
    this.resolve();
  };

  private arm(delay: number): void {
    clearTimeout(this.timer);
    this.timer = setTimeout(this.flush, delay);
  }

  private flush = (): void => {
    if (this.phase === "done") return;
    this.phase = "streaming";
    let written = 0;
    let count = 0;
    while (this.pending.length > 0) {
      if (this.output.destroyed || this.output.writableEnded) return this.disconnect();
      if (this.output.writableNeedDrain) {
        this.output.once("drain", this.flush);
        return;
      }
      if (written >= BATCH_BYTES || count >= BATCH_FRAMES) {
        this.arm(0);
        return;
      }
      const item = this.pending.shift()!;
      this.bytes -= item.bytes;
      written += item.bytes;
      count += 1;
      item.send();
    }
    this.cancel();
  };
}
