import Foundation

enum RuntimeCapabilityField: Hashable {
    case availability
    case goals
    case permissionInheritance
    case steer
}

@Observable final class RuntimeCapabilityProbeHistory {
    enum CreationProbe {
        case loading(UInt64)
        case failed(String?)
        case checked(since: UInt64)
    }

    private var latestRevision: UInt64 = 0
    private(set) var retiredThrough: UInt64 = 0
    private var lastKnownByProvider: [String: [RuntimeCapabilityField: UInt64]] = [:]
    private var lastAvailabilityError: [String: (revision: UInt64, message: String)] = [:]
    private var lastDiagnosticsRevision: UInt64 = 0
    fileprivate var pendingConfigurationReads: Set<UInt64> = []
    fileprivate var lastConfigurationRead: UInt64 = 0
    fileprivate var disabledByConfiguration: Set<String> = []
    fileprivate var creationResult: CreationProbe = .checked(since: 0)

    var creationProbe: CreationProbe {
        if let pending = pendingConfigurationReads.max(), pending > lastConfigurationRead { return .loading(pending) }
        return creationResult
    }

    fileprivate func finishChannelProbe(_ revision: UInt64) {
        guard case .loading(revision) = creationResult else { return }
        creationResult = .checked(since: revision)
    }

    fileprivate func recordChannelSweep(_ revision: UInt64) {
        // 轮询也可能读到已换代的配置，但不能用旧配置缓存解除全量读取失败的限制。
        guard case let .checked(previous) = creationResult, revision > previous else { return }
        creationResult = .checked(since: revision)
    }

    func begin() -> UInt64 {
        latestRevision += 1
        return latestRevision
    }

    func retire() {
        // 同一主机重置后，旧配置读取和旧健康探测都不能重新授权创建。
        retiredThrough = begin()
        pendingConfigurationReads.removeAll()
        lastConfigurationRead = retiredThrough
        disabledByConfiguration.removeAll()
        creationResult = .checked(since: 0)
        lastKnownByProvider.removeAll()
        lastAvailabilityError.removeAll()
        lastDiagnosticsRevision = 0
    }

    func isActive(_ revision: UInt64) -> Bool {
        revision > retiredThrough
    }

    func accept(_ revision: UInt64, for field: RuntimeCapabilityField, provider: String) -> Bool {
        guard revision > (lastKnownByProvider[provider]?[field] ?? 0) else { return false }
        lastKnownByProvider[provider, default: [:]][field] = revision
        return true
    }

    func hasKnownAvailability(for provider: String) -> Bool {
        lastKnownByProvider[provider]?[.availability] != nil
    }

    func isLatestAvailability(_ revision: UInt64, for provider: String) -> Bool {
        lastKnownByProvider[provider]?[.availability] == revision
    }

    func hasConfirmedAvailability(since revision: UInt64, for provider: String) -> Bool {
        (lastKnownByProvider[provider]?[.availability] ?? 0) >= revision
    }

    fileprivate func recordAvailabilityError(_ error: Error, revision: UInt64, for provider: String) {
        guard revision > (lastAvailabilityError[provider]?.revision ?? 0), !isCancellationError(error) else { return }
        lastAvailabilityError[provider] = (revision, UserFacingError(error).message)
    }

    func availabilityError(since revision: UInt64, for provider: String) -> String? {
        guard let error = lastAvailabilityError[provider], error.revision >= revision else { return nil }
        return error.message
    }

    func acceptDiagnostics(_ revision: UInt64) -> Bool {
        guard revision > lastDiagnosticsRevision else { return false }
        lastDiagnosticsRevision = revision
        return true
    }
}

// 线程目标（thread/goal/*）：按通道声明的能力判断入口，并读写选中会话的目标（#791）。
extension SessionStore {
    func supportsThreadGoals(runtimeProvider: String?) -> Bool {
        RuntimeFeatureSupport.supportsGoals(for: runtimeProvider ?? "codex", declaredBy: threadGoalRuntimeProviders)
    }

