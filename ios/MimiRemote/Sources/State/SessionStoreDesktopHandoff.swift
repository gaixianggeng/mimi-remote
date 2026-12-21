import Foundation

struct DesktopCandidate: Identifiable {
    let session: AgentSession
    let snapshot: DesktopTurnSnapshot
    var id: SessionID { session.id }
}

struct DesktopHandoffPlan {
    let lease: HostSessionLease
    let candidates: [DesktopCandidate]
    let partial: Bool
    let response: DesktopHandoffResponse

    var canQuit: Bool { response.state == "ready" && response.confirmationID?.isEmpty == false }
    var desktopClosed: Bool { response.state == "exited" || response.state == "not_running" }
    var runningCount: Int { candidates.filter { $0.snapshot.interruptedAt == nil }.count }
    var canCheckInterruptions: Bool {
        desktopClosed || response.state == "disabled" || response.state == "unavailable"
    }
}

struct DesktopRecoveryBatch: Identifiable {
    struct Row: Identifiable {
        enum State: Equatable {
            case ready, starting, started, finished, busy, changed, unknown, failed
        }
        let candidate: DesktopCandidate
        let newlyInterrupted: Bool
        var selected: Bool
        var action = DesktopResumeAction.continueTask
        var state = State.ready
        var id: SessionID { candidate.id }
        var selectable: Bool { state == .ready || state == .busy || state == .failed }
    }

    let id = UUID()
    let source: HostSessionLease
    var rows: [Row]
    var partial: Bool
    struct Progress {
        let current: Int
        let total: Int
    }
    var progress: Progress?
    var submitting: Bool { progress != nil }

    var selection: [Row] { rows.filter { $0.selectable && $0.selected } }
    var hasRemaining: Bool { rows.contains { $0.selectable || $0.state == .unknown || $0.state == .starting } }
    var allSelected: Bool { rows.filter(\.selectable).allSatisfy(\.selected) }

    mutating func selectAll(_ selected: Bool) {
        guard !submitting else { return }
        for index in rows.indices where rows[index].selectable { rows[index].selected = selected }
    }

    /// Match by actual turn identity, not recency, a running badge, or title.
    /// A previously interrupted source is offered only for explicit manual recovery.
    static func match(
        before: [DesktopCandidate], after: [DesktopCandidate], source: HostSessionLease, manual: Bool
    ) -> [Row] {
        let byID = Dictionary(before.map { ($0.id, $0.snapshot) }, uniquingKeysWith: { first, _ in first })
        return after.compactMap { candidate in
            let now = candidate.snapshot
            guard let previous = byID[candidate.id], previous.matchesTurn(now),
                  previous.goal == now.goal, now.interruptedAt != nil, now.canContinue else { return nil }
            let justStopped = previous.interruptedAt == nil
            guard justStopped || (manual && candidate.id == source.sessionID && previous == now) else { return nil }
            return Row(candidate: candidate, newlyInterrupted: justStopped, selected: justStopped)
        }
    }
}

extension SessionStore {
    /// Opening a local thread normally subscribes with thread/resume. While
    /// the recovery decision is pending this could start an unchecked Goal.
    func awaitingDesktopRecovery(_ id: SessionID) -> Bool {
        guard let batch = desktopRecovery, batch.source.hostScope == appStore.activeHostScope else { return false }
        return batch.rows.contains { $0.id == id && ($0.selectable || $0.state == .starting) }
    }

    var selectedDesktopRecovery: DesktopRecoveryBatch? {
        guard let id = selectedSessionID, let batch = desktopRecovery, batch.hasRemaining,
              batch.source.hostScope == appStore.activeHostScope,
              batch.source.sessionID == id || batch.rows.contains(where: { $0.id == id }) else { return nil }
        return batch
    }

    func desktopHandoffIsCurrent(_ lease: HostSessionLease) -> Bool {
        isSessionActionHostCurrent(lease.hostScope) && connectionTermination == nil &&
            appStore.isConfigured && !appStore.requiresRePairing && !isNetworkUnavailable && !isAppInBackground
    }

    private func canInspectDesktop(_ session: AgentSession) -> Bool {
        supportsCodexThreadManagement(session) && !session.isSubagentThread &&
            session.cwdMissing != true && !archivedSessionIDs.contains(session.id) &&
            !duplicatingSessionIDs.contains(session.id) && session.status != "archived"
    }

