import Combine
import Foundation

/// 某个回合的 A2UI 授权已被服务端或连接吊销的通知，供对话控制器立即取消在途请求并失效预览快照。
struct A2UIRevokedTurnEvent: Equatable {
    let id: UUID
    let sessionID: SessionID
    let turnID: TurnID
}

/// 服务端在当前连接上重新签发或首次签发 A2UI 授权的信号（不含任何密级 `artifactId`）。
/// 即使 `A2UIArtifactDescriptor` 元数据未变，递增 `version` 也能唤醒曾因旧授权过期而停在 `.unauthorized` 的卡片。
struct A2UIGrantRefreshEvent: Equatable {
    let version: UInt64
    let blockIDsByItemKey: [A2UIArtifactItemKey: Set<String>]
}

/// 绑定主机、会话、运行时、连接代次、凭据代次与 `a2ui_artifact_v1` 协商结果的隔离作用域。
struct A2UIConversationScope: Equatable {
    let selection: SessionSelectionLease
    let provider: ConversationTimelineProvider
    let socketGeneration: Int
    let credentialGeneration: UInt64
    let allowsA2UI: Bool
    let available: Bool

    var isEligible: Bool {
        guard available, allowsA2UI, selection.sessionID != nil else { return false }
        switch provider {
        case .codex, .claude, .agy:
            return true
        case .deepseek, .pi:
            return false
        }
    }
}

extension AppStore {
    var allowsA2UIArtifact: Bool {
        activeHostState.capabilityNegotiation.decision(for: CodexHTMLAccess.a2uiCapability) == .enabled
    }
}

extension SessionStore {
    private static let maxA2UIDescriptorItemsPerRuntime = 256
    private static let maxA2UIDescriptorsPerItem = 12

    var a2uiConversationScope: A2UIConversationScope {
        let session = selectedSession
        let provider = ConversationTimelineProvider(runtimeProvider: session?.runtimeProvider ?? session?.source)
        // 重连预检的历史页可能先重签卡片，随后事件订阅才推进连接代次。
        // 前台和网络恢复在挂接前同步消费暂停标记；未挂接的只读会话无需等待 connected。
        let reconnecting = session.map {
            let suspended = appLifecycleSuspendedSessionID == $0.id || networkSuspendedSessionID == $0.id
            if webSocketStatus == .disconnected { return suspended }
            return webSocketStatus == .connecting && webSocketReconnectAttemptBySessionID[$0.id] != nil
                && webSocketStatusLease == HostSessionLease(hostScope: appStore.activeHostScope, sessionID: $0.id)
        } ?? false
        return A2UIConversationScope(
            selection: currentSelectionLease(),
            provider: provider,
            socketGeneration: webSocketConnectionGeneration,
            credentialGeneration: appStore.credentialLifecycleGeneration,
            allowsA2UI: appStore.allowsA2UIArtifact,
            available: session != nil && !reconnecting && !isConnectionSwitchInProgress && connectionTermination == nil
                && appStore.connectionTermination == nil && !appStore.requiresRePairing
        )
    }

    func canDisplayA2UI(scope: A2UIConversationScope, sessionID: SessionID) -> Bool {
        scope == a2uiConversationScope
            && scope.isEligible
            && isSelectionLeaseCurrent(scope.selection)
            && isSessionActionHostCurrent(scope.selection.hostScope)
            && selectedSession?.id == sessionID
            && scope.selection.sessionID == sessionID
    }

    func a2uiDescriptors(
        forSessionID sessionID: SessionID,
        turnID: TurnID?,
        itemID: String?
    ) -> [A2UIArtifactDescriptor] {
        guard a2uiConversationScope.isEligible,
              let turnID, !turnID.isEmpty,
              let itemID, !itemID.isEmpty else {
            return []
        }
        let key = A2UIArtifactItemKey(sessionID: sessionID, turnID: turnID, itemID: itemID)
        return a2uiDescriptorsByItem[key] ?? []
    }

    func isA2UIDescriptorAuthorized(_ descriptor: A2UIArtifactDescriptor) -> Bool {
        guard appStore.allowsA2UIArtifact,
              let list = a2uiDescriptorsByItem[descriptor.itemKey] else {
            return false
        }
        return list.contains(descriptor)
    }

