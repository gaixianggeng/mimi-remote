"""Offline checks. Never invoke a real signer or external API."""
import importlib.util
import json
import os
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import Mock, call, patch

spec = importlib.util.spec_from_file_location("nightly", Path(__file__).with_name("ios_testflight_nightly.py"))
nightly = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nightly)
HEAD = "a" * 40
OLD = "b" * 40


class ReleasePlanTest(unittest.TestCase):
    def test_release_only_english_smoke(self):
        trial = runpy.run_path(str(Path(__file__).with_name("ci-apple-trial.py")))
        workflows = Path(__file__).resolve().parents[1] / ".github/workflows"
        with patch.dict(trial["workflow"].__globals__, WORKFLOWS=workflows):
            jobs = nightly.release_jobs(trial)
            self.assertNotIn("english", [j[0] for j in trial["ios_jobs"]()])
            trial["extract_step"] = Mock(return_value="true")
            with self.assertRaisesRegex(RuntimeError, "release smoke"):
                nightly.release_jobs(trial)
        self.assertEqual([j[0] for j in jobs], ["preflight", "localization", "core", "english", "image"])
        self.assertEqual(jobs[3][2], "bash ./scripts/test-ios-localization-smoke.sh")

    def test_failed_english_stops_before_signing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "results").mkdir()
            trial = {"configure": Mock(return_value={}), "execute": Mock(side_effect=[0, 1]),
                     "counts": Mock(return_value=[])}
            jobs = [("core", 60, "suite"), ("english", 60, "smoke"), ("image", 60, "ui")]
            with patch.object(nightly, "CI", root), patch.object(nightly, "RUNS", root), \
                    patch.object(nightly, "checkout", return_value=HEAD), \
                    patch.object(nightly, "hosted", return_value=None), \
                    patch.object(nightly, "notes", return_value="internal"), \
                    patch.object(nightly, "release") as release, patch.object(nightly, "event"), \
                    patch.object(nightly, "release_jobs", return_value=jobs), \
                    patch.object(runpy, "run_path", return_value=trial):
                with self.assertRaisesRegex(RuntimeError, "failed english"):
                    nightly.run(False)
            release.assert_called_once_with(root / HEAD, "check")
            self.assertEqual(trial["execute"].call_args_list[-1], call("smoke", 60, "core"))
            stages = json.loads((root / HEAD / "summary.json").read_text())["stages"]
            self.assertEqual([(s["name"], s["exit"]) for s in stages], [("core", 0), ("english", 1)])


class StudioTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.state = self.root / HEAD
        self.state.mkdir()

        def replace(name, **kwargs):
            p = patch.object(nightly, name, **kwargs)
            self.addCleanup(p.stop)
            return p.start()

        replace("RUNS", new=self.root)
        replace("CI", new=self.root)
        replace("event")
        replace("checkout", return_value=HEAD)
        replace("notes", return_value="internal")
        self.actions = replace("actions", return_value=[])
        self.external = replace("external")
        self.release = replace("release")
        self.tests = replace("regressions")
        self.trust = replace("trusted")

    def test_schedule(self):
        agent = nightly.plist()
        self.assertEqual(agent["StartCalendarInterval"], {"Hour": 2, "Minute": 30})
        self.assertEqual(agent["ProgramArguments"][-1], "--run")
        self.assertNotIn("RunAtLoad", agent)
        self.assertNotIn("KeepAlive", agent)
        self.assertNotEqual(agent.get("ProcessType"), "Background")

    def test_check_only(self):
        nightly.run(True)
        self.release.assert_called_once_with(self.state, "check")
        self.tests.assert_not_called()

    def test_success_and_duplicate(self):
        nightly.run(False)
        self.assertEqual(self.release.call_args_list, [call(self.state, "check"), call(self.state, "upload")])
        self.assertEqual((self.state / "notes").read_text(), "internal")
        (self.state / "verified").write_text("done")
        nightly.run(False)
        self.tests.assert_called_once()
        self.assertEqual(self.release.call_count, 2)
        self.external.assert_called_once_with(self.state, False)

    def test_failed_xctest_no_signing(self):
        self.tests.side_effect = ValueError()
        with self.assertRaises(ValueError):
            nightly.run(False)
        self.release.assert_called_once_with(self.state, "check")

    def test_head_changed_before_signing(self):
        self.trust.side_effect = RuntimeError()
        with self.assertRaises(RuntimeError):
            nightly.run(False)
        self.release.assert_called_once_with(self.state, "check")

    def test_ambiguous_upload_blocks_even_later_head(self):
        (self.state / "attempt").write_text("1.0 123")
        for sha in (HEAD, OLD):
            with self.assertRaisesRegex(RuntimeError, "uncertain"):
                nightly.decision(sha, None)

    def test_accepted_reuses_original_notes_and_build(self):
        (self.state / "accepted").write_text("1.0 123")
        (self.state / "notes").write_text("original")
        nightly.run(False)
        self.assertEqual(self.release.call_args_list, [call(self.state, "check"), call(self.state, "resume")])
        self.assertEqual((self.state / "notes").read_text(), "original")
        self.tests.assert_not_called()
        self.external.assert_called_once_with(self.state, False)
        with self.assertRaisesRegex(RuntimeError, "pending"):
            nightly.decision(OLD, None)

    def test_external_resume_after_main_moves(self):
        old = self.root / OLD
        old.mkdir()
        (old / "accepted").write_text("1.0 123")
        (old / "notes").write_text("original")
        (old / "verified").write_text("done")
        marker = old / "external"
        marker.write_text("queued")
        with patch.object(nightly, "git", return_value=f"{HEAD}\n{OLD}"), \
                patch.object(nightly, "ios_changed", return_value=False):
            nightly.run(True)
            self.external.assert_called_once_with(old, True)
            nightly.run(False)
            self.external.assert_called_with(old, False)
            marker.write_text("testing")
            nightly.run(False)
        self.assertEqual(self.external.call_count, 2)
        self.release.assert_not_called()
        self.tests.assert_not_called()

    def test_failed_old_review_does_not_prevent_new_nightly(self):
        old = self.root / OLD
        old.mkdir()
        (old / "accepted").write_text("1.0 123")
        (old / "notes").write_text("original")
        (old / "verified").write_text("done")
        (old / "external").write_text("pending")
        self.external.side_effect = [RuntimeError(), None]
        with patch.object(nightly, "git", return_value=f"{HEAD}\n{OLD}"), \
                patch.object(nightly, "ios_changed", return_value=True):
            with self.assertRaisesRegex(RuntimeError, "previous external"):
                nightly.run(False)
        self.release.assert_called_with(self.state, "upload")
        self.external.assert_called_with(self.state, False)

    def test_bad_receipt(self):
        (self.state / "accepted").write_text("incomplete")
        with self.assertRaisesRegex(RuntimeError, "receipt"):
            nightly.run(False)
        self.release.assert_not_called()

    def test_skip_before_signing_does_not_create_a_new_receipt(self):
        self.state.rmdir()
        old = self.root / OLD
        old.mkdir()
        (old / "accepted").write_text("1.0 123")
        (old / "verified").write_text("done")
        with patch.object(nightly, "git", return_value=f"{HEAD}\n{OLD}"), \
                patch.object(nightly, "ios_changed", return_value=False) as changed:
            nightly.run(False)
        changed.assert_called_once_with(OLD, HEAD)
        self.assertFalse(self.state.exists())
        self.release.assert_not_called()
        self.tests.assert_not_called()

    def test_latest_verified_release_wins_over_older_hosted_success(self):
        hosted = "c" * 40
        old = self.root / OLD
        old.mkdir()
        (old / "accepted").write_text("1.0 123")
        (old / "verified").write_text("done")
        with patch.object(nightly, "git", return_value=f"{HEAD}\n{OLD}\n{hosted}"):
            self.assertEqual(nightly.published_base(HEAD, hosted), OLD)
        with patch.object(nightly, "git", return_value=f"{HEAD}\n{hosted}\n{OLD}"):
            self.assertEqual(nightly.published_base(HEAD, hosted), hosted)
        with patch.object(nightly, "git", return_value=HEAD):
            with self.assertRaisesRegex(RuntimeError, "not in main history"):
                nightly.published_base(HEAD, hosted)

    def test_manual_build_needs_upload_evidence(self):
        manual = dict(head_sha=HEAD, head_branch="main", event="workflow_dispatch", id=11,
                      path=".github/workflows/ios-ci.yml", head_repository={"full_name": nightly.PROJECT})
        job = dict(run_id=11, head_sha=HEAD, name="app-store-release",
                   steps=[dict(name="Archive, audit, upload, and distribute build", conclusion="success")])
        with patch.object(nightly, "git", return_value=f"{HEAD}\n{OLD}"), patch.object(nightly, "read") as api:
            api.return_value = json.dumps({"jobs": [job]})
            self.assertEqual(nightly.published_base(HEAD, OLD, [manual]), HEAD)
            for mismatch in [{"name": "test"}, {"run_id": 1}, {"head_sha": OLD}, {"steps": []}]:
                api.return_value = json.dumps({"jobs": [dict(job, **mismatch)]})
                self.assertEqual(nightly.published_base(HEAD, OLD, [manual]), OLD)
            api.reset_mock()
            self.assertEqual(nightly.published_base(HEAD, OLD, [dict(manual, head_branch="other")]), OLD)
            api.assert_not_called()

    def test_new_release_during_tests_stops_upload(self):
        with patch.object(nightly, "hosted", side_effect=[None, OLD]):
            with self.assertRaisesRegex(RuntimeError, "release state changed"):
                nightly.run(False)
        self.release.assert_called_once_with(self.state, "check")

    def test_hosted_manual(self):
        run = {"status": "completed", "head_sha": HEAD, "conclusion": "success"}
        self.actions.return_value = [run]
        nightly.run(False)
        self.release.assert_not_called()
        run["conclusion"] = "failure"
        with self.assertRaisesRegex(RuntimeError, "manual"):
            nightly.run(False)
        run["status"] = "queued"
        with self.assertRaisesRegex(RuntimeError, "active"):
            nightly.run(False)
        self.release.assert_not_called()


