#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

fail() {
  echo "关键链路回归映射检查失败：$1" >&2
  exit 1
}

for command_name in bash grep sed python3; do
  command -v "$command_name" >/dev/null 2>&1 \
    || fail "缺少命令 ${command_name}。"
done

runner="scripts/test-conversation-regressions.sh"
map_doc="docs/critical-user-journey-regressions.md"

[[ -f "$runner" ]] || fail "缺少回归入口 ${runner}。"
[[ -f "$map_doc" ]] || fail "缺少风险映射 ${map_doc}。"

for risk_id in R1 R2 R3 R4 R5 R6 R7 R8 R9 R10 R11 R12; do
  grep -Fq "| ${risk_id} |" "$map_doc" \
    || fail "${map_doc} 缺少 ${risk_id} 的风险映射。"
done

managed_subscription_test_groups=(
  "ManagedConnectionEntitlementStoreTests|ios/MimiRemote/Tests/MimiRemoteTests/ManagedConnectionEntitlementStoreTests.swift"
  "ManagedConnectionEntitlementAPIClientTests|ios/MimiRemote/Tests/MimiRemoteTests/ManagedConnectionEntitlementStoreTests.swift"
  "ManagedConnectionStoreKitClientTests|ios/MimiRemote/Tests/MimiRemoteTests/ManagedConnectionStoreKitClientTests.swift"
)
for test_entry in "${managed_subscription_test_groups[@]}"; do
  test_group="${test_entry%%|*}"
  test_file="${test_entry#*|}"
  [[ -f "$test_file" ]] || fail "测试源码不存在：${test_file}。"
  grep -Fq "final class ${test_group}" "$test_file" \
    || fail "${test_file} 缺少 ${test_group}。"
  grep -Fq -- "-only-testing:MimiRemoteTests/${test_group}" "$runner" \
    || fail "iOS runner 未选择 ${test_group}。"
  grep -Fq "$test_group" "$map_doc" \
    || fail "${map_doc} 未记录 ${test_group}。"
done

# 原生 Harness 客户端（#498）三组测试此前不在任何 selector 列表里，只能靠人工定向执行：
# H05 删掉了只读方法的 `notImplemented` 抛出，却漏改 H01 那条断言它的测试，红灯因此
# 无人发现。这组校验把"测试类存在 ↔ runner 选中 ↔ 映射表记录"钉在一起，让同样的漏改
# 直接让 Gate 失败。
harness_native_test_groups=(
  "HarnessNativeRoutingSeamTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessNativeRoutingSeamTests.swift"
  "HarnessTransportTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessTransportTests.swift"
  "HarnessSessionDirectoryTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessSessionDirectoryTests.swift"
  "HarnessDirectoryWiringTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessDirectoryWiringTests.swift"
  "HarnessSessionJournalTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessSessionJournalTests.swift"
  "HarnessSubmissionControllerTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessSubmissionControllerTests.swift"
  "HarnessPresentationProjectorTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessPresentationProjectorTests.swift"
  "HarnessEventClientTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessEventClientTests.swift"
  "HarnessInteractionStoreTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessInteractionStoreTests.swift"
  "HarnessRecoveryCoordinatorTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessRecoveryCoordinatorTests.swift"
  "HarnessHostEventObserverTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessHostEventObserverTests.swift"
  "HarnessHistoryPageTests|ios/MimiRemote/Tests/MimiRemoteTests/HarnessSessionJournalTests.swift"
)
for test_entry in "${harness_native_test_groups[@]}"; do
  test_group="${test_entry%%|*}"
  test_file="${test_entry#*|}"
  [[ -f "$test_file" ]] || fail "测试源码不存在：${test_file}。"
  grep -Fq "final class ${test_group}" "$test_file" \
    || fail "${test_file} 缺少 ${test_group}。"
  grep -Fq -- "-only-testing:MimiRemoteTests/${test_group}" "$runner" \
    || fail "iOS runner 未选择 ${test_group}。"
  grep -Fq "$test_group" "$map_doc" \
    || fail "${map_doc} 未记录 ${test_group}。"
