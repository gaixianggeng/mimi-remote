#if DEBUG
import Foundation
import os

/// 离线性能测试用的可控分页配置（12 工作区 × 30 会话，纯合成数据，不连外部网络）。
struct DebugWorkspacePerfClientConfig: Equatable, Sendable {
    var workspaceCount: Int = 12
    var sessionsPerWorkspace: Int = 30
    /// 每次分页响应的人为延迟（毫秒），用于复现真实在途请求、single-flight 命中与两层取消。
    var pageDelayMilliseconds: Int = 35
    /// 每页返回条数（用于驱动 opaque cursor 多页补齐）。
    var pageSize: Int = 15
    /// 开启后在前页混入大量 subagent 子会话，强制触发 `sessionListPageFillingPresentationWindow` 多页补齐。
    var childDensePages: Bool = false
    /// 第一个工作区的旧末页之后才出现一条运行中会话，双助手混排时恰好排在第 21 位。
    var lateRunningSession: Bool = false
    /// 开启后对首个冷页 `codex` 列表请求注入一次瞬态 `-32080`，用于验证 `pumpPages` 退避重试上下文。
    var injectRateLimitOnce: Bool = false
    var rateLimitRetryAfterMilliseconds: Int = 40
    /// 是否将原生 Harness（`deepseek`）标记为可用运行时。
    var harnessEnabled: Bool = false
    var runtimeProvidersOverride: Set<String>?
    /// 需要确定性返回失败的运行时集合（纯 `#if DEBUG` 单测注入，默认空）。
    var failingRuntimes: Set<String> = []
    /// 命中指定 cursor offset 时注入一次 `same_page_retry`（纯 `#if DEBUG` 单测注入，默认 nil）。
    var samePageRetryOnceAtOffset: Int? = nil

    static func workspaceID(index: Int) -> String {
        String(format: "perf-ws-%02d", index)
    }

    static func workspaceName(index: Int) -> String {
        String(format: "Workspace-%02d", index)
    }

    static func workspacePath(index: Int) -> String {
        String(format: "/tmp/mimi-perf-fixture/ws-%02d", index)
    }

    static let backgroundStreamSessionID: SessionID = "perf-bg-stream-session"
}

/// 弥补既有静态种子（`SessionStoreLifecycleWorkspaces.swift:361-362` 仅填样本并断开 WebSocket）的不足：
/// 提供可控延迟、opaque cursor 多页响应、child-dense 补页、`-32080` 限流重试与真实传输取消观测。
///
/// 实发 RPC 计数严格落在本替身「真正模拟发出」的 `sessionsPage` 执行点，与上层 `pumpPages` 尝试及
/// `sessionListFirstPage` 的 single-flight 复用完全分离。
final class DebugWorkspacePerfAPIClient: SessionStoreAPIClient, @unchecked Sendable {
    struct RequestRecord: Equatable, Sendable {
        let workspaceID: String
        let runtimeProvider: String
        let cursor: String?
        let limit: Int?
        let pageIndex: Int
        let outcome: WorkspaceSwipeSignpost.RPCOutcome
    }

    private struct MutableState {
        var config: DebugWorkspacePerfClientConfig
        var lateSessionStarted = false
        var didInjectRateLimit = false
        var didInjectSamePageRetry = false
        var records: [RequestRecord] = []
        var gitSummaryCallCount = 0
        var delayGateWaiters: [CheckedContinuation<Void, Never>] = []
        var isPaused = false
    }

    private let state: OSAllocatedUnfairLock<MutableState>
    let seededProjects: [AgentProject]
    let seededWorkspaces: [AgentWorkspace]
    private let baseDate = Date(timeIntervalSince1970: 1_796_000_000)

    init(config: DebugWorkspacePerfClientConfig = DebugWorkspacePerfClientConfig()) {
        self.state = OSAllocatedUnfairLock(initialState: MutableState(config: config))
        let count = max(1, config.workspaceCount)
        var projects: [AgentProject] = []
        var workspaces: [AgentWorkspace] = []
        projects.reserveCapacity(count)
        workspaces.reserveCapacity(count)
        for index in 0..<count {
            let id = DebugWorkspacePerfClientConfig.workspaceID(index: index)
            let name = DebugWorkspacePerfClientConfig.workspaceName(index: index)
            let path = DebugWorkspacePerfClientConfig.workspacePath(index: index)
            let project = AgentProject(id: id, name: name, path: path)
            projects.append(project)
            workspaces.append(AgentWorkspace(
                project: project,
                lastOpenedAt: baseDate.addingTimeInterval(TimeInterval(-index * 600))
            ))
        }
        self.seededProjects = projects
        self.seededWorkspaces = workspaces
    }

