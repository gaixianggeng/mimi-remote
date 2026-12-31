#!/usr/bin/env python3
"""Offline submission tests with real linked worktrees and a moving local origin."""
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("submit", Path(__file__).with_name("ci-apple-submit.py"))
submit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(submit)
git = submit.git
BRANCH = "codex/demo"


class SubmitSyncTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        env = patch.dict(os.environ, {
            "PATH": os.environ["PATH"], "HOME": str(root), "GIT_ALLOW_PROTOCOL": "file",
            "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
            "GIT_MERGE_AUTOEDIT": "no",
        }, clear=True)
        env.start()
        self.addCleanup(env.stop)
        self.origin = root / "origin.git"
        self.main = root / "main"
        self.topic = root / "topic"
        self.peer = root / "peer"
        git(root, "init", "--bare", "-b", "main", str(self.origin))
        git(root, "init", "-b", "main", str(self.main))
        git(self.main, "remote", "add", "origin", str(self.origin))
        scripts = self.main / "scripts"
        scripts.mkdir()
        for script in ("check-source-size.sh", "check-ios-localization.sh"):
            (scripts / script).write_text('printf "%s\\n" "$0" >> "$HOME/checks"\n')
        git(self.main, "add", "scripts")
        self.start = self.commit(self.main, "base")
        git(self.main, "push", "-u", "origin", "main")
        git(root, "clone", str(self.origin), str(self.peer))
        git(self.main, "worktree", "add", "-b", BRANCH, str(self.topic))
        self.original = self.commit(self.topic, "topic")
        git(self.topic, "push", "-u", "origin", BRANCH)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.topic)

        self.api = self.stub("gh_api", side_effect=self.github_main)
        self.scope = self.stub("scoped_lanes", return_value=(["ios"], []))
        self.stub("owner_id", return_value=42)
        self.pr = self.stub("open_pr_number", return_value=77)
        self.missing = self.stub("missing_lanes", return_value=["ios"])
        self.controller = self.stub("run_controller", side_effect=self.check_pre_branch)
        self.rescue = self.stub("rescue_hosted_runs", return_value=[])

    def stub(self, name, **kwargs):
        mock = patch.object(submit, name, **kwargs)
        self.addCleanup(mock.stop)
        return mock.start()

    def github_main(self, path):
        self.assertEqual(path, "git/ref/heads/main")
        return {"ref": "refs/heads/main", "object": {
            "type": "commit", "sha": git(self.origin, "rev-parse", "refs/heads/main"),
        }}

    def commit(self, repo, name):
        (repo / name).write_text(name + " from " + repo.name)
        git(repo, "add", name)
        git(repo, "commit", "-m", name)
        return git(repo, "rev-parse", "HEAD")

    def advance_main(self, name="parallel"):
        base = self.commit(self.peer, name)
        git(self.peer, "push", "origin", "main")
        return base

    def submit(self, *args):
        self.assertEqual(submit.main(["--host", "demo", *args]), 0)

    def check_pre_branch(self, main_dir, host, branch, head, flag):
        self.assertTrue(branch.startswith(f"codex/studio-pre-{head[:12]}-"))
        self.assertEqual(flag, "--publish")
        self.assertEqual(git(self.origin, "rev-parse", BRANCH), self.original)
        self.assertEqual(git(self.origin, "rev-parse", branch), head)
        self.assertEqual(git(self.topic, "rev-parse", "HEAD"), head)
        self.missing.return_value = []

    def remote_heads(self):
        return git(self.origin, "show-ref", "--heads")

    def test_sync_recomputes_scope_and_proofs_before_advancing_pr(self):
        base = self.advance_main()
        self.submit()
        head = git(self.topic, "rev-parse", "HEAD")
        self.assertEqual(git(self.main, "rev-parse", "HEAD"), base)
        self.assertNotEqual(head, self.original)
        self.assertEqual(git(self.topic, "show", "-s", "--format=%P"), f"{self.original} {base}")
        tree = git(self.main, "merge-tree", "--write-tree", base, self.original)
        self.assertEqual(git(self.topic, "rev-parse", "HEAD^{tree}"), tree)
        self.scope.assert_called_with(self.main, base, head, tree)
        self.missing.assert_called_with(42, base, head, tree, ["ios"])
        self.controller.assert_called_once()
        pre = self.controller.call_args.args[2]
        self.assertEqual((Path.home() / "checks").read_text().splitlines(),
                         ["scripts/check-source-size.sh", "scripts/check-ios-localization.sh"])
        self.assertEqual(git(self.origin, "rev-parse", BRANCH), head)
        self.assertNotIn(pre, self.remote_heads())
        self.rescue.assert_called_once_with(self.main, BRANCH, base, head, tree, ["ios"], 77)

    def test_new_pr_only_exposes_topic_after_complete_proof(self):
        self.pr.return_value = None
        self.advance_main()
        self.submit("--dry-run")
        self.controller.assert_not_called()
        self.submit()
        head = git(self.topic, "rev-parse", "HEAD")
        self.assertNotEqual(head, self.original)
        self.controller.assert_called_once()
        self.assertNotIn("codex/studio-pre-", self.remote_heads())
        self.assertEqual(git(self.origin, "rev-parse", BRANCH), head)

    def test_new_branch_never_published_on_failure_or_missing_proof(self):
        self.pr.return_value = None
        git(self.topic, "push", "origin", f":refs/heads/{BRANCH}")
        before = self.remote_heads()
        for code in (2, 10):
            self.controller.side_effect = subprocess.CalledProcessError(code, "publish")
            with self.assertRaises(subprocess.CalledProcessError):
                self.submit("--fallback-hosted")
            self.assertEqual(self.remote_heads(), before)
        self.controller.side_effect = None
        with self.assertRaisesRegex(RuntimeError, "证明不完整"):
            self.submit()
        self.assertFalse(git(self.origin, "rev-parse", "--verify", "-q", BRANCH, check=False))
        self.rescue.assert_not_called()

    def test_explicit_branch_from_main_merges_only_into_reviewed_checkout(self):
        base = self.advance_main()
        os.chdir(self.main)
        with self.assertRaisesRegex(RuntimeError, "--head"):
            self.submit("--branch", BRANCH, "--head", self.start)
        self.assertEqual(git(self.main, "rev-parse", "HEAD"), self.start)
        self.submit("--branch", BRANCH, "--head", self.original)
        self.assertEqual(git(self.main, "rev-parse", "HEAD"), base)
        self.assertEqual(git(self.topic, "show", "-s", "--format=%P"), f"{self.original} {base}")

    def test_dry_run_with_current_main_does_not_use_old_proof_or_merge(self):
        self.advance_main()
        git(self.main, "pull", "--ff-only", "origin", "main")
        before = self.remote_heads()
        self.submit("--dry-run")
        self.assertEqual(git(self.topic, "rev-parse", "HEAD"), self.original)
        self.assertEqual(self.remote_heads(), before)
        self.missing.assert_not_called()
        self.controller.assert_not_called()

    def test_ready_check_rejects_missing_proof_or_changed_remote_without_writes(self):
        before = self.remote_heads()
        with patch.object(submit.publisher, "check_remote") as remote:
            with self.assertRaisesRegex(RuntimeError, "缺少 Studio 证明"):
                self.submit("--check-ready")
            remote.assert_not_called()
            self.missing.return_value = []
            self.submit("--check-ready")
            tree = git(self.origin, "rev-parse", f"{BRANCH}^{{tree}}")
            self.missing.assert_called_with(42, self.start, self.original, tree, ["ios"])
            remote.assert_called_once_with(self.start, self.original, BRANCH)
            remote.side_effect = ValueError("Remote branch moved")
            with self.assertRaisesRegex(ValueError, "Remote branch moved"):
                self.submit("--check-ready")
        self.assertEqual(self.remote_heads(), before)
        self.controller.assert_not_called()
        self.rescue.assert_not_called()

    def test_ready_check_never_fast_forwards_main_or_reuses_a_stale_base(self):
        self.advance_main()
        with self.assertRaisesRegex(RuntimeError, "已变化"):
            self.submit("--check-ready")
        self.assertEqual(git(self.main, "rev-parse", "HEAD"), self.start)
        self.assertEqual(git(self.topic, "rev-parse", "HEAD"), self.original)
        self.missing.assert_not_called()
        self.controller.assert_not_called()

    def test_diverged_docs_preview_does_not_store_a_merge_tree(self):
        base = self.advance_main()
        git(self.main, "pull", "--ff-only", "origin", "main")
        self.scope.return_value = ([], [])
        before = git(self.main, "count-objects", "-v")
        with patch.object(submit.publisher, "check_remote") as remote:
            self.submit("--check-ready")
            remote.assert_called_once_with(base, self.original, BRANCH)
        self.assertEqual(git(self.main, "count-objects", "-v"), before)
        self.assertEqual(git(self.main, "rev-parse", "HEAD"), base)
        self.assertEqual(git(self.topic, "rev-parse", "HEAD"), self.original)

    def test_ready_hosted_exception_is_linux_only(self):
        with patch.object(submit.publisher, "check_remote") as remote:
            self.scope.return_value = (["ios", "linux_go"], [])
            with self.assertRaisesRegex(RuntimeError, "缺少 Studio 证明"):
                self.submit("--check-ready", "--fallback-hosted")
            self.scope.return_value = (["linux_go"], [])
            self.missing.return_value = ["linux_go"]
            with self.assertRaisesRegex(RuntimeError, "缺少 Studio 证明"):
                self.submit("--check-ready")
            self.submit("--check-ready", "--fallback-hosted")
            remote.assert_called_once_with(self.start, self.original, BRANCH)
        self.controller.assert_not_called()

    def test_already_synced_reuses_proof_without_new_commit(self):
        self.missing.return_value = []
        before = self.remote_heads()
        self.submit()
        self.submit()
        self.assertEqual(git(self.topic, "rev-parse", "HEAD"), self.original)
        self.assertEqual(self.remote_heads(), before)
        self.controller.assert_not_called()

    def assert_stopped(self):
        before = self.remote_heads()
        with self.assertRaises(RuntimeError):
            submit.main(["--host", "demo"])
        self.assertEqual(git(self.topic, "rev-parse", "HEAD"), self.original)
        self.assertEqual(self.remote_heads(), before)
        self.controller.assert_not_called()
        self.rescue.assert_not_called()

    def test_dirty_topic_keeps_uncommitted_changes(self):
        self.advance_main()
        (self.topic / "topic").write_text("draft")
        self.assert_stopped()
        self.assertEqual((self.topic / "topic").read_text(), "draft")

    def test_explicit_branch_with_dirty_checkout_is_not_pushed(self):
        os.chdir(self.main)
        (self.topic / "topic").write_text("draft")
        with self.assertRaisesRegex(RuntimeError, "未提交"):
            self.submit("--branch", BRANCH)
        self.controller.assert_not_called()

    def test_unrelated_main_clone_rejected_before_merge(self):
        self.advance_main()
        git(self.peer, "fetch", "origin", BRANCH)
        with self.assertRaisesRegex(RuntimeError, "--main-dir"):
            self.submit("--main-dir", str(self.peer))
        self.assertEqual(git(self.topic, "rev-parse", "HEAD"), self.original)
        self.controller.assert_not_called()

    def test_dirty_main_is_not_fast_forwarded(self):
        self.advance_main()
        (self.main / "untracked").write_text("draft")
        self.assert_stopped()
        self.assertEqual(git(self.main, "rev-parse", "HEAD"), self.start)
        self.assertEqual((self.main / "untracked").read_text(), "draft")

    def test_diverged_main_keeps_local_commit(self):
        self.advance_main()
        local = self.commit(self.main, "local")
        self.assert_stopped()
        self.assertEqual(git(self.main, "rev-parse", "HEAD"), local)

    def test_fetched_main_must_match_official_repository(self):
        self.advance_main()
        self.api.side_effect = None
        self.api.return_value = {"ref": "refs/heads/main", "object": {"type": "commit", "sha": self.start}}
        self.assert_stopped()
        self.assertEqual(git(self.main, "rev-parse", "HEAD"), self.start)
        self.scope.assert_not_called()

    def test_main_moves_during_proof_lookup_blocks_reuse(self):
        def reuse(*args):
            self.advance_main()
            return []

        head = self.commit(self.topic, "new-work")
        self.missing.side_effect = reuse
        with self.assertRaisesRegex(RuntimeError, "已变化"):
            self.submit()
        self.assertEqual(git(self.topic, "rev-parse", "HEAD"), head)
        self.assertEqual(git(self.origin, "rev-parse", BRANCH), self.original)
        self.controller.assert_not_called()
        self.rescue.assert_not_called()

    def test_conflict_does_not_leave_merge_in_progress(self):
        self.advance_main("topic")
        self.assert_stopped()
        self.assertEqual(git(self.topic, "status", "--porcelain"), "")
        self.assertFalse(git(self.topic, "rev-parse", "--verify", "-q", "MERGE_HEAD", check=False))

    def test_blocked_mac_stops_before_merge_or_push_even_with_linux_available(self):
        self.advance_main()
        before = self.remote_heads()
        for lane in ("ios", "ios_ui", "full", "macos", "darwin_go", "tailcat"):
            for eligible in ([], ["linux_go"]):
                self.scope.return_value = (eligible, [lane])
                with self.assertRaisesRegex(RuntimeError, "已阻止推送"):
                    self.submit("--fallback-hosted")
        self.assertEqual(self.remote_heads(), before)
        self.assertEqual(git(self.topic, "rev-parse", "HEAD"), self.original)
        self.controller.assert_not_called()

    def test_hosted_linux_only_pushes_unmerged_topic(self):
        self.advance_main()
        self.scope.return_value = ([], ["linux_go"])
        head = self.commit(self.topic, "hosted")
        self.submit()
        self.assertEqual(git(self.topic, "rev-parse", "HEAD"), head)
        self.assertEqual(git(self.origin, "rev-parse", BRANCH), head)
        self.controller.assert_not_called()
        self.missing.assert_not_called()

    def test_dry_run_and_rescue_only_preserve_branches(self):
        self.advance_main()
        before = self.remote_heads()
        for mode in ("--dry-run", "--rescue-only"):
            with self.subTest(mode=mode):
                if mode == "--rescue-only":
                    with self.assertRaisesRegex(RuntimeError, "main 未同步"):
                        self.submit(mode)
                else:
                    self.submit(mode)
                self.assertEqual(git(self.main, "rev-parse", "HEAD"), self.start)
                self.assertEqual(git(self.topic, "rev-parse", "HEAD"), self.original)
                self.assertEqual(self.remote_heads(), before)
                self.controller.assert_not_called()
        self.rescue.assert_not_called()

    def test_main_moves_during_publish_and_pr_stays_on_old_head(self):
        self.advance_main()

        def publish(main_dir, host, branch, head, flag):
            self.check_pre_branch(main_dir, host, branch, head, flag)
            if flag == "--publish":
                self.advance_main("late")

        self.controller.side_effect = publish
        with self.assertRaises(RuntimeError):
            submit.main(["--host", "demo"])
        self.assertEqual([c.args[-1] for c in self.controller.call_args_list], ["--publish"])
        self.assertEqual(git(self.origin, "rev-parse", BRANCH), self.original)
        self.assertNotIn("codex/studio-pre-", self.remote_heads())
        self.rescue.assert_not_called()

    def test_preflight_failure_never_pushes(self):
        (self.topic / "scripts/check-ios-localization.sh").write_text("exit 1\n")
        git(self.topic, "commit", "-am", "broken localization")
        before = self.remote_heads()
        with self.assertRaises(subprocess.CalledProcessError):
            self.submit()
        self.assertEqual(before, self.remote_heads())
        self.controller.assert_not_called()

    def test_only_confirmed_offline_linux_allows_hosted(self):
        head = self.commit(self.topic, "change")
        self.scope.return_value = (["linux_go"], [])
        self.missing.return_value = ["linux_go"]
        self.controller.side_effect = subprocess.CalledProcessError(1, "publish")
        with self.assertRaises(subprocess.CalledProcessError):
            self.submit("--fallback-hosted")
        self.assertEqual(git(self.origin, "rev-parse", BRANCH), self.original)
        self.controller.side_effect = subprocess.CalledProcessError(10, "publish")
        self.submit("--fallback-hosted")
        self.assertEqual(self.controller.call_args.args[-1], "--publish")
        self.assertNotIn("studio-pre-", self.remote_heads())
        self.assertEqual(git(self.origin, "rev-parse", BRANCH), head)
        self.rescue.assert_not_called()

    def test_offline_studio_never_advances_existing_mac_pr(self):
        self.commit(self.topic, "change")
        self.scope.return_value = (["ios_ui", "full", "linux_go"], [])
        self.controller.side_effect = subprocess.CalledProcessError(10, "publish")
        before = self.remote_heads()
        with self.assertRaises(subprocess.CalledProcessError):
            self.submit("--fallback-hosted")
        self.assertEqual(self.remote_heads(), before)
        self.rescue.assert_not_called()

    def test_changed_pre_branch_survives_cleanup_and_blocks_pr_push(self):
        self.commit(self.topic, "change")

        def moved(main_dir, host, branch, head, flag):
            self.check_pre_branch(main_dir, host, branch, head, flag)
            git(self.origin, "update-ref", f"refs/heads/{branch}", self.start)

        self.controller.side_effect = moved
        with self.assertRaisesRegex(RuntimeError, "未能清理"):
            self.submit()
        owned = self.controller.call_args.args[2]
        self.assertEqual(git(self.origin, "rev-parse", owned), self.start)
        self.assertEqual(git(self.origin, "rev-parse", BRANCH), self.original)

    def test_missing_proof_blocks_rescue_and_incomplete_publication_blocks_fast_forward(self):
        self.commit(self.topic, "change")
        self.scope.return_value = (["ios", "linux_go"], [])
        with self.assertRaisesRegex(RuntimeError, "缺少完整"):
            self.submit("--rescue-only")
        self.controller.side_effect = None
        with self.assertRaisesRegex(RuntimeError, "证明不完整"):
            self.submit()
        self.assertEqual(git(self.origin, "rev-parse", BRANCH), self.original)
        self.rescue.assert_not_called()

    def test_lost_connection_keeps_owned_ref_and_resume_cleans_only_that_ref(self):
        head = self.commit(self.topic, "change")
        foreign = f"codex/studio-pre-{head[:12]}"
        git(self.topic, "push", "origin", f"{self.start}:refs/heads/{foreign}")
        self.controller.side_effect = subprocess.CalledProcessError(1, "publish")
        with self.assertRaises(subprocess.CalledProcessError):
            self.submit()
        owned = self.controller.call_args.args[2]
        self.assertEqual(git(self.origin, "rev-parse", owned), head)
        self.assertEqual(git(self.origin, "rev-parse", BRANCH), self.original)
        self.controller.side_effect = self.check_pre_branch
        self.submit()
        self.assertEqual(self.controller.call_args.args[2], owned)
        self.assertNotIn(owned, self.remote_heads())
        self.assertEqual(git(self.origin, "rev-parse", foreign), self.start)

    def test_shared_hook_runs_in_old_and_new_worktrees_and_preserves_existing_hook(self):
        scripts = self.main / "scripts"
        for name in ("hook", "submit", "proof", "publish"):
            shutil.copy(Path(submit.__file__).with_name(f"ci-apple-{name}.py"), scripts)
        (scripts / "ci-pr-scope.sh").write_text('echo ios=true\necho ios_full=false\n')
        git(self.main, "add", "scripts")
        self.commit(self.main, "install")
        gh = Path.home() / "gh"
        gh.write_text('''#!/bin/sh
case "$*" in
  *git/ref/heads/main) printf '{"ref":"refs/heads/main","object":{"type":"commit","sha":"%s"}}' "$(git rev-parse HEAD)";;
  */user) echo '{"id":42,"login":"gaixianggeng"}';;
  *statuses*) echo '[]';;
  *) exit 1;;
esac
''')
        gh.chmod(0o755)
        os.environ["PATH"] = f"{gh.parent}:{os.environ['PATH']}"
        hook = self.main / ".git/hooks/pre-push"
        hook.write_text('#!/bin/sh\ncat >> "$HOME/previous"\n')
        hook.chmod(0o755)
        original = hook.read_bytes()
        cmd = [sys.executable, "-I", "-B", str(scripts / "ci-apple-hook.py")]
        for _ in range(2):
            subprocess.run([*cmd, "--install"], cwd=self.main, check=True)
        new = Path.home() / "new"
        git(self.main, "worktree", "add", "-b", "codex/new", str(new))
        for tree in (self.topic, new):
            sha = self.commit(tree, "update")
            ref = f"refs/heads/codex/{tree.name}"
            with self.assertRaisesRegex(RuntimeError, "缺少 Studio 证明"):
                git(tree, "push", "origin", f"HEAD:{ref}")
            self.assertIn(f"{sha} {ref}", (Path.home() / "previous").read_text())
            git(tree, "push", "origin", f"HEAD:{ref}", env=dict(os.environ, MIMI_ALLOW_HOSTED_PUSH="1"))
            git(tree, "push", "origin", f":{ref}")
        self.commit(new, "scripts/ci-apple-trial.py")
        with self.assertRaisesRegex(RuntimeError, "已阻止推送"):
            git(new, "push", "origin", "HEAD:refs/heads/codex/blocked-mac")
        submit.push(self.topic, sha, "codex/via-submitter")
        subprocess.run([*cmd, "--uninstall"], cwd=self.main, check=True)
        self.assertEqual(hook.read_bytes(), original)


if __name__ == "__main__":
    unittest.main()
