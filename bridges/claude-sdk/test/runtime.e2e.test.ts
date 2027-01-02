// 真实 Agent SDK + 假 Claude CLI（test/support/fake-claude.ts）驱动完整的对话链路：
// 事件序列、审批、提问、中断、引导、重连补发审批、占用检测、运行中切换模型。
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, appendFileSync, chmodSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import type { App } from "../src/app.ts";
import type { OutboundFrame } from "../src/rpc/frames.ts";
import { pidAlive } from "../src/runtime/holders.ts";
import { configureLogging } from "../src/util/logging.ts";
import { Session } from "../src/session/session.ts";

const sandbox = realpathSync(mkdtempSync(path.join(os.tmpdir(), "mimi-adapter-runtime-")));
const configDir = path.join(sandbox, "claude");
const project = path.join(sandbox, "project");
const fakeClaude = path.join(sandbox, "claude-fake");
let app: App;
/** 当前测试里所有已附着的客户端；列表级广播（持有方变化）发给它们每一个。 */
const attachedClients = new Set<Client>();
setDefaultTimeout(30_000);

beforeAll(async () => {
  mkdirSync(project, { recursive: true });
  mkdirSync(path.join(configDir, "sessions"), { recursive: true });
  writeFileSync(fakeClaude, `#!/bin/sh\nexec "${process.execPath}" "${path.join(import.meta.dir, "support", "fake-claude.ts")}" "$@"\n`);
  chmodSync(fakeClaude, 0o755);
  process.env.CLAUDE_CONFIG_DIR = configDir;
  process.env.MIMI_CLAUDE_LEGACY_INDEX = "";
  const { createApp } = await import("../src/app.ts");
  app = createApp({
    stateDir: path.join(sandbox, "state"),
    log: () => {},
    claudeExecutable: () => fakeClaude,
    idleCloseMs: 60_000,
    ownership: { ownershipPollMs: 200, takeoverTimeouts: { interruptGraceMs: 2_000, terminateGraceMs: 2_000, respawnGraceMs: 100 } },
    titleCheckDelaysMs: [0, 300],
    // 与常驻模式的注册表广播同一语义：全部已附着连接，加上不在其中的订阅者，各发一次。
    broadcast: (frame, subscribers) => {
      const delivered = new Set<Session>();
      for (const client of attachedClients) {
        delivered.add(client.session);
        client.session.publish(frame);
      }
      for (const session of subscribers) if (!delivered.has(session)) session.publish(frame);
    },
  });
  // 与常驻模式一致：登记监听从一开始就在，不等第一个订阅。
  app.manager.startOwnershipWatcher();
});

afterAll(async () => {
  await app?.manager.closeAll();
  delete process.env.CLAUDE_CONFIG_DIR;
  rmSync(sandbox, { recursive: true, force: true });
});

/** 模拟一个已 attach 的 iPad 连接：所有出站帧按顺序记录。 */
class Client {
  readonly frames: OutboundFrame[] = [];
  readonly session = new Session(`client-${Math.random()}`);
  generation: number;
  private nextId = 1;

  constructor() {
    this.session.setBusyCheck(() => app.manager.isSessionBusy(this.session));
    this.generation = this.session.attach(undefined, (frame) => this.frames.push(frame), false).generation;
    attachedClients.add(this);
  }

  async call(method: string, params: Record<string, unknown>): Promise<any> {
    const response = await app.router.dispatch({ id: this.nextId++, method, params }, { session: this.session, generation: this.generation });
    this.session.respond(response, this.generation);
    if ("error" in response) {
      const error = new Error(String((response.error as { message: string }).message)) as Error & { data?: unknown; code?: number };
      error.data = (response.error as { data?: unknown }).data;
      error.code = (response.error as { code?: number }).code;
      throw error;
    }
    return response.result;
  }

  async waitFor(predicate: (frame: any) => boolean, timeoutMs = 10_000): Promise<any> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const found = this.frames.find(predicate);
      if (found) return found;
      await Bun.sleep(10);
    }
    throw new Error(`timed out; methods seen: ${this.frames.map((frame) => frame.method ?? `#${String(frame.id)}`).join(", ")}`);
  }

  methods(): string[] {
    return this.frames.map((frame) => String(frame.method ?? "response"));
  }

  turnCompleted(turnId: string) {
    return this.waitFor((frame) => frame.method === "turn/completed" && frame.params.turn.id === turnId);
  }

  answer(request: any, result: unknown) {
    app.manager.handleClientResponse(this.session, this.generation, { id: request.id, result });
  }

  detach() {
    this.session.detach(this.generation);
  }

  reattach(lastSeen: number) {
    const sink: OutboundFrame[] = [];
    const outcome = this.session.attach(
      lastSeen,
      (frame) => {
        sink.push(frame);
        this.frames.push(frame);
      },
      true,
    );
    this.generation = outcome.generation;
    this.session.flushBacklog(outcome.backlog, outcome.generation);
    this.session.sendReplay(outcome.generation);
    return sink;
  }
}

const text = (value: string) => [{ type: "text", text: value, text_elements: [] }];

async function newThread(client: Client): Promise<string> {
  const started = await client.call("thread/start", { cwd: project, model: "fake-a", approvalPolicy: "on-request", sandbox: "workspace-write" });
  expect(started.thread.canAcceptDirectInput).toBe(true);
  return started.thread.id;
}

