"""On a main push, run each applicable workflow unless its PR check already passed."""
from datetime import datetime, timedelta, timezone
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import time

spec = importlib.util.spec_from_file_location("proof", Path(__file__).with_name("ci-apple-proof.py"))
proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proof)

# These are the workflows that previously listened for main pushes. Darwin Go,
# conditional full and desktop Tailcat checks are PR-only. The separate full-history safety scan is never deduplicated.
WORKFLOWS = {
    "protocol": ("codex-protocol", "Codex protocol", ["check"]),
    "docs": ("docs-ci", "Docs and static policy", ["verify"]),
    "windows": ("windows-ci", "Windows App", ["Agent host"]),
    "rust": ("claude-bridge-ci", "Rust bridge", [
        "verify (ubuntu-latest)", "verify (windows-latest)", "sdk-adapter", "sdk-adapter-windows",
    ]),
    "go": ("go-ci", "Go and release", ["go-route / verify", "verify", "verify-windows"]),
    "ios": ("ios-ci", "iOS", ["apple-route / verify", "apple-verdict", "iOS static checks", "Tailcat integration (Linux)"]),
    "macos": ("macos-ci", "Mac App", ["apple-route / verify", "apple-verdict"]),
}
APPLE_TESTS = {
    "ios": ["conversation-regressions", "ios-preflight", "Image recovery UI regressions"],
    "macos": ["build-and-test"],
}
GO_STEPS = {
    "verify": (["Check packaging sources", "Check harness native contract", "Check GoReleaser config"],
               ["Setup Go", "Check Mimi protocol contract", "Check formatting", "Check module files",
                "Vet", "Test", "Build release and portable Linux binaries"]),
    "verify-windows": (["Setup Go", "Vet", "Test", "Check Windows packaging policy"],
                       ["Check formatting", "Tidy Go module", "Check module files",
                        "Build Windows agentd", "Build Windows tray"]),
}


class QueryError(ValueError):
    pass


def api(path):
    # Fixed host and repository. Never log a response, URL or exception text.
    kind = path.split("?")[0].split("/")[-1]
    if kind not in ("pulls", "runs", "jobs", "statuses"):
        kind = "merge"
    for delay in (0, 1, 3):
        if delay:
            print(f"Main CI · retry {kind} · {reason}")
            time.sleep(delay)
        try:
            raw = subprocess.check_output(
                ["gh", "api", "--hostname", "github.com", "--method", "GET",
                 f"/repos/{proof.REPO}/{path}"],
                stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=6)
            data = json.loads(raw)
        except (OSError, subprocess.SubprocessError, ValueError):
            reason = "query-error"
            continue
        if data and (kind != "runs" or data.get("workflow_runs")) and (kind != "jobs" or data.get("jobs")):
            return data
        reason = "empty-response"
    raise QueryError(f"{kind}-{reason}")


def require(condition):
    if not condition:
        raise ValueError("no matching evidence")


