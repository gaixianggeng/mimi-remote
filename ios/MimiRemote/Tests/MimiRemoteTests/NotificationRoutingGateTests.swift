import XCTest
@testable import MimiRemote

/// 通知闸门与前台恢复标记的纯逻辑回归。
///
/// 这里覆盖的是 #417 F1 的根因：恢复失败曾经让闸门永远关闭，通知永远留在收件箱。
final class NotificationRoutingGateTests: XCTestCase {
    func testInactiveSceneDoesNotCancelOrDuplicateInFlightResume() {
        XCTAssertEqual(
            ForegroundResumeLifecycleAction.resolve(scenePhase: .inactive, resumeInFlight: true),
            .ignore
        )
        XCTAssertEqual(
            ForegroundResumeLifecycleAction.resolve(scenePhase: .active, resumeInFlight: true),
            .ignore
        )
        XCTAssertEqual(
            ForegroundResumeLifecycleAction.resolve(scenePhase: .background, resumeInFlight: true),
            .cancel
        )
        XCTAssertEqual(
            ForegroundResumeLifecycleAction.resolve(scenePhase: .active, resumeInFlight: false),
            .start
        )
    }

    func testBackgroundCancellationAllowsImmediateActiveResumeBeforeOldTaskExits() {
        var tracker = ForegroundResumeTracker()
        let staleGeneration = tracker.begin()

        XCTAssertTrue(
            tracker.finish(
                generation: staleGeneration,
                outcome: .cancelled,
                profileID: "mac-a"
            )
        )
        XCTAssertEqual(
            ForegroundResumeLifecycleAction.resolve(
                scenePhase: .active,
                resumeInFlight: tracker.isInFlight
            ),
            .start
        )

        let currentGeneration = tracker.begin()
        XCTAssertFalse(tracker.finish(generation: staleGeneration, outcome: .cancelled))
        XCTAssertTrue(tracker.isInFlight, "旧任务退出不能结束刚启动的新前台恢复")
        XCTAssertTrue(tracker.finish(generation: currentGeneration, outcome: .completed))
    }

    func testGateOpensAfterFailedCredentialRestore() {
        var tracker = ForegroundResumeTracker()
        let generation = tracker.begin()
        XCTAssertTrue(tracker.isInFlight)
        XCTAssertTrue(tracker.finish(generation: generation, outcome: .credentialsUnavailable))

        XCTAssertFalse(tracker.isInFlight, "失败也必须清掉进行中标记")
        XCTAssertTrue(
            NotificationRoutingGate.isReady(
                bootstrapped: true,
                sceneActive: true,
                foregroundResumeInFlight: tracker.isInFlight
            ),
            "凭据恢复失败后闸门仍要打开，由路由自己提示并保留通知"
        )
        XCTAssertEqual(tracker.lastOutcome, .credentialsUnavailable)
        XCTAssertTrue(tracker.lastOutcome?.blocksNotificationRouting == true)
    }

    func testGateOpensAfterFailedTailcatRecovery() {
        var tracker = ForegroundResumeTracker()
        let generation = tracker.begin()
        tracker.finish(generation: generation, outcome: .tailcatUnavailable)

        let gate = NotificationRoutingGate(
            bootstrapped: true,
            sceneActive: true,
            foregroundResumeInFlight: tracker.isInFlight
        )
        XCTAssertTrue(gate.isReady)
        XCTAssertNil(gate.closedReason)
        XCTAssertEqual(tracker.lastOutcome, .tailcatUnavailable)
        XCTAssertTrue(tracker.lastOutcome?.blocksNotificationRouting == true)
    }

    func testGateStaysClosedWhileResumeInFlight() {
        var tracker = ForegroundResumeTracker()
        _ = tracker.begin()

        let gate = NotificationRoutingGate(
            bootstrapped: true,
            sceneActive: true,
            foregroundResumeInFlight: tracker.isInFlight
        )
        XCTAssertFalse(gate.isReady)
        XCTAssertEqual(gate.closedReason, .resumeInFlight)
        XCTAssertEqual(gate.closedReason?.rawValue, "resume_in_flight")
    }

