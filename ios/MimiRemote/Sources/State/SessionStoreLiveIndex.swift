import Foundation

// 列表级实时状态（#683）。运行时只给被页面订阅的会话开邮箱；其余会话的状态推送——终端里的
// Claude 开始 / 结束处理、持有方退出、本 App 在别的页面发起的会话跑完——过去只进缓冲区，
// 列表要等下一次刷新才变。这里把这类推送直接并入 Store 里已有的行：只动状态与归属，
// 不碰标题、摘要和分页成员。
extension SessionStore {
    func installSessionIndexObserver() {
        contextStore.onHarnessRevocation = { [weak self] owner, members in
            guard let self, let owner, owner.host == self.appStore.activeHostScope,
                  let bundle = self.appStore.activeRuntimeBundle, owner.bundle == ObjectIdentifier(bundle) else { return }
            bundle.harness?.revokeHostInteractions(for: members)
            self.refreshHarnessAttention()
        }
        contextStore.onHarnessMembers = { [weak self] roster in
            guard let self else { return }
            self.appStore.memberIndex.replaceHarness(
                roster,
                requests: self.appStore.activeRuntimeBundle?.harness?.hostPendingInteractions() ?? []
            )
        }
        appStore.codexReceiptObserver = { [weak self] id, receipt in
            self?.acceptReceipt(receipt, for: id, source: .notification)
        }
        appStore.piBranchObserver = { [weak self] id in
            self?.piBranchChanged(sessionID: id)
        }
        appStore.sessionIndexObserver = { [weak self] session in
            self?.applyLiveSessionIndexUpdate(session)
        }
        appStore.a2uiArtifactObserver = { [weak self] event in
            self?.applyA2UIArtifactEvent(event)
        }
    }

    /// 终端首条消息还没有对应的列表行。只补查询已打开目录的 Pi 首屏，保留其他页和正在浏览的会话。
    func refreshDiscoveredPiSessions(cwd: String, workspaceID: String, host: HostScope) async {
        guard appStore.activeHostScope == host, WorkspaceMergedSessionRefreshScope.canLoadPages(in: self),
              let workspace = recentWorkspaces.first(where: { standardizedSessionListPath($0.path) == cwd }),
              workspaceID == "all" || workspaceID == workspace.id else { return }
        let generation = appStore.connectionGeneration
        let result = await sessionLibraryPage(workspace: workspace, runtimeProvider: "pi", hostScope: host)
        guard let page = result.page, !Task.isCancelled, !isAppInBackground else { return }
        let entry = SessionLibraryDirectoryBatchEntry(
            workspace: workspace, runtimeProvider: "pi", page: page,
            requestedCursor: result.requestedCursor, requestLineage: result.requestLineage
        )
        commitOrDeferSessionLibraryDirectoryBatch(
            [entry], hostScope: host, generation: generation, consistency: .fastIndexed,
            restartsFromFirst: false, settlement: nil
        )
    }

