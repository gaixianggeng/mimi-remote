import SwiftUI

extension EnvironmentValues {
    @Entry var desktopStatusRows: DesktopStatusRows? = nil
}

private struct DesktopStatusVisibility: ViewModifier {
    @Environment(\.desktopStatusRows) private var rows
    let id: SessionID

    func body(content: Content) -> some View {
        content
            .onAppear { rows?.show(id) }
            .onDisappear { rows?.hide(id) }
            .onChange(of: id) { prior, current in
                rows?.hide(prior)
                rows?.show(current)
            }
    }
}

extension View {
    func observeDesktopStatus(_ id: SessionID) -> some View {
        modifier(DesktopStatusVisibility(id: id))
    }
}

/// Scrolling should not publish a change to every session row.
@MainActor
final class DesktopStatusRows {
    private var counts: [SessionID: Int] = [:]
    func show(_ id: SessionID) { counts[id, default: 0] += 1 }
    func hide(_ id: SessionID) {
        if let count = counts[id], count > 1 { counts[id] = count - 1 }
        else { counts[id] = nil }
    }
    var visibleIDs: Set<SessionID> { Set(counts.keys) }
}

// 服务端时间精度是秒。只在同一秒保留已替换的回合，重放不能覆盖后来的结果。
struct DesktopEndObservation {
    let connection: UUID
    let completedAt: Int
    private var turnID: TurnID
    private var replaced: Set<TurnID> = []

    init(connection: UUID, completedAt: Int, turnID: TurnID) {
        self.connection = connection
        self.completedAt = completedAt
        self.turnID = turnID
    }

    mutating func acceptSameSecond(_ next: TurnID) -> Bool {
        if turnID == next { return true }
        // 探测间隔至少 5 秒。异常地持续返回同一秒的新 ID 时也不无限累积历史。
        guard !replaced.contains(next), replaced.count < 64 else { return false }
        replaced.insert(turnID)
        turnID = next
        return true
    }
}

/// A lock and an old unfinished turn are insufficient on first load. Wait for
/// the same open turn to advance while this connection is observing it.
struct DesktopTurnSample {
    let connection: UUID
    let turn: String
    let updated: Date
    let observed: Date

    init?(_ result: CodexAppServerJSONValue, session: AgentSession, now: Date) {
        guard let connection = session.codexStateConnection,
              result["writerHeldElsewhere"]?.boolValue == true,
              let last = result["data"]?.arrayValue?.first,
              let id = last["id"]?.stringValue, !id.isEmpty,
              let status = last["status"]?.stringValue, ["inProgress", "interrupted"].contains(status),
              last["completedAt"] == .null,
              let date = [session.externalSyncState?.transcriptUpdatedAt, session.updatedAt].compactMap({ $0 }).max()
        else { return nil }
        self.connection = connection
        turn = id
        updated = date
        observed = now
    }

    func advanced(since previous: Self?) -> Bool {
        guard let previous, previous.connection == connection, previous.turn == turn else { return false }
        return updated > previous.updated && updated > previous.observed.addingTimeInterval(-1)
            && (-5...45).contains(observed.timeIntervalSince(updated))
            && (0...45).contains(observed.timeIntervalSince(previous.observed))
    }
}

extension SessionStore {
    struct Probe {
        let id: SessionID
        let connection: UUID
        let previous: CodexDesktopTurn?
        let revision: String?
        let version: SessionCompletionVersion
        let lastCheck: Date
    }

