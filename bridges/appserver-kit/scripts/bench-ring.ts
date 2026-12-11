#!/usr/bin/env bun
/**
 * 离线、确定性 ReplayRing / SessionRegistry.publishAll 微基准（M0.2）。
 * 输出固定白名单 JSON（含每批原始 windowElapsedNs[]），前 3 批采用 BigInt 精确整数 < 15% 门禁。
 */
import { Buffer } from "node:buffer";
import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync, writeSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { notificationFrame, type OutboundFrame } from "../src/rpc/frames.ts";
import { SessionRegistry } from "../src/session/registry.ts";
import { ReplayRing, SEQ_FIELD } from "../src/session/ring.ts";

const RING_MAX_FRAMES = 2048;
const RING_MAX_BYTES = 16 * 1024 * 1024;
const FRAME_POOL_SIZE = 4096;
const DEFAULT_SEED = 20260410;
const DEFAULT_BATCHES = 3;
const DEFAULT_SAMPLES = 40;
const PINNED_BUN = "1.2.22";
const MAX_BEFORE_LOAD_AVG_1M = 4;
const MAX_AFTER_LOAD_AVG_1M = 8;

type ScenarioGroup =
  | "push"
  | "replay"
  | "replay_wrapped"
  | "publishAll_noop"
  | "publishAll_serialize";

type BenchFrameSink = (frame: OutboundFrame, preSerializedLine?: string) => void;

interface ScenarioSpec {
  name: string;
  group: ScenarioGroup;
  payloadKind: "item/agentMessage/delta" | "thread/status/changed";
  wrapped: boolean;
  initialPushedFrames: number;
  cursor: number | null;
  expectedReturnedFrames: number | null;
  sessionCount: number | null;
  sinkMode: "noop" | "serialize" | null;
  warmupOps: number;
  innerOps: number;
}

const SCENARIO_SPECS: readonly ScenarioSpec[] = [
  { name: "push_full_2048", group: "push", payloadKind: "item/agentMessage/delta", wrapped: false, initialPushedFrames: 2048, cursor: null, expectedReturnedFrames: null, sessionCount: null, sinkMode: null, warmupOps: 30_000, innerOps: 1000 },
  { name: "replay_tail_2038", group: "replay", payloadKind: "item/agentMessage/delta", wrapped: false, initialPushedFrames: 2048, cursor: 2038, expectedReturnedFrames: 10, sessionCount: null, sinkMode: null, warmupOps: 3000, innerOps: 500 },
  { name: "replay_mid_1024", group: "replay", payloadKind: "item/agentMessage/delta", wrapped: false, initialPushedFrames: 2048, cursor: 1024, expectedReturnedFrames: 1024, sessionCount: null, sinkMode: null, warmupOps: 3000, innerOps: 300 },
  { name: "replay_large_10", group: "replay", payloadKind: "item/agentMessage/delta", wrapped: false, initialPushedFrames: 2048, cursor: 10, expectedReturnedFrames: 2038, sessionCount: null, sinkMode: null, warmupOps: 3000, innerOps: 300 },
  { name: "replay_wrapped_tail_10", group: "replay_wrapped", payloadKind: "item/agentMessage/delta", wrapped: true, initialPushedFrames: 2053, cursor: 2043, expectedReturnedFrames: 10, sessionCount: null, sinkMode: null, warmupOps: 3000, innerOps: 500 },
  { name: "replay_wrapped_mid_1024", group: "replay_wrapped", payloadKind: "item/agentMessage/delta", wrapped: true, initialPushedFrames: 2053, cursor: 1029, expectedReturnedFrames: 1024, sessionCount: null, sinkMode: null, warmupOps: 3000, innerOps: 300 },
  { name: "replay_wrapped_large_2038", group: "replay_wrapped", payloadKind: "item/agentMessage/delta", wrapped: true, initialPushedFrames: 2053, cursor: 15, expectedReturnedFrames: 2038, sessionCount: null, sinkMode: null, warmupOps: 3000, innerOps: 300 },
  { name: "publishAll_noop_n1", group: "publishAll_noop", payloadKind: "thread/status/changed", wrapped: false, initialPushedFrames: 2048, cursor: null, expectedReturnedFrames: null, sessionCount: 1, sinkMode: "noop", warmupOps: 20_000, innerOps: 1000 },
  { name: "publishAll_noop_n4", group: "publishAll_noop", payloadKind: "thread/status/changed", wrapped: false, initialPushedFrames: 2048, cursor: null, expectedReturnedFrames: null, sessionCount: 4, sinkMode: "noop", warmupOps: 6000, innerOps: 250 },
  { name: "publishAll_noop_n16", group: "publishAll_noop", payloadKind: "thread/status/changed", wrapped: false, initialPushedFrames: 2048, cursor: null, expectedReturnedFrames: null, sessionCount: 16, sinkMode: "noop", warmupOps: 2000, innerOps: 100 },
  { name: "publishAll_serialize_n1", group: "publishAll_serialize", payloadKind: "thread/status/changed", wrapped: false, initialPushedFrames: 2048, cursor: null, expectedReturnedFrames: null, sessionCount: 1, sinkMode: "serialize", warmupOps: 20_000, innerOps: 1000 },
  { name: "publishAll_serialize_n4", group: "publishAll_serialize", payloadKind: "thread/status/changed", wrapped: false, initialPushedFrames: 2048, cursor: null, expectedReturnedFrames: null, sessionCount: 4, sinkMode: "serialize", warmupOps: 6000, innerOps: 250 },
  { name: "publishAll_serialize_n16", group: "publishAll_serialize", payloadKind: "thread/status/changed", wrapped: false, initialPushedFrames: 2048, cursor: null, expectedReturnedFrames: null, sessionCount: 16, sinkMode: "serialize", warmupOps: 2000, innerOps: 100 },
];

