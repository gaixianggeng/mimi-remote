# 隐式状态转换索引

审计基线为 `90fac0f6923efa6497e9d74f78d965019a83e6bb`。每行聚合同一份状态的命令、外部事件与回调。读状态的入口列在对应生命周期下。状态表可以用于继续展开动作和守卫条件。已运行 TLC 的动作映射见 [模型说明](README.md)。

## 主机命令与 API

| 流程 | 触发、状态和提交条件 | 源码锚点 |
| --- | --- | --- |
| 进程、监听与服务所有权 | `serve` 检查配置和监听，全部就绪后对外提供服务，部分绑定失败时回收。`start/restart/up` 选择当前平台服务并等待健康状态。`stop` 进入停止和排空。`status/logs/doctor` 查询观测状态。 | `cmd/agentd/main.go` 的 `runCommand/runServe/runManagedServiceCommand`，`serve_listeners.go:bindServeListenersWithPolicy` |
| 配置提案与发布 | `preflight/setup/up/workspace` 生成配置提案，比较基线后分阶段持久化。中断后根据日志和已有文件继续、回滚或返回人工恢复提示。 | `internal/setup/setup_save.go` 的 `runWithFileOps`，`transaction.go` 的 `proposal.commit`，`publication.go` 的 `inspectPublication` |
| Pairing 与端点选择 | 预检工作区、助手、路由及配置代次。探测后重新检查再签发。客户端出示当前票据进行受限重试，过期或代次变化停止签发或认领。 | `internal/httpapi/pairing_gate.go:pairingGateFor`，`pairing.go`，`cmd/agentd/main.go:runPairWithWriters` |
| LAN 决策 | 配置、系统网络访问状态、用户授权确认和防火墙维护决定监听模式及就绪路由。设置变更与真正已应用的监听状态分别读取。 | `cmd/agentd/serve_listeners.go`，`internal/httpapi/router.go` 的 `confirmLANHandler`，`internal/windowslan`，`internal/networkaccess` |
| 托管中转激活 | 启用 → 后台准备 → 完成/失败。撤销在进行中请求取消，已完成时核对线路与配对身份。回滚中查询返回等待，部分失败撤下旧链接并保留本操作可重试的状态。 | `internal/httpapi/tailcat_activation{,_rollback}.go` 的 `tailcatActivationHandler/tailcatActivationRollbackHandler` |
| Tailcat sidecar | 启动 → 等控制端点就绪 → 保活。异常退出 → 退避重启。停机切断监听并退役旧进程。短期配对节点由代次和 TTL 回收。 | `internal/httpapi/tailcat_sidecar{,_restart}.go`，`experiments/tailcat/internal/managed/manager.go` 的 `StartPairing/schedulePairExpiryLocked/Reset/Close` |
| Tailcat 转发 | 确认现有隧道健康 → 建连。故障使同代连接共享恢复并关闭旧引擎。重拨只发生在开始转发之前。停机排空恢复。 | `experiments/tailcat/internal/tunnel/forwarder{,_recovery}.go` 的 `proxy/recoverClient/rebuildClient/Close` |
| Codex 启动与生命周期 | 按本机 socket、Windows 受管 WebSocket 或 SSH 选择传输。就绪请求共享启动。退出或超时回收进程和代理，下一请求重新探测。Windows 停机共享终止动作，每次等待独立观察进程退出。 | `internal/appserver/{shared_local,managed_websocket,ssh}.go` 的 `EnsureReady/runReadyFlight/Shutdown` |
| Codex 网关连接 | 探测后登记 broker，按接管代次发布 sink，旧连接退出不能清除新连接。空闲回收与占位、加载进度、审批及接管状态交互。 | `internal/httpapi/appserver_gateway_broker.go` 的 `registerCodexGatewayBroker/attach/detach/sweep` |
| Codex 回合、订阅与官方队列 | 启动/恢复按 RPC 尝试占位，确认回合后按回合标识保活，终态只结算它所属的活跃回合。排队 ACK 结算 RPC，匹配用户消息事件将队列保活交给活跃回合。最后一个保活原因结束触发退订复核。新页面等待旧退订 ACK。 | `internal/httpapi/appserver_gateway_broker{,_turns,_subscriptions}.go` 的 `trackTurnRequest/observeTurnResponse/observeLifecycle/releaseIdleThreadSubscriptions` |
| Codex 请求、列表及历史分页 | 请求进入跟踪表，响应被认领后可能等待根目录探测。提交前复核请求和连接身份。超时回收并保留迟到响应识别。游标绑定上下文、预算和期限。 | `internal/httpapi/appserver_gateway_thread_list_tx.go` 的 `claimUpstreamResponse/processPendingThreadListResponse`，`appserver_gateway_threads.go`，`appserver_gateway_history_continuation.go` |
| Codex 桌面交接 | 暂停移动写入并释放订阅。检测桌面持有及进程状态，完成或到期后退役交接记录。 | `docs/design/gh-991-desktop-handoff.md`，`internal/httpapi` 的 handoff 路由及 `cmd/agentd` 的 handoff 命令 |
| Claude 与 Agy 主机监督 | 按运行时准备环境并启动。就绪后复用进程，崩溃后回收和重建。事件游标随进程实例换代，审批订阅也独立换代。 | `internal/httpapi/claude_bridge_supervisor.go`，`claude_approval_observer.go`，`internal/{claudebridge,agybridge}` |
| 原生 Harness | RPC 读写和流分开投递。流按订阅上下文分发，重连补历史。反向请求经历待处理、认领、发送前复核、终态或重试。流结束先释放本地流和名额，再发布终帧。重复提交按尝试结算，持久消息与回合结束驱动完成通知。 | `internal/httpapi/harness_native_interactions.go` 的 `registerDelivery/claim/release/settle/forgetSession`，`harness_native_stream.go:endStream`，`harness_turn_push.go:finishSubmission`，`contracts/harness-native/manifest.json` |
| Worktree 创建与回收 | 创建、登记、观察运行会话。清理预览绑定具体实例，执行分批复核。线程使用租约和列表提交屏障保护清理范围。物理删除可先于登记完成，失败返回可对账信息。 | `internal/httpapi/worktree{,_cleanup,_lifecycle}.go` 的 `registerManagedWorktree/executeWorktreeCleanup/verifyNoRunningSessionAndMarkDeleting`，`appserver_gateway_thread_list_tx.go` 的列表提交 |
| 工作区 Git、发布与命令 | 用户选择工作区、预览或确认后执行 Git 状态、提交、推送、PR、TestFlight 或配置的动作。并发、部分完成、错误反馈和重试按各自入口分支处理。 | `internal/httpapi/router.go` 中 Git、actions 与 TestFlight 路由，`docs/architecture/workspace-git-boundary.md` |
| 文件上传与历史附件 | 上传暂存、读取或删除，历史附件随响应保留引用，超时清理未引用的暂存。文件获取检查当前工作区和作用域。 | `internal/httpapi/router.go` 的 files、file-uploads、history-media、history-output 路由与对应 handler |
| 线性轮询租约工具 | `Begin` 建立占用，`Phase` 更新步骤，超期标记阻塞。`Finish/ManualUnlock` 核对运行身份后结算。 | `internal/linearpollguard/store.go`，`cmd/linear-poll-guard` |
| 安装、清理与发布脚本 | Linux 安装顺序覆盖源校验、安装、服务就绪和诊断。Windows 安装/维护先停托管进程，再准备替换与服务注册。macOS 与 iOS 安装和部署按各自签名、设备与更新状态执行。 | `scripts/install-linux.sh`，`packaging/windows/{mimi-remote,maintenance}.iss`，`scripts/{build-macos-installer,ios-dev,verify-release}.sh` |
| 公开网页 | 浏览器偏好与持久化偏好决定语言主题和配套截图。兑换页把输入编码为 App 深链，由 App 处理兑换状态。 | `web/site.js` 的 `applyLang/applyTheme/paintShots`，`web/redeem/index.html` |

