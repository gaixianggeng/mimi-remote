# 关键用户链路分层回归

## 目标

这份映射把 Mimi Remote 的真实用户风险绑定到稳定、可重复、可诊断的测试层，避免
“iOS 和 `agentd` 各有单测”被误认为已经形成跨边界闭环。PR Gate 只运行能够阻止
数据丢失、状态串线、重复副作用或安全越界的高价值回归。其余 iOS 测试类登记在每晚集合，
由每晚全量 XCTest 任务执行（见下文“测试归属与全量执行”）；真机专项仍在发布前单独验收。

关键链路统一通过：

```bash
bash ./scripts/test-conversation-regressions.sh
```

静态检查不启动 Simulator，可单独运行：

```bash
bash ./scripts/check-critical-regressions.sh
```

全量 `MimiRemoteTests`（含全部视觉快照类）通过下面的入口运行，并按类核对实际执行数：

```bash
bash ./scripts/test-ios-full-suite.sh
```

## 方案

测试按四层组织：

1. **单元层**：状态机、解析/适配、错误分类和安全降级。
2. **契约层**：共享版本 fixture、iOS 请求序列化、Go 路由解析和 app-server
   JSON-RPC 投影必须成对存在。
3. **集成层**：Go 使用 `httptest`、临时 Git 仓库和 fake WebSocket；iOS 使用
   注入式 client/socket/transport，验证恢复代次、Host 隔离和 exactly-once。
4. **端到端 smoke**：只使用进程内 fake/fixture，走完 thread → turn → stream →
   approval/interrupt；不读取真实凭据，不访问外部网络，不用固定 `sleep` 驱动
   runner。

iOS 的关键测试仍由同一次 `xcodebuild` 执行并复用同一台 Simulator。
`ConversationDataFlowTests` 是跨多个 Swift 文件扩展的大集合，因此 PR Gate 使用
精确 method selector，不再无条件运行整个集合。

## 实现

### 风险映射

