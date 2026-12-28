import Foundation

@MainActor
final class SessionContextStore: ObservableObject {
    @Published private var activeProfileID = ""
    // Keep a single owner of the dictionary. Publishing the collection itself
    // forces a copy on each subscript write, even when importing one list page.
    private var contextsBySessionID: [ScopedSessionID: SessionContextSnapshot] = [:]
    private enum Publication { case immediate, batching, notified }
    private var publication = Publication.immediate

    // A list or history page can be fetched again. An independent event
    // that adds metadata invalidates that provenance in setContext.
    private struct SummaryPosition {
        let rank: UInt64
        let listed: Bool
        let fromHistory: Bool
    }
    private var listOrder: [String: [SessionID: SummaryPosition]] = [:]
    private var nextListOrder: UInt64 = 0

    let turnProgress = TurnProgressStore()
    var onHarnessRevocation: ((HarnessMemberOwner?, Set<SessionID>) -> Void)?
    var onHarnessMembers: (([SessionID: [SessionContextSubagent]]) -> Void)?
    private var harnessLedgers: [ScopedSessionID: HarnessProgressLedger] = [:]
    private var harnessDirectory: [
        ScopedSessionID: (workspace: String, running: [String: Bool], owner: HarnessMemberOwner?)
    ] = [:]
    private var historyOrdinals: [ScopedSessionID: Int] = [:]
    private var installations: [String: String] = [:]
    private var providers: [ScopedSessionID: String] = [:]
    private let maxTasks = 8
    private var memberIndices: [ScopedSessionID: [String: Int]] = [:]

    // A compatible spelling can hold a copy before its own identity arrives.
    // Only copies backed by a history page may follow the transcript LRU.
    private struct MemberOrigin {
        let source: ScopedSessionID
        var fromHistory: Bool
        var copies: Set<SessionID> = []
    }
    private var memberOrigins: [ScopedSessionID: MemberOrigin] = [:]
    var retainsHistoryScope: ((ScopedSessionID, _ includingTranscript: Bool) -> Bool)?

    private static func alternateKey(for key: ScopedSessionID) -> ScopedSessionID {
        let prefix = "codex_"
        let id = key.sessionID
        let other = id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : prefix + id
        return ScopedSessionID(profileID: key.profileID, sessionID: other)
    }

    private static func isHistoryShell(_ context: SessionContextSnapshot, key: ScopedSessionID) -> Bool {
        guard context.threadID == nil || context.threadID == key.sessionID
                || key.sessionID == "codex_" + (context.threadID ?? "") else { return false }
        return context == SessionContextSnapshot(
            sessionID: key.sessionID, threadID: context.threadID, subagents: context.subagents, updatedAt: context.updatedAt
        )
    }

    private static func canRebuildMembers(_ context: SessionContextSnapshot) -> Bool {
        !context.subagents.isEmpty && context.subagents.allSatisfy { member in
            guard member.isHistory, !member.harnessMember else { return false }
            let status = SubagentStatusPresentation.productStatus(for: member)
            return status.isTerminal || status == .unknown
        }
    }

    private func discardReleasedMembers(at key: ScopedSessionID, owner: ScopedSessionID) {
        guard let origin = memberOrigins[key], origin.fromHistory, origin.source == owner,
              historyOrdinals[owner] == nil,
              retainsHistoryScope?(key, true) != true else { return }
        guard historyOrdinals[key] == nil, var context = contextsBySessionID[key],
              !turnProgress.hasState(for: key), harnessLedgers[key] == nil, harnessDirectory[key] == nil,
              origin.source == key || origin.copies.count == context.subagents.count,
              Self.canRebuildMembers(context) else { return }
        let onlyMembers = Self.isHistoryShell(context, key: key)
        memberOrigins[key] = nil
        memberIndices[key] = nil
        turnProgress.removeDirectory(for: key)
        context.subagents = []
        setContext(onlyMembers ? nil : context, for: key)
    }

    private static func removableOnEviction(_ row: SessionContextSubagent) -> Bool {
        let status = SubagentStatusPresentation.productStatus(for: row)
        if status == .awaitingApproval || status == .awaitingInput { return false }
        return row.harnessMember || status.isTerminal || (row.isHistory && status == .unknown)
    }

    init() {
        turnProgress.liveMembersToRetain = { [weak self] key in
            guard let self, let rows = self.contextsBySessionID[key]?.subagents, !rows.isEmpty else { return [] }
            let protected = self.retainsHistoryScope?(key, false) == true
            return Set(rows.compactMap { row in
                guard !row.isHistory, !row.harnessMember,
                      protected || !Self.removableOnEviction(row) else { return nil }
                return row.id
            })
        }
        turnProgress.didRemoveScope = { [weak self] key in
            guard let self else { return }
            if self.harnessLedgers.removeValue(forKey: key) != nil, key.profileID == self.activeProfileID {
                self.onHarnessMembers?([key.sessionID: []])
            }
            let hadPage = self.historyOrdinals.removeValue(forKey: key) != nil
            let origin = self.memberOrigins.removeValue(forKey: key)
            if hadPage, !self.memberOrigins.isEmpty {
                self.discardReleasedMembers(at: Self.alternateKey(for: key), owner: key)
            }
            guard var context = self.contextsBySessionID[key] else { return }
            let fromHistory = hadPage || origin?.fromHistory == true
            let replayedPage = fromHistory && Self.canRebuildMembers(context)
            // Same-name labels use the original row positions. Removing a completed
            // sibling would renumber a running member and reverse them on replay.
            if fromHistory || origin != nil, !context.subagents.isEmpty, !context.subagents.contains(where: \.harnessMember),
               self.retainsHistoryScope?(key, false) == true || !context.subagents.allSatisfy(Self.removableOnEviction) {
                if let origin {
                    self.memberOrigins[key] = origin
                } else if context.subagents.allSatisfy(\.isHistory) {
                    self.memberOrigins[key] = MemberOrigin(source: key, fromHistory: true)
                }
                self.turnProgress.directory(for: key).update(context.subagents)
                return
            }
            // Match the transcript LRU. Live rows may still own a request.
            context.subagents.removeAll(where: Self.removableOnEviction)
            context.harnessTeam = nil
            if context.subagents.isEmpty {
                self.memberIndices[key] = nil
                if replayedPage, Self.isHistoryShell(context, key: key) {
                    self.setContext(nil, for: key)
                    return
                }
            } else {
                self.memberIndices[key] = Dictionary(uniqueKeysWithValues: context.subagents.enumerated().map { ($1.id, $0) })
                self.turnProgress.directory(for: key).update(context.subagents)
            }
            // A direct history read may never have passed through a list,
            // so waiting for the next list trim could retain it indefinitely.
            if hadPage, let stamp = self.listOrder[key.profileID]?[key.sessionID], !stamp.listed,
               Self.isListSummary(context, history: stamp.fromHistory),
               self.retainsHistoryScope?(key, false) != true,
               !self.hasDependentChild(key) {
                self.providers[key] = nil
                self.setContext(nil, for: key)
            } else if self.contextsBySessionID[key] != context {
                self.setContext(context, for: key)
            }
        }
    }

