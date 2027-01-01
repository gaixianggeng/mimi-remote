import Foundation

/// 会话属于哪个 Runtime 与连接、端点和 Token 无关。AppStore 按连接档案各持有一份，
/// 跨 bundle 重建（回后台清凭据、Tailcat 换端口、切路由）沿用；只用锁保护，可跨 actor 读。
final class AppServerRuntimeRouteStore: @unchecked Sendable {
    private var lock = NSLock()
    private var runtimeBySessionID: [SessionID: String] = [:]
    private var cwdBySessionID: [SessionID: String] = [:]

    private static func normalizedCWD(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// 同一档案换用候选 bundle 时，把旧表已知的路由与工作目录带进新表（只补缺）。
    func rememberMissing(from other: AppServerRuntimeRouteStore) {
        guard other !== self else { return }
        other.lock.lock()
        let knownRuntimes = other.runtimeBySessionID
        let knownCWDs = other.cwdBySessionID
        other.lock.unlock()
        lock.lock()
        defer { lock.unlock() }
        for (sessionID, runtime) in knownRuntimes where runtimeBySessionID[sessionID] == nil {
            runtimeBySessionID[sessionID] = runtime
        }
        for (sessionID, cwd) in knownCWDs where cwdBySessionID[sessionID] == nil {
            cwdBySessionID[sessionID] = cwd
        }
    }

    func removeAll() {
        lock.lock()
        runtimeBySessionID.removeAll()
        cwdBySessionID.removeAll()
        lock.unlock()
    }

    /// 用本地已知会话（列表缓存、恢复快照）补齐缺失的路由与工作目录（#784、#1687）。
    /// 网络学到的路由优先，这里不覆盖；provider 与 source 都认不出 Runtime 时跳过，不替未知会话写成 Codex。
    func rememberMissing(_ sessions: [AgentSession]) {
        let knownRuntimes = RuntimeFeatureSupport.knownRuntimeProviderSet
        lock.lock()
        defer { lock.unlock() }
        for session in sessions {
            if cwdBySessionID[session.id] == nil,
               let cwd = Self.normalizedCWD(session.dir) {
                cwdBySessionID[session.id] = cwd
            }
            guard runtimeBySessionID[session.id] == nil else { continue }
            if let explicit = session.runtimeProvider?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty {
                runtimeBySessionID[session.id] = CodexAppServerSessionRuntime.normalizedRuntimeProvider(explicit)
                continue
            }
            let source = session.source.trimmingCharacters(in: .whitespacesAndNewlines)
            let sourceRuntime = CodexAppServerSessionRuntime.normalizedRuntimeProvider(source)
            if !source.isEmpty, knownRuntimes.contains(sourceRuntime) {
                runtimeBySessionID[session.id] = sourceRuntime
            }
        }
    }

    func remember(_ session: AgentSession) {
        remember(runtimeProvider: session.runtimeProvider, source: session.source, for: session.id)
        remember(cwd: session.dir, for: session.id)
    }

    func remember(_ sessions: [AgentSession]) {
        for session in sessions {
            remember(session)
        }
    }

    func remember(_ runtimeProvider: String?, for sessionID: SessionID) {
        let runtime = CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider)
        lock.lock()
        runtimeBySessionID[sessionID] = runtime.isEmpty ? "codex" : runtime
        lock.unlock()
    }

    func remember(cwd: String?, for sessionID: SessionID) {
        guard let normalized = Self.normalizedCWD(cwd) else { return }
        lock.lock()
        cwdBySessionID[sessionID] = normalized
        lock.unlock()
    }

    func remember(runtimeProvider: String?, source: String?, for sessionID: SessionID) {
        if let explicit = runtimeProvider?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            // 显式 provider 即使未知也要保留，让后续请求安全失败，不能误投到 Codex。
            remember(explicit, for: sessionID)
            return
        }
        let sourceRuntime = CodexAppServerSessionRuntime.normalizedRuntimeProvider(source)
        let knownRuntimes = RuntimeFeatureSupport.knownRuntimeProviderSet
        remember(knownRuntimes.contains(sourceRuntime) ? sourceRuntime : "codex", for: sessionID)
    }

    func runtimeProvider(for sessionID: SessionID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return runtimeBySessionID[sessionID]
    }

    func cwd(for sessionID: SessionID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return cwdBySessionID[sessionID]
    }

    func remove(sessionID: SessionID) {
        lock.lock()
        runtimeBySessionID.removeValue(forKey: sessionID)
        cwdBySessionID.removeValue(forKey: sessionID)
        lock.unlock()
    }
}