    var availableRuntimeProviders: Set<String> {
        state.withLock { state in
            state.config.runtimeProvidersOverride
                ?? (state.config.harnessEnabled ? ["codex", "claude", "deepseek"] : ["codex", "claude"])
        }
    }

    func updateConfig(_ mutate: (inout DebugWorkspacePerfClientConfig) -> Void) {
        state.withLock { mutate(&$0.config) }
    }

    func startLateSession() {
        state.withLock { $0.lateSessionStarted = true }
    }

    func resetState() {
        let waiters: [CheckedContinuation<Void, Never>] = state.withLock { store in
            store.lateSessionStarted = false
            store.didInjectRateLimit = false
            store.didInjectSamePageRetry = false
            store.records.removeAll(keepingCapacity: false)
            store.gitSummaryCallCount = 0
            store.isPaused = false
            let pending = store.delayGateWaiters
            store.delayGateWaiters.removeAll(keepingCapacity: false)
            return pending
        }
        waiters.forEach { $0.resume() }
    }

    /// 供单元测试精确挂起在途分页请求，验证 single-flight 并发命中与取消语义。
    func setPaused(_ paused: Bool) {
        let waiters: [CheckedContinuation<Void, Never>] = state.withLock { store in
            store.isPaused = paused
            guard !paused else { return [] }
            let pending = store.delayGateWaiters
            store.delayGateWaiters.removeAll(keepingCapacity: false)
            return pending
        }
        waiters.forEach { $0.resume() }
    }

    func recordedRequests() -> [RequestRecord] {
        state.withLock { $0.records }
    }

    func gitSummaryCalls() -> Int {
        state.withLock { $0.gitSummaryCallCount }
    }

    /// 构造单个工作区在指定运行时下的确定性会话全集（支持热页预填充与冷页按游标切片）。
    func syntheticSessions(
        for workspace: AgentWorkspace,
        runtimeProvider: String,
        includeChildDensePrefix: Bool? = nil
    ) -> [AgentSession] {
        let (cfg, lateSessionStarted) = state.withLock { ($0.config, $0.lateSessionStarted) }
        let normalized = runtimeProvider.lowercased()
        let workspaceIndex = seededWorkspaces.firstIndex(where: { $0.id == workspace.id }) ?? 0
        let firstCodex = workspaceIndex == 0 && normalized == "codex"
        let total = max(1, cfg.sessionsPerWorkspace)
        let useChildDense = includeChildDensePrefix ?? cfg.childDensePages
        var result: [AgentSession] = []
        result.reserveCapacity(total + (useChildDense ? 16 : 0))

        let parentID = "\(workspace.id)-\(normalized)-root-00"
        if useChildDense {
            // 在首页前半段放入子 Agent 会话，迫使补页循环沿 opaque cursor 连续发送后续页。
            for child in 0..<16 {
                let ts = baseDate.addingTimeInterval(TimeInterval(-(workspaceIndex * 3600 + child * 15)))
                result.append(AgentSession(
                    id: "\(workspace.id)-\(normalized)-child-\(String(format: "%02d", child))",
                    projectID: workspace.id,
                    project: workspace.name,
                    dir: workspace.path,
                    title: "Subagent Task \(child)",
                    status: SessionStatus.completed.rawValue,
                    source: normalized,
                    runtimeProvider: normalized,
                    resumeID: "\(workspace.id)-\(normalized)-child-\(child)",
                    createdAt: ts.addingTimeInterval(-30),
                    updatedAt: ts,
                    recencyAt: ts,
                    parentThreadID: parentID,
                    isSubagent: true,
                    canAcceptDirectInput: false
                ))
            }
        }

        for idx in 0..<total {
            // 冷启动可能多次刷新。只让显式探针启动这条会话，不能用请求次数推断切换时机。
            let isLateSession = firstCodex && cfg.lateRunningSession && idx == 10
            if isLateSession && !lateSessionStarted { continue }
            let offsetSeconds = workspaceIndex * 3600 + (idx + 1) * 120
            let ts = baseDate.addingTimeInterval(TimeInterval(-offsetSeconds))
            let isRoot = idx == 0
            let id = isRoot ? parentID : "\(workspace.id)-\(normalized)-s-\(String(format: "%02d", idx))"
            let status: String
            if (firstCodex && idx == 0) || isLateSession {
                status = SessionStatus.running.rawValue
            } else if idx % 11 == 10 {
                status = SessionStatus.failed.rawValue
            } else {
                status = SessionStatus.completed.rawValue
            }
            result.append(AgentSession(
                id: id,
                projectID: workspace.id,
                project: workspace.name,
                dir: workspace.path,
                title: "Fixture \(workspace.name) \(normalized) session \(idx)",
                status: status,
                source: normalized,
                runtimeProvider: normalized,
                resumeID: id,
                createdAt: ts.addingTimeInterval(-90),
                updatedAt: ts,
                recencyAt: ts,
                preview: "Synthetic deterministic summary for benchmark row \(idx).",
                activeTurnID: status == SessionStatus.running.rawValue ? "perf-turn-active" : nil,
                canAcceptDirectInput: true
            ))
        }
        return result
    }

