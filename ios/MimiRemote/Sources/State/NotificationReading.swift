import Foundation

/// 与工作台的可写会话分开。每次定位重新授权，读到的预览永不合并进时间线。
struct NotificationReading {
    enum Phase { case syncing, retry, historyAvailable }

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

    var isTarget: Bool { reply?.turnID == turnID }

    func matchesHistory(_ messages: [ConversationMessage]) -> Bool {
        messages.contains { message in
            message.role == .assistant && message.kind == .message && message.turnID == turnID &&
                message.turnLifecycle == .completed && message.sendStatus == .confirmed && !message.content.isEmpty &&
                (!isTarget || message.itemID == reply?.itemID)
        }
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
            // 旧通知可能已在历史首屏之外。不能用另一轮替换眼前正在读的本轮回复。
            if reading.isTarget && !reading.matchesHistory(conversationStore.messages(for: selectedSessionID)) {
                notificationNavigation.reading?.phase = .historyAvailable
            } else {
                notificationNavigation.reading = nil
            }
        case .opened, .unavailable:
            notificationNavigation.reading?.phase = .retry
        case .superseded, .requiresProfileSwitch:
            notificationNavigation.reading = nil
        }
    }
}
