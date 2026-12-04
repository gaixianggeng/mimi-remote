import { describe, expect, test } from "bun:test";
import { chmod, mkdir, mkdtemp, open, rm, stat, utimes, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { AcpSessionSummary } from "../src/acp/types.ts";
import { SharedReadonlyAcp } from "../src/agy/binary.ts";
import {
  AgyCatalog,
  AgyHistoryStore,
  createAcpSessionBackend,
  type AgySessionBackend,
  type AgyThreadListMeta,
} from "../src/agy/catalog.ts";
import { GitRepoIndex } from "../src/agy/git.ts";
import { AgyOverlay } from "../src/agy/overlay.ts";
import {
  extractTranscriptUserPreviewText,
  formatTranscriptUserText,
  readTranscriptFirstUserPreview,
} from "../src/agy/transcript.ts";
import { createThreadHandlers } from "../src/handlers/threads.ts";
import { PROMPT_PREVIEW_MAX_CHARS } from "../src/runtime/userInput.ts";
import { FakeAgyWorld, type FakeStoredSession } from "./support/fake-agy.ts";

function envForHome(homeDir: string): NodeJS.ProcessEnv {
  return {
    HOME: homeDir,
    AGY_ADAPTER_GEMINI_DIR: ".gemini",
    AGY_ADAPTER_APP_DATA_DIR: "antigravity-cli",
    AGY_ADAPTER_OTHER_APP_DATA_DIR: "antigravity",
  };
}

async function writeSyntheticTranscript(
  homeDir: string,
  origin: "cli" | "other",
  sessionId: string,
  lines: readonly string[],
  fileName: "transcript_full.jsonl" | "transcript.jsonl" = "transcript_full.jsonl",
): Promise<string> {
  const appDataDir = origin === "other" ? "antigravity" : "antigravity-cli";
  const convDir = path.join(homeDir, ".gemini", appDataDir, "conversations");
  await mkdir(convDir, { recursive: true });
  await writeFile(path.join(convDir, `${sessionId}.db`), "");

  const logsDir = path.join(homeDir, ".gemini", appDataDir, "brain", sessionId, ".system_generated", "logs");
  await mkdir(logsDir, { recursive: true });
  const filePath = path.join(logsDir, fileName);
  await writeFile(filePath, lines.length > 0 ? `${lines.join("\n")}\n` : "", "utf8");
  return filePath;
}

describe("issue #1242: Antigravity thread/list first user message preview", () => {
  test("readTranscriptFirstUserPreview extracts earliest cleaned USER_INPUT with bounded chunked reads", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-reader-"));
    try {
      // 1) 跳过前置 CHECKPOINT / 空文本 USER_INPUT，提取最早非空文本并清洗包装标签，忽略后续轮次。
      const normalPath = path.join(tmp, "normal.jsonl");
      const hugeTail = JSON.stringify({
        step_index: 5,
        type: "PLANNER_RESPONSE",
        status: "DONE",
        content: "x".repeat(400 * 1024),
      });
      await writeFile(
        normalPath,
        [
          JSON.stringify({ step_index: 0, type: "CHECKPOINT", status: "DONE" }),
          JSON.stringify({
            step_index: 1,
            type: "USER_INPUT",
            content: "<USER_REQUEST>\n   \n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nonly image\n</ADDITIONAL_METADATA>",
            media: [{ mime_type: "image/png", uri: "/tmp/nonexistent.png" }],
          }),
          JSON.stringify({
            step_index: 2,
            type: "USER_INPUT",
            content:
              "<USER_REQUEST>\n  帮我排查   iPad 工作区\nAntigravity 预览缺失问题  \n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-12-04\n</ADDITIONAL_METADATA>",
          }),
          JSON.stringify({
            step_index: 3,
            type: "USER_INPUT",
            content: "<USER_REQUEST>\n第二条用户消息不应覆盖首条\n</USER_REQUEST>",
          }),
          hugeTail,
        ].join("\n") + "\n",
        "utf8",
      );
      expect(await readTranscriptFirstUserPreview(normalPath)).toEqual({
        kind: "found",
        preview: "帮我排查 iPad 工作区 Antigravity 预览缺失问题",
      });

      // 2) 多字节 UTF-8 跨分块边界、无末尾换行也能正确解码。
      const chunkBoundaryPath = path.join(tmp, "utf8-boundary.jsonl");
      const chinesePrompt = "中文多字节分块边界测试".repeat(5);
      await writeFile(
        chunkBoundaryPath,
        JSON.stringify({
          step_index: 0,
          type: "USER_INPUT",
          content: `<USER_REQUEST>\n${chinesePrompt}\n</USER_REQUEST>`,
        }),
        "utf8",
      );
      expect(await readTranscriptFirstUserPreview(chunkBoundaryPath, { chunkBytes: 17, maxBytes: 4096 })).toEqual({
        kind: "found",
        preview: chinesePrompt,
      });

      // 3) 超长首条消息按 PROMPT_PREVIEW_MAX_CHARS 截断，且不劈断代理对。
      const longPath = path.join(tmp, "long.jsonl");
      const longText = `${"a".repeat(PROMPT_PREVIEW_MAX_CHARS - 1)}😀tail`;
      await writeFile(
        longPath,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: longText })}\n`,
        "utf8",
      );
      const truncated = await readTranscriptFirstUserPreview(longPath);
      expect(truncated).toEqual({
        kind: "found",
        preview: "a".repeat(PROMPT_PREVIEW_MAX_CHARS - 1),
      });

      // 4) 超出有界头部字节上限时停止读取并返回 empty（不读整个文件）。
      const beyondLimitPath = path.join(tmp, "beyond-limit.jsonl");
      await writeFile(
        beyondLimitPath,
        [
          JSON.stringify({ step_index: 0, type: "SYSTEM_MESSAGE", content: "n".repeat(4096) }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: "<USER_REQUEST>\ntoo far\n</USER_REQUEST>" }),
        ].join("\n") + "\n",
        "utf8",
      );
      expect(await readTranscriptFirstUserPreview(beyondLimitPath, { maxBytes: 512, chunkBytes: 128 })).toEqual({
        kind: "empty",
      });

      // 5) 损坏内容/目录返回 empty，缺失文件返回 missing。
      const corruptPath = path.join(tmp, "corrupt.jsonl");
      await writeFile(corruptPath, "{not-valid-json\n[1,2,3]\n{\"type\":\"PLANNER_RESPONSE\"}\n", "utf8");
      expect(await readTranscriptFirstUserPreview(corruptPath)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(path.join(tmp, "does-not-exist.jsonl"))).toEqual({ kind: "missing" });
      expect(await readTranscriptFirstUserPreview(tmp)).toEqual({ kind: "empty" });
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("preview priority, fallback states, pagination, and revision cache in thread/list", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-handler-"));
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });

      const tNative = path.join(tmp, "s-native.jsonl");
      await writeFile(
        tNative,
        `${JSON.stringify({
          step_index: 0,
          type: "USER_INPUT",
          content: "<USER_REQUEST>\n请帮我检查 Antigravity 列表预览逻辑\n</USER_REQUEST>",
        })}\n`,
        "utf8",
      );
      await utimes(tNative, new Date("2026-12-04T09:00:07Z"), new Date("2026-12-04T09:00:07Z"));

      const tOverlay = path.join(tmp, "s-overlay.jsonl");
      await writeFile(
        tOverlay,
        `${JSON.stringify({
          step_index: 0,
          type: "USER_INPUT",
          content: "<USER_REQUEST>\n原生 transcript 里的旧消息不应覆盖 overlay\n</USER_REQUEST>",
        })}\n`,
        "utf8",
      );
      await utimes(tOverlay, new Date("2026-12-04T09:00:06Z"), new Date("2026-12-04T09:00:06Z"));

      const tSameAsTitle = path.join(tmp, "s-same.jsonl");
      await writeFile(
        tSameAsTitle,
        `${JSON.stringify({
          step_index: 0,
          type: "USER_INPUT",
          content: "<USER_REQUEST>\n相同标题与正文\n</USER_REQUEST>",
        })}\n`,
        "utf8",
      );
      await utimes(tSameAsTitle, new Date("2026-12-04T09:00:05Z"), new Date("2026-12-04T09:00:05Z"));

      const tNoUser = path.join(tmp, "s-no-user.jsonl");
      await writeFile(
        tNoUser,
        `${JSON.stringify({ step_index: 0, type: "PLANNER_RESPONSE", content: "only assistant" })}\n`,
        "utf8",
      );
      await utimes(tNoUser, new Date("2026-12-04T09:00:04Z"), new Date("2026-12-04T09:00:04Z"));

      const tCorrupt = path.join(tmp, "s-corrupt.jsonl");
      await writeFile(tCorrupt, "<<<broken json>>>\n", "utf8");
      await utimes(tCorrupt, new Date("2026-12-04T09:00:03Z"), new Date("2026-12-04T09:00:03Z"));

      const transcriptPaths = new Map<string, string | undefined>([
        ["s-native", tNative],
        ["s-overlay", tOverlay],
        ["s-same", tSameAsTitle],
        ["s-no-user", tNoUser],
        ["s-corrupt", tCorrupt],
        ["s-missing", undefined],
        ["s-throw", path.join(tmp, "s-throw.jsonl")],
      ]);

      const summaries: AcpSessionSummary[] = [
        { sessionId: "s-native", cwd: ws, title: "桌面端自动标题", updatedAt: "2026-12-04T09:00:07Z" },
        { sessionId: "s-overlay", cwd: ws, title: "已有覆盖标题", updatedAt: "2026-12-04T09:00:06Z" },
        { sessionId: "s-same", cwd: ws, title: "相同标题与正文", updatedAt: "2026-12-04T09:00:05Z" },
        { sessionId: "s-no-user", cwd: ws, title: "无用户文本标题", updatedAt: "2026-12-04T09:00:04Z" },
        { sessionId: "s-corrupt", cwd: ws, title: "损坏日志标题", updatedAt: "2026-12-04T09:00:03Z" },
        { sessionId: "s-missing", cwd: ws, title: "缺失日志标题", updatedAt: "2026-12-04T09:00:02Z" },
        { sessionId: "s-throw", cwd: ws, title: "读取报错标题", updatedAt: "2026-12-04T09:00:01Z" },
      ];

      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      await overlay.recordSession("s-overlay", { preview: "Mimi 观察到的首条提示词" });

      const readCalls: string[] = [];
      const expectedMeta: AgyThreadListMeta = { schemaVersion: 1, complete: true, sources: ["cli"] };

      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: expectedMeta };
        },
        async loadReplay() {
          throw new Error("thread/list must not trigger loadReplay");
        },
        async resolveSessionOrigin() {
          return "cli";
        },
        conversationFilePath() {
          return null;
        },
        async diskRevision(sessionId) {
          const p = transcriptPaths.get(sessionId);
          if (!p) return undefined;
          if (sessionId === "s-throw") {
            return { signature: "t:throw:1:1", mtimeMs: 1_700_000_000_000, transcriptPath: p };
          }
          const info = await stat(p);
          return {
            signature: `t:${p}:${info.size}:${Math.floor(info.mtimeMs)}`,
            mtimeMs: info.mtimeMs,
            transcriptPath: p,
          };
        },
        async readTranscriptFirstUserPreview(transcriptPath) {
          readCalls.push(transcriptPath);
          if (transcriptPath.endsWith("s-throw.jsonl")) {
            throw new Error("simulated EACCES");
          }
          return readTranscriptFirstUserPreview(transcriptPath);
        },
      };

      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));

      // 1) catalog.list() 本身不读任何 transcript。
      const rawListed = await catalog.list();
      expect(rawListed.records).toHaveLength(7);
      expect(readCalls).toEqual([]);

      // 2) 第一页 limit=3：只读当页且无 overlay.preview 的条目（s-native, s-same；跳过 s-overlay）。
      const page1 = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 3 });
      expect(page1.data.map((t) => t.id)).toEqual(["s-native", "s-overlay", "s-same"]);
      expect(page1.nextCursor).not.toBeNull();
      expect(page1.data[0]?.preview).toBe("请帮我检查 Antigravity 列表预览逻辑");
      expect(page1.data[0]?.name).toBe("桌面端自动标题");
      expect(page1.data[1]?.preview).toBe("Mimi 观察到的首条提示词");
      expect(page1.data[2]?.preview).toBe("相同标题与正文");
      expect(readCalls.length).toBeLessThanOrEqual(3);
      expect(readCalls).toEqual([tNative, tSameAsTitle]);

      // 3) 同一 revision 第二次请求第一页：命中内存缓存，不重复读取。
      readCalls.length = 0;
      const page1Again = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 3 });
      expect(page1Again.data.map((t) => t.preview)).toEqual([
        "请帮我检查 Antigravity 列表预览逻辑",
        "Mimi 观察到的首条提示词",
        "相同标题与正文",
      ]);
      expect(readCalls).toEqual([]);

      // 4) 第二页（使用 nextCursor）覆盖无用户文本 / 损坏 / 缺失 / 读取报错，均静默回退到标题。
      const page2 = await handlers.list({
        sortKey: "updated_at",
        sortDirection: "desc",
        limit: 4,
        cursor: page1.nextCursor,
      });
      expect(page2.data.map((t) => t.id)).toEqual(["s-no-user", "s-corrupt", "s-missing", "s-throw"]);
      expect(page2.nextCursor).toBeNull();
      expect(page2.data.map((t) => t.preview)).toEqual([
        "无用户文本标题",
        "损坏日志标题",
        "缺失日志标题",
        "读取报错标题",
      ]);
      // s-missing 无 transcriptPath 不会调用读取。
      expect(readCalls.length).toBeLessThanOrEqual(4);
      expect(readCalls).toEqual([tNoUser, tCorrupt, path.join(tmp, "s-throw.jsonl")]);

      // 5) 再次请求第二页：s-no-user 与 s-corrupt 的 null 结果命中缓存，不重复读取（仅异常抛出的 s-throw 不缓存）。
      readCalls.length = 0;
      await handlers.list({
        sortKey: "updated_at",
        sortDirection: "desc",
        limit: 4,
        cursor: page1.nextCursor,
      });
      expect(readCalls).toEqual([path.join(tmp, "s-throw.jsonl")]);

      // 6) 修改 s-native 的 transcript 内容和 mtime（revision 变化）后，再次列表重新读取并更新预览。
      readCalls.length = 0;
      await writeFile(
        tNative,
        `${JSON.stringify({
          step_index: 0,
          type: "USER_INPUT",
          content: "<USER_REQUEST>\n更新后的首条原生用户提问内容\n</USER_REQUEST>",
        })}\n`,
        "utf8",
      );
      const updatedTime = new Date("2026-12-04T09:00:08Z");
      await utimes(tNative, updatedTime, updatedTime);
      const page1Updated = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 3 });
      expect(page1Updated.data[0]?.preview).toBe("更新后的首条原生用户提问内容");
      expect(readCalls).toEqual([tNative]);

      // 7) thread/read 对外行为保持不变（不改写 thread/read 逻辑）。
      const readRes = await handlers.read({ threadId: "s-native" });
      expect(readRes.thread.id).toBe("s-native");
      expect(readRes.thread.name).toBe("桌面端自动标题");
      expect(readRes.thread.preview).toBe("桌面端自动标题");
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("end-to-end with createAcpSessionBackend resolves cli and other(desktop) transcripts without session/load and rejects unsafe sessionId", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-e2e-"));
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });
      const env = envForHome(tmp);

      await writeSyntheticTranscript(
        tmp,
        "cli",
        "cli-session-1",
        [
          JSON.stringify({
            step_index: 0,
            type: "USER_INPUT",
            content: "<USER_REQUEST>\nCLI 侧发送的首条消息\n</USER_REQUEST>",
          }),
        ],
        "transcript.jsonl",
      );
      await writeSyntheticTranscript(
        tmp,
        "other",
        "desktop-session-1",
        [
          JSON.stringify({
            step_index: 0,
            type: "USER_INPUT",
            content: "<USER_REQUEST>\nAntigravity 桌面端发送的首条消息\n</USER_REQUEST>",
          }),
        ],
        "transcript_full.jsonl",
      );

      // 伪造一个位于 brain 之外的敏感文件，验证不合法 sessionId 绝不会被 resolveTranscriptPath 拼出读取。
      const outsideLogs = path.join(tmp, ".gemini", "antigravity-cli", ".system_generated", "logs");
      await mkdir(outsideLogs, { recursive: true });
      await writeFile(
        path.join(outsideLogs, "transcript_full.jsonl"),
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: "SECRET_OUTSIDE" })}\n`,
        "utf8",
      );

      const sessions: FakeStoredSession[] = [
        {
          sessionId: "desktop-session-1",
          cwd: ws,
          title: "桌面端会话标题",
          updatedAt: "2026-12-04T11:00:02Z",
          modeId: "default",
          model: "gemini-4-carbon",
          thoughtLevel: "medium",
          replayUpdates: [],
          appDataDirName: "antigravity",
        },
        {
          sessionId: "cli-session-1",
          cwd: ws,
          title: "CLI 会话标题",
          updatedAt: "2026-12-04T11:00:01Z",
          modeId: "default",
          model: "gemini-4-carbon",
          thoughtLevel: "medium",
          replayUpdates: [],
          appDataDirName: "antigravity-cli",
        },
      ];

      const world = new FakeAgyWorld({ sessions });
      const sentAcpMethods: string[] = [];
      const trackingSpawnTransport: typeof world.spawnTransport = (options) => {
        const transport = world.spawnTransport(options);
        let buf = "";
        transport.stdin.on("data", (chunk: Buffer | string) => {
          buf += typeof chunk === "string" ? chunk : chunk.toString("utf8");
          let nl = buf.indexOf("\n");
          while (nl >= 0) {
            const line = buf.slice(0, nl).trim();
            buf = buf.slice(nl + 1);
            nl = buf.indexOf("\n");
            if (!line) continue;
            try {
              const msg = JSON.parse(line) as { method?: unknown };
              if (typeof msg.method === "string") {
                sentAcpMethods.push(msg.method);
              }
            } catch {
              // ignore non-json
            }
          }
        });
        return transport;
      };
      const cliAcp = new SharedReadonlyAcp(() => "fake-agy", trackingSpawnTransport, () => env, "antigravity-cli");
      const otherAcp = new SharedReadonlyAcp(() => "fake-agy", trackingSpawnTransport, () => env, "antigravity");
      const backend = createAcpSessionBackend(cliAcp, otherAcp, () => env);
      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));

      try {
        const listed = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
        expect(listed.data.map((t) => ({ id: t.id, name: t.name, preview: t.preview }))).toEqual([
          {
            id: "desktop-session-1",
            name: "桌面端会话标题",
            preview: "Antigravity 桌面端发送的首条消息",
          },
          {
            id: "cli-session-1",
            name: "CLI 会话标题",
            preview: "CLI 侧发送的首条消息",
          },
        ]);
        // 列表刷新只调用 initialize + session/list，不得触发任何 session/load。
        expect(sentAcpMethods).toContain("session/list");
        expect(sentAcpMethods).not.toContain("session/load");
        // 非法 sessionId 通过 diskRevision 绝不返回 transcriptPath。
        expect(await backend.diskRevision?.("../escape", "cli")).toBeUndefined();
      } finally {
        await Promise.allSettled([cliAcp.close(), otherAcp.close()]);
      }
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("list preview extracts only user body for long quotes/items and skips metadata-only USER_INPUT records", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-quote-meta-"));
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });

      const longQuote = "引".repeat(PROMPT_PREVIEW_MAX_CHARS + 60);
      const quoteRaw = [
        "<USER_REQUEST>",
        "@[Quote] 请只提取用户自己写的正文",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T18:00:00+08:00.",
        "",
        "The user has mentioned some items in the form @[ITEM]. Here is extra information about the items that were mentioned by the user, in the order that they appear:",
        "",
        "@[Quote] is a [Text Block]:",
        longQuote,
        "</ADDITIONAL_METADATA>",
      ].join("\n");
      // 保持历史/回合展示用 formatTranscriptUserText 的既有引用展开行为不变。
      expect(formatTranscriptUserText(quoteRaw)).toBe(`> ${longQuote}\n\n请只提取用户自己写的正文`);

      const longItem = "x".repeat(PROMPT_PREVIEW_MAX_CHARS + 60);
      const itemRaw = [
        "<USER_REQUEST>",
        "帮我检查 @[catalog.ts] 里的缓存逻辑",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "The user has mentioned some items in the form @[ITEM]. Here is extra information about the items that were mentioned by the user, in the order that they appear:",
        "",
        "@[catalog.ts] is a [File]:",
        longItem,
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      const tLongQuote = path.join(tmp, "s-long-quote.jsonl");
      await writeFile(
        tLongQuote,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: quoteRaw })}\n`,
        "utf8",
      );
      await utimes(tLongQuote, new Date("2026-12-04T10:00:04Z"), new Date("2026-12-04T10:00:04Z"));

      const tLongItem = path.join(tmp, "s-long-item.jsonl");
      await writeFile(
        tLongItem,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: itemRaw })}\n`,
        "utf8",
      );
      await utimes(tLongItem, new Date("2026-12-04T10:00:03Z"), new Date("2026-12-04T10:00:03Z"));

      const tMetaThenBody = path.join(tmp, "s-meta-then-body.jsonl");
      await writeFile(
        tMetaThenBody,
        [
          JSON.stringify({
            step_index: 0,
            type: "USER_INPUT",
            content:
              "<ADDITIONAL_METADATA>\nThe current local time is: 2026-12-04T18:00:00+08:00.\n</ADDITIONAL_METADATA>",
          }),
          JSON.stringify({
            step_index: 1,
            type: "USER_INPUT",
            content: [
              "<USER_REQUEST>",
              "@[Quote]",
              "</USER_REQUEST>",
              "<ADDITIONAL_METADATA>",
              "The user has mentioned some items in the form @[ITEM]. Here is extra information about the items that were mentioned by the user, in the order that they appear:",
              "",
              "@[Quote] is a [Text Block]:",
              "仅引用无正文",
              "</ADDITIONAL_METADATA>",
            ].join("\n"),
          }),
          JSON.stringify({
            step_index: 2,
            type: "USER_INPUT",
            content: "<USER_REQUEST>\n紧随纯元数据之后的真正用户提问\n</USER_REQUEST>",
          }),
        ].join("\n") + "\n",
        "utf8",
      );
      await utimes(tMetaThenBody, new Date("2026-12-04T10:00:02Z"), new Date("2026-12-04T10:00:02Z"));

      const tMetaOnly = path.join(tmp, "s-meta-only.jsonl");
      await writeFile(
        tMetaOnly,
        [
          JSON.stringify({
            step_index: 0,
            type: "USER_INPUT",
            content:
              "<ADDITIONAL_METADATA>\nThe current local time is: 2026-12-04T18:00:00+08:00.\n</ADDITIONAL_METADATA>\n<USER_SETTINGS_CHANGE>\nModel changed\n</USER_SETTINGS_CHANGE>",
          }),
        ].join("\n") + "\n",
        "utf8",
      );
      await utimes(tMetaOnly, new Date("2026-12-04T10:00:01Z"), new Date("2026-12-04T10:00:01Z"));

      expect(await readTranscriptFirstUserPreview(tLongQuote)).toEqual({
        kind: "found",
        preview: "请只提取用户自己写的正文",
      });
      expect(await readTranscriptFirstUserPreview(tLongItem)).toEqual({
        kind: "found",
        preview: "帮我检查 @[catalog.ts] 里的缓存逻辑",
      });
      expect(await readTranscriptFirstUserPreview(tMetaThenBody)).toEqual({
        kind: "found",
        preview: "紧随纯元数据之后的真正用户提问",
      });
      expect(await readTranscriptFirstUserPreview(tMetaOnly)).toEqual({ kind: "empty" });

      const transcriptPaths = new Map<string, string>([
        ["s-long-quote", tLongQuote],
        ["s-long-item", tLongItem],
        ["s-meta-then-body", tMetaThenBody],
        ["s-meta-only", tMetaOnly],
      ]);
      const summaries: AcpSessionSummary[] = [
        { sessionId: "s-long-quote", cwd: ws, title: "长引用标题", updatedAt: "2026-12-04T10:00:04Z" },
        { sessionId: "s-long-item", cwd: ws, title: "长文件引用标题", updatedAt: "2026-12-04T10:00:03Z" },
        { sessionId: "s-meta-then-body", cwd: ws, title: "元数据后有正文标题", updatedAt: "2026-12-04T10:00:02Z" },
        { sessionId: "s-meta-only", cwd: ws, title: "纯元数据回退标题", updatedAt: "2026-12-04T10:00:01Z" },
      ];
      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] } };
        },
        async loadReplay() {
          throw new Error("thread/list must not trigger loadReplay");
        },
        async resolveSessionOrigin() {
          return "cli";
        },
        conversationFilePath() {
          return null;
        },
        async diskRevision(sessionId) {
          const p = transcriptPaths.get(sessionId);
          if (!p) return undefined;
          const info = await stat(p);
          return {
            signature: `t:${p}:${info.size}:${Math.floor(info.mtimeMs)}`,
            mtimeMs: info.mtimeMs,
            transcriptPath: p,
          };
        },
        readTranscriptFirstUserPreview(transcriptPath) {
          return readTranscriptFirstUserPreview(transcriptPath);
        },
      };

      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));
      const listed = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
      expect(listed.data.map((t) => ({ id: t.id, preview: t.preview }))).toEqual([
        { id: "s-long-quote", preview: "请只提取用户自己写的正文" },
        { id: "s-long-item", preview: "帮我检查 @[catalog.ts] 里的缓存逻辑" },
        { id: "s-meta-then-body", preview: "紧随纯元数据之后的真正用户提问" },
        { id: "s-meta-only", preview: "纯元数据回退标题" },
      ]);
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("transient I/O errors are not cached for the same revision and recover on refresh while empty results remain cached", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-io-retry-"));
    const tChmod = path.join(tmp, "s-chmod.jsonl");
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });

      const tTransient = path.join(tmp, "s-transient.jsonl");
      await writeFile(
        tTransient,
        `${JSON.stringify({
          step_index: 0,
          type: "USER_INPUT",
          content: "<USER_REQUEST>\n临时 IO 失败恢复后的原生首条正文\n</USER_REQUEST>",
        })}\n`,
        "utf8",
      );
      await utimes(tTransient, new Date("2026-12-04T12:00:03Z"), new Date("2026-12-04T12:00:03Z"));

      const tEmpty = path.join(tmp, "s-empty.jsonl");
      await writeFile(
        tEmpty,
        `${JSON.stringify({ step_index: 0, type: "PLANNER_RESPONSE", content: "assistant only" })}\n`,
        "utf8",
      );
      await utimes(tEmpty, new Date("2026-12-04T12:00:02Z"), new Date("2026-12-04T12:00:02Z"));

      await writeFile(
        tChmod,
        `${JSON.stringify({
          step_index: 0,
          type: "USER_INPUT",
          content: "<USER_REQUEST>\nchmod EACCES 恢复后的原生正文\n</USER_REQUEST>",
        })}\n`,
        "utf8",
      );
      await utimes(tChmod, new Date("2026-12-04T12:00:01Z"), new Date("2026-12-04T12:00:01Z"));

      // 1) 验证 handle.read 阶段抛 EIO 时返回 error 且必定关闭文件句柄。
      let closedAfterReadError = false;
      const readErrorResult = await readTranscriptFirstUserPreview(tTransient, {
        openFile: (async () => ({
          async stat() {
            return { isFile: () => true, size: 128 };
          },
          async read() {
            const err = Object.assign(new Error("simulated EIO"), { code: "EIO" });
            throw err;
          },
          async close() {
            closedAfterReadError = true;
          },
        })) as unknown as typeof open,
      });
      expect(readErrorResult.kind).toBe("error");
      expect(closedAfterReadError).toBe(true);

      // 2) 通过真实 readTranscriptFirstUserPreview 路径验证：首次 EMFILE 失败不写入缓存，同 revision 二次刷新立即恢复；
      //    同时验证成功读取但无正文（s-empty）在同 revision 下仍命中缓存不再重读。
      let failTransientOnce = true;
      const readCalls: string[] = [];
      const transcriptPaths = new Map<string, string>([
        ["s-transient", tTransient],
        ["s-empty", tEmpty],
        ["s-chmod", tChmod],
      ]);
      const summaries: AcpSessionSummary[] = [
        { sessionId: "s-transient", cwd: ws, title: "EMFILE 回退标题", updatedAt: "2026-12-04T12:00:03Z" },
        { sessionId: "s-empty", cwd: ws, title: "无正文回退标题", updatedAt: "2026-12-04T12:00:02Z" },
        { sessionId: "s-chmod", cwd: ws, title: "EACCES 回退标题", updatedAt: "2026-12-04T12:00:01Z" },
      ];
      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] } };
        },
        async loadReplay() {
          throw new Error("thread/list must not trigger loadReplay");
        },
        async resolveSessionOrigin() {
          return "cli";
        },
        conversationFilePath() {
          return null;
        },
        async diskRevision(sessionId) {
          const p = transcriptPaths.get(sessionId);
          if (!p) return undefined;
          const info = await stat(p);
          return {
            signature: `t:${p}:${info.size}:${Math.floor(info.mtimeMs)}`,
            mtimeMs: info.mtimeMs,
            transcriptPath: p,
          };
        },
        async readTranscriptFirstUserPreview(transcriptPath) {
          readCalls.push(transcriptPath);
          if (transcriptPath === tTransient && failTransientOnce) {
            failTransientOnce = false;
            return readTranscriptFirstUserPreview(transcriptPath, {
              openFile: (async () => {
                throw Object.assign(new Error("too many open files"), { code: "EMFILE" });
              }) as unknown as typeof open,
            });
          }
          return readTranscriptFirstUserPreview(transcriptPath);
        },
      };

      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));

      const canTestChmodEacces = process.platform !== "win32" && (typeof process.getuid !== "function" || process.getuid() !== 0);
      const revBeforeChmod = await backend.diskRevision?.("s-chmod", "cli");
      if (canTestChmodEacces) {
        await chmod(tChmod, 0o000);
      }

      const first = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
      expect(first.data.map((t) => ({ id: t.id, preview: t.preview }))).toEqual([
        { id: "s-transient", preview: "EMFILE 回退标题" },
        { id: "s-empty", preview: "无正文回退标题" },
        {
          id: "s-chmod",
          preview: canTestChmodEacces ? "EACCES 回退标题" : "chmod EACCES 恢复后的原生正文",
        },
      ]);
      expect(readCalls).toEqual([tTransient, tEmpty, tChmod]);

      if (canTestChmodEacces) {
        await chmod(tChmod, 0o644);
        const revAfterChmod = await backend.diskRevision?.("s-chmod", "cli");
        expect(revAfterChmod?.signature).toBe(revBeforeChmod?.signature);
      }

      // 第二次列表（同一 revision）：s-transient（以及 s-chmod）重新尝试并恢复原生正文；s-empty 命中缓存不重读。
      readCalls.length = 0;
      const second = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
      expect(second.data.map((t) => ({ id: t.id, preview: t.preview }))).toEqual([
        { id: "s-transient", preview: "临时 IO 失败恢复后的原生首条正文" },
        { id: "s-empty", preview: "无正文回退标题" },
        { id: "s-chmod", preview: "chmod EACCES 恢复后的原生正文" },
      ]);
      expect(readCalls).toEqual(canTestChmodEacces ? [tTransient, tChmod] : [tTransient]);

      // 第三次列表（同一 revision）：全部成功结果已缓存，不再触发任何读取。
      readCalls.length = 0;
      const third = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
      expect(third.data.map((t) => ({ id: t.id, preview: t.preview }))).toEqual([
        { id: "s-transient", preview: "临时 IO 失败恢复后的原生首条正文" },
        { id: "s-empty", preview: "无正文回退标题" },
        { id: "s-chmod", preview: "chmod EACCES 恢复后的原生正文" },
      ]);
      expect(readCalls).toEqual([]);
    } finally {
      await chmod(tChmod, 0o644).catch(() => {});
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("ignores USER_REQUEST examples inside closed or unclosed metadata blocks while preserving unwrapped and top-level user body", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-meta-tags-"));
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });

      const unwrappedWithMetaSample = [
        "这是无包装的真实用户正文",
        "<ADDITIONAL_METADATA>",
        "The user has mentioned some items in the form @[ITEM]. Here is extra information about the items that were mentioned by the user, in the order that they appear:",
        "",
        "@[doc.md] is a [File]:",
        "示例片段：<USER_REQUEST>示例里的内容</USER_REQUEST>",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      const metaOnlyWithSample = [
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T18:00:00+08:00.",
        "附带文件里的示例：<USER_REQUEST>元数据里的示例</USER_REQUEST>",
        "</ADDITIONAL_METADATA>",
        "<USER_SETTINGS_CHANGE>",
        "<USER_REQUEST>设置变更里的示例</USER_REQUEST>",
        "</USER_SETTINGS_CHANGE>",
      ].join("\n");

      const unclosedMetaOnlyWithSample = [
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T18:00:00+08:00.",
        "<USER_REQUEST>未闭合元数据里的示例</USER_REQUEST>",
      ].join("\n");

      const unclosedSettingsWithSample = [
        "<USER_SETTINGS_CHANGE>",
        "Model changed",
        "<USER_REQUEST>未闭合设置块里的示例</USER_REQUEST>",
      ].join("\n");

      const unwrappedBeforeUnclosedMeta = [
        "未闭合元数据之前的真实正文",
        "<ADDITIONAL_METADATA>",
        "<USER_REQUEST>未闭合元数据里的示例</USER_REQUEST>",
      ].join("\n");

      const metaBeforeTopLevelRequest = [
        "<ADDITIONAL_METADATA>",
        "<USER_REQUEST>前置元数据里的示例</USER_REQUEST>",
        "</ADDITIONAL_METADATA>",
        "<USER_REQUEST>",
        "元数据之后的顶层真实请求",
        "</USER_REQUEST>",
      ].join("\n");

      const topLevelRequestMentioningMetaTag = [
        "<USER_REQUEST>",
        "请修复 <ADDITIONAL_METADATA> 里的标签解析",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T18:00:00+08:00.",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      expect(extractTranscriptUserPreviewText(unwrappedWithMetaSample)).toBe("这是无包装的真实用户正文");
      expect(extractTranscriptUserPreviewText(metaOnlyWithSample)).toBe("");
      expect(extractTranscriptUserPreviewText(unclosedMetaOnlyWithSample)).toBe("");
      expect(extractTranscriptUserPreviewText(unclosedSettingsWithSample)).toBe("");
      expect(extractTranscriptUserPreviewText(unwrappedBeforeUnclosedMeta)).toBe("未闭合元数据之前的真实正文");
      expect(extractTranscriptUserPreviewText(metaBeforeTopLevelRequest)).toBe("元数据之后的顶层真实请求");
      expect(extractTranscriptUserPreviewText(topLevelRequestMentioningMetaTag)).toBe(
        "请修复 <ADDITIONAL_METADATA> 里的标签解析",
      );

      // 1) 无包装真实正文 + 元数据内含 <USER_REQUEST> 示例 → 预览为真实正文。
      const tUnwrapped = path.join(tmp, "s-unwrapped-meta-sample.jsonl");
      await writeFile(
        tUnwrapped,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: unwrappedWithMetaSample })}\n`,
        "utf8",
      );
      await utimes(tUnwrapped, new Date("2026-12-04T13:00:05Z"), new Date("2026-12-04T13:00:05Z"));

      // 2) 纯元数据（含 <USER_REQUEST> 示例）后跟一条有正文的 USER_INPUT → 跳过纯元数据，取后者正文。
      const tMetaSampleThenBody = path.join(tmp, "s-meta-sample-then-body.jsonl");
      await writeFile(
        tMetaSampleThenBody,
        [
          JSON.stringify({ step_index: 0, type: "USER_INPUT", content: metaOnlyWithSample }),
          JSON.stringify({
            step_index: 1,
            type: "USER_INPUT",
            content: "<USER_REQUEST>\n跳过含示例元数据后的真实提问\n</USER_REQUEST>",
          }),
        ].join("\n") + "\n",
        "utf8",
      );
      await utimes(tMetaSampleThenBody, new Date("2026-12-04T13:00:04Z"), new Date("2026-12-04T13:00:04Z"));

      // 3) 只有纯元数据（内含 <USER_REQUEST> 示例）→ 返回 empty，thread/list 回退标题。
      const tMetaSampleOnly = path.join(tmp, "s-meta-sample-only.jsonl");
      await writeFile(
        tMetaSampleOnly,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: metaOnlyWithSample })}\n`,
        "utf8",
      );
      await utimes(tMetaSampleOnly, new Date("2026-12-04T13:00:03Z"), new Date("2026-12-04T13:00:03Z"));

      // 4) 未闭合元数据块内含 <USER_REQUEST> 示例 → 不当作正文，跳过并取下一条或回退标题。
      const tUnclosedMetaOnly = path.join(tmp, "s-unclosed-meta-only.jsonl");
      await writeFile(
        tUnclosedMetaOnly,
        [
          JSON.stringify({ step_index: 0, type: "USER_INPUT", content: unclosedMetaOnlyWithSample }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: unclosedSettingsWithSample }),
        ].join("\n") + "\n",
        "utf8",
      );
      await utimes(tUnclosedMetaOnly, new Date("2026-12-04T13:00:02Z"), new Date("2026-12-04T13:00:02Z"));

      const tUnwrappedBeforeUnclosed = path.join(tmp, "s-unwrapped-before-unclosed.jsonl");
      await writeFile(
        tUnwrappedBeforeUnclosed,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: unwrappedBeforeUnclosedMeta })}\n`,
        "utf8",
      );
      await utimes(tUnwrappedBeforeUnclosed, new Date("2026-12-04T13:00:01Z"), new Date("2026-12-04T13:00:01Z"));

      expect(await readTranscriptFirstUserPreview(tUnwrapped)).toEqual({
        kind: "found",
        preview: "这是无包装的真实用户正文",
      });
      expect(await readTranscriptFirstUserPreview(tMetaSampleThenBody)).toEqual({
        kind: "found",
        preview: "跳过含示例元数据后的真实提问",
      });
      expect(await readTranscriptFirstUserPreview(tMetaSampleOnly)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tUnclosedMetaOnly)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tUnwrappedBeforeUnclosed)).toEqual({
        kind: "found",
        preview: "未闭合元数据之前的真实正文",
      });

      const transcriptPaths = new Map<string, string>([
        ["s-unwrapped-meta-sample", tUnwrapped],
        ["s-meta-sample-then-body", tMetaSampleThenBody],
        ["s-meta-sample-only", tMetaSampleOnly],
        ["s-unclosed-meta-only", tUnclosedMetaOnly],
        ["s-unwrapped-before-unclosed", tUnwrappedBeforeUnclosed],
      ]);
      const summaries: AcpSessionSummary[] = [
        { sessionId: "s-unwrapped-meta-sample", cwd: ws, title: "无包装含示例标题", updatedAt: "2026-12-04T13:00:05Z" },
        { sessionId: "s-meta-sample-then-body", cwd: ws, title: "元数据示例后有正文标题", updatedAt: "2026-12-04T13:00:04Z" },
        { sessionId: "s-meta-sample-only", cwd: ws, title: "纯元数据含示例回退标题", updatedAt: "2026-12-04T13:00:03Z" },
        { sessionId: "s-unclosed-meta-only", cwd: ws, title: "未闭合元数据回退标题", updatedAt: "2026-12-04T13:00:02Z" },
        { sessionId: "s-unwrapped-before-unclosed", cwd: ws, title: "未闭合前正文标题", updatedAt: "2026-12-04T13:00:01Z" },
      ];
      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] } };
        },
        async loadReplay() {
          throw new Error("thread/list must not trigger loadReplay");
        },
        async resolveSessionOrigin() {
          return "cli";
        },
        conversationFilePath() {
          return null;
        },
        async diskRevision(sessionId) {
          const p = transcriptPaths.get(sessionId);
          if (!p) return undefined;
          const info = await stat(p);
          return {
            signature: `t:${p}:${info.size}:${Math.floor(info.mtimeMs)}`,
            mtimeMs: info.mtimeMs,
            transcriptPath: p,
          };
        },
        readTranscriptFirstUserPreview(transcriptPath) {
          return readTranscriptFirstUserPreview(transcriptPath);
        },
      };

      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));
      const listed = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
      expect(listed.data.map((t) => ({ id: t.id, preview: t.preview }))).toEqual([
        { id: "s-unwrapped-meta-sample", preview: "这是无包装的真实用户正文" },
        { id: "s-meta-sample-then-body", preview: "跳过含示例元数据后的真实提问" },
        { id: "s-meta-sample-only", preview: "纯元数据含示例回退标题" },
        { id: "s-unclosed-meta-only", preview: "未闭合元数据回退标题" },
        { id: "s-unwrapped-before-unclosed", preview: "未闭合元数据之前的真实正文" },
      ]);
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });
});
