#!/usr/bin/env python3
"""Resolve one Apple CI lane. Run this verifier from a trusted base with python3 -I."""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone

REPO = "gaixianggeng/mimi-remote"
LANES = ("ios", "ios_ui", "macos", "darwin_go", "full", "tailcat", "linux_go")
ALL_LANES = frozenset(LANES)
GO_TARGETS = "go1.25.0|ubuntu24.04-arm64|linux-amd64+arm64|windows-amd64"
# Keep the trusted publisher's expectation independent of worker-supplied counts.
# verify-pr ui also checks the identity of every recovery and desktop queue test.
IOS_UI_TEST_COUNT = 5 + 6
SHA = re.compile(r"[0-9a-f]{40}")

# 已知 workflow 改动按 Studio 实际替代的 job 定义判定：job 步骤、环境或矩阵未变时
# 可复用 Studio 证明，编排/非 Studio job 改动仍由 GitHub Ubuntu 侧执行校验；一旦改动
# 涉及 Studio 替代的 job，则对应 lane 回退托管。apple-route.yml 信任入口、
# 未执行的自定义 Action 与未知 .github/ 路径始终保持托管（fail-closed）。
SAFE_GITHUB_FILES = frozenset({
    b".github/dependabot.yml",
    b".github/pull_request_template.md",
    b".github/workflows/pr-metadata.yml",
    b".github/workflows/codex-protocol.yml",
    b".github/workflows/public-repo-safety.yml",
    b".github/workflows/docs-ci.yml",
    b".github/workflows/windows-ci.yml",
    b".github/workflows/claude-bridge-ci.yml",
    b".github/workflows/nightly.yml",
    b".github/workflows/release.yml",
    b".github/workflows/pr-gate.yml",
    b".github/workflows/main-ci.yml",
})
SAFE_GITHUB_PREFIXES = (b".github/issue_template/",)
WORKFLOW_JOBS = {
    b".github/workflows/ios-ci.yml": (
        frozenset({"ios", "ios_ui"}),
        ("apple-route", "ios-preflight", "conversation-regressions", "image-recovery-ui-regressions"),
    ),
    b".github/workflows/ios-full-tests.yml": (
        frozenset({"full"}),
        ("apple-route", "full-xctest"),
    ),
    b".github/workflows/macos-ci.yml": (
        frozenset({"macos"}),
        ("apple-route", "build-and-test"),
    ),
    b".github/workflows/darwin-go.yml": (
        frozenset({"darwin_go"}),
        ("apple-route", "test"),
    ),
    b".github/workflows/tailcat-desktop.yml": (
        frozenset({"tailcat"}),
        ("apple-route", "native"),
    ),
    b".github/workflows/go-ci.yml": (
        frozenset({"linux_go"}),
        ("go-route", "verify", "verify-windows"),
    ),
}
LANE_GITHUB_PREFIXES = (
    (b".github/actions/setup-ios-simulator/", frozenset({"ios", "ios_ui", "full"})),
)


def context(lane):
    return "Studio Go / linux" if lane == "linux_go" else f"Studio Apple / {lane}"


def description(base, head, tree, lane):
    if lane not in LANES or not all(SHA.fullmatch(x) for x in (base, head, tree)):
        raise ValueError("invalid proof input")
    tools = GO_TARGETS if lane == "linux_go" else "27C47|26.2"
    if lane == "ios":
        tools += "|m5-core+ui-shard-or-serial"
    value = f"{REPO}|v1|{base}|{head}|{tree}|{lane}|{tools}"
    return "v1 " + hashlib.sha256(value.encode("utf-8")).hexdigest()


def output(*args):
    return subprocess.check_output(
        args, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=12
    )


def git(*args):
    return output("git", "--no-replace-objects", "-c", "core.fsmonitor=false", *args)


def api(commit, resource):
    # Both endpoints are arrays. Never follow a URL supplied by an event or a status.
    path = f"/repos/{REPO}/commits/{commit}/{resource}?per_page=100"
    data = json.loads(output("gh", "api", "--hostname", "github.com", "--method", "GET", path))
    if not isinstance(data, list):
        raise ValueError("unexpected response")
    return data


