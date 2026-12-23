#!/usr/bin/env python3
"""Run the Windows backend packages affected by a NUL-delimited Git path list."""

import argparse
import os
from pathlib import PurePosixPath
import subprocess
import sys

FULL_PATHS = frozenset({
    "go.mod", "go.sum", "go.work", "go.work.sum",
    "scripts/check-pr-gate.sh", "scripts/ci-pr-scope.sh", "scripts/test-darwin-go.py",
    "scripts/test-windows-go.py",
})
FULL_PREFIXES = (
    ".github/workflows/", ".github/actions/", "scripts/ci-apple-", "scripts/test-ci-apple-",
)
NON_WINDOWS_SUFFIXES = (
    "_darwin.go", "_darwin_test.go", "_linux.go", "_linux_test.go",
    "_unix.go", "_unix_test.go",
)
FIXTURE_PACKAGES = {
    "contracts/file-references/detector-cases.json": ("internal/httpapi",),
    "contracts/mimi-protocol/fixtures/version-current.json": ("internal/httpapi",),
    "contracts/mimi-protocol/fixtures/client-matrix.json": ("internal/httpapi",),
    "contracts/mimi-protocol/fixtures/critical-journey.json": ("internal/httpapi",),
    "contracts/mimi-protocol/fixtures/file-upload-preview.json": ("internal/httpapi",),
    "contracts/harness-native/fixtures/stream/mux-carrier.json": (
        "internal/harnessclient", "internal/httpapi",
    ),
    "scripts/history-sync-regression.sh": ("internal/tailscaleinfo",),
}
IGNORED_CONTRACT_FILES = frozenset({
    "contracts/mimi-protocol/contract.json",
    "contracts/harness-native/manifest.json",
})
IGNORED_PREFIXES = (
    ".amp/", ".github/issue_template/", ".xcodebuildmcp/", "artifacts/", "bridges/",
    "config/", "docs/", "experiments/", "ios/", "macos/", "output/", "packaging/",
    "web/", "windows/",
)
IGNORED_SCRIPT_PREFIXES = (
    "scripts/assets/", "scripts/bench-", "scripts/build-", "scripts/capture-",
    "scripts/check-", "scripts/ci-ios-cache-keys.sh", "scripts/ci-main.py",
    "scripts/ci-queue.py", "scripts/copy-windows-", "scripts/deploy-",
    "scripts/development-cache-", "scripts/distribute-",
    "scripts/generate-", "scripts/git-testflight-", "scripts/harness-native-",
    "scripts/install", "scripts/ios", "scripts/macos-", "scripts/package-",
    "scripts/prepare-", "scripts/publish-", "scripts/restart-agentd-",
    "scripts/sign-agentd-", "scripts/tailcat-experiment", "scripts/test-",
    "scripts/testdata/", "scripts/test-ci-main.py", "scripts/test-ci-queue.py",
    "scripts/verify-",
)
IGNORED_FILES = frozenset({
    "README.md", "README.zh-CN.md", "CONTRIBUTING.md", "AGENTS.md", "SECURITY.md",
    "LICENSE", "NOTICE.md", "THIRD_PARTY_NOTICES.md", "TRADEMARKS.md", "SKILL.md",
    "config.example.json", "Cargo.toml", "Cargo.lock", ".goreleaser.yml",
    ".gitignore", ".gitattributes", ".editorconfig", ".github/dependabot.yml",
    ".github/pull_request_template.md",
})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--plan", action="store_true")
    args = parser.parse_args()
    paths = set() if args.all else set(
        os.fsdecode(sys.stdin.buffer.read()).split("\0")
    )
    # 固定到 Windows amd64，避免在 macOS/Linux 上按宿主 GOOS 误选平台文件。
    env = dict(os.environ, GOOS="windows", GOARCH="amd64")

    full = args.all or bool(paths.intersection(FULL_PATHS))
    changed_rel = set()
    targets_rel = set()
    for path in paths:
        if not path:
            continue
        if path.startswith(FULL_PREFIXES) or path in FULL_PATHS:
            full = True
            break
        if path.startswith(("cmd/", "internal/")):
            if path == "internal/httpapi/testdata/codex-protocol/README.md":
                continue
            directory, testdata, _ = path.partition("/testdata/")
            if not testdata:
                if not path.endswith(".go") or path.endswith(NON_WINDOWS_SUFFIXES):
                    continue
                directory = str(PurePosixPath(path).parent)
            if directory in ("cmd", "internal"):
                continue
            targets_rel.add(directory)
            if not testdata and not path.endswith("_test.go"):
                changed_rel.add(directory)
            continue
        test_packages = FIXTURE_PACKAGES.get(path)
        if test_packages is None and path.endswith(".json"):
            if path.startswith("contracts/mimi-protocol/fixtures/"):
                test_packages = ("internal/httpapi",)
            elif path.startswith((
                "scripts/testdata/all-runtimes-phase0/accepted/",
                "scripts/testdata/all-runtimes-phase0/malformed/",
            )):
                test_packages = ("internal/httpapi",)
        if test_packages is None and path.startswith("contracts/host-cli/") and path.endswith(
            (".json", ".ndjson")
        ):
            test_packages = ("cmd/mimi-remote-tray", "internal/httpapi")
        if test_packages is not None:
            targets_rel.update(test_packages)
            continue
        if path in IGNORED_CONTRACT_FILES:
            continue
        if path.startswith("contracts/"):
            # 未登记的契约输入无法证明无关，按全量回退。
            full = True
            break
        if (path.startswith(IGNORED_PREFIXES) or path in IGNORED_FILES
                or path.startswith(IGNORED_SCRIPT_PREFIXES)
                or path in {"scripts/ipad-ws-probe.go", "scripts/ipad_ws_probe_test.go"}
                or path.startswith(".github/")):
            continue
        # 无法判断归属的路径不能静默跳过。
        full = True
        break

    if full:
        command = ["go", "test", "./...", "-count=1"]
        print(" ".join(command), flush=True)
        if not args.plan:
            subprocess.run(command, check=True, env=env)
        return

    module = subprocess.check_output(["go", "list", "-m"], text=True, env=env).strip()
    # .Deps includes transitive production imports; test imports can introduce
    # additional dependencies that the production binary does not use.
    template = (
        '{{.ImportPath}}|{{join .Deps " "}}|'
        '{{join .TestImports " "}} {{join .XTestImports " "}}'
    )
    listing = subprocess.check_output(
        ["go", "list", "-f", template, "./cmd/...", "./internal/..."],
        text=True, env=env,
    )
    dependencies = {}
    test_imports = {}
    for line in listing.splitlines():
        package, imports, tests = line.split("|")
        dependencies[package] = set(imports.split())
        test_imports[package] = tests.split()
    # httpapi 的契约测试会构建并运行 agentd，go list 看不到这个子进程依赖。
    test_imports.setdefault(f"{module}/internal/httpapi", []).append(f"{module}/cmd/agentd")

    def package_path(relative):
        return f"{module}/{relative}"

    targets = {package_path(name) for name in targets_rel if package_path(name) in dependencies}
    changed = {package_path(name) for name in changed_rel if package_path(name) in dependencies}
    for package, imports in dependencies.items():
        if changed.intersection(imports) or any(
            dep in changed or changed.intersection(dependencies.get(dep, ()))
            for dep in test_imports[package]
        ):
            targets.add(package)

    if not targets:
        print("No affected packages build on Windows.")
        return
    command = ["go", "test", "-count=1", *sorted(targets)]
    print(" ".join(command), flush=True)
    if not args.plan:
        subprocess.run(command, check=True, env=env)


if __name__ == "__main__":
    main()
