"""Short-lived Studio RPCs and the detached runner. Supplied by trusted main, never the candidate."""
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

UPSTREAM = "https://github.com/gaixianggeng/mimi-remote.git"
LAUNCH_SCRIPTS = (
    "scripts/ci-apple-trial.py",
    "scripts/ci-apple-go.sh",
    "scripts/ios-device-gui-handoff-macos.sh",
)
NONCE = re.compile(r"[0-9a-f]{32}")
ACTIVE = ("queued", "running")


class WorkerError(ValueError):
    pass


def write(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as tmp:
        json.dump(data, tmp)
    Path(tmp.name).replace(path)


def read(path):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return {}


def git(*args, data=None):
    return subprocess.check_output(
        ["git", "-c", "credential.helper=", "-c", "core.hooksPath=/dev/null", *args],
        input=data, text=True, stderr=subprocess.DEVNULL, timeout=180,
    ).strip()


def candidate(base, head, tree):
    # Bind both parents and the complete tree, independently of GitHub's merge timestamp.
    identity = "Apple CI <ci@example.invalid> 1700000000 +0000"
    return (f"tree {tree}\nparent {base}\nparent {head}\nauthor {identity}\n"
            f"committer {identity}\n\nLocal Apple validation\n")


def checkout(base, head, tree, branch):
    if git("status", "--porcelain", "--untracked-files=all"):
        raise WorkerError("DIRTY_CHECKOUT")
    git("fetch", "--quiet", "--no-tags", "--no-recurse-submodules", UPSTREAM,
        "refs/heads/main", "refs/heads/" + branch)
    if [line.split("\t", 1)[0] for line in Path(".git/FETCH_HEAD").read_text().splitlines()] != [base, head]:
        raise WorkerError("REMOTE_REF_CHANGED")
    if git("merge-tree", "--write-tree", base, head) != tree:
        raise WorkerError("MERGE_MISMATCH")
    merge = git("hash-object", "-t", "commit", "-w", "--stdin", data=candidate(base, head, tree))
    git("checkout", "--quiet", "--no-overwrite-ignore", "--detach", merge)
    if git("diff", "--name-only", "--no-renames", base, "--", *LAUNCH_SCRIPTS):
        raise WorkerError("UNTRUSTED_LAUNCH_SCRIPTS")
    return merge


def clean_environment():
    home = Path.home()
    path = ":".join([
        str(home / "go/pkg/mod/golang.org/toolchain@v0.0.1-go1.25.0.darwin-arm64/bin"),
        "/opt/homebrew/opt/go@1.25/bin", "/opt/homebrew/bin", str(home / ".cargo/bin"),
        str(home / ".bun/bin"), "/usr/local/go/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
    ])
    for name in list(os.environ):
        if name not in {"HOME", "TMPDIR", "LOGNAME", "USER", "SHELL"}:
            del os.environ[name]
    os.environ.update(PATH=path, LANG="en_US.UTF-8", LC_ALL="en_US.UTF-8",
                      GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0")
    return home / "Developer/mimi-ci"


def available(lock):
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except BlockingIOError:
        return False


def busy(path):
    if not path.exists():
        return False
    with path.open("r") as lock:
        return not available(lock)


def holder(state):
    if not busy(state / "checkout.lock"):
        return None
    info = read(state / "lock-holder.json")
    nonce = info.pop("job", None)
    if nonce and NONCE.fullmatch(nonce):
        info.update(read(state / "jobs" / nonce / "progress.json"))
    return info or {"kind": "unknown"}


def health(state):
    def query(*args):
        try:
            return subprocess.check_output(args, text=True, stderr=subprocess.DEVNULL, timeout=12).strip()
        except (OSError, subprocess.SubprocessError):
            return ""

    os.environ["DEVELOPER_DIR"] = str(state / "tools/Xcode-27.3.app/Contents/Developer")
    devices = json.loads(query("xcrun", "simctl", "list", "devices", "available", "-j") or "{}")
    sims = devices.get("devices", {}).get("com.apple.CoreSimulator.SimRuntime.iOS-26-2", [])
    return {
        "holder": holder(state),
        "xcode": query("xcodebuild", "-version") == "Xcode 27.3\nBuild version 27C47",
        "sdk": query("xcrun", "--sdk", "iphonesimulator", "--show-sdk-build-version") == "24C60",
        "sim": sum(d["isAvailable"] and d["name"] == "iPad Pro 13-inch (M5)" for d in sims) == 1,
        "vm": query("limactl", "list", "mimi-go", "--format", "{{.Status}}") in ("Running", "Stopped"),
    }


def status(job):
    # Read liveness before state: a runner can finish between the two reads.
    alive = busy(job / "live.lock")
    data = read(job / "state.json")
    if data.get("status") in ACTIVE and not alive:
        return {"status": "interrupted", "code": "WORKER_EXITED"}
    return data or {"status": "missing"}


def position(job):
    waiting = []
    for path in job.parent.glob("*/state.json"):
        data = read(path)
        if data.get("status") == "queued" and busy(path.parent / "live.lock"):
            waiting.append((data["created"], path.parent))
    return next((i for i, (_, p) in enumerate(sorted(waiting), 1) if p == job), None)


def submit(job, source, base, head, tree, branch):
    if (not all(re.fullmatch(r"[0-9a-f]{40}", sha) for sha in (base, head, tree)) or base == head
            or not re.fullmatch(r"codex/[a-zA-Z0-9_/-][a-zA-Z0-9._/-]*", branch)
            or ".." in branch or "//" in branch or branch.endswith("/")):
        raise WorkerError("INVALID_CANDIDATE")
    job.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (job / "submit.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        meta = read(job / "meta.json")
        if meta:
            if meta["ids"] != [base, head, tree]:
                raise WorkerError("IDENTITY_MISMATCH")
            return status(job)
        # One immutable directory per attempt. The child inherits the liveness lock,
        # so neither connection loss nor PID recycling can invalidate a running job.
        with (job / "live.lock").open("a") as live:
            fcntl.flock(live, fcntl.LOCK_EX)
            (job / "runner.py").write_text(source)
            queued = {"status": "queued", "created": time.time_ns()}
            write(job / "state.json", queued)
            write(job / "meta.json", {"ids": [base, head, tree], "branch": branch})
            subprocess.Popen([sys.executable, "-I", "-B", "runner.py"], cwd=job,
                             pass_fds=(live.fileno(),), start_new_session=True,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return queued


def run_locked(state, job, lock):
    meta = read(job / "meta.json")
    base, head, tree = meta["ids"]
    while position(job) != 1 or not available(lock):
        if (job / "cancel").exists():
            return {"status": "cancelled"}
        time.sleep(1)
    write(state / "lock-holder.json", {"kind": "pr", "branch": meta["branch"], "head": head,
                                       "job": job.name, "started": time.time()})
    try:
        write(job / "state.json", {"status": "running"})
        if (job / "cancel").exists():
            return {"status": "cancelled"}
        os.chdir(state / "src/benchmark")
        merge = checkout(base, head, tree, meta["branch"])
        os.environ.update(DEVELOPER_DIR=str(state / "tools/Xcode-27.3.app/Contents/Developer"),
                          MIMI_DEVELOPMENT_CACHE_ROOT=str(state / "cache/development"),
                          IOS_DEVICE_LEASE_WAIT_SECONDS="600")
        cmd = ["/usr/bin/caffeinate", "-i", "/usr/bin/python3", "-I", "-B", "scripts/ci-apple-trial.py",
               "--merge", merge, "--base", base, "--head", head, "--state", str(state), "--job", str(job)]
        rc = subprocess.call(cmd, pass_fds=(lock.fileno(),))
        if (job / "cancel").exists():
            return {"status": "cancelled"}
        report = read(job / "report.json")
        if rc == 0 and report.get("passed") is True and report.get("complete") is True:
            return {"status": "passed"}
        failed = next((s for s in report.get("stages", []) if not s.get("cancelled")
                       and (s["exit"] or s.get("evidence_error"))), {})
        code = "EVIDENCE_FAILED" if failed.get("evidence_error") else "STAGE_FAILED" if failed else "TRIAL_ERROR"
        return {"status": "failed", "code": "STAGE_TIMEOUT" if rc == 124 else code,
                "stage": failed.get("name"), "exit": rc}
    finally:
        (state / "lock-holder.json").unlink(missing_ok=True)


def runner(job):
    state = job.parent.parent
    try:
        with (state / "checkout.lock").open("a") as lock:
            result = run_locked(state, job, lock)
    except WorkerError as error:
        result = {"status": "failed", "code": str(error)}
    except (OSError, ValueError, subprocess.SubprocessError):
        result = {"status": "failed", "code": "CHECKOUT_ERROR"}
    write(job / "state.json", result)


def request(state, source, command, nonce=None, *args):
    if command == "health":
        return health(state)
    if not NONCE.fullmatch(nonce):
        raise WorkerError("INVALID_NONCE")
    job = state / "jobs" / nonce
    if command == "submit":
        return submit(job, source, *args)
    data = status(job)
    if command == "status":
        if data["status"] == "queued":
            data.update(position=position(job), holder=holder(state))
        return dict(data, **read(job / "progress.json"))
    if command == "cancel":
        if data["status"] in ACTIVE:
            (job / "cancel").touch()
        return data
    if command == "result" and data["status"] == "passed":
        report = read(job / "report.json")
        if report.get("nonce") == nonce:
            return report
    raise WorkerError("RESULT_UNAVAILABLE")


if __name__ == "__main__":
    os.umask(0o077)
    root = clean_environment()
    if sys.argv[0] == "-c":
        try:
            response = request(root, source, *args)
        except WorkerError as error:
            response = {"error": str(error)}
        print("WORKER_JSON=" + json.dumps(response))
    elif sys.argv[0] == "runner.py" and NONCE.fullmatch(Path.cwd().name):
        runner(Path.cwd())
    else:
        sys.exit("Use the trusted Studio controller")
