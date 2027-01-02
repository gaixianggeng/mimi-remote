import Foundation
import Observation
import os

/// 主窗口与概览共享本次运行的列表、筛选和位置。会话及搜索词不写入偏好设置。
@MainActor
@Observable
final class SessionsStore {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    enum RuntimeFilter: String, Identifiable {
        case all, codex, claude, agy, deepseek

        init(_ runtime: SessionRuntime?) {
            self = runtime.flatMap { Self(rawValue: $0.rawValue) } ?? .all
        }

        var id: String { rawValue }
        var title: String { singleRuntime?.title ?? "全部" }
        var singleRuntime: SessionRuntime? { SessionRuntime(rawValue: rawValue) }
        func includes(_ runtime: SessionRuntime) -> Bool { self == .all || singleRuntime == runtime }
    }

    enum EmptyState: Equatable {
        /// 选中的助手未启用（例如 Claude 未登录或已在助手页关闭）。
        case runtimeDisabled(SessionRuntime)
        /// 选中的助手已启用，但本次读取失败。
        case runtimeFailed(SessionRuntime, String)
        /// 还没有会话（nil 表示「全部」下所有助手都没有会话）。
        case noSessions(SessionRuntime?, hasMore: Bool)
        /// 输入了搜索词后没有匹配结果。
        case noMatches(hasMore: Bool)
    }

    /// 首次加载每个 runtime 最多取的页数（每页 50 条，子任务过滤后通常剩一半）。
    static let initialPageBudget = 4
    static let pageBudgetStep = 4

    private(set) var phase: Phase = .idle
    private(set) var sessions: [DesktopSession] = []
    /// 部分 runtime 读不到时的说明；全部失败时改用 `.failed`。
    private(set) var notices: [String] = []
    private(set) var hasMore = false
    private(set) var loadedRuntimes: Set<SessionRuntime> = []
    private(set) var runtimeFailures: [SessionRuntime: String] = [:]
    private(set) var hasMoreByRuntime: [SessionRuntime: Bool] = [:]
    private(set) var isRefreshing = false
    private(set) var isCheckingAccess = false
    private(set) var needsAssistantCheck = false
    private(set) var refreshNotice: String?

    var progressTitle: String {
        isCheckingAccess ? "正在检查代理状态…" : "正在读取会话…"
    }
    private(set) var pendingRuntimes: Set<SessionRuntime> = []

    var filteredHasMore: Bool {
        guard let runtime = filter.singleRuntime else { return hasMore }
        return hasMoreByRuntime[runtime] ?? false
    }

    var waitingForFilteredSource: Bool {
        if let runtime = filter.singleRuntime { return pendingRuntimes.contains(runtime) }
        return !pendingRuntimes.isEmpty
    }
    /// 正在交接的会话；同一时间只处理一条，避免连点开出多个窗口。
    private(set) var workingSessionID: String?
    var actionError: String?
    var handoffStatus: String?
    private(set) var followsApp = true
    private(set) var warnings: [SessionRuntime: String] = [:]
    @ObservationIgnored private var lastLoaded: Date?
    @ObservationIgnored private var inFlightRuntimes: Set<SessionRuntime> = []
    @ObservationIgnored private var lastEndpoint: String?
    @ObservationIgnored private var lastBudget = 0
    var filter: RuntimeFilter = .all {
        didSet { if oldValue != filter { filtersChanged() } }
    }
    var query = "" {
        didSet { if oldValue != query { filtersChanged() } }
    }

    private(set) var selectedID: String?
    private(set) var isShowingDetail = false
    @ObservationIgnored var scrollAnchor: String?
    let isDemo: Bool

    var selectedSession: DesktopSession? {
        guard let selectedID else { return nil }
        return sessions.first { $0.id == selectedID }
    }

    /// 概览与会话页使用同一助手范围，忽略会话页的搜索词。
    private func overviewRuntimes(for scope: SessionScope) -> [SessionRuntime] {
        let choice = followsApp ? RuntimeFilter(scope.preferred) : filter
        return scope.available.filter(choice.includes)
    }

    func hasOverviewNotice(for scope: SessionScope) -> Bool {
        overviewRuntimes(for: scope).contains { runtimeFailures[$0] != nil || warnings[$0] != nil }
    }

    func hasRecent(for scope: SessionScope) -> Bool {
        let runtimes = overviewRuntimes(for: scope)
        return phase == .loaded && sessions.contains { runtimes.contains($0.runtime) }
    }