def _workflow_signature(data, jobs):
    proc = subprocess.run(
        ["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load(STDIN.read))"],
        input=data, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=12,
    )
    if proc.returncode != 0:
        raise ValueError("workflow parse failed")
    workflow = json.loads(proc.stdout)
    if not isinstance(workflow, dict):
        raise ValueError("workflow root")
    entries = workflow.get("jobs") or {}
    if not isinstance(entries, dict):
        raise ValueError("workflow jobs")
    return (workflow.get("env"), workflow.get("defaults"),
            tuple((name, entries.get(name)) for name in jobs))


def _workflow_jobs_changed(base, candidate, path, jobs):
    if not SHA.fullmatch(str(base)) or not SHA.fullmatch(str(candidate)):
        return True
    try:
        old = git("show", f"{base}:{path.decode('ascii')}")
        new = git("show", f"{candidate}:{path.decode('ascii')}")
        return _workflow_signature(old, jobs) != _workflow_signature(new, jobs)
    except (OSError, ValueError, UnicodeDecodeError, subprocess.SubprocessError):
        return True


def _github_path_lanes(path, base=None, candidate=None):
    lowered = path.lower()
    if lowered != b".github" and not lowered.startswith(b".github/"):
        return frozenset()
    if lowered in SAFE_GITHUB_FILES or lowered.startswith(SAFE_GITHUB_PREFIXES):
        return frozenset()
    if lowered in WORKFLOW_JOBS:
        if path != lowered:
            return ALL_LANES
        lanes, jobs = WORKFLOW_JOBS[lowered]
        return lanes if _workflow_jobs_changed(base, candidate, path, jobs) else frozenset()
    for prefix, lanes in LANE_GITHUB_PREFIXES:
        if lowered.startswith(prefix):
            return lanes
    # apple-route.yml 信任入口、未执行的自定义 Action 和任何未知 .github 路径保持全禁（fail-closed）。
    return ALL_LANES


def blocked_lanes(base, head, commit):
    blocked = set()
    for revision in (f"{base}...{head}", f"{base}..{commit}"):
        paths = git("diff", "--no-ext-diff", "--no-textconv", "--no-renames",
                    "--ignore-submodules=none", "--name-only", "-z", revision, "--")
        for path in paths.split(b"\0"):
            if not path:
                continue
            blocked.update(_github_path_lanes(path, base, commit))
            if blocked == ALL_LANES:
                return ALL_LANES
    return frozenset(blocked)


def changes_policy(base, head, commit, lane=None):
    # GitHub loads this verifier from base main. Workflow edits reuse a Studio
    # proof only when the jobs Studio replaces match base; orchestration and
    # non-Studio job changes still run on GitHub Ubuntu. Route trust, shared
    # actions not run by Studio and unknown .github/ paths stay hosted.
    blocked = blocked_lanes(base, head, commit)
    if lane is None:
        return blocked == ALL_LANES
    return lane not in ALL_LANES or lane in blocked


def owner_pr(pr, repo, head):
    def same_repo(source):
        return (source and source.get("id") == repo["id"]
                and source.get("full_name") == REPO)

    return (pr["user"]["id"] == repo["owner"]["id"]
            and pr["base"]["ref"] == "main" and pr["head"]["sha"] == head
            and same_repo(pr["head"]["repo"]) and same_repo(pr["base"]["repo"]))


def diagnostic(reason):
    # Only constant reason codes. stdout is the route protocol consumed by the workflow.
    if os.getenv("GITHUB_ACTIONS") == "true":
        print("Apple CI:", reason, file=sys.stderr)


def live_pr_matches(number, repo, base, head, commit):
    current = json.loads(output("gh", "api", "--hostname", "github.com", "--method", "GET",
                                f"/repos/{REPO}/pulls/{number}"))
    return (isinstance(current, dict) and current.get("number") == number
            and current.get("state") == "open" and current.get("merge_commit_sha") == commit
            and owner_pr(current, repo, head) and current["base"]["sha"] == base)


