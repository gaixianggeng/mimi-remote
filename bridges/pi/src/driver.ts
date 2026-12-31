import { spawn } from "node:child_process";
import { once } from "node:events";
import { existsSync, realpathSync } from "node:fs";
import { createConnection } from "node:net";
import type { Readable, Writable } from "node:stream";
import { ErrorCode, RpcError } from "@mimi/appserver-kit/rpc/frames.ts";
import { readLines } from "@mimi/appserver-kit/rpc/lines.ts";
import { base, claim, recoverTerminal, register, type Registration } from "./registration.ts";
import { history, lookup, type Wire } from "./history.ts";

// The TUI extension exports the same four commands as the CLI's stdio RPC.
// Losing a connection never retries a prompt on another process.
export class Driver {
  private next = 0;
  private pending = new Map<number, (response?: Wire) => void>();
  private closed = false;
  private constructor(private output: Writable, readonly terminal: boolean, readonly close: () => Promise<void>) {}

  static async open(pi: string, record: Registration, expectedBranch: string | undefined,
                    event: (data: Wire) => void, ended: (driver: Driver) => void) {
    const socketPath = `${base(record.id)}.sock`;
    let driver: Driver;
    let rpcBranch: string | undefined;
    let input: Readable;
    // get_state can name a file before Pi has accepted its first message.
    // Pin the path only after materialization; never recreate a lost transcript.
    let candidate: string | undefined;
    function registerSavedFile() {
      if (!candidate || !existsSync(candidate)) return;
      register({ ...record, file: candidate });
      candidate = undefined;
    }
    let socket = existsSync(socketPath) ? createConnection(socketPath) : undefined;
    if (socket) {
      try {
        await once(socket, "connect");
      } catch (error) {
        socket.destroy();
        if (expectedBranch === undefined) return;
        if ((error as NodeJS.ErrnoException).code !== "ECONNREFUSED" || !recoverTerminal(record.id)) {
          throw RpcError.invalidParams("Pi 终端连接不可用，请在电脑上检查会话");
        }
        socket = undefined;
      }
    }
    if (socket) {
      const terminal = socket;
      driver = new Driver(terminal, true, async () => { terminal.destroy(); });
      input = terminal;
    } else {
      if (expectedBranch === undefined) return;
      const lease = await claim(record.id, "rpc", (socket) => socket.destroy()).catch(() => {
        throw RpcError.invalidParams("Pi 会话正由其他进程打开或不可用，请刷新后重试");
      });
      try {
        record = lookup(record.id, record.cwd);
        const args = ["--mode", "rpc", "--offline", "--no-approve"];
        if (record.file) {
          if (!existsSync(record.file)) throw RpcError.invalidParams("Pi 原会话尚未保存或文件已移走，请回到电脑重新打开");
          args.push("--session", record.file);
        } else {
          args.push("--session-id", record.nativeId);
        }
        // A TUI can exit between the last page read and this writer lease.
        const { branch } = await history(record);
        rpcBranch = branch.id;
        if (branch.id !== expectedBranch && branch.from !== expectedBranch) {
          throw RpcError.invalidParams("Pi 历史分支已变更，请刷新后重试");
        }
        const proc = spawn(pi, args, { cwd: record.cwd, stdio: ["pipe", "pipe", "ignore"] });
        proc.once("error", () => proc.stdout.destroy());
        const released = new Promise<void>((resolve) => {
          proc.once("close", () => {
            try { registerSavedFile(); } catch { /* The native file remains recoverable from Pi. */ }
            lease.close(() => resolve());
          });
        });
        input = proc.stdout;
        driver = new Driver(proc.stdin, false, () => {
          if (proc.stdin.writableEnded) return released;
          proc.stdin.end();
          const timer = setTimeout(() => proc.kill("SIGTERM"), 2000);
          timer.unref();
          return released.finally(() => clearTimeout(timer));
        });
      } catch (error) {
        lease.close();
        throw error;
      }
    }
    driver.output.on("error", () => input.destroy());
    void driver.consume(input, (frame) => {
      registerSavedFile();
      event(frame);
    }).catch(() => driver.close()).finally(() => {
      driver.closed = true;
      for (const resolve of driver.pending.values()) resolve();
      ended(driver);
    });
    try {
      const state = await driver.call("get_state");
      if (state.sessionId !== record.nativeId || !state.sessionFile ||
          (record.file && record.file !== state.sessionFile) ||
          (driver.terminal && realpathSync(state.cwd) !== record.cwd) || driver.closed) {
        throw RpcError.invalidParams("Pi 的会话或目录已改变，请刷新");
      }
      // 旧终端能执行 prompt 却不会登记回执，不能在断线后安全判断是否已经执行。
      if (driver.terminal && state.promptReceipts !== true) {
        throw RpcError.invalidParams("请同步更新 Mimi 的 Pi 终端扩展并重新打开会话");
      }
      if (!driver.terminal && !record.file) {
        candidate = state.sessionFile;
        registerSavedFile();
      }
      return { driver, state, rpcBranch };
    } catch (error) {
      await driver.close();
      throw error;
    }
  }

  private async consume(input: Readable, event: (data: Wire) => void) {
    for await (const line of readLines(input)) {
      if (line.type !== "line") throw new Error("Pi event too large");
      const frame = JSON.parse(line.text);
      if (frame.type === "response") {
        this.pending.get(frame.id)?.(frame);
      } else if (frame.type === "extension_ui_request") {
        // A headless process cannot answer user dialogs. Never auto-approve.
        this.output.write(`${JSON.stringify({ type: "extension_ui_response", id: frame.id, cancelled: true })}\n`);
      } else event(frame);
    }
  }

  call(type: string, fields: Wire = {}): Promise<Wire> {
    if (this.closed) throw RpcError.invalidParams("Pi 已断开，请刷新会话");
    const id = ++this.next;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => this.pending.get(id)?.(), 10000);
      this.pending.set(id, (response) => {
        clearTimeout(timer);
        this.pending.delete(id);
        if (response?.success === true) resolve(response.data ?? {});
        else if (response?.data?.branchChanged) reject(RpcError.invalidParams("Pi 历史分支已变更，请刷新后重试"));
        else if (response?.success === false) reject(RpcError.invalidParams("Pi 拒绝了操作，请检查电脑端会话状态"));
        else reject(new RpcError(ErrorCode.internalError, "Pi 未确认操作，请检查电脑端会话状态"));
      });
      this.output.write(`${JSON.stringify({ id, type, ...fields })}\n`);
    });
  }
}
