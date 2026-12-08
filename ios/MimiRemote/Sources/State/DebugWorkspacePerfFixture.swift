#if DEBUG
import Foundation
import os
import SwiftUI

/// 离线性能夹具启动参数解析（仅 `DEBUG` 生效，不进入 Release 行为）。
struct DebugWorkspacePerfLaunchOptions: Equatable, Sendable {
    var mode: WorkspaceSwipeSignpost.BrowseMode = .single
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
        // 界面单运行时/「全部」模式由 `-workspace.defaultShowAllRuntimes 1|0` 控制；
        // `--debug-perf-mode` 仅作夹具元数据标签，未显式传入时回退同步当前 UserDefaults 值（不写入持久化偏好）。
        if let rawMode = value(named: "--debug-perf-mode", in: arguments)
            ?? environment["MIMI_DEBUG_PERF_MODE"] {
            options.mode = rawMode.lowercased() == "all" ? .all : .single
        } else if UserDefaults.standard.bool(forKey: WorkspaceSessionBrowseScope.defaultShowAllRuntimesPreferenceKey) {
            options.mode = .all
        }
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

    @Published private(set) var resetGeneration = UUID()
    @Published private(set) var snapshotJSON = "{}"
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

    deinit {
        let pending = actionCleanupLock.withLock { token -> WorkspaceSwipeSignpost.IntervalToken? in
            let copy = token
            token = nil
            return copy
        }
        WorkspaceSwipeSignpost.end(pending)
    }

    func applySeed(pageState: WorkspaceSwipeSignpost.PageState) {
        sessionStore.availableRuntimeProviders = apiClient.availableRuntimeProviders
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

    func teardown() {
        endPageActionIfNeeded()
        eventDriver.stopAll()
    }
}

/// 挂接真实 `UnifiedWorkbenchShell` 与 `WorkspaceRootView` 的离线性能测试宿主视图。
struct DebugWorkspacePerfFixtureView: View {
    @StateObject private var host: DebugWorkspacePerfFixtureHost
    @State private var showingInspector = false
    @State private var restorationRoute: WorkbenchRestorationRoute = .workspaces

    init(appStore: AppStore) {
        _host = StateObject(wrappedValue: DebugWorkspacePerfFixtureHost(appStore: appStore))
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    /// 4 类动作各自拥有独立 `actionBegin.*` 按钮，避免单滑/首次进入/静置误标为 `continuous_swipe`。
    private var probeOverlay: some View {
        HStack(spacing: 4) {
            probeButton("perf.fixture.refreshSnapshot") { host.refreshSnapshot() }
            probeButton("perf.fixture.resetCounters") { host.resetCounters() }
            probeButton("perf.fixture.resetCold") { host.resetCold() }
            probeButton("perf.fixture.toggleStreaming") { host.setBackgroundStreaming(!host.isBackgroundStreaming) }
            probeButton("perf.fixture.toggleHarness") { host.setHarnessEnabled(!host.isHarnessEnabled) }
            probeButton("perf.fixture.actionBegin.firstEnter") { host.beginPageAction(.firstEnter) }
            probeButton("perf.fixture.actionBegin.singleSwipe") { host.beginPageAction(.singleSwipe) }
            probeButton("perf.fixture.actionBegin.continuousSwipe") { host.beginPageAction(.continuousSwipe) }
            probeButton("perf.fixture.actionBegin.idleHold") { host.beginPageAction(.idleHold) }
            probeButton("perf.fixture.actionEnd") { host.endPageActionIfNeeded() }

            Text("\(host.snapshotJSON)")
                .font(.system(size: 1))
                .opacity(0.02)
                .frame(width: 2, height: 2)
                .allowsHitTesting(false)
                .accessibilityLabel("\(host.snapshotJSON)")
                .accessibilityValue("\(host.snapshotJSON)")
                .accessibilityIdentifier("perf.fixture.snapshot")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .center)
        .background(.background)
        .contentShape(Rectangle())
    }

    private func probeButton(_ identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.primary.opacity(0.08))
                .frame(width: 32, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}

/// 仅在 `--debug-seed-perf-workspace-ui` 离线性能夹具路径下为正文分页 `ScrollView` 附加测试标识，
/// 避免 `workspace.browser` 挂在 `VStack` 上时 `.firstMatch` 误命中顶部 `workspaceStrip` 胶囊条。
struct DebugWorkspacePagerIdentifierModifier: ViewModifier {
    private static let isEnabled: Bool = {
        let args = ProcessInfo.processInfo.arguments
        let env = ProcessInfo.processInfo.environment
        return args.contains("--debug-seed-perf-workspace-ui")
            || env["MIMI_DEBUG_SEED_PERF_WORKSPACE_UI"] == "1"
    }()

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