    /// 构造后台连续事件流附着的合成会话，归属第 0 个工作区。
    func backgroundStreamSession() -> AgentSession {
        let first = seededWorkspaces[0]
        return AgentSession(
            id: DebugWorkspacePerfClientConfig.backgroundStreamSessionID,
            projectID: first.id,
            project: first.name,
            dir: first.path,
            title: "Background Streaming Fixture Session",
            status: SessionStatus.running.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: DebugWorkspacePerfClientConfig.backgroundStreamSessionID,
            createdAt: baseDate.addingTimeInterval(-120),
            updatedAt: baseDate,
            recencyAt: baseDate,
            preview: "Streaming synthetic output...",
            activeTurnID: "perf-bg-turn-01",
            canAcceptDirectInput: true
        )
    }

    // MARK: - SessionStoreAPIClient

    func projects() async throws -> [AgentProject] {
        seededProjects
    }

    func runtimeChannelAvailable(runtimeProvider: String) async throws -> Bool {
        availableRuntimeProviders.contains(runtimeProvider.lowercased())
    }

    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        guard let projectID,
              let workspace = seededWorkspaces.first(where: { $0.id == projectID }) else {
            return []
        }
        return try await sessionsPage(
            workspace: workspace,
            runtimeProvider: "codex",
            cursor: cursor,
            limit: limit,
            consistency: .authoritative
        ).sessions
    }

    func sessionsPage(projectID: String?, cursor: String?, limit: Int?) async throws -> SessionsPage {
        let rows = try await sessions(projectID: projectID, cursor: cursor, limit: limit)
        return SessionsPage(sessions: rows)
    }

    func sessionsPage(
        workspace: AgentWorkspace,
        runtimeProvider: String,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        let normalized = runtimeProvider.lowercased()
        let method = normalized == "deepseek" ? HarnessWireMethod.sessionList : "thread/list"
        let rpcContext = WorkspaceSwipeSignpost.derivedRPCContext(
            workspaceID: workspace.id,
            runtime: normalized
        )

        if Task.isCancelled {
            WorkspaceSwipeSignpost.recordCancel(
                layer: .pageTask,
                mode: rpcContext.mode,
                workspaceID: workspace.id,
                runtime: normalized,
                cause: .cancelledBeforeSend
            )
            throw CancellationError()
        }

        // 离线夹具真实发送点：与生产 transport 同口径成对埋点。
        let rpcToken = WorkspaceSwipeSignpost.beginRPC(
            method: method,
            context: rpcContext,
            fallbackRuntime: normalized
        )
        var outcome: WorkspaceSwipeSignpost.RPCOutcome = .err
        defer {
            WorkspaceSwipeSignpost.endRPC(rpcToken, outcome: outcome)
            let record = RequestRecord(
                workspaceID: workspace.id,
                runtimeProvider: normalized,
                cursor: cursor,
                limit: limit,
                pageIndex: rpcContext.pageIndex,
                outcome: outcome
            )
            state.withLock { $0.records.append(record) }
        }

        do {
            try await waitWhilePausedIfNeeded()
            let delayMs = state.withLock { $0.config.pageDelayMilliseconds }
            if delayMs > 0 {
                try await Task.sleep(for: .milliseconds(delayMs))
            }
            try Task.checkCancellation()
        } catch {
            outcome = .transportCancelled
            WorkspaceSwipeSignpost.recordCancel(
                layer: .transport,
                mode: rpcContext.mode,
                workspaceID: workspace.id,
                runtime: normalized,
                cause: .transportAborted
            )
            throw CancellationError()
        }

        let shouldFail = state.withLock { $0.config.failingRuntimes.contains(normalized) }
        if shouldFail {
            outcome = .err
            throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                code: -32000,
                message: "Synthetic benchmark failure for \(normalized)",
                data: nil
            ))
        }

        let rateLimitRetryMs: Int? = state.withLock { store in
            guard store.config.injectRateLimitOnce,
                  !store.didInjectRateLimit,
                  normalized == "codex",
                  cursor == nil else {
                return nil
            }
            store.didInjectRateLimit = true
            return max(5, store.config.rateLimitRetryAfterMilliseconds)
        }
        if let retryMs = rateLimitRetryMs {
            outcome = .rateLimited
            throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                code: -32080,
                message: "Synthetic -32080 rate limit for thread/list benchmark",
                data: .object([
                    "method": .string("thread/list"),
                    "reason": .string("history_request_in_flight"),
                    "retryAfterMs": .int(Int64(retryMs)),
                ])
            ))
        }

        let allRows = syntheticSessions(for: workspace, runtimeProvider: normalized)
        if normalized == "deepseek" {
            // 与原生 Harness `session/list` 无服务端分页契约保持一致。
            outcome = .ok
            return SessionsPage(sessions: allRows, nextCursor: nil, hasMore: false)
        }

        let configuredPageSize = state.withLock { max(1, $0.config.pageSize) }
        let startOffset = Self.parseCursorOffset(cursor)
        let shouldInjectSamePageRetry: Bool = state.withLock { store in
            guard let targetOffset = store.config.samePageRetryOnceAtOffset,
                  !store.didInjectSamePageRetry,
                  startOffset == targetOffset else {
                return false
            }
            store.didInjectSamePageRetry = true
            return true
        }
        if shouldInjectSamePageRetry {
            outcome = .ok
            return SessionsPage(
                sessions: [],
                nextCursor: "perf-cursor-\(startOffset)",
                hasMore: true,
                listMeta: SessionListMeta(
                    rawPageDisposition: "same_page_retry",
                    retryReason: "git_ownership_pending"
                )
            )
        }
        let effectiveCount = min(configuredPageSize, max(1, limit ?? configuredPageSize))
        guard startOffset < allRows.count else {
            outcome = .ok
            return SessionsPage(sessions: [], nextCursor: nil, hasMore: false)
        }
        let endOffset = min(allRows.count, startOffset + effectiveCount)
        let slice = Array(allRows[startOffset..<endOffset])
        let hasMore = endOffset < allRows.count
        let nextCursor = hasMore ? "perf-cursor-\(endOffset)" : nil
        outcome = .ok
        return SessionsPage(sessions: slice, nextCursor: nextCursor, hasMore: hasMore)
    }

    func gitStatusSummary(path: String) async throws -> GitStatusResponse {
        state.withLock { $0.gitSummaryCallCount &+= 1 }
        // 最后一个工作区固定为非 Git 目录，便于覆盖真实仓库与非仓库混合场景。
        let nonGitPath = seededWorkspaces.last?.path
        let isRepo = path != nonGitPath
        return GitStatusResponse(
            path: path,
            isRepository: isRepo,
            branch: isRepo ? "main" : nil,
            head: isRepo ? "fixture-head" : nil,
            ahead: isRepo ? 0 : nil,
            behind: isRepo ? 0 : nil,
            upstream: isRepo ? "origin/main" : nil,
            statusText: nil,
            diffStat: nil,
            unstagedDiff: nil,
            stagedDiff: nil,
            files: [],
            truncated: false,
            truncatedNote: nil
        )
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw AgentAPIError.invalidResponse
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        throw AgentAPIError.invalidResponse
    }

    func stopSession(id: String) async throws {
        throw AgentAPIError.invalidResponse
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        []
    }

    // MARK: - 辅助

    private static func parseCursorOffset(_ cursor: String?) -> Int {
        guard let cursor, cursor.hasPrefix("perf-cursor-"),
              let value = Int(cursor.dropFirst("perf-cursor-".count)),
              value >= 0 else {
            return 0
        }
        return value
    }

    private func waitWhilePausedIfNeeded() async throws {
        while true {
            try Task.checkCancellation()
            let paused = state.withLock { $0.isPaused }
            guard paused else { return }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let shouldResumeImmediately: Bool = state.withLock { store in
                        guard store.isPaused, !Task.isCancelled else { return true }
                        store.delayGateWaiters.append(continuation)
                        return false
                    }
                    if shouldResumeImmediately {
                        continuation.resume()
                    }
                }
            } onCancel: {
                self.resumeAllWaiters()
            }
        }
    }

    private func resumeAllWaiters() {
        let waiters: [CheckedContinuation<Void, Never>] = state.withLock { store in
            let pending = store.delayGateWaiters
            store.delayGateWaiters.removeAll(keepingCapacity: false)
            return pending
        }
        waiters.forEach { $0.resume() }
    }
}
#endif