    func supportsPreserveThreadPermissions(runtimeProvider: String?) -> Bool {
        RuntimeFeatureSupport.supportsPreserveThreadPermissions(
            for: runtimeProvider ?? "codex",
            declaredBy: preserveThreadPermissionRuntimeProviders
        )
    }

    func supportsTurnSteer(runtimeProvider: String?) -> Bool {
        RuntimeFeatureSupport.supportsTurnSteer(for: runtimeProvider ?? "codex", declaredBy: turnSteerRuntimeProviders)
    }

    private struct RuntimeCapabilityProbe {
        let hostScope: HostScope
        let revision: UInt64
    }

    /// 会话列表允许部分通道探测失败，按本次或更新请求确认的通道分页。
    func availableSessionRuntimeProviders(client: any SessionStoreAPIClient) async -> [String] {
        let probe = beginRuntimeCapabilityProbe(hostScope: appStore.activeHostScope)
        return (try? await probeSessionRuntimeAvailability(using: client, probe: probe).providers) ?? []
    }

    /// 浏览缓存可以跨过一次失败的配置读取，创建只能使用最近一次全量配置之后的确认结果。
    var creationRuntimeProviders: Set<String> {
        guard case let .checked(revision) = runtimeCapabilityProbeHistory.creationProbe else { return [] }
        return availableRuntimeProviders.filter {
            runtimeCapabilityProbeHistory.hasConfirmedAvailability(since: revision, for: $0)
        }
    }

    func refreshCreationRuntimeAvailability(enabledProviders: Set<String>) async throws -> Set<String> {
        Set(try await probeConfiguredRuntimeAvailability(enabledForCreation: enabledProviders).providers)
    }

    var confirmedDisabledListProviders: Set<String> {
        guard case let .checked(revision) = runtimeCapabilityProbeHistory.creationProbe else { return [] }
        return disabledListProviders(since: revision)
    }

    private func disabledListProviders(since revision: UInt64) -> Set<String> {
        let history = runtimeCapabilityProbeHistory
        return Set(RuntimeFeatureSupport.runtimeProviders.filter { provider in
            !availableRuntimeProviders.contains(provider)
                && (history.disabledByConfiguration.contains(provider) || history.hasConfirmedAvailability(since: revision, for: provider))
        })
    }

    func refreshHostDisabledListProviders() async throws -> Set<String> {
        let result = try await probeConfiguredRuntimeAvailability()
        return disabledListProviders(since: result.revision)
    }

    func probeConfiguredRuntimeAvailability(enabledForCreation: Set<String>? = nil) async throws -> (revision: UInt64, providers: [String]) {
#if DEBUG
        if isDebugWorkbenchUISeedActive { return (0, Array(availableRuntimeProviders)) }
#endif
        let probe = try await beginProbeAfterConfigurationRefresh()
        defer { runtimeCapabilityProbeHistory.finishChannelProbe(probe.revision) }
        return try await probeSessionRuntimeAvailability(
            using: clientFactory(), probe: probe, includeDiagnostics: true, enabledForCreation: enabledForCreation
        )
    }

