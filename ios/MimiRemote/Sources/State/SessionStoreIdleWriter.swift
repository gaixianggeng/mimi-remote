import Foundation

struct IdleWriterObservation: Equatable {
    let lease: HostSessionLease
    let connectionGeneration: Int
}

extension SessionStore {
    var idleWriterObservation: IdleWriterObservation? {
        guard let session = selectedSession, supportsCodexThreadManagement(session),
              session.allowsDirectInput, !session.isSubagentThread,
              !isAppInBackground, !isNetworkUnavailable, appStore.isConfigured, !appStore.requiresRePairing,
              webSocketStatus == .connected, connectionTermination == nil,
              let hostScope = connectedHostScope, hostScope == appStore.activeHostScope,
              connectedSessionID == session.id, !hasActiveWriterConflict(sessionID: session.id),
              !isLoading, !isRefreshingSelectedSession else { return nil }
        // 列表先报告 running / waiting 时保持同一观察任务。只有已让权的 runtime 会继续读取，
        // 正常运行中的线程不能退订，也不需要再次 resume。
        guard session.isRunning || mayYieldIdleWriter(session) else { return nil }
        let lease = HostSessionLease(hostScope: hostScope, sessionID: session.id)
        guard desktopQueues[lease]?.pendingID == nil else { return nil }
        return IdleWriterObservation(lease: lease, connectionGeneration: webSocketConnectionGeneration)
    }

    private func mayYieldIdleWriter(_ session: AgentSession) -> Bool {
        guard session.canYieldIdleWriter, !isUpdatingThreadGoal, selectedThreadGoal?.status != .active,
              !selectedSessionRequiresFreshPermissionTurn,
              pendingGuidanceBySessionID[session.id]?.isEmpty != false,
              pendingApprovalDecisionIDsBySessionID[session.id]?.isEmpty != false,
              pendingUserInputResponseIDsBySessionID[session.id]?.isEmpty != false,
              pendingUserInputRequestsBySessionID[session.id]?.isEmpty != false,
              !pendingSubagentDecisions.values.contains(session.id) else { return false }
        return true
    }

    private func hasActiveIdleComposerActivity(for sessionID: SessionID) -> Bool {
        let scope = ComposerDraftScopeKey.session(sessionID)
        return !composerDraft(for: scope).isEmpty || fileUploadStore.hasBlockingJob(for: scope)
            || photoPreparations.isPreparing(scope)
    }

    func observeIdleWriter(_ observation: IdleWriterObservation) async {
        // 首次等待留出正常多轮追问的阅读与输入窗口，避免高频冷卸载和断开有状态 MCP；
        // 退订后再以温和节奏观察，发现共享后台活跃或桌面接管时及时收敛。
        var delay = 2
        var hasYielded = false
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard idleWriterObservation == observation else { return }
            do {
                switch try await checkIdleWriter(observation) {
                case .unsupported, .desktop:
                    return
                case .rebound:
                    hasYielded = false
                    delay = 2
                case .busy:
                    delay = hasYielded ? 4 : 6
                case .observing, .historyAdvanced:
                    delay = hasYielded ? min(delay + 2, 10) : 4
                    hasYielded = true
                }
            } catch {
                delay = min(delay * 2, 30)
            }
        }
    }

    @discardableResult
    func checkIdleWriter(_ observation: IdleWriterObservation) async throws -> IdleWriterStep {
        let lease = observation.lease
        guard !Task.isCancelled, idleWriterObservation == observation else { return .unsupported }
        guard let client = try clientFactory().desktopQueue(for: lease.sessionID) else { return .unsupported }
        let hasPersistedHistory = conversationStore.messages(for: lease.sessionID)
            .contains { $0.sendStatus == .confirmed }
        let result = try await client.idleWriterStep(
            sessionID: lease.sessionID,
            hasPersistedHistory: hasPersistedHistory,
            mayRelease: { [weak self] in
                guard let self, self.idleWriterObservation == observation,
                      let session = self.selectedSession, self.mayYieldIdleWriter(session) else { return false }
                return !self.hasActiveIdleComposerActivity(for: lease.sessionID)
            }
        )
        switch result {
        case .desktop:
            guard !Task.isCancelled, idleWriterObservation == observation else { return result }
            setActiveWriterConflict(true, sessionID: lease.sessionID)
            reconcileExternalLiveSyncForSelectedSession()
            refreshDesktopQueueHistory(for: lease)
        case .rebound, .historyAdvanced:
            // resume 可能已发出 running 事件并取消了页面的 idle 任务，此时仍需补齐历史。
            scheduleIdleHistoryAlignment(observation)
        case .unsupported, .busy, .observing:
            break
        }
        return result
    }
}