    private func hasDependentChild(_ key: ScopedSessionID) -> Bool {
        let alias = Self.alternateKey(for: key).sessionID
        return contextsBySessionID.contains { candidate, context in
            candidate.profileID == key.profileID &&
                (context.parentThreadID == key.sessionID || context.parentThreadID == alias)
        }
    }

    func ownsDisplayedTurn(_ member: SessionContextSubagent, parent: SessionID) -> Bool {
        guard let turn = member.displayedTurn, !member.harnessMember else { return true }
        return turnProgress.owns(member.id, turn: turn, in: scopedSessionID(for: parent))
    }

    func isDisplayedTurnSuperseded(_ member: SessionContextSubagent, parent: SessionID) -> Bool {
        guard let turn = member.displayedTurn, !member.harnessMember else { return false }
        return turnProgress.isSuperseded(member.id, turn: turn, in: scopedSessionID(for: parent))
    }

    func memberNames(parent: SessionID) -> [SessionID: String] {
        guard context(for: parent)?.subagents.isEmpty == false else { return [:] }
        return turnProgress.directory(for: scopedSessionID(for: parent)).labels
    }

    func activate(profileID: String, installationID: String? = nil) {
        if let installationID, !installationID.isEmpty {
            if let previous = installations[profileID], previous != installationID { remove(profileID: profileID) }
            installations[profileID] = installationID
        }
        guard activeProfileID != profileID else {
            return
        }
        clearHarnessAccess()
        activeProfileID = profileID
    }

    func remove(profileID: String) {
        turnProgress.remove(profileID: profileID)
        memberOrigins = memberOrigins.filter { $0.key.profileID != profileID }
        listOrder[profileID] = nil
        harnessLedgers = harnessLedgers.filter { $0.key.profileID != profileID }
        harnessDirectory = harnessDirectory.filter { $0.key.profileID != profileID }
        installations[profileID] = nil
        historyOrdinals = historyOrdinals.filter { $0.key.profileID != profileID }
        providers = providers.filter { $0.key.profileID != profileID }
        memberIndices = memberIndices.filter { $0.key.profileID != profileID }
        let filteredContexts = contextsBySessionID.filter { $0.key.profileID != profileID }
        if filteredContexts.count != contextsBySessionID.count {
            notifyContextChange()
            contextsBySessionID = filteredContexts
        }
    }

    func context(for sessionID: SessionID?) -> SessionContextSnapshot? {
        guard let sessionID else {
            return nil
        }
        return contextsBySessionID[scopedSessionID(for: sessionID)]
    }

    private func notifyContextChange() {
        switch publication {
        case .immediate: break
        case .batching: publication = .notified
        case .notified: return
        }
        objectWillChange.send()
    }

    private func setContext(_ context: SessionContextSnapshot?, for key: ScopedSessionID) {
        notifyContextChange()
        // An overlay of history members can fall away when the transcript is
        // reclaimed. Keep its list position only if the other fields agree.
        if listOrder[key.profileID]?[key.sessionID] != nil,
           !Self.sameListFields(contextsBySessionID[key], context) {
            listOrder[key.profileID]?[key.sessionID] = nil
        }
        if context?.subagents.isEmpty != false { memberOrigins[key] = nil }
        contextsBySessionID[key] = context
    }

    private static func sameListFields(_ lhs: SessionContextSnapshot?, _ rhs: SessionContextSnapshot?) -> Bool {
        guard var lhs, var rhs else { return false }
        lhs.subagents = []
        rhs.subagents = []
        lhs.updatedAt = rhs.updatedAt
        return lhs == rhs
    }

    // Merge in order so later rows see earlier ownership and member updates.
    // Publish before the first actual change, including in nested callbacks.
    func upsertSessions(_ sessions: [AgentSession]) {
        let startsBatch = publication == .immediate
        if startsBatch { publication = .batching }
        defer { if startsBatch { publication = .immediate } }
        // Language lookup reads preferences. Share it within this synchronous
        // page only, so a later language change still updates the projection.
        lazy var localLabel = L10n.text("ui.local")
        for session in sessions {
            let key = scopedSessionID(for: session.id)
            let hadContext = contextsBySessionID[key] != nil
            let history = listOrder[activeProfileID]?[session.id]?.fromHistory == true
            let listed = Self.listSnapshot(session, localLabel: localLabel)
            upsert(listed, fallbackSessionID: session.id)
            // A placeholder resume ID or a partial list row cannot rebuild a
            // distinct thread, runtime or metadata learned from another input.
            if Self.requiresLiveState(session) || listed.sessionID != session.id
                || (hadContext && !history && !Self.sameListFields(contextsBySessionID[key], listed)) {
                listOrder[activeProfileID]?[session.id] = nil
                continue
            }
            rememberSummary(key, listed: true, history: history)
        }
    }

    private func rememberSummary(_ key: ScopedSessionID, listed: Bool, history: Bool) {
        nextListOrder &+= 1
        listOrder[key.profileID, default: [:]][key.sessionID] = SummaryPosition(
            rank: nextListOrder, listed: listed, fromHistory: history
        )
    }

    // A thread/read normally replaces notLoaded with idle and fills in
    // environment, sources and recent tasks. These are reconstructible if
    // the previous metadata came entirely from list/read, never an overlay.
    func upsertHistoryPage(_ page: SessionContextSnapshot, sessionID: SessionID) {
        let key = scopedSessionID(for: sessionID)
        let previous = listOrder[key.profileID]?[sessionID]
        let canRestore = contextsBySessionID[key] == nil || previous != nil
        upsert(page, fallbackSessionID: sessionID)
        guard canRestore, page.sessionID == nil || page.sessionID == sessionID,
              let context = contextsBySessionID[key],
              context.threadID == nil || context.threadID == sessionID
                  || sessionID == "codex_" + (context.threadID ?? "") else { return }
        rememberSummary(key, listed: previous?.listed ?? false, history: true)
    }

