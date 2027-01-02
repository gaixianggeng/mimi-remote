import { spawn } from "node:child_process";
import type { SpawnOptions } from "@anthropic-ai/claude-agent-sdk";

/** 每个 query 独有。进程退出后，后续 query 无法再消费这一代的消息。 */
class QueryInput {
  readonly queued = new Set<string>();
  readonly interrupts = new Set<Set<string>>();
  queuedTurns = 0;
}

/**
 * SDK 等待进程退出有时间上限。保留自己启动的进程，直到收到真实 exit。
 * pump 先结束、登记提前消失或已经从 SDK 收到 close 都不能替代 exit。
 */
export class QueryLifecycle {
  private readonly exits = new Set<Promise<void>>();
  private readonly children = new Set<number>();
  private input?: QueryInput;
  writesLost = false;

  get draining(): boolean {
    return this.exits.size > 0;
  }

  get pendingInput(): boolean {
    const input = this.input;
    return !!input && (input.queued.size > 0 || input.queuedTurns > 0 || input.interrupts.size > 0);
  }

  beginQuery() {
    this.input ??= new QueryInput();
  }

  /** 无子进程时由 pump 收尾；若 pump 先结束，仍须保留队列直到最后一个 exit。 */
  retireInputIfDrained() {
    if (!this.draining) this.input = undefined;
  }

  /** 结果可以早于中断回执。只在回执在途时保留已吸收的消息，防止旧回执复活它们。 */
  async interrupt(send: () => Promise<{ still_queued?: string[] } | void>) {
    const input = this.input;
    const consumed = new Set<string>();
    input?.interrupts.add(consumed);
    try {
      const receipt = await send();
      if (!input || this.input !== input) return;
      for (const id of receipt?.still_queued ?? []) if (!consumed.has(id)) input.queued.add(id);
    } finally {
      input?.interrupts.delete(consumed);
    }
  }

  result(ids: string[], queuedTurns: unknown) {
    const input = this.input;
    if (!input) return;
    if (typeof queuedTurns === "number") input.queuedTurns = queuedTurns;
    for (const id of ids) {
      input.queued.delete(id);
      for (const consumed of input.interrupts) consumed.add(id);
    }
  }

  owns(pid: number): boolean {
    return this.children.has(pid);
  }

  spawn(options: SpawnOptions, ownPids: Set<number>, stderr?: (line: string) => void) {
    const { command, args, cwd, env, signal } = options;
    const child = spawn(command, args, { cwd, env, signal, windowsHide: true, stdio: ["pipe", "pipe", "pipe"] });
    child.stderr.setEncoding("utf8");
    child.stderr.on("data", (line: string) => stderr?.(line));
    child.stderr.on("error", () => {});
    const pid = child.pid;
    if (pid !== undefined) {
      ownPids.add(pid);
      this.children.add(pid);
      const exited = new Promise<void>((resolve) => child.once("exit", () => {
        this.children.delete(pid);
        ownPids.delete(pid);
        this.exits.delete(exited);
        this.retireInputIfDrained();
        resolve();
      }));
      this.exits.add(exited);
    }
    return child;
  }

  async waitForExit() {
    await Promise.all(this.exits);
  }
}
