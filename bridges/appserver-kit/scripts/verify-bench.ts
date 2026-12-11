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
const OFFICIAL_CS_RUNS = 10;
const OFFICIAL_CS_WARMUP = 1;
const OFFICIAL_CS_RSS_RUNS = 3;
const MAX_BEFORE_LOAD_AVG_1M = 4;
const MAX_AFTER_LOAD_AVG_1M = 8;
const MIN_INT32 = -2_147_483_648;
const MAX_INT32 = 2_147_483_647;
const MIN_BINARY_BYTES = 10 * 1024 * 1024;
const MAX_BODY_CHARS = 60_000;
const MAX_COMMENT_CHARS = 50_000;
const CHUNK_PAYLOAD_CHARS = 44_000;
const DARWIN_MAGIC_HEX = new Set([
  "cffaedfe", "feedfacf", "cefaedfe", "feedface", "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
]);
const LINUX_MAGIC_HEX = new Set(["7f454c46"]);
const VALID_SOURCES = ["compiled_isolated_run", "compiled_smoke_dirty", "reused_verified_cache", "diagnostic_explicit_path"] as const;
const VALID_DISK_STATES = ["post_build_warm_page_cache", "reused_unpurged_page_cache", "diagnostic_unpurged_page_cache"] as const;
const COMMENT_URL_RE = /^https:\/\/github\.com\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/pull\/(\d+)#issuecomment-(\d+)$/;
const PR_URL_PREFIX_RE = /^https:\/\/github\.com\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/pull\/(\d+)\/?$/;
const PR_REPO_RE = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
const ISO_UTC_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?Z$/;
const SEMVER_RE = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/;
const BUN_REV_RE = /^\d+\.\d+\.\d+\+[0-9A-Za-z._-]+$/;
const OS_VER_RE = /^[0-9A-Za-z._-]{1,64}$/;
const CPU_MODEL_RE = /^(?=.*[A-Za-z])(?!.*\S@\S)[A-Za-z0-9][A-Za-z0-9 ._@()+,-]{0,127}$/;
const IPV4_RE = /(?<![0-9.])(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}(?![0-9.])/;
const EMAIL_RE = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/;
const SENSITIVE_TEXT_RE = /(?:\/Users\/|\/home\/|\/private\/(?:tmp|var)\/|~\/|[A-Za-z]:\\|github_pat_|gh[pousr]_|sk-|AKIA|PRIVATE KEY|xox[baprs]-|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)/;
const PR_FILES_BUDGET: ReadonlyArray<{ path: string; op: string; budget: string; note: string }> = [
  { path: "bridges/appserver-kit/test/ring.test.ts", op: "新增", budget: "240–340", note: "ReplayRing / Session.attach / SessionRegistry.publishAll 单测（14 定义 / 16 项）" },
  { path: "bridges/appserver-kit/test/lines.test.ts", op: "新增", budget: "170–250", note: "readLines 与 MAX_LINE_BYTES 单测（10 定义）" },
  { path: "bridges/appserver-kit/scripts/bench-ring.ts", op: "新增", budget: "330–460", note: "13 场景满环微基准、BigInt 门禁、同步 stdout 与宿主负载记录" },
  { path: "bridges/appserver-kit/scripts/verify-bench.ts", op: "新增", budget: "320–460", note: "双 JSON 外部契约校验、重复键/脱敏门禁、PR 正文/评论生成与 --self-test" },
  { path: "scripts/bench-adapter-coldstart.sh", op: "新增", budget: "380–520", note: "固定 SHA 归档构建、进程组租约、无锁信号取消、CLI 计时与 RSS 采样" },
  { path: "scripts/check-claude-sdk-adapter.sh", op: "修改", budget: "23", note: "末尾追加 bun test ../appserver-kit/test" },
  { path: "scripts/check-agy-acp-adapter.sh", op: "修改", budget: "22", note: "末尾追加 bun test ../appserver-kit/test" },
  { path: "bridges/claude-sdk/tsconfig.json", op: "修改", budget: "23", note: "include 追加 ../appserver-kit/test 与 ../appserver-kit/scripts" },
  { path: "bridges/agy-acp/tsconfig.json", op: "修改", budget: "23", note: "include 追加 ../appserver-kit/test 与 ../appserver-kit/scripts" },
];

type AdapterKey = "claude" | "agy";
const ADAPTER_DIRS: Record<AdapterKey, { dir: string; binName: string; minMethods: number; defaultVer: string }> = {
  claude: { dir: "claude-sdk", binName: "mimi-claude-adapter", minMethods: 17, defaultVer: "0.3.0" },
  agy: { dir: "agy-acp", binName: "mimi-agy-adapter", minMethods: 15, defaultVer: "0.1.0" },
};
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
const isInt32 = (v: unknown): v is number => typeof v === "number" && Number.isSafeInteger(v) && v >= MIN_INT32 && v <= MAX_INT32;
const isPosFloat = (v: unknown): v is number => typeof v === "number" && Number.isFinite(v) && v > 0;
const isNonNegFloat = (v: unknown): v is number => typeof v === "number" && Number.isFinite(v) && v >= 0;
const isHex = (v: unknown, len: number): v is string => typeof v === "string" && new RegExp(`^[0-9a-f]{${len}}$`).test(v);
const isBool = (v: unknown): v is boolean => typeof v === "boolean";
const isStr = (v: unknown): v is string => typeof v === "string" && v.length > 0;
const approx = (a: number, b: number, rel = 1e-9): boolean => Math.abs(a - b) <= rel * Math.max(1, Math.abs(b));
const sha256Text = (s: string): string => createHash("sha256").update(s, "utf8").digest("hex");
const sha256Bytes = (b: Uint8Array): string => createHash("sha256").update(b).digest("hex");

function hasSensitivePattern(text: string): boolean {
  return SENSITIVE_TEXT_RE.test(text) || IPV4_RE.test(text) || EMAIL_RE.test(text);
}

function assertMatch(v: unknown, re: RegExp, label: string, code = "UNSAFE_STRING"): string {
  if (!isStr(v)) throw new VerifyError("TYPE_VIOLATION", `${label}: 必须为非空字符串`);
  if (!re.test(v) || hasSensitivePattern(v)) {
    throw new VerifyError(code, `${label}: 字符串不符合安全白名单格式`);
  }
  return v;
}

function assertNoSensitiveText(text: string, label: string): void {
  if (hasSensitivePattern(text)) {
    throw new VerifyError("UNSAFE_STRING", `${label}: 检测到疑似本机路径、IP、邮箱或敏感凭据模式`);
  }
}

function expectedBuildTarget(osName: string, arch: string): string | null {
  const tOs = osName === "Darwin" ? "darwin" : osName === "Linux" ? "linux" : null;
  const tArch = arch === "arm64" || arch === "aarch64" ? "arm64" : arch === "x86_64" || arch === "amd64" || arch === "x64" ? "x64" : null;
  return tOs && tArch ? `bun-${tOs}-${tArch}` : null;
}

/** 严格扫描 RFC 8259 JSON 文本，解码转义后拒绝任意对象层级内的重复键。 */
function rejectDuplicateJsonKeys(raw: string, label: string): void {
  const n = raw.length;
  let i = 0;
  const skipWs = () => { while (i < n && (raw[i] === " " || raw[i] === "\t" || raw[i] === "\r" || raw[i] === "\n")) i += 1; };
  const readString = (): string => {
    const start = i;
    i += 1; // '"'
    while (i < n) {
      const ch = raw[i];
      if (ch === "\\") { i += 2; continue; }
      if (ch === '"') {
        i += 1;
        try { return JSON.parse(raw.slice(start, i)) as string; } catch {
          throw new VerifyError("INVALID_JSON", `${label}: 非法 JSON 字符串`);
        }
      }
      i += 1;
    }
    throw new VerifyError("INVALID_JSON", `${label}: 未闭合 JSON 字符串`);
  };
  const scanValue = (): void => {
    skipWs();
    if (i >= n) throw new VerifyError("INVALID_JSON", `${label}: 非法 JSON 结尾`);
    const ch = raw[i];
    if (ch === "{") {
      i += 1;
      const seen = new Set<string>();
      skipWs();
      if (raw[i] === "}") { i += 1; return; }
      while (true) {
        skipWs();
        if (raw[i] !== '"') throw new VerifyError("INVALID_JSON", `${label}: 对象键必须为字符串`);
        const key = readString();
        if (seen.has(key)) throw new VerifyError("DUPLICATE_JSON_KEY", `${label}: 检测到重复 JSON 键 "${key}"`);
        seen.add(key);
        skipWs();
        if (raw[i] !== ":") throw new VerifyError("INVALID_JSON", `${label}: 对象键后缺少冒号`);
        i += 1;
        scanValue();
        skipWs();
        if (raw[i] === ",") { i += 1; continue; }
        if (raw[i] === "}") { i += 1; return; }
        throw new VerifyError("INVALID_JSON", `${label}: 对象分隔符非法`);
      }
    } else if (ch === "[") {
      i += 1;
      skipWs();
      if (raw[i] === "]") { i += 1; return; }
      while (true) {
        scanValue();
        skipWs();
        if (raw[i] === ",") { i += 1; continue; }
        if (raw[i] === "]") { i += 1; return; }
        throw new VerifyError("INVALID_JSON", `${label}: 数组分隔符非法`);
      }
    } else if (ch === '"') {
      readString();
    } else {
      while (i < n && !",}] \t\r\n".includes(raw[i]!)) i += 1;
    }
  };
  scanValue();
  skipWs();
  if (i !== n) throw new VerifyError("INVALID_JSON", `${label}: JSON 后存在多余内容`);
}

function parseJsonStrict(raw: string, label: string): unknown {
  if (!raw.trim()) throw new VerifyError("EMPTY_INPUT", `${label}: 空输入`);
  rejectDuplicateJsonKeys(raw, label);
  try { return JSON.parse(raw); } catch { throw new VerifyError("INVALID_JSON", `${label}: 非法 JSON`); }
}

function formatCanonicalRingJson(payload: unknown): string {
  return `${JSON.stringify(payload, null, 2).replace(
    /("windowElapsedNs": )\[\n([\s\S]*?)\n(\s*)\]/g,
    (_, prefix: string, body: string) => `${prefix}[${body.replace(/\s+/g, "")}]`,
  )}\n`;
}

function formatCanonicalColdstartJson(payload: unknown): string {
  return `${JSON.stringify(payload, null, 2)}\n`;
}

function assertValidGateBatches(gateBatches: readonly number[], batches: number, exitCode: number, label: string): void {
  const code = exitCode === 2 ? "INVALID_ARGS" : "CONTRACT_MISMATCH";
  if (gateBatches.length === 0) throw new VerifyError(code, `${label}: 门禁批次不能为空`, exitCode);
  for (let i = 0; i < gateBatches.length; i += 1) {
    const g = gateBatches[i]!;
    if (!isPosInt(g) || g > batches) throw new VerifyError(code, `${label}: 门禁批号 ${g} 超出 1..${batches}`, exitCode);
    if (i > 0 && g <= gateBatches[i - 1]!) {
      throw new VerifyError(code, `${label}: 门禁批次必须严格递增且无重复`, exitCode);
    }
  }
}

interface CommitAdapterSnapshot {
  version: string;
  bunPin: string;
  lockSha: string;
}

type CommitExpectationResult =
  | { ok: true; data: Record<AdapterKey, CommitAdapterSnapshot> }
  | { ok: false; reason: string };

function readCommitExpectations(sha: string): CommitExpectationResult {
  const repoRoot = path.resolve(import.meta.dir, "../../..");
  const probe = Bun.spawnSync(["git", "-C", repoRoot, "cat-file", "-e", `${sha}^{commit}`], { stdout: "ignore", stderr: "ignore" });
  if (probe.exitCode !== 0) return { ok: false, reason: `本地仓库不存在提交 ${sha}` };
  const readObj = (rel: string): Uint8Array | undefined => {
    const r = Bun.spawnSync(["git", "-C", repoRoot, "show", `${sha}:${rel}`], { stdout: "pipe", stderr: "ignore" });
    return r.exitCode === 0 ? new Uint8Array(r.stdout) : undefined;
  };
  const out = {} as Record<AdapterKey, CommitAdapterSnapshot>;
  for (const key of ["claude", "agy"] as const) {
    const dir = ADAPTER_DIRS[key].dir;
    const pkgBytes = readObj(`bridges/${dir}/package.json`);
    const pinBytes = readObj(`bridges/${dir}/.bun-version`);
    const lockBytes = readObj(`bridges/${dir}/bun.lock`);
    if (!pkgBytes || !pinBytes || !lockBytes) return { ok: false, reason: `提交 ${sha} 缺少 bridges/${dir} 元数据文件` };
    const pkg = JSON.parse(new TextDecoder().decode(pkgBytes)) as { version?: unknown };
    if (!isStr(pkg.version)) return { ok: false, reason: `提交 ${sha} 的 bridges/${dir}/package.json 缺少有效 version` };
    out[key] = {
      version: pkg.version,
      bunPin: new TextDecoder().decode(pinBytes).trim(),
      lockSha: sha256Bytes(lockBytes),
    };
  }
  return { ok: true, data: out };
}

