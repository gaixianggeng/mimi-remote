import { expect, test } from "bun:test";
import { ProcessSnapshotCache, type SystemProcess } from "../src/agy/processSnapshot.ts";

const older = [{ pid: 10, args: "agy --conversation first" }];
const newer = [{ pid: 20, args: "agy --conversation second" }];

function controlledCache(now?: () => number) {
  const scans: Array<{
    resolve: (processes: readonly SystemProcess[]) => void;
    reject: (error: Error) => void;
  }> = [];
  const cache = new ProcessSnapshotCache(
    () => new Promise((resolve, reject) => scans.push({ resolve, reject })),
    now,
  );
  return { cache, scans };
}

test.each([1, 20, 200])("coalesces %i cold readers and reuses a successful snapshot until expiry", async (readers) => {
  let time = 1_000;
  const { cache, scans } = controlledCache(() => time);

  const cold = Array.from({ length: readers }, () => cache.read());
  expect(scans).toHaveLength(1);
  time = 1_400;
  scans[0]!.resolve(older);
  expect(await Promise.all(cold)).toEqual(cold.map(() => older));

  time = 1_699;
  expect(await cache.read()).toEqual(older);
  expect(scans).toHaveLength(1);

  time = 1_700;
  const expired = cache.read();
  expect(scans).toHaveLength(2);
  scans[1]!.resolve(newer);
  expect(await expired).toEqual(newer);
});

test("bypass readers scan independently and earlier results cannot replace newer ones", async () => {
  const { cache, scans } = controlledCache(() => 1_000);
  const ordinary = cache.read();
  const firstCheck = cache.read(true);
  const secondCheck = cache.read(true);
  expect(scans).toHaveLength(3);

  scans[2]!.resolve(newer);
  expect(await secondCheck).toEqual(newer);
  expect(await cache.read()).toEqual(newer);

  scans[1]!.resolve(older);
  scans[0]!.resolve(older);
  expect(await firstCheck).toEqual(older);
  expect(await ordinary).toEqual(older);
  expect(await cache.read()).toEqual(newer);
  expect(scans).toHaveLength(3);
});

test("failed shared scans return empty without suppressing the next retry", async () => {
  const { cache, scans } = controlledCache(() => 1_000);
  const readers = [cache.read(), cache.read()];
  expect(scans).toHaveLength(1);
  scans[0]!.reject(new Error("ps failed"));
  expect(await Promise.all(readers)).toEqual([[], []]);

  const retry = cache.read();
  expect(scans).toHaveLength(2);
  scans[1]!.resolve(newer);
  expect(await retry).toEqual(newer);
});

test("a failed bypass check keeps the last successful snapshot", async () => {
  const { cache, scans } = controlledCache(() => 1_000);
  const ordinary = cache.read();
  scans[0]!.resolve(older);
  expect(await ordinary).toEqual(older);

  const bypass = cache.read(true);
  expect(scans).toHaveLength(2);
  scans[1]!.reject(new Error("ps failed"));
  expect(await bypass).toEqual([]);
  expect(await cache.read()).toEqual(older);
  expect(scans).toHaveLength(2);
});
