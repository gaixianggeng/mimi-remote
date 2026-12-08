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
        let rpcRateLimitedCount: Int
        let rpcTransportCancelledCount: Int
        let rpcErrorCount: Int

        let cancelPageTaskCount: Int
        let cancelPageTaskSingleCount: Int
        let cancelPageTaskAllCount: Int
        let cancelTransportCount: Int
        let cancelTransportSingleCount: Int
        let cancelTransportAllCount: Int

        let harnessWakeupFollowBatchCount: Int
        let harnessWakeupFollowNextCount: Int
        let harnessWakeupEventsCount: Int

        let intervalBeginCount: Int
        let intervalEndCount: Int
        let activeIntervalCount: Int
        let activeIntervalKinds: [String: Int]?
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

    // MARK: - 1. 首次进入（冷页）

    func testFirstEnterWorkspacesCold() throws {
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        let metrics: [XCTMetric] = [
            XCTClockMetric(),
            XCTMemoryMetric(application: XCUIApplication()),
            XCTOSSignpostMetric(
                subsystem: Self.subsystem,
                category: Self.category,
                name: "workspace_session_refresh_logical"
            ),
        ]

        var lastSnapshot: PerfSnapshot?
        measure(metrics: metrics, options: options) {
            launchFixture(mode: "single", pageState: "cold", pageDelayMs: 30)
            let firstChip = chip(index: 0)
            XCTAssertTrue(firstChip.waitForExistence(timeout: 12), "首次冷进入应渲染第 0 个工作区胶囊")
            XCTAssertTrue(waitUntilSelected(chipIndex: 0, timeout: 8), "首次冷进入应默认选中 perf-ws-00")
            waitForSessionRowsSettled(timeout: 8)
            lastSnapshot = readSnapshot(attachmentName: "first_enter_cold")
            app.terminate()
        }

        let snapshot = try XCTUnwrap(lastSnapshot)
        XCTAssertGreaterThanOrEqual(snapshot.logicalRefreshCount, 1, "冷页首次进入应触发至少 1 次逻辑刷新")
        XCTAssertGreaterThanOrEqual(snapshot.rpcSentCount, 1, "冷页首次进入应在真实发送点产生至少 1 次实发 RPC")
        XCTAssertGreaterThanOrEqual(snapshot.gitSummaryBatchCount, 1, "首次进入基线应观测到 Git 摘要批量刷新")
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
            snapshot.activeIntervalCount,
            0,
            "\(scenarioDescription)后 interval 必须成对结束（active=\(snapshot.activeKindsDescription)）"
        )
        return snapshot
    }

    // MARK: - 3. 连续滑动：静息 vs 模拟后台连续事件流

    func testContinuousSwipeQuietVsBackgroundStreaming() throws {
        let targetCrossedPages = 5

        // (a) 静息对照（长延迟分页以确保连滑触发在途取消观测）
        launchFixture(mode: "single", pageState: "cold", pageDelayMs: 120)
        try resetToFirstWorkspace()
        let quietSnapshot = try runContinuousSwipePass(
            label: "continuous_swipe_quiet",
            expectedCrossed: targetCrossedPages,
            measureBlock: true
        )
        XCTAssertGreaterThanOrEqual(quietSnapshot.selectionCommitCount, targetCrossedPages, "应观测到每次实际切页提交")
        XCTAssertEqual(quietSnapshot.backgroundStreamEventsEmitted, 0, "静息对照组不应注入后台流式事件")
        XCTAssertEqual(quietSnapshot.activeIntervalCount, 0, "静息连滑静置后 interval 必须成对结束（active=\(quietSnapshot.activeKindsDescription)）")
        app.terminate()

        // (b) 后台连续事件流对照（不依赖外网 WebSocket）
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
        let streamSnapshot = try runContinuousSwipePass(
            label: "continuous_swipe_bg_stream",
            expectedCrossed: targetCrossedPages,
            measureBlock: false
        )
        XCTAssertGreaterThanOrEqual(streamSnapshot.selectionCommitCount, targetCrossedPages, "后台流式下仍必须跨过目标页数")
        XCTAssertGreaterThan(streamSnapshot.backgroundStreamEventsEmitted, 0, "离线连续事件流夹具应持续产出后台事件")
        XCTAssertEqual(streamSnapshot.activeIntervalCount, 0, "后台流式连滑静置后 interval 必须成对结束（active=\(streamSnapshot.activeKindsDescription)）")
    }

    // MARK: - 4. 静置窗口：Harness 关 vs 开

    func testIdleHoldWithHarnessToggle() throws {
        launchFixture(mode: "single", pageState: "warm", pageDelayMs: 10)
        try resetToFirstWorkspace()
        tapProbe("perf.fixture.resetCounters")
        Thread.sleep(forTimeInterval: 0.6)
        let offSnapshot = readSnapshot(attachmentName: "idle_hold_harness_off")
        XCTAssertEqual(
            offSnapshot.harnessWakeupEventsCount,
            0,
            "Harness 关闭时静置窗口不应产生 harness_poll_wakeup"
        )

        tapProbe("perf.fixture.toggleHarness")
        tapProbe("perf.fixture.resetCounters")
        Thread.sleep(forTimeInterval: 0.6)
        let onSnapshot = readSnapshot(attachmentName: "idle_hold_harness_on")
        XCTAssertGreaterThan(
            onSnapshot.harnessWakeupEventsCount,
            0,
            "Harness 开启时静置窗口应记录到 harness_poll_wakeup(stream=events)"
        )
        tapProbe("perf.fixture.toggleHarness")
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

    // MARK: - 6. 高频埋点自身开销 A/B 对照（PR-1 §3.3 #6 必做）

    func testSignpostHighFrequencyOverheadComparison() throws {
        let swipes = 4

        launchFixture(mode: "single", pageState: "warm", pageDelayMs: 0, extraArguments: ["--debug-perf-signpost-off"])
        try resetToFirstWorkspace()
        let offStart = CFAbsoluteTimeGetCurrent()
        let offCrossed = try performSwipeSequence(steps: swipes)
        let offElapsedMs = (CFAbsoluteTimeGetCurrent() - offStart) * 1000
        XCTAssertGreaterThanOrEqual(offCrossed, swipes, "关闭高频埋点时也必须完成实际切页")
        app.terminate()

        launchFixture(mode: "single", pageState: "warm", pageDelayMs: 0, extraArguments: ["--debug-perf-signpost"])
        try resetToFirstWorkspace()
        let onStart = CFAbsoluteTimeGetCurrent()
        let onCrossed = try performSwipeSequence(steps: swipes)
        let onElapsedMs = (CFAbsoluteTimeGetCurrent() - onStart) * 1000
        XCTAssertGreaterThanOrEqual(onCrossed, swipes, "开启高频埋点时必须完成实际切页")
        let onSnapshot = readSnapshot(attachmentName: "signpost_overhead_on")

        let summary = String(
            format: "signpost_off_ms=%.1f signpost_on_ms=%.1f delta_ms=%.1f geometry_ticks=%d root_body=%d",
            offElapsedMs,
            onElapsedMs,
            onElapsedMs - offElapsedMs,
            onSnapshot.geometryTickCount,
            onSnapshot.rootBodyCount
        )
        let attachment = XCTAttachment(string: summary)
        attachment.name = "signpost_high_frequency_overhead_summary"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - 辅助方法

    private func launchFixture(
        mode: String,
        pageState: String,
        pageDelayMs: Int,
        extraArguments: [String] = []
    ) {
        app = XCUIApplication()
        app.launchArguments = [
            "--debug-seed-perf-workspace-ui",
            "--debug-seed-store-ui",
            "--debug-open-workspaces",
            "--debug-perf-mode=\(mode)",
            "--debug-perf-page-state=\(pageState)",
            "--debug-perf-page-delay-ms=\(pageDelayMs)",
            "-workspace.defaultShowAllRuntimes", mode == "all" ? "1" : "0",
            "-workspace.enabledRuntimes", "codex,claude,deepseek",
            "-workspace.preferredRuntime", "codex",
            "-app.language", "zh-Hans",
        ] + extraArguments
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 25), "离线性能夹具应成功启动到前台")
        let browser = descendant(identifier: "workspace.browser")
        XCTAssertTrue(browser.waitForExistence(timeout: 15), "应直接进入工作区浏览页")
    }

    private func measureSingleSwipe(
        label: String,
        resetColdEachIteration: Bool
    ) throws -> PerfSnapshot {
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        let metrics: [XCTMetric] = [
            XCTClockMetric(),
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
        ]

        var latest: PerfSnapshot?
        measure(metrics: metrics, options: options) {
            if resetColdEachIteration {
                tapProbe("perf.fixture.resetCold")
                _ = chip(index: 0).waitForExistence(timeout: 10)
            }
            try? resetToFirstWorkspace()
            tapProbe("perf.fixture.resetCounters")
            var actionEnded = false
            tapProbe("perf.fixture.actionBegin")
            defer {
                if !actionEnded {
                    tapProbe("perf.fixture.actionEnd")
                }
            }
            do {
                try swipePagerLeftExpectingSelection(targetIndex: 1)
            } catch {
                XCTFail("\(label) 单页横滑未能从 index 0 切到 index 1: \(error)")
            }
            // 先等除 `workspace_page_action` 外的拖拽/刷新 interval 落定，保持 `page_action` 包住完整动作；
            // 结束 `page_action` 后再确认全部 interval 归零。
            waitForSessionRowsSettled(timeout: 8, ignoringPageAction: true)
            endPageActionAndWaitSettled(timeout: 6)
            actionEnded = true
            latest = readSnapshot(attachmentName: label)
        }
        return try XCTUnwrap(latest)
    }

    private func runContinuousSwipePass(
        label: String,
        expectedCrossed: Int,
        measureBlock: Bool
    ) throws -> PerfSnapshot {
        var latest: PerfSnapshot?
        if measureBlock {
            let options = XCTMeasureOptions()
            options.iterationCount = 2
            measure(metrics: [XCTClockMetric(), XCTMemoryMetric(application: app)], options: options) {
                latest = self.executeContinuousSwipePass(label: label, expectedCrossed: expectedCrossed)
            }
        } else {
            latest = executeContinuousSwipePass(label: label, expectedCrossed: expectedCrossed)
        }
        return try XCTUnwrap(latest)
    }

    private func executeContinuousSwipePass(label: String, expectedCrossed: Int) -> PerfSnapshot {
        tapProbe("perf.fixture.resetCold")
        _ = chip(index: 0).waitForExistence(timeout: 10)
        try? resetToFirstWorkspace()
        tapProbe("perf.fixture.resetCounters")
        var actionEnded = false
        tapProbe("perf.fixture.actionBegin")
        defer {
            if !actionEnded {
                tapProbe("perf.fixture.actionEnd")
            }
        }
        let crossed = (try? performSwipeSequence(steps: expectedCrossed)) ?? 0
        XCTAssertGreaterThanOrEqual(
            crossed,
            expectedCrossed,
            "\(label) 实际跨页数 (\(crossed)) 低于预期 (\(expectedCrossed))，手势可能被吞掉"
        )
        waitForSessionRowsSettled(timeout: 10, ignoringPageAction: true)
        endPageActionAndWaitSettled(timeout: 6)
        actionEnded = true
        return readSnapshot(attachmentName: label)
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

    private func performSwipeSequence(steps: Int) throws -> Int {
        let cappedSteps = min(steps, Self.workspaceCount - 1)
        let context = makePagerDragContext()
        var crossed = 0
        for nextIndex in 1...cappedSteps {
            dragPagerLeft(using: context)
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

    private func descendant(identifier: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@", identifier))
            .firstMatch
    }
}
