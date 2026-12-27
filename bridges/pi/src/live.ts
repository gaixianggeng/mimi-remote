import { existsSync } from "node:fs";
import type { ThreadItem } from "@mimi/appserver-kit/protocol/codex/v2/ThreadItem.ts";
import type { Turn } from "@mimi/appserver-kit/protocol/codex/v2/Turn.ts";
import { ErrorCode, notificationFrame, RpcError } from "@mimi/appserver-kit/rpc/frames.ts";
import type { Session } from "@mimi/appserver-kit/session/session.ts";
import type { SessionRegistry } from "@mimi/appserver-kit/session/registry.ts";
import { base, promptStartTimeoutMs } from "./registration.ts";
import { Driver } from "./driver.ts";
import { finish, history, inputSignature, lookup, messageItem, modelInfo, newTurn, receipts, recordContinuation, textOf, toolItem, unconfirmedReply, updateReceipt, type Receipt, type Wire } from "./history.ts";

export class LiveSession {
  readonly subscribers = new Set<Session>();
  onDiscover?: () => void;
  driver?: Driver;
  turn?: Turn;
  leaf?: string | null;
  selectedBranch?: string;
  writerBranch?: string;
  model?: ReturnType<typeof modelInfo>;
  private opening?: Promise<void>;
  private submission?: Promise<Wire>;
  private submittingId?: string;
  private signature?: string;
  private onStart?: (id?: string) => void;
  private pending = new Map<Receipt, string | null>();
  private failed = false;
  private assistantId?: string;
  private assistantBytes = 0;

  constructor(readonly id: string, private pi: string, private registry: SessionRegistry) {}

  async connect(expectedBranch?: string) {
    while (this.opening) await this.opening;
    // A custom entry can commit a /tree selection without emitting a turn.
    if (this.selectedBranch && this.driver?.terminal && !this.turn && expectedBranch === undefined) {
      const driver = this.driver;
      const state = await driver.call("get_state");
      if (driver === this.driver && !this.turn && this.selectedBranch !== state.selectedBranch) {
        this.updateSelection(state);
        this.emit("_mimi/pi/branchChanged", {});
      }
    }
    if (this.driver || (expectedBranch === undefined && !existsSync(`${base(this.id)}.sock`))) return;
    this.opening = this.open(expectedBranch).finally(() => { this.opening = undefined; });
    return this.opening;
  }

