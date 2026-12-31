#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
real_cargo="$(command -v cargo || true)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mimi-macos-local-cache.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT
fixture="$TEMP_DIR/repo"
mkdir -p \
  "$fixture/scripts" \
  "$fixture/experiments/tailcat" \
  "$fixture/macos/MimiRemoteMac/Scripts" \
  "$fixture/macos/MimiRemoteMac/Resources/LaunchAgents" \
  "$fixture/bridges/claude-sdk" \
  "$fixture/bridges/agy-acp" \
  "$TEMP_DIR/bin" \
  "$TEMP_DIR/go-root/bin"
cp "$ROOT_DIR/scripts/development-cache-"*.sh "$fixture/scripts/"
cp "$ROOT_DIR/scripts/check-macos-notices.sh" "$fixture/scripts/"
cp "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$fixture/"
cp "$ROOT_DIR/macos/MimiRemoteMac/Scripts/"{build-local,embed-agentd,install-local}.sh \
  "$fixture/macos/MimiRemoteMac/Scripts/"
cp "$ROOT_DIR/macos/MimiRemoteMac/Scripts/build-embedded-claude-bridge.py" "$fixture/macos/MimiRemoteMac/Scripts/"
cp "$ROOT_DIR/macos/MimiRemoteMac/Resources/LaunchAgents/com.gaixianggeng.mimi.mac.agentd.plist" \
  "$fixture/macos/MimiRemoteMac/Resources/LaunchAgents/"
cp "$ROOT_DIR/bridges/claude-sdk/.bun-version" "$fixture/bridges/claude-sdk/"
export FIXTURE_BUN_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/bridges/claude-sdk/.bun-version")"

export PATH="$TEMP_DIR/bin:$PATH"
export MIMI_DEVELOPMENT_CACHE_REPO_ROOT="$ROOT_DIR"
export MIMI_DEVELOPMENT_CACHE_ROOT="$TEMP_DIR/cache"
export MACOS_DERIVED_DATA_PATH="$TEMP_DIR/shared-derived"
export MACOS_EMBED_CACHE_DIR="$TEMP_DIR/embed"
export MACOS_DEVELOPMENT_CACHE_LOCK="$TEMP_DIR/build.lock"
export FIXTURE_LOCK_SCRIPT="$ROOT_DIR/scripts/development-cache-lock.sh"
export FIXTURE_BUILD_LOG="$TEMP_DIR/build.log"
export FIXTURE_REVISION="current-worktree"
export FIXTURE_GO_BUILD_LOG="$TEMP_DIR/go-build.log"
export FIXTURE_GO_ROOT="$TEMP_DIR/go-root"

# 仅替换外部构建工具，不启动真实 App，也不改动用户已安装的 App。
cat > "$TEMP_DIR/bin/xcodegen" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
cat > "$TEMP_DIR/bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
app="$MACOS_DERIVED_DATA_PATH/Build/Products/Release/Mimi Remote Mac.app"
mkdir -p "$app/Contents/Resources"
# 连续两次模拟构建会执行同一路径的 agentd。覆盖已执行的 Mach-O 会让 macOS
# 按旧文件校验签名并终止第二次启动。用新文件替换，保留两次真实的 version 调用。
agentd="$app/Contents/Resources/agentd"
cp /usr/bin/true "$agentd.next"
mv "$agentd.next" "$agentd"
printf '%s\n' "$FIXTURE_REVISION" > "$app/revision"
printf '%s\n' "$FIXTURE_REVISION" >> "$FIXTURE_BUILD_LOG"
STUB
cat > "$TEMP_DIR/bin/codesign" <<'STUB'
#!/usr/bin/env bash
[[ -f "${!#}/revision" ]]
STUB
cat > "$TEMP_DIR/bin/ditto" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
set +e
MIMI_DEVELOPMENT_CACHE_LOCK_WAIT_SECONDS=0 \
  bash "$FIXTURE_LOCK_SCRIPT" "$MACOS_DEVELOPMENT_CACHE_LOCK" -- true >/dev/null 2>&1