final class AppServerRuntimeBundle {
    /// 原生通道承接的 runtime ID。沿用既有 `deepseek`，不新建 `deepseek-native`，
    /// 以免切断既有路由、收藏与通知身份。
    static let nativeRuntimeProvider = "deepseek"
    static let nativeHarnessProtocol = "harness_native_v1"

    private let appServerRuntimeOrder: [String]
    private let appServerRuntimes: [String: CodexAppServerSessionRuntime]
    private let foregroundConfigProvider: (() async throws -> CodexAppServerConfigResponse)?

    var codex: CodexAppServerSessionRuntime {
        appServerRuntimes["codex"]!
    }

    var claude: CodexAppServerSessionRuntime {
        appServerRuntimes["claude"]!
    }

    /// 除主通道 `codex` 外的所有次级运行时（含常驻适配器通道与原生通道占位）。
    var secondaryRuntimeEntries: [(provider: String, runtime: CodexAppServerSessionRuntime?)] {
        var entries: [(provider: String, runtime: CodexAppServerSessionRuntime?)] = appServerRuntimeOrder
            .filter { $0 != "codex" }
            .compactMap { id in
                appServerRuntimes[id].map { (provider: id, runtime: $0) }
            }
        for nativeID in RuntimeFeatureSupport.nativeRuntimeProviders {
            entries.append((provider: nativeID, runtime: nil))
        }
        return entries
    }

    /// 原生 Harness 接缝。正式 App 总是注入；测试可留空，此时 `deepseek` 显式失败，
    /// 不会回退到任何 actor。
    let harness: HarnessSessionClient?
    /// 默认每个 bundle 一份；App 内由 AppStore 传入跨 bundle 沿用的那份（#784）。
    let routes: AppServerRuntimeRouteStore

    init(
        endpoint: String,
        token: String,
        allowsA2UIArtifact: Bool = false,
        harnessFactory: HarnessSessionClientFactory? = nil,
        routes: AppServerRuntimeRouteStore = AppServerRuntimeRouteStore()
    ) {
        foregroundConfigProvider = {
            try await AgentAPIClient(endpoint: endpoint, token: token).appServerConfig(preferCodex: true)
        }
        let ownerLookup: @Sendable (SessionID) -> String? = { routes.runtimeProvider(for: $0) }
        let cwdLookup: @Sendable (SessionID) -> String? = { routes.cwd(for: $0) }
        let providers = RuntimeFeatureSupport.appServerRuntimeProviders
        var built: [String: CodexAppServerSessionRuntime] = [:]
        for provider in providers {
            built[provider] = CodexAppServerSessionRuntime(
                endpoint: endpoint,
                token: token,
                runtimeProvider: provider,
                allowsA2UIArtifact: allowsA2UIArtifact,
                threadRuntimeOwnerLookup: ownerLookup,
                threadCWDLookup: cwdLookup
            )
        }
        appServerRuntimeOrder = providers
        appServerRuntimes = built
        harness = harnessFactory?(endpoint, token)
        self.routes = routes
    }

