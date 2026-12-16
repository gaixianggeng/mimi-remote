import { expect, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import { defaultSpawnAgyTransport, SharedReadonlyAcp } from "../src/agy/binary.ts";
import { FakeAgyWorld } from "./support/fake-agy.ts";

function gate() {
  let open!: () => void;
  const wait = new Promise<void>((resolve) => { open = resolve; });
  return { open, wait };
}

function delayExit(close: () => Promise<void>) {
  const closing = gate();
  const exited = gate();
  let calls = 0;
  return {
    closing: closing.wait,
    release: exited.open,
    get calls() { return calls; },
    async close() {
      calls++;
      closing.open();
      await exited.wait;
      await close();
    },
  };
}

test("a missing agy executable rejects ACP startup with the spawn error", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "mimi-missing-agy-"));
  const executable = path.join(dir, "missing-agy");
  const shared = new SharedReadonlyAcp(() => executable, defaultSpawnAgyTransport, () => ({}));
  try {
    await expect(shared.acquire()).rejects.toMatchObject({ code: "ENOENT" });
  } finally {
    await shared.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test("a list deadline releases its cold-start waiter while a turn still needs the same startup", async () => {
  const world = new FakeAgyWorld();
  const initialized = gate();
  const shared = new SharedReadonlyAcp(() => "fake-agy", (opts) => {
    const inner = world.spawnTransport(opts);
    const stdin = new PassThrough();
    initialized.wait.then(() => stdin.pipe(inner.stdin));
    return { ...inner, stdin };
  });
  const controller = new AbortController();
  try {
    const list = shared.use((client) => client.sessionList(100, controller.signal), { signal: controller.signal });
    const turnClient = shared.acquire();
    controller.abort();
    await expect(list).rejects.toThrow("aborted");
    initialized.open();
    const client = await turnClient;
    expect(await client.sessionList()).toEqual([]);
    expect(world.spawns).toHaveLength(1);
  } finally {
    initialized.open();
    await shared.close();
  }
});

test("cold-start list deadlines return while cancelled initialization is still exiting", async () => {
  const world = new FakeAgyWorld();
  let firstExit: ReturnType<typeof delayExit> | undefined;
  const shared = new SharedReadonlyAcp(() => "fake-agy", (opts) => {
    const inner = world.spawnTransport(opts);
    if (world.spawns.length > 1) return inner;
    const stdin = new PassThrough();
    firstExit = delayExit(() => {
      stdin.end();
      return inner.close();
    });
    return { ...inner, stdin, close: firstExit.close };
  });
  const controller = new AbortController();
  try {
    const list = shared.use((client) => client.sessionList(100, controller.signal), { signal: controller.signal });
    controller.abort();
    await expect(list).rejects.toThrow("aborted");
    await firstExit!.closing;

    const retry = new AbortController();
    const retryList = shared.use((client) => client.sessionList(100, retry.signal), { signal: retry.signal });
    retry.abort();
    await expect(retryList).rejects.toThrow("aborted");
    const next = shared.acquire();
    expect(world.spawns).toHaveLength(1);
    firstExit!.release();
    expect(await (await next).sessionList()).toEqual([]);
    expect(world.spawns).toHaveLength(2);
    expect(firstExit!.calls).toBe(1);
  } finally {
    firstExit?.release();
    await shared.close();
  }
});

test("an idle stalled list releases the process before another writer can open the directory", async () => {
  const listStarted = gate();
  let firstExit: ReturnType<typeof delayExit> | undefined;
  const world = new FakeAgyWorld({
    beforeListReply: async () => {
      if (world.spawns.length === 1) {
        listStarted.open();
        await new Promise<void>(() => {});
      }
    },
  });
  const shared = new SharedReadonlyAcp(() => "fake-agy", (opts) => {
    const inner = world.spawnTransport(opts);
    if (world.spawns.length > 1) return inner;
    firstExit = delayExit(inner.close);
    return { ...inner, close: firstExit.close };
  });
  const controller = new AbortController();
  try {
    const first = await shared.acquire();
    const list = shared.use((client) => client.sessionList(15_000, controller.signal), { signal: controller.signal });
    await listStarted.wait;
    controller.abort();
    await expect(list).rejects.toThrow("aborted");
    await firstExit!.closing;
    const next = shared.acquire();
    const retry = new AbortController();
    const waitingForExit = shared.acquire({ signal: retry.signal });
    retry.abort();
    await expect(waitingForExit).rejects.toThrow("aborted");
    expect(world.spawns).toHaveLength(1);
    firstExit!.release();
    const second = await next;
    expect(first.isClosed).toBe(true);
    expect(await second.sessionList()).toEqual([]);
    expect(world.spawns).toHaveLength(2);
  } finally {
    firstExit?.release();
    await shared.close();
  }
});

test("stdout EOF retires the current ACP once and waits for its process to exit", async () => {
  const world = new FakeAgyWorld();
  let firstExit: ReturnType<typeof delayExit> | undefined;
  let endStdout!: () => void;
  const shared = new SharedReadonlyAcp(() => "fake-agy", (opts) => {
    const inner = world.spawnTransport(opts);
    if (world.spawns.length > 1) return inner;
    const stdout = new PassThrough();
    inner.stdout.pipe(stdout);
    endStdout = () => {
      inner.stdout.unpipe(stdout);
      stdout.end();
    };
    firstExit = delayExit(inner.close);
    return { ...inner, stdout, close: firstExit.close };
  });
  try {
    const first = await shared.acquire();
    endStdout();
    await firstExit!.closing;
    expect(first.isClosed).toBe(true);
    expect(firstExit!.calls).toBe(1);

    const next = shared.acquire();
    expect(world.spawns).toHaveLength(1);
    firstExit!.release();
    expect(await (await next).sessionList()).toEqual([]);
    expect(world.spawns).toHaveLength(2);
    expect(firstExit!.calls).toBe(1);
  } finally {
    firstExit?.release();
    await shared.close();
  }
});

test("a quarantined replay waits for independent ACP users and actual process exit before reconnecting", async () => {
  const world = new FakeAgyWorld();
  let firstExit: ReturnType<typeof delayExit> | undefined;
  const shared = new SharedReadonlyAcp(() => "fake-agy", (opts) => {
    const inner = world.spawnTransport(opts);
    if (world.spawns.length > 1) return inner;
    const stdin = new PassThrough();
    stdin.on("data", (line) => {
      // The first transport never acknowledges the synthetic load.
      if (JSON.parse(String(line)).method !== "session/load") inner.stdin.write(line);
    });
    firstExit = delayExit(async () => { stdin.end(); await inner.close(); });
    return { ...inner, stdin, close: firstExit.close };
  });
  const borrowed = gate();
  const returnBorrow = gate();
  try {
    const active = await shared.acquire({ trackTurn: true });
    await expect(active.sessionLoadWithReplay("old-thread", "/project", [], 10)).rejects.toThrow("timed out");
    await expect(shared.acquire({ replaySessionId: "old-thread" })).rejects.toThrow("reconnect");
    expect(world.spawns).toHaveLength(1);

    const work = shared.use(async (client) => {
      expect(client).toBe(active);
      borrowed.open();
      await returnBorrow.wait;
      return client.sessionList();
    });
    await borrowed.wait;
    shared.release(active);
    await expect(shared.acquire({ replaySessionId: "old-thread" })).rejects.toThrow("reconnect");
    expect(world.spawns).toHaveLength(1);
    returnBorrow.open();
    expect(await work).toEqual([]);

    const replacement = shared.acquire({ replaySessionId: "old-thread" });
    await firstExit!.closing;
    expect(world.spawns).toHaveLength(1);
    firstExit!.release();
    const next = await replacement;
    expect(next).not.toBe(active);
    expect(world.spawns).toHaveLength(2);
    expect(next.hasAbandonedReplay("old-thread")).toBe(false);
    expect(await next.sessionList()).toEqual([]);
  } finally {
    returnBorrow.open();
    firstExit?.release();
    await shared.close();
  }
});
