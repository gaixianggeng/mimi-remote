#!/usr/bin/env python3
"""Studio-only, main-only TestFlight launch agent. No Actions runner."""
import argparse
import datetime
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import subprocess
import sys
import tempfile
import time

PROJECT = "gaixianggeng/mimi-remote"
REMOTE = f"https://github.com/{PROJECT}.git"
ROOT = Path.home() / "Developer/mimi-nightly"
CI = Path.home() / "Developer/mimi-ci"
RUNS = ROOT / "runs"
LABEL = "com.mimi.internal-nightly"
SCRIPT = "scripts/ios_testflight_nightly.py"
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
                             str(ROOT / "nightly.py"), "--run"],
        "StartCalendarInterval": {"Hour": 2, "Minute": 30},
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


def actions(workflow, filters):
    url = f"https://api.github.com/repos/{PROJECT}/actions/workflows/{workflow}/runs?{filters}"
    return json.loads(read("/usr/bin/curl", "-qfsS", "--max-time", "30", "--retry", "2", url))["workflow_runs"]


def hosted(sha):
    # Manual fallback and Studio must never intentionally compete for build numbers.
    runs = actions("nightly.yml", "branch=main&per_page=50")
    releases = actions("ios-ci.yml", "event=workflow_dispatch&per_page=30")
    require(all(r["status"] == "completed" for r in runs + releases), "hosted release active")
    matching = [r for r in runs if r["head_sha"] == sha]
    if matching:
        require(any(r["conclusion"] == "success" for r in matching), "inspect manual release first")
        return sha
    previous = next((r["head_sha"] for r in runs if r["conclusion"] == "success"), None)
    return published_base(sha, previous, releases)


def manual_upload(run, sha):
    # A successful workflow_dispatch may have only run the simulator tests.
    run_id = run["id"]
    require(type(run_id) is int and run_id > 0, "bad release run")
    url = f"https://api.github.com/repos/{PROJECT}/actions/runs/{run_id}/jobs?filter=all&per_page=100"
    page = 1
    while True:
        jobs = json.loads(read("/usr/bin/curl", "-qfsS", "--max-time", "30", "--retry", "2",
                               f"{url}&page={page}"))["jobs"]
        for job in jobs:
            if (job["run_id"] == run_id and job["head_sha"] == sha and job["name"] == "app-store-release"
                    and any(step["name"] == "Archive, audit, upload, and distribute build"
                            and step["conclusion"] == "success" for step in job.get("steps", []))):
                return True
        if len(jobs) < 100:
            return False
        page += 1


def receipt(state):
    value = (state / "accepted").read_text().strip()
    require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2} [0-9]+", value), "bad receipt")
    return value.split()


def published_base(sha, previous, releases=()):
    # A plan, a failed test and an accepted-but-unverified upload are not releases.
    if (RUNS / sha / "verified").is_file():
        return sha
    candidates = set()
    for state in RUNS.iterdir():
        if (state / "verified").is_file():
            require(re.fullmatch("[a-f0-9]{40}", state.name), "invalid release directory")
            receipt(state)
            candidates.add(state.name)
    if previous:
        candidates.add(previous)
    manual = {}
    for run in releases:
        if (run.get("head_branch") == "main" and run.get("event") == "workflow_dispatch"
                and run.get("path") == ".github/workflows/ios-ci.yml"
                and (run.get("head_repository") or {}).get("full_name") == PROJECT):
            manual.setdefault(run["head_sha"], []).append(run)
    if not candidates and not manual:
        return None
    for commit in git("rev-list", "--first-parent", sha).splitlines():
        if commit in candidates or any(manual_upload(run, commit) for run in manual.get(commit, [])):
            return commit
    require(not candidates, "published build not in main history")
    return None


def ios_input(path):
    # Archive inputs from MimiRemote/project.yml. Some documents outside ios/
    # ship in the app. Conversely, Catalyst icons and StoreKit fixtures do not.
    if path in {
        "docs/privacy-policy.md", "docs/terms-of-use.md", "docs/support.md",
        "LICENSE", "THIRD_PARTY_NOTICES.md", "scripts/build-tailcat-mobile.sh",
        "experiments/tailcat/go.mod", "experiments/tailcat/go.sum",
    }:
        return True
    if path.startswith(("experiments/tailcat/mobile/tailcatmobile/", "experiments/tailcat/internal/tunnel/",
                        "experiments/tailcat/internal/privatefile/")):
        return (not path.endswith(("_test.go", "_windows.go", "_linux.go", ".md"))
                and "/testdata/" not in path and not path.endswith("/privatefile/acl_other.go"))
    if not path.startswith("ios/MimiRemote/"):
        return False
    name = path[len("ios/MimiRemote/"):]
    if "/.claude/" in name or name.endswith((".md", ".markdown")):
        return False
    if name.startswith(("Sources/", "WidgetExtension/", "NotificationServiceExtension/")):
        return True
    if name.startswith("Resources/Assets.xcassets/"):
        return not name.startswith("Resources/Assets.xcassets/AppIconMac.appiconset/")
    return name in {
        "Resources/Info.plist", "Resources/Localizable.xcstrings", "Resources/MimiRemote.entitlements",
        "Resources/PrivacyInfo.xcprivacy", "project.yml", "MimiRemote.xcodeproj/project.pbxproj",
        "MimiRemote.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
        "MimiRemote.xcodeproj/xcshareddata/xcschemes/MimiRemote.xcscheme",
    } or (name.startswith("Resources/") and name.endswith(".lproj/InfoPlist.strings"))


