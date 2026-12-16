#!/usr/bin/env python3
"""Resolve one Apple CI lane. Run this verifier from a trusted base with python3 -I."""
import argparse
import hashlib
import json
import os
import re
import subprocess
from datetime import datetime, timedelta, timezone

REPO = "gaixianggeng/mimi-remote"
LANES = ("ios", "macos", "darwin_go", "full")
SHA = re.compile(r"[0-9a-f]{40}")


def description(base, head, tree, lane):
    if lane not in LANES or not all(SHA.fullmatch(x) for x in (base, head, tree)):
        raise ValueError("invalid proof input")
    value = f"{REPO}|v1|{base}|{head}|{tree}|{lane}|27C47|26.2"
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


def changes_policy(base, head, commit, lane=None):
    # Check both the proposed delta and the actual merge, including removed paths.
    for revision in (f"{base}...{head}", f"{base}..{commit}"):
        paths = git("diff", "--no-ext-diff", "--no-textconv", "--no-renames",
                    "--ignore-submodules=none", "--name-only", "-z", revision, "--")
        for path in paths.lower().split(b"\0"):
            if lane == "full" and (
                path in (b"scripts/test-ios-full-suite.sh", b"scripts/ios-test-inventory.py")
                or path.startswith(b"ios/mimiremote/tests/mimiremotetests/__snapshots__/")
            ):
                # Baseline changes require the hosted renderer and its archived results.
                return True
            if (path in (b".github", b"scripts/ci-pr-scope.sh", b"scripts/check-pr-gate.sh",
                         b"scripts/ios-device-gui-handoff-macos.sh")
                    or path.startswith((b".github/", b"scripts/ci-apple", b"scripts/test-ci-apple", b"scripts/studio"))):
                return True
    return False


def owner_pr(pr, repo, head):
    def same_repo(source):
        return (source and source.get("id") == repo["id"]
                and source.get("full_name") == REPO)

    return (pr["user"]["id"] == repo["owner"]["id"]
            and pr["base"]["ref"] == "main" and pr["head"]["sha"] == head
            and same_repo(pr["head"]["repo"]) and same_repo(pr["base"]["repo"]))


def eligible(event, name, base, head, commit):
    repo = event["repository"]
    if (repo["full_name"] != REPO or os.getenv("GITHUB_REPOSITORY", REPO) != REPO
            or any(type(n) is not int or n <= 0 for n in (repo["id"], repo["owner"]["id"]))):
        return False
    if name == "pull_request":
        pr = event["pull_request"]
        # The event may predate creation of the test merge. GITHUB_SHA and both
        # parents were already checked against the actual checkout.
        return (owner_pr(pr, repo, head) and pr["base"]["sha"] == base
                and pr.get("merge_commit_sha") in (None, commit))
    if (name != "push" or event["ref"] != "refs/heads/main"
            or event["before"] != base or event["after"] != commit
            or any(event.get(flag) for flag in ("forced", "created", "deleted"))):
        return False
    return any(pr.get("merged_at") and pr["state"] == "closed"
               and pr["merge_commit_sha"] == commit and owner_pr(pr, repo, head)
               for pr in api(commit, "pulls"))


def current_success(statuses, owner_id, lane, expected, now):
    context = f"Studio Apple / {lane}"
    # GitHub returns newest first. A later failure or a foreign status invalidates
    # earlier successes. A missing context on the first page just costs a hosted run.
    for status in statuses:
        if status["context"].casefold() != context.casefold():
            continue
        created = datetime.strptime(status["created_at"], "%Y-%m-%dT%H:%M:%SZ")
        age = now - created.replace(tzinfo=timezone.utc)
        return (status["context"] == context and status["state"] == "success"
                and status["creator"]["id"] == owner_id and status["description"] == expected
                and timedelta(0) <= age <= timedelta(days=7))
    return False


def can_reuse(lane):
    name = os.getenv("GITHUB_EVENT_NAME")
    if lane not in LANES or name not in ("pull_request", "push"):
        return False
    with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as stream:
        event = json.load(stream)
    commit, base, head = git("rev-list", "--parents", "-n", "1", "HEAD").decode("ascii").split()
    if commit != os.environ["GITHUB_SHA"] or not SHA.fullmatch(commit) or base == head:
        return False
    tree = git("rev-parse", "--verify", "HEAD^{tree}").decode("ascii").strip()
    expected = description(base, head, tree, lane)
    if changes_policy(base, head, commit, lane) or not eligible(event, name, base, head, commit):
        return False
    return current_success(api(head, "statuses"), event["repository"]["owner"]["id"],
                           lane, expected, datetime.now(timezone.utc))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--lane", help="ios, macos, darwin_go or full")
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
        # Treat all unavailable or malformed evidence as a cache miss. Do not
        # print event data, API output, local paths or exception text in public CI.
        reuse = False
    print("route=studio" if reuse else "route=hosted")


if __name__ == "__main__":
    main()
