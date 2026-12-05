import Foundation

extension AppStore {
    var hasVerifiedActiveTailcatRoute: Bool {
        guard connectionStatus.isConnected, isTailcatExperimentModeEnabled, activeConnectionRoute == .tailcat,
              let endpoint = tailcatExperimentEndpoint, activeRouteEndpoint == endpoint,
              let verifiedTailcatRoute else { return false }
        return verifiedTailcatRoute.generation == connectionGeneration
            && verifiedTailcatRoute.credential == authenticatedCredentialFingerprint
    }

    func rememberVerifiedTailcatRoute() {
        guard activeConnectionRoute == .tailcat, let credential = authenticatedCredentialFingerprint else { return }
        // 进后台会清空内存凭据。回前台比对恢复后的凭据，同时拒绝已切换的主机或路由。
        verifiedTailcatRoute = (connectionGeneration, credential)
    }

    static func defaultConnectionRouteProbe(
        endpoint: String,
        token: String,
        timeout: TimeInterval,
        session: URLSession = .shared,
        transportFactory: @escaping () -> CodexAppServerTransport = { URLSessionCodexAppServerTransport() }
    ) async throws {
        let config = try await AgentAPIClient(endpoint: endpoint, token: token, session: session)
            .appServerConfig(timeout: timeout)
        try await validateAvailableGateway(
            endpoint: endpoint,
            token: token,
            timeout: timeout,
            config: config,
            transportFactory: transportFactory
        )
    }

    static func validateAvailableGateway(
        endpoint: String,
        token: String,
        timeout: TimeInterval,
        config: CodexAppServerConfigResponse,
        transportFactory: @escaping () -> CodexAppServerTransport,
        harnessFactory: HarnessSessionClientFactory = HarnessSessionAPIClient.liveFactory
    ) async throws {
        guard let runtimeProvider = AppServerRuntimeBundle.preferredAvailableRuntimeProvider(in: config) else {
            throw CodexAppServerSessionRuntimeError.gatewayUnavailable
        }
        if runtimeProvider == AppServerRuntimeBundle.nativeRuntimeProvider {
            // Harness-only 宿主没有 app-server WebSocket。连接探测必须走原生 RPC；
            // 如果 Harness 离线就如实失败，绝不能再把同一操作改投旧 DeepSeek 路径。
            guard try AppServerRuntimeBundle.nativeHarnessIsConfigured(in: config),
                  let harness = harnessFactory(endpoint, token),
                  try await harness.channelAvailable() else {
                throw CodexAppServerSessionRuntimeError.gatewayUnavailable
            }
            return
        }
        let runtime = CodexAppServerSessionRuntime(
            endpoint: endpoint,
            token: token,
            runtimeProvider: runtimeProvider,
            transportFactory: transportFactory,
            requestTimeout: timeout,
            configProvider: { config }
        )
        // 连通性检查只建立无名短连接，不登记 thread，也不复用正式 RuntimeBundle。
        try await runtime.validateDirectGateway()
    }

    static func defaultLocalAgentProbe(endpoint: String, timeout: TimeInterval) async throws {
        _ = try await AgentAPIClient(endpoint: endpoint, token: "").health(timeout: timeout)
    }

    static func defaultLocalAgentPairingClaim(endpoint: String, timeout: TimeInterval) async throws -> String {
        let response = try await AgentAPIClient(endpoint: endpoint, token: "").claimLocalPairing(timeout: timeout)
        let claimedToken = response.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !claimedToken.isEmpty else {
            throw PairingLinkError.missingToken
        }
        return claimedToken
    }

    /// 放弃失去归属的探测。新线路不能继承旧连接的成功或错误，新的状态写入同样不能被清空。
    func acceptsPreflightResult(_ scope: ConnectionProbeScope, snapshot: ConnectionProbeSnapshot) -> Bool {
        if scope.canVerify(self), activeRouteEndpoint == snapshot.activeRouteEndpoint { return true }
        if case .testing = connectionStatus, connectionStatusRevision == snapshot.revision &+ 1,
           connectionTermination == nil {
            connectionStatus = .idle
            lastError = nil
        }
        return false
    }

