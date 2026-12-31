#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

fail() {
  echo "PR Gate 自检失败：$1" >&2
  exit 1
}

for command_name in bash grep mktemp ruby; do
  command -v "$command_name" >/dev/null 2>&1 \
    || fail "缺少命令 ${command_name}。"
done

for script_path in \
  scripts/ci-pr-scope.sh \
  scripts/ci-ios-cache-keys.sh \
  scripts/ci-apple-go.sh \
  scripts/ci-apple-go-format.sh \
  scripts/check-docs-static.sh \
  scripts/check-agent-rules.sh \
  scripts/test-check-agent-rules.sh \
  scripts/check-critical-regressions.sh \
  scripts/check-ios-test-selectors.sh \
  scripts/test-ios-test-inventory.sh \
  scripts/test-ios-full-suite.sh \
  scripts/check-nightly-release.sh \
  scripts/check-release-source.sh \
  scripts/check-public-repo-safety.sh \
  scripts/test-public-repo-safety.sh \
  scripts/check-pr-gate.sh \
  scripts/verify-change.sh \
  scripts/test-verify-change.sh \
  scripts/test-macos-app.sh \
  scripts/test-macos-installer-signing.sh \
  macos/MimiRemoteMac/Scripts/embed-agentd.sh; do
  bash -n -- "$script_path"
done

bash ./scripts/test-verify-change.sh
bash ./scripts/test-ios-test-inventory.sh
python3 ./scripts/test-conversation-results.py
for suite in scripts/test-ci-apple-*.py scripts/test-ci-main.py scripts/test-ci-queue.py; do
  python3 -B "$suite"
done
bash ./scripts/check-critical-regressions.sh
bash ./scripts/check-nightly-release.sh
bash ./scripts/check-release-source.sh --self-test
bash ./scripts/test-public-repo-safety.sh

test_root="$(mktemp -d "${TMPDIR:-/tmp}/mimi-pr-gate-check.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT

assert_scope() {
  local case_name="$1"
  local expected_go="$2"
  local expected_ios="$3"
  local expected_rust="$4"
  local expected_macos="$5"
  local expected_docs="$6"
  shift 6

  local paths_path="$test_root/${case_name}.paths"
  local output_path="$test_root/${case_name}.output"
  printf '%s\0' "$@" > "$paths_path"
  bash ./scripts/ci-pr-scope.sh --paths-file "$paths_path" > "$output_path"

  grep -Fqx "go=$expected_go" "$output_path" \
    || fail "${case_name} 的 Go 分类错误。"
  grep -Fqx "ios=$expected_ios" "$output_path" \
    || fail "${case_name} 的 iOS 分类错误。"
  grep -Fqx "rust=$expected_rust" "$output_path" \
    || fail "${case_name} 的 Rust 分类错误。"
  grep -Fqx "macos=$expected_macos" "$output_path" \
    || fail "${case_name} 的 Mac App 分类错误。"
  grep -Fqx "docs=$expected_docs" "$output_path" \
    || fail "${case_name} 的 Docs/static 分类错误。"
}

# 从 checkout 对应的 Git 对象生成缓存键。
GITHUB_OUTPUT="$test_root/cache-keys" bash ./scripts/ci-ios-cache-keys.sh
grep -Fxq "tailcat_source=$(git rev-parse HEAD:experiments/tailcat)-$(git rev-parse HEAD:scripts/build-tailcat-mobile.sh)" \
  "$test_root/cache-keys" || fail "Tailcat 缓存必须绑定模块树和构建器。"
grep -Fxq "spm=$(git rev-parse HEAD:ios/MimiRemote/MimiRemote.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved)" \
  "$test_root/cache-keys" || fail "SPM 缓存必须绑定 Package.resolved。"

assert_scope go_only true false false false false internal/httpapi/router.go
assert_scope darwin_only true false false false false internal/appserver/front_door_darwin.go
assert_scope go_testdata_only true false false false false internal/appserver/testdata/protocol_samples.jsonl
snapshot_readme=internal/httpapi/testdata/codex-protocol/README.md
assert_scope codex_snapshot_docs false false false false true "$snapshot_readme"
assert_scope agent_rules_docs false false false false true AGENTS.md scripts/check-agent-rules.sh scripts/test-check-agent-rules.sh
assert_scope agent_skills_docs false false false false true .agents/skills/verify/SKILL.md .agents/skills/verify/references/go-agentd.md
assert_scope agent_skills_non_md false false false false false .agents/skills/verify/scripts/helper.sh
assert_scope codex_snapshot_docs_with_go true false false false true \
  "$snapshot_readme" internal/doctor/file_access_test.go
assert_scope windows_go_only true false false false false internal/config/path_case_windows.go
assert_scope ios_only false true false false false ios/MimiRemote/Sources/App/MimiRemoteApp.swift
assert_scope rust_only false false true false false bridges/claude/crates/claude-bridge/src/main.rs
assert_scope claude_sdk_adapter false false true false false bridges/claude-sdk/src/main.ts
assert_scope macos_only false false false true false macos/MimiRemoteMac/Sources/App/MimiRemoteMacApp.swift
assert_scope macos_runner false false false true false scripts/test-macos-app.sh
assert_scope macos_installer_builder true false false true false scripts/build-macos-installer.sh
assert_scope macos_installer_checker true false false true false scripts/check-macos-installer.sh
assert_scope macos_installer_signing_test true false false true false scripts/test-macos-installer-signing.sh
assert_scope release true false false false false scripts/check-release-artifacts.sh
assert_scope release_source true false false false false scripts/check-release-source.sh
assert_scope windows_release true false false false false scripts/build-windows-installer.ps1
assert_scope host_cli_contract true true false true false contracts/host-cli/relay-cases.json
assert_scope host_cli_contract_ndjson true true false true false \
  contracts/host-cli/preflight-progress-slow-assistant.ndjson
assert_scope ios_release false true false false false scripts/ios_testflight_ci.sh
assert_scope ios_asc_pin false true false false false config/release/ios-asc-cli.env
assert_scope ios_asc_test false true false false false scripts/test-ios-asc-cli.sh
assert_scope mimi_contract true true false false false contracts/mimi-protocol/contract.json
assert_scope file_reference_cases true true false false false contracts/file-references/detector-cases.json
assert_scope mimi_version_fixture true true false false false contracts/mimi-protocol/fixtures/version-current.json
assert_scope mimi_matrix_fixture true true false false false contracts/mimi-protocol/fixtures/client-matrix.json
assert_scope mimi_journey_fixture true true false false false contracts/mimi-protocol/fixtures/critical-journey.json
assert_scope mux_carrier_fixture true true false false false contracts/harness-native/fixtures/stream/mux-carrier.json
assert_scope phase0_accepted_fixture false false false false false \
  scripts/testdata/all-runtimes-phase0/accepted/codex-recency-at-null.json
assert_scope phase0_malformed_fixture false false false false false \
  scripts/testdata/all-runtimes-phase0/malformed/missing-next-cursor-key.json
assert_scope history_sync_regression false false false false false scripts/history-sync-regression.sh
assert_scope mimi_contract_generator true true false false false internal/protocolcontract/cmd/generate/main.go
assert_scope mimi_contract_checker true false false false false scripts/check-mimi-protocol-contract.sh
assert_scope critical_runner true true false false false scripts/test-conversation-regressions.sh
assert_scope critical_result_policy true true false false false scripts/test-conversation-results.py
assert_scope critical_checker false false false false false scripts/check-critical-regressions.sh
assert_scope ios_test_inventory false true false false false scripts/ios-test-inventory.py
assert_scope ios_test_selector_checker false true false false false scripts/check-ios-test-selectors.sh
assert_scope ios_test_inventory_selftest false true false false false scripts/test-ios-test-inventory.sh
assert_scope ios_full_suite_runner false true false false false scripts/test-ios-full-suite.sh
assert_scope ios_nightly_classes false true false false false config/ios-tests/nightly-classes.txt
assert_scope ios_quarantine false true false false false config/ios-tests/quarantine.tsv
assert_scope nightly_checker true true false false true scripts/check-nightly-release.sh
assert_scope packaging_checker true false false false true scripts/check-packaging.sh
assert_scope app_store_checker false true false false true scripts/check-app-store-metadata.sh
assert_scope nightly_docs false false false false true docs/nightly-release.md
assert_scope app_store_docs false false false false true docs/app-store/en-US/description.txt
assert_scope docs_runner false false false false true scripts/check-docs-static.sh
assert_scope ios_device_lease false true false false false scripts/ios-device-lease.sh
assert_scope ios_device_gui_handoff false true false false false scripts/ios-device-gui-handoff-macos.sh
assert_scope ios_device_management false true false false false scripts/test-ios-device-management.sh
assert_scope ios_build_evidence false true false false false scripts/ios-build-evidence.sh
assert_scope ios_build_evidence_test false true false false false scripts/test-ios-build-evidence.sh
assert_scope ios_device_fixture false true false false false scripts/testdata/ios-device-management/simulators.json
assert_scope ios_localization_selftest false true false false false scripts/test-check-ios-localization.sh
assert_scope tailcat_source false true false false false experiments/tailcat/mobile/tailcatmobile/tailcatmobile.go
assert_scope tailcat_builder false true false false false scripts/build-tailcat-mobile.sh
assert_scope tailcat_fixture false true false false false scripts/testdata/tailcat-mobile/fake-go.sh
for page in web/privacy/index.html web/terms/index.html web/index.html web/sitemap.xml; do
  assert_scope website false false false false true "$page"
