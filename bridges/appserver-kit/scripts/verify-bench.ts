#!/usr/bin/env bun
/**
 * M0.2 单一可复用双 JSON 外部契约校验、BigInt 精确门禁与 PR 正文/编号评论生成器。
 * 退出码：0=通过，1=契约/白名单/重算/资格失败，2=参数或文件错误，3=精确 BigInt 波动超标。
 */
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";

const PINNED_BUN = "1.2.22";
const OFFICIAL_SEED = 20260410;
const MIN_BINARY_BYTES = 10 * 1024 * 1024;
const MAX_BODY_CHARS = 60_000;
const MAX_COMMENT_CHARS = 50_000;
const CHUNK_PAYLOAD_CHARS = 44_000;

type AdapterKey = "claude" | "agy";
const MODES = ["version", "capabilities", "socket"] as const;
const METRIC_KEYS = ["versionMs", "capabilitiesMs", "socketReadyMs", "initializeReadyMs"] as const;
const EXPECTED_SCENARIOS = [
  { name: "push_full_2048", group: "push", payloadKind: "item/agentMessage/delta", wrapped: false, init: 2048, cursor: null, ret: null, sess: null, sink: null, warm: 30_000, inner: 1000 },
  { name: "replay_tail_2038", group: "replay", payloadKind: "item/agentMessage/delta", wrapped: false, init: 2048, cursor: 2038, ret: 10, sess: null, sink: null, warm: 3000, inner: 500 },
  { name: "replay_mid_1024", group: "replay", payloadKind: "item/agentMessage/delta", wrapped: false, init: 2048, cursor: 1024, ret: 1024, sess: null, sink: null, warm: 3000, inner: 300 },
  { name: "replay_large_10", group: "replay", payloadKind: "item/agentMessage/delta", wrapped: false, init: 2048, cursor: 10, ret: 2038, sess: null, sink: null, warm: 3000, inner: 300 },
  { name: "replay_wrapped_tail_10", group: "replay_wrapped", payloadKind: "item/agentMessage/delta", wrapped: true, init: 2053, cursor: 2043, ret: 10, sess: null, sink: null, warm: 3000, inner: 500 },
  { name: "replay_wrapped_mid_1024", group: "replay_wrapped", payloadKind: "item/agentMessage/delta", wrapped: true, init: 2053, cursor: 1029, ret: 1024, sess: null, sink: null, warm: 3000, inner: 300 },
  { name: "replay_wrapped_large_2038", group: "replay_wrapped", payloadKind: "item/agentMessage/delta", wrapped: true, init: 2053, cursor: 15, ret: 2038, sess: null, sink: null, warm: 3000, inner: 300 },
  { name: "publishAll_noop_n1", group: "publishAll_noop", payloadKind: "thread/status/changed", wrapped: false, init: 2048, cursor: null, ret: null, sess: 1, sink: "noop", warm: 20_000, inner: 1000 },
  { name: "publishAll_noop_n4", group: "publishAll_noop", payloadKind: "thread/status/changed", wrapped: false, init: 2048, cursor: null, ret: null, sess: 4, sink: "noop", warm: 6000, inner: 250 },
  { name: "publishAll_noop_n16", group: "publishAll_noop", payloadKind: "thread/status/changed", wrapped: false, init: 2048, cursor: null, ret: null, sess: 16, sink: "noop", warm: 2000, inner: 100 },
  { name: "publishAll_serialize_n1", group: "publishAll_serialize", payloadKind: "thread/status/changed", wrapped: false, init: 2048, cursor: null, ret: null, sess: 1, sink: "serialize", warm: 20_000, inner: 1000 },
  { name: "publishAll_serialize_n4", group: "publishAll_serialize", payloadKind: "thread/status/changed", wrapped: false, init: 2048, cursor: null, ret: null, sess: 4, sink: "serialize", warm: 6000, inner: 250 },
  { name: "publishAll_serialize_n16", group: "publishAll_serialize", payloadKind: "thread/status/changed", wrapped: false, init: 2048, cursor: null, ret: null, sess: 16, sink: "serialize", warm: 2000, inner: 100 },
] as const;

class VerifyError extends Error {
  constructor(readonly code: string, message: string, readonly exitCode = 1) {
    super(message);
  }
}

const isObj = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);
const isPosInt = (v: unknown): v is number => typeof v === "number" && Number.isSafeInteger(v) && v > 0;
const isNonNegInt = (v: unknown): v is number => typeof v === "number" && Number.isSafeInteger(v) && v >= 0;
const isSignedInt = (v: unknown): v is number => typeof v === "number" && Number.isSafeInteger(v);
const isPosFloat = (v: unknown): v is number => typeof v === "number" && Number.isFinite(v) && v > 0;
const isNonNegFloat = (v: unknown): v is number => typeof v === "number" && Number.isFinite(v) && v >= 0;
const isHex = (v: unknown, len: number): v is string => typeof v === "string" && new RegExp(`^[0-9a-f]{${len}}$`).test(v);
const isBool = (v: unknown): v is boolean => typeof v === "boolean";
const isStr = (v: unknown): v is string => typeof v === "string" && v.length > 0;
const approx = (a: number, b: number, rel = 1e-9): boolean => Math.abs(a - b) <= rel * Math.max(1, Math.abs(b));
const sha256Text = (s: string): string => createHash("sha256").update(s, "utf8").digest("hex");

function exactKeys(o: unknown, allowed: readonly string[], label: string): Record<string, unknown> {
  if (!isObj(o)) throw new VerifyError("TYPE_VIOLATION", `${label}: 必须为对象`);
  const set = new Set(allowed);
  for (const k of Object.keys(o)) if (!set.has(k)) throw new VerifyError("SCHEMA_KEY_MISMATCH", `${label}: 白名单外字段 "${k}"`);
  for (const k of allowed) if (!Object.prototype.hasOwnProperty.call(o, k)) throw new VerifyError("SCHEMA_KEY_MISMATCH", `${label}: 缺少字段 "${k}"`);
  return o;
}

function nrank(vals: readonly number[], p: number): number {
  const s = [...vals].sort((a, b) => a - b);
  return s[Math.max(0, Math.min(s.length - 1, Math.ceil((p / 100) * s.length) - 1))]!;
}
function sumBig(vals: readonly number[]): bigint {
  let t = 0n;
  for (const v of vals) t += BigInt(v);
  return t;
}
function spreadRaw(vals: readonly number[]): number {
  if (vals.length <= 1) return 0;
  let mn = BigInt(vals[0]!), mx = mn, sm = 0n;
  for (const v of vals) { const b = BigInt(v); if (b < mn) mn = b; if (b > mx) mx = b; sm += b; }
  return Number(100n * BigInt(vals.length) * (mx - mn)) / Number(sm);
}
function within15Exact(rawP50s: readonly number[]): boolean {
  if (rawP50s.length <= 1) return true;
  let mn = BigInt(rawP50s[0]!), mx = mn, sm = 0n;
  for (const v of rawP50s) { const b = BigInt(v); if (b < mn) mn = b; if (b > mx) mx = b; sm += b; }
  return 100n * BigInt(rawP50s.length) * (mx - mn) < 15n * sm;
}
function iqrRatioRaw(vals: readonly number[]): number {
  if (vals.length <= 1) return 0;
  return Number(100n * (BigInt(nrank(vals, 75)) - BigInt(nrank(vals, 25)))) / Number(BigInt(nrank(vals, 50)));
}
function parseJsonStrict(raw: string, label: string): unknown {
  if (!raw.trim()) throw new VerifyError("EMPTY_INPUT", `${label}: 空输入`);
  try { return JSON.parse(raw); } catch { throw new VerifyError("INVALID_JSON", `${label}: 非法 JSON`); }
}

interface RingContract {
  official: boolean; seed?: number; batches: number; samples: number; gateBatches: number[];
  allowDirty: boolean; allowNonStrict: boolean; expectedHead?: string; expectExceeded?: string[];
}
interface ColdstartContract {
  official: boolean; adapters: AdapterKey[]; runs: number; warmup: number; rssRuns: number;
  allowDirty: boolean; expectedHead?: string;
}

interface RingRow {
  name: string; innerOps: number; medP50: number; pooledP95: number;
  gateSpread: number; allSpread: number; iqrPct: number; winMinNs: number; winMaxNs: number; within15: boolean;
}

