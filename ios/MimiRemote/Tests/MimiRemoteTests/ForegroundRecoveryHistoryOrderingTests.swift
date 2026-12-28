import XCTest
@testable import MimiRemote

/// #790：回前台时当前会话的恢复历史不再排在工作区列表刷新之后。列表只请求首选 Runtime
/// （Codex），它慢或失败时，Claude 会话的历史仍要按自身耗时落地；线程状态校准则仍排在
/// 列表落地之后，晚到的列表快照不能盖掉状态点读。
@MainActor
final class ForegroundRecoveryHistoryOrderingTests: XCTestCase {
    func testRunningTurnReentryKeepsProgressUntilFreshHistoryAndLiveUpdatesArrive() async throws {
        for (fromBackground, kind) in [(false, MessageKind.message), (true, .message), (false, .commentary), (true, .commentary)] {
            let turnID = "running-turn"
            let fixture = makeFixture(status: "running", runtimeProvider: "codex", activeTurnID: turnID)
            let store = fixture.store
            defer { store.disconnectWebSocket() }
            let session = fixture.session
            let user = CodexHistoryMessage(
                id: "user", role: "user", content: "开始任务", createdAt: Date(timeIntervalSince1970: 10),
                turnID: turnID, itemID: "user", turnLifecycle: .inProgress
            )
            fixture.client.historyPage = HistoryMessagesPage(messages: [user])
            await store.refreshAll(autoAttach: false)
            store.takeOverSession(session)
            await store.selectSession(session)
            fixture.socket.emitStatus(.connected)
            await waitUntil("初次接入") { store.webSocketStatus == .connected }
            func emitText(_ text: String, revision: Int) {
                fixture.socket.emitEvent(.assistantDelta(
                    AgentDelta(text: text, role: .assistant, kind: kind),
                    AgentEventMetadata(seq: nil, sessionID: session.id, turnID: turnID, itemID: "answer",
                                       messageID: "appserver:\(turnID):answer", clientMessageID: nil,
                                       revision: revision, createdAt: nil)
                ))
            }
            emitText("当前", revision: 1)
            await waitUntil("离开前已有实时正文") { store.conversationStore.messages(for: session.id).last?.content == "当前" }
            if fromBackground {
                store.suspendForBackground()
            } else {
                store.returnToSessionList()
            }

            fixture.client.blocksHistory = true
            fixture.client.pointReadSession = session
            let reopen = Task {
                if fromBackground {
                    await store.resumeFromForeground()
                } else {
                    await store.selectSession(session)
                }
            }
            await waitUntil("重开时读取最新历史") { fixture.client.blockedHistoryCount == 1 }
            XCTAssertEqual(store.conversationStore.messages(for: session.id).map(\.content), ["开始任务", "当前"])
            XCTAssertNil(store.conversationReadiness(for: session).title, "已有当前回合，fromBackground=\(fromBackground)")
            fixture.client.historyPage = HistoryMessagesPage(messages: [user, CodexHistoryMessage(
                id: "appserver:\(turnID):answer", role: "assistant", kind: kind, content: "当前进展",
                createdAt: Date(timeIntervalSince1970: 20),
                turnID: turnID, itemID: "answer", sendStatus: .sending, turnLifecycle: .inProgress
            )])
            let boundary = HistoryReplayBoundary(runtimeID: UUID(), sessionID: session.id, generation: 1)
            fixture.client.historyPage.replayBoundary = boundary
            fixture.client.releaseBlockedHistory()
            await reopen.value
            await waitUntil("显示离开期间的进展") { store.conversationStore.messages(for: session.id).last?.content == "当前进展" }
            await waitUntil("仅接收恢复首屏之后的新进展") { fixture.socket.historyReplayBoundariesByConnect.last == boundary }
            XCTAssertEqual(fixture.socket.replayBufferedEventsByConnect.last, false)
            XCTAssertNil(store.conversationReadiness(for: session).title)
            fixture.socket.emitStatus(.connected)
            await waitUntil("实时连接恢复") { store.webSocketStatus == .connected }
            emitText("更新", revision: 3)
            await waitUntil("后续进展继续进入同一个气泡") {
                store.conversationStore.messages(for: session.id).map(\.content) == ["开始任务", "当前进展更新"]
            }
        }
    }

    func testNetworkRecoveryTakesOverPendingRunningTurnReopen() async {
        let fixture = await cachedRunningTurnOnList()
        let store = fixture.store
        defer { store.disconnectWebSocket() }
        fixture.client.blocksHistory = true
        await store.selectSession(fixture.session)
        await waitUntil("首次补齐正在等待") { fixture.client.blockedHistoryCount == 1 }
        store.applyNetworkReachabilityStatus(.init(sequence: 1, status: .unsatisfied))
        XCTAssertEqual(store.conversationReadiness(for: fixture.session), .disconnected)
        store.applyNetworkReachabilityStatus(.init(sequence: 2, status: .satisfied))
        let recovery = store.networkRecoveryTask
        await waitUntil("网络恢复接手本轮补齐") { fixture.client.blockedHistoryCount == 2 }
        fixture.client.releaseBlockedHistory()
        await recovery?.value
        await waitUntil("旧请求退出") { store.resumingTurnSelection == nil }
        XCTAssertEqual(store.connectedSessionID, fixture.session.id)
        XCTAssertEqual(fixture.socket.connectedSessionIDs.count, 2)
    }

    func testCachedRunningTurnReopenDoesNotReconnectAfterLeavingAgain() async {
        let fixture = await cachedRunningTurnOnList()
        let store = fixture.store
        fixture.client.blocksHistory = true
        await store.selectSession(fixture.session)
        await waitUntil("缓存可读，后台正在补齐") { fixture.client.blockedHistoryCount == 1 }
        store.returnToSessionList()
        fixture.client.releaseBlockedHistory()
        await waitUntil("重开请求结束") { store.resumingTurnSelection == nil }
        XCTAssertNil(store.selectedSessionID)
        XCTAssertNil(store.connectedSessionID)
        XCTAssertEqual(fixture.socket.connectedSessionIDs.count, 1)
    }

    func testCachedRunningTurnReopenFallsBackToReplayAndReportsNetworkFailure() async {
        let fixture = await cachedRunningTurnOnList()
        let store = fixture.store
        defer { store.disconnectWebSocket() }
        fixture.client.historyError = URLError(.networkConnectionLost)
        await store.selectSession(fixture.session)
        await waitUntil("首屏失败仍恢复实时订阅") { fixture.socket.connectedSessionIDs.count == 2 }
        XCTAssertEqual(fixture.socket.replayBufferedEventsByConnect.last, true)
        XCTAssertEqual(store.conversationReadiness(for: fixture.session), .resumingTurn)
        store.networkReachabilityStatus = .unsatisfied
        XCTAssertEqual(store.conversationReadiness(for: fixture.session), .disconnected)
        store.connectionTermination = .credentialsInvalid
        XCTAssertEqual(store.conversationReadiness(for: fixture.session), .unavailable(.credentialsInvalid))
    }