lock_status=$?
set -e
[[ "$lock_status" -eq 75 ]] || { echo "复制 App 时没有持有构建锁" >&2; exit 1; }
cp -R "$1" "$2"
STUB
cat > "$TEMP_DIR/bin/pgrep" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
cat > "$TEMP_DIR/bin/go" <<'STUB'
#!/usr/bin/env bash
exec "$FIXTURE_GO_ROOT/bin/go" "$@"
STUB
cat > "$TEMP_DIR/go-root/bin/go" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == env && "${2:-}" == GOROOT ]]; then
  printf '%s\n' "$FIXTURE_GO_ROOT"
  exit 0
fi
if [[ "${1:-}" == env && "${2:-}" == GOVERSION ]]; then
  if [[ "$PWD" == */experiments/tailcat ]]; then
    printf 'go1.27.0\n'
  else
    printf 'go1.25.0\n'
  fi
  exit 0
fi
[[ "${1:-}" == build ]] || { echo "未预期的 go 调用：$*" >&2; exit 1; }
output=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o)
      output="$2"
      shift 2
      ;;
    *) shift ;;
  esac
done
[[ -n "$output" ]] || { echo "go build 缺少 -o" >&2; exit 1; }
printf '%s\t%s\n' "${GOCACHE-<unset>}" "$output" >> "$FIXTURE_GO_BUILD_LOG"
mkdir -p "$(dirname "$output")"
cp /usr/bin/true "$output"
chmod +x "$output"
STUB
cat > "$TEMP_DIR/bin/cargo" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "${FIXTURE_REAL_CARGO:-}" ]]; then
  printf '%s\n' "$1" >> "$FIXTURE_CARGO_LOG"
  previous=""
  for argument in "$@"; do
    if [[ "$previous" == --target-dir ]]; then
      lock_status=0
      MIMI_DEVELOPMENT_CACHE_LOCK_WAIT_SECONDS=0 \
        bash "$FIXTURE_LOCK_SCRIPT" "$argument.lock" -- true >/dev/null 2>&1 || lock_status=$?
      [[ "$lock_status" -eq 75 ]] || { echo "Cargo 未持有共享 Rust target 锁。" >&2; exit 1; }
      break
    fi
    previous="$argument"
  done
  "$FIXTURE_REAL_CARGO" "$@"
  if [[ "$1" == build && "${FIXTURE_INTERRUPT_BUILD:-0}" == 1 ]]; then
    kill -TERM "$$"
  fi
  if [[ "$1" == build && -n "${FIXTURE_MUTATE_SOURCE:-}" ]]; then
    printf '\n// Modified during Cargo build\n' >> "$FIXTURE_MUTATE_SOURCE"
  fi
  exit 0
fi
if [[ "$1" == clean ]]; then
  exit 0
fi
target=""
target_dir=""
profile="debug"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)
      target="$2"
      shift 2
      ;;
    --target-dir)
      target_dir="$2"
      shift 2
      ;;
    --release)
      profile="release"
      shift
      ;;
    *) shift ;;
  esac
done
[[ -n "$target" && -n "$target_dir" ]] || { echo "cargo 缺少目标目录" >&2; exit 1; }
output="$target_dir/$target/$profile/alleycat-claude-bridge"
mkdir -p "$(dirname "$output")"
cp /usr/bin/true "$output"
chmod +x "$output"
STUB
cat > "$TEMP_DIR/bin/bun" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  --version)
    printf '%s\n' "$FIXTURE_BUN_VERSION"
    exit 0
    ;;
  install)
    exit 0
    ;;
  build) ;;
  *)
    echo "未预期的 bun 调用：$*" >&2
    exit 1
    ;;
esac
output=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --outfile)
      output="$2"
      shift 2
      ;;
    *) shift ;;
  esac
done
[[ -n "$output" ]] || { echo "bun build 缺少 --outfile" >&2; exit 1; }
mkdir -p "$(dirname "$output")"
cp /usr/bin/true "$output"
chmod +x "$output"
STUB
chmod +x "$TEMP_DIR/bin/"* "$TEMP_DIR/go-root/bin/go"

