import XCTest
@testable import MimiRemote

/// 验证 PR-1 观测基线的核心契约：
/// 1. 并发重叠 interval 独立配对且不遗漏 `end`；
/// 2. 开关关闭时高频埋点与计数器保持静默；
/// 3. 实发 RPC 计数下沉至真实发送点（single-flight 命中不重复计数、child-dense 多页补齐逐页计数）；
/// 4. 「全部」模式 `pumpPages` 仅记尝试与 `-32080` 重试上下文，不重复计数实发 RPC；
/// 5. 区分两层取消（`page_task` vs `transport`），覆盖单运行时与「全部」模式；
/// 6. 离线连续事件流驱动器在不连外部 WebSocket 时持续向 Store 注入事件。
@MainActor
final class WorkspaceSwipePerfDiagnosticsTests: XCTestCase {
    private var previousHighFrequency = false
    private var previousCounters = false

    override func setUp() {
        super.setUp()
        previousHighFrequency = WorkspaceSwipeSignpost.isHighFrequencyEnabled
        previousCounters = WorkspaceSwipeSignpost.isCountersEnabled
        WorkspaceSwipeSignpost.setHighFrequencyEnabled(true)
        WorkspaceSwipeSignpost.setCountersEnabled(true)
        WorkspaceSwipeSignpost.resetCounters()
    }

    override func tearDown() {
        WorkspaceSwipeSignpost.resetCounters()
        WorkspaceSwipeSignpost.setHighFrequencyEnabled(previousHighFrequency)
        WorkspaceSwipeSignpost.setCountersEnabled(previousCounters)
        super.tearDown()
    }

    func testConcurrentIntervalsPairWithDistinctIDs() {
        let first = WorkspaceSwipeSignpost.beginRPC(method: "thread/list", fallbackRuntime: "codex")
        let second = WorkspaceSwipeSignpost.beginRPC(method: "thread/list", fallbackRuntime: "claude")
        let third = WorkspaceSwipeSignpost.beginLogicalRefresh(
            workspaceID: "perf-ws-00",
            runtime: "all",
            mode: .all,
            reason: .swipe
        )

        let mid = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(mid.intervalBeginCount, 3)
        XCTAssertEqual(mid.activeIntervalCount, 3)
        XCTAssertEqual(mid.distinctTokenIDCount, 3)

        // 乱序结束并验证重复 end 幂等（既不触发 OSSignposter 二次 end 断言，也不重复累加计数）。
        WorkspaceSwipeSignpost.endRPC(second, outcome: .ok)
        WorkspaceSwipeSignpost.endRPC(second, outcome: .ok)
        WorkspaceSwipeSignpost.endLogicalRefresh(third, outcome: .ok)
        WorkspaceSwipeSignpost.endLogicalRefresh(third, outcome: .cancelled)
        WorkspaceSwipeSignpost.endRPC(first, outcome: .rateLimited)
        WorkspaceSwipeSignpost.endRPC(first, outcome: .rateLimited)

        let end = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(end.intervalBeginCount, 3)
        XCTAssertEqual(end.intervalEndCount, 3)
        XCTAssertEqual(end.activeIntervalCount, 0)
        XCTAssertEqual(end.rpcSentCount, 2)
        XCTAssertEqual(end.rpcRateLimitedCount, 1)
    }

    func testGatingSuppressesHighFrequencyAndCountersWhenDisabled() {
        WorkspaceSwipeSignpost.setHighFrequencyEnabled(false)
        WorkspaceSwipeSignpost.setCountersEnabled(false)
        WorkspaceSwipeSignpost.resetCounters()

        let bodyToken = WorkspaceSwipeSignpost.beginRootBody(projectCount: 12, isAll: false)
        XCTAssertNil(bodyToken)
        WorkspaceSwipeSignpost.recordGeometryTick(0.25)
        WorkspaceSwipeSignpost.recordHarnessPollWakeup(stream: .events)
        WorkspaceSwipeSignpost.recordHarnessPollWakeup(stream: .followBatch)
        WorkspaceSwipeSignpost.recordHarnessPollWakeup(stream: .followNext)
        WorkspaceSwipeSignpost.recordCancel(layer: .pageTask, mode: .single, cause: .scopeChange)

        let snap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(snap.rootBodyCount, 0)
        XCTAssertEqual(snap.geometryTickCount, 0)
        XCTAssertEqual(snap.harnessWakeupEventsCount, 0)
        XCTAssertEqual(snap.harnessWakeupFollowBatchCount, 0)
        XCTAssertEqual(snap.harnessWakeupFollowNextCount, 0)
        XCTAssertEqual(snap.cancelPageTaskCount, 0)
        XCTAssertEqual(snap.intervalBeginCount, 0)
    }