    private func cachedRunningTurnOnList() async -> Fixture {
        let fixture = makeFixture(status: "running", runtimeProvider: "codex", activeTurnID: "running-turn")
        fixture.client.historyPage = HistoryMessagesPage(messages: [
            CodexHistoryMessage(
                id: "user", role: "user", content: "开始任务", createdAt: Date(timeIntervalSince1970: 10),
                turnID: "running-turn", itemID: "user", turnLifecycle: .inProgress
            )
        ])
        await fixture.store.refreshAll(autoAttach: false)
        fixture.store.takeOverSession(fixture.session)
        await fixture.store.selectSession(fixture.session)
        fixture.store.returnToSessionList()
        return fixture
    }

    func testVerifiedTailcatForegroundPreparesCodexWhileFetchingProjects() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        let client = fixture.client
        let store = fixture.store
        let appStore = store.appStore
        appStore.setTailcatExperimentModeEnabled(true)
        appStore.setTailcatExperimentEndpoint("http://127.0.0.1:49152")
        appStore.connectionStatus = .connected("Tailcat")
        XCTAssertFalse(store.canPrepareTailcatForegroundRuntime, "Connected UI state alone is insufficient")
        appStore.rememberVerifiedTailcatRoute()
        XCTAssertTrue(store.canPrepareTailcatForegroundRuntime)
        client.blocksProjects = true
        client.blocksRuntimePreparation = true

        let refresh = Task { await store.refreshAll(preparesForegroundRuntime: true) }
        await waitUntil("工作区目录与 Codex 配置同时读取") {
            client.blockedProjectsCount == 1 && client.blockedRuntimePreparationCount == 1
        }
        client.releaseBlockedProjects()
        await waitUntil("Codex 配置仍在等待时工作区目录已更新") {
            store.loadedWorkspaceCatalogScope == appStore.activeHostScope
        }
        XCTAssertTrue(client.listRuntimeProviders.isEmpty)
        client.releaseBlockedRuntimePreparation()
        await refresh.value

