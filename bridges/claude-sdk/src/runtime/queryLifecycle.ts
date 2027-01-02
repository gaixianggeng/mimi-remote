import { spawn } from "node:child_process";
import type { SpawnOptions } from "@anthropic-ai/claude-agent-sdk";

/**
 * SDK 等待进程退出有时间上限。保留自己启动的进程，直到收到真实 exit。
 * pump 先结束、登记提前消失或已经从 SDK 收到 close 都不能替代 exit。
 */
export class QueryLifecycle {
  private readonly exits = new Set<Promise<void>>();
  private readonly children = new Set<number>();
  private readonly queued = new Set<string>();
  private readonly interrupts = new Set<Set<string>>();
  private queuedTurns = 0;
  writesLost = false;

  get draining(): boolean {
    return this.exits.size > 0;
  }

  get pendingInput(): boolean {
    return this.queued.size > 0 || this.queuedTurns > 0 || this.interrupts.size > 0;
  }

  /** 结果可以早于中断回执。只在回执在途时保留已吸收的消息，防止旧回执复活它们。 */
  async interrupt(send: () => Promise<{ still_queued?: string[] } | void>) {
    const consumed = new Set<string>();
    this.interrupts.add(consumed);
    try {
      const receipt = await send();
      for (const id of receipt?.still_queued ?? []) if (!consumed.has(id)) this.queued.add(id);
    } finally {
      this.interrupts.delete(consumed);
    }
  }

  result(ids: string[], queuedTurns: unknown) {
    if (typeof queuedTurns === "number") this.queuedTurns = queuedTurns;
    for (const id of ids) {
      this.queued.delete(id);
      for (const consumed of this.interrupts) consumed.add(id);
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
        resolve();
      }));
      this.exits.add(exited);
      void exited.then(() => this.exits.delete(exited));
    }
    return child;
  }

  async waitForExit() {
    await Promise.all(this.exits);
  }
}