done
assert_scope cache_lock false false false true false scripts/development-cache-lock.sh
assert_scope snapshot false true false false false ios/MimiRemote/Tests/MimiRemoteTests/__Snapshots__/A/test.1.png
assert_scope full_workflow false true false false false .github/workflows/ios-full-tests.yml
assert_scope linux_fixture false false false false false scripts/testdata/linux-tailcat/packaged_test.go.in
assert_scope desktop_helper false true false false false experiments/tailcat/internal/privatefile/access_windows_test.go
assert_scope ios_cache false true false false false scripts/ci-ios-cache-keys.sh
assert_scope ios_setup false true false false false .github/actions/setup-ios-simulator/action.yml
assert_scope desktop_only false false false false false .github/workflows/tailcat-desktop.yml
assert_scope pairing false false false false false scripts/test-linux-tailcat-package.sh
for name in snapshot full_workflow ios_cache ios_setup ios_full_suite_runner ios_nightly_classes ios_quarantine ios_test_inventory; do
  grep -Fqx 'ios_full=true' "$test_root/$name.output" || fail "$name 未触发 iOS 全量。"
done
for name in ios_only website tailcat_source; do
  grep -Fqx 'ios_full=false' "$test_root/$name.output" || fail "$name 意外触发 iOS 全量。"
done
for name in tailcat_source desktop_helper linux_fixture desktop_only pairing; do
  grep -Fqx 'tailcat=true' "$test_root/$name.output" || fail "$name 未触发 Tailcat 桌面检查。"
done
grep -Fqx 'tailcat=false' "$test_root/ios_only.output" || fail "普通 iOS 改动不应触发桌面检查。"
assert_scope docs_only false false false false true CONTRIBUTING.md
assert_scope config_example false false false false true config.example.json
assert_scope source_size_only false false false false false scripts/check-source-size.sh
assert_scope ios_with_size false true false false false scripts/check-source-size.sh ios/MimiRemote/Sources/App/App.swift
assert_scope go_with_size true false false false false scripts/check-source-size.sh internal/httpapi/router.go
assert_scope studio_format true false false false false scripts/ci-apple-go-format.sh
assert_scope studio_linux_control true false false false false scripts/ci-apple-go.sh
assert_scope apple_control false false false false false scripts/ci-apple-proof.py
assert_scope apple_submit false false false false false scripts/ci-apple-submit.py scripts/ci-apple-daily-full.py scripts/ci-apple-hook.py
assert_scope apple_tests false false false false false scripts/test-ci-apple-trial.py
assert_scope workflow false false false false false .github/workflows/pr-gate.yml scripts/ci-pr-scope.sh
assert_scope main_control false false false false false .github/workflows/main-ci.yml scripts/ci-main.py
assert_scope go_workflow true false false false false .github/workflows/go-ci.yml
assert_scope mac_workflow false false false true false .github/workflows/macos-ci.yml
assert_scope ios_workflow false true false false false .github/workflows/ios-ci.yml
assert_scope rust_workflow false false true false false .github/workflows/claude-bridge-ci.yml
assert_scope docs_workflow false false false false true .github/workflows/docs-ci.yml
assert_scope darwin_workflow false false false false false .github/workflows/darwin-go.yml
assert_scope unknown_workflow true true true true true .github/workflows/new.yml
assert_scope shared_action true true true true true .github/actions/example/action.yml
assert_scope mixed_control true true false false false scripts/check-pr-gate.sh internal/httpapi/router.go ios/MimiRemote/project.yml
assert_scope docs_push false false false false true README.md README.zh-CN.md docs/example.md
assert_scope release_workflow true false true true false .github/workflows/release.yml
assert_scope go_workflow_only true false false false false .github/workflows/go-ci.yml
assert_scope ios_workflow_only false true false false false .github/workflows/ios-ci.yml

assert_tailcat_integration() {
  local expected="$1"
  shift
  local paths="$test_root/tailcat-integration.paths"
  printf '%s\0' "$@" > "$paths"
  local result
  result="$(bash ./scripts/ci-pr-scope.sh --paths-file "$paths")"
  printf '%s\n' "$result" | grep -Fqx "tailcat_integration=$expected" \
    || fail "Tailcat integration scope 分类错误：$*（$result）。"
}
assert_tailcat_integration false ios/MimiRemote/Sources/App/MimiRemoteApp.swift
assert_tailcat_integration false ios/MimiRemote/Tests/MimiRemoteTests/FooTests.swift
assert_tailcat_integration false ios/MimiRemote/Tests/MimiRemoteTests/__Snapshots__/A/test.png
assert_tailcat_integration false README.md docs/support.md
assert_tailcat_integration false internal/httpapi/router.go
assert_tailcat_integration false contracts/mimi-protocol/fixtures/version-current.json
assert_tailcat_integration true experiments/tailcat/mobile/tailcatmobile/tailcatmobile.go
assert_tailcat_integration true scripts/build-tailcat-mobile.sh
assert_tailcat_integration true scripts/test-tailcat-mobile-build.sh
assert_tailcat_integration true scripts/ios-tailcat-cache-key.sh
assert_tailcat_integration true scripts/ci-ios-cache-keys.sh
assert_tailcat_integration true scripts/ios-build-evidence.sh
assert_tailcat_integration true scripts/ios-dev.sh
assert_tailcat_integration true scripts/ios_testflight_ci.sh
assert_tailcat_integration true scripts/ios_testflight_nightly.py
assert_tailcat_integration true scripts/testdata/tailcat-mobile/fake-go.sh
assert_tailcat_integration true .github/actions/setup-ios-simulator/action.yml
assert_tailcat_integration true .github/workflows/ios-ci.yml
assert_tailcat_integration true .github/workflows/ios-full-tests.yml
assert_tailcat_integration true .github/workflows/tailcat-desktop.yml
assert_tailcat_integration true .github/workflows/release.yml
assert_tailcat_integration true .github/workflows/nightly.yml
assert_tailcat_integration true .github/workflows/new.yml
assert_tailcat_integration true .goreleaser.yml
assert_tailcat_integration true scripts/test-linux-tailcat-package.sh
assert_tailcat_integration true scripts/testdata/linux-tailcat/packaged_test.go.in
assert_tailcat_integration true ios/MimiRemote/Sources/App/MimiRemoteApp.swift scripts/build-tailcat-mobile.sh
for case_name in go_only darwin_only go_testdata_only codex_snapshot_docs_with_go \
  file_reference_cases mimi_version_fixture mimi_matrix_fixture mimi_journey_fixture \
  mux_carrier_fixture host_cli_contract host_cli_contract_ndjson phase0_accepted_fixture \
  phase0_malformed_fixture history_sync_regression darwin_workflow unknown_workflow shared_action mixed_control; do
  grep -Fqx 'darwin_go=true' "$test_root/${case_name}.output" || fail "$case_name 缺少 Darwin Go。"
done
for case_name in windows_go_only docs_only codex_snapshot_docs tailcat_source ios_only workflow apple_control \
  main_control apple_tests studio_linux_control go_workflow mac_workflow ios_workflow rust_workflow docs_workflow; do
  grep -Fqx 'darwin_go=false' "$test_root/${case_name}.output" || fail "$case_name 不需要 Darwin Go。"
done
assert_scope mixed true true true false true \
  cmd/agentd/main.go \
  ios/MimiRemote/project.yml \
  Cargo.lock \
  docs/support.md

assert_windows_scope() {
  local expected="$1"
  shift
  local paths="$test_root/windows.paths"
  printf '%s\0' "$@" > "$paths"
  local result
  result="$(bash ./scripts/ci-pr-scope.sh --paths-file "$paths")"
  printf '%s\n' "$result" | grep -Fqx "windows=$expected" || fail "Windows scope 分类错误：$*"
}
assert_windows_scope true windows/src/MimiRemote.AgentHost/Program.cs
assert_windows_scope true packaging/windows/register-service.ps1
assert_windows_scope true scripts/test-windows-agent-host.ps1
assert_windows_scope true scripts/build-windows-installer.ps1
assert_windows_scope true scripts/publish-windows-client.ps1
assert_windows_scope true scripts/copy-windows-client-notices.ps1
assert_windows_scope true contracts/host-cli/relay-cases.json
assert_windows_scope false internal/httpapi/router.go
assert_windows_scope true .github/workflows/windows-ci.yml
assert_windows_scope true .github/workflows/new.yml
assert_windows_scope false .github/workflows/go-ci.yml scripts/ci-apple-go.sh .github/workflows/pr-gate.yml

# 用固定的包清单验证选包逻辑，让门禁自检无需下载 Go 依赖。
mkdir "$test_root/bin"
cat > "$test_root/bin/go" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  'list -m') echo example.invalid/mimi ;;
  'list -f '*)
    if [[ "${GOOS:-}" == windows ]]; then
      cat <<'EOF'
