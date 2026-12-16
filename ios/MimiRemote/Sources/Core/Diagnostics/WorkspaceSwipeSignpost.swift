import Foundation
import os

/// 工作区横滑性能观测（PR-1）：基于 `OSSignposter` 的并发配对埋点与可选内存计数器。
///
/// 设计约束：
/// - **零业务行为变更**：只记录观测信号，不改变交互、动画、请求时机或缓存策略。
/// - **关闭时近零开销**：高频埋点（`workspace_pager_geometry_tick`、`workspace_root_body`、
///   `harness_poll_wakeup`）在未开启 `DEBUG` / `MIMI_PERF_SIGNPOST` 时编译为空操作；
///   普通埋点在 Instruments 未挂载且计数器关闭时跳过元数据拼接。
/// - **并发 Interval 独立配对**：每次 `begin*` 均调用 `signposter.makeSignpostID()` 生成
///   独立 `OSSignpostID`，并通过 `IntervalToken` 成对结束，满足 `XCTOSSignpostMetric` 要求。
/// - **脱敏**：非 `DEBUG` 构建中工作区标识一律按 `privacy: .private` 输出，避免泄露真实主机 ID。
enum WorkspaceSwipeSignpost {
    static let subsystem: String = Bundle.main.bundleIdentifier ?? "com.gaixianggeng.mimi"
    static let category: String = "WorkspaceSwipe"

    private static let signposter = OSSignposter(subsystem: subsystem, category: category)

    // MARK: - Signpost 常量名（与 PERF-PLAN-v3 §3.4 一一对应）

    enum Name {
        static let pageAction = "workspace_page_action"
        static let pagerDrag = "workspace_pager_drag"
        static let pagerGeometryTick = "workspace_pager_geometry_tick"
        static let selectionCommit = "workspace_selection_commit"
        static let rootBody = "workspace_root_body"
        static let detailProjection = "workspace_detail_projection"
        static let detailGrouping = "workspace_detail_grouping"
        static let sessionRefreshLogical = "workspace_session_refresh_logical"
        static let sessionRefreshAttempt = "workspace_session_refresh_attempt"
        static let sessionRPC = "workspace_session_rpc"
        static let sessionCancel = "workspace_session_cancel"
        static let gitSummaryBatch = "workspace_git_summary_batch"
        static let indexRebuild = "session_store_index_rebuild"
        static let harnessPollWakeup = "harness_poll_wakeup"
    }

    // MARK: - 强类型 Metadata 标签（纯 ASCII，避免本地化检查误报）

    enum BrowseMode: String, Codable, Sendable {
        case single
        case all
        case background
    }

    enum ActionKind: String, Codable, Sendable {
        case firstEnter = "first_enter"
        case singleSwipe = "single_swipe"
        case continuousSwipe = "continuous_swipe"
        case idleHold = "idle_hold"
    }

    enum PageState: String, Codable, Sendable {
        case cold
        case warm
    }

    enum ScrollPhaseTag: String, Codable, Sendable {
        case idle
        case tracking
        case interacting
        case decelerating
        case animating
    }

    enum SelectionSource: String, Codable, Sendable {
        case swipe
        case tap
        case restore
    }

    enum RefreshReason: String, Codable, Sendable {
        case initial
        case tap
        case swipe
        case prefetch
        case manual
        case poll
    }

    enum LogicalOutcome: String, Codable, Sendable {
        case ok
        case partial
        case cancelled
        case failed
        case skipped
        case superseded
    }

    enum AttemptDelivery: String, Codable, Sendable {
        case network
        case sharedInFlight = "shared_inflight"
        case largerInFlight = "larger_inflight"
        case cache
        case staleCache = "stale_cache"
    }

    enum RPCAttemptKind: String, Codable, Sendable {
        case primary
        case fallbackScan = "fallback_scan"
        case recencyFallback = "recency_fallback"
        case reauth
        case staleInitRetry = "stale_init_retry"
        case policyRetry = "policy_retry"
    }

    enum RPCOutcome: String, Codable, Sendable {
        case ok
        case localWaitCancelled = "local_wait_cancelled"
        case transportCancelled = "transport_cancelled"
        case rateLimited = "rate_limited"
        case err
    }

    /// 三类取消口径：
    /// - `pageTask`：页面/协调器任务取消（含发送前与收到响应后的取消检查）
    /// - `localWait`：仅停止本地等待（如 Codex `cancelPendingRequest` 移除 pending 但未中止底层发送）
    /// - `transport`：真正中止底层传输（如 `URLSession.data(for:)` 取消或离线夹具模拟传输中断）
    enum CancelLayer: String, Codable, Sendable {
        case pageTask = "page_task"
        case localWait = "local_wait"
        case transport
    }

    enum CancelCause: String, Codable, Sendable {
        case scopeChange = "scope_change"
        case sameKeyReplaced = "same_key_replaced"
        case invocationSuperseded = "invocation_superseded"
        case disappear
        case hostChange = "host_change"
        case cancelledBeforeSend = "cancelled_before_send"
        case cancelledAfterResponse = "cancelled_after_response"
        case localWaitCancelled = "local_wait_cancelled"
        case requestCancelled = "request_cancelled"
        case transportAborted = "transport_aborted"
    }

    enum HarnessWakeupStream: String, Codable, Sendable {
        case followBatch = "follow_batch"
        case followNext = "follow_next"
        case events
    }

    enum IntervalKind: String, Sendable {
        case pageAction = "workspace_page_action"
        case pagerDrag = "workspace_pager_drag"
        case rootBody = "workspace_root_body"
        case detailProjection = "workspace_detail_projection"
        case detailGrouping = "workspace_detail_grouping"
        case sessionRefreshLogical = "workspace_session_refresh_logical"
        case sessionRefreshAttempt = "workspace_session_refresh_attempt"
        case sessionRPC = "workspace_session_rpc"
        case gitSummaryBatch = "workspace_git_summary_batch"
        case indexRebuild = "session_store_index_rebuild"
    }

    /// 跨层传播的 RPC 上下文（通过 `@TaskLocal` 透传到真实传输发送点，避免修改 API 协议签名）。
    struct RPCContext: Equatable, Sendable {
        var workspaceID: String
        var runtime: String
        var mode: BrowseMode
        var pageIndex: Int
        var attemptKind: RPCAttemptKind
        var isRetry: Bool

        init(
            workspaceID: String = "",
            runtime: String = "codex",
            mode: BrowseMode = .single,
            pageIndex: Int = 0,
            attemptKind: RPCAttemptKind = .primary,
            isRetry: Bool = false
        ) {
            self.workspaceID = workspaceID
            self.runtime = runtime
            self.mode = mode
            self.pageIndex = pageIndex
            self.attemptKind = attemptKind
            self.isRetry = isRetry
        }
    }

    /// 并发安全的幂等 interval 配对令牌；每个 token 持有独立 `OSSignpostID`，
    /// 引用语义配合内部锁保证同一个 `OSSignpostIntervalState` 与关联计数器最多只结束一次。
    final class IntervalToken: @unchecked Sendable {
        let tokenID: UInt64
        let signpostID: OSSignpostID
        let kind: IntervalKind
        let state: OSSignpostIntervalState?
        let tracksCounter: Bool
        let beginUptimeNanoseconds: UInt64
        let mode: BrowseMode?
        let runtime: String?
        private let ended = OSAllocatedUnfairLock(initialState: false)
        private let deferredOutcomeRecorded = OSAllocatedUnfairLock(initialState: false)

        init(
            tokenID: UInt64,
            signpostID: OSSignpostID,
            kind: IntervalKind,
            state: OSSignpostIntervalState?,
            tracksCounter: Bool,
            beginUptimeNanoseconds: UInt64 = 0,
            mode: BrowseMode?,
            runtime: String?
        ) {
            self.tokenID = tokenID
            self.signpostID = signpostID
            self.kind = kind
            self.state = state
            self.tracksCounter = tracksCounter
            self.beginUptimeNanoseconds = beginUptimeNanoseconds
            self.mode = mode
            self.runtime = runtime
        }

        /// 原子声明结束所有权；仅首次调用返回 `true`，后续重复调用返回 `false` 变为 no-op。
        func claimEnd() -> Bool {
            ended.withLock { alreadyEnded in
                guard !alreadyEnded else { return false }
                alreadyEnded = true
                return true
            }
        }

        /// 原子声明延迟 RPC 最终结果记账所有权；防止同一 token 重复补记计数或重复发出关联事件。
        func claimDeferredOutcome() -> Bool {
            deferredOutcomeRecorded.withLock { alreadyRecorded in
                guard !alreadyRecorded else { return false }
                alreadyRecorded = true
                return true
            }
        }
    }

