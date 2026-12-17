"""Offline checks. Never invoke a real signer or external API."""
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import call, patch

spec = importlib.util.spec_from_file_location("nightly", Path(__file__).with_name("ios_testflight_nightly.py"))
nightly = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nightly)
HEAD = "a" * 40
OLD = "b" * 40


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
        self.release = replace("release")
        self.tests = replace("regressions")
        self.trust = replace("trusted")

    def test_schedule(self):
        agent = nightly.plist()
        self.assertEqual(agent["StartCalendarInterval"], {"Hour": 2, "Minute": 30})
        self.assertEqual(agent["ProgramArguments"][-1], "--run")
        self.assertNotIn("RunAtLoad", agent)
        self.assertNotIn("KeepAlive", agent)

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
        with self.assertRaisesRegex(RuntimeError, "pending"):
            nightly.decision(OLD, None)

    def test_bad_receipt(self):
        (self.state / "accepted").write_text("incomplete")
        with self.assertRaisesRegex(RuntimeError, "receipt"):
            nightly.run(False)
        self.release.assert_not_called()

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


if __name__ == "__main__":
    unittest.main()
