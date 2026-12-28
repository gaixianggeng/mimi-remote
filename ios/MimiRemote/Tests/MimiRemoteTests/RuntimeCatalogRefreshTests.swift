import Combine
import XCTest
@testable import MimiRemote

/// Runtime 可用性与模型目录共用一次刷新：一次没探成或某个通道缺席，
/// 不能把可用通道标成不可用（#777），也不能让菜单落到内置兜底（#778）。
@MainActor
final class RuntimeCatalogRefreshTests: XCTestCase {
    func testNewSessionAvailabilityWaitsForForegroundAfterCredentialsAreReady() async throws {
        let project = AgentProject(id: "work", name: "Work", path: "/tmp/test-work")
        let client = MockSessionStoreClient(projects: [project], sessions: [], runtimeChannelAvailability: ["deepseek": true])
        let store = makeStore(client: client)
        _ = try await store.appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://192.0.2.20:8787", token: "test-token",
            profileTarget: .newProfile(id: "mac-a", displayName: "Mac A"),
            installationID: "installation-a"
        ))
        store.sidebarProjects = [project]
        store.networkReachabilityStatus = .unsatisfied
        let initialRequest = NewSessionSheet.RuntimeCheckRequest(sessionStore: store, retryCount: 0)
        XCTAssertTrue(initialRequest.canCheck)
        let initialCheck = await store.checkRuntimeAvailability(expectedHostScope: initialRequest.hostScope, now: Date())
        guard case .checked = initialCheck else { return XCTFail("Expected a completed check before suspension") }

        var foregroundTransitions: [Bool] = []
        let lifetime = store.$isAppInBackground.sink { foregroundTransitions.append($0) }
        defer { lifetime.cancel() }

        store.suspendForBackground()
        store.appStore.suspendCredentialsForBackground()
        XCTAssertTrue(store.appStore.isCredentialMemorySuspended)
        try await store.appStore.restoreCredentialsForForeground()
        XCTAssertTrue(store.appStore.isConfigured)
        XCTAssertFalse(store.appStore.isCredentialMemorySuspended)
        let beforeResume = NewSessionSheet.RuntimeCheckRequest(sessionStore: store, retryCount: 0)
        XCTAssertFalse(beforeResume.canCheck, "Restored credentials alone do not make the host ready")

        await store.resumeFromForeground()
        let afterResume = NewSessionSheet.RuntimeCheckRequest(sessionStore: store, retryCount: 0)
        XCTAssertEqual(foregroundTransitions, [false, true, false], "The view must observe readiness without another credential change")
        XCTAssertEqual(afterResume.hostScope, beforeResume.hostScope)
        XCTAssertNotEqual(afterResume, beforeResume, "Recovery must restart the sheet task without manual retry")
        XCTAssertNotEqual(afterResume, initialRequest, "An earlier result cannot reappear while the renewed check is pending")
        XCTAssertTrue(afterResume.canCheck)

        let check = await store.checkRuntimeAvailability(expectedHostScope: afterResume.hostScope, now: Date())
        guard case .checked(let observation) = check else { return XCTFail("Expected an observed DeepSeek channel") }
        XCTAssertEqual(store.runtimeAvailability(since: observation)["deepseek"], true)
    }

    func testDirectCreationConfirmsEverySingleRuntimeAndAnExplicitEmptyHost() async {
        for available in RuntimeFeatureSupport.runtimeProviders.map({ [$0] }) + [[]] {
            let client = MockSessionStoreClient(projects: [], sessions: [])
            let store = makeStore(client: client)
            client.runtimeConfigurationRefreshHandler = {
                client.runtimeChannelAvailability = Dictionary(uniqueKeysWithValues: available.map { ($0, true) })
            }

            let check = await store.checkRuntimeAvailability(expectedHostScope: store.appStore.activeHostScope, now: Date())
            guard case .checked(let observation) = check else { return XCTFail("Expected a complete host check") }
            let availability = store.runtimeAvailability(since: observation)
            XCTAssertEqual(availability.count, RuntimeFeatureSupport.runtimeProviders.count)
            XCTAssertEqual(Set(availability.filter(\.value).keys), Set(available))
            XCTAssertEqual(store.confirmedRuntimeProviders, Set(available))
            XCTAssertEqual(
                WorkspaceSessionRuntimeChoice.confirmedAvailable(
                    runtimeProviders: store.confirmedRuntimeProviders,
                    enabledRuntimes: Set(WorkspaceSessionRuntimeChoice.allCases)
                ).map(\.runtimeProvider),
                available
            )
            client.runtimeConfigurationRefreshHandler = nil
        }
    }

    func testWorkspaceCanDiscoverDeepSeekWhileModelCatalogIsInFlight() async {
        let client = MockSessionStoreClient(projects: [], sessions: [])
        let store = makeStore(client: client)
        let modelGate = PreparedConnectionGate()
        client.modelOptionsGate = modelGate
        let catalog = Task { await store.refreshAppServerModelOptions(refreshRuntimeCapabilities: false) }
        await modelGate.waitUntilStarted()

        client.runtimeConfigurationRefreshHandler = { client.runtimeChannelAvailability = ["deepseek": true] }
        await store.refreshWorkspaceRuntimeAvailability(expectedHostScope: store.appStore.activeHostScope, now: Date())
        XCTAssertEqual(
            WorkspaceRuntimeSelectionState().resolvedRuntime(
                preferredRuntime: .codex,
                availableRuntimeProviders: store.confirmedRuntimeProviders
            ), .deepseek
        )
        client.runtimeConfigurationRefreshHandler = nil
        await modelGate.release()
        await catalog.value
    }

    func testCreationCheckDistinguishesFailurePartialAndExplicitlyDisabled() async {
        let client = MockSessionStoreClient(projects: [], sessions: [], runtimeChannelAvailability: ["codex": true])
        let store = makeStore(client: client)
        let scope = store.appStore.activeHostScope
        await store.refreshAppServerModelOptions()

        client.runtimeConfigurationRefreshHandler = { throw MockError.unimplemented }
        let failed = await store.checkRuntimeAvailability(expectedHostScope: scope, now: Date())
        guard case .failed = failed else { return XCTFail("Expected configuration failure") }
        XCTAssertEqual(store.confirmedRuntimeProviders, ["codex"])

        client.runtimeConfigurationRefreshHandler = nil
        client.runtimeChannelErrors = ["codex"]
        client.runtimeChannelAvailability = ["deepseek": true]
        let partial = await store.checkRuntimeAvailability(expectedHostScope: scope, now: Date())
        guard case .checked(let partialObservation) = partial else { return XCTFail("Expected a partial check") }
        XCTAssertEqual(store.runtimeAvailability(since: partialObservation), ["agy": false, "claude": false, "pi": false, "deepseek": true])
        XCTAssertEqual(store.confirmedRuntimeProviders, ["codex", "deepseek"])

        client.runtimeChannelErrors = []
        client.runtimeChannelAvailability = [:]
        let disabled = await store.checkRuntimeAvailability(expectedHostScope: scope, now: Date())
        guard case .checked(let disabledObservation) = disabled else { return XCTFail("Expected an explicit empty host") }
        XCTAssertEqual(store.runtimeAvailability(since: disabledObservation).count, RuntimeFeatureSupport.runtimeProviders.count)
        XCTAssertTrue(store.confirmedRuntimeProviders.isEmpty)
    }

    func testFreshConfigurationSupersedesConcurrentCachedCapabilityProbe() async {
        let client = MockSessionStoreClient(projects: [], sessions: [])
        let store = makeStore(client: client)
        let scope = store.appStore.activeHostScope
        let configurationGate = PreparedConnectionGate()
        client.runtimeConfigurationRefreshHandler = {
            await configurationGate.wait()
            client.runtimeChannelAvailability = ["deepseek": true]
        }
        let fresh = Task { await store.checkRuntimeAvailability(expectedHostScope: scope, now: Date()) }
        await configurationGate.waitUntilStarted()

        let diagnosticsGate = PreparedConnectionGate()
        client.runtimeChannelDiagnosticsHandler = {
            await diagnosticsGate.wait()
            return [:]
        }
        let cached = Task { await store.refreshAppServerModelOptions() }
        await diagnosticsGate.waitUntilStarted()
        client.runtimeChannelDiagnosticsHandler = nil
        await configurationGate.release()
        let check = await fresh.value

        await diagnosticsGate.release()
        await cached.value
        client.runtimeConfigurationRefreshHandler = nil
        guard case .checked(let observation) = check else { return XCTFail("Expected a fresh host observation") }
        XCTAssertEqual(store.runtimeAvailability(since: observation)["deepseek"], true)
        XCTAssertEqual(store.confirmedRuntimeProviders, ["deepseek"])
    }

    func testWorkspaceRechecksAfterSameHostObservationsWereRetired() async {
        let client = MockSessionStoreClient(projects: [], sessions: [], runtimeChannelAvailability: ["deepseek": true])
        let store = makeStore(client: client)
        let scope = store.appStore.activeHostScope
        let now = Date()
        await store.refreshWorkspaceRuntimeAvailability(expectedHostScope: scope, now: now)
        store.retireRuntimeCapabilityRefreshForBackground()
        XCTAssertTrue(store.confirmedRuntimeProviders.isEmpty)

        await store.refreshWorkspaceRuntimeAvailability(expectedHostScope: scope, now: now)
        XCTAssertEqual(store.confirmedRuntimeProviders, ["deepseek"])
    }

    func testHostChangeRevokesOldConfirmationBeforeSessionStoreReset() async throws {
        let client = MockSessionStoreClient(projects: [], sessions: [], runtimeChannelAvailability: ["deepseek": true])
        let store = makeStore(client: client)
        let previousScope = store.appStore.activeHostScope
        let ready = await store.checkRuntimeAvailability(expectedHostScope: previousScope, now: Date())
        guard case .checked(let observation) = ready else { return XCTFail("Expected an observed DeepSeek channel") }
        XCTAssertEqual(store.confirmedRuntimeProviders, ["deepseek"])

        let gate = PreparedConnectionGate()
        client.runtimeConfigurationRefreshHandler = { await gate.wait() }
        let pending = Task { await store.checkRuntimeAvailability(expectedHostScope: previousScope, now: Date()) }
        await gate.waitUntilStarted()
        do {
            _ = try await store.appStore.commitConnectionSettings(PreparedConnectionSettings(
                endpoint: "https://192.0.2.20:8787", token: "test-token",
                profileTarget: .newProfile(id: "mac-b", displayName: "Mac B"),
                installationID: "installation-b"
            ))
            XCTAssertTrue(store.confirmedRuntimeProviders.isEmpty)
            XCTAssertTrue(store.runtimeAvailability(since: observation).isEmpty)
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
        guard case .cancelledOrStale = await pending.value else { return XCTFail("Old host response should be discarded") }
        XCTAssertTrue(store.confirmedRuntimeProviders.isEmpty)
    }

    func testCancelledCreationConfigReadDoesNotPublishItsResults() async {
        let client = MockSessionStoreClient(projects: [], sessions: [], runtimeChannelAvailability: ["deepseek": true])
        let store = makeStore(client: client)
        let scope = store.appStore.activeHostScope
        let gate = PreparedConnectionGate()
        client.runtimeConfigurationRefreshHandler = { await gate.wait() }
        let pending = Task { await store.checkRuntimeAvailability(expectedHostScope: scope, now: Date()) }
        await gate.waitUntilStarted()
        pending.cancel()
        await gate.release()

        guard case .cancelledOrStale = await pending.value else { return XCTFail("Cancelled response should be discarded") }
        XCTAssertTrue(store.confirmedRuntimeProviders.isEmpty)
        XCTAssertEqual(store.availableRuntimeProviders, ["codex"])
    }

    func testThrowingProbeKeepsPreviouslyAvailableRuntime() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true, "deepseek": true]
        )
        let store = makeStore(client: client)
        await store.refreshAppServerModelOptions()
        XCTAssertEqual(store.availableRuntimeProviders, ["codex", "claude", "deepseek"])

        client.runtimeChannelErrors = ["codex", "deepseek"]
        await store.refreshAppServerModelOptions()
        XCTAssertEqual(
            store.availableRuntimeProviders, ["codex", "claude", "deepseek"],
            "探测抛错只说明这次没探成，不能撤下已确认可用的通道"
        )

        client.runtimeChannelErrors = []
        client.runtimeChannelAvailability["deepseek"] = false
        await store.refreshAppServerModelOptions()
        XCTAssertEqual(store.availableRuntimeProviders, ["codex", "claude"], "明确返回 false 才撤下")
    }

    func testThrowingProbeDoesNotConfirmUnseenRuntimeButRecheckRecovers() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true, "deepseek": true]
        )
        client.runtimeChannelErrors = ["deepseek"]
        let store = makeStore(client: client)
        await store.refreshAppServerModelOptions()
        XCTAssertFalse(store.isRuntimeAvailable("deepseek"), "从未确认可用的通道不能因为抛错被当成可用")

        client.runtimeChannelErrors = []
        await WorkspaceSessionRuntimeChoice.recheckUnavailable(in: store.availableRuntimeProviders) {
            await store.retryRuntimeAvailability($0.runtimeProvider)
        }

        XCTAssertEqual(store.availableRuntimeProviders, ["codex", "claude", "deepseek"])
    }

    func testTargetedReprobeRevokesExplicitlyUnsupportedGoals() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [], runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        client.runtimeThreadGoalSupport["claude"] = true
        let store = makeStore(client: client)
        await store.refreshAppServerModelOptions()
        XCTAssertTrue(store.supportsThreadGoals(runtimeProvider: "claude"))

        client.runtimeThreadGoalSupport["claude"] = false
        let recovered = await store.retryRuntimeAvailability("claude")

        XCTAssertTrue(recovered)
        XCTAssertTrue(store.isRuntimeAvailable("claude"))
        XCTAssertFalse(store.supportsThreadGoals(runtimeProvider: "claude"))
    }

    func testTargetedReprobeDistinguishesUnknownAndExplicitlyUnavailable() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [], runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        client.runtimeThreadGoalSupport["claude"] = true
        let store = makeStore(client: client)
        await store.refreshAppServerModelOptions()

        client.runtimeChannelErrors = ["claude"]
        let unknown = await store.retryRuntimeAvailability("claude")
        XCTAssertFalse(unknown)
        XCTAssertTrue(store.isRuntimeAvailable("claude"))
        XCTAssertTrue(store.supportsThreadGoals(runtimeProvider: "claude"))

        client.runtimeChannelErrors = []
        client.runtimeChannelAvailability["claude"] = false
        let unavailable = await store.retryRuntimeAvailability("claude")
        XCTAssertFalse(unavailable)
        XCTAssertFalse(store.isRuntimeAvailable("claude"))
        XCTAssertFalse(store.supportsThreadGoals(runtimeProvider: "claude"))
    }

    func testAggregateUnknownCannotDiscardNewerTargetedRecovery() async {
        await assertTargetedRecoverySurvivesOlderAggregate(olderProbeWasUnknown: true)
    }

    func testAggregateExplicitResultCannotOverwriteNewerTargetedRecovery() async {
        await assertTargetedRecoverySurvivesOlderAggregate(olderProbeWasUnknown: false)
    }

    private func assertTargetedRecoverySurvivesOlderAggregate(olderProbeWasUnknown: Bool) async {
        let diagnostics = PreparedConnectionGate()
        defer { Task { await diagnostics.release() } }
        let client = MockSessionStoreClient(
            projects: [], sessions: [], runtimeChannelAvailability: ["codex": true, "claude": false]
        )
        if olderProbeWasUnknown { client.runtimeChannelErrors = ["claude"] }
        let store = makeStore(client: client)
        client.runtimeChannelDiagnosticsHandler = {
            await diagnostics.wait()
            return [:]
        }
        let aggregate = Task { await store.refreshAppServerModelOptions() }
        await diagnostics.waitUntilStarted()

        client.runtimeChannelDiagnosticsHandler = nil
        client.runtimeChannelErrors = []
        client.runtimeChannelAvailability["claude"] = true
        client.runtimeThreadGoalSupport["claude"] = true
        let recovered = await store.retryRuntimeAvailability("claude")
        XCTAssertTrue(recovered)

        await diagnostics.release()
        await aggregate.value
        XCTAssertTrue(store.isRuntimeAvailable("claude"))
        XCTAssertTrue(store.supportsThreadGoals(runtimeProvider: "claude"))
    }

    func testRuntimeRetryCannotReportRecoveryAfterHostChangesDuringFeaturesProbe() async throws {
        let features = PreparedConnectionGate()
        defer { Task { await features.release() } }
        let client = MockSessionStoreClient(
            projects: [], sessions: [], runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        client.runtimeThreadGoalSupportHandler = { provider in
            if provider == "claude" { await features.wait() }
            return true
        }
        let store = makeStore(client: client)
        let retry = Task { await store.retryRuntimeAvailability("claude") }
        await features.waitUntilStarted()
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787", token: "test-token",
            profileTarget: .newProfile(id: "mac-b", displayName: "Mac B"),
            installationID: "installation-b"
        ))

        await features.release()
        let recovered = await retry.value
        XCTAssertFalse(recovered)
        XCTAssertFalse(store.isRuntimeAvailable("claude"))
        XCTAssertFalse(store.supportsThreadGoals(runtimeProvider: "claude"))
    }

    func testIdenticalConnectionRecommitReleasesAggregateModelRefresh() async throws {
        try await assertRetiredAggregateDoesNotOwnNextRefresh { store in
            let oldScope = store.appStore.activeHostScope
            let changed = try await store.commitPreparedConnection(PreparedConnectionSettings(
                endpoint: "http://100.64.0.20:8787", token: "test-token",
                profileTarget: .existingProfile(id: "mac-a"), installationID: "installation-a"
            ))
            XCTAssertFalse(changed)
            XCTAssertNotEqual(store.appStore.activeHostScope.generation, oldScope.generation)
        }
    }

    func testSameHostResetPreventsOldAggregateResultFromCompletingReplacement() async throws {
        try await assertRetiredAggregateDoesNotOwnNextRefresh { store in
            let oldScope = store.appStore.activeHostScope
            store.resetConnectionForSettingsChange(clearData: true)
            XCTAssertEqual(store.appStore.activeHostScope, oldScope)
        }
    }

    private func assertRetiredAggregateDoesNotOwnNextRefresh(
        retire: @MainActor (SessionStore) async throws -> Void
    ) async throws {
        let oldGate = PreparedConnectionGate()
        let newGate = PreparedConnectionGate()
        defer {
            Task { await oldGate.release() }
            Task { await newGate.release() }
        }
        let client = MockSessionStoreClient(projects: [], sessions: [], modelOptions: [Self.codexOption])
        let store = makeStore(client: client)
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787", token: "test-token",
            profileTarget: .newProfile(id: "mac-a", displayName: "Mac A"),
            installationID: "installation-a"
        ))
        client.modelOptionsGate = oldGate
        let old = Task { await store.refreshAppServerModelOptions(force: true) }
        await oldGate.waitUntilStarted()
        XCTAssertTrue(store.isRefreshingAppServerModels)

        try await retire(store)
        guard !store.isRefreshingAppServerModels else {
            XCTFail("旧刷新不能继续占用新连接的模型目录")
            await oldGate.release()
            await old.value
            return
        }

        client.modelOptionsGate = newGate
        let replacement = Task { await store.refreshAppServerModelOptions(force: true) }
        await newGate.waitUntilStarted()

        await oldGate.release()
        await old.value
        XCTAssertTrue(store.isRefreshingAppServerModels)
        XCTAssertTrue(store.appServerModelOptions.isEmpty)

        client.modelOptionsResult = [Self.claudeOption]
        await newGate.release()
        await replacement.value
        XCTAssertFalse(store.isRefreshingAppServerModels)
        XCTAssertEqual(store.appServerModelOptions, [Self.claudeOption])
    }

    func testRecheckOnlyProbesUnavailableRuntimes() async {
        var probed: [WorkspaceSessionRuntimeChoice] = []
        await WorkspaceSessionRuntimeChoice.recheckUnavailable(in: ["codex", "claude"]) {
            probed.append($0)
            return false
        }
        XCTAssertEqual(probed, [.agy, .deepseek, .pi])

        probed = []
        await WorkspaceSessionRuntimeChoice.recheckUnavailable(in: []) {
            probed.append($0)
            return false
        }
        XCTAssertEqual(probed, [.claude, .agy, .deepseek, .pi], "空集合时 Codex 是兜底可用项，不需要重探")
    }

    func testRuntimeMissingFromAggregateIsFilledByTargetedFetch() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            modelOptions: [Self.codexOption],
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        client.modelOptionsByRuntime["claude"] = [Self.claudeOption]
        let store = makeStore(client: client)

        await store.refreshAppServerModelOptions()
        XCTAssertEqual(store.appServerModelOptions.map(\.model), ["gpt-live"])

        await store.prepareTurnModelOptions(runtimeProvider: "claude", hostScope: store.appStore.activeHostScope)

        XCTAssertEqual(client.targetedModelOptionsRequests, ["claude"], "聚合目录缺 Claude 时不能记成已刷新")
        XCTAssertEqual(Set(store.appServerModelOptions.map(\.model)), ["gpt-live", "opus"])
    }

    func testRefreshKeepsPreviousCatalogOfRuntimeMissingFromAggregate() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            modelOptions: [Self.codexOption, Self.claudeOption],
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let store = makeStore(client: client)
        await store.refreshAppServerModelOptions(force: true)
        XCTAssertEqual(Set(store.appServerModelOptions.map(\.model)), ["gpt-live", "opus"])

        client.modelOptionsResult = [Self.codexOption]
        await store.refreshAppServerModelOptions(force: true)
        XCTAssertEqual(
            Set(store.appServerModelOptions.map(\.model)), ["gpt-live", "opus"],
            "Claude 这一半这次没拉成时保留上一份目录，菜单不能退回内置兜底"
        )

        client.runtimeChannelAvailability["claude"] = false
        await store.refreshAppServerModelOptions(force: true)
        XCTAssertEqual(store.appServerModelOptions.map(\.model), ["gpt-live"], "通道已关闭时不再保留旧目录")
    }

    func testRetainedCatalogIsRecheckedAndClearedWhenRuntimeNowReturnsEmpty() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            modelOptions: [Self.codexOption, Self.claudeOption],
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let store = makeStore(client: client)
        await store.refreshAppServerModelOptions(force: true)

        // Claude 这次成功返回空目录：聚合结果里看不出来，只能先沿用，再由定向补拉确认。
        client.modelOptionsResult = [Self.codexOption]
        client.modelOptionsByRuntime["claude"] = []
        await store.refreshAppServerModelOptions(force: true)
        await store.prepareTurnModelOptions(runtimeProvider: "claude", hostScope: store.appStore.activeHostScope)

        XCTAssertEqual(client.targetedModelOptionsRequests, ["claude"], "沿用的旧目录不能挡住定向补拉")
        XCTAssertEqual(store.appServerModelOptions.map(\.model), ["gpt-live"], "电脑端已移除的模型不能一直可选")

        await store.prepareTurnModelOptions(runtimeProvider: "codex", hostScope: store.appStore.activeHostScope)
        XCTAssertEqual(client.targetedModelOptionsRequests, ["claude"], "聚合目录已确认的 Runtime 不重复补拉")
    }

    func testDefaultModelCatalogRefetchesAfterFailedStartupRefresh() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            modelOptionsError: URLError(.notConnectedToInternet),
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let store = makeStore(client: client)
        // 启动时连接还没就绪：聚合刷新失败，也记下 5 分钟负缓存。
        await store.refreshAppServerModelOptions()
        client.modelOptionsError = nil
        client.modelOptionsResult = [Self.codexOption, Self.claudeOption]
        await store.prepareTurnModelOptions(runtimeProvider: "claude", hostScope: store.appStore.activeHostScope)
        XCTAssertTrue(client.targetedModelOptionsRequests.isEmpty, "发送路径沿用负缓存，不重复请求")
        XCTAssertTrue(store.modelCatalogIsMissing(runtimeProvider: "claude"))

        await store.refreshPickerModelCatalog(runtimeProviders: ["codex", "claude"], force: false)

        XCTAssertEqual(Set(store.appServerModelOptions.map(\.model)), ["gpt-live", "opus"], "默认模型页不能停在「型号未确认」")
        XCTAssertFalse(store.modelCatalogIsMissing(runtimeProvider: "codex"))
        XCTAssertFalse(store.modelCatalogIsMissing(runtimeProvider: "claude"))
    }

    func testComposerRefetchesMissingRuntimeAfterFailedStartupRefresh() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            modelOptionsError: URLError(.notConnectedToInternet),
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let store = makeStore(client: client)
        // 冷启动或回前台时，工作区页的首次聚合刷新早于 Tailcat 隧道就绪：失败也给所有 Runtime
        // 记下 5 分钟负缓存（#1000）。
        await store.refreshAppServerModelOptions()
        client.modelOptionsError = nil
        client.modelOptionsByRuntime["claude"] = [Self.claudeOption]

        // 连接恢复后打开 Claude 会话：输入框准备时补拉，不能等用户手动「刷新模型列表」。
        await store.refreshPickerModelCatalog(runtimeProviders: ["claude"], force: false)

        XCTAssertEqual(client.targetedModelOptionsRequests, ["claude"], "启动时那次失败不能挡住输入框补拉")
        XCTAssertFalse(store.modelCatalogIsMissing(runtimeProvider: "claude"))

        await store.refetchMissingModelCatalogs(runtimeProviders: ["claude"])
        XCTAssertEqual(client.targetedModelOptionsRequests, ["claude"], "目录已补齐后打开菜单不重复请求")
    }

    func testModelMenuRefetchesAfterComposerPrepareAlsoFailed() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            modelOptionsError: URLError(.notConnectedToInternet),
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let store = makeStore(client: client)
        // 恢复到 Claude 会话时输入框准备得太早，聚合刷新和定向补拉都失败了。
        await store.refreshPickerModelCatalog(runtimeProviders: ["claude"], force: false)
        XCTAssertEqual(client.targetedModelOptionsRequests, ["claude"])
        XCTAssertTrue(store.modelCatalogIsMissing(runtimeProvider: "claude"))

        client.modelOptionsError = nil
        client.modelOptionsByRuntime["claude"] = [Self.claudeOption]
        // 发送路径仍沿用负缓存。
        await store.prepareTurnModelOptions(runtimeProvider: "claude", hostScope: store.appStore.activeHostScope)
        XCTAssertEqual(client.targetedModelOptionsRequests, ["claude"], "发送路径不越过负缓存")

        // 连接就绪后用户打开模型菜单：越过负缓存补拉，菜单就地换成真实目录。
        await store.refetchMissingModelCatalogs(runtimeProviders: ["claude"])
        XCTAssertEqual(client.targetedModelOptionsRequests, ["claude", "claude"])
        XCTAssertEqual(store.appServerModelOptions.map(\.model), ["opus"])
    }

    func testModelMenuPreservesPendingSendCatalogAfterNegativeCacheExpires() async {
        let client = MockSessionStoreClient(projects: [], sessions: [])
        client.modelOptionsByRuntime["claude"] = [Self.claudeOption]
        let targetedGate = PreparedConnectionGate()
        client.targetedModelOptionsGate = targetedGate
        let store = makeStore(client: client)
        let hostScope = store.appStore.activeHostScope
        // 失败的负缓存已过期，发送先发起补拉；用户在响应回来前打开模型菜单。
        store.turnModelRefreshByRuntime["claude"] = (hostScope, Date().addingTimeInterval(-301))
        let send = Task {
            await store.prepareTurnModelOptions(runtimeProvider: "claude", hostScope: hostScope)
        }
        await targetedGate.waitUntilStarted()
        let menu = Task { await store.refetchMissingModelCatalogs(runtimeProviders: ["claude"]) }
        for _ in 0..<5 { await Task.yield() }
        await targetedGate.release()
        await send.value
        await menu.value

        XCTAssertEqual(client.targetedModelOptionsRequests, ["claude"], "菜单应复用发送的在途请求")
        XCTAssertEqual(store.appServerModelOptions.map(\.model), ["opus"], "成功目录不能因打开菜单被当成过期结果丢掉")
        XCTAssertFalse(store.modelCatalogIsMissing(runtimeProvider: "claude"))
    }

    func testDefaultModelCatalogWaitsForInFlightAggregateRefresh() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            modelOptionsError: URLError(.timedOut),
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        client.modelOptionsByRuntime = ["codex": [Self.codexOption], "claude": [Self.claudeOption]]
        let aggregateGate = PreparedConnectionGate()
        let targetedGate = PreparedConnectionGate()
        client.modelOptionsGate = aggregateGate
        client.targetedModelOptionsGate = targetedGate
        let store = makeStore(client: client)

        // 设置页根层的聚合刷新在途，随后失败；默认模型页在它收尾前打开。
        let aggregate = Task { await store.refreshAppServerModelOptions() }
        await aggregateGate.waitUntilStarted()
        let page = Task {
            await store.refreshPickerModelCatalog(runtimeProviders: ["codex", "claude"], force: false)
        }
        // 让页面任务先跑到第一个挂起点（修复前是定向请求，修复后是等聚合刷新收尾），再放行聚合失败。
        for _ in 0..<5 { await Task.yield() }
        await aggregateGate.release()
        await aggregate.value
        await targetedGate.waitUntilStarted()
        await targetedGate.release()
        await page.value

        XCTAssertEqual(
            Set(store.appServerModelOptions.map(\.model)), ["gpt-live", "opus"],
            "聚合刷新失败不能让同时发出的定向结果被当成过期丢掉"
        )
    }

    func testDefaultModelCatalogSkipsRuntimesAlreadyInCatalog() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            modelOptions: [Self.codexOption, Self.claudeOption],
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let store = makeStore(client: client)
        await store.refreshPickerModelCatalog(runtimeProviders: ["codex", "claude"], force: false)
        let aggregateCalls = client.modelOptionsCallCount

        await store.refreshPickerModelCatalog(runtimeProviders: ["codex", "claude"], force: false)

        XCTAssertTrue(client.targetedModelOptionsRequests.isEmpty, "目录齐全时不定向补拉")
        XCTAssertEqual(client.modelOptionsCallCount, aggregateCalls, "非强制刷新沿用聚合目录缓存")
    }

    private static let codexOption = CodexAppServerModelOption(
        id: "gpt-live", provider: "openai", runtimeProvider: "codex", isDefault: true
    )
    private static let claudeOption = CodexAppServerModelOption(
        id: "opus", provider: "anthropic", runtimeProvider: "claude", isDefault: true
    )

    private func makeStore(client: MockSessionStoreClient) -> SessionStore {
        SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
                     logStore: LogStore(), clientFactory: { client })
    }
}
