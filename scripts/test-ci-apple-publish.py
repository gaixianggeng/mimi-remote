#!/usr/bin/env python3
"""Offline tests of Studio proof validation and publication. All gh calls are simulated."""
from copy import deepcopy
import importlib.util
import json
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("publisher", Path(__file__).with_name("ci-apple-publish.py"))
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)

BASE, HEAD, TREE, MERGE = (c * 40 for c in "abcd")
BRANCH = "codex/gh-123-example"
ACCOUNT = {"login": "gaixianggeng", "id": 12345}
REPO = "/repos/gaixianggeng/mimi-remote"
IOS = ["localization", "preflight", "core", "image"]


def counts(passed, skipped=0):
    return {"totalTestCount": passed + skipped, "passedTests": passed,
            "skippedTests": skipped, "failedTests": 0}


def trial(names):
    bundles = {"image": [counts(11)], "core": [counts(2000, 4)], "full": [counts(3800, 4)]}
    return {
        "base": BASE, "head": HEAD, "tree": TREE, "merge": MERGE,
        "xcode": "Xcode 27.3\nBuild version 27C47", "simulator_sdk": "24C60", "runtime": "26.2",
        "compatibility": False, "complete": True, "passed": True, "required": list(names),
        "stages": [{"name": name, "exit": 0, "seconds": 0.2,
                    "start": f"2026-12-17T00:00:0{i}+00:00", "xctest": bundles.get(name, [])}
                   for i, name in enumerate(names)],
    }


