#!/usr/bin/env bash
set -euo pipefail

# 证明 check-agent-rules.sh 的每一项都会在真实违规上失败。

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/mimi-agent-rules.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT
checked=0
simulator_udid="B0A5163C-7C58-4D2B-9B4E-""1D5702AB649C"
physical_udid="0000""8112-001A2B3C4D5E6F70"

fail() {
  echo "check-agent-rules 自测失败：$1" >&2
  exit 1
}

make_repo() {
  local repo="$1"
  mkdir -p "$repo/scripts" "$repo/.xcodebuildmcp" "$repo/docs/operations/agent-guides" "$repo/src" \
    "$repo/macos/App/Scripts" "$repo/scripts/testdata"
  cp "$ROOT_DIR/scripts/check-agent-rules.sh" "$repo/scripts/"
  cat > "$repo/.xcodebuildmcp/config.yaml" <<'YAML'
schemaVersion: 1
sessionDefaults:
  projectPath: ./ios/MimiRemote/MimiRemote.xcodeproj
  'scheme': "MimiRemote" # 允许为键和值加引号
  "configuration": 'Debug'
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
  printf '# A\n\n[回到根](../../../AGENTS.md) [外链](https://example.invalid)\n  [约定]: <../../../AGENTS.md#按任务读取> "标题"\n' > "$repo/docs/operations/agent-guides/a.md"
  printf 'IOS_SIMULATOR_ID=11111111-2222-3333-4444-555555555555\nRUN_ID=%s\n' "$simulator_udid" > "$repo/src/notes.txt"
  printf 'iPad (%s) (Booted)\n' "$simulator_udid" > "$repo/scripts/testdata/ci-simulator.log"
  printf '#!/usr/bin/env bash\nxcodebuild -derivedDataPath "$(bash ./scripts/development-cache-path.sh ios)"\n' > "$repo/scripts/build-thing.sh"
  cat > "$repo/macos/App/Scripts/build-with-cache.sh" <<'SH'
#!/usr/bin/env bash
cache="$(
  bash "$repo_root/scripts/development-cache-path.sh" \
    xcode/macos
)"
derived_data="$cache/DerivedData"
xcodebuild \
  -derivedDataPath "$derived_data"
SH
  cat > "$repo/scripts/build-with-exception.sh" <<'SH'
#!/usr/bin/env bash
# development-cache 例外：发布前从干净目录构建。
xcodebuild -derivedDataPath "$temporary_root/DerivedData"
SH
  printf 'xcodebuild -derivedDataPath /tmp/fixture\n' > "$repo/scripts/testdata/build.sh"
  printf 'xcodebuild -derivedDataPath /tmp/fixture\n' > "$repo/scripts/test-build-fixture.sh"
  git -C "$repo" init -q
  git -C "$repo" add .
}

run_check() {
  local repo="$1"
  bash "$repo/scripts/check-agent-rules.sh" >"$test_root/out" 2>&1
}

expect_violation() {
  local name="$1" expected="$2" mutate="$3" hidden_value="${4:-}"
  local repo="$test_root/$name"
  make_repo "$repo"
  (cd "$repo" && eval "$mutate" && git add -A)
  if run_check "$repo"; then
    fail "${name}：违规没有让检查失败。"
  fi
  if [[ -n "$hidden_value" ]] && grep -qF -- "$hidden_value" "$test_root/out"; then
    fail "${name}：失败信息泄露原值。"
  fi
  grep -qF -- "$expected" "$test_root/out" || fail "${name}：失败信息缺少“${expected}”：$(cat "$test_root/out")"
  checked=$((checked + 1))
}

make_repo "$test_root/clean"
run_check "$test_root/clean" || fail "干净仓库不应失败：$(cat "$test_root/out")"

expect_violation mcp_simulator ".xcodebuildmcp/config.yaml:8:3: simulatorId" \
  "printf '  \"simulatorId\": private-simulator-value\n' >> .xcodebuildmcp/config.yaml" private-simulator-value
expect_violation mcp_derived ".xcodebuildmcp/config.yaml:8:3: derivedDataPath" \
  "printf \"  'derivedDataPath': /tmp/private-dd\n\" >> .xcodebuildmcp/config.yaml" /tmp/private-dd
expect_violation mcp_scheme "sessionDefaults.scheme" \
  "sed -i.bak 's/\"MimiRemote\"/\"private-scheme\"/' .xcodebuildmcp/config.yaml && printf 'scheme: MimiRemote\n' >> .xcodebuildmcp/config.yaml && rm .xcodebuildmcp/config.yaml.bak" private-scheme
expect_violation mcp_configuration "sessionDefaults.configuration" \
  "sed -i.bak 's/Debug/private-build-mode/' .xcodebuildmcp/config.yaml && rm .xcodebuildmcp/config.yaml.bak" private-build-mode