顶层命令及其子命令以 `cmd/agentd/main.go:runCommand` 和各 `run…` 的分派为准。HTTP 入口在 `internal/httpapi/router.go` 的路由注册处，WebSocket 方法和返回形状见 `docs/codex-protocol-support.md` 与 `contracts/harness-native/manifest.json`。

## iOS

| 状态机 | 触发、状态和提交条件 | 基线源码锚点 |
| --- | --- | --- |
| 配对与主机档案 | 扫码或手输 → 预检与途径选择 → 安装身份和凭据准备 → 提交当前档案 → 退役旧连接 → 暖快照 / 恢复。取消、失败及旧请求越过 Keychain await 时终止或回滚。 | `AppStore.commitConnectionSettings`、`AppStoreRouting.activeHostScope`、`SessionStoreHostSwitching.beginPreparedConnectionChange/commitPreparedConnection/resetConnectionForSettingsChange` |
| 凭据前后台与失效 | 进后台可清驻内存凭据。回前台等待 Keychain 恢复。终止性凭据错误只有指纹仍匹配时能终止当前连接。档案身份由 profile、installation、generation 共同确定。 | `AppStore`、`AppStoreRouting.authenticatedCredentialFingerprint/acceptsCredentialInvalidation`、`HostScope` |
| WebSocket / 网络代次 | 未连 → 连接中 → 已连 / 失败。失败安排带游标重试。断网或后台挂起重试并保留会话。过时订阅、接收回调或其他 Host 的代次不能更新当前链路。 | `SessionStoreConnection.connectWebSocket/applyWebSocketStatus/disconnectWebSocket/scheduleWebSocketReconnect/applyRuntimeEvent`、`CodexAppServerSessionRuntime` |
| 导航与冷启动 | 恢复快照、通知、用户选中及 Host 退役竞争同一选中权。通知异步解析按当前意图结算，包括失败提示与凭据失效。导航按显式 selection commit，后台目录或会话更新无需打开页面。 | `SessionStoreConnection.commitSelection`、`SessionStoreLifecycleWorkspaces.resolveSessionForRestore`、`SessionStoreTurns.openSessionFromNotification`、`SessionStoreNotificationResolution.notificationIntentSuperseded/notificationIntentAfterAwait` |
| 会话目录 / 搜索 / 归档 | 首屏、游标续页、查询替换和 TTL 缓存。结果按工作区、通道、主机和请求 token 提交。归档/取消归档与迟到权威目录对账。 | `SessionStoreHistory.beginSessionFirstPageRequest/scheduleRemoteSessionSearch/applyRemoteSessionSearchPage`、`SessionStoreArchiveReconciliation.reconcileArchivedSessions`、`SessionListLifecycleCoordinator`、`WorkspaceMergedSessionCoordinator` |
| 历史恢复 / 时间线 | 近期页、较早分页、全历史恢复与 live replay 交错。去重、保序，丢弃过时代次。流式临时时间线项目融合到历史或最终项目。旧日志 / 消息按 Host 档案隔离。 | `SessionStoreHistory.finishHistoryLoadJob/beginRecoveryHistoryGeneration/reconcileHistoryForRecovery/applyHistoryFirstPage`、`ConversationTimelineReducer`、`ConversationMessageDeliveryReconciler`、`ConversationTimelineScrollController` |
| Prompt / turn 生命周期 | 本地草稿 → 启动 / 引导 / 入队 → 运行、停止、终态对账。已确认、明确拒绝、提交结果未知分别处理。本地回声和重试按 client message ID 关联。 | `SessionStoreTurnSubmission`、`SessionStoreTurns.startGoalTurn/stopSelectedSession`、`SessionStoreQueuedTurns.handleQueuedSendAccepted/handleQueuedSendRejected/reconcilePersistedQueuedTurns` |
| 权限切换与队列边界 | 权限模式改变生成需新轮次的边界。队列恢复按当前 HostScope 与档案累计分页证明，按 FIFO 解除边界。停止按原 HostScope 结算，队列取消写盘成功后才撤下本地派发标记。 | `SessionStoreComposerPermissions.restoredComposerPermissionSelection`、`SessionStoreQueuedTurns.reconcilePersistedQueuedTurns/cancelQueuedRunningTurns`、`SessionStoreTurns.stopSelectedSession`、`FileQueuedTurnStore` |
| 目标请求 | 读、写、清除 → 在途 → 结果或错误。Host 代次和 Store 重置使旧请求失效。并行请求共同决定加载状态，本地完成标记和后到通知单独规约。 | `SessionStoreThreadGoals.refreshSelectedThreadGoal/setThreadGoal/clearSelectedThreadGoal`、`SessionStoreConnection.applyThreadGoal/clearThreadGoal` |
| 交互回复 | 应答提问或审批 → 提交中 → 权威回执完成。明确拒绝可重试，结果未知继续保留防重状态。重放、断开和新代次管理墓碑。 | `CodexAppServerInteractionLifecycle`、`HarnessInteractionStore.resolve/cancelExternally`、`HarnessHostEventObserver.applyRespondAck`、`SessionStoreHarnessDirectory.handleNativeInteractionRejected` |
| Harness 传输与目录 | 连接 / 读取 / 心跳代次。重连等待物理关闭和宿主配置更新，迟到建连清理自己的传输对象。目录按前后台和可见性控制回退刷新。宿主级 `$events` 每代绑定一次，提交失联后等待对账。 | `HarnessSessionRuntime.connect/teardown/switchHost`、`HarnessHostEventObserver.observe/stop`、`HarnessSessionDirectory.startRequest/finish/deactivate`、`HarnessSubmissionController.cancel/resolveAfterReconciliation` |
| 通道能力 / 模型与降级 | 聚合能力探测 → 解析 legacy 声明或明确禁用 / 不可用。异常探测沿用限定快照。同通道各字段按请求先后接纳已知证据。模型目录的聚合与定向补查共享缓存，聚合加载由主机租约拥有。Host 切换失效。 | `HostCapabilityNegotiation.decision`、`SessionStoreThreadGoals.refreshRuntimeChannelCapabilities`、`SessionStoreTurns.refreshAppServerModelOptions/prepareTurnModelOptions/retryRuntimeAvailability` |
| 草稿、上传与临时媒体 | 按草稿作用域追加 / 保存 / 恢复。图片及文件派发预览、上传、取消和重试。Host 切换退休上传并清缓存。语音许可、录音、识别结果进入草稿。 | `SessionStoreComposerDraftAppend`、`FileUploadStore.start/cancel/cancelAll`、`ComposerState`、`ConversationImageGalleryViewer`、`AppleSpeechTranscription` |
| Git / Worktree / 交接 | 刷新、操作、发布、开 PR 等复合动作共享捕获主机和客户端。旧主机结果不覆盖新状态。窗口确认与具体目标关联。Writer 占用可等待、分叉或转交。 | `WorkspaceGitStore.captureHostLease/canApplyResult`、`SessionStoreLifecycleWorkspaces`、`SessionStoreWriterConflictFork`、`SessionStoreClaudeTakeover` |
| 托管连接权益 | SKU 查询、购买、兑换、恢复、交易流 → 验证 → 授权 / 到期 / 撤销。旧结果和取消不覆盖新决定。设备绑定和撤销与当前权益对账。 | `ManagedConnectionEntitlementStore.refreshEntitlement/resolveTransactionUpdate/restorePurchases/beginOperation`、`ManagedConnectionDeviceStore.reconcileEntitlement/reconcileCurrentDeviceAfterRemoteRevocation` |
| 中转切换 | 启用或更换中转线路 → 验证 Host 和原始配置 → 提交、失败回滚、重试。退役的 operationID 不能收尾当前操作。 | `SessionStoreMimiRelay.reconcileMimiRelay/refreshMimiRelay/cancelMimiRelay/finishMimiRelay`、`TailcatExperimentController` |
| 通知、锁屏与 Live Activity | 通知路由、授权提示、活动绑定、重新关联和结束由生命周期驱动。审批当前 host/session，旧通知不能改选用户已打开的目标。 | `NotificationRoutingGate.begin/finish`、`SessionStoreNotificationResolution`、`LockScreenApprovalStore`、`LiveActivityCoordinator.settleFromStores/reconcileBinding` |
| 操作结果提示 | 信息、失败、详情、重试、过期、关闭。旧浮层 ID 不能撤销替换后的提示。切 Host 同时清退旧重试闭包。 | `SessionStoreOperationFeedback.publishStatusFeedback/reportOperationFailure/dismissOperationFeedback`、`SessionStoreHostSwitching.commitPreparedConnection` |

