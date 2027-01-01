import Foundation

enum RuntimeCapabilityField: Hashable {
    case availability
    case goals
    case permissionInheritance
    case steer
    case duplicate
}

struct RuntimeCapabilityProbeHistory {
    private(set) var hostScope: HostScope?
    private var latestRevision: UInt64 = 0
    private var retiredThrough: UInt64 = 0
    private var lastKnownByProvider: [String: [RuntimeCapabilityField: UInt64]] = [:]
    private var lastDiagnosticsRevision: UInt64 = 0

    mutating func begin(in hostScope: HostScope) -> UInt64 {
        if self.hostScope != hostScope {
            retire()
            self.hostScope = hostScope
        }
        latestRevision += 1
        return latestRevision
    }

    mutating func retire() {
        retiredThrough = latestRevision
        lastKnownByProvider.removeAll()
        lastDiagnosticsRevision = 0
    }

    func isActive(_ revision: UInt64) -> Bool {
        revision > retiredThrough
    }

    mutating func accept(_ revision: UInt64, for field: RuntimeCapabilityField, provider: String) -> Bool {
        guard revision > (lastKnownByProvider[provider]?[field] ?? 0) else { return false }
        lastKnownByProvider[provider, default: [:]][field] = revision
        return true
    }

    func isLatestAvailability(_ revision: UInt64, for provider: String) -> Bool {
        lastKnownByProvider[provider]?[.availability] == revision
    }

    func hasAvailability(for provider: String, since revision: UInt64) -> Bool {
        (lastKnownByProvider[provider]?[.availability] ?? 0) >= revision
    }

    mutating func acceptDiagnostics(_ revision: UInt64) -> Bool {
        guard revision > lastDiagnosticsRevision else { return false }
        lastDiagnosticsRevision = revision
        return true
    }
}

/// 按 `SessionStore` 实例弱引用隔离的通道能力刷新 TTL 缓存（避免切回工作区 Tab 重复探测 config.channels）。
@MainActor
final class RuntimeChannelCapabilityRefreshCache {
    private static let table = NSMapTable<SessionStore, RuntimeChannelCapabilityRefreshCache>.weakToStrongObjects()

    private var lastSuccessHostScope: HostScope?
    private var lastSuccessDate: Date?
    private var lastSuccessHadFreshConfiguration = false

    static func cache(for store: SessionStore) -> RuntimeChannelCapabilityRefreshCache {
        if let existing = table.object(forKey: store) { return existing }
        let created = RuntimeChannelCapabilityRefreshCache()
        table.setObject(created, forKey: store)
        return created
    }

    func isFresh(
        for hostScope: HostScope, ttl: TimeInterval, now: Date, requiringFreshConfiguration: Bool = false
    ) -> Bool {
        guard ttl > 0, lastSuccessHostScope == hostScope, let lastSuccessDate else { return false }
        guard !requiringFreshConfiguration || lastSuccessHadFreshConfiguration else { return false }
        let elapsed = now.timeIntervalSince(lastSuccessDate)
        return elapsed >= 0 && elapsed < ttl
    }

