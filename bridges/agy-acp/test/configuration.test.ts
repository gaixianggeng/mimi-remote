import { expect, test } from "bun:test";
import type { AcpConfigOption, AcpSessionOpenResult } from "../src/acp/types.ts";
import { catalogAgyModels, ModelCatalog } from "../src/agy/models.ts";
import { AgyRateLimitCatalog, agyUsageCommandArgs, unavailableAgyRateLimits } from "../src/agy/rateLimits.ts";
import { runSettingsFor } from "../src/runtime/settings.ts";
import { routerFixture } from "./support/router-fixture.ts";

const levels = ["none", "low", "medium", "high", "extra", "max"];
const models = ["gemini-4-carbon", "gemini-4-hydrogen", "gemini-pro-orchestrator"];
function config(session: { model: string; thoughtLevel: string }): AcpConfigOption[] {
  const option = (id: string, currentValue: string, values: string[]) => ({
    id, currentValue, name: id, type: "select", options: values.map((value) => ({ value, name: value })),
  });
  const list = [option("model", session.model, models)];
  if (session.model !== models[2]) list.push(option("thought_level", session.thoughtLevel, levels));
  return list;
}

test("model defaults, all six choices and raw wire values survive a model switch and later notifications", async () => {
  const open = { sessionId: "sample", configOptions: config({ model: models[0]!, thoughtLevel: "max" }) };
  const options = catalogAgyModels(open);
  expect(options[0]?.supportedReasoningEfforts.map((o) => o.reasoningEffort)).toEqual(["none", "low", "medium", "high", "xhigh", "max"]);
  expect(options[0]?.defaultReasoningEffort).toBe("max");
  expect(options[2]?.supportedReasoningEfforts).toEqual([]);
  expect(runSettingsFor({ effort: "none" }).effort).toBe("none");
  expect(runSettingsFor({ effort: "max" }).effort).toBe("max");
  let notify = false;
  const f = await routerFixture({
    configOptions: config,
    onConfigSet(session, id) {
      if (id === "model") session.thoughtLevel = "low";
    },
    onPrompt: async ({ session, emitUpdate }) => {
      if (notify) {
        session.thoughtLevel = "none";
        emitUpdate({ sessionUpdate: "config_option_update", configOptions: config(session) });
      }
      return { stopReason: "end_turn" };
    },
  });
  try {
    const id = await f.start({ effort: "high" });
    await f.prompt(id, { model: models[1], effort: "high" });
    await f.waitFor("turn/completed");
    expect(f.world.sessions.get(id)?.thoughtLevel).toBe("high");
    for (const [i, effort] of ["none", "xhigh", "max"].entries()) {
      notify = effort === "max";
      await f.prompt(id, { effort });
      await f.waitFor("turn/completed", i + 2);
    }
    expect(f.world.calls.filter((c) => c.method === "session/set_config_option").map((c) => c.params.value))
      .toEqual(["high", models[1], "high", "none", "extra", "max"]);
    const selection = {
      model: models[1], reasoningEffort: "none",
      supportedReasoningEfforts: ["none", "low", "medium", "high", "xhigh", "max"],
    };
    expect((await f.waitFor("_mimi/agy/modelChanged", 5)).params).toMatchObject({ ...selection, threadId: id });
    expect(await f.rpc("thread/read", { threadId: id })).toMatchObject({ thread: { agyModel: selection } });
    expect(await f.rpc("thread/resume", { threadId: id })).toMatchObject({ model: models[1], reasoningEffort: "none" });
    await expect(f.prompt(id, { model: models[2], effort: "max" })).rejects.toThrow("不支持");
    expect(f.world.calls.filter((c) => c.method === "session/prompt")).toHaveLength(4);
    await f.prompt(id, { model: models[2] });
    await f.waitFor("turn/completed", 5);
  } finally { await f.close(); }
});

test("an unconfirmed setting never silently sends a prompt with the wrong effort", async () => {
  const f = await routerFixture({
    onConfigSet(session) { session.thoughtLevel = "low"; },
  });
  try {
    const id = await f.start();
    await expect(f.prompt(id, { effort: "high" })).rejects.toThrow("未应用");
    expect(f.world.calls.some((call) => call.method === "session/prompt")).toBe(false);
    expect((await f.rpc("thread/resume", { threadId: id })).reasoningEffort).toBe("low");
  } finally { await f.close(); }
});

test("stale model cache also applies backoff, and a late discovery cannot replace a new session", async () => {
  const open = (model: string): AcpSessionOpenResult => ({ sessionId: "choice", configOptions: config({ model, thoughtLevel: "low" }) });
  const initial = catalogAgyModels(open(models[0]!));
  const gate = Promise.withResolvers<typeof initial>();
  let attempts = 0;
  const directory = new ModelCatalog({
    ttlMs: 0,
    discover: async () => {
      attempts++;
      if (attempts === 1) return initial;
      if (attempts === 2) throw new Error("offline");
      return gate.promise;
    },
  });
  await directory.list();
  for (let i = 0; i < 10; i++) expect(await directory.list()).toEqual(initial);
  expect(attempts).toBe(2);
  const old = directory.list(true);
  directory.observeSessionOpen(open(models[1]!));
  gate.resolve(initial);
  expect((await old).find((model) => model.isDefault)?.id).toBe(models[1]);
});

test("usage subcommand is restricted to verified versions and default data directories", () => {
  expect(agyUsageCommandArgs({}, "1.6.7")).toEqual(["usage", "--json"]);
  expect(agyUsageCommandArgs({}, "1.5.0")).toContain("/usage");
  expect(agyUsageCommandArgs({}, "unknown")).toContain("/usage");
  expect(agyUsageCommandArgs({ AGY_ADAPTER_APP_DATA_DIR: "separate" }, "1.6.7")).toContain("separate");
});

test("short turns share a refresh, including the tail of an in-flight request, and closing drops pending work", async () => {
  let calls = 0;
  const gate = Promise.withResolvers<void>();
  const limits = new AgyRateLimitCatalog({
    turnRefreshMs: 60,
    fetch: async () => {
      const index = ++calls;
      if (index === 2) await gate.promise;
      return { ...unavailableAgyRateLimits(), limitName: String(index) };
    },
  });
  try {
    limits.warm();
    await limits.read();
    limits.invalidateAfterTurn();
    expect(calls).toBe(2);
    for (let i = 0; i < 9; i++) limits.invalidateAfterTurn();
    gate.resolve();
    await limits.read();
    expect(calls).toBe(2);
    await Bun.sleep(90);
    expect(calls).toBe(3);
    expect((await limits.read()).limitName).toBe("3");
    limits.invalidateAfterTurn();
    limits.close();
    await Bun.sleep(80);
    expect(calls).toBe(3);
  } finally { limits.close(); }
});