make_cargo_workspace() {
  local root="$1" revision="$2" crate
  local crate_root="$root/bridges/claude/crates"
  cat > "$root/Cargo.toml" <<'TOML'
[workspace]
members = ["bridges/claude/crates/bridge-core", "bridges/claude/crates/claude-bridge", "bridges/claude/crates/codex-proto"]
resolver = "3"
TOML
  for crate in bridge-core claude-bridge codex-proto; do
    mkdir -p "$crate_root/$crate/src"
    printf '[package]\nname = "alleycat-%s"\nversion = "0.1.0"\nedition = "2024"\n' "$crate" \
      > "$crate_root/$crate/Cargo.toml"
  done
  cat >> "$crate_root/claude-bridge/Cargo.toml" <<'TOML'
[dependencies]
alleycat-codex-proto = { path = "../codex-proto" }
alleycat-bridge-core = { path = "../bridge-core" }
TOML
  printf 'pub fn fixture_bridge_core() {}\n' > "$crate_root/bridge-core/src/lib.rs"
  printf 'include!("checkout.rs");\n' > "$crate_root/codex-proto/src/lib.rs"
  printf 'pub fn checkout() -> &\x27static str { "%s" }\n' "$revision" > "$crate_root/codex-proto/src/checkout.rs"
  cat > "$crate_root/claude-bridge/src/main.rs" <<'RS'
fn main() {
    alleycat_bridge_core::fixture_bridge_core();
    println!("{}", alleycat_codex_proto::checkout());
}
RS
  cat > "$root/Cargo.lock" <<'TOML'
version = 4

[[package]]
name = "alleycat-bridge-core"
version = "0.1.0"

[[package]]
name = "alleycat-claude-bridge"
version = "0.1.0"
dependencies = ["alleycat-bridge-core", "alleycat-codex-proto"]

[[package]]
name = "alleycat-codex-proto"
version = "0.1.0"
TOML
}

make_cargo_workspace "$fixture" "current"

old_app="$MACOS_DERIVED_DATA_PATH/Build/Products/Release/Mimi Remote Mac.app"
mkdir -p "$old_app"
printf 'other-worktree\n' > "$old_app/revision"
destination="$TEMP_DIR/installed/Mimi Remote Mac.app"
bash "$fixture/macos/MimiRemoteMac/Scripts/install-local.sh" "$destination"
[[ "$(cat "$destination/revision")" == current-worktree ]]
[[ "$(wc -l < "$FIXTURE_BUILD_LOG" | tr -d ' ')" == 1 ]]

export FIXTURE_REVISION="updated-worktree"
bash "$fixture/macos/MimiRemoteMac/Scripts/install-local.sh" "$destination"
[[ "$(cat "$destination/revision")" == updated-worktree ]]
[[ "$(wc -l < "$FIXTURE_BUILD_LOG" | tr -d ' ')" == 2 ]]
[[ "$(cat "$TEMP_DIR/installed/"Mimi\ Remote\ Mac.backup-*.app/revision)" == current-worktree ]]

embed_env=(
  "SRCROOT=$fixture/macos/MimiRemoteMac"
  "TARGET_BUILD_DIR=$TEMP_DIR/embed-build"
  "CONTENTS_FOLDER_PATH=Mimi Remote Mac.app/Contents"
  "WRAPPER_NAME=Mimi Remote Mac.app"
  "ARCHS=arm64"
  "CONFIGURATION=Debug"
  "MACOS_EMBED_CACHE_DIR=$TEMP_DIR/embed"
  "CODE_SIGNING_ALLOWED=NO"
)
embed_script="$fixture/macos/MimiRemoteMac/Scripts/embed-agentd.sh"
env -u GOCACHE "${embed_env[@]}" bash "$embed_script" >/dev/null
bundled_notices="$TEMP_DIR/embed-build/Mimi Remote Mac.app/Contents/Resources/THIRD_PARTY_NOTICES.md"
cmp "$fixture/THIRD_PARTY_NOTICES.md" "$bundled_notices"

