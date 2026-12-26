import Foundation

struct CodexConfirmedDesktopTurn: Equatable {
    let connection: UUID
    let turnID: String
}

struct CodexSessionSync {
    var scope: HostScope?
    var newestReceipt: [SessionID: UInt64] = [:]
    var lastBatch: Date = .distantPast
    var pendingEdits: Set<SessionID> = []
    var manualUnread: [SessionID: SessionSelectionLease] = [:]
    var changed: Set<SessionID> = []
    var lastCheck: [SessionID: Date] = [:]
    var lastSuccess: [SessionID: Date] = [:]
    var unconfirmed: [SessionID: DesktopTurnSample] = [:]
    /// 单独保存已在当前连接核实的运行回合身份，过期撤下展示态时不丢失，
    /// 以便超过 5 分钟的静默长任务在回前台复查后恢复「进行中」。
    var confirmedRunning: [SessionID: CodexConfirmedDesktopTurn] = [:]

    mutating func prune(_ valid: Set<SessionID>) {
        newestReceipt = newestReceipt.filter { valid.contains($0.key) }
        manualUnread = manualUnread.filter { valid.contains($0.key) }
        changed.formIntersection(valid)
        lastCheck = lastCheck.filter { valid.contains($0.key) }
        unconfirmed = unconfirmed.filter { valid.contains($0.key) }
        lastSuccess = lastSuccess.filter { valid.contains($0.key) }
        confirmedRunning = confirmedRunning.filter { valid.contains($0.key) }
    }
}

extension AgentSession {
    var blocksHistoryRead: Bool {
        isRunning || isLocalDraft || activityState.isRunning || activityState.needsYou
    }

    var completedDesktopTurnID: TurnID? {
        guard case let .ended(id) = desktopTurn else { return nil }
        return id
    }

    /// 探测过期只撤下运行提示。仍待确认的这一轮可能已收到回执，
    /// 先保留它，不把更早的未读结果或手动标记一起隐藏。
    func defersDesktopReceipt(_ state: SessionHistoryReadState?) -> Bool {
        guard desktopTurn == .unknown, state?.pendingExternalTurn == true,
              case let .turn(id) = codexReceipt?.position else { return false }
        return id == state?.pendingTurnID
    }
}

extension SessionStore {
    func prepareCodexSyncScope() {
        let scope = appStore.activeHostScope
        if codexSessionSync.scope != scope { codexSessionSync = CodexSessionSync(scope: scope) }
    }

    // The scan keeps the better title and history. A faster index refresh can
    // still carry a newer receipt or lock hint independently of updatedAt.
    func preservingScannedContent(_ existing: AgentSession, refreshing incoming: AgentSession) -> AgentSession {
        var base = sessionPreservingSubagentOwnership(existing, withKnown: incoming)
        guard let connection = incoming.codexStateConnection else { return base }
        base.codexStateConnection = connection
        base.codexReceipt = incoming.codexReceipt
        base.writerHeldElsewhere = incoming.writerHeldElsewhere ?? existing.writerHeldElsewhere
        return base
    }

    func reconcileCodexState(_ session: inout AgentSession) {
        guard session.codexStateConnection != nil || session.runtimeProvider == "codex" || session.source == "codex" else { return }
        prepareCodexSyncScope()
        let id = session.id
        let previous = sessionsByID[id]
        if session.codexStateConnection == nil, previous?.runtimeProvider == session.runtimeProvider {
            session.codexStateConnection = previous?.codexStateConnection
        }
        guard let connection = session.codexStateConnection else { return }
        if session.writerHeldElsewhere == nil, previous?.codexStateConnection == connection,
           previous?.writerHeldElsewhere == true, codexSessionSync.lastSuccess[id] != nil {
            // A list refresh can lack a verdict for the same reason as a probe.
            // Do not drop a running row between two successful checks.
            session.writerHeldElsewhere = true
        }
        if session.writerHeldElsewhere == true {
            if previous?.codexStateConnection == connection, previous?.writerHeldElsewhere == true {
                session.desktopTurn = previous?.desktopTurn ?? .unknown
            } else {
                session.desktopTurn = .unknown
                codexSessionSync.unconfirmed[id] = nil
                if previous?.writerHeldElsewhere == false { codexSessionSync.changed.insert(id) }
                codexSessionSync.lastCheck[id] = nil
                codexSessionSync.lastSuccess[id] = nil
                codexSessionSync.confirmedRunning[id] = nil
            }
        } else {
            session.desktopTurn = nil
            codexSessionSync.unconfirmed[id] = nil
            codexSessionSync.lastSuccess[id] = nil
            codexSessionSync.confirmedRunning[id] = nil
            codexSessionSync.changed.remove(id)
        }
        reconcileReceipt(&session, connection: connection)
    }

    private func reconcileReceipt(_ session: inout AgentSession, connection: UUID) {
        let id = session.id
        let previous = sessionsByID[id]
        if let value = session.codexReceipt, value.connectionID == connection,
           value.observed >= (codexSessionSync.newestReceipt[id] ?? 0) {
            codexSessionSync.newestReceipt[id] = value.observed
            if let prior = previous?.codexReceipt, prior.sameVersion(as: value) {
                session.codexReceipt = prior
            } else if value.position != .manual {
                codexSessionSync.manualUnread[id] = nil
            } else if selectedSessionID == id, previous?.codexReceipt != nil {
                codexSessionSync.manualUnread[id] = currentSelectionLease()
            }
        } else {
            // Incomplete snapshots (including search and reconnect) cannot
            // clear an existing mark. A prior connection's receipt is read-only.
            session.codexReceipt = previous?.codexReceipt
        }
    }

