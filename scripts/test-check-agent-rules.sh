#!/usr/bin/env bash
set -euo pipefail

# 证明 check-agent-rules.sh 的每一项都会在真实违规上失败。

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/mimi-agent-rules.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT

fail() {
  echo "check-agent-rules 自测失败：$1" >&2
  exit 1
}

make_repo() {
  local repo="$1"
  mkdir -p "$repo/scripts" "$repo/.xcodebuildmcp" "$repo/docs/operations/agent-guides" "$repo/src"
  cp "$ROOT_DIR/scripts/check-agent-rules.sh" "$repo/scripts/"
  cat > "$repo/.xcodebuildmcp/config.yaml" <<'YAML'
schemaVersion: 1
sessionDefaults:
  projectPath: ./ios/MimiRemote/MimiRemote.xcodeproj
  scheme: MimiRemote
  configuration: Debug
  # simulatorId 只在会话里设置
  bundleId: com.example.test
YAML
  cat > "$repo/scripts/check-source-size.sh" <<'SH'
exception_reason() {
  case "$1" in
    src/big.go)
      printf '%s' '回归矩阵，后续按职责拆分'
      ;;
    *) return 1 ;;
  esac
}
SH
  printf 'package src\n' > "$repo/src/big.go"
  printf '# 约定\n\n[指南](docs/operations/agent-guides/a.md)\n' > "$repo/AGENTS.md"
  printf '# A\n\n[回到根](../../../AGENTS.md) [外链](https://example.invalid)\n' > "$repo/docs/operations/agent-guides/a.md"
  printf '#!/usr/bin/env bash\nxcodebuild -derivedDataPath "$(bash ./scripts/development-cache-path.sh ios)"\n' > "$repo/scripts/build-thing.sh"
  git -C "$repo" init -q
  git -C "$repo" add .
}

run_check() {
  local repo="$1"
  bash "$repo/scripts/check-agent-rules.sh" >"$test_root/out" 2>&1
}

expect_violation() {
  local name="$1" expected="$2" mutate="$3"
  local repo="$test_root/$name"
  make_repo "$repo"
  (cd "$repo" && eval "$mutate" && git add -A)
  if run_check "$repo"; then
    fail "${name}：违规没有让检查失败。"
  fi
  grep -qF -- "$expected" "$test_root/out" || fail "${name}：失败信息缺少“${expected}”：$(cat "$test_root/out")"
}

make_repo "$test_root/clean"
run_check "$test_root/clean" || fail "干净仓库不应失败：$(cat "$test_root/out")"

expect_violation mcp_simulator "不得持久化设备或 DerivedData" \
  "printf '  simulatorId: ABC\n' >> .xcodebuildmcp/config.yaml"
expect_violation mcp_derived "不得持久化设备或 DerivedData" \
  "printf '  derivedDataPath: /tmp/dd\n' >> .xcodebuildmcp/config.yaml"
expect_violation mcp_scheme "scheme 必须是 MimiRemote" \
  "sed -i.bak 's/scheme: MimiRemote/scheme: Other/' .xcodebuildmcp/config.yaml && rm .xcodebuildmcp/config.yaml.bak"
expect_violation mcp_configuration "configuration 必须是 Debug" \
  "sed -i.bak 's/configuration: Debug/configuration: Release/' .xcodebuildmcp/config.yaml && rm .xcodebuildmcp/config.yaml.bak"
expect_violation udid "疑似真机 UDID" \
  "printf 'IOS_DEVICE_ID=0000%s-%s\n' 8112 001A2B3C4D5E6F70 > src/notes.txt"
expect_violation size_wildcard "不是精确文件路径" \
  "sed -i.bak 's#    src/big.go)#    src/*)#' scripts/check-source-size.sh && rm scripts/check-source-size.sh.bak"
expect_violation size_dir "不是精确文件路径" \
  "sed -i.bak 's#    src/big.go)#    src/)#' scripts/check-source-size.sh && rm scripts/check-source-size.sh.bak"
expect_violation size_stale "指向不存在的文件" \
  "git rm -q --cached src/big.go && rm src/big.go"
expect_violation size_no_reason "缺少原因" \
  "sed -i.bak \"s/'回归矩阵，后续按职责拆分'/' '/\" scripts/check-source-size.sh && rm scripts/check-source-size.sh.bak"
expect_violation dead_link "链接到不存在的" \
  "printf '[旧指南](docs/operations/agent-guides/removed.md)\n' >> AGENTS.md"
expect_violation derived_data "没有使用 bash ./scripts/development-cache-path.sh" \
  "printf '#!/usr/bin/env bash\nxcodebuild -derivedDataPath \"\$PWD/build/dd\"\n' > scripts/build-other.sh"

echo "check-agent-rules 自测通过：11 类违规均被拦截。"
