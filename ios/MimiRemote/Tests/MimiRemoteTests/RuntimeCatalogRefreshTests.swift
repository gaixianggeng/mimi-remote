import SwiftUI
import XCTest
@testable import MimiRemote

/// Runtime 可用性与模型目录共用一次刷新：一次没探成或某个通道缺席，
/// 不能把可用通道标成不可用（#777），也不能让菜单落到内置兜底（#778）。
@MainActor
final class RuntimeCatalogRefreshTests: XCTestCase {
    func testDirectCreationUsesOnlyAvailableRuntimeWithoutOpeningWorkspace() async throws {
        for choice in WorkspaceSessionRuntimeChoice.allCases {
            let form = try await makeCreationForm()
            let probe = try await form.beginRefresh()
            let poll = await form.store.availableSessionRuntimeProviders(client: form.client)
            XCTAssertEqual(poll, ["codex"], "表单等待全量配置时，会话库仍能读到旧快照")
            XCTAssertEqual(form.options, .loading)
            XCTAssertNil(form.createAction)

            form.configuration.reply(.success(config(for: choice)))
            await probe.value
            XCTAssertEqual(form.store.availableRuntimeProviders, [choice.runtimeProvider])
            XCTAssertEqual(form.options, .available([choice]))
            XCTAssertNil(form.store.selectedSessionID)
            let create = try XCTUnwrap(form.createAction)
            await create()
            let draft = try XCTUnwrap(form.store.selectedSession)
            XCTAssertTrue(draft.isLocalDraft)
            XCTAssertEqual(draft.runtimeProvider, choice.runtimeProvider)
        }
    }

    func testCreationRemainsDisabledAfterConfigurationFailureUntilRetrySucceeds() async throws {
        let form = try await makeCreationForm()
        let probe = try await form.beginRefresh()
        let error = URLError(.notConnectedToInternet)
        form.configuration.reply(.failure(error))
        await probe.value
        XCTAssertEqual(form.options, .failed(UserFacingError(error).message))
        XCTAssertNil(form.createAction)
        XCTAssertEqual(form.store.availableRuntimeProviders, ["codex"])

        let failedRequest = form.request
        form.runtimeForm.retry()
        XCTAssertNotEqual(form.request, failedRequest)
        XCTAssertEqual(form.options, .loading)
        let retry = try await form.beginRefresh()
        XCTAssertNil(form.createAction)
        XCTAssertNil(form.store.selectedSessionID)
        form.configuration.reply(.success(config(for: .deepseek)))
        await retry.value
        let create = try XCTUnwrap(form.createAction)
        await create()
        XCTAssertEqual(form.store.selectedSession?.runtimeProvider, "deepseek")
    }

    func testOpenFormAdoptsNewerConfirmedRuntimeOnSameHost() async throws {
        let form = try await makeCreationForm()
        let request = form.request
        let first = try await form.beginRefresh()
        form.configuration.reply(.success(config(for: .codex)))
        await first.value
        XCTAssertEqual(form.options, .available([.codex]))

        let update = Task { await form.store.retryRuntimeAvailability("deepseek") }
        try await form.configuration.waitUntilRequested()
        form.configuration.reply(.success(config(for: .deepseek)))
        let recovered = await update.value
        XCTAssertTrue(recovered)
        XCTAssertEqual(form.request, request)
        XCTAssertEqual(form.options, .available([.deepseek]))
        let create = try XCTUnwrap(form.createAction)
        await create()
        XCTAssertEqual(form.store.selectedSession?.runtimeProvider, "deepseek")
    }

    func testFormRestoresRetryOrConfirmedChoicesAfterUnderlyingCancellation() async throws {
        let form = try await makeCreationForm()
        let first = try await form.beginRefresh()
        form.configuration.reply(.failure(CancellationError()))
        await first.value
        XCTAssertFalse(first.isCancelled)
        XCTAssertEqual(form.options, .failed(nil))
        XCTAssertNil(form.createAction)

        form.runtimeForm.retry()
        let retry = try await form.beginRefresh()
        form.configuration.reply(.success(config(for: .deepseek)))
        await retry.value
        XCTAssertEqual(form.options, .available([.deepseek]))

        let refresh = try await form.beginRefresh()
        XCTAssertEqual(form.options, .loading)
        form.configuration.reply(.failure(CancellationError()))
        await refresh.value
        XCTAssertFalse(refresh.isCancelled)
        XCTAssertEqual(form.options, .available([.deepseek]))
        XCTAssertNotNil(form.createAction)
    }

