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
#endif
}