function validateRing(raw: string, c: RingContract): { sha: string; env: Record<string, string>; rows: RingRow[]; exceeded: string[] } {
  const root = exactKeys(parseJsonStrict(raw, "ring"), [
    "schemaVersion", "benchmark", "timestampUtc", "gitCommitShaBefore", "gitCommitShaAfter",
    "worktreeDirtyBefore", "worktreeDirtyAfter", "environment", "config", "pools", "scenarios", "stability",
  ], "ring");
  if (root.schemaVersion !== 1 || root.benchmark !== "appserver-kit.replay-ring" || !isStr(root.timestampUtc)) {
    throw new VerifyError("CONTRACT_MISMATCH", "ring: 头部字段无效");
  }
  if (!isHex(root.gitCommitShaBefore, 40) || !isHex(root.gitCommitShaAfter, 40)) throw new VerifyError("TYPE_VIOLATION", "ring: SHA 格式错误");
  if (root.gitCommitShaBefore !== root.gitCommitShaAfter) throw new VerifyError("SHA_DRIFT", "ring: 采样前后 HEAD 漂移");
  if (c.expectedHead && root.gitCommitShaBefore !== c.expectedHead) throw new VerifyError("CONTRACT_MISMATCH", "ring: HEAD 与 --expected-head 不符");
  if (!isBool(root.worktreeDirtyBefore) || !isBool(root.worktreeDirtyAfter)) throw new VerifyError("TYPE_VIOLATION", "ring: dirty 必须为布尔");
  if (!c.allowDirty && (root.worktreeDirtyBefore || root.worktreeDirtyAfter)) throw new VerifyError("CONTRACT_MISMATCH", "ring: 工作区非干净状态");

  const env = exactKeys(root.environment, ["bunVersion", "platform", "arch", "cpuModel"], "ring.environment");
  for (const k of ["bunVersion", "platform", "arch", "cpuModel"]) if (!isStr(env[k])) throw new VerifyError("TYPE_VIOLATION", `ring.environment.${k}`);
  if (c.official && env.bunVersion !== PINNED_BUN) throw new VerifyError("CONTRACT_MISMATCH", `ring: Bun 版本需为 ${PINNED_BUN}`);

  const cfg = exactKeys(root.config, ["seed", "batches", "gateBatches", "samplesPerBatch", "ringMaxFrames", "ringMaxBytes", "framePoolSize", "scenarioOrder"], "ring.config");
  if (!isNonNegInt(cfg.seed)) throw new VerifyError("TYPE_VIOLATION", "ring.config.seed");
  if (c.seed !== undefined && cfg.seed !== c.seed) throw new VerifyError("CONTRACT_MISMATCH", "ring: seed 不匹配");
  if (!isPosInt(cfg.batches) || !isPosInt(cfg.samplesPerBatch)) throw new VerifyError("TYPE_VIOLATION", "ring.config.batches/samples");
  if (cfg.batches !== c.batches || cfg.samplesPerBatch !== c.samples) throw new VerifyError("CONTRACT_MISMATCH", "ring: batches/samples 不匹配契约");
  if (cfg.ringMaxFrames !== 2048 || cfg.ringMaxBytes !== 16_777_216 || cfg.framePoolSize !== 4096) throw new VerifyError("CONTRACT_MISMATCH", "ring: 环配置常量不匹配");
  if (!Array.isArray(cfg.gateBatches) || JSON.stringify(cfg.gateBatches) !== JSON.stringify(c.gateBatches)) throw new VerifyError("CONTRACT_MISMATCH", "ring: gateBatches 不匹配");
  const expectedOrder = EXPECTED_SCENARIOS.map((s) => s.name);
  if (!Array.isArray(cfg.scenarioOrder) || JSON.stringify(cfg.scenarioOrder) !== JSON.stringify(expectedOrder)) throw new VerifyError("CONTRACT_MISMATCH", "ring: scenarioOrder 不匹配");

  const pools = exactKeys(root.pools, ["delta", "statusBroadcast"], "ring.pools");
  const dp = exactKeys(pools.delta, ["count", "minBytes", "meanBytes", "maxBytes"], "ring.pools.delta");
  if (dp.count !== 4096 || !isPosInt(dp.minBytes) || !isPosFloat(dp.meanBytes) || !isPosInt(dp.maxBytes) || dp.minBytes > dp.maxBytes) throw new VerifyError("TYPE_VIOLATION", "ring.pools.delta");
  const sp = exactKeys(pools.statusBroadcast, ["count", "minBytes", "meanBytes", "maxBytes", "variants"], "ring.pools.statusBroadcast");
  if (sp.count !== 4096 || !isPosInt(sp.minBytes) || !isPosFloat(sp.meanBytes) || !isPosInt(sp.maxBytes) || sp.minBytes > sp.maxBytes) throw new VerifyError("TYPE_VIOLATION", "ring.pools.statusBroadcast");
  const sv = exactKeys(sp.variants, ["busy", "waitingApproval", "waitingInput", "released"], "ring.pools.variants");
  if (!isNonNegInt(sv.busy) || !isNonNegInt(sv.waitingApproval) || !isNonNegInt(sv.waitingInput) || !isNonNegInt(sv.released) || sv.busy + sv.waitingApproval + sv.waitingInput + sv.released !== 4096) {
    throw new VerifyError("CONTRACT_MISMATCH", "ring: statusBroadcast variants 总数不为 4096");
  }

  const scMap = exactKeys(root.scenarios, expectedOrder, "ring.scenarios");
  const exceeded: string[] = [];
  const rows: RingRow[] = [];
  for (const spec of EXPECTED_SCENARIOS) {
    const sc = exactKeys(scMap[spec.name], [
      "group", "payloadKind", "wrapped", "initialPushedFrames", "cursor", "expectedReturnedFrames",
      "sessionCount", "sinkMode", "warmupOps", "innerOps", "samplesPerBatch", "batches", "summary",
    ], spec.name);
    if (!isPosInt(sc.innerOps) || !isPosInt(sc.warmupOps) || !isPosInt(sc.samplesPerBatch)) throw new VerifyError("TYPE_VIOLATION", `${spec.name}: 操作数必须为正安全整数`);
    if (sc.group !== spec.group || sc.payloadKind !== spec.payloadKind || sc.wrapped !== spec.wrapped || sc.initialPushedFrames !== spec.init
      || sc.cursor !== spec.cursor || sc.expectedReturnedFrames !== spec.ret || sc.sessionCount !== spec.sess
      || sc.sinkMode !== spec.sink || sc.warmupOps !== spec.warm || sc.innerOps !== spec.inner || sc.samplesPerBatch !== c.samples) {
      throw new VerifyError("CONTRACT_MISMATCH", `${spec.name}: 元数据与固定契约不符`);
    }
    if (!Array.isArray(sc.batches) || sc.batches.length !== c.batches) throw new VerifyError("CONTRACT_MISMATCH", `${spec.name}: 批数不符`);

    const rawP50s: number[] = [], rawP95s: number[] = [], rawBatches: number[][] = [], pooledRaw: number[] = [], allocs: number[] = [], rets: number[] = [];
    for (let i = 0; i < c.batches; i += 1) {
      const b = exactKeys(sc.batches[i], [
        "batchIndex", "innerOps", "windowElapsedNs", "windowDurationNsMin", "windowDurationNsMedian", "windowDurationNsMax",
        "meanNsPerOp", "p50NsPerOp", "p95NsPerOp", "minNsPerOp", "maxNsPerOp",
        "allocHeapDeltaBytes", "retainedHeapDeltaBytes", "deliveredCount", "checksum",
      ], `${spec.name}[${i}]`);
      if (!isPosInt(b.batchIndex) || b.batchIndex !== i + 1) throw new VerifyError("CONTRACT_MISMATCH", `${spec.name}[${i}]: batchIndex 错误`);
      if (!isPosInt(b.innerOps)) throw new VerifyError("TYPE_VIOLATION", `${spec.name}[${i}]: innerOps 必须为正安全整数`);
      if (b.innerOps !== spec.inner) throw new VerifyError("CONTRACT_MISMATCH", `${spec.name}[${i}]: innerOps 漂移`);
      if (!Array.isArray(b.windowElapsedNs) || b.windowElapsedNs.length !== c.samples) throw new VerifyError("CONTRACT_MISMATCH", `${spec.name}[${i}]: 窗口样本数不符`);
      const ws: number[] = [];
      for (const w of b.windowElapsedNs) {
        if (!isPosInt(w)) throw new VerifyError("TYPE_VIOLATION", `${spec.name}[${i}]: windowElapsedNs 含非法值`);
        ws.push(w);
      }
      if (!isSignedInt(b.allocHeapDeltaBytes) || !isSignedInt(b.retainedHeapDeltaBytes) || !isSignedInt(b.checksum)) {
        throw new VerifyError("TYPE_VIOLATION", `${spec.name}[${i}]: heap/checksum 必须为有符号安全整数`);
      }
      const mult = spec.ret ?? spec.sess ?? 1;
      if (!isPosInt(b.deliveredCount) || b.deliveredCount !== c.samples * spec.inner * mult) throw new VerifyError("CONTRACT_MISMATCH", `${spec.name}[${i}]: deliveredCount 不符`);
      const mn = Math.min(...ws), med = nrank(ws, 50), p95 = nrank(ws, 95), mx = Math.max(...ws);
      const mean = Number(sumBig(ws)) / (ws.length * spec.inner);
      if (b.windowDurationNsMin !== mn || b.windowDurationNsMedian !== med || b.windowDurationNsMax !== mx) throw new VerifyError("RECALC_MISMATCH", `${spec.name}[${i}]: 窗口时长汇总不符`);
      if (!isPosFloat(b.meanNsPerOp) || !isPosFloat(b.p50NsPerOp) || !isPosFloat(b.p95NsPerOp) || !isPosFloat(b.minNsPerOp) || !isPosFloat(b.maxNsPerOp)) throw new VerifyError("TYPE_VIOLATION", `${spec.name}[${i}]: 浮点统计非法`);
      if (!approx(b.meanNsPerOp, mean) || !approx(b.p50NsPerOp, med / spec.inner) || !approx(b.p95NsPerOp, p95 / spec.inner) || !approx(b.minNsPerOp, mn / spec.inner) || !approx(b.maxNsPerOp, mx / spec.inner)) {
        throw new VerifyError("RECALC_MISMATCH", `${spec.name}[${i}]: 批统计重算不一致`);
      }
      rawP50s.push(med); rawP95s.push(p95); rawBatches.push(ws); pooledRaw.push(...ws);
      allocs.push(b.allocHeapDeltaBytes); rets.push(b.retainedHeapDeltaBytes);
    }

    const sum = exactKeys(sc.summary, ["allBatches", "gateSubset"], `${spec.name}.summary`);
    const sa = exactKeys(sum.allBatches, [
      "batchCount", "medianOfBatchP50NsPerOp", "meanOfBatchP50NsPerOp", "pooledP50NsPerOp", "pooledP95NsPerOp",
      "p50SpreadPct", "p95SpreadPct", "p50IqrRatioPct", "medianAllocHeapDeltaBytes", "medianRetainedHeapDeltaBytes",
    ], `${spec.name}.allBatches`);
    const sg = exactKeys(sum.gateSubset, [
      "batchIndices", "batchCount", "medianOfBatchP50NsPerOp", "meanOfBatchP50NsPerOp",
      "pooledP50NsPerOp", "pooledP95NsPerOp", "p50SpreadPct", "p95SpreadPct", "within15Pct",
    ], `${spec.name}.gateSubset`);

    const gIdx = c.gateBatches.map((g) => g - 1);
    const gP50 = gIdx.map((i) => rawP50s[i]!);
    const gP95 = gIdx.map((i) => rawP95s[i]!);
    const gPooled = gIdx.flatMap((i) => rawBatches[i]!);
    const allMed = nrank(rawP50s, 50) / spec.inner;
    const allPool95 = nrank(pooledRaw, 95) / spec.inner;
    const allSp = spreadRaw(rawP50s);
    const iqr = iqrRatioRaw(rawP50s);
    const gSp = spreadRaw(gP50);
    const exactOk = within15Exact(gP50);

    if (sa.batchCount !== c.batches || !isPosFloat(sa.medianOfBatchP50NsPerOp) || !isPosFloat(sa.meanOfBatchP50NsPerOp)
      || !isPosFloat(sa.pooledP50NsPerOp) || !isPosFloat(sa.pooledP95NsPerOp)
      || !isNonNegFloat(sa.p50SpreadPct) || !isNonNegFloat(sa.p95SpreadPct) || !isNonNegFloat(sa.p50IqrRatioPct)
      || !approx(sa.medianOfBatchP50NsPerOp, allMed) || !approx(sa.meanOfBatchP50NsPerOp, Number(sumBig(rawP50s)) / (rawP50s.length * spec.inner))
      || !approx(sa.pooledP50NsPerOp, nrank(pooledRaw, 50) / spec.inner) || !approx(sa.pooledP95NsPerOp, allPool95)
      || !approx(sa.p50SpreadPct, allSp) || !approx(sa.p95SpreadPct, spreadRaw(rawP95s)) || !approx(sa.p50IqrRatioPct, iqr)
      || sa.medianAllocHeapDeltaBytes !== nrank(allocs, 50) || sa.medianRetainedHeapDeltaBytes !== nrank(rets, 50)) {
      throw new VerifyError("RECALC_MISMATCH", `${spec.name}: allBatches 重算不一致`);
    }
    if (!Array.isArray(sg.batchIndices) || JSON.stringify(sg.batchIndices) !== JSON.stringify(c.gateBatches) || sg.batchCount !== c.gateBatches.length
      || !isPosFloat(sg.medianOfBatchP50NsPerOp) || !isPosFloat(sg.meanOfBatchP50NsPerOp)
      || !isPosFloat(sg.pooledP50NsPerOp) || !isPosFloat(sg.pooledP95NsPerOp)
      || !isNonNegFloat(sg.p50SpreadPct) || !isNonNegFloat(sg.p95SpreadPct)
      || !approx(sg.medianOfBatchP50NsPerOp, nrank(gP50, 50) / spec.inner) || !approx(sg.meanOfBatchP50NsPerOp, Number(sumBig(gP50)) / (gP50.length * spec.inner))
      || !approx(sg.pooledP50NsPerOp, nrank(gPooled, 50) / spec.inner) || !approx(sg.pooledP95NsPerOp, nrank(gPooled, 95) / spec.inner)
      || !approx(sg.p50SpreadPct, gSp) || !approx(sg.p95SpreadPct, spreadRaw(gP95))) {
      throw new VerifyError("RECALC_MISMATCH", `${spec.name}: gateSubset 重算不一致`);
    }
    if (!isBool(sg.within15Pct) || sg.within15Pct !== exactOk) throw new VerifyError("RECALC_MISMATCH", `${spec.name}: within15Pct 与 BigInt 精确门禁不符`);
    if (!exactOk) exceeded.push(spec.name);
    rows.push({ name: spec.name, innerOps: spec.inner, medP50: allMed, pooledP95: allPool95, gateSpread: gSp, allSpread: allSp, iqrPct: iqr, winMinNs: Math.min(...pooledRaw), winMaxNs: Math.max(...pooledRaw), within15: exactOk });
  }

  const st = exactKeys(root.stability, ["thresholdPct", "operator", "metric", "gateBatches", "allWithinThreshold", "exceededScenarios"], "ring.stability");
  if (st.thresholdPct !== 15 || st.operator !== "<" || st.metric !== "exact_bigint_gate_p50_spread_pct" || JSON.stringify(st.gateBatches) !== JSON.stringify(c.gateBatches)) {
    throw new VerifyError("CONTRACT_MISMATCH", "ring.stability 元数据不符");
  }
  if (!isBool(st.allWithinThreshold) || st.allWithinThreshold !== (exceeded.length === 0) || !Array.isArray(st.exceededScenarios) || JSON.stringify(st.exceededScenarios) !== JSON.stringify(exceeded)) {
    throw new VerifyError("RECALC_MISMATCH", "ring.stability 顶层门禁标记与重算不符");
  }
  if (c.expectExceeded && JSON.stringify(exceeded) !== JSON.stringify(c.expectExceeded)) {
    throw new VerifyError("CONTRACT_MISMATCH", `ring: 预期超标 [${c.expectExceeded.join(",")}]，实际 [${exceeded.join(",")}]`);
  }
  if (!c.allowNonStrict && exceeded.length > 0) {
    throw new VerifyError("RING_VARIANCE_THRESHOLD_EXCEEDED", `前 ${c.gateBatches.length} 批精确 BigInt 波动 >= 15%: ${exceeded.join(",")}`, 3);
  }
  return { sha: root.gitCommitShaBefore, env: env as Record<string, string>, rows, exceeded };
}