    func applyA2UIArtifactEvent(_ event: A2UIArtifactEvent) {
        switch event {
        case .granted(let runtimeProvider, let descriptors):
            guard appStore.allowsA2UIArtifact, !descriptors.isEmpty else { return }
            let provider = CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider)
            var order = a2uiDescriptorOrderByRuntime[provider] ?? []
            var updated = a2uiDescriptorsByItem

            for descriptor in descriptors {
                let key = descriptor.itemKey
                var existing = updated[key] ?? []
                existing.removeAll { $0.blockID == descriptor.blockID }
                existing.append(descriptor)
                existing.sort { lhs, rhs in
                    if lhs.anchor != rhs.anchor { return lhs.anchor < rhs.anchor }
                    return lhs.blockID < rhs.blockID
                }
                if existing.count > Self.maxA2UIDescriptorsPerItem {
                    existing = Array(existing.prefix(Self.maxA2UIDescriptorsPerItem))
                }
                updated[key] = existing

                order.removeAll { $0 == key }
                order.append(key)
                while order.count > Self.maxA2UIDescriptorItemsPerRuntime {
                    let evicted = order.removeFirst()
                    updated.removeValue(forKey: evicted)
                }
            }

            a2uiDescriptorOrderByRuntime[provider] = order
            if updated != a2uiDescriptorsByItem {
                a2uiDescriptorsByItem = updated
            }
            var blockIDsByItemKey: [A2UIArtifactItemKey: Set<String>] = [:]
            for descriptor in descriptors {
                blockIDsByItemKey[descriptor.itemKey, default: []].insert(descriptor.blockID)
            }
            // 描述符提交后逐条通知，同帧重签不会互相覆盖，新订阅也不会重放旧授权。
            a2uiGrantRefreshVersion &+= 1
            a2uiGrantRefreshes.send(A2UIGrantRefreshEvent(
                version: a2uiGrantRefreshVersion,
                blockIDsByItemKey: blockIDsByItemKey
            ))

        case .revokedTurn(let runtimeProvider, let sessionID, let turnID):
            let provider = CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider)
            let matchingKeys = a2uiDescriptorsByItem.keys.filter {
                $0.sessionID == sessionID && $0.turnID == turnID
            }
            if !matchingKeys.isEmpty {
                var updated = a2uiDescriptorsByItem
                for key in matchingKeys {
                    updated.removeValue(forKey: key)
                }
                a2uiDescriptorsByItem = updated
            }
            if var order = a2uiDescriptorOrderByRuntime[provider] {
                order.removeAll { $0.sessionID == sessionID && $0.turnID == turnID }
                a2uiDescriptorOrderByRuntime[provider] = order
            }
            a2uiRevocationVersion &+= 1
            lastRevokedA2UITurn = A2UIRevokedTurnEvent(id: UUID(), sessionID: sessionID, turnID: turnID)

