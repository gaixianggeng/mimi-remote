import Foundation

struct CodexConfirmedDesktopTurn: Equatable {
    let connection: UUID
    let turnID: String
    /// 请求顺序使用本机的单调时间或取页时间，回合先后只比较同连接的服务端时间。
    var observed: UInt64?
    var checkedAt: Date?
    var startedAt: Int?
}

enum CodexReceiptSource {
    case snapshot, notification, edit
}

/// Per connection and row. Revisions are opaque, so a previously replaced
/// revision is a hint to recheck, never proof of either replay or undo.
struct CodexReceiptOrder {
    private(set) var newest: UInt64 = 0
    private(set) var snapshotFloor: UInt64 = 0
    private static let revisionLimit = 8
    private var replaced: [String] = []
    private var retiredConnection: UUID?
    var pendingConfirmation: CodexReadReceipt?

    // 同主机重连不会让滚动期间暂存的页失效。旧连接的首个页可能没有回执，
    // 也从未登记过 UUID，因此先按连接创建时间排序。这个时间在同一连接上保持不变。
    mutating func adopt(_ row: AgentSession, replacing prior: AgentSession) -> Bool {
        guard let connection = row.codexStateConnection, connection != retiredConnection else { return false }
        if let created = row.codexStateConnectionCreatedAt, let current = prior.codexStateConnectionCreatedAt,
           created < current { return false }
        if let receipt = row.codexReceipt, receipt.connectionID == connection,
           receipt.observed < max(newest, snapshotFloor) { return false }
        retiredConnection = prior.codexStateConnection
        replaced.removeAll()
        pendingConfirmation = nil
        return true
    }

    static func remember(_ revision: String, in history: inout [String]) {
        history.removeAll { $0 == revision }
        history.append(revision)
        if history.count > revisionLimit { history.removeFirst() }
    }

    mutating func accept(
        _ value: CodexReadReceipt, after prior: CodexReadReceipt?, from source: CodexReceiptSource,
        pageReplaced: [String] = []
    ) -> Bool {
        guard value.observed >= newest, source == .edit || value.observed >= snapshotFloor else {
            // 停滚前，实时行可能已经用过这一页的末条回执，并收到了更新的通知。
            // 旧页只补回同连接的早期版本，不改变水位、覆盖当前值或挤掉更新的记录。
            // 这样无论重播在停滚前还是之后到达，都要重新查证。
            if source == .snapshot, let prior, prior.connectionID == value.connectionID,
               prior.revision == value.revision || replaced.contains(value.revision) {
                for revision in pageReplaced.reversed() {
                    guard replaced.count < Self.revisionLimit else { break }
                    if revision != prior.revision, !replaced.contains(revision) {
                        replaced.insert(revision, at: 0)
                    }
                }
            }
            return false
        }
        if let prior, prior.connectionID == value.connectionID {
            if source == .notification, prior.revision == value.revision || replaced.contains(value.revision) {
                // 回声仍会挡住更旧的列表页，不影响在途的编辑确认和 35 秒常规补查。
                // 只有同一条待确认通知的重播可共用查询。后来的不同版本或位置
                // 必须让在途的旧快照失效，并保留下一轮复核。
                if pendingConfirmation?.sameVersion(as: value) != true {
                    snapshotFloor = value.observed
                    if pendingConfirmation != nil || !prior.sameVersion(as: value) {
                        pendingConfirmation = value
                    }
                }
                return false
            }
            if prior.revision != value.revision {
                Self.remember(prior.revision, in: &replaced)
            }
        }
        // 采纳本页快照时才批量登记同连接先前页的版本。重播需要复核，不能直接撤销未读。
        for revision in pageReplaced where revision != value.revision {
            Self.remember(revision, in: &replaced)
        }
        newest = value.observed
        if newest >= snapshotFloor { pendingConfirmation = nil }
        return true
    }
}

struct CodexSessionSync {
    var scope: HostScope?
    var receiptOrder: [SessionID: CodexReceiptOrder] = [:]
    static let noticeLimit = 64
    var deferredNotices: [(id: SessionID, value: CodexReadReceipt, waitsForReplacement: Bool)] = []
    var collectingPages: [UUID: @MainActor (SessionID, CodexReadReceipt) -> Void] = [:]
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
    var lastDesktopEnd: [SessionID: DesktopEndObservation] = [:]

