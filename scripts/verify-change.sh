#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

usage() {
  cat <<'EOF'
用法：
  bash ./scripts/verify-change.sh [--plan] [--full] [--base <ref>]
  bash ./scripts/verify-change.sh --plan --paths-file <NUL-separated-paths>

默认执行 quick 验证：分析 origin/main...HEAD、暂存区、工作区和未跟踪文件，
只运行受影响栈的最小检查。--plan 只打印计划；--full 升级为受影响栈的完整本地回归。
执行时只输出分项状态与有限的失败日志；完整计划、结果和日志保存在输出的临时目录。
quick 与 full 选择一轮执行，专项测试是否被覆盖仍需核对；不跨轮复用旧结果。
唯一例外：quick 的 iOS App 编译项可复用本 Worktree 输入指纹完全一致的成功构建证据，
--plan 会说明复用哪项证据或需要重建的原因；full 不复用。
EOF
}

fail() {
  echo "分层验证失败：$1" >&2
  exit 1
}

mode="quick"
plan_only=0
base_ref="origin/main"
paths_file=""

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --plan)
      plan_only=1
      shift
      ;;
    --full)
      mode="full"
      shift
      ;;
    --base)
      [[ "$#" -ge 2 ]] || fail "--base 缺少 ref。"
      base_ref="$2"
      shift 2
      ;;
    --paths-file)
      [[ "$#" -ge 2 ]] || fail "--paths-file 缺少路径文件。"
      paths_file="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      fail "未知参数 $1。"
      ;;
  esac
done

for command_name in awk bash git mktemp; do
  command -v "$command_name" >/dev/null 2>&1 \
    || fail "缺少命令 ${command_name}。"
done

if [[ -n "$paths_file" ]]; then
  [[ -f "$paths_file" ]] || fail "路径文件不存在：$paths_file"
else
  git cat-file -e "${base_ref}^{commit}" 2>/dev/null \
    || fail "base ref 不存在：${base_ref}。请先 git fetch origin main，或显式传 --base。"
fi

temporary_root="$(mktemp -d "${TMPDIR:-/tmp}/mimi-verify-change.XXXXXX")"
trap 'rm -rf "$temporary_root"' EXIT
resolved_paths_file="$temporary_root/changed-paths"
: > "$resolved_paths_file"

changed_paths=()
committed_count=0
staged_count=0
unstaged_count=0
untracked_count=0

add_changed_path() {
  local path="$1"
  local existing
  [[ -n "$path" ]] || return 0
  for existing in "${changed_paths[@]:-}"; do
    [[ "$existing" == "$path" ]] && return 0
  done
  changed_paths+=("$path")
}

collect_paths() {
  local source="$1"
  local path
  while IFS= read -r -d '' path; do
    case "$source" in
      committed) committed_count=$((committed_count + 1)) ;;
      staged) staged_count=$((staged_count + 1)) ;;
      unstaged) unstaged_count=$((unstaged_count + 1)) ;;
      untracked) untracked_count=$((untracked_count + 1)) ;;
    esac
    add_changed_path "$path"
  done
}

collect_command_paths() {
  local source="$1"
  local output_file="$2"
  shift 2

  # 先把 Git 输出落到临时文件，再交给循环读取；process substitution 会吞掉
  # 生产者的退出码，浅克隆或无 merge-base 时可能因此误报“没有变更”。
  if ! "$@" > "$output_file"; then
    fail "无法收集 ${source} 变更路径。"
  fi
  collect_paths "$source" < "$output_file"
}

if [[ -n "$paths_file" ]]; then
  collect_paths synthetic < "$paths_file"
else
  collect_command_paths committed "$temporary_root/committed-paths" \
    git diff --name-only -z --no-renames "${base_ref}...HEAD"
  collect_command_paths staged "$temporary_root/staged-paths" \
    git diff --name-only -z --no-renames --cached
  collect_command_paths unstaged "$temporary_root/unstaged-paths" \
    git diff --name-only -z --no-renames
  collect_command_paths untracked "$temporary_root/untracked-paths" \
    git ls-files --others --exclude-standard -z
fi

for path in "${changed_paths[@]:-}"; do
  [[ -n "$path" ]] || continue
  printf '%s\0' "$path" >> "$resolved_paths_file"
done

scope_output="$(bash ./scripts/ci-pr-scope.sh --paths-file "$resolved_paths_file")"
go_scope="$(printf '%s\n' "$scope_output" | awk -F= '$1 == "go" { print $2 }')"
ios_scope="$(printf '%s\n' "$scope_output" | awk -F= '$1 == "ios" { print $2 }')"
rust_scope="$(printf '%s\n' "$scope_output" | awk -F= '$1 == "rust" { print $2 }')"
macos_scope="$(printf '%s\n' "$scope_output" | awk -F= '$1 == "macos" { print $2 }')"
docs_scope="$(printf '%s\n' "$scope_output" | awk -F= '$1 == "docs" { print $2 }')"
windows_scope="$(printf '%s\n' "$scope_output" | awk -F= '$1 == "windows" { print $2 }')"
ios_full_scope="$(printf '%s\n' "$scope_output" | awk -F= '$1 == "ios_full" { print $2 }')"
tailcat_scope="$(printf '%s\n' "$scope_output" | awk -F= '$1 == "tailcat" { print $2 }')"
tailcat_integration_scope="$(printf '%s\n' "$scope_output" | awk -F= '$1 == "tailcat_integration" { print $2 }')"
darwin_go_scope="$(printf '%s\n' "$scope_output" | awk -F= '$1 == "darwin_go" { print $2 }')"