function countLinesForFile(sha: string, relPath: string): number | null {
  const repoRoot = path.resolve(import.meta.dir, "../../..");
  const r = Bun.spawnSync(["git", "-C", repoRoot, "show", `${sha}:${relPath}`], { stdout: "pipe", stderr: "ignore" });
  let text: string | null = null;
  if (r.exitCode === 0) {
    text = new TextDecoder().decode(new Uint8Array(r.stdout));
  } else {
    try { text = readFileSync(path.join(repoRoot, relPath), "utf8"); } catch { return null; }
  }
  if (text.length === 0) return 0;
  let count = 0;
  for (let i = 0; i < text.length; i += 1) if (text.charCodeAt(i) === 10) count += 1;
  return text.endsWith("\n") ? count : count + 1;
}

interface HostLoadSummary {
  allowBusyFlag: boolean;
  before: { loadAvg1m: number; hasCodexExec: boolean; hasXcodebuild: boolean };
  after: { loadAvg1m: number; hasCodexExec: boolean; hasXcodebuild: boolean };
  idlePassed: boolean;
}

function validateHostLoad(raw: unknown, label: string): HostLoadSummary {
  const hl = exactKeys(raw, ["allowBusyFlag", "before", "after", "idleGate"], label);
  if (!isBool(hl.allowBusyFlag)) throw new VerifyError("TYPE_VIOLATION", `${label}.allowBusyFlag 必须为布尔`);
  const parsePoint = (pt: unknown, pLabel: string) => {
    const o = exactKeys(pt, ["loadAvg1m", "hasCodexExec", "hasXcodebuild"], pLabel);
    if (!isNonNegFloat(o.loadAvg1m)) throw new VerifyError("TYPE_VIOLATION", `${pLabel}.loadAvg1m 必须为非负有限数`);
    if (!isBool(o.hasCodexExec) || !isBool(o.hasXcodebuild)) throw new VerifyError("TYPE_VIOLATION", `${pLabel}: 进程标记必须为布尔`);
    return { loadAvg1m: o.loadAvg1m, hasCodexExec: o.hasCodexExec, hasXcodebuild: o.hasXcodebuild };
  };
  const before = parsePoint(hl.before, `${label}.before`);
  const after = parsePoint(hl.after, `${label}.after`);
  const gate = exactKeys(hl.idleGate, ["maxBeforeLoadAvg1m", "maxAfterLoadAvg1m", "requireNoCodexExec", "requireNoXcodebuild", "passed"], `${label}.idleGate`);
  if (gate.maxBeforeLoadAvg1m !== MAX_BEFORE_LOAD_AVG_1M || gate.maxAfterLoadAvg1m !== MAX_AFTER_LOAD_AVG_1M
    || gate.requireNoCodexExec !== true || gate.requireNoXcodebuild !== true) {
    throw new VerifyError("CONTRACT_MISMATCH", `${label}.idleGate 阈值契约不符`);
  }
  const derivedPassed =
    before.loadAvg1m < MAX_BEFORE_LOAD_AVG_1M
    && after.loadAvg1m < MAX_AFTER_LOAD_AVG_1M
    && !before.hasCodexExec && !before.hasXcodebuild
    && !after.hasCodexExec && !after.hasXcodebuild;
  if (!isBool(gate.passed) || gate.passed !== derivedPassed) {
    throw new VerifyError("RECALC_MISMATCH", `${label}.idleGate.passed 与原始负载/进程标记重算不符`);
  }
  return { allowBusyFlag: hl.allowBusyFlag, before, after, idlePassed: derivedPassed };
}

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

interface RingContract {
  official: boolean; seed?: number; batches: number; samples: number; gateBatches: number[];
  allowDirty: boolean; allowBusy: boolean; allowNonStrict: boolean; expectedHead?: string; expectExceeded?: string[];
  commitExpectations?: Record<AdapterKey, CommitAdapterSnapshot>;
}
interface ColdstartContract {
  official: boolean; adapters: AdapterKey[]; runs: number; warmup: number; rssRuns: number;
  allowDirty: boolean; allowBusy: boolean; expectedHead?: string;
  commitExpectations?: Record<AdapterKey, CommitAdapterSnapshot>;
}

interface RingRow {
  name: string; innerOps: number; medP50: number; pooledP95: number;
  gateSpread: number; allSpread: number; iqrPct: number; winMinNs: number; winMaxNs: number; within15: boolean;
}

