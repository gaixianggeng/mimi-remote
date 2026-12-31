import { afterEach, beforeEach, expect, test } from "bun:test";
import type { Options, Query, SDKUserMessage } from "@anthropic-ai/claude-agent-sdk";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readFile, realpath, rm, symlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { listSkills } from "../src/handlers/skills.ts";
import { runSettingsFor } from "../src/runtime/settings.ts";
import { ThreadRuntime, type TurnRequest } from "../src/runtime/threadRuntime.ts";
import { ScriptedQuery } from "./support/scripted-query.ts";

let root: string;
let cwd: string;
let command: string;
let previousConfig: string | undefined;
let runtime: ThreadRuntime;
let queries: Array<{ query: ScriptedQuery; options: Options }>;
let completed: ReturnType<typeof Promise.withResolvers<void>>;

beforeEach(async () => {
  root = await realpath(await mkdtemp(path.join(os.tmpdir(), "mimi-skill-refresh-")));
  cwd = path.join(root, "repo");
  previousConfig = process.env.CLAUDE_CONFIG_DIR;
  process.env.CLAUDE_CONFIG_DIR = path.join(root, "config");
  await mkdir(path.join(cwd, ".git"), { recursive: true });
  command = path.join(cwd, ".claude", "commands", "probe.md");
  await mkdir(path.dirname(command), { recursive: true });
  await writeFile(command, "old command");
  queries = [];
  runtime = new ThreadRuntime("refresh", cwd, {
    idleCloseMs: 60_000, ownPids: new Set(), claudeExecutable: () => "unused",
    log: () => {}, processReady: () => {}, request: async () => undefined, turnFinished: () => {},
    publish: (_, method) => { if (method === "turn/completed") completed.resolve(); },
    startQuery: ({ prompt, options }) => {
      const query = new ScriptedQuery();
      query.attach(prompt as AsyncIterable<SDKUserMessage>);
      queries.push({ query, options: options! });
      return query as unknown as Query;
    },
  }, runSettingsFor({ sandbox: "workspace-write" }), false);
});

afterEach(async () => {
  await runtime.close();
  if (previousConfig === undefined) delete process.env.CLAUDE_CONFIG_DIR;
  else process.env.CLAUDE_CONFIG_DIR = previousConfig;
  await rm(root, { recursive: true, force: true });
});

async function start(input: TurnRequest["input"] = [{ type: "text", text: "warm", text_elements: [] }]) {
  completed = Promise.withResolvers<void>();
  return runtime.startTurn({ input, settings: {}, clientUserMessageId: null });
}

async function finish(id: string) {
  queries.at(-1)!.query.emit({ type: "result", subtype: "success", user_message_uuids: [id] });
  await completed.promise;
}

async function replaceCommandWithSkill() {
  await rm(command, { force: true });
  const file = path.join(cwd, ".claude", "skills", "probe", "SKILL.md");
  await mkdir(path.dirname(file), { recursive: true });
  await writeFile(file, "new skill");
  const { data } = await listSkills({ cwds: [cwd], forceReload: true });
  expect(data[0]!.skills).toMatchObject([{ name: "probe", path: file }]);
  return { type: "skill", name: "probe", path: file } as const;
}

test("刷新后切换到同名技能，下一轮加载所选路径，不沿用插件中旧命令的副本", async () => {
  await finish((await start()).id);
  const oldPlugin = queries[0]!.options.plugins![0]!.path;
  const skill = await replaceCommandWithSkill();
  expect(await readFile(path.join(oldPlugin, "commands", "probe.md"), "utf8")).toBe("old command");
  expect(existsSync(path.join(oldPlugin, "skills", "probe", "SKILL.md"))).toBe(false);
  await finish((await start([skill])).id);
  const current = queries.at(-1)!;
  expect(current.query.sent.at(-1)?.message.content).toBe("/mimi:probe");
  const plugin = current.options.plugins![0]!.path;
  expect(existsSync(path.join(plugin, "commands", "probe.md"))).toBe(false);
  expect(await realpath(path.join(plugin, "skills", "probe", "SKILL.md"))).toBe(skill.path);
  expect(current.options.resume).toBe("refresh");
  await finish((await start([skill])).id);
  expect(queries).toHaveLength(2);
});

