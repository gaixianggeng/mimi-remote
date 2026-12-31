import { execFileSync } from "node:child_process";
import { chmodSync, cpSync, linkSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { CapabilityDeclaration } from "../src/app.ts";
import { ADAPTER_NAME, ADAPTER_VERSION, MINIMUM_AGY_VERSION } from "../src/version.ts";

const source = join(import.meta.dir, "..");
const requiredMethods = ["initialize", "initialized", "model/list", "thread/list", "thread/start", "thread/resume", "turn/start", "turn/interrupt"];

function buildAdapter(stage: string): string {
  const pkg = join(stage, "agy-acp");
  // 使用同一份源码和锁文件，在私有临时目录中构建，避免改动开发者的 node_modules 和 dist。
  for (const name of ["package.json", "bun.lock", "tsconfig.json", "src"]) {
    cpSync(join(source, name), join(pkg, name), { recursive: true });
  }
  cpSync(join(source, "../appserver-kit/src"), join(stage, "appserver-kit/src"), { recursive: true });
  const options = { cwd: pkg, stdio: "inherit" } as const;
  execFileSync(process.execPath, ["install", "--frozen-lockfile", "--ignore-scripts", "--omit", "optional"], options);
  execFileSync(process.execPath, ["run", "build"], options);
  return join(pkg, "dist", ADAPTER_NAME);
}

function verifyAdapter(binary: string): void {
  // 只探测本地元数据。登录态检查和启用由用户另行调用 agentd runtime 完成。
  const probe = (flag: string) => execFileSync(binary, [flag], { encoding: "utf8", timeout: 5000 }).trim();
  if (probe("--version") !== `${ADAPTER_NAME} ${ADAPTER_VERSION}`) {
    throw new Error("Unexpected Antigravity adapter version.");
  }
  const caps: Partial<CapabilityDeclaration> | null = JSON.parse(probe("--capabilities"));
  const methods = caps?.methods;
  if (
    caps?.name !== ADAPTER_NAME || caps.version !== ADAPTER_VERSION ||
    caps.agy?.minimumVersion !== MINIMUM_AGY_VERSION || caps.preserveThreadPermissions !== true ||
    !Array.isArray(methods) || !methods.every((method) => typeof method === "string") ||
    !requiredMethods.every((method) => methods.includes(method))
  ) {
    throw new Error("Incompatible Antigravity adapter capabilities.");
  }
}

export function installLinuxAdapter(binDir: string, build = buildAdapter): void {
  const dest = join(binDir, ADAPTER_NAME);
  if (lstatSync(dest, { throwIfNoEntry: false })) {
    throw new Error(`${ADAPTER_NAME} already exists. Move it aside before installing a new version.`);
  }
  mkdirSync(binDir, { recursive: true });
  const stage = mkdtempSync(join(binDir, ".mimi-agy-"));
  try {
    const binary = build(stage);
    if (!lstatSync(binary).isFile()) throw new Error("Expected a regular adapter executable.");
    chmodSync(binary, 0o700);
    verifyAdapter(binary);
    // 同文件系统硬链接原子发布。即使检查后出现同名文件或符号链接，也绝不替换它。
    linkSync(binary, dest);
  } finally {
    rmSync(stage, { recursive: true, force: true });
  }
}

export function assertPinnedBun(actual: string, required: string): void {
  if (actual !== required) {
    throw new Error(`Install with Bun ${required} as specified in .bun-version.`);
  }
}

export function linuxInstallDir(home = homedir()): string {
  // 始终发布到当前用户目录，不需要 root/sudo，也不触碰系统目录。
  return join(home, ".local", "bin");
}

function main(): void {
  if (process.argv.length > 2) {
    throw new Error("Usage — bun run install:linux");
  }
  if (process.platform !== "linux") {
    throw new Error("This installer is for Linux hosts.");
  }
  const required = readFileSync(join(source, ".bun-version"), "utf8").trim();
  assertPinnedBun(Bun.version, required);
  installLinuxAdapter(linuxInstallDir());
  console.log(`Installed ${ADAPTER_NAME} ${ADAPTER_VERSION} in ~/.local/bin. Host settings are unchanged.`);
  console.log("After signing in to agy, run ~/.local/bin/agentd runtime --agy=enabled --json");
  console.log("Once ready, restart with ~/.local/bin/agentd restart --no-pair");
}

if (import.meta.main) {
  try {
    main();
  } catch (error) {
    console.error(error instanceof Error ? error.message : String(error));
    process.exitCode = 1;
  }
}