  private async open(expectedBranch?: string) {
    const record = lookup(this.id);
    const link = await Driver.open(this.pi, record, expectedBranch, (event) => this.event(event), (driver) => {
      if (driver !== this.driver) return;
      this.driver = undefined;
      this.leaf = undefined;
      const previousBranch = this.selectedBranch ? undefined : this.writerBranch;
      this.writerBranch = undefined;
      void this.restoreModel(previousBranch);
      // An uncommitted /tree selection lives only in the TUI. On exit Pi
      // resumes the last persisted entry, so the phone must do the same.
      if (this.selectedBranch) {
        this.selectedBranch = undefined;
        this.emit("_mimi/pi/branchChanged", {});
      }
      this.onStart?.();
      if (this.turn) this.settle("failed", unconfirmedReply);
      else this.status();
    });
    if (!link) return;
    this.driver = link.driver;
    this.updateSelection(link.state);
    if (!link.driver.terminal) this.writerBranch = link.rpcBranch;
    this.setModel(modelInfo(link.state.model, "live"));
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

  private updateSelection(state: Wire) {
    this.leaf = state.leafId;
    this.selectedBranch = state.selectedBranch;
    if (this.driver?.terminal) this.writerBranch = state.writerBranch;
  }

  private discover() {
    this.onDiscover?.();
    this.onDiscover = undefined;
  }

  private setModel(model: typeof this.model) {
    this.model = model;
    this.emit("_mimi/pi/modelChanged", { piModel: model ?? null });
  }

  private async restoreModel(previousBranch?: string) {
    if (!this.subscribers.size) return;
    let snapshot;
    try { snapshot = await history(lookup(this.id)); } catch { /* No confirmed model. */ }
    if (this.driver) return;
    this.setModel(snapshot?.model);
    if (previousBranch && snapshot && previousBranch !== snapshot.branch.id) {
      this.emit("_mimi/pi/branchChanged", {});
    }
  }

  private emit(method: string, params: Wire) {
    const frame = notificationFrame(method, { threadId: this.id, ...params });
    for (const subscriber of this.subscribers) subscriber.publish(frame);
  }

  // Merely attaching, changing the visible branch, or releasing a writer
  // does not constitute new activity in the conversation.
  status(activity?: number) {
    const status = this.turn ? { type: "active", activeFlags: [] } : { type: "idle" };
    this.registry.publishAll(notificationFrame("thread/status/changed", {
      threadId: this.id, status, updatedAt: activity === undefined ? undefined : activity / 1000,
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
    const committedFork = this.selectedBranch && event.type === "agent_settled";
    const metadata = event.type === "session_info_changed" || event.type === "model_select";
    if (event.type === "model_select" || event.type === "session_tree") this.setModel(modelInfo(event.model, "live"));
    if (event.type === "session_tree" || event.type === "agent_settled" || (metadata && !this.turn)) {
      const changed = this.selectedBranch !== event.selectedBranch;
      this.updateSelection(event);
      if (event.type === "session_tree" || (metadata && changed)) {
        this.emit("_mimi/pi/branchChanged", {});
        this.status();
      }
    }
    if (event.type === "message_start" && msg.role === "user") {
      // Only the owning writer can associate a phone request with a turn.
      // iOS needs that ID on started itself to advance its permission queue.
      const match = this.turn ? textOf(msg).trim() : null;
      const receipt = this.driver?.terminal ? undefined : [...this.pending].find(([, prompt]) => prompt === match)?.[0];
      const clientUserMessageId = event.clientId ?? receipt?.id;
      if (!this.turn) {
        this.turn = newTurn(msg.timestamp);
        this.emit("turn/started", { turn: { ...this.turn, items: [] }, clientUserMessageId });
        this.status(msg.timestamp);
      } else if (!this.driver?.terminal) {
        // The retry window is finite. Keep RPC steers with their turn
        // after older client IDs have rotated out, as the TUI writer does.
        recordContinuation(this.id, msg.timestamp, Number(this.turn.id));
      }
      if (receipt) {
        this.pending.delete(receipt);
        receipt.timestamp = msg.timestamp;
        receipt.turn = this.turn.id;
        updateReceipt(this.id, receipt);
      }
      this.item(messageItem(msg, clientUserMessageId), true);
      this.discover();
      if (clientUserMessageId === this.submittingId) this.onStart?.(this.turn.id);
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
        if (committedFork) this.emit("_mimi/pi/branchChanged", {});
        break;
    }
  }

  private settle(status: Turn["status"], failure?: string) {
    if (!this.turn) return;
    const completed = failure === undefined ? Date.now() : undefined;
    finish(this.turn, status, completed, failure);
    this.emit("turn/completed", { turn: { ...this.turn, items: [] } });
    this.turn = undefined;
    this.assistantId = undefined;
    this.pending.clear();
    this.failed = false;
    this.status(completed);
    // An input hook can settle its own turn before acknowledging our prompt.
    if (!this.submission) this.releaseRPC();
  }

  private releaseRPC() {
    if (!this.driver || this.driver.terminal) return;
    // The RPC process is the sole writer until exit, even after agent_settled.
    // A fast follow-up must wait, not write into its closing stdin or socket.
    const previousBranch = this.writerBranch;
    this.writerBranch = undefined;
    this.opening = this.driver.close().then(() => this.restoreModel(previousBranch))
      .finally(() => { this.opening = undefined; });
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
    const branch = steer ? undefined : params.piBranchId ?? "root";
    this.submission = this.send(message, clientId, signature, branch, params.expectedTurnId)
      .finally(() => {
        this.submission = undefined;
        if (!this.turn) this.releaseRPC();
      });
    return this.submission;
  }

  private async send(message: string, id: string, signature: string, branch: string | undefined, expected?: string) {
    const steer = branch === undefined;
    const prior = receipts(this.id).find((receipt) => receipt.id === id);
    const response = async (turnId: string) => {
      if (steer) return { turnId };
      // A receipt confirms dispatch, not a successful completion. A retry can
      // arrive after reconnecting, after another turn, or on a different leaf.
      const turn = this.turn?.id === turnId ? this.turn
        : (await history(lookup(this.id), this.selectedBranch ? this.leaf : undefined))
          .turns.find((item) => item.id === turnId);
      if (!turn) throw new RpcError(ErrorCode.internalError, "Pi 已接收消息，请在电脑上核对原分支的回合状态");
      return { turn: { ...turn, items: [] } };
    };
    if (prior) {
      if (prior.signature !== signature) throw RpcError.invalidParams("Pi 消息 ID 已用于其他输入");
      if (!prior.turn) throw new RpcError(ErrorCode.internalError, "Pi 消息已提交，请刷新历史确认结果");
      return response(prior.turn);
    }
    await this.connect(branch);
    const driver = this.driver;
    if (!driver || (steer ? !this.turn || expected !== this.turn.id : !!this.turn)) {
      throw RpcError.invalidParams("Pi 回合状态已变更，请刷新后重试");
    }
    // Persist before dispatch: after an ambiguous failure, reload rather than
    // execute the same prompt (and potentially the same tool) twice.
    const receipt: Receipt = { id, signature, turn: "" };
    if (!driver.terminal) {
      updateReceipt(this.id, receipt);
      if (steer) this.pending.set(receipt, message.trim());
    }
    let timer: ReturnType<typeof setTimeout> | undefined;
    const started = new Promise<string | undefined>((resolve) => {
      if (steer) resolve(expected);
      else this.onStart = resolve;
    });
    try {
      const result = await driver.call(steer ? "steer" : "prompt", {
        message, turnId: expected, clientId: driver.terminal ? id : undefined,
        piBranchId: driver.terminal ? branch : undefined,
      });
      if (result.disposition === "handled") throw new RpcError(ErrorCode.internalError, "Pi 扩展已处理输入，未启动回合");
      // Pi 先停止消费队列，再等扩展完成才通知 agent_settled。处于这段间隙的 RPC
      // 仍会返回 queued，只有实际投递或仍在运行的原回合能确认接收。
      if (steer && !driver.terminal && !receipt.turn) {
        const state = this.turn?.id === expected ? await driver.call("get_state").catch(() => undefined) : undefined;
        if (!receipt.turn && (state?.isStreaming !== true || driver !== this.driver || this.turn?.id !== expected)) {
          throw new RpcError(ErrorCode.internalError, "未确认 Pi 追加指令送达，请先检查历史");
        }
      }
      // RPC acknowledges a single new run before its first user event. Input
      // hooks may rewrite that message or start independent work before ACK.
      if (!driver.terminal && !steer && result.disposition === "started") this.pending.set(receipt, null);
      // Start waiting after dispatch so the terminal's reservation expires
      // before the caller can submit a new prompt following a timeout.
      if (!steer) timer = setTimeout(() => this.onStart?.(), promptStartTimeoutMs);
      const turnId = await started;
      if (!turnId) throw new RpcError(ErrorCode.internalError, "未确认 Pi 是否开始回复，请先检查电脑端状态");
      if (!driver.terminal && !steer && !receipt.turn) {
        receipt.turn = turnId;
        updateReceipt(this.id, receipt);
      }
      return response(turnId);
    } catch (error) {
      // 仅 RPC 明确拒绝且尚未观察到执行时，允许原消息修复配置后重试。
      this.pending.delete(receipt);
      if (!driver.terminal && !receipt.turn && driver === this.driver && error instanceof RpcError && error.code === ErrorCode.invalidParams) {
        updateReceipt(this.id, receipt, "remove");
      }
      throw error;
    } finally {
      clearTimeout(timer);
      this.onStart = undefined;
    }
  }
}