example.invalid/mimi/cmd/agentd|example.invalid/mimi/internal/appserver example.invalid/mimi/internal/harnessclient example.invalid/mimi/internal/httpapi example.invalid/mimi/internal/tailscaleinfo|example.invalid/mimi/internal/config
example.invalid/mimi/cmd/mimi-remote-tray||
example.invalid/mimi/internal/appserver||
example.invalid/mimi/internal/config||
example.invalid/mimi/internal/doctor||
example.invalid/mimi/internal/harnessclient||
example.invalid/mimi/internal/httpapi||
example.invalid/mimi/internal/tailscaleinfo||
example.invalid/mimi/internal/windowslan||
example.invalid/mimi/internal/winjob||
EOF
    else
      cat <<'EOF'
example.invalid/mimi/cmd/agentd|example.invalid/mimi/internal/appserver example.invalid/mimi/internal/harnessclient example.invalid/mimi/internal/httpapi example.invalid/mimi/internal/tailscaleinfo|
example.invalid/mimi/cmd/mimi-remote-tray||
example.invalid/mimi/internal/appserver||
example.invalid/mimi/internal/doctor||
example.invalid/mimi/internal/harnessclient||
example.invalid/mimi/internal/httpapi||
example.invalid/mimi/internal/tailscaleinfo||
EOF
    fi
    ;;
  *) exit 1 ;;
esac
SH
chmod +x "$test_root/bin/go"

assert_darwin_plan() {
  local expected="$1"
  shift
  if [[ -n "$expected" ]]; then
    expected="go test -count=1 $expected"
  else
    expected='No affected packages build on macOS.'
  fi
  local result
  result="$(printf '%s\0' "$@" | PATH="$test_root/bin:$PATH" python3 scripts/test-darwin-go.py --plan)"
  [[ "$result" == "$expected" ]] || fail "Darwin Go 选包错误：$*（$result）。"
}

assert_darwin_plan 'example.invalid/mimi/internal/appserver' \
  internal/appserver/testdata/protocol_samples.jsonl
assert_darwin_plan 'example.invalid/mimi/internal/appserver example.invalid/mimi/internal/doctor' \
  internal/appserver/testdata/protocol_samples.jsonl internal/doctor/file_access_test.go
assert_darwin_plan 'example.invalid/mimi/cmd/agentd example.invalid/mimi/internal/httpapi' \
  cmd/agentd/preflight.go
assert_darwin_plan 'example.invalid/mimi/cmd/agentd example.invalid/mimi/internal/appserver example.invalid/mimi/internal/httpapi' \
  internal/appserver/front_door_darwin.go
assert_darwin_plan 'example.invalid/mimi/cmd/agentd' cmd/agentd/preflight_subprocess_test.go
assert_darwin_plan '' "$snapshot_readme"
assert_darwin_plan 'example.invalid/mimi/internal/doctor' "$snapshot_readme" internal/doctor/file_access_test.go
for fixture_path in \
  contracts/file-references/detector-cases.json \
  contracts/mimi-protocol/fixtures/version-current.json \
  contracts/mimi-protocol/fixtures/client-matrix.json \
  contracts/mimi-protocol/fixtures/critical-journey.json \
  scripts/testdata/all-runtimes-phase0/accepted/codex-recency-at-null.json \
  scripts/testdata/all-runtimes-phase0/malformed/missing-next-cursor-key.json; do
  assert_darwin_plan 'example.invalid/mimi/internal/httpapi' "$fixture_path"
done
assert_darwin_plan 'example.invalid/mimi/internal/harnessclient example.invalid/mimi/internal/httpapi' \
  contracts/harness-native/fixtures/stream/mux-carrier.json
for fixture_path in contracts/host-cli/relay-cases.json contracts/host-cli/preflight-progress-slow-assistant.ndjson; do
  assert_darwin_plan 'example.invalid/mimi/cmd/mimi-remote-tray example.invalid/mimi/internal/httpapi' "$fixture_path"
done
assert_darwin_plan 'example.invalid/mimi/internal/tailscaleinfo' scripts/history-sync-regression.sh
all_darwin_packages=(
  example.invalid/mimi/cmd/agentd
  example.invalid/mimi/cmd/mimi-remote-tray
  example.invalid/mimi/internal/appserver
  example.invalid/mimi/internal/doctor
  example.invalid/mimi/internal/harnessclient
  example.invalid/mimi/internal/httpapi
  example.invalid/mimi/internal/tailscaleinfo
)
for gate_path in .github/workflows/pr-gate.yml scripts/ci-pr-scope.sh \
  scripts/ci-apple-proof.py scripts/test-ci-apple-trial.py; do
  assert_darwin_plan "${all_darwin_packages[*]}" "$gate_path"
done

assert_windows_plan() {
  local expected="$1"
  shift
  if [[ "$expected" == full ]]; then
    expected='go test ./... -count=1'
  elif [[ -n "$expected" ]]; then
    expected="go test -count=1 $expected"
  else
    expected='No affected packages build on Windows.'
  fi
  local result
  result="$(printf '%s\0' "$@" | PATH="$test_root/bin:$PATH" python3 scripts/test-windows-go.py --plan)"
  [[ "$result" == "$expected" ]] || fail "Windows Go 选包错误：$*（$result）。"
}

assert_windows_plan 'example.invalid/mimi/internal/appserver' \
  internal/appserver/testdata/protocol_samples.jsonl
assert_windows_plan 'example.invalid/mimi/internal/appserver example.invalid/mimi/internal/doctor' \
  internal/appserver/testdata/protocol_samples.jsonl internal/doctor/file_access_test.go
assert_windows_plan 'example.invalid/mimi/cmd/agentd example.invalid/mimi/internal/httpapi' \
  cmd/agentd/preflight.go
assert_windows_plan 'example.invalid/mimi/cmd/agentd example.invalid/mimi/internal/appserver example.invalid/mimi/internal/httpapi' \
  internal/appserver/front_door_windows.go
assert_windows_plan 'example.invalid/mimi/cmd/mimi-remote-tray' \
  cmd/mimi-remote-tray/tailcat_windows.go
assert_windows_plan 'example.invalid/mimi/internal/windowslan' \
  internal/windowslan/peer_windows.go
assert_windows_plan 'example.invalid/mimi/internal/winjob' \
  internal/winjob/job_windows.go
assert_windows_plan 'example.invalid/mimi/internal/httpapi' \
  internal/httpapi/runtime_status_preflight_contract_test.go
assert_windows_plan 'example.invalid/mimi/internal/httpapi' \
  internal/httpapi/testdata/faketailcat/main.go
assert_windows_plan '' internal/httpapi/testdata/codex-protocol/README.md
for path in \
  cmd/mimi-remote-tray/terminal_render_linux.go \
  cmd/mimi-remote-tray/locale_linux_test.go \
  internal/appserver/front_door_darwin.go \
  cmd/agentd/codex_front_darwin_test.go \
  cmd/agentd/serve_signals_unix.go \
  packaging/windows/mimi-remote.ico \
  scripts/generate-app-icons.sh \
  ios/MimiRemote/Sources/App/MimiRemoteApp.swift \
  docs/support.md \
  windows/src/MimiRemote.AgentHost/Program.cs; do
  assert_windows_plan '' "$path"
done
for fixture_path in \
  contracts/file-references/detector-cases.json \
  contracts/mimi-protocol/fixtures/version-current.json \
  contracts/mimi-protocol/fixtures/client-matrix.json \
  contracts/mimi-protocol/fixtures/critical-journey.json \
  contracts/mimi-protocol/fixtures/file-upload-preview.json \
  scripts/testdata/all-runtimes-phase0/accepted/codex-recency-at-null.json \
  scripts/testdata/all-runtimes-phase0/malformed/missing-next-cursor-key.json; do
  assert_windows_plan 'example.invalid/mimi/internal/httpapi' "$fixture_path"
done
assert_windows_plan 'example.invalid/mimi/internal/harnessclient example.invalid/mimi/internal/httpapi' \
  contracts/harness-native/fixtures/stream/mux-carrier.json
for fixture_path in contracts/host-cli/relay-cases.json \
  contracts/host-cli/preflight-progress-slow-assistant.ndjson; do
  assert_windows_plan 'example.invalid/mimi/cmd/mimi-remote-tray example.invalid/mimi/internal/httpapi' "$fixture_path"
done
assert_windows_plan 'example.invalid/mimi/internal/tailscaleinfo' scripts/history-sync-regression.sh
for full_path in go.mod go.sum .github/workflows/go-ci.yml \
  .github/actions/setup-ios-simulator/action.yml scripts/ci-pr-scope.sh \
  scripts/check-pr-gate.sh scripts/test-darwin-go.py scripts/test-windows-go.py \
  scripts/ci-apple-trial.py scripts/unknown-helper.sh assets/example.bin; do
  assert_windows_plan full "$full_path"
done
assert_windows_plan full go.mod internal/httpapi/router_test.go
all_windows_plan="$(PATH="$test_root/bin:$PATH" python3 scripts/test-windows-go.py --plan --all)"
[[ "$all_windows_plan" == 'go test ./... -count=1' ]] \
  || fail "Windows Go --all 必须回退全量（$all_windows_plan）。"

ruby <<'RUBY'
require "open3"
require "tmpdir"
require "yaml"

class SelfCheckError < StandardError; end