interface CliOptions {
  seed: number;
  batches: number;
  samples: number;
  jsonOut?: string;
  strictVariance: boolean;
  allowBusy: boolean;
  selfTestGate: boolean;
  selfTestProbe: boolean;
}

function usage(): string {
  return [
    "用法：bun bridges/appserver-kit/scripts/bench-ring.ts [选项]",
    "  --seed <int>=20260410   确定性 mulberry32 种子（>= 0）",
    "  --batches <int>=3       独立批数（>= 1）",
    "  --runs <int>            --batches 兼容别名（同时传且值不同退出 2）",
    "  --samples <int>=40      每批固定采样窗口数（>= 1）",
    "  --json-out <path>       写入脱敏 JSON 路径",
    "  --strict-variance       前 3 批精确 BigInt < 15% 门禁（失败时仍先落盘再退出 1）",
    "  --allow-busy            仅限烟测：允许非空闲宿主（永不具正式资格）",
    "  --self-test-gate        生成恰好 15% 的完整 13x5x40 JSON，写盘后退出 1",
    "  --self-test-probe       用 mock 进程表自检含空格 Xcode 路径、xctest 与 codex exec 探测",
    "  -h, --help              显示此帮助",
  ].join("\n");
}

function failUsage(message: string): never {
  process.stderr.write(`ERROR_CODE=INVALID_ARGS ${message}\n`);
  process.exit(2);
}

function parseIntFlag(flag: string, raw: string | undefined, min: number): number {
  if (raw === undefined || !/^-?\d+$/.test(raw.trim())) failUsage(`参数 ${flag} 缺少有效整数`);
  const val = Number(raw);
  if (!Number.isSafeInteger(val) || val < min) failUsage(`参数 ${flag} 必须是 >= ${min} 的安全整数`);
  return val;
}

function parseArgs(argv: string[]): CliOptions {
  let seed = DEFAULT_SEED;
  let batchesArg: number | undefined;
  let runsArg: number | undefined;
  let samples = DEFAULT_SAMPLES;
  let jsonOut: string | undefined;
  let strictVariance = false;
  let allowBusy = false;
  let selfTestGate = false;
  let selfTestProbe = false;

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]!;
    if (arg === "-h" || arg === "--help") {
      process.stdout.write(`${usage()}\n`);
      process.exit(0);
    } else if (arg === "--seed") {
      seed = parseIntFlag(arg, argv[++i], 0);
    } else if (arg === "--batches") {
      batchesArg = parseIntFlag(arg, argv[++i], 1);
    } else if (arg === "--runs") {
      runsArg = parseIntFlag(arg, argv[++i], 1);
    } else if (arg === "--samples") {
      samples = parseIntFlag(arg, argv[++i], 1);
    } else if (arg === "--json-out") {
      const next = argv[++i];
      if (!next || !next.trim()) failUsage("参数 --json-out 缺少输出路径");
      jsonOut = next;
    } else if (arg === "--strict-variance") {
      strictVariance = true;
    } else if (arg === "--allow-busy") {
      allowBusy = true;
    } else if (arg === "--self-test-gate") {
      selfTestGate = true;
    } else if (arg === "--self-test-probe") {
      selfTestProbe = true;
    } else {
      failUsage(`未知参数：${arg}`);
    }
  }
  if (batchesArg !== undefined && runsArg !== undefined && batchesArg !== runsArg) {
    failUsage(`--batches (${batchesArg}) 与 --runs (${runsArg}) 冲突`);
  }
  const batches = batchesArg ?? runsArg ?? DEFAULT_BATCHES;
  if (strictVariance && batches < 2) failUsage("--strict-variance 要求 --batches >= 2");
  return { seed, batches, samples, ...(jsonOut ? { jsonOut } : {}), strictVariance, allowBusy, selfTestGate, selfTestProbe };
}

interface HostLoadPoint {
  loadAvg1m: number;
  hasCodexExec: boolean;
  hasXcodebuild: boolean;
}

