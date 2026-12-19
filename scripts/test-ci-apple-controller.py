#!/usr/bin/env python3
"""Exercise the real Git candidate, the SSH boundary and PR/main proof binding offline."""
from contextlib import contextmanager
import datetime
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("controller", Path(__file__).with_name("ci-apple-controller.py"))
controller = importlib.util.module_from_spec(spec)
spec.loader.exec_module(controller)
worker, proof = controller.worker, controller.proof
git = controller.git
BRANCH = "codex/gh-1-example"


@contextmanager
def sandbox():
    here = os.getcwd()
    with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {
        "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
        "GIT_COMMITTER_NAME": "test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
    }):
        try:
            os.chdir(tmp)
            yield Path.cwd()
        finally:
            os.chdir(here)


class ControllerTests(unittest.TestCase):
    def test_real_merged_tree_and_drift(self):
        with sandbox() as path:
            git("init", "-q", "-b", "main")
            git("commit", "-qm", "start", "--allow-empty")
            git("checkout", "-qb", BRANCH)
            Path("ios.txt").write_text("change")
            git("add", "ios.txt")
            git("commit", "-qm", "topic")
            head = git("rev-parse", "HEAD")
            git("checkout", "-q", "main")
            Path("parallel.txt").write_text("parallel")
            git("add", "parallel.txt")
            git("commit", "-qm", "base")
            base = git("rev-parse", "HEAD")
            tree = git("merge-tree", "--write-tree", base, head)
            merge = git("hash-object", "-t", "commit", "--stdin", data=worker.candidate(base, head, tree))
            git("clone", "-q", str(path), "worker")
            os.chdir("worker")
            with patch.object(worker, "UPSTREAM", str(path)):
                with self.assertRaises(ValueError):
                    worker.checkout(head, base, tree, BRANCH)
                with self.assertRaises(ValueError):
                    worker.checkout(base, head, "a" * 40, BRANCH)
                self.assertEqual(worker.checkout(base, head, tree, BRANCH), merge)
                self.assertEqual(git("show", "-s", "--format=%P %T"), f"{base} {head} {tree}")
                self.assertFalse(proof.changes_policy(base, head, tree))
                self.check_route(path, base, head, tree, merge)
                Path("untracked").touch()
                with self.assertRaises(ValueError):
                    worker.checkout(base, head, tree, BRANCH)

    def check_route(self, path, base, head, tree, merge):
        repo = {"owner": {"id": 11}, "id": 22, "full_name": proof.REPO}
        pr = {"user": repo["owner"], "base": {"ref": "main", "repo": repo, "sha": base},
              "head": {"repo": repo, "sha": head}, "merge_commit_sha": merge}
        event = path / "event.json"
        event.write_text(json.dumps({"repository": repo, "pull_request": pr}))
        status = {"creator": repo["owner"], "state": "success", "context": "Studio Apple / ios",
                  "description": proof.description(base, head, tree, "ios"),
                  "created_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
        with patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_EVENT_PATH": str(event),
                                    "GITHUB_REPOSITORY": proof.REPO, "GITHUB_SHA": merge}), \
                patch.object(proof, "api", return_value=[status]):
            self.assertTrue(proof.can_reuse("ios"))
            self.assertFalse(proof.can_reuse("macos"))
            main = git("commit-tree", tree, "-p", base, "-p", head, "-m", "GitHub merge")
            git("checkout", "-q", "--detach", main)
            self.assertNotEqual(merge, main)
            os.environ.update(GITHUB_EVENT_NAME="push", GITHUB_SHA=main)
            event.write_text(json.dumps({"repository": repo, "ref": "refs/heads/main",
                                         "before": base, "after": main}))
            proof.api.side_effect = [[dict(pr, merge_commit_sha=main, state="closed", merged_at="now")], [status]]
            self.assertTrue(proof.can_reuse("ios"))

    def test_peer_validation(self):
        peer = {"UserID": 10, "DNSName": "machine.example.", "HostName": "machine",
                "OS": "macOS", "Online": True}

        def verify(peers):
            network = {"Self": {"UserID": 10}, "Peer": dict(enumerate(peers))}
            with patch.object(proof, "output", side_effect=[b"hostname machine.example", json.dumps(network)]):
                controller.verify_host("example")

        verify([peer])
        with patch.object(proof, "output", side_effect=[
            b"hostname machine.example",
            json.dumps({"Self": {"UserID": 10}, "Peer": {"0": {**peer, "TailscaleIPs": ["100.64.0.9", "fd7a::1"]}}}),
        ]):
            self.assertEqual(controller.verify_host("example"), ("100.64.0.9", "machine.example"))
        with patch.object(proof, "output", side_effect=[
            b"hostname machine.example",
            json.dumps({"Self": {"UserID": 10}, "Peer": {"0": {**peer, "TailscaleIPs": ["198.18.0.9"]}}}),
        ]):
            self.assertEqual(controller.verify_host("example"), (None, "machine.example"))
        for invalid in ([], [peer, peer], [dict(peer, UserID=11)], [dict(peer, Online=False)]):
            with self.assertRaises(ValueError):
                verify(invalid)
        with self.assertRaises(ValueError):
            controller.verify_host("-o")

    def test_only_one_fresh_report(self):
        data = b'APPLE_REPORT={"passed":true}\n'
        args = ["example", "a" * 40, "b" * 40, "c" * 40, BRANCH, False]
        with patch.object(controller, "verify_host", return_value=("100.64.0.9", "machine.example")), \
                patch.object(subprocess, "run") as ssh:
            ssh.return_value.stdout = data
            self.assertTrue(controller.invoke(*args)["passed"])
            options = ssh.call_args.args[0]
            self.assertIn("-oForwardAgent=no", options)
            self.assertIn("-oStrictHostKeyChecking=yes", options)
            self.assertIn("-oHostName=100.64.0.9", options)
            self.assertIn("-oHostKeyAlias=machine.example", options)
            for bad in (b"", data + data):
                ssh.return_value.stdout = bad
                with self.assertRaises(ValueError):
                    controller.invoke(*args)


if __name__ == "__main__":
    unittest.main()