    private func readDesktopCandidates(
        _ sessions: [AgentSession], lease: HostSessionLease, preview: Bool = false
    ) async throws -> (values: [DesktopCandidate], partial: Bool) {
        var values: [DesktopCandidate] = []
        var partial = false
        // Bound concurrent requests on weak links. The main actor owns host
        // routing; the app-server actors multiplex only read-only RPCs here.
        for start in stride(from: 0, to: sessions.count, by: 4) {
            try Task.checkCancellation()
            guard desktopHandoffIsCurrent(lease) else { throw DesktopContinuationError.stale }
            let probes = sessions[start..<min(start + 4, sessions.count)].map { session in
                Task { @MainActor [weak self] () throws -> DesktopCandidate? in
                    guard let self, self.desktopHandoffIsCurrent(lease), self.canInspectDesktop(session) else { return nil }
                    let api = try self.desktopContinuationClient(for: session.id)
                    guard let snapshot = try await api.desktopSnapshot(
                        sessionID: session.id, includeInterrupted: !preview || session.id == lease.sessionID
                    ) else { return nil }
                    guard snapshot.sessionID == session.id,
                          WorkspacePathIdentity.normalizedPath(snapshot.cwd) == WorkspacePathIdentity.normalizedPath(session.dir) else {
                        throw DesktopContinuationError.stale
                    }
                    return DesktopCandidate(session: session, snapshot: snapshot)
                }
            }
            for probe in probes {
                do { if let candidate = try await probe.value { values.append(candidate) } }
                catch { partial = true }
            }
        }
        try Task.checkCancellation()
        guard desktopHandoffIsCurrent(lease) else { throw DesktopContinuationError.stale }
        return (values, partial)
    }

    func prepareDesktopHandoff(for lease: HostSessionLease) async throws -> DesktopHandoffPlan {
        guard desktopQueueLease == lease, let source = selectedSession, desktopHandoffInFlight == nil,
              desktopQueues[lease]?.isSending != true else { throw DesktopContinuationError.stale }
        desktopHandoffInFlight = lease
        defer { if desktopHandoffInFlight == lease { desktopHandoffInFlight = nil } }
        let desktop = try desktopContinuationClient(for: lease.sessionID)
        var partial = false
        var recent = [AgentSession]()
        do {
            let page = try await desktop.desktopSessionsPage()
            recent = page.sessions
            partial = page.hasMore || page.nextCursor != nil
        } catch DesktopContinuationError.unavailable {
            throw DesktopContinuationError.unavailable
        } catch { partial = true }
        guard desktopQueueLease == lease else { throw DesktopContinuationError.stale }

        var seen = Set<SessionID>()
        let known = sessionsByID.values.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        let likely = known.filter { $0.isRunning || $0.writerHeldElsewhere == true || hasActiveWriterConflict(sessionID: $0.id) }
        let targets = ([source] + likely + recent + known).filter { canInspectDesktop($0) && seen.insert($0.id).inserted }
        let scan = try await readDesktopCandidates(Array(targets.prefix(64)), lease: lease, preview: true)
        guard desktopQueueLease == lease else { throw DesktopContinuationError.stale }
        let response = try await desktop.desktopHandoff(.init(threadID: source.id))
        guard desktopQueueLease == lease else { throw DesktopContinuationError.stale }
        let candidates = scan.values.filter { $0.snapshot.interruptedAt == nil || $0.id == source.id }
        return DesktopHandoffPlan(
            lease: lease, candidates: candidates,
            partial: partial || scan.partial || targets.count > 64, response: response
        )
    }

    /// Recheck without losing the pre-exit turn IDs if the user resolved a
    /// save dialog on the Mac or the original HTTP response was lost.
    func refreshDesktopHandoff(_ plan: DesktopHandoffPlan) async throws -> DesktopHandoffPlan {
        let lease = plan.lease
        let selection = currentSelectionLease()
        guard desktopHandoffIsCurrent(lease), selectedSessionID == lease.sessionID, desktopHandoffInFlight == nil
        else { throw DesktopContinuationError.stale }
        let desktop = try desktopContinuationClient(for: lease.sessionID)
        let response = try await desktop.desktopHandoff(.init(threadID: lease.sessionID))
        guard desktopHandoffIsCurrent(lease), isSelectionLeaseCurrent(selection) else {
            throw DesktopContinuationError.stale
        }
        return DesktopHandoffPlan(lease: lease, candidates: plan.candidates, partial: plan.partial, response: response)
    }

