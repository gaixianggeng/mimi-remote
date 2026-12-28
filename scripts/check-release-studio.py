#!/usr/bin/env python3
"""Verify a Studio receipt, transfer the exact draft assets, or promote that draft."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

REPO = "gaixianggeng/mimi-remote"
OWNER = REPO.split("/")[0]
# SHA-256 of the reviewed Developer ID Application public key (SPKI PEM).
SIGNER = "3d53ad217881412c2c49c4d3515cc67705697a4ca0d876ff70ee9c74e8e4e8b4"
FORMULA = "dist/homebrew/Formula/mimi-remote.rb"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def names(tag):
    require(re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag), "invalid tag")
    return [f"dist/mimi-remote_{tag[1:]}_{os_name}_{arch}.tar.gz"
            for os_name in ("darwin", "linux") for arch in ("amd64", "arm64")] + [
        "dist/checksums.txt", "dist-macos/Mimi-Remote-Mac.dmg",
        "dist-macos/Mimi-Remote-Mac.dmg.sha256", "dist-skill/install-mimi-remote.zip",
        "dist-skill/install-mimi-remote.zip.sha256"]


def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def encode(b):
    return base64.b64encode(b).decode("ascii")


def decode(s):
    return base64.b64decode(s, validate=True)


def verify(receipt, tag, sha):
    key = decode(receipt["public"])
    require(hashlib.sha256(key).hexdigest() == SIGNER, "unknown release signer")
    body = decode(receipt["body"])
    with tempfile.TemporaryDirectory() as tmp:
        pub, sig = Path(tmp, "pub"), Path(tmp, "sig")
        pub.write_bytes(key)
        sig.write_bytes(decode(receipt["signature"]))
        subprocess.run(["openssl", "dgst", "-sha256", "-verify", pub, "-signature", sig],
                       input=body, check=True, capture_output=True)
    data = json.loads(body)
    require(data["format"] == "mimi.studio-release/v1" and data["repository"] == REPO and
            data["tag"] == tag and data["commit"] == sha and re.fullmatch("[a-f0-9]{40}", sha),
            "Studio receipt source mismatch")
    require(set(data["files"]) == set(names(tag)) and
            all(re.fullmatch("[0-9a-f]{64}", v) for v in data["files"].values()), "invalid file set")
    require(data["checks"] == ["snapshot", "notarized-dmg", "signed-archives"], "missing checks")
    require(decode(data["formula"]), "missing formula")
    return data


def gh(*args, **kwargs):
    return subprocess.run(["gh", *args], check=True, stderr=subprocess.PIPE,
                          stdout=kwargs.pop("stdout", subprocess.PIPE), **kwargs).stdout


def api(path):
    return json.loads(gh("api", f"repos/{REPO}/{path}"))


def check_draft(release, data, partial=False):
    require(release["draft"] is True and not release["prerelease"] and
            release["tag_name"] == data["tag"] and release["author"]["login"] == OWNER,
            "unexpected draft, author or tag")
    expected = {Path(p).name: value for p, value in data["files"].items()}
    assets = release["assets"]
    seen = set()
    for item in assets:
        name = item["name"]
        require(name in expected and name not in seen and item["state"] == "uploaded"
                and item["digest"] == "sha256:" + expected[name], "unexpected or altered draft asset")
        seen.add(name)
    require(partial or seen == set(expected), "draft incomplete")
    return seen


def check_local(data):
    for file, value in data["files"].items():
        require(Path(file).is_file() and not Path(file).is_symlink() and digest(file) == value,
                "local artifact mismatch: " + file)


def receive(data, draft, promote):
    path = f"releases/{draft}"
    release = api(path)
    check_draft(release, data)
    require(api("commits/" + data["tag"])["sha"] == data["commit"], "tag moved")
    if promote:
        check_local(data)
        require(api("commits/main")["sha"] == os.environ["GITHUB_SHA"], "main changed")
        result = json.loads(gh("api", "--method", "PATCH", f"repos/{REPO}/{path}",
                               "-F", "draft=false"))
        require(result["id"] == draft and not result["draft"], "release not published")
        print("Published verified draft", data["tag"])
        return
    by_name = {a["name"]: a["id"] for a in release["assets"]}
    for file in data["files"]:
        dest = Path(file)
        dest.parent.mkdir(parents=True, exist_ok=True)
        asset = by_name[dest.name]
        with dest.open("xb") as out:
            gh("api", f"repos/{REPO}/releases/assets/{asset}", "-H",
               "Accept: application/octet-stream", stdout=out)
    check_local(data)
    Path(FORMULA).parent.mkdir(parents=True, exist_ok=True)
    Path(FORMULA).write_bytes(decode(data["formula"]))


def controller(action, tag, sha, directory):
    require(json.loads(gh("api", "user"))["login"] == OWNER, "repository owner required")
    require(api("commits/" + tag)["sha"] == sha, "tag moved")
    require(subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
            == api("commits/main")["sha"] and not subprocess.check_output(["git", "status", "--porcelain"]),
            "use a clean synchronized main")
    os.chdir(directory)
    receipt = json.loads(Path("receipt.json").read_bytes())
    data = verify(receipt, tag, sha)
    check_local(data)
    matching = [r for r in api("releases?per_page=100") if r["tag_name"] == tag]
    require(len(matching) <= 1, "ambiguous release")
    if action == "stage":
        if not matching:
            gh("release", "create", tag, "--repo", REPO, "--verify-tag", "--draft",
               "--title", tag, "--notes-file", "notes.md")
            print("Created draft", tag, flush=True)
            matching = [r for r in api("releases?per_page=100") if r["tag_name"] == tag]
        release, = matching
        seen = check_draft(release, data, partial=True)
        for name in names(tag):
            if Path(name).name not in seen:
                gh("release", "upload", tag, name, "--repo", REPO)
                print("Staged", name, flush=True)
        check_draft(api("releases/" + str(release["id"])), data)
    else:
        release, = matching
        check_draft(release, data)
        runs = api("actions/workflows/release.yml/runs?per_page=10")["workflow_runs"]
        require(all(r["status"] == "completed" for r in runs), "release already active")
        event = {"event_type": "release", "client_payload": {
            "release_tag": tag, "studio": receipt, "draft_id": release["id"]}}
        gh("api", "--method", "POST", f"repos/{REPO}/dispatches", "--input", "-",
           input=json.dumps(event).encode())
        print("Dispatched", tag)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("verify", "receive", "promote", "stage", "dispatch"))
    parser.add_argument("--tag")
    parser.add_argument("--sha")
    parser.add_argument("--directory", type=Path)
    args = parser.parse_args()
    if args.action in ("stage", "dispatch"):
        names(args.tag)
        return controller(args.action, args.tag, args.sha, args.directory)
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_bytes())
    require(os.environ["GITHUB_REPOSITORY"] == REPO and os.environ["GITHUB_EVENT_NAME"] == "repository_dispatch"
            and event["sender"]["login"] == OWNER and event["action"] == "release", "owner dispatch required")
    payload = event["client_payload"]
    data = verify(payload["studio"], os.environ["RELEASE_TAG"], os.environ["TAG_SHA"])
    draft = payload["draft_id"]
    require(type(draft) is int and draft > 0, "invalid draft")
    if args.action != "verify":
        receive(data, draft, args.action == "promote")
    print("Verified Studio release", data["tag"], data["commit"])


if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt) as exc:
        print("Release stopped:", str(exc) if type(exc) is ValueError else type(exc).__name__, file=sys.stderr)
        sys.exit(1)