| ID | 用户风险与触发路径 | 测试层 / 模块 | PR Gate 证据 | 用户影响 |
| --- | --- | --- | --- | --- |
| R1 | 首次安装、配对票据重复兑换/过期边界、安装身份损坏或换 Mac 后仍沿用旧身份 | 单元 + 契约；`internal/auth`、`internal/config`、`PairingLinkTests`、`ProtocolContractTests` | `TestPairingTicketRejectsAtExactExpiryAfterRepeatedValidation`、`TestPairingClaimRejectsInvalidSignatureAndAllowsRepeatedValidClaims`、`TestPairingClaimRejectsExpiredTicketUnderConcurrentRetries`、`TestLoadOrCreateInstallationIDRejectsCorruptionWithoutReplacement`，以及完整 `PairingLinkTests` | 无法配对、连错主机或凭据边界失效 |
| R2 | iOS 请求与 `agentd` 路由、鉴权、版本 header 或 app-server JSON-RPC 字段漂移 | 契约 + 集成；`AgentAPIClientRequestTests`、`CodexAppServerProtocolTests`、`ProtocolContractTests`、`internal/httpapi` | `critical-journey.json` 同时驱动 Go 的 `TestCriticalJourneyFixtureMatchesAgentDGateway` 与 iOS 的 `testCriticalJourneyFixtureMatchesIOSRequestBuilders`；`testSessionStoreConsumesDirectAppServerEventsWithoutMobileProtocolConversion` 验证直连事件不经移动协议二次转换 | 列表、打开、发送或流式事件在升级后静默失效 |
| R3 | WebSocket 断线、前后台切换或网络恢复造成丢事件、重复重连或旧连接抢占 | 状态机 + 集成；iOS connection/runtime | `testWebSocketFailureAutoReconnectsWithLatestReplayWatermark`、`testStaleWebSocketStatusDoesNotRetireCurrentReconnect`、`testOfflineSuspendsReconnectAndPreservesSessionQueueAndMessages`、`testNetworkRecoveryReconnectsExactlyOnce`、`testCredentialTerminalStatusStopsReconnectAndPreservesLocalSessionState`、`testCodexAppServerSessionRuntimeReconnectsAfterTransportReceiveFailure` | 会话卡死、消息丢失或无限重试 |
| R4 | 恢复代次、Host 切换或迟到异步结果覆盖当前会话 | 状态机 + 集成；`SessionStore`、history recovery、Git status | `testTerminalStreamStoreSeparatesSameSessionAcrossHostScopes`、`testRecoveryGenerationFailureDoesNotReuseOlderFullSnapshot`、`testRecoveryForceLoadReplacesOlderReuseRecentRequest`、`testWorkbenchRestorationRouteRejectsSnapshotFromDifferentEndpoint`、`testColdStartResolvedCandidateCannotCommitAfterUserSelectsAnotherSession`、`testLateGitStatusFromPreviousHostCannotOverwriteCurrentHostState` | 看到另一台 Mac 的消息、历史或 Git 状态 |
| R5 | 活跃 turn 的 append/queue/retry 在重连或事件重放后重复发送 | 状态机 + 集成；turn queue、conversation store | `testRunningQueuedDeliverySendsOneMessageAfterEachCompletedTurn`、`testRunningQueueDoesNotDispatchMerelyBecauseWebSocketReconnected`、`testFailedRunningMessageRetryReusesClientMessageID`、`testRunningSendFailureNoRolloutFoundMarksLocalEchoFailedAndRetainsRetryPayload` | 同一提示执行两次，产生重复写入或命令 |
| R6 | 审批、补充输入或中断只完成单向发送，没有以服务端事件收敛；空闲线程中的陈旧或未知重放请求被自动拒绝 | 集成 + fake smoke；approval/user-input/interrupt | `testApprovalDecisionSendsThroughCurrentWebSocket` 同时断言失败保留与 `approvalResolved` 收敛；`testDirectRuntimeKeepsStaleReplayedServerRequestSilentOnIdleThread` 验证空闲线程中的陈旧或未知重放请求保持沉默、不自动拒绝；`testTurnInterruptAcknowledgementPollsUntilAuthoritativeTerminalTurn`、`testTargetedInterruptRecoveryWorksWithoutCachedActiveTurnAndProtectsNewerTurn`、`testSessionStoreSendsUserInputAnswersThroughExistingSocket` | UI 误报已批准/已中断，恢复后丢失待办，或错误拒绝其他入口产生的请求 |
| R7 | 会话列表、打开、turn start/stream/completion 的 happy path 在适配层断裂，或滚动中完成导致 row 跳位和重复反馈 | 契约 + 端到端 fake + UI 状态机；direct app-server runtime、`SessionListLifecycleCoordinatorTests` | `testCodexAppServerFakeSmokeCoversThreadTurnAndApproval`、`testSessionStoreReplaysDirectAppServerEventStreamFixture`、`testRunningTurnLifecycleKeepsEchoAndFinalAssistantStable`，以及完整 `SessionListLifecycleCoordinatorTests` | 用户无法进入会话、发消息、看到最终回答，或列表浏览被实时状态更新打断 |
| R8 | Git/Worktree 接受越界路径、错误清理目标或旧 Host 的迟到结果 | Go 集成 + iOS Host 隔离；`internal/httpapi`、`SessionStore` | `TestGitActionRejectsUnsafeFilePath`、`TestWorktreeDeleteRejectsUnmanagedPath`、`TestWorktreeCleanupRejectsAllBeforeDeletionWhenSelectedStateChanges`、`testLateGitStatusFromPreviousHostCannotOverwriteCurrentHostState` | 修改错误仓库、误删工作区或显示错误发布状态 |
| R9 | 可选能力在依赖失败、本地禁用、旧服务端、未知状态或切换 Host 后仍误走新路径 | 单元 + 契约 + 集成；`internal/config`、`internal/httpapi`、`FileAttachmentModelsTests`、`PairingLinkTests`、`ProtocolContractTests` | `TestFileUploadCapabilityRolloutMatrix`、`testFileUploadCapabilityDecisionMatrixFailsClosed`、`testCapabilityNegotiationIsIsolatedPerHostAndRejectsStaleLease`，以及 `version-unknown-capability.json` 两端兼容验证 | 文件请求错误发往另一台 Mac、禁用失效或依赖异常时继续暴露高风险入口 |
| R10 | 匿名购买、恢复或续期时错误授予未验证交易，前后台并发丢失购买结果，或过期后继续保留服务端授权 | 状态机 + 契约 + StoreKit 适配；`ManagedConnectionEntitlementStoreTests`、`ManagedConnectionEntitlementAPIClientTests`、`ManagedConnectionStoreKitClientTests` | 三组测试完整覆盖购买结果收敛、`currentEntitlements` 恢复、仅手动 `AppStore.sync()`、JWS 请求与响应解析、过期和撤销处理 | 用户已付款但仍显示未订阅，未完成付款获得服务，或订阅失效后授权未撤销 |
| R11 | 原生 Harness 客户端（#498）把上游失败吞成"空列表/空成功"，或原生路径静默回落到旧 Codex 网关，用户看到"没有会话/没有模型"而通道其实根本没通 | 单元 + 契约；`HarnessNativeRoutingSeamTests`、`HarnessTransportTests`、`HarnessSessionDirectoryTests` | 三组测试覆盖：上游失败必须抛出而非返回空；未实现操作保持显式 `notImplemented`；注入 native 后不构造 DeepSeek Codex actor；`HarnessTransportError.shouldReconnect` 只对链路层失败为真；目录解码读 `contracts/harness-native/fixtures/*` 同一份字节 | 真实会话与模型被显示成"不存在"，用户据此误判 Harness 不可用 |
| R12 | 原生 Harness 写路径与交互（#498 H07–H09）：提交结果未知被当成"没执行"而自动重发（一次提交变两次工具执行）；或审批/追问应答被伪造、被页面释放静默丢弃、在过期代次上复用；或应答写出成功即被当成"上游已接受"而提前撤卡 | 单元 + 契约；`HarnessDirectoryWiringTests`、`HarnessSessionJournalTests`、`HarnessSubmissionControllerTests`、`HarnessPresentationProjectorTests`、`HarnessEventClientTests`、`HarnessInteractionStoreTests`、`HarnessRecoveryCoordinatorTests`、`HarnessHostEventObserverTests`、`HarnessHistoryPageTests` | 五组测试覆盖：链路失败必须判 `responseUnknown` 且不重发；`responseUnknown` 映射成 `.uncertain` 而非 `.rejected`；被取消的 attempt 不投影成助手消息；重复持久事件不产生第二条气泡；审批取值域外的结论、伪造的 question/option id 一律拒绝；页面关闭不是应答；撤权不记终态以便重投；**撤卡只认带 eventId 的关联回执，写出成功不算接受**；**未打开会话的审批照样到达且按瀑布 agentId 归属**；**页面断开不退订宿主 `$events`、不关共享连接**；**历史分页要求 throughSeq 取自本次 follow，且游标不跨 runtime 混用** | 用户的一次审批被应用两次；一次授权请求被静默丢弃；或卡片提前消失让用户以为决定已生效 |

