import Foundation

/// 旁观态电脑端会话增量同步的节流、预算与退避参数（跨 AGY / Claude / Codex 统一）。
struct ExternalSessionLiveSyncConfiguration: Equatable, Sendable {
    /// 事件驱动自动同步的最小间隔（>= 4.0s），避免叠加首屏加载或 released 终态对齐时撞 6 次/15s 预算。
    var minEventSyncIntervalNanoseconds: UInt64 = 4_000_000_000
    /// 网关 15s 历史滑窗内自动同步的硬上限（<= 4 次），留出 >= 2 次余量给首屏加载与 released 对齐。
    var maxAutoSyncsPerBudgetWindow: Int = 4
    var budgetWindowSeconds: TimeInterval = 15.0
    /// 旧版主机无 `transcriptRevision` 时，busy 态受控轮询起始间隔与无变化退避阶梯。
    var legacyBusyBackoffStepsNanoseconds: [UInt64] = [
        4_500_000_000,
        6_500_000_000,
        9_000_000_000,
        12_000_000_000,
    ]
    /// 弱网或短暂错误静默退避阶梯，绝不弹红色错误横幅打断阅读。
    var transientErrorBackoffStepsNanoseconds: [UInt64] = [
        5_000_000_000,
        8_000_000_000,
        12_000_000_000,
        15_000_000_000,
    ]
    /// 服务端 `history_budget_limited` 未带 `retryAfterMs` 时的默认退避时长。
    var defaultRateLimitBackoffNanoseconds: UInt64 = 15_000_000_000
    /// 跨轮缺口回补时单次同步最多沿 `previousCursor` 向前追补的页数（网关 continuation 不消耗非续页次数上限）。
    var maxTurnBackfillPages: Int = 5
    /// 跨轮回补每页请求的 turn 数量上限（`<= 10` 时服务端按精确 turn 数返回）。
    var turnBackfillPageLimit: Int = 4
    /// 单轮 `thread/items/list` 沿 continuation 连续拉取的最大页数（默认 50 items/页 × 20 页 = 1000 items）。
    var maxItemContinuationPagesPerTurn: Int = 20

    init(
        minEventSyncIntervalNanoseconds: UInt64 = 4_000_000_000,
        maxAutoSyncsPerBudgetWindow: Int = 4,
        budgetWindowSeconds: TimeInterval = 15.0,
        legacyBusyBackoffStepsNanoseconds: [UInt64] = [
            4_500_000_000,
            6_500_000_000,
            9_000_000_000,
            12_000_000_000,
        ],
        transientErrorBackoffStepsNanoseconds: [UInt64] = [
            5_000_000_000,
            8_000_000_000,
            12_000_000_000,
            15_000_000_000,
        ],
        defaultRateLimitBackoffNanoseconds: UInt64 = 15_000_000_000,
        maxTurnBackfillPages: Int = 5,
        turnBackfillPageLimit: Int = 4,
        maxItemContinuationPagesPerTurn: Int = 20
    ) {
        self.minEventSyncIntervalNanoseconds = minEventSyncIntervalNanoseconds
        self.maxAutoSyncsPerBudgetWindow = maxAutoSyncsPerBudgetWindow
        self.budgetWindowSeconds = budgetWindowSeconds
        self.legacyBusyBackoffStepsNanoseconds = legacyBusyBackoffStepsNanoseconds
        self.transientErrorBackoffStepsNanoseconds = transientErrorBackoffStepsNanoseconds
        self.defaultRateLimitBackoffNanoseconds = defaultRateLimitBackoffNanoseconds
        self.maxTurnBackfillPages = maxTurnBackfillPages
        self.turnBackfillPageLimit = turnBackfillPageLimit
        self.maxItemContinuationPagesPerTurn = maxItemContinuationPagesPerTurn
    }
}

struct ExternalSessionLiveSyncTracker {
    let sessionID: SessionID
    let hostScope: HostScope
    var generation: UInt64
    var inFlightTask: Task<Void, Never>?
    var scheduledTask: Task<Void, Never>?
    var hasPendingEventSync = false
    var pendingTranscriptRevision: String?
    var lastSyncedTranscriptRevision: String?
    var lastObservedLatestTurnID: TurnID?
    var observedServerDrivenSync = false
    var autoSyncTimestamps: [Date] = []
    var backoffUntil: Date?
    var consecutiveNoChangeCount = 0
    var consecutiveFailureCount = 0
    var paginatedHistoryUnavailable = false
}

/// AGY 的重放环可能带回同一轮占用期间的多次释放状态。列表应用释放后会清空行内
/// externalSyncState，所以在当前选择的租约上单独保留最后一次对账的版本。
@MainActor
final class AgyReleaseAlignment {
    let lease: HostSessionLease
    var latest: ExternalSessionSyncState?
    var completed: ExternalSessionSyncState?
    // 旧主机可能只解除占用而不带 externalSyncState。nil 不能用来判断是否有待处理的释放。
    var needsResume = false
    // 两次读取都超时后，系统才可能报告离线。只在下一次暂停并恢复后补读，
    // 不让普通的在线状态刷新重新打开已经耗尽的重试窗口。
    var retryAfterSuspension = false
    var nextRead = Date.distantPast
    var reconnect = false

    init(lease: HostSessionLease) { self.lease = lease }
}

struct ExternalSessionLiveSyncRuntimeState {
    var agyRelease: AgyReleaseAlignment?
    // 读限额归属于电脑和会话，轮询和释放对账轮流持有读取权，两者共用截止时间。
    var agyReadLimit: (lease: HostSessionLease, until: Date)?
    var configuration = ExternalSessionLiveSyncConfiguration()
    var nowProvider: () -> Date = { Date() }
    var generationCounter: UInt64 = 0
    var trackersBySessionID: [SessionID: ExternalSessionLiveSyncTracker] = [:]
    var releaseTasksBySessionID: [SessionID: Task<Void, Never>] = [:]
}

extension SessionStore {
    /// 当前是否允许对该会话运行旁观态自动增量同步：
    /// 必须 App 前台活跃、在线、凭证有效、当前停留在目标会话页、被电脑端占用且本机未持活跃可写 Socket。
    func isEligibleForExternalLiveSync(
        session: AgentSession,
        hostScope: HostScope
    ) -> Bool {
        guard appStore.activeHostScope == hostScope,
              appStore.isConfigured,
              connectionTermination == nil,
              !appStore.requiresRePairing,
              !isAppInBackground,
              !isNetworkUnavailable,
              selectedSessionID == session.id,
              !session.isLocalDraft,
              session.cwdMissing != true,
              (session.isExternallyHeldOnComputer || hasActiveWriterConflict(sessionID: session.id))
        else {
            return false
        }
        // AGY / Claude 外部持有会话会复用只读 `thread/resume` 订阅接收 `transcript_growth` 推送，
        // 但不会推送外部进程的流式正文，因此仍需增量同步；Codex 共享模式一旦连上本机可写 Socket
        // 则走原生事件流，不再额外增量拉取。
        if session.isHeldOnComputer {
            return true
        }
        let hasLiveSocket = connectedSessionID == session.id
            && connectedHostScope == hostScope
            && webSocketStatus == .connected
        // 空闲退订后仍保留消息通道；确认桌面接管时，这条通道已不再推送当前线程的正文。
        return !hasLiveSocket || hasActiveWriterConflict(sessionID: session.id)
    }

    func hasActiveExternalLiveSync(sessionID: SessionID) -> Bool {
        guard let tracker = externalLiveSyncState.trackersBySessionID[sessionID] else {
            return false
        }
        return tracker.inFlightTask != nil || tracker.scheduledTask != nil
    }

    func stopExternalLiveSync(sessionID: SessionID) {
        if externalLiveSyncState.agyRelease?.lease.sessionID == sessionID {
            externalLiveSyncState.agyRelease = nil
        }
        stopExternalPolling(sessionID: sessionID)
        externalLiveSyncState.releaseTasksBySessionID.removeValue(forKey: sessionID)?.cancel()
    }