describe("turn lifecycle", () => {
  test("a turn emits the same event sequence as the old bridge and its ids survive into history", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const { turn } = await client.call("turn/start", { threadId, input: text("hello"), clientUserMessageId: "client-1" });
    expect(turn.status).toBe("inProgress");
    const completed = await client.turnCompleted(turn.id);
    expect(completed.params.turn.status).toBe("completed");

    // 去掉开头 thread/start 的响应；状态与额度通知穿插出现，不参与顺序比较。
    const sequence = client
      .methods()
      .slice(1)
      .filter((method) => !method.startsWith("thread/status") && method !== "account/rateLimits/updated");
    expect(sequence.slice(0, 5)).toEqual(["turn/started", "item/started", "item/completed", "response", "item/started"]);
    expect(sequence.slice(-2)).toEqual(["thread/tokenUsage/updated", "turn/completed"]);
    const user = client.frames.find((frame: any) => frame.method === "item/completed" && frame.params.item.type === "userMessage") as any;
    expect(user.params.item).toMatchObject({ id: turn.id, clientId: "client-1" });
    const reply = client.frames.find((frame: any) => frame.method === "item/completed" && frame.params.item.type === "agentMessage") as any;
    expect(reply.params.item.text).toBe("echo[fake-a]: hello");
    expect(client.frames.some((frame: any) => frame.method === "item/agentMessage/delta" && frame.params.itemId === reply.params.item.id)).toBe(true);
    const usage = client.frames.find((frame: any) => frame.method === "thread/tokenUsage/updated") as any;
    expect(usage.params.tokenUsage.last).toMatchObject({ inputTokens: 10, cachedInputTokens: 100, outputTokens: 5 });
    const limits = client.frames.find((frame: any) => frame.method === "account/rateLimits/updated") as any;
    expect(limits.params.rateLimits.primary).toMatchObject({ usedPercent: 25, windowDurationMins: 300 });

    // 实时与历史用同一套 ID：重新加载不会重复。
    const history = await client.call("thread/turns/list", { threadId, itemsView: "full", sortDirection: "asc" });
    expect(history.data.map((entry: any) => entry.id)).toEqual([turn.id]);
    expect(history.data[0].items.map((item: any) => item.id)).toEqual([turn.id, reply.params.item.id]);
  });

  test("a second turn switches the model on the running process", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const first = await client.call("turn/start", { threadId, input: text("one") });
    await client.turnCompleted(first.turn.id);
    const second = await client.call("turn/start", { threadId, input: text("two"), model: "fake-b" });
    await client.turnCompleted(second.turn.id);
    const replies = client.frames
      .filter((frame: any) => frame.method === "item/completed" && frame.params.item.type === "agentMessage")
      .map((frame: any) => frame.params.item.text);
    expect(replies).toEqual(["echo[fake-a]: one", "echo[fake-b]: two"]);
  });

  test("thinking streams as reasoning before the reply", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const { turn } = await client.call("turn/start", { threadId, input: text("THINK") });
    await client.turnCompleted(turn.id);
    const items = client.frames.filter((frame: any) => frame.method === "item/completed").map((frame: any) => frame.params.item);
    expect(items.map((item: any) => item.type)).toEqual(["userMessage", "reasoning", "agentMessage"]);
    expect(items[1].content).toEqual(["considering options"]);
    expect(client.frames.some((frame: any) => frame.method === "item/reasoning/textDelta")).toBe(true);
  });

  test("a project skill attached after the text reaches Claude as the leading command, plugin-qualified when restricted", async () => {
    const repo = path.join(sandbox, "skill-repo");
    const file = path.join(repo, ".claude", "skills", "review", "SKILL.md");
    mkdirSync(path.join(repo, ".git"), { recursive: true });
    mkdirSync(path.dirname(file), { recursive: true });
    writeFileSync(file, "---\ndescription: review\n---\n\nreview the change\n");
    const input = [...text("summarize the change"), { type: "skill", name: "review", path: file }];
    const replies: Record<string, string> = {};
    for (const sandboxMode of ["danger-full-access", "workspace-write"]) {
      const client = new Client();
      const started = await client.call("thread/start", { cwd: repo, model: "fake-a", approvalPolicy: "on-request", sandbox: sandboxMode });
      const { turn } = await client.call("turn/start", { threadId: started.thread.id, input });
      await client.turnCompleted(turn.id);
      const items = client.frames.filter((frame: any) => frame.method === "item/completed").map((frame: any) => frame.params.item);
      // 实时回显保留客户端的输入；CLI 收到的消息以 `/名称` 开头才会展开技能。
      expect(items[0].content).toEqual(input);
      replies[sandboxMode] = items.at(-1).text;
    }
    expect(replies["danger-full-access"]).toBe("echo[fake-a]: /review\nsummarize the change");
    // 受限档位经合成插件加载项目技能（#775），命令带插件前缀。
    expect(replies["workspace-write"]).toBe("echo[fake-a]: /mimi:review\nsummarize the change");
  });
});

