import XCTest
@testable import MimiRemote

@MainActor
final class DeepSeekComposerPolicyTests: XCTestCase {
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
            XCTAssertNotNil(RuntimeFeatureSupport.submissionError(for: .init(prompt: "test", options: options)))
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

    func testFirstSendInExistingHarnessSessionInheritsNextModelUntilUserSelectsAnother() async throws {
        let project = makeProject(id: "harness-model-project")
        let directory = try JSONDecoder().decode(HarnessJSONValue.self, from: Data("""
        {"items": [{"sessionId": "harness-session", "projections": {"values": {"modelSelection": {
            "lastUsed": {"provider": "old", "model": "previous-model"},
            "next": {"provider": "fixture", "model": "fixture-model", "reasoningEffort": "off"}
        }}}}]}
        """.utf8))
        let page = try HarnessSessionDirectoryDecoding.sessionsPage(
            from: directory, runtimeProvider: "deepseek", workspace: nil
        )
        let listedSession = try XCTUnwrap(page.sessions.first)
        let official = CodexAppServerModelOption(id: "official-model", provider: "deepseek-official",
                                                 runtimeProvider: "deepseek", isDefault: true)
        let client = MockSessionStoreClient(projects: [project], sessions: [], modelOptions: [official])
        let store = makeStore(client: client)
        let session = store.session(listedSession, in: AgentWorkspace(project: project))
        let target = TurnSubmissionContext(
            hostScope: store.appStore.activeHostScope, selectionLease: store.currentSelectionLease(),
            projectID: project.id, session: session
        )
        var options = CodexAppServerTurnOptions.default
        DefaultModelPreferences.applyDefault(for: "deepseek", allOptions: [official], session: session, to: &options)
        XCTAssertEqual(options.model, "fixture-model")
        XCTAssertEqual(options.modelProvider, "fixture")
        XCTAssertEqual(options.reasoningEffort, .off)

        let inherited = await store.payloadResolvingRequiredModel(
            .init(prompt: "first", options: options.sanitizedForStandardComposer()), submissionContext: target
        )
        XCTAssertNil(RuntimeFeatureSupport.submissionError(for: inherited))
        XCTAssertNil(inherited.options.model)
        XCTAssertNil(inherited.options.modelProvider)
        XCTAssertNil(inherited.options.reasoningEffort)
        XCTAssertEqual(client.modelOptionsCallCount, 0)

        ModelReasoningGridCatalog.applySelection(option: official, effort: nil, preservesServerDefault: false,
                                                 fallbackRuntimeProvider: "deepseek", to: &options)
        let overridden = await store.payloadResolvingRequiredModel(
            .init(prompt: "second", options: options), submissionContext: target
        )
        XCTAssertEqual(overridden.options.model, official.model)
        XCTAssertEqual(overridden.options.modelProvider, official.provider)
    }

    func testDraftHandoffSendsOnlyPromptUnlessUserExplicitlySelectedTheModel() async throws {
        let project = makeProject(id: "handoff")
        let local = makeSession(id: "local:draft", projectID: project.id, title: "Draft",
                                status: "draft", source: "local", runtimeProvider: "deepseek")
        var remote = makeSession(id: "remote", projectID: project.id, title: "Remote",
                                 status: "idle", source: "deepseek", runtimeProvider: "deepseek")
        remote.harnessModelSelection = try XCTUnwrap(HarnessModelSelection(.object([
            "provider": .string("fixture"), "model": .string("fixture-model")
        ])))
        let official = CodexAppServerModelOption(id: "official-model", provider: "deepseek-official",
                                                 runtimeProvider: "deepseek", isDefault: true)
        let store = makeStore(client: MockSessionStoreClient(projects: [project], sessions: [remote],
                                                              modelOptions: [official]))
        let target = TurnSubmissionContext(
            hostScope: store.appStore.activeHostScope, selectionLease: store.currentSelectionLease(),
            projectID: project.id, session: remote
        )
        for explicitlySelected in [false, true] {
            var options = CodexAppServerTurnOptions.default
            DefaultModelPreferences.applyDefault(for: "deepseek", allOptions: [official], session: local, to: &options)
            XCTAssertEqual(options.model, official.model)
            if explicitlySelected {
                // 即使手动点的恰好是同一个默认模型，也应保留这次选择。
                ModelReasoningGridCatalog.applySelection(option: official, effort: nil, preservesServerDefault: false,
                                                         fallbackRuntimeProvider: "deepseek", to: &options)
            }
            let localScope = ComposerDraftScopeKey.session(local.id)
            let remoteScope = ComposerDraftScopeKey.session(remote.id)
            store.saveComposerModelSelection(.init(options: options.sanitizedForStandardComposer()), for: localScope)
            store.composerModelSelectionCache.migrateToRemoteSession(from: localScope, to: remoteScope,
                                                                     projection: remote.harnessModelSelection)
            XCTAssertNil(store.composerModelSelection(for: localScope))
            let restored = try XCTUnwrap(store.composerModelSelection(for: remoteScope))
            restored.apply(to: &options)
            XCTAssertEqual(options.model, explicitlySelected ? official.model : "fixture-model")

            let payload = await store.payloadResolvingRequiredModel(.init(prompt: "next", options: options),
                                                                    submissionContext: target)
            let requests = try await sendThroughHarness(payload, sessionID: remote.id)
            XCTAssertEqual(requests.map(\.method), explicitlySelected
                ? ["session/selectModel", "session/prompt"] : ["session/prompt"])
            XCTAssertEqual(requests.last?.args?["request"]?["sessionId"]?.stringValue, remote.id)
            if explicitlySelected {
                XCTAssertEqual(requests.first?.args?["request"]?["provider"]?.stringValue, official.provider)
                XCTAssertEqual(requests.first?.args?["request"]?["model"]?.stringValue, official.model)
            }
        }
    }

