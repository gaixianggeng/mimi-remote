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
    var observedServerDrivenSync = false
    var autoSyncTimestamps: [Date] = []
    var backoffUntil: Date?
    var consecutiveNoChangeCount = 0
    var consecutiveFailureCount = 0
    var paginatedHistoryUnavailable = false
}

struct ExternalSessionLiveSyncRuntimeState {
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
              session.isExternallyHeldOnComputer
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
        return !hasLiveSocket
    }

    func hasActiveExternalLiveSync(sessionID: SessionID) -> Bool {
        guard let tracker = externalLiveSyncState.trackersBySessionID[sessionID] else {
            return false
        }
        return tracker.inFlightTask != nil || tracker.scheduledTask != nil
    }

    func stopExternalLiveSync(sessionID: SessionID) {
        if let tracker = externalLiveSyncState.trackersBySessionID.removeValue(forKey: sessionID) {
            tracker.inFlightTask?.cancel()
            tracker.scheduledTask?.cancel()
        }
        externalLiveSyncState.releaseTasksBySessionID.removeValue(forKey: sessionID)?.cancel()
    }

    func stopExternalLiveSync(exceptSessionID retainedSessionID: SessionID?) {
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

    func stopAllExternalLiveSync() {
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
            stopExternalLiveSync(sessionID: sessionID)
            return
        }
        var tracker = ensureExternalLiveSyncTracker(sessionID: sessionID, hostScope: hostScope)
        let incomingRevision = session.externalSyncState?.transcriptRevision
        if incomingRevision != nil
            || session.externalSyncState?.lastSyncReason != nil
            || session.externalSyncState?.activity != nil {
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
        let isExplicitRelease = syncState?.lastSyncReason == .released
        let didRelease = (isExplicitRelease && !isNowHeld) || (wasHeld && !isNowHeld)

        if didRelease {
            handleExternalSessionReleased(
                sessionID: sessionID,
                previous: previous,
                updated: updated,
                hadWriterConflict: hadWriterConflict,
                hostScope: hostScope
            )
            return
        }

        guard isEligibleForExternalLiveSync(session: updated, hostScope: hostScope) else {
            stopExternalLiveSync(sessionID: sessionID)
            return
        }

        var tracker = ensureExternalLiveSyncTracker(sessionID: sessionID, hostScope: hostScope)
        let incomingRevision = syncState?.transcriptRevision ?? updated.externalSyncState?.transcriptRevision
        let isServerDriven = syncState?.lastSyncReason != nil
            || incomingRevision != nil
            || syncState?.activity != nil
        if isServerDriven {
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

    /// 释放/解锁后做一次终态增量对齐并平滑解锁输入框（AGY/Claude 恢复可写、Codex 解除冲突卡）。
    private func handleExternalSessionReleased(
        sessionID: SessionID,
        previous: AgentSession?,
        updated: AgentSession,
        hadWriterConflict: Bool,
        hostScope: HostScope
    ) {
        if hadWriterConflict || updated.writerHeldElsewhere == false {
            if hadWriterConflict {
                setActiveWriterConflict(false, sessionID: sessionID)
            }
            if selectedSessionID == sessionID,
               errorMessage == L10n.text("ui.codex_active_writer_conflict") {
                setErrorMessage(nil)
            }
            if webSocketStatusLease == HostSessionLease(hostScope: hostScope, sessionID: sessionID),
               case .failed = webSocketStatus {
                setWebSocketStatus(.disconnected)
            }
        }
        let hadUnavailablePagination = externalLiveSyncState.trackersBySessionID[sessionID]?.paginatedHistoryUnavailable == true
        let existingBackoffUntil = externalLiveSyncState.trackersBySessionID[sessionID]?.backoffUntil
        stopExternalLiveSync(sessionID: sessionID)

        guard selectedSessionID == sessionID,
              appStore.activeHostScope == hostScope,
              appStore.isConfigured,
              connectionTermination == nil,
              !appStore.requiresRePairing,
              !isAppInBackground,
              !isNetworkUnavailable
        else {
            return
        }

        let shouldReconnectForClaudeOrAgy = previous?.isHeldOnComputer == true
            && updated.allowsDirectInput
            && !updated.isExternallyHeldOnComputer
            && !updated.isWriterHeldElsewhere

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.externalLiveSyncState.releaseTasksBySessionID.removeValue(forKey: sessionID) }
            if let existingBackoffUntil {
                let remaining = existingBackoffUntil.timeIntervalSince(self.externalLiveSyncState.nowProvider())
                if remaining > 0 {
                    let delayNs = UInt64(min(remaining, 15.0) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard !Task.isCancelled else { return }
                }
            }
            guard self.selectedSessionID == sessionID,
                  self.appStore.activeHostScope == hostScope,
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
            } else {
                await self.performReleaseAlignmentSync(sessionID: sessionID, hostScope: hostScope)
            }

            guard !Task.isCancelled,
                  self.selectedSessionID == sessionID,
                  self.appStore.activeHostScope == hostScope,
                  !self.isAppInBackground,
                  !self.isNetworkUnavailable,
                  let latest = self.sessionsByID[sessionID],
                  self.canControlSession(latest)
            else {
                return
            }
            if shouldReconnectForClaudeOrAgy, self.connectedSessionID != sessionID {
                self.connectWebSocket(latest, replayBufferedEvents: false, allowNonRunning: true)
            }
        }
        externalLiveSyncState.releaseTasksBySessionID[sessionID] = task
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
            guard var tracker = externalLiveSyncState.trackersBySessionID[sessionID],
                  tracker.generation == generation
            else {
                return
            }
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
            let delayNs: UInt64
            if let policy = historyPolicyFailure(from: error) {
                delayNs = policy.retryAfterNanoseconds
                    ?? externalLiveSyncState.configuration.defaultRateLimitBackoffNanoseconds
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
            if let targetRevision {
                // 失败后保留待同步标记，退避窗口结束后自动补齐。
                tracker.hasPendingEventSync = true
                tracker.pendingTranscriptRevision = targetRevision
            }
            externalLiveSyncState.trackersBySessionID[sessionID] = tracker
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

    private func performReleaseAlignmentSync(sessionID: SessionID, hostScope: HostScope) async {
        do {
            _ = try await fetchAndMergeLatestExternalTurn(
                sessionID: sessionID,
                hostScope: hostScope,
                expectedGeneration: nil
            )
        } catch is CancellationError {
            return
        } catch CodexAppServerSessionRuntimeError.paginatedHistoryUnavailable(_) {
            if let latest = sessionsByID[sessionID] {
                _ = await loadHistory(
                    for: latest,
                    quiet: true,
                    loadMode: .full,
                    force: true,
                    reason: .automatic
                )
            }
        } catch {
            // 终态对齐弱网/限流失败保持静默，不弹红条。
        }
    }

    private struct ExternalTurnFetchOutcome {
        let didMutate: Bool
        let itemsRateLimitBackoffNanoseconds: UInt64?
    }

    private func fetchAndMergeLatestExternalTurn(
        sessionID: SessionID,
        hostScope: HostScope,
        expectedGeneration: UInt64?
    ) async throws -> ExternalTurnFetchOutcome {
        let client = try clientFactory()
        guard let page = try await client.latestTurnHistoryPage(sessionID: sessionID) else {
            return ExternalTurnFetchOutcome(didMutate: false, itemsRateLimitBackoffNanoseconds: nil)
        }
        guard !Task.isCancelled,
              appStore.activeHostScope == hostScope,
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

        var mergedHistory = page.messages
        var authoritativeCompletedTurnItems = page.authoritativeCompletedTurnItems
        var itemsRateLimitBackoff: UInt64?

        // Codex 的 turns/list(itemsView:summary) 只返回摘要，若该最新轮次需要补工具项，
        // 顺带轻量拉取 1 页 thread/items/list（独立预算桶）；失败时静默降级保留摘要正文。
        if let latestContinuation = page.itemContinuations.last {
            do {
                let itemsPage = try await client.historyTurnItemsPage(
                    sessionID: sessionID,
                    continuation: latestContinuation
                )
                guard !Task.isCancelled,
                      appStore.activeHostScope == hostScope,
                      selectedSessionID == sessionID
                else {
                    throw CancellationError()
                }
                if let expectedGeneration,
                   externalLiveSyncState.trackersBySessionID[sessionID]?.generation != expectedGeneration {
                    throw CancellationError()
                }
                mergedHistory.append(contentsOf: itemsPage.messages)
                if itemsPage.continuation == nil,
                   page.turnStates.last?.id == latestContinuation.turnID,
                   page.turnStates.last?.lifecycle.isTerminal == true {
                    authoritativeCompletedTurnItems[latestContinuation.turnID] = itemsPage.itemIDs
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let policy = historyPolicyFailure(from: error) {
                    itemsRateLimitBackoff = policy.retryAfterNanoseconds
                        ?? externalLiveSyncState.configuration.defaultRateLimitBackoffNanoseconds
                }
            }
        }

        ingestHistoryContext(page.context, fallbackSessionID: sessionID)
        let didMutate = conversationStore.mergeExternalLiveTurnSnapshot(
            mergedHistory,
            sessionID: sessionID,
            authoritativeCompletedTurnItems: authoritativeCompletedTurnItems
        )
        return ExternalTurnFetchOutcome(
            didMutate: didMutate,
            itemsRateLimitBackoffNanoseconds: itemsRateLimitBackoff
        )
    }

    func nextAllowedAutoSyncDelayNanoseconds(
        for tracker: inout ExternalSessionLiveSyncTracker,
        now: Date
    ) -> UInt64 {
        let config = externalLiveSyncState.configuration
        let windowStart = now.addingTimeInterval(-config.budgetWindowSeconds)
        tracker.autoSyncTimestamps.removeAll { $0 <= windowStart }

        var earliestAllowed = now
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