    func testOpenFormOffersRetryAfterNewConfigurationHealthProbeFails() async throws {
        let client = MockSessionStoreClient(projects: [], sessions: [], runtimeChannelAvailability: ["codex": true])
        let form = try await makeCreationForm(sessionClient: client)
        let first = try await form.beginRefresh()
        form.configuration.reply(.success(config(for: .codex)))
        await first.value
        XCTAssertEqual(form.options, .available([.codex]))

        var healthRequests = 0
        client.runtimeChannelAvailableHandler = { provider in
            guard provider == "deepseek" else { return false }
            healthRequests += 1
            XCTAssertFalse(form.store.availableRuntimeProviders.contains("codex"))
            XCTAssertEqual(form.options, .loading)
            XCTAssertNil(form.createAction)
            throw URLError(.timedOut)
        }
        let background = Task { await form.store.retryRuntimeAvailability("deepseek") }
        try await form.configuration.waitUntilRequested()
        form.configuration.reply(.success(config(for: .deepseek)))
        let recovered = await background.value
        client.runtimeChannelAvailableHandler = nil
        XCTAssertEqual(healthRequests, 1)
        XCTAssertFalse(recovered)
        XCTAssertEqual(form.options, .failed(UserFacingError(URLError(.timedOut)).message))
        XCTAssertNil(form.createAction)

        client.runtimeChannelAvailability = ["deepseek": true]
        form.runtimeForm.retry()
        let retry = try await form.beginRefresh()
        XCTAssertEqual(form.options, .loading)
        form.configuration.reply(.success(config(for: .deepseek)))
        await retry.value
        XCTAssertEqual(form.options, .available([.deepseek]))
        let create = try XCTUnwrap(form.createAction)
        await create()
        XCTAssertEqual(form.store.selectedSession?.runtimeProvider, "deepseek")
    }

    func testSameHostConfigurationInvalidationRevokesWorkspaceAndFormCreationUntilRetry() async throws {
        let cached = makeSession(id: "cached", projectID: "creation", title: "Cached", status: "completed",
                                 source: "codex", runtimeProvider: "codex")
        let client = MockSessionStoreClient(projects: [], sessions: [cached], runtimeChannelAvailability: ["codex": true])
        let form = try await makeCreationForm(sessionClient: client)
        let store = form.store
        let first = try await form.beginRefresh()
        form.configuration.reply(.success(config(for: .codex)))
        await first.value
        let originalCreate = try XCTUnwrap(form.createAction)
        var tapped: WorkspaceSessionRuntimeChoice?
        func plus(_ runtime: WorkspaceSessionRuntimeChoice) -> (() -> Void)? {
            runtime.workspaceCreationAction(in: store, enabledRuntimes: form.request.enabled) { tapped = $0 }
        }
        let originalPlus = try XCTUnwrap(plus(.codex))
        let project = try XCTUnwrap(store.sidebarProjects.first)
        let key = WorkspaceSessionPresentationKey(hostScope: store.appStore.activeHostScope, workspaceID: project.id,
                                                  workspacePath: project.path, runtimeProvider: "codex")
        let cachedPage = try await WorkspaceSessionPresentation.firstPage(for: key, in: store, restartFromFirst: false)
        XCTAssertEqual(cachedPage?.sessions.map(\.id), [cached.id])

        let bundle = try XCTUnwrap(store.appStore.activeRuntimeBundle)
        let reload = Task { try await WorkspaceSessionPresentation.firstPage(for: key, in: store, restartFromFirst: true) }
        try await form.configuration.waitUntilRequested()
        await bundle.codex.invalidateConfigSnapshot()
        form.configuration.reply(.success(config(for: .deepseek)))
        guard case .failure(let error) = await reload.result else { return XCTFail("换代后旧请求不能提交") }
        XCTAssertTrue(error is CancellationError)
        XCTAssertFalse(reload.isCancelled)
        _ = await store.availableSessionRuntimeProviders(client: client)
        XCTAssertEqual(store.directoryScopedSessions(workspaceID: project.id, runtimeProvider: "codex").map(\.id), [cached.id])
        XCTAssertNil(plus(.codex))
        XCTAssertEqual(form.options, .failed(nil))
        XCTAssertNil(form.createAction)
        originalPlus()
        await originalCreate()
        XCTAssertNil(tapped)
        XCTAssertNil(store.selectedSessionID)

        form.runtimeForm.retry()
        let retry = try await form.beginRefresh()
        XCTAssertEqual(form.options, .loading)
        XCTAssertNil(plus(.codex))
        XCTAssertNil(plus(.deepseek))
        client.runtimeChannelAvailability = ["deepseek": true]
        form.configuration.reply(.success(config(for: .deepseek)))
        await retry.value
        XCTAssertNil(plus(.codex))
        try XCTUnwrap(plus(.deepseek))()
        XCTAssertEqual(tapped, .deepseek)
        XCTAssertEqual(form.options, .available([.deepseek]))
        let create = try XCTUnwrap(form.createAction)
        await create()
        XCTAssertEqual(store.selectedSession?.runtimeProvider, "deepseek")
    }

