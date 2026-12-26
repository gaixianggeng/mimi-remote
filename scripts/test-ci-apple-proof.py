#!/usr/bin/env python3
"""Offline tests. No repository, credentials, command execution or network required."""
import importlib.util
import io
import json
import subprocess
import unittest
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import mock_open, patch

spec = importlib.util.spec_from_file_location("proof", Path(__file__).with_name("ci-apple-proof.py"))
proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proof)

BASE, HEAD, TREE, MERGE = (s * 40 for s in "abcd")
OWNER = 12345
REPO = {"full_name": "gaixianggeng/mimi-remote", "id": 98765, "owner": {"id": OWNER}}
DIGEST = "v1 75b414974a7fb74224441f665bd7b3d056ae9f2fec5b61d0d6017487c859ae2e"


class AppleProofTests(unittest.TestCase):
    def setUp(self):
        self.pr = {
            "user": {"id": OWNER}, "merge_commit_sha": MERGE, "state": "open",
            "base": {"repo": REPO, "ref": "main", "sha": BASE},
            "head": {"repo": REPO, "sha": HEAD},
        }
        self.event = {"repository": REPO, "pull_request": self.pr}
        self.env = {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_EVENT_PATH": "fake.json",
                    "GITHUB_SHA": MERGE, "GITHUB_REPOSITORY": proof.REPO}
        self.parents = [MERGE, BASE, HEAD]
        self.tree = TREE
        self.deltas = {}
        self.prs = []
        self.now = datetime.now(timezone.utc).replace(microsecond=0)
        self.status = {"context": "Studio Apple / ios", "creator": {"id": OWNER},
                       "state": "success", "description": DIGEST,
                       "created_at": self.now.strftime("%Y-%m-%dT%H:%M:%SZ")}
        self.statuses = [self.status]
        self.commands = []
        self.files = {}

    def fake_command(self, args, **kwargs):
        self.commands.append(args)
        if args[0] == "git":
            if "rev-list" in args:
                return " ".join(self.parents).encode()
            if "rev-parse" in args and args[-1] == "HEAD^{tree}":
                return self.tree.encode()
            if "diff" in args and "--no-renames" in args and "-z" in args:
                return self.deltas.get(args[-2], b"ios/work.swift\0")
            if "show" in args:
                return self.files.get(args[-1], b"")
        if args[:6] == ("gh", "api", "--hostname", "github.com", "--method", "GET"):
            if args[6] == f"/repos/{proof.REPO}/pulls/17":
                return json.dumps(self.live_pr).encode()
            prefix = f"/repos/{proof.REPO}/commits/"
            if args[6] == prefix + HEAD + "/statuses?per_page=100":
                return json.dumps(self.statuses).encode()
            if args[6] == prefix + MERGE + "/pulls?per_page=100":
                return json.dumps(self.prs).encode()
        raise AssertionError("unexpected command")

    def expect(self, route="hosted", lane="ios", error=None, diagnostic=""):
        out, err = io.StringIO(), io.StringIO()
        with patch.dict(proof.os.environ, self.env, clear=True), \
                patch("builtins.open", mock_open(read_data=json.dumps(self.event))), \
                patch.object(proof.subprocess, "check_output", side_effect=error or self.fake_command), \
                redirect_stdout(out), redirect_stderr(err):
            proof.main(["--lane", lane])
        self.assertEqual(out.getvalue(), f"route={route}\n")
        self.assertEqual(err.getvalue(), diagnostic)

    def push(self):
        self.env["GITHUB_EVENT_NAME"] = "push"
        self.event = {"repository": REPO, "ref": "refs/heads/main", "before": BASE, "after": MERGE}
        self.prs = [dict(self.pr, state="closed", merged_at="2026-12-17T00:00:00Z")]

    def test_digest_cli_uses_exact_wire_encoding(self):
        out = io.StringIO()
        with redirect_stdout(out), patch.object(proof, "output") as command:
            proof.main(["--digest", BASE, HEAD, TREE, "ios"])
        self.assertEqual(out.getvalue(), DIGEST + "\n")
        command.assert_not_called()
        self.status["description"] = "v1 897e811d2b74cd52396b18098398ece7492782678a25c78b7ded64762ecf9ae4"
        self.expect("hosted")
        for bad in [(BASE.upper(), HEAD, TREE, "ios"), (BASE, HEAD, TREE, "windows")]:
            with self.assertRaises(ValueError):
                proof.description(*bad)

    def test_positive_pr_and_each_lane(self):
        for lane in ("ios", "ios_ui", "darwin_go", "macos", "full", "tailcat"):
            self.status["context"] = "Studio Apple / " + lane
            self.status["description"] = proof.description(BASE, HEAD, TREE, lane)
            self.expect("studio", lane)
        self.assertFalse(any("pulls?" in cmd[-1] for cmd in self.commands))

    def test_linux_go_binds_targets_and_both_events(self):
        self.status.update(context="Studio Go / linux",
                           description=proof.description(BASE, HEAD, TREE, "linux_go"))
        self.expect("studio", "linux_go")
        self.expect("hosted", "darwin_go")
        self.push()
        self.expect("studio", "linux_go")
        with patch.object(proof, "GO_TARGETS", "other"):
            self.expect("hosted", "linux_go")
        self.deltas[f"{BASE}...{HEAD}"] = b"scripts/ci-apple-go.sh\0"
        self.expect("studio", "linux_go")

    def test_only_exact_latest_success(self):
        self.statuses = [{"context": "other"}, self.status]
        self.expect("studio")
        for change in ({"state": "failure"}, {"state": "pending"}, {"state": "error"},
                       {"creator": {"id": OWNER + 1}}, {"creator": None},
                       {"description": DIGEST.upper()}, {"description": DIGEST + " "},
                       {"description": proof.description(BASE, HEAD, TREE, "macos")},
                       {"description": proof.description(HEAD, BASE, TREE, "ios")},
                       {"context": "studio apple / IOS"}, {"created_at": "not-a-time"}):
            with self.subTest(change=change):
                self.statuses = [dict(self.status, **change), self.status]
                self.expect()
        for invalid in ([], {}, [None], [{"context": "other"}]):
            self.statuses = invalid
            self.expect()

    def test_timestamp_bounds(self):
        for offset, allowed in ((0, True), (-604800, True), (-604801, False), (1, False)):
            self.status["created_at"] = (self.now + timedelta(seconds=offset)).strftime("%Y-%m-%dT%H:%M:%SZ")
            self.assertEqual(proof.current_success(self.statuses, OWNER, "ios", DIGEST, self.now), allowed)

    def test_pr_identity_and_destination(self):
        for change in ({"user": {"id": OWNER + 1}}, {"merge_commit_sha": BASE},
                       {"base": dict(self.pr["base"], ref="release")},
                       {"base": dict(self.pr["base"], sha=HEAD)},
                       {"head": dict(self.pr["head"], sha=BASE)},
                       {"head": dict(self.pr["head"], repo=dict(REPO, id=1))},
                       {"head": dict(self.pr["head"], repo=dict(REPO, full_name="other/fork"))}):
            self.event["pull_request"] = dict(self.pr, **change)
            self.expect()
        self.event["pull_request"] = self.pr
        self.env["GITHUB_REPOSITORY"] = "other/repo"
        self.expect()

    def test_pending_merge_metadata_requires_verified_checkout(self):
        self.pr["merge_commit_sha"] = None
        self.expect("studio")
        self.parents = [MERGE, BASE, TREE]
        self.expect()

    def stale_event(self):
        self.pr["number"] = 17
        self.live_pr = dict(self.pr)
        self.event.update(action="synchronize", number=17)
        self.pr["merge_commit_sha"] = "e" * 40

    def test_synchronize_reconciles_stale_merge_using_fixed_repo(self):
        self.stale_event()
        self.pr["url"] = "https://example.invalid/ignored"
        self.expect("studio")
        self.assertEqual([cmd[-1] for cmd in self.commands if cmd[0] == "gh"], [
            f"/repos/{proof.REPO}/pulls/17", f"/repos/{proof.REPO}/commits/{HEAD}/statuses?per_page=100"
        ])
        self.tree = BASE
        self.expect()
        self.tree = TREE
        self.status["state"] = "failure"
        self.expect()

    def test_synchronize_rejects_changed_or_unavailable_live_pr(self):
        self.stale_event()
        original = self.live_pr
        for change in ({"number": 18}, {"state": "closed"}, {"user": {"id": OWNER + 1}},
                       {"merge_commit_sha": None}, {"merge_commit_sha": HEAD},
                       {"base": dict(self.pr["base"], sha=TREE)},
                       {"base": dict(self.pr["base"], ref="other")},
                       {"head": dict(self.pr["head"], sha=TREE)},
                       {"head": dict(self.pr["head"], repo=dict(REPO, id=42))}):
            with self.subTest(change=change):
                self.live_pr = dict(original, **change)
                self.expect()
        self.live_pr = []
        self.expect()
        self.assertFalse(any("statuses?" in cmd[-1] for cmd in self.commands))

    def test_synchronize_never_uses_live_pr_to_override_invalid_event(self):
        self.stale_event()
        for update in ({"number": True}, {"number": "17"}, {"number": 18}, {"action": "opened"},
                       {"pull_request": dict(self.pr, merge_commit_sha="invalid")},
                       {"pull_request": dict(self.pr, user={"id": OWNER + 1})},
                       {"pull_request": dict(self.pr, head=dict(self.pr["head"], sha=BASE))}):
            with patch.dict(self.event, update):
                self.expect()
        self.parents = [MERGE, HEAD, BASE]
        self.expect()
        self.assertFalse(any(cmd[0] == "gh" for cmd in self.commands))

    def test_actions_only_emits_fixed_diagnostics(self):
        self.env["GITHUB_ACTIONS"] = "true"
        self.stale_event()
        self.expect("studio", diagnostic="Apple CI: refreshed-pr-match\n")
        with patch.object(proof, "live_pr_matches", side_effect=OSError("private diagnostic")):
            self.expect(diagnostic="Apple CI: pr-refresh-error\n")
        self.live_pr["state"] = "closed"
        self.expect(diagnostic="Apple CI: pr-refresh-mismatch\n")
        self.pr["merge_commit_sha"] = MERGE
        with patch.object(proof, "api", side_effect=ValueError("private diagnostic")):
            self.expect(diagnostic="Apple CI: status-query-error\n")
        self.statuses = []
        self.expect(diagnostic="Apple CI: no-matching-status\n")
        self.expect(error=OSError("private diagnostic"), diagnostic="Apple CI: verification-error\n")

    def test_push_checks_real_merge_and_never_refreshes_an_event_pr(self):
        self.env["GITHUB_ACTIONS"] = "true"
        self.push()
        with patch.object(proof, "live_pr_matches") as refresh:
            self.expect("studio")
            self.prs[0]["merge_commit_sha"] = HEAD
            self.expect(diagnostic="Apple CI: no-matching-merged-pr\n")
            with patch.object(proof, "api", side_effect=OSError("private diagnostic")):
                self.expect(diagnostic="Apple CI: merged-pr-query-error\n")
            refresh.assert_not_called()

    def test_ci_verification_changes_can_reuse_studio_status(self):
        self.env["GITHUB_ACTIONS"] = "true"
        self.stale_event()
        self.deltas[f"{BASE}..{MERGE}"] = b"scripts/ci-apple-proof.py\0"
        self.expect("studio", diagnostic="Apple CI: refreshed-pr-match\n")

    def test_snapshot_baselines_and_full_harness_can_reuse_studio_full(self):
        self.statuses.append(dict(self.status, context="Studio Apple / full",
                                  description=proof.description(BASE, HEAD, TREE, "full")))
        for revision in (f"{BASE}...{HEAD}", f"{BASE}..{MERGE}"):
            for path in (b"ios/MimiRemote/Tests/MimiRemoteTests/__Snapshots__/UI/home.png",
                         b"scripts/ios-test-inventory.py", b"scripts/test-ios-full-suite.sh"):
                self.deltas = {revision: path + b"\0"}
                self.expect("studio", "full")
                self.expect("studio", "ios")

    def test_non_merge_reversed_parents_and_tree_mismatch(self):
        for parents in ([MERGE, BASE], [MERGE, BASE, HEAD, TREE], [MERGE, HEAD, BASE], [TREE, BASE, HEAD]):
            self.parents = parents
            self.expect()
        self.parents = [MERGE, BASE, HEAD]
        self.tree = BASE
        self.expect()

    def test_known_workflows_and_ci_scripts_can_reuse_studio(self):
        with patch.object(proof, "_workflow_signature", side_effect=lambda data, jobs: data):
            for revision in (f"{BASE}...{HEAD}", f"{BASE}..{MERGE}"):
                for path in (b".github/workflows/ios-ci.yml", b".github/workflows/ios-full-tests.yml",
                             b".github/workflows/macos-ci.yml", b".github/workflows/darwin-go.yml",
                             b".github/workflows/tailcat-desktop.yml", b".github/workflows/go-ci.yml",
                             b".github/workflows/pr-gate.yml", b".github/workflows/main-ci.yml",
                             b".github/workflows/windows-ci.yml", b".github/workflows/nightly.yml",
                             b".github/workflows/docs-ci.yml", b".github/pull_request_template.md",
                             b".github/ISSUE_TEMPLATE/bug_report.yml"):
                    self.deltas = {revision: b"other\nfile\0" + path + b"\0"}
                    self.expect("studio")
                for path in (b"scripts/ci-apple-proof.py",
                             b"scripts/studio-run", b"scripts/ci-ios-cache-keys.sh", b"scripts/ci-pr-scope.sh", b"scripts/check-pr-gate.sh",
                             b"scripts/ios-device-gui-handoff-macos.sh", b"scripts/test-ci-apple-trial.py"):
                    self.deltas = {revision: b"other\nfile\0" + path + b"\0"}
                    self.expect("studio")

    def test_route_shared_action_and_unknown_github_stay_hosted(self):
        for revision in (f"{BASE}...{HEAD}", f"{BASE}..{MERGE}"):
            for path in (b".github/workflows/ios.yml", b".GITHUB/action", b".github",
                         b".github/workflows/apple-route.yml", b".github/workflows/new.yml",
                         b".github/actions/setup-ios-simulator/action.yml"):
                self.deltas = {revision: b"other\nfile\0" + path + b"\0"}
                self.expect()

    def test_github_policy_allows_known_workflows_and_scopes_remaining_blocks(self):
        for lane in proof.LANES:
            self.statuses.append(dict(self.status, context=proof.context(lane),
                                      description=proof.description(BASE, HEAD, TREE, lane)))
        with patch.object(proof, "_workflow_signature", side_effect=lambda data, jobs: data):
            for safe in (b".github/workflows/windows-ci.yml", b".github/workflows/nightly.yml",
                         b".github/workflows/docs-ci.yml", b".github/workflows/ios-ci.yml",
                         b".github/workflows/ios-full-tests.yml", b".github/workflows/macos-ci.yml",
                         b".github/workflows/darwin-go.yml", b".github/workflows/tailcat-desktop.yml",
                         b".github/workflows/go-ci.yml", b".github/workflows/pr-gate.yml",
                         b".github/workflows/main-ci.yml", b".github/pull_request_template.md",
                         b".github/ISSUE_TEMPLATE/bug_report.yml"):
                self.deltas = {f"{BASE}...{HEAD}": safe + b"\0"}
                for lane in ("ios", "ios_ui", "full", "macos", "linux_go", "darwin_go", "tailcat"):
                    self.expect("studio", lane)
            # Studio 不执行 setup-ios-simulator Action，修改它只让 iOS 相关 lane 走托管。
            self.deltas = {f"{BASE}...{HEAD}": b".github/actions/setup-ios-simulator/action.yml\0"}
            for lane in ("ios", "ios_ui", "full"):
                self.expect("hosted", lane)
            self.expect("studio", "macos")
            self.expect("studio", "linux_go")
            # apple-route.yml 是信任入口，改动时全盘回退托管。
            self.deltas = {f"{BASE}...{HEAD}": b".github/workflows/apple-route.yml\0"}
            for lane in ("ios", "ios_ui", "full", "macos", "linux_go", "darwin_go", "tailcat"):
                self.expect("hosted", lane)
            with patch.object(proof.subprocess, "check_output", side_effect=self.fake_command):
                self.deltas = {f"{BASE}...{HEAD}": b".github/workflows/ios-full-tests.yml\0"}
                self.assertFalse(proof.changes_policy(BASE, HEAD, MERGE))
                self.assertFalse(proof.changes_policy(BASE, HEAD, MERGE, "full"))
                self.assertFalse(proof.changes_policy(BASE, HEAD, MERGE, "ios_ui"))
                self.deltas = {f"{BASE}...{HEAD}": b".github/workflows/pr-gate.yml\0"}
                self.assertFalse(proof.changes_policy(BASE, HEAD, MERGE))
                self.deltas = {f"{BASE}...{HEAD}": b".github/actions/setup-ios-simulator/action.yml\0"}
                self.assertFalse(proof.changes_policy(BASE, HEAD, MERGE))
                self.assertTrue(proof.changes_policy(BASE, HEAD, MERGE, "ios_ui"))
                self.assertFalse(proof.changes_policy(BASE, HEAD, MERGE, "macos"))
                self.deltas = {f"{BASE}...{HEAD}": b".github/workflows/apple-route.yml\0"}
                self.assertTrue(proof.changes_policy(BASE, HEAD, MERGE))

    def test_covered_workflow_job_changes_defer_only_their_lanes(self):
        for lane in proof.LANES:
            self.statuses.append(dict(self.status, context=proof.context(lane),
                                      description=proof.description(BASE, HEAD, TREE, lane)))
        for path, blocked, unaffected in (
            (b".github/workflows/ios-ci.yml", ("ios", "ios_ui"), "macos"),
            (b".github/workflows/ios-full-tests.yml", ("full",), "ios"),
            (b".github/workflows/macos-ci.yml", ("macos",), "ios"),
            (b".github/workflows/darwin-go.yml", ("darwin_go",), "ios"),
            (b".github/workflows/tailcat-desktop.yml", ("tailcat",), "ios"),
            (b".github/workflows/go-ci.yml", ("linux_go",), "ios"),
        ):
            self.files[f"{BASE}:{path.decode()}"] = b"base"
            self.files[f"{MERGE}:{path.decode()}"] = b"changed"
            self.deltas = {f"{BASE}...{HEAD}": path + b"\0"}
            with patch.object(proof, "_workflow_signature", side_effect=lambda data, jobs: data):
                for lane in blocked:
                    self.expect("hosted", lane)
                self.expect("studio", unaffected)

    def test_workflow_signature_tracks_only_replaced_jobs(self):
        ios_path = b".github/workflows/ios-ci.yml"
        _, jobs = proof.WORKFLOW_JOBS[ios_path]
        base = Path(".github/workflows/ios-ci.yml").read_bytes()
        self.assertEqual(proof._workflow_signature(base, jobs),
                         proof._workflow_signature(base + b"\n# formatting\n", jobs))
        non_covered = base.replace(b"Check localization fixtures and App Store metadata",
                                   b"Check localization fixtures and App Store metadata changed")
        self.assertNotEqual(non_covered, base)
        self.assertEqual(proof._workflow_signature(base, jobs),
                         proof._workflow_signature(non_covered, jobs))
        covered = base.replace(b"Run core regressions", b"Run core regressions changed")
        self.assertNotEqual(covered, base)
        self.assertNotEqual(proof._workflow_signature(base, jobs),
                            proof._workflow_signature(covered, jobs))
        macos_path = b".github/workflows/macos-ci.yml"
        _, macos_jobs = proof.WORKFLOW_JOBS[macos_path]
        macos = Path(".github/workflows/macos-ci.yml").read_bytes()
        changed_env = macos.replace(b"bash ./scripts/test-macos-app.sh",
                                    b"ENV_CHANGED=1 bash ./scripts/test-macos-app.sh")
        self.assertNotEqual(proof._workflow_signature(macos, macos_jobs),
                            proof._workflow_signature(changed_env, macos_jobs))

    def test_merged_push_and_unrelated_pr(self):
        self.push()
        self.expect("studio")
        merged = self.prs[0]
        for change in ({"user": {"id": OWNER + 1}}, {"merged_at": None}, {"state": "open"},
                       {"merge_commit_sha": HEAD}, {"head": dict(merged["head"], sha=TREE)},
                       {"base": dict(merged["base"], ref="release")}):
            self.prs = [dict(merged, **change)]
            self.expect()
        self.prs = []
        self.expect()

    def test_push_must_match_single_main_merge(self):
        self.push()
        event = self.event
        for change in ({"ref": "refs/heads/topic"}, {"before": HEAD}, {"after": HEAD}, {"forced": True}):
            self.event = dict(event, **change)
            self.expect()

    def test_manual_release_or_unknown_lane_never_query(self):
        self.expect(lane="windows")
        for name in ("workflow_dispatch", "schedule", "pull_request_target", "workflow_call"):
            self.env["GITHUB_EVENT_NAME"] = name
            self.expect()
        self.assertFalse(self.commands)

    def test_errors_do_not_reveal_diagnostics(self):
        self.expect(error=OSError("private diagnostic"))
        self.expect(error=subprocess.TimeoutExpired("private diagnostic", 1))
        with patch.object(proof, "api", side_effect=ValueError("private diagnostic")):
            self.expect()


if __name__ == "__main__":
    unittest.main()