    func recordSuccess(hostScope: HostScope, at now: Date, freshConfiguration: Bool = false) {
        lastSuccessHostScope = hostScope
        lastSuccessDate = now
        lastSuccessHadFreshConfiguration = freshConfiguration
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

    fileprivate struct RuntimeCapabilityProbe {
        let hostScope: HostScope
        let revision: UInt64
    }

    enum RuntimeChannelCapabilityProbeOutcome: Equatable {
        case cancelledOrStale
        case completedWithErrors
        case completedAllObserved
    }

    enum RuntimeAvailabilityCheck {
        case cancelledOrStale
        case failed
        case checked(Observation)

        struct Observation {
            fileprivate let probe: RuntimeCapabilityProbe
        }
    }

    var canCheckRuntimeAvailability: Bool {
        !isAppInBackground && !appStore.isCredentialMemorySuspended
            && (!appStore.isTailcatExperimentModeEnabled || appStore.tailcatExperimentEndpoint != nil)
    }

    var confirmedRuntimeProviders: Set<String> {
        guard runtimeCapabilityProbeHistory.hostScope == appStore.activeHostScope,
              canCheckRuntimeAvailability else { return [] }
        return availableRuntimeProviders.filter { runtimeCapabilityProbeHistory.hasAvailability(for: $0, since: 1) }
    }

    var confirmedUnavailableRuntimeProviders: Set<String> {
        guard runtimeCapabilityProbeHistory.hostScope == appStore.activeHostScope,
              canCheckRuntimeAvailability else { return [] }
        return Set(RuntimeFeatureSupport.runtimeProviders.filter {
            !availableRuntimeProviders.contains($0) && runtimeCapabilityProbeHistory.hasAvailability(for: $0, since: 1)
        })
    }

    func runtimeAvailability(since observation: RuntimeAvailabilityCheck.Observation) -> [String: Bool] {
        let probe = observation.probe
        guard isCurrentRuntimeCapabilityProbe(probe) else { return [:] }
        return RuntimeFeatureSupport.runtimeProviders.reduce(into: [:]) { availability, provider in
            guard runtimeCapabilityProbeHistory.hasAvailability(for: provider, since: probe.revision) else { return }
            availability[provider] = availableRuntimeProviders.contains(provider)
        }
    }

    func checkRuntimeAvailability(
        expectedHostScope: HostScope,
        now: Date
    ) async -> RuntimeAvailabilityCheck {
        guard !Task.isCancelled, canCheckRuntimeAvailability,
              appStore.activeHostScope == expectedHostScope else { return .cancelledOrStale }
        let preflight = beginRuntimeCapabilityProbe(hostScope: expectedHostScope)
        guard let client = try? clientFactory() else { return .failed }
        do {
            try await client.refreshRuntimeConfiguration()
        } catch {
            return isCurrentRuntimeCapabilityProbe(preflight) ? .failed : .cancelledOrStale
        }
        guard isCurrentRuntimeCapabilityProbe(preflight) else { return .cancelledOrStale }
        // After the configuration read, supersede probes that started from the earlier snapshot.
        let probe = beginRuntimeCapabilityProbe(hostScope: expectedHostScope)
        let outcome = await observeAndPublishRuntimeCapabilities(using: client, probe: probe, now: now)
        switch outcome {
        case .cancelledOrStale:
            return .cancelledOrStale
        case .completedAllObserved:
            RuntimeChannelCapabilityRefreshCache.cache(for: self)
                .recordSuccess(hostScope: expectedHostScope, at: now, freshConfiguration: true)
            return .checked(.init(probe: probe))
        case .completedWithErrors:
            return .checked(.init(probe: probe))
        }
    }

    func refreshWorkspaceRuntimeAvailability(expectedHostScope: HostScope, now: Date) async {
        if RuntimeChannelCapabilityRefreshCache.cache(for: self).isFresh(
            for: expectedHostScope, ttl: Self.runtimeChannelCapabilityRefreshCooldown, now: now,
            requiringFreshConfiguration: true
        ), hasFreshNativeHarnessAvailability(for: expectedHostScope, at: now),
           RuntimeFeatureSupport.runtimeProviders.allSatisfy({
               runtimeCapabilityProbeHistory.hasAvailability(for: $0, since: 1)
           }) {
            return
        }
        _ = await checkRuntimeAvailability(expectedHostScope: expectedHostScope, now: now)
    }

    /// 聚合刷新与单通道重试共用同一套判定。未知探测不覆盖已知结果。
    func refreshRuntimeChannelCapabilities(
        using client: any SessionStoreAPIClient,
        hostScope: HostScope,
        now: Date
    ) async -> RuntimeChannelCapabilityProbeOutcome {
        let probe = beginRuntimeCapabilityProbe(hostScope: hostScope)
        return await observeAndPublishRuntimeCapabilities(using: client, probe: probe, now: now)
    }

    private func observeAndPublishRuntimeCapabilities(
        using client: any SessionStoreAPIClient,
        probe: RuntimeCapabilityProbe,
        now: Date
    ) async -> RuntimeChannelCapabilityProbeOutcome {
        var observations: [String: [RuntimeCapabilityField: Bool]] = [:]
        var allObserved = !RuntimeFeatureSupport.runtimeProviders.isEmpty
        for provider in RuntimeFeatureSupport.runtimeProviders {
            guard isCurrentRuntimeCapabilityProbe(probe) else { return .cancelledOrStale }
            let observation = await observeRuntimeCapabilities(provider, using: client, probe: probe)
            observations[provider] = observation
            if observation[.availability] == nil
                || observation[.goals] == nil
                || observation[.permissionInheritance] == nil
                || observation[.steer] == nil
                || (provider == "agy" && observation[.duplicate] == nil) {
                allObserved = false
            }
        }
        guard isCurrentRuntimeCapabilityProbe(probe) else { return .cancelledOrStale }
        let diagnostics = await client.runtimeChannelDiagnostics()
        guard isCurrentRuntimeCapabilityProbe(probe) else { return .cancelledOrStale }
        applyRuntimeCapabilityObservations(observations, diagnostics: diagnostics, probe: probe, now: now)
        if observations[Self.nativeHarnessRuntimeProvider]?[.availability] == nil {
            restoreNativeHarnessHostEvents(now: now)
        }
        return allObserved ? .completedAllObserved : .completedWithErrors
    }

    /// 用户重试单个通道时先重读配置。后续只用发起时捕获的客户端。
    func retryRuntimeAvailability(_ runtimeProvider: String) async -> Bool {
        let provider = Self.normalizedRuntimeProvider(runtimeProvider)
        guard RuntimeFeatureSupport.runtimeProviders.contains(provider),
              !Task.isCancelled, canCheckRuntimeAvailability else { return false }
        let preflight = beginRuntimeCapabilityProbe(hostScope: appStore.activeHostScope)
        guard let client = try? clientFactory() else { return false }
        do {
            try await client.refreshRuntimeConfiguration()
        } catch {
            return false
        }
        guard isCurrentRuntimeCapabilityProbe(preflight) else { return false }
        let probe = beginRuntimeCapabilityProbe(hostScope: preflight.hostScope)
        let observation = await observeRuntimeCapabilities(provider, using: client, probe: probe)
        guard isCurrentRuntimeCapabilityProbe(probe), let available = observation[.availability] else { return false }
        let diagnostics = await client.runtimeChannelDiagnostics()
        guard isCurrentRuntimeCapabilityProbe(probe) else { return false }
        applyRuntimeCapabilityObservations(
            [provider: observation], diagnostics: diagnostics, probe: probe, now: sessionListNow()
        )
        // 一个过时的重试不能借用较新请求的成功来切换页面筛选。
        guard runtimeCapabilityProbeHistory.isLatestAvailability(probe.revision, for: provider) else { return false }
        return available
    }

    func retireRuntimeCapabilityRefreshForBackground() {
        let hostScope = appStore.activeHostScope
        if appServerModelRefreshLease?.hostScope == hostScope,
           nativeHarnessAvailabilityObservation?.hostScope != hostScope {
            interruptedNativeHarnessProbeScope = hostScope
        }
        cancelNativeHarnessRecovery()
        appServerModelRefreshLease = nil
        runtimeCapabilityProbeHistory.retire()
    }

    private func beginRuntimeCapabilityProbe(hostScope: HostScope) -> RuntimeCapabilityProbe {
        RuntimeCapabilityProbe(hostScope: hostScope, revision: runtimeCapabilityProbeHistory.begin(in: hostScope))
    }

    private func isCurrentRuntimeCapabilityProbe(_ probe: RuntimeCapabilityProbe) -> Bool {
        !Task.isCancelled && canCheckRuntimeAvailability
            && appStore.activeHostScope == probe.hostScope
            && runtimeCapabilityProbeHistory.isActive(probe.revision)
    }

    private func observeRuntimeCapabilities(
        _ provider: String,
        using client: any SessionStoreAPIClient,
        probe: RuntimeCapabilityProbe
    ) async -> [RuntimeCapabilityField: Bool] {
        guard let available = try? await client.runtimeChannelAvailable(runtimeProvider: provider),
              isCurrentRuntimeCapabilityProbe(probe) else { return [:] }
        guard available else {
            return [.availability: false, .goals: false, .permissionInheritance: false, .steer: false, .duplicate: false]
        }
        var decisions: [RuntimeCapabilityField: Bool] = [.availability: true]
        decisions[.goals] = try? await client.runtimeSupportsThreadGoals(runtimeProvider: provider)
        guard isCurrentRuntimeCapabilityProbe(probe) else { return [:] }
        decisions[.permissionInheritance] = try? await client.runtimeSupportsPreserveThreadPermissions(runtimeProvider: provider)
        guard isCurrentRuntimeCapabilityProbe(probe) else { return [:] }
        decisions[.steer] = try? await client.runtimeSupportsTurnSteer(runtimeProvider: provider)
        if provider == "agy", isCurrentRuntimeCapabilityProbe(probe) {
            decisions[.duplicate] = try? await client.runtimeSupportsAgyDuplicate()
        }
        return decisions
    }

    private func applyRuntimeCapabilityObservations(
        _ observations: [String: [RuntimeCapabilityField: Bool]],
        diagnostics: [String: RuntimeChannelDiagnostic],
        probe: RuntimeCapabilityProbe,
        now: Date
    ) {
        var projections: [RuntimeCapabilityField: Set<String>] = [
            .availability: availableRuntimeProviders,
            .goals: threadGoalRuntimeProviders,
            .permissionInheritance: preserveThreadPermissionRuntimeProviders,
            .steer: turnSteerRuntimeProviders,
            .duplicate: agyDuplicateAvailable ? ["agy"] : [],
        ]
        var nativeHarnessAvailability: Bool?
        var didObserveAvailability = false
        for (provider, decisions) in observations {
            for (field, supported) in decisions
            where runtimeCapabilityProbeHistory.accept(probe.revision, for: field, provider: provider) {
                if field == .availability {
                    didObserveAvailability = true
                    if provider == Self.nativeHarnessRuntimeProvider {
                        nativeHarnessAvailability = supported
                    }
                }
                if supported {
                    projections[field, default: []].insert(provider)
                } else {
                    projections[field]?.remove(provider)
                }
            }
        }
        if let providers = projections[.availability], availableRuntimeProviders != providers {
            availableRuntimeProviders = providers
        } else if didObserveAvailability {
            // A fresh observation can confirm a provider already present in the display fallback.
            runtimeAvailabilityUpdateCount &+= 1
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
        if let supported = projections[.duplicate]?.contains("agy"), agyDuplicateAvailable != supported {
            agyDuplicateAvailable = supported
        }
        if runtimeCapabilityProbeHistory.acceptDiagnostics(probe.revision),
           runtimeChannelDiagnosticsByProvider != diagnostics {
            runtimeChannelDiagnosticsByProvider = diagnostics
        }
        if let nativeHarnessAvailability {
            recordNativeHarnessAvailability(nativeHarnessAvailability, at: now)
        }
    }

    var isUpdatingThreadGoal: Bool {
        guard let selectedSessionID else { return false }
        return isUpdatingThreadGoal(for: selectedSessionID)
    }

    func isUpdatingThreadGoal(for sessionID: SessionID) -> Bool {
        threadGoalOperationSessions.values.contains(sessionID)
    }

    var threadGoalErrorMessage: String? {
        threadGoalErrorsBySessionID[selectedSessionID]
    }

    func refreshSelectedThreadGoal() async {
        guard let sessionID = selectedSessionID else {
            return
        }
        let hostScope = appStore.activeHostScope
        let operationID = beginThreadGoalOperation(for: sessionID)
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
            threadGoalErrorsBySessionID[sessionID] = UserFacingError(error).message
        }
    }

    @discardableResult
    func setThreadGoal(
        threadID: SessionID,
        objective: String?,
        status: ThreadGoalStatus?,
        tokenBudget: Int64?,
        owningSessionID: SessionID? = nil,
        expectedHostScope: HostScope? = nil
    ) async -> Bool {
        let hostScope = expectedHostScope ?? appStore.activeHostScope
        guard appStore.activeHostScope == hostScope else { return false }
        let sessionID = owningSessionID ?? threadID
        let ownerIsReadOnly = sessionsByID[sessionID].map(isProtocolReadOnlySession) == true
        let threadIsReadOnly = sessionID != threadID && sessionsByID[threadID].map(isProtocolReadOnlySession) == true
        if ownerIsReadOnly || threadIsReadOnly {
            threadGoalErrorsBySessionID[sessionID] = L10n.text("ui.read_only")
            return false
        }
        let normalizedObjective = objective?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedObjective, normalizedObjective.isEmpty {
            threadGoalErrorsBySessionID[sessionID] = L10n.text("ui.target_content_cannot_be_empty")
            return false
        }
        if let tokenBudget, tokenBudget <= 0 {
            threadGoalErrorsBySessionID[sessionID] = L10n.text("ui.token_budget_must_be_greater_than_0")
            return false
        }
        let operationID = beginThreadGoalOperation(for: sessionID)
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
                clearLocalCompletedGoalMark(goal, sessionID: sessionID)
            }
            applyThreadGoal(goal, fallbackSessionID: sessionID, respectsLocalCompletion: false)
            setStatusMessage(L10n.text("ui.goal_updated"))
            return true
        } catch {
            guard acceptsThreadGoalResult(operationID, in: hostScope) else { return false }
            threadGoalErrorsBySessionID[sessionID] = UserFacingError(error).message
            setErrorMessage(for: error, sessionID: sessionID)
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
            threadGoalErrorsBySessionID[sessionID] = L10n.text("ui.read_only")
            return
        }
        let hostScope = appStore.activeHostScope
        let operationID = beginThreadGoalOperation(for: sessionID)
        defer { finishThreadGoalOperation(operationID, in: hostScope) }
        do {
            try await clientFactory().clearThreadGoal(threadID: sessionID)
            guard acceptsThreadGoalResult(operationID, in: hostScope) else { return }
            clearThreadGoal(sessionID: sessionID)
            setStatusMessage(L10n.text("ui.target_cleared"))
        } catch {
            guard acceptsThreadGoalResult(operationID, in: hostScope) else { return }
            threadGoalErrorsBySessionID[sessionID] = UserFacingError(error).message
            setErrorMessage(for: error, sessionID: sessionID)
        }
    }

    func resetThreadGoalOperations() {
        threadGoalErrorsBySessionID.removeAll()
        threadGoalOperationSessions.removeAll()
    }

    private func beginThreadGoalOperation(for sessionID: SessionID) -> UUID {
        let operationID = UUID()
        threadGoalOperationSessions[operationID] = sessionID
        threadGoalErrorsBySessionID[sessionID] = nil
        return operationID
    }

    private func acceptsThreadGoalResult(_ operationID: UUID, in hostScope: HostScope) -> Bool {
        appStore.activeHostScope == hostScope && threadGoalOperationSessions[operationID] != nil
    }

    private func finishThreadGoalOperation(_ operationID: UUID, in hostScope: HostScope) {
        guard acceptsThreadGoalResult(operationID, in: hostScope) else { return }
        threadGoalOperationSessions.removeValue(forKey: operationID)
    }
}