    func acceptReceipt(_ value: CodexReadReceipt, for id: SessionID) {
        acceptReceipts([id: value])
    }

    func acceptReceipts(_ values: [SessionID: CodexReadReceipt]) {
        guard !values.isEmpty else { return }
        prepareCodexSyncScope()
        var next = sessions
        var changed = false
        for (id, value) in values {
            guard let index = sessionIndexByID[id], next.indices.contains(index),
                  next[index].codexStateConnection == value.connectionID else { continue }
            let old = next[index].codexReceipt
            next[index].codexReceipt = value
            reconcileReceipt(&next[index], connection: value.connectionID)
            if next[index].codexReceipt != old { changed = true }
        }
        if changed { sessions = next }
    }

    func submitReceipt(_ session: AgentSession, read: Bool, visibleTurn: String?) async {
        prepareCodexSyncScope()
        let id = session.id
        let host = appStore.activeHostScope
        guard let seen = session.codexReceipt, seen.unread == read,
              let current = sessionsByID[id], current.codexReceipt?.sameVersion(as: seen) == true,
              canChangeHistoryReadState(current),
              let bundle = appStore.activeRuntimeBundle,
              codexSessionSync.pendingEdits.insert(id).inserted else { return }
        defer {
            if appStore.activeHostScope == host { codexSessionSync.pendingEdits.remove(id) }
        }
        do {
            let value = try await bundle.codex.editReceipt(id: id, seen: seen, read: read, visibleTurn: visibleTurn)
            guard appStore.activeHostScope == host, appStore.activeRuntimeBundle === bundle else { return }
            acceptReceipt(value, for: id)
        } catch {
            guard !Task.isCancelled, appStore.activeHostScope == host,
                  appStore.activeRuntimeBundle === bundle else { return }
            // A lost ACK and a conflict both require a fresh read. Never replay
            // this action with a revision the user has not seen.
            if let fresh = await bundle.codex.refreshReceipt(id: id, on: seen.connectionID),
               appStore.activeHostScope == host, appStore.activeRuntimeBundle === bundle {
                acceptReceipt(fresh, for: id)
            }
            if visibleTurn == nil, appStore.activeHostScope == host,
               sessionsByID[id]?.codexReceipt?.unread == read {
                statusMessage = L10n.text("ui.read_mark_not_applied")
            }
        }
    }

    /// 等待尚未结束的回执操作或校准本机历史后，仍只确认用户看到的版本，不继承新版本。
    func visibleSessionReadyToRead(_ target: VisibleSessionResult) async -> AgentSession? {
        guard let id = target.lease.sessionID else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var checkedHistory = false
        while !Task.isCancelled, isSelectionLeaseCurrent(target.lease), notificationNavigation.reading == nil,
              let session = sessionsByID[id], session.codexStateConnection == target.connectionID,
              session.codexReceipt == target.receipt, !session.blocksHistoryRead,
              isHistorySessionUnread(session), codexSessionSync.manualUnread[id] != target.lease {
            if target.connectionID == nil {
                // 本机水位没有服务端版本冲突保护。停留计时期间列表可能已经推进到下一轮。
                guard let pending = deferredNotificationRead, pending.lease == target.lease, session.codexReceipt == nil,
                      let local = target.local, local.completion == historyReadStateBySessionID[id]?.latestCompletion,
                      local.revision == conversationStore.timelineSource(for: id).revision else { return nil }
                if let turn = local.completion.turnID { return turn == target.turnID ? session : nil }
                if canReuseLoadedHistory(for: session, loadMode: .full) {
                    return pending.replyID == local.replyID ? session : nil
                }
                // 列表可能只是晚于正文更新。只补查一次；正文变化须等新行实际可见后重新计时。
                guard !checkedHistory, hasLoadedFullHistorySnapshot(sessionID: id),
                      let signature = historyLoadedSignatureBySessionID[id], signature != HistoryLoadSignature(session: session),
                      await loadHistory(for: session, quiet: true) else { return nil }
                checkedHistory = true
                continue
            }
            if !codexSessionSync.pendingEdits.contains(id) { return session }
            guard ContinuousClock.now < deadline else { return nil }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
        }
        return nil
    }

    func acknowledgeVisibleResult(_ target: VisibleSessionResult, isVisible: () -> Bool) async {
        guard isVisible(), let session = await visibleSessionReadyToRead(target), isVisible() else { return }
        let id = session.id
        if session.codexReceipt == nil {
            markHistorySessionRead(id)
        } else {
            await submitReceipt(session, read: true, visibleTurn: target.turnID)
        }
    }
}

struct VisibleSessionResult: Equatable {
    struct Local: Equatable {
        let completion: SessionCompletionVersion
        let revision: UInt64
        let replyID: MessageID
    }

    let lease: SessionSelectionLease
    let connectionID: UUID?
    let receipt: CodexReadReceipt?
    let local: Local?
    let turnID: String
    let messageID: String
}

extension CodexAppServerSessionRuntime {
    func refreshReceipt(id: String, on expected: UUID) async -> CodexReadReceipt? {
        guard !isRetired, supportsSessionState, let connection, connection.stateID == expected,
              let config else { return nil }
        let builder = CodexAppServerRequestBuilder(allowlistedProjects: config.projects)
        let result = try? await connection.send(builder.threadRead(threadID: id, appServerOnly: true))
        guard self.connection === connection, result?["thread"]?["id"]?.stringValue == id else { return nil }
        return receipt(result?["readState"], result: result)
    }
}
