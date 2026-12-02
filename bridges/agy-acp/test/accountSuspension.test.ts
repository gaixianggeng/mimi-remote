import { expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import { ErrorCode, RpcError } from "@mimi/appserver-kit/rpc/frames.ts";
import type { RateLimitSnapshot } from "@mimi/appserver-kit/protocol/codex/v2/RateLimitSnapshot.ts";
import { AcpClient } from "../src/acp/client.ts";
import { defaultSpawnAgyTransport, SharedReadonlyAcp } from "../src/agy/binary.ts";
import { AgyRateLimitCatalog, createCliRateLimitsFetcher, parseAgyUsageOutput, unavailableAgyRateLimits } from "../src/agy/rateLimits.ts";
import { AgyAccountSuspension, isAgySuspension } from "../src/agy/suspension.ts";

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

test("request echoes in ACP error data do not trigger suspension while diagnostic fields still do", async () => {
  // 负例：普通参数/协议错误在 error.message 或 error.data 中回显 ToS 句子不得判停。
  expect(isAgySuspension(new RpcError(ErrorCode.invalidParams, `Invalid params: prompt "${DENIAL}"`))).toBe(false);
  expect(isAgySuspension(new RpcError(ErrorCode.invalidParams, DENIAL))).toBe(false);
  expect(isAgySuspension(new RpcError(ErrorCode.invalidParams, "Invalid params", { detail: DENIAL }))).toBe(false);
  expect(isAgySuspension(new RpcError(ErrorCode.invalidRequest, `Invalid request: ${DENIAL}`))).toBe(false);
  expect(isAgySuspension(new RpcError(ErrorCode.methodNotFound, `Method not found: ${DENIAL}`))).toBe(false);
  expect(isAgySuspension(new RpcError(ErrorCode.parseError, `Parse error: ${DENIAL}`))).toBe(false);
  expect(isAgySuspension({ error: { code: ErrorCode.invalidParams, message: `Invalid params: ${DENIAL}` } })).toBe(false);
  expect(
    isAgySuspension(
      new RpcError(ErrorCode.invalidParams, "Invalid params", {
        request: { prompt: [{ type: "text", text: DENIAL }] },
      }),
    ),
  ).toBe(false);
  expect(
    isAgySuspension(
      new RpcError(ErrorCode.internalError, "Internal error", {
        request: { message: DENIAL },
        params: { prompt: DENIAL },
        input: DENIAL,
        payload: { detail: DENIAL },
      }),
    ),
  ).toBe(false);
  expect(
    isAgySuspension({
      error: {
        message: "Invalid params",
        request: { prompt: DENIAL },
      },
    }),
  ).toBe(false);

  // 正例：真实服务端诊断字段含 ToS 句子仍能判停。
  expect(isAgySuspension(new RpcError(403, DENIAL))).toBe(true);
  expect(isAgySuspension(new RpcError(403, "Please sign in", DENIAL))).toBe(true);
  expect(isAgySuspension(new RpcError(403, "Please sign in", { cause: { detail: DENIAL } }))).toBe(true);
  expect(isAgySuspension(new RpcError(-32603, "failed", { details: [{ reason: DENIAL }] }))).toBe(true);
  expect(isAgySuspension(new RpcError(-32603, "failed", { error: { message: DENIAL } }))).toBe(true);
  expect(isAgySuspension(new RpcError(-32603, "failed", { stderr: DENIAL }))).toBe(true);

  // 结合 AcpClient 验证普通 -32602 参数错误在 error.data 或 error.message 回显 prompt 均不会触发 onAccountSuspended。
  const stdin = new PassThrough();
  const stdout = new PassThrough();
  let suspendedCount = 0;
  const client = new AcpClient(
    { stdin, stdout, close: async () => { stdin.end(); stdout.end(); } },
    { clientInfo: { name: "test", version: "0.0.1" }, onAccountSuspended: () => { suspendedCount++; } },
  );
  try {
    const pendingDataEcho = client.sessionPrompt("sess-1", [{ type: "text", text: DENIAL }]);
    stdout.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 1,
        error: {
          code: ErrorCode.invalidParams,
          message: "Invalid params",
          data: { request: { prompt: [{ type: "text", text: DENIAL }] } },
        },
      })}\n`,
    );
    await expect(pendingDataEcho).rejects.toThrow("Invalid params");

    const pendingMessageEcho = client.sessionPrompt("sess-1", [{ type: "text", text: DENIAL }]);
    stdout.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 2,
        error: {
          code: ErrorCode.invalidParams,
          message: `Invalid params: unsupported prompt "${DENIAL}"`,
        },
      })}\n`,
    );
    await expect(pendingMessageEcho).rejects.toThrow("Invalid params: unsupported prompt");
    expect(suspendedCount).toBe(0);

    // 真实服务端停用错误（如 -32603 / 403）仍会触发 onAccountSuspended。
    const pendingRealSuspension = client.sessionPrompt("sess-1", [{ type: "text", text: "hello" }]);
    stdout.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 3,
        error: {
          code: ErrorCode.internalError,
          message: DENIAL,
        },
      })}\n`,
    );
    await expect(pendingRealSuspension).rejects.toThrow(DENIAL);
    expect(suspendedCount).toBe(1);
  } finally {
    await client.close();
  }
});

test("healthy generation sync preserves an already acquired ACP client while suspension recheck retires old clients", async () => {
  const reported: number[] = [];
  const account = new AgyAccountSuspension((generation) => reported.push(generation));
  const stdin = new PassThrough();
  const stdout = new PassThrough();
  let spawns = 0;
  let promptCalls = 0;
  stdin.on("data", (chunk) => {
    for (const line of String(chunk).split("\n").filter(Boolean)) {
      const frame = JSON.parse(line) as { id?: number; method?: string };
      if (frame.method === "initialize") {
        stdout.write(`${JSON.stringify({ jsonrpc: "2.0", id: frame.id, result: { protocolVersion: 1 } })}\n`);
      } else if (frame.method === "session/prompt") {
        promptCalls++;
        stdout.write(`${JSON.stringify({ jsonrpc: "2.0", id: frame.id, result: { stopReason: "end_turn" } })}\n`);
      }
    }
  });
  const acp = new SharedReadonlyAcp(
    () => "fake-agy",
    () => {
      spawns++;
      return { stdin, stdout, close: async () => { stdin.end(); stdout.end(); } };
    },
    () => ({}),
    undefined,
    undefined,
    account,
  );
  try {
    const client = await acp.acquire({ trackTurn: true });
    // 模拟健康同账户刷新把代次从 0 对齐到 1：刷新前已取得的正常客户端不得被拒绝。
    account.syncGeneration(1);
    await expect(client.sessionPrompt("sess-1", [{ type: "text", text: "hi" }])).resolves.toEqual({ stopReason: "end_turn" });
    expect(promptCalls).toBe(1);
    expect(spawns).toBe(1);

    // 停用并显式复查换代后，停用前已取得的旧客户端必须被拒绝。
    account.report(0, "acp");
    expect(reported).toEqual([1]);
    account.recheck(2);
    await expect(client.sessionPrompt("sess-1", [{ type: "text", text: "stale" }])).rejects.toThrow("SharedReadonlyAcp has been closed");
    acp.release(client);
  } finally {
    await acp.close();
  }
});
