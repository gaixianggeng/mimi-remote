#if DEBUG
import Foundation
import os
import QuartzCore
import SwiftUI

/// 离线性能夹具启动参数解析（仅 `DEBUG` 生效，不进入 Release 行为）。
/// 注：界面单运行时 / 「全部」浏览模式由 `-workspace.defaultShowAllRuntimes 1|0` 控制。
struct DebugWorkspacePerfLaunchOptions: Equatable, Sendable {
    var pageState: WorkspaceSwipeSignpost.PageState = .cold
    var backgroundStreaming: Bool = false
    var streamIntervalMilliseconds: Int = 35
    var harnessEnabled: Bool = false
    var harnessWakeupIntervalMilliseconds: Int = 10
    /// 为 `first_enter` 用例在夹具初始化时自动开启 `workspace_page_action(action=first_enter)`。
    var autoFirstEnterAction: Bool = false
    var clientConfig = DebugWorkspacePerfClientConfig()

    static func parse(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> DebugWorkspacePerfLaunchOptions {
        var options = DebugWorkspacePerfLaunchOptions()
        let rawPageState = value(named: "--debug-perf-page-state", in: arguments)
            ?? environment["MIMI_DEBUG_PERF_PAGE_STATE"]
        if rawPageState?.lowercased() == "warm" {
            options.pageState = .warm
        }
        options.backgroundStreaming = arguments.contains("--debug-perf-bg-stream")
            || isTruthy(environment["MIMI_DEBUG_PERF_BG_STREAM"])
        if let rawStreamMs = value(named: "--debug-perf-bg-stream-interval-ms", in: arguments)
            ?? environment["MIMI_DEBUG_PERF_BG_STREAM_INTERVAL_MS"],
           let parsed = Int(rawStreamMs), parsed >= 5 {
            options.streamIntervalMilliseconds = parsed
        }
        options.harnessEnabled = arguments.contains("--debug-perf-harness")
            || isTruthy(environment["MIMI_DEBUG_PERF_HARNESS"])
        options.autoFirstEnterAction = arguments.contains("--debug-perf-auto-first-enter-action")
            || isTruthy(environment["MIMI_DEBUG_PERF_AUTO_FIRST_ENTER_ACTION"])
        if let rawHarnessMs = value(named: "--debug-perf-harness-interval-ms", in: arguments)
            ?? environment["MIMI_DEBUG_PERF_HARNESS_INTERVAL_MS"],
           let parsed = Int(rawHarnessMs), parsed >= 5 {
            options.harnessWakeupIntervalMilliseconds = parsed
        }
        options.clientConfig.harnessEnabled = options.harnessEnabled
        if arguments.contains("--debug-perf-late-running-session") {
            options.clientConfig.lateRunningSession = true
            options.clientConfig.sessionsPerWorkspace = 11
        }
        if arguments.contains("--debug-perf-deepseek-only") {
            options.clientConfig.runtimeProvidersOverride = ["deepseek"]
        }
        if let rawDelay = value(named: "--debug-perf-page-delay-ms", in: arguments)
            ?? environment["MIMI_DEBUG_PERF_PAGE_DELAY_MS"],
           let parsed = Int(rawDelay), parsed >= 0 {
            options.clientConfig.pageDelayMilliseconds = parsed
        }
        if let rawPageSize = value(named: "--debug-perf-page-size", in: arguments)
            ?? environment["MIMI_DEBUG_PERF_PAGE_SIZE"],
           let parsed = Int(rawPageSize), parsed >= 1 {
            options.clientConfig.pageSize = parsed
        }
        options.clientConfig.childDensePages = arguments.contains("--debug-perf-child-dense")
            || isTruthy(environment["MIMI_DEBUG_PERF_CHILD_DENSE"])
        options.clientConfig.injectRateLimitOnce = arguments.contains("--debug-perf-rate-limit-once")
            || isTruthy(environment["MIMI_DEBUG_PERF_RATE_LIMIT_ONCE"])
        return options
    }

    private static func value(named name: String, in arguments: [String]) -> String? {
        let prefix = "\(name)="
        if let inline = arguments.first(where: { $0.hasPrefix(prefix) }) {
            let trimmed = String(inline.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let idx = arguments.firstIndex(of: name) else { return nil }
        let nextIdx = arguments.index(after: idx)
        guard arguments.indices.contains(nextIdx), !arguments[nextIdx].hasPrefix("--") else { return nil }
        let trimmed = arguments[nextIdx].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isTruthy(_ raw: String?) -> Bool {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on": return true
        default: return false
        }
    }
}

/// 离线连续事件流驱动器：不依赖外部 WebSocket，持续向 `SessionStore.applyRuntimeEvent`
/// 注入合成 `assistantDelta` 与 `.processItemCompleted`（思考过程），并在开启 Harness
/// 对照时按设定周期发出 `harness_poll_wakeup` 离线基线信号。
@MainActor
final class DebugWorkspacePerfEventStreamDriver {
    private var streamTask: Task<Void, Never>?
    private var harnessTask: Task<Void, Never>?
    private(set) var emittedEventCount = 0
    private(set) var isStreaming = false
    private(set) var isHarnessLoopRunning = false

    func startStreaming(
        into sessionStore: SessionStore,
        sessionID: SessionID = DebugWorkspacePerfClientConfig.backgroundStreamSessionID,
        intervalMilliseconds: Int = 35
    ) {
        stopStreaming()
        isStreaming = true
        let safeInterval = max(5, intervalMilliseconds)
        let hostScope = sessionStore.appStore.activeHostScope
        let lease = HostSessionLease(hostScope: hostScope, sessionID: sessionID)
        streamTask = Task { @MainActor [weak self, weak sessionStore] in
            var tick = 0
            while !Task.isCancelled {
                guard let self, let sessionStore else { break }
                tick += 1
                await self.emitSingleEvent(tick: tick, into: sessionStore, sessionID: sessionID, lease: lease)
                try? await Task.sleep(for: .milliseconds(safeInterval))
            }
        }
    }

    func emitSingleEvent(
        tick: Int,
        into sessionStore: SessionStore,
        sessionID: SessionID = DebugWorkspacePerfClientConfig.backgroundStreamSessionID,
        lease: HostSessionLease? = nil
    ) async {
        let resolvedLease = lease ?? HostSessionLease(
            hostScope: sessionStore.appStore.activeHostScope,
            sessionID: sessionID
        )
        let now = Date()
        let event: AgentEvent
        if tick % 3 == 0 {
            let itemID = "perf-reasoning-\(tick / 3)"
            let message = AgentMessage(
                id: itemID,
                sessionID: sessionID,
                itemID: itemID,
                role: .system,
                kind: .reasoningSummary,
                content: "Synthetic reasoning checkpoint \(tick): comparing workspace pager metrics.",
                activityPayload: ConversationActivityPayload(
                    category: .thinking,
                    displayTitle: L10n.text("harness.thinking_title"),
                    status: "running"
                ),
                revision: ModelRevision(tick),
                sendStatus: .confirmed
            )
            let metadata = AgentEventMetadata(
                seq: EventSequence(tick),
                sessionID: sessionID,
                turnID: "perf-bg-turn-01",
                itemID: itemID,
                messageID: itemID,
                clientMessageID: nil,
                revision: ModelRevision(tick),
                createdAt: now
            )
            event = .processItemCompleted(message, nil, metadata)
        } else {
            let metadata = AgentEventMetadata(
                seq: EventSequence(tick),
                sessionID: sessionID,
                turnID: "perf-bg-turn-01",
                itemID: "perf-bg-msg-01",
                messageID: "perf-bg-msg-01",
                clientMessageID: nil,
                revision: ModelRevision(tick),
                createdAt: now
            )
            let delta = AgentDelta(
                text: "chunk-\(tick) ",
                role: .assistant,
                kind: .message
            )
            event = .assistantDelta(delta, metadata)
        }
        await sessionStore.applyRuntimeEvent(event, lease: resolvedLease, sendsNotification: false)
        emittedEventCount += 1
        WorkspaceSwipeSignpost.recordBackgroundStreamEventEmitted()
    }

    func stopStreaming() {
        streamTask?.cancel()
        streamTask = nil
        isStreaming = false
    }

    func startHarnessWakeupSimulation(intervalMilliseconds: Int = 10) {
        stopHarnessWakeupSimulation()
        isHarnessLoopRunning = true
        let safeInterval = max(5, intervalMilliseconds)
        harnessTask = Task { @MainActor in
            while !Task.isCancelled {
                WorkspaceSwipeSignpost.recordHarnessPollWakeup(stream: .events)
                try? await Task.sleep(for: .milliseconds(safeInterval))
            }
        }
    }

    func stopHarnessWakeupSimulation() {
        harnessTask?.cancel()
        harnessTask = nil
        isHarnessLoopRunning = false
    }

    func stopAll() {
        stopStreaming()
        stopHarnessWakeupSimulation()
    }
}

/// 仅 `#if DEBUG` 的 `CADisplayLink` 帧间隔与 Hitch 采样器：
/// 仅在高频埋点 A/B 对照用例的测量窗口内通过探针显式启停，独立于 `WorkspaceSwipeSignpost` 内存计数器，
/// 使关闭计数器（`--debug-perf-counters-off`）时两侧仍以一致开销产出数值型帧指标。
@MainActor
final class DebugWorkspacePerfFrameSampler {
    struct Summary: Codable, Equatable, Sendable {
        var frameCount: Int = 0
        var expectedFrameMs: Double = 0
        var p50Ms: Double = 0
        var p95Ms: Double = 0
        var maxMs: Double = 0
        /// 帧间隔超过期望帧间隔 1.5 倍的帧数。
        var hitchCount: Int = 0
        /// 超出期望帧间隔部分的累计耗时（ms）。
        var hitchTotalMs: Double = 0
        /// 折算每 1 秒采样时长内的 hitch 耗时（ms/s）。
        var hitchTimeRatioMsPerSec: Double = 0
        var sampleDurationMs: Double = 0

        func encodedJSON() -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(self),
                  let text = String(data: data, encoding: .utf8) else {
                return "{}"
            }
            return text
        }
    }

    private final class DisplayLinkBox: @unchecked Sendable {
        private let link: CADisplayLink

        init(_ link: CADisplayLink) {
            self.link = link
        }

        func invalidate() {
            link.invalidate()
        }
    }

    private final class TargetProxy: NSObject {
        weak var owner: DebugWorkspacePerfFrameSampler?

        init(owner: DebugWorkspacePerfFrameSampler) {
            self.owner = owner
        }

        @objc func onDisplayLink(_ link: CADisplayLink) {
            MainActor.assumeIsolated {
                owner?.handleTick(link)
            }
        }
    }

    private nonisolated static let fallbackExpectedFrameMs: Double = 1000.0 / 60.0
    private nonisolated static let minClampedExpectedMs: Double = 4.0
    private nonisolated static let maxClampedExpectedMs: Double = 34.0
    private nonisolated static let hitchMultiplier: Double = 1.5

    private let cleanupLock = OSAllocatedUnfairLock<DisplayLinkBox?>(initialState: nil)
    private var displayLink: CADisplayLink?
    private var previousTimestamp: CFTimeInterval?
    private var intervalsMs: [Double] = []
    private var expectedIntervalsMs: [Double] = []

    deinit {
        let box = cleanupLock.withLock { current -> DisplayLinkBox? in
            let previous = current
            current = nil
            return previous
        }
        box?.invalidate()
    }

    func start() {
        invalidateLink()
        previousTimestamp = nil
        intervalsMs.removeAll(keepingCapacity: true)
        expectedIntervalsMs.removeAll(keepingCapacity: true)
        let proxy = TargetProxy(owner: self)
        let link = CADisplayLink(target: proxy, selector: #selector(TargetProxy.onDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        let box = DisplayLinkBox(link)
        cleanupLock.withLock { $0 = box }
    }

    @discardableResult
    func stop() -> Summary {
        invalidateLink()
        let summary = Self.summarize(
            intervalsMs: intervalsMs,
            expectedIntervalsMs: expectedIntervalsMs
        )
        previousTimestamp = nil
        return summary
    }

    private func invalidateLink() {
        let link = displayLink
        displayLink = nil
        cleanupLock.withLock { $0 = nil }
        link?.invalidate()
    }

    private func handleTick(_ link: CADisplayLink) {
        let now = link.timestamp
        if let prev = previousTimestamp, now > prev {
            intervalsMs.append((now - prev) * 1000.0)
            let rawExpected = link.targetTimestamp > now
                ? (link.targetTimestamp - now) * 1000.0
                : Self.fallbackExpectedFrameMs
            expectedIntervalsMs.append(Self.clampedExpected(rawExpected))
        }
        previousTimestamp = now
    }

    nonisolated static func summarize(
        intervalsMs: [Double],
        expectedIntervalsMs: [Double]
    ) -> Summary {
        let validIntervals = intervalsMs.filter { $0.isFinite && $0 > 0 }
        guard !validIntervals.isEmpty else {
            return Summary()
        }
        let sorted = validIntervals.sorted()
        let clampedExpectedList = expectedIntervalsMs
            .filter { $0.isFinite && $0 > 0 }
            .map(clampedExpected)
        let sortedExpected = clampedExpectedList.sorted()
        let medianExpected = sortedExpected.isEmpty
            ? fallbackExpectedFrameMs
            : nearestRankPercentile(sortedExpected, percentile: 0.50)

        var hitchCount = 0
        var hitchTotalMs = 0.0
        for (index, interval) in validIntervals.enumerated() {
            let expected = index < clampedExpectedList.count
                ? clampedExpectedList[index]
                : medianExpected
            if interval > expected * hitchMultiplier {
                hitchCount &+= 1
                hitchTotalMs += (interval - expected)
            }
        }
        let durationMs = validIntervals.reduce(0, +)
        let htr = durationMs > 0 ? (hitchTotalMs / (durationMs / 1000.0)) : 0
        return Summary(
            frameCount: validIntervals.count,
            expectedFrameMs: rounded2(medianExpected),
            p50Ms: rounded2(nearestRankPercentile(sorted, percentile: 0.50)),
            p95Ms: rounded2(nearestRankPercentile(sorted, percentile: 0.95)),
            maxMs: rounded2(sorted.last ?? 0),
            hitchCount: hitchCount,
            hitchTotalMs: rounded2(hitchTotalMs),
            hitchTimeRatioMsPerSec: rounded2(htr),
            sampleDurationMs: rounded2(durationMs)
        )
    }

    private nonisolated static func clampedExpected(_ rawMs: Double) -> Double {
        max(minClampedExpectedMs, min(maxClampedExpectedMs, rawMs))
    }

    private nonisolated static func nearestRankPercentile(_ sorted: [Double], percentile: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int(ceil(percentile * Double(sorted.count))) - 1
        let clampedIndex = max(0, min(sorted.count - 1, rank))
        return sorted[clampedIndex]
    }

    private nonisolated static func rounded2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }
}

/// 离线性能夹具宿主：隔离 `SessionStore` 与可控 `DebugWorkspacePerfAPIClient`，支持每轮冷/热复位。
@MainActor
final class DebugWorkspacePerfFixtureHost: ObservableObject {
    let options: DebugWorkspacePerfLaunchOptions
    let apiClient: DebugWorkspacePerfAPIClient
    let sessionStore: SessionStore
    let conversationStore: ConversationStore
    let logStore: LogStore
    let contextStore: SessionContextStore
    let eventDriver = DebugWorkspacePerfEventStreamDriver()
    let frameSampler = DebugWorkspacePerfFrameSampler()

    @Published private(set) var resetGeneration = UUID()
    @Published private(set) var snapshotJSON = "{}"
    @Published private(set) var frameMetricsJSON = "{}"
    @Published private(set) var isBackgroundStreaming = false
    @Published private(set) var isHarnessEnabled = false
    private var activeActionToken: WorkspaceSwipeSignpost.IntervalToken?
    private let actionCleanupLock = OSAllocatedUnfairLock<WorkspaceSwipeSignpost.IntervalToken?>(initialState: nil)

    var hasActivePageAction: Bool {
        activeActionToken != nil
    }

    init(
        appStore: AppStore,
        options: DebugWorkspacePerfLaunchOptions = .parse()
    ) {
        self.options = options
        let client = DebugWorkspacePerfAPIClient(config: options.clientConfig)
        let conversationStore = ConversationStore()
        let logStore = LogStore()
        let contextStore = SessionContextStore()
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: logStore,
            contextStore: contextStore,
            clientFactory: { client },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        self.apiClient = client
        self.sessionStore = sessionStore
        self.conversationStore = conversationStore
        self.logStore = logStore
        self.contextStore = contextStore
        self.isHarnessEnabled = options.harnessEnabled
        applySeed(pageState: options.pageState)
        if ProcessInfo.processInfo.arguments.contains("--debug-perf-compare-library") {
            compareOpenedLibraryProjection()
        }
        if options.backgroundStreaming {
            setBackgroundStreaming(true)
        }
        if options.harnessEnabled {
            setHarnessEnabled(true)
        }
        if options.autoFirstEnterAction {
            beginPageAction(.firstEnter)
        }
        refreshSnapshot()
    }

    /// 在同一台设备、同一进程交错测量旧的逐行查询和批量查询。只输出离线夹具的统计数字。
    private func compareOpenedLibraryProjection() {
        func report(_ text: String) {
            print(text)
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("mimi-library-probe.txt")
            try? Data(text.utf8).write(to: output, options: .atomic)
        }
        report("library-probe started")
        let store = SessionStore(
            appStore: sessionStore.appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { [apiClient] in apiClient },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.recentWorkspaces = apiClient.seededWorkspaces
        var rows = [AgentSession]()
        for workspace in store.recentWorkspaces {
            for runtime in ["codex", "claude"] {
                let page = apiClient.syntheticSessions(for: workspace, runtimeProvider: runtime)
                store.recordWorkspaceDirectorySessionPage(page, in: workspace, runtimeProvider: runtime, replacing: true)
                rows.append(contentsOf: page)
            }
        }
        store.sessions = rows
        store.controlledGlobalSessionIDs = Set(rows.map(\.id))
        var baseline = [Double]()
        var batch = [Double]()
        for round in 0..<13 {
            // 两次计算使用同一目录顺序，分别令外层缓存失效，排除排序和热缓存命中。
            let ordered = round.isMultiple(of: 2) ? apiClient.seededWorkspaces : Array(apiClient.seededWorkspaces.reversed())
            var previous: [AgentSession]?
            for useBatch in [round.isMultiple(of: 2), !round.isMultiple(of: 2)] {
                store.recentWorkspaces = []
                _ = store.openedWorkspaceSessionLibrarySessions
                store.recentWorkspaces = ordered
                _ = store.sessionLibrarySessions
                let start = ProcessInfo.processInfo.systemUptime
                let result = useBatch ? store.openedWorkspaceSessionLibrarySessions : store.cachedOpenedWorkspaceSessionLibrarySessions {
                    store.sessionLibrarySessions.compactMap(store.sessionAlignedToOpenedWorkspace)
                }
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1_000
                guard result.count == rows.count, previous == nil || result == previous else {
                    report("library-probe mismatch")
                    return
                }
                previous = result
                guard round > 0 else { continue }
                if useBatch {
                    batch.append(elapsed)
                } else {
                    baseline.append(elapsed)
                }
            }
        }
        report("library-probe rows=\(rows.count) reference_ms=\(baseline) batch_ms=\(batch)")
    }

    deinit {
        let pending = actionCleanupLock.withLock { token -> WorkspaceSwipeSignpost.IntervalToken? in
            let copy = token
            token = nil
            return copy
        }
        WorkspaceSwipeSignpost.end(pending)
    }

    func applySeed(pageState: WorkspaceSwipeSignpost.PageState) {
        if options.clientConfig.runtimeProvidersOverride == nil {
            sessionStore.availableRuntimeProviders = apiClient.availableRuntimeProviders
        }
        sessionStore.setProjectsIfChanged(apiClient.seededProjects)
        sessionStore.setRecentWorkspacesIfChanged(apiClient.seededWorkspaces)
        sessionStore.sessionListFirstPageCacheByKey.removeAll()
        sessionStore.sessionListFirstPageInFlightByKey.removeAll()
        let streamSession = apiClient.backgroundStreamSession()
        if pageState == .warm {
            var allSessions: [AgentSession] = [streamSession]
            let runtimes = Array(apiClient.availableRuntimeProviders).sorted()
            for workspace in apiClient.seededWorkspaces {
                for runtime in runtimes {
                    allSessions.append(contentsOf: apiClient.syntheticSessions(
                        for: workspace,
                        runtimeProvider: runtime,
                        includeChildDensePrefix: false
                    ))
                }
            }
            sessionStore.sessions = allSessions
        } else {
            sessionStore.sessions = [streamSession]
        }
        sessionStore.selectedProjectID = apiClient.seededProjects.first?.id
        sessionStore.selectedSessionID = streamSession.id
        sessionStore.seedDebugConversationMessages(sessionID: streamSession.id, now: Date())
    }

    func resetCold() {
        endPageActionIfNeeded()
        apiClient.resetState()
        WorkspaceSwipeSignpost.resetCounters()
        applySeed(pageState: .cold)
        resetGeneration = UUID()
        refreshSnapshot()
    }

    func resetCounters() {
        endPageActionIfNeeded()
        WorkspaceSwipeSignpost.resetCounters()
        refreshSnapshot()
    }

    func setBackgroundStreaming(_ enabled: Bool) {
        isBackgroundStreaming = enabled
        if enabled {
            eventDriver.startStreaming(
                into: sessionStore,
                intervalMilliseconds: options.streamIntervalMilliseconds
            )
        } else {
            eventDriver.stopStreaming()
        }
        refreshSnapshot()
    }

    func setHarnessEnabled(_ enabled: Bool) {
        isHarnessEnabled = enabled
        apiClient.updateConfig { $0.harnessEnabled = enabled }
        sessionStore.availableRuntimeProviders = apiClient.availableRuntimeProviders
        if enabled {
            eventDriver.startHarnessWakeupSimulation(
                intervalMilliseconds: options.harnessWakeupIntervalMilliseconds
            )
        } else {
            eventDriver.stopHarnessWakeupSimulation()
        }
        refreshSnapshot()
    }

    func beginPageAction(_ action: WorkspaceSwipeSignpost.ActionKind) {
        endPageActionIfNeeded()
        let token = WorkspaceSwipeSignpost.beginPageAction(
            action: action,
            pageState: options.pageState,
            backgroundStreaming: isBackgroundStreaming,
            harnessEnabled: isHarnessEnabled
        )
        activeActionToken = token
        actionCleanupLock.withLock { $0 = token }
        refreshSnapshot()
    }

    func endPageActionIfNeeded() {
        let token = activeActionToken
        activeActionToken = nil
        actionCleanupLock.withLock { $0 = nil }
        if let token {
            WorkspaceSwipeSignpost.end(token)
        }
        refreshSnapshot()
    }

    func refreshSnapshot() {
        let next = WorkspaceSwipeSignpost.snapshot().encodedJSON()
        if snapshotJSON != next {
            snapshotJSON = next
        }
    }

    func startFrameSampling() {
        frameMetricsJSON = "{}"
        frameSampler.start()
    }

    func stopFrameSampling() {
        frameMetricsJSON = frameSampler.stop().encodedJSON()
    }

    func teardown() {
        frameSampler.stop()
        endPageActionIfNeeded()
        eventDriver.stopAll()
    }
}

/// 挂接真实 `UnifiedWorkbenchShell` 与 `WorkspaceRootView` 的离线性能测试宿主视图。
struct DebugWorkspacePerfFixtureView: View {
    @StateObject private var host: DebugWorkspacePerfFixtureHost
    @State private var showingInspector = false
    @State private var restorationRoute: WorkbenchRestorationRoute

    init(appStore: AppStore) {
        _host = StateObject(wrappedValue: DebugWorkspacePerfFixtureHost(appStore: appStore))
        let opensSessions = ProcessInfo.processInfo.arguments.contains("--debug-open-sessions")
        _restorationRoute = State(initialValue: opensSessions ? .sessions : .workspaces)
    }

    var body: some View {
        VStack(spacing: 0) {
            UnifiedWorkbenchShell(
                showingInspector: $showingInspector,
                restorationRoute: $restorationRoute
            )
            .id(host.resetGeneration)
            .environmentObject(host.sessionStore)
            .environmentObject(host.conversationStore)
            .environmentObject(host.logStore)
            .environmentObject(host.contextStore)
            // 宽 iPad 默认显示侧栏。只有横滑用例请求模拟窄窗口，仍由真实容器宽度决定导航。
            .frame(maxWidth: ProcessInfo.processInfo.arguments.contains("--debug-perf-narrow-workspace") ? 744 : .infinity,
                   maxHeight: .infinity)
            .zIndex(0)

            probeOverlay
                .zIndex(1000)
        }
        .onDisappear {
            host.teardown()
        }
    }

    /// 独立于 `UnifiedWorkbenchShell` 底部的低对比探针条（仅 DEBUG 离线夹具使用），
    /// 避免在 `ZStack` 中与浮动侧栏底部交互式玻璃胶囊（`sidebar.devices` / `sidebar.me`）重叠导致点击被拦截。
    /// 4 类动作各自拥有独立 `actionBegin.*` 按钮，另附 `frameSampleStart/Stop` 仅用于高频对照窗口帧采样。
    private var probeOverlay: some View {
        HStack(spacing: 3) {
            probeButton("perf.fixture.refreshSnapshot") { host.refreshSnapshot() }
            probeButton("perf.fixture.resetCounters") { host.resetCounters() }
            probeButton("perf.fixture.resetCold") { host.resetCold() }
            if host.options.clientConfig.lateRunningSession {
                probeButton("perf.fixture.startLateSession") { host.apiClient.startLateSession() }
            }
            probeButton("perf.fixture.toggleStreaming") { host.setBackgroundStreaming(!host.isBackgroundStreaming) }
            probeButton("perf.fixture.toggleHarness") { host.setHarnessEnabled(!host.isHarnessEnabled) }
            probeButton("perf.fixture.actionBegin.firstEnter") { host.beginPageAction(.firstEnter) }
            probeButton("perf.fixture.actionBegin.singleSwipe") { host.beginPageAction(.singleSwipe) }
            probeButton("perf.fixture.actionBegin.continuousSwipe") { host.beginPageAction(.continuousSwipe) }
            probeButton("perf.fixture.actionBegin.idleHold") { host.beginPageAction(.idleHold) }
            probeButton("perf.fixture.actionEnd") { host.endPageActionIfNeeded() }
            probeButton("perf.fixture.frameSampleStart") { host.startFrameSampling() }
            probeButton("perf.fixture.frameSampleStop") { host.stopFrameSampling() }

            Text("\(host.snapshotJSON)")
                .font(.system(size: 1))
                .opacity(0.02)
                .frame(width: 2, height: 2)
                .allowsHitTesting(false)
                .accessibilityLabel("\(host.snapshotJSON)")
                .accessibilityValue("\(host.snapshotJSON)")
                .accessibilityIdentifier("perf.fixture.snapshot")

            Text("\(host.frameMetricsJSON)")
                .font(.system(size: 1))
                .opacity(0.02)
                .frame(width: 2, height: 2)
                .allowsHitTesting(false)
                .accessibilityLabel("\(host.frameMetricsJSON)")
                .accessibilityValue("\(host.frameMetricsJSON)")
                .accessibilityIdentifier("perf.fixture.frameMetrics")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .center)
        .background(.background)
        .contentShape(Rectangle())
    }

    private func probeButton(_ identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.primary.opacity(0.08))
                .frame(width: 26, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}

/// 仅在 `--debug-seed-perf-workspace-ui` 离线性能夹具路径下为正文分页 `ScrollView` 附加测试标识，
/// 避免 `workspace.browser` 挂在 `VStack` 上时 `.firstMatch` 误命中顶部 `workspaceStrip` 胶囊条。
struct DebugWorkspacePagerIdentifierModifier: ViewModifier {
    private static let isEnabled: Bool = ProcessInfo.processInfo.arguments
        .contains("--debug-seed-perf-workspace-ui")

    @ViewBuilder
    func body(content: Content) -> some View {
        if Self.isEnabled {
            content.accessibilityIdentifier("workspace.pager")
        } else {
            content
        }
    }
}
#endif