# config.example.json 与 README/示例文档同类：对外发布的配置示例，不是产品源码。
# 此前它没有映射，改一行也会让 quick 在任何检查前 fail closed；这里按文档路径归口到文档静态门禁。
is_documentation_path() {
  case "$1" in
    *.md|README|README.*|CONTRIBUTING.*|AGENTS.md|SECURITY.md|LICENSE|LICENSE.*|*/LICENSE|*/LICENSE.*|config.example.json|docs/*|web/*|artifacts/*|output/imagegen/*.png)
      return 0
      ;;
  esac
  return 1
}

is_control_path() {
  case "$1" in
    .github/*|scripts/*|packaging/*|config/*|config.example.json|.goreleaser.yml|.gitignore|.gitattributes|.editorconfig|.xcodebuildmcp/*)
      return 0
      ;;
  esac
  return 1
}

is_go_source_path() {
  case "$1" in
    experiments/tailcat/*|windows/*)
      return 1
      ;;
  esac
  case "$1" in
    *.go|go.mod|go.sum|cmd/*|internal/*|contracts/mimi-protocol/*|contracts/harness-native/*|contracts/file-references/*)
      return 0
      ;;
  esac
  return 1
}

is_ios_source_path() {
  case "$1" in
    ios/MimiRemote/*|experiments/tailcat/*|contracts/mimi-protocol/*|internal/protocolcontract/*|contracts/harness-native/*|contracts/file-references/*)
      return 0
      ;;
  esac
  return 1
}

is_rust_source_path() {
  case "$1" in
    Cargo.toml|Cargo.lock|bridges/claude/*)
      return 0
      ;;
  esac
  return 1
}

# 基于 Claude Agent SDK 及共享 appserver-kit 的 TypeScript 适配器，与 Rust bridge 分开验证。
is_claude_sdk_source_path() {
  case "$1" in
    bridges/appserver-kit/*|bridges/claude-sdk/*|scripts/check-claude-sdk-adapter.sh)
      return 0
      ;;
  esac
  return 1
}

is_agy_acp_source_path() {
  case "$1" in
    bridges/appserver-kit/*|bridges/agy-acp/*|scripts/check-agy-acp-adapter.sh)
      return 0
      ;;
  esac
  return 1
}

is_macos_source_path() {
  case "$1" in
    macos/MimiRemoteMac/*)
      return 0
      ;;
  esac
  return 1
}

all_docs=true
direct_go=false
direct_ios=false
direct_rust=false
direct_macos=false
direct_windows=false
direct_claude_sdk=false
direct_agy_acp=false
direct_pi=false
has_control=false
has_contract=false
has_harness_native_contract=false
has_release_control=false
has_gate_control=false
has_codex_control=false
has_verify_control=false
has_packaging_control=false
has_macos_installer_signing_control=false
has_source_size_control=false
has_repository_security_control=false
has_notices_control=false
has_ios_privacy_control=false
has_ios_device_control=false
has_tailcat_source=false
has_ios_asc_control=false
has_critical_mapping_control=false
has_ios_test_inventory_control=false
has_linear_polling_control=false
has_agentd_restart_control=false
has_development_cache_control=false
unknown_paths=()
shell_paths=()
yaml_paths=()
ruby_paths=()
python_paths=()
json_paths=()
powershell_paths=()
go_packages=()
go_requires_full=false
rust_all=false
rust_codex=false
rust_core=false
rust_claude=false

add_unique_value() {
  local value="$1"
  shift
  local existing
  for existing in "$@"; do
    [[ "$existing" == "$value" ]] && return 1
  done
  return 0
}

add_go_package_for_path() {
  local source_path="$1"
  local candidate="."
  local go_file
  local package_path

  [[ "$source_path" == */* ]] && candidate="${source_path%/*}"
  while true; do
    for go_file in "$candidate"/*.go; do
      if [[ -f "$go_file" ]]; then
        package_path="."
        [[ "$candidate" != "." ]] && package_path="./${candidate}"
        if add_unique_value "$package_path" "${go_packages[@]:-}"; then
          go_packages+=("$package_path")
        fi
        return 0
      fi
    done

    [[ "$candidate" == "." ]] && break
    if [[ "$candidate" == */* ]]; then
      candidate="${candidate%/*}"
    else
      candidate="."
    fi
  done

  # 删除整个 package、go.mod/go.sum 或无法归属 package 时，用完整 Go 回归兜底。
  go_requires_full=true
}