    init(
        endpoint: String,
        token: String,
        requestTimeout: TimeInterval = 20,
        allowsA2UIArtifact: Bool = false,
        preparedConfig: CodexAppServerConfigResponse,
        harnessFactory: HarnessSessionClientFactory? = nil,
        configProvider suppliedConfigProvider: (() async throws -> CodexAppServerConfigResponse)? = nil,
        routes: AppServerRuntimeRouteStore = AppServerRuntimeRouteStore(),
        transportFactory: (() -> CodexAppServerTransport)? = nil
    ) {
        let configProvider = suppliedConfigProvider ?? { preparedConfig }
        foregroundConfigProvider = nil
        let transportFactory = transportFactory ?? { URLSessionCodexAppServerTransport() }
        let ownerLookup: @Sendable (SessionID) -> String? = { routes.runtimeProvider(for: $0) }
        let cwdLookup: @Sendable (SessionID) -> String? = { routes.cwd(for: $0) }
        let providers = RuntimeFeatureSupport.appServerRuntimeProviders
        var built: [String: CodexAppServerSessionRuntime] = [:]
        for provider in providers {
            built[provider] = CodexAppServerSessionRuntime(
                endpoint: endpoint,
                token: token,
                runtimeProvider: provider,
                allowsA2UIArtifact: allowsA2UIArtifact,
                transportFactory: transportFactory,
                requestTimeout: requestTimeout,
                initialConfig: preparedConfig.configScope == nil || preparedConfig.configScope == provider ? preparedConfig : nil,
                configProvider: configProvider,
                threadRuntimeOwnerLookup: ownerLookup,
                threadCWDLookup: cwdLookup
            )
        }
        appServerRuntimeOrder = providers
        appServerRuntimes = built
        harness = harnessFactory?(endpoint, token)
        self.routes = routes
    }

    init(
        codexRuntime: CodexAppServerSessionRuntime,
        claudeRuntime: CodexAppServerSessionRuntime,
        additionalRuntimes: [String: CodexAppServerSessionRuntime] = [:],
        harness: HarnessSessionClient? = nil,
        routes: AppServerRuntimeRouteStore = AppServerRuntimeRouteStore(),
        foregroundConfigProvider: (() async throws -> CodexAppServerConfigResponse)? = nil
    ) {
        self.foregroundConfigProvider = foregroundConfigProvider
        var built: [String: CodexAppServerSessionRuntime] = [
            "codex": codexRuntime,
            "claude": claudeRuntime
        ]
        var order = ["codex", "claude"]
        for (rawKey, runtime) in additionalRuntimes {
            let key = CodexAppServerSessionRuntime.normalizedRuntimeProvider(rawKey)
            guard !key.isEmpty else { continue }
            built[key] = runtime
            if !order.contains(key) {
                order.append(key)
            }
        }
        appServerRuntimeOrder = order
        appServerRuntimes = built
        self.harness = harness
        self.routes = routes
        installThreadRuntimeOwnerLookup()
    }

    /// 重新授权翻列表前先问路由表：已知属于另一个 Runtime 的会话不会出现在本通道的列表里（#784）；
    /// 跨 bundle 重建后仍已知工作目录的会话优先走目录作用域列表，避免退化为全局扫描（#1687）。
    private func installThreadRuntimeOwnerLookup() {
        let routes = routes
        let ownerLookup: @Sendable (SessionID) -> String? = { routes.runtimeProvider(for: $0) }
        let cwdLookup: @Sendable (SessionID) -> String? = { routes.cwd(for: $0) }
        let runtimes = Array(appServerRuntimes.values)
        Task {
            for runtime in runtimes {
                await runtime.setThreadRuntimeOwnerLookup(ownerLookup)
                await runtime.setThreadCWDLookup(cwdLookup)
            }
        }
    }

    func setMemberIndexObserver(_ observer: @escaping @Sendable (MemberIndexUpdate) -> Void) {
        let runtimes = Array(appServerRuntimes.values)
        Task {
            for runtime in runtimes { await runtime.setMemberIndexObserver(observer) }
        }
    }

    /// 列表级实时更新：所有 Runtime 对没有被页面订阅的会话收到权威快照时交给同一个观察者（#683）。
    func setSessionIndexObserver(_ observer: (@Sendable (AgentSession) -> Void)?) {
        let runtimes = Array(appServerRuntimes.values)
        Task {
            for runtime in runtimes {
                await runtime.setSessionIndexObserver(observer)
            }
        }
    }

    func setAllowsA2UIArtifact(_ enabled: Bool) {
        Task {
            await syncAllowsA2UIArtifact(enabled)
        }
    }

    func syncAllowsA2UIArtifact(_ enabled: Bool) async {
        let runtimes = Array(appServerRuntimes.values)
        for runtime in runtimes {
            await runtime.setAllowsA2UIArtifact(enabled)
        }
    }