done

grep -Fq './internal/auth \' "$runner" \
  || fail "Go 单元层缺少 internal/auth。"
grep -Fq './internal/config \' "$runner" \
  || fail "Go 单元层缺少 internal/config。"
grep -Fq './internal/appserver \' "$runner" \
  || fail "Go 适配层缺少 internal/appserver。"
grep -Fq './internal/httpapi \' "$runner" \
  || fail "Go 集成层缺少 internal/httpapi。"
grep -Fq '  -count=1' "$runner" \
  || fail "Go 回归必须禁用测试缓存。"
grep -Fq -- '-only-testing:MimiRemoteTests/LocalizationTests' "$runner" \
  || fail "日常核心回归未合并双语资源测试。"
grep -Fq 'if [[ "$ios_only" == false ]]' "$runner" \
  || fail "关键链路 runner 没有保留默认 Go+iOS 行为。"
grep -Fq 'test-conversation-regressions.sh --ios-only --core-only' .github/workflows/ios-ci.yml \
  || fail "iOS CI 没有显式使用 --ios-only。"
grep -Fq 'test-conversation-regressions.sh --ios-only' scripts/verify-change.sh \
  || fail "本地 full iOS 验证没有显式使用 --ios-only。"
tailcat_job="$(sed -n '/^  tailcat-integration:/,/^  conversation-regressions:/p' .github/workflows/ios-ci.yml)"
grep -Fq 'runs-on: ubuntu-latest' <<<"$tailcat_job" \
  || fail "Tailcat 集成测试 job 必须在 Linux 托管 runner 上运行。"
grep -Fq 'go-version-file: experiments/tailcat/go.mod' <<<"$tailcat_job" \
  || fail "Tailcat 集成测试 job 没有使用 Tailcat go.mod 固定 Go 版本。"
grep -Fxq '        run: go test ./... -count=1' <<<"$tailcat_job" \
  || fail "Tailcat 集成测试 job 没有完整运行 Tailcat module 测试。"
preflight_job="$(sed -n '/^  ios-preflight:/,/^  conversation-regressions:/p' .github/workflows/ios-ci.yml)"
conversation_job="$(sed -n '/^  conversation-regressions:/,/^  app-store-release:/p' .github/workflows/ios-ci.yml)"
release_job="$(sed -n '/^  app-store-release:/,$p' .github/workflows/ios-ci.yml)"
[[ "$(grep -Fc 'actions/setup-go@' <<<"$conversation_job")" == "1" ]] \
  || fail "iOS 回归 job 必须且只能初始化一次 Tailcat Go 工具链。"
grep -Fq 'go-version-file: experiments/tailcat/go.mod' <<<"$conversation_job" \
  || fail "iOS 回归 job 没有使用 Tailcat go.mod 固定 Go 版本。"
grep -Fq "cd experiments/tailcat && go test ./... -run '^$' -count=1" <<<"$preflight_job" \
  || fail "iOS 回归 job 没有编译 Tailcat Go module 测试。"
grep -Fq 'bash ./scripts/test-tailcat-mobile-build.sh' <<<"$preflight_job" \
  || fail "iOS 回归 job 没有验证 Tailcat XCFramework 缓存链路。"
grep -Fq 'Build Tailcat iOS framework' ios/MimiRemote/project.yml \
  || fail "MimiRemote project.yml 没有接入 Tailcat iOS 构建阶段。"
grep -Fq 'bash "$SRCROOT/../../scripts/build-tailcat-mobile.sh"' ios/MimiRemote/project.yml \
  || fail "MimiRemote project.yml 的 Tailcat 构建阶段没有调用统一 builder。"
grep -Fq 'ENABLE_USER_SCRIPT_SANDBOXING: "NO"' ios/MimiRemote/project.yml \
  || fail "MimiRemote 没有允许 Tailcat 构建阶段写入 Generated 缓存。"
grep -Fq 'Build Tailcat iOS framework' ios/MimiRemote/MimiRemote.xcodeproj/project.pbxproj \
  || fail "已提交的 Xcode 工程没有 Tailcat iOS 构建阶段。"