    func testDraftHandoffInheritsConfirmedCreateSelectionBeforeDirectoryRefresh() async throws {
        let project = makeProject(id: "create-handoff")
        let local = makeSession(id: "local:draft", projectID: project.id, title: "Draft",
                                status: "draft", source: "local", runtimeProvider: "deepseek")
        let model = CodexAppServerModelOption(
            id: "fixture-model", provider: "fixture", runtimeProvider: "deepseek",
            isDefault: true, supportedReasoningEfforts: ["high"], defaultReasoningEffort: "high"
        )
        var options = CodexAppServerTurnOptions.default
        DefaultModelPreferences.applyDefault(for: "deepseek", allOptions: [model], session: local, to: &options)
        let native = FakeHarnessSessionClient()
        let api = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: AppServerRuntimeBundle(
            endpoint: "http://127.0.0.1:8787", token: "fixture", harnessFactory: { _, _ in native }
        ))
        // Harness 创建响应只返回会话身份。使用生产创建入口，避免在夹具中预填模型投影。
        let response = try await api.createSession(.init(
            projectID: project.id, projectPath: project.path, prompt: "first", turnOptions: options, resumeID: ""
        ))
        let remote = response.session
        XCTAssertEqual(native.selectedModels, [
            .init(sessionID: remote.id, provider: "fixture", model: "fixture-model", effort: "high")
        ])

        let store = makeStore(client: MockSessionStoreClient(projects: [project], sessions: []))
        let remoteScope = ComposerDraftScopeKey.session(remote.id)
        store.saveComposerModelSelection(.init(options: options), for: .session(local.id))
        store.composerModelSelectionCache.migrateToRemoteSession(from: .session(local.id), to: remoteScope,
                                                                 projection: remote.harnessModelSelection)
        let restored = try XCTUnwrap(store.composerModelSelection(for: remoteScope))
        var composer = ComposerState()
        composer.restoreModelSelectionSnapshot(restored)
        XCTAssertEqual(composer.turnOptions.modelSelectionPolicy, .inheritHarnessSession)
        XCTAssertEqual(composer.turnOptions.model, "fixture-model")
        XCTAssertEqual(composer.turnOptions.modelProvider, "fixture")
        XCTAssertEqual(composer.turnOptions.reasoningEffort, .high)

