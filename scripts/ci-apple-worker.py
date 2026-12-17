#!/usr/bin/env python3
"""Single-use SSH worker. Only the operator's trusted main may supply this program."""
import fcntl
import os
from pathlib import Path
import subprocess
import sys

UPSTREAM = "https://github.com/gaixianggeng/mimi-remote.git"


def git(*args, data=None):
    return subprocess.check_output(
        ["git", "-c", "credential.helper=", "-c", "core.hooksPath=/dev/null", *args],
        input=data, text=True, stderr=subprocess.DEVNULL,
    ).strip()


def candidate(base, head, tree):
    # A locally created merge need not have GitHub's commit timestamp or message.
    # Bind both parents and the complete tree. Never push this synthetic commit.
    identity = "Apple CI <ci@example.invalid> 1700000000 +0000"
    return (f"tree {tree}\nparent {base}\nparent {head}\nauthor {identity}\n"
            f"committer {identity}\n\nLocal Apple validation\n")


def checkout(base, head, tree, branch):
    if git("status", "--porcelain", "--untracked-files=all"):
        raise ValueError("Busy or modified checkout")
    git("fetch", "--quiet", "--no-tags", "--no-recurse-submodules", UPSTREAM,
        "refs/heads/main", "refs/heads/" + branch)
    if [
        line.split("\t", 1)[0] for line in Path(".git/FETCH_HEAD").read_text().splitlines()
    ] != [base, head]:
        raise ValueError("Remote ref changed")
    if git("merge-tree", "--write-tree", base, head) != tree:
        raise ValueError("Merge mismatch")
    merge = git("hash-object", "-t", "commit", "-w", "--stdin", data=candidate(base, head, tree))
    git("checkout", "--quiet", "--no-overwrite-ignore", "--detach", merge)
    if git("diff", "--name-only", "--no-renames", base, "--", "scripts/ci-apple-trial.py",
           "scripts/ci-apple-go.sh", "scripts/ios-device-gui-handoff-macos.sh"):
        raise ValueError("Untrusted launch scripts")
    return merge


def run(base, head, tree, branch, mode):
    os.umask(0o077)
    home = Path.home()
    state = home / "Developer/mimi-ci"
    os.chdir(state / "src/benchmark")
    path = ":".join([
        str(home / "go/pkg/mod/golang.org/toolchain@v0.0.1-go1.25.0.darwin-arm64/bin"),
        "/opt/homebrew/opt/go@1.25/bin", "/opt/homebrew/bin", str(home / ".cargo/bin"),
        str(home / ".bun/bin"), "/usr/local/go/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
    ])
    allowed = {"HOME", "TMPDIR", "LOGNAME", "USER", "SHELL"}
    for name in list(os.environ):
        if name not in allowed:
            del os.environ[name]
    os.environ.update(PATH=path, LANG="en_US.UTF-8", LC_ALL="en_US.UTF-8",
                      GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0")
    with (state / "checkout.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        merge = checkout(base, head, tree, branch)
        cmd = [
            "/usr/bin/caffeinate", "-i", "/usr/bin/env",
            f"DEVELOPER_DIR={state}/tools/Xcode-27.3.app/Contents/Developer",
            f"MIMI_DEVELOPMENT_CACHE_ROOT={state}/cache/development",
            "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1",
            "IOS_DEVICE_LEASE_WAIT_SECONDS=600",
            "/usr/bin/python3", "-I", "-B", "scripts/ci-apple-trial.py",
            "--merge", merge, "--base", base, "--head", head, "--state", str(state),
        ]
        if mode == "plan":
            cmd.append("--plan")
        return subprocess.call(cmd, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == "__main__":
    try:
        sys.exit(run(*sys.argv[1:]))
    except (ValueError, OSError, subprocess.SubprocessError):
        sys.exit("Apple worker unavailable or candidate changed")
