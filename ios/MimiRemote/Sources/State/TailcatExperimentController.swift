import Foundation

/// 扫码配对时给用户看的失败原因。Tailcat 的 Go 错误（如 `context deadline exceeded`）
/// 只进连接失败记录，不直接显示。
enum TailcatPairingError: LocalizedError, Equatable {
    /// 电脑已改用托管连接，这台设备还没开通。
    case managedConnectionRequired
    /// 临时配对节点在超时前没有应答。
    case pairNodeUnreachable(managed: Bool)

    var errorDescription: String? {
        switch self {
        case .managedConnectionRequired:
            return L10n.text("ui.tailcat_pairing_managed_connection_required")
        case .pairNodeUnreachable(managed: true):
            return L10n.text("ui.tailcat_pairing_node_unreachable_managed")
        case .pairNodeUnreachable(managed: false):
            return L10n.text("ui.tailcat_pairing_node_unreachable")
        }
    }

    /// 这些文案已经写明原因和下一步，设备页不能再把它们换成通用的「连接没有完成」。
    @MainActor
    static func isUserFacingMessage(_ message: String) -> Bool {
        let pairingMessages = [Self.managedConnectionRequired, .pairNodeUnreachable(managed: true),
                               .pairNodeUnreachable(managed: false)].compactMap(\.errorDescription)
        let deviceStoreMessages = [ManagedConnectionDeviceStoreError.subscriptionRequired, .managedQRCodeRequired]
            .compactMap(\.errorDescription)
        return (pairingMessages + deviceStoreMessages + ManagedConnectionDeviceAPIError.userFacingMessages)
            .contains(message)
    }
}

enum TailcatExperimentState: Equatable {
    case disabled
    case needsAddress
    case starting
    case connected(endpoint: String)
    case usingTemporaryRoute(ConnectionProfileRoute)
    case failed(message: String)
    case unavailable

    var connectionMethodSummary: String {
        // 启用线路不代表连接成功；故障关闭时仍保留启用状态，不能据此显示“已连接”。
        switch self {
        case .disabled:
            return L10n.text("ui.deactivated")
        case .needsAddress:
            return L10n.text("ui.tailcat_needs_address")
        case .starting:
            return L10n.text("ui.connecting")
        case .connected:
            return L10n.text("ui.connected")
        case .usingTemporaryRoute(let route):
            return L10n.format("ui.managed_connection_using_temporary_route", route.title)
        case .failed:
            return L10n.text("ui.connection_failed")
        case .unavailable:
            return L10n.text("ui.tailcat_framework_unavailable")
        }
    }
}

struct TailcatPathDiagnostic: Codable, Equatable, Identifiable {
    let id: UUID
    let checkedAt: Date
    let path: String
    let latencyMillis: Int?
    let derpRegionCode: String?
    let succeeded: Bool
    let requestLatencyMillis: Int?
    let requestSucceeded: Bool?

    var summary: String {
        guard succeeded else { return L10n.text("ui.tailscale_path_unavailable") }
        let latency = latencyMillis.map { " · \($0) ms" } ?? ""
        switch path {
        case "direct": return L10n.text("ui.tailscale_path_direct") + latency
        case "peer-relay": return L10n.text("ui.tailscale_path_peer_relay") + latency
        case "derp":
            let region = derpRegionCode.map { " (\($0))" } ?? ""
            return L10n.text("ui.tailscale_path_derp") + region + latency
        default: return L10n.text("ui.tailscale_path_unknown") + latency
        }
    }

    var requestSummary: String? {
        guard let requestSucceeded else { return nil }
        guard requestSucceeded, let requestLatencyMillis else {
            return L10n.text("ui.tailcat_request_failed")
        }
        return L10n.format("ui.tailcat_request_latency_value", String(requestLatencyMillis))
    }
}

struct TailcatPathMeasurement {
    let diagnostic: TailcatPathDiagnostic
    let scope: ConnectionProbeScope?
    let statusRevision: UInt64?
}

struct TailcatDiscoPingPayload: Decodable, Sendable {
    let path: String
    let latencyMillis: Int
    let derpRegionCode: String?

    enum CodingKeys: String, CodingKey {
        case path
        case latencyMillis = "latency_millis"
        case derpRegionCode = "derp_region_code"
    }
}

protocol TailcatExperimentRuntimeProtocol: Actor {
    func start(address: String, privateKey: String) async throws -> String
    func prepare(address: String, privateKey: String) async throws -> String
    func activatePrepared(endpoint: String) throws
    @discardableResult
    func discardPrepared(endpoint: String) async throws -> String?
    func hasPrepared(endpoint: String) async -> Bool
    func currentEndpoint() async -> String?
    func discoPing() throws -> TailcatDiscoPingPayload
    func discoPing(timeoutSeconds: Int) throws -> TailcatDiscoPingPayload
    func stop() async throws
    func stop(ifCurrentEndpoint endpoint: String) throws
}

extension TailcatExperimentRuntimeProtocol {
    func discoPing(timeoutSeconds: Int) throws -> TailcatDiscoPingPayload {
        try discoPing()
    }
}

struct TailcatExperimentBridgeAdapter {
    let isAvailable: Bool
    let generatePrivateKey: () throws -> String
    let publicKey: (String) throws -> String

    static let live = TailcatExperimentBridgeAdapter(
        isAvailable: MimiTailcatBridge.isAvailable,
        generatePrivateKey: { try MimiTailcatBridge.generatePrivateKey() },
        publicKey: { try MimiTailcatBridge.publicKey(privateKey: $0) }
    )
}

protocol TailcatProxyProtocol: AnyObject {
    var localEndpoint: String { get }
    func discoPing(timeoutSeconds: Int) throws -> String
    func close() throws
}

extension MimiTailcatProxy: TailcatProxyProtocol {}

actor TailcatExperimentRuntime: TailcatExperimentRuntimeProtocol {
    private struct Configuration {
        let address: String
        let privateKey: String
    }

    private struct PreparedProxy {
        let endpoint: String
        let previousConfiguration: Configuration?
    }

    typealias ProxyFactory = @Sendable (String, String, Int) throws -> any TailcatProxyProtocol

    private let proxyFactory: ProxyFactory
    private var proxy: (any TailcatProxyProtocol)?
    private var configuration: Configuration?
    private var preparedProxy: PreparedProxy?

    init(proxyFactory: @escaping ProxyFactory = { address, privateKey, remotePort in
        try MimiTailcatBridge.startProxy(
            address: address,
            privateKey: privateKey,
            remotePort: remotePort
        )
    }) {
        self.proxyFactory = proxyFactory
    }

    func start(address: String, privateKey: String) async throws -> String {
        try Task.checkCancellation()
        try stop()
        let nextConfiguration = Configuration(address: address, privateKey: privateKey)
        let nextProxy = try startProxy(configuration: nextConfiguration)
        proxy = nextProxy
        configuration = nextConfiguration
        guard !Task.isCancelled else {
            try stop()
            throw CancellationError()
        }
        return nextProxy.localEndpoint
    }

    func prepare(address: String, privateKey: String) async throws -> String {
        try Task.checkCancellation()
        // 同一次配对事务里从临时配对节点切到稳定节点时，直接关闭前一个候选代理并继承最初的回滚配置，
        // 避免先白白重连旧稳定节点、下一毫秒又撕毁重连导致耗时翻倍与 DERP 同私钥竞争（#1190）。
        let previousConfiguration: Configuration?
        if let preparedProxy {
            previousConfiguration = preparedProxy.previousConfiguration
        } else {
            previousConfiguration = configuration
        }
        try closeCurrentProxy()
        let nextConfiguration = Configuration(address: address, privateKey: privateKey)
        let nextProxy: any TailcatProxyProtocol
        do {
            nextProxy = try startProxy(configuration: nextConfiguration)
        } catch {
            _ = try? restore(configuration: previousConfiguration)
            throw error
        }
        proxy = nextProxy
        configuration = nextConfiguration
        preparedProxy = PreparedProxy(
            endpoint: nextProxy.localEndpoint,
            previousConfiguration: previousConfiguration
        )
        guard !Task.isCancelled else {
            _ = try await discardPrepared(endpoint: nextProxy.localEndpoint)
            throw CancellationError()
        }
        return nextProxy.localEndpoint
    }

    func activatePrepared(endpoint: String) throws {
        guard preparedProxy?.endpoint == endpoint,
              proxy?.localEndpoint == endpoint else {
            throw URLError(.cannotConnectToHost)
        }
        preparedProxy = nil
    }

    @discardableResult
    func discardPrepared(endpoint: String) async throws -> String? {
        guard let preparedProxy, preparedProxy.endpoint == endpoint else {
            return proxy?.localEndpoint
        }
        let previousConfiguration = preparedProxy.previousConfiguration
        try closeCurrentProxy()
        return try restore(configuration: previousConfiguration)
    }

    func hasPrepared(endpoint: String) async -> Bool {
        preparedProxy?.endpoint == endpoint && proxy?.localEndpoint == endpoint
    }

    func currentEndpoint() async -> String? {
        proxy?.localEndpoint
    }

    /// 覆盖 Go forwarder 3s 对冲探测 + 最长 15s 原地 `recoverClient` 握手预算，
    /// 避免在 10s 处提前截断并触发整条本地代理重建。
    static let defaultDiscoPingTimeoutSeconds = 18

    func discoPing() throws -> TailcatDiscoPingPayload {
        try discoPing(timeoutSeconds: Self.defaultDiscoPingTimeoutSeconds)
    }

    func discoPing(timeoutSeconds: Int) throws -> TailcatDiscoPingPayload {
        guard let proxy else { throw URLError(.notConnectedToInternet) }
        let raw = try proxy.discoPing(timeoutSeconds: timeoutSeconds)
        return try JSONDecoder().decode(TailcatDiscoPingPayload.self, from: Data(raw.utf8))
    }

    func stop() throws {
        try closeCurrentProxy()
    }

    func stop(ifCurrentEndpoint endpoint: String) throws {
        guard proxy?.localEndpoint == endpoint else { return }
        try stop()
    }

    private func startProxy(configuration: Configuration) throws -> any TailcatProxyProtocol {
        let nextProxy = try proxyFactory(configuration.address, configuration.privateKey, 8787)
        guard !nextProxy.localEndpoint.isEmpty else {
            try? nextProxy.close()
            throw URLError(.cannotConnectToHost)
        }
        return nextProxy
    }

    private func closeCurrentProxy() throws {
        // 原生 Close 报错时也已释放 forwarder；旧代理及候选回滚记录不能继续作为有效线路。
        defer {
            proxy = nil
            configuration = nil
            preparedProxy = nil
        }
        try proxy?.close()
    }

    @discardableResult
    private func restore(configuration: Configuration?) throws -> String? {
        guard let configuration else { return nil }
        // 同一设备私钥不能同时运行两个原生引擎。候选失败后只能在其关闭后重建旧线路。
        let restoredProxy = try startProxy(configuration: configuration)
        proxy = restoredProxy
        self.configuration = configuration
        return restoredProxy.localEndpoint
    }
}