    /// 首屏、会话库与新建表单共用通道探测。只有明确的响应才能更新该主机的可用集合。
    private func probeSessionRuntimeAvailability(
        using client: any SessionStoreAPIClient,
        probe: RuntimeCapabilityProbe,
        includeDiagnostics: Bool = false,
        enabledForCreation: Set<String>? = nil
    ) async throws -> (revision: UInt64, providers: [String]) {
        var observations: [String: [RuntimeCapabilityField: Bool]] = [:]
        var errors: [String: Error] = [:]
        for provider in RuntimeFeatureSupport.runtimeProviders {
            guard isCurrentRuntimeCapabilityProbe(probe) else { throw CancellationError() }
            do {
                let supported = try await probeChannelAvailability(provider, using: client, probe: probe)
                observations[provider] = [.availability: supported]
            } catch {
                errors[provider] = error
            }
        }
        // 表单的空态沿用主机返回的登录或版本诊断。常规列表发现只读取可用性。
        let needsDiagnostics = includeDiagnostics && !observations.values.contains { $0[.availability] == true }
        let diagnostics = needsDiagnostics ? await client.runtimeChannelDiagnostics() : nil
        guard isCurrentRuntimeCapabilityProbe(probe) else { throw CancellationError() }
        let harnessWasAvailable = isNativeHarnessDirectoryEnabled
        applyRuntimeCapabilityObservations(observations, diagnostics: diagnostics, probe: probe)
        runtimeCapabilityProbeHistory.recordChannelSweep(probe.revision)
        if harnessWasAvailable != isNativeHarnessDirectoryEnabled {
            updateNativeHarnessObservation()
        }
        // 晚返回的轮询也读取胜出的逐通道结果；本轮失败时不能借用更早的缓存。
        let confirmed = RuntimeFeatureSupport.runtimeProviders.filter {
            runtimeCapabilityProbeHistory.hasConfirmedAvailability(since: probe.revision, for: $0)
        }
        let available = confirmed.filter { availableRuntimeProviders.contains($0) }
        if let enabledForCreation {
            let unresolved = RuntimeFeatureSupport.runtimeProviders.filter { !confirmed.contains($0) }
            if enabledForCreation.isDisjoint(with: available),
               let error = unresolved.filter(enabledForCreation.contains).compactMap({ errors[$0] }).first { throw error }
            if available.isEmpty, let error = unresolved.compactMap({ errors[$0] }).first { throw error }
        }
        return (probe.revision, available)
    }

    func updateNativeHarnessObservation() {
        if isNativeHarnessDirectoryEnabled {
            installNativeHarnessHostEvents()
        } else {
            stopNativeHarnessHostEvents(onlyIfUnavailable: true)
            stopNativeHarnessDirectory()
        }
    }

    /// 聚合刷新与单通道重试共用同一套判定。未知探测不覆盖已知结果。
    func refreshRuntimeChannelCapabilities(
        using client: any SessionStoreAPIClient,
        hostScope: HostScope
    ) async -> Bool {
        let probe = beginRuntimeCapabilityProbe(hostScope: hostScope)
        var observations: [String: [RuntimeCapabilityField: Bool]] = [:]
        for provider in RuntimeFeatureSupport.runtimeProviders {
            guard isCurrentRuntimeCapabilityProbe(probe) else { return false }
            observations[provider] = await observeRuntimeCapabilities(provider, using: client, probe: probe)
        }
        guard isCurrentRuntimeCapabilityProbe(probe) else { return false }
        let diagnostics = await client.runtimeChannelDiagnostics()
        guard isCurrentRuntimeCapabilityProbe(probe) else { return false }
        applyRuntimeCapabilityObservations(observations, diagnostics: diagnostics, probe: probe)
        runtimeCapabilityProbeHistory.recordChannelSweep(probe.revision)
        return true
    }

    /// 用户重试单个通道时先重读配置。后续只用发起时捕获的客户端。
    func retryRuntimeAvailability(_ runtimeProvider: String) async -> Bool {
        let provider = Self.normalizedRuntimeProvider(runtimeProvider)
        guard RuntimeFeatureSupport.runtimeProviders.contains(provider), !Task.isCancelled else { return false }
        guard let client = try? clientFactory() else { return false }
        let hasConfiguration = appStore.activeRuntimeBundle != nil
        let probe: RuntimeCapabilityProbe
        if hasConfiguration {
            guard let refreshed = try? await beginProbeAfterConfigurationRefresh() else { return false }
            probe = refreshed
        } else {
            probe = beginRuntimeCapabilityProbe(hostScope: appStore.activeHostScope)
        }
        defer { runtimeCapabilityProbeHistory.finishChannelProbe(probe.revision) }
        let target = await observeRuntimeCapabilities(provider, using: client, probe: probe)
        var observations = [provider: target]
        if hasConfiguration {
            // 电脑配置是整份替换。重核其他通道的可用性，避免「+」继续使用旧的默认项。
            for other in RuntimeFeatureSupport.runtimeProviders where other != provider {
                guard isCurrentRuntimeCapabilityProbe(probe) else { return false }
                if let available = try? await probeChannelAvailability(other, using: client, probe: probe) {
                    observations[other] = [.availability: available]
                }
            }
        }
        guard isCurrentRuntimeCapabilityProbe(probe) else { return false }
        let diagnostics = await client.runtimeChannelDiagnostics()
        guard isCurrentRuntimeCapabilityProbe(probe) else { return false }
        let harnessWasAvailable = isNativeHarnessDirectoryEnabled
        applyRuntimeCapabilityObservations(observations, diagnostics: diagnostics, probe: probe)
        if harnessWasAvailable != isNativeHarnessDirectoryEnabled ||
            (provider == Self.nativeHarnessRuntimeProvider && target[.availability] != nil) {
            updateNativeHarnessObservation()
        }
        // 一个过时的重试不能借用较新请求的成功来切换页面筛选。
        return runtimeCapabilityProbeHistory.isLatestAvailability(probe.revision, for: provider)
            && isRuntimeAvailable(provider)
    }

