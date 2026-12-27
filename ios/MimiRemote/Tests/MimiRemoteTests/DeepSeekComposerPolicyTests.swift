import XCTest
@testable import MimiRemote

@MainActor
final class DeepSeekComposerPolicyTests: XCTestCase {
    func testQueuedTurnWaitMessageUsesSessionRuntimeName() throws {
        let store = makeStore(client: MockSessionStoreClient(projects: [], sessions: []))
        let cases: [(provider: String?, source: String, name: String)] = [
            ("deepseek", "codex", "DeepSeek"),
            (nil, "claude", L10n.text("ui.runtime_optional")),
            (nil, "codex", L10n.text("ui.runtime_default"))
        ]
        for (provider, source, name) in cases {
            let session = makeSession(
                id: provider ?? source, projectID: "queue", title: "Queue", status: "idle",
                source: source, runtimeProvider: provider
            )
            let item = QueuedTurnEntry(
                sessionID: session.id, payload: .init(prompt: "test"),
                clientMessageID: "queued-\(session.id)", intent: .standard, dispatchState: .dispatching
            )
            store.setQueuedTurns([item], sessionID: session.id)

            store.performQueuedTurnSend(item, session: session, socket: MockWebSocketClient())

            let message = try XCTUnwrap(store.statusMessage)
            XCTAssertTrue(message.contains(name), message)
            XCTAssertEqual(message, L10n.format("ui.the_queued_message_has_been_sent_waiting_for", name))
        }
    }

    func testHarnessFullAccessKeepsInteractiveApprovalAndProvider() {
        let options = CodexAppServerTurnOptions(
            runtimeProvider: "deepseek", model: "shared-model", modelProvider: "provider-b",
            serviceTier: "priority", approvalPolicy: .never
        ).sanitizedForRuntimePolicy()
        XCTAssertEqual(options.approvalPolicy, .onRequest)
        XCTAssertNil(options.serviceTier)
        XCTAssertEqual(options.modelProvider, "provider-b")
        XCTAssertEqual(options.sanitizedForStandardComposer().modelProvider, "provider-b")
        XCTAssertNil(CodexAppServerTurnOptions(modelProvider: "openai")
            .turnParams(projectPath: "/tmp/project")["modelProvider"] ?? nil)
    }

    func testRestrictedPermissionsAreRejectedWithoutEscalation() {
        for mode in [CodexAppServerSandboxMode.readOnly, .workspaceWrite] {
            let options = CodexAppServerTurnOptions(runtimeProvider: "deepseek", sandboxMode: mode)
                .sanitizedForRuntimePolicy()
            XCTAssertEqual(options.sandboxMode, mode)
            XCTAssertTrue(RuntimeFeatureSupport.requiresDeepSeekFullAccess(options))
            XCTAssertEqual(
                RuntimeFeatureSupport.submissionError(for: .init(prompt: "test", options: options)),
                L10n.text("ui.deepseek_requires_full_access")
            )
        }
        XCTAssertEqual(RuntimeFeatureSupport.permissionModes(for: "deepseek"), [.fullAccess])
        XCTAssertFalse(RuntimeFeatureSupport.supportsAttachments(for: "deepseek"))
        XCTAssertFalse(RuntimeFeatureSupport.supportsSkills(for: "deepseek"))
        XCTAssertFalse(RuntimeFeatureSupport.supportsArchive(for: "deepseek"))
    }

    func testHarnessRejectsNonTextAndAcceptsExistingThreadPermissions() {
        let options = CodexAppServerTurnOptions(runtimeProvider: "deepseek", model: "harness-model")
        let payload = CodexAppServerTurnPayload(input: [.image(url: "https://example.invalid/image")], options: options)
        XCTAssertNotNil(RuntimeFeatureSupport.submissionError(for: payload))
        var inherited = options
        inherited.preservesThreadPermissionSettings = true
        inherited.sandboxMode = .readOnly
        XCTAssertFalse(RuntimeFeatureSupport.requiresDeepSeekFullAccess(inherited))
        XCTAssertNil(RuntimeFeatureSupport.submissionError(for: .init(prompt: "test", options: inherited)))
    }

    func testUnavailableHarnessCatalogDoesNotUseCodexModels() async {
        let store = makeStore(client: MockSessionStoreClient(projects: [], sessions: []))
        store.appServerModelOptions = CodexAppServerModelOption.builtInFallback
        let resolved = await store.payloadResolvingRequiredModel(.init(
            prompt: "test", options: .init(runtimeProvider: "deepseek")
        ))
        XCTAssertNil(resolved.options.model)
        XCTAssertNotNil(RuntimeFeatureSupport.submissionError(for: resolved))
    }