    func testSingleFlightReuseDoesNotDoubleCountRealRPC() async throws {
        var config = DebugWorkspacePerfClientConfig()
        config.workspaceCount = 2
        config.sessionsPerWorkspace = 10
        config.pageDelayMilliseconds = 0
        config.pageSize = 20
        let client = DebugWorkspacePerfAPIClient(config: config)
        client.setPaused(true)

        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.setProjectsIfChanged(client.seededProjects)
        store.setRecentWorkspacesIfChanged(client.seededWorkspaces)
        let project = client.seededProjects[0]

        WorkspaceSwipeSignpost.resetCounters()

        let taskA = Task { @MainActor in
            try await store.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "codex",
                cursor: nil,
                limit: 20
            )
        }
        // 让第一个请求先占住 Codex 首屏 canonical single-flight。
        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))

        let taskB = Task { @MainActor in
            try await store.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "codex",
                cursor: nil,
                limit: 20
            )
        }
        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))

        client.setPaused(false)
        _ = try await taskA.value
        _ = try await taskB.value

        let snap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(snap.refreshAttemptCount, 2, "两次并发调用应各自记为 1 次尝试")
        XCTAssertEqual(snap.reuseSharedInFlightCount, 1, "第二次调用应命中 single-flight 复用")
        XCTAssertEqual(snap.rpcSentCount, 1, "命中 single-flight 时真实发送点 RPC 只应计数 1 次")
        XCTAssertEqual(client.recordedRequests().count, 1)
        XCTAssertEqual(snap.activeIntervalCount, 0)
    }

    func testMultiPageChildDenseFillCountsEveryRealRPCSend() async throws {
        var config = DebugWorkspacePerfClientConfig()
        config.workspaceCount = 1
        config.sessionsPerWorkspace = 25
        config.pageDelayMilliseconds = 0
        config.pageSize = 10
        config.childDensePages = true
        let client = DebugWorkspacePerfAPIClient(config: config)

        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.setProjectsIfChanged(client.seededProjects)
        store.setRecentWorkspacesIfChanged(client.seededWorkspaces)
        let project = client.seededProjects[0]

        WorkspaceSwipeSignpost.resetCounters()
        _ = try await store.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "claude",
            cursor: nil,
            limit: 20,
            fillsPresentationWindow: true
        )

        let snap = WorkspaceSwipeSignpost.snapshot()
        let recorded = client.recordedRequests().count
        XCTAssertGreaterThan(recorded, 1, "child-dense 首页应触发多页 opaque cursor 补齐")
        XCTAssertEqual(snap.refreshAttemptCount, 1, "上层仅发起 1 次分页尝试")
        XCTAssertEqual(snap.rpcSentCount, recorded, "实发 RPC 必须与底层真实分页请求数严格一致")
        XCTAssertEqual(snap.rpcSentByRuntime["claude"], recorded)
        XCTAssertEqual(snap.activeIntervalCount, 0)
    }

    func testMergedCoordinatorCountsRetryContextAndRealRPCSeparately() async throws {
        var config = DebugWorkspacePerfClientConfig()
        config.workspaceCount = 1
        config.sessionsPerWorkspace = 10
        config.pageDelayMilliseconds = 5
        config.pageSize = 20
        config.injectRateLimitOnce = true
        config.rateLimitRetryAfterMilliseconds = 15
        let client = DebugWorkspacePerfAPIClient(config: config)

        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.setProjectsIfChanged(client.seededProjects)
        store.setRecentWorkspacesIfChanged(client.seededWorkspaces)
        store.availableRuntimeProviders = ["codex", "claude"]

        let project = client.seededProjects[0]
        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex, .claude]
        )

        WorkspaceSwipeSignpost.resetCounters()
        await coordinator.refresh(
            project: project,
            key: key,
            sessionStore: store,
            reason: .swipe
        )

        let snap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(snap.logicalRefreshAllCount, 1)
        XCTAssertGreaterThanOrEqual(snap.refreshAttemptRetryCount, 1, "-32080 退避重试应记在 attempt 上下文")
        XCTAssertEqual(snap.rpcRateLimitedCount, 1, "真实发送点应记录 1 次 rate_limited")
        XCTAssertEqual(
            snap.rpcSentAllCount,
            client.recordedRequests().count,
            "「全部」模式实发 RPC 计数必须与真实发送点一致"
        )
        XCTAssertEqual(snap.activeIntervalCount, 0)
    }

    func testTwoLayerCancellationDistinguishesPageTaskAndTransport() async throws {
        var config = DebugWorkspacePerfClientConfig()
        config.workspaceCount = 2
        config.sessionsPerWorkspace = 10
        config.pageDelayMilliseconds = 400
        config.pageSize = 20
        let client = DebugWorkspacePerfAPIClient(config: config)

        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.setProjectsIfChanged(client.seededProjects)
        store.setRecentWorkspacesIfChanged(client.seededWorkspaces)
        store.availableRuntimeProviders = ["codex", "claude"]

        let project = client.seededProjects[0]

        // 1) 单运行时（Claude，直接透传任务取消到传输层）
        WorkspaceSwipeSignpost.resetCounters()
        let owner = WorkspaceSessionRefreshOwner()
        let key = WorkspaceSessionPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            runtimeProvider: "claude"
        )
        let singleTask = Task { @MainActor in
            await owner.refresh(key: key) {
                _ = try? await store.workspaceRuntimeSessionsPage(
                    projectID: project.id,
                    runtimeProvider: "claude",
                    cursor: nil,
                    limit: 20
                )
            }
        }
        try await Task.sleep(for: .milliseconds(40))
        owner.cancelAll(cause: .scopeChange)
        await singleTask.value

        let singleSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(singleSnap.cancelPageTaskSingleCount, 1, "应记录单运行时页面任务取消")
        XCTAssertGreaterThanOrEqual(singleSnap.cancelTransportSingleCount, 1, "应记录单运行时传输层取消")
        XCTAssertEqual(singleSnap.activeIntervalCount, 0)

        // 2) 「全部」模式取消
        WorkspaceSwipeSignpost.resetCounters()
        let coordinator = WorkspaceMergedSessionCoordinator()
        let mergedKey = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex, .claude]
        )
        let mergedTask = Task { @MainActor in
            await coordinator.refresh(project: project, key: mergedKey, sessionStore: store, reason: .swipe)
        }
        try await Task.sleep(for: .milliseconds(40))
        mergedTask.cancel()
        await mergedTask.value

        let mergedSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertGreaterThanOrEqual(mergedSnap.cancelPageTaskAllCount, 1, "应记录「全部」模式页面任务取消")
        XCTAssertGreaterThanOrEqual(mergedSnap.cancelTransportAllCount, 1, "应记录「全部」模式非共享流传输取消")
        XCTAssertEqual(mergedSnap.activeIntervalCount, 0)
    }

    func testOfflineContinuousEventStreamDriverEmitsEventsIntoStore() async {
        let client = DebugWorkspacePerfAPIClient()
        let appStore = makeIsolatedAppStore()
        let conversationStore = ConversationStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore(),
            clientFactory: { client },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.setProjectsIfChanged(client.seededProjects)
        store.setRecentWorkspacesIfChanged(client.seededWorkspaces)
        let bgSession = client.backgroundStreamSession()
        store.sessions = [bgSession]
        store.selectedSessionID = bgSession.id

        let driver = DebugWorkspacePerfEventStreamDriver()
        WorkspaceSwipeSignpost.resetCounters()
        for tick in 1...4 {
            await driver.emitSingleEvent(tick: tick, into: store, sessionID: bgSession.id)
        }

        XCTAssertEqual(driver.emittedEventCount, 4)
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().backgroundStreamEventsEmitted, 4)
    }
}