function validateRing(raw: string, c: RingContract): { sha: string; env: Record<string, string>; hostLoad: HostLoadSummary; rows: RingRow[]; exceeded: string[]; canonicalJson: string } {
  assertValidGateBatches(c.gateBatches, c.batches, 1, "ring.contract.gateBatches");
  const root = exactKeys(parseJsonStrict(raw, "ring"), [
    "schemaVersion", "benchmark", "timestampUtc", "gitCommitShaBefore", "gitCommitShaAfter",
    "worktreeDirtyBefore", "worktreeDirtyAfter", "eligibleForOfficialBaseline", "hostLoad",
    "environment", "config", "pools", "scenarios", "stability",
  ], "ring");
  if (root.schemaVersion !== 1 || root.benchmark !== "appserver-kit.replay-ring") {
    throw new VerifyError("CONTRACT_MISMATCH", "ring: 头部字段无效");
  }
  assertMatch(root.timestampUtc, ISO_UTC_RE, "ring.timestampUtc", "CONTRACT_MISMATCH");
  if (!isHex(root.gitCommitShaBefore, 40) || !isHex(root.gitCommitShaAfter, 40)) throw new VerifyError("TYPE_VIOLATION", "ring: SHA 格式错误");
  if (root.gitCommitShaBefore !== root.gitCommitShaAfter) throw new VerifyError("SHA_DRIFT", "ring: 采样前后 HEAD 漂移");
  if (c.expectedHead && root.gitCommitShaBefore !== c.expectedHead) throw new VerifyError("CONTRACT_MISMATCH", "ring: HEAD 与 --expected-head 不符");
  if (!isBool(root.worktreeDirtyBefore) || !isBool(root.worktreeDirtyAfter) || !isBool(root.eligibleForOfficialBaseline)) throw new VerifyError("TYPE_VIOLATION", "ring: dirty/eligible 必须为布尔");
  if (!c.allowDirty && (root.worktreeDirtyBefore || root.worktreeDirtyAfter)) throw new VerifyError("CONTRACT_MISMATCH", "ring: 工作区非干净状态");
  const hostLoad = validateHostLoad(root.hostLoad, "ring.hostLoad");

  const env = exactKeys(root.environment, ["bunVersion", "platform", "arch", "cpuModel"], "ring.environment");
  const bunVer = assertMatch(env.bunVersion, SEMVER_RE, "ring.environment.bunVersion");
  const plat = assertMatch(env.platform, /^(?:darwin|linux)$/, "ring.environment.platform", "CONTRACT_MISMATCH");
  assertMatch(env.arch, /^(?:arm64|aarch64|x64|x86_64)$/, "ring.environment.arch", "CONTRACT_MISMATCH");
  assertMatch(env.cpuModel, CPU_MODEL_RE, "ring.environment.cpuModel");
  if (c.official) {
    if (plat !== "darwin") throw new VerifyError("CONTRACT_MISMATCH", "ring: 正式基线须在 darwin 采集");
    if (bunVer !== PINNED_BUN) throw new VerifyError("CONTRACT_MISMATCH", `ring: Bun 版本需为 ${PINNED_BUN}`);
    if (c.commitExpectations && (bunVer !== c.commitExpectations.claude.bunPin || bunVer !== c.commitExpectations.agy.bunPin)) {
      throw new VerifyError("CONTRACT_MISMATCH", "ring: Bun 版本与受检提交 .bun-version 不符");
    }
  }

  const cfg = exactKeys(root.config, ["seed", "batches", "gateBatches", "samplesPerBatch", "ringMaxFrames", "ringMaxBytes", "framePoolSize", "scenarioOrder"], "ring.config");
  if (!isNonNegInt(cfg.seed)) throw new VerifyError("TYPE_VIOLATION", "ring.config.seed");
  if (c.seed !== undefined && cfg.seed !== c.seed) throw new VerifyError("CONTRACT_MISMATCH", "ring: seed 不匹配");
  if (!isPosInt(cfg.batches) || !isPosInt(cfg.samplesPerBatch)) throw new VerifyError("TYPE_VIOLATION", "ring.config.batches/samples");
  if (cfg.batches !== c.batches || cfg.samplesPerBatch !== c.samples) throw new VerifyError("CONTRACT_MISMATCH", "ring: batches/samples 不匹配契约");
  if (cfg.ringMaxFrames !== 2048 || cfg.ringMaxBytes !== 16_777_216 || cfg.framePoolSize !== 4096) throw new VerifyError("CONTRACT_MISMATCH", "ring: 环配置常量不匹配");
  if (!Array.isArray(cfg.gateBatches) || !cfg.gateBatches.every(isPosInt)) throw new VerifyError("TYPE_VIOLATION", "ring.config.gateBatches");
  assertValidGateBatches(cfg.gateBatches, c.batches, 1, "ring.config.gateBatches");
  if (JSON.stringify(cfg.gateBatches) !== JSON.stringify(c.gateBatches)) throw new VerifyError("CONTRACT_MISMATCH", "ring: gateBatches 不匹配");
  const expectedOrder = EXPECTED_SCENARIOS.map((s) => s.name);
  if (!Array.isArray(cfg.scenarioOrder) || JSON.stringify(cfg.scenarioOrder) !== JSON.stringify(expectedOrder)) throw new VerifyError("CONTRACT_MISMATCH", "ring: scenarioOrder 不匹配");

  const pools = exactKeys(root.pools, ["delta", "statusBroadcast"], "ring.pools");
  const dp = exactKeys(pools.delta, ["count", "minBytes", "meanBytes", "maxBytes"], "ring.pools.delta");
  if (dp.count !== 4096 || !isPosInt(dp.minBytes) || !isPosFloat(dp.meanBytes) || !isPosInt(dp.maxBytes) || dp.minBytes > dp.maxBytes) throw new VerifyError("TYPE_VIOLATION", "ring.pools.delta");
  if (dp.meanBytes < dp.minBytes || dp.meanBytes > dp.maxBytes) throw new VerifyError("RECALC_MISMATCH", "ring.pools.delta.meanBytes 超出 [minBytes, maxBytes]");
  const sp = exactKeys(pools.statusBroadcast, ["count", "minBytes", "meanBytes", "maxBytes", "variants"], "ring.pools.statusBroadcast");
  if (sp.count !== 4096 || !isPosInt(sp.minBytes) || !isPosFloat(sp.meanBytes) || !isPosInt(sp.maxBytes) || sp.minBytes > sp.maxBytes) throw new VerifyError("TYPE_VIOLATION", "ring.pools.statusBroadcast");
  if (sp.meanBytes < sp.minBytes || sp.meanBytes > sp.maxBytes) throw new VerifyError("RECALC_MISMATCH", "ring.pools.statusBroadcast.meanBytes 超出 [minBytes, maxBytes]");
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
      if (!isSignedInt(b.allocHeapDeltaBytes) || !isSignedInt(b.retainedHeapDeltaBytes)) {
        throw new VerifyError("TYPE_VIOLATION", `${spec.name}[${i}]: heap delta 必须为有符号安全整数`);
      }
      if (!isInt32(b.checksum)) {
        throw new VerifyError("TYPE_VIOLATION", `${spec.name}[${i}]: checksum 超出有符号 32 位整数范围 [${MIN_INT32}, ${MAX_INT32}]`);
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
  const derivedRingEligible =
    !root.worktreeDirtyBefore && !root.worktreeDirtyAfter
    && plat === "darwin" && bunVer === PINNED_BUN
    && cfg.seed === OFFICIAL_SEED && cfg.batches === 5 && cfg.samplesPerBatch === 40
    && JSON.stringify(cfg.gateBatches) === "[1,2,3]"
    && !hostLoad.allowBusyFlag && hostLoad.idlePassed
    && exceeded.length === 0;
  if (root.eligibleForOfficialBaseline !== derivedRingEligible) {
    throw new VerifyError("ELIGIBILITY_MISMATCH", `ring.eligibleForOfficialBaseline 应为 ${derivedRingEligible}`);
  }
  if (c.expectExceeded && JSON.stringify(exceeded) !== JSON.stringify(c.expectExceeded)) {
    throw new VerifyError("CONTRACT_MISMATCH", `ring: 预期超标 [${c.expectExceeded.join(",")}]，实际 [${exceeded.join(",")}]`);
  }
  if (!c.allowNonStrict && exceeded.length > 0) {
    throw new VerifyError("RING_VARIANCE_THRESHOLD_EXCEEDED", `前 ${c.gateBatches.length} 批精确 BigInt 波动 >= 15%: ${exceeded.join(",")}`, 3);
  }
  if (!c.allowBusy && !hostLoad.idlePassed) {
    throw new VerifyError("HOST_NOT_IDLE", `ring: 宿主机未满足空闲门禁 (before=${hostLoad.before.loadAvg1m}<4, after=${hostLoad.after.loadAvg1m}<8, codex=${hostLoad.before.hasCodexExec || hostLoad.after.hasCodexExec}, xcode=${hostLoad.before.hasXcodebuild || hostLoad.after.hasXcodebuild})`);
  }
  if (c.official && hostLoad.allowBusyFlag) {
    throw new VerifyError("ELIGIBILITY_MISMATCH", "ring: 带 --allow-busy 的样本永不具正式资格");
  }
  if (!c.allowBusy && hostLoad.allowBusyFlag) {
    throw new VerifyError("ELIGIBILITY_MISMATCH", "ring: 样本启用了 --allow-busy，烟测校验需显式传 --allow-busy");
  }
  if (c.official && !derivedRingEligible) {
    throw new VerifyError("ELIGIBILITY_MISMATCH", "ring: 不满足正式基线资格");
  }
  const canonicalJson = formatCanonicalRingJson(root);
  assertNoSensitiveText(canonicalJson, "ring.canonical");
  return { sha: root.gitCommitShaBefore, env: env as Record<string, string>, hostLoad, rows, exceeded, canonicalJson };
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

function validateColdstart(raw: string, c: ColdstartContract): { root: Record<string, unknown>; hostLoad: HostLoadSummary; canonicalJson: string } {
  const root = exactKeys(parseJsonStrict(raw, "coldstart"), [
    "schemaVersion", "benchmark", "timestampUtc", "gitCommitShaBefore", "gitCommitShaAfter",
    "worktreeDirtyBefore", "worktreeDirtyAfter", "eligibleForOfficialBaseline", "hostLoad", "environment", "config", "adapters",
  ], "coldstart");
  if (root.schemaVersion !== 1 || root.benchmark !== "adapters.coldstart") throw new VerifyError("CONTRACT_MISMATCH", "coldstart: 头部无效");
  assertMatch(root.timestampUtc, ISO_UTC_RE, "coldstart.timestampUtc", "CONTRACT_MISMATCH");
  if (!isHex(root.gitCommitShaBefore, 40) || !isHex(root.gitCommitShaAfter, 40)) throw new VerifyError("TYPE_VIOLATION", "coldstart: SHA 无效");
  if (root.gitCommitShaBefore !== root.gitCommitShaAfter) throw new VerifyError("SHA_DRIFT", "coldstart: 采样前后 HEAD 漂移");
  if (c.expectedHead && root.gitCommitShaBefore !== c.expectedHead) throw new VerifyError("CONTRACT_MISMATCH", "coldstart: HEAD 与 --expected-head 不符");
  if (!isBool(root.worktreeDirtyBefore) || !isBool(root.worktreeDirtyAfter) || !isBool(root.eligibleForOfficialBaseline)) throw new VerifyError("TYPE_VIOLATION", "coldstart: 布尔字段类型错");
  if (!c.allowDirty && (root.worktreeDirtyBefore || root.worktreeDirtyAfter)) throw new VerifyError("CONTRACT_MISMATCH", "coldstart: 工作区非干净状态");
  const hostLoad = validateHostLoad(root.hostLoad, "coldstart.hostLoad");

  const env = exactKeys(root.environment, ["os", "osVersion", "arch", "cpuModel", "bunVersion", "bunRevision", "rssTool"], "coldstart.env");
  const osName = assertMatch(env.os, /^(?:Darwin|Linux)$/, "coldstart.env.os", "CONTRACT_MISMATCH");
  assertMatch(env.osVersion, OS_VER_RE, "coldstart.env.osVersion");
  const arch = assertMatch(env.arch, /^(?:arm64|aarch64|x64|x86_64)$/, "coldstart.env.arch", "CONTRACT_MISMATCH");
  assertMatch(env.cpuModel, CPU_MODEL_RE, "coldstart.env.cpuModel");
  const envBunVer = assertMatch(env.bunVersion, SEMVER_RE, "coldstart.env.bunVersion");
  const envBunRev = assertMatch(env.bunRevision, BUN_REV_RE, "coldstart.env.bunRevision");
  const revPrefix = envBunRev.split("+", 1)[0];
  if (revPrefix !== envBunVer) {
    throw new VerifyError("CONTRACT_MISMATCH", `coldstart: bunRevision 前缀 (${revPrefix}) 与 environment.bunVersion (${envBunVer}) 矛盾`);
  }
  if (env.rssTool !== "bsd_time_l" && env.rssTool !== "gnu_time_v") throw new VerifyError("CONTRACT_MISMATCH", "coldstart: rssTool 无效");
  if ((osName === "Darwin" && env.rssTool !== "bsd_time_l") || (osName === "Linux" && env.rssTool !== "gnu_time_v")) {
    throw new VerifyError("CONTRACT_MISMATCH", `coldstart: os=${osName} 与 rssTool=${String(env.rssTool)} 矛盾`);
  }
  if (c.official) {
    if (osName !== "Darwin" || env.rssTool !== "bsd_time_l") {
      throw new VerifyError("CONTRACT_MISMATCH", "coldstart: 正式基线必须为 macOS Darwin + bsd_time_l（拒绝 Linux gnu_time_v）");
    }
    if (envBunVer !== PINNED_BUN) throw new VerifyError("CONTRACT_MISMATCH", `coldstart: Bun 需为 ${PINNED_BUN}`);
  }
  const expTarget = expectedBuildTarget(osName, arch);
  if (!expTarget) throw new VerifyError("CONTRACT_MISMATCH", "coldstart: 不支持的 os/arch 组合");

  const cfg = exactKeys(root.config, ["runs", "warmup", "rssRuns", "pollMs", "timeoutMs", "rpcTimeoutMs", "socketPathLimitBytes", "modeOrder"], "coldstart.config");
  if (!isPosInt(cfg.runs) || !isNonNegInt(cfg.warmup) || !isPosInt(cfg.rssRuns) || !isPosFloat(cfg.pollMs) || !isPosInt(cfg.timeoutMs) || !isPosInt(cfg.rpcTimeoutMs)) throw new VerifyError("TYPE_VIOLATION", "coldstart.config");
  if (cfg.runs !== c.runs || cfg.warmup !== c.warmup || cfg.rssRuns !== c.rssRuns || cfg.socketPathLimitBytes !== 100 || JSON.stringify(cfg.modeOrder) !== JSON.stringify(MODES)) {
    throw new VerifyError("CONTRACT_MISMATCH", "coldstart.config 与契约不符");
  }

  const adapters = exactKeys(root.adapters, c.adapters, "coldstart.adapters");
  let derivedEligible =
    !root.worktreeDirtyBefore && !root.worktreeDirtyAfter
    && !hostLoad.allowBusyFlag && hostLoad.idlePassed
    && osName === "Darwin" && env.rssTool === "bsd_time_l"
    && cfg.runs === OFFICIAL_CS_RUNS && cfg.warmup === OFFICIAL_CS_WARMUP && cfg.rssRuns === OFFICIAL_CS_RSS_RUNS
    && c.adapters.length === 2
    && envBunVer === PINNED_BUN;

  for (const key of c.adapters) {
    const meta = ADAPTER_DIRS[key];
    const a = exactKeys(adapters[key], [
      "name", "version", "expectedVersion", "versionMatchesPackageJson", "bunVersionPinned", "bunVersionMatchesPinned",
      "bunRevision", "buildTarget", "lockfileSha256", "binaryLabel", "source", "reuseVerified", "diskCacheState",
      "buildDurationMs", "binarySizeBytes", "sha256Before", "sha256After", "declaredMethodCount", "verification", "metrics", "memory",
    ], `coldstart.${key}`);
    if (a.name !== meta.binName) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: name 须为 ${meta.binName}`);
    const adVer = assertMatch(a.version, SEMVER_RE, `coldstart.${key}.version`);
    const adExpVer = assertMatch(a.expectedVersion, SEMVER_RE, `coldstart.${key}.expectedVersion`);
    const adBunPin = assertMatch(a.bunVersionPinned, SEMVER_RE, `coldstart.${key}.bunVersionPinned`);
    const adBunRev = assertMatch(a.bunRevision, BUN_REV_RE, `coldstart.${key}.bunRevision`);
    const adTarget = assertMatch(a.buildTarget, /^bun-(?:darwin|linux)-(?:arm64|x64)$/, `coldstart.${key}.buildTarget`, "CONTRACT_MISMATCH");
    const labelRe = new RegExp(`^(?:isolated-run|isolated-smoke|smoke-cache|diagnostic):${meta.binName}$`);
    assertMatch(a.binaryLabel, labelRe, `coldstart.${key}.binaryLabel`);
    if (adTarget !== expTarget) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: buildTarget=${adTarget} 与环境 ${expTarget} 不一致`);
    if (adBunRev !== envBunRev) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: bunRevision 与顶层 environment 不一致`);

    if (typeof a.source !== "string" || !(VALID_SOURCES as readonly string[]).includes(a.source)) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: source 非法`);
    if (typeof a.diskCacheState !== "string" || !(VALID_DISK_STATES as readonly string[]).includes(a.diskCacheState)) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: diskCacheState 非法`);
    if (!isHex(a.lockfileSha256, 64) || !isHex(a.sha256Before, 64) || !isHex(a.sha256After, 64)) throw new VerifyError("TYPE_VIOLATION", `coldstart.${key}: sha256 非法`);
    if (a.sha256Before !== a.sha256After) throw new VerifyError("SHA_DRIFT", `coldstart.${key}: 二进制 SHA-256 漂移`);
    if (!isPosInt(a.binarySizeBytes) || a.binarySizeBytes < MIN_BINARY_BYTES) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: 二进制体积低于 10 MiB`);
    if (a.buildDurationMs !== null && !isPosFloat(a.buildDurationMs)) throw new VerifyError("TYPE_VIOLATION", `coldstart.${key}: buildDurationMs 非法`);
    if (!isBool(a.versionMatchesPackageJson) || !isBool(a.bunVersionMatchesPinned) || !isBool(a.reuseVerified)) throw new VerifyError("TYPE_VIOLATION", `coldstart.${key}: 布尔字段非法`);

    // 校验版本匹配标志与原始版本字符串严格一致，杜绝矛盾声明
    if (a.versionMatchesPackageJson !== (adVer === adExpVer)) {
      throw new VerifyError("RECALC_MISMATCH", `coldstart.${key}: versionMatchesPackageJson 与 version/expectedVersion 矛盾`);
    }
    if (a.bunVersionMatchesPinned !== (envBunVer === adBunPin)) {
      throw new VerifyError("RECALC_MISMATCH", `coldstart.${key}: bunVersionMatchesPinned 与 environment.bunVersion/bunVersionPinned 矛盾`);
    }

    // 校验构建来源与 reuseVerified / diskCacheState / buildDurationMs / binaryLabel 语义一致
    if (a.source === "compiled_isolated_run") {
      if (a.reuseVerified !== false || a.diskCacheState !== "post_build_warm_page_cache" || !isPosFloat(a.buildDurationMs) || a.binaryLabel !== `isolated-run:${meta.binName}`) {
        throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: compiled_isolated_run 与 reuseVerified/diskCacheState/buildDurationMs/binaryLabel 矛盾`);
      }
      if (root.worktreeDirtyBefore || root.worktreeDirtyAfter) {
        throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: compiled_isolated_run 禁止在脏工作区声明`);
      }
    } else if (a.source === "compiled_smoke_dirty") {
      if (a.reuseVerified !== false || a.diskCacheState !== "post_build_warm_page_cache" || !isPosFloat(a.buildDurationMs)) {
        throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: compiled_smoke_dirty 与构建元数据矛盾`);
      }
    } else if (a.source === "reused_verified_cache") {
      const okHit = a.reuseVerified === true && a.diskCacheState === "reused_unpurged_page_cache" && a.buildDurationMs === null;
      const okFill = a.reuseVerified === false && a.diskCacheState === "post_build_warm_page_cache" && isPosFloat(a.buildDurationMs);
      if (!okHit && !okFill) {
        throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: reused_verified_cache 与 reuseVerified/diskCacheState/buildDurationMs 矛盾`);
      }
    } else if (a.source === "diagnostic_explicit_path") {
      if (a.reuseVerified !== false || a.diskCacheState !== "diagnostic_unpurged_page_cache" || a.buildDurationMs !== null) {
        throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: diagnostic_explicit_path 与构建元数据矛盾`);
      }
    }

    // 对受检提交存在且非脏工作区时，使用 git 不可变提交对象的独立预期值核对版本与锁文件摘要
    const snap = c.commitExpectations?.[key];
    if (snap && (c.official || (!root.worktreeDirtyBefore && !root.worktreeDirtyAfter))) {
      if (adExpVer !== snap.version || adBunPin !== snap.bunPin || a.lockfileSha256 !== snap.lockSha) {
        throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: expectedVersion/bunVersionPinned/lockfileSha256 与受检提交快照不符`);
      }
    }
    if (c.official) {
      if (adVer !== adExpVer || !a.versionMatchesPackageJson) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: 正式模式版本与 package.json 不一致`);
      if (adBunPin !== PINNED_BUN || !a.bunVersionMatchesPinned) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: 正式模式 bunVersionPinned 须为 ${PINNED_BUN}`);
    }

    if (!isPosInt(a.declaredMethodCount) || a.declaredMethodCount < meta.minMethods) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: declaredMethodCount 不足`);
    const v = exactKeys(a.verification, [
      "magicHex", "shebangRejected", "sizeCheckPassed", "versionChecksPassed",
      "capabilitiesChecksPassed", "initializeRpcChecksPassed", "privateMethodHidden", "allGracefulExitZero",
    ], `coldstart.${key}.verification`);
    if (!isHex(v.magicHex, 8)) throw new VerifyError("TYPE_VIOLATION", `coldstart.${key}.magicHex`);
    const allowedMagics = osName === "Darwin" ? DARWIN_MAGIC_HEX : LINUX_MAGIC_HEX;
    if (!allowedMagics.has(v.magicHex)) throw new VerifyError("CONTRACT_MISMATCH", `coldstart.${key}: magicHex 与 ${osName} 不符`);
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
    derivedEligible =
      derivedEligible
      && a.source === "compiled_isolated_run"
      && a.reuseVerified === false
      && a.diskCacheState === "post_build_warm_page_cache"
      && isPosFloat(a.buildDurationMs)
      && a.bunVersionMatchesPinned && adBunPin === envBunVer
      && a.versionMatchesPackageJson && adVer === adExpVer
      && allChecks;
  }
  if (root.eligibleForOfficialBaseline !== derivedEligible) throw new VerifyError("ELIGIBILITY_MISMATCH", `eligibleForOfficialBaseline 应为 ${derivedEligible}`);
  if (!c.allowBusy && !hostLoad.idlePassed) {
    throw new VerifyError("HOST_NOT_IDLE", `coldstart: 宿主机未满足空闲门禁 (before=${hostLoad.before.loadAvg1m}<4, after=${hostLoad.after.loadAvg1m}<8, codex=${hostLoad.before.hasCodexExec || hostLoad.after.hasCodexExec}, xcode=${hostLoad.before.hasXcodebuild || hostLoad.after.hasXcodebuild})`);
  }
  if (!c.allowBusy && hostLoad.allowBusyFlag) {
    throw new VerifyError("ELIGIBILITY_MISMATCH", "coldstart: 带 --allow-busy 的样本永不具正式资格（烟测校验需显式传 --allow-busy）");
  }
  if (c.official && !derivedEligible) throw new VerifyError("ELIGIBILITY_MISMATCH", "不满足正式基线资格");
  const canonicalJson = formatCanonicalColdstartJson(root);
  assertNoSensitiveText(canonicalJson, "coldstart.canonical");
  return { root, hostLoad, canonicalJson };
}

const f3 = (n: number): string => n.toFixed(3);

function splitChunks(label: "ring" | "coldstart", canonical: string): string[] {
  const parts: string[] = [];
  for (let i = 0; i < canonical.length; i += CHUNK_PAYLOAD_CHARS) parts.push(canonical.slice(i, i + CHUNK_PAYLOAD_CHARS));
  const sha = sha256Text(canonical);
  return parts.map((chunk, idx) => [
    `<!-- m02-chunk file=${label} index=${idx + 1} total=${parts.length} sha256=${sha} -->`,
    `### M0.2 原始脱敏规范化 JSON：\`${label}\`（第 ${idx + 1}/${parts.length} 部分）`,
    "", "```json", chunk, "```", "",
  ].join("\n"));
}