def ios_changed(base, sha):
    # Compare the trees, not commit messages. Include deletions and both ends of moves.
    paths = git("diff", "--no-ext-diff", "--no-textconv", "--name-only", "--no-renames",
                "-z", base, sha, "--")
    return any(ios_input(path) for path in paths.split("\0") if path)


def decision(sha, previous):
    for path in RUNS.iterdir():
        require(not (path / "attempt").exists(), "uncertain upload - reconcile with Apple")
        if (path / "accepted").exists() and not (path / "verified").exists():
            require(path.name == sha, "older distribution pending")
    state = RUNS / sha
    if (state / "verified").exists():
        return "skip"
    if (state / "accepted").exists():
        receipt(state)
        require((state / "notes").is_file(), "missing release notes")
        return "resume"
    if previous == sha:
        return "skip"
    if previous and not ios_changed(previous, sha):
        event(f"unchanged iOS inputs since {previous}")
        return "skip"
    return "upload"


def notes(sha, base):
    args = ["ruby", "scripts/generate-nightly-what-to-test.rb", "--head-sha", sha,
            "--date", time.strftime("%Y-%m-%d")]
    if base:
        args.extend(["--base-sha", base])
    value = read(*args)
    require(0 < len(value) <= 4000, "invalid release notes")
    return value


def save(state, data):
    tmp = state / "summary.tmp"
    tmp.write_text(json.dumps(data, indent=2))
    tmp.replace(state / "summary.json")


def release_jobs(trial):
    jobs = trial["ios_jobs"]()
    require([j[0] for j in jobs] == ["preflight", "localization", "core", "image"], "incomplete plan")
    smoke = trial["extract_step"](trial["workflow"]("ios-ci.yml"), "conversation-regressions",
                                  "Run English localization smoke")
    require(smoke.strip() == "bash ./scripts/test-ios-localization-smoke.sh", "unexpected release smoke")
    # Keep the warmed core simulator and its build products for this release-only test.
    return jobs[:3] + [("english", 600, smoke)] + jobs[3:]


def regressions(state):
    trial = runpy.run_path("scripts/ci-apple-trial.py")
    jobs = release_jobs(trial)
    out = Path(tempfile.mkdtemp(prefix="nightly-", dir=CI / "results"))
    saved = dict(os.environ)
    try:
        os.environ.update(DEVELOPER_DIR=str(CI / "tools/Xcode-27.3.app/Contents/Developer"),
                          MIMI_DEVELOPMENT_CACHE_ROOT=str(CI / "cache/development"),
                          IOS_DEVICE_LEASE_WAIT_SECONDS="600")
        report = trial["configure"](out, CI / "cache/27C47", jobs, False)
        report.update(sha=state.name, stages=[])
        for name, timeout, command in jobs:
            event(f"test {name}")
            start = time.monotonic()
            # The trial uses the core GUI handoff for simulator tests. The smoke
            # script runs its own XCTest selection and does not replace the core results.
            code = trial["execute"](command, timeout, "core" if name == "english" else name)
            stage = {"name": name, "exit": code, "seconds": round(time.monotonic() - start, 1)}
            report["stages"].append(stage)
            save(state, report)
            require(code == 0, f"failed {name}")
            stage["xctest"] = trial["counts"](out, name)
            save(state, report)
    finally:
        os.environ.clear()
        os.environ.update(saved)


