import { expect, spyOn, test } from "bun:test";
import { Catalog, HistoryStore } from "../src/claude/catalog.ts";
import { Overlay } from "../src/claude/overlay.ts";
import type { ClaudeSessions } from "../src/claude/sdk.ts";
import { ActivityClock, TranscriptIndex, WorkingDirectories } from "../src/claude/transcripts.ts";
import { createThreadHandlers } from "../src/handlers/threads.ts";

test("archived thread/list reads activity only for the 10 archived sessions out of 1000", async () => {
  const infos = Array.from({ length: 1000 }, (_, index) => ({
    sessionId: String(index), cwd: "/fixture", summary: "Example", lastModified: index,
  }));
  const sessions: ClaudeSessions = {
    list: async () => infos, info: async () => undefined, messages: async () => [], rename: async () => {},
  };
  const transcripts = new TranscriptIndex();
  spyOn(transcripts, "refresh").mockResolvedValue(undefined);
  spyOn(transcripts, "get").mockImplementation(sessionId => ({ sessionId, path: "fixture", size: 10, mtimeMs: 1 }));
  const overlay = new Overlay("fixture", undefined);
  spyOn(overlay, "load").mockResolvedValue(undefined);
  spyOn(overlay, "isArchived").mockImplementation(id => Number(id) < 10);
  const activity = new ActivityClock();
  const reads = spyOn(activity, "lastActivityMs").mockResolvedValue(1);
  const deps = { sessions, transcripts, overlay, activity, directories: new WorkingDirectories() };
  const handlers = createThreadHandlers(new Catalog(deps), new HistoryStore(deps));

  const page = await handlers.list({ archived: true });
  expect(page.data.map(thread => thread.id).sort()).toEqual(infos.slice(0, 10).map(info => info.sessionId));
  expect(reads).toHaveBeenCalledTimes(10);
});

test("Catalog honors native SDKSessionInfo.archived true/false and falls back to overlay when undefined", async () => {
  const infos = [
    { sessionId: "native-archived", cwd: "/fixture", summary: "A", lastModified: 1, archived: true },
    { sessionId: "native-unarchived", cwd: "/fixture", summary: "B", lastModified: 2, archived: false },
    { sessionId: "overlay-archived", cwd: "/fixture", summary: "C", lastModified: 3 },
    { sessionId: "active", cwd: "/fixture", summary: "D", lastModified: 4 },
  ];
  const sessions: ClaudeSessions = {
    list: async () => infos, info: async (id) => infos.find((entry) => entry.sessionId === id), messages: async () => [], rename: async () => {},
  };
  const transcripts = new TranscriptIndex();
  spyOn(transcripts, "refresh").mockResolvedValue(undefined);
  spyOn(transcripts, "get").mockReturnValue(undefined);
  const overlay = new Overlay("fixture", undefined);
  spyOn(overlay, "load").mockResolvedValue(undefined);
  spyOn(overlay, "isArchived").mockImplementation((id) => id === "overlay-archived" || id === "native-unarchived");
  const deps = { sessions, transcripts, overlay, activity: new ActivityClock(), directories: new WorkingDirectories() };
  const catalog = new Catalog(deps);

  expect((await catalog.list(undefined, true)).map((record) => record.id).sort()).toEqual([
    "native-archived",
    "overlay-archived",
  ]);
  expect((await catalog.list(undefined, false)).map((record) => record.id).sort()).toEqual([
    "active",
    "native-unarchived",
  ]);
});
