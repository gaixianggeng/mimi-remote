#!/usr/bin/env bash
# M0.2 Adapter 冷启动与启动峰值 RSS 基准脚本（零生产代码修改）。
# 正式模式：从固定 HEAD 的 git archive 快照在仓库外独占目录新装锁定依赖并显式 --target 编译。
# 烟测模式：--reuse 读写独立 smoke-cache[-dirty]/ 并强校验 .meta.json 与实测 SHA-256。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v python3 >/dev/null 2>&1 || { printf 'ERROR_CODE=INVALID_ARGS: 缺少 python3\n' >&2; exit 2; }

exec python3 - "$ROOT_DIR" "$@" <<'PY'
from __future__ import annotations

import hashlib
import json
import math
import os
import platform
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

MIN_BINARY_BYTES = 10 * 1024 * 1024
SOCKET_LIMIT = 100
MAX_RPC_LINE_BYTES = 65536
PRIVATE_AGY_METHOD = "mimi/internal/agy/account-probe"
DARWIN_MAGICS = {
    b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xce",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}
ADAPTER_META = {
    "claude": ("claude-sdk", "mimi-claude-adapter", 17),
    "agy": ("agy-acp", "mimi-agy-adapter", 15),
}
MY_PGID = os.getpgrp()

USAGE = """用法: bash ./scripts/bench-adapter-coldstart.sh [选项]
  --runs <int>                正式延迟采样轮数（默认 10）
  --warmup <int>              预热轮数（默认 1；0 时 firstRunMs=null）
  --rss-runs <int>            独立 RSS 采样轮数（默认 3）
  --adapter <all|claude|agy>  目标适配器（默认 all）
  --reuse                     仅限烟测：复用并强校验 smoke-cache[-dirty]/ 产物
  --allow-dirty               仅限烟测：允许脏工作区（永不具正式资格）
  --claude-bin <path>         仅限诊断：指定 mimi-claude-adapter 路径
  --agy-bin <path>            仅限诊断：指定 mimi-agy-adapter 路径
  --socket-dir <dir>          临时 Unix socket 根目录（默认 /tmp）
  --timeout-ms <int>          启动与建连超时毫秒（默认 10000）
  --rpc-timeout-ms <int>      initialize RPC 超时毫秒（默认 5000）
  --poll-ms <float>           socket 轮询间隔毫秒（默认 1）
  --json-out <path>           写入脱敏 JSON（省略则写 stdout）
  --self-test-cleanup         演练快速 CLI RSS 正例与双通道超时 killpg 清理
  -h, --help                  显示此帮助
"""


def fail(code: str, msg: str, rc: int = 1) -> None:
    sys.stderr.write(f"ERROR_CODE={code}: {msg}\n")
    raise SystemExit(rc)


def _sig_abort(signum: int, _frame: object) -> None:
    raise SystemExit(128 + signum)


signal.signal(signal.SIGTERM, _sig_abort)
signal.signal(signal.SIGINT, _sig_abort)


def parse_uint(flag: str, raw: str, min_val: int) -> int:
    if not re.fullmatch(r"[0-9]+", raw):
        fail("INVALID_ARGS", f"{flag} 必须为非负整数", 2)
    val = int(raw)
    if val < min_val:
        fail("INVALID_ARGS", f"{flag} 必须 >= {min_val}", 2)
    return val


def parse_args(argv: list[str]) -> dict:
    cfg = {
        "runs": 10, "warmup": 1, "rss_runs": 3, "adapter": "all",
        "reuse": False, "allow_dirty": False, "claude_bin": "", "agy_bin": "",
        "socket_dir": "/tmp", "timeout_ms": 10000, "rpc_timeout_ms": 5000,
        "poll_ms": 1.0, "json_out": "", "self_test_cleanup": False,
    }
    i = 0
    while i < len(argv):
        a = argv[i]
        def need() -> str:
            if i + 1 >= len(argv):
                fail("INVALID_ARGS", f"选项 {a} 缺少参数", 2)
            return argv[i + 1]
        if a in ("-h", "--help"):
            sys.stdout.write(USAGE)
            raise SystemExit(0)
        elif a == "--reuse": cfg["reuse"] = True; i += 1
        elif a == "--allow-dirty": cfg["allow_dirty"] = True; i += 1
        elif a == "--self-test-cleanup": cfg["self_test_cleanup"] = True; i += 1
        elif a == "--runs": cfg["runs"] = parse_uint(a, need(), 1); i += 2
        elif a == "--warmup": cfg["warmup"] = parse_uint(a, need(), 0); i += 2
        elif a == "--rss-runs": cfg["rss_runs"] = parse_uint(a, need(), 1); i += 2
        elif a == "--timeout-ms": cfg["timeout_ms"] = parse_uint(a, need(), 1); i += 2
        elif a == "--rpc-timeout-ms": cfg["rpc_timeout_ms"] = parse_uint(a, need(), 1); i += 2
        elif a == "--adapter": cfg["adapter"] = need(); i += 2
        elif a == "--claude-bin": cfg["claude_bin"] = need(); i += 2
        elif a == "--agy-bin": cfg["agy_bin"] = need(); i += 2
        elif a == "--socket-dir": cfg["socket_dir"] = need(); i += 2
        elif a == "--json-out": cfg["json_out"] = need(); i += 2
        elif a == "--poll-ms":
            try:
                v = float(need())
            except ValueError:
                fail("INVALID_ARGS", "--poll-ms 必须为正有限数", 2)
            if not math.isfinite(v) or v <= 0:
                fail("INVALID_ARGS", "--poll-ms 必须为正有限数", 2)
            cfg["poll_ms"] = v; i += 2
        else:
            fail("INVALID_ARGS", f"未知选项: {a}", 2)
    if cfg["adapter"] not in ("all", "claude", "agy"):
        fail("INVALID_ARGS", "--adapter 必须为 all|claude|agy", 2)
    if cfg["reuse"] and (cfg["claude_bin"] or cfg["agy_bin"]):
        fail("INVALID_ARGS", "--reuse 不能与显式 --*-bin 同时使用", 2)
    return cfg


def sha256_file(fp: str) -> str:
    h = hashlib.sha256()
    with open(fp, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def check_socket_limit(sock_dir: str, concrete: str = "") -> None:
    if not os.path.isdir(sock_dir):
        fail("INVALID_ARGS", "socket-dir 不是已存在的目录", 2)
    probes = [concrete, os.path.realpath(concrete)] if concrete else [
        os.path.join(sock_dir, "mimi-cs.XXXXXX", "a.sock"),
        os.path.join(os.path.realpath(sock_dir), "mimi-cs.XXXXXX", "a.sock"),
    ]
    for p in probes:
        n = len(p.encode("utf-8"))
        if n > SOCKET_LIMIT:
            fail("SOCKET_PATH_TOO_LONG", f"Unix socket UTF-8 路径长度 {n} 超过上限 {SOCKET_LIMIT}", 2)


def preflight_binary(bin_path: str) -> tuple[str, str, int, str]:
    real = os.path.realpath(bin_path)
    if not os.path.isfile(real) or not os.access(real, os.X_OK):
        fail("BINARY_STUB_REJECTED", "目标不是可执行普通文件", 1)
    with open(real, "rb") as f:
        head = f.read(4)
    if head[:2] == b"#!":
        fail("BINARY_STUB_REJECTED", "拒绝 shebang 脚本 stub", 1)
    ok_magic = (head in DARWIN_MAGICS) if platform.system() == "Darwin" else (head == b"\x7fELF")
    if not ok_magic:
        fail("BINARY_STUB_REJECTED", f"二进制魔数非法: {head.hex()}", 1)
    size = os.path.getsize(real)
    if size < MIN_BINARY_BYTES:
        fail("BINARY_STUB_REJECTED", f"二进制体积 {size} 字节低于 {MIN_BINARY_BYTES}", 1)
    return real, head.hex(), size, sha256_file(real)


def kill_pg(run_pgid: int) -> None:
    if run_pgid > 0 and run_pgid != MY_PGID:
        try:
            os.killpg(run_pgid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def wait_reap(proc: subprocess.Popen, run_pgid: int) -> None:
    if proc.poll() is None:
        kill_pg(run_pgid)
        try:
            proc.wait(timeout=2.0)
        except subprocess.TimeoutExpired:
            pass


def pid_gone(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return False
    except ProcessLookupError:
        return True
    except PermissionError:
        return False


def find_adapter_pid(wrapper_pid: int, run_pgid: int, wrapped: bool, deadline_ns: int) -> int:
    if run_pgid <= 0 or run_pgid == MY_PGID:
        fail("SHUTDOWN_TIMEOUT", "进程组隔离校验失败", 1)
    if not wrapped:
        try:
            if os.getpgid(wrapper_pid) != run_pgid:
                fail("SHUTDOWN_TIMEOUT", "适配器进程不在本轮专属进程组内", 1)
        except ProcessLookupError:
            fail("SHUTDOWN_TIMEOUT", "适配器在关闭前已意外退出", 1)
        return wrapper_pid
    while True:
        out = subprocess.check_output(["/bin/ps", "-ax", "-o", "pid=,ppid=,pgid="], text=True)
        hits = []
        for ln in out.splitlines():
            parts = ln.split()
            if len(parts) == 3:
                pid, ppid, pgid = int(parts[0]), int(parts[1]), int(parts[2])
                if ppid == wrapper_pid and pgid == run_pgid and pid != wrapper_pid:
                    hits.append(pid)
        if len(hits) == 1:
            return hits[0]
        if len(hits) > 1 or time.monotonic_ns() >= deadline_ns:
            fail("SHUTDOWN_TIMEOUT", f"无法唯一归属 time 包装器子进程 (hits={len(hits)})", 1)
        time.sleep(0.01)


def rss_prefix() -> tuple[str, list[str]]:
    if platform.system() == "Darwin":
        return "bsd_time_l", ["/usr/bin/time", "-l"]
    return "gnu_time_v", ["/usr/bin/time", "-v"]


def parse_rss(tool: str, text: str) -> tuple[int, int | None]:
    if tool == "bsd_time_l":
        m_rss = re.search(r"^\s*(\d+)\s+maximum resident set size\b", text, re.M)
        if not m_rss:
            if "kern.clockrate" in text or "Operation not permitted" in text:
                fail("RSS_SANDBOX_UNSUPPORTED", "沙箱拒绝 /usr/bin/time -l 读取内存统计", 1)
            fail("RSS_PARSE_FAILED", "无法从 /usr/bin/time -l 解析 maximum resident set size", 1)
        m_fp = re.search(r"^\s*(\d+)\s+peak memory footprint\b", text, re.M)
        rss, fp = int(m_rss.group(1)), (int(m_fp.group(1)) if m_fp else None)
    else:
        m_rss = re.search(r"Maximum resident set size \(kbytes\):\s*(\d+)", text)
        if not m_rss:
            fail("RSS_PARSE_FAILED", "无法从 /usr/bin/time -v 解析 Maximum resident set size", 1)
        rss, fp = int(m_rss.group(1)) * 1024, None
    if rss <= 0 or (fp is not None and fp <= 0):
        fail("RSS_PARSE_FAILED", "解析到的 RSS/footprint 非正整数", 1)
    return rss, fp


def run_self_test_cleanup() -> None:
    tool, prefix = rss_prefix()
    # 1) 快速退出 CLI 自然退出 RSS 正例（不查 ps，避免竞态）
    cli_dir = tempfile.mkdtemp(prefix="mimi-st-cli.")
    try:
        out_f, err_f = os.path.join(cli_dir, "out"), os.path.join(cli_dir, "err")
        with open(out_f, "wb") as fo, open(err_f, "wb") as fe:
            p = subprocess.Popen(
                prefix + [sys.executable, "-c", "pass"],
                cwd=cli_dir, stdin=subprocess.DEVNULL, stdout=fo, stderr=fe, start_new_session=True,
            )
            try:
                rc = p.wait(timeout=5.0)
            finally:
                wait_reap(p, p.pid)
        if rc != 0:
            fail("RSS_PARSE_FAILED", f"自检 CLI 退出码 {rc}", 1)
        rss, _ = parse_rss(tool, Path(err_f).read_text(encoding="utf-8", errors="replace"))
    finally:
        shutil.rmtree(cli_dir, ignore_errors=True)
    if os.path.exists(cli_dir):
        fail("SHUTDOWN_TIMEOUT", "自检 CLI 临时目录未清理", 1)

    # 2) 直接通道与 time 包装器通道：忽略 SIGTERM 子进程超时 killpg 回收
    stub = (
        "import signal, sys, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); "
        "sys.stdout.write('R\\n'); sys.stdout.flush(); time.sleep(30)"
    )
    for label, wrapped in (("direct", False), ("wrapper", True)):
        td = tempfile.mkdtemp(prefix=f"mimi-st-{label}.")
        wrapper_pid = adapter_pid = -1
        try:
            out_f, err_f = os.path.join(td, "out"), os.path.join(td, "err")
            with open(out_f, "wb") as fo, open(err_f, "wb") as fe:
                cmd = (prefix if wrapped else []) + [sys.executable, "-c", stub]
                p = subprocess.Popen(cmd, cwd=td, stdin=subprocess.DEVNULL, stdout=fo, stderr=fe, start_new_session=True)
                wrapper_pid = run_pgid = p.pid
                try:
                    dl = time.monotonic_ns() + 3_000_000_000
                    while os.path.getsize(out_f) == 0:
                        if time.monotonic_ns() >= dl or p.poll() is not None:
                            fail("SHUTDOWN_TIMEOUT", f"自检 {label} 子进程未就绪", 1)
                        time.sleep(0.01)
                    adapter_pid = find_adapter_pid(wrapper_pid, run_pgid, wrapped, time.monotonic_ns() + 2_000_000_000)
                    os.kill(adapter_pid, signal.SIGTERM)
                    try:
                        p.wait(timeout=0.15)
                        fail("SHUTDOWN_TIMEOUT", f"自检 {label} 未按预期触发 SIGTERM 超时", 1)
                    except subprocess.TimeoutExpired:
                        pass
                    kill_pg(run_pgid)
                    p.wait(timeout=2.0)
                finally:
                    wait_reap(p, run_pgid)
        finally:
            shutil.rmtree(td, ignore_errors=True)
        for _ in range(50):
            if pid_gone(wrapper_pid) and pid_gone(adapter_pid):
                break
            time.sleep(0.01)
        if not (pid_gone(wrapper_pid) and pid_gone(adapter_pid)) or os.getpgrp() != MY_PGID or os.path.exists(td):
            fail("SHUTDOWN_TIMEOUT", f"自检 {label} 进程组或临时目录清理失败", 1)
    sys.stdout.write(f"SELF_TEST_CLEANUP_OK tool={tool} cli_rss_bytes={rss} direct=ok wrapper=ok\n")


def make_sandbox_env(key: str, sandbox: str) -> tuple[dict[str, str], str]:
    home, tmp, state = (os.path.join(sandbox, d) for d in ("home", "tmp", "state"))
    for d in (home, tmp, state):
        os.makedirs(d, exist_ok=True)
    env = {"PATH": "/usr/bin:/bin", "HOME": home, "TMPDIR": tmp, "LANG": "C", "LC_ALL": "C"}
    if key == "claude":
        cfg = os.path.join(sandbox, "claude-cfg")
        os.makedirs(cfg, exist_ok=True)
        env.update({
            "CLAUDE_CONFIG_DIR": cfg, "MIMI_CLAUDE_ADAPTER_STATE_DIR": state,
            "MIMI_CLAUDE_LEGACY_INDEX": "", "CLAUDE_BRIDGE_CLAUDE_BIN": os.path.join(sandbox, "missing-claude"),
        })
    else:
        gem = os.path.join(sandbox, "gemini")
        os.makedirs(gem, exist_ok=True)
        # agy-acp/src/agy/binary.ts:131 的 spawn() 在 ENOENT 下未监听 error 事件会直接退出；
        # 指向系统 /usr/bin/false（零副作用立即退出 1）既不触碰宿主 agy，也保持零生产代码改动。
        false_bin = shutil.which("false", path="/usr/bin:/bin") or os.path.join(sandbox, "missing-agy")
        env.update({
            "MIMI_AGY_ADAPTER_STATE_DIR": state, "AGY_ADAPTER_GEMINI_DIR": gem,
            "AGY_ADAPTER_APP_DATA_DIR": "cli", "AGY_ADAPTER_OTHER_APP_DATA_DIR": "other",
            "AGY_ADAPTER_AGY_BIN": false_bin,
        })
    return env, state


def verify_cli_output(key: str, mode: str, text: str, exp_name: str, exp_ver: str) -> int | None:
    if mode == "version":
        if text.strip() != f"{exp_name} {exp_ver}":
            fail("BINARY_STUB_REJECTED", f"{key} --version 输出不匹配期望版本", 1)
        return None
    try:
        cap = json.loads(text)
    except Exception:
        fail("BINARY_STUB_REJECTED", f"{key} --capabilities 不是合法 JSON", 1)
    methods = cap.get("methods") if isinstance(cap, dict) else None
    min_cnt = ADAPTER_META[key][2]
    if (not isinstance(cap, dict) or cap.get("name") != exp_name or cap.get("version") != exp_ver
            or cap.get("fullAccess") is not True or not isinstance(methods, list)
            or not all(isinstance(m, str) and m for m in methods)
            or methods != sorted(set(methods)) or len(methods) < min_cnt):
        fail("BINARY_STUB_REJECTED", f"{key} --capabilities 声明校验失败", 1)
    if key == "agy" and (PRIVATE_AGY_METHOD in methods or cap.get("preserveThreadPermissions") is not True):
        fail("BINARY_STUB_REJECTED", "agy --capabilities 私有方法泄漏或权限字段缺失", 1)
    return len(methods)


def run_cli_once(key: str, mode: str, real_bin: str, exp_name: str, exp_ver: str, timeout_ms: int, with_rss: bool):
    tool, prefix = rss_prefix()
    sandbox = tempfile.mkdtemp(prefix=f"mimi-sb-{key}-{mode}.")
    try:
        env, _ = make_sandbox_env(key, sandbox)
        out_f, err_f = os.path.join(sandbox, "out.log"), os.path.join(sandbox, "err.log")
        cmd = (prefix if with_rss else []) + [real_bin, f"--{mode}"]
        t0 = time.monotonic_ns()
        with open(out_f, "wb") as fo, open(err_f, "wb") as fe:
            p = subprocess.Popen(cmd, cwd=sandbox, env=env, stdin=subprocess.DEVNULL, stdout=fo, stderr=fe, start_new_session=True)
            try:
                try:
                    rc = p.wait(timeout=timeout_ms / 1000.0)
                except subprocess.TimeoutExpired:
                    wait_reap(p, p.pid)
                    fail("SHUTDOWN_TIMEOUT", f"{key} --{mode} 执行超时", 1)
            finally:
                wait_reap(p, p.pid)
        out_text = Path(out_f).read_text(encoding="utf-8", errors="replace")
        t1 = time.monotonic_ns()
        if rc != 0:
            fail("BINARY_STUB_REJECTED", f"{key} --{mode} 退出码 {rc}", 1)
        cnt = verify_cli_output(key, mode, out_text, exp_name, exp_ver)
        rss_pair = parse_rss(tool, Path(err_f).read_text(encoding="utf-8", errors="replace")) if with_rss else None
        return max(t1 - t0, 1) / 1e6, cnt, rss_pair
    finally:
        shutil.rmtree(sandbox, ignore_errors=True)


def run_socket_once(key: str, real_bin: str, exp_name: str, exp_ver: str, cfg: dict, with_rss: bool):
    tool, prefix = rss_prefix()
    sandbox = tempfile.mkdtemp(prefix=f"mimi-sb-{key}-sock.")
    sock_dir = tempfile.mkdtemp(prefix="mimi-cs.", dir=cfg["socket_dir"])
    sock_path = os.path.join(sock_dir, "a.sock")
    check_socket_limit(cfg["socket_dir"], sock_path)
    cli_sock = None
    try:
        env, state_dir = make_sandbox_env(key, sandbox)
        out_f, err_f = os.path.join(sandbox, "out.log"), os.path.join(sandbox, "err.log")
        cmd = (prefix if with_rss else []) + [real_bin, "--socket", sock_path]
        t0 = time.monotonic_ns()
        conn_dl = t0 + cfg["timeout_ms"] * 1_000_000
        with open(out_f, "wb") as fo, open(err_f, "wb") as fe:
            p = subprocess.Popen(cmd, cwd=sandbox, env=env, stdin=subprocess.DEVNULL, stdout=fo, stderr=fe, start_new_session=True)
            wrapper_pid = run_pgid = p.pid
            try:
                while True:
                    if p.poll() is not None:
                        fail("SOCKET_CONNECT_TIMEOUT", f"{key} 建连前早退 rc={p.returncode}", 1)
                    rem = (conn_dl - time.monotonic_ns()) / 1e9
                    if rem <= 0:
                        fail("SOCKET_CONNECT_TIMEOUT", f"{key} Unix socket 建连超时", 1)
                    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                    try:
                        s.settimeout(min(rem, 0.2))
                        s.connect(sock_path)
                        cli_sock = s
                        break
                    except OSError:
                        s.close()
                        time.sleep(min(cfg["poll_ms"] / 1000.0, max(0.0, (conn_dl - time.monotonic_ns()) / 1e9)))
                t_sock = time.monotonic_ns()
                req = (json.dumps({
                    "jsonrpc": "2.0", "id": 1, "method": "initialize",
                    "params": {"clientInfo": {"name": "mimi-coldstart-bench", "version": "0.0.1"}},
                }) + "\n").encode("utf-8")
                rpc_dl = time.monotonic_ns() + cfg["rpc_timeout_ms"] * 1_000_000
                sent, mv = 0, memoryview(req)
                while sent < len(req):
                    rem = (rpc_dl - time.monotonic_ns()) / 1e9
                    if rem <= 0:
                        fail("RPC_TIMEOUT", f"{key} initialize 发送超时", 1)
                    cli_sock.settimeout(rem)
                    try:
                        n = cli_sock.send(mv[sent:])
                    except OSError:
                        fail("RPC_TIMEOUT", f"{key} initialize 发送失败", 1)
                    if n <= 0:
                        fail("RPC_TIMEOUT", f"{key} initialize 连接断开", 1)
                    sent += n
                buf = bytearray()
                while b"\n" not in buf:
                    rem = (rpc_dl - time.monotonic_ns()) / 1e9
                    if rem <= 0:
                        fail("RPC_TIMEOUT", f"{key} initialize 响应超时", 1)
                    cli_sock.settimeout(rem)
                    try:
                        chunk = cli_sock.recv(4096)
                    except OSError:
                        fail("RPC_TIMEOUT", f"{key} initialize 读取失败", 1)
                    if not chunk:
                        fail("RPC_TIMEOUT", f"{key} initialize 未返回完整 NDJSON 行", 1)
                    buf.extend(chunk)
                    if len(buf) > MAX_RPC_LINE_BYTES:
                        fail("RPC_TIMEOUT", f"{key} initialize 响应超过 {MAX_RPC_LINE_BYTES} 字节", 1)
                t_init = max(t_sock, time.monotonic_ns())
                try:
                    resp = json.loads(bytes(buf.split(b"\n", 1)[0]).decode("utf-8"))
                except Exception:
                    fail("RPC_TIMEOUT", f"{key} initialize 响应非合法 JSON", 1)
                exp_os = "macos" if platform.system() == "Darwin" else platform.system().lower()
                res = resp.get("result") if isinstance(resp, dict) else None
                if (not isinstance(resp, dict) or resp.get("jsonrpc") != "2.0" or resp.get("id") != 1
                        or "error" in resp or not isinstance(res, dict)
                        or res.get("userAgent") != f"{exp_name}/{exp_ver}"
                        or not isinstance(res.get("codexHome"), str)
                        or os.path.realpath(res["codexHome"]) != os.path.realpath(state_dir)
                        or res.get("platformFamily") != "unix" or res.get("platformOs") != exp_os):
                    fail("RPC_TIMEOUT", f"{key} initialize 握手字段校验失败", 1)
                if p.poll() is not None:
                    fail("SHUTDOWN_TIMEOUT", f"{key} 握手后意外退出", 1)
                cli_sock.close(); cli_sock = None
                adapter_pid = find_adapter_pid(wrapper_pid, run_pgid, with_rss, time.monotonic_ns() + 1_000_000_000)
                os.kill(adapter_pid, signal.SIGTERM)
                try:
                    rc = p.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    wait_reap(p, run_pgid)
                    fail("SHUTDOWN_TIMEOUT", f"{key} SIGTERM 关闭超时", 1)
                if rc != 0:
                    fail("SHUTDOWN_TIMEOUT", f"{key} SIGTERM 非零退出 rc={rc}", 1)
            finally:
                if cli_sock is not None:
                    try: cli_sock.close()
                    except OSError: pass
                wait_reap(p, run_pgid)
        rss_pair = parse_rss(tool, Path(err_f).read_text(encoding="utf-8", errors="replace")) if with_rss else None
        return max(t_sock - t0, 1) / 1e6, max(t_init - t0, 1) / 1e6, rss_pair
    finally:
        shutil.rmtree(sock_dir, ignore_errors=True)
        shutil.rmtree(sandbox, ignore_errors=True)


def nrank(vals: list, p: int):
    s = sorted(vals)
    return s[max(0, min(len(s) - 1, math.ceil((p / 100.0) * len(s)) - 1))]


def summarize_ms(warm: list[float], samp: list[float]) -> dict:
    runs = len(samp)
    rank = math.ceil(0.95 * runs)
    return {
        "warmupSamplesMs": warm, "firstRunMs": warm[0] if warm else None,
        "runs": runs, "samplesMs": samp, "meanMs": sum(samp) / runs,
        "p50Ms": nrank(samp, 50), "p95Ms": nrank(samp, 95),
        "minMs": min(samp), "maxMs": max(samp), "iqrMs": nrank(samp, 75) - nrank(samp, 25),
        "p95Rank1Based": rank, "p95EqualsMax": rank == runs,
    }


def summarize_rss(vals: list[int]) -> dict:
    return {"samples": vals, "medianBytes": nrank(vals, 50), "maxBytes": max(vals)}


def git_state(root_dir: str) -> tuple[str, bool]:
    sha = subprocess.check_output(["git", "-C", root_dir, "rev-parse", "HEAD"], text=True).strip()
    dirty = bool(subprocess.check_output(["git", "-C", root_dir, "status", "--porcelain"], text=True).strip())
    return sha, dirty


def check_reuse_meta(bin_path: str, meta_path: str, expected: dict) -> None:
    if not (os.path.isfile(bin_path) and os.path.isfile(meta_path)):
        fail("REUSE_META_MISMATCH", "缓存产物与 .meta.json 不成对", 2)
    try:
        meta = json.loads(Path(meta_path).read_text(encoding="utf-8"))
    except Exception:
        fail("REUSE_META_MISMATCH", "缓存 .meta.json 非法 JSON", 2)
    req = {"gitCommitSha", "worktreeDirty", "bunVersion", "bunRevision", "buildTarget", "lockfileSha256", "binarySha256"}
    if not isinstance(meta, dict) or set(meta.keys()) != req:
        fail("REUSE_META_MISMATCH", "缓存 .meta.json 字段集合不匹配", 2)
    for k in req - {"binarySha256"}:
        if meta.get(k) != expected[k]:
            fail("REUSE_META_MISMATCH", f"缓存元数据 {k} 不匹配", 2)
    if meta.get("binarySha256") != sha256_file(bin_path):
        fail("REUSE_META_SHA_MISMATCH", "缓存二进制 SHA-256 与 .meta.json 不一致", 2)


def main() -> None:
    root_dir = sys.argv[1]
    cfg = parse_args(sys.argv[2:])
    if cfg["self_test_cleanup"]:
        run_self_test_cleanup()
        return

    sha_before, dirty_before = git_state(root_dir)
    if dirty_before and not cfg["allow_dirty"]:
        fail("DIRTY_WORKTREE_REJECTED", "正式模式要求工作区干净（烟测请显式传 --allow-dirty）", 2)
    check_socket_limit(cfg["socket_dir"])

    t_os = {"Darwin": "darwin", "Linux": "linux"}.get(platform.system())
    t_arch = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "x64", "amd64": "x64"}.get(platform.machine())
    if not t_os or not t_arch:
        fail("INVALID_ARGS", "不支持的操作系统或 CPU 架构", 2)
    build_target = f"bun-{t_os}-{t_arch}"
    selected = ["claude", "agy"] if cfg["adapter"] == "all" else [cfg["adapter"]]
    is_official = not (cfg["reuse"] or cfg["allow_dirty"] or cfg["claude_bin"] or cfg["agy_bin"])

    # 显式诊断路径提前做只读前置校验（零启动、不依赖编译）
    for k in selected:
        p = cfg[f"{k}_bin"]
        if p:
            preflight_binary(p)

    bun_bin = shutil.which("bun")
    if not bun_bin:
        fail("BUN_VERSION_MISMATCH", "PATH 中未找到 bun", 2)
    bun_ver = subprocess.check_output([bun_bin, "--version"], text=True).strip()
    bun_rev = subprocess.check_output([bun_bin, "--revision"], text=True).strip()
    pins = {k: Path(root_dir, "bridges", ADAPTER_META[k][0], ".bun-version").read_text(encoding="utf-8").strip() for k in ("claude", "agy")}
    if is_official and (bun_ver != pins["claude"] or bun_ver != pins["agy"]):
        fail("BUN_VERSION_MISMATCH", f"Bun 版本 {bun_ver} 与锁定版本不一致", 2)

    cache_root = subprocess.check_output(["bash", os.path.join(root_dir, "scripts", "development-cache-path.sh"), "adapter-bench"], text=True).strip()
    os.makedirs(os.path.join(cache_root, "runs"), exist_ok=True)
    run_tag = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    run_dir = tempfile.mkdtemp(prefix=f"run-{run_tag}-{os.getpid()}.", dir=os.path.join(cache_root, "runs"))
    src_ready = False

    def prepare_src() -> str:
        nonlocal src_ready
        src_dir = os.path.join(run_dir, "src")
        if not src_ready:
            os.makedirs(src_dir, exist_ok=True)
            paths = ["bridges/appserver-kit", "bridges/claude-sdk", "bridges/agy-acp"]
            if is_official or not dirty_before:
                cmd = ["git", "-C", root_dir, "archive", "--format=tar", "HEAD", *paths]
            else:
                cmd = ["tar", "-C", root_dir, "--exclude=node_modules", "--exclude=dist", "-cf", "-", *paths]
            p1 = subprocess.Popen(cmd, stdout=subprocess.PIPE)
            p2 = subprocess.Popen(["tar", "-x", "-C", src_dir], stdin=p1.stdout)
            p1.stdout.close()
            if p2.wait() != 0 or p1.wait() != 0:
                fail("INVALID_ARGS", "导出构建源码快照失败", 1)
            src_ready = True
        return src_dir

    def build_one(dir_name: str, out_bin: str) -> float:
        src_dir = prepare_src()
        cwd = os.path.join(src_dir, "bridges", dir_name)
        t0 = time.monotonic_ns()
        subprocess.run([bun_bin, "install", "--frozen-lockfile", "--omit", "optional"], cwd=cwd, stdout=sys.stderr, check=True)
        subprocess.run([bun_bin, "build", "--compile", "--minify", f"--target={build_target}", "src/main.ts", "--outfile", out_bin], cwd=cwd, stdout=sys.stderr, check=True)
        return max(time.monotonic_ns() - t0, 1) / 1e6

    try:
        os.makedirs(os.path.join(run_dir, "bin"), exist_ok=True)
        tool, _ = rss_prefix()
        adapters_out = {}
        derived_eligible = (not dirty_before) and (len(selected) == 2)
        for k in selected:
            dir_name, bin_name, _ = ADAPTER_META[k]
            exp_bin = cfg[f"{k}_bin"]
            wt_bridge = os.path.join(root_dir, "bridges", dir_name)
            pkg_ver = json.loads(Path(wt_bridge, "package.json").read_text(encoding="utf-8"))["version"]
            lock_sha = sha256_file(os.path.join(wt_bridge, "bun.lock"))
            build_ms, reuse_verified = None, False
            if exp_bin:
                final_bin, src_kind = exp_bin, "diagnostic_explicit_path"
                disk_state, label = "diagnostic_unpurged_page_cache", f"diagnostic:{bin_name}"
            elif cfg["reuse"]:
                sub = "smoke-cache-dirty" if dirty_before else "smoke-cache"
                cdir = os.path.join(cache_root, sub, sha_before, build_target, f"bun-{bun_ver}")
                cbin, cmeta = os.path.join(cdir, bin_name), os.path.join(cdir, f"{bin_name}.meta.json")
                exp_meta = {"gitCommitSha": sha_before, "worktreeDirty": dirty_before, "bunVersion": bun_ver, "bunRevision": bun_rev, "buildTarget": build_target, "lockfileSha256": lock_sha}
                if os.path.exists(cbin) or os.path.exists(cmeta):
                    check_reuse_meta(cbin, cmeta, exp_meta)
                    final_bin, src_kind, reuse_verified = cbin, "reused_verified_cache", True
                    disk_state, label = "reused_unpurged_page_cache", f"smoke-cache:{bin_name}"
                else:
                    os.makedirs(cdir, exist_ok=True)
                    tmp_bin = os.path.join(run_dir, "bin", bin_name)
                    build_ms = build_one(dir_name, tmp_bin)
                    meta_doc = {**exp_meta, "binarySha256": sha256_file(tmp_bin)}
                    os.replace(tmp_bin, cbin)
                    tmp_meta = f"{cmeta}.tmp.{os.getpid()}"
                    Path(tmp_meta).write_text(json.dumps(meta_doc, indent=2) + "\n", encoding="utf-8")
                    os.replace(tmp_meta, cmeta)
                    final_bin, disk_state, label = cbin, "post_build_warm_page_cache", f"smoke-cache:{bin_name}"
                    src_kind = "compiled_smoke_dirty" if dirty_before else "reused_verified_cache"
            else:
                final_bin = os.path.join(run_dir, "bin", bin_name)
                build_ms = build_one(dir_name, final_bin)
                snap_bridge = os.path.join(run_dir, "src", "bridges", dir_name)
                pkg_ver = json.loads(Path(snap_bridge, "package.json").read_text(encoding="utf-8"))["version"]
                lock_sha = sha256_file(os.path.join(snap_bridge, "bun.lock"))
                disk_state = "post_build_warm_page_cache"
                src_kind = "compiled_isolated_run" if is_official else "compiled_smoke_dirty"
                label = f"{'isolated-run' if is_official else 'isolated-smoke'}:{bin_name}"

            real_bin, magic_hex, size_b, sha_bin_before = preflight_binary(final_bin)
            warm, runs, rss_runs = cfg["warmup"], cfg["runs"], cfg["rss_runs"]
            vw, vs, cw, cs, skw, sks, inw, ins = [], [], [], [], [], [], [], []
            decl_cnt = 0
            for i in range(warm + runs):
                ms, _, _ = run_cli_once(k, "version", real_bin, bin_name, pkg_ver, cfg["timeout_ms"], False)
                (vw if i < warm else vs).append(ms)
            for i in range(warm + runs):
                ms, cnt, _ = run_cli_once(k, "capabilities", real_bin, bin_name, pkg_ver, cfg["timeout_ms"], False)
                decl_cnt = cnt
                (cw if i < warm else cs).append(ms)
            for i in range(warm + runs):
                sm, im, _ = run_socket_once(k, real_bin, bin_name, pkg_ver, cfg, False)
                (skw if i < warm else sks).append(sm)
                (inw if i < warm else ins).append(im)
            mem = {"memoryScope": "startup_to_initialize_and_exit_peak_rss_not_steady_idle", "rssUnit": "bytes"}
            for md in ("version", "capabilities", "socket"):
                rs, fps = [], []
                for _ in range(rss_runs):
                    pair = run_socket_once(k, real_bin, bin_name, pkg_ver, cfg, True)[2] if md == "socket" else run_cli_once(k, md, real_bin, bin_name, pkg_ver, cfg["timeout_ms"], True)[2]
                    rs.append(pair[0])
                    if pair[1] is not None:
                        fps.append(pair[1])
                mem[md] = {"rssRuns": rss_runs, "startupPeakRssBytes": summarize_rss(rs), "startupPeakFootprintBytes": summarize_rss(fps) if len(fps) == rss_runs else None}
            sha_bin_after = sha256_file(real_bin)
            if sha_bin_before != sha_bin_after:
                fail("SHA_DRIFT", f"{k} 采样期间二进制 SHA-256 漂移", 1)
            bun_match = bun_ver == pins[k]
            adapters_out[k] = {
                "name": bin_name, "version": pkg_ver, "expectedVersion": pkg_ver, "versionMatchesPackageJson": True,
                "bunVersionPinned": pins[k], "bunVersionMatchesPinned": bun_match, "bunRevision": bun_rev,
                "buildTarget": build_target, "lockfileSha256": lock_sha, "binaryLabel": label, "source": src_kind,
                "reuseVerified": reuse_verified, "diskCacheState": disk_state, "buildDurationMs": build_ms,
                "binarySizeBytes": size_b, "sha256Before": sha_bin_before, "sha256After": sha_bin_after,
                "declaredMethodCount": decl_cnt,
                "verification": {
                    "magicHex": magic_hex, "shebangRejected": True, "sizeCheckPassed": True, "versionChecksPassed": True,
                    "capabilitiesChecksPassed": True, "initializeRpcChecksPassed": True, "privateMethodHidden": True, "allGracefulExitZero": True,
                },
                "metrics": {"versionMs": summarize_ms(vw, vs), "capabilitiesMs": summarize_ms(cw, cs), "socketReadyMs": summarize_ms(skw, sks), "initializeReadyMs": summarize_ms(inw, ins)},
                "memory": mem,
            }
            derived_eligible = derived_eligible and src_kind == "compiled_isolated_run" and bun_match

        sha_after, dirty_after = git_state(root_dir)
        if sha_after != sha_before:
            fail("SHA_DRIFT", "采样期间 git HEAD 漂移", 1)
        if not cfg["allow_dirty"] and dirty_after:
            fail("DIRTY_WORKTREE_REJECTED", "采样期间工作区变为脏状态", 1)
        cpu = platform.processor() or platform.machine() or "unknown"
        if platform.system() == "Darwin":
            try:
                cpu = subprocess.check_output(["/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip() or cpu
            except Exception:
                pass
        doc = {
            "schemaVersion": 1, "benchmark": "adapters.coldstart",
            "timestampUtc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "gitCommitShaBefore": sha_before, "gitCommitShaAfter": sha_after,
            "worktreeDirtyBefore": dirty_before, "worktreeDirtyAfter": dirty_after,
            "eligibleForOfficialBaseline": derived_eligible and (not dirty_after),
            "environment": {
                "os": platform.system(), "osVersion": platform.mac_ver()[0] or platform.release(),
                "arch": platform.machine(), "cpuModel": cpu, "bunVersion": bun_ver, "bunRevision": bun_rev, "rssTool": tool,
            },
            "config": {
                "runs": cfg["runs"], "warmup": cfg["warmup"], "rssRuns": cfg["rss_runs"],
                "pollMs": cfg["poll_ms"], "timeoutMs": cfg["timeout_ms"], "rpcTimeoutMs": cfg["rpc_timeout_ms"],
                "socketPathLimitBytes": SOCKET_LIMIT, "modeOrder": ["version", "capabilities", "socket"],
            },
            "adapters": adapters_out,
        }
        out = json.dumps(doc, indent=2) + "\n"
        if cfg["json_out"]:
            os.makedirs(os.path.dirname(os.path.abspath(cfg["json_out"])), exist_ok=True)
            Path(cfg["json_out"]).write_text(out, encoding="utf-8")
        else:
            sys.stdout.write(out)
    finally:
        shutil.rmtree(run_dir, ignore_errors=True)


main()
PY