    private func beginProbeAfterConfigurationRefresh() async throws -> RuntimeCapabilityProbe {
        let scope = appStore.activeHostScope
        let history = runtimeCapabilityProbeHistory
        let read = beginRuntimeCapabilityProbe(hostScope: scope)
        history.pendingConfigurationReads.insert(read.revision)
        defer { history.pendingConfigurationReads.remove(read.revision) }
        let config: CodexAppServerConfigResponse?
        do {
            config = try await appStore.activeRuntimeBundle?.readConfigurationCheckingGeneration()
        } catch {
            guard isCurrentRuntimeCapabilityProbe(read) else { throw CancellationError() }
            let invalidated = error is AppServerRuntimeBundle.ConfigurationInvalidated
            if (invalidated || !isCancellationError(error)), history.lastConfigurationRead < read.revision {
                history.lastConfigurationRead = read.revision
                // 同主机连接换代时保留浏览缓存，只有下一次全量读取成功才能重新授权创建。
                history.creationResult = .failed(invalidated ? nil : UserFacingError(error).message)
            }
            if invalidated { throw CancellationError() }
            throw error
        }
        guard isCurrentRuntimeCapabilityProbe(read) else { throw CancellationError() }
        if read.revision < history.lastConfigurationRead {
            // 同主机并发读取可能共用请求。晚恢复的调用只探测当前配置，不再安装较早的通道状态。
            if case .failed = history.creationResult { throw CancellationError() }
            return beginRuntimeCapabilityProbe(hostScope: scope)
        }
        history.lastConfigurationRead = read.revision
        // 等待配置期间轮询可以提交旧快照，序号必须按实际开始读取通道的顺序分配。
        history.disabledByConfiguration.removeAll()
        if let config {
            // 新配置已撤下的通道不能留给工作区「+」。即使后续健康探测抛错，
            // 更早的轮询也不能恢复旧通道。配置与后续探测各自按取得结果的顺序生效。
            let unavailable = RuntimeFeatureSupport.runtimeProviders.filter {
                !AppServerRuntimeBundle.channelAvailable(runtimeProvider: $0, in: config)
            }
            history.disabledByConfiguration = Set(unavailable)
            let observations = Dictionary(uniqueKeysWithValues: unavailable.map { ($0, [RuntimeCapabilityField.availability: false]) })
            let harnessWasAvailable = isNativeHarnessDirectoryEnabled
            applyRuntimeCapabilityObservations(observations, probe: beginRuntimeCapabilityProbe(hostScope: scope))
            if harnessWasAvailable != isNativeHarnessDirectoryEnabled {
                updateNativeHarnessObservation()
            }
        }
        let probe = beginRuntimeCapabilityProbe(hostScope: scope)
        history.creationResult = .loading(probe.revision)
        return probe
    }

    private func beginRuntimeCapabilityProbe(hostScope: HostScope) -> RuntimeCapabilityProbe {
        RuntimeCapabilityProbe(hostScope: hostScope, revision: runtimeCapabilityProbeHistory.begin())
    }

