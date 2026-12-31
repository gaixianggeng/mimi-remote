#!/usr/bin/env python3
"""Offline tests for the Studio-only daily full iOS XCTest launch agent."""
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("daily_full", Path(__file__).with_name("ci-apple-daily-full.py"))
daily = importlib.util.module_from_spec(spec)
spec.loader.exec_module(daily)

SHA1, SHA2 = "a" * 40, "b" * 40


class DailyFullTests(unittest.TestCase):
    def test_plist_runs_at_0340_without_actions_runner(self):
        buf = io.BytesIO()
        with patch.object(daily.sys, "stdout", type("Out", (), {"buffer": buf})()):
            self.assertEqual(daily.main(["--plist"]), 0)
        data = plistlib.loads(buf.getvalue())
        self.assertEqual(data["Label"], "com.mimi.daily-full")
        self.assertEqual(data["StartCalendarInterval"], {"Hour": 3, "Minute": 40})
        self.assertIn("--run", data["ProgramArguments"])

    def test_last_passed_and_decision_skip_unchanged_ios_scope(self):
        with tempfile.TemporaryDirectory() as tmp:
            runs = Path(tmp) / "runs"
            (runs / SHA1).mkdir(parents=True)
            (runs / SHA1 / "passed").write_text("2026-12-19T03:40:00+0800", encoding="utf-8")
            with patch.object(daily, "RUNS", runs), \
                    patch.object(daily, "git", return_value=f"{SHA2}\n{SHA1}"):
                self.assertEqual(daily.last_passed(SHA1), SHA1)
                self.assertEqual(daily.last_passed(SHA2), SHA1)

            self.assertEqual(daily.decision(SHA1, SHA1), "skip")
            self.assertEqual(daily.decision(SHA1, SHA1, force=True), "run")
            with patch.object(daily, "ios_scope_changed", return_value=False):
                self.assertEqual(daily.decision(SHA2, SHA1), "skip")
            with patch.object(daily, "ios_scope_changed", return_value=True):
                self.assertEqual(daily.decision(SHA2, SHA1), "run")
            self.assertEqual(daily.decision(SHA2, None), "run")

    def test_ios_scope_changed_parses_ci_pr_scope(self):
        with patch.object(daily, "read", return_value="go=true\nios=false\nios_full=false\n"):
            self.assertFalse(daily.ios_scope_changed(SHA1, SHA2))
        with patch.object(daily, "read", return_value="go=false\nios=true\nios_full=false\n"):
            self.assertTrue(daily.ios_scope_changed(SHA1, SHA2))
        with patch.object(daily, "read", return_value="go=false\nios=false\nios_full=true\n"):
            self.assertTrue(daily.ios_scope_changed(SHA1, SHA2))

    def test_execute_full_records_summary_and_passed_marker(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ci = root / "ci"
            state = root / "runs" / SHA2
            state.mkdir(parents=True)

            def fake_configure(out, cache, jobs, compat):
                suite = out / "ios-full-suite"
                suite.mkdir(parents=True, exist_ok=True)
                (suite / "summary.md").write_text("# ok\n", encoding="utf-8")
                (suite / "tests.json").write_text("{}", encoding="utf-8")
                return {"runtime": "26.2", "xcode": "Xcode 27.3\nBuild version 27C47",
                        "simulator_sdk": "24C60", "compatibility": False}

            fake_trial = {
                "configure": fake_configure,
                "execute": lambda cmd, timeout, name: 0,
                "counts": lambda out, name: [{"totalTestCount": 4009, "passedTests": 4005,
                                              "skippedTests": 4, "failedTests": 0}],
            }
            with patch.object(daily, "CI", ci), \
                    patch.object(daily.runpy, "run_path", return_value=fake_trial):
                daily.execute_full(state)

            self.assertTrue((state / "passed").is_file())
            self.assertEqual((state / "summary.md").read_text(encoding="utf-8"), "# ok\n")
            summary = json.loads((state / "summary.json").read_text(encoding="utf-8"))
            self.assertEqual(summary["sha"], SHA2)
            self.assertEqual(summary["stages"][0]["xctest"][0]["totalTestCount"], 4009)

    def test_execute_full_does_not_mark_passed_on_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ci = root / "ci"
            state = root / "runs" / SHA2
            state.mkdir(parents=True)
            fake_trial = {
                "configure": lambda out, cache, jobs, compat: {"runtime": "26.2"},
                "execute": lambda cmd, timeout, name: 65,
                "counts": lambda out, name: [],
            }
            with patch.object(daily, "CI", ci), \
                    patch.object(daily.runpy, "run_path", return_value=fake_trial):
                with self.assertRaisesRegex(RuntimeError, "failed full"):
                    daily.execute_full(state)
            self.assertFalse((state / "passed").exists())


if __name__ == "__main__":
    unittest.main()
