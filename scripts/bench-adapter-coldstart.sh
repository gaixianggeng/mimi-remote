#!/usr/bin/env bash
# M0.2 Adapter 冷启动与启动峰值 RSS 基准脚本（零生产代码修改）。
# 正式模式：按采样前解析的一次性 sha_before 执行 git archive，在仓库外独占目录新装锁定依赖并显式 --target 编译。
# 烟测模式：--reuse 读写独立 smoke-cache[-dirty]/ 并强校验 .meta.json 与实测 SHA-256。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v python3 >/dev/null 2>&1 || { printf 'ERROR_CODE=INVALID_ARGS: 缺少 python3\n' >&2; exit 2; }

exec python3 - "$ROOT_DIR" "$@" <<'PY'
from __future__ import annotations

import atexit
import errno
import hashlib
import io
import json
import math
import os
import platform
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import contextmanager, redirect_stderr
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable

OFFICIAL_RUNS = 10
OFFICIAL_WARMUP = 1
OFFICIAL_RSS_RUNS = 3
MAX_BEFORE_LOAD_AVG_1M = 4
MAX_AFTER_LOAD_AVG_1M = 8
MIN_BINARY_BYTES = 10 * 1024 * 1024
SOCKET_LIMIT = 100
SOCKET_DIR_PREFIX = "mimi-cs."
MKDTEMP_RANDOM_LEN = 8  # CPython tempfile.mkdtemp 固定生成 8 字符随机后缀
MAX_RPC_LINE_BYTES = 65536
ARCHIVE_TIMEOUT_S = 120.0
BUILD_TIMEOUT_S = 300.0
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
_TRACK_LOCK = threading.RLock()
_IN_CRITICAL_SECTION = 0
_IN_FINAL_CLEANUP = False
_CANCEL_SIGNAL = 0
_PENDING_EXIT_SIGNAL = 0
ACTIVE_LEASES: set[ProcessGroupLease] = set()
ACTIVE_DIRS: set[str] = set()

USAGE = """用法: bash ./scripts/bench-adapter-coldstart.sh [选项]
  --runs <int>                正式延迟采样轮数（默认 10）
  --warmup <int>              预热轮数（默认 1；0 时 firstRunMs=null）
  --rss-runs <int>            独立 RSS 采样轮数（默认 3）
  --adapter <all|claude|agy>  目标适配器（默认 all）
  --reuse                     仅限烟测：复用并强校验 smoke-cache[-dirty]/ 产物
  --allow-dirty               仅限烟测：允许脏工作区（永不具正式资格）
  --allow-busy                仅限烟测：允许非空闲宿主（永不具正式资格）
  --claude-bin <path>         仅限诊断：指定 mimi-claude-adapter 路径
  --agy-bin <path>            仅限诊断：指定 mimi-agy-adapter 路径
  --socket-dir <dir>          临时 Unix socket 根目录（默认 /tmp）
  --timeout-ms <int>          启动与建连超时毫秒（默认 10000）
  --rpc-timeout-ms <int>      initialize RPC 超时毫秒（默认 5000）
  --poll-ms <float>           socket 轮询间隔毫秒（默认 1）
  --json-out <path>           写入脱敏 JSON（省略则写 stdout）
  --self-test-cleanup         演练 CLI RSS、进程组租约/PGID 复用、无锁信号取消、100B→102B 边界与 40ms 计时
  -h, --help                  显示此帮助
"""


def fail(code: str, msg: str, rc: int = 1) -> None:
    sys.stderr.write(f"ERROR_CODE={code}: {msg}\n")
    raise SystemExit(rc)


def _check_cancelled() -> None:
    global _CANCEL_SIGNAL, _PENDING_EXIT_SIGNAL
    if _IN_FINAL_CLEANUP:
        if _CANCEL_SIGNAL:
            _PENDING_EXIT_SIGNAL = _CANCEL_SIGNAL
            _CANCEL_SIGNAL = 0
        return
    if _CANCEL_SIGNAL and _IN_CRITICAL_SECTION == 0:
        sig = _CANCEL_SIGNAL
        _CANCEL_SIGNAL = 0
        raise SystemExit(128 + sig)


@contextmanager
def _critical_section():
    """在极短的进程/目录创建与登记临界区内延迟信号异常，避免信号处理器触碰任何锁或打断登记交界。"""
    global _IN_CRITICAL_SECTION
    is_main = threading.current_thread() is threading.main_thread()
    if is_main:
        _IN_CRITICAL_SECTION += 1
    try:
        yield
    finally:
        if is_main:
            _IN_CRITICAL_SECTION -= 1
            _check_cancelled()


def _sig_abort(signum: int, _frame: object) -> None:
    """异步信号安全处理器：绝不获取锁；最终清理期间只记录取消状态不提前中断，其余在临界区外抛 SystemExit。"""
    global _CANCEL_SIGNAL, _PENDING_EXIT_SIGNAL
    _CANCEL_SIGNAL = signum
    if _IN_FINAL_CLEANUP:
        _PENDING_EXIT_SIGNAL = signum
        return
    if _IN_CRITICAL_SECTION == 0:
        _CANCEL_SIGNAL = 0
        raise SystemExit(128 + signum)


def kill_pg(run_pgid: int, sig: int = signal.SIGKILL) -> None:
    """仅向调用方通过未回收组长租约锁定归属的专属进程组发信号；绝不按 ps 快照逐 PID 回退发信号。"""
    if run_pgid <= 0 or run_pgid == MY_PGID:
        return
    try:
        os.killpg(run_pgid, sig)
    except (ProcessLookupError, PermissionError):
        # ESRCH：组已空；macOS XNU 在组内仅剩 zombie 组长（无存活成员）时返回 EPERM。
        pass


def _wait_pid_exit_no_reap(pid: int, timeout_s: float) -> bool:
    """阻塞等待 pid 退出但保持 zombie 未被 reap，锁住 PID/PGID 防止内核复用。True=已退出，False=超时。"""
    if hasattr(select, "kqueue") and hasattr(select, "KQ_FILTER_PROC"):
        kq = select.kqueue()
        try:
            ev = select.kevent(
                pid,
                filter=select.KQ_FILTER_PROC,
                flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                fflags=select.KQ_NOTE_EXIT,
            )
            dl = time.monotonic() + max(0.0, timeout_s)
            while True:
                rem = max(0.0, dl - time.monotonic())
                try:
                    got = kq.control([ev], 1, rem)
                except InterruptedError:
                    _check_cancelled()
                    if time.monotonic() >= dl:
                        return False
                    continue
                except ProcessLookupError:
                    return True
                if not got:
                    return False
                e0 = got[0]
                if e0.flags & select.KQ_EV_ERROR:
                    if e0.data == errno.ESRCH:
                        return True
                    raise OSError(e0.data, os.strerror(e0.data))
                return True
        finally:
            kq.close()
    if hasattr(os, "waitid") and hasattr(os, "WNOWAIT"):
        if timeout_s <= 0:
            res = os.waitid(os.P_PID, pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
            return res is not None
        dl = time.monotonic() + timeout_s
        done_ev = threading.Event()
        exited = [False]
        def _watcher() -> None:
            try:
                os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT)
                exited[0] = True
            except ChildProcessError:
                exited[0] = True
            finally:
                done_ev.set()
        t = threading.Thread(target=_watcher, daemon=True)
        t.start()
        return done_ev.wait(max(0.0, dl - time.monotonic())) and exited[0]
    raise RuntimeError("当前平台缺少 kqueue 或 waitid(WNOWAIT)")


