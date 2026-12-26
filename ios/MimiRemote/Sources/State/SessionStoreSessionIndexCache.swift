import Foundation

// Stale-While-Revalidate 本地轻量会话索引磁盘缓存集成：
// - 冷启动及无内存暖快照切机时同步回放记住工作区的轻量会话（运行/等待态保守降级）；
// - 联机权威或目录首屏落地后按工作区×运行时清除缓存标记、移除已消失的缓存幽灵行，并防抖后台写盘；
// - 删主机、退出登录、凭据失效重配、忘工作区和归档会话立即清理磁盘，杜绝复活已删内容。
extension SessionStore {
    /// 当前活跃主机是否仍在展示尚未被联机列表替换的磁盘缓存会话预览。
    var isShowingCachedSessionIndex: Bool {
        guard !cachedPreviewSessionIDs.isEmpty,
              cachedSessionIndexProfileID == appStore.activeHostScope.profileID else {
            return false
        }
        return sessions.contains {
            cachedPreviewSessionIDs.contains($0.id)
                && !unavailableWorkspaceIDs.contains($0.projectID)
                && isListableSession($0)
        }
    }

    func installSessionIndexCredentialInvalidationObserver() {
        appStoreConnectionTerminationCancellable = appStore.$connectionTermination
            .sink { [weak self] termination in
                guard let self, termination == .credentialsInvalid else { return }
                self.removeSessionIndexDiskCache(profileID: self.appStore.activeHostScope.profileID)
            }
    }

    func isCachedPreviewSession(_ sessionID: SessionID) -> Bool {
        cachedPreviewSessionIDs.contains(sessionID)
    }

    func isListableLiveSession(_ session: AgentSession) -> Bool {
        isListableSession(session) && !cachedPreviewSessionIDs.contains(session.id)
    }

    /// 冷启动或切回无内存暖快照的主机时，从磁盘缓存回放轻量会话列表。
    func hydrateSessionIndexFromDiskCacheIfNeeded() {
#if DEBUG
        guard !appStore.shouldSeedDebugWorkbenchUI, !isDebugWorkbenchUISeedActive else {
            return
        }
#endif
        guard !appStore.hasNoConfiguredHost,
              appStore.isConfigured || appStore.activeConnectionProfile != nil,
              connectionTermination == nil,
              !appStore.requiresRePairing,
              sessions.isEmpty
        else {
            return
        }

        let profileID = appStore.activeHostScope.profileID
        guard let snapshot = sessionIndexDiskCache.load(profileID: profileID, now: sessionListNow()),
              !snapshot.sessions.isEmpty else {
            return
        }

        let loadedReconciliation: RecentWorkspaceReconciliation?
        let candidateWorkspaces: [AgentWorkspace]
        if recentWorkspaces.isEmpty {
            let reconciliation = recentWorkspaceStore.loadReconciled(
                profileID: appStore.notificationRoutingProfileID,
                legacyEndpoint: appStore.endpoint,
                profiles: appStore.connectionProfiles
            )
            loadedReconciliation = reconciliation
            candidateWorkspaces = reconciliation.workspaces
        } else {
            loadedReconciliation = nil
            candidateWorkspaces = recentWorkspaces
        }

        let replacements = loadedReconciliation?.replacedWorkspaceIDs ?? [:]
        var workspacesByIDMap: [String: AgentWorkspace] = [:]
        workspacesByIDMap.reserveCapacity(candidateWorkspaces.count)
        for workspace in candidateWorkspaces where !unavailableWorkspaceIDs.contains(workspace.id) {
            workspacesByIDMap[workspace.id] = workspace
        }
        guard !workspacesByIDMap.isEmpty else {
            return
        }

        var seenIDs = Set<SessionID>()
        var hydratedSessions: [AgentSession] = []
        hydratedSessions.reserveCapacity(snapshot.sessions.count)
        for record in snapshot.sessions {
            guard !archivedSessionIDs.contains(record.id),
                  seenIDs.insert(record.id).inserted else {
                continue
            }
            let mappedProjectID = replacements[record.projectID] ?? record.projectID
            guard let workspace = workspacesByIDMap[mappedProjectID] else {
                continue
            }
            hydratedSessions.append(record.hydratedSession(in: workspace))
        }

        guard !hydratedSessions.isEmpty else {
            return
        }

        if let loadedReconciliation, recentWorkspaces.isEmpty {
            applyRecentWorkspaceReconciliation(loadedReconciliation)
        }

        // 必须在赋值 `sessions` 之前登记 cachedPreviewSessionIDs：
        // `sessions.didSet` 会同步触发 `synchronizeHistoryReadStates()`，预先登记可避免
        // 把降级为空闲态的缓存条目误判成“刚刚完成的真实会话”。
        let previewIDs = Set(hydratedSessions.map(\.id))
        setCachedSessionIndexState(
            previewIDs: previewIDs,
            capturedAt: snapshot.capturedAt,
            profileID: profileID
        )
        sessions = hydratedSessions
    }