        case .cleared(let runtimeProvider):
            let provider = CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider)
            if let keys = a2uiDescriptorOrderByRuntime.removeValue(forKey: provider), !keys.isEmpty {
                invalidateA2UIHistoryReuse(for: Set(keys.map(\.sessionID)), cancelInFlight: false)
                var updated = a2uiDescriptorsByItem
                for key in keys {
                    updated.removeValue(forKey: key)
                }
                a2uiDescriptorsByItem = updated
            }
            // 无论本机是否还缓存该 runtime 的描述符，连接清空都必须递增吊销版本，
            // 通知控制器立即取消在途读取并驱逐失效卡片。
            a2uiRevocationVersion &+= 1

        case .clearedAll:
            clearAllA2UIArtifacts()
        }
    }

    /// 正文仍可展示，但只有在新连接上重新读取 Turn 和 Item 才能重签卡片。
    /// 同时失效已应用的签名和首屏短缓存，不影响未收到过卡片的会话或已加载的翻页内容。
    /// 单连接 `.cleared` 仅摘除复用入口并标记在途任务不写回签名，不取消正在切新连接重试的恢复请求。
    private func invalidateA2UIHistoryReuse(for sessionIDs: Set<SessionID>, cancelInFlight: Bool) {
        let profileID = appStore.activeHostScope.profileID
        func affected(_ key: HistoryFirstPageRequestKey) -> Bool {
            key.profileID == profileID && key.loadMode == .full && sessionIDs.contains(key.sessionID)
        }
        for sessionID in sessionIDs {
            historyLoadedSignatureBySessionID.removeValue(forKey: sessionID)
            if var job = historyLoadJobsBySessionID[sessionID], job.loadMode == .full {
                if cancelInFlight {
                    cancelHistoryLoadJob(job, sessionID: sessionID)
                } else {
                    job.invalidatedA2UIReuse = true
                    historyLoadJobsBySessionID[sessionID] = job
                }
            }
            pauseHistoryItemEnrichment(sessionID: sessionID)
        }
        for key in historyFirstPageInFlightByKey.keys.filter(affected) {
            let inFlight = historyFirstPageInFlightByKey.removeValue(forKey: key)
            if cancelInFlight {
                inFlight?.task.cancel()
            }
        }
        historyFirstPageCacheByKey = historyFirstPageCacheByKey.filter { !affected($0.key) }
    }

    func clearAllA2UIArtifacts() {
        let hadEntries = !a2uiDescriptorsByItem.isEmpty || !a2uiDescriptorOrderByRuntime.isEmpty
        if !a2uiDescriptorsByItem.isEmpty {
            invalidateA2UIHistoryReuse(for: Set(a2uiDescriptorsByItem.keys.map(\.sessionID)), cancelInFlight: true)
        }
        a2uiDescriptorsByItem = [:]
        a2uiDescriptorOrderByRuntime = [:]
        lastRevokedA2UITurn = nil
        if hadEntries {
            a2uiRevocationVersion &+= 1
        }
    }

    /// 重连或回前台前刷新当前主机的 `/api/version` 能力协商（避免停留在 `agentd` 重启前的旧缓存）。
    func refreshHostCapabilitiesIfApplicable() async {
        guard !usesInjectedSessionClients || appStore.hasExplicitRouteVersionProbe else {
            return
        }
        await appStore.refreshCapabilitiesForCurrentHostIfReachable()
    }

    /// 已有已协商能力且未发生断线失效时，将 `/api/version` 刷新放到后台并行执行，
    /// 不阻塞回前台后的当前会话首屏恢复；尚未协商或断线后脏标记仍先串行核实。
    func beginForegroundCapabilityRefreshIfNeeded() async -> Task<Void, Never>? {
        if appStore.activeHostState.capabilityNegotiation.wasNegotiated,
           !appStore.needsCapabilityRefreshAfterDisconnect {
            return Task { [weak self] in
                await self?.refreshHostCapabilitiesIfApplicable()
            }
        }
        await refreshHostCapabilitiesIfApplicable()
        return nil
    }

    /// 严格经由当前已协商连接的 `POST /api/artifacts/read` 读取 A2UI 工件，
    /// 绝不回退 `/api/files/read`，并在读取前后双重校验主机、会话、连接与吊销边界。
    func readA2UIArtifact(
        _ descriptor: A2UIArtifactDescriptor,
        scope: A2UIConversationScope,
        knownContentVersion: String?,
        allowHistoryRefresh: Bool
    ) async throws -> A2UIArtifactFetchResult {
        guard canDisplayA2UI(scope: scope, sessionID: descriptor.sessionID),
              isA2UIDescriptorAuthorized(descriptor) else {
            throw A2UIArtifactFetchFailure.unavailable
        }
        let result = try await clientFactory().readA2UIArtifact(
            sessionID: descriptor.sessionID,
            item: descriptor.item,
            blockID: descriptor.blockID,
            knownContentVersion: knownContentVersion,
            allowHistoryRefresh: allowHistoryRefresh
        )
        guard canDisplayA2UI(scope: scope, sessionID: descriptor.sessionID),
              isA2UIDescriptorAuthorized(descriptor) else {
            throw CancellationError()
        }
        return result
    }
}
