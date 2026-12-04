import { describe, expect, test } from "bun:test";
import { mkdir, mkdtemp, rm, stat, utimes, writeFile } from "node:fs/promises";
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
import { readTranscriptFirstUserPreview } from "../src/agy/transcript.ts";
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
      expect(await readTranscriptFirstUserPreview(normalPath)).toBe("帮我排查 iPad 工作区 Antigravity 预览缺失问题");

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
      expect(await readTranscriptFirstUserPreview(chunkBoundaryPath, { chunkBytes: 17, maxBytes: 4096 })).toBe(
        chinesePrompt,
      );

      // 3) 超长首条消息按 PROMPT_PREVIEW_MAX_CHARS 截断，且不劈断代理对。
      const longPath = path.join(tmp, "long.jsonl");
      const longText = `${"a".repeat(PROMPT_PREVIEW_MAX_CHARS - 1)}😀tail`;
      await writeFile(
        longPath,
        `${JSON.stringify({ step_index: 0, type: "USER_INPUT", content: longText })}\n`,
        "utf8",
      );
      const truncated = await readTranscriptFirstUserPreview(longPath);
      expect(truncated).toBe("a".repeat(PROMPT_PREVIEW_MAX_CHARS - 1));

      // 4) 超出有界头部字节上限时停止读取并返回 null（不读整个文件）。
      const beyondLimitPath = path.join(tmp, "beyond-limit.jsonl");
      await writeFile(
        beyondLimitPath,
        [
          JSON.stringify({ step_index: 0, type: "SYSTEM_MESSAGE", content: "n".repeat(4096) }),
          JSON.stringify({ step_index: 1, type: "USER_INPUT", content: "<USER_REQUEST>\ntoo far\n</USER_REQUEST>" }),
        ].join("\n") + "\n",
        "utf8",
      );
      expect(await readTranscriptFirstUserPreview(beyondLimitPath, { maxBytes: 512, chunkBytes: 128 })).toBeNull();

      // 5) 损坏内容、缺失文件、目录均静默返回 null。
      const corruptPath = path.join(tmp, "corrupt.jsonl");
      await writeFile(corruptPath, "{not-valid-json\n[1,2,3]\n{\"type\":\"PLANNER_RESPONSE\"}\n", "utf8");
      expect(await readTranscriptFirstUserPreview(corruptPath)).toBeNull();
      expect(await readTranscriptFirstUserPreview(path.join(tmp, "does-not-exist.jsonl"))).toBeNull();
      expect(await readTranscriptFirstUserPreview(tmp)).toBeNull();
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
});