def pr_matches(event, repo, base, head, commit):
    pr = event["pull_request"]
    if not owner_pr(pr, repo, head) or pr["base"]["sha"] != base:
        diagnostic("pr-identity-mismatch")
        return False
    # The checkout and both parents must already match the Actions event.
    reported = pr.get("merge_commit_sha")
    if reported in (None, commit):
        return True
    # synchronize can carry the previous test merge. Only a fresh, exact match
    # from the fixed repository can reconcile it. Never follow event URLs.
    number = event.get("number")
    if (event.get("action") != "synchronize" or type(number) is not int or number <= 0
            or pr.get("number") != number or not isinstance(reported, str)
            or not SHA.fullmatch(reported) or reported in (base, head)):
        diagnostic("pr-merge-mismatch")
        return False
    try:
        matches = live_pr_matches(number, repo, base, head, commit)
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        diagnostic("pr-refresh-error")
        return False
    diagnostic("refreshed-pr-match" if matches else "pr-refresh-mismatch")
    return matches


def eligible(event, name, base, head, commit):
    repo = event["repository"]
    if (repo["full_name"] != REPO or os.getenv("GITHUB_REPOSITORY", REPO) != REPO
            or any(type(n) is not int or n <= 0 for n in (repo["id"], repo["owner"]["id"]))):
        diagnostic("repository-mismatch")
        return False
    if name == "pull_request":
        return pr_matches(event, repo, base, head, commit)
    if (name != "push" or event["ref"] != "refs/heads/main"
            or event["before"] != base or event["after"] != commit
            or any(event.get(flag) for flag in ("forced", "created", "deleted"))):
        diagnostic("push-mismatch")
        return False
    try:
        prs = api(commit, "pulls")
    except (OSError, subprocess.SubprocessError, ValueError):
        diagnostic("merged-pr-query-error")
        return False
    matched = any(pr.get("merged_at") and pr["state"] == "closed"
                  and pr["merge_commit_sha"] == commit and owner_pr(pr, repo, head) for pr in prs)
    if not matched:
        diagnostic("no-matching-merged-pr")
    return matched


def current_success(statuses, owner_id, lane, expected, now):
    wanted = context(lane)
    # GitHub returns newest first. A later failure or a foreign status invalidates
    # earlier successes. A missing context on the first page just costs a hosted run.
    for status in statuses:
        if status["context"].casefold() != wanted.casefold():
            continue
        created = datetime.strptime(status["created_at"], "%Y-%m-%dT%H:%M:%SZ")
        age = now - created.replace(tzinfo=timezone.utc)
        return (status["context"] == wanted and status["state"] == "success"
                and status["creator"]["id"] == owner_id and status["description"] == expected
                and timedelta(0) <= age <= timedelta(days=7))
    return False


def can_reuse(lane):
    name = os.getenv("GITHUB_EVENT_NAME")
    if lane not in LANES or name not in ("pull_request", "push"):
        diagnostic("unsupported-event-or-lane")
        return False
    with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as stream:
        event = json.load(stream)
    parents = git("rev-list", "--parents", "-n", "1", "HEAD").decode("ascii").split()
    if len(parents) != 3:
        diagnostic("not-two-parent-merge")
        return False
    commit, base, head = parents
    if commit != os.environ["GITHUB_SHA"] or not SHA.fullmatch(commit) or base == head:
        diagnostic("checkout-mismatch")
        return False
    tree = git("rev-parse", "--verify", "HEAD^{tree}").decode("ascii").strip()
    expected = description(base, head, tree, lane)
    if changes_policy(base, head, commit, lane):
        diagnostic("protected-path")
        return False
    if not eligible(event, name, base, head, commit):
        return False
    try:
        statuses = api(head, "statuses")
    except (OSError, subprocess.SubprocessError, ValueError):
        diagnostic("status-query-error")
        return False
    matched = current_success(statuses, event["repository"]["owner"]["id"],
                              lane, expected, datetime.now(timezone.utc))
    if not matched:
        diagnostic("no-matching-status")
    return matched


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--lane", help="ios, ios_ui, macos, darwin_go, full, tailcat or linux_go")
    mode.add_argument("--digest", nargs=4, metavar=("BASE", "HEAD", "TREE", "LANE"))
    args = parser.parse_args(argv)
    if args.digest:
        try:
            print(description(*args.digest))
        except ValueError:
            parser.error("expected three lowercase SHA-1 values and an Apple CI lane")
        return
    try:
        reuse = can_reuse(args.lane)
    except Exception:
        # Do not print event data, API output, local paths or exception text.
        diagnostic("verification-error")
        reuse = False
    print("route=studio" if reuse else "route=hosted")


if __name__ == "__main__":
    main()
