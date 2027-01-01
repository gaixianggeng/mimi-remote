import { expect, test } from "bun:test";
import { appendFile, mkdir, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import { TranscriptPollCache, snapshotTranscriptStateDetailed } from "../src/agy/transcript.ts";
import { routerFixture } from "./support/router-fixture.ts";

async function logFor(home: string, session: string): Promise<string> {
  const dir = path.join(home, ".gemini", "antigravity-cli", "brain", session, ".system_generated", "logs");
  await mkdir(dir, { recursive: true });
  return path.join(dir, "transcript_full.jsonl");
}

function input(content: string, step_index: number, media?: { uri: string }[]) {
  return JSON.stringify({ type: "USER_INPUT", content, step_index, status: "DONE", media }) + "\n";
}

function answer(step_index: number) {
  return JSON.stringify({ type: "PLANNER_RESPONSE", content: "ok", step_index, status: "DONE" }) + "\n";
}

test("ordinary polls reuse an identical snapshot, strongly read before approval and verify the full append prefix", async () => {
  const f = await routerFixture();
  try {
    const file = await logFor(f.home, "sample");
    const cache = new TranscriptPollCache();
    const snapshot = (poll = true) => snapshotTranscriptStateDetailed("sample", "cli", { HOME: f.home }, poll ? cache : undefined);
    await writeFile(file, input("one", 0) + answer(1));
    const first = await snapshot();
    if (first.kind !== "present") throw new Error("expected fixture");
    const cached = await snapshot();
    const strong = await snapshot(false);
    if (cached.kind !== "present" || strong.kind !== "present") throw new Error("missing fixture");
    expect(cached.snapshot).toBe(first.snapshot);
    expect(strong.snapshot).not.toBe(first.snapshot);
    await appendFile(file, input("two", 2));
    expect(await snapshot()).toMatchObject({ snapshot: {
      userInputs: ["one", "two"], userInputStepIndices: [0, 2], stepCount: 3, plannerResponseCount: 1,
    } });
    expect(first.snapshot.userInputs).toEqual(["one"]);
    await writeFile(file, input("new", 0) + answer(1) + input("two", 2) + answer(3));
    expect(await snapshot()).toMatchObject({ snapshot: { userInputs: ["new", "two"], plannerResponseCount: 2 } });
    await appendFile(file, '{"type":');
    expect(await snapshot()).toMatchObject({ kind: "error", reason: "malformed_transcript" });
    await appendFile(file, '"USER_INPUT","content":"three"}');
    expect(await snapshot()).toMatchObject({ snapshot: { userInputs: ["new", "two", "three"] } });
    await appendFile(file, "\n" + answer(4));
    expect(await snapshot()).toEqual(await snapshot(false));
    await writeFile(file, input("short", 0));
    expect(await snapshot()).toMatchObject({ snapshot: { userInputs: ["short"] } });
    await writeFile(file + ".replacement", input("other", 0));
    await rename(file + ".replacement", file);
    expect(await snapshot()).toMatchObject({ snapshot: { userInputs: ["other"] } });
  } finally { await f.close(); }
});

test("history defers off-page media, hydrates turns, item pages and full reads without exposing file paths", async () => {
  const f = await routerFixture();
  try {
    const threadId = "media";
    const file = await logFor(f.home, threadId);
    f.world.sessions.set(threadId, {
      sessionId: threadId, cwd: f.cwd, title: threadId, updatedAt: "2026-01-01T00:00:00Z",
      model: "gemini-4-carbon", modeId: "default", thoughtLevel: "medium", replayUpdates: [],
    });
    await writeFile(path.join(f.home, ".gemini", "antigravity-cli", "conversations", threadId + ".db"), "fixture");
    const uri = path.join(f.home, "old.png");
    const missing = { uri: path.join(f.home, "missing.png") };
    await writeFile(file, input("old", 0, [{ uri }, missing]) + answer(1) + input("latest", 2) + answer(3));
    const recent = await f.rpc("thread/turns/list", { threadId, limit: 1, sortDirection: "desc", itemsView: "summary" });
    expect(JSON.stringify(recent)).not.toContain("base64");
    expect(JSON.stringify(recent)).toContain("latest");
    // 旧附件在第一屏完成后才可读。同一历史缓存也要在真正翻到那一页时才取文件。
    const bytes = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
    await writeFile(uri, bytes);
    const expected = "data:image/png;base64," + bytes.toString("base64");
    const previous = await f.rpc("thread/turns/list", { threadId, limit: 1, cursor: recent.nextCursor, sortDirection: "desc" });
    const detail = await f.rpc("thread/items/list", { threadId, turnId: threadId + ":turn:1" });
    const all = await f.rpc("thread/read", { threadId, includeTurns: true });
    for (const response of [previous, detail, all]) {
      const wire = JSON.stringify(response);
      expect(wire).toContain(expected);
      expect(wire).not.toContain(uri);
      expect(wire).not.toContain(missing.uri);
      expect(wire).not.toContain('"url":""');
      expect(wire).toContain("media:turn:1:user");
    }
    await writeFile(uri, Buffer.alloc(0));
    const unreadable = await f.rpc("thread/items/list", { threadId, turnId: threadId + ":turn:1" });
    expect(JSON.stringify(unreadable)).not.toContain("base64");
    expect(JSON.stringify(unreadable)).toContain("old");
  } finally { await f.close(); }
});