    /// 单个 signpost interval 类型的已结束耗时统计（单位 ms，仅 `#if DEBUG` 计数器开启时填充）。
    struct IntervalDurationStats: Codable, Equatable, Sendable {
        var count = 0
        var p50Ms: Double = 0
        var p95Ms: Double = 0
        var maxMs: Double = 0
    }

    /// 可序列化为 JSON 的性能计数器快照（供单测与 M5 UI 测试读取断言）。
    struct Snapshot: Codable, Equatable, Sendable {
        var pageActionCount = 0
        var pageActionByKind: [String: Int] = [:]
        var pagerDragCount = 0
        var geometryTickCount = 0
        var selectionCommitCount = 0
        var rootBodyCount = 0
        var detailProjectionCount = 0
        var detailGroupingCount = 0
        var gitSummaryBatchCount = 0
        var gitSummaryFetchedCount = 0
        var gitSummarySkippedTTLCount = 0
        var indexRebuildCount = 0

        var logicalRefreshCount = 0
        var logicalRefreshSingleCount = 0
        var logicalRefreshAllCount = 0
        var logicalRefreshOutcomeCounts: [String: Int] = [:]

        var refreshAttemptCount = 0
        var refreshAttemptRetryCount = 0
        var refreshAttemptOutcomeCounts: [String: Int] = [:]
        var reuseSharedInFlightCount = 0
        var reuseLargerInFlightCount = 0
        var reuseCacheCount = 0
        var reuseStaleCacheCount = 0

        var rpcSentCount = 0
        var rpcSentSingleCount = 0
        var rpcSentAllCount = 0
        var rpcSentBackgroundCount = 0
        var rpcSentByRuntime: [String: Int] = [:]
        var rpcSentByPageIndex: [String: Int] = [:]
        var rpcRateLimitedCount = 0
        var rpcLocalWaitCancelledCount = 0
        var rpcTransportCancelledCount = 0
        var rpcErrorCount = 0

        /// 以下取消计数均为**取消观测事件次数**（非去重任务数）：例如 owner 取消任务记 1 次，
        /// 下游在发送前或收到响应后检测到 `Task.isCancelled` 可能再记 1 次，两者无跨层任务 ID 去重。
        var cancelPageTaskCount = 0
        var cancelPageTaskSingleCount = 0
        var cancelPageTaskAllCount = 0
        var cancelLocalWaitCount = 0
        var cancelLocalWaitSingleCount = 0
        var cancelLocalWaitAllCount = 0
        var cancelTransportCount = 0
        var cancelTransportSingleCount = 0
        var cancelTransportAllCount = 0
        var cancelByCause: [String: Int] = [:]

        /// 语义别名（与 `cancelPageTaskCount` / `cancelLocalWaitCount` / `cancelTransportCount` 同值，明确事件次数口径）。
        var cancelPageTaskEventCount: Int { cancelPageTaskCount }
        var cancelLocalWaitEventCount: Int { cancelLocalWaitCount }
        var cancelTransportEventCount: Int { cancelTransportCount }

        var harnessWakeupFollowBatchCount = 0
        var harnessWakeupFollowNextCount = 0
        var harnessWakeupEventsCount = 0

        var intervalBeginCount = 0
        var intervalEndCount = 0
        var activeIntervalCount = 0
        var activeIntervalKinds: [String: Int] = [:]
        /// 按 signpost 名称聚合的已结束 interval 耗时统计（ms：`count` / `p50Ms` / `p95Ms` / `maxMs`；来自同一 begin/end 配对）。
        var intervalDurationsByKind: [String: IntervalDurationStats] = [:]
        /// 进程内 `resetCounters()` 递增序号（便于单进程多轮测量区分清零窗口）。
        var resetSequence = 0

        var distinctTokenIDCount = 0
        var distinctSignpostIDCount = 0
        var backgroundStreamEventsEmitted = 0

        var totalReuseCount: Int {
            reuseSharedInFlightCount + reuseLargerInFlightCount + reuseCacheCount + reuseStaleCacheCount
        }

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

    // MARK: - TaskLocal RPC 上下文

    @TaskLocal static var rpcContext: RPCContext?

    /// 构造继承当前 `@TaskLocal` 字段的新上下文；调用方直接使用
    /// `WorkspaceSwipeSignpost.$rpcContext.withValue(...)` 以保留 `@MainActor` / `actor` 隔离。
    static func derivedRPCContext(
        workspaceID: String? = nil,
        runtime: String? = nil,
        mode: BrowseMode? = nil,
        pageIndex: Int? = nil,
        attemptKind: RPCAttemptKind? = nil,
        isRetry: Bool? = nil
    ) -> RPCContext {
        var next = rpcContext ?? RPCContext()
        if let workspaceID { next.workspaceID = workspaceID }
        if let runtime { next.runtime = runtime }
        if let mode { next.mode = mode }
        if let pageIndex { next.pageIndex = pageIndex }
        if let attemptKind { next.attemptKind = attemptKind }
        if let isRetry { next.isRetry = isRetry }
        return next
    }

    // MARK: - 运行时门控与计数器存储（普通 Release 零锁、零计数器存储）

#if DEBUG || MIMI_PERF_SIGNPOST
    private static func isTruthy(_ raw: String?) -> Bool {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on":
            return true
        default:
            return false
        }
    }

    private static func defaultHighFrequencyEnabled() -> Bool {
        let args = ProcessInfo.processInfo.arguments
        let env = ProcessInfo.processInfo.environment
#if DEBUG
        let isPerfFixture = args.contains("--debug-seed-perf-workspace-ui")
#else
        let isPerfFixture = false
#endif
        let explicitSignpostOff = args.contains("--debug-perf-signpost-off")
            || args.contains("--perf-signpost-off")
            || env["MIMI_PERF_SIGNPOST"] == "0"
        let explicitSignpostOn = args.contains("--debug-perf-signpost")
            || args.contains("--perf-signpost")
            || isTruthy(env["MIMI_PERF_SIGNPOST"])
        return !explicitSignpostOff && (explicitSignpostOn || isPerfFixture)
    }
#endif

#if DEBUG
    private struct Storage {
        var highFrequencyEnabled: Bool
        var countersEnabled: Bool
        var nextTokenID: UInt64 = 1
        var activeTokens: [UInt64: IntervalKind] = [:]
        var intervalDurationsMsByKind: [IntervalKind: [Double]] = [:]
        var resetSequence = 0
        var seenTokenIDs: Set<UInt64> = []
        var seenSignpostRawIDs: Set<UInt64> = []
        var snapshot = Snapshot()

        static func makeDefault() -> Storage {
            let args = ProcessInfo.processInfo.arguments
            let env = ProcessInfo.processInfo.environment
            let isPerfFixture = args.contains("--debug-seed-perf-workspace-ui")
            let explicitCountersOff = args.contains("--debug-perf-counters-off")
                || env["MIMI_PERF_COUNTERS"] == "0"
            let explicitCountersOn = args.contains("--debug-perf-counters")
                || WorkspaceSwipeSignpost.isTruthy(env["MIMI_PERF_COUNTERS"])
            let counters = !explicitCountersOff && (explicitCountersOn || isPerfFixture)
            return Storage(
                highFrequencyEnabled: WorkspaceSwipeSignpost.defaultHighFrequencyEnabled(),
                countersEnabled: counters
            )
        }
    }

    private static let storage = OSAllocatedUnfairLock(initialState: Storage.makeDefault())

    struct EmittedSystemEventForTesting: Equatable, Sendable {
        let name: String
        let signpostRawID: UInt64
        let metadata: String
    }

    private static let emittedEventObserverLock = OSAllocatedUnfairLock<(@Sendable (EmittedSystemEventForTesting) -> Void)?>(
        initialState: nil
    )

    static func setEmittedSystemEventObserverForTesting(
        _ observer: (@Sendable (EmittedSystemEventForTesting) -> Void)?
    ) {
        emittedEventObserverLock.withLock { $0 = observer }
    }
#elseif MIMI_PERF_SIGNPOST
    private static let highFrequencyFlag = OSAllocatedUnfairLock(initialState: defaultHighFrequencyEnabled())
#endif

    @inline(__always)
    private static func highFrequencyAndCounterFlags() -> (Bool, Bool) {
#if DEBUG
        storage.withLock { ($0.highFrequencyEnabled, $0.countersEnabled) }
#elseif MIMI_PERF_SIGNPOST
        (highFrequencyFlag.withLock { $0 }, false)
#else
        (false, false)
#endif
    }

