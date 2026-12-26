import { test, expect } from "bun:test";
import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { appendFileSync, chmodSync, copyFileSync, existsSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createConnection, type Socket } from "node:net";
import { resolve } from "node:path";
import { createInterface } from "node:readline";

const adapter = resolve(import.meta.dir, "../dist/mimi-pi-adapter");
const extension = resolve(import.meta.dir, "../dist/mimi-pi.js");

test("phone and Pi terminal hand off one native transcript and preserve user IDs across replay", async () => {
  const cwd = realpathSync(mkdtempSync("/tmp/mimi-pi-test-"));
  const env = { ...process.env, HOME: cwd, TEST_PI_EXTENSION: extension };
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
    desktop = spawn(pi, ["--session-id", "native"], { cwd, env });
    await once(desktop.stdout!, "data");
    desktop.stdin!.write("first on desktop\n");
    const changed = await receive("_mimi/pi/threadListChanged");
    expect(changed.params).toEqual({ cwd });
    const listed = await request("thread/list", { cwd });
    expect(listed.data.map((row: any) => row.preview)).toEqual(["first on desktop"]);
    desktop.stdin!.end();
    await once(desktop, "close");

    const threadId = (await request("thread/start", { cwd })).thread.id;
    const send = (text: string, id: string) => request("turn/start", {
      threadId, cwd, input: [{ type: "text", text }], clientUserMessageId: id,
    });
    const history = async () => (await request("thread/turns/list", { threadId, sortDirection: "asc", itemsView: "full" }))
      .data.map((turn: Record<string, any>) => turn.items[0]);
    await expect(send("/quit", "no")).rejects.toThrow();
    await expect(request("thread/resume", { threadId, cwd: "/" })).rejects.toThrow();
    const first = await send("from phone", "mobile-1");
    await receive("turn/completed");
    expect((await send("from phone", "mobile-1")).turn.id).toBe(first.turn.id);
    await expect(send("changed", "mobile-1")).rejects.toThrow();
    await send("immediate follow-up", "mobile-2");
    await receive("turn/completed");
    expect((await history()).map((item: any) => item.clientId)).toEqual(["mobile-1", "mobile-2"]);
    inbox.length = 0;

    desktop = spawn(pi, ["--session-id", threadId], { cwd, env });
    await once(desktop.stdout!, "data");
    await request("thread/resume", { threadId, cwd });
    // A competing TUI cannot take over an occupied session.
    expect(spawnSync(pi, ["--session-id", threadId], { cwd, env, timeout: 2000 }).status).toBe(4);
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
    expect((await receive("turn/completed")).params.turn.id).not.toBe(resumed.turn.id);
    expect((await receive("turn/completed")).params.turn.id).toBe(resumed.turn.id);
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
    expect(items[4].clientId).toBe("mobile-3");
    expect(items[5].clientId).not.toBe("deferred");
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
      "transformed by extension", "during settle", "terminal closed 🙂",
    ]);

    // One Pi transcript may contain several branches. This new leaf forks
    // immediately after the first response, not after the penultimate line.
    appendFileSync(`${cwd}/${threadId}.jsonl`, JSON.stringify({
      type: "message", id: "branch", parentId: "2",
      message: { role: "user", timestamp: 1700000000100, content: "alternate branch" },
    }) + "\n");
    expect((await history()).map((item: any) => item.content[0].text)).toEqual(["from phone", "alternate branch"]);
    writeFileSync(`${cwd}/.mimi-pi/${threadId}.sock`, "stale socket");
    await expect(send("ambiguous owner", "mobile-5")).rejects.toThrow();
    expect(await history()).toHaveLength(2);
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
