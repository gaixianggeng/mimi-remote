#!/usr/bin/env python3
"""Run from trusted main to submit, resume and publish a reviewed Studio trial."""
import argparse
import hashlib
import importlib.util
import ipaddress
import json
from pathlib import Path
import re
import secrets
import shlex
import subprocess
import sys
import time


def module(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(f"ci-apple-{name}.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


submit = module("submit")
publisher = submit.publisher
worker = module("worker")
require = publisher.require
proof = publisher.proof


class Offline(ValueError):
    pass


class TrialFailed(ValueError):
    pass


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
    require(len(peers) == 1 and peers[0]["OS"] == "macOS" and network["Self"]["UserID"]
            and peers[0]["UserID"] == network["Self"]["UserID"], "Expected a Mac owned by this operator")
    if (peers[0]["Online"] is False and network.get("BackendState") == "Running"
            and network["Self"].get("Online") is True):
        raise Offline("Studio 离线")
    require(peers[0]["Online"] is True, "Unconfirmed Studio connectivity")
    # Use the verified Tailscale address without changing the known_hosts identity.
    for raw_ip in peers[0].get("TailscaleIPs") or ():
        try:
            addr = ipaddress.ip_address(raw_ip)
        except ValueError:
            continue
        if isinstance(addr, ipaddress.IPv4Address) and addr in ipaddress.ip_network("100.64.0.0/10"):
            return str(addr), hostname
    return None, hostname


def git(*args, data=None):
    return subprocess.check_output(["git", "--no-replace-objects", *args], text=True, input=data,
                                   stderr=subprocess.DEVNULL).strip()


def rpc(host, *args, peer=None):
    address, alias = peer or verify_host(host)
    options = ["BatchMode=yes", "StrictHostKeyChecking=yes", "UpdateHostKeys=no", "ForwardAgent=no",
               "ForwardX11=no", "ClearAllForwardings=yes", "PermitLocalCommand=no",
               "ConnectTimeout=10", "ControlMaster=no", "ControlPath=none", "LogLevel=ERROR"]
    if address:
        options.extend([f"HostName={address}", f"HostKeyAlias={alias}"])
    # Keep the private request off argv. The same trusted source runs both the RPC and its child.
    bootstrap = "import json,sys; source,args=json.load(sys.stdin); exec(source)"
    remote = ["/usr/bin/python3", "-I", "-B", "-c", bootstrap]
    command = ["ssh", "-T", *["-o" + opt for opt in options], host, shlex.join(remote)]
    result = subprocess.run(command, input=json.dumps([Path(worker.__file__).read_text(), args]),
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=65, check=True)
    line, = [s for s in result.stdout.splitlines() if s.startswith("WORKER_JSON=")]
    response = json.loads(line.split("=", 1)[1])
    require(isinstance(response, dict) and "error" not in response, "Studio rejected request")
    return response


def describe(data):
    if data["status"] == "queued":
        info = data.get("holder") or {}
        elapsed = int(time.time() - info.get("started", time.time()))
        return (f"Studio 排队第 {data.get('position') or '?'} 位；持锁：{info.get('kind', '交接中')} "
                f"{info.get('branch', '')} {info.get('head', '')[:12]} {','.join(info.get('active', []))} "
                f"{max(0, elapsed)}s")
    if data["status"] in ("failed", "cancelled", "interrupted"):
        return (f"Studio {data.get('code', data['status'])} 阶段={data.get('stage') or '-'} "
                f"退出码={data.get('exit', '-')}；请检查 Studio 私有结果。")
    return f"Studio {data['status']}：{', '.join(data.get('active', []))}；已完成 {data.get('done', [])}"


def wait_for_job(host, nonce, data, *, interval=5, limit=12000):
    deadline = time.monotonic() + limit
    previous = None
    errors = 0
    while data["status"] in worker.ACTIVE:
        require(time.monotonic() < deadline, "Studio 等待超时，重新提交可接管。")
        try:
            data = rpc(host, "status", nonce)
        except (Offline, OSError, subprocess.SubprocessError):
            errors += 1
            require(errors <= 6, "Studio 查询中断，远端结果未知。恢复连接后重新提交。")
            print(f"Studio 暂时失联，正在重连 ({errors}/6)", flush=True)
            time.sleep(min(interval * errors, 20))
            continue
        errors = 0
        if data["status"] not in worker.ACTIVE:
            break
        message = describe(data)
        if message != previous:
            print(message, flush=True)
            previous = message
        time.sleep(interval)
    if data["status"] in ("failed", "cancelled", "interrupted"):
        raise TrialFailed(describe(data))
    require(data["status"] == "passed", "Studio result unknown")
    report = rpc(host, "result", nonce)
    require(report.get("nonce") == nonce, "Studio report identity mismatch")
    return report


def attempt(path, create):
    with submit.locked(path):
        record = worker.read(path)
        if record and 0 <= time.time() - record["created"] < 7 * 86400:
            require(worker.NONCE.fullmatch(record["nonce"]), "Invalid local attempt")
            return record
        require(create, "找不到同一次 Studio 验证记录，请核对提交状态。")
        record = {"nonce": secrets.token_hex(16), "created": time.time()}
        worker.write(path, record)
        return record


def publish(path, nonce, report, branch, owner, lanes):
    base, head, tree = (report[k] for k in ("base", "head", "tree"))
    with submit.locked(path):
        record = worker.read(path)
        require(record["nonce"] == nonce and 0 <= time.time() - record["created"] < 7 * 86400,
                "Expired or replaced attempt")
        missing = submit.missing_lanes(owner, base, head, tree, lanes)
        if not missing:
            return
        # Save intent before the first write. On retry, a revoked or superseded
        # context must not become a fresh success from a cached report.
        digest = hashlib.sha256(json.dumps(report, sort_keys=True).encode()).hexdigest()
        if not record.get("publishing"):
            require(len(missing) == len(lanes), "Partial proof from a different attempt")
            record["publishing"] = digest
            worker.write(path, record)
        require(record["publishing"] == digest, "Changed report during publication")
        statuses = proof.api(head, "statuses")
        contexts = {proof.context(lane).casefold() for lane in missing}
        require(not any(s["context"].casefold() in contexts for s in statuses),
                "Conflicting Studio status; review before retrying")
        publisher.publish(report, base, head, tree, branch, skip_lanes=set(lanes) - set(missing))
        require(not submit.missing_lanes(owner, base, head, tree, lanes), "Unconfirmed Studio statuses")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True)
    parser.add_argument("--branch")
    parser.add_argument("--head")
    parser.add_argument("--base", help="Original base SHA for --status or --cancel after main advances")
    mode = parser.add_mutually_exclusive_group()
    for flag in ("plan", "health", "status", "cancel", "publish"):
        mode.add_argument("--" + flag, action="store_true")
    args = parser.parse_args(argv)
    root = Path(__file__).resolve().parents[1]
    require(Path(git("rev-parse", "--show-toplevel")) == root, "Use the trusted main worktree")
    base = git("rev-parse", "HEAD")
    submit.check_checkout(root, "main", base)
    if args.health:
        try:
            print(json.dumps(rpc(args.host, "health")))
        except Offline:
            print("Studio 离线。", file=sys.stderr)
            return 10
        return 0
    head, branch = args.head, args.branch
    require(publisher.valid_sha(head), "Expected full head SHA")
    if args.base:
        require((args.status or args.cancel) and publisher.valid_sha(args.base), "Unexpected base")
        base = args.base
    tree = submit.candidate_tree(root, base, head)
    path = submit.state_dir(root) / f"{base}-{head}-{tree}.json"
    if args.cancel or args.status:
        nonce = attempt(path, False)["nonce"]
        data = rpc(args.host, "cancel" if args.cancel else "status", nonce)
        if args.cancel and data["status"] in worker.ACTIVE:
            print("已请求取消，待进程回收后释放锁。")
        print(describe(data))
        return 0
    owner = publisher.check_remote(base, head, branch)
    lanes, _ = submit.scoped_lanes(root, base, head, tree)
    require(lanes, "No eligible Studio lanes")
    print(f"Studio {head[:12]} on {base[:12]}: {', '.join(lanes)}", flush=True)
    if args.plan:
        return 0
    missing = submit.missing_lanes(owner, base, head, tree, lanes) if args.publish else lanes
    if not missing:
        return 0
    partial = len(missing) != len(lanes)
    # Only a verified offline peer before the first submit is a fallback signal.
    # Once a nonce is recorded a disconnected SSH session may still have submitted.
    try:
        peer = verify_host(args.host)
    except Offline:
        if partial or path.exists():
            raise
        print("Studio 离线，尚未发起任务。", file=sys.stderr)
        return 10
    record = attempt(path, not partial)
    nonce = record["nonce"]
    if partial:
        require(record.get("publishing"), "Partial proof from a different attempt")
        data = rpc(args.host, "status", nonce, peer=peer)
    else:
        data = rpc(args.host, "submit", nonce, base, head, tree, branch, peer=peer)
    try:
        report = wait_for_job(args.host, nonce, data)
    except TrialFailed:
        with submit.locked(path):
            if worker.read(path).get("nonce") == nonce:
                path.unlink()
        raise
    merge = git("hash-object", "-t", "commit", "--stdin", data=worker.candidate(base, head, tree))
    require(set(publisher.validate(report, base, head, tree)) == set(lanes) and report["merge"] == merge,
            "Unexpected Studio merge or lane set")
    submit.check_checkout(root, "main", base)
    if args.publish:
        publish(path, nonce, report, branch, owner, lanes)
    print("Passed:", ", ".join(lanes))
    for step in report["stages"]:
        print(step["name"], step["seconds"], "seconds")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except TrialFailed as error:
        print(error, file=sys.stderr)
        sys.exit(2)
    except Offline:
        sys.exit("Studio 离线，请恢复后重试。")
    except (RuntimeError, ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError):
        sys.exit("Studio 未完成。请核对可信主线、SSH 连接和已有证明；重新提交可接管原任务。")