def check_fail(message)
  raise SelfCheckError, message
end

def deep_copy(object)
  Marshal.load(Marshal.dump(object))
end

def assert_rejected(label, expected_pattern = nil)
  begin
    yield
  rescue SelfCheckError => error
    if expected_pattern && !error.message.match?(expected_pattern)
      check_fail("自检变异用例失败原因不匹配（#{label}）：实际为 #{error.message}")
    end
    return
  end
  check_fail("自检变异用例未按预期拦截：#{label}。")
end

def assert_no_if_or_continue_on_error(node, label, allow_if: nil)
  if allow_if.nil?
    if node.key?("if")
      check_fail("#{label} 必须始终执行，不得配置 if 条件。")
    end
  else
    unless node["if"].is_a?(String) && node["if"].strip == allow_if
      check_fail("#{label} 的 if 条件必须为 #{allow_if.inspect}。")
    end
  end

  if node.key?("continue-on-error")
    check_fail("#{label} 不得配置 continue-on-error。")
  end
end

EXPECTED_SAFETY_WITH_PATTERNS = {
  "mode" => /\A\$\{\{\s*github\.event_name\s*==\s*'pull_request'\s*&&\s*'pull-request'\s*\|\|\s*'full-history'\s*\}\}\z/,
  "base_sha" => /\A\$\{\{\s*github\.event_name\s*==\s*'pull_request'\s*&&\s*github\.event\.pull_request\.base\.sha\s*\|\|\s*''\s*\}\}\z/,
  "head_sha" => /\A\$\{\{\s*github\.event_name\s*==\s*'pull_request'\s*&&\s*github\.event\.pull_request\.head\.sha\s*\|\|\s*''\s*\}\}\z/,
}.freeze

def validate_repository_safety_call(repository_safety_call)
  unless repository_safety_call.is_a?(Hash) &&
         repository_safety_call["uses"] == "./.github/workflows/public-repo-safety.yml"
    check_fail("repository-safety 必须调用 ./.github/workflows/public-repo-safety.yml。")
  end
  assert_no_if_or_continue_on_error(repository_safety_call, "Repository safety")

  safety_with = repository_safety_call["with"]
  unless safety_with.is_a?(Hash) && safety_with.keys.sort == EXPECTED_SAFETY_WITH_PATTERNS.keys.sort
    check_fail("Repository safety 必须显式且仅配置 mode、base_sha 和 head_sha。")
  end

  EXPECTED_SAFETY_WITH_PATTERNS.each do |field, pattern|
    raw = safety_with[field]
    unless raw.is_a?(String) && raw.strip.match?(pattern)
      check_fail("Repository safety 的 #{field} 表达式不符合事件分流与 fail-closed 契约：#{raw.inspect}")
    end
  end
end

def load_workflow(path)
  YAML.safe_load(File.read(path), aliases: true)
rescue Psych::SyntaxError => error
  check_fail("#{path} YAML 无法解析：#{error.message}")
end

def triggers(workflow, path)
  value = workflow["on"] || workflow[true]
  check_fail("#{path} 缺少 on。") unless value.is_a?(Hash)
  value
end

def find_unique_step(steps, name, missing_message)
  matches = Array(steps).select { |step| step.is_a?(Hash) && step["name"] == name }
  check_fail(missing_message) if matches.empty?
  check_fail("公开仓库安全门存在重复步骤：#{name}。") if matches.length > 1
  matches.first
end

def assert_safety_mode_step(step, label, require_plan: false)
  unless step.is_a?(Hash) && step["run"].is_a?(String)
    check_fail("公开仓库安全门缺少 #{label} 步骤。")
  end
  assert_no_if_or_continue_on_error(step, "公开仓库安全门 #{label} 步骤")
  unless step["shell"] == "bash"
    check_fail("公开仓库安全门 #{label} 步骤必须显式使用 shell: bash。")
  end
  env = step["env"]
  unless env.is_a?(Hash) &&
         env["SAFETY_MODE"].to_s.strip == "${{ inputs.mode || 'full-history' }}" &&
         env["BASE_SHA"].to_s.strip == "${{ inputs.base_sha }}" &&
         env["HEAD_SHA"].to_s.strip == "${{ inputs.head_sha }}"
    check_fail("公开仓库安全门 #{label} 未正确透传 mode/base_sha/head_sha。")
  end
  run_script = step["run"]
  unless run_script.match?(/^\s*case\s+"\$SAFETY_MODE"\s+in\s*$/)
    check_fail("公开仓库安全门 #{label} 必须按 SAFETY_MODE 分派模式。")
  end
  if run_script.match?(/(?:\|\|\s*(?:true\b|:(?:\s|\z|;))|\bset\s+\+e\b|\bexit\s+0\b)/)
    check_fail("公开仓库安全门 #{label} 不得吞掉失败退出码。")
  end
  pr_branch = run_script[/^\s*pull-request\)(.*?)^\s*;;/m, 1]
  full_branch = run_script[/^\s*full-history\)(.*?)^\s*;;/m, 1]
  default_branch = run_script[/^\s*\*\)(.*?)^\s*;;/m, 1]
  unless pr_branch &&
         pr_branch.include?("bash ./scripts/check-public-repo-safety.sh") &&
         pr_branch.include?("--pull-request") &&
         pr_branch.include?('--base "$BASE_SHA"') &&
         pr_branch.include?('--head "$HEAD_SHA"')
    check_fail("公开仓库安全门 #{label} 的 pull-request 分支必须调用安全脚本并传入 --base 与 --head。")
  end
  unless full_branch &&
         full_branch.include?("bash ./scripts/check-public-repo-safety.sh") &&
         full_branch.include?("--full-history")
    check_fail("公开仓库安全门 #{label} 缺少 full-history 分支。")
  end
  if full_branch.match?(/--base|--head|BASE_SHA|HEAD_SHA/)
    check_fail("公开仓库安全门 #{label} 的 full-history 分支不得依赖 PR SHA。")
  end
  if require_plan
    unless pr_branch.include?("--plan") && pr_branch.include?("--github-output") &&
           full_branch.include?("--plan") && full_branch.include?("--github-output")
      check_fail("公开仓库安全门 #{label} 的两个分支都必须支持 --plan 与 --github-output。")
    end
  else
    if pr_branch.include?("--plan") || full_branch.include?("--plan")
      check_fail("公开仓库安全门 #{label} 不得使用 --plan 跳过实际扫描。")
    end
  end
  unless default_branch && default_branch.include?("exit 1")
    check_fail("公开仓库安全门 #{label} 遇到未知模式时必须 fail-closed。")
  end
end