    func setA2UIArtifactObserver(_ observer: (@Sendable (A2UIArtifactEvent) -> Void)?) {
        let runtimes = Array(appServerRuntimes.values)
        Task {
            for runtime in runtimes {
                await runtime.setA2UIArtifactObserver(observer)
            }
        }
    }

    func setBeforeConnectCapabilitySync(_ handler: (@Sendable () async -> Void)?) {
        let runtimes = Array(appServerRuntimes.values)
        Task {
            for runtime in runtimes {
                await runtime.setBeforeConnectCapabilitySync(handler)
            }
        }
    }

    func setUnexpectedDisconnectObserver(_ observer: (@Sendable () -> Void)?) {
        let runtimes = Array(appServerRuntimes.values)
        Task {
            for runtime in runtimes {
                await runtime.setUnexpectedDisconnectObserver(observer)
            }
        }
    }

    /// 该 provider 是否由原生客户端承接；不是则返回 `nil`。
    func nativeClient(for provider: String?) -> HarnessSessionClient? {
        guard let harness else { return nil }
        let normalized = CodexAppServerSessionRuntime.normalizedRuntimeProvider(provider)
        return normalized == Self.nativeRuntimeProvider ? harness : nil
    }

    func nativeClient(forSessionID sessionID: SessionID) -> HarnessSessionClient? {
        nativeClient(for: routes.runtimeProvider(for: sessionID))
    }

    func runtime(for provider: String?) throws -> CodexAppServerSessionRuntime {
        let normalized = CodexAppServerSessionRuntime.normalizedRuntimeProvider(provider)
        if normalized == Self.nativeRuntimeProvider {
            throw HarnessNativeUnavailableError.routedNatively(runtimeProvider: normalized)
        }
        guard let matched = appServerRuntimes[normalized] else {
            throw CodexAppServerSessionRuntimeError.gatewayUnavailable
        }
        return matched
    }

    func runtime(forSessionID sessionID: SessionID) throws -> CodexAppServerSessionRuntime {
        try runtime(for: routes.runtimeProvider(for: sessionID))
    }

    /// 旧服务的通道 ID 不一定是运行时名称，识别方式和实际网关选择保持一致。
    private static func matchesRuntime(_ runtime: String, channel: CodexAppServerChannelMetadata) -> Bool {
        CodexAppServerSessionRuntime.normalizedRuntimeProvider(channel.runtimeID ?? channel.id) == runtime ||
            CodexAppServerSessionRuntime.normalizedRuntimeProvider(channel.provider) == runtime
    }

    static func preferredAvailableRuntimeProvider(in config: CodexAppServerConfigResponse) -> String? {
        let codexChannel = config.channels.first {
            matchesRuntime("codex", channel: $0)
        }
        if codexChannel?.gatewayAvailable == true
            || (config.channels.isEmpty && config.runtime.gatewayAvailable) {
            return "codex"
        }
        return config.channels.lazy
            .filter(\.gatewayAvailable)
            .map { CodexAppServerSessionRuntime.normalizedRuntimeProvider($0.runtimeID ?? $0.provider) }
            .first { !$0.isEmpty }
    }

    static func nativeHarnessChannel(
        in config: CodexAppServerConfigResponse
    ) -> CodexAppServerChannelMetadata? {
        config.channels.first {
            CodexAppServerSessionRuntime.normalizedRuntimeProvider($0.runtimeID ?? $0.id)
                == nativeRuntimeProvider
        }
    }

    static func nativeHarnessIsConfigured(
        in config: CodexAppServerConfigResponse
    ) throws -> Bool {
        guard let channel = nativeHarnessChannel(in: config),
              channel.enabled != false else { return false }
        guard channel.type == "harness_native",
              channel.protocolName == nativeHarnessProtocol else {
            throw HarnessNativeUnavailableError.agentdUpgradeRequired
        }
        return channel.gatewayAvailable
    }

    /// 多个 Runtime 共享同一份 channels 快照。记录安装快照时各自丢弃配置的次数，
    /// 任一 Runtime 后来丢过配置（断线、换代、daemon 重载）就说明这份快照不再可信。
    private struct ConfigGeneration: Equatable {
        var sequences: [String: UInt64]

        var isInitialZero: Bool {
            sequences.values.allSatisfy { $0 == 0 }
        }
    }

