import Foundation

@MainActor
final class AppStore: ObservableObject {
    static let connectionProfileDisplayNameLimit = 48

    private enum AutomaticSettingsConnectionTestState {
        case pending
        case running
        case completed
    }

    @Published var endpoint: String
    @Published private(set) var connectionProfiles: [ConnectionProfile]
    var deferredHostMetadata: [String: DeferredHostMetadata]?
    @Published private(set) var activeConnectionProfileID: String?
    @Published private(set) var connectionGeneration = 0
    @Published private(set) var activeHostState: ActiveHostState
    @Published private(set) var isCredentialMemorySuspended = false
    @Published private(set) var hasLoadedLocalHostState = false
    @Published private(set) var hasPendingKeychainRecovery = false
    @Published var token: String
    // 每次写入都递增，被取消的探测据此判断期间是否有更新的结论（见 AppStoreConnectionTesting）。
    @Published var connectionStatus: ConnectionStatus = .idle { didSet { connectionStatusRevision &+= 1 } }
    private(set) var connectionStatusRevision: UInt64 = 0
    var agyObservationRevision: UInt64 = 0
    var agySettledRevision: UInt64 = 0
    @Published var agyListFailure: AgyListObservation.Failure?
    @Published private(set) var connectionTermination: ConnectionTerminationStatus?
    @Published var lastError: String?
    @Published var lastConnectionTestDurationMillis: Int?
    @Published var lastConnectionTestReport: ConnectionTestReport?
    @Published var recentConnectionTestReports: [ConnectionTestReport] = []
    @Published private(set) var localAgentDetected = false
    @Published private(set) var activeConnectionRoute: ActiveConnectionRoute = .configured

    private let endpointKey = "agentd.endpoint"
    private static let profilesKey = "agentd.connectionProfiles.v2"
    private static let legacyProfilesKey = "agentd.connectionProfiles.v1"
    private static let activeProfileIDKey = "agentd.activeConnectionProfileID.v1"
    private let retiredFallbackEndpointKey = "agentd.fallbackEndpoint"
    private let retiredConnectionModeKey = "agentd.connectionMode"
    private let defaultEndpoint = "http://127.0.0.1:8787"
    private let localAgentEndpoint = "http://127.0.0.1:8787"
    private let maxConnectionTestReportHistory = 20
    private let defaults: UserDefaults
    private let tokenStore: TokenStore
    let credentialVault: HostCredentialVault
    private var isCommittingConnectionSettings = false
    private let routeProbeTimeout: TimeInterval
    private let prefersLocalConnection: Bool
    private let allowsEphemeralLocalCredentialFallback: Bool
    private let localAgentProbe: LocalAgentProbe
    private let localAgentPairingClaim: LocalAgentPairingClaim
    private let routeProbe: ConnectionRouteProbe
    private let routeVersionProbe: ConnectionRouteVersionProbe?
    private let agentAPISession: URLSession
    private let gatewayProbeTransportFactory: () -> CodexAppServerTransport
    /// 切换预热的候选 Bundle 使用的网关传输；nil 时走 Runtime 默认的 URLSession 传输。
    private let gatewayTransportFactory: (() -> CodexAppServerTransport)?
    private let hostSwitchPreparationTimeout: TimeInterval
    private let usesDefaultRouteProbe: Bool
    let hasExplicitRouteVersionProbe: Bool
    var ephemeralLocalProfileID: String?
    private var runningPreflight: ConnectionProbeScope?
    /// Tailcat 隧道已建好但请求仍失败时通知连接诊断；不参与连接决策。
    var onTailcatPreflightFailure: ((Error) -> Void)?
    private var automaticSettingsConnectionTestState: AutomaticSettingsConnectionTestState = .pending
    private var localAgentProbeTask: Task<Bool, Never>?
    var activeRouteEndpoint: String?
    var isTailcatExperimentModeEnabled = false
    var tailcatExperimentEndpoint: String?
    var verifiedTailcatRoute: (generation: Int, credential: String)?
    let memberIndex = MemberAttentionIndex()
    private(set) var activeRuntimeBundle: AppServerRuntimeBundle? {
        didSet {
            if oldValue !== activeRuntimeBundle {
                memberIndex.clear()
                needsCapabilityRefreshAfterDisconnect = false
                inFlightCapabilityRefreshTask?.cancel()
                inFlightCapabilityRefreshTask = nil
                if oldValue != nil { a2uiArtifactObserver?(.clearedAll) }
            }
            if let activeRuntimeBundle, activeRuntimeBundle !== oldValue {
                installMemberIndexObserver(on: activeRuntimeBundle)
                installSessionIndexObserver(on: activeRuntimeBundle)
                installA2UIArtifactObserver(on: activeRuntimeBundle)
                installCapabilityLifecycleHooks(on: activeRuntimeBundle)
            }
        }
    }
    private var activeRuntimeIdentity: String?
    let nativeHarnessFactory: HarnessSessionClientFactory
    /// 会话 → Runtime 路由按连接档案（Profile + Mac 安装身份）保留，同一档案的 bundle 重建沿用：
    /// 回后台清凭据也会丢弃 bundle，表若随之清空，回前台后 Claude 会话的请求会默认落到 Codex（#784）。
    /// 换档案就换一份新表，旧 bundle 的迟到写入只落在旧表里。
    private var runtimeRoutes = AppServerRuntimeRouteStore()
    private var runtimeRoutesHostKey: String?
    /// SessionStore 注入：Runtime 对没有被页面订阅的会话收到的权威快照（#683）。
    /// 只保存一份；bundle 换代（切主机、快速切换）时由 `activeRuntimeBundle` 的 didSet 重新挂上。
    var codexReceiptObserver: ((SessionID, CodexReadReceipt) -> Void)?
    var sessionIndexObserver: ((AgentSession) -> Void)? {
        didSet {
            if let activeRuntimeBundle {
                installSessionIndexObserver(on: activeRuntimeBundle)
            }
        }
    }
    var a2uiArtifactObserver: ((A2UIArtifactEvent) -> Void)? {
        didSet {
            if let activeRuntimeBundle { installA2UIArtifactObserver(on: activeRuntimeBundle) }
        }
    }
    private var credentialSuspensionTask: Task<Void, Never>?
    private(set) var credentialLifecycleGeneration: UInt64 = 0
    // 仅由 AppStoreCapabilities extension 使用，用 generation 拒绝迟到的协商响应。
    var capabilityNegotiationGeneration: UInt64 = 0
    var needsCapabilityRefreshAfterDisconnect = false
    var inFlightCapabilityRefreshTask: Task<Void, Never>?
    var versionProbeForCapabilities: ConnectionRouteVersionProbe? { routeVersionProbe }
    var capabilityRefreshURLSession: URLSession { agentAPISession }
    var shouldProbeCapabilitiesInBackground: Bool { usesDefaultRouteProbe || hasExplicitRouteVersionProbe }
#if DEBUG
    @Published private var debugWorkbenchBypassEnabled = false
    let debugLaunchConfiguration = DebugLaunchConfiguration.current()
#endif

