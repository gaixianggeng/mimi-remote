import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { mkdtempSync, readdirSync, readFileSync, readlinkSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { installLinuxAdapter, assertPinnedBun, linuxInstallDir } from "../scripts/install-linux.ts";
import { ADAPTER_NAME, ADAPTER_VERSION, MINIMUM_AGY_VERSION } from "../src/version.ts";

const version = `${ADAPTER_NAME} ${ADAPTER_VERSION}`;
const capabilities = {
  name: ADAPTER_NAME,
  version: ADAPTER_VERSION,
  agy: { minimumVersion: MINIMUM_AGY_VERSION },
  preserveThreadPermissions: true,
  methods: ["initialize", "initialized", "model/list", "thread/list", "thread/start", "thread/resume", "turn/start", "turn/interrupt"],
};

// 固定测试程序只接受两种元数据探测，绝不运行 agy 或访问用户会话。
function fixture(stage: string, caps = JSON.stringify(capabilities), reportedVersion = version): string {
  const file = join(stage, ADAPTER_NAME);
  writeFileSync(file, `#!/bin/sh
case "$1" in
  --version) echo '${reportedVersion}' ;;
  --capabilities) echo '${caps}' ;;
  *) exit 2 ;;
esac
`);
  return file;
}

// POSIX shell 夹具在 macOS 与 Linux 都能离线执行；Windows 无 /bin/sh 时跳过。
describe.skipIf(process.platform === "win32")("Linux Antigravity installer", () => {
  let bin: string;
  let dest: string;

  beforeEach(() => {
    bin = mkdtempSync(join(tmpdir(), "agy install "));
    dest = join(bin, ADAPTER_NAME);
  });
  afterEach(() => rmSync(bin, { recursive: true, force: true }));

  test("installs into the current user's ~/.local/bin without system paths", () => {
    expect(linuxInstallDir("/home/alice")).toBe(join("/home/alice", ".local", "bin"));
  });

  test("requires the Bun version pinned in .bun-version", () => {
    expect(() => assertPinnedBun("1.2.22", "1.2.22")).not.toThrow();
    expect(() => assertPinnedBun("1.2.21", "1.2.22")).toThrow("Bun 1.2.22");
  });

  test("publishes only the verified executable and preserves it on a second install", () => {
    installLinuxAdapter(bin, fixture);
    expect(readdirSync(bin)).toEqual([ADAPTER_NAME]);
    expect(statSync(dest).mode & 0o777).toBe(0o700);
    const original = readFileSync(dest, "utf8");
    expect(() => installLinuxAdapter(bin, fixture)).toThrow("already exists");
    expect(readFileSync(dest, "utf8")).toBe(original);
  });

  test("preserves an existing manual installation", () => {
    writeFileSync(dest, "manual adapter");
    expect(() => installLinuxAdapter(bin, fixture)).toThrow("already exists");
    expect(readFileSync(dest, "utf8")).toBe("manual adapter");
    expect(readdirSync(bin)).toEqual([ADAPTER_NAME]);
  });

  test("leaves a dangling destination symlink untouched", () => {
    symlinkSync("missing", dest);
    expect(() => installLinuxAdapter(bin, fixture)).toThrow("already exists");
    expect(readlinkSync(dest)).toBe("missing");
  });

  test("cannot overwrite a destination created during the build", () => {
    expect(() => installLinuxAdapter(bin, (stage) => {
      writeFileSync(dest, "another install");
      return fixture(stage);
    })).toThrow();
    expect(readdirSync(bin)).toEqual([ADAPTER_NAME]);
    expect(readFileSync(dest, "utf8")).toBe("another install");
  });

  test("cleans up failed builds and rejects a symlink in place of a binary", () => {
    expect(() => installLinuxAdapter(bin, () => { throw new Error("build failed"); })).toThrow("build failed");
    expect(() => installLinuxAdapter(bin, (stage) => {
      const file = join(stage, "link");
      symlinkSync(fixture(stage), file);
      return file;
    })).toThrow("regular adapter executable");
    expect(readdirSync(bin)).toHaveLength(0);
  });

  test("checks the binary version independently of the capability response", () => {
    expect(() => installLinuxAdapter(bin, (stage) => fixture(stage, undefined, "wrong"))).toThrow("version");
    expect(readdirSync(bin)).toHaveLength(0);
  });

  test.each([
    "not json", "null", "{}",
    JSON.stringify({ ...capabilities, name: "unrelated" }),
    JSON.stringify({ ...capabilities, version: "wrong" }),
    JSON.stringify({ ...capabilities, agy: {} }),
    JSON.stringify({ ...capabilities, preserveThreadPermissions: false }),
    JSON.stringify({ ...capabilities, methods: ["initialize"] }),
    JSON.stringify({ ...capabilities, methods: [...capabilities.methods, false] }),
  ])("rejects malformed or incompatible capabilities %#", (caps) => {
    expect(() => installLinuxAdapter(bin, (stage) => fixture(stage, caps))).toThrow();
    expect(readdirSync(bin)).toHaveLength(0);
  });
});
