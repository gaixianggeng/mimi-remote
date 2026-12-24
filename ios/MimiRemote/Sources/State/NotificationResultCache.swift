import Foundation

/// 主 App 私有缓存。文件名不含原始路径或会话 ID，通知扩展只接触原来的标题缓存。
struct NotificationResultCache: Sendable {
    struct Key: Equatable, Sendable {
        let filename: String

        init?(scope: HostScope, runtime: String, threadID: String, cwd: String) {
            guard !scope.profileID.isEmpty, !scope.installationID.isEmpty, !threadID.isEmpty, !cwd.isEmpty,
                  runtime == "codex" || runtime == "claude" else { return nil }
            let parts = [scope.installationID, runtime, threadID, cwd].map { "\($0.utf8.count):\($0)" }.joined()
            filename = connectionCredentialFingerprint(scope.profileID) + "." + connectionCredentialFingerprint(parts)
        }
    }

    // 从 MainActor 同步入队，关闭通知或忘记主机时，清理一定排在先前的写入之后。
    private static let queue = DispatchQueue(label: "mimi.notification-results", qos: .utility)
    private static let lifetime: TimeInterval = 24 * 60 * 60
    private let directory: URL

    init(directory: URL = URL.cachesDirectory.appending(path: "NotificationResults", directoryHint: .isDirectory)) {
        self.directory = directory
        Self.queue.async { [self] in prune() }
    }

    func save(_ reply: NotificationResultPreview, for key: Key) {
        guard reply.isValid, reply.text != nil else { return }
        Self.queue.async {
            do {
                var folder = directory
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var attributes = URLResourceValues()
                attributes.isExcludedFromBackup = true
                try folder.setResourceValues(attributes)
                let data = try JSONEncoder().encode(reply)
                try data.write(to: folder.appending(path: key.filename), options: [.atomic, .completeFileProtection])
                prune()
            } catch {
                // 锁定或空间不足时不降级到较弱保护，也不影响正常会话。
                return
            }
        }
    }

    func read(_ key: Key) async -> NotificationResultPreview? {
        await withCheckedContinuation { continuation in
            Self.queue.async {
                let url = directory.appending(path: key.filename)
                guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                      let date = values.contentModificationDate, (0..<Self.lifetime).contains(-date.timeIntervalSinceNow),
                      let size = values.fileSize, size <= 256 * 1024,
                      let data = try? Data(contentsOf: url),
                      let reply = try? JSONDecoder().decode(NotificationResultPreview.self, from: data),
                      reply.isValid, reply.text != nil else { return continuation.resume(returning: nil) }
                continuation.resume(returning: reply)
            }
        }
    }

    func remove(profileID: String) {
        Self.queue.async { prune(removing: connectionCredentialFingerprint(profileID) + ".") }
    }

    func clear() {
        Self.queue.async { try? FileManager.default.removeItem(at: directory) }
    }

    private func prune(removing prefix: String? = nil) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        let recent = files.map { url in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (index, file) in recent.enumerated() {
            if index >= 32 || -file.1.timeIntervalSinceNow >= Self.lifetime || prefix.map(file.0.lastPathComponent.hasPrefix) == true {
                try? FileManager.default.removeItem(at: file.0)
            }
        }
    }
}

extension SessionStore {
    /// 仅权威历史首屏和已归并的终态可填充缓存；草稿、流式片段、工具、审批和失败详情不写入。
    func saveNotificationReply(sessionID: SessionID, completedTurn: TurnID? = nil) {
        guard !isAppInBackground, !appStore.requiresRePairing, let store = pushRegistrationStore,
              let session = sessionsByID[sessionID], !session.isLocalDraft, session.cwdMissing != true,
              let runtime = session.runtimeProvider,
              let key = store.resultKey(scope: appStore.activeHostScope, runtime: runtime, threadID: sessionID, cwd: session.dir),
              let message = conversationStore.messages(for: sessionID).last(where: {
                  $0.role == .assistant && $0.kind == .message && $0.turnLifecycle == .completed
              }), let turn = message.turnID, completedTurn == nil || completedTurn == turn,
              message.itemID != nil, message.sendStatus == .confirmed, message.activityPayload == nil else { return }
        store.resultCache.save(NotificationResultPreview(turnID: turn, itemID: message.itemID, text: message.content), for: key)
    }
}