    func testModelResolutionPreservesProviderAndClampsEffortToCatalog() async {
        let store = makeStore(client: MockSessionStoreClient(projects: [], sessions: []))
        store.appServerModelOptions = ["provider-a", "provider-b"].map {
            CodexAppServerModelOption(id: "shared-model", provider: $0, runtimeProvider: "deepseek",
                                     supportedReasoningEfforts: ["low"], defaultReasoningEffort: "low")
        }
        let resolved = await store.payloadResolvingRequiredModel(.init(
            prompt: "test", options: .init(runtimeProvider: "deepseek", model: "shared-model",
                                          modelProvider: "provider-b", reasoningEffort: .high)
        ))
        XCTAssertEqual(resolved.options.modelProvider, "provider-b")
        XCTAssertEqual(resolved.options.reasoningEffort, .low)
    }

    func testExistingSessionUsesNextModelAndOnlySendsExplicitModelOverride() async throws {
        let project = makeProject(id: "harness-model-project")
        let directory = try JSONDecoder().decode(HarnessJSONValue.self, from: Data("""
        {"items": [{"sessionId": "harness-session", "projections": {"values": {"modelSelection": {
            "lastUsed": {"provider": "old", "model": "previous-model"},
            "next": {"provider": "fixture", "model": "shared-model", "reasoningEffort": "off"}
        }}}}]}
        """.utf8))
        let page = try HarnessSessionDirectoryDecoding.sessionsPage(from: directory, runtimeProvider: "deepseek", workspace: nil)
        let official = CodexAppServerModelOption(id: "shared-model", provider: "deepseek-official",
                                                 runtimeProvider: "deepseek", isDefault: true)
        let fixture = CodexAppServerModelOption(id: "shared-model", provider: "fixture", runtimeProvider: "deepseek")
        let catalog = [official, fixture]
        let client = MockSessionStoreClient(projects: [project], sessions: [], modelOptions: catalog)
        let store = makeStore(client: client)
        let session = store.session(try XCTUnwrap(page.sessions.first), in: AgentWorkspace(project: project))
        store.sessions = [session]
        var sparse = session
        sparse.harnessModelSelection = nil
        XCTAssertEqual(store.sessionPreparedForStorage(sparse).harnessModelSelection, session.harnessModelSelection)
        sparse.harnessModelSelection = HarnessModelSelection(provider: "new", model: "new-model", reasoningEffort: nil)
        XCTAssertEqual(store.sessionPreparedForStorage(sparse).harnessModelSelection?.provider, "new")
        let context = TurnSubmissionContext(hostScope: store.appStore.activeHostScope,
                                            selectionLease: store.currentSelectionLease(),
                                            projectID: project.id, session: session)

        var options = CodexAppServerTurnOptions.default
        DefaultModelPreferences.applyDefault(for: "deepseek", allOptions: catalog, session: session, to: &options)
        XCTAssertEqual(options.model, "shared-model")
        XCTAssertEqual(options.modelProvider, "fixture")
        XCTAssertEqual(options.reasoningEffort, .off)
        let gridSelection = ModelReasoningGridSelection(modelID: "shared-model", effort: .off, provider: options.modelProvider)
        XCTAssertEqual(catalog.first(where: gridSelection.matches)?.provider, "fixture")

        // 恢复输入框状态后，保留继承语义；线上/落盘仍只写原有的发送选项。
        var submitted = CodexAppServerTurnOptions.default
        ComposerModelSelectionSnapshot(options: options).apply(to: &submitted)
        XCTAssertTrue(submitted.prepareHarnessComposerModelForSubmit())
        let payload = await store.payloadResolvingRequiredModel(.init(prompt: "first", options: submitted), submissionContext: context)
        XCTAssertNil(RuntimeFeatureSupport.submissionError(for: payload, session: session))
        XCTAssertNil(payload.options.harnessModelSelection)
        XCTAssertNil(payload.options.reasoningEffort)
        XCTAssertEqual(client.modelOptionsCallCount, 0)
        let queue = QueuedTurnEntry(sessionID: session.id, payload: payload, clientMessageID: "fixture", intent: .standard)
        let queueData = try JSONEncoder().encode(queue)
        let queueJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: queueData) as? [String: Any])
        let encodedPayload = try XCTUnwrap(queueJSON["payload"] as? [String: Any])
        let encodedOptions = try XCTUnwrap(encodedPayload["options"] as? [String: Any])
        XCTAssertEqual(encodedOptions["model_selection_policy"] as? String, "catalogOnly")
        XCTAssertNil(encodedOptions["model"])
        XCTAssertNil(encodedOptions["model_provider"])
        let restoredQueue = try JSONDecoder().decode(QueuedTurnEntry.self, from: queueData)
        XCTAssertNil(restoredQueue.payload.options.model)
        XCTAssertNil(restoredQueue.payload.options.modelProvider)
        XCTAssertNil(restoredQueue.payload.options.harnessComposerModelSource)

        // 高级设置仅改 provider，或点选同名目录模型，都代表用户要换路由。
        var advanced = options
        advanced.modelProvider = "custom"
        AdvancedTurnOptionsSheet.applyModelEdit(to: &advanced, openingSelection: options.harnessModelSelection)
        advanced.modelSelectionPolicy = .allowUnlisted
        XCTAssertFalse(advanced.prepareHarnessComposerModelForSubmit())
        let custom = await store.payloadResolvingRequiredModel(.init(prompt: "second", options: advanced), submissionContext: context)
        XCTAssertEqual(custom.options.modelProvider, "custom")

        ModelReasoningGridCatalog.applySelection(option: official, effort: nil, preservesServerDefault: false,
                                                 fallbackRuntimeProvider: "deepseek", to: &options)
        XCTAssertFalse(options.prepareHarnessComposerModelForSubmit())
        let overridden = await store.payloadResolvingRequiredModel(.init(prompt: "third", options: options), submissionContext: context)
        XCTAssertEqual(overridden.options.model, "shared-model")
        XCTAssertEqual(overridden.options.modelProvider, "deepseek-official")
    }

    func testMissingModelProjectionOnlyInheritsForExistingSession() async {
        let project = makeProject(id: "missing-model")
        let session = makeSession(id: "harness-session", projectID: project.id, title: "History",
                                  status: "history", source: "deepseek", runtimeProvider: "deepseek")
        let catalog = [CodexAppServerModelOption(id: "official", provider: "deepseek-official",
                                                runtimeProvider: "deepseek", isDefault: true)]
        let store = makeStore(client: MockSessionStoreClient(projects: [project], sessions: [session], modelOptions: catalog))
        store.sessions = [session]
        store.selectedSessionID = session.id
        var options = CodexAppServerTurnOptions.default
        DefaultModelPreferences.applyDefault(for: "deepseek", allOptions: catalog, session: session, to: &options)
        XCTAssertNil(options.harnessModelSelection)
        XCTAssertTrue(options.prepareHarnessComposerModelForSubmit())
        let payload = CodexAppServerTurnPayload(prompt: "test", options: options)
        let existing = await store.payloadResolvingRequiredModel(payload)
        XCTAssertNil(existing.options.model)
        XCTAssertNil(RuntimeFeatureSupport.submissionError(for: existing, session: session))
        XCTAssertNotNil(RuntimeFeatureSupport.submissionError(for: existing))

        let unbound = TurnSubmissionContext(hostScope: store.appStore.activeHostScope,
                                            selectionLease: store.currentSelectionLease(),
                                            projectID: project.id, session: nil)
        let newSession = await store.payloadResolvingRequiredModel(payload, submissionContext: unbound)
        XCTAssertEqual(newSession.options.model, "official")
        XCTAssertEqual(newSession.options.modelProvider, "deepseek-official")
    }

    func testRemovedExplicitHarnessRouteDoesNotFallBackToAnotherProvider() async {
        let project = makeProject(id: "removed-model")
        let session = makeSession(id: "harness-session", projectID: project.id, title: "History",
                                  status: "history", source: "deepseek", runtimeProvider: "deepseek")
        let official = CodexAppServerModelOption(id: "shared-model", provider: "deepseek-official",
                                                 runtimeProvider: "deepseek", isDefault: true)
        let options = CodexAppServerTurnOptions(runtimeProvider: "deepseek", model: "shared-model", modelProvider: "removed")
        for catalog in [[official], []] {
            let client = MockSessionStoreClient(projects: [project], sessions: [session], modelOptions: catalog)
            let store = makeStore(client: client)
            store.sessions = [session]
            store.selectedSessionID = session.id
            let payload = CodexAppServerTurnPayload(prompt: "do not switch routes", options: options)
            let resolved = await store.payloadResolvingRequiredModel(payload)
            XCTAssertNil(resolved.options.model)
            XCTAssertEqual(resolved.options.modelProvider, "removed")
            let sent = await store.sendTurn(payload)
            XCTAssertFalse(sent)
            XCTAssertEqual(store.errorMessage, L10n.text("ui.deepseek_models_unavailable"))
            XCTAssertTrue(client.createPayloads.isEmpty)
        }
    }

    func testMissingPinnedProviderCannotSwitchToSameNamedDefaultOnFirstTurn() async throws {
        let suite = "MissingProvider.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let other = CodexAppServerModelOption(id: "shared", provider: "a", runtimeProvider: "deepseek", isDefault: true)
        let pin = CodexAppServerModelOption(id: "shared", provider: "b", runtimeProvider: "deepseek")
        defaults.set(pin.id, forKey: DefaultModelPreferences.deepSeekModelOptionIDKey)
        for initial in [[], [other], [other, pin]] {
            var draft = CodexAppServerTurnOptions.default
            DefaultModelPreferences.applyDefault(for: "deepseek", allOptions: initial, defaults: defaults, to: &draft)
            let store = makeStore(client: MockSessionStoreClient(projects: [], sessions: [], modelOptions: [other]))
            let resolved = await store.payloadResolvingRequiredModel(.init(prompt: "first", options: draft))
            XCTAssertNil(resolved.options.model)
            XCTAssertNotEqual(resolved.options.modelProvider, other.provider)
            XCTAssertEqual(RuntimeFeatureSupport.submissionError(for: resolved), L10n.text("ui.deepseek_models_unavailable"))
            XCTAssertEqual(defaults.string(forKey: DefaultModelPreferences.deepSeekModelOptionIDKey), pin.id)
        }
    }

    func testAvailabilityUsesChannelEvenWhenCatalogIsEmpty() async {
        // 该替身的 channel 字典是**整体替换**默认值，不是合并；要断言 codex 仍可用必须显式列出。
        let store = makeStore(client: MockSessionStoreClient(
            projects: [], sessions: [], runtimeChannelAvailability: ["codex": true, "deepseek": true]
        ))
        await store.refreshAppServerModelOptions()
        XCTAssertEqual(store.availableRuntimeProviders, ["codex", "deepseek"])
        XCTAssertTrue(store.isRuntimeAvailable("deepseek"))
        XCTAssertFalse(store.isClaudeRuntimeChannelAvailable)
    }

    func testUnavailableHarnessCanRecoverOnRuntimeTapWithoutRestartingStore() async {
        let client = MockSessionStoreClient(
            projects: [], sessions: [], runtimeChannelAvailability: ["codex": true, "deepseek": false]
        )
        let store = makeStore(client: client)
        await store.refreshAppServerModelOptions()
        XCTAssertFalse(store.isRuntimeAvailable("deepseek"))
        let stillUnavailable = await store.retryRuntimeAvailability("deepseek")
        XCTAssertFalse(stillUnavailable, "Mac 端未启用或 Harness 仍离线时不能误选")

        client.runtimeChannelAvailability["deepseek"] = true
        let recovered = await store.retryRuntimeAvailability("deepseek")

        XCTAssertTrue(recovered)
        XCTAssertTrue(store.isRuntimeAvailable("deepseek"))
        XCTAssertTrue(store.isRuntimeAvailable("codex"), "重探 DeepSeek 不应撤销其他通道")
    }

    func testCreateSendsHarnessModelAndInteractiveApproval() async throws {
        let project = makeProject(id: "project-harness-create")
        let created = makeSession(id: "session-harness-create", projectID: project.id,
                                  title: "Harness", status: "running", source: "deepseek", runtimeProvider: "deepseek")
        let client = MockSessionStoreClient(
            projects: [project], sessions: [], createSessionResponse: try makeCreateSessionResponse(session: created),
            modelOptions: [.init(id: "harness-model", provider: "provider-a", runtimeProvider: "deepseek", isDefault: true)]
        )
        let store = makeStore(client: client)
        await store.refreshAll(autoAttach: false)
        store.selectedProjectID = project.id
        let accepted = await store.sendTurn(.init(prompt: "test", options: .init(runtimeProvider: "deepseek")))
        XCTAssertTrue(accepted)
        let options = try XCTUnwrap(client.createPayloads.first).turnOptions
        XCTAssertEqual(options.runtimeProvider, "deepseek")
        XCTAssertEqual(options.model, "harness-model")
        XCTAssertEqual(options.modelProvider, "provider-a")
        XCTAssertEqual(options.approvalPolicy, .onRequest)
        XCTAssertNil(options.reasoningEffort)
    }

    func testStoreRejectsRestrictedHarnessSendBeforeCreatingRemoteSession() async {
        let project = makeProject(id: "project-harness-restricted")
        let client = MockSessionStoreClient(projects: [project], sessions: [], modelOptions: [
            .init(id: "harness-model", runtimeProvider: "deepseek", isDefault: true)
        ])
        let store = makeStore(client: client)
        await store.refreshAll(autoAttach: false)
        store.selectedProjectID = project.id
        let accepted = await store.sendTurn(.init(
            prompt: "test", options: .init(runtimeProvider: "deepseek", sandboxMode: .readOnly)
        ))
        XCTAssertFalse(accepted)
        XCTAssertTrue(client.createPayloads.isEmpty)
        XCTAssertNotNil(store.errorMessage)
    }

    private func makeStore(client: MockSessionStoreClient) -> SessionStore {
        SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
                     logStore: LogStore(), clientFactory: { client })
    }
}