    func testOnlySessionOpensCanProceedDuringStartupAndForegroundListRefresh() {
        var tracker = ForegroundResumeTracker()
        tracker.observeScene(active: true)
        XCTAssertEqual(tracker.routingGate(bootstrap: .preparingConnection, opensSession: true).closedReason, .bootstrapping)
        XCTAssertTrue(tracker.routingGate(bootstrap: .refreshingSessions, opensSession: true).isReady)
        XCTAssertFalse(tracker.routingGate(bootstrap: .refreshingSessions, opensSession: false).isReady)

        let failed = tracker.begin()
        tracker.finish(generation: failed, outcome: .tailcatUnavailable, profileID: "mac")
        let current = tracker.begin()
        tracker.connectionReady(generation: failed)
        XCTAssertEqual(tracker.routingGate(bootstrap: .completed, opensSession: true).closedReason, .resumeInFlight)
        tracker.connectionReady(generation: current)
        XCTAssertNil(tracker.outcome(forActiveProfileID: "mac"))
        let gate = tracker.routingGate(bootstrap: .refreshingSessions, opensSession: true)
        XCTAssertTrue(gate.isReady)
        XCTAssertFalse(tracker.routingGate(bootstrap: .completed, opensSession: false).isReady)
        tracker.observeScene(active: false)
        XCTAssertEqual(tracker.routingGate(bootstrap: .completed, opensSession: true).closedReason, .inactive)
        tracker.observeScene(active: true)
        tracker.finish(generation: current, outcome: .completed)
        XCTAssertEqual(tracker.routingGate(bootstrap: .completed, opensSession: true), gate, "列表完成不能取消正在打开的通知")
        XCTAssertTrue(tracker.routingGate(bootstrap: .completed, opensSession: false).isReady)
        _ = tracker.begin()
        XCTAssertFalse(tracker.routingGate(bootstrap: .completed, opensSession: true).isReady)
    }

    @MainActor
    func testNotificationOpensWhileForegroundListIsBlockedAndSurvivesLateResponse() async {
        let project = makeProject(id: "proj_resume_notice")
        let previous = makeSession(id: "previous", projectID: project.id, title: "旧会话", status: "history", source: "codex")
        let target = makeSession(id: "notice", projectID: project.id, title: "通知目标", status: "history", source: "codex")
        let client = BlockingSessionListRefreshClient(projects: [project], page: SessionsPage(sessions: [previous, target]))
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        store.selectedProjectID = project.id
        await store.refreshAll()
        await store.selectSession(previous)
        store.suspendForBackground()
        var tracker = ForegroundResumeTracker()
        tracker.observeScene(active: true)
        let generation = tracker.begin()
        let resume = Task {
            await store.resumeFromForeground {
                tracker.connectionReady(generation: generation)
            }
        }
        await client.waitForBlockedSessionListRefresh()
        XCTAssertTrue(tracker.routingGate(bootstrap: .completed, opensSession: true).isReady)
        let route = SessionNotificationRoute.current(
            profileID: appStore.notificationRoutingProfileID, projectID: project.id, sessionID: target.id
        )
        let result = await store.openSessionFromNotification(route)
        XCTAssertEqual(result, .opened)
        XCTAssertEqual(store.selectedSessionID, target.id)
        XCTAssertEqual(store.conversationStore.messages(for: target.id).last?.content, "历史回答")
        client.releaseBlockedSessionListRefresh()
        await resume.value
        XCTAssertEqual(store.selectedSessionID, target.id)
        XCTAssertEqual(store.connectedSessionID, target.id)
    }