interface PrUrlConstraint {
  repo?: string;
  prNumber?: number;
}

function fmtHostLoad(label: string, hl: HostLoadSummary): string {
  return `- \`${label}\` 宿主空闲门禁：**${hl.idlePassed && !hl.allowBusyFlag ? "PASS" : "FAIL"}**（\`allowBusyFlag=${hl.allowBusyFlag}\`；开始 1 分钟负载 \`${hl.before.loadAvg1m}\` \`< 4\`，\`codex exec=${hl.before.hasCodexExec}\`，\`xcodebuild=${hl.before.hasXcodebuild}\`；结束 1 分钟负载 \`${hl.after.loadAvg1m}\` \`< 8\`，\`codex exec=${hl.after.hasCodexExec}\`，\`xcodebuild=${hl.after.hasXcodebuild}\`）`;
}

function renderMarkdown(
  ringRes: { sha: string; env: Record<string, string>; hostLoad: HostLoadSummary; rows: RingRow[]; canonicalJson: string },
  csRes: { root: Record<string, unknown>; hostLoad: HostLoadSummary; canonicalJson: string },
  bodyPath: string,
  commentPrefix?: string,
  commentUrls?: string[],
  prConstraint?: PrUrlConstraint,
): void {
  const ringCanon = ringRes.canonicalJson, csCanon = csRes.canonicalJson;
  const ringSha = sha256Text(ringCanon), csSha = sha256Text(csCanon);
  const ringRowsMd = ringRes.rows.map((r) =>
    `| \`${r.name}\` | ${r.innerOps} | ${f3(r.medP50)} | ${f3(r.pooledP95)} | ${f3(r.gateSpread)}% | ${f3(r.allSpread)}% | ${f3(r.iqrPct)}% | ${r.winMinNs}–${r.winMaxNs} | ${r.within15 ? "PASS" : "FAIL"} |`,
  ).join("\n");
  const adMap = csRes.root.adapters as Record<string, Record<string, any>>;
  const csRowsMd = (["claude", "agy"] as const).map((k) => {
    const a = adMap[k]!;
    const sk = a.metrics.socketReadyMs, ini = a.metrics.initializeReadyMs, ver = a.metrics.versionMs, cap = a.metrics.capabilitiesMs;
    const rss = a.memory.socket.startupPeakRssBytes;
    return `| \`${a.name}\` (${a.version}) | \`${a.buildTarget}\` | ${a.binarySizeBytes.toLocaleString("en-US")} B | ${f3(ver.p50Ms)} / ${f3(cap.p50Ms)} | ${sk.firstRunMs === null ? "—" : f3(sk.firstRunMs)} | ${f3(sk.p50Ms)} / ${f3(sk.p95Ms)} | ${f3(ini.p50Ms)} / ${f3(ini.p95Ms)} | ${rss.medianBytes.toLocaleString("en-US")} B | \`${a.sha256Before.slice(0, 12)}\` |`;
  }).join("\n");
  const fileRowsMd = PR_FILES_BUDGET.map((f) => {
    const cnt = countLinesForFile(ringRes.sha, f.path);
    return `| \`${f.path}\` | ${f.op} | ${cnt === null ? "—" : cnt} | ${f.budget} | ${f.note} |`;
  }).join("\n");
  const prRepoArg = prConstraint?.repo ?? "gaixianggeng/mimi-remote";
  const prNumArg = prConstraint?.prNumber ? String(prConstraint.prNumber) : "<PR编号>";

  const core = [
    "Refs #1221", "",
    "## 背景与目标", "",
    "按架构优化方案 v3 的 `M0.2` 切片，为 `bridges/appserver-kit` 补齐独立单测、`ReplayRing` 离线微基准、双 JSON 外部契约校验/建表入口与 Adapter 冷启动基准脚本。**零生产代码改动**，原样保留 `bridges/claude-sdk/test/session.test.ts`（368 行），沿用 `#744` 性能基线范围，本 PR 合并时保持父 Issue `#1221` 开放。", "",
    `- 受检提交：\`${ringRes.sha}\`（Bun \`${ringRes.env.bunVersion}\`，${ringRes.env.cpuModel}，${ringRes.env.platform}/${ringRes.env.arch}）`,
    "- 规范化脱敏 JSON SHA-256（由通过校验的解析对象重新序列化）：",
    `  - \`ring\`: \`${ringSha}\``,
    `  - \`coldstart\`: \`${csSha}\``,
    fmtHostLoad("ring", ringRes.hostLoad),
    fmtHostLoad("coldstart", csRes.hostLoad), "",
    "## 精确 9 文件变更清单（实际 `wc -l`）", "",
    "| 文件路径 | 操作 | 实际行数 | 计划预算 | 说明 |",
    "| --- | :---: | ---: | :---: | --- |",
    fileRowsMd, "",
    "> **行数超计划预算说明**：`ring.test.ts`、`bench-ring.ts`、`verify-bench.ts` 与 `bench-adapter-coldstart.sh` 超出早期计划估算，主要源于多轮 Codex 评审追加的防篡改双 JSON 契约、重复键与脱敏扫描、进程组租约/无锁信号取消监管、宿主空闲门禁、完整 CLI 反例自检与两阶段评论回填。仓库硬门禁 `scripts/check-source-size.sh`（生产 `<= 2,000`、测试 `<= 2,500`）已通过；按约定未通过压缩代码绕过限制，保持精确 9 文件单 PR 拆分。", "",
    "## 已执行验证与覆盖范围", "",
    "- 分层验证选用 **`quick`**（零生产改动，不升级 `full`；`quick` 不等于完整回归）；请于发布前确认同一受检提交的 `verify-change.sh --plan`、`verify-change.sh`、`check-source-size.sh`、`check-public-repo-safety.sh --pull-request` 及 GitHub PR Gate CI 结果均已附齐。", "",
    "## `ReplayRing` 5 批主表（展示保留 3 位小数；前 3 批精确 BigInt `< 15%` 门禁）", "",
    "> 当前 `ReplayRing` 仍使用数组实现，3 组 `wrapped` 游标（`2043`/`1029`/`15`）均跨过序号 `2048 → 2049` 的逻辑边界，物理环形缓冲跨界将在 `M1.4a` 生效。", "",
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
    "## 复跑命令", "",
    "```bash",
    "export PATH=\"$HOME/.bun/bin:$PATH\"",
    "HEAD_SHA=\"$(git rev-parse HEAD)\"",
    "bash ./scripts/verify-change.sh --plan && bash ./scripts/verify-change.sh",
    "bash ./scripts/check-source-size.sh",
    "bun bridges/appserver-kit/scripts/verify-bench.ts --self-test",
    "bash ./scripts/bench-adapter-coldstart.sh --self-test-cleanup",
    "bun bridges/appserver-kit/scripts/bench-ring.ts --seed 20260410 --runs 5 --samples 40 --strict-variance --json-out /tmp/m0-bench-ring.json",
    "bash ./scripts/bench-adapter-coldstart.sh --runs 10 --warmup 1 --rss-runs 3 --json-out /tmp/m0-bench-coldstart.json",
    `bun bridges/appserver-kit/scripts/verify-bench.ts --mode official --expected-head "$HEAD_SHA" --pr-repo ${prRepoArg} --pr-number ${prNumArg} --ring /tmp/m0-bench-ring.json --coldstart /tmp/m0-bench-coldstart.json --render-pr-body /tmp/m02-pr-body.md --render-comment-prefix /tmp/m02-pr-comment-`,
    "bun bridges/appserver-kit/scripts/verify-bench.ts --verify-reassembly --expected-head \"$HEAD_SHA\" --ring /tmp/m0-bench-ring.json --coldstart /tmp/m0-bench-coldstart.json --comment-prefix /tmp/m02-pr-comment-",
    "```", "",
    "## 风险与回滚", "",
    "- **主要风险与缓解**：① 正式产物编译到仓库外本轮独占 `runs/<id>/`，固定 `sha_before` 归档与单一真实 `bun` 路径，采样前后双核对 `HEAD`/dirty/SHA-256；② `ProcessGroupLease` 在组长尚未被 `wait()` 回收前完成整组 `SIGKILL` 再 reap，避免 PGID 复用误杀；③ `SIGINT`/`SIGTERM` 处理器不获取锁，在创建/登记临界区外统一触发退出清理；④ 双 JSON 拒绝重复键、IP/邮箱/路径样式，并要求采样开始/结束 1 分钟负载 `< 4` / `< 8` 且无 `codex exec`/`xcodebuild`；⑤ `agy` 沙箱使用系统 `/usr/bin/false` 隔离下游 CLI，避免 `bridges/agy-acp/src/agy/binary.ts:131` `ENOENT` 未监听 `error` 崩溃，保持零生产改动。",
    "- **回滚**：两父合并提交执行 `git revert -m 1 <merge-sha>`；squash 合并执行 `git revert <squash-sha>`；回滚后复跑 `bash ./scripts/check-claude-sdk-adapter.sh` 与 `bash ./scripts/check-agy-acp-adapter.sh`。`development-cache-path.sh adapter-bench` 共享缓存独立清理，仅确认无其他 Worktree 使用时删除。", "",
  ].join("\n");

  const inlineBlock = [
    "## 脱敏规范化 JSON", "",
    "<details><summary>bench-ring.json</summary>\n\n```json", ringCanon.trimEnd(), "```\n\n</details>", "",
    "<details><summary>bench-coldstart.json</summary>\n\n```json", csCanon.trimEnd(), "```\n\n</details>", "",
  ].join("\n");

  let finalBody = `${core}${inlineBlock}`;
  if (finalBody.length > MAX_BODY_CHARS || commentUrls !== undefined) {
    const comments = [...splitChunks("ring", ringCanon), ...splitChunks("coldstart", csCanon)];
    if (commentUrls !== undefined) {
      if (!prConstraint?.repo || !prConstraint?.prNumber) {
        throw new VerifyError("CONTRACT_MISMATCH", "使用 --comment-urls 回填链接时必须提供目标仓库与 PR 编号（--pr-repo + --pr-number 或 --pr-url / --pr-url-prefix）");
      }
      if (commentUrls.length !== comments.length) {
        throw new VerifyError("CONTRACT_MISMATCH", `--comment-urls 数量 (${commentUrls.length}) 与分片评论数 (${comments.length}) 不一致`);
      }
      const seenUrl = new Set<string>();
      const targetRepo = prConstraint.repo;
      const targetPr = prConstraint.prNumber;
      for (const u of commentUrls) {
        const um = COMMENT_URL_RE.exec(u);
        if (!um || seenUrl.has(u)) {
          throw new VerifyError("CONTRACT_MISMATCH", `无效、非 PR 或重复的评论链接: ${u}`);
        }
        const uRepo = um[1]!;
        const uPr = Number(um[2]!);
        if (uRepo !== targetRepo || uPr !== targetPr) {
          throw new VerifyError("CONTRACT_MISMATCH", `评论链接 ${u} 不属于目标 PR ${targetRepo}#${targetPr}`);
        }
        seenUrl.add(u);
      }
    }
    for (let i = 0; i < comments.length; i += 1) {
      const cText = comments[i]!;
      assertNoSensitiveText(cText, `comment#${i + 1}`);
      if (cText.length > MAX_COMMENT_CHARS) throw new VerifyError("CONTRACT_MISMATCH", `评论 #${i + 1} 超过 ${MAX_COMMENT_CHARS} 字符`);
      if (commentPrefix) {
        const fp = `${commentPrefix}${String(i + 1).padStart(2, "0")}.md`;
        mkdirSync(path.dirname(path.resolve(fp)), { recursive: true });
        writeFileSync(fp, cText, "utf8");
      }
    }
    const links = comments.map((_, i) => `- 评论 ${i + 1}/${comments.length}：${commentUrls ? commentUrls[i]! : `<待回填评论 ${i + 1} 链接>`}`).join("\n");
    finalBody = `${core}## 脱敏规范化 JSON（拆至本 PR 编号评论）\n\n${links}\n`;
  }
  assertNoSensitiveText(finalBody, "pr-body");
  if (finalBody.length > MAX_BODY_CHARS) throw new VerifyError("CONTRACT_MISMATCH", `PR 正文超过 ${MAX_BODY_CHARS} 字符: ${finalBody.length}`);
  mkdirSync(path.dirname(path.resolve(bodyPath)), { recursive: true });
  writeFileSync(bodyPath, finalBody, "utf8");
}