## macOS

| 状态机 | 触发、状态和提交条件 | 基线源码锚点 |
| --- | --- | --- |
| 服务所有权与就绪 | 环境检测 → 选择 Mac LaunchAgent / Homebrew / 未启动 → 注册、后台审批、启动、健康检查 → 运行或失败。观察序号隔离较旧结果。 | `HostStore.registerOrStartServiceForOnboarding/startMacAgentIfNeeded/refreshReadinessStatus/applyStatusResponse` |
| 安装向导 | 预检 → 配置/目录/助手/权限/服务 → 配对。步骤置换、异步预检、明确修复、取消时按代次提交。进度与完整结果合并。 | `OnboardingStore.start/startPreflight/cancelPreflight/selectWorkspaceRoot/selectTransport/startIssuingPairingQR` |
| 配对窗口 | 只读预检和建议默认路线。显式开启 → 服务重载 → 重新预检 → 签发。启用失败按窗口代次结算，重新打开的窗口等旧启用结束后复核。切通道、过期或离页回收/丢弃旧二维码。 | `PairingWindowStore.handleAppear/handleDisappear/selectTransport/enableSelectedTransport/startPreflight/startIssuingPairingQR` |
| 诊断与修复 | 只读预检与 Doctor 结果。可信的契约动作决定是否可修复。动作运行、进度、取消、再预检及失败反馈。 | `DiagnosticsStore.refreshAll/runPreflight/clickablePrimaryFix/cancel` |
| 目录权限范围 | 配置预检 → 读取当前范围 → 待确认预览 → 应用 / 取消 → 服务重载和新范围对账。范围仅由明确授权更改。 | `WorkspaceScopeStore.refresh/cancelWidenPreview` |
| 模块和 Tailcat | 开关设置、运行态改变、刷新服务。Tailcat 启停、线路配置、重置及失败收敛。 | `HostStore+ModuleControls.setLANEnabled/setCodexEnabled/setClaudeEnabled/setTailcatEnabled/applyTailcatConfiguration/resetTailcat` |
| App / Codex 运行时更新 | 手动或定时查询 → 可更新、延后、失败。Codex 版本切换需连接条件并重新验证版本和 feature mismatch。 | `AppUpdateStore.check/deferUpdate/runAutomaticChecks`、`CodexRuntimeUpdateStore.refresh/update` |
| 本机会话与桌面交接 | 各 Runtime 并发加载 → 合并成功/部分错误 → 查询筛选和增量页。较旧加载被代次拒绝。同一时刻只处理一次终端或桌面交接。 | `SessionsStore.reload/loadMore/load/continueInTerminal/openInCodexDesktop` |