    private struct ConfigRefreshResult {
        let snapshot: CodexAppServerConfigResponse
        let basis: ConfigGeneration
    }

    private struct ConfigRefresh {
        let id: UUID
        let prefersCodex: Bool
        let task: Task<ConfigRefreshResult, Error>
        let predecessor: Task<ConfigRefreshResult, Error>?
    }

    private let configLock = NSLock()
    private var sharedConfig: CodexAppServerConfigResponse?
    private var installedGeneration: ConfigGeneration?
    private var isRetired = false
    private var configRefresh: ConfigRefresh?

    private func currentConfigGeneration() async -> ConfigGeneration {
        var sequences: [String: UInt64] = [:]
        for provider in appServerRuntimeOrder {
            if let runtime = appServerRuntimes[provider] {
                sequences[provider] = await runtime.configInvalidationSequence
            }
        }
        return ConfigGeneration(sequences: sequences)
    }

    private func cachedConfigIfStillValid() async -> CodexAppServerConfigResponse? {
        let generation = await currentConfigGeneration()
        let snapshot = await codex.configSnapshot()
        return configLock.withLock {
            guard !isRetired else { return nil }
            guard let installedGeneration else {
                guard generation.isInitialZero, let snapshot, snapshot.configScope == nil else {
                    return nil
                }
                self.installedGeneration = generation
                sharedConfig = snapshot
                return snapshot
            }
            guard installedGeneration == generation, let sharedConfig else { return nil }
            return sharedConfig
        }
    }

    func currentConfiguration() async throws -> CodexAppServerConfigResponse {
        if let cached = await cachedConfigIfStillValid() { return cached }
        return try await readConfiguration()
    }

    func refreshConfiguration() async throws {
        _ = try await readConfiguration()
    }

    func channelAvailable(runtimeProvider: String) async throws -> Bool {
        Self.channelAvailable(runtimeProvider: runtimeProvider, in: try await currentConfiguration())
    }

    func channelDiagnostics() async -> [String: RuntimeChannelDiagnostic] {
        guard let config = try? await currentConfiguration() else {
            return [:]
        }
        return Self.channelDiagnostics(in: config)
    }

    static func channelDiagnostics(in config: CodexAppServerConfigResponse) -> [String: RuntimeChannelDiagnostic] {
        var result: [String: RuntimeChannelDiagnostic] = [:]
        for channel in config.channels {
            if let diagnostic = RuntimeChannelDiagnostic.from(channel: channel) {
                result[diagnostic.provider] = diagnostic
            }
        }
        return result
    }

    func nativeHarnessConfigured() async throws -> Bool {
        try Self.nativeHarnessIsConfigured(in: try await currentConfiguration())
    }

    static func channelAvailable(
        runtimeProvider raw: String,
        in config: CodexAppServerConfigResponse
    ) -> Bool {
        let runtime = CodexAppServerSessionRuntime.normalizedRuntimeProvider(raw)
        if runtime == "codex" {
            let channel = config.channels.first {
                matchesRuntime("codex", channel: $0)
            }
            return channel?.gatewayAvailable
                ?? (config.channels.isEmpty && config.runtime.gatewayAvailable)
        }
        return config.channels.contains { channel in
            matchesRuntime(runtime, channel: channel) && channel.gatewayAvailable
        }
    }

    @discardableResult
    func readConfiguration() async throws -> CodexAppServerConfigResponse {
        try await refreshConfigurationSnapshot(preferCodex: false)
    }

    private func refreshConfigurationSnapshot(preferCodex: Bool) async throws -> CodexAppServerConfigResponse {
        let refresh = try startConfigRefresh(preferCodex: preferCodex)
        if preferCodex || !refresh.prefersCodex {
            return try await configurationResult(refresh)
        }

        // 全量调用可复用旧主机返回的完整响应。局部查询失败或只返回 Codex 时，发一次自己的全量请求。
        do {
            let snapshot = try await configurationResult(refresh)
            if snapshot.configScope == nil { return snapshot }
        } catch {
            try Task.checkCancellation()
        }
        let fullRefresh = try startConfigRefresh(preferCodex: false, joinsPreferred: false)
        return try await configurationResult(fullRefresh)
    }

