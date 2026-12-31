#!/usr/bin/env python3
"""Push a reviewed codex/ branch with race-free Studio pre-validation and hosted queue rescue."""
import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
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
# 与 ci-apple-worker.py 保持一致：启动脚本改动不能交给 Studio 执行。
LAUNCH_SCRIPTS = frozenset({
    b"scripts/ci-apple-trial.py",
    b"scripts/ci-apple-go.sh",
    b"scripts/ios-device-gui-handoff-macos.sh",
})
# 仅当这些本可由 Studio 承接的托管任务已经在排队或运行中时，才取消并重跑 PR Gate 切回 Studio。
HOSTED_RESCUE_JOBS = {
    "iOS / ios-preflight": {"ios", "ios_ui"},
    "iOS / conversation-regressions": {"ios"},
    "iOS / Image recovery UI regressions": {"ios", "ios_ui"},
    "iOS Full Tests / Full MimiRemoteTests": {"full"},
    "Mac App / build-and-test": {"macos"},
    "Darwin Go / test": {"darwin_go"},
    "Tailcat desktop / native (macos-26)": {"tailcat"},
}


def git(cwd, *args, check=True, env=None):
    proc = subprocess.run(
        ["git", "--no-replace-objects", *args],
        cwd=str(cwd), text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
    )
    if check and proc.returncode != 0:
        raise RuntimeError(proc.stderr.strip() or f"git {' '.join(args)} failed")
    return proc.stdout.strip()


def state_dir(cwd):
    common = git(cwd, "rev-parse", "--path-format=absolute", "--git-common-dir")
    path = Path(common) / "mimi-studio"
    path.mkdir(mode=0o700, exist_ok=True)
    return path