def validate_safety_workflow(safety_workflow, safety_path)
  safety_triggers = triggers(safety_workflow, safety_path)
  safety_inputs = safety_triggers.dig("workflow_call", "inputs")
  unless safety_inputs.is_a?(Hash) &&
         safety_inputs.dig("mode", "default") == "full-history" &&
         safety_inputs.dig("base_sha", "default") == "" &&
         safety_inputs.dig("head_sha", "default") == ""
    check_fail("公开仓库安全门的 reusable inputs 必须默认 fail closed 到完整历史。")
  end
  safety_jobs = safety_workflow["jobs"]
  unless safety_jobs.is_a?(Hash) && safety_jobs["verify"].is_a?(Hash)
    check_fail("公开仓库安全门缺少 verify job。")
  end
  safety_job = safety_jobs["verify"]
  assert_no_if_or_continue_on_error(safety_job, "公开仓库安全门 verify job")
  unless safety_job["runs-on"] == "ubuntu-latest" && safety_job["timeout-minutes"] == 5
    check_fail("公开仓库安全门必须使用 Ubuntu runner 和 5 分钟超时。")
  end
  safety_steps = safety_job["steps"]
  unless safety_steps.is_a?(Array)
    check_fail("公开仓库安全门 verify job 缺少 steps。")
  end

  safety_checkout = find_unique_step(
    safety_steps,
    "Checkout",
    "公开仓库安全门缺少 Checkout 步骤。"
  )
  assert_no_if_or_continue_on_error(safety_checkout, "公开仓库安全门 Checkout 步骤")
  unless safety_checkout.dig("with", "fetch-depth") == 0
    check_fail("公开仓库安全门必须保留完整 checkout，才能扫描 PR 中间提交。")
  end

  safety_plan = find_unique_step(
    safety_steps,
    "Plan repository safety checks",
    "公开仓库安全门缺少 fail-closed 的 PR 范围规划。"
  )
  unless safety_plan["id"] == "safety"
    check_fail("公开仓库安全门缺少 fail-closed 的 PR 范围规划。")
  end
  assert_safety_mode_step(safety_plan, "Plan repository safety checks", require_plan: true)

  safety_go = find_unique_step(
    safety_steps,
    "Setup Go",
    "Setup Go 必须只在第三方许可检查需要时运行。"
  )
  assert_no_if_or_continue_on_error(
    safety_go,
    "公开仓库安全门 Setup Go 步骤",
    allow_if: "steps.safety.outputs.third_party == 'true'"
  )

  safety_install = find_unique_step(
    safety_steps,
    "Install repository safety tools",
    "公开仓库安全工具安装必须优先复用 runner 已有 ripgrep。"
  )
  assert_no_if_or_continue_on_error(safety_install, "公开仓库安全门 Install repository safety tools 步骤")
  unless safety_install["run"].is_a?(String) && safety_install["run"].include?("command -v rg")
    check_fail("公开仓库安全工具安装必须优先复用 runner 已有 ripgrep。")
  end
  safety_install_run = safety_install.fetch("run")
  safety_install_lines = safety_install_run.lines.map do |line|
    line.strip.sub(/ \\\z/, "")
  end
  required_install_lines = [
    'if command -v rg >/dev/null 2>&1; then',
    'rg --version',
    'if [[ "${RUNNER_ARCH:-}" != "X64" ]]; then',
    'ripgrep_asset="ripgrep-15.2.0-x86_64-unknown-linux-musl.tar.gz"',
    'ripgrep_url="https://github.com/BurntSushi/ripgrep/releases/download/15.2.0/ripgrep-15.2.0-x86_64-unknown-linux-musl.tar.gz"',
    'ripgrep_sha256="33e15bcf1624b25cdd2a55813a47a2f95dbe126268203e76aa6a585d1e7b149c"',
    'ripgrep_root="ripgrep-15.2.0-x86_64-unknown-linux-musl"',
    'tar --extract --gzip --file "$archive_path" --directory "$extract_dir"',
    %q{printf '%s\n' "$(dirname "$rg_path")" >> "$GITHUB_PATH"},
    '"$rg_path" --version',
  ]
  required_install_lines.each do |required_line|
    unless safety_install_lines.include?(required_line)
      check_fail("公开仓库安全工具安装缺少有效命令 #{required_line}。")
    end
  end

  curl_index = safety_install_lines.index("curl")
  curl_url_index = safety_install_lines.index('"$ripgrep_url"')
  checksum_line = %q{if ! printf '%s  %s\n' "$ripgrep_sha256" "$archive_path" | sha256sum --check --status -; then}
  checksum_index = safety_install_lines.index(checksum_line)
  tar_index = safety_install_lines.index('tar --extract --gzip --file "$archive_path" --directory "$extract_dir"')
  github_path_index = safety_install_lines.index(%q{printf '%s\n' "$(dirname "$rg_path")" >> "$GITHUB_PATH"})
  rg_version_index = safety_install_lines.rindex('"$rg_path" --version')
  ordered_indexes = [curl_index, curl_url_index, checksum_index, tar_index, github_path_index, rg_version_index]
  unless ordered_indexes.none?(&:nil?) && ordered_indexes.each_cons(2).all? { |left, right| left < right }
    check_fail("公开仓库安全工具必须依次下载、校验、解压、导出 PATH 并执行已校验的 rg。")
  end

  required_curl_lines = [
    "--proto '=https'",
    "--tlsv1.2",
    "--fail",
    "--silent",
    "--show-error",
    "--location",
    "--retry 3",
    "--retry-delay 2",
    "--retry-max-time 60",
    "--connect-timeout 10",
    "--max-time 120",
    '--output "$archive_path"',
  ]
  curl_lines = safety_install_lines[(curl_index + 1)...curl_url_index]
  required_curl_lines.each do |required_line|
    unless curl_lines.include?(required_line)
      check_fail("ripgrep 下载命令缺少 #{required_line}。")
    end
  end

  safety_run_scripts = safety_steps.each_with_object([]) do |step, scripts|
    scripts << step["run"] if step["run"].is_a?(String)
  end.join("\n")
  if safety_run_scripts.match?(/\bapt(?:-get)?\b/)
    check_fail("公开仓库安全门不得依赖 apt/apt-get。")
  end
  step_actions = safety_steps.each_with_object([]) do |step, actions|
    actions << step["uses"] if step["uses"].is_a?(String)
  end
  third_party_actions = step_actions.reject do |action|
    action.start_with?("actions/", "./")
  end
  unless third_party_actions.empty?
    check_fail("公开仓库安全门不得新增第三方 Action：#{third_party_actions.join(', ')}。")
  end

  safety_check = find_unique_step(
    safety_steps,
    "Check public repository safety",
    "公开仓库安全门缺少 Check public repository safety 步骤。"
  )
  assert_safety_mode_step(safety_check, "Check public repository safety", require_plan: false)
  safety_plan
end

begin
gate_path = ".github/workflows/pr-gate.yml"
gate = load_workflow(gate_path)
check_fail("workflow 名称必须稳定为 PR Gate。") unless gate["name"] == "PR Gate"

gate_triggers = triggers(gate, gate_path)
check_fail("PR Gate 必须监听所有 pull_request。") unless gate_triggers.key?("pull_request")
check_fail("PR Gate 必须支持 workflow_dispatch。") unless gate_triggers.key?("workflow_dispatch")
pull_request_trigger = gate_triggers["pull_request"]
if pull_request_trigger.is_a?(Hash) && (pull_request_trigger.key?("paths") || pull_request_trigger.key?("paths-ignore"))
  check_fail("PR Gate 顶层禁止 paths/paths-ignore。")
end

unless gate.dig("concurrency", "cancel-in-progress") == true
  check_fail("必须保留 cancel-in-progress。")
end

expected_calls = {
  "codex-protocol" => "./.github/workflows/codex-protocol.yml",
  "repository-safety" => "./.github/workflows/public-repo-safety.yml",
  "go" => "./.github/workflows/go-ci.yml",
  "ios" => "./.github/workflows/ios-ci.yml",
  "ios-full" => "./.github/workflows/ios-full-tests.yml",
  "tailcat" => "./.github/workflows/tailcat-desktop.yml",
  "rust" => "./.github/workflows/claude-bridge-ci.yml",
  "macos" => "./.github/workflows/macos-ci.yml",
  "windows" => "./.github/workflows/windows-ci.yml",
  "docs" => "./.github/workflows/docs-ci.yml",
}
jobs = gate.fetch("jobs")
scope_job = jobs.fetch("scope")
scope_checkout = Array(scope_job["steps"]).find { |step| step["name"] == "Checkout" }
unless scope_checkout&.dig("with", "fetch-depth") == 0
  check_fail("Change scope 必须保留 fetch-depth: 0。")
end
expected_scope_outputs = %w[go darwin_go ios ios_full tailcat tailcat_integration rust macos windows docs]
expected_scope_jobs = expected_scope_outputs - %w[tailcat_integration]
unless scope_job.fetch("outputs").keys.sort == expected_scope_outputs.sort
  check_fail("Change scope 输出集合不完整。")
end
expected_scope_outputs.each do |name|
  unless scope_job.dig("outputs", name).to_s.include?("steps.scope.outputs.#{name}")
    check_fail("Change scope 没有透传 #{name} 输出。")
  end
end

expected_calls.each do |job_id, workflow_path|
  unless jobs.dig(job_id, "uses") == workflow_path
    check_fail("#{job_id} 没有调用 #{workflow_path}。")
  end
end

safety_calls = jobs.select do |_job_id, job|
  job.is_a?(Hash) && job["uses"] == "./.github/workflows/public-repo-safety.yml"
end
unless safety_calls.keys == ["repository-safety"]
  check_fail("PR Gate 必须且只能保留单一 repository-safety 调用。")
end
repository_safety_call = jobs.fetch("repository-safety")
validate_repository_safety_call(repository_safety_call)

[
  [
    "mode 写死 pull-request",
    /mode 表达式/,
    ->(call) { call["with"]["mode"] = "pull-request" },
  ],
  [
    "mode 反转 pull_request 与 full-history 分支",
    /mode 表达式/,
    ->(call) { call["with"]["mode"] = "${{ github.event_name == 'pull_request' && 'full-history' || 'pull-request' }}" },
  ],
  [
    "mode 在 PR 缺 SHA 时降级为 full-history",
    /mode 表达式/,
    ->(call) { call["with"]["mode"] = "${{ github.event_name == 'pull_request' && github.event.pull_request.base.sha && 'pull-request' || 'full-history' }}" },
  ],
  [
    "base_sha 缺值回退到 github.sha",
    /base_sha 表达式/,
    ->(call) { call["with"]["base_sha"] = "${{ github.event_name == 'pull_request' && github.event.pull_request.base.sha || github.sha }}" },
  ],
  [
    "head_sha 缺值回退到 github.sha",
    /head_sha 表达式/,
    ->(call) { call["with"]["head_sha"] = "${{ github.event_name == 'pull_request' && github.event.pull_request.head.sha || github.sha }}" },
  ],
  [
    "base_sha 未按 pull_request 事件隔离",
    /base_sha 表达式/,
    ->(call) { call["with"]["base_sha"] = "${{ github.event.pull_request.base.sha }}" },
  ],
  [
    "head_sha 误传 base.sha",
    /head_sha 表达式/,
    ->(call) { call["with"]["head_sha"] = "${{ github.event_name == 'pull_request' && github.event.pull_request.base.sha || '' }}" },
  ],
  [
    "repository-safety job 配置 if: false",
    /不得配置 if 条件/,
    ->(call) { call["if"] = "${{ false }}" },
  ],
  [
    "repository-safety job 配置 continue-on-error: true",
    /不得配置 continue-on-error/,
    ->(call) { call["continue-on-error"] = true },
  ],
].each do |mutation_name, expected_pattern, mutate|
  mutated_call = deep_copy(repository_safety_call)
  mutate.call(mutated_call)
  assert_rejected("PR Gate #{mutation_name}", expected_pattern) do
    validate_repository_safety_call(mutated_call)
  end