class ExternalTest(unittest.TestCase):
    def test_only_submit_newly_verified_builds_and_poll_after_acceptance(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(nightly, "read") as command, \
                patch.object(nightly, "event"):
            state = Path(folder)
            marker = state / "external"
            (state / "accepted").write_text("1.0 123")
            marker.write_text("queued")
            command.return_value = "external=ready"
            nightly.external(state, True)
            self.assertEqual(command.call_args.args[-4:-1], ("--check", "1.0", "123"))
            self.assertEqual(marker.read_text(), "queued")
            command.return_value = "external=pending"
            nightly.external(state, False)
            self.assertEqual(command.call_args.args[-4:-1], ("--submit", "1.0", "123"))
            self.assertEqual(marker.read_text(), "pending")
            command.return_value = "external=ready"
            with self.assertRaisesRegex(RuntimeError, "previous submission"):
                nightly.external(state, False)
            self.assertEqual(marker.read_text(), "pending")
            command.return_value = "external=testing"
            nightly.external(state, False)
            self.assertEqual(command.call_args.args[-4], "--check")
            self.assertEqual(marker.read_text(), "testing")

    def test_only_verified_internal_distribution_queues_external(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(nightly.subprocess, "Popen") as child, \
                patch.object(nightly, "event"):
            state = Path(folder)
            (state / "accepted").write_text("1.0 123")
            (state / "notes").write_text("original")
            proc = child.return_value.__enter__.return_value
            proc.wait.return_value = 0
            proc.stdout = []
            with self.assertRaisesRegex(RuntimeError, "readback"):
                nightly.release(state, "resume")
            self.assertFalse((state / "external").exists())
            proc.stdout = ["internalGroup=verified testers=1 whatsNew=verified"]
            nightly.release(state, "resume")
            self.assertTrue((state / "verified").exists())
            self.assertEqual((state / "external").read_text(), "queued")


class PayloadTest(unittest.TestCase):
    def test_archive_inputs(self):
        for path in (
            "ios/MimiRemote/Sources/App/Root.swift", "ios/MimiRemote/WidgetExtension/Widget.swift",
            "ios/MimiRemote/NotificationServiceExtension/Info.plist", "ios/MimiRemote/Resources/Info.plist",
            "ios/MimiRemote/Resources/Assets.xcassets/Flag.imageset/image.png",
            "ios/MimiRemote/Resources/Localizable.xcstrings", "ios/MimiRemote/Resources/fr.lproj/InfoPlist.strings",
            "ios/MimiRemote/MimiRemote.xcodeproj/project.pbxproj",
            "ios/MimiRemote/MimiRemote.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
            "experiments/tailcat/internal/tunnel/host.go", "experiments/tailcat/go.mod",
            "experiments/tailcat/mobile/tailcatmobile/tailcatmobile.go", "scripts/build-tailcat-mobile.sh",
            "docs/privacy-policy.md", "docs/support.md", "THIRD_PARTY_NOTICES.md",
        ):
            self.assertTrue(nightly.ios_input(path), path)
        for path in (
            "internal/harnessclient/events.go", "scripts/ios_testflight_ci.sh", ".github/workflows/ios-ci.yml",
            "docs/nightly-release.md", "ios/MimiRemote/Tests/Example.swift", "ios/MimiRemote/README.md",
            "ios/MimiRemote/Resources/Info-Catalyst.plist", "ios/MimiRemote/Resources/MimiRemote.storekit",
            "ios/MimiRemote/Resources/Assets.xcassets/AppIconMac.appiconset/Icon.png",
            "experiments/tailcat/internal/tunnel/host_test.go", "experiments/tailcat/cmd/tool/main.go",
            "experiments/tailcat/internal/privatefile/access_windows.go",
        ):
            self.assertFalse(nightly.ios_input(path), path)

    def test_net_diff_including_moves_deletions_and_reverts(self):
        with tempfile.TemporaryDirectory() as tmp:
            original = os.getcwd()
            try:
                os.chdir(tmp)
                nightly.git("init", "-q")

                def commit():
                    nightly.git("add", ".")
                    nightly.git("-c", "user.name=Nightly", "-c", "user.email=test@example.invalid",
                                "-c", "commit.gpgsign=false", "commit", "-qm", "fixture")
                    return nightly.git("rev-parse", "HEAD")

                source = Path("ios/MimiRemote/Sources/Root.swift")
                source.parent.mkdir(parents=True)
                source.write_text("base")
                base = commit()
                Path("backend.go").write_text("package backend")
                backend = commit()
                self.assertFalse(nightly.ios_changed(base, backend))
                source.write_text("changed")
                self.assertTrue(nightly.ios_changed(base, commit()))
                source.write_text("base")
                self.assertFalse(nightly.ios_changed(base, commit()))
                target = source.rename("outside.swift")
                self.assertTrue(nightly.ios_changed(base, commit()))
                target.rename(source)
                restored = commit()
                source.unlink()
                self.assertTrue(nightly.ios_changed(restored, commit()))
            finally:
                os.chdir(original)


if __name__ == "__main__":
    unittest.main()