    private func isCurrentRuntimeCapabilityProbe(_ probe: RuntimeCapabilityProbe) -> Bool {
        !Task.isCancelled
            && appStore.activeHostScope == probe.hostScope
            && runtimeCapabilityProbeHistory.isActive(probe.revision)
    }

    private func probeChannelAvailability(
        _ provider: String, using client: any SessionStoreAPIClient, probe: RuntimeCapabilityProbe
    ) async throws -> Bool {
        do {
            return try await client.runtimeChannelAvailable(runtimeProvider: provider)
        } catch {
            if isCurrentRuntimeCapabilityProbe(probe) {
                runtimeCapabilityProbeHistory.recordAvailabilityError(error, revision: probe.revision, for: provider)
            }
            throw error
        }
    }

    private func observeRuntimeCapabilities(
        _ provider: String,
        using client: any SessionStoreAPIClient,
        probe: RuntimeCapabilityProbe
    ) async -> [RuntimeCapabilityField: Bool] {
        guard let available = try? await probeChannelAvailability(provider, using: client, probe: probe),
              isCurrentRuntimeCapabilityProbe(probe) else { return [:] }
        guard available else {
            return [.availability: false, .goals: false, .permissionInheritance: false, .steer: false]
        }
        var decisions: [RuntimeCapabilityField: Bool] = [.availability: true]
        decisions[.goals] = try? await client.runtimeSupportsThreadGoals(runtimeProvider: provider)
        guard isCurrentRuntimeCapabilityProbe(probe) else { return [:] }
        decisions[.permissionInheritance] = try? await client.runtimeSupportsPreserveThreadPermissions(runtimeProvider: provider)
        guard isCurrentRuntimeCapabilityProbe(probe) else { return [:] }
        decisions[.steer] = try? await client.runtimeSupportsTurnSteer(runtimeProvider: provider)
        return decisions
    }

    private func applyRuntimeCapabilityObservations(
        _ observations: [String: [RuntimeCapabilityField: Bool]],
        diagnostics: [String: RuntimeChannelDiagnostic]? = nil,
        probe: RuntimeCapabilityProbe
    ) {
        var projections: [RuntimeCapabilityField: Set<String>] = [
            .availability: availableRuntimeProviders,
            .goals: threadGoalRuntimeProviders,
            .permissionInheritance: preserveThreadPermissionRuntimeProviders,
            .steer: turnSteerRuntimeProviders,
        ]
        for (provider, decisions) in observations {
            for (field, supported) in decisions
            where runtimeCapabilityProbeHistory.accept(probe.revision, for: field, provider: provider) {
                if supported {
                    projections[field, default: []].insert(provider)
                } else {
                    projections[field]?.remove(provider)
                }
            }
        }
        if let providers = projections[.availability], availableRuntimeProviders != providers {
            availableRuntimeProviders = providers
        }
        if let providers = projections[.goals], threadGoalRuntimeProviders != providers {
            threadGoalRuntimeProviders = providers
        }
        if let providers = projections[.permissionInheritance], preserveThreadPermissionRuntimeProviders != providers {
            preserveThreadPermissionRuntimeProviders = providers
        }
        if let providers = projections[.steer], turnSteerRuntimeProviders != providers {
            turnSteerRuntimeProviders = providers
        }
        if let diagnostics, runtimeCapabilityProbeHistory.acceptDiagnostics(probe.revision),
           runtimeChannelDiagnosticsByProvider != diagnostics {
            runtimeChannelDiagnosticsByProvider = diagnostics
        }
    }