function readPsArgsForPid(pid: number): string {
  try {
    return execFileSync("/bin/ps", ["-p", String(pid), "-o", "args="], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
  } catch {
    return "";
  }
}

/** 剥离 comm 路径前缀后仅按精确单词匹配 exec 子命令（防止含空格/含 exec 目录路径误报）。 */
function argsHasCodexExec(comm: string, argsLine: string): boolean {
  const s = argsLine.trim();
  if (!s) return false;
  let tokens: string[];
  if (comm && s.startsWith(comm) && (s.length === comm.length || /\s/.test(s[comm.length]!))) {
    const tail = s.slice(comm.length).trim();
    tokens = tail ? tail.split(/\s+/) : [];
  } else {
    const parts = s.split(/\s+/);
    tokens = parts.length >= 2 ? parts.slice(1) : [];
  }
  return tokens.includes("exec");
}

/**
 * 基于独立可执行文件名字段（ps -ax -o pid=,comm=）识别 xcodebuild/xctest/codex：
 * 保留含空格的完整可执行路径后取 basename；仅在识别到 codex（或 xcrun）时按 PID 读参数，绝不记录命令行或路径。
 */
function detectBusyProcesses(
  commTable: string,
  selfPid: number,
  readArgsForPid: (pid: number) => string,
): { hasCodexExec: boolean; hasXcodebuild: boolean } {
  let hasCodexExec = false;
  let hasXcodebuild = false;
  for (const line of commTable.split("\n")) {
    const m = /^\s*(\d+)\s+(.+?)\s*$/.exec(line);
    if (!m) continue;
    const pid = Number(m[1]);
    if (!Number.isSafeInteger(pid) || pid === selfPid) continue;
    const comm = m[2]!;
    const exe = path.basename(comm);
    if (exe === "ps") continue;
    if (exe === "xcodebuild" || exe === "xctest") {
      hasXcodebuild = true;
    } else if (exe === "codex" && !hasCodexExec) {
      if (argsHasCodexExec(comm, readArgsForPid(pid))) hasCodexExec = true;
    } else if (exe === "xcrun" && !hasXcodebuild) {
      const a = readArgsForPid(pid).trim();
      const tail = a.startsWith(comm) ? a.slice(comm.length).trim() : a.split(/\s+/).slice(1).join(" ");
      const toks = tail ? tail.split(/\s+/) : [];
      if (toks.some((t) => !t.startsWith("-") && (path.basename(t) === "xcodebuild" || path.basename(t) === "xctest"))) {
        hasXcodebuild = true;
      }
    }
    if (hasCodexExec && hasXcodebuild) break;
  }
  return { hasCodexExec, hasXcodebuild };
}

function runSelfTestProbe(): void {
  const queried: number[] = [];
  const mkReader = (map: Record<number, string>) => (pid: number) => {
    queried.push(pid);
    return map[pid] ?? "";
  };
  const check = (cond: boolean, label: string) => {
    if (!cond) {
      writeAllSync(2, `ERROR_CODE=PROBE_SELFTEST_FAILED ${label}\n`);
      process.exit(1);
    }
  };
  const r1 = detectBusyProcesses("1001 /Applications/Xcode 16.2.app/Contents/Developer/usr/bin/xcodebuild\n", 9999, mkReader({}));
  check(!r1.hasCodexExec && r1.hasXcodebuild && queried.length === 0, "spaced xcodebuild");
  const r2 = detectBusyProcesses("1002 /Applications/Xcode Beta 2.app/Contents/Developer/usr/bin/xctest\n", 9999, mkReader({}));
  check(!r2.hasCodexExec && r2.hasXcodebuild && queried.length === 0, "spaced xctest");
  const r3 = detectBusyProcesses("1003 /opt/My Tools/exec dir/codex\n", 9999, mkReader({ 1003: "/opt/My Tools/exec dir/codex --version" }));
  check(!r3.hasCodexExec && !r3.hasXcodebuild && queried.length === 1 && queried[0] === 1003, "codex path with exec dir");
  queried.length = 0;
  const r4 = detectBusyProcesses("1004 /opt/My Tools/codex\n", 9999, mkReader({ 1004: "/opt/My Tools/codex --sandbox read-only exec task" }));
  check(r4.hasCodexExec && !r4.hasXcodebuild && queried.length === 1 && queried[0] === 1004, "codex exec word");
  queried.length = 0;
  const r5 = detectBusyProcesses("1005 /opt/My Tools/codex\n", 9999, mkReader({ 1005: "/opt/My Tools/codex executor" }));
  check(!r5.hasCodexExec && !r5.hasXcodebuild, "codex executor substring");
  const r6 = detectBusyProcesses("9999 /Applications/Xcode 16.app/Contents/Developer/usr/bin/xcodebuild\n", 9999, mkReader({}));
  check(!r6.hasCodexExec && !r6.hasXcodebuild, "ignore self pid");
  writeAllSync(1, "BENCH_RING_PROBE_SELFTEST_OK cases=6\n");
}

/** 采样 1 分钟负载均值与是否存在 codex exec / xcodebuild(xctest) 进程（仅布尔值，不记录命令行/路径）。 */
function sampleHostLoad(): HostLoadPoint {
  const rawLoad = os.loadavg()[0] ?? NaN;
  const loadAvg1m = Math.round(rawLoad * 10_000) / 10_000;
  if (!Number.isFinite(loadAvg1m) || loadAvg1m < 0) {
    writeAllSync(2, "ERROR_CODE=HOST_LOAD_PROBE_FAILED 无法读取有效 1 分钟负载均值\n");
    process.exit(1);
  }
  let commTable: string;
  try {
    commTable = execFileSync("/bin/ps", ["-ax", "-o", "pid=,comm="], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] });
  } catch {
    writeAllSync(2, "ERROR_CODE=HOST_LOAD_PROBE_FAILED 无法通过 /bin/ps 探测后台重负载进程\n");
    process.exit(1);
  }
  const { hasCodexExec, hasXcodebuild } = detectBusyProcesses(commTable, process.pid, readPsArgsForPid);
  return { loadAvg1m, hasCodexExec, hasXcodebuild };
}

/** 与 scripts/bench-claude-sdk-list.ts:72 一致的确定性 PRNG。 */
function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function readGitState(repoRoot: string): { sha: string; dirty: boolean } {
  const sha = execFileSync("git", ["-C", repoRoot, "rev-parse", "HEAD"], { encoding: "utf8" }).trim();
  const status = execFileSync("git", ["-C", repoRoot, "status", "--porcelain"], { encoding: "utf8" }).trim();
  if (!/^[0-9a-f]{40}$/.test(sha)) throw new Error("无法读取 40 位 Git commit SHA");
  return { sha, dirty: status.length > 0 };
}

