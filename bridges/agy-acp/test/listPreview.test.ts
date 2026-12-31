import { describe, expect, test } from "bun:test";
import { chmod, mkdir, mkdtemp, open, rm, stat, utimes, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { Session } from "@mimi/appserver-kit/session/session.ts";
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
import { createApp } from "../src/app.ts";
import { createThreadHandlers, type AdapterThread, type AgyThreadListResponse } from "../src/handlers/threads.ts";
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
  test("caps cold preview reads across requests without dropping previews", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-preview-read-limit-"));
    try {
      const summaries = Array.from({ length: 12 }, (_, index) => ({
        sessionId: `session-${index}`,
        title: `Title ${index}`,
      }));
      let active = 0;
      let peak = 0;
      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] } };
        },
        async loadReplay() {
          throw new Error("must not load the complete transcript for a preview");
        },
        async resolveSessionOrigin() {
          return "cli";
        },
        conversationFilePath() {
          return null;
        },
        async diskRevision(sessionId) {
          return { signature: sessionId, mtimeMs: 1, transcriptPath: sessionId };
        },
        async readTranscriptFirstUserPreview(transcriptPath) {
          active += 1;
          peak = Math.max(peak, active);
          try {
            await new Promise<void>((resolve) => { setImmediate(resolve); });
            return { kind: "found", preview: `Preview ${transcriptPath}` };
          } finally {
            active -= 1;
          }
        },
      };
      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay });
      const { records } = await catalog.list();
      const pages = [records.slice(0, 6), records.slice(6)];
      const previews = await Promise.all(
        pages.map((page) => Promise.all(page.map((record) => catalog.resolveListPreview(record)))),
      );
      expect(peak).toBe(8);
      expect(previews.flat()).toEqual(summaries.map((summary) => `Preview ${summary.sessionId}`));
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("readTranscriptFirstUserPreview extracts earliest cleaned USER_INPUT with bounded chunked reads", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-reader-"));
    try {
      // 1a) 首条 USER_INPUT 正文为空白时直接返回 empty，不再向后回退到后续 USER_INPUT。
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
      expect(await readTranscriptFirstUserPreview(normalPath)).toEqual({ kind: "empty" });

      // 1b) 跳过前置 CHECKPOINT，提取最早一条干净 USER_INPUT 并清洗包装标签，忽略后续轮次与大尾部。
      const checkpointFirstValidPath = path.join(tmp, "checkpoint-first-valid.jsonl");
      await writeFile(
        checkpointFirstValidPath,
        [
          JSON.stringify({ step_index: 0, type: "CHECKPOINT", status: "DONE" }),
          JSON.stringify({
            step_index: 1,
            type: "USER_INPUT",
            content:
              "<USER_REQUEST>\n  帮我排查   iPad 工作区\nAntigravity 预览缺失问题  \n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-12-04\n</ADDITIONAL_METADATA>",
          }),
          JSON.stringify({
            step_index: 2,
            type: "USER_INPUT",
            content: "<USER_REQUEST>\n第二条用户消息不应覆盖首条\n</USER_REQUEST>",
          }),
          hugeTail,
        ].join("\n") + "\n",
        "utf8",
      );
      expect(await readTranscriptFirstUserPreview(checkpointFirstValidPath)).toEqual({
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

      // 7) 先 thread/list 后 thread/read：同一会话返回一致的原生首条正文预览，且命中 revision 缓存不重复读。
      readCalls.length = 0;
      const readRes = await handlers.read({ threadId: "s-native" });
      expect(readRes.thread.id).toBe("s-native");
      expect(readRes.thread.name).toBe("桌面端自动标题");
      expect(readRes.thread.preview).toBe("更新后的首条原生用户提问内容");
      expect(readCalls).toEqual([]);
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

      expect(await readTranscriptFirstUserPreview(tLongQuote)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tLongItem)).toEqual({
        kind: "found",
        preview: "帮我检查 @[catalog.ts] 里的缓存逻辑",
      });
      expect(await readTranscriptFirstUserPreview(tMetaThenBody)).toEqual({ kind: "empty" });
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
        { id: "s-long-quote", preview: "长引用标题" },
        { id: "s-long-item", preview: "帮我检查 @[catalog.ts] 里的缓存逻辑" },
        { id: "s-meta-then-body", preview: "元数据后有正文标题" },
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

      expect(extractTranscriptUserPreviewText(unwrappedWithMetaSample)).toBe("");
      expect(extractTranscriptUserPreviewText(metaOnlyWithSample)).toBe("");
      expect(extractTranscriptUserPreviewText(unclosedMetaOnlyWithSample)).toBe("");
      expect(extractTranscriptUserPreviewText(unclosedSettingsWithSample)).toBe("");
      expect(extractTranscriptUserPreviewText(unwrappedBeforeUnclosedMeta)).toBe("");
      expect(extractTranscriptUserPreviewText(metaBeforeTopLevelRequest)).toBe("");
      expect(extractTranscriptUserPreviewText(topLevelRequestMentioningMetaTag)).toBe("");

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

      expect(await readTranscriptFirstUserPreview(tUnwrapped)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tMetaSampleThenBody)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tMetaSampleOnly)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tUnclosedMetaOnly)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tUnwrappedBeforeUnclosed)).toEqual({ kind: "empty" });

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
        { id: "s-unwrapped-meta-sample", preview: "无包装含示例标题" },
        { id: "s-meta-sample-then-body", preview: "元数据示例后有正文标题" },
        { id: "s-meta-sample-only", preview: "纯元数据含示例回退标题" },
        { id: "s-unclosed-meta-only", preview: "未闭合元数据回退标题" },
        { id: "s-unwrapped-before-unclosed", preview: "未闭合前正文标题" },
      ]);
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("thread/list, thread/read, and thread/resume return consistent native preview without full transcript read or session/load", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-list-read-resume-"));
    try {
      const ws = path.join(tmp, "ws");
      const stateDir = path.join(tmp, "state");
      await mkdir(ws, { recursive: true });
      await mkdir(stateDir, { recursive: true });
      const env = envForHome(tmp);

      const hugeTail = JSON.stringify({
        step_index: 2,
        type: "PLANNER_RESPONSE",
        status: "DONE",
        content: "z".repeat(400 * 1024),
      });
      await writeSyntheticTranscript(
        tmp,
        "other",
        "desktop-read-1",
        [
          JSON.stringify({
            step_index: 0,
            type: "USER_INPUT",
            content: "<USER_REQUEST>\n桌面端原生首条正文，打开详情后不应被标题覆盖\n</USER_REQUEST>",
          }),
          hugeTail,
        ],
        "transcript_full.jsonl",
      );
      await writeSyntheticTranscript(
        tmp,
        "cli",
        "cli-read-1",
        [
          JSON.stringify({
            step_index: 0,
            type: "USER_INPUT",
            content: "<USER_REQUEST>\nCLI 原生首条正文，冷读也应一致\n</USER_REQUEST>",
          }),
          hugeTail,
        ],
        "transcript.jsonl",
      );

      const sessions: FakeStoredSession[] = [
        {
          sessionId: "desktop-read-1",
          cwd: ws,
          title: "桌面端自动标题",
          updatedAt: "2026-12-04T14:00:02Z",
          modeId: "default",
          model: "gemini-4-carbon",
          thoughtLevel: "medium",
          replayUpdates: [],
          appDataDirName: "antigravity",
        },
        {
          sessionId: "cli-read-1",
          cwd: ws,
          title: "CLI 自动标题",
          updatedAt: "2026-12-04T14:00:01Z",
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

      const app = createApp({
        stateDir,
        log: () => {},
        agyExecutable: () => "fake-agy",
        probeAgy: async () => ({ version: "1.5.14" }),
        spawnTransport: trackingSpawnTransport,
        env: () => env,
      });
      const ctx = { session: new Session("ios-preview-consistency"), generation: 1 };
      const call = async <T>(id: number, method: string, params: Record<string, unknown>): Promise<T> => {
        const frame = await app.router.dispatch({ id, method, params }, ctx);
        if ("error" in frame) {
          throw new Error(`RPC ${method} failed: ${JSON.stringify(frame.error)}`);
        }
        return frame.result as T;
      };

      try {
        // 1) 先 thread/list 再 thread/read 再 thread/resume：preview 完全一致且为原生首条正文。
        const listed = await call<AgyThreadListResponse>(1, "thread/list", {
          sortKey: "updated_at",
          sortDirection: "desc",
          limit: 1,
        });
        expect(listed.data).toHaveLength(1);
        const listedDesktop = listed.data[0]!;
        expect(listedDesktop.id).toBe("desktop-read-1");
        expect(listedDesktop.name).toBe("桌面端自动标题");
        expect(listedDesktop.preview).toBe("桌面端原生首条正文，打开详情后不应被标题覆盖");

        const readAfterList = await call<{ thread: AdapterThread }>(2, "thread/read", { threadId: "desktop-read-1" });
        expect(readAfterList.thread.name).toBe("桌面端自动标题");
        expect(readAfterList.thread.preview).toBe(listedDesktop.preview);

        const resumedAfterList = await call<{ thread: AdapterThread }>(3, "thread/resume", {
          threadId: "desktop-read-1",
          cwd: ws,
        });
        expect(resumedAfterList.thread.name).toBe("桌面端自动标题");
        expect(resumedAfterList.thread.preview).toBe(listedDesktop.preview);

        // 2) 未在第一页 list 里出现的会话，直接 thread/read / thread/resume 同样返回原生首条正文。
        const coldRead = await call<{ thread: AdapterThread }>(4, "thread/read", { threadId: "cli-read-1" });
        expect(coldRead.thread.name).toBe("CLI 自动标题");
        expect(coldRead.thread.preview).toBe("CLI 原生首条正文，冷读也应一致");

        const resumedCold = await call<{ thread: AdapterThread }>(5, "thread/resume", {
          threadId: "cli-read-1",
          cwd: ws,
        });
        expect(resumedCold.thread.preview).toBe("CLI 原生首条正文，冷读也应一致");

        // 3) 整个过程绝不触发 session/load。
        expect(sentAcpMethods).toContain("session/list");
        expect(sentAcpMethods).not.toContain("session/load");
      } finally {
        await app.close();
      }

      // 4) 用自定义 backend 断言 thread/read（includeTurns=false）绝不调用 loadTranscriptTurns 或 loadReplay，且先 list 后 read 命中缓存只读一次头部。
      const transcriptPath = path.join(tmp, "bounded-only.jsonl");
      await writeFile(
        transcriptPath,
        [
          JSON.stringify({
            step_index: 0,
            type: "USER_INPUT",
            content: "<USER_REQUEST>\n只读头部的首条正文\n</USER_REQUEST>",
          }),
          hugeTail,
        ].join("\n") + "\n",
        "utf8",
      );
      const boundedPreviewReads: string[] = [];
      const strictBackend: AgySessionBackend = {
        async listSummaries() {
          return {
            summaries: [{ sessionId: "s-bounded", cwd: ws, title: "回退标题", updatedAt: "2026-12-04T14:05:00Z" }],
            listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] },
          };
        },
        async loadReplay() {
          throw new Error("thread/read without turns must not trigger session/load");
        },
        async loadTranscriptTurns() {
          throw new Error("thread/read without includeTurns must not read full transcript");
        },
        async resolveSessionOrigin() {
          return "cli";
        },
        conversationFilePath() {
          return null;
        },
        async diskRevision() {
          const info = await stat(transcriptPath);
          return {
            signature: `t:${transcriptPath}:${info.size}:${Math.floor(info.mtimeMs)}`,
            mtimeMs: info.mtimeMs,
            transcriptPath,
          };
        },
        async readTranscriptFirstUserPreview(p) {
          boundedPreviewReads.push(p);
          return readTranscriptFirstUserPreview(p);
        },
      };
      const overlay = new AgyOverlay(path.join(tmp, "strict-overlay.json"));
      const catalog = new AgyCatalog({ backend: strictBackend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, strictBackend));
      const strictList = await handlers.list({ limit: 10 });
      const strictRead = await handlers.read({ threadId: "s-bounded" });
      expect(strictList.data[0]?.preview).toBe("只读头部的首条正文");
      expect(strictRead.thread.preview).toBe("只读头部的首条正文");
      expect(boundedPreviewReads).toEqual([transcriptPath]);
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("unwrapped quote-only USER_INPUT strips metadata-confirmed placeholder and skips to next real body or falls back to title", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-unwrapped-quote-"));
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });

      const unwrappedQuoteOnly = [
        "@[Quote]",
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T18:00:00+08:00.",
        "",
        "The user has mentioned some items in the form @[ITEM]. Here is extra information about the items that were mentioned by the user, in the order that they appear:",
        "",
        "@[Quote] is a [Text Block]:",
        "被引用的一整段上下文内容，不应作为用户正文",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      const unwrappedQuoteWithBody = [
        "@[Quote] 请解释上面这段报错原因",
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T18:00:00+08:00.",
        "",
        "The user has mentioned some items in the form @[ITEM]. Here is extra information about the items that were mentioned by the user, in the order that they appear:",
        "",
        "@[Quote] is a [Text Block]:",
        "ReferenceError: foo is not defined",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      expect(extractTranscriptUserPreviewText(unwrappedQuoteOnly)).toBe("");
      expect(extractTranscriptUserPreviewText(unwrappedQuoteWithBody)).toBe("");
      // 按收窄规则，无包装正文含 @[Quote] 引用占位符时同样返回空串回退标题。
      expect(extractTranscriptUserPreviewText("@[Quote]")).toBe("");

      const tQuoteThenReal = path.join(tmp, "s-unwrapped-quote-then-real.jsonl");
      await writeFile(
        tQuoteThenReal,
        [
          JSON.stringify({ step_index: 0, type: "USER_INPUT", content: unwrappedQuoteOnly }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: "第二条真正手写的用户正文" }),
        ].join("\n") + "\n",
        "utf8",
      );
      await utimes(tQuoteThenReal, new Date("2026-12-04T15:00:02Z"), new Date("2026-12-04T15:00:02Z"));

      const tQuoteOnly = path.join(tmp, "s-unwrapped-quote-only.jsonl");
      await writeFile(
        tQuoteOnly,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: unwrappedQuoteOnly })}\n`,
        "utf8",
      );
      await utimes(tQuoteOnly, new Date("2026-12-04T15:00:01Z"), new Date("2026-12-04T15:00:01Z"));

      expect(await readTranscriptFirstUserPreview(tQuoteThenReal)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tQuoteOnly)).toEqual({ kind: "empty" });

      const transcriptPaths = new Map<string, string>([
        ["s-quote-then-real", tQuoteThenReal],
        ["s-quote-only", tQuoteOnly],
      ]);
      const summaries: AcpSessionSummary[] = [
        { sessionId: "s-quote-then-real", cwd: ws, title: "纯引用后有正文标题", updatedAt: "2026-12-04T15:00:02Z" },
        { sessionId: "s-quote-only", cwd: ws, title: "无包装纯引用回退标题", updatedAt: "2026-12-04T15:00:01Z" },
      ];
      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] } };
        },
        async loadReplay() {
          throw new Error("must not trigger loadReplay");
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
        readTranscriptFirstUserPreview(p) {
          return readTranscriptFirstUserPreview(p);
        },
      };
      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));

      const listed = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
      expect(listed.data.map((t) => ({ id: t.id, preview: t.preview }))).toEqual([
        { id: "s-quote-then-real", preview: "纯引用后有正文标题" },
        { id: "s-quote-only", preview: "无包装纯引用回退标题" },
      ]);
      expect((await handlers.read({ threadId: "s-quote-then-real" })).thread.preview).toBe("纯引用后有正文标题");
      expect((await handlers.read({ threadId: "s-quote-only" })).thread.preview).toBe("无包装纯引用回退标题");
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("preserves literal tags in user body and ignores closing metadata tags inside attachments", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-literal-tags-"));
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });

      // (a) 无包装正文中出现 <USER_REQUEST>示例</USER_REQUEST> 字样：保留原正文，绝不摘取“示例”。
      const unwrappedWithLiteralUserRequest = "帮我修复解析里 <USER_REQUEST>示例</USER_REQUEST> 被误提取的问题";
      const unwrappedLiteralWithTrailingMeta = [
        "帮我修复解析里 <USER_REQUEST>示例</USER_REQUEST> 被误提取的问题",
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T18:00:00+08:00.",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      // 包装正文内含字面量 </USER_REQUEST>：取匹配原生尾部结构的闭合标签，不截断正文。
      const wrappedWithLiteralCloseTag = [
        "<USER_REQUEST>",
        "请处理正文里出现的 </USER_REQUEST> 字样不要截断",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T18:00:00+08:00.",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      // (b) 附件内容含字面量 </ADDITIONAL_METADATA> 且之后紧跟示例文本：不得提前结束元数据块。
      const metaOnlyAttachmentClosingTag = [
        "<ADDITIONAL_METADATA>",
        "The user has mentioned some items in the form @[ITEM]. Here is extra information about the items that were mentioned by the user, in the order that they appear:",
        "",
        "@[doc.md] is a [File]:",
        "文档演示闭合标签：</ADDITIONAL_METADATA>",
        "紧随字面量闭合标签后的附件示例文本，绝不能成为预览",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      const metaOnlyAttachmentClosingThenSettings = [
        "<ADDITIONAL_METADATA>",
        "@[doc.md] is a [File]:",
        "文档演示闭合标签：</ADDITIONAL_METADATA>",
        "附件里的后续示例文本",
        "</ADDITIONAL_METADATA>",
        "<USER_SETTINGS_CHANGE>",
        "Model changed",
        "</USER_SETTINGS_CHANGE>",
      ].join("\n");

      const unclosedMetaAttachmentClosingTag = [
        "<ADDITIONAL_METADATA>",
        "@[doc.md] is a [File]:",
        "未闭合元数据里的字面量 </ADDITIONAL_METADATA>",
        "紧随其后的附件示例文本不应泄露",
      ].join("\n");

      const unwrappedWithAttachmentClosingTag = [
        "无包装真实正文，附件里有闭合标签",
        "<ADDITIONAL_METADATA>",
        "@[doc.md] is a [File]:",
        "文档演示闭合标签：</ADDITIONAL_METADATA>",
        "紧随字面量闭合标签后的附件示例文本",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      const wrappedWithAttachmentClosingTag = [
        "<USER_REQUEST>",
        "包装真实正文，附件里有闭合标签",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "@[doc.md] is a [File]:",
        "文档演示闭合标签：</ADDITIONAL_METADATA>",
        "紧随字面量闭合标签后的附件示例文本",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      // 未闭合 <USER_REQUEST> 结构不明确：宁可返回空回退标题。
      const unclosedUserRequest = "<USER_REQUEST>\n没有闭合的请求体";

      expect(extractTranscriptUserPreviewText(unwrappedWithLiteralUserRequest)).toBe("");
      expect(extractTranscriptUserPreviewText(unwrappedLiteralWithTrailingMeta)).toBe("");
      expect(extractTranscriptUserPreviewText(wrappedWithLiteralCloseTag)).toBe("");
      expect(extractTranscriptUserPreviewText(metaOnlyAttachmentClosingTag)).toBe("");
      expect(extractTranscriptUserPreviewText(metaOnlyAttachmentClosingThenSettings)).toBe("");
      expect(extractTranscriptUserPreviewText(unclosedMetaAttachmentClosingTag)).toBe("");
      expect(extractTranscriptUserPreviewText(unwrappedWithAttachmentClosingTag)).toBe("");
      expect(extractTranscriptUserPreviewText(wrappedWithAttachmentClosingTag)).toBe("");
      expect(extractTranscriptUserPreviewText(unclosedUserRequest)).toBe("");

      const tUnwrappedLiteral = path.join(tmp, "s-unwrapped-literal.jsonl");
      await writeFile(
        tUnwrappedLiteral,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: unwrappedLiteralWithTrailingMeta })}\n`,
        "utf8",
      );
      await utimes(tUnwrappedLiteral, new Date("2026-12-04T16:00:03Z"), new Date("2026-12-04T16:00:03Z"));

      const tAttachmentCloseOnly = path.join(tmp, "s-attachment-close-only.jsonl");
      await writeFile(
        tAttachmentCloseOnly,
        [
          JSON.stringify({ step_index: 0, type: "USER_INPUT", content: metaOnlyAttachmentClosingTag }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: unclosedMetaAttachmentClosingTag }),
        ].join("\n") + "\n",
        "utf8",
      );
      await utimes(tAttachmentCloseOnly, new Date("2026-12-04T16:00:02Z"), new Date("2026-12-04T16:00:02Z"));

      const tAttachmentCloseBody = path.join(tmp, "s-attachment-close-body.jsonl");
      await writeFile(
        tAttachmentCloseBody,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: unwrappedWithAttachmentClosingTag })}\n`,
        "utf8",
      );
      await utimes(tAttachmentCloseBody, new Date("2026-12-04T16:00:01Z"), new Date("2026-12-04T16:00:01Z"));

      const transcriptPaths = new Map<string, string>([
        ["s-unwrapped-literal", tUnwrappedLiteral],
        ["s-attachment-close-only", tAttachmentCloseOnly],
        ["s-attachment-close-body", tAttachmentCloseBody],
      ]);
      const summaries: AcpSessionSummary[] = [
        { sessionId: "s-unwrapped-literal", cwd: ws, title: "字面标签标题", updatedAt: "2026-12-04T16:00:03Z" },
        { sessionId: "s-attachment-close-only", cwd: ws, title: "附件闭合标签回退标题", updatedAt: "2026-12-04T16:00:02Z" },
        { sessionId: "s-attachment-close-body", cwd: ws, title: "附件闭合有正文标题", updatedAt: "2026-12-04T16:00:01Z" },
      ];
      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] } };
        },
        async loadReplay() {
          throw new Error("must not trigger loadReplay");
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
        readTranscriptFirstUserPreview(p) {
          return readTranscriptFirstUserPreview(p);
        },
      };
      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));

      const listed = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
      expect(listed.data.map((t) => ({ id: t.id, preview: t.preview }))).toEqual([
        { id: "s-unwrapped-literal", preview: "字面标签标题" },
        { id: "s-attachment-close-only", preview: "附件闭合标签回退标题" },
        { id: "s-attachment-close-body", preview: "附件闭合有正文标题" },
      ]);
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("extracts top-level USER_REQUEST after closed leading metadata blocks in preview and thread/list", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-leading-meta-"));
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });

      const singleLeadingMetaThenRequest = [
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T19:00:00+08:00.",
        "<USER_REQUEST>前置元数据里的示例不应被提取</USER_REQUEST>",
        "</ADDITIONAL_METADATA>",
        "<USER_REQUEST>",
        "前置闭合元数据之后的首条顶层真实请求",
        "</USER_REQUEST>",
      ].join("\n");

      const multiLeadingMetaWithQuote = [
        "<USER_SETTINGS_CHANGE>",
        "Model changed",
        "</USER_SETTINGS_CHANGE>",
        "<ADDITIONAL_METADATA>",
        "<USER_REQUEST>连续前置元数据里的示例</USER_REQUEST>",
        "</ADDITIONAL_METADATA>",
        "<USER_REQUEST>",
        "@[Quote] 连续前置元数据且带引用后的顶层正文",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "The user has mentioned some items in the form @[ITEM]. Here is extra information about the items that were mentioned by the user, in the order that they appear:",
        "",
        "@[Quote] is a [Text Block]:",
        "被引用的上下文，不应作为预览正文",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      const leadingMetaWithLiteralCloseBeforeRequest = [
        "<ADDITIONAL_METADATA>",
        "@[doc.md] is a [File]:",
        "字面量闭合示例：</ADDITIONAL_METADATA>",
        "<USER_REQUEST>附件内的伪请求示例</USER_REQUEST>",
        "</ADDITIONAL_METADATA>",
        "<USER_REQUEST>",
        "含字面闭合前置元数据后的真实顶层请求",
        "</USER_REQUEST>",
      ].join("\n");

      const metaOnlyWithLiteralCloseAndFakeRequest = [
        "<ADDITIONAL_METADATA>",
        "@[doc.md] is a [File]:",
        "字面量闭合示例：</ADDITIONAL_METADATA>",
        "<USER_REQUEST>纯元数据附件内的伪请求示例</USER_REQUEST>",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      const closedMetaFollowedByPlainText = [
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T19:00:00+08:00.",
        "</ADDITIONAL_METADATA>",
        "闭合元数据后不是顶层 USER_REQUEST 包装的普通文本",
      ].join("\n");

      const unclosedLeadingMetaWithRequest = [
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T19:00:00+08:00.",
        "<USER_REQUEST>",
        "未闭合前置元数据内部的请求示例",
        "</USER_REQUEST>",
      ].join("\n");

      expect(extractTranscriptUserPreviewText(singleLeadingMetaThenRequest)).toBe("");
      expect(extractTranscriptUserPreviewText(multiLeadingMetaWithQuote)).toBe("");
      expect(extractTranscriptUserPreviewText(leadingMetaWithLiteralCloseBeforeRequest)).toBe("");
      expect(extractTranscriptUserPreviewText(metaOnlyWithLiteralCloseAndFakeRequest)).toBe("");
      expect(extractTranscriptUserPreviewText(closedMetaFollowedByPlainText)).toBe("");
      expect(extractTranscriptUserPreviewText(unclosedLeadingMetaWithRequest)).toBe("");

      // 首条 USER_INPUT 是「闭合前置元数据 + 顶层 USER_REQUEST」，后面还有第二条 USER_INPUT → 必须取首条正文。
      const tLeadingMetaFirst = path.join(tmp, "s-leading-meta-first.jsonl");
      await writeFile(
        tLeadingMetaFirst,
        [
          JSON.stringify({ step_index: 0, type: "USER_INPUT", content: singleLeadingMetaThenRequest }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: "<USER_REQUEST>\n第二条用户提问\n</USER_REQUEST>" }),
        ].join("\n") + "\n",
        "utf8",
      );
      await utimes(tLeadingMetaFirst, new Date("2026-12-04T17:00:04Z"), new Date("2026-12-04T17:00:04Z"));

      // 连续多个闭合前置元数据 + 带 @[Quote] 顶层 USER_REQUEST + 第二条提问 → 取首条剥除引用后的正文。
      const tMultiLeadingMeta = path.join(tmp, "s-multi-leading-meta.jsonl");
      await writeFile(
        tMultiLeadingMeta,
        [
          JSON.stringify({ step_index: 0, type: "USER_INPUT", content: multiLeadingMetaWithQuote }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: "第二条不应被误取的正文" }),
        ].join("\n") + "\n",
        "utf8",
      );
      await utimes(tMultiLeadingMeta, new Date("2026-12-04T17:00:03Z"), new Date("2026-12-04T17:00:03Z"));

      // 未闭合前置元数据 + 第二条真实正文 → 保持现有行为，跳过首条未闭合元数据，取第二条。
      const tUnclosedThenSecond = path.join(tmp, "s-unclosed-leading-then-second.jsonl");
      await writeFile(
        tUnclosedThenSecond,
        [
          JSON.stringify({ step_index: 0, type: "USER_INPUT", content: unclosedLeadingMetaWithRequest }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: "<USER_REQUEST>\n未闭合首条后的第二条真实正文\n</USER_REQUEST>" }),
        ].join("\n") + "\n",
        "utf8",
      );
      await utimes(tUnclosedThenSecond, new Date("2026-12-04T17:00:02Z"), new Date("2026-12-04T17:00:02Z"));

      // 只有未闭合前置元数据 → 保持现有行为，返回 empty 并回退标题。
      const tUnclosedOnly = path.join(tmp, "s-unclosed-leading-only.jsonl");
      await writeFile(
        tUnclosedOnly,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: unclosedLeadingMetaWithRequest })}\n`,
        "utf8",
      );
      await utimes(tUnclosedOnly, new Date("2026-12-04T17:00:01Z"), new Date("2026-12-04T17:00:01Z"));

      expect(await readTranscriptFirstUserPreview(tLeadingMetaFirst)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tMultiLeadingMeta)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tUnclosedThenSecond)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tUnclosedOnly)).toEqual({ kind: "empty" });

      const transcriptPaths = new Map<string, string>([
        ["s-leading-meta-first", tLeadingMetaFirst],
        ["s-multi-leading-meta", tMultiLeadingMeta],
        ["s-unclosed-leading-then-second", tUnclosedThenSecond],
        ["s-unclosed-leading-only", tUnclosedOnly],
      ]);
      const summaries: AcpSessionSummary[] = [
        { sessionId: "s-leading-meta-first", cwd: ws, title: "首条闭合前置元数据标题", updatedAt: "2026-12-04T17:00:04Z" },
        { sessionId: "s-multi-leading-meta", cwd: ws, title: "连续前置元数据标题", updatedAt: "2026-12-04T17:00:03Z" },
        { sessionId: "s-unclosed-leading-then-second", cwd: ws, title: "未闭合首条有后续标题", updatedAt: "2026-12-04T17:00:02Z" },
        { sessionId: "s-unclosed-leading-only", cwd: ws, title: "未闭合前置元数据回退标题", updatedAt: "2026-12-04T17:00:01Z" },
      ];
      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] } };
        },
        async loadReplay() {
          throw new Error("must not trigger loadReplay");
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
        readTranscriptFirstUserPreview(p) {
          return readTranscriptFirstUserPreview(p);
        },
      };
      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));

      const listed = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
      expect(listed.data.map((t) => ({ id: t.id, preview: t.preview }))).toEqual([
        { id: "s-leading-meta-first", preview: "首条闭合前置元数据标题" },
        { id: "s-multi-leading-meta", preview: "连续前置元数据标题" },
        { id: "s-unclosed-leading-then-second", preview: "未闭合首条有后续标题" },
        { id: "s-unclosed-leading-only", preview: "未闭合前置元数据回退标题" },
      ]);
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("preserves literal metadata tags inside markdown code fences in unwrapped body while stripping trailing native metadata", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-code-fence-"));
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });

      const backtickBodyExpected = [
        "请帮我排查下面日志里的解析问题：",
        "```xml",
        "<ADDITIONAL_METADATA>",
        "示例字段：foo",
        "```",
        "为什么这里会被提前截断？",
      ].join("\n");
      const backtickWithTrailingMeta = [
        backtickBodyExpected,
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T19:30:00+08:00.",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      const tildeBodyExpected = [
        "请对比这个波浪线代码块：",
        "  ~~~~xml",
        "~~~",
        "```",
        "<ADDITIONAL_METADATA>",
        "波浪线围栏内部字面标签",
        "</ADDITIONAL_METADATA>",
        "  ~~~~",
        "围栏之后的真实问题文字在这里。",
      ].join("\n");
      const tildeWithTrailingMeta = [
        tildeBodyExpected,
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-04T19:31:00+08:00.",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      const settingsInFenceExpected = [
        "设置变更标签示例：",
        "```",
        "<USER_SETTINGS_CHANGE>",
        "Model changed",
        "```",
        "这段文字在围栏之后也要保留。",
      ].join("\n");
      const settingsInFenceWithTrailingMeta = [
        settingsInFenceExpected,
        "<USER_SETTINGS_CHANGE>",
        "Real trailing settings change",
        "</USER_SETTINGS_CHANGE>",
      ].join("\n");

      const unclosedFenceWithMetaTag = [
        "未闭合代码块示例：",
        "```",
        "<ADDITIONAL_METADATA>",
        "未闭合围栏中的内容不应被截断",
      ].join("\n");

      expect(extractTranscriptUserPreviewText(backtickWithTrailingMeta)).toBe("");
      expect(extractTranscriptUserPreviewText(tildeWithTrailingMeta)).toBe("");
      expect(extractTranscriptUserPreviewText(settingsInFenceWithTrailingMeta)).toBe("");
      expect(extractTranscriptUserPreviewText(unclosedFenceWithMetaTag)).toBe("");

      const tBacktick = path.join(tmp, "s-fence-backtick.jsonl");
      await writeFile(
        tBacktick,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: backtickWithTrailingMeta })}\n`,
        "utf8",
      );
      await utimes(tBacktick, new Date("2026-12-04T18:00:03Z"), new Date("2026-12-04T18:00:03Z"));

      const tTilde = path.join(tmp, "s-fence-tilde.jsonl");
      await writeFile(
        tTilde,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: tildeWithTrailingMeta })}\n`,
        "utf8",
      );
      await utimes(tTilde, new Date("2026-12-04T18:00:02Z"), new Date("2026-12-04T18:00:02Z"));

      const tUnclosedFence = path.join(tmp, "s-fence-unclosed.jsonl");
      await writeFile(
        tUnclosedFence,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: unclosedFenceWithMetaTag })}\n`,
        "utf8",
      );
      await utimes(tUnclosedFence, new Date("2026-12-04T18:00:01Z"), new Date("2026-12-04T18:00:01Z"));

      const transcriptPaths = new Map<string, string>([
        ["s-fence-backtick", tBacktick],
        ["s-fence-tilde", tTilde],
        ["s-fence-unclosed", tUnclosedFence],
      ]);
      const summaries: AcpSessionSummary[] = [
        { sessionId: "s-fence-backtick", cwd: ws, title: "反引号围栏标题", updatedAt: "2026-12-04T18:00:03Z" },
        { sessionId: "s-fence-tilde", cwd: ws, title: "波浪线围栏标题", updatedAt: "2026-12-04T18:00:02Z" },
        { sessionId: "s-fence-unclosed", cwd: ws, title: "未闭合围栏标题", updatedAt: "2026-12-04T18:00:01Z" },
      ];
      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] } };
        },
        async loadReplay() {
          throw new Error("must not trigger loadReplay");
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
        readTranscriptFirstUserPreview(p) {
          return readTranscriptFirstUserPreview(p);
        },
      };
      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));

      const listed = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
      const byId = new Map(listed.data.map((t) => [t.id, t.preview]));

      expect(byId.get("s-fence-backtick")).toBe("反引号围栏标题");
      expect(byId.get("s-fence-tilde")).toBe("波浪线围栏标题");
      expect(byId.get("s-fence-unclosed")).toBe("未闭合围栏标题");
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("round 6 narrowed parser: falls back to title on sol r5 regressions and ambiguous structures while keeping clean cases", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-round6-narrowed-"));
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });

      // sol r5 复现 1：纯元数据记录附件里带前后均有元数据块的完整 <USER_REQUEST> 示例 → 必须返回空串回退标题。
      const solR5NestedAttachmentSample = [
        "<ADDITIONAL_METADATA>",
        "@[doc.md] is a [file]:",
        "<ADDITIONAL_METADATA>",
        "x",
        "</ADDITIONAL_METADATA>",
        "<USER_REQUEST>",
        "附件里的完整示例",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "y",
        "</ADDITIONAL_METADATA>",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      // sol r5 复现 2：无包装正文里四空格缩进的字面 ```xml 行 + 真实尾部 <ADDITIONAL_METADATA> → 必须返回空串回退标题。
      const solR5IndentedFenceWithTrailingMeta = [
        "真实正文",
        "    ```xml",
        "    code",
        "",
        "<ADDITIONAL_METADATA>",
        "native injected",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      expect(extractTranscriptUserPreviewText(solR5NestedAttachmentSample)).toBe("");
      expect(extractTranscriptUserPreviewText(solR5IndentedFenceWithTrailingMeta)).toBe("");

      // 干净用例：规则 A（单包装 + 可选单个或多个相邻干净尾部元数据块）与规则 B（纯普通话）。
      const cleanWrappedWithMeta =
        "<USER_REQUEST>\n帮我修 bug\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: x\n</ADDITIONAL_METADATA>";
      const cleanWrappedWithSettings =
        "  \n<USER_REQUEST>\n帮我切模型\n</USER_REQUEST>\n<USER_SETTINGS_CHANGE>\nModel changed\n</USER_SETTINGS_CHANGE>\n";
      const cleanWrappedWithMultiTrailingMeta = [
        "<USER_REQUEST>",
        "正文",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "time",
        "</ADDITIONAL_METADATA>",
        "<USER_SETTINGS_CHANGE>",
        "model",
        "</USER_SETTINGS_CHANGE>",
      ].join("\n");
      const cleanPlainText = "就是一句普通的话";
      const cleanPlainInlineCode = "帮我看下 `foo` 和 <div> 的渲染";

      expect(extractTranscriptUserPreviewText(cleanWrappedWithMeta)).toBe("帮我修 bug");
      expect(extractTranscriptUserPreviewText(cleanWrappedWithSettings)).toBe("帮我切模型");
      expect(extractTranscriptUserPreviewText(cleanWrappedWithMultiTrailingMeta)).toBe("正文");
      expect(extractTranscriptUserPreviewText(cleanPlainText)).toBe("就是一句普通的话");
      expect(extractTranscriptUserPreviewText(cleanPlainInlineCode)).toBe(cleanPlainInlineCode);

      // 其他歧义结构：嵌套尾部元数据块、嵌套开标签、闭合后多余文本、尾部未闭合、自定义 Text Block、无标签缩进/波浪线围栏行。
      const nestedTrailingMeta = [
        "<USER_REQUEST>",
        "正文",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "<USER_SETTINGS_CHANGE>",
        "model",
        "</USER_SETTINGS_CHANGE>",
        "</ADDITIONAL_METADATA>",
      ].join("\n");
      const nestedOpenUserRequest = "<USER_REQUEST>\n外层\n<USER_REQUEST>\n内层\n</USER_REQUEST>";
      const trailingPlainAfterClose = "<USER_REQUEST>\n正文\n</USER_REQUEST>\n多余尾随文本";
      const unclosedTrailingMeta = "<USER_REQUEST>\n正文\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\n未闭合";
      const customTextBlockQuote = [
        "<USER_REQUEST>",
        "@[Snippet]",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "@[Snippet] is a [Text Block]:",
        "自定义标签的引用正文",
        "</ADDITIONAL_METADATA>",
      ].join("\n");
      const plainWithIndentedBacktickFence = "普通正文\n    ```ts\n    const x = 1;\n    ```";
      const plainWithTildeFence = "普通正文\n\t~~~sh\necho hi\n~~~";

      expect(extractTranscriptUserPreviewText(nestedTrailingMeta)).toBe("");
      expect(extractTranscriptUserPreviewText(nestedOpenUserRequest)).toBe("");
      expect(extractTranscriptUserPreviewText(trailingPlainAfterClose)).toBe("");
      expect(extractTranscriptUserPreviewText(unclosedTrailingMeta)).toBe("");
      expect(extractTranscriptUserPreviewText(customTextBlockQuote)).toBe("");
      expect(extractTranscriptUserPreviewText(plainWithIndentedBacktickFence)).toBe("");
      expect(extractTranscriptUserPreviewText(plainWithTildeFence)).toBe("");

      // 读取器只看最早一条 USER_INPUT：跳过非 USER_INPUT（如 CHECKPOINT），
      // 遇到首条 USER_INPUT 即停止——content 缺失/非字符串或歧义结构一律返回 empty 回退标题，不继续向后扫描。
      const tSolR5Case1 = path.join(tmp, "s-solr5-1.jsonl");
      await writeFile(
        tSolR5Case1,
        [
          JSON.stringify({ step_index: 0, type: "CHECKPOINT", status: "DONE" }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: solR5NestedAttachmentSample }),
          JSON.stringify({ step_index: 2, type: "USER_INPUT", content: "<USER_REQUEST>\n第二条不应被误取\n</USER_REQUEST>" }),
        ].join("\n") + "\n",
        "utf8",
      );
      await utimes(tSolR5Case1, new Date("2026-12-04T19:00:05Z"), new Date("2026-12-04T19:00:05Z"));

      const tSolR5Case2 = path.join(tmp, "s-solr5-2.jsonl");
      await writeFile(
        tSolR5Case2,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: solR5IndentedFenceWithTrailingMeta })}\n`,
        "utf8",
      );
      await utimes(tSolR5Case2, new Date("2026-12-04T19:00:04Z"), new Date("2026-12-04T19:00:04Z"));

      const tCleanWrapped = path.join(tmp, "s-clean-wrapped.jsonl");
      await writeFile(
        tCleanWrapped,
        [
          JSON.stringify({ step_index: 0, type: "CHECKPOINT", status: "DONE" }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT" }),
          JSON.stringify({ step_index: 2, type: "USER_INPUT", content: cleanWrappedWithMeta }),
        ].join("\n") + "\n",
        "utf8",
      );
      await utimes(tCleanWrapped, new Date("2026-12-04T19:00:03Z"), new Date("2026-12-04T19:00:03Z"));

      const tCleanPlain = path.join(tmp, "s-clean-plain.jsonl");
      await writeFile(
        tCleanPlain,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: cleanPlainText })}\n`,
        "utf8",
      );
      await utimes(tCleanPlain, new Date("2026-12-04T19:00:02Z"), new Date("2026-12-04T19:00:02Z"));

      expect(await readTranscriptFirstUserPreview(tSolR5Case1)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tSolR5Case2)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tCleanWrapped)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tCleanPlain)).toEqual({
        kind: "found",
        preview: "就是一句普通的话",
      });

      const transcriptPaths = new Map<string, string>([
        ["s-solr5-1", tSolR5Case1],
        ["s-solr5-2", tSolR5Case2],
        ["s-clean-wrapped", tCleanWrapped],
        ["s-clean-plain", tCleanPlain],
      ]);
      const summaries: AcpSessionSummary[] = [
        { sessionId: "s-solr5-1", cwd: ws, title: "附件嵌套示例回退标题", updatedAt: "2026-12-04T19:00:05Z" },
        { sessionId: "s-solr5-2", cwd: ws, title: "缩进围栏回退标题", updatedAt: "2026-12-04T19:00:04Z" },
        { sessionId: "s-clean-wrapped", cwd: ws, title: "干净包装标题", updatedAt: "2026-12-04T19:00:03Z" },
        { sessionId: "s-clean-plain", cwd: ws, title: "干净普通话标题", updatedAt: "2026-12-04T19:00:02Z" },
      ];
      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] } };
        },
        async loadReplay() {
          throw new Error("must not trigger loadReplay");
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
        readTranscriptFirstUserPreview(p) {
          return readTranscriptFirstUserPreview(p);
        },
      };
      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));

      const listed = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
      expect(listed.data.map((t) => ({ id: t.id, preview: t.preview }))).toEqual([
        { id: "s-solr5-1", preview: "附件嵌套示例回退标题" },
        { id: "s-solr5-2", preview: "缩进围栏回退标题" },
        { id: "s-clean-wrapped", preview: "干净包装标题" },
        { id: "s-clean-plain", preview: "就是一句普通的话" },
      ]);
      expect((await handlers.read({ threadId: "s-solr5-1" })).thread.preview).toBe("附件嵌套示例回退标题");
      expect((await handlers.read({ threadId: "s-solr5-2" })).thread.preview).toBe("缩进围栏回退标题");
      expect((await handlers.read({ threadId: "s-clean-wrapped" })).thread.preview).toBe("干净包装标题");
      expect((await handlers.read({ threadId: "s-clean-plain" })).thread.preview).toBe("就是一句普通的话");
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("round 7 fixes: wrapped body ambiguity, stop on non-string first USER_INPUT, and unified searchPreview scope", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1242-round7-"));
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });

      // 1) 结构 A（<USER_REQUEST>...</USER_REQUEST>）正文内含保留标签、代码围栏行（含缩进/未闭合）或 @[Quote] 均回退标题。
      const wrappedNestedMeta = [
        "<USER_REQUEST>",
        "正文开头",
        "<ADDITIONAL_METADATA>",
        "注入的元数据文本",
        "</ADDITIONAL_METADATA>",
        "</USER_REQUEST>",
      ].join("\n");
      const wrappedNestedSettings = "<USER_REQUEST>\n正文\n<user_settings_change>\nmodel\n</user_settings_change>\n</USER_REQUEST>";
      const wrappedNestedCloseOnly = "<USER_REQUEST>\n正文\n</ADDITIONAL_METADATA>\n</USER_REQUEST>";
      const wrappedIndentedUnclosedFence = [
        "<USER_REQUEST>",
        "正文开头",
        "    ```xml",
        "    <tag/>",
        "</USER_REQUEST>",
      ].join("\n");
      const wrappedClosedBacktickFence = "<USER_REQUEST>\n正文\n```ts\nconst a = 1;\n```\n</USER_REQUEST>";
      const wrappedIndentedTildeFence = "<USER_REQUEST>\n正文\n\t~~~sh\necho hi\n</USER_REQUEST>";
      const wrappedQuotePlaceholder = "<USER_REQUEST>\n@[Quote] 帮我看这段\n</USER_REQUEST>";
      const cleanWrapped =
        "<USER_REQUEST>\n帮我修 `foo` 的 bug\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: x\n</ADDITIONAL_METADATA>";

      expect(extractTranscriptUserPreviewText(wrappedNestedMeta)).toBe("");
      expect(extractTranscriptUserPreviewText(wrappedNestedSettings)).toBe("");
      expect(extractTranscriptUserPreviewText(wrappedNestedCloseOnly)).toBe("");
      expect(extractTranscriptUserPreviewText(wrappedIndentedUnclosedFence)).toBe("");
      expect(extractTranscriptUserPreviewText(wrappedClosedBacktickFence)).toBe("");
      expect(extractTranscriptUserPreviewText(wrappedIndentedTildeFence)).toBe("");
      expect(extractTranscriptUserPreviewText(wrappedQuotePlaceholder)).toBe("");
      expect(extractTranscriptUserPreviewText(cleanWrapped)).toBe("帮我修 `foo` 的 bug");

      // 2) 首条 USER_INPUT 的 content 缺失或非字符串（null / object / number）立即返回 empty，不再向后取后续轮次；
      //    非 USER_INPUT 步骤（如 CHECKPOINT / PLANNER_RESPONSE）照常跳过。
      const tNestedMeta = path.join(tmp, "s-wrapped-nested-meta.jsonl");
      await writeFile(
        tNestedMeta,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: wrappedNestedMeta })}\n`,
        "utf8",
      );
      const tIndentedFence = path.join(tmp, "s-wrapped-fence.jsonl");
      await writeFile(
        tIndentedFence,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: wrappedIndentedUnclosedFence })}\n`,
        "utf8",
      );
      const tNullContent = path.join(tmp, "s-null-content.jsonl");
      await writeFile(
        tNullContent,
        [
          JSON.stringify({ step_index: 0, type: "CHECKPOINT", status: "DONE" }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: null }),
          JSON.stringify({ step_index: 2, type: "USER_INPUT", content: cleanWrapped }),
        ].join("\n") + "\n",
        "utf8",
      );
      const tObjectContent = path.join(tmp, "s-object-content.jsonl");
      await writeFile(
        tObjectContent,
        [
          JSON.stringify({ step_index: 0, type: "USER_INPUT", content: { text: "obj" } }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: "第二条不应被误取" }),
        ].join("\n") + "\n",
        "utf8",
      );
      const tNumberContent = path.join(tmp, "s-number-content.jsonl");
      await writeFile(
        tNumberContent,
        [
          JSON.stringify({ step_index: 0, type: "USER_INPUT", content: 42 }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: "第二条不应被误取" }),
        ].join("\n") + "\n",
        "utf8",
      );
      const tSkipNonUser = path.join(tmp, "s-skip-non-user.jsonl");
      await writeFile(
        tSkipNonUser,
        [
          JSON.stringify({ step_index: 0, type: "CHECKPOINT", status: "DONE" }),
          JSON.stringify({ step_index: 1, type: "PLANNER_RESPONSE", content: "system" }),
          JSON.stringify({ step_index: 2, type: "USER_INPUT", content: cleanWrapped }),
        ].join("\n") + "\n",
        "utf8",
      );

      expect(await readTranscriptFirstUserPreview(tNestedMeta)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tIndentedFence)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tNullContent)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tObjectContent)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tNumberContent)).toEqual({ kind: "empty" });
      expect(await readTranscriptFirstUserPreview(tSkipNonUser)).toEqual({
        kind: "found",
        preview: "帮我修 `foo` 的 bug",
      });

      // 3) 跨范围搜索字段统一：
      //    - 仅出现在原生首条正文中的词：全局与指定目录搜索都不命中（且不为此读取 transcript）；
      //    - 出现在标题或 overlay preview 中的词：两者都命中；
      //    - thread/list 返回 searchPreview（值为补充原生正文前的 record.preview，含空串），thread/read 不带该内部字段。
      const tNativeOnly = path.join(tmp, "s-native-only.jsonl");
      await writeFile(
        tNativeOnly,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n仅原生首条正文词 UNIQUE_NATIVE_TOKEN\n</USER_REQUEST>" })}\n`,
        "utf8",
      );
      const tEmptyBaseNative = path.join(tmp, "s-empty-base-native.jsonl");
      await writeFile(
        tEmptyBaseNative,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n空基线原生词 EMPTY_BASE_NATIVE_TOKEN\n</USER_REQUEST>" })}\n`,
        "utf8",
      );
      const tTitleMatch = path.join(tmp, "s-title-match.jsonl");
      await writeFile(
        tTitleMatch,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n标题命中会话的原生正文\n</USER_REQUEST>" })}\n`,
        "utf8",
      );
      const tOverlayMatch = path.join(tmp, "s-overlay-match.jsonl");
      await writeFile(
        tOverlayMatch,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n覆盖预览会话的原生正文\n</USER_REQUEST>" })}\n`,
        "utf8",
      );

      const transcriptPaths = new Map<string, string>([
        ["s-wrapped-nested-meta", tNestedMeta],
        ["s-wrapped-fence", tIndentedFence],
        ["s-null-content", tNullContent],
        ["s-skip-non-user", tSkipNonUser],
        ["s-native-only", tNativeOnly],
        ["s-empty-base-native", tEmptyBaseNative],
        ["s-title-match", tTitleMatch],
        ["s-overlay-match", tOverlayMatch],
      ]);
      const summaries: AcpSessionSummary[] = [
        { sessionId: "s-wrapped-nested-meta", cwd: ws, title: "包装嵌套元数据回退标题", updatedAt: "2026-12-04T20:00:08Z" },
        { sessionId: "s-wrapped-fence", cwd: ws, title: "包装缩进围栏回退标题", updatedAt: "2026-12-04T20:00:07Z" },
        { sessionId: "s-null-content", cwd: ws, title: "首条非字符串回退标题", updatedAt: "2026-12-04T20:00:06Z" },
        { sessionId: "s-skip-non-user", cwd: ws, title: "跳过非用户步骤标题", updatedAt: "2026-12-04T20:00:05Z" },
        { sessionId: "s-native-only", cwd: ws, title: "原生正文会话标题", updatedAt: "2026-12-04T20:00:04Z" },
        { sessionId: "s-empty-base-native", cwd: ws, title: "", updatedAt: "2026-12-04T20:00:03Z" },
        { sessionId: "s-title-match", cwd: ws, title: "标题命中词 MATCH_TITLE_TOKEN", updatedAt: "2026-12-04T20:00:02Z" },
        { sessionId: "s-overlay-match", cwd: ws, title: "普通标题", updatedAt: "2026-12-04T20:00:01Z" },
      ];
      let readPreviewCalls = 0;
      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] } };
        },
        async loadReplay() {
          throw new Error("must not trigger loadReplay");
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
        readTranscriptFirstUserPreview(p) {
          readPreviewCalls += 1;
          return readTranscriptFirstUserPreview(p);
        },
      };

      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      await overlay.recordSession("s-overlay-match", { preview: "覆盖预览命中词 MATCH_OVERLAY_TOKEN" });

      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));

      // 先验证搜索原生正文独有词时不命中，且不触发 transcript 读取。
      const scopedNativeSearch = await handlers.list({ cwd: ws, searchTerm: "UNIQUE_NATIVE_TOKEN", limit: 20 });
      const globalNativeSearch = await handlers.list({ searchTerm: "UNIQUE_NATIVE_TOKEN", limit: 20 });
      const scopedEmptyBaseSearch = await handlers.list({ cwd: ws, searchTerm: "EMPTY_BASE_NATIVE_TOKEN", limit: 20 });
      expect(scopedNativeSearch.data).toEqual([]);
      expect(globalNativeSearch.data).toEqual([]);
      expect(scopedEmptyBaseSearch.data).toEqual([]);
      expect(readPreviewCalls).toBe(0);

      // 标题词与 overlay preview 词在指定目录与全局搜索下均命中。
      const scopedTitleSearch = await handlers.list({ cwd: ws, searchTerm: "MATCH_TITLE_TOKEN", limit: 20 });
      const globalTitleSearch = await handlers.list({ searchTerm: "MATCH_TITLE_TOKEN", limit: 20 });
      expect(scopedTitleSearch.data.map((t) => t.id)).toEqual(["s-title-match"]);
      expect(globalTitleSearch.data.map((t) => t.id)).toEqual(["s-title-match"]);

      const scopedOverlaySearch = await handlers.list({ cwd: ws, searchTerm: "MATCH_OVERLAY_TOKEN", limit: 20 });
      const globalOverlaySearch = await handlers.list({ searchTerm: "MATCH_OVERLAY_TOKEN", limit: 20 });
      expect(scopedOverlaySearch.data.map((t) => t.id)).toEqual(["s-overlay-match"]);
      expect(globalOverlaySearch.data.map((t) => t.id)).toEqual(["s-overlay-match"]);

      // 全量列表返回 preview 与 searchPreview（补充原生正文之前的值），供 Go 网关全局搜索对齐。
      const listed = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 20 });
      const byId = new Map(listed.data.map((t) => [t.id, t]));
      expect(byId.get("s-wrapped-nested-meta")?.preview).toBe("包装嵌套元数据回退标题");
      expect(byId.get("s-wrapped-fence")?.preview).toBe("包装缩进围栏回退标题");
      expect(byId.get("s-null-content")?.preview).toBe("首条非字符串回退标题");
      expect(byId.get("s-skip-non-user")?.preview).toBe("帮我修 `foo` 的 bug");
      expect(byId.get("s-native-only")?.preview).toBe("仅原生首条正文词 UNIQUE_NATIVE_TOKEN");
      expect(byId.get("s-native-only")?.searchPreview).toBe("原生正文会话标题");
      expect(byId.get("s-empty-base-native")?.preview).toBe("空基线原生词 EMPTY_BASE_NATIVE_TOKEN");
      expect(byId.get("s-empty-base-native")?.searchPreview).toBe("");
      expect(byId.get("s-title-match")?.preview).toBe("标题命中会话的原生正文");
      expect(byId.get("s-title-match")?.searchPreview).toBe("标题命中词 MATCH_TITLE_TOKEN");
      expect(byId.get("s-overlay-match")?.preview).toBe("覆盖预览命中词 MATCH_OVERLAY_TOKEN");
      expect(byId.get("s-overlay-match")?.searchPreview).toBe("覆盖预览命中词 MATCH_OVERLAY_TOKEN");

      // thread/read 不附加内部字段 searchPreview。
      const readNative = await handlers.read({ threadId: "s-native-only" });
      expect(readNative.thread.preview).toBe("仅原生首条正文词 UNIQUE_NATIVE_TOKEN");
      expect("searchPreview" in readNative.thread).toBe(false);
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });

  test("gh-1576: extracts preview when USER_REQUEST is followed by multiple clean trailing metadata blocks", async () => {
    const tmp = await mkdtemp(path.join(os.tmpdir(), "agy-1576-multi-tail-"));
    try {
      const ws = path.join(tmp, "ws");
      await mkdir(ws, { recursive: true });

      const metaThenSettings = [
        "<USER_REQUEST>",
        "请排查列表副标题缺失原因",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "The current local time is: 2026-12-21T00:44:36+08:00.",
        "</ADDITIONAL_METADATA>",
        "<USER_SETTINGS_CHANGE>",
        "The user changed setting `Model Selection` from None to Default.",
        "</USER_SETTINGS_CHANGE>",
      ].join("\n");
      const settingsThenMetaWithPlan = [
        "<USER_REQUEST>",
        "按计划推进迁移步骤",
        "</USER_REQUEST>",
        "<USER_SETTINGS_CHANGE>",
        "Model changed",
        "</USER_SETTINGS_CHANGE>",
        "<ADDITIONAL_METADATA>",
        "<PLAN>step 1</PLAN>",
        "The current local time is: 2026-12-21T00:44:36+08:00.",
        "</ADDITIONAL_METADATA>",
      ].join("\n");
      const mixedCaseMultiTail = [
        "<user_request>",
        "混合大小写尾部块",
        "</User_Request>",
        "<Additional_Metadata>",
        "local time",
        "</additional_metadata>",
        "<user_settings_change>",
        "setting changed",
        "</USER_SETTINGS_CHANGE>",
      ].join("\n");

      expect(extractTranscriptUserPreviewText(metaThenSettings)).toBe("请排查列表副标题缺失原因");
      expect(extractTranscriptUserPreviewText(settingsThenMetaWithPlan)).toBe("按计划推进迁移步骤");
      expect(extractTranscriptUserPreviewText(mixedCaseMultiTail)).toBe("混合大小写尾部块");

      // 反例：块间自由文本、第二块未闭合、多余闭合标签、跨块/同名嵌套、第二个元数据块含 Text Block 引用。
      const strayTextBetweenBlocks = [
        "<USER_REQUEST>",
        "正文",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "time",
        "</ADDITIONAL_METADATA>",
        "块间多余文本",
        "<USER_SETTINGS_CHANGE>",
        "model",
        "</USER_SETTINGS_CHANGE>",
      ].join("\n");
      const secondBlockUnclosed = [
        "<USER_REQUEST>",
        "正文",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "time",
        "</ADDITIONAL_METADATA>",
        "<USER_SETTINGS_CHANGE>",
        "model",
      ].join("\n");
      const strayTrailingCloseTag = [
        "<USER_REQUEST>",
        "正文",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "time",
        "</ADDITIONAL_METADATA>",
        "</USER_SETTINGS_CHANGE>",
      ].join("\n");
      const nestedSameTagTail = [
        "<USER_REQUEST>",
        "正文",
        "</USER_REQUEST>",
        "<ADDITIONAL_METADATA>",
        "outer",
        "<ADDITIONAL_METADATA>",
        "inner",
        "</ADDITIONAL_METADATA>",
        "</ADDITIONAL_METADATA>",
      ].join("\n");
      const secondMetaHasTextBlock = [
        "<USER_REQUEST>",
        "正文",
        "</USER_REQUEST>",
        "<USER_SETTINGS_CHANGE>",
        "model",
        "</USER_SETTINGS_CHANGE>",
        "<ADDITIONAL_METADATA>",
        "@[Snippet] is a [Text Block]:",
        "引用内容",
        "</ADDITIONAL_METADATA>",
      ].join("\n");

      expect(extractTranscriptUserPreviewText(strayTextBetweenBlocks)).toBe("");
      expect(extractTranscriptUserPreviewText(secondBlockUnclosed)).toBe("");
      expect(extractTranscriptUserPreviewText(strayTrailingCloseTag)).toBe("");
      expect(extractTranscriptUserPreviewText(nestedSameTagTail)).toBe("");
      expect(extractTranscriptUserPreviewText(secondMetaHasTextBlock)).toBe("");

      const tValid = path.join(tmp, "s-multi-valid.jsonl");
      const tMalformed = path.join(tmp, "s-multi-malformed.jsonl");
      await writeFile(
        tValid,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: metaThenSettings })}\n`,
        "utf8",
      );
      await writeFile(
        tMalformed,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: strayTextBetweenBlocks })}\n`,
        "utf8",
      );
      await utimes(tValid, new Date("2026-12-21T00:00:02Z"), new Date("2026-12-21T00:00:02Z"));
      await utimes(tMalformed, new Date("2026-12-21T00:00:01Z"), new Date("2026-12-21T00:00:01Z"));

      expect(await readTranscriptFirstUserPreview(tValid)).toEqual({
        kind: "found",
        preview: "请排查列表副标题缺失原因",
      });
      expect(await readTranscriptFirstUserPreview(tMalformed)).toEqual({ kind: "empty" });

      const transcriptPaths = new Map<string, string>([
        ["s-multi-valid", tValid],
        ["s-multi-malformed", tMalformed],
      ]);
      const summaries: AcpSessionSummary[] = [
        { sessionId: "s-multi-valid", cwd: ws, title: "多尾部块会话标题", updatedAt: "2026-12-21T00:00:02Z" },
        { sessionId: "s-multi-malformed", cwd: ws, title: "畸形尾部块回退标题", updatedAt: "2026-12-21T00:00:01Z" },
      ];
      const backend: AgySessionBackend = {
        async listSummaries() {
          return { summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["other"] } };
        },
        async loadReplay() {
          throw new Error("must not trigger loadReplay");
        },
        async resolveSessionOrigin() {
          return "other";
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
        readTranscriptFirstUserPreview(p) {
          return readTranscriptFirstUserPreview(p);
        },
      };
      const overlay = new AgyOverlay(path.join(tmp, "overlay.json"));
      const catalog = new AgyCatalog({ backend, git: new GitRepoIndex(), overlay }, 0);
      const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));

      const listed = await handlers.list({ sortKey: "updated_at", sortDirection: "desc", limit: 10 });
      expect(listed.data.map((t) => ({ id: t.id, preview: t.preview }))).toEqual([
        { id: "s-multi-valid", preview: "请排查列表副标题缺失原因" },
        { id: "s-multi-malformed", preview: "畸形尾部块回退标题" },
      ]);
      expect((await handlers.read({ threadId: "s-multi-valid" })).thread.preview).toBe("请排查列表副标题缺失原因");
    } finally {
      await rm(tmp, { recursive: true, force: true });
    }
  });
});
