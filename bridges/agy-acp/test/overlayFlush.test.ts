import { afterEach, describe, expect, test } from "bun:test";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { AgyOverlay } from "../src/agy/overlay.ts";

describe("AgyOverlay flush and error isolation", () => {
  const temps: string[] = [];

  afterEach(async () => {
    while (temps.length > 0) {
      const dir = temps.pop();
      if (dir) await rm(dir, { recursive: true, force: true });
    }
  });

  test("flush waits for an in-flight recordSession before writeChain is updated", async () => {
    const dir = await mkdtemp(path.join(os.tmpdir(), "mimi-agy-overlay-"));
    temps.push(dir);
    const filePath = path.join(dir, "state", "overlay.json");
    const overlay = new AgyOverlay(filePath);

    // Fire-and-forget recordSession starts with async load() before calling persist();
    // flush() must still wait until load() + atomic rename() finishes.
    void overlay.recordSession("thread-1", { customTitle: "Flushed Title", updatedAt: 42 });
    await overlay.flush();

    const persisted = JSON.parse(await readFile(filePath, "utf8")) as {
      sessions: Record<string, { customTitle?: string; updatedAt?: number }>;
    };
    expect(persisted.sessions["thread-1"]).toMatchObject({
      customTitle: "Flushed Title",
      updatedAt: 42,
    });
  });

  test("failed persist does not poison subsequent overlay writes", async () => {
    const dir = await mkdtemp(path.join(os.tmpdir(), "mimi-agy-overlay-"));
    temps.push(dir);
    const blocker = path.join(dir, "state");
    await writeFile(blocker, "not-a-directory", "utf8");
    const filePath = path.join(blocker, "overlay.json");
    const overlay = new AgyOverlay(filePath);

    await expect(overlay.recordSession("thread-1", { customTitle: "First" })).rejects.toThrow();

    await rm(blocker, { force: true });
    await overlay.recordSession("thread-1", { customTitle: "Recovered" });
    await overlay.flush();

    const persisted = JSON.parse(await readFile(filePath, "utf8")) as {
      sessions: Record<string, { customTitle?: string }>;
    };
    expect(persisted.sessions["thread-1"]?.customTitle).toBe("Recovered");
  });
});
