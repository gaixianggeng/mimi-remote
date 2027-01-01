import { expect, test } from "bun:test";
import type { AcpSessionUpdate } from "../src/acp/types.ts";
import type { SharedReadonlyAcp } from "../src/agy/binary.ts";
import { acpCommandDiscovery, CommandCatalog } from "../src/agy/commands.ts";
import { selectPermissionOption } from "../src/runtime/approvals.ts";
import { routerFixture } from "./support/router-fixture.ts";

test("full access chooses only allow_once and leaves remembered decisions to the user", async () => {
  const outcomes: unknown[] = [];
  const allowed = { optionId: "global", name: "Remember for every conversation", kind: "allow_always" } as const;
  const once = { optionId: "this", name: "Allow once", kind: "allow_once" } as const;
  const f = await routerFixture({
    onPrompt: async ({ requestPermission }) => {
      const choices = outcomes.length === 1 ? [allowed] : [allowed, once];
      outcomes.push(await requestPermission({ toolCallId: "pwd", kind: "execute" }, choices));
      return { stopReason: "end_turn" };
    },
  });
  try {
    const full = { sandboxPolicy: { type: "dangerFullAccess" }, approvalPolicy: "never" };
    const a = await f.start(full);
    const b = await f.start();
    await f.prompt(a, full);
    await f.waitFor("turn/completed");
    expect(outcomes).toEqual([{ outcome: { outcome: "selected", optionId: "this" } }]);
    await f.prompt(a, full);
    const manual = await f.waitFor("item/commandExecution/requestApproval");
    expect(manual.params).toMatchObject({ threadId: a, availableDecisions: ["acceptAlways", "decline"] });
    f.respond(manual.id, { decision: "decline" });
    await f.waitFor("turn/completed", 2);
    expect(outcomes[1]).toEqual({ outcome: { outcome: "cancelled" } });
    await f.prompt(b);
    const other = await f.waitFor("item/commandExecution/requestApproval", 2);
    expect(other.params).toMatchObject({ threadId: b });
    f.respond(other.id, { decision: "accept" });
    await f.waitFor("turn/completed", 3);
    expect(outcomes[2]).toEqual(outcomes[0]);
    expect(selectPermissionOption([{ optionId: "never", name: "Never", kind: "reject_always" }], "reject_once"))
      .toEqual({ outcome: { outcome: "cancelled" } });
  } finally {
    await f.close();
  }
});

test("early and late menu updates stay with their own session even across overlapping projects", async () => {
  const listeners = new Set<(id: string, update: AcpSessionUpdate) => void>();
  const closed: string[] = [];
  const emit = (id: string, name?: string) => {
    for (const fn of listeners) fn(id, {
      sessionUpdate: "available_commands_update",
      availableCommands: name ? [{ name, description: "" }] : [],
    });
  };
  const openB = Promise.withResolvers<void>();
  const client = {
    async sessionNew(cwd: string) {
      if (cwd === "/b") await openB.promise;
      if (cwd === "/a") emit("a", "alpha");
      if (cwd === "/empty") emit("empty");
      if (cwd === "/failed") throw new Error("unavailable");
      return { sessionId: cwd.slice(1) };
    },
    async sessionClose(id: string) { closed.push(id); },
  };
  const shared = {
    subscribeUpdates(fn: (id: string, update: AcpSessionUpdate) => void) {
      listeners.add(fn);
      return () => listeners.delete(fn);
    },
    use: (fn: (c: typeof client) => unknown) => fn(client),
  } as unknown as SharedReadonlyAcp;
  const discover = acpCommandDiscovery(shared);
  const catalog = new CommandCatalog({ discover });
  const b = catalog.list("/b", true);
  expect((await catalog.list("/a", true))[0]?.name).toBe("alpha");
  openB.resolve();
  await Bun.sleep(0);
  emit("a", "wrong");
  emit("b", "beta");
  expect((await b)[0]?.name).toBe("beta");
  expect((await catalog.list("/b", true))[0]?.name).toBe("beta");
  expect((await catalog.list("/a", true))[0]?.name).toBe("alpha");
  expect(await discover("/empty", true)).toEqual([]);
  await expect(discover("/failed", true)).rejects.toThrow("unavailable");
  expect(await discover("/timeout", true)).toEqual([]);
  expect(listeners.size).toBe(0);
  expect(closed).toEqual(["a", "b", "empty", "timeout"]);
});