## Runtime bridge、推送与 Windows 流程
| 流程 | 状态及触发动作 | 源码锚点 |
| --- | --- | --- |
| Claude SDK / Agy 连接代次 | 首帧 attach 按 key 建立新会话或替换现有连接。已知游标从环缓冲恢复，低于环底要求重读历史。工作只由当前代次受理。旧代次的 detach 跳过当前连接，具名会话失联且无在途工作后回收，匿名会话等待已受理的处理器结束再清理。 | `bridges/appserver-kit/src/server/connection.ts` 的 `serveConnection`，`src/session/session.ts` 的 `attach`、`respond`、`detach`、`isBusy`，`src/session/registry.ts` 的 `sweep` |
| Claude SDK / Agy 通知重放 | 可重放通知递增序号并受条数和字节限制淘汰。请求本身从通知积压中排除，未答请求在 attach 后以当前集合重发。跨实例重置游标。 | `bridges/appserver-kit/src/session/ring.ts` 的 `push`、`replayFrom`，`session.ts` 的 `sendReplay`、`isReplayableFrame`，`internal/httpapi/{claude,agy}_gateway.go` 中的 attach 方法 |
| Claude SDK 回合、引导和终态 | `turn/start` 先预留身份，再准备设置和 SDK 后执行。第二次 start 拒绝，`turn/steer` 接到当前或尚待输入的逻辑回合，SDK 结果按输入 UUID 认领并等待剩余引导。中断、上游退出、续写和 idle close 各有独立收尾。 | `bridges/claude-sdk/src/runtime/threadRuntime.ts` 的 `startTurn`、`steer`、`interrupt`、`runPump`、`onMessage`，`liveTurn.ts`、`inputQueue.ts` |
| Claude SDK 查询进程 | SDK 未启动、启动准备中、等待 PID、已运行、收尾、退出。模型和普通模式尝试原地控制，执行边界变化须停旧实例再启动。空闲关闭先退役输入，新回合等旧清理结束并尊重期间的让出。进程退出回收技能临时目录。 | `bridges/claude-sdk/src/runtime/threadRuntime.ts` 的 `ensureQuery`、`startQuery`、`stopQuery`、`scheduleIdleClose` |
| Claude SDK 会话持有与接管 | 订阅和活跃任务决定保留或回收内存 runtime，磁盘存在时可重建。监听和轮询观察其他进程持有。本地进程在确认外部持有者后让出。主动 takeover 核对空闲与进程身份，信号阶段间复核，发现重生退出。 | `bridges/claude-sdk/src/runtime/{manager,ownership,takeover,holders}.ts`，`handlers/turns.ts` 的 `threadTakeover` |
| Claude SDK / Agy 反向请求与输入 | 将待审批和提问发布到会话订阅并记录尚待答状态。当前连接收到后才能答复，首个结果或上游取消结算，删除待答状态并广播 resolved。 | `bridges/{claude-sdk,agy-acp}/src/runtime/manager.ts` 的 `subscribe`、`request`、`handleClientResponse`、`settle` |
| Agy ACP 共享进程 | 单飞初始化、等待者取消、在线复用、引用计数持有、标记回收、等最后一轮释放、等待退出、重启。退役中列表可有限复用，新的回合等待退出。 | `bridges/agy-acp/src/agy/binary.ts` 的 `SharedReadonlyAcp` |
| Agy ACP 请求与 replay | 每次 call 用 ID 入表。回复、超时、取消、EOF 各结算一次。载入会话在有限静默窗口捕获历史更新。载入超时后，丢弃该会话在原连接的迟到更新，等待独立借用者释放并确认进程退出后再载入。 | `bridges/agy-acp/src/acp/client.ts` 的 `call`、`sessionLoadWithReplay`、`pumpStdout`、`failAll`，`agy/binary.ts:acquireClient` |
| Agy 回合与转写 | `turn/start` 进入准备，接入或载入 ACP 会话，应用设置，刷新持有检查，从磁盘保留单调回合序号并发布。中断撤回待批，必要时退役进程。完成时保存已观测终态，异步收尾发布受回合代次保护。外部转写有缺失、可验证、读取失败和冲突路径。 | `bridges/agy-acp/src/runtime/threadRuntime.ts` 的 `startTurn`、`interrupt`、`runPrompt`、`checkExternalWriteConflict`，`agy/overlay.ts` |
| Agy 账户状态 | 检测到停用时关闭消费者 OAuth 探测，通过宿主同步代次并保留缓存查询。明确复查更换有效代次下限，晚到的停用报告和会话创建元数据只有代次仍有效才能改动共享账户状态。 | `bridges/agy-acp/src/agy/suspension.ts` 的 `report/syncGeneration/recheck/isAvailable`，`src/runtime/threadRuntime.ts:initializeNewSession`，`agy/{models,rateLimits}.ts` |
| 旧 Claude Rust bridge | `initialize` 和连接 attach/rebind 绑定会话，通知经 ring 恢复。进程池接纳、活跃、空闲、LRU/TTL 回收。回合进入事件驱动，跟踪输入、后台唤醒、中断、进程替换和完成。审批通过等待者与 drop guard 撤回，历史同步修补记录尾部。 | `bridges/claude/crates/bridge-core/src/{server,pool,session/mod}.rs`，`claude-bridge/src/{bridge,state,approval,takeover}.rs`，`claude-bridge/src/handlers/turn.rs` |
| 锁屏审批动作 | `Issue` 按 runtime、会话和请求去重。`Begin` 抢占到 executing，`Settle` 原子返回本地结算，`Fail` 回待决，先发生的撤销或过期保留终态。重复决定返回既有结果。设备注销更新当前登记，既有读操作保留原快照。 | `internal/pushbridge/actions.go` 的 `ActionStore`，`manager.go` 的 `Decide` |
| 消息提醒与定位落盘 | 新消息按源身份去重后写定位记录，快照脏版本单调，刷新失败保留供重试。投递关闭停止接纳、排空在途、再刷新。 | `internal/pushbridge/{messages,routes_store,manager}.go` 的 `PrepareMessage`、`Insert`、`Flush`、`Dispatch`、`Close` |
| 锁屏会话聚合 | 会话从未知到运行、等待用户、完成或失败。关闭删除，长期未观察到再由 TTL 删除。焦点按等待、运行和最新终态排序。带回合标识的迟到通知受近期退役记录约束。 | `internal/httpapi/push_liveactivity.go` 的 `observeLiveActivityNotification`，`internal/pushbridge/liveactivity_tracker.go` 的 `TurnStarted`、`TurnEnded`、`ThreadStatus`、`Summary` |
| 锁屏单设备活动投递 | 已登记 start/update 票据，等待前台宽限，发起、更新、空闲延时后结束或退避重试。过期及按活动身份撤销清理。发送回执与重新登记可能交错。 | `internal/pushbridge/liveactivity.go` 的 `Register`、`RemoveDevice`、`reconcileLocked`、`emitLocked`、`complete`，`liveactivity_store.go` |
| Provider 投递窗口 | 推送票据签发、时间校验、撤销、APNs 无效自动撤销、过期清理。活动更新窗口只保留最新，待批和结束优先。延迟刷新再次检查票据，同一票据在本地 Push 前复核紧急事件的代次。 | `internal/pushprovider/{server,store,apns,liveactivity_server}.go` 的 `handleIssueTicket`、`handleRevokeTicket`、`deliverLiveActivity`、`activityCoalescer.submit`、`fire`、`beginPush` |
| Windows 原生后台宿主 | 启动参数和二进制检查，通过后创建 Job Object，挂起启动并加入 Job，之后恢复和等候。加入 Job 或恢复失败终止子进程，将真实退出码交给计划任务。CLI 客户端分别处理成功、非零、取消和超时。 | `windows/src/MimiRemote.AgentHost/{Program,SuspendedProcess,JobObject}.cs`，`windows/src/MimiRemote.Core/AgentClient.cs` 的 `RunCoreAsync` |
| Windows 导航和安装向导 | preflight 与能力检查后确定可访问路由。步骤间切换取消旧检查和配对，授权修复、选目录、启动服务、连接方式各自持有状态。应用激活、隐藏到托盘、返回栈和退出受导航 gate 约束。 | `windows/src/MimiRemote.Core/OnboardingWizardStateMachine.cs` 的 `GoToStepAsync`、`RunPreflightAsync`、`SaveWorkspaceAndContinueAsync`、`IssuePairingAsync`，`windows/src/MimiRemote.App/MainWindow.xaml.cs` |
| Windows 配对与 QR | 预检 → 选可用连接 → 启用或等待防火墙维护 → 生成 → 有效期倒计时与复制。切换传输、离开页面、过期和销毁取消发行并擦除链接。离页还取消预检，重新进入须取得当前激活的就绪证据。视图另有异步 QR 绘制代次。 | `windows/src/MimiRemote.Core/PairingSessionController.cs` 的 `SetActive`、`RefreshAsync`、`EnableSelectedTransportAsync`、`GenerateAsync`、`Clear`，`windows/src/MimiRemote.App/ViewModels/PairingViewModel.cs` |
| Windows 连接设置 | 状态轮询与用户编辑合流。显式确认后修改中转或启停 Tailcat，再读回状态。局域网与 Tailscale 的命令分步执行。页面激活、挂起、关闭分别影响轮询和视图生命周期。 | `windows/src/MimiRemote.App/ViewModels/{ConnectionViewModel,ClientPageViewModel}.cs`，`ClientContext.cs` 的 `ReadStatusAsync`、`ChangeAsync` |
| Windows 会话列表与范围 | 每个工作区有一份目录，切范围撤销旧读请求。刷新按运行时并发，保留部分失败的旧快照，并根据前缀与已有行的位置推断是否还有缺口。加载更多增加分页预算。 | `windows/src/MimiRemote.Core/{SessionsStore,LocalSessionSource}.cs` 的 `SetScopeAsync`、`LoadAsync`、`ListAsync` |
| Windows/Linux Go 托盘 | 服务状态与忙碌门控控制菜单和命令。Tailcat 启停、改中转均读回核对。短期配对链接按渠道与代次存取，等待过期、切换或关闭后清理。Linux D-Bus 菜单维护递增修订。 | `cmd/mimi-remote-tray/{controller_windows,controller_linux,tailcat_windows,tailcat_panel_windows,relay_panel_windows,menu_linux,pair_link_vault}.go` |