    private func startConfigRefresh(preferCodex: Bool, joinsPreferred: Bool = true) throws -> ConfigRefresh {
        try configLock.withLock {
            guard !isRetired, !Task.isCancelled else { throw CancellationError() }
            if let configRefresh, joinsPreferred || !configRefresh.prefersCodex { return configRefresh }
            let predecessor = configRefresh?.task
            let id = UUID()
            let usesPreferredQuery = preferCodex && foregroundConfigProvider != nil
            let task = Task {
                defer { configLock.withLock { if configRefresh?.id == id { configRefresh = nil } } }
                // 若又有一个局部请求抢先进入，先让它收尾，再创建全量查询，避免互相覆盖 Codex 配置。
                if let predecessor { _ = await predecessor.result }
                try Task.checkCancellation()
                return try await fetchConfiguration(preferCodex: usesPreferredQuery)
            }
            let refresh = ConfigRefresh(id: id, prefersCodex: usesPreferredQuery, task: task, predecessor: predecessor)
            configRefresh = refresh
            return refresh
        }
    }

    private func configurationResult(_ refresh: ConfigRefresh) async throws -> CodexAppServerConfigResponse {
        let result = try await refresh.task.value
        try await checkConfigBasis(result.basis)
        return result.snapshot
    }

    private func checkConfigBasis(_ basis: ConfigGeneration) async throws {
        guard await currentConfigGeneration() == basis,
              configLock.withLock({ !isRetired }), !Task.isCancelled else { throw CancellationError() }
    }

    private func fetchConfiguration(preferCodex: Bool) async throws -> ConfigRefreshResult {
        let basis = await currentConfigGeneration()
        let snapshot: CodexAppServerConfigResponse
        if preferCodex, let foregroundConfigProvider {
            snapshot = try await foregroundConfigProvider()
            guard snapshot.configScope == nil || snapshot.configScope == "codex" else {
                throw AgentAPIError.invalidResponse
            }
        } else {
            snapshot = try await codex.fetchConfigSnapshot()
            guard snapshot.configScope == nil else { throw AgentAPIError.invalidResponse }
        }
        try await checkConfigBasis(basis)
        let providers = snapshot.configScope == nil ? appServerRuntimeOrder : ["codex"]
        for provider in providers {
            guard let runtime = appServerRuntimes[provider], let generation = basis.sequences[provider],
                  await runtime.installConfigSnapshot(snapshot, ifGenerationMatches: generation) else {
                throw CancellationError()
            }
        }
        try await checkConfigBasis(basis)
        if snapshot.configScope == nil {
            try configLock.withLock {
                guard !isRetired, !Task.isCancelled else { throw CancellationError() }
                installedGeneration = basis
                sharedConfig = snapshot
            }
        }
        return ConfigRefreshResult(snapshot: snapshot, basis: basis)
    }

    /// 提前读取首选 Codex 通道的配置，实际网关连接由列表请求建立。
    func prepareForegroundRuntime() async throws -> String? {
        let config: CodexAppServerConfigResponse
        if let cached = await cachedConfigIfStillValid() {
            config = cached
        } else if let cached = await codex.configSnapshot(), cached.configScope == "codex" {
            config = cached
        } else {
            config = try await refreshConfigurationSnapshot(preferCodex: true)
        }
        try Task.checkCancellation()
        guard configLock.withLock({ !isRetired }) else { throw CancellationError() }
        return Self.channelAvailable(runtimeProvider: "codex", in: config) ? "codex" : nil
    }

