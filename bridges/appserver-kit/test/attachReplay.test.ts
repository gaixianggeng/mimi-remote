import { expect, test } from "bun:test";
import { PassThrough, Writable } from "node:stream";
import { notificationFrame, type OutboundFrame } from "../src/rpc/frames.ts";
import { ATTACH_METHOD, ATTACHED_METHOD, serveConnection } from "../src/server/connection.ts";
import { Router, type Handler } from "../src/server/router.ts";
import { SessionRegistry } from "../src/session/registry.ts";

const sessionKey = "synthetic";
const log = () => {};
const large = "s".repeat(33_000);
const notification = (n: number, delta = "") => notificationFrame("item/agentMessage/delta", { n, delta });

async function until(check: () => boolean) {
  const limit = Date.now() + 3_000;
  while (!check()) {
    if (Date.now() > limit) throw new Error("timed out waiting for frame");
    await Bun.sleep(5);
  }
}

function connect(registry: SessionRegistry, options: {
  cursor?: number;
  legacy?: boolean;
  gate?: Promise<void>;
  sink?: Writable;
  handlers?: [string, Handler][];
  onAnswer?: (frame: OutboundFrame) => void;
} = {}) {
  const input = new PassThrough();
  const output = options.sink ?? new PassThrough();
  const frames: OutboundFrame[] = [];
  if (!options.sink) output.on("data", (chunk) => frames.push(JSON.parse(chunk.toString())));
  const done = serveConnection(input, output, {
    registry,
    prioritizeStartupRPC: !options.legacy,
    onClientResponse: (_, __, frame) => options.onAnswer?.(frame),
    log,
    router: new Router(new Map<string, Handler>([
      ["initialize", () => ({ ready: true })],
      ["thread/list", async () => {
        await options.gate;
        return { data: [] };
      }],
      ...options.handlers ?? [],
    ]), log),
  });
  const send = (frame: OutboundFrame) => input.write(JSON.stringify({ jsonrpc: "2.0", ...frame }) + "\n");
  send({ method: ATTACH_METHOD, params: { sessionKey, lastSeen: options.cursor } });
  return { frames, send, output, async close() { input.end(); await done; } };
}

test("1,900 deltas: init and slow first page precede replay; notifications, approvals and live events stay ordered", async () => {
  const registry = new SessionRegistry();
  const { session } = registry.resolve(sessionKey);
  const delta = "s".repeat(1_620);
  for (let i = 0; i < 1_900; i++) session.publish(notification(i, delta));
  session.publishRequest("old", "test/approval", {});
  session.resolveRequest("old");
  session.publish(notificationFrame("serverRequest/resolved", { id: "old" }));
  session.publishRequest("open", "test/approval", {});

  let release!: () => void;
  const gate = new Promise<void>((resolve) => { release = resolve; });
  const client = connect(registry, { cursor: 0, gate });
  await until(() => client.frames.length > 0);
  expect(client.frames.map((f) => f.method)).toEqual([ATTACHED_METHOD]);
  client.send({ id: 1, method: "initialize" });
  await until(() => client.frames.length >= 2);
  client.send({ method: "initialized" });
  client.send({ id: 2, method: "thread/list" });
  session.publish(notification(1_900));
  await Bun.sleep(25);
  expect(client.frames.map((f) => f.id)).toEqual([undefined, 1]);
  release();
  await until(() => client.frames.length >= 1_906);
  expect(client.frames[2]).toMatchObject({ id: 2, result: { data: [] } });
  expect(client.frames.slice(3, 1_903).map((f) => f._alleycat_seq)).toEqual(Array.from({ length: 1_900 }, (_, i) => i + 1));
  expect(client.frames[1_903]).toMatchObject({ method: "serverRequest/resolved", _alleycat_seq: 1_902 });
  expect(client.frames[1_904]).toMatchObject({
    method: "serverRequest/replay", params: { outstanding: [{ id: "open", method: "test/approval", params: {} }] },
  });
  expect(client.frames[1_905]?._alleycat_seq).toBe(1_904);
  session.publish(notification(1_901));
  expect(client.frames.at(-1)?._alleycat_seq).toBe(1_905);
  await client.close();
});

