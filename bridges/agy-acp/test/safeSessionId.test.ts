import { describe, expect, test } from "bun:test";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { conversationDbPath, isSafeSessionId, resolveAgyDataPaths } from "../src/agy/env.ts";
import { resolveTranscriptPath, snapshotTranscriptStateDetailed } from "../src/agy/transcript.ts";

describe("SAFE_SESSION_ID dot-segment guard", () => {
  test("rejects '.' and '..' while keeping normal ids valid", () => {
    expect(isSafeSessionId(".")).toBe(false);
    expect(isSafeSessionId("..")).toBe(false);
    expect(isSafeSessionId("")).toBe(false);
    expect(isSafeSessionId("../escape")).toBe(false);
    expect(isSafeSessionId("session.v1_2-abc")).toBe(true);
    expect(isSafeSessionId("...three-dots")).toBe(true);
  });

  test("conversationDbPath refuses '.' and '..'", () => {
    const env = { HOME: "/tmp/mimi-safe-id-home" } as NodeJS.ProcessEnv;
    expect(conversationDbPath(".", env)).toBeUndefined();
    expect(conversationDbPath("..", env)).toBeUndefined();
    expect(conversationDbPath("valid-session-1", env)).toBeDefined();
  });

  test("transcript lookup refuses '.' and '..' without traversing out of brain dir", async () => {
    const home = mkdtempSync(path.join(tmpdir(), "mimi-safe-session-id-"));
    try {
      const env = { HOME: home } as NodeJS.ProcessEnv;
      const { appDataRoot, otherAppDataRoot } = resolveAgyDataPaths(env);
      // 同时在 `<root>/.system_generated/logs`（对应 `..` 越界）和 `<root>/brain/.system_generated/logs`（对应 `.` 命中）
      // 放置真实可读的 transcript.jsonl，确保修复前这两个路径确实会被解析并读取。
      for (const root of [appDataRoot, otherAppDataRoot]) {
        for (const decoyLogs of [
          path.join(root, ".system_generated", "logs"),
          path.join(root, "brain", ".system_generated", "logs"),
        ]) {
          mkdirSync(decoyLogs, { recursive: true });
          writeFileSync(
            path.join(decoyLogs, "transcript.jsonl"),
            `${JSON.stringify({ type: "USER_INPUT", content: "should not be read" })}\n`,
          );
        }
      }

      for (const origin of ["cli", "other"] as const) {
        expect(await resolveTranscriptPath(".", origin, env)).toBeUndefined();
        expect(await resolveTranscriptPath("..", origin, env)).toBeUndefined();

        const dotResult = await snapshotTranscriptStateDetailed(".", origin, env);
        expect(dotResult.kind).toBe("error");
        if (dotResult.kind === "error") {
          expect(dotResult.reason).toBe("invalid_session_id");
        }

        const dotDotResult = await snapshotTranscriptStateDetailed("..", origin, env);
        expect(dotDotResult.kind).toBe("error");
        if (dotDotResult.kind === "error") {
          expect(dotDotResult.reason).toBe("invalid_session_id");
        }
      }
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });
});
