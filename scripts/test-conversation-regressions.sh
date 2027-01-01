#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

usage() {
  cat <<'EOF'
用法：
  bash ./scripts/test-conversation-regressions.sh [--ios-only [--core-only]] [--result-dir <目录>]

默认执行 Go 与 iOS 关键链路回归。--ios-only 供已经由独立 Go 验证覆盖的
iOS CI / full 验证使用，只跳过 Go 阶段，不改变任何 XCTest selector。

--core-only 仅与 --ios-only 配合，CI 将桌面排队回归交给并行的 UI 任务。
默认成功后仅清理本次自动创建的临时结果目录；失败或取消时保留并输出位置。
--result-dir 将 core.xcresult 保存到指定目录，无论结果如何都保留，不覆盖已有结果包。
EOF
}

ios_only=false
core_only=false
result_dir=""
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --ios-only)
      ios_only=true
      shift
      ;;
    --core-only)
      core_only=true
      shift
      ;;
    --result-dir)
      [[ "$#" -ge 2 && -n "$2" ]] || { echo "--result-dir 缺少目录。" >&2; exit 2; }
      result_dir="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "不支持的参数：$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "$core_only" == true && "$ios_only" != true ]]; then
  echo "--core-only 需要 --ios-only。" >&2
  exit 2
fi

if [[ "$ios_only" == false ]]; then
  echo "==> Go unit and gateway integration regressions"
  if command -v go >/dev/null 2>&1; then
    go_bin="$(command -v go)"
  elif [[ -x /usr/local/go/bin/go ]]; then
    # 从 Xcode/Codex 启动的非交互 shell 可能没有加载 /usr/local/go/bin。
    go_bin="/usr/local/go/bin/go"
  else
    echo "未找到 Go，请安装 Go 或将 go 加入 PATH" >&2
    exit 1
  fi
  "$go_bin" test \
    ./internal/auth \
    ./internal/config \
    ./internal/appserver \
    ./internal/httpapi \
    -count=1
fi