classify_rust_path() {
  case "$1" in
    Cargo.toml|Cargo.lock)
      rust_all=true
      ;;
    bridges/claude/crates/codex-proto/*)
      rust_codex=true
      rust_core=true
      rust_claude=true
      ;;
    bridges/claude/crates/bridge-core/*)
      rust_core=true
      rust_claude=true
      ;;
    bridges/claude/crates/claude-bridge/*)
      rust_claude=true
      ;;
    *)
      rust_all=true
      ;;
  esac
}

for path in "${changed_paths[@]:-}"; do
  [[ -n "$path" ]] || continue

  path_is_documentation=false
  path_is_go=false
  path_is_ios=false
  path_is_rust=false
  path_is_macos=false
  path_is_claude_sdk=false
  path_is_agy_acp=false
  path_is_pi=false
  path_is_windows=false
  case "$path" in
    contracts/host-cli/*)
      path_is_windows=true; direct_windows=true
      path_is_go=true; direct_go=true
      path_is_macos=true; direct_macos=true
      add_go_package_for_path "cmd/agentd/tailcat.go"
      add_go_package_for_path "internal/httpapi/tailcat.go"
      ;;
    windows/*|scripts/test-windows-*.ps1|scripts/check-windows-*.ps1|scripts/publish-windows-client.ps1|scripts/copy-windows-client-notices.ps1)
      path_is_windows=true; direct_windows=true ;;
  esac

  if is_documentation_path "$path"; then
    path_is_documentation=true
  else
    all_docs=false
    if is_go_source_path "$path"; then
      path_is_go=true
      direct_go=true
      case "$path" in
        contracts/mimi-protocol/*|contracts/harness-native/*)
          # 共享 fixture 由专用契约检查覆盖；quick 不再重复一次全仓 Go test。
          ;;
        contracts/file-references/*)
          # 文件路径识别用例只由 internal/httpapi 的 Go 测试与 iOS XCTest 读取。
          add_go_package_for_path "internal/httpapi/session_file_references.go"
          ;;
        *)
          add_go_package_for_path "$path"
          ;;
      esac
    fi
    if is_ios_source_path "$path"; then
      path_is_ios=true
      direct_ios=true
    fi
    if is_rust_source_path "$path"; then
      path_is_rust=true
      direct_rust=true
      classify_rust_path "$path"
    fi
    if is_macos_source_path "$path"; then
      path_is_macos=true
      direct_macos=true
    fi
    if is_claude_sdk_source_path "$path"; then
      path_is_claude_sdk=true
      direct_claude_sdk=true
    fi
    if is_agy_acp_source_path "$path"; then
      path_is_agy_acp=true
      direct_agy_acp=true
    fi
    if [[ "$path" == bridges/pi/* || "$path" == bridges/appserver-kit/* ]]; then
      path_is_pi=true
      direct_pi=true
    fi
  fi
  if is_control_path "$path"; then
    has_control=true
  fi

  case "$path" in
    experiments/tailcat/*)
      has_tailcat_source=true
      ;;
  esac
  case "$path" in
    contracts/mimi-protocol/*|internal/protocolcontract/*)
      has_contract=true
      ;;
  esac
  case "$path" in
    contracts/harness-native/*)
      has_harness_native_contract=true
      ;;
  esac
  case "$path" in
    .github/workflows/release.yml|.github/workflows/nightly.yml|scripts/check-nightly-release.sh|scripts/generate-nightly-what-to-test.rb|scripts/check-release-source.sh|scripts/check-release-studio*.py|scripts/test-release-studio.py|scripts/verify-release.sh|scripts/ios_testflight_*|config/release/*|docs/nightly-release.md)
      has_release_control=true
      ;;
  esac
  case "$path" in
    .github/workflows/*|.github/actions/*|.github/dependabot.yml|scripts/ci-ios-cache-keys.sh|scripts/ci-pr-scope.sh|scripts/ci-main.py|scripts/test-ci-main.py|scripts/ci-apple-*.py|scripts/ci-apple-go.sh|scripts/ci-apple-go-format.sh|scripts/test-ci-apple-*.py|scripts/check-pr-gate.sh|scripts/test-darwin-go.py|scripts/test-windows-go.py)
      has_gate_control=true
      ;;
  esac
  case "$path" in
    .github/workflows/codex-protocol.yml|scripts/check-codex-protocol.sh|docs/codex-protocol-support.md)
      has_codex_control=true
      ;;
  esac
  case "$path" in
    scripts/verify-change.sh|scripts/test-verify-change.sh|CONTRIBUTING.md|README.md|README.zh-CN.md)
      has_verify_control=true
      ;;
  esac
  case "$path" in
    packaging/*|.goreleaser.yml|scripts/check-packaging.sh|scripts/check-release-studio*.py|scripts/test-release-studio.py|scripts/check-release-prerequisites.sh|scripts/install-linux*.sh|scripts/test-install-linux*.sh|scripts/verify-release.sh|scripts/build-*-installer.*|scripts/check-*-installer.*|scripts/test-macos-installer-signing.sh|scripts/macos-installer-publish.py|scripts/macos-installer-signing.sh)
      has_packaging_control=true
      ;;
  esac
  case "$path" in
    scripts/build-macos-installer.sh|scripts/check-macos-installer.sh|scripts/test-macos-installer-signing.sh|scripts/macos-installer-publish.py|scripts/macos-installer-signing.sh|macos/MimiRemoteMac/Scripts/embed-agentd.sh|macos/MimiRemoteMac/Resources/ClaudeAdapter.entitlements|macos/MimiRemoteMac/Resources/MimiRemoteMac.entitlements)
      has_macos_installer_signing_control=true
      ;;
  esac
  case "$path" in
    scripts/check-source-size.sh|scripts/test-check-source-size.sh)
      has_source_size_control=true
      ;;
  esac
  case "$path" in
    .github/workflows/public-repo-safety.yml|scripts/check-public-repo-safety.sh|scripts/test-public-repo-safety.sh|scripts/check-third-party-notices.sh)
      has_repository_security_control=true
      ;;
    LICENSE|NOTICE.md|THIRD_PARTY_NOTICES.md|packaging/windows/licenses/*)
      has_notices_control=true
      ;;
  esac
  case "$path" in
    scripts/check-ios-network-security.sh|scripts/check-ios-privacy-manifest.sh|*/PrivacyInfo.xcprivacy)
      has_ios_privacy_control=true
      ;;
  esac
  case "$path" in
    scripts/ios-dev.sh|scripts/build-tailcat-mobile.sh|scripts/ios-device-lease.sh|scripts/ios-build-evidence.sh|scripts/ios-device-gui-handoff-macos.sh|scripts/test-ios-device-management.sh|scripts/test-ios-build-evidence.sh|scripts/test-tailcat-mobile-build.sh|scripts/test-ios-device-gui-handoff-macos.sh|scripts/testdata/ios-device-management/*|scripts/testdata/tailcat-mobile/*)
      has_ios_device_control=true
      ;;
  esac
  case "$path" in
    scripts/ios_asc_*|scripts/test-ios-asc-cli.sh|scripts/distribute_internal_build.rb|config/release/ios-asc-cli.env)
      has_ios_asc_control=true
      ;;
  esac
  case "$path" in
    scripts/check-critical-regressions.sh|scripts/test-conversation-regressions.sh|scripts/test-conversation-results.py)
      has_critical_mapping_control=true
      ;;
  esac
  case "$path" in
    # 新增、删除或改名测试都可能让 selector 静默落空或让测试类失去归属。
    ios/MimiRemote/Tests/MimiRemoteTests/*|ios/MimiRemote/MimiRemote.xcodeproj/project.pbxproj|config/ios-tests/*|scripts/ios-test-inventory.py|scripts/check-ios-test-selectors.sh|scripts/test-ios-test-inventory.sh|scripts/test-ios-full-suite.sh|scripts/test-conversation-regressions.sh)
      has_ios_test_inventory_control=true
      ;;
  esac
  case "$path" in
    scripts/check-linear-polling-safety.sh|scripts/install-linear-poll-guard.sh|config/automations/*)
      has_linear_polling_control=true
      ;;
  esac
  case "$path" in
    scripts/restart-agentd-dev-macos.sh|scripts/restart-agentd-dev-handoff-macos.sh|scripts/sign-agentd-dev-macos.sh)
      has_agentd_restart_control=true
      ;;
  esac
  case "$path" in
    scripts/development-cache-path.sh|scripts/development-cache-lock.sh|scripts/test-development-cache.sh|scripts/test-macos-local-cache.sh|scripts/ios-dev.sh|scripts/ios-build-evidence.sh|scripts/build-tailcat-mobile.sh|scripts/test-macos-app.sh|macos/MimiRemoteMac/Scripts/build-local.sh|macos/MimiRemoteMac/Scripts/install-local.sh)
      has_development_cache_control=true
      ;;
  esac

  case "$path" in
    *.sh|scripts/git-testflight-push)
      [[ -f "$path" ]] && shell_paths+=("$path")
      ;;
    *.rb)
      [[ -f "$path" ]] && ruby_paths+=("$path")
      ;;
    *.py)
      [[ -f "$path" ]] && python_paths+=("$path")
      ;;
    *.ps1)
      [[ -f "$path" ]] && powershell_paths+=("$path")
      ;;
    *.yml|*.yaml)
      [[ -f "$path" ]] && yaml_paths+=("$path")
      ;;
    # 只收根目录的配置模板。iOS 与 contracts 下的 JSON 是产品数据，各自被所在
    # 语言栈的构建或协议检查覆盖，不在这里做语法预检。
    config.example.json)
      [[ -f "$path" ]] && json_paths+=("$path")
      ;;
  esac

  if [[ "$path_is_documentation" == false ]] && \
     ! is_control_path "$path" && \
     [[ "$path_is_go" == false ]] && \
     [[ "$path_is_ios" == false ]] && \
     [[ "$path_is_rust" == false ]] && \
     [[ "$path_is_macos" == false ]] && \
     [[ "$path_is_claude_sdk" == false ]] && \
     [[ "$path_is_agy_acp" == false ]] && \
     [[ "$path_is_pi" == false ]] && \
     [[ "$path_is_windows" == false ]]; then
    unknown_paths+=("$path")
  fi
done

checks=()
check_reasons=()
check_domains=()
ios_quick_target_env="IOS_TARGET_MODE=simulator IOS_SIMULATOR_ID= IOS_SIMULATOR_NAME='iPad Pro 13-inch (M5)'"
ios_quick_check_command=""
ios_evidence_status=""

add_check() {
  local reason="$1"
  local command="$2"
  local existing
  for existing in "${checks[@]:-}"; do
    [[ "$existing" == "$command" ]] && return 0
  done
  check_reasons+=("$reason")
  checks+=("$command")
  # 前置项标记它阻塞的技术栈，重型项标记自身技术栈；空值表示没有构建依赖。
  check_domains+=("${3:-}")
}

shell_quote() {
  local quoted
  printf -v quoted '%q' "$1"
  printf '%s' "$quoted"
}

if [[ -z "$paths_file" ]]; then
  add_check "已提交差异的空白/冲突标记" "git diff --check $(shell_quote "$base_ref")...HEAD"
  add_check "暂存区差异的空白/冲突标记" "git diff --cached --check"
  add_check "工作区差异的空白/冲突标记" "git diff --check"
fi

if [[ "${#shell_paths[@]}" -gt 0 ]]; then
  shell_command=""
  for path in "${shell_paths[@]}"; do
    [[ -z "$shell_command" ]] || shell_command+=" && "
    shell_command+="bash -n -- $(shell_quote "$path")"
  done
  add_check "变更的 Shell 脚本先做语法检查" "$shell_command" "all"
fi

if [[ "${#yaml_paths[@]}" -gt 0 ]]; then
  command -v ruby >/dev/null 2>&1 || fail "YAML 语法检查需要 ruby。"
  yaml_command="ruby -e 'require \"yaml\"; ARGV.each { |path| YAML.parse_file(path) }' --"
  for path in "${yaml_paths[@]}"; do
    yaml_command+=" $(shell_quote "$path")"
  done
  add_check "变更的 YAML 文件先做语法解析" "$yaml_command" "all"
fi

if [[ "${#ruby_paths[@]}" -gt 0 ]]; then
  command -v ruby >/dev/null 2>&1 || fail "Ruby 语法检查需要 ruby。"
  ruby_command=""
  for path in "${ruby_paths[@]}"; do
    [[ -z "$ruby_command" ]] || ruby_command+=" && "
    ruby_command+="ruby -c -- $(shell_quote "$path")"
  done
  add_check "变更的 Ruby 脚本先做语法检查" "$ruby_command" "all"
fi

if [[ "${#python_paths[@]}" -gt 0 ]]; then
  command -v python3 >/dev/null 2>&1 || fail "Python 语法检查需要 python3。"
  python_command="python3 -c 'import ast, pathlib, sys; [ast.parse(pathlib.Path(path).read_text(), filename=path) for path in sys.argv[1:]]'"
  for path in "${python_paths[@]}"; do
    python_command+=" $(shell_quote "$path")"
  done
  add_check "变更的 Python 脚本先做无产物语法检查" "$python_command" "all"
fi

if [[ "${#json_paths[@]}" -gt 0 ]]; then
  command -v python3 >/dev/null 2>&1 || fail "JSON 语法检查需要 python3。"
  json_command="python3 -c 'import json, pathlib, sys; [json.loads(pathlib.Path(path).read_text()) for path in sys.argv[1:]]'"
  for path in "${json_paths[@]}"; do
    json_command+=" $(shell_quote "$path")"
  done
  add_check "变更的 JSON 配置模板先做语法解析" "$json_command" "all"
fi

if [[ "$docs_scope" == true ]]; then
  add_check "文档与公开发布说明使用轻量静态门禁" "bash ./scripts/check-docs-static.sh"
fi

if [[ ( "$has_gate_control" == true || "$mode" == "full" ) && "$has_repository_security_control" == false ]]; then
  add_check "CI 编排或路径分类变化必须通过 Gate 自检" "bash ./scripts/check-pr-gate.sh"
fi
if [[ "$has_verify_control" == true && "$has_gate_control" == false && "$mode" != "full" && "$has_repository_security_control" == false ]]; then
  # check-pr-gate.sh 已包含这项自测；同一轮不要嵌套执行两次。
  add_check "分层验证入口或说明变化必须通过无设备自测" "bash ./scripts/test-verify-change.sh"
fi
if [[ "$has_release_control" == true ]]; then
  if [[ "$has_gate_control" == false && "$has_repository_security_control" == false ]]; then
    add_check "Release/Nightly 控制面先做信任门静态检查" "bash ./scripts/check-nightly-release.sh --check"
  fi
  add_check "Release/Nightly 信任门必须保持 fail-closed" "bash ./scripts/check-nightly-release.sh --self-test"
fi
if [[ "$has_codex_control" == true ]]; then
  add_check "Codex 协议快照相关变化" "bash ./scripts/check-codex-protocol.sh"
fi
if [[ "$has_packaging_control" == true ]]; then
  add_check "打包与 Release 来源策略变化" "bash ./scripts/check-packaging.sh"
fi
if [[ "$has_repository_security_control" == true ]]; then
  add_check "公开仓库安全门自身变化必须执行完整安全检查" "bash ./scripts/check-public-repo-safety.sh"
elif [[ "$has_notices_control" == true ]]; then
  # 许可清单是安全门的输入；仅输入变化时校验许可，不把它误判成安全门自身修改并扫描完整历史。
  add_check "许可及第三方声明变化校验分发清单" "bash ./scripts/check-third-party-notices.sh"
fi
if [[ "$has_ios_privacy_control" == true ]]; then
  add_check "iOS 网络与隐私边界变化必须执行专项静态检查" "bash ./scripts/check-ios-network-security.sh && bash ./scripts/check-ios-privacy-manifest.sh" "ios"
fi
if [[ "$has_ios_device_control" == true ]]; then
  add_check "iOS 目标、Tailcat 构建、租约、构建证据和真机 GUI 交接变化使用专项自测" "bash ./scripts/test-tailcat-mobile-build.sh && bash ./scripts/test-ios-device-management.sh && bash ./scripts/test-ios-build-evidence.sh && bash ./scripts/test-ios-device-gui-handoff-macos.sh" "ios"
fi
if [[ "$has_ios_asc_control" == true ]]; then
  add_check "App Store Connect CLI 封装变化使用本地 fake ASC 自测" "bash ./scripts/test-ios-asc-cli.sh"
fi
if [[ "$has_critical_mapping_control" == true && "$has_gate_control" == false && "$mode" != "full" && "$has_repository_security_control" == false ]]; then
  add_check "关键用户链路 selector 与结果保留策略执行无设备自检" "bash ./scripts/check-critical-regressions.sh && python3 ./scripts/test-conversation-results.py"
fi
if [[ "$has_ios_test_inventory_control" == true && "$has_gate_control" == false && "$mode" != "full" && "$has_repository_security_control" == false ]]; then
  inventory_command="bash ./scripts/test-ios-test-inventory.sh"
  # check-critical-regressions.sh 已扫描真实清单，夹具自测仍需独立执行。
  if [[ "$has_critical_mapping_control" == false ]]; then
    inventory_command+=" && bash ./scripts/check-ios-test-selectors.sh"
  fi
  add_check "iOS 测试类、selector、每晚集合与隔离清单保持一致" "$inventory_command"
fi
if [[ "$has_linear_polling_control" == true ]]; then
  add_check "Linear 自动化变化保持本地 guard 和单轮调用约束" "bash ./scripts/check-linear-polling-safety.sh"
fi
if [[ "$has_agentd_restart_control" == true ]]; then
  add_check "agentd 本地重启链路只执行无安装副作用的 self-test" "bash ./scripts/restart-agentd-dev-macos.sh --self-test"
fi
if [[ "$has_development_cache_control" == true ]]; then
  add_check "本地重型构建必须复用仓库外缓存并串行写入" "bash ./scripts/test-development-cache.sh" "all"
fi
if [[ "$direct_go" == true && ( "$mode" == "full" || "${#go_packages[@]}" -gt 8 ) ]]; then
  go_requires_full=true
fi
if [[ "$has_contract" == true ]]; then
  if [[ "$go_requires_full" == true || " ${go_packages[*]:-} " == *" ./internal/httpapi "* ]]; then
    add_check "Go 回归已包含 HTTP 契约用例，单独核对两端生成文件" "go run ./internal/protocolcontract/cmd/generate --check" "go ios"
  else
    add_check "Go/iOS 共享契约变化" "bash ./scripts/check-mimi-protocol-contract.sh" "go ios"
  fi
fi
if [[ "$has_harness_native_contract" == true ]]; then
  add_check "原生 Harness 契约夹具完整性" "bash ./scripts/check-harness-native-contract.sh" "go ios"
fi
if [[ "$has_source_size_control" == true ]]; then
  add_check "源码体积门禁自测包含真实工作树检查" "bash ./scripts/test-check-source-size.sh" "go ios windows"
elif [[ "$direct_go" == true || "$direct_ios" == true || "$direct_windows" == true ]]; then
  # 先用秒级门禁拦住超大源文件，避免等到 Xcode/Go 构建后才失败。
  add_check "Go/iOS/Windows 源码体积快速门禁" "bash ./scripts/check-source-size.sh" "go ios windows"
fi
if [[ "$direct_rust" == true ]]; then
  add_check "Rust 格式检查" "cargo fmt --all -- --check" "rust"
fi
if [[ "$mode" == "full" ]]; then
  # 普通本地 full 不重复扫描完整历史。PR 增量与 main 完整历史扫描由现有
  # Public Repository Safety 工作流执行；安全门自身变更仍走上面的完整检查。
  add_check "full 模式补齐 Codex 协议检查" "bash ./scripts/check-codex-protocol.sh"
fi

# 前置门禁失败时不继续昂贵的语言构建；后面的测试互相独立，失败后仍可汇总。
preflight_count="${#checks[@]}"

if [[ "$direct_go" == true ]]; then
  # 计划按包承诺覆盖范围，不能继承 GOFLAGS 中的定向筛选或只列出用例。
  go_test_flags="-count=1 -run=. -skip= -list="
  if [[ "$go_requires_full" == true ]]; then
    add_check "Go 受影响范围使用完整回归" "go test ./... $go_test_flags" "go"
  elif [[ "${#go_packages[@]}" -gt 0 ]]; then
    go_test_command="go test"
    for package_path in "${go_packages[@]}"; do
      go_test_command+=" $(shell_quote "$package_path")"
    done
    add_check "Go quick 只测试直接变更的 package" "$go_test_command $go_test_flags" "go"
  elif [[ "$has_contract" == false && "$has_harness_native_contract" == false ]]; then
    add_check "Go 受影响范围无法定位 package，使用完整回归" "go test ./... $go_test_flags" "go"
  fi
  if [[ "$mode" == "full" ]]; then
    add_check "Go full 补充静态分析" "go vet ./..." "go"
  fi
fi

if [[ "$has_tailcat_source" == true ]]; then
  add_check "Tailcat 独立 Go module 变化使用自身测试" "(cd experiments/tailcat && go test ./... -count=1)" "ios"
fi

if [[ "$direct_ios" == true ]]; then
  if [[ "$mode" == "full" ]]; then
    # Go 变更由上方独立 Go 计划覆盖；iOS 阶段不在 macOS/Simulator 链路重复执行。
    add_check "iOS full 单次执行核心链路与双语资源回归" "bash ./scripts/test-conversation-regressions.sh --ios-only" "ios"
  else
    # quick 只证明生产 App 能在固定 M5 Simulator 上编译。整个 XCTest 测试包会随
    # 项目增长而持续变慢；问题相关 selector 应在开发阶段单独执行，完整集合交给 full/CI。
    # 开发阶段的定向测试已在同一 M5 上编译过完全相同的输入时，ios-dev.sh 复用该
    # 构建证据，不再排队占用设备；证据缺失或任何输入变化时照常构建。
    add_check "iOS quick 只编译 App，不编译或运行 XCTest；输入完全一致时复用本 Worktree 的成功构建证据" \
      "IOS_BUILD_EVIDENCE_REUSE=1 ${ios_quick_target_env} bash ./scripts/ios-dev.sh build" "ios"
    ios_quick_check_command="IOS_BUILD_EVIDENCE_REUSE=1 ${ios_quick_target_env} bash ./scripts/ios-dev.sh build"
  fi
fi

if [[ "$direct_rust" == true ]]; then
  rust_test_command='CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$(bash ./scripts/development-cache-path.sh cargo/target)}" cargo test --locked'
  if [[ "$rust_all" == true || "$mode" == "full" ]]; then
    rust_codex=true
    rust_core=true
    rust_claude=true
  fi
  [[ "$rust_codex" == true ]] && rust_test_command+=" -p alleycat-codex-proto"
  [[ "$rust_core" == true ]] && rust_test_command+=" -p alleycat-bridge-core"
  [[ "$rust_claude" == true ]] && rust_test_command+=" -p alleycat-claude-bridge"
  add_check "Rust 只回归变更 crate 及其下游 crate" "$rust_test_command" "rust"
fi

if [[ "$direct_claude_sdk" == true ]]; then
  add_check "Claude SDK 适配器：锁定依赖、类型检查与测试" "bash ./scripts/check-claude-sdk-adapter.sh" "claude-sdk"
fi

if [[ "$direct_agy_acp" == true ]]; then
  agy_command="bash ./scripts/check-agy-acp-adapter.sh"
  if [[ "$direct_claude_sdk" == true ]]; then
    agy_command+=" --adapter-only"
  fi
  add_check "Antigravity ACP 适配器：锁定依赖、类型检查与测试" "$agy_command" "agy-acp"
fi

if [[ "$direct_pi" == true ]]; then
  add_check "Pi 适配器与终端扩展：类型检查、构建与双向接续测试" "cd bridges/pi && bun install --frozen-lockfile --omit optional && bun run typecheck && bun run build && bun test" "pi"
fi

if [[ "$direct_windows" == true ]]; then
  add_check "Windows 宿主编译、单测与隔离进程树验证" "pwsh -NoProfile -File ./scripts/test-windows-app.ps1" "windows"
fi

if [[ "$direct_macos" == true ]]; then
  add_check "Mac App 变更执行统一无签名编译测试" "bash ./scripts/test-macos-app.sh" "macos"
elif [[ "$has_macos_installer_signing_control" == true && "$(uname -s)" == "Darwin" ]]; then
  add_check "Mac 安装包签名相关脚本变化在 Darwin 上执行真实签名防回归测试" "bash ./scripts/test-macos-installer-signing.sh" "macos"
fi

print_plan() {
  plan_suffix=""
  [[ "$plan_only" -eq 1 ]] && plan_suffix="（仅计划）"
  echo "Mimi 分层验证计划"
  echo "- 模式：${mode}${plan_suffix}"
  if [[ -n "$paths_file" ]]; then
    echo "- 变更来源：显式 paths file"
  else
    echo "- Base：${base_ref}"
    echo "- 来源计数：committed=${committed_count}, staged=${staged_count}, unstaged=${unstaged_count}, untracked=${untracked_count}"
  fi
  echo "- 去重后路径：${#changed_paths[@]}"
  echo "- PR Gate scope：go=${go_scope}, ios=${ios_scope}, rust=${rust_scope}, macos=${macos_scope}, docs=${docs_scope}, windows=${windows_scope}, darwin_go=${darwin_go_scope}, ios_full=${ios_full_scope}, tailcat=${tailcat_scope}, tailcat_integration=${tailcat_integration_scope}"
  echo

  echo "验证阶段："
  if [[ "$mode" == "full" ]]; then
    echo "- 当前：full；交付报告必须说明命中的高风险条件。"
  else
    echo "- 当前：quick；只在最后一次代码修改后执行一次，不要在每个微调后重复执行。"
  fi
  echo "- 开发中：只运行问题直接相关的 package、XCTest selector、快照或静态检查。"
  echo "- full 条件：高风险状态语义、影响范围无法界定的大重构、本地 full 能补齐必要回归的 CI 覆盖缺口、正式发布或用户明确要求。"
  echo "- 跨栈或共享协议：定向覆盖接口兼容与失败/降级链路；不因语言数量自动升级 full。"
  echo "- 非 full 条件：普通 UI、文案、单 package、测试文件、改动文件较多、准备提交或“为了保险”。"
  if [[ "$has_contract" == true || "$has_harness_native_contract" == true ]]; then
    echo "- 自动高风险信号：检测到 Go/iOS 共享协议路径；核对兼容语义和定向契约覆盖后评估 full。"
  elif [[ "$direct_go" == true && "$direct_ios" == true ]] || \
       [[ "$direct_go" == true && "$direct_rust" == true ]] || \
       [[ "$direct_go" == true && "$direct_macos" == true ]] || \
       [[ "$direct_ios" == true && "$direct_rust" == true ]] || \
       [[ "$direct_ios" == true && "$direct_macos" == true ]] || \
       [[ "$direct_rust" == true && "$direct_macos" == true ]]; then
    echo "- 自动高风险信号：检测到多个产品栈；先确认接口语义与定向覆盖，不自动执行 full。"
  else
    echo "- 自动高风险信号：未检测到；除非存在脚本无法识别的高风险语义，否则保持 quick。"
  fi
  echo

  if [[ "${#changed_paths[@]}" -eq 0 ]]; then
    echo "没有发现需要验证的变更。"
    return 0
  fi

  echo "变更路径："
  for path in "${changed_paths[@]}"; do
    echo "- ${path}"
  done
  echo

  if [[ "$all_docs" == true ]]; then
    echo "判定：纯文档/静态内容；不启动 Go、Cargo、Xcode 或真机。"
  elif [[ "$has_control" == true && "$direct_go" == false && "$direct_ios" == false && "$direct_rust" == false && "$direct_macos" == false && "$direct_windows" == false ]]; then
    echo "判定：CI/脚本/发布控制面；只运行语法与映射自检，不启动语言构建。"
  else
    echo "判定：包含产品源码；只验证直接受影响的语言栈。"
  fi

  echo "跳过的语言栈："
  [[ "$direct_go" == false ]] && echo "- Go：没有直接 Go 产品路径。"
  [[ "$direct_ios" == false ]] && echo "- iOS：没有直接 iOS 产品路径，不启动 Xcode/Simulator/真机。"
  [[ "$direct_rust" == false ]] && echo "- Rust：没有直接 bridge 产品路径。"
  [[ "$direct_macos" == false ]] && echo "- Mac App：没有直接 Mac App 产品路径。"
  if [[ "$direct_go" == true && "$direct_ios" == true && "$direct_rust" == true && "$direct_macos" == true ]]; then
    echo "- 无：四个产品栈均受影响。"
  fi

  if [[ "$direct_ios" == true ]]; then
    echo "真机：默认延后。相机、通知、Keychain、Tailscale/弱网、性能和发布前专项仍必须单独真机验收。"
  fi
  if [[ "$direct_windows" == true ]]; then
    echo "Windows：本轮执行宿主构建与隔离测试，需要 Windows、PowerShell 7 和 .NET Native AOT 工具链。"
  elif [[ "${#powershell_paths[@]}" -gt 0 ]]; then
    echo "Windows：PowerShell 脚本的执行与平台语义延后到 Windows CI；本地不启动额外虚拟机。"
  fi
  if [[ "$mode" == "quick" ]]; then
    echo "完整回归：默认延后到 --full 或 PR Gate；不要在每个微调后重复执行。"
  else
    echo "覆盖核对：Go/Rust full 扩大本轮 package/crate 测试集；iOS full 构建 App 并运行核心 selector。"
    echo "专项缺项：对照实际命令、目标、配置与 selector 补齐；不能把 full 当作所有专项均已覆盖。"
  fi
  if [[ -n "$ios_quick_check_command" ]]; then
    echo "结果复用：只有 iOS App 编译项可复用本 Worktree 输入指纹完全一致的成功构建证据；其他检查本轮重新执行，不引用此前或其他 Worktree 的通过记录。"
  else
    echo "结果复用：本轮重新执行计划，不自动引用此前或其他 Worktree 的通过记录。"
  fi
  echo "安全检查：普通 PR 由 CI 增量扫描，main push/手动安全工作流扫描完整历史；安全门自身变更仍本地完整检查。"
  echo "CI 交接：核对 PR 最新受检提交及必需检查；不同工具链结果分开记录。等待时保持 Verify，成功和失败均回原任务收尾。"
  echo "等待方式：由执行工具挂起等待完成，不反复读取无变化日志；未确认宿主完成事件时不承诺自动恢复。"
  if [[ "${#unknown_paths[@]}" -gt 0 ]]; then
    echo "人工确认：以下路径没有验证映射，quick 不会把它们静默视为通过："
    for path in "${unknown_paths[@]}"; do
      echo "- ${path}"
    done
  fi
  echo

  echo "将执行 ${#checks[@]} 项："
  for index in "${!checks[@]}"; do
    echo "$((index + 1)). ${check_reasons[$index]}"
    echo "   ${checks[$index]}"
    if [[ "$index" -lt "$preflight_count" && -n "${check_domains[$index]}" ]]; then
      echo "   前置失败阻塞：${check_domains[$index]}"
    fi
    if [[ -n "$ios_evidence_status" && "${checks[$index]}" == "$ios_quick_check_command" ]]; then
      echo "   构建证据：${ios_evidence_status}"
    fi
  done
}

# 只在本机变更集的 --plan 中预判构建证据；执行时由检查本身重新判定并写入日志。
# 显式 paths file 用于计划自检，与本机构建状态无关，不读取证据。
resolve_ios_evidence_status() {
  local output status=0
  [[ "$plan_only" -eq 1 && -z "$paths_file" && -n "$ios_quick_check_command" ]] || return 0
  output="$(bash -c "${ios_quick_target_env} bash ./scripts/ios-dev.sh build-evidence" 2>&1)" || status=$?
  output="$(printf '%s\n' "$output" | awk 'NF { print; exit }')"
  case "$status" in
    0|3) ios_evidence_status="$output" ;;
    *) ios_evidence_status="无法检查（${output:-退出码 ${status}}）；执行时按正常构建处理" ;;
  esac
}

if [[ "$plan_only" -eq 1 ]]; then
  resolve_ios_evidence_status
  print_plan
  exit 0
fi

if [[ "${#unknown_paths[@]}" -gt 0 ]]; then
  print_plan
  fail "存在未映射路径；请先人工确认风险并补充映射，不要用 quick 静默跳过。"
fi
if [[ "${#changed_paths[@]}" -eq 0 ]]; then
  print_plan
  exit 0
fi

# 日志是诊断记录，不是可复用的通过凭据。放在仓库外，避免改变下一轮变更集合。
result_dir="$(mktemp -d "${TMPDIR:-/tmp}/mimi-verify-results.XXXXXX")"
print_plan > "$result_dir/plan.txt"
result_head="$(git rev-parse HEAD)"
result_branch="$(git branch --show-current)"
result_dirty="$(git status --porcelain --untracked-files=normal)"
result_started="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
result_states=()
result_codes=()
result_seconds=()
for index in "${!checks[@]}"; do
  result_states+=("未运行")
  result_codes+=("-")
  result_seconds+=("0")
done
overall_started="$SECONDS"
reused_count=0
current_index=-1
check_pid=""
blocked_domains=" "
overall_code=0

write_result_summary() {
  local index
  {
    echo "Mimi 分层验证结果（仅诊断，不用于跨轮复用）"
    echo "模式：${mode}；Branch：${result_branch}；HEAD：${result_head}"
    if [[ -n "$result_dirty" ]]; then
      echo "输入：包含未提交或未跟踪改动；HEAD 不代表全部受检输入。"
    else
      echo "输入：启动时工作区干净。"
    fi
    echo "开始：${result_started}；总耗时：$((SECONDS - overall_started))s；退出码：${overall_code}"
    echo "完整计划：${result_dir}/plan.txt"
    for index in "${!checks[@]}"; do
      echo "$((index + 1)). ${result_states[$index]} | ${result_seconds[$index]}s | exit=${result_codes[$index]} | ${check_reasons[$index]}"
      echo "   命令：${checks[$index]}"
      [[ ! -f "$result_dir/$((index + 1)).log" ]] || echo "   日志：${result_dir}/$((index + 1)).log"
    done
    echo "CI：此结果不代表 PR Gate 通过；核对最新受检提交和必需检查，保持 Verify 直至完成收尾。"
  } > "$result_dir/summary.txt"
}

finish_run() {
  local exit_code=$?
  # 收尾只写一次结果，避免第二次取消打断汇总文件。
  trap '' INT TERM
  trap - EXIT
  overall_code="$exit_code"
  if [[ "$current_index" -ge 0 && "${result_states[$current_index]}" == "运行中" ]]; then
    result_states[$current_index]="未完成"
    result_codes[$current_index]="$exit_code"
    result_seconds[$current_index]="$((SECONDS - started))"
  fi
  write_result_summary
  rm -rf "$temporary_root"
  echo "结果汇总：${result_dir}/summary.txt"
}

cancel_run() {
  local exit_code="$1"
  local cancellation_guard
  trap '' INT TERM
  if [[ -n "$check_pid" ]]; then
    # 每项检查拥有独立进程组。只终止本轮检查及其子进程，让设备入口先释放租约。
    kill -TERM -- "-$check_pid" 2>/dev/null || true
    (trap - INT TERM; sleep 5; kill -KILL -- "-$check_pid" 2>/dev/null || true) &
    cancellation_guard=$!
    wait "$check_pid" 2>/dev/null || true
    if kill -0 -- "-$check_pid" 2>/dev/null; then
      wait "$cancellation_guard" 2>/dev/null || true
    else
      kill -TERM -- "-$cancellation_guard" 2>/dev/null || true
      wait "$cancellation_guard" 2>/dev/null || true
    fi
  fi
  if [[ "$current_index" -ge 0 && "${result_states[$current_index]}" == "运行中" ]]; then
    result_states[$current_index]="取消"
    result_codes[$current_index]="$exit_code"
    result_seconds[$current_index]="$((SECONDS - started))"
  fi
  echo "分层验证已取消；剩余检查未运行。"
  exit "$exit_code"
}

trap finish_run EXIT
trap 'cancel_run 130' INT
trap 'cancel_run 143' TERM
# 非交互 Bash 也为每项后台命令建立独立进程组，使取消不波及其他 Worktree。
set -m
echo "Mimi 分层验证：${mode}，${#checks[@]} 项；完整计划：${result_dir}/plan.txt"
for index in "${!checks[@]}"; do
  if [[ "$index" -ge "$preflight_count" ]] && \
     [[ "$blocked_domains" == *" all "* || "$blocked_domains" == *" ${check_domains[$index]} "* ]]; then
    result_states[$index]="阻塞（前置检查失败）"
    echo "<== [$((index + 1))/${#checks[@]}] ${result_states[$index]}：${check_reasons[$index]}"
    continue
  fi
  current_index="$index"
  started="$SECONDS"
  echo "==> [$((index + 1))/${#checks[@]}] ${check_reasons[$index]}"
  result_states[$index]="运行中"
  bash -c "${checks[$index]}" > "$result_dir/$((index + 1)).log" 2>&1 &
  check_pid=$!
  if wait "$check_pid"; then
    check_code=0
  else
    check_code=$?
  fi
  check_pid=""
  result_codes[$index]="$check_code"
  result_seconds[$index]="$((SECONDS - started))"
  reused_evidence=""
  case "$check_code" in
    0)
      result_states[$index]="通过"
      # 只有 iOS quick 编译项会复用证据；状态和控制台都写明复用了哪一项，避免误读为本轮已编译。
      if [[ "${checks[$index]}" == "$ios_quick_check_command" ]]; then
        reused_evidence="$(grep -m 1 '^==> 复用构建证据：' "$result_dir/$((index + 1)).log" || true)"
      fi
      if [[ -n "$reused_evidence" ]]; then
        result_states[$index]="通过（复用构建证据）"
        reused_count=$((reused_count + 1))
      fi
      ;;
    75) result_states[$index]="阻塞" ;;
    124) result_states[$index]="超时" ;;
    130|143) result_states[$index]="取消" ;;
    *) result_states[$index]="失败" ;;
  esac
  echo "<== ${result_states[$index]}，用时 ${result_seconds[$index]}s，退出码 ${check_code}"
  [[ -z "$reused_evidence" ]] || echo "    ${reused_evidence#==> }"
  if [[ "$check_code" -ne 0 ]]; then
    # 75 仅表示暂时阻塞；其他检查真正失败时，不能让最早的设备占用掩盖失败。
    if [[ "$overall_code" -eq 0 || ( "$overall_code" -eq 75 && "$check_code" -ne 75 ) ]]; then
      overall_code="$check_code"
    fi
    if [[ "$index" -lt "$preflight_count" && -n "${check_domains[$index]}" ]]; then
      blocked_domains+="${check_domains[$index]} "
    fi
    echo "日志：${result_dir}/$((index + 1)).log（末尾最多 40 行、8 KiB）"
    tail -n 40 "$result_dir/$((index + 1)).log" | tail -c 8192
    if [[ "$check_code" -eq 130 || "$check_code" -eq 143 ]]; then
      overall_code="$check_code"
      break
    fi
  fi
done

if [[ "$overall_code" -eq 0 ]]; then
  reused_note=""
  [[ "$reused_count" -eq 0 ]] || reused_note="（其中 ${reused_count} 项复用构建证据，未重新编译）"
  echo "分层验证通过：${#checks[@]} 项${reused_note}，总用时 $((SECONDS - overall_started))s。"
else
  echo "分层验证未通过：存在失败、阻塞、超时或取消；仅重跑受影响检查，不把剩余项记为通过。"
fi
exit "$overall_code"