    private func stopExternalPolling(sessionID: SessionID) {
        if let tracker = externalLiveSyncState.trackersBySessionID.removeValue(forKey: sessionID) {
            tracker.inFlightTask?.cancel()
            tracker.scheduledTask?.cancel()
        }
    }

    func stopPollingPreservingAgyRelease(sessionID: SessionID, hostScope: HostScope) {
        if externalLiveSyncState.agyRelease?.lease == HostSessionLease(hostScope: hostScope, sessionID: sessionID) {
            stopExternalPolling(sessionID: sessionID)
        } else {
            stopExternalLiveSync(sessionID: sessionID)
        }
    }

    private var canRetainExternalSyncState: Bool {
        connectionTermination == nil && !appStore.requiresRePairing &&
            (appStore.isConfigured || (appStore.isCredentialMemorySuspended && appStore.canEnterWorkbench))
    }

    private func agyReadDeadline(for lease: HostSessionLease) -> Date? {
        guard let limit = externalLiveSyncState.agyReadLimit, limit.lease == lease else { return nil }
        return limit.until
    }

    private func rememberAgyReadLimit(_ deadline: Date, for lease: HostSessionLease) {
        guard selectedSessionID == lease.sessionID, appStore.activeHostScope == lease.hostScope,
              sessionsByID[lease.sessionID]?.runtimeProvider == "agy", canRetainExternalSyncState else { return }
        externalLiveSyncState.agyReadLimit = (lease, max(agyReadDeadline(for: lease) ?? .distantPast, deadline))
    }

    func stopExternalLiveSync(exceptSessionID retainedSessionID: SessionID?) {
        if let limit = externalLiveSyncState.agyReadLimit,
           limit.lease.sessionID != retainedSessionID || limit.lease.hostScope != appStore.activeHostScope {
            externalLiveSyncState.agyReadLimit = nil
        }
        if let alignment = externalLiveSyncState.agyRelease, alignment.lease.sessionID != retainedSessionID {
            stopExternalLiveSync(sessionID: alignment.lease.sessionID)
        }
        let staleTrackerIDs = externalLiveSyncState.trackersBySessionID.keys.filter { $0 != retainedSessionID }
        for id in staleTrackerIDs {
            if let tracker = externalLiveSyncState.trackersBySessionID.removeValue(forKey: id) {
                tracker.inFlightTask?.cancel()
                tracker.scheduledTask?.cancel()
            }
        }
        let staleReleaseIDs = externalLiveSyncState.releaseTasksBySessionID.keys.filter { $0 != retainedSessionID }
        for id in staleReleaseIDs {
            externalLiveSyncState.releaseTasksBySessionID.removeValue(forKey: id)?.cancel()
        }
    }

    /// 暂时离线或进入后台时取消在途操作。只有同一台电脑上仍选中的会话保留
    /// 释放版本、限流截止时间和未完成的读取。旧任务不能继续修改新的对账状态。
    func suspendExternalLiveSync() {
        let prior = externalLiveSyncState.agyRelease
        let limit = externalLiveSyncState.agyReadLimit
        let pending = prior.map { state in
            state.needsResume || state.retryAfterSuspension
                || externalLiveSyncState.releaseTasksBySessionID[state.lease.sessionID] != nil
        } ?? false
        stopAllExternalLiveSync()
        guard canRetainExternalSyncState, let sessionID = selectedSessionID,
              let session = sessionsByID[sessionID], session.runtimeProvider == "agy" else { return }
        let lease = HostSessionLease(hostScope: appStore.activeHostScope, sessionID: sessionID)
        if limit?.lease == lease { externalLiveSyncState.agyReadLimit = limit }
        guard let prior, prior.lease == lease, !session.isExternallyHeldOnComputer else { return }
        let paused = AgyReleaseAlignment(lease: prior.lease)
        paused.completed = prior.completed
        paused.nextRead = prior.nextRead
        paused.latest = prior.latest
        paused.needsResume = pending
        paused.reconnect = pending && prior.reconnect
        externalLiveSyncState.agyRelease = paused
    }

    func stopAllExternalLiveSync() {
        externalLiveSyncState.agyReadLimit = nil
        externalLiveSyncState.agyRelease = nil
        for tracker in externalLiveSyncState.trackersBySessionID.values {
            tracker.inFlightTask?.cancel()
            tracker.scheduledTask?.cancel()
        }
        externalLiveSyncState.trackersBySessionID.removeAll()
        for task in externalLiveSyncState.releaseTasksBySessionID.values {
            task.cancel()
        }
        externalLiveSyncState.releaseTasksBySessionID.removeAll()
    }

    /// 切会话、回前台、网络恢复或进入 writer 冲突态后，对齐当前选中会话的旁观同步状态。
    func reconcileExternalLiveSyncForSelectedSession(triggerImmediateIfBusy: Bool = false) {
        stopExternalLiveSync(exceptSessionID: selectedSessionID)
        guard let sessionID = selectedSessionID,
              let session = sessionsByID[sessionID]
        else {
            return
        }
        let hostScope = appStore.activeHostScope
        guard isEligibleForExternalLiveSync(session: session, hostScope: hostScope) else {
            stopPollingPreservingAgyRelease(sessionID: sessionID, hostScope: hostScope)
            if appStore.isConfigured, !isAppInBackground, !isNetworkUnavailable, session.runtimeProvider == "agy",
               !session.isExternallyHeldOnComputer,
               let pending = externalLiveSyncState.agyRelease, pending.needsResume {
                handleExternalSessionReleased(
                    sessionID: sessionID, previous: nil, updated: session,
                    signal: pending.latest, hadWriterConflict: false, hostScope: hostScope
                )
            }
            return
        }
        var tracker = ensureExternalLiveSyncTracker(sessionID: sessionID, hostScope: hostScope)
        let incomingRevision = session.externalSyncState?.transcriptRevision
        if session.externalSyncState?.supportsServerDrivenSync == true {
            tracker.observedServerDrivenSync = true
        }
        externalLiveSyncState.trackersBySessionID[sessionID] = tracker

        guard session.isExternallyRunningOnComputer else {
            // 空闲或等待态不启动轮询定时器；仅保留已有待处理的单次事件收敛。
            if !tracker.hasPendingEventSync {
                externalLiveSyncState.trackersBySessionID[sessionID]?.scheduledTask?.cancel()
                externalLiveSyncState.trackersBySessionID[sessionID]?.scheduledTask = nil
            }
            return
        }

        if triggerImmediateIfBusy
            || (incomingRevision != nil && incomingRevision != tracker.lastSyncedTranscriptRevision) {
            requestEventDrivenExternalSync(sessionID: sessionID, targetRevision: incomingRevision)
        } else if !tracker.observedServerDrivenSync {
            scheduleNextLegacyBusyPollIfNeeded(sessionID: sessionID)
        }
    }

