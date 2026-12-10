import Foundation

enum RuntimeCapabilityField: Hashable {
    case availability
    case goals
    case permissionInheritance
    case steer
}

struct RuntimeCapabilityProbeHistory {
    private var latestRevision: UInt64 = 0
    private var retiredThrough: UInt64 = 0
    private var lastKnownByProvider: [String: [RuntimeCapabilityField: UInt64]] = [:]
    private var lastDiagnosticsRevision: UInt64 = 0

    mutating func begin() -> UInt64 {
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

    mutating func acceptDiagnostics(_ revision: UInt64) -> Bool {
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

    enum RuntimeChannelCapabilityProbeOutcome: Equatable {
        case cancelledOrStale
        case completedWithErrors
        case completedAllObserved
    }

    /// 聚合刷新与单通道重试共用同一套判定。未知探测不覆盖已知结果。
    func refreshRuntimeChannelCapabilities(
        using client: any SessionStoreAPIClient,
        hostScope: HostScope
    ) async -> RuntimeChannelCapabilityProbeOutcome {
        let probe = beginRuntimeCapabilityProbe(hostScope: hostScope)
        var observations: [String: [RuntimeCapabilityField: Bool]] = [:]
        var allObserved = !RuntimeFeatureSupport.runtimeProviders.isEmpty
        for provider in RuntimeFeatureSupport.runtimeProviders {
            guard isCurrentRuntimeCapabilityProbe(probe) else { return .cancelledOrStale }
            let observation = await observeRuntimeCapabilities(provider, using: client, probe: probe)
            observations[provider] = observation
            if observation[.availability] == nil
                || observation[.goals] == nil
                || observation[.permissionInheritance] == nil
                || observation[.steer] == nil {
                allObserved = false
            }
        }
        guard isCurrentRuntimeCapabilityProbe(probe) else { return .cancelledOrStale }
        let diagnostics = await client.runtimeChannelDiagnostics()
        guard isCurrentRuntimeCapabilityProbe(probe) else { return .cancelledOrStale }
        applyRuntimeCapabilityObservations(observations, diagnostics: diagnostics, probe: probe)
        if observations[Self.nativeHarnessRuntimeProvider]?[.availability] == nil {
            restoreNativeHarnessHostEvents()
        }
        return allObserved ? .completedAllObserved : .completedWithErrors
    }

    /// 用户重试单个通道时先重读配置。后续只用发起时捕获的客户端。
    func retryRuntimeAvailability(_ runtimeProvider: String) async -> Bool {
        let provider = Self.normalizedRuntimeProvider(runtimeProvider)
        guard RuntimeFeatureSupport.runtimeProviders.contains(provider), !Task.isCancelled else { return false }
        let probe = beginRuntimeCapabilityProbe(hostScope: appStore.activeHostScope)
        guard let client = try? clientFactory() else { return false }
        let bundle = appStore.activeRuntimeBundle
        _ = try? await bundle?.refreshConfiguration()
        guard isCurrentRuntimeCapabilityProbe(probe) else { return false }
        let observation = await observeRuntimeCapabilities(provider, using: client, probe: probe)
        guard isCurrentRuntimeCapabilityProbe(probe), let available = observation[.availability] else { return false }
        let diagnostics = await client.runtimeChannelDiagnostics()
        guard isCurrentRuntimeCapabilityProbe(probe) else { return false }
        applyRuntimeCapabilityObservations([provider: observation], diagnostics: diagnostics, probe: probe)
        // 一个过时的重试不能借用较新请求的成功来切换页面筛选。
        guard runtimeCapabilityProbeHistory.isLatestAvailability(probe.revision, for: provider) else { return false }
        return available
    }

    func retireRuntimeCapabilityRefreshForBackground() {
        let hostScope = appStore.activeHostScope
        if appServerModelRefreshLease?.hostScope == hostScope, nativeHarnessHostEventsScope != hostScope {
            interruptedNativeHarnessProbeScope = hostScope
        }
        appServerModelRefreshLease = nil
        runtimeCapabilityProbeHistory.retire()
    }

    private func beginRuntimeCapabilityProbe(hostScope: HostScope) -> RuntimeCapabilityProbe {
        RuntimeCapabilityProbe(hostScope: hostScope, revision: runtimeCapabilityProbeHistory.begin())
    }

    private func isCurrentRuntimeCapabilityProbe(_ probe: RuntimeCapabilityProbe) -> Bool {
        !Task.isCancelled && !isAppInBackground && !appStore.isCredentialMemorySuspended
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
        diagnostics: [String: RuntimeChannelDiagnostic],
        probe: RuntimeCapabilityProbe
    ) {
        var projections: [RuntimeCapabilityField: Set<String>] = [
            .availability: availableRuntimeProviders,
            .goals: threadGoalRuntimeProviders,
            .permissionInheritance: preserveThreadPermissionRuntimeProviders,
            .steer: turnSteerRuntimeProviders,
        ]
        var nativeHarnessAvailability: Bool?
        for (provider, decisions) in observations {
            for (field, supported) in decisions
            where runtimeCapabilityProbeHistory.accept(probe.revision, for: field, provider: provider) {
                if field == .availability, provider == Self.nativeHarnessRuntimeProvider {
                    nativeHarnessAvailability = supported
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
        if runtimeCapabilityProbeHistory.acceptDiagnostics(probe.revision),
           runtimeChannelDiagnosticsByProvider != diagnostics {
            runtimeChannelDiagnosticsByProvider = diagnostics
        }
        if nativeHarnessAvailability != nil, interruptedNativeHarnessProbeScope == probe.hostScope {
            interruptedNativeHarnessProbeScope = nil
        }
        if nativeHarnessAvailability == true {
            installNativeHarnessHostEvents()
        } else if nativeHarnessAvailability == false {
            stopNativeHarnessHostEvents(onlyIfUnavailable: true)
            stopNativeHarnessDirectory()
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