    /// 联机会话页落地时，为已刷新 ID 解除缓存预览标记，并识别需剔除的过时缓存行。
    func markLiveSessionsArrived(
        _ liveSessions: [AgentSession],
        workspaceID: String? = nil,
        runtimeProvider: String? = nil,
        pruneMissingCachedForScope: Bool = false
    ) {
        hasObservedLiveSessionIndexForActiveScope = true
        let liveIDs = Set(liveSessions.map(\.id))
        var nextPreviewIDs = cachedPreviewSessionIDs
        nextPreviewIDs.subtract(liveIDs)

        if pruneMissingCachedForScope,
           let workspaceID,
           !nextPreviewIDs.isEmpty {
            let staleIDs = staleCachedPreviewSessionIDs(
                in: sessions,
                workspaceID: workspaceID,
                runtimeProvider: runtimeProvider,
                keepingLiveIDs: liveIDs
            )
            if !staleIDs.isEmpty {
                nextPreviewIDs.subtract(staleIDs)
                setCachedSessionIndexState(
                    previewIDs: nextPreviewIDs,
                    capturedAt: nextPreviewIDs.isEmpty ? nil : cachedSessionIndexCapturedAt,
                    profileID: nextPreviewIDs.isEmpty ? nil : cachedSessionIndexProfileID
                )
                let retained = sessions.filter { !staleIDs.contains($0.id) }
                if retained != sessions {
                    sessions = retained
                }
                return
            }
        }

        if nextPreviewIDs != cachedPreviewSessionIDs {
            setCachedSessionIndexState(
                previewIDs: nextPreviewIDs,
                capturedAt: nextPreviewIDs.isEmpty ? nil : cachedSessionIndexCapturedAt,
                profileID: nextPreviewIDs.isEmpty ? nil : cachedSessionIndexProfileID
            )
        }
    }

    /// 返回在指定 `(workspaceID, runtimeProvider)` 首屏已联机返回后，仍留在缓存预览中却已不存在的过时 ID。
    func staleCachedPreviewSessionIDs(
        in candidateSessions: [AgentSession],
        workspaceID: String,
        runtimeProvider: String?,
        keepingLiveIDs liveIDs: Set<SessionID>
    ) -> Set<SessionID> {
        guard !cachedPreviewSessionIDs.isEmpty else { return [] }
        var stale = Set<SessionID>()
        for session in candidateSessions {
            guard cachedPreviewSessionIDs.contains(session.id),
                  session.projectID == workspaceID,
                  SessionIndexStore.isSession(session, inRuntime: runtimeProvider),
                  !liveIDs.contains(session.id),
                  session.id != selectedSessionID else {
                continue
            }
            stale.insert(session.id)
        }
        return stale
    }

    /// 仅解除缓存预览标记（不直接改写 `sessions`，供批量目录提交在单次 `sessions` 赋值前使用）。
    func clearCachedPreviewMarkers(for liveIDs: Set<SessionID>) {
        hasObservedLiveSessionIndexForActiveScope = true
        guard !cachedPreviewSessionIDs.isEmpty else { return }
        let next = cachedPreviewSessionIDs.subtracting(liveIDs)
        guard next != cachedPreviewSessionIDs else { return }
        setCachedSessionIndexState(
            previewIDs: next,
            capturedAt: next.isEmpty ? nil : cachedSessionIndexCapturedAt,
            profileID: next.isEmpty ? nil : cachedSessionIndexProfileID
        )
    }

