import XCTest
#if DEBUG
import Combine
#endif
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
        WorkspaceSwipeSignpost.withPageAction(.idleHold, pageState: .warm) {
            _ = 1 + 1
        }

        let snap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(snap.rootBodyCount, 0)
        XCTAssertEqual(snap.geometryTickCount, 0)
        XCTAssertEqual(snap.harnessWakeupEventsCount, 0)
        XCTAssertEqual(snap.harnessWakeupFollowBatchCount, 0)
        XCTAssertEqual(snap.harnessWakeupFollowNextCount, 0)
        XCTAssertEqual(snap.cancelPageTaskCount, 0)
        XCTAssertEqual(snap.intervalBeginCount, 0)
        XCTAssertEqual(snap.activeIntervalCount, 0)
    }

#if DEBUG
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
        let config = DebugWorkspacePerfClientConfig(workspaceCount: 2, sessionsPerWorkspace: 10, pageSize: 20)
        let client = DebugWorkspacePerfAPIClient(config: config)
        defer { client.setPaused(false) }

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

        WorkspaceSwipeSignpost.resetCounters()
        client.setPaused(true)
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
        try await waitUntil { WorkspaceSwipeSignpost.snapshot().rpcSentByRuntime["claude"] == 1 }
        owner.cancelAll(cause: .scopeChange)
        client.setPaused(false)
        await singleTask.value

        let singleSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(singleSnap.rpcSentByRuntime["claude"], 1)
        XCTAssertEqual(singleSnap.cancelPageTaskSingleCount, 1, "应记录单运行时页面任务取消")
        XCTAssertEqual(singleSnap.cancelTransportSingleCount, 0, "页面取消不应中断已发的单运行时传输")
        XCTAssertEqual(singleSnap.activeIntervalCount, 0)

        WorkspaceSwipeSignpost.resetCounters()
        client.setPaused(true)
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
        try await waitUntil { WorkspaceSwipeSignpost.snapshot().rpcSentByRuntime["claude"] == 1 }
        mergedTask.cancel()
        client.setPaused(false)
        await mergedTask.value

        let mergedSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(mergedSnap.rpcSentByRuntime["claude"], 1)
        XCTAssertGreaterThanOrEqual(mergedSnap.cancelPageTaskAllCount, 1, "应记录「全部」模式页面任务取消")
        XCTAssertEqual(mergedSnap.cancelTransportAllCount, 0, "页面取消不应中断「全部」模式已发的传输")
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

    func testIntervalsRemainPairedAcrossCancellationThrowAndEarlyReturn() async throws {
        enum SampleError: Error {
            case failed
        }

        // 1) 同步提前 return 与 `measureSync` 正常 / throw 路径均成对结束。
        func earlyReturnProjection(shouldAbort: Bool) -> Int {
            let token = WorkspaceSwipeSignpost.beginDetailProjection(workspaceID: "perf-ws-00", mode: .single)
            var visible = 0
            defer { WorkspaceSwipeSignpost.endDetailProjection(token, rawCount: 10, visibleCount: visible) }
            if shouldAbort {
                return 0
            }
            visible = 10
            return visible
        }
        XCTAssertEqual(earlyReturnProjection(shouldAbort: true), 0)
        XCTAssertThrowsError(
            try WorkspaceSwipeSignpost.measureSync(
                WorkspaceSwipeSignpost.beginRootBody(projectCount: 12, isAll: false)
            ) { () throws -> Void in
                throw SampleError.failed
            }
        )

        // 2) 异步 throw 与任务取消（CancellationError）路径经 defer 成对结束。
        func asyncThrowingRefresh() async throws {
            let token = WorkspaceSwipeSignpost.beginLogicalRefresh(
                workspaceID: "perf-ws-01",
                runtime: "codex",
                mode: .single,
                reason: .swipe
            )
            var outcome: WorkspaceSwipeSignpost.LogicalOutcome = .cancelled
            defer { WorkspaceSwipeSignpost.endLogicalRefresh(token, outcome: outcome) }
            outcome = .failed
            throw SampleError.failed
        }
        do {
            try await asyncThrowingRefresh()
            XCTFail("预期抛出 SampleError.failed")
        } catch is SampleError {}

        let cancelledTask = Task { @MainActor in
            let token = WorkspaceSwipeSignpost.beginRefreshAttempt(
                workspaceID: "perf-ws-02",
                runtime: "claude",
                mode: .single,
                isRetry: false
            )
            var outcome = "cancelled"
            defer { WorkspaceSwipeSignpost.endRefreshAttempt(token, outcome: outcome) }
            do {
                try await Task.sleep(for: .seconds(5))
                outcome = "ok"
            } catch {
                outcome = "cancelled"
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        cancelledTask.cancel()
        await cancelledTask.value

        let afterBasic = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterBasic.activeIntervalCount, 0)
        XCTAssertTrue(afterBasic.activeIntervalKinds.isEmpty)
        XCTAssertEqual(afterBasic.intervalBeginCount, afterBasic.intervalEndCount)

        // 3) 拖拽追踪器：缺失 `.idle` 时再次 `.tracking` 先结束旧 token；`.decelerating` 无 `.idle` 由看门狗收口；
        //    `.interacting` 静止超时由看门狗收口；`deinit` 兜底收口；后续迟到 `.idle` / `endIfActive` 保持幂等。
        WorkspaceSwipeSignpost.resetCounters()
        let tracker = WorkspacePagerDragSignpostTracker(
            settleWatchdogDelayNanoseconds: 40_000_000,
            interactingWatchdogDelayNanoseconds: 60_000_000
        )
        tracker.handlePhaseChange(.tracking, selectedID: "perf-ws-00", browseScope: "codex")
        tracker.handlePhaseChange(.interacting, selectedID: "perf-ws-00", browseScope: "codex")
        tracker.recordSelectionChange(previousID: "perf-ws-00", nextID: "perf-ws-01", isExplicitTap: false, isUserPaging: true)
        // 模拟未收到 `.idle` 直接开始下一轮 `.tracking`：必须先结束旧 interval，活跃数保持 1。
        tracker.handlePhaseChange(.tracking, selectedID: "perf-ws-01", browseScope: "codex")
        let overlapSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(overlapSnap.pagerDragCount, 2)
        XCTAssertEqual(overlapSnap.activeIntervalCount, 1)
        XCTAssertEqual(overlapSnap.activeIntervalKinds[WorkspaceSwipeSignpost.Name.pagerDrag], 1)

        func waitUntilNoActiveIntervals(timeoutMilliseconds: Int = 1500) async {
            let deadline = ContinuousClock.now + .milliseconds(timeoutMilliseconds)
            while ContinuousClock.now < deadline {
                if WorkspaceSwipeSignpost.snapshot().activeIntervalCount == 0 {
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // 进入 `.decelerating` 后先刷新几何时间戳延长窗口，停止刷新后由看门狗自动闭合。
        tracker.handlePhaseChange(.decelerating, selectedID: "perf-ws-01", browseScope: "codex")
        try await Task.sleep(for: .milliseconds(15))
        tracker.recordGeometryChanged(selectedID: "perf-ws-02")
        await waitUntilNoActiveIntervals()
        let afterSettleWatchdog = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterSettleWatchdog.activeIntervalCount, 0)
        XCTAssertTrue(afterSettleWatchdog.activeIntervalKinds.isEmpty)
        XCTAssertEqual(afterSettleWatchdog.intervalBeginCount, 2)
        XCTAssertEqual(afterSettleWatchdog.intervalEndCount, 2)

        // 迟到的 `.idle` 与重复 `endIfActive` 必须为幂等 no-op，不得增加 end 计数或触发系统断言。
        tracker.handlePhaseChange(.idle, selectedID: "perf-ws-02", browseScope: "codex")
        tracker.endIfActive(selectedID: "perf-ws-02")
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().intervalEndCount, 2)

        // 模拟合成拖拽停留在 `.interacting` 且漏发 `.decelerating` / `.idle`。
        tracker.handlePhaseChange(.interacting, selectedID: "perf-ws-02", browseScope: "codex")
        await waitUntilNoActiveIntervals()
        let afterInteractingWatchdog = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterInteractingWatchdog.activeIntervalCount, 0)
        XCTAssertEqual(afterInteractingWatchdog.intervalBeginCount, 3)
        XCTAssertEqual(afterInteractingWatchdog.intervalEndCount, 3)

        // 模拟视图销毁（未触发 `.onDisappear` 时由 `deinit` 立即收口，不受长看门狗 sleep 强引用阻塞）。
        var ephemeralTracker: WorkspacePagerDragSignpostTracker? = WorkspacePagerDragSignpostTracker(
            settleWatchdogDelayNanoseconds: 5_000_000_000,
            interactingWatchdogDelayNanoseconds: 5_000_000_000
        )
        ephemeralTracker?.handlePhaseChange(.tracking, selectedID: "perf-ws-03", browseScope: "codex")
        await Task.yield()
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().activeIntervalCount, 1)
        ephemeralTracker = nil
        await waitUntilNoActiveIntervals()

        let finalSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(finalSnap.activeIntervalCount, 0)
        XCTAssertTrue(finalSnap.activeIntervalKinds.isEmpty)
        XCTAssertEqual(finalSnap.intervalBeginCount, 4)
        XCTAssertEqual(finalSnap.intervalEndCount, 4)
    }

    func testDebugFixtureHostPageActionLifecyclePairsOnEndReplaceResetAndDeinit() {
        var options = DebugWorkspacePerfLaunchOptions()
        options.backgroundStreaming = false
        options.harnessEnabled = false
        options.pageState = .cold

        let host = DebugWorkspacePerfFixtureHost(appStore: makeIsolatedAppStore(), options: options)
        host.resetCounters()

        // 1) begin -> 覆盖 begin（必须先结束旧 token）-> end -> 重复 end 幂等（不触发系统断言）。
        host.beginPageAction(.singleSwipe)
        XCTAssertTrue(host.hasActivePageAction)
        let firstBegin = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(firstBegin.pageActionCount, 1)
        XCTAssertEqual(firstBegin.activeIntervalCount, 1)
        XCTAssertEqual(firstBegin.activeIntervalKinds[WorkspaceSwipeSignpost.Name.pageAction], 1)

        host.beginPageAction(.continuousSwipe)
        let replaced = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(replaced.pageActionCount, 2)
        XCTAssertEqual(replaced.intervalBeginCount, 2)
        XCTAssertEqual(replaced.intervalEndCount, 1)
        XCTAssertEqual(replaced.activeIntervalCount, 1)
        XCTAssertEqual(replaced.activeIntervalKinds[WorkspaceSwipeSignpost.Name.pageAction], 1)

        host.endPageActionIfNeeded()
        host.endPageActionIfNeeded()
        XCTAssertFalse(host.hasActivePageAction)
        let afterEnd = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterEnd.activeIntervalCount, 0)
        XCTAssertTrue(afterEnd.activeIntervalKinds.isEmpty)
        XCTAssertEqual(afterEnd.intervalBeginCount, 2)
        XCTAssertEqual(afterEnd.intervalEndCount, 2)

        // 2) resetCounters / resetCold / teardown 均先闭合在途 `workspace_page_action`。
        host.beginPageAction(.singleSwipe)
        host.resetCounters()
        XCTAssertFalse(host.hasActivePageAction)
        let afterResetCounters = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterResetCounters.activeIntervalCount, 0)
        XCTAssertTrue(afterResetCounters.activeIntervalKinds.isEmpty)
        XCTAssertEqual(afterResetCounters.intervalBeginCount, 0)
        XCTAssertEqual(afterResetCounters.intervalEndCount, 0)

        host.beginPageAction(.continuousSwipe)
        host.resetCold()
        XCTAssertFalse(host.hasActivePageAction)
        let afterResetCold = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterResetCold.activeIntervalCount, 0)
        XCTAssertTrue(afterResetCold.activeIntervalKinds.isEmpty)
        XCTAssertEqual(afterResetCold.intervalBeginCount, afterResetCold.intervalEndCount)

        host.resetCounters()
        host.beginPageAction(.singleSwipe)
        host.teardown()
        XCTAssertFalse(host.hasActivePageAction)
        let afterTeardown = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterTeardown.activeIntervalCount, 0)
        XCTAssertEqual(afterTeardown.intervalBeginCount, 1)
        XCTAssertEqual(afterTeardown.intervalEndCount, 1)

        // 3) 未显式 end 直接销毁宿主时由 `deinit` 成对收口。
        var ephemeralHost: DebugWorkspacePerfFixtureHost? = DebugWorkspacePerfFixtureHost(
            appStore: makeIsolatedAppStore(),
            options: options
        )
        ephemeralHost?.resetCounters()
        ephemeralHost?.beginPageAction(.singleSwipe)
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().activeIntervalCount, 1)
        ephemeralHost = nil

        let afterDeinit = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterDeinit.activeIntervalCount, 0)
        XCTAssertTrue(afterDeinit.activeIntervalKinds.isEmpty)
        XCTAssertEqual(afterDeinit.intervalBeginCount, 1)
        XCTAssertEqual(afterDeinit.intervalEndCount, 1)
    }

    func testSharedInFlightAndLargerInFlightRecordReuseEvenOnFailure() async throws {
        var config = DebugWorkspacePerfClientConfig()
        config.workspaceCount = 1
        config.sessionsPerWorkspace = 10
        config.pageDelayMilliseconds = 0
        config.pageSize = 20
        config.failingRuntimes = ["codex"]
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
            try? await store.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "codex",
                cursor: nil,
                limit: 20
            )
        }
        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))

        let taskB = Task { @MainActor in
            try? await store.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "codex",
                cursor: nil,
                limit: 20
            )
        }
        let taskC = Task { @MainActor in
            try? await store.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "codex",
                cursor: nil,
                limit: 8
            )
        }
        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))

        client.setPaused(false)
        let resA = await taskA.value
        let resB = await taskB.value
        let resC = await taskC.value
        XCTAssertNil(resA)
        XCTAssertNil(resB)
        XCTAssertNil(resC)

        let snap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(snap.rpcSentCount, 1, "共享失败请求只应发 1 次底层 RPC")
        XCTAssertEqual(snap.reuseSharedInFlightCount, 1, "共享请求失败时同规格加入者仍应记录 sharedInFlight")
        XCTAssertEqual(snap.reuseLargerInFlightCount, 1, "共享请求失败时较小 limit 加入者仍应记录 largerInFlight")
        XCTAssertEqual(snap.activeIntervalCount, 0)
    }

    func testCodexTransportRPCStartAndThreeLayerCancellation() async throws {
        // 1) 编码失败不得计入实发 RPC。
        let encodeFailTransport = FakeCodexAppServerTransport()
        let encodeFailConn = CodexAppServerConnection(transport: encodeFailTransport, requestTimeout: 2)
        try await connectFakeAppServer(encodeFailConn, transport: encodeFailTransport)
        WorkspaceSwipeSignpost.resetCounters()
        do {
            _ = try await encodeFailConn.send(
                CodexAppServerRequestSpec(method: "thread/list", params: .object(["bad": .double(.nan)]))
            )
            XCTFail("NaN 参数应触发 JSON 编码失败")
        } catch {}
        let afterEncodeFail = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterEncodeFail.rpcSentCount, 0, "编码失败不得计入实发 RPC")
        XCTAssertEqual(afterEncodeFail.activeIntervalCount, 0)
        await encodeFailConn.disconnect()

        // 2) 真正进入 transport.send 才计实发，且 cancelPendingRequest 记为 local_wait（非 transport）。
        let transport = FakeCodexAppServerTransport()
        let connection = CodexAppServerConnection(transport: transport, requestTimeout: 2)
        try await connectFakeAppServer(connection, transport: transport)
        WorkspaceSwipeSignpost.resetCounters()
        let claudeContext = WorkspaceSwipeSignpost.RPCContext(
            workspaceID: "",
            runtime: "claude",
            mode: .background,
            pageIndex: 2,
            attemptKind: .primary,
            isRetry: false
        )
        let sendTask = Task {
            try await WorkspaceSwipeSignpost.$rpcContext.withValue(claudeContext) {
                try await connection.send(CodexAppServerRequestSpec(method: "thread/list"))
            }
        }
        _ = try await waitForFakeAppServerMessages(transport, count: 3)
        sendTask.cancel()
        do {
            _ = try await sendTask.value
            XCTFail("写入后取消应抛 outcomeUnknown")
        } catch CodexAppServerConnectionError.outcomeUnknown {}

        let afterLocalWait = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterLocalWait.rpcSentCount, 1)
        XCTAssertEqual(afterLocalWait.rpcSentByRuntime["claude"], 1, "后台 Claude 不得落回硬编码 codex")
        XCTAssertEqual(afterLocalWait.rpcSentByPageIndex["2"], 1, "应透传实际页索引")
        XCTAssertEqual(afterLocalWait.cancelLocalWaitCount, 1, "Codex cancelPendingRequest 应归类 local_wait")
        XCTAssertEqual(afterLocalWait.cancelTransportCount, 0, "Codex cancelPendingRequest 不得误记 transport")
        XCTAssertEqual(afterLocalWait.rpcLocalWaitCancelledCount, 1)
        XCTAssertEqual(afterLocalWait.rpcTransportCancelledCount, 0)
        XCTAssertEqual(afterLocalWait.cancelByCause[WorkspaceSwipeSignpost.CancelCause.localWaitCancelled.rawValue], 1)
        XCTAssertEqual(afterLocalWait.activeIntervalCount, 0)

        // 3) 发送前已取消应归类 page_task(cancelled_before_send)，不得计入实发 RPC 或 transport 取消。
        WorkspaceSwipeSignpost.resetCounters()
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await WorkspaceSwipeSignpost.$rpcContext.withValue(claudeContext) {
                try await connection.send(CodexAppServerRequestSpec(method: "thread/list"))
            }
        }
        do {
            _ = try await preCancelled.value
            XCTFail("发送前取消应抛 CancellationError")
        } catch is CancellationError {}
        let afterPreCancel = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterPreCancel.rpcSentCount, 0)
        XCTAssertEqual(afterPreCancel.cancelPageTaskCount, 1)
        XCTAssertEqual(afterPreCancel.cancelTransportCount, 0)
        XCTAssertEqual(afterPreCancel.cancelByCause[WorkspaceSwipeSignpost.CancelCause.cancelledBeforeSend.rawValue], 1)
        XCTAssertEqual(afterPreCancel.activeIntervalCount, 0)
        await connection.disconnect()
    }

    func testMergedCoordinatorCrossBatchPageIndexAndOutcomeLabels() async throws {
        // (a) 全部运行时失败 -> failed（不得误标 ok）
        var allFailConfig = DebugWorkspacePerfClientConfig()
        allFailConfig.workspaceCount = 1
        allFailConfig.pageDelayMilliseconds = 0
        allFailConfig.failingRuntimes = ["codex", "claude"]
        let allFailClient = DebugWorkspacePerfAPIClient(config: allFailConfig)
        let appStore = makeIsolatedAppStore()
        let allFailStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { allFailClient },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        allFailStore.setProjectsIfChanged(allFailClient.seededProjects)
        allFailStore.setRecentWorkspacesIfChanged(allFailClient.seededWorkspaces)
        allFailStore.availableRuntimeProviders = ["codex", "claude"]
        let project = allFailClient.seededProjects[0]
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex, .claude]
        )

        WorkspaceSwipeSignpost.resetCounters()
        let allFailCoord = WorkspaceMergedSessionCoordinator()
        await allFailCoord.refresh(project: project, key: key, sessionStore: allFailStore, reason: .swipe)
        let allFailSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(allFailSnap.logicalRefreshOutcomeCounts["failed"], 1)
        XCTAssertNil(allFailSnap.logicalRefreshOutcomeCounts["ok"])
        XCTAssertEqual(allFailSnap.activeIntervalCount, 0)

        // (b) 部分运行时失败 -> partial
        var partialConfig = allFailConfig
        partialConfig.failingRuntimes = ["claude"]
        let partialClient = DebugWorkspacePerfAPIClient(config: partialConfig)
        let partialStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { partialClient },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        partialStore.setProjectsIfChanged(partialClient.seededProjects)
        partialStore.setRecentWorkspacesIfChanged(partialClient.seededWorkspaces)
        partialStore.availableRuntimeProviders = ["codex", "claude"]
        WorkspaceSwipeSignpost.resetCounters()
        let partialCoord = WorkspaceMergedSessionCoordinator()
        await partialCoord.refresh(project: project, key: key, sessionStore: partialStore, reason: .swipe)
        let partialSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(partialSnap.logicalRefreshOutcomeCounts["partial"], 1)
        XCTAssertEqual(partialSnap.activeIntervalCount, 0)

        // (c) 跨批次续页应延续递增 pageIndex（不再全标 0）。
        var pagingConfig = DebugWorkspacePerfClientConfig()
        pagingConfig.workspaceCount = 1
        pagingConfig.sessionsPerWorkspace = 30
        pagingConfig.pageDelayMilliseconds = 0
        pagingConfig.pageSize = 6
        let pagingClient = DebugWorkspacePerfAPIClient(config: pagingConfig)
        let pagingStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { pagingClient },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        pagingStore.setProjectsIfChanged(pagingClient.seededProjects)
        pagingStore.setRecentWorkspacesIfChanged(pagingClient.seededWorkspaces)
        pagingStore.availableRuntimeProviders = ["codex", "claude"]
        WorkspaceSwipeSignpost.resetCounters()
        let pagingCoord = WorkspaceMergedSessionCoordinator()
        await pagingCoord.refresh(project: project, key: key, sessionStore: pagingStore, reason: .initial)
        await pagingCoord.loadMore(project: project, key: key, sessionStore: pagingStore)
        let pagingSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertGreaterThanOrEqual(pagingSnap.rpcSentByPageIndex["0"] ?? 0, 2)
        XCTAssertGreaterThanOrEqual(pagingSnap.rpcSentByPageIndex["1"] ?? 0, 1, "跨批次后续页必须递增 pageIndex")
        XCTAssertTrue(pagingClient.recordedRequests().contains(where: { $0.pageIndex >= 1 }))
        XCTAssertEqual(pagingSnap.activeIntervalCount, 0)

        // (d) 取消与 slot 换代同时发生 -> 按 cancelled 归因，不误标 superseded。
        var slowConfig = DebugWorkspacePerfClientConfig()
        slowConfig.workspaceCount = 1
        slowConfig.pageDelayMilliseconds = 250
        let slowClient = DebugWorkspacePerfAPIClient(config: slowConfig)
        let slowStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { slowClient },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        slowStore.setProjectsIfChanged(slowClient.seededProjects)
        slowStore.setRecentWorkspacesIfChanged(slowClient.seededWorkspaces)
        slowStore.availableRuntimeProviders = ["codex", "claude"]
        WorkspaceSwipeSignpost.resetCounters()
        let raceCoord = WorkspaceMergedSessionCoordinator()
        let firstTask = Task { @MainActor in
            await raceCoord.refresh(project: project, key: key, sessionStore: slowStore, reason: .swipe)
        }
        try await Task.sleep(for: .milliseconds(30))
        let secondTask = Task { @MainActor in
            await raceCoord.refresh(project: project, key: key, sessionStore: slowStore, reason: .manual)
        }
        // 让 secondTask 先接管 slot.activeInvocationID，再取消 firstTask，确定性覆盖「换代 + 取消并发」分支。
        await Task.yield()
        try await Task.sleep(for: .milliseconds(15))
        firstTask.cancel()
        await firstTask.value
        await secondTask.value
        let raceSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(raceSnap.logicalRefreshOutcomeCounts["cancelled"], 1, "任务被取消且 slot 换代时应优先标 cancelled")
        XCTAssertNil(raceSnap.logicalRefreshOutcomeCounts["superseded"])
        XCTAssertEqual(raceSnap.logicalRefreshOutcomeCounts["ok"], 1)
        XCTAssertEqual(raceSnap.activeIntervalCount, 0)

        // (e) 非取消纯 slot 换代 -> superseded。
        WorkspaceSwipeSignpost.resetCounters()
        let supersedeCoord = WorkspaceMergedSessionCoordinator()
        let oldTask = Task { @MainActor in
            await supersedeCoord.refresh(project: project, key: key, sessionStore: slowStore, reason: .swipe)
        }
        try await Task.sleep(for: .milliseconds(25))
        let newTask = Task { @MainActor in
            await supersedeCoord.refresh(project: project, key: key, sessionStore: slowStore, reason: .manual)
        }
        await oldTask.value
        await newTask.value
        let supersedeSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(supersedeSnap.logicalRefreshOutcomeCounts["superseded"], 1, "未被取消但被新调用接管应标 superseded")
        XCTAssertEqual(supersedeSnap.logicalRefreshOutcomeCounts["ok"], 1)
        XCTAssertEqual(supersedeSnap.activeIntervalCount, 0)
    }

    func testPagerDragTrackerLongHoldAndResumeReopensPairedInterval() async throws {
        XCTAssertGreaterThanOrEqual(
            WorkspacePagerDragSignpostTracker.defaultInteractingWatchdogDelayNanoseconds,
            8_000_000_000,
            "默认手指静止看门狗不应提前截断正常长拖动"
        )
        let tracker = WorkspacePagerDragSignpostTracker(
            settleWatchdogDelayNanoseconds: 35_000_000,
            interactingWatchdogDelayNanoseconds: 45_000_000
        )
        tracker.handlePhaseChange(.tracking, selectedID: "perf-ws-00", browseScope: "codex")
        tracker.handlePhaseChange(.interacting, selectedID: "perf-ws-00", browseScope: "codex")

        let deadline = ContinuousClock.now + .milliseconds(1500)
        while ContinuousClock.now < deadline, WorkspaceSwipeSignpost.snapshot().activeIntervalCount > 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().activeIntervalCount, 0)
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().pagerDragCount, 1)

        // 同一手势在未收到 `.idle` 前恢复移动：应补开新的配对 interval。
        tracker.recordGeometryChanged(selectedID: "perf-ws-01")
        let resumed = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(resumed.pagerDragCount, 2, "静止兜底后恢复移动应补开新 interval")
        XCTAssertEqual(resumed.activeIntervalCount, 1)

        tracker.handlePhaseChange(.idle, selectedID: "perf-ws-01", browseScope: "codex")
        let ended = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(ended.activeIntervalCount, 0)
        XCTAssertEqual(ended.intervalBeginCount, 2)
        XCTAssertEqual(ended.intervalEndCount, 2)
    }

    func testWithPageActionRecordsDistinctKindsAndPairsOnThrow() async {
        enum ActionErr: Error { case boom }
        WorkspaceSwipeSignpost.withPageAction(.firstEnter, pageState: .cold) {}
        WorkspaceSwipeSignpost.withPageAction(.singleSwipe, pageState: .warm) {}
        await WorkspaceSwipeSignpost.withPageAction(.continuousSwipe, pageState: .cold) {}
        do {
            try await WorkspaceSwipeSignpost.withPageAction(.idleHold, pageState: .warm) {
                throw ActionErr.boom
            }
            XCTFail("应透传 ActionErr.boom")
        } catch {
            XCTAssertTrue(error is ActionErr, "预期透传 ActionErr.boom，实际: \(error)")
        }

        let snap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(snap.pageActionCount, 4)
        XCTAssertEqual(snap.pageActionByKind["first_enter"], 1)
        XCTAssertEqual(snap.pageActionByKind["single_swipe"], 1)
        XCTAssertEqual(snap.pageActionByKind["continuous_swipe"], 1)
        XCTAssertEqual(snap.pageActionByKind["idle_hold"], 1)
        XCTAssertEqual(snap.activeIntervalCount, 0)
        XCTAssertEqual(snap.intervalBeginCount, 4)
        XCTAssertEqual(snap.intervalEndCount, 4)
    }

    func testSingleRuntimeAndMergedPageIndexSkipSamePageRetry() async throws {
        let samePageMeta = SessionListMeta(
            rawPageDisposition: "same_page_retry",
            retryReason: "git_ownership_pending"
        )
        let advanceMeta = SessionListMeta(rawPageDisposition: "advance")

        // 1) 单运行时 `WorkspaceRuntimeSessionPageState.observedNextPageIndex`：同页重试不递增，且不干扰业务判等。
        var state = WorkspaceRuntimeSessionPageState()
        XCTAssertEqual(state.observedNextPageIndex, 0)
        state.replace(
            with: SessionsPage(sessions: [], nextCursor: "c0", hasMore: true, listMeta: samePageMeta),
            canonicalSessionIDsBeforeLoad: []
        )
        XCTAssertEqual(state.observedNextPageIndex, 0, "首屏同页重试不应推进观测页索引")
        state.replace(
            with: SessionsPage(sessions: [], nextCursor: "c1", hasMore: true, listMeta: advanceMeta),
            canonicalSessionIDsBeforeLoad: []
        )
        XCTAssertEqual(state.observedNextPageIndex, 1)
        let beforeRetryState = state
        state.append(SessionsPage(sessions: [], nextCursor: "c1", hasMore: true, listMeta: samePageMeta))
        XCTAssertEqual(state.observedNextPageIndex, 1, "续页同页重试不应推进观测页索引")
        XCTAssertEqual(state, beforeRetryState)
        state.append(SessionsPage(sessions: [], nextCursor: "c2", hasMore: true, listMeta: advanceMeta))
        XCTAssertEqual(state.observedNextPageIndex, 2)

        var sameBusinessState = state
        sameBusinessState.observedNextPageIndex = 99
        XCTAssertEqual(state, sameBusinessState, "仅观测字段不得影响业务 Equatable 判等")

        // 2) 单运行时「显示更多」通过 TaskLocal 透传起始页码时，RPC 计数延续该页索引而非从 0 开始。
        var config = DebugWorkspacePerfClientConfig()
        config.workspaceCount = 1
        config.sessionsPerWorkspace = 30
        config.pageDelayMilliseconds = 0
        config.pageSize = 10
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
        let loadMoreContext = WorkspaceSwipeSignpost.derivedRPCContext(
            workspaceID: project.id,
            runtime: "claude",
            mode: .single,
            pageIndex: 2,
            isRetry: false
        )
        _ = try await WorkspaceSwipeSignpost.$rpcContext.withValue(loadMoreContext) {
            try await store.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "claude",
                cursor: "perf-cursor-20",
                limit: 10
            )
        }
        let loadMoreSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(loadMoreSnap.rpcSentByPageIndex["2"], 1, "单运行时续页应延续起始页索引 2")
        XCTAssertNil(loadMoreSnap.rpcSentByPageIndex["0"])
        XCTAssertEqual(loadMoreSnap.activeIntervalCount, 0)

        // 3) 「全部」模式 `StreamState.observedPageIndex`：同页重试保持 `rpcCount` 业务语义递增，但观测页索引不推进。
        var engine = WorkspaceMergedSessionEngine(
            hostScope: appStore.activeHostScope,
            enabledRuntimes: [.codex]
        )
        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(sessions: [], nextCursor: "c1", hasMore: true, listMeta: advanceMeta),
            isControlledGlobal: false,
            isRefresh: true
        )
        XCTAssertEqual(engine.streams[.codex]?.rpcCount, 1)
        XCTAssertEqual(engine.streams[.codex]?.observedPageIndex, 1)

        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(sessions: [], nextCursor: "c1", hasMore: true, listMeta: samePageMeta),
            isControlledGlobal: false,
            isRefresh: false
        )
        XCTAssertEqual(engine.streams[.codex]?.rpcCount, 2, "业务字段 rpcCount 语义保持不变")
        XCTAssertEqual(engine.streams[.codex]?.observedPageIndex, 1, "同页重试不得推进 observedPageIndex")

        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(sessions: [], nextCursor: "c2", hasMore: true, listMeta: advanceMeta),
            isControlledGlobal: false,
            isRefresh: false
        )
        XCTAssertEqual(engine.streams[.codex]?.rpcCount, 3)
        XCTAssertEqual(engine.streams[.codex]?.observedPageIndex, 2)
    }

    func testCancelEventAliasesMatchEventCounters() {
        WorkspaceSwipeSignpost.resetCounters()
        WorkspaceSwipeSignpost.recordCancel(layer: .pageTask, mode: .single, cause: .scopeChange)
        WorkspaceSwipeSignpost.recordCancel(layer: .pageTask, mode: .single, cause: .cancelledBeforeSend)
        WorkspaceSwipeSignpost.recordCancel(layer: .localWait, mode: .single, cause: .localWaitCancelled)
        WorkspaceSwipeSignpost.recordCancel(layer: .transport, mode: .all, cause: .transportAborted)

        let snap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(snap.cancelPageTaskCount, 2)
        XCTAssertEqual(snap.cancelPageTaskEventCount, snap.cancelPageTaskCount)
        XCTAssertEqual(snap.cancelLocalWaitEventCount, 1)
        XCTAssertEqual(snap.cancelTransportEventCount, 1)
    }

    func testDebugFrameSamplerSummarizesPercentilesAndHitches() {
        let empty = DebugWorkspacePerfFrameSampler.summarize(intervalsMs: [], expectedIntervalsMs: [])
        XCTAssertEqual(empty.frameCount, 0)
        XCTAssertEqual(empty.hitchCount, 0)
        XCTAssertEqual(empty.p50Ms, 0)

        let expected = Array(repeating: 16.67, count: 10)
        // 8 帧正常（16.67ms），1 帧轻微波动（20.0ms <= 25.005ms 非 hitch），1 帧明显掉帧（40.0ms > 25.005ms）。
        let intervals = Array(repeating: 16.67, count: 8) + [20.0, 40.0]
        let summary = DebugWorkspacePerfFrameSampler.summarize(
            intervalsMs: intervals,
            expectedIntervalsMs: expected
        )
        XCTAssertEqual(summary.frameCount, 10)
        XCTAssertEqual(summary.expectedFrameMs, 16.67, accuracy: 0.01)
        XCTAssertEqual(summary.p50Ms, 16.67, accuracy: 0.01)
        XCTAssertEqual(summary.p95Ms, 40.0, accuracy: 0.01)
        XCTAssertEqual(summary.maxMs, 40.0, accuracy: 0.01)
        XCTAssertEqual(summary.hitchCount, 1)
        XCTAssertEqual(summary.hitchTotalMs, 23.33, accuracy: 0.02)
        XCTAssertGreaterThan(summary.hitchTimeRatioMsPerSec, 0)
        XCTAssertTrue(summary.encodedJSON().contains("\"hitchCount\":1"))
    }

    func testIntervalDurationStatsRecordsPairedP50P95MaxAndResetsCleanly() async throws {
        // 1) 纯函数统计校验（空样本与 nearest-rank P50/P95/max）。
        XCTAssertEqual(WorkspaceSwipeSignpost.summarizeDurations([]), .init())
        let stats = WorkspaceSwipeSignpost.summarizeDurations([50.0, 1.0, 3.0, 10.0, 2.0])
        XCTAssertEqual(stats.count, 5)
        XCTAssertEqual(stats.p50Ms, 3.0, accuracy: 0.01)
        XCTAssertEqual(stats.p95Ms, 50.0, accuracy: 0.01)
        XCTAssertEqual(stats.maxMs, 50.0, accuracy: 0.01)

        // 2) 同一 begin/end 配对记录毫秒耗时；未结束 interval 不入账；重复 end 幂等不重复记录。
        WorkspaceSwipeSignpost.resetCounters()
        let seqBefore = WorkspaceSwipeSignpost.snapshot().resetSequence
        let pendingToken = WorkspaceSwipeSignpost.beginPagerDrag(fromID: "perf-ws-00", browseScope: "codex")
        let measuredToken = WorkspaceSwipeSignpost.beginPageAction(action: .singleSwipe, pageState: .cold)
        XCTAssertNil(WorkspaceSwipeSignpost.snapshot().intervalDurationsByKind[WorkspaceSwipeSignpost.Name.pageAction])
        try await Task.sleep(for: .milliseconds(12))
        WorkspaceSwipeSignpost.endPageAction(measuredToken)
        WorkspaceSwipeSignpost.endPageAction(measuredToken)

        let mid = WorkspaceSwipeSignpost.snapshot()
        let actionStats = try XCTUnwrap(mid.intervalDurationsByKind[WorkspaceSwipeSignpost.Name.pageAction])
        XCTAssertEqual(actionStats.count, 1, "重复 end 不得重复记录耗时样本")
        XCTAssertGreaterThanOrEqual(actionStats.maxMs, 5.0)
        XCTAssertEqual(actionStats.p50Ms, actionStats.maxMs, accuracy: 0.01)
        XCTAssertEqual(actionStats.p95Ms, actionStats.maxMs, accuracy: 0.01)
        XCTAssertNil(mid.intervalDurationsByKind[WorkspaceSwipeSignpost.Name.pagerDrag], "未结束 interval 不得进入耗时统计")

        // 3) resetCounters 递增 resetSequence 并清空耗时；reset 前的旧 token 事后 end 不得污染新一轮。
        WorkspaceSwipeSignpost.resetCounters()
        WorkspaceSwipeSignpost.endPagerDrag(pendingToken, toID: "perf-ws-01", pagesCrossed: 1)
        let afterReset = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(afterReset.resetSequence, seqBefore + 1)
        XCTAssertTrue(afterReset.intervalDurationsByKind.isEmpty)
        XCTAssertEqual(afterReset.activeIntervalCount, 0)
    }

    func testSingleRuntimeMultiPageFirstLoadAndLoadMorePageIndices() async throws {
        // 1) `SessionsPage` 仅观测字段 `observedAdvancedPageCount` 不参与业务判等。
        let pageA = SessionsPage(sessions: [], nextCursor: "c1", hasMore: true, observedAdvancedPageCount: 1)
        let pageB = SessionsPage(sessions: [], nextCursor: "c1", hasMore: true, observedAdvancedPageCount: 3)
        XCTAssertEqual(pageA, pageB, "observedAdvancedPageCount 不得影响 SessionsPage 业务判等")

        // 2) 首屏一批补多页 + 连续两次「显示更多」：页索引严格连续不重复（0, 1, 2, ...）。
        var multiConfig = DebugWorkspacePerfClientConfig()
        multiConfig.workspaceCount = 1
        multiConfig.sessionsPerWorkspace = 60
        multiConfig.pageDelayMilliseconds = 0
        multiConfig.pageSize = 10
        multiConfig.childDensePages = true
        let multiClient = DebugWorkspacePerfAPIClient(config: multiConfig)
        let appStore = makeIsolatedAppStore()
        let multiStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { multiClient },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        multiStore.setProjectsIfChanged(multiClient.seededProjects)
        multiStore.setRecentWorkspacesIfChanged(multiClient.seededWorkspaces)
        let project = multiClient.seededProjects[0]

        WorkspaceSwipeSignpost.resetCounters()
        let firstPage = try await multiStore.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "claude",
            cursor: nil,
            limit: 15,
            fillsPresentationWindow: true
        )
        let firstCount = multiClient.recordedRequests().count
        XCTAssertGreaterThanOrEqual(firstCount, 2, "child-dense 首屏应实发多页")
        XCTAssertEqual(firstPage.observedAdvancedPageCount, firstCount)
        XCTAssertTrue(firstPage.hasMore)

        var state = WorkspaceRuntimeSessionPageState()
        state.replace(with: firstPage, canonicalSessionIDsBeforeLoad: [])
        XCTAssertEqual(state.observedNextPageIndex, firstCount, "首屏多页后下一页起始索引应接续实际推进数")

        let secondContext = WorkspaceSwipeSignpost.derivedRPCContext(
            workspaceID: project.id,
            runtime: "claude",
            mode: .single,
            pageIndex: state.observedNextPageIndex,
            isRetry: false
        )
        let secondPage = try await WorkspaceSwipeSignpost.$rpcContext.withValue(secondContext) {
            try await multiStore.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "claude",
                cursor: state.nextCursor,
                limit: 15,
                excludingListableSessionIDs: Set(state.sessions.map(\.id)),
                fillsPresentationWindow: true
            )
        }
        let afterSecondCount = multiClient.recordedRequests().count
        let secondDelta = afterSecondCount - firstCount
        XCTAssertGreaterThanOrEqual(secondDelta, 2, "第一次显示更多应推进多页")
        XCTAssertEqual(secondPage.observedAdvancedPageCount, secondDelta)
        state.append(secondPage)
        XCTAssertEqual(state.observedNextPageIndex, afterSecondCount)
        XCTAssertTrue(state.hasMore)

        let thirdContext = WorkspaceSwipeSignpost.derivedRPCContext(
            workspaceID: project.id,
            runtime: "claude",
            mode: .single,
            pageIndex: state.observedNextPageIndex,
            isRetry: false
        )
        let thirdPage = try await WorkspaceSwipeSignpost.$rpcContext.withValue(thirdContext) {
            try await multiStore.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "claude",
                cursor: state.nextCursor,
                limit: 15,
                excludingListableSessionIDs: Set(state.sessions.map(\.id)),
                fillsPresentationWindow: true
            )
        }
        let totalCount = multiClient.recordedRequests().count
        let thirdDelta = totalCount - afterSecondCount
        XCTAssertGreaterThanOrEqual(thirdDelta, 1)
        XCTAssertEqual(thirdPage.observedAdvancedPageCount, thirdDelta)
        state.append(thirdPage)
        XCTAssertEqual(state.observedNextPageIndex, totalCount)
        XCTAssertEqual(
            multiClient.recordedRequests().map(\.pageIndex),
            Array(0..<totalCount),
            "首屏多页与连续多次显示更多的观测页索引必须严格连续无重复"
        )
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().activeIntervalCount, 0)

        // 3) 同一批内先推进 2 页（0, 1）再在第 3 页（offset 20, pageIndex 2）遇同页重试：
        //    不得清零此前已推进的 2 页，随后显示更多从 pageIndex 2 重试并继续推进。
        var retryConfig = DebugWorkspacePerfClientConfig()
        retryConfig.workspaceCount = 1
        retryConfig.sessionsPerWorkspace = 50
        retryConfig.pageDelayMilliseconds = 0
        retryConfig.pageSize = 10
        retryConfig.childDensePages = true
        retryConfig.samePageRetryOnceAtOffset = 20
        let retryClient = DebugWorkspacePerfAPIClient(config: retryConfig)
        let retryStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { retryClient },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        retryStore.setProjectsIfChanged(retryClient.seededProjects)
        retryStore.setRecentWorkspacesIfChanged(retryClient.seededWorkspaces)

        WorkspaceSwipeSignpost.resetCounters()
        let partialFirst = try await retryStore.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "claude",
            cursor: nil,
            limit: 15,
            fillsPresentationWindow: true
        )
        XCTAssertEqual(partialFirst.listMeta?.rawPageDisposition, "same_page_retry")
        XCTAssertEqual(partialFirst.observedAdvancedPageCount, 2, "同页重试前已推进的 2 页必须保留")
        XCTAssertEqual(partialFirst.nextCursor, "perf-cursor-20")
        XCTAssertTrue(partialFirst.hasMore)

        var retryState = WorkspaceRuntimeSessionPageState()
        retryState.replace(with: partialFirst, canonicalSessionIDsBeforeLoad: [])
        XCTAssertEqual(retryState.observedNextPageIndex, 2, "遇到 same_page_retry 不得把此前推进清零")

        let resumeContext = WorkspaceSwipeSignpost.derivedRPCContext(
            workspaceID: project.id,
            runtime: "claude",
            mode: .single,
            pageIndex: retryState.observedNextPageIndex,
            isRetry: false
        )
        let resumedPage = try await WorkspaceSwipeSignpost.$rpcContext.withValue(resumeContext) {
            try await retryStore.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "claude",
                cursor: retryState.nextCursor,
                limit: 15,
                excludingListableSessionIDs: Set(retryState.sessions.map(\.id)),
                fillsPresentationWindow: true
            )
        }
        retryState.append(resumedPage)
        XCTAssertEqual(
            retryClient.recordedRequests().map(\.pageIndex),
            [0, 1, 2, 2, 3],
            "第 3 页遇同页重试后，下批显示更多应以 pageIndex=2 重试再推进到 3"
        )
        XCTAssertEqual(retryState.observedNextPageIndex, 4)

        // 4) 续页批次先推进 2 页再遇同页重试（直接通过 append 验证累加不丢此前推进）。
        let samePageMeta = SessionListMeta(
            rawPageDisposition: "same_page_retry",
            retryReason: "git_ownership_pending"
        )
        retryState.append(SessionsPage(sessions: [], nextCursor: "c4", hasMore: true, listMeta: samePageMeta, observedAdvancedPageCount: 2))
        XCTAssertEqual(retryState.observedNextPageIndex, 6)
        retryState.append(SessionsPage(sessions: [], nextCursor: "c4", hasMore: true, listMeta: samePageMeta, observedAdvancedPageCount: 0))
        XCTAssertEqual(retryState.observedNextPageIndex, 6)
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().activeIntervalCount, 0)
    }

    func testCodexAuthoritativeFirstPageContinuationPageIndices() async throws {
        // 1) `WorkspaceSessionFirstPageCompletion` 仅观测字段不参与业务 `==` 判等，避免额外 `@Published` 刷新。
        let fixedDate = Date(timeIntervalSince1970: 100)
        let completionA = WorkspaceSessionFirstPageCompletion(
            consistency: .authoritative,
            isPresentationWindowComplete: false,
            continuationCursor: "codex-cont-12",
            scannedSessionIDs: ["s0"],
            completedAt: fixedDate,
            observedAdvancedPageCount: 1
        )
        let completionB = WorkspaceSessionFirstPageCompletion(
            consistency: .authoritative,
            isPresentationWindowComplete: false,
            continuationCursor: "codex-cont-12",
            scannedSessionIDs: ["s0"],
            completedAt: fixedDate,
            observedAdvancedPageCount: 12
        )
        XCTAssertEqual(completionA, completionB, "observedAdvancedPageCount 不得影响 completion 业务判等")

        // 2) Codex 权威首屏跨 3 批续跑（0...11 -> 12...23 -> 24）及失效后续跑（25）严格连续编号。
        let project = makeProject(id: "workspace_codex_cont_indices")
        let batchSize = SessionStore.maximumSessionPresentationFillPageCount
        let firstRoot = makeSession(
            id: "codex_cont_root_0",
            projectID: project.id,
            title: "首个根会话",
            status: "history",
            source: "codex"
        )
        let initialPage = SessionsPage(
            sessions: [
                firstRoot,
                makeSubagentSession(id: "codex_cont_child_0", projectID: project.id, parentThreadID: firstRoot.id)
            ],
            nextCursor: "codex-cont-1",
            hasMore: true
        )
        var cursorPages: [String: SessionsPage] = [:]
        for index in 1..<(batchSize * 2) {
            cursorPages["codex-cont-\(index)"] = SessionsPage(
                sessions: [
                    makeSubagentSession(
                        id: "codex_cont_child_\(index)",
                        projectID: project.id,
                        parentThreadID: firstRoot.id
                    )
                ],
                nextCursor: "codex-cont-\(index + 1)",
                hasMore: true
            )
        }
        let remainingRoots = (1..<SessionStore.initialSessionPageLimit).map { index in
            makeSession(
                id: "codex_cont_root_\(index)",
                projectID: project.id,
                title: "续跑根会话 \(index)",
                status: "history",
                source: "codex"
            )
        }
        cursorPages["codex-cont-\(batchSize * 2)"] = SessionsPage(
            sessions: remainingRoots,
            nextCursor: "codex-cont-older",
            hasMore: true
        )
        cursorPages["codex-cont-older"] = SessionsPage(
            sessions: [
                makeSession(
                    id: "codex_cont_root_20",
                    projectID: project.id,
                    title: "失效后续跑根会话",
                    status: "history",
                    source: "codex"
                )
            ],
            nextCursor: nil,
            hasMore: false
        )

        let client = MutableSessionPageClient(projects: [project], page: initialPage, cursorPages: cursorPages)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            sessionListSleep: { _ in }
        )
        store.projects = [project]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))
        let completionKey = store.workspaceSessionFirstPageKey(for: workspace)
        let pagesSnapshot = cursorPages
        var recordedCursors: [String?] = []
        var recordedPageIndices: [Int] = []
        var committedBeforeBatch2: Int?
        var committedBeforeBatch3: Int?
        client.sessionPageHandler = { cursor in
            let pageIndex = WorkspaceSwipeSignpost.rpcContext?.pageIndex ?? -1
            await MainActor.run {
                recordedCursors.append(cursor)
                recordedPageIndices.append(pageIndex)
                if cursor == "codex-cont-\(batchSize)" {
                    committedBeforeBatch2 = store.workspaceSessionFirstPageCompletionByKey[completionKey]?.observedAdvancedPageCount
                } else if cursor == "codex-cont-\(batchSize * 2)" {
                    committedBeforeBatch3 = store.workspaceSessionFirstPageCompletionByKey[completionKey]?.observedAdvancedPageCount
                }
            }
            if let cursor, let next = pagesSnapshot[cursor] {
                return next
            }
            return initialPage
        }

        WorkspaceSwipeSignpost.resetCounters()
        try await store.ensureAuthoritativeWorkspaceSessionFirstPage(projectID: project.id)

        XCTAssertEqual(committedBeforeBatch2, batchSize, "第 1 批欠填后应累计记录实际推进页数")
        XCTAssertEqual(committedBeforeBatch3, batchSize * 2, "第 2 批欠填后应累计记录两批实际推进页数")
        XCTAssertEqual(
            recordedCursors,
            [nil] + (1...(batchSize * 2)).map { "codex-cont-\($0)" }
        )
        XCTAssertEqual(
            recordedPageIndices,
            Array(0...(batchSize * 2)),
            "Codex 首屏跨批续跑不得从 0 重新编号"
        )
        XCTAssertEqual(
            store.workspaceSessionFirstPageCompletionByKey[completionKey]?.observedAdvancedPageCount,
            batchSize * 2 + 1
        )
        XCTAssertEqual(store.workspaceSessionFirstPageConsistency(projectID: project.id), .authoritative)

        // 失效回退为欠填时应沿用已累计的 observedAdvancedPageCount，续跑从 25 继续。
        store.sessions.removeAll { $0.id == "codex_cont_root_1" }
        store.invalidateAuthoritativeWorkspaceSessionPresentationCompletionIfNeeded(workspace: workspace)
        let invalidated = store.workspaceSessionFirstPageCompletionByKey[completionKey]
        XCTAssertEqual(invalidated?.isPresentationWindowComplete, false)
        XCTAssertEqual(invalidated?.continuationCursor, "codex-cont-older")
        XCTAssertEqual(invalidated?.observedAdvancedPageCount, batchSize * 2 + 1)

        try await store.ensureAuthoritativeWorkspaceSessionFirstPage(projectID: project.id)
        XCTAssertEqual(recordedCursors.last ?? nil, "codex-cont-older")
        XCTAssertEqual(recordedPageIndices, Array(0...(batchSize * 2 + 1)))
        XCTAssertEqual(
            store.workspaceSessionFirstPageCompletionByKey[completionKey]?.observedAdvancedPageCount,
            batchSize * 2 + 2
        )

        // 3) 同批先推进 2 页（0, 1）再在第 3 页（2）遇 same_page_retry：
        //    下一批续跑从 pageIndex=2 重试，返回值带累计推进数 4，后续「显示更多」从 4 开始；restartFromFirst 归零。
        let retryProject = makeProject(id: "workspace_codex_cont_retry")
        let retryRoot0 = makeSession(id: "rc_root_0", projectID: retryProject.id, title: "R0", status: "history", source: "codex")
        let retryRoot1 = makeSession(id: "rc_root_1", projectID: retryProject.id, title: "R1", status: "history", source: "codex")
        let retryRest = (2..<SessionStore.initialSessionPageLimit).map { idx in
            makeSession(id: "rc_root_\(idx)", projectID: retryProject.id, title: "R\(idx)", status: "history", source: "codex")
        }
        let retryOlder = makeSession(id: "rc_root_20", projectID: retryProject.id, title: "R20", status: "history", source: "codex")
        let samePageMeta = SessionListMeta(rawPageDisposition: "same_page_retry", retryReason: "git_ownership_pending")
        let retryClient = MutableSessionPageClient(projects: [retryProject], page: SessionsPage(sessions: []))
        var didInjectSamePageRetry = false
        var retryPageIndices: [Int] = []
        retryClient.sessionPageHandler = { cursor in
            let pageIndex = WorkspaceSwipeSignpost.rpcContext?.pageIndex ?? -1
            let shouldRetry: Bool = await MainActor.run {
                retryPageIndices.append(pageIndex)
                if cursor == "rc-2" && !didInjectSamePageRetry {
                    didInjectSamePageRetry = true
                    return true
                }
                return false
            }
            if shouldRetry {
                return SessionsPage(sessions: [], nextCursor: "rc-2", hasMore: true, listMeta: samePageMeta)
            }
            switch cursor {
            case nil:
                return SessionsPage(
                    sessions: [retryRoot0, makeSubagentSession(id: "rc_child_0", projectID: retryProject.id, parentThreadID: retryRoot0.id)],
                    nextCursor: "rc-1",
                    hasMore: true
                )
            case "rc-1":
                return SessionsPage(
                    sessions: [makeSubagentSession(id: "rc_child_1", projectID: retryProject.id, parentThreadID: retryRoot0.id)],
                    nextCursor: "rc-2",
                    hasMore: true
                )
            case "rc-2":
                return SessionsPage(sessions: [retryRoot1], nextCursor: "rc-3", hasMore: true)
            case "rc-3":
                return SessionsPage(sessions: retryRest, nextCursor: "rc-4", hasMore: true)
            case "rc-4":
                return SessionsPage(sessions: [retryOlder], nextCursor: nil, hasMore: false)
            default:
                return SessionsPage(sessions: [], nextCursor: nil, hasMore: false)
            }
        }
        let retryStore = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { retryClient },
            sessionListSleep: { _ in }
        )
        retryStore.projects = [retryProject]

        let firstBatch = try await retryStore.workspaceRuntimeSessionsPage(
            projectID: retryProject.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit,
            restartFromFirst: false,
            fillsPresentationWindow: true
        )
        XCTAssertEqual(firstBatch.observedAdvancedPageCount, 2, "同页重试前已推进的 2 页必须保留")
        XCTAssertEqual(firstBatch.nextCursor, "rc-2")
        XCTAssertEqual(retryPageIndices, [0, 1, 2])

        let secondBatch = try await retryStore.workspaceRuntimeSessionsPage(
            projectID: retryProject.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit,
            restartFromFirst: false,
            fillsPresentationWindow: true
        )
        XCTAssertEqual(secondBatch.observedAdvancedPageCount, 4, "跨批续跑返回值应携带累计推进页数而非仅本批 2 页")
        XCTAssertEqual(secondBatch.nextCursor, "rc-4")
        XCTAssertEqual(retryPageIndices, [0, 1, 2, 2, 3])

        var pageState = WorkspaceRuntimeSessionPageState()
        pageState.replace(with: secondBatch, canonicalSessionIDsBeforeLoad: [])
        XCTAssertEqual(pageState.observedNextPageIndex, 4)

        let loadMoreContext = WorkspaceSwipeSignpost.derivedRPCContext(
            workspaceID: retryProject.id,
            runtime: "codex",
            mode: .single,
            pageIndex: pageState.observedNextPageIndex,
            isRetry: false
        )
        let loadMorePage = try await WorkspaceSwipeSignpost.$rpcContext.withValue(loadMoreContext) {
            try await retryStore.workspaceRuntimeSessionsPage(
                projectID: retryProject.id,
                runtimeProvider: "codex",
                cursor: pageState.nextCursor,
                limit: SessionStore.expandedSessionPageLimit,
                excludingListableSessionIDs: Set(pageState.sessions.map(\.id)),
                fillsPresentationWindow: true
            )
        }
        XCTAssertEqual(loadMorePage.observedAdvancedPageCount, 1)
        pageState.append(loadMorePage)
        XCTAssertEqual(pageState.observedNextPageIndex, 5)
        XCTAssertEqual(retryPageIndices, [0, 1, 2, 2, 3, 4])

        // 显式 restartFromFirst: true 从 nil 重新开始时，观测页索引归零。
        retryPageIndices.removeAll()
        let restartedBatch = try await retryStore.workspaceRuntimeSessionsPage(
            projectID: retryProject.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit,
            restartFromFirst: true,
            fillsPresentationWindow: true
        )
        XCTAssertEqual(restartedBatch.observedAdvancedPageCount, 4)
        XCTAssertEqual(retryPageIndices, [0, 1, 2, 3])
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().activeIntervalCount, 0)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func assertMergedAllModeReusesThreePageFirstLoad(
        projectID: String,
        prefix: String,
        baseTimestamp: Double,
        singleLimit: Int,
        expectLargerReuse: Bool,
        advanceMeta: SessionListMeta
    ) async throws {
        let project = makeProject(id: projectID)
        let roots = (0...singleLimit).map { idx in
            makeSession(
                id: "\(prefix)_root_\(idx)",
                projectID: project.id,
                title: "\(prefix)-\(idx)",
                status: "history",
                source: "codex",
                updatedAt: Date(timeIntervalSince1970: baseTimestamp - Double(idx * 10))
            )
        }
        let gate = SharedFirstPageGate()
        defer { gate.release() }
        let client = MutableSessionPageClient(projects: [project], page: SessionsPage(sessions: []))
        client.sessionPageHandler = { cursor in
            gate.record(cursor: cursor, pageIndex: WorkspaceSwipeSignpost.rpcContext?.pageIndex ?? -1)
            switch cursor {
            case nil:
                await gate.markEnteredAndWait()
                return SessionsPage(
                    sessions: [roots[0], makeSubagentSession(id: "\(prefix)_child_0", projectID: project.id, parentThreadID: roots[0].id)],
                    nextCursor: "\(prefix)-c1", hasMore: true, listMeta: advanceMeta
                )
            case "\(prefix)-c1":
                return SessionsPage(
                    sessions: [makeSubagentSession(id: "\(prefix)_child_1", projectID: project.id, parentThreadID: roots[0].id)],
                    nextCursor: "\(prefix)-c2", hasMore: true, listMeta: advanceMeta
                )
            case "\(prefix)-c2":
                return SessionsPage(
                    sessions: Array(roots[1..<singleLimit]),
                    nextCursor: "\(prefix)-c3", hasMore: true, listMeta: advanceMeta
                )
            case "\(prefix)-c3":
                return SessionsPage(sessions: [roots[singleLimit]], nextCursor: nil, hasMore: false, listMeta: advanceMeta)
            default:
                return SessionsPage(sessions: [], nextCursor: nil, hasMore: false, listMeta: advanceMeta)
            }
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(),
            logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex"]

        let coordinator = WorkspaceMergedSessionCoordinator()
        let mergedKey = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope, workspaceID: project.id,
            workspacePath: project.path, enabledRuntimes: [.codex]
        )

        WorkspaceSwipeSignpost.resetCounters()
        let singleTask = Task { @MainActor in
            try await store.workspaceRuntimeSessionsPage(
                projectID: project.id, runtimeProvider: "codex", cursor: nil,
                limit: singleLimit, fillsPresentationWindow: true
            )
        }
        try await waitUntil { gate.hasEntered }
        XCTAssertTrue(gate.hasEntered, "单运行时 Codex 首屏应已进入在途状态")

        let mergedTask = Task { @MainActor in
            await coordinator.refresh(
                project: project, key: mergedKey, sessionStore: store,
                restartFromFirst: false, reason: .swipe
            )
        }
        let reuseCount: () -> Int = {
            let snap = WorkspaceSwipeSignpost.snapshot()
            return expectLargerReuse ? snap.reuseLargerInFlightCount : snap.reuseSharedInFlightCount
        }
        try await waitUntil { reuseCount() > 0 }
        XCTAssertEqual(reuseCount(), 1, "「全部」模式应命中预期 single-flight 复用")

        gate.release()
        let singlePage = try await singleTask.value
        await mergedTask.value
        XCTAssertEqual(singlePage.observedAdvancedPageCount, 3)
        XCTAssertEqual(gate.recordedRequests().map(\.pageIndex), [0, 1, 2])

        await coordinator.loadMore(project: project, key: mergedKey, sessionStore: store)
        let records = gate.recordedRequests()
        XCTAssertEqual(records.map(\.cursor), [nil, "\(prefix)-c1", "\(prefix)-c2", "\(prefix)-c3"])
        XCTAssertEqual(records.map(\.pageIndex), [0, 1, 2, 3], "「全部」模式复用推进 3 页的共享首屏后，下一页必须标为 3")
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().activeIntervalCount, 0)
    }

    func testMergedAllModeReusingMultiPageFirstLoadPageIndices() async throws {
        let advanceMeta = SessionListMeta(rawPageDisposition: "advance")
        let samePageMeta = SessionListMeta(rawPageDisposition: "same_page_retry", retryReason: "git_ownership_pending")

        // 1) 端到端 sharedInFlight 与 2) largerInFlight：复用推进 3 页的在途首屏后，下一页必须标为 3。
        try await assertMergedAllModeReusesThreePageFirstLoad(
            projectID: "workspace_merged_shared_3pages", prefix: "shared",
            baseTimestamp: 10_000, singleLimit: SessionStore.initialSessionPageLimit,
            expectLargerReuse: false, advanceMeta: advanceMeta
        )
        try await assertMergedAllModeReusesThreePageFirstLoad(
            projectID: "workspace_merged_larger_3pages", prefix: "larger",
            baseTimestamp: 20_000, singleLimit: SessionStore.initialSessionPageLimit + 10,
            expectLargerReuse: true, advanceMeta: advanceMeta
        )

        // 3) 引擎边界：共享多页 advance、先推进再 same_page_retry、单页重试、原始单页回退、unverifiedGlobalDisposition 与判等排除。
        let appStore = makeIsolatedAppStore()
        var engine = WorkspaceMergedSessionEngine(
            hostScope: appStore.activeHostScope,
            enabledRuntimes: [.codex]
        )
        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(sessions: [], nextCursor: "e-c3", hasMore: true, listMeta: advanceMeta, observedAdvancedPageCount: 3),
            isControlledGlobal: false,
            isRefresh: true
        )
        XCTAssertEqual(engine.streams[.codex]?.rpcCount, 1, "rpcCount 业务语义不变")
        XCTAssertEqual(engine.streams[.codex]?.observedPageIndex, 3)

        // 复用先推进 2 页后遇同页重试的聚合结果：保留已推进的 2 页，重试页本身不递增。
        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(sessions: [], nextCursor: "e-r2", hasMore: true, listMeta: samePageMeta, observedAdvancedPageCount: 2),
            isControlledGlobal: false,
            isRefresh: true
        )
        XCTAssertEqual(engine.streams[.codex]?.observedPageIndex, 2)

        // 单页同页重试（observed 为 0 或 nil）不递增。
        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(sessions: [], nextCursor: "e-r2", hasMore: true, listMeta: samePageMeta, observedAdvancedPageCount: 0),
            isControlledGlobal: false,
            isRefresh: false
        )
        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(sessions: [], nextCursor: "e-r2", hasMore: true, listMeta: samePageMeta),
            isControlledGlobal: false,
            isRefresh: false
        )
        XCTAssertEqual(engine.streams[.codex]?.observedPageIndex, 2)

        // 原始单页 advance（observed 为 nil）回退 +1。
        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(sessions: [], nextCursor: "e-r3", hasMore: true, listMeta: advanceMeta),
            isControlledGlobal: false,
            isRefresh: false
        )
        XCTAssertEqual(engine.streams[.codex]?.observedPageIndex, 3)

        // Controlled Global 缺 pageDisposition：游标推进时按 observedAdvancedPageCount 累加，未推进时不递增。
        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(sessions: [], nextCursor: "e-g6", hasMore: true, listMeta: nil, observedAdvancedPageCount: 3),
            isControlledGlobal: true,
            isRefresh: false
        )
        XCTAssertEqual(engine.streams[.codex]?.observedPageIndex, 6)
        engine.ingestPage(
            runtime: .codex,
            page: SessionsPage(sessions: [], nextCursor: "e-g6", hasMore: true, listMeta: nil, observedAdvancedPageCount: 3),
            isControlledGlobal: true,
            isRefresh: false
        )
        XCTAssertEqual(engine.streams[.codex]?.observedPageIndex, 6)

        if let streamA = engine.streams[.codex] {
            var streamB = streamA
            streamB.observedPageIndex = 99
            XCTAssertEqual(streamA, streamB, "observedPageIndex 不得影响 StreamState 业务判等")
        } else {
            XCTFail("应存在 codex 流状态")
        }
    }

    func testCodexEquivalentFirstPageCompletionUpdatesObservedPagesWithoutRepublish() async throws {
        // 1) 完整首屏：第 1 次 1 页扫完 -> 刷新后返回相同有序 ID 但分 2 页扫完（保留旧 completion、零额外发布）
        //    -> 识别子会话重新欠填 -> 续跑必须从 pageIndex=2 开始（而非旧值 1）。
        let project = makeProject(id: "workspace_codex_eq_completion")
        let roots = (0...SessionStore.initialSessionPageLimit).map { idx in
            makeSession(
                id: "eq_root_\(idx)",
                projectID: project.id,
                title: "E\(idx)",
                status: "history",
                source: "codex"
            )
        }
        let client = MutableSessionPageClient(projects: [project], page: SessionsPage(sessions: []))
        var refreshPass = 1
        let gate = SharedFirstPageGate()
        client.sessionPageHandler = { cursor in
            let pageIndex = WorkspaceSwipeSignpost.rpcContext?.pageIndex ?? -1
            gate.record(cursor: cursor, pageIndex: pageIndex)
            let currentPass = await MainActor.run { refreshPass }
            if cursor == "eq-v2" {
                return SessionsPage(sessions: [roots[SessionStore.initialSessionPageLimit]], nextCursor: nil, hasMore: false)
            }
            if currentPass == 1 {
                return SessionsPage(
                    sessions: Array(roots[0..<SessionStore.initialSessionPageLimit]),
                    nextCursor: "eq-v1",
                    hasMore: true
                )
            }
            let half = SessionStore.initialSessionPageLimit / 2
            if cursor == nil {
                return SessionsPage(sessions: Array(roots[0..<half]), nextCursor: "eq-mid", hasMore: true)
            }
            return SessionsPage(
                sessions: Array(roots[half..<SessionStore.initialSessionPageLimit]),
                nextCursor: "eq-v2",
                hasMore: true
            )
        }
        var now = Date(timeIntervalSince1970: 1_000)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            sessionListNow: { now },
            sessionListSleep: { _ in }
        )
        store.projects = [project]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))
        let completionKey = store.workspaceSessionFirstPageKey(for: workspace)

        try await store.refreshWorkspaceSessions(projectID: project.id, restartFromFirst: true, runtimeProvider: "codex")
        let firstCompletedAt = try XCTUnwrap(store.workspaceSessionFirstPageCompletionByKey[completionKey]?.completedAt)
        XCTAssertEqual(store.observedWorkspaceSessionFirstPageAdvancedPagesByKey[completionKey], 1)

        var publishCount = 0
        let cancellable = store.$workspaceSessionFirstPageCompletionByKey
            .dropFirst()
            .sink { _ in publishCount += 1 }
        defer { cancellable.cancel() }

        refreshPass = 2
        now = Date(timeIntervalSince1970: 1_060)
        try await store.refreshWorkspaceSessions(projectID: project.id, restartFromFirst: true, runtimeProvider: "codex")
        XCTAssertEqual(publishCount, 0, "业务等价结果更新观测页数不得触发额外 @Published 发布")
        XCTAssertEqual(store.workspaceSessionFirstPageCompletionByKey[completionKey]?.completedAt, firstCompletedAt)
        XCTAssertEqual(store.workspaceSessionFirstPageCompletionByKey[completionKey]?.observedAdvancedPageCount, 1)
        XCTAssertEqual(store.observedWorkspaceSessionFirstPageAdvancedPagesByKey[completionKey], 2)
        XCTAssertEqual(store.sessionPageCursorByProjectID[project.id], "eq-v2")

        // 模拟迟到子会话归属使已完成窗口重新欠填，应沿用最新观测页数 2 与最新游标 eq-v2。
        store.sessions.removeAll { $0.id == "eq_root_1" }
        store.invalidateAuthoritativeWorkspaceSessionPresentationCompletionIfNeeded(workspace: workspace)
        XCTAssertEqual(publishCount, 1)
        XCTAssertEqual(store.workspaceSessionFirstPageCompletionByKey[completionKey]?.continuationCursor, "eq-v2")
        XCTAssertEqual(store.workspaceSessionFirstPageCompletionByKey[completionKey]?.observedAdvancedPageCount, 2)

        let beforeResumeCount = gate.recordedRequests().count
        try await store.ensureAuthoritativeWorkspaceSessionFirstPage(projectID: project.id)
        let resumed = Array(gate.recordedRequests().dropFirst(beforeResumeCount))
        XCTAssertEqual(resumed.map(\.cursor), ["eq-v2"])
        XCTAssertEqual(resumed.map(\.pageIndex), [2], "等价刷新改为 2 页后，失效续跑必须从 pageIndex=2 继续")
        XCTAssertEqual(store.observedWorkspaceSessionFirstPageAdvancedPagesByKey[completionKey], 3)

        // 弱一致性 fastIndexed 页不得覆盖已提交权威观测页数。
        store.recordWorkspaceSessionFirstPageCompletion(
            workspace: workspace,
            page: SessionsPage(sessions: [], observedAdvancedPageCount: 9),
            consistency: .fastIndexed
        )
        XCTAssertEqual(store.observedWorkspaceSessionFirstPageAdvancedPagesByKey[completionKey], 3)

        // 2) 欠填首屏等价结果直接续跑：2 页 -> 刷新等价 1 页（零额外发布）-> 续跑必须从 pageIndex=1 开始。
        let underfillProject = makeProject(id: "workspace_codex_eq_underfill")
        let underfillRoots = (0..<SessionStore.initialSessionPageLimit).map { idx in
            makeSession(
                id: "eq_uf_\(idx)",
                projectID: underfillProject.id,
                title: "U\(idx)",
                status: "history",
                source: "codex"
            )
        }
        let samePageMeta = SessionListMeta(rawPageDisposition: "same_page_retry", retryReason: "git_ownership_pending")
        let underfillClient = MutableSessionPageClient(projects: [underfillProject], page: SessionsPage(sessions: []))
        var underfillPass = 1
        let underfillGate = SharedFirstPageGate()
        underfillClient.sessionPageHandler = { cursor in
            let pageIndex = WorkspaceSwipeSignpost.rpcContext?.pageIndex ?? -1
            underfillGate.record(cursor: cursor, pageIndex: pageIndex)
            let pass = await MainActor.run { underfillPass }
            switch (pass, cursor) {
            case (1, nil):
                return SessionsPage(sessions: [underfillRoots[0]], nextCursor: "u-mid", hasMore: true)
            case (1, "u-mid"):
                return SessionsPage(sessions: [], nextCursor: "u-same", hasMore: true)
            case (1, "u-same"):
                return SessionsPage(sessions: [], nextCursor: "u-same", hasMore: true, listMeta: samePageMeta)
            case (2, nil):
                return SessionsPage(sessions: [underfillRoots[0]], nextCursor: "u-same", hasMore: true)
            case (2, "u-same"):
                return SessionsPage(sessions: [], nextCursor: "u-same", hasMore: true, listMeta: samePageMeta)
            case (3, "u-same"):
                return SessionsPage(sessions: Array(underfillRoots[1...]), nextCursor: nil, hasMore: false)
            default:
                return SessionsPage(sessions: [], nextCursor: nil, hasMore: false)
            }
        }
        let underfillStore = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { underfillClient },
            sessionListSleep: { _ in }
        )
        underfillStore.projects = [underfillProject]
        let underfillWorkspace = try XCTUnwrap(underfillStore.ensureWorkspaceForKnownProjectID(underfillProject.id))
        let underfillKey = underfillStore.workspaceSessionFirstPageKey(for: underfillWorkspace)

        let ufFirst = try await underfillStore.workspaceRuntimeSessionsPage(
            projectID: underfillProject.id, runtimeProvider: "codex", cursor: nil,
            limit: SessionStore.initialSessionPageLimit, restartFromFirst: true, fillsPresentationWindow: true
        )
        XCTAssertEqual(ufFirst.observedAdvancedPageCount, 2)
        XCTAssertEqual(underfillStore.observedWorkspaceSessionFirstPageAdvancedPagesByKey[underfillKey], 2)

        var underfillPublishes = 0
        let ufCancellable = underfillStore.$workspaceSessionFirstPageCompletionByKey
            .dropFirst()
            .sink { _ in underfillPublishes += 1 }
        defer { ufCancellable.cancel() }

        underfillPass = 2
        let ufSecond = try await underfillStore.workspaceRuntimeSessionsPage(
            projectID: underfillProject.id, runtimeProvider: "codex", cursor: nil,
            limit: SessionStore.initialSessionPageLimit, restartFromFirst: true, fillsPresentationWindow: true
        )
        XCTAssertEqual(ufSecond.observedAdvancedPageCount, 1)
        XCTAssertEqual(underfillPublishes, 0, "欠填等价结果也不得触发额外 @Published 发布")
        XCTAssertEqual(underfillStore.observedWorkspaceSessionFirstPageAdvancedPagesByKey[underfillKey], 1)

        underfillPass = 3
        let beforeUFResume = underfillGate.recordedRequests().count
        let ufResumed = try await underfillStore.workspaceRuntimeSessionsPage(
            projectID: underfillProject.id, runtimeProvider: "codex", cursor: nil,
            limit: SessionStore.initialSessionPageLimit, restartFromFirst: false, fillsPresentationWindow: true
        )
        let ufResumeRecords = Array(underfillGate.recordedRequests().dropFirst(beforeUFResume))
        XCTAssertEqual(ufResumeRecords.map(\.cursor), ["u-same"])
        XCTAssertEqual(ufResumeRecords.map(\.pageIndex), [1], "欠填等价刷新改为 1 页后，续跑必须从 pageIndex=1 继续")
        XCTAssertEqual(ufResumed.observedAdvancedPageCount, 2)
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().activeIntervalCount, 0)
    }

    func testBackgroundGlobalAndReauthorizationSamePageRetryPageIndices() async throws {
        let samePageMeta = SessionListMeta(rawPageDisposition: "same_page_retry", retryReason: "git_ownership_pending")
        let advanceMeta = SessionListMeta(rawPageDisposition: "advance")

        // 1) 后台受控全局发现：网关在 same_page_retry 返回指向原页的新 opaque cursor 时，
        //    观测页索引不递增（[0, 0, 1, 1]），同时保留 4 次请求预算上限不变。
        let globalGate = SharedFirstPageGate()
        let globalClient = MockSessionStoreClient(
            projects: [],
            sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { runtime, cursor, _ in
                guard runtime == "codex" else { return SessionsPage(sessions: []) }
                globalGate.record(cursor: cursor, pageIndex: WorkspaceSwipeSignpost.rpcContext?.pageIndex ?? -1)
                switch cursor {
                case nil:
                    return SessionsPage(sessions: [], nextCursor: "g-tok-retry-0", hasMore: true, listMeta: samePageMeta)
                case "g-tok-retry-0":
                    return SessionsPage(sessions: [], nextCursor: "g-tok-page-1", hasMore: true, listMeta: advanceMeta)
                case "g-tok-page-1":
                    return SessionsPage(sessions: [], nextCursor: "g-tok-retry-1", hasMore: true, listMeta: samePageMeta)
                case "g-tok-retry-1":
                    return SessionsPage(sessions: [], nextCursor: "g-tok-page-2", hasMore: true, listMeta: advanceMeta)
                default:
                    return SessionsPage(sessions: [], nextCursor: nil, hasMore: false, listMeta: advanceMeta)
                }
            }
        )
        let globalStore = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { globalClient }
        )
        await globalStore.refreshSessionLibraryIndex()
        let globalRecords = globalGate.recordedRequests()
        XCTAssertEqual(
            globalRecords.map(\.cursor),
            [nil, "g-tok-retry-0", "g-tok-page-1", "g-tok-retry-1"],
            "4 次请求预算上限与游标链必须保持不变"
        )
        XCTAssertEqual(
            globalRecords.map(\.pageIndex),
            [0, 0, 1, 1],
            "same_page_retry 返回新游标时不得递增后台全局观测页索引"
        )

        // 2) 后台受控全局 cursor 失效重走首页时，观测页索引同步归零（[0, 1, 0]）。
        let expiredGate = SharedFirstPageGate()
        var didExpire = false
        let expiredClient = MockSessionStoreClient(
            projects: [],
            sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { runtime, cursor, _ in
                guard runtime == "codex" else { return SessionsPage(sessions: []) }
                expiredGate.record(cursor: cursor, pageIndex: WorkspaceSwipeSignpost.rpcContext?.pageIndex ?? -1)
                let alreadyExpired = await MainActor.run { didExpire }
                if cursor == nil, !alreadyExpired {
                    return SessionsPage(sessions: [], nextCursor: "exp-c1", hasMore: true, listMeta: advanceMeta)
                }
                if cursor == "exp-c1" {
                    await MainActor.run { didExpire = true }
                    throw ControlledGlobalListCursorExpiredError()
                }
                return SessionsPage(sessions: [], nextCursor: nil, hasMore: false, listMeta: advanceMeta)
            }
        )
        let expiredStore = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { expiredClient }
        )
        await expiredStore.refreshSessionLibraryIndex()
        XCTAssertEqual(expiredGate.recordedRequests().map(\.cursor), [nil, "exp-c1", nil])
        XCTAssertEqual(expiredGate.recordedRequests().map(\.pageIndex), [0, 1, 0])

        func consumeRecordedPageIndex(previous: inout [String: Int]) -> Int? {
            let current = WorkspaceSwipeSignpost.snapshot().rpcSentByPageIndex
            var deltaKey: String?
            for (key, value) in current where value == previous[key, default: 0] + 1 {
                deltaKey = key
            }
            previous = current
            return deltaKey.flatMap(Int.init)
        }

        // 3) 无 cwd 受控全局重授权扫描：same_page_retry 返回新游标不递增页索引（[0, 0, 1, 1]）。
        let reauthProject = AgentProject(id: "proj_reauth_global_idx", name: "ReauthGlobal", path: "/tmp/proj_reauth_global_idx")
        let globalTransport = FakeCodexAppServerTransport()
        let globalRuntime = CodexAppServerSessionRuntime(
            endpoint: "http://localhost:8787",
            token: "test-token",
            transportFactory: { globalTransport },
            configProvider: {
                makeDirectAppServerConfig(project: reauthProject, allowedMethods: [
                    "initialize", "initialized", "thread/list", "thread/read", "thread/turns/list"
                ])
            }
        )
        let unlistedSession = AgentSession(
            id: "reauth_global_target",
            projectID: reauthProject.id,
            project: reauthProject.name,
            dir: "/tmp/unlisted_worktree_reauth",
            title: "worktree",
            status: "history",
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "reauth_global_target",
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 2)
        )
        await globalRuntime.rememberForkedSession(unlistedSession)
        let globalPageTask = Task {
            try await globalRuntime.messagesPageFromTurnPages(
                sessionID: unlistedSession.id, before: nil, limit: 20, loadMode: .economy,
                projects: [reauthProject], canHydrateTurnItems: false, recoveringInterruptedTurnID: nil
            )
        }
        let gInit = try await waitForFakeAppServerRequest(globalTransport, method: "initialize")
        transportResponse(globalTransport, id: gInit.id, result: #"{"userAgent":"fake","platformFamily":"macos"}"#)
        let gRejected = try await waitForFakeAppServerRequest(globalTransport, method: "thread/turns/list")
        WorkspaceSwipeSignpost.resetCounters()
        var gPrevCounts: [String: Int] = [:]
        var gReauthCursors: [String?] = []
        var gReauthIndices: [Int] = []
        let gSteps: [String] = [
            #"{"data":[],"nextCursor":"reauth-retry-0","listMeta":{"schemaVersion":1,"pageDisposition":"same_page_retry","retryReason":"git_ownership_pending"}}"#,
            #"{"data":[],"nextCursor":"reauth-page-1","listMeta":{"schemaVersion":1,"pageDisposition":"advance"}}"#,
            #"{"data":[],"nextCursor":"reauth-retry-1","listMeta":{"schemaVersion":1,"pageDisposition":"same_page_retry","retryReason":"git_ownership_pending"}}"#,
            #"{"data":[{"id":"reauth_global_target"}],"nextCursor":null,"listMeta":{"schemaVersion":1,"pageDisposition":"advance"}}"#
        ]
        var gAfter = await globalTransport.sentMessages().count
        transportErrorResponse(
            globalTransport, id: gRejected.id, code: -32080,
            message: "thread/turns/list.threadId 未由当前 gateway 连接授权"
        )
        for payload in gSteps {
            let req = try await waitForFakeAppServerRequest(globalTransport, method: "thread/list", after: gAfter)
            XCTAssertNil(req.params?.objectValue?["cwd"], "未在 allowlist 的目录应走受控全局重授权扫描")
            gReauthCursors.append(req.params?.objectValue?["cursor"]?.stringValue)
            gReauthIndices.append(try XCTUnwrap(consumeRecordedPageIndex(previous: &gPrevCounts)))
            gAfter = await globalTransport.sentMessages().count
            transportResponse(globalTransport, id: req.id, result: payload)
        }
        let gRetried = try await waitForFakeAppServerRequest(globalTransport, method: "thread/turns/list", after: gAfter)
        transportResponse(globalTransport, id: gRetried.id, result: #"{"data":[],"nextCursor":null}"#)
        _ = try await globalPageTask.value
        await globalRuntime.shutdownForHostSwitch()
        XCTAssertEqual(gReauthCursors, [nil, "reauth-retry-0", "reauth-page-1", "reauth-retry-1"])
        XCTAssertEqual(gReauthIndices, [0, 0, 1, 1], "受控全局重授权扫描不得按循环轮次递增页索引")
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().rpcSentByPageIndex, ["0": 2, "1": 2])
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().activeIntervalCount, 0)

        // 4) 带 cwd 目录重授权扫描：same_page_retry 同样不递增页索引（[0, 0, 1]）。
        let scopedProject = AgentProject(id: "proj_reauth_scoped_idx", name: "ReauthScoped", path: "/tmp/proj_reauth_scoped_idx")
        let scopedTransport = FakeCodexAppServerTransport()
        let scopedRuntime = CodexAppServerSessionRuntime(
            endpoint: "http://localhost:8787",
            token: "test-token",
            runtimeProvider: "claude",
            transportFactory: { scopedTransport },
            configProvider: {
                makeDirectAppServerConfig(
                    project: scopedProject,
                    channels: [makeClaudeChannelMetadata(methods: [
                        "initialize", "initialized", "thread/list", "thread/read", "thread/turns/list"
                    ])]
                )
            }
        )
        let scopedSession = makeSession(
            id: "reauth_scoped_target", projectID: scopedProject.id, title: "scoped",
            status: "history", source: "claude", runtimeProvider: "claude"
        )
        await scopedRuntime.rememberForkedSession(scopedSession)
        let scopedPageTask = Task {
            try await scopedRuntime.messagesPageFromTurnPages(
                sessionID: scopedSession.id, before: nil, limit: 20, loadMode: .economy,
                projects: [scopedProject], canHydrateTurnItems: false, recoveringInterruptedTurnID: nil
            )
        }
        let sInit = try await waitForFakeAppServerRequest(scopedTransport, method: "initialize")
        transportResponse(scopedTransport, id: sInit.id, result: #"{"userAgent":"fake","platformFamily":"macos"}"#)
        let sRejected = try await waitForFakeAppServerRequest(scopedTransport, method: "thread/turns/list")
        WorkspaceSwipeSignpost.resetCounters()
        var sPrevCounts: [String: Int] = [:]
        var sReauthIndices: [Int] = []
        let sSteps: [String] = [
            #"{"data":[],"nextCursor":"scoped-retry-0","listMeta":{"schemaVersion":1,"pageDisposition":"same_page_retry","retryReason":"git_ownership_pending"}}"#,
            #"{"data":[],"nextCursor":"scoped-page-1","listMeta":{"schemaVersion":1,"pageDisposition":"advance"}}"#,
            #"{"data":[{"id":"reauth_scoped_target"}],"nextCursor":null,"listMeta":{"schemaVersion":1,"pageDisposition":"advance"}}"#
        ]
        var sAfter = await scopedTransport.sentMessages().count
        transportErrorResponse(
            scopedTransport, id: sRejected.id, code: -32080,
            message: "thread/turns/list.threadId 未由当前 gateway 连接授权"
        )
        for payload in sSteps {
            let req = try await waitForFakeAppServerRequest(scopedTransport, method: "thread/list", after: sAfter)
            XCTAssertEqual(req.params?.objectValue?["cwd"]?.stringValue, scopedProject.path)
            sReauthIndices.append(try XCTUnwrap(consumeRecordedPageIndex(previous: &sPrevCounts)))
            sAfter = await scopedTransport.sentMessages().count
            transportResponse(scopedTransport, id: req.id, result: payload)
        }
        let sRetried = try await waitForFakeAppServerRequest(scopedTransport, method: "thread/turns/list", after: sAfter)
        transportResponse(scopedTransport, id: sRetried.id, result: #"{"data":[],"nextCursor":null}"#)
        _ = try await scopedPageTask.value
        await scopedRuntime.shutdownForHostSwitch()
        XCTAssertEqual(sReauthIndices, [0, 0, 1], "目录重授权扫描遇 same_page_retry 不得递增页索引")
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().rpcSentByPageIndex, ["0": 2, "1": 1])
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().activeIntervalCount, 0)

        // 5) 兼容无 listMeta 的旧版受控全局响应：游标推进 +1，未推进 +0；same_page_retry 即使游标变化仍为 +0。
        XCTAssertEqual(
            SessionListMeta.observedPageIndexDelta(
                listMeta: nil, previousCursor: nil, nextCursor: "legacy-c1", hasMore: true, isControlledGlobal: true
            ),
            1
        )
        XCTAssertEqual(
            SessionListMeta.observedPageIndexDelta(
                listMeta: nil, previousCursor: "legacy-c1", nextCursor: "legacy-c1", hasMore: true, isControlledGlobal: true
            ),
            0
        )
        XCTAssertEqual(
            SessionListMeta.observedPageIndexDelta(
                listMeta: samePageMeta, previousCursor: "c0", nextCursor: "c0-rotated", hasMore: true, isControlledGlobal: true
            ),
            0
        )
    }

    func testCodexContinuationCapturesCursorAndObservedPageIndexBeforeAwait() async throws {
        // 1) 限流冷却等待期间另一轮请求推进首屏（观测页数 2 -> 5），旧 waiter 恢复后仍须用旧游标配旧页索引 2。
        let project = makeProject(id: "workspace_codex_await_cooldown")
        let roots = (0..<SessionStore.initialSessionPageLimit).map { idx in
            makeSession(id: "cd_root_\(idx)", projectID: project.id, title: "C\(idx)", status: "history", source: "codex")
        }
        let samePageMeta = SessionListMeta(rawPageDisposition: "same_page_retry", retryReason: "git_ownership_pending")
        let requestGate = SharedFirstPageGate()
        let sleepGate = SharedFirstPageGate()
        defer { sleepGate.release() }
        var shouldInjectInitialRetry = true
        let client = MutableSessionPageClient(projects: [project], page: SessionsPage(sessions: []))
        client.sessionPageHandler = { cursor in
            requestGate.record(cursor: cursor, pageIndex: WorkspaceSwipeSignpost.rpcContext?.pageIndex ?? -1)
            switch cursor {
            case nil:
                return SessionsPage(sessions: [roots[0]], nextCursor: "cool-c1", hasMore: true)
            case "cool-c1":
                return SessionsPage(sessions: [], nextCursor: "cool-c2", hasMore: true)
            case "cool-c2":
                let retry: Bool = await MainActor.run {
                    guard shouldInjectInitialRetry else { return false }
                    shouldInjectInitialRetry = false
                    return true
                }
                if retry {
                    return SessionsPage(sessions: [], nextCursor: "cool-c2", hasMore: true, listMeta: samePageMeta)
                }
                return SessionsPage(sessions: [roots[1]], nextCursor: "cool-c3", hasMore: true)
            case "cool-c3":
                return SessionsPage(sessions: [roots[2]], nextCursor: "cool-c4", hasMore: true)
            case "cool-c4":
                return SessionsPage(sessions: Array(roots[3...]), nextCursor: "cool-c5", hasMore: true)
            default:
                return SessionsPage(sessions: [], nextCursor: nil, hasMore: false)
            }
        }
        var now = Date(timeIntervalSince1970: 2_000)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            sessionListNow: { now },
            sessionListSleep: { _ in await sleepGate.markEnteredAndWait() }
        )
        store.projects = [project]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))
        let completionKey = store.workspaceSessionFirstPageKey(for: workspace)

        try await store.refreshWorkspaceSessions(projectID: project.id, restartFromFirst: false, runtimeProvider: "codex")
        XCTAssertEqual(store.authoritativeWorkspaceSessionFirstPageContinuationCursor(workspace: workspace), "cool-c2")
        XCTAssertEqual(store.observedWorkspaceSessionFirstPageAdvancedPagesByKey[completionKey], 2)

        store.sessionListCooldownUntilByBudgetKey[store.sessionListBudgetKey(for: workspace)] = now.addingTimeInterval(10)
        let staleWaiterTask = Task { @MainActor in
            try await store.sessionListFirstPage(
                workspace: workspace,
                limit: SessionStore.initialSessionPageLimit,
                reuseRecent: false,
                consistency: .authoritative,
                source: .workspaceForeground,
                restartFromFirst: false,
                runtimeProvider: "codex"
            )
        }
        for _ in 0..<200 where !sleepGate.hasEntered {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(sleepGate.hasEntered, "旧续跑 waiter 应挂起在限流冷却等待中")

        // 挂起期间另一轮请求推进首屏，将累计观测页数从 2 更新为 5。
        now = Date(timeIntervalSince1970: 2_020)
        try await store.refreshWorkspaceSessions(projectID: project.id, restartFromFirst: false, runtimeProvider: "codex")
        XCTAssertEqual(store.observedWorkspaceSessionFirstPageAdvancedPagesByKey[completionKey], 5)
        XCTAssertNil(store.authoritativeWorkspaceSessionFirstPageContinuationCursor(workspace: workspace))

        let beforeStaleResume = requestGate.recordedRequests().count
        sleepGate.release()
        let staleResult = try await staleWaiterTask.value
        let staleRequests = Array(requestGate.recordedRequests().dropFirst(beforeStaleResume))
        XCTAssertEqual(staleResult.requestedCursor, "cool-c2")
        XCTAssertEqual(staleRequests.map(\.cursor), ["cool-c2", "cool-c3", "cool-c4"])
        XCTAssertEqual(staleRequests.map(\.pageIndex), [2, 3, 4], "冷却恢复后旧游标必须沿用挂起前捕获的页索引 2")
        XCTAssertEqual(staleResult.page.observedAdvancedPageCount, 5, "返回值应基于挂起前捕获的基数 2 累加（2+3）")
        let didApplyStale = store.applyWorkspaceSessionFirstPage(
            workspace: workspace, page: staleResult.page, runtimeProvider: staleResult.runtimeProvider,
            consistency: .authoritative, requestedCursor: staleResult.requestedCursor,
            requestLineage: staleResult.requestLineage
        )
        XCTAssertFalse(didApplyStale, "迟到旧游标结果仍应被游标校验拒绝")
        XCTAssertEqual(store.observedWorkspaceSessionFirstPageAdvancedPagesByKey[completionKey], 5)

        // 2) 排空在途 fastIndexed 弱请求期间另一轮重启将观测页数从 3 改为 1，旧 waiter 恢复后仍须用页索引 3。
        let drainProject = makeProject(id: "workspace_codex_await_drain")
        let drainRoots = (0..<SessionStore.initialSessionPageLimit).map { idx in
            makeSession(id: "dr_root_\(idx)", projectID: drainProject.id, title: "D\(idx)", status: "history", source: "codex")
        }
        let weakGate = SharedFirstPageGate()
        defer { weakGate.release() }
        let drainClient = MutableSessionPageClient(projects: [drainProject], page: SessionsPage(sessions: []))
        drainClient.sessionPageHandler = { cursor in
            weakGate.record(cursor: cursor, pageIndex: WorkspaceSwipeSignpost.rpcContext?.pageIndex ?? -1)
            if cursor == nil {
                await weakGate.markEnteredAndWait()
                return SessionsPage(sessions: [drainRoots[0]], nextCursor: nil, hasMore: false)
            }
            return SessionsPage(sessions: Array(drainRoots[1...]), nextCursor: nil, hasMore: false)
        }
        let drainStore = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
            logStore: LogStore(), clientFactory: { drainClient }
        )
        drainStore.projects = [drainProject]
        let drainWorkspace = try XCTUnwrap(drainStore.ensureWorkspaceForKnownProjectID(drainProject.id))
        let drainKey = drainStore.workspaceSessionFirstPageKey(for: drainWorkspace)
        drainStore.recordWorkspaceSessionFirstPageCompletion(
            workspace: drainWorkspace,
            page: SessionsPage(sessions: [drainRoots[0]], nextCursor: "weak-c3", hasMore: true, observedAdvancedPageCount: 3),
            consistency: .authoritative
        )
        XCTAssertEqual(drainStore.observedWorkspaceSessionFirstPageAdvancedPagesByKey[drainKey], 3)

        let weakTask = Task { @MainActor in
            try await drainStore.sessionListFirstPage(
                workspace: drainWorkspace, limit: SessionStore.initialSessionPageLimit,
                reuseRecent: false, consistency: .fastIndexed, source: .bootstrap, runtimeProvider: "codex"
            )
        }
        for _ in 0..<200 where !weakGate.hasEntered {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(weakGate.hasEntered)

        var authStarted = false
        let authTask = Task { @MainActor in
            authStarted = true
            return try await drainStore.sessionListFirstPage(
                workspace: drainWorkspace, limit: SessionStore.initialSessionPageLimit,
                reuseRecent: false, consistency: .authoritative, source: .workspaceForeground,
                restartFromFirst: false, runtimeProvider: "codex"
            )
        }
        for _ in 0..<200 where !authStarted {
            await Task.yield()
        }
        XCTAssertTrue(authStarted)

        // authTask 已在 MainActor 同步捕获 weak-c3 与页数 3 并挂起在排空 weakTask 上；此时模拟重启改写页数为 1。
        drainStore.recordWorkspaceSessionFirstPageCompletion(
            workspace: drainWorkspace,
            page: SessionsPage(sessions: drainRoots, nextCursor: "restarted-c1", hasMore: true, observedAdvancedPageCount: 1),
            consistency: .authoritative
        )
        XCTAssertEqual(drainStore.observedWorkspaceSessionFirstPageAdvancedPagesByKey[drainKey], 1)

        weakGate.release()
        _ = try await weakTask.value
        let authResult = try await authTask.value
        let drainRecords = weakGate.recordedRequests()
        XCTAssertEqual(drainRecords.map(\.cursor), [nil, "weak-c3"])
        XCTAssertEqual(drainRecords.map(\.pageIndex), [0, 3], "排空在途弱请求恢复后旧游标必须配挂起前捕获的页索引 3")
        XCTAssertEqual(authResult.page.observedAdvancedPageCount, 4)
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().activeIntervalCount, 0)
    }

    func testLibraryIndexRPCModeAndPerfLaunchFlagConsistency() async {
        var config = DebugWorkspacePerfClientConfig()
        config.workspaceCount = 1
        config.sessionsPerWorkspace = 2
        config.pageDelayMilliseconds = 0
        let client = DebugWorkspacePerfAPIClient(config: config)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
            logStore: LogStore(), clientFactory: { client }
        )
        store.setProjectsIfChanged(client.seededProjects)
        store.setRecentWorkspacesIfChanged(client.seededWorkspaces)
        let workspace = client.seededWorkspaces[0]

        WorkspaceSwipeSignpost.resetCounters()
        _ = await store.sessionLibraryPage(workspace: workspace, runtimeProvider: "codex", consistency: .fastIndexed)
        _ = await store.sessionLibraryPage(workspace: workspace, runtimeProvider: "claude", consistency: .fastIndexed)
        let bgSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(bgSnap.rpcSentBackgroundCount, 2, ".libraryIndex 无上游上下文时应归入 background")
        XCTAssertEqual(bgSnap.rpcSentSingleCount, 0, ".libraryIndex 不得误计入 single")
        XCTAssertEqual(bgSnap.rpcSentAllCount, 0)

        WorkspaceSwipeSignpost.resetCounters()
        let singleCtx = WorkspaceSwipeSignpost.RPCContext(workspaceID: workspace.id, runtime: "codex", mode: .single)
        _ = await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
            await store.sessionLibraryPage(workspace: workspace, runtimeProvider: "codex", consistency: .authoritative)
        }
        let allCtx = WorkspaceSwipeSignpost.RPCContext(workspaceID: workspace.id, runtime: "claude", mode: .all)
        _ = await WorkspaceSwipeSignpost.$rpcContext.withValue(allCtx) {
            await store.sessionLibraryPage(workspace: workspace, runtimeProvider: "claude", consistency: .authoritative)
        }
        let explicitSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(explicitSnap.rpcSentSingleCount, 1, "显式 single 上下文应保留")
        XCTAssertEqual(explicitSnap.rpcSentAllCount, 1, "显式 all 上下文应保留")
        XCTAssertEqual(explicitSnap.rpcSentBackgroundCount, 0)
        XCTAssertEqual(explicitSnap.activeIntervalCount, 0)

        let envOnly = DebugLaunchConfiguration.parse(arguments: [], environment: ["MIMI_DEBUG_SEED_PERF_WORKSPACE_UI": "1"])
        XCTAssertFalse(envOnly.seedsPerfWorkspaceUI)
        XCTAssertFalse(envOnly.opensWorkbenchWithoutPairing)
        XCTAssertFalse(envOnly.seedsStoreScreenshotUI)
        let argEnabled = DebugLaunchConfiguration.parse(arguments: ["--debug-seed-perf-workspace-ui"], environment: [:])
        XCTAssertTrue(argEnabled.seedsPerfWorkspaceUI)
    }

    func testCodexTransportSendCancellationAndEmptySelectionSource() async throws {
        let singleCtx = WorkspaceSwipeSignpost.RPCContext(workspaceID: "ws-cancel", runtime: "codex", mode: .single)

        func runSendFailure(_ injectedError: Error) async throws -> WorkspaceSwipeSignpost.Snapshot {
            let inner = FakeCodexAppServerTransport()
            let transport = SendFailingCodexAppServerTransport(inner: inner, error: injectedError)
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectFakeAppServer(conn, transport: inner)
            WorkspaceSwipeSignpost.resetCounters()
            do {
                _ = try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
                XCTFail("底层发送失败应传播 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}
            let snap = WorkspaceSwipeSignpost.snapshot()
            await conn.disconnect()
            return snap
        }

        // 1) URLError.cancelled 与 CancellationError -> 计入 transport 取消，不抬高普通 RPC 错误计数，原错误传播不变。
        for (injectedError, expectedCause) in [
            (URLError(.cancelled) as Error, WorkspaceSwipeSignpost.CancelCause.transportAborted),
            (CancellationError() as Error, WorkspaceSwipeSignpost.CancelCause.requestCancelled),
        ] {
            let snap = try await runSendFailure(injectedError)
            XCTAssertEqual(snap.rpcSentCount, 1)
            XCTAssertEqual(snap.cancelTransportCount, 1, "底层明确取消应计入 transport 取消")
            XCTAssertEqual(snap.cancelTransportSingleCount, 1)
            XCTAssertEqual(snap.rpcTransportCancelledCount, 1)
            XCTAssertEqual(snap.rpcErrorCount, 0, "底层明确取消不得计入普通 RPC 错误")
            XCTAssertEqual(snap.cancelLocalWaitCount, 0)
            XCTAssertEqual(snap.cancelByCause[expectedCause.rawValue], 1)
            XCTAssertEqual(snap.activeIntervalCount, 0)
        }

        // 2) 非取消发送错误仍计入 rpcErrorCount，不误记 transport 取消。
        let errSnap = try await runSendFailure(URLError(.timedOut))
        XCTAssertEqual(errSnap.rpcErrorCount, 1)
        XCTAssertEqual(errSnap.cancelTransportCount, 0)
        XCTAssertEqual(errSnap.rpcTransportCancelledCount, 0)
        XCTAssertEqual(errSnap.activeIntervalCount, 0)

        // 3) cancelPendingRequest 已按 local_wait 收口后，底层 send 再抛 URLError.cancelled 不得重复记 transport。
        let gate = SharedFirstPageGate()
        defer { gate.release() }
        let raceInner = FakeCodexAppServerTransport()
        let raceTransport = SendFailingCodexAppServerTransport(inner: raceInner, error: URLError(.cancelled), gate: gate)
        let raceConn = CodexAppServerConnection(transport: raceTransport, requestTimeout: 2)
        try await connectFakeAppServer(raceConn, transport: raceInner)
        WorkspaceSwipeSignpost.resetCounters()
        let sendTask = Task {
            try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                try await raceConn.send(CodexAppServerRequestSpec(method: "thread/list"))
            }
        }
        try await waitUntil { gate.hasEntered }
        XCTAssertTrue(gate.hasEntered)
        sendTask.cancel()
        do {
            _ = try await sendTask.value
            XCTFail("取消本地等待应抛 outcomeUnknown")
        } catch CodexAppServerConnectionError.outcomeUnknown {}
        gate.release()
        try await waitUntil { raceTransport.didThrow }
        await raceConn.disconnect()
        let raceSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(raceSnap.cancelLocalWaitCount, 1)
        XCTAssertEqual(raceSnap.rpcLocalWaitCancelledCount, 1)
        XCTAssertEqual(raceSnap.cancelTransportCount, 0, "已按 local_wait 收口后不得重复记 transport")
        XCTAssertEqual(raceSnap.rpcTransportCancelledCount, 0)
        XCTAssertEqual(raceSnap.rpcErrorCount, 0)
        XCTAssertEqual(raceSnap.activeIntervalCount, 0)

        // 4) 目录清空（nextID == nil）不得记为 tap。
        let tracker = WorkspacePagerDragSignpostTracker()
        XCTAssertEqual(
            tracker.recordSelectionChange(previousID: "ws-0", nextID: nil, isExplicitTap: true, isUserPaging: false),
            .restore, "清空选择不得标为 tap"
        )
        XCTAssertEqual(
            tracker.recordSelectionChange(previousID: "ws-0", nextID: nil, isExplicitTap: false, isUserPaging: true),
            .swipe
        )
        XCTAssertEqual(
            tracker.recordSelectionChange(previousID: "ws-0", nextID: "ws-1", isExplicitTap: true, isUserPaging: false),
            .tap
        )
    }

    private final class SendFailingCodexAppServerTransport: CodexAppServerTransport, @unchecked Sendable {
        private let inner: FakeCodexAppServerTransport
        private let error: Error
        private let gate: SharedFirstPageGate?
        private let lock = NSLock()
        private var thrown = false

        var didThrow: Bool { lock.withLock { thrown } }

        init(inner: FakeCodexAppServerTransport, error: Error, gate: SharedFirstPageGate? = nil) {
            self.inner = inner
            self.error = error
            self.gate = gate
        }

        func connect(url: URL, token: String) async throws { try await inner.connect(url: url, token: token) }
        func receive() async throws -> String? { try await inner.receive() }
        func close() async { await inner.close() }

        func send(_ text: String) async throws {
            if let request = try? decodeAppServerRequest(text), request.method == "thread/list" {
                if let gate { await gate.markEnteredAndWait() }
                lock.withLock { thrown = true }
                throw error
            }
            try await inner.send(text)
        }
    }

    private final class SharedFirstPageGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?
        private var requests: [(cursor: String?, pageIndex: Int)] = []

        var hasEntered: Bool {
            lock.withLock { entered }
        }

        func record(cursor: String?, pageIndex: Int) {
            lock.withLock {
                requests.append((cursor, pageIndex))
            }
        }

        func recordedRequests() -> [(cursor: String?, pageIndex: Int)] {
            lock.withLock { requests }
        }

        func markEnteredAndWait() async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResumeImmediately: Bool = lock.withLock {
                    entered = true
                    if released {
                        return true
                    }
                    continuation = cont
                    return false
                }
                if shouldResumeImmediately {
                    cont.resume()
                }
            }
        }

        func release() {
            let pending: CheckedContinuation<Void, Never>? = lock.withLock {
                released = true
                let current = continuation
                continuation = nil
                return current
            }
            pending?.resume()
        }
    }
#endif
}
