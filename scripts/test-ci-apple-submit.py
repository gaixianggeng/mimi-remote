#!/usr/bin/env python3
"""Offline tests for Studio scope, proof checks and PR Gate rescue."""
from datetime import datetime, timezone
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("submit", Path(__file__).with_name("ci-apple-submit.py"))
submit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(submit)
proof = submit.proof
BASE, HEAD, TREE = (c * 40 for c in "abc")
OWNER_ID = 42
BRANCH = "codex/gh-7-demo"


class SubmitTests(unittest.TestCase):
    def test_parse_worktrees_and_branch_validation(self):
        porcelain = (
            "worktree /tmp/main\nHEAD " + BASE + "\nbranch refs/heads/main\n\n"
            "worktree /tmp/topic\nHEAD " + HEAD + "\nbranch refs/heads/codex/demo\n"
        )
        parsed = submit.parse_worktrees(porcelain)
        self.assertEqual(parsed, [(Path("/tmp/main"), "refs/heads/main"),
                                  (Path("/tmp/topic"), "refs/heads/codex/demo")])
        submit.validate_branch("codex/gh-1-demo")
        for bad in ("main", "feature/foo", "codex/a..b", "codex/foo.lock", ""):
            with self.assertRaises(RuntimeError):
                submit.validate_branch(bad)

    def test_scoped_lanes_respects_per_lane_github_blocks(self):
        scope_output = "go=true\ndarwin_go=false\nios=true\nios_full=true\ntailcat=false\nmacos=false\n"
        with patch.object(submit.subprocess, "check_output", return_value=scope_output), \
                patch.object(submit, "_blocked_lanes_in", return_value=frozenset({"full"})):
            eligible, deferred = submit.scoped_lanes(Path("."), BASE, HEAD, TREE)
        self.assertEqual(eligible, ["ios_ui", "linux_go"])
        self.assertEqual(deferred, ["full"])

    def test_launch_script_changes_defer_all_lanes_to_hosted(self):
        for script in submit.LAUNCH_SCRIPTS:
            fake = type("Proc", (), {"stdout": script + b"\0"})()
            with patch.object(submit.subprocess, "run", return_value=fake):
                self.assertEqual(submit._blocked_lanes_in(Path("."), BASE, HEAD, TREE), proof.ALL_LANES)

    def test_known_workflow_changes_are_eligible_while_route_action_and_unknown_defer(self):
        for output, expected in (
            (b".github/workflows/ios-ci.yml\0.github/workflows/pr-gate.yml\0.github/workflows/main-ci.yml\0",
             frozenset()),
            (b".github/workflows/apple-route.yml\0", proof.ALL_LANES),
            (b".github/actions/setup-ios-simulator/action.yml\0", frozenset({"ios", "ios_ui", "full"})),
            (b".github/workflows/new.yml\0", proof.ALL_LANES),
        ):
            fake = type("Proc", (), {"stdout": output})()
            with patch.object(submit.proof, "_workflow_jobs_changed", return_value=False), \
                    patch.object(submit.subprocess, "run", return_value=fake):
                self.assertEqual(submit._blocked_lanes_in(Path("."), BASE, HEAD, TREE), expected)

    def test_changed_covered_workflow_job_defers_its_lanes(self):
        for path, expected in (
            (b".github/workflows/ios-ci.yml\0", frozenset({"ios", "ios_ui"})),
            (b".github/workflows/macos-ci.yml\0", frozenset({"macos"})),
        ):
            fake = type("Proc", (), {"stdout": path})()
            with patch.object(submit.proof, "_workflow_jobs_changed", return_value=True), \
                    patch.object(submit.subprocess, "run", return_value=fake):
                self.assertEqual(submit._blocked_lanes_in(Path("."), BASE, HEAD, TREE), expected)

    def test_scoped_lanes_keeps_ios_eligible_for_workflow_changes(self):
        scope_output = "go=false\ndarwin_go=false\nios=true\nios_full=false\ntailcat=false\nmacos=false\n"
        fake = type("Proc", (), {"stdout": b".github/workflows/ios-ci.yml\0.github/workflows/main-ci.yml\0.github/workflows/pr-gate.yml\0"})()
        with patch.object(submit.proof, "_workflow_jobs_changed", return_value=False), \
                patch.object(submit.subprocess, "check_output", return_value=scope_output), \
                patch.object(submit.subprocess, "run", return_value=fake):
            eligible, deferred = submit.scoped_lanes(Path("."), BASE, HEAD, TREE)
        self.assertEqual(eligible, ["ios"])
        self.assertEqual(deferred, [])

    def test_missing_lanes_detects_existing_valid_status(self):
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        statuses = [{"context": proof.context("ios"), "creator": {"id": OWNER_ID}, "state": "success",
                     "description": proof.description(BASE, HEAD, TREE, "ios"), "created_at": now}]
        with patch.object(submit, "gh_api", return_value=statuses):
            self.assertEqual(submit.missing_lanes(OWNER_ID, BASE, HEAD, TREE, ["ios", "macos"]), ["macos"])
            self.assertEqual(submit.missing_lanes(OWNER_ID, BASE, HEAD, TREE, ["ios"]), [])

    def test_only_active_covered_jobs_trigger_rescue(self):
        run = {"status": "in_progress"}
        for name, lane in (("iOS / ios-preflight", "ios"), ("iOS Full Tests / Full MimiRemoteTests", "full"),
                           ("Tailcat desktop / native (macos-26)", "tailcat")):
            jobs = [{"name": name, "status": "queued"}]
            self.assertTrue(submit.should_rescue_run(run, jobs, [lane]))
            self.assertFalse(submit.should_rescue_run(run, jobs, ["linux_go"]))
            self.assertFalse(submit.should_rescue_run({"status": "completed"}, jobs, [lane]))
            self.assertFalse(submit.should_rescue_run(run, jobs + [{"conclusion": "failure"}], [lane]))
        for name in ("Go and release / verify", "Repository safety / verify", "Tailcat desktop / native (windows-latest)"):
            self.assertFalse(submit.should_rescue_run(run, [{"name": name, "status": "queued"}], proof.LANES))


class RescueTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.posts = []
        self.pr = {"number": 7, "state": "open", "user": {"id": OWNER_ID}, "base": {"sha": BASE, "ref": "main"},
                   "head": {"sha": HEAD, "ref": BRANCH, "repo": {"full_name": proof.REPO}}}
        self.run_info = {"event": "pull_request", "path": ".github/workflows/pr-gate.yml", "head_sha": HEAD,
                         "head_branch": BRANCH, "head_repository": {"full_name": proof.REPO}, "id": 501,
                         "pull_requests": [self.pr], "status": "in_progress", "run_attempt": 3}
        self.after = {"status": "completed", "conclusion": "cancelled"}
        self.missing = []

    def api(self, path, method="GET"):
        if method == "POST":
            self.posts.append(path.split("/")[-1])
        elif path.startswith("actions/workflows/pr-gate.yml/runs"):
            return {"workflow_runs": [self.run_info]}
        elif path == "actions/runs/501/attempts/3/jobs?per_page=100":
            return {"jobs": [{"name": "Darwin Go / test", "status": "queued"}]}
        elif path == "actions/runs/501":
            return dict(self.run_info, **self.after) if self.posts else self.run_info
        elif path == "pulls/7":
            return self.pr
        else:
            self.fail(path)

    def rescue(self, **kwargs):
        with patch.object(submit, "gh_api", side_effect=self.api), \
                patch.object(submit, "state_dir", return_value=self.root), \
                patch.object(submit.publisher, "check_remote", return_value=OWNER_ID), \
                patch.object(submit, "candidate_tree", return_value=TREE), \
                patch.object(submit, "missing_lanes", return_value=self.missing):
            return submit.rescue_hosted_runs(self.root, BRANCH, BASE, HEAD, TREE, ["darwin_go"], 7,
                                             wait_limit=0, **kwargs)

    def test_timeout_then_resume_without_recancelling(self):
        self.after = {"status": "in_progress"}
        with self.assertRaisesRegex(RuntimeError, "--rescue-only"):
            self.rescue()
        self.assertEqual(self.posts, ["cancel"])
        self.after = {"status": "completed", "conclusion": "cancelled"}
        self.assertEqual(self.rescue(), [501])
        self.assertEqual(self.posts, ["cancel", "rerun"])
        self.assertEqual(self.rescue(), [])

    def test_no_blind_rerun_when_attempt_changes_or_finishes_naturally(self):
        self.after["run_attempt"] = 4
        with self.assertRaisesRegex(RuntimeError, "尝试已变化"):
            self.rescue()
        self.after = {"status": "completed", "conclusion": "success"}
        self.assertEqual(self.rescue(), [])
        self.assertEqual(self.posts, ["cancel"])

    def test_no_cancel_with_wrong_ref_missing_proof_or_dry_run(self):
        self.assertEqual(self.rescue(dry_run=True), [501])
        self.missing = ["darwin_go"]
        with self.assertRaisesRegex(RuntimeError, "证明"):
            self.rescue()
        self.run_info["head_branch"] = "codex/other"
        self.assertEqual(self.rescue(), [])
        self.assertEqual(self.posts, [])


if __name__ == "__main__":
    unittest.main()