expect_violation mcp_invalid_yaml ".xcodebuildmcp/config.yaml:" \
  "printf '  value: private-yaml-value: invalid\n' >> .xcodebuildmcp/config.yaml" private-yaml-value
expect_violation udid "疑似真机 UDID" \
  'printf "IOS_DEVICE_ID=%s\n" "$physical_udid" > src/notes.txt' "$physical_udid"
expect_violation simulator_udid "Simulator UDID：src/notes.txt:1" \
  'printf "IOS_SIMULATOR_ID=%s\n" "$simulator_udid" > src/notes.txt' "$simulator_udid"
expect_violation size_wildcard "不是精确文件路径" \
  "sed -i.bak 's#    src/big.go)#    src/*)#' scripts/check-source-size.sh && rm scripts/check-source-size.sh.bak"
expect_violation size_wildcard_two_spaces "不是精确文件路径" \
  "sed -i.bak 's#    src/big.go)#  src/*)#' scripts/check-source-size.sh && rm scripts/check-source-size.sh.bak"
expect_violation size_wildcard_tab "不是精确文件路径" \
  "sed -i.bak \"s#    src/big.go)#$(printf '\t')src/*)#\" scripts/check-source-size.sh && rm scripts/check-source-size.sh.bak"
expect_violation size_multiple_patterns "不是精确文件路径" \
  "sed -i.bak 's#    src/big.go)#  (src/big.go | src/other.go)#' scripts/check-source-size.sh && rm scripts/check-source-size.sh.bak"
expect_violation size_inline_case "不是精确文件路径" \
  'printf "%s\n" "exception_reason() { case \"\$1\" in src/*) printf \"%s\" \"原因\" ;; *) return 1 ;; esac; }" > scripts/check-source-size.sh'
expect_violation size_dir "不是精确文件路径" \
  "sed -i.bak 's#    src/big.go)#    src/)#' scripts/check-source-size.sh && rm scripts/check-source-size.sh.bak"
expect_violation size_stale "指向不存在的文件" \
  "git rm -q --cached src/big.go && rm src/big.go"
expect_violation size_no_reason "缺少原因" \
  "sed -i.bak \"s/'回归矩阵，后续按职责拆分'/' '/\" scripts/check-source-size.sh && rm scripts/check-source-size.sh.bak"
expect_violation dead_link "链接到不存在的" \
  "printf '[旧指南](docs/operations/agent-guides/removed.md)\n' >> AGENTS.md"
expect_violation dead_reference_link "链接到不存在的 removed.md" \
  "printf '\n[旧指南][旧]\n\n[旧]: <removed.md#标题> \"说明\"\n' >> docs/operations/agent-guides/a.md"
expect_violation derived_data "没有使用 bash ./scripts/development-cache-path.sh" \
  "printf '#!/usr/bin/env bash\nxcodebuild -derivedDataPath \"\$PWD/build/dd\"\n' > scripts/build-other.sh"
expect_violation derived_data_comment "macos/App/Scripts/build-other.sh 传入 -derivedDataPath" \
  "printf '# 用 development-cache-path.sh 获取路径\nxcodebuild -derivedDataPath /tmp/dd\n' > macos/App/Scripts/build-other.sh"
expect_violation derived_data_unused "scripts/build-other.sh 传入 -derivedDataPath" \
  'printf "%s\n" "dd=\$(bash ./scripts/development-cache-path.sh ios)" "xcodebuild -derivedDataPath /tmp/dd" > scripts/build-other.sh'
expect_violation derived_data_overwritten "scripts/build-other.sh 传入 -derivedDataPath" \
  'printf "%s\n" "dd=\$(bash ./scripts/development-cache-path.sh ios)" "dd=/tmp/dd" "xcodebuild -derivedDataPath \"\$dd\"" > scripts/build-other.sh'
expect_violation derived_data_mixed_output "scripts/build-other.sh 传入 -derivedDataPath" \
  'printf "%s\n" "xcodebuild -derivedDataPath \"\$(bash ./scripts/development-cache-path.sh ios" "echo /tmp/dd)\"" > scripts/build-other.sh'
expect_violation derived_data_python "macos/App/Scripts/build-other.py 传入 -derivedDataPath" \
  "printf 'args = [\"xcodebuild\", \"-derivedDataPath\", \"/tmp/dd\"]\n' > macos/App/Scripts/build-other.py"
expect_violation derived_data_ruby "macos/App/Scripts/build-other.rb 传入 -derivedDataPath" \
  "printf 'system(\"xcodebuild\", \"-derivedDataPath\", \"/tmp/dd\")\n' > macos/App/Scripts/build-other.rb"

echo "check-agent-rules 自测通过：${checked} 项违规均被拦截。"