    func refreshSelectedThreadGoal() async {
        guard let sessionID = selectedSessionID else {
            return
        }
        let hostScope = appStore.activeHostScope
        let operationID = beginThreadGoalOperation()
        defer { finishThreadGoalOperation(operationID, in: hostScope) }
        do {
            let goal = try await clientFactory().threadGoal(threadID: sessionID)
            guard acceptsThreadGoalResult(operationID, in: hostScope) else { return }
            if let goal {
                applyThreadGoal(goal, fallbackSessionID: sessionID)
            } else {
                clearThreadGoal(sessionID: sessionID)
            }
        } catch {
            guard acceptsThreadGoalResult(operationID, in: hostScope) else { return }
            threadGoalErrorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func setThreadGoal(
        threadID: SessionID,
        objective: String?,
        status: ThreadGoalStatus?,
        tokenBudget: Int64?,
        expectedHostScope: HostScope? = nil
    ) async -> Bool {
        let hostScope = expectedHostScope ?? appStore.activeHostScope
        guard appStore.activeHostScope == hostScope else { return false }
        if let session = sessionsByID[threadID],
           isProtocolReadOnlySession(session) {
            threadGoalErrorMessage = L10n.text("ui.read_only")
            return false
        }
        let normalizedObjective = objective?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedObjective, normalizedObjective.isEmpty {
            threadGoalErrorMessage = L10n.text("ui.target_content_cannot_be_empty")
            return false
        }
        if let tokenBudget, tokenBudget <= 0 {
            threadGoalErrorMessage = L10n.text("ui.token_budget_must_be_greater_than_0")
            return false
        }
        let operationID = beginThreadGoalOperation()
        defer { finishThreadGoalOperation(operationID, in: hostScope) }
        do {
            let goal = try await clientFactory().setThreadGoal(
                threadID: threadID,
                objective: normalizedObjective,
                status: status,
                tokenBudget: tokenBudget
            )
            guard acceptsThreadGoalResult(operationID, in: hostScope) else { return false }
            if let status, status != .complete {
                clearLocalCompletedGoalMark(goal, sessionID: threadID)
            }
            applyThreadGoal(goal, fallbackSessionID: threadID, respectsLocalCompletion: false)
            setStatusMessage(L10n.text("ui.goal_updated"))
            return true
        } catch {
            guard acceptsThreadGoalResult(operationID, in: hostScope) else { return false }
            threadGoalErrorMessage = error.localizedDescription
            setErrorMessage(for: error)
            return false
        }
    }

    func updateSelectedThreadGoalStatus(_ status: ThreadGoalStatus) async {
        guard let sessionID = selectedSessionID else {
            return
        }
        _ = await setThreadGoal(threadID: sessionID, objective: nil, status: status, tokenBudget: nil)
    }

    func clearSelectedThreadGoal() async {
        guard let sessionID = selectedSessionID else {
            return
        }
        if let session = sessionsByID[sessionID],
           isProtocolReadOnlySession(session) {
            threadGoalErrorMessage = L10n.text("ui.read_only")
            return
        }
        let hostScope = appStore.activeHostScope
        let operationID = beginThreadGoalOperation()
        defer { finishThreadGoalOperation(operationID, in: hostScope) }
        do {
            try await clientFactory().clearThreadGoal(threadID: sessionID)
            guard acceptsThreadGoalResult(operationID, in: hostScope) else { return }
            clearThreadGoal(sessionID: sessionID)
            setStatusMessage(L10n.text("ui.target_cleared"))
        } catch {
            guard acceptsThreadGoalResult(operationID, in: hostScope) else { return }
            threadGoalErrorMessage = error.localizedDescription
            setErrorMessage(for: error)
        }
    }

    func resetThreadGoalOperations() {
        threadGoalErrorMessage = nil
        threadGoalOperationIDs.removeAll()
        isUpdatingThreadGoal = false
    }

    private func beginThreadGoalOperation() -> UUID {
        let operationID = UUID()
        threadGoalOperationIDs.insert(operationID)
        isUpdatingThreadGoal = true
        threadGoalErrorMessage = nil
        return operationID
    }

    private func acceptsThreadGoalResult(_ operationID: UUID, in hostScope: HostScope) -> Bool {
        appStore.activeHostScope == hostScope && threadGoalOperationIDs.contains(operationID)
    }

    private func finishThreadGoalOperation(_ operationID: UUID, in hostScope: HostScope) {
        guard acceptsThreadGoalResult(operationID, in: hostScope) else { return }
        threadGoalOperationIDs.remove(operationID)
        isUpdatingThreadGoal = !threadGoalOperationIDs.isEmpty
    }
}
