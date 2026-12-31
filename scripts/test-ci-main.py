"""Offline tests of the main-push proof and fallback paths."""
from datetime import datetime, timezone
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ci = runpy.run_path(str(Path(__file__).with_name("ci-main.py")))
scope = ci["plan"].__globals__
proof = ci["proof"]
BASE, HEAD, TREE, MERGE, TESTED = (s * 40 for s in "abcde")
REPO = {"full_name": proof.REPO, "id": 10, "owner": {"id": 20}}


class MainChecks(unittest.TestCase):
    def setUp(self):
        self.event = dict(repository=REPO, ref="refs/heads/main", before=BASE, after=MERGE)
        self.pr = dict(number=4, state="closed", merged_at="merged", merge_commit_sha=MERGE,
                       user=REPO["owner"], base=dict(repo=REPO, ref="main"),
                       head=dict(repo=REPO, ref="codex/fix", sha=HEAD))
        self.now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.run_info = dict(id=45, event="pull_request", path=".github/workflows/pr-gate.yml",
                             repository=REPO, head_repository=REPO, run_attempt=2,
                             updated_at=self.now, status="completed", conclusion="success", head_sha=HEAD,
                             head_branch="codex/fix", referenced_workflows=[])
        self.tested = dict(sha=TESTED, tree={"sha": TREE}, parents=[{"sha": BASE}, {"sha": HEAD}])
        names = ["PR Gate", "Repository safety / verify", "Detect change scope"]
        for key, (file, prefix, required) in ci["WORKFLOWS"].items():
            self.run_info["referenced_workflows"].append(dict(
                ref="refs/pull/4/merge", sha=TESTED, path=f"{proof.REPO}/.github/workflows/{file}.yml@{TESTED}"))
            names += [f"{prefix} / {job}" for job in required + ci["APPLE_TESTS"].get(key, [])]
        self.jobs = {name: dict(name=name, run_id=45, head_sha=HEAD, status="completed",
                                run_attempt=2, conclusion="success") for name in names}
        for job, (native, delegated) in ci["GO_STEPS"].items():
            self.jobs[f"Go and release / {job}"]["steps"] = [
                dict(name=name, conclusion="success") for name in native + delegated]
        self.statuses = []
        self.all = set(ci["WORKFLOWS"])
        self.api_data = {
            f"commits/{MERGE}/pulls": [self.pr],
            f"actions/workflows/pr-gate.yml/runs?event=pull_request&head_sha={HEAD}&per_page=1":
                {"workflow_runs": [self.run_info]},
            f"git/commits/{TESTED}": self.tested,
            "actions/runs/45/jobs?filter=latest&per_page=100":
                dict(jobs=list(self.jobs.values()), total_count=len(self.jobs)),
            f"commits/{HEAD}/statuses?per_page=100": self.statuses,
        }

    def plan_state(self, parents=(BASE, HEAD), api=None, affected=None, tailcat_integration=True):
        checkout = " ".join([MERGE, TREE, *parents]).encode()
        affected = self.all if affected is None else affected
        paths = "".join(f"{key}={str(key in affected).lower()}\n" for key in self.all - {"protocol"})
        paths += "ios_full=" + str("ios_full" in affected).lower() + "\n"
        paths += "tailcat_integration=" + str(tailcat_integration).lower() + "\n"
        with patch.dict(scope, api=api or self.api_data.__getitem__), \
                patch.object(proof, "git", return_value=checkout), \
                patch.object(proof, "changes_policy", return_value=False), \
                patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0)), \
                patch.object(subprocess, "check_output", return_value=paths):
            return ci["plan"](self.event, MERGE)

    def plan(self, parents=(BASE, HEAD), api=None, affected=None, tailcat_integration=True):
        return self.plan_state(parents, api, affected, tailcat_integration)[:2]

    def test_transient_query_and_empty_result(self):
        path = f"commits/{MERGE}/pulls"
        with patch.object(scope["time"], "sleep") as sleep, patch.object(
                subprocess, "check_output", side_effect=[OSError(), b"[]", b"[{}]"]) as query:
            self.assertEqual(ci["api"](path), [{}])
            self.assertEqual([args[0][0] for args in sleep.call_args_list], [1, 3])
            self.assertEqual(query.call_args.args[0], [
                "gh", "api", "--hostname", "github.com", "--method", "GET",
                f"/repos/{proof.REPO}/{path}"])

    def test_query_exhaustion_redacts_and_runs_checks(self):
        with patch.object(scope["time"], "sleep"), patch.object(
                subprocess, "check_output", side_effect=OSError("private detail")) as query:
            with self.assertRaisesRegex(ci["QueryError"], "^pulls-query-error$"):
                ci["api"](f"commits/{MERGE}/pulls")
            self.assertEqual(query.call_count, 3)

        def unavailable(path):
            raise ci["QueryError"]("pulls-query-error")

        self.assertEqual(self.plan(api=unavailable), (self.all, set()))

    def test_exact_merge_and_partial_scope(self):
        self.assertEqual(self.plan(), (self.all, self.all))
        self.assertEqual(self.plan(affected={"ios"}), ({"protocol", "ios"}, {"protocol", "ios"}))

    def test_full_reuse_requires_both_workflows_and_all_evidence(self):
        def reused():
            return "ios" in self.plan(affected={"ios", "ios_full"})[1]
        self.jobs["iOS / conversation-regressions"]["conclusion"] = "skipped"
        self.assertFalse(reused())
        full = []
        for name in ("apple-route / verify", "apple-verdict", "Full MimiRemoteTests"):
            job = dict(self.jobs["PR Gate"], name=f"iOS Full Tests / {name}")
            full.append(job)
            self.api_data["actions/runs/45/jobs?filter=latest&per_page=100"]["jobs"].append(job)
            self.api_data["actions/runs/45/jobs?filter=latest&per_page=100"]["total_count"] += 1
        self.assertFalse(reused())
        self.run_info["referenced_workflows"].append(dict(
            ref="refs/pull/4/merge", sha=TESTED,
            path=f"{proof.REPO}/.github/workflows/ios-full-tests.yml@{TESTED}"))
        self.assertTrue(reused())
        for job in full:
            for result in ("failure", "skipped", "cancelled", ""):
                with patch.dict(job, conclusion=result):
                    self.assertFalse(reused())
        for job in ci["APPLE_TESTS"]["ios"]:
            self.jobs[f"iOS / {job}"]["conclusion"] = "skipped"
        full[-1]["conclusion"] = "skipped"
        for lane in ("ios", "ios_ui", "full"):
            self.assertFalse(reused())
            self.statuses.append(dict(context=proof.context(lane), creator=REPO["owner"],
                                      created_at=self.now, state="success",
                                      description=proof.description(BASE, HEAD, TREE, lane)))
        self.assertTrue(reused())

    def test_ineligible_or_unavailable(self):
        for target, key, invalid in [
            (self.event, "forced", True), (self.event, "before", HEAD),
            (self.pr, "merge_commit_sha", TESTED), (self.pr, "user", {"id": 11}),
            (self.pr["head"], "repo", dict(REPO, id=1)), (self.pr["head"], "ref", "other"),
            (self.run_info, "head_sha", BASE), (self.run_info, "conclusion", "failure"),
            (self.run_info, "updated_at", "2000-01-01T00:00:00Z"),
            (self.run_info, "event", "workflow_dispatch"), (self.run_info, "path", "other.yml"),
            (self.tested, "tree", {"sha": BASE}), (self.tested["parents"][0], "sha", HEAD),
            (self.tested["parents"][1], "sha", BASE), (self.jobs["PR Gate"], "conclusion", "skipped"),
            (self.jobs["PR Gate"], "run_attempt", 1), (self.jobs["PR Gate"], "run_id", 46),
            (self.run_info["referenced_workflows"][0], "ref", "refs/pull/5/merge"),
        ]:
            with self.subTest(key=key), patch.dict(target, {key: invalid}):
                self.assertEqual(self.plan(), (self.all, set()))
        for parents in [(BASE,), (HEAD, BASE), (BASE, HEAD, MERGE)]:
            self.assertEqual(self.plan(parents), (self.all, set()))
        self.assertEqual(self.plan(api=lambda _: {}), (self.all, set()))
        self.assertEqual(self.plan(api=lambda _: {}, affected={"go"}), ({"go", "protocol"}, set()))

    def test_missing_or_unsuccessful_job_only_repeats_its_own_workflow(self):
        for key, (_, prefix, jobs) in ci["WORKFLOWS"].items():
            for name in jobs + ci["APPLE_TESTS"].get(key, []):
                for result in ("cancelled", "failure", "skipped", None):
                    with self.subTest(name=name, result=result), patch.dict(
                            self.jobs[f"{prefix} / {name}"], conclusion=result):
                        self.assertEqual(self.plan(), (self.all, self.all - {key}))

    def test_tailcat_integration_scope_must_match_expected_skip(self):
        tailcat = self.jobs["iOS / Tailcat integration (Linux)"]
        tailcat["conclusion"] = "skipped"
        self.assertEqual(self.plan(tailcat_integration=True), (self.all, self.all - {"ios"}))
        self.assertEqual(self.plan(tailcat_integration=False), (self.all, self.all))
        tailcat["conclusion"] = "success"
        self.assertEqual(self.plan(tailcat_integration=True), (self.all, self.all))
        self.assertEqual(self.plan(tailcat_integration=False), (self.all, self.all - {"ios"}))
        for result in ("failure", "cancelled", "timed_out", None):
            tailcat["conclusion"] = result
            self.assertEqual(self.plan(tailcat_integration=True), (self.all, self.all - {"ios"}))
            self.assertEqual(self.plan(tailcat_integration=False), (self.all, self.all - {"ios"}))
        tailcat["conclusion"] = "success"
        self.assertIs(self.plan_state(tailcat_integration=False)[3], False)
        self.assertIs(self.plan_state(tailcat_integration=True)[3], True)

    def test_projected_reuse_cannot_mask_tailcat_integration(self):
        full = []
        for name in ("apple-route / verify", "apple-verdict", "Full MimiRemoteTests"):
            job = dict(self.jobs["PR Gate"], name=f"iOS Full Tests / {name}")
            full.append(job)
            self.api_data["actions/runs/45/jobs?filter=latest&per_page=100"]["jobs"].append(job)
            self.api_data["actions/runs/45/jobs?filter=latest&per_page=100"]["total_count"] += 1
        self.run_info["referenced_workflows"].append(dict(
            ref="refs/pull/4/merge", sha=TESTED,
            path=f"{proof.REPO}/.github/workflows/ios-full-tests.yml@{TESTED}"))
        for job in ci["APPLE_TESTS"]["ios"]:
            self.jobs[f"iOS / {job}"]["conclusion"] = "skipped"
        full[-1]["conclusion"] = "skipped"
        for lane in ("ios_ui", "full"):
            self.statuses.append(dict(context=proof.context(lane), creator=REPO["owner"],
                                      created_at=self.now, state="success",
                                      description=proof.description(BASE, HEAD, TREE, lane)))
        self.jobs["iOS / Tailcat integration (Linux)"]["conclusion"] = "skipped"
        self.assertNotIn("ios", self.plan(affected={"ios", "ios_full"}, tailcat_integration=True)[1])
        self.assertIn("ios", self.plan(affected={"ios", "ios_full"}, tailcat_integration=False)[1])
        self.jobs["iOS / Tailcat integration (Linux)"]["conclusion"] = "success"
        self.assertIn("ios", self.plan(affected={"ios", "ios_full"}, tailcat_integration=True)[1])
        self.assertNotIn("ios", self.plan(affected={"ios", "ios_full"}, tailcat_integration=False)[1])

    def test_studio_records_must_still_be_valid(self):
        for job in ci["APPLE_TESTS"]["ios"]:
            self.jobs[f"iOS / {job}"]["conclusion"] = "skipped"
        for job, (_, delegated) in ci["GO_STEPS"].items():
            for step in self.jobs[f"Go and release / {job}"]["steps"]:
                if step["name"] in delegated:
                    step["conclusion"] = "skipped"
        self.assertEqual(self.plan()[1], self.all - {"go", "ios"})
        for lane in ("linux_go", "ios"):
            self.statuses.append(dict(context=proof.context(lane), creator=REPO["owner"],
                                      created_at=self.now, state="success",
                                      description=proof.description(BASE, HEAD, TREE, lane)))
        self.assertEqual(self.plan()[1], self.all)
        self.statuses.insert(0, dict(self.statuses[-1], state="failure"))
        self.assertEqual(self.plan()[1], self.all - {"ios"})
        steps = self.jobs["Go and release / verify-windows"]["steps"]
        next(s for s in steps if s["name"] == "Test")["conclusion"] = "skipped"
        self.assertEqual(self.plan()[1], self.all - {"go", "ios"})