function nowNs(): bigint {
  return BigInt(Bun.nanoseconds());
}

function nearestRank(values: readonly number[], p: number): number {
  const sorted = [...values].sort((a, b) => a - b);
  const idx = Math.max(0, Math.min(sorted.length - 1, Math.ceil((p / 100) * sorted.length) - 1));
  return sorted[idx]!;
}

function sumBigInt(values: readonly number[]): bigint {
  let total = 0n;
  for (const v of values) total += BigInt(v);
  return total;
}

function meanFromRawNs(rawNs: readonly number[], innerOps: number): number {
  return Number(sumBigInt(rawNs)) / (rawNs.length * innerOps);
}

function spreadPctFromRaw(rawValues: readonly number[]): number {
  if (rawValues.length <= 1) return 0;
  let minW = BigInt(rawValues[0]!);
  let maxW = minW;
  let sumW = 0n;
  for (const v of rawValues) {
    const bv = BigInt(v);
    if (bv < minW) minW = bv;
    if (bv > maxW) maxW = bv;
    sumW += bv;
  }
  return Number(100n * BigInt(rawValues.length) * (maxW - minW)) / Number(sumW);
}

function isWithin15PctExact(rawWindowP50s: readonly number[]): boolean {
  if (rawWindowP50s.length <= 1) return true;
  let minW = BigInt(rawWindowP50s[0]!);
  let maxW = minW;
  let sumW = 0n;
  for (const v of rawWindowP50s) {
    const bv = BigInt(v);
    if (bv < minW) minW = bv;
    if (bv > maxW) maxW = bv;
    sumW += bv;
  }
  return 100n * BigInt(rawWindowP50s.length) * (maxW - minW) < 15n * sumW;
}

function iqrRatioPctFromRaw(rawValues: readonly number[]): number {
  if (rawValues.length <= 1) return 0;
  const q1 = BigInt(nearestRank(rawValues, 25));
  const q3 = BigInt(nearestRank(rawValues, 75));
  const med = BigInt(nearestRank(rawValues, 50));
  return Number(100n * (q3 - q1)) / Number(med);
}

function stampedByteStats(frames: readonly OutboundFrame[]): { count: number; minBytes: number; meanBytes: number; maxBytes: number } {
  let minBytes = Number.MAX_SAFE_INTEGER;
  let maxBytes = 0;
  let total = 0n;
  for (const f of frames) {
    const len = Buffer.byteLength(JSON.stringify({ ...f, [SEQ_FIELD]: 1 }), "utf8");
    if (len < minBytes) minBytes = len;
    if (len > maxBytes) maxBytes = len;
    total += BigInt(len);
  }
  return { count: frames.length, minBytes, meanBytes: Number(total) / frames.length, maxBytes };
}

function buildDeltaPool(rng: () => number): OutboundFrame[] {
  const ascii = "abcdefghijklmnopqrstuvwxyz0123456789 _-.,:;";
  const cjk = "流式事件网关重放缓冲测试数据节点帧序号验证";
  const emojis = ["🙂", "🚀", "✨", "🔧", "📦"];
  const pool: OutboundFrame[] = [];
  for (let i = 0; i < FRAME_POOL_SIZE; i += 1) {
    const targetUnits = 95 + Math.floor(rng() * 35);
    let delta = "";
    for (let j = 0; j < targetUnits; j += 1) {
      const r = rng();
      if (r < 0.7) delta += ascii[Math.floor(rng() * ascii.length)]!;
      else if (r < 0.9) delta += cjk[Math.floor(rng() * cjk.length)]!;
      else delta += emojis[Math.floor(rng() * emojis.length)]!;
    }
    pool.push(notificationFrame("item/agentMessage/delta", {
      threadId: "thr-bench-001",
      turnId: "turn-bench-001",
      itemId: "item-bench-001",
      delta,
    }));
  }
  return pool;
}