    func confirmedRun(for row: AgentSession) -> CodexConfirmedDesktopTurn? {
        guard let run = confirmedRunning[row.id], run.connection == row.codexStateConnection,
              row.writerHeldElsewhere == true,
              row.desktopTurn == .running(run.turnID) || row.desktopTurn == .unknown else { return nil }
        return run
    }

    mutating func prune(_ valid: Set<SessionID>) {
        receiptOrder = receiptOrder.filter { valid.contains($0.key) }
        manualUnread = manualUnread.filter { valid.contains($0.key) }
        changed.formIntersection(valid)
        lastCheck = lastCheck.filter { valid.contains($0.key) }
        unconfirmed = unconfirmed.filter { valid.contains($0.key) }
        lastSuccess = lastSuccess.filter { valid.contains($0.key) }
        confirmedRunning = confirmedRunning.filter { valid.contains($0.key) }
        lastDesktopEnd = lastDesktopEnd.filter { valid.contains($0.key) }
    }
}

extension AgentSession {
    mutating func copyCodexConnection(from row: AgentSession) {
        codexStateConnection = row.codexStateConnection
        codexStateConnectionCreatedAt = row.codexStateConnectionCreatedAt
    }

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
        guard incoming.codexStateConnection != nil else { return base }
        base.copyCodexConnection(from: incoming)
        base.codexReceipt = incoming.codexReceipt
        base.codexPageNotices = incoming.codexPageNotices
        base.codexPageReplacedRevisions = incoming.codexPageReplacedRevisions
        base.codexPageFirstManual = incoming.codexPageFirstManual
        base.writerHeldElsewhere = incoming.writerHeldElsewhere ?? existing.writerHeldElsewhere
        return base
    }

    func reconcileCodexState(_ session: inout AgentSession, after previous: AgentSession?) {
        guard session.codexStateConnection != nil || session.runtimeProvider == "codex" || session.source == "codex" else { return }
        prepareCodexSyncScope()
        let id = session.id
        var notices = session.codexPageNotices
        session.codexPageNotices = []
        let firstManual = session.codexPageFirstManual
        session.codexPageFirstManual = nil
        let pageReplaced = session.codexPageReplacedRevisions
        session.codexPageReplacedRevisions = []
        if session.codexStateConnection == nil, let previous, previous.runtimeProvider == session.runtimeProvider {
            session.copyCodexConnection(from: previous)
        }
        guard let connection = session.codexStateConnection else { return }
        if let previous, let prior = previous.codexStateConnection, prior != connection {
            guard codexSessionSync.receiptOrder[id, default: CodexReceiptOrder()].adopt(session, replacing: previous) else {
                session.copyCodexConnection(from: previous)
                session.codexReceipt = previous.codexReceipt
                session.writerHeldElsewhere = previous.writerHeldElsewhere
                session.desktopTurn = previous.desktopTurn
                return
            }
        }
        if let previous, previous.codexStateConnection == connection, previous.writerHeldElsewhere == true {
            // 过期只撤下运行提示。旧请求不能趁等待复核时解除占用，提前展示这一轮的未读。
            let run = codexSessionSync.confirmedRun(for: previous)
            if session.writerHeldElsewhere == nil, run != nil || codexSessionSync.lastSuccess[id] != nil {
                session.writerHeldElsewhere = true
            } else if let receipt = session.codexReceipt, receipt.connectionID == connection,
                      let observed = run?.observed, receipt.observed < observed {
                session.writerHeldElsewhere = true
            }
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
        codexSessionSync.deferredNotices.removeAll { notice in
            guard notice.id == id, notice.value.connectionID == connection else { return false }
            // 实时行可能先于停滚提交，只有带回替换记录的那页能接收这条疑似重播。
            guard !notice.waitsForReplacement || pageReplaced.contains(notice.value.revision) else { return false }
            notices.append(notice.value)
            return true
        }
        let firstStamp = firstManualPageStamp(
            firstManual, for: session, prior: previous?.codexReceipt, notices: notices
        )
        reconcileReceipt(
            &session, after: previous?.codexReceipt, source: .snapshot,
            pageReplaced: pageReplaced, firstManualStamp: firstStamp
        )
        guard !notices.isEmpty,
              appStore.activeRuntimeBundle?.codex.isCurrentReceiptConnection(connection) == true else { return }
        // 同一行可同时出现在补页请求和滚动队列中。按实际收到的顺序回放一次。
        for notice in Set(notices).sorted(by: { $0.observed < $1.observed }) where notice.connectionID == connection {
            let prior = session.codexReceipt
            session.codexReceipt = notice
            reconcileReceipt(&session, after: prior, source: .notification)
        }
    }

    private func firstManualPageStamp(
        _ first: CodexReadReceipt?, for row: AgentSession, prior: CodexReadReceipt?, notices: [CodexReadReceipt]
    ) -> UInt64? {
        guard let first, first.position == .manual, let latest = row.codexReceipt,
              first.sameVersion(as: latest), first.observed <= latest.observed else { return nil }
        // 版本可能在另一端撤销后再次出现。两页之间若已有更新或待核实的不同推送，
        // 不能把后来的手动标记当作进入前的回声。此处须在 accept 推进水位前判断。
        let order = codexSessionSync.receiptOrder[row.id]
        guard first.observed >= max(prior?.observed ?? 0, order?.newest ?? 0, order?.snapshotFloor ?? 0),
              !notices.contains(where: {
                  $0.connectionID == first.connectionID && $0.observed > first.observed
                      && $0.observed <= latest.observed && !$0.sameVersion(as: first)
              }) else { return nil }
        return prior == nil ? first.observed : first.projectedAt
    }

    private func reconcileReceipt(
        _ session: inout AgentSession, after prior: CodexReadReceipt?, source: CodexReceiptSource,
        pageReplaced: [String] = [], firstManualStamp: UInt64? = nil
    ) {
        let id = session.id
        if let value = session.codexReceipt, value.connectionID == session.codexStateConnection,
           codexSessionSync.receiptOrder[id, default: CodexReceiptOrder()].accept(
               value, after: prior, from: source, pageReplaced: pageReplaced
           ) {
            if let prior, prior.sameVersion(as: value) {
                session.codexReceipt = prior
            } else if value.position != .manual {
                codexSessionSync.manualUnread[id] = nil
            } else if selectedSessionID == id {
                // 已有回执的列表请求在进入前发出、进入后才返回时，仍须保护其它客户端的新操作。
                // 已经返回但因滚动而延迟提交的旧页，以及进入前发出的首次请求，不锁住新停留。
                let stamp = firstManualStamp ?? (source == .snapshot && prior != nil ? value.projectedAt : value.observed)
                if stamp >= sessionVisitStartedAt {
                    codexSessionSync.manualUnread[id] = currentSelectionLease()
                }
            }
        } else {
            // Incomplete snapshots (including search and reconnect) cannot
            // clear an existing mark. A prior connection's receipt is read-only.
            session.codexReceipt = prior
        }
    }

    // 仅接受当前连接已返回但尚未入库的行；撤销补页或丢弃滚动队列时一并丢弃。
    @discardableResult
    private func deferReceiptForQueuedPage(_ value: CodexReadReceipt, id: SessionID, hasLiveRow: Bool = false) -> Bool {
        guard appStore.activeRuntimeBundle?.codex.isCurrentReceiptConnection(value.connectionID) == true else { return false }
        if !hasLiveRow {
            for collect in codexSessionSync.collectingPages.values { collect(id, value) }
        }
        guard !deferredSessionLibraryCommits.isEmpty else { return false }
        let host = appStore.activeHostScope
        let generation = appStore.connectionGeneration
        var hasQueuedRow = false
        func replacesRevision(_ page: SessionsPage) -> Bool {
            for row in page.sessions where row.id == id && row.codexStateConnection == value.connectionID {
                hasQueuedRow = true
                if row.codexPageReplacedRevisions.contains(value.revision) { return true }
            }
            return false
        }
        let waitsForReplacement = deferredSessionLibraryCommits.contains { commit in
            switch commit {
            case let .selectedProjectPoll(_, result, scope, gen, _):
                return scope == host && gen == sessionListGeneration && replacesRevision(result.page)
            case let .directoryBatch(entries, scope, gen, _, _, _):
                return scope == host && gen == generation && entries.contains { replacesRevision($0.page) }
            case let .controlledGlobal(pages, _, _, _, scope, gen, _):
                return scope == host && gen == generation && pages.contains { replacesRevision($0) }
            }
        }
        // 正常的新推送仍实时更新。只有排队中的同连接补页已替换过该版本时才等待。
        guard hasQueuedRow, !hasLiveRow || waitsForReplacement else { return false }
        if codexSessionSync.deferredNotices.count >= CodexSessionSync.noticeLimit {
            codexSessionSync.deferredNotices.removeFirst()
        }
        codexSessionSync.deferredNotices.append((id, value, waitsForReplacement))
        return true
    }

    func acceptReceipt(_ value: CodexReadReceipt, for id: SessionID, source: CodexReceiptSource = .snapshot) {
        acceptReceipts([id: value], source: source)
    }

    func acceptReceipts(_ values: [SessionID: CodexReadReceipt], source: CodexReceiptSource = .snapshot) {
        guard !values.isEmpty else { return }
        prepareCodexSyncScope()
        var next = sessions
        var changed = false
        for (id, value) in values {
            guard let index = sessionIndexByID[id], next.indices.contains(index),
                  next[index].codexStateConnection == value.connectionID else {
                if source == .notification { deferReceiptForQueuedPage(value, id: id) }
                continue
            }
            if source == .notification, !deferredSessionLibraryCommits.isEmpty,
               deferReceiptForQueuedPage(value, id: id, hasLiveRow: true) { continue }
            let old = next[index].codexReceipt
            next[index].codexReceipt = value
            reconcileReceipt(&next[index], after: old, source: source)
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
        let submittedAt = DispatchTime.now().uptimeNanoseconds
        do {
            let value = try await bundle.codex.editReceipt(id: id, seen: seen, read: read, visibleTurn: visibleTurn)
            guard appStore.activeHostScope == host, appStore.activeRuntimeBundle === bundle else { return }
            acceptReceipt(value, for: id, source: .edit)
            // 同一笔本机操作的回声可能先于确认到达。只解除已由本机确认、跨过打开边界的那一版。
            if !read, submittedAt < sessionVisitStartedAt, selectedSessionID == id,
               sessionsByID[id]?.codexReceipt?.sameVersion(as: value) == true,
               codexSessionSync.manualUnread[id] == currentSelectionLease() {
                codexSessionSync.manualUnread[id] = nil
            }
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
        // 通知交接允许无连接的本机读回，但缓存预览还没有本轮的完成证据。等待期间也要复核。
        while !Task.isCancelled, isSelectionLeaseCurrent(target.lease), notificationNavigation.reading == nil,
              !isCachedPreviewSession(id),
              let session = sessionsByID[id], session.codexStateConnection == target.connectionID,
              session.codexReceipt == target.receipt, !session.blocksHistoryRead,
              isHistorySessionUnread(session) {
            if session.codexReceipt != nil, codexSessionSync.pendingEdits.contains(id) {
                guard ContinuousClock.now < deadline else { return nil }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
                continue
            }
            guard codexSessionSync.manualUnread[id] != target.lease else { return nil }
            if session.codexReceipt == nil {
                // 有连接也可能没有共享回执。本机确认必须绑定本次停留期间的完成版本与实际可见的回复。
                let source = conversationStore.timelineSource(for: id)
                guard target.connectionID != nil || deferredNotificationRead?.lease == target.lease,
                      let local = target.local, local.completion == historyReadStateBySessionID[id]?.latestCompletion,
                      local.revision == source.revision,
                      let reply = source.messages.last(where: {
                          $0.role == .user || ($0.role == .assistant && $0.kind == .message)
                      }),
                      reply.role == .assistant, reply.turnID == target.turnID,
                      (reply.stableID ?? reply.id.uuidString) == local.replyID,
                      ConversationTimelineItem.message(reply).id == target.messageID else { return nil }
                if let turn = local.completion.turnID { return turn == target.turnID ? session : nil }
                if canReuseLoadedHistory(for: session, loadMode: .full) {
                    let loaded = target.connectionID == nil
                        ? deferredNotificationRead?.replyID : historyReadEvidenceBySessionID[id]?.replyID
                    return loaded == local.replyID ? session : nil
                }
                // 列表可能只是晚于正文更新。只补查一次；正文变化须等新行实际可见后重新计时。
                guard !checkedHistory, hasLoadedFullHistorySnapshot(sessionID: id),
                      let signature = historyLoadedSignatureBySessionID[id], signature != HistoryLoadSignature(session: session),
                      await loadHistory(for: session, quiet: true) else { return nil }
                checkedHistory = true
                continue
            }
            return session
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
