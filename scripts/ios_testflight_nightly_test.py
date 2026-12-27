"""Offline checks. Never invoke a real signer or external API."""
import importlib.util
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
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


class ArchiveMachoAuditTest(unittest.TestCase):
    """Offline tests for ios_testflight_ci.sh Mach-O SDK + Xcode Swift runtime audit."""

    CI_SCRIPT = Path(__file__).with_name("ios_testflight_ci.sh")

    def _run_audit(self, archive_files, toolchain_files, sdk_version="27.3"):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "MimiRemote.xcarchive"
            toolchain = root / "XcodeDefault.xctoolchain"
            swiftc = toolchain / "usr/bin/swiftc"
            swiftc.parent.mkdir(parents=True)
            swiftc.write_text("#!/bin/sh\nexit 0\n")
            swiftc.chmod(0o755)

            registry = {}

            def write_fake_macho(path, spec):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("FAKE_MACHO\n")
                path.chmod(0o755)
                registry[str(path)] = spec

            for rel, spec in archive_files.items():
                write_fake_macho(archive / rel, spec)
            for rel, spec in toolchain_files.items():
                write_fake_macho(toolchain / "usr/lib" / rel, spec)

            reg_path = root / "registry.json"
            reg_path.write_text(json.dumps({"swiftc": str(swiftc), "files": registry}))

            fake_bin = root / "bin"
            fake_bin.mkdir()
            file_stub = fake_bin / "file"
            file_stub.write_text(
                f"#!{sys.executable}\n"
                "import json, sys\n"
                f"reg = json.loads(open({str(reg_path)!r}).read())['files']\n"
                "target = sys.argv[-1]\n"
                "print('Mach-O 64-bit executable arm64' if target in reg else 'ASCII text')\n"
            )
            file_stub.chmod(0o755)

            xcrun_stub = fake_bin / "xcrun"
            xcrun_stub.write_text(
                f"#!{sys.executable}\n"
                "import json, sys\n"
                f"data = json.loads(open({str(reg_path)!r}).read())\n"
                "reg = data['files']\n"
                "args = sys.argv[1:]\n"
                "if args == ['--find', 'swiftc']:\n"
                "    print(data['swiftc'])\n"
                "    sys.exit(0)\n"
                "if args[:2] == ['lipo', '-archs']:\n"
                "    spec = reg[args[2]]\n"
                "    print(' '.join(s['arch'] for s in spec))\n"
                "    sys.exit(0)\n"
                "if args[:2] == ['dwarfdump', '--uuid']:\n"
                "    target = args[2]\n"
                "    for s in reg[target]:\n"
                "        if s.get('uuid'):\n"
                "            print(f\"UUID: {s['uuid']} ({s['arch']}) {target}\")\n"
                "    sys.exit(0)\n"
                "if args and args[0] == 'vtool':\n"
                "    arch = None\n"
                "    if len(args) >= 4 and args[1] == '-arch':\n"
                "        arch = args[2]\n"
                "        target = args[-1]\n"
                "    else:\n"
                "        target = args[-1]\n"
                "    for s in reg[target]:\n"
                "        if arch is not None and s['arch'] != arch:\n"
                "            continue\n"
                "        print(f\"{target} (architecture {s['arch']}):\")\n"
                "        cmd = s.get('cmd', 'LC_BUILD_VERSION')\n"
                "        print(f'      cmd {cmd}')\n"
                "        if s.get('platform'):\n"
                "            print(f\" platform {s['platform']}\")\n"
                "        if s.get('sdk'):\n"
                "            print(f\"      sdk {s['sdk']}\")\n"
                "    sys.exit(0)\n"
                "sys.exit(2)\n"
            )
            xcrun_stub.chmod(0o755)

            env = dict(os.environ, PATH=f"{fake_bin}:{os.environ.get('PATH', '')}")
            return subprocess.run(
                [
                    "/bin/bash",
                    "-c",
                    'set -euo pipefail; IOS_TESTFLIGHT_CI_LIB_ONLY=1 source "$1"; audit_archive_macho_binaries "$2" "$3"',
                    "audit-test",
                    str(self.CI_SCRIPT),
                    str(archive),
                    sdk_version,
                ],
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
            )

    def test_accepts_verified_thinned_xcode_swift_compatibility_dylib(self):
        app_bin = [{"arch": "arm64", "uuid": "11111111-1111-1111-1111-111111111111", "platform": "IOS", "sdk": "27.3"}]
        span_arm64 = {"arch": "arm64", "uuid": "6974D1D0-F9DA-36D0-904C-AC1E7CFBA2B4", "platform": "IOS", "sdk": "27.0"}
        span_arm64e = {"arch": "arm64e", "uuid": "B14324FE-811D-3A66-9DAA-DF31AC1ED5D8", "platform": "IOS", "sdk": "27.0"}
        res = self._run_audit(
            archive_files={
                "Products/Applications/MimiRemote.app/MimiRemote": app_bin,
                "Products/Applications/MimiRemote.app/Frameworks/libswiftCompatibilitySpan.dylib": [span_arm64],
                "Products/Applications/MimiRemote.app/PlugIns/MimiCarStatusWidget.appex/Frameworks/libswiftCompatibilitySpan.dylib": [span_arm64],
            },
            toolchain_files={
                "swift-6.2/iphoneos/libswiftCompatibilitySpan.dylib": [span_arm64, span_arm64e],
            },
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("verified Xcode Swift runtime: swift-6.2/iphoneos/libswiftCompatibilitySpan.dylib", res.stdout)

    def test_rejects_uuid_sdk_platform_path_and_slice_mismatches(self):
        app_bin = [{"arch": "arm64", "uuid": "11111111-1111-1111-1111-111111111111", "platform": "IOS", "sdk": "27.3"}]
        tc_span = [{"arch": "arm64", "uuid": "6974D1D0-F9DA-36D0-904C-AC1E7CFBA2B4", "platform": "IOS", "sdk": "27.0"}]
        cases = [
            (
                "app binary sdk mismatch",
                {"Products/Applications/MimiRemote.app/MimiRemote": [{"arch": "arm64", "uuid": "11111111-1111-1111-1111-111111111111", "platform": "IOS", "sdk": "27.0"}]},
                {"swift-6.2/iphoneos/libswiftCompatibilitySpan.dylib": tc_span},
            ),
            (
                "different toolchain uuid (beta/stale xcode)",
                {
                    "Products/Applications/MimiRemote.app/MimiRemote": app_bin,
                    "Products/Applications/MimiRemote.app/Frameworks/libswiftCompatibilitySpan.dylib": [
                        {"arch": "arm64", "uuid": "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", "platform": "IOS", "sdk": "27.0"}
                    ],
                },
                {"swift-6.2/iphoneos/libswiftCompatibilitySpan.dylib": tc_span},
            ),
            (
                "same uuid but sdk tampered",
                {
                    "Products/Applications/MimiRemote.app/MimiRemote": app_bin,
                    "Products/Applications/MimiRemote.app/Frameworks/libswiftCompatibilitySpan.dylib": [
                        {"arch": "arm64", "uuid": "6974D1D0-F9DA-36D0-904C-AC1E7CFBA2B4", "platform": "IOS", "sdk": "26.4"}
                    ],
                },
                {"swift-6.2/iphoneos/libswiftCompatibilitySpan.dylib": tc_span},
            ),
            (
                "extra slice without uuid",
                {
                    "Products/Applications/MimiRemote.app/MimiRemote": app_bin,
                    "Products/Applications/MimiRemote.app/Frameworks/libswiftCompatibilitySpan.dylib": [
                        tc_span[0],
                        {"arch": "x86_64", "platform": "IOSSIMULATOR", "sdk": "27.0"},
                    ],
                },
                {"swift-6.2/iphoneos/libswiftCompatibilitySpan.dylib": tc_span},
            ),
            (
                "non-ios platform slice",
                {
                    "Products/Applications/MimiRemote.app/MimiRemote": app_bin,
                    "Products/Applications/MimiRemote.app/Frameworks/libswiftCompatibilitySpan.dylib": [
                        {"arch": "arm64", "uuid": "6974D1D0-F9DA-36D0-904C-AC1E7CFBA2B4", "platform": "IOSSIMULATOR", "sdk": "27.0"}
                    ],
                },
                {
                    "swift-6.2/iphoneos/libswiftCompatibilitySpan.dylib": [
                        {"arch": "arm64", "uuid": "6974D1D0-F9DA-36D0-904C-AC1E7CFBA2B4", "platform": "IOSSIMULATOR", "sdk": "27.0"}
                    ]
                },
            ),
            (
                "third-party framework dylib",
                {
                    "Products/Applications/MimiRemote.app/MimiRemote": app_bin,
                    "Products/Applications/MimiRemote.app/Frameworks/ThirdParty.framework/ThirdParty": tc_span,
                },
                {"swift-6.2/iphoneos/libswiftCompatibilitySpan.dylib": tc_span},
            ),
            (
                "unknown libswift dylib not in toolchain",
                {
                    "Products/Applications/MimiRemote.app/MimiRemote": app_bin,
                    "Products/Applications/MimiRemote.app/Frameworks/libswiftFake.dylib": tc_span,
                },
                {"swift-6.2/iphoneos/libswiftCompatibilitySpan.dylib": tc_span},
            ),
            (
                "libswift dylib outside Frameworks",
                {
                    "Products/Applications/MimiRemote.app/MimiRemote": app_bin,
                    "Products/Applications/MimiRemote.app/libswiftCompatibilitySpan.dylib": tc_span,
                },
                {"swift-6.2/iphoneos/libswiftCompatibilitySpan.dylib": tc_span},
            ),
            (
                "swift_static directory must not match",
                {
                    "Products/Applications/MimiRemote.app/MimiRemote": app_bin,
                    "Products/Applications/MimiRemote.app/Frameworks/libswiftCompatibilitySpan.dylib": tc_span,
                },
                {"swift_static/iphoneos/libswiftCompatibilitySpan.dylib": tc_span},
            ),
        ]
        for label, archive_files, toolchain_files in cases:
            with self.subTest(label):
                res = self._run_audit(archive_files, toolchain_files)
                self.assertNotEqual(res.returncode, 0, f"{label} unexpectedly passed: {res.stdout}")
                self.assertIn("SDK mismatch", res.stderr)


if __name__ == "__main__":
    unittest.main()