    func trimListSummaries(keeping current: Set<SessionID>, isProtected: (SessionID) -> Bool) {
        // A selection or pending operation may have ended since eviction.
        for (key, origin) in memberOrigins where key.profileID == activeProfileID && origin.fromHistory {
            discardReleasedMembers(at: key, owner: origin.source)
        }
        let limit = ConversationStore.retainedSessionLimit
        guard let order = listOrder[activeProfileID], order.count > limit else { return }
        let outside = order.filter { !current.contains($0.key) }
        guard outside.count > limit else { return }

        // A sparse child may name a parent without contributing a member row.
        // Preserve both spellings even when that parent looks like plain history.
        var parents = Set<SessionID>()
        for (key, context) in contextsBySessionID where key.profileID == activeProfileID {
            guard let parent = context.parentThreadID, !parent.isEmpty else { continue }
            parents.insert(parent)
            parents.insert(Self.alternateKey(for: scopedSessionID(for: parent)).sessionID)
        }
        let reusable = outside.filter { id, _ in
            guard !parents.contains(id), !isProtected(id) else { return false }
            let key = scopedSessionID(for: id)
            guard let context = contextsBySessionID[key], let position = order[id],
                  Self.isListSummary(context, history: position.fromHistory) else { return false }
            return historyOrdinals[key] == nil && harnessLedgers[key] == nil && harnessDirectory[key] == nil
                && memberIndices[key] == nil && !turnProgress.hasState(for: key)
        }
        guard reusable.count > limit else { return }
        let expired = reusable.sorted { $0.value.rank > $1.value.rank }.dropFirst(limit)
        notifyContextChange()
        for (id, _) in expired {
            let key = scopedSessionID(for: id)
            contextsBySessionID[key] = nil
            providers[key] = nil
            listOrder[activeProfileID]?[id] = nil
        }
    }

    static func requiresLiveState(_ session: AgentSession) -> Bool {
        session.isRunning || session.activeTurnID != nil || session.pendingApproval != nil
            || session.pendingUserInput != nil || session.isLocalDraft || session.writerHeldElsewhere == true
    }

    private static func isFinishedHistoryTask(_ item: SessionContextTask) -> Bool {
        switch item.kind {
        // Only the task kinds that thread/read reconstructs from completed tool calls.
        case "command", "file_change", "mcp_tool", "subagent", "web_search", "dynamic_tool": break
        default: return false
        }
        switch item.status {
        case "completed", "failed", "interrupted", "cancelled", "canceled": return true
        default: return false
        }
    }

    private static func isListSummary(_ context: SessionContextSnapshot, history: Bool) -> Bool {
        guard context.status?.activeFlags.isEmpty != false,
              context.parentThreadID == nil, context.isSubagent != true, context.subagents.isEmpty,
              context.tasks.isEmpty || (history && context.tasks.allSatisfy { isFinishedHistoryTask($0) }),
              context.goal == nil, context.harnessTeam == nil,
              context.harnessFacts.isEmpty, context.progressChanges.isEmpty, context.tokenUsage == nil,
              !context.refreshHarnessDirectory else { return false }
        switch context.status?.type {
        case "notLoaded", "idle", "history", "closed", "completed": break
        case nil where history: break
        default: return false
        }
        // These are the source IDs emitted by thread/list and the local fallback.
        // Unknown, incremental sources must not disappear with a sparse update.
        return context.sources.allSatisfy {
            switch $0.id {
            case "session_source", "thread_source", "forked_from", "project": return true
            default: return false
            }
        }
    }

    // Correct both directions of the compatible spelling when the real
    // runtime or thread becomes known. Local tasks and direct members survive.
    private func checkProjectedMembers(for key: ScopedSessionID, incoming: SessionContextSnapshot) {
        guard memberIndices[key] != nil || !memberOrigins.isEmpty else { return }
        let other = Self.alternateKey(for: key)
        let parent = key.sessionID.hasPrefix("codex_") ? other.sessionID : key.sessionID
        let provider = incoming.harnessFacts.isEmpty ? incoming.environment?.runtimeProvider : "deepseek"
        guard !Self.acceptsCodexParent(parent, provider: provider, thread: incoming.threadID) else { return }
        removeProjectedMembers(at: key, from: other, parent: parent, incompatible: true)
        removeProjectedMembers(at: other, from: key, parent: parent, incompatible: false)
    }

    private func removeProjectedMembers(
        at key: ScopedSessionID, from source: ScopedSessionID, parent: SessionID, incompatible: Bool
    ) {
        guard var prior = contextsBySessionID[key], !prior.subagents.isEmpty else { return }
        let origin = memberOrigins[key]
        let copies = origin?.source == source ? origin?.copies ?? [] : []
        guard !copies.isEmpty || (incompatible && Self.acceptsCodexParent(
            parent, provider: providers[key], thread: prior.threadID
        )) else { return }
        if !copies.isEmpty { memberOrigins[key] = nil }
        // A listed child is independent evidence for the provider thread.
        // Keep it on the compatible spelling even if it first arrived as
        // a copy. Do not move unrelated rows from the newly identified ID.
        let count = prior.subagents.count
        prior.subagents.removeAll { row in
            let child = ScopedSessionID(profileID: key.profileID, sessionID: row.id)
            if row.parentThreadID == parent, providers[child] == "codex",
               contextsBySessionID[child]?.parentThreadID == parent {
                return incompatible
            }
            return copies.contains(row.id)
        }
        guard prior.subagents.count != count else { return }
        if incompatible { prior.threadID = nil }
        memberIndices[key] = prior.subagents.isEmpty ? nil : Dictionary(
            uniqueKeysWithValues: prior.subagents.enumerated().map { ($1.id, $0) }
        )
        // Existing progress cards reference this directory directly.
        if !prior.subagents.isEmpty || turnProgress.hasState(for: key) {
            turnProgress.directory(for: key).update(prior.subagents)
        } else {
            turnProgress.removeDirectory(for: key)
        }
        let onlyCopy = prior.subagents.isEmpty && Self.isHistoryShell(prior, key: key)
        setContext(onlyCopy ? nil : prior, for: key)
    }