function validateRssBlock(raw: unknown, expRuns: number, label: string, nullable: boolean): { median: number; max: number } | null {
  if (raw === null && nullable) return null;
  const o = exactKeys(raw, ["samples", "medianBytes", "maxBytes"], label);
  if (!Array.isArray(o.samples) || o.samples.length !== expRuns) throw new VerifyError("CONTRACT_MISMATCH", `${label}: RSS 样本数不符`);
  const vals: number[] = [];
  for (const v of o.samples) { if (!isPosInt(v)) throw new VerifyError("TYPE_VIOLATION", `${label}: RSS 必须为正安全整数字节`); vals.push(v); }
  const med = nrank(vals, 50), mx = Math.max(...vals);
  if (!isPosInt(o.medianBytes) || !isPosInt(o.maxBytes) || o.medianBytes !== med || o.maxBytes !== mx) throw new VerifyError("RECALC_MISMATCH", `${label}: RSS 汇总重算不符`);
  return { median: med, max: mx };
}

function validateColdstart(raw: string, c: ColdstartContract): Record<string, unknown> {
  const root = exactKeys(parseJsonStrict(raw, "coldstart"), [
    "schemaVersion", "benchmark", "timestampUtc", "gitCommitShaBefore", "gitCommitShaAfter",
    "worktreeDirtyBefore", "worktreeDirtyAfter", "eligibleForOfficialBaseline", "environment", "config", "adapters",
  ], "coldstart");
  if (root.schemaVersion !== 1 || root.benchmark !== "adapters.coldstart" || !isStr(root.timestampUtc)) throw new VerifyError("CONTRACT_MISMATCH", "coldstart: 头部无效");
  if (!isHex(root.gitCommitShaBefore, 40) || !isHex(root.gitCommitShaAfter, 40)) throw new VerifyError("TYPE_VIOLATION", "coldstart: SHA 无效");
  if (root.gitCommitShaBefore !== root.gitCommitShaAfter) throw new VerifyError("SHA_DRIFT", "coldstart: 采样前后 HEAD 漂移");
  if (c.expectedHead && root.gitCommitShaBefore !== c.expectedHead) throw new VerifyError("CONTRACT_MISMATCH", "coldstart: HEAD 与 --expected-head 不符");
  if (!isBool(root.worktreeDirtyBefore) || !isBool(root.worktreeDirtyAfter) || !isBool(root.eligibleForOfficialBaseline)) throw new VerifyError("TYPE_VIOLATION", "coldstart: 布尔字段类型错");
  if (!c.allowDirty && (root.worktreeDirtyBefore || root.worktreeDirtyAfter)) throw new VerifyError("CONTRACT_MISMATCH", "coldstart: 工作区非干净状态");

  const env = exactKeys(root.environment, ["os", "osVersion", "arch", "cpuModel", "bunVersion", "bunRevision", "rssTool"], "coldstart.env");
  for (const k of ["os", "osVersion", "arch", "cpuModel", "bunVersion", "bunRevision"]) if (!isStr(env[k])) throw new VerifyError("TYPE_VIOLATION", `coldstart.env.${k}`);
  if (env.rssTool !== "bsd_time_l" && env.rssTool !== "gnu_time_v") throw new VerifyError("CONTRACT_MISMATCH", "coldstart: rssTool 无效");
  if (c.official && env.bunVersion !== PINNED_BUN) throw new VerifyError("CONTRACT_MISMATCH", `coldstart: Bun 需为 ${PINNED_BUN}`);

  const cfg = exactKeys(root.config, ["runs", "warmup", "rssRuns", "pollMs", "timeoutMs", "rpcTimeoutMs", "socketPathLimitBytes", "modeOrder"], "coldstart.config");
  if (!isPosInt(cfg.runs) || !isNonNegInt(cfg.warmup) || !isPosInt(cfg.rssRuns) || !isPosFloat(cfg.pollMs) || !isPosInt(cfg.timeoutMs) || !isPosInt(cfg.rpcTimeoutMs)) throw new VerifyError("TYPE_VIOLATION", "coldstart.config");
  if (cfg.runs !== c.runs || cfg.warmup !== c.warmup || cfg.rssRuns !== c.rssRuns || cfg.socketPathLimitBytes !== 100 || JSON.stringify(cfg.modeOrder) !== JSON.stringify(MODES)) {
    throw new VerifyError("CONTRACT_MISMATCH", "coldstart.config 与契约不符");
  }

  const adapters = exactKeys(root.adapters, c.adapters, "coldstart.adapters");
  let derivedEligible = !root.worktreeDirtyBefore && !root.worktreeDirtyAfter && c.adapters.length === 2;
  for (const key of c.adapters) {
    const a = exactKeys(adapters[key], [
      "name", "version", "expectedVersion", "versionMatchesPackageJson", "bunVersionPinned", "bunVersionMatchesPinned",
      "bunRevision", "buildTarget", "lockfileSha256", "binaryLabel", "source", "reuseVerified", "diskCacheState",
      "buildDurationMs", "binarySizeBytes", "sha256Before", "sha256After", "declaredMethodCount", "verification", "metrics", "memory",
    ], `coldstart.${key}`);
    if (!isStr(a.name) || !isStr(a.version) || !isStr(a.expectedVersion) || !isStr(a.bunVersionPinned) || !isStr(a.bunRevision) || !isStr(a.buildTarget) || !isStr(a.binaryLabel)) {
      throw new VerifyError("TYPE_VIOLATION", `coldstart.${key}: 字符串字段非法`);
    }
    const validSources = ["compiled_isolated_run", "compiled_smoke_dirty", "reused_verified_cache", "diagnostic_explicit_path"];
    const validDiskStates = ["post_build_warm_page_cache", "reused_unpurged_page_cache", "diagnostic_unpurged_page_cache"];
    if (typeof a.source !== "string" || !validSources.includes(a.source)) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: source 非法`);
    if (typeof a.diskCacheState !== "string" || !validDiskStates.includes(a.diskCacheState)) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: diskCacheState 非法`);
    if (a.binaryLabel.includes("/Users/") || a.binaryLabel.includes("~/code/")) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: binaryLabel 含本机路径`);
    if (!isHex(a.lockfileSha256, 64) || !isHex(a.sha256Before, 64) || !isHex(a.sha256After, 64)) throw new VerifyError("TYPE_VIOLATION", `coldstart.${key}: sha256 非法`);
    if (a.sha256Before !== a.sha256After) throw new VerifyError("SHA_DRIFT", `coldstart.${key}: 二进制 SHA-256 漂移`);
    if (!isPosInt(a.binarySizeBytes) || a.binarySizeBytes < MIN_BINARY_BYTES) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: 二进制体积低于 10 MiB`);
    if (a.buildDurationMs !== null && !isPosFloat(a.buildDurationMs)) throw new VerifyError("TYPE_VIOLATION", `coldstart.${key}: buildDurationMs 非法`);
    if (!isBool(a.versionMatchesPackageJson) || !isBool(a.bunVersionMatchesPinned) || !isBool(a.reuseVerified)) throw new VerifyError("TYPE_VIOLATION", `coldstart.${key}: 布尔字段非法`);
    const minMethods = key === "claude" ? 17 : 15;
    if (!isPosInt(a.declaredMethodCount) || a.declaredMethodCount < minMethods) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: declaredMethodCount 不足`);
    const v = exactKeys(a.verification, [
      "magicHex", "shebangRejected", "sizeCheckPassed", "versionChecksPassed",
      "capabilitiesChecksPassed", "initializeRpcChecksPassed", "privateMethodHidden", "allGracefulExitZero",
    ], `coldstart.${key}.verification`);
    if (!isStr(v.magicHex)) throw new VerifyError("TYPE_VIOLATION", `coldstart.${key}.magicHex`);
    const allChecks = ["shebangRejected", "sizeCheckPassed", "versionChecksPassed", "capabilitiesChecksPassed", "initializeRpcChecksPassed", "privateMethodHidden", "allGracefulExitZero"]
      .every((bk) => { if (!isBool(v[bk])) throw new VerifyError("TYPE_VIOLATION", `coldstart.${key}.${bk}`); return v[bk] === true; });

    const metrics = exactKeys(a.metrics, METRIC_KEYS, `coldstart.${key}.metrics`);
    const parsedMetrics: Record<string, { warm: number[]; samp: number[] }> = {};
    for (const mk of METRIC_KEYS) {
      const m = exactKeys(metrics[mk], [
        "warmupSamplesMs", "firstRunMs", "runs", "samplesMs", "meanMs", "p50Ms", "p95Ms",
        "minMs", "maxMs", "iqrMs", "p95Rank1Based", "p95EqualsMax",
      ], `coldstart.${key}.${mk}`);
      if (!Array.isArray(m.warmupSamplesMs) || m.warmupSamplesMs.length !== c.warmup || !m.warmupSamplesMs.every(isPosFloat)) throw new VerifyError("TYPE_VIOLATION", `${key}.${mk}.warmupSamplesMs`);
      if (c.warmup === 0 ? m.firstRunMs !== null : (!isPosFloat(m.firstRunMs) || m.firstRunMs !== m.warmupSamplesMs[0])) throw new VerifyError("RECALC_MISMATCH", `${key}.${mk}.firstRunMs`);
      if (!isPosInt(m.runs) || m.runs !== c.runs) throw new VerifyError("CONTRACT_MISMATCH", `${key}.${mk}.runs`);
      if (!Array.isArray(m.samplesMs) || m.samplesMs.length !== c.runs || !m.samplesMs.every(isPosFloat)) throw new VerifyError("TYPE_VIOLATION", `${key}.${mk}.samplesMs`);
      const s = m.samplesMs as number[];
      const rank = Math.ceil(0.95 * c.runs);
      const mean = s.reduce((x, y) => x + y, 0) / s.length;
      const iqr = nrank(s, 75) - nrank(s, 25);
      if (!isPosFloat(m.meanMs) || !isPosFloat(m.p50Ms) || !isPosFloat(m.p95Ms) || !isPosFloat(m.minMs) || !isPosFloat(m.maxMs) || !isNonNegFloat(m.iqrMs)) throw new VerifyError("TYPE_VIOLATION", `${key}.${mk} 统计非法`);
      if (!approx(m.meanMs, mean) || !approx(m.p50Ms, nrank(s, 50)) || !approx(m.p95Ms, nrank(s, 95)) || !approx(m.minMs, Math.min(...s)) || !approx(m.maxMs, Math.max(...s)) || !approx(m.iqrMs, iqr)
        || m.p95Rank1Based !== rank || m.p95EqualsMax !== (rank === c.runs)) throw new VerifyError("RECALC_MISMATCH", `${key}.${mk} 重算不符`);
      parsedMetrics[mk] = { warm: m.warmupSamplesMs as number[], samp: s };
    }
    for (let i = 0; i < c.runs; i += 1) {
      if (parsedMetrics.initializeReadyMs!.samp[i]! < parsedMetrics.socketReadyMs!.samp[i]!) throw new VerifyError("ORDERING_VIOLATION", `${key}: initializeReadyMs[${i}] < socketReadyMs[${i}]`);
    }
    for (let i = 0; i < c.warmup; i += 1) {
      if (parsedMetrics.initializeReadyMs!.warm[i]! < parsedMetrics.socketReadyMs!.warm[i]!) throw new VerifyError("ORDERING_VIOLATION", `${key}: warmup initializeReadyMs[${i}] < socketReadyMs[${i}]`);
    }

    const mem = exactKeys(a.memory, ["memoryScope", "rssUnit", ...MODES], `coldstart.${key}.memory`);
    if (mem.memoryScope !== "startup_to_initialize_and_exit_peak_rss_not_steady_idle" || mem.rssUnit !== "bytes") throw new VerifyError("CONTRACT_MISMATCH", `${key}.memory 口径不符`);
    for (const md of MODES) {
      const mm = exactKeys(mem[md], ["rssRuns", "startupPeakRssBytes", "startupPeakFootprintBytes"], `${key}.memory.${md}`);
      if (!isPosInt(mm.rssRuns) || mm.rssRuns !== c.rssRuns) throw new VerifyError("CONTRACT_MISMATCH", `${key}.memory.${md}.rssRuns`);
      validateRssBlock(mm.startupPeakRssBytes, c.rssRuns, `${key}.memory.${md}.rss`, false);
      validateRssBlock(mm.startupPeakFootprintBytes, c.rssRuns, `${key}.memory.${md}.footprint`, true);
    }
    derivedEligible = derivedEligible && a.source === "compiled_isolated_run" && a.bunVersionMatchesPinned && a.versionMatchesPackageJson && allChecks;
  }
  if (root.eligibleForOfficialBaseline !== derivedEligible) throw new VerifyError("ELIGIBILITY_MISMATCH", `eligibleForOfficialBaseline 应为 ${derivedEligible}`);
  if (c.official && !derivedEligible) throw new VerifyError("ELIGIBILITY_MISMATCH", "不满足正式基线资格");
  return root;
}

const f3 = (n: number): string => n.toFixed(3);

function splitChunks(label: "ring" | "coldstart", raw: string): string[] {
  const parts: string[] = [];
  for (let i = 0; i < raw.length; i += CHUNK_PAYLOAD_CHARS) parts.push(raw.slice(i, i + CHUNK_PAYLOAD_CHARS));
  return parts.map((chunk, idx) => [
    `<!-- m02-chunk file=${label} index=${idx + 1} total=${parts.length} sha256=${sha256Text(raw)} -->`,
    `### M0.2 原始脱敏 JSON：\`${label}\`（第 ${idx + 1}/${parts.length} 部分）`,
    "", "```json", chunk, "```", "",
  ].join("\n"));
}