## 第二轮审计补充

基线 `02a10d86`。以下生命周期在上表之外，或上表已有但模型漏掉了真实交错。已建模并修复的见 [模型说明](README.md)。

| 流程 | 状态与风险 | 源码锚点 |
| --- | --- | --- |
| Tailcat 改配置回滚后的恢复 | 候选与回滚启动都失败后，开启状态没有重启负责方。已修复。 | `internal/httpapi/tailcat_sidecar.go:rollbackDERPMap`，`tailcat_sidecar_restart.go:ensureRestartLoop` |
| Agy overlay 冷加载与回合预留 | 并发冷加载的旧镜像覆盖已确认的预留。已修复。 | `bridges/agy-acp/src/agy/overlay.ts:load/reserveTurnAttempt` |
| 推送设备退役与同 ID 重新登记 | 旧退役删除替代登记的活动票据或句柄。已修复。 | `internal/pushbridge/manager.go:RetireDevice/RegisterDevice`，`liveactivity.go:registerTicket` |
| DeepSeek 启动凭据发布与取消冷却 | 调用方取消污染共享冷却，以及同字节配置下旧代次覆盖新凭据。已修复。 | `internal/httpapi/harness_native_auth.go:renewRejectedDeepSeekCredential`，`internal/setup/deepseek.go:storeDeepSeekConnection` |
| iOS WebSocket 终态排空后的所有权与凭据归属 | `onStatus` 跨越 `await flushRuntimeEvents` 后误清替代连接或误判新主机凭据失效。已修复。 | `ios/MimiRemote/Sources/State/SessionStoreConnection.swift:connectWebSocket/applyWebSocketStatus` |
| iOS 托管设备管理会话租约与并发登记撤销 | 换权益期间管理票据跨权益缓存或 401 跨权益重试，以及旧列表撤销在途新登记。已修复。 | `ios/MimiRemote/Sources/State/ManagedConnectionDeviceStore.swift:refreshDevices/validManagementToken/withRefreshedManagementToken` |
| Windows LAN 策略探测准入与取消 | 单个等待方或调用方取消上下文时误调用全局拒绝，关闭健康 LAN 连接并作废在途探测。已修复。 | `internal/networkaccess/lan_gate.go:Confirm`，`cmd/agentd/network_policy_watch.go:watchLANPolicy` |
| iOS 文件上传进度与尝试结算 | 失败或重试后迟到的 `@MainActor` 进度回调把任务写回 `.uploading` 或污染新尝试进度。已修复。 | `ios/MimiRemote/Sources/Features/Conversation/FileUploadStore.swift:run/perform/retry` |
| iOS Tailcat 备用线路与开关意图结算 | `setEnabled(false)` 与 `useSavedRouteOnce` 在 `runtime.stop` / `preflightConnection` 挂起后未复核代次与主机档案。已修复。 | `ios/MimiRemote/Sources/State/TailcatExperimentController.swift:setEnabled/useSavedRouteOnce/retryManagedConnection` |
| iOS 前台凭据恢复与场景退役 | 通知对账期间退后台或任务取消后，旧恢复任务仍重新把凭据写回内存。已修复。 | `ios/MimiRemote/Sources/RootView.swift:restoreForegroundCredentials`，`AppStore.swift:restoreCredentialsForForeground` |
| Agy 命令目录发现缓存恢复 | 失败发现未释放 `inflight` 槽位且慢速发现覆盖更新的实时命令。已修复。 | `bridges/agy-acp/src/agy/commands.ts:CommandCatalog` |
| iOS Live Activity 票据登记与档案换绑 | 签发或登记期间关闭开关或同档案重配后，旧操作仍向新主机登记或发布 `.ready`。已修复。 | `ios/MimiRemote/Sources/State/LiveActivityCoordinator.swift:issueAndRegister/registerStartTokenIfNeeded` |
| Claude 冷启动与外部持有方 | 冷启动期间出现的桌面持有方被缓存为已知，本地查询启动后不再复核，可能同时写入。待处理。 | `bridges/claude-sdk/src/runtime/{manager,ownership,threadRuntime}.ts` |
| Agy 外部写入冲突后的取消 | ACP 不响应取消且保持输出时，回合与租约没有超时结算。待处理。 | `bridges/agy-acp/src/runtime/threadRuntime.ts` 的外部写入失败路径 |
| iOS 自动重试错误的回合归属 | app-server 明确发送 `willRetry: true` 时显示非终态提示，保留当前回合与等待中的审批或输入。真实终态仍结算并通知。已修复。 | `ios/MimiRemote/Sources/Core/Models/AgentEvent.swift`，`ConversationDataFlowTests/testAppServerAutomaticRetryPreservesTurnAndPendingInteractionUntilTerminalError` |
| 共享历史游标与修订后的历史 | 失败尝试结算后序号重排，续页可能跳过或重复一条。待处理。 | `bridges/appserver-kit/src/server/history.ts`，`bridges/agy-acp/src/agy/catalog.ts` |
| Tailcat 临时配对节点取消后取回 | 调用方取消 `/pair` 或取消 `/status` 取回后丢失待取回标记或误重发 `/pair`。已修复。 | `internal/httpapi/tailcat_sidecar.go:Pair/reclaimTimedOutPair` |
| 锁屏审批 pending 与 resolved 投递顺序 | 独立 goroutine 并发导致迟到 `pending` 在 `resolved` 之后送达。已修复。 | `internal/pushbridge/manager.go:PreparePending/PrepareResolve/fanoutResolved` |
| Live Activity 启动票据轮换与重试预算 | 旧 start 票据失败阻塞新票据，且 `startAttempts` 跨活跃期累积。已修复。 | `internal/pushbridge/liveactivity.go:reconcileLocked/complete` |

待处理项涉及正在修改的文件或需要确认交互语义，模型草稿未入库。其余候选按风险排在之后，包括 Windows 状态轮询与读回、Windows 会话前缀缓存、目录冷却与首页请求、Codex 分叉超时对账等。

## 下一层覆盖

- 每个源码入口的所有 guard 和错误返回尚未展开。R3、R4、R5、R7、R10 的现有场景与测试入口见 [关键链路回归表](../../critical-user-journey-regressions.md)。
- 当前清单按业务生命周期聚合。仍需核对平台条件编译、旧版协议、持久化迁移、OS 回调、外部服务异常和跨模型组合。涉及真实产品环境的假设应有独立的运行记录。