[[ "$(grep -Fc 'actions/setup-go@' <<<"$release_job")" == "1" ]] \
  || fail "iOS 发布 job 必须且只能初始化一次 Tailcat Go 工具链。"
grep -Fq 'go-version-file: experiments/tailcat/go.mod' <<<"$release_job" \
  || fail "iOS 发布 job 没有使用 Tailcat go.mod 固定 Go 版本。"
if grep -Fq 'bash ./scripts/check-mimi-protocol-contract.sh' .github/workflows/ios-ci.yml; then
  fail "iOS CI 仍在重复执行 Go 协议门禁。"
fi
grep -Fq 'run: bash ./scripts/check-mimi-protocol-contract.sh' .github/workflows/go-ci.yml \
  || fail "独立 Go CI 没有继续负责共享协议门禁。"
if invalid_option_output="$(bash "$runner" --unsupported-option 2>&1)"; then
  fail "关键链路 runner 必须拒绝未知参数。"
fi
grep -Fq '不支持的参数：--unsupported-option' <<<"$invalid_option_output" \
  || fail "关键链路 runner 未知参数缺少明确错误。"
grep -Fq 'func TestCriticalJourneyFixtureMatchesAgentDGateway(' \
  internal/httpapi/protocol_contract_test.go \
  || fail "Go 缺少共享关键链路 fixture 回归。"
grep -Fq 'func testCriticalJourneyFixtureMatchesIOSRequestBuilders(' \
  ios/MimiRemote/Tests/MimiRemoteTests/ProtocolContractTests.swift \
  || fail "iOS 缺少共享关键链路 fixture 回归。"
grep -Fq -- '-only-testing:MimiRemoteTests/ProtocolContractTests' "$runner" \
  || fail "iOS runner 未选择共享关键链路 fixture 回归。"
grep -Fq 'testCriticalJourneyFixtureMatchesIOSRequestBuilders' "$map_doc" \
  || fail "${map_doc} 未记录共享关键链路 fixture 回归。"
grep -Fq 'final class SessionListLifecycleCoordinatorTests' \
  ios/MimiRemote/Tests/MimiRemoteTests/SessionListLifecycleCoordinatorTests.swift \
  || fail "iOS 缺少会话生命周期连续性回归。"
grep -Fq -- '-only-testing:MimiRemoteTests/SessionListLifecycleCoordinatorTests' "$runner" \
  || fail "iOS runner 未选择会话生命周期连续性回归。"
grep -Fq 'SessionListLifecycleCoordinatorTests' "$map_doc" \
  || fail "${map_doc} 未记录会话生命周期连续性回归。"
grep -Fq -- '-only-testing:MimiRemoteTests/SessionListPresentationTests' "$runner" \
  || fail "iOS runner 未选择会话列表展示回归。"
grep -Fq 'func TestFileUploadCapabilityRolloutMatrix(' \
  internal/httpapi/capability_rollout_test.go \
  || fail "Go 缺少 capability enabled/disabled/dependency 矩阵。"
grep -Fq 'func testFileUploadCapabilityDecisionMatrixFailsClosed(' \
  ios/MimiRemote/Tests/MimiRemoteTests/FileAttachmentModelsTests.swift \
  || fail "iOS 缺少 capability fail-closed 状态矩阵。"
grep -Fq 'func testCapabilityNegotiationIsIsolatedPerHostAndRejectsStaleLease(' \
  ios/MimiRemote/Tests/MimiRemoteTests/PairingLinkTests.swift \
  || fail "iOS 缺少多 Host capability 隔离与 stale lease 回归。"
for test_group in FileAttachmentModelsTests PairingLinkTests ProtocolContractTests; do
  grep -Fq -- "-only-testing:MimiRemoteTests/${test_group}" "$runner" \
    || fail "iOS runner 未选择 ${test_group} capability 回归。"
done
for test_name in \
  TestFileUploadCapabilityRolloutMatrix \
  testFileUploadCapabilityDecisionMatrixFailsClosed \
  testCapabilityNegotiationIsIsolatedPerHostAndRejectsStaleLease; do
  grep -Fq "$test_name" "$map_doc" \
    || fail "${map_doc} 未记录 ${test_name}。"