    init(
        defaults: UserDefaults = .standard,
        tokenStore: TokenStore = TokenStore(),
        routeProbeTimeout: TimeInterval = 5,
        prefersLocalConnection: Bool? = nil,
        localAgentProbe: LocalAgentProbe? = nil,
        localAgentPairingClaim: LocalAgentPairingClaim? = nil,
        routeProbe: ConnectionRouteProbe? = nil,
        routeVersionProbe: ConnectionRouteVersionProbe? = nil,
        agentAPISession: URLSession = .shared,
        gatewayProbeTransportFactory: @escaping () -> CodexAppServerTransport = { URLSessionCodexAppServerTransport() },
        gatewayTransportFactory: (() -> CodexAppServerTransport)? = nil,
        hostSwitchPreparationTimeout: TimeInterval = 8,
        allowsEphemeralLocalCredentialFallback: Bool? = nil,
        nativeHarnessFactory: @escaping HarnessSessionClientFactory = HarnessSessionAPIClient.liveFactory
    ) {
        self.defaults = defaults
        self.tokenStore = tokenStore
        credentialVault = HostCredentialVault(tokenStore: tokenStore, defaults: defaults)
        self.routeProbeTimeout = routeProbeTimeout
        self.prefersLocalConnection =
            prefersLocalConnection ?? HostConnectionEndpointPolicy.prefersLocalConnectionByDefault
        self.allowsEphemeralLocalCredentialFallback =
            allowsEphemeralLocalCredentialFallback ??
                HostConnectionEndpointPolicy.allowsDevelopmentEphemeralCredentialFallback
        self.localAgentProbe = localAgentProbe ?? Self.defaultLocalAgentProbe
        self.localAgentPairingClaim = localAgentPairingClaim ?? Self.defaultLocalAgentPairingClaim
        self.agentAPISession = agentAPISession
        self.gatewayProbeTransportFactory = gatewayProbeTransportFactory
        self.gatewayTransportFactory = gatewayTransportFactory
        self.nativeHarnessFactory = nativeHarnessFactory
        self.hostSwitchPreparationTimeout = hostSwitchPreparationTimeout
        self.routeProbe = routeProbe ?? { endpoint, token, timeout in
            try await Self.defaultConnectionRouteProbe(
                endpoint: endpoint,
                token: token,
                timeout: timeout,
                session: agentAPISession,
                transportFactory: gatewayProbeTransportFactory
            )
        }
        usesDefaultRouteProbe = routeProbe == nil
        hasExplicitRouteVersionProbe = routeVersionProbe != nil
        self.routeVersionProbe = routeProbe == nil
            ? (routeVersionProbe ?? { endpoint, token, timeout in
                try await Self.defaultConnectionRouteVersionProbe(
                    endpoint: endpoint,
                    token: token,
                    timeout: timeout,
                    session: agentAPISession
                )
            })
            : routeVersionProbe

        let resolvedInitial = Self.resolveInitialHostCredentials(
            defaults: defaults,
            tokenStore: tokenStore,
            endpointKey: endpointKey,
            profilesKey: Self.profilesKey,
            legacyProfilesKey: Self.legacyProfilesKey,
            activeProfileIDKey: Self.activeProfileIDKey,
            defaultEndpoint: defaultEndpoint
        )
        var initialProfiles = resolvedInitial.profiles
        var initialActiveProfileID = resolvedInitial.activeProfileID
        var initialEndpoint = resolvedInitial.endpoint
        var initialToken = resolvedInitial.token
        let initialPendingKeychainRecovery = resolvedInitial.hasPendingKeychainRecovery
#if DEBUG
        // Debug 启动参数只影响本次内存态，避免把本地调试 token 写进 Keychain 或带进 Release 流程。
        if let debugEndpoint = debugLaunchConfiguration.endpoint,
           let normalizedEndpoint = try? Self.validatedEndpoint(debugEndpoint) {
            initialEndpoint = normalizedEndpoint
        }
        if let debugToken = debugLaunchConfiguration.token {
            initialToken = debugToken
        }
        if debugLaunchConfiguration.endpoint != nil || debugLaunchConfiguration.token != nil {
            initialActiveProfileID = nil
        }
        if let previewPlatform = debugLaunchConfiguration.hostPlatformPreview {
            let previewProfile = ConnectionProfile(
                id: "debug-platform-preview",
                displayName: L10n.format(
                    "ui.host_platform_preview_name",
                    previewPlatform.displayName ?? L10n.text("ui.unknown")
                ),
                endpoint: "http://127.0.0.1:8787",
                lastSuccessfulAt: Date(),
                installationID: "debug-platform-preview",
                hostPlatform: previewPlatform
            )
            initialProfiles = [
                previewProfile,
                ConnectionProfile(
                    id: "debug-platform-companion",
                    displayName: L10n.text("ui.another_host"),
                    endpoint: "http://127.0.0.1:8788",
                    lastSuccessfulAt: nil,
                    installationID: "debug-platform-companion",
                    hostPlatform: .unknown
                )
            ]
            initialActiveProfileID = previewProfile.id
            initialEndpoint = previewProfile.endpoint
            initialToken = ""
        }
        debugLaunchConfiguration.applyStoreScreenshotFixture(profiles: &initialProfiles, activeProfileID: &initialActiveProfileID, endpoint: &initialEndpoint, token: &initialToken)
#endif
        initialEndpoint = (try? Self.validatedEndpoint(initialEndpoint)) ?? defaultEndpoint
        self.endpoint = initialEndpoint
        self.token = initialToken
        connectionProfiles = initialProfiles
        activeConnectionProfileID = initialActiveProfileID
        let initialProfile = initialProfiles.first { $0.id == initialActiveProfileID }
        let initialProfileID = initialProfile?.id ?? initialActiveProfileID ?? "legacy"
        activeHostState = ActiveHostState(
            scope: HostScope(
                profileID: initialProfileID,
                installationID: initialProfile?.installationID ?? Self.unboundInstallationID(profileID: initialProfileID),
                generation: 0
            ),
            endpoint: initialEndpoint,
            displayName: initialProfile?.displayName ?? Self.defaultProfileDisplayName(endpoint: initialEndpoint),
            committedAt: Date(),
            capabilityNegotiation: .notNegotiated
        )
#if DEBUG
        debugWorkbenchBypassEnabled = debugLaunchConfiguration.opensWorkbenchWithoutPairing
        _ = debugLaunchConfiguration.applyStoreScreenshotConnectionState(to: self)
#endif
        // 当前客户端只保留一个 Tailscale 地址；网络直连、Peer Relay 与 DERP 切换统一交给 Tailscale。
        // 启动即清理旧公网备用地址，避免升级后继续保留已下线入口或敏感公网配置。
        defaults.removeObject(forKey: retiredFallbackEndpointKey)
        defaults.removeObject(forKey: retiredConnectionModeKey)
        hasPendingKeychainRecovery = initialPendingKeychainRecovery
        hasLoadedLocalHostState = true
    }

    /// 模式开关与代理端点分开保存。代理启动失败时仍保持 Tailcat-only，禁止隐式回退。
    func setTailcatExperimentModeEnabled(_ enabled: Bool) {
        guard enabled != isTailcatExperimentModeEnabled else { return }
        isTailcatExperimentModeEnabled = enabled
        connectionGeneration &+= 1
        resetDirectRuntime()
        if enabled {
            activeRouteEndpoint = tailcatExperimentEndpoint
            activeConnectionRoute = .tailcat
        } else {
            tailcatExperimentEndpoint = nil
            activeRouteEndpoint = nil
            activeConnectionRoute = .configured
        }
    }

    /// Tailcat 只覆盖本进程的网络路由，不修改当前连接档案及其 Tailscale 地址。
    func setTailcatExperimentEndpoint(_ nextEndpoint: String?) {
        let normalized = nextEndpoint.map(AgentAPIClient.normalizedEndpoint)
        guard normalized != tailcatExperimentEndpoint else { return }
        tailcatExperimentEndpoint = normalized
        connectionGeneration &+= 1
        resetDirectRuntime()
        if let normalized {
            activeRouteEndpoint = normalized
            activeConnectionRoute = .tailcat
        } else {
            activeRouteEndpoint = nil
            activeConnectionRoute = isTailcatExperimentModeEnabled ? .tailcat : .configured
        }
    }

    /// 只为主机选择器生成探活描述；Token 读取在独立 actor 中执行。
    /// await 返回后再次核对 revision，避免设置页编辑期间把旧凭据发向新地址。
    func hostProbeDescriptor(profileID: String) async throws -> HostProbeDescriptor {
        guard let profile = connectionProfiles.first(where: { $0.id == profileID }) else {
            throw ConnectionProfileError.notFound
        }
        let capturedRevision = profile.revision
        let token = try await credentialVault.token(for: profileID)
        guard let current = connectionProfiles.first(where: { $0.id == profileID }),
              current.revision == capturedRevision,
              current.endpoint == profile.endpoint else {
            throw CancellationError()
        }
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConnectionProfileError.missingToken
        }
        return HostProbeDescriptor(
            profileID: profile.id,
            profileRevision: profile.revision,
            endpoints: automaticProbeEndpoints(for: current),
            token: token,
            expectedInstallationID: profile.installationID
        )
    }

    /// 只在用户明确点击复制时读取目标 Profile 的 Keychain 凭据。
    /// await 返回后重新核对 revision，避免并发编辑时把旧 Token 与新地址拼成错误链接。
    func connectionTransferLink(
        profileID: String,
        issuedAt: Date = Date()
    ) async throws -> ConnectionTransferLink {
        guard let profile = connectionProfiles.first(where: { $0.id == profileID }) else {
            throw ConnectionProfileError.notFound
        }
        let capturedRevision = profile.revision
        let profileToken = try await credentialVault.token(for: profileID)
        guard let current = connectionProfiles.first(where: { $0.id == profileID }),
              current.revision == capturedRevision,
              current.endpoint == profile.endpoint else {
            throw CancellationError()
        }
        return try ConnectionTransferLink(
            endpoint: profile.endpoint,
            token: profileToken,
            issuedAt: issuedAt
        )
    }

    /// 进入后台时同时清空 Vault、公开内存 Token 与复用 Runtime。
    /// Profile 元数据仍在，回前台只恢复当前 Profile，不会触碰其它 Mac。
    func suspendCredentialsForBackground() {
#if DEBUG
        guard !debugLaunchConfiguration.seedsStoreScreenshotUI else { return }
#endif
        guard !hasNoConfiguredHost else { return }
        if let activeConnectionProfileID,
           activeConnectionProfileID == ephemeralLocalProfileID {
            // 开发包没有可恢复的 Keychain 项；后台保留本进程短期凭据，
            // 进程退出后自然清空，下一次启动必须重新向 agentd 领取。
            return
        }
        credentialLifecycleGeneration &+= 1
        if connectionProfiles.isEmpty,
           !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 旧单连接在退后台清空内存 Token 后，仍保留 Keychain 恢复路径，避免误跳无主机空态。
            hasPendingKeychainRecovery = true
        }
        // 先标记“临时挂起”再清空 Token，让根视图继续保留当前会话；
        // 否则 SwiftUI 会把短暂的空 Token 误判成从未配对并切到初始设置页。
        isCredentialMemorySuspended = true
        let runtimeBundle = activeRuntimeBundle
        activeRuntimeBundle = nil
        activeRuntimeIdentity = nil
        token = ""
        let vault = credentialVault
        credentialSuspensionTask = Task {
            await vault.clearMemory()
            await runtimeBundle?.shutdownForHostSwitch()
        }
    }

    /// SessionStore 恢复任何 REST/WS 之前先取回当前 Profile Token，避免后台清理后
    /// 使用空凭据触发一次无意义的 401 或创建半初始化 Runtime。
    func restoreCredentialsForForeground(expectedLifecycleGeneration: UInt64? = nil) async throws {
#if DEBUG
        if debugLaunchConfiguration.restoreStoreScreenshotCredentials(token: &token, isCredentialMemorySuspended: &isCredentialMemorySuspended, connectionStatus: &connectionStatus, lastError: &lastError) { return }
#endif
        try Task.checkCancellation()
        let scope = ForegroundCredentialRestoreScope(self, expectedLifecycleGeneration: expectedLifecycleGeneration)
        guard scope.isCurrent(self) else { throw CancellationError() }
        let suspensionTask = credentialSuspensionTask
        await suspensionTask?.value
        guard !Task.isCancelled, scope.isCurrent(self) else { throw CancellationError() }
        credentialSuspensionTask = nil
        guard let profileID = activeConnectionProfileID,
              connectionProfiles.contains(where: { $0.id == profileID }) else {
            guard connectionProfiles.isEmpty, hasPendingKeychainRecovery else {
                isCredentialMemorySuspended = false
                return
            }
            do {
                let restoredLegacyToken = try await credentialVault.legacyToken()
                guard !Task.isCancelled, scope.isCurrent(self), connectionProfiles.isEmpty else {
                    throw CancellationError()
                }
                let trimmedLegacy = restoredLegacyToken.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedLegacy.isEmpty {
                    token = restoredLegacyToken
                }
                // Keychain 已可读（无论恢复出旧凭据还是确认无旧凭据），结束本次待恢复标记。
                hasPendingKeychainRecovery = false
                isCredentialMemorySuspended = false
            } catch {
                let disposition = scope.failureDisposition(error, for: self)
                guard disposition != .cancelled else { throw CancellationError() }
                isCredentialMemorySuspended = false
                if disposition == .deferred || (error as? TokenStoreError)?.isMissingEntitlement == true {
                    hasPendingKeychainRecovery = disposition == .deferred
                }
                throw error
            }
            return
        }
        do {
            let restoredToken = try await credentialVault.token(for: profileID)
            guard !restoredToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ConnectionProfileError.missingToken
            }
            // await 期间若再次进入后台、取消恢复或切换连接，旧 Token 不得重新出现在内存中。
            guard !Task.isCancelled, scope.isCurrent(self) else {
                throw CancellationError()
            }
            token = restoredToken
            hasPendingKeychainRecovery = false
            isCredentialMemorySuspended = false
        } catch {
            // 已退役的恢复保留挂起状态。仍在前台的读取取消保留重试入口，让用户可以换电脑。
            guard scope.failureDisposition(error, for: self) != .cancelled else { throw CancellationError() }
            isCredentialMemorySuspended = false
            if (error as? TokenStoreError)?.isMissingEntitlement != true {
                hasPendingKeychainRecovery = true
            }
            throw error
        }
    }

    var requiresRePairing: Bool {
        connectionTermination == .credentialsInvalid
    }

    func markCredentialsInvalid() {
        let termination = ConnectionTerminationStatus.credentialsInvalid
        connectionTermination = termination
        connectionStatus = .failed(termination.message)
        lastError = termination.message
    }

    var canEnterWorkbench: Bool {
        if isConfigured {
            return true
        }
        // 后台主动清空的只是敏感内存，不代表配对关系失效。保留根工作台可让
        // App 切换器继续显示离开前的会话，同时不把 Token 留在内存或继续联网。
        if isCredentialMemorySuspended,
           (activeConnectionProfile != nil || hasPendingKeychainRecovery),
           !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
#if DEBUG
        return debugWorkbenchBypassEnabled
#else
        return false
#endif
    }