    func testCallerCancelledConfigurationReadPreservesConfirmedCreation() async throws {
        let form = try await makeCreationForm()
        let first = try await form.beginRefresh()
        form.configuration.reply(.success(config(for: .codex)))
        await first.value

        let update = Task { await form.store.retryRuntimeAvailability("deepseek") }
        try await form.configuration.waitUntilRequested()
        XCTAssertNil(form.createAction)
        update.cancel()
        form.configuration.reply(.failure(CancellationError()))
        let recovered = await update.value
        XCTAssertFalse(recovered)
        XCTAssertEqual(form.store.creationRuntimeProviders, ["codex"])
        XCTAssertEqual(form.options, .available([.codex]))
        XCTAssertNotNil(form.createAction)
    }

    func testLocallyDisabledDeepSeekIsDiscoveredButCannotCreateUntilEnabled() async throws {
        let suite = "RuntimeCatalogRefreshTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey
        defaults.set("codex,agy", forKey: key)
        let setting = AppStorage(wrappedValue: "", key, store: defaults)
        let form = try await makeCreationForm(enabledRawValue: setting.projectedValue)
        let probe = try await form.beginRefresh()
        form.configuration.reply(.success(config(for: .deepseek)))
        await probe.value
        let available = form.store.availableRuntimeProviders
        XCTAssertEqual(available, ["deepseek"])
        guard case .locallyDisabled(let recovery) = form.options else { return XCTFail("应提示开启唯一可用助手") }
        XCTAssertEqual(recovery, .enable(.deepseek))
        XCTAssertEqual(recovery.message, L10n.format("ui.new_session_runtime_disabled_locally", "DeepSeek Harness"))
        XCTAssertEqual(recovery.buttonTitle, L10n.format("ui.new_session_enable_runtime", "DeepSeek Harness"))
        XCTAssertNil(form.createAction)

        let filters = WorkspaceRuntimeFilterOptions(enabledRawValue: form.enabledRawValue)
        XCTAssertTrue(filters.showsAll)
        XCTAssertEqual(filters.runtimes, [.codex, .agy])
        let enabled = Set(filters.runtimes)
        let selection = WorkspaceRuntimeSelectionState()
        let scope = selection.resolvedBrowseScope(
            preferredRuntime: .codex, defaultShowAllRuntimes: false, availableRuntimeProviders: available, enabledRuntimes: enabled
        )
        XCTAssertEqual(scope, .single(.codex))
        XCTAssertEqual(selection.resolvedBrowseScope(
            preferredRuntime: .codex, defaultShowAllRuntimes: true, availableRuntimeProviders: available, enabledRuntimes: enabled
        ), .all)
        let selected = try XCTUnwrap(scope.singleRuntimeChoice)
        XCTAssertNil(selected.workspaceCreationAction(in: form.store, enabledRuntimes: enabled) { _ in
            XCTFail("本机开启的两个通道都不可用")
        })

        let previousRequest = form.request
        recovery.perform(enabledRawValue: setting.projectedValue) { XCTFail("单通道应直接开启") }
        XCTAssertEqual(defaults.string(forKey: key), "codex,agy,deepseek")
        XCTAssertNotEqual(form.request, previousRequest)
        XCTAssertEqual(form.options, .loading)
        XCTAssertNil(form.createAction)
        let updated = try await form.beginRefresh()
        form.configuration.reply(.success(config(for: .deepseek)))
        await updated.value
        XCTAssertEqual(form.options, .available([.deepseek]))
        XCTAssertEqual(form.options.selection(lastRuntimeID: "codex", preferred: .agy), .deepseek)
        let create = try XCTUnwrap(form.createAction)
        await create()
        XCTAssertEqual(form.store.selectedSession?.isLocalDraft, true)
        XCTAssertEqual(form.store.selectedSession?.runtimeProvider, "deepseek")
    }

    func testMultipleLocallyDisabledAssistantsOpenModelSettings() async throws {
        let form = try await makeCreationForm(enabledRawValue: .constant("codex,agy"))
        let probe = try await form.beginRefresh()
        form.configuration.reply(.success(config(for: .deepseek, .claude)))
        await probe.value
        guard case .locallyDisabled(let recovery) = form.options else { return XCTFail("应提示进入模型设置") }
        XCTAssertEqual(recovery, .modelSettings([.claude, .deepseek]))
        let names = ["Claude Code", "DeepSeek Harness"].joined(separator: L10n.text("ui.new_session_runtime_name_separator"))
        XCTAssertEqual(recovery.message, L10n.format("ui.new_session_runtimes_disabled_locally", names))
        XCTAssertEqual(
            L10n.text("ui.new_session_runtimes_disabled_locally", language: .english),
            "The assistants on this computer are all turned off on this device: %@."
        )
        XCTAssertEqual(recovery.buttonTitle, L10n.text("ui.new_session_open_model_settings"))
        XCTAssertNil(form.createAction)
        var openedSettings = false
        recovery.perform(enabledRawValue: Binding(get: { "codex,agy" }, set: { _ in XCTFail("应保留本机设置") })) {
            openedSettings = true
        }
        XCTAssertTrue(openedSettings)
    }