    /// 处理来自 `thread/status/changed`（经 live index 或前台 WS 事件链路）的电脑端状态变化。
    func handleExternalSessionStatusUpdate(
        sessionID: SessionID,
        previous: AgentSession?,
        updated: AgentSession,
        syncState: ExternalSessionSyncState?
    ) {
        let hostScope = appStore.activeHostScope
        let hadWriterConflict = hasActiveWriterConflict(sessionID: sessionID)
        let wasHeld = previous?.isExternallyHeldOnComputer == true || hadWriterConflict
        let isNowHeld = updated.isExternallyHeldOnComputer
        if isNowHeld, externalLiveSyncState.agyRelease?.lease.sessionID == sessionID {
            stopExternalLiveSync(sessionID: sessionID)
        }
        let isExplicitRelease = syncState?.lastSyncReason == .released
        let didRelease = (isExplicitRelease && !isNowHeld) || (wasHeld && !isNowHeld)

        if didRelease {
            handleExternalSessionReleased(
                sessionID: sessionID,
                previous: previous,
                updated: updated,
                signal: syncState,
                hadWriterConflict: hadWriterConflict,
                hostScope: hostScope
            )
            return
        }

        guard isEligibleForExternalLiveSync(session: updated, hostScope: hostScope) else {
            stopPollingPreservingAgyRelease(sessionID: sessionID, hostScope: hostScope)
            return
        }

        var tracker = ensureExternalLiveSyncTracker(sessionID: sessionID, hostScope: hostScope)
        let effectiveSyncState = syncState ?? updated.externalSyncState
        let incomingRevision = effectiveSyncState?.transcriptRevision
        if effectiveSyncState?.supportsServerDrivenSync == true {
            tracker.observedServerDrivenSync = true
        }
        externalLiveSyncState.trackersBySessionID[sessionID] = tracker

        let previousActivity = previous?.effectiveExternalActivity
        let currentActivity = updated.effectiveExternalActivity
        let hasNewRevision = incomingRevision != nil
            && incomingRevision != tracker.lastSyncedTranscriptRevision
            && incomingRevision != tracker.pendingTranscriptRevision
        let isTranscriptGrowth = syncState?.lastSyncReason == .transcriptGrowth
        let leftWorkingToIdle = (previousActivity == .busy || previousActivity == .waiting)
            && currentActivity == .idle
        let enteredWaitingFromBusy = previousActivity == .busy && currentActivity == .waiting

        if isTranscriptGrowth || hasNewRevision || leftWorkingToIdle || enteredWaitingFromBusy {
            requestEventDrivenExternalSync(sessionID: sessionID, targetRevision: incomingRevision)
            return
        }

        if currentActivity == .busy {
            if !tracker.observedServerDrivenSync {
                scheduleNextLegacyBusyPollIfNeeded(sessionID: sessionID)
            }
        } else if !tracker.hasPendingEventSync {
            externalLiveSyncState.trackersBySessionID[sessionID]?.scheduledTask?.cancel()
            externalLiveSyncState.trackersBySessionID[sessionID]?.scheduledTask = nil
        }
    }

