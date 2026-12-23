import Foundation

extension AppStore {
    func capabilityDecision(for capability: String) -> HostCapabilityDecision {
        let decision = activeHostState.capabilityNegotiation.decision(for: capability)
        CapabilityNegotiationLog.record(capability: capability, decision: decision)
        return decision
    }

    func refreshCapabilityNegotiationForCurrentHost(
        capability: String
    ) async -> HostCapabilityDecision {
        capabilityNegotiationGeneration &+= 1
        let refreshGeneration = capabilityNegotiationGeneration
        let capturedState = activeHostState
        let capturedEndpoint = AgentAPIClient.normalizedEndpoint(connectionEndpoint)
        let capturedToken = token
        let capturedFingerprint = connectionCredentialFingerprint(capturedToken)

        // 启动探测可能在补查期间先完成。同一主机的新协商结果也不能被旧请求覆盖。
        func isCurrent() -> Bool {
            refreshGeneration == capabilityNegotiationGeneration
                && capturedState == activeHostState
                && capturedEndpoint == AgentAPIClient.normalizedEndpoint(connectionEndpoint)
                && capturedFingerprint == connectionCredentialFingerprint(token)
        }

        do {
            let version: VersionResponse
            if hasExplicitRouteVersionProbe, let probe = versionProbeForCapabilities {
                version = try await probe(capturedEndpoint, capturedToken, 5)
            } else {
                version = try await AgentAPIClient(
                    endpoint: capturedEndpoint,
                    token: capturedToken,
                    session: capabilityRefreshURLSession
                ).version()
            }
            try version.requireCompatible()
            if let profile = activeConnectionProfile {
                try Self.validateInstallationIdentity(
                    actual: version.installationID,
                    expected: profile.installationID,
                    profileName: profile.displayName
                )
            }
            guard isCurrent() else {
                CapabilityNegotiationLog.record(capability: capability, decision: .negotiationFailed)
                return .negotiationFailed
            }
            // Mac 端切换 Agent 会重载 daemon；同 endpoint/token 的 Bundle 仍需重新读取渠道配置。
            _ = try? await activeRuntimeBundle?.refreshConfiguration()
            guard isCurrent() else {
                CapabilityNegotiationLog.record(capability: capability, decision: .negotiationFailed)
                return .negotiationFailed
            }
            needsCapabilityRefreshAfterDisconnect = false
            replaceCapabilityNegotiation(
                version.capabilityNegotiation,
                preserving: capturedState,
                syncRuntimes: false
            )
            await activeRuntimeBundle?.syncAllowsA2UIArtifact(allowsA2UIArtifact)
            return capabilityDecision(for: capability)
        } catch {
            // 网络、兼容窗口或安装身份校验失败时只撤销 capability 授权，
            // 不清理当前 Host 的凭据、草稿或基础会话连接。
            if isCurrent() {
                replaceCapabilityNegotiation(
                    .notNegotiated,
                    preserving: capturedState,
                    syncRuntimes: false
                )
                await activeRuntimeBundle?.syncAllowsA2UIArtifact(allowsA2UIArtifact)
            }
            CapabilityNegotiationLog.record(capability: capability, decision: .negotiationFailed)
            return .negotiationFailed
        }
    }

    /// 已有通过身份校验的 `/api/version` 响应（如 `HostStatusStore` 定期探活）时，
    /// 同步当前活跃主机的能力协商结果，使 `agentd` 升级重启后无需强杀 App 即可生效。
    func applyVerifiedHostCapabilities(
        _ version: VersionResponse,
        profileID: String,
        expectedInstallationID: String
    ) {
        guard profileID == activeConnectionProfileID,
              activeHostState.scope.profileID == profileID,
              Self.normalizedInstallationID(version.installationID) == expectedInstallationID,
              (try? version.requireCompatible()) != nil else {
            return
        }
        if let activeInstallID = Self.normalizedInstallationID(activeHostState.scope.installationID),
           !activeInstallID.hasPrefix("unbound:"),
           activeInstallID != expectedInstallationID {
            return
        }
        needsCapabilityRefreshAfterDisconnect = false
        let negotiation = version.capabilityNegotiation
        guard activeHostState.capabilityNegotiation != negotiation else {
            return
        }
        capabilityNegotiationGeneration &+= 1
        replaceCapabilityNegotiation(negotiation, preserving: activeHostState)
    }

