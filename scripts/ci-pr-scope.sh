#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

usage() {
  cat <<'EOF'
用法：
  bash ./scripts/ci-pr-scope.sh --base <sha> --head <sha> [--github-output <path>] [--summary <path>]
  bash ./scripts/ci-pr-scope.sh --paths-file <NUL-separated-paths> [--github-output <path>] [--summary <path>]
  bash ./scripts/ci-pr-scope.sh --all [--github-output <path>] [--summary <path>]
EOF
}

fail() {
  echo "PR Gate 路径分类失败：$1" >&2
  exit 1
}

base_sha=""
head_sha=""
paths_file=""
github_output=""
summary_file=""
run_all=0

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --base)
      [[ "$#" -ge 2 ]] || fail "--base 缺少 SHA。"
      base_sha="$2"
      shift 2
      ;;
    --head)
      [[ "$#" -ge 2 ]] || fail "--head 缺少 SHA。"
      head_sha="$2"
      shift 2
      ;;
    --paths-file)
      [[ "$#" -ge 2 ]] || fail "--paths-file 缺少路径。"
      paths_file="$2"
      shift 2
      ;;
    --github-output)
      [[ "$#" -ge 2 ]] || fail "--github-output 缺少路径。"
      github_output="$2"
      shift 2
      ;;
    --summary)
      [[ "$#" -ge 2 ]] || fail "--summary 缺少路径。"
      summary_file="$2"
      shift 2
      ;;
    --all)
      run_all=1
      shift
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

mode_count=0
[[ "$run_all" -eq 1 ]] && mode_count=$((mode_count + 1))
[[ -n "$paths_file" ]] && mode_count=$((mode_count + 1))
if [[ -n "$base_sha" || -n "$head_sha" ]]; then
  [[ -n "$base_sha" && -n "$head_sha" ]] || fail "--base 与 --head 必须同时提供。"
  mode_count=$((mode_count + 1))
fi
[[ "$mode_count" -eq 1 ]] || fail "必须且只能选择 --all、--paths-file 或 --base/--head。"

# Only a literal push filter may be removed from the comparison. A path list,
# new workflow, changed job, permission or reusable input keeps the lane enabled.
only_push_filter_changed() {
  [[ -n "$base_sha" ]] || return 1
  python3 -I -B - "$base_sha" "$head_sha" "$1" <<'PY'
import re
import subprocess
import sys

def git(*args):
    return subprocess.check_output(["git", *args], stderr=subprocess.DEVNULL)

base, head, path = sys.argv[1:]
try:
    start = git("merge-base", base, head).decode().strip()
    old, new = (git("show", f"{ref}:{path}") for ref in (start, head))
except subprocess.CalledProcessError:
    sys.exit(1)
def without_push(data):
    trigger = re.search(rb"(?m)^on:\n(?:  [^\n]*\n)+", data)
    if not trigger:
        return data
    block = re.sub(rb"(?m)^  push:\n    branches:\n      - main\n(?:    paths:\n(?:      - [^\n]+\n)+)?",
                   b"", trigger.group(), count=1)
    return data[:trigger.start()] + block + data[trigger.end():]

sys.exit(0 if old != new and without_push(old) == without_push(new) else 1)
PY
}

temporary_paths=""
if [[ "$run_all" -eq 1 ]]; then
  go_scope=true
  darwin_go_scope=true
  ios_scope=true
  ios_full_scope=true
  tailcat_scope=true
  tailcat_integration_scope=true
  rust_scope=true
  macos_scope=true
  windows_scope=true
  docs_scope=true
  path_count="all"