end

unless jobs.dig("macos", "if").to_s.include?("needs.scope.outputs.macos")
  check_fail("Mac App job 没有按 macos scope 执行。")
end
unless jobs.dig("docs", "if").to_s.include?("needs.scope.outputs.docs")
  check_fail("Docs/static job 没有按 docs scope 执行。")
end

final_gate = jobs.fetch("gate")
darwin_job = jobs.fetch("darwin-go")
darwin_test = load_workflow(".github/workflows/darwin-go.yml").fetch("jobs").fetch("test")
unless darwin_job["uses"] == "./.github/workflows/darwin-go.yml" && darwin_job["needs"] == "scope" &&
       darwin_job["if"] == "needs.scope.outputs.darwin_go == 'true'" &&
       darwin_test.fetch("steps").any? { |step| step["run"].to_s.include?("python3 scripts/test-darwin-go.py") }
  check_fail("Darwin Go 必须按受影响路径在 macOS 上运行后端测试。")
end
check_fail("最终 check 名称必须为 PR Gate。") unless final_gate["name"] == "PR Gate"
assert_no_if_or_continue_on_error(final_gate, "最终聚合 job", allow_if: "always()")
expected_needs = %w[scope codex-protocol repository-safety go darwin-go ios ios-full tailcat rust macos windows docs]
unless Array(final_gate["needs"]).sort == expected_needs.sort
  check_fail("最终聚合 job 的 needs 不完整。")
end
%w[MACOS_REQUIRED MACOS_RESULT WINDOWS_REQUIRED WINDOWS_RESULT DOCS_REQUIRED DOCS_RESULT].each do |name|
  unless final_gate.to_s.include?(name)
    check_fail("最终聚合缺少 #{name} 判断。")
  end
end
gate_step = Array(final_gate["steps"]).find { |step| step["name"] == "Require every applicable check" }
unless gate_step.is_a?(Hash) && gate_step["run"].is_a?(String)
  check_fail("最终聚合 job 缺少 Require every applicable check 步骤。")
end
assert_no_if_or_continue_on_error(gate_step, "最终聚合校验步骤")
gate_env = gate_step["env"]
unless gate_env.is_a?(Hash) &&
       gate_env["SCOPE_RESULT"].to_s.strip == "${{ needs.scope.result }}" &&
       gate_env["PROTOCOL_RESULT"].to_s.strip == "${{ needs.codex-protocol.result }}" &&
       gate_env["SAFETY_RESULT"].to_s.strip == "${{ needs.repository-safety.result }}"
  abort("PR Gate 自检失败：最终聚合步骤必须透传 scope、codex-protocol 与 repository-safety 的真实结果。")
end
unless gate_step["run"].include?('require_success "Repository safety" "$SAFETY_RESULT"')
  abort("PR Gate 自检失败：最终聚合步骤必须要求 Repository safety 成功。")
end

base_gate_env = {}
gate_env.each do |key, expr|
  expr_str = expr.to_s.strip
  if expr_str.match?(/\A\$\{\{\s*needs\.scope\.outputs\.[a-z0-9_-]+\s*\}\}\z/i)
    base_gate_env[key] = "true"
  elsif expr_str.match?(/\A\$\{\{\s*needs\.[a-z0-9_-]+\.result\s*\}\}\z/i)
    base_gate_env[key] = "success"
  else
    abort("PR Gate 自检失败：最终聚合步骤包含非预期的环境变量 #{key}=#{expr_str}。")
  end
end

Dir.mktmpdir("mimi-pr-gate-eval.") do |summary_dir|
  summary_file = File.join(summary_dir, "summary.md")
  run_gate_step = lambda do |overrides|
    File.write(summary_file, "")
    env = base_gate_env.merge(overrides).merge("GITHUB_STEP_SUMMARY" => summary_file)
    Open3.capture3(env, "bash", "-c", gate_step["run"])
  end

  _stdout, stderr, status = run_gate_step.call({})
  unless status.success?
    abort("PR Gate 自检失败：所有必需检查成功时 PR Gate 必须通过：#{stderr}")
  end

  _stdout, stderr, status = run_gate_step.call("GO_REQUIRED" => "false", "GO_RESULT" => "skipped")
  unless status.success?
    abort("PR Gate 自检失败：未命中的 scoped 检查跳过且 safety 成功时 PR Gate 必须通过：#{stderr}")
  end

  stdout, _stderr, status = run_gate_step.call("GO_REQUIRED" => "true", "GO_RESULT" => "failure")
  if status.success? || !stdout.include?("Go and release")
    abort("PR Gate 自检失败：必需的 Go CI 失败时必须阻断并指出 Go and release。")
  end

  %w[failure cancelled skipped].push("").each do |bad_safety_result|
    stdout, _stderr, status = run_gate_step.call("SAFETY_RESULT" => bad_safety_result)
    if status.success?
      abort("PR Gate 自检失败：Repository safety 为 #{bad_safety_result.inspect} 时必须阻断 PR Gate。")
    end
    unless stdout.include?("Repository safety")
      abort("PR Gate 自检失败：Repository safety 为 #{bad_safety_result.inspect} 失败时未报告 Repository safety 错误。")
    end
  end

  expected_scope_jobs.each do |scope|
    job_id = scope.tr("_", "-")
    unless jobs.dig(job_id, "if") == "needs.scope.outputs.#{scope} == 'true'" &&
           gate_env["#{scope.upcase}_REQUIRED"] == "${{ needs.scope.outputs.#{scope} }}" &&
           gate_env["#{scope.upcase}_RESULT"] == "${{ needs.#{job_id}.result }}"
      check_fail("#{scope} 任务条件和聚合输入必须一致。")
    end
    [["", "skipped"], ["typo", "skipped"], ["true", "cancelled"], ["true", "skipped"], ["true", ""], ["true", "failure"]].each do |flag, result|
      _, _, status = run_gate_step.call("#{scope.upcase}_REQUIRED" => flag, "#{scope.upcase}_RESULT" => result)
      check_fail("#{scope} 不应接受 #{flag.inspect} 和 #{result}。") if status.success?
    end
  end

  _, _, status = run_gate_step.call("IOS_REQUIRED" => "false", "IOS_RESULT" => "skipped")
  check_fail("不能有 Full 却漏掉 iOS UI 和前置检查。") if status.success?
  _, _, status = run_gate_step.call("IOS_FULL_REQUIRED" => "false", "IOS_FULL_RESULT" => "skipped")
  check_fail("普通 PR 不应要求全量。") unless status.success?

  stdout, _stderr, status = run_gate_step.call("DARWIN_GO_RESULT" => "failure")
  if status.success? || !stdout.include?("Darwin Go")
    abort("PR Gate 自检失败：Darwin 后端检查失败时必须阻止合并并指出 Darwin Go。")
  end
  _stdout, _stderr, status = run_gate_step.call("DARWIN_GO_REQUIRED" => "false", "DARWIN_GO_RESULT" => "skipped")
  abort("PR Gate 自检失败：无需 Darwin 后端检查时允许跳过。") unless status.success?
end

macos_path = ".github/workflows/macos-ci.yml"
macos_workflow = load_workflow(macos_path)
macos_job = macos_workflow.fetch("jobs").fetch("build-and-test")
cache_test = macos_job.fetch("steps").find { |step| step["run"] == "bash ./scripts/test-development-cache.sh" }
check_fail("Mac App 必须验证共享缓存锁。") unless cache_test
assert_no_if_or_continue_on_error(cache_test, "Mac App 缓存自测")
unless macos_job["runs-on"] == "macos-26" && macos_job["timeout-minutes"] == 15
  abort("PR Gate 自检失败：Mac App CI 必须使用 macOS 26 runner 和 15 分钟超时。")
end
unless macos_job.to_s.include?("bash ./scripts/test-macos-app.sh")
  abort("PR Gate 自检失败：Mac App CI 没有运行统一编译测试入口。")
end
macos_test_script = File.read("scripts/test-macos-app.sh")
%w[xcodebuild -showBuildTimingSummary MACOS_EMBED_CACHE_DIR CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO test].each do |fragment|
  unless macos_test_script.include?(fragment)
    abort("PR Gate 自检失败：Mac App 编译测试入口缺少 #{fragment}。")
  end
end
if macos_test_script.match?(/^\s*-quiet\s*$/)
  abort("PR Gate 自检失败：Mac App 编译测试入口不得隐藏 Xcode 阶段日志。")
end
embed_script = File.read("macos/MimiRemoteMac/Scripts/embed-agentd.sh")
%w[MACOS_EMBED_CACHE_DIR development-cache-lock.sh build-embedded-claude-bridge.py].each do |fragment|
  unless embed_script.include?(fragment)
    abort("PR Gate 自检失败：Mac App 内嵌构建脚本缺少 #{fragment}。")
  end
end
embed_bridge_builder = File.read("macos/MimiRemoteMac/Scripts/build-embedded-claude-bridge.py")
%w[--target-dir --locked --release].each do |fragment|
  unless embed_bridge_builder.include?(fragment)
    abort("PR Gate 自检失败：Mac App 的内嵌 Claude bridge 构建缺少 #{fragment}。")
  end