class ApplePublishTests(unittest.TestCase):
    def setUp(self):
        self.report = trial(IOS + ["mac", "full", "darwin"])
        self.remote = {"/user": dict(ACCOUNT), REPO: {"owner": dict(ACCOUNT), "full_name": REPO[7:]}}
        for ref, sha in (("main", BASE), (BRANCH, HEAD)):
            self.remote[f"{REPO}/git/ref/heads/{ref}"] = {
                "ref": f"refs/heads/{ref}", "object": {"type": "commit", "sha": sha}}
        self.writes = []
        self.result = {}
        mock = patch.object(publisher.proof, "output", side_effect=self.simulate)
        self.gh = mock.start()
        self.addCleanup(mock.stop)

    def simulate(self, *args):
        self.assertEqual(args[:5], ("gh", "api", "--hostname", "github.com", "--method"))
        method, path = args[5:7]
        if method == "GET":
            self.assertEqual(len(args), 7)
            return json.dumps(self.remote[path])
        self.assertEqual((method, path), ("POST", f"{REPO}/statuses/{HEAD}"))
        self.assertEqual(args[7::2], ("--raw-field",) * 3)
        fields = dict(field.split("=", 1) for field in args[8::2])
        self.writes.append(fields)
        return json.dumps({**fields, "creator": ACCOUNT, **self.result})

    def reject(self, report):
        with self.assertRaises(ValueError):
            publisher.publish(report, BASE, HEAD, TREE, BRANCH)
        self.gh.assert_not_called()

    def test_two_typical_plans(self):
        for names, lanes in ((IOS + ["full", "darwin"], ["ios", "full", "darwin_go"]),
                             (IOS + ["mac"], ["ios", "macos"]), (["mac"], ["macos"])):
            self.assertEqual(publisher.validate(trial(names), BASE, HEAD, TREE), lanes)
        self.gh.assert_not_called()

    def test_paired_ios_requires_build_and_both_results(self):
        paired = ["localization", "preflight", "ios_build", "core", "image"]
        self.assertEqual(publisher.validate(trial(paired + ["linux"]), BASE, HEAD, TREE), ["ios", "linux_go"])
        for names in (paired[:-1], paired[:3] + ["image"], paired + ["full"], IOS + ["ios_build"]):
            self.reject(trial(names))
        for i in (2, 3, 4):
            report = trial(paired)
            report["stages"][i]["exit"] = 65
            self.reject(report)

    def test_full_projection_cannot_publish_ordinary_ios_success(self):
        ui = ["localization", "preflight", "image"]
        for extra in ([], ["full"], ["full", "tailcat"], ["tailcat"]):
            self.assertEqual(publisher.validate(trial(ui + extra), BASE, HEAD, TREE), ["ios_ui"] + extra)
        self.assertEqual(publisher.validate(trial(["tailcat"]), BASE, HEAD, TREE), ["tailcat"])

    def test_identity_toolchain_and_completion(self):
        for field, value in (("merge", "short"), ("base", HEAD), ("head", BASE), ("tree", MERGE),
                             ("xcode", "Xcode 27.3\nBuild version wrong"), ("simulator_sdk", "other"),
                             ("runtime", "27.2"), ("compatibility", True), ("compatibility", None),
                             ("passed", 1), ("complete", False)):
            self.reject({**self.report, field: value})

    def test_invalid_orders_and_omissions(self):
        for names in ([], ["other"], IOS[:-1], IOS[1:], IOS[::-1], IOS * 2, ["mac"] + IOS):
            self.reject(trial(names))
        stages = self.report["stages"]
        for wrong in (stages[:-1], stages[::-1], stages + stages, [stages[1]] + stages[1:]):
            self.reject(dict(self.report, stages=wrong))

    def test_bad_stage_blocks_all_lanes_before_api(self):
        for field, value in (("exit", 75), ("exit", 124), ("exit", False), ("exit", None),
                             ("start", "unknown"), ("seconds", float("nan")), ("evidence_error", True)):
            report = deepcopy(self.report)
            report["stages"][-1][field] = value
            self.reject(report)

    def test_bundle_counts_and_success(self):
        for name, bad in (("core", [counts(30), counts(3)]), ("image", [counts(7, 1)]), ("image", [counts(5)]), ("mac", [counts(20)]),
                          ("image", [counts(8)]), ("image", [counts(10, 1)]), ("image", [counts(12)]),
                          ("full", []), ("full", [{"passedTests": 2}]), ("full", [counts(0, 50)]),
                          ("full", [dict(counts(10), totalTestCount=12)]),
                          ("full", [dict(counts(10), failedTests=1)]),
                          ("full", [dict(counts(10), skippedTests=False)])):
            report = deepcopy(self.report)
            report["stages"][report["required"].index(name)]["xctest"] = bad
            self.reject(report)

    def test_unsafe_branch_or_commit(self):
        for branch in ("main", "other/task", "codex/", "codex/a?x=y", "codex/a/../b", "codex/x.lock"):
            with self.assertRaises(ValueError):
                publisher.check_remote(BASE, HEAD, branch)
        with self.assertRaises(ValueError):
            publisher.check_remote(BASE, "bad", BRANCH)
        self.gh.assert_not_called()

    def test_identity_and_remote_ref_drift(self):
        for path, changes in (("/user", {"id": 22}), (REPO, {"full_name": "other/fork"}),
                              (f"{REPO}/git/ref/heads/main", {"object": {"type": "commit", "sha": HEAD}}),
                              (f"{REPO}/git/ref/heads/{BRANCH}", {"ref": "refs/heads/other"}),
                              (f"{REPO}/git/ref/heads/{BRANCH}", {"object": {"type": "commit", "sha": BASE}})):
            with patch.dict(self.remote[path], changes), self.assertRaises(ValueError):
                publisher.publish(self.report, BASE, HEAD, TREE, BRANCH)
            self.assertEqual(self.writes, [])

    def test_reports_only_verified_lanes_on_head(self):
        self.assertEqual(publisher.check_remote(BASE, HEAD, BRANCH), ACCOUNT["id"])
        self.gh.reset_mock()
        lanes = publisher.publish(self.report, BASE, HEAD, TREE, BRANCH)
        self.assertEqual(lanes, ["ios", "macos", "full", "darwin_go"])
        self.assertEqual([call.args[5] for call in self.gh.call_args_list], ["GET"] * 4 + ["POST"] * 4)
        self.assertEqual(self.writes, [
            {"state": "success", "context": f"Studio Apple / {lane}",
             "description": publisher.proof.description(BASE, HEAD, TREE, lane)} for lane in lanes])

    def test_linux_and_darwin_publish_independent_statuses(self):
        report = trial(["darwin", "linux"])
        publisher.publish(report, BASE, HEAD, TREE, BRANCH)
        self.assertEqual([w["context"] for w in self.writes], ["Studio Apple / darwin_go", "Studio Go / linux"])
        self.writes.clear()
        report["stages"][-1]["exit"] = 1
        with self.assertRaises(ValueError):
            publisher.publish(report, BASE, HEAD, TREE, BRANCH)
        self.assertEqual(self.writes, [])

    def test_bad_response_stops_remaining_writes(self):
        self.result = {"creator": {"id": 789}}
        with self.assertRaises(ValueError):
            publisher.publish(self.report, BASE, HEAD, TREE, BRANCH)
        self.assertEqual(len(self.writes), 1)

    def test_api_diagnostics_not_exposed(self):
        self.gh.side_effect = subprocess.CalledProcessError(1, "private value")
        with self.assertRaisesRegex(ValueError, "^GitHub API request failed$"):
            publisher.publish(self.report, BASE, HEAD, TREE, BRANCH)
        self.assertFalse(self.writes)


if __name__ == "__main__":
    unittest.main()