function buildStatusBroadcastPool(rng: () => number): {
  frames: OutboundFrame[];
  variants: { busy: number; waitingApproval: number; waitingInput: number; released: number };
} {
  const frames: OutboundFrame[] = [];
  const variants = { busy: 0, waitingApproval: 0, waitingInput: 0, released: 0 };
  const baseTsSec = 1775815200;
  for (let i = 0; i < FRAME_POOL_SIZE; i += 1) {
    const threadIndex = String((i % 64) + 1).padStart(3, "0");
    const threadId = `thr-bench-${threadIndex}`;
    const updatedAt = baseTsSec + (i % 3600);
    const mtimeMs = updatedAt * 1000 + Math.floor(rng() * 1000);
    const size = 4096 + Math.floor(rng() * 65_536);
    const pid = 42_001 + (i % 64);
    const pick = Math.floor(rng() * 4);
    const common = { threadId, transcriptRevision: `v1:${size}:${mtimeMs}`, transcriptUpdatedAt: mtimeMs, updatedAt };
    if (pick === 0) {
      variants.busy += 1;
      frames.push(notificationFrame("thread/status/changed", {
        ...common,
        status: { type: "active", activeFlags: [] },
        canAcceptDirectInput: false,
        claudeOwner: { pid, entrypoint: "cli", kind: "cli", status: "busy", version: "2.1.296", statusUpdatedAt: mtimeMs },
        externalActivity: "busy",
        externalSyncReason: "ownership",
      }));
    } else if (pick === 1) {
      variants.waitingApproval += 1;
      frames.push(notificationFrame("thread/status/changed", {
        ...common,
        status: { type: "active", activeFlags: ["waitingOnApproval"] },
        canAcceptDirectInput: false,
        claudeOwner: { pid, entrypoint: "cli", kind: "cli", status: "waiting", waitingKind: "permission", version: "2.1.296", statusUpdatedAt: mtimeMs },
        externalActivity: "waiting",
        externalSyncReason: "ownership",
      }));
    } else if (pick === 2) {
      variants.waitingInput += 1;
      frames.push(notificationFrame("thread/status/changed", {
        ...common,
        status: { type: "active", activeFlags: ["waitingOnUserInput"] },
        canAcceptDirectInput: false,
        claudeOwner: { pid, entrypoint: "cli", kind: "cli", status: "waiting", waitingKind: "input", version: "2.1.296", statusUpdatedAt: mtimeMs },
        externalActivity: "waiting",
        externalSyncReason: "ownership",
      }));
    } else {
      variants.released += 1;
      frames.push(notificationFrame("thread/status/changed", {
        ...common,
        status: { type: "notLoaded" },
        canAcceptDirectInput: true,
        claudeOwner: null,
        externalActivity: "idle",
        externalSyncReason: "released",
      }));
    }
  }
  return { frames, variants };
}

interface BatchRecord {
  batchIndex: number;
  innerOps: number;
  windowElapsedNs: number[];
  windowDurationNsMin: number;
  windowDurationNsMedian: number;
  windowDurationNsMax: number;
  meanNsPerOp: number;
  p50NsPerOp: number;
  p95NsPerOp: number;
  minNsPerOp: number;
  maxNsPerOp: number;
  allocHeapDeltaBytes: number;
  retainedHeapDeltaBytes: number;
  deliveredCount: number;
  checksum: number;
}

function summarizeBatch(
  batchIndex: number,
  innerOps: number,
  windowElapsedNs: number[],
  allocHeapDeltaBytes: number,
  retainedHeapDeltaBytes: number,
  deliveredCount: number,
  checksum: number,
): BatchRecord {
  const minW = Math.min(...windowElapsedNs);
  const medW = nearestRank(windowElapsedNs, 50);
  const p95W = nearestRank(windowElapsedNs, 95);
  const maxW = Math.max(...windowElapsedNs);
  return {
    batchIndex,
    innerOps,
    windowElapsedNs,
    windowDurationNsMin: minW,
    windowDurationNsMedian: medW,
    windowDurationNsMax: maxW,
    meanNsPerOp: meanFromRawNs(windowElapsedNs, innerOps),
    p50NsPerOp: medW / innerOps,
    p95NsPerOp: p95W / innerOps,
    minNsPerOp: minW / innerOps,
    maxNsPerOp: maxW / innerOps,
    allocHeapDeltaBytes,
    retainedHeapDeltaBytes,
    deliveredCount,
    checksum: checksum | 0,
  };
}

function summarizeScenario(batches: readonly BatchRecord[], innerOps: number, gateBatches: readonly number[]) {
  const rawP50s = batches.map((b) => nearestRank(b.windowElapsedNs, 50));
  const rawP95s = batches.map((b) => nearestRank(b.windowElapsedNs, 95));
  const pooledRaw = batches.flatMap((b) => b.windowElapsedNs);
  const gateIdx = gateBatches.map((g) => g - 1);
  const gateP50s = gateIdx.map((i) => rawP50s[i]!);
  const gateP95s = gateIdx.map((i) => rawP95s[i]!);
  const gatePooled = gateIdx.flatMap((i) => batches[i]!.windowElapsedNs);
  const within15Pct = isWithin15PctExact(gateP50s);
  return {
    allBatches: {
      batchCount: batches.length,
      medianOfBatchP50NsPerOp: nearestRank(rawP50s, 50) / innerOps,
      meanOfBatchP50NsPerOp: meanFromRawNs(rawP50s, innerOps),
      pooledP50NsPerOp: nearestRank(pooledRaw, 50) / innerOps,
      pooledP95NsPerOp: nearestRank(pooledRaw, 95) / innerOps,
      p50SpreadPct: spreadPctFromRaw(rawP50s),
      p95SpreadPct: spreadPctFromRaw(rawP95s),
      p50IqrRatioPct: iqrRatioPctFromRaw(rawP50s),
      medianAllocHeapDeltaBytes: nearestRank(batches.map((b) => b.allocHeapDeltaBytes), 50),
      medianRetainedHeapDeltaBytes: nearestRank(batches.map((b) => b.retainedHeapDeltaBytes), 50),
    },
    gateSubset: {
      batchIndices: [...gateBatches],
      batchCount: gateBatches.length,
      medianOfBatchP50NsPerOp: nearestRank(gateP50s, 50) / innerOps,
      meanOfBatchP50NsPerOp: meanFromRawNs(gateP50s, innerOps),
      pooledP50NsPerOp: nearestRank(gatePooled, 50) / innerOps,
      pooledP95NsPerOp: nearestRank(gatePooled, 95) / innerOps,
      p50SpreadPct: spreadPctFromRaw(gateP50s),
      p95SpreadPct: spreadPctFromRaw(gateP95s),
      within15Pct,
    },
  };
}