class ProcessGroupLease:
    """绑定单个独立进程组组长生命周期的租约：仅在组长尚未被 wait() 回收时才允许向该 PGID 发信号。"""

    def __init__(self, proc: subprocess.Popen, kill_fn: Callable[..., None] | None = None) -> None:
        self.proc = proc
        self.pgid = proc.pid
        self.reaped = proc.returncode is not None
        self._lock = threading.RLock()
        self._kill_fn = kill_fn or kill_pg

    def _emit_pg(self, sig: int) -> None:
        if self._kill_fn is kill_pg:
            kill_pg(self.pgid, sig)
        else:
            try:
                self._kill_fn(self.pgid, sig)
            except TypeError:
                self._kill_fn(self.pgid)

    def has_exited_without_reap(self) -> bool:
        if self.reaped or self.proc.returncode is not None:
            return True
        return _wait_pid_exit_no_reap(self.proc.pid, 0.0)

    def wait_exit_without_reap(self, timeout_s: float) -> bool:
        if self.reaped or self.proc.returncode is not None:
            return True
        return _wait_pid_exit_no_reap(self.proc.pid, timeout_s)

    def signal_group_if_unreaped(self, sig: int = signal.SIGKILL) -> bool:
        with _critical_section():
            with self._lock:
                if self.reaped or self.proc.returncode is not None:
                    self.reaped = True
                    return False
                self._emit_pg(sig)
                return True

    def kill_and_reap(self) -> int | None:
        """严格顺序：仅当组长未被回收时先杀整组，再 wait() 回收组长并永久置 reaped=True。"""
        with _critical_section():
            with self._lock:
                if self.reaped or self.proc.returncode is not None:
                    self.reaped = True
                    unregister_lease(self)
                    return self.proc.returncode
                self._emit_pg(signal.SIGKILL)
                try:
                    self.proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    if self.proc.returncode is None:
                        self._emit_pg(signal.SIGKILL)
                        try:
                            self.proc.wait(timeout=1.0)
                        except subprocess.TimeoutExpired:
                            pass
                if self.proc.returncode is not None:
                    self.reaped = True
                    unregister_lease(self)
                return self.proc.returncode


def register_lease(lease: ProcessGroupLease) -> None:
    if lease.pgid > 0 and lease.pgid != MY_PGID:
        with _critical_section():
            with _TRACK_LOCK:
                ACTIVE_LEASES.add(lease)


def unregister_lease(lease: ProcessGroupLease) -> None:
    with _TRACK_LOCK:
        ACTIVE_LEASES.discard(lease)


def spawn_pg_lease(cmd: list[str], *, on_before_register: Callable[[], None] | None = None, **kwargs: object) -> ProcessGroupLease:
    """在临界区内原子创建独立进程组并登记租约，杜绝创建与登记交界处收到信号导致泄漏。"""
    kwargs["start_new_session"] = True
    with _critical_section():
        proc = subprocess.Popen(cmd, **kwargs)  # type: ignore[arg-type]
        if on_before_register is not None:
            on_before_register()
        lease = ProcessGroupLease(proc)
        with _TRACK_LOCK:
            ACTIVE_LEASES.add(lease)
    return lease


def mk_tracked_dir(prefix: str, parent: str | None = None, *, on_before_register: Callable[[], None] | None = None) -> str:
    """在临界区内原子创建并登记临时目录，杜绝创建与登记交界处收到信号导致泄漏。"""
    with _critical_section():
        d = tempfile.mkdtemp(prefix=prefix, dir=parent)
        if on_before_register is not None:
            on_before_register()
        with _TRACK_LOCK:
            ACTIVE_DIRS.add(d)
    return d


def rm_tracked_dir(d: str | None) -> None:
    if not d:
        return
    with _critical_section():
        try:
            shutil.rmtree(d, ignore_errors=True)
        finally:
            with _TRACK_LOCK:
                ACTIVE_DIRS.discard(d)


def _cleanup_all(raise_if_signaled: bool = False) -> None:
    """最终清理屏蔽后续 SIGINT/SIGTERM 抛出的 SystemExit，确保所有租约与目录回收完成后才退出。"""
    global _IN_FINAL_CLEANUP, _CANCEL_SIGNAL, _PENDING_EXIT_SIGNAL
    prev = _IN_FINAL_CLEANUP
    _IN_FINAL_CLEANUP = True
    if _CANCEL_SIGNAL:
        _PENDING_EXIT_SIGNAL = _CANCEL_SIGNAL
        _CANCEL_SIGNAL = 0
    try:
        while True:
            with _TRACK_LOCK:
                leases = list(ACTIVE_LEASES)
                dirs = list(ACTIVE_DIRS)
            if not leases and not dirs:
                break
            for lease in leases:
                try:
                    lease.kill_and_reap()
                except Exception:
                    unregister_lease(lease)
            for d in dirs:
                try:
                    shutil.rmtree(d, ignore_errors=True)
                finally:
                    with _TRACK_LOCK:
                        ACTIVE_DIRS.discard(d)
    finally:
        _IN_FINAL_CLEANUP = prev
    if raise_if_signaled and not _IN_FINAL_CLEANUP and _PENDING_EXIT_SIGNAL:
        sig = _PENDING_EXIT_SIGNAL
        _PENDING_EXIT_SIGNAL = 0
        raise SystemExit(128 + sig)


def graceful_shutdown_lease(lease: ProcessGroupLease, with_rss: bool, timeout_s: float = 2.0) -> tuple[bool, int | None]:
    """
    仅向本轮持有租约且组长尚未 reap 的专属进程组发优雅终止信号（绝不按 ps 查子 PID 调 os.kill）：
    - 直接通道：SIGTERM；
    - time -l/-v 包装器通道：SIGINT（BSD/GNU time 原生忽略 SIGINT，等待适配器优雅退出 0 后打印完整 RSS 并自然退出）。
    """
    if lease.reaped or lease.proc.returncode is not None:
        return True, lease.proc.returncode
    sig = signal.SIGINT if with_rss else signal.SIGTERM
    if not lease.signal_group_if_unreaped(sig):
        return True, lease.proc.returncode
    exited = lease.wait_exit_without_reap(timeout_s)
    rc = lease.kill_and_reap()
    return exited, rc


atexit.register(_cleanup_all)
signal.signal(signal.SIGTERM, _sig_abort)
signal.signal(signal.SIGINT, _sig_abort)


def run_pg_cmd(cmd: list[str], cwd: str, timeout_s: float, label: str, stdout_target: object = None) -> None:
    out_stream = sys.stderr if stdout_target is None else stdout_target
    lease = spawn_pg_lease(cmd, cwd=cwd, stdin=subprocess.DEVNULL, stdout=out_stream)
    timed_out = False
    try:
        exited = lease.wait_exit_without_reap(timeout_s)
        if not exited:
            timed_out = True
            lease.signal_group_if_unreaped()
    finally:
        rc = lease.kill_and_reap()
    if timed_out:
        fail("BUILD_TIMEOUT", f"{label} 执行超时 ({timeout_s}s)", 1)
    if rc != 0:
        fail("BUILD_FAILED", f"{label} 失败 rc={rc}", 1)


def _read_ps_args_for_pid(pid: int) -> str:
    try:
        return subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "args="], text=True, stderr=subprocess.DEVNULL).strip()
    except Exception:
        return ""


def _args_has_codex_exec(comm: str, args_line: str) -> bool:
    """在剥离 comm 可执行路径前缀后，仅按精确单词匹配 exec 子命令（防止含空格/含 exec 目录路径误报）。"""
    s = args_line.strip()
    if not s:
        return False
    if comm and s.startswith(comm) and (len(s) == len(comm) or s[len(comm)].isspace()):
        tail = s[len(comm):].strip()
        tokens = tail.split() if tail else []
    else:
        parts = s.split()
        tokens = parts[1:] if len(parts) >= 2 else []
    return "exec" in tokens