#if DEBUG
    func enterDebugWorkbenchWithoutPairing() {
        debugWorkbenchBypassEnabled = true
    }

    var shouldSeedDebugWorkbenchUI: Bool {
        debugLaunchConfiguration.seedsWorkbenchUI
    }

    var shouldSeedDebugQueuedTurnsUI: Bool {
        debugLaunchConfiguration.seedsQueuedTurnsUI
    }

    var shouldSeedDebugMCPApprovalUI: Bool {
        debugLaunchConfiguration.seedsMCPApprovalUI
    }

    var shouldSeedDebugHistoryUnreadUI: Bool {
        debugLaunchConfiguration.seedsHistoryUnreadUI
    }

    var shouldSeedDebugQuietSidebarUI: Bool {
        debugLaunchConfiguration.seedsQuietSidebarUI
    }
    // TODO(工作区行样式评审): A/B/C 定稿后连同 DebugLaunchConfiguration 里的两个字段一起删除。
    var shouldSeedDebugDenseWorkspaceUI: Bool { debugLaunchConfiguration.seedsDenseWorkspaceUI }
#endif

    func client() throws -> AgentAPIClient {
        guard authenticatedCredentialFingerprint != nil else {
            throw CancellationError()
        }
        let endpoint = try Self.validatedEndpoint(connectionEndpoint)
        return AgentAPIClient(endpoint: endpoint, token: token)
    }

    func makeSessionStoreAPIClient() throws -> any SessionStoreAPIClient {
        guard authenticatedCredentialFingerprint != nil else {
            throw CancellationError()
        }
        let endpoint = try Self.validatedEndpoint(connectionEndpoint)
        return CodexAppServerRuntimeRoutingSessionAPIClient(bundle: runtimeBundle(endpoint: endpoint, token: token))
    }

    func makeSessionWebSocketClient() -> any SessionWebSocketClient {
        MultiRuntimeSessionWebSocketClient(bundle: runtimeBundle(
            endpoint: AgentAPIClient.normalizedEndpoint(connectionEndpoint),
            token: token
        ))
    }

    func makeSessionWebSocketClient(for session: AgentSession) -> any SessionWebSocketClient {
        let bundle = runtimeBundle(
            endpoint: AgentAPIClient.normalizedEndpoint(connectionEndpoint),
            token: token
        )
        bundle.routes.remember(session)
        return MultiRuntimeSessionWebSocketClient(bundle: bundle)
    }

    func replaceCapabilityNegotiation(
        _ negotiation: HostCapabilityNegotiation,
        preserving state: ActiveHostState,
        syncRuntimes: Bool = true
    ) {
        activeHostState = state.replacingCapabilityNegotiation(with: negotiation)
        if syncRuntimes {
            activeRuntimeBundle?.setAllowsA2UIArtifact(allowsA2UIArtifact)
        }
    }

    func needsCredentialRepair(for profileID: String) -> Bool {
        PendingHostCredential(profileID, in: defaults).isPending
    }

    func prepareConnectionSettings(
        endpoint: String,
        token: String,
        selection: ConnectionProfileSelection = .specified(.currentOrNew(displayName: nil)),
        tailscaleDNSName: String? = nil,
        tailscaleDeviceName: String? = nil,
        hostDeviceName: String? = nil,
        adoptsHostDeviceName: Bool = true,
        preparationTimeout: TimeInterval? = nil
    ) async throws -> PreparedConnectionSettings {
        if selection.requiresVerifiedTarget, token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PairingLinkError.missingToken
        }
        let normalizedEndpoint = try Self.validatedEndpoint(endpoint)
        let normalizedDNSName = ConnectionProfile.normalizedTailscaleDNSName(tailscaleDNSName)
        let normalizedDeviceName = ConnectionProfile.normalizedTailscaleDeviceName(
            tailscaleDeviceName,
            dnsName: normalizedDNSName
        )
        let candidates = ConnectionProfile.connectionCandidates(
            endpoint: normalizedEndpoint,
            tailscaleDNSName: normalizedDNSName
        )
        var finalError: Error?
        for candidate in candidates {
            do {
                if usesDefaultRouteProbe {
                    return try await prepareFastHostContext(
                        activeEndpoint: candidate,
                        fallbackEndpoint: normalizedEndpoint,
                        token: token,
                        selection: selection,
                        tailscaleDNSName: normalizedDNSName,
                        tailscaleDeviceName: normalizedDeviceName,
                        hostDeviceName: hostDeviceName,
                        adoptsHostDeviceName: adoptsHostDeviceName,
                        preparationTimeout: preparationTimeout
                    )
                }

                // 测试和兼容注入仍保留原 routeProbe seam，但候选顺序与生产路径一致。
                try await routeProbe(candidate, token, routeProbeTimeout)
                let target: PreparedConnectionProfileTarget
                var version: VersionResponse?
                var installationID: String?
                switch selection {
                case .specified(let requested):
                    target = requested
                case .externalPairing, .recoverPending:
                    guard let routeVersionProbe else { throw ConnectionProfileError.installationIdentityRequired }
                    let response = try await routeVersionProbe(candidate, token, routeProbeTimeout)
                    try Task.checkCancellation()
                    try response.requireCompatible()
                    (target, installationID) = try resolveProfileTarget(selection, version: response)
                    version = response
                }
                return PreparedConnectionSettings(
                    endpoint: normalizedEndpoint,
                    activeEndpoint: candidate,
                    token: token,
                    profileTarget: target,
                    installationID: installationID,
                    tailscaleDNSName: version?.tailscaleDNSName ?? normalizedDNSName,
                    tailscaleDeviceName: version?.tailscaleDeviceName ?? normalizedDeviceName,
                    hostDeviceName: adoptsHostDeviceName ? (version?.deviceName ?? hostDeviceName) : nil
                )
            } catch {
                if Task.isCancelled || error is CancellationError {
                    throw error
                }
                finalError = error
            }
        }
        throw finalError ?? URLError(.cannotConnectToHost)
    }

    func prepareNewConnectionProfile(
        endpoint: String,
        token: String,
        displayName: String
    ) async throws -> PreparedConnectionSettings {
        try await prepareConnectionSettings(
            endpoint: endpoint,
            token: token,
            selection: .specified(.newProfile(
                id: UUID().uuidString,
                displayName: Self.normalizedProfileDisplayName(displayName, endpoint: endpoint)
            ))
        )
    }

    func preparePairingURL(
        _ url: URL,
        selection: ConnectionProfileSelection = .specified(.currentOrNew(displayName: nil))
    ) async throws -> PreparedConnectionSettings {
        if let ticket = try Self.pairingTicket(from: url) {
            let credentials = try await claimPairing(ticket)
            return try await prepareConnectionSettings(
                endpoint: credentials.endpoint,
                token: credentials.token,
                selection: selection,
                tailscaleDNSName: credentials.tailscaleDNSName,
                tailscaleDeviceName: credentials.tailscaleDeviceName
            )
        }
        let credentials = try Self.pairingCredentials(from: url)
        return try await prepareConnectionSettings(
            endpoint: credentials.endpoint,
            token: credentials.token,
            selection: selection,
            tailscaleDNSName: credentials.tailscaleDNSName,
            tailscaleDeviceName: credentials.tailscaleDeviceName
        )
    }

    func prepareNewPairingURL(_ url: URL, displayName: String) async throws -> PreparedConnectionSettings {
        // 新档案目标必须在兑换二维码前就确定，并贯穿身份校验、Runtime 预热和提交。
        // 如果先按 currentOrNew 准备、最后再改成 newProfile，第二台电脑会被误判为
        // 当前档案更换了安装身份，且 PreparedHostLease 仍会保留错误目标。
        return try await preparePairingURL(
            url,
            selection: .specified(.newProfile(
                id: UUID().uuidString,
                displayName: displayName
            ))
        )
    }

    @discardableResult
    /// `isStillCurrent` 在凭据写入的 await 之后、改写当前电脑之前再核对一次：提交途中被取消
    /// 或改选的切换回滚凭据并按取消结束，已被放弃的电脑不能生效（#801）。
    func commitConnectionSettings(
        _ prepared: PreparedConnectionSettings,
        isStillCurrent: () -> Bool = { true }
    ) async throws -> Bool {
        // 自动配对可以不经过 SessionStore，与外链争用同一次凭据和档案提交。
        guard !isCommittingConnectionSettings else { throw ConnectionProfileError.operationInProgress }
        isCommittingConnectionSettings = true
        defer { isCommittingConnectionSettings = false }
        let normalizedEndpoint = try Self.validatedEndpoint(prepared.endpoint)
        let normalizedActiveEndpoint = try Self.validatedEndpoint(prepared.activeEndpoint)
        let acceptsHostDeviceName = ConnectionProfile.acceptsHostDeviceName(
            endpoint: normalizedEndpoint, route: prepared.route.profileRoute
        )
        let preparedHostDeviceName = acceptsHostDeviceName ? prepared.hostDeviceName : nil
        let installationID = Self.normalizedInstallationID(prepared.installationID)
        func validatedCandidate() throws -> AppServerRuntimeBundle? {
            guard let context = prepared.hostContext else { return nil }
            guard let installationID else { throw ConnectionProfileError.preparedContextMismatch }
            return try context.validatedRuntimeBundle(matching: PreparedHostLease(
                endpoint: normalizedActiveEndpoint,
                installationID: installationID,
                profileTarget: prepared.profileTarget,
                profileRevision: profileRevision(for: prepared.profileTarget),
                tokenFingerprint: Self.tokenFingerprint(prepared.token)
            ))
        }
        _ = try validatedCandidate()
        var targetProfile: ConnectionProfile
        switch prepared.profileTarget {
        case .currentOrNew(let displayName):
            if let activeConnectionProfileID,
               let current = connectionProfiles.first(where: { $0.id == activeConnectionProfileID }) {
                try Self.validateInstallationIdentity(
                    actual: installationID,
                    expected: current.installationID,
                    profileName: current.displayName
                )
                try rejectDuplicateInstallation(
                    installationID,
                    excludingProfileID: current.id
                )
                let metadata = ConnectionProfile.resolvedTailscaleMetadata(prepared: prepared, existing: current)
                let hostDeviceName = acceptsHostDeviceName
                    ? (preparedHostDeviceName ?? current.hostDeviceName) : nil
                let display = ConnectionProfile.resolvedDisplay(
                    existing: current,
                    requested: displayName,
                    endpoint: normalizedEndpoint,
                    hostDeviceName: hostDeviceName,
                    tailscaleDeviceName: metadata.deviceName
                )
                targetProfile = ConnectionProfile(
                    id: current.id,
                    displayName: display.name,
                    endpoint: normalizedEndpoint,
                    tailscaleDNSName: metadata.dnsName,
                    tailscaleDeviceName: metadata.deviceName,
                    hostDeviceName: hostDeviceName,
                    isDisplayNameCustomized: display.customized,
                    lastSuccessfulAt: prepared.validatedAt,
                    installationID: installationID ?? current.installationID,
                    hostPlatform: Self.resolvedHostPlatform(prepared.hostPlatform, fallback: current.hostPlatform),
                    connectionRoute: prepared.route.profileRoute,
                    revision: current.revision &+ 1
                )
            } else {
                try rejectDuplicateInstallation(installationID, excludingProfileID: nil)
                let display = ConnectionProfile.resolvedDisplay(
                    existing: nil,
                    requested: displayName,
                    endpoint: normalizedEndpoint,
                    hostDeviceName: preparedHostDeviceName,
                    tailscaleDeviceName: prepared.tailscaleDeviceName
                )
                targetProfile = ConnectionProfile(
                    id: UUID().uuidString,
                    displayName: display.name,
                    endpoint: normalizedEndpoint,
                    tailscaleDNSName: prepared.tailscaleDNSName,
                    tailscaleDeviceName: prepared.tailscaleDeviceName,
                    hostDeviceName: preparedHostDeviceName,
                    isDisplayNameCustomized: display.customized,
                    lastSuccessfulAt: prepared.validatedAt,
                    installationID: installationID,
                    hostPlatform: prepared.hostPlatform,
                    connectionRoute: prepared.route.profileRoute
                )
            }
        case .newProfile(let id, let displayName):
            try rejectDuplicateInstallation(installationID, excludingProfileID: id)
            let display = ConnectionProfile.resolvedDisplay(
                existing: nil,
                requested: displayName,
                endpoint: normalizedEndpoint,
                hostDeviceName: preparedHostDeviceName,
                tailscaleDeviceName: prepared.tailscaleDeviceName
            )
            targetProfile = ConnectionProfile(
                id: id,
                displayName: display.name,
                endpoint: normalizedEndpoint,
                tailscaleDNSName: prepared.tailscaleDNSName,
                tailscaleDeviceName: prepared.tailscaleDeviceName,
                hostDeviceName: preparedHostDeviceName,
                isDisplayNameCustomized: display.customized,
                lastSuccessfulAt: prepared.validatedAt,
                installationID: installationID,
                hostPlatform: prepared.hostPlatform,
                connectionRoute: prepared.route.profileRoute
            )
        case .existingProfile(let id):
            guard let existing = connectionProfiles.first(where: { $0.id == id }) else {
                throw ConnectionProfileError.notFound
            }
            try Self.validateInstallationIdentity(
                actual: installationID,
                expected: existing.installationID,
                profileName: existing.displayName
            )
            try rejectDuplicateInstallation(
                installationID,
                excludingProfileID: existing.id
            )
            let metadata = ConnectionProfile.resolvedTailscaleMetadata(prepared: prepared, existing: existing)
            let hostDeviceName = acceptsHostDeviceName
                ? (preparedHostDeviceName ?? existing.hostDeviceName) : nil
            let display = ConnectionProfile.resolvedDisplay(
                existing: existing,
                requested: nil,
                endpoint: normalizedEndpoint,
                hostDeviceName: hostDeviceName,
                tailscaleDeviceName: metadata.deviceName
            )
            targetProfile = ConnectionProfile(
                id: existing.id,
                displayName: display.name,
                endpoint: normalizedEndpoint,
                tailscaleDNSName: metadata.dnsName,
                tailscaleDeviceName: metadata.deviceName,
                hostDeviceName: hostDeviceName,
                isDisplayNameCustomized: display.customized,
                lastSuccessfulAt: prepared.validatedAt,
                installationID: installationID ?? existing.installationID,
                hostPlatform: Self.resolvedHostPlatform(prepared.hostPlatform, fallback: existing.hostPlatform),
                connectionRoute: prepared.route.profileRoute,
                revision: existing.revision &+ 1
            )
        }

        // 临时开发档案从未持久化凭据；切到其它档案时必须在同一次提交中淘汰，
        // 否则稍后切回会把“只有内存 Token”的档案误写成可恢复的持久档案。
        let previousEphemeralProfileID = ephemeralLocalProfileID
        let profilesBeforeWrite = connectionProfiles
        func profilesForCommit() throws -> ([ConnectionProfile], Data) {
            var profiles = connectionProfiles.filter {
                $0.id != targetProfile.id && $0.id != previousEphemeralProfileID
            }
            profiles.append(targetProfile)
            return (profiles, try JSONEncoder().encode(profiles))
        }
        var (nextProfiles, encodedProfiles) = try profilesForCommit()

        // Token 优先按档案经 Vault actor 写入 Keychain；MainActor 不执行安全框架 I/O。
        // 未签入 provisioning profile 的开发包只在受限私网 + -34018 时使用进程内凭据。
        let credentialLifecycle = credentialLifecycleGeneration
        let credentialReceipt: HostCredentialWriteReceipt
        let usesEphemeralLocalCredential: Bool
        let isContinuingEphemeralCredential =
            previousEphemeralProfileID == targetProfile.id &&
            HostConnectionEndpointPolicy.isEligibleEphemeralCredentialEndpoint(normalizedEndpoint)
        if isContinuingEphemeralCredential {
            credentialReceipt = await credentialVault.rememberInMemory(prepared.token, for: targetProfile.id)
            usesEphemeralLocalCredential = true
        } else {
            do {
                credentialReceipt = try await credentialVault.save(
                    prepared.token,
                    for: targetProfile.id,
                    forcePersistence: previousEphemeralProfileID == targetProfile.id
                )
                usesEphemeralLocalCredential = false
            } catch {
                let canUseEphemeralLocalCredential =
                    allowsEphemeralLocalCredentialFallback &&
                    HostConnectionEndpointPolicy.isEligibleEphemeralCredentialEndpoint(normalizedEndpoint) &&
                    (error as? TokenStoreError)?.isMissingEntitlement == true
                guard canUseEphemeralLocalCredential else {
                    throw error
                }
                // Catalyst 仅允许同机 loopback；Debug Simulator 允许用于本地验收的私网 HTTP。
                // Token 不进入 UserDefaults，进程退出即失效；Release / TestFlight 不启用此降级。
                credentialReceipt = await credentialVault.rememberInMemory(
                    prepared.token,
                    for: targetProfile.id
                )
                usesEphemeralLocalCredential = true
            }
        }
        let candidateRuntime: AppServerRuntimeBundle?
        do {
            guard credentialLifecycle == credentialLifecycleGeneration, !Task.isCancelled, isStillCurrent() else {
                throw CancellationError()
            }
            // Vault 写入期间探活仍能补齐平台。用最新档案重建内存和持久化快照，目标机优先用本次验证值。
            if connectionProfiles != profilesBeforeWrite {
                guard matchesProfilesIgnoringHostPlatform(profilesBeforeWrite) else { throw CancellationError() }
                if prepared.hostPlatform == .unknown,
                   let latest = connectionProfiles.first(where: { $0.id == targetProfile.id }) {
                    targetProfile.hostPlatform = latest.hostPlatform
                }
                (nextProfiles, encodedProfiles) = try profilesForCommit()
            }
            // 等待钥匙串时，候选连接可能已到期并关闭。复核后连续发布档案和运行时。
            candidateRuntime = try validatedCandidate()
        } catch {
            // App 在 Keychain await 期间进入后台或切换被取消时，候选提交必须回滚，A 的元数据和 Runtime 不变。
            if usesEphemeralLocalCredential {
                await credentialVault.rollbackMemory(credentialReceipt, profileID: targetProfile.id)
            } else {
                do {
                    try await credentialVault.rollback(credentialReceipt, profileID: targetProfile.id)
                } catch {
                    throw HostCredentialRecoveryRequired.rollbackFailed
                }
            }
            throw error
        }
        let didChange = normalizedEndpoint != endpoint ||
            prepared.token != token ||
            targetProfile.id != activeConnectionProfileID ||
            targetProfile.installationID != activeConnectionProfile?.installationID ||
            targetProfile.tailscaleDNSName != activeConnectionProfile?.tailscaleDNSName ||
            targetProfile.tailscaleDeviceName != activeConnectionProfile?.tailscaleDeviceName ||
            targetProfile.displayName != activeConnectionProfile?.displayName ||
            targetProfile.hostPlatform != activeConnectionProfile?.hostPlatform ||
            targetProfile.connectionRoute != activeConnectionProfile?.connectionRoute
        if usesEphemeralLocalCredential {
            ephemeralLocalProfileID = targetProfile.id
        } else {
            ephemeralLocalProfileID = nil
            persistProfiles(encodedProfiles)
            defaults.set(targetProfile.id, forKey: Self.activeProfileIDKey)
            defaults.set(normalizedEndpoint, forKey: endpointKey)
            PendingHostCredential(targetProfile.id, in: defaults).finish()
            defaults.removeObject(forKey: retiredFallbackEndpointKey)
            defaults.removeObject(forKey: retiredConnectionModeKey)
        }

        let previousRuntimeBundle = activeRuntimeBundle
        endpoint = normalizedEndpoint
        token = prepared.token
        connectionProfiles = nextProfiles
        activeConnectionProfileID = targetProfile.id
        hasPendingKeychainRecovery = false
        connectionTermination = nil
        // 每次提交都开启新的连接代次。即使地址没变，旧异步结果也必须失效。
        connectionGeneration += 1
        if prepared.route.usesTailcat {
            isTailcatExperimentModeEnabled = true
            tailcatExperimentEndpoint = normalizedActiveEndpoint
            activeRouteEndpoint = normalizedActiveEndpoint
            activeConnectionRoute = .tailcat
        } else {
            isTailcatExperimentModeEnabled = false
            tailcatExperimentEndpoint = nil
            activeRouteEndpoint = normalizedActiveEndpoint
            activeConnectionRoute = .configured
        }
        if let candidateRuntime {
            prepared.hostContext?.markConsumed()
            activeRuntimeIdentity = runtimeIdentity(endpoint: normalizedActiveEndpoint, token: prepared.token)
            activeRuntimeBundle = candidateRuntime
        } else {
            activeRuntimeIdentity = nil
            activeRuntimeBundle = nil
        }
        activeHostState = ActiveHostState(
            scope: HostScope(
                profileID: targetProfile.id,
                installationID: targetProfile.installationID ?? Self.unboundInstallationID(profileID: targetProfile.id),
                generation: UInt64(connectionGeneration)
            ),
            endpoint: normalizedEndpoint,
            displayName: targetProfile.displayName,
            committedAt: prepared.validatedAt,
            capabilityNegotiation: prepared.capabilityNegotiation
        )
        if let candidateRuntime {
            adoptRuntimeRoutes(candidateRuntime.routes)
            if let message = prepared.hostContext?.agyFailureMessage {
                finishAgyListObservation(beginAgyListObservation(), message: message)
            }
        }
        // prepare 已对这组凭据验证过 version、config 和 gateway 初始化，提交成功就是「已连接」。
        // 不在这里改写的话，上一轮配对失败留下的 .failed 会被新连接继承，会话页整页报旧错误（#730）。
        rememberVerifiedTailcatRoute()
        connectionStatus = .connected(activeConnectionRoute.statusTitle)
        lastError = nil
        HostSwitchSignpost.event("host_commit")
        if let previousEphemeralProfileID,
           previousEphemeralProfileID != targetProfile.id {
            // 旧临时档案没有 Keychain 项，只清理进程内 Token，避免 entitlement 错误扩大失败面。
            await credentialVault.forgetMemory(profileID: previousEphemeralProfileID)
        }

        if let previousRuntimeBundle,
           candidateRuntime.map({ previousRuntimeBundle === $0 }) != true {
            Task {
                await previousRuntimeBundle.shutdownForHostSwitch()
            }
        }
        return didChange
    }

    func clearPairing() async throws {
        // 持久化凭据必须先完成 Keychain 删除；临时开发凭据只需清理进程内缓存。
        // 否则系统暂时禁止 Keychain 访问时，下一次启动会变成“旧 Token + 默认 Endpoint”的半提交状态。
        let nextProfiles: [ConnectionProfile]
        if let activeConnectionProfileID {
            nextProfiles = connectionProfiles.filter { $0.id != activeConnectionProfileID }
        } else {
            nextProfiles = connectionProfiles
        }
        let encodedProfiles = try JSONEncoder().encode(nextProfiles)
        let removedProfileID = activeConnectionProfileID
        if let removedProfileID {
            if removedProfileID == ephemeralLocalProfileID {
                await credentialVault.forgetMemory(profileID: removedProfileID)
            } else {
                try await credentialVault.delete(profileID: removedProfileID)
            }
        } else {
            try await credentialVault.deleteLegacy()
        }
        persistProfiles(encodedProfiles)
        defaults.removeObject(forKey: Self.activeProfileIDKey)
        defaults.removeObject(forKey: endpointKey)
        defaults.removeObject(forKey: retiredFallbackEndpointKey)
        defaults.removeObject(forKey: retiredConnectionModeKey)
        resetConnectionRoute()
        endpoint = defaultEndpoint
        connectionProfiles = nextProfiles
        activeConnectionProfileID = nil
        ephemeralLocalProfileID = nil
        hasPendingKeychainRecovery = false
        connectionGeneration += 1
        token = ""
        let legacyProfileID = "legacy"
        activeHostState = ActiveHostState(
            scope: HostScope(
                profileID: legacyProfileID,
                installationID: Self.unboundInstallationID(profileID: legacyProfileID),
                generation: UInt64(connectionGeneration)
            ),
            endpoint: defaultEndpoint,
            displayName: Self.defaultProfileDisplayName(endpoint: defaultEndpoint),
            committedAt: Date(),
            capabilityNegotiation: .notNegotiated
        )
        connectionTermination = nil
        connectionStatus = .idle
        lastError = nil
        lastConnectionTestDurationMillis = nil
        lastConnectionTestReport = nil
        recentConnectionTestReports = []
    }

    func deleteConnectionProfile(id: String) async throws {
        guard id != activeConnectionProfileID else {
            throw ConnectionProfileError.cannotDeleteCurrent
        }
        guard connectionProfiles.contains(where: { $0.id == id }) else {
            throw ConnectionProfileError.notFound
        }
        let nextProfiles = connectionProfiles.filter { $0.id != id }
        let encodedProfiles = try JSONEncoder().encode(nextProfiles)
        // 删除也以 Keychain 为提交点；系统暂时不可访问时保留整条档案，方便用户稍后重试。
        try await credentialVault.delete(profileID: id)
        persistProfiles(encodedProfiles)
        connectionProfiles = nextProfiles
        if nextProfiles.isEmpty { hasPendingKeychainRecovery = false }
        // 档案删了，它的预览副本也不会再被用到（#918）。
        await MediaWorker.shared.discardPreviews(profileID: id)
    }

    /// 只修改非敏感显示名称，不进入连接切换事务，也不读取或写入 Keychain。
    /// 临时开发档案保持进程内；其它档案先完成编码再发布，避免出现半提交名称。
    @discardableResult
    func renameConnectionProfile(id: String, displayName rawDisplayName: String) throws -> Bool {
        guard let profileIndex = connectionProfiles.firstIndex(where: { $0.id == id }) else {
            throw ConnectionProfileError.notFound
        }
        let displayName = rawDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !displayName.isEmpty else {
            throw ConnectionProfileError.invalidDisplayName
        }
        guard displayName.count <= Self.connectionProfileDisplayNameLimit else {
            throw ConnectionProfileError.displayNameTooLong(maximum: Self.connectionProfileDisplayNameLimit)
        }
        guard displayName != connectionProfiles[profileIndex].displayName ||
                !connectionProfiles[profileIndex].isDisplayNameCustomized else {
            return false
        }

        var nextProfiles = connectionProfiles
        nextProfiles[profileIndex].displayName = displayName
        nextProfiles[profileIndex].isDisplayNameCustomized = true
        nextProfiles[profileIndex].revision &+= 1
        if id != ephemeralLocalProfileID {
            let encodedProfiles = try JSONEncoder().encode(nextProfiles)
            persistProfiles(encodedProfiles)
        }
        connectionProfiles = nextProfiles
        if id == activeConnectionProfileID {
            replaceActiveHostDisplayName(displayName)
        }
        return true
    }

    /// 只更新当前主机的展示名，保留 scope、endpoint、提交时间与协商结果。
    /// 手动重命名和探测回来的设备名刷新共用这一条路径。
    func replaceActiveHostDisplayName(_ displayName: String) {
        activeHostState = ActiveHostState(
            scope: activeHostState.scope,
            endpoint: activeHostState.endpoint,
            displayName: displayName,
            committedAt: activeHostState.committedAt,
            capabilityNegotiation: activeHostState.capabilityNegotiation
        )
    }

    @discardableResult
    func validateConnection(
        endpoint: String,
        token: String,
        route: ConnectionTestRoute = .tailscale,
        affectsConnectionStatus: Bool = true,
        onVerifiedAgyFailure: ((String) -> Void)? = nil,
        onReport: ((ConnectionTestReport) -> Void)? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        let scope = ConnectionProbeScope(self)
        let startedAt = Date()
        var stages: [ConnectionTestStageTiming] = []
        var gatewayDiagnosticsBaseline: RelayDiagnosticsResponse?
        var gatewayDiagnostics: ConnectionTestGatewayDiagnostics?
        var gatewayDiagnosticsError: String?
        var tailscaleNetworkPath: TailscaleNetworkPathResponse?
        if affectsConnectionStatus {
            connectionStatus = .testing
            lastError = nil
        }
        let statusRevision = connectionStatusRevision
        func appendStage(_ kind: ConnectionTestStageTiming.Kind, since stageStartedAt: Date, status: ConnectionTestStageTiming.Status) {
            stages.append(ConnectionTestStageTiming(
                kind: kind,
                durationMillis: Self.elapsedMilliseconds(since: stageStartedAt),
                status: status
            ))
        }

        func publishReport() throws {
            guard scope.canVerify(self),
                  !affectsConnectionStatus || statusRevision == connectionStatusRevision else { throw CancellationError() }
            // 诊断快照是为了定位瓶颈，不属于真实业务链路；总耗时只汇总上面几个测试阶段。
            let totalMillis = stages.reduce(0) { $0 + $1.durationMillis }
            let report = ConnectionTestReport(
                route: route,
                startedAt: startedAt,
                totalMillis: totalMillis,
                stages: stages,
                tailscaleNetworkPath: tailscaleNetworkPath,
                gatewayDiagnostics: gatewayDiagnostics,
                gatewayDiagnosticsError: gatewayDiagnosticsError
            )
            lastConnectionTestDurationMillis = totalMillis
            lastConnectionTestReport = report
            rememberConnectionTestReport(report)
            onReport?(report)
        }

        func recordFailure(_ kind: ConnectionTestStageTiming.Kind, since startedAt: Date, error: Error) throws -> Never {
            guard !CodexAppServerConnection.isExplicitCancellation(error) else { throw error }
            appendStage(kind, since: startedAt, status: .failed(error.localizedDescription))
            try publishReport()
            throw error
        }

        func captureGatewayDiagnostics(client: AgentAPIClient, gatewayStartedAt: Date) async {
            do {
                let snapshot = try await client.relayDiagnostics()
                gatewayDiagnostics = ConnectionTestGatewayDiagnostics.make(
                    baseline: gatewayDiagnosticsBaseline,
                    snapshot: snapshot,
                    gatewayStartedAt: gatewayStartedAt
                )
                gatewayDiagnosticsError = nil
            } catch {
                gatewayDiagnostics = nil
                gatewayDiagnosticsError = CodexAppServerConnection.isExplicitCancellation(error) ? nil : error.localizedDescription
            }
        }

        func captureTailscaleNetworkPath(client: AgentAPIClient) async {
            // Tailscale 路径是可选现场证据。旧 agentd、局域网或 CLI 不可用时不能影响主链路测速。
            tailscaleNetworkPath = try? await client.tailscaleNetworkPath()
        }

        let normalized = try Self.validatedEndpoint(endpoint)
        let client = AgentAPIClient(endpoint: normalized, token: token, session: agentAPISession)

        let healthStartedAt = Date()
        do {
            _ = try await client.health()
            appendStage(.health, since: healthStartedAt, status: .succeeded)
        } catch {
            try recordFailure(.health, since: healthStartedAt, error: error)
        }

        let versionStartedAt = Date()
        let version: VersionResponse
        do {
            version = try await client.version()
            appendStage(.version, since: versionStartedAt, status: .succeeded)
        } catch {
            try recordFailure(.version, since: versionStartedAt, error: error)
        }

        let configStartedAt = Date()
        let config: CodexAppServerConfigResponse
        do {
            config = try await client.appServerConfig()
            appendStage(.appServerConfig, since: configStartedAt, status: .succeeded)
        } catch {
            try recordFailure(.appServerConfig, since: configStartedAt, error: error)
        }

        gatewayDiagnosticsBaseline = try? await client.relayDiagnostics()

        let gatewayStartedAt = Date()
        do {
            try Task.checkCancellation()
            try await Self.validateAvailableGateway(
                endpoint: normalized,
                token: token,
                timeout: routeProbeTimeout,
                config: config,
                transportFactory: gatewayProbeTransportFactory,
                preservesInitializeCancellation: true
            )
            appendStage(.appServerGateway, since: gatewayStartedAt, status: .succeeded)
        } catch {
            guard !CodexAppServerConnection.isExplicitCancellation(error) else { throw error }
            appendStage(.appServerGateway, since: gatewayStartedAt, status: .failed(error.localizedDescription))
            await captureGatewayDiagnostics(client: client, gatewayStartedAt: gatewayStartedAt)
            if route == .tailscale {
                await captureTailscaleNetworkPath(client: client)
            }
            try publishReport()
            if let onVerifiedAgyFailure,
               AppServerRuntimeBundle.preferredAvailableRuntimeProvider(in: config) == "agy",
               CodexAppServerConnectionError.isAgyAdapterFailure(error),
               (try? version.requireCompatible()) != nil,
               let identity = Self.normalizedInstallationID(version.installationID),
               identity == Self.normalizedInstallationID(activeConnectionProfile?.installationID) {
                onVerifiedAgyFailure(UserFacingError(error).message)
            }
            throw error
        }

        await captureGatewayDiagnostics(client: client, gatewayStartedAt: gatewayStartedAt)
        if route == .tailscale {
            await captureTailscaleNetworkPath(client: client)
        }
        try Task.checkCancellation()
        try publishReport()
        if affectsConnectionStatus {
            connectionStatus = .connected(version.version)
        }
        return normalized
    }

    var connectionTestStageStabilities: [ConnectionTestStageStability] {
        Self.connectionTestStageStabilities(reports: recentConnectionTestReports)
    }

    private func rememberConnectionTestReport(_ report: ConnectionTestReport) {
        recentConnectionTestReports.append(report)
        let overflow = recentConnectionTestReports.count - maxConnectionTestReportHistory
        if overflow > 0 {
            recentConnectionTestReports.removeFirst(overflow)
        }
    }

    /// 每次 App 生命周期内只在第一次进入正式设置页时自动测速一次。
    ///
    /// 冷启动的 RootView 可能仍在执行轻量 preflight；这里先等待它结束，再决定是否需要完整测速，
    /// 避免两个探测同时改写连接状态。用户手动点击“重新测速”不经过此门闩，后续仍可随时执行。
    @discardableResult
    func testConnectionOnFirstSettingsAppearanceIfNeeded() async -> Bool {
#if DEBUG
        if debugLaunchConfiguration.applyStoreScreenshotConnectionState(to: self) { return false }
#endif
        guard case .pending = automaticSettingsConnectionTestState else {
            return false
        }
        automaticSettingsConnectionTestState = .running
        var shouldRetryAfterCancellation = false
        defer {
            automaticSettingsConnectionTestState = shouldRetryAfterCancellation ? .pending : .completed
        }

        guard isConfigured, !requiresRePairing else {
            return false
        }

        do {
            while case .testing = connectionStatus {
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            // 页面快速关闭导致任务取消时不消耗本次机会，下次真正进入设置仍会自动测速。
            shouldRetryAfterCancellation = true
            return false
        }

        guard !Task.isCancelled else {
            shouldRetryAfterCancellation = true
            return false
        }
        guard lastConnectionTestReport == nil else {
            return false
        }

        let outcome = await testConnection(
            endpoint: connectionEndpoint,
            token: token,
            route: isTailcatExperimentModeEnabled ? .tailcat : .tailscale,
            statusPolicy: .automatic
        )
        if case .cancelled = outcome {
            shouldRetryAfterCancellation = true
        }
        return true
    }

    /// 用已保存的连接信息做轻量真实链路探测，让设置页不必等用户手动点“测试连接”才显示状态。
    @discardableResult
    func preflightConnection(
        force: Bool = false,
        preferredProfileRoute: ConnectionProfileRoute? = nil
    ) async -> Bool {
#if DEBUG
        if debugLaunchConfiguration.applyStoreScreenshotConnectionState(to: self) { return true }
#endif
        let scope = ConnectionProbeScope(self)
        guard scope.canVerify(self) else { return false }
        let usesTailcatExperiment = isTailcatExperimentModeEnabled
        if usesTailcatExperiment, tailcatExperimentEndpoint == nil {
            // 启动准备拥有这段窗口，后台自动探测不能把尚未建立的本地端口当成故障。
            guard force else { return false }
            let error = URLError(.notConnectedToInternet)
            connectionStatus = .failed(error.localizedDescription)
            lastError = error.localizedDescription
            return false
        }
        let shouldProbeLocal = preferredProfileRoute == nil || preferredProfileRoute == .lan
        let localAvailable = usesTailcatExperiment || !shouldProbeLocal
            ? false
            : await detectLocalAgent(force: force)
        guard scope.canVerify(self) else { return false }
        if !force, case .connected = connectionStatus {
            return true
        }
        // RootView 和设置页可能同时触发；只保留一次探测，避免重复建立 WebSocket。
        guard runningPreflight != scope else { return false }
        runningPreflight = scope
        defer { if runningPreflight == scope { runningPreflight = nil } }

        guard isConfigured else {
            guard localAvailable else {
                connectionStatus = .idle
                return false
            }
            let probeSnapshot = captureConnectionProbeSnapshot()
            connectionStatus = .testing
            lastError = nil
            do {
                try await connectToLocalAgentWithAutomaticPairing(scope: scope)
                return true
            } catch {
                guard acceptsPreflightResult(scope, snapshot: probeSnapshot) else { return false }
                if Self.isConnectionProbeCancellation(error) {
                    restoreConnectionStatusAfterCancelledProbe(probeSnapshot)
                    return false
                }
                let message: String
                if let pairingError = error as? PairingOnboardingAPIError, pairingError.status != 404 {
                    message = pairingError.userFacingMessage
                } else {
                    message = L10n.text("ui.the_native_assistant_was_detected_but_the_automatic")
                }
                connectionStatus = .failed(message)
                lastError = message
                return false
            }
        }

        let probeSnapshot = captureConnectionProbeSnapshot()
        connectionStatus = .testing
        lastError = nil

        let normalizedEndpoint: String
        do {
            // 常规路由仍从档案的规范地址展开 DNS/IP 候选；只有 Tailcat 覆盖该入口。
            normalizedEndpoint = try Self.validatedEndpoint(tailcatExperimentEndpoint ?? endpoint)
        } catch {
            connectionStatus = .failed(error.localizedDescription)
            lastError = error.localizedDescription
            return false
        }

        var candidates: [(endpoint: String, route: ActiveConnectionRoute, timeout: TimeInterval)] = []
        if !usesTailcatExperiment, localAvailable,
           AgentAPIClient.normalizedEndpoint(normalizedEndpoint) != AgentAPIClient.normalizedEndpoint(localAgentEndpoint) {
            candidates.append((
                endpoint: localAgentEndpoint,
                route: .local,
                timeout: min(routeProbeTimeout, 1.5)
            ))
        }
        let configuredEndpoints: [String]
        let matchesPreferredRoute = preferredProfileRoute.map(canUseSavedFallback) ?? true
        if !usesTailcatExperiment, let profile = activeConnectionProfile,
           AgentAPIClient.normalizedEndpoint(profile.endpoint) ==
            AgentAPIClient.normalizedEndpoint(normalizedEndpoint),
           matchesPreferredRoute {
            configuredEndpoints = profile.connectionCandidates
        } else {
            configuredEndpoints = preferredProfileRoute == nil ? [normalizedEndpoint] : []
        }
        for configuredEndpoint in configuredEndpoints {
            let route: ActiveConnectionRoute = usesTailcatExperiment
                ? .tailcat
                : (HostConnectionEndpointPolicy.isLoopbackEndpoint(configuredEndpoint) ? .local : .configured)
            candidates.append((endpoint: configuredEndpoint, route: route, timeout: routeProbeTimeout))
        }

        var configuredRouteError: Error?
        for candidate in candidates {
            do {
                let observation = beginAgyListObservation()
                let verified = try await verifyPreflightCandidate(
                    endpoint: candidate.endpoint, route: candidate.route, token: token,
                    timeout: candidate.timeout, identityTimeout: routeProbeTimeout,
                    retryTransient: usesTailcatExperiment && !force,
                    scope: scope, snapshot: probeSnapshot, probe: routeProbe, versionProbe: routeVersionProbe
                )
                guard acceptsPreflightResult(scope, snapshot: probeSnapshot) else { return false }
                // 身份校验必须先于发布 active route；否则 DNSName 被复用时会短暂连接到错误主机。
                activateConnectionRoute(candidate.route, endpoint: candidate.endpoint)
                if let message = verified.agyFailureMessage {
                    finishAgyListObservation(observation, message: message)
                }
                if let negotiation = verified.negotiation {
                    replaceCapabilityNegotiation(negotiation, preserving: activeHostState)
                    needsCapabilityRefreshAfterDisconnect = false
                }
                rememberVerifiedTailcatRoute()
                connectionTermination = nil
                connectionStatus = .connected(candidate.route.statusTitle)
                lastError = nil
                return true
            } catch {
                guard acceptsPreflightResult(scope, snapshot: probeSnapshot) else { return false }
                let isSavedCandidate = candidate.route == .configured ||
                    AgentAPIClient.normalizedEndpoint(candidate.endpoint) ==
                    AgentAPIClient.normalizedEndpoint(normalizedEndpoint)
                let cancelledByProbe = isSavedCandidate
                    ? CodexAppServerConnection.isExplicitCancellation(error)
                    : Self.isConnectionProbeCancellation(error)
                if cancelledByProbe || Task.isCancelled {
                    if let confirmedFailure = retainedConfiguredPreflightFailure(
                        current: isSavedCandidate && !cancelledByProbe ? error : nil,
                        previous: configuredRouteError, snapshot: probeSnapshot
                    ) {
                        return finishConnectionPreflight(with: confirmedFailure, usesTailcatExperiment: usesTailcatExperiment)
                    }
                    restoreConnectionStatusAfterCancelledProbe(probeSnapshot)
                    return false
                }
                // loopback 可能运行着另一个用户配置；本机 Token 不匹配时继续尝试档案地址，
                // 不能提前把仍有效的 Tailscale 凭据标记为失效。
                if isSavedCandidate {
                    // DNS 身份不匹配后仍可验证 IP，但后续超时不能覆盖确定的身份或鉴权错误。
                    if configuredRouteError.map(Self.isTransientGatewayProbeFailure) != false
                        || !Self.isTransientGatewayProbeFailure(error) {
                        configuredRouteError = error
                    }
                }
            }
        }

        if !usesTailcatExperiment, localAvailable {
            do {
                try await connectToLocalAgentWithAutomaticPairing(scope: scope)
                return true
            } catch {
                guard acceptsPreflightResult(scope, snapshot: probeSnapshot) else { return false }
                if Self.isConnectionProbeCancellation(error) {
                    restoreConnectionStatusAfterCancelledProbe(probeSnapshot)
                    return false
                }
                // 兼容尚未实现同机配对接口的旧 agentd；保留已配置路由的真实错误，
                // 让用户仍可扫码修复，而不是把 404 之类的升级细节当作凭据终态。
            }
        }

        guard acceptsPreflightResult(scope, snapshot: probeSnapshot) else { return false }
        let finalError = configuredRouteError ?? URLError(.cannotConnectToHost)
        return finishConnectionPreflight(with: finalError, usesTailcatExperiment: usesTailcatExperiment)
    }

    /// Catalyst 只探测固定 loopback 健康端点，不扫描局域网，也不读取服务端配置文件。
    /// 这一步不携带 Token；后续必须用已保存或同机自动领取的凭据完成真实 WebSocket 验证。
    @discardableResult
    func detectLocalAgent(force: Bool = false) async -> Bool {
        guard prefersLocalConnection else {
            localAgentDetected = false
            return false
        }
        if !force, localAgentDetected {
            return true
        }
        if let localAgentProbeTask {
            return await localAgentProbeTask.value
        }
        let probe = localAgentProbe
        let endpoint = localAgentEndpoint
        let timeout = min(routeProbeTimeout, 1)
        let probeTask = Task { @MainActor in
            do {
                try await probe(endpoint, timeout)
                return true
            } catch {
                return false
            }
        }
        localAgentProbeTask = probeTask
        let detected = await probeTask.value
        localAgentProbeTask = nil
        // 探测任务由 AppStore 共享；即使某个触发它的 View 已消失，也发布这次有界结果，
        // 避免仍在等待的根启动任务拿到 true，而设置页状态仍停留在未检测。
        localAgentDetected = detected
        return detected
    }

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

    private static func elapsedMilliseconds(since startDate: Date) -> Int {
        let elapsed = Date().timeIntervalSince(startDate)
        return max(0, Int((elapsed * 1_000).rounded()))
    }

    /// 直连和临时配对隧道共用同一 HTTP 会话，领票时都不携带原电脑的凭据。
    func pairingClaimClient(endpoint: String) -> AgentAPIClient {
        AgentAPIClient(endpoint: endpoint, token: "", session: agentAPISession)
    }

    private func claimPairing(_ ticket: PairingTicket) async throws -> PairingCredentials {
        let client = pairingClaimClient(endpoint: ticket.endpoint)
        let response = try await Self.claimPairingWithRetry {
            try await client.claimPairing(ticket.claimRequest)
        }
        return PairingCredentials(
            endpoint: try Self.validatedEndpoint(response.endpoint.isEmpty ? ticket.endpoint : response.endpoint),
            token: response.token,
            tailscaleDNSName: response.tailscaleDNSName,
            tailscaleDeviceName: response.tailscaleDeviceName
        )
    }

    static func pairingCredentials(from url: URL) throws -> PairingCredentials {
        if try pairingTicket(from: url) != nil {
            throw PairingLinkError.missingToken
        }
        let route = url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let allowedSchemes = ["mimiremote", "mimi"]
        // 兼容早期 agentd 二进制输出的 mimi:// 短链接；新版仍以 mimiremote:// 为主。
        guard allowedSchemes.contains(url.scheme?.lowercased() ?? ""),
              route == "pair" || route == "connect"
        else {
            throw PairingLinkError.unsupportedURL
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let endpoint = components?.queryItems?.first(where: { $0.name == "endpoint" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let token = components?.queryItems?.first(where: { $0.name == "token" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !endpoint.isEmpty else {
            throw PairingLinkError.missingEndpoint
        }
        guard !token.isEmpty else {
            throw PairingLinkError.missingToken
        }
        let expiresAt = components?.queryItems?.first(where: { $0.name == "expires_at" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !expiresAt.isEmpty {
            guard let expiryDate = pairingDate(from: expiresAt) else {
                throw PairingLinkError.unsupportedURL
            }
            if expiryDate <= Date() {
                throw PairingLinkError.expired
            }
        }
        return PairingCredentials(endpoint: try validatedEndpoint(endpoint), token: token)
    }

    static func pairingTicket(from url: URL) throws -> PairingTicket? {
        let route = url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let allowedSchemes = ["mimiremote", "mimi"]
        guard allowedSchemes.contains(url.scheme?.lowercased() ?? ""),
              route == "pair" || route == "connect"
        else {
            throw PairingLinkError.unsupportedURL
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let pairSignature = components?.queryItems?.first(where: { $0.name == "pair_sig" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !pairSignature.isEmpty else {
            return nil
        }
        let endpoint = components?.queryItems?.first(where: { $0.name == "endpoint" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let issuedAt = components?.queryItems?.first(where: { $0.name == "issued_at" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let expiresAt = components?.queryItems?.first(where: { $0.name == "expires_at" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !endpoint.isEmpty else {
            throw PairingLinkError.missingEndpoint
        }
        guard !issuedAt.isEmpty, !expiresAt.isEmpty else {
            throw PairingLinkError.unsupportedURL
        }
        guard let expiryDate = pairingDate(from: expiresAt) else {
            throw PairingLinkError.unsupportedURL
        }
        if expiryDate <= Date() {
            throw PairingLinkError.expired
        }
        return PairingTicket(
            endpoint: try validatedEndpoint(endpoint),
            issuedAt: issuedAt,
            expiresAt: expiresAt,
            pairSignature: pairSignature
        )
    }

    private static func pairingDate(from raw: String) -> Date? {
        if let seconds = TimeInterval(raw) {
            return Date(timeIntervalSince1970: seconds)
        }
        // agentd 为保证同一秒刷新出的短期票据仍可区分，会输出 RFC3339Nano 小数秒。
        // 先解析新版格式，再回退到旧版无小数秒格式，保持已发布二维码兼容。
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractionalFormatter.date(from: raw) {
            return date
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    static func validatedEndpoint(_ raw: String) throws -> String {
        try EndpointTransportPolicy.validatedEndpoint(raw)
    }

    static func loadConnectionProfiles(from defaults: UserDefaults) -> [ConnectionProfile] {
        guard let data = defaults.data(forKey: profilesKey) ?? defaults.data(forKey: legacyProfilesKey),
              let decoded = try? JSONDecoder().decode([ConnectionProfile].self, from: data)
        else {
            return []
        }
        var seenIDs = Set<String>()
        return decoded.compactMap { profile in
            let id = profile.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty,
                  seenIDs.insert(id).inserted,
                  let normalizedEndpoint = try? validatedEndpoint(profile.endpoint)
            else {
                return nil
            }
            return ConnectionProfile(
                id: id,
                displayName: normalizedProfileDisplayName(profile.displayName, endpoint: normalizedEndpoint),
                endpoint: normalizedEndpoint,
                tailscaleDNSName: profile.tailscaleDNSName,
                tailscaleDeviceName: profile.tailscaleDeviceName,
                hostDeviceName: profile.hostDeviceName,
                isDisplayNameCustomized: profile.isDisplayNameCustomized,
                lastSuccessfulAt: profile.lastSuccessfulAt,
                installationID: normalizedInstallationID(profile.installationID),
                hostPlatform: profile.hostPlatform,
                connectionRoute: profile.connectionRoute,
                revision: profile.revision
            )
        }
    }

    func persistProfiles(_ encodedProfiles: Data) {
        // V1 镜像保留一个兼容周期，确保旧版本回滚后仍可读取连接档案；Token 仍只在 Keychain。
        defaults.set(encodedProfiles, forKey: Self.profilesKey)
        defaults.set(encodedProfiles, forKey: Self.legacyProfilesKey)
    }

    func replaceConnectionProfiles(_ profiles: [ConnectionProfile]) {
        connectionProfiles = profiles
    }

    private static func normalizedProfileDisplayName(_ raw: String, endpoint: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultProfileDisplayName(endpoint: endpoint) : trimmed
    }

    static func defaultProfileDisplayName(endpoint: String) -> String {
        ConnectionProfile.fallbackDisplayName(endpoint: endpoint)
    }

    private func prepareFastHostContext(
        activeEndpoint: String,
        fallbackEndpoint: String,
        token: String,
        selection: ConnectionProfileSelection,
        tailscaleDNSName: String?,
        tailscaleDeviceName: String?,
        hostDeviceName: String?,
        adoptsHostDeviceName: Bool,
        preparationTimeout: TimeInterval? = nil
    ) async throws -> PreparedConnectionSettings {
        let effectiveTimeout = preparationTimeout ?? hostSwitchPreparationTimeout
        let attemptTimeout = effectiveTimeout > hostSwitchPreparationTimeout ? min(8, effectiveTimeout / 2) : 4
        let deadline = Date().addingTimeInterval(effectiveTimeout)
        let client = AgentAPIClient(endpoint: activeEndpoint, token: token, session: agentAPISession)
        HostSwitchSignpost.begin("switch_prepare")
        defer { HostSwitchSignpost.end("switch_prepare") }

        async let versionResponse: VersionResponse = Self.retryingIdempotentTransportRequest(
            deadline: deadline, attemptTimeout: attemptTimeout
        ) { timeout in
            try await client.version(timeout: timeout)
        }
        async let configResponse: CodexAppServerConfigResponse = Self.retryingIdempotentTransportRequest(
            deadline: deadline, attemptTimeout: attemptTimeout
        ) { timeout in
            try await client.appServerConfig(timeout: timeout)
        }

        let (version, config) = try await (versionResponse, configResponse)
        try Task.checkCancellation()
        try version.requireCompatible()
        let (profileTarget, installationID) = try resolveProfileTarget(selection, version: version)
        // 租约绑定选定档案时的版本，握手中途发生的改名或删除不能被候选覆盖。
        let revision = profileRevision(for: profileTarget)

        var gatewayAttempt = 0
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.25 else {
                throw URLError(.timedOut)
            }
            // 预热剩余时间只约束这次网关握手。它曾被当作整个 Bundle 的请求超时，提交后
            // 列表与发送都只剩几秒、超时又不淘汰连接，切过去就一直加载（#801）。
            let bundle = AppServerRuntimeBundle(
                endpoint: activeEndpoint,
                token: token,
                allowsA2UIArtifact: version.capabilityNegotiation.decision(for: CodexHTMLAccess.a2uiCapability) == .enabled,
                preparedConfig: config,
                harnessFactory: nativeHarnessFactory,
                configProvider: { try await client.appServerConfig() },
                transportFactory: gatewayTransportFactory
            )
            do {
                // 不给 initialize 人为增加最小超时，保证整个快速链路不会突破预热总时限。
                let agyFailureMessage = try await bundle.prepareForHostActivation(handshakeTimeout: remaining)
                try Task.checkCancellation()
                guard deadline.timeIntervalSinceNow > 0 else {
                    throw URLError(.timedOut)
                }

                HostSwitchSignpost.event("gateway_initialized")
                let refreshedDNSName = version.tailscaleDNSName ?? tailscaleDNSName
                let refreshedDeviceName = version.tailscaleDeviceName ?? tailscaleDeviceName
                // 本机直连（同一台电脑）显式不采用设备名，保留「这台电脑」这个语义正确的默认名。
                let refreshedHostDeviceName = adoptsHostDeviceName
                    ? (version.deviceName ?? hostDeviceName)
                    : nil
                return PreparedConnectionSettings(
                    endpoint: fallbackEndpoint,
                    activeEndpoint: activeEndpoint,
                    token: token,
                    profileTarget: profileTarget,
                    installationID: installationID,
                    tailscaleDNSName: refreshedDNSName,
                    tailscaleDeviceName: refreshedDeviceName,
                    hostDeviceName: refreshedHostDeviceName,
                    hostPlatform: HostPlatform(serverValue: version.platform),
                    hostContext: PreparedHostContext(
                        lease: PreparedHostLease(
                            endpoint: activeEndpoint,
                            installationID: installationID,
                            profileTarget: profileTarget,
                            profileRevision: revision,
                            tokenFingerprint: Self.tokenFingerprint(token)
                        ),
                        runtimeBundle: bundle,
                        expiresAt: deadline,
                        agyFailureMessage: agyFailureMessage
                    ),
                    capabilityNegotiation: version.capabilityNegotiation
                )
            } catch {
                // 每次失败都先完整退役 candidate；重试时始终只有一条候选业务 WS。
                await bundle.shutdownForHostSwitch()
                guard gatewayAttempt == 0,
                      Self.isRetryableGatewayInitializationError(error),
                      deadline.timeIntervalSinceNow > 0.25 else {
                    throw error
                }
                gatewayAttempt += 1
            }
        }
    }

    private static func retryingIdempotentTransportRequest<T>(
        deadline: Date,
        attemptTimeout: TimeInterval = 4,
        operation: @escaping (_ timeout: TimeInterval) async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw URLError(.timedOut)
            }
            do {
                return try await operation(min(attemptTimeout, remaining))
            } catch {
                guard attempt == 0,
                      isRetryableTransportError(error),
                      deadline.timeIntervalSinceNow > 0.25 else {
                    throw error
                }
                attempt += 1
            }
        }
    }

    private func profileRevision(for target: PreparedConnectionProfileTarget) -> UInt64? {
        switch target {
        case .existingProfile(let id), .newProfile(let id, _):
            return connectionProfiles.first(where: { $0.id == id })?.revision
        case .currentOrNew:
            return activeConnectionProfile?.revision
        }
    }

    private static func tokenFingerprint(_ token: String) -> String {
        connectionCredentialFingerprint(token)
    }

    static func validateInstallationIdentity(
        actual: String?,
        expected: String?,
        profileName: String
    ) throws {
        guard let expected = normalizedInstallationID(expected) else {
            return
        }
        guard normalizedInstallationID(actual) == expected else {
            throw ConnectionProfileError.installationIdentityMismatch(profileName: profileName)
        }
    }

    private func connectToLocalAgentWithAutomaticPairing(scope: ConnectionProbeScope) async throws {
        let timeout = min(routeProbeTimeout, 2)
        let rawClaimedToken = try await localAgentPairingClaim(localAgentEndpoint, timeout)
        try Task.checkCancellation()
        guard scope.canVerify(self) else { throw CancellationError() }
        let claimedToken = rawClaimedToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !claimedToken.isEmpty else {
            throw PairingLinkError.missingToken
        }
        // 不信任免鉴权响应中的 endpoint；网络目标始终锁定已探测成功的固定 loopback。
        // 同样走快速候选链路，确保首次本机配对也绑定 installation_id 并复用已初始化 gateway。
        let prepared = try await prepareConnectionSettings(
            endpoint: localAgentEndpoint,
            token: claimedToken,
            selection: .specified(.currentOrNew(
                displayName: activeConnectionProfile == nil ? L10n.text("ui.this_mac") : nil
            )),
            // 本机直连指向的就是当前设备，「这台电脑」比读到的设备名更准确。
            adoptsHostDeviceName: false
        )
        try Task.checkCancellation()
        guard scope.canVerify(self) else { throw CancellationError() }
        _ = try await commitConnectionSettings(prepared)
        activateConnectionRoute(.local, endpoint: localAgentEndpoint)
        connectionTermination = nil
        connectionStatus = .connected(ActiveConnectionRoute.local.statusTitle)
        lastError = nil
    }

    private func activateConnectionRoute(_ route: ActiveConnectionRoute, endpoint: String) {
        let normalized = AgentAPIClient.normalizedEndpoint(endpoint)
        if AgentAPIClient.normalizedEndpoint(connectionEndpoint) != normalized {
            resetDirectRuntime()
        }
        activeRouteEndpoint = normalized
        activeConnectionRoute = route
    }

    func resetConnectionRoute() {
        activeRouteEndpoint = isTailcatExperimentModeEnabled ? tailcatExperimentEndpoint : nil
        activeConnectionRoute = isTailcatExperimentModeEnabled ? .tailcat : .configured
        resetDirectRuntime()
    }

    /// 当前档案的路由表；Profile 或 Mac 安装身份变化时换一份新表。
    func runtimeRoutesForActiveHost() -> AppServerRuntimeRouteStore {
        let key = Self.routesHostKey(for: activeHostScope)
        if runtimeRoutesHostKey != key {
            runtimeRoutes = AppServerRuntimeRouteStore()
            runtimeRoutesHostKey = key
        }
        return runtimeRoutes
    }

    /// 快速切换的候选 bundle 自带路由表，提交后登记为当前档案的表；仍是同一档案时带上旧表已知的路由。
    private func adoptRuntimeRoutes(_ routes: AppServerRuntimeRouteStore) {
        let key = Self.routesHostKey(for: activeHostScope)
        if runtimeRoutesHostKey == key {
            routes.rememberMissing(from: runtimeRoutes)
        }
        runtimeRoutes = routes
        runtimeRoutesHostKey = key
    }

    private static func routesHostKey(for scope: HostScope) -> String {
        "\(scope.profileID)\n\(scope.installationID)"
    }

    /// 按 (endpoint, token) 复用同一个 Runtime bundle。非 private：路由扩展要用它。
    func runtimeBundle(endpoint: String, token: String) -> AppServerRuntimeBundle {
        let identity = runtimeIdentity(endpoint: endpoint, token: token)
        if activeRuntimeIdentity == identity, let bundle = activeRuntimeBundle {
            return bundle
        }
        let bundle = AppServerRuntimeBundle(
            endpoint: endpoint,
            token: token,
            allowsA2UIArtifact: allowsA2UIArtifact,
            harnessFactory: nativeHarnessFactory,
            routes: runtimeRoutesForActiveHost()
        )
        activeRuntimeIdentity = identity
        activeRuntimeBundle = bundle
        return bundle
    }

    private func resetDirectRuntime() {
        let retiredRuntime = activeRuntimeBundle
        activeRuntimeIdentity = nil
        activeRuntimeBundle = nil
        if let retiredRuntime {
            Task {
                await retiredRuntime.shutdownForHostSwitch()
            }
        }
    }
}