    func upsert(_ context: SessionContextSnapshot, fallbackSessionID: SessionID?) {
        let sessionID = context.sessionID ?? fallbackSessionID
        guard let sessionID, !sessionID.isEmpty else {
            return
        }
        var next = context
        next.sessionID = sessionID
        let scopedSessionID = scopedSessionID(for: sessionID)
        checkProjectedMembers(for: scopedSessionID, incoming: next)
        if let provider = context.environment?.runtimeProvider, !provider.isEmpty {
            if let previous = providers[scopedSessionID], previous != provider {
                turnProgress.remove(scope: scopedSessionID)
                harnessLedgers[scopedSessionID] = nil
                if provider != "deepseek" { harnessDirectory[scopedSessionID] = nil }
                memberIndices[scopedSessionID] = nil
                historyOrdinals[scopedSessionID] = nil
                setContext(nil, for: scopedSessionID)
            }
            providers[scopedSessionID] = provider
        }
        if !context.harnessFacts.isEmpty {
            guard providers[scopedSessionID] == nil || providers[scopedSessionID] == "deepseek" else { return }
            providers[scopedSessionID] = "deepseek"
            applyHarness(context.harnessFacts, key: scopedSessionID)
            return
        }
        next.progressChanges = []
        // A late message still belongs on its own card, but must not replace
        // the directory or move a live request back to a previous turn.
        for change in context.progressChanges where !change.isHistory && !change.members.isEmpty {
            let stale = Set(change.members.compactMap { row in
                turnProgress.mayUpdateDirectory(row.id, change: change, in: scopedSessionID) ? nil : row.id
            })
            if !stale.isEmpty {
                next.subagents = next.subagents.compactMap { incoming in
                    guard stale.contains(incoming.id) else { return incoming }
                    guard let id = incoming.executionID, let index = memberIndices[scopedSessionID]?[incoming.id],
                          var current = contextsBySessionID[scopedSessionID]?.subagents[index],
                          current.priorExecutions.contains(where: { $0.id == id }) else { return nil }
                    current.includeEarlier(incoming)
                    return current
                }
            }
        }
        // Replayed list rows may only have a new retrieval time. Skip the
        // environment/source merge, but always process progress and member deltas.
        if context.progressChanges.isEmpty, next.subagents.isEmpty, next.tasks.isEmpty,
           let existing = contextsBySessionID[scopedSessionID] {
            var replay = next
            replay.updatedAt = existing.updatedAt
            if replay == existing, Self.hasUniqueSourceIDs(next.sources) { return }
        }
        let merged = mergeContext(next, key: scopedSessionID)
        if !context.progressChanges.isEmpty || !next.subagents.isEmpty {
            let accepted = context.progressChanges.map { change in
                guard !change.members.isEmpty else { return change }
                var update = change
                update.members = change.members.filter { row in
                    guard let position = memberIndices[scopedSessionID]?[row.id] else { return false }
                    return merged.subagents[position].parentThreadID == sessionID
                }
                return update
            }
            turnProgress.receive(accepted, for: scopedSessionID, interactions: next.subagents) { id in
                guard let index = self.memberIndices[scopedSessionID]?[id] else { return nil }
                return merged.subagents[index]
            }
        }
        guard contextsBySessionID[scopedSessionID] != merged else {
            // The parent's transcript may have been retained after its copy was evicted.
            if !next.subagents.isEmpty,
               historyOrdinals[scopedSessionID] != nil || memberOrigins[scopedSessionID]?.fromHistory == true,
               contextsBySessionID[Self.alternateKey(for: scopedSessionID)]?.subagents.isEmpty != false {
                attachSubagentsToParents(changes: next.subagents, merged: merged, missingOnly: true)
            }
            return
        }
        setContext(merged, for: scopedSessionID)
        attachSubagentsToParents(changes: next.subagents, merged: merged)
    }

    // Harness list returns one complete workspace. Do not union optimistic
    // creations or stale rows retained for other session-list operations.
    func permitsMemberRead(_ address: HarnessMemberAddress, owner: HarnessMemberOwner) -> Bool {
        let key = scopedSessionID(for: address.parent)
        guard let entry = harnessDirectory[key], entry.owner == owner,
              entry.running[address.child] != nil, let ledger = harnessLedgers[key] else { return false }
        return ledger.matches(address)
    }

    func replaceHarnessDirectory(
        _ sessions: [AgentSession], workspace: String, owner: HarnessMemberOwner? = nil
    ) {
        var roots = Set<String>()
        var seen = Set<String>()
        var ambiguous = Set<String>()
        for row in sessions where row.runtimeProvider == "deepseek" {
            if !seen.insert(row.id).inserted { ambiguous.insert(row.id) }
            if !row.isSubagentThread && !row.dir.isEmpty { roots.insert(row.id) }
        }
        var children: [ScopedSessionID: [String: Bool]] = [:]
        for row in sessions where row.runtimeProvider == "deepseek" && !row.dir.isEmpty {
            guard let root = row.parentThreadID, roots.contains(root), root != row.id,
                  !ambiguous.contains(row.id), !ambiguous.contains(root) else { continue }
            children[scopedSessionID(for: root), default: [:]][row.id] = row.status == "running"
        }
        let old = harnessDirectory.compactMap { key, value in
            key.profileID == activeProfileID && value.workspace == workspace ? key : nil
        }
        // Refresh pending interactions once per directory, including when a
        // new runtime bundle needs the same roster after its index was cleared.
        var updates: [SessionID: [SessionContextSubagent]] = [:]
        var revoked = Set<SessionID>()
        var changedOwner = false
        for key in Set(old).union(children.keys) {
            let next = children[key] ?? [:]
            let prior = harnessDirectory[key]
            let sameOwner = prior?.workspace == workspace && prior?.owner == owner
            if sameOwner, prior?.running == next {
                // Without a bundle identity we cannot prove the index survived.
                if owner == nil { updates[key.sessionID] = harnessLedgers[key]?.rows }
                continue
            }
            if let prior {
                if !sameOwner {
                    changedOwner = true
                } else {
                    revoked.formUnion(Set(prior.running.keys).subtracting(next.keys))
                }
            }
            harnessDirectory[key] = next.isEmpty ? nil : (workspace, next, owner)
            if let ledger = harnessLedgers[key] {
                applyHarness([], key: key, publishMembers: false)
                updates[key.sessionID] = ledger.rows
            }
        }
        if changedOwner { objectWillChange.send() }
        if !revoked.isEmpty { onHarnessRevocation?(owner, revoked) }
        if !updates.isEmpty { onHarnessMembers?(updates) }
    }