    func testClosedReasonFollowsLifecyclePriority() {
        XCTAssertEqual(
            NotificationRoutingGate(bootstrapped: false, sceneActive: false, foregroundResumeInFlight: true).closedReason,
            .bootstrapping
        )
        XCTAssertEqual(
            NotificationRoutingGate(bootstrapped: true, sceneActive: false, foregroundResumeInFlight: true).closedReason,
            .inactive
        )
        XCTAssertEqual(
            NotificationRoutingGate(bootstrapped: true, sceneActive: true, foregroundResumeInFlight: true).closedReason,
            .resumeInFlight
        )
        XCTAssertFalse(NotificationRoutingGate.isReady(bootstrapped: true, sceneActive: false, foregroundResumeInFlight: false))
        XCTAssertFalse(NotificationRoutingGate.isReady(bootstrapped: false, sceneActive: true, foregroundResumeInFlight: false))
    }

    /// 场景快速抖动：旧任务被取消后 defer 晚于新任务的 begin 才执行，不能把新任务的标记清掉。
    func testStaleGenerationCannotClearNewerInFlightMarker() {
        var tracker = ForegroundResumeTracker()
        let stale = tracker.begin()
        let current = tracker.begin()
        XCTAssertNotEqual(stale, current)

        XCTAssertFalse(tracker.finish(generation: stale, outcome: .cancelled))
        XCTAssertTrue(tracker.isInFlight, "旧任务的 defer 不能打开闸门")
        XCTAssertNil(tracker.lastOutcome, "旧任务的结果不能覆盖记录")
        XCTAssertFalse(
            NotificationRoutingGate.isReady(
                bootstrapped: true,
                sceneActive: true,
                foregroundResumeInFlight: tracker.isInFlight
            )
        )

        XCTAssertTrue(tracker.finish(generation: current, outcome: .completed))
        XCTAssertFalse(tracker.isInFlight)
        XCTAssertEqual(tracker.lastOutcome, .completed)
        XCTAssertFalse(tracker.finish(generation: current, outcome: .failed("twice")), "同一代次不能结束两次")
        XCTAssertEqual(tracker.lastOutcome, .completed)
    }

    func testOnlyRealFailuresBlockNotificationRouting() {
        XCTAssertFalse(ForegroundResumeOutcome.completed.blocksNotificationRouting)
        XCTAssertFalse(ForegroundResumeOutcome.cancelled.blocksNotificationRouting, "取消意味着更新的恢复在接管，不是失败")
        XCTAssertTrue(ForegroundResumeOutcome.credentialsUnavailable.blocksNotificationRouting)
        XCTAssertTrue(ForegroundResumeOutcome.tailcatUnavailable.blocksNotificationRouting)
        XCTAssertTrue(ForegroundResumeOutcome.failed("URLError").blocksNotificationRouting)
        XCTAssertEqual(ForegroundResumeOutcome.credentialsUnavailable.diagnosticReason, "credentials_unavailable")
        XCTAssertEqual(ForegroundResumeOutcome.tailcatUnavailable.diagnosticReason, "tailcat_unavailable")
    }

    /// 场景激活的那一帧，环境里的 scenePhase 已经是 active，而启动前台恢复的回调还没执行。
    /// 闸门读的是恢复 tracker 里由同一个回调登记的镜像，因此在恢复开始前不会提前放行。
    func testGateWaitsForSceneActivationObservedWithResume() {
        var tracker = ForegroundResumeTracker()
        XCTAssertFalse(tracker.sceneActive, "未登记前视为不在前台")
        XCTAssertEqual(gate(for: tracker).closedReason, .inactive)

        tracker.observeScene(active: true)
        let generation = tracker.begin()
        XCTAssertEqual(
            gate(for: tracker).closedReason,
            .resumeInFlight,
            "激活与恢复开始在同一回调登记，中间没有可提前放行的帧"
        )

        tracker.finish(generation: generation, outcome: .completed)
        XCTAssertTrue(gate(for: tracker).isReady)

        tracker.observeScene(active: false)
        XCTAssertEqual(gate(for: tracker).closedReason, .inactive)
    }