test("刷新后的技能不能交给旧插件引导，原回合仍可继续", async () => {
  const turn = await start();
  const skill = await replaceCommandWithSkill();
  expect(() => runtime.steer(turn.id, [skill], null)).toThrow("技能");
  expect(runtime.activeTurnId).toBe(turn.id);
  await finish(turn.id);
  expect(queries[0]!.query.sent).toHaveLength(1);
  await finish((await start([skill])).id);
  expect(queries).toHaveLength(2);
});

test("刷新后有后台任务时不重启或错发，普通正文仍可继续", async () => {
  const turn = await start();
  queries[0]!.query.emit({ type: "system", subtype: "background_tasks_changed", tasks: [{ task_id: "work" }] });
  await finish(turn.id);
  const skill = await replaceCommandWithSkill();
  await expect(start([skill])).rejects.toMatchObject({ code: -32602, data: { accepted: false } });
  expect(runtime.activeTurnId).toBeUndefined();
  await finish((await start()).id);
  expect(queries).toHaveLength(1);
  expect(queries[0]!.query.sent.map((message) => message.message.content)).toEqual(["warm", "warm"]);
});

for (const initial of ["无插件", "用户级同名技能", "同名命令和技能"]) {
  test(`目录刷新后按实际来源加载项目技能（原为${initial}）`, async () => {
    const userFile = path.join(root, "config", "skills", "probe", "SKILL.md");
    if (initial !== "同名命令和技能") await rm(path.dirname(command), { recursive: true });
    if (initial === "用户级同名技能") {
      await mkdir(path.dirname(userFile), { recursive: true });
      await writeFile(userFile, "previous user skill");
    } else if (initial === "同名命令和技能") {
      const projectFile = path.join(cwd, ".claude", "skills", "probe", "SKILL.md");
      await mkdir(path.dirname(projectFile), { recursive: true });
      await writeFile(projectFile, "masked skill");
    }
    await finish((await start()).id);
    if (initial === "用户级同名技能") await rm(path.dirname(userFile), { recursive: true });
    const skill = await replaceCommandWithSkill();
    await finish((await start([skill])).id);
    expect(queries).toHaveLength(2);
    const plugin = queries[1]!.options.plugins![0]!.path;
    expect(await realpath(path.join(plugin, "skills", "probe", "SKILL.md"))).toBe(skill.path);
    expect(existsSync(path.join(plugin, "commands", "probe.md"))).toBe(false);
  });
}

test("手动添加的外部技能仍随正文传递，不因与旧命令同名而重启", async () => {
  await finish((await start()).id);
  await replaceCommandWithSkill();
  const external = path.join(root, "other", "probe", "SKILL.md");
  await mkdir(path.dirname(external), { recursive: true });
  await writeFile(external, "other skill");
  await finish((await start([
    { type: "text", text: "manual", text_elements: [] },
    { type: "skill", name: "probe", path: external },
  ])).id);
  expect(queries).toHaveLength(1);
  expect(queries[0]!.query.sent.at(-1)?.message.content).toBe("manual\n/probe");
});

test("同一技能的目录别名声明原名时，继续使用同一个插件", async () => {
  const skill = await replaceCommandWithSkill();
  await writeFile(skill.path, "---\nname: probe\n---\nnew skill");
  const folder = path.dirname(skill.path);
  await symlink(folder, path.join(path.dirname(folder), "mirror"), process.platform === "win32" ? "junction" : "dir");
  await finish((await start([skill])).id);
  await finish((await start([skill])).id);
  expect(queries).toHaveLength(1);
});