    /// 重连或新建网关连接前，如曾发生断线或尚未协商，先补查一次 `/api/version` 并同步至全部 Runtime。
    func refreshCapabilitiesIfNeededBeforeConnect(timeout: TimeInterval = 2) async {
        guard shouldProbeCapabilitiesInBackground,
              needsCapabilityRefreshAfterDisconnect || !activeHostState.capabilityNegotiation.wasNegotiated else {
            return
        }
        await refreshCapabilitiesForCurrentHostIfReachable(timeout: timeout)
    }

    /// 轻量、并发合并的 `/api/version` 能力刷新：用于 WebSocket 重连、回前台与断线恢复。
    /// 瞬态网络错误不清空已有协商状态（保留重试标记）；仅兼容性或安装身份明确不匹配时撤销能力。
    func refreshCapabilitiesForCurrentHostIfReachable(timeout: TimeInterval = 2) async {
        guard isConfigured,
              connectionTermination == nil,
              !requiresRePairing,
              shouldProbeCapabilitiesInBackground,
              let probe = versionProbeForCapabilities else {
            return
        }
        if let existing = inFlightCapabilityRefreshTask {
            await existing.value
            return
        }

        let capturedState = activeHostState
        let capturedEndpoint = AgentAPIClient.normalizedEndpoint(connectionEndpoint)
        let capturedToken = token
        let capturedFingerprint = connectionCredentialFingerprint(capturedToken)
        capabilityNegotiationGeneration &+= 1
        let refreshGeneration = capabilityNegotiationGeneration

        func isCurrent() -> Bool {
            refreshGeneration == capabilityNegotiationGeneration
                && capturedState == activeHostState
                && capturedEndpoint == AgentAPIClient.normalizedEndpoint(connectionEndpoint)
                && capturedFingerprint == connectionCredentialFingerprint(token)
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let version = try await probe(capturedEndpoint, capturedToken, timeout)
                try version.requireCompatible()
                if let profile = self.activeConnectionProfile {
                    try Self.validateInstallationIdentity(
                        actual: version.installationID,
                        expected: profile.installationID,
                        profileName: profile.displayName
                    )
                }
                guard isCurrent() else { return }
                self.needsCapabilityRefreshAfterDisconnect = false
                let negotiation = version.capabilityNegotiation
                if self.activeHostState.capabilityNegotiation != negotiation {
                    self.replaceCapabilityNegotiation(
                        negotiation,
                        preserving: capturedState,
                        syncRuntimes: false
                    )
                }
                await self.activeRuntimeBundle?.syncAllowsA2UIArtifact(self.allowsA2UIArtifact)
            } catch {
                guard isCurrent() else { return }
                if !(Self.isRetryableTransportError(error) || error is CancellationError) {
                    self.replaceCapabilityNegotiation(
                        .notNegotiated,
                        preserving: capturedState,
                        syncRuntimes: false
                    )
                    await self.activeRuntimeBundle?.syncAllowsA2UIArtifact(self.allowsA2UIArtifact)
                }
            }
        }
        inFlightCapabilityRefreshTask = task
        await task.value
        if inFlightCapabilityRefreshTask == task {
            inFlightCapabilityRefreshTask = nil
        }
    }

    func capabilityLease(for capability: String) -> HostCapabilityLease? {
        guard capabilityDecision(for: capability) == .enabled else {
            return nil
        }
        return HostCapabilityLease(capability: capability, hostScope: activeHostState.scope)
    }

    func isCurrentCapabilityLease(_ lease: HostCapabilityLease) -> Bool {
        guard lease.hostScope == activeHostState.scope else {
            CapabilityNegotiationLog.record(capability: lease.capability, decision: .negotiationFailed)
            return false
        }
        return capabilityDecision(for: lease.capability) == .enabled
    }

    static func isRetryableTransportError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else {
            return false
        }
        switch urlError.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .networkConnectionLost, .notConnectedToInternet, .internationalRoamingOff,
             .callIsActive, .dataNotAllowed:
            return true
        default:
            return false
        }
    }

    static func isRetryableGatewayInitializationError(_ error: Error) -> Bool {
        if isCredentialInvalidatingError(error) {
            return false
        }
        if isRetryableTransportError(error) {
            return true
        }
        guard let connectionError = error as? CodexAppServerConnectionError else {
            return false
        }
        switch connectionError {
        case .disconnected, .notInitialized, .timeout, .transport, .outcomeUnknown, .decoding:
            return true
        case .duplicateRequestID, .appServer:
            return false
        }
    }
}