    private func gate(for tracker: ForegroundResumeTracker) -> NotificationRoutingGate {
        NotificationRoutingGate(
            bootstrapped: true,
            sceneActive: tracker.sceneActive,
            foregroundResumeInFlight: tracker.isInFlight
        )
    }

    func testResumeFailureIsScopedToTheProfileItHappenedOn() {
        var tracker = ForegroundResumeTracker()
        let generation = tracker.begin()
        XCTAssertTrue(tracker.finish(generation: generation, outcome: .credentialsUnavailable, profileID: "mac-a"))
        XCTAssertEqual(tracker.outcome(forActiveProfileID: "mac-a"), .credentialsUnavailable)
        // 用户切到另一台 Mac 后，旧失败不能再拦截新 Mac 的通知。
        XCTAssertNil(tracker.outcome(forActiveProfileID: "mac-b"))
        XCTAssertNil(tracker.outcome(forActiveProfileID: nil))
    }

    @MainActor
    func testRetiredForegroundTaskCannotRestoreCredentialsAfterBackgroundDuringReconcile() async throws {
        let suiteName = "NotificationRoutingGateTests.CredRestore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profile = ConnectionProfile(
            id: "mac-a",
            displayName: "Mac A",
            endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: nil,
            connectionRoute: .tailscale
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("secret-token-a", profileID: profile.id)

        let appStore = AppStore(defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false)
        XCTAssertEqual(appStore.token, "secret-token-a")

        // First background clears in-memory credentials.
        appStore.suspendCredentialsForBackground()
        XCTAssertEqual(appStore.token, "")
        XCTAssertTrue(appStore.isCredentialMemorySuspended)

        let reconcileGate = AsyncTestGate()
        let scope = ForegroundCredentialRestoreScope(appStore)
        let foregroundTask = Task { @MainActor in
            try await ForegroundResumeLifecycleAction.restoreForegroundCredentials(
                appStore: appStore,
                scope: scope
            ) {
                await reconcileGate.enterAndWait()
            }
        }
        await reconcileGate.waitUntilEntered()

        // Scene returns to background while notification reconciliation is still suspended.
        foregroundTask.cancel()
        appStore.suspendCredentialsForBackground()
        await reconcileGate.release()

        do {
            try await foregroundTask.value
            XCTFail("retired foreground task must throw CancellationError")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(appStore.token, "", "background-cleared token must stay empty")
        XCTAssertTrue(appStore.isCredentialMemorySuspended, "suspended flag must remain set in background")
    }

    @MainActor
    func testCanceledRestoreTaskWithoutGenerationChangeDoesNotRepublishToken() async throws {
        let suiteName = "NotificationRoutingGateTests.CancelRestore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profile = ConnectionProfile(
            id: "mac-a",
            displayName: "Mac A",
            endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: nil,
            connectionRoute: .tailscale
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("secret-token-a", profileID: profile.id)

        let appStore = AppStore(defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false)
        appStore.suspendCredentialsForBackground()
        let originGeneration = appStore.credentialLifecycleGeneration

        // Cancel a task before restoreCredentialsForForeground runs (generation unchanged).
        let canceledTask = Task { @MainActor in
            try await appStore.restoreCredentialsForForeground(
                expectedLifecycleGeneration: originGeneration
            )
        }
        canceledTask.cancel()

        do {
            try await canceledTask.value
            XCTFail("canceled restore task must throw CancellationError")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(appStore.token, "")
        XCTAssertTrue(appStore.isCredentialMemorySuspended)
    }
}

private actor AsyncTestGate {
    private var entered = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func enterAndWait() async {
        entered = true
        let waiters = enterWaiters
        enterWaiters = []
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            enterWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}
