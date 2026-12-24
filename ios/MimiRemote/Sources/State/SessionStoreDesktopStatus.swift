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
                let probes = desktopProbes(now: sessionListNow())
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
                if !Task.isCancelled, appStore.activeHostScope == scope, appStore.activeRuntimeBundle === bundle {
                    await refreshStaleVisibleReceipts(bundle: bundle, scope: scope)
                }
            }
            guard appStore.activeHostScope == scope else { continue }
            expireDesktopEvidence(now: sessionListNow())
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    // A desktop in a different process does not push changes into this socket.
    // Usually the 15/30 s list refresh covers the rows already. At most once
    // per 15 s group the remaining visible rows into a single bounded request.
    private func refreshStaleVisibleReceipts(bundle: AppServerRuntimeBundle, scope: HostScope) async {
        let now = sessionListNow()
        guard now.timeIntervalSince(codexSessionSync.lastBatch) >= 15 else { return }
        var ids = desktopStatusRows.visibleIDs
        if let selectedSessionID { ids.insert(selectedSessionID) }
        let uptime = DispatchTime.now().uptimeNanoseconds
        let stale = ids.compactMap { id -> (SessionID, UUID, UInt64)? in
            guard let row = sessionsByID[id], let connection = row.codexStateConnection,
                  row.cwdMissing != true, let observed = codexSessionSync.newestReceipt[id],
                  uptime > observed, uptime - observed > 35_000_000_000 else { return nil }
            return (id, connection, observed)
        }.sorted { $0.2 < $1.2 }
        guard let connection = stale.first?.1 else { return }
        let batch = stale.filter { $0.1 == connection }.prefix(20).map { $0.0 }
        codexSessionSync.lastBatch = now
        guard let values = try? await bundle.codex.refreshVisibleReceipts(batch, on: connection),
              !Task.isCancelled, appStore.activeHostScope == scope, appStore.activeRuntimeBundle === bundle else { return }
        acceptReceipts(values)
    }

    func desktopProbes(now: Date) -> [Probe] {
        var ids = desktopStatusRows.visibleIDs
        if let selectedSessionID { ids.insert(selectedSessionID) }
        ids.formUnion(codexSessionSync.lastSuccess.keys)
        ids.formUnion(codexSessionSync.changed)
        let candidates: [Probe] = ids.compactMap { id in
            guard let session = sessionsByID[id],
                  let connection = session.codexStateConnection, session.writerHeldElsewhere == true,
                  !session.isRunning, session.cwdMissing != true else { return nil }
            let active = session.isExternallyRunningOnComputer
            let last = codexSessionSync.lastCheck[id] ?? .distantPast
            guard now.timeIntervalSince(last) >= (active || codexSessionSync.changed.contains(id) ? 5 : 15) else { return nil }
            return Probe(id: id, connection: connection, previous: session.desktopTurn,
                         revision: session.externalSyncState?.transcriptRevision, lastCheck: last)
        }
        return Array(candidates.sorted { $0.lastCheck < $1.lastCheck }.prefix(8))
    }

    func applyDesktopProbe(_ probe: Probe, result: CodexAppServerJSONValue?) {
        guard let current = sessionsByID[probe.id], current.writerHeldElsewhere == true,
              current.codexStateConnection == probe.connection, !current.isRunning,
              current.desktopTurn == probe.previous,
              current.externalSyncState?.transcriptRevision == probe.revision, let result else { return }
        // A missing lock verdict (e.g. lsof timed out) is a failed check. Keep
        // the last observation only until its existing expiry, without renewing it.
        guard let held = result["writerHeldElsewhere"]?.boolValue else { return }
        guard held else {
            codexSessionSync.unconfirmed[probe.id] = nil
            codexSessionSync.lastSuccess[probe.id] = nil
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
        let next = CodexDesktopTurn.evidence(
            result, previous: probe.previous, now: now,
            observedProgress: sample?.advanced(since: codexSessionSync.unconfirmed[probe.id]) == true
        )
        codexSessionSync.unconfirmed[probe.id] = next == .unknown ? sample : nil
        if case .running = next {
            codexSessionSync.lastSuccess[probe.id] = now
        } else {
            codexSessionSync.lastSuccess[probe.id] = nil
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
            if sessionsByID[id]?.isExternallyRunningOnComputer == true {
                updateSession(id) { $0.desktopTurn = .unknown }
            }
        }
    }
}