function verifyReassembly(ringCanonical: string, csCanonical: string, prefix: string): void {
  const dir = path.dirname(path.resolve(prefix));
  const base = path.basename(prefix);
  const files = readdirSync(dir).filter((f) => f.startsWith(base) && f.endsWith(".md")).sort();
  if (files.length === 0) throw new VerifyError("REASSEMBLY_MISMATCH", "未找到编号评论文件");
  const buckets: Record<"ring" | "coldstart", Map<number, { total: number; sha: string; body: string }>> = { ring: new Map(), coldstart: new Map() };
  for (const f of files) {
    const text = readFileSync(path.join(dir, f), "utf8");
    assertNoSensitiveText(text, f);
    if (text.length > MAX_COMMENT_CHARS) throw new VerifyError("REASSEMBLY_MISMATCH", `${f} 超过 ${MAX_COMMENT_CHARS} 字符`);
    const m = /^<!-- m02-chunk file=(ring|coldstart) index=(\d+) total=(\d+) sha256=([0-9a-f]{64}) -->\n[\s\S]*?\n```json\n([\s\S]*?)\n```\s*$/.exec(text);
    if (!m) throw new VerifyError("REASSEMBLY_MISMATCH", `${f}: 分片标记格式无效`);
    const label = m[1] as "ring" | "coldstart";
    const idx = Number(m[2]), total = Number(m[3]);
    if (!isPosInt(idx) || !isPosInt(total) || idx > total) throw new VerifyError("REASSEMBLY_MISMATCH", `${f}: 分片编号越界`);
    const bucket = buckets[label];
    if (bucket.has(idx)) throw new VerifyError("REASSEMBLY_MISMATCH", `${f}: 检测到重复分片 ${label}#${idx}`);
    bucket.set(idx, { total, sha: m[4]!, body: m[5]! });
  }
  const expected: Array<["ring" | "coldstart", string]> = [
    ["ring", ringCanonical],
    ["coldstart", csCanonical],
  ];
  for (const [label, canonical] of expected) {
    const map = buckets[label];
    if (map.size === 0) throw new VerifyError("REASSEMBLY_MISMATCH", `缺少 ${label} 分片`);
    const total = map.get(1)?.total ?? 0;
    if (map.size !== total) throw new VerifyError("REASSEMBLY_MISMATCH", `${label}: 分片数不完整`);
    const origSha = sha256Text(canonical);
    let joined = "";
    for (let i = 1; i <= total; i += 1) {
      const part = map.get(i);
      if (!part || part.total !== total || part.sha !== origSha) throw new VerifyError("REASSEMBLY_MISMATCH", `${label}: 分片 ${i} 缺失或头摘要不符`);
      joined += part.body;
    }
    assertNoSensitiveText(joined, `${label}.reassembled`);
    if (sha256Text(joined) !== origSha || joined !== canonical) throw new VerifyError("REASSEMBLY_MISMATCH", `${label}: 重组内容与规范化 JSON SHA-256 不符`);
  }
  process.stdout.write(`REASSEMBLY_OK files=${files.length}\n`);
}

function buildOfficialFixtures(
  sha: string,
  overrideN16?: [number, number, number, number, number],
  gateOverride?: number[],
  snapMap?: Record<AdapterKey, CommitAdapterSnapshot>,
) {
  const gateBatches = gateOverride ?? [1, 2, 3];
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
    const gP50 = gateBatches.map((g) => pat[g - 1]!);
    const ok = within15Exact(gP50);
    if (!ok) exceeded.push(s.name);
    scenarios[s.name] = {
      group: s.group, payloadKind: s.payloadKind, wrapped: s.wrapped, initialPushedFrames: s.init, cursor: s.cursor,
      expectedReturnedFrames: s.ret, sessionCount: s.sess, sinkMode: s.sink, warmupOps: s.warm, innerOps: s.inner,
      samplesPerBatch: 40, batches,
      summary: {
        allBatches: { batchCount: 5, medianOfBatchP50NsPerOp: nrank(pat, 50) / s.inner, meanOfBatchP50NsPerOp: Number(sumBig(pat)) / (5 * s.inner), pooledP50NsPerOp: nrank(pat, 50) / s.inner, pooledP95NsPerOp: nrank(pat, 95) / s.inner, p50SpreadPct: spreadRaw(pat), p95SpreadPct: spreadRaw(pat), p50IqrRatioPct: iqrRatioRaw(pat), medianAllocHeapDeltaBytes: -128, medianRetainedHeapDeltaBytes: 0 },
        gateSubset: { batchIndices: [...gateBatches], batchCount: gateBatches.length, medianOfBatchP50NsPerOp: nrank(gP50, 50) / s.inner, meanOfBatchP50NsPerOp: Number(sumBig(gP50)) / (gP50.length * s.inner), pooledP50NsPerOp: nrank(gP50, 50) / s.inner, pooledP95NsPerOp: nrank(gP50, 95) / s.inner, p50SpreadPct: spreadRaw(gP50), p95SpreadPct: spreadRaw(gP50), within15Pct: ok },
      },
    };
  }
  const mkIdleHostLoad = () => ({
    allowBusyFlag: false,
    before: { loadAvg1m: 0.85, hasCodexExec: false, hasXcodebuild: false },
    after: { loadAvg1m: 1.15, hasCodexExec: false, hasXcodebuild: false },
    idleGate: { maxBeforeLoadAvg1m: MAX_BEFORE_LOAD_AVG_1M, maxAfterLoadAvg1m: MAX_AFTER_LOAD_AVG_1M, requireNoCodexExec: true, requireNoXcodebuild: true, passed: true },
  });
  const ring = {
    schemaVersion: 1, benchmark: "appserver-kit.replay-ring", timestampUtc: "2026-12-09T00:00:00.000Z",
    gitCommitShaBefore: sha, gitCommitShaAfter: sha, worktreeDirtyBefore: false, worktreeDirtyAfter: false,
    eligibleForOfficialBaseline: exceeded.length === 0 && JSON.stringify(gateBatches) === "[1,2,3]",
    hostLoad: mkIdleHostLoad(),
    environment: { bunVersion: PINNED_BUN, platform: "darwin", arch: "arm64", cpuModel: "Synthetic CPU" },
    config: { seed: OFFICIAL_SEED, batches: 5, gateBatches: [...gateBatches], samplesPerBatch: 40, ringMaxFrames: 2048, ringMaxBytes: 16_777_216, framePoolSize: 4096, scenarioOrder: EXPECTED_SCENARIOS.map((s): string => s.name) },
    pools: { delta: { count: 4096, minBytes: 240, meanBytes: 280, maxBytes: 320 }, statusBroadcast: { count: 4096, minBytes: 260, meanBytes: 360, maxBytes: 440, variants: { busy: 1024, waitingApproval: 1024, waitingInput: 1024, released: 1024 } } },
    scenarios, stability: { thresholdPct: 15, operator: "<", metric: "exact_bigint_gate_p50_spread_pct", gateBatches: [...gateBatches], allWithinThreshold: exceeded.length === 0, exceededScenarios: exceeded },
  };
  const mkMetric = (v: number, runs = 10) => ({ warmupSamplesMs: [v + 1], firstRunMs: v + 1, runs, samplesMs: Array(runs).fill(v), meanMs: v, p50Ms: v, p95Ms: v, minMs: v, maxMs: v, iqrMs: 0, p95Rank1Based: Math.ceil(0.95 * runs), p95EqualsMax: Math.ceil(0.95 * runs) === runs });
  const mkAd = (key: AdapterKey) => {
    const info = ADAPTER_DIRS[key];
    const snap = snapMap?.[key];
    const ver = snap?.version ?? info.defaultVer;
    const pin = snap?.bunPin ?? PINNED_BUN;
    const lockSha = snap?.lockSha ?? "a".repeat(64);
    return {
      name: info.binName, version: ver, expectedVersion: ver, versionMatchesPackageJson: true,
      bunVersionPinned: pin, bunVersionMatchesPinned: true, bunRevision: `${PINNED_BUN}+test`,
      buildTarget: "bun-darwin-arm64", lockfileSha256: lockSha, binaryLabel: `isolated-run:${info.binName}`,
      source: "compiled_isolated_run", reuseVerified: false, diskCacheState: "post_build_warm_page_cache",
      buildDurationMs: 1200.5, binarySizeBytes: 60_000_000, sha256Before: "b".repeat(64), sha256After: "b".repeat(64),
      declaredMethodCount: info.minMethods,
      verification: { magicHex: "cffaedfe", shebangRejected: true, sizeCheckPassed: true, versionChecksPassed: true, capabilitiesChecksPassed: true, initializeRpcChecksPassed: true, privateMethodHidden: true, allGracefulExitZero: true },
      metrics: { versionMs: mkMetric(10), capabilitiesMs: mkMetric(18), socketReadyMs: mkMetric(35), initializeReadyMs: mkMetric(38) },
      memory: { memoryScope: "startup_to_initialize_and_exit_peak_rss_not_steady_idle", rssUnit: "bytes", version: { rssRuns: 3, startupPeakRssBytes: { samples: [40_000_000, 41_000_000, 42_000_000], medianBytes: 41_000_000, maxBytes: 42_000_000 }, startupPeakFootprintBytes: null }, capabilities: { rssRuns: 3, startupPeakRssBytes: { samples: [45_000_000, 46_000_000, 47_000_000], medianBytes: 46_000_000, maxBytes: 47_000_000 }, startupPeakFootprintBytes: null }, socket: { rssRuns: 3, startupPeakRssBytes: { samples: [55_000_000, 56_000_000, 57_000_000], medianBytes: 56_000_000, maxBytes: 57_000_000 }, startupPeakFootprintBytes: { samples: [48_000_000, 49_000_000, 50_000_000], medianBytes: 49_000_000, maxBytes: 50_000_000 } } },
    };
  };
  const cs = {
    schemaVersion: 1, benchmark: "adapters.coldstart", timestampUtc: "2026-12-09T00:00:00.000Z",
    gitCommitShaBefore: sha, gitCommitShaAfter: sha, worktreeDirtyBefore: false, worktreeDirtyAfter: false,
    eligibleForOfficialBaseline: true,
    hostLoad: mkIdleHostLoad(),
    environment: { os: "Darwin", osVersion: "27.3", arch: "arm64", cpuModel: "Synthetic CPU", bunVersion: PINNED_BUN, bunRevision: `${PINNED_BUN}+test`, rssTool: "bsd_time_l" },
    config: { runs: 10, warmup: 1, rssRuns: 3, pollMs: 1, timeoutMs: 10_000, rpcTimeoutMs: 5000, socketPathLimitBytes: 100, modeOrder: [...MODES] },
    adapters: { claude: mkAd("claude"), agy: mkAd("agy") },
  };
  return { ring, cs };
}