    static func isTransientGatewayProbeFailure(_ error: Error) -> Bool {
        if case let AgentAPIError.server(status, _) = error {
            return [502, 503, 504].contains(status)
        }
        // 已发出的 initialize 超时会携带 outcomeUnknown。只有这条无名探测握手可以重新建立。
        if case let CodexAppServerConnectionError.outcomeUnknown(method, _, cause) = error {
            return method == "initialize" && cause == L10n.text("ui.request_timed_out_after_sending")
        }
        return ConnectionFailureGuidance.isReachabilityFailure(error)
    }

    func verifyPreflightCandidate(
        endpoint: String, route: ActiveConnectionRoute, token: String,
        timeout: TimeInterval, retryTransient: Bool, scope: ConnectionProbeScope, snapshot: ConnectionProbeSnapshot
    ) async throws {
        let profile = activeConnectionProfile
        let identityProbe = route != .local && Self.normalizedInstallationID(profile?.installationID) != nil
            ? routeVersionProbe : nil
        try await StartupConnectionRecovery.attempt(retryWhen: { error in
            guard retryTransient, scope.canVerify(self),
                  connectionStatusRevision == snapshot.revision &+ 1,
                  (error as? URLError)?.code != .notConnectedToInternet else { return false }
            return Self.isTransientGatewayProbeFailure(error)
        }) {
            guard scope.canVerify(self) else { throw CancellationError() }
            // 网关和安装身份各自从同一候选读取。网关错误仍优先，二者都通过后才更新档案。
            async let candidateVersion = identityProbe?(endpoint, token, routeProbeTimeout)
            try await routeProbe(endpoint, token, timeout)
            let version = try await candidateVersion
            try Task.checkCancellation()
            guard scope.canVerify(self) else { throw CancellationError() }
            if let version, let profile {
                try validateConnectionCandidateIdentityAndRefreshHostMetadata(version: version, profile: profile)
            }
        }
    }

    /// 候选耗尽时保留确定的身份或鉴权错误，后续地址超时不能覆盖它。
    static func preflightError(previous: Error?, latest: Error) -> Error {
        if let previous, !isTransientGatewayProbeFailure(previous), isTransientGatewayProbeFailure(latest) {
            return previous
        }
        return latest
    }

    func preflightCandidateError(previous: Error?, latest: Error, isCurrentEndpoint: Bool) -> Error? {
        // 已选线路有自己的探测结果。备用地址只有通过网关和身份校验才能取代它。
        let hasSelectedConfiguredRoute = activeConnectionRoute == .configured && activeRouteEndpoint != nil
        if !isCurrentEndpoint, hasSelectedConfiguredRoute || isCredentialInvalidatingError(latest) {
            return previous
        }
        return Self.preflightError(previous: previous, latest: latest)
    }