    func pruneCachedPreviewSessionIDs(validSessionIDs: Set<SessionID>) {
        guard !cachedPreviewSessionIDs.isEmpty else { return }
        let next = cachedPreviewSessionIDs
            .intersection(validSessionIDs)
            .subtracting(archivedSessionIDs)
        guard next != cachedPreviewSessionIDs else { return }
        setCachedSessionIndexState(
            previewIDs: next,
            capturedAt: next.isEmpty ? nil : cachedSessionIndexCapturedAt,
            profileID: next.isEmpty ? nil : cachedSessionIndexProfileID
        )
    }

    func clearCachedSessionIndexPreviewState() {
        hasObservedLiveSessionIndexForActiveScope = false
        cancelPendingSessionIndexDiskCachePersist()
        setCachedSessionIndexState(previewIDs: [], capturedAt: nil, profileID: nil)
    }

    /// 防抖调度后台写盘（默认 1.5s），编码与原子写入均脱离 MainActor。
    func scheduleSessionIndexDiskCachePersist() {
        guard canPersistSessionIndexToDisk() else {
            cancelPendingSessionIndexDiskCachePersist()
            return
        }
        let hostScope = appStore.activeHostScope
        let generation = appStore.connectionGeneration
        let delay = sessionIndexDiskCacheDebounceNanoseconds
        sessionIndexDiskCachePersistTask?.cancel()
        sessionIndexDiskCachePersistTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // 写盘完成前保留可等待的任务。重新调度会取消旧任务，旧任务不得清除后继任务。
            defer {
                if !Task.isCancelled { self.sessionIndexDiskCachePersistTask = nil }
            }
            do {
                if delay > 0 {
                    try await self.sessionIndexDiskCacheSleep(delay)
                }
            } catch {
                return
            }
            guard !Task.isCancelled,
                  self.appStore.activeHostScope == hostScope,
                  self.appStore.connectionGeneration == generation,
                  self.canPersistSessionIndexToDisk()
            else {
                return
            }
            await self.persistSessionIndexSnapshotNow(for: hostScope.profileID)
        }
    }

    /// 切机或进入后台前立刻落盘已有联机索引，避免在防抖窗口内杀进程丢失最新快照。
    func flushPendingSessionIndexDiskCachePersist(for profileID: String? = nil) {
        let hadPendingTask = sessionIndexDiskCachePersistTask != nil
        cancelPendingSessionIndexDiskCachePersist()
        guard hadPendingTask || hasObservedLiveSessionIndexForActiveScope,
              canPersistSessionIndexToDisk() else {
            return
        }
        let targetProfileID = profileID ?? appStore.activeHostScope.profileID
        let payload = makeDiskCachePersistPayload(for: targetProfileID)
        if payload.records.isEmpty {
            sessionIndexDiskCache.remove(profileID: payload.profileID)
        } else {
            sessionIndexDiskCache.enqueueBackgroundSave(
                profileID: payload.profileID,
                records: payload.records,
                capturedAt: payload.capturedAt,
                now: payload.capturedAt
            )
        }
    }

    func persistSessionIndexSnapshotNow(for profileID: String? = nil) async {
        guard canPersistSessionIndexToDisk() else {
            return
        }
        let targetProfileID = profileID ?? appStore.activeHostScope.profileID
        let payload = makeDiskCachePersistPayload(for: targetProfileID)
        if payload.records.isEmpty {
            sessionIndexDiskCache.remove(profileID: payload.profileID)
            return
        }
        await sessionIndexDiskCache.saveInBackground(
            profileID: payload.profileID,
            records: payload.records,
            capturedAt: payload.capturedAt,
            now: payload.capturedAt
        )
    }

    func cancelPendingSessionIndexDiskCachePersist() {
        sessionIndexDiskCachePersistTask?.cancel()
        sessionIndexDiskCachePersistTask = nil
    }

    func removeSessionIndexDiskCache(profileID: String) {
        if appStore.activeHostScope.profileID == profileID {
            hasObservedLiveSessionIndexForActiveScope = false
            cancelPendingSessionIndexDiskCachePersist()
            setCachedSessionIndexState(previewIDs: [], capturedAt: nil, profileID: nil)
        }
        sessionIndexDiskCache.remove(profileID: profileID)
    }

    func removeWorkspaceFromSessionIndexDiskCache(projectID: String) {
        let profileID = appStore.activeHostScope.profileID
        sessionIndexDiskCache.removeWorkspace(
            projectID: projectID,
            profileID: profileID,
            now: sessionListNow()
        )
        if !cachedPreviewSessionIDs.isEmpty {
            let remaining = cachedPreviewSessionIDs.filter { id in
                sessionsByID[id]?.projectID != projectID
            }
            if remaining != cachedPreviewSessionIDs {
                setCachedSessionIndexState(
                    previewIDs: remaining,
                    capturedAt: remaining.isEmpty ? nil : cachedSessionIndexCapturedAt,
                    profileID: remaining.isEmpty ? nil : cachedSessionIndexProfileID
                )
            }
        }
    }

    func handleWorkspaceMarkedUnavailableForSessionIndexCache(projectID: String) {
        let profileID = appStore.activeHostScope.profileID
        sessionIndexDiskCache.removeWorkspace(
            projectID: projectID,
            profileID: profileID,
            now: sessionListNow()
        )
        guard !cachedPreviewSessionIDs.isEmpty else {
            return
        }
        let staleCachedIDs = Set(
            sessions.compactMap { session -> SessionID? in
                guard session.projectID == projectID,
                      cachedPreviewSessionIDs.contains(session.id) else {
                    return nil
                }
                return session.id
            }
        )
        guard !staleCachedIDs.isEmpty else {
            return
        }
        let remainingPreviewIDs = cachedPreviewSessionIDs.subtracting(staleCachedIDs)
        setCachedSessionIndexState(
            previewIDs: remainingPreviewIDs,
            capturedAt: remainingPreviewIDs.isEmpty ? nil : cachedSessionIndexCapturedAt,
            profileID: remainingPreviewIDs.isEmpty ? nil : cachedSessionIndexProfileID
        )
        let retained = sessions.filter { !staleCachedIDs.contains($0.id) || $0.id == selectedSessionID }
        if retained != sessions {
            sessions = retained
        }
    }

    func removeArchivedSessionFromDiskCache(sessionID: SessionID, profileID: String? = nil) {
        let targetProfileID = profileID ?? appStore.activeHostScope.profileID
        sessionIndexDiskCache.removeSessions(
            ids: [sessionID],
            profileID: targetProfileID,
            now: sessionListNow()
        )
        if targetProfileID == appStore.activeHostScope.profileID,
           cachedPreviewSessionIDs.contains(sessionID) {
            var next = cachedPreviewSessionIDs
            next.remove(sessionID)
            setCachedSessionIndexState(
                previewIDs: next,
                capturedAt: next.isEmpty ? nil : cachedSessionIndexCapturedAt,
                profileID: next.isEmpty ? nil : cachedSessionIndexProfileID
            )
        }
    }

    // MARK: - Private Helpers

    private func canPersistSessionIndexToDisk() -> Bool {
#if DEBUG
        guard !appStore.shouldSeedDebugWorkbenchUI, !isDebugWorkbenchUISeedActive else {
            return false
        }
#endif
        guard hasObservedLiveSessionIndexForActiveScope,
              appStore.isConfigured,
              !appStore.hasNoConfiguredHost,
              connectionTermination == nil,
              !appStore.requiresRePairing
        else {
            return false
        }
        return true
    }

    private func makeDiskCachePersistPayload(for profileID: String) -> (
        profileID: String,
        records: [CachedSessionIndexRecord],
        capturedAt: Date
    ) {
        let knownWorkspaceIDs = Set(recentWorkspaces.map(\.id))
            .subtracting(unavailableWorkspaceIDs)
        let records = sessions.compactMap { session -> CachedSessionIndexRecord? in
            guard !archivedSessionIDs.contains(session.id),
                  knownWorkspaceIDs.contains(session.projectID)
            else {
                return nil
            }
            return CachedSessionIndexRecord(
                session: session,
                isPinned: pinnedSessionIDs.contains(session.id)
            )
        }
        return (
            profileID: profileID,
            records: records,
            capturedAt: sessionListNow()
        )
    }

    private func setCachedSessionIndexState(
        previewIDs: Set<SessionID>,
        capturedAt: Date?,
        profileID: String?
    ) {
        setCachedPreviewSessionIDs(previewIDs)
        setCachedSessionIndexCapturedAt(capturedAt)
        cachedSessionIndexProfileID = profileID
    }
}