@MainActor
final class TailcatExperimentController: ObservableObject {
    static let enabledKey = "agentd.tailcatExperiment.enabled.v1"
    static let legacyAddressKey = "agentd.tailcatExperiment.address.v1"
    static let diagnosticsKey = "agentd.tailcatExperiment.diagnostics.v1"

    @Published private(set) var relayChoiceRevision = 0
    @Published private(set) var isEnabled: Bool
    @Published private(set) var address: String
    @Published private(set) var publicKey = ""
    @Published private(set) var state: TailcatExperimentState
    @Published private(set) var diagnostics: [TailcatPathDiagnostic]
    @Published private(set) var connectionFailures: [TailcatConnectionFailure]
    @Published private(set) var activeSessionFailure: TailcatConnectionFailure?
    private var activeSessionFailureProfileID: String?
    private var deferredRouteHost: HostScope?

    /// 托管默认值与用户当前仅使用一次的线路可能不同。失败时要一起恢复。
    private struct PreviousPairingRoute {
        let enabled: Bool
        let address: String
        let legacyAddress: String?
        let temporary: ConnectionProfileRoute?
    }

    private func routeBeforePairing(_ appStore: AppStore, legacyAddress: String?) -> PreviousPairingRoute {
        let temporary: ConnectionProfileRoute?
        if case .usingTemporaryRoute(let route) = state,
           route.usesTailcat == appStore.isTailcatExperimentModeEnabled {
            temporary = route
        } else {
            temporary = nil
        }
        return PreviousPairingRoute(
            enabled: isEnabled, address: address, legacyAddress: legacyAddress, temporary: temporary
        )
    }

    private struct PendingPairing {
        var generation: UInt64
        let previousActiveProfileID: String?
        let stableAddress: String
        let localEndpoint: String
        let profileTarget: PreparedConnectionProfileTarget
        let connectionStartedAt: Date
        let previousRoute: PreviousPairingRoute
        var targetProfileID: String?
        var freeAddress: String? = nil
        var routeChanges: [TailcatProfileRoutes.Change] = []

        func matches(_ prepared: PreparedConnectionSettings) -> Bool {
            prepared.profileTarget == profileTarget && prepared.route.tailcatAddress == stableAddress
                && AgentAPIClient.normalizedEndpoint(prepared.activeEndpoint) == AgentAPIClient.normalizedEndpoint(localEndpoint)
        }
    }

    /// 唯一的任务负责启动、发布和回收代理；每个窗口只持有一份等待权。
    private final class RoutePreparation: @unchecked Sendable {
        let id: UUID
        let generation: UInt64
        let scope: ConnectionProbeScope
        let task: Task<ConnectionProbeScope?, Never>
        private let lock = NSLock()
        private var waiters: Set<UUID> = []

        init(id: UUID, generation: UInt64, scope: ConnectionProbeScope, task: Task<ConnectionProbeScope?, Never>) {
            self.id = id
            self.generation = generation
            self.scope = scope
            self.task = task
        }

        var waiterCount: Int { lock.withLock { waiters.count } }

        func value() async -> ConnectionProbeScope? {
            let id = UUID()
            _ = lock.withLock { waiters.insert(id) }
            defer { release(id, cancelled: false) }
            return await withTaskCancellationHandler {
                let result = await task.value
                return Task.isCancelled ? nil : result
            } onCancel: {
                self.release(id, cancelled: true)
            }
        }

        private func release(_ id: UUID, cancelled: Bool) {
            lock.withLock {
                if waiters.remove(id) != nil, cancelled, waiters.isEmpty { task.cancel() }
            }
        }
    }

    private let defaults: UserDefaults
    private let tokenStore: TokenStore

    private func profileRoutes(_ profileID: String) -> TailcatProfileRoutes {
        TailcatProfileRoutes(profileID: profileID, defaults: defaults, tokenStore: tokenStore)
    }

    private weak var appStore: AppStore?
    private let runtime: any TailcatExperimentRuntimeProtocol
    private let localEndpointProbe: @Sendable (String) async -> Bool
    private let bridge: TailcatExperimentBridgeAdapter
    private let managedPairingAuthorizer: (any ManagedConnectionPairingAuthorizing)?
    private let managedConnectionEventReporter: (any ManagedConnectionEventReporting)?
    private let now: () -> Date
    private let appVersion: () -> String
    private let networkEnvironment: () -> TailcatNetworkEnvironment
    private var generation: UInt64 = 0
    private var preparationTask: RoutePreparation?
#if DEBUG
    var routePreparationWaiterCountForTesting: Int { preparationTask?.waiterCount ?? 0 }
#endif
    private var pendingPairing: PendingPairing?

    // 准备阶段可以被改选取代。地址暂存后，只有本次凭据提交或回滚才能交还线路。
    private var hasStagedRoute: Bool { pendingPairing?.targetProfileID != nil }

    init(
        appStore: AppStore,
        defaults: UserDefaults = .standard,
        tokenStore: TokenStore = TokenStore(),
        runtime: any TailcatExperimentRuntimeProtocol = TailcatExperimentRuntime(),
        localEndpointProbe: @escaping @Sendable (String) async -> Bool = {
            await TailcatLocalEndpointProbe.isReachable($0)
        },
        bridge: TailcatExperimentBridgeAdapter = .live,
        managedPairingAuthorizer: (any ManagedConnectionPairingAuthorizing)? = nil,
        managedConnectionEventReporter: (any ManagedConnectionEventReporting)? = nil,
        now: @escaping () -> Date = Date.init,
        appVersion: @escaping () -> String = {
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                ?? "unknown"
        },
        networkKind: (() -> TailcatConnectionFailure.NetworkKind)? = nil,
        networkEnvironment: (() -> TailcatNetworkEnvironment)? = nil
    ) {
        let available = bridge.isAvailable
        let initial = Self.startupRoute(appStore: appStore, defaults: defaults, tokenStore: tokenStore, available: available)
        if initial.deferred { deferredRouteHost = appStore.activeHostScope }
        self.defaults = defaults
        self.tokenStore = tokenStore
        self.appStore = appStore
        self.runtime = runtime
        self.localEndpointProbe = localEndpointProbe
        self.bridge = bridge
        self.managedPairingAuthorizer = managedPairingAuthorizer
        self.managedConnectionEventReporter = managedConnectionEventReporter
        self.now = now
        self.appVersion = appVersion
        if let networkEnvironment {
            self.networkEnvironment = networkEnvironment
        } else if let networkKind {
            self.networkEnvironment = {
                TailcatNetworkEnvironment(kind: networkKind(), vpnOrProxyActive: false)
            }
        } else {
            // 在这里就启动监听：路径回调是异步的，等到第一次失败才启动，那条记录只能是 unknown。
            let reader = TailcatNetworkKindReader.shared
            self.networkEnvironment = { reader.currentEnvironment }
        }
        address = initial.address
        diagnostics = Self.loadDiagnostics(defaults: defaults)
        connectionFailures = TailcatConnectionFailureLog.load(defaults: defaults)
        isEnabled = initial.enabled
        if !available {
            state = .unavailable
        } else if !initial.enabled {
            state = .disabled
        } else if initial.address.isEmpty && !initial.deferred {
            state = .needsAddress
        } else {
            state = .starting
        }
        if initial.enabled { appStore.setTailcatExperimentModeEnabled(true) }
        appStore.onTailcatPreflightFailure = { [weak self] error in
            self?.recordConnectionFailure(stage: .preflight, error: error)
        }
    }

    var isAvailable: Bool { bridge.isAvailable }
    var lastDiagnostic: TailcatPathDiagnostic? { diagnostics.first }
    var currentNetworkEnvironment: TailcatNetworkEnvironment { networkEnvironment() }

    func activeFailure(for profileID: String?) -> TailcatConnectionFailure? {
        guard activeSessionFailureProfileID == profileID else { return nil }
        return activeSessionFailure
    }

    func clearActiveSessionFailure() {
        activeSessionFailure = nil
        activeSessionFailureProfileID = nil
    }

    // 兼容早期实验数据和测试入口。正式产品配对只从二维码写入地址。
    func setAddress(_ value: String) {
        guard !hasStagedRoute else { return }
        let nextAddress = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if isEnabled, nextAddress != address {
            // 地址代次改变后旧 loopback 可能随旧引擎关闭；新线路发布前必须保持 fail-closed。
            appStore?.setTailcatExperimentEndpoint(nil)
        }
        address = nextAddress
        if address.isEmpty {
            try? tokenStore.deleteTailcatExperimentAddress()
        } else {
            try? tokenStore.saveTailcatExperimentAddress(address)
        }
        generation &+= 1
        if isEnabled {
            state = address.isEmpty ? .needsAddress : .starting
        }
    }