    /// 优先核对正在展示的端点。返回实测端点和状态版本，供线路行核对归属。
    func reconcileDeviceGateway(
        scope: ConnectionProbeScope, sessionStore: SessionStore?, probeStartedAt: ContinuousClock.Instant,
        needsVerification: Bool, currentCredentialRejection: Error?
    ) async -> (endpoint: String, revision: UInt64)? {
        let currentEndpoint = connectionEndpoint
        guard isConfigured, connectionStatus != .testing, needsVerification || !connectionStatus.isConnected else {
            return (currentEndpoint, connectionStatusRevision)
        }
        let snapshot = captureConnectionProbeSnapshot()
        let current = (endpoint: currentEndpoint, route: activeConnectionRoute)
        var finalError: Error?
        var currentRouteRejected = currentCredentialRejection != nil
        func ownsProbe() -> Bool {
            !Task.isCancelled && scope.canVerify(self) && activeRouteEndpoint == snapshot.activeRouteEndpoint
                && (connectionStatusRevision == snapshot.revision || (connectionStatus.isConnected && currentRouteRejected))
        }

        var candidates = [current]
        if !isTailcatExperimentModeEnabled {
            let savedEndpoints = activeConnectionProfile?.connectionCandidates ?? [endpoint]
            let normalizedCurrent = AgentAPIClient.normalizedEndpoint(currentEndpoint)
            for saved in savedEndpoints where AgentAPIClient.normalizedEndpoint(saved) != normalizedCurrent {
                candidates.append((saved, HostConnectionEndpointPolicy.isLoopbackEndpoint(saved) ? .local : .configured))
            }
        }
        for candidate in candidates {
            var verified: (endpoint: String, route: ActiveConnectionRoute)?
            do {
                try await verifyPreflightCandidate(
                    endpoint: candidate.endpoint, route: candidate.route, token: token,
                    timeout: routeProbeTimeout, retryTransient: false, scope: scope, snapshot: snapshot
                )
                verified = candidate
            } catch {
                guard currentEndpoint == connectionEndpoint, !Self.isConnectionProbeCancellation(error) else { return nil }
                var candidateError = error
                let isCurrent = candidate.endpoint == currentEndpoint
                if isCurrent {
                    candidateError = Self.preflightError(previous: currentCredentialRejection, latest: error)
                    currentRouteRejected = currentRouteRejected || acceptsCredentialInvalidation(error)
                        || error is ConnectionProfileError || error is ProtocolCompatibilityError
                }
                let isTemporaryLoopback = candidate.route == .local && candidates.count > 1 && candidate.endpoint != endpoint
                if !isTemporaryLoopback {
                    finalError = preflightCandidateError(previous: finalError, latest: candidateError, isCurrentEndpoint: isCurrent)
                }
            }
            guard ownsProbe() else { return nil }
            // 备用地址的拒绝只影响该候选。切换或退役前，仍须核对当前地址在等待期间收到的响应。
            if verified?.endpoint != currentEndpoint, !currentRouteRejected, let sessionStore, let socket = sessionStore.webSocket {
                let receivedAt = await socket.lastPeerResponseAt
                guard ownsProbe() else { return nil }
                if sessionStore.webSocket === socket, sessionStore.webSocketStatus == .connected,
                   sessionStore.connectedHostScope == scope.host,
                   sessionStore.connectedCredential?.endpoint == currentEndpoint,
                   isCurrentCredentialFingerprint(sessionStore.connectedCredential?.fingerprint),
                   let receivedAt, receivedAt >= probeStartedAt {
                    verified = current
                }
            }
            guard let verified else { continue }
            let changedEndpoint = verified.endpoint != connectionEndpoint
            if changedEndpoint { activateConnectionRoute(verified.route, endpoint: verified.endpoint) }
            if changedEndpoint || !connectionStatus.isConnected {
                connectionStatus = .connected(verified.route.statusTitle)
                lastError = nil
            }
            return (connectionEndpoint, connectionStatusRevision)
        }
        let error = finalError ?? URLError(.cannotConnectToHost)
        if acceptsCredentialInvalidation(error) {
            resetConnectionRoute()
            markCredentialsInvalid()
            return nil
        }
        if error is ConnectionProfileError || error is ProtocolCompatibilityError { resetConnectionRoute() }
        // 普通断网只更新设备状态，已有会话仍由原来的运行时负责重连。
        connectionStatus = .failed(error.localizedDescription)
        lastError = error.localizedDescription
        return (currentEndpoint, connectionStatusRevision)
    }

    func testConnection(
        endpoint: String,
        token: String,
        route: ConnectionTestRoute = .tailscale,
        affectsConnectionStatus: Bool = true
    ) async {
#if DEBUG
        if debugLaunchConfiguration.applyStoreScreenshotConnectionState(
            status: &connectionStatus,
            lastError: &lastError
        ) {
            return
        }
#endif
        let probeSnapshot = captureConnectionProbeSnapshot()
        do {
            _ = try await validateConnection(
                endpoint: endpoint,
                token: token,
                route: route,
                affectsConnectionStatus: affectsConnectionStatus
            )
        } catch {
            guard affectsConnectionStatus else { return }
            // 页面切走导致的取消不是连接失败：把探测前的状态放回去，
            // 不能让设备页显示「连接失败」外加一条「已取消」。
            if Self.isConnectionProbeCancellation(error) {
                restoreConnectionStatusAfterCancelledProbe(probeSnapshot)
                return
            }
            connectionStatus = .failed(error.localizedDescription)
            lastError = error.localizedDescription
        }
    }

