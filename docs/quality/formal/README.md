# Mimi Remote 的 TLA+ 状态验证

TLA+ 规格描述初始状态、可执行动作和系统应保持的性质。TLC 枚举每份配置可到达的状态。模型中的代次、回调、任务和时钟均为有界抽象。实现对应关系依靠源码审查和回归用例，尚未建立源码到模型的自动精化证明。[TLA+ 与 TLC](https://lamport.org/tla/tla.html)

[源码状态转换索引](inventory.md)列出主机命令、iOS、macOS、Windows、运行时桥接、推送、安装和网页的 68 组业务生命周期。

## 运行

使用 Java 11 或以上和 [TLA+ Tools v1.7.4](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4)。从仓库根目录运行。

```bash
bash docs/quality/formal/check.sh /path/to/tla2tools.jar
TLC_SHOW_COUNTEREXAMPLES=1 bash docs/quality/formal/check.sh /path/to/tla2tools.jar
```

如需指定 Java 可执行文件，设置 `TLC_JAVA`。运行器将状态文件写到临时目录。正常配置须成功完成，历史与变异配置须在指定不变量上给出反例。预期反例用于检验性质能发现已知错误。

## 已检查的模型

| 模型 | 动作与实现对应 | 条件和性质 | 不同状态 |
| --- | --- | --- | ---: |
| [BrokerRetirement](BrokerRetirement.tla) | Codex broker 的 `attach`、`detach` 和 `sweep`。观察接管与退休的锁内边界。 | 三个连接代次，活跃工作简化为布尔值，TTL 简化为到期事件。过时回收决策不能关闭已接管的连接。 | 41 |
| [BrokerQueueReservation](BrokerQueueReservation.tla) | `trackQueuedTurn/observeQueuedResponse/observeQueuedTurn` 分别跟踪逻辑消息与 RPC 尝试。 | 一个会话、两个逻辑消息标识、两个 RPC ID、三个尝试、容量为二。验证失败和回滚的归属、RPC ID 复用、已接受任务的订阅保留和有界性。 | 43,058 |
| [BrokerSubscription](BrokerSubscription.tla) | 审批解决、回合结束、延期退订扫描、逐条登记和恢复页面。 | 两个会话，各有审批和回合两类保活原因。空闲退订必须被调度。扫描后新出现的保活原因阻止登记退订。已登记的退订需要 ACK 才能恢复页面。 | 1,106 |
| [BrokerTurnHandoff](BrokerTurnHandoff.tla) | `trackTurnRequest/observeTurnResponse` 与上游回合通知、客户端断开及空闲回收。 | 一个会话、两个启动尝试，回执和通知可交错。上一个回合完成须保留下一次启动的占位。已完成的回合不能被迟到的回执重新激活。 | 368 |
| [QueuedTurnBoundaryRecovery](QueuedTurnBoundaryRecovery.tla) | iOS 的 `reconcilePersistedQueuedTurns` 与历史分页中的精确启动证明。 | 两页证据、两条 FIFO 权限边界、一个等待已接受回合启动的项和一次 HostScope 切换。跨页累计证据，按队列顺序逐步释放，旧主机的回执不能修改当前队列。 | 800 |
| [QueuedCancellationSettlement](QueuedCancellationSettlement.tla) | iOS 的 `stopSelectedSession/applyStoppedSessionState/cancelQueuedRunningTurns`。 | 一个停止请求、一次持久化和一次换主机。写盘失败须保留本地队列与在途标记。远端停止结算只属于原 HostScope。 | 12 |
| [WorktreeCleanupLease](WorktreeCleanupLease.tla) | 清理预览与执行、逐项删除检查、全局线程登记和列表提交锁。 | 两个候选路径、一次路径实例替换与有限租约交错。检查实例归属、在途使用、列表提交及物理删除后登记失败的报告。 | 9,600 |
| [ThreadGoalHost](ThreadGoalHost.tla) | iOS 的 `refreshSelectedThreadGoal`、`clearSelectedThreadGoal`、`setThreadGoal` 及主机设置提交。 | 两个主机、两个会话、两个并行请求槽、两次代次变更及一次同代重置。验证结果与错误来源、注册表、忙碌状态及公平调度下的请求结束。 | 105,408 |
| [NotificationResolutionOwnership](NotificationResolutionOwnership.tla) | iOS `openSessionFromNotification` 的解析回执、失败反馈和凭据失效处理。 | 同一档案的两次通知和一次用户手动导航。较新通知已受理时，旧结果不能发布反馈或终止活动连接。 | 60 |
| [RuntimeCapabilityProbe](RuntimeCapabilityProbe.tla) | iOS 的 `refreshRuntimeChannelCapabilities/retryRuntimeAvailability`，按通道和字段接纳明确观察。 | 一个通道、健康和两项代表性能力、两个请求、一次退役。明确撤回更新投影，未知维持已有证据，旧观察和旧主机的成功结果不覆盖当前结论。 | 14,066 |
| [AggregateModelRefresh](AggregateModelRefresh.tla) | iOS 的 `refreshAppServerModelOptions`、设置提交和目录等待共享刷新租约。 | 两个请求、两次退役。加载状态归当前租约所有，旧结束回调不能结算替代请求或提交旧目录。 | 120 |
| [HarnessInteraction](HarnessInteraction.tla) | `handleRespond/confirmClaim/settle`、上游取消及终态过期。 | 一个事件、两个投递代次、一个串行应答处理器。提交前已取消的请求归为已结算，旧回执不得结算重投。 | 95 |
| [HarnessRelay](HarnessRelay.tla) | `relay/handleCancel/writeCarrierForStream` 的流实例与写入顺序。 | 一个可复用流 ID、三个流代次。旧流完成过滤后不能越过退订结束帧向新流写入。 | 40 |
| [HarnessFollowRetirement](HarnessFollowRetirement.tla) | 上游结束后，`endStream` 按写锁保护的顺序回收本地流、归还名额、发布 End。 | 一个流 ID 和一个名额。移动端收到 End 后，能立即复用 ID 和名额。本地关闭前不能借出名额。 | 7 |
| [HarnessHostEvents](HarnessHostEvents.tla) | iOS 的宿主级事件观察者与 `HarnessSessionRuntime` 传输代次。 | 两代传输，观察打开、终帧、迟到关闭、重启和停止等待。每代至多绑定一次 `$events`，旧退役不能关闭替代连接。 | 67 |
| [HarnessTransportRetirement](HarnessTransportRetirement.tla) | `HarnessSessionRuntime.connect/teardown/switchHost` 的物理关闭屏障与按传输对象登记的建连尝试。 | 两个传输对象和两次排队退役。发布在线前物理连接必须可用。旧建连可迟到或一直挂起，替代传输仍能建连。 | 160 |
| [HarnessPromptObservation](HarnessPromptObservation.tla) | `beginHarnessTurnPush/finishSubmission` 合并同一提交 ID 的数次尝试，日志驱动通知。 | 三次尝试与一次持久消息和回合结束。明确拒绝只归还本次尝试，可能已接受的提交仍能收到完成通知。 | 190 |
| [HarnessTurnAttribution](HarnessTurnAttribution.tla) | `harnessTurnPushWatchers.observe` 消耗属于 Mimi 提交的终态通知资格。 | 两个连续回合，首轮结束可能缺少去重身份。缺失身份的终态仍结束本轮观察，下一轮不能借用首轮的通知资格。 | 6 |
| [ManagedProcessShutdown](ManagedProcessShutdown.tla) | Windows 受管 App Server 的 `Shutdown/requestStop/Done` 区分发出终止指令、请求者取消和子进程实际退出。 | 三个停机调用者。返回成功需要已观察到子进程退出。退出后，在公平调度下其余等待者结算。 | 98 |
| [PairingActivation](PairingActivation.tla) | Windows 的 `PairingSessionController.SetActive/RefreshAsync`，结合 `PageState` 的命令门与全局导航。 | 两次页面激活和一个串行预检。离页后的预检不能改动当前导航，重新进入须等当前激活的预检才能签发。 | 27 |
| [MacPairingEnable](MacPairingEnable.tla) | macOS 的 `PairingWindowStore.handleAppear/enableSelectedTransport`。 | 一次启用和两次窗口激活。迟到失败只属于原窗口，替代窗口可在启用结算后复核并签发。 | 13 |
| [MacAppUpdate](MacAppUpdate.tla) | macOS 的 `AppUpdateStore.check/deferUpdate/runAutomaticChecks`。 | 两次检查、一个重启和三个版本。检查单飞、自动检查节流、安装版本下限和按具体版本延后。时间以一个检查窗口抽象。 | 262 |
| [ClaudeOwnershipObservation](ClaudeOwnershipObservation.tla) | `OwnershipWatcher.scan` 和持有方复查、通知回调。 | 一个会话与三种登记状态。处理成功后才能记录去重键。在登记稳定且读取与交付能成功的公平性假设下，最终发布持有方。 | 27 |
| [ClaudeColdOwnership](ClaudeColdOwnership.tla) | `OwnershipWatcher.scan` 和 `ThreadManager.ownershipChanged` 复查冷启动期间的持有方。 | 一个会话，一次本地启动。外部持有方稳定且扫描持续完成时，本地进程最终让出。只有复查确认外部持有方仍在才让出。 | 28 |
| [AgyConflictCancellation](AgyConflictCancellation.tla) | `ThreadRuntime.triggerExternalWriteFailure/runPrompt` 的取消、超时、退役和租约释放。 | 一个冲突回合和一个替代回合。上游持续输出但不响应取消时，定时器最终触发即能结算。迟到响应不结算替代回合。 | 16 |
| [AgyHistorySettlement](AgyHistorySettlement.tla) | `mergeTurnsWithAttempts` 插入未落盘的失败尝试，`startAfter` 用来源查找锚点。 | 三条原生记录和一次插入。检查正序、倒序和包含锚点的反向游标。续读边界跟随原条目，假设原生转写顺序保持不变。 | 144 |
| [ClaudeIdleTurnHandoff](ClaudeIdleTurnHandoff.tla) | `ThreadRuntime.startTurn/ensureQuery/stopQuery` 的输入关闭、进程清理和后继进程。 | 一个已有进程和一次后续启动。发布回合前必须成功写入输入队列。等待中让出时不启动替代进程。进展依赖旧 pump 最终退出。 | 15 |
| [AgyReplayCapture](AgyReplayCapture.tla) | `AcpClient.sessionLoadWithReplay` 的同会话捕获、交接和连接退出。 | 一个会话、三个请求、两个参数范围。回放捕获须由未结束的请求持有，旧完成回调不能恢复已退役捕获。 | 128 |
| [AgyReplayTimeout](AgyReplayTimeout.tla) | `AcpClient` 超时隔离与 `SharedReadonlyAcp.acquireClient` 的进程退役。 | 两个连接代次、一个发生超时的会话和独立借用者。超时后的历史帧不能进入实时流。隔离会话等待新连接，退役不得中断独立借用者。 | 165 |
| [AgyAccountMetadata](AgyAccountMetadata.tla) | `AgyAccountSuspension.isAvailable` 与 `ThreadRuntime.initializeNewSession` 的共享元数据写入。 | 一个已启动的会话创建与至多四个账户代次。已撤销代次不能更新共享额度缓存，健康对齐后的有效结果仍可发布。 | 200 |
| [BridgeSessionRetention](BridgeSessionRetention.tla) | Claude 与 Antigravity 共用的 `serveConnection/Session.isBusy/SessionRegistry.sweep`。 | 一个具名或匿名会话与两个连接代次。旧代次只允许已受理的工作完成。具名会话在工作期间不回收。匿名连接清理须跟在已受理的处理器之后。 | 47 |
| [ActivityDelivery](ActivityDelivery.tla) | `LiveActivityEngine.emitLocked/complete/RemoveDevice`，一份设备身份上的不同登记对象。 | 一个设备、三个登记代次、每代最多两个在途 Provider 调用。验证注册归属、投递串行和失败退避的归属。 | 36 |
| [ActivityTurnIdentity](ActivityTurnIdentity.tla) | `observeLiveActivityNotification` 将回合标识传给 `activityTracker.TurnStarted/TurnEnded`。 | 一个运行时、一个会话、三个可识别回合。已退役回合不会因迟到的启动事件重新活跃，旧终态不终止当前回合。 | 37 |
| [ActivityTicketRotation](ActivityTicketRotation.tla) | 同一设备更新票据更换后，`complete` 对照当前票据并重新协调。 | 两个更新票据，一个在途投递。替换后的票据有自己的退避状态。 | 16 |
| [ApprovalDeviceSnapshot](ApprovalDeviceSnapshot.tla) | `ActionStore` 的公开快照与设备注销。 | 两个设备，一次快照读取与注销。注销只更新登记，已返回的设备列表保持稳定。 | 5 |
| [ApprovalSettlement](ApprovalSettlement.tla) | `Manager.Decide/ActionStore.Settle` 与撤销或过期。 | 一次决定提交，在本地转发和结算之间可撤销。返回 `proceed` 必须对应本地结算成功。 | 12 |
| [PushDrain](PushDrain.tla) | `Manager.Decide/Dispatch/Close` 的完成通知、接纳与排空。 | 两项投递。关闭结束时没有未完成的通知。 | 22 |
| [ProviderPushAdmission](ProviderPushAdmission.tla) | 推送提供方 `activityCoalescer.fire/beginPush` 的出队与本地投递入口。 | 两个票据。较旧的更新可先完成准备，但不得在同一票据的紧急结束之后开始本地 Push。其他票据可独立投递。 | 196 |
| [TailcatForwarder](TailcatForwarder.tla) | `proxy/recoverClient/rebuildClient/Close` 的旧引擎退役、新引擎发布、连接转发和停机。 | 两个 TCP 连接，三个引擎代次。已开始的流不会重新发送，迟到拨号不能发布，按关闭回调最终返回的假设验证停机。 | 455 |
| [TailcatActivationOwnership](TailcatActivationOwnership.tla) | Tailcat 激活任务、回滚中的读取、部分失败，以及主机主动切换。 | 一次激活和可辨识的替代线路。旧回滚不能关闭用户新选择的线路，回滚中及部分失败后都不返回旧链接。 | 29 |
| [SetupPublication](SetupPublication.tla) | `proposal.commit` 和 `inspectPublication` 的日志、伴随文件、配置提交与恢复。 | 分别检查首次安装和已有配置，各只有一个协作写入者，崩溃点位于阶段边界。已提交配置须有相应的伴随文件，重试须保留原提案身份。 | 23 / 18 |

三十八个模型的三十九个通过配置共检查 177,035 个不同状态，各自的待探索队列归零。另有六十八个历史与变异配置触发预期反例。TLC 使用同一版本和输入可复现状态数。
| [TailcatReconfigurationRecovery](TailcatReconfigurationRecovery.tla) | `reconfigure/rollbackDERPMap/start/finishStart/reap` 与 `scheduleRestartLocked/ensureRestartLoop/restartLoop/settleRestartLoop`。 | 一次改配置，最多三次启动、两次瞬时失败。开启且没有进程时必须有退避重启负责，网络恢复后最终重新运行。 | 36 |
| [AgyOverlayColdLoad](AgyOverlayColdLoad.tla) | agy-acp `AgyOverlay.load/readInitial/reserveTurnAttempt/enqueueMutation` 与列表、打开会话的冷加载。 | 两个读取方、两次回合预留。已确认的预留不被晚到的旧文件镜像抹掉，回合 ID 不被复用，排空后的磁盘包含已确认的尝试。 | 36 |
| [PushDeviceRetirementOwnership](PushDeviceRetirementOwnership.tla) | `Manager.RegisterDevice/RetireDevice/retireDeviceIfTicket` 与 `LiveActivityEngine.registerTicket`，以及 `ActionStore.RevokeDevice`、`ActivityTicketStore.RemoveDevice`。 | 一个设备 ID 的原登记与替代登记，一次显式注销或 Provider 失效回报。旧退役不能删除替代登记的活动票据，也不能撤销替代登记的句柄。 | 52 / 132 |
| [DeepSeekCredentialPublication](DeepSeekCredentialPublication.tla) | `Router.renewRejectedDeepSeekCredential` 与 `setup.storeDeepSeekConnection` 的锁内 PID 复核与取消冷却边界。 | Router 与 CLI 两个生产者、三次 Harness 重启与一个门外健康等待者。旧代次不得覆盖已提交的新凭据，调用方主动取消不得把健康等待者送入共享冷却。 | 1,044 |
| [IOSWebSocketStatusSettlement](IOSWebSocketStatusSettlement.tla) | `SessionStoreConnection.connectWebSocket` 的 `onStatus` 排空挂起、`isCurrentWebSocketConnection` 复核与 `applyWebSocketStatus` 凭据指纹核对。 | 一个复用会话 ID、两个 Socket 实例与两个 HostScope。排空遗留事件后必须重新核对连接所有权与报告 Socket 的凭据指纹，旧终态不得清掉替代连接或使新主机凭据失效。 | 63 |
| [ManagedDeviceEntitlementLease](ManagedDeviceEntitlementLease.tla) | `ManagedConnectionDeviceStore` 的 `validManagementToken`、`withRefreshedManagementToken`、`refreshDevices` 与 `reconcileCurrentDeviceAfterRemoteRevocation`。 | 两次权益兑换、两张管理票据、两台设备、列表与删除并发。管理会话缓存与 401 重试绑定原权益，旧列表快照不得撤销并发新登记的本机凭证。 | 12,752 |
| [TailcatPairingCancellationRecovery](TailcatPairingCancellationRecovery.tla) | `tailcatSidecarSupervisor.Pair` 与 `reclaimTimedOutPair` 在调用方取消时的待取回状态保留。 | 一次配对节点构建、调用方取消与后续重试。取消首次 `/pair` 或取消 `/status` 取回时均保留待取回标记，不拆掉已建或在建节点。 | 4 |
| [ApprovalNotificationOrder](ApprovalNotificationOrder.tla) | `Manager.PreparePending`、`PrepareResolve`、`PrepareResolveThread` 与 `fanoutResolved` 的按动作投递序。 | 单动作的 pending 与 resolved 异步闭包交错。`resolved` 等待在途 `pending` 结束；`resolved` 开始后迟到的 `pending` 自动跳过。 | 11 |
| [LiveActivityStartRetryBudget](LiveActivityStartRetryBudget.tla) | `LiveActivityEngine.reconcileLocked/complete` 的 start 票据轮换隔离与按活跃期重置尝试计数。 | 两张 start 票据、两个活跃期与成功/瞬时失败。旧 start 票据失败不触发新票据退避或耗尽预算；旧 start 票据成功仍记入本轮 `startedPeriod` 防止重复拉起；新活跃期保留完整重试预算。 | 50 |
| [LANGateProbeAdmission](LANGateProbeAdmission.tla) | `LANGate.Confirm/Invalidate/admit` 与 `watchLANPolicy`、配对/状态确认路径。 | 两个并发调用方、单探测槽、一次 OS 变更通知与单条活跃 LAN 连接。调用方取消只对自己 fail-closed，不推进全局代次、不撤销健康连接，也不作废在途探测。 | 860 |
| [FileUploadAttemptSettlement](FileUploadAttemptSettlement.tla) | iOS `FileUploadStore.start/run/perform/retry/cancel` 与异步 `@MainActor` 进度回调。 | 一个上传任务、两次尝试与排队进度消息。已失败或已重试的旧尝试进度不得把任务写回 `.uploading` 或覆盖新尝试进度。 | 164 |
| [TailcatSavedRouteSettlement](TailcatSavedRouteSettlement.tla) | iOS `TailcatExperimentController.setEnabled/useSavedRouteOnce/retryManagedConnection` 的 `runtime.stop` 与 `preflightConnection` 挂起点。 | 两个主机档案、禁用与备用线路回退、新启用与切主机交错。过时停止或预检不得清空较新线路或向替代档案发布状态。 | 334 |
| [ForegroundCredentialRestore](ForegroundCredentialRestore.tla) | iOS `RootView` 前台恢复（`ForegroundResumeLifecycleAction.restoreForegroundCredentials`）与 `AppStore.suspendCredentialsForBackground/restoreCredentialsForForeground`。 | 两个前台恢复任务、通知对账挂起点、退后台清空与任务取消。已退后台或被取消的旧恢复任务不得重新把凭据写回内存。 | 223 |
| [AgyCommandCatalogRecovery](AgyCommandCatalogRecovery.tla) | agy-acp `CommandCatalog.list/observeLiveCommands` 的在途查询槽与修订号门控。 | 两次发现飞行与一次实时命令观察。失败结算后释放 `inflight` 槽位，过时发现不得覆盖较新的实时命令。 | 51 |
| [LiveActivityBindingOwnership](LiveActivityBindingOwnership.tla) | iOS `LiveActivityCoordinator.registerStartTokenIfNeeded/registerUpdateTokenIfNeeded/issueAndRegister/cleanupRetiredTicket` 与开关关闭、同档案重配。 | 两次档案绑定修订、一次开关关闭与签发/登记/发布/清理失败落盘阶段。旧绑定不得向重配后的主机登记票据，关闭开关后不得发布 `.ready`，立即清理失败时落盘待撤销队列并保持 `.disablePending`。 | 47 |

## 反例与实现回归

| 反例 | 代码对应与回归 |
| --- | --- |
| 连接离开后作出回收决定，替代连接先完成接管，然后被此前的决定关闭。 | 在同一把锁内判断并标记 broker 关闭，在锁外清理资源。回收跳过正在接管的连接。Go `TestCodexGatewayBrokerSweepPreservesPendingTakeover`。 |
| 同一会话的后一次入队失败清除了前一次已接受的保活记录。 | 按逻辑消息保留订阅，按 RPC 尝试结算回执与回滚，回合开始时转交订阅。Go `TestBrokerLaterQueueRejectionKeepsEarlierAcceptedMessage` 和 `TestBrokerQueueOverflowReleasesUnforwardedRPCID`。 |
| 最后一个审批解决后，延迟退订无人接手。扫描先选中空闲会话后，新的保活又可能挡不到退订登记。 | 补审批结算唤醒。每条退订登记按当前保活重新判断。Go `TestBrokerResolvedApprovalReleasesDeferredSubscription`、`TestBrokerReleaseReservationRechecksNewWorkAfterScan`。 |
| 旧回合结束后误删新启动的保活，随后客户端断开导致正在执行的工作失去 broker。已完成的新回合可能又被其迟到的 ACK 激活。 | 按 RPC 尝试跟踪占位，按回合标识结束活跃工作。Go `TestCodexGatewayBrokerEarlierCompletionKeepsNewStartAfterDetach`、`TestBrokerTurnReceiptDoesNotReviveAlreadyCompletedTurn`。 |
| iOS 重启对账只看最新一页时，较早的权限或已接受回合启动证明无人读取。跨页先出现的新证明也可能丢失，旧连接读回可能影响替代主机。 | 按所有待证条件继续分页，累计精确证据并按 FIFO 推进，回执检查 HostScope 与队列档案。iOS `ConversationDataFlowTests` 中的三项重启与换主机回归。 |
| iOS 队列取消写盘失败，原队列仍存在，但派发标记被清除，消息显示为可重试。换主机后，迟到停止回执还可能清除新主机的同名会话队列。 | 成功持久化后才更新派发与消息状态。停止回执检查原 HostScope，且只断开被停止会话拥有的连接。iOS `testQueueCancellationStorageFailurePreservesTimelineAndDispatchState` 与两项迟到停止回归。 |
| iOS 单通道重试保留明确撤回的能力。较早的聚合探测也可能覆盖较新的结果，或让已换主机的重试切换页面筛选。 | 每项明确观察按请求顺序提交。未知结果保留当前值，重试成功必须归当前主机。iOS `RuntimeCatalogRefreshTests`。 |
| 同设置重提后，旧的聚合目录刷新可能让新目录一直处于加载中。同作用域重置后，旧回执可以覆盖替代请求。 | 目录更新及完成检查同一刷新租约。iOS `testIdenticalConnectionRecommitReleasesAggregateModelRefresh`、`testSameHostResetPreventsOldAggregateResultFromCompletingReplacement`。 |
| Harness 应答等待授权期间已取消，晚到的旧应答仍会提交或结算重投后的事件。控制流过滤器也可能向复用 ID 的新流写入旧结果。 | 提交前核对事件认领和事件流身份。旧流数据写入和退订结束共用写锁及流实例检查。Go `TestHarnessNativeRespondSettledWhileAuthorizingDoesNotSend`、`TestHarnessNativeOldClaimCannotSettleReplayedInteraction`、`TestHarnessNativeRetiredControlDoesNotWriteToReusedStreamID`。 |
| Harness 客户端收到上游 End 后立即复用流 ID，旧流仍占着登记或名额。 | 结束顺序改为摘除、关闭、归还名额、发布 End。Go `TestHarnessNativeUpstreamEndAllowsImmediateFollowReuse`。 |
| iOS 在旧宿主流收到 End 后复用即将关闭的连接，或迟到的旧退役关闭已经接管的连接。 | 打开与退役绑定传输代次。停止后重启时等待原退役任务。iOS `HarnessHostEventObserverTests`。 |
| 页面可以在 Socket 物理关闭前重连，或旧建连完成后误关另一宿主的 Socket。 | 建连等待物理关闭和替代配置安装。每个传输对象独立追踪建连，迟到回调只清理原传输。iOS `HarnessConnectLifecycleTests`。 |
| 同一 Harness 提交的重复尝试被拒绝，较早接受的尝试也失去完成观察。缺少身份的结束标记会把通知资格遗留给下一轮。 | 分次结算同一逻辑提交，结束标记总会消耗本轮观察。Go `TestDeepSeekRejectedDuplicateKeepsAcceptedPromptObservation`、`TestDeepSeekTurnEndWithoutIdentityClearsNotificationArm`。 |
| 第一个受管进程停机调用取消后，重复调用在进程尚未退出时返回成功。 | 只共享终止动作，每个调用以真实进程退出为准。Go `TestManagedShutdownRepeatCannotReportExitBeforeProcessReaps`。 |
| Windows 离开配对页后，旧预检仍能改变全局导航。重新打开页面还可能用旧预检签发票据。 | 离页同时取消预检，签发须有当前激活的就绪证据。Core 测试 `PairingPageRetirementPreventsLatePreflightFromPublishingGate`、`PairingReactivationWaitsForFreshRouteEvidenceBeforeGenerating`。 |
| macOS 窗口关闭后重新打开，旧线路启用失败覆盖当前提示并遗漏新线路签发。 | 错误按窗口激活代次结算，旧操作结束后为可见窗口重新核对线路。XCTest `testLateEnableFailureDoesNotSuppressReopenedWindowPairing`。 |
| Claude 持有方复核未完成时提前缓存去重键，后续观察同一状态会跳过。Antigravity 两次并行加载同一会话后，已结束的回放捕获可能吞掉实时事件。 | Claude 只记住已处理成功的持有方观察。Antigravity 同范围加载合并，不同范围按会话串行，临时会话关闭也在同一轮内。Bun `ownership.test.ts`、`replayCapture.test.ts`。 |
| Antigravity 加载超时后，上游继续发送的历史更新被投递为实时消息，迟到的 RPC 回复也没有标记历史帧是否已发完。 | 在旧连接隔离该会话，等独立操作释放连接后，再等进程退出并重连。Bun `replayCapture.test.ts`、`sharedAcp.test.ts`。 |
| Antigravity 账户恢复后，恢复前发出的会话创建回执仍可能填入旧套餐。 | 共享额度与模型信息的写入须满足当前账户有效代次下限。已创建会话仍能返回。Bun `runtime.e2e.test.ts` 使用合成 ACP。 |
| Claude 空闲退出已关闭输入队列，新请求仍能发布回合开始，随后写入失败。 | 撤下退役队列，新请求等旧 pump 清理。等待期间若收到让出或关闭请求则终止新请求。Bun `idleQueryHandoff.test.ts`。 |
| 读错误让匿名会话过早清理，具名会话可能在已受理请求完成前被回收，已接管后旧连接也能开始处理缓冲请求。 | 入场前核对连接代次，具名回收检查在途请求，匿名清理等待已受理的请求。Bun `session.test.ts`。 |
| 主机切换、同代重置、相同设置重提交之后旧目标请求仍可回写或影响加载指示。并行请求之一完成也可能提前清掉加载指示。 | 请求 UUID 与 HostScope 共同确认完成归属，重置退役所有旧请求。iOS `ThreadGoalCapabilityTests` 覆盖旧成功、旧失败、切回旧主机、同代重置、重复提交及并行等待。 |
| 新通知已排队，旧解析失败仍可能替换当前提示或触发当前连接凭据失效。 | 解析回执和错误都先检查当前通知意图。iOS `NotificationRouteResolutionTests`。 |
| 一个设备重新登记，原投递的回执改动了新登记的在途状态。旧更新票据失败还会让其替代票据退避。 | 回执先检查登记对象，更新和结束投递还检查票据归属。Go `TestLiveActivityOldDeliveryDoesNotReleaseNewRegistration`、`TestLiveActivityOldTicketFailureDoesNotBackoffReplacement`。 |
| 上一轮迟到的回合事件使已完成的轮次重新活跃，或提前结束当前轮次。 | 同一运行时与会话保留最近 16 个退役回合标识。明确携带回合标识的事件需要匹配当前回合或满足新回合规则。Go `TestLiveActivityKeepsTurnIdentityAcrossConnections`。 |
| 锁屏审批完成通知绕过排空，关闭后仍可收尾。 | 所有审批完成广播进入统一投递队列并由关闭等待。Go `TestManagerCloseDrainsResolvedApprovalDelivery`。 |
| 设备注销修改了已交给调用者的动作快照。上游撤销先于本地结算时，锁屏客户端仍收到成功状态。 | 返回独立快照，在同一个锁内提交并读取结算结果，已撤销或过期时返回 `gone`。Go `TestActionDeviceRevocationDoesNotMutateReturnedSnapshot`、`TestDecisionReportsRevokedWhenResolutionWinsBeforeLocalSettle`。 |
| 推送提供方取出旧更新后还在准备，紧急结束抢先投递，旧更新随后到达本地 Push。 | 同一票据串行执行已获准的 Push，在真正获准前复核紧急事件代次。Go `TestActivityCoalescerUrgentEventSupersedesDequeuedUpdate` 使用替身 HTTP 传输记录顺序。 |
| 用户改变 Tailcat 线路后，旧激活的回滚会关闭较新的连接。回滚中及部分失败后仍可能读到旧链接。 | 按线路和配对身份核对归属。回滚中查询返回等待，部分失败撤下旧链接并记录可重试状态。Go `TestTailcatActivationRollbackCannotDisableNewLocalRelayChoice`、`TestTailcatActivationRollbackRetriesOwnedPartialStateWithoutOldLink`、`TestTailcatActivationPollingHidesLinkDuringRunningRollback`。 |
| 改配置时候选中继启动失败，回滚原中继的那次启动也失败。原配置仍为开启，但 `start` 失败时 `reap` 不接手，没有任何重启循环，要重启 agentd 才恢复。 | 回滚启动失败后登记退避重启，网络恢复后自动拉起原中继和原身份。Go `TestTailcatSidecarRecoversAfterFailedRelayRollback`。 |
| 列表与回合预留同时冷加载 overlay。预留先完成并返回回合 ID，列表那次读到的旧文件镜像随后覆盖内存，下一次预留复用同一回合 ID。 | 并发冷加载共享同一次读取。TS `overlayColdLoad.test.ts`。 |
| 显式注销或 Provider 失效回报先删除设备登记，同 ID 的替代登记及其活动票据随后完成，旧注销按设备 ID 继续删除活动票据，替代登记失去 Live Activity。 | 设备登记、活动票据登记和设备退役共用一把生命周期锁，退役的三步在同一临界区内完成。Go `TestRetireDeviceCannotDeleteReplacementActivityTicket`。 |
| DeepSeek 自动恢复期间调用方取消自身上下文仍写入共享冷却，阻塞后续健康请求；或旧代次在 `config.json` 字节未变时通过提交锁覆盖已落盘的新凭据。 | 仅在调用方 `ctx.Err() == nil` 时写入共享冷却；`storeDeepSeekConnection` 在提交锁内复核当前 Harness PID。Go `TestDeepSeekCancelledRenewalDoesNotPoisonHealthyWaiter`、`TestRotateDeepSeekCredentialDoesNotOverwriteNewerCommittedGeneration`。 |
| iOS `socket.onStatus` 在 `await flushRuntimeEvents` 挂起期间切换主机或替换连接，恢复后直接调用 `applyWebSocketStatus` 并读取当前 `connectedCredentialFingerprint`，清掉新连接甚至把新主机标为凭据失效。 | 在 `await flushRuntimeEvents` 之后重新核对 `isCurrentWebSocketConnection`，并把报告 Socket 捕获的 `credentialFingerprint` 显式传入 `applyWebSocketStatus`。iOS `ConnectionStatusReconciliationTests.testStaleSocketStatusAfterFlushSuspensionCannotInvalidateReplacementHostOrClearSocket`。 |
| iOS 托管设备管理会话在 `await createManagementSession` 或 401 重试期间换码/切权益，旧管理票据污染缓存或跨权益重试删除；或 `refreshDevices` 在途期间新登记的本机设备被旧空列表误撤销。 | 缓存与请求按 `(entitlementID, redemptionCode)` 租约核对并在切换权益时中止；`refreshDevices` 仅在刷新前后本机设备 ID 未变化时执行远端撤销轮换。iOS `ManagedConnectionDeviceStoreTests` 中的三项租约与并发登记回归。 |
| Tailcat 短期配对在调用方取消 `/pair` 时未置待取回标记，或取消 `/status` 取回时清掉标记并落入 `/pair` 路径，导致后续重试重发 `/pair` 拆掉辅助程序刚建好的节点。 | `Pair` 与 `reclaimTimedOutPair` 在 `context.Canceled` 下均保留 `pairTimedOut` 并直接返回错误，不重发 `/pair`。Go `TestTailcatSupervisorPairReclaimsNodeFinishedAfterCallerCancellation`、`TestTailcatSupervisorCancelledReclaimPreservesPendingNodeWithoutReissuingPair`。 |
| 锁屏审批的 `pending` 与 `resolved` 投递在独立 goroutine 中并发，`resolved` 可先于在途 `pending` 抵达或先于迟到 `pending` 发出，锁屏残留不可操作卡片。 | 按动作跟踪在途 `pending` 与已发起 `resolved`：`resolved` 等待在途 `pending` 结束（等待期间 `ctx` 取消则放弃提前投递），`resolved` 发起后迟到的 `pending` 直接跳过。Go `TestPreparePendingSkipsFanoutAfterActionAlreadyResolved`、`TestResolveWaitsForInFlightPendingApprovalDelivery`、`TestResolveCanceledWhileWaitingDoesNotSendResolvedBeforePending`。 |
| Live Activity `start` 票据轮换后，旧 `start` 失败仍写入退避并消耗新票据预算，旧 `start` 成功若被忽略又会用新票据重复拉起同一活跃期；且 `startAttempts` 跨活跃期累积，新活跃期被提前放弃。 | `complete` 核对当前 `start` 票据归属：旧票据失败忽略、旧票据成功仍记 `startedPeriod`；轮换时清空旧退避与计数，并按 `startAttemptPeriod` 隔离每轮活跃期预算。Go `TestLiveActivityStaleStartFailureDoesNotBackoffOrSpendReplacementBudget`、`TestLiveActivityStaleStartSuccessPreventsDuplicateStartOnReplacementTicket`、`TestLiveActivityStartAttemptsResetAcrossActivePeriods`。 |
| 等待 `LANGate` 探测槽的单个请求取消后调用 `deny()`，递增全局代次并关闭健康 LAN 连接，还让在途正常探测的成功结果被丢弃。持槽调用方取消同样会覆盖健康状态。 | 调用方上下文取消只对当前调用返回 `probe_timeout`，不修改共享状态或活跃连接；真正探测超时和 OS `Invalidate` 仍立即撤销。Go `TestLANGateWaiterCancelPreservesLiveSocketsAndActiveProbe`、`TestLANGateOwnerCancelFailsClosedWithoutRevokingHealthyGate`。 |
| 上传失败移除活动 `Task` 并标记 `.failed` 后，已排队的 `@MainActor` 进度任务把任务重新写成 `.uploading`，导致原地重试被拒；重开后旧尝试进度也会覆盖新尝试。 | 为每次尝试分配递增 `attemptID`，进度回调与终态结算核对 `ownsAttempt` 且进度更新要求处于 `.uploading`。iOS `testLateProgressCallbackDoesNotResurrectFailedJobOrCorruptRetry`。 |
| `setEnabled(false)` 或 `useSavedRouteOnce` 在 `runtime.stop()` / `preflightConnection` 挂起后未复核代次与主机档案，迟到恢复会清空较新启用线路或向替代主机写入 `.failed`。 | 挂起点后统一用 `ownsRouteOperation` 校验取消状态、控制器代次、活动档案 ID 与 `HostScope`。iOS `testDelayedDisableDoesNotClearNewerEnabledRoute`、`testDelayedSavedRouteFallbackStopDoesNotClearNewerEnabledRoute`、`testDelayedSavedRoutePreflightDoesNotOverwriteReplacementProfileState`。 |
| 旧前台恢复任务在通知对账期间应用退后台并清空内存凭据，对账返回后仍读取最新代次并从 Keychain 重新加载 Token，或被取消后仍发布凭据。 | 前台恢复开始时捕获 `credentialLifecycleGeneration`，对账返回前及 `restoreCredentialsForForeground` 入口与每个 `await` 后核对任务取消与原代次。iOS `NotificationRoutingGateTests` 中的两项前台凭据恢复回归。 |
| `CommandCatalog.list` 发现失败后 `.catch` 未清除 `inflight`，后续查询与强制刷新永久复用失败结果；慢速发现完成还会覆盖更新的 `observeLiveCommands`。 | 为缓存项维护递增修订号，失败时清理当前修订的 `inflight`，成功提交核对修订号，强制刷新开启新修订。Bun `modelsAndCommands.test.ts` 中的两项 `CommandCatalog` 回归。 |
| Live Activity 换票据或向 agentd 登记期间关闭开关或同 `profileID` 重新配对，迟到回调仍按新客户端登记旧绑定票据或把状态改回 `.ready`；立即注销/撤销失败时票据也会被静默丢弃。 | 绑定快照纳入 `profileRevision`，在签发后、解析客户端后与登记后统一核对 `isBindingCurrent`，失效即清理并将失败的注销/撤销落盘至 `LiveActivityRevocationBacklog`（关闭态保持 `.disablePending`）。iOS `LiveActivityBackgroundRegistrationTests` 中的三项重配、关开关与待撤销落盘回归。 |
| 外部持有方的状态在本地进程就绪前已经发布，进程就绪时相同摘要被去重。 | 本地进程与外部登记并存时重新核对持有方。Bun `coldOwnership.test.ts`。 |
| 外部写入冲突后，忽略取消的 ACP 一直占用回合。 | 与显式中断共用超时退役逻辑，仍报告外部冲突。Bun `interruptWatermark.test.ts`。 |
| 失败尝试补入历史时，原生条目的显示序号可能被复用，续页重复或漏读。 | 在不透明游标内记录原生或尝试身份。Bun `historySettlement.test.ts`、`historyPagination.test.ts`。 |

Tailcat 活性检查假设底层关闭完成回调最终返回。目标请求活性检查采用弱公平性，假设一直可完成的请求最终返回。退订的活性检查依赖工作协程运行和上游回应。Claude 持有方的活性检查依赖继续轮询以及回调最终成功。业务层的重试时钟、文件系统语义、APNs 实际交付、第三方 Runtime 以及不同模型间的交错仍需独立验证。

生产网关沿用每个 broker 256 的预算，分别约束等待开始的逻辑消息和等待回复的 RPC 尝试。达到上限时，新提交在写入上游前收到普通 JSON-RPC 错误。已开始后再次使用同一消息 ID 时，上游决定去重，broker 保守保留新登记。网络写入失败仍需要客户端查询队列与历史以确认结果。队列模型中的回收只表示空闲回收，另外存在 TTL 和容量驱逐策略。

锁屏回合模型只比较可识别的回合标识。没有标识的线程状态和审批通知仍使用原逻辑。首次观测到的回合没有可供比较的顺序，缓存回收与进程重启也会结束本地去重范围。

Harness 交互模型的提交点是网关向上游发出应答前的最后一次认领检查。之后到达的取消无法撤回已经发出的 RPC。流退役模型覆盖明确 End 下的本地名额，传输退役模型覆盖本地 Socket 关闭与页面重连。仍需核对完整名额账本、无 End 的 EOF 和远端关闭完成的组合。原传输永久不返回时，同一对象无法重新建连。

ACP 成功载入仍用静默窗口推断回放结束，协议没有回放结束标记。超时模型验证连接隔离，仍需验证成功应答后超出静默窗口的历史帧。Codex 回合交接模型对回合使用明确标识，仍需覆盖缺失标识、终态证据窗口上限及非空闲驱逐。iOS 能力模型尚未覆盖诊断字典的失败语义。

桥接器的匿名清理需要已受理请求最终结束。锁屏批准模型的结算点在本地，运行时协议没有为这条写入提供决定级的权威回执。推送 Provider 模型只检查单进程、同票据的本地 Push 顺序。票据轮换、APNs 接纳与设备交付仍需独立验证。

工作树清理模型把路径替换限制在最终实例检查之前，外部进程介入最终检查和 Git 系统调用之间的区间仍需核对。macOS 自动更新时间模型以单调推进的检查窗口抽象时钟，系统时间回拨和网络回复内容由现有实现或工具链处理。