    func testOlderPollFinishesLastAndReturnsNewlyConfirmedChannels() async throws {
        let form = try await makeCreationForm()
        let gate = PreparedConnectionGate()
        defer { Task { await gate.release() } }
        let oldClient = MockSessionStoreClient(projects: [], sessions: [])
        oldClient.runtimeChannelAvailableHandler = { provider in
            if provider == "deepseek" { await gate.wait() }
            return provider == "codex"
        }
        let poll = Task { await form.store.availableSessionRuntimeProviders(client: oldClient) }
        await gate.waitUntilStarted()
        let newProbe = try await form.beginRefresh()
        form.configuration.reply(.success(config(for: .deepseek)))
        await newProbe.value
        await gate.release()
        let channels = await poll.value
        XCTAssertEqual(form.store.availableRuntimeProviders, ["deepseek"])
        XCTAssertEqual(channels, ["deepseek"])
    }

    func testWorkspaceRetrySupersedesPollOfOldConfigurationForSelectionAndCreation() async throws {
        let form = try await makeCreationForm()
        let retry = Task { await form.store.retryRuntimeAvailability("deepseek") }
        try await form.configuration.waitUntilRequested()
        let poll = await form.store.availableSessionRuntimeProviders(client: form.client)
        XCTAssertEqual(poll, ["codex"])
        XCTAssertEqual(form.store.availableRuntimeProviders, ["codex"])

        form.configuration.reply(.success(config(for: .deepseek)))
        let recovered = await retry.value
        XCTAssertTrue(recovered)
        let available = form.store.availableRuntimeProviders
        XCTAssertEqual(available, ["deepseek"])
        let scope = WorkspaceRuntimeSelectionState().resolvedBrowseScope(
            preferredRuntime: .codex, defaultShowAllRuntimes: false, availableRuntimeProviders: available,
            enabledRuntimes: form.request.enabled
        )
        XCTAssertEqual(scope, .single(.deepseek))
        let selected = try XCTUnwrap(scope.singleRuntimeChoice)
        let project = try XCTUnwrap(form.store.sidebarProjects.first)
        var requestedRuntime: WorkspaceSessionRuntimeChoice?
        let tapPlus = try XCTUnwrap(selected.workspaceCreationAction(
            in: form.store, enabledRuntimes: form.request.enabled, onStartSession: { requestedRuntime = $0 }
        ))
        tapPlus()
        let runtime = try XCTUnwrap(requestedRuntime)
        await form.store.startNewSession(in: project, runtimeProvider: runtime.runtimeProvider)
        let draft = try XCTUnwrap(form.store.selectedSession)
        XCTAssertTrue(draft.isLocalDraft)
        XCTAssertEqual(draft.runtimeProvider, "deepseek")
    }

    func testWorkspaceRetryCannotPublishAfterSameHostResetWhileWaitingForConfiguration() async throws {
        let form = try await makeCreationForm()
        let retry = Task { await form.store.retryRuntimeAvailability("deepseek") }
        try await form.configuration.waitUntilRequested()
        let scope = form.store.appStore.activeHostScope
        form.store.resetConnectionForSettingsChange(clearData: true)
        XCTAssertEqual(scope, form.store.appStore.activeHostScope)
        form.configuration.reply(.success(config(for: .deepseek)))
        let recovered = await retry.value
        XCTAssertFalse(recovered)
        XCTAssertTrue(form.store.availableRuntimeProviders.isEmpty)
    }