test("takeover stops the old pump; a queued frame was never attempted, and an observer need not initialize", async () => {
  const registry = new SessionRegistry();
  const { session } = registry.resolve(sessionKey);
  for (let i = 1; i <= 5; i++) session.publish(notification(i, large));
  const a = connect(registry, { cursor: 0 });
  await until(() => a.frames.length > 0);
  const b = connect(registry);
  await until(() => b.frames.length === 6);
  expect(b.frames.slice(1).map((f) => f._alleycat_seq)).toEqual([1, 2, 3, 4, 5]);
  expect(a.frames).toHaveLength(1);
  await a.close();
  session.publish(notification(6));
  expect(b.frames.at(-1)?._alleycat_seq).toBe(6);
  await b.close();
});

test("backpressure pauses replay and resumes exactly once after drain", async () => {
  const registry = new SessionRegistry();
  const { session } = registry.resolve(sessionKey);
  for (let i = 1; i <= 4; i++) session.publish(notification(i, large));
  const seen: number[] = [];
  let resume!: () => void;
  const sink = new Writable({
    highWaterMark: 1,
    write(chunk, _, callback) {
      const frame = JSON.parse(chunk.toString());
      if (frame._alleycat_seq) seen.push(frame._alleycat_seq);
      if (frame._alleycat_seq === 1) resume = callback;
      else callback();
    },
  });
  const c = connect(registry, { cursor: 0, sink });
  c.send({ id: 1, method: "thread/list" });
  await until(() => seen.length > 0);
  session.publish(notification(5));
  expect(seen).toEqual([1]);
  resume();
  await until(() => seen.length === 5);
  expect(seen).toEqual([1, 2, 3, 4, 5]);
  expect(sink.listenerCount("drain")).toBe(0);
  await c.close();
});

test.each(["missing", "zero"])("overflow with %s cursor reports drift and restores pending decisions", async (cursor) => {
  const registry = new SessionRegistry();
  const { session } = registry.resolve(sessionKey);
  session.publish(notification(0, large));
  const c = connect(registry, { cursor: 0 });
  await until(() => c.frames.length === 1);
  session.publishRequest("open", "test/approval", {});
  for (let i = 0; i < 4_096; i++) session.publish(notification(i));
  expect(c.output.destroyed).toBe(true);
  // 断开后同一轮仍可能有新事件，不能把已销毁的输出当成已尝试投递。
  session.publish(notification(4_096));
  await c.close();
  const again = connect(registry, { cursor: cursor === "zero" ? 0 : undefined });
  await until(() => again.frames.length >= 2);
  expect(again.frames[0]).toMatchObject({ params: { kind: "driftReload" } });
  expect(again.frames[1]?.method).toBe("serverRequest/replay");
  await again.close();
});

test("legacy callers preserve immediate replay and an explicit safe cursor only replays the tail", async () => {
  const registry = new SessionRegistry();
  const { session } = registry.resolve(sessionKey);
  for (let i = 0; i < 4; i++) session.publish(notification(i, large));
  for (const legacy of [true, false]) {
    const c = connect(registry, { legacy, cursor: 2 });
    c.send({ id: 1, method: "initialize" });
    await c.close();
    const order = c.frames.map((f) => f._alleycat_seq ?? f.method ?? "reply");
    expect(order).toEqual(legacy ? [ATTACHED_METHOD, 3, 4, "reply"] : [ATTACHED_METHOD, "reply", 3, 4]);
  }
});

test("a delayed approval snapshot never resurrects an answered request; live resolutions remain in order", async () => {
  const registry = new SessionRegistry();
  const { session } = registry.resolve(sessionKey);
  session.publish(notification(0, large));
  session.publishRequest("old", "test/approval", {});
  const c = connect(registry, { cursor: 0 });
  await until(() => c.frames.length > 0);
  session.publishRequest("recent", "test/approval", {});
  for (const id of ["old", "recent"]) {
    session.resolveRequest(id);
    session.publish(notificationFrame("serverRequest/resolved", { requestId: id }));
  }
  c.send({ id: 1, method: "thread/list" });
  await c.close();
  expect(c.frames.map((f) => f.method)).toEqual([
    ATTACHED_METHOD, undefined, "item/agentMessage/delta", "serverRequest/resolved", "serverRequest/resolved",
  ]);
  expect(c.frames.slice(2).map((f) => f._alleycat_seq)).toEqual([1, 4, 5]);
});

test("healthy attach and small replay do not gate live notifications on a handshake or list", async () => {
  const registry = new SessionRegistry();
  for (const count of [0, 1]) {
    const c = connect(registry, { cursor: 0 });
    await until(() => c.frames.length > 0);
    const { session } = registry.resolve(sessionKey);
    session.publish(notification(count));
    expect(c.frames.at(-1)?._alleycat_seq).toBe(count + 1);
    await c.close();
  }
});