    /// The first confirmation only asks macOS to quit. Starting work requires
    /// a second, separate user choice, even when just one task was interrupted.
    func confirmDesktopQuit(_ plan: DesktopHandoffPlan) async throws -> DesktopHandoffPlan {
        let lease = plan.lease
        let selection = currentSelectionLease()
        guard desktopQueueLease == lease, let source = selectedSession, source.id == lease.sessionID,
              desktopHandoffInFlight == nil, plan.canQuit,
              let confirmation = plan.response.confirmationID, desktopQueues[lease]?.isSending != true
        else { throw DesktopContinuationError.stale }
        desktopHandoffInFlight = lease
        defer { if desktopHandoffInFlight == lease { desktopHandoffInFlight = nil } }
        // The source can start a new turn while the confirmation is open,
        // even if it was idle or already interrupted at preview.
        let others = plan.candidates.filter { $0.id != lease.sessionID }.map(\.session)
        let current = try await readDesktopCandidates(others + [source], lease: lease, preview: true)
        guard desktopQueueLease == lease, isSelectionLeaseCurrent(selection), desktopQueues[lease]?.isSending != true,
              !current.partial else { throw DesktopContinuationError.stale }
        let checked = current.values.filter { $0.snapshot.interruptedAt == nil }
        guard checked.allSatisfy({ now in plan.candidates.contains { $0.snapshot == now.snapshot } }) else {
            throw DesktopContinuationError.stale
        }
        if let previous = plan.candidates.first(where: { $0.id == lease.sessionID }),
           previous.snapshot.interruptedAt != nil,
           !current.values.contains(where: { $0.snapshot == previous.snapshot }) {
            throw DesktopContinuationError.stale
        }
        try Task.checkCancellation()
        let desktop = try desktopContinuationClient(for: lease.sessionID)
        var response: DesktopHandoffResponse
        do {
            response = try await desktop.desktopHandoff(.init(threadID: lease.sessionID, confirming: confirmation))
        } catch {
            response = DesktopHandoffResponse(state: "unknown", confirmationID: nil)
        }
        // A successful quit can release the writer conflict. Keep tracking the
        // selection and host, without requiring the conflict to still exist.
        func checkSelection() throws {
            guard desktopHandoffIsCurrent(lease), isSelectionLeaseCurrent(selection),
                  desktopHandoffInFlight == lease else { throw DesktopContinuationError.stale }
        }
        try checkSelection()
        // Never replay quit or prepare a replacement confirmation. Give a
        // slow exit a short grace period, then leave recheck to the user.
        let deadline = ContinuousClock.now + .seconds(6)
        for _ in 0..<3 {
            guard response.state == "waiting" || response.state == "unknown" else { break }
            try await Task.sleep(for: .milliseconds(1100))
            try checkSelection()
            guard ContinuousClock.now < deadline else { break }
            do {
                let status = try await desktop.desktopHandoff(.init(threadID: lease.sessionID, checking: confirmation))
                guard ["waiting", "unknown", "not_running", "changed", "expired", "disabled"].contains(status.state)
                else { break }
                response = status
            } catch AgentAPIError.server(let code, _) where (400..<500).contains(code) && code != 409 && code != 429 {
                // Older gateways do not implement status.
                break
            } catch {
                // A transient failure does not tell us whether the app exited.
            }
            try checkSelection()
        }
        try checkSelection()
        // Keep an older interrupted source available for manual recovery.
        // Matching rechecks its snapshot and leaves it initially unselected.
        let interruptedSource = plan.candidates.filter {
            $0.id == lease.sessionID && $0.snapshot.interruptedAt != nil
        }
        return DesktopHandoffPlan(
            lease: lease, candidates: checked + interruptedSource, partial: plan.partial, response: response
        )
    }

    func checkDesktopInterruptions(_ plan: DesktopHandoffPlan, manual: Bool = false) async throws {
        let lease = plan.lease
        let selection = currentSelectionLease()
        guard desktopHandoffIsCurrent(lease), selectedSessionID == lease.sessionID, desktopHandoffInFlight == nil,
              plan.canCheckInterruptions, manual || plan.desktopClosed else {
            throw DesktopContinuationError.stale
        }
        desktopHandoffInFlight = lease
        defer { if desktopHandoffInFlight == lease { desktopHandoffInFlight = nil } }
        let sessions = plan.candidates.map(\.session)
        var after = try await readDesktopCandidates(sessions, lease: lease)
        // AppKit can finish before the CLI has written its terminal turn.
        let unsettledSessions = after.values.filter { $0.snapshot.interruptedAt == nil }.map(\.session)
        if !unsettledSessions.isEmpty {
            try await Task.sleep(for: .seconds(1))
            let retry = try await readDesktopCandidates(unsettledSessions, lease: lease)
            after.values.removeAll { $0.snapshot.interruptedAt == nil }
            after.values.append(contentsOf: retry.values)
            after.partial = after.partial || retry.partial
        }
        guard isSelectionLeaseCurrent(selection) else { throw DesktopContinuationError.stale }
        var rows = DesktopRecoveryBatch.match(before: plan.candidates, after: after.values, source: lease, manual: manual)
        if let previous = desktopRecovery, previous.source.hostScope == lease.hostScope {
            // A second check must not submit an uncertain operation twice,
            // reselect a skipped row or discard a different pending session.
            for old in previous.rows where old.selectable || old.state == .unknown {
                if let index = rows.firstIndex(where: { $0.id == old.id }) {
                    if rows[index].candidate.snapshot == old.candidate.snapshot { rows[index] = old }
                } else if !sessions.contains(where: { $0.id == old.id }) {
                    rows.append(old)
                }
            }
        }
        let unsettled = after.values.contains { $0.snapshot.interruptedAt == nil }
        desktopRecovery = DesktopRecoveryBatch(
            source: lease, rows: rows, partial: plan.partial || after.partial || unsettled
        )
    }