    @inline(__always)
    static var isHighFrequencyEnabled: Bool {
#if DEBUG
        storage.withLock { $0.highFrequencyEnabled }
#elseif MIMI_PERF_SIGNPOST
        highFrequencyFlag.withLock { $0 }
#else
        false
#endif
    }

    @inline(__always)
    static var isCountersEnabled: Bool {
#if DEBUG
        storage.withLock { $0.countersEnabled }
#else
        false
#endif
    }

    @inline(__always)
    static func setHighFrequencyEnabled(_ enabled: Bool) {
#if DEBUG
        storage.withLock { $0.highFrequencyEnabled = enabled }
#elseif MIMI_PERF_SIGNPOST
        highFrequencyFlag.withLock { $0 = enabled }
#else
        _ = enabled
#endif
    }

    @inline(__always)
    static func setCountersEnabled(_ enabled: Bool) {
#if DEBUG
        storage.withLock { $0.countersEnabled = enabled }
#else
        _ = enabled
#endif
    }

    @inline(__always)
    static func resetCounters() {
#if DEBUG
        storage.withLock { state in
            state.activeTokens.removeAll(keepingCapacity: false)
            state.intervalDurationsMsByKind.removeAll(keepingCapacity: false)
            state.seenTokenIDs.removeAll(keepingCapacity: false)
            state.seenSignpostRawIDs.removeAll(keepingCapacity: false)
            state.resetSequence &+= 1
            state.snapshot = Snapshot()
            state.snapshot.resetSequence = state.resetSequence
        }
#endif
    }

    static func snapshot() -> Snapshot {
#if DEBUG
        storage.withLock { state in
            var copy = state.snapshot
            copy.resetSequence = state.resetSequence
            copy.activeIntervalCount = state.activeTokens.count
            var kinds: [String: Int] = [:]
            for kind in state.activeTokens.values {
                kinds[kind.rawValue, default: 0] &+= 1
            }
            copy.activeIntervalKinds = kinds
            var durations: [String: IntervalDurationStats] = [:]
            for (kind, samples) in state.intervalDurationsMsByKind where !samples.isEmpty {
                durations[kind.rawValue] = summarizeDurations(samples)
            }
            copy.intervalDurationsByKind = durations
            copy.distinctTokenIDCount = state.seenTokenIDs.count
            copy.distinctSignpostIDCount = state.seenSignpostRawIDs.count
            return copy
        }
#else
        Snapshot()
#endif
    }

#if DEBUG
    static func summarizeDurations(_ samplesMs: [Double]) -> IntervalDurationStats {
        let valid = samplesMs.filter { $0.isFinite && $0 >= 0 }
        guard !valid.isEmpty else {
            return IntervalDurationStats()
        }
        let sorted = valid.sorted()
        return IntervalDurationStats(
            count: sorted.count,
            p50Ms: rounded2(nearestRankPercentile(sorted, percentile: 0.50)),
            p95Ms: rounded2(nearestRankPercentile(sorted, percentile: 0.95)),
            maxMs: rounded2(sorted.last ?? 0)
        )
    }

    private static func nearestRankPercentile(_ sorted: [Double], percentile: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int(ceil(percentile * Double(sorted.count))) - 1
        let clamped = max(0, min(sorted.count - 1, rank))
        return sorted[clamped]
    }

    private static func rounded2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }
#endif

    @inline(__always)
    static func recordBackgroundStreamEventEmitted() {
#if DEBUG
        storage.withLock { state in
            guard state.countersEnabled else { return }
            state.snapshot.backgroundStreamEventsEmitted &+= 1
        }
#endif
    }

    // MARK: - 高频门控埋点（Release 未定义 MIMI_PERF_SIGNPOST 时零开销）

    @inline(__always)
    static func beginRootBody(projectCount: Int, isAll: Bool) -> IntervalToken? {
#if DEBUG || MIMI_PERF_SIGNPOST
        let (hfEnabled, countersEnabled) = highFrequencyAndCounterFlags()
        guard hfEnabled || countersEnabled else { return nil }
        let emitSignpost = hfEnabled && signposter.isEnabled
        guard emitSignpost || countersEnabled else { return nil }
        let meta = "projectCount=\(projectCount) isAll=\(isAll ? 1 : 0)"
        return beginInterval(
            kind: .rootBody,
            workspaceID: "",
            publicMetadata: meta,
            emitSignpost: emitSignpost,
            count: countersEnabled
        ) { snap in
            snap.rootBodyCount &+= 1
        }
#else
        return nil
#endif
    }

    @inline(__always)
    static func recordGeometryTick(_ pagePosition: Double?) {
#if DEBUG || MIMI_PERF_SIGNPOST
        let (hfEnabled, countersEnabled) = highFrequencyAndCounterFlags()
        guard hfEnabled || countersEnabled else { return }
#if DEBUG
        if countersEnabled {
            storage.withLock { $0.snapshot.geometryTickCount &+= 1 }
        }
#endif
        guard hfEnabled, signposter.isEnabled else { return }
        let formatted = pagePosition.map { String(format: "%.4f", $0) } ?? "nil"
        let id = signposter.makeSignpostID()
        signposter.emitEvent("workspace_pager_geometry_tick", id: id, "pos=\(formatted, privacy: .public)")
#endif
    }

    @inline(__always)
    static func recordHarnessPollWakeup(stream: HarnessWakeupStream) {
#if DEBUG || MIMI_PERF_SIGNPOST
        let (hfEnabled, countersEnabled) = highFrequencyAndCounterFlags()
        guard hfEnabled || countersEnabled else { return }
#if DEBUG
        if countersEnabled {
            storage.withLock { state in
                switch stream {
                case .followBatch: state.snapshot.harnessWakeupFollowBatchCount &+= 1
                case .followNext: state.snapshot.harnessWakeupFollowNextCount &+= 1
                case .events: state.snapshot.harnessWakeupEventsCount &+= 1
                }
            }
        }
#endif
        guard hfEnabled, signposter.isEnabled else { return }
        let id = signposter.makeSignpostID()
        let raw = stream.rawValue
        signposter.emitEvent("harness_poll_wakeup", id: id, "stream=\(raw, privacy: .public)")
#endif
    }

    // MARK: - 顶层动作 / 交互 / 渲染投影埋点

    /// 顶层动作区间标注（Debug 夹具与 Release/Profile 真机 Instruments 共用；未挂载 Instruments 时零锁零开销）。
    static func beginPageAction(
        action: ActionKind,
        pageState: PageState,
        backgroundStreaming: Bool = false,
        harnessEnabled: Bool = false
    ) -> IntervalToken? {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return nil }
        let actionRaw = action.rawValue
        let meta = "action=\(actionRaw) pageState=\(pageState.rawValue) bgStream=\(backgroundStreaming ? 1 : 0) harness=\(harnessEnabled ? 1 : 0)"
        return beginInterval(
            kind: .pageAction,
            workspaceID: "",
            publicMetadata: meta,
            emitSignpost: emitSignpost,
            count: count
        ) { snap in
            snap.pageActionCount &+= 1
            snap.pageActionByKind[actionRaw, default: 0] &+= 1
        }
    }

    /// 结束由 `beginPageAction` 创建的顶层动作区间（幂等）。
    static func endPageAction(_ token: IntervalToken?) {
        end(token)
    }

    /// 真机与测试共用的同步作用域 `workspace_page_action` 标注入口（退出/抛错时自动成对结束）。
    @inline(__always)
    static func withPageAction<T>(
        _ action: ActionKind,
        pageState: PageState,
        backgroundStreaming: Bool = false,
        harnessEnabled: Bool = false,
        body: () throws -> T
    ) rethrows -> T {
        let token = beginPageAction(
            action: action,
            pageState: pageState,
            backgroundStreaming: backgroundStreaming,
            harnessEnabled: harnessEnabled
        )
        defer { endPageAction(token) }
        return try body()
    }

    /// 真机与测试共用的异步作用域 `workspace_page_action` 标注入口（退出/取消/抛错时自动成对结束）。
    @inline(__always)
    static func withPageAction<T>(
        _ action: ActionKind,
        pageState: PageState,
        backgroundStreaming: Bool = false,
        harnessEnabled: Bool = false,
        body: () async throws -> T
    ) async rethrows -> T {
        let token = beginPageAction(
            action: action,
            pageState: pageState,
            backgroundStreaming: backgroundStreaming,
            harnessEnabled: harnessEnabled
        )
        defer { endPageAction(token) }
        return try await body()
    }

    static func beginPagerDrag(fromID: String?, browseScope: String) -> IntervalToken? {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return nil }
        let meta = "browseScope=\(browseScope)"
        return beginInterval(
            kind: .pagerDrag,
            workspaceID: fromID ?? "",
            publicMetadata: meta,
            emitSignpost: emitSignpost,
            count: count
        ) { snap in
            snap.pagerDragCount &+= 1
        }
    }

    static func endPagerDrag(_ token: IntervalToken?, toID: String?, pagesCrossed: Int) {
        guard let token else { return }
        let meta = "pagesCrossed=\(pagesCrossed)"
        endInterval(token, workspaceID: toID ?? "", publicMetadata: meta)
    }

    static func recordSelectionCommit(
        previousID: String?,
        nextID: String?,
        source: SelectionSource,
        scrollPhase: ScrollPhaseTag
    ) {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return }