    func clearHarnessAccess(workspace: String? = nil, revoking ids: Set<SessionID>? = nil) {
        for key in Array(harnessDirectory.keys) where key.profileID == activeProfileID {
            guard let directory = harnessDirectory[key], workspace == nil || directory.workspace == workspace else { continue }
            if let ids, !ids.contains(key.sessionID) {
                let next = directory.running.filter { !ids.contains($0.key) }
                if directory.running.count == next.count { continue }
                onHarnessRevocation?(directory.owner, Set(directory.running.keys).subtracting(next.keys))
                harnessDirectory[key] = next.isEmpty ? nil : (directory.workspace, next, directory.owner)
            } else {
                onHarnessRevocation?(directory.owner, Set(directory.running.keys))
                harnessDirectory[key] = nil
            }
            if harnessLedgers[key] != nil { applyHarness([], key: key) }
        }
    }

    private func applyHarness(_ facts: [HarnessProgressFact], key: ScopedSessionID, publishMembers: Bool = true) {
        let ledger = harnessLedgers[key] ?? HarnessProgressLedger()
        harnessLedgers[key] = ledger
        ledger.updateDirectory(harnessDirectory[key]?.running ?? [:])
        let (changes, revoked) = ledger.ingest(facts, parent: key.sessionID)
        if !revoked.isEmpty {
            onHarnessRevocation?(harnessDirectory[key]?.owner, revoked)
        }
        turnProgress.receive(changes, for: key, interactions: []) { _ in nil }
        var context = contextsBySessionID[key] ?? SessionContextSnapshot(sessionID: key.sessionID)
        let membersChanged = context.subagents != ledger.rows
        guard membersChanged || context.harnessTeam != ledger.team else { return }
        context.harnessTeam = ledger.team
        if membersChanged {
            if publishMembers { onHarnessMembers?([key.sessionID: ledger.rows]) }
            memberOrigins[key] = nil
            context.subagents = ledger.rows
            turnProgress.directory(for: key).update(ledger.rows)
            memberIndices[key] = Dictionary(uniqueKeysWithValues: ledger.rows.enumerated().map { ($1.id, $0) })
        }
        setContext(context, for: key)
    }

    func recoverHarnessTeam(
        for parent: SessionID, using refresh: @escaping @MainActor () async -> HarnessProgressLedger.RecoveryResult
    ) {
        let key = scopedSessionID(for: parent)
        guard let ledger = harnessLedgers[key] else { return }
        ledger.recoverTeam { [weak self, weak ledger] in
            guard let self, let ledger, self.harnessLedgers[key] === ledger else { return .failed }
            return await refresh()
        }
    }

    func upsert(from session: AgentSession) {
        // Pending work can change without altering the context projection.
        if Self.requiresLiveState(session) {
            listOrder[activeProfileID]?[session.id] = nil
        }
        upsert(Self.listSnapshot(session, localLabel: L10n.text("ui.local")), fallbackSessionID: session.id)
    }

    private static func runtimeForList(_ session: AgentSession) -> String? {
        let known = RuntimeFeatureSupport.knownRuntimeProviderSet
        if let runtime = session.runtimeProvider, known.contains(runtime) { return runtime }
        if let explicit = session.runtimeProvider?.trimmedNonEmpty {
            return CodexAppServerSessionRuntime.normalizedRuntimeProvider(explicit)
        }
        guard let source = session.source.trimmedNonEmpty else { return nil }
        let runtime = CodexAppServerSessionRuntime.normalizedRuntimeProvider(source)
        return known.contains(runtime) ? runtime : nil
    }

    private static func listSnapshot(
        _ session: AgentSession, localLabel: @autoclosure () -> String
    ) -> SessionContextSnapshot {
        let runtime = Self.runtimeForList(session)
        if var context = session.context {
            if context.sessionID == nil || context.sessionID == session.id {
                if context.threadID == session.id {
                    context.threadID = Self.nonEmpty(session.resumeID, context.threadID)
                } else {
                    context.threadID = Self.nonEmpty(context.threadID, session.resumeID)
                }
                if let runtime,
                   context.environment?.runtimeProvider?.isEmpty != false {
                    var environment = context.environment ?? SessionContextEnvironment()
                    environment.runtimeProvider = runtime
                    context.environment = environment
                }
            }
            if context.goal == nil {
                context.goal = session.goal
            }
            // list/read 的 ownership 字段比增量 context 事件完整；这里只补空值并让 child 身份单调为真。
            context.createdAt = context.createdAt ?? session.createdAt
            context.parentThreadID = Self.nonEmpty(context.parentThreadID, session.parentThreadID)
            context.isSubagent = Self.mergedSubagentFlag(
                base: context.isSubagent,
                update: session.isSubagent,
                hasParent: context.parentThreadID != nil
            )
            context.sessionID = context.sessionID ?? session.id
            return context
        }
        return SessionContextSnapshot(
            sessionID: session.id,
            threadID: session.resumeID,
            createdAt: session.createdAt,
            parentThreadID: session.parentThreadID,
            isSubagent: session.isSubagentThread ? true : session.isSubagent,
            status: SessionContextStatus(type: Self.statusType(from: session.status)),
            environment: SessionContextEnvironment(
                id: "local",
                kind: "local",
                label: localLabel(),
                cwd: session.dir,
                provider: session.runtimeProvider ?? session.source,
                runtimeProvider: runtime
            ),
            goal: session.goal,
            tasks: [],
            sources: [SessionContextSource(id: "session_source", kind: "session", label: session.source, subtitle: nil)],
            updatedAt: session.updatedAt
        )
    }

    func updateStatus(sessionID: SessionID, status: String) {
        upsert(
            SessionContextSnapshot(
                sessionID: sessionID,
                status: SessionContextStatus(type: Self.statusType(from: status)),
                updatedAt: Date()
            ),
            fallbackSessionID: sessionID
        )
    }

    func clearGoal(sessionID: SessionID) {
        let scopedSessionID = scopedSessionID(for: sessionID)
        guard var context = contextsBySessionID[scopedSessionID] else {
            return
        }
        guard context.goal != nil else {
            return
        }
        context.goal = nil
        context.updatedAt = Date()
        setContext(context, for: scopedSessionID)
    }