@contextmanager
def locked(path):
    with path.with_suffix(".lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("本机已有相同操作，等待结束后重新核对状态。", flush=True)
            fcntl.flock(lock, fcntl.LOCK_EX)
        yield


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


def find_worktree(cwd, branch):
    for path, ref in parse_worktrees(git(cwd, "worktree", "list", "--porcelain")):
        if ref == f"refs/heads/{branch}":
            return path
    return None


def main_worktree(cwd, explicit):
    if not explicit:
        path = find_worktree(cwd, "main")
        if not path:
            raise RuntimeError("请先在独立工作树检出 main。")
        return path
    path = explicit.resolve()
    # 新合并提交尚未推送，控制器必须能从同一 Git 对象库读取它。
    common = ("rev-parse", "--path-format=absolute", "--git-common-dir")
    if (Path(git(path, "rev-parse", "--show-toplevel")).resolve() != path
            or Path(git(path, *common)).resolve() != Path(git(cwd, *common)).resolve()):
        raise RuntimeError("--main-dir 必须是同一仓库的 main 工作树根目录。")
    return path


def check_checkout(path, branch, expected):
    if (git(path, "symbolic-ref", "--short", "HEAD", check=False) != branch
            or git(path, "rev-parse", "HEAD") != expected):
        raise RuntimeError(f"{branch} 工作树的分支或提交已变化，请重新核对。")
    if git(path, "--no-optional-locks", "status", "--porcelain", "--untracked-files=all"):
        raise RuntimeError(f"{branch} 工作树有未提交改动，请先处理。")


def remote_main():
    ref = gh_api("git/ref/heads/main")
    obj = ref.get("object") if isinstance(ref, dict) else None
    if (not isinstance(obj, dict) or ref.get("ref") != "refs/heads/main"
            or obj.get("type") != "commit" or not publisher.valid_sha(obj.get("sha"))):
        raise RuntimeError("无法核实远端 main。")
    return obj["sha"]


def sync_main(main_dir, dry_run):
    current = git(main_dir, "rev-parse", "HEAD")
    check_checkout(main_dir, "main", current)
    if not dry_run:
        git(main_dir, "fetch", "--quiet", "--no-tags", "origin", "refs/heads/main:refs/remotes/origin/main")
    base = remote_main()
    if dry_run and current != base:
        print(f"[dry-run] 将尝试快进 main {current[:12]} -> {base[:12]}，再按最新范围判断是否合入主题分支。")
        return None
    if not dry_run and git(main_dir, "rev-parse", "refs/remotes/origin/main") != base:
        raise RuntimeError("origin/main 与 GitHub 主线不一致，请核对远端后重新提交。")
    check_checkout(main_dir, "main", current)
    if current != base:
        if git(main_dir, "merge-base", current, base) != current:
            raise RuntimeError("本地 main 领先或已分叉，无法自动快进。")
        git(main_dir, "merge", "--ff-only", "--no-autostash", "--no-overwrite-ignore", base)
        check_checkout(main_dir, "main", base)
        print(f"已快进 main {current[:12]} -> {base[:12]}")
    return base


def candidate_tree(main_dir, base, head):
    try:
        tree = git(main_dir, "merge-tree", "--write-tree", base, head)
    except RuntimeError:
        raise RuntimeError("无法预合并，请检查主题分支与 main 的冲突及提交是否可用。") from None
    if not publisher.valid_sha(tree):
        raise RuntimeError("无法核实合并树。")
    return tree


def preview_submission(main_dir, base, head):
    # A normal Studio submission already includes main. A docs-only topic may have diverged.
    if git(main_dir, "merge-base", base, head) == base:
        tree = git(main_dir, "rev-parse", f"{head}^{{tree}}")
        return tree, submission_lanes(main_dir, base, head, tree)[0]

    # Keep merge-tree's objects out of the repository, including when it reports conflicts.
    objects = git(main_dir, "rev-parse", "--path-format=absolute", "--git-path", "objects")
    previous = os.environ.get("GIT_OBJECT_DIRECTORY")
    with tempfile.TemporaryDirectory() as tmp:
        info = Path(tmp) / "info"
        info.mkdir()
        (info / "alternates").write_text(objects + "\n")
        os.environ["GIT_OBJECT_DIRECTORY"] = tmp
        try:
            tree = candidate_tree(main_dir, base, head)
            return tree, submission_lanes(main_dir, base, head, tree)[0]
        finally:
            if previous is None:
                os.environ.pop("GIT_OBJECT_DIRECTORY")
            else:
                os.environ["GIT_OBJECT_DIRECTORY"] = previous


def merge_main(topic_dir, branch, head, base, tree):
    # 不改写已推送的提交。只允许把刚才预合并过的固定基线并入已审阅的分支尖端。
    check_checkout(topic_dir, branch, head)
    git(topic_dir, "merge", "--no-ff", "--no-edit", "--no-autostash", "--no-overwrite-ignore",
        "-m", f"Merge main into {branch} for Studio validation", base)
    merged = git(topic_dir, "rev-parse", "HEAD")
    check_checkout(topic_dir, branch, merged)
    if git(topic_dir, "show", "-s", "--format=%P %T", merged) != f"{head} {base} {tree}":
        raise RuntimeError("实际合并的父提交或文件树与预检不符，请重新审阅。")
    print(f"已将 main {base[:12]} 合入 {branch}，待验证提交 {head[:12]} -> {merged[:12]}")
    return merged


def check_candidate(cwd, main_dir, branch, base, head):
    check_checkout(main_dir, "main", base)
    if git(cwd, "rev-parse", f"refs/heads/{branch}") != head or remote_main() != base:
        raise RuntimeError("主题分支或远端 main 已变化，请重新审阅并提交，不能沿用旧证明。")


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


def submission_lanes(main_dir, base, head, tree):
    eligible, deferred = scoped_lanes(main_dir, base, head, tree)
    blocked = [lane for lane in deferred if lane != "linux_go"]
    if blocked:
        raise RuntimeError(
            f"Studio 无法验证 {', '.join(blocked)}，已阻止推送。请检查启动脚本和受保护的 CI 改动，"
            "不能自动改用 GitHub macOS。"
        )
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
        for path in proc.stdout.split(b"\0"):
            if not path:
                continue
            if path in LAUNCH_SCRIPTS:
                return proof.ALL_LANES
            blocked.update(proof._github_path_lanes(path, base, tree))
            if blocked == proof.ALL_LANES:
                return proof.ALL_LANES
    return frozenset(blocked)


def open_pr_number(branch):
    pulls = gh_api(f"pulls?head={OWNER}:{branch}&state=open&per_page=10")
    if not isinstance(pulls, list):
        raise RuntimeError("无法核实打开的 PR。")
    for pr in pulls:
        if (pr.get("state") == "open"
                and (pr.get("base") or {}).get("ref") == "main"
                and (pr.get("head") or {}).get("ref") == branch):
            if pr["user"]["login"] != OWNER or pr["head"]["repo"]["full_name"] != proof.REPO:
                raise RuntimeError("非所有者同仓库 PR，不能执行 Studio 预验证。")
            return pr["number"]
    return None


def owner_id():
    user = json.loads(subprocess.check_output(
        ["gh", "api", "--hostname", "github.com", "--method", "GET", "/user"],
        stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20,
    ))
    uid = user.get("id")
    if type(uid) is not int or uid <= 0 or user.get("login") != OWNER:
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


def should_rescue_run(run, jobs, lanes):
    # The Linux verify job still executes packaging checks even with a valid proof.
    return (run["status"] in ACTIVE_STATUSES
            and not any(j.get("conclusion") in ("failure", "timed_out") for j in jobs)
            and any(j["status"] in ACTIVE_STATUSES and HOSTED_RESCUE_JOBS.get(j["name"], set()).intersection(lanes)
                    for j in jobs))


def rescue_hosted_runs(root, branch, base, head, tree, lanes, number, dry_run=False, poll_seconds=3, wait_limit=120):
    if not number or not lanes:
        return []

    def matches(run):
        return (run.get("event") == "pull_request" and run.get("path") == ".github/workflows/pr-gate.yml"
                and run.get("head_sha") == head and run.get("head_branch") == branch
                and (run.get("head_repository") or {}).get("full_name") == proof.REPO
                and any(p["number"] == number and p["base"]["sha"] == base and p["head"]["sha"] == head
                        for p in run.get("pull_requests", [])))

    def recheck():
        pr = gh_api(f"pulls/{number}")
        uid = publisher.check_remote(base, head, branch)
        if (pr["state"] != "open" or pr["user"]["id"] != uid or pr["base"]["ref"] != "main"
                or pr["base"]["sha"] != base or pr["head"]["ref"] != branch or pr["head"]["sha"] != head
                or pr["head"]["repo"]["full_name"] != proof.REPO or candidate_tree(root, base, head) != tree
                or missing_lanes(uid, base, head, tree, lanes)):
            raise RuntimeError("PR 或 Studio 证明已变化，停止救援。")

    data = gh_api(f"actions/workflows/pr-gate.yml/runs?event=pull_request&head_sha={head}&per_page=20")
    run = next((r for r in data["workflow_runs"] if matches(r)), None)
    if not run:
        return []
    run_id, attempt = run["id"], run["run_attempt"]
    url = f"actions/runs/{run_id}"
    pending = state_dir(root) / f"rescue-{run_id}-{attempt}"

    def reload_run():
        item = gh_api(url)
        if not matches(item) or item["id"] != run_id or item["run_attempt"] != attempt:
            raise RuntimeError("PR Gate 尝试已变化，停止救援。")
        return item

    with locked(pending):
        current = reload_run()
        if not pending.exists():
            if current["status"] not in ACTIVE_STATUSES:
                return []
            jobs = gh_api(f"{url}/attempts/{attempt}/jobs?per_page=100")["jobs"]
            if not should_rescue_run(current, jobs, lanes):
                return []
            recheck()
            if dry_run:
                print(f"[dry-run] 将取消并重跑 PR Gate {run_id}，尝试 {attempt}")
                return [run_id]
            if reload_run()["status"] not in ACTIVE_STATUSES:
                return []
            pending.touch(exist_ok=False)
            gh_api(f"{url}/cancel", method="POST")
        elif dry_run:
            print(f"[dry-run] 等待 PR Gate {run_id} 确认取消后重跑")
            return [run_id]
        deadline = time.monotonic() + wait_limit
        while True:
            current = reload_run()
            if current["status"] == "completed":
                break
            if time.monotonic() >= deadline:
                raise RuntimeError(f"PR Gate {run_id} 尚未结束，未重跑。核实取消状态后用 --rescue-only 继续。")
            time.sleep(poll_seconds)
        if current["conclusion"] != "cancelled":
            pending.unlink()
            return []
        recheck()
        current = reload_run()
        if current["status"] != "completed" or current["conclusion"] != "cancelled":
            raise RuntimeError("PR Gate 状态已变化，未重跑。")
        gh_api(f"{url}/rerun", method="POST")
        pending.unlink()
        return [run_id]


def run_controller(main_dir, host, branch, head, mode_flag):
    cmd = [
        sys.executable, "-I", "-B", "scripts/ci-apple-controller.py",
        "--host", host, "--branch", branch, "--head", head, mode_flag,
    ]
    subprocess.run(cmd, cwd=str(main_dir), check=True)


def push(cwd, head, branch, *options):
    spec = f"{head}:refs/heads/{branch}"
    git(cwd, "push", *options, "origin", spec, env=dict(os.environ, MIMI_STUDIO_SUBMIT_REF=spec))


def preflight(topic, branch, head, lanes):
    if not topic:
        raise RuntimeError("请先检出已审阅的主题分支，再运行本地预检。")
    check_checkout(topic, branch, head)
    checks = ["check-source-size.sh"]
    if {"ios", "ios_ui", "full"}.intersection(lanes):
        checks.append("check-ios-localization.sh")
    env = {k: v for k, v in os.environ.items() if k not in ("GITHUB_TOKEN", "GH_TOKEN", "SSH_AUTH_SOCK")}
    for script in checks:
        subprocess.run(["bash", f"scripts/{script}"], cwd=topic, env=env, check=True)
    check_checkout(topic, branch, head)


def owned_branch(marker, head):
    suffix = marker.read_text()
    if not re.fullmatch("[a-f0-9]{16}", suffix):
        raise RuntimeError("预验证分支归属记录无效。")
    return f"codex/studio-pre-{head[:12]}-{suffix}"


def temporary_branch(cwd, marker, head):
    if not marker.exists():
        tmp = marker.with_suffix(".tmp")
        tmp.write_text(secrets.token_hex(8))
        tmp.replace(marker)
    branch = owned_branch(marker, head)
    ref = f"refs/heads/{branch}"
    remote = git(cwd, "ls-remote", "--heads", "origin", ref)
    if not remote:
        push(cwd, head, branch, f"--force-with-lease={ref}:")
    elif remote != f"{head}\t{ref}":
        raise RuntimeError(f"临时分支 {branch} 已变化，拒绝覆盖。")
    return branch


def cleanup(cwd, marker, head):
    if not marker.exists():
        return
    ref = "refs/heads/" + owned_branch(marker, head)
    if git(cwd, "ls-remote", "--heads", "origin", ref):
        try:
            git(cwd, "push", f"--force-with-lease={ref}:{head}", "origin", f":{ref}")
        except RuntimeError:
            raise RuntimeError(f"未能清理 {ref}，已保留归属记录，请核对后重新提交。") from None
    marker.unlink()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", help="Studio SSH 别名；默认读取 git config --local mimi.studioHost")
    parser.add_argument("--branch", help="待提交的 codex/ 分支；默认使用当前分支")
    parser.add_argument("--head", help="同步前已审阅的主题分支完整 SHA，默认取该分支尖端")
    parser.add_argument("--main-dir", type=Path, help="干净的 main 工作树，自动查找并仅允许快进")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true", help="仅展示计划，不同步分支、不推送、不执行 Studio")
    mode.add_argument("--check-ready", action="store_true", help="开 PR 前只读复核远端分支、合并树与 Studio 证明")
    parser.add_argument("--no-rescue", action="store_true", help="发布证明后不自动取消并重跑已在排队的托管 PR Gate")
    parser.add_argument("--rescue-only", action="store_true", help="仅检查并重跑已抢跑托管队列的 PR Gate")
    parser.add_argument("--fallback-hosted", action="store_true", help="仅限无需 Mac 的提交，确认 Studio 离线后改用托管 Linux")
    args = parser.parse_args(argv)

    cwd = Path(git(Path.cwd(), "rev-parse", "--show-toplevel"))
    current_branch = git(cwd, "symbolic-ref", "--short", "HEAD", check=False)
    branch = args.branch or current_branch
    validate_branch(branch)

    head = args.head or git(cwd, "rev-parse", f"refs/heads/{branch}")
    if not publisher.valid_sha(head):
        raise RuntimeError(f"无效的完整提交 SHA：{head}")

    if args.head and git(cwd, "rev-parse", f"refs/heads/{branch}") != head:
        raise RuntimeError("--head 必须与同步前已审阅的主题分支尖端一致。")
    topic_dir = cwd if current_branch == branch else find_worktree(cwd, branch)
    if topic_dir:
        check_checkout(topic_dir, branch, head)
    main_dir = main_worktree(cwd, args.main_dir)
    if args.check_ready:
        base = remote_main()
        check_checkout(main_dir, "main", base)
        tree, eligible = preview_submission(main_dir, base, head)
        if eligible and not (args.fallback_hosted and eligible == ["linux_go"]):
            missing = missing_lanes(owner_id(), base, head, tree, eligible)
            if missing:
                raise RuntimeError(f"缺少 Studio 证明 {', '.join(missing)}，请先重新提交验证。")
        publisher.check_remote(base, head, branch)
        print(f"可开 PR：base {base[:12]}，head {head[:12]}，tree {tree[:12]}。")
        return 0
    base = sync_main(main_dir, args.dry_run or args.rescue_only)
    if base is None:
        if args.rescue_only:
            raise RuntimeError("main 未同步，不能救援旧基线。")
        return 0

    tree = candidate_tree(main_dir, base, head)
    eligible, deferred = submission_lanes(main_dir, base, head, tree)
    if args.rescue_only:
        if not eligible or missing_lanes(owner_id(), base, head, tree, eligible):
            raise RuntimeError("缺少完整有效的 Studio 证明，未取消任何任务。")
        rescued = rescue_hosted_runs(main_dir, branch, base, head, tree, eligible, open_pr_number(branch), args.dry_run)
        print("已匹配运行:", rescued or "(无抢跑托管任务)")
        return 0
    if eligible:
        host = args.host or git(main_dir, "config", "--local", "--get", "mimi.studioHost", check=False)
        if not host and not args.dry_run:
            raise RuntimeError("未提供 --host 且本地未配置 git config --local mimi.studioHost。")
    if eligible and git(main_dir, "merge-base", base, head) != base:
        if not topic_dir:
            raise RuntimeError(f"请先在干净的工作树检出 {branch}，再自动合入 main。")
        if args.dry_run:
            print(f"[dry-run] 将把 main {base[:12]} 合入 {branch}，按新提交重新核对范围与 Studio 证明。")
            return 0
        head = merge_main(topic_dir, branch, head, base, tree)
        tree = candidate_tree(main_dir, base, head)
        eligible, deferred = submission_lanes(main_dir, base, head, tree)

    print(f"提交 {head[:12]} -> {branch} (base {base[:12]}, tree {tree[:12]})")
    print("Studio 可承接 lane:", ", ".join(eligible) if eligible else "(无)")
    if deferred:
        print("保持托管验证 lane:", ", ".join(deferred))

    if not eligible:
        if args.dry_run:
            print(f"[dry-run] 无需 Studio 证明，直接推送 {head[:12]} -> origin/{branch}")
            return 0
        check_candidate(cwd, main_dir, branch, base, head)
        push(cwd, head, branch)
        print(f"已推送 {branch}（无需 Studio 证明）。")
        return 0

    uid = owner_id()
    if args.dry_run:
        missing = missing_lanes(uid, base, head, tree, eligible)
        open_pr_number(branch)
        plan = f"临时分支验证 {', '.join(missing)}" if missing else "复用现有证明"
        print(f"[dry-run] {plan}，确认后推送 {branch}")
        return 0

    marker = state_dir(cwd) / f"pre-{head}"
    with locked(marker):
        # Another worktree may have finished publishing while we waited.
        missing = missing_lanes(uid, base, head, tree, eligible)
        pr_num = open_pr_number(branch)
        if missing:
            preflight(topic_dir, branch, head, eligible)
            check_candidate(cwd, main_dir, branch, base, head)
            # Even a new topic could be used to open a PR while Studio is still running.
            pre_branch = temporary_branch(cwd, marker, head)
            try:
                run_controller(main_dir, host, pre_branch, head, "--publish")
            except subprocess.CalledProcessError as error:
                if error.returncode in (2, 10):
                    cleanup(cwd, marker, head)
                    if error.returncode == 10 and args.fallback_hosted and eligible == ["linux_go"]:
                        check_candidate(cwd, main_dir, branch, base, head)
                        push(cwd, head, branch)
                        print("Studio 已确认离线，本次走托管 Linux。")
                        return 0
                else:
                    print("远端结果未知，保留预验证分支。恢复连接后重新提交。", file=sys.stderr)
                raise
            if missing_lanes(uid, base, head, tree, eligible):
                raise RuntimeError("Studio 证明不完整，停止更新 PR。")
        cleanup(cwd, marker, head)
        check_candidate(cwd, main_dir, branch, base, head)
        push(cwd, head, branch)
    print(f"Studio 证明已确认，已推送 {branch}。")
    if not args.no_rescue:
        rescue_hosted_runs(main_dir, branch, base, head, tree, eligible, pr_num)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError) as error:
        print(f"Studio 提交中止：{error}", file=sys.stderr)
        sys.exit(1)