def release(state, mode):
    command = ["/bin/bash", "scripts/ios_testflight_local.sh", "--ref", state.name]
    if mode == "check":
        command.append("--check")
    else:
        command.extend(["--upload", "--what-to-test", (state / "notes").read_text()])
    event(mode)
    # Keep raw signing output in the pipe. Only emit fixed milestones.
    milestones = {
        "ios-testflight-ci: archive ": "archive",
        "ios-testflight-ci: upload ": "upload starting",
        "等待 Apple 处理": "processing",
        "内测组关联返回 HTTP 404": "retry group",
    }
    verified = False
    with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True, errors="replace",
                          env=dict(os.environ, MIMI_NIGHTLY_STATE=str(state))) as child:
        for line in child.stdout:
            for key in list(milestones):
                if line.startswith(key):
                    event(milestones.pop(key))
            if re.search(r"internalGroup=verified testers=[1-9]\d* whatsNew=verified$", line):
                verified = True
        require(child.wait() == 0, f"failed {mode}")
    if mode != "check":
        version, build = receipt(state)
        require(verified, "missing distribution readback")
        # Arm only new Nightlies. Existing internal receipts never imply consent
        # to publish old builds. A stop after verification must not lose the work.
        (state / "external").write_text("queued")
        (state / "verified").write_text(time.strftime("%Y-%m-%dT%H:%M:%S%z"))
        event(f"verified {version} ({build})")


def external(state, check):
    version, number = receipt(state)
    marker = state / "external"
    last = marker.read_text()
    require(last in ("queued", "pending"), "unexpected external receipt")
    # A submission already seen at Apple may only be polled. No re-submission
    # even if it is later withdrawn. Keep credentials entirely in this child.
    readonly = check or last == "pending"
    command = """
        set -euo pipefail
        set -a
        source config/release/ios-testflight.local.env
        source "$HOME/.config/ios-testflight/mimi/secrets.env"
        set +a
        TESTFLIGHT_WHATS_NEW="$(cat "$4")"
        export TESTFLIGHT_WHATS_NEW
        exec /usr/bin/ruby scripts/ios_testflight_external.rb "$1" "$2" "$3"
    """
    result = read("/bin/bash", "-c", command, "nightly", "--check" if readonly else "--submit",
                  version, number, str(state / "notes"), timeout=600)
    require(result in ("external=ready", "external=pending", "external=testing"), "external not verified")
    event(f"{version} ({number}) {result}")
    if not check:
        require(result != "external=ready", "check previous submission")
        tmp = state / "external.tmp"
        tmp.write_text(result.split("=")[1])
        tmp.replace(marker)


def pending_external(sha, check):
    complete = True
    for state in sorted(RUNS.iterdir()):
        marker = state / "external"
        if not marker.is_file() or not (state / "verified").is_file() or marker.read_text() == "testing":
            continue
        require(re.fullmatch("[a-f0-9]{40}", state.name) and (state / "notes").is_file(),
                "invalid external receipt")
        git("merge-base", "--is-ancestor", state.name, sha)
        try:
            external(state, check)
        except (RuntimeError, subprocess.SubprocessError):
            # One rejected or stalled build must not starve subsequent releases.
            event(f"{state.name} external needs attention")
            complete = False
    return complete


def run(check):
    sha = checkout()
    state = RUNS / sha
    previous = hosted(sha)
    mode = decision(sha, previous)
    event(f"{sha} plan={mode}")
    # Even on a backend-only day, resume the original build, never its replacement.
    complete = pending_external(sha, check)
    if mode == "skip":
        require(complete, "check previous external release")
        return
    state.mkdir(exist_ok=True)
    release(state, "check")
    if check:
        require(complete, "check previous external release")
        return
    if mode == "upload":
        (state / "notes").write_text(notes(sha, previous))
        with (CI / "trial.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            regressions(state)
    latest = hosted(sha)
    require(latest == previous and decision(sha, latest) == mode, "release state changed")
    trusted(sha)
    release(state, mode)
    external(state, False)
    require(complete, "check previous external release")


def main():
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--plist", action="store_true")
    mode.add_argument("--run", action="store_true")
    mode.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if args.plist:
        sys.stdout.buffer.write(plistlib.dumps(plist()))
        return
    os.umask(0o077)
    environment()
    require(time.strftime("%z") == "+0800", "expected UTC+8")
    RUNS.mkdir(parents=True, exist_ok=True)
    with (ROOT / "nightly.lock").open("a") as local, (CI / "checkout.lock").open("a") as shared:
        fcntl.flock(local, fcntl.LOCK_EX | fcntl.LOCK_NB)
        event("waiting for Studio")
        fcntl.flock(shared, fcntl.LOCK_EX)
        holder = CI / "lock-holder.json"
        tmp = holder.with_suffix(".tmp")
        tmp.write_text(json.dumps({"kind": "nightly", "started": time.time()}))
        tmp.replace(holder)
        try:
            run(args.check)
        finally:
            holder.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        event("stopped " + (str(exc) if type(exc) is RuntimeError else type(exc).__name__))
        sys.exit(1)
