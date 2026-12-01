import { expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { RateLimitSnapshot } from "@mimi/appserver-kit/protocol/codex/v2/RateLimitSnapshot.ts";
import { defaultSpawnAgyTransport, SharedReadonlyAcp } from "../src/agy/binary.ts";
import { AgyRateLimitCatalog, createCliRateLimitsFetcher, parseAgyUsageOutput, unavailableAgyRateLimits } from "../src/agy/rateLimits.ts";
import { AgyAccountSuspension } from "../src/agy/suspension.ts";

const DENIAL = "PERMISSION_DENIED (code 403): This service has been disabled in this account for violation of Terms of Service.";
const USAGE = JSON.stringify({
  status: "SUCCESS",
  groups: [{ name: "Gemini Models", buckets: [{ window: "5h", remaining_fraction: 0.8 }] }],
});

test.skipIf(process.platform === "win32")("classifies /usage-only errors on both exit paths and stops background fetches", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "mimi-fake-usage-"));
  const bin = path.join(dir, "fake-agy");
  try {
    for (const response of [
      `printf '%s\\n' '${DENIAL}' >&2\nexit 1`,
      `printf '%s\\n' '${JSON.stringify({ status: "ERROR", data: { message: DENIAL } })}'\nexit 0`,
      `printf '%s\\n' '${USAGE}'\nprintf '%s\\n' '${DENIAL}' >&2\nexit 0`,
    ]) {
      const sources: string[] = [];
      const logs: string[] = [];
      let calls = 0;
      const account = new AgyAccountSuspension(() => { sources.push(account.source!); catalog.clearAccountCache(); });
      const fetchUsage = createCliRateLimitsFetcher(() => bin, () => ({}));
      const catalog = new AgyRateLimitCatalog({
        accountSuspension: account,
        log: (message) => logs.push(message),
        fetch: async () => { calls++; return fetchUsage(); },
      });
      await writeFile(bin, `#!/bin/sh\nprintf '%s\\n' '${USAGE}'\n`, { mode: 0o700 });
      expect((await catalog.read()).primary?.usedPercent).toBe(20);
      await writeFile(bin, `#!/bin/sh\n${response}\n`, { mode: 0o700 });
      expect(await catalog.read(true)).toEqual(unavailableAgyRateLimits());
      catalog.warm();
      catalog.invalidateAfterTurn();
      expect(await catalog.read(true)).toEqual(unavailableAgyRateLimits());
      expect(sources).toEqual(["usage"]);
      expect(logs).toEqual([]);
      expect(calls).toBe(2);
    }
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("late quota from before ACP suspension cannot update the new generation", async () => {
  const updates: RateLimitSnapshot[] = [];
  const account = new AgyAccountSuspension(() => catalog.clearAccountCache());
  let resolveOld!: (snapshot: RateLimitSnapshot | null) => void;
  const old = new Promise<RateLimitSnapshot | null>((resolve) => { resolveOld = resolve; });
  const fresh = parseAgyUsageOutput(USAGE);
  if (!fresh) throw new Error("invalid synthetic usage fixture");
  let calls = 0;
  const catalog = new AgyRateLimitCatalog({
    accountSuspension: account,
    fetch: async () => ++calls === 1 ? old : fresh,
    onUpdated: (snapshot) => updates.push(snapshot),
  });
  const pending = catalog.read();
  account.report(0);
  expect(await catalog.read()).toEqual(unavailableAgyRateLimits());
  account.recheck(7);
  expect(await catalog.read()).toEqual(fresh);
  resolveOld(parseAgyUsageOutput(USAGE.replace("0.8", "0.2")));
  expect(await pending).toEqual(unavailableAgyRateLimits());
  expect(await catalog.read()).toEqual(fresh);
  expect(updates).toEqual([fresh]);
});

test.skipIf(process.platform === "win32")("a bounded ACP stderr diagnostic pauses the account even without an ACP response", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "mimi-fake-acp-"));
  const bin = path.join(dir, "fake-agy");
  let confirmReported!: () => void;
  const reported = new Promise<void>((resolve) => { confirmReported = resolve; });
  let spawns = 0;
  const account = new AgyAccountSuspension(confirmReported);
  const acp = new SharedReadonlyAcp(() => bin, (options) => {
    spawns++;
    return defaultSpawnAgyTransport(options);
  }, () => ({}), undefined, undefined, account);
  try {
    await writeFile(bin, `#!/bin/sh\nprintf '%s\\n' '${DENIAL}' >&2\nread -r line\n`, { mode: 0o700 });
    const parked = acp.acquire().catch(() => undefined);
    await reported;
    await parked;
    await expect(acp.acquire()).rejects.toThrow("SharedReadonlyAcp has been closed");
    expect(spawns).toBe(1);
  } finally {
    await acp.close();
    await rm(dir, { recursive: true, force: true });
  }
});