function renderMarkdown(
  ringRes: { sha: string; env: Record<string, string>; rows: RingRow[] },
  csRoot: Record<string, unknown>,
  ringRaw: string,
  csRaw: string,
  bodyPath: string,
  commentPrefix?: string,
  commentUrls?: string[],
): void {
  const ringSha = sha256Text(ringRaw), csSha = sha256Text(csRaw);
  const ringRowsMd = ringRes.rows.map((r) =>
    `| \`${r.name}\` | ${r.innerOps} | ${f3(r.medP50)} | ${f3(r.pooledP95)} | ${f3(r.gateSpread)}% | ${f3(r.allSpread)}% | ${f3(r.iqrPct)}% | ${r.winMinNs}–${r.winMaxNs} | ${r.within15 ? "PASS" : "FAIL"} |`,
  ).join("\n");
  const adMap = csRoot.adapters as Record<string, Record<string, any>>;
  const csRowsMd = (["claude", "agy"] as const).map((k) => {
    const a = adMap[k]!;
    const sk = a.metrics.socketReadyMs, ini = a.metrics.initializeReadyMs, ver = a.metrics.versionMs, cap = a.metrics.capabilitiesMs;
    const rss = a.memory.socket.startupPeakRssBytes;
    return `| \`${a.name}\` (${a.version}) | \`${a.buildTarget}\` | ${a.binarySizeBytes.toLocaleString("en-US")} B | ${f3(ver.p50Ms)} / ${f3(cap.p50Ms)} | ${sk.firstRunMs === null ? "—" : f3(sk.firstRunMs)} | ${f3(sk.p50Ms)} / ${f3(sk.p95Ms)} | ${f3(ini.p50Ms)} / ${f3(ini.p95Ms)} | ${rss.medianBytes.toLocaleString("en-US")} B | \`${a.sha256Before.slice(0, 12)}\` |`;
  }).join("\n");

  const core = [
    "Refs #1221", "",
    "## 背景与目标", "",
    "按架构优化方案 v3 的 `M0.2` 切片，为 `bridges/appserver-kit` 补齐独立单测、`ReplayRing` 离线微基准、双 JSON 外部契约校验/建表入口与 Adapter 冷启动基准脚本。零生产代码改动，沿用 `#744` 性能基线范围，本 PR 合并时保持父 Issue `#1221` 开放。", "",
    `- 受检提交：\`${ringRes.sha}\`（Bun \`${ringRes.env.bunVersion}\`，${ringRes.env.cpuModel}，${ringRes.env.platform}/${ringRes.env.arch}）`,
    "- 原始 JSON SHA-256：",
    `  - \`ring\`: \`${ringSha}\``,
    `  - \`coldstart\`: \`${csSha}\``, "",
    "## `ReplayRing` 5 批主表（展示保留 3 位小数；前 3 批精确 BigInt `< 15%` 门禁）", "",
    "| 场景 | `innerOps` | 5 批 P50 中位 (`ns/op`) | 合并窗口 P95 (`ns/op`) | 前 3 批波动 | 全 5 批波动 | 诊断 IQR% | 窗口时长 (`ns`) | 门禁 |",
    "| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | :---: |",
    ringRowsMd, "",
    "## Adapter 冷启动主表（新进程、未清页缓存；10 轮最近秩 P95 = `max`；预热决策保持未决）", "",
    "> `firstRunMs` 为 `socket` 模式首轮预热耗时（单列）；峰值 RSS 为 Darwin `/usr/bin/time -l` 从启动到 `initialize` 握手后退出的全过程 `maximum resident set size`（字节，非零客户端空闲常驻 RSS）；单文件体积不等同于压缩安装包增量。", "",
    "| 适配器 | 目标 | 单文件体积 | `--version` / `--capabilities` P50 (`ms`) | `socket` `firstRunMs` | `socket` P50/P95 (`ms`) | `initialize` P50/P95 (`ms`) | `socket` 峰值 RSS 中位 | SHA-256 前 12 位 |",
    "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |",
    csRowsMd, "",
    "## M0.1 链路位置并列（仅标注位置，禁止跨层混比或推导占比）", "",
    "- M0.1 Go 网关基线实际采自 `e1e52ce3`（PR `#1273` 合并提交 `68fdfac4`），如 `BenchmarkClaudeBridgeForwardFrame/delta/256B-10` = `17,860 ns/op`、`history-page/1MiB-10` = `26,539,718 ns/op`、`history-page-continuation/1MiB-10` = `26,622,801 ns/op`。", "",
  ].join("\n");

  const inlineBlock = [
    "## 脱敏原始 JSON", "",
    "<details><summary>bench-ring.json</summary>\n\n```json", ringRaw.trimEnd(), "```\n\n</details>", "",
    "<details><summary>bench-coldstart.json</summary>\n\n```json", csRaw.trimEnd(), "```\n\n</details>", "",
  ].join("\n");

  let finalBody = `${core}${inlineBlock}`;
  if (finalBody.length > MAX_BODY_CHARS || (commentUrls && commentUrls.length > 0)) {
    const comments = [...splitChunks("ring", ringRaw), ...splitChunks("coldstart", csRaw)];
    for (let i = 0; i < comments.length; i += 1) {
      if (comments[i]!.length > MAX_COMMENT_CHARS) throw new VerifyError("CONTRACT_MISMATCH", `评论 #${i + 1} 超过 ${MAX_COMMENT_CHARS} 字符`);
      if (commentPrefix) {
        const fp = `${commentPrefix}${String(i + 1).padStart(2, "0")}.md`;
        mkdirSync(path.dirname(path.resolve(fp)), { recursive: true });
        writeFileSync(fp, comments[i]!, "utf8");
      }
    }
    const links = comments.map((_, i) => `- 评论 ${i + 1}/${comments.length}：${commentUrls?.[i] ?? `<待回填评论 ${i + 1} 链接>`}`).join("\n");
    finalBody = `${core}## 脱敏原始 JSON（拆至本 PR 编号评论）\n\n${links}\n`;
  }
  if (finalBody.length > MAX_BODY_CHARS) throw new VerifyError("CONTRACT_MISMATCH", `PR 正文超过 ${MAX_BODY_CHARS} 字符: ${finalBody.length}`);
  mkdirSync(path.dirname(path.resolve(bodyPath)), { recursive: true });
  writeFileSync(bodyPath, finalBody, "utf8");
}

