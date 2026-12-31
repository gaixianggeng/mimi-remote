import { test, expect } from "bun:test";
import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { appendFileSync, chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createConnection, type Socket } from "node:net";
import { resolve } from "node:path";
import { createInterface } from "node:readline";

const adapter = resolve(import.meta.dir, "../dist/mimi-pi-adapter");
const extension = resolve(import.meta.dir, "../dist/mimi-pi.js");

test("phone and Pi terminal hand off one native transcript and preserve user IDs across replay", async () => {
  const cwd = realpathSync(mkdtempSync("/tmp/mimi-pi-test-"));
  const env = { ...process.env, HOME: cwd, PI_CODING_AGENT_DIR: cwd, TEST_PI_EXTENSION: extension };
  const pi = `${cwd}/pi`;
  copyFileSync(resolve(import.meta.dir, "fixture.mjs"), pi);
  chmodSync(pi, 0o700);
  const socketPath = `${cwd}/gateway.sock`;
  const server = spawn(adapter, ["--socket", socketPath, "--pi", pi], { cwd, env });
  let desktop: ReturnType<typeof spawn> | undefined;
  let socket: Socket | undefined;
  try {
    const tooOld = spawnSync(adapter, ["--pi", pi, "--check"], { cwd, env: { ...env, TEST_PI_VERSION: "1.9.0" } });
    expect(tooOld.status).not.toBe(0);
    // Include multibyte characters. Both entry points must reject a HOME
    // where the per-thread socket cannot be bound, even before the first turn.
    const socketSuffix = "/.mimi-pi/pi-" + "0".repeat(32) + ".sock";
    const fit = cwd + "/测" + "a".repeat(102 - Buffer.byteLength(cwd + "/测" + socketSuffix));
    const long = fit + "a";
    const check = (home: string) => spawnSync(adapter, ["--pi", pi, "--check"], { cwd, env: { ...env, HOME: home } });
    expect(check(fit).stdout.toString().trim()).toBe("ready");
    const unavailable = check(long);
    expect(unavailable.status).not.toBe(0);
    expect(unavailable.stdout.toString().trim()).toBe("socket_path_too_long");
    expect(unavailable.stderr.toString()).toContain("home directory");
    expect(existsSync(long)).toBe(false);
    const terminal = spawnSync(pi, ["--session-id", "too-long"], { cwd, env: { ...env, HOME: long }, timeout: 3000 });
    expect(terminal.status).toBe(4);
    expect(terminal.stderr.toString()).toContain("home directory");
    expect(terminal.stderr.toString()).not.toContain(long);
    while (!existsSync(socketPath) && server.exitCode === null) await Bun.sleep(10);
    socket = createConnection(socketPath);
    await once(socket, "connect");
    const lines = createInterface({ input: socket })[Symbol.asyncIterator]();
    const inbox: Record<string, any>[] = [];
    const receive = async (key: string | number) => {
      while (true) {
        const index = inbox.findIndex((frame) => (frame.id ?? frame.method) === key);
        if (index >= 0) return inbox.splice(index, 1)[0]!;
        const line = await lines.next();
        if (line.done) throw new Error("socket closed");
        inbox.push(JSON.parse(line.value));
      }
    };
    let seq = 0;
    const request = async (method: string, params: object) => {
      const id = ++seq;
      socket!.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
      const response = await receive(id);
      if (response.error) throw Object.assign(new Error(response.error.message), response.error);
      return response.result;
    };
    socket.write(JSON.stringify({ method: "_alleycat/attach", params: { sessionKey: "mobile" } }) + "\n");
    await receive("_alleycat/attached");
    expect((await request("thread/list", { cwd })).data).toEqual([]);
    expect((await request("model/list", {})).data).toEqual([]);
    writeFileSync(`${cwd}/settings.json`, JSON.stringify({ defaultModel: "draft", defaultProvider: "fixture" }));
    expect((await request("model/list", {})).data[0]).toMatchObject({ model: "draft", isDefault: true });
    desktop = spawn(pi, ["--session-id", "native"], { cwd, env });
    await once(desktop.stdout!, "data");
    desktop.stdin!.write("first on desktop\n");
    const changed = await receive("_mimi/pi/threadListChanged");
    expect(changed.params).toEqual({ cwd });
    const listed = await request("thread/list", { cwd });
    expect(listed.data.map((row: any) => row.preview)).toEqual(["first on desktop"]);
    const original = listed.data[0].id;
    const live = await request("thread/resume", { threadId: original, cwd });
    expect(live.thread.piModel).toEqual({ id: "initial", name: "Initial model", provider: "fixture", source: "live" });
    desktop.stdin!.write("/model\n");
    expect((await receive("_mimi/pi/modelChanged")).params.piModel).toEqual({
      id: "alternate", name: "Alternate model", provider: "fixture", source: "live",
    });
    desktop.stdin!.end();
    await once(desktop, "close");
    expect((await receive("_mimi/pi/modelChanged")).params.piModel).toEqual({
      id: "alternate", provider: "fixture", source: "history",
    });

    // Native IDs belong to a project. A second registration cannot retarget a subscription.
    const other = `${cwd}/other`;
    mkdirSync(other);
    desktop = spawn(pi, ["--session-id", "native"], { cwd: other, env });
    await once(desktop.stdout!, "data");
    desktop.stdin!.end("second project\n");
    await once(desktop, "close");
    const otherId = (await request("thread/list", { cwd: other })).data[0].id;
    expect(otherId).not.toBe(original);
    expect((await request("thread/read", { threadId: original })).thread.preview).toBe("first on desktop");
    await expect(request("thread/resume", { threadId: original, cwd: other })).rejects.toThrow();
    expect(inbox.some((frame) => frame.method === "item/completed")).toBe(false);
    desktop = spawn(pi, ["--session-id", "release.1"], { cwd: other, env });
    desktop.stdin!.end("dotted id\n");
    expect((await once(desktop, "close"))[0]).toBe(0);
    const pair = (await request("thread/list", { cwd: other })).data;
    expect(pair).toHaveLength(2);
    // Deliberately oppose the ID tie-breaker: two replies can finish within a
    // single second. Pagination must preserve the same order as a full list.
    const sorted = pair.map((t: { id: string }) => t.id).sort((a: string, b: string) => a.localeCompare(b));
    const second = Math.floor(Date.now() / 1000) + 1;
    for (const row of pair) {
      const filename = row.id === otherId ? "native.jsonl" : "release.1.jsonl";
      const path = `${other}/${filename}`;
      const log = readFileSync(path, "utf8").trimEnd().split("\n");
      const assistant = JSON.parse(log.pop()!);
      expect(assistant.message.role).toBe("assistant");
      assistant.timestamp = new Date(second * 1000 + (row.id === sorted[0] ? 780 : 540)).toISOString();
      writeFileSync(path, [...log, JSON.stringify(assistant), ""].join("\n"));
    }
    const updated = { cwd: other, sortKey: "updated_at", sortDirection: "desc" };
    const recent = (await request("thread/list", updated)).data;
    expect(recent.map((row: { id: string }) => row.id)).toEqual(sorted);
    expect(recent[0].updatedAt).toBeGreaterThan(recent[1].updatedAt);
    const one = await request("thread/list", { ...updated, limit: 1 });
    const two = await request("thread/list", { ...updated, limit: 1, cursor: one.nextCursor });
    expect([one.data[0].id, two.data[0].id]).toEqual(sorted);
    const oldest = await request("thread/list", { ...updated, sortDirection: "asc" });
    expect(oldest.data.map((row: { id: string }) => row.id)).toEqual([...sorted].reverse());
    inbox.length = 0;

    const draft = (await request("thread/start", { cwd })).thread;
    expect(draft.piModel).toEqual({ id: "draft", provider: "fixture", source: "default" });
    const threadId = draft.id;
    const send = (text: string, id: string, piBranchId = "root") => request("turn/start", {
      threadId, cwd, input: [{ type: "text", text }], clientUserMessageId: id, piBranchId,
    });
    const history = async () => (await request("thread/turns/list", { threadId, sortDirection: "asc", itemsView: "full" }))
      .data.map((turn: Record<string, any>) => turn.items[0]);
    await expect(send("/quit", "no")).rejects.toThrow();
    await expect(request("thread/resume", { threadId, cwd: "/" })).rejects.toThrow();
    writeFileSync(`${cwd}/reject`, "");
    await expect(send("from phone", "mobile-1")).rejects.toMatchObject({ code: -32602 });
    rmSync(`${cwd}/reject`);
    const first = await send("from phone", "mobile-1");
    expect((await receive("turn/started")).params.clientUserMessageId).toBe("mobile-1");
    await receive("turn/completed");
    expect((await send("from phone", "mobile-1")).turn.id).toBe(first.turn.id);
    await expect(send("changed", "mobile-1")).rejects.toThrow();
    const file = `${cwd}/${readdirSync(cwd).find((f) => f.endsWith(".jsonl") && f !== "native.jsonl")}`;
    desktop = spawn(pi, ["--session", file], { cwd, env: { ...env, TEST_PAUSE_BEFORE_CLAIM: "1" } });
    await once(desktop.stdout!, "data");
    await send("rewrite me", "mobile-2");
    expect((await receive("turn/started")).params.clientUserMessageId).toBe("mobile-2");
    await receive("turn/completed");
    while (existsSync(`${cwd}/.mimi-pi/${threadId}.sock`)) await Bun.sleep(5);
    desktop.stdin!.end("continue\n");
    expect((await once(desktop, "close"))[0]).toBe(4);
    expect((await history()).map((item: any) => item.clientId)).toEqual(["mobile-1", "mobile-2"]);
    inbox.length = 0;

    desktop = spawn(pi, ["--session", file], { cwd, env });
    await once(desktop.stdout!, "data");
    await request("thread/resume", { threadId, cwd });
    // Reopening a terminal without input must not reorder the session list.
    const idle = await receive("thread/status/changed");
    expect(idle.params).toMatchObject({ threadId, status: { type: "idle" } });
    expect(idle.params.updatedAt).toBeUndefined();
    // A competing TUI cannot take over an occupied session.
    expect(spawnSync(pi, ["--session", file], { cwd, env, timeout: 2000 }).status).toBe(4);
    desktop.stdin!.write("from desktop\n");
    const user = (await receive("item/completed")).params.item;
    expect(user.content[0].text).toBe("from desktop");
    expect(user.clientId).toBeTruthy();
    await receive("turn/completed");
    // An unconfirmed submission is not a pre-dispatch rejection. Do not replay it.
    await expect(send("handled by extension", "consumed")).rejects.toMatchObject({ code: -32603 });
    await expect(send("handled by extension", "consumed")).rejects.toMatchObject({ code: -32603 });
    // An unrelated turn during the next input hook must not confirm the phone's prompt.
    const waiting = once(desktop.stdout!, "data");
    const next = send("wait for desktop", "mobile-3");
    await waiting;
    desktop.stdin!.write("another desktop turn\n");
    const resumed = await next;
    expect((await receive("turn/started")).params.clientUserMessageId).toBeUndefined();
    expect((await receive("turn/started")).params.clientUserMessageId).toBeUndefined();
    expect((await receive("turn/started")).params.clientUserMessageId).toBeUndefined();
    expect((await receive("turn/started")).params.clientUserMessageId).toBe("mobile-3");
    expect((await receive("turn/completed")).params.turn.id).not.toBe(resumed.turn.id);
    expect((await receive("turn/completed")).params.turn.id).not.toBe(resumed.turn.id);
    expect((await receive("turn/completed")).params.turn.id).toBe(resumed.turn.id);
    expect((await send("wait for desktop", "mobile-3")).turn.id).toBe(resumed.turn.id);
    // Another extension queued identical text during settle. Its turn cannot
    // confirm our consumed input, even when the terminal then disconnects.
    const drained = once(desktop.stdout!, "data");
    const unconfirmed = send("during settle", "deferred");
    await drained;
    const closed = once(desktop, "close");
    desktop.stdin!.end();
    await expect(unconfirmed).rejects.toMatchObject({ code: -32603 });
    await closed;
    const items = await history();
    expect(items[2]).toEqual(user);
    expect(items[4].clientId).not.toBe("mobile-3");
    expect(items[5].clientId).toBe("mobile-3");
    expect(items[6].clientId).not.toBe("deferred");
    inbox.length = 0;
    // RPC preflight explicitly rejected the prompt. Retrying after fixing the
    // configuration must not be blocked by an unconfirmed submission receipt.
    writeFileSync(`${cwd}/reject`, "");
    await expect(send("terminal closed 🙂", "mobile-4")).rejects.toMatchObject({ code: -32602 });
    rmSync(`${cwd}/reject`);
    await send("terminal closed 🙂", "mobile-4");
    const prefix = await receive("item/agentMessage/delta");
    const suffix = await receive("item/agentMessage/delta");
    expect([prefix.params.utf8End, suffix.params.utf8End]).toEqual([6, 26]);
    await receive("turn/completed");
    expect((await history()).map((item: any) => item.content[0].text)).toEqual([
      "from phone", "immediate follow-up", "from desktop", "another desktop turn",
      "transformed by extension", "transformed by extension", "during settle", "terminal closed 🙂",
    ]);

    // One Pi transcript may contain several branches. This new leaf forks
    // immediately after the first response, not after the penultimate line.
    const branch = async () => (await request("thread/turns/list", { threadId, limit: 1 })).piBranchId;
    const mainBranch = await branch();
    appendFileSync(file, JSON.stringify({
      type: "message", id: "branch", parentId: "2",
      message: { role: "user", timestamp: 1700000000100, content: "alternate branch" },
    }) + "\n");
    expect((await history()).map((item: any) => item.content[0].text)).toEqual(["from phone", "alternate branch"]);
    const alternate = await branch();
    expect(alternate).not.toBe(mainBranch);
    desktop = spawn(pi, ["--session", file], { cwd, env: { ...env, TEST_DEFER_UNTIL_TREE: "1" } });
    await once(desktop.stdout!, "data");
    await request("thread/resume", { threadId, cwd });
    // Pi can accept a prompt during agent_settled but dispatch it after /tree.
    const deferred = once(desktop.stdout!, "data");
    const delayed = send("transform after hook", "mobile-fork", alternate);
    await deferred;
    desktop.stdin!.write("/tree\n");
    await expect(delayed).rejects.toMatchObject({ code: -32602 });
    expect((await receive("_mimi/pi/branchChanged")).params).toEqual({ threadId });
    expect((await history()).map((item: any) => item.content[0].text)).toEqual(["from phone"]);
    const selected = await branch();
    expect(selected).not.toBe(alternate);
    await expect(send("transform after hook", "mobile-fork", alternate)).rejects.toMatchObject({ code: -32602 });
    desktop.stdin!.end();
    await once(desktop, "close");
    // Do not rely on the phone processing the second invalidation before sending.
    await expect(send("transform after hook", "mobile-fork", selected)).rejects.toMatchObject({ code: -32602 });
    expect((await receive("_mimi/pi/branchChanged")).params).toEqual({ threadId });
    expect(await branch()).toBe(alternate);
    expect((await send("from phone", "mobile-1", selected)).turn.id).toBe(first.turn.id);
    inbox.length = 0;
    const transformed = await send("transform after hook", "mobile-fork", alternate);
    expect((await receive("turn/started")).params.clientUserMessageId).toBeUndefined();
    expect((await receive("turn/started")).params.clientUserMessageId).toBe("mobile-fork");
    await receive("turn/completed");
    expect((await receive("turn/completed")).params.turn.id).toBe(transformed.turn.id);
    expect((await history()).at(-1).clientId).toBe("mobile-fork");
    await expect(send("handled by RPC hook", "consumed-rpc", alternate)).rejects.toMatchObject({ code: -32603 });
    expect((await receive("turn/started")).params.clientUserMessageId).toBeUndefined();
    await expect(send("handled by RPC hook", "consumed-rpc", alternate)).rejects.toMatchObject({ code: -32603 });
    while (existsSync(`${cwd}/.mimi-pi/${threadId}.sock`)) await Bun.sleep(5);
    expect(await history()).toHaveLength(5);

    // After rewind, a rename persists the selection even without a new message.
    desktop = spawn(pi, ["--session", file], { cwd, env });
    await once(desktop.stdout!, "data");
    await request("thread/resume", { threadId, cwd });
    desktop.stdin!.write("/tree\n");
    await receive("_mimi/pi/branchChanged");
    const rewind = await branch();
    desktop.stdin!.write("/name\n");
    await receive("_mimi/pi/branchChanged");
    expect(await branch()).not.toBe(rewind);
    await send("queued continuation", "queued", rewind);
    await expect(send("another fork", "abandoned", selected)).rejects.toMatchObject({ code: -32602 });
    desktop.stdin!.end();
    await once(desktop, "close");
    expect((await history()).map((item: any) => item.clientId)).toEqual(["mobile-1", "queued"]);

    const running = await send("wait for steer", "running", await branch());
    const steer = () => request("turn/steer", { threadId, expectedTurnId: running.turn.id,
      clientUserMessageId: "late", input: [{ type: "text", text: "too late" }] });
    await expect(steer()).rejects.toMatchObject({ code: -32603 });
    await expect(steer()).rejects.toMatchObject({ code: -32603 });
    while (existsSync(`${cwd}/.mimi-pi/${threadId}.sock`)) await Bun.sleep(5);
    writeFileSync(`${cwd}/.mimi-pi/${threadId}.sock`, "stale socket");
    await expect(send("ambiguous owner", "mobile-5")).rejects.toThrow();
    expect(await history()).toHaveLength(3);

    // RPC steers remain in their original turn even after the retry
    // window rotates. Simulate expiration without starting 128 agents.
    inbox.length = 0;
    const rpc = (await request("thread/start", { cwd })).thread;
    const initialRPC = await request("turn/start", {
      threadId: rpc.id, cwd, piBranchId: rpc.piBranchId, clientUserMessageId: "trip",
      input: [{ type: "text", text: "wait for steer" }],
    });
    const trip = initialRPC.turn.id;
    await request("turn/steer", {
      threadId: rpc.id, expectedTurnId: trip, clientUserMessageId: "train",
      input: [{ type: "text", text: "remember the train" }],
    });
    expect((await receive("turn/completed")).params.turn.id).toBe(trip);
    const rpcHistory = async () => (await request("thread/turns/list", { threadId: rpc.id, sortDirection: "asc" })).data;
    const beforeExpiry = await rpcHistory();
    expect(beforeExpiry).toHaveLength(1);
    expect(beforeExpiry[0].items[2].clientId).toBe("train");
    writeFileSync(`${cwd}/.mimi-pi/${rpc.id}.receipts`, "[]");
    const afterExpiry = await rpcHistory();
    expect(afterExpiry).toHaveLength(1);
    expect(afterExpiry[0].id).toBe(trip);
    expect(afterExpiry[0].items.map((item: { id: string }) => item.id))
      .toEqual(beforeExpiry[0].items.map((item: { id: string }) => item.id));

    // Reusing a confirmed message ID must preserve the native terminal status.
    const retryThread = (await request("thread/start", { cwd })).thread.id;
    for (const status of ["interrupted", "failed"]) {
      inbox.length = 0;
      const repeat = () => request("turn/start", {
        threadId: retryThread, cwd, input: [{ type: "text", text: status + " turn" }],
        clientUserMessageId: "repeat-" + status,
      });
      const initial = await repeat();
      const result = (await receive("turn/completed")).params.turn;
      expect(result).toMatchObject({ id: initial.turn.id, status });
      const replay = await repeat();
      expect(replay.turn).toMatchObject({ id: result.id, status, error: result.error, items: [] });
    }
    const outcomes = (await request("thread/turns/list", { threadId: retryThread, sortDirection: "asc" })).data;
    expect(outcomes.map((turn: { status: string }) => turn.status)).toEqual(["interrupted", "failed"]);

    // A dead terminal must not strand the same native file. A second live
    // terminal, however, must never displace its owner.
    const args = ["--session", `${cwd}/native.jsonl`];
    const socketName = `${cwd}/.mimi-pi/${original}.sock`;
    const crash = async () => {
      desktop = spawn(pi, args, { cwd, env });
      const ready = once(desktop.stdout!, "data").then(() => true);
      const closed = once(desktop, "close");
      expect(await Promise.race([ready, closed.then(() => false)])).toBe(true);
      expect(spawnSync(pi, args, { cwd, env, input: "", timeout: 3000 }).status).toBe(4);
      desktop.kill("SIGKILL");
      await closed;
      expect(existsSync(socketName)).toBe(true);
    };
    await crash();
    const proof = readFileSync(socketName + ".owner", "utf8");
    const prior = JSON.parse(proof);
    for (const invalid of [null, { ...prior, pid: process.pid }, { ...prior, identity: "replaced" }]) {
      writeFileSync(socketName + ".owner", JSON.stringify(invalid));
      expect(spawnSync(pi, args, { cwd, env, input: "", timeout: 3000 }).status).toBe(4);
      expect(existsSync(socketName)).toBe(true);
    }
    writeFileSync(socketName + ".owner", proof);
    const snapshot = (await request("thread/read", { threadId: original })).thread;
    expect(snapshot.preview).toBe("first on desktop");
    const resume = () => request("turn/start", {
      threadId: original, cwd, piBranchId: snapshot.piBranchId,
      input: [{ type: "text", text: "after crash" }], clientUserMessageId: "after-crash",
    });
    inbox.length = 0;
    const afterCrash = await resume();
    expect((await receive("turn/completed")).params.turn.status).toBe("completed");
    expect((await resume()).turn.id).toBe(afterCrash.turn.id);
    while (existsSync(socketName)) await Bun.sleep(5);
    await crash();
    const contenders = [0, 1].map(() => {
      const proc = spawn(pi, args, { cwd, env: { ...env, TEST_PAUSE_BEFORE_CLAIM: "1" } });
      const loaded = once(proc.stdout, "data");
      const closed = once(proc, "close");
      return { proc, loaded, closed };
    });
    try {
      // Release both contenders at the same point in startup. Neither can
      // clear a socket already acquired by the other.
      await Promise.all(contenders.map(({ loaded }) => loaded));
      const ready = contenders.map(({ proc, closed }) =>
        Promise.race([once(proc.stdout, "data").then(() => true), closed.then(() => false)]));
      for (const { proc } of contenders) proc.stdin.write("claim\n");
      const admitted = await Promise.all(ready);
      expect(admitted.filter(Boolean)).toHaveLength(1);
      const winner = contenders[admitted.indexOf(true)]!;
      winner.proc.stdin.end("after restart\n");
      expect((await winner.closed)[0]).toBe(0);
      expect((await contenders[admitted.indexOf(false)]!.closed)[0]).toBe(4);
    } finally {
      for (const { proc } of contenders) if (proc.exitCode === null) proc.kill();
    }
    const recovered = await request("thread/turns/list", { threadId: original, sortDirection: "asc" });
    expect(recovered.data).toHaveLength(3);

    desktop = spawn(pi, args, { cwd, env });
    await once(desktop.stdout!, "data");
    const previous = (await request("thread/resume", { threadId: original, cwd })).thread;
    const pending = () => request("turn/start", {
      threadId: original, cwd, piBranchId: previous.piBranchId,
      input: [{ type: "text", text: "wait for crash" }], clientUserMessageId: "pending",
    });
    inbox.length = 0;
    const work = await pending();
    expect(work.turn.status).toBe("inProgress");
    // A newly attached phone must know which turn to stop before the history page arrives.
    const opened = (await request("thread/resume", { threadId: original, cwd })).thread;
    expect(opened.turns).toHaveLength(1);
    expect(opened.turns[0]).toMatchObject({ id: work.turn.id, status: "inProgress", items: [], itemsView: "notLoaded" });
    const listedWhileRunning = (await request("thread/list", { cwd })).data.find((t: any) => t.id === original);
    expect(listedWhileRunning.turns).toEqual([]);
    const detailed = (await request("thread/turns/list", { threadId: original, sortDirection: "desc", itemsView: "full" })).data;
    expect(detailed[0].id).toBe(work.turn.id);
    expect(detailed[0].items.length).toBeGreaterThan(0);
    const killedDuringReply = once(desktop, "close");
    desktop.kill("SIGKILL");
    await killedDuringReply;
    const terminalStatus = (await receive("turn/completed")).params.turn;
    expect(terminalStatus).toMatchObject({ id: work.turn.id, status: "failed" });
    const interrupted = await request("thread/turns/list", { threadId: original, sortDirection: "asc" });
    expect(interrupted.data.at(-1)).toMatchObject({ id: work.turn.id, status: "failed", error: terminalStatus.error });
    const ended = (await request("thread/resume", { threadId: original, cwd })).thread;
    expect(ended.turns).toHaveLength(1);
    expect(ended.turns[0]).toMatchObject({
      id: work.turn.id, status: "failed", completedAt: null, durationMs: null, items: [], itemsView: "notLoaded",
    });
    const retriedFailure = (await pending()).turn;
    expect(retriedFailure).toMatchObject({ id: work.turn.id, status: "failed", error: terminalStatus.error });
    for (const failed of [terminalStatus, interrupted.data.at(-1), retriedFailure]) {
      expect(failed).toMatchObject({ completedAt: null, durationMs: null });
    }
    expect((await request("thread/turns/list", { threadId: original })).data).toHaveLength(4);

    // A tool handoff is not a terminal assistant response. Later work must
    // preserve the incomplete turn, without contaminating the next one.
    const transcript = `${cwd}/native.jsonl`;
    const last = JSON.parse(readFileSync(transcript, "utf8").trimEnd().split("\n").at(-1)!);
    let parentId = last.id;
    let timestamp = last.message.timestamp;
    function appendStep(id: string, message: Record<string, unknown>, recordedAt?: string) {
      appendFileSync(transcript, JSON.stringify({
        type: "message", id, parentId, timestamp: recordedAt, message: { ...message, timestamp: ++timestamp },
      }) + "\n");
      parentId = id;
    }
    appendStep("call", { role: "assistant", stopReason: "toolUse", content: [{ type: "toolCall", id: "t" }] });
    expect((await pending()).turn.status).toBe("failed");
    appendStep("result", { role: "toolResult", toolCallId: "t", toolName: "demo", content: "done" });
    expect((await pending()).turn.status).toBe("failed");
    appendStep("next", { role: "user", content: "continue" });
    appendStep("next-call", { role: "assistant", stopReason: "toolUse", content: [] });
    // Pi records the assistant message when streaming begins. The outer
    // session entry records when the final message was appended.
    const end = timestamp + 3501;
    appendStep("next-reply", { role: "assistant", stopReason: "stop", content: "finished" }, new Date(end).toISOString());
    const finalPage = await request("thread/turns/list", { threadId: original, sortDirection: "asc" });
    expect(finalPage.data.slice(-2).map((t: { status: string }) => t.status)).toEqual(["failed", "completed"]);
    expect(finalPage.data.at(-1).error).toBeNull();
    expect(finalPage.data.at(-1)).toMatchObject({ durationMs: 3502, completedAt: Math.floor(end / 1000) });

    // A second Pi can append --name before loading extensions, but its
    // initial prompt must never run after the writer has been refused.
    desktop = spawn(pi, args, { cwd, env });
    await once(desktop.stdout!, "data");
    inbox.length = 0;
    const currentBranch = async () => (await request("thread/read", { threadId: original })).thread.piBranchId;
    const beforeTitle = await currentBranch();
    appendFileSync(transcript, JSON.stringify({ type: "session_info", id: "renamed", parentId, name: "Office" }) + "\n");
    const lengthAfterTitle = readFileSync(transcript).length;
    const competing = spawnSync(pi, args, {
      cwd, env: { ...env, TEST_INITIAL_PROMPT: "unaccepted input" }, timeout: 3000,
    });
    expect(competing.status).toBe(4);
    expect(readFileSync(transcript).length).toBe(lengthAfterTitle);
    for (const id of ["follow-up", "next"]) {
      const branch = await currentBranch();
      expect(branch).toBe(beforeTitle);
      await request("turn/start", {
        threadId: original, cwd, piBranchId: branch, clientUserMessageId: id,
        input: [{ type: "text", text: id }],
      });
      expect((await receive("turn/completed")).params.turn.status).toBe("completed");
    }
    // A local steer may have exactly the same text as a later phone
    // submission. Interruption after the first copy must not confirm both.
    for (const first of ["interrupted turn", "use map", "restored draft"]) {
      inbox.length = 0;
      const { turn } = await request("turn/start", {
        threadId: original, cwd, piBranchId: beforeTitle, clientUserMessageId: "open-" + first,
        input: [{ type: "text", text: "wait for steer" }],
      });
      const restore = first === "restored draft";
      for (const text of restore ? [] : [first, "check hours"]) {
        const queued = once(desktop.stdout!, "data");
        desktop.stdin!.write("/enqueue " + text + "\n");
        await queued;
      }
      const clientId = "steer-" + first;
      const steer = () => request("turn/steer", {
        threadId: original, expectedTurnId: turn.id, clientUserMessageId: clientId,
        input: [{ type: "text", text: first }],
      });
      expect(await steer()).toMatchObject({ turnId: turn.id });
      // The terminal can restore its queue to the editor without
      // stopping the active run. Resubmitting that draft is a local input.
      if (restore) desktop.stdin!.write("/restore\n/enqueue " + first + "\n");
      desktop.stdin!.write("/drain\n");
      const finished = (await receive("turn/completed")).params.turn;
      const stopped = first === "interrupted turn";
      expect(finished).toMatchObject({ id: turn.id, status: stopped ? "interrupted" : "completed" });
      const native = expect.stringMatching(/^pi-native-/);
      const expected = stopped || restore ? [native] : [native, native, clientId];
      const owners = (items: { type: string; clientId: string }[]) =>
        items.filter(item => item.type === "userMessage").slice(1).map(item => item.clientId);
      expect(owners(inbox.filter(frame => frame.method === "item/completed").map(frame => frame.params.item))).toEqual(expected);
      const history = await request("thread/turns/list", { threadId: original, sortDirection: "asc", limit: 100 });
      expect(owners(history.data.at(-1).items)).toEqual(expected);
      if (stopped || restore) await expect(steer()).rejects.toThrow();
      else expect(await steer()).toMatchObject({ turnId: turn.id });
    }
    const startSteeredTurn = () => request("turn/start", {
      threadId: original, cwd, piBranchId: beforeTitle, clientUserMessageId: "before-native-steer",
      input: [{ type: "text", text: "wait for steer" }],
    });
    const steered = await startSteeredTurn();
    desktop.stdin!.write("interrupted turn\n");
    expect((await receive("turn/completed")).params.turn).toMatchObject({ id: steered.turn.id, status: "interrupted" });
    expect((await startSteeredTurn()).turn).toMatchObject({ id: steered.turn.id, status: "interrupted" });
    desktop.stdin!.end();
    await once(desktop, "close");
    const reopened = await request("thread/turns/list", { threadId: original, sortDirection: "asc", limit: 100 });
    expect(reopened.data).toHaveLength(finalPage.data.length + 6);
    const final = reopened.data.at(-1);
    expect(final).toMatchObject({ id: steered.turn.id, status: "interrupted" });
    expect(final.items[2]).toMatchObject({ type: "userMessage", clientId: expect.stringMatching(/^pi-native-/) });
    expect(JSON.stringify(reopened.data)).not.toContain("unaccepted input");

    const fresh = (await request("thread/start", { cwd })).thread;
    inbox.length = 0;
    await request("turn/start", {
      threadId: fresh.id, cwd, piBranchId: fresh.piBranchId, clientUserMessageId: "rpc-title",
      input: [{ type: "text", text: "rename during RPC" }],
    });
    await receive("turn/completed");
    const changedAfterRPC = await request("thread/read", { threadId: fresh.id });
    expect(changedAfterRPC.thread.piBranchId).not.toBe(fresh.piBranchId);
    expect(inbox.some((frame) => frame.method === "_mimi/pi/branchChanged" && frame.params.threadId === fresh.id)).toBe(true);
    await request("turn/start", {
      threadId: fresh.id, cwd, piBranchId: changedAfterRPC.thread.piBranchId, clientUserMessageId: "new-branch",
      input: [{ type: "text", text: "continued" }],
    });
    expect((await receive("turn/completed")).params.turn.status).toBe("completed");
  } finally {
    socket?.destroy();
    desktop?.kill();
    if (server.exitCode === null) {
      server.kill();
      await once(server, "close");
    }
    rmSync(cwd, { recursive: true, force: true });
  }
}, 30000);
