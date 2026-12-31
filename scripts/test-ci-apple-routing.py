#!/usr/bin/env python3
"""Execute the workflow verdicts with synthetic Actions results."""
from itertools import product
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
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

    def test_format_batches_preserve_paths_and_failures(self):
        script = Path("scripts/ci-apple-go-format.sh")
        command = f"bash ./{script}"
        for name in ("verify", "verify-windows"):
            step, = [s for s in jobs("go-ci")[name]["steps"] if s["name"] == "Check formatting"]
            self.assertEqual(step["run"], command)
        self.assertIn(command, Path("scripts/ci-apple-go.sh").read_text().splitlines())
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "scripts").mkdir()
            shutil.copy(script, root / script)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            (root / "gofmt").write_text("""#!/usr/bin/env bash
set -eu
[[ $1 == -l && $2 == -- && $# -le 66 ]] || exit 9
shift 2
for file in "$@"; do
  [[ -f "$file" ]] || exit 9
  echo "$file" >> visited
  if [[ "$file" == "0000 file.go" ]]; then
    case "$TEST_MODE" in
      bad) echo "$file" ;;
      error) exit 2 ;;
    esac
  fi
done
""")
            (root / "gofmt").chmod(0o700)

            def attempt(mode):
                return subprocess.run(["bash", str(script)], cwd=root, capture_output=True,
                                      env=dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", TEST_MODE=mode))
            self.assertNotEqual(attempt("ok").returncode, 0)
            paths = ["0000 file.go"] + [f"file {idx:04d} {'x' * 60}.go" for idx in range(600)]
            for path in paths:
                (root / path).touch()
            subprocess.run(["git", "add", "-f", "--", "*.go"], cwd=root, check=True)
            self.assertEqual(attempt("ok").returncode, 0)
            self.assertEqual((root / "visited").read_text().splitlines(), paths)
            for reason in ("error", "bad"):
                self.assertNotEqual(attempt(reason).returncode, 0)

    def test_verdict(self):
        for workflow, lane, hosted in [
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

    def test_ios_requires_static_ui_and_core_or_full(self):
        config = jobs("ios-ci")
        self.assertEqual(config["apple-route"]["with"]["lane"],
                         "${{ github.event_name == 'pull_request' && inputs.core_in_full && 'ios_ui' || 'ios' }}")
        hosted = "needs.apple-route.outputs.route == 'hosted'"
        for name in ["ios-preflight", "conversation-regressions", "image-recovery-ui-regressions"]:
            job = config[name]
            self.assertEqual(job["needs"], ["ios-static", "apple-route"])
            self.assertEqual(job["runs-on"], "macos-26")
            self.assertNotIn("continue-on-error", job)
            conditional = " && (github.event_name != 'pull_request' || !inputs.core_in_full)"
            self.assertEqual(job["if"], hosted + (conditional if name == "conversation-regressions" else ""))
        verdict = config["apple-verdict"]
        self.assertEqual(verdict["if"], "always()")
        self.assertEqual(set(verdict["needs"]), {"ios-static", "apple-route", "ios-preflight",
            "conversation-regressions", "image-recovery-ui-regressions", "tailcat-integration"})
        step, = verdict["steps"]
        self.assertEqual(step["env"]["PROJECTED"], "${{ github.event_name == 'pull_request' && inputs.core_in_full }}")
        self.assertEqual(step["env"]["CORE"], "${{ needs.conversation-regressions.result }}")
        self.assertEqual(step["env"]["TAILCAT_SCOPE"], "${{ inputs.tailcat_integration }}")
        self.assertEqual(step["env"]["RESULTS"], "${{ needs.ios-preflight.result }} ${{ needs.image-recovery-ui-regressions.result }}")
        tailcat = config["tailcat-integration"]
        self.assertEqual(tailcat["needs"], "ios-static")
        self.assertIn("inputs.tailcat_integration != 'false'", tailcat["if"])
        self.assertIn("github.event_name != 'pull_request' && github.event_name != 'push'", tailcat["if"])
        self.assertIn("!inputs.publish_internal_testflight", tailcat["if"])
        for route, projected in product(("studio", "hosted"), ("true", "false")):
            test = "skipped" if route == "studio" else "success"
            expected = dict(ROUTE=route, VERIFIED="success", STATIC="success", RELEASE="false",
                            TAILCAT="success", TAILCAT_SCOPE="true",
                            PROJECTED=projected, RESULTS=f"{test} {test}",
                            CORE="skipped" if projected == "true" else test)
            def passes(**updates):
                return subprocess.run(["bash", "-c", step["run"]], env={**expected, **updates}).returncode == 0
            self.assertTrue(passes())
            self.assertTrue(passes(TAILCAT="skipped", TAILCAT_SCOPE="false"))
            self.assertTrue(passes(RELEASE="true", TAILCAT="skipped", TAILCAT_SCOPE="true"))
            self.assertTrue(passes(RELEASE="true", TAILCAT="skipped", TAILCAT_SCOPE="false"))
            self.assertTrue(passes(TAILCAT_SCOPE=""))
            self.assertTrue(passes(TAILCAT_SCOPE="", RELEASE="true", TAILCAT="skipped"))
            for key in ("STATIC", "VERIFIED", "CORE"):
                for invalid in ("failure", "cancelled", "", "skipped", "success"):
                    self.assertEqual(passes(**{key: invalid}), expected[key] == invalid, (key, invalid))
            for result in ("failure", "cancelled", "", "success"):
                self.assertEqual(passes(TAILCAT=result, TAILCAT_SCOPE="true"), result == "success")
                self.assertEqual(passes(TAILCAT=result, TAILCAT_SCOPE="false"), result == "skipped")
            for scope_value in ("false", "true", "", "unknown"):
                self.assertEqual(passes(TAILCAT_SCOPE=scope_value, TAILCAT="success"),
                                 scope_value != "false")
                self.assertEqual(passes(TAILCAT_SCOPE=scope_value, TAILCAT="skipped"),
                                 scope_value == "false")
            for invalid in ("success", "skipped", "failure", "cancelled", ""):
                self.assertEqual(passes(RESULTS=f"{invalid} {test}"), invalid == test)
                self.assertEqual(passes(RESULTS=f"{test} {invalid}"), invalid == test)
            self.assertFalse(passes(ROUTE=""))
            self.assertFalse(passes(PROJECTED=""))

    def test_tailcat_scope_is_forwarded_to_ios_ci(self):
        for name in ("pr-gate", "main-ci"):
            config = jobs(name)
            scope = config["scope"]
            self.assertEqual(scope["outputs"]["tailcat_integration"],
                             "${{ steps.scope.outputs.tailcat_integration }}")
            ios = config["ios"]
            self.assertEqual(ios["uses"], "./.github/workflows/ios-ci.yml")
            self.assertEqual(ios["with"]["tailcat_integration"],
                             "${{ needs.scope.outputs.tailcat_integration }}")
        ios_inputs = jobs("ios-ci")
        self.assertEqual(ios_inputs["apple-route"]["uses"], "./.github/workflows/apple-route.yml")

    def test_windows_go_selection_keeps_packaging_policy(self):
        steps = jobs("go-ci")["verify-windows"]["steps"]
        test = next(step for step in steps if step["name"] == "Test")
        self.assertEqual(test["shell"], "bash")
        self.assertNotIn("if", test)
        self.assertIn("scripts/test-windows-go.py", test["run"])
        self.assertIn("--all", test["run"])
        self.assertIn("git diff --name-only -z --no-renames", test["run"])
        self.assertIn("pull_request|push", test["run"])
        policy = next(step for step in steps if step["name"] == "Check Windows packaging policy")
        self.assertNotIn("if", policy)
        self.assertNotIn("continue-on-error", policy)
        self.assertEqual(policy["run"], "./scripts/test-windows-install.ps1")

    def test_only_verifier_runs_and_only_from_base(self):
        job = jobs("apple-route")["verify"]
        checkout, verify = job["steps"]
        self.assertFalse(checkout["with"]["persist-credentials"])
        self.assertEqual(checkout["with"]["fetch-depth"], 0)
        self.assertIn('git show "$BASE:scripts/ci-apple-proof.py"', verify["run"])
        self.assertIn('python3 -I "$RUNNER_TEMP/verify.py"', verify["run"])
        self.assertIn('$GITHUB_BASE_REF" == main', verify["run"])
        subprocess.run(["bash", "-n", "-c", verify["run"]], check=True)

    def test_mac_proof_is_required_before_emitting_a_route_for_owner_pr(self):
        job = jobs("apple-route")["verify"]
        self.assertEqual(job["runs-on"], "ubuntu-latest")
        step = job["steps"][-1]
        self.assertNotIn("continue-on-error", step)
        self.assertEqual(" ".join(step["env"]["OWNER_PR"].split()), (
            "${{ github.event_name == 'pull_request' && "
            "github.repository == 'gaixianggeng/mimi-remote' && "
            "github.event.pull_request.user.id == github.event.repository.owner.id && "
            "github.event.pull_request.head.repo.id == github.event.repository.id }}"
        ))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output, summary = root / "output", root / "summary"
            # Emulate the two git reads of the trusted verifier, with no network or credentials.
            git = root / "git"
            git.write_text("""#!/bin/sh
case "$1" in
  cat-file) test "$PROOF" != missing ;;
  show) echo 'import os; print("route=" + os.environ["PROOF"])' ;;
  *) exit 2 ;;
esac
""")
            git.chmod(0o700)

            def route(lane, proof, **overrides):
                env = dict(PATH=f"{root}:{os.environ['PATH']}", RUNNER_TEMP=directory,
                           GITHUB_EVENT_NAME="pull_request", GITHUB_BASE_REF="main",
                           GITHUB_HEAD_REF="codex/demo", GITHUB_REPOSITORY="gaixianggeng/mimi-remote",
                           GITHUB_OUTPUT=str(output), GITHUB_STEP_SUMMARY=str(summary),
                           OWNER_PR="true", LANE=lane, BASE="a" * 40, PROOF=proof)
                output.write_text("")
                summary.write_text("")
                proc = subprocess.run(["bash", "-e", "-c", step["run"]], capture_output=True,
                                      cwd=root, env={**env, **overrides})
                return proc.returncode, output.read_text().strip()

            for lane in ("ios", "ios_ui", "full", "macos", "darwin_go", "tailcat"):
                self.assertEqual(route(lane, "studio"), (0, "route=studio"))
                for reason in ("hosted", "missing"):
                    self.assertEqual(route(lane, reason), (1, ""))
                    self.assertIn("blocked", summary.read_text())
                self.assertEqual(route(lane, "hosted", OWNER_PR="false"), (0, "route=hosted"))
            self.assertEqual(route("ios", "hosted", GITHUB_HEAD_REF="other/demo"), (0, "route=hosted"))
            self.assertEqual(route("ios", "hosted", GITHUB_BASE_REF="other"), (0, "route=hosted"))
            self.assertEqual(route("linux_go", "hosted"), (0, "route=hosted"))
            for event in ("push", "workflow_dispatch"):
                self.assertEqual(route("ios", "hosted", GITHUB_EVENT_NAME=event, OWNER_PR="false",
                                       GITHUB_REF="refs/heads/main"), (0, "route=hosted"))


if __name__ == "__main__":
    unittest.main()