#if DEBUG
        if count {
            storage.withLock { $0.snapshot.selectionCommitCount &+= 1 }
        }
#endif
        guard emitSignpost else { return }
        let id = signposter.makeSignpostID()
        let prev = previousID ?? "nil"
        let next = nextID ?? "nil"
        let src = source.rawValue
        let phase = scrollPhase.rawValue
#if DEBUG
        signposter.emitEvent(
            "workspace_selection_commit",
            id: id,
            "prevID=\(prev, privacy: .public) nextID=\(next, privacy: .public) source=\(src, privacy: .public) scrollPhase=\(phase, privacy: .public)"
        )
#else
        signposter.emitEvent(
            "workspace_selection_commit",
            id: id,
            "prevID=\(prev, privacy: .private) nextID=\(next, privacy: .private) source=\(src, privacy: .public) scrollPhase=\(phase, privacy: .public)"
        )
#endif
    }

    static func beginDetailProjection(workspaceID: String, mode: BrowseMode) -> IntervalToken? {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return nil }
        return beginInterval(
            kind: .detailProjection,
            workspaceID: workspaceID,
            publicMetadata: "mode=\(mode.rawValue)",
            emitSignpost: emitSignpost,
            count: count
        ) { snap in
            snap.detailProjectionCount &+= 1
        }
    }

    static func endDetailProjection(_ token: IntervalToken?, rawCount: Int, visibleCount: Int) {
        guard let token else { return }
        endInterval(token, workspaceID: "", publicMetadata: "rawCount=\(rawCount) visibleCount=\(visibleCount)")
    }

    static func beginDetailGrouping(count itemCount: Int) -> IntervalToken? {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return nil }
        return beginInterval(
            kind: .detailGrouping,
            workspaceID: "",
            publicMetadata: "count=\(itemCount)",
            emitSignpost: emitSignpost,
            count: count
        ) { snap in
            snap.detailGroupingCount &+= 1
        }
    }

    static func endDetailGrouping(_ token: IntervalToken?, sections: Int) {
        guard let token else { return }
        endInterval(token, workspaceID: "", publicMetadata: "sections=\(sections)")
    }

    static func beginGitSummaryBatch(inputCount: Int, dedupedCount: Int, force: Bool) -> IntervalToken? {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return nil }
        let meta = "inputCount=\(inputCount) dedupedCount=\(dedupedCount) force=\(force ? 1 : 0)"
        return beginInterval(
            kind: .gitSummaryBatch,
            workspaceID: "",
            publicMetadata: meta,
            emitSignpost: emitSignpost,
            count: count
        ) { snap in
            snap.gitSummaryBatchCount &+= 1
        }
    }

    static func endGitSummaryBatch(_ token: IntervalToken?, fetchedCount: Int, skippedTTLCount: Int) {
        guard let token else { return }
        let meta = "fetchedCount=\(fetchedCount) skippedTTLCount=\(skippedTTLCount)"
        endInterval(token, workspaceID: "", publicMetadata: meta) { snapshot in
            snapshot.gitSummaryFetchedCount &+= fetchedCount
            snapshot.gitSummarySkippedTTLCount &+= skippedTTLCount
        }
    }

    static func beginIndexRebuild(sessionCount: Int, trigger: String) -> IntervalToken? {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return nil }
        return beginInterval(
            kind: .indexRebuild,
            workspaceID: "",
            publicMetadata: "sessionCount=\(sessionCount) trigger=\(trigger)",
            emitSignpost: emitSignpost,
            count: count
        ) { snap in
            snap.indexRebuildCount &+= 1
        }
    }

    // MARK: - 分层网络埋点（逻辑刷新 / 尝试与复用 / 真实发送点 RPC / 两层取消）

    static func beginLogicalRefresh(
        workspaceID: String,
        runtime: String,
        mode: BrowseMode,
        reason: RefreshReason
    ) -> IntervalToken? {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return nil }
        let meta = "runtime=\(runtime) mode=\(mode.rawValue) reason=\(reason.rawValue)"
        return beginInterval(
            kind: .sessionRefreshLogical,
            workspaceID: workspaceID,
            publicMetadata: meta,
            emitSignpost: emitSignpost,
            count: count,
            mode: mode,
            runtime: runtime
        ) { snap in
            snap.logicalRefreshCount &+= 1
            switch mode {
            case .single: snap.logicalRefreshSingleCount &+= 1
            case .all: snap.logicalRefreshAllCount &+= 1
            case .background: break
            }
        }
    }

    static func endLogicalRefresh(_ token: IntervalToken?, outcome: LogicalOutcome) {
        guard let token else { return }
        let outcomeRaw = outcome.rawValue
        endInterval(token, workspaceID: "", publicMetadata: "outcome=\(outcomeRaw)") { snapshot in
            snapshot.logicalRefreshOutcomeCounts[outcomeRaw, default: 0] &+= 1
        }
    }

    /// 协调器与分页入口的「请求尝试 / 重试上下文」（**不计入实发 RPC**）。
    static func beginRefreshAttempt(
        workspaceID: String,
        runtime: String,
        mode: BrowseMode,
        isRetry: Bool
    ) -> IntervalToken? {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return nil }
        let meta = "runtime=\(runtime) mode=\(mode.rawValue) isRetry=\(isRetry ? 1 : 0)"
        return beginInterval(
            kind: .sessionRefreshAttempt,
            workspaceID: workspaceID,
            publicMetadata: meta,
            emitSignpost: emitSignpost,
            count: count,
            mode: mode,
            runtime: runtime
        ) { snap in
            snap.refreshAttemptCount &+= 1
            if isRetry { snap.refreshAttemptRetryCount &+= 1 }
        }
    }

    static func endRefreshAttempt(_ token: IntervalToken?, delivery: AttemptDelivery? = nil, outcome: String) {
        guard let token else { return }
        let deliveryText = delivery?.rawValue ?? "none"
        endInterval(token, workspaceID: "", publicMetadata: "delivery=\(deliveryText) outcome=\(outcome)") { snapshot in
            snapshot.refreshAttemptOutcomeCounts[outcome, default: 0] &+= 1
        }
    }

    /// 记录 single-flight / 短缓存复用命中（`sessionListFirstPage` 等处；**不计入实发 RPC**）。
    static func recordRefreshDelivery(
        workspaceID: String,
        runtime: String,
        mode: BrowseMode? = nil,
        isRetry: Bool? = nil,
        delivery: AttemptDelivery
    ) {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return }
        let resolvedMode = mode ?? rpcContext?.mode ?? .background
        let resolvedRetry = isRetry ?? rpcContext?.isRetry ?? false
#if DEBUG
        if count {
            storage.withLock { state in
                switch delivery {
                case .sharedInFlight: state.snapshot.reuseSharedInFlightCount &+= 1
                case .largerInFlight: state.snapshot.reuseLargerInFlightCount &+= 1
                case .cache: state.snapshot.reuseCacheCount &+= 1
                case .staleCache: state.snapshot.reuseStaleCacheCount &+= 1
                case .network: break
                }
            }
        }
#endif
        guard emitSignpost else { return }
        let id = signposter.makeSignpostID()
        let meta = "runtime=\(runtime) mode=\(resolvedMode.rawValue) isRetry=\(resolvedRetry ? 1 : 0) delivery=\(delivery.rawValue)"
#if DEBUG
        signposter.emitEvent(
            "workspace_session_refresh_attempt",
            id: id,
            "workspaceID=\(workspaceID, privacy: .public) \(meta, privacy: .public)"
        )
#else
        signposter.emitEvent(
            "workspace_session_refresh_attempt",
            id: id,
            "workspaceID=\(workspaceID, privacy: .private) \(meta, privacy: .public)"
        )
