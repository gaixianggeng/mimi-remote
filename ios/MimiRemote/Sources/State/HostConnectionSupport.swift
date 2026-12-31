import Foundation
import Network
import os
import Security

struct ForegroundCredentialRestoreScope {
    enum FailureDisposition: Equatable {
        case cancelled
        case deferred
        case failed
    }

    let credentialLifecycleGeneration: UInt64
    private let host: HostScope
    private let profileID: String?

    @MainActor init(_ store: AppStore, expectedLifecycleGeneration: UInt64? = nil) {
        credentialLifecycleGeneration = expectedLifecycleGeneration ?? store.credentialLifecycleGeneration
        host = store.activeHostScope
        profileID = store.activeConnectionProfileID
    }

    @MainActor func isCurrent(_ store: AppStore) -> Bool {
        credentialLifecycleGeneration == store.credentialLifecycleGeneration
            && host == store.activeHostScope
            && profileID == store.activeConnectionProfileID
    }

    @MainActor func failureDisposition(_ error: Error, for store: AppStore) -> FailureDisposition {
        guard isCurrent(store), !isCancellationError(error) else { return .cancelled }
        if case TokenStoreError.loadFailed(errSecUserCanceled) = error {
            return Task.isCancelled ? .cancelled : .deferred
        }
        // 同一恢复周期内已经收到的真实读取失败仍需反馈，不用任务的取消标记推断错误类型。
        return .failed
    }
}

enum PairingLinkError: LocalizedError, Equatable {
    case unsupportedURL
    case missingEndpoint
    case missingToken
    case expired
    case missingTailcatAddress

    var errorDescription: String? {
        switch self {
        case .unsupportedURL:
            return L10n.text("ui.invalid_connection_link")
        case .missingEndpoint:
            return L10n.text("ui.the_link_is_missing_an_address")
        case .missingToken:
            return L10n.text("ui.the_connection_link_is_missing_the_access_code")
        case .expired:
            return L10n.text("ui.the_pairing_qr_code_has_expired")
        case .missingTailcatAddress:
            return L10n.text("ui.tailcat_pairing_address_missing")
        }
    }
}

struct PairingCredentials: Equatable {
    let endpoint: String
    let token: String
    let tailscaleDNSName: String?
    let tailscaleDeviceName: String?

    init(
        endpoint: String,
        token: String,
        tailscaleDNSName: String? = nil,
        tailscaleDeviceName: String? = nil
    ) {
        self.endpoint = endpoint
        self.token = token
        self.tailscaleDNSName = ConnectionProfile.isTailscaleIPEndpoint(endpoint)
            ? ConnectionProfile.normalizedTailscaleDNSName(tailscaleDNSName)
            : nil
        self.tailscaleDeviceName = ConnectionProfile.isTailscaleIPEndpoint(endpoint)
            ? ConnectionProfile.normalizedTailscaleDeviceName(
                tailscaleDeviceName,
                dnsName: self.tailscaleDNSName
            )
            : nil
    }
}

struct PairingTicket: Equatable {
    let endpoint: String
    let issuedAt: String
    let expiresAt: String
    let pairSignature: String

    var claimRequest: PairingClaimRequest {
        PairingClaimRequest(
            endpoint: endpoint,
            issuedAt: issuedAt,
            expiresAt: expiresAt,
            pairSignature: pairSignature
        )
    }

    func claimRequest(tailcatClientKey: String) -> PairingClaimRequest {
        PairingClaimRequest(
            endpoint: endpoint,
            issuedAt: issuedAt,
            expiresAt: expiresAt,
            pairSignature: pairSignature,
            tailcatClientKey: tailcatClientKey
        )
    }

    func managedClaimRequest(
        tailcatClientKey: String,
        pairingSessionID: String,
        managedPairingGrant: String
    ) -> PairingClaimRequest {
        PairingClaimRequest(
            endpoint: endpoint,
            issuedAt: issuedAt,
            expiresAt: expiresAt,
            pairSignature: pairSignature,
            tailcatClientKey: tailcatClientKey,
            managedPairingSessionID: pairingSessionID,
            managedPairingGrant: managedPairingGrant
        )
    }
}

/// 与电脑二维码共用的中转选择。它只表达用户意图，不替代订阅授权。
enum RelayServiceChoice: String, CaseIterable, Identifiable {
    case tailcatDefault = "default"
    case custom
    case mimi

    var id: String { rawValue }
    var title: String {
        switch self {
        case .tailcatDefault: L10n.text("ui.relay_choice_default")
        case .custom: L10n.text("ui.relay_choice_custom")
        case .mimi: L10n.text("ui.relay_choice_mimi")
        }
    }

    var detail: String {
        switch self {
        case .tailcatDefault: L10n.text("ui.relay_choice_default_detail")
        case .custom: L10n.text("ui.relay_choice_custom_detail")
        case .mimi: L10n.text("ui.relay_choice_mimi_detail")
        }
    }

    static func fromPairingURL(_ url: URL) -> RelayServiceChoice? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard items.first(where: { $0.name == "transport" })?.value == "tailcat" else { return nil }
        return items.first(where: { $0.name == "relay_service" })?.value.flatMap(Self.init(rawValue:))
    }
}

/// 电脑上选择的中转，以及这台电脑的免费线路是哪一条。
struct ComputerRelayChoice: Equatable {
    let relay: RelayServiceChoice
    let free: RelayServiceChoice?
}

struct TailcatPairingLink: Equatable {
    let ticket: PairingTicket
    let pairAddress: String
    let managedMacInstallationID: String?
    let managedMacTailcatPublicKey: String?
    let managedPairTailcatPublicKey: String?
    /// 托管二维码附带的免费配对节点。没开通的设备走它，旧版电脑的二维码没有这个字段。
    let freePairAddress: String?

    /// 电脑只在托管模式下才写入这三个字段（agentd `tailcat pair`）。带齐了就先走托管授权：
    /// 中继开启准入后，未登记的身份连不上托管的临时配对节点，直接去连只会等到超时。
    var isManagedPairing: Bool {
        managedMacInstallationID != nil && managedMacTailcatPublicKey != nil && managedPairTailcatPublicKey != nil
    }

