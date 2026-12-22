import Foundation

@MainActor
final class SessionContextStore: ObservableObject {
    @Published private var activeProfileID = ""
    @Published private var contextsBySessionID: [ScopedSessionID: SessionContextSnapshot] = [:]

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

    init() {
        turnProgress.didRemoveScope = { [weak self] key in
            guard let self else { return }
            if self.harnessLedgers.removeValue(forKey: key) != nil, key.profileID == self.activeProfileID {
                self.onHarnessMembers?([key.sessionID: []])
            }
            self.historyOrdinals[key] = nil
            guard var context = self.contextsBySessionID[key] else { return }
            // Match the transcript LRU. Live rows may still own a request.
            context.subagents.removeAll { row in
                let status = SubagentStatusPresentation.productStatus(for: row)
                if status == .awaitingApproval || status == .awaitingInput { return false }
                return row.harnessMember || status.isTerminal || (row.isHistory && status == .unknown)
            }
            context.harnessTeam = nil
            self.memberIndices[key] = Dictionary(uniqueKeysWithValues: context.subagents.enumerated().map { ($1.id, $0) })
            if !context.subagents.isEmpty { self.turnProgress.directory(for: key).update(context.subagents) }
            if self.contextsBySessionID[key] != context { self.contextsBySessionID[key] = context }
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
        harnessLedgers = harnessLedgers.filter { $0.key.profileID != profileID }
        harnessDirectory = harnessDirectory.filter { $0.key.profileID != profileID }
        installations[profileID] = nil
        historyOrdinals = historyOrdinals.filter { $0.key.profileID != profileID }
        providers = providers.filter { $0.key.profileID != profileID }
        memberIndices = memberIndices.filter { $0.key.profileID != profileID }
        let filteredContexts = contextsBySessionID.filter { $0.key.profileID != profileID }
        if filteredContexts.count != contextsBySessionID.count {
            contextsBySessionID = filteredContexts
        }
    }

    func context(for sessionID: SessionID?) -> SessionContextSnapshot? {
        guard let sessionID else {
            return nil
        }
        return contextsBySessionID[scopedSessionID(for: sessionID)]
    }

    func upsert(_ context: SessionContextSnapshot, fallbackSessionID: SessionID?) {
        let sessionID = context.sessionID ?? fallbackSessionID
        guard let sessionID, !sessionID.isEmpty else {
            return
        }
        var next = context
        next.sessionID = sessionID
        let scopedSessionID = scopedSessionID(for: sessionID)
        if let provider = context.environment?.runtimeProvider, !provider.isEmpty {
            if let previous = providers[scopedSessionID], previous != provider {
                turnProgress.remove(scope: scopedSessionID)
                harnessLedgers[scopedSessionID] = nil
                if provider != "deepseek" { harnessDirectory[scopedSessionID] = nil }
                memberIndices[scopedSessionID] = nil
                historyOrdinals[scopedSessionID] = nil
                contextsBySessionID[scopedSessionID] = nil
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
            return
        }
        contextsBySessionID[scopedSessionID] = merged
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
            context.subagents = ledger.rows
            turnProgress.directory(for: key).update(ledger.rows)
            memberIndices[key] = Dictionary(uniqueKeysWithValues: ledger.rows.enumerated().map { ($1.id, $0) })
        }
        contextsBySessionID[key] = context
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
        if var context = session.context {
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
            upsert(context, fallbackSessionID: session.id)
            return
        }
        let context = SessionContextSnapshot(
            sessionID: session.id,
            threadID: session.resumeID,
            createdAt: session.createdAt,
            parentThreadID: session.parentThreadID,
            isSubagent: session.isSubagentThread ? true : session.isSubagent,
            status: SessionContextStatus(type: Self.statusType(from: session.status)),
            environment: SessionContextEnvironment(
                id: "local",
                kind: "local",
                label: L10n.text("ui.local"),
                cwd: session.dir,
                provider: session.runtimeProvider ?? session.source,
                runtimeProvider: session.runtimeProvider
            ),
            goal: session.goal,
            tasks: [],
            sources: [SessionContextSource(id: "session_source", kind: "session", label: session.source, subtitle: nil)],
            updatedAt: session.updatedAt
        )
        upsert(context, fallbackSessionID: session.id)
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
        contextsBySessionID[scopedSessionID] = context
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
        contextsBySessionID[scopedSessionID] = context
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
        let attributed = approval?.attributed(
            owningSessionID: childSessionID,
            parentSessionID: parentSessionID,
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
            sessionID: parentSessionID,
            threadID: parentSessionID,
            subagents: [relation],
            updatedAt: Date()
        )
        upsert(update, fallbackSessionID: parentSessionID)
    }

    // Only propagate the incoming delta. Replaying the entire catalog once per
    // child makes a one-row update quadratic and can revive stale requests.
    private func attachSubagentsToParents(
        changes: [SessionContextSubagent],
        merged: SessionContextSnapshot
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
            for candidate in candidates where candidate != merged.sessionID {
                let key = scopedSessionID(for: candidate)
                let update = SessionContextSnapshot(
                    sessionID: candidate, threadID: parent, subagents: updates, updatedAt: merged.updatedAt
                )
                let next = mergeContext(update, key: key)
                if candidate == parent {
                    let childRows = updates.filter { $0.id == merged.sessionID && parent == merged.parentThreadID }
                    turnProgress.receive([], for: key, interactions: childRows) { id in
                        guard let index = self.memberIndices[key]?[id] else { return nil }
                        return next.subagents[index]
                    }
                }
                if contextsBySessionID[key] != next {
                    contextsBySessionID[key] = next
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
        guard var context = contextsBySessionID[key] else { return }
        var changed = false
        for index in context.subagents.indices {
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
        if changed { contextsBySessionID[key] = context }
    }

    func clearLiveApprovals(parent: SessionID) {
        resetMemberHistory(parent: parent, retiringConnection: true)
        guard let context = context(for: parent) else { return }
        let clears = context.subagents.compactMap { member -> SessionContextSubagent? in
            guard member.parentThreadID == parent,
                  member.liveApprovals?.isEmpty == false || (member.liveInputCount ?? 0) > 0 else { return nil }
            var delta = SessionContextSubagent(id: member.id, parentThreadID: parent)
            delta.liveApprovals = []
            delta.liveInputCount = 0
            return delta
        }
        guard !clears.isEmpty else { return }
        upsert(SessionContextSnapshot(sessionID: parent, subagents: clears), fallbackSessionID: parent)
    }

    private func mergeContext(_ update: SessionContextSnapshot, key: ScopedSessionID) -> SessionContextSnapshot {
        let base = contextsBySessionID[key]
        let members: [SessionContextSubagent]
        if update.subagents.isEmpty {
            members = base?.subagents ?? []
        } else {
            members = Self.mergeSubagents(base?.subagents ?? [], update.subagents, positions: &memberIndices[key, default: [:]])
            // Reuse the index for activity-only events, including large directories.
            if members.count != (base?.subagents.count ?? 0) || update.subagents.contains(where: { row in
                guard let index = memberIndices[key]?[row.id] else { return false }
                return base?.subagents[index].displayName != members[index].displayName
            }) {
                turnProgress.directory(for: key).update(members)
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
        base.threadID = update.threadID ?? base.threadID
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

    private static func mergeSources(
        _ base: [SessionContextSource],
        _ update: [SessionContextSource]
    ) -> [SessionContextSource] {
        mergeUnique(update + base) { source in
            source.id.isEmpty ? "\(source.kind):\(source.label)" : source.id
        }
    }

    private static func mergeSubagents(
        _ base: [SessionContextSubagent],
        _ update: [SessionContextSubagent],
        positions: inout [String: Int]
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
