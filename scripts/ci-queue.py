#!/usr/bin/env python3
"""只读等待一次 Actions 运行。只结束本地等待，不取消、重跑或签发检查。"""
import argparse
from datetime import datetime, timezone
import json
import re
import subprocess
import sys
import time

REPO = "gaixianggeng/mimi-remote"
WARNING_SECONDS = 300
READ_ERRORS = (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, AttributeError)
NO_RUNNER = "The job was not acquired by Runner of type hosted"
# 日志只显示已知的公开任务名和平台。其他任务仍可通过编号定位。
JOBS = {
    "conversation-regressions", "Image recovery UI regressions", "Full MimiRemoteTests",
    "build-and-test", "Darwin Go / test", "app-store-release", "Tailcat integration (Linux)",
    "verify", "verify-windows", "PR Gate",
}
PLATFORMS = {"macos-26", "xcode-27", "ubuntu-latest", "ubuntu-24.04", "ubuntu-24.04-arm", "windows-latest"}


def get(path):
    raw = subprocess.check_output(
        ["gh", "api", "--hostname", "github.com", "--method", "GET", f"/repos/{REPO}/{path}"],
        stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
    return json.loads(raw)


def positive(value):
    if type(value) is not int or value < 1:
        raise ValueError
    return value


def jobs_for(run_id, head, attempt):
    # 固定尝试编号。只重跑失败项时，不混入上一轮的取消记录。
    path = f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100"
    page = get(path)
    jobs = page["jobs"]
    total = page["total_count"]
    for number in range(2, (total + 99) // 100 + 1):
        jobs.extend(get(f"{path}&page={number}")["jobs"])
    if len(jobs) != total or len({positive(j["id"]) for j in jobs}) != total:
        raise ValueError
    if any((j["run_id"], j["head_sha"], j["run_attempt"]) != (run_id, head, attempt) for j in jobs):
        raise ValueError
    return jobs


def unassigned(job):
    # 未分配机器时 GitHub 仍可能填写 started_at，甚至返回 runner_id=0。
    return (not job["runner_id"] and not job["runner_name"] and job["steps"] == []
            and "self-hosted" not in job["labels"])


def acquisition_failed(job):
    if job["status"] != "completed" or job["conclusion"] not in ("cancelled", "failure", "timed_out"):
        return False
    # 普通取消和容量提示不足以确认超时。只接受本仓库对应检查的失败注解。
    prefix = f"https://api.github.com/repos/{REPO}/check-runs/"
    url = job["check_run_url"]
    if url != prefix + str(job["id"]):
        raise ValueError
    annotations = get(f"check-runs/{job['id']}/annotations?per_page=100")
    return any(a["annotation_level"] == "failure" and a["message"].startswith(NO_RUNNER)
               for a in annotations)


def elapsed(job, now):
    def parse(value):
        return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    end = parse(job["completed_at"]) if job["status"] == "completed" else now
    return max(0, int((end - parse(job["created_at"])).total_seconds()))


def describe(job, seconds):
    name = job["name"].rsplit(" / ", 1)[-1]
    if job["name"] in JOBS:
        name = job["name"]
    label = next((v for v in job["labels"] if v in PLATFORMS), "runner")
    task = name if name in JOBS else "job"
    return f"{task} #{job['id']} ({label}) 已等 {seconds // 60} 分 {seconds % 60:02d} 秒"


def inspect_jobs(jobs, now):
    failed, waiting = [], []
    incomplete = False
    for job in jobs:
        if not unassigned(job):
            continue
        try:
            if acquisition_failed(job):
                failed.append(describe(job, elapsed(job, now)))
            elif job["status"] == "queued" and PLATFORMS.intersection(job["labels"]):
                seconds = elapsed(job, now)
                if seconds >= WARNING_SECONDS:
                    waiting.append(describe(job, seconds))
        except READ_ERRORS:
            # 同批另一个任务的注解暂不可用时，仍需报告已确认的超时。
            incomplete = True
    if incomplete and not failed:
        raise ValueError
    return failed, waiting


def watch(run_id, head, after_warning=None):
    positive(run_id)
    if not re.fullmatch("[0-9a-f]{40}", head):
        raise ValueError
    attempt = None
    while True:
        run = get(f"actions/runs/{run_id}")
        if (run["repository"]["full_name"], run["id"], run["head_sha"]) != (REPO, run_id, head):
            raise ValueError
        if attempt is None:
            attempt = positive(run["run_attempt"])
            if after_warning is not None and after_warning != attempt:
                raise ValueError
            print(f"https://github.com/{REPO}/actions/runs/{run_id} · {head[:8]} · 第 {attempt} 次", flush=True)
        if run["run_attempt"] != attempt:
            raise ValueError

        jobs = jobs_for(run_id, head, attempt)
        failed, waiting = inspect_jobs(jobs, datetime.now(timezone.utc))
        # 有一个任务确认排队超时就交还控制，即使其他任务还在运行。
        if failed:
            print("托管 Runner 分配超时，下列任务未启动。", *failed, sep="\n")
            if run["event"] == "workflow_dispatch" and run["path"] in (
                    ".github/workflows/nightly.yml", ".github/workflows/ios-ci.yml", ".github/workflows/release.yml"):
                print("停止重发。先核对上传回执和分发状态，评估按原构建恢复，避免并行发布。")
            else:
                print("停止原样重跑。核对分流，评估拆分独立改动或先用 Studio 验证。必需门禁仍须通过。")
            return 3
        if run["status"] == "completed":
            if run["conclusion"] == "success":
                print("该次运行成功。合并前仍须核对最新提交和全部必需检查。")
                return 0
            print("该次运行未通过，未确认托管 Runner 分配超时。请检查失败步骤或取消原因。")
            return 1
        if waiting and after_warning is None:
            print("仍在排队，尚未确认超时。保留在途任务。", *waiting, sep="\n")
            print(f"报告耗时并评估分流。继续等待本次运行时追加 --after-warning {attempt}。")
            return 4
        time.sleep(30)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run_id", type=int)
    parser.add_argument("--head", required=True, help="待核验的完整提交 SHA")
    parser.add_argument("--after-warning", type=int, help="首次预警后继续等待的原 run_attempt")
    args = parser.parse_args()
    try:
        return watch(args.run_id, args.head, args.after_warning)
    except READ_ERRORS:
        print("读取失败或运行身份、数据不符。核对原运行、提交和尝试编号，不要据此重跑。", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