#endif
    }

    /// **仅在各运行时真正发送的位置调用**（`CodexAppServerTransport`、`HarnessTransport` 及离线夹具真实发送点）。
    static func beginRPC(
        method: String,
        context: RPCContext? = nil,
        fallbackRuntime: String = "unknown"
    ) -> IntervalToken? {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return nil }
        let resolved = context ?? rpcContext
        let workspaceID = resolved?.workspaceID ?? ""
        let runtime = (resolved?.runtime.isEmpty == false ? resolved?.runtime : nil) ?? fallbackRuntime
        let mode = resolved?.mode ?? .background
        let pageIndex = resolved?.pageIndex ?? 0
        let attemptKind = resolved?.attemptKind ?? .primary
        let meta = "runtime=\(runtime) mode=\(mode.rawValue) method=\(method) pageIndex=\(pageIndex) attemptKind=\(attemptKind.rawValue)"
        return beginInterval(
            kind: .sessionRPC,
            workspaceID: workspaceID,
            publicMetadata: meta,
            emitSignpost: emitSignpost,
            count: count,
            mode: mode,
            runtime: runtime
        ) { snap in
            snap.rpcSentCount &+= 1
            snap.rpcSentByRuntime[runtime, default: 0] &+= 1
            snap.rpcSentByPageIndex[String(pageIndex), default: 0] &+= 1
            switch mode {
            case .single: snap.rpcSentSingleCount &+= 1
            case .all: snap.rpcSentAllCount &+= 1
            case .background: snap.rpcSentBackgroundCount &+= 1
            }
        }
    }

    static func endRPC(_ token: IntervalToken?, outcome: RPCOutcome) {
        guard let token else { return }
        endInterval(token, workspaceID: "", publicMetadata: "outcome=\(outcome.rawValue)") { snapshot in
            switch outcome {
            case .ok: break
            case .rateLimited: snapshot.rpcRateLimitedCount &+= 1
            case .localWaitCancelled: snapshot.rpcLocalWaitCancelledCount &+= 1
            case .transportCancelled: snapshot.rpcTransportCancelledCount &+= 1
            case .err: snapshot.rpcErrorCount &+= 1
            }
        }
    }

    /// 原子结束在途 RPC 区间（`outcome=transport_cancelled`）并记录传输取消事件：
    /// - `token == nil`（请求开始时观测关闭）：委托 `recordCancel(layer: .transport, ...)` 按当前开关与上下文发出/计数独立事件；
    /// - `token != nil` 首次结束：结束系统 interval；`#if DEBUG` 下于单次锁内按 `seenTokenIDs` / `activeTokens` 校验，
    ///   仅当 token 仍属于当前计数轮时同时累加 `rpcTransportCancelledCount` 与 `transport` 取消事件计数；
    ///   系统 `workspace_session_cancel` 事件与计数轮有效性解耦，在 `signposter.isEnabled` 时照常关联原 `signpostID` 发出；
    /// - `token != nil` 重复结束：由 `claimEnd()` 拦截，完全静默。
    static func recordTransportCancelEndingRPC(
        token: IntervalToken?,
        mode: BrowseMode? = nil,
        workspaceID: String? = nil,
        runtime: String? = nil,
        cause: CancelCause
    ) {
        guard let token else {
            recordCancel(
                layer: .transport,
                mode: mode,
                workspaceID: workspaceID,
                runtime: runtime,
                cause: cause
            )
            return
        }
        let inherited = rpcContext
        let resolvedMode = mode ?? token.mode ?? inherited?.mode ?? .background
        let resolvedWorkspaceID = workspaceID ?? inherited?.workspaceID ?? ""
        let resolvedRuntime = (runtime?.isEmpty == false ? runtime : nil)
            ?? (token.runtime?.isEmpty == false ? token.runtime : nil)
            ?? inherited?.runtime
            ?? "unknown"
        let isFirstEnd = endInterval(
            token,
            workspaceID: "",
            publicMetadata: "outcome=\(RPCOutcome.transportCancelled.rawValue)"
        ) { snapshot in
#if DEBUG
            snapshot.rpcTransportCancelledCount &+= 1
            applyCancelCounter(to: &snapshot, layer: .transport, mode: resolvedMode, cause: cause)
#endif
        }
        guard isFirstEnd else { return }
        emitCancelEvent(
            layer: .transport,
            mode: resolvedMode,
            workspaceID: resolvedWorkspaceID,
            runtime: resolvedRuntime,
            cause: cause,
            correlatedWith: token
        )
    }

    /// 立即结束 RPC signpost 区间并从 `activeTokens` 移除（`activeIntervalCount` 立即归零），
    /// 但暂不累加结果计数；供连接先收口而 `transport.send` 仍在途时使用，
    /// 待发送结束再通过 `recordDeferredRPCOutcome` 一次性补记。
    static func endRPCDeferringOutcome(_ token: IntervalToken?) {
        guard let token else { return }
        endInterval(token, workspaceID: "", publicMetadata: "outcome=pending_send_result")
    }

    /// 为已通过 `endRPCDeferringOutcome` 结束区间的 RPC 补记一次最终结果（不再次结束区间），
    /// 并复用原 RPC 区间的 `signpostID` 发出 `workspace_session_rpc_final` 事件以便 Instruments 关联。
    /// - 首次补记时，系统 `workspace_session_rpc_final` 事件与 DEBUG 计数轮有效性解耦，
    ///   跨 `resetCounters()` 后仍照常发出且不污染新一轮计数；
    /// - 返回 `false` 表示 token 为空、已补记过，或 DEBUG 计数器期间已重置（未计入本轮快照）。
    @discardableResult
    static func recordDeferredRPCOutcome(_ token: IntervalToken?, outcome: RPCOutcome) -> Bool {
        guard let token, token.claimDeferredOutcome() else { return false }
        var countedInCurrentRound = true
#if DEBUG
        if token.tracksCounter {
            countedInCurrentRound = storage.withLock { store -> Bool in
                guard store.seenTokenIDs.contains(token.tokenID) else { return false }
                switch outcome {
                case .ok: break
                case .rateLimited: store.snapshot.rpcRateLimitedCount &+= 1
                case .localWaitCancelled: store.snapshot.rpcLocalWaitCancelledCount &+= 1
                case .transportCancelled: store.snapshot.rpcTransportCancelledCount &+= 1
                case .err: store.snapshot.rpcErrorCount &+= 1
                }
                return true
            }
        }
#endif
        emitDeferredRPCFinalEvent(token: token, outcome: outcome)
        return countedInCurrentRound
    }

    /// 为已通过 `endRPCDeferringOutcome` 结束区间的 RPC 原子补记延迟传输取消（与即时取消解耦口径一致）：
    /// - `token == nil`（请求开始时观测关闭）：委托 `recordCancel(layer: .transport, ...)` 按当前开关与上下文发出/计数独立事件；
    /// - `token != nil` 首次补记：`#if DEBUG` 下于同一次锁内校验 `seenTokenIDs`，仅当 token 仍属于当前计数轮时
    ///   同时累加 `rpcTransportCancelledCount` 与 `transport` 取消事件计数；系统 `workspace_session_rpc_final`
    ///   与 `workspace_session_cancel` 事件与计数轮有效性解耦，在 `signposter.isEnabled` 时照常关联原 `signpostID` 发出；
    /// - `token != nil` 重复补记：由 `claimDeferredOutcome()` 拦截，完全静默。
    /// 返回值表示本次是否计入当前轮 RPC+取消原子计数（空 token、重复补记或跨 `resetCounters()` 均为 `false`）。
    @discardableResult
    static func recordDeferredTransportCancel(
        token: IntervalToken?,
        mode: BrowseMode? = nil,
        workspaceID: String? = nil,
        runtime: String? = nil,
        cause: CancelCause
    ) -> Bool {
        guard let token else {
            recordCancel(
                layer: .transport,
                mode: mode,
                workspaceID: workspaceID,
                runtime: runtime,
                cause: cause
            )
            return false
        }
        guard token.claimDeferredOutcome() else { return false }
        let inherited = rpcContext
        let resolvedMode = mode ?? token.mode ?? inherited?.mode ?? .background
        let resolvedWorkspaceID = workspaceID ?? inherited?.workspaceID ?? ""
        let resolvedRuntime = (runtime?.isEmpty == false ? runtime : nil)
            ?? (token.runtime?.isEmpty == false ? token.runtime : nil)
            ?? inherited?.runtime
            ?? "unknown"
        var countedInCurrentRound = true
#if DEBUG
        if token.tracksCounter {
            countedInCurrentRound = storage.withLock { store -> Bool in
                guard store.seenTokenIDs.contains(token.tokenID) else { return false }
                store.snapshot.rpcTransportCancelledCount &+= 1
                applyCancelCounter(to: &store.snapshot, layer: .transport, mode: resolvedMode, cause: cause)
                return true
            }
        }
#endif
        emitDeferredRPCFinalEvent(token: token, outcome: .transportCancelled)
        emitCancelEvent(
            layer: .transport,
            mode: resolvedMode,
            workspaceID: resolvedWorkspaceID,
            runtime: resolvedRuntime,
            cause: cause,
            correlatedWith: token
        )
        return countedInCurrentRound
    }

    /// 记录三类取消**事件**（`page_task` / `local_wait` / `transport`，非去重任务数），覆盖单运行时与「全部」模式。
    /// 注：同一被取消任务可能在 owner 层与下游发送前/响应后检查点各产生一条 `page_task` 事件。
    static func recordCancel(
        layer: CancelLayer,
        mode: BrowseMode? = nil,
        workspaceID: String? = nil,
        runtime: String? = nil,
        cause: CancelCause,
        correlatedWith token: IntervalToken? = nil
    ) {
        let emitSignpost = signposter.isEnabled
        let count = isCountersEnabled
        guard emitSignpost || count else { return }
        let inherited = rpcContext
        let resolvedMode = mode ?? inherited?.mode ?? .background
        let resolvedWorkspaceID = workspaceID ?? inherited?.workspaceID ?? ""
        let resolvedRuntime = runtime ?? inherited?.runtime ?? "unknown"
#if DEBUG
        if count {
            storage.withLock { state in
                applyCancelCounter(to: &state.snapshot, layer: layer, mode: resolvedMode, cause: cause)
            }
        }
#endif
        guard emitSignpost else { return }
        emitCancelEvent(
            layer: layer,
            mode: resolvedMode,
            workspaceID: resolvedWorkspaceID,
            runtime: resolvedRuntime,
            cause: cause,
            correlatedWith: token
        )
    }

