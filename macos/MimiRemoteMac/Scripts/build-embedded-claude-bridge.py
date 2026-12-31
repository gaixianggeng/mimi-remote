"""Build and stage one bridge slice while the caller holds its Rust target lock."""

import hashlib
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile


WORKSPACE_CRATES = ("bridge-core", "claude-bridge", "codex-proto")
CARGO_CONFIGS = (".cargo/config", ".cargo/config.toml", "rust-toolchain", "rust-toolchain.toml")
CACHE_TAG_SIGNATURE = b"Signature: 8a477f597d28d172789f06886806bc55"


def input_paths(workspace):
    paths = {workspace / "Cargo.toml", workspace / "Cargo.lock"}
    config_roots = {workspace}
    working_dir = Path.cwd()
    if workspace in working_dir.parents:
        config_roots.add(working_dir)
        config_roots.update(parent for parent in working_dir.parents if workspace in parent.parents)
    paths.update(root / name for root in config_roots for name in CARGO_CONFIGS if (root / name).exists())

    def fail_on_walk_error(error):
        raise error

    for crate in WORKSPACE_CRATES:
        crate_path = workspace / "bridges/claude/crates" / crate
        for directory, subdirs, files in os.walk(crate_path, onerror=fail_on_walk_error):
            parent = Path(directory)
            subdirs[:] = [name for name in subdirs if name not in {".git", "target"}]
            if any((parent / name).is_symlink() for name in subdirs):
                raise ValueError(f"Rust 源码目录包含符号链接：{parent}。")
            paths.update(parent / name for name in files)
    return sorted(paths)


def file_observation(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def snapshot(workspace):
    digest = hashlib.sha256(b"mimi-mac-claude-bridge-inputs-v1\0")
    observations = []
    for path in input_paths(workspace):
        info = path.stat()
        if not stat.S_ISREG(info.st_mode):
            raise ValueError(f"Rust 构建输入不是普通文件：{path}。")
        before = file_observation(info)
        content = hashlib.sha256()
        with path.open("rb") as source:
            for chunk in iter(lambda: source.read(65536), b""):
                content.update(chunk)
            if before != file_observation(os.fstat(source.fileno())) or before != file_observation(path.stat()):
                raise ValueError(f"Rust 构建输入在读取期间发生变化：{path}。")
        relative = os.fsencode(path.relative_to(workspace))
        digest.update(relative + b"\0" + content.digest())
        observations.append((relative, before))
    return digest.hexdigest().encode("ascii"), observations


def write_atomically(path, contents, *, overwrite=True):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=f"{path.name}.", delete=False) as pending:
        pending_path = Path(pending.name)
        try:
            pending.write(contents)
            pending.close()
            if overwrite:
                pending_path.replace(path)
            else:
                os.link(pending_path, path)
        finally:
            pending_path.unlink(missing_ok=True)


def mark_legacy_cargo_target(target_dir, target):
    tag = target_dir / "CACHEDIR.TAG"
    if tag.exists():
        return
    # Older embed phases pre-created the target root, so Cargo tagged only the triple directory.
    legacy = target_dir / target / tag.name
    if legacy.parent.is_symlink() or legacy.is_symlink() or not legacy.is_file():
        raise ValueError(f"缺少可信的 Cargo 缓存标记：{legacy}。")
    contents = legacy.read_bytes()
    if contents.splitlines()[:1] != [CACHE_TAG_SIGNATURE]:
        raise ValueError(f"Cargo 缓存标记不正确：{legacy}。")
    write_atomically(tag, contents, overwrite=False)


def read_fingerprint(path):
    try:
        return path.read_bytes().strip()
    except FileNotFoundError:
        return None


def stage_bridge(workspace, cargo, target, profile, target_dir, staged_binary, staged_inputs):
    if profile not in {"debug", "release"}:
        raise ValueError(f"不支持的 Rust profile：{profile}。")
    before = snapshot(workspace)
    expected = read_fingerprint(staged_inputs)
    # Every slice of a universal bridge must describe the same workspace inputs.
    if expected is not None and expected != before[0]:
        raise ValueError("Claude bridge 架构切片的 Rust 构建输入不一致，请重试。")
    stamp = target_dir / ".mimi-claude-bridge-inputs"
    previous = read_fingerprint(stamp)
    # 下一条 Cargo 命令可能修改工作区包，即使最终构建失败也不能保留旧的成功记录。
    stamp.unlink(missing_ok=True)

    env = dict(os.environ)
    # Xcode's deployment target also affects host proc macros; keep Cargo's existing target floor.
    env.pop("MACOSX_DEPLOYMENT_TARGET", None)
    args = ["--locked", "--manifest-path", str(workspace / "Cargo.toml"), "--target", target,
            "--target-dir", str(target_dir)]
    if profile == "release":
        args.append("--release")
    artifact = target_dir / target / profile / "alleycat-claude-bridge"
    if previous != before[0] and artifact.parent.is_dir():
        mark_legacy_cargo_target(target_dir, target)
        packages = [flag for name in WORKSPACE_CRATES for flag in ("--package", f"alleycat-{name}")]
        subprocess.run([cargo, "clean", *args, *packages], env=env, check=True)
    subprocess.run([cargo, "build", *args, "--package", "alleycat-claude-bridge", "--bin", artifact.name],
                   env=env, check=True)
    if not artifact.is_file() or not os.access(artifact, os.X_OK):
        raise ValueError(f"Cargo 未产出可执行的 Claude bridge：{artifact}。")
    shutil.copy2(artifact, staged_binary)
    if before != snapshot(workspace):
        raise ValueError("Rust 构建输入在构建期间发生变化，请重试。")

    if expected is None:
        write_atomically(staged_inputs, before[0] + b"\n", overwrite=False)
    write_atomically(stamp, before[0] + b"\n")


if __name__ == "__main__":
    try:
        root, executable, triple, configuration, cache, output, inputs = sys.argv[1:]
        stage_bridge(Path(root).resolve(), executable, triple, configuration, Path(cache), Path(output), Path(inputs))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Mac 内嵌 Rust 构建失败：{error}", file=sys.stderr)
        sys.exit(1)