### 分层执行

Go 快速层固定禁用缓存：

```bash
go test \
  ./internal/auth \
  ./internal/config \
  ./internal/appserver \
  ./internal/httpapi \
  -count=1
```

- `internal/auth` / `internal/config`：票据、安装身份、损坏、权限和并发首次启动。
- `internal/appserver`：JSON-RPC 解析、server request、错误和 fail-closed 适配。
- `internal/httpapi`：真实 handler、fake upstream、会话授权与恢复、Git/Worktree 临时仓库。

iOS Gate 保留请求、协议、配对和托管订阅整组测试；庞大的 `ConversationDataFlowTests`
只选择映射表中的关键方法。测试失败会直接显示 XCTest class/method；Go 失败会显示
package/test，静态检查则报告缺失的风险 ID、源码方法、runner selector 或 CI scope。

### 测试归属与全量执行

xcodebuild 对不存在的 `-only-testing` 类名或方法会静默执行 0 个用例并报告通过；
多个 `*Tests.swift` 文件又只是 `ConversationDataFlowTests` 的 extension。为了不再出现
“测试写了却从来没跑过”，每个 iOS 测试类都必须明确归属：

- **PR 集合**：`scripts/test-conversation-regressions.sh` 中的 `-only-testing`。整类选择的类
  在每个 PR 上完整执行；只选部分方法的类（`ConversationDataFlowTests`、
  `ConversationSnapshotTests`）其余方法归每晚集合。
- **每晚集合**：`config/ios-tests/nightly-classes.txt`，按真实类名登记所有不在 PR 集合整类执行
  的测试类，包括全部视觉快照类。
- **隔离清单**：`config/ios-tests/quarantine.tsv`，只允许隔离单个方法，每条写明原因、负责人和
  Issue。PR 回归与全量执行都会对这些条目传 `-skip-testing`，修好后删除对应行。

`scripts/check-ios-test-selectors.sh` 由 `check-critical-regressions.sh`（Repository safety
中的 PR Gate 自检）和 iOS CI 在回归前执行，校验：每个含用例的 `XCTestCase` 类都在 PR 集合或
每晚集合之一；方法级 selector 和隔离条目指向现存方法；selector 使用真实类名而不是文件名；
测试目录中的 Swift 文件都已登记进 Xcode 工程。`scripts/test-ios-test-inventory.sh` 用夹具验证
这些拦截本身有效。

