import Foundation

extension SessionStore {
    func applyComposerPermissionMode(
        _ mode: ComposerPermissionMode, to composer: inout ComposerState, for scope: ComposerDraftScopeKey
    ) {
        composer.applyPermissionMode(mode, sessionIsRunning: selectedSessionRequiresFreshPermissionTurn)
        saveComposerPermissionSelection(composer.permissionSelectionSnapshot(), for: scope)
        updateSelectedThreadPermissionsForNextTurn(composer.turnOptions)
    }

    func saveComposerPermissionSelection(
        _ snapshot: ComposerPermissionSelectionSnapshot,
        for scope: ComposerDraftScopeKey
    ) {
        composerPermissionSelectionCache.save(snapshot, for: scope)
        guard case .session(let sessionID) = scope, !sessionID.hasPrefix("local:") else { return }
        sessionControlStateStore.savePermissionSelection(
            snapshot, sessionID: sessionID, profileID: appStore.notificationRoutingProfileID
        )
    }

    func composerPermissionSelection(
        for scope: ComposerDraftScopeKey
    ) -> ComposerPermissionSelectionSnapshot? {
        composerPermissionSelectionCache.snapshot(for: scope)
    }

    func removeComposerPermissionSelection(for scope: ComposerDraftScopeKey) {
        composerPermissionSelectionCache.remove(scope: scope)
    }

    private func sanitizedPermissionSelection(
        _ snapshot: ComposerPermissionSelectionSnapshot,
        for runtimeProvider: String?
    ) -> ComposerPermissionSelectionSnapshot {
        guard snapshot.preservesThreadSettings,
              !supportsPreserveThreadPermissions(runtimeProvider: runtimeProvider) else {
            return snapshot
        }
        // 不支持 mimiPreserveThreadPermissions 的通道（或旧版 agentd）不能携带继承标记；
        // 即便旧缓存里遗留了继承标记，也在还原时回退为显式请求审批。
        var options = CodexAppServerTurnOptions.default
        ComposerPermissionMode.requestApproval.apply(to: &options)
        return ComposerPermissionSelectionSnapshot(
            options: options,
            requiresNewTurn: snapshot.requiresNewTurn
        )
    }

    func restoredComposerPermissionSelection(
        for scope: ComposerDraftScopeKey,
        runtimeProvider: String?,
        defaultMode: ComposerPermissionMode
    ) -> ComposerPermissionSelectionSnapshot {
        if let snapshot = composerPermissionSelection(for: scope) {
            return sanitizedPermissionSelection(snapshot, for: runtimeProvider)
        }
        var options = CodexAppServerTurnOptions.default
        if case .session(let sessionID) = scope, !sessionID.hasPrefix("local:") {
            // 待发送边界保存了 requiresNewTurn，优先于持久化的稳定权限选择。
            if let boundary = latestPendingPermissionTurnBoundary(for: sessionID) {
                return sanitizedPermissionSelection(boundary.permissionSelection, for: runtimeProvider)
            }
            if let snapshot = sessionControlStateStore.permissionSelection(
                sessionID: sessionID, profileID: appStore.notificationRoutingProfileID
            ) {
                return sanitizedPermissionSelection(snapshot, for: runtimeProvider)
            }
            if !supportsPreserveThreadPermissions(runtimeProvider: runtimeProvider) {
                // 不支持沿用原会话权限的通道（或旧版 agentd）：
                // 无法还原的历史选择从请求审批开始，不能套用其他会话的完全访问偏好。
                ComposerPermissionMode.requestApproval.apply(to: &options)
            } else {
                options.preservesThreadPermissionSettings = true
            }
        } else {
            defaultMode.apply(to: &options)
        }
        return ComposerPermissionSelectionSnapshot(options: options)
    }
}

extension SessionControlStateStore {
    private typealias PermissionStorage = ProfileScopedStorage<[SessionID: ComposerPermissionSelectionSnapshot]>
    private var permissionKey: String { key + ".permissions" }

    func permissionSelection(sessionID: SessionID, profileID: String) -> ComposerPermissionSelectionSnapshot? {
        guard let profileKey = ProfileScopedPersistence.normalizedProfileID(profileID) else { return nil }
        return permissionStorage().byProfileID[profileKey]?[sessionID]
    }

    func savePermissionSelection(
        _ snapshot: ComposerPermissionSelectionSnapshot,
        sessionID: SessionID,
        profileID: String
    ) {
        guard let profileKey = ProfileScopedPersistence.normalizedProfileID(profileID) else { return }
        var storage = permissionStorage()
        var stableSelection = snapshot
        // 新轮次边界由队列单独持久化；完成的边界不能在下次启动时被重新激活。
        stableSelection.requiresNewTurn = false
        storage.byProfileID[profileKey, default: [:]][sessionID] = stableSelection
        persistPermissions(storage)
    }

    func removePermissionSelections(profileID: String) {
        guard let profileKey = ProfileScopedPersistence.normalizedProfileID(profileID) else { return }
        var storage = permissionStorage()
        guard storage.byProfileID.removeValue(forKey: profileKey) != nil else { return }
        persistPermissions(storage)
    }

    private func permissionStorage() -> PermissionStorage {
        guard let data = defaults.data(forKey: permissionKey),
              let storage = try? JSONDecoder().decode(PermissionStorage.self, from: data)
        else { return PermissionStorage() }
        return storage
    }

    private func persistPermissions(_ storage: PermissionStorage) {
        guard let data = try? JSONEncoder().encode(storage) else { return }
        defaults.set(data, forKey: permissionKey)
    }
}