done

# 每个条目同时绑定 XCTest selector 与真实源码。测试改名、移动或从 runner
# 移除时都会给出具体失败点，避免文档仍显示覆盖但 Gate 已经漏跑。
critical_swift_tests=(
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationDirectRuntimeTests.swift|testCodexAppServerFakeSmokeCoversThreadTurnAndApproval"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationDirectRuntimeHistoryTests.swift|testSessionStoreConsumesDirectAppServerEventsWithoutMobileProtocolConversion"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationDirectRuntimeHistoryTests.swift|testCodexAppServerSessionRuntimeReconnectsAfterTransportReceiveFailure"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationDirectRuntimeHistoryTests.swift|testDirectRuntimeKeepsStaleReplayedServerRequestSilentOnIdleThread"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationDirectRuntimeHistoryTests.swift|testTurnInterruptAcknowledgementPollsUntilAuthoritativeTerminalTurn"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationDirectRuntimeHistoryTests.swift|testTargetedInterruptRecoveryWorksWithoutCachedActiveTurnAndProtectsNewerTurn"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationRuntimeFlowTests.swift|testTerminalStreamStoreSeparatesSameSessionAcrossHostScopes"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationRuntimeFlowTests.swift|testWebSocketFailureAutoReconnectsWithLatestReplayWatermark"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationRuntimeFlowTests.swift|testStaleWebSocketStatusDoesNotRetireCurrentReconnect"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationRuntimeFlowTests.swift|testFailedRunningMessageRetryReusesClientMessageID"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationRuntimeFlowTests.swift|testRunningTurnLifecycleKeepsEchoAndFinalAssistantStable"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationConnectionRecoveryTests.swift|testOfflineSuspendsReconnectAndPreservesSessionQueueAndMessages"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationConnectionRecoveryTests.swift|testNetworkRecoveryReconnectsExactlyOnce"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationConnectionRecoveryTests.swift|testCredentialTerminalStatusStopsReconnectAndPreservesLocalSessionState"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationConnectionRecoveryTests.swift|testRecoveryGenerationFailureDoesNotReuseOlderFullSnapshot"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationConnectionRecoveryTests.swift|testRecoveryForceLoadReplacesOlderReuseRecentRequest"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationTurnQueueTests.swift|testRunningQueuedDeliverySendsOneMessageAfterEachCompletedTurn"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationTurnQueueTests.swift|testRunningQueueDoesNotDispatchMerelyBecauseWebSocketReconnected"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationTurnQueueTests.swift|testRunningSendFailureNoRolloutFoundMarksLocalEchoFailedAndRetainsRetryPayload"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationTurnQueueTests.swift|testApprovalDecisionSendsThroughCurrentWebSocket"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationTurnQueueTests.swift|testSessionStoreReplaysDirectAppServerEventStreamFixture"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationSessionStoreTests.swift|testSessionStoreSendsUserInputAnswersThroughExistingSocket"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationSessionStoreTests.swift|testWorkbenchRestorationRouteRejectsSnapshotFromDifferentEndpoint"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationSessionStoreTests.swift|testColdStartResolvedCandidateCannotCommitAfterUserSelectsAnotherSession"
  "ios/MimiRemote/Tests/MimiRemoteTests/ConversationSessionStoreTests.swift|testLateGitStatusFromPreviousHostCannotOverwriteCurrentHostState"
)

for test_entry in "${critical_swift_tests[@]}"; do
  test_file="${test_entry%%|*}"
  test_name="${test_entry#*|}"
  [[ -f "$test_file" ]] || fail "测试源码不存在：${test_file}。"
  grep -Fq "func ${test_name}(" "$test_file" \
    || fail "${test_file} 缺少 ${test_name}。"
  grep -Fq -- "-only-testing:MimiRemoteTests/ConversationDataFlowTests/${test_name}" "$runner" \
    || fail "${runner} 未选择 ${test_name}。"
  grep -Fq "$test_name" "$map_doc" \
    || fail "${map_doc} 未记录 ${test_name}。"
