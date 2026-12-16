#!/usr/bin/env python3
"""Offline tests. No repository, credentials, command execution or network required."""
import importlib.util
import io
import json
import subprocess
import unittest
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import mock_open, patch

spec = importlib.util.spec_from_file_location("proof", Path(__file__).with_name("ci-apple-proof.py"))
proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proof)

BASE, HEAD, TREE, MERGE = (s * 40 for s in "abcd")
OWNER = 12345
REPO = {"full_name": "gaixianggeng/mimi-remote", "id": 98765, "owner": {"id": OWNER}}
DIGEST = "v1 897e811d2b74cd52396b18098398ece7492782678a25c78b7ded64762ecf9ae4"


class AppleProofTests(unittest.TestCase):
    def setUp(self):
        self.pr = {
            "user": {"id": OWNER}, "merge_commit_sha": MERGE, "state": "open",
            "base": {"repo": REPO, "ref": "main", "sha": BASE},
            "head": {"repo": REPO, "sha": HEAD},
        }
        self.event = {"repository": REPO, "pull_request": self.pr}
        self.env = {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_EVENT_PATH": "fake.json",
                    "GITHUB_SHA": MERGE, "GITHUB_REPOSITORY": proof.REPO}
        self.parents = [MERGE, BASE, HEAD]
        self.tree = TREE
        self.deltas = {}
        self.prs = []
        self.now = datetime.now(timezone.utc).replace(microsecond=0)
        self.status = {"context": "Studio Apple / ios", "creator": {"id": OWNER},
                       "state": "success", "description": DIGEST,
                       "created_at": self.now.strftime("%Y-%m-%dT%H:%M:%SZ")}
        self.statuses = [self.status]
        self.commands = []

    def fake_command(self, args, **kwargs):
        self.commands.append(args)
        if args[0] == "git":
            if "rev-list" in args:
                return " ".join(self.parents).encode()
            if "rev-parse" in args and args[-1] == "HEAD^{tree}":
                return self.tree.encode()
            if "diff" in args and "--no-renames" in args and "-z" in args:
                return self.deltas.get(args[-2], b"ios/work.swift\0")
        if args[:6] == ("gh", "api", "--hostname", "github.com", "--method", "GET"):
            prefix = f"/repos/{proof.REPO}/commits/"
            if args[6] == prefix + HEAD + "/statuses?per_page=100":
                return json.dumps(self.statuses).encode()
            if args[6] == prefix + MERGE + "/pulls?per_page=100":
                return json.dumps(self.prs).encode()
        raise AssertionError("unexpected command")

    def expect(self, route="hosted", lane="ios", error=None):
        out, err = io.StringIO(), io.StringIO()
        with patch.dict(proof.os.environ, self.env, clear=True), \
                patch("builtins.open", mock_open(read_data=json.dumps(self.event))), \
                patch.object(proof.subprocess, "check_output", side_effect=error or self.fake_command), \
                redirect_stdout(out), redirect_stderr(err):
            proof.main(["--lane", lane])
        self.assertEqual(out.getvalue(), f"route={route}\n")
        self.assertEqual(err.getvalue(), "")

    def push(self):
        self.env["GITHUB_EVENT_NAME"] = "push"
        self.event = {"repository": REPO, "ref": "refs/heads/main", "before": BASE, "after": MERGE}
        self.prs = [dict(self.pr, state="closed", merged_at="2026-12-17T00:00:00Z")]

    def test_digest_cli_uses_exact_wire_encoding(self):
        out = io.StringIO()
        with redirect_stdout(out), patch.object(proof, "output") as command:
            proof.main(["--digest", BASE, HEAD, TREE, "ios"])
        self.assertEqual(out.getvalue(), DIGEST + "\n")
        command.assert_not_called()
        for bad in [(BASE.upper(), HEAD, TREE, "ios"), (BASE, HEAD, TREE, "windows")]:
            with self.assertRaises(ValueError):
                proof.description(*bad)

    def test_positive_pr_and_each_lane(self):
        for lane in ("ios", "darwin_go", "macos", "full"):
            self.status["context"] = "Studio Apple / " + lane
            self.status["description"] = proof.description(BASE, HEAD, TREE, lane)
            self.expect("studio", lane)
        self.assertFalse(any("pulls?" in cmd[-1] for cmd in self.commands))

    def test_only_exact_latest_success(self):
        self.statuses = [{"context": "other"}, self.status]
        self.expect("studio")
        for change in ({"state": "failure"}, {"state": "pending"}, {"state": "error"},
                       {"creator": {"id": OWNER + 1}}, {"creator": None},
                       {"description": DIGEST.upper()}, {"description": DIGEST + " "},
                       {"description": proof.description(BASE, HEAD, TREE, "macos")},
                       {"description": proof.description(HEAD, BASE, TREE, "ios")},
                       {"context": "studio apple / IOS"}, {"created_at": "not-a-time"}):
            with self.subTest(change=change):
                self.statuses = [dict(self.status, **change), self.status]
                self.expect()
        for invalid in ([], {}, [None], [{"context": "other"}]):
            self.statuses = invalid
            self.expect()

    def test_timestamp_bounds(self):
        for offset, allowed in ((0, True), (-604800, True), (-604801, False), (1, False)):
            self.status["created_at"] = (self.now + timedelta(seconds=offset)).strftime("%Y-%m-%dT%H:%M:%SZ")
            self.assertEqual(proof.current_success(self.statuses, OWNER, "ios", DIGEST, self.now), allowed)

    def test_pr_identity_and_destination(self):
        for change in ({"user": {"id": OWNER + 1}}, {"merge_commit_sha": BASE},
                       {"base": dict(self.pr["base"], ref="release")},
                       {"base": dict(self.pr["base"], sha=HEAD)},
                       {"head": dict(self.pr["head"], sha=BASE)},
                       {"head": dict(self.pr["head"], repo=dict(REPO, id=1))},
                       {"head": dict(self.pr["head"], repo=dict(REPO, full_name="other/fork"))}):
            self.event["pull_request"] = dict(self.pr, **change)
            self.expect()
        self.event["pull_request"] = self.pr
        self.env["GITHUB_REPOSITORY"] = "other/repo"
        self.expect()

    def test_pending_merge_metadata_requires_verified_checkout(self):
        self.pr["merge_commit_sha"] = None
        self.expect("studio")
        self.parents = [MERGE, BASE, TREE]
        self.expect()

    def test_snapshot_baselines_and_full_harness_need_hosted_full_only(self):
        self.statuses.append(dict(self.status, context="Studio Apple / full",
                                  description=proof.description(BASE, HEAD, TREE, "full")))
        for revision in (f"{BASE}...{HEAD}", f"{BASE}..{MERGE}"):
            for path in (b"ios/MimiRemote/Tests/MimiRemoteTests/__Snapshots__/UI/home.png",
                         b"scripts/ios-test-inventory.py", b"scripts/test-ios-full-suite.sh"):
                self.deltas = {revision: path + b"\0"}
                self.expect(lane="full")
                self.expect("studio", "ios")

    def test_non_merge_reversed_parents_and_tree_mismatch(self):
        for parents in ([MERGE, BASE], [MERGE, BASE, HEAD, TREE], [MERGE, HEAD, BASE], [TREE, BASE, HEAD]):
            self.parents = parents
            self.expect()
        self.parents = [MERGE, BASE, HEAD]
        self.tree = BASE
        self.expect()

    def test_protected_paths_in_either_delta(self):
        for revision in (f"{BASE}...{HEAD}", f"{BASE}..{MERGE}"):
            for path in (b".github/workflows/ios.yml", b"scripts/ci-apple-proof.py",
                         b"scripts/studio-run", b"scripts/ci-pr-scope.sh", b"scripts/check-pr-gate.sh",
                         b"scripts/ios-device-gui-handoff-macos.sh", b"scripts/test-ci-apple-trial.py", b".GITHUB/action"):
                self.deltas = {revision: b"other\nfile\0" + path + b"\0"}
                self.expect()
        self.assertFalse(any(cmd[0] == "gh" for cmd in self.commands))

    def test_merged_push_and_unrelated_pr(self):
        self.push()
        self.expect("studio")
        merged = self.prs[0]
        for change in ({"user": {"id": OWNER + 1}}, {"merged_at": None}, {"state": "open"},
                       {"merge_commit_sha": HEAD}, {"head": dict(merged["head"], sha=TREE)},
                       {"base": dict(merged["base"], ref="release")}):
            self.prs = [dict(merged, **change)]
            self.expect()
        self.prs = []
        self.expect()

    def test_push_must_match_single_main_merge(self):
        self.push()
        event = self.event
        for change in ({"ref": "refs/heads/topic"}, {"before": HEAD}, {"after": HEAD}, {"forced": True}):
            self.event = dict(event, **change)
            self.expect()

    def test_manual_release_or_unknown_lane_never_query(self):
        self.expect(lane="windows")
        for name in ("workflow_dispatch", "schedule", "pull_request_target", "workflow_call"):
            self.env["GITHUB_EVENT_NAME"] = name
            self.expect()
        self.assertFalse(self.commands)

    def test_errors_do_not_reveal_diagnostics(self):
        self.expect(error=OSError("private diagnostic"))
        self.expect(error=subprocess.TimeoutExpired("private diagnostic", 1))
        with patch.object(proof, "api", side_effect=ValueError("private diagnostic")):
            self.expect()


if __name__ == "__main__":
    unittest.main()
