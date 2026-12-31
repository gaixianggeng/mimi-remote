#!/usr/bin/env python3
"""Time Apple jobs in a clean, already reviewed merge checkout. Does not publish checks."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import datetime
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import re
import resource
import runpy
import shlex
import signal
import subprocess
import sys
import tempfile
import threading
import time

M5 = "iPad Pro 13-inch (M5)"
M5_TYPE = "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB"
UI_SHARD = "Mimi Full Shard 2"
RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-26-2"
XCODE = "Xcode 27.3\nBuild version 27C47"
WORKFLOWS = Path(".github/workflows")
CONCURRENT_STAGES = frozenset({"darwin", "linux"})


def read(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.PIPE).strip()


def atomic_write_json(path, payload):
    path = Path(path)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_text(json.dumps(payload, indent=2), encoding="utf-8")
    tmp.replace(path)


def verify_checkout(merge, base, head):
    for sha in (merge, base, head):
        if not re.fullmatch(r"[0-9a-f]{40}", sha):
            raise ValueError("Expected full commit SHA")
    if read("git", "show", "-s", "--format=%H %P", "HEAD") != f"{merge} {base} {head}":
        raise ValueError("Unexpected checkout or merge parents")
    if read("git", "status", "--porcelain", "--untracked-files=all"):
        raise ValueError("Dirty checkout")
    # Launch scripts are refused by the trusted worker when the candidate changes them.
    # Other CI verification changes still run here; GitHub loads the verifier from base main.


def workflow(name):
    return json.loads(read(
        "ruby", "-ryaml", "-rjson", "-e",
        "puts JSON.generate(YAML.safe_load(File.read(ARGV.fetch(0))))",
        str(WORKFLOWS / name),
    ))


def extract_step(data, job, name):
    matches = [s["run"] for s in data["jobs"][job]["steps"] if s.get("name") == name]
    if len(matches) != 1 or "${{" in matches[0]:
        raise ValueError(f"Unsupported workflow step: {name}")
    return matches[0]


def match_full(paths, patterns):
    for pat in patterns:
        root = pat[:-2] if pat.endswith("/**") else pat
        if re.search(r"[*?!\[\]]", root):
            raise ValueError(f"Unsupported path pattern: {pat}")
        if any(p.startswith(root) if root != pat else p == pat for p in paths):
            return True
    return False


def ios_jobs(release=True):
    ios = workflow("ios-ci.yml")
    preflight = extract_step(ios, "ios-preflight", "Run iOS preflight checks in parallel")
    localization = ("localization", 300, extract_step(ios, "ios-preflight", "Check iOS localization"))
    core = ("core", 2100, extract_step(ios, "conversation-regressions", "Run core regressions"))
    image = ("image", 1800, "export SCHEME=MimiRemotePhysicalUITests\n" + extract_step(
        ios, "image-recovery-ui-regressions", "Run image recovery UI regressions"))
    if release:
        # Studio Nightly has no Linux static job and validates the original release order.
        static = [extract_step(ios, "ios-static", name) for name in (
            "Check localization fixtures and App Store metadata",
            "Check source size and test inventory outside PR Gate",
        )]
        preflight = "\n".join([*static, preflight])
        return [("preflight", 900, preflight), localization, core, image]
    # PR 预验证将 1 秒级的本地化校验前置到首位，最快拦截缺失文案后再进入编译与测试。
    return [localization, ("preflight", 900, preflight), core, image]


def proof_module():
    spec = importlib.util.spec_from_file_location("proof", Path(__file__).with_name("ci-apple-proof.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def plan(base, head, blocked=frozenset()):
    scope = dict(line.split("=", 1) for line in read(
        "bash", "scripts/ci-pr-scope.sh", "--base", base, "--head", head,
    ).splitlines())
    if scope["ios_full"] == "true" and scope["ios"] != "true":
        raise ValueError("Full tests require iOS checks")
    jobs = []
    if scope["ios"] == "true":
        # A separate ios_ui proof cannot replace a normal core run.
        ios_lane = "ios_ui" if scope["ios_full"] == "true" else "ios"
        if ios_lane not in blocked:
            jobs.extend(job for job in ios_jobs(release=False)
                        if job[0] != "core" or scope["ios_full"] != "true")
    if scope["macos"] == "true" and "macos" not in blocked:
        jobs.append(("mac", 900, "bash scripts/test-development-cache.sh\nbash scripts/test-macos-app.sh"))
    if scope["ios_full"] == "true" and "full" not in blocked:
        jobs.append(("full", 4500,
                     'dir="$RUNNER_TEMP/ios-full-suite"\n'
                     'bash scripts/test-ios-full-suite.sh --result-dir "$dir"\n'
                     'python3 scripts/ios-test-inventory.py verify-pr core "$dir/tests.json" --from-full'))
    if scope["tailcat"] == "true" and "tailcat" not in blocked:
        jobs.append(("tailcat", 900,
                     'cd experiments/tailcat\n'
                     'go test -count=1 ./internal/privatefile\n'
                     'CGO_ENABLED=0 go build -trimpath -o "$RUNNER_TEMP/sidecar" ./cmd/mimi-tailcat-experiment'))
    # darwin 与 linux 不共享 Simulator/DerivedData，排在计划末尾并与主串行链并行执行。
    if scope["darwin_go"] == "true" and "darwin_go" not in blocked:
        jobs.append(("darwin", 900, f"git diff --name-only -z --no-renames {base}...{head} | python3 scripts/test-darwin-go.py"))
    if scope["go"] == "true" and "linux_go" not in blocked:
        jobs.append(("linux", 900, "bash scripts/ci-apple-go.sh"))
    if not jobs:
        raise ValueError("No Apple jobs apply")
    return jobs


def select_device(devices):
    matches = [d["udid"] for d in devices.get(RUNTIME, [])
               if d["isAvailable"] and d["name"] == M5]
    if len(matches) != 1:
        raise ValueError("Expected one available M5 iPad on iOS 26.2")
    return "platform=iOS Simulator,id=" + matches[0]


def ios_pair(allow_shard):
    devices = json.loads(read("xcrun", "simctl", "list", "devices", "available", "-j"))["devices"]
    if select_device(devices) != os.environ["IOS_TEST_DESTINATION"]:
        raise ValueError("Fixed simulator changed")
    pair = {}
    for stage, name in (("core", M5), ("image", UI_SHARD)):
        if stage == "image" and not allow_shard:
            return {}
        matches = [d for d in devices[RUNTIME] if d["isAvailable"] and d["name"] == name]
        if len(matches) != 1 or matches[0].get("deviceTypeIdentifier") != M5_TYPE:
            if stage == "core":
                raise ValueError("Unexpected primary simulator model")
            return {}
        pair[stage] = matches[0]["udid"]
    # 这里只判断能否用分片机。两路执行时仍须各自获取租约，遇到竞争按原预算等待。
    if pair["image"] == pair["core"] or subprocess.call([
        "bash", "-ec", 'source scripts/ios-device-lease.sh; ios_lease_device_is_available simulator "$1" "$2"',
        "bash", pair["image"], UI_SHARD,
    ]):
        return {}
    return pair


def paired_ios_jobs(jobs, pair, scratch):
    # development-cache 例外：两路测试各写本轮临时 DerivedData，避免并发写入 Studio 的共享增量缓存。
    # 每个 scheme 构建后立即克隆整个 Products，保留 xctestrun 相对 __TESTROOT__ 的引用。
    build = []
    tests = []
    for (name, timeout, command), scheme, device in zip(
        jobs[2:4], ("MimiRemote", "MimiRemotePhysicalUITests"), (M5, UI_SHARD),
    ):
        derived = scratch / name
        (derived / "Build").mkdir(parents=True)
        recipes = f'"$IOS_DERIVED_DATA_PATH"/Build/Products/{scheme}_iphonesimulator*.xctestrun'
        # 旧配方可能仍能运行上一轮的二进制。只接受本次 build-for-testing 新生成的唯一配方。
        build.extend([
            f'for old in {recipes}; do if [[ -e "$old" ]]; then mv "$old" {shlex.quote(str(scratch))}; fi; done',
            f"SCHEME={scheme} bash ./scripts/ios-dev.sh build-for-testing -quiet",
            f'recipes=({recipes})',
            '[[ ${#recipes[@]} == 1 && -f "${recipes[0]}" ]] || exit 1',
            'cp -cR "$IOS_DERIVED_DATA_PATH/Build/Products" ' + shlex.quote(str(derived / "Build")),
        ])
        # 租约会扫描外部构建的命令行。用文件启动，避免把交接进程自身误判为占用者。
        runner = scratch / (name + ".sh")
        lines = [
            "set -eo pipefail", "source ./scripts/ios-device-lease.sh",
            "export IOS_DERIVED_DATA_PATH=" + shlex.quote(str(derived)),
            "export IOS_TEST_DESTINATION=" + shlex.quote("platform=iOS Simulator,id=" + pair[name]),
            shlex.join(["ios_lease_acquire_wait", "simulator", pair[name], device, name, str(derived)]),
            "ios_lease_install_traps",
            f'xcodebuild test-without-building -xctestrun {recipes} -destination "$IOS_TEST_DESTINATION" '
            '-derivedDataPath "$IOS_DERIVED_DATA_PATH" -parallel-testing-enabled NO "$@"',
        ]
        runner.write_text("\n".join(lines) + "\n")
        # 只替换构建和测试调用，沿用工作流原有的结果提取、退出码与逐方法核验。
        invocation = "bash ./scripts/ios-dev.sh test"
        replacement = "bash " + shlex.quote(str(runner))
        if name == "core":
            invocation = 'bash ./scripts/test-conversation-regressions.sh --ios-only --core-only --result-dir "$dir"'
            inventory = runpy.run_path("scripts/ios-test-inventory.py")
            selectors = [f"-only-testing:MimiRemoteTests/{cls}" + (f"/{method}" if method else "")
                         for _, cls, method in inventory["read_pr_selectors"](inventory["PR_RUNNER"])]
            if not selectors:
                raise ValueError("Missing core selectors")
            selectors.extend(read("python3", "scripts/ios-test-inventory.py", "skip-args").splitlines())
            replacement += (' -quiet -resultBundlePath "$dir/core.xcresult" -collect-test-diagnostics never '
                            '-testLanguage zh-Hans -testRegion CN ' + shlex.join(selectors))
        if command.count(invocation) != 1:
            raise ValueError(f"Unexpected {name} test entry point")
        tests.append((name, timeout, command.replace(invocation, replacement)))
    return [*jobs[:2], ("ios_build", 2100, "\n".join(build)), *tests, *jobs[4:]]


def configure(out, cache, jobs, compatibility):
    # SSH sessions may start with only 256 descriptors. Raise the soft limit
    # for this process tree only, without changing launchd or account defaults.
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    if soft != resource.RLIM_INFINITY and soft < 8192:
        target = 8192 if hard == resource.RLIM_INFINITY else min(8192, hard)
        resource.setrlimit(resource.RLIMIT_NOFILE, (target, hard))
    xcode = read("xcodebuild", "-version")
    sdk = read("xcrun", "--sdk", "iphonesimulator", "--show-sdk-build-version")
    if not compatibility and (xcode != XCODE or sdk != "24C60"):
        raise ValueError("Expected Xcode 27.3 (27C47), SDK 27.3 (24C60)")
    if compatibility:
        # Keep artifacts from a different compiler out of the baseline.
        cache = cache / ("compat-" + re.sub(r"[^A-Za-z0-9.]", "-", xcode + "-" + sdk))
        cache.mkdir(exist_ok=True)
    os.environ.update(
        CI="true", GITHUB_ACTIONS="true", GITHUB_WORKSPACE=str(Path.cwd()),
        GITHUB_SHA=read("git", "rev-parse", "HEAD"), RUNNER_TEMP=str(out), GIT_TERMINAL_PROMPT="0",
        IOS_DERIVED_DATA_PATH=str(cache / "iOSDerived"),
        TAILCAT_MOBILE_TOOL_DIR=str(cache / "tailcat-tools"),
        MACOS_DERIVED_DATA_PATH=str(cache / "MacDerived"),
        MACOS_EMBED_CACHE_DIR=str(cache / "MacEmbed"), CARGO_INCREMENTAL="0",
    )
    if any(name in {"core", "image", "full"} for name, _, _ in jobs):
        devices = json.loads(read("xcrun", "simctl", "list", "devices", "available", "-j"))
        dest = select_device(devices["devices"])
        os.environ["IOS_TEST_DESTINATION"] = dest
        if read("bash", "scripts/ios-dev.sh", "test-destination") != dest:
            raise ValueError("Unexpected test destination")
        if read("bash", "scripts/ios-dev.sh", "test-derived-data-path") != os.environ["IOS_DERIVED_DATA_PATH"]:
            raise ValueError("Unexpected DerivedData path")
    return {"runtime": "26.2", "xcode": xcode, "simulator_sdk": sdk, "compatibility": compatibility}


def counts(out, name, device_id=None):
    if name not in {"core", "image", "full"}:
        return []
    paths = {
        "core": list((out / "core").glob("*.xcresult")),
        "image": [out / "conversation-image-recovery.xcresult"],
        "full": [out / "ios-full-suite/full.xcresult"],
    }[name]
    if len(paths) != 1:
        raise ValueError("Missing XCTest result bundles")
    results = []
    for path in sorted(paths):
        data = json.loads(read(
            "xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(path),
        ))
        devices = data.get("devicesAndConfigurations", [])
        if not devices or any(d["device"]["osVersion"] != "26.2" for d in devices):
            raise ValueError("Unexpected XCTest runtime")
        if device_id is not None and (len(devices) != 1 or devices[0]["device"]["deviceId"] != device_id):
            raise ValueError("Unexpected XCTest simulator")
        if name == "image":
            expected = proof_module().IOS_UI_TEST_COUNT
            if data["totalTestCount"] != expected or data["passedTests"] != expected or data["skippedTests"]:
                raise ValueError(f"Expected all {expected} image and desktop queue UI tests to pass")
        if data["passedTests"] < 1 or data["failedTests"] or data["result"] != "Passed":
            raise ValueError("Missing or failed XCTest results")
        results.append({k: data[k] for k in ("totalTestCount", "passedTests", "skippedTests", "failedTests")})
    return results


def command_line(name, command):
    shell = ["/bin/bash", "-eo", "pipefail", "-c", command]
    # Preflight checks the GUI helper's teardown. Running the whole trial inside
    # that same helper would leave a parent LaunchAgent visible to its self-test.
    if name not in {"ios_build", "core", "image", "mac", "full"}:
        return shell
    keys = (
        "DEVELOPER_DIR", "MIMI_DEVELOPMENT_CACHE_ROOT", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM",
        "IOS_DEVICE_LEASE_WAIT_SECONDS", "GIT_TERMINAL_PROMPT", "CI", "GITHUB_ACTIONS", "GITHUB_SHA",
        "GITHUB_WORKSPACE", "RUNNER_TEMP", "IOS_DERIVED_DATA_PATH", "TAILCAT_MOBILE_TOOL_DIR",
        "MACOS_DERIVED_DATA_PATH", "MACOS_EMBED_CACHE_DIR", "CARGO_INCREMENTAL", "IOS_TEST_DESTINATION",
    )
    config = [f"{key}={os.environ[key]}" for key in keys if key in os.environ]
    return ["/bin/bash", "scripts/ios-device-gui-handoff-macos.sh", "/usr/bin/env", *config,
            *shell[:-1], 'ulimit -Sn 8192\n' + command]


def _terminate_group(proc):
    # Bash may exit before a build subprocess has finished its TERM cleanup.
    deadline = time.monotonic() + 15
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):
        proc.wait()
        return
    while time.monotonic() < deadline:
        proc.poll()
        try:
            os.killpg(proc.pid, 0)
        except (ProcessLookupError, PermissionError):
            break
        time.sleep(0.05)
    else:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
    proc.wait()


def execute(command, timeout, name=None, *, cancelled=None):
    # Never persist raw command output. The GUI helper's EXIT trap owns launchd teardown.
    proc = subprocess.Popen(command_line(name, command), stdout=subprocess.DEVNULL,
                            stderr=subprocess.STDOUT, start_new_session=True)
    deadline = time.monotonic() + timeout
    try:
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or (cancelled and cancelled()):
                _terminate_group(proc)
                return 124 if remaining <= 0 else 130
            try:
                return proc.wait(timeout=min(0.25, remaining) if cancelled else remaining)
            except subprocess.TimeoutExpired:
                continue
    except KeyboardInterrupt:
        _terminate_group(proc)
        raise


def run_stage(job, out, cancelled, device_id=None):
    name, timeout, command = job
    started = datetime.datetime.now(datetime.timezone.utc).isoformat()
    print(started, name, "start", flush=True)
    before = time.monotonic()
    code = execute(command, timeout, name, cancelled=cancelled)
    stage = {"name": name, "start": started, "seconds": round(time.monotonic() - before, 2), "exit": code}
    if code == 0:
        try:
            stage["xctest"] = counts(out, name, device_id)
        except (ValueError, KeyError, subprocess.CalledProcessError):
            stage["evidence_error"] = True
    elif code == 130 and cancelled():
        stage["cancelled"] = True
    return stage


def run_stages(jobs, out, ids, directory=None, pair=None):
    stop = threading.Event()
    lock = threading.Lock()
    active = set()
    results = {}

    def cancelled():
        return stop.is_set() or (directory is not None and (directory / "cancel").exists())

    def progress():
        if directory:
            atomic_write_json(directory / "progress.json", {"active": sorted(active), "done": list(results)})

    def run(job):
        name = job[0]
        try:
            verify_checkout(*ids)
            with lock:
                if cancelled():
                    return
                active.add(name)
                progress()
            stage = run_stage(job, out, cancelled, pair.get(name) if pair else None)
            if stage["exit"] or stage.get("evidence_error"):
                stop.set()
            with lock:
                active.remove(name)
                results[name] = stage
                progress()
        except BaseException:
            stop.set()
            raise

    # 本地化先于两路 Go。第三个工作线程留给核心，主线程跑 UI，等两路收尾再启动后续任务。
    if jobs[0][0] == "localization":
        run(jobs[0])
    with ThreadPoolExecutor(max_workers=3) as pool:
        futures = [pool.submit(run, job) for job in jobs if job[0] in CONCURRENT_STAGES and not cancelled()]
        serial = (job for job in jobs if job[0] not in CONCURRENT_STAGES and job[0] != "localization")
        for job in serial:
            if cancelled():
                break
            if pair and job[0] == "core":
                image = next(serial)
                if image[0] != "image":
                    raise ValueError("Missing paired UI stage")
                core = pool.submit(run, job)
                run(image)
                core.result()
            else:
                run(job)
        for future in futures:
            future.result()
    return [results[name] for name, _, _ in jobs if name in results]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("merge", "base", "head"):
        parser.add_argument("--" + key, required=True)
    parser.add_argument("--plan", action="store_true")
    parser.add_argument("--compatibility", action="store_true",
                        help="Benchmark a different Xcode in an independent cache, never for merge checks")
    parser.add_argument("--state", type=Path, help="Private directory outside this checkout")
    parser.add_argument("--job", type=Path, help="Private detached attempt directory")
    args = parser.parse_args()
    os.umask(0o077)
    # A trial never needs a GitHub write identity or forwarded SSH agent.
    for key in ("GITHUB_TOKEN", "GH_TOKEN", "SSH_AUTH_SOCK", "GITHUB_STEP_SUMMARY",
                "GITHUB_OUTPUT", "GITHUB_ENV", "TEST_RUNNER_SNAPSHOT_TESTING_RECORD"):
        os.environ.pop(key, None)
    os.chdir(read("git", "rev-parse", "--show-toplevel"))
    ids = args.merge, args.base, args.head
    verify_checkout(*ids)
    blocked = proof_module().blocked_lanes(args.base, args.head, args.merge)
    jobs = plan(args.base, args.head, blocked=blocked)
    names = [name for name, _, _ in jobs]
    ordinary_ios = not args.compatibility and names[:4] == ["localization", "preflight", "core", "image"]
    # 修改被并行路径替换的入口时，必须运行候选树里的原命令，不能只从它提取 selector。
    can_pair = ordinary_ios and not read(
        "git", "diff", "--name-only", "--no-renames", args.base, args.merge, "--",
        "scripts/ios-dev.sh", "scripts/test-conversation-regressions.sh",
    )
    print("Apple jobs:", ", ".join(names), flush=True)
    if args.plan:
        if can_pair:
            print("Optional ios_build before parallel core and image when the matching shard is free")
        return 0
    if not args.state:
        parser.error("--state required for execution")
    state = args.state.resolve()
    if state == Path.cwd() or Path.cwd() in state.parents:
        parser.error("State must be outside the checkout")
    cache = state / "cache" / "27C47"
    cache.mkdir(parents=True, exist_ok=True)
    results = state / "results"
    results.mkdir(exist_ok=True)
    with (state / "trial.lock").open("a") as lock:
        if args.job:
            atomic_write_json(args.job / "progress.json", {"active": ["trial.lock"]})
        while True:
            if args.job and (args.job / "cancel").exists():
                return 130
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                time.sleep(1)
        verify_checkout(*ids)
        out = Path(tempfile.mkdtemp(prefix=args.merge[:8] + ".", dir=results))
        toolchain = configure(out, cache, jobs, args.compatibility)
        report = {
            "merge": args.merge, "base": args.base, "head": args.head,
            "tree": read("git", "rev-parse", "HEAD^{tree}"),
            "host_os": read("sw_vers", "-productVersion"), **toolchain,
            "complete": False, "passed": False,
        }
        with tempfile.TemporaryDirectory(dir=out) as tmp:
            pair = ios_pair(can_pair) if ordinary_ios else None
            if pair:
                jobs = paired_ios_jobs(jobs, pair, Path(tmp))
            report["required"] = [name for name, _, _ in jobs]
            report["stages"] = run_stages(jobs, out, ids, args.job, pair)
        verify_checkout(*ids)
        report["complete"] = len(report["stages"]) == len(jobs)
        cancelled = args.job is not None and (args.job / "cancel").exists()
        report["passed"] = report["complete"] and not cancelled and not any(
            s["exit"] or s.get("evidence_error") for s in report["stages"])
        atomic_write_json(out / "summary.json", report)
        if args.job:
            atomic_write_json(args.job / "report.json", dict(report, nonce=args.job.name))
        print("APPLE_REPORT=" + json.dumps(report, separators=(",", ":")), flush=True)
        return next((s["exit"] for s in report["stages"] if s["exit"] and not s.get("cancelled")),
                    0 if report["passed"] else 1)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        print("Trial stopped:", type(error).__name__, file=sys.stderr)
        if isinstance(error, ValueError) and type(error) is ValueError:
            print(str(error), file=sys.stderr)
        sys.exit(1)