done

# 上面的映射只钉住高价值用例；下面的完整性检查覆盖全部测试类：每个 XCTestCase 类都要
# 归属 PR 集合或每晚集合，方法级 selector 与隔离条目必须指向现存方法（#741）。
bash ./scripts/check-ios-test-selectors.sh
grep -Fq 'bash ./scripts/check-ios-test-selectors.sh' .github/workflows/ios-ci.yml \
  || fail "iOS CI 没有在回归前执行 selector 完整性检查。"
grep -Fq 'ios-test-inventory.py" skip-args' "$runner" \
  || fail "iOS runner 没有跳过隔离清单中的用例。"
full_workflow=".github/workflows/ios-full-tests.yml"
[[ -f "$full_workflow" ]] || fail "缺少全量 XCTest 工作流 ${full_workflow}。"
grep -Fq 'workflow_dispatch:' "$full_workflow" && grep -Fq 'workflow_call:' "$full_workflow" \
  || fail "全量 XCTest 工作流必须保留 workflow_call 与 workflow_dispatch。"
grep -Fq 'bash ./scripts/test-ios-full-suite.sh' "$full_workflow" \
  || fail "全量 XCTest 工作流没有调用 test-ios-full-suite.sh。"
[[ -f "scripts/ci-apple-daily-full.py" ]] \
  && grep -Fq 'test-ios-full-suite.sh' scripts/ci-apple-daily-full.py \
  || fail "缺少 Studio 每日全量入口 scripts/ci-apple-daily-full.py。"
grep -Fq 'runs-on: macos-26' "$full_workflow" \
  || fail "全量 XCTest 必须与 PR 回归使用同一 macOS runner 镜像。"
# 快照基线以每晚任务的 Simulator 为准；它与 PR 回归的 runtime 一旦分叉，两边会互相判红。
setup=".github/actions/setup-ios-simulator/action.yml"
[[ "$(grep -Fc 'uses: ./.github/actions/setup-ios-simulator' .github/workflows/ios-ci.yml)" == 2 ]] \
  && grep -Fq 'uses: ./.github/actions/setup-ios-simulator' "$full_workflow" \
  && grep -Fq 'com.apple.CoreSimulator.SimRuntime.iOS-26-2' "$setup" \
  && grep -Fq 'iPad Pro 13-inch (M5)' "$setup" \
  || fail "PR 与全量必须共用固定 M5 Simulator。"
for selector in ConversationImageRecoveryUITests DesktopQueueUITests; do
  grep -Fq -- "-only-testing:MimiRemoteUITests/$selector" .github/workflows/ios-ci.yml \
    || fail "缺少 UI 回归 $selector。"
done
for suite in core ui; do
  grep -Fq "ios-test-inventory.py verify-pr $suite" .github/workflows/ios-ci.yml \
    || fail "缺少 PR $suite 执行数核对。"
done
if grep -Fq "hashFiles('experiments/tailcat" "$setup" .github/workflows/ios-ci.yml; then
  fail "Tailcat 缓存键不得递归扫描工作区。"
fi

grep -Fq 'bash ./scripts/check-critical-regressions.sh' scripts/check-pr-gate.sh \
  || fail "PR Gate 自检没有调用关键链路映射检查。"
scope_paths="$(mktemp)"
trap 'rm -f "$scope_paths"' EXIT
printf '%s\0' scripts/test-conversation-regressions.sh > "$scope_paths"
regression_scope="$(bash scripts/ci-pr-scope.sh --paths-file "$scope_paths")"
for lane in go ios; do
  grep -Fxq "$lane=true" <<<"$regression_scope" || fail "关键链路 runner 缺少 $lane 检查。"
done

echo "关键链路回归映射检查通过：12 类风险、4 个 Go 包、3 组托管订阅测试、${#harness_native_test_groups[@]} 组原生 Harness 测试和 ${#critical_swift_tests[@]} 个高价值 iOS 测试均已接入。"