describe("loaded threads", () => {
  test("thread/loaded/list reports threads with a live Claude process", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    expect((await client.call("thread/loaded/list", {})).data).not.toContain(threadId);
    const { turn } = await client.call("turn/start", { threadId, input: text("hello") });
    expect((await client.call("thread/loaded/list", {})).data).toContain(threadId);
    await client.turnCompleted(turn.id);
    // turn 结束后进程在空闲关闭前仍常驻。
    expect((await client.call("thread/loaded/list", {})).data).toContain(threadId);
  });

  test("thread/resume reports effective runtime permissions instead of echoing fallback resume params", async () => {
    const client = new Client();
    const threadId = await newThread(client);

    // 1. 运行时切入自动审批（auto_review）后，被动重连带默认 request-approval 参数时仍回报 auto_review。
    const autoTurn = await client.call("turn/start", {
      threadId,
      input: text("run in auto mode"),
      sandboxPolicy: { type: "workspaceWrite", writableRoots: [project], networkAccess: false },
      approvalPolicy: "on-request",
      approvalsReviewer: "auto_review",
    });
    await client.turnCompleted(autoTurn.turn.id);

    const reconnectedAuto = await client.call("thread/resume", {
      threadId,
      cwd: project,
      sandbox: "workspace-write",
      approvalPolicy: "on-request",
      approvalsReviewer: "user",
    });
    expect(reconnectedAuto.approvalPolicy).toBe("on-request");
    expect(reconnectedAuto.approvalsReviewer).toBe("auto_review");
    expect(reconnectedAuto.sandbox).toEqual({
      type: "workspaceWrite",
      writableRoots: [project],
      networkAccess: false,
    });

    // 2. Plan 协作模式覆盖工作区/自动审批权限后，重连回报 readOnly，退出 Plan 后恢复 auto_review。
    const planTurn = await client.call("turn/start", {
      threadId,
      input: text("run in plan mode"),
      sandboxPolicy: { type: "workspaceWrite", writableRoots: [project], networkAccess: false },
      approvalPolicy: "on-request",
      approvalsReviewer: "auto_review",
      collaborationMode: { mode: "plan" },
    });
    await client.turnCompleted(planTurn.turn.id);

    const reconnectedPlan = await client.call("thread/resume", {
      threadId,
      cwd: project,
      sandbox: "workspace-write",
      approvalPolicy: "on-request",
      approvalsReviewer: "user",
    });
    expect(reconnectedPlan.approvalPolicy).toBe("on-request");
    expect(reconnectedPlan.approvalsReviewer).toBe("user");
    expect(reconnectedPlan.sandbox).toEqual({
      type: "readOnly",
      networkAccess: false,
    });

    const resumedAutoTurn = await client.call("turn/start", {
      threadId,
      input: text("back to auto mode"),
      sandboxPolicy: { type: "workspaceWrite", writableRoots: [project], networkAccess: false },
      approvalPolicy: "on-request",
      approvalsReviewer: "auto_review",
      collaborationMode: { mode: "default" },
    });
    await client.turnCompleted(resumedAutoTurn.turn.id);

    const reconnectedAfterPlan = await client.call("thread/resume", {
      threadId,
      cwd: project,
      sandbox: "workspace-write",
      approvalPolicy: "on-request",
      approvalsReviewer: "user",
    });
    expect(reconnectedAfterPlan.approvalPolicy).toBe("on-request");
    expect(reconnectedAfterPlan.approvalsReviewer).toBe("auto_review");

    // 3. 运行时切入完全访问（bypassPermissions）后，被动重连同样回报 never + dangerFullAccess。
    const fullTurn = await client.call("turn/start", {
      threadId,
      input: text("run in full access"),
      sandboxPolicy: { type: "dangerFullAccess" },
      approvalPolicy: "never",
      approvalsReviewer: "user",
    });
    await client.turnCompleted(fullTurn.turn.id);

    const reconnectedFull = await client.call("thread/resume", {
      threadId,
      cwd: project,
      sandbox: "workspace-write",
      approvalPolicy: "on-request",
      approvalsReviewer: "user",
    });
    expect(reconnectedFull.approvalPolicy).toBe("never");
    expect(reconnectedFull.approvalsReviewer).toBe("user");
    expect(reconnectedFull.sandbox).toEqual({ type: "dangerFullAccess" });
  });
});