test.each(["thread/read", "thread/turns/list", "thread/resume", "turn/start"])(
  "%s: a terminal A cannot arrive after the reply restoring live B",
  async (method) => {
    const registry = new SessionRegistry();
    const { session } = registry.resolve(sessionKey);
    session.publish(notification(1, large));
    session.publish(notificationFrame("turn/completed", { turn: { id: "A", status: "completed" } }));
    session.publish(notificationFrame("turn/started", { turn: { id: "B", status: "inProgress" } }));
    const c = connect(registry, { cursor: 0, handlers: [[method, () => ({ activeTurnId: "B" })]] });
    c.send({ id: 1, method: "initialize" });
    await until(() => c.frames.length >= 2);
    c.send({ id: 2, method });
    // No list RPC follows a direct resume. Replay must start without the 1.5s list grace period.
    await until(() => c.frames.some((f) => f.id === 2));
    expect(c.frames.map((f) => f.method ?? f.id)).toEqual([
      ATTACHED_METHOD, 1, "item/agentMessage/delta", "turn/completed", "turn/started", 2,
    ]);
    expect(c.frames.at(-1)?.result).toEqual({ activeTurnId: "B" });
    await c.close();
  },
  1_200,
);

test("only the first admitted list can overtake replay even if a later page finishes first", async () => {
  const registry = new SessionRegistry();
  registry.resolve(sessionKey).session.publish(notification(0, large));
  let release!: () => void;
  const gate = new Promise<void>((resolve) => { release = resolve; });
  let requests = 0;
  const c = connect(registry, { cursor: 0, handlers: [["thread/list", async () => {
    const page = ++requests;
    if (page === 1) await gate;
    return { page };
  }]] });
  c.send({ id: 1, method: "thread/list" });
  c.send({ id: 2, method: "thread/list" });
  await until(() => requests === 2);
  expect(c.frames).toHaveLength(1);
  release();
  await until(() => c.frames.length === 4);
  expect(c.frames.map((f) => f.method ?? f.id)).toEqual([ATTACHED_METHOD, 1, "item/agentMessage/delta", 2]);
  await c.close();
});

test("a write awaiting permission drains replay and can receive the decision before replying", async () => {
  const registry = new SessionRegistry();
  const { session } = registry.resolve(sessionKey);
  session.publish(notification(0, large));
  let resolve!: (answer: unknown) => void;
  const answer = new Promise((done) => { resolve = done; });
  const c = connect(registry, {
    cursor: 0,
    handlers: [["turn/start", () => {
      session.publishRequest("q", "test/approval", {});
      return answer;
    }]],
    onAnswer: (frame) => {
      if (frame.id !== "q") return;
      session.resolveRequest("q");
      session.publish(notificationFrame("serverRequest/resolved", { requestId: "q" }));
      resolve(frame.result);
    },
  });
  c.send({ id: 1, method: "turn/start" });
  await until(() => c.frames.some((f) => f.id === "q"));
  c.send({ id: "q", result: { decision: "decline" } });
  await until(() => c.frames.some((f) => f.id === 1));
  expect(c.frames.map((f) => f.method ?? f.id)).toEqual([
    ATTACHED_METHOD, "item/agentMessage/delta", "test/approval", "serverRequest/resolved", 1,
  ]);
  expect(c.frames.at(-1)?.result).toEqual({ decision: "decline" });
  await c.close();
});

test("takeover retires a queued reply without dispatching an old write later", async () => {
  const registry = new SessionRegistry();
  registry.resolve(sessionKey).session.publish(notification(0, large));
  const sent: OutboundFrame[] = [];
  let resume!: () => void;
  const sink = new Writable({
    highWaterMark: 1,
    write(chunk, _, callback) {
      sent.push(JSON.parse(chunk.toString()));
      // Hold the attach acknowledgement under backpressure; admission must remain synchronous.
      if (sent.length === 1) resume = callback;
      else callback();
    },
  });
  let writes = 0;
  const old = connect(registry, { cursor: 0, sink, handlers: [["turn/start", () => ++writes]] });
  old.send({ id: 1, method: "turn/start" });
  await until(() => writes === 1);
  const current = connect(registry, { cursor: 0 });
  await until(() => current.frames.length === 1);
  old.send({ id: 2, method: "turn/start" });
  resume();
  await old.close();
  await current.close();
  expect(writes).toBe(1);
  expect(sent.map((f) => f.method)).toEqual([ATTACHED_METHOD]);
  expect(current.frames.map((f) => f.method)).toEqual([ATTACHED_METHOD, "item/agentMessage/delta"]);
});
