import SwiftUI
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
        XCTAssertFalse(RuntimeFeatureSupport.requiresDeepSeekFullAccess(inherited))
        XCTAssertNil(RuntimeFeatureSupport.submissionError(for: .init(prompt: "test", options: inherited)))
    }

    func testRestoredSessionPreflightMatchesSubmission() async {
        let store = makeStore(client: MockSessionStoreClient(projects: [], sessions: [], modelOptions: [
            .init(id: "harness-model", runtimeProvider: "deepseek", isDefault: true)
        ]))
        let full = CodexAppServerTurnOptions(runtimeProvider: "deepseek", model: "harness-model")
        var approval = full
        ComposerPermissionMode.requestApproval.apply(to: &approval)
        var inherited = full
        inherited.preservesThreadPermissionSettings = true
        var readOnly = full
        ComposerPermissionMode.readOnly.apply(to: &readOnly)
        var named = full
        named.permissionProfileID = "custom"
        var builtIn = readOnly
        builtIn.permissionProfileID = ":danger-full-access"

        let cases: [(String, CodexAppServerTurnOptions?, Bool)] = [
            ("missing", nil, true), ("approval", approval, true), ("legacy-inherit", inherited, true),
            ("read-only", readOnly, true), ("named", named, true), ("built-in", builtIn, false), ("full", full, false)
        ]
        for (id, storedOptions, blocked) in cases {
            let scope = ComposerDraftScopeKey.session(id)
            if let storedOptions {
                store.saveComposerPermissionSelection(.init(options: storedOptions), for: scope)
            }
            var options = full
            store.restoredComposerPermissionSelection(for: scope, runtimeProvider: "deepseek", defaultMode: .fullAccess)
                .apply(to: &options)
            XCTAssertEqual(RuntimeFeatureSupport.requiresDeepSeekFullAccess(options), blocked, id)
            let resolved = await store.payloadResolvingRequiredModel(.init(prompt: "test", options: options))
            XCTAssertEqual(RuntimeFeatureSupport.submissionError(for: resolved) != nil, blocked, id)
        }
        for provider in ["codex", "claude"] {
            var options = named
            options.runtimeProvider = provider
            XCTAssertFalse(RuntimeFeatureSupport.requiresDeepSeekFullAccess(options), provider)
            XCTAssertNil(RuntimeFeatureSupport.submissionError(for: .init(prompt: "test", options: options)), provider)
        }
    }

    func testSessionSwitchKeepsDraftAndRunningTurnBoundaryWithoutSending() {
        let session = makeSession(id: "running", projectID: "p", title: "Harness", status: "running",
                                  source: "deepseek", activeTurnID: "turn")
        let client = MockSessionStoreClient(projects: [], sessions: [session])
        let store = makeStore(client: client)
        store.sessionsByID[session.id] = session
        store.selectedSessionID = session.id
        let scope = ComposerDraftScopeKey.session(session.id)
        var composer = ComposerState(defaultPermissionMode: .requestApproval)
        composer.draft = "unfinished"
        let draft = composer.draftSnapshot()
        let defaultBeforeSwitch = UserDefaults.standard.string(forKey: ComposerPermissionMode.defaultStorageKey)
        store.applyComposerPermissionMode(.fullAccess, to: &composer, for: scope)

        XCTAssertEqual(composer.draftSnapshot(), draft)
        XCTAssertEqual(composer.permissionMode, .fullAccess)
        XCTAssertTrue(composer.permissionSelectionRequiresNewTurn)
        XCTAssertEqual(store.composerPermissionSelection(for: scope), composer.permissionSelectionSnapshot())
        let saved = store.sessionControlStateStore
        XCTAssertEqual(saved.permissionSelection(sessionID: session.id, profileID: store.appStore.notificationRoutingProfileID)?.mode, .fullAccess)
        XCTAssertNil(saved.permissionSelection(sessionID: session.id, profileID: "other-host"))
        XCTAssertNil(saved.permissionSelection(sessionID: "other-session", profileID: store.appStore.notificationRoutingProfileID))
        XCTAssertEqual(UserDefaults.standard.string(forKey: ComposerPermissionMode.defaultStorageKey), defaultBeforeSwitch)
        XCTAssertTrue(store.selectedQueuedTurns.isEmpty)
        XCTAssertTrue(client.createPayloads.isEmpty)
    }

    func testBlockedEditorSubmissionPreservesTextAndSelectionBeforeDispatch() async throws {
        let session = makeSession(id: "desktop", projectID: "p", title: "Harness", status: "completed", source: "deepseek")
        let client = MockSessionStoreClient(projects: [], sessions: [session])
        let socket = MockWebSocketClient()
        let store = makeStore(client: client, socket: socket)
        store.sessionsByID[session.id] = session
        store.selectedSessionID = session.id
        let draft = ComposerDraftSnapshot(text: "unsent draft", attachments: [], voiceDraftNeedsReview: false)
        store.saveComposerDraft(draft, for: .session(session.id))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: ComposerView(availableWidth: 390)
            .environmentObject(store).environmentObject(ThemeStore()))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }
        func editor(in view: UIView) -> CommandSubmitTextView? {
            if let editor = view as? CommandSubmitTextView { return editor }
            return view.subviews.lazy.compactMap { editor(in: $0) }.first
        }
        // 等待真实编辑框恢复本会话草稿，再走 ⌘Return 绑定的同一个提交闭包。
        let deadline = ContinuousClock.now + .seconds(5)
        while editor(in: host.view)?.text != draft.text && ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        let input = try XCTUnwrap(editor(in: host.view))
        XCTAssertEqual(input.text, draft.text)
        let selection = NSRange(location: 2, length: 3)
        input.selectedRange = selection
        let errorBeforeSubmit = store.errorMessage
        XCTAssertEqual(input.onCommandSubmit?(), false)
        XCTAssertEqual(input.selectedRange, selection)
        XCTAssertEqual(input.text, draft.text)
        XCTAssertEqual(store.composerDraft(for: .session(session.id)), draft)
        XCTAssertEqual(store.errorMessage, errorBeforeSubmit)
        XCTAssertTrue(store.selectedQueuedTurns.isEmpty)
        XCTAssertTrue(socket.sentTurns.isEmpty)
        XCTAssertTrue(client.createPayloads.isEmpty)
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
        XCTAssertEqual(client.createPayloads.count, 1)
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

    private func makeStore(client: MockSessionStoreClient, socket: MockWebSocketClient = MockWebSocketClient()) -> SessionStore {
        SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
                     logStore: LogStore(), sessionControlStateStore: makeSessionControlStateStore(),
                     clientFactory: { client }, webSocketFactory: { socket })
    }
}
