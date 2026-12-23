#!/usr/bin/env python3
"""Offline checks of Apple trial scope and evidence handling."""
import importlib.util
import json
from pathlib import Path
import re
import tempfile
import threading
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("trial", Path(__file__).with_name("ci-apple-trial.py"))
trial = importlib.util.module_from_spec(spec)
spec.loader.exec_module(trial)


class AppleTrialTests(unittest.TestCase):
    def test_exact_device(self):
        device = {"name": trial.M5, "isAvailable": True, "udid": "fixture"}
        self.assertEqual(trial.select_device({trial.RUNTIME: [device]}), "platform=iOS Simulator,id=fixture")
        for data in ({"27": [device]}, {trial.RUNTIME: [device, device]},
                     {trial.RUNTIME: [{**device, "isAvailable": False}]}):
            with self.assertRaises(ValueError):
                trial.select_device(data)

    def test_identity(self):
        m, b, h = "a" * 40, "b" * 40, "c" * 40
        correct = " ".join((m, b, h))
        with patch.object(trial, "read", side_effect=[correct, "", ""]):
            trial.verify_checkout(m, b, h)
        for data in [[" ".join((m, h, b))], [correct, " M changed"]]:
            with self.assertRaises(ValueError), patch.object(trial, "read", side_effect=data):
                trial.verify_checkout(m, b, h)

    def test_plan(self):
        real = trial.read

        def simulate(ios, mac, darwin, path, go="false", blocked=frozenset()):
            def read(*args):
                if args[0] == "bash":
                    full = str(path.startswith(("config/ios-tests/", "ios/MimiRemote/Tests/", "scripts/ios-test-inventory", "scripts/test-ios-full", ".github/workflows/ios-full-tests.yml"))).lower()
                    tailcat = str(path.startswith("scripts/testdata/linux-tailcat/")).lower()
                    return f"ios={ios}\nmacos={mac}\ndarwin_go={darwin}\ngo={go}\nios_full={full}\ntailcat={tailcat}"
                return real(*args)

            original = trial.subprocess.check_output

            def output(args, **kwargs):
                if args[0] == "git":
                    return path.encode() + b"\0"
                return original(args, **kwargs)

            with patch.object(trial, "read", read), patch.object(trial.subprocess, "check_output", output):
                return [n for n, _, _ in trial.plan("b" * 40, "c" * 40, blocked=blocked)]

        ios = ["localization", "preflight", "core", "image"]
        self.assertEqual(simulate("false", "false", "true", "internal/httpapi/router.go", "true"),
                         ["darwin", "linux"])
        self.assertEqual(simulate("false", "false", "false", "cmd/service_windows.go", "true"), ["linux"])
        self.assertEqual(simulate("true", "true", "false", "ios/MimiRemote/test.swift"), ios + ["mac"])
        self.assertEqual(simulate("true", "false", "true", "config/ios-tests/nightly-classes.txt"),
                         ["localization", "preflight", "image", "full", "darwin"])
        for path in ("ios/MimiRemote/Tests/MimiRemoteTests/__Snapshots__/UI/home.png",
                     "scripts/ios-test-inventory.py", "scripts/test-ios-full-suite.sh"):
            self.assertEqual(simulate("true", "false", "false", path),
                             ["localization", "preflight", "image", "full"])
        self.assertEqual(simulate("false", "false", "false", "scripts/testdata/linux-tailcat/foo"), ["tailcat"])
        with self.assertRaises(ValueError):
            simulate("false", "false", "false", "config/ios-tests/nightly-classes.txt")
        self.assertIn("test-ios-test-inventory.sh", trial.ios_jobs()[0][2])
        self.assertEqual([job[0] for job in trial.ios_jobs()], ["preflight", "localization", "core", "image"])
        self.assertNotIn("test-ios-test-inventory.sh", trial.ios_jobs(release=False)[1][2])
        self.assertIn("verify-pr core", trial.ios_jobs()[2][2])
        self.assertIn("verify-pr ui", trial.ios_jobs()[3][2])
        self.assertEqual(simulate("false", "true", "false", "macos/MimiRemoteMac/file"), ["mac"])
        # 按传入的 blocked lane 跳过对应托管验证项：blocked full 时仍可跑 ios_ui，blocked ios_ui 时可跑 full。
        self.assertEqual(simulate("true", "false", "false", ".github/workflows/ios-full-tests.yml", blocked={"full"}),
                         ["localization", "preflight", "image"])
        self.assertEqual(simulate("true", "false", "false", "config/ios-tests/nightly-classes.txt", blocked={"ios_ui"}),
                         ["full"])
        with self.assertRaises(ValueError):
            simulate("false", "true", "false", "macos/MimiRemoteMac/file", blocked={"macos"})
        self.assertFalse(trial.match_full(["config/ios-tests-extra/more"], ["config/ios-tests/**"]))
        with self.assertRaises(ValueError):
            trial.match_full(["foo"], ["some/*.swift"])

    def test_ui_count_matches_selected_suites(self):
        root = Path(__file__).resolve().parents[1] / "ios/MimiRemote/Tests/MimiRemoteUITests"
        suites = ("ConversationImageRecoveryUITests", "DesktopQueueUITests")
        methods = set()
        for suite in suites:
            source = (root / f"{suite}.swift").read_text(encoding="utf-8")
            methods.update((suite, method) for method in re.findall(r"^\s*func (test\w+)\(\)", source, re.M))
        self.assertEqual(len(methods), trial.proof_module().IOS_UI_TEST_COUNT)

    def test_requires_executed_results(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(ValueError):
                trial.counts(Path(directory), "core")
            good = {"result": "Passed", "passedTests": 11, "totalTestCount": 11,
                    "skippedTests": 0, "failedTests": 0,
                    "devicesAndConfigurations": [{"device": {"osVersion": "26.2"}}]}
            with patch.object(trial, "read", return_value=json.dumps(good)):
                self.assertEqual(trial.counts(Path(directory), "image")[0]["passedTests"], 11)
            for overrides in [{"passedTests": 0}, {"failedTests": 1}, {"result": "Failed"},
                              {"passedTests": 8, "totalTestCount": 8},
                              {"passedTests": 10, "skippedTests": 1},
                              {"passedTests": 12, "totalTestCount": 12},
                              {"devicesAndConfigurations": []}]:
                with patch.object(trial, "read", return_value=json.dumps({**good, **overrides})):
                    with self.assertRaises(ValueError):
                        trial.counts(Path(directory), "image")

    def test_only_gui_stages_use_handoff(self):
        helper = "scripts/ios-device-gui-handoff-macos.sh"
        with patch.dict(trial.os.environ, {"GH_TOKEN": "fixture", "DEVELOPER_DIR": "test"}, clear=True):
            for stage in ("preflight", "localization", "darwin"):
                self.assertNotIn(helper, trial.command_line(stage, "true"))
            for stage in ("image", "core", "full", "mac"):
                cmd = trial.command_line(stage, "true")
                self.assertIn(helper, cmd)
                self.assertIn("DEVELOPER_DIR=test", cmd)
                self.assertNotIn("GH_TOKEN=fixture", cmd)
                self.assertIn("ulimit -Sn 8192", cmd[-1])

    def test_nonzero_and_timeout(self):
        self.assertEqual(trial.execute("false | true", 5), 1)
        self.assertEqual(trial.execute("exit 75", 5), 75)
        self.assertEqual(trial.execute("sleep 4", 0.05), 124)

    def test_terminate_group_accepts_disappearing_process_group(self):
        class Proc:
            pid = 123

            def poll(self):
                return None

            def wait(self):
                return -15

        calls = []

        def killpg(pid, sig):
            calls.append(sig)
            if pid != 123:
                raise AssertionError(f"unexpected pgid {pid}")
            if sig == 0:
                raise PermissionError(1, "Operation not permitted")

        with patch.object(trial.os, "killpg", side_effect=killpg):
            trial._terminate_group(Proc())
        self.assertEqual(calls, [trial.signal.SIGTERM, 0])

    def test_go_overlaps_preflight_and_failure_skips_core_and_image(self):
        jobs = [(name, 3, "true") for name in ("localization", "preflight", "core", "image", "darwin", "linux")]
        barrier = threading.Barrier(3, timeout=4)
        started = []

        def execute(cmd, timeout, name, *, cancelled):
            started.append(name)
            if name == "localization":
                return 0
            barrier.wait()
            return 65 if name == "preflight" else 0

        with patch.object(trial, "verify_checkout"), patch.object(trial, "execute", side_effect=execute):
            stages = trial.run_stages(jobs, None, ())
        self.assertEqual(started[0], "localization")
        self.assertEqual([s["name"] for s in stages], ["localization", "preflight", "darwin", "linux"])
        self.assertEqual(stages[1]["exit"], 65)
        with patch.object(trial, "verify_checkout"), patch.object(trial, "execute", return_value=1) as failed:
            self.assertEqual(len(trial.run_stages(jobs, None, ())), 1)
            failed.assert_called_once()

    def test_cancel_waits_for_child_teardown(self):
        with tempfile.TemporaryDirectory() as tmp:
            done, ready = Path(tmp) / "done", Path(tmp) / "ready"
            command = f'''(
                trap 'sleep 0.2; touch "{done}"; exit 0' TERM
                touch "{ready}"
                while true; do sleep 1; done
            ) & wait'''
            self.assertEqual(trial.execute(command, 5, cancelled=ready.exists), 130)
            self.assertTrue(done.exists())


if __name__ == "__main__":
    unittest.main()
