#!/usr/bin/env python3
"""Offline checks of Apple trial scope and evidence handling."""
import importlib.util
import json
from pathlib import Path
import re
import tempfile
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

        ios = ["preflight", "localization", "core", "image"]
        self.assertEqual(simulate("false", "false", "true", "internal/httpapi/router.go", "true"),
                         ["darwin", "linux"])
        self.assertEqual(simulate("false", "false", "false", "cmd/service_windows.go", "true"), ["linux"])
        self.assertEqual(simulate("true", "true", "false", "ios/MimiRemote/test.swift"), ios + ["mac"])
        self.assertEqual(simulate("true", "false", "true", "config/ios-tests/nightly-classes.txt"),
                         ["darwin", "preflight", "localization", "image", "full"])
        for path in ("ios/MimiRemote/Tests/MimiRemoteTests/__Snapshots__/UI/home.png",
                     "scripts/ios-test-inventory.py", "scripts/test-ios-full-suite.sh"):
            self.assertEqual(simulate("true", "false", "false", path),
                             ["preflight", "localization", "image", "full"])
        self.assertEqual(simulate("false", "false", "false", "scripts/testdata/linux-tailcat/foo"), ["tailcat"])
        with self.assertRaises(ValueError):
            simulate("false", "false", "false", "config/ios-tests/nightly-classes.txt")
        self.assertIn("test-ios-test-inventory.sh", trial.ios_jobs()[0][2])
        self.assertNotIn("test-ios-test-inventory.sh", trial.ios_jobs(release=False)[0][2])
        self.assertIn("verify-pr core", trial.ios_jobs()[2][2])
        self.assertIn("verify-pr ui", trial.ios_jobs()[3][2])
        self.assertEqual(simulate("false", "true", "false", "macos/MimiRemoteMac/file"), ["mac"])
        # 按 lane 跳过托管验证项：仅 ios-full-tests.yml 变更时仍可在 Studio 跑 ios_ui；仅 ios-ci.yml 变更时可跑 full。
        self.assertEqual(simulate("true", "false", "false", ".github/workflows/ios-full-tests.yml", blocked={"full"}),
                         ["preflight", "localization", "image"])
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


if __name__ == "__main__":
    unittest.main()