#if DEBUG
    private static func applyCancelCounter(
        to snapshot: inout Snapshot,
        layer: CancelLayer,
        mode: BrowseMode,
        cause: CancelCause
    ) {
        snapshot.cancelByCause[cause.rawValue, default: 0] &+= 1
        switch layer {
        case .pageTask:
            snapshot.cancelPageTaskCount &+= 1
            if mode == .single { snapshot.cancelPageTaskSingleCount &+= 1 }
            if mode == .all { snapshot.cancelPageTaskAllCount &+= 1 }
        case .localWait:
            snapshot.cancelLocalWaitCount &+= 1
            if mode == .single { snapshot.cancelLocalWaitSingleCount &+= 1 }
            if mode == .all { snapshot.cancelLocalWaitAllCount &+= 1 }
        case .transport:
            snapshot.cancelTransportCount &+= 1
            if mode == .single { snapshot.cancelTransportSingleCount &+= 1 }
            if mode == .all { snapshot.cancelTransportAllCount &+= 1 }
        }
    }
#endif

    private static func resolveSignpostID(correlatedWith token: IntervalToken?) -> OSSignpostID {
        if let signpostID = token?.signpostID, signpostID != .null, signpostID != .invalid {
            return signpostID
        }
        return signposter.makeSignpostID()
    }

    private static func emitDeferredRPCFinalEvent(token: IntervalToken, outcome: RPCOutcome) {
        guard signposter.isEnabled,
              token.signpostID != .null,
              token.signpostID != .invalid else { return }
        let mode = (token.mode ?? .background).rawValue
        let runtime = (token.runtime?.isEmpty == false ? token.runtime : nil) ?? "unknown"
        let meta = "outcome=\(outcome.rawValue) runtime=\(runtime) mode=\(mode)"
        signposter.emitEvent(
            "workspace_session_rpc_final",
            id: token.signpostID,
            "\(meta, privacy: .public)"
        )
#if DEBUG
        if let observer = emittedEventObserverLock.withLock({ $0 }) {
            observer(EmittedSystemEventForTesting(
                name: "workspace_session_rpc_final",
                signpostRawID: token.signpostID.rawValue,
                metadata: meta
            ))
        }
#endif
    }

    private static func emitCancelEvent(
        layer: CancelLayer,
        mode: BrowseMode,
        workspaceID: String,
        runtime: String,
        cause: CancelCause,
        correlatedWith token: IntervalToken?
    ) {
        guard signposter.isEnabled else { return }
        let id = resolveSignpostID(correlatedWith: token)
        let meta = "layer=\(layer.rawValue) mode=\(mode.rawValue) runtime=\(runtime) cause=\(cause.rawValue)"
#if DEBUG
        signposter.emitEvent(
            "workspace_session_cancel",
            id: id,
            "workspaceID=\(workspaceID, privacy: .public) \(meta, privacy: .public)"
        )
        if let observer = emittedEventObserverLock.withLock({ $0 }) {
            observer(EmittedSystemEventForTesting(
                name: "workspace_session_cancel",
                signpostRawID: id.rawValue,
                metadata: meta
            ))
        }
#else
        signposter.emitEvent(
            "workspace_session_cancel",
            id: id,
            "workspaceID=\(workspaceID, privacy: .private) \(meta, privacy: .public)"
        )
#endif
    }

    static func end(_ token: IntervalToken?) {
        guard let token else { return }
        endInterval(token, workspaceID: "", publicMetadata: "")
    }

    @inline(__always)
    static func measureSync<T>(_ token: IntervalToken?, body: () throws -> T) rethrows -> T {
        defer { end(token) }
        return try body()
    }

    // MARK: - 底层配对与静态字面量分发（满足 Swift OSLog 常量名要求）

    private static func beginInterval(
        kind: IntervalKind,
        workspaceID: String,
        publicMetadata: String,
        emitSignpost: Bool,
        count: Bool,
        mode: BrowseMode? = nil,
        runtime: String? = nil,
        mutateCounter: (inout Snapshot) -> Void
    ) -> IntervalToken {
        let signpostID: OSSignpostID = emitSignpost ? signposter.makeSignpostID() : .null
        let state: OSSignpostIntervalState? = emitSignpost
            ? emitBegin(kind: kind, id: signpostID, workspaceID: workspaceID, meta: publicMetadata)
            : nil
#if DEBUG
        let beginUptimeNanoseconds: UInt64 = count ? DispatchTime.now().uptimeNanoseconds : 0
        let tokenID: UInt64 = count ? storage.withLock { store in
            let allocated = store.nextTokenID
            store.nextTokenID &+= 1
            store.activeTokens[allocated] = kind
            store.seenTokenIDs.insert(allocated)
            if emitSignpost && signpostID != .null && signpostID != .invalid {
                store.seenSignpostRawIDs.insert(signpostID.rawValue)
            }
            store.snapshot.intervalBeginCount &+= 1
            mutateCounter(&store.snapshot)
            return allocated
        } : 0
        let tracksCounter = count
#else
        let beginUptimeNanoseconds: UInt64 = 0
        let tokenID: UInt64 = 0
        let tracksCounter = false
        _ = count
        _ = mutateCounter
#endif
        return IntervalToken(
            tokenID: tokenID,
            signpostID: signpostID,
            kind: kind,
            state: state,
            tracksCounter: tracksCounter,
            beginUptimeNanoseconds: beginUptimeNanoseconds,
            mode: mode,
            runtime: runtime
        )
    }

    /// 返回值仅表示本次是否通过 `claimEnd()` 完成了该 token 的首次结束（与 DEBUG 计数轮有效性解耦）。
    @discardableResult
    private static func endInterval(
        _ token: IntervalToken,
        workspaceID: String,
        publicMetadata: String,
        mutateCounter: ((inout Snapshot) -> Void)? = nil
    ) -> Bool {
        // 幂等守卫：必须先于 `OSSignposter.endInterval` 与计数累加执行，
        // 防止对同一 `OSSignpostIntervalState` 二次 end 触发 `[Error] Interval already ended` 断言。
        guard token.claimEnd() else { return false }
        if let state = token.state {
            emitEnd(kind: token.kind, state: state, workspaceID: workspaceID, meta: publicMetadata)
        }
#if DEBUG
        if token.tracksCounter {
            let endUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            let elapsedMs: Double = token.beginUptimeNanoseconds > 0 && endUptimeNanoseconds >= token.beginUptimeNanoseconds
                ? Double(endUptimeNanoseconds - token.beginUptimeNanoseconds) / 1_000_000.0
                : 0
            storage.withLock { store in
                guard store.seenTokenIDs.contains(token.tokenID),
                      store.activeTokens.removeValue(forKey: token.tokenID) != nil else {
                    return
                }
                store.snapshot.intervalEndCount &+= 1
                if token.beginUptimeNanoseconds > 0 {
                    store.intervalDurationsMsByKind[token.kind, default: []].append(elapsedMs)
                }
                mutateCounter?(&store.snapshot)
            }
        }
#else
        _ = mutateCounter
#endif
        return true
    }

    private static func emitBegin(
        kind: IntervalKind,
        id: OSSignpostID,
        workspaceID: String,
        meta: String
    ) -> OSSignpostIntervalState {
#if DEBUG
        switch kind {
        case .pageAction:
            return signposter.beginInterval("workspace_page_action", id: id, "\(meta, privacy: .public)")
        case .pagerDrag:
            return signposter.beginInterval("workspace_pager_drag", id: id, "fromID=\(workspaceID, privacy: .public) \(meta, privacy: .public)")
        case .rootBody:
            return signposter.beginInterval("workspace_root_body", id: id, "\(meta, privacy: .public)")
        case .detailProjection:
            return signposter.beginInterval("workspace_detail_projection", id: id, "workspaceID=\(workspaceID, privacy: .public) \(meta, privacy: .public)")
        case .detailGrouping:
            return signposter.beginInterval("workspace_detail_grouping", id: id, "\(meta, privacy: .public)")
        case .sessionRefreshLogical:
            return signposter.beginInterval("workspace_session_refresh_logical", id: id, "workspaceID=\(workspaceID, privacy: .public) \(meta, privacy: .public)")
        case .sessionRefreshAttempt:
            return signposter.beginInterval("workspace_session_refresh_attempt", id: id, "workspaceID=\(workspaceID, privacy: .public) \(meta, privacy: .public)")
        case .sessionRPC:
            return signposter.beginInterval("workspace_session_rpc", id: id, "workspaceID=\(workspaceID, privacy: .public) \(meta, privacy: .public)")
        case .gitSummaryBatch:
            return signposter.beginInterval("workspace_git_summary_batch", id: id, "\(meta, privacy: .public)")
        case .indexRebuild:
            return signposter.beginInterval("session_store_index_rebuild", id: id, "\(meta, privacy: .public)")
        }
#else
        switch kind {
        case .pageAction:
            return signposter.beginInterval("workspace_page_action", id: id, "\(meta, privacy: .public)")
        case .pagerDrag:
            return signposter.beginInterval("workspace_pager_drag", id: id, "fromID=\(workspaceID, privacy: .private) \(meta, privacy: .public)")
        case .rootBody:
            return signposter.beginInterval("workspace_root_body", id: id, "\(meta, privacy: .public)")
        case .detailProjection:
            return signposter.beginInterval("workspace_detail_projection", id: id, "workspaceID=\(workspaceID, privacy: .private) \(meta, privacy: .public)")
        case .detailGrouping:
            return signposter.beginInterval("workspace_detail_grouping", id: id, "\(meta, privacy: .public)")
        case .sessionRefreshLogical:
            return signposter.beginInterval("workspace_session_refresh_logical", id: id, "workspaceID=\(workspaceID, privacy: .private) \(meta, privacy: .public)")
        case .sessionRefreshAttempt:
            return signposter.beginInterval("workspace_session_refresh_attempt", id: id, "workspaceID=\(workspaceID, privacy: .private) \(meta, privacy: .public)")
        case .sessionRPC:
            return signposter.beginInterval("workspace_session_rpc", id: id, "workspaceID=\(workspaceID, privacy: .private) \(meta, privacy: .public)")
        case .gitSummaryBatch:
            return signposter.beginInterval("workspace_git_summary_batch", id: id, "\(meta, privacy: .public)")
        case .indexRebuild:
            return signposter.beginInterval("session_store_index_rebuild", id: id, "\(meta, privacy: .public)")
        }
#endif
    }

    private static func emitEnd(
        kind: IntervalKind,
        state: OSSignpostIntervalState,
        workspaceID: String,
        meta: String
    ) {
#if DEBUG
        switch kind {
        case .pageAction:
            signposter.endInterval("workspace_page_action", state, "\(meta, privacy: .public)")
        case .pagerDrag:
            signposter.endInterval("workspace_pager_drag", state, "toID=\(workspaceID, privacy: .public) \(meta, privacy: .public)")
        case .rootBody:
            signposter.endInterval("workspace_root_body", state, "\(meta, privacy: .public)")
        case .detailProjection:
            signposter.endInterval("workspace_detail_projection", state, "\(meta, privacy: .public)")
        case .detailGrouping:
            signposter.endInterval("workspace_detail_grouping", state, "\(meta, privacy: .public)")
        case .sessionRefreshLogical:
            signposter.endInterval("workspace_session_refresh_logical", state, "\(meta, privacy: .public)")
        case .sessionRefreshAttempt:
            signposter.endInterval("workspace_session_refresh_attempt", state, "\(meta, privacy: .public)")
        case .sessionRPC:
            signposter.endInterval("workspace_session_rpc", state, "\(meta, privacy: .public)")
        case .gitSummaryBatch:
            signposter.endInterval("workspace_git_summary_batch", state, "\(meta, privacy: .public)")
        case .indexRebuild:
            signposter.endInterval("session_store_index_rebuild", state, "\(meta, privacy: .public)")
        }
#else
        switch kind {
        case .pageAction:
            signposter.endInterval("workspace_page_action", state, "\(meta, privacy: .public)")
        case .pagerDrag:
            signposter.endInterval("workspace_pager_drag", state, "toID=\(workspaceID, privacy: .private) \(meta, privacy: .public)")
        case .rootBody:
            signposter.endInterval("workspace_root_body", state, "\(meta, privacy: .public)")
        case .detailProjection:
            signposter.endInterval("workspace_detail_projection", state, "\(meta, privacy: .public)")
        case .detailGrouping:
            signposter.endInterval("workspace_detail_grouping", state, "\(meta, privacy: .public)")
        case .sessionRefreshLogical:
            signposter.endInterval("workspace_session_refresh_logical", state, "\(meta, privacy: .public)")
        case .sessionRefreshAttempt:
            signposter.endInterval("workspace_session_refresh_attempt", state, "\(meta, privacy: .public)")
        case .sessionRPC:
            signposter.endInterval("workspace_session_rpc", state, "\(meta, privacy: .public)")
        case .gitSummaryBatch:
            signposter.endInterval("workspace_git_summary_batch", state, "\(meta, privacy: .public)")
        case .indexRebuild:
            signposter.endInterval("session_store_index_rebuild", state, "\(meta, privacy: .public)")
        }
#endif
    }
}

