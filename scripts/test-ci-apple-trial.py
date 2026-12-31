#!/usr/bin/env python3
"""Offline checks of Apple trial scope and evidence handling."""
import importlib.util
import io
import json
from pathlib import Path
import re
import subprocess
import tempfile
import threading
import time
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

    def test_only_an_unambiguous_free_matching_shard_can_run_ui(self):
        main = {"name": trial.M5, "isAvailable": True, "udid": "primary", "deviceTypeIdentifier": trial.M5_TYPE}
        shard = dict(main, name="Mimi Full Shard 2", udid="secondary")
        with tempfile.TemporaryDirectory() as leases, patch.dict(trial.os.environ, {
            "IOS_TEST_DESTINATION": "platform=iOS Simulator,id=primary", "IOS_DEVICE_LEASE_ROOT": leases,
        }):
            def select(*extra):
                listing = {trial.RUNTIME: [main, *extra], "other-runtime": [shard]}
                with patch.object(trial, "read", return_value=json.dumps({"devices": listing})):
                    return trial.ios_pair(allow_shard=True)

            self.assertEqual(select(shard), {"core": "primary", "image": "secondary"})
            for extra in ([], [shard, shard], [dict(shard, udid="primary")], [dict(shard, isAvailable=False)],
                          [dict(shard, deviceTypeIdentifier="phone")], [dict(shard, name="personal iPad")]):
                self.assertFalse(select(*extra))
            (Path(leases) / "secondary.lease").mkdir()
            self.assertFalse(select(shard))
            with self.assertRaises(ValueError):
                select(main, shard)
            main["deviceTypeIdentifier"] = "phone"
            with self.assertRaises(ValueError):
                select(shard)

    def test_changed_test_entry_points_keep_the_original_serial_plan(self):
        base, head, merge = (c * 40 for c in "abc")
        args = ["trial", "--plan", "--base", base, "--head", head, "--merge", merge]
        jobs = trial.ios_jobs(release=False)
        read = trial.read
        self.addCleanup(trial.os.umask, trial.os.umask(0o077))

        def query(*cmd):
            if cmd[:2] == ("git", "diff"):
                return changed if changed in cmd and base in cmd and merge in cmd else ""
            if cmd[:2] == ("xcrun", "simctl"):
                phone = {"name": trial.M5, "isAvailable": True, "udid": "primary", "deviceTypeIdentifier": "phone"}
                return json.dumps({"devices": {trial.RUNTIME: [phone]}})
            if cmd[0] == "sw_vers":
                return "27.3"
            return read(*cmd)

        for changed in ("scripts/ios-dev.sh", "scripts/test-conversation-regressions.sh", "ios/App.swift"):
            with patch.object(trial.sys, "argv", args), patch.object(trial, "verify_checkout"), \
                    patch.object(trial, "plan", return_value=jobs), patch.object(trial, "proof_module"), \
                    patch.object(trial, "read", query), patch.object(trial.sys, "stdout", io.StringIO()) as output, \
                    patch.dict(trial.os.environ):
                self.assertEqual(trial.main(), 0)
                self.assertEqual("ios_build" in output.getvalue(), changed == "ios/App.swift")
                trial.os.environ["IOS_TEST_DESTINATION"] = "platform=iOS Simulator,id=primary"
                with tempfile.TemporaryDirectory() as tmp, patch.object(trial, "configure", return_value={}), \
                        patch.object(trial, "run_stages", return_value=[]), \
                        patch.object(trial.sys, "argv", ["trial", "--state", tmp, *args[2:]]):
                    with self.assertRaises(ValueError):
                        trial.main()

    def test_build_cannot_reuse_a_previous_test_recipe(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts = root / "scripts"
            scripts.mkdir()
            products = root / "cache/Build/Products"
            products.mkdir(parents=True)
            # A successful but misdirected build leaves the previous recipes untouched.
            (scripts / "ios-dev.sh").write_text('exit 0\n')
            for scheme in ("MimiRemote", "MimiRemotePhysicalUITests"):
                (products / f"{scheme}_iphonesimulator27.3-arm64.xctestrun").touch()
            jobs = trial.paired_ios_jobs(trial.ios_jobs(release=False), {"core": "a", "image": "b"}, root)
            build = next(cmd for name, _, cmd in jobs if name == "ios_build")
            # Linux does not have APFS clonefile; keep all other behavior of the copy.
            script = 'cp() { [[ "$1" != -cR ]] || shift; command cp -R "$@"; }\n' + build
            env = dict(trial.os.environ, IOS_DERIVED_DATA_PATH=str(root / "cache"))
            self.assertNotEqual(subprocess.call(["bash", "-ec", script], cwd=root, env=env), 0)
            (scripts / "ios-dev.sh").write_text(
                'touch "$IOS_DERIVED_DATA_PATH/Build/Products/${SCHEME}_iphonesimulator27.3-arm64.xctestrun"\n')
            self.assertEqual(subprocess.call(["bash", "-ec", script], cwd=root, env=env), 0)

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
                    "devicesAndConfigurations": [{"device": {"osVersion": "26.2", "deviceId": "secondary"}}]}
            with patch.object(trial, "read", return_value=json.dumps(good)):
                self.assertEqual(trial.counts(Path(directory), "image", "secondary")[0]["passedTests"], 11)
                with self.assertRaises(ValueError):
                    trial.counts(Path(directory), "image", "primary")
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
            for stage in ("ios_build", "image", "core", "full", "mac"):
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

    def test_paired_regressions_overlap_go_after_build_and_cancel_siblings(self):
        pair = {"core": "primary", "image": "secondary"}
        original = trial.ios_jobs(release=False) + [(k, 3, "true") for k in ("mac", "darwin", "linux")]
        with tempfile.TemporaryDirectory() as tmp, patch.object(trial, "verify_checkout"):
            out = Path(tmp)
            jobs = trial.paired_ios_jobs(original, pair, out)
            for failure in (None, "ios_build", "image"):
                built = threading.Event()
                overlap = threading.Barrier(4, timeout=5)

                def execute(cmd, timeout, name, *, cancelled):
                    if name == "ios_build":
                        if failure == name:
                            return 65
                        built.set()
                    if name in pair:
                        self.assertTrue(built.is_set())
                    if name in (*pair, "darwin", "linux") and failure != "ios_build":
                        overlap.wait()
                        if name == failure:
                            return 65
                        if failure:
                            for _ in range(500):
                                if cancelled():
                                    return 130
                                time.sleep(0.01)
                            self.fail("sibling was not cancelled")
                    return 0

                with patch.object(trial, "execute", side_effect=execute), patch.object(trial, "counts", return_value=[]):
                    stages = trial.run_stages(jobs, out, (), out, pair)
                results = {stage["name"]: stage for stage in stages}
                self.assertEqual(json.loads((out / "progress.json").read_text())["active"], [])
                if failure:
                    self.assertEqual(results[failure]["exit"], 65)
                    self.assertNotIn("mac", results)
                    if failure == "ios_build":
                        self.assertTrue(results.keys().isdisjoint(pair))
                    else:
                        for name in ("core", "linux", "darwin"):
                            self.assertTrue(results[name]["cancelled"])
                else:
                    self.assertEqual(list(results), ["localization", "preflight", "ios_build", "core", "image",
                                                     "mac", "darwin", "linux"])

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
