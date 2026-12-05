import SwiftUI
import XCTest
@testable import MimiRemote

/// Runtime 可用性与模型目录共用一次刷新：一次没探成或某个通道缺席，
/// 不能把可用通道标成不可用（#777），也不能让菜单落到内置兜底（#778）。
@MainActor
final class RuntimeCatalogRefreshTests: XCTestCase {
    func testDirectCreationUsesOnlyAvailableRuntimeWithoutOpeningWorkspace() async throws {
        for choice in WorkspaceSessionRuntimeChoice.allCases {
            let form = try await mountCreationSheet()
            defer { form.close() }

            try await waitFor { form.configuration.pending }
            let poll = await form.store.availableSessionRuntimeProviders(client: form.client)
            XCTAssertEqual(poll, ["codex"], "表单等待全量配置时，会话库仍能读到旧快照")
            let create = try await form.button("newSession.create", enabled: false)
            _ = create.accessibilityActivate()
            await Task.yield()
            XCTAssertNil(form.store.selectedSessionID)

            form.configuration.reply(.success(config(for: choice)))
            let ready = try await form.button("newSession.create", enabled: true)
            XCTAssertEqual(form.store.availableRuntimeProviders, [choice.runtimeProvider])
            XCTAssertNil(form.store.selectedSessionID)
            XCTAssertTrue(ready.accessibilityActivate())
            let draft = try await waitFor { form.store.selectedSession }
            XCTAssertTrue(draft.isLocalDraft)
            XCTAssertEqual(draft.runtimeProvider, choice.runtimeProvider)
        }
    }

    func testCreationRemainsDisabledAfterConfigurationFailureUntilRetrySucceeds() async throws {
        let form = try await mountCreationSheet()
        defer { form.close() }
        try await waitFor { form.configuration.pending }
        form.configuration.reply(.failure(URLError(.notConnectedToInternet)))

        let retry = try await form.button("newSession.retry", enabled: true)
        _ = try await form.button("newSession.create", enabled: false)
        XCTAssertEqual(form.store.availableRuntimeProviders, ["codex"])
        XCTAssertTrue(retry.accessibilityActivate())

        try await waitFor { form.configuration.pending }
        _ = try await form.button("newSession.create", enabled: false)
        XCTAssertNil(form.store.selectedSessionID)
        form.configuration.reply(.success(config(for: .deepseek)))
        let create = try await form.button("newSession.create", enabled: true)
        XCTAssertTrue(create.accessibilityActivate())
        let draft = try await waitFor { form.store.selectedSession }
        XCTAssertEqual(draft.runtimeProvider, "deepseek")
    }

    func testWorkspaceUsesDiscoveredRuntimeWhenPreferredCodexIsDisabled() async throws {
        let client = MockSessionStoreClient(projects: [], sessions: [], runtimeChannelAvailability: ["deepseek": true])
        let store = makeStore(client: client)
        let primary = try await store.primarySessionRuntimeProvider(client: client)
        XCTAssertEqual(primary, "deepseek")
        XCTAssertEqual(store.availableRuntimeProviders, ["deepseek"])

        let state = WorkspaceRuntimeSelectionState(manualRuntime: .codex)
        XCTAssertEqual(state.resolvedBrowseScope(
            preferredRuntime: .codex, defaultShowAllRuntimes: false, availableRuntimeProviders: store.availableRuntimeProviders
        ), .single(.deepseek))
    }

    func testCreationProbeDistinguishesNoAvailableRuntimeFromFailedProbe() async throws {
        let client = MockSessionStoreClient(projects: [], sessions: [], runtimeChannelAvailability: [:])
        let store = makeStore(client: client)
        let providers = RuntimeFeatureSupport.runtimeProviders
        let confirmed = try await store.refreshCreationRuntimeAvailability(providers: providers)
        XCTAssertTrue(confirmed.isEmpty)
        XCTAssertTrue(store.availableRuntimeProviders.isEmpty)

        client.runtimeChannelErrors = ["deepseek"]
        do {
            _ = try await store.refreshCreationRuntimeAvailability(providers: providers)
            XCTFail("探测失败不能当作所有通道已确认关闭")
        } catch {
            XCTAssertTrue(store.availableRuntimeProviders.isEmpty)
        }
    }