    /// A single foreground loop owns the budget. Requests run in pairs, never
    /// subscribe, and do not contend for one of the four live transcript slots.
    func monitorDesktopTurns() async {
        while !Task.isCancelled {
            prepareCodexSyncScope()
            let scope = appStore.activeHostScope
            expireDesktopEvidence(now: sessionListNow())
            if !isNetworkUnavailable, connectionTermination == nil, !appStore.requiresRePairing,
               let bundle = appStore.activeRuntimeBundle {
                let activeConnection = await bundle.codex.activeStateConnectionID
                guard !Task.isCancelled else { return }
                guard appStore.activeHostScope == scope, appStore.activeRuntimeBundle === bundle else { continue }
                if let activeConnection {
                    let probes = desktopProbes(now: sessionListNow(), activeConnection: activeConnection)
                    for offset in stride(from: 0, to: probes.count, by: 2) {
                        guard !Task.isCancelled else { return }
                        // 换主机或重连时只放弃旧批次。两端选中同一项目时，前台任务不会重建。
                        guard appStore.activeHostScope == scope, appStore.activeRuntimeBundle === bundle else { break }
                        let pair = probes[offset..<min(offset + 2, probes.count)]
                        await withTaskGroup(of: (SessionID, CodexAppServerJSONValue?).self) { group in
                            let runtime = bundle.codex
                            for probe in pair {
                                codexSessionSync.lastCheck[probe.id] = sessionListNow()
                                codexSessionSync.changed.remove(probe.id)
                                group.addTask {
                                    let result = try? await runtime.probeDesktopTurn(probe.id, on: probe.connection)
                                    return (probe.id, result)
                                }
                            }
                            for await (id, result) in group {
                                guard !Task.isCancelled, appStore.activeHostScope == scope,
                                      appStore.activeRuntimeBundle === bundle,
                                      let probe = pair.first(where: { $0.id == id }) else { continue }
                                applyDesktopProbe(probe, result: result)
                            }
                        }
                    }
                    if !Task.isCancelled, appStore.activeHostScope == scope, appStore.activeRuntimeBundle === bundle,
                       let receiptConnection = await bundle.codex.activeStateConnectionID,
                       !Task.isCancelled, appStore.activeHostScope == scope, appStore.activeRuntimeBundle === bundle {
                        await refreshStaleVisibleReceipts(
                            bundle: bundle,
                            scope: scope,
                            activeConnection: receiptConnection
                        )
                    }
                }
            }
            guard appStore.activeHostScope == scope else { continue }
            expireDesktopEvidence(now: sessionListNow())
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    // 同主机重连后，首页之外的残留行可能仍带着旧连接 UUID 与更早回执时间。
    // 只挑选已归属当前活跃连接的行合批刷新，避免旧连接反复命中并饿死当前连接可见行。
    func staleVisibleReceiptBatch(activeConnection: UUID, uptime: UInt64) -> [SessionID] {
        var ids = desktopStatusRows.visibleIDs
        if let selectedSessionID { ids.insert(selectedSessionID) }
        return ids.compactMap { id -> (SessionID, UInt64)? in
            let order = codexSessionSync.receiptOrder[id]
            guard let row = sessionsByID[id], row.codexStateConnection == activeConnection,
                  row.cwdMissing != true else { return nil }
            // 暖快照只恢复了行。新连接还没有回执时，顺序表的零值不能盖住旧回执时间。
            let observed = max(order?.newest ?? 0, row.codexReceipt?.observed ?? 0)
            guard observed > 0,
                  order?.pendingConfirmation != nil || (uptime > observed && uptime - observed > 35_000_000_000)
            else { return nil }
            return (id, observed)
        }
        .sorted { $0.1 < $1.1 }
        .prefix(20)
        .map(\.0)
    }

    // A desktop in a different process does not push changes into this socket.
    // Usually the 15/30 s list refresh covers the rows already. At most once
    // per 15 s group the remaining visible rows into a single bounded request.
    func refreshStaleVisibleReceipts(
        bundle: AppServerRuntimeBundle,
        scope: HostScope,
        activeConnection: UUID
    ) async {
        let now = sessionListNow()
        guard now.timeIntervalSince(codexSessionSync.lastBatch) >= 15 else { return }
        let batch = staleVisibleReceiptBatch(
            activeConnection: activeConnection,
            uptime: DispatchTime.now().uptimeNanoseconds
        )
        guard !batch.isEmpty else { return }
        codexSessionSync.lastBatch = now
        // One expedited check per suspicious notice, within the existing
        // budget. On a missing row or failure, keep the mark and normal TTL.
        let checks = batch.compactMap { id -> (SessionID, UInt64)? in
            guard let order = codexSessionSync.receiptOrder[id], order.pendingConfirmation != nil else { return nil }
            return (id, order.snapshotFloor)
        }
        let values = try? await bundle.codex.refreshVisibleReceipts(batch, on: activeConnection)
        guard !Task.isCancelled, appStore.activeHostScope == scope, appStore.activeRuntimeBundle === bundle else { return }
        for (id, floor) in checks where sessionsByID[id]?.codexStateConnection == activeConnection
            && codexSessionSync.receiptOrder[id]?.snapshotFloor == floor {
            codexSessionSync.receiptOrder[id]?.pendingConfirmation = nil
        }
        if let values { acceptReceipts(values) }
    }

    func desktopProbes(now: Date, activeConnection: UUID? = nil) -> [Probe] {
        var ids = desktopStatusRows.visibleIDs
        if let selectedSessionID { ids.insert(selectedSessionID) }
        ids.formUnion(codexSessionSync.lastSuccess.keys)
        ids.formUnion(codexSessionSync.changed)
        let candidates: [Probe] = ids.compactMap { id in
            guard let session = sessionsByID[id],
                  let connection = session.codexStateConnection,
                  activeConnection == nil || connection == activeConnection,
                  session.writerHeldElsewhere == true,
                  !session.isRunning, session.cwdMissing != true else { return nil }
            let active = session.isExternallyRunningOnComputer
            let last = codexSessionSync.lastCheck[id] ?? .distantPast
            guard now.timeIntervalSince(last) >= (active || codexSessionSync.changed.contains(id) ? 5 : 15) else { return nil }
            return Probe(id: id, connection: connection, previous: session.desktopTurn,
                         revision: session.externalSyncState?.transcriptRevision,
                         version: SessionCompletionVersion(session: session), lastCheck: last)
        }
        return Array(candidates.sorted { $0.lastCheck < $1.lastCheck }.prefix(8))
    }

    // 占用解除本身不代表完成。只认明确的终态和时间，先与同连接上观察到的运行回合核对。
    private func confirmedDesktopEndAtRelease(
        _ probe: Probe, session: AgentSession, result: CodexAppServerJSONValue
    ) -> TurnID? {
        guard session.activeTurnID == nil, !session.activityState.needsYou, !session.isLocalDraft,
              probe.version == SessionCompletionVersion(session: session),
              let state = historyReadStateBySessionID[probe.id],
              let last = result["data"]?.arrayValue?.first,
              let turnID = last["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !turnID.isEmpty,
              let status = last["status"]?.stringValue, ["completed", "failed", "interrupted"].contains(status),
              let completed = last["completedAt"]?.intValue, completed > 0 else { return nil }
        if let started = last["startedAt"]?.intValue, started <= 0 || started > completed { return nil }
        if state.observedRunning, state.pendingExternalTurn == true, state.pendingTurnID == turnID {
            let confirmed = codexSessionSync.confirmedRunning[probe.id]
            if session.desktopTurn == .running(turnID)
                || (session.desktopTurn == .unknown && confirmed?.connection == probe.connection
                    && confirmed?.turnID == turnID) {
                return turnID
            }
        }
        // 未观察到运行时，仍只在本机水位回退路径合并已知终态，避免吞掉实际活动。
        guard let previous = session.completedDesktopTurnID,
              session.codexReceipt == nil, session.externalSyncState == nil, !session.blocksHistoryRead,
              let latest = state.latestCompletion, latest.turnID == previous else { return nil }
        if turnID != previous { return turnID }
        guard probe.version.recencyAt == nil, probe.version.revision == nil, probe.version.lastSeq == nil,
              let oldDate = latest.updatedAt, let date = probe.version.updatedAt, date > oldDate else { return nil }
        return turnID
    }

    /// 只比较同一连接上服务端提供的秒值。缺时间仍走回合身份判断，同秒可能完成多轮。
    private func acceptDesktopEndTime(_ result: CodexAppServerJSONValue, turnID: TurnID, for probe: Probe) -> Bool {
        guard let end = result["data"]?.arrayValue?.first?["completedAt"]?.intValue, end > 0 else { return true }
        if let run = codexSessionSync.confirmedRunning[probe.id], run.connection == probe.connection,
           let start = run.startedAt, end < start { return false }
        if var prior = codexSessionSync.lastDesktopEnd[probe.id], prior.connection == probe.connection {
            guard end >= prior.completedAt else { return false }
            if end == prior.completedAt {
                guard prior.acceptSameSecond(turnID) else { return false }
                codexSessionSync.lastDesktopEnd[probe.id] = prior
                return true
            }
        }
        codexSessionSync.lastDesktopEnd[probe.id] = DesktopEndObservation(
            connection: probe.connection, completedAt: end, turnID: turnID
        )
        return true
    }

    func applyDesktopProbe(_ probe: Probe, result: CodexAppServerJSONValue?) {
        guard let current = sessionsByID[probe.id], current.writerHeldElsewhere == true,
              current.codexStateConnection == probe.connection, !current.isRunning,
              current.desktopTurn == probe.previous, let result else { return }
        let revisionChanged = current.externalSyncState?.transcriptRevision != probe.revision
        // A missing lock verdict (e.g. lsof timed out) is a failed check. Keep
        // the last observation only until its existing expiry, without renewing it.
        guard let held = result["writerHeldElsewhere"]?.boolValue else { return }
        guard held else {
            guard !revisionChanged else { return }
            if let turnID = confirmedDesktopEndAtRelease(probe, session: current, result: result),
               acceptDesktopEndTime(result, turnID: turnID, for: probe) {
                synchronizeHistoryReadStates(releasedDesktopEnd: (probe.id, turnID))
            }
            codexSessionSync.unconfirmed[probe.id] = nil
            codexSessionSync.lastSuccess[probe.id] = nil
            codexSessionSync.confirmedRunning[probe.id] = nil
            codexSessionSync.changed.remove(probe.id)
            updateSession(probe.id) {
                $0.writerHeldElsewhere = false
                $0.desktopTurn = nil
                $0.externalSyncState = nil
            }
            return
        }
        let now = sessionListNow()
        let sample = DesktopTurnSample(result, session: current, now: now)
        let confirmedTurnID: String? = if let confirmed = codexSessionSync.confirmedRunning[probe.id],
                                          confirmed.connection == probe.connection {
            confirmed.turnID
        } else {
            nil
        }
        let next = CodexDesktopTurn.evidence(
            result, previous: probe.previous, confirmedRunningTurnID: confirmedTurnID, now: now,
            observedProgress: sample?.advanced(since: codexSessionSync.unconfirmed[probe.id]) == true
        )
        // 历史索引可能又返回上一轮的结束。它既不能结束新一轮，也不能续期运行证据。
        if case let .ended(turnID) = next, let state = historyReadStateBySessionID[probe.id],
           state.pendingExternalTurn == true, state.pendingTurnID != turnID,
           state.latestCompletion?.turnID == turnID { return }
        // 探测期间若本地 transcriptRevision 已前进，拒绝可能滞后的结束或降级判断，
        // 但仍允许当前回合续期与进展采样，避免流式输出期间误触发 11 秒过期。
        if revisionChanged {
            switch next {
            case .ended:
                return
            case .unknown:
                if case .running = probe.previous { return }
            case .running:
                break
            }
        }
        if case let .ended(turnID) = next, !acceptDesktopEndTime(result, turnID: turnID, for: probe) { return }
        codexSessionSync.unconfirmed[probe.id] = next == .unknown ? sample : nil
        switch next {
        case .running(let turnID):
            let priorStart = confirmedTurnID == turnID ? codexSessionSync.confirmedRunning[probe.id]?.startedAt : nil
            let start = result["data"]?.arrayValue?.first?["startedAt"]?.intValue
            codexSessionSync.lastSuccess[probe.id] = now
            codexSessionSync.confirmedRunning[probe.id] = CodexConfirmedDesktopTurn(
                connection: probe.connection, turnID: turnID, observed: DispatchTime.now().uptimeNanoseconds,
                checkedAt: now, startedAt: priorStart ?? start.flatMap { $0 > 0 ? $0 : nil }
            )
        case .ended:
            codexSessionSync.lastSuccess[probe.id] = nil
            codexSessionSync.confirmedRunning[probe.id] = nil
        case .unknown:
            codexSessionSync.lastSuccess[probe.id] = nil
            let sameIncompleteTurn: Bool = {
                guard let confirmedTurnID,
                      let last = result["data"]?.arrayValue?.first,
                      last["id"]?.stringValue == confirmedTurnID,
                      last["completedAt"] == nil,
                      let status = last["status"]?.stringValue,
                      status == "inProgress" || status == "interrupted" else { return false }
                return true
            }()
            if !sameIncompleteTurn {
                codexSessionSync.confirmedRunning[probe.id] = nil
            }
        }
        guard current.desktopTurn != next else { return }
        updateSession(probe.id) { $0.desktopTurn = next }
        if case .running = probe.previous, case .ended = next {
            scheduleSessionListReconciliation(projectID: current.projectID)
        }
    }

    func expireDesktopEvidence(now: Date) {
        let stale = codexSessionSync.lastSuccess.compactMap { id, checked in
            now.timeIntervalSince(checked) >= 11 ? id : nil
        }
        for id in stale {
            codexSessionSync.lastSuccess[id] = nil
            if let session = sessionsByID[id], session.isExternallyRunningOnComputer {
                if codexSessionSync.confirmedRun(for: session) == nil,
                   case let .running(turnID) = session.desktopTurn,
                   let connection = session.codexStateConnection {
                    codexSessionSync.confirmedRunning[id] = CodexConfirmedDesktopTurn(
                        connection: connection, turnID: turnID
                    )
                }
                // 过期降级后排一次复核，避免该行离开「进行中」滚离视口后回前台不再探测。
                codexSessionSync.changed.insert(id)
                updateSession(id) { $0.desktopTurn = .unknown }
            }
        }
    }
}