function executeScenario(
  spec: ScenarioSpec,
  deltaPool: readonly OutboundFrame[],
  statusPool: readonly OutboundFrame[],
  batchIndex: number,
  samples: number,
  warmupOnly: boolean,
): BatchRecord | null {
  const mask = FRAME_POOL_SIZE - 1;
  const runOps = warmupOnly ? spec.warmupOps : spec.innerOps;
  let stepFn: () => void;
  let verifyPost: (totalOps: number) => { delivered: number; checksum: number };

  if (spec.group === "push") {
    const ring = new ReplayRing(RING_MAX_FRAMES, RING_MAX_BYTES);
    for (let i = 0; i < spec.initialPushedFrames; i += 1) ring.push(deltaPool[i & mask]!);
    let cursor = spec.initialPushedFrames;
    let acc = 0;
    stepFn = () => {
      const entry = ring.push(deltaPool[cursor++ & mask]!);
      acc = (acc + entry.bytes + entry.seq) | 0;
    };
    verifyPost = (totalOps) => {
      if (ring.currentSeq !== spec.initialPushedFrames + totalOps) throw new Error("push currentSeq mismatch");
      if (ring.currentSeq - ring.floorSeq !== RING_MAX_FRAMES - 1) throw new Error("push ring window not full");
      return { delivered: totalOps, checksum: acc };
    };
  } else if (spec.group === "replay" || spec.group === "replay_wrapped") {
    const ring = new ReplayRing(RING_MAX_FRAMES, RING_MAX_BYTES);
    for (let i = 0; i < spec.initialPushedFrames; i += 1) ring.push(deltaPool[i & mask]!);
    const replayCursor = spec.cursor!;
    const expectedK = spec.expectedReturnedFrames!;
    // 计时外完整校验返回切片连续性与跨界位置（2048 -> 2049）。
    const pre = ring.replayFrom(replayCursor);
    if (!pre.ok || pre.frames.length !== expectedK) throw new Error(`${spec.name}: preflight length mismatch`);
    for (let i = 0; i < expectedK; i += 1) {
      if (pre.frames[i]!.seq !== replayCursor + 1 + i) throw new Error(`${spec.name}: preflight seq gap`);
    }
    if (spec.wrapped) {
      const hasBoundary = pre.frames.some((e, idx) => e.seq === 2048 && pre.frames[idx + 1]?.seq === 2049);
      if (!hasBoundary) throw new Error(`${spec.name}: missing 2048->2049 wrap boundary`);
    }
    let acc = 0;
    stepFn = () => {
      const r = ring.replayFrom(replayCursor);
      if (!r.ok) throw new Error(`${spec.name}: unexpected drift`);
      const len = r.frames.length;
      acc = (acc + len + r.frames[0]!.seq + r.frames[len >>> 1]!.bytes + r.frames[len - 1]!.seq) | 0;
    };
    verifyPost = (totalOps) => ({ delivered: totalOps * expectedK, checksum: acc });
  } else {
    const sessionCount = spec.sessionCount!;
    const registry = new SessionRegistry();
    const states: Array<{ initialSeq: number; delivered: number; lastSeq: number; checksum: number; lastFrame: OutboundFrame | undefined; lastLine: string | undefined }> = [];
    for (let k = 0; k < sessionCount; k += 1) {
      const { session } = registry.resolve(`bench-session-${k}`);
      const initialSeq = spec.initialPushedFrames + k; // 错位初始序号，验证逐会话独立递增
      for (let i = 0; i < initialSeq; i += 1) session.ring.push(statusPool[i & mask]!);
      const st = { initialSeq, delivered: 0, lastSeq: 0, checksum: 0, lastFrame: undefined as OutboundFrame | undefined, lastLine: undefined as string | undefined };
      const sink: BenchFrameSink = spec.sinkMode === "serialize"
        ? (frame, preSerializedLine) => {
          const line = preSerializedLine ?? `${JSON.stringify(frame)}\n`;
          st.delivered += 1;
          st.lastSeq = Number(frame[SEQ_FIELD] ?? 0);
          st.checksum = (st.checksum + line.length + line.charCodeAt(line.length - 1) + st.lastSeq) | 0;
          st.lastFrame = frame;
          st.lastLine = line;
        }
        : (frame) => {
          st.delivered += 1;
          st.lastSeq = Number(frame[SEQ_FIELD] ?? 0);
          st.checksum = (st.checksum + st.lastSeq) | 0;
          st.lastFrame = frame;
        };
      session.attach(undefined, sink, false);
      states.push(st);
    }
    let idx = 0;
    stepFn = () => {
      registry.publishAll(statusPool[idx++ & mask]!);
    };
    verifyPost = (totalOps) => {
      let delivered = 0;
      let acc = 0;
      for (const st of states) {
        if (st.delivered !== totalOps) throw new Error(`${spec.name}: session delivered mismatch`);
        if (st.lastSeq !== st.initialSeq + totalOps) throw new Error(`${spec.name}: session seq mismatch`);
        if (spec.sinkMode === "serialize") {
          if (!st.lastLine || !st.lastLine.endsWith("\n")) throw new Error(`${spec.name}: missing trailing LF`);
          const parsed = JSON.parse(st.lastLine) as Record<string, unknown>;
          if (parsed.jsonrpc !== "2.0" || parsed.method !== "thread/status/changed" || parsed[SEQ_FIELD] !== st.lastSeq) {
            throw new Error(`${spec.name}: NDJSON verification failed`);
          }
          const params = parsed.params as Record<string, unknown> | undefined;
          if (!params || typeof params.threadId !== "string" || !params.threadId.startsWith("thr-bench-")) {
            throw new Error(`${spec.name}: missing synthetic threadId`);
          }
        }
        delivered += st.delivered;
        acc = (acc + st.checksum) | 0;
      }
      return { delivered, checksum: acc };
    };
  }

  if (warmupOnly) {
    for (let i = 0; i < runOps; i += 1) stepFn();
    verifyPost(runOps);
    return null;
  }

  Bun.gc(true);
  const heapBefore = process.memoryUsage().heapUsed;
  const windowElapsedNs: number[] = [];
  for (let s = 0; s < samples; s += 1) {
    const t0 = nowNs();
    for (let i = 0; i < runOps; i += 1) stepFn();
    const dt = nowNs() - t0;
    if (dt <= 0n || dt > BigInt(Number.MAX_SAFE_INTEGER)) {
      throw new Error(`${spec.name}: invalid elapsedNs ${dt.toString()}`);
    }
    windowElapsedNs.push(Number(dt));
  }
  const heapAfterBeforeGc = process.memoryUsage().heapUsed;
  Bun.gc(true);
  const heapAfterGc = process.memoryUsage().heapUsed;
  const { delivered, checksum } = verifyPost(samples * runOps);
  return summarizeBatch(batchIndex, runOps, windowElapsedNs, heapAfterBeforeGc - heapBefore, heapAfterGc - heapBefore, delivered, checksum);
}