    func clearPendingApprovalTasks(sessionID: SessionID) {
        let scopedSessionID = scopedSessionID(for: sessionID)
        guard var context = contextsBySessionID[scopedSessionID] else {
            return
        }
        let filtered = context.tasks.filter { task in
            guard task.status == "waiting" else {
                return true
            }
            let kind = task.kind.lowercased()
            return !(kind.contains("approval") || kind == "command" || kind == "file_change")
        }
        guard filtered != context.tasks else {
            return
        }
        context.tasks = filtered
        context.updatedAt = Date()
        setContext(context, for: scopedSessionID)
    }

    /// 把子 Agent 审批副本挂到父会话目录，或在解决后显式清除。
    func setSubagentPendingApproval(
        parentSessionID: SessionID,
        childSessionID: SessionID,
        approval: ApprovalSummary?,
        nickname: String? = nil,
        role: String? = nil,
        statusMessage: String? = nil,
        resolvedApprovalID: String? = nil
    ) {
        guard !childSessionID.isEmpty, !parentSessionID.isEmpty, childSessionID != parentSessionID,
              childSessionID == childSessionID.trimmingCharacters(in: .whitespacesAndNewlines),
              parentSessionID == parentSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return }
        let child = scopedSessionID(for: childSessionID)
        let knownChild = contextsBySessionID[child]?.parentThreadID == parentSessionID
        guard let destination = memberParent(
            parentSessionID, provider: knownChild ? providers[child] : nil
        ) else { return }
        let attributed = approval?.attributed(
            owningSessionID: childSessionID,
            parentSessionID: destination.sessionID,
            nickname: nickname,
            role: role
        )
        let relation = SessionContextSubagent(
            id: childSessionID,
            parentThreadID: parentSessionID,
            nickname: nickname,
            role: role,
            statusMessage: statusMessage,
            pendingApproval: attributed,
            clearsPendingApproval: attributed == nil,
            resolvedApprovalID: resolvedApprovalID
        )
        let update = SessionContextSnapshot(
            sessionID: destination.sessionID,
            threadID: contextsBySessionID[destination]?.threadID ?? parentSessionID,
            subagents: [relation],
            updatedAt: Date()
        )
        upsert(update, fallbackSessionID: destination.sessionID)
    }

    private static func acceptsCodexParent(_ parent: String, provider: String?, thread: String?) -> Bool {
        if let provider, !provider.isEmpty, provider != "codex" { return false }
        guard let thread, !thread.isEmpty else { return true }
        return thread == parent || thread == "codex_" + parent
    }

    // A child's parentThreadID is a provider thread, not necessarily
    // the session ID that owns that thread on this host. Prefer an explicit
    // Codex owner over an unclaimed bare spelling. Never route a confirmed
    // Codex relation to an incompatible bare ID.
    private func memberParent(_ parent: SessionID, provider: String?) -> ScopedSessionID? {
        let bare = scopedSessionID(for: parent)
        guard provider == "codex", !parent.hasPrefix("codex_") else { return bare }
        let alias = Self.alternateKey(for: bare)
        let acceptsBare = Self.acceptsCodexParent(
            parent, provider: providers[bare], thread: contextsBySessionID[bare]?.threadID
        )
        let thread = contextsBySessionID[alias]?.threadID
        if !acceptsBare {
            return Self.acceptsCodexParent(parent, provider: providers[alias], thread: thread) ? alias : nil
        }
        if providers[bare] == nil, providers[alias] == "codex", thread == parent { return alias }
        return bare
    }

    // Apply only the delta to existing directories. A reclaimed copy needs
    // the retained siblings as well, in their original order.
    private func attachSubagentsToParents(
        changes: [SessionContextSubagent],
        merged: SessionContextSnapshot,
        missingOnly: Bool = false
    ) {
        guard !changes.isEmpty else { return }
        var byParent: [SessionID: [SessionContextSubagent]] = [:]
        var knownParents: [SessionID: SessionID]?
        for var change in changes {
            if change.parentThreadID == nil {
                if knownParents == nil {
                    knownParents = [:]
                    for member in merged.subagents {
                        knownParents?[member.id] = member.parentThreadID
                    }
                }
                change.parentThreadID = knownParents?[change.id]
            }
            guard let parent = change.parentThreadID, !parent.isEmpty, parent != change.id else { continue }
            byParent[parent, default: []].append(change)
        }
        for (parent, updates) in byParent {
            var candidates = [parent]
            let provider = merged.environment?.runtimeProvider
            let attributed = updates.contains { row in
                row.swarm != nil || row.claude != nil || row.liveApprovals?.first?.sourceMemberID != nil
            }
            if !attributed && !parent.hasPrefix("codex_") && (provider == nil || provider == "codex") {
                candidates.append("codex_" + parent)
            }
            let source = merged.sessionID.flatMap { candidates.contains($0) ? scopedSessionID(for: $0) : nil }
            if source != nil, candidates.count == 2,
               !Self.acceptsCodexParent(parent, provider: provider, thread: merged.threadID) { continue }
            guard let owner = source ?? memberParent(parent, provider: provider) else { continue }
            if candidates.count == 2, owner.sessionID == candidates.last { candidates.reverse() }
            for candidate in candidates where candidate != merged.sessionID {
                let key = scopedSessionID(for: candidate)
                let empty = contextsBySessionID[key]?.subagents.isEmpty != false
                if missingOnly && !empty { continue }
                if candidates.count == 2, !Self.acceptsCodexParent(
                    parent, provider: providers[key], thread: contextsBySessionID[key]?.threadID
                ) { continue }
                // Only the other spelling of the verified parent receives a copy.
                let projection: MemberOrigin?
                var rows = updates
                if candidates.count == 2, owner != key {
                    let directory = source == nil ? contextsBySessionID[owner] : merged
                    guard Self.acceptsCodexParent(
                        parent, provider: providers[owner], thread: directory?.threadID
                    ) else { continue }
                    let backed = historyOrdinals[owner] != nil || memberOrigins[owner]?.fromHistory == true
                    projection = MemberOrigin(source: owner, fromHistory: backed)
                    // Equal-size updates can still be sparse, reordered or
                    // duplicated. Only the merged directory owns the labels,
                    // order and most recent progress for a missing copy.
                    if empty, let retained = directory?.subagents {
                        rows = retained.filter {
                            $0.parentThreadID == parent && !$0.harnessMember && $0.claude == nil && $0.swarm == nil
                                && $0.liveApprovals?.first?.sourceMemberID == nil
                                && memberOrigins[owner]?.copies.contains($0.id) != true
                        }
                        guard !rows.isEmpty else { continue }
                    }
                } else {
                    projection = nil
                }
                let update = SessionContextSnapshot(
                    sessionID: candidate, threadID: contextsBySessionID[key]?.threadID ?? parent,
                    subagents: rows, updatedAt: merged.updatedAt
                )
                let next = mergeContext(update, key: key, projection: projection)
                if key == owner {
                    let childRows = updates.filter { $0.id == merged.sessionID && parent == merged.parentThreadID }
                    turnProgress.receive([], for: key, interactions: childRows) { id in
                        guard let index = self.memberIndices[key]?[id] else { return nil }
                        return next.subagents[index]
                    }
                }
                if contextsBySessionID[key] != next {
                    setContext(next, for: key)
                }
            }
        }
    }

    private func scopedSessionID(for sessionID: SessionID) -> ScopedSessionID {
        ScopedSessionID(profileID: activeProfileID, sessionID: sessionID)
    }

    // A new history read has a new ordinal space. Reconnect additionally
    // retires the previous connection's live status so the next snapshot can
    // settle work completed offline, even if there is no live replay.
    func historyOrdinal(_ parent: SessionID) -> Int {
        historyOrdinals[scopedSessionID(for: parent)] ?? 0
    }

    func prepareHistory(
        _ context: SessionContextSnapshot?, parent: SessionID, earlier: Bool
    ) -> SessionContextSnapshot? {
        let key = scopedSessionID(for: parent)
        if let context, context.sessionID == nil || context.sessionID == parent {
            checkProjectedMembers(for: key, incoming: context)
        }
        // A page without members supplies no new directory ownership.
        if earlier {
            historyOrdinals[key, default: 0] -= 1
        } else {
            historyOrdinals[key] = 0
            resetMemberHistory(parent: parent)
        }
        guard var page = context, earlier, let ordinal = historyOrdinals[key] else { return context }
        func assign(_ rows: inout [SessionContextSubagent]) {
            for index in rows.indices {
                guard let position = rows[index].historyPosition else { continue }
                rows[index].historyPosition = MemberHistoryPosition(page: ordinal, turn: position.turn, offset: position.offset)
            }
        }
        assign(&page.subagents)
        for index in page.progressChanges.indices { assign(&page.progressChanges[index].members) }
        return page
    }

    func resetMemberHistory(parent: SessionID, retiringConnection: Bool = false) {
        let key = scopedSessionID(for: parent)
        turnProgress.resetHistory(
            for: key, retiringConnection: retiringConnection, restoresChecklist: providers[key] == "claude" || providers[key] == "agy"
        )
        resetMemberPositions(in: key, retiringConnection: retiringConnection, copies: nil)
        let alias = Self.alternateKey(for: key)
        if let origin = memberOrigins[alias], origin.source == key {
            // A new first page starts a new position space on both spellings.
            // Locally owned siblings and independent histories are untouched.
            resetMemberPositions(in: alias, retiringConnection: retiringConnection, copies: origin.copies)
        }
    }

    private func resetMemberPositions(
        in key: ScopedSessionID, retiringConnection: Bool, copies: Set<SessionID>?
    ) {
        guard var context = contextsBySessionID[key] else { return }
        var changed = false
        for index in context.subagents.indices {
            if let copies, !copies.contains(context.subagents[index].id) { continue }
            if context.subagents[index].historyPosition != nil {
                context.subagents[index].historyPosition = nil
                changed = true
            }
            // Activity-only rows can have a confirmed child ID without a dispatch item.
            if retiringConnection, !context.subagents[index].isHistory, !context.subagents[index].harnessMember {
                context.subagents[index].isHistory = true
                changed = true
            }
        }
        if changed { setContext(context, for: key) }
    }

    func clearLiveApprovals(parent: SessionID) {
        resetMemberHistory(parent: parent, retiringConnection: true)
        guard let context = context(for: parent) else { return }
        let clears = context.subagents.compactMap { member -> SessionContextSubagent? in
            guard member.parentThreadID == parent,
                  member.liveApprovals?.isEmpty == false || (member.liveInputCount ?? 0) > 0 else { return nil }
            var delta = SessionContextSubagent(id: member.id, parentThreadID: parent)
            // A local reset must not claim a projected member or insert
            // an empty member into an already evicted directory.
            delta.clearsPendingApproval = true
            delta.liveApprovals = []
            delta.liveInputCount = 0
            return delta
        }
        guard !clears.isEmpty else { return }
        upsert(SessionContextSnapshot(sessionID: parent, subagents: clears), fallbackSessionID: parent)
    }

    private func mergeContext(
        _ update: SessionContextSnapshot, key: ScopedSessionID, projection: MemberOrigin? = nil
    ) -> SessionContextSnapshot {
        let base = contextsBySessionID[key]
        let members: [SessionContextSubagent]
        if update.subagents.isEmpty {
            members = base?.subagents ?? []
        } else {
            members = Self.mergeSubagents(
                base?.subagents ?? [], update.subagents, positions: &memberIndices[key, default: [:]],
                origin: &memberOrigins[key], projection: projection
            )
            // Reuse the index for activity-only events, including large directories.
            if members.count != (base?.subagents.count ?? 0) || update.subagents.contains(where: { row in
                guard let index = memberIndices[key]?[row.id] else { return false }
                return base?.subagents[index].displayName != members[index].displayName
            }) {
                let appendedOne = update.subagents.count == 1 && members.count == (base?.subagents.count ?? 0) + 1
                turnProgress.directory(for: key).update(members, appendedOne: appendedOne)
            }
        }
        var merged = Self.merged(base: base, update: update, maxTasks: maxTasks, members: members)
        // A replay with a fresh receive timestamp is not a UI change.
        if merged != base { merged.updatedAt = update.updatedAt ?? merged.updatedAt ?? Date() }
        return merged
    }

    private static func merged(
        base: SessionContextSnapshot?,
        update: SessionContextSnapshot,
        maxTasks: Int,
        members: [SessionContextSubagent]
    ) -> SessionContextSnapshot {
        guard var base else {
            var next = update
            next.tasks = Array(update.tasks.prefix(maxTasks))
            next.subagents = members
            next.parentThreadID = nonEmpty(next.parentThreadID, nil)
            next.isSubagent = mergedSubagentFlag(
                base: nil,
                update: next.isSubagent,
                hasParent: next.parentThreadID != nil
            )
            return next
        }
        base.sessionID = update.sessionID ?? base.sessionID
        // Sparse status and approval updates use the session spelling as a
        // placeholder. Do not replace an independently learned thread with it.
        if base.threadID == nil || update.threadID != update.sessionID {
            base.threadID = nonEmpty(update.threadID, base.threadID)
        }
        // ownership 是线程身份，不是瞬时状态。稀疏 status/task 更新不得把已知 child 降级成 root。
        base.createdAt = base.createdAt ?? update.createdAt
        base.parentThreadID = nonEmpty(base.parentThreadID, update.parentThreadID)
        base.isSubagent = mergedSubagentFlag(
            base: base.isSubagent,
            update: update.isSubagent,
            hasParent: base.parentThreadID != nil
        )
        base.status = update.status ?? base.status
        base.environment = mergeEnvironment(base.environment, update.environment)
        base.git = update.git ?? base.git
        base.goal = update.goal ?? base.goal
        base.tasks = mergeTasks(base.tasks, update.tasks, limit: maxTasks)
        base.sources = mergeSources(base.sources, update.sources)
        base.subagents = members
        return base
    }

    private static func mergeEnvironment(
        _ base: SessionContextEnvironment?,
        _ update: SessionContextEnvironment?
    ) -> SessionContextEnvironment? {
        guard var update else {
            return base
        }
        if let base {
            update.id = nonEmpty(update.id, base.id)
            update.kind = nonEmpty(update.kind, base.kind)
            update.label = nonEmpty(update.label, base.label)
            update.cwd = nonEmpty(update.cwd, base.cwd)
            update.provider = nonEmpty(update.provider, base.provider)
            update.runtimeProvider = nonEmpty(update.runtimeProvider, base.runtimeProvider)
        }
        return update
    }

    private static func mergeTasks(
        _ base: [SessionContextTask],
        _ update: [SessionContextTask],
        limit: Int
    ) -> [SessionContextTask] {
        guard !update.isEmpty else {
            return base
        }
        var seen = Set<String>()
        var out: [SessionContextTask] = []
        for task in update + base {
            let key = task.id.isEmpty ? "\(task.kind):\(task.title)" : task.id
            guard !seen.contains(key) else {
                continue
            }
            seen.insert(key)
            out.append(task)
            if out.count >= limit {
                break
            }
        }
        return out
    }

    // A new snapshot can still contain duplicate source IDs. Replaying it
    // must apply the normal de-duplication, including the anonymous fallback.
    private static func hasUniqueSourceIDs(_ sources: [SessionContextSource]) -> Bool {
        guard sources.count > 1 else { return true }
        var ids = Set<String>()
        return sources.allSatisfy { !$0.id.isEmpty && ids.insert($0.id).inserted }
    }

    private static func mergeSources(
        _ base: [SessionContextSource],
        _ update: [SessionContextSource]
    ) -> [SessionContextSource] {
        if update.isEmpty, hasUniqueSourceIDs(base) { return base }
        if base.count == 1, update.count == 1, !base[0].id.isEmpty, base[0].id == update[0].id {
            return update
        }
        return mergeUnique(update + base) { source in
            source.id.isEmpty ? "\(source.kind):\(source.label)" : source.id
        }
    }

    private static func mergeSubagents(
        _ base: [SessionContextSubagent],
        _ update: [SessionContextSubagent],
        positions: inout [String: Int],
        origin: inout MemberOrigin?,
        projection: MemberOrigin?
    ) -> [SessionContextSubagent] {
        var result = base
        for var change in update {
            guard CodexSubagentItemProjection.validID(change.id) != nil,
                  change.id != change.parentThreadID else { continue }
            let index = positions[change.id]
            let previous = index.map { result[$0] }
            if let parent = previous?.parentThreadID, let next = change.parentThreadID, parent != next { continue }
            if change.clearsPendingApproval {
                guard let previous else { continue }
                if let resolved = change.resolvedApprovalID, previous.pendingApproval?.id != resolved { continue }
                change.pendingApproval = nil
            } else {
                change.pendingApproval = change.pendingApproval ?? previous?.pendingApproval
            }
            // The source applies to accepted rows, not an entire directory.
            // An ignored or resolved request never takes ownership of a copy.
            if let projection {
                if previous == nil {
                    if origin?.source != projection.source { origin = projection }
                    origin?.copies.insert(change.id)
                }
                if projection.fromHistory, origin?.source == projection.source { origin?.fromHistory = true }
            } else if !change.clearsPendingApproval, origin?.copies.remove(change.id) != nil,
                      origin?.copies.isEmpty == true {
                origin = nil
            }
            change.liveApprovals = change.liveApprovals ?? previous?.liveApprovals
            change.liveInputCount = change.liveInputCount ?? previous?.liveInputCount
            if let live = change.liveApprovals { change.pendingApproval = live.first?.approval }
            if let previous {
                if change.liveApprovals != nil, let known = previous.nickname { change.nickname = known }
                change.supplement(from: previous)
                if change.pendingApproval == nil && previous.pendingApproval != nil {
                    if change.status == SessionStatus.waitingForApproval.rawValue { change.status = nil }
                    if change.statusMessage == previous.pendingApproval?.title { change.statusMessage = nil }
                }
            }
            change.clearsPendingApproval = false
            change.resolvedApprovalID = nil
            change.startsExecution = false
            if change.status == nil && change.pendingApproval != nil {
                change.status = SessionStatus.waitingForApproval.rawValue
            }
            if change == previous { continue }
            if let index {
                result[index] = change
            } else {
                positions[change.id] = result.count
                result.append(change)
            }
        }
        return result
    }

    private static func mergeUnique<T>(_ values: [T], key: (T) -> String) -> [T] {
        var seen = Set<String>()
        var out: [T] = []
        for value in values {
            let key = key(value)
            guard !key.isEmpty, !seen.contains(key) else {
                continue
            }
            seen.insert(key)
            out.append(value)
        }
        return out
    }

    private static func statusType(from status: String) -> String {
        switch status {
        case "running", "waiting_for_approval", "waiting_for_input":
            return "active"
        case "failed":
            return "systemError"
        case "history":
            return "notLoaded"
        default:
            return status
        }
    }

    private static func nonEmpty(_ preferred: String?, _ fallback: String?) -> String? {
        guard let preferred, !preferred.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return fallback
        }
        return preferred
    }

    private static func mergedSubagentFlag(
        base: Bool?,
        update: Bool?,
        hasParent: Bool
    ) -> Bool? {
        if hasParent || base == true || update == true {
            return true
        }
        return update ?? base
    }
}