end
unless macos_workflow.to_s.include?("MACOS_EMBED_CACHE_DIR")
  abort("PR Gate 自检失败：Mac App CI 没有显式配置内嵌构建缓存目录。")
end

docs_path = ".github/workflows/docs-ci.yml"
docs_workflow = load_workflow(docs_path)
docs_job = docs_workflow.fetch("jobs").fetch("verify")
unless docs_job["runs-on"] == "ubuntu-latest" && docs_job["timeout-minutes"] == 5 &&
       docs_job.to_s.include?("bash ./scripts/check-docs-static.sh")
  abort("PR Gate 自检失败：Docs CI 必须使用轻量 Ubuntu 静态入口。")
end
docs_script = File.read("scripts/check-docs-static.sh")
%w[check-packaging.sh check-app-store-metadata.sh check-nightly-release.sh test-check-agent-rules.sh].each do |required_check|
  unless docs_script.include?(required_check)
    abort("PR Gate 自检失败：文档静态入口缺少 #{required_check}。")
  end
end
if docs_script.match?(/\b(?:go test|cargo test|xcodebuild|ios-dev\.sh)\b/)
  abort("PR Gate 自检失败：文档静态入口不得启动语言构建或 Simulator。")
end

tailcat_path = ".github/workflows/tailcat-desktop.yml"
desktop = load_workflow(tailcat_path)
tailcat = desktop.fetch("jobs").fetch("native")
matrix = %q!${{ fromJSON(needs.apple-route.outputs.route == 'studio' && '["ubuntu-latest","windows-latest"]' || '["ubuntu-latest","macos-26","windows-latest"]') }}!
unless desktop.dig("jobs", "apple-route", "with", "lane") == "tailcat" &&
       tailcat["needs"] == "apple-route" && tailcat.dig("strategy", "matrix", "os") == matrix &&
       tailcat["runs-on"] == "${{ matrix.os }}" && !tailcat["if"] && !tailcat["continue-on-error"]
  check_fail("仅 Studio 已验证 Mac 时才可从 Tailcat 矩阵省略 macOS。")
end
["go test -count=1 ./internal/privatefile", "go build -trimpath ./cmd/mimi-tailcat-experiment"].each do |cmd|
  native_step = tailcat.fetch("steps").find { |step| step["run"] == cmd }
  check_fail("缺少 Tailcat 原生检查 #{cmd}") unless native_step && native_step["working-directory"] == "experiments/tailcat"
  assert_no_if_or_continue_on_error(native_step, cmd)
end
pairing = tailcat.fetch("steps").find { |step| step["name"] == "Smoke test local pairing" }
unless pairing && pairing["shell"] == "bash" && pairing["if"] == "runner.os == 'Linux'" &&
       !pairing["continue-on-error"] &&
       pairing["run"].include?("GOFLAGS=-json bash ./scripts/test-linux-tailcat-package.sh") &&
       pairing["run"].include?('jq -es') &&
       pairing["run"].include?('.Test == "TestPackagedTailcatStartsAndPairs" and .Action == "pass"') &&
       pairing["run"].include?("length == 1")
  check_fail("Linux 配对测试必须证明目标用例恰好通过一次。")
end

docs_path = ".github/workflows/docs-ci.yml"
docs_workflow = load_workflow(docs_path)
docs_triggers = triggers(docs_workflow, docs_path)
docs_push_paths = Array(docs_triggers.dig("push", "paths"))
go_workflow = load_workflow(".github/workflows/go-ci.yml")
go_route = go_workflow.fetch("jobs").fetch("go-route")
unless go_route["uses"] == "./.github/workflows/apple-route.yml" && go_route["with"] == {"lane" => "linux_go"}
  check_fail("Go 仅能复用受信基线验证的 Linux Go 记录。")
end
assert_no_if_or_continue_on_error(go_route, "Go 分流")
hosted_go = "needs.go-route.outputs.route != 'studio'"
%w[verify verify-windows].each do |name|
  job = go_workflow.fetch("jobs").fetch(name)
  check_fail("Go 检查必须依赖分流结果。") unless job["needs"] == "go-route"
  assert_no_if_or_continue_on_error(job, name)
end
windows_go_steps = go_workflow.fetch("jobs").fetch("verify-windows").fetch("steps")
# pwsh 步骤以最后一个原生命令的退出码结束，每条独立检查必须单独返回结果。
required_windows_commands = [
  "go mod tidy",
  "git diff --exit-code -- go.mod go.sum",
  "go vet ./...",
  /\Ago build [^\n;&|]+ \.\/cmd\/agentd\z/,
  /\Ago build [^\n;&|]+ \.\/cmd\/mimi-remote-tray\z/,
]
required_windows_commands.each do |command|
  step = windows_go_steps.find { |entry| command === entry["run"].to_s.strip }
  check_fail("Windows Go CI 缺少独立步骤 #{command}。") unless step
  native = command == "go vet ./..."
  assert_no_if_or_continue_on_error(step, "Windows Go CI #{step.fetch("name")}", allow_if: native ? nil : hosted_go)
end
windows_test = windows_go_steps.find { |entry| entry["name"] == "Test" }
unless windows_test && windows_test["shell"] == "bash" &&
       windows_test["run"].is_a?(String) &&
       windows_test["run"].include?("scripts/test-windows-go.py") &&
       windows_test["run"].include?("git diff --name-only -z --no-renames") &&
       windows_test["run"].include?("--all") &&
       windows_test["run"].include?("pull_request|push")
  check_fail("Windows Go CI 的 Test 必须按变更路径选择 Windows 包并保留全量回退。")
end
assert_no_if_or_continue_on_error(windows_test, "Windows Go CI Test")
windows_policy = windows_go_steps.find { |entry| entry["name"] == "Check Windows packaging policy" }
unless windows_policy && windows_policy["run"].to_s.strip == "./scripts/test-windows-install.ps1"
  check_fail("Windows Go CI 必须始终运行打包策略检查。")
end
assert_no_if_or_continue_on_error(windows_policy, "Windows Go CI Check Windows packaging policy")

ios_workflow = load_workflow(".github/workflows/ios-ci.yml")
ios_triggers = triggers(ios_workflow, ".github/workflows/ios-ci.yml")
tailcat_input = ios_triggers.dig("workflow_call", "inputs", "tailcat_integration")
unless tailcat_input.is_a?(Hash) && tailcat_input["type"] == "string" && tailcat_input["default"] == "true"
  check_fail("iOS CI 必须声明 fail-closed 的 tailcat_integration 输入。")
end
full_path = ".github/workflows/ios-full-tests.yml"
full = load_workflow(full_path)
full_events = triggers(full, full_path)
full_job = full.dig("jobs", "full-xctest")
full_steps = full_job.fetch("steps")
suite = full_steps.find { |step| step["id"] == "suite" }
projection = full_steps.find { |step| step["name"] == "Require first-pass PR core results" }
unless jobs.dig("ios", "with", "core_in_full") == "${{ github.event_name == 'pull_request' && needs.scope.outputs.ios_full == 'true' }}" &&
       jobs.dig("ios", "with", "tailcat_integration") == "${{ needs.scope.outputs.tailcat_integration }}" &&
       full_job["if"] == "needs.apple-route.outputs.route == 'hosted'" && !full_job["continue-on-error"] && suite && !suite["if"] && !suite["continue-on-error"] &&
       suite["run"].include?("--record-failed-snapshots") && projection &&
       full_steps.index(projection) > full_steps.index(suite) && projection["if"] == "github.event_name == 'pull_request'" &&
       projection["shell"] == "bash" && !projection["continue-on-error"] &&
       projection["run"].include?('verify-pr core "$dir/tests.json" --from-full')
  check_fail("只有同时核对全量和核心首轮结果的 PR 才能省去重复核心运行。")
end
check_fail("全量测试必须由 PR Gate 唯一调用，并保留手动触发；每日定时由 Studio LaunchAgent 承担。") unless
  full_events.keys.sort == %w[workflow_call workflow_dispatch]
setup = load_workflow(".github/actions/setup-ios-simulator/action.yml")
setup.dig("runs", "steps").each do |item|
  next unless item.key?("uses")
  check_fail("iOS 初始化 Action 必须固定完整 SHA。") unless item["uses"].match?(/@[0-9a-f]{40}\z/)
end
restores = setup.dig("runs", "steps").select { |s| s.key?("uses") }
unless restores.size == 2 && restores.all? { |s| s["uses"].start_with?("actions/cache/restore@") }
  check_fail("模拟器准备阶段只能恢复 Tailcat 和 Xcode 缓存。")
end
tailcat_restore = restores.find { |s| s["id"] == "tailcat" }
unless tailcat_restore && tailcat_restore.dig("with", "restore-keys").include?("tailcat-mobile-v1-")
  check_fail("需兼容已有的 main 框架缓存。")