    func recent(for scope: SessionScope, limit: Int = 3) -> [DesktopSession] {
        let runtimes = overviewRuntimes(for: scope)
        let matching = sessions.filter { runtimes.contains($0.runtime) }
        return Array(matching.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }.prefix(max(0, limit)))
    }

    /// 仅在当前服务的快照有效时允许从菜单进入详情，切换服务时不展示上一次的标题。
    func menuRecents(for host: HostStore) -> [DesktopSession] {
        guard !host.requiresSetup, host.lifecycle == .ready, host.status?.serviceOK == true,
              case .online = host.workspace.presence.state, phase == .loaded,
              let endpoint = Self.endpoint(for: host), isDemo || lastEndpoint == endpoint else { return [] }
        return recent(for: host.sessionScope, limit: 5)
    }

    /// 菜单可以在主窗口关闭时独立使用，打开前按最新的客户端选择同步筛选。
    func openFromMenu(_ session: DesktopSession, on host: HostStore) -> Bool {
        guard host.workspace.sheet == nil,
              menuRecents(for: host).contains(where: { $0.id == session.id }) else { return false }
        reconcileScope(host.sessionScope)
        host.workspace.showSession(session)
        return true
    }

    /// 手动刷新菜单时仅使列表缓存过期，避免触发“重新检查代理”。
    func invalidateDisplayCache() {
        lastLoaded = nil
    }

    func choose(_ choice: RuntimeFilter) {
        followsApp = false
        filter = choice
    }

    func follow(_ scope: SessionScope) {
        followsApp = true
        filter = RuntimeFilter(scope.preferred)
    }

    func reconcileScope(_ scope: SessionScope) {
        if followsApp || filter.singleRuntime.map({ !scope.available.contains($0) }) == true {
            follow(scope)
        }
        let allowed = Set(scope.available)
        // 工具栏刷新和分页可能在离开页面后返回，此时没有新的视图任务来取代它。
        if isRefreshing && !inFlightRuntimes.isSubset(of: allowed) {
            generation += 1
            pendingRuntimes = []
            isRefreshing = false
            isCheckingAccess = false
            if phase == .loading { phase = .idle }
        }
        guard !loadedRuntimes.isSubset(of: allowed) else { return }
        lastLoaded = nil
        sessions.removeAll { !allowed.contains($0.runtime) }
        loadedRuntimes.formIntersection(allowed)
        hasMoreByRuntime = hasMoreByRuntime.filter { allowed.contains($0.key) }
        hasMore = hasMoreByRuntime.values.contains(true)
        runtimeFailures = runtimeFailures.filter { allowed.contains($0.key) }
        warnings = warnings.filter { allowed.contains($0.key) }
        notices = visibleNotices
        reconcileSelection()
    }

    func showAll() {
        choose(.all)
        browseCurrentFilter()
    }

    func browseCurrentFilter() {
        query = ""
        selectedID = nil
        scrollAnchor = nil
        isShowingDetail = false
    }

    /// 从概览进入时先解除可能遮住此会话的筛选，再按带 runtime 的完整标识定位。
    func focus(_ session: DesktopSession) {
        guard sessions.contains(where: { $0.id == session.id }) else { return }
        browseCurrentFilter()
        if !filter.includes(session.runtime) { choose(.all) }
        select(session.id)
        scrollAnchor = session.id
    }

    func select(_ id: String?) {
        guard let id, sessions.contains(where: {
            $0.id == id && filter.includes($0.runtime) && $0.matches(query)
        }) else {
            isShowingDetail = false
            return
        }
        selectedID = id
        isShowingDetail = true
    }

    func toggleDetail() {
        if isShowingDetail {
            isShowingDetail = false
        } else {
            select(selectedID ?? visibleSections.first?.sessions.first?.id)
        }
    }

    private func filtersChanged() {
        scrollAnchor = nil
        reconcileSelection()
    }

    private func reconcileSelection() {
        if let selectedID, !sessions.contains(where: {
            $0.id == selectedID && filter.includes($0.runtime) && $0.matches(query)
        }) {
            self.selectedID = nil
            isShowingDetail = false
        }
        if let scrollAnchor, !sessions.contains(where: { $0.id == scrollAnchor }) {
            self.scrollAnchor = nil
        }
    }

    /// 只记数量、阶段和错误，不记会话标题或路径。
    private static let log = Logger(subsystem: "com.gaixianggeng.mimi.mac", category: "sessions")

    private let source: any DesktopSessionSource
    private let claudeCoordinator: ClaudeHandoffCoordinator
    private var pageBudget = SessionsStore.initialPageBudget
    private var generation = 0

    init(source: any DesktopSessionSource = LocalGatewayClient(), claudeCoordinator: ClaudeHandoffCoordinator? = nil) {
        self.source = source
        self.claudeCoordinator = claudeCoordinator ?? ClaudeHandoffCoordinator()
#if DEBUG
        isDemo = source is DemoSessionSource
#else
        isDemo = false
#endif
    }