        let target = TurnSubmissionContext(
            hostScope: store.appStore.activeHostScope, selectionLease: store.currentSelectionLease(),
            projectID: project.id, session: remote
        )
        let payload = await store.payloadResolvingRequiredModel(.init(prompt: "next", options: composer.turnOptions),
                                                                submissionContext: target)
        let requests = try await sendThroughHarness(payload, sessionID: remote.id)
        XCTAssertEqual(requests.map(\.method), ["session/prompt"])
    }

    func testInheritedPickerRequiresMatchingProviderAndModelBeforeOfferingEfforts() throws {
        let official = CodexAppServerModelOption(id: "official-model", provider: "deepseek-official",
                                                 runtimeProvider: "deepseek", isDefault: true,
                                                 supportedReasoningEfforts: ["high"])
        let fixture = CodexAppServerModelOption(id: "fixture-model", provider: "fixture",
                                                runtimeProvider: "deepseek", supportedReasoningEfforts: ["off"])
        let otherProvider = CodexAppServerModelOption(id: fixture.model, provider: official.provider,
                                                      runtimeProvider: "deepseek", supportedReasoningEfforts: ["high"])
        var options = CodexAppServerTurnOptions.default
        options.inheritHarnessSessionModel(try XCTUnwrap(HarnessModelSelection(.object([
            "model": .string(fixture.model), "provider": .string("fixture"), "reasoningEffort": .string("off")
        ]))))
        for catalog in [[official], [otherProvider]] {
            let layout = ModelReasoningGridCatalog.layout(runtimeProvider: "deepseek", options: catalog)
            let selected = ModelReasoningGridSelection.current(options: options, catalog: catalog, layout: layout)
            XCTAssertNil(selected)
            let active = layout.accessibleModel(for: selected)
            XCTAssertNil(active)
            XCTAssertTrue(ModelReasoningGridCatalog.visibleEfforts(for: active, layout: layout).isEmpty)
        }
        let catalog = [official, otherProvider, fixture]
        let layout = ModelReasoningGridCatalog.layout(runtimeProvider: "deepseek", options: catalog)
        let projected = try XCTUnwrap(ModelReasoningGridSelection.current(options: options, catalog: catalog, layout: layout))
        XCTAssertEqual(layout.accessibleModel(for: projected), fixture)
        XCTAssertFalse(projected.matches(otherProvider))
        XCTAssertEqual(projected.effort, .off)

        ModelReasoningGridCatalog.applySelection(option: official, effort: .high, preservesServerDefault: false,
                                                 fallbackRuntimeProvider: "deepseek", to: &options)
        let chosen = ModelReasoningGridSelection.current(options: options, catalog: catalog, layout: layout)
        XCTAssertEqual(layout.accessibleModel(for: chosen), official)
        XCTAssertEqual(chosen?.effort, .high)
    }

    func testAdvancedOptionsRevertedModelEditsPreserveInheritanceOnApply() throws {
        var draft = CodexAppServerTurnOptions.default
        draft.inheritHarnessSessionModel(try XCTUnwrap(HarnessModelSelection(.object([
            "model": .string("fixture-model"), "provider": .string("fixture"), "reasoningEffort": .string("off")
        ]))))
        let opened = ComposerModelSelectionSnapshot(options: draft)
        var current = draft
        current.inheritHarnessSessionModel(try XCTUnwrap(HarnessModelSelection(.object([
            "model": .string("new-model-on-mac"), "provider": .string("fixture")
        ]))))
        draft.model = "edited-model"
        draft.modelProvider = "edited-provider"
        draft.reasoningEffort = .high
        XCTAssertEqual(AdvancedTurnOptionsSheet.optionsForApply(draft, openedWith: opened, current: current).modelSelectionPolicy,
                       .allowUnlisted)
        for field in [\CodexAppServerTurnOptions.runtimeProvider, \.modelProvider, \.model] {
            var incomplete = draft
            incomplete[keyPath: field] = " "
            let applied = AdvancedTurnOptionsSheet.optionsForApply(incomplete, openedWith: opened, current: current)
            XCTAssertEqual(ComposerModelSelectionSnapshot(options: applied), ComposerModelSelectionSnapshot(options: current))
        }
        draft.model = "fixture-model"
        draft.modelProvider = "fixture"
        draft.reasoningEffort = .off
        draft.baseInstructions = "keep this edit"
        let applied = AdvancedTurnOptionsSheet.optionsForApply(draft, openedWith: opened, current: current)
        XCTAssertEqual(applied.modelSelectionPolicy, .inheritHarnessSession)
        XCTAssertEqual(applied.model, current.model)
        XCTAssertEqual(applied.reasoningEffort, current.reasoningEffort)
        XCTAssertEqual(applied.baseInstructions, draft.baseInstructions)
    }

    func testAdvancedOptionsClearApplyThenSendOnlyPromptsInheritedSession() async throws {
        let project = makeProject(id: "clear-advanced")
        var session = makeSession(id: "remote", projectID: project.id, title: "Remote",
                                  status: "idle", source: "deepseek", runtimeProvider: "deepseek")
        session.harnessModelSelection = try XCTUnwrap(HarnessModelSelection(.object([
            "provider": .string("fixture"), "model": .string("fixture-model"), "reasoningEffort": .string("off")
        ])))
        let official = CodexAppServerModelOption(id: "official-model", provider: "deepseek-official",
                                                 runtimeProvider: "deepseek", isDefault: true)
        let client = MockSessionStoreClient(projects: [project], sessions: [session], modelOptions: [official])
        let store = makeStore(client: client)
        var current = CodexAppServerTurnOptions.default
        DefaultModelPreferences.applyDefault(for: "deepseek", allOptions: [official], session: session, to: &current)
        current.baseInstructions = "clear this instruction"
        let opened = ComposerModelSelectionSnapshot(options: current)
        var draft = current
        AdvancedTurnOptionsSheet.clearAdvancedOptions(&draft)
        let applied = AdvancedTurnOptionsSheet.optionsForApply(draft, openedWith: opened, current: current)
        XCTAssertEqual(ComposerModelSelectionSnapshot(options: applied), opened)
        XCTAssertNil(applied.baseInstructions)

        let target = TurnSubmissionContext(
            hostScope: store.appStore.activeHostScope, selectionLease: store.currentSelectionLease(),
            projectID: project.id, session: session
        )
        let payload = await store.payloadResolvingRequiredModel(
            .init(prompt: "next", options: applied), submissionContext: target
        )
        let requests = try await sendThroughHarness(payload, sessionID: session.id)
        XCTAssertEqual(requests.map(\.method), ["session/prompt"])
        XCTAssertEqual(client.modelOptionsCallCount, 0)
    }

    func testIncompleteHarnessModelProjectionCannotSupplyAPartialRoute() {
        XCTAssertNil(HarnessModelSelection(nil))
        XCTAssertNil(HarnessModelSelection(.object(["model": .string("fixture-model")])))
        XCTAssertNil(HarnessModelSelection(.object(["model": .string("  "), "provider": .string("fixture")])))
    }

    func testRestoredComposerRetainsInheritedModelPolicy() throws {
        let selection = try XCTUnwrap(HarnessModelSelection(.object([
            "model": .string("fixture-model"), "provider": .string("fixture"), "reasoningEffort": .string("off")
        ])))
        var initial = CodexAppServerTurnOptions.default
        initial.inheritHarnessSessionModel(selection)
        var restored = CodexAppServerTurnOptions.default
        ComposerModelSelectionSnapshot(options: initial).apply(to: &restored)
        let standard = restored.sanitizedForStandardComposer()
        XCTAssertEqual(standard.modelSelectionPolicy, .inheritHarnessSession)
        XCTAssertEqual(standard.model, "fixture-model")
        XCTAssertEqual(standard.modelProvider, "fixture")
        XCTAssertEqual(standard.reasoningEffort, .off)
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

    private func sendThroughHarness(
        _ payload: CodexAppServerTurnPayload, sessionID: SessionID
    ) async throws -> [HarnessRPCRequest] {
        let rpc = FakeHarnessRPCTransport()
        rpc.handler = { _ in .success(.object([:])) }
        let stream = FakeHarnessStreamTransport()
        let api = HarnessSessionAPIClient(endpoint: "http://127.0.0.1:8787", token: "fixture", rpc: rpc, stream: stream)
        let client = try XCTUnwrap(api.makeEventClient(sessionID: sessionID) as? HarnessSessionWebSocketClient)
        client.connect(sessionID: sessionID)
        defer { client.disconnect() }
        let deadline = ContinuousClock.now + .seconds(5)
        while stream.sentFrames.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .open(let streamID, HarnessWireEndpoint.sessionFollow, _)? = stream.sentFrames.first else {
            throw HarnessTransportError.timedOut
        }
        stream.push(HarnessCarrierFrame(type: HarnessWireCarrier.item, streamId: streamID, value: .object([
            "type": .string("snapshot"),
            "header": .object(["version": .number(3), "id": .string(sessionID), "cwd": .string("/fixture"),
                               "isSeeded": .bool(false)]),
            "cursor": .number(0), "records": .array([]), "hasMore": .bool(false),
            "assistantStream": .object(["revision": .number(0)])
        ]), error: nil))
        while client.journal?.hasOpenedSnapshot != true && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let sent = expectation(description: "Harness accepted the prompt")
        client.onSendAccepted = { _ in sent.fulfill() }
        XCTAssertTrue(client.sendTurn(payload, clientMessageID: "next"))
        await fulfillment(of: [sent], timeout: 5)
        await api.shutdownForHostSwitch()
        return rpc.requests
    }

    private func makeStore(client: MockSessionStoreClient) -> SessionStore {
        SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
                     logStore: LogStore(), clientFactory: { client })
    }
}
