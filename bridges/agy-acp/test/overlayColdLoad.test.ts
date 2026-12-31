import { afterEach, describe, expect, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { AgyOverlay } from "../src/agy/overlay.ts";

// TLA+ AgyOverlayColdLoad：列表的冷加载读到旧文件后挂起，回合预留确认后旧镜像才返回。
// 并发冷加载必须共享同一次读取，旧镜像不能抹掉已确认的预留或让回合 ID 被复用。
describe("AgyOverlay cold load", () => {
  const temps: string[] = [];

  afterEach(async () => {
    while (temps.length > 0) {
      const dir = temps.pop();
      if (dir) await rm(dir, { recursive: true, force: true });
    }
  });

  test("a late concurrent cold read cannot discard an acknowledged reservation", async () => {
    const pending: Array<(raw: string) => void> = [];
    let reads = 0;
    const dir = await mkdtemp(path.join(os.tmpdir(), "mimi-agy-overlay-"));
    temps.push(dir);
    const overlay = new AgyOverlay(path.join(dir, "overlay.json"), () => {
      reads += 1;
      if (reads === 1) return new Promise<string>((resolve) => pending.push(resolve));
      return Promise.resolve(JSON.stringify({ version: 1, sessions: {} }));
    });
    const info = { minTurnOrdinal: 1, afterPersistedTurnCount: 0, promptText: "hello" };

    const catalogLoad = overlay.load();
    const first = overlay.reserveTurnAttempt("thread-1", info);
    // 给预留足够时间先完成；共享读取的实现会让它等待列表的读取。
    await Promise.race([first, new Promise((resolve) => setTimeout(resolve, 50))]);
    pending.shift()?.(JSON.stringify({ version: 1, sessions: {} }));
    await catalogLoad;
    const firstReservation = await first;
    const second = await overlay.reserveTurnAttempt("thread-1", info);

    expect(second.turnId).not.toBe(firstReservation.turnId);
    expect(overlay.get("thread-1")?.turnAttempts?.length).toBe(2);
    expect(reads).toBe(1);
  });
});