    /// 电脑释放会话后做一次终态增量对齐，恢复普通输入框。
    private func handleExternalSessionReleased(
        sessionID: SessionID,
        previous: AgentSession?,
        updated: AgentSession,
        signal: ExternalSessionSyncState?,
        hadWriterConflict: Bool,
        hostScope: HostScope
    ) {
        if hadWriterConflict || updated.writerHeldElsewhere == false {
            if hadWriterConflict {
                setActiveWriterConflict(false, sessionID: sessionID)
            }
            if selectedSessionID == sessionID, errorMessageOrigin == .writerConflict {
                setErrorMessage(nil)
            }
            if webSocketStatusLease == HostSessionLease(hostScope: hostScope, sessionID: sessionID),
               case .failed = webSocketStatus {
                setWebSocketStatus(.disconnected)
            }
        }
        let tracker = externalLiveSyncState.trackersBySessionID[sessionID].flatMap {
            $0.hostScope == hostScope ? $0 : nil
        }
        let hadUnavailablePagination = tracker?.paginatedHistoryUnavailable == true
        let lease = HostSessionLease(hostScope: hostScope, sessionID: sessionID)
        let existingBackoffUntil = [tracker?.backoffUntil, agyReadDeadline(for: lease)].compactMap { $0 }.max()
        stopPollingPreservingAgyRelease(sessionID: sessionID, hostScope: hostScope)

        guard selectedSessionID == sessionID,
              appStore.activeHostScope == hostScope,
              canRetainExternalSyncState
        else {
            return
        }

        let shouldReconnectForClaudeOrAgy = previous?.isHeldOnComputer == true
            && updated.allowsDirectInput
            && !updated.isExternallyHeldOnComputer
            && !updated.isWriterHeldElsewhere

        let alignment: AgyReleaseAlignment?
        if updated.runtimeProvider == "agy" {
            let state = externalLiveSyncState.agyRelease.flatMap { $0.lease == lease ? $0 : nil }
                ?? AgyReleaseAlignment(lease: lease)
            state.reconnect = state.reconnect || shouldReconnectForClaudeOrAgy
            if let existingBackoffUntil {
                state.nextRead = max(state.nextRead, existingBackoffUntil)
            }
            state.needsResume = isAppInBackground || isNetworkUnavailable || !appStore.isConfigured
            state.latest = signal
            state.retryAfterSuspension = false
            externalLiveSyncState.agyRelease = state
            if state.needsResume || externalLiveSyncState.releaseTasksBySessionID[sessionID] != nil { return }
            if previous?.isExternallyHeldOnComputer != true, !hadWriterConflict,
               let signal, signal == state.completed,
               signal.transcriptRevision != nil || signal.transcriptUpdatedAt != nil {
                return
            }
            alignment = state
        } else {
            guard appStore.isConfigured, !isAppInBackground, !isNetworkUnavailable else { return }
            alignment = nil
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.externalLiveSyncState.releaseTasksBySessionID.removeValue(forKey: sessionID)
                }
            }
            guard !Task.isCancelled else { return }
            if let existingBackoffUntil, alignment == nil || hadUnavailablePagination {
                let remaining = existingBackoffUntil.timeIntervalSince(self.externalLiveSyncState.nowProvider())
                if remaining > 0 {
                    let delayNs = UInt64(min(remaining, 15.0) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard !Task.isCancelled else { return }
                }
            }
            guard self.selectedSessionID == sessionID,
                  self.appStore.isConfigured, self.appStore.activeHostScope == hostScope,
                  !self.isAppInBackground,
                  !self.isNetworkUnavailable,
                  self.connectionTermination == nil,
                  !self.appStore.requiresRePairing
            else {
                return
            }

            if hadUnavailablePagination {
                if let latest = self.sessionsByID[sessionID] {
                    _ = await self.loadHistory(
                        for: latest,
                        quiet: true,
                        loadMode: .full,
                        force: true,
                        reason: .automatic
                    )
                }
            } else if let alignment {
                await self.alignAgyRelease(alignment)
            } else {
                await self.performReleaseAlignmentSync(sessionID: sessionID, hostScope: hostScope)
            }

            guard !Task.isCancelled,
                  self.selectedSessionID == sessionID,
                  self.appStore.isConfigured, self.appStore.activeHostScope == hostScope,
                  !self.isAppInBackground,
                  !self.isNetworkUnavailable,
                  self.connectionTermination == nil, !self.appStore.requiresRePairing,
                  let latest = self.sessionsByID[sessionID],
                  self.canControlSession(latest)
            else {
                return
            }
            let shouldReconnect = alignment?.reconnect ?? shouldReconnectForClaudeOrAgy
            alignment?.reconnect = false
            if shouldReconnect, self.connectedSessionID != sessionID {
                self.connectWebSocket(latest, replayBufferedEvents: false, allowNonRunning: true)
            }
        }
        externalLiveSyncState.releaseTasksBySessionID[sessionID] = task
    }

    /// 同一时间只读一次。等待期间若有新版本，只补最新版本，沿用旁观同步间隔及网关退避。
    private func alignAgyRelease(_ state: AgyReleaseAlignment) async {
        let lease = state.lease
        let minimum = externalLiveSyncState.configuration.minEventSyncIntervalNanoseconds
        var retried = false
        while !Task.isCancelled {
            let delay = state.nextRead.timeIntervalSince(externalLiveSyncState.nowProvider())
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard externalLiveSyncState.agyRelease === state, appStore.isConfigured,
                  appStore.activeHostScope == lease.hostScope,
                  selectedSessionID == lease.sessionID, !isAppInBackground, !isNetworkUnavailable,
                  connectionTermination == nil, !appStore.requiresRePairing,
                  sessionsByID[lease.sessionID]?.isExternallyHeldOnComputer == false else { return }
            let requested = state.latest
            let outcome = await performReleaseAlignmentSync(
                sessionID: lease.sessionID,
                hostScope: lease.hostScope,
                transientReadDelay: externalLiveSyncState.configuration.transientErrorBackoffStepsNanoseconds.first
            )
            guard !Task.isCancelled, externalLiveSyncState.agyRelease === state else { return }
            var interval = minimum
            switch outcome {
            case .complete:
                state.completed = requested
            case .retry(let backoff):
                interval = max(minimum, backoff ?? minimum)
            }
            state.nextRead = externalLiveSyncState.nowProvider().addingTimeInterval(Double(interval) / 1_000_000_000)
            if case .retry(.some) = outcome {
                rememberAgyReadLimit(state.nextRead, for: lease)
            }
            if requested == state.latest {
                guard case .retry(.some) = outcome else { return }
                if retried {
                    state.retryAfterSuspension = true
                    return
                }
                retried = true
            } else {
                retried = false
            }
        }
    }

    private func ensureExternalLiveSyncTracker(
        sessionID: SessionID,
        hostScope: HostScope
    ) -> ExternalSessionLiveSyncTracker {
        if let existing = externalLiveSyncState.trackersBySessionID[sessionID],
           existing.hostScope == hostScope {
            return existing
        }
        if let stale = externalLiveSyncState.trackersBySessionID.removeValue(forKey: sessionID) {
            stale.inFlightTask?.cancel()
            stale.scheduledTask?.cancel()
        }
        externalLiveSyncState.generationCounter &+= 1
        let tracker = ExternalSessionLiveSyncTracker(
            sessionID: sessionID,
            hostScope: hostScope,
            generation: externalLiveSyncState.generationCounter
        )
        externalLiveSyncState.trackersBySessionID[sessionID] = tracker
        return tracker
    }

    func refreshDesktopQueueHistory(for lease: HostSessionLease) {
        guard desktopQueueLease == lease else { return }
        _ = ensureExternalLiveSyncTracker(sessionID: lease.sessionID, hostScope: lease.hostScope)
        requestEventDrivenExternalSync(sessionID: lease.sessionID, targetRevision: nil)
    }

    private func requestEventDrivenExternalSync(
        sessionID: SessionID,
        targetRevision: String?
    ) {
        guard var tracker = externalLiveSyncState.trackersBySessionID[sessionID],
              !tracker.paginatedHistoryUnavailable
        else {
            return
        }
        tracker.hasPendingEventSync = true
        if let targetRevision {
            tracker.pendingTranscriptRevision = targetRevision
        }
        externalLiveSyncState.trackersBySessionID[sessionID] = tracker

        if tracker.inFlightTask != nil {
            // 已有在途同步：单飞合并，等当前同步返回后再按节流窗口执行一次。
            return
        }
        scheduleExternalSyncRun(sessionID: sessionID, minimumDelayNanoseconds: 0)
    }

    private func scheduleNextLegacyBusyPollIfNeeded(sessionID: SessionID) {
        guard let session = sessionsByID[sessionID],
              let tracker = externalLiveSyncState.trackersBySessionID[sessionID],
              isEligibleForExternalLiveSync(session: session, hostScope: tracker.hostScope),
              !tracker.observedServerDrivenSync,
              !tracker.paginatedHistoryUnavailable,
              session.isExternallyRunningOnComputer,
              tracker.inFlightTask == nil,
              tracker.scheduledTask == nil
        else {
            return
        }
        let steps = externalLiveSyncState.configuration.legacyBusyBackoffStepsNanoseconds
        let fallbackDelay: UInt64 = 4_500_000_000
        let delay = steps.isEmpty
            ? fallbackDelay
            : steps[min(tracker.consecutiveNoChangeCount, steps.count - 1)]
        scheduleExternalSyncRun(sessionID: sessionID, minimumDelayNanoseconds: delay)
    }

    private func scheduleExternalSyncRun(
        sessionID: SessionID,
        minimumDelayNanoseconds: UInt64
    ) {
        guard var tracker = externalLiveSyncState.trackersBySessionID[sessionID] else {
            return
        }
        let now = externalLiveSyncState.nowProvider()
        let budgetDelay = nextAllowedAutoSyncDelayNanoseconds(for: &tracker, now: now)
        let effectiveDelay = max(minimumDelayNanoseconds, budgetDelay)
        tracker.scheduledTask?.cancel()
        let generation = tracker.generation
        let hostScope = tracker.hostScope
        if effectiveDelay == 0 {
            tracker.scheduledTask = nil
            externalLiveSyncState.trackersBySessionID[sessionID] = tracker
            startExternalSyncInFlight(sessionID: sessionID, generation: generation, hostScope: hostScope)
            return
        }
        tracker.scheduledTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: effectiveDelay)
                try Task.checkCancellation()
            } catch {
                return
            }
            guard let self,
                  var current = self.externalLiveSyncState.trackersBySessionID[sessionID],
                  current.generation == generation
            else {
                return
            }
            current.scheduledTask = nil
            self.externalLiveSyncState.trackersBySessionID[sessionID] = current
            self.startExternalSyncInFlight(sessionID: sessionID, generation: generation, hostScope: hostScope)
        }
        externalLiveSyncState.trackersBySessionID[sessionID] = tracker
    }

    private func startExternalSyncInFlight(
        sessionID: SessionID,
        generation: UInt64,
        hostScope: HostScope
    ) {
        guard var tracker = externalLiveSyncState.trackersBySessionID[sessionID],
              tracker.generation == generation,
              tracker.inFlightTask == nil,
              let session = sessionsByID[sessionID],
              isEligibleForExternalLiveSync(session: session, hostScope: hostScope)
        else {
            return
        }
        let now = externalLiveSyncState.nowProvider()
        let remainingDelay = nextAllowedAutoSyncDelayNanoseconds(for: &tracker, now: now)
        if remainingDelay > 0 {
            externalLiveSyncState.trackersBySessionID[sessionID] = tracker
            scheduleExternalSyncRun(sessionID: sessionID, minimumDelayNanoseconds: remainingDelay)
            return
        }

        let targetRevision = tracker.pendingTranscriptRevision ?? session.externalSyncState?.transcriptRevision
        tracker.hasPendingEventSync = false
        tracker.pendingTranscriptRevision = nil
        tracker.autoSyncTimestamps.append(now)
        tracker.inFlightTask = Task { @MainActor [weak self] in
            await self?.runExternalIncrementalSync(
                sessionID: sessionID,
                generation: generation,
                hostScope: hostScope,
                targetRevision: targetRevision
            )
        }
        externalLiveSyncState.trackersBySessionID[sessionID] = tracker
    }

    private func runExternalIncrementalSync(
        sessionID: SessionID,
        generation: UInt64,
        hostScope: HostScope,
        targetRevision: String?
    ) async {
        defer {
            if var tracker = externalLiveSyncState.trackersBySessionID[sessionID],
               tracker.generation == generation {
                tracker.inFlightTask = nil
                externalLiveSyncState.trackersBySessionID[sessionID] = tracker
                continueExternalLiveSyncAfterStep(sessionID: sessionID, generation: generation)
            }
        }

        do {
            let outcome = try await fetchAndMergeLatestExternalTurn(
                sessionID: sessionID,
                hostScope: hostScope,
                expectedGeneration: generation
            )
            if outcome.hasUnbridgedTurnGap || (outcome.hasTruncatedTerminalTurnItems && !outcome.hasRetryableItemError) {
                // 跨轮缺口超出有界回补页数，或已结束轮次的 items 分页达到单次增量页数上限：
                // 绝不吞掉 revision 或永久停在 summary，静默回退完整历史重载以重建连续时间线并继续补齐剩余分页。
                guard let session = sessionsByID[sessionID] else {
                    return
                }
                let didLoad = await loadHistory(
                    for: session,
                    quiet: true,
                    loadMode: .full,
                    force: true,
                    reason: .automatic
                )
                guard var tracker = externalLiveSyncState.trackersBySessionID[sessionID],
                      tracker.generation == generation
                else {
                    return
                }
                if didLoad {
                    tracker.consecutiveFailureCount = 0
                    tracker.consecutiveNoChangeCount = 0
                    if let targetRevision {
                        tracker.lastSyncedTranscriptRevision = targetRevision
                    }
                    if let latestTurnID = outcome.latestTurnID {
                        tracker.lastObservedLatestTurnID = latestTurnID
                    }
                } else {
                    applyExternalSyncTransientFailure(
                        to: &tracker,
                        rateLimitDelayNanoseconds: nil,
                        targetRevision: targetRevision
                    )
                }
                externalLiveSyncState.trackersBySessionID[sessionID] = tracker
                return
            }
            guard var tracker = externalLiveSyncState.trackersBySessionID[sessionID],
                  tracker.generation == generation
            else {
                return
            }
            if let latestTurnID = outcome.latestTurnID {
                tracker.lastObservedLatestTurnID = latestTurnID
            }
            if outcome.hasRetryableItemError {
                // 已合并正文与先前的 item 页，但剩余 item 因限流/瞬时错误未拉齐：绝不吞掉 revision，按退避稍后补齐。
                applyExternalSyncTransientFailure(
                    to: &tracker,
                    rateLimitDelayNanoseconds: outcome.itemsRateLimitBackoffNanoseconds,
                    targetRevision: targetRevision
                )
            } else {
                tracker.consecutiveFailureCount = 0
                if let targetRevision {
                    tracker.lastSyncedTranscriptRevision = targetRevision
                }
                if outcome.didMutate {
                    tracker.consecutiveNoChangeCount = 0
                } else {
                    tracker.consecutiveNoChangeCount += 1
                }
                if let itemsBackoff = outcome.itemsRateLimitBackoffNanoseconds {
                    let backoffDate = externalLiveSyncState.nowProvider()
                        .addingTimeInterval(Double(itemsBackoff) / 1_000_000_000)
                    tracker.backoffUntil = max(tracker.backoffUntil ?? .distantPast, backoffDate)
                    rememberAgyReadLimit(
                        backoffDate, for: HostSessionLease(hostScope: tracker.hostScope, sessionID: tracker.sessionID)
                    )
                }
            }
            externalLiveSyncState.trackersBySessionID[sessionID] = tracker
        } catch is CancellationError {
            return
        } catch CodexAppServerSessionRuntimeError.paginatedHistoryUnavailable(_) {
            guard var tracker = externalLiveSyncState.trackersBySessionID[sessionID],
                  tracker.generation == generation
            else {
                return
            }
            tracker.paginatedHistoryUnavailable = true
            tracker.hasPendingEventSync = false
            externalLiveSyncState.trackersBySessionID[sessionID] = tracker
        } catch {
            // 弱网或限流静默退避，绝不调用 setErrorMessage 打断用户阅读。
            guard var tracker = externalLiveSyncState.trackersBySessionID[sessionID],
                  tracker.generation == generation
            else {
                return
            }
            let rateLimitDelay: UInt64?
            if let policy = historyPolicyFailure(from: error) {
                rateLimitDelay = policy.retryAfterNanoseconds
                    ?? externalLiveSyncState.configuration.defaultRateLimitBackoffNanoseconds
            } else {
                rateLimitDelay = nil
            }
            applyExternalSyncTransientFailure(
                to: &tracker,
                rateLimitDelayNanoseconds: rateLimitDelay,
                targetRevision: targetRevision
            )
            externalLiveSyncState.trackersBySessionID[sessionID] = tracker
        }
    }

    private func applyExternalSyncTransientFailure(
        to tracker: inout ExternalSessionLiveSyncTracker,
        rateLimitDelayNanoseconds: UInt64?,
        targetRevision: String?
    ) {
        let delayNs: UInt64
        if let rateLimitDelayNanoseconds {
            delayNs = rateLimitDelayNanoseconds
        } else {
            let steps = externalLiveSyncState.configuration.transientErrorBackoffStepsNanoseconds
            let fallback: UInt64 = 5_000_000_000
            delayNs = steps.isEmpty
                ? fallback
                : steps[min(tracker.consecutiveFailureCount, steps.count - 1)]
            tracker.consecutiveFailureCount += 1
        }
        let backoffDate = externalLiveSyncState.nowProvider()
            .addingTimeInterval(Double(delayNs) / 1_000_000_000)
        tracker.backoffUntil = max(tracker.backoffUntil ?? .distantPast, backoffDate)
        if rateLimitDelayNanoseconds != nil {
            rememberAgyReadLimit(
                backoffDate, for: HostSessionLease(hostScope: tracker.hostScope, sessionID: tracker.sessionID)
            )
        }
        if let targetRevision {
            // 失败或未拉齐后保留待同步标记，退避窗口结束后自动补齐；若在途期间已到达更新 revision 则不倒退。
            tracker.hasPendingEventSync = true
            if tracker.pendingTranscriptRevision == nil {
                tracker.pendingTranscriptRevision = targetRevision
            }
        }
    }

    private func continueExternalLiveSyncAfterStep(sessionID: SessionID, generation: UInt64) {
        guard let tracker = externalLiveSyncState.trackersBySessionID[sessionID],
              tracker.generation == generation,
              !tracker.paginatedHistoryUnavailable,
              let session = sessionsByID[sessionID],
              isEligibleForExternalLiveSync(session: session, hostScope: tracker.hostScope)
        else {
            stopExternalLiveSync(sessionID: sessionID)
            return
        }
        if tracker.hasPendingEventSync {
            scheduleExternalSyncRun(sessionID: sessionID, minimumDelayNanoseconds: 0)
        } else if !tracker.observedServerDrivenSync, session.isExternallyRunningOnComputer {
            scheduleNextLegacyBusyPollIfNeeded(sessionID: sessionID)
        }
    }

    private func canAlignIdleHistory(_ observation: IdleWriterObservation) -> Bool {
        let lease = observation.lease
        return selectedSessionID == lease.sessionID && !isAppInBackground && !isNetworkUnavailable
            && connectionTermination == nil && !appStore.requiresRePairing
            && isCurrentWebSocketConnection(
                sessionID: lease.sessionID, generation: observation.connectionGeneration, hostScope: lease.hostScope
            )
    }

    // updatedAt 只表示已观察到变化。直到历史实际合并成功，保留同连接的一次待对齐请求。
    func scheduleIdleHistoryAlignment(_ observation: IdleWriterObservation) {
        guard canAlignIdleHistory(observation) else { return }
        idleHistoryAlignmentPending = true
        guard idleHistoryAlignmentTask == nil else { return }
        idleHistoryAlignmentTask = Task { @MainActor [weak self] in
            defer {
                if self?.webSocketConnectionGeneration == observation.connectionGeneration {
                    self?.idleHistoryAlignmentTask = nil
                }
            }
            var failures = 0
            while !Task.isCancelled, let self, self.canAlignIdleHistory(observation), self.idleHistoryAlignmentPending {
                self.idleHistoryAlignmentPending = false
                let outcome = await self.performReleaseAlignmentSync(
                    sessionID: observation.lease.sessionID, hostScope: observation.lease.hostScope
                )
                guard !Task.isCancelled, self.canAlignIdleHistory(observation) else { break }
                if case .retry(let delay) = outcome {
                    self.idleHistoryAlignmentPending = true
                    let steps = self.externalLiveSyncState.configuration.transientErrorBackoffStepsNanoseconds
                    let fallback = steps.isEmpty ? 5_000_000_000 : steps[min(failures, steps.count - 1)]
                    failures += 1
                    do { try await Task.sleep(nanoseconds: max(delay ?? fallback, 1_000_000)) } catch { break }
                } else {
                    failures = 0
                }
            }
        }
    }

    private enum AlignmentOutcome {
        case complete, retry(UInt64?)
    }

    /// 请求发出后才超时时，传输层会把它标为结果未知。只允许补读这里用到的只读历史方法。
    private func canRetryAlignmentRead(_ error: Error) -> Bool {
        if case let CodexAppServerConnectionError.outcomeUnknown(method, _, _) = error {
            return method == "thread/turns/list" || method == "thread/items/list" || method == "thread/read"
        }
        return ConnectionFailureGuidance.isReachabilityFailure(error)
    }

    @discardableResult
    private func performReleaseAlignmentSync(
        sessionID: SessionID,
        hostScope: HostScope,
        transientReadDelay: UInt64? = nil
    ) async -> AlignmentOutcome {
        do {
            let outcome = try await fetchAndMergeLatestExternalTurn(
                sessionID: sessionID,
                hostScope: hostScope,
                expectedGeneration: nil
            )
            if let delay = outcome.itemsRateLimitBackoffNanoseconds { return .retry(delay) }
            guard outcome.hasUnbridgedTurnGap
                || outcome.hasTruncatedTerminalTurnItems
                || outcome.hasRetryableItemError else { return .complete }
        } catch CodexAppServerSessionRuntimeError.paginatedHistoryUnavailable(_) {
            // 旧服务端没有分页接口，回退完整历史。
        } catch {
            if let policy = historyPolicyFailure(from: error) {
                return .retry(policy.retryAfterNanoseconds ?? externalLiveSyncState.configuration.defaultRateLimitBackoffNanoseconds)
            }
            if let transientReadDelay, canRetryAlignmentRead(error) {
                return .retry(transientReadDelay)
            }
            return .retry(nil)
        }
        guard !Task.isCancelled, appStore.activeHostScope == hostScope, selectedSessionID == sessionID,
              let latest = sessionsByID[sessionID] else { return .retry(nil) }
        let loaded = await loadHistory(for: latest, quiet: true, loadMode: .full, force: true, reason: .automatic)
        return loaded ? .complete : .retry(nil)
    }

    private struct ExternalTurnFetchOutcome {
        let didMutate: Bool
        let latestTurnID: TurnID?
        let hasUnbridgedTurnGap: Bool
        let hasTruncatedTerminalTurnItems: Bool
        let hasRetryableItemError: Bool
        let itemsRateLimitBackoffNanoseconds: UInt64?
    }

    private func validateExternalLiveSyncStillActive(
        sessionID: SessionID,
        scope: ConnectionProbeScope,
        expectedGeneration: UInt64?
    ) throws {
        guard !Task.isCancelled, scope.canVerify(appStore), connectionTermination == nil,
              selectedSessionID == sessionID,
              !isAppInBackground,
              !isNetworkUnavailable
        else {
            throw CancellationError()
        }
        if let expectedGeneration,
           externalLiveSyncState.trackersBySessionID[sessionID]?.generation != expectedGeneration {
            throw CancellationError()
        }
    }

    private func externalSyncAnchorTurnID(
        currentMessages: [ConversationMessage],
        sessionID: SessionID,
        expectedGeneration: UInt64?
    ) -> TurnID? {
        var knownTurnOrder: [TurnID] = []
        var seenTurns: Set<TurnID> = []
        for message in currentMessages {
            if let turnID = message.turnID, !turnID.isEmpty, seenTurns.insert(turnID).inserted {
                knownTurnOrder.append(turnID)
            }
        }
        if expectedGeneration == nil, !knownTurnOrder.isEmpty {
            // 释放终态对齐额外检查最近数轮中是否存在仍处于 inProgress 的未收敛前轮，确保一并回补到该边界。
            let recentSuffix = knownTurnOrder.suffix(3)
            if let earliestUnconverged = recentSuffix.first(where: { turnID in
                if conversationStore.turnLifecycle(sessionID: sessionID, turnID: turnID) == .inProgress {
                    return true
                }
                return currentMessages.contains {
                    $0.turnID == turnID && ($0.turnLifecycle == .inProgress || $0.activityPayload?.status == "inProgress")
                }
            }) {
                return earliestUnconverged
            }
        }
        if let latestKnown = knownTurnOrder.last {
            return latestKnown
        }
        if expectedGeneration != nil {
            return externalLiveSyncState.trackersBySessionID[sessionID]?.lastObservedLatestTurnID
        }
        return nil
    }

    private static func turnIDs(in page: HistoryMessagesPage) -> [TurnID] {
        var result: [TurnID] = []
        var seen: Set<TurnID> = []
        for state in page.turnStates where !state.id.isEmpty {
            if seen.insert(state.id).inserted {
                result.append(state.id)
            }
        }
        for message in page.messages {
            if let turnID = message.turnID, !turnID.isEmpty, seen.insert(turnID).inserted {
                result.append(turnID)
            }
        }
        return result
    }

    private static func trimmingTurnsOlderThan(
        _ anchorTurnID: TurnID,
        in page: HistoryMessagesPage
    ) -> HistoryMessagesPage {
        let orderedTurns = turnIDs(in: page)
        guard let anchorIndex = orderedTurns.firstIndex(of: anchorTurnID), anchorIndex > 0 else {
            return page
        }
        let keptTurnIDs = Set(orderedTurns[anchorIndex...])
        let filteredTurnStates = page.turnStates.filter { keptTurnIDs.contains($0.id) }
        let filteredContinuations = page.itemContinuations.filter { keptTurnIDs.contains($0.turnID) }
        let filteredAuthoritative = page.authoritativeCompletedTurnItems.filter { keptTurnIDs.contains($0.key) }
        let filteredMessages: [CodexHistoryMessage]
        if let firstKeptMessageIndex = page.messages.firstIndex(where: { message in
            guard let turnID = message.turnID else { return false }
            return keptTurnIDs.contains(turnID)
        }) {
            filteredMessages = page.messages[firstKeptMessageIndex...].filter { message in
                guard let turnID = message.turnID, !turnID.isEmpty else { return true }
                return keptTurnIDs.contains(turnID)
            }
        } else {
            filteredMessages = []
        }
        return HistoryMessagesPage(
            messages: filteredMessages,
            previousCursor: page.previousCursor,
            hasMoreBefore: page.hasMoreBefore,
            context: page.context,
            snapshotSeq: page.snapshotSeq,
            loadMode: page.loadMode,
            notice: page.notice,
            authoritativeCompletedTurnItems: filteredAuthoritative,
            itemContinuations: filteredContinuations,
            turnStates: filteredTurnStates,
            resetsPaginationContext: page.resetsPaginationContext
        )
    }

    private func fetchAndMergeLatestExternalTurn(
        sessionID: SessionID,
        hostScope: HostScope,
        expectedGeneration: UInt64?
    ) async throws -> ExternalTurnFetchOutcome {
        let scope = ConnectionProbeScope(appStore)
        guard scope.host == hostScope else { throw CancellationError() }
        do {
            return try await readAndApplyExternalTurn(
                sessionID: sessionID, scope: scope, expectedGeneration: expectedGeneration
            )
        } catch let error where isCredentialInvalidatingError(error) {
            // 历史首屏、回补和条目分页都可能先于订阅报告凭据失效。
            // 只允许仍归当前选择、线路和凭据的请求终止连接。
            try validateExternalLiveSyncStillActive(
                sessionID: sessionID, scope: scope, expectedGeneration: expectedGeneration
            )
            terminateConnectionIfCredentialsInvalid(error)
            throw CancellationError()
        }
    }

    private func readAndApplyExternalTurn(
        sessionID: SessionID,
        scope: ConnectionProbeScope,
        expectedGeneration: UInt64?
    ) async throws -> ExternalTurnFetchOutcome {
        let hostScope = scope.host
        let client = try clientFactory()
        let currentMessages = conversationStore.messages(for: sessionID)
        let anchorTurnID = externalSyncAnchorTurnID(
            currentMessages: currentMessages,
            sessionID: sessionID,
            expectedGeneration: expectedGeneration
        )
        let anchorWasAlreadyTerminal: Bool = {
            guard let anchorTurnID else { return false }
            guard conversationStore.turnLifecycle(sessionID: sessionID, turnID: anchorTurnID)?.isTerminal == true else {
                return false
            }
            return !currentMessages.contains {
                $0.turnID == anchorTurnID
                    && ($0.turnLifecycle == .inProgress || $0.activityPayload?.status == "inProgress")
            }
        }()

        guard let latestPage = try await client.latestTurnHistoryPage(sessionID: sessionID) else {
            return ExternalTurnFetchOutcome(
                didMutate: false,
                latestTurnID: nil,
                hasUnbridgedTurnGap: false,
                hasTruncatedTerminalTurnItems: false,
                hasRetryableItemError: false,
                itemsRateLimitBackoffNanoseconds: nil
            )
        }
        try validateExternalLiveSyncStillActive(
            sessionID: sessionID,
            scope: scope,
            expectedGeneration: expectedGeneration
        )

        let latestPageTurnIDs = Self.turnIDs(in: latestPage)
        let latestTurnID = latestPageTurnIDs.last
        var fetchedTurnIDs = Set(latestPageTurnIDs)
        var backfillPages: [HistoryMessagesPage] = []
        var nextCursor = latestPage.previousCursor
        var seenBackfillCursors: Set<String> = []
        var hasUnbridgedTurnGap = false
        let maxBackfillPages = max(0, externalLiveSyncState.configuration.maxTurnBackfillPages)
        let backfillPageLimit = max(1, externalLiveSyncState.configuration.turnBackfillPageLimit)

        // 若拉回的最新 turn 与本地时间线已知边界之间出现跨轮缺口，沿 previousCursor 有界向前追补，
        // 直到回到上次已见轮次（收敛其终态与所有中间轮次）；网关 continuation 分页不计入非续页次数上限。
        while let anchorTurnID,
              !fetchedTurnIDs.contains(anchorTurnID),
              let cursor = nextCursor {
            guard backfillPages.count < maxBackfillPages,
                  !cursor.isEmpty,
                  seenBackfillCursors.insert(cursor).inserted
            else {
                hasUnbridgedTurnGap = true
                break
            }
            let olderPage = try await client.messagesPage(
                sessionID: sessionID,
                before: cursor,
                limit: backfillPageLimit,
                loadMode: .full
            )
            try validateExternalLiveSyncStillActive(
                sessionID: sessionID,
                scope: scope,
                expectedGeneration: expectedGeneration
            )
            backfillPages.append(olderPage)
            fetchedTurnIDs.formUnion(Self.turnIDs(in: olderPage))
            nextCursor = olderPage.previousCursor
        }

        if hasUnbridgedTurnGap {
            return ExternalTurnFetchOutcome(
                didMutate: false,
                latestTurnID: latestTurnID,
                hasUnbridgedTurnGap: true,
                hasTruncatedTerminalTurnItems: false,
                hasRetryableItemError: false,
                itemsRateLimitBackoffNanoseconds: nil
            )
        }

        let didBackfill = !backfillPages.isEmpty
        var orderedPages = Array(backfillPages.reversed())
        orderedPages.append(latestPage)
        if let anchorTurnID, let firstAnchorPageIndex = orderedPages.firstIndex(where: {
            Self.turnIDs(in: $0).contains(anchorTurnID)
        }) {
            orderedPages = Array(orderedPages[firstAnchorPageIndex...])
            orderedPages[0] = Self.trimmingTurnsOlderThan(anchorTurnID, in: orderedPages[0])
        }

        var authoritativeCompletedTurnItems: [TurnID: Set<AgentItemID>] = [:]
        var turnLifecycleByID: [TurnID: ConversationTurnLifecycle] = [:]
        var continuationByTurnID: [TurnID: HistoryTurnItemsContinuation] = [:]
        var continuationTurnOrder: [TurnID] = []
        var summaryMessagesByTurnID: [TurnID: [CodexHistoryMessage]] = [:]

        for page in orderedPages {
            for message in page.messages {
                if let turnID = message.turnID, !turnID.isEmpty {
                    summaryMessagesByTurnID[turnID, default: []].append(message)
                }
            }
            for (turnID, itemIDs) in page.authoritativeCompletedTurnItems {
                authoritativeCompletedTurnItems[turnID] = itemIDs
            }
            for state in page.turnStates {
                turnLifecycleByID[state.id] = state.lifecycle
            }
            for continuation in page.itemContinuations {
                if didBackfill, continuation.turnID == anchorTurnID, anchorWasAlreadyTerminal {
                    continue
                }
                if continuationByTurnID[continuation.turnID] == nil {
                    continuationTurnOrder.append(continuation.turnID)
                }
                continuationByTurnID[continuation.turnID] = continuation
            }
        }

        var itemsRateLimitBackoff: UInt64?
        var hasRetryableItemError = false
        var hasTruncatedTerminalTurnItems = false
        let maxItemPages = max(1, externalLiveSyncState.configuration.maxItemContinuationPagesPerTurn)
        var hydratedMessagesByTurnID: [TurnID: [CodexHistoryMessage]] = [:]

        // Codex 的 turns/list(itemsView:summary) 只返回摘要；对每个需要补齐工具项的轮次，
        // 沿 `itemsPage.continuation` 有界分页拉齐超过 50 项的剩余工具步骤（续页受网关 continuation 放行）。
        hydrateTurnsLoop: for turnID in continuationTurnOrder {
            guard let initialContinuation = continuationByTurnID[turnID] else { continue }
            var nextContinuation: HistoryTurnItemsContinuation? = initialContinuation
            var seenItemCursors: Set<String> = []
            var accumulatedMessages: [CodexHistoryMessage] = []
            var accumulatedItemIDs: Set<AgentItemID> = []
            var pagesFetched = 0
            var exhaustedAllPages = false
            var stoppedByError = false

            while let currentContinuation = nextContinuation {
                guard pagesFetched < maxItemPages else {
                    break
                }
                if let cursor = currentContinuation.cursor {
                    guard !cursor.isEmpty, seenItemCursors.insert(cursor).inserted else {
                        break
                    }
                }
                do {
                    let itemsPage = try await client.historyTurnItemsPage(
                        sessionID: sessionID,
                        continuation: currentContinuation
                    )
                    try validateExternalLiveSyncStillActive(
                        sessionID: sessionID,
                        scope: scope,
                        expectedGeneration: expectedGeneration
                    )
                    pagesFetched += 1
                    accumulatedMessages.append(contentsOf: itemsPage.messages)
                    accumulatedItemIDs.formUnion(itemsPage.itemIDs)
                    if let following = itemsPage.continuation {
                        nextContinuation = following
                    } else {
                        nextContinuation = nil
                        exhaustedAllPages = true
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if isCredentialInvalidatingError(error) { throw error }
                    hasRetryableItemError = true
                    if let policy = historyPolicyFailure(from: error) {
                        let delay = policy.retryAfterNanoseconds
                            ?? externalLiveSyncState.configuration.defaultRateLimitBackoffNanoseconds
                        itemsRateLimitBackoff = max(itemsRateLimitBackoff ?? 0, delay)
                    }
                    stoppedByError = true
                    break
                }
            }

            let isTerminalTurn = Self.isTerminalHydrationTurn(
                turnID: turnID,
                continuation: initialContinuation,
                turnLifecycleByID: turnLifecycleByID,
                summaryMessages: summaryMessagesByTurnID[turnID] ?? []
            )
            // 已结束轮次只有完整拉完所有 items/list 分页后才替换摘要，避免半截过程页与无序号 summary 最终答复错位混排；
            // 进行中轮次即使后续页报错或限流，也要先合并已成功拉取的页。
            if !accumulatedMessages.isEmpty, exhaustedAllPages || !isTerminalTurn {
                hydratedMessagesByTurnID[turnID] = accumulatedMessages
            }
            if isTerminalTurn, !exhaustedAllPages, !stoppedByError {
                // 达到单次增量页数上限或提前止步导致终态轮次无法拉齐时，交由调用方回退完整历史重载继续补齐。
                hasTruncatedTerminalTurnItems = true
            }
            if exhaustedAllPages, turnLifecycleByID[turnID]?.isTerminal == true {
                authoritativeCompletedTurnItems[turnID] = accumulatedItemIDs
            }
            if stoppedByError {
                break hydrateTurnsLoop
            }
        }

        // 发送后取消也可能由传输层报告为结果未知。合并已取到的摘要前重新确认归属。
        try validateExternalLiveSyncStillActive(
            sessionID: sessionID, scope: scope, expectedGeneration: expectedGeneration
        )
        let mergedHistory = Self.assemblingExternalLiveTurnHistory(
            orderedPages: orderedPages,
            hydratedMessagesByTurnID: hydratedMessagesByTurnID
        )

        ingestHistoryContext(latestPage.context, fallbackSessionID: sessionID)
        let didMutate = conversationStore.mergeExternalLiveTurnSnapshot(
            mergedHistory,
            sessionID: sessionID,
            authoritativeCompletedTurnItems: authoritativeCompletedTurnItems
        )
        let lease = HostSessionLease(hostScope: hostScope, sessionID: sessionID)
        if let latestTurnID, var queue = desktopQueues[lease] {
            let latest = latestPage.turnStates.last
            let interrupted = latest?.id == latestTurnID && latest?.lifecycle == .interrupted
            if queue.latestTurnID != latestTurnID || queue.checkInterruption != interrupted {
                queue.latestTurnID = latestTurnID
                queue.checkInterruption = interrupted
                if queue.interruptedTurnID != latestTurnID { queue.interruptedTurnID = nil }
                desktopQueues[lease] = queue
            }
        }
        reconcileDesktopQueueHistory(for: lease)
        return ExternalTurnFetchOutcome(
            didMutate: didMutate,
            latestTurnID: latestTurnID,
            hasUnbridgedTurnGap: false,
            hasTruncatedTerminalTurnItems: hasTruncatedTerminalTurnItems,
            hasRetryableItemError: hasRetryableItemError,
            itemsRateLimitBackoffNanoseconds: itemsRateLimitBackoff
        )
    }

    private static func isTerminalHydrationTurn(
        turnID: TurnID,
        continuation: HistoryTurnItemsContinuation,
        turnLifecycleByID: [TurnID: ConversationTurnLifecycle],
        summaryMessages: [CodexHistoryMessage]
    ) -> Bool {
        if let lifecycle = turnLifecycleByID[turnID], lifecycle != .unknown {
            return lifecycle.isTerminal
        }
        if let raw = continuation.turn["status"]?.stringValue
            ?? continuation.turn["status"]?.objectValue?["type"]?.stringValue
            ?? continuation.turn["status"]?.objectValue?["status"]?.stringValue {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "active", "running", "inprogress", "in_progress", "waiting_for_approval", "waiting_for_input":
                return false
            case "completed", "complete", "succeeded", "success",
                 "failed", "failure", "systemerror", "system_error",
                 "interrupted", "cancelled", "canceled", "aborted":
                return true
            default:
                break
            }
        }
        return summaryMessages.contains {
            $0.turnLifecycle?.isTerminal == true
                || ($0.role == "assistant" && $0.kind == .message && $0.sendStatus != .sending)
        }
    }

    /// 将 turns/list 摘要页与 thread/items/list 规范分页按轮次原位组装：
    /// 已有完整/进行中规范 Item 的轮次直接以规范 Item 为主，只保留未被覆盖的用户占位或轮次级错误，
    /// 避免把无序 summary 最终答复拼在中间汇报与工具过程之前。
    private static func assemblingExternalLiveTurnHistory(
        orderedPages: [HistoryMessagesPage],
        hydratedMessagesByTurnID: [TurnID: [CodexHistoryMessage]]
    ) -> [CodexHistoryMessage] {
        var result: [CodexHistoryMessage] = []
        var emittedHydratedTurns: Set<TurnID> = []

        func appendHydratedTurn(
            _ turnID: TurnID,
            hydrated: [CodexHistoryMessage],
            summaryMessages: [CodexHistoryMessage]
        ) {
            let coveredItemIDs = Set(hydrated.compactMap(\.itemID).filter { !$0.isEmpty })
            let coveredClientMessageIDs = Set(hydrated.compactMap(\.clientMessageID).filter { !$0.isEmpty })
            let coveredAssistantSignatures: Set<String> = Set(hydrated.compactMap { message in
                guard message.role == "assistant" else { return nil }
                let normalized = AssistantTextNormalizer.normalizedAssistantTextForDedup(message.content)
                guard !normalized.isEmpty else { return nil }
                return "\(message.kind.rawValue):\(normalized)"
            })

            var leadingSummary: [CodexHistoryMessage] = []
            var trailingSummary: [CodexHistoryMessage] = []
            for message in summaryMessages {
                if let itemID = message.itemID, !itemID.isEmpty, coveredItemIDs.contains(itemID) {
                    continue
                }
                if message.role == "user",
                   let clientID = message.clientMessageID, !clientID.isEmpty,
                   coveredClientMessageIDs.contains(clientID) {
                    continue
                }
                if message.role == "assistant" {
                    let normalized = AssistantTextNormalizer.normalizedAssistantTextForDedup(message.content)
                    if !normalized.isEmpty,
                       coveredAssistantSignatures.contains("\(message.kind.rawValue):\(normalized)") {
                        continue
                    }
                }
                if message.role == "user" {
                    leadingSummary.append(message)
                } else {
                    trailingSummary.append(message)
                }
            }
            result.append(contentsOf: leadingSummary)
            result.append(contentsOf: hydrated)
            result.append(contentsOf: trailingSummary)
        }

        for page in orderedPages {
            let summaryByTurnInPage = Dictionary(grouping: page.messages) { $0.turnID ?? "" }
            for message in page.messages {
                guard let turnID = message.turnID, !turnID.isEmpty else {
                    result.append(message)
                    continue
                }
                guard let hydrated = hydratedMessagesByTurnID[turnID] else {
                    result.append(message)
                    continue
                }
                guard emittedHydratedTurns.insert(turnID).inserted else {
                    continue
                }
                appendHydratedTurn(
                    turnID,
                    hydrated: hydrated,
                    summaryMessages: summaryByTurnInPage[turnID] ?? []
                )
            }
            for continuation in page.itemContinuations {
                let turnID = continuation.turnID
                guard let hydrated = hydratedMessagesByTurnID[turnID],
                      emittedHydratedTurns.insert(turnID).inserted else {
                    continue
                }
                appendHydratedTurn(
                    turnID,
                    hydrated: hydrated,
                    summaryMessages: summaryByTurnInPage[turnID] ?? []
                )
            }
        }
        return result
    }

    func nextAllowedAutoSyncDelayNanoseconds(
        for tracker: inout ExternalSessionLiveSyncTracker,
        now: Date
    ) -> UInt64 {
        let config = externalLiveSyncState.configuration
        let windowStart = now.addingTimeInterval(-config.budgetWindowSeconds)
        tracker.autoSyncTimestamps.removeAll { $0 <= windowStart }

        let lease = HostSessionLease(hostScope: tracker.hostScope, sessionID: tracker.sessionID)
        var earliestAllowed = max(now, agyReadDeadline(for: lease) ?? .distantPast)
        if let backoffUntil = tracker.backoffUntil, backoffUntil > earliestAllowed {
            earliestAllowed = backoffUntil
        }
        if let lastSync = tracker.autoSyncTimestamps.last {
            let minIntervalSeconds = Double(config.minEventSyncIntervalNanoseconds) / 1_000_000_000
            let spacedDate = lastSync.addingTimeInterval(minIntervalSeconds)
            if spacedDate > earliestAllowed {
                earliestAllowed = spacedDate
            }
        }
        let maxPerWindow = max(1, config.maxAutoSyncsPerBudgetWindow)
        if tracker.autoSyncTimestamps.count >= maxPerWindow {
            let oldestBlockingIndex = tracker.autoSyncTimestamps.count - maxPerWindow
            let windowReleaseDate = tracker.autoSyncTimestamps[oldestBlockingIndex]
                .addingTimeInterval(config.budgetWindowSeconds)
            if windowReleaseDate > earliestAllowed {
                earliestAllowed = windowReleaseDate
            }
        }
        let remaining = earliestAllowed.timeIntervalSince(now)
        guard remaining > 0 else {
            return 0
        }
        return UInt64((remaining * 1_000_000_000).rounded(.up))
    }
}