describe("approvals", () => {
  test("an accepted command runs and the request is resolved for every subscriber", async () => {
    const client = new Client();
    const watcher = new Client();
    const threadId = await newThread(client);
    await watcher.call("thread/resume", { threadId });
    const { turn } = await client.call("turn/start", { threadId, input: text('TOOL Bash {"command":"touch x"}') });
    const request = await client.waitFor((frame) => frame.method === "item/commandExecution/requestApproval");
    expect(request.params).toMatchObject({ threadId, turnId: turn.id, command: "touch x", toolName: "Bash" });
    // 受限请求不提供可扩大文件 / 网络范围的会话权限建议。
    expect(request.params.availableDecisions).toEqual(["accept", "decline"]);
    expect(request.params.permissionSuggestions).toEqual([]);
    await watcher.waitFor((frame) => frame.method === "item/commandExecution/requestApproval" && frame.id === request.id);
    client.answer(request, { decision: "accept" });
    await watcher.waitFor((frame) => frame.method === "serverRequest/resolved" && frame.params.requestId === request.id);
    await client.turnCompleted(turn.id);
    const command = client.frames.find((frame: any) => frame.method === "item/completed" && frame.params.item.type === "commandExecution") as any;
    expect(command.params.item).toMatchObject({ status: "completed", command: "touch x" });
  });

  test("only the current connection that received a request can answer it", async () => {
    const client = new Client();
    const outsider = new Client();
    const threadId = await newThread(client);
    const { turn } = await client.call("turn/start", { threadId, input: text('TOOL Bash {"command":"touch y"}') });
    const request = await client.waitFor((frame) => frame.method === "item/commandExecution/requestApproval");
    // 没订阅这个会话的连接猜中了 ID，也不能代为批准。
    outsider.answer(request, { decision: "accept" });
    // 已被替换的旧连接同样不行。
    const replaced = client.generation;
    client.detach();
    client.reattach(0);
    app.manager.handleClientResponse(client.session, replaced, { id: request.id, result: { decision: "accept" } });
    await Bun.sleep(50);
    expect(client.frames.some((frame: any) => frame.method === "serverRequest/resolved")).toBe(false);
    client.answer(request, { decision: "decline" });
    await client.turnCompleted(turn.id);
    const command = client.frames.find((frame: any) => frame.method === "item/completed" && frame.params.item.type === "commandExecution") as any;
    expect(command.params.item.status).toBe("failed");
  });

  test("a declined command fails the tool call without failing the turn", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const { turn } = await client.call("turn/start", { threadId, input: text('TOOL Bash {"command":"rm -rf x"}') });
    const request = await client.waitFor((frame) => frame.method === "item/commandExecution/requestApproval");
    client.answer(request, { decision: "decline" });
    const completed = await client.turnCompleted(turn.id);
    expect(completed.params.turn.status).toBe("completed");
    const command = client.frames.find((frame: any) => frame.method === "item/completed" && frame.params.item.type === "commandExecution") as any;
    expect(command.params.item.status).toBe("failed");
    expect(command.params.item.aggregatedOutput).toContain("user declined this tool call");
  });

  test("file edits ask through the file change approval", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const { turn } = await client.call("turn/start", { threadId, input: text('TOOL Write {"file_path":"/tmp/a.txt","content":"hi"}') });
    const request = await client.waitFor((frame) => frame.method === "item/fileChange/requestApproval");
    expect(request.params).toMatchObject({ path: "/tmp/a.txt", toolName: "Write" });
    expect(request.params.diff).toContain("+hi");
    client.answer(request, { decision: "accept" });
    await client.turnCompleted(turn.id);
  });

  test("AskUserQuestion becomes a user input request and the answer reaches Claude", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const { turn } = await client.call("turn/start", { threadId, input: text("ASK") });
    const request = await client.waitFor((frame) => frame.method === "item/tool/requestUserInput");
    expect(request.params.questions[0]).toMatchObject({ id: "question-0", header: "Drink", question: "Tea or coffee?", isOther: true });
    client.answer(request, { answers: { "question-0": { answers: ["Tea"] } } });
    await client.turnCompleted(turn.id);
    const reply = client.frames.filter((frame: any) => frame.method === "item/completed" && frame.params.item.type === "agentMessage").at(-1) as any;
    expect(reply.params.item.text).toBe('picked {"Tea or coffee?":"Tea"}');
  });

  test("a reconnecting client gets pending approvals once through serverRequest/replay", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const { turn } = await client.call("turn/start", { threadId, input: text('TOOL Bash {"command":"ls"}') });
    const request = await client.waitFor((frame) => frame.method === "item/commandExecution/requestApproval");
    client.detach();
    const delivered = client.reattach(0);
    expect(delivered.filter((frame: any) => frame.method === "item/commandExecution/requestApproval")).toHaveLength(0);
    const replay = delivered.find((frame: any) => frame.method === "serverRequest/replay") as any;
    expect(replay.params.outstanding.map((entry: any) => entry.id)).toEqual([request.id]);
    client.answer(request, { decision: "accept" });
    await client.turnCompleted(turn.id);
  });
});

describe("interrupt and steer", () => {
  test("handoff waits beyond SDK close and registry removal for actual exit, then bars new writes", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const { turn } = await client.call("turn/start", { threadId, input: text("SLOW_EXIT") });
    await client.waitFor((frame) => frame.method === "item/agentMessage/delta");
    const { thread } = await client.call("thread/read", { threadId });
    expect(thread.claudeDesktopHistoryVisible).toBe(false);
    expect(thread.claudeHandoff.interruptibleTurnId).toBe(turn.id);
    const params = { threadId, revision: thread.claudeHandoff.revision, cwd: project, turnId: turn.id };
    await expect(client.call("thread/handoff/prepare", { ...params, target: "desktop" }))
      .rejects.toMatchObject({ data: { reason: "transcript_unavailable" } });
    const started = performance.now();
    const result = await client.call("thread/handoff/prepare", { ...params, target: "terminal" });
    expect((await client.turnCompleted(turn.id)).params.turn.status).toBe("interrupted");
    expect(result.released).toBe(true);
    expect(performance.now() - started).toBeGreaterThan(2100);
    expect(existsSync(path.join(configDir, "tail-written"))).toBe(true);
    const state = (await client.call("thread/read", { threadId })).thread.claudeHandoff;
    expect(state).toMatchObject({ reserved: true, queryState: "closed", interruptibleTurnId: null });
    await expect(client.call("turn/start", { threadId, input: text("racing") }))
      .rejects.toMatchObject({ data: { reason: "handoff_in_progress" } });
    const finish = { threadId, handoffId: result.handoffId };
    await expect(new Client().call("thread/handoff/finish", finish)).rejects.toMatchObject({ data: { reason: "handoff_expired" } });
    expect(await client.call("thread/handoff/finish", finish)).toEqual({ finished: true });
    expect((await client.call("thread/read", { threadId })).thread.claudeHandoff.reserved).toBe(false);
  });

  test("interrupt ends the turn as interrupted", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const { turn } = await client.call("turn/start", { threadId, input: text("SLOW") });
    await client.waitFor((frame) => frame.method === "item/agentMessage/delta");
    await client.call("turn/interrupt", { threadId, turnId: turn.id });
    const completed = await client.turnCompleted(turn.id);
    expect(completed.params.turn.status).toBe("interrupted");
  });

  test("steer adds the message to the running turn and starting another turn is rejected", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const { turn } = await client.call("turn/start", { threadId, input: text("SLOW") });
    await client.waitFor((frame) => frame.method === "item/agentMessage/delta");
    const rejected = await client.call("turn/start", { threadId, input: text("again") }).catch((error) => error);
    expect(rejected.data).toMatchObject({ reason: "active_turn", activeTurnId: turn.id });
    const steered = await client.call("turn/steer", { threadId, expectedTurnId: turn.id, input: text("change course"), clientUserMessageId: "client-steer" });
    expect(steered).toEqual({ turnId: turn.id });
    await client.turnCompleted(turn.id);
    const completedTurns = client.frames.filter((frame: any) => frame.method === "turn/completed");
    expect(completedTurns).toHaveLength(1);
    const items = client.frames.filter((frame: any) => frame.method === "item/completed").map((frame: any) => frame.params.item);
    expect(items.some((item: any) => item.type === "userMessage" && item.clientId === "client-steer")).toBe(true);
    expect(items.some((item: any) => item.type === "agentMessage" && item.text === "steered: change course")).toBe(true);
  });
});