    /// 主机可用而 AGY 暂不可用时返回局部提示。只在另一条通道实际握手后才允许提交。
    @discardableResult
    func prepareForHostActivation(handshakeTimeout: TimeInterval? = nil) async throws -> String? {
        let deadline = handshakeTimeout.map { Date().addingTimeInterval($0) }
        // 快速配置仅供已就绪的 Codex 握手，其他通道随后共用一次完整发现。
        if let partial = await codex.configSnapshot(), partial.configScope == "codex" {
            guard Self.channelAvailable(runtimeProvider: "codex", in: partial) else { throw AgentAPIError.invalidResponse }
            try await codex.prepareForHostActivation(handshakeTimeout: handshakeTimeout)
            try Task.checkCancellation()
            _ = try? startConfigRefresh(preferCodex: false)
            return nil
        }
        let config = try await currentConfiguration()
        guard let preferred = Self.preferredAvailableRuntimeProvider(in: config) else {
            let diagnostics = Self.channelDiagnostics(in: config)
            if let diagnostic = diagnostics["agy"] ?? diagnostics.values.first {
                throw CodexAppServerSessionRuntimeError.channelUnavailable(diagnostic)
            }
            throw CodexAppServerSessionRuntimeError.gatewayUnavailable
        }
        if preferred == Self.nativeRuntimeProvider {
            guard let harness else {
                throw HarnessNativeUnavailableError.agentdUpgradeRequired
            }
            guard try Self.nativeHarnessIsConfigured(in: config) else {
                throw HarnessNativeUnavailableError.agentdUpgradeRequired
            }
            // 旧配置可能省略 enabled。只有明确禁用 AGY 才可跳过备用通道的实际握手。
            if config.channels.contains(where: { channel in
                channel.enabled != false && !channel.gatewayAvailable && Self.matchesRuntime("agy", channel: channel)
            }) {
                let remaining = deadline?.timeIntervalSinceNow
                if let remaining, remaining <= 0 { throw URLError(.timedOut) }
                try await Self.checkNativeAvailability(harness, remaining: remaining)
                try Task.checkCancellation()
            }
            return nil
        }
        do {
            try await runtime(for: preferred).prepareForHostActivation(handshakeTimeout: handshakeTimeout)
            return nil
        } catch {
            try Task.checkCancellation()
            guard preferred == "agy", CodexAppServerConnectionError.isAgyAdapterFailure(error) else { throw error }
            let remaining = deadline?.timeIntervalSinceNow
            if let remaining, remaining <= 0 { throw URLError(.timedOut) }
            if let alternate = appServerRuntimeOrder.first(where: { provider in
                provider != preferred && config.channels.contains { channel in
                    channel.enabled != false && channel.gatewayAvailable && Self.matchesRuntime(provider, channel: channel)
                }
            }) {
                try await runtime(for: alternate).prepareForHostActivation(handshakeTimeout: remaining)
            } else if let harness, try Self.nativeHarnessIsConfigured(in: config) {
                try await Self.checkNativeAvailability(harness, remaining: remaining)
            } else {
                throw error
            }
            try Task.checkCancellation()
            return UserFacingError(error).message
        }
    }

    private static func checkNativeAvailability(_ harness: HarnessSessionClient, remaining: TimeInterval?) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await harness.channelAvailable() }
            if let remaining {
                group.addTask {
                    try await Task.sleep(for: .seconds(remaining))
                    throw URLError(.timedOut)
                }
            }
            guard try await group.next() == true else { throw CodexAppServerSessionRuntimeError.gatewayUnavailable }
        }
    }

    func shutdownForHostSwitch() async {
        let refresh = configLock.withLock {
            isRetired = true
            return configRefresh
        }
        refresh?.task.cancel()
        refresh?.predecessor?.cancel()
        for provider in appServerRuntimeOrder {
            if let runtime = appServerRuntimes[provider] {
                await runtime.shutdownForHostSwitch()
            }
        }
        await harness?.shutdownForHostSwitch()
    }

    func hasVerifiedLiveConnection(freshWindow: TimeInterval = 5, pingTimeout: TimeInterval = 3) async -> Bool {
        guard configLock.withLock({ !isRetired }) else { return false }
        for provider in appServerRuntimeOrder {
            if let runtime = appServerRuntimes[provider],
               await runtime.hasVerifiedLiveConnection(freshWindow: freshWindow, pingTimeout: pingTimeout) {
                return true
            }
        }
        return false
    }

    func probeActiveConnections(timeout: TimeInterval = 3) async {
        guard configLock.withLock({ !isRetired }) else { return }
        let runtimes = appServerRuntimeOrder.compactMap { appServerRuntimes[$0] }
        await withTaskGroup(of: Void.self) { group in
            for runtime in runtimes {
                group.addTask {
                    await runtime.probeLiveConnectionIfReady(timeout: timeout)
                }
            }
        }
    }
}
