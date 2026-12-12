#!/usr/bin/env python3
"""只用本地响应验证连接恢复、写入回查和过期结果拒绝。"""
import contextlib
import importlib.util
import io
from pathlib import Path
import subprocess
import unittest
from unittest.mock import call, patch

spec = importlib.util.spec_from_file_location("pr_ci", Path(__file__).with_name("pr-ci.py"))
ci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ci)
SHA = "a" * 40
PR = dict(head={"sha": SHA}, base={"repo": {"full_name": ci.REPO}, "ref": "main"}, state="open")
RUN = dict(id=30, path=".github/workflows/pr-gate.yml", event="pull_request", head_sha=SHA,
           pull_requests=[{"number": 8, "head": PR["head"]}], run_attempt=2,
           status="completed", conclusion="success", created_at="2026-01-01T00:00:00Z")
GATE = dict(id=100, name="PR Gate", conclusion="success", completed_at="2026-01-01T00:15:00Z")


LIST = {"workflow_runs": [RUN]}
QUERY = f"actions/workflows/pr-gate.yml/runs?event=pull_request&head_sha={SHA}"


class RecoveryTests(unittest.TestCase):
    def invoke(self, argv, replies):
        with patch("sys.argv", ["pr-ci.py", *argv, "--head", SHA]), \
                patch.object(ci, "api", side_effect=replies) as get, \
                patch.object(ci.time, "sleep") as sleep, contextlib.redirect_stdout(io.StringIO()):
            ci.main()
        return get, sleep

    def test_recovers_original_run_and_verifies_attempt(self):
        get, sleep = self.invoke(["watch", "8"], [
            PR, {"workflow_runs": [RUN, dict(RUN, id=31, pull_requests=[])]},
            dict(RUN, status="in_progress"), PR, subprocess.TimeoutExpired("gh", 25),
            RUN, {"jobs": [GATE]}, LIST, PR,
        ])
        self.assertEqual(get.call_args_list[2:], [
            call("actions/runs/30", 25), call("pulls/8", 25), call("actions/runs/30", 25),
            call("actions/runs/30", 25), call("actions/runs/30/attempts/2/jobs?per_page=100", 25),
            call(QUERY, 25), call("pulls/8", 25),
        ])
        self.assertEqual(sleep.call_args_list, [call(60), call(2)])

    def test_rechecks_when_a_new_attempt_starts_during_final_read(self):
        next_run = dict(RUN, run_attempt=3)
        get, _ = self.invoke(["watch", "8", "--run-id", "30"], [
            PR, RUN, {"jobs": [GATE]}, {"workflow_runs": [dict(next_run, status="queued")]},
            PR, next_run, {"jobs": [GATE]}, {"workflow_runs": [next_run]}, PR,
        ])
        self.assertIn(call("actions/runs/30/attempts/3/jobs?per_page=100", 25), get.call_args_list)

    def test_rejects_stale_and_missing_results(self):
        for replies in (
            [PR, dict(RUN, id=55)],
            [PR, RUN, {"jobs": [GATE]}, {"workflow_runs": [RUN, dict(RUN, id=31, status="queued")]}],
            [PR, RUN, {"jobs": [GATE]}, {"workflow_runs": [dict(RUN, conclusion="failure")]}, PR],
            [PR, RUN, {"jobs": [GATE]}, LIST, dict(PR, state="closed")],
            [PR, RUN, {"jobs": [dict(GATE, completed_at=None)]}, LIST, PR],
            [PR, dict(RUN, head_sha="b" * 40)], [PR, dict(RUN, event="workflow_dispatch")],
            [PR, dict(RUN, pull_requests=[])], [PR, dict(RUN, path="other.yml")],
            [PR, RUN, {"jobs": []}, LIST, PR], [PR, RUN, {"jobs": [GATE, GATE]}, LIST, PR],
            [PR, RUN, {"jobs": [dict(GATE, conclusion="skipped")]}, LIST, PR],
            [PR, dict(RUN, conclusion="cancelled"), {"jobs": [GATE]}, LIST, PR],
            [PR, RUN, {"jobs": [GATE]}, LIST, dict(PR, head={"sha": "b" * 40})],
        ):
            with self.subTest(replies=replies), self.assertRaises(ci.Mismatch):
                self.invoke(["watch", "8", "--run-id", "30"], replies)

    def test_only_reads_after_lost_push_or_merge_response(self):
        pushed = dict(ref="refs/heads/codex/demo", object={"sha": SHA})
        get, _ = self.invoke(["confirm-push", "codex/demo"], [pushed])
        get.assert_called_once_with("git/ref/heads/codex/demo", 25)
        with self.assertRaises(ci.Mismatch):
            self.invoke(["confirm-push", "codex/demo"], [dict(pushed, object={"sha": "b" * 40})])
        merged = dict(PR, state="closed", merged=True, merged_at="now")
        get, _ = self.invoke(["confirm-merge", "8"], [merged])
        get.assert_called_once_with("pulls/8", 25)
        for pr in (dict(merged, merged=False), dict(merged, head={"sha": "c" * 40})):
            with self.assertRaises(ci.Mismatch):
                self.invoke(["confirm-merge", "8"], [pr])

    def test_limits_backoff_and_timeout(self):
        with self.assertRaises(TimeoutError):
            self.invoke(["watch", "8"], [subprocess.CalledProcessError(1, "gh")] * 6)
        with self.assertRaises(TimeoutError):
            self.invoke(["watch", "8", "--timeout", "0"], [])


if __name__ == "__main__":
    unittest.main()
