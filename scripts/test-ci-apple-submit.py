#!/usr/bin/env python3
"""Offline tests for race-free Studio submit and hosted queue rescue."""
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
        fake = type("Proc", (), {"stdout": b"scripts/ci-apple-go.sh\0"})()
        with patch.object(submit.subprocess, "run", return_value=fake):
            self.assertEqual(submit._blocked_lanes_in(Path("."), BASE, HEAD, TREE), proof.ALL_LANES)

    def test_partial_published_proofs_stop_before_pushing_or_calling_controller(self):
        with tempfile.TemporaryDirectory() as tmp:
            main_dir = Path(tmp) / "main"
            topic_dir = Path(tmp) / "topic"
            main_dir.mkdir()
            topic_dir.mkdir()

            def fake_git(cwd, *args, check=True):
                if args == ("rev-parse", "--show-toplevel"):
                    return str(topic_dir)
                if args == ("symbolic-ref", "--short", "HEAD"):
                    return "main" if Path(cwd) == main_dir else "codex/gh-7-partial"
                if args == ("status", "--porcelain", "--untracked-files=all"):
                    return ""
                if args == ("rev-parse", "HEAD"):
                    return BASE if Path(cwd) == main_dir else HEAD
                if args == ("rev-parse", "refs/heads/codex/gh-7-partial"):
                    return HEAD
                if args in (("rev-parse", "refs/remotes/origin/main"), ("merge-base", BASE, HEAD)):
                    return BASE
                if args == ("merge-tree", "--write-tree", BASE, HEAD):
                    return TREE
                if args == ("config", "--local", "--get", "mimi.studioHost"):
                    return "studio-alias"
                return ""

            with patch.object(submit, "git", side_effect=fake_git), \
                    patch.object(submit, "find_worktree", return_value=main_dir), \
                    patch.object(submit, "remote_main", return_value=BASE), \
                    patch.object(submit, "scoped_lanes", return_value=(["ios", "linux_go"], [])), \
                    patch.object(submit, "owner_id", return_value=OWNER_ID), \
                    patch.object(submit, "missing_lanes", return_value=["linux_go"]), \
                    patch.object(submit, "open_pr_number", return_value=77), \
                    patch.object(submit, "run_controller") as ctrl:
                with self.assertRaisesRegex(RuntimeError, "部分 Studio 证明"):
                    submit.main([])
                ctrl.assert_not_called()

    def test_missing_lanes_detects_existing_valid_status(self):
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        statuses = [{
            "context": proof.context("ios"),
            "creator": {"id": OWNER_ID},
            "state": "success",
            "description": proof.description(BASE, HEAD, TREE, "ios"),
            "created_at": now,
        }]
        with patch.object(submit, "gh_api", return_value=statuses):
            self.assertEqual(submit.missing_lanes(OWNER_ID, BASE, HEAD, TREE, ["ios", "macos"]), ["macos"])
            self.assertEqual(submit.missing_lanes(OWNER_ID, BASE, HEAD, TREE, ["ios"]), [])

    def test_should_rescue_only_active_studio_delegable_hosted_jobs(self):
        run = {"id": 99, "status": "in_progress"}
        self.assertTrue(submit.should_rescue_run(run, [
            {"name": "iOS / ios-preflight", "status": "queued"},
        ]))
        self.assertTrue(submit.should_rescue_run(run, [
            {"name": "iOS Full Tests / Full MimiRemoteTests", "status": "in_progress"},
        ]))
        self.assertFalse(submit.should_rescue_run(run, [
            {"name": "iOS / ios-preflight", "status": "completed", "conclusion": "skipped"},
            {"name": "Repository safety / verify", "status": "in_progress"},
        ]))
        self.assertFalse(submit.should_rescue_run({"id": 99, "status": "completed"}, [
            {"name": "iOS / ios-preflight", "status": "queued"},
        ]))

    def test_rescue_hosted_runs_cancels_waits_and_reruns(self):
        calls = []

        def fake_api(path, method="GET"):
            calls.append((method, path))
            if path.startswith("actions/workflows/pr-gate.yml/runs"):
                return {"workflow_runs": [{"id": 501, "status": "queued"}]}
            if path == "actions/runs/501/jobs?filter=latest&per_page=100":
                return {"jobs": [{"name": "iOS Full Tests / Full MimiRemoteTests", "status": "queued"}]}
            if path == "actions/runs/501":
                return {"id": 501, "status": "completed"}
            return {}

        with patch.object(submit, "gh_api", side_effect=fake_api), patch.object(submit.time, "sleep"):
            rescued = submit.rescue_hosted_runs(HEAD, dry_run=False, poll_seconds=0, wait_limit=5)
        self.assertEqual(rescued, [501])
        self.assertIn(("POST", "actions/runs/501/cancel"), calls)
        self.assertIn(("POST", "actions/runs/501/rerun"), calls)

    def test_open_pr_uses_temp_pre_branch_then_fast_forwards_and_cleans_up(self):
        git_calls = []
        ctrl_calls = []

        with tempfile.TemporaryDirectory() as tmp:
            main_dir = Path(tmp) / "main"
            topic_dir = Path(tmp) / "topic"
            main_dir.mkdir()
            topic_dir.mkdir()

            def fake_git(cwd, *args, check=True):
                git_calls.append((Path(cwd).name, args))
                if args == ("rev-parse", "--show-toplevel"):
                    return str(topic_dir)
                if args == ("symbolic-ref", "--short", "HEAD"):
                    return "main" if Path(cwd) == main_dir else "codex/gh-7-fast"
                if args == ("status", "--porcelain", "--untracked-files=all"):
                    return ""
                if args == ("rev-parse", "HEAD"):
                    return BASE if Path(cwd) == main_dir else HEAD
                if args == ("rev-parse", "refs/heads/codex/gh-7-fast"):
                    return HEAD
                if args in (("rev-parse", "refs/remotes/origin/main"), ("merge-base", BASE, HEAD)):
                    return BASE
                if args == ("merge-tree", "--write-tree", BASE, HEAD):
                    return TREE
                if args == ("config", "--local", "--get", "mimi.studioHost"):
                    return "studio-alias"
                return ""

            def fake_ctrl(mdir, host, branch, head, flag):
                ctrl_calls.append((branch, head, flag))

            with patch.object(submit, "git", side_effect=fake_git), \
                    patch.object(submit, "find_worktree", return_value=main_dir), \
                    patch.object(submit, "remote_main", return_value=BASE), \
                    patch.object(submit, "scoped_lanes", return_value=(["ios"], [])), \
                    patch.object(submit, "owner_id", return_value=OWNER_ID), \
                    patch.object(submit, "missing_lanes", return_value=["ios"]), \
                    patch.object(submit, "open_pr_number", return_value=77), \
                    patch.object(submit, "run_controller", side_effect=fake_ctrl), \
                    patch.object(submit, "rescue_hosted_runs", return_value=[]) as rescue:
                rc = submit.main([])

        self.assertEqual(rc, 0)
        pre = submit.pre_branch_name(HEAD)
        self.assertEqual(ctrl_calls, [(pre, HEAD, "--plan"), (pre, HEAD, "--publish")])
        pushes = [args for _, args in git_calls if args and args[0] == "push"]
        self.assertEqual(pushes, [
            ("push", "--force", "origin", f"{HEAD}:refs/heads/{pre}"),
            ("push", "origin", f":refs/heads/{pre}"),
            ("push", "origin", f"{HEAD}:refs/heads/codex/gh-7-fast"),
        ])
        rescue.assert_called_once_with(HEAD, dry_run=False)


if __name__ == "__main__":
    unittest.main()
