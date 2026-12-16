import { expect, mock, spyOn, test } from "bun:test";
import { AgyCatalog, AgyHistoryStore, type AgySessionBackend } from "../src/agy/catalog.ts";
import { GitRepoIndex } from "../src/agy/git.ts";
import { AgyOverlay } from "../src/agy/overlay.ts";
import { createThreadHandlers } from "../src/handlers/threads.ts";

test("archived thread/list reads origin and disk revision only for 10 matches out of 1000", async () => {
  const summaries = Array.from({ length: 1000 }, (_, index) => ({ sessionId: String(index), cwd: "", title: "Example" }));
  const origins = mock(async () => "cli" as const);
  const revisions = mock(async () => undefined);
  const backend: AgySessionBackend = {
    listSummaries: async () => ({ summaries, listMeta: { schemaVersion: 1, complete: true, sources: ["cli"] } }),
    resolveSessionOrigin: origins, diskRevision: revisions, loadReplay: async () => [], conversationFilePath: () => null,
  };
  const overlay = new AgyOverlay("fixture");
  spyOn(overlay, "load").mockResolvedValue(undefined);
  spyOn(overlay, "isArchived").mockImplementation(id => Number(id) < 10);
  const catalog = new AgyCatalog({ backend, overlay, git: new GitRepoIndex() });
  const handlers = createThreadHandlers(catalog, new AgyHistoryStore(catalog, backend));

  const page = await handlers.list({ archived: true });
  expect(page.data.map(thread => thread.id).sort()).toEqual(summaries.slice(0, 10).map(summary => summary.sessionId));
  expect(origins).toHaveBeenCalledTimes(10);
  expect(revisions).toHaveBeenCalledTimes(10);
});
