import Foundation

enum ConnectionTestOutcome {
    case finished(ConnectionTestReport?)
    case cancelled
}

enum ConnectionTestStatusPolicy {
    case update
    case reportOnly
    /// 后台测速只有遇到明确的协议、身份或凭据拒绝时才改写已连接状态。
    case automatic
}

extension AppStore {
    static let defaultRouteProbeTimeout: TimeInterval = 5
    static let tailcatDefaultRouteProbeTimeout: TimeInterval = 12

    static func connectionTestStageStabilities(reports: [ConnectionTestReport]) -> [ConnectionTestStageStability] {
        ConnectionTestStageTiming.Kind.allCases.compactMap { kind in
            let stages = reports.compactMap { report in
                report.stages.first { $0.kind == kind }
            }
            guard !stages.isEmpty else {
                return nil
            }
            let durations = stages.map(\.durationMillis)
            let total = durations.reduce(0, +)
            let failures = stages.filter { stage in
                stage.status.isFailed
            }.count
            return ConnectionTestStageStability(
                kind: kind,
                sampleCount: stages.count,
                failureCount: failures,
                minMillis: durations.min() ?? 0,
                maxMillis: durations.max() ?? 0,
                averageMillis: Int((Double(total) / Double(stages.count)).rounded())
            )
        }
    }

    static func connectionTestDurationText(milliseconds: Int) -> String {
        let milliseconds = max(0, milliseconds)
        if milliseconds < 1_000 {
            return "\(milliseconds) ms"
        }
        if milliseconds < 10_000 {
            let seconds = Double(milliseconds) / 1_000
            let formatter = NumberFormatter()
            formatter.locale = .autoupdatingCurrent
            formatter.minimumFractionDigits = 1
            formatter.maximumFractionDigits = 1
            let value = formatter.string(from: NSNumber(value: seconds)) ?? String(seconds)
            return L10n.format("ui.seconds_decimal", value)
        }
        return L10n.plural("ui.seconds_count", count: Int((Double(milliseconds) / 1_000).rounded()))
    }

    /// Tailcat 模式下扩展默认探测预算，覆盖隧道内部 3s 对冲探测与原地恢复窗口；
    /// 同时完整保留单元测试注入的更小自定义超时。
    func preflightProbeTimeout(usesTailcatExperiment: Bool) -> TimeInterval {
        guard usesTailcatExperiment else { return routeProbeTimeout }
        guard routeProbeTimeout >= Self.defaultRouteProbeTimeout else {
            return routeProbeTimeout
        }
        return max(routeProbeTimeout, Self.tailcatDefaultRouteProbeTimeout)
    }

    /// 非强制预检在当前 `activeRuntimeBundle` 已经持有匹配端点与凭据的健康长连接时，
    /// 直接复用既有连接（必要时仅发轻量 Ping）而不额外创建一次性探测 WebSocket；
    /// `versionProbe` 身份核验与能力协商仍由 `verifyPreflightCandidate` 原样执行。
    func preflightRouteProbe(force: Bool) -> ConnectionRouteProbe {
        guard !force, usesDefaultRouteProbe else {
            return routeProbe
        }
        return { [weak self] probeEndpoint, probeToken, probeTimeout in
            guard let self else { throw CancellationError() }
            if await self.canReuseLiveRuntimeConnectionForPreflight(
                endpoint: probeEndpoint,
                token: probeToken,
                timeout: probeTimeout
            ) {
                return
            }
            try await self.routeProbe(probeEndpoint, probeToken, probeTimeout)
        }
    }

    func canReuseLiveRuntimeConnectionForPreflight(
        endpoint: String,
        token: String,
        timeout: TimeInterval
    ) async -> Bool {
        let normalized = AgentAPIClient.normalizedEndpoint(endpoint)
        // 老连接上的活动只能证明原来的握手有效；明确拒绝后需要重新验证网关。
        guard !hasUnresolvedProbeRejection,
              activeRuntimeIdentity == runtimeIdentity(endpoint: normalized, token: token),
              let bundle = activeRuntimeBundle else {
            return false
        }
        return await bundle.hasVerifiedLiveConnection(
            freshWindow: 5,
            pingTimeout: min(max(timeout, 0.2), 3)
        )
    }