    func testPartialCreationProbeExcludesUnconfirmedCachedRuntime() async throws {
        let form = try await mountCreationSheet(cachedChoice: .deepseek, nativeHealth: .failure(URLError(.timedOut)))
        defer { form.close() }
        try await waitFor { form.configuration.pending }
        form.configuration.reply(.success(config(for: .codex, .deepseek)))

        let create = try await form.button("newSession.create", enabled: true)
        XCTAssertEqual(form.store.availableRuntimeProviders, ["codex", "deepseek"])
        XCTAssertTrue(create.accessibilityActivate())
        let draft = try await waitFor { form.store.selectedSession }
        XCTAssertEqual(draft.runtimeProvider, "codex", "DeepSeek 健康探测失败，不能沿用上次的选择")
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
        XCTAssertEqual(probed, [.agy, .deepseek])

        probed = []
        await WorkspaceSessionRuntimeChoice.recheckUnavailable(in: []) {
            probed.append($0)
            return false
        }
        XCTAssertEqual(probed, WorkspaceSessionRuntimeChoice.allCases)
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

    // MARK: - 新建表单

    private func config(for choices: WorkspaceSessionRuntimeChoice...) -> CodexAppServerConfigResponse {
        let channels = choices.map { choice in
            switch choice {
            case .codex: makeCodexChannelMetadata()
            case .claude: makeClaudeChannelMetadata()
            case .agy, .deepseek:
                CodexAppServerChannelMetadata(
                    id: choice.rawValue, runtimeID: choice.rawValue, title: choice.rawValue, provider: choice.rawValue,
                    type: choice == .deepseek ? "harness_native" : "agy_acp_adapter",
                    protocolName: choice == .deepseek ? AppServerRuntimeBundle.nativeHarnessProtocol : "app_server_jsonrpc_stdio_v1",
                    enabled: true, gatewayWSURL: "wss://creation.example.invalid", gatewayAvailable: true, managed: false,
                    experimental: nil, lifecycle: nil, bridge: nil, methods: nil, capabilities: nil
                )
            }
        }
        return makeDirectAppServerConfig(
            project: makeProject(id: "creation"), gatewayAvailable: choices.contains(.codex), channels: channels
        )
    }

    private func mountCreationSheet(
        cachedChoice: WorkspaceSessionRuntimeChoice = .codex,
        nativeHealth: Result<Bool, Error> = .success(true)
    ) async throws -> CreationForm {
        let app = makeIsolatedAppStore()
        let cached = config(for: cachedChoice)
        let configuration = PendingConfiguration()
        let endpoint = "https://creation.example.invalid"
        let token = "fixture"
        let harness = FakeHarnessSessionClient()
        harness.channelAvailableResult = nativeHealth
        let bundle = AppServerRuntimeBundle(
            endpoint: endpoint, token: token, preparedConfig: cached,
            harnessFactory: { _, _ in harness },
            configProvider: { try await configuration.read() }
        )
        let target = PreparedConnectionProfileTarget.newProfile(id: "creation", displayName: "Creation")
        let lease = PreparedHostLease(endpoint: endpoint, installationID: "creation", profileTarget: target,
                                      profileRevision: nil, tokenFingerprint: connectionCredentialFingerprint(token))
        try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: endpoint, token: token, profileTarget: target, installationID: "creation",
            hostContext: PreparedHostContext(lease: lease, runtimeBundle: bundle, expiresAt: Date().addingTimeInterval(60))
        ))
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: bundle)
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client })
        store.sidebarProjects = cached.projects
        store.availableRuntimeProviders = [cachedChoice.runtimeProvider]

        let suite = "RuntimeCatalogRefreshTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(cachedChoice.rawValue, forKey: "newSession.lastRuntime")
        let sheet = NewSessionSheet(onCreated: { _ in }, onOpenWorkspaces: {})
            .environmentObject(app)
            .environmentObject(store)
            .environmentObject(ThemeStore(defaults: defaults))
            .defaultAppStorage(defaults)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: sheet)
        window.makeKeyAndVisible()
        return CreationForm(store: store, client: client, configuration: configuration, window: window, previous: previous)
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

@MainActor
private final class PendingConfiguration {
    var pending: CheckedContinuation<CodexAppServerConfigResponse, Error>?

    func read() async throws -> CodexAppServerConfigResponse {
        try await withCheckedThrowingContinuation { pending = $0 }
    }

    func reply(_ result: Result<CodexAppServerConfigResponse, Error>) {
        pending?.resume(with: result)
        pending = nil
    }
}

@MainActor
private struct CreationForm {
    let store: SessionStore
    let client: CodexAppServerRuntimeRoutingSessionAPIClient
    let configuration: PendingConfiguration
    let window: UIWindow
    let previous: UIWindow?

    func close() {
        window.isHidden = true
        window.rootViewController = nil
        configuration.reply(.failure(CancellationError()))
        previous?.makeKey()
    }

    func button(_ identifier: String, enabled: Bool) async throws -> NSObject {
        try await waitFor {
            window.layoutIfNeeded()
            var visited = Set<ObjectIdentifier>()
            @MainActor
            func search(_ node: NSObject) -> NSObject? {
                guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
                let selector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
                if node.responds(to: selector),
                   node.perform(selector)?.takeUnretainedValue() as? String == identifier,
                   node.accessibilityTraits.contains(.button),
                   node.accessibilityTraits.contains(.notEnabled) != enabled {
                    return node
                }
                var children = node.accessibilityElements as? [NSObject] ?? []
                let count = node.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    children += (0..<count).compactMap { node.accessibilityElement(at: $0) as? NSObject }
                }
                if let view = node as? UIView { children += view.subviews }
                // 无外部辅助技术客户端时，SwiftUI 滚动容器通过平台节点提供按钮。
                let platformNode = NSSelectorFromString("accessibilityNodeForPlatformElement")
                if node is UIScrollView, node.responds(to: platformNode),
                   let child = node.perform(platformNode)?.takeUnretainedValue() as? NSObject {
                    children.append(child)
                }
                return children.lazy.compactMap { search($0) }.first
            }
            return search(window)
        }
    }
}

@discardableResult
@MainActor
private func waitFor<T>(_ value: () -> T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    let deadline = ContinuousClock.now + .seconds(4)
    while ContinuousClock.now < deadline {
        if let result = value() { return result }
        try await Task.sleep(for: .milliseconds(20))
    }
    return try XCTUnwrap(value(), file: file, line: line)
}
