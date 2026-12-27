import Combine
import Foundation

// Stale-While-Revalidate 本地轻量会话索引磁盘缓存集成：
// - 冷启动及切机时同步回放记住工作区的轻量会话（运行/等待态保守降级）；
// - 联机页逐行确认命中项，权威分页完整结束后按工作区和运行时清理剩余预览，并防抖后台写盘；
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
                // 撤权不会自动改变连接代次。滚动结束时，旧页和随页回执都不能恢复已清除的预览。
                self.deferredSessionLibraryCommits.removeAll()
                self.codexSessionSync.deferredNotices.removeAll()
                self.removeSessionIndexDiskCache(profileID: self.appStore.activeHostScope.profileID)
            }
    }

    func isCachedPreviewSession(_ sessionID: SessionID) -> Bool {
        cachedPreviewSessionIDs.contains(sessionID)
    }

    /// 延迟点击和场景恢复均以当前索引为准。命中联机行时直接使用最新能力和回执。
    func currentSessionMatchingPreview(_ preview: AgentSession) -> AgentSession? {
        guard connectionTermination == nil, !appStore.requiresRePairing,
              let current = sessionsByID[preview.id],
              !current.isUnavailableSessionPreview,
              current.projectID == retainedWorkspaceID(for: preview.projectID),
              SessionIndexStore.isSession(current, inRuntime: preview.runtimeProvider ?? preview.source),
              !unavailableWorkspaceIDs.contains(current.projectID),
              !archivedSessionIDs.contains(current.id) else { return nil }
        return current
    }

    func isListableLiveSession(_ session: AgentSession) -> Bool {
        isListableSession(session) && !cachedPreviewSessionIDs.contains(session.id)
    }

    /// 暖快照仅覆盖首屏。重叠行保留内存内容及磁盘原确认时间，其余有效磁盘行仍按预览回放。
    func hydrateSessionIndexFromDiskCacheIfNeeded(warmSnapshot: HostWarmSnapshot? = nil) {
#if DEBUG
        guard !appStore.shouldSeedDebugWorkbenchUI, !isDebugWorkbenchUISeedActive else {
            return
        }
#endif
        // 仅已保存且归属明确的档案可以跨进程复用。旧版单连接共用 legacy，临时开发档案只在内存中有效。
        guard appStore.activeConnectionProfile?.id == appStore.activeHostScope.profileID,
              appStore.ephemeralLocalProfileID != appStore.activeHostScope.profileID,
              connectionTermination == nil,
              !appStore.requiresRePairing,
              sessions.isEmpty || warmSnapshot != nil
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
            let confirmedAt = record.lastConfirmedAt ?? snapshot.capturedAt
            if let warm = sessionsByID[record.id] {
                guard warm.projectID == workspace.id,
                      SessionIndexStore.isSession(warm, inRuntime: record.runtimeProvider) else { continue }
                // 跨电脑只复用内存与同档案有效磁盘行共同确认的别名，不改变实时目录成员。
                if warmSnapshot?.offlineAliasSessionIDs.contains(record.id) == true {
                    let key = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: record.runtimeProvider)
                    sessionIndexWarmAliases[record.id] = (key, warm.dir)
                }
                sessionIndexConfirmedAtByID[record.id] = confirmedAt
                continue
            }
            var preview = record.hydratedSession(in: workspace)
            preview.sessionIndexPreviewOrigin = sessionIndexPreviewOrigin
            hydratedSessions.append(preview)
            sessionIndexConfirmedAtByID[record.id] = confirmedAt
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
        sessions.append(contentsOf: hydratedSessions)
        // 已展示过可用列表，本轮首个实时页撤下最后一条缓存后也不能再退回三秒加载页。
        if isShowingCachedSessionIndex {
            settleInitialSessionLibrary(profileID: profileID)
        }
    }

    /// 先用带缓存标记的旧行准备新页，再一次性提交。不要先删缺失行并单独触发
    /// sessions.didSet，否则命中行仍是降级的 idle，却会被已读逻辑当作刚刚完成。
    func commitLiveSessionIndex(_ next: [AgentSession], liveIDs: Set<SessionID>) {
        // 撤权前已发出的页也可能随后才返回。
        guard connectionTermination == nil, !appStore.requiresRePairing else { return }
        let confirmsPreview = !cachedPreviewSessionIDs.isDisjoint(with: liveIDs)
        clearCachedPreviewMarkers(for: liveIDs)
        if next != sessions {
            sessions = next
        } else if confirmsPreview {
            // 缓存和联机行完全相同也要首次同步真实已读状态。
            synchronizeHistoryReadStates()
        }
        scheduleSessionIndexDiskCachePersist()
    }

    /// 快速索引、欠填页和单独的末页均不能证明其余预览已删除。
    /// 只跟踪同一主机、工作区和运行时从权威首页连续推进的可信游标。
    func completedSessionIndexScope(
        for workspace: AgentWorkspace,
        runtimeProvider: String,
        page: SessionsPage,
        consistency: SessionListConsistency,
        requestedCursor: String?
    ) -> WorkspaceDirectorySessionScopeKey? {
        guard !cachedPreviewSessionIDs.isEmpty, consistency == .authoritative else { return nil }
        let scope = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: runtimeProvider)
        guard requestedCursor == nil || sessionIndexNextCursorByScope[scope] == requestedCursor else { return nil }
        sessionIndexNextCursorByScope.removeValue(forKey: scope)
        guard SessionListMeta.resolvedIntegrity(
            from: page.listMeta, runtimeProvider: runtimeProvider, isControlledGlobal: false
        ) == .trusted,
              SessionListMeta.resolvedDisposition(from: page.listMeta, isControlledGlobal: false) == .advance
        else { return nil }
        if page.hasMore {
            if let next = page.nextCursor, !next.isEmpty, next != requestedCursor {
                sessionIndexNextCursorByScope[scope] = next
            }
            return nil
        }
        return page.nextCursor == nil ? scope : nil
    }

    /// 已完整取回的范围内，仅移除未命中且没有本地保留理由的预览。
    func staleCachedPreviewSessionIDs(
        in candidateSessions: [AgentSession],
        scope: WorkspaceDirectorySessionScopeKey,
        keepingLiveIDs liveIDs: Set<SessionID>
    ) -> Set<SessionID> {
        guard !cachedPreviewSessionIDs.isEmpty else { return [] }
        var stale = Set<SessionID>()
        for session in candidateSessions {
            guard cachedPreviewSessionIDs.contains(session.id),
                  session.projectID == scope.workspaceID,
                  SessionIndexStore.isSession(session, inRuntime: scope.runtimeProvider),
                  !liveIDs.contains(session.id),
                  session.id != selectedSessionID,
                  session.id != selectedCarStatusSession?.sessionID,
                  !controlledGlobalSessionIDs.contains(session.id),
                  recentActivityProjectionBySessionID[session.id] == nil else {
                continue
            }
            stale.insert(session.id)
        }
        return stale
    }

    // 网络恢复有时先对账，再拉列表。只唤醒刚获得联机确认的待发项，等本次索引提交完成。
    // 如果正常首屏流程已开始对账，由它接管同一批 ID，避免重复读取历史。
    func resumeQueueAfterPreviewConfirmation(_ confirmed: Set<SessionID>) {
        let ids = confirmed.filter { queuedRunningTurnsBySessionID[$0]?.isEmpty == false }
        guard !ids.isEmpty else { return }
        queuedPreviewRecoveryIDs.formUnion(ids)
        let host = appStore.activeHostScope
        let profile = currentQueuedTurnProfileID
        let pathGeneration = networkPathGeneration
        let origin = sessionIndexPreviewOrigin
        Task { @MainActor [weak self] in
            guard let self, host == self.appStore.activeHostScope,
                  origin == self.sessionIndexPreviewOrigin, profile == self.currentQueuedTurnProfileID,
                  pathGeneration == self.networkPathGeneration else { return }
            let waiting = ids.intersection(self.queuedPreviewRecoveryIDs).filter { id in
                guard let session = self.sessionsByID[id] else { return false }
                return session.cwdMissing != true
            }
            self.queuedPreviewRecoveryIDs.subtract(waiting)
            guard !waiting.isEmpty, !self.isAppInBackground else { return }
            await self.reconcilePersistedQueuedTurns(only: waiting)
        }
    }

    /// 仅解除缓存预览标记（不直接改写 `sessions`，供批量目录提交在单次 `sessions` 赋值前使用）。
    func clearCachedPreviewMarkers(for liveIDs: Set<SessionID>) {
        guard connectionTermination == nil, !appStore.requiresRePairing,
              appStore.activeConnectionProfile?.id == appStore.activeHostScope.profileID,
              appStore.ephemeralLocalProfileID != appStore.activeHostScope.profileID else { return }
        let previouslyCached = cachedPreviewSessionIDs.intersection(liveIDs)
            .union(invalidatedSessionPreviewIDs.intersection(liveIDs))
        invalidatedSessionPreviewIDs.subtract(liveIDs)
        // 第一页可能只确认目录暂时缺失。下一次有效列表或推送再唤醒，不靠定时查询。
        let pending = queuedPreviewRecoveryIDs.intersection(liveIDs)
        resumeQueueAfterPreviewConfirmation(previouslyCached.union(pending))
        hasObservedLiveSessionIndexForActiveScope = true
        let now = sessionListNow()
        // 全局发现或状态推送可以更新内容，但不能替代目录查询给旧别名续期。
        for id in liveIDs where sessionIndexWarmAliases[id] == nil {
            sessionIndexConfirmedAtByID[id] = now
        }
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
        if !queuedPreviewRecoveryIDs.isEmpty {
            queuedPreviewRecoveryIDs.formIntersection(validSessionIDs)
        }
        if !sessionIndexWarmAliases.isEmpty {
            sessionIndexWarmAliases = sessionIndexWarmAliases.filter { validSessionIDs.contains($0.key) }
        }
        if !sessionIndexConfirmedAtByID.isEmpty, !sessionIndexConfirmedAtByID.keys.allSatisfy(validSessionIDs.contains) {
            sessionIndexConfirmedAtByID = sessionIndexConfirmedAtByID.filter { validSessionIDs.contains($0.key) }
        }
        guard !cachedPreviewSessionIDs.isEmpty else { return }
        // 乐观归档只改变可见性，失败后还要恢复同一条预览。
        let next = cachedPreviewSessionIDs.intersection(validSessionIDs)
        guard next != cachedPreviewSessionIDs else { return }
        setCachedSessionIndexState(
            previewIDs: next,
            capturedAt: next.isEmpty ? nil : cachedSessionIndexCapturedAt,
            profileID: next.isEmpty ? nil : cachedSessionIndexProfileID
        )
    }

    func clearCachedSessionIndexPreviewState() {
        // 普通联机确认要允许进行中的点击继续打开新行。撤权和切机则拒绝整批旧点击。
        sessionIndexPreviewOrigin = UUID()
        hasObservedLiveSessionIndexForActiveScope = false
        sessionIndexConfirmedAtByID.removeAll()
        invalidatedSessionPreviewIDs.removeAll()
        previewRecoverySearchReads.removeAll()
        queuedPreviewRecoveryIDs.removeAll()
        sessionIndexWarmAliases.removeAll()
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

    // 横滑期间列表仍显示旧行。快照只排除已明确撤权的 ID，保留本轮目录仍确认的会话。
    func deferredGlobalRevocations(for host: HostScope) -> Set<SessionID> {
        var revoked = Set<SessionID>()
        for case let .controlledGlobal(_, _, ids, _, scope, _, _) in deferredSessionLibraryCommits where scope == host {
            revoked.formUnion(ids)
        }
        return revoked
    }

    /// 切机或进入后台前立刻落盘已有联机索引，避免在防抖窗口内杀进程丢失最新快照。
    func flushPendingSessionIndexDiskCachePersist(for hostScope: HostScope? = nil) {
        let host = hostScope ?? appStore.activeHostScope
        let hadPendingTask = sessionIndexDiskCachePersistTask != nil
        cancelPendingSessionIndexDiskCachePersist()
        guard hadPendingTask || hasObservedLiveSessionIndexForActiveScope,
              canPersistSessionIndexToDisk() else {
            // 暖切回后还没有新页，不能重写整份索引，但旧快照也不能再回放撤权行。
            let revoked = deferredGlobalRevocations(for: host)
            if !revoked.isEmpty {
                sessionIndexDiskCache.removeSessions(ids: revoked, profileID: host.profileID, now: sessionListNow())
            }
            return
        }
        let payload = makeDiskCachePersistPayload(for: host)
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
        let hostScope = appStore.activeHostScope
        guard profileID == nil || profileID == hostScope.profileID else { return }
        let payload = makeDiskCachePersistPayload(for: hostScope)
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
            activeSessionIndexInvalidationGeneration &+= 1
            // 撤销凭据时，磁盘回放的行不能变成无标记的联机行或进入内存暖快照。
            if cachedSessionIndexProfileID == profileID, !cachedPreviewSessionIDs.isEmpty {
                sessions = sessions.filter { !cachedPreviewSessionIDs.contains($0.id) }
            }
            clearCachedSessionIndexPreviewState()
        }
        hostWarmSnapshotCache.remove(profileID: profileID)
        sessionIndexDiskCache.remove(profileID: profileID)
    }

    func removeWorkspaceFromSessionIndexDiskCache(projectID: String) {
        invalidateSessionListRequests(for: projectID)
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
                invalidatedSessionPreviewIDs.formUnion(cachedPreviewSessionIDs.subtracting(remaining))
                setCachedSessionIndexState(
                    previewIDs: remaining,
                    capturedAt: remaining.isEmpty ? nil : cachedSessionIndexCapturedAt,
                    profileID: remaining.isEmpty ? nil : cachedSessionIndexProfileID
                )
            }
        }
    }

    func handleWorkspaceMarkedUnavailableForSessionIndexCache(projectID: String) {
        invalidateSessionListRequests(for: projectID)
        let profileID = appStore.activeHostScope.profileID
        sessionIndexDiskCache.removeWorkspace(
            projectID: projectID,
            profileID: profileID,
            now: sessionListNow()
        )
        // 解除不可用标记也可能只是下一次探测超时。旧联机行与预览均须重新确认才能写盘。
        var hasPreview = false
        for row in sessions where row.projectID == projectID {
            sessionIndexConfirmedAtByID.removeValue(forKey: row.id)
            sessionIndexWarmAliases.removeValue(forKey: row.id)
            if cachedPreviewSessionIDs.contains(row.id), !row.isUnavailableSessionPreview {
                invalidatedSessionPreviewIDs.insert(row.id)
                hasPreview = true
            }
        }
        guard hasPreview else { return }
        // 仅保留已打开的只读详情。不改变选择代次，避免打断正在打开的新会话或通知。
        sessions = sessions.compactMap { row -> AgentSession? in
            guard row.projectID == projectID, cachedPreviewSessionIDs.contains(row.id) else { return row }
            guard row.id == selectedSessionID else { return nil }
            var retained = row
            retained.isUnavailableSessionPreview = true
            return retained
        }
    }

    func removeArchivedSessionFromDiskCache(sessionID: SessionID, profileID: String? = nil) {
        let targetProfileID = profileID ?? appStore.activeHostScope.profileID
        sessionIndexDiskCache.removeSessions(
            ids: [sessionID],
            profileID: targetProfileID,
            now: sessionListNow()
        )
        // 归档不等于联机确认。已隐藏的预览仍须保留身份，避免撤销归档或切机时误判完成。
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

    /// 新建与增量页只确认本次命中的 ID。权威首页即使没有改变成员集合，也会替换旧目录依据。
    func reconcileSessionIndexWarmAliases(
        in scope: WorkspaceDirectorySessionScopeKey, pageIDs: Set<SessionID>, replacing: Bool
    ) {
        guard !sessionIndexWarmAliases.isEmpty else { return }
        sessionIndexWarmAliases = sessionIndexWarmAliases.filter { id, alias in
            alias.scope != scope || (!replacing && !pageIDs.contains(id))
        }
    }

    // 远端 Mac 的系统别名由工作区存储统一规范化。含父级跳转的路径可能跨越符号链接，
    // 此时不能单靠客户端折叠路径来判断归属。
    func matchesSessionIndexDirectory(_ dir: String, _ workspacePath: String) -> Bool {
        guard !dir.isEmpty, !workspacePath.isEmpty else { return false }
        if dir == workspacePath { return true }
        guard !dir.split(separator: "/").contains(".."),
              !workspacePath.split(separator: "/").contains("..") else { return false }
        return WorkspacePathIdentity.normalizedPath(dir) == WorkspacePathIdentity.normalizedPath(workspacePath)
    }

    enum SessionIndexDirectoryEvidence {
        case local, directory, warmAlias, missing
    }

    // 通知和全局发现可以借用根项目 ID。离线行没有原始 cwd，不能把外部工作树当作根目录。
    func sessionIndexDirectoryEvidence(
        for session: AgentSession, in workspace: AgentWorkspace, host: HostScope
    ) -> SessionIndexDirectoryEvidence {
        if !session.hasInferredNotificationDirectory, !controlledGlobalSessionIDs.contains(session.id),
           matchesSessionIndexDirectory(session.dir, workspace.path) { return .local }
        let key = WorkspaceDirectorySessionScopeKey(
            hostScope: host, workspaceID: workspace.id, workspacePath: standardizedSessionListPath(workspace.path),
            runtimeProvider: Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source)
        )
        if workspaceDirectorySessionIDsByKey[key]?.contains(session.id) == true { return .directory }
        if let alias = sessionIndexWarmAliases[session.id], alias.scope == key, alias.dir == session.dir {
            return .warmAlias
        }
        return .missing
    }

    private func makeDiskCachePersistPayload(for hostScope: HostScope) -> (
        profileID: String,
        records: [CachedSessionIndexRecord],
        capturedAt: Date
    ) {
        let profileID = hostScope.profileID
        // 切机提交后 AppStore 已指向新电脑，目录依据仍属于待保存的那一台。
        let preferences = committedSessionListPreferences(profileID: profileID)
        let now = sessionListNow()
        // 先按活动时间裁剪，再生成预算内的磁盘记录。
        let revoked = deferredGlobalRevocations(for: hostScope)
        let eligible = sessions.compactMap { session -> AgentSession? in
            guard !revoked.contains(session.id),
                  let confirmedAt = sessionIndexConfirmedAtByID[session.id],
                  now.timeIntervalSince(confirmedAt) <= sessionIndexDiskCache.configuration.ttl,
                  !preferences.archivedSessionIDs.contains(session.id),
                  !unavailableWorkspaceIDs.contains(session.projectID),
                  let workspace = workspacesByID[session.projectID],
                  CachedSessionIndexRecord.canCache(session),
                  sessionIndexDirectoryEvidence(for: session, in: workspace, host: hostScope) != .missing
            else { return nil }

            // 本地投影可能尚未提交，不能让它改变离线排序。
            var remote = session
            if let projection = listProjectionBySessionID[session.id] {
                remote.updatedAt = projection.baseRemoteUpdatedAt
            }
            if let projection = recentActivityProjectionBySessionID[session.id] {
                remote.recencyAt = projection.baseDisplayedRecencyAt
            }
            return remote
        }
        let limit = sessionIndexDiskCache.configuration.maxSessionsPerHost
        let newest = eligible.count > limit ? SessionIndexStore.sortedSessions(eligible) : eligible
        let records = newest.prefix(limit).compactMap { session -> CachedSessionIndexRecord? in
            var record = CachedSessionIndexRecord(
                session: session,
                isPinned: preferences.pinnedSessionIDs.contains(session.id)
            )
            record?.lastConfirmedAt = sessionIndexConfirmedAtByID[session.id]
            return record
        }
        return (
            profileID: profileID,
            records: records,
            capturedAt: now
        )
    }

    private func setCachedSessionIndexState(
        previewIDs: Set<SessionID>,
        capturedAt: Date?,
        profileID: String?
    ) {
        if previewIDs.isEmpty { sessionIndexNextCursorByScope.removeAll() }
        setCachedPreviewSessionIDs(previewIDs)
        let oldest = previewIDs.compactMap { sessionIndexConfirmedAtByID[$0] }.min()
        setCachedSessionIndexCapturedAt(oldest ?? capturedAt)
        cachedSessionIndexProfileID = profileID
    }
}
