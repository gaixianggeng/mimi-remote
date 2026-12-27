#!/usr/bin/env python3
"""Install or remove the repository-wide Studio pre-push guard from clean main."""
import argparse
import os
from pathlib import Path
import runpy
import shlex
import subprocess
import sys
import tempfile

MARKER = "# mimi-studio pre-push v1"
WRAPPER = r'''#!/usr/bin/env python3
# mimi-studio pre-push v1
import os, subprocess, sys
from pathlib import Path

data = sys.stdin.buffer.read()
previous = Path(__file__).with_name("pre-push.before-studio")
if os.access(previous, os.X_OK):
    subprocess.run([str(previous), *sys.argv[1:]], input=data, check=True)
if sys.argv[1] != "origin" or os.getenv("MIMI_ALLOW_HOSTED_PUSH") == "1":
    sys.exit(0)
updates = []
for line in data.decode(errors="surrogateescape").splitlines():
    _, sha, ref, _ = line.split(" ")
    if ref.startswith("refs/heads/codex/") and sha != "0" * 40 and os.getenv("MIMI_STUDIO_SUBMIT_REF") != sha + ":" + ref:
        updates.append(sha)
if not updates:
    sys.exit(0)
for key in subprocess.check_output(["git", "rev-parse", "--local-env-vars"], text=True).split():
    os.environ.pop(key, None)
os.chdir(MAIN_PATH)
def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], text=True).strip()
if git("symbolic-ref", "--short", "HEAD") != "main" or git("status", "--porcelain", "--untracked-files=all"):
    sys.exit("Studio: 需要干净的 main 工作树。")
os.execv(sys.executable, [sys.executable, "-I", "-B", "scripts/ci-apple-hook.py", "--check", *updates])
'''


def install(root, hooks, remove):
    hooks.mkdir(exist_ok=True)
    target = hooks / "pre-push"
    previous = hooks / "pre-push.before-studio"
    if target.is_symlink() or previous.is_symlink():
        raise RuntimeError("现有 hook 是符号链接，请手动串联。")
    managed = target.is_file() and target.read_bytes().splitlines()[1:2] == [MARKER.encode()]
    if remove:
        if not managed:
            raise RuntimeError("未找到 Studio 守门 hook，不修改其他 hook。")
        if previous.exists():
            previous.replace(target)
        else:
            target.unlink()
        return
    if not managed and previous.exists():
        raise RuntimeError("已有备份，请核实后再安装。")
    with tempfile.NamedTemporaryFile(dir=hooks, mode="w", delete=False) as tmp:
        tmp.write(WRAPPER.replace("MAIN_PATH", repr(str(root))))
    staged = Path(tmp.name)
    staged.chmod(0o755)
    if not managed and target.exists():
        os.link(target, previous)
    staged.replace(target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--install", action="store_true")
    mode.add_argument("--uninstall", action="store_true")
    mode.add_argument("--check", nargs="+")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    submit = runpy.run_path(str(root / "scripts/ci-apple-submit.py"))
    git = submit["git"]
    base = submit["remote_main"]()
    submit["check_checkout"](root, "main", base)
    if not args.check:
        if git(root, "config", "--get", "core.hooksPath", check=False):
            raise RuntimeError("已配置 core.hooksPath，请手动串联，不覆盖自定义路径。")
        hooks = git(root, "rev-parse", "--path-format=absolute", "--git-path", "hooks")
        install(root, Path(hooks), args.uninstall)
        return
    for head in args.check:
        tree = submit["candidate_tree"](root, base, head)
        eligible, _ = submit["submission_lanes"](root, base, head, tree)
        if eligible and submit["missing_lanes"](submit["owner_id"](), base, head, tree, eligible):
            command = shlex.join(["python3", "-I", "-B", str(root / "scripts/ci-apple-submit.py"), "--head", head])
            raise RuntimeError(f"缺少 Studio 证明。请在已审阅的主题分支运行：\n{command}")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f"Studio 守门停止：{error}")