/** 冒充终端里的交互式 claude：一个活进程 + 一份占用登记。SIGINT 即退出，与真实 CLI 一致。 */
class TerminalHolder {
  readonly child: ChildProcess = spawn("sleep", ["60"], { stdio: "ignore" });
  readonly pid = this.child.pid!;
  private readonly file = path.join(configDir, "sessions", `${this.pid}.json`);

  constructor(sessionId: string, status: string, waitingFor?: unknown) {
    this.register(sessionId, status, Date.now(), waitingFor);
  }

  register(sessionId: string, status: string, statusUpdatedAt = Date.now(), waitingFor?: unknown) {
    writeFileSync(
      this.file,
      JSON.stringify({
        pid: this.pid,
        sessionId,
        cwd: project,
        entrypoint: "cli",
        kind: "interactive",
        status,
        ...(waitingFor !== undefined ? { waitingFor } : {}),
        startedAt: Date.now(),
        statusUpdatedAt,
      }),
    );
  }

  exit() {
    this.child.kill();
    rmSync(this.file, { force: true });
  }
}

const statusChange = (threadId: string, writable: boolean) => (frame: any) =>
  frame.method === "thread/status/changed" && frame.params.threadId === threadId && frame.params.canAcceptDirectInput === writable;

describe("single driver", () => {
  test("a session continued elsewhere while the adapter drives it yields and becomes read-only", async () => {
    // 默认 info 级别下，让出、占用变化等生命周期细节不能出现（只在诊断窗口的 debug 日志里）。
    const infoLines: string[] = [];
    const restoreLogging = configureLogging({ level: "info", sink: (line) => infoLines.push(line) });
    const client = new Client();
    const threadId = await newThread(client);
    const { turn } = await client.call("turn/start", { threadId, input: text("SLOW") });
    await client.waitFor((frame) => frame.method === "item/agentMessage/delta");
    const terminal = new TerminalHolder(threadId, "busy");
    try {
      const completed = await client.turnCompleted(turn.id);
      expect(completed.params.turn.status).toBe("interrupted");
      const readOnly = await client.waitFor(statusChange(threadId, false));
      // 终端里的 Claude 正在跑：对客户端来说这个会话仍是进行中（active），只是不由这里驱动。
      expect(readOnly.params).toMatchObject({ status: { type: "active" }, claudeOwner: { pid: terminal.pid, status: "busy" } });
      expect((await client.call("thread/loaded/list", {})).data).not.toContain(threadId);
      const rejected = await client.call("turn/start", { threadId, input: text("mine") }).catch((error) => error);
      expect(rejected.data).toMatchObject({ reason: "owned_elsewhere", claudeOwner: { pid: terminal.pid } });

      // 终端退出后恢复可写，同一会话照常续聊。
      terminal.exit();
      const writable = await client.waitFor(statusChange(threadId, true));
      expect(writable.params.claudeOwner).toBeNull();
      const next = await client.call("turn/start", { threadId, input: text("back again") });
      await client.turnCompleted(next.turn.id);
      expect(infoLines.filter((line) => line.includes(threadId))).toEqual([]);
    } finally {
      restoreLogging();
      terminal.exit();
    }
  });

  test("a stale holder from an earlier scan does not stop a process started after it left", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const first = await client.call("turn/start", { threadId, input: text("seed") });
    await client.turnCompleted(first.turn.id);
    expect((await client.call("thread/loaded/list", {})).data).toContain(threadId);
    // 扫描拿到的是已经退出的终端；回调到达时登记里已经没有它。
    const stale = { pid: 999_999_999, entrypoint: "cli", kind: "interactive", status: "idle", version: null, startedAt: Date.now() };
    await (app.manager as any).ownershipChanged(threadId, stale);
    await Bun.sleep(300);
    expect((await client.call("thread/loaded/list", {})).data).toContain(threadId);
    expect(client.frames.some((frame: any) => frame.method === "thread/status/changed" && frame.params.canAcceptDirectInput === false)).toBe(false);
    const next = await client.call("turn/start", { threadId, input: text("still mine") });
    await client.turnCompleted(next.turn.id);
  });

  test("takeover ends an idle terminal holder and continues the session here", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const first = await client.call("turn/start", { threadId, input: text("seed") });
    await client.turnCompleted(first.turn.id);
    const terminal = new TerminalHolder(threadId, "idle");
    try {
      await client.waitFor(statusChange(threadId, false));
      const result = await client.call("thread/takeover", { threadId });
      expect(result.takeover).toMatchObject({ released: true, signal: "SIGINT", holder: { pid: terminal.pid, entrypoint: "cli" } });
      expect(result.thread.canAcceptDirectInput).toBe(true);
      expect(pidAlive(terminal.pid)).toBe(false);
      const next = await client.call("turn/start", { threadId, input: text("continued here") });
      await client.turnCompleted(next.turn.id);
    } finally {
      terminal.exit();
    }
  });

  test("takeover refuses a holder that is still working and does not signal it", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const first = await client.call("turn/start", { threadId, input: text("seed") });
    await client.turnCompleted(first.turn.id);
    const terminal = new TerminalHolder(threadId, "busy");
    try {
      const error = await client.call("thread/takeover", { threadId }).catch((caught) => caught);
      expect(error.data).toMatchObject({ accepted: false, reason: "holder_busy", retryable: true, claudeOwner: { pid: terminal.pid } });
      expect(pidAlive(terminal.pid)).toBe(true);
    } finally {
      terminal.exit();
    }
  });
});

