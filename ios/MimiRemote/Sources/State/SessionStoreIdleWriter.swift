import Foundation

struct IdleWriterObservation: Equatable {
    let lease: HostSessionLease
    let connectionGeneration: Int
}

extension SessionStore {
    var idleWriterObservation: IdleWriterObservation? {
        guard let session = selectedSession, supportsCodexThreadManagement(session),
              session.canYieldIdleWriter, session.cwdMissing != true,
              !isAppInBackground, !isNetworkUnavailable, appStore.isConfigured, !appStore.requiresRePairing,
              webSocketStatus == .connected, connectionTermination == nil,
              let hostScope = connectedHostScope, hostScope == appStore.activeHostScope,
              connectedSessionID == session.id, !hasActiveWriterConflict(sessionID: session.id),
              !isLoading, !isRefreshingSelectedSession, !isUpdatingThreadGoal, selectedThreadGoal?.status != .active,
              !selectedSessionRequiresFreshPermissionTurn,
              pendingGuidanceBySessionID[session.id]?.isEmpty != false,
              pendingApprovalDecisionIDsBySessionID[session.id]?.isEmpty != false,
              pendingUserInputResponseIDsBySessionID[session.id]?.isEmpty != false,
              pendingUserInputRequestsBySessionID[session.id]?.isEmpty != false,
              !pendingSubagentDecisions.values.contains(session.id) else { return nil }
        let lease = HostSessionLease(hostScope: hostScope, sessionID: session.id)
        guard desktopQueues[lease]?.pendingID == nil else { return nil }
        return IdleWriterObservation(lease: lease, connectionGeneration: webSocketConnectionGeneration)
    }

    func observeIdleWriter(_ observation: IdleWriterObservation) async {
        // 短时间内继续对话不拆监听。退订后逐渐降低只读检查频率，切换设备、页面或后台即停止。
        var delay = 2
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard idleWriterObservation == observation else { return }
            do {
                switch try await checkIdleWriter(observation) {
                case .unsupported, .desktop: return
                case .busy: delay = 4
                case .observing: delay = min(delay + 2, 10)
                }
            } catch {
                delay = min(delay * 2, 30)
            }
        }
    }

    @discardableResult
    func checkIdleWriter(_ observation: IdleWriterObservation) async throws -> IdleWriterStep {
        let lease = observation.lease
        guard !Task.isCancelled, idleWriterObservation == observation,
              let client = try clientFactory().desktopQueue(for: lease.sessionID) else { return .unsupported }
        let result = try await client.idleWriterStep(sessionID: lease.sessionID)
        if result == .desktop, !Task.isCancelled, idleWriterObservation == observation {
            setActiveWriterConflict(true, sessionID: lease.sessionID)
            reconcileExternalLiveSyncForSelectedSession()
            refreshDesktopQueueHistory(for: lease)
        }
        return result
    }
}