    @discardableResult
    func setEnabled(_ enabled: Bool, appStore: AppStore) async -> Bool {
        guard !hasStagedRoute else { return false }
        let scope = appStore.activeHostScope
        let activeProfileID = appStore.activeConnectionProfileID
        generation &+= 1
        let operationGeneration = generation
        if !enabled {
            isEnabled = false
            clearActiveSessionFailure()
            if appStore.activeConnectionProfileID == nil {
                defaults.set(false, forKey: Self.enabledKey)
            } else {
                defaults.removeObject(forKey: Self.enabledKey)
                // 回环占位地址（127.0.0.1）不是有效局域网线路；只有真实保存过回退线路时才改写档案。
                if let fallbackRoute = appStore.savedFallbackConnectionRoute {
                    try? appStore.setActiveConnectionProfileRoute(fallbackRoute)
                }
            }
            pendingPairing = nil
            preparationTask?.task.cancel()
            preparationTask = nil
            appStore.setTailcatExperimentEndpoint(nil)
            appStore.setTailcatExperimentModeEnabled(false)
            try? await runtime.stop()
            guard ownsRouteOperation(
                generation: operationGeneration,
                activeProfileID: activeProfileID,
                scope: scope,
                appStore: appStore
            ) else {
                return false
            }
            appStore.setTailcatExperimentEndpoint(nil)
            appStore.setTailcatExperimentModeEnabled(false)
            state = isAvailable ? .disabled : .unavailable
            return true
        }
        guard isAvailable else {
            state = .unavailable
            return false
        }
        if let profileID = appStore.activeConnectionProfileID {
            address = ((try? profileRoutes(profileID).address(.primary)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !address.isEmpty else {
            isEnabled = false
            defaults.set(false, forKey: Self.enabledKey)
            state = .needsAddress
            return false
        }
        isEnabled = true
        if appStore.activeConnectionProfileID == nil {
            defaults.set(true, forKey: Self.enabledKey)
        } else if let profile = appStore.activeConnectionProfile,
                  !profile.connectionRoute.usesTailcat,
                  HostConnectionEndpointPolicy.isLoopbackEndpoint(profile.endpoint) {
            // 历史上误落盘为 lan 的回环档案应立即修复回内置连接，避免建连失败后重启继续误连本机 127.0.0.1。
            try? appStore.setActiveConnectionProfileRoute(.customTailcat)
        }
        let ready = await prepareRoute(appStore: appStore)
        guard ready,
              ownsRouteOperation(
                  generation: operationGeneration,
                  activeProfileID: activeProfileID,
                  scope: scope,
                  appStore: appStore
              ) else {
            return false
        }
        try? appStore.setActiveConnectionProfileRoute(.customTailcat)
        return true
    }

    /// 用户明确选择后只修改本次进程内的活动线路。Profile 的托管默认值保持不变，
    /// 下次启动或用户点击重试时仍回到 Mimi 托管连接。
    @discardableResult
    func useSavedRouteOnce(
        _ route: ConnectionProfileRoute,
        appStore: AppStore
    ) async -> Bool {
        guard !hasStagedRoute else { return false }
        if route == .customTailcat { return await useFreeRouteOnce(appStore: appStore) }
        guard !appStore.requiresRePairing, appStore.activeConnectionProfile?.connectionRoute.isManaged == true,
              appStore.canUseSavedFallback(route) else {
            return false
        }
        let scope = appStore.activeHostScope
        let activeProfileID = appStore.activeConnectionProfileID
        generation &+= 1
        let operationGeneration = generation
        preparationTask?.task.cancel()
        preparationTask = nil
        pendingPairing = nil
        appStore.setTailcatExperimentEndpoint(nil)
        appStore.setTailcatExperimentModeEnabled(false)
        try? await runtime.stop()
        guard ownsRouteOperation(
            generation: operationGeneration,
            activeProfileID: activeProfileID,
            scope: scope,
            appStore: appStore
        ) else {
            return false
        }
        let connected = await appStore.preflightConnection(
            force: true,
            preferredProfileRoute: route
        )
        guard ownsRouteOperation(
            generation: operationGeneration,
            activeProfileID: activeProfileID,
            scope: scope,
            appStore: appStore
        ) else {
            return false
        }
        state = connected
            ? .usingTemporaryRoute(route)
            : .failed(message: appStore.lastError ?? URLError(.cannotConnectToHost).localizedDescription)
        return connected
    }

    @discardableResult
    func retryManagedConnection(appStore: AppStore) async -> Bool {
        guard !hasStagedRoute, !appStore.requiresRePairing,
              appStore.activeConnectionProfile?.connectionRoute.isManaged == true else {
            return false
        }
        let scope = appStore.activeHostScope
        let activeProfileID = appStore.activeConnectionProfileID
        if let profileID = appStore.activeConnectionProfileID {
            address = (try? profileRoutes(profileID).address(.primary)) ?? address
        }
        let routeReady: Bool
        if case .connected = state {
            // 手动重试也必须校验旧端口，不能让 connected 状态绕过恢复。
            routeReady = await recoverRouteFromForeground(
                appStore: appStore,
                refreshPathDiagnosticAfterPreparation: false
            )
        } else {
            // 主动重试临时线路时仍需启动 Tailcat，不能沿用前台恢复的临时线路豁免。
            routeReady = await prepareRoute(appStore: appStore)
        }
        guard routeReady, !hasStagedRoute else { return false }
        let postRouteGeneration = generation
        guard ownsRouteOperation(
            generation: postRouteGeneration,
            activeProfileID: activeProfileID,
            scope: scope,
            appStore: appStore
        ) else {
            return false
        }
        let connected = await appStore.preflightConnection(force: true)
        guard ownsRouteOperation(
            generation: postRouteGeneration,
            activeProfileID: activeProfileID,
            scope: scope,
            appStore: appStore
        ) else {
            return false
        }
        if !connected {
            state = .failed(
                message: appStore.lastError ?? URLError(.cannotConnectToHost).localizedDescription
            )
        }
        return connected
    }

    @discardableResult
    func prepareRoute(appStore: AppStore, forStartup: Bool = false) async -> Bool {
        guard !hasStagedRoute else { return false }
        let scope = ConnectionProbeScope(appStore)
        let routeGeneration = generation
        let ready = await prepareRoute(
            appStore: appStore,
            forceRestart: false,
            refreshPathDiagnosticAfterPreparation: true,
            forStartup: forStartup
        )
        if forStartup, !ready, isEnabled, !Task.isCancelled, generation == routeGeneration,
           scope.canVerify(appStore) {
            let message: String
            switch state {
            case .failed(let failure): message = failure
            case .needsAddress, .unavailable: message = state.connectionMethodSummary
            default: return ready
            }
            appStore.connectionStatus = .failed(message)
            appStore.lastError = message
        }
        return ready
    }

    func recoverRouteAfterNetworkPathChange(appStore: AppStore) async -> Bool {
        guard appStore.tailcatExperimentEndpoint != nil else {
            return await recoverMissingRouteAfterNetworkChange(appStore: appStore)
        }
        return await recoverRouteFromForeground(
            appStore: appStore,
            refreshPathDiagnosticAfterPreparation: false
        )
    }

    func recoverMissingRouteAfterNetworkChange(appStore: AppStore) async -> Bool {
        guard !hasStagedRoute else { return false }
        if isUsingTemporaryFreeRoute(appStore: appStore) {
            return await useFreeRouteOnce(appStore: appStore)
        }
        return await prepareRoute(appStore: appStore, forStartup: true)
    }

    private func isUsingTemporaryFreeRoute(appStore: AppStore) -> Bool {
        if case .usingTemporaryRoute(.customTailcat) = state {
            return true
        }
        if let profile = appStore.activeConnectionProfile, profile.connectionRoute.isManaged,
           !address.isEmpty,
           address == (try? profileRoutes(profile.id).address(.free)),
           address != (try? profileRoutes(profile.id).address(.primary)) {
            // 前台重建失败会发布 .failed，此时地址仍指向本次选用的免费线路。
            return true
        }
        return false
    }

    var hasDeferredStartupRoute: Bool {
        deferredRouteHost != nil && deferredRouteHost == appStore?.activeHostScope && generation == 0
    }

    /// 启动时钥匙串被锁，取回原电脑的凭据后再读取同一档案的线路与地址。
    private func restoreDeferredRoute(appStore: AppStore) -> Bool {
        guard hasDeferredStartupRoute else { return true }
        guard appStore.isConfigured, deferredRouteHost == appStore.activeHostScope else { return false }
        let route = Self.startupRoute(appStore: appStore, defaults: defaults, tokenStore: tokenStore, available: isAvailable)
        guard !route.deferred else { return false }
        deferredRouteHost = nil
        address = route.address
        isEnabled = route.enabled
        appStore.setTailcatExperimentModeEnabled(route.enabled)
        if isAvailable {
            state = route.enabled ? (route.address.isEmpty ? .needsAddress : .starting) : .disabled
        }
        return true
    }

    /// 前台恢复只等一轮对冲探测。探测失败时由控制器重建线路，常规诊断仍可等待引擎原地恢复。
    static let foregroundDiscoPingTimeoutSeconds = 3

    /// 本地监听与 Tailcat 引擎都可用时复用线路，避免前台切换打断健康连接。
    /// DiscoPing 不经过 loopback 监听，不能单独证明 App 仍能连接本地代理。
    @discardableResult
    func recoverRouteFromForeground(
        appStore: AppStore,
        refreshPathDiagnosticAfterPreparation: Bool = true
    ) async -> Bool {
        guard !hasStagedRoute, !Task.isCancelled, restoreDeferredRoute(appStore: appStore) else { return false }
        guard isEnabled else { return true }
        if case .usingTemporaryRoute(let route) = state {
            // “仅本次使用”覆盖整个当前进程。前后台切换不应被当成用户主动重试。
            // Tailscale、局域网不经过本地隧道；临时免费线路还依赖它，隧道没了要原样重建。
            guard route.usesTailcat else { return true }
            return await recoverTemporaryFreeRoute(appStore: appStore)
        }
        let capturedGeneration = generation
        if let inFlightPreparation = preparationTask {
            _ = await inFlightPreparation.task.value
        }
        guard !Task.isCancelled, capturedGeneration == generation else { return false }
        let capturedAddress = address
        if case .connected(let endpoint) = state,
           appStore.tailcatExperimentEndpoint == endpoint {
            do {
                let localEndpointReady = await localEndpointProbe(endpoint)
                guard !Task.isCancelled,
                      capturedGeneration == generation,
                      capturedAddress == address,
                      isEnabled else {
                    return false
                }
                if localEndpointReady {
                    _ = try await runtime.discoPing(timeoutSeconds: Self.foregroundDiscoPingTimeoutSeconds)
                    guard !Task.isCancelled,
                          capturedGeneration == generation,
                          capturedAddress == address,
                          isEnabled else {
                        return false
                    }
                    return true
                }
            } catch {
                guard !Task.isCancelled,
                      capturedGeneration == generation,
                      capturedAddress == address,
                      isEnabled else {
                    return false
                }
                recordConnectionFailure(stage: .foregroundProbe, error: error)
            }
        }
        generation &+= 1
        appStore.setTailcatExperimentEndpoint(nil)
        return await prepareRoute(
            appStore: appStore,
            forceRestart: true,
            refreshPathDiagnosticAfterPreparation: refreshPathDiagnosticAfterPreparation
        )
    }

    /// 隧道还能用就不打断连接；否则重建同一条免费线路，不回到 Mimi，档案里的默认线路也不变。
    private func recoverTemporaryFreeRoute(appStore: AppStore) async -> Bool {
        let capturedGeneration = generation
        if let endpoint = appStore.tailcatExperimentEndpoint, await localEndpointProbe(endpoint) {
            guard !Task.isCancelled, capturedGeneration == generation else { return false }
            do {
                _ = try await runtime.discoPing(timeoutSeconds: Self.foregroundDiscoPingTimeoutSeconds)
                guard !Task.isCancelled, capturedGeneration == generation else { return false }
                return true
            } catch {
                guard !Task.isCancelled, capturedGeneration == generation else { return false }
                recordConnectionFailure(stage: .foregroundProbe, error: error)
            }
        }
        guard !Task.isCancelled, capturedGeneration == generation else { return false }
        return await useFreeRouteOnce(appStore: appStore)
    }

    private func prepareRoute(
        appStore: AppStore,
        forceRestart: Bool,
        refreshPathDiagnosticAfterPreparation: Bool,
        forStartup: Bool = false,
        verifyScope: Bool = false
    ) async -> Bool {
        let connectionStartedAt = now()
        guard !hasStagedRoute, !Task.isCancelled, restoreDeferredRoute(appStore: appStore) else { return false }
        let reportsManagedConnection = appStore.activeConnectionProfile?.connectionRoute.isManaged == true
        appStore.setTailcatExperimentModeEnabled(isEnabled)
        guard isAvailable else {
            state = .unavailable
            return false
        }
        guard isEnabled else {
            state = .disabled
            return false
        }
        let capturedAddress = address
        guard !capturedAddress.isEmpty else {
            appStore.setTailcatExperimentEndpoint(nil)
            state = .needsAddress
            return false
        }
        if !forceRestart,
           case .connected(let endpoint) = state,
           appStore.tailcatExperimentEndpoint == endpoint {
            return true
        }

        let capturedGeneration = generation
        let scope = ConnectionProbeScope(appStore)
        func isCurrent() -> Bool {
            generation == capturedGeneration && isEnabled && address == capturedAddress
                && (!(forStartup || verifyScope) || scope.canVerify(appStore))
        }
        guard !Task.isCancelled, isCurrent() else { return false }
        if let existing = preparationTask {
            if existing.generation == capturedGeneration, existing.scope == scope, !existing.task.isCancelled {
                let published = await existing.value()
                if let published {
                    return generation == capturedGeneration && published == ConnectionProbeScope(appStore)
                }
                guard !Task.isCancelled, existing.task.isCancelled, isCurrent() else { return false }
            }
            // 前一个任务连同其回收动作全部退出后再创建新引擎，避免不同代次争用本地代理。
            _ = await existing.task.value
            guard !Task.isCancelled, isCurrent() else { return false }
            return await prepareRoute(
                appStore: appStore, forceRestart: forceRestart,
                refreshPathDiagnosticAfterPreparation: refreshPathDiagnosticAfterPreparation,
                forStartup: forStartup, verifyScope: verifyScope
            )
        }
        state = .starting
        let preparationID = UUID()
        let task = Task<ConnectionProbeScope?, Never> { @MainActor in
            defer {
                if preparationTask?.id == preparationID {
                    preparationTask = nil
                }
            }
            do {
                try Task.checkCancellation()
                let privateKey = try loadOrCreatePrivateKey()
                publicKey = try bridge.publicKey(privateKey)
                let endpoint = try await StartupConnectionRecovery.attempt(retryWhen: { error in
                    guard forStartup else { return false }
                    let reason = TailcatConnectionFailure.Reason(error: error)
                    return reason == .network || reason == .timeout
                }) {
                    guard isCurrent() else { throw CancellationError() }
                    return try await self.runtime.start(address: capturedAddress, privateKey: privateKey)
                }
                guard !Task.isCancelled, isCurrent() else {
                    if !hasStagedRoute, appStore.tailcatExperimentEndpoint != endpoint {
                        try? await runtime.stop(ifCurrentEndpoint: endpoint)
                    }
                    return nil
                }
                appStore.setTailcatExperimentEndpoint(endpoint)
                state = .connected(endpoint: endpoint)
                clearActiveSessionFailure()
                if refreshPathDiagnosticAfterPreparation {
                    Task {
                        await refreshPathDiagnostic(
                            appStore: appStore,
                            reportManagedConnectionEvent: reportsManagedConnection,
                            connectionStartedAt: connectionStartedAt
                        )
                    }
                }
                return ConnectionProbeScope(appStore)
            } catch {
                guard !Task.isCancelled, isCurrent(), !AppStore.isConnectionProbeCancellation(error) else { return nil }
                appStore.setTailcatExperimentEndpoint(nil)
                state = .failed(message: error.localizedDescription)
                recordConnectionFailure(stage: .tunnelStart, error: error)
                enqueueManagedConnectionAttempt(
                    enabled: reportsManagedConnection, path: .unknown, succeeded: false,
                    startedAt: connectionStartedAt, error: error, regionCode: nil
                )
                return nil
            }
        }
        let preparation = RoutePreparation(id: preparationID, generation: capturedGeneration, scope: scope, task: task)
        preparationTask = preparation
        let published = await preparation.value()
        return generation == capturedGeneration && published == ConnectionProbeScope(appStore)
    }

    func preparePairingURL(
        _ url: URL,
        appStore: AppStore,
        selection: ConnectionProfileSelection,
        requiresManagedAuthorization: Bool = false,
        preservingEndpoint: String? = nil
    ) async throws -> PreparedConnectionSettings {
        guard !hasStagedRoute else { throw ConnectionProfileError.operationInProgress }
        let connectionStartedAt = now()
        guard let link = try TailcatPairingLink.parse(url) else {
            throw PairingLinkError.unsupportedURL
        }
        guard isAvailable else {
            throw PairingLinkError.unsupportedURL
        }
        // 先建立免费连接，再由开通流程自动启用中转。扫码入口不决定免费用户能否连接。
        let usesManagedAuthorization = requiresManagedAuthorization || (link.isManagedPairing && link.freePairAddress == nil)
        let stableSelection: ConnectionProfileSelection
        if case .specified(.currentOrNew(let displayName)) = selection,
           appStore.activeConnectionProfileID == nil {
            stableSelection = .specified(.newProfile(id: UUID().uuidString, displayName: displayName ?? ""))
        } else {
            stableSelection = selection
        }
        let nodeProofClient = try? appStore.client()
        let previousRoute = routeBeforePairing(
            appStore, legacyAddress: (try? tokenStore.loadTailcatExperimentAddress()) ?? ""
        )
        let previousActiveProfileID = appStore.activeConnectionProfileID
        var candidateEndpoint: String?
        var claimedManaged = false
        var preparedFreeAddress: String?
        state = .starting
        generation &+= 1
        let operationGeneration = generation
        do {
            let privateKey = try loadOrCreatePrivateKey()
            let clientKey = try bridge.publicKey(privateKey)
            publicKey = clientKey
            // 授权失败尚未触碰健康引擎；只有即将顺序替换时才先关闭旧 endpoint。
            let response: PairingClaimResponse
            if usesManagedAuthorization {
                do {
                    if requiresManagedAuthorization, let freePairAddress = link.freePairAddress {
                        // 免费线路在这里只是备份。它不通时正是最需要 Mimi 的时候，不能挡住开通；
                        // 连上之后对账会再补齐备份。托管授权的检查都在下面，不受影响。
                        do {
                            let free = try await claimThroughPairNode(
                                address: freePairAddress, claim: link.ticket.claimRequest(tailcatClientKey: clientKey),
                                privateKey: privateKey, managed: false, appStore: appStore, generation: operationGeneration,
                                restoresPreviousOnSuccess: true
                            )
                            preparedFreeAddress = free.tailcatAddress
                        } catch {
                            guard TailcatConnectionFailure.shouldRecord(error) else { throw error }
                            try ensureCurrent(operationGeneration)
                        }
                    }
                    response = try await claimManagedPairing(
                        link,
                        clientKey: clientKey,
                        privateKey: privateKey,
                        proofClient: nodeProofClient,
                        appStore: appStore,
                        generation: operationGeneration,
                        onPreparedEndpoint: { candidateEndpoint = $0 }
                    )
                    claimedManaged = true
                } catch {
                    // 自动启用失败由上层保留已连接的免费线路。旧二维码继续沿用旧授权协议。
                    guard !requiresManagedAuthorization,
                          TailcatConnectionFailure.shouldRecord(error),
                          let freePairAddress = link.freePairAddress else {
                        throw error
                    }
                    try ensureCurrent(operationGeneration)
                    response = try await claimThroughPairNode(
                        address: freePairAddress,
                        claim: link.ticket.claimRequest(tailcatClientKey: clientKey),
                        privateKey: privateKey,
                        managed: false,
                        appStore: appStore,
                        generation: operationGeneration,
                        onPreparedEndpoint: { candidateEndpoint = $0 }
                    )
                }
            } else {
                response = try await claimThroughPairNode(
                    address: link.freePairAddress ?? link.pairAddress,
                    claim: link.ticket.claimRequest(tailcatClientKey: clientKey),
                    privateKey: privateKey,
                    managed: false,
                    appStore: appStore,
                    generation: operationGeneration,
                    onPreparedEndpoint: { candidateEndpoint = $0 }
                )
            }
            try ensureCurrent(operationGeneration)
            let stableAddress = response.tailcatAddress?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !stableAddress.isEmpty else {
                throw PairingLinkError.missingTailcatAddress
            }
            let stableEndpoint = try await measurePairingStage(.pairingStableTunnel) {
                try await runtime.prepare(address: stableAddress, privateKey: privateKey)
            }
            candidateEndpoint = stableEndpoint
            try ensureCurrent(operationGeneration)
            // 已连接电脑升级时保留原有备用线路。配对票据中的 loopback 参与签名和 claim，
            // 不能改写票据；只在验证稳定代理后选择档案要保存的规范地址。
            let canonicalEndpoint = try AppStore.validatedEndpoint(
                preservingEndpoint ?? (response.endpoint.isEmpty ? link.ticket.endpoint : response.endpoint)
            )
            // 新建 Tailcat 稳定隧道首次经 DERP 建连常需 4-6 秒，放宽本次配对验证窗口，
            // 避免把已领票的健康电脑误判为 8 秒切换超时（#1190）。
            let prepared = try await measurePairingStage(.pairingGatewayVerification) {
                try await appStore.prepareRoutedConnectionSettings(
                    endpoint: canonicalEndpoint,
                    activeEndpoint: stableEndpoint,
                    tailcatAddress: stableAddress,
                    managed: claimedManaged,
                    token: response.token,
                    selection: stableSelection,
                    preparationTimeout: 16
                )
            }
            try ensureCurrent(operationGeneration)
            pendingPairing = PendingPairing(
                generation: operationGeneration,
                previousActiveProfileID: previousActiveProfileID,
                stableAddress: stableAddress,
                localEndpoint: stableEndpoint,
                profileTarget: prepared.profileTarget,
                connectionStartedAt: connectionStartedAt,
                previousRoute: previousRoute,
                targetProfileID: nil
            )
            pendingPairing?.freeAddress = claimedManaged ? preparedFreeAddress : stableAddress
            candidateEndpoint = nil
            return prepared
        } catch {
            if let candidateEndpoint, !hasStagedRoute {
                try? await runtime.discardPrepared(endpoint: candidateEndpoint)
            }
            await restoreAfterPairingFailure(
                previousRoute: previousRoute,
                expectedGeneration: operationGeneration,
                expectedActiveProfileID: previousActiveProfileID,
                appStore: appStore
            )
            enqueueManagedConnectionAttempt(
                enabled: usesManagedAuthorization,
                path: .unknown,
                succeeded: false,
                startedAt: connectionStartedAt,
                error: error,
                regionCode: nil
            )
            throw error
        }
    }

    private func claimManagedPairing(
        _ link: TailcatPairingLink,
        clientKey: String,
        privateKey: String,
        proofClient: AgentAPIClient?,
        appStore: AppStore,
        generation operationGeneration: UInt64,
        onPreparedEndpoint: (String?) -> Void = { _ in }
    ) async throws -> PairingClaimResponse {
        guard let macInstallationID = link.managedMacInstallationID,
              let macTailcatPublicKey = link.managedMacTailcatPublicKey,
              let pairingMacTailcatPublicKey = link.managedPairTailcatPublicKey,
              let managedPairingAuthorizer
        else {
            throw ManagedConnectionDeviceStoreError.managedQRCodeRequired
        }
        let authorization: ManagedConnectionPairingAuthorization
        do {
            authorization = try await managedPairingAuthorizer.authorizeManagedPairing(
                macInstallationID: macInstallationID,
                macTailcatPublicKey: macTailcatPublicKey,
                pairingMacTailcatPublicKey: pairingMacTailcatPublicKey,
                mobileTailcatPublicKey: clientKey,
                proveNodeOwnership: { [self] challenge in
                    try ensureCurrent(operationGeneration)
                    guard let proofClient else {
                        throw ManagedConnectionDeviceAPIError.rejected(code: "node_public_key_conflict", deviceType: nil, limit: nil)
                    }
                    let endpoint: String
                    if appStore.activeConnectionProfile?.connectionRoute.usesTailcat == true {
                        endpoint = await runtime.currentEndpoint() ?? proofClient.endpoint
                    } else {
                        endpoint = proofClient.endpoint
                    }
                    let host = try await AgentAPIClient(endpoint: endpoint, token: proofClient.token).nodeOwnershipProof(
                        challenge: challenge, macKey: macTailcatPublicKey, pairingMacKey: pairingMacTailcatPublicKey
                    )
                    try ensureCurrent(operationGeneration)
                    return ManagedNodeOwnershipProof(challengeId: challenge.challengeId,
                        mobile: try ManagedNodeOwnership.mobileProof(privateKey: privateKey, publicKey: clientKey, challenge: challenge),
                        mac: host.mac, pairingMac: host.pairingMac)
                }
            )
        } catch ManagedConnectionDeviceStoreError.subscriptionRequired {
            throw TailcatPairingError.managedConnectionRequired
        }
        try ensureCurrent(operationGeneration)
        return try await claimThroughPairNode(
            address: link.pairAddress,
            claim: link.ticket.managedClaimRequest(
                tailcatClientKey: clientKey,
                pairingSessionID: authorization.sessionID,
                managedPairingGrant: authorization.grant
            ),
            privateKey: privateKey,
            managed: true,
            appStore: appStore,
            generation: operationGeneration,
            onPreparedEndpoint: onPreparedEndpoint
        ) {
            managedPairingAuthorizer.didCompleteManagedPairing(authorization)
        }
    }

    /// 连上临时配对节点并领取连接信息。默认在领票成功后保留候选态供下一步 `runtime.prepare(stableAddress)`
    /// 直接接管并继承原始回滚目标，避免中间白白重连旧稳定代理；失败时仍立即回滚。
    private func claimThroughPairNode(
        address: String,
        claim: PairingClaimRequest,
        privateKey: String,
        managed: Bool,
        appStore: AppStore,
        generation operationGeneration: UInt64,
        restoresPreviousOnSuccess: Bool = false,
        onPreparedEndpoint: (String?) -> Void = { _ in },
        onClaimed: () -> Void = {}
    ) async throws -> PairingClaimResponse {
        appStore.setTailcatExperimentEndpoint(nil)
        let endpoint: String
        do {
            endpoint = try await measurePairingStage(.pairingTemporaryTunnel) {
                try await runtime.prepare(address: address, privateKey: privateKey)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // 原始错误留在失败记录里，排查时能和电脑、中继日志对照。
            recordConnectionFailure(stage: .tunnelStart, error: error)
            throw TailcatPairingError.pairNodeUnreachable(managed: managed)
        }
        onPreparedEndpoint(endpoint)
        do {
            try ensureCurrent(operationGeneration)
            let response = try await measurePairingStage(.pairingTicketClaim) {
                try await appStore.pairingClaimClient(endpoint: endpoint).claimPairing(claim)
            }
            try ensureCurrent(operationGeneration)
            onClaimed()
            if restoresPreviousOnSuccess {
                _ = try? await runtime.discardPrepared(endpoint: endpoint)
                onPreparedEndpoint(nil)
            }
            return response
        } catch {
            if !hasStagedRoute { try? await runtime.discardPrepared(endpoint: endpoint) }
            onPreparedEndpoint(nil)
            throw error
        }
    }

    private func measurePairingStage<Value>(
        _ stage: AppDiagnosticStage,
        operation: () async throws -> Value
    ) async rethrows -> Value {
        let start = DispatchTime.now().uptimeNanoseconds
        var result = AppDiagnosticResult.succeeded
        defer {
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            AppDiagnostics.record(stage: stage, result: result, durationMilliseconds: Int(elapsed / 1_000_000))
        }
        do {
            let value = try await operation()
            if Task.isCancelled { result = .cancelled }
            return value
        } catch {
            result = AppStore.isConnectionProbeCancellation(error) ? .cancelled : .failed
            throw error
        }
    }

    func prepareConnectionProfileSwitch(
        id: String,
        appStore: AppStore
    ) async throws -> PreparedConnectionSettings {
        guard !hasStagedRoute else { throw ConnectionProfileError.operationInProgress }
        guard let profile = appStore.connectionProfiles.first(where: { $0.id == id }) else {
            throw ConnectionProfileError.notFound
        }
        guard profile.connectionRoute.usesTailcat else {
            return try await appStore.prepareConnectionProfileSwitch(id: id)
        }
        let targetAddress = try profileRoutes(id).address(.primary)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return try await prepareTailcatProfileRoute(
            profile: profile,
            targetAddress: targetAddress,
            managed: profile.connectionRoute.isManaged,
            appStore: appStore
        )
    }

    /// 用户在手机上改回免费线路。走和切换电脑同一条准备路径：先在候选线路上确认连到的还是这台电脑，
    /// 通过后才提交；失败时托管线路和保存的地址都不变。免费地址继续保留，之后还能一键启用 Mimi。
    func prepareFreeRouteSwitch(appStore: AppStore) async throws -> PreparedConnectionSettings {
        guard !hasStagedRoute else { throw ConnectionProfileError.operationInProgress }
        guard let profile = appStore.activeConnectionProfile, profile.connectionRoute.isManaged else {
            throw ConnectionProfileError.notFound
        }
        return try await prepareTailcatProfileRoute(
            profile: profile,
            targetAddress: profileRoutes(profile.id).address(.free)
                .trimmingCharacters(in: .whitespacesAndNewlines),
            managed: false,
            appStore: appStore
        )
    }

    private func prepareTailcatProfileRoute(
        profile: ConnectionProfile,
        targetAddress: String,
        managed: Bool,
        appStore: AppStore
    ) async throws -> PreparedConnectionSettings {
        guard !targetAddress.isEmpty else {
            throw PairingLinkError.missingTailcatAddress
        }
        let previousRoute = routeBeforePairing(appStore, legacyAddress: nil)
        let previousActiveProfileID = appStore.activeConnectionProfileID
        var candidateEndpoint: String?
        generation &+= 1
        let operationGeneration = generation
        state = .starting
        do {
            appStore.setTailcatExperimentEndpoint(nil)
            let endpoint = try await runtime.prepare(
                address: targetAddress,
                privateKey: try loadOrCreatePrivateKey()
            )
            candidateEndpoint = endpoint
            try ensureCurrent(operationGeneration)
            let prepared = try await appStore.prepareConnectionProfileSwitch(
                id: profile.id,
                activeEndpoint: endpoint,
                tailcatAddress: targetAddress,
                managed: managed
            )
            try ensureCurrent(operationGeneration)
            pendingPairing = PendingPairing(
                generation: operationGeneration,
                previousActiveProfileID: previousActiveProfileID,
                stableAddress: targetAddress,
                localEndpoint: endpoint,
                profileTarget: prepared.profileTarget,
                connectionStartedAt: now(),
                previousRoute: previousRoute,
                targetProfileID: nil
            )
            return prepared
        } catch {
            if let candidateEndpoint, !hasStagedRoute {
                try? await runtime.discardPrepared(endpoint: candidateEndpoint)
            }
            await restoreAfterPairingFailure(
                previousRoute: previousRoute,
                expectedGeneration: operationGeneration,
                expectedActiveProfileID: previousActiveProfileID,
                appStore: appStore
            )
            throw error
        }
    }

    func stagePreparedRouteIfNeeded(_ prepared: PreparedConnectionSettings, appStore: AppStore) async throws {
        guard !hasStagedRoute else { throw ConnectionProfileError.operationInProgress }
        guard prepared.route.usesTailcat else { return }
        guard var pendingPairing,
              pendingPairing.generation == generation,
              pendingPairing.matches(prepared)
        else { throw CancellationError() }
        guard await runtime.hasPrepared(endpoint: pendingPairing.localEndpoint) else {
            throw URLError(.cannotConnectToHost)
        }
        guard !Task.isCancelled,
              generation == pendingPairing.generation,
              pendingPairing.previousActiveProfileID == appStore.activeConnectionProfileID,
              let currentPendingPairing = self.pendingPairing,
              currentPendingPairing.generation == pendingPairing.generation,
              currentPendingPairing.localEndpoint == pendingPairing.localEndpoint else {
            throw CancellationError()
        }
        pendingPairing = currentPendingPairing
        let profileID: String
        switch prepared.profileTarget {
        case .existingProfile(let id), .newProfile(let id, _):
            profileID = id
        case .currentOrNew:
            guard let activeProfileID = appStore.activeConnectionProfileID else {
                throw ConnectionProfileError.notFound
            }
            profileID = activeProfileID
        }
        do {
            pendingPairing.routeChanges = try profileRoutes(profileID).stage(
                primary: pendingPairing.stableAddress, free: pendingPairing.freeAddress
            )
        } catch {
            _ = try? await runtime.discardPrepared(endpoint: pendingPairing.localEndpoint)
            guard ownsPendingPairing(
                pendingPairing,
                expectedActiveProfileID: pendingPairing.previousActiveProfileID,
                appStore: appStore
            ) else {
                throw error
            }
            self.pendingPairing = nil
            await restoreAfterPairingFailure(
                previousRoute: pendingPairing.previousRoute,
                expectedGeneration: pendingPairing.generation,
                expectedActiveProfileID: pendingPairing.previousActiveProfileID,
                appStore: appStore
            )
            throw error
        }
        // 使暂存前已经发出的探测和重建失效，迟到的回包不能接管候选隧道。
        generation &+= 1
        pendingPairing.generation = generation
        pendingPairing.targetProfileID = profileID
        self.pendingPairing = pendingPairing
    }

    func commitPreparedRouteIfNeeded(_ prepared: PreparedConnectionSettings, appStore: AppStore) async {
        guard prepared.route.usesTailcat else {
            guard !hasStagedRoute else { return }
            // AppStore 已切到直连电脑。先同步撤下旧隧道的恢复信息，避免等待关闭时
            // 前台恢复用上一台电脑的地址为当前电脑重启代理。
            pendingPairing = nil
            generation &+= 1
            isEnabled = false
            defaults.removeObject(forKey: Self.enabledKey)
            if let profileID = appStore.activeConnectionProfileID {
                address = ((try? profileRoutes(profileID).address(.primary)) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                address = ""
            }
            appStore.setTailcatExperimentEndpoint(nil)
            appStore.setTailcatExperimentModeEnabled(false)
            state = isAvailable ? .disabled : .unavailable
            try? await runtime.stop()
            return
        }
        guard let pendingPairing else { return }
        let committedProfileID = pendingPairing.targetProfileID ?? pendingPairing.previousActiveProfileID
        guard ownsPendingPairing(
                  pendingPairing,
                  expectedActiveProfileID: committedProfileID,
                  appStore: appStore
              ),
              pendingPairing.matches(prepared)
        else { return }
        if let profileID = pendingPairing.targetProfileID {
            profileRoutes(profileID).commit(pendingPairing.routeChanges)
        }
        // 凭据和档案已属于新电脑。先同步恢复地址，激活结束前继续独占暂存线路，
        // 避免前台恢复、探测或临时切换重启上一台电脑的代理。
        let legacyWasAssigned = pendingPairing.previousRoute.legacyAddress == pendingPairing.stableAddress
        if pendingPairing.targetProfileID != nil,
           appStore.connectionProfiles.count == 1 || legacyWasAssigned {
            try? tokenStore.deleteTailcatExperimentAddress()
            defaults.removeObject(forKey: Self.enabledKey)
        }
        address = pendingPairing.stableAddress
        isEnabled = true
        var activationFailure: Error?
        do {
            try await runtime.activatePrepared(endpoint: pendingPairing.localEndpoint)
        } catch {
            activationFailure = error
        }
        if self.pendingPairing?.generation == pendingPairing.generation {
            self.pendingPairing = nil
        }
        guard ownsOperation(
            generation: pendingPairing.generation,
            activeProfileID: committedProfileID,
            appStore: appStore
        ), self.pendingPairing == nil else {
            if !hasStagedRoute { try? await runtime.stop(ifCurrentEndpoint: pendingPairing.localEndpoint) }
            return
        }
        if let activationFailure {
            // 激活失败不能继续访问未经确认的端点。后续重试只按新电脑的地址重建。
            appStore.setTailcatExperimentEndpoint(nil)
            state = .failed(message: activationFailure.localizedDescription)
            return
        }
        appStore.setTailcatExperimentEndpoint(pendingPairing.localEndpoint)
        appStore.setTailcatExperimentModeEnabled(true)
        state = .connected(endpoint: pendingPairing.localEndpoint)
        clearActiveSessionFailure()
        Task {
            await refreshPathDiagnostic(
                appStore: appStore,
                reportManagedConnectionEvent: prepared.route.profileRoute.isManaged,
                connectionStartedAt: pendingPairing.connectionStartedAt
            )
        }
    }

    func discardPreparedRouteIfNeeded(_ prepared: PreparedConnectionSettings?, appStore: AppStore) async throws {
        guard let pendingPairing, pendingPairing.generation == generation else { return }
        // 切走或退出后仍要回滚本次暂存的地址。只有恢复旧代理和界面时才要求原电脑仍在使用。
        if let prepared {
            guard pendingPairing.matches(prepared) else { return }
        } else {
            guard !hasStagedRoute, pendingPairing.previousActiveProfileID == appStore.activeConnectionProfileID else { return }
        }
        self.pendingPairing = nil
        // 在让出主线程之前处理地址，避免新一轮配对启动后再覆盖它的写入。
        let restoration = Result {
            if let profileID = pendingPairing.targetProfileID {
                try profileRoutes(profileID).rollback(pendingPairing.routeChanges)
            }
        }
        try? await runtime.discardPrepared(endpoint: pendingPairing.localEndpoint)
        guard ownsOperation(
            generation: pendingPairing.generation,
            activeProfileID: pendingPairing.previousActiveProfileID,
            appStore: appStore
        ), self.pendingPairing == nil else { return try restoration.get() }
        await restoreAfterPairingFailure(
            previousRoute: pendingPairing.previousRoute,
            expectedGeneration: pendingPairing.generation,
            expectedActiveProfileID: pendingPairing.previousActiveProfileID,
            appStore: appStore
        )
        try restoration.get()
    }

    func deleteProfileRoute(profileID: String) throws {
        guard pendingPairing?.targetProfileID != profileID else { throw ConnectionProfileError.operationInProgress }
        try tokenStore.deleteTailcatAddress(profileID: profileID)
        try tokenStore.deleteFreeTailcatAddress(profileID: profileID)
        profileRoutes(profileID).removeMarkers()
        clearRelayActivationRequest(profileID: profileID)
        defaults.removeObject(forKey: "mimi.relayChoice." + profileID)
        defaults.removeObject(forKey: "mimi.relayFreeChoice." + profileID)
        defaults.removeObject(forKey: "mimi.computerRelayChoice." + profileID)
    }

    func relayServiceChoice(profileID: String) -> RelayServiceChoice? {
        defaults.string(forKey: "mimi.relayChoice." + profileID).flatMap(RelayServiceChoice.init(rawValue:))
    }

    func selectRelayService(_ choice: RelayServiceChoice?, profileID: String) {
        guard choice != relayServiceChoice(profileID: profileID) else { return }
        defaults.set(choice?.rawValue, forKey: "mimi.relayChoice." + profileID)
        // 选 Mimi 不覆盖原来的免费线路：启用失败或还没开通时，页面要如实显示实际在用的那一项。
        if choice != .mimi { defaults.set(choice?.rawValue, forKey: "mimi.relayFreeChoice." + profileID) }
        relayChoiceRevision &+= 1
    }

    func lastFreeRelayChoice(profileID: String) -> RelayServiceChoice? {
        defaults.string(forKey: "mimi.relayFreeChoice." + profileID).flatMap(RelayServiceChoice.init(rawValue:))
    }

    func computerRelayChoice(profileID: String) -> RelayServiceChoice? {
        defaults.string(forKey: "mimi.computerRelayChoice." + profileID).flatMap(RelayServiceChoice.init(rawValue:))
    }

    /// 记下电脑当前的选择，返回手机是否应该跟随到 Mimi。只认「变成 Mimi」这一下：
    /// 用户在手机上改回免费时电脑仍然选着 Mimi，没有变化就不会被切回去；电脑重新选一次才算新的选择。
    func noteComputerRelayChoice(_ choice: ComputerRelayChoice, profileID: String) -> Bool {
        let previous = computerRelayChoice(profileID: profileID)
        var changed = previous != choice.relay
        defaults.set(choice.relay.rawValue, forKey: "mimi.computerRelayChoice." + profileID)
        if let free = choice.free, free != .mimi, free != lastFreeRelayChoice(profileID: profileID) {
            defaults.set(free.rawValue, forKey: "mimi.relayFreeChoice." + profileID)
            changed = true
        }
        if changed { relayChoiceRevision &+= 1 }
        return choice.relay == .mimi && previous != .mimi
    }

    func relayActivationRequestID(profileID: String) -> UUID {
        let key = "mimi.relayActivation." + profileID
        if let saved = defaults.dictionary(forKey: key),
           let created = saved["created"] as? Date, now().timeIntervalSince(created) < 540,
           let raw = saved["id"] as? String, let id = UUID(uuidString: raw) { return id }
        let id = UUID()
        // 只保存非敏感的幂等请求标识。进程意外退出后可领取原操作结果，避免重复启用。
        defaults.set(["id": id.uuidString, "created": now()], forKey: key)
        return id
    }

    func clearRelayActivationRequest(profileID: String, matching requestID: UUID? = nil) {
        let key = "mimi.relayActivation." + profileID
        if let requestID, defaults.dictionary(forKey: key)?["id"] as? String != requestID.uuidString { return }
        defaults.removeObject(forKey: key)
    }

    func hasFreeRoute(profileID: String) -> Bool {
        !((try? profileRoutes(profileID).address(.free)) ?? "").isEmpty
    }

    /// 先保留同一台电脑的免费授权，服务过期后仍可使用。旧托管档案只在已验证连接上补齐。
    func preserveFreeRoute(appStore: AppStore) async throws {
        guard !hasStagedRoute else { throw ConnectionProfileError.operationInProgress }
        let operationGeneration = generation
        guard let profile = appStore.activeConnectionProfile, !appStore.requiresRePairing else { throw CancellationError() }
        let scope = appStore.activeHostScope
        let freeAddress: String
        if profile.connectionRoute == .customTailcat {
            freeAddress = try profileRoutes(profile.id).address(.primary)
        } else {
            let clientKey = try bridge.publicKey(loadOrCreatePrivateKey())
            freeAddress = try await appStore.client().freeTailcatRoute(clientKey: clientKey)
        }
        try ensureCurrent(operationGeneration)
        guard appStore.activeHostScope == scope, !freeAddress.isEmpty else { throw CancellationError() }
        try tokenStore.saveFreeTailcatAddress(freeAddress, profileID: profile.id)
    }

    /// 只使用已经保存并授权的地址，且验证 installationID 后才切换本次线路。
    func useFreeRouteOnce(appStore: AppStore) async -> Bool {
        guard !hasStagedRoute, let profile = appStore.activeConnectionProfile,
              profile.connectionRoute.isManaged, !appStore.requiresRePairing,
              let freeAddress = try? profileRoutes(profile.id).address(.free), !freeAddress.isEmpty
        else { return false }
        let scope = ConnectionProbeScope(appStore)
        generation &+= 1
        let operationGeneration = generation
        state = .starting
        var candidate: String?
        var activated = false
        do {
            let endpoint = try await runtime.prepare(address: freeAddress, privateKey: loadOrCreatePrivateKey())
            candidate = endpoint
            try ensureCurrent(operationGeneration)
            guard scope.canVerify(appStore) else { throw CancellationError() }
            let prepared = try await appStore.prepareConnectionProfileSwitch(
                id: profile.id, activeEndpoint: endpoint, tailcatAddress: freeAddress, managed: false
            )
            // 只借候选上下文核对电脑身份，不提交为默认线路；释放验证时预热的连接。
            await prepared.hostContext?.discard()
            try ensureCurrent(operationGeneration)
            guard scope.canVerify(appStore) else { throw CancellationError() }
            try await runtime.activatePrepared(endpoint: endpoint)
            activated = true
            try ensureCurrent(operationGeneration)
            guard scope.canVerify(appStore) else { throw CancellationError() }
            appStore.setTailcatExperimentModeEnabled(true)
            appStore.setTailcatExperimentEndpoint(endpoint)
            isEnabled = true
            address = freeAddress
            state = .usingTemporaryRoute(.customTailcat)
            return true
        } catch {
            var restoredEndpoint: String?
            if let candidate, !hasStagedRoute {
                if activated {
                    if appStore.tailcatExperimentEndpoint != candidate {
                        try? await runtime.stop(ifCurrentEndpoint: candidate)
                    }
                } else {
                    restoredEndpoint = try? await runtime.discardPrepared(endpoint: candidate)
                }
            }
            guard scope.canVerify(appStore), generation == operationGeneration else { return false }
            appStore.setTailcatExperimentEndpoint(restoredEndpoint)
            if appStore.acceptsCredentialInvalidation(error) { appStore.markCredentialsInvalid() }
            state = .failed(message: error.localizedDescription)
            return false
        }
    }

    @discardableResult
    func refreshPathDiagnostic(
        appStore: AppStore? = nil,
        reportManagedConnectionEvent: Bool = false,
        connectionStartedAt: Date? = nil,
        reconnectIfNeeded: Bool = false
    ) async -> TailcatPathMeasurement? {
        guard !hasStagedRoute, isEnabled, appStore?.isTailcatExperimentModeEnabled != false else { return nil }
        if case .usingTemporaryRoute(let route) = state, !route.usesTailcat { return nil }
        var capturedGeneration = generation
        var scope = appStore.map(ConnectionProbeScope.init)
        func isCurrent() -> Bool {
            !Task.isCancelled && generation == capturedGeneration && appStore.map(ConnectionProbeScope.init) == scope
        }
        if reconnectIfNeeded, let appStore,
           await runtime.currentEndpoint() == nil || appStore.tailcatExperimentEndpoint == nil {
            guard isCurrent(), let startingScope = scope, startingScope.canVerify(appStore) else { return nil }
            let rebuiltRoute: Bool
            if isUsingTemporaryFreeRoute(appStore: appStore) {
                capturedGeneration &+= 1
                rebuiltRoute = await useFreeRouteOnce(appStore: appStore)
            } else {
                rebuiltRoute = await prepareRoute(
                    appStore: appStore,
                    forceRestart: true,
                    refreshPathDiagnosticAfterPreparation: false,
                    verifyScope: true
                )
            }
            // 本次重建可以更新本地端点，主机和凭据必须仍属于发起探测时的连接。
            guard !Task.isCancelled,
                  generation == capturedGeneration,
                  startingScope.canVerifyAfterRouteChange(appStore) else {
                return nil
            }
            scope = ConnectionProbeScope(appStore)
            if !rebuiltRoute {
                let diagnostic = TailcatPathDiagnostic(
                    id: UUID(),
                    checkedAt: now(),
                    path: "failed",
                    latencyMillis: nil,
                    derpRegionCode: nil,
                    succeeded: false,
                    requestLatencyMillis: nil,
                    requestSucceeded: false
                )
                diagnostics.insert(diagnostic, at: 0)
                diagnostics = Array(diagnostics.prefix(10))
                if let encoded = try? JSONEncoder().encode(diagnostics) {
                    defaults.set(encoded, forKey: Self.diagnosticsKey)
                }
                if case .failed(let failureMessage) = state {
                    appStore.connectionStatus = .failed(failureMessage)
                    appStore.lastError = failureMessage
                }
                return TailcatPathMeasurement(
                    diagnostic: diagnostic, scope: scope, statusRevision: appStore.connectionStatusRevision
                )
            }
        }
        guard isCurrent() else { return nil }
        let statusRevision = appStore?.connectionStatusRevision
        var path = "failed"
        var latencyMillis: Int?
        var derpRegionCode: String?
        var pathSucceeded = false
        var connectionError: Error?
        do {
            let result = try await runtime.discoPing()
            path = result.path
            latencyMillis = result.latencyMillis
            derpRegionCode = result.derpRegionCode
            pathSucceeded = true
        } catch {
            guard isCurrent() else { return nil }
            connectionError = error
            recordConnectionFailure(stage: .routeProbe, error: error)
        }

        guard isCurrent() else { return nil }
        var requestLatencyMillis: Int?
        var requestSucceeded: Bool?
        if let appStore, appStore.isConfigured {
            let startedAt = Date()
            do {
                _ = try await appStore.client().health()
                requestLatencyMillis = max(
                    0,
                    Int((Date().timeIntervalSince(startedAt) * 1_000).rounded())
                )
                requestSucceeded = true
            } catch {
                guard isCurrent() else { return nil }
                requestSucceeded = false
                connectionError = error
                recordConnectionFailure(stage: .requestProbe, error: error, peerReached: pathSucceeded)
            }
        }
        guard isCurrent() else { return nil }
        if pathSucceeded && requestSucceeded != false {
            clearActiveSessionFailure()
            if reconnectIfNeeded, let appStore, !appStore.hasVerifiedActiveTailcatRoute,
               scope?.canVerify(appStore) == true {
                _ = await appStore.preflightConnection(force: true)
                guard isCurrent(), scope?.canVerify(appStore) == true else { return nil }
            }
        }
        let diagnostic = TailcatPathDiagnostic(
            id: UUID(),
            checkedAt: Date(),
            path: path,
            latencyMillis: latencyMillis,
            derpRegionCode: derpRegionCode,
            succeeded: pathSucceeded,
            requestLatencyMillis: requestLatencyMillis,
            requestSucceeded: requestSucceeded
        )
        diagnostics.insert(diagnostic, at: 0)
        diagnostics = Array(diagnostics.prefix(10))
        if let encoded = try? JSONEncoder().encode(diagnostics) {
            defaults.set(encoded, forKey: Self.diagnosticsKey)
        }
        if reportManagedConnectionEvent,
           appStore?.activeConnectionProfile?.connectionRoute.isManaged == true {
            let succeeded = pathSucceeded && requestSucceeded == true
            await reportManagedConnectionAttempt(
                enabled: true,
                path: ManagedConnectionEventPath(tailcatPath: path),
                succeeded: succeeded,
                startedAt: connectionStartedAt ?? diagnostic.checkedAt,
                error: succeeded ? nil : connectionError,
                regionCode: derpRegionCode
            )
        }
        guard isCurrent() else { return nil }
        return TailcatPathMeasurement(diagnostic: diagnostic, scope: scope, statusRevision: statusRevision)
    }

    var redactedDiagnosticsText: String {
        let probes = diagnostics.map { item in
            let request = item.requestSummary.map { " · \($0)" } ?? ""
            return "\(item.checkedAt.formatted(date: .numeric, time: .standard)) · \(item.summary)\(request)"
        }
        return (connectionFailures.map(\.redactedLine) + probes).joined(separator: "\n")
    }

    /// 失败记录是旁路诊断：不改变连接状态，也不上报到任何服务。
    func recordConnectionFailure(stage: TailcatConnectionFailure.Stage, error: Error?, peerReached: Bool = false) {
        guard !Task.isCancelled, TailcatConnectionFailure.shouldRecord(error) else { return }
        let environment = networkEnvironment()
        let reason = TailcatConnectionFailure.Reason(error: error)
        let cause = TailcatConnectionFailure.Cause(
            stage: stage,
            reason: reason,
            network: environment.kind,
            error: error,
            peerReached: peerReached
        )
        let failure = TailcatConnectionFailure(
            id: UUID(),
            occurredAt: now(),
            stage: stage,
            reason: reason,
            network: environment.kind,
            cause: cause,
            vpnOrProxyActive: environment.vpnOrProxyActive
        )
        let currentProfileID = appStore?.activeConnectionProfileID
        let shouldPreserveEarlierPathFailure =
            (stage == .routeProbe || stage == .requestProbe)
            && cause == .unknown
            && activeSessionFailureProfileID == currentProfileID
            && (activeSessionFailure?.stage == .tunnelStart
                || (stage == .requestProbe && !peerReached && activeSessionFailure?.stage == .routeProbe))
        if !shouldPreserveEarlierPathFailure {
            activeSessionFailure = failure
            activeSessionFailureProfileID = currentProfileID
        }
        connectionFailures = Array(([failure] + connectionFailures).prefix(TailcatConnectionFailureLog.capacity))
        TailcatConnectionFailureLog.save(connectionFailures, defaults: defaults)
    }

    private func restoreAfterPairingFailure(
        previousRoute: PreviousPairingRoute,
        expectedGeneration: UInt64,
        expectedActiveProfileID: String?,
        appStore: AppStore
    ) async {
        guard expectedGeneration == generation,
              expectedActiveProfileID == appStore.activeConnectionProfileID else { return }
        let restoredEndpoint = await runtime.currentEndpoint()
        guard expectedGeneration == generation,
              expectedActiveProfileID == appStore.activeConnectionProfileID else { return }
        if let previousLegacyAddress = previousRoute.legacyAddress {
            if previousLegacyAddress.isEmpty {
                try? tokenStore.deleteTailcatExperimentAddress()
            } else {
                try? tokenStore.saveTailcatExperimentAddress(previousLegacyAddress)
            }
        }
        address = previousRoute.address
        isEnabled = previousRoute.enabled
        if previousRoute.legacyAddress != nil {
            defaults.set(previousRoute.enabled, forKey: Self.enabledKey)
        } else {
            defaults.removeObject(forKey: Self.enabledKey)
        }
        if let route = previousRoute.temporary {
            appStore.setTailcatExperimentModeEnabled(route.usesTailcat)
            appStore.setTailcatExperimentEndpoint(route.usesTailcat ? restoredEndpoint : nil)
            state = .usingTemporaryRoute(route)
            return
        }
        guard previousRoute.enabled else {
            appStore.setTailcatExperimentEndpoint(nil)
            appStore.setTailcatExperimentModeEnabled(false)
            state = isAvailable ? .disabled : .unavailable
            return
        }
        appStore.setTailcatExperimentModeEnabled(true)
        // 冷启动时隔离中的地址与缺失地址都会为空。配对失败不能替用户选用直连。
        guard !previousRoute.address.isEmpty else {
            appStore.setTailcatExperimentEndpoint(nil)
            state = .needsAddress
            return
        }
        appStore.setTailcatExperimentEndpoint(restoredEndpoint)
        state = restoredEndpoint.map { .connected(endpoint: $0) } ?? .starting
    }

    private func ensureCurrent(_ expectedGeneration: UInt64) throws {
        guard !Task.isCancelled, expectedGeneration == generation else {
            throw CancellationError()
        }
    }

    private func ownsOperation(
        generation: UInt64,
        activeProfileID: String?,
        appStore: AppStore
    ) -> Bool {
        generation == self.generation && activeProfileID == appStore.activeConnectionProfileID
    }

    private func ownsRouteOperation(
        generation: UInt64,
        activeProfileID: String?,
        scope: HostScope,
        appStore: AppStore
    ) -> Bool {
        !Task.isCancelled
            && ownsOperation(generation: generation, activeProfileID: activeProfileID, appStore: appStore)
            && appStore.activeHostScope == scope
    }

    private func ownsPendingPairing(
        _ candidate: PendingPairing,
        expectedActiveProfileID: String?,
        appStore: AppStore
    ) -> Bool {
        guard ownsOperation(
            generation: candidate.generation,
            activeProfileID: expectedActiveProfileID,
            appStore: appStore
        ), let current = pendingPairing else {
            return false
        }
        return current.generation == candidate.generation
            && current.localEndpoint == candidate.localEndpoint
    }

#if DEBUG
    /// 真机验收用：带这个启动参数的那一次启动删除手机的连接密钥，下次用到时生成新的，
    /// 相当于一台从没用过 Mimi 中转的手机（#973）。之后要重新扫码，电脑才会放行新身份。
    @discardableResult
    static func resetIdentityIfRequested(arguments: [String], tokenStore: TokenStore) -> Bool {
        guard arguments.contains("--debug-reset-tailcat-identity") else { return false }
        return (try? tokenStore.deleteTailcatExperimentPrivateKey()) != nil
    }
#endif

    private func loadOrCreatePrivateKey() throws -> String {
        let saved = try tokenStore.loadTailcatExperimentPrivateKey()
        if !saved.isEmpty { return saved }
        let privateKey = try bridge.generatePrivateKey()
        try tokenStore.saveTailcatExperimentPrivateKey(privateKey)
        return privateKey
    }

    private func reportManagedConnectionAttempt(
        enabled: Bool,
        path: ManagedConnectionEventPath,
        succeeded: Bool,
        startedAt: Date,
        error: Error?,
        regionCode: String?
    ) async {
        guard enabled, let managedConnectionEventReporter else { return }
        let durationMillis = max(0, Int((now().timeIntervalSince(startedAt) * 1_000).rounded()))
        await managedConnectionEventReporter.report(
            ManagedConnectionEvent(
                path: path,
                succeeded: succeeded,
                durationMillis: durationMillis,
                errorCategory: ManagedConnectionEventErrorCategory(error: error),
                regionCode: regionCode,
                appVersion: appVersion()
            )
        )
    }

    private func enqueueManagedConnectionAttempt(
        enabled: Bool,
        path: ManagedConnectionEventPath,
        succeeded: Bool,
        startedAt: Date,
        error: Error?,
        regionCode: String?
    ) {
        guard enabled, managedConnectionEventReporter != nil else { return }
        // 遥测是旁路能力。网络故障时不能让它延迟失败状态和恢复按钮。
        Task { [weak self] in
            await self?.reportManagedConnectionAttempt(
                enabled: true,
                path: path,
                succeeded: succeeded,
                startedAt: startedAt,
                error: error,
                regionCode: regionCode
            )
        }
    }

    private static func loadDiagnostics(defaults: UserDefaults) -> [TailcatPathDiagnostic] {
        guard let data = defaults.data(forKey: diagnosticsKey),
              let decoded = try? JSONDecoder().decode([TailcatPathDiagnostic].self, from: data)
        else { return [] }
        return Array(decoded.prefix(10))
    }
}