echo "==> iOS conversation regressions"
# 这些测试组覆盖 Mimi Remote 对话请求链路和发布安全边界：
# - A2UISDKSmokeTests、A2UIFormValidatorTests、A2UIFormStateAndReviewTests、A2UIVisualTests、A2UIIntegrationTests：官方 Google A2UI Swift SDK 严格模式解析、
#   P0.2 6 控件白名单校验、视觉扩展目录、多卡隔离、三路语义合并、冻结快照草稿追加与 P0.3 网关授权端到端集成。
# - AgentAPIClientRequestTests：全部 REST 调用的路径、方法、鉴权、JSON 字段和超时契约。
# - DotConversationTests：订阅状态、草稿保护、超时重试与延迟回复关联。
# - CameraAttachmentTests：相机可用性、权限恢复和现有图片压缩上限。
# - CodexAppServerProtocolTests：JSON-RPC payload、collaborationMode、目标/steer 协议。
# - CodexAppServerBufferedReplayTests、CodexAppServerHistoryFeedbackTests：恢复窗口只落最终状态，
#   同时保留完成内容、游标确认和当前回合的反馈语义（#900）。
# - NativePromptSuggestionTests：原生建议的轮次/连接隔离、草稿保护和显式接受。
# - ComposerAutocompleteTests：输入框 `/` 命令与 `$` 技能补全的触发、替换范围和排序。
# - ComposerCapsuleTests：模型缩写、权限风险、实时转写操作与小屏触控区域。
# - ComposerMetadataBudgetTests：输入框组合类型的嵌套层数与值大小，防止真机打开会话时主线程栈溢出（#852）。
# - ComposerTouchTargetSourceTests：44pt 按钮 label 必须声明 contentShape/background 或使用系统画底样式，防止图标字形缩水命中区。
# - ClaudeSlashCommandCatalogTests：Claude 会话 `/` 菜单命令目录的解析、请求与按键缓存。
# - ClaudeReplayCursorTests：Claude 常驻会话按已完成条目推进重连游标，长回合重开不再整轮重放（#873）。
# - ConversationDataFlowTests 的精确方法：只保留配对后的会话、流式事件、恢复、
#   exactly-once、审批/中断、Host 隔离和 fake smoke；其余大集合不无条件进入 PR Gate。
# - QueuedSessionBackgroundDispatchTests：离开会话后排队消息的后台连接，覆盖重连退避与停止、
#   错误只归属原会话和各 Runtime 的离开监听。
# - FileAttachmentModelsTests：文件上传、capability 状态矩阵、内部上下文编解码和旧服务端兼容。
# - ConversationTimelineProviderPresentationTests：Codex/Claude 默认与详细记录投影、锚点和全文入口。
# - ConversationScrollStabilityTests：首屏可读交接、手势取消、阅读锚点和显式回到底部。
# - ConversationTimelineRuntimeRegressionTests：原生 List 在 Codex/Claude/DeepSeek 更新及历史前插后的视口。
# - ConversationTurnHintTests：Claude Desktop 提示解析、历史/直播一致性与按钮目标失效边界。
# - SessionListLifecycleCoordinatorTests：滚动冻结、idle 重排和完成/失败 Haptic exactly-once。
# - SessionListPresentationTests：会话摘要、分支身份、时间格式和紧凑行数策略。
# - ConversationSnapshotTests：用户气泡/助手文档流、复杂 Markdown、图片和活动行的关键视觉回归。
# - 窄屏搜索与展开的父子行：真实底栏、几何图形、连接线和未读点不能由品牌图标用例代替。
# - ConversationQuestionReplyTests：Desktop 异步提问答复的结构化投影，以及实时、重进和分页历史的一致顺序。
# - MarkdownRenderingTests：proposed_plan 流式和完整渲染。
# - TurnFileChangesSummaryTests：回合末尾改动汇总、去重、旧数据兼容与 unified diff 解析（#1601）。
# - HTMLArtifactTests / CodexHTMLAccessTests：正文预览位置、受限读取、图文引用和草稿隔离。
# - ConversationImageGalleryTests：多图画廊收集、下拉返回手势判定、预览文件缓存隔离与视图承载。
# - PairingLinkTests：Endpoint allowlist、ATS 传输策略、Host capability 隔离和 stale lease。
# - ExternalPairingLinkTests：外部配对回传、取消和同路由重复打开时的反馈所有权。
# - PairingErrorMapperTests：首次引导 v1 配对错误契约、媒体类型主版本校验与公开字段边界。
# - HostSwitchSlowHandshakeTests：一台电脑握手挂起时可改选或取消，连续切换可用，提交后的请求不继承预热剩余时间（#801）。
# - DoctorDiagnosticsTests：结构化 Doctor 响应、HTTP 错误和向后兼容。
# - ProtocolContractTests：iOS/agentd 当前、上一版和明确不兼容的版本窗口。
# - ConnectionStatusReconciliationTests 的预检取消场景：保留当前电脑已收到的明确凭据拒绝。
# - ConnectionSettingsSnapshotTests 的首启页：固定环境检查常显购买入口在紧凑、宽屏和深色下的布局。
# - ManagedConnectionEntitlementStoreTests、ManagedConnectionEntitlementAPIClientTests、
#   ManagedConnectionStoreKitClientTests：订阅状态机、服务端授权契约和 StoreKit 适配。
# - ManagedConnectionDeviceStoreTests：切换权益时清空旧设备，隔离在途请求。
# - LocalizationTests：日常单次 XCTest 内覆盖双语资源和 App 内显式语言切换。
# - SwarmMemberPresentationTests：agy /swarm 成员昵称、审批归属与五态判定（#1420）。
# - RuntimeRouteRetentionTests：回前台重建 bundle 后会话仍走所属 Runtime，重新授权不为别的 Runtime 翻列表（#784）。
# - LocalCompletionSupersededTests：本地完成标记只挡落后快照，电脑端开始的新一轮能恢复进行中并让发送排队（#805）。
# - ForegroundRecoveryHistoryOrderingTests：回前台时当前会话的恢复历史与列表刷新并行，列表慢或失败不拖住它，
#   状态点读仍在列表落地之后（#790）。
# - ThreadGoalCapabilityTests：目标任务按通道声明的 thread/goal/* 能力使用，Claude 不发也不显示（#791）。
# - CodexTurnInterruptBeforeStartTests：turn/start 响应后、turn/started 前的停止等回合开始后重发，
#   不把这段窗口里的 no active turn 当成已停止（#808）。
# - NotificationTitleCacheTests、NotificationContentRewriterTests：会话标题的 App Group 本地缓存，
#   以及通知扩展只用该缓存在设备上改写锁屏文案、缓存缺失时退回通用文案。
# - RuntimeCatalogRefreshTests：Runtime 探测失败不撤下可用通道、选择器重探，以及模型目录缺席 Runtime 的补齐（#777/#778）。
# - WorkbenchLayoutModeCommitTests：iPad 旋转跨 860pt 时换树等系统尺寸过渡结束，
#   以及输入框焦点、面板跨换树交接（#755）。
# - WorkbenchShellMetadataBudgetTests：工作台壳层布局分支与会话详情的组合类型大小和嵌套层数，
#   防止 iPad 宽屏打开会话时壳层占满真机主线程栈（#865）。
#
# 每个测试类必须整类出现在下面的 selector 里，或登记在 config/ios-tests/nightly-classes.txt
# 由每晚全量任务执行；scripts/check-ios-test-selectors.sh 校验类名、方法与归属。
# config/ios-tests/quarantine.tsv 中隔离的单个用例在这里同样跳过。
quarantine_output="$(python3 "$ROOT_DIR/scripts/ios-test-inventory.py" skip-args)"
quarantine_skip_args=()
while IFS= read -r skip_arg; do
  if [[ -n "$skip_arg" ]]; then
    quarantine_skip_args+=("$skip_arg")
  fi