function formatCompactJson(payload: unknown): string {
  return `${JSON.stringify(payload, null, 2).replace(
    /("windowElapsedNs": )\[\n([\s\S]*?)\n(\s*)\]/g,
    (_, prefix: string, body: string) => `${prefix}[${body.replace(/\s+/g, "")}]`,
  )}\n`;
}

/** 同步循环写完整个 UTF-8 缓冲，避免严格失败立即退出时截断 >64 KiB 的管道 stdout。 */
function writeAllSync(fd: number, text: string): void {
  const buf = Buffer.from(text, "utf8");
  let offset = 0;
  while (offset < buf.length) {
    try {
      const written = writeSync(fd, buf, offset, buf.length - offset);
      if (written <= 0) throw new Error(`short write to fd ${fd}`);
      offset += written;
    } catch (err) {
      const code = (err as NodeJS.ErrnoException | undefined)?.code;
      if (code === "EAGAIN" || code === "EINTR" || code === "EWOULDBLOCK") {
        Bun.sleepSync(1);
        continue;
      }
      throw err;
    }
  }
}

function writeOut(jsonOut: string | undefined, payload: unknown): void {
  const serialized = formatCompactJson(payload);
  if (jsonOut) {
    mkdirSync(path.dirname(path.resolve(jsonOut)), { recursive: true });
    writeFileSync(jsonOut, serialized, "utf8");
  } else {
    writeAllSync(1, serialized);
  }
}