    /// 会话 WebSocket 真正连上时调用。这是比探测更强的「已连接」证据，用来覆盖冷启动首个
    /// preflight 在隧道建好前留下的失败值。凭据失效等终态不能被一条迟到的连接改写。
    func markLiveConnectionEstablished() {
        guard connectionTermination == nil else { return }
        if case .connected(let detail) = connectionStatus {
            // 即使标题相同，新握手也要推进 revision，避免在途的旧探测随后发布失败。
            connectionStatus = .connected(detail)
            return
        }
        connectionStatus = .connected(activeConnectionRoute.statusTitle)
        lastError = nil
    }

    /// 进入探测态前记住原状态。探测被取消只说明这次没做完，不是「未连接」的结论；
    /// 否则「我」页的 task 被 Tab 切换打断后，设备页会一直显示「未连接」，直到下一次探测。
    /// 必须紧挨在探测把状态置为 .testing 之前调用：取消时要求期间只发生过这一次写入。
    func captureConnectionProbeSnapshot() -> ConnectionProbeSnapshot {
        ConnectionProbeSnapshot(
            activeRouteEndpoint: activeRouteEndpoint,
            status: connectionStatus,
            lastError: lastError,
            revision: connectionStatusRevision,
            hostScope: activeHostScope
        )
    }

    func restoreConnectionStatusAfterCancelledProbe(_ snapshot: ConnectionProbeSnapshot) {
        // 探测前若已在转圈，说明另一条验证正在跑，让它自己下结论，不在这里改写。
        if case .testing = snapshot.status { return }
        // 状态仍是这次探测写下的 .testing 才放回；等待期间 WebSocket 已连上、另一条探测已下结论
        // 或已经切换电脑时，保留那个更新的结果。
        guard case .testing = connectionStatus,
              connectionStatusRevision == snapshot.revision &+ 1,
              activeHostScope == snapshot.hostScope else { return }
        connectionStatus = snapshot.status
        lastError = snapshot.lastError
    }

    /// 局域网首次配对可能触发 iOS「本地网络」权限弹窗，第一发 TCP 连接极易立刻失败；
    /// `/api/pair/claim` 在服务端无状态且幂等，对可重试传输错误做短退避重试后再上报失败。
    static func claimPairingWithRetry(
        maxAttempts: Int = 3,
        retryDelaysNanoseconds: [UInt64] = [400_000_000, 800_000_000],
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        operation: () async throws -> PairingClaimResponse
    ) async throws -> PairingClaimResponse {
        let attempts = max(1, maxAttempts)
        var lastError: Error?
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                lastError = error
                guard attempt + 1 < attempts,
                      ConnectionFailureGuidance.isReachabilityFailure(error) else {
                    throw error
                }
                let delay = attempt < retryDelaysNanoseconds.count ? retryDelaysNanoseconds[attempt] : 0
                if delay > 0 {
                    try await sleep(delay)
                }
            }
        }
        throw lastError ?? URLError(.cannotConnectToHost)
    }

    static func isConnectionProbeCancellation(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError {
            return true
        }
        return (error as? URLError)?.code == .cancelled
    }
}

/// 一次短退避仅用于可恢复的首连错误。每次操作自行核对当前电脑与线路的归属。
@MainActor
enum StartupConnectionRecovery {
    static func attempt<T>(retryWhen: (Error) -> Bool, operation: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        do {
            return try await operation()
        } catch {
            guard !Task.isCancelled, retryWhen(error) else { throw error }
            try await Task.sleep(for: .milliseconds(300))
            return try await operation()
        }
    }
}

/// 探测的归属包含临时路由和前后台凭据代次。界面状态变化不改变正在验证的主机身份。
struct ConnectionProbeScope: Equatable {
    let host: HostScope
    let routeGeneration: Int
    private let credentialGeneration: UInt64
    private let tokenFingerprint: String?

    @MainActor init(_ store: AppStore) {
        host = store.activeHostScope
        routeGeneration = store.connectionGeneration
        credentialGeneration = store.credentialLifecycleGeneration
        tokenFingerprint = store.authenticatedCredentialFingerprint
    }

    @MainActor func canVerify(_ store: AppStore) -> Bool {
        self == Self(store) && !store.isCredentialMemorySuspended && store.connectionTermination == nil
    }

    @MainActor func canVerifyAfterRouteChange(_ store: AppStore) -> Bool {
        let current = Self(store)
        return host == current.host && credentialGeneration == current.credentialGeneration
            && tokenFingerprint == current.tokenFingerprint && current.canVerify(store)
    }
}
