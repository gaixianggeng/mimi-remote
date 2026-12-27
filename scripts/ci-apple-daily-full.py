#!/usr/bin/env python3
"""Studio-only, main-only daily full iOS XCTest launch agent. No Actions runner."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import time

PROJECT = "gaixianggeng/mimi-remote"
REMOTE = f"https://github.com/{PROJECT}.git"
ROOT = Path.home() / "Developer/mimi-daily-full"
CI = Path.home() / "Developer/mimi-ci"
RUNS = ROOT / "runs"
LABEL = "com.mimi.daily-full"
SCRIPT = "scripts/ci-apple-daily-full.py"
MAIN = "refs/heads/main"


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def event(message):
    print(time.strftime("%Y-%m-%dT%H:%M:%S%z"), message, flush=True)


def plist():
    return {
        "Label": LABEL,
        "ProgramArguments": ["/usr/bin/caffeinate", "-i", "/usr/bin/python3", "-I", "-B",
                             str(ROOT / "daily-full.py"), "--run"],
        "StartCalendarInterval": {"Hour": 3, "Minute": 40},
        "StandardOutPath": str(ROOT / "events.log"),
        "StandardErrorPath": "/dev/null",
    }


def environment():
    home = Path.home()
    path = [home / "go/pkg/mod/golang.org/toolchain@v0.0.1-go1.25.0.darwin-arm64/bin",
            "/opt/homebrew/opt/go@1.25/bin", "/opt/homebrew/bin", home / ".cargo/bin",
            home / ".bun/bin", "/usr/local/go/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    for key in list(os.environ):
        if key not in {"HOME", "TMPDIR", "LOGNAME", "USER", "SHELL"}:
            del os.environ[key]
    os.environ.update(PATH=":".join(map(str, path)), LANG="en_US.UTF-8", LC_ALL="en_US.UTF-8",
                      GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0")


def read(*args, timeout=120):
    return subprocess.check_output(args, stdin=subprocess.DEVNULL, stderr=subprocess.PIPE,
                                   text=True, timeout=timeout).strip()


def git(*args):
    return read("/usr/bin/git", "-c", "core.hooksPath=/dev/null", *args, timeout=600)


def clean():
    require(git("remote", "get-url", "origin") == REMOTE, "unexpected origin")
    require(git("symbolic-ref", "HEAD") == MAIN, "expected main")
    require(not git("status", "--porcelain", "--untracked-files=all"), "dirty checkout")


def trusted(sha):
    clean()
    require(re.fullmatch("[a-f0-9]{40}", sha) and git("rev-parse", "HEAD") == sha, "source changed")
    require(git("ls-remote", "--refs", REMOTE, MAIN) == f"{sha}\t{MAIN}", "main advanced")
    require(Path(__file__).read_bytes() == Path(SCRIPT).read_bytes(), "reinstall reviewed controller")


def checkout():
    repo = ROOT / "repo"
    if not repo.exists():
        git("clone", "--quiet", "--single-branch", "--branch", "main", "--no-tags", REMOTE, str(repo))
    os.chdir(repo)
    clean()
    git("fetch", "--no-tags", REMOTE, MAIN)
    git("merge", "--ff-only", "--no-overwrite-ignore", "FETCH_HEAD")
    sha = git("rev-parse", "HEAD")
    trusted(sha)
    return sha


def last_passed(sha):
    if (RUNS / sha / "passed").is_file():
        return sha
    candidates = set()
    for state in RUNS.iterdir():
        if (state / "passed").is_file():
            require(re.fullmatch("[a-f0-9]{40}", state.name), "invalid run directory")
            candidates.add(state.name)
    if not candidates:
        return None
    for commit in git("rev-list", "--first-parent", sha).splitlines():
        if commit in candidates:
            return commit
    return None


def ios_scope_changed(base, sha):
    raw = read("/bin/bash", "scripts/ci-pr-scope.sh", "--base", base, "--head", sha)
    scope = dict(line.split("=", 1) for line in raw.splitlines() if "=" in line)
    return scope.get("ios") == "true" or scope.get("ios_full") == "true"


def decision(sha, previous, force=False):
    if force:
        return "run"
    if previous == sha:
        return "skip"
    if previous and not ios_scope_changed(previous, sha):
        event(f"unchanged iOS scope since {previous}")
        return "skip"
    return "run"


def save(state, data):
    tmp = state / "summary.tmp"
    tmp.write_text(json.dumps(data, indent=2), encoding="utf-8")
    tmp.replace(state / "summary.json")


def execute_full(state):
    trial = runpy.run_path("scripts/ci-apple-trial.py")
    jobs = [(
        "full",
        4500,
        'dir="$RUNNER_TEMP/ios-full-suite"\n'
        'bash scripts/test-ios-full-suite.sh --result-dir "$dir"',
    )]
    results_dir = CI / "results"
    results_dir.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="daily-full-", dir=results_dir))
    saved = dict(os.environ)
    try:
        os.environ.update(DEVELOPER_DIR=str(CI / "tools/Xcode-27.3.app/Contents/Developer"),
                          MIMI_DEVELOPMENT_CACHE_ROOT=str(CI / "cache/development"),
                          IOS_DEVICE_LEASE_WAIT_SECONDS="600")
        report = trial["configure"](out, CI / "cache/27C47", jobs, False)
        report.update(sha=state.name, stages=[])
        name, timeout, command = jobs[0]
        event("test full")
        start = time.monotonic()
        code = trial["execute"](command, timeout, name)
        seconds = round(time.monotonic() - start, 1)
        stage = {"name": name, "exit": code, "seconds": seconds}
        report["stages"].append(stage)
        save(state, report)
        for artifact in ("summary.md", "tests.json"):
            src = out / "ios-full-suite" / artifact
            if src.is_file():
                shutil.copy2(src, state / artifact)
        require(code == 0, f"failed full (exit {code})")
        counts = trial["counts"](out, name)
        stage["xctest"] = counts
        save(state, report)
        stats = counts[0]
        (state / "passed").write_text(time.strftime("%Y-%m-%dT%H:%M:%S%z"), encoding="utf-8")
        event(f"passed total={stats['totalTestCount']} passed={stats['passedTests']} "
              f"skipped={stats['skippedTests']} seconds={seconds}")
    finally:
        os.environ.clear()
        os.environ.update(saved)


def run(check, force=False):
    sha = checkout()
    previous = last_passed(sha)
    mode = decision(sha, previous, force=force)
    event(f"{sha} plan={mode}")
    if check or mode == "skip":
        return
    state = RUNS / sha
    state.mkdir(exist_ok=True)
    with (CI / "trial.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        execute_full(state)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--plist", action="store_true")
    mode.add_argument("--run", action="store_true")
    mode.add_argument("--check", action="store_true")
    parser.add_argument("--force", action="store_true", help="忽略历史通过记录强制重跑全量")
    args = parser.parse_args(argv)
    if args.plist:
        sys.stdout.buffer.write(plistlib.dumps(plist()))
        return 0
    os.umask(0o077)
    environment()
    require(time.strftime("%z") == "+0800", "expected UTC+8")
    RUNS.mkdir(parents=True, exist_ok=True)
    CI.mkdir(parents=True, exist_ok=True)
    with (ROOT / "daily-full.lock").open("a") as local, (CI / "checkout.lock").open("a") as shared:
        fcntl.flock(local, fcntl.LOCK_EX | fcntl.LOCK_NB)
        event("waiting for Studio")
        fcntl.flock(shared, fcntl.LOCK_EX)
        holder = CI / "lock-holder.json"
        tmp = holder.with_suffix(".tmp")
        tmp.write_text(json.dumps({"kind": "daily-full", "started": time.time()}))
        tmp.replace(holder)
        try:
            run(args.check, force=args.force)
        finally:
            holder.unlink(missing_ok=True)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        event("stopped " + (str(exc) if type(exc) is RuntimeError else type(exc).__name__))
        sys.exit(1)