    /// 只更新 Store 里已经存在的行；新会话仍由列表刷新带入，避免别的工作区的会话被插到当前列表头部。
    /// 当前有前台连接的会话由事件链路负责，这里不重复写。
    func applyLiveSessionIndexUpdate(_ incoming: AgentSession) {
        guard let existing = sessionsByID[incoming.id], connectedSessionID != incoming.id else {
            return
        }
        if incoming.runtimeProvider != nil, existing.runtimeProvider != nil {
            guard let provider = SessionRuntimePresentation.listPresentation(for: incoming)?.kind,
                  SessionRuntimePresentation.listPresentation(for: existing)?.kind == provider else { return }
        }
        let previousSession = existing
        let wasRunning = existing.isRunning
        var didChange = false
        var clearedApproval = false
        var clearedUserInput = false
        if RuntimeFeatureSupport.isPi(incoming.runtimeProvider ?? incoming.source),
           RuntimeFeatureSupport.isPi(existing.runtimeProvider ?? existing.source) {
            piIndexObservedAtBySessionID[incoming.id] = sessionListNow()
        }
        updateSession(incoming.id) { item in
            let previous = item
            item.status = incoming.status
            item.activeTurnID = incoming.activeTurnID
            item.canAcceptDirectInput = incoming.canAcceptDirectInput
            item.claudeOwner = incoming.claudeOwner
            item.piModel = incoming.piModel
            if let writerHeldElsewhere = incoming.writerHeldElsewhere {
                item.writerHeldElsewhere = writerHeldElsewhere
            }
            if let incomingSync = incoming.externalSyncState {
                if incomingSync.lastSyncReason == .released
                    || incoming.canAcceptDirectInput == true
                    || incoming.writerHeldElsewhere == false {
                    item.externalSyncState = nil
                } else {
                    item.externalSyncState = incomingSync
                }
            } else if incoming.canAcceptDirectInput == true || incoming.writerHeldElsewhere == false {
                item.externalSyncState = nil
            }
            if item.writerHeldElsewhere != true {
                item.desktopTurn = nil
            } else if item.codexStateConnection != nil && item.desktopTurn == nil {
                item.desktopTurn = .unknown
            }
            item.cwdMissing = incoming.cwdMissing
            // 待处理的审批 / 补充输入也以快照为准：别的客户端答复后会话转为运行或空闲，
            // 这里不清掉旧请求，列表就会一直把它归在「待你处理」。仍在等待但快照没带载荷
            // （列表快照不含请求正文）时保留已有的可操作请求。
            let waitsForApproval = incoming.status == SessionStatus.waitingForApproval.rawValue
            item.pendingApproval = waitsForApproval ? (incoming.pendingApproval ?? item.pendingApproval) : nil
            let waitsForInput = incoming.status == SessionStatus.waitingForInput.rawValue
            item.pendingUserInput = waitsForInput ? (incoming.pendingUserInput ?? item.pendingUserInput) : nil
            if let updatedAt = incoming.updatedAt, updatedAt > (item.updatedAt ?? .distantPast) {
                item.updatedAt = updatedAt
                item.advancePiListActivity()
            }
            clearedApproval = previous.pendingApproval != nil && item.pendingApproval == nil
            clearedUserInput = previous.pendingUserInput != nil && item.pendingUserInput == nil
            didChange = item != previous
        }
        let hasExternalSyncSignal = incoming.externalSyncState?.lastSyncReason == .transcriptGrowth
            || incoming.externalSyncState?.lastSyncReason == .released
            || (incoming.externalSyncState?.transcriptRevision != nil
                && incoming.externalSyncState?.transcriptRevision != previousSession.externalSyncState?.transcriptRevision)
        if existing.codexStateConnection != nil {
            prepareCodexSyncScope()
            if sessionsByID[incoming.id]?.writerHeldElsewhere == true {
                if hasExternalSyncSignal || existing.writerHeldElsewhere != true {
                    codexSessionSync.changed.insert(incoming.id)
                }
            } else {
                codexSessionSync.lastSuccess[incoming.id] = nil
                codexSessionSync.unconfirmed[incoming.id] = nil
                codexSessionSync.confirmedRunning[incoming.id] = nil
                codexSessionSync.changed.remove(incoming.id)
            }
        }
        guard didChange || hasExternalSyncSignal else {
            return
        }
        if didChange {
            if clearedApproval {
                clearPendingApprovalDecisions(sessionID: incoming.id)
                if let parentID = incoming.parentThreadID?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !parentID.isEmpty {
                    contextStore.setSubagentPendingApproval(
                        parentSessionID: parentID,
                        childSessionID: incoming.id,
                        approval: nil,
                        nickname: incoming.agentNickname,
                        role: incoming.agentRole,
                        resolvedApprovalID: previousSession.pendingApproval?.id
                    )
                }
            }
            if clearedUserInput {
                clearPendingUserInputResponses(sessionID: incoming.id)
            }
            if incoming.status == SessionStatus.completed.rawValue {
                markSessionLocallyCompleted(
                    incoming.id,
                    completedTurnIDs: [existing.activeTurnID],
                    updatedAt: incoming.updatedAt
                )
            } else if Self.isRunningStatus(incoming.status) {
                clearLocalCompletionMark(incoming.id)
            }
            if !Self.isRunningStatus(incoming.status) {
                clearRuntimeActivity(sessionID: incoming.id)
            }
            contextStore.updateStatus(sessionID: incoming.id, status: incoming.status)
            // sessions 提交时 rebuildSessionIndexes 已同步完成与未读，批内也由最终提交统一处理。
            if wasRunning, sessionsByID[incoming.id]?.isRunning == false {
                // 与有页面订阅的会话一样，回合结束后补一次列表对账，取回服务端的权威时间与摘要。
                scheduleSessionListReconciliation(projectID: existing.projectID)
            }
        }
        if let updated = sessionsByID[incoming.id] {
            handleExternalSessionStatusUpdate(
                sessionID: incoming.id,
                previous: previousSession,
                updated: updated,
                syncState: incoming.externalSyncState
            )
        }
    }
}