    @MainActor
    static func parse(_ url: URL) throws -> TailcatPairingLink? {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let transport = components?.queryItems?.first(where: { $0.name == "transport" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard transport == "tailcat" else { return nil }
        guard let ticket = try AppStore.pairingTicket(from: url) else {
            throw PairingLinkError.unsupportedURL
        }
        let pairAddress = components?.queryItems?
            .first(where: { $0.name == "tailcat_pair_address" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !pairAddress.isEmpty else {
            throw PairingLinkError.missingTailcatAddress
        }
        let managedMacInstallationID = components?.queryItems?
            .first(where: { $0.name == "managed_mac_installation_id" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let managedMacTailcatPublicKey = components?.queryItems?
            .first(where: { $0.name == "managed_mac_tailcat_public_key" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let managedPairTailcatPublicKey = components?.queryItems?
            .first(where: { $0.name == "managed_pair_tailcat_public_key" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasManagedInstallationID = !(managedMacInstallationID ?? "").isEmpty
        let hasManagedPublicKey = !(managedMacTailcatPublicKey ?? "").isEmpty
        let hasManagedPairPublicKey = !(managedPairTailcatPublicKey ?? "").isEmpty
        guard hasManagedInstallationID == hasManagedPublicKey,
              !hasManagedPairPublicKey || hasManagedInstallationID else {
            throw PairingLinkError.unsupportedURL
        }
        let freePairAddress = components?.queryItems?
            .first(where: { $0.name == "tailcat_free_pair_address" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return TailcatPairingLink(
            ticket: ticket,
            pairAddress: pairAddress,
            managedMacInstallationID: hasManagedInstallationID ? managedMacInstallationID : nil,
            managedMacTailcatPublicKey: hasManagedPublicKey ? managedMacTailcatPublicKey : nil,
            managedPairTailcatPublicKey: hasManagedPairPublicKey ? managedPairTailcatPublicKey : nil,
            freePairAddress: (freePairAddress ?? "").isEmpty ? nil : freePairAddress
        )
    }
}

struct ConnectionTestStageTiming: Identifiable, Equatable {
    enum Kind: String, CaseIterable {
        case health
        case version
        case appServerConfig
        case appServerGateway

        var title: String {
            switch self {
            case .health:
                return L10n.text("ui.basic_connectivity")
            case .version:
                return L10n.text("ui.authentication_version")
            case .appServerConfig:
                return L10n.text("ui.gateway_configuration")
            case .appServerGateway:
                return L10n.text("ui.app_server_handshake")
            }
        }

        var detail: String {
            switch self {
            case .health:
                return L10n.text("ui.ipad_to_agentd_healthz")
            case .version:
                return L10n.text("ui.access_api_version_with_token")
            case .appServerConfig:
                return L10n.text("ui.read_mac_side_gateway_configuration")
            case .appServerGateway:
                return "WebSocket + JSON-RPC initialize"
            }
        }
    }

    enum Status: Equatable {
        case succeeded
        case failed(String)

        var isFailed: Bool {
            if case .failed = self {
                return true
            }
            return false
        }
    }

    let kind: Kind
    let durationMillis: Int
    let status: Status

    var id: String {
        kind.rawValue
    }
}

enum ConnectionTestRoute: String, CaseIterable, Codable, Equatable {
    case tailscale
    case tailcat
}

struct ConnectionTestReport: Equatable {
    let route: ConnectionTestRoute
    let startedAt: Date
    let totalMillis: Int
    let stages: [ConnectionTestStageTiming]
    let tailscaleNetworkPath: TailscaleNetworkPathResponse?
    let gatewayDiagnostics: ConnectionTestGatewayDiagnostics?
    let gatewayDiagnosticsError: String?

    init(
        route: ConnectionTestRoute = .tailscale,
        startedAt: Date,
        totalMillis: Int,
        stages: [ConnectionTestStageTiming],
        tailscaleNetworkPath: TailscaleNetworkPathResponse? = nil,
        gatewayDiagnostics: ConnectionTestGatewayDiagnostics? = nil,
        gatewayDiagnosticsError: String? = nil
    ) {
        self.route = route
        self.startedAt = startedAt
        self.totalMillis = totalMillis
        self.stages = stages
        self.tailscaleNetworkPath = tailscaleNetworkPath
        self.gatewayDiagnostics = gatewayDiagnostics
        self.gatewayDiagnosticsError = gatewayDiagnosticsError
    }

    var slowestStage: ConnectionTestStageTiming? {
        stages.max { lhs, rhs in
            lhs.durationMillis < rhs.durationMillis
        }
    }

    var failedStage: ConnectionTestStageTiming? {
        stages.first { $0.status.isFailed }
    }
}

struct ConnectionTestGatewayDiagnostics: Equatable {
    let capturedAt: Date
    let totalConnectionsDelta: Int
    let failedUpstreamDialsDelta: Int
    let activeConnections: Int
    let upstreamDialMillisMax: Int
    let writeBackMillisMax: Int
    let writeToUpstreamMillisMax: Int
    let rpcLatencyMillisMax: Int
    let rpcOutstandingRequests: Int
    let rpcOutstandingMillisMax: Int
    let relatedConnection: RelayGatewayConnectionStats?
    let latestRPC: RelayGatewayRPCSample?
    let hints: [String]

    static func make(
        baseline: RelayDiagnosticsResponse?,
        snapshot: RelayDiagnosticsResponse,
        gatewayStartedAt: Date
    ) -> ConnectionTestGatewayDiagnostics {
        let gateway = snapshot.appServerGateway
        let relatedConnection = Self.relatedGatewayConnection(
            in: gateway,
            gatewayStartedAt: gatewayStartedAt
        )
        return ConnectionTestGatewayDiagnostics(
            capturedAt: snapshot.generatedAt,
            totalConnectionsDelta: max(0, gateway.totalConnections - (baseline?.appServerGateway.totalConnections ?? gateway.totalConnections)),
            failedUpstreamDialsDelta: max(0, gateway.failedUpstreamDials - (baseline?.appServerGateway.failedUpstreamDials ?? gateway.failedUpstreamDials)),
            activeConnections: gateway.activeConnections,
            upstreamDialMillisMax: gateway.upstreamDialMillisMax,
            writeBackMillisMax: gateway.upstreamToClient.writeMillisMax,
            writeToUpstreamMillisMax: gateway.clientToUpstream.writeMillisMax,
            rpcLatencyMillisMax: gateway.rpc.latencyMillisMax,
            rpcOutstandingRequests: gateway.rpc.outstandingRequests,
            rpcOutstandingMillisMax: gateway.rpc.outstandingMillisMax,
            relatedConnection: relatedConnection,
            latestRPC: relatedConnection?.recentRPC.last ?? gateway.recentRPC.last,
            hints: snapshot.hints
        )
    }

    private static func relatedGatewayConnection(
        in gateway: RelayGatewayStats,
        gatewayStartedAt: Date
    ) -> RelayGatewayConnectionStats? {
        // iPad 和 Mac 时钟正常同步时，优先选本次测试窗口内创建的 gateway 连接；若两端时钟偏差，
        // 退回最近 active/recent 连接，保证现场仍能看到 Mac 侧的最新证据。
        let threshold = gatewayStartedAt.addingTimeInterval(-2)
        let candidates = gateway.activeConnectionDetail + gateway.recentConnections
        if let current = candidates
            .filter({ $0.startedAt >= threshold })
            .max(by: { $0.startedAt < $1.startedAt }) {
            return current
        }
        return gateway.activeConnectionDetail.max(by: { $0.startedAt < $1.startedAt })
            ?? gateway.recentConnections.max(by: { $0.startedAt < $1.startedAt })
    }
}

struct ConnectionTestStageStability: Identifiable, Equatable {
    let kind: ConnectionTestStageTiming.Kind
    let sampleCount: Int
    let failureCount: Int
    let minMillis: Int
    let maxMillis: Int
    let averageMillis: Int

    var id: String {
        kind.rawValue
    }

    var spreadMillis: Int {
        max(0, maxMillis - minMillis)
    }
}

typealias ConnectionRouteProbe = (_ endpoint: String, _ token: String, _ timeout: TimeInterval) async throws -> Void
typealias ConnectionRouteVersionProbe = (_ endpoint: String, _ token: String, _ timeout: TimeInterval) async throws -> VersionResponse
typealias LocalAgentProbe = (_ endpoint: String, _ timeout: TimeInterval) async throws -> Void
typealias LocalAgentPairingClaim = (_ endpoint: String, _ timeout: TimeInterval) async throws -> String

/// 显式添加、修复和切换遵守指定目标。系统外链与首次连接页的中断恢复先认证再选定档案。
/// 选定后下游只接受 PreparedConnectionProfileTarget，提交阶段不再重新选择。
enum ConnectionProfileSelection {
    case specified(PreparedConnectionProfileTarget)
    case externalPairing(expectedInstallationID: String?)
    case recoverPending(expectedInstallationID: String?)

    var requiresVerifiedTarget: Bool {
        if case .specified = self { return false }
        return true
    }
}

extension AppStore {
    static func normalizedInstallationID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    static func unboundInstallationID(profileID: String) -> String {
        "unbound:\(profileID)"
    }

    static func defaultConnectionRouteVersionProbe(
        endpoint: String,
        token: String,
        timeout: TimeInterval,
        session: URLSession = .shared
    ) async throws -> VersionResponse {
        try await AgentAPIClient(endpoint: endpoint, token: token, session: session)
            .version(timeout: min(timeout, 2))
    }

    func inAppPairingSelection(for link: TailcatPairingLink? = nil) -> ConnectionProfileSelection {
        guard activeConnectionProfileID == nil,
              connectionProfiles.contains(where: { needsCredentialRepair(for: $0.id) }) else {
            return .specified(.currentOrNew(displayName: nil))
        }
        return .recoverPending(expectedInstallationID: link?.managedMacInstallationID)
    }

    func resolveProfileTarget(
        _ selection: ConnectionProfileSelection, version: VersionResponse
    ) throws -> (target: PreparedConnectionProfileTarget, installationID: String) {
        guard let installationID = Self.normalizedInstallationID(version.installationID) else {
            throw ConnectionProfileError.installationIdentityRequired
        }
        let target: PreparedConnectionProfileTarget
        switch selection {
        case .specified(let requested):
            target = requested
        case .externalPairing(let expected), .recoverPending(let expected):
            if case .recoverPending = selection, activeConnectionProfileID != nil {
                throw CancellationError()
            }
            // unbound 是本地尚未绑定的缓存标识，不能认作远端的安装身份。
            guard !installationID.hasPrefix("unbound:") else {
                throw ConnectionProfileError.installationIdentityRequired
            }
            // 托管二维码里的身份只能额外收紧绑定，不能替代认证后的 version。
            if let expected, Self.normalizedInstallationID(expected) != installationID {
                throw PairingLinkError.unsupportedURL
            }
            if let saved = connectionProfiles.first(where: {
                Self.normalizedInstallationID($0.installationID) == installationID
            }) {
                // 首次连接页只有遇到上次写入中断的同一台电脑才能复用。普通重复仍拒绝。
                if case .recoverPending = selection, !needsCredentialRepair(for: saved.id) {
                    throw ConnectionProfileError.duplicateInstallation(profileName: identityErrorName(for: saved))
                }
                target = .existingProfile(id: saved.id)
            } else {
                // 未绑定身份的旧档案留给用户显式修复，重名或同址都不能认领。
                target = .newProfile(id: UUID().uuidString, displayName: "")
            }
        }
        try validateCandidateInstallationIdentity(installationID, target: target)
        return (target, installationID)
    }

    // 身份校验仍只比较安装 ID。报错时才按涉事档案解析用户现在看到的名称。
    private func identityErrorName(for profile: ConnectionProfile) -> String {
        ConnectionProfileDisplayNames(connectionProfiles).standaloneName(for: profile.id) ?? profile.displayName
    }

    func validateInstallationIdentity(actual: String?, for profile: ConnectionProfile) throws {
        guard let expected = Self.normalizedInstallationID(profile.installationID) else { return }
        guard Self.normalizedInstallationID(actual) == expected else {
            throw ConnectionProfileError.installationIdentityMismatch(profileName: identityErrorName(for: profile))
        }
    }

    private func validateCandidateInstallationIdentity(
        _ installationID: String,
        target: PreparedConnectionProfileTarget
    ) throws {
        switch target {
        case .existingProfile(let id):
            guard let profile = connectionProfiles.first(where: { $0.id == id }) else {
                throw ConnectionProfileError.notFound
            }
            try self.validateInstallationIdentity(actual: installationID, for: profile)
            try rejectDuplicateInstallation(
                installationID,
                excludingProfileID: profile.id
            )
        case .newProfile(let id, _):
            try rejectDuplicateInstallation(installationID, excludingProfileID: id)
        case .currentOrNew:
            if let activeConnectionProfile {
                try self.validateInstallationIdentity(actual: installationID, for: activeConnectionProfile)
                try rejectDuplicateInstallation(
                    installationID,
                    excludingProfileID: activeConnectionProfile.id
                )
            } else {
                try rejectDuplicateInstallation(installationID, excludingProfileID: nil)
            }
        }
    }

    func rejectDuplicateInstallation(
        _ installationID: String?,
        excludingProfileID: String?
    ) throws {
        guard let installationID,
              let duplicate = connectionProfiles.first(where: {
                  $0.id != excludingProfileID && Self.normalizedInstallationID($0.installationID) == installationID
              }) else {
            return
        }
        throw ConnectionProfileError.duplicateInstallation(profileName: identityErrorName(for: duplicate))
    }

    func validateConnectionCandidateIdentityAndRefreshHostMetadata(
        version: VersionResponse, profile: ConnectionProfile
    ) throws {
        guard let actualID = Self.normalizedInstallationID(version.installationID) else {
            throw ConnectionProfileError.installationIdentityRequired
        }
        try self.validateInstallationIdentity(actual: actualID, for: profile)
        _ = refreshConnectionProfileHostMetadata(
            profileID: profile.id, expectedRevision: profile.revision, version: version
        )
    }
}

enum ActiveConnectionRoute: Equatable {
    case configured
    case local
    case tailcat

    var statusTitle: String {
        switch self {
        case .configured:
            return "Tailscale"
        case .local:
            return L10n.text("ui.direct_connection_to_this_machine")
        case .tailcat:
            return L10n.text("ui.tailcat_experiment")
        }
    }
}

/// 探测开始前的展示状态；探测被取消时原样放回，不把「没做完」写成「未连接」。
/// revision 与 hostScope 用来确认取消时状态仍归这次探测所有：期间 WebSocket 连上、别的探测
/// 下了结论或切换了电脑，都不能被这份旧快照覆盖。
struct ConnectionProbeSnapshot: Equatable {
    let status: ConnectionStatus
    let lastError: String?
    let revision: UInt64
    let hostScope: HostScope
}

struct PreparedHostLease: Equatable {
    let endpoint: String
    let installationID: String
    let profileTarget: PreparedConnectionProfileTarget
    let profileRevision: UInt64?
    let tokenFingerprint: String
}

enum HostCredentialWriteReceipt: Sendable {
    case unchanged
    case inserted
    case replaced(previousToken: String)
    case repairing
}

enum HostCredentialRecoveryRequired: LocalizedError, Equatable {
    case blockedRead
    case rollbackFailed

    var errorDescription: String? { L10n.text("ui.need_to_re_pair") }
}

/// 只记录档案是否存在未完成的凭据写入，不在偏好设置中保存任何凭据。
/// 进程意外退出或回滚被拒绝时，旧档案不能搭配候选凭据使用。
struct PendingHostCredential {
    private let key: String
    private let defaults: UserDefaults

    init(_ profileID: String, in defaults: UserDefaults) {
        self.key = "hostCredential.pending.v1." + profileID
        self.defaults = defaults
    }

    var isPending: Bool { defaults.object(forKey: key) != nil }
    func begin() { defaults.set(NSNumber(value: true), forKey: key) }
    func finish() { defaults.removeObject(forKey: key) }
}

enum HostConnectionEndpointPolicy {
    static var prefersLocalConnectionByDefault: Bool {
#if targetEnvironment(macCatalyst)
        true
#else
        false
#endif
    }

    /// Catalyst 未签名开发包维持既有 loopback 降级；Simulator 仅在 Debug 构建启用，
    /// 确保 TestFlight / App Store 包始终要求可用的系统 Keychain。
    static var allowsDevelopmentEphemeralCredentialFallback: Bool {
#if targetEnvironment(macCatalyst)
        true
#elseif DEBUG && targetEnvironment(simulator)
        true
#else
        false
#endif
    }

    static func isEligibleEphemeralCredentialEndpoint(_ endpoint: String) -> Bool {
        if isLoopbackEndpoint(endpoint) {
            return true
        }
#if DEBUG && targetEnvironment(simulator)
        // Simulator 无法直接访问宿主机 loopback；只放行传输策略已经确认的私网 HTTP，
        // 公网 HTTPS 即使 Keychain 缺 entitlement 也必须失败，避免扩大凭据驻留范围。
        return EndpointTransportPolicy.assess(endpoint).status == .allowedPrivateHTTP
#else
        return false
#endif
    }

    static func isLoopbackEndpoint(_ endpoint: String) -> Bool {
        guard let host = URLComponents(string: endpoint)?.host?.lowercased() else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }
}

/// Keychain 访问串行化到独立 actor。主线程只提交/接收短字符串，不直接参与非当前主机探活的读取。
actor HostCredentialVault {
    private let tokenStore: TokenStore
    private let defaults: UserDefaults
    private var memoryTokens: [String: String] = [:]

    init(tokenStore: TokenStore, defaults: UserDefaults) {
        self.tokenStore = tokenStore
        self.defaults = defaults
    }

    func token(for profileID: String) throws -> String {
        guard !PendingHostCredential(profileID, in: defaults).isPending else {
            throw HostCredentialRecoveryRequired.blockedRead
        }
        if let cached = memoryTokens[profileID] {
            return cached
        }
        let token = try tokenStore.load(profileID: profileID)
        memoryTokens[profileID] = token
        return token
    }

    func legacyToken() throws -> String {
        try tokenStore.loadLegacy()
    }

    /// Keychain 写入与内存缓存必须由同一个 actor 串行提交，避免切换成功后
    /// 一个迟到的 remember/remove Task 把另一台 Mac 的凭据缓存覆盖掉。
    func save(
        _ token: String,
        for profileID: String,
        forcePersistence: Bool = false
    ) throws -> HostCredentialWriteReceipt {
        let pending = PendingHostCredential(profileID, in: defaults)
        if pending.isPending {
            // 已隔离的值不能作为旧凭据恢复。只有重新验证且元数据提交后才恢复读取。
            try tokenStore.save(token, profileID: profileID)
            memoryTokens[profileID] = token
            return .repairing
        }
        if !forcePersistence, memoryTokens[profileID] == token {
            // 快速切换读取过目标 Profile 的 Token；未变化时无需再次触发 Keychain I/O。
            return .unchanged
        }
        let previousToken: String
        if !forcePersistence, let cached = memoryTokens[profileID] {
            previousToken = cached
        } else {
            // 临时开发档案转为持久连接时必须重新读取 Keychain，
            // 不能把仅存在于内存的 Token 误判为已经持久化。
            previousToken = try tokenStore.load(profileID: profileID)
        }
        if previousToken == token {
            memoryTokens[profileID] = token
            return .unchanged
        }
        pending.begin()
        do {
            try tokenStore.save(token, profileID: profileID)
        } catch {
            pending.finish()
            throw error
        }
        memoryTokens[profileID] = token
        return previousToken.isEmpty ? .inserted : .replaced(previousToken: previousToken)
    }

    /// 未签入 provisioning profile 的 Catalyst / Simulator Debug 包可能无法访问 Keychain。
    /// 受限本地验收连接只保留进程内凭据，重启后必须重新向 agentd 领取。
    func rememberInMemory(_ token: String, for profileID: String) -> HostCredentialWriteReceipt {
        guard let previousToken = memoryTokens.updateValue(token, forKey: profileID) else {
            return .inserted
        }
        return previousToken == token ? .unchanged : .replaced(previousToken: previousToken)
    }

    func rollbackMemory(_ receipt: HostCredentialWriteReceipt, profileID: String) {
        switch receipt {
        case .unchanged:
            return
        case .inserted, .repairing:
            memoryTokens.removeValue(forKey: profileID)
        case .replaced(let previousToken):
            memoryTokens[profileID] = previousToken
        }
    }

    func forgetMemory(profileID: String) {
        memoryTokens.removeValue(forKey: profileID)
    }

    func rollback(_ receipt: HostCredentialWriteReceipt, profileID: String) throws {
        switch receipt {
        case .unchanged:
            return
        case .repairing:
            memoryTokens.removeValue(forKey: profileID)
            return
        case .inserted:
            memoryTokens.removeValue(forKey: profileID)
            try tokenStore.delete(profileID: profileID, allowMissing: true)
        case .replaced(let previousToken):
            memoryTokens.removeValue(forKey: profileID)
            try tokenStore.save(previousToken, profileID: profileID)
            memoryTokens[profileID] = previousToken
        }
        PendingHostCredential(profileID, in: defaults).finish()
    }

    func delete(profileID: String, allowMissing: Bool = true) throws {
        try tokenStore.delete(profileID: profileID, allowMissing: allowMissing)
        memoryTokens.removeValue(forKey: profileID)
        PendingHostCredential(profileID, in: defaults).finish()
    }

    func deleteLegacy(allowMissing: Bool = true) throws {
        try tokenStore.delete(allowMissing: allowMissing)
    }

    func clearMemory() {
        memoryTokens.removeAll(keepingCapacity: false)
    }
}

@MainActor
final class PreparedHostContext {
    let lease: PreparedHostLease
    let expiresAt: Date
    let agyFailureMessage: String?

    private var runtimeBundle: AppServerRuntimeBundle?
    private var expirationTask: Task<Void, Never>?

    init(
        lease: PreparedHostLease,
        runtimeBundle: AppServerRuntimeBundle,
        expiresAt: Date,
        agyFailureMessage: String? = nil
    ) {
        self.lease = lease
        self.agyFailureMessage = agyFailureMessage
        self.runtimeBundle = runtimeBundle
        self.expiresAt = expiresAt
        // Task 强持有 context 到 deadline；即使调用方直接丢弃 PreparedConnectionSettings，
        // 候选 Runtime 也会在 8 秒内显式 shutdown，而不是只依赖 deinit。
        expirationTask = Task { [self] in
            let delay = max(0, expiresAt.timeIntervalSinceNow)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await discard()
        }
    }

    deinit {
        expirationTask?.cancel()
    }

    func validatedRuntimeBundle(
        matching expectedLease: PreparedHostLease,
        now: Date = Date()
    ) throws -> AppServerRuntimeBundle {
        guard now <= expiresAt else {
            throw ConnectionProfileError.preparedContextExpired
        }
        guard lease == expectedLease else {
            throw ConnectionProfileError.preparedContextMismatch
        }
        guard let runtimeBundle else {
            throw ConnectionProfileError.preparedContextConsumed
        }
        return runtimeBundle
    }

    func markConsumed() {
        expirationTask?.cancel()
        expirationTask = nil
        runtimeBundle = nil
    }

    func discard() async {
        guard let runtimeBundle else {
            return
        }
        expirationTask?.cancel()
        expirationTask = nil
        self.runtimeBundle = nil
        await runtimeBundle.shutdownForHostSwitch()
    }
}

struct HostProbeDescriptor {
    let profileID: String
    let profileRevision: UInt64
    let endpoints: [String]
    let token: String
    let expectedInstallationID: String?

    var endpoint: String {
        endpoints.first ?? ""
    }
}

enum HostSwitchSignpost {
    private static let log = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "com.gaixianggeng.mimi",
        category: "HostSwitch"
    )

    static func event(_ name: StaticString) {
        os_signpost(.event, log: log, name: name)
    }

    static func begin(_ name: StaticString) {
        os_signpost(.begin, log: log, name: name)
    }

    static func begin(_ name: StaticString, metadata: String) {
        os_signpost(.begin, log: log, name: name, "%{public}@", metadata as NSString)
    }

    static func end(_ name: StaticString) {
        os_signpost(.end, log: log, name: name)
    }

    static func end(_ name: StaticString, metadata: String) {
        os_signpost(.end, log: log, name: name, "%{public}@", metadata as NSString)
    }
}

/// 按连接类型给出失败原因与下一步操作（#349）。
///
/// 底层 `URLError` 或网关握手失败只表达可达性事实；这里结合本次连接尝试或当前档案的
/// `ConnectionProfileRoute` 给出对应连接方式的排查提示，避免局域网或中转连接失败时
/// 误导用户去检查 Tailscale，同时在连接类型未知时给出条件式提示。
@MainActor
enum ConnectionFailureGuidance {
    private static let reachabilityURLErrorCodes: [URLError.Code] = [
        .timedOut,
        .cannotConnectToHost,
        .cannotFindHost,
        .dnsLookupFailed,
        .networkConnectionLost,
        .notConnectedToInternet,
        .internationalRoamingOff,
        .callIsActive,
        .dataNotAllowed,
        .resourceUnavailable,
        .cannotLoadFromNetwork,
    ]

    static func reachabilityGuidance(
        for route: ConnectionProfileRoute?,
        tailcatExperimentEnabled: Bool = false,
        hasActiveMimiEntitlement: Bool = false
    ) -> String {
        switch route {
        case .lan:
            return hasActiveMimiEntitlement
                ? L10n.text("ui.connection_failure_guidance_lan_with_mimi")
                : L10n.text("ui.connection_failure_guidance_lan")
        case .tailscale:
            return L10n.text("ui.the_current_device_cannot_find_this_mac_at")
        case .managedTailcat:
            return L10n.text("ui.connection_failure_guidance_managed_tailcat")
        case .customTailcat:
            return L10n.text("ui.connection_failure_guidance_custom_tailcat")
        case .https:
            return L10n.text("ui.connection_failure_guidance_https")
        case nil:
            if tailcatExperimentEnabled {
                return L10n.text("ui.please_check_mac_assistant_and_network_connections")
            }
            return L10n.text("ui.connection_conditional_tailscale_guidance")
        }
    }

    /// 切换电脑失败时的可达性指引：方式未记录时给通用提示，不回落到同时列局域网和 Tailscale 的条件指引。
    static func hostSwitchReachabilityGuidance(
        for route: ConnectionProfileRoute?,
        hasActiveMimiEntitlement: Bool = false
    ) -> String {
        guard let route else {
            return L10n.text("ui.please_check_mac_assistant_and_network_connections")
        }
        return reachabilityGuidance(
            for: route,
            tailcatExperimentEnabled: false,
            hasActiveMimiEntitlement: hasActiveMimiEntitlement
        )
    }

    static func savedCredentialsLoadFailureGuidance(
        for route: ConnectionProfileRoute?,
        tailcatExperimentEnabled: Bool = false
    ) -> String {
        switch route {
        case .lan:
            return L10n.text("ui.connection_credentials_saved_load_failed_lan")
        case .managedTailcat, .customTailcat:
            return L10n.text("ui.connection_credentials_saved_load_failed_tailcat")
        case .https:
            return L10n.text("ui.connection_credentials_saved_load_failed_https")
        case .tailscale:
            return L10n.text("ui.the_connection_credentials_have_been_saved_safely_but")
        case nil:
            if tailcatExperimentEnabled {
                return L10n.text("ui.connection_credentials_saved_load_failed_tailcat")
            }
            return L10n.text("ui.the_connection_credentials_have_been_saved_safely_but")
        }
    }

    static func isReachabilityFailure(_ error: Error) -> Bool {
        if isCancellationError(error) || isCredentialInvalidatingError(error) {
            return false
        }
        if let connectionError = error as? CodexAppServerConnectionError {
            switch connectionError {
            case .disconnected, .timeout:
                return true
            case .transport(let underlying):
                return isReachabilityFailure(underlying)
            default:
                return false
            }
        }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else {
            return false
        }
        return reachabilityURLErrorCodes.contains(URLError.Code(rawValue: nsError.code))
    }

    static func isReachabilityFailureMessage(_ raw: String) -> Bool {
        let reachabilityGuidanceKeys = [
            "ui.connection_failure_guidance_lan",
            "ui.connection_failure_guidance_lan_with_mimi",
            "ui.the_current_device_cannot_find_this_mac_at",
            "ui.connection_failure_guidance_managed_tailcat",
            "ui.connection_failure_guidance_custom_tailcat",
            "ui.connection_failure_guidance_https",
            "ui.connection_conditional_tailscale_guidance",
            "ui.please_check_mac_assistant_and_network_connections",
        ]
        if reachabilityGuidanceKeys.contains(where: { raw == L10n.text($0) }) {
            return true
        }
        if reachabilityURLErrorCodes.contains(where: {
            let localized = URLError($0).localizedDescription
            return !localized.isEmpty && (raw == localized || raw.contains(localized))
        }) {
            return true
        }
        let lowercased = raw.lowercased()
        let englishMarkers = [
            "timed out",
            "cannot connect",
            "could not connect",
            "could not be found",
            "cannot find host",
            "dns lookup",
            "network connection was lost",
            "appears to be offline",
            "not connected to the internet",
            "no route to host",
            "connection refused",
            "network is unreachable",
        ]
        if englishMarkers.contains(where: lowercased.contains) {
            return true
        }
        return raw.contains("无法连接") || raw.contains("超时")
    }

    static func isSavedCredentialsLoadFailureMessage(_ raw: String) -> Bool {
        let keys = [
            "ui.the_connection_credentials_have_been_saved_safely_but",
            "ui.connection_credentials_saved_load_failed_lan",
            "ui.connection_credentials_saved_load_failed_tailcat",
            "ui.connection_credentials_saved_load_failed_https",
        ]
        return keys.contains(where: { raw == L10n.text($0) }) || raw.contains("连接凭据已安全保存")
    }

    static func message(
        for error: Error,
        route: ConnectionProfileRoute?,
        repairPlatform: HostPlatform? = nil,
        tailcatExperimentEnabled: Bool = false,
        hasActiveMimiEntitlement: Bool = false
    ) -> String {
        if let pairingError = error as? PairingOnboardingAPIError {
            if pairingError.code == "pair_ticket_expired", let repairPlatform {
                return repairPlatform.pairingQRCodeExpiredGuidance
            }
            return pairingError.userFacingMessage
        }
        if (error as? PairingLinkError) == .expired {
            return (repairPlatform ?? .unknown).pairingQRCodeExpiredGuidance
        }
        if error is PairingLinkError ||
            error is TailcatPairingError ||
            error is ConnectionProfileError ||
            error is ManagedConnectionDeviceStoreError ||
            error is ManagedConnectionDeviceAPIError {
            return error.localizedDescription
        }
        if isCredentialInvalidatingError(error) {
            return L10n.text("ui.this_device_has_not_been_verified_by_mac")
        }
        if isReachabilityFailure(error) {
            return reachabilityGuidance(
                for: route,
                tailcatExperimentEnabled: tailcatExperimentEnabled,
                hasActiveMimiEntitlement: hasActiveMimiEntitlement
            )
        }
        return friendlyMessage(
            from: error.localizedDescription,
            route: route,
            activeTermination: nil,
            tailcatExperimentEnabled: tailcatExperimentEnabled,
            hasActiveMimiEntitlement: hasActiveMimiEntitlement
        )
    }

    static func friendlyMessage(
        from raw: String,
        route: ConnectionProfileRoute?,
        activeTermination: ConnectionTerminationStatus? = nil,
        tailcatExperimentEnabled: Bool = false,
        hasActiveMimiEntitlement: Bool = false
    ) -> String {
        if let activeTermination {
            return activeTermination.message
        }
        if isSavedCredentialsLoadFailureMessage(raw) {
            return savedCredentialsLoadFailureGuidance(
                for: route,
                tailcatExperimentEnabled: tailcatExperimentEnabled
            )
        }
        if isPreservedUserFacingMessage(raw) {
            return raw
        }
        let lowercased = raw.lowercased()
        if lowercased.contains("expired") || raw.contains("过期") {
            return HostPlatform.unknown.pairingQRCodeExpiredGuidance
        }
        if InitialConnectionErrorClassifier.isCredentialRejection(raw) {
            return L10n.text("ui.this_device_has_not_been_verified_by_mac")
        }
        if isReachabilityFailureMessage(raw) {
            return reachabilityGuidance(
                for: route,
                tailcatExperimentEnabled: tailcatExperimentEnabled,
                hasActiveMimiEntitlement: hasActiveMimiEntitlement
            )
        }
        if raw.contains("连接链接缺少访问码") {
            return L10n.text("ui.the_connection_link_is_missing_the_access_code")
        }
        if raw.contains("连接链接缺少地址") {
            return L10n.text("ui.the_link_is_missing_an_address")
        }
        if raw.contains("连接地址格式无效") {
            return L10n.text("ui.the_connection_address_format_is_invalid")
        }
        if raw.contains("连接地址") || raw.contains("连接链接") {
            return L10n.text("ui.invalid_connection_link")
        }
        return L10n.text("ui.the_connection_was_not_completed_please_confirm_that")
    }

    /// 面向设备卡片的分阶段归因：区分本机无网/代理干扰、中转不可达、电脑无响应与电脑端服务异常，
    /// 避免把所有失败都折叠成笼统的“连接凭据已安全保存”或通用网络错误。
    static func diagnosis(
        from raw: String,
        route: ConnectionProfileRoute?,
        activeTermination: ConnectionTerminationStatus? = nil,
        tailcatExperimentEnabled: Bool = false,
        hasActiveMimiEntitlement: Bool = false,
        latestTailcatFailure: TailcatConnectionFailure? = nil,
        networkEnvironment: TailcatNetworkEnvironment? = nil
    ) -> ConnectionFailureDiagnosis {
        let fallbackMessage = friendlyMessage(
            from: raw,
            route: route,
            activeTermination: activeTermination,
            tailcatExperimentEnabled: tailcatExperimentEnabled,
            hasActiveMimiEntitlement: hasActiveMimiEntitlement
        )
        guard activeTermination == nil else {
            return ConnectionFailureDiagnosis(summary: fallbackMessage, steps: [])
        }
        let lowercased = raw.lowercased()
        if isPreservedUserFacingMessage(raw)
            || lowercased.contains("expired")
            || raw.contains("过期")
            || InitialConnectionErrorClassifier.isCredentialRejection(raw) {
            return ConnectionFailureDiagnosis(summary: fallbackMessage, steps: [])
        }

        let isTailcatRoute = route?.usesTailcat == true || tailcatExperimentEnabled
        let vpnOrProxy = latestTailcatFailure?.vpnOrProxyActive
            ?? networkEnvironment?.vpnOrProxyActive
            ?? false
        let cause = resolvedDiagnosisCause(
            raw: raw,
            isTailcatRoute: isTailcatRoute,
            latestTailcatFailure: latestTailcatFailure,
            networkEnvironment: networkEnvironment
        )

        switch cause {
        case .noNetwork:
            return ConnectionFailureDiagnosis(
                summary: L10n.text("ui.connection_diagnosis_no_network"),
                steps: isTailcatRoute
                    ? makeTailcatCheckSteps(
                        device: (L10n.text("ui.connection_check_detail_offline"), .failed),
                        relay: (L10n.text("ui.connection_check_detail_not_reached"), .unknown),
                        computer: (L10n.text("ui.connection_check_detail_not_reached"), .unknown)
                    )
                    : []
            )
        case .relayUnreachable where isTailcatRoute:
            let summary = vpnOrProxy
                ? L10n.text("ui.connection_diagnosis_relay_unreachable_vpn_proxy")
                : L10n.text("ui.connection_diagnosis_relay_unreachable")
            let deviceStep: (String, ConnectionFailureCheckStep.Status) = vpnOrProxy
                ? (L10n.text("ui.connection_check_detail_vpn_proxy"), .warning)
                : (L10n.text("ui.connection_check_detail_online"), .ok)
            return ConnectionFailureDiagnosis(
                summary: summary,
                steps: makeTailcatCheckSteps(
                    device: deviceStep,
                    relay: (L10n.text("ui.connection_check_detail_unreachable"), .failed),
                    computer: (L10n.text("ui.connection_check_detail_not_reached"), .unknown)
                )
            )
        case .peerUnreachable where isTailcatRoute:
            let deviceStep: (String, ConnectionFailureCheckStep.Status) = vpnOrProxy
                ? (L10n.text("ui.connection_check_detail_vpn_proxy"), .ok)
                : (L10n.text("ui.connection_check_detail_online"), .ok)
            return ConnectionFailureDiagnosis(
                summary: L10n.text("ui.connection_diagnosis_peer_unreachable"),
                steps: makeTailcatCheckSteps(
                    device: deviceStep,
                    relay: (L10n.text("ui.connection_check_detail_connected"), .ok),
                    computer: (L10n.text("ui.connection_check_detail_unresponsive"), .failed)
                )
            )
        case .hostServiceUnavailable where isTailcatRoute:
            return ConnectionFailureDiagnosis(
                summary: L10n.text("ui.connection_diagnosis_host_service_unavailable"),
                steps: makeTailcatCheckSteps(
                    device: (L10n.text("ui.connection_check_detail_online"), .ok),
                    relay: (L10n.text("ui.connection_check_detail_connected"), .ok),
                    computer: (L10n.text("ui.connection_check_detail_service_error"), .failed)
                )
            )
        default:
            return ConnectionFailureDiagnosis(summary: fallbackMessage, steps: [])
        }
    }

    private static func resolvedDiagnosisCause(
        raw: String,
        isTailcatRoute: Bool,
        latestTailcatFailure: TailcatConnectionFailure?,
        networkEnvironment: TailcatNetworkEnvironment?
    ) -> TailcatConnectionFailure.Cause {
        if let networkEnvironment, networkEnvironment.kind == .none {
            return .noNetwork
        }
        if let failure = latestTailcatFailure {
            let failureCause = failure.resolvedCause
            if failureCause != .unknown {
                return failureCause
            }
        }
        guard isTailcatRoute else { return .unknown }
        let lowercased = raw.lowercased()
        if lowercased.contains("relay_unreachable") {
            return .relayUnreachable
        }
        if lowercased.contains("peer_unreachable") {
            return .peerUnreachable
        }
        return .unknown
    }

    private static func makeTailcatCheckSteps(
        device: (String, ConnectionFailureCheckStep.Status),
        relay: (String, ConnectionFailureCheckStep.Status),
        computer: (String, ConnectionFailureCheckStep.Status)
    ) -> [ConnectionFailureCheckStep] {
        [
            ConnectionFailureCheckStep(
                id: "device",
                label: L10n.text("ui.connection_check_step_device_network"),
                detail: device.0,
                status: device.1
            ),
            ConnectionFailureCheckStep(
                id: "relay",
                label: L10n.text("ui.connection_check_step_relay_service"),
                detail: relay.0,
                status: relay.1
            ),
            ConnectionFailureCheckStep(
                id: "computer",
                label: L10n.text("ui.connection_check_step_computer"),
                detail: computer.0,
                status: computer.1
            ),
        ]
    }

    private static func isPreservedUserFacingMessage(_ raw: String) -> Bool {
        if PairingErrorMapper.isUserFacingMessage(raw) ||
            HostPlatform.isPairingQRCodeExpiredGuidance(raw) ||
            TailcatPairingError.isUserFacingMessage(raw) ||
            ConnectionProfileError.isUserFacingMessage(raw) {
            return true
        }
        let localizedKeys = [
            "ui.clipboard_does_not_contain_connection_info",
            "ui.invalid_connection_link",
            "ui.the_connection_link_is_missing_the_access_code",
            "ui.the_link_is_missing_an_address",
            "ui.the_connection_address_format_is_invalid",
            "ui.the_connection_address_is_invalid_please_enter_the",
            "ui.tailcat_pairing_address_missing",
            "ui.the_current_mac_has_changed_please_try_again",
            "ui.the_native_assistant_was_detected_but_the_automatic",
            "ui.the_code_scan_has_been_cancelled_please_scan",
            "ui.this_device_has_not_been_verified_by_mac",
        ]
        return localizedKeys.contains(where: { raw == L10n.text($0) }) || raw.contains("Endpoint")
    }
}

/// 切换电脑及设备连接方式展示的统一方式分类与唯一命名入口。
/// Tailcat 只有在使用 Mimi 自己的中转服务时才叫 Mimi 中转，其余 Tailcat 一律叫内置连接。
enum InitialConnectionErrorClassifier {
    static func isCredentialRejection(_ raw: String) -> Bool {
        let lowercased = raw.lowercased()
        if lowercased.contains("unauthorized") {
            return true
        }
        // 401 必须是独立状态码；Keychain 的 -34018 等 OSStatus 不能被子串误判为鉴权失败。
        return raw.range(
            of: #"(^|\D)401(\D|$)"#,
            options: .regularExpression
        ) != nil
    }
}

enum ConnectionQRCodeScanIntent: Equatable, Identifiable {
    case initialConnection
    case addConnectionProfile
    case repairCurrentProfile(expectedProfileID: String)

    var id: String {
        switch self {
        case .initialConnection:
            return "initialConnection"
        case .addConnectionProfile:
            return "addConnectionProfile"
        case .repairCurrentProfile(let expectedProfileID):
            return "repairCurrentProfile:\(expectedProfileID)"
        }
    }

    var addsConnectionProfile: Bool {
        self == .addConnectionProfile
    }

    var isRepair: Bool {
        if case .repairCurrentProfile = self { return true }
        return false
    }

    func isValid(activeProfileID: String?) -> Bool {
        switch self {
        case .initialConnection:
            return activeProfileID == nil
        case .addConnectionProfile:
            return true
        case .repairCurrentProfile(let expectedProfileID):
            return activeProfileID == expectedProfileID
        }
    }
}

enum HostSwitchConnectionMethod: Equatable, Hashable {
    case lan
    case tailscale
    case mimiRelay
    case builtIn
    case https
    case local
    case unknown

    var displayTitle: String {
        switch self {
        case .lan:
            return L10n.text("ui.local_network")
        case .tailscale:
            return "Tailscale"
        case .mimiRelay:
            return L10n.text("ui.managed_subscription_title")
        case .builtIn:
            return L10n.text("ui.relay_builtin")
        case .https:
            return "HTTPS"
        case .local:
            return L10n.text("ui.direct_connection_to_this_machine")
        case .unknown:
            return L10n.text("ui.host_switch_method_not_recorded")
        }
    }

    init(route: ConnectionProfileRoute?) {
        switch route {
        case .lan:
            self = .lan
        case .tailscale:
            self = .tailscale
        case .managedTailcat:
            self = .mimiRelay
        case .customTailcat:
            self = .builtIn
        case .https:
            self = .https
        case nil:
            self = .unknown
        }
    }

    init(preparedRoute: PreparedConnectionRoute, activeEndpoint: String? = nil) {
        if !preparedRoute.usesTailcat,
           let activeEndpoint,
           Self.isDirectLoopbackEndpoint(activeEndpoint) {
            self = .local
            return
        }
        self.init(route: preparedRoute.profileRoute)
    }

    static func forHostSwitch(profile: ConnectionProfile?) -> HostSwitchConnectionMethod {
        guard let profile else { return .unknown }
        if !profile.connectionRoute.usesTailcat,
           isDirectLoopbackEndpoint(profile.preferredEndpoint) {
            return .local
        }
        return HostSwitchConnectionMethod(route: profile.routeForHostSwitch)
    }

    /// 仅用于切换提示的直连分类。调用方先根据路由排除 Tailcat 的本机代理。
    static func isDirectLoopbackEndpoint(_ endpoint: String) -> Bool {
        let assessment = EndpointTransportPolicy.assess(endpoint)
        guard assessment.isAllowed, let host = assessment.host else { return false }
        return host == "localhost"
            || IPv4Address(host)?.rawValue.first == 127
            || IPv6Address(host)?.isLoopback == true
    }
}

/// 切换前正在使用的上一台电脑及其生效连接方式。
struct HostSwitchPreviousHost: Equatable {
    let profileID: String
    let displayName: String
    let method: HostSwitchConnectionMethod

    var qualifiedSpokenName: String?
    var qualifiedMethodTitle: String?

    var methodTitle: String { qualifiedMethodTitle ?? method.displayTitle }

    var spokenName: String { qualifiedSpokenName ?? displayName }

    func resolvingDisplayName(in names: ConnectionProfileDisplayNames) -> Self {
        // 中转临时回退后，实际线路可能和另一台同名电脑的存档线路相同。
        let spoken = names.spokenNameIfAmbiguous(for: profileID, alongside: method)
        let title = spoken == nil ? names[profileID] : names.standaloneName(for: profileID)
        guard let title else { return self }
        let route = names.previousMethodTitle(for: profileID, name: title, method: method)
        return Self(
            profileID: profileID,
            displayName: title,
            method: method,
            qualifiedSpokenName: spoken,
            qualifiedMethodTitle: route == method.displayTitle ? nil : route
        )
    }
}

/// 切换电脑「这次 / 之前」两行摘要，toast、Alert 与设置页内联错误共用。
struct HostSwitchConnectionSummary: Equatable {
    let thisTimeMethod: HostSwitchConnectionMethod
    let thisTimeFailedToConnect: Bool
    let previous: HostSwitchPreviousHost?
    let previousStillConnected: Bool

    var thisTimeLine: String {
        let methodTitle = thisTimeMethod.displayTitle
        if thisTimeFailedToConnect && thisTimeMethod != .unknown {
            return L10n.format("ui.host_switch_attempt_failed", methodTitle)
        }
        return L10n.format("ui.host_switch_this_time", methodTitle)
    }

    var previousLine: String? {
        guard let previous else { return nil }
        if previousStillConnected {
            return L10n.format("ui.host_switch_before_still_connected", previous.displayName, previous.methodTitle)
        } else {
            return L10n.format("ui.host_switch_before", previous.displayName, previous.methodTitle)
        }
    }

    var lines: [String] {
        [thisTimeLine, previousLine].compactMap { $0 }
    }

    var twoLineText: String {
        lines.joined(separator: "\n")
    }

    /// 合并的 VoiceOver 朗读文案，避免把视觉分隔符「·」念出来。
    var accessibilityText: String {
        let methodTitle = thisTimeMethod.displayTitle
        let thisTimeSpoken: String
        if thisTimeFailedToConnect && thisTimeMethod != .unknown {
            thisTimeSpoken = L10n.format("ui.host_switch_a11y_this_time_failed", methodTitle)
        } else {
            thisTimeSpoken = L10n.format("ui.host_switch_a11y_this_time", methodTitle)
        }
        guard let previous else { return thisTimeSpoken }
        let beforeSpoken: String
        if previousStillConnected {
            beforeSpoken = L10n.format("ui.host_switch_a11y_before_still_connected", previous.spokenName, previous.methodTitle)
        } else {
            beforeSpoken = L10n.format("ui.host_switch_a11y_before", previous.spokenName, previous.methodTitle)
        }
        return L10n.format("ui.host_switch_a11y_pair", thisTimeSpoken, beforeSpoken)
    }
}

/// 切换电脑失败的结构化展示模型，菜单 Alert 与设备设置页内联错误共用同一套内容。
struct HostSwitchFailure: Equatable {
    let targetProfileID: String
    let targetName: String
    let summary: HostSwitchConnectionSummary
    private enum Guidance: Equatable {
        case targetIdentityMismatch
        case text(String)
    }

    private let detail: Guidance

    var guidance: String {
        switch detail {
        case .targetIdentityMismatch:
            return ConnectionProfileError.installationIdentityMismatch(profileName: targetName).localizedDescription
        case .text(let message):
            return message
        }
    }

    /// 提示显示期间也可能改名。只更新当前可见名称，保留切换时记录的实际线路和连接状态。
    func resolvingDisplayNames(in profiles: [ConnectionProfile]) -> Self {
        let names = ConnectionProfileDisplayNames(profiles)
        return Self(
            targetProfileID: targetProfileID,
            targetName: names.standaloneName(for: targetProfileID) ?? targetName,
            summary: HostSwitchConnectionSummary(
                thisTimeMethod: summary.thisTimeMethod,
                thisTimeFailedToConnect: summary.thisTimeFailedToConnect,
                previous: summary.previous?.resolvingDisplayName(in: names),
                previousStillConnected: summary.previousStillConnected
            ),
            detail: detail
        )
    }

    var title: String {
        L10n.format("ui.host_switch_failed_title", targetName)
    }

    var alertMessage: String {
        [summary.twoLineText, guidance].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    @MainActor
    static func make(
        targetProfileID: String,
        targetName: String,
        targetRoute: ConnectionProfileRoute?,
        targetMethod: HostSwitchConnectionMethod,
        error: Error,
        previous: HostSwitchPreviousHost?,
        previousStillConnected: Bool,
        hasActiveMimiEntitlement: Bool
    ) -> HostSwitchFailure {
        let isReachability = ConnectionFailureGuidance.isReachabilityFailure(error)
        let detail: Guidance
        if let profileError = error as? ConnectionProfileError, case .installationIdentityMismatch = profileError {
            // 身份不符指向本次目标。重复配对错误指向另一份档案，不能套用目标名称。
            detail = .targetIdentityMismatch
        } else if isReachability {
            detail = .text(ConnectionFailureGuidance.hostSwitchReachabilityGuidance(
                for: targetRoute,
                hasActiveMimiEntitlement: hasActiveMimiEntitlement
            ))
        } else {
            detail = .text(ConnectionFailureGuidance.message(
                for: error,
                route: targetRoute,
                tailcatExperimentEnabled: targetRoute?.usesTailcat == true,
                hasActiveMimiEntitlement: hasActiveMimiEntitlement
            ))
        }
        return HostSwitchFailure(
            targetProfileID: targetProfileID,
            targetName: targetName,
            summary: HostSwitchConnectionSummary(
                thisTimeMethod: targetMethod,
                thisTimeFailedToConnect: isReachability,
                previous: previous,
                previousStillConnected: previousStillConnected
            ),
            detail: detail
        )
    }
}