def detect_busy_processes(comm_table: str, self_pid: int, read_args_for_pid: Callable[[int], str]) -> tuple[bool, bool]:
    """
    基于独立可执行文件名字段（ps -ax -o pid=,comm=）识别 xcodebuild/xctest/codex：
    - 保留含空格的完整可执行路径后取 basename；
    - 仅在识别到 codex（或 xcrun）时才按 PID 读取参数，不记录或输出任何命令行/路径。
    """
    has_codex_exec = False
    has_xcodebuild = False
    for ln in comm_table.splitlines():
        m = re.match(r"^\s*(\d+)\s+(.+?)\s*$", ln)
        if not m:
            continue
        pid = int(m.group(1))
        if pid == self_pid:
            continue
        comm = m.group(2)
        exe = os.path.basename(comm)
        if exe == "ps":
            continue
        if exe in ("xcodebuild", "xctest"):
            has_xcodebuild = True
        elif exe == "codex" and not has_codex_exec:
            if _args_has_codex_exec(comm, read_args_for_pid(pid)):
                has_codex_exec = True
        elif exe == "xcrun" and not has_xcodebuild:
            args_line = read_args_for_pid(pid).strip()
            tail = args_line[len(comm):].strip() if args_line.startswith(comm) else " ".join(args_line.split()[1:])
            toks = tail.split() if tail else []
            if any(os.path.basename(t) in ("xcodebuild", "xctest") for t in toks if not t.startswith("-")):
                has_xcodebuild = True
        if has_codex_exec and has_xcodebuild:
            break
    return has_codex_exec, has_xcodebuild


def sample_host_load() -> dict:
    """采样 1 分钟负载均值与是否存在 codex exec / xcodebuild(xctest) 进程（仅返回布尔值，绝不记录命令行或路径）。"""
    load_1m = round(float(os.getloadavg()[0]), 4)
    if not math.isfinite(load_1m) or load_1m < 0:
        fail("HOST_LOAD_PROBE_FAILED", "无法读取有效 1 分钟负载均值", 1)
    try:
        comm_table = subprocess.check_output(["/bin/ps", "-ax", "-o", "pid=,comm="], text=True, stderr=subprocess.DEVNULL)
    except Exception:
        fail("HOST_LOAD_PROBE_FAILED", "无法通过 /bin/ps 探测后台重负载进程", 1)
    has_codex_exec, has_xcodebuild = detect_busy_processes(comm_table, os.getpid(), _read_ps_args_for_pid)
    return {"loadAvg1m": load_1m, "hasCodexExec": has_codex_exec, "hasXcodebuild": has_xcodebuild}


def build_host_load_doc(before: dict, after: dict, allow_busy: bool) -> dict:
    passed = (
        before["loadAvg1m"] < MAX_BEFORE_LOAD_AVG_1M
        and after["loadAvg1m"] < MAX_AFTER_LOAD_AVG_1M
        and (not before["hasCodexExec"]) and (not before["hasXcodebuild"])
        and (not after["hasCodexExec"]) and (not after["hasXcodebuild"])
    )
    return {
        "allowBusyFlag": allow_busy,
        "before": before,
        "after": after,
        "idleGate": {
            "maxBeforeLoadAvg1m": MAX_BEFORE_LOAD_AVG_1M,
            "maxAfterLoadAvg1m": MAX_AFTER_LOAD_AVG_1M,
            "requireNoCodexExec": True,
            "requireNoXcodebuild": True,
            "passed": passed,
        },
    }


def parse_uint(flag: str, raw: str, min_val: int) -> int:
    if not re.fullmatch(r"[0-9]+", raw):
        fail("INVALID_ARGS", f"{flag} 必须为非负整数", 2)
    val = int(raw)
    if val < min_val:
        fail("INVALID_ARGS", f"{flag} 必须 >= {min_val}", 2)
    return val