function verifyReassembly(ringPath: string, csPath: string, prefix: string): void {
  const dir = path.dirname(path.resolve(prefix));
  const base = path.basename(prefix);
  const files = readdirSync(dir).filter((f) => f.startsWith(base) && f.endsWith(".md")).sort();
  if (files.length === 0) throw new VerifyError("REASSEMBLY_MISMATCH", "未找到编号评论文件");
  const buckets: Record<string, Map<number, { total: number; sha: string; body: string }>> = { ring: new Map(), coldstart: new Map() };
  for (const f of files) {
    const text = readFileSync(path.join(dir, f), "utf8");
    if (text.length > MAX_COMMENT_CHARS) throw new VerifyError("REASSEMBLY_MISMATCH", `${f} 超过 ${MAX_COMMENT_CHARS} 字符`);
    const m = /^<!-- m02-chunk file=(ring|coldstart) index=(\d+) total=(\d+) sha256=([0-9a-f]{64}) -->\n[\s\S]*?\n```json\n([\s\S]*?)\n```\s*$/.exec(text);
    if (!m) throw new VerifyError("REASSEMBLY_MISMATCH", `${f}: 分片标记格式无效`);
    buckets[m[1]!]!.set(Number(m[2]), { total: Number(m[3]), sha: m[4]!, body: m[5]! });
  }
  for (const [label, fp] of [["ring", ringPath], ["coldstart", csPath]] as const) {
    const map = buckets[label]!;
    if (map.size === 0) throw new VerifyError("REASSEMBLY_MISMATCH", `缺少 ${label} 分片`);
    const total = map.get(1)?.total ?? 0;
    if (map.size !== total) throw new VerifyError("REASSEMBLY_MISMATCH", `${label}: 分片数不完整`);
    const orig = readFileSync(fp, "utf8");
    const origSha = sha256Text(orig);
    let joined = "";
    for (let i = 1; i <= total; i += 1) {
      const part = map.get(i);
      if (!part || part.total !== total || part.sha !== origSha) throw new VerifyError("REASSEMBLY_MISMATCH", `${label}: 分片 ${i} 缺失或头摘要不符`);
      joined += part.body;
    }
    if (sha256Text(joined) !== origSha || joined !== orig) throw new VerifyError("REASSEMBLY_MISMATCH", `${label}: 重组内容与原文件 SHA-256 不符`);
  }
  process.stdout.write(`REASSEMBLY_OK files=${files.length}\n`);
}

