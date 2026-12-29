import XCTest

/// PR-1 工作区横向切换离线 UI 性能与基线回归测试（固定 `iPad Pro 13-inch (M5)` Simulator，Debug）。
///
/// 职责边界：
/// - 消费 `#if DEBUG` 离线可控分页与连续事件流夹具（`--debug-seed-perf-workspace-ui`），不连外网；
/// - 校验滑动路径、**断言实际切页数**、每轮重置起点、收集分层网络/取消与 body 计数器快照及 signpost；
/// - 真机 GPU/离屏渲染、Energy Impact 与发热由 Release/Profile 真机路径单独采集，不在此替代。
final class WorkspaceSwipePerformanceUITests: XCTestCase {
    private static let subsystem = "com.gaixianggeng.mimi"
    private static let category = "WorkspaceSwipe"
    private static let workspaceCount = 12

    private struct PerfSnapshot: Decodable {
        let pageActionCount: Int
        let pageActionByKind: [String: Int]?
        let pagerDragCount: Int
        let geometryTickCount: Int
        let selectionCommitCount: Int
        let rootBodyCount: Int
        let detailProjectionCount: Int
        let detailGroupingCount: Int
        let gitSummaryBatchCount: Int
        let gitSummaryFetchedCount: Int
        let gitSummarySkippedTTLCount: Int
        let indexRebuildCount: Int

        let logicalRefreshCount: Int
        let logicalRefreshSingleCount: Int
        let logicalRefreshAllCount: Int
        let logicalRefreshOutcomeCounts: [String: Int]?

        let refreshAttemptCount: Int
        let refreshAttemptRetryCount: Int
        let reuseSharedInFlightCount: Int
        let reuseLargerInFlightCount: Int
        let reuseCacheCount: Int
        let reuseStaleCacheCount: Int

        let rpcSentCount: Int
        let rpcSentSingleCount: Int
        let rpcSentAllCount: Int
        let rpcSentBackgroundCount: Int
        let rpcSentByRuntime: [String: Int]
        let rpcSentByPageIndex: [String: Int]?
        let rpcRateLimitedCount: Int
        let rpcLocalWaitCancelledCount: Int?
        let rpcTransportCancelledCount: Int
        let rpcErrorCount: Int

        let cancelPageTaskCount: Int
        let cancelPageTaskSingleCount: Int
        let cancelPageTaskAllCount: Int
        let cancelLocalWaitCount: Int?
        let cancelLocalWaitSingleCount: Int?
        let cancelLocalWaitAllCount: Int?
        let cancelTransportCount: Int
        let cancelTransportSingleCount: Int
        let cancelTransportAllCount: Int
        let cancelByCause: [String: Int]?

        let harnessWakeupFollowBatchCount: Int
        let harnessWakeupFollowNextCount: Int
        let harnessWakeupEventsCount: Int

        struct IntervalDurationStats: Codable {
            let count: Int
            let p50Ms: Double
            let p95Ms: Double
            let maxMs: Double
        }

        let intervalBeginCount: Int
        let intervalEndCount: Int
        let activeIntervalCount: Int
        let activeIntervalKinds: [String: Int]?
        let intervalDurationsByKind: [String: IntervalDurationStats]?
        let resetSequence: Int?
        let backgroundStreamEventsEmitted: Int

        var nonPageActionActiveIntervalCount: Int {
            let pageActionCount = activeIntervalKinds?["workspace_page_action"] ?? 0
            return max(0, activeIntervalCount - pageActionCount)
        }