/// 非发布引用盒子：在 `WorkspaceRootView` 内追踪当前拖动 interval 与滚动阶段，
/// **绝不**遵循 `@Observable` / `ObservableObject`，避免引入额外 SwiftUI 重绘。
@MainActor
final class WorkspacePagerDragSignpostTracker {
    /// 已松手（`.decelerating` / `.animating`）后 SwiftUI 未回传 `.idle` 时的观测收口阈值。
    nonisolated static let defaultSettleWatchdogDelayNanoseconds: UInt64 = 600_000_000
    /// `.tracking` / `.interacting` 期间完全无几何变化且无新相位事件时的极端兜底阈值（不截断正常长拖动）。
    nonisolated static let defaultInteractingWatchdogDelayNanoseconds: UInt64 = 8_000_000_000

    private struct ActiveDragCleanup: Sendable {
        var token: WorkspaceSwipeSignpost.IntervalToken?
        var lastSelectedID: String?
        var pagesCrossed = 0
        var watchdogTask: Task<Void, Never>?
    }

    private let settleWatchdogDelayNanoseconds: UInt64
    private let interactingWatchdogDelayNanoseconds: UInt64
    private let cleanupState = OSAllocatedUnfairLock(initialState: ActiveDragCleanup())

    private var activeToken: WorkspaceSwipeSignpost.IntervalToken?
    private var pagesCrossed = 0
    private var lastSelectedID: String?
    private var lastBrowseScope = ""
    private var closedByInteractingWatchdog = false
    private var lastActivityUptimeNanoseconds: UInt64 = 0
    private var watchdogTask: Task<Void, Never>?
    private var pendingTapWorkspaceID: String?
    private(set) var currentPhase: WorkspaceSwipeSignpost.ScrollPhaseTag = .idle