describe("titles", () => {
  test("a title Claude Code generates during a turn reaches subscribers without a refetch", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const first = await client.call("turn/start", { threadId, input: text("TITLE Fix the login flow") });
    await client.turnCompleted(first.turn.id);
    const pushed = await client.waitFor((frame) => frame.method === "thread/name/updated" && frame.params.threadId === threadId);
    expect(pushed.params.threadName).toBe("Fix the login flow");
    expect((await client.call("thread/read", { threadId })).thread.name).toBe("Fix the login flow");

    // 同一个标题不重复推送。
    const next = await client.call("turn/start", { threadId, input: text("again") });
    await client.turnCompleted(next.turn.id);
    await Bun.sleep(600);
    const pushes = client.frames.filter((frame: any) => frame.method === "thread/name/updated" && frame.params.threadId === threadId);
    expect(pushes).toHaveLength(1);
  });

  test("a title written before Claude exits mid-turn still reaches subscribers", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const started = await client.call("turn/start", { threadId, input: text("CRASH Recover the build") });
    const completed = await client.turnCompleted(started.turn.id);
    expect(completed.params.turn.status).toBe("failed");
    const pushed = await client.waitFor((frame) => frame.method === "thread/name/updated" && frame.params.threadId === threadId);
    expect(pushed.params.threadName).toBe("Recover the build");
  });

  test("resuming a loaded thread re-syncs a title changed while no turn was running", async () => {
    const client = new Client();
    const watcher = new Client();
    const threadId = await newThread(client);
    const first = await client.call("turn/start", { threadId, input: text("TITLE First name") });
    await client.turnCompleted(first.turn.id);
    await client.waitFor((frame) => frame.method === "thread/name/updated" && frame.params.threadName === "First name");
    await watcher.call("thread/resume", { threadId });
    // 等这一轮之后的标题检查跑完，再模拟终端里的 /rename：运行时还在，但没有 turn 会触发检查。
    await Bun.sleep(500);
    const transcript = path.join(configDir, "projects", project.replace(/[^a-zA-Z0-9]/g, "-"), `${threadId}.jsonl`);
    const rename = (name: string) => appendFileSync(transcript, `${JSON.stringify({ type: "custom-title", customTitle: name, sessionId: threadId })}\n`);
    rename("Second name");
    expect((await client.call("thread/resume", { threadId })).thread.name).toBe("Second name");
    await watcher.waitFor((frame) => frame.method === "thread/name/updated" && frame.params.threadName === "Second name");

    // 改回原名也要推送，不能因为缓存还停在旧值被当成没变。
    const seen = client.frames.length;
    rename("First name");
    const next = await client.call("turn/start", { threadId, input: text("again") });
    await client.turnCompleted(next.turn.id);
    const back = await client.waitFor(
      (frame) => client.frames.indexOf(frame) >= seen && frame.method === "thread/name/updated" && frame.params.threadName === "First name",
    );
    expect(back.params.threadId).toBe(threadId);
  });
});

describe("rename", () => {
  test("thread/name/set writes the title Claude Code reads and notifies subscribers", async () => {
    const client = new Client();
    const watcher = new Client();
    const threadId = await newThread(client);
    const first = await client.call("turn/start", { threadId, input: text("seed") });
    await client.turnCompleted(first.turn.id);
    await watcher.call("thread/resume", { threadId });
    // agentd 的自动标题经匿名连接调用，不订阅会话。
    const internal = new Client();
    expect(await internal.call("thread/name/set", { threadId, name: "  Fix the login flow  " })).toEqual({});
    const notified = await watcher.waitFor((frame) => frame.method === "thread/name/updated" && frame.params.threadId === threadId);
    expect(notified.params.threadName).toBe("Fix the login flow");
    expect((await client.call("thread/read", { threadId })).thread.name).toBe("Fix the login flow");
    const listed = (await client.call("thread/list", { cwd: project, limit: 50 })).data.find((thread: any) => thread.id === threadId);
    expect(listed.name).toBe("Fix the login flow");

    const empty = await client.call("thread/name/set", { threadId, name: "   " }).catch((error) => error);
    expect(empty.code).toBe(-32602);
    const missing = await client.call("thread/name/set", { threadId: "00000000-0000-4000-8000-000000000000", name: "x" }).catch((error) => error);
    expect(missing.code).toBe(-32602);
  });
});