        XCTAssertEqual(client.listRuntimeProviders.first, "codex")
        appStore.setTailcatExperimentEndpoint("http://127.0.0.1:49153")
        XCTAssertFalse(store.canPrepareTailcatForegroundRuntime, "The replacement route requires its own verification")
    }

    func testForegroundConfigTimeoutDoesNotImmediatelyFallBackToFullDiscovery() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        let appStore = fixture.store.appStore
        appStore.setTailcatExperimentModeEnabled(true)
        appStore.setTailcatExperimentEndpoint("http://127.0.0.1:49152")
        appStore.connectionStatus = .connected("Tailcat")
        appStore.rememberVerifiedTailcatRoute()
        fixture.client.runtimePreparationError = URLError(.timedOut)

        await fixture.store.refreshAll(preparesForegroundRuntime: true)

        XCTAssertNotNil(fixture.store.errorMessage)
        XCTAssertTrue(fixture.client.listRuntimeProviders.isEmpty)
    }

    func testForegroundResumeWithPendingDetailsDoesNotReplayCoveredLifecycle() async {
        for runtime in ["claude", "codex"] {
            let fixture = makeFixture(status: SessionStatus.running.rawValue, runtimeProvider: runtime)
            await enterBackgroundWithSelectedSession(fixture)
            var idle = fixture.session
            idle.status = SessionStatus.idle.rawValue
            fixture.client.pointReadSession = idle
            fixture.client.listPage = SessionsPage(sessions: [idle])
            let messages = recoveredHistoryPage().messages
            fixture.client.historyPage = HistoryMessagesPage(
                messages: messages,
                itemContinuations: [HistoryTurnItemsContinuation(
                    turnID: "recovered", turn: ["id": .string("recovered"), "status": .string("completed")],
                    turnIndex: 0, itemOffset: 0, cursor: nil, pageLimit: 50,
                    threadIsActive: false, isLatestTurn: true, hasVisibleUserMessageBefore: false
                )],
                turnStates: [HistoryTurnState(id: "recovered", lifecycle: .completed)]
            )

            await fixture.store.resumeFromForeground()
            await waitUntil("详情补齐已发出") { fixture.client.blockedHistoryItemsCount == 1 }

            XCTAssertTrue(hasRecoveredAnswer(fixture.store, fixture.session.id))
            XCTAssertEqual(fixture.store.historyLoadedQualityBySessionID[fixture.session.id], .enriching)
            XCTAssertEqual(fixture.socket.replayBufferedEventsByConnect.last, false,
                           "\(runtime)：首屏已对账，详情补齐不能让旧生命周期重新直播")
            XCTAssertFalse(fixture.store.sessionsByID[fixture.session.id]?.isRunning ?? true)

            fixture.client.releaseBlockedHistoryItems(HistoryTurnItemsPage(
                messages: messages, itemIDs: ["rollout:recovered"], continuation: nil
            ))
            await waitUntil("详情补齐完成") {
                fixture.store.historyLoadedQualityBySessionID[fixture.session.id] == .full
            }
            XCTAssertTrue(hasRecoveredAnswer(fixture.store, fixture.session.id), "过程补齐后仍保留最终正文")
        }
    }

    func testFailedHistoryRecoveryKeepsFullReplayFallback() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        await enterBackgroundWithSelectedSession(fixture)
        fixture.client.historyError = URLError(.networkConnectionLost)

        await fixture.store.resumeFromForeground()

        XCTAssertEqual(fixture.socket.replayBufferedEventsByConnect.last, true,
                       "历史读取失败仍需补回离线期间的内容")
    }

    func testIncompleteHistoryNoticeKeepsFullReplayFallback() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        await enterBackgroundWithSelectedSession(fixture)
        fixture.client.historyPage = HistoryMessagesPage(
            messages: recoveredHistoryPage().messages, notice: "历史内容尚不完整"
        )

        await fixture.store.resumeFromForeground()

        XCTAssertEqual(fixture.store.historyLoadedQualityBySessionID[fixture.session.id], .summary)
        XCTAssertEqual(fixture.socket.replayBufferedEventsByConnect.last, true,
                       "缺少完整快照且没有补齐任务时不能省略内容回放")
    }

    func testForegroundRecoveryKeepsNotificationReadForSameSession() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue, runtimeProvider: "codex")
        let store = fixture.store
        defer { store.disconnectWebSocket() }
        await enterBackgroundWithSelectedSession(fixture)
        let client = fixture.client
        client.historyPage = recoveredHistoryPage()
        client.blocksHistory = true
        client.listBehavior = .blocked
        let route = SessionNotificationRoute.current(
            profileID: store.appStore.notificationRoutingProfileID, projectID: fixture.session.projectID,
            sessionID: fixture.session.id, runtimeProvider: "codex"
        )
        var open: Task<SessionNotificationOpenOutcome, Never>?
        let resume = Task {
            await store.resumeFromForeground {
                open = Task { await store.openSessionFromNotification(route) }
                await self.waitUntil("通知先开始读取挂起前的会话") { client.blockedHistoryCount == 1 }
            }
        }
        await waitUntil("恢复任务继续刷新列表") { client.blockedListCount == 1 }
        client.releaseBlockedHistory()
        let outcome = await open?.value
        client.releaseBlockedLists(with: fixture.listPage)
        await resume.value

        XCTAssertEqual(outcome, .opened)
        XCTAssertTrue(hasRecoveredAnswer(store, fixture.session.id))
        XCTAssertEqual(client.historyRequestCount, 2, "只有离开前的首屏和通知直读，旧恢复不能取代通知")
        XCTAssertEqual(fixture.socket.replayBufferedEventsByConnect.last, false, "通知应当拿到成功的首屏")
        XCTAssertEqual(store.connectedSessionID, fixture.session.id, "迟到的恢复列表不能断开通知建立的订阅")
    }

    func testForegroundListRetryKeepsSubscriptionOpenedDuringBackoff() async {
        let gate = SessionListSleepGate()
        let fixture = makeFixture(status: SessionStatus.idle.rawValue, runtimeProvider: "codex",
                                  sessionListSleep: { _ in await gate.wait() })
        let store = fixture.store
        defer { store.disconnectWebSocket() }
        await enterBackgroundWithSelectedSession(fixture)
        fixture.client.listBehavior = .failing
        let resume = Task { await store.resumeFromForeground() }
        await waitUntil("恢复列表失败后进入退避") { gate.waiterCount == 1 }

        let route = SessionNotificationRoute.current(
            profileID: store.appStore.notificationRoutingProfileID, projectID: fixture.session.projectID,
            sessionID: fixture.session.id, runtimeProvider: "codex"
        )
        let outcome = await store.openSessionFromNotification(route)
        XCTAssertEqual(outcome, .opened)
        XCTAssertEqual(store.connectedSessionID, fixture.session.id)
        let completed = fixture.client.completedListCount
        fixture.client.listBehavior = .immediate
        gate.releaseAll()
        await resume.value

        XCTAssertGreaterThan(fixture.client.completedListCount, completed, "列表仍应完成重试")
        XCTAssertEqual(store.connectedSessionID, fixture.session.id, "重试不能接管新的会话选择")
    }

    func testLateForegroundStateReadKeepsNotificationSubscriptionForSameSession() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        let store = fixture.store
        defer { store.disconnectWebSocket() }
        await enterBackgroundWithSelectedSession(fixture)
        let gate = SessionListSleepGate()
        var stale = fixture.session
        stale.status = SessionStatus.running.rawValue
        fixture.client.pointReadSession = stale
        fixture.client.pointReadGate = gate
        let resume = Task { await store.resumeFromForeground() }
        await waitUntil("旧恢复已经采样运行状态") { gate.waiterCount == 1 }

        let route = SessionNotificationRoute.current(
            profileID: store.appStore.notificationRoutingProfileID, projectID: fixture.session.projectID,
            sessionID: fixture.session.id, runtimeProvider: "claude"
        )
        let outcome = await store.openSessionFromNotification(route)
        XCTAssertEqual(outcome, .opened)
        XCTAssertEqual(store.connectedSessionID, fixture.session.id)
        gate.releaseAll()
        await resume.value

        XCTAssertEqual(store.selectedSession?.isRunning, false, "旧点读不能覆盖通知打开后的状态")
        XCTAssertEqual(store.connectedSessionID, fixture.session.id, "旧点读不能断开新订阅")
    }

    func testRecoveryHistoryLandsWhileCodexListIsStillPending() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        let client = fixture.client
        let store = fixture.store
        await enterBackgroundWithSelectedSession(fixture)
        client.historyPage = recoveredHistoryPage()
        client.listBehavior = .blocked
        let completedListsBeforeResume = client.completedListCount

        let resumeTask = Task { await store.resumeFromForeground() }
        await waitUntil("工作区列表进入阻塞") { client.blockedListCount == 1 }
        await waitUntil("恢复历史在列表返回前落地") { self.hasRecoveredAnswer(store, fixture.session.id) }

        XCTAssertEqual(client.historyRequestCount, 2, "选中时一次，回前台恢复一次")
        XCTAssertEqual(client.completedListCount, completedListsBeforeResume, "此时列表仍未返回")
        XCTAssertEqual(client.listRuntimeProviders.last, "codex", "列表只请求首选 Runtime，与 Claude 历史无关")

        client.releaseBlockedLists(with: fixture.listPage)
        await resumeTask.value

        XCTAssertEqual(store.connectedSessionID, fixture.session.id)
        XCTAssertEqual(
            fixture.socket.replayBufferedEventsByConnect.last,
            false,
            "完整历史已对账，重连只做状态回放"
        )
    }

    func testRecoveryHistoryLandsWhileCodexListKeepsFailing() async {
        let gate = SessionListSleepGate()
        let fixture = makeFixture(status: SessionStatus.idle.rawValue, sessionListSleep: { _ in await gate.wait() })
        let client = fixture.client
        let store = fixture.store
        await enterBackgroundWithSelectedSession(fixture)
        client.historyPage = recoveredHistoryPage()
        client.listBehavior = .failing

        let resumeTask = Task { await store.resumeFromForeground() }
        await waitUntil("列表失败后进入退避") { gate.waiterCount == 1 }
        await waitUntil("列表失败期间恢复历史照常落地") { self.hasRecoveredAnswer(store, fixture.session.id) }
        XCTAssertEqual(client.historyRequestCount, 2)
        XCTAssertGreaterThanOrEqual(client.listFailureCount, 1)
        let connectCountBeforeListRecovers = fixture.socket.connectedSessionIDs.count

        client.listBehavior = .immediate
        gate.releaseAll()
        await resumeTask.value

        XCTAssertEqual(fixture.socket.connectedSessionIDs.count, connectCountBeforeListRecovers + 1)
        XCTAssertEqual(store.connectedSessionID, fixture.session.id)
        XCTAssertEqual(fixture.socket.replayBufferedEventsByConnect.last, false)
    }

    /// 列表请求早于状态点读发出。若让点读先落地，晚到的 running 快照会把会话拉回执行中；
    /// 这里的点读状态是 idle（不是 completed），没有本地终态保护兜底，只能靠先后顺序。
    func testStateReadAppliesAfterLateStaleListSnapshot() async {
        let fixture = makeFixture(status: SessionStatus.running.rawValue)
        let client = fixture.client
        let store = fixture.store
        await enterBackgroundWithSelectedSession(fixture)
        var idle = fixture.session
        idle.status = SessionStatus.idle.rawValue
        client.pointReadSession = idle
        client.historyPage = recoveredHistoryPage()
        client.listBehavior = .blocked
        let pointReadsBeforeResume = client.pointReadCount

        let resumeTask = Task { await store.resumeFromForeground() }
        await waitUntil("工作区列表进入阻塞") { client.blockedListCount == 1 }
        await waitUntil("恢复历史先落地") { self.hasRecoveredAnswer(store, fixture.session.id) }
        XCTAssertEqual(client.pointReadCount, pointReadsBeforeResume, "状态点读要等列表落地后再发")

        // 列表快照仍是离开前的 running。
        client.releaseBlockedLists(with: fixture.listPage)
        await resumeTask.value

        XCTAssertEqual(client.pointReadCount, pointReadsBeforeResume + 1)
        XCTAssertEqual(store.sessionsByID[fixture.session.id]?.status, SessionStatus.idle.rawValue)
        XCTAssertEqual(store.sessionsByID[fixture.session.id]?.isRunning, false)
    }

    /// 列表带回更新的签名时，刷新流程会为选中会话补拉历史；恢复 job 仍在途就加入它，
    /// 不再另发一次完整历史。
    func testListWithNewerSnapshotJoinsInFlightRecoveryHistory() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        let client = fixture.client
        let store = fixture.store
        await enterBackgroundWithSelectedSession(fixture)
        var advanced = fixture.session
        advanced.updatedAt = Date(timeIntervalSince1970: 40)
        client.listPage = SessionsPage(sessions: [advanced])
        client.historyPage = recoveredHistoryPage()
        client.blocksHistory = true
        let completedListsBeforeResume = client.completedListCount

        let resumeTask = Task { await store.resumeFromForeground() }
        await waitUntil("恢复历史已发出") { client.blockedHistoryCount == 1 }
        // 客户端返回列表不等于 Store 已应用。恢复 job 是 quiet 的，只有刷新流程应用列表后
        // 为选中会话补拉并加入它时才会升级为前台反馈；等这一步，再放行历史。
        await waitUntil("列表已落地并加入在途恢复历史") {
            store.historyLoadJobsBySessionID[fixture.session.id]?.requiresForegroundReporting == true
        }
        XCTAssertGreaterThan(client.completedListCount, completedListsBeforeResume)
        XCTAssertEqual(store.sessionsByID[fixture.session.id]?.updatedAt, advanced.updatedAt)
        client.releaseBlockedHistory()
        await resumeTask.value

        XCTAssertTrue(hasRecoveredAnswer(store, fixture.session.id))
        XCTAssertEqual(client.historyRequestCount, 2, "选中时一次，恢复一次；列表补拉加入在途 job")
        XCTAssertEqual(fixture.socket.replayBufferedEventsByConnect.last, false)
    }

    /// 评审 #815：列表刷新期间又回后台时，并行发出的恢复历史要随前台恢复一起撤掉，
    /// 迟到的响应不能在后台落地页面。
    func testBackgroundDuringListRefreshCancelsParallelRecoveryHistory() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        let client = fixture.client
        let store = fixture.store
        await enterBackgroundWithSelectedSession(fixture)
        client.historyPage = recoveredHistoryPage()
        client.blocksHistory = true
        client.listBehavior = .blocked
        let connectsBeforeResume = fixture.socket.connectedSessionIDs.count

        let resumeTask = Task { await store.resumeFromForeground() }
        await waitUntil("工作区列表进入阻塞") { client.blockedListCount == 1 }
        await waitUntil("恢复历史已发出") { client.blockedHistoryCount == 1 }
        // 与 RootView 回后台一致：先取消前台恢复任务，再挂起 Store。
        resumeTask.cancel()
        store.suspendForBackground()
        client.releaseBlockedLists(with: fixture.listPage)
        await resumeTask.value

        XCTAssertNil(store.historyLoadJobsBySessionID[fixture.session.id], "提前退出时撤掉本代恢复历史")
        client.releaseBlockedHistory()
        await waitUntil("迟到的历史响应已返回") {
            store.historyFirstPageCacheByKey.keys.contains { $0.sessionID == fixture.session.id }
        }
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(hasRecoveredAnswer(store, fixture.session.id), "后台不落地迟到的恢复历史")
        XCTAssertTrue(store.isAppInBackground)
        XCTAssertNil(store.connectedSessionID)
        XCTAssertEqual(fixture.socket.connectedSessionIDs.count, connectsBeforeResume)
    }

    func testOfflineDuringReconnectBackoffRetainsIdleSubscription() async throws {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue, runtimeProvider: "codex")
        let store = fixture.store
        defer { store.disconnectWebSocket() }
        await store.refreshAll(autoAttach: false)
        await store.selectSession(fixture.session)
        let previousCount = fixture.socket.connectedSessionIDs.count
        XCTAssertEqual(store.connectedSessionID, fixture.session.id)
        store.applyWebSocketStatus(.disconnected, sessionID: fixture.session.id)
        XCTAssertNotNil(store.webSocketReconnectTask)
        XCTAssertNil(store.connectedSessionID)

        store.applyNetworkReachabilityStatus(.init(sequence: 1, status: .unsatisfied))
        XCTAssertNil(store.webSocketReconnectTask)
        XCTAssertEqual(store.networkSuspendedSessionID, fixture.session.id)
        store.applyNetworkReachabilityStatus(.init(sequence: 2, status: .satisfied))
        let recovery = try XCTUnwrap(store.networkRecoveryTask)
        await recovery.value
        XCTAssertNil(store.networkSuspendedSessionID)
        XCTAssertEqual(store.connectedSessionID, fixture.session.id)
        XCTAssertEqual(fixture.socket.connectedSessionIDs.count, previousCount + 1)
    }

    func testNetworkRecoveryTakesOverInFlightForegroundReconnect() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        let store = fixture.store
        await enterBackgroundWithSelectedSession(fixture)
        let connectsBeforeRecovery = fixture.socket.connectedSessionIDs.count
        fixture.client.historyPage = recoveredHistoryPage()
        fixture.client.blocksHistory = true
        let foregroundRecovery = Task { await store.resumeFromForeground() }
        await waitUntil("回前台已开始加载历史") { fixture.client.blockedHistoryCount == 1 }
        let foregroundGeneration = store.recoveryHistoryGeneration

        store.applyNetworkReachabilityStatus(.init(sequence: 1, status: .unsatisfied))
        store.applyNetworkReachabilityStatus(.init(sequence: 2, status: .satisfied))
        let networkRecovery = store.networkRecoveryTask
        await waitUntil("联网恢复已接管") { store.recoveryHistoryGeneration != foregroundGeneration }
        fixture.client.releaseBlockedHistory()
        await networkRecovery?.value
        await foregroundRecovery.value

        XCTAssertEqual(store.connectedSessionID, fixture.session.id)
        XCTAssertEqual(fixture.socket.connectedSessionIDs.count, connectsBeforeRecovery + 1)
        XCTAssertEqual(fixture.socket.replayBufferedEventsByConnect.last, false)
    }

    func testReturningToListDuringNetworkRecoveryDiscardsSuspendedSubscription() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        let store = fixture.store
        await enterBackgroundWithSelectedSession(fixture)
        let connectsBeforeRecovery = fixture.socket.connectedSessionIDs.count
        store.applyNetworkReachabilityStatus(.init(sequence: 1, status: .unsatisfied))
        await store.resumeFromForeground()
        fixture.client.blocksHistory = true
        store.applyNetworkReachabilityStatus(.init(sequence: 2, status: .satisfied))
        let recovery = store.networkRecoveryTask
        await waitUntil("联网恢复已发起历史请求") { fixture.client.blockedHistoryCount == 1 }

        store.returnToSessionList()
        fixture.client.releaseBlockedHistory()
        await recovery?.value

        XCTAssertNil(store.selectedSessionID)
        XCTAssertNil(store.connectedSessionID)
        XCTAssertNil(store.networkSuspendedSessionID)
        XCTAssertEqual(fixture.socket.connectedSessionIDs.count, connectsBeforeRecovery)
    }

    func testResetConnectionDuringForegroundRecoveryDiscardsSuspendedSubscription() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        let store = fixture.store
        await enterBackgroundWithSelectedSession(fixture)
        let connectsBeforeRecovery = fixture.socket.connectedSessionIDs.count
        fixture.client.blocksHistory = true
        let recovery = Task { await store.resumeFromForeground() }
        await waitUntil("前台恢复已发起历史请求") { fixture.client.blockedHistoryCount == 1 }

        store.resetConnectionForSettingsChange()
        fixture.client.releaseBlockedHistory()
        await recovery.value

        XCTAssertEqual(store.selectedSessionID, fixture.session.id)
        XCTAssertNil(store.connectedSessionID)
        XCTAssertNil(store.appLifecycleSuspendedSessionID)
        XCTAssertEqual(fixture.socket.connectedSessionIDs.count, connectsBeforeRecovery)
    }

    func testForegroundResumeSupersedesInFlightNetworkReconnect() async {
        let fixture = makeFixture(status: SessionStatus.idle.rawValue)
        let store = fixture.store
        await enterBackgroundWithSelectedSession(fixture)
        let connectsBeforeRecovery = fixture.socket.connectedSessionIDs.count

        // 离线回前台保留了等待重连的会话。联网恢复发出历史请求后，场景再次激活。
        store.isAppInBackground = false
        store.appLifecycleSuspendedSessionID = nil
        store.networkSuspendedSessionID = fixture.session.id
        fixture.client.historyPage = recoveredHistoryPage()
        fixture.client.blocksHistory = true
        let networkRecovery = Task {
            await store.recoverAfterNetworkBecameAvailable(
                pathGeneration: store.networkPathGeneration,
                hostScope: store.appStore.activeHostScope
            )
        }
        await waitUntil("联网恢复开始加载历史") { fixture.client.blockedHistoryCount == 1 }
        let foregroundRecovery = Task { await store.resumeFromForeground() }
        await waitUntil("新一轮前台恢复接管会话") { fixture.client.blockedHistoryCount == 2 }

        fixture.client.releaseBlockedHistory()
        await networkRecovery.value
        await foregroundRecovery.value

        XCTAssertEqual(fixture.socket.connectedSessionIDs.count, connectsBeforeRecovery + 1)
        XCTAssertEqual(store.connectedSessionID, fixture.session.id)
        XCTAssertEqual(fixture.socket.replayBufferedEventsByConnect.last, false)
    }

    /// #1687：久置退后台重开已缓存运行态时，唤醒线路期间显示「正在连接…」，拉取历史期间切为「正在同步最新进展…」，
    /// 完整首屏确认终态后立即收敛 `isRunning`（不等无关列表完成，也不被晚到旧 running 列表拉回）。
    func testStaleForegroundRecoveryShowsHonestStagesAndConvergesTerminalHistoryBeforeListFinishes() async throws {
        for runtime in ["agy", "codex", "claude"] {
            let turnID = "\(runtime)-turn-7"
            let fixture = makeFixture(status: SessionStatus.running.rawValue, runtimeProvider: runtime, activeTurnID: turnID)
            let store = fixture.store
            defer { store.disconnectWebSocket() }
            let staleStart = Date().addingTimeInterval(-74 * 60)
            let userMsg = CodexHistoryMessage(
                id: "user-\(turnID)", role: "user", content: "继续", createdAt: staleStart,
                turnID: turnID, itemID: "user", turnLifecycle: .inProgress
            )
            fixture.client.historyPage = HistoryMessagesPage(
                messages: [userMsg],
                turnStates: [HistoryTurnState(id: turnID, lifecycle: .inProgress)]
            )
            await enterBackgroundWithSelectedSession(fixture)
            store.recordRuntimeActivity(
                sessionID: fixture.session.id,
                turnStartedAt: staleStart,
                activityAt: staleStart.addingTimeInterval(20)
            )

            // 模拟 RootView 回前台先做 Tailcat 线路预热（此时还未进 resumeFromForeground）。
            store.noteForegroundResumeStarting()
            let warmUpToken = store.beginConnectionWarmUp()
            let warmUpSource = store.conversationStore.timelineSource(for: fixture.session.id)
            let warmUpStatus = try XCTUnwrap(store.timelineFrame(for: fixture.session.id, source: warmUpSource)?.status)
            XCTAssertEqual(warmUpStatus.readiness, .resumingTurn)
            XCTAssertEqual(warmUpStatus.text(at: Date()), L10n.text("ui.connecting"))

            fixture.client.blocksHistory = true
            fixture.client.listBehavior = .blocked
            var idle = fixture.session
            idle.status = SessionStatus.idle.rawValue
            idle.activeTurnID = nil
            fixture.client.pointReadSession = idle
            let completedAt = Date().addingTimeInterval(-30 * 60)
            fixture.client.historyPage = HistoryMessagesPage(
                messages: [
                    userMsg,
                    CodexHistoryMessage(
                        id: "assistant-\(turnID)", role: "assistant", content: "已全部合并并收尾完成",
                        createdAt: completedAt, turnID: turnID, itemID: "assistant",
                        sendStatus: .confirmed, turnLifecycle: .completed
                    )
                ],
                turnStates: [HistoryTurnState(id: turnID, lifecycle: .completed)]
            )

            store.endConnectionWarmUp(warmUpToken)
            let resumeTask = Task { await store.resumeFromForeground() }
            await waitUntil("\(runtime) 恢复历史已发出") { fixture.client.blockedHistoryCount == 1 }
            await waitUntil("\(runtime) 列表刷新进入阻塞") { fixture.client.blockedListCount == 1 }

            let syncingSource = store.conversationStore.timelineSource(for: fixture.session.id)
            let syncingStatus = try XCTUnwrap(store.timelineFrame(for: fixture.session.id, source: syncingSource)?.status)
            XCTAssertEqual(syncingStatus.text(at: Date()), L10n.text("ui.live_status_syncing_progress"))

            // 仅放行历史首屏，列表仍保持阻塞；UI 与运行态应立即收敛。
            fixture.client.releaseBlockedHistory()
            await waitUntil("\(runtime) 权威终态首屏落地即收敛") {
                store.sessionsByID[fixture.session.id]?.isRunning == false
            }
            XCTAssertNil(store.sessionsByID[fixture.session.id]?.activeTurnID)
            let convergedSource = store.conversationStore.timelineSource(for: fixture.session.id)
            XCTAssertNil(store.timelineFrame(for: fixture.session.id, source: convergedSource)?.status)

            // 随后晚到的列表仍是旧 running 快照，不应把已确认终态的会话拉回运行中。
            fixture.client.releaseBlockedLists(with: fixture.listPage)
            await resumeTask.value
            XCTAssertEqual(store.sessionsByID[fixture.session.id]?.isRunning, false)
        }
    }

    /// #1687：从会话列表重开久置的缓存运行会话时，首屏加载期如实显示同步，拿到终态首屏即收敛，无需等 Socket。
    func testReopeningStaleCachedRunningSessionFromListShowsSyncingAndConvergesWithoutSocket() async throws {
        for runtime in ["agy", "codex", "claude"] {
            let turnID = "\(runtime)-list-reopen"
            let fixture = makeFixture(status: SessionStatus.running.rawValue, runtimeProvider: runtime, activeTurnID: turnID)
            let store = fixture.store
            defer { store.disconnectWebSocket() }
            let staleStart = Date().addingTimeInterval(-60 * 60)
            let userMsg = CodexHistoryMessage(
                id: "user-\(turnID)", role: "user", content: "继续", createdAt: staleStart,
                turnID: turnID, itemID: "user", turnLifecycle: .inProgress
            )
            fixture.client.historyPage = HistoryMessagesPage(
                messages: [userMsg],
                turnStates: [HistoryTurnState(id: turnID, lifecycle: .inProgress)]
            )
            await store.refreshAll(autoAttach: false)
            store.takeOverSession(fixture.session)
            await store.selectSession(fixture.session)
            store.returnToSessionList()
            store.recordRuntimeActivity(
                sessionID: fixture.session.id,
                turnStartedAt: staleStart,
                activityAt: staleStart.addingTimeInterval(15)
            )

            fixture.client.blocksHistory = true
            fixture.client.historyPage = HistoryMessagesPage(
                messages: [
                    userMsg,
                    CodexHistoryMessage(
                        id: "assistant-\(turnID)", role: "assistant", content: "已完成",
                        createdAt: Date().addingTimeInterval(-10 * 60), turnID: turnID, itemID: "assistant",
                        sendStatus: .confirmed, turnLifecycle: .completed
                    )
                ],
                turnStates: [HistoryTurnState(id: turnID, lifecycle: .completed)]
            )

            await store.selectSession(fixture.session)
            await waitUntil("\(runtime) 列表重开历史发出") { fixture.client.blockedHistoryCount == 1 }
            let syncingSource = store.conversationStore.timelineSource(for: fixture.session.id)
            let syncingStatus = try XCTUnwrap(store.timelineFrame(for: fixture.session.id, source: syncingSource)?.status)
            XCTAssertEqual(syncingStatus.text(at: Date()), L10n.text("ui.live_status_syncing_progress"))

            fixture.client.releaseBlockedHistory()
            await waitUntil("\(runtime) 列表重开终态收敛") {
                store.sessionsByID[fixture.session.id]?.isRunning == false
            }
            // Socket 从未回报 .connected，终态已收敛。
            XCTAssertNotEqual(store.webSocketStatus, .connected)
            XCTAssertNil(store.sessionsByID[fixture.session.id]?.activeTurnID)
        }
    }

    /// 历史首屏缺失 `turnStates` 时，`resumeCachedTurn` 仍通过点读立即收敛陈旧 running 状态。
    func testReopeningCachedRunningSessionWithoutTurnStatesReconcilesViaPointRead() async {
        let turnID = "legacy-turn"
        let fixture = makeFixture(status: SessionStatus.running.rawValue, runtimeProvider: "agy", activeTurnID: turnID)
        let store = fixture.store
        defer { store.disconnectWebSocket() }
        let userMsg = CodexHistoryMessage(
            id: "user-\(turnID)", role: "user", content: "继续", createdAt: Date().addingTimeInterval(-3600),
            turnID: turnID, itemID: "user", turnLifecycle: .inProgress
        )
        fixture.client.historyPage = HistoryMessagesPage(messages: [userMsg])
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(fixture.session)
        await store.selectSession(fixture.session)
        store.returnToSessionList()

        var idle = fixture.session
        idle.status = SessionStatus.idle.rawValue
        idle.activeTurnID = nil
        fixture.client.pointReadSession = idle
        fixture.client.historyPage = recoveredHistoryPage()
        let pointReadsBefore = fixture.client.pointReadCount

        await store.selectSession(fixture.session)
        await waitUntil("旧通道重开后点读收敛") {
            fixture.client.pointReadCount == pointReadsBefore + 1
                && store.sessionsByID[fixture.session.id]?.isRunning == false
        }
    }

    /// 边界：旧 turn 已完成但同页存在更新的 `.inProgress` 回合时，绝不误清运行态。
    func testAuthoritativeHistoryWithNewerInProgressTurnPreservesRunningState() async {
        let fixture = makeFixture(status: SessionStatus.running.rawValue, runtimeProvider: "agy", activeTurnID: "turn-6")
        let store = fixture.store
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(fixture.session)
        let page = HistoryMessagesPage(
            messages: [
                CodexHistoryMessage(
                    id: "u7", role: "user", content: "继续", createdAt: Date(),
                    turnID: "turn-7", itemID: "u7", turnLifecycle: .inProgress
                )
            ],
            turnStates: [
                HistoryTurnState(id: "turn-6", lifecycle: .completed),
                HistoryTurnState(id: "turn-7", lifecycle: .inProgress),
            ]
        )
        store.applyHistoryFirstPage(page, sessionID: fixture.session.id)
        XCTAssertTrue(store.sessionsByID[fixture.session.id]?.isRunning == true)
    }

    /// PR #1694 P2 回归：完整绕过缓存的历史刷新是唯一完成证据时，不能提前清掉 `activeTurnID` 绕过
    /// `reconcileTurnCompletionFromHistoryPage`，必须解除等待项的 `expectedTurnID` 并推进排队消息派发。
    func testAuthoritativeBypassHistoryRefreshAdvancesWaitingQueuedTurn() async {
        let fixture = makeFixture(status: SessionStatus.running.rawValue, runtimeProvider: "codex", activeTurnID: "turn-q1")
        let store = fixture.store
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(fixture.session)
        await store.selectSession(fixture.session)
        fixture.socket.onStatus?(.connected)

        let queuedEntry = QueuedTurnEntry(
            sessionID: fixture.session.id,
            projectID: fixture.session.projectID,
            payload: CodexAppServerTurnPayload(prompt: "下一条排队指令"),
            clientMessageID: "queued-followup-1",
            intent: .standard,
            dispatchState: .waiting,
            expectedTurnID: "turn-q1"
        )
        XCTAssertTrue(store.mutateAndPersistQueuedTurns {
            store.queuedRunningTurnsBySessionID[fixture.session.id] = [queuedEntry]
        })

        fixture.client.historyPage = HistoryMessagesPage(
            messages: [
                CodexHistoryMessage(
                    id: "done-q1", role: "assistant", content: "第一轮已完成",
                    createdAt: Date(timeIntervalSince1970: 500),
                    turnID: "turn-q1", itemID: "done-q1",
                    sendStatus: .confirmed, turnLifecycle: .completed
                )
            ],
            turnStates: [HistoryTurnState(id: "turn-q1", lifecycle: .completed)]
        )

        let loaded = await store.loadHistory(
            for: fixture.session,
            quiet: true,
            loadMode: .full,
            force: true
        )
        XCTAssertTrue(loaded)
        await waitUntil("权威历史收敛后应清空 activeTurnID 并立即派发排队后续指令") {
            store.sessionsByID[fixture.session.id]?.isRunning == false
                && store.sessionsByID[fixture.session.id]?.activeTurnID == nil
                && fixture.socket.sentTurns.contains(where: { $0.clientMessageID == "queued-followup-1" })
        }
        XCTAssertNil(store.queuedRunningTurnsBySessionID[fixture.session.id]?.first?.expectedTurnID)
        XCTAssertEqual(store.queuedRunningTurnsBySessionID[fixture.session.id]?.first?.dispatchState, .dispatching)
    }

    /// 直接通过 `applyHistoryFirstPage` 触发权威收敛时，同样要解除绑定的 `expectedTurnID` 与
    /// accepted-start 门闩，并保持对重复 `blockedCompletionID` 门闩的保护。
    func testDirectApplyHistoryFirstPageConvergenceReconcilesQueuedTurnBarriers() async {
        let fixture = makeFixture(status: SessionStatus.running.rawValue, runtimeProvider: "codex", activeTurnID: "turn-q2")
        let store = fixture.store
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(fixture.session)
        await store.selectSession(fixture.session)
        fixture.socket.onStatus?(.connected)
        await waitUntil("主连接已就绪") { store.webSocketStatus == .connected }

        let waitingItem = QueuedTurnEntry(
            sessionID: fixture.session.id,
            projectID: fixture.session.projectID,
            payload: CodexAppServerTurnPayload(prompt: "被门闩挡住的后续项"),
            clientMessageID: "queued-barrier-1",
            intent: .standard,
            dispatchState: .waiting,
            expectedTurnID: "turn-q2",
            waitsForAcceptedTurnStart: true,
            blockedCompletionID: "turn-prev"
        )
        XCTAssertTrue(store.mutateAndPersistQueuedTurns {
            store.queuedRunningTurnsBySessionID[fixture.session.id] = [waitingItem]
        })

        let page = HistoryMessagesPage(
            messages: [
                CodexHistoryMessage(
                    id: "done-q2", role: "assistant", content: "第二轮已完成",
                    createdAt: Date(timeIntervalSince1970: 600),
                    turnID: "turn-q2", itemID: "done-q2",
                    sendStatus: .confirmed, turnLifecycle: .completed
                )
            ],
            turnStates: [HistoryTurnState(id: "turn-q2", lifecycle: .completed)]
        )
        store.applyHistoryFirstPage(page, sessionID: fixture.session.id)

        XCTAssertEqual(store.sessionsByID[fixture.session.id]?.isRunning, false)
        XCTAssertNil(store.sessionsByID[fixture.session.id]?.activeTurnID)
        XCTAssertNil(store.queuedRunningTurnsBySessionID[fixture.session.id]?.first?.expectedTurnID)
        XCTAssertNil(store.queuedRunningTurnsBySessionID[fixture.session.id]?.first?.waitsForAcceptedTurnStart)
        XCTAssertEqual(store.queuedRunningTurnsBySessionID[fixture.session.id]?.first?.dispatchState, .dispatching)
        XCTAssertTrue(fixture.socket.sentTurns.contains(where: { $0.clientMessageID == "queued-barrier-1" }))

        // 边界：若队列门闩明确等待上一轮 `turn-q3` 后的新 turn 启动（blockedCompletionID == "turn-q3"），
        // 重复收到 `turn-q3` 完成的历史页不得提前释放门闩。
        let guarded = makeFixture(status: SessionStatus.running.rawValue, runtimeProvider: "codex", activeTurnID: "turn-q3")
        await guarded.store.refreshAll(autoAttach: false)
        guarded.store.takeOverSession(guarded.session)
        await guarded.store.selectSession(guarded.session)
        guarded.socket.onStatus?(.connected)
        await waitUntil("门闩保护用例主连接已就绪") { guarded.store.webSocketStatus == .connected }
        let blockedItem = QueuedTurnEntry(
            sessionID: guarded.session.id,
            projectID: guarded.session.projectID,
            payload: CodexAppServerTurnPayload(prompt: "重复完成不能放行"),
            clientMessageID: "queued-blocked-1",
            intent: .standard,
            dispatchState: .waiting,
            expectedTurnID: "turn-q3",
            waitsForAcceptedTurnStart: true,
            blockedCompletionID: "turn-q3"
        )
        XCTAssertTrue(guarded.store.mutateAndPersistQueuedTurns {
            guarded.store.queuedRunningTurnsBySessionID[guarded.session.id] = [blockedItem]
        })
        guarded.store.applyHistoryFirstPage(
            HistoryMessagesPage(
                messages: [
                    CodexHistoryMessage(
                        id: "done-q3", role: "assistant", content: "第三轮已完成",
                        createdAt: Date(timeIntervalSince1970: 700),
                        turnID: "turn-q3", itemID: "done-q3",
                        sendStatus: .confirmed, turnLifecycle: .completed
                    )
                ],
                turnStates: [HistoryTurnState(id: "turn-q3", lifecycle: .completed)]
            ),
            sessionID: guarded.session.id
        )
        XCTAssertEqual(guarded.store.queuedRunningTurnsBySessionID[guarded.session.id]?.first?.waitsForAcceptedTurnStart, true)
        XCTAssertFalse(guarded.socket.sentTurns.contains(where: { $0.clientMessageID == "queued-blocked-1" }))
    }

    /// 已有已协商能力且未发生断线脏标记时，回前台 `/api/version` 并行刷新，不阻塞当前会话首屏恢复。
    func testForegroundCapabilityRefreshRunsInParallelWhenAlreadyNegotiated() async throws {
        let project = makeProject(id: "proj_cap_parallel")
        let session = makeSession(
            id: "agy_cap_parallel",
            projectID: project.id,
            title: "AGY",
            status: SessionStatus.running.rawValue,
            source: "agy",
            runtimeProvider: "agy",
            activeTurnID: "turn-1"
        )
        let client = ForegroundRecoveryOrderingClient(projects: [project], listPage: SessionsPage(sessions: [session]))
        let gate = SessionListSleepGate()
        let suiteName = "MimiRemoteTests.CapParallel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let versionResponse = VersionResponse(
            name: "mimi-agentd",
            version: "1.0.0",
            installationID: "inst-test",
            capabilities: ["interactive_artifact_v1"]
        )
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in },
            routeVersionProbe: { _, _, _ in
                await gate.wait()
                return versionResponse
            }
        )
        appStore.token = "test-token"
        appStore.replaceCapabilityNegotiation(
            versionResponse.capabilityNegotiation,
            preserving: appStore.activeHostState
        )
        appStore.needsCapabilityRefreshAfterDisconnect = false
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { socket },
            networkPathStatusSource: TestNetworkPathStatusSource(initialStatus: .satisfied)
        )
        store.settleInitialSessionLibrary(profileID: appStore.activeHostScope.profileID)
        store.selectedProjectID = project.id
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(session)
        await store.selectSession(session)
        store.suspendForBackground()

        client.historyPage = HistoryMessagesPage(
            messages: [
                CodexHistoryMessage(
                    id: "done", role: "assistant", content: "已完成", createdAt: Date(),
                    turnID: "turn-1", itemID: "done", sendStatus: .confirmed, turnLifecycle: .completed
                )
            ],
            turnStates: [HistoryTurnState(id: "turn-1", lifecycle: .completed)]
        )
        var idle = session
        idle.status = SessionStatus.idle.rawValue
        idle.activeTurnID = nil
        client.pointReadSession = idle

        let resumeTask = Task { await store.resumeFromForeground() }
        await waitUntil("能力刷新已发出并阻塞") { gate.waiterCount == 1 }
        await waitUntil("能力刷新尚未返回时，单会话恢复历史已先落地并收敛运行态") {
            store.sessionsByID[session.id]?.isRunning == false
        }
        gate.releaseAll()
        await resumeTask.value
    }

    // MARK: - Fixture

    private struct Fixture {
        let session: AgentSession
        let listPage: SessionsPage
        let client: ForegroundRecoveryOrderingClient
        let socket: MockWebSocketClient
        let store: SessionStore
    }

    private func makeFixture(
        status: String,
        runtimeProvider: String = "claude",
        activeTurnID: TurnID? = nil,
        sessionListSleep: @escaping (UInt64) async -> Void = { _ in }
    ) -> Fixture {
        let project = makeProject(id: "proj_gh790_foreground")
        let session = makeSession(
            id: "\(runtimeProvider)_gh790_selected",
            projectID: project.id,
            title: "Claude 会话",
            status: status,
            source: runtimeProvider,
            runtimeProvider: runtimeProvider,
            activeTurnID: activeTurnID
        )
        let listPage = SessionsPage(sessions: [session])
        let client = ForegroundRecoveryOrderingClient(projects: [project], listPage: listPage)
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { socket },
            networkPathStatusSource: TestNetworkPathStatusSource(initialStatus: .satisfied),
            sessionListSleep: sessionListSleep
        )
        // 本夹具从已加载过的会话回前台；首屏计时不能占用只用于列表退避的睡眠门闩。
        store.settleInitialSessionLibrary(profileID: appStore.activeHostScope.profileID)
        store.selectedProjectID = project.id
        return Fixture(session: session, listPage: listPage, client: client, socket: socket, store: store)
    }

    private func enterBackgroundWithSelectedSession(
        _ fixture: Fixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await fixture.store.refreshAll(autoAttach: false)
        if fixture.session.isRunning {
            // 别的客户端在跑的会话只能旁观、不建连接；本机接管后才是回前台要重连的会话。
            fixture.store.takeOverSession(fixture.session)
        }
        await fixture.store.selectSession(fixture.session)
        XCTAssertEqual(fixture.client.historyRequestCount, 1, file: file, line: line)
        XCTAssertEqual(fixture.store.connectedSessionID, fixture.session.id, file: file, line: line)
        fixture.store.suspendForBackground()
    }

    private func recoveredHistoryPage() -> HistoryMessagesPage {
        HistoryMessagesPage(messages: [
            CodexHistoryMessage(
                id: "rollout:recovered",
                role: "assistant",
                content: "后台期间完成的回答",
                createdAt: Date(timeIntervalSince1970: 30)
            )
        ])
    }

    private func hasRecoveredAnswer(_ store: SessionStore, _ sessionID: SessionID) -> Bool {
        store.conversationStore.messages(for: sessionID).contains { $0.content == "后台期间完成的回答" }
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("等待超时：\(description)", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

/// 列表可立即返回、挂起或失败，历史可立即返回或挂起；记录请求次数，观察回前台时的先后。
@MainActor
private final class ForegroundRecoveryOrderingClient: SessionStoreAPIClient {
    enum ListBehavior {
        case immediate
        case blocked
        case failing
    }

    let projectsResult: [AgentProject]
    var listPage: SessionsPage
    var listBehavior: ListBehavior = .immediate
    var historyPage = HistoryMessagesPage(messages: [
        CodexHistoryMessage(id: "rollout:initial", role: "assistant", content: "离开前的回答", createdAt: Date(timeIntervalSince1970: 10))
    ])
    var blocksHistory = false
    var historyError: Error?
    var pointReadSession: AgentSession?
    var pointReadGate: SessionListSleepGate?
    private(set) var completedListCount = 0
    private(set) var listFailureCount = 0
    private(set) var listRuntimeProviders: [String] = []
    private(set) var historyRequestCount = 0
    private(set) var pointReadCount = 0
    var blocksProjects = false
    var blocksRuntimePreparation = false
    var runtimePreparationError: Error?
    private var blockedProjects: [CheckedContinuation<Void, Never>] = []
    private var blockedRuntimePreparation: [CheckedContinuation<Void, Never>] = []

    var blockedProjectsCount: Int { blockedProjects.count }
    var blockedRuntimePreparationCount: Int { blockedRuntimePreparation.count }

    private var blockedLists: [CheckedContinuation<SessionsPage, Error>] = []
    private var blockedHistory: [CheckedContinuation<Void, Never>] = []
    private var blockedHistoryItems: [CheckedContinuation<HistoryTurnItemsPage, Error>] = []

    var blockedListCount: Int { blockedLists.count }
    var blockedHistoryCount: Int { blockedHistory.count }
    var blockedHistoryItemsCount: Int { blockedHistoryItems.count }

    init(projects: [AgentProject], listPage: SessionsPage) {
        self.projectsResult = projects
        self.listPage = listPage
    }

    func releaseBlockedLists(with page: SessionsPage) {
        let continuations = blockedLists
        blockedLists = []
        completedListCount += continuations.count
        continuations.forEach { $0.resume(returning: page) }
    }

    func releaseBlockedHistory() {
        blocksHistory = false
        let continuations = blockedHistory
        blockedHistory = []
        continuations.forEach { $0.resume() }
    }

    func releaseBlockedHistoryItems(_ page: HistoryTurnItemsPage) {
        let continuations = blockedHistoryItems
        blockedHistoryItems = []
        continuations.forEach { $0.resume(returning: page) }
    }

    func historyTurnItemsPage(
        sessionID: SessionID,
        continuation: HistoryTurnItemsContinuation
    ) async throws -> HistoryTurnItemsPage {
        try await withCheckedThrowingContinuation { blockedHistoryItems.append($0) }
    }

    func projects() async throws -> [AgentProject] {
        if blocksProjects { await withCheckedContinuation { blockedProjects.append($0) } }
        return projectsResult
    }

    func prepareForegroundRuntime() async throws -> String? {
        if let runtimePreparationError { throw runtimePreparationError }
        if blocksRuntimePreparation { await withCheckedContinuation { blockedRuntimePreparation.append($0) } }
        return "codex"
    }

    func releaseBlockedProjects() {
        blocksProjects = false
        let continuations = blockedProjects
        blockedProjects = []
        continuations.forEach { $0.resume() }
    }

    func releaseBlockedRuntimePreparation() {
        blocksRuntimePreparation = false
        let continuations = blockedRuntimePreparation
        blockedRuntimePreparation = []
        continuations.forEach { $0.resume() }
    }

    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        listPage.sessions
    }

    func sessionsPage(projectID: String?, cursor: String?, limit: Int?) async throws -> SessionsPage {
        listPage
    }

    func sessionsPage(
        workspace: AgentWorkspace,
        runtimeProvider: String,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        listRuntimeProviders.append(runtimeProvider)
        switch listBehavior {
        case .immediate:
            completedListCount += 1
            return listPage
        case .failing:
            listFailureCount += 1
            throw AgentAPIError.server(status: 503, message: "thread/list unavailable")
        case .blocked:
            return try await withCheckedThrowingContinuation { blockedLists.append($0) }
        }
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        pointReadCount += 1
        guard let pointReadSession, pointReadSession.id == id else {
            throw MockError.unimplemented
        }
        if let gate = pointReadGate {
            pointReadGate = nil
            await gate.wait()
        }
        return SessionResponse(session: pointReadSession)
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        try await messagesPage(sessionID: sessionID, before: before, limit: limit).messages
    }

    func messagesPage(sessionID: String, before: String?, limit: Int?) async throws -> HistoryMessagesPage {
        historyRequestCount += 1
        if let historyError { throw historyError }
        if blocksHistory {
            await withCheckedContinuation { blockedHistory.append($0) }
        }
        return historyPage
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        throw MockError.unimplemented
    }

    func stopSession(id: String) async throws {
        throw MockError.unimplemented
    }
}

/// 让列表失败后的退避停住，测试决定何时进入下一轮。
@MainActor
private final class SessionListSleepGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var waiterCount: Int { waiters.count }

    func wait() async {
        await withCheckedContinuation { waiters.append($0) }
    }

    func releaseAll() {
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}
