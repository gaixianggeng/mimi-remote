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

    private func makeStore(client: MockSessionStoreClient) -> SessionStore {
        SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
                     logStore: LogStore(), clientFactory: { client })
    }
}
