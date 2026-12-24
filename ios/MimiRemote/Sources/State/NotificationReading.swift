import Foundation

/// 与工作台的可写会话分开。每次定位重新授权，读到的预览永不合并进时间线。
struct NotificationReading {
    enum Phase { case syncing, positioning, retry, historyAvailable }

    let id = UUID()
    let delivery: LockScreenApprovalDelivery
    let scope: HostScope
    let threadID: String
    let turnID: String
    let authorizedAt: Date
    let fromCache: Bool
    var reply: NotificationResultPreview?
    var phase: Phase = .syncing
    var historyLoaded = false
    var isScrolling = false
    var scrollOffset: CGFloat = 0

    var isTarget: Bool { reply?.turnID == turnID }
    var positioningID: UUID? { phase == .positioning && !isScrolling ? id : nil }

    func matchesReply(_ message: ConversationMessage) -> Bool {
        message.role == .assistant && message.kind == .message && message.turnID == turnID &&
            message.turnLifecycle == .completed && message.sendStatus == .confirmed && !message.content.isEmpty &&
            (!isTarget || message.itemID == reply?.itemID)
    }

    func matchesHistory(_ messages: [ConversationMessage]) -> Bool {
        messages.contains(where: matchesReply)
    }
}

extension SessionStore {
    func beginNotificationReading(
        _ delivery: LockScreenApprovalDelivery, destination: PushActionRouteResponse, authorizedAt: Date
    ) {
        let scope = appStore.activeHostScope
        let notification = delivery.notification
        guard notification.event == .completed, notificationNavigation.isCurrent(delivery.navigationIntent),
              !isAppInBackground, !appStore.requiresRePairing, connectionTermination == nil, appStore.connectionTermination == nil,
              destination.matches(notification, requireAuthorization: true),
              let preview = destination.resultPreview, let cwd = destination.cwd, destination.scopeID?.isEmpty == false,
              let store = pushRegistrationStore, (try? store.ticketForRoute(notification, id: scope.profileID)) != nil,
              let key = store.resultKey(scope: scope, runtime: destination.runtime, threadID: destination.threadID, cwd: cwd)
        else { return }
        let reading = NotificationReading(
            delivery: delivery, scope: scope, threadID: destination.threadID, turnID: preview.turnID,
            authorizedAt: authorizedAt, fromCache: preview.text == nil, reply: preview.text == nil ? nil : preview
        )
        notificationNavigation.reading = reading
        if preview.text != nil {
            store.resultCache.save(preview, for: key)
            return
        }
        // 文件读取不挡住同一轮 thread/read。即使同一条通知重试，迟到的读取也不能复用旧授权。
        Task { @MainActor [weak self] in
            let cached = await store.resultCache.read(key)
            guard let self, self.notificationNavigation.reading?.id == reading.id else { return }
            guard let cached, self.appStore.activeHostScope == scope, !self.isAppInBackground,
                  (try? store.ticketForRoute(notification, id: scope.profileID)) != nil else {
                self.notificationNavigation.reading = nil
                return
            }
            self.notificationNavigation.reading?.reply = cached
        }
    }

    func finishNotificationReading(_ intent: UUID, outcome: SessionNotificationOpenOutcome) {
        guard let reading = notificationNavigation.reading, reading.delivery.navigationIntent == intent else { return }
        guard reading.reply != nil, reading.scope == appStore.activeHostScope, !isAppInBackground,
              !appStore.requiresRePairing, connectionTermination == nil else {
            notificationNavigation.reading = nil
            return
        }
        switch outcome {
        case .opened where reading.historyLoaded:
            if !reading.isTarget {
                notificationNavigation.reading = nil
            } else if reading.matchesHistory(conversationStore.messages(for: selectedSessionID)) {
                // 历史请求结束时，列表可能仍在测高或定位到末尾。让实际排好版的目标行接管。
                notificationNavigation.reading?.phase = .positioning
            } else {
                // 旧通知可能已在历史首屏之外。不能用另一轮替换眼前正在读的本轮回复。
                notificationNavigation.reading?.phase = .historyAvailable
            }
        case .opened, .unavailable:
            notificationNavigation.reading?.phase = .retry
        case .superseded, .requiresProfileSwitch:
            notificationNavigation.reading = nil
        }
    }
}
