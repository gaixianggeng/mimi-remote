#!/usr/bin/env python3
"""只读确认远端写入，按 PR、提交和运行 ID 恢复 PR Gate 监听。"""
import argparse
from datetime import datetime, timezone
import json
import re
import subprocess
import sys
import time
from urllib.parse import quote

REPO = "gaixianggeng/mimi-remote"
WORKFLOW = "pr-gate.yml"


class Mismatch(Exception):
    """远端状态不允许复用这次验证。"""


def api(path, timeout):
    response = subprocess.run(
        ["gh", "api", "--method", "GET", f"repos/{REPO}/{path}"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout, check=True,
    )
    return json.loads(response.stdout)


def read(path, deadline):
    for delay in (2, 4, 8, 16, 30, None):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("等待超时，未确认成功。")
        try:
            return api(path, min(25, remaining))
        except (subprocess.SubprocessError, json.JSONDecodeError) as error:
            if delay is None:
                raise TimeoutError("多次读取失败，请使用原提交和运行 ID 恢复。") from error
            print(f"GitHub 读取失败，{delay} 秒后重试只读请求。", flush=True)
            time.sleep(min(delay, max(0, deadline - time.monotonic())))


def check_head(pr, sha):
    if pr["head"]["sha"] != sha:
        raise Mismatch("PR HEAD 已变化，请检查新提交。")
    if pr["base"]["ref"] != "main" or pr["base"]["repo"]["full_name"] != REPO:
        raise Mismatch("目标仓库或分支不匹配。")


def matches(run, pr, sha):
    return (run["event"] == "pull_request" and run["head_sha"] == sha
            and run["path"] == f".github/workflows/{WORKFLOW}"
            and any(item["number"] == pr and item["head"]["sha"] == sha
                    for item in run["pull_requests"]))


def report_time(run, completed_at):
    def stamp(value):
        return datetime.fromisoformat(value.replace("Z", "+00:00"))

    elapsed = int((stamp(completed_at) - stamp(run["created_at"])).total_seconds())
    observed = max(0, int((datetime.now(timezone.utc) - stamp(completed_at)).total_seconds()))
    verdict = "超过 15 分钟" if elapsed > 900 else "在 15 分钟内"
    print(f"首次触发至汇总 {elapsed} 秒（{verdict}），汇总至此次读回 {observed} 秒。", flush=True)


def latest_run(number, sha, deadline):
    result = read(f"actions/workflows/{WORKFLOW}/runs?event=pull_request&head_sha={sha}", deadline)
    matches_pr = (r for r in result["workflow_runs"] if matches(r, number, sha))
    return max(matches_pr, key=lambda r: r["id"], default=None)


def check_open(number, sha, deadline):
    pr = read(f"pulls/{number}", deadline)
    check_head(pr, sha)
    if pr["state"] != "open":
        raise Mismatch("PR 已关闭，使用 confirm-merge 单独确认是否合并。")


def watch(number, sha, run_id, deadline):
    last = None
    while time.monotonic() < deadline:
        check_open(number, sha, deadline)
        if not run_id:
            newest = latest_run(number, sha, deadline)
            if not newest:
                if last is None:
                    print("等待此提交的 PR Gate。", flush=True)
                    last = "waiting"
                time.sleep(min(10, max(0, deadline - time.monotonic())))
                continue
            run_id = newest["id"]
        path = f"actions/runs/{run_id}"
        run = read(path, deadline)
        if run["id"] != run_id or not matches(run, number, sha):
            raise Mismatch("运行与工作流、PR 或提交不匹配。")
        attempt = run["run_attempt"]
        state = (attempt, run["status"])
        if state != last:
            print(f"https://github.com/{REPO}/{path}  尝试 {attempt}  {state[1]}", flush=True)
            last = state
        if run["status"] == "completed":
            jobs = read(f"{path}/attempts/{attempt}/jobs?per_page=100", deadline)["jobs"]
            gate = [j for j in jobs if j["name"] == "PR Gate"]
            latest = latest_run(number, sha, deadline)
            if not latest or latest["id"] != run_id:
                raise Mismatch("本次运行已过期或无法确认，请重新查询最新运行。")
            if latest["run_attempt"] != attempt or latest["status"] != "completed":
                time.sleep(min(10, max(0, deadline - time.monotonic())))
                continue
            check_open(number, sha, deadline)
            complete = len(gate) == 1 and gate[0].get("completed_at")
            if complete:
                report_time(run, gate[0]["completed_at"])
            if (run["conclusion"] != "success" or latest["conclusion"] != "success"
                    or not complete or gate[0]["conclusion"] != "success"):
                for job in jobs:
                    if job["conclusion"] not in ("success", "skipped"):
                        print(f"未通过 https://github.com/{REPO}/{path}/job/{job['id']}")
                raise Mismatch("本次 PR Gate 未通过或缺少唯一的成功汇总。")
            print(f"PR Gate 已通过，受检 HEAD {sha}，完成时间 {gate[0]['completed_at']}。")
            return
        time.sleep(min(60, max(0, deadline - time.monotonic())))
    raise TimeoutError("等待超时，保留原运行 ID 恢复。")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    for name in ("watch", "confirm-merge", "confirm-push"):
        cmd = commands.add_parser(name)
        if name == "confirm-push":
            cmd.add_argument("branch")
        else:
            cmd.add_argument("pr", type=int)
        cmd.add_argument("--head", required=True, help="写入前记录的完整 HEAD SHA")
        if name == "watch":
            cmd.add_argument("--run-id", type=int, help="恢复原工作流运行")
            cmd.add_argument("--timeout", type=int, default=5400, help="最长等待秒数")
    args = parser.parse_args()
    if not re.fullmatch("[a-f0-9]{40}", args.head):
        parser.error("--head 必须是完整的 40 位提交 SHA")
    deadline = time.monotonic() + getattr(args, "timeout", 180)
    if args.action == "watch":
        watch(args.pr, args.head, args.run_id, deadline)
    elif args.action == "confirm-push":
        if subprocess.run(["git", "check-ref-format", f"refs/heads/{args.branch}"]).returncode:
            parser.error("分支名无效")
        ref = read("git/ref/heads/" + quote(args.branch, safe="/"), deadline)
        if ref["ref"] != f"refs/heads/{args.branch}" or ref["object"]["sha"] != args.head:
            raise Mismatch("远端分支与预期提交不一致，请检查远端进度。")
        print(f"远端分支已指向 {args.head}。")
    else:
        pr = read(f"pulls/{args.pr}", deadline)
        check_head(pr, args.head)
        if not pr["merged"] or not pr["merged_at"]:
            raise Mismatch("未确认合并，请重新核对授权、分支保护和必需检查。")
        print(f"已确认合并，时间 {pr['merged_at']}。")


if __name__ == "__main__":
    try:
        main()
    except (Mismatch, TimeoutError, OSError, KeyError, TypeError, ValueError, AttributeError) as error:
        print(f"无法确认，{error}", file=sys.stderr)
        sys.exit(1)
