#!/usr/bin/env python3
"""Push a reviewed codex/ branch with race-free Studio pre-validation and hosted queue rescue."""
import argparse
from datetime import datetime, timezone
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
import time


def _load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(f"ci-apple-{name}.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


proof = _load("proof")
publisher = _load("publish")
OWNER = proof.REPO.split("/")[0]
BRANCH_RE = re.compile(r"codex/(?:[a-zA-Z0-9_-][a-zA-Z0-9._-]*/)*[a-zA-Z0-9_-][a-zA-Z0-9._-]*")
ACTIVE_STATUSES = frozenset({"queued", "in_progress", "waiting", "pending", "requested"})
# 与 ci-apple-worker.py 保持一致：候选改动了启动脚本时 worker 会拒绝执行，提前退回托管。
LAUNCH_SCRIPTS = frozenset({
    b"scripts/ci-apple-trial.py",
    b"scripts/ci-apple-go.sh",
    b"scripts/ios-device-gui-handoff-macos.sh",
})
# 仅当这些本可由 Studio 承接的托管任务已经在排队或运行中时，才取消并重跑 PR Gate 切回 Studio。
HOSTED_RESCUE_JOBS = frozenset({
    "iOS / ios-preflight",
    "iOS / conversation-regressions",
    "iOS / Image recovery UI regressions",
    "iOS Full Tests / Full MimiRemoteTests",
    "Mac App / build-and-test",
    "Darwin Go / test",
    "Tailcat desktop / verify (macos-26)",
    "Go and release / verify",
})


def git(cwd, *args, check=True):
    proc = subprocess.run(
        ["git", "--no-replace-objects", *args],
        cwd=str(cwd), text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if check and proc.returncode != 0:
        raise RuntimeError(proc.stderr.strip() or f"git {' '.join(args)} failed")
    return proc.stdout.strip()


def gh_api(path, method="GET"):
    raw = subprocess.check_output(
        ["gh", "api", "--hostname", "github.com", "--method", method, f"/repos/{proof.REPO}/{path}"],
        stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20,
    )
    return json.loads(raw) if raw.strip() else {}


def parse_worktrees(porcelain):
    entries = []
    current_path = None
    current_branch = None
    for line in porcelain.splitlines() + [""]:
        if not line.strip():
            if current_path is not None:
                entries.append((Path(current_path), current_branch))
            current_path = None
            current_branch = None
        elif line.startswith("worktree "):
            current_path = line.split(" ", 1)[1].strip()
        elif line.startswith("branch "):
            current_branch = line.split(" ", 1)[1].strip()
    return entries


def find_main_worktree(cwd):
    for path, branch in parse_worktrees(git(cwd, "worktree", "list", "--porcelain")):
        if branch == "refs/heads/main":
            return path
    raise RuntimeError("未找到指向 main 的 worktree；请传入 --main-dir 指定干净的 main 目录。")


def validate_branch(branch):
    if not (isinstance(branch, str) and BRANCH_RE.fullmatch(branch)
            and ".." not in branch and not branch.endswith(".")
            and not any(part.endswith(".lock") for part in branch.split("/"))):
        raise RuntimeError(f"分支名不符合 codex/ 规则：{branch}")


def scoped_lanes(main_dir, base, head, tree):
    raw = subprocess.check_output(
        ["bash", "scripts/ci-pr-scope.sh", "--base", base, "--head", head],
        cwd=str(main_dir), text=True, stderr=subprocess.PIPE,
    )
    scope = dict(line.split("=", 1) for line in raw.splitlines() if "=" in line)
    if scope.get("ios_full") == "true" and scope.get("ios") != "true":
        raise RuntimeError("ios_full=true 但 ios!=true，范围异常。")
    wanted = []
    if scope.get("darwin_go") == "true":
        wanted.append("darwin_go")
    if scope.get("ios") == "true":
        wanted.append("ios_ui" if scope.get("ios_full") == "true" else "ios")
    if scope.get("macos") == "true":
        wanted.append("macos")
    if scope.get("ios_full") == "true":
        wanted.append("full")
    if scope.get("tailcat") == "true":
        wanted.append("tailcat")
    if scope.get("go") == "true":
        wanted.append("linux_go")
    # 需在 main_dir 上下文执行 git diff 核对受影响 .github 路径。
    blocked = _blocked_lanes_in(main_dir, base, head, tree)
    eligible = [lane for lane in wanted if lane not in blocked]
    deferred = [lane for lane in wanted if lane in blocked]
    return eligible, deferred


def _blocked_lanes_in(main_dir, base, head, tree):
    blocked = set()
    for revision in (f"{base}...{head}", f"{base}..{tree}"):
        proc = subprocess.run(
            ["git", "--no-replace-objects", "-c", "core.fsmonitor=false",
             "diff", "--no-ext-diff", "--no-textconv", "--no-renames",
             "--ignore-submodules=none", "--name-only", "-z", revision, "--"],
            cwd=str(main_dir), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True,
        )
        for path in proc.stdout.lower().split(b"\0"):
            if not path:
                continue
            if path in LAUNCH_SCRIPTS:
                return proof.ALL_LANES
            blocked.update(proof._github_path_lanes(path))
            if blocked == proof.ALL_LANES:
                return proof.ALL_LANES
    return frozenset(blocked)


def open_pr_number(branch):
    pulls = gh_api(f"pulls?head={OWNER}:{branch}&state=open&per_page=10")
    for pr in pulls if isinstance(pulls, list) else []:
        if (pr.get("state") == "open"
                and (pr.get("base") or {}).get("ref") == "main"
                and (pr.get("head") or {}).get("ref") == branch):
            return pr.get("number")
    return None


def owner_id():
    user = json.loads(subprocess.check_output(
        ["gh", "api", "--hostname", "github.com", "--method", "GET", "/user"],
        stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20,
    ))
    uid = user.get("id")
    if type(uid) is not int or uid <= 0:
        raise RuntimeError("无法确认 GitHub 仓库所有者身份。")
    return uid


def missing_lanes(uid, base, head, tree, lanes):
    statuses = gh_api(f"commits/{head}/statuses?per_page=100")
    if not isinstance(statuses, list):
        raise RuntimeError("无法读取提交状态列表。")
    now = datetime.now(timezone.utc)
    return [
        lane for lane in lanes
        if not proof.current_success(statuses, uid, lane, proof.description(base, head, tree, lane), now)
    ]


def pre_branch_name(head):
    return f"codex/studio-pre-{head[:12]}"


def should_rescue_run(run, jobs):
    if run.get("status") not in ACTIVE_STATUSES:
        return False
    for job in jobs:
        if job.get("name") in HOSTED_RESCUE_JOBS and job.get("status") in ACTIVE_STATUSES:
            return True
    return False


def rescue_hosted_runs(head, dry_run=False, poll_seconds=3, wait_limit=30):
    data = gh_api(f"actions/workflows/pr-gate.yml/runs?event=pull_request&head_sha={head}&per_page=5")
    runs = data.get("workflow_runs") if isinstance(data, dict) else []
    rescued = []
    for run in runs or []:
        run_id = run.get("id")
        if type(run_id) is not int or run.get("status") not in ACTIVE_STATUSES:
            continue
        jobs_resp = gh_api(f"actions/runs/{run_id}/jobs?filter=latest&per_page=100")
        jobs = jobs_resp.get("jobs", []) if isinstance(jobs_resp, dict) else []
        if not should_rescue_run(run, jobs):
            continue
        if dry_run:
            print(f"[dry-run] 将取消并重跑抢跑托管的 PR Gate run {run_id}")
            rescued.append(run_id)
            continue
        print(f"检测到抢跑托管队列的 PR Gate run {run_id}，取消并重跑以切回 Studio 证明...", flush=True)
        gh_api(f"actions/runs/{run_id}/cancel", method="POST")
        deadline = time.monotonic() + wait_limit
        while time.monotonic() < deadline:
            current = gh_api(f"actions/runs/{run_id}")
            if current.get("status") == "completed":
                break
            time.sleep(poll_seconds)
        gh_api(f"actions/runs/{run_id}/rerun", method="POST")
        rescued.append(run_id)
    return rescued


def run_controller(main_dir, host, branch, head, mode_flag):
    cmd = [
        sys.executable, "-I", "-B", "scripts/ci-apple-controller.py",
        "--host", host, "--branch", branch, "--head", head, mode_flag,
    ]
    subprocess.run(cmd, cwd=str(main_dir), check=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", help="Studio SSH 别名；默认读取 git config --local mimi.studioHost")
    parser.add_argument("--branch", help="待提交的 codex/ 分支；默认使用当前分支")
    parser.add_argument("--head", help="待提交完整 SHA；默认取目标分支 HEAD")
    parser.add_argument("--main-dir", type=Path, help="干净且同步的 main worktree 路径；默认自动查找")
    parser.add_argument("--dry-run", action="store_true", help="仅展示计划，不推送、不执行 Studio、不改动远端")
    parser.add_argument("--no-rescue", action="store_true", help="发布证明后不自动取消并重跑已在排队的托管 PR Gate")
    parser.add_argument("--rescue-only", action="store_true", help="仅检查并重跑已抢跑托管队列的 PR Gate")
    args = parser.parse_args(argv)

    cwd = Path(git(Path.cwd(), "rev-parse", "--show-toplevel"))
    current_branch = git(cwd, "symbolic-ref", "--short", "HEAD", check=False)
    branch = args.branch or current_branch
    validate_branch(branch)

    if args.head:
        head = args.head
    elif current_branch == branch:
        if git(cwd, "status", "--porcelain", "--untracked-files=all"):
            raise RuntimeError("当前工作树有未提交改动，请先提交后再运行。")
        head = git(cwd, "rev-parse", "HEAD")
    else:
        head = git(cwd, "rev-parse", f"refs/heads/{branch}")
    if not publisher.valid_sha(head):
        raise RuntimeError(f"无效的完整提交 SHA：{head}")

    main_dir = args.main_dir.resolve() if args.main_dir else find_main_worktree(cwd)
    if git(main_dir, "symbolic-ref", "--short", "HEAD") != "main":
        raise RuntimeError(f"{main_dir} 不在 main 分支上。")
    if git(main_dir, "status", "--porcelain", "--untracked-files=all"):
        raise RuntimeError(f"main worktree 不干净：{main_dir}")

    if not args.dry_run:
        git(main_dir, "fetch", "--quiet", "--no-tags", "origin", "main")
    base = git(main_dir, "rev-parse", "HEAD")
    origin_main = git(main_dir, "rev-parse", "origin/main")
    if base != origin_main:
        raise RuntimeError(f"本地 main ({base[:12]}) 与 origin/main ({origin_main[:12]}) 不一致，请先同步 main。")

    tree = git(main_dir, "merge-tree", "--write-tree", base, head)
    if not publisher.valid_sha(tree):
        raise RuntimeError("合并树计算失败，可能存在与 main 的冲突。")

    eligible, deferred = scoped_lanes(main_dir, base, head, tree)
    print(f"提交 {head[:12]} -> {branch} (base {base[:12]}, tree {tree[:12]})")
    print("Studio 可承接 lane:", ", ".join(eligible) if eligible else "(无)")
    if deferred:
        print("保持托管验证 lane:", ", ".join(deferred))

    if args.rescue_only:
        rescued = rescue_hosted_runs(head, dry_run=args.dry_run)
        print("已重路由运行:", rescued if rescued else "(无抢跑托管任务)")
        return 0

    if not eligible:
        if args.dry_run:
            print(f"[dry-run] 无需 Studio 证明，直接推送 {head[:12]} -> origin/{branch}")
            return 0
        git(cwd, "push", "origin", f"{head}:refs/heads/{branch}")
        print(f"已推送 {branch}（无需 Studio 证明）。")
        return 0

    host = args.host or git(main_dir, "config", "--local", "--get", "mimi.studioHost", check=False)
    if not host:
        raise RuntimeError("未提供 --host 且本地未配置 git config --local mimi.studioHost。")

    uid = owner_id()
    missing = missing_lanes(uid, base, head, tree, eligible)
    pr_num = open_pr_number(branch)

    if not missing:
        print("该提交所需 Studio 证明已全部有效，跳过重复执行。")
        if args.dry_run:
            print(f"[dry-run] 将确认推送 {head[:12]} -> origin/{branch}")
        else:
            git(cwd, "push", "origin", f"{head}:refs/heads/{branch}")
        if not args.no_rescue:
            rescue_hosted_runs(head, dry_run=args.dry_run)
        return 0

    if len(missing) < len(eligible):
        present = [lane for lane in eligible if lane not in missing]
        raise RuntimeError(
            f"检测到该提交已有部分 Studio 证明（已有: {', '.join(present)}；缺少: {', '.join(missing)}），"
            "控制器禁止重复发布同一提交。请先核对已有提交状态，或产生新提交后再重新验证。"
        )

    pre_branch = pre_branch_name(head) if pr_num else branch
    print(f"待补齐 Studio 证明: {', '.join(missing)}（预验证分支: {pre_branch}）")
    if args.dry_run:
        if pr_num:
            print(f"[dry-run] 检测到已打开 PR #{pr_num}：先推临时分支 {pre_branch}，出证明后再快进 {branch} 并清理临时分支")
        else:
            print(f"[dry-run] 尚未开 PR：先推 {branch}，在 Studio 跑 --plan 与 --publish，完成后即可开 PR")
        return 0

    if pr_num:
        # 已有打开的 PR：先推临时分支避免提前触发原 PR 的托管排队。
        git(cwd, "push", "--force", "origin", f"{head}:refs/heads/{pre_branch}")
    else:
        git(cwd, "push", "origin", f"{head}:refs/heads/{pre_branch}")

    try:
        run_controller(main_dir, host, pre_branch, head, "--plan")
        run_controller(main_dir, host, pre_branch, head, "--publish")
    finally:
        if pr_num:
            # 无论成功失败都尽量清理临时预验证分支，避免远端残留。
            git(cwd, "push", "origin", f":refs/heads/{pre_branch}", check=False)

    if pr_num:
        git(cwd, "push", "origin", f"{head}:refs/heads/{branch}")
        print(f"Studio 证明已发布并已更新 PR #{pr_num} 分支 {branch}。")
    else:
        print(f"Studio 证明已发布到 {branch}，现在可以安全打开 PR。")

    if not args.no_rescue:
        rescue_hosted_runs(head, dry_run=False)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError) as error:
        print(f"Studio 提交中止：{error}", file=sys.stderr)
        sys.exit(1)
