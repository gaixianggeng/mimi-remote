"""离线验证排队判断。模拟 gh 返回值，不触发网络、重跑或发布。"""
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timezone
from io import StringIO
import json
from pathlib import Path
import runpy
import subprocess
import sys
import unittest
from unittest.mock import patch

ci = runpy.run_path(str(Path(__file__).with_name("ci-queue.py")))
HEAD = "a" * 40
REPO = "gaixianggeng/mimi-remote"
RUN = dict(id=7, head_sha=HEAD, run_attempt=2, repository={"full_name": REPO},
           path=".github/workflows/pr-gate.yml", event="pull_request", status="in_progress")
FAILED = dict(RUN, status="completed", conclusion="failure")
OK = dict(RUN, status="completed", conclusion="success")
MISSED = [{"annotation_level": "failure", "message": "The job was not acquired by Runner of type hosted "
           "even after multiple attempts"}]


def job(number=1, **changes):
    value = dict(id=number, run_id=7, run_attempt=2, head_sha=HEAD, labels=["macos-26"],
                 name="iOS / conversation-regressions", runner_id=0, runner_name="", steps=[],
                 created_at="2026-12-17T17:26:05Z", started_at="2026-12-17T17:26:05Z",
                 completed_at="2026-12-17T17:41:07Z", status="completed", conclusion="cancelled",
                 check_run_url=f"https://api.github.com/repos/{REPO}/check-runs/{number}")
    return {**value, **changes}


def page(*jobs):
    return {"total_count": len(jobs), "jobs": list(jobs)}


class QueueWatch(unittest.TestCase):
    def invoke(self, *responses, resume=None):
        calls = []
        args = ["ci-queue.py", "7", "--head", HEAD]
        if resume is not None:
            args.extend(["--after-warning", str(resume)])
        source = iter(responses)

        def query(command, **options):
            self.assertEqual(command[:-1], ["gh", "api", "--hostname", "github.com", "--method", "GET"])
            self.assertTrue(command[-1].startswith(f"/repos/{REPO}/"))
            self.assertEqual(options["stderr"], subprocess.DEVNULL)
            calls.append(command[-1])
            result = next(source)
            if isinstance(result, Exception):
                raise result
            return json.dumps(result).encode()

        output = StringIO()
        with patch.object(sys, "argv", args), patch.object(subprocess, "check_output", side_effect=query), \
                patch("time.sleep") as sleep, redirect_stdout(output), redirect_stderr(output):
            code = ci["main"]()
        self.assertNotIn("private", output.getvalue())
        return code, output.getvalue(), calls, sleep.call_count

    def test_first_timeout_stops_before_run_finishes(self):
        code, text, calls, sleeps = self.invoke(RUN, page(job(), job(2, name="private")), MISSED, MISSED)
        self.assertEqual((code, sleeps), (3, 0))
        self.assertIn("attempts/2/jobs", calls[1])
        self.assertIn("check-runs/1/annotations", calls[2])
        self.assertIn("Studio", text)
        self.assertEqual(text.count("15 分 02 秒"), 2)
        self.assertNotIn("30 分", text)

    def test_nightly_uses_receipt(self):
        run = dict(FAILED, path=".github/workflows/nightly.yml", event="workflow_dispatch")
        code, text, _, _ = self.invoke(run, page(job()), MISSED)
        self.assertEqual(code, 3)
        self.assertIn("上传回执", text)

    def test_warning_is_not_acquisition_failure(self):
        queued = job(status="queued", conclusion=None, completed_at=None)
        now = datetime(2026, 12, 17, 17, 31, 4, tzinfo=timezone.utc)
        self.assertFalse(ci["inspect_jobs"]([queued], now)[1])
        self.assertTrue(ci["inspect_jobs"]([queued], now.replace(second=5))[1])
        queued["created_at"] = "2000-01-01T00:00:00Z"
        code, text, _, _ = self.invoke(RUN, page(queued))
        self.assertEqual(code, 4)
        self.assertIn("--after-warning 2", text)
        code, _, _, sleeps = self.invoke(RUN, page(queued), FAILED, page(job()), MISSED, resume=2)
        self.assertEqual((code, sleeps), (3, 1))

    def test_started_or_skipped_jobs_do_not_trigger(self):
        for changes in (dict(steps=[{"status": "completed"}], conclusion="timed_out"),
                        dict(runner_id=5), dict(runner_name="private"), dict(labels=["self-hosted"])):
            code, _, calls, _ = self.invoke(FAILED, page(job(**changes)))
            self.assertEqual((code, len(calls)), (1, 2))
        self.assertEqual(self.invoke(OK, page(job(conclusion="skipped")))[0], 0)

    def test_cancelled_or_notice_alone_does_not_trigger(self):
        for annotations in ([], [{"annotation_level": "notice", "message": "Due to capacity constraints"}],
                            [{"annotation_level": "failure", "message": "Cancelled by private"}]):
            self.assertEqual(self.invoke(FAILED, page(job()), annotations)[0], 1)

    def test_attempt_change_or_unexpected_source_stops(self):
        for changes in (dict(id=9), dict(head_sha="b" * 40), dict(repository={"full_name": "private"})):
            self.assertEqual(self.invoke(dict(RUN, **changes))[0], 2)
        self.assertEqual(self.invoke(RUN, resume=1)[0], 2)
        self.assertEqual(self.invoke(RUN, page(), dict(RUN, run_attempt=3))[0], 2)
        for changes in (dict(run_attempt=1), dict(run_id=4), dict(head_sha="b" * 40),
                        dict(check_run_url="https://example.invalid/private")):
            self.assertEqual(self.invoke(FAILED, page(job(**changes)))[0], 2)

    def test_unavailable_or_incomplete_evidence(self):
        self.assertEqual(self.invoke(OSError("private"))[0], 2)
        self.assertEqual(self.invoke(OK, {"total_count": 1, "jobs": []})[0], 2)
        self.assertEqual(self.invoke(FAILED, page(job()), ValueError("private"))[0], 2)
        self.assertEqual(self.invoke(RUN, page(job(), job(2)), OSError("private"), MISSED)[0], 3)

    def test_timeout_on_second_page(self):
        first = [job(n, conclusion="skipped") for n in range(1, 101)]
        code, _, calls, _ = self.invoke(FAILED, dict(jobs=first, total_count=101), page(job(101)), MISSED)
        self.assertEqual(code, 3)
        self.assertTrue(calls[2].endswith("&page=2"))


if __name__ == "__main__":
    unittest.main()