describe("slash commands", () => {
  test("slashCommand/list reads the catalog without a turn, then follows the live process", async () => {
    const dir = path.join(sandbox, "commands-project");
    mkdirSync(dir, { recursive: true });
    const client = new Client();

    // 没有常驻进程：另起一个不发消息的 Claude 进程读取目录；/clear 会换会话 ID，不进目录。
    const discovered = await client.call("slashCommand/list", { cwd: dir });
    expect(discovered.data.map((entry: any) => entry.name)).toEqual(expect.arrayContaining(["compact", "fake-skill"]));
    expect(discovered.data.map((entry: any) => entry.name)).not.toContain("clear");
    expect(discovered.data.find((entry: any) => entry.name === "compact")).toEqual({
      name: "compact",
      description: "Free up context by summarizing the conversation so far",
      argumentHint: "<optional custom summarization instructions>",
      aliases: [],
    });

    const started = await client.call("thread/start", { cwd: dir, model: "fake-a", approvalPolicy: "on-request", sandbox: "workspace-write" });
    const { turn } = await client.call("turn/start", { threadId: started.thread.id, input: text("COMMANDS") });
    await client.turnCompleted(turn.id);

    // 常驻进程的目录带运行中发现的技能；system/init 标为终端专用的 color 隐藏。
    const live = (await client.call("slashCommand/list", { cwd: dir, sandboxPolicy: { type: "workspaceWrite" } })).data.map((entry: any) => entry.name);
    expect(live).toEqual(["compact", "fake-skill", "fake-dynamic"]);
    // 完全访问的进程加载本机设置，认识的命令不同，不借用受限进程的目录。
    const full = (await client.call("slashCommand/list", { cwd: dir, sandboxPolicy: { type: "dangerFullAccess" } })).data.map((entry: any) => entry.name);
    expect(full).toEqual(["compact", "fake-skill"]);

    expect((await client.call("slashCommand/list", { cwd: "relative" }).catch((error) => error)).code).toBe(-32602);
    expect((await client.call("slashCommand/list", { cwd: path.join(dir, "missing") }).catch((error) => error)).code).toBe(-32602);
  });
});

