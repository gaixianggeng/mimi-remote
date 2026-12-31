"""Run the macOS backend packages affected by a NUL-delimited Git path list."""

import argparse
import os
from pathlib import PurePosixPath
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--plan", action="store_true")
    args = parser.parse_args()
    paths = set() if args.all else set(os.fsdecode(sys.stdin.buffer.read()).split("\0"))
    module = subprocess.check_output(["go", "list", "-m"], text=True).strip()
    # .Deps includes transitive production imports; test imports can introduce
    # additional dependencies that the production binary does not use.
    template = (
        '{{.ImportPath}}|{{join .Deps " "}}|'
        '{{join .TestImports " "}} {{join .XTestImports " "}}'
    )
    listing = subprocess.check_output(
        ["go", "list", "-f", template, "./cmd/...", "./internal/..."], text=True
    )
    dependencies = {}
    test_imports = {}
    for line in listing.splitlines():
        package, imports, tests = line.split("|")
        dependencies[package] = set(imports.split())
        test_imports[package] = tests.split()
    # httpapi 的契约测试会构建并运行 agentd，go list 看不到这个子进程依赖。
    test_imports.setdefault(f"{module}/internal/httpapi", []).append(f"{module}/cmd/agentd")

    changed = set()
    targets = set()
    for path in paths:
        if path == "internal/httpapi/testdata/codex-protocol/README.md":
            continue
        if path.startswith(("cmd/", "internal/")):
            directory, testdata, _ = path.partition("/testdata/")
            if not testdata:
                if not path.endswith(".go") or path.endswith(
                    ("_windows.go", "_windows_test.go", "_linux.go", "_linux_test.go")
                ):
                    continue
                directory = str(PurePosixPath(path).parent)
            package = f"{module}/{directory}"
            if package in dependencies:
                targets.add(package)
                if not testdata and not path.endswith("_test.go"):
                    changed.add(package)
        elif path.startswith((
            ".github/workflows/", ".github/actions/", "scripts/ci-apple-", "scripts/test-ci-apple-"
        )) or path in {
            "scripts/check-pr-gate.sh", "scripts/ci-pr-scope.sh", "scripts/test-darwin-go.py"
        }:
            # 共享 Go 文件中的 runtime.GOOS 分支也需要在 macOS 验证。
            targets.update(dependencies)
        else:
            # 包外输入只运行直接读取它的测试，不扩展到下游调用方。
            if path in {
                "contracts/file-references/detector-cases.json",
                "contracts/mimi-protocol/fixtures/version-current.json",
                "contracts/mimi-protocol/fixtures/client-matrix.json",
                "contracts/mimi-protocol/fixtures/critical-journey.json",
            } or (
                path.startswith((
                    "scripts/testdata/all-runtimes-phase0/accepted/",
                    "scripts/testdata/all-runtimes-phase0/malformed/",
                ))
                and path.endswith(".json")
            ):
                test_packages = ("internal/httpapi",)
            elif path == "contracts/harness-native/fixtures/stream/mux-carrier.json":
                test_packages = ("internal/harnessclient", "internal/httpapi")
            elif path.startswith("contracts/host-cli/") and path.endswith((".json", ".ndjson")):
                test_packages = ("cmd/mimi-remote-tray", "internal/httpapi")
            elif path == "scripts/history-sync-regression.sh":
                test_packages = ("internal/tailscaleinfo",)
            else:
                continue
            for package in test_packages:
                package_path = f"{module}/{package}"
                if package_path in dependencies:
                    targets.add(package_path)
    if args.all or paths.intersection({"go.mod", "go.sum"}):
        targets.update(dependencies)
    for package, imports in dependencies.items():
        if changed.intersection(imports) or any(
            dep in changed or changed.intersection(dependencies.get(dep, ()))
            for dep in test_imports[package]
        ):
            targets.add(package)

    if not targets:
        print("No affected packages build on macOS.")
        return
    command = ["go", "test", "-count=1", *sorted(targets)]
    print(" ".join(command), flush=True)
    if not args.plan:
        subprocess.run(command, check=True)


if __name__ == "__main__":
    main()
