import { existsSync } from "node:fs";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { ErrorCode, notificationFrame, RpcError } from "@mimi/appserver-kit/rpc/frames.ts";
import type { Session } from "@mimi/appserver-kit/session/session.ts";
import type { SessionRegistry } from "@mimi/appserver-kit/session/registry.ts";
import { base, promptStartTimeoutMs } from "./registration.ts";
import { Driver } from "./driver.ts";
import { finish, history, inputSignature, lookup, messageItem, newTurn, receipts, textOf, toolItem, updateReceipt, type Receipt, type Wire } from "./history.ts";

export class LiveSession {
  readonly subscribers = new Set<Session>();
  onDiscover?: () => void;
  driver?: Driver;
  turn?: Turn;
  leaf?: string | null;
  private opening?: Promise<void>;
  private submission?: Promise<Wire>;
  private submittingId?: string;
  private signature?: string;
  private onStart?: (id?: string) => void;
  private pending = new Map<Receipt, string>();
  private failed = false;
  private assistantId?: string;
  private assistantBytes = 0;

  constructor(readonly id: string, private pi: string, private registry: SessionRegistry) {}

  async connect(mobile = false) {
    while (this.opening) await this.opening;
    if (this.driver || (!mobile && !existsSync(`${base(this.id)}.sock`))) return;
    this.opening = this.open(mobile).finally(() => { this.opening = undefined; });
    return this.opening;
  }

  private async open(mobile: boolean) {
    const record = lookup(this.id);
    const link = await Driver.open(this.pi, record, mobile, (event) => this.event(event), (driver) => {
      if (driver !== this.driver) return;
      this.driver = undefined;
      this.leaf = undefined;
      this.onStart?.();
      if (this.turn) this.settle("failed");
      else this.status();
    });
    if (!link) return;
    this.driver = link.driver;
    this.leaf = link.state.leafId;
    if (link.driver.terminal && (link.state.running || (this.leaf && record.file && existsSync(record.file)))) this.discover();
    if (link.state.running && !this.turn) {
      const turn = newTurn(link.state.running);
      this.turn = turn;
      // Restore the stream cursor before the asynchronous transcript read:
      // the next token may arrive while history is still being loaded.
      if (link.state.partial) {
        const item = messageItem(link.state.partial);
        this.assistantId = item.id;
        this.assistantBytes = Buffer.byteLength(textOf(link.state.partial));
        turn.items.push(item);
      }
      const snapshot = await history(record, this.leaf);
      if (this.turn !== turn) return;
      const prior = snapshot.turns.find((t) => t.id === turn.id);
      if (prior) turn.items.unshift(...prior.items);
      else if (link.state.user) turn.items.unshift(messageItem(link.state.user));
    }
    this.status();
  }

  private discover() {
    this.onDiscover?.();
    this.onDiscover = undefined;
  }

  private emit(method: string, params: Wire) {
    const frame = notificationFrame(method, { threadId: this.id, ...params });
    for (const subscriber of this.subscribers) subscriber.publish(frame);
  }

  status() {
    const status = this.turn ? { type: "active", activeFlags: [] } : { type: "idle" };
    this.registry.publishAll(notificationFrame("thread/status/changed", {
      threadId: this.id, status, updatedAt: Math.floor(Date.now() / 1000),
    }), this.subscribers);
  }

  private item(item: ThreadItem, completed: boolean) {
    if (!this.turn) return;
    const i = this.turn.items.findIndex((old) => old.id === item.id);
    if (i < 0) this.turn.items.push(item);
    else this.turn.items[i] = item;
    this.emit(completed ? "item/completed" : "item/started", { turnId: this.turn.id, item: { ...item } });
  }

  private event(event: Wire) {
    const msg = event.message;
    if (event.type === "session_tree" || event.type === "agent_settled") this.leaf = event.leafId;
    if (event.type === "session_tree") this.status();
    if (event.type === "message_start" && msg.role === "user") {
      if (!this.turn) {
        this.turn = newTurn(msg.timestamp);
        this.emit("turn/started", { turn: { ...this.turn, items: [] } });
        this.status();
      }
      // 终端回执由扩展独占写入；仅在本进程持有 RPC 会话时匹配待处理输入。
      const text = textOf(msg).trim();
      const receipt = this.driver?.terminal ? undefined : [...this.pending].find(([, prompt]) => prompt === text)?.[0];
      if (receipt) {
        this.pending.delete(receipt);
        receipt.timestamp = msg.timestamp;
        receipt.turn = this.turn.id;
        updateReceipt(this.id, receipt);
      }
      this.item(messageItem(msg, event.clientId ?? receipt?.id), true);
      this.discover();
      if (!this.driver?.terminal || event.clientId === this.submittingId) this.onStart?.(this.turn.id);
    }
    const turn = this.turn;
    if (!turn) return;
    switch (event.type) {
      case "message_start":
        if (msg.role === "assistant") {
          this.assistantId = `a-${msg.timestamp}`;
          this.assistantBytes = 0;
        }
        break;
      case "message_update": {
        const delta = event.assistantMessageEvent;
        if (delta.type !== "text_delta" || !this.assistantId) return;
        let item = turn.items.find((it) => it.id === this.assistantId);
        if (!item) {
          item = messageItem({ timestamp: this.assistantId.slice(2), content: "" });
          this.item(item, false);
        }
        if (item.type === "agentMessage") item.text += delta.delta;
        this.assistantBytes += Buffer.byteLength(delta.delta);
        this.emit("item/agentMessage/delta", {
          turnId: turn.id, itemId: item.id, delta: delta.delta, utf8End: this.assistantBytes,
        });
        break;
      }
      case "message_end":
        if (msg.role !== "assistant") break;
        if (textOf(msg)) this.item(messageItem(msg), true);
        this.failed = msg.stopReason === "error";
        this.assistantId = undefined;
        break;
      case "tool_execution_start":
        this.item(toolItem(event.toolCallId, event.toolName), false);
        break;
      case "tool_execution_end":
        this.item(toolItem(event.toolCallId, event.toolName, event.result, event.isError), true);
        break;
      case "agent_settled":
        this.settle(event.aborted ? "interrupted" : this.failed ? "failed" : "completed");
        break;
    }
  }