function runSelfTest(): void {
  const dir = mkdtempSync(path.join(os.tmpdir(), "m02-verify-selftest-"));
  const selfPath = path.join(import.meta.dir, "verify-bench.ts");
  const benchRingPath = path.join(import.meta.dir, "bench-ring.ts");
  const sha = "68fdfac4fd9dac2b48b40cb4e64cc0c0f991541b";
  const snapRes = readCommitExpectations(sha);
  if (!snapRes.ok) throw new Error(`self-test requires local commit ${sha}: ${snapRes.reason}`);
  const snapMap = snapRes.data;
  const mkBase = (ov?: [number, number, number, number, number], g?: number[]) => buildOfficialFixtures(sha, ov, g, snapMap);
  const invoke = (args: string[]) => Bun.spawnSync([process.execPath, selfPath, ...args], { stdout: "pipe", stderr: "pipe" });
  const runPair = (ringText: string, csText: string, extra: string[] = []) => {
    const rp = path.join(dir, "r.json"), cp = path.join(dir, "c.json");
    writeFileSync(rp, ringText, "utf8"); writeFileSync(cp, csText, "utf8");
    return invoke(["--mode", "official", "--expected-head", sha, "--ring", rp, "--coldstart", cp, ...extra]);
  };
  const expectFail = (label: string, res: ReturnType<typeof invoke>, expCode: number, expTag: string) => {
    const err = res.stderr.toString();
    if (res.exitCode !== expCode || !err.includes(`ERROR_CODE=${expTag}`)) {
      throw new Error(`self-test ${label}: expected rc=${expCode} ${expTag}, got rc=${res.exitCode} stderr=${err.trim()}`);
    }
  };
  let positives = 0;
  let negatives = 0;
  try {
    const base = mkBase();
    const bodyOut = path.join(dir, "body.md"), cPrefix = path.join(dir, "c-");
    // 正例 1：同 SHA 完整双 JSON 正式模式 + 阶段 1 渲染
    const ok = runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, "--render-comment-prefix", cPrefix]);
    if (ok.exitCode !== 0) throw new Error(`base official failed: ${ok.stderr.toString()}`);
    const bodyText = readFileSync(bodyOut, "utf8");
    if (bodyText.split("\n")[0]?.trim() !== "Refs #1221" || bodyText.length > MAX_BODY_CHARS) throw new Error("bad rendered PR body");
    for (const mustHave of ["## 精确 9 文件变更清单", "行数超计划预算说明", "## 复跑命令", "## 风险与回滚", "宿主空闲门禁", ...PR_FILES_BUDGET.map((f) => f.path)]) {
      if (!bodyText.includes(mustHave)) throw new Error(`rendered PR body missing section/file: ${mustHave}`);
    }
    positives += 1;

    // 正例 2：两阶段评论拆分、同 PR 精确数量链接回填与严格契约重组 SHA-256 校验（含尾随 LF）
    const cFiles = readdirSync(dir).filter((f) => f.startsWith("c-") && f.endsWith(".md")).sort();
    const chunkUrls = cFiles.map((_, idx) => `https://github.com/example/repo/pull/1#issuecomment-${idx + 1}`);
    const phase2 = runPair(`${JSON.stringify(base.ring, null, 2)}\n`, `${JSON.stringify(base.cs, null, 2)}\n`, [
      "--render-pr-body", bodyOut, "--render-comment-prefix", cPrefix, "--pr-repo", "example/repo", "--pr-number", "1", "--comment-urls", chunkUrls.join(","),
    ]);
    if (phase2.exitCode !== 0) throw new Error(`comment phase2 render failed: ${phase2.stderr.toString()}`);
    if (readFileSync(bodyOut, "utf8").includes("<待回填")) throw new Error("phase2 still contains placeholder");
    const reasm = invoke(["--verify-reassembly", "--expected-head", sha, "--ring", path.join(dir, "r.json"), "--coldstart", path.join(dir, "c.json"), "--comment-prefix", cPrefix]);
    if (reasm.exitCode !== 0) throw new Error(`reassembly failed: ${reasm.stderr.toString()}`);
    positives += 1;

    // 正例 3：略低于 15% 精确 BigInt 边界通过
    const below = mkBase([1110001, 1200000, 1290000, 1200000, 1200000]);
    if (runPair(JSON.stringify(below.ring), JSON.stringify(below.cs)).exitCode !== 0) throw new Error("just_below_15pct should pass");
    positives += 1;

    // 正例 4：恰好 15% 在非严格烟测下可读且标超标
    const ex15 = mkBase([111, 120, 129, 120, 120]);
    const ex15Path = path.join(dir, "ex15.json");
    writeFileSync(ex15Path, JSON.stringify(ex15.ring), "utf8");
    const nonStrict = invoke(["--mode", "smoke", "--ring", ex15Path, "--batches", "5", "--samples", "40", "--gate-batches", "1,2,3", "--allow-non-strict", "--expect-exceeded", "publishAll_noop_n16"]);
    if (nonStrict.exitCode !== 0) throw new Error(`non-strict exact 15 failed: ${nonStrict.stderr.toString()}`);
    positives += 1;

    // 正例 5（P3-6）：bench-ring --self-test-gate 无 --json-out 时 stdout 完整写出 (>64 KiB) 且可过非严格烟测
    const gateProc = Bun.spawnSync([process.execPath, benchRingPath, "--self-test-gate"], { stdout: "pipe", stderr: "pipe" });
    if (gateProc.exitCode !== 1 || !gateProc.stderr.toString().includes("ERROR_CODE=RING_VARIANCE_THRESHOLD_EXCEEDED")) {
      throw new Error(`bench-ring stdout gate failed: rc=${gateProc.exitCode} err=${gateProc.stderr.toString()}`);
    }
    const gateStdout = gateProc.stdout.toString();
    if (Buffer.byteLength(gateStdout, "utf8") <= 65536) throw new Error(`bench-ring stdout unexpectedly small: ${gateStdout.length}`);
    const gatePipeFile = path.join(dir, "gate-stdout.json");
    writeFileSync(gatePipeFile, gateStdout, "utf8");
    const gateSmoke = invoke(["--mode", "smoke", "--ring", gatePipeFile, "--batches", "5", "--samples", "40", "--gate-batches", "1,2,3", "--allow-dirty", "--allow-non-strict", "--expect-exceeded", "publishAll_noop_n16"]);
    if (gateSmoke.exitCode !== 0) throw new Error(`bench-ring stdout smoke verify failed: ${gateSmoke.stderr.toString()}`);
    positives += 1;

    // 正例 6（r3 P2-3）：bench-ring --self-test-probe 验证含空格 Xcode 路径、xctest 与 codex exec 独立 comm 探测
    const probeProc = Bun.spawnSync([process.execPath, benchRingPath, "--self-test-probe"], { stdout: "pipe", stderr: "pipe" });
    if (probeProc.exitCode !== 0 || !probeProc.stdout.toString().includes("BENCH_RING_PROBE_SELFTEST_OK")) {
      throw new Error(`bench-ring probe self-test failed: rc=${probeProc.exitCode} err=${probeProc.stderr.toString()}`);
    }
    positives += 1;

    // 反例（官方双 JSON 单条件篡改）
    const pairCases: Array<[string, () => [string, string], number, string, string[]?]> = [
      ["empty_ring", () => ["", JSON.stringify(base.cs)], 1, "EMPTY_INPUT"],
      ["missing_sample", () => { const f = mkBase(); f.ring.scenarios.push_full_2048.batches[0].windowElapsedNs.pop(); return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      ["bool_window", () => { const f = mkBase(); f.ring.scenarios.push_full_2048.batches[0].windowElapsedNs[0] = true; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "TYPE_VIOLATION"],
      ["bool_innerOps", () => { const f = mkBase(); f.ring.scenarios.push_full_2048.innerOps = true; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "TYPE_VIOLATION"],
      ["fake_13_scenarios", () => { const f = mkBase(); f.ring.config.scenarioOrder = Array.from({ length: 13 }, (_, i) => `fake_${i}`); return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      ["swapped_order", () => { const f = mkBase(); [f.ring.config.scenarioOrder[0], f.ring.config.scenarioOrder[1]] = [f.ring.config.scenarioOrder[1]!, f.ring.config.scenarioOrder[0]!]; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      ["unsafe_int", () => { const f = mkBase(); f.ring.scenarios.push_full_2048.batches[0].windowElapsedNs[0] = 9007199254740992; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "TYPE_VIOLATION"],
      ["extra_key_ring", () => { const f = mkBase(); (f.ring as any).rawEnv = {}; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "SCHEMA_KEY_MISMATCH"],
      ["tampered_p50", () => { const f = mkBase(); f.ring.scenarios.push_full_2048.batches[0].p50NsPerOp += 1; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["tampered_gate_16pct", () => { const f = mkBase([92, 100, 108, 100, 100]); f.ring.stability = { ...f.ring.stability, allWithinThreshold: true, exceededScenarios: [] }; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["exact_15pct_threshold", () => { const f = mkBase([111, 120, 129, 120, 120]); return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 3, "RING_VARIANCE_THRESHOLD_EXCEEDED"],
      ["exact_15pct_forged_true", () => { const f = mkBase([111, 120, 129, 120, 120]); f.ring.scenarios.publishAll_noop_n16.summary.gateSubset.within15Pct = true; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["cs_bool_latency", () => { const f = mkBase(); f.cs.adapters.claude.metrics.socketReadyMs.samplesMs[0] = true as any; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "TYPE_VIOLATION"],
      ["cs_missing_rss_mode", () => { const f = mkBase(); delete (f.cs.adapters.agy.memory as any).capabilities; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "SCHEMA_KEY_MISMATCH"],
      ["cs_tampered_rss_med", () => { const f = mkBase(); f.cs.adapters.claude.memory.socket.startupPeakRssBytes.medianBytes = 1; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["cs_init_before_socket", () => { const f = mkBase(); f.cs.adapters.claude.metrics.initializeReadyMs = { ...f.cs.adapters.claude.metrics.socketReadyMs, samplesMs: Array(10).fill(30), meanMs: 30, p50Ms: 30, p95Ms: 30, minMs: 30, maxMs: 30 }; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "ORDERING_VIOLATION"],
      ["cs_sha_drifted", () => { const f = mkBase(); f.cs.adapters.claude.sha256After = "c".repeat(64); return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "SHA_DRIFT"],
      ["cs_forged_eligible", () => { const f = mkBase(); f.cs.adapters.claude.source = "reused_verified_cache"; f.cs.adapters.claude.reuseVerified = true; f.cs.adapters.claude.diskCacheState = "reused_unpurged_page_cache"; f.cs.adapters.claude.buildDurationMs = null as any; f.cs.adapters.claude.binaryLabel = "smoke-cache:mimi-claude-adapter"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "ELIGIBILITY_MISMATCH"],
      ["cs_extra_stderr_key", () => { const f = mkBase(); (f.cs.adapters.agy as any).stderr = "x"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "SCHEMA_KEY_MISMATCH"],
      ["cs_head_mismatch", () => { const f = mkBase(); f.cs.gitCommitShaBefore = f.cs.gitCommitShaAfter = "f".repeat(40); return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      // P2-1 新增反例
      ["cs_official_linux_gnu_time", () => { const f = mkBase(); f.cs.environment.os = "Linux"; f.cs.environment.rssTool = "gnu_time_v"; f.cs.adapters.claude.buildTarget = f.cs.adapters.agy.buildTarget = "bun-linux-arm64"; f.cs.adapters.claude.verification.magicHex = f.cs.adapters.agy.verification.magicHex = "7f454c46"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      ["cs_bun_pinned_contradiction", () => { const f = mkBase(); f.cs.adapters.claude.bunVersionPinned = "1.2.21"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["cs_expected_version_contradiction", () => { const f = mkBase(); f.cs.adapters.claude.expectedVersion = "0.2.9"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["cs_isolated_reuse_true", () => { const f = mkBase(); f.cs.adapters.claude.reuseVerified = true; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      ["cs_isolated_build_null", () => { const f = mkBase(); f.cs.adapters.claude.buildDurationMs = null as any; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      ["cs_target_arch_mismatch", () => { const f = mkBase(); f.cs.adapters.agy.buildTarget = "bun-darwin-x64"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      ["cs_bun_revision_mismatch", () => { const f = mkBase(); f.cs.adapters.agy.bunRevision = `${PINNED_BUN}+other`; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      // P2-2 新增反例（含发布入口 --render-pr-body）
      ["ring_dup_key_shadow_env", () => { const raw = JSON.stringify(base.ring).replace('"environment":{', '"environment":{"leaked":"x"},"environment":{'); return [raw, JSON.stringify(base.cs)]; }, 1, "DUPLICATE_JSON_KEY", ["--render-pr-body", path.join(dir, "bad1.md")]],
      ["ring_dup_key_unicode_escape", () => { const raw = JSON.stringify(base.ring).replace('"seed":', '"\\u0073eed":1,"seed":'); return [raw, JSON.stringify(base.cs)]; }, 1, "DUPLICATE_JSON_KEY"],
      ["cs_dup_key_shadow", () => { const raw = JSON.stringify(base.cs).replace('"rssTool":"bsd_time_l"', '"rssTool":"gnu_time_v","rssTool":"bsd_time_l"'); return [JSON.stringify(base.ring), raw]; }, 1, "DUPLICATE_JSON_KEY"],
      ["ring_cpu_model_local_path", () => { const f = mkBase(); f.ring.environment.cpuModel = "/Users/demo/secret"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "UNSAFE_STRING", ["--render-pr-body", path.join(dir, "bad2.md")]],
      ["cs_cpu_model_tilde_path", () => { const f = mkBase(); f.cs.environment.cpuModel = "~/code/host"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "UNSAFE_STRING", ["--render-pr-body", path.join(dir, "bad3.md")]],
      ["cs_lockfile_sha_mismatch_commit", () => { const f = mkBase(); f.cs.adapters.claude.lockfileSha256 = "0".repeat(64); return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      ["cs_version_mismatch_commit", () => { const f = mkBase(); f.cs.adapters.claude.version = f.cs.adapters.claude.expectedVersion = "9.9.9"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      // r2 P2-3：bunRevision 版本前缀矛盾
      ["cs_bun_revision_prefix_mismatch", () => { const f = mkBase(); f.cs.environment.bunRevision = f.cs.adapters.claude.bunRevision = f.cs.adapters.agy.bunRevision = "9.4.5+synthetic"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "CONTRACT_MISMATCH"],
      // r2 P2-4：IP / 邮箱形态进入 cpuModel 与发布入口
      ["ring_cpu_model_ipv4", () => { const f = mkBase(); f.ring.environment.cpuModel = "CPU 192.0.2.10"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "UNSAFE_STRING", ["--render-pr-body", path.join(dir, "bad4.md")]],
      ["cs_cpu_model_ipv4", () => { const f = mkBase(); f.cs.environment.cpuModel = "198.51.100.7"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "UNSAFE_STRING", ["--render-pr-body", path.join(dir, "bad5.md")]],
      ["ring_cpu_model_email", () => { const f = mkBase(); f.ring.environment.cpuModel = "demo@example.invalid"; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "UNSAFE_STRING", ["--render-pr-body", path.join(dir, "bad6.md")]],
      // r2 P2-5：宿主空闲门禁与 --allow-busy
      ["ring_busy_before_load_4", () => { const f = mkBase(); f.ring.hostLoad.before.loadAvg1m = 4; f.ring.hostLoad.idleGate.passed = false; f.ring.eligibleForOfficialBaseline = false; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "HOST_NOT_IDLE"],
      ["ring_busy_after_load_8", () => { const f = mkBase(); f.ring.hostLoad.after.loadAvg1m = 8; f.ring.hostLoad.idleGate.passed = false; f.ring.eligibleForOfficialBaseline = false; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "HOST_NOT_IDLE"],
      ["ring_busy_codex_exec", () => { const f = mkBase(); f.ring.hostLoad.before.hasCodexExec = true; f.ring.hostLoad.idleGate.passed = false; f.ring.eligibleForOfficialBaseline = false; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "HOST_NOT_IDLE"],
      ["ring_allow_busy_official", () => { const f = mkBase(); f.ring.hostLoad.allowBusyFlag = true; f.ring.eligibleForOfficialBaseline = false; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "ELIGIBILITY_MISMATCH"],
      ["cs_busy_xcodebuild", () => { const f = mkBase(); f.cs.hostLoad.after.hasXcodebuild = true; f.cs.hostLoad.idleGate.passed = false; f.cs.eligibleForOfficialBaseline = false; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "HOST_NOT_IDLE"],
      ["cs_busy_forged_idle_gate", () => { const f = mkBase(); f.cs.hostLoad.before.loadAvg1m = 5.5; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["cs_allow_busy_forged_eligible", () => { const f = mkBase(); f.cs.hostLoad.allowBusyFlag = true; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "ELIGIBILITY_MISMATCH"],
      // r2 P3-7：帧池 meanBytes 越界与 checksum 超出 int32
      ["ring_pool_delta_mean_oob_high", () => { const f = mkBase(); f.ring.pools.delta.meanBytes = f.ring.pools.delta.maxBytes + 1; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["ring_pool_status_mean_oob_low", () => { const f = mkBase(); f.ring.pools.statusBroadcast.meanBytes = f.ring.pools.statusBroadcast.minBytes - 0.5; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "RECALC_MISMATCH"],
      ["ring_checksum_oob_int32_high", () => { const f = mkBase(); f.ring.scenarios.push_full_2048.batches[0].checksum = 2_147_483_648; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "TYPE_VIOLATION"],
      ["ring_checksum_oob_int32_low", () => { const f = mkBase(); f.ring.scenarios.push_full_2048.batches[0].checksum = -2_147_483_649; return [JSON.stringify(f.ring), JSON.stringify(f.cs)]; }, 1, "TYPE_VIOLATION"],
    ];
    for (const [label, mk, expCode, expTag, extra] of pairCases) {
      const [rt, ct] = mk();
      expectFail(label, runPair(rt, ct, extra ?? []), expCode, expTag);
      negatives += 1;
    }

    // r2 P2-3：expectedHead 在本地仓库不存在时必须失败（禁止静默跳过快照核对）
    const ghostSha = "deadbeef".repeat(5);
    const ghost = buildOfficialFixtures(ghostSha);
    const grp = path.join(dir, "gr.json"), gcp = path.join(dir, "gc.json");
    writeFileSync(grp, JSON.stringify(ghost.ring), "utf8"); writeFileSync(gcp, JSON.stringify(ghost.cs), "utf8");
    expectFail("official_missing_commit_snapshot", invoke(["--mode", "official", "--expected-head", ghostSha, "--ring", grp, "--coldstart", gcp]), 1, "COMMIT_SNAPSHOT_MISSING");
    negatives += 1;

    // P2-1 烟测规模却伪造 eligibleForOfficialBaseline=true
    const lowRuns = mkBase();
    lowRuns.cs.config.runs = 2;
    for (const k of ["claude", "agy"] as const) {
      for (const mk of METRIC_KEYS) {
        const m = lowRuns.cs.adapters[k].metrics[mk];
        m.runs = 2; m.samplesMs = m.samplesMs.slice(0, 2); m.p95Rank1Based = 2; m.p95EqualsMax = true;
      }
    }
    const lowPath = path.join(dir, "low-runs.json");
    writeFileSync(lowPath, JSON.stringify(lowRuns.cs), "utf8");
    expectFail("cs_smoke_forged_eligible_low_runs", invoke(["--mode", "smoke", "--coldstart", lowPath, "--adapters", "claude,agy", "--runs", "2", "--warmup", "1", "--rss-runs", "3"]), 1, "ELIGIBILITY_MISMATCH");
    negatives += 1;

    // P3-7：16% 波动数据 + 匹配 [1,1] 汇总，严格烟测拒绝重复/越界/乱序门禁批次
    const dupGate = mkBase([92, 100, 108, 100, 100], [1, 1]);
    const dupGatePath = path.join(dir, "dup-gate.json");
    writeFileSync(dupGatePath, JSON.stringify(dupGate.ring), "utf8");
    expectFail("smoke_gate_dup_1_1", invoke(["--mode", "smoke", "--ring", dupGatePath, "--batches", "5", "--samples", "40", "--gate-batches", "1,1"]), 2, "INVALID_ARGS");
    negatives += 1;
    expectFail("smoke_gate_oob_high", invoke(["--mode", "smoke", "--ring", ex15Path, "--batches", "5", "--samples", "40", "--gate-batches", "1,6"]), 2, "INVALID_ARGS");
    negatives += 1;
    expectFail("smoke_gate_oob_zero", invoke(["--mode", "smoke", "--ring", ex15Path, "--batches", "5", "--samples", "40", "--gate-batches", "0,1"]), 2, "INVALID_ARGS");
    negatives += 1;
    expectFail("smoke_gate_unsorted", invoke(["--mode", "smoke", "--ring", ex15Path, "--batches", "5", "--samples", "40", "--gate-batches", "2,1"]), 2, "INVALID_ARGS");
    negatives += 1;

    // P3-8 & r2/r3 P2-4：评论链接目标必填、数量/重复/Issue/跨PR/整组错PR/错仓库，以及重组重复分片/额外字段/邮箱形态
    const prTarget = ["--pr-repo", "example/repo", "--pr-number", "1"];
    expectFail("comment_urls_missing_target", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, "--comment-urls", chunkUrls.join(",")]), 2, "INVALID_ARGS");
    negatives += 1;
    expectFail("comment_urls_missing_pr_number", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, "--pr-repo", "example/repo", "--comment-urls", chunkUrls.join(",")]), 2, "INVALID_ARGS");
    negatives += 1;
    expectFail("comment_urls_missing_pr_repo", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, "--pr-number", "1", "--comment-urls", chunkUrls.join(",")]), 2, "INVALID_ARGS");
    negatives += 1;
    expectFail("comment_urls_all_other_pr_without_target", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, "--comment-urls", chunkUrls.map((u) => u.replace("/pull/1", "/pull/999")).join(",")]), 2, "INVALID_ARGS");
    negatives += 1;
    expectFail("comment_urls_all_wrong_pr_via_url", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, "--pr-url", "https://github.com/example/repo/pull/1275", "--comment-urls", chunkUrls.join(",")]), 1, "CONTRACT_MISMATCH");
    negatives += 1;
    expectFail("comment_urls_all_wrong_repo", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, ...prTarget, "--comment-urls", chunkUrls.map((u) => u.replace("example/repo", "other/repo")).join(",")]), 1, "CONTRACT_MISMATCH");
    negatives += 1;
    expectFail("comment_urls_too_few", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, ...prTarget, "--comment-urls", chunkUrls.slice(0, -1).join(",")]), 1, "CONTRACT_MISMATCH");
    negatives += 1;
    expectFail("comment_urls_too_many", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, ...prTarget, "--comment-urls", [...chunkUrls, "https://github.com/example/repo/pull/1#issuecomment-999"].join(",")]), 1, "CONTRACT_MISMATCH");
    negatives += 1;
    expectFail("comment_urls_duplicate", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, ...prTarget, "--comment-urls", chunkUrls.map(() => chunkUrls[0]!).join(",")]), 1, "CONTRACT_MISMATCH");
    negatives += 1;
    expectFail("comment_urls_issue_link", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, ...prTarget, "--comment-urls", chunkUrls.map((u, i) => (i === 0 ? u.replace("/pull/1", "/issues/1") : u)).join(",")]), 1, "CONTRACT_MISMATCH");
    negatives += 1;
    expectFail("comment_urls_mixed_pr", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, ...prTarget, "--comment-urls", chunkUrls.map((u, i) => (i === 1 ? u.replace("/pull/1", "/pull/2") : u)).join(",")]), 1, "CONTRACT_MISMATCH");
    negatives += 1;
    expectFail("comment_urls_wrong_pr_number", runPair(JSON.stringify(base.ring), JSON.stringify(base.cs), ["--render-pr-body", bodyOut, "--pr-repo", "example/repo", "--pr-number", "1275", "--comment-urls", chunkUrls.join(",")]), 1, "CONTRACT_MISMATCH");
    negatives += 1;
    // 重组入口必须复用严格契约与脱敏检查：构造带额外字段与邮箱形态但分片/摘要一致的输入
    const badExtra = mkBase(); (badExtra.ring as any).unlisted = "x";
    const badExtraR = formatCanonicalRingJson(badExtra.ring), badExtraC = formatCanonicalColdstartJson(badExtra.cs);
    const beRp = path.join(dir, "be-r.json"), beCp = path.join(dir, "be-c.json"), bePfx = path.join(dir, "be-");
    writeFileSync(beRp, badExtraR, "utf8"); writeFileSync(beCp, badExtraC, "utf8");
    [...splitChunks("ring", badExtraR), ...splitChunks("coldstart", badExtraC)].forEach((t, i) => writeFileSync(`${bePfx}${String(i + 1).padStart(2, "0")}.md`, t, "utf8"));
    expectFail("reassembly_extra_field", invoke(["--verify-reassembly", "--expected-head", sha, "--ring", beRp, "--coldstart", beCp, "--comment-prefix", bePfx]), 1, "SCHEMA_KEY_MISMATCH");
    negatives += 1;
    const badMail = mkBase(); badMail.ring.environment.cpuModel = "demo@example.invalid";
    const badMailR = formatCanonicalRingJson(badMail.ring), badMailC = formatCanonicalColdstartJson(badMail.cs);
    const bmRp = path.join(dir, "bm-r.json"), bmCp = path.join(dir, "bm-c.json"), bmPfx = path.join(dir, "bm-");
    writeFileSync(bmRp, badMailR, "utf8"); writeFileSync(bmCp, badMailC, "utf8");
    [...splitChunks("ring", badMailR), ...splitChunks("coldstart", badMailC)].forEach((t, i) => writeFileSync(`${bmPfx}${String(i + 1).padStart(2, "0")}.md`, t, "utf8"));
    expectFail("reassembly_email_string", invoke(["--verify-reassembly", "--expected-head", sha, "--ring", bmRp, "--coldstart", bmCp, "--comment-prefix", bmPfx]), 1, "UNSAFE_STRING");
    negatives += 1;
    // 重组重复分片文件（先恢复合法 r.json/c.json）
    writeFileSync(path.join(dir, "r.json"), JSON.stringify(base.ring), "utf8");
    writeFileSync(path.join(dir, "c.json"), JSON.stringify(base.cs), "utf8");
    writeFileSync(path.join(dir, "c-99.md"), readFileSync(path.join(dir, cFiles[0]!), "utf8"), "utf8");
    expectFail("reassembly_duplicate_chunk", invoke(["--verify-reassembly", "--expected-head", sha, "--ring", path.join(dir, "r.json"), "--coldstart", path.join(dir, "c.json"), "--comment-prefix", cPrefix]), 1, "REASSEMBLY_MISMATCH");
    negatives += 1;

    process.stdout.write(`VERIFY_BENCH_SELFTEST_OK positives=${positives} negatives=${negatives}\n`);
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
  const isReassembly = has("--verify-reassembly");
  const mode = get("--mode") ?? (isReassembly ? "official" : undefined);
  if (mode !== "official" && mode !== "smoke") throw new VerifyError("INVALID_ARGS", "必须指定 --mode official|smoke", 2);
  const ringPath = get("--ring"), csPath = get("--coldstart"), expectedHead = get("--expected-head");
  const commentPrefix = get("--comment-prefix");
  if (isReassembly && (!ringPath || !csPath || !commentPrefix)) {
    throw new VerifyError("INVALID_ARGS", "--verify-reassembly 需要 --ring/--coldstart/--comment-prefix", 2);
  }
  if (mode === "official" && (!ringPath || !csPath || !isHex(expectedHead, 40))) {
    throw new VerifyError("INVALID_ARGS", "official 模式必须同时提供 --ring、--coldstart 与 40 位 --expected-head", 2);
  }
  if (!ringPath && !csPath) throw new VerifyError("INVALID_ARGS", "至少提供 --ring 或 --coldstart", 2);
  const allowDirty = mode === "smoke" && has("--allow-dirty");
  const allowBusy = mode === "smoke" && has("--allow-busy");
  let commitExpectations: Record<AdapterKey, CommitAdapterSnapshot> | undefined;
  if (expectedHead !== undefined) {
    if (!isHex(expectedHead, 40)) throw new VerifyError("INVALID_ARGS", "--expected-head 必须为 40 位小写 hex", 2);
    const snapRes = readCommitExpectations(expectedHead);
    if (!snapRes.ok) {
      if (mode === "official" || !allowDirty) {
        throw new VerifyError("COMMIT_SNAPSHOT_MISSING", `独立提交快照校验失败: ${snapRes.reason}`, 1);
      }
    } else {
      commitExpectations = snapRes.data;
    }
  }

  let ringRes: ReturnType<typeof validateRing> | undefined;
  if (ringPath) {
    const ringRaw = readFileSync(ringPath, "utf8");
    const batches = mode === "official" ? 5 : intFlag("--batches", 1);
    const samples = mode === "official" ? 40 : intFlag("--samples", 1);
    const gateBatches = mode === "official" ? [1, 2, 3] : (get("--gate-batches") ?? "").split(",").filter(Boolean).map((x) => {
      if (!/^\d+$/.test(x)) throw new VerifyError("INVALID_ARGS", "--gate-batches 格式非法", 2);
      return Number(x);
    });
    assertValidGateBatches(gateBatches, batches, 2, "--gate-batches");
    const seed = mode === "official" ? OFFICIAL_SEED : (get("--seed") !== undefined ? intFlag("--seed", 0) : undefined);
    const expectExceeded = get("--expect-exceeded")?.split(",").filter(Boolean);
    ringRes = validateRing(ringRaw, {
      official: mode === "official", ...(seed !== undefined ? { seed } : {}), batches, samples, gateBatches,
      allowDirty, allowBusy, allowNonStrict: mode === "smoke" && has("--allow-non-strict"),
      ...(expectedHead ? { expectedHead } : {}), ...(expectExceeded ? { expectExceeded } : {}),
      ...(commitExpectations ? { commitExpectations } : {}),
    });
  }
  let csRes: ReturnType<typeof validateColdstart> | undefined;
  if (csPath) {
    const csRaw = readFileSync(csPath, "utf8");
    const adapters = (mode === "official" ? ["claude", "agy"] : (get("--adapters") ?? "").split(",").filter(Boolean)) as AdapterKey[];
    if (adapters.length === 0 || adapters.some((a) => a !== "claude" && a !== "agy") || new Set(adapters).size !== adapters.length) {
      throw new VerifyError("INVALID_ARGS", "--adapters 须为无重复的 claude,agy 子集", 2);
    }
    csRes = validateColdstart(csRaw, {
      official: mode === "official", adapters,
      runs: mode === "official" ? OFFICIAL_CS_RUNS : intFlag("--runs", 1),
      warmup: mode === "official" ? OFFICIAL_CS_WARMUP : intFlag("--warmup", 0),
      rssRuns: mode === "official" ? OFFICIAL_CS_RSS_RUNS : intFlag("--rss-runs", 1),
      allowDirty, allowBusy, ...(expectedHead ? { expectedHead } : {}),
      ...(commitExpectations ? { commitExpectations } : {}),
    });
  }
  if (mode === "official" && ringRes && csRes) {
    const csEnv = csRes.root.environment as Record<string, string>;
    if (ringRes.sha !== csRes.root.gitCommitShaBefore || ringRes.env.bunVersion !== csEnv.bunVersion) {
      throw new VerifyError("CONTRACT_MISMATCH", "official: ring 与 coldstart 的 HEAD 或 Bun 版本不一致");
    }
  }
  if (isReassembly) {
    verifyReassembly(ringRes!.canonicalJson, csRes!.canonicalJson, commentPrefix!);
    return;
  }
  const renderBody = get("--render-pr-body");
  if (renderBody) {
    if (!ringRes || !csRes) throw new VerifyError("INVALID_ARGS", "--render-pr-body 需要同时校验 --ring 与 --coldstart", 2);
    let urls: string[] | undefined;
    if (has("--comment-urls")) {
      const rawUrls = get("--comment-urls");
      if (rawUrls === undefined || !rawUrls.trim()) throw new VerifyError("INVALID_ARGS", "--comment-urls 不能为空", 2);
      urls = rawUrls.split(",").map((s) => s.trim());
    }
    const prConstraint: PrUrlConstraint = {};
    const prUrlArg = get("--pr-url");
    const prPrefixArg = get("--pr-url-prefix");
    if (prUrlArg !== undefined && prPrefixArg !== undefined && prUrlArg.trim().replace(/\/$/, "") !== prPrefixArg.trim().replace(/\/$/, "")) {
      throw new VerifyError("INVALID_ARGS", "--pr-url 与 --pr-url-prefix 冲突", 2);
    }
    const prPrefix = prUrlArg ?? prPrefixArg;
    if (prPrefix !== undefined) {
      const pm = PR_URL_PREFIX_RE.exec(prPrefix.trim());
      if (!pm) throw new VerifyError("INVALID_ARGS", "--pr-url / --pr-url-prefix 须形如 https://github.com/<owner>/<repo>/pull/<num>", 2);
      prConstraint.repo = pm[1]!;
      prConstraint.prNumber = Number(pm[2]!);
    }
    const prRepo = get("--pr-repo");
    if (prRepo !== undefined) {
      if (!PR_REPO_RE.test(prRepo.trim())) throw new VerifyError("INVALID_ARGS", "--pr-repo 须形如 <owner>/<repo>", 2);
      if (prConstraint.repo && prConstraint.repo !== prRepo.trim()) throw new VerifyError("INVALID_ARGS", "--pr-repo 与目标 PR URL 冲突", 2);
      prConstraint.repo = prRepo.trim();
    }
    if (has("--pr-number")) {
      const pn = intFlag("--pr-number", 1);
      if (prConstraint.prNumber && prConstraint.prNumber !== pn) throw new VerifyError("INVALID_ARGS", "--pr-number 与目标 PR URL 冲突", 2);
      prConstraint.prNumber = pn;
    }
    if (urls !== undefined && (!prConstraint.repo || !prConstraint.prNumber)) {
      throw new VerifyError("INVALID_ARGS", "使用 --comment-urls 时必须同时提供 --pr-repo 与 --pr-number（或 --pr-url / --pr-url-prefix）", 2);
    }
    renderMarkdown(ringRes, csRes, renderBody, get("--render-comment-prefix"), urls, prConstraint);
  }
  process.stdout.write(`VERIFY_OK mode=${mode}${ringRes ? ` ringExceeded=${ringRes.exceeded.length}` : ""}${csRes ? " coldstart=ok" : ""}\n`);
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