class Scope(unittest.TestCase):
    def test_trigger_only_vs_actual_job_and_mixed_source(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "scripts").mkdir()
            shutil.copy("scripts/ci-pr-scope.sh", root / "scripts")
            path = root / ".github/workflows/ios-ci.yml"
            path.parent.mkdir(parents=True)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "user.name=CI", "-c", "user.email=ci@example.invalid",
                     "-c", "commit.gpgsign=false", *args], cwd=root, text=True).strip()

            def commit(data):
                path.write_text(data)
                git("add", ".")
                git("commit", "-qm", "fixture")
                return git("rev-parse", "HEAD")

            def selected():
                result = subprocess.check_output(
                    ["bash", "scripts/ci-pr-scope.sh", "--base", base, "--head", "HEAD"], cwd=root, text=True)
                return {line.split("=")[0] for line in result.splitlines() if line.endswith("=true")}

            git("init", "-q")
            filters = "  push:\n    branches:\n      - main\n    paths:\n      - scripts/check-source-size.sh\n"
            data = "on:\n  workflow_call:\n" + filters + "jobs:\n  test:\n    runs-on: macos-26\n"
            base = commit(data)
            commit(data.replace("check-source-size", "other"))
            self.assertEqual(selected(), set())
            commit(data.replace(filters, ""))
            self.assertEqual(selected(), set())
            (root / "go.mod").write_text("module example.invalid/example\n")
            commit(data.replace(filters, ""))
            self.assertEqual(selected(), {"go", "darwin_go"})
            commit(data.replace(filters, "").replace("macos-26", "macos-latest"))
            self.assertEqual(selected(), {"ios", "go", "darwin_go", "tailcat_integration"})


if __name__ == "__main__":
    unittest.main()
