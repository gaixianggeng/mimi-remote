import { expect, test } from "bun:test";
import { PassThrough } from "node:stream";
import { AcpClient } from "../src/acp/client.ts";
import type { AcpSessionUpdate } from "../src/acp/types.ts";

interface LoadCommand {
  id: number;
  method: string;
  params: { sessionId: string; cwd?: string };
}

function transport() {
  const stdin = new PassThrough();
  const stdout = new PassThrough();
  const calls: LoadCommand[] = [];
  stdin.on("data", (line) => calls.push(JSON.parse(String(line)) as LoadCommand));
  const write = (frame: unknown) => stdout.write(`${JSON.stringify(frame)}\n`);
  return {
    stdin,
    stdout,
    calls,
    async close() { stdout.end(); stdin.end(); },
    async initialize(client: AcpClient, resume: unknown = {}) {
      const ready = client.initialize();
      write({
        jsonrpc: "2.0", id: calls.at(-1)!.id,
        result: { protocolVersion: 1, agentCapabilities: { sessionCapabilities: { resume } } },
      });
      await ready;
    },
    reply(call: LoadCommand) { write({ jsonrpc: "2.0", id: call.id, result: { sessionId: call.params.sessionId } }); },
    update(sessionId: string, text: string) {
      write({
        jsonrpc: "2.0",
        method: "session/update",
        params: { sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
      });
    },
  };
}

// Drain promise continuations and stream delivery while no RPC response is pending in the fake transport.
const settle = () => new Promise<void>((resolve) => setImmediate(resolve));

function messageText(update: AcpSessionUpdate): string | undefined {
  return update.sessionUpdate === "agent_message_chunk" ? update.content?.text : undefined;
}

test("overlapping same-session replay calls never leave a finished capture installed", async () => {
  const wire = transport();
  const live: string[] = [];
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" }, replaySettleMs: 0 });
  client.onSession("thread", (update) => live.push(messageText(update) ?? ""));
  try {
    const first = client.sessionLoadWithReplay("thread", "/project");
    const second = client.sessionLoadWithReplay("thread", "/project");
    await settle();

    // Finish the earlier request first when run against the old implementation.
    wire.update("thread", "history");
    wire.reply(wire.calls[0]!);
    await first;
    if (wire.calls[1]) wire.reply(wire.calls[1]);
    const result = await second;
    wire.update("thread", "live");
    await settle();

    expect(live).toEqual(["live"]);
    expect(client.hasPendingWork).toBe(false);
    expect(result.updates.map(messageText)).toEqual(["history"]);
    expect(wire.calls.map((call) => call.method)).toEqual(["session/load"]);
  } finally {
    await client.close();
  }
});

test("different replay scopes serialize per session and leave other sessions independent", async () => {
  const wire = transport();
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" }, replaySettleMs: 0 });
  try {
    const first = client.sessionLoadWithReplay("thread", "/original");
    const second = client.sessionLoadWithReplay("thread", "/different");
    const unrelated = client.sessionLoadWithReplay("other-thread", "/project");
    await settle();
    expect(wire.calls.map(({ params }) => [params.sessionId, params.cwd])).toEqual([
      ["thread", "/original"],
      ["other-thread", "/project"],
    ]);

    wire.update("thread", "first history");
    wire.reply(wire.calls[0]!);
    wire.reply(wire.calls[1]!);
    expect((await first).updates.map(messageText)).toEqual(["first history"]);
    await unrelated;
    await settle();
    expect(wire.calls[2]?.params.cwd).toBe("/different");
    wire.update("thread", "second history");
    wire.reply(wire.calls[2]!);
    expect((await second).updates.map(messageText)).toEqual(["second history"]);
    expect(client.hasPendingWork).toBe(false);
  } finally {
    await client.close();
  }
});

test("a timed-out replay waiter does not send an abandoned load", async () => {
  const wire = transport();
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" }, replaySettleMs: 0 });
  try {
    const first = client.sessionLoadWithReplay("thread", "/original", [], 0);
    const queued = client.sessionLoadWithReplay("thread", "/different", [], 10);
    await expect(queued).rejects.toThrow("replay queue");
    expect(wire.calls).toHaveLength(1);
    wire.reply(wire.calls[0]!);
    await first;
    await settle();
    expect(wire.calls).toHaveLength(1);
    expect(client.hasPendingWork).toBe(false);
  } finally {
    await client.close();
  }
});

test("closing ACP settles the replay owner, coalesced callers and queued callers", async () => {
  const wire = transport();
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" }, replaySettleMs: 0 });
  const outcomes = Promise.allSettled([
    client.sessionLoadWithReplay("thread", "/project", [], 0),
    client.sessionLoadWithReplay("thread", "/project", [], 0),
    client.sessionLoadWithReplay("thread", "/different", [], 0),
  ]);
  await settle();
  expect(wire.calls).toHaveLength(1);
  await client.close();
  expect((await outcomes).map(({ status }) => status)).toEqual(["rejected", "rejected", "rejected"]);
  expect(wire.calls).toHaveLength(1);
  expect(client.hasPendingWork).toBe(false);
});

test("history cleanup completes before a new load can claim the session", async () => {
  const wire = transport();
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" }, replaySettleMs: 0 });
  try {
    const history = client.sessionLoadWithReplay("thread", "/project", undefined, undefined, () => true);
    await settle();
    wire.reply(wire.calls[0]!);
    await settle();
    expect(wire.calls[1]?.method).toBe("session/close");

    const turn = client.sessionLoadWithReplay("thread", "/project");
    await settle();
    expect(wire.calls).toHaveLength(2);
    wire.reply(wire.calls[1]!);
    await history;
    await settle();
    expect(wire.calls[2]?.method).toBe("session/load");
    wire.reply(wire.calls[2]!);
    await turn;
  } finally {
    await client.close();
  }
});

test("a turn joining a history load keeps the loaded session open", async () => {
  const wire = transport();
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" }, replaySettleMs: 0 });
  try {
    const history = client.sessionLoadWithReplay("thread", "/project", undefined, undefined, () => true);
    const turn = client.sessionLoadWithReplay("thread", "/project");
    await settle();
    wire.reply(wire.calls[0]!);
    await Promise.all([history, turn]);
    expect(wire.calls.map((call) => call.method)).toEqual(["session/load"]);
  } finally {
    await client.close();
  }
});

test("the owner timeout quarantines late history on this ACP transport", async () => {
  const wire = transport();
  const live: string[] = [];
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" }, replaySettleMs: 0 });
  client.onSession("thread", (event) => live.push(messageText(event) ?? ""));
  client.onSession("other-thread", (event) => live.push(messageText(event) ?? ""));
  try {
    await expect(client.sessionLoadWithReplay("thread", "/project", [], 10)).rejects.toThrow("timed out");
    const old = wire.calls[0]!;
    wire.update("thread", "abandoned replay before response");
    wire.reply(old);
    wire.update("thread", "abandoned replay after response");
    wire.update("other-thread", "healthy live update");
    await settle();
    expect(live).toEqual(["healthy live update"]);

    await expect(client.sessionLoadWithReplay("thread", "/project")).rejects.toThrow("reconnect");
    await expect(client.sessionPrompt("thread", [])).rejects.toThrow("reconnect");
    expect(wire.calls).toHaveLength(1);
    expect(client.hasPendingWork).toBe(false);

    const healthy = client.sessionLoadWithReplay("other-thread", "/project");
    await settle();
    wire.update("other-thread", "healthy replay");
    wire.reply(wire.calls[1]!);
    expect((await healthy).updates.map(messageText)).toEqual(["healthy replay"]);
  } finally {
    await client.close();
  }
});

test("a prompt waits for replay quiescence and keeps history out of live updates", async () => {
  const wire = transport();
  const live: string[] = [];
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" }, replaySettleMs: 10 });
  client.onSession("thread", (event) => live.push(messageText(event) ?? ""));
  try {
    const history = client.sessionLoadWithReplay("thread", "/project");
    const prompt = client.sessionPrompt("thread", []);
    await settle();
    expect(wire.calls.map((call) => call.method)).toEqual(["session/load"]);
    wire.reply(wire.calls[0]!);
    wire.update("thread", "trailing history");
    expect((await history).updates.map(messageText)).toEqual(["trailing history"]);
    await settle();
    expect(wire.calls.map((call) => call.method)).toEqual(["session/load", "session/prompt"]);
    await expect(client.sessionLoadWithReplay("thread", "/project")).rejects.toThrow("already prompting");
    wire.update("thread", "live");
    wire.reply(wire.calls[1]!);
    await prompt;
    expect(live).toEqual(["live"]);
  } finally {
    await client.close();
  }
});

test("a prompt waiting on a timed-out load rejects without writing to ACP", async () => {
  const wire = transport();
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" }, replaySettleMs: 0 });
  try {
    const history = client.sessionLoadWithReplay("thread", "/project", [], 10);
    const prompt = client.sessionPrompt("thread", []);
    const outcomes = await Promise.allSettled([history, prompt]);
    expect(outcomes.map(({ status }) => status)).toEqual(["rejected", "rejected"]);
    expect(wire.calls.map((call) => call.method)).toEqual(["session/load"]);
  } finally {
    await client.close();
  }
});

test("only a negotiated ACP v1 capability object enables resume", async () => {
  for (const resume of [false, true, "true", null, [], 1]) {
    const wire = transport();
    const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" } });
    try {
      await wire.initialize(client, resume);
      expect(client.supportsSessionResume).toBe(false);
      expect(await client.sessionResume("thread", "/project")).toBeUndefined();
      expect(wire.calls.map(({ method }) => method)).toEqual(["initialize"]);
    } finally {
      await client.close();
    }
  }
});

test("resume waits for a draining load and close, but has no replay window of its own", async () => {
  const wire = transport();
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" }, replaySettleMs: 50 });
  const live: string[] = [];
  client.onSession("thread", (event) => live.push(messageText(event) ?? ""));
  try {
    await wire.initialize(client);
    const history = client.sessionLoadWithReplay("thread", "/project", [], 1000, () => true);
    await settle();
    wire.reply(wire.calls[1]!);
    const resume = client.sessionResume("thread", "/project");
    wire.update("thread", "delayed replay");
    for (let i = 0; i < 100 && wire.calls.length < 3; i++) await Bun.sleep(5);
    expect(wire.calls.map(({ method }) => method)).toEqual(["initialize", "session/load", "session/close"]);
    wire.reply(wire.calls[2]!);
    expect((await history).updates.map(messageText)).toEqual(["delayed replay"]);
    await settle();
    expect(wire.calls[3]?.method).toBe("session/resume");
    const prompt = client.sessionPrompt("thread", []);
    await settle();
    expect(wire.calls).toHaveLength(4);
    wire.reply(wire.calls[3]!);
    await settle();
    expect(wire.calls[4]?.method).toBe("session/prompt");
    wire.update("thread", "new reply");
    wire.reply(wire.calls[4]!);
    await Promise.all([resume, prompt]);
    expect(live).toEqual(["new reply"]);
  } finally {
    await client.close();
  }
});

test("a history request during resume needs its own capture, never the empty resume response", async () => {
  const wire = transport();
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" }, replaySettleMs: 0 });
  try {
    await wire.initialize(client);
    const resume = client.sessionResume("thread", "/project");
    const history = client.sessionLoadWithReplay("thread", "/project");
    await settle();
    expect(wire.calls.map(({ method }) => method)).toEqual(["initialize", "session/resume"]);
    wire.reply(wire.calls[1]!);
    await resume;
    await settle();
    expect(wire.calls[2]?.method).toBe("session/load");
    wire.update("thread", "full history");
    wire.reply(wire.calls[2]!);
    expect((await history).updates.map(messageText)).toEqual(["full history"]);
  } finally {
    await client.close();
  }
});

test("a resume timeout blocks the waiting prompt and quarantines late frames", async () => {
  const wire = transport();
  const client = new AcpClient(wire, { clientInfo: { name: "test", version: "1" } });
  const live: string[] = [];
  client.onSession("thread", (event) => live.push(messageText(event) ?? ""));
  try {
    await wire.initialize(client);
    const results = await Promise.allSettled([
      client.sessionResume("thread", "/project", [], 10), client.sessionPrompt("thread", []),
    ]);
    expect(results.map(({ status }) => status)).toEqual(["rejected", "rejected"]);
    wire.reply(wire.calls[1]!);
    wire.update("thread", "stale");
    await settle();
    await expect(client.sessionResume("thread", "/project")).rejects.toThrow("reconnect");
    expect(live).toEqual([]);
    expect(wire.calls.map(({ method }) => method)).toEqual(["initialize", "session/resume"]);
    expect(client.hasPendingWork).toBe(false);
  } finally {
    await client.close();
  }
});

test("resume checks the current account immediately before writing to ACP", async () => {
  const wire = transport();
  const client = new AcpClient(wire, {
    clientInfo: { name: "test", version: "1" },
    assertAccountAvailable: () => { throw new Error("account unavailable"); },
  });
  try {
    await wire.initialize(client);
    await expect(client.sessionResume("thread", "/project")).rejects.toThrow("account unavailable");
    expect(wire.calls.map(({ method }) => method)).toEqual(["initialize"]);
  } finally {
    await client.close();
  }
});