function main(): void {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.selfTestProbe) {
    runSelfTestProbe();
    return;
  }
  const repoRoot = path.resolve(import.meta.dir, "../../..");
  const gitBefore = readGitState(repoRoot);
  const hostLoadBefore: HostLoadPoint = opts.selfTestGate
    ? { loadAvg1m: 0.5, hasCodexExec: false, hasXcodebuild: false }
    : sampleHostLoad();
  const batches = opts.selfTestGate ? 5 : opts.batches;
  const samples = opts.selfTestGate ? 40 : opts.samples;
  const seed = opts.selfTestGate ? DEFAULT_SEED : opts.seed;
  const gateBatches = batches >= 3 ? [1, 2, 3] : Array.from({ length: batches }, (_, i) => i + 1);

  const rng = mulberry32(seed);
  const deltaPool = buildDeltaPool(rng);
  const statusBuilt = buildStatusBroadcastPool(rng);
  const deltaStats = stampedByteStats(deltaPool);
  const statusStats = { ...stampedByteStats(statusBuilt.frames), variants: statusBuilt.variants };

  const scenarios: Record<string, unknown> = {};
  const exceededScenarios: string[] = [];

  if (opts.selfTestGate) {
    for (const spec of SCENARIO_SPECS) {
      const p50Pattern = spec.name === "publishAll_noop_n16"
        ? [111, 120, 129, 120, 120] // 数学上恰好 15.0%（浮点误算 14.999999999999996）
        : [1000, 1010, 1020, 1005, 1015];
      const batchRecords = p50Pattern.map((w, idx) => {
        const ws = Array.from({ length: samples }, () => w);
        const mult = spec.expectedReturnedFrames ?? spec.sessionCount ?? 1;
        return summarizeBatch(idx + 1, spec.innerOps, ws, 0, 0, samples * spec.innerOps * mult, ((idx + 1) * w) | 0);
      });
      const summary = summarizeScenario(batchRecords, spec.innerOps, gateBatches);
      if (!summary.gateSubset.within15Pct) exceededScenarios.push(spec.name);
      scenarios[spec.name] = {
        group: spec.group, payloadKind: spec.payloadKind, wrapped: spec.wrapped,
        initialPushedFrames: spec.initialPushedFrames, cursor: spec.cursor,
        expectedReturnedFrames: spec.expectedReturnedFrames, sessionCount: spec.sessionCount,
        sinkMode: spec.sinkMode, warmupOps: spec.warmupOps, innerOps: spec.innerOps,
        samplesPerBatch: samples, batches: batchRecords, summary,
      };
    }
  } else {
    // 全局预热轮（降低早期 JIT 分层编译抖动，不宣称证明 FTL）
    for (const spec of SCENARIO_SPECS) {
      executeScenario(spec, deltaPool, statusBuilt.frames, 0, samples, true);
    }
    const perScenario = new Map<string, BatchRecord[]>();
    for (const spec of SCENARIO_SPECS) perScenario.set(spec.name, []);
    for (let b = 1; b <= batches; b += 1) {
      for (const spec of SCENARIO_SPECS) {
        const rec = executeScenario(spec, deltaPool, statusBuilt.frames, b, samples, false)!;
        perScenario.get(spec.name)!.push(rec);
      }
    }
    for (const spec of SCENARIO_SPECS) {
      const batchRecords = perScenario.get(spec.name)!;
      const summary = summarizeScenario(batchRecords, spec.innerOps, gateBatches);
      if (!summary.gateSubset.within15Pct) exceededScenarios.push(spec.name);
      scenarios[spec.name] = {
        group: spec.group, payloadKind: spec.payloadKind, wrapped: spec.wrapped,
        initialPushedFrames: spec.initialPushedFrames, cursor: spec.cursor,
        expectedReturnedFrames: spec.expectedReturnedFrames, sessionCount: spec.sessionCount,
        sinkMode: spec.sinkMode, warmupOps: spec.warmupOps, innerOps: spec.innerOps,
        samplesPerBatch: samples, batches: batchRecords, summary,
      };
    }
  }

  const hostLoadAfter: HostLoadPoint = opts.selfTestGate
    ? { loadAvg1m: 0.5, hasCodexExec: false, hasXcodebuild: false }
    : sampleHostLoad();
  const idlePassed =
    hostLoadBefore.loadAvg1m < MAX_BEFORE_LOAD_AVG_1M
    && hostLoadAfter.loadAvg1m < MAX_AFTER_LOAD_AVG_1M
    && !hostLoadBefore.hasCodexExec && !hostLoadBefore.hasXcodebuild
    && !hostLoadAfter.hasCodexExec && !hostLoadAfter.hasXcodebuild;
  const gitAfter = readGitState(repoRoot);
  const eligibleForOfficialBaseline =
    !opts.selfTestGate
    && !opts.allowBusy
    && !gitBefore.dirty && !gitAfter.dirty
    && gitBefore.sha === gitAfter.sha
    && process.platform === "darwin"
    && Bun.version === PINNED_BUN
    && seed === DEFAULT_SEED
    && batches === 5 && samples === 40
    && gateBatches.length === 3 && gateBatches[0] === 1 && gateBatches[1] === 2 && gateBatches[2] === 3
    && idlePassed
    && exceededScenarios.length === 0;
  const payload = {
    schemaVersion: 1,
    benchmark: "appserver-kit.replay-ring",
    timestampUtc: new Date().toISOString(),
    gitCommitShaBefore: gitBefore.sha,
    gitCommitShaAfter: gitAfter.sha,
    worktreeDirtyBefore: gitBefore.dirty,
    worktreeDirtyAfter: gitAfter.dirty,
    eligibleForOfficialBaseline,
    hostLoad: {
      allowBusyFlag: opts.allowBusy,
      before: hostLoadBefore,
      after: hostLoadAfter,
      idleGate: {
        maxBeforeLoadAvg1m: MAX_BEFORE_LOAD_AVG_1M,
        maxAfterLoadAvg1m: MAX_AFTER_LOAD_AVG_1M,
        requireNoCodexExec: true,
        requireNoXcodebuild: true,
        passed: idlePassed,
      },
    },
    environment: {
      bunVersion: Bun.version,
      platform: process.platform,
      arch: process.arch,
      cpuModel: os.cpus()[0]?.model ?? "unknown",
    },
    config: {
      seed,
      batches,
      gateBatches,
      samplesPerBatch: samples,
      ringMaxFrames: RING_MAX_FRAMES,
      ringMaxBytes: RING_MAX_BYTES,
      framePoolSize: FRAME_POOL_SIZE,
      scenarioOrder: SCENARIO_SPECS.map((s) => s.name),
    },
    pools: { delta: deltaStats, statusBroadcast: statusStats },
    scenarios,
    stability: {
      thresholdPct: 15,
      operator: "<",
      metric: "exact_bigint_gate_p50_spread_pct",
      gateBatches,
      allWithinThreshold: exceededScenarios.length === 0,
      exceededScenarios,
    },
  };

  // 严格模式失败时也先落盘完整合法原始数据，再退出 1。
  writeOut(opts.jsonOut, payload);
  if (opts.jsonOut) {
    writeAllSync(
      1,
      `bench-ring: batches=${batches} samples=${samples} gate=[${gateBatches.join(",")}] allWithin15Pct=${exceededScenarios.length === 0}\n`,
    );
  }
  if ((opts.strictVariance || opts.selfTestGate) && exceededScenarios.length > 0) {
    writeAllSync(2, `ERROR_CODE=RING_VARIANCE_THRESHOLD_EXCEEDED exceeded=${exceededScenarios.join(",")}\n`);
    process.exit(1);
  }
}

main();