    init(
        settleWatchdogDelayNanoseconds: UInt64 = WorkspacePagerDragSignpostTracker.defaultSettleWatchdogDelayNanoseconds,
        interactingWatchdogDelayNanoseconds: UInt64 = WorkspacePagerDragSignpostTracker.defaultInteractingWatchdogDelayNanoseconds
    ) {
        self.settleWatchdogDelayNanoseconds = settleWatchdogDelayNanoseconds
        self.interactingWatchdogDelayNanoseconds = interactingWatchdogDelayNanoseconds
    }

    deinit {
        let pending = cleanupState.withLock { state -> ActiveDragCleanup in
            let copy = state
            state = ActiveDragCleanup()
            return copy
        }
        pending.watchdogTask?.cancel()
        if let token = pending.token {
            WorkspaceSwipeSignpost.endPagerDrag(
                token,
                toID: pending.lastSelectedID,
                pagesCrossed: pending.pagesCrossed
            )
        }
    }

    func markExplicitTap(id: String) {
        pendingTapWorkspaceID = id
    }

    func refreshReasonForSelection(_ workspaceID: String, isUserPaging: Bool) -> WorkspaceSwipeSignpost.RefreshReason {
        if pendingTapWorkspaceID == workspaceID {
            return .tap
        }
        if isUserPaging || activeToken != nil {
            return .swipe
        }
        return .initial
    }

    func handlePhaseChange(
        _ phase: WorkspaceSwipeSignpost.ScrollPhaseTag,
        selectedID: String?,
        browseScope: String
    ) {
        let previousPhase = currentPhase
        currentPhase = phase
        switch phase {
        case .tracking:
            closedByInteractingWatchdog = false
            // 新手势开始前若上一手势因缺失 `.idle` 仍处于活跃态，先成对结束旧 token 再 begin 新 token。
            if activeToken != nil {
                finishActiveDrag(toID: selectedID)
            }
            startDrag(fromID: selectedID, browseScope: browseScope)
        case .interacting:
            if activeToken != nil {
                if previousPhase == .decelerating || previousPhase == .animating {
                    finishActiveDrag(toID: selectedID)
                    startDrag(fromID: selectedID, browseScope: browseScope)
                } else {
                    lastBrowseScope = browseScope
                    lastActivityUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
                    if watchdogTask == nil {
                        restartWatchdog()
                    }
                }
            } else {
                closedByInteractingWatchdog = false
                startDrag(fromID: selectedID, browseScope: browseScope)
            }
        case .idle:
            closedByInteractingWatchdog = false
            finishActiveDrag(toID: selectedID)
        case .decelerating, .animating:
            if activeToken != nil {
                lastActivityUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
                // 从 `.tracking`/`.interacting` 切入松手减速阶段时重建看门狗，使阈值立刻收敛到较短的 settle 窗口。
                if previousPhase == .tracking || previousPhase == .interacting || watchdogTask == nil {
                    restartWatchdog()
                }
            } else if closedByInteractingWatchdog {
                // 长按兜底收口后手指直接甩出进入减速：补开新 interval 并按较短 settle 窗口成对收口。
                closedByInteractingWatchdog = false
                startDrag(fromID: selectedID ?? lastSelectedID, browseScope: browseScope)
            }
        }
    }

    /// 仅在存在活跃拖动 token（或刚被极端静止看门狗兜底收口）时更新时间戳 / 恢复补开；
    /// 埋点关闭时 `activeToken == nil && !closedByInteractingWatchdog`，零开销返回。
    func recordGeometryChanged(selectedID: String?) {
        if activeToken == nil {
            guard closedByInteractingWatchdog else { return }
            closedByInteractingWatchdog = false
            startDrag(fromID: selectedID ?? lastSelectedID, browseScope: lastBrowseScope)
            return
        }
        lastActivityUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        if let selectedID, lastSelectedID == nil {
            lastSelectedID = selectedID
            syncCleanupState()
        }
    }

    @discardableResult
    func recordSelectionChange(
        previousID: String?,
        nextID: String?,
        isExplicitTap: Bool,
        isUserPaging: Bool
    ) -> WorkspaceSwipeSignpost.SelectionSource {
        if activeToken != nil, nextID != lastSelectedID {
            pagesCrossed &+= 1
            lastSelectedID = nextID
            lastActivityUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            syncCleanupState()
        }
        let tapped = nextID != nil && (isExplicitTap || pendingTapWorkspaceID == nextID)
        if !tapped {
            pendingTapWorkspaceID = nil
        }
        let source: WorkspaceSwipeSignpost.SelectionSource
        if tapped {
            source = .tap
        } else if isUserPaging || activeToken != nil {
            source = .swipe
        } else {
            source = .restore
        }
        WorkspaceSwipeSignpost.recordSelectionCommit(
            previousID: previousID,
            nextID: nextID,
            source: source,
            scrollPhase: currentPhase
        )
        return source
    }

    func consumePendingTap(ifMatching workspaceID: String) {
        if pendingTapWorkspaceID == workspaceID {
            pendingTapWorkspaceID = nil
        }
    }

    func endIfActive(selectedID: String?) {
        closedByInteractingWatchdog = false
        currentPhase = .idle
        finishActiveDrag(toID: selectedID)
    }

    private func startDrag(fromID: String?, browseScope: String) {
        pagesCrossed = 0
        lastSelectedID = fromID
        lastBrowseScope = browseScope
        let token = WorkspaceSwipeSignpost.beginPagerDrag(
            fromID: fromID,
            browseScope: browseScope
        )
        activeToken = token
        guard token != nil else {
            if let existingTask = watchdogTask {
                watchdogTask = nil
                existingTask.cancel()
                syncCleanupState()
            }
            return
        }
        lastActivityUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        restartWatchdog()
    }

    private func finishActiveDrag(toID: String?) {
        guard activeToken != nil || watchdogTask != nil else { return }
        let task = watchdogTask
        watchdogTask = nil
        let token = activeToken
        let crossed = pagesCrossed
        let fallbackID = lastSelectedID
        activeToken = nil
        pagesCrossed = 0
        syncCleanupState()
        task?.cancel()
        if let token {
            WorkspaceSwipeSignpost.endPagerDrag(token, toID: toID ?? fallbackID, pagesCrossed: crossed)
        }
    }

    private func restartWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = nil
        guard let token = activeToken else {
            syncCleanupState()
            return
        }
        let watchedTokenID = ObjectIdentifier(token)
        // `await Task.sleep` 挂起期间绝不持有 `self` 强引用，确保视图销毁时 `deinit` 可立即触发并取消看门狗。
        let task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let remaining = self?.nextWatchdogSleepNanoseconds(for: watchedTokenID) else {
                    return
                }
                if remaining == 0 {
                    self?.endIfActiveIfMatching(watchedTokenID)
                    return
                }
                do {
                    try await Task.sleep(nanoseconds: remaining)
                } catch {
                    return
                }
            }
        }
        watchdogTask = task
        syncCleanupState()
    }

    private func nextWatchdogSleepNanoseconds(for watchedTokenID: ObjectIdentifier) -> UInt64? {
        guard let currentToken = activeToken,
              ObjectIdentifier(currentToken) == watchedTokenID else {
            return nil
        }
        let threshold = activeWatchdogThresholdNanoseconds()
        guard threshold > 0 else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now >= lastActivityUptimeNanoseconds
            ? (now - lastActivityUptimeNanoseconds)
            : 0
        if elapsed >= threshold {
            return 0
        }
        return threshold - elapsed
    }

    private func endIfActiveIfMatching(_ watchedTokenID: ObjectIdentifier) {
        guard let currentToken = activeToken,
              ObjectIdentifier(currentToken) == watchedTokenID else {
            return
        }
        let wasInteracting = currentPhase == .tracking || currentPhase == .interacting
        finishActiveDrag(toID: lastSelectedID)
        if wasInteracting {
            // 保留手势未收到 `.idle` 的事实：若同一手势随后恢复移动，可补开新 interval 并继续成对收口。
            closedByInteractingWatchdog = true
        } else {
            closedByInteractingWatchdog = false
            currentPhase = .idle
        }
    }

    private func activeWatchdogThresholdNanoseconds() -> UInt64 {
        switch currentPhase {
        case .decelerating, .animating, .idle:
            return settleWatchdogDelayNanoseconds
        case .tracking, .interacting:
            return interactingWatchdogDelayNanoseconds
        }
    }

    private func syncCleanupState() {
        let snapshot = ActiveDragCleanup(
            token: activeToken,
            lastSelectedID: lastSelectedID,
            pagesCrossed: pagesCrossed,
            watchdogTask: watchdogTask
        )
        cleanupState.withLock { $0 = snapshot }
    }
}