agentd_intermediate="$TEMP_DIR/embed/Debug/go/arm64/agentd"
tailcat_intermediate="$TEMP_DIR/embed/Debug/tailcat-go/arm64/mimi-tailcat-experiment"
[[ "$(sed -n '1p' "$FIXTURE_GO_BUILD_LOG")" == $'<unset>\t'"$agentd_intermediate" ]]
[[ "$(sed -n '2p' "$FIXTURE_GO_BUILD_LOG")" == $'<unset>\t'"$tailcat_intermediate" ]]
[[ ! -e "$TEMP_DIR/embed/Debug/go/arm64/gocache" ]]
[[ ! -e "$TEMP_DIR/embed/Debug/tailcat-go/arm64/gocache" ]]
[[ -x "$TEMP_DIR/embed-build/Mimi Remote Mac.app/Contents/Resources/agentd" ]]
[[ -x "$TEMP_DIR/embed/Debug/rust/debug/aarch64-apple-darwin/aarch64-apple-darwin/debug/alleycat-claude-bridge" ]]
[[ -x "$TEMP_DIR/embed/Debug/claude-adapter/arm64/mimi-claude-adapter" ]]
[[ -x "$TEMP_DIR/embed-build/Mimi Remote Mac.app/Contents/Resources/mimi-claude-adapter" ]]
[[ -x "$TEMP_DIR/embed/Debug/agy-adapter/arm64/mimi-agy-adapter" ]]
[[ -x "$TEMP_DIR/embed-build/Mimi Remote Mac.app/Contents/Resources/mimi-agy-adapter" ]]

caller_go_cache="$TEMP_DIR/caller-gocache"
: > "$FIXTURE_GO_BUILD_LOG"
env "GOCACHE=$caller_go_cache" "${embed_env[@]}" bash "$embed_script" >/dev/null
[[ "$(sed -n '1p' "$FIXTURE_GO_BUILD_LOG")" == "$caller_go_cache"$'\t'"$agentd_intermediate" ]]
[[ "$(sed -n '2p' "$FIXTURE_GO_BUILD_LOG")" == "$caller_go_cache"$'\t'"$tailcat_intermediate" ]]

# Release 必须覆盖共享产物内的旧副本，不能沿用先前 Debug/其他分支的文本。
printf '\nUpdated source notices\n' >> "$fixture/THIRD_PARTY_NOTICES.md"
env "${embed_env[@]}" CONFIGURATION=Release bash "$embed_script" >/dev/null
cmp "$fixture/THIRD_PARTY_NOTICES.md" "$bundled_notices"