def evidence(repo, commit, base, head, tree):
    matches = [pr for pr in api(f"commits/{commit}/pulls")
           if pr["state"] == "closed" and pr["merged_at"] and pr["merge_commit_sha"] == commit
           and pr["head"]["ref"].startswith("codex/") and proof.owner_pr(pr, repo, head)]
    if len(matches) != 1:
        raise QueryError("merged-pr-mismatch")
    pr, = matches
    number = pr["number"]
    require(type(number) is int and number > 0)
    # A later failed, cancelled or pending run must supersede an older success.
    runs = api(f"actions/workflows/pr-gate.yml/runs?event=pull_request&head_sha={head}&per_page=1")
    run, = runs["workflow_runs"]
    require(run["event"] == "pull_request" and run["path"] == ".github/workflows/pr-gate.yml"
            and run["head_sha"] == head and run["head_branch"] == pr["head"]["ref"]
            and run["status"] == "completed" and run["conclusion"] == "success"
            and run["repository"]["id"] == run["head_repository"]["id"] == repo["id"])
    completed = datetime.strptime(run["updated_at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    require(timedelta(0) <= datetime.now(timezone.utc) - completed <= timedelta(days=7))

    # GitHub retains the synthetic merge SHA in referenced_workflows even
    # after deleting refs/pull/N/merge. Never infer its tree from the PR head.
    refs = run["referenced_workflows"]
    tested, = {item["sha"] for item in refs}
    require(proof.SHA.fullmatch(tested) and all(item["ref"] == f"refs/pull/{number}/merge" for item in refs))
    merge = api(f"git/commits/{tested}")
    require(merge["sha"] == tested and merge["tree"]["sha"] == tree
            and [p["sha"] for p in merge["parents"]] == [base, head])
    paths = {item["path"] for item in refs}
    workflows = {key for key, (file, _, _) in WORKFLOWS.items()
                 if f"{proof.REPO}/.github/workflows/{file}.yml@{tested}" in paths}

    if f"{proof.REPO}/.github/workflows/ios-full-tests.yml@{tested}" in paths:
        workflows.add("ios_full")

    run_id = run["id"]
    require(type(run_id) is int and run_id > 0)
    response = api(f"actions/runs/{run_id}/jobs?filter=latest&per_page=100")
    jobs = {job["name"]: job for job in response["jobs"]}
    require(len(jobs) == len(response["jobs"]) == response["total_count"])
    require(all(job["run_id"] == run_id and job["head_sha"] == head
                and job["run_attempt"] == run["run_attempt"] and job["status"] == "completed"
                for job in jobs.values()))
    require(all(jobs[name]["conclusion"] == "success" for name in
                ("Detect change scope", "PR Gate", "Repository safety / verify")))
    return workflows, jobs, run_id


def verified(key, jobs, studio, projected=False, tailcat_integration=True):
    _, prefix, required = WORKFLOWS[key]

    def result(job):
        return jobs.get(f"{prefix} / {job}", {}).get("conclusion")

    if key == "ios":
        expected_tailcat = "success" if tailcat_integration else "skipped"
        if result("Tailcat integration (Linux)") != expected_tailcat:
            return False
        required = [job for job in required if job != "Tailcat integration (Linux)"]
    if not all(result(job) == "success" for job in required):
        return False
    if key == "ios" and projected:
        full = "iOS Full Tests / "
        if not all(jobs.get(full + step, {}).get("conclusion") == "success"
                   for step in ("apple-route / verify", "apple-verdict")):
            return False
        suite = jobs.get(full + "Full MimiRemoteTests", {}).get("conclusion")
        if suite != "success" and not (suite == "skipped" and studio("full")):
            return False
        if result("conversation-regressions") != "skipped":
            return False
        states = {result(job) for job in ("ios-preflight", "Image recovery UI regressions")}
        return states == {"success"} or (states == {"skipped"} and studio("ios_ui"))
    if key in APPLE_TESTS:
        states = {result(job) for job in APPLE_TESTS[key]}
        return states == {"success"} or (states == {"skipped"} and studio(key))
    if key == "go":
        states = set()
        for job, (native, delegated) in GO_STEPS.items():
            steps = jobs[f"{prefix} / {job}"]["steps"]
            results = {s["name"]: s["conclusion"] for s in steps}
            if len(results) != len(steps) or any(results.get(s) != "success" for s in native):
                return False
            states.update(results.get(s) for s in delegated)
        return states == {"success"} or (states == {"skipped"} and studio("linux_go"))
    return True


def reuse(event, commit, base, head, tree, required, projected, tailcat_integration=True):
    repo = event["repository"]
    require(repo["full_name"] == proof.REPO and event["ref"] == "refs/heads/main"
            and event["before"] == base and event["after"] == commit and base != head
            and not any(event.get(flag) for flag in ("forced", "created", "deleted")))
    workflows, jobs, run_id = evidence(repo, commit, base, head, tree)
    statuses = None

    def studio(lane):
        nonlocal statuses
        if proof.changes_policy(base, head, commit, lane):
            return False
        if statuses is None:
            statuses = api(f"commits/{head}/statuses?per_page=100")
        expected = proof.description(base, head, tree, lane)
        return proof.current_success(statuses, repo["owner"]["id"], lane, expected, datetime.now(timezone.utc))

    if projected and "ios_full" not in workflows:
        workflows.discard("ios")
    return {k for k in required & workflows if verified(k, jobs, studio, projected, tailcat_integration)}, run_id


def plan(event, commit):
    actual, tree, *parents = proof.git("show", "-s", "--format=%H %T %P", "HEAD").decode().split()
    require(actual == commit == event["after"] and proof.SHA.fullmatch(commit))
    base = event["before"]
    if (not proof.SHA.fullmatch(base) or event.get("forced") or event.get("created")
            or subprocess.run(["git", "merge-base", "--is-ancestor", base, commit],
                              stderr=subprocess.DEVNULL).returncode):
        return set(WORKFLOWS), set(), "full fallback", True
    scope = subprocess.check_output(["bash", "scripts/ci-pr-scope.sh", "--base", base, "--head", commit],
                                    text=True).splitlines()
    scopes = dict(line.split("=") for line in scope)
    # 范围缺失或异常时 fail closed，Main CI 仍按需要运行 Tailcat 集成测试。
    tailcat_integration = scopes.get("tailcat_integration") != "false"
    required = {k for k in WORKFLOWS if scopes.get(k) != "false"}
    if len(parents) == 2 and parents[0] == base:
        try:
            reused, run_id = reuse(event, commit, *parents, tree, required,
                                    scopes.get("ios_full") == "true", tailcat_integration)
            return required, reused, f"PR Gate run {run_id}", tailcat_integration
        except QueryError as error:
            return required, set(), str(error), tailcat_integration
        except (OSError, subprocess.SubprocessError, ValueError, TypeError, KeyError, AttributeError):
            # No API response, malformed data or mismatched evidence: test normally.
            return required, set(), "PR evidence mismatch", tailcat_integration
    return required, set(), "not a single merge", tailcat_integration


def main():
    require(os.environ["GITHUB_EVENT_NAME"] == "push" and os.environ["GITHUB_REF"] == "refs/heads/main")
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    required, reused, reason, tailcat_integration = plan(event, os.environ["GITHUB_SHA"])
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        for key in WORKFLOWS:
            print(f"{key}={str(key in required - reused).lower()}", file=output)
        print(f"tailcat_integration={str(tailcat_integration).lower()}", file=output)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
        print(f"## Main CI · {reason}", file=summary)
        for key in WORKFLOWS:
            state = "reused" if key in reused else "run" if key in required else "out of scope"
            print(f"- {key} · {state}", file=summary)
            print(f"{key} · {state}")


if __name__ == "__main__":
    main()