  private settle(status: Turn["status"]) {
    if (!this.turn) return;
    finish(this.turn, status, Date.now());
    this.emit("turn/completed", { turn: { ...this.turn, items: [] } });
    this.turn = undefined;
    this.assistantId = undefined;
    this.pending.clear();
    this.failed = false;
    this.status();
    this.releaseRPC();
  }

  private releaseRPC() {
    if (!this.driver || this.driver.terminal) return;
    // The RPC process is the sole writer until exit, even after agent_settled.
    // A fast follow-up must wait, not write into its closing stdin or socket.
    this.opening = this.driver.close().finally(() => { this.opening = undefined; });
    this.driver = undefined;
    this.leaf = undefined;
  }

  async interrupt(turnId: string) {
    if (!this.driver || !this.turn || this.turn.id !== turnId) throw RpcError.invalidParams("Pi 回合已经结束");
    await this.driver.call("abort", { turnId });
    return {};
  }

  submit(params: Wire, steer: boolean): Promise<Wire> {
    if (!Array.isArray(params.input) || params.input.some((part: Wire) => part.type !== "text" || typeof part.text !== "string")) {
      throw RpcError.invalidParams("Pi 仅接受文本");
    }
    const message = params.input.map((part: Wire) => part.text).join("\n");
    if (!message.trim() || message.trimStart().startsWith("/")) throw RpcError.invalidParams("请发送文本，Pi 命令请在电脑执行");
    const clientId = params.clientUserMessageId;
    if (typeof clientId !== "string" || !clientId || clientId.length > 256) throw RpcError.invalidParams("缺少 Pi 消息 ID");
    const signature = inputSignature(steer, message, params.expectedTurnId);
    if (this.submission) {
      if (clientId === this.submittingId && signature === this.signature) return this.submission;
      throw RpcError.invalidParams("Pi 正在接收上一条消息");
    }
    this.submittingId = clientId;
    this.signature = signature;
    this.submission = this.send(message, clientId, signature, steer, params.expectedTurnId)
      .finally(() => { this.submission = undefined; });
    return this.submission;
  }

  private async send(message: string, id: string, signature: string, steer: boolean, expected?: string) {
    const prior = receipts(this.id).find((receipt) => receipt.id === id);
    const response = (turnId: string) => steer ? { turnId } : { turn: { ...newTurn(Number(turnId)),
      status: this.turn?.id === turnId ? "inProgress" : "completed" } };
    if (prior) {
      if (prior.signature !== signature) throw RpcError.invalidParams("Pi 消息 ID 已用于其他输入");
      if (!prior.turn) throw new RpcError(ErrorCode.internalError, "Pi 消息已提交，请刷新历史确认结果");
      return response(prior.turn);
    }
    await this.connect(!steer);
    const driver = this.driver;
    if (!driver || (steer ? !this.turn || expected !== this.turn.id : !!this.turn)) {
      throw RpcError.invalidParams("Pi 回合状态已变更，请刷新后重试");
    }
    // Persist before dispatch: after an ambiguous failure, reload rather than
    // execute the same prompt (and potentially the same tool) twice.
    const receipt: Receipt = { id, signature, turn: "" };
    if (!driver.terminal) {
      updateReceipt(this.id, receipt);
      this.pending.set(receipt, message.trim());
    }
    let timer: ReturnType<typeof setTimeout> | undefined;
    const started = new Promise<string | undefined>((resolve) => {
      if (steer) resolve(expected);
      else this.onStart = resolve;
    });
    try {
      const result = await driver.call(steer ? "steer" : "prompt", {
        message, turnId: expected, clientId: driver.terminal ? id : undefined,
      });
      if (result.disposition === "handled") throw new RpcError(ErrorCode.internalError, "Pi 扩展已处理输入，未启动回合");
      // Start waiting after dispatch so the terminal's reservation expires
      // before the caller can submit a new prompt following a timeout.
      if (!steer) timer = setTimeout(() => this.onStart?.(), promptStartTimeoutMs);
      const turnId = await started;
      if (!turnId) throw new RpcError(ErrorCode.internalError, "未确认 Pi 是否开始回复，请先检查电脑端状态");
      if (!driver.terminal && !receipt.turn) {
        receipt.turn = turnId;
        updateReceipt(this.id, receipt);
      }
      return response(turnId);
    } catch (error) {
      // 仅 RPC 明确拒绝且尚未观察到执行时，允许原消息修复配置后重试。
      const pending = this.pending.delete(receipt);
      if (pending && driver === this.driver && error instanceof RpcError && error.code === ErrorCode.invalidParams) {
        updateReceipt(this.id, receipt, "remove");
      }
      throw error;
    } finally {
      clearTimeout(timer);
      this.onStart = undefined;
      if (driver === this.driver && !this.turn) this.releaseRPC();
    }
  }
}