`scripts/test-ios-full-suite.sh` 在固定 `iPad Pro 13-inch (M5)` Simulator 上运行全量
`MimiRemoteTests`，用 xcresult 逐个核对方法，再按类统计。漏跑、同一方法多条记录、清单外方法、
隔离方法仍执行或非预期跳过都会失败。跳过不计入实际执行数。全量仅允许下述 4 个依赖外部环境的
核心用例及未配置社区联系方式时的 `CommunityContactTests/testBundledContactProducesScannableQRCode` 跳过。

失败的用例自动重试一次（`-retry-tests-on-failure -test-iterations 2`）：

- 两次都失败才算失败，任务变红。
- 重试后通过的记为抖动，不让任务失败，但会列在运行摘要的按类统计表和抖动清单里，并在 GitHub
  Actions 上生成 warning 注解。抖动不能放着不管：要么按条件等待修正测试，要么登记隔离清单和 Issue。
- 快照不享受重试：重录模式下首次比对失败就已写入新图，重试必然通过，所以只要有快照被重录，
  任务就判失败。
- PR 核心逐个核对首轮执行结果。只允许明确列出的 4 个依赖外部环境的用例跳过。两组 UI 必须全部通过。手动运行 `test-conversation-regressions.sh` 默认仍含桌面队列 UI。
- 触发全量的 PR 从全量结果核对核心。核心出现重试、漏跑或重复都失败，即使全量重试后通过也不能合并。

每日全量任务由 Mac Studio 的 LaunchAgent（`scripts/ci-apple-daily-full.py`，北京时间 03:40）执行同一全量入口，与 PR Gate 固定相同的 iOS 26.2 M5 Simulator；`.github/workflows/ios-full-tests.yml` 保留给 `PR Gate`（`workflow_call`）和手动触发（`workflow_dispatch`，含快照重录），`check-critical-regressions.sh` 校验两边 runtime 一致。改动全量工作流或入口、测试清单、共用模拟器准备和缓存键、`__Snapshots__` 基线的 PR，由 `PR Gate` 按路径调用并等待全量。可信的 Studio 全量可按任务复用，快照基线重录仍由托管机验证。

快照基线以这个环境为准。当前基线的录制环境是 GitHub 托管 `macos-26-arm64` 镜像
（20261012）、Xcode 26.6（17F113）、iOS 26.2（23C54）的 iPad Pro 13-inch (M5)。PR Gate 与
每晚任务都使用镜像默认的 Xcode。普通 PR 可按[专用 Mac 验证流程](operations/apple-ci.md)
复用已核实的只读测试结果。不同 Xcode 版本可能有渲染差异，修改快照基线仍须在托管环境
完整验证并归档，不要在本机重录。镜像升级或其他原因需要更新基线时：

1. 看每晚任务（或触发它的 PR）中失败的快照用例。工作流带 `--record-failed-snapshots` 运行，
   不匹配的快照会在该环境重录，用例仍判失败。
2. 下载该运行的 artifact `ios-full-tests-<run>`，其中 `rerecorded-snapshots/` 按仓库路径保存
   重录的 PNG，`rerecorded-snapshots.txt` 是清单。
3. 逐张与旧基线对比，只提交确认符合当前设计的图；渲染异常属于产品问题，另开 Issue 并登记隔离。
4. 提交后 PR 会在同一环境重新验证。

Rust bridge 只在 Cargo/bridge 路径变化时运行现有完整 suite，其中：

- `session_resilience.rs` 覆盖 replay、审批恢复和旧 generation；
- `socket_attach.rs` 覆盖断线附着与 session ring 隔离；
- `smoke_in_process.rs` 使用 fake Claude 完成 initialize → thread/start → turn/start。

本次不把 Rust suite 无条件塞入 iOS/Go 路径的 PR Gate。

## 风险与优化

- 当前跨进程契约采用“共享 `critical-journey.json` + 两侧序列化/handler +
  fake transport”闭环，
  不会启动真实 Codex/Claude，也不依赖外网。它能发现字段和状态语义漂移，但不能替代
  已安装二进制、签名、Keychain、Tailscale/弱网和真机专项验收。
- 相机、全量附件组合、全量 `ConversationDataFlowTests`、更多视觉快照及长时恢复组合
  不属于 MIM-29 的关键 PR 集合。前三项已登记在每晚集合，由每晚任务
  `ios-full-tests.yml` 执行。
- `scripts/check-critical-regressions.sh` 故意校验完整测试名。测试重命名或移动会让
  Gate 失败，要求同时更新 runner 和本映射，避免覆盖关系静默漂移。
- PR 继续以 MIM-27 的约 10–12 分钟为预算。MIM-29 将大集合改为精确方法并把 Go
  小包测试放在 Simulator 准备前执行；若托管耗时超预算，优先依据 job step 时间删除
  重复选择，不降低 R1–R8 的风险覆盖。
