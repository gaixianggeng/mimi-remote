#!/usr/bin/env python3
"""Exercise the Dot test tools via Codex App Server without login, a model, or a shared daemon."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading


FIXTURE = Path(__file__).resolve().with_name("test-dot-events.py")


def exercise(process, root):
    seq = 0

    def request(method, params):
        nonlocal seq
        seq += 1
        print(json.dumps({"method": method, "params": params, "id": seq}),
              file=process.stdin, flush=True)
        for line in process.stdout:
            response = json.loads(line)
            if response.get("id") != seq:
                continue
            if "error" in response:
                raise RuntimeError(f"{method} failed, code {response['error']['code']}")
            return response["result"]
        raise RuntimeError("App Server exited unexpectedly or timed out")

    request("initialize", {"clientInfo": {"name": "mimi_dot_check", "version": "0.1"},
                           "capabilities": {"experimentalApi": True}})
    print(json.dumps({"method": "initialized"}), file=process.stdin, flush=True)
    result = request("thread/start", {"ephemeral": True, "cwd": root, "sandbox": "read-only",
                                     "approvalPolicy": "on-request"})

    def check(name, expected, **args):
        reply = request("mcpServer/tool/call", {"threadId": result["thread"]["id"],
                                              "server": "dot_fixture", "tool": name,
                                              "arguments": args})
        if (bool(reply.get("isError")) != (expected == "rejected")
                or reply["content"][0].get("text") != expected):
            raise RuntimeError(f"Unexpected {name} result")
        print(name, "rejected" if expected == "rejected" else "accepted")

    check("read_message", "blue", message_id="sample")
    check("reply", "recorded", message_id="sample", text="ok")
    check("reply", "recorded", message_id="sample", text="ok")
    check("reply", "rejected", message_id="sample", text="different")
    check("reply", "rejected", message_id="sample", text="ok", channel_id="other")
    check("read_message", "rejected", message_id="other")


def run(binary, root):
    config = Path(root) / ".codex"
    config.mkdir()
    args = ["-I", "-B", str(FIXTURE), "--stdio-fixture"]
    (config / "config.toml").write_text(
        "[mcp_servers.dot_fixture]\n"
        f"command = {json.dumps(sys.executable)}\nargs = {json.dumps(args)}\n",
        encoding="utf-8",
    )
    env = {"HOME": root, "CODEX_HOME": str(config), "PATH": os.defpath, "LANG": "en_US.UTF-8"}
    node = shutil.which("node")
    if node:
        env["PATH"] = str(Path(node).parent) + os.pathsep + env["PATH"]
    with subprocess.Popen([binary, "app-server", "--stdio"], cwd=root, env=env, text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as process:
        timer = threading.Timer(40, process.kill)
        timer.start()
        try:
            exercise(process, root)
        finally:
            process.stdin.close()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
            timer.cancel()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--codex", default="codex", help="Codex CLI to test")
    exe = shutil.which(parser.parse_args().codex)
    if not exe:
        parser.error("Codex CLI not found")
    with tempfile.TemporaryDirectory() as directory:
        run(os.path.abspath(exe), directory)
