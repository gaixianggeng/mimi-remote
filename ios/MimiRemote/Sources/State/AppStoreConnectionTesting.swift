import Foundation

enum ConnectionTestOutcome {
    case finished(ConnectionTestReport?)
    case cancelled
}

enum ConnectionTestStatusPolicy {
    case update
    case reportOnly
    /// 已验证的连接只接受明确的身份或凭据拒绝，不让后台测速覆盖其可用状态。
    case automatic
}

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
            transportFactory: transportFactory,
            // 预检只握手，不提交业务请求。保留明确取消，避免把它误报为请求结果未知。
            preservesInitializeCancellation: true
        )
    }

    static func validateAvailableGateway(
        endpoint: String,
        token: String,
        timeout: TimeInterval,
        config: CodexAppServerConfigResponse,
        transportFactory: @escaping () -> CodexAppServerTransport,
        harnessFactory: HarnessSessionClientFactory = HarnessSessionAPIClient.liveFactory,
        preservesInitializeCancellation: Bool = false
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
        try await runtime.validateDirectGateway(preservesInitializeCancellation: preservesInitializeCancellation)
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
        if scope.canVerify(self) { return true }
        if case .testing = connectionStatus, connectionStatusRevision == snapshot.revision &+ 1,
           connectionTermination == nil {
            connectionStatus = .idle
            lastError = nil
        }
        return false
    }

    /// 探测被取消时只保留已收到的鉴权或安装身份错误。新的连接结论始终优先。
    func retainedConfiguredPreflightFailure(
        current: Error?, previous: Error?, snapshot: ConnectionProbeSnapshot
    ) -> Error? {
        guard connectionStatusRevision == snapshot.revision &+ 1 else { return nil }
        return [current, previous].compactMap { $0 }.first { isDefinitiveConnectionRejection($0) }
    }

    private func isDefinitiveConnectionRejection(_ error: Error) -> Bool {
        if acceptsCredentialInvalidation(error) { return true }
        switch error as? ConnectionProfileError {
        case .installationIdentityRequired?, .installationIdentityMismatch?:
            return true
        default:
            return false
        }
    }

    func finishConnectionPreflight(with error: Error, usesTailcatExperiment: Bool) -> Bool {
        if connectionStatus.isConnected, Self.isTransientGatewayProbeFailure(error) {
            return true
        }
        if !usesTailcatExperiment { resetConnectionRoute() }
        if !usesTailcatExperiment, acceptsCredentialInvalidation(error) {
            markCredentialsInvalid()
            return false
        }
        if usesTailcatExperiment {
            onTailcatPreflightFailure?(error)
        }
        connectionStatus = .failed(error.localizedDescription)
        lastError = error.localizedDescription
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
        timeout: TimeInterval, identityTimeout: TimeInterval, retryTransient: Bool,
        scope: ConnectionProbeScope, snapshot: ConnectionProbeSnapshot,
        probe: ConnectionRouteProbe, versionProbe: ConnectionRouteVersionProbe?
    ) async throws -> (negotiation: HostCapabilityNegotiation?, agyFailureMessage: String?) {
        let profile = activeConnectionProfile
        let identityProbe = route != .local && Self.normalizedInstallationID(profile?.installationID) != nil
            ? versionProbe : nil
        return try await StartupConnectionRecovery.attempt(retryWhen: { error in
            guard retryTransient, scope.canVerify(self),
                  connectionStatusRevision == snapshot.revision &+ 1,
                  (error as? URLError)?.code != .notConnectedToInternet else { return false }
            return Self.isTransientGatewayProbeFailure(error)
        }) {
            guard scope.canVerify(self) else { throw CancellationError() }
            // 网关和安装身份各自从同一候选读取。网关错误仍优先，二者都通过后才更新档案。
            async let candidateVersion = identityProbe?(endpoint, token, identityTimeout)
            var agyFailureMessage: String?
            do {
                try await probe(endpoint, token, timeout)
            } catch {
                // 仅网关明确返回的 AGY 适配器错误可与主机故障分开。不能跳过身份和协议校验，
                // 也不能把未验证的本机候选当作已配对的电脑。
                guard CodexAppServerConnectionError.isAgyAdapterFailure(error), route != .local,
                      versionProbe != nil else { throw error }
                agyFailureMessage = UserFacingError(error).message
            }
            let version = try await candidateVersion
            try Task.checkCancellation()
            guard scope.canVerify(self) else { throw CancellationError() }
            if let version, let profile {
                if agyFailureMessage != nil { try version.requireCompatible() }
                try validateConnectionCandidateIdentityAndRefreshHostMetadata(version: version, profile: profile)
                return (version.capabilityNegotiation, agyFailureMessage)
            }
            if let agyFailureMessage, let versionProbe {
                let verified = try await versionProbe(endpoint, token, identityTimeout)
                try verified.requireCompatible()
                try Task.checkCancellation()
                guard scope.canVerify(self) else { throw CancellationError() }
                return (verified.capabilityNegotiation, agyFailureMessage)
            }
            // 本机直连或尚未绑定安装身份的档案不阻塞探测，但在网关就绪后仍尽力读取版本以协商 A2UI/HTML 能力。
            if identityProbe == nil,
               let versionProbe,
               let bestEffortVersion = try? await versionProbe(endpoint, token, min(identityTimeout, 2)),
               (try? bestEffortVersion.requireCompatible()) != nil,
               scope.canVerify(self) {
                return (bestEffortVersion.capabilityNegotiation, nil)
            }
            return (nil, nil)
        }
    }

    @discardableResult
    func testConnection(
        endpoint: String,
        token: String,
        route: ConnectionTestRoute = .tailscale,
        statusPolicy: ConnectionTestStatusPolicy = .update
    ) async -> ConnectionTestOutcome {
#if DEBUG
        if debugLaunchConfiguration.applyStoreScreenshotConnectionState(to: self) {
            return .finished(nil)
        }
#endif
        let probeSnapshot = captureConnectionProbeSnapshot()
        let scope = ConnectionProbeScope(self)
        let affectsConnectionStatus = statusPolicy == .update
            || (statusPolicy == .automatic && !probeSnapshot.status.isConnected)
        // 只保留已连接且身份一致的当前电脑。其他目标或凭据的诊断不能改写它的 AGY 状态。
        let observesCurrent = affectsConnectionStatus && probeSnapshot.status.isConnected &&
            endpoint == connectionEndpoint && isCurrentCredentialFingerprint(connectionCredentialFingerprint(token))
        let observation = observesCurrent ? beginAgyListObservation() : nil
        var agyMessage: String?
        var report: ConnectionTestReport?
        do {
            _ = try await validateConnection(
                endpoint: endpoint,
                token: token,
                route: route,
                affectsConnectionStatus: affectsConnectionStatus,
                onVerifiedAgyFailure: { agyMessage = $0 },
                onReport: { report = $0 }
            )
        } catch {
            guard scope.canVerify(self) else { return .cancelled }
            if CodexAppServerConnection.isExplicitCancellation(error) {
                if affectsConnectionStatus {
                    restoreConnectionStatusAfterCancelledProbe(probeSnapshot)
                }
                return .cancelled
            }
            let ownsTestingStatus = affectsConnectionStatus && connectionStatusRevision == probeSnapshot.revision &+ 1
            let confirmedRejection = statusPolicy == .automatic
                && connectionStatusRevision == probeSnapshot.revision && isDefinitiveConnectionRejection(error)
            if ownsTestingStatus, let observation, let agyMessage {
                restoreConnectionStatusAfterCancelledProbe(probeSnapshot)
                finishAgyListObservation(observation, message: agyMessage)
            } else if ownsTestingStatus || confirmedRejection {
                connectionStatus = .failed(error.localizedDescription)
                lastError = error.localizedDescription
            }
        }
        guard scope.canVerify(self) else { return .cancelled }
        return .finished(report)
    }

    /// 会话 WebSocket 真正连上时调用。这是比探测更强的「已连接」证据，用来覆盖冷启动首个
    /// preflight 在隧道建好前留下的失败值。凭据失效等终态不能被一条迟到的连接改写。
    func markLiveConnectionEstablished() {
        guard connectionTermination == nil else { return }
        if case .connected = connectionStatus { return }
        connectionStatus = .connected(activeConnectionRoute.statusTitle)
        lastError = nil
    }

    /// 进入探测态前记住原状态。探测被取消只说明这次没做完，不是「未连接」的结论；
    /// 否则「我」页的 task 被 Tab 切换打断后，设备页会一直显示「未连接」，直到下一次探测。
    /// 必须紧挨在探测把状态置为 .testing 之前调用：取消时要求期间只发生过这一次写入。
    func captureConnectionProbeSnapshot() -> ConnectionProbeSnapshot {
        ConnectionProbeSnapshot(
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

/// 配置标为可用后，常驻适配器仍可能启动失败。只用实际列表请求的结果撤销该提示。
struct AgyListObservation {
    let scope: ConnectionProbeScope
    let revision: UInt64

    struct Failure: Equatable {
        let scope: ConnectionProbeScope
        let message: String
    }
}

extension AppStore {
    func beginAgyListObservation() -> AgyListObservation {
        agyObservationRevision &+= 1
        return AgyListObservation(scope: ConnectionProbeScope(self), revision: agyObservationRevision)
    }

    func finishAgyListObservation(_ observation: AgyListObservation, message: String?) {
        guard !Task.isCancelled, observation.scope.canVerify(self),
              observation.revision > agySettledRevision else { return }
        agySettledRevision = observation.revision
        let next = message.map { AgyListObservation.Failure(scope: observation.scope, message: $0) }
        if agyListFailure != next { agyListFailure = next }
    }

    var currentAgyListError: String? {
        guard let agyListFailure, agyListFailure.scope.canVerify(self) else { return nil }
        return agyListFailure.message
    }
}