done <<<"$quarantine_output"
owns_result_dir=false
if [[ -z "$result_dir" ]]; then
  result_dir="$(mktemp -d "${TMPDIR:-/tmp}/mimi-conversation-tests.XXXXXX")"
  owns_result_dir=true
else
  mkdir -p -- "$result_dir"
fi
test_result_bundle="$result_dir/core.xcresult"
ui_result_bundle="$result_dir/writer-conflict-shared-guide-ui.xcresult"
for existing_bundle in "$test_result_bundle" "$ui_result_bundle"; do
  [[ ! -e "$existing_bundle" && ! -L "$existing_bundle" ]] || {
    echo "结果目录里已有 ${existing_bundle}，请换一个空目录。" >&2
    exit 2
  }
done

finish_results() {
  local exit_status=$?
  trap - EXIT
  if [[ "$owns_result_dir" == true && "$exit_status" -eq 0 ]]; then
    # 只删除本次 mktemp 返回的目录，绝不扫描旧结果或回收调用方指定的目录。
    if rm -rf -- "$result_dir"; then
      echo "成功结果已清理：$result_dir"
    else
      echo "结果目录清理失败，请检查：$result_dir" >&2
    fi
  else
    echo "结果目录已保留：$result_dir"
  fi
  exit "$exit_status"
}
trap finish_results EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
test_status=0
bash "$ROOT_DIR/scripts/ios-dev.sh" test \
  -quiet \
  -resultBundlePath "$test_result_bundle" \
  -collect-test-diagnostics never \
  -testLanguage zh-Hans \
  -testRegion CN \
  ${quarantine_skip_args[@]+"${quarantine_skip_args[@]}"} \
  -only-testing:MimiRemoteTests/A2UISDKSmokeTests \
  -only-testing:MimiRemoteTests/A2UIFormValidatorTests \
  -only-testing:MimiRemoteTests/A2UIFormStateAndReviewTests \
  -only-testing:MimiRemoteTests/A2UIVisualTests \
  -only-testing:MimiRemoteTests/A2UIIntegrationTests \
  -only-testing:MimiRemoteTests/SessionLibraryScopeTests \
  -only-testing:MimiRemoteTests/AgentAPIClientRequestTests \
  -only-testing:MimiRemoteTests/CameraAttachmentTests \
  -only-testing:MimiRemoteTests/CodexAppServerProtocolTests \
  -only-testing:MimiRemoteTests/CodexAppServerBufferedReplayTests \
  -only-testing:MimiRemoteTests/CodexAppServerHistoryFeedbackTests \
  -only-testing:MimiRemoteTests/NativePromptSuggestionTests \
  -only-testing:MimiRemoteTests/ComposerAutocompleteTests \
  -only-testing:MimiRemoteTests/ComposerCapsuleTests \
  -only-testing:MimiRemoteTests/ComposerMetadataBudgetTests \
  -only-testing:MimiRemoteTests/ComposerTouchTargetSourceTests \
  -only-testing:MimiRemoteTests/WorkbenchShellMetadataBudgetTests \
  -only-testing:MimiRemoteTests/ClaudeSlashCommandCatalogTests \
  -only-testing:MimiRemoteTests/ClaudeSkillCatalogTests \
  -only-testing:MimiRemoteTests/DeepSeekComposerPolicyTests \
  -only-testing:MimiRemoteTests/RuntimeCatalogRefreshTests \
  -only-testing:MimiRemoteTests/DeepSeekSearchRoutingTests \
  -only-testing:MimiRemoteTests/DeepSeekRuntimePresentationTests \
  -only-testing:MimiRemoteTests/DefaultModelDisplayTests \
  -only-testing:MimiRemoteTests/HarnessNativeRoutingSeamTests \
  -only-testing:MimiRemoteTests/SessionObservationLeaseTests \
  -only-testing:MimiRemoteTests/HarnessTransportTests \
  -only-testing:MimiRemoteTests/HarnessSessionDirectoryTests \
  -only-testing:MimiRemoteTests/HarnessDirectoryWiringTests \
  -only-testing:MimiRemoteTests/HarnessSessionJournalTests \
  -only-testing:MimiRemoteTests/HarnessSubmissionControllerTests \
  -only-testing:MimiRemoteTests/HarnessPresentationProjectorTests \
  -only-testing:MimiRemoteTests/HarnessInterruptedSettlementTests \
  -only-testing:MimiRemoteTests/HarnessTurnFailureSettlementTests \
  -only-testing:MimiRemoteTests/HarnessEventClientTests \
  -only-testing:MimiRemoteTests/HarnessStreamReconnectTests \
  -only-testing:MimiRemoteTests/HarnessSnapshotBaselineTests \
  -only-testing:MimiRemoteTests/HarnessSnapshotReplayTests \
  -only-testing:MimiRemoteTests/HarnessInteractionStoreTests \
  -only-testing:MimiRemoteTests/HarnessRecoveryCoordinatorTests \
  -only-testing:MimiRemoteTests/HarnessHostEventObserverTests \
  -only-testing:MimiRemoteTests/HarnessHistoryPageTests \
  -only-testing:MimiRemoteTests/HarnessMemberReaderTests \
  -only-testing:MimiRemoteTests/ConversationHistoryContinuityTests \
  -only-testing:MimiRemoteTests/HistoryPolicyClassificationTests \
  -only-testing:MimiRemoteTests/ClaudeTakeoverTests \
  -only-testing:MimiRemoteTests/ExternalComputerLiveSyncTests \
  -only-testing:MimiRemoteTests/ClaudeReplayCursorTests \
  -only-testing:MimiRemoteTests/AgyReplayRecoveryTests \
  -only-testing:MimiRemoteTests/AgyReplayReadConnectionTests \
  -only-testing:MimiRemoteTests/ConnectionProfileRouteTests/testVerifiedHostActivationCanUseNativeAssistantWhenAgyIsFull \
  -only-testing:MimiRemoteTests/ConnectionProfileRouteTests/testHostActivationRequiresWorkingAlternativeAfterAgyFailure \
  -only-testing:MimiRemoteTests/ConnectionProfileRouteTests/testHostActivationInitializesAvailableClaudeAfterAgyFailure \
  -only-testing:MimiRemoteTests/ConnectionProfileRouteTests/testHostActivationUsesProviderWhenLegacyClaudeChannelHasOpaqueID \
  -only-testing:MimiRemoteTests/ConnectionProfileRouteTests/testAgyOnlyHostCannotClaimAReadyAlternative \
  -only-testing:MimiRemoteTests/ConnectionProfileRouteTests/testManualTestPreservesVerifiedHostAndKeepsAgyGatewayDiagnostic \
  -only-testing:MimiRemoteTests/ConnectionProfileRouteTests/testSpeedTestUsesActiveDNSAndRetainsTheVerifiedHostWhenAgyIsFull \
  -only-testing:MimiRemoteTests/ConnectionProfileRouteTests/testRetryReadsFreshAgyConfigOnCommittedWarmConnection \
  -only-testing:MimiRemoteTests/ConnectionProfileRouteTests/testOfflineAgyAndUnavailableNativeDoNotActivateEmptyHost \
  -only-testing:MimiRemoteTests/ConnectionProfileRouteTests/testOfflineAgyWithoutLegacyEnabledFlagRequiresWorkingNative \
  -only-testing:MimiRemoteTests/ConnectionProfileRouteTests/testExplicitlyDisabledAgyDoesNotRequireNativeFallbackProbe \
  -only-testing:MimiRemoteTests/WorkspaceStripPresentationTests/testAgyWorkspaceFailureWithAndWithoutSavedRows \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testAgyHandshakeFailureIsSharedOnlyWithinOneLibraryTraversal \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testAgyScopedRetrySkipsUnrelatedWorkspaceAndGlobalChannels \
  -only-testing:MimiRemoteTests/CodexHistoryStreamingTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCodexAppServerFakeSmokeCoversThreadTurnAndApproval \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCLIUnmaterializedThreadHasEmptyFirstHistoryPage \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCLIEmptyHistoryCompatibilityPreservesOtherErrorsAndOlderPageFailures \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCLICrossRepositoryApprovalSupportsOnceAndDeclineWithNumericRequestID \
  -only-testing:MimiRemoteTests/NewSessionBufferedReplyTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSessionStoreConsumesDirectAppServerEventsWithoutMobileProtocolConversion \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSharedLocalOpeningIdleThreadResumesToValidateWriter \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testDesktopQueueSendsTextOnceWhileAnotherProcessOwnsWriter \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testIdleWriterYieldsOnceAndConfirmsDesktopBeforeSwitchingToQueue \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testIdleWriterRapidSendWaitsForUnsubscribeThenResumesOnce \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testIdleWriterRetriesFailedReleaseAndResumesBeforeCompaction \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testIdleWriterRebindsWhenSharedBackendBecomesActive \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testIdleWriterRecoversWhenListUpdatesBeforeObservation \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSharedSSHOpeningIdleThreadResumesToValidateWriter \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testThreadResumeRestoresPlanModeWithoutWritingSharedMode \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testFailedThreadResumeDoesNotPublishCollaborationMode \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testResumeModeRequiresMatchingThreadCWD \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSettingsUpdateDuringResumeWinsOverResumeSnapshot \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testMissingNullAndUnknownModesDoNotReplaceAuthoritativeMode \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSessionStorePublishesAuthoritativeCollaborationModePerSession \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testAuthoritativeCollaborationModeDoesNotOverrideActiveComposerChoice \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSubmittedPlanResetIgnoresCachedModeUntilCurrentSessionChanges \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testAcceptedPlanSendSuppressesSubmittedModeBeforeSettingsEcho \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testPartialAnswerAllowsMoreItemsUntilTurnCompleted \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testAgentMessageWithoutPhaseKeepsLegacyMessageProjection \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testAppServerAutomaticRetryPreservesTurnAndPendingInteractionUntilTerminalError \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testDirectIdleHistorySessionSendsThroughResumePath \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testActiveTurnConflictKeepsSessionAndPendingInputAlive \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testBootstrapHonorsThreadListRetryAfterBeforeRetrying \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testWorkspaceManualRefreshWaitsOutCooldownAndFetchesFreshPage \
  -only-testing:MimiRemoteTests/DesktopQueueStoreTests \
  -only-testing:MimiRemoteTests/DesktopHandoffRuntimeTests \
  -only-testing:MimiRemoteTests/DotConversationTests \
  -only-testing:MimiRemoteTests/ForkOnWriterConflictProtocolTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSteerTurnSurvivesLastObserverLeavingWhileThreadResumeIsPending \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStartTurnSurvivesLastObserverLeavingWhileThreadResumeIsPending \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStartTurnSurvivesLastObserverLeavingWhileTurnStartAcknowledgementIsPending \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStartTurnDeferredUnsubscribeDoesNotOverrideObserverReentry \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStartTurnDoesNotRetryAfterConnectionDropsDuringThreadResume \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testRunningQueuedSendDuringModelLookupSurvivesReturnToList \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testLocalDraftSendSurvivesDiscardAndKeepsNewDraftSelectedAfterCreateACK \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testContinuationCreateACKDoesNotReplaceNewSessionSelection \
  -only-testing:MimiRemoteTests/ConversationLiveStatusTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testFirstSendPublishesPreparationBeforeAcknowledgementAndLiveSubscription \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testTargetModelFailureCacheIsPerRuntimeAndCanExpire \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testForcedMenuRefreshSupersedesPendingTargetModelResult \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testConcurrentTargetModelPreparationSharesCatalog \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testLocalCodexDraftDoesNotAdoptClaudeFromPartialModelCatalog \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testDefaultModelResolutionCarriesRuntimeProviderBeforeCreate \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testModelListFailureFallsBackToBuiltInModelBeforeCreate \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testClaudeHistorySessionIgnoresStaleCodexModelSelectionBeforeResume \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testReopenShowsHistoryThenConnectionWithoutInventingNetworkFailure \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testHostChangeDuringModelLookupCancelsCapturedSubmission \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testHostSwitchSettlesPendingGuidanceInOriginalProfile \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCapturedGuidedSendAfterSelectingAnotherSessionUsesBackgroundSocketUntilACK \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testForegroundGuidedSendACKAfterNavigationStillSettlesOriginalEcho \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testReenteringCreatingSessionBlocksSecondSendUntilRemoteIdentityArrives \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testBackgroundGuidanceWriterConflictDoesNotDisableSelectedSession \
  -only-testing:MimiRemoteTests/GuidanceSendLifecycleTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCodexAuthoritativeFirstPageReadsFreshIndexIncludingExternalUnarchive \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCodexAuthoritativeEmptyIndexFallsBackToHistoryScan \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testExternalArchiveDoesNotPermanentlyDisableDirectoryIndex \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCodexContinuationUsesIndexWithoutRepairingFirstPageRows \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCodexGlobalDiscoveryUsesIndexAcrossPages \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCodexGlobalDiscoveryFallsBackWhenIndexUnsupported \
  -only-testing:MimiRemoteTests/SessionStorePublishBudgetTests \
  -only-testing:MimiRemoteTests/ControlledGlobalCursorLifecycleTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testGlobalLibraryPublishesAllRuntimeFirstPagesBeforeBackfill \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testGlobalLibraryFirstPageFailureDoesNotBlockOtherRuntimeFirstPages \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testGlobalLibrarySkipKeepsNativeRowsAndHealthyHostObservation \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testScanFallbackContinuationKeepsItsQueryModeForDirectoryAndGlobalLists \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testGlobalIndexRepairsKnownMissingSessionsAcrossFilteredAndCompletePages \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCodexAppServerSessionRuntimeReconnectsAfterTransportReceiveFailure \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testDirectRuntimeKeepsStaleReplayedServerRequestSilentOnIdleThread \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testTurnInterruptAcknowledgementPollsUntilAuthoritativeTerminalTurn \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testTargetedInterruptRecoveryWorksWithoutCachedActiveTurnAndProtectsNewerTurn \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStaleInterruptRealRuntimeDispatchesQueuedTurnAfterResume \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStaleInterruptRuntimeClearsPendingReplayAndRejectsLateRequests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStaleInterruptRuntimePreservesSupersedingTurn \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testNonStaleInterruptRuntimeFailureKeepsActiveTurn \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testLateInterruptFailuresDoNotReplaceNewerTurnStopFeedback \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCurrentAndThreadLevelInterruptFailuresStillReportRejection \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStaleStopRealAPIClientsCloseRuntimeWithoutReleasingNextTurn \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStaleStopRealAPIClientDoesNotCloseSupersedingTurn \
  -only-testing:MimiRemoteTests/CodexTurnInterruptBeforeStartTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testTerminalStreamStoreSeparatesSameSessionAcrossHostScopes \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testConversationStoreScopesSameSessionAndDelayedDeltaByProfile \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testWebSocketFailureAutoReconnectsWithLatestReplayWatermark \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStaleWebSocketStatusDoesNotRetireCurrentReconnect \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testOfflineSuspendsReconnectAndPreservesSessionQueueAndMessages \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testNetworkRecoveryReconnectsExactlyOnce \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCredentialTerminalStatusStopsReconnectAndPreservesLocalSessionState \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testRecoveryGenerationFailureDoesNotReuseOlderFullSnapshot \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testRecoveryForceLoadReplacesOlderReuseRecentRequest \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testRunningQueuedDeliverySendsOneMessageAfterEachCompletedTurn \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testRunningQueueDoesNotDispatchMerelyBecauseWebSocketReconnected \
  -only-testing:MimiRemoteTests/QueuedTurnActiveTurnGapTests \
  -only-testing:MimiRemoteTests/QueuedSessionBackgroundDispatchTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testFailedRunningMessageRetryReusesClientMessageID \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testRunningSendFailureNoRolloutFoundMarksLocalEchoFailedAndRetainsRetryPayload \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testApprovalDecisionSendsThroughCurrentWebSocket \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testParentApprovalCardsRespectControlFailuresAndIndependentRequests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSwarmApprovalsKeepOriginalCoordinatorAndIndependentQueues \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSwarmMemberCannotFallThroughToAnUnrelatedRuntime \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testClaudeMemberHandleCannotOpenAnIndependentSession \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testClaudeApprovalsKeepOriginalCoordinatorAndIndependentQueues \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testChildTicketRespondsOnceToOriginalRPCAndExpiresWithConnection \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testRelatedReadCannotSwapAnotherChildOrReopenAfterDismissal \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testReconnectedParentRequiresFreshOwnershipAndReissuesOneTicket \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testParentSeesPendingQuestionWithoutCopyingPrivateFormOrOverridingExecution \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSecondChildApprovalSurvivesPreviousResolutionAndSparseRefresh \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testBatchCatalogKeepsOrderAndTerminalStatusOnApprovalClear \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testContextStoreKeepsSubagentApprovalCopyOnParentCatalog \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testContextStorePrefersIncomingSubagentApprovalOverCachedCopy \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testDuplicateMemberUpdatesDoNotPublishAndOldHistoryCannotReopenTerminal \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testChildOwnedHistoryTurnsFiltersOnlyProvablyInheritedSubagentPrefix \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testWorkbenchNavigationPushesSubagentWhileKeepingParentSelected \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testClaudeToolRequestUserInputRegistersLookupKeysForSubmit \
  -only-testing:MimiRemoteTests/LockScreenApprovalTests \
  -only-testing:MimiRemoteTests/PushSourceRegistryTests \
  -only-testing:MimiRemoteTests/MessageNotificationTests \
  -only-testing:MimiRemoteTests/LockScreenApprovalRoutingTests \
  -only-testing:MimiRemoteTests/NotificationRoutingGateTests \
  -only-testing:MimiRemoteTests/NotificationRouteResolutionTests \
  -only-testing:MimiRemoteTests/RuntimeRouteRetentionTests \
  -only-testing:MimiRemoteTests/ForegroundRecoveryHistoryOrderingTests \
  -only-testing:MimiRemoteTests/ThreadGoalCapabilityTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testCompletionAwaitingReducerDoesNotOverwriteNewerActiveTurn \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testPagedHistoryRetainsInvisibleTurnStatesForCompletionRecovery \
  -only-testing:MimiRemoteTests/NotificationTitleCacheTests \
  -only-testing:MimiRemoteTests/NotificationContentRewriterTests \
  -only-testing:MimiRemoteTests/WorkbenchLayoutModeCommitTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSessionStoreReplaysDirectAppServerEventStreamFixture \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testSessionStoreSendsUserInputAnswersThroughExistingSocket \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testRunningTurnLifecycleKeepsEchoAndFinalAssistantStable \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testWorkbenchRestorationRouteRejectsSnapshotFromDifferentEndpoint \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testColdStartResolvedCandidateCannotCommitAfterUserSelectsAnotherSession \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testLateGitStatusFromPreviousHostCannotOverwriteCurrentHostState \
  -only-testing:MimiRemoteTests/WorkspaceGitStoreTests \
  -only-testing:MimiRemoteTests/WorkspaceGitSummaryTests \
  -only-testing:MimiRemoteTests/WorkspaceHostBoundaryTests \
  -only-testing:MimiRemoteTests/WorktreeHandoffCancellationTests \
  -only-testing:MimiRemoteTests/CodexSessionStateTests \
  -only-testing:MimiRemoteTests/SessionArchiveReconciliationTests \
  -only-testing:MimiRemoteTests/SessionConnectionRecoveryUXTests \
  -only-testing:MimiRemoteTests/LocalCompletionSupersededTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testManualWorkspaceRefreshRestartsFromFirstCursor \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testManualSessionLibraryRefreshRestartsDirectoryPageFromFirstCursor \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testWorkspacePageDropsLocallyArchivedCacheWhileKeepingProtectedRows \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testManualRestartStopsContinuationAfterCurrentNetworkPage \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testConcurrentManualRestartsShareFirstPageAndLineage \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testRestartedFirstPageRejectsOldLineageEvenWhenCursorMatches \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testArchiveFailureRollsBackPinnedStateOrderingAndPreservesProjections \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testUnarchiveFailureRollsBackToArchivedVisibility \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testArchivePendingSuppressesDuplicateButAllowsDifferentSessionsConcurrently \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testArchivePendingPreferenceSaveAndRestartKeepCommittedStateUntilSuccess \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testConnectionClearKeepsArchivePendingAndStaleHostFailureRollsBackPersistedProfile \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStaleHostArchiveSuccessKeepsOldProfileCommitAndDoesNotPolluteCurrentProfile \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testStaleInstallationArchiveFailureRollsBackProfileStateWithoutCurrentHostError \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testArchiveLateSuccessAfterSwitchingBackRestoresMemoryAndDurableState \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testDeletedProfileIgnoresLateArchiveSuccessWithoutResurrectingPreferences \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testArchiveOldTokenCannotClearNewPendingAndPendingArchiveBlocksPin \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testArchivedSessionMustUnarchiveRemotelyBeforePinning \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testMarkHistorySessionUnreadKeepsCompletionObservationPersisted \
  -only-testing:MimiRemoteTests/WorkspaceStripPresentationTests/testWorkspaceRuntimeSettingsTitlesCoverAllChoices \
  -only-testing:MimiRemoteTests/WorkspaceStripPresentationTests/testWidePadSidebarSwitchesDirectoryScopeWithoutChangingRuntimePreferences \
  -only-testing:MimiRemoteTests/WorkspacePullRefreshTests \
  -only-testing:MimiRemoteTests/WorkspaceMergedSessionEngineTests \
  -only-testing:MimiRemoteTests/WorkspaceSwipePerfDiagnosticsTests \
  -only-testing:MimiRemoteTests/WorkspaceSwipePerfAttributionTests \
  -only-testing:MimiRemoteTests/ConversationTimelineProviderPresentationTests \
  -only-testing:MimiRemoteTests/ConversationActivityDetailProjectionTests \
  -only-testing:MimiRemoteTests/ConversationScrollStabilityTests \
  -only-testing:MimiRemoteTests/ConversationTimelineRuntimeRegressionTests \
  -only-testing:MimiRemoteTests/ConversationTurnHintTests \
  -only-testing:MimiRemoteTests/SessionListLifecycleCoordinatorTests \
  -only-testing:MimiRemoteTests/SessionListPresentationTests \
  -only-testing:MimiRemoteTests/TokenUsageCardSnapshotTests \
  -only-testing:MimiRemoteTests/FileAttachmentModelsTests \
  -only-testing:MimiRemoteTests/ComposerClipboardImageTests/testMountedAnnotationPreservesStrokeAlignmentWhenViewportResizes \
  -only-testing:MimiRemoteTests/ConversationSnapshotTests/testConversationBubbleAlignment \
  -only-testing:MimiRemoteTests/ConversationSnapshotTests/testDefaultDarkConversationPalette \
  -only-testing:MimiRemoteTests/ConversationSnapshotTests/testEmptyConversationShowsCurrentDirectoryAcrossAppearances \
  -only-testing:MimiRemoteTests/ConversationSnapshotTests/testRichMarkdownConversationRendering \
  -only-testing:MimiRemoteTests/ConversationSnapshotTests/testMixedActivityAndImageConversationRendering \
  -only-testing:MimiRemoteTests/ConversationSnapshotTests/testSingleImageMediaCardAlignmentAcrossLayouts \
  -only-testing:MimiRemoteTests/ConversationSnapshotTests/testUnavailableUserImageGalleryRemainsLegibleInLightTheme \
  -only-testing:MimiRemoteTests/ConversationSnapshotTests/testSessionRuntimeIconsInPhoneConversationRows \
  -only-testing:MimiRemoteTests/ConversationSnapshotTests/testNarrowPhoneSearchKeepsClearAndFilterActions \
  -only-testing:MimiRemoteTests/SessionHierarchySnapshotTests/testExpandedHierarchyOnPhoneWidth \
  -only-testing:MimiRemoteTests/ConversationSnapshotTests/testProjectSessionDashboard \
  -only-testing:MimiRemoteTests/ConversationSnapshotTests/testCommentaryAndTrailingActivitiesRendering \
  -only-testing:MimiRemoteTests/ConversationQuestionReplyTests \
  -only-testing:MimiRemoteTests/ConversationTimelineProviderPresentationSnapshotTests \
  -only-testing:MimiRemoteTests/MarkdownRenderingTests \
  -only-testing:MimiRemoteTests/TurnFileChangesSummaryTests \
  -only-testing:MimiRemoteTests/HTMLArtifactTests \
  -only-testing:MimiRemoteTests/CodexHTMLAccessTests \
  -only-testing:MimiRemoteTests/ConversationImageGalleryTests \
  -only-testing:MimiRemoteTests/MessageTextSelectionTests \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testLongHistoryFirstPresentationAndCachedReopenForBothProviders \
  -only-testing:MimiRemoteTests/ConversationDataFlowTests/testLongProseHistoryFirstPresentationAndCachedReopenForBothProviders \
  -only-testing:MimiRemoteTests/PairingLinkTests \
  -only-testing:MimiRemoteTests/ExternalPairingLinkTests \
  -only-testing:MimiRemoteTests/PairingErrorMapperTests \
  -only-testing:MimiRemoteTests/HostInstallationSetupTests \
  -only-testing:MimiRemoteTests/HostSwitchSlowHandshakeTests \
  -only-testing:MimiRemoteTests/SessionIndexDiskCacheTests \
  -only-testing:MimiRemoteTests/TailcatExperimentRoutingTests \
  -only-testing:MimiRemoteTests/TailcatLocalEndpointProbeTests \
  -only-testing:MimiRemoteTests/TransportStabilityRecoveryTests \
  -only-testing:MimiRemoteTests/DoctorDiagnosticsTests \
  -only-testing:MimiRemoteTests/ProtocolContractTests \
  -only-testing:MimiRemoteTests/ManagedNodeOwnershipTests \
  -only-testing:MimiRemoteTests/ConnectionStatusReconciliationTests/testCancelledIPFallbackPreservesConfiguredDNSCredentialRejection \
  -only-testing:MimiRemoteTests/ConnectionStatusReconciliationTests/testPreflightTaskCancellationPreservesCurrentDNSCredentialRejection \
  -only-testing:MimiRemoteTests/ConnectionSettingsSnapshotTests/testUnconfiguredConnectionSettingsOnCompactWidth \
  -only-testing:MimiRemoteTests/ConnectionSettingsSnapshotTests/testUnconfiguredConnectionSettingsOnWideWidth \
  -only-testing:MimiRemoteTests/ConnectionSettingsSnapshotTests/testUnconfiguredConnectionSettingsOnWideWidthInDarkAppearance \
  -only-testing:MimiRemoteTests/ManagedConnectionEntitlementStoreTests \
  -only-testing:MimiRemoteTests/ManagedConnectionDeviceStoreTests/testChangingEntitlementClearsDevicesEvenWhenReplacementListFails \
  -only-testing:MimiRemoteTests/ManagedConnectionDeviceStoreTests/testPreviousDeviceListCannotBlockOrOverwriteReplacementRefresh \
  -only-testing:MimiRemoteTests/ManagedConnectionEntitlementAPIClientTests \
  -only-testing:MimiRemoteTests/MimiRelayConnectionCheckTests \
  -only-testing:MimiRemoteTests/MimiRelayPresentationTests \
  -only-testing:MimiRemoteTests/ManagedConnectionStoreKitClientTests \
  -only-testing:MimiRemoteTests/TurnProgressTests \
  -only-testing:MimiRemoteTests/SwarmMemberPresentationTests \
  -only-testing:MimiRemoteTests/LocalizationTests || test_status=$?

if [[ "$test_status" -ne 0 && -d "$test_result_bundle" ]]; then
  # quiet 日志可能只列测试名；失败时保留具体断言，诊断失败也不能覆盖原退出码。
  xcrun xcresulttool get test-results summary --path "$test_result_bundle" || true
fi

if [[ "$test_status" -eq 0 && "$core_only" == false ]]; then
  echo "==> iOS desktop queue UI regressions"
  SCHEME=MimiRemotePhysicalUITests bash "$ROOT_DIR/scripts/ios-dev.sh" test \
    -quiet \
    -resultBundlePath "$ui_result_bundle" \
    -collect-test-diagnostics never \
    -testLanguage zh-Hans \
    -testRegion CN \
    -only-testing:MimiRemoteUITests/DesktopQueueUITests || test_status=$?

  if [[ "$test_status" -ne 0 && -d "$ui_result_bundle" ]]; then
    xcrun xcresulttool get test-results summary --path "$ui_result_bundle" || true
  fi
fi
exit "$test_status"
