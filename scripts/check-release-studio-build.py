#!/usr/bin/env python3
"""Manual Studio release. No GitHub write credentials or incoming workflow jobs."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

gate = runpy.run_path(str(Path(__file__).with_name("check-release-studio.py")))
require, encode = gate["require"], gate["encode"]
HOME = Path.home()
CI = HOME / "Developer/mimi-ci"
ROOT = HOME / "Developer/mimi-desktop-release"
URL = "https://github.com/" + gate["REPO"] + ".git"
TOOLS = HOME / ".cache/mimi-remote/release-tools"
ARCHIVE = TOOLS / "v2.15.3-goreleaser_Darwin_arm64.tar.gz"
CHECKSUM = "a46a3bf44ef8255b78d9eae9a3f4da60b878011e8eba7cf12bb3787ad5110418"
CONFIG = HOME / ".config/mimi-remote-release"
KEY = CONFIG / "developer-id-private-key.pem"
CERT = CONFIG / "developer-id-application.pem"
PATH = [HOME / "go/pkg/mod/golang.org/toolchain@v0.0.1-go1.25.0.darwin-arm64/bin",
        "/opt/homebrew/opt/go@1.25/bin", "/opt/homebrew/bin", HOME / ".cargo/bin",
        HOME / ".bun/bin", "/usr/local/go/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
ENV = dict(HOME=str(HOME), PATH=":".join(map(str, PATH)), GIT_TERMINAL_PROMPT="0",
           DEVELOPER_DIR=str(CI / "tools/Xcode-27.3.app/Contents/Developer"),
           LANG="en_US.UTF-8", LC_ALL="en_US.UTF-8", USER=os.environ["USER"],
           TMPDIR=os.environ.get("TMPDIR", "/tmp/"))


def report(message):
    print(time.strftime("%Y-%m-%dT%H:%M:%S%z"), message, flush=True)


def run(*args, env=ENV, cwd=None, data=None, package=False):
    # Build public executables with normal mode bits inside private workspaces.
    # The controller, credential handling and handoff keep their restrictive mask.
    result = subprocess.run(args, env=env, cwd=cwd, input=data, capture_output=True,
                            umask=0o022 if package else 0o077)
    if result.returncode:
        # Never print command arguments, subprocess logs, identities or notarization responses.
        output = result.stdout + result.stderr
        indicators = ["-1743", "-1712", "no space left", "permission denied", "not found",
                      "certificate", "notariz", "invalid", "notary", "provisioning",
                      "keychain", "PKCS", "timeout", "timestamp", "authentication",
                      "401", "403", "failed to sign", "missing token", "GITHUB_TOKEN",
                      "network", "could not resolve", "fatal:", "FAIL", "error:"]
        report("failed " + Path(args[0]).name + " " + str(result.returncode) + " " +
               " ".join(w for w in indicators if w.lower().encode() in output.lower()))
        raise RuntimeError("command failed")
    return result.stdout


def source(src, tag, sha):
    def git(*args):
        return run("git", *args, cwd=src).decode().strip()
    require(git("remote", "get-url", "origin") == URL, "unexpected origin")
    git("fetch", "--quiet", "--no-tags", "origin", "refs/heads/main:refs/remotes/origin/main",
        f"refs/tags/{tag}:refs/tags/{tag}")
    require(git("rev-parse", "HEAD") == git("rev-parse", f"refs/tags/{tag}^{{commit}}") == sha,
            "tag or release commit mismatch")
    git("merge-base", "--is-ancestor", sha, "origin/main")
    require(not git("status", "--porcelain"), "source has changes")


@contextmanager
def ram_workspace():
    # The tag's native packaging tools use temporary files, including a temporary keychain.
    # Allocate a new, unnamed memory device. Never accept a caller-supplied disk.
    dev = run("/usr/bin/hdiutil", "attach", "-nomount", "ram://20971520").decode().strip()
    require(re.fullmatch("/dev/disk[0-9]+", dev), "unexpected RAM device")
    try:
        name = "MimiBuild" + secrets.token_hex(5)
        run("/sbin/newfs_hfs", "-v", name, dev)
        run("/usr/sbin/diskutil", "mount", dev)
        volume = Path("/Volumes") / name
        require(os.path.ismount(volume) and volume.stat().st_dev == os.stat(dev).st_rdev,
                "unexpected RAM mount")
        with tempfile.TemporaryDirectory(dir=volume) as root:
            yield Path(root)
    finally:
        run("/usr/bin/hdiutil", "detach", dev)


def private(path):
    info = path.lstat()
    require(path.is_file() and not path.is_symlink() and info.st_uid == os.getuid()
            and not info.st_mode & 0o077, "unsafe signing input")
    return path


def signing_env(tmp):
    asc = {}
    for line in private(HOME / ".config/ios-testflight/mimi/secrets.env").read_text().splitlines():
        if line.startswith("APP_STORE_CONNECT_API_") and "=" in line:
            k, v = line.split("=", 1)
            asc[k] = shlex.split(v)[0]
    key_file = Path(asc["APP_STORE_CONNECT_API_KEY_PATH"].replace("$HOME", str(HOME))).expanduser()
    password = secrets.token_hex(32)
    p12 = run("/usr/bin/openssl", "pkcs12", "-export", "-inkey", private(KEY),
              "-in", CERT, "-passout", "stdin", data=(password + "\n").encode())
    return dict(ENV, TMPDIR=str(tmp) + "/", MACOS_SIGN_P12=encode(p12), MACOS_SIGN_PASSWORD=password,
                MACOS_NOTARY_KEY=encode(private(key_file).read_bytes()),
                MACOS_NOTARY_KEY_ID=asc["APP_STORE_CONNECT_API_KEY_ID"],
                MACOS_NOTARY_ISSUER_ID=asc["APP_STORE_CONNECT_API_ISSUER_ID"])


def build_signed(src, dest, tag, sha, number, tmp):
    public = run("openssl", "x509", "-in", CERT, "-noout", "-pubkey")
    require(hashlib.sha256(public).hexdigest() == gate["SIGNER"], "unexpected signer")
    require(gate["digest"](ARCHIVE) == CHECKSUM, "unexpected GoReleaser")
    run("tar", "-xzf", ARCHIVE, "-C", tmp, "goreleaser")
    signed = signing_env(tmp)
    report("Validate signing inputs")
    run("bash", "./scripts/check-macos-release-signing.sh", cwd=src, env=signed)
    report("Build, sign and notarize universal DMG")
    run("bash", "./scripts/build-macos-installer.sh", "--version", tag[1:],
        "--build-number", str(number), "--output-dir", "dist-macos", cwd=src, env=signed, package=True)
    report("Verify stapled DMG, Gatekeeper and Finder")
    run("bash", "./scripts/check-macos-installer.sh", "--require-notarization",
        "dist-macos/Mimi-Remote-Mac.dmg", cwd=src)
    report("Sign and notarize Darwin binaries, build Linux archives and formula")
    release = dict(signed, GOTOOLCHAIN="local", GORELEASER_CURRENT_TAG=tag,
                   TAP_DEPLOY_KEY="build-only-not-used", MIMI_MACOS_SIGNING="required")
    run(tmp / "goreleaser", "release", "--clean", "--skip=publish", cwd=src, env=release, package=True)
    run("bash", "./scripts/check-release-artifacts.sh", cwd=src,
        env=dict(ENV, MIMI_REQUIRE_MACOS_SIGNATURE="1"))
    run("bash", "./scripts/package-skill.sh", "dist-skill", cwd=src, package=True)
    source(src, tag, sha)
    report("Seal release receipt")
    files = {name: gate["digest"](src / name) for name in gate["names"](tag)}
    body = json.dumps(dict(format="mimi.studio-release/v1", repository=gate["REPO"],
                           tag=tag, commit=sha, files=files, build=number,
                           checks=["snapshot", "notarized-dmg", "signed-archives"],
                           formula=encode((src / gate["FORMULA"]).read_bytes())),
                      sort_keys=True, separators=(",", ":")).encode()
    signature = run("openssl", "dgst", "-sha256", "-sign", private(KEY), data=body)
    receipt = dict(public=encode(public), body=encode(body), signature=encode(signature))
    gate["verify"](receipt, tag, sha)
    dest.mkdir()
    for name in files:
        (dest / name).parent.mkdir(exist_ok=True)
        shutil.copyfile(src / name, dest / name)
        require(gate["digest"](dest / name) == files[name], "copy failure")
    (dest / "receipt.json").write_text(json.dumps(receipt))


def build(args):
    tag, sha = args.tag, args.sha
    gate["names"](tag)
    require(re.fullmatch("[0-9a-f]{40}", sha) and args.build_number > 0, "invalid commit or build")
    require(run("xcodebuild", "-version").splitlines() == [b"Xcode 27.3", b"Build version 27C47"],
            "unexpected Xcode")
    run("osascript", "-e", "with timeout of 8 seconds", "-e",
        'tell application "Finder" to count disks', "-e", "end timeout")
    targets = run("rustup", "target", "list", "--installed").splitlines()
    require({b"aarch64-apple-darwin", b"x86_64-apple-darwin"} <= set(targets), "missing Rust targets")
    ROOT.mkdir(exist_ok=True)
    dest = ROOT / f"{tag}-{sha}-{args.build_number}"
    require(not dest.exists(), "preserve previous release")
    with tempfile.TemporaryDirectory(dir=ROOT) as folder:
        src = Path(folder) / "src"
        report("Checkout official tag")
        run("git", "clone", "--quiet", "--no-checkout", "--reference-if-able",
            HOME / "Developer/mimi-nightly/repo", "--dissociate", URL, src)
        run("git", "checkout", "--quiet", "--detach", sha, cwd=src, package=True)
        source(src, tag, sha)
        require(run("bun", "--version").strip() == (src / "bridges/claude-sdk/.bun-version").read_bytes().strip(),
                "unexpected Bun")
        report("Go tidy, vet and tests")
        run("go", "mod", "tidy", cwd=src)
        run("git", "diff", "--exit-code", "--", "go.mod", "go.sum", cwd=src)
        run("go", "vet", "./...", cwd=src)
        run("go", "test", "./...", "-count=1", cwd=src)
        report("Full snapshot including DMG")
        run("bash", "./scripts/verify-release.sh", "verify", cwd=src,
            env=dict(ENV, GORELEASER_CURRENT_TAG=tag, MIMI_MACOS_SNAPSHOT_VERSION=tag[1:],
                     MIMI_MACOS_SNAPSHOT_MODE="dmg"), package=True)
        source(src, tag, sha)
        if args.sign:
            with ram_workspace() as tmp:
                signed_src = tmp / "src"
                run("git", "clone", "--quiet", "--no-checkout", "--reference", src, URL, signed_src)
                run("git", "checkout", "--quiet", "--detach", sha, cwd=signed_src, package=True)
                source(signed_src, tag, sha)
                build_signed(signed_src, dest, tag, sha, args.build_number, tmp)
    report("Verified " + ("signed release" if args.sign else "snapshot") + " " + tag)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--tag", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--build-number", type=int, required=True)
    parser.add_argument("--sign", action="store_true")
    os.umask(0o077)
    with (CI / "checkout.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        build(parser.parse_args())


if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt) as exc:
        report("Stopped: " + (str(exc) if type(exc) is ValueError else type(exc).__name__))
        sys.exit(1)
