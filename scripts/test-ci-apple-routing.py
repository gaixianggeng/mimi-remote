#!/usr/bin/env python3
"""Execute the workflow verdicts with synthetic Actions results."""
from itertools import product
import json
import subprocess
import unittest


def jobs(name):
    return json.loads(subprocess.check_output([
        "ruby", "-ryaml", "-rjson", "-e",
        'puts JSON.generate(YAML.safe_load(File.read(ARGV.fetch(0))).fetch("jobs"))',
        f".github/workflows/{name}.yml",
    ]))


class AppleRouteTests(unittest.TestCase):
    def test_linux_go_only_skips_attested_steps(self):
        config = jobs("go-ci")
        self.assertEqual(config["go-route"]["with"]["lane"], "linux_go")
        self.assertEqual(config["go-route"]["permissions"],
                         {"contents": "read", "statuses": "read", "pull-requests": "read"})
        for job, reused, always in [
            ("verify", {"Setup Go", "Check Mimi protocol contract", "Check formatting", "Check module files",
                        "Vet", "Test", "Build release and portable Linux binaries"},
             {"Checkout", "Check packaging sources", "Check harness native contract", "Check GoReleaser config"}),
            ("verify-windows", {"Check formatting", "Tidy Go module", "Check module files",
                                "Build Windows agentd", "Build Windows tray"},
             {"Checkout", "Setup Go", "Vet", "Test", "Check Windows packaging policy"}),
        ]:
            self.assertNotIn("permissions", config[job])
            steps = config[job]["steps"]
            self.assertEqual({s["name"] for s in steps}, reused | always)
            for step in steps:
                self.assertNotIn("continue-on-error", step)
                if step["name"] in reused:
                    self.assertEqual(step["if"], "needs.go-route.outputs.route != 'studio'")
                else:
                    self.assertNotIn("if", step)

    def test_verdict(self):
        for workflow, lane, hosted in [
            ("ios-ci", "ios", ["conversation-regressions", "image-recovery-ui-regressions"]),
            ("macos-ci", "macos", ["build-and-test"]),
            ("ios-full-tests", "full", ["full-xctest"]),
            ("darwin-go", "darwin_go", ["test"]),
        ]:
            with self.subTest(workflow=workflow):
                config = jobs(workflow)
                self.assertEqual(config["apple-route"], {
                    "uses": "./.github/workflows/apple-route.yml", "with": {"lane": lane},
                })
                for name in hosted:
                    job = config[name]
                    self.assertEqual(job["runs-on"], "macos-26")
                    self.assertEqual(job["needs"], "apple-route")
                    self.assertEqual(job["if"], "needs.apple-route.outputs.route == 'hosted'")
                    self.assertNotIn("continue-on-error", job)
                verdict = config["apple-verdict"]
                self.assertEqual(verdict["if"], "always()")
                self.assertEqual(verdict["needs"], ["apple-route"] + hosted)
                self.assertNotIn("continue-on-error", verdict)
                step, = verdict["steps"]
                self.assertNotIn("if", step)
                self.assertNotIn("continue-on-error", step)
                self.assertEqual(step["env"], {
                    "ROUTE": "${{ needs.apple-route.outputs.route }}",
                    "VERIFIED": "${{ needs.apple-route.result }}",
                    "RESULTS": " ".join("${{ needs." + name + ".result }}" for name in hosted),
                })
                values = ("success", "failure", "skipped", "cancelled", "")
                for route, verified, expected in [
                    ("studio", "success", "skipped"), ("hosted", "success", "success"),
                    ("", "success", None), ("studio", "failure", None),
                    ("hosted", "cancelled", None),
                ]:
                    for result in product(values, repeat=len(hosted)):
                        run = subprocess.run(["bash", "-c", step["run"]], env={
                            "ROUTE": route, "VERIFIED": verified, "RESULTS": " ".join(result),
                        })
                        self.assertEqual(run.returncode == 0, all(r == expected for r in result),
                                         (workflow, route, verified, result))

    def test_only_verifier_runs_and_only_from_base(self):
        job = jobs("apple-route")["verify"]
        checkout, verify = job["steps"]
        self.assertFalse(checkout["with"]["persist-credentials"])
        self.assertEqual(checkout["with"]["fetch-depth"], 0)
        self.assertIn('git show "$BASE:scripts/ci-apple-proof.py"', verify["run"])
        self.assertIn('python3 -I "$RUNNER_TEMP/verify.py"', verify["run"])
        self.assertIn('$GITHUB_BASE_REF" == main', verify["run"])
        subprocess.run(["bash", "-n", "-c", verify["run"]], check=True)


if __name__ == "__main__":
    unittest.main()
