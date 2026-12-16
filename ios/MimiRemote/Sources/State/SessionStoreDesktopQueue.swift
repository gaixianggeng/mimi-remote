import Foundation

struct DesktopQueueState: Equatable {
    var available = false
    var text = ""
    var pendingID: ClientMessageID?
    var delivery: DesktopQueueDelivery?
    var isSending: Bool { pendingID != nil && delivery == nil }
    var canSend: Bool {
        available && pendingID == nil && delivery != .unsupported
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension SessionStore {
    var desktopQueueLease: HostSessionLease? {
        guard selectedSessionShowsWriterConflictCard,
              let session = selectedSession,
              supportsCodexThreadManagement(session), !session.isSubagentThread,
              let lease = selectedWriterConflictLease,
              isSessionActionHostCurrent(lease.hostScope),
              isEligibleForExternalLiveSync(session: session, hostScope: lease.hostScope),
              !isDuplicatingSelectedWriterConflictSession, !isRetryingSelectedWriterConflict else { return nil }
        return lease
    }

    func prepareDesktopQueue(for lease: HostSessionLease) async {
        guard desktopQueueLease == lease, desktopQueues[lease]?.available != true else { return }
        do {
            guard let client = try clientFactory().desktopQueue(for: lease.sessionID) else { return }
            try await client.probeDesktopQueue(sessionID: lease.sessionID)
            guard desktopQueueLease == lease else { return }
            desktopQueues[lease, default: DesktopQueueState()].available = true
        } catch {
            // 旧版 Codex 或未放行队列的主机继续使用原冲突卡。
        }
    }

    func updateDesktopText(_ text: String, for lease: HostSessionLease) {
        guard desktopQueueLease == lease, var state = desktopQueues[lease], state.pendingID == nil else { return }
        state.text = text
        if state.delivery != .unsupported { state.delivery = nil }
        desktopQueues[lease] = state
    }

    func sendDesktopText(for lease: HostSessionLease) async {
        guard desktopQueueLease == lease, var state = desktopQueues[lease], state.canSend else { return }
        let id = UUID().uuidString
        state.pendingID = id
        state.delivery = nil
        desktopQueues[lease] = state
        let result: DesktopQueueDelivery
        do {
            let client = try clientFactory().desktopQueue(for: lease.sessionID)
            result = await client?.enqueueDesktopText(sessionID: lease.sessionID, text: state.text, id: id) ?? .rejected
        } catch {
            result = .rejected
        }
        guard isSessionActionHostCurrent(lease.hostScope), desktopQueues[lease]?.pendingID == id else { return }
        state.delivery = result
        if result == .rejected || result == .unsupported {
            state.pendingID = nil
        }
        desktopQueues[lease] = state
        if !hasActiveWriterConflict(sessionID: lease.sessionID) {
            releaseDesktopQueue(for: lease)
        } else {
            reconcileDesktopQueueHistory(for: lease)
        }
    }

    func reconcileDesktopQueueHistory(for lease: HostSessionLease) {
        guard let id = desktopQueues[lease]?.pendingID,
              appStore.activeHostScope == lease.hostScope,
              conversationStore.messages(for: lease.sessionID).contains(where: {
                  $0.role == .user && $0.clientMessageID == id
              }) else { return }
        desktopQueues[lease] = DesktopQueueState(available: true)
    }

    // 仅观察选中的前台会话。桌面空闲时也可能要等下一轮队列扫描，期间不一定有状态推送。
    func watchDesktopQueue(for lease: HostSessionLease, id: ClientMessageID) async {
        for seconds in [1, 4, 6, 10, 20, 40] {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard await checkDesktopQueue(for: lease, id: id) else { return }
        }
    }

    @discardableResult
    func checkDesktopQueue(for lease: HostSessionLease, id: ClientMessageID) async -> Bool {
        guard desktopQueueLease == lease, desktopQueues[lease]?.pendingID == id,
              desktopQueues[lease]?.isSending == false else { return false }
        reconcileDesktopQueueHistory(for: lease)
        guard desktopQueues[lease]?.pendingID == id else { return false }
        let result = try? await clientFactory().desktopQueue(for: lease.sessionID)?
            .desktopDelivery(sessionID: lease.sessionID, id: id)
        guard desktopQueueLease == lease, desktopQueues[lease]?.pendingID == id else { return false }
        if result == .started {
            // 服务端已在历史中确认相同 client id。即使本页没加载到该消息，也可以继续输入。
            desktopQueues[lease] = DesktopQueueState(available: true)
            refreshDesktopQueueHistory(for: lease)
            return false
        }
        if result == .queued {
            desktopQueues[lease]?.delivery = .queued
        } else {
            refreshDesktopQueueHistory(for: lease)
        }
        return true
    }

    func dismissUnconfirmedDesktopText(for lease: HostSessionLease, id: ClientMessageID) {
        guard desktopQueueLease == lease, desktopQueues[lease]?.pendingID == id,
              desktopQueues[lease]?.delivery == .unconfirmed else { return }
        desktopQueues[lease] = DesktopQueueState(available: true)
    }

    func releaseDesktopQueue(for lease: HostSessionLease) {
        guard let state = desktopQueues[lease], !state.isSending else { return }
        desktopQueues.removeValue(forKey: lease)
        // 只带回明确未发出的文字，原草稿的附件和正文仍保留。
        if state.pendingID == nil && !state.text.isEmpty && appStore.activeHostScope == lease.hostScope {
            appendComposerDraftText(state.text, to: .session(lease.sessionID))
        }
    }
}
