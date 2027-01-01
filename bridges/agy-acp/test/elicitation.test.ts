import { expect, test } from "bun:test";
import { elicitationForm } from "../src/runtime/elicitation.ts";
import { routerFixture } from "./support/router-fixture.ts";

const form = {
  mode: "form",
  message: "Choose a theme",
  requestedSchema: {
    type: "object",
    required: ["theme", "count"],
    properties: {
      theme: { type: "string", title: "Theme", oneOf: [{ const: "sea", title: "Sea" }, { const: "land", title: "Land" }] },
      count: { type: "integer", minimum: 1, maximum: 3 },
      code: { type: "string", minLength: 1, maxLength: 3 },
      tags: { type: "array", minItems: 1, items: { type: "string", enum: ["water", "rocks"] } },
      fade: { type: "boolean" },
    },
  },
};
const content = { theme: "sea", count: 2, tags: ["water"], fade: true };
const method = "mcpServer/elicitation/request";

test("form schemas validate optional, required, enum and primitive answers without copying extra fields", () => {
  const request = { ...form, sessionId: "a" };
  const valid = elicitationForm(request, "a", "turn");
  expect(valid?.params.mimiAgyForm).toBe(true);
  expect(valid?.params.requestedSchema.properties.theme).toMatchObject({ enum: ["sea", "land"], enumNames: ["Sea", "Land"] });
  expect(valid?.answer({ action: "accept", content })).toEqual({ action: "accept", content });
  expect(valid?.answer({ action: "decline", content })).toEqual({ action: "decline" });
  for (const invalid of [{}, { ...content, theme: "sky" }, { ...content, count: 4 }, { ...content, count: 2.5 },
    { ...content, code: "long" }, { ...content, tags: ["air"] }, { ...content, extra: 1 }, { ...content, fade: "true" }]) {
    expect(valid?.answer({ action: "accept", content: invalid })).toEqual({ action: "cancel" });
  }
  expect(elicitationForm(request, "other", "turn")).toBeUndefined();
  for (const change of [
    ...[
      { type: "number", enum: [1] }, { type: "integer", minimum: 4, maximum: 1 },
      { type: "string", enum: ["yes", "yes"] }, { type: "string", title: { invalid: true } },
      { type: "array", items: { type: "number", enum: ["1"] } }, { type: "string", oneOf: [null] },
    ].map((answer) => ({ requestedSchema: { type: "object", properties: { answer } } })),
    { mode: "url" }, { requestId: 2 }, { message: "enter your password" },
    { requestedSchema: { type: "object", properties: { answer: { type: "object" } } } },
    { requestedSchema: { type: "object", properties: { answer: { type: "string", writeOnly: true } } } },
    { requestedSchema: { type: "object", properties: { apiKey: { type: "string" } } } },
  ]) {
    expect(elicitationForm({ ...request, ...change }, "a", "turn")).toBeUndefined();
  }
});

test("full access still waits for input from the active session and ignores out-of-scope requests", async () => {
  const answers: unknown[] = [];
  const f = await routerFixture({
    onPrompt: async ({ elicit }) => {
      answers.push(await elicit({ ...form, sessionId: "unknown" }));
      answers.push(await elicit({ ...form, mode: "url" }));
      answers.push(await elicit(form));
      answers.push(await elicit(form));
      return { stopReason: "end_turn" };
    },
  });
  try {
    const full = { sandboxPolicy: { type: "dangerFullAccess" }, approvalPolicy: "never" };
    const id = await f.start(full);
    await f.prompt(id, full);
    const ask = await f.waitFor(method);
    expect(ask.params).toMatchObject({ threadId: id, turnId: id + ":turn:1", mode: "form", serverName: "Antigravity" });
    expect(f.frames.some((frame) => JSON.stringify(frame).includes("waitingOnUserInput"))).toBe(true);
    expect(answers).toEqual([{ action: "cancel" }, { action: "cancel" }]);
    f.respond(ask.id, { action: "accept", content });
    const next = await f.waitFor(method, 2);
    f.respond(ask.id, { action: "accept", content });
    f.respond(next.id, { action: "decline" });
    await f.waitFor("turn/completed");
    expect(answers.slice(2)).toEqual([{ action: "accept", content }, { action: "decline" }]);
    expect(f.frames.filter((frame) => frame.method === "serverRequest/resolved")).toHaveLength(2);
  } finally { await f.close(); }
});

test("interrupt resolves a waiting form and late responses cannot revive it", async () => {
  let result: unknown;
  const f = await routerFixture({
    onPrompt: async ({ elicit }) => {
      result = await elicit(form);
      return { stopReason: "cancelled" };
    },
  });
  try {
    const threadId = await f.start();
    await f.prompt(threadId);
    const ask = await f.waitFor(method);
    await f.rpc("turn/interrupt", { threadId, turnId: (ask.params as { turnId: string }).turnId });
    f.respond(ask.id, { action: "accept", content });
    await f.waitFor("turn/completed");
    expect(result).toEqual({ action: "cancel" });
    expect(f.frames.filter((frame) => frame.method === "serverRequest/resolved")).toHaveLength(1);
  } finally { await f.close(); }
});
