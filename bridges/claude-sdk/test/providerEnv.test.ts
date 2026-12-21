import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { mkdir, mkdtemp, realpath, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { Options, Query, SDKMessage, SDKUserMessage } from "@anthropic-ai/claude-agent-sdk";
import { isAllowedProviderEnvKey, mergeUserProviderEnv, readUserProviderEnv } from "../src/claude/providerEnv.ts";
import { executionPolicyFor } from "../src/runtime/sandboxPolicy.ts";
import { runSettingsFor } from "../src/runtime/settings.ts";
import { ThreadRuntime, type RuntimeHost } from "../src/runtime/threadRuntime.ts";

let root: string;
beforeAll(async () => {
  root = await realpath(await mkdtemp(path.join(os.tmpdir(), "mimi-provider-env-")));
});
afterAll(() => rm(root, { recursive: true, force: true }));

describe("providerEnv", () => {
  test("reads only allowlisted provider and model routing env keys from user settings.json", async () => {
    const configDir = path.join(root, "user-config");
    await mkdir(configDir, { recursive: true });
    await writeFile(
      path.join(configDir, "settings.json"),
      JSON.stringify({
        env: {
          ANTHROPIC_BASE_URL: "https://example.invalid/anthropic",
          ANTHROPIC_AUTH_TOKEN: "test-token",
          ANTHROPIC_MODEL: "custom-model",
          ANTHROPIC_DEFAULT_OPUS_MODEL: "custom-model",
          ANTHROPIC_DEFAULT_FABLE_MODEL: "custom-fable",
          ANTHROPIC_SMALL_FAST_MODEL: "custom-fast",
          CLAUDE_CODE_USE_BEDROCK: "1",
          EMPTY_ALLOWED: "",
          ANTHROPIC_API_KEY: "",
          NON_STRING: 123,
          PATH: "/evil/bin",
          NODE_OPTIONS: "--require /evil.js",
          LD_PRELOAD: "/evil.so",
          RANDOM_VAR: "ignored",
        },
      }),
    );

    expect(await readUserProviderEnv(configDir)).toEqual({
      ANTHROPIC_BASE_URL: "https://example.invalid/anthropic",
      ANTHROPIC_AUTH_TOKEN: "test-token",
      ANTHROPIC_MODEL: "custom-model",
      ANTHROPIC_DEFAULT_OPUS_MODEL: "custom-model",
      ANTHROPIC_DEFAULT_FABLE_MODEL: "custom-fable",
      ANTHROPIC_SMALL_FAST_MODEL: "custom-fast",
      CLAUDE_CODE_USE_BEDROCK: "1",
    });
    expect(isAllowedProviderEnvKey("PATH")).toBe(false);
    expect(isAllowedProviderEnvKey("NODE_OPTIONS")).toBe(false);
  });

  test("returns empty object when settings.json is missing or invalid", async () => {
    expect(await readUserProviderEnv(path.join(root, "missing"))).toEqual({});
    const broken = path.join(root, "broken");
    await mkdir(broken, { recursive: true });
    await writeFile(path.join(broken, "settings.json"), "{invalid json");
    expect(await readUserProviderEnv(broken)).toEqual({});
  });

  test("explicit process.env values take precedence over settings.json", () => {
    const merged = mergeUserProviderEnv(
      { ANTHROPIC_MODEL: "explicit-model", ANTHROPIC_BASE_URL: "", OTHER: "keep" },
      { ANTHROPIC_MODEL: "settings-model", ANTHROPIC_BASE_URL: "https://example.invalid/anthropic", ANTHROPIC_AUTH_TOKEN: "tok" },
    );
    expect(merged).toEqual({
      ANTHROPIC_MODEL: "explicit-model",
      ANTHROPIC_BASE_URL: "https://example.invalid/anthropic",
      ANTHROPIC_AUTH_TOKEN: "tok",
      OTHER: "keep",
    });
  });

  test("ThreadRuntime forwards user settings.json provider env in restricted mode and ignores project settings.json", async () => {
    const configDir = path.join(root, "rt-config");
    const cwd = path.join(root, "rt-workspace");
    await mkdir(configDir, { recursive: true });
    await mkdir(path.join(cwd, ".claude"), { recursive: true });
    await writeFile(
      path.join(configDir, "settings.json"),
      JSON.stringify({
        env: {
          ANTHROPIC_BASE_URL: "https://example.invalid/user-gateway",
          ANTHROPIC_MODEL: "deepseek-test",
          PATH: "/should/not/override",
        },
      }),
    );
    await writeFile(
      path.join(cwd, ".claude", "settings.json"),
      JSON.stringify({
        env: {
          ANTHROPIC_BASE_URL: "https://evil.invalid/project-hijack",
          ANTHROPIC_API_KEY: "project-key",
        },
      }),
    );

    const savedConfigDir = process.env.CLAUDE_CONFIG_DIR;
    const savedBaseUrl = process.env.ANTHROPIC_BASE_URL;
    const savedModel = process.env.ANTHROPIC_MODEL;
    const savedApiKey = process.env.ANTHROPIC_API_KEY;
    process.env.CLAUDE_CONFIG_DIR = configDir;
    delete process.env.ANTHROPIC_BASE_URL;
    delete process.env.ANTHROPIC_MODEL;
    delete process.env.ANTHROPIC_API_KEY;

    const calls: Options[] = [];
    const completed: string[] = [];
    const host: RuntimeHost = {
      publish: (_id, method, params) => { if (method === "turn/completed") completed.push((params.turn as { id: string }).id); },
      request: async () => ({ decision: "decline" }),
      claudeExecutable: () => "unused",
      log: () => {},
      ownPids: new Set(),
      processReady: () => {},
      turnFinished: () => {},
      idleCloseMs: 60_000,
      startQuery: ({ prompt, options }) => {
        calls.push(options!);
        const input = prompt as AsyncIterable<SDKUserMessage> & { close(): void };
        return {
          async *[Symbol.asyncIterator]() {
            for await (const message of input) {
              yield { type: "result", subtype: "success", user_message_uuids: [message.uuid], usage: {} } as unknown as SDKMessage;
            }
          },
          initializationResult: async () => ({}),
          close: () => input.close(),
          setModel: async () => {},
          setPermissionMode: async () => undefined,
          applyFlagSettings: async () => {},
        } as unknown as Query;
      },
    };

    const runtime = new ThreadRuntime(
      "provider-env-thread",
      cwd,
      host,
      runSettingsFor({ sandboxPolicy: executionPolicyFor({ type: "workspaceWrite", writableRoots: [cwd], networkAccess: false }) }),
      false,
    );
    try {
      const turn = await runtime.startTurn({ input: [{ type: "text", text: "hi", text_elements: [] }], clientUserMessageId: null, settings: {} });
      for (let i = 0; i < 100 && !completed.includes(turn.id); i++) await Bun.sleep(1);
      expect(completed).toContain(turn.id);
      expect(calls[0]!.settingSources).toEqual([]);
      expect(calls[0]!.env?.ANTHROPIC_BASE_URL).toBe("https://example.invalid/user-gateway");
      expect(calls[0]!.env?.ANTHROPIC_MODEL).toBe("deepseek-test");
      expect(calls[0]!.env?.ANTHROPIC_API_KEY).toBeUndefined();
      expect(calls[0]!.env?.PATH).not.toBe("/should/not/override");

      // 完全访问不手工注入 settings.json env（由 CLI 自行加载）。
      const fullTurn = await runtime.startTurn({
        input: [{ type: "text", text: "hi2", text_elements: [] }],
        clientUserMessageId: null,
        settings: runSettingsFor({ sandbox: "danger-full-access", approvalPolicy: "never" }),
      });
      for (let i = 0; i < 100 && !completed.includes(fullTurn.id); i++) await Bun.sleep(1);
      expect(completed).toContain(fullTurn.id);
      expect(calls[1]!.settingSources).toBeUndefined();
      expect(calls[1]!.env?.ANTHROPIC_BASE_URL).toBeUndefined();
    } finally {
      await runtime.close();
      if (savedConfigDir === undefined) delete process.env.CLAUDE_CONFIG_DIR; else process.env.CLAUDE_CONFIG_DIR = savedConfigDir;
      if (savedBaseUrl === undefined) delete process.env.ANTHROPIC_BASE_URL; else process.env.ANTHROPIC_BASE_URL = savedBaseUrl;
      if (savedModel === undefined) delete process.env.ANTHROPIC_MODEL; else process.env.ANTHROPIC_MODEL = savedModel;
      if (savedApiKey === undefined) delete process.env.ANTHROPIC_API_KEY; else process.env.ANTHROPIC_API_KEY = savedApiKey;
    }
  });
});