extension AppStore {
    /// 退役 bundle 的迟到快照不能写进新主机的列表：回调时核对它仍是当前 bundle。
    func installSessionIndexObserver(on bundle: AppServerRuntimeBundle) {
        let runtime = bundle.codex
        let receive: @Sendable (SessionID, CodexReadReceipt) -> Void = { [weak self, weak runtime] id, receipt in
            Task { @MainActor in
                guard let self, let runtime, self.activeRuntimeBundle?.codex === runtime,
                      runtime.isCurrentReceiptConnection(receipt.connectionID) else { return }
                self.codexReceiptObserver?(id, receipt)
            }
        }
        Task { await runtime.setReceiptObserver(receive) }
        if let pi = try? bundle.runtime(for: "pi") {
            Task {
                await pi.setPiHistoryObserver { [weak self, weak bundle] change in
                    Task { @MainActor in
                        guard let self, let bundle, self.activeRuntimeBundle === bundle else { return }
                        switch change {
                        case .list(let cwd): self.piThreadListChanges.send(cwd)
                        case .branch(let id): self.piBranchObserver?(id)
                        }
                    }
                }
            }
        }
        bundle.setSessionIndexObserver { [weak self, weak bundle] session in
            Task { @MainActor in
                guard let self, let bundle, self.activeRuntimeBundle === bundle else { return }
                self.sessionIndexObserver?(session)
            }
        }
    }

    func installMemberIndexObserver(on bundle: AppServerRuntimeBundle) {
        bundle.setMemberIndexObserver { [weak self, weak bundle] update in
            // Preserve delivery order from each runtime across reset/reconnect.
            DispatchQueue.main.async { [weak self, weak bundle] in
                guard let self, let bundle, self.activeRuntimeBundle === bundle else { return }
                self.memberIndex.receive(update)
            }
        }
    }

    /// 仅转发当前活跃 bundle 的 A2UI 授权与吊销事件，按 FIFO 串行主队列保序投递，
    /// 避免旧连接迟到的 `.granted` 越过 `.cleared` 污染新连接状态。
    func installA2UIArtifactObserver(on bundle: AppServerRuntimeBundle) {
        bundle.setA2UIArtifactObserver { [weak self, weak bundle] event in
            DispatchQueue.main.async { [weak self, weak bundle] in
                guard let self, let bundle, self.activeRuntimeBundle === bundle else { return }
                self.a2uiArtifactObserver?(event)
            }
        }
    }

    /// 网关意外断线（如 `agentd` 重启）后标记能力待补查，并在下一次建连前先刷新 `/api/version`。
    func installCapabilityLifecycleHooks(on bundle: AppServerRuntimeBundle) {
        bundle.setUnexpectedDisconnectObserver { [weak self, weak bundle] in
            Task { @MainActor in
                guard let self, let bundle, self.activeRuntimeBundle === bundle else { return }
                self.needsCapabilityRefreshAfterDisconnect = true
            }
        }
        bundle.setBeforeConnectCapabilitySync { [weak self, weak bundle] in
            guard let self, let bundle else { return }
            await self.refreshCapabilitiesBeforeConnect(for: bundle)
        }
    }

    private func refreshCapabilitiesBeforeConnect(for bundle: AppServerRuntimeBundle) async {
        guard activeRuntimeBundle === bundle else { return }
        await refreshCapabilitiesIfNeededBeforeConnect()
    }
}
