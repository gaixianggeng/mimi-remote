import { ErrorCode, RpcError } from "@mimi/appserver-kit/rpc/frames.ts";

const POLICY_DENIAL = "this service has been disabled in this account for violation of terms of service";

// 仅检查明确的诊断字段，避免把普通 ACP 参数错误中的请求/prompt 回显误判为账户停用。
const DIAGNOSTIC_KEYS = new Set([
  "cause",
  "data",
  "description",
  "detail",
  "details",
  "diagnostic",
  "diagnostics",
  "error",
  "errormessage",
  "error_message",
  "errors",
  "message",
  "reason",
  "stderr",
]);

const NON_SUSPENSION_RPC_CODES = new Set<number>([
  ErrorCode.parseError,
  ErrorCode.invalidRequest,
  ErrorCode.methodNotFound,
  ErrorCode.invalidParams,
]);

// 只检查有界的 CLI 错误内容，普通 403、登录提示和 JSON-RPC 参数/协议错误不构成停用证据。
export function isAgySuspension(value: unknown): boolean {
  let remaining = 128;
  function visit(entry: unknown, depth: number): boolean {
    if (--remaining < 0 || depth > 6) return false;
    if (typeof entry === "string") {
      return entry.slice(0, 64 * 1024).toLowerCase().replace(/\s+/g, " ").includes(POLICY_DENIAL);
    }
    if (entry instanceof AgyUsageSuspended) return true;
    if (entry instanceof RpcError && NON_SUSPENSION_RPC_CODES.has(entry.code)) return false;
    if (entry instanceof Error) {
      return (
        visit(entry.message, depth + 1) ||
        visit((entry as RpcError).data, depth + 1) ||
        visit((entry as { cause?: unknown }).cause, depth + 1)
      );
    }
    if (!entry || typeof entry !== "object") return false;
    if (Array.isArray(entry)) {
      for (const item of entry) {
        if (remaining <= 0) break;
        if (visit(item, depth + 1)) return true;
      }
      return false;
    }
    const code = (entry as { code?: unknown }).code;
    if (typeof code === "number" && NON_SUSPENSION_RPC_CODES.has(code)) return false;
    for (const key of Object.keys(entry)) {
      if (remaining <= 0) break;
      if (!DIAGNOSTIC_KEYS.has(key.toLowerCase())) continue;
      if (visit((entry as Record<string, unknown>)[key], depth + 1)) return true;
    }
    return false;
  }
  return visit(value, 0);
}

export class AgyUsageSuspended extends Error {}

export const AGY_ACCOUNT_PROBE_METHOD = "mimi/internal/agy/account-probe";

export class AgyAccountSuspension {
  generation = 0;
  private validFromGeneration = 0;
  source: "acp" | "usage" | "models" | "inherited" | undefined;

  constructor(
    private readonly onSuspended: (generation: number) => void,
    startupGeneration = 0,
    startupSuspended = false,
    startupModelsSuspended = false,
  ) {
    if (Number.isSafeInteger(startupGeneration) && startupGeneration > 0) this.generation = startupGeneration;
    // 由宿主下发的已知停用需要先于预热生效，也无需向宿主重复上报。
    if (startupSuspended) this.source = startupModelsSuspended ? "models" : "inherited";
  }

  get suspended(): boolean {
    return this.source !== undefined;
  }

  report(generation: number, source: "acp" | "usage" | "models" = "acp"): void {
    if (generation < this.validFromGeneration || this.suspended) return;
    this.source = source;
    this.onSuspended(this.generation);
  }

  // 同账户对齐代次，不清除停用或作废已经取得的 ACP 客户端。
  syncGeneration(generation: number): void {
    this.generation = Math.max(this.generation, generation);
  }

  recheck(generation: number): void {
    if (generation <= this.generation) return;
    this.generation = generation;
    this.validFromGeneration = generation;
    this.source = undefined;
  }

  isAvailable(generation = this.generation): boolean {
    return !this.suspended && generation >= this.validFromGeneration;
  }

  assertAvailable(generation = this.generation): void {
    if (!this.isAvailable(generation)) {
      throw new RpcError(ErrorCode.internalError, "SharedReadonlyAcp has been closed");
    }
  }
}
