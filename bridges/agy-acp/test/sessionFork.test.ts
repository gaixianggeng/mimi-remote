import { expect, test } from "bun:test";
import { appendFileSync } from "node:fs";
import { mkdir, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { routerFixture } from "./support/router-fixture.ts";

const sessionCapabilities = () => ({ fork: {}, list: {} });

test("fork is a single native copy with independent history, title and approval mode", async () => {
  const f = await routerFixture({ sessionCapabilities });
  try {
    const original = await f.start({ sandboxPolicy: { type: "dangerFullAccess" }, approvalPolicy: "never" });
    await f.prompt(original);
    await f.waitFor("turn/completed");
    const response = await f.rpc<{ thread: { id: string; forkedFromId: string }; approvalPolicy: string }>(
      "thread/fork", { cwd: f.cwd, threadId: original, excludeTurns: true });
    const copy = response.thread.id;
    expect(copy).not.toBe(original);
    expect(response.thread.forkedFromId).toBe(original);
    expect(response.approvalPolicy).toBe("on-request");
    expect(f.world.calls.filter((c) => c.method === "session/fork").map((c) => c.params))
      .toEqual([{ sessionId: original, cwd: f.cwd, mcpServers: [] }]);
    expect(f.world.calls.filter((c) => c.method === "session/prompt")).toHaveLength(1);
    await f.rpc("thread/name/set", { threadId: copy, name: "Different" });
    const read = (threadId: string) => f.rpc<{ thread: { turns: unknown[]; name: string; forkedFromId: string } }>(
      "thread/read", { threadId, includeTurns: true });
    const result = await read(copy);
    expect(result.thread.turns).toHaveLength(1);
    expect(result.thread.forkedFromId).toBe(original);
    expect(result.thread.name).toBe("Different");
    await f.prompt(copy);
    await f.waitFor("turn/completed", 2);
    expect(f.world.sessions.get(copy)?.modeId).toBe("default");
    expect((await read(copy)).thread.turns).toHaveLength(2);
    const before = await read(original);
    expect(before.thread.turns).toHaveLength(1);
    expect(before.thread.name).not.toBe("Different");
  } finally { await f.close(); }
});

test("the fork response and first read expose the confirmed model before continuing the copy", async () => {
  const f = await routerFixture({ sessionCapabilities });
  try {
    const source = await f.start();
    await f.prompt(source, { model: "gemini-4-hydrogen", effort: "high" });
    await f.waitFor("turn/completed");
    const { thread } = await f.rpc<{ thread: { id: string } }>("thread/fork", { threadId: source, cwd: f.cwd });
    const agyModel = {
      model: "gemini-4-hydrogen", reasoningEffort: "high", supportedReasoningEfforts: ["low", "medium", "high", "xhigh"],
    };
    expect(thread).toMatchObject({ agyModel });
    const read = await f.rpc("thread/read", { threadId: thread.id, includeTurns: false });
    expect(read).toMatchObject({ thread: { agyModel } });
    await f.rpc("thread/turns/list", { threadId: thread.id, limit: 10 });
    await f.prompt(thread.id);
    await f.waitFor("turn/completed", 2);
    const calls = f.world.calls.filter((c) => c.params.sessionId === thread.id);
    expect(calls.filter((c) => c.method === "session/prompt")).toHaveLength(1);
    expect(calls.some((c) => c.method === "session/set_config_option")).toBe(false);
    expect(f.world.sessions.get(thread.id)?.thoughtLevel).toBe("high");
  } finally { await f.close(); }
});

for (const selection of [
  { model: "gemini-4-carbon", effort: "low" },
  { model: "gemini-4-hydrogen", effort: "high" },
]) {
  test(`a paged database-only fork can start directly with ${selection.model} ${selection.effort}`, async () => {
    let copyDb: string | undefined;
    const f = await routerFixture({
      sessionCapabilities: () => ({ ...sessionCapabilities(), resume: {} }),
      onConfigSet: () => {
        if (copyDb) appendFileSync(copyDb, "saved selection");
      },
    });
    try {
      const source = await f.start();
      await f.prompt(source, { model: "gemini-4-carbon", effort: "high" });
      await f.waitFor("turn/completed");
      const { thread } = await f.rpc<{ thread: { id: string } }>("thread/fork", { threadId: source, cwd: f.cwd });
      const threadId = thread.id;
      copyDb = path.join(f.home, ".gemini", "antigravity-cli", "conversations", `${threadId}.db`);
      await writeFile(copyDb, "fixture");
      const page = () => f.rpc<{ data: unknown[] }>("thread/turns/list", { threadId, limit: 10 });
      expect((await page()).data).toHaveLength(1);
      await f.prompt(threadId, selection);
      await f.waitFor("turn/completed", 2);
      const calls = f.world.calls.filter((c) => c.params.sessionId === threadId);
      expect(calls.filter((c) => c.method === "session/prompt")).toHaveLength(1);
      expect(calls.some((c) => c.method === "session/resume")).toBe(false);
      expect((await page()).data).toHaveLength(2);
      expect(await f.rpc("thread/read", { threadId, includeTurns: false })).toMatchObject({
        thread: { agyModel: { model: selection.model, reasoningEffort: selection.effort } },
      });
      expect(f.world.sessions.get(source)).toMatchObject({ model: "gemini-4-carbon", thoughtLevel: "high" });
    } finally { await f.close(); }
  });
}

test("rejects desktop sources, unknown points, different workspaces and active sessions before forking", async () => {
  const pause = Promise.withResolvers<void>();
  const f = await routerFixture({
    sessionCapabilities,
    onPrompt: async () => {
      await pause.promise;
      return { stopReason: "end_turn" };
    },
  });
  try {
    const threadId = await f.start();
    const fork = (params = {}) => f.rpc("thread/fork", { cwd: f.cwd, threadId, ...params });
    await expect(fork({ cwd: f.home })).rejects.toThrow("原工作区");
    await expect(fork({ lastTurnId: "not-a-cursor" })).rejects.toThrow("完整");
    const other = path.join(f.home, ".gemini", "antigravity", "conversations");
    await mkdir(other, { recursive: true });
    await writeFile(path.join(other, "desktop.db"), "fixture");
    f.world.sessions.set("desktop", {
      ...f.world.sessions.get(threadId)!, sessionId: "desktop", appDataDirName: "antigravity",
    });
    await f.rpc("thread/resume", { cwd: f.cwd, threadId: "desktop" });
    await rename(path.join(other, "desktop.db"), path.join(other, "moved.db"));
    expect(await f.rpc("thread/read", { threadId: "desktop" })).toMatchObject({ thread: { source: { custom: "other" } } });
    await f.prompt(threadId);
    await expect(fork()).rejects.toThrow("回合");
    await expect(fork({ threadId: "desktop" })).rejects.toThrow();
    expect(f.world.calls.some((call) => call.method === "session/fork")).toBe(false);
    pause.resolve();
    await f.waitFor("turn/completed");
  } finally { pause.resolve(); await f.close(); }
});

test("fork rechecks the current holder after listing and can recover once it exits", async () => {
  const f = await routerFixture({ sessionCapabilities });
  try {
    const threadId = await f.start();
    await f.rpc("thread/list", { cwd: f.cwd, limit: 20 });
    const fork = () => f.rpc("thread/fork", { threadId, cwd: f.cwd });
    f.world.holders.set(threadId, 77_123);
    f.world.holderChecks.length = 0;
    await expect(fork()).rejects.toThrow("电脑");
    expect(f.world.holderChecks).toContainEqual({ sessionId: threadId, fresh: true });
    expect(f.world.calls.some((call) => call.method === "session/fork")).toBe(false);
    f.world.holders.delete(threadId);
    await fork();
    expect(f.world.calls.filter((call) => call.method === "session/fork")).toHaveLength(1);
  } finally { await f.close(); }
});

test("no native capability, rejected method or lost reply never create a synthetic fallback or duplicate", async () => {
  for (const mode of ["missing", "unsupported", "disconnect"] as const) {
    const f = await routerFixture({
      sessionCapabilities: mode === "missing" ? undefined : sessionCapabilities,
      onFork: () => mode === "missing" ? undefined : mode,
    });
    try {
      const threadId = await f.start();
      const fork = () => f.rpc("thread/fork", { cwd: f.cwd, threadId });
      await expect(fork()).rejects.toThrow();
      if (mode === "unsupported") await expect(fork()).rejects.toThrow("不支持");
      expect(f.world.calls.filter((c) => c.method === "session/fork")).toHaveLength(mode === "missing" ? 0 : 1);
      expect(f.world.calls.filter((c) => c.method === "session/new")).toHaveLength(1);
      expect(f.world.sessions.size).toBe(mode === "disconnect" ? 2 : 1);
    } finally { await f.close(); }
  }
});