function buildOfficialFixtures(sha: string, overrideN16?: [number, number, number, number, number]) {
  const scenarios: Record<string, any> = {};
  const exceeded: string[] = [];
  for (const s of EXPECTED_SCENARIOS) {
    const pat = s.name === "publishAll_noop_n16" && overrideN16 ? overrideN16 : [1000, 1010, 1020, 1005, 1015];
    const mult = s.ret ?? s.sess ?? 1;
    const batches = pat.map((w, i) => ({
      batchIndex: i + 1, innerOps: s.inner, windowElapsedNs: Array(40).fill(w),
      windowDurationNsMin: w, windowDurationNsMedian: w, windowDurationNsMax: w,
      meanNsPerOp: Number(BigInt(w) * 40n) / (40 * s.inner), p50NsPerOp: w / s.inner, p95NsPerOp: w / s.inner,
      minNsPerOp: w / s.inner, maxNsPerOp: w / s.inner, allocHeapDeltaBytes: -128, retainedHeapDeltaBytes: 0,
      deliveredCount: 40 * s.inner * mult, checksum: -((i + 1) * w),
    }));
    const gP50 = pat.slice(0, 3), ok = within15Exact(gP50);
    if (!ok) exceeded.push(s.name);
    scenarios[s.name] = {
      group: s.group, payloadKind: s.payloadKind, wrapped: s.wrapped, initialPushedFrames: s.init, cursor: s.cursor,
      expectedReturnedFrames: s.ret, sessionCount: s.sess, sinkMode: s.sink, warmupOps: s.warm, innerOps: s.inner,
      samplesPerBatch: 40, batches,
      summary: {
        allBatches: { batchCount: 5, medianOfBatchP50NsPerOp: nrank(pat, 50) / s.inner, meanOfBatchP50NsPerOp: Number(sumBig(pat)) / (5 * s.inner), pooledP50NsPerOp: nrank(pat, 50) / s.inner, pooledP95NsPerOp: nrank(pat, 95) / s.inner, p50SpreadPct: spreadRaw(pat), p95SpreadPct: spreadRaw(pat), p50IqrRatioPct: iqrRatioRaw(pat), medianAllocHeapDeltaBytes: -128, medianRetainedHeapDeltaBytes: 0 },
        gateSubset: { batchIndices: [1, 2, 3], batchCount: 3, medianOfBatchP50NsPerOp: nrank(gP50, 50) / s.inner, meanOfBatchP50NsPerOp: Number(sumBig(gP50)) / (3 * s.inner), pooledP50NsPerOp: nrank(gP50, 50) / s.inner, pooledP95NsPerOp: nrank(gP50, 95) / s.inner, p50SpreadPct: spreadRaw(gP50), p95SpreadPct: spreadRaw(gP50), within15Pct: ok },
      },
    };
  }
  const ring = {
    schemaVersion: 1, benchmark: "appserver-kit.replay-ring", timestampUtc: "2026-12-09T00:00:00.000Z",
    gitCommitShaBefore: sha, gitCommitShaAfter: sha, worktreeDirtyBefore: false, worktreeDirtyAfter: false,
    environment: { bunVersion: PINNED_BUN, platform: "darwin", arch: "arm64", cpuModel: "Synthetic CPU" },
    config: { seed: OFFICIAL_SEED, batches: 5, gateBatches: [1, 2, 3], samplesPerBatch: 40, ringMaxFrames: 2048, ringMaxBytes: 16_777_216, framePoolSize: 4096, scenarioOrder: EXPECTED_SCENARIOS.map((s): string => s.name) },
    pools: { delta: { count: 4096, minBytes: 240, meanBytes: 280, maxBytes: 320 }, statusBroadcast: { count: 4096, minBytes: 260, meanBytes: 360, maxBytes: 440, variants: { busy: 1024, waitingApproval: 1024, waitingInput: 1024, released: 1024 } } },
    scenarios, stability: { thresholdPct: 15, operator: "<", metric: "exact_bigint_gate_p50_spread_pct", gateBatches: [1, 2, 3], allWithinThreshold: exceeded.length === 0, exceededScenarios: exceeded },
  };
  const mkMetric = (v: number) => ({ warmupSamplesMs: [v + 1], firstRunMs: v + 1, runs: 10, samplesMs: Array(10).fill(v), meanMs: v, p50Ms: v, p95Ms: v, minMs: v, maxMs: v, iqrMs: 0, p95Rank1Based: 10, p95EqualsMax: true });
  const mkAd = (key: AdapterKey) => ({
    name: key === "claude" ? "mimi-claude-adapter" : "mimi-agy-adapter", version: key === "claude" ? "0.3.0" : "0.1.0",
    expectedVersion: key === "claude" ? "0.3.0" : "0.1.0", versionMatchesPackageJson: true,
    bunVersionPinned: PINNED_BUN, bunVersionMatchesPinned: true, bunRevision: `${PINNED_BUN}+test`,
    buildTarget: "bun-darwin-arm64", lockfileSha256: "a".repeat(64), binaryLabel: `<run>/bin/mimi-${key}-adapter`,
    source: "compiled_isolated_run", reuseVerified: false, diskCacheState: "post_build_warm_page_cache",
    buildDurationMs: 1200.5, binarySizeBytes: 60_000_000, sha256Before: "b".repeat(64), sha256After: "b".repeat(64),
    declaredMethodCount: key === "claude" ? 17 : 15,
    verification: { magicHex: "cffaedfe", shebangRejected: true, sizeCheckPassed: true, versionChecksPassed: true, capabilitiesChecksPassed: true, initializeRpcChecksPassed: true, privateMethodHidden: true, allGracefulExitZero: true },
    metrics: { versionMs: mkMetric(10), capabilitiesMs: mkMetric(18), socketReadyMs: mkMetric(35), initializeReadyMs: mkMetric(38) },
    memory: { memoryScope: "startup_to_initialize_and_exit_peak_rss_not_steady_idle", rssUnit: "bytes", version: { rssRuns: 3, startupPeakRssBytes: { samples: [40_000_000, 41_000_000, 42_000_000], medianBytes: 41_000_000, maxBytes: 42_000_000 }, startupPeakFootprintBytes: null }, capabilities: { rssRuns: 3, startupPeakRssBytes: { samples: [45_000_000, 46_000_000, 47_000_000], medianBytes: 46_000_000, maxBytes: 47_000_000 }, startupPeakFootprintBytes: null }, socket: { rssRuns: 3, startupPeakRssBytes: { samples: [55_000_000, 56_000_000, 57_000_000], medianBytes: 56_000_000, maxBytes: 57_000_000 }, startupPeakFootprintBytes: { samples: [48_000_000, 49_000_000, 50_000_000], medianBytes: 49_000_000, maxBytes: 50_000_000 } } },
  });
  const cs = {
    schemaVersion: 1, benchmark: "adapters.coldstart", timestampUtc: "2026-12-09T00:00:00.000Z",
    gitCommitShaBefore: sha, gitCommitShaAfter: sha, worktreeDirtyBefore: false, worktreeDirtyAfter: false,
    eligibleForOfficialBaseline: true,
    environment: { os: "Darwin", osVersion: "27.3", arch: "arm64", cpuModel: "Synthetic CPU", bunVersion: PINNED_BUN, bunRevision: `${PINNED_BUN}+test`, rssTool: "bsd_time_l" },
    config: { runs: 10, warmup: 1, rssRuns: 3, pollMs: 1, timeoutMs: 10_000, rpcTimeoutMs: 5000, socketPathLimitBytes: 100, modeOrder: [...MODES] },
    adapters: { claude: mkAd("claude"), agy: mkAd("agy") },
  };
  return { ring, cs };
}