if [[ "$(uname -s)" == Darwin ]]; then
  [[ -x "$real_cargo" ]] || { echo "Mac 内嵌缓存自测缺少 cargo。" >&2; exit 1; }
  old_checkout="$TEMP_DIR/old-checkout"
  cp -R "$fixture" "$old_checkout"
  make_cargo_workspace "$old_checkout" "old"
  export FIXTURE_CARGO_LOG="$TEMP_DIR/cargo.log"
  native_arch="$(uname -m)"
  case "$native_arch" in
    arm64) native_target=aarch64-apple-darwin ;;
    x86_64) native_target=x86_64-apple-darwin ;;
  esac
  # 原版 embed 会先创建这个目录，Cargo 只会在其子目录写缓存标记。
  real_rust_target="$TEMP_DIR/real-embed/Debug/rust/debug/$native_target"
  mkdir -p "$real_rust_target"
  with_fixture_cargo() {
    env -u CARGO_BUILD_BUILD_DIR -u CARGO_BUILD_TARGET_DIR -u CARGO_TARGET_DIR \
      -u RUSTC_WRAPPER -u RUSTC_WORKSPACE_WRAPPER \
      "FIXTURE_REAL_CARGO=$real_cargo" CARGO_HOME="$TEMP_DIR/real-cargo-home" \
      CARGO_NET_OFFLINE=true CARGO_INCREMENTAL=0 "$@"
  }
  real_embed() (
    local checkout="$1" build_dir="$2" cache_dir="${3:-$TEMP_DIR/real-embed}"
    cd "$checkout"
    with_fixture_cargo env "${embed_env[@]}" "SRCROOT=$checkout/macos/MimiRemoteMac" \
      "ARCHS=$native_arch" "TARGET_BUILD_DIR=$build_dir" "MACOS_EMBED_CACHE_DIR=$cache_dir" \
      bash "$checkout/macos/MimiRemoteMac/Scripts/embed-agentd.sh"
  )
  old_build="$TEMP_DIR/old-build"
  current_build="$TEMP_DIR/current-build"
  bundled_bridge="Mimi Remote Mac.app/Contents/Resources/alleycat-claude-bridge"
  real_embed "$old_checkout" "$old_build" > "$TEMP_DIR/old-cargo.log" 2>&1 \
    || { cat "$TEMP_DIR/old-cargo.log" >&2; exit 1; }
  [[ "$("$old_build/$bundled_bridge" --version)" == "old" ]]
  # 在测试缓存中保留 Cargo 写下的子目录标记，模拟升级前尚无根标记或源码指纹。
  rm -f -- "$real_rust_target/CACHEDIR.TAG" "$real_rust_target/.mimi-claude-bridge-inputs"
  [[ -s "$real_rust_target/$native_target/CACHEDIR.TAG" ]]
  real_embed "$fixture" "$current_build" > "$TEMP_DIR/current-cargo.log" 2>&1 \
    || { cat "$TEMP_DIR/current-cargo.log" >&2; exit 1; }
  [[ "$("$current_build/$bundled_bridge" --version)" == "current" ]] \
    || { echo "Mac 内嵌缓存自测失败：当前工作树仍使用旧工作树的 Claude bridge。" >&2; exit 1; }
  cmp "$real_rust_target/$native_target/CACHEDIR.TAG" "$real_rust_target/CACHEDIR.TAG"

  : > "$FIXTURE_CARGO_LOG"
  real_embed "$fixture" "$current_build" "$TEMP_DIR/fresh-embed" > "$TEMP_DIR/fresh-cargo.log" 2>&1 \
    || { cat "$TEMP_DIR/fresh-cargo.log" >&2; exit 1; }
  [[ "$("$current_build/$bundled_bridge" --version)" == "current" ]]
  [[ "$(cat "$FIXTURE_CARGO_LOG")" == build ]]
  [[ -s "$TEMP_DIR/fresh-embed/Debug/rust/debug/$native_target/CACHEDIR.TAG" ]]

  # 两次用原生 target 模拟切片构建，检查不同工作区快照是否会在 lipo 前被拒绝。
  slice_dir="$TEMP_DIR/bridge-slices"
  mkdir -p "$slice_dir"
  stage_slice() (
    cd "$fixture"
    with_fixture_cargo bash "$FIXTURE_LOCK_SCRIPT" "$real_rust_target.lock" -- \
      python3 "$fixture/macos/MimiRemoteMac/Scripts/build-embedded-claude-bridge.py" \
        "$fixture" "$TEMP_DIR/bin/cargo" "$native_target" debug "$real_rust_target" "$slice_dir/$1" "$slice_dir/inputs"
  )
  stage_slice first > "$TEMP_DIR/first-slice.log" 2>&1 || { cat "$TEMP_DIR/first-slice.log" >&2; exit 1; }
  [[ "$("$slice_dir/first" --version)" == "current" ]]
  fixture_source="$fixture/bridges/claude/crates/codex-proto/src/checkout.rs"
  cp "$fixture_source" "$TEMP_DIR/original-checkout.rs"
  printf 'pub fn checkout() -> &\x27static str { "updated" }\n' > "$fixture_source"
  : > "$FIXTURE_CARGO_LOG"
  if stage_slice second > "$TEMP_DIR/second-slice.log" 2>&1; then
    echo "Rust 源码变化后仍允许混合的 Claude bridge 切片。" >&2
    exit 1
  fi
  grep -Fq '架构切片的 Rust 构建输入不一致' "$TEMP_DIR/second-slice.log"
  [[ ! -e "$slice_dir/second" && ! -s "$FIXTURE_CARGO_LOG" ]]
  cp "$TEMP_DIR/original-checkout.rs" "$fixture_source"

  identical_checkout="$TEMP_DIR/identical-checkout"
  cp -R "$fixture" "$identical_checkout"
  : > "$FIXTURE_CARGO_LOG"
  real_embed "$identical_checkout" "$current_build" > "$TEMP_DIR/identical-cargo.log" 2>&1 \
    || { cat "$TEMP_DIR/identical-cargo.log" >&2; exit 1; }
  [[ "$("$current_build/$bundled_bridge" --version)" == "current" ]]
  [[ "$(cat "$FIXTURE_CARGO_LOG")" == build ]]

  # 旧工作树先成功重编 path 依赖，再故意让二进制编译失败。
  old_main="$old_checkout/bridges/claude/crates/claude-bridge/src/main.rs"
  printf 'fn main() { alleycat_codex_proto::missing_fixture_api(); }\n' > "$old_main"
  if real_embed "$old_checkout" "$old_build" > "$TEMP_DIR/broken-cargo.log" 2>&1; then
    echo "有编译错误的临时工作树意外成功。" >&2
    exit 1
  fi
  grep -Fq 'missing_fixture_api' "$TEMP_DIR/broken-cargo.log"
  [[ ! -e "$real_rust_target/.mimi-claude-bridge-inputs" ]]
  : > "$FIXTURE_CARGO_LOG"
  real_embed "$fixture" "$current_build" > "$TEMP_DIR/recovered-cargo.log" 2>&1 \
    || { cat "$TEMP_DIR/recovered-cargo.log" >&2; exit 1; }
  [[ "$("$current_build/$bundled_bridge" --version)" == "current" ]]
  [[ "$(cat "$FIXTURE_CARGO_LOG")" == $'clean\nbuild' ]]

  # Cargo 已经重写缓存但尚未向构建器报告成功时中断，仍不能复用上一轮的指纹。
  cp "$fixture/bridges/claude/crates/claude-bridge/src/main.rs" "$old_main"
  if FIXTURE_INTERRUPT_BUILD=1 real_embed "$old_checkout" "$old_build" > "$TEMP_DIR/interrupted-cargo.log" 2>&1; then
    echo "Cargo 中断后意外报告构建成功。" >&2
    exit 1
  fi
  grep -Fq 'SIGTERM' "$TEMP_DIR/interrupted-cargo.log"
  [[ ! -e "$real_rust_target/.mimi-claude-bridge-inputs" ]]
  real_embed "$fixture" "$current_build" > "$TEMP_DIR/recovered-interrupt-cargo.log" 2>&1 \
    || { cat "$TEMP_DIR/recovered-interrupt-cargo.log" >&2; exit 1; }
  [[ "$("$current_build/$bundled_bridge" --version)" == "current" ]]

  if FIXTURE_MUTATE_SOURCE="$fixture_source" real_embed "$fixture" "$current_build" \
      > "$TEMP_DIR/source-change-cargo.log" 2>&1; then
    echo "Cargo 构建期间源码变化后仍下发了缓存产物。" >&2
    exit 1
  fi
  grep -Fq 'Rust 构建输入在构建期间发生变化' "$TEMP_DIR/source-change-cargo.log"
  [[ ! -e "$real_rust_target/.mimi-claude-bridge-inputs" ]]
fi

printf ' \t\n' > "$fixture/THIRD_PARTY_NOTICES.md"
if env "${embed_env[@]}" bash "$embed_script" > "$TEMP_DIR/blank-notices.log" 2>&1; then
  echo "Mac 内嵌自测失败：空白许可源文件被放行。" >&2
  exit 1
fi
grep -Fq '源码缺少非空许可声明' "$TEMP_DIR/blank-notices.log"
rm "$fixture/THIRD_PARTY_NOTICES.md"
if env "${embed_env[@]}" bash "$embed_script" > "$TEMP_DIR/missing-notices.log" 2>&1; then
  echo "Mac 内嵌自测失败：缺失许可源文件被放行。" >&2
  exit 1
fi

echo "Mac 安装锁、内嵌产物隔离和 Go 全局缓存继承自测通过。"