#if DEBUG
    static var demo: SessionsStore {
        let source = DemoSessionSource()
        let store = SessionsStore(source: source)
        store.apply(
            sessions: source.sessions,
            notices: [],
            hasMore: false,
            loadedRuntimes: Set(source.sessions.map(\.runtime)),
            runtimeFailures: [:],
            hasMoreByRuntime: [:],
            phase: .loaded
        )
        return store
    }
#endif

    static func endpoint(for host: HostStore) -> String? {
        guard host.status?.processOK == true, !host.isOnboardingInProgress else { return nil }
        switch host.lifecycle {
        case .ready, .degraded, .migrationRequired: return host.status?.endpoint
        case .notConfigured, .starting, .loading, .failed, .stopped: return nil
        }
    }

    /// 单页摘要不覆盖已展开的历史。弱网重试与上一轮完成的请求用 generation 隔离。
    func loadForDisplay(_ host: HostStore, recentOnly: Bool, force: Bool = false) async {
        let scope = host.sessionScope
        let endpoint = Self.endpoint(for: host)
        reconcileScope(scope)
        let sameSource = endpoint == lastEndpoint && Set(scope.available) == loadedRuntimes
        if !force, sameSource, phase == .loaded, let lastLoaded,
           Date().timeIntervalSince(lastLoaded) < 20, recentOnly || lastBudget >= pageBudget { return }
        if !sameSource { pageBudget = Self.initialPageBudget }
        let budget = recentOnly && (!sameSource || lastBudget <= 1) ? 1 : pageBudget
        await load(
            endpoint: endpoint, runtimes: scope.available, limit: budget, emptyMessage: scope.emptyMessage,
            recheckHost: force && needsAssistantCheck ? host : nil
        )
    }

    func reloadFromHost(_ host: HostStore) async {
        await loadForDisplay(host, recentOnly: false, force: true)
    }

    func openClaude(
        _ session: DesktopSession, target: SessionOpenTarget, endpoint: String?,
        command: @Sendable (SessionRuntime, String, String) async throws -> TerminalHandoffCommand
    ) async -> SessionOpenTarget? {
        guard session.runtime == .claude, !isDemo, workingSessionID == nil else { return nil }
        guard let endpoint, let port = LocalGatewayClient.port(fromEndpoint: endpoint),
              lastEndpoint == endpoint, sessions.contains(where: { $0.id == session.id }) else {
            actionError = "无法核实当前 Claude 会话，请刷新会话列表后重试。"
            return nil
        }
        let requestGeneration = generation
        func current() -> Bool {
            !Task.isCancelled && requestGeneration == generation && endpoint == lastEndpoint
                && sessions.contains(where: { $0.id == session.id })
        }
        workingSessionID = session.id
        actionError = nil
        handoffStatus = nil
        defer {
            workingSessionID = nil
            if !current() { handoffStatus = nil }
        }
        do {
            return try await claudeCoordinator.open(
                session, target: target, port: port, command: command, isCurrent: current,
                update: replaceCachedSession, status: { handoffStatus = $0 }
            )
        } catch {
            handoffStatus = nil
            if current() { actionError = ClaudeHandoffFailure.message(for: error) }
            return nil
        }
    }

    /// 让 agentd 生成命令，再交给终端打开。返回是否实际完成启动，供界面决定是否记住用户偏好。
    /// Antigravity 交接前必须经当前网关重读最新会话状态，防止列表缓存过期时启动第二个客户端导致并发写入。
    @discardableResult
    func continueInTerminal(
        _ session: DesktopSession,
        endpoint: String? = nil,
        command: @Sendable (SessionRuntime, String, String) async throws -> TerminalHandoffCommand,
        launch: @MainActor (TerminalHandoffCommand) async throws -> Void
    ) async -> Bool {
        guard workingSessionID == nil else { return false }
        guard session.runtime != .claude else {
            actionError = "请从 Claude 会话的打开菜单发起安全交接。"
            return false
        }
        if let reason = DesktopSessionActions.terminalUnavailableReason(for: session) {
            actionError = reason
            return false
        }
        workingSessionID = session.id
        defer { workingSessionID = nil }
        let requestGeneration = generation
        // 网关读取和命令探测都会挂起。切换服务、刷新列表或停用代理后，旧请求失效。
        func stillCurrent() -> Bool {
            guard session.runtime == .agy else { return true }
            guard !Task.isCancelled, generation == requestGeneration else { return false }
            return endpoint == lastEndpoint && sessions.contains { $0.id == session.id }
        }
        var activeSession = session
        if session.runtime == .agy {
            do {
                guard let endpoint, let port = LocalGatewayClient.port(fromEndpoint: endpoint), stillCurrent() else {
                    actionError = "无法确认这条 Antigravity 会话的最新状态，请确认 Mimi 服务正在运行并刷新后再试。"
                    return false
                }
                activeSession = try await source.readSession(
                    runtime: session.runtime,
                    threadID: session.threadID,
                    cwd: session.cwd,
                    port: port
                )
            } catch {
                guard stillCurrent() else { return false }
                actionError = Self.liveSessionCheckFailureMessage(for: error)
                return false
            }
            guard stillCurrent() else { return false }
            guard activeSession.runtime == session.runtime, activeSession.threadID == session.threadID else {
                actionError = "无法确认这条 Antigravity 会话的最新状态，已取消打开。请刷新后重试。"
                return false
            }
            replaceCachedSession(activeSession)
            if let reason = DesktopSessionActions.terminalUnavailableReason(for: activeSession) {
                actionError = reason
                return false
            }
        }
        do {
            let handoff = try await command(activeSession.runtime, activeSession.threadID, activeSession.cwd)
            guard stillCurrent() else { return false }
            try await launch(handoff)
            return true
        } catch {
            guard stillCurrent() else { return false }
            if case .invalidResponse = error as? AgentClientError {
                // 用户需要知道应刷新哪一端，不能把 JSON 字段名放进错误弹窗。
                actionError = "电脑返回的继续会话信息无法识别。请重新启动 Mimi Remote Mac 后再试。"
            } else {
                actionError = error.localizedDescription
            }
            return false
        }
    }

    /// 在 Antigravity 桌面版新会话中继续（#1787）：
    /// 1. 先实时核验最新状态与占用；外部占用直接拒绝。
    /// 2. Mimi 托管运行中时必须经用户明确确认，再发送 `turn/interrupt` 并等待终态。
    /// 3. 尽力读取文本轮次生成脱敏交接文件与精简 `antigravity://open` 提示词并拉起桌面版。
    @discardableResult
    func openInAntigravityDesktop(
        _ session: DesktopSession,
        endpoint: String?,
        installedBundleIDs: Set<String>,
        confirmInterrupt: @MainActor (DesktopSession) -> Bool,
        open: @MainActor (DesktopSession, [DesktopSessionTurn], Bool) async throws -> Void
    ) async -> Bool {
        guard session.runtime == .agy, workingSessionID == nil else { return false }
        if let reason = DesktopSessionActions.antigravityDesktopUnavailableReason(
            for: session,
            installedBundleIDs: installedBundleIDs
        ) {
            actionError = reason
            return false
        }
        workingSessionID = session.id
        defer { workingSessionID = nil }
        let requestGeneration = generation
        func stillCurrent() -> Bool {
            guard !Task.isCancelled, generation == requestGeneration else { return false }
            return endpoint == lastEndpoint && sessions.contains { $0.id == session.id }
        }
        guard let endpoint, let port = LocalGatewayClient.port(fromEndpoint: endpoint), stillCurrent() else {
            actionError = "无法确认这条 Antigravity 会话的最新状态，请确认 Mimi 服务正在运行并刷新后再试。"
            return false
        }
        var activeSession: DesktopSession
        do {
            activeSession = try await source.readSession(
                runtime: .agy,
                threadID: session.threadID,
                cwd: session.cwd,
                port: port
            )
        } catch {
            guard stillCurrent() else { return false }
            actionError = Self.liveSessionCheckFailureMessage(for: error)
            return false
        }
        guard stillCurrent() else { return false }
        guard activeSession.runtime == .agy, activeSession.threadID == session.threadID else {
            actionError = "无法确认这条 Antigravity 会话的最新状态，已取消打开。请刷新后重试。"
            return false
        }
        replaceCachedSession(activeSession)
        if let reason = DesktopSessionActions.antigravityDesktopUnavailableReason(
            for: activeSession,
            installedBundleIDs: installedBundleIDs
        ) {
            actionError = reason
            return false
        }

        var didInterrupt = false
        if activeSession.isActiveTurn {
            guard confirmInterrupt(activeSession) else { return false }
            guard stillCurrent() else { return false }
            do {
                activeSession = try await source.interruptSession(
                    runtime: .agy,
                    threadID: activeSession.threadID,
                    cwd: activeSession.cwd,
                    port: port
                )
            } catch {
                guard stillCurrent() else { return false }
                actionError = Self.interruptFailureMessage(for: error)
                return false
            }
            guard stillCurrent() else { return false }
            guard activeSession.runtime == .agy, activeSession.threadID == session.threadID else {
                actionError = "无法确认这条 Antigravity 会话的中断状态，已取消打开。请刷新后重试。"
                return false
            }
            replaceCachedSession(activeSession)
            if let reason = DesktopSessionActions.antigravityDesktopUnavailableReason(
                for: activeSession,
                installedBundleIDs: installedBundleIDs
            ) {
                actionError = reason
                return false
            }
            guard !activeSession.isActiveTurn else {
                actionError = "当前回合尚未停止，已取消打开 Antigravity。请稍后重试。"
                return false
            }
            didInterrupt = true
        }

        // 历史轮次读取失败时不阻断已停稳会话的交接，降级为携带目录、标题与会话 ID 的精简提示词。
        var turns: [DesktopSessionTurn] = []
        if let snapshot = try? await source.readSessionWithTurns(
            runtime: .agy,
            threadID: activeSession.threadID,
            cwd: activeSession.cwd,
            port: port
        ) {
            guard stillCurrent() else { return false }
            if snapshot.session.runtime == .agy, snapshot.session.threadID == activeSession.threadID {
                replaceCachedSession(snapshot.session)
                if let reason = DesktopSessionActions.antigravityDesktopUnavailableReason(
                    for: snapshot.session,
                    installedBundleIDs: installedBundleIDs
                ) {
                    actionError = reason
                    return false
                }
                if snapshot.session.isActiveTurn {
                    actionError = "这条会话刚刚开始了新回合，已取消打开 Antigravity。请重试。"
                    return false
                }
                activeSession = snapshot.session
                turns = snapshot.turns
            }
        }
        guard stillCurrent() else { return false }
        do {
            try await open(activeSession, turns, didInterrupt)
            return true
        } catch {
            guard stillCurrent() else { return false }
            actionError = error.localizedDescription
            return false
        }
    }

    private func replaceCachedSession(_ updated: DesktopSession) {
        guard let index = sessions.firstIndex(where: { $0.id == updated.id }) else { return }
        sessions[index] = updated
    }

    private static func interruptFailureMessage(for error: Error) -> String {
        if let gatewayError = error as? LocalGatewayError {
            switch gatewayError {
            case .timedOut, .accessCheckTimedOut:
                return "等待当前回合停止超时，已取消打开 Antigravity。请确认会话已停止后再试。"
            case .requestRejected(let code, let reason, let message):
                if reason == "held_elsewhere" {
                    return "Antigravity 桌面版正在使用这条会话，请先在原窗口停止或等待结束后再试。"
                }
                if reason == "read_only" {
                    return "这条会话当前只允许查看，无法中断正在运行的回合。"
                }
                if let detail = LocalGatewayError.friendlyMessage(code: code, reason: reason, message: message) {
                    return "没能中断当前回合：\(detail)"
                }
                if !message.isEmpty {
                    return "没能中断当前回合：\(message)"
                }
            default:
                break
            }
        }
        return "没能中断当前回合，已取消打开 Antigravity。请稍后重试。"
    }

    private static func liveSessionCheckFailureMessage(for error: Error) -> String {
        if let gatewayError = error as? LocalGatewayError {
            switch gatewayError {
            case .timedOut, .accessCheckTimedOut:
                return "确认 Antigravity 会话最新状态超时，已取消打开。请稍后重试。"
            case .invalidResponse:
                return "无法确认这条 Antigravity 会话的最新状态，已取消打开。请刷新后重试。"
            case .requestRejected(let code, let reason, let message):
                if reason == "held_elsewhere" { return "这条 Antigravity 会话正在其他窗口中使用。" }
                if let detail = LocalGatewayError.friendlyMessage(code: code, reason: reason, message: message) {
                    return "无法确认这条 Antigravity 会话的最新状态：\(detail)"
                }
            default:
                break
            }
        }
        return "无法确认这条 Antigravity 会话的最新状态，已取消打开。请刷新后重试。"
    }

    /// 在 Codex 桌面版打开。桌面版没接本机 SSH 且会话被手机占着时，桌面版自己会报错并给「重试」。
    @discardableResult
    func openInCodexDesktop(_ session: DesktopSession, open: @MainActor (String) async throws -> Void) async -> Bool {
        guard session.runtime == .codex, workingSessionID == nil else { return false }
        workingSessionID = session.id
        defer { workingSessionID = nil }
        do {
            try await open(session.threadID)
            return true
        } catch {
            actionError = error.localizedDescription
            return false
        }
    }

    var visibleSections: [DesktopSessionGrouping.Section] {
        DesktopSessionGrouping.sections(
            sessions.filter { filter.includes($0.runtime) && $0.matches(query) }
        )
    }

    var isEmptyAfterFiltering: Bool {
        phase == .loaded && !sessions.isEmpty && visibleSections.isEmpty
    }

    /// 列表为空时区分「助手未启用」「单助手读取失败」「还没有该助手的会话」与「搜索无匹配」。
    var emptyState: EmptyState? {
        guard phase == .loaded, visibleSections.isEmpty else { return nil }
        let hasQuery = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let runtime = filter.singleRuntime {
            if pendingRuntimes.contains(runtime) { return nil }
            if !loadedRuntimes.contains(runtime) {
                return .runtimeDisabled(runtime)
            }
            if let failure = runtimeFailures[runtime] {
                return .runtimeFailed(runtime, failure)
            }
            if !hasQuery {
                return .noSessions(runtime, hasMore: filteredHasMore)
            }
            return .noMatches(hasMore: filteredHasMore)
        }
        if sessions.isEmpty, !hasQuery {
            return .noSessions(nil, hasMore: hasMore)
        }
        return .noMatches(hasMore: filteredHasMore)
    }

    /// 顶部提示条只展示与当前筛选相关、且没有被主内容区单独承接的读取失败。
    var visibleNotices: [String] {
        guard phase == .loaded else { return [] }
        return SessionRuntime.allCases.compactMap { runtime in
            guard filter.includes(runtime) else { return nil }
            guard let failure = runtimeFailures[runtime] else { return warnings[runtime] }
            if emptyState == .runtimeFailed(runtime, failure) { return nil }
            return "暂时读不到 \(runtime.title) 会话：\(failure)"
        }
    }

    /// endpoint 为空说明服务没在运行；runtimes 是电脑上已启用的助手。
    func reload(endpoint: String?, runtimes: [SessionRuntime]) async {
        pageBudget = Self.initialPageBudget
        await load(endpoint: endpoint, runtimes: runtimes)
    }

    func loadMore(endpoint: String?, runtimes: [SessionRuntime]) async {
        pageBudget += Self.pageBudgetStep
        await load(endpoint: endpoint, runtimes: runtimes)
    }

    /// 仅用于用户点击「重新检查助手」。服务会先发布 Codex 账号状态（探测上限 8 秒），
    /// 其他助手可能要等 18 秒。必要时在 15 秒有效期内发起同一个本机检查。
    /// 状态刷新完成并核对来源前，不使用返回的读取器。
    static func prepareAfterRecheck(
        earlyCheckAfter delay: Duration?,
        refresh: @escaping @MainActor @Sendable () async throws -> Void,
        prepare: @MainActor () async throws -> DesktopSessionReader
    ) async throws -> DesktopSessionReader {
        guard let delay else {
            try await refresh()
            return try await prepare()
        }
        return try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await refresh()
                return true
            }
            group.addTask {
                try await Task.sleep(for: delay)
                return false
            }
            if try await group.next() == true {
                group.cancelAll()
                return try await prepare()
            }
            let reader: DesktopSessionReader
            do {
                reader = try await prepare()
            } catch LocalGatewayError.assistantNotReady {
                // 手动检查可能排在一轮后台检查之后。只有尚未就绪才在它完成后再取一次。
                _ = try await group.next()
                return try await prepare()
            }
            _ = try await group.next()
            return reader
        }
    }

    private func load(
        endpoint: String?, runtimes: [SessionRuntime], limit: Int? = nil,
        emptyMessage: String = SessionScope.allDisabledMessage,
        recheckHost: HostStore? = nil
    ) async {
        generation += 1
        let current = generation
        handoffStatus = nil
        let requestedRuntimes = Set(runtimes)
        needsAssistantCheck = false
        refreshNotice = nil
        guard let endpoint, let port = LocalGatewayClient.port(fromEndpoint: endpoint) else {
            apply(
                sessions: [],
                notices: [],
                hasMore: false,
                loadedRuntimes: requestedRuntimes,
                runtimeFailures: [:],
                hasMoreByRuntime: [:],
                phase: .failed("Mimi 服务没有运行。启动服务后再打开。")
            )
            return
        }
        guard !runtimes.isEmpty else {
            apply(
                sessions: [],
                notices: [],
                hasMore: false,
                loadedRuntimes: [],
                runtimeFailures: [:],
                hasMoreByRuntime: [:],
                phase: .failed(emptyMessage)
            )
            return
        }
        // 列表来源收窄时立即清掉不再允许的内容，迟到的上一轮请求不能重新填入。
        if lastEndpoint != endpoint {
            sessions = []
        } else {
            sessions.removeAll { !requestedRuntimes.contains($0.runtime) }
        }
        reconcileSelection()
        lastEndpoint = endpoint
        lastLoaded = nil
        inFlightRuntimes = requestedRuntimes
        pendingRuntimes = requestedRuntimes
        // 已有内容时保留列表，只显示刷新状态，避免每次刷新整窗闪成加载页。
        if sessions.isEmpty {
            phase = .loading
            runtimeFailures = [:]
            warnings = [:]
            notices = []
            hasMore = false
        }
        isRefreshing = true

        let initialLoad = sessions.isEmpty
        let budget = limit ?? pageBudget
        Self.log.notice("load start gen=\(current) runtimes=\(runtimes.map(\.rawValue).joined(separator: ","), privacy: .public) budget=\(budget)")
        isCheckingAccess = true
        let read: DesktopSessionReader
        do {
            try Task.checkCancellation()
            if let host = recheckHost {
                func validateSource() throws {
                    try Task.checkCancellation()
                    guard current == generation, Self.endpoint(for: host) == endpoint,
                          Set(host.sessionScope.available) == requestedRuntimes else { throw CancellationError() }
                }
                read = try await Self.prepareAfterRecheck(
                    earlyCheckAfter: host.codexEnabled ? .seconds(9) : nil
                ) {
                    _ = try await host.fetchAndApplyLatestStatus(refreshRuntimes: true)
                } prepare: {
                    try validateSource()
                    return try await source.prepareList(port: port)
                }
                try validateSource()
            } else {
                read = try await source.prepareList(port: port)
            }
            try Task.checkCancellation()
        } catch {
            guard current == generation else { return }
            isCheckingAccess = false
            isRefreshing = false
            pendingRuntimes = []
            if Task.isCancelled || error is CancellationError {
                if phase == .loading { phase = .idle }
                return
            }
            let issue = error as? LocalGatewayError
            Self.log.error("session access failed gen=\(current) timeout=\(issue == .accessCheckTimedOut)")
            // 只有检查超时才保留本机同一来源的可见行。明确拒绝、停服或地址变化时清空。
            if issue == .accessCheckTimedOut, !sessions.isEmpty, loadedRuntimes == requestedRuntimes {
                refreshNotice = "本次检查超时，正在显示上次读取的会话。"
                return
            }
            needsAssistantCheck = issue == .assistantNotReady
            let message = issue?.errorDescription ?? "无法更新代理状态，请稍后重试。"
            apply(sessions: [], notices: [], hasMore: false, loadedRuntimes: requestedRuntimes,
                  runtimeFailures: [:], hasMoreByRuntime: [:], phase: .failed(message))
            return
        }
        guard current == generation else { return }
        isCheckingAccess = false
        // 每一路结果自带 runtime 放进数组。原先用「元组 + 字典」收集，Release（-O）构建下
        // 后到的一路会丢失（#991 实机：Claude 恒为空），调试构建与单测都复现不了。
        let outcomes = await withTaskGroup(of: RuntimeLoadOutcome.self, returning: [RuntimeLoadOutcome].self) { group in
            for runtime in runtimes {
                group.addTask {
                    do {
                        let listing = try await read(runtime, budget)
                        return RuntimeLoadOutcome(runtime: runtime, listing: listing, errorMessage: nil)
                    } catch {
                        return RuntimeLoadOutcome(runtime: runtime, listing: nil, errorMessage: error.localizedDescription)
                    }
                }
            }
            var collected: [RuntimeLoadOutcome] = []
            for await outcome in group {
                collected.append(outcome)
                guard current == generation, !Task.isCancelled else {
                    group.cancelAll()
                    continue
                }
                pendingRuntimes.remove(outcome.runtime)
                // 首屏先交付已到达的会话，未完成的来源保持等待状态。已有列表刷新时原位保留。
                if initialLoad, let listing = outcome.listing, !listing.sessions.isEmpty {
                    sessions.append(contentsOf: listing.sessions)
                    loadedRuntimes = requestedRuntimes
                    phase = .loaded
                }
            }
            return collected
        }
        // 离开页面会取消视图任务，不能把这种取消当成读取失败或清空另一个页面的列表。
        if Task.isCancelled {
            if current == generation {
                isRefreshing = false
                pendingRuntimes = []
                if phase == .loading { phase = .idle }
            }
            return
        }
        for runtime in runtimes {
            let outcome = outcomes.first { $0.runtime == runtime }
            if let listing = outcome?.listing {
                Self.log.notice("load result gen=\(current) \(runtime.rawValue, privacy: .public) ok count=\(listing.sessions.count) more=\(listing.hasMore)")
            } else {
                Self.log.error("load result gen=\(current) \(runtime.rawValue, privacy: .public) failed")
            }
        }
        // 用户在等待期间刷新或换了服务，旧结果不能盖住新的。
        guard current == generation else {
            Self.log.notice("load dropped gen=\(current) latest=\(self.generation)")
            return
        }

        lastLoaded = Date()
        lastBudget = budget
        warnings = [:]
        var merged: [DesktopSession] = []
        var notices: [String] = []
        var failures: [String] = []
        var runtimeFailures: [SessionRuntime: String] = [:]
        var hasMoreByRuntime: [SessionRuntime: Bool] = [:]
        var hasMore = false
        for runtime in runtimes {
            let outcome = outcomes.first { $0.runtime == runtime }
            if let listing = outcome?.listing {
                if let warning = listing.warning {
                    warnings[runtime] = warning
                    notices.append(warning)
                }
                merged += listing.sessions
                hasMoreByRuntime[runtime] = listing.hasMore
                hasMore = hasMore || listing.hasMore
            } else {
                // 缺失也按失败处理并说明原因，不能悄悄显示成「没有会话」。
                let message = outcome?.errorMessage ?? "没有收到结果。"
                failures.append(message)
                runtimeFailures[runtime] = message
                notices.append("暂时读不到 \(runtime.title) 会话：\(message)")
            }
        }
        if failures.count == runtimes.count {
            apply(
                sessions: [],
                notices: [],
                hasMore: false,
                loadedRuntimes: requestedRuntimes,
                runtimeFailures: runtimeFailures,
                hasMoreByRuntime: [:],
                phase: .failed(failures.first ?? "无法读取会话。")
            )
        } else {
            apply(
                sessions: merged,
                notices: notices,
                hasMore: hasMore,
                loadedRuntimes: requestedRuntimes,
                runtimeFailures: runtimeFailures,
                hasMoreByRuntime: hasMoreByRuntime,
                phase: .loaded
            )
        }
    }

    private func apply(
        sessions: [DesktopSession],
        notices: [String],
        hasMore: Bool,
        loadedRuntimes: Set<SessionRuntime>,
        runtimeFailures: [SessionRuntime: String],
        hasMoreByRuntime: [SessionRuntime: Bool],
        phase: Phase
    ) {
        isCheckingAccess = false
        self.sessions = sessions
        self.notices = notices
        self.hasMore = hasMore
        self.loadedRuntimes = loadedRuntimes
        self.runtimeFailures = runtimeFailures
        self.hasMoreByRuntime = hasMoreByRuntime
        self.phase = phase
        pendingRuntimes = []
        reconcileSelection()
        isRefreshing = false
    }
}