    /// 防抖前观察到的预检即使刚退出，也要消费它的真实结论。普通重复探测仍立即退出。
    func verifyTailcatForNetworkRecovery(
        _ scope: ConnectionProbeScope, observed: ActiveConnectionPreflight?, isCurrent: () -> Bool
    ) async -> Bool {
        guard !Task.isCancelled, isCurrent(), scope.canVerify(self), isConfigured,
              isTailcatExperimentModeEnabled, tailcatExperimentEndpoint != nil else { return false }
        if let probe = runningPreflight ?? observed, probe.scope == scope {
            switch await probe.waitForTailcatVerification() {
            case .verified:
                return !Task.isCancelled && isCurrent() && runningPreflight?.scope != scope
                    && scope.canVerify(self) && hasVerifiedActiveTailcatRoute
            case .failed:
                return false
            case .interrupted(let revision):
                // 先前的恢复任务被新路径抢占。只给仍持有选择和线路的最新任务一次接管机会。
                guard !Task.isCancelled, isCurrent(), scope.canVerify(self),
                      runningPreflight == nil, connectionStatusRevision == revision else { return false }
            }
        }
        if !hasVerifiedActiveTailcatRoute {
            guard await preflightConnection(force: true) else { return false }
        }
        return !Task.isCancelled && isCurrent() && runningPreflight?.scope != scope
            && scope.canVerify(self) && hasVerifiedActiveTailcatRoute
    }

    func probeActiveRuntimeConnections(timeout: TimeInterval = 3) async {
        guard let bundle = activeRuntimeBundle else { return }
        await bundle.probeActiveConnections(timeout: timeout)
    }

    var hasVerifiedActiveTailcatRoute: Bool {
        connectionStatus.isConnected && hasVerifiedTailcatIdentity
    }

    // 列表、前台订阅和后台队列共用同一条线路判断。换代或明确拒绝后须重新握手。
    // 已验明的线路仅遇到短暂超时时，仍允许业务成功校正状态。
    var allowsAutomaticSessionTraffic: Bool {
        guard !isCredentialMemorySuspended, connectionTermination == nil, !hasUnresolvedProbeRejection else {
            return false
        }
        return !isTailcatExperimentModeEnabled
            || (hasVerifiedTailcatIdentity && runningPreflight?.scope != ConnectionProbeScope(self))
    }

    private var hasVerifiedTailcatIdentity: Bool {
        guard isTailcatExperimentModeEnabled, activeConnectionRoute == .tailcat,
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
        if scope.canVerify(self) {
            // 等待 Ping 或身份查询期间，另一条测速可能已取得更新的明确拒绝。
            return !hasUnresolvedProbeRejection || connectionStatusRevision == snapshot.revision &+ 1
        }
        if case .testing = connectionStatus, connectionStatusRevision == snapshot.revision &+ 1,
           connectionTermination == nil {
            connectionStatus = .idle
            lastError = nil
        }
        return false
    }

    /// 探测被取消时仍保留已收到的协议、鉴权或安装身份错误。新的连接结论始终优先。
    func retainedConfiguredPreflightFailure(
        current: Error?, previous: Error?, snapshot: ConnectionProbeSnapshot
    ) -> Error? {
        guard connectionStatusRevision == snapshot.revision &+ 1 else { return nil }
        return [current, previous].compactMap { $0 }.first { isDefinitiveConnectionRejection($0) }
    }

    private func isDefinitiveConnectionRejection(_ error: Error) -> Bool {
        acceptsCredentialInvalidation(error) || Self.blocksBusinessSuccessConnectionCalibration(error)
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
        preserveDefinitiveProbeFailure(error)
        if usesTailcatExperiment {
            onTailcatPreflightFailure?(error)
        }
        connectionStatus = .failed(error.localizedDescription)
        lastError = error.localizedDescription
        return false
    }

    /// 轻量预检和设置页测速都可能先于在途列表返回。只有当前凭据的明确拒绝、
    /// 安装身份或协议错误才禁止用列表成功校正，普通业务 403 和暂时不可达仍可恢复。
    private func preserveDefinitiveProbeFailure(_ error: Error) {
        if isDefinitiveConnectionRejection(error) {
            nonCalibratablePreflightFailureScope = ConnectionProbeScope(self)
        }
    }

    private var hasUnresolvedProbeRejection: Bool {
        nonCalibratablePreflightFailureScope?.matchesRejectedTarget(ConnectionProbeScope(self)) == true
    }