def parse_args(argv: list[str]) -> dict:
    cfg = {
        "runs": OFFICIAL_RUNS, "warmup": OFFICIAL_WARMUP, "rss_runs": OFFICIAL_RSS_RUNS, "adapter": "all",
        "reuse": False, "allow_dirty": False, "allow_busy": False, "claude_bin": "", "agy_bin": "",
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
        elif a == "--allow-busy": cfg["allow_busy"] = True; i += 1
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


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(fp: str) -> str:
    h = hashlib.sha256()
    with open(fp, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def check_socket_limit(sock_dir: str, concrete: str = "") -> None:
    if not os.path.isdir(sock_dir):
        fail("INVALID_ARGS", "socket-dir 不是已存在的目录", 2)
    sample_leaf = f"{SOCKET_DIR_PREFIX}{'X' * MKDTEMP_RANDOM_LEN}"
    probes = [concrete, os.path.realpath(concrete)] if concrete else [
        os.path.join(sock_dir, sample_leaf, "a.sock"),
        os.path.join(os.path.realpath(sock_dir), sample_leaf, "a.sock"),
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


def pid_gone(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return False
    except ProcessLookupError:
        return True
    except PermissionError:
        return False


def wait_pids_gone(pids: list[int], timeout_s: float = 1.0) -> bool:
    dl = time.monotonic_ns() + int(timeout_s * 1e9)
    while True:
        if all(pid_gone(pid) for pid in pids):
            return True
        if time.monotonic_ns() >= dl:
            return False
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
    sandbox: str | None = None
    try:
        sandbox = mk_tracked_dir(prefix=f"mimi-sb-{key}-{mode}.")
        env, _ = make_sandbox_env(key, sandbox)
        out_f, err_f = os.path.join(sandbox, "out.log"), os.path.join(sandbox, "err.log")
        cmd = (prefix if with_rss else []) + [real_bin, f"--{mode}"]
        lease: ProcessGroupLease | None = None
        timed_out = False
        rc: int | None = None
        out_text = ""
        t0 = time.monotonic_ns()
        t1 = t0
        try:
            with open(out_f, "wb") as fo, open(err_f, "wb") as fe:
                lease = spawn_pg_lease(cmd, cwd=sandbox, env=env, stdin=subprocess.DEVNULL, stdout=fo, stderr=fe)
                exited = lease.wait_exit_without_reap(timeout_ms / 1000.0)
                if not exited:
                    timed_out = True
                    lease.signal_group_if_unreaped()
            out_text = Path(out_f).read_text(encoding="utf-8", errors="replace")
            t1 = time.monotonic_ns()
        finally:
            if lease is not None:
                rc = lease.kill_and_reap()
        if timed_out:
            fail("SHUTDOWN_TIMEOUT", f"{key} --{mode} 执行超时", 1)
        if rc != 0:
            fail("BINARY_STUB_REJECTED", f"{key} --{mode} 退出码 {rc}", 1)
        cnt = verify_cli_output(key, mode, out_text, exp_name, exp_ver)
        rss_pair = parse_rss(tool, Path(err_f).read_text(encoding="utf-8", errors="replace")) if with_rss else None
        return max(t1 - t0, 1) / 1e6, cnt, rss_pair
    finally:
        rm_tracked_dir(sandbox)


def run_socket_once(key: str, real_bin: str, exp_name: str, exp_ver: str, cfg: dict, with_rss: bool):
    tool, prefix = rss_prefix()
    sandbox: str | None = None
    sock_dir: str | None = None
    cli_sock: socket.socket | None = None
    try:
        sandbox = mk_tracked_dir(prefix=f"mimi-sb-{key}-sock.")
        sock_dir = mk_tracked_dir(prefix=SOCKET_DIR_PREFIX, parent=cfg["socket_dir"])
        sock_path = os.path.join(sock_dir, "a.sock")
        check_socket_limit(cfg["socket_dir"], sock_path)
        env, state_dir = make_sandbox_env(key, sandbox)
        out_f, err_f = os.path.join(sandbox, "out.log"), os.path.join(sandbox, "err.log")
        cmd = (prefix if with_rss else []) + [real_bin, "--socket", sock_path]
        t0 = time.monotonic_ns()
        conn_dl = t0 + cfg["timeout_ms"] * 1_000_000
        with open(out_f, "wb") as fo, open(err_f, "wb") as fe:
            lease = spawn_pg_lease(cmd, cwd=sandbox, env=env, stdin=subprocess.DEVNULL, stdout=fo, stderr=fe)
            wrapper_pid = run_pgid = lease.pgid
            try:
                while True:
                    if lease.has_exited_without_reap():
                        rc_early = lease.kill_and_reap()
                        fail("SOCKET_CONNECT_TIMEOUT", f"{key} 建连前早退 rc={rc_early}", 1)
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
                if lease.has_exited_without_reap():
                    fail("SHUTDOWN_TIMEOUT", f"{key} 握手后意外退出", 1)
                cli_sock.close(); cli_sock = None
                exited, rc = graceful_shutdown_lease(lease, with_rss, 2.0)
                if not exited:
                    fail("SHUTDOWN_TIMEOUT", f"{key} 优雅关闭超时", 1)
                if rc != 0:
                    fail("SHUTDOWN_TIMEOUT", f"{key} 优雅关闭非零退出 rc={rc}", 1)
            finally:
                if cli_sock is not None:
                    try: cli_sock.close()
                    except OSError: pass
                lease.kill_and_reap()
        rss_pair = parse_rss(tool, Path(err_f).read_text(encoding="utf-8", errors="replace")) if with_rss else None
        return max(t_sock - t0, 1) / 1e6, max(t_init - t0, 1) / 1e6, rss_pair
    finally:
        rm_tracked_dir(sock_dir)
        rm_tracked_dir(sandbox)


def nrank(vals: list, p: int):
    s = sorted(vals)
    return s[max(0, min(len(s) - 1, math.ceil((p / 100.0) * len(s)) - 1))]


def run_self_test_cleanup() -> None:
    global _CANCEL_SIGNAL
    tool, prefix = rss_prefix()
    # 1) 快速退出 CLI 自然退出 RSS 正例（kqueue/waitid 无 reap 等待，不查 ps）
    cli_dir = mk_tracked_dir(prefix="mimi-st-cli.")
    try:
        out_f, err_f = os.path.join(cli_dir, "out"), os.path.join(cli_dir, "err")
        with open(out_f, "wb") as fo, open(err_f, "wb") as fe:
            lease = spawn_pg_lease(prefix + [sys.executable, "-c", "pass"], cwd=cli_dir, stdin=subprocess.DEVNULL, stdout=fo, stderr=fe)
            try:
                exited = lease.wait_exit_without_reap(5.0)
            finally:
                rc = lease.kill_and_reap()
        if (not exited) or rc != 0:
            fail("RSS_PARSE_FAILED", f"自检 CLI 异常 rc={rc} exited={exited}", 1)
        rss, _ = parse_rss(tool, Path(err_f).read_text(encoding="utf-8", errors="replace"))
    finally:
        rm_tracked_dir(cli_dir)
    if os.path.exists(cli_dir):
        fail("SHUTDOWN_TIMEOUT", "自检 CLI 临时目录未清理", 1)

    # 2) 直接通道（SIGTERM）与 time 包装器通道（SIGINT，time 原生忽略并自然收尾）：
    # 2a) 包装器自然收尾正例（捕获 SIGINT 退出 0 并产出 RSS）
    wd_ok = mk_tracked_dir(prefix="mimi-st-wrapok.")
    try:
        out_f, err_f = os.path.join(wd_ok, "out"), os.path.join(wd_ok, "err")
        graceful_stub = (
            "import signal, sys, time; signal.signal(signal.SIGINT, lambda s, f: sys.exit(0)); "
            "sys.stdout.write('R\\n'); sys.stdout.flush(); time.sleep(30)"
        )
        with open(out_f, "wb") as fo, open(err_f, "wb") as fe:
            lease = spawn_pg_lease(prefix + [sys.executable, "-c", graceful_stub], cwd=wd_ok, stdin=subprocess.DEVNULL, stdout=fo, stderr=fe)
            try:
                dl = time.monotonic_ns() + 3_000_000_000
                while os.path.getsize(out_f) == 0:
                    if time.monotonic_ns() >= dl or lease.has_exited_without_reap():
                        fail("SHUTDOWN_TIMEOUT", "自检 wrapper-graceful 子进程未就绪", 1)
                    time.sleep(0.01)
                exited_g, rc_g = graceful_shutdown_lease(lease, True, 2.0)
            finally:
                lease.kill_and_reap()
        if (not exited_g) or rc_g != 0:
            fail("SHUTDOWN_TIMEOUT", f"自检 wrapper-graceful 未自然退出 exited={exited_g} rc={rc_g}", 1)
        parse_rss(tool, Path(err_f).read_text(encoding="utf-8", errors="replace"))
    finally:
        rm_tracked_dir(wd_ok)

    # 2b) 忽略 SIGINT+SIGTERM 子进程超时整组 killpg 回收（绝不按 ps 查子 PID 调 os.kill）
    stub = (
        "import os, signal, sys, time; "
        "signal.signal(signal.SIGTERM, signal.SIG_IGN); signal.signal(signal.SIGINT, signal.SIG_IGN); "
        "sys.stdout.write(str(os.getpid()) + '\\n'); sys.stdout.flush(); time.sleep(30)"
    )
    for label, wrapped in (("direct", False), ("wrapper", True)):
        td = mk_tracked_dir(prefix=f"mimi-st-{label}.")
        wrapper_pid = child_pid = -1
        try:
            out_f, err_f = os.path.join(td, "out"), os.path.join(td, "err")
            with open(out_f, "wb") as fo, open(err_f, "wb") as fe:
                cmd = (prefix if wrapped else []) + [sys.executable, "-c", stub]
                lease = spawn_pg_lease(cmd, cwd=td, stdin=subprocess.DEVNULL, stdout=fo, stderr=fe)
                wrapper_pid = lease.pgid
                try:
                    dl = time.monotonic_ns() + 3_000_000_000
                    while b"\n" not in Path(out_f).read_bytes():
                        if time.monotonic_ns() >= dl or lease.has_exited_without_reap():
                            fail("SHUTDOWN_TIMEOUT", f"自检 {label} 子进程未就绪", 1)
                        time.sleep(0.01)
                    child_pid = int(Path(out_f).read_text().strip())
                    exited_t, _ = graceful_shutdown_lease(lease, wrapped, 0.15)
                    if exited_t:
                        fail("SHUTDOWN_TIMEOUT", f"自检 {label} 未按预期触发关闭超时", 1)
                finally:
                    lease.kill_and_reap()
        finally:
            rm_tracked_dir(td)
        if not wait_pids_gone([wrapper_pid, child_pid]) or os.getpgrp() != MY_PGID or os.path.exists(td):
            fail("SHUTDOWN_TIMEOUT", f"自检 {label} 进程组或临时目录清理失败", 1)

    # 3) 组长先退出但同组孙进程存活：保持组长未 reap 锁住 PGID，kill_and_reap 先杀整组再 reap（r2 P2-1）
    ld = mk_tracked_dir(prefix="mimi-st-leader.")
    gc_pid = -1
    try:
        pid_file = os.path.join(ld, "gc.pid")
        leader_code = (
            "import os, pathlib, subprocess, sys; "
            "c = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'], stdin=subprocess.DEVNULL); "
            "pathlib.Path(sys.argv[1]).write_text(str(c.pid)); os._exit(0)"
        )
        lease = spawn_pg_lease([sys.executable, "-c", leader_code, pid_file], cwd=ld, stdin=subprocess.DEVNULL)
        try:
            if not lease.wait_exit_without_reap(5.0):
                fail("SHUTDOWN_TIMEOUT", "自检 leader-exit 组长未退出", 1)
            if lease.proc.returncode is not None:
                fail("SHUTDOWN_TIMEOUT", "自检 leader-exit 在 killpg 前意外 reap 了组长", 1)
            if not os.path.isfile(pid_file):
                fail("SHUTDOWN_TIMEOUT", "自检 leader-exit 未写出孙进程 PID", 1)
            gc_pid = int(Path(pid_file).read_text().strip())
            if pid_gone(gc_pid):
                fail("SHUTDOWN_TIMEOUT", "自检 leader-exit 孙进程在 kill_and_reap 前已退出", 1)
        finally:
            rc_ld = lease.kill_and_reap()
        if rc_ld != 0:
            fail("SHUTDOWN_TIMEOUT", f"自检 leader-exit 退出码被篡改: {rc_ld}", 1)
    finally:
        rm_tracked_dir(ld)
    if not wait_pids_gone([gc_pid]) or os.getpgrp() != MY_PGID or os.path.exists(ld):
        fail("SHUTDOWN_TIMEOUT", "自检 leader-exit 孙进程未被回收", 1)

    # 3b) 先回收组长、模拟 PGID 被复用：绝不向已回收组长的旧 PGID 发任何信号（r2 P2-1）
    signaled: list[int] = []
    class _FakeReapedProc:
        pid = 999991
        returncode: int | None = None
        def wait(self, timeout: float | None = None) -> int:
            self.returncode = 0
            return 0
    fake_proc = _FakeReapedProc()
    fake_lease = ProcessGroupLease(fake_proc, kill_fn=signaled.append)  # type: ignore[arg-type]
    register_lease(fake_lease)
    fake_proc.wait()  # 模拟组长已被 wait() 回收，PGID 999991 被无关进程组复用
    if fake_lease.signal_group_if_unreaped():
        fail("SHUTDOWN_TIMEOUT", "自检 pgid-reuse 不应向已回收组长的 PGID 发信号", 1)
    fake_lease.kill_and_reap()
    if signaled:
        fail("SHUTDOWN_TIMEOUT", f"自检 pgid-reuse 误向旧 PGID 发出信号: {signaled}", 1)
    # 另验正常 kill_and_reap 之后的二次调用与看门狗触发同样零信号
    signaled2: list[int] = []
    fp2 = _FakeReapedProc()
    fl2 = ProcessGroupLease(fp2, kill_fn=signaled2.append)  # type: ignore[arg-type]
    fl2.kill_and_reap()
    fl2.signal_group_if_unreaped()
    fl2.kill_and_reap()
    if signaled2 != [999991]:
        fail("SHUTDOWN_TIMEOUT", f"自检 pgid-reuse 正常 reap 后信号次数异常: {signaled2}", 1)

    # 3b-2) r3 P2-1 内存夹具：包装器子进程退出/PID 复用及 killpg EPERM 时，绝不调用 os.kill 向旧子 PID 发信号
    pid_kills: list[tuple[int, int]] = []
    pg_kills: list[tuple[int, int]] = []
    orig_os_kill = os.kill
    orig_os_killpg = os.killpg
    try:
        os.kill = lambda pid, sig: pid_kills.append((pid, int(sig)))  # type: ignore[assignment]
        # 情况 A：包装器子进程在查询后已退出、子 PID 被复用，仅向未回收租约组长 PGID 发 SIGINT，绝不向旧子 PID 发 os.kill
        fp_wrap = _FakeReapedProc()
        fp_wrap.pid = 999992
        fl_wrap = ProcessGroupLease(fp_wrap, kill_fn=lambda pg, sig: pg_kills.append((pg, int(sig))))  # type: ignore[arg-type]
        fl_wrap.wait_exit_without_reap = lambda _t: True  # type: ignore[method-assign]
        graceful_shutdown_lease(fl_wrap, True, 0.1)
        # 情况 B：包装器自身也已被 wait() 回收（PID/PGID 均可能复用），零信号
        pg_before_reaped = len(pg_kills)
        graceful_shutdown_lease(fl_wrap, True, 0.1)
        # 情况 C：kill_pg 遇 EPERM 时直接返回，绝不按 ps 快照逐 PID 调用 os.kill
        def _raise_eperm(_pg: int, _sig: int) -> None:
            raise PermissionError(errno.EPERM, "Operation not permitted")
        os.killpg = _raise_eperm  # type: ignore[assignment]
        kill_pg(999993, signal.SIGKILL)
    finally:
        os.kill = orig_os_kill
        os.killpg = orig_os_killpg
    if pid_kills:
        fail("SHUTDOWN_TIMEOUT", f"自检 wrapper-pid-reuse 不得调用 os.kill 逐 PID 发信号: {pid_kills}", 1)
    if pg_kills != [(999992, int(signal.SIGINT)), (999992, int(signal.SIGKILL))] or len(pg_kills) != pg_before_reaped:
        fail("SHUTDOWN_TIMEOUT", f"自检 wrapper-pid-reuse 进程组信号序列异常: {pg_kills}", 1)

    # 3d) r3 P2-2 内存夹具：最终清理屏蔽第二次 SIGINT/SIGTERM，两个租约与一个目录全部回收后才退出
    global _PENDING_EXIT_SIGNAL
    dup_reaped: list[int] = []
    class _CleanProc:
        def __init__(self, pid: int) -> None:
            self.pid = pid
            self.returncode: int | None = None
        def wait(self, timeout: float | None = None) -> int:
            self.returncode = 0
            return 0
    def _kill_first_and_resignal(pg: int, _sig: int = int(signal.SIGKILL)) -> None:
        dup_reaped.append(pg)
        _sig_abort(signal.SIGINT, None)  # 在清理第一个租约时触发第二次信号
    la = ProcessGroupLease(_CleanProc(999994), kill_fn=_kill_first_and_resignal)  # type: ignore[arg-type]
    lb = ProcessGroupLease(_CleanProc(999995), kill_fn=lambda pg, _sig=0: dup_reaped.append(pg))  # type: ignore[arg-type]
    dup_dir = mk_tracked_dir(prefix="mimi-st-dupsig.")
    register_lease(la)
    register_lease(lb)
    caught_double_sig = False
    try:
        _cleanup_all(raise_if_signaled=True)
    except SystemExit as exc:
        caught_double_sig = exc.code == 128 + signal.SIGINT
    finally:
        _CANCEL_SIGNAL = 0
        _PENDING_EXIT_SIGNAL = 0
        if os.path.exists(dup_dir):
            shutil.rmtree(dup_dir, ignore_errors=True)
    if (not caught_double_sig or sorted(dup_reaped) != [999994, 999995]
            or (not la.reaped) or (not lb.reaped) or os.path.exists(dup_dir)
            or la in ACTIVE_LEASES or lb in ACTIVE_LEASES or dup_dir in ACTIVE_DIRS):
        fail("SHUTDOWN_TIMEOUT", f"自检 double-sig-cleanup 未完整回收: caught={caught_double_sig} reaped={dup_reaped}", 1)

    # 3e) r3 P2-3 内存夹具：独立 comm 字段探测（含空格 Xcode 应用路径、xctest、codex exec 精确单词）
    args_queried: list[int] = []
    def _mock_args(mapping: dict[int, str]):
        def _fn(pid: int) -> str:
            args_queried.append(pid)
            return mapping.get(pid, "")
        return _fn
    c_xc, h_xc = detect_busy_processes("1001 /Applications/Xcode 16.2.app/Contents/Developer/usr/bin/xcodebuild\n", 9999, _mock_args({}))
    if c_xc or (not h_xc) or args_queried:
        fail("SHUTDOWN_TIMEOUT", "自检 host-probe 含空格 xcodebuild 路径漏报或多余读参", 1)
    c_xt, h_xt = detect_busy_processes("1002 /Applications/Xcode Beta 2.app/Contents/Developer/usr/bin/xctest\n", 9999, _mock_args({}))
    if c_xt or (not h_xt) or args_queried:
        fail("SHUTDOWN_TIMEOUT", "自检 host-probe 含空格 xctest 路径漏报或多余读参", 1)
    c_dir, h_dir = detect_busy_processes(
        "1003 /opt/My Tools/exec dir/codex\n", 9999,
        _mock_args({1003: "/opt/My Tools/exec dir/codex --version"}),
    )
    if c_dir or h_dir or args_queried != [1003]:
        fail("SHUTDOWN_TIMEOUT", "自检 host-probe codex 路径含 exec 误报", 1)
    args_queried.clear()
    c_ex, h_ex = detect_busy_processes(
        "1004 /opt/My Tools/codex\n", 9999,
        _mock_args({1004: "/opt/My Tools/codex --sandbox read-only exec task"}),
    )
    if (not c_ex) or h_ex or args_queried != [1004]:
        fail("SHUTDOWN_TIMEOUT", "自检 host-probe codex exec 漏报", 1)
    args_queried.clear()
    c_sub, h_sub = detect_busy_processes(
        "1005 /opt/My Tools/codex\n", 9999,
        _mock_args({1005: "/opt/My Tools/codex executor"}),
    )
    if c_sub or h_sub:
        fail("SHUTDOWN_TIMEOUT", "自检 host-probe codex executor 误报为 exec", 1)
    c_self, h_self = detect_busy_processes("9999 /Applications/Xcode 16.app/Contents/Developer/usr/bin/xcodebuild\n", 9999, _mock_args({}))
    if c_self or h_self:
        fail("SHUTDOWN_TIMEOUT", "自检 host-probe 未忽略自身 PID", 1)

    # 3c) 无锁信号取消：持锁期间 / Popen 登记交界 / mkdtemp 登记交界触发 SIGTERM 均不死锁且完整回收（r2 P2-2）
    sig_dir = mk_tracked_dir(prefix="mimi-st-sig.")
    sig_proc_pid = -1
    caught_lock = False
    try:
        with _critical_section():
            with _TRACK_LOCK:
                _sig_abort(signal.SIGTERM, None)  # 若信号处理器尝试抢非重入锁此处会死锁
    except SystemExit as exc:
        caught_lock = exc.code == 128 + signal.SIGTERM
    finally:
        _CANCEL_SIGNAL = 0
        rm_tracked_dir(sig_dir)
    if not caught_lock or os.path.exists(sig_dir):
        fail("SHUTDOWN_TIMEOUT", "自检 sig-lock 持锁信号取消或目录清理失败", 1)

    caught_proc_edge = False
    before_leases = set(ACTIVE_LEASES)
    try:
        spawn_pg_lease(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            stdin=subprocess.DEVNULL,
            on_before_register=lambda: _sig_abort(signal.SIGTERM, None),
        )
    except SystemExit as exc:
        caught_proc_edge = exc.code == 128 + signal.SIGTERM
    finally:
        _CANCEL_SIGNAL = 0
        new_leases = list(ACTIVE_LEASES - before_leases)
        for nl in new_leases:
            sig_proc_pid = nl.pgid
            nl.kill_and_reap()
    if not caught_proc_edge or sig_proc_pid <= 0 or not wait_pids_gone([sig_proc_pid]):
        fail("SHUTDOWN_TIMEOUT", "自检 sig-proc-edge 进程登记交界泄漏或未取消", 1)

    caught_dir_edge = False
    edge_dir = ""
    before_dirs = set(ACTIVE_DIRS)
    try:
        mk_tracked_dir(prefix="mimi-st-sige.", on_before_register=lambda: _sig_abort(signal.SIGTERM, None))
    except SystemExit as exc:
        caught_dir_edge = exc.code == 128 + signal.SIGTERM
    finally:
        _CANCEL_SIGNAL = 0
        for nd in list(ACTIVE_DIRS - before_dirs):
            edge_dir = nd
            rm_tracked_dir(nd)
    if not caught_dir_edge or not edge_dir or os.path.exists(edge_dir):
        fail("SHUTDOWN_TIMEOUT", "自检 sig-dir-edge 目录登记交界泄漏或未取消", 1)

    # 4) 构建/归档通道后代进程组超时回收（P2-4）
    bd = mk_tracked_dir(prefix="mimi-st-build.")
    bg_pid = -1
    try:
        pid_file = os.path.join(bd, "bg.pid")
        b_code = (
            "import pathlib, subprocess, sys, time; "
            "c = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'], stdin=subprocess.DEVNULL); "
            "pathlib.Path(sys.argv[1]).write_text(str(c.pid)); time.sleep(30)"
        )
        buf = io.StringIO()
        try:
            with redirect_stderr(buf):
                run_pg_cmd([sys.executable, "-c", b_code, pid_file], bd, 0.25, "selftest-build", stdout_target=subprocess.DEVNULL)
            fail("SHUTDOWN_TIMEOUT", "自检 build-pg 未触发超时", 1)
        except SystemExit as exc:
            if exc.code != 1 or "ERROR_CODE=BUILD_TIMEOUT" not in buf.getvalue():
                fail("SHUTDOWN_TIMEOUT", f"自检 build-pg 错误码异常: {exc.code} {buf.getvalue()}", 1)
        if os.path.isfile(pid_file):
            bg_pid = int(Path(pid_file).read_text().strip())
    finally:
        rm_tracked_dir(bd)
    if (bg_pid > 0 and not wait_pids_gone([bg_pid])) or os.path.exists(bd):
        fail("SHUTDOWN_TIMEOUT", "自检 build-pg 后代进程未被回收", 1)

    # 5) 预检 100 B（旧 6 字符模板）、实际 102 B（8 字符 mkdtemp）边界回归：确认预检拒绝且两个临时目录均回收（P2-4）
    boundary_root = mk_tracked_dir(prefix="mimi-st-b100.", parent="/tmp")
    iso_tmp = mk_tracked_dir(prefix="mimi-st-tmp.", parent="/tmp")
    old_tmpdir = tempfile.tempdir
    try:
        real_root = os.path.realpath(boundary_root)
        old_suffix_len = len("/mimi-cs.XXXXXX/a.sock")
        need_pad = SOCKET_LIMIT - old_suffix_len - len(real_root) - 1
        base = os.path.join(boundary_root, "p" * need_pad)
        os.makedirs(base, exist_ok=True)
        assert len(os.path.join(os.path.realpath(base), "mimi-cs.XXXXXX", "a.sock").encode("utf-8")) == 100
        assert len(os.path.join(os.path.realpath(base), f"{SOCKET_DIR_PREFIX}{'X' * MKDTEMP_RANDOM_LEN}", "a.sock").encode("utf-8")) == 102
        err_pre = io.StringIO()
        try:
            with redirect_stderr(err_pre):
                check_socket_limit(base)
            fail("SOCKET_PATH_TOO_LONG", "自检 100B->102B 新预检未拒绝", 1)
        except SystemExit as exc:
            if exc.code != 2 or "ERROR_CODE=SOCKET_PATH_TOO_LONG" not in err_pre.getvalue():
                fail("SHUTDOWN_TIMEOUT", "自检 100B->102B 预检错误码异常", 1)
        tempfile.tempdir = iso_tmp
        err_run = io.StringIO()
        try:
            with redirect_stderr(err_run):
                run_socket_once("claude", "/usr/bin/false", "mimi-claude-adapter", "0.3.0", {"socket_dir": base, "timeout_ms": 500, "rpc_timeout_ms": 500, "poll_ms": 1.0}, False)
            fail("SOCKET_PATH_TOO_LONG", "自检 run_socket_once 102B 未拒绝", 1)
        except SystemExit as exc:
            if exc.code != 2 or "ERROR_CODE=SOCKET_PATH_TOO_LONG" not in err_run.getvalue():
                fail("SHUTDOWN_TIMEOUT", "自检 run_socket_once 102B 错误码异常", 1)
        finally:
            tempfile.tempdir = old_tmpdir
        if os.listdir(base) or os.listdir(iso_tmp):
            fail("SHUTDOWN_TIMEOUT", f"自检 100B->102B 残留临时目录 sock={os.listdir(base)} sb={os.listdir(iso_tmp)}", 1)
    finally:
        tempfile.tempdir = old_tmpdir
        rm_tracked_dir(iso_tmp)
        rm_tracked_dir(boundary_root)

    # 6) 40 ms 受控子进程 CLI 计时偏差对照自检（kqueue/waitid 无轮询 vs Python 3.9 限时 wait）
    td_tm = mk_tracked_dir(prefix="mimi-st-time.")
    try:
        out_f, err_f = os.path.join(td_tm, "out"), os.path.join(td_tm, "err")
        child_40 = "import sys, time; time.sleep(0.04); sys.stdout.write(str(time.clock_gettime_ns(time.CLOCK_MONOTONIC))); sys.stdout.flush()"
        blocking_lags: list[float] = []
        poll_lags: list[float] = []
        sleep_cmd = shutil.which("sleep", path="/bin:/usr/bin")
        sleep40_ms: list[float] = []
        for idx in range(6):
            ls: ProcessGroupLease | None = None
            try:
                with open(out_f, "wb") as fo, open(err_f, "wb") as fe:
                    ls = spawn_pg_lease([sys.executable, "-c", child_40], cwd=td_tm, stdin=subprocess.DEVNULL, stdout=fo, stderr=fe)
                    exited = ls.wait_exit_without_reap(5.0)
                child_ns = int(Path(out_f).read_text().strip())
                t1 = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
            finally:
                rc = ls.kill_and_reap() if ls is not None else -1
            if (not exited) or rc != 0:
                fail("SHUTDOWN_TIMEOUT", "自检 40ms CLI 子进程异常", 1)
            if idx >= 1:
                blocking_lags.append((t1 - child_ns) / 1e6)
            if sleep_cmd:
                ls_s: ProcessGroupLease | None = None
                ts0 = time.monotonic_ns()
                try:
                    with open(out_f, "wb") as fo, open(err_f, "wb") as fe:
                        ls_s = spawn_pg_lease([sleep_cmd, "0.04"], cwd=td_tm, stdin=subprocess.DEVNULL, stdout=fo, stderr=fe)
                        ex_s = ls_s.wait_exit_without_reap(5.0)
                    ts1 = time.monotonic_ns()
                finally:
                    rc_s = ls_s.kill_and_reap() if ls_s is not None else -1
                if ex_s and rc_s == 0 and idx >= 1:
                    sleep40_ms.append((ts1 - ts0) / 1e6)
        sleep40_poll_ms: list[float] = []
        for _ in range(3):
            pp = subprocess.Popen([sys.executable, "-c", child_40], cwd=td_tm, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
            pp.wait(timeout=5.0)
            assert pp.stdout is not None
            child_ns = int(pp.stdout.read().decode("utf-8").strip())
            t1 = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
            pp.stdout.close()
            poll_lags.append((t1 - child_ns) / 1e6)
            if sleep_cmd:
                tp0 = time.monotonic_ns()
                ps2 = subprocess.Popen([sleep_cmd, "0.04"], cwd=td_tm, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
                ps2.wait(timeout=5.0)
                sleep40_poll_ms.append((time.monotonic_ns() - tp0) / 1e6)
        blk_med = nrank(blocking_lags, 50)
        pol_med = nrank(poll_lags, 50)
        if blk_med < 0 or blk_med >= 15.0:
            fail("SHUTDOWN_TIMEOUT", f"自检 40ms 阻塞 wait 唤醒偏差过大: {blk_med:.2f}ms", 1)
        slp_str = ""
        if sleep40_ms:
            slp_med = nrank(sleep40_ms, 50)
            if slp_med < 35.0 or slp_med > 85.0:
                fail("SHUTDOWN_TIMEOUT", f"自检 sleep 40ms 中位耗时越界: {slp_med:.2f}ms", 1)
            slp_str = f" sleep40_blocking_med_ms={slp_med:.2f}"
            if sleep40_poll_ms:
                slp_str += f" sleep40_poll_med_ms={nrank(sleep40_poll_ms, 50):.2f}"
    finally:
        rm_tracked_dir(td_tm)

    sys.stdout.write(
        f"SELF_TEST_CLEANUP_OK tool={tool} cli_rss_bytes={rss} direct=ok wrapper=ok wrapper_graceful=ok "
        f"leader_exit=ok pgid_reuse=ok wrapper_pid_reuse=ok sig_lock=ok sig_edges=ok double_sig_cleanup=ok "
        f"host_probe_spaced=ok build_pg=ok boundary_100_102=ok "
        f"cli40_blocking_lag_ms={blk_med:.2f} cli40_poll_lag_ms={pol_med:.2f}{slp_str}\n"
    )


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
    sha = subprocess.check_output(["git", "-C", root_dir, "rev-parse", "--verify", "HEAD"], text=True).strip()
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        fail("INVALID_ARGS", "无法解析 40 位 git HEAD SHA", 2)
    dirty = bool(subprocess.check_output(["git", "-C", root_dir, "status", "--porcelain"], text=True).strip())
    return sha, dirty


def read_meta_from_dir(bridge_dir: str) -> tuple[str, str, str]:
    pkg_ver = json.loads(Path(bridge_dir, "package.json").read_text(encoding="utf-8"))["version"]
    bun_pin = Path(bridge_dir, ".bun-version").read_text(encoding="utf-8").strip()
    lock_sha = sha256_file(os.path.join(bridge_dir, "bun.lock"))
    return pkg_ver, bun_pin, lock_sha


def read_meta_from_commit(root_dir: str, sha: str, dir_name: str) -> tuple[str, str, str]:
    def show(rel: str) -> bytes:
        return subprocess.check_output(["git", "-C", root_dir, "show", f"{sha}:bridges/{dir_name}/{rel}"])
    pkg_ver = json.loads(show("package.json").decode("utf-8"))["version"]
    bun_pin = show(".bun-version").decode("utf-8").strip()
    lock_sha = sha256_bytes(show("bun.lock"))
    return pkg_ver, bun_pin, lock_sha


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
    is_isolated_clean = not (cfg["reuse"] or cfg["allow_dirty"] or cfg["allow_busy"] or cfg["claude_bin"] or cfg["agy_bin"])
    use_commit_snapshot = is_isolated_clean or (not dirty_before)

    # 显式诊断路径提前做只读前置校验（零启动、不依赖编译）
    for k in selected:
        p = cfg[f"{k}_bin"]
        if p:
            preflight_binary(p)

    # 解析一次 Bun 的绝对真实路径并全程复用（P2-3）
    bun_raw = shutil.which("bun")
    if not bun_raw:
        fail("BUN_VERSION_MISMATCH", "PATH 中未找到 bun", 2)
    bun_bin = os.path.realpath(bun_raw)
    if not os.path.isfile(bun_bin) or not os.access(bun_bin, os.X_OK):
        fail("BUN_VERSION_MISMATCH", "解析后的 bun 不是可执行普通文件", 2)
    bun_ver = subprocess.check_output([bun_bin, "--version"], text=True).strip()
    bun_rev = subprocess.check_output([bun_bin, "--revision"], text=True).strip()

    cache_root = subprocess.check_output(["bash", os.path.join(root_dir, "scripts", "development-cache-path.sh"), "adapter-bench"], text=True).strip()
    os.makedirs(os.path.join(cache_root, "runs"), exist_ok=True)
    run_tag = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    run_dir = mk_tracked_dir(prefix=f"run-{run_tag}-{os.getpid()}.", parent=os.path.join(cache_root, "runs"))
    src_ready = False

    def prepare_src() -> str:
        nonlocal src_ready
        src_dir = os.path.join(run_dir, "src")
        if not src_ready:
            os.makedirs(src_dir, exist_ok=True)
            paths = ["bridges/appserver-kit", "bridges/claude-sdk", "bridges/agy-acp"]
            if use_commit_snapshot:
                # 固定使用采样前解析的 sha_before 归档，杜绝并发切换 HEAD 漂移（P2-3）
                cmd = ["git", "-C", root_dir, "archive", "--format=tar", sha_before, *paths]
            else:
                cmd = ["tar", "-C", root_dir, "--exclude=node_modules", "--exclude=dist", "-cf", "-", *paths]
            l1: ProcessGroupLease | None = None
            l2: ProcessGroupLease | None = None
            timed_out = False
            rc1: int | None = None
            rc2: int | None = None
            dl = time.monotonic() + ARCHIVE_TIMEOUT_S
            try:
                l1 = spawn_pg_lease(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
                assert l1.proc.stdout is not None
                l2 = spawn_pg_lease(["tar", "-x", "-C", src_dir], stdin=l1.proc.stdout)
                l1.proc.stdout.close()
                ex2 = l2.wait_exit_without_reap(max(0.0, dl - time.monotonic()))
                if not ex2:
                    timed_out = True
                    l2.signal_group_if_unreaped()
                    l1.signal_group_if_unreaped()
                else:
                    ex1 = l1.wait_exit_without_reap(max(0.0, dl - time.monotonic()))
                    if not ex1:
                        timed_out = True
                        l1.signal_group_if_unreaped()
            finally:
                if l1 is not None and l1.proc.stdout is not None and not l1.proc.stdout.closed:
                    try: l1.proc.stdout.close()
                    except OSError: pass
                if l2 is not None: rc2 = l2.kill_and_reap()
                if l1 is not None: rc1 = l1.kill_and_reap()
            if timed_out or rc2 != 0 or rc1 != 0:
                fail("BUILD_FAILED", f"导出构建源码快照失败 (timeout={timed_out}, rc1={rc1}, rc2={rc2})", 1)
            src_ready = True
        return src_dir

    def build_one(dir_name: str, out_bin: str) -> float:
        src_dir = prepare_src()
        cwd = os.path.join(src_dir, "bridges", dir_name)
        t0 = time.monotonic_ns()
        run_pg_cmd([bun_bin, "install", "--frozen-lockfile", "--omit", "optional"], cwd, BUILD_TIMEOUT_S, f"{dir_name} bun install")
        run_pg_cmd([bun_bin, "build", "--compile", "--minify", f"--target={build_target}", "src/main.ts", "--outfile", out_bin], cwd, BUILD_TIMEOUT_S, f"{dir_name} bun build")
        return max(time.monotonic_ns() - t0, 1) / 1e6

    try:
        os.makedirs(os.path.join(run_dir, "bin"), exist_ok=True)
        # 干净独立构建提前导出 sha_before 快照，所有元数据均从同一快照读取（P2-3）
        if is_isolated_clean:
            snap_root = prepare_src()
            snap_meta = {k: read_meta_from_dir(os.path.join(snap_root, "bridges", ADAPTER_META[k][0])) for k in ("claude", "agy")}
            if bun_ver != snap_meta["claude"][1] or bun_ver != snap_meta["agy"][1]:
                fail("BUN_VERSION_MISMATCH", f"Bun 版本 {bun_ver} 与提交 {sha_before[:12]} 锁定版本不一致", 2)
        elif use_commit_snapshot:
            snap_meta = {k: read_meta_from_commit(root_dir, sha_before, ADAPTER_META[k][0]) for k in ("claude", "agy")}
        else:
            snap_meta = {k: read_meta_from_dir(os.path.join(root_dir, "bridges", ADAPTER_META[k][0])) for k in ("claude", "agy")}

        tool, _ = rss_prefix()
        host_load_before = sample_host_load()
        adapters_out = {}
        # 正式资格与 verify-bench.ts 严格对齐：Darwin + bsd_time_l + 正式采样规模 10/1/3 + 双适配器 + 干净 + 空闲宿主（P2-1/P2-5）
        derived_eligible = (
            (not dirty_before)
            and (not cfg["allow_busy"])
            and platform.system() == "Darwin" and tool == "bsd_time_l"
            and cfg["runs"] == OFFICIAL_RUNS
            and cfg["warmup"] == OFFICIAL_WARMUP
            and cfg["rss_runs"] == OFFICIAL_RSS_RUNS
            and len(selected) == 2
        )
        for k in selected:
            dir_name, bin_name, _ = ADAPTER_META[k]
            exp_bin = cfg[f"{k}_bin"]
            pkg_ver, pin_ver, lock_sha = snap_meta[k]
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
                    # 统一从实际编译所用快照重读元数据，确保与编译产物同源
                    pkg_ver, pin_ver, lock_sha = read_meta_from_dir(os.path.join(run_dir, "src", "bridges", dir_name))
                    exp_meta["lockfileSha256"] = lock_sha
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
                pkg_ver, pin_ver, lock_sha = read_meta_from_dir(os.path.join(run_dir, "src", "bridges", dir_name))
                disk_state = "post_build_warm_page_cache"
                src_kind = "compiled_isolated_run" if is_isolated_clean else "compiled_smoke_dirty"
                label = f"{'isolated-run' if is_isolated_clean else 'isolated-smoke'}:{bin_name}"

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
            bun_match = bun_ver == pin_ver
            adapters_out[k] = {
                "name": bin_name, "version": pkg_ver, "expectedVersion": pkg_ver, "versionMatchesPackageJson": True,
                "bunVersionPinned": pin_ver, "bunVersionMatchesPinned": bun_match, "bunRevision": bun_rev,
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
            derived_eligible = (
                derived_eligible
                and src_kind == "compiled_isolated_run"
                and (not reuse_verified)
                and disk_state == "post_build_warm_page_cache"
                and (build_ms is not None and build_ms > 0)
                and bun_match
            )

        host_load_after = sample_host_load()
        host_load_doc = build_host_load_doc(host_load_before, host_load_after, bool(cfg["allow_busy"]))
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
        final_eligible = derived_eligible and (not dirty_after) and (not cfg["allow_busy"]) and bool(host_load_doc["idleGate"]["passed"])
        doc = {
            "schemaVersion": 1, "benchmark": "adapters.coldstart",
            "timestampUtc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "gitCommitShaBefore": sha_before, "gitCommitShaAfter": sha_after,
            "worktreeDirtyBefore": dirty_before, "worktreeDirtyAfter": dirty_after,
            "eligibleForOfficialBaseline": final_eligible,
            "hostLoad": host_load_doc,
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
            sys.stdout.flush()
    finally:
        rm_tracked_dir(run_dir)
        _cleanup_all(raise_if_signaled=True)


main()
PY