    func testManualWorkspaceReloadReplacesConfirmedCodexForListAndDraft() async throws {
        let client = MockSessionStoreClient(projects: [], sessions: [], runtimeChannelAvailability: ["codex": true])
        let form = try await makeCreationForm(sessionClient: client)
        let project = try XCTUnwrap(form.store.sidebarProjects.first)
        let scope = form.store.appStore.activeHostScope
        func key(_ runtime: WorkspaceSessionRuntimeChoice) -> WorkspaceSessionPresentationKey {
            WorkspaceSessionPresentationKey(hostScope: scope, workspaceID: project.id,
                                            workspacePath: project.path, runtimeProvider: runtime.runtimeProvider)
        }
        let initial = await form.store.availableSessionRuntimeProviders(client: client)
        XCTAssertEqual(initial, ["codex"])
        let reload = Task { try await WorkspaceSessionPresentation.firstPage(for: key(.codex), in: form.store, restartFromFirst: true) }
        try await form.configuration.waitUntilRequested()
        XCTAssertTrue(client.requestedWorkspaceRuntimes.isEmpty)
        client.runtimeChannelAvailability = ["deepseek": true]
        form.configuration.reply(.success(config(for: .deepseek)))
        let oldPage = try await reload.value
        XCTAssertNil(oldPage)
        let providers = form.store.availableRuntimeProviders
        XCTAssertEqual(providers, ["deepseek"])
        let enabled = form.request.enabled
        let selected = WorkspaceRuntimeSelectionState(manualRuntime: .codex).resolvedBrowseScope(
            preferredRuntime: .codex, defaultShowAllRuntimes: false, availableRuntimeProviders: providers, enabledRuntimes: enabled
        )
        let runtime = try XCTUnwrap(selected.singleRuntimeChoice)
        let page = try await WorkspaceSessionPresentation.firstPage(for: key(runtime), in: form.store, restartFromFirst: false)
        XCTAssertNotNil(page)
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["deepseek"])
        XCTAssertNil(WorkspaceSessionRuntimeChoice.codex.workspaceCreationAction(in: form.store, enabledRuntimes: enabled) { _ in })
        var tapped: WorkspaceSessionRuntimeChoice?
        let plus = try XCTUnwrap(runtime.workspaceCreationAction(in: form.store, enabledRuntimes: enabled) { tapped = $0 })
        plus()
        let choice = try XCTUnwrap(tapped)
        await form.store.startNewSession(in: project, runtimeProvider: choice.runtimeProvider)
        XCTAssertEqual(form.store.selectedSession?.isLocalDraft, true)
        XCTAssertEqual(form.store.selectedSession?.runtimeProvider, "deepseek")
    }

    func testWorkspaceRestoresReloadOrCachedPageAfterUnderlyingCancellation() async throws {
        let form = try await makeCreationForm()
        let project = try XCTUnwrap(form.store.sidebarProjects.first)
        let key = WorkspaceSessionPresentationKey(hostScope: form.store.appStore.activeHostScope, workspaceID: project.id,
                                                  workspacePath: project.path, runtimeProvider: "codex")
        for hasPage in [false, true] {
            let load = Task {
                do {
                    _ = try await WorkspaceSessionPresentation.firstPage(for: key, in: form.store, restartFromFirst: true)
                    XCTFail("换代后的请求不能提交旧页")
                    return WorkspaceSessionLoadState.loaded
                } catch {
                    var cached = WorkspaceRuntimeSessionPageState()
                    if hasPage { cached.replace(with: SessionsPage(sessions: []), canonicalSessionIDsBeforeLoad: []) }
                    let state = WorkspaceSessionPresentation.stateAfterFailure(error, previous: nil, hasCachedContent: cached.hasLoadedFirstPage)
                    return WorkspaceSessionPresentation.loadState(state, page: cached)
                }
            }
            try await form.configuration.waitUntilRequested()
            form.configuration.reply(.failure(CancellationError()))
            let state = await load.value
            XCTAssertFalse(load.isCancelled)
            XCTAssertEqual(state, hasPage ? .loaded : .failed(nil))
        }
    }

    func testWorkspaceConfigurationTimeoutPreservesCachedPageButBlocksCodexDraftUntilRetry() async throws {
        let cached = makeSession(id: "cached", projectID: "creation", title: "Cached", status: "completed",
                                 source: "codex", runtimeProvider: "codex")
        let client = MockSessionStoreClient(projects: [], sessions: [cached], runtimeChannelAvailability: ["codex": true])
        let form = try await makeCreationForm(sessionClient: client)
        let project = try XCTUnwrap(form.store.sidebarProjects.first)
        let key = WorkspaceSessionPresentationKey(hostScope: form.store.appStore.activeHostScope, workspaceID: project.id,
                                                  workspacePath: project.path, runtimeProvider: "codex")
        let page = try await WorkspaceSessionPresentation.firstPage(for: key, in: form.store, restartFromFirst: false)
        XCTAssertEqual(page?.sessions.map(\.id), [cached.id])
        var tapped: WorkspaceSessionRuntimeChoice?
        func plus(_ runtime: WorkspaceSessionRuntimeChoice) -> (() -> Void)? {
            runtime.workspaceCreationAction(in: form.store, enabledRuntimes: form.request.enabled) { tapped = $0 }
        }
        let originalAction = try XCTUnwrap(plus(.codex))
        let reload = Task { try await WorkspaceSessionPresentation.firstPage(for: key, in: form.store, restartFromFirst: true) }
        try await form.configuration.waitUntilRequested()
        XCTAssertNil(plus(.codex))
        let timeout = URLError(.timedOut)
        form.configuration.reply(.failure(timeout))
        do {
            _ = try await reload.value
            XCTFail("配置超时后首屏应报告失败")
        } catch {
            XCTAssertEqual(workspaceSessionLoadFailureDisposition(error), .failed(UserFacingError(timeout).message))
        }
        _ = await form.store.availableSessionRuntimeProviders(client: client)
        XCTAssertEqual(form.store.availableRuntimeProviders, ["codex"])
        XCTAssertEqual(form.store.directoryScopedSessions(workspaceID: project.id, runtimeProvider: "codex").map(\.id), [cached.id])
        XCTAssertNil(plus(.codex))
        originalAction()
        XCTAssertNil(tapped)
        XCTAssertNil(form.store.selectedSessionID)

        client.runtimeChannelAvailability = ["deepseek": true]
        let retry = Task { try await WorkspaceSessionPresentation.firstPage(for: key, in: form.store, restartFromFirst: true) }
        try await form.configuration.waitUntilRequested()
        form.configuration.reply(.success(config(for: .deepseek)))
        let codexPage = try await retry.value
        XCTAssertNil(codexPage)
        XCTAssertNil(plus(.codex))
        try XCTUnwrap(plus(.deepseek))()
        let choice = try XCTUnwrap(tapped)
        await form.store.startNewSession(in: project, runtimeProvider: choice.runtimeProvider)
        XCTAssertEqual(form.store.selectedSession?.isLocalDraft, true)
        XCTAssertEqual(form.store.selectedSession?.runtimeProvider, "deepseek")
    }

    func testFirstManualMergedRefreshSwitchesFromCachedCodexToDeepSeek() async throws {
        let sessions = ["codex", "deepseek"].map {
            makeSession(id: $0, projectID: "creation", title: $0, status: "completed", source: $0, runtimeProvider: $0)
        }
        let client = MockSessionStoreClient(projects: [], sessions: sessions, runtimeChannelAvailability: ["codex": true])
        let form = try await makeCreationForm(sessionClient: client)
        let project = try XCTUnwrap(form.store.sidebarProjects.first)
        let key = WorkspaceMergedPresentationKey(hostScope: form.store.appStore.activeHostScope, workspaceID: project.id,
                                                 workspacePath: project.path, enabledRuntimes: [.codex, .deepseek])
        let coordinator = WorkspaceMergedSessionCoordinator()
        await coordinator.refresh(project: project, key: key, sessionStore: form.store)
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: form.store).visibleSessions.map(\.id), ["codex"])
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["codex"])

        form.configuration.immediateResponse = config(for: .deepseek)
        client.runtimeChannelAvailability = ["deepseek": true]
        await coordinator.refresh(project: project, key: key, sessionStore: form.store, restartFromFirst: true)
        XCTAssertEqual(form.configuration.readCount, 1)
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["codex", "deepseek"])
        XCTAssertEqual(coordinator.projection(for: key, sessionStore: form.store).visibleSessions.map(\.id), ["deepseek"])
        XCTAssertEqual(WorkspaceSessionRuntimeChoice.available(runtimeProviders: form.store.creationRuntimeProviders,
                                                              enabledRuntimes: Set(key.enabledRuntimes)), [.deepseek])
    }

    func testMergedRefreshAttemptsDeepSeekListAfterHealthTimeoutAndKeepsPageOnListFailure() async throws {
        func page(_ runtime: String, id: String) -> Result<SessionsPage, Error> {
            .success(SessionsPage(sessions: [makeSession(id: id, projectID: "creation", title: id, status: "completed",
                                                        source: runtime, runtimeProvider: runtime)]))
        }
        let client = MockSessionStoreClient(projects: [], sessions: [], runtimeChannelAvailability: ["codex": true, "deepseek": true])
        client.workspacePageResultsByRuntime = ["codex": page("codex", id: "c1"), "deepseek": page("deepseek", id: "d1")]
        let form = try await makeCreationForm(sessionClient: client)
        form.configuration.immediateResponse = config(for: .codex, .deepseek)
        let store = form.store
        let project = try XCTUnwrap(store.sidebarProjects.first)
        let key = WorkspaceMergedPresentationKey(hostScope: store.appStore.activeHostScope, workspaceID: project.id,
                                                 workspacePath: project.path, enabledRuntimes: [.codex, .deepseek])
        let coordinator = WorkspaceMergedSessionCoordinator()
        func refresh() async -> WorkspaceMergedProjection {
            await coordinator.refresh(project: project, key: key, sessionStore: store, restartFromFirst: true)
            return coordinator.projection(for: key, sessionStore: store)
        }
        let loaded = await refresh()
        XCTAssertEqual(Set(loaded.visibleSessions.map(\.id)), ["c1", "d1"])
        XCTAssertNil(loaded.partialNotice)

        client.runtimeChannelAvailableHandler = { provider in
            if provider == "deepseek" { throw URLError(.timedOut) }
            return provider == "codex"
        }
        client.workspacePageResultsByRuntime["deepseek"] = page("deepseek", id: "d2")
        let healthyList = await refresh()
        XCTAssertEqual(Set(healthyList.visibleSessions.map(\.id)), ["c1", "d2"])
        XCTAssertNil(healthyList.partialNotice)
        XCTAssertEqual(store.creationRuntimeProviders, ["codex"])

        client.workspacePageResultsByRuntime = ["codex": page("codex", id: "c2"), "deepseek": .failure(URLError(.timedOut))]
        let partial = await refresh()
        XCTAssertEqual(client.requestedWorkspaceRuntimes.filter { $0 == "deepseek" }.count, 3)
        XCTAssertEqual(Set(partial.visibleSessions.map(\.id)), ["c2", "d2"])
        XCTAssertEqual(partial.partialNotice?.unavailableRuntimes, [.deepseek])
        XCTAssertEqual(partial.strictCommittedCount, 1)
        XCTAssertEqual(coordinator.loadState(for: key), .loaded)

        form.configuration.immediateResponse = config(for: .codex)
        let disabled = await refresh()
        XCTAssertEqual(disabled.visibleSessions.map(\.id), ["c2"])
        XCTAssertNil(disabled.partialNotice)
        XCTAssertEqual(client.requestedWorkspaceRuntimes.filter { $0 == "deepseek" }.count, 3)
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
        let providers = Set(RuntimeFeatureSupport.runtimeProviders)
        let confirmed = try await store.refreshCreationRuntimeAvailability(enabledProviders: providers)
        XCTAssertTrue(confirmed.isEmpty)
        XCTAssertTrue(store.availableRuntimeProviders.isEmpty)

        client.runtimeChannelErrors = ["deepseek"]
        do {
            _ = try await store.refreshCreationRuntimeAvailability(enabledProviders: providers)
            XCTFail("探测失败不能当作所有通道已确认关闭")
        } catch {
            XCTAssertTrue(store.availableRuntimeProviders.isEmpty)
        }
    }

    func testFailedLocalChannelOffersRetryEvenWhenAnExcludedChannelIsAvailable() async throws {
        let client = MockSessionStoreClient(projects: [], sessions: [], runtimeChannelAvailability: ["deepseek": true])
        client.runtimeChannelErrors = ["codex"]
        let form = try await makeCreationForm(enabledRawValue: .constant("codex,agy"), sessionClient: client)
        let first = try await form.beginRefresh()
        form.configuration.reply(.success(config(for: .deepseek)))
        await first.value
        guard case .failed = form.options else {
            return XCTFail("本机开启的 Codex 探测失败，表单应保留重试")
        }
        XCTAssertTrue(form.options.choices.isEmpty)
        XCTAssertNil(form.options.selection(lastRuntimeID: "codex", preferred: .codex))
        XCTAssertNil(form.createAction)
        let available = form.store.availableRuntimeProviders
        XCTAssertEqual(available, ["deepseek"])
        XCTAssertTrue(WorkspaceSessionRuntimeChoice.available(runtimeProviders: available, enabledRuntimes: form.request.enabled).isEmpty)
        XCTAssertNil(WorkspaceSessionRuntimeChoice.codex.workspaceCreationAction(
            in: form.store, enabledRuntimes: form.request.enabled
        ) { _ in XCTFail("浏览占位不能创建 Codex 会话") })
        XCTAssertEqual(form.harness.startHostEventsCallCount, 1)

        client.runtimeChannelErrors = []
        client.runtimeChannelAvailability = [:]
        form.runtimeForm.retry()
        let retry = try await form.beginRefresh()
        form.configuration.reply(.success(config()))
        await retry.value
        XCTAssertEqual(form.options, .unavailable(L10n.text("ui.runtime_unavailable_hint")))
        XCTAssertTrue(form.store.availableRuntimeProviders.isEmpty)
    }

    func testWorkspaceFirstPageWaitsForConfirmationAndReprobesBeforeRetryingList() async throws {
        let client = MockSessionStoreClient(projects: [], sessions: [], runtimeChannelAvailability: [:])
        let form = try await makeCreationForm(sessionClient: client)
        let project = try XCTUnwrap(form.store.sidebarProjects.first)
        let key = WorkspaceSessionPresentationKey(hostScope: form.store.appStore.activeHostScope,
                                                  workspaceID: project.id, workspacePath: project.path, runtimeProvider: "claude")
        let firstPage = Task { try await WorkspaceSessionPresentation.firstPage(for: key, in: form.store, restartFromFirst: false) }
        try await form.configuration.waitUntilRequested()
        XCTAssertEqual(WorkspaceSessionPresentation.loadState(nil, page: nil), .loading)
        XCTAssertTrue(client.requestedWorkspaceRuntimes.isEmpty)
        let failure = URLError(.timedOut)
        form.configuration.reply(.failure(failure))
        do {
            _ = try await firstPage.value
            XCTFail("通道探测失败时应交给列表错误与重试入口")
        } catch {
            XCTAssertEqual(workspaceSessionLoadFailureDisposition(error), .failed(UserFacingError(failure).message))
        }
        XCTAssertNil(form.store.workspaceRuntimeNotice(for: .claude))
        XCTAssertTrue(client.requestedWorkspaceRuntimes.isEmpty)

        let cancelledRetry = Task {
            do {
                _ = try await WorkspaceSessionPresentation.firstPage(for: key, in: form.store, restartFromFirst: true)
                XCTFail("已取消的重试不能提交首屏")
            } catch {
                XCTAssertEqual(workspaceSessionLoadFailureDisposition(error), .cancelled)
            }
        }
        try await form.configuration.waitUntilRequested()
        cancelledRetry.cancel()
        form.configuration.reply(.failure(failure))
        await cancelledRetry.value
        XCTAssertTrue(client.requestedWorkspaceRuntimes.isEmpty)

        let unavailable = Task { try await WorkspaceSessionPresentation.firstPage(for: key, in: form.store, restartFromFirst: true) }
        try await form.configuration.waitUntilRequested()
        form.configuration.reply(.success(config()))
        let missingPage = try await unavailable.value
        XCTAssertNil(missingPage)
        XCTAssertTrue(client.requestedWorkspaceRuntimes.isEmpty)

        client.runtimeChannelAvailability = ["claude": true]
        let retry = Task { try await WorkspaceSessionPresentation.firstPage(for: key, in: form.store, restartFromFirst: true) }
        try await form.configuration.waitUntilRequested()
        XCTAssertTrue(client.requestedWorkspaceRuntimes.isEmpty)
        form.configuration.reply(.success(config(for: .claude)))
        let result = try await retry.value
        let page = try XCTUnwrap(result)
        XCTAssertTrue(page.sessions.isEmpty)
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["claude"])
        var cached = WorkspaceRuntimeSessionPageState()
        cached.replace(with: page, canonicalSessionIDsBeforeLoad: [])
        XCTAssertEqual(WorkspaceSessionPresentation.loadState(nil, page: cached), .loaded)
    }

    func testPartialCreationProbeExcludesUnconfirmedCachedRuntime() async throws {
        let form = try await makeCreationForm(cachedChoice: .deepseek, nativeHealth: .failure(URLError(.timedOut)))
        let probe = try await form.beginRefresh()
        form.configuration.reply(.success(config(for: .codex, .deepseek)))
        await probe.value
        XCTAssertEqual(form.store.availableRuntimeProviders, ["codex", "deepseek"])
        XCTAssertEqual(form.options, .available([.codex]))
        let create = try XCTUnwrap(form.createAction)
        await create()
        XCTAssertEqual(form.store.selectedSession?.runtimeProvider, "codex", "DeepSeek 健康探测失败，不能沿用上次的选择")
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

    private func makeCreationForm(
        enabledRawValue: Binding<String> = .constant(WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue),
        cachedChoice: WorkspaceSessionRuntimeChoice = .codex,
        nativeHealth: Result<Bool, Error> = .success(true),
        sessionClient: MockSessionStoreClient? = nil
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
        let client: any SessionStoreAPIClient = sessionClient ?? CodexAppServerRuntimeRoutingSessionAPIClient(bundle: bundle)
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                                 clientFactory: { client })
        store.recentWorkspaces = cached.projects.map { AgentWorkspace(project: $0) }
        store.availableRuntimeProviders = [cachedChoice.runtimeProvider]

        return CreationForm(store: store, client: client, configuration: configuration, harness: harness,
                            selectedRuntimeID: cachedChoice.rawValue, enabledRawValue: enabledRawValue)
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
    private(set) var readCount = 0
    var immediateResponse: CodexAppServerConfigResponse?
    private var pending: CheckedContinuation<CodexAppServerConfigResponse, Error>?
    private var requested = XCTestExpectation(description: "收到全量配置请求")

    func read() async throws -> CodexAppServerConfigResponse {
        readCount += 1
        if let immediateResponse { return immediateResponse }
        return try await withCheckedThrowingContinuation {
            pending = $0
            requested.fulfill()
        }
    }

    func waitUntilRequested(file: StaticString = #filePath, line: UInt = #line) async throws {
        _ = await XCTWaiter.fulfillment(of: [requested], timeout: 10)
        _ = try XCTUnwrap(pending, file: file, line: line)
    }

    func reply(_ result: Result<CodexAppServerConfigResponse, Error>) {
        requested = XCTestExpectation(description: "收到全量配置请求")
        pending?.resume(with: result)
        pending = nil
    }
}

@MainActor
private struct CreationForm {
    let store: SessionStore
    let client: any SessionStoreAPIClient
    let configuration: PendingConfiguration
    let harness: FakeHarnessSessionClient
    let selectedRuntimeID: String
    @Binding var enabledRawValue: String
    let runtimeForm = NewSessionRuntimeForm()

    var request: NewSessionRuntimeForm.Request {
        runtimeForm.request(scope: store.appStore.activeHostScope, retiredThrough: store.runtimeCapabilityProbeHistory.retiredThrough,
                            enabledRawValue: enabledRawValue)
    }

    var options: NewSessionRuntimeForm.Options {
        runtimeForm.options(for: request, in: store)
    }

    var createAction: (() async -> Void)? {
        options.createAction(in: store, project: store.sidebarProjects.first, selectedRuntimeID: selectedRuntimeID)
    }

    func beginRefresh() async throws -> Task<Void, Never> {
        let task = Task { await runtimeForm.refresh(request, in: store) }
        try await configuration.waitUntilRequested()
        return task
    }
}