    private func canResumeDesktopCandidate(_ candidate: DesktopCandidate, source: HostSessionLease) -> Bool {
        let id = candidate.id
        let current = sessionsByID[id] ?? candidate.session
        let lease = HostSessionLease(hostScope: source.hostScope, sessionID: id)
        return WorkspacePathIdentity.normalizedPath(current.dir) == WorkspacePathIdentity.normalizedPath(candidate.snapshot.cwd)
            && canInspectDesktop(current)
            && desktopQueues[lease]?.isSending != true
            && queuedRunningTurnsBySessionID[id]?.isEmpty != false
            && pendingPermissionTurnBoundariesBySessionID[id]?.isEmpty != false
            && !queuedTurnAwaitingStartSessionIDs.contains(id)
    }

    func startSelectedDesktopTasks(batchID: UUID) async {
        guard let batch = desktopRecovery, batch.id == batchID, !batch.submitting,
              !batch.selection.isEmpty, desktopHandoffIsCurrent(batch.source),
              desktopHandoffInFlight == nil else { return }
        // The live selection shrinks as each row starts. Count this submission
        // against its original selection, including on a retry.
        let selection = batch.selection
        desktopHandoffInFlight = batch.source
        defer {
            if desktopRecovery?.id == batchID { desktopRecovery?.progress = nil }
            if desktopHandoffInFlight == batch.source { desktopHandoffInFlight = nil }
        }
        for (offset, row) in selection.enumerated() {
            guard desktopRecovery?.id == batchID, desktopHandoffIsCurrent(batch.source),
                  let index = desktopRecovery?.rows.firstIndex(where: { $0.id == row.id }) else { return }
            desktopRecovery?.progress = .init(current: offset + 1, total: selection.count)
            let candidate = row.candidate
            let id = candidate.id
            guard canResumeDesktopCandidate(candidate, source: batch.source) else {
                desktopRecovery?.rows[index].state = .changed
                continue
            }
            desktopRecovery?.rows[index].state = .starting
            let state: DesktopRecoveryBatch.Row.State
            do {
                let desktop = try desktopContinuationClient(for: id)
                let source = batch.source
                let outcome = try await desktop.resumeDesktopTurn(candidate.snapshot, action: row.action) { [weak self] in
                    guard let self else { return false }
                    return self.desktopHandoffIsCurrent(source) && self.desktopRecovery?.id == batchID &&
                        self.canResumeDesktopCandidate(candidate, source: source)
                }
                guard isSessionHostCurrent(source.hostScope), desktopRecovery?.id == batchID else { return }
                switch outcome {
                case .unknown:
                    state = .unknown
                case .started, .finished:
                    var session = sessionsByID[id] ?? candidate.session
                    if case let .started(turnID) = outcome {
                        session.status = "running"
                        session.activeTurnID = turnID
                        if canInspectDesktop(session) {
                            setSessionControlState(.takenOver, sessionID: id)
                        }
                        state = .started
                    } else {
                        session.status = SessionStatus.completed.rawValue
                        session.activeTurnID = nil
                        state = .finished
                    }
                    session.writerHeldElsewhere = false
                    desktopRecovery?.rows[index].state = state
                    setActiveWriterConflict(false, sessionID: id)
                    upsert(session)
                    if selectedSessionID == id && desktopHandoffIsCurrent(source) {
                        if errorMessageOrigin == .writerConflict { setErrorMessage(nil) }
                        disconnectWebSocket()
                        connectWebSocket(session, replayBufferedEvents: false, allowNonRunning: true)
                    }
                }
            } catch DesktopContinuationError.busy { state = .busy }
            catch DesktopContinuationError.stale { state = .changed }
            catch { state = .failed }
            guard desktopRecovery?.id == batchID else { return }
            desktopRecovery?.rows[index].state = state
        }
    }
}
