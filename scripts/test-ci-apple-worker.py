#!/usr/bin/env python3
"""Exercise detached jobs after the submitting process exits. No Studio, Xcode or GitHub needed."""
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("controller", Path(__file__).with_name("ci-apple-controller.py"))
controller = importlib.util.module_from_spec(spec)
spec.loader.exec_module(controller)
worker = controller.worker
FIRST, SECOND = "1" * 32, "2" * 32
BRANCH = "codex/test"


class DetachedTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.state = self.home / "Developer/mimi-ci"
        self.state.mkdir(parents=True)
        self.upstream = self.home / "origin"
        self.ids = [c * 40 for c in "abc"]
        self.addCleanup(self.drain)

    def drain(self):
        for key in (FIRST, SECOND):
            self.request("cancel", key)
            self.wait(key, lambda d: d["status"] not in worker.ACTIVE)

    def request(self, cmd, key):
        return worker.request(self.state, "", cmd, key)

    def wait(self, key, predicate):
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            data = self.request("status", key)
            if predicate(data):
                return data
            time.sleep(0.05)
        self.fail(f"detached runner did not settle: {data}")

    def submit(self, key):
        run = subprocess.run

        def short_session(cmd, **kwargs):
            remote = shlex.split(cmd[-1])
            source, args = json.loads(kwargs["input"])
            source = source.replace(worker.UPSTREAM, str(self.upstream))
            kwargs["input"] = json.dumps([source, args])
            return run([sys.executable, *remote[1:]], cwd=self.home, env=dict(os.environ, HOME=str(self.home)), **kwargs)

        with patch.object(controller, "verify_host", return_value=(None, "fixture")), \
                patch.object(subprocess, "run", side_effect=short_session):
            return controller.rpc("fixture", "submit", key, *self.ids, BRANCH)

    def test_queue_survives_disconnect_and_cancels_without_owning_checkout(self):
        with (self.state / "checkout.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            worker.write(self.state / "lock-holder.json", {"kind": "nightly"})
            first = self.submit(FIRST)
            self.assertEqual(first, self.submit(FIRST))
            self.ids[1] = "d" * 40
            with self.assertRaises(ValueError):
                self.submit(FIRST)
            self.submit(SECOND)
            queued = self.request("status", SECOND)
            self.assertEqual(queued["position"], 2)
            self.assertEqual(queued["holder"], {"kind": "nightly"})
            self.request("cancel", FIRST)
            self.wait(FIRST, lambda d: d["status"] == "cancelled")
            self.assertEqual(self.request("status", SECOND)["position"], 1)
            self.request("cancel", SECOND)
            self.wait(SECOND, lambda d: d["status"] == "cancelled")
            self.assertEqual(worker.holder(self.state), {"kind": "nightly"})
        self.assertIsNone(worker.holder(self.state))
        with self.assertRaises(worker.WorkerError):
            self.request("result", SECOND)

    @unittest.skipUnless(sys.platform == "darwin", "caffeinate is macOS-only")
    def test_completed_report_after_client_exit_is_claimed_once_without_new_checkout(self):
        def git(*args):
            return worker.git("-C", str(self.upstream), "-c", "user.name=test", "-c", "user.email=test@example.invalid", *args)

        self.upstream.mkdir()
        developer = self.state / "tools/Xcode-27.3.app/Contents/Developer"
        developer.parent.mkdir(parents=True)
        developer.symlink_to(subprocess.check_output(["xcode-select", "-p"], text=True).strip())
        git("init", "-q", "-b", "main")
        scripts = self.upstream / "scripts"
        scripts.mkdir()
        (scripts / "ci-apple-trial.py").write_text('''import json, sys
from pathlib import Path
job = Path(sys.argv[sys.argv.index("--job") + 1])
(job / "ran").touch(exist_ok=False)
(job / "report.json").write_text(json.dumps({"passed": True, "complete": True, "nonce": job.name}))
''')
        git("add", "scripts")
        git("commit", "-qm", "trusted fixture")
        git("switch", "-qc", BRANCH)
        git("commit", "--allow-empty", "-qm", "topic")
        self.ids = [git("rev-parse", rev) for rev in ("main", "HEAD", "HEAD^{tree}")]
        git("clone", "-q", str(self.upstream), str(self.state / "src/benchmark"))
        self.submit(FIRST)
        data = self.wait(FIRST, lambda d: d["status"] not in worker.ACTIVE)
        self.assertEqual(data["status"], "passed", data)
        self.assertEqual(self.submit(FIRST)["status"], "passed")
        self.assertEqual(self.request("result", FIRST)["nonce"], FIRST)
        self.assertIsNone(worker.holder(self.state))
        with self.assertRaises(worker.WorkerError):
            self.request("result", SECOND)


if __name__ == "__main__":
    unittest.main()