end
writers = []
[ios_workflow, full].each do |workflow|
  workflow.fetch("jobs").each do |job_name, job|
    Array(job["steps"]).each do |step|
      next unless step["uses"].to_s.match?(%r{\Aactions/cache(/save)?@})
      unless job_name == "conversation-regressions" && step["uses"].start_with?("actions/cache/save@") &&
             step["if"].to_s.start_with?("github.event_name == 'push' && github.ref == 'refs/heads/main' && ")
        check_fail("仅 main push 的核心回归可写入模拟器缓存。")
      end
      writers << step.dig("with", "key")
    end
  end
end
unless writers.sort == %w[derived-key tailcat-key].map { |k| "${{ steps.ios-derived-cache.outputs.#{k} }}" }
  check_fail("必须按原始缓存键分别预热 Tailcat、Xcode。")
end

main_path = ".github/workflows/main-ci.yml"
main = load_workflow(main_path)
unless triggers(main, main_path) == {"push" => {"branches" => ["main"]}}
  check_fail("Main CI 必须覆盖所有 main push。")
end
main_scope = main.fetch("jobs").fetch("scope")
assert_no_if_or_continue_on_error(main_scope, "Main CI scope")
unless main_scope["permissions"] == {"contents" => "read", "actions" => "read", "statuses" => "read", "pull-requests" => "read"} &&
       main_scope.dig("steps", 0, "with") == {"fetch-depth" => 0, "persist-credentials" => false} &&
       main_scope.dig("steps", 1) == {"id" => "scope", "env" => {"GH_TOKEN" => "${{ github.token }}"}, "run" => "python3 -I -B scripts/ci-main.py"}
  check_fail("Main CI 必须核对合并双亲、树和 PR 结果。")
end
unless main_scope.dig("outputs", "tailcat_integration") == "${{ steps.scope.outputs.tailcat_integration }}" &&
       main.fetch("jobs").fetch("ios").dig("with", "tailcat_integration") == "${{ needs.scope.outputs.tailcat_integration }}"
  check_fail("Main CI 必须把 Tailcat 集成范围传给 iOS 工作流。")
end
expected_calls.each do |job_id, workflow_path|
  called = triggers(load_workflow(workflow_path), workflow_path)
  if job_id == "repository-safety"
    check_fail("完整历史安全门必须独立执行。") unless called["push"] == {"branches" => ["main"]}
    next
  end
  check_fail("#{workflow_path} 不应重复监听 push。") if called.key?("push")
  next if %w[ios-full tailcat].include?(job_id) # PR-only like Darwin Go
  key = job_id == "codex-protocol" ? "protocol" : job_id
  job = main.fetch("jobs").fetch(key)
  assert_no_if_or_continue_on_error(job, key, allow_if: "needs.scope.outputs.#{key} != 'false'")
  unless job["needs"] == "scope" && job["uses"] == workflow_path &&
         main_scope.dig("outputs", key) == "${{ steps.scope.outputs.#{key} }}"
    check_fail("Main CI #{key} 必须复用 PR 的工作流并核验对应结果。")
  end
end
check_fail("公开仓库门禁必须检查源码行数。") unless
  File.readlines("scripts/check-public-repo-safety.sh", chomp: true).include?("bash ./scripts/check-source-size.sh")

safety_path = ".github/workflows/public-repo-safety.yml"
safety_workflow = load_workflow(safety_path)
safety_plan = validate_safety_workflow(safety_workflow, safety_path)

find_mutated_step = lambda do |workflow, step_name|
  workflow.fetch("jobs").fetch("verify").fetch("steps").find { |step| step["name"] == step_name }
end
[
  [
    "Check public repository safety 步骤加 if: ${{ false }}",
    /Check public repository safety.*不得配置 if 条件/,
    ->(workflow) { find_mutated_step.call(workflow, "Check public repository safety")["if"] = "${{ false }}" },
  ],
  [
    "Check public repository safety 步骤加 continue-on-error: true",
    /Check public repository safety.*不得配置 continue-on-error/,
    ->(workflow) { find_mutated_step.call(workflow, "Check public repository safety")["continue-on-error"] = true },
  ],
  [
    "Check public repository safety 步骤加表达式 continue-on-error",
    /Check public repository safety.*不得配置 continue-on-error/,
    ->(workflow) { find_mutated_step.call(workflow, "Check public repository safety")["continue-on-error"] = "${{ true }}" },
  ],
  [
    "Plan repository safety checks 步骤加 if: ${{ false }}",
    /Plan repository safety checks.*不得配置 if 条件/,
    ->(workflow) { find_mutated_step.call(workflow, "Plan repository safety checks")["if"] = "${{ false }}" },
  ],
  [
    "Plan repository safety checks 步骤加 continue-on-error: true",
    /Plan repository safety checks.*不得配置 continue-on-error/,
    ->(workflow) { find_mutated_step.call(workflow, "Plan repository safety checks")["continue-on-error"] = true },
  ],
  [
    "verify job 加 if: ${{ false }}",
    /verify job.*不得配置 if 条件/,
    ->(workflow) { workflow.fetch("jobs").fetch("verify")["if"] = "${{ false }}" },
  ],
  [
    "verify job 加 continue-on-error: true",
    /verify job.*不得配置 continue-on-error/,
    ->(workflow) { workflow.fetch("jobs").fetch("verify")["continue-on-error"] = true },
  ],
  [
    "Check public repository safety 步骤误加 --plan",
    /不得使用 --plan/,
    lambda do |workflow|
      step = find_mutated_step.call(workflow, "Check public repository safety")
      step["run"] = step["run"].sub("--full-history", "--full-history --plan")
    end,
  ],
  [
    "Check public repository safety 步骤吞掉退出码",
    /不得吞掉失败退出码/,
    lambda do |workflow|
      step = find_mutated_step.call(workflow, "Check public repository safety")
      step["run"] = step["run"].sub("--full-history", "--full-history || true")
    end,
  ],
].each do |mutation_name, expected_pattern, mutate|
  mutated_workflow = deep_copy(safety_workflow)
  mutate.call(mutated_workflow)
  assert_rejected("Public Repository Safety #{mutation_name}", expected_pattern) do
    validate_safety_workflow(mutated_workflow, safety_path)
  end
end

repo_head_sha, head_stderr, head_status = Open3.capture3("git", "rev-parse", "HEAD")
repo_head_sha = repo_head_sha.strip
unless head_status.success? && repo_head_sha.match?(/\A[0-9a-f]{40,64}\z/i)
  check_fail("无法解析当前仓库 HEAD SHA：#{head_stderr}")
end

Dir.mktmpdir("mimi-pr-gate-safety-plan.") do |plan_dir|
  github_output_path = File.join(plan_dir, "github_output.txt")
  run_safety_plan = lambda do |mode, base_sha, head_sha|
    File.write(github_output_path, "")
    env = {
      "SAFETY_MODE" => mode,
      "BASE_SHA" => base_sha,
      "HEAD_SHA" => head_sha,
      "GITHUB_OUTPUT" => github_output_path,
    }
    stdout, stderr, status = Open3.capture3(env, "bash", "-e", "-o", "pipefail", "-c", safety_plan["run"])
    [stdout, stderr, status, File.read(github_output_path)]
  end

  [
    ["pull-request 缺失 base SHA", "", repo_head_sha],
    ["pull-request 缺失 head SHA", repo_head_sha, ""],
    ["pull-request 同时缺失 base/head SHA", "", ""],
  ].each do |case_name, base_sha, head_sha|
    _stdout, stderr, status, output = run_safety_plan.call("pull-request", base_sha, head_sha)
    if status.success?
      check_fail("#{case_name} 时安全门规划命令必须返回非零退出码。")
    end
    unless stderr.include?("pull-request 模式必须同时提供 --base 与 --head")
      check_fail("#{case_name} 时安全门规划命令未报告缺少 --base/--head：#{stderr}")
    end
    unless output.empty?
      check_fail("#{case_name} 失败时不应写入 GITHUB_OUTPUT。")
    end
  end

  _stdout, stderr, status, output = run_safety_plan.call("pull-request", repo_head_sha, repo_head_sha)
  unless status.success? && output.include?("mode=pull-request\n") && output.include?("third_party=false\n")
    check_fail("pull-request 完整 SHA 下安全门规划命令必须成功：#{stderr}")
  end

  _stdout, stderr, status, output = run_safety_plan.call("full-history", "", "")
  unless status.success? && output.include?("mode=full-history\n") && output.include?("third_party=true\n")
    check_fail("full-history 模式下安全门规划命令必须成功并输出 third_party=true：#{stderr}")
  end

  _stdout, _stderr, status, output = run_safety_plan.call("invalid-mode", "", "")
  if status.success? || !output.empty?
    check_fail("未知 SAFETY_MODE 时安全门规划步骤必须 fail-closed。")
  end
end

expected_calls.values.each do |workflow_path|
  called_workflow = load_workflow(workflow_path)
  called_triggers = triggers(called_workflow, workflow_path)
  unless called_triggers.key?("workflow_call")
    check_fail("#{workflow_path} 缺少 workflow_call。")
  end
  if called_triggers.key?("pull_request")
    check_fail("#{workflow_path} 不应绕过 PR Gate 单独监听 pull_request。")
  end
end
rescue SelfCheckError => error
  abort("PR Gate 自检失败：#{error.message}")
end
RUBY

rm -rf "$test_root"
trap - EXIT

echo "PR Gate 自检通过：触发器、聚合依赖和路径分类均符合预期。"