    /// 设置页只有核对当前目标并完成新握手后才能解除拒绝。临时本地代理仍需核对远端安装身份。
    func verifyRejectedConnectionTarget(version: VersionResponse, endpoint: String, token: String) throws {
        guard hasUnresolvedProbeRejection else { return }
        let matchesEndpoint = AgentAPIClient.normalizedEndpoint(connectionEndpoint) == endpoint
            || (!isTailcatExperimentModeEnabled && AgentAPIClient.normalizedEndpoint(self.endpoint) == endpoint)
        guard matchesEndpoint, self.token == token else { throw CancellationError() }
        if let profile = activeConnectionProfile,
           isTailcatExperimentModeEnabled || !HostConnectionEndpointPolicy.isLoopbackEndpoint(endpoint) {
            try validateInstallationIdentity(actual: version.installationID, for: profile)
        }
    }

    static func blocksBusinessSuccessConnectionCalibration(_ error: Error) -> Bool {
        if isInstallationIdentityError(error) || error is ProtocolCompatibilityError {
            return true
        }
        if case AgentAPIError.server(let status, _) = error, status == 426 {
            return true
        }
        if case CodexAppServerConnectionError.transport(let underlying) = error {
            return blocksBusinessSuccessConnectionCalibration(underlying)
        }
        return false
    }

    static func isInstallationIdentityError(_ error: Error) -> Bool {
        switch error as? ConnectionProfileError {
        case .installationIdentityRequired?, .installationIdentityMismatch?:
            return true
        default:
            return false
        }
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
                guard CodexAppServerConnectionError.isAgyAdapterFailure(error), identityProbe != nil else {
                    throw error
                }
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
                preserveDefinitiveProbeFailure(error)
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
        guard connectionTermination == nil, !hasUnresolvedProbeRejection else { return }
        if case .connected = connectionStatus { return }
        connectionStatus = .connected(activeConnectionRoute.statusTitle)
        lastError = nil
    }

    /// 真实鉴权业务请求（如工作区与会话列表）已从当前主机成功返回时，校正残留的 `.failed`
    /// 状态，避免侧栏在数据已实时可用时仍停留红点「连接失败」。
    /// 凭据失效、安装身份校验拒绝、后台凭据挂起、缺失 Tailcat 端点或正在主动探测时绝不改写。
    func reconcileStaleFailedConnectionStatusIfLive(expectedHostScope: HostScope) {
        guard activeHostScope == expectedHostScope,
              connectionTermination == nil,
              !requiresRePairing,
              !isCredentialMemorySuspended,
              authenticatedCredentialFingerprint != nil else {
            return
        }
        if isTailcatExperimentModeEnabled, tailcatExperimentEndpoint == nil {
            return
        }
        guard case .failed = connectionStatus else {
            return
        }
        markLiveConnectionEstablished()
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

/// 每个恢复任务拥有独立等待通道。取消等待只结束自己的迭代，不会取消正在执行的预检。
@MainActor
final class ActiveConnectionPreflight {
    enum Outcome: Sendable {
        case verified
        case interrupted(statusRevision: UInt64)
        case failed
    }

    let scope: ConnectionProbeScope
    private var result: Outcome?
    private var waiters: [UUID: AsyncStream<Outcome>.Continuation] = [:]

    init(scope: ConnectionProbeScope) {
        self.scope = scope
    }

    func waitForTailcatVerification() async -> Outcome {
        guard !Task.isCancelled else { return .failed }
        if let result { return result }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Outcome>.makeStream()
        waiters[id] = continuation
        defer { waiters[id] = nil }
        for await outcome in stream {
            return Task.isCancelled ? .failed : outcome
        }
        return .failed
    }

    func finish(_ outcome: Outcome) {
        guard result == nil else { return }
        result = outcome
        for continuation in waiters.values {
            continuation.yield(outcome)
            continuation.finish()
        }
        waiters.removeAll()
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

    // 仅已确认的拒绝按目标保留。跨前后台的异步操作仍须通过下方完整代次检查。
    func matchesRejectedTarget(_ current: Self) -> Bool {
        host == current.host && routeGeneration == current.routeGeneration
            && tokenFingerprint != nil && tokenFingerprint == current.tokenFingerprint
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