else
  if [[ -n "$paths_file" ]]; then
    [[ -f "$paths_file" ]] || fail "路径文件不存在：$paths_file"
    resolved_paths_file="$paths_file"
  else
    git cat-file -e "${base_sha}^{commit}" 2>/dev/null \
      || fail "base commit 不存在：$base_sha"
    git cat-file -e "${head_sha}^{commit}" 2>/dev/null \
      || fail "head commit 不存在：$head_sha"
    temporary_paths="$(mktemp "${TMPDIR:-/tmp}/mimi-pr-gate-paths.XXXXXX")"
    trap 'rm -f "$temporary_paths"' EXIT
    # 禁用 rename detection，让跨目录移动同时按旧路径删除和新路径新增分类。
    git diff --name-only -z --no-renames "${base_sha}...${head_sha}" > "$temporary_paths"
    resolved_paths_file="$temporary_paths"
  fi

  go_scope=false
  darwin_go_scope=false
  ios_scope=false
  ios_full_scope=false
  tailcat_scope=false
  tailcat_integration_scope=false
  rust_scope=false
  macos_scope=false
  windows_scope=false
  docs_scope=false
  path_count=0

  while IFS= read -r -d '' changed_path; do
    [[ -n "$changed_path" ]] || continue
    path_count=$((path_count + 1))

    if [[ "$changed_path" == internal/httpapi/testdata/codex-protocol/README.md ]]; then
      docs_scope=true
      continue
    fi

    # 全量与普通 iOS 共用前置和 UI 检查。先于通用工作流规则，避免漏检或误触发其他栈。
    case "$changed_path" in
      .github/workflows/ios-full-tests.yml|.github/actions/setup-ios-simulator/*|scripts/ci-ios-cache-keys.sh)
        ios_scope=true
        ios_full_scope=true
        tailcat_integration_scope=true
        continue ;;
      scripts/test-ios-full-suite.sh|scripts/ios-test-inventory.py|config/ios-tests/*|\
      ios/MimiRemote/Tests/MimiRemoteTests/__Snapshots__/*)
        ios_scope=true
        ios_full_scope=true
        continue ;;
      .github/workflows/tailcat-desktop.yml|scripts/test-linux-tailcat-package.sh|scripts/testdata/linux-tailcat/*)
        tailcat_scope=true
        tailcat_integration_scope=true
        continue ;;
      .goreleaser.yml)
        tailcat_scope=true
        tailcat_integration_scope=true
        ;;
      scripts/development-cache-path.sh|scripts/development-cache-lock.sh|scripts/test-development-cache.sh|scripts/test-macos-local-cache.sh)
        macos_scope=true ;;
    esac

    # 仓库安全门始终执行 Gate、自检和路径用例。每个路径独立分类，
    # 同时改动产品源码时继续叠加对应的编译和测试。
    case "$changed_path" in
      .github/workflows/pr-gate.yml|.github/workflows/main-ci.yml|.github/workflows/pr-metadata.yml|\
      .github/workflows/apple-route.yml|.github/workflows/codex-protocol.yml|.github/workflows/public-repo-safety.yml|\
      scripts/ci-pr-scope.sh|scripts/check-pr-gate.sh|scripts/check-critical-regressions.sh|\
      scripts/ci-main.py|scripts/test-ci-main.py|scripts/test-ci-apple-*.py|scripts/ci-apple-hook.py|\
      scripts/ci-apple-controller.py|scripts/ci-apple-proof.py|scripts/ci-apple-publish.py|scripts/ci-apple-trial.py|scripts/ci-apple-worker.py|scripts/ci-apple-submit.py|scripts/ci-apple-daily-full.py)
        continue ;;
      scripts/ci-apple-go.sh|scripts/ci-apple-go-format.sh) go_scope=true; continue ;;
      .github/workflows/go-ci.yml) only_push_filter_changed "$changed_path" || go_scope=true; continue ;;
      .github/workflows/darwin-go.yml) darwin_go_scope=true; continue ;;
      .github/workflows/ios-ci.yml) only_push_filter_changed "$changed_path" || { ios_scope=true; tailcat_integration_scope=true; }; continue ;;
      .github/workflows/macos-ci.yml) only_push_filter_changed "$changed_path" || macos_scope=true; continue ;;
      .github/workflows/windows-ci.yml) only_push_filter_changed "$changed_path" || windows_scope=true; continue ;;
      .github/workflows/claude-bridge-ci.yml) only_push_filter_changed "$changed_path" || rust_scope=true; continue ;;
      .github/workflows/docs-ci.yml) only_push_filter_changed "$changed_path" || docs_scope=true; continue ;;
      .github/workflows/nightly.yml)
        ios_scope=true
        tailcat_integration_scope=true
        continue ;;
      .github/workflows/release.yml)
        tailcat_scope=true
        tailcat_integration_scope=true
        go_scope=true
        rust_scope=true
        macos_scope=true
        windows_scope=true
        continue ;;
      .github/workflows/*|.github/actions/*|scripts/ci-apple-*.py)
        tailcat_scope=true
        tailcat_integration_scope=true
        go_scope=true
        darwin_go_scope=true
        ios_scope=true
        rust_scope=true
        macos_scope=true
        windows_scope=true
        docs_scope=true
        continue
        ;;
    esac

    # 与 Darwin 无关的平台文件仍由各自的 Go runner 验证。共享文件及
    # 显式 build tag 由 macOS 上的 go list 选择实际可构建的后端包。
    case "$changed_path" in
      cmd/testdata/*|cmd/*/testdata/*|internal/testdata/*|internal/*/testdata/*)
        # 测试数据由所属包读取，文件后缀不决定运行平台。
        go_scope=true
        darwin_go_scope=true
        ;;
      contracts/file-references/detector-cases.json|\
      contracts/mimi-protocol/fixtures/version-current.json|\
      contracts/mimi-protocol/fixtures/client-matrix.json|\
      contracts/mimi-protocol/fixtures/critical-journey.json|\
      contracts/harness-native/fixtures/stream/mux-carrier.json|\
      contracts/host-cli/*.json|contracts/host-cli/*.ndjson|\
      scripts/testdata/all-runtimes-phase0/accepted/*.json|\
      scripts/testdata/all-runtimes-phase0/malformed/*.json|\
      scripts/history-sync-regression.sh)
        # 包外输入由 Darwin Go 测试直接读取，选包规则见 test-darwin-go.py。
        darwin_go_scope=true
        ;;
      *_windows.go|*_windows_test.go|*_linux.go|*_linux_test.go) ;;
      cmd/*.go|internal/*.go|go.mod|go.sum|scripts/test-darwin-go.py)
        darwin_go_scope=true
        ;;
    esac

    # 公开说明和 App Store 文案只需要轻量静态门禁；产品源码、契约与发布
    # 脚本继续由下方语言 scope 覆盖，不能借文档路径绕过完整回归。
    case "$changed_path" in
      README.md|README.zh-CN.md|CONTRIBUTING.md|AGENTS.md|.agents/skills/*.md|.agents/skills/**/*.md|config.example.json|web/*|docs/*|docs/**/*|\
      artifacts/designs/*.png|artifacts/social-preview/*.png|output/imagegen/*.png|\
      scripts/check-docs-static.sh|scripts/check-agent-rules.sh|scripts/test-check-agent-rules.sh)
        docs_scope=true
        continue
        ;;
    esac

    # Tailcat 是移动端和桌面端共用的独立模块，根模块的 go test 不覆盖它。
    case "$changed_path" in
      experiments/tailcat/*)
        ios_scope=true
        tailcat_scope=true
        tailcat_integration_scope=true
        continue ;;
      scripts/build-tailcat-mobile.sh|scripts/test-tailcat-mobile-build.sh|\
      scripts/ios-tailcat-cache-key.sh|scripts/ios-build-evidence.sh|scripts/ios-dev.sh|\
      scripts/ios_testflight_ci.sh|scripts/ios_testflight_nightly.py|\
      scripts/testdata/tailcat-mobile/*|scripts/testdata/tailcat-mobile/**/*)
        tailcat_integration_scope=true
        ;;
    esac

    case "$changed_path" in
      *.go|go.mod|go.sum|.goreleaser.yml|SKILL.md|packaging/*|packaging/**/*|contracts/mimi-protocol/*|contracts/mimi-protocol/**/*|contracts/harness-native/*|contracts/harness-native/**/*|contracts/file-references/*|contracts/file-references/**/*)
        go_scope=true
        ;;
      scripts/test-conversation-regressions.sh|scripts/test-conversation-results.py|scripts/check-nightly-release.sh|scripts/generate-nightly-what-to-test.rb|scripts/check-packaging.sh|scripts/check-mimi-protocol-contract.sh|scripts/check-harness-native-contract.sh|scripts/check-macos-*|scripts/check-release-*|scripts/build-macos-installer.sh|scripts/test-macos-installer-signing.sh|scripts/macos-installer-publish.py|scripts/macos-installer-signing.sh|scripts/build-windows-installer.ps1|scripts/check-windows-installer.ps1|scripts/test-windows-install.ps1|scripts/install-linux*.sh|scripts/test-install-linux*.sh|scripts/package-skill.sh|scripts/sign-agentd-dev-macos.sh|scripts/restart-agentd-dev-macos.sh|scripts/restart-agentd-dev-handoff-macos.sh|scripts/verify-release.sh)
        go_scope=true
        ;;
    esac

    case "$changed_path" in
      ios/MimiRemote/*|ios/MimiRemote/**/*|.xcodebuildmcp/*|.xcodebuildmcp/**/*|contracts/mimi-protocol/*|contracts/mimi-protocol/**/*|internal/protocolcontract/*|internal/protocolcontract/**/*|contracts/harness-native/*|contracts/harness-native/**/*|contracts/file-references/*|contracts/file-references/**/*)
        ios_scope=true
        ;;
      scripts/ios-dev.sh|scripts/build-tailcat-mobile.sh|scripts/ios-tailcat-cache-key.sh|scripts/ios-device-lease.sh|scripts/ios-build-evidence.sh|scripts/ios-device-gui-handoff-macos.sh|scripts/test-ios-device-management.sh|scripts/test-ios-build-evidence.sh|scripts/test-tailcat-mobile-build.sh|scripts/test-ios-device-gui-handoff-macos.sh|scripts/testdata/ios-device-management/*|scripts/testdata/ios-device-management/**/*|scripts/testdata/tailcat-mobile/*|scripts/testdata/tailcat-mobile/**/*|scripts/ios_testflight_ci.sh|scripts/ios_testflight_local.sh|scripts/ios_testflight_nightly.py|scripts/ios_asc_*|scripts/test-ios-asc-cli.sh|scripts/distribute_internal_build.rb|scripts/generate-nightly-what-to-test.rb|scripts/git-testflight-push|scripts/test-conversation-regressions.sh|scripts/test-conversation-results.py|scripts/check-nightly-release.sh|scripts/test-ios-localization-smoke.sh|scripts/test-check-ios-localization.sh|scripts/check-ios-*|scripts/check-app-store-metadata.sh|scripts/deploy-ipad.sh|config/release/ios-asc-cli.env|config/release/ios-testflight.local.env|scripts/test-ios-test-inventory.sh)
        ios_scope=true
        ;;
    esac

    case "$changed_path" in
      Cargo.toml|Cargo.lock|bridges/appserver-kit/*|bridges/appserver-kit/**/*|bridges/claude/*|bridges/claude/**/*|bridges/claude-sdk/*|bridges/claude-sdk/**/*|bridges/agy-acp/*|bridges/agy-acp/**/*|scripts/check-claude-sdk-adapter.sh|scripts/check-agy-acp-adapter.sh|scripts/test-claude-adapter-windows.ps1)
        rust_scope=true
        ;;
    esac

    case "$changed_path" in
      macos/MimiRemoteMac/*|macos/MimiRemoteMac/**/*|scripts/test-macos-app.sh|scripts/build-macos-installer.sh|scripts/check-macos-installer.sh|scripts/test-macos-installer-signing.sh|scripts/macos-installer-publish.py|scripts/macos-installer-signing.sh)
        macos_scope=true
        ;;
    esac

    # Windows 原生 App 与它的宿主检查：C#/XAML 工程、宿主 PE 门禁和
    # windows-ci 工作流都只由 Windows Gate 覆盖。
    case "$changed_path" in
      windows/*|windows/**/*|packaging/windows/*|scripts/build-windows-installer.ps1|scripts/publish-windows-client.ps1|scripts/copy-windows-client-notices.ps1|scripts/check-windows-*.ps1|scripts/test-windows-*.ps1)
        windows_scope=true
        ;;
    esac

    case "$changed_path" in
      contracts/host-cli/*)
        go_scope=true
        ios_scope=true
        macos_scope=true
        windows_scope=true
        ;;
    esac

    case "$changed_path" in
      scripts/check-packaging.sh|scripts/check-app-store-metadata.sh|scripts/check-nightly-release.sh|scripts/generate-nightly-what-to-test.rb)
        docs_scope=true
        ;;
    esac
  done < "$resolved_paths_file"
fi

output="$(
  printf 'go=%s\ndarwin_go=%s\nios=%s\nios_full=%s\ntailcat=%s\ntailcat_integration=%s\nrust=%s\nmacos=%s\nwindows=%s\ndocs=%s\n' \
    "$go_scope" \
    "$darwin_go_scope" \
    "$ios_scope" \
    "$ios_full_scope" \
    "$tailcat_scope" \
    "$tailcat_integration_scope" \
    "$rust_scope" \
    "$macos_scope" \
    "$windows_scope" \
    "$docs_scope"
)"
printf '%s\n' "$output"

if [[ -n "$github_output" ]]; then
  printf '%s\n' "$output" >> "$github_output"
fi

if [[ -n "$summary_file" ]]; then
  {
    echo "## PR Gate change scope"
    echo
    echo "- Changed paths: \`$path_count\`"
    echo "- Go and release: \`$go_scope\`"
    echo "- Darwin Go: \`$darwin_go_scope\`"
    echo "- iOS: \`$ios_scope\`"
    echo "- iOS Full: $ios_full_scope"
    echo "- Tailcat desktop: $tailcat_scope"
    echo "- Tailcat integration: $tailcat_integration_scope"
    echo "- Rust bridge: \`$rust_scope\`"
    echo "- Mac App: \`$macos_scope\`"
    echo "- Windows App: \`$windows_scope\`"
    echo "- Docs/static: \`$docs_scope\`"
    echo "- Codex protocol and repository safety: \`always\`"
  } >> "$summary_file"
fi