/// 一个 runtime 的加载结果；listing 为 nil 时 errorMessage 说明原因。
struct RuntimeLoadOutcome: Sendable {
    let runtime: SessionRuntime
    let listing: DesktopSessionListing?
    let errorMessage: String?
}

#if DEBUG
/// 仅供受控演示，绝不访问演示地址对应的本机端口。
private struct DemoSessionSource: DesktopSessionSource {
    let sessions: [DesktopSession]

    init() {
        let now = Date()
        func item(
            _ id: String,
            _ runtime: SessionRuntime,
            _ title: String,
            _ project: String,
            _ delay: TimeInterval,
            activity: DesktopSession.Activity = .idle,
            source: DesktopSession.Source = .unknown
        ) -> DesktopSession {
            DesktopSession(
                threadID: id, runtime: runtime, title: title, projectName: project,
                cwd: "/Demo/\(project)", updatedAt: now.addingTimeInterval(-delay),
                activity: activity, holder: nil, source: source
            )
        }
        sessions = [
            item("demo-1", .codex, "优化图片预览", "Mimi Remote", 45, activity: .running),
            item("demo-2", .claude, "整理发布说明", "Atlas", 720),
            item("demo-3", .codex, "修复搜索高亮", "Notes", 86_400),
            item("demo-4", .claude, "补充登录页测试", "Atlas", 93_600),
            item("demo-5", .codex, "调整列表行距", "Mimi Remote", 259_200),
            item("demo-6", .claude, "导出本地报告", "Notes", 345_600),
            item("demo-7", .agy, "检查同步队列", "Mimi Remote", 95_000, source: .cli),
            item("demo-8", .deepseek, "优化索引速度", "Notes", 175_000),
        ]
    }

    func prepareList(port: Int) async throws -> DesktopSessionReader {
        { runtime, _ in
            DesktopSessionListing(sessions: self.sessions.filter { $0.runtime == runtime }, hasMore: false)
        }
    }
}
#endif