describe("ownership", () => {
  test("computer holder transitions expose stable waiting categories without leaking raw reasons", async () => {
    const owner = new Client();
    const threadId = await newThread(owner);
    const first = await owner.call("turn/start", { threadId, input: text("seed") });
    await owner.turnCompleted(first.turn.id);
    const watcher = new Client();
    const terminal = new TerminalHolder(threadId, "busy");
    const next = async (status: string, statusUpdatedAt: number, waitingFor?: unknown) => {
      const start = watcher.frames.length;
      terminal.register(threadId, status, statusUpdatedAt, waitingFor);
      return watcher.waitFor(
        (frame) =>
          watcher.frames.indexOf(frame) >= start &&
          frame.method === "thread/status/changed" &&
          frame.params.threadId === threadId &&
          frame.params.claudeOwner?.status === status &&
          frame.params.claudeOwner?.statusUpdatedAt === statusUpdatedAt,
      );
    };

    try {
      const busy = await watcher.waitFor(
        (frame: any) => frame.method === "thread/status/changed" && frame.params.threadId === threadId && frame.params.claudeOwner?.status === "busy",
      );
      expect(busy.params.status).toEqual({ type: "active", activeFlags: [] });

      const permissionSince = Date.now() + 1_000;
      const permission = await next("waiting", permissionSince, "permission prompt");
      expect(permission.params).toMatchObject({
        status: { type: "active", activeFlags: ["waitingOnApproval"] },
        claudeOwner: { waitingKind: "permission", statusUpdatedAt: permissionSince },
      });
      expect(JSON.stringify(permission)).not.toContain("permission prompt");
      expect(JSON.stringify(permission)).not.toContain("waitingFor");

      const permissionList = (await watcher.call("thread/list", { cwd: project, limit: 50 })).data.find((thread: any) => thread.id === threadId);
      const permissionRead = (await watcher.call("thread/read", { threadId })).thread;
      for (const snapshot of [permissionList, permissionRead]) {
        expect(snapshot).toMatchObject({
          status: { type: "active", activeFlags: ["waitingOnApproval"] },
          claudeOwner: { waitingKind: "permission", statusUpdatedAt: permissionSince },
        });
      }

      const idleSince = permissionSince + 1_000;
      const idle = await next("idle", idleSince, "input needed");
      expect(idle.params.status).toEqual({ type: "idle" });
      expect(idle.params.claudeOwner.waitingKind).toBeUndefined();

      const inputSince = idleSince + 1_000;
      const input = await next("waiting", inputSince, "input needed");
      expect(input.params).toMatchObject({
        status: { type: "active", activeFlags: ["waitingOnUserInput"] },
        claudeOwner: { waitingKind: "input", statusUpdatedAt: inputSince },
      });
      const inputList = (await watcher.call("thread/list", { cwd: project, limit: 50 })).data.find((thread: any) => thread.id === threadId);
      const inputRead = (await watcher.call("thread/read", { threadId })).thread;
      expect(inputList.status).toEqual(inputRead.status);
      expect(inputList.claudeOwner).toEqual(inputRead.claudeOwner);

      const dialog = await next("waiting", inputSince + 1_000, "dialog open");
      expect(dialog.params).toMatchObject({
        status: { type: "active", activeFlags: ["waitingOnUserInput"] },
        claudeOwner: { waitingKind: "other" },
      });

      const sandboxRequest = await next("waiting", inputSince + 2_000, "sandbox request");
      expect(sandboxRequest.params).toMatchObject({
        status: { type: "active", activeFlags: ["waitingOnApproval"] },
        claudeOwner: { waitingKind: "permission" },
      });

      const privateReason = "future reason with private free text";
      const unknown = await next("waiting", inputSince + 3_000, privateReason);
      expect(unknown.params).toMatchObject({
        status: { type: "active", activeFlags: ["waitingOnUserInput"] },
        claudeOwner: { waitingKind: "other" },
      });
      expect(JSON.stringify(unknown)).not.toContain(privateReason);
      expect(JSON.stringify(unknown)).not.toContain("waitingFor");

      const error = await owner.call("thread/takeover", { threadId }).catch((caught) => caught);
      expect(error.data).toMatchObject({
        accepted: false,
        reason: "holder_state_unknown",
        retryable: true,
        claudeOwner: { pid: terminal.pid, waitingKind: "other" },
      });
      expect(JSON.stringify(error.data)).not.toContain(privateReason);
      expect(pidAlive(terminal.pid)).toBe(true);
    } finally {
      terminal.exit();
    }
  });

  test("a session held by another local Claude process is read-only", async () => {
    const client = new Client();
    const threadId = await newThread(client);
    const first = await client.call("turn/start", { threadId, input: text("seed") });
    await client.turnCompleted(first.turn.id);
    // 模拟终端里的 claude 正持有这个会话：登记一个活着但不属于适配器的进程。
    const registry = path.join(configDir, "sessions", "424242.json");
    writeFileSync(registry, JSON.stringify({ pid: process.pid, sessionId: threadId, cwd: project, entrypoint: "cli", kind: "interactive", status: "busy" }));
    try {
      const list = await client.call("thread/list", { cwd: project, limit: 50 });
      const listed = list.data.find((thread: any) => thread.id === threadId);
      expect(listed).toMatchObject({ canAcceptDirectInput: false, status: { type: "active" }, claudeOwner: { entrypoint: "cli", status: "busy" } });
      const rejected = await client.call("turn/start", { threadId, input: text("blocked") }).catch((error) => error);
      expect(rejected.data).toMatchObject({ reason: "owned_elsewhere", retryable: true });
    } finally {
      rmSync(registry, { force: true });
    }
  });

  test("an anonymous connection that subscribed to a session still hears its holder change", async () => {
    // stdio 模式或没有 attach 的连接不在广播名单里，只能靠订阅关系收到推送。
    const anonymous = new Client();
    attachedClients.delete(anonymous);
    const threadId = await newThread(anonymous);
    const terminal = new TerminalHolder(threadId, "busy");
    try {
      const pushed = await anonymous.waitFor(statusChange(threadId, false));
      expect(pushed.params).toMatchObject({ status: { type: "active" }, claudeOwner: { pid: terminal.pid } });
      const count = anonymous.frames.filter(statusChange(threadId, false)).length;
      expect(count).toBe(1);
    } finally {
      terminal.exit();
    }
    await anonymous.waitFor(statusChange(threadId, true));
  });

  test("a session held elsewhere reports running, idle and gone to clients that never subscribed to it", async () => {
    const owner = new Client();
    const threadId = await newThread(owner);
    const first = await owner.call("turn/start", { threadId, input: text("seed") });
    await owner.turnCompleted(first.turn.id);
    // 这个客户端代表只开着列表页的 iPad：没有 resume 过该会话，照样要收到持有方变化。
    const watcher = new Client();
    const statusOf = (type: string, writable: boolean) => (frame: any) =>
      frame.method === "thread/status/changed" && frame.params.threadId === threadId && frame.params.status?.type === type && frame.params.canAcceptDirectInput === writable;
    const busySince = Date.now() - 5_000;
    const terminal = new TerminalHolder(threadId, "busy");
    terminal.register(threadId, "busy", busySince);
    try {
      const running = await watcher.waitFor(statusOf("active", false));
      expect(running.params.claudeOwner).toMatchObject({ pid: terminal.pid, entrypoint: "cli", status: "busy", statusUpdatedAt: busySince });
      // 列表时间与 thread/list 同源，客户端不用再读一次就能刷新排序与未读水位。
      expect(typeof running.params.updatedAt).toBe("number");
      const listed = (await watcher.call("thread/list", { cwd: project, limit: 50 })).data.find((thread: any) => thread.id === threadId);
      expect(listed).toMatchObject({ status: { type: "active" }, canAcceptDirectInput: false, claudeOwner: { status: "busy", statusUpdatedAt: busySince } });
      expect(listed.updatedAt).toBe(running.params.updatedAt);
      // thread/read 的状态同样是进行中，但不为别处持有方合成进行中的 turn：客户端会把它记成自己的
      // 活跃 turn，错过空闲推送后一直显示处理中。
      const read = await watcher.call("thread/read", { threadId, includeTurns: true });
      expect(read.thread.status).toEqual({ type: "active", activeFlags: [] });
      expect(read.thread.turns.length).toBeGreaterThan(0);
      expect(read.thread.turns.some((turn: any) => turn.status === "inProgress")).toBe(false);

      terminal.register(threadId, "idle");
      const idle = await watcher.waitFor(statusOf("idle", false));
      expect(idle.params.claudeOwner).toMatchObject({ pid: terminal.pid, status: "idle" });

      terminal.exit();
      const gone = await watcher.waitFor(statusOf("notLoaded", true));
      expect(gone.params.claudeOwner).toBeNull();
      // 全程没有人订阅过这个会话，推送完全来自登记监听的广播。
      expect((await watcher.call("thread/loaded/list", {})).data).not.toContain(threadId);
    } finally {
      terminal.exit();
    }
  });
});
