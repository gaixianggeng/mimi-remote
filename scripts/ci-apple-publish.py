"""Validate a fresh Apple trial and publish owner statuses from the trusted controller."""
import importlib.util
import json
import math
from pathlib import Path
import re
import subprocess
from datetime import datetime

_spec = importlib.util.spec_from_file_location("proof", Path(__file__).with_name("ci-apple-proof.py"))
proof = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(proof)

REPOSITORY = "/repos/" + proof.REPO
STAGES = {
    "ios": ("localization", "preflight", "core", "image"),
    "macos": ("mac",),
    "full": ("full",),
    "tailcat": ("tailcat",),
    "darwin_go": ("darwin",),
    "linux_go": ("linux",),
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def valid_sha(value):
    return isinstance(value, str) and proof.SHA.fullmatch(value) is not None


def validate_counts(name, bundles):
    count = {"core": 1, "image": 1, "full": 1}.get(name, 0)
    require(isinstance(bundles, list) and len(bundles) == count, "Unexpected XCTest bundle count")
    for result in bundles:
        require(isinstance(result, dict), "Malformed XCTest summary")
        stats = [result.get(k) for k in ("totalTestCount", "passedTests", "skippedTests", "failedTests")]
        require(all(type(n) is int and n >= 0 for n in stats), "Missing or invalid XCTest counts")
        total, passed, skipped, failed = stats
        require(passed > 0 and not failed and total == passed + skipped
                and result.get("result", "Passed") == "Passed", "Incomplete or failed XCTest results")
        if name == "image":
            require(total == passed == proof.IOS_UI_TEST_COUNT,
                    f"Expected all {proof.IOS_UI_TEST_COUNT} passing UI tests")


def validate(report, base, head, tree) -> list[str]:
    """Return only complete lanes. No subset of a failed trial can be published."""
    require(isinstance(report, dict), "Malformed Apple trial")
    merge = report.get("merge")
    require(all(valid_sha(s) for s in (base, head, tree, merge)) and len({base, head, merge}) == 3
            and (report.get("base"), report.get("head"), report.get("tree")) == (base, head, tree),
            "Trial identity mismatch")
    require(report.get("xcode") == "Xcode 27.3\nBuild version 27C47"
            and report.get("simulator_sdk") == "24C60" and report.get("runtime") == "26.2"
            and report.get("compatibility") is False, "Trial toolchain mismatch")
    require(report.get("complete") is True and report.get("passed") is True, "Incomplete or failed trial")
    required, stages = report.get("required"), report.get("stages")
    require(isinstance(required, list) and required and isinstance(stages, list), "Missing stages")
    # A full PR may still need a hosted snapshot renderer. Its Studio UI
    # result must never satisfy the ordinary ios lane, even on the same tree.
    groups = dict(STAGES)
    if "core" not in required:
        groups["ios"] = ("localization", "preflight", "image")
    elif "ios_build" in required:
        require("full" not in required, "Paired regressions cannot replace full tests")
        groups["ios"] = ("localization", "preflight", "ios_build", "core", "image")
    lanes = [lane for lane, names in groups.items() if any(n in required for n in names)]
    expected = [name for lane in lanes for name in groups[lane]]
    if "core" not in required:
        lanes = ["ios_ui" if lane == "ios" else lane for lane in lanes]
    require(required == expected and len(stages) == len(expected), "Invalid trial plan")
    for name, stage in zip(expected, stages):
        require(isinstance(stage, dict) and stage.get("name") == name, "Unexpected stage order")
        require(type(stage.get("exit")) is int and stage["exit"] == 0
                and stage.get("evidence_error", False) is False, "Missing or failed stage result")
        seconds = stage.get("seconds")
        require(type(seconds) in (float, int) and 0 <= seconds < math.inf, "Invalid stage duration")
        try:
            start = datetime.fromisoformat(stage["start"])
        except (KeyError, TypeError, ValueError):
            raise ValueError("Invalid stage timestamp") from None
        require(start.tzinfo is not None, "Missing stage timezone")
        validate_counts(name, stage.get("xctest"))
    return lanes


def api(path, **fields):
    method = "POST" if fields else "GET"
    args = [arg for key, value in fields.items() for arg in ("--raw-field", f"{key}={value}")]
    try:
        data = json.loads(proof.output("gh", "api", "--hostname", "github.com", "--method",
                                       method, path, *args))
    except (OSError, subprocess.SubprocessError, ValueError):
        raise ValueError("GitHub API request failed") from None
    require(isinstance(data, dict), "Unexpected GitHub response")
    return data


def check_remote(base, head, branch) -> int:
    """Recheck both remote refs and the active GitHub identity before any publication."""
    require(valid_sha(base) and valid_sha(head) and base != head, "Invalid candidate commits")
    require(isinstance(branch, str) and re.fullmatch(r"codex/(?:[a-zA-Z0-9_-][a-zA-Z0-9._-]*/)*"
                                                    r"[a-zA-Z0-9_-][a-zA-Z0-9._-]*", branch)
            and ".." not in branch and not branch.endswith(".")
            and not any(part.endswith(".lock") for part in branch.split("/")), "Invalid topic branch")
    repo, user = api(REPOSITORY), api("/user")
    owner = repo.get("owner")
    owner_id = user.get("id")
    require(repo.get("full_name") == proof.REPO and isinstance(owner, dict)
            and type(owner_id) is int and owner_id > 0 and owner.get("id") == owner_id
            and owner.get("login") == user.get("login") == proof.REPO.split("/")[0],
            "Expected the official repository owner")
    for ref, sha in (("main", base), (branch, head)):
        data = api(REPOSITORY + "/git/ref/heads/" + ref)
        obj = data.get("object")
        require(data.get("ref") == "refs/heads/" + ref and isinstance(obj, dict)
                and obj.get("type") == "commit" and obj.get("sha") == sha, "Remote branch moved")
    return owner_id


def publish(report, base, head, tree, branch, *, skip_lanes=frozenset()) -> list[str]:
    lanes = validate(report, base, head, tree)
    owner_id = check_remote(base, head, branch)
    for lane in lanes:
        if lane in skip_lanes:
            continue
        fields = {"state": "success", "context": proof.context(lane),
                  "description": proof.description(base, head, tree, lane)}
        status = api(REPOSITORY + "/statuses/" + head, **fields)
        creator = status.get("creator")
        require(isinstance(creator, dict) and creator.get("id") == owner_id
                and all(status.get(k) == v for k, v in fields.items()), "Unconfirmed GitHub status")
    return lanes
