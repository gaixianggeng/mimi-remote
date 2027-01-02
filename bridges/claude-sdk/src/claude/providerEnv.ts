// 受限沙箱档位（settingSources: []）不会加载 ~/.claude/settings.json，以隔离本机/项目的
// 写入放行、MCP 与命令 hook。为避免用户配在用户级 settings.json 里的第三方 Anthropic 兼容
// 端点（如 DeepSeek、中转网关或 Bedrock/Vertex/Foundry）在受限档位失效或静默退回官方 OAuth，
// 这里只从用户级配置目录提取严格白名单内的模型端点环境变量；绝不读项目 .claude/settings.json，
// 显式进程环境变量（含 agentd 的 claude.env）始终优先，且不记录任何变量值。
import { readFile } from "node:fs/promises";
import path from "node:path";

const ALLOWED_PROVIDER_ENV_KEYS = new Set([
  "ANTHROPIC_BASE_URL",
  "ANTHROPIC_AUTH_TOKEN",
  "ANTHROPIC_API_KEY",
  "ANTHROPIC_MODEL",
  "ANTHROPIC_SMALL_FAST_MODEL",
  "ANTHROPIC_CUSTOM_HEADERS",
  "ANTHROPIC_FOUNDRY_BASE_URL",
  "ANTHROPIC_FOUNDRY_RESOURCE",
  "ANTHROPIC_FOUNDRY_API_KEY",
  "ANTHROPIC_VERTEX_PROJECT_ID",
  "CLOUD_ML_REGION",
  "AWS_REGION",
  "AWS_PROFILE",
  "AWS_BEARER_TOKEN_BEDROCK",
]);

const ALLOWED_PROVIDER_ENV_PREFIXES = [
  "ANTHROPIC_DEFAULT_",
  "CLAUDE_CODE_USE_",
];

export function isAllowedProviderEnvKey(key: string): boolean {
  return ALLOWED_PROVIDER_ENV_KEYS.has(key)
    || ALLOWED_PROVIDER_ENV_PREFIXES.some((prefix) => key.startsWith(prefix));
}

/** 仅读取用户级 `<configDir>/settings.json` 中白名单内的模型端点环境变量。 */
export async function readUserProviderEnv(configDir: string): Promise<Record<string, string>> {
  return await providerSettings(configDir) ?? {};
}

async function providerSettings(configDir: string): Promise<Record<string, string> | undefined> {
  const file = path.join(configDir, "settings.json");
  let parsed: unknown;
  try {
    parsed = JSON.parse(await readFile(file, "utf8"));
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "ENOENT" ? {} : undefined;
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return undefined;
  const env = (parsed as { env?: unknown }).env;
  if (env === undefined) return {};
  if (!env || typeof env !== "object" || Array.isArray(env)) return undefined;
  const out: Record<string, string> = {};
  for (const [key, value] of Object.entries(env as Record<string, unknown>)) {
    if (!isAllowedProviderEnvKey(key)) continue;
    if (typeof value !== "string" || value.length === 0) continue;
    out[key] = value;
  }
  return out;
}

/** 显式进程环境变量优先；仅在 baseEnv 未设置或为空字符串时补入用户级 settings.json 的端点变量。 */
export function mergeUserProviderEnv(
  baseEnv: NodeJS.ProcessEnv,
  providerEnv: Readonly<Record<string, string>>,
): Record<string, string | undefined> {
  const merged: Record<string, string | undefined> = { ...baseEnv };
  for (const [key, value] of Object.entries(providerEnv)) {
    if (merged[key] === undefined || merged[key] === "") {
      merged[key] = value;
    }
  }
  return merged;
}

/** 只传配置类别，不传端点、认证材料或账户。firstParty 也可能经过自定义端点。 */
export type ClaudeProvider = "officialCandidate" | "thirdPartyProvider" | "customEndpoint" | "unknown";

export function classifyProvider(env: NodeJS.ProcessEnv): ClaudeProvider {
  if (Object.entries(env).some(([key, value]) =>
    /^CLAUDE_CODE_USE_(BEDROCK|VERTEX|FOUNDRY|ANTHROPIC_AWS|ANTHROPIC_GOOGLE_CLOUD|MANTLE|GATEWAY)$/.test(key)
    && /^(1|true|yes|on)$/i.test(value?.trim() ?? ""))) return "thirdPartyProvider";
  const base = env.ANTHROPIC_BASE_URL;
  if (base) {
    try {
      const url = new URL(base);
      if (url.href !== "https://api.anthropic.com/") return "customEndpoint";
    } catch {
      return "customEndpoint";
    }
  }
  if (env.ANTHROPIC_API_KEY || env.ANTHROPIC_AUTH_TOKEN || env.ANTHROPIC_CUSTOM_HEADERS) return "unknown";
  return "officialCandidate";
}

export function blocksDesktop(provider: ClaudeProvider | undefined): boolean {
  return provider === "customEndpoint" || provider === "thirdPartyProvider";
}

export async function configuredProvider(configDir: string, env: NodeJS.ProcessEnv = process.env): Promise<ClaudeProvider> {
  const settings = await providerSettings(configDir);
  const provider = classifyProvider(mergeUserProviderEnv(env, settings ?? {}));
  return settings === undefined && !blocksDesktop(provider) ? "unknown" : provider;
}