        var activeKindsDescription: String {
            guard let activeIntervalKinds, !activeIntervalKinds.isEmpty else {
                return "{}"
            }
            return activeIntervalKinds
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: ",")
        }
    }

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        if let app, app.state != .notRunning {
            app.terminate()
        }
        app = nil
    }

    // MARK: - 1. 首次进入（冷页，自动开启 workspace_page_action=first_enter）

    func testFirstEnterWorkspacesCold() throws {
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        let metrics: [XCTMetric] = [
            XCTClockMetric(),
            XCTMemoryMetric(application: XCUIApplication()),
            XCTOSSignpostMetric(
                subsystem: Self.subsystem,
                category: Self.category,
                name: "workspace_page_action"
            ),
            XCTOSSignpostMetric(
                subsystem: Self.subsystem,
                category: Self.category,
                name: "workspace_session_refresh_logical"
            ),
        ]

        var snapshots: [PerfSnapshot] = []
        var actionEnded = false
        measure(metrics: metrics, options: options) {
            let execIndex = snapshots.count
            actionEnded = false
            startMeasuring()
            launchFixture(
                mode: "single",
                pageState: "cold",
                pageDelayMs: 30,
                extraArguments: ["--debug-perf-auto-first-enter-action"]
            )
            defer {
                if !actionEnded {
                    tapProbe("perf.fixture.actionEnd")
                    actionEnded = true
                }
            }
            let firstChip = chip(index: 0)
            XCTAssertTrue(firstChip.waitForExistence(timeout: 12), "首次冷进入应渲染第 0 个工作区胶囊")
            XCTAssertTrue(waitUntilSelected(chipIndex: 0, timeout: 8), "首次冷进入应默认选中 perf-ws-00")
            // 在 `stopMeasuring()` 之前结束 `workspace_page_action(action=first_enter)`，
            // 确保 `XCTOSSignpostMetric` 在采样窗口内捕获完整 begin/end 配对。
            waitForSessionRowsSettled(timeout: 8, ignoringPageAction: true)
            endPageActionAndWaitSettled(timeout: 6)
            actionEnded = true
            stopMeasuring()

            snapshots.append(readSnapshot(attachmentName: "first_enter_cold_exec\(execIndex)"))
            app.terminate()
        }

        attachFormalSignpostDurationSummary(
            label: "first_enter_cold",
            snapshots: snapshots,
            formalIterationCount: options.iterationCount
        )

        let snapshot = try XCTUnwrap(snapshots.last)
        XCTAssertEqual(snapshot.pageActionByKind?["first_enter"], 1, "首次进入应记录 action=first_enter 的 workspace_page_action")
        XCTAssertEqual(snapshot.intervalDurationsByKind?["workspace_page_action"]?.count, 1, "首次进入 snapshot 应包含 workspace_page_action 耗时统计")
        XCTAssertGreaterThanOrEqual(snapshot.intervalDurationsByKind?["workspace_session_refresh_logical"]?.count ?? 0, 1, "首次进入 snapshot 应包含 workspace_session_refresh_logical 耗时统计")
        XCTAssertGreaterThanOrEqual(snapshot.logicalRefreshCount, 1, "冷页首次进入应触发至少 1 次逻辑刷新")
        XCTAssertGreaterThanOrEqual(snapshot.rpcSentCount, 1, "冷页首次进入应在真实发送点产生至少 1 次实发 RPC")
        for sample in snapshots {
            XCTAssertEqual(sample.gitSummaryBatchCount, 0, "D5：进入工作区不应批量探测 Git 摘要")
            XCTAssertEqual(sample.gitSummaryFetchedCount, 0, "Git 摘要只在用户主动检查时读取")
        }
        XCTAssertEqual(snapshot.activeIntervalCount, 0, "静置后所有并发 signpost interval 必须成对结束（active=\(snapshot.activeKindsDescription)）")
    }

    // MARK: - 2. 单页滑动：冷页 vs 热页（单运行时 + 「全部」模式，XCTest 每方法仅允许记录一组 metrics）

    func testSingleSwipeSingleRuntimeCold() throws {
        let singleCold = try runSingleSwipeScenario(
            mode: "single",
            pageState: "cold",
            pageDelayMs: 35,
            label: "single_runtime_cold",
            warmUpFirstPage: false,
            resetColdEachIteration: true,
            scenarioDescription: "单运行时冷页单滑"
        )
        XCTAssertGreaterThanOrEqual(singleCold.rpcSentSingleCount, 1, "单运行时冷页单滑应产生真实发送点 RPC")
    }

    func testSingleSwipeSingleRuntimeWarm() throws {
        _ = try runSingleSwipeScenario(
            mode: "single",
            pageState: "warm",
            pageDelayMs: 25,
            label: "single_runtime_warm",
            warmUpFirstPage: true,
            resetColdEachIteration: false,
            scenarioDescription: "单运行时热页单滑"
        )
    }

    func testSingleSwipeAllModeCold() throws {
        // 覆盖多运行时并发与 -32080 重试上下文。
        let allCold = try runSingleSwipeScenario(
            mode: "all",
            pageState: "cold",
            pageDelayMs: 35,
            extraArguments: ["--debug-perf-rate-limit-once"],
            label: "all_mode_cold",
            warmUpFirstPage: false,
            resetColdEachIteration: true,
            scenarioDescription: "「全部」模式冷页单滑"
        )
        XCTAssertGreaterThanOrEqual(allCold.logicalRefreshAllCount, 1, "「全部」模式冷页应触发 merged 逻辑刷新")
        XCTAssertGreaterThanOrEqual(allCold.rpcSentAllCount, 2, "「全部」模式冷页应覆盖多个运行时的真实发送点 RPC")
    }

    func testSingleSwipeAllModeWarm() throws {
        _ = try runSingleSwipeScenario(
            mode: "all",
            pageState: "warm",
            pageDelayMs: 25,
            label: "all_mode_warm",
            warmUpFirstPage: true,
            resetColdEachIteration: false,
            scenarioDescription: "「全部」模式热页单滑"
        )
    }

    private func runSingleSwipeScenario(
        mode: String,
        pageState: String,
        pageDelayMs: Int,
        extraArguments: [String] = [],
        label: String,
        warmUpFirstPage: Bool,
        resetColdEachIteration: Bool,
        scenarioDescription: String
    ) throws -> PerfSnapshot {
        launchFixture(
            mode: mode,
            pageState: pageState,
            pageDelayMs: pageDelayMs,
            extraArguments: extraArguments
        )
        try resetToFirstWorkspace()
        if warmUpFirstPage {
            // 先预热访问第 0、1 页并等待静置，再复位回第 0 页计时。
            try swipePagerLeftExpectingSelection(targetIndex: 1)
            waitForSessionRowsSettled(timeout: 6)
            try resetToFirstWorkspace()
        }
        let snapshot = try measureSingleSwipe(
            label: label,
            resetColdEachIteration: resetColdEachIteration
        )
        XCTAssertEqual(
            snapshot.pageActionByKind?["single_swipe"],
            1,
            "\(scenarioDescription)应记录 action=single_swipe 的 workspace_page_action"
        )
        XCTAssertEqual(
            snapshot.intervalDurationsByKind?["workspace_page_action"]?.count,
            1,
            "\(scenarioDescription) snapshot 应包含 workspace_page_action 耗时统计"
        )
        XCTAssertGreaterThanOrEqual(
            snapshot.intervalDurationsByKind?["workspace_pager_drag"]?.count ?? 0,
            1,
            "\(scenarioDescription) snapshot 应包含 workspace_pager_drag 耗时统计"
        )
        XCTAssertGreaterThanOrEqual(
            snapshot.intervalDurationsByKind?["workspace_detail_projection"]?.count ?? 0,
            1,
            "\(scenarioDescription) snapshot 应包含 workspace_detail_projection 耗时统计"
        )
        XCTAssertEqual(
            snapshot.activeIntervalCount,
            0,
            "\(scenarioDescription)后 interval 必须成对结束（active=\(snapshot.activeKindsDescription)）"
        )
        return snapshot
    }

    // MARK: - 3. 连续滑动：单运行时静息 / 单运行时后台连续事件流 / 「全部」模式静息（均走同口径 XCTest 计时）

    func testContinuousSwipeSingleRuntimeQuiet() throws {
        let targetCrossedPages = 5
        launchFixture(mode: "single", pageState: "cold", pageDelayMs: 120)
        try resetToFirstWorkspace()
        let snapshot = try measureContinuousSwipe(
            label: "continuous_swipe_single_quiet",
            expectedCrossed: targetCrossedPages
        )
        XCTAssertEqual(snapshot.pageActionByKind?["continuous_swipe"], 1, "连滑应记录 action=continuous_swipe 的 workspace_page_action")
        XCTAssertGreaterThanOrEqual(snapshot.selectionCommitCount, targetCrossedPages, "应观测到每次实际切页提交")
        XCTAssertEqual(snapshot.backgroundStreamEventsEmitted, 0, "静息对照组不应注入后台流式事件")
        XCTAssertEqual(snapshot.activeIntervalCount, 0, "静息连滑静置后 interval 必须成对结束（active=\(snapshot.activeKindsDescription)）")
    }

    func testContinuousSwipeSingleRuntimeBackgroundStreaming() throws {
        let targetCrossedPages = 5
        launchFixture(
            mode: "single",
            pageState: "cold",
            pageDelayMs: 120,
            extraArguments: [
                "--debug-perf-bg-stream",
                "--debug-perf-bg-stream-interval-ms=30",
            ]
        )
        try resetToFirstWorkspace()
        let snapshot = try measureContinuousSwipe(
            label: "continuous_swipe_single_bg_stream",
            expectedCrossed: targetCrossedPages
        )
        XCTAssertEqual(snapshot.pageActionByKind?["continuous_swipe"], 1, "后台流式连滑应记录 action=continuous_swipe")
        XCTAssertGreaterThanOrEqual(snapshot.selectionCommitCount, targetCrossedPages, "后台流式下仍必须跨过目标页数")
        XCTAssertGreaterThan(snapshot.backgroundStreamEventsEmitted, 0, "离线连续事件流夹具应持续产出后台事件")
        XCTAssertEqual(snapshot.activeIntervalCount, 0, "后台流式连滑静置后 interval 必须成对结束（active=\(snapshot.activeKindsDescription)）")
    }

    func testContinuousSwipeAllModeQuiet() throws {
        let targetCrossedPages = 5
        launchFixture(mode: "all", pageState: "cold", pageDelayMs: 120)
        try resetToFirstWorkspace()
        let snapshot = try measureContinuousSwipe(
            label: "continuous_swipe_all_quiet",
            expectedCrossed: targetCrossedPages
        )
        XCTAssertEqual(snapshot.pageActionByKind?["continuous_swipe"], 1, "「全部」模式连滑应记录 action=continuous_swipe")
        XCTAssertGreaterThanOrEqual(snapshot.selectionCommitCount, targetCrossedPages, "「全部」模式连滑应跨过目标页数")
        XCTAssertGreaterThanOrEqual(snapshot.logicalRefreshAllCount, 1, "「全部」模式连滑应触发 merged 逻辑刷新")
        XCTAssertGreaterThanOrEqual(snapshot.rpcSentAllCount, 2, "「全部」模式连滑应覆盖多个运行时的真实发送点 RPC")
        XCTAssertEqual(snapshot.backgroundStreamEventsEmitted, 0, "静息对照组不应注入后台流式事件")
        XCTAssertEqual(snapshot.activeIntervalCount, 0, "「全部」模式连滑静置后 interval 必须成对结束（active=\(snapshot.activeKindsDescription)）")
    }

    func testSwipeToLastWorkspaceBouncesAndReturns() throws {
        launchFixture(mode: "all", pageState: "warm", pageDelayMs: 120)
        try resetToFirstWorkspace()
        let last = Self.workspaceCount - 1
        let context = makePagerDragContext()

        func assertPage(_ index: Int) {
            XCTAssertTrue(waitUntilSelected(chipIndex: index, timeout: 6))
            let row = descendant(identifier: String(format: "workspace.session.perf-ws-%02d-codex-root-00", index))
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertTrue(row.isHittable, "选中胶囊的会话行必须在当前页面可点击")
        }

        XCTAssertEqual(performSwipeSequence(steps: last, context: context), last)
        assertPage(last)
        dragPagerLeft(using: context)
        assertPage(last)
        context.end.press(forDuration: 0.05, thenDragTo: context.start)
        assertPage(last - 1)
        dragPagerLeft(using: context)
        assertPage(last)
    }

    // MARK: - 4. 静置窗口：Harness 关 vs 开（带 workspace_page_action=idle_hold）

    func testIdleHoldWithHarnessToggle() throws {
        launchFixture(mode: "single", pageState: "warm", pageDelayMs: 10)
        try resetToFirstWorkspace()
        waitForSessionRowsSettled(timeout: 6)

        tapProbe("perf.fixture.resetCounters")
        var offActionEnded = false
        tapProbe("perf.fixture.actionBegin.idleHold")
        defer {
            if !offActionEnded {
                tapProbe("perf.fixture.actionEnd")
            }
        }
        Thread.sleep(forTimeInterval: 0.6)
        endPageActionAndWaitSettled(timeout: 6)
        offActionEnded = true
        let offSnapshot = readSnapshot(attachmentName: "idle_hold_harness_off")
        XCTAssertEqual(offSnapshot.pageActionByKind?["idle_hold"], 1, "Harness 关静置窗口应记录 action=idle_hold")
        XCTAssertEqual(offSnapshot.intervalDurationsByKind?["workspace_page_action"]?.count, 1, "Harness 关静置 snapshot 应包含 workspace_page_action 耗时统计")
        XCTAssertEqual(
            offSnapshot.harnessWakeupEventsCount,
            0,
            "Harness 关闭时静置窗口不应产生 harness_poll_wakeup"
        )
        XCTAssertEqual(offSnapshot.activeIntervalCount, 0, "Harness 关静置后 interval 必须成对结束（active=\(offSnapshot.activeKindsDescription)）")

        tapProbe("perf.fixture.toggleHarness")
        defer { tapProbe("perf.fixture.toggleHarness") }
        tapProbe("perf.fixture.resetCounters")
        var onActionEnded = false
        tapProbe("perf.fixture.actionBegin.idleHold")
        defer {
            if !onActionEnded {
                tapProbe("perf.fixture.actionEnd")
            }
        }
        Thread.sleep(forTimeInterval: 0.6)
        endPageActionAndWaitSettled(timeout: 6)
        onActionEnded = true
        let onSnapshot = readSnapshot(attachmentName: "idle_hold_harness_on")
        XCTAssertEqual(onSnapshot.pageActionByKind?["idle_hold"], 1, "Harness 开静置窗口应记录 action=idle_hold")
        XCTAssertEqual(onSnapshot.intervalDurationsByKind?["workspace_page_action"]?.count, 1, "Harness 开静置 snapshot 应包含 workspace_page_action 耗时统计")
        XCTAssertGreaterThan(
            onSnapshot.harnessWakeupEventsCount,
            0,
            "Harness 开启时静置窗口应记录到 harness_poll_wakeup(stream=events)"
        )
        XCTAssertEqual(onSnapshot.activeIntervalCount, 0, "Harness 开静置后 interval 必须成对结束（active=\(onSnapshot.activeKindsDescription)）")
    }

    // MARK: - 5. 点击胶囊切换（供 D3 / D4 回归守门）

    func testChipTapImmediateSelection() throws {
        launchFixture(mode: "single", pageState: "cold", pageDelayMs: 25)
        try resetToFirstWorkspace()
        tapProbe("perf.fixture.resetCounters")

        let targetChip = chip(index: 3)
        XCTAssertTrue(targetChip.waitForExistence(timeout: 8), "目标工作区胶囊 perf-ws-03 应存在")
        targetChip.tap()
        XCTAssertTrue(waitUntilSelected(chipIndex: 3, timeout: 6), "点击胶囊后应立即切换到 perf-ws-03")
        waitForSessionRowsSettled(timeout: 6)

        let snapshot = readSnapshot(attachmentName: "chip_tap_immediate")
        XCTAssertGreaterThanOrEqual(snapshot.selectionCommitCount, 1, "点胶囊应记录 workspace_selection_commit")
        XCTAssertGreaterThanOrEqual(snapshot.logicalRefreshCount, 1, "点胶囊冷页应立刻发起逻辑刷新")
        XCTAssertGreaterThanOrEqual(snapshot.rpcSentCount, 1, "点胶囊冷页应立刻发出真实 RPC")
        XCTAssertEqual(snapshot.activeIntervalCount, 0, "点胶囊完成后 interval 必须成对结束（active=\(snapshot.activeKindsDescription)）")
    }

    // MARK: - 6. 高频埋点自身开销 A/B 对照（统一关闭 Debug 计数器，采集真实滚动帧与 hitch 指标）

    func testSignpostHighFrequencyOverheadOff() throws {
        try measureHighFrequencyOverhead(
            label: "signpost_high_frequency_off",
            signpostArgument: "--debug-perf-signpost-off",
            swipes: 4
        )
    }

    func testSignpostHighFrequencyOverheadOn() throws {
        try measureHighFrequencyOverhead(
            label: "signpost_high_frequency_on",
            signpostArgument: "--debug-perf-signpost",
            swipes: 4
        )
    }

    private struct FrameSampleSummary: Codable {
        let frameCount: Int
        let expectedFrameMs: Double
        let p50Ms: Double
        let p95Ms: Double
        let maxMs: Double
        let hitchCount: Int
        let hitchTotalMs: Double
        let hitchTimeRatioMsPerSec: Double
        let sampleDurationMs: Double
    }

    private func measureHighFrequencyOverhead(
        label: String,
        signpostArgument: String,
        swipes: Int
    ) throws {
        // 两边统一传入 `--debug-perf-counters-off` 关闭 Debug 内存计数器，使唯一变量为高频 signpost 开关；
        // 并在两侧对称启用 `CADisplayLink` 帧间隔采样器，确保 M5 模拟器也能产出数值型帧耗时与 hitch 指标。
        launchFixture(
            mode: "single",
            pageState: "warm",
            pageDelayMs: 0,
            extraArguments: [signpostArgument, "--debug-perf-counters-off"]
        )
        try resetToFirstWorkspace()

        let options = XCTMeasureOptions()
        options.iterationCount = 2
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        let metrics = makeScrollFrameMetrics(includeMemory: false, extra: [])

        var elapsedSamplesMs: [Double] = []
        var frameSamples: [FrameSampleSummary] = []
        measure(metrics: metrics, options: options) {
            let executionIndex = frameSamples.count
            try? resetToFirstWorkspace()
            let dragContext = makePagerDragContext()
            var frameSamplingStopped = false
            tapProbe("perf.fixture.frameSampleStart")
            defer {
                if !frameSamplingStopped {
                    tapProbe("perf.fixture.frameSampleStop")
                }
            }
            let startedAt = CFAbsoluteTimeGetCurrent()
            startMeasuring()
            let crossed = performSwipeSequence(steps: swipes, context: dragContext)
            stopMeasuring()
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000
            tapProbe("perf.fixture.frameSampleStop")
            frameSamplingStopped = true

            let sample = readFrameSample(attachmentName: "\(label)_exec\(executionIndex)")
            XCTAssertGreaterThan(sample.frameCount, 0, "\(label) CADisplayLink 必须采集到数值型帧样本")
            elapsedSamplesMs.append(elapsedMs)
            frameSamples.append(sample)
            XCTAssertGreaterThanOrEqual(crossed, swipes, "\(label) 必须完成实际切页")
        }

        // XCTest `measure` 首轮热身不计入正式指标；汇总时排除首轮仅统计正式采样（后 `iterationCount` 轮）。
        let formalCount = options.iterationCount
        let formalElapsed = elapsedSamplesMs.count > formalCount
            ? Array(elapsedSamplesMs.suffix(formalCount))
            : elapsedSamplesMs
        let formalFrames = frameSamples.count > formalCount
            ? Array(frameSamples.suffix(formalCount))
            : frameSamples
        let avgMs = formalElapsed.isEmpty
            ? 0
            : formalElapsed.reduce(0, +) / Double(formalElapsed.count)
        let medianFrameCount = medianDouble(formalFrames.map { Double($0.frameCount) })
        let medianExpectedMs = medianDouble(formalFrames.map(\.expectedFrameMs))
        let medianP50Ms = medianDouble(formalFrames.map(\.p50Ms))
        let medianP95Ms = medianDouble(formalFrames.map(\.p95Ms))
        let medianMaxMs = medianDouble(formalFrames.map(\.maxMs))
        let medianHitchCount = medianDouble(formalFrames.map { Double($0.hitchCount) })
        let medianHitchTotalMs = medianDouble(formalFrames.map(\.hitchTotalMs))
        let medianHTR = medianDouble(formalFrames.map(\.hitchTimeRatioMsPerSec))

        let hitchAvailable: Int
        if #available(iOS 26.0, *) {
            hitchAvailable = 1
        } else {
            hitchAvailable = 0
        }
        let summary = String(
            format: "label=%@ flag=%@ counters=off swipes=%d total_execs=%d formal_samples=%d avg_elapsed_ms=%.1f frame_count_med=%.1f expected_frame_ms_med=%.2f frame_p50_ms_med=%.2f frame_p95_ms_med=%.2f frame_max_ms_med=%.2f hitch_count_med=%.1f hitch_total_ms_med=%.2f htr_ms_per_s_med=%.2f hitch_metric=%d scroll_signpost_metric=1",
            label,
            signpostArgument,
            swipes,
            frameSamples.count,
            formalFrames.count,
            avgMs,
            medianFrameCount,
            medianExpectedMs,
            medianP50Ms,
            medianP95Ms,
            medianMaxMs,
            medianHitchCount,
            medianHitchTotalMs,
            medianHTR,
            hitchAvailable
        )
        let attachment = XCTAttachment(string: summary)
        attachment.name = "\(label)_summary"
        attachment.lifetime = .keepAlways
        add(attachment)

        if let encoded = try? JSONEncoder().encode(formalFrames),
           let jsonText = String(data: encoded, encoding: .utf8) {
            let jsonAttachment = XCTAttachment(string: jsonText)
            jsonAttachment.name = "perf_frame_metrics_\(label)_formal.json"
            jsonAttachment.lifetime = .keepAlways
            add(jsonAttachment)
        }
    }

    private func medianDouble(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        }
        return (sorted[mid - 1] + sorted[mid]) / 2.0
    }

    private func makeScrollFrameMetrics(includeMemory: Bool, extra: [XCTMetric]) -> [XCTMetric] {
        var metrics: [XCTMetric] = [
            XCTClockMetric(),
            XCTOSSignpostMetric.scrollingAndDecelerationMetric,
        ]
        if #available(iOS 26.0, *) {
            metrics.append(XCTHitchMetric(application: app))
        }
        if includeMemory {
            metrics.append(XCTMemoryMetric(application: app))
        }
        metrics.append(contentsOf: extra)
        return metrics
    }

    func testDeepSeekOnlyWorkspaceCanFilterAndCreateWithoutOpeningNewSessionForm() {
        launchFixture(
            mode: "single", pageState: "cold", pageDelayMs: 0,
            extraArguments: ["--debug-perf-deepseek-only"]
        )
        let create = descendant(identifier: "workspace.sessions.newSession")
        let ready = NSPredicate { candidate, _ in
            guard let button = candidate as? XCUIElement else { return false }
            return button.exists && button.isEnabled && (button.value as? String)?.contains("DeepSeek") == true
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: create)], timeout: 10), .completed)

        let runtime = descendant(identifier: "workspace.sessions.runtime.deepseek")
        if !runtime.exists {
            descendant(identifier: "workspace.sessions.runtimePicker").tap()
        }
        XCTAssertTrue(runtime.waitForExistence(timeout: 10))
        runtime.tap()
        create.tap()
        XCTAssertTrue(descendant(identifier: "composer.textInput").waitForExistence(timeout: 10))
    }

    func testDeepSeekOnlyNewSessionFormCanCreateWithoutOpeningWorkspace() {
        app = XCUIApplication()
        app.launchArguments = [
            "--debug-seed-perf-workspace-ui", "--debug-seed-store-ui", "--debug-perf-deepseek-only", "--debug-open-sessions",
            "-workspace.enabledRuntimes", "codex,claude,agy,deepseek",
            "-workspace.preferredRuntime", "codex",
            "-app.language", "en",
        ]
        app.launch()
        let openForm = descendant(identifier: "sessions.newSession")
        XCTAssertTrue(openForm.waitForExistence(timeout: 10))
        openForm.tap()
        let runtime = descendant(identifier: "newSession.runtime")
        XCTAssertTrue(runtime.waitForExistence(timeout: 10))
        XCTAssertTrue(runtime.label.contains("DeepSeek"))
        XCTAssertFalse(descendant(identifier: "newSession.runtimeUnavailable").exists)
        let create = descendant(identifier: "newSession.create")
        XCTAssertTrue(create.isEnabled)
        create.tap()
        XCTAssertTrue(create.waitForNonExistence(timeout: 10))
        XCTAssertTrue(descendant(identifier: "composer.textInput").waitForExistence(timeout: 10))
    }

    func testRunningSessionRemainsVisibleAfterChangingFilterAndSwipingBack() throws {
        launchFixture(
            mode: "all", pageState: "cold", pageDelayMs: 35,
            extraArguments: ["--debug-perf-late-running-session"]
        )
        try resetToFirstWorkspace()
        let codex = descendant(identifier: "workspace.session.perf-ws-00-codex-root-00")
        let claude = descendant(identifier: "workspace.session.perf-ws-00-claude-root-00")
        let late = descendant(identifier: "workspace.session.perf-ws-00-codex-s-10")
        func capture(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        func choose(_ runtime: String) {
            let option = descendant(identifier: "workspace.sessions.runtime.\(runtime)")
            if !option.exists {
                descendant(identifier: "workspace.sessions.runtimePicker").tap()
            }
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.tap()
        }
        func roundTrip() throws {
            try swipePagerLeftExpectingSelection(targetIndex: 1)
            let neighbor = descendant(identifier: "workspace.session.perf-ws-01-codex-root-00")
            XCTAssertTrue(neighbor.waitForExistence(timeout: 6))
            let context = makePagerDragContext()
            context.end.press(forDuration: 0.05, thenDragTo: context.start)
            XCTAssertTrue(waitUntilSelected(chipIndex: 0, timeout: 6))
        }
        XCTAssertTrue(codex.waitForExistence(timeout: 10))
        XCTAssertTrue(claude.waitForExistence(timeout: 10))
        XCTAssertFalse(late.exists)
        capture("initial-mixed")
        try roundTrip()
        XCTAssertFalse(late.exists, "工作区往返和重复刷新不应提前创建会话")
        tapProbe("perf.fixture.startLateSession")
        choose("codex")
        XCTAssertTrue(late.waitForExistence(timeout: 8))
        XCTAssertTrue(claude.waitForNonExistence(timeout: 5))
        XCTAssertTrue(late.isHittable)
        capture("single-codex")
        choose("all")
        XCTAssertTrue(claude.waitForExistence(timeout: 8))
        XCTAssertTrue(late.isHittable)
        try roundTrip()
        XCTAssertTrue(claude.waitForExistence(timeout: 8))
        XCTAssertTrue(late.isHittable)
        XCTAssertLessThan(late.frame.minY, claude.frame.minY)
        capture("mixed-after-return")
    }

    func testWideWorkspaceSwitchDuringStreaming() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        launchFixture(
            mode: "all", pageState: "warm", pageDelayMs: 35,
            extraArguments: ["--debug-perf-bg-stream"], wideLayout: true
        )
        let all = descendant(identifier: "sidebar.sessions")
        let stream = descendant(identifier: "sessions.row.perf-bg-stream-session")
        XCTAssertTrue(stream.waitForExistence(timeout: 10))
        let initial = readSnapshot(attachmentName: "wide_before_switching")
        var previous = stream
        for id in ["perf-ws-01", "perf-ws-02", "perf-ws-01"] {
            let workspace = descendant(identifier: "sidebar.workspace.\(id)")
            XCTAssertTrue(workspace.waitForExistence(timeout: 5))
            workspace.tap()
            let row = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "sessions.row.\(id)-"))
                .firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            XCTAssertTrue(previous.waitForNonExistence(timeout: 5))
            XCTAssertTrue(workspace.isSelected)
            previous = row
        }
        all.tap()
        XCTAssertTrue(stream.waitForExistence(timeout: 10))
        XCTAssertTrue(all.isSelected)
        let returned = readSnapshot(attachmentName: "wide_after_switching")
        XCTAssertGreaterThan(returned.backgroundStreamEventsEmitted, initial.backgroundStreamEventsEmitted,
                             "切换工作区期间后台事件流必须继续推进")
    }

    // MARK: - 辅助方法

    private func launchFixture(
        mode: String,
        pageState: String,
        pageDelayMs: Int,
        extraArguments: [String] = [],
        wideLayout: Bool = false
    ) {
        app = XCUIApplication()
        app.launchArguments = [
            "--debug-seed-perf-workspace-ui",
            "--debug-seed-store-ui",
            "--debug-open-workspaces",
            "--debug-perf-page-state=\(pageState)",
            "--debug-perf-page-delay-ms=\(pageDelayMs)",
            "-workspace.defaultShowAllRuntimes", mode == "all" ? "1" : "0",
            "-workspace.enabledRuntimes", "codex,claude,deepseek",
            "-workspace.preferredRuntime", "codex",
            "-app.language", "zh-Hans",
        ] + extraArguments
        if !wideLayout {
            app.launchArguments.append("--debug-perf-narrow-workspace")
        }
        let readyIdentifier = wideLayout ? "sidebar.sessions" : "workspace.browser"
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 25), "离线性能夹具应成功启动到前台")
        let browser = descendant(identifier: readyIdentifier)
        XCTAssertTrue(browser.waitForExistence(timeout: 15), "工作区入口未出现：\(readyIdentifier)")
    }

    private func measureSingleSwipe(
        label: String,
        resetColdEachIteration: Bool
    ) throws -> PerfSnapshot {
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        let metrics = makeScrollFrameMetrics(
            includeMemory: false,
            extra: makeCoreSignpostMetrics()
        )

        var snapshots: [PerfSnapshot] = []
        measure(metrics: metrics, options: options) {
            let execIndex = snapshots.count
            // 复位、计数器清零、坐标预计算与探针开启全部放在计时窗口之外。
            if resetColdEachIteration {
                tapProbe("perf.fixture.resetCold")
                _ = chip(index: 0).waitForExistence(timeout: 10)
            }
            try? resetToFirstWorkspace()
            waitForSessionRowsSettled(timeout: 6)
            tapProbe("perf.fixture.resetCounters")
            let dragContext = makePagerDragContext()
            var actionEnded = false
            tapProbe("perf.fixture.actionBegin.singleSwipe")
            defer {
                if !actionEnded {
                    tapProbe("perf.fixture.actionEnd")
                }
            }

            // `XCTClockMetric` / 帧指标窗口仅包住单次横滑手势本身。
            startMeasuring()
            dragPagerLeft(using: dragContext)
            stopMeasuring()

            XCTAssertTrue(
                waitUntilSelected(chipIndex: 1, timeout: 6),
                "\(label) 横滑后选中胶囊应切到 index 1（\(dragContext.summary)，当前选中: \(selectedChipIndices())）"
            )
            // 先等除 `workspace_page_action` 外的拖拽/刷新 interval 落定，保持 `page_action` 包住完整动作；
            // 结束 `page_action` 后再确认全部 interval 归零。
            waitForSessionRowsSettled(timeout: 8, ignoringPageAction: true)
            endPageActionAndWaitSettled(timeout: 6)
            actionEnded = true
            snapshots.append(readSnapshot(attachmentName: "\(label)_exec\(execIndex)"))
        }
        attachFormalSignpostDurationSummary(
            label: label,
            snapshots: snapshots,
            formalIterationCount: options.iterationCount
        )
        return try XCTUnwrap(snapshots.last)
    }

    private func measureContinuousSwipe(
        label: String,
        expectedCrossed: Int
    ) throws -> PerfSnapshot {
        let options = XCTMeasureOptions()
        options.iterationCount = 2
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        let metrics = makeScrollFrameMetrics(
            includeMemory: true,
            extra: makeCoreSignpostMetrics()
        )

        var snapshots: [PerfSnapshot] = []
        measure(metrics: metrics, options: options) {
            let execIndex = snapshots.count
            snapshots.append(self.executeContinuousSwipePass(
                label: label,
                attachmentName: "\(label)_exec\(execIndex)",
                expectedCrossed: expectedCrossed
            ))
        }
        attachFormalSignpostDurationSummary(
            label: label,
            snapshots: snapshots,
            formalIterationCount: options.iterationCount
        )
        let latest = try XCTUnwrap(snapshots.last)
        XCTAssertEqual(latest.intervalDurationsByKind?["workspace_page_action"]?.count, 1, "\(label) snapshot 应包含 workspace_page_action 耗时统计")
        XCTAssertGreaterThanOrEqual(latest.intervalDurationsByKind?["workspace_pager_drag"]?.count ?? 0, 1, "\(label) snapshot 应包含 workspace_pager_drag 耗时统计")
        XCTAssertGreaterThanOrEqual(latest.intervalDurationsByKind?["workspace_detail_projection"]?.count ?? 0, 1, "\(label) snapshot 应包含 workspace_detail_projection 耗时统计")
        XCTAssertGreaterThanOrEqual(latest.intervalDurationsByKind?["workspace_session_refresh_logical"]?.count ?? 0, 1, "\(label) snapshot 应包含 workspace_session_refresh_logical 耗时统计")
        return latest
    }

    private func makeCoreSignpostMetrics() -> [XCTMetric] {
        [
            XCTOSSignpostMetric(
                subsystem: Self.subsystem,
                category: Self.category,
                name: "workspace_pager_drag"
            ),
            XCTOSSignpostMetric(
                subsystem: Self.subsystem,
                category: Self.category,
                name: "workspace_detail_projection"
            ),
            XCTOSSignpostMetric(
                subsystem: Self.subsystem,
                category: Self.category,
                name: "workspace_session_refresh_logical"
            ),
        ]
    }

    private struct FormalSignpostDurationSummary: Encodable {
        let label: String
        let totalExecutions: Int
        let warmupExecutionsDropped: Int
        let formalIterationCount: Int
        let formalExecIndices: [Int]
        let perExecutionDurations: [[String: PerfSnapshot.IntervalDurationStats]]
        let medianIntervalDurationsByKind: [String: PerfSnapshot.IntervalDurationStats]
    }

    /// 排除 XCTest 首轮热身（`exec0`），将正式采样轮（后 `formalIterationCount` 轮）的 interval 耗时统计
    /// 写入独立 JSON 附件 `perf_signpost_summary_<label>_formal.json`，便于直接从 `.xcresult` 回填 E1–E3。
    private func attachFormalSignpostDurationSummary(
        label: String,
        snapshots: [PerfSnapshot],
        formalIterationCount: Int
    ) {
        let dropCount = max(0, snapshots.count - formalIterationCount)
        let formalSlice = Array(snapshots.dropFirst(dropCount))
        let formalIndices = Array(dropCount..<snapshots.count)
        let perExec = formalSlice.map { $0.intervalDurationsByKind ?? [:] }

        var allKinds = Set<String>()
        for dict in perExec {
            allKinds.formUnion(dict.keys)
        }
        var medianByKind: [String: PerfSnapshot.IntervalDurationStats] = [:]
        for kind in allKinds.sorted() {
            let entries = perExec.compactMap { $0[kind] }
            guard !entries.isEmpty else { continue }
            let medCount = Int(medianDouble(entries.map { Double($0.count) }).rounded())
            let medP50 = (medianDouble(entries.map(\.p50Ms)) * 100.0).rounded() / 100.0
            let medP95 = (medianDouble(entries.map(\.p95Ms)) * 100.0).rounded() / 100.0
            let medMax = (medianDouble(entries.map(\.maxMs)) * 100.0).rounded() / 100.0
            medianByKind[kind] = PerfSnapshot.IntervalDurationStats(
                count: medCount,
                p50Ms: medP50,
                p95Ms: medP95,
                maxMs: medMax
            )
        }

        let payload = FormalSignpostDurationSummary(
            label: label,
            totalExecutions: snapshots.count,
            warmupExecutionsDropped: dropCount,
            formalIterationCount: formalSlice.count,
            formalExecIndices: formalIndices,
            perExecutionDurations: perExec,
            medianIntervalDurationsByKind: medianByKind
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(payload),
           let jsonText = String(data: data, encoding: .utf8) {
            let attachment = XCTAttachment(string: jsonText)
            attachment.name = "perf_signpost_summary_\(label)_formal.json"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func executeContinuousSwipePass(
        label: String,
        attachmentName: String,
        expectedCrossed: Int
    ) -> PerfSnapshot {
        tapProbe("perf.fixture.resetCold")
        _ = chip(index: 0).waitForExistence(timeout: 10)
        try? resetToFirstWorkspace()
        waitForSessionRowsSettled(timeout: 6)
        tapProbe("perf.fixture.resetCounters")
        let dragContext = makePagerDragContext()
        var actionEnded = false
        tapProbe("perf.fixture.actionBegin.continuousSwipe")
        defer {
            if !actionEnded {
                tapProbe("perf.fixture.actionEnd")
            }
        }

        startMeasuring()
        let crossed = performSwipeSequence(steps: expectedCrossed, context: dragContext)
        stopMeasuring()

        XCTAssertGreaterThanOrEqual(
            crossed,
            expectedCrossed,
            "\(label) 实际跨页数 (\(crossed)) 低于预期 (\(expectedCrossed))，手势可能被吞掉"
        )
        waitForSessionRowsSettled(timeout: 10, ignoringPageAction: true)
        endPageActionAndWaitSettled(timeout: 6)
        actionEnded = true
        return readSnapshot(attachmentName: attachmentName)
    }

    private func resetToFirstWorkspace() throws {
        let first = chip(index: 0)
        XCTAssertTrue(first.waitForExistence(timeout: 10), "第 0 个工作区胶囊 perf-ws-00 应可访问")
        if !first.isSelected {
            first.tap()
            XCTAssertTrue(waitUntilSelected(chipIndex: 0, timeout: 8), "每轮开始前必须成功复位到 perf-ws-00")
        }
        // 等待分页滚动动画稳定回 `.idle`。
        Thread.sleep(forTimeInterval: 0.35)
    }

    private func swipePagerLeftExpectingSelection(targetIndex: Int) throws {
        let context = makePagerDragContext()
        dragPagerLeft(using: context)
        XCTAssertTrue(
            waitUntilSelected(chipIndex: targetIndex, timeout: 6),
            "横滑后选中胶囊应切到 index \(targetIndex)（\(context.summary)，当前选中: \(selectedChipIndices())）"
        )
    }

    private func performSwipeSequence(steps: Int, context: PagerDragContext? = nil) -> Int {
        let cappedSteps = min(steps, Self.workspaceCount - 1)
        let resolvedContext = context ?? makePagerDragContext()
        var crossed = 0
        for nextIndex in 1...cappedSteps {
            dragPagerLeft(using: resolvedContext)
            if waitUntilSelected(chipIndex: nextIndex, timeout: 6) {
                crossed += 1
                // 留出极短落定窗口，避免下一次拖拽与分页回弹收尾冲突。
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            } else {
                break
            }
        }
        return crossed
    }

    private struct PagerDragContext {
        let start: XCUICoordinate
        let end: XCUICoordinate
        let summary: String
    }

    /// 定位正文横向分页 `ScrollView` 的可见区域并预计算右→左拖拽坐标（跨度为可见页宽的 73%，超过 50% 分页阈值）。
    ///
    /// 依据：
    /// - `workspace.browser` 挂在 `VStack`（无 `.accessibilityElement(children: .contain)`）上，
    ///   `descendant(identifier: "workspace.browser").firstMatch` 会先命中顶部约 44pt 高的 `workspaceStrip` 胶囊条；
    /// - 这里优先匹配 DEBUG 夹具专用 `workspace.pager`，回退匹配 `workspace.browser` 中高度 > 200pt、
    ///   可见面积最大的 `ScrollView`，并显式排除顶部胶囊条与左侧展开侧栏；
    /// - 沿用同目录 `MimiRemotePhysicalSmokeUITests` / `ConversationImageRecoveryUITests` 验证过的
    ///   `window.coordinate(withNormalizedOffset:)` + `press(forDuration: 0.05, thenDragTo:)` 写法。
    private func makePagerDragContext() -> PagerDragContext {
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 8), "应用主窗口应存在")
        let winFrame = window.frame
        let winWidth = max(winFrame.width, 1)
        let winHeight = max(winFrame.height, 1)

        let rect = resolveVisiblePagerRect(in: winFrame)
        let startX = rect.minX + rect.width * 0.85
        let endX = rect.minX + rect.width * 0.12
        let dragY = min(max(rect.midY, rect.minY + 60), winFrame.maxY - 120)

        let start = window.coordinate(
            withNormalizedOffset: CGVector(
                dx: (startX - winFrame.minX) / winWidth,
                dy: (dragY - winFrame.minY) / winHeight
            )
        )
        let end = window.coordinate(
            withNormalizedOffset: CGVector(
                dx: (endX - winFrame.minX) / winWidth,
                dy: (dragY - winFrame.minY) / winHeight
            )
        )
        let summary = String(
            format: "win=%.0fx%.0f rect=(%.0f,%.0f,%.0f,%.0f) drag=(%.0f->%.0f, y=%.0f)",
            Double(winFrame.width), Double(winFrame.height),
            Double(rect.minX), Double(rect.minY), Double(rect.width), Double(rect.height),
            Double(startX), Double(endX), Double(dragY)
        )
        return PagerDragContext(start: start, end: end, summary: summary)
    }

    private func dragPagerLeft(using context: PagerDragContext) {
        context.start.press(forDuration: 0.05, thenDragTo: context.end)
    }

    private func resolveVisiblePagerRect(in winFrame: CGRect) -> CGRect {
        let stripBottomY = currentWorkspaceStripBottomY(in: winFrame)
        let sidebarMaxX = currentOpenSidebarMaxX(in: winFrame)

        let bestScrollRect = largestVisibleScrollViewRect(identifier: "workspace.pager", in: winFrame)
            ?? largestVisibleScrollViewRect(identifier: "workspace.browser", in: winFrame)
            ?? winFrame

        let minX = max(bestScrollRect.minX, sidebarMaxX > 0 ? sidebarMaxX + 24 : bestScrollRect.minX)
        let maxX = min(bestScrollRect.maxX, winFrame.maxX)
        let minY = max(bestScrollRect.minY, stripBottomY > 0 ? stripBottomY + 24 : bestScrollRect.minY)
        let maxY = min(bestScrollRect.maxY, winFrame.maxY)

        if maxX - minX > 200, maxY - minY > 120 {
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
        return bestScrollRect
    }

    private func largestVisibleScrollViewRect(identifier: String, in winFrame: CGRect) -> CGRect? {
        let query = app.scrollViews.matching(identifier: identifier)
        let count = query.count
        var best: CGRect?
        var bestArea: CGFloat = 0
        for index in 0..<count {
            let candidate = query.element(boundBy: index)
            guard candidate.exists else { continue }
            let clipped = candidate.frame.intersection(winFrame)
            guard !clipped.isNull, !clipped.isEmpty, clipped.width > 200, clipped.height > 200 else {
                continue
            }
            let area = clipped.width * clipped.height
            if area > bestArea {
                bestArea = area
                best = clipped
            }
        }
        return best
    }

    private func currentWorkspaceStripBottomY(in winFrame: CGRect) -> CGFloat {
        for index in 0..<Self.workspaceCount {
            let chipElement = chip(index: index)
            guard chipElement.exists else { continue }
            let frame = chipElement.frame
            if !frame.isEmpty, frame.height > 0, frame.maxY > 0, frame.maxY < winFrame.midY {
                return frame.maxY
            }
        }
        return 0
    }

    private func currentOpenSidebarMaxX(in winFrame: CGRect) -> CGFloat {
        let predicate = NSPredicate(format: "label IN %@", ["收起会话列表", "Collapse conversation list"])
        let collapseButton = app.buttons.matching(predicate).firstMatch
        guard collapseButton.exists else { return 0 }
        let frame = collapseButton.frame
        return (!frame.isEmpty && frame.maxX < winFrame.midX) ? frame.maxX : 0
    }

    private func selectedChipIndices() -> [Int] {
        (0..<Self.workspaceCount).filter { index in
            let element = chip(index: index)
            return element.exists && element.isSelected
        }
    }

    private func waitUntilSelected(chipIndex: Int, timeout: TimeInterval) -> Bool {
        let target = chip(index: chipIndex)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if target.exists && target.isSelected {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return target.exists && target.isSelected
    }

    private func endPageActionAndWaitSettled(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        var actionEndTaps = 0
        while Date() < deadline {
            if actionEndTaps == 0 {
                tapProbe("perf.fixture.actionEnd")
                actionEndTaps += 1
            } else {
                tapProbe("perf.fixture.refreshSnapshot")
            }
            if let snap = tryReadSnapshot() {
                if snap.activeIntervalCount == 0 {
                    return
                }
                let activePageActions = snap.activeIntervalKinds?["workspace_page_action"] ?? 0
                if activePageActions > 0 && actionEndTaps < 2 {
                    tapProbe("perf.fixture.actionEnd")
                    actionEndTaps += 1
                    if let retrySnap = tryReadSnapshot(), retrySnap.activeIntervalCount == 0 {
                        return
                    }
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }

    private func waitForSessionRowsSettled(timeout: TimeInterval, ignoringPageAction: Bool = false) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            tapProbe("perf.fixture.refreshSnapshot")
            if let snap = tryReadSnapshot() {
                let remaining = ignoringPageAction
                    ? snap.nonPageActionActiveIntervalCount
                    : snap.activeIntervalCount
                if remaining == 0 {
                    return
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }

    private func chip(index: Int) -> XCUIElement {
        let id = String(format: "workspace.card.perf-ws-%02d", index)
        return descendant(identifier: id)
    }

    private func tapProbe(_ identifier: String) {
        let button = app.buttons.matching(identifier: identifier).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 8), "探针按钮 \(identifier) 应存在")
        if button.isHittable {
            button.tap()
        } else {
            button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
    }

    private func tryReadSnapshot() -> PerfSnapshot? {
        let labelElement = app.staticTexts.matching(identifier: "perf.fixture.snapshot").firstMatch
        guard labelElement.exists else { return nil }
        let raw = (labelElement.value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = (raw?.hasPrefix("{") == true ? raw : nil) ?? labelElement.label
        guard let data = candidate.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PerfSnapshot.self, from: data)
    }

    private func readSnapshot(attachmentName: String) -> PerfSnapshot {
        tapProbe("perf.fixture.refreshSnapshot")
        let labelElement = app.staticTexts.matching(identifier: "perf.fixture.snapshot").firstMatch
        XCTAssertTrue(labelElement.waitForExistence(timeout: 8), "探针快照文本应存在")
        let raw = (labelElement.value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let jsonText = (raw?.hasPrefix("{") == true ? raw : nil) ?? labelElement.label
        let attachment = XCTAttachment(string: jsonText)
        attachment.name = "perf_snapshot_\(attachmentName).json"
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let data = jsonText.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(PerfSnapshot.self, from: data) else {
            XCTFail("无法解析性能计数器 JSON 快照（\(attachmentName)）：\(jsonText)")
            fatalError("unreachable")
        }
        return decoded
    }

    private func readFrameSample(attachmentName: String) -> FrameSampleSummary {
        let labelElement = app.staticTexts.matching(identifier: "perf.fixture.frameMetrics").firstMatch
        XCTAssertTrue(labelElement.waitForExistence(timeout: 8), "帧采样探针文本应存在")
        let deadline = Date().addingTimeInterval(2.5)
        var lastJSON = "{}"
        while Date() < deadline {
            let raw = (labelElement.value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = (raw?.hasPrefix("{") == true ? raw : nil) ?? labelElement.label
            lastJSON = candidate
            if candidate.contains("\"frameCount\""),
               let data = candidate.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(FrameSampleSummary.self, from: data) {
                let attachment = XCTAttachment(string: candidate)
                attachment.name = "perf_frame_sample_\(attachmentName).json"
                attachment.lifetime = .keepAlways
                add(attachment)
                return decoded
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTFail("无法解析 CADisplayLink 帧采样 JSON（\(attachmentName)）：\(lastJSON)")
        fatalError("unreachable")
    }

    private func descendant(identifier: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@", identifier))
            .firstMatch
    }
}
