#!/usr/bin/env python3
"""Exercise the actual verifier and the draft upload/promotion boundary offline."""
import copy
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch

code = runpy.run_path(str(Path(__file__).with_name("check-release-studio.py")))
verify = code["verify"]
encode = code["encode"]
TAG = "v1.2.3"
SHA = "a" * 40


class StudioPermissions(unittest.TestCase):
    def test_package_modes_do_not_leak_to_private_steps(self):
        with patch.dict(os.environ, USER="builder"):
            builder = runpy.run_path(str(Path(__file__).with_name("check-release-studio-build.py")))
        with tempfile.TemporaryDirectory() as folder:
            for package, expected in [(True, 0o755), (False, 0o700)]:
                name = "public" if package else "private"
                builder["run"]("/bin/mkdir", name, cwd=folder, package=package)
                self.assertEqual(Path(folder, name).stat().st_mode & 0o777, expected)


class StudioRelease(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.key = subprocess.check_output(["openssl", "genrsa", "2048"], stderr=subprocess.DEVNULL)
        cls.pub = subprocess.check_output(["openssl", "rsa", "-pubout"], input=cls.key,
                                          stderr=subprocess.DEVNULL)

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(folder.name)
        self.files = {p: hashlib.sha256(p.encode()).hexdigest() for p in code["names"](TAG)}
        self.body = dict(format="mimi.studio-release/v1", repository=code["REPO"], tag=TAG,
                         commit=SHA, files=self.files, formula=encode(b"Formula"),
                         checks=["snapshot", "notarized-dmg", "signed-archives"])
        self.release = dict(id=1, draft=True, prerelease=False, tag_name=TAG,
                            author=dict(login=code["OWNER"]), assets=[
                                dict(id=i, name=Path(p).name, state="uploaded", digest="sha256:" + h)
                                for i, (p, h) in enumerate(self.files.items())])
        replacement = patch.dict(verify.__globals__, SIGNER=hashlib.sha256(self.pub).hexdigest())
        replacement.start()
        self.addCleanup(replacement.stop)

    def sign(self):
        body = json.dumps(self.body).encode()
        Path("message").write_bytes(body)
        sig = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", "/dev/stdin",
                                       "message"], input=self.key)
        return dict(public=encode(self.pub), body=encode(body), signature=encode(sig))

    def test_signature_and_binding(self):
        signed = self.sign()
        self.assertEqual(verify(signed, TAG, SHA), self.body)
        for payload, tag, sha in [(dict(signed, public=encode(b"other")), TAG, SHA),
                                  (dict(signed, body=encode(b"{}")), TAG, SHA),
                                  (signed, "v1.2.4", SHA), (signed, TAG, "0" * 40)]:
            with self.assertRaises((ValueError, subprocess.CalledProcessError)):
                verify(payload, tag, sha)

    def test_incomplete_or_extra_files(self):
        for k, v in [("checks", ["snapshot"]), ("repository", "other/repo"),
                     ("files", {}), ("files", dict(self.files, extra="1" * 64))]:
            with patch.dict(self.body, {k: v}), self.assertRaises(ValueError):
                verify(self.sign(), TAG, SHA)

    def test_reject_draft_drift(self):
        check = code["check_draft"]
        check(self.release, self.body)
        assets = self.release["assets"]
        check(dict(self.release, assets=assets[:-1]), self.body, partial=True)
        for change in [dict(draft=False), dict(prerelease=True), dict(author=dict(login="other")),
                       dict(assets=assets[:-1]), dict(assets=assets + assets[:1]),
                       dict(assets=[dict(assets[0], digest=None)] + assets[1:])]:
            with self.assertRaises(ValueError):
                check(dict(self.release, **change), self.body)

    def test_receive_and_promote_same_bytes(self):
        promoted = []

        def api(endpoint):
            if endpoint == "releases/1":
                return copy.deepcopy(self.release)
            self.assertIn(endpoint, ["commits/" + TAG, "commits/main"])
            return {"sha": SHA}

        def gh(*args, **kwargs):
            if "--method" in args:
                self.assertIn("PATCH", args)
                self.assertIn("draft=false", args)
                promoted.append(True)
                return b'{"id":1,"draft":false}'
            index = int(args[1].split("/")[-1])
            kwargs["stdout"].write(list(self.files)[index].encode())

        receive = code["receive"]
        with patch.dict(receive.__globals__, api=api, gh=gh), patch.dict(os.environ, GITHUB_SHA=SHA):
            receive(self.body, 1, False)
            self.assertEqual(Path(code["FORMULA"]).read_bytes(), b"Formula")
            receive(self.body, 1, True)
            Path(next(iter(self.files))).write_bytes(b"changed")
            with self.assertRaises(ValueError):
                receive(self.body, 1, True)
        self.assertEqual(promoted, [True])


if __name__ == "__main__":
    unittest.main()