function runSelfTest(): void {
  const dir = mkdtempSync(path.join(os.tmpdir(), "m02-verify-selftest-"));
  const selfPath = path.join(import.meta.dir, "verify-bench.ts");
  const sha = "68fdfac4fd9dac2b48b40cb4e64cc0c0f991541b";
  const invoke = (args: string[]) => Bun.spawnSync([process.execPath, selfPath, ...args], { stdout: "pipe", stderr: "pipe" });
  const runPair = (ringText: string, csText: string, extra: string[] = []) => {
    const rp = path.join(dir, "r.json"), cp = path.join(dir, "c.json");
    writeFileSync(rp, ringText, "utf8"); writeFileSync(cp, csText, "utf8");
    return invoke(["--mode", "official", "--expected-head", sha, "--ring", rp, "--coldstart", cp, ...extra]);
  };
  try {
    const base = buildOfficialFixtures(sha);
    const bodyOut = path.join(dir, "body.md"), cPrefix = path.join(dir, "c-");
    const ok = runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, "--render-comment-prefix", cPrefix]);
    if (ok.exitCode !== 0) throw new Error(`base official failed: ${ok.stderr.toString()}`);
    const bodyText = readFileSync(bodyOut, "utf8");
    if (bodyText.split("\n")[0]?.trim() !== "Refs #1221" || bodyText.length > MAX_BODY_CHARS) throw new Error("bad rendered PR body");
    // 强制测试两阶段评论拆分与重组校验（含真实输出的尾随 LF）
    const paddedUrl = runPair(`${JSON.stringify(base.ring, null, 2)}\n`, `${JSON.stringify(base.cs, null, 2)}\n`, ["--render-pr-body", bodyOut, "--render-comment-prefix", cPrefix, "--comment-urls", "https://github.com/example/repo/pull/1#issuecomment-1,https://github.com/example/repo/pull/1#issuecomment-2"]);
    if (paddedUrl.exitCode !== 0) throw new Error(`comment render failed: ${paddedUrl.stderr.toString()}`);
    const reasm = invoke(["--verify-reassembly", "--ring", path.join(dir, "r.json"), "--coldstart", path.join(dir, "c.json"), "--comment-prefix", cPrefix]);
    if (reasm.exitCode !== 0) throw new Error(`reassembly failed: ${reasm.stderr.toString()}`);

    const below = buildOfficialFixtures(sha, [1110001, 1200000, 1290000, 1200000, 1200000]);
    if (runPair(JSON.stringify(below.ring), JSON.stringify(below.cs)).exitCode !== 0) throw new Error("just_below_15pct should pass");

    const cases: Array<[string, () => [string, string], number, string]> = [
      ["empty_ring", () => ["", JSON.stringify(base.cs)], 1, "EMPTY_INPUT"],
      ["missing_sample", () => { const f = buildOfficialFixtures(sha); f.ring.scenarios.push_full_2048.batches[0].windowElapsedNs.pop(); return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      ["bool_window", () => { const f = buildOfficialFixtures(sha); f.ring.scenarios.push_full_2048.batches[0].windowElapsedNs[0] = true; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "TYPE_VIOLATION"],
      ["bool_innerOps", () => { const f = buildOfficialFixtures(sha); f.ring.scenarios.push_full_2048.innerOps = true; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "TYPE_VIOLATION"],
      ["fake_13_scenarios", () => { const f = buildOfficialFixtures(sha); f.ring.config.scenarioOrder = Array.from({ length: 13 }, (_, i) => `fake_${i}`); return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      ["swapped_order", () => { const f = buildOfficialFixtures(sha); [f.ring.config.scenarioOrder[0], f.ring.config.scenarioOrder[1]] = [f.ring.config.scenarioOrder[1]!, f.ring.config.scenarioOrder[0]!]; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      ["unsafe_int", () => { const f = buildOfficialFixtures(sha); f.ring.scenarios.push_full_2048.batches[0].windowElapsedNs[0] = 9007199254740992; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "TYPE_VIOLATION"],
      ["extra_key_ring", () => { const f = buildOfficialFixtures(sha); (f.ring as any).rawEnv = {}; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "SCHEMA_KEY_MISMATCH"],
      ["tampered_p50", () => { const f = buildOfficialFixtures(sha); f.ring.scenarios.push_full_2048.batches[0].p50NsPerOp += 1; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["tampered_gate_16pct", () => { const f = buildOfficialFixtures(sha, [92, 100, 108, 100, 100]); f.ring.stability = { ...f.ring.stability, allWithinThreshold: true, exceededScenarios: [] }; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["exact_15pct_threshold", () => { const f = buildOfficialFixtures(sha, [111, 120, 129, 120, 120]); return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 3, "RING_VARIANCE_THRESHOLD_EXCEEDED"],
      ["exact_15pct_forged_true", () => { const f = buildOfficialFixtures(sha, [111, 120, 129, 120, 120]); f.ring.scenarios.publishAll_noop_n16.summary.gateSubset.within15Pct = true; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["cs_bool_latency", () => { const f = buildOfficialFixtures(sha); f.cs.adapters.claude.metrics.socketReadyMs.samplesMs[0] = true as any; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "TYPE_VIOLATION"],
      ["cs_missing_rss_mode", () => { const f = buildOfficialFixtures(sha); delete (f.cs.adapters.agy.memory as any).capabilities; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "SCHEMA_KEY_MISMATCH"],
      ["cs_tampered_rss_med", () => { const f = buildOfficialFixtures(sha); f.cs.adapters.claude.memory.socket.startupPeakRssBytes.medianBytes = 1; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["cs_init_before_socket", () => { const f = buildOfficialFixtures(sha); f.cs.adapters.claude.metrics.initializeReadyMs = { ...f.cs.adapters.claude.metrics.socketReadyMs, samplesMs: Array(10).fill(30), meanMs: 30, p50Ms: 30, p95Ms: 30, minMs: 30, maxMs: 30 }; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "ORDERING_VIOLATION"],
      ["cs_sha_drifted", () => { const f = buildOfficialFixtures(sha); f.cs.adapters.claude.sha256After = "c".repeat(64); return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "SHA_DRIFT"],
      ["cs_forged_eligible", () => { const f = buildOfficialFixtures(sha); f.cs.adapters.claude.source = "reused_verified_cache"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "ELIGIBILITY_MISMATCH"],
      ["cs_extra_stderr_key", () => { const f = buildOfficialFixtures(sha); (f.cs.adapters.agy as any).stderr = "x"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "SCHEMA_KEY_MISMATCH"],
      ["cs_head_mismatch", () => { const f = buildOfficialFixtures(sha); f.cs.gitCommitShaBefore = f.cs.gitCommitShaAfter = "f".repeat(40); return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
    ];
    for (const [label, mk, expCode, expTag] of cases) {
      const [rt, ct] = mk();
      const res = runPair(rt, ct);
      const err = res.stderr.toString();
      if (res.exitCode !== expCode || !err.includes(`ERROR_CODE=${expTag}`)) {
        throw new Error(`self-test ${label}: expected rc=${expCode} ${expTag}, got rc=${res.exitCode} stderr=${err.trim()}`);
      }
    }
    // 同一恰好 15% 文件在非严格烟测下可读且仍标超标
    const ex15 = buildOfficialFixtures(sha, [111, 120, 129, 120, 120]);
    const ex15Path = path.join(dir, "ex15.json");
    writeFileSync(ex15Path, JSON.stringify(ex15.ring), "utf8");
    const nonStrict = invoke(["--mode", "smoke", "--ring", ex15Path, "--batches", "5", "--samples", "40", "--gate-batches", "1,2,3", "--allow-non-strict", "--expect-exceeded", "publishAll_noop_n16"]);
    if (nonStrict.exitCode !== 0) throw new Error(`non-strict exact 15 failed: ${nonStrict.stderr.toString()}`);
    process.stdout.write(`VERIFY_BENCH_SELFTEST_OK positives=4 negatives=${cases.length}\n`);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function main(): void {
  const argv = process.argv.slice(2);
  if (argv.includes("-h") || argv.includes("--help")) {
    process.stdout.write("用法：bun bridges/appserver-kit/scripts/verify-bench.ts [--self-test | --verify-reassembly | --mode official|smoke ...]\n");
    return;
  }
  if (argv.includes("--self-test")) { runSelfTest(); return; }
  const get = (flag: string): string | undefined => { const i = argv.indexOf(flag); return i >= 0 ? argv[i + 1] : undefined; };
  const has = (flag: string): boolean => argv.includes(flag);
  const intFlag = (flag: string, min: number): number => {
    const raw = get(flag);
    if (!raw || !/^\d+$/.test(raw)) throw new VerifyError("INVALID_ARGS", `缺少整数参数 ${flag}`, 2);
    const v = Number(raw);
    if (!Number.isSafeInteger(v) || v < min) throw new VerifyError("INVALID_ARGS", `${flag} 须 >= ${min}`, 2);
    return v;
  };
  if (has("--verify-reassembly")) {
    const rp = get("--ring"), cp = get("--coldstart"), pfx = get("--comment-prefix");
    if (!rp || !cp || !pfx) throw new VerifyError("INVALID_ARGS", "--verify-reassembly 需要 --ring/--coldstart/--comment-prefix", 2);
    verifyReassembly(rp, cp, pfx);
    return;
  }
  const mode = get("--mode");
  if (mode !== "official" && mode !== "smoke") throw new VerifyError("INVALID_ARGS", "必须指定 --mode official|smoke", 2);
  const ringPath = get("--ring"), csPath = get("--coldstart"), expectedHead = get("--expected-head");
  if (mode === "official" && (!ringPath || !csPath || !isHex(expectedHead, 40))) {
    throw new VerifyError("INVALID_ARGS", "official 模式必须同时提供 --ring、--coldstart 与 40 位 --expected-head", 2);
  }
  if (!ringPath && !csPath) throw new VerifyError("INVALID_ARGS", "至少提供 --ring 或 --coldstart", 2);

  let ringRes: ReturnType<typeof validateRing> | undefined;
  let ringRaw = "";
  if (ringPath) {
    ringRaw = readFileSync(ringPath, "utf8");
    const batches = mode === "official" ? 5 : intFlag("--batches", 1);
    const samples = mode === "official" ? 40 : intFlag("--samples", 1);
    const gateBatches = mode === "official" ? [1, 2, 3] : (get("--gate-batches") ?? "").split(",").filter(Boolean).map((x) => {
      if (!/^\d+$/.test(x)) throw new VerifyError("INVALID_ARGS", "--gate-batches 格式非法", 2);
      return Number(x);
    });
    if (gateBatches.length === 0) throw new VerifyError("INVALID_ARGS", "缺少 --gate-batches", 2);
    const seed = mode === "official" ? OFFICIAL_SEED : (get("--seed") !== undefined ? intFlag("--seed", 0) : undefined);
    const expectExceeded = get("--expect-exceeded")?.split(",").filter(Boolean);
    ringRes = validateRing(ringRaw, {
      official: mode === "official", ...(seed !== undefined ? { seed } : {}), batches, samples, gateBatches,
      allowDirty: mode === "smoke" && has("--allow-dirty"), allowNonStrict: mode === "smoke" && has("--allow-non-strict"),
      ...(expectedHead ? { expectedHead } : {}), ...(expectExceeded ? { expectExceeded } : {}),
    });
  }
  let csRoot: Record<string, unknown> | undefined;
  let csRaw = "";
  if (csPath) {
    csRaw = readFileSync(csPath, "utf8");
    const adapters = (mode === "official" ? ["claude", "agy"] : (get("--adapters") ?? "").split(",").filter(Boolean)) as AdapterKey[];
    if (adapters.length === 0 || adapters.some((a) => a !== "claude" && a !== "agy")) throw new VerifyError("INVALID_ARGS", "--adapters 须为 claude,agy 子集", 2);
    csRoot = validateColdstart(csRaw, {
      official: mode === "official", adapters,
      runs: mode === "official" ? 10 : intFlag("--runs", 1),
      warmup: mode === "official" ? 1 : intFlag("--warmup", 0),
      rssRuns: mode === "official" ? 3 : intFlag("--rss-runs", 1),
      allowDirty: mode === "smoke" && has("--allow-dirty"), ...(expectedHead ? { expectedHead } : {}),
    });
  }
  const renderBody = get("--render-pr-body");
  if (renderBody) {
    if (!ringRes || !csRoot) throw new VerifyError("INVALID_ARGS", "--render-pr-body 需要同时校验 --ring 与 --coldstart", 2);
    const urls = get("--comment-urls")?.split(",").filter(Boolean);
    renderMarkdown(ringRes, csRoot, ringRaw, csRaw, renderBody, get("--render-comment-prefix"), urls);
  }
  process.stdout.write(`VERIFY_OK mode=${mode}${ringRes ? ` ringExceeded=${ringRes.exceeded.length}` : ""}${csRoot ? " coldstart=ok" : ""}\n`);
}

try {
  main();
} catch (err) {
  if (err instanceof VerifyError) {
    process.stderr.write(`ERROR_CODE=${err.code} ${err.message}\n`);
    process.exit(err.exitCode);
  }
  process.stderr.write(`ERROR_CODE=INVALID_ARGS ${err instanceof Error ? err.message : String(err)}\n`);
  process.exit(2);
}
