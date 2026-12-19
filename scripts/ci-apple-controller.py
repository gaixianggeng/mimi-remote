#!/usr/bin/env python3
"""Run once from trusted main, after reviewing and pushing a topic branch, before opening its PR."""
import argparse
from datetime import datetime, timezone
import importlib.util
import ipaddress
import json
from pathlib import Path
import re
import shlex
import subprocess
import sys


def module(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(f"ci-apple-{name}.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


publisher = module("publish")
worker = module("worker")
require = publisher.require
proof = publisher.proof


def verify_host(host):
    require(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", host), "Expected SSH alias")
    ssh_config = proof.output("ssh", "-G", host).decode().splitlines()
    hostname, = [line.split()[1].lower().rstrip(".") for line in ssh_config if line.startswith("hostname ")]
    network = json.loads(proof.output("tailscale", "status", "--json"))
    peers = []
    for peer in network["Peer"].values():
        dns = peer["DNSName"].lower().rstrip(".")
        if hostname in (dns, dns.split(".")[0], peer["HostName"].lower()):
            peers.append(peer)
    require(len(peers) == 1 and peers[0]["OS"] == "macOS" and peers[0]["Online"] is True
            and network["Self"]["UserID"] and peers[0]["UserID"] == network["Self"]["UserID"],
            "Expected one online Mac belonging to this operator")
    # 优先直连 Tailscale 已核实的 100.64.0.0/10 IPv4，避免本机代理 fake-IP 劫持 *.ts.net 域名导致 SSH 断连；
    # 配合 HostKeyAlias 绑定原主机名，保持 StrictHostKeyChecking=yes 校验不变。
    cgnat = ipaddress.ip_network("100.64.0.0/10")
    for raw_ip in peers[0].get("TailscaleIPs") or ():
        if not isinstance(raw_ip, str):
            continue
        try:
            addr = ipaddress.ip_address(raw_ip)
        except ValueError:
            continue
        if isinstance(addr, ipaddress.IPv4Address) and addr in cgnat:
            return str(addr), hostname
    return None, hostname


def git(*args, data=None):
    return subprocess.check_output(["git", "--no-replace-objects", *args], text=True, input=data,
                                   stderr=subprocess.DEVNULL).strip()


def prepare(head, branch, publish):
    root = Path(__file__).resolve().parents[1]
    require(Path(git("rev-parse", "--show-toplevel")) == root and
            git("symbolic-ref", "--short", "HEAD") == "main" and
            not git("status", "--porcelain", "--untracked-files=all"), "Use a clean main checkout")
    base = git("rev-parse", "HEAD")
    owner = publisher.check_remote(base, head, branch)
    tree = git("merge-tree", "--write-tree", base, head)
    require(publisher.valid_sha(tree) and not proof.changes_policy(base, head, tree),
            "Ineligible change or merge conflict")
    if publish:
        statuses = proof.api(head, "statuses")
        now = datetime.now(timezone.utc)
        if any(proof.current_success(statuses, owner, lane, proof.description(base, head, tree, lane), now)
               for lane in proof.LANES):
            sys.exit("Already published. Review the existing proof before retesting this exact change.")
    merge = git("hash-object", "-t", "commit", "--stdin", data=worker.candidate(base, head, tree))
    return base, tree, merge


def invoke(host, base, head, tree, branch, plan):
    resolved = verify_host(host)
    options = ["BatchMode=yes", "StrictHostKeyChecking=yes", "UpdateHostKeys=no", "ForwardAgent=no",
               "ForwardX11=no", "ClearAllForwardings=yes", "PermitLocalCommand=no",
               "ConnectTimeout=10", "ControlMaster=no", "ControlPath=none", "LogLevel=ERROR"]
    if isinstance(resolved, tuple) and len(resolved) == 2 and resolved[0]:
        ts_ip, key_alias = resolved
        options.extend([f"HostName={ts_ip}", f"HostKeyAlias={key_alias}"])
    remote = ["/usr/bin/python3", "-I", "-B", "-", base, head, tree, branch, "plan" if plan else "run"]
    command = ["ssh", "-T", *["-o" + opt for opt in options], host, shlex.join(remote)]
    with Path(worker.__file__).open("rb") as source:
        result = subprocess.run(command, stdin=source, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                timeout=12000, check=True)
    # Do not forward remote logs or accept arbitrary, pre-existing report files.
    lines = result.stdout.decode().splitlines()
    if plan:
        summary, = [line for line in lines if line.startswith("Apple jobs: ")]
        require(re.fullmatch(r"Apple jobs: [a-z, ]+", summary), "Invalid plan")
        print(summary)
        return None
    raw, = [line for line in lines if line.startswith("APPLE_REPORT=")]
    return json.loads(raw.split("=", 1)[1])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True, help="Operator's SSH alias for the dedicated build Mac")
    parser.add_argument("--branch", required=True, help="Published codex/... branch")
    parser.add_argument("--head", required=True, help="Full reviewed commit SHA")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--plan", action="store_true", help="Fetch and verify scope without testing")
    mode.add_argument("--publish", action="store_true", help="Post validated owner statuses to this SHA")
    args = parser.parse_args()
    base, tree, merge = prepare(args.head, args.branch, args.publish)
    print(f"Testing {args.head[:12]} on {base[:12]} · tree {tree[:12]}", flush=True)
    report = invoke(args.host, base, args.head, tree, args.branch, args.plan)
    if args.plan:
        return
    lanes = publisher.validate(report, base, args.head, tree)
    require(report["merge"] == merge, "Unexpected merge")
    print("Passed:", ", ".join(lanes), flush=True)
    for step in report["stages"]:
        print(step["name"], step["seconds"], "seconds", flush=True)
    if args.publish:
        publisher.publish(report, base, args.head, tree, args.branch)
        print("Confirmed owner statuses:", ", ".join(lanes))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError):
        sys.exit("Apple validation stopped. Check private trial results and current GitHub statuses.")
