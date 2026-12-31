import XCTest
@testable import MimiRemote

@MainActor
extension ConversationDataFlowTests {
    func testHostSwitchSettlesPendingGuidanceInOriginalProfile() async throws {
        for awaitingAcknowledgement in [false, true] {
            let suite = "ConversationDataFlowTests.GuidanceHostSwitch.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let profiles = [
                ConnectionProfile(id: "mac-a", displayName: "Mac A", endpoint: "http://127.0.0.1:8787", lastSuccessfulAt: nil),
                ConnectionProfile(id: "mac-b", displayName: "Mac B", endpoint: "http://127.0.0.1:8788", lastSuccessfulAt: nil)
            ]
            defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v1")
            defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
            let keychain = TestKeychainOperations()
            keychain.setData(Data("token-a".utf8), account: "agentd-profile.mac-a")
            keychain.setData(Data("token-b".utf8), account: "agentd-profile.mac-b")
            let appStore = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain))
            let project = makeProject(id: "proj_guidance_host")
            let session = makeSession(
                id: "same-session", projectID: project.id, title: "原会话",
                status: "running", source: "codex", activeTurnID: "turn-original"
            )
            let conversationStore = ConversationStore()
            let socket = MockWebSocketClient()
            let store = SessionStore(
                appStore: appStore, conversationStore: conversationStore, logStore: LogStore(),
                clientFactory: { MockSessionStoreClient(projects: [project], sessions: [session]) },
                webSocketFactory: { socket }
            )
            await store.refreshAll(autoAttach: false)
            store.takeOverSession(session)
            await store.selectSession(session)
            store.returnToSessionList()
            _ = try XCTUnwrap(store.sessionsByID[session.id], "先打开原会话，再切到后台发送")
            XCTAssertTrue(appStore.isConfigured)
            XCTAssertNotNil(appStore.authenticatedCredentialFingerprint)
            let clientID = "same-client-message"
            // 两台电脑刻意复用相同 ID，验证旧发送结果不会写入当前电脑。
            conversationStore.activate(profileID: "mac-b")
            conversationStore.appendLocalUser("新电脑的消息", sessionID: session.id, clientMessageID: clientID)
            conversationStore.activate(profileID: "mac-a")
            conversationStore.appendLocalUser("旧电脑的引导", sessionID: session.id, clientMessageID: clientID)
            XCTAssertTrue(store.stagePendingGuidance(
                CodexAppServerTurnPayload(prompt: "旧电脑的引导"), sessionID: session.id,
                clientMessageID: clientID, expectedTurnID: "turn-original", hostScope: appStore.activeHostScope
            ))
            if awaitingAcknowledgement {
                socket.emitStatus(.connected)
                try await waitForSentGuidanceCount(1, socket: socket)
            }
            let lateAccepted = socket.onSendAccepted
            XCTAssertEqual(store.pendingGuidanceBySessionID[session.id]?.first?.state,
                           awaitingAcknowledgement ? .awaitingAcknowledgement : .waitingForSocket)

            _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
                endpoint: profiles[1].endpoint, token: "token-b", profileTarget: .existingProfile(id: "mac-b")
            ))
            XCTAssertTrue(store.pendingGuidanceBySessionID.isEmpty)
            XCTAssertTrue(store.queuedSessionSockets.isEmpty)
            XCTAssertEqual(conversationStore.messages(for: session.id).first?.content, "新电脑的消息")
            XCTAssertEqual(conversationStore.messages(for: session.id).first?.sendStatus, .sending)
            lateAccepted?(clientID)
            await Task.yield()
            XCTAssertEqual(conversationStore.messages(for: session.id).first?.sendStatus, .sending)

            _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
                endpoint: profiles[0].endpoint, token: "token-a", profileTarget: .existingProfile(id: "mac-a")
            ))
            let oldMessage = try XCTUnwrap(conversationStore.messages(for: session.id).first { $0.clientMessageID == clientID })
            XCTAssertEqual(oldMessage.content, "旧电脑的引导")
            XCTAssertEqual(oldMessage.sendStatus,
                           awaitingAcknowledgement ? .uncertain : .failed)
            XCTAssertEqual(socket.sentGuidance.count, awaitingAcknowledgement ? 1 : 0, "切换电脑不得自动重发结果不确定的引导")
        }
    }

    func testReenteringCreatingSessionBlocksSecondSendUntilRemoteIdentityArrives() async throws {
        let project = makeProject(id: "proj_creating_reentry")
        let gate = TurnSubmissionClientGate()
        let client = TurnSubmissionGateClient(projects: [project], sessions: [], gate: gate)
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() }
        )
        await store.refreshAll(autoAttach: false)
        _ = await store.createSession(projectID: project.id, prompt: "", resume: nil)
        let firstSend = Task {
            await store.sendTurn(CodexAppServerTurnPayload(prompt: "首条消息"))
        }
        await gate.waitForModelRequest()
        await gate.resolveModels([])
        await gate.waitForCreateRequestCount(1)
        let placeholder = try XCTUnwrap(store.selectedSession)
        XCTAssertTrue(store.isLoading)

        store.returnToSessionList()
        _ = await store.createSession(projectID: project.id, prompt: "", resume: nil)
        XCTAssertTrue(store.canSendInSelectedSession, "新草稿不受原会话创建等待影响")
        await store.selectSession(placeholder)
        XCTAssertFalse(store.isLoading)
        XCTAssertFalse(store.canSendInSelectedSession)
        XCTAssertEqual(store.conversationReadiness(for: placeholder), .sending, "重入创建中的会话应继续显示发送阶段")
        let didSendSecond = await store.sendTurn(CodexAppServerTurnPayload(prompt: "等待中的第二条"))
        XCTAssertFalse(didSendSecond, "不能接受发往尚无真实 ID 的会话的后续消息")
        XCTAssertTrue(store.queuedTurns(sessionID: placeholder.id).isEmpty)

        let created = makeSession(
            id: "sess_created_after_reentry",
            projectID: project.id,
            title: "首条消息",
            status: "running",
            source: "codex",
            activeTurnID: "turn-created-first"
        )
        await gate.resolveCreate(.success(try makeCreateSessionResponse(session: created)))
        let didSendFirst = await firstSend.value
        XCTAssertTrue(didSendFirst)
        XCTAssertEqual(store.selectedSessionID, created.id, "重入的占位应切换为同一会话的真实身份")
        XCTAssertTrue(store.canSendInSelectedSession)
        XCTAssertFalse(store.sessions.contains { $0.id == placeholder.id })

        let didSendAfterCreation = await store.sendTurn(CodexAppServerTurnPayload(prompt: "创建后的第二条"))
        XCTAssertTrue(didSendAfterCreation)
        XCTAssertEqual(store.queuedTurns(sessionID: created.id).map(\.previewText), ["创建后的第二条"])
        XCTAssertTrue(store.queuedTurns(sessionID: placeholder.id).isEmpty)
        let requests = await gate.createRequests()
        XCTAssertEqual(requests.count, 1)
    }

    func testBackgroundGuidanceWriterConflictDoesNotDisableSelectedSession() async throws {
        // 同时覆盖建连失败与发送后的 RPC 拒绝，两者必须把冲突登记给原会话。
        for rejectsAfterDispatch in [false, true] {
            let project = makeProject(id: "proj_guided_writer_conflict")
            let original = makeSession(
                id: "sess_guided_writer_original", projectID: project.id, title: "原会话",
                status: "running", source: "codex", activeTurnID: "turn-writer-original"
            )
            let other = makeSession(
                id: "sess_guided_writer_other", projectID: project.id, title: "另一会话",
                status: "running", source: "codex", activeTurnID: "turn-writer-other"
            )
            let appStore = makeIsolatedAppStore()
            appStore.token = "test-token"
            let conversationStore = ConversationStore()
            var sockets: [MockWebSocketClient] = []
            let store = SessionStore(
                appStore: appStore, conversationStore: conversationStore, logStore: LogStore(),
                clientFactory: {
                    MockSessionStoreClient(projects: [project], sessions: [original, other], messagesResult: [])
                },
                webSocketFactory: {
                    let socket = MockWebSocketClient()
                    sockets.append(socket)
                    return socket
                }
            )
            await store.refreshAll(autoAttach: false)
            store.takeOverSession(original)
            await store.selectSession(original)
            let submissionContext = store.captureTurnSubmissionContext()
            store.takeOverSession(other)
            await store.selectSession(other)
            let otherSocket = try XCTUnwrap(sockets.last)
            otherSocket.emitStatus(.connected)
            try await waitForWebSocketStatus(.connected, store: store)
            store.setErrorMessage("当前会话原有提示")
            let didSend = await store.sendTurn(
                CodexAppServerTurnPayload(prompt: "后台引导冲突"),
                runningDelivery: .guided,
                submissionContext: submissionContext
            )
            XCTAssertTrue(didSend)
            let backgroundSocket = try XCTUnwrap(sockets.last)
            XCTAssertFalse(backgroundSocket === otherSocket)
            let conflict = "-32600: thread already has an active writer"
            if rejectsAfterDispatch {
                backgroundSocket.emitStatus(.connected)
                try await waitForSentGuidanceCount(1, socket: backgroundSocket)
                let clientID = try XCTUnwrap(backgroundSocket.sentGuidance.first?.clientMessageID)
                backgroundSocket.onTurnSendOutcome?(clientID, .rejected(message: conflict))
            } else {
                backgroundSocket.emitStatus(.failed(conflict))
            }
            try await waitForMessageStatus(
                .failed, content: "后台引导冲突", sessionID: original.id, conversationStore: conversationStore
            )
            XCTAssertTrue(store.hasActiveWriterConflict(sessionID: original.id))
            XCTAssertFalse(store.hasActiveWriterConflict(sessionID: other.id))
            XCTAssertTrue(store.canSendInSelectedSession)
            XCTAssertEqual(store.selectedSessionID, other.id)
            XCTAssertEqual(store.errorMessage, "当前会话原有提示")
            XCTAssertNil(store.pendingGuidanceBySessionID[original.id])
        }
    }

    func testFirstSendPublishesPreparationBeforeAcknowledgementAndLiveSubscription() async throws {
        let project = makeProject(id: "proj_live_preparation")
        let gate = TurnSubmissionClientGate()
        let client = TurnSubmissionGateClient(projects: [project], sessions: [], gate: gate)
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { socket }
        )
        await store.refreshAll(autoAttach: false)
        let didCreateDraft = await store.createSession(projectID: project.id, prompt: "", resume: nil)
        XCTAssertTrue(didCreateDraft)
        let send = Task { await store.sendTurn(CodexAppServerTurnPayload(prompt: "验证首发")) }
        await gate.waitForModelRequest()
        let preparing = try XCTUnwrap(store.selectedSession)
        XCTAssertTrue(store.isLoading, "模型等待期必须立即反馈本次发送，不能等创建 RPC 才进入 loading")
        XCTAssertEqual(store.conversationReadiness(for: preparing), .sending)
        XCTAssertTrue(socket.connectedSessionIDs.isEmpty)
        await gate.resolveModels([])
        await gate.waitForCreateRequestCount(1)
        let pending = try XCTUnwrap(store.selectedSession)
        XCTAssertEqual(store.conversationReadiness(for: pending), .sending)
        XCTAssertTrue(socket.connectedSessionIDs.isEmpty, "ACK 前不把临时 ID 发送到订阅接口")

        let created = makeSession(
            id: "sess_live_preparation", projectID: project.id, title: "验证首发",
            status: "running", source: "codex", activeTurnID: "turn-live-preparation"
        )
        await gate.resolveCreate(.success(try makeCreateSessionResponse(session: created)))
        let didSend = await send.value
        XCTAssertTrue(didSend)
        XCTAssertEqual(store.conversationReadiness(for: created), .connecting)
        XCTAssertEqual(store.webSocketStatus, .connecting, "订阅开始必须同步退出旧的 disconnected 状态")
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        XCTAssertEqual(store.conversationReadiness(for: created), .live)
        let requests = await gate.createRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(store.conversationStore.messages(for: created.id).filter { $0.role == .user }.count, 1)
        store.returnToSessionList()
        XCTAssertNil(store.selectedSessionID)
    }

    func testTargetModelFailureCacheIsPerRuntimeAndCanExpire() async {
        let failed = MockSessionStoreClient(projects: [], sessions: [], modelOptionsError: MockError.unimplemented)
        let claude = CodexAppServerModelOption(id: "claude-live", provider: "anthropic", runtimeProvider: "claude", isDefault: true)
        let codex = CodexAppServerModelOption(id: "codex-live", provider: "openai", isDefault: true)
        var client = failed
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        let codexPayload = CodexAppServerTurnPayload(prompt: "Codex", options: .init(runtimeProvider: "codex"))
        _ = await store.payloadResolvingRequiredModel(codexPayload)
        _ = await store.payloadResolvingRequiredModel(codexPayload)
        XCTAssertEqual(failed.modelOptionsCallCount, 1, "一次失败在连续解析时不重复请求目录")

        client = MockSessionStoreClient(projects: [], sessions: [], modelOptions: [claude])
        let claudePayload = CodexAppServerTurnPayload(prompt: "Claude", options: .init(runtimeProvider: "claude"))
        let resolvedClaude = await store.payloadResolvingRequiredModel(claudePayload)
        XCTAssertEqual(resolvedClaude.options.model, "claude-live", "Codex 负缓存不能阻止其他 Runtime 查询")
        _ = await store.payloadResolvingRequiredModel(claudePayload)
        XCTAssertEqual(client.modelOptionsCallCount, 1, "有效目录应直接复用")

        store.turnModelRefreshByRuntime["codex"] = (store.appStore.activeHostScope, Date(timeIntervalSinceNow: -301))
        client = MockSessionStoreClient(projects: [], sessions: [], modelOptions: [codex])
        let resolvedCodex = await store.payloadResolvingRequiredModel(codexPayload)
        XCTAssertEqual(resolvedCodex.options.model, "codex-live")
        XCTAssertEqual(client.modelOptionsCallCount, 1)
        XCTAssertEqual(Set(store.appServerModelOptions.map(\.model)), ["codex-live", "claude-live"])
    }

    func testCodexFirstTurnFollowsRefreshedCatalogAndKeepsExplicitPins() async throws {
        let suite = "FirstTurnDefaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = CodexAppServerModelOption(
            id: "gpt-6-astra", provider: "openai", runtimeProvider: "codex", supportedReasoningEfforts: ["medium"]
        )
        let current = CodexAppServerModelOption(
            id: "gpt-6.3-astra", provider: "openai", runtimeProvider: "codex", isDefault: true,
            supportedReasoningEfforts: ["high"], defaultReasoningEffort: "high"
        )
        let hidden = CodexAppServerModelOption(id: "hidden", runtimeProvider: "codex", isDefault: true, hidden: true)
        let partial = [CodexAppServerModelOption(id: "opus", runtimeProvider: "claude", isDefault: true)]
        let catalog = [hidden, old, current]
        for (initial, pin, expected) in [
            ([old], "", current), (partial, "", current), (partial, old.id, old),
            (catalog, old.id, old), (catalog, current.id, current), (catalog, old.model, old)
        ] {
            defaults.set(pin, forKey: DefaultModelPreferences.codexModelOptionIDKey)
            var options = CodexAppServerTurnOptions.default
            DefaultModelPreferences.applyDefault(for: "codex", allOptions: initial, defaults: defaults, to: &options)
            if pin.isEmpty {
                XCTAssertNil(options.model)
                XCTAssertNil(options.modelProvider)
            }
            let project = makeProject(id: "proj_codex_default")
            let created = makeSession(id: "sess_codex_default", projectID: project.id, title: "Codex", status: "running", source: "codex")
            let client = MockSessionStoreClient(
                projects: [project], sessions: [], createSessionResponse: try makeCreateSessionResponse(session: created),
                modelOptions: catalog
            )
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
            )
            await store.refreshAll(autoAttach: false)
            let drafted = await store.createSession(projectID: project.id, prompt: "", resume: nil)
            XCTAssertTrue(drafted)
            let sent = await store.sendTurn(.init(prompt: "检查首条消息的模型", options: options.sanitizedForStandardComposer()))
            XCTAssertTrue(sent)
            let submitted = try XCTUnwrap(client.createPayloads.first?.turnOptions)
            XCTAssertEqual(submitted.model, expected.model)
            XCTAssertEqual(submitted.modelProvider, expected.provider)
            XCTAssertEqual(submitted.reasoningEffort, expected == current ? .high : .medium)
            XCTAssertNil(submitted.pendingModelOptionID)
            let request = try CodexAppServerRequestBuilder(allowlistedProjects: [project]).turnStart(
                threadID: created.id, projectID: project.id, payload: .init(prompt: "检查首条消息的模型", options: submitted)
            )
            let params = try XCTUnwrap(request.params?.objectValue)
            XCTAssertEqual(params["model"]?.stringValue, expected.model)
            XCTAssertEqual(params["collaborationMode"]?.objectValue?["settings"]?.objectValue?["model"]?.stringValue, expected.model)
            XCTAssertEqual(params["effort"]?.stringValue, submitted.reasoningEffort?.rawValue)
            XCTAssertEqual(defaults.string(forKey: DefaultModelPreferences.codexModelOptionIDKey), pin)
            store.clearConnectionData()
        }
    }

    func testPendingCodexPinSurvivesDraftRestoreButYieldsToManualSelection() throws {
        let suite = "PendingPin.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pinned = CodexAppServerModelOption(id: "pinned", provider: "openai", runtimeProvider: "codex")
        let current = CodexAppServerModelOption(id: "current", runtimeProvider: "codex", isDefault: true)
        defaults.set(pinned.id, forKey: DefaultModelPreferences.codexModelOptionIDKey)
        defaults.set("max", forKey: DefaultModelPreferences.codexReasoningEffortKey)
        var draft = CodexAppServerTurnOptions.default
        DefaultModelPreferences.applyDefault(for: "codex", allOptions: [], defaults: defaults, to: &draft)
        XCTAssertNil(draft.model)
        let decoded = try JSONDecoder().decode(CodexAppServerTurnOptions.self, from: JSONEncoder().encode(draft))
        XCTAssertNil(decoded.pendingModelOptionID)

        let snapshot = ComposerModelSelectionSnapshot(options: draft)
        var restored = CodexAppServerTurnOptions.default
        snapshot.apply(to: &restored)
        DefaultModelPreferences.resolvePendingModelPin(in: &restored, allOptions: [current, pinned])
        XCTAssertEqual(restored.model, pinned.model)
        XCTAssertEqual(restored.modelProvider, pinned.provider)
        XCTAssertEqual(restored.reasoningEffort, .max)
        for follow in [false, true] {
            snapshot.apply(to: &restored)
            ModelReasoningGridCatalog.applySelection(
                option: current, effort: .high, preservesServerDefault: follow,
                fallbackRuntimeProvider: nil, to: &restored
            )
            DefaultModelPreferences.resolvePendingModelPin(in: &restored, allOptions: [current, pinned])
            XCTAssertEqual(restored.model, follow ? nil : current.model)
            XCTAssertEqual(restored.reasoningEffort, .high)
            XCTAssertNil(restored.pendingModelOptionID)
        }
    }

    func testEachAssistantFollowsItsOwnRefreshedCatalogOrKeepsItsPin() async throws {
        let suite = "AssistantDefaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for runtime in DefaultModelRuntime.allCases {
            let provider = runtime.rawValue
            let old = CodexAppServerModelOption(
                id: "previous", provider: "original", runtimeProvider: provider, supportedReasoningEfforts: ["medium"]
            )
            let current = CodexAppServerModelOption(
                id: runtime == .deepseek ? old.model : "current", provider: "preferred",
                runtimeProvider: provider, isDefault: true, supportedReasoningEfforts: ["high"], defaultReasoningEffort: "high"
            )
            let hidden = CodexAppServerModelOption(id: "hidden", runtimeProvider: provider, isDefault: true, hidden: true)
            let other = CodexAppServerModelOption(
                id: "other", runtimeProvider: runtime == .codex ? "claude" : "codex", isDefault: true
            )
            let catalog = [other, hidden, old, current]
            for (initial, pin, expected) in [([old], "", current), ([other], "", current),
                                             ([other], old.id, old), (catalog, old.id, old)] {
                defaults.set(pin, forKey: DefaultModelPreferences.modelOptionIDKey(for: provider))
                var draft = CodexAppServerTurnOptions.default
                DefaultModelPreferences.applyDefault(for: provider, allOptions: initial, defaults: defaults, to: &draft)
                if pin.isEmpty {
                    XCTAssertNil(draft.model)
                    XCTAssertNil(draft.modelProvider)
                }
                if runtime == .deepseek { XCTAssertEqual(draft.harnessComposerModelSource, .draftDefault) }
                let client = MockSessionStoreClient(projects: [], sessions: [], modelOptions: catalog)
                let store = SessionStore(
                    appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                    clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
                )
                var submission = draft.sanitizedForStandardComposer()
                XCTAssertFalse(submission.prepareHarnessComposerModelForSubmit())
                let sent = await store.payloadResolvingRequiredModel(.init(prompt: "first", options: submission))
                XCTAssertEqual(sent.options.runtimeProvider, provider)
                if runtime == .pi {
                    // Pi 终端决定当前模型，首轮消息不能用本地目录或固定偏好覆盖它。
                    XCTAssertNil(sent.options.model)
                    XCTAssertNil(sent.options.modelProvider)
                    XCTAssertNil(sent.options.reasoningEffort)
                    XCTAssertNil(sent.options.serviceTier)
                } else {
                    XCTAssertEqual(sent.options.model, expected.model)
                    XCTAssertEqual(sent.options.modelProvider, expected.provider)
                    XCTAssertEqual(sent.options.reasoningEffort, expected == current ? .high : .medium)
                    XCTAssertNil(sent.options.pendingModelOptionID)
                }
                XCTAssertNil(RuntimeFeatureSupport.submissionError(for: sent))
                XCTAssertEqual(DefaultModelDisplay.resolvedDefaultOption(for: runtime, allOptions: catalog), current)
                store.clearConnectionData()
            }
        }
    }

    func testMissingAssistantCatalogRespectsRuntimeFallbacksAndClaudePins() async throws {
        let suite = "ModelDefaultsMissing.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = MockSessionStoreClient(projects: [], sessions: [], modelOptions: [])
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        for runtime in [DefaultModelRuntime.claude, .agy, .deepseek] {
            var draft = CodexAppServerTurnOptions.default
            DefaultModelPreferences.applyDefault(for: runtime.rawValue, allOptions: [], defaults: defaults, to: &draft)
            XCTAssertNil(draft.model)
            let submitted = await store.payloadResolvingRequiredModel(.init(prompt: "test", options: draft))
            XCTAssertEqual(submitted.options.runtimeProvider, runtime.rawValue)
            XCTAssertEqual(submitted.options.model, runtime == .claude ? "opus" : nil)
            XCTAssertEqual(submitted.options.reasoningEffort, runtime == .claude ? .high : nil)
        }
        let sonnet = CodexAppServerModelOption(id: "sonnet", title: "Claude Sonnet 5", runtimeProvider: "claude")
        XCTAssertEqual(DefaultModelPreferences.pinnedOption(id: "claude@sonnet@anthropic", in: [sonnet]), sonnet)
        defaults.set("claude-fable-5", forKey: DefaultModelPreferences.claudeModelOptionIDKey)
        var pending = CodexAppServerTurnOptions.default
        DefaultModelPreferences.applyDefault(for: "claude", allOptions: [], defaults: defaults, to: &pending)
        DefaultModelPreferences.resolvePendingModelPin(in: &pending, allOptions: CodexAppServerModelOption.builtInClaudeFallback)
        XCTAssertEqual(pending.pendingModelOptionID, "claude-fable-5-1")
        DefaultModelPreferences.resolvePendingModelPin(in: &pending, allOptions: [
            sonnet, .init(id: "claude-fable-5-1", provider: "anthropic", runtimeProvider: "claude")
        ])
        XCTAssertEqual(pending.model, "claude-fable-5-1")
    }

    func testLocalCodexDraftDoesNotAdoptClaudeFromPartialModelCatalog() async throws {
        let project = makeProject(id: "proj_partial_models")
        let created = makeSession(id: "sess_partial_models", projectID: project.id, title: "Codex", status: "running", source: "codex")
        let claude = CodexAppServerModelOption(id: "claude-live", provider: "anthropic", runtimeProvider: "claude", isDefault: true)
        var client = MockSessionStoreClient(projects: [project], sessions: [], modelOptions: [claude])
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        await store.refreshAll(autoAttach: false)
        _ = await store.payloadResolvingRequiredModel(.init(prompt: "预读 Claude", options: .init(runtimeProvider: "claude")))
        XCTAssertEqual(store.appServerModelOptions.map(\.model), ["claude-live"])
        let didCreateDraft = await store.createSession(projectID: project.id, prompt: "", resume: nil)
        XCTAssertTrue(didCreateDraft)
        XCTAssertNil(store.selectedSession?.runtimeProvider)
        let explicitClaude = await store.payloadResolvingRequiredModel(
            .init(prompt: "显式切换 Claude", options: .init(runtimeProvider: "claude"))
        )
        XCTAssertEqual(explicitClaude.options.model, "claude-live", "草稿仍允许用户显式选择 Runtime")
        client = MockSessionStoreClient(
            projects: [project], sessions: [], createSessionResponse: try makeCreateSessionResponse(session: created),
            modelOptions: [.init(id: "codex-live", provider: "openai", isDefault: true)]
        )

        let didSend = await store.sendTurn(.init(prompt: "Codex 草稿首发"))

        XCTAssertTrue(didSend)
        let request = try XCTUnwrap(client.createPayloads.first)
        XCTAssertNil(request.turnOptions.runtimeProvider)
        XCTAssertEqual(request.turnOptions.model, "codex-live")
        XCTAssertEqual(request.turnOptions.modelProvider, "openai")
        XCTAssertEqual(client.modelOptionsCallCount, 1)
        XCTAssertEqual(Set(store.appServerModelOptions.map(\.model)), ["codex-live", "claude-live"])
        store.clearConnectionData()
    }

    func testForcedMenuRefreshSupersedesPendingTargetModelResult() async {
        for menuFails in [false, true] {
            let gate = TurnSubmissionClientGate()
            let pendingClient = TurnSubmissionGateClient(projects: [], sessions: [], gate: gate)
            let fresh = CodexAppServerModelOption(id: "fresh-menu", provider: "openai", isDefault: true)
            let menuClient = MockSessionStoreClient(
                projects: [], sessions: [], modelOptions: [fresh],
                modelOptionsError: menuFails ? MockError.unimplemented : nil
            )
            var useMenuClient = false
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: {
                    if useMenuClient { return menuClient }
                    return pendingClient
                }
            )
            let payload = CodexAppServerTurnPayload(prompt: "目录竞态", options: .init(runtimeProvider: "codex"))
            let resolving = Task { await store.payloadResolvingRequiredModel(payload) }
            await gate.waitForModelRequest()
            useMenuClient = true
            await store.refreshAppServerModelOptions(force: true)
            await gate.resolveModels([.init(id: "stale-target", provider: "openai", isDefault: true)])
            let resolved = await resolving.value
            XCTAssertFalse(store.appServerModelOptions.contains { $0.model == "stale-target" })
            if !menuFails { XCTAssertEqual(resolved.options.model, "fresh-menu") }
            _ = await store.payloadResolvingRequiredModel(payload)
            XCTAssertEqual(menuClient.modelOptionsCallCount, 1, "菜单的成功或失败缓存应被发送共用")
        }
    }

    func testConcurrentTargetModelPreparationSharesCatalog() async {
        let gate = TurnSubmissionClientGate()
        let client = TurnSubmissionGateClient(projects: [], sessions: [], gate: gate)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        let payload = CodexAppServerTurnPayload(prompt: "共享目录", options: .init(runtimeProvider: "codex"))
        let first = Task { await store.payloadResolvingRequiredModel(payload) }
        let second = Task { await store.payloadResolvingRequiredModel(payload) }
        await gate.waitForModelRequest()
        await gate.resolveModels([.init(id: "shared-model", provider: "openai", isDefault: true)])
        let firstResult = await first.value
        let secondResult = await second.value
        let count = await gate.modelRequestCount()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(firstResult.options.model, "shared-model")
        XCTAssertEqual(secondResult.options.model, "shared-model")
    }

    func testReopenShowsHistoryThenConnectionWithoutInventingNetworkFailure() async throws {
        let project = makeProject(id: "proj_live_reopen")
        let running = makeSession(
            id: "sess_live_reopen", projectID: project.id, title: "重入",
            status: "running", source: "codex", activeTurnID: "turn-live-reopen"
        )
        let client = OrderedHistoryPageClient(projects: [project], page: SessionsPage(sessions: [running]))
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { socket },
            webSocketReconnectDelayNanoseconds: { _ in 60_000_000_000 }
        )
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        let firstOpen = Task { await store.selectSession(running) }
        await client.waitForHistoryRequestCount(1)
        XCTAssertEqual(store.conversationReadiness(for: running), .loadingHistory)
        client.resolveHistoryRequest(at: 0, with: HistoryMessagesPage(messages: [
            CodexHistoryMessage(id: "rollout:101", role: "assistant", content: "已有正文", createdAt: Date(timeIntervalSince1970: 10))
        ]))
        let didOpen = await firstOpen.value
        XCTAssertTrue(didOpen)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        XCTAssertEqual(store.conversationReadiness(for: running), .live)
        store.returnToSessionList()
        XCTAssertEqual(store.webSocketStatus, .disconnected)

        // 过期缓存确保重入确实经过异步历史读取，覆盖用户遇到的等待窗口。
        store.historyFirstPageCacheByKey.removeAll()
        store.historyLoadedSignatureBySessionID.removeValue(forKey: running.id)
        let reopened = Task { await store.selectSession(running) }
        await client.waitForHistoryRequestCount(2)
        let didReopen = await reopened.value
        XCTAssertTrue(didReopen, "缓存可读时重入不等待后台历史请求")
        XCTAssertEqual(store.conversationReadiness(for: running), .loadingHistory)
        XCTAssertEqual(socket.connectedSessionIDs.count, 2, "重入后先恢复实时订阅")
        XCTAssertEqual(socket.replayBufferedEventsByConnect, [true, true], "历史对账完成前由 replay 保护实时缺口")
        store.networkReachabilityStatus = .unsatisfied
        XCTAssertEqual(store.conversationReadiness(for: running), .disconnected)
        store.networkReachabilityStatus = .satisfied
        store.connectionTermination = .credentialsInvalid
        XCTAssertEqual(store.conversationReadiness(for: running), .unavailable(.credentialsInvalid))
        store.connectionTermination = nil
        XCTAssertEqual(store.conversationReadiness(for: running), .loadingHistory)
        client.resolveHistoryRequest(at: 1, with: HistoryMessagesPage(messages: [
            CodexHistoryMessage(id: "rollout:101", role: "assistant", content: "已有正文", createdAt: Date(timeIntervalSince1970: 10)),
            CodexHistoryMessage(id: "rollout:102", role: "assistant", content: "离开期间的新正文", createdAt: Date(timeIntervalSince1970: 20))
        ]))
        _ = try await waitForConversationMessages(in: store.conversationStore, sessionID: running.id) {
            $0.map(\.content) == ["已有正文", "离开期间的新正文"]
        }
        for _ in 0..<80 where store.conversationReadiness(for: running) != .connecting {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.conversationReadiness(for: running), .connecting)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        XCTAssertEqual(store.conversationReadiness(for: running), .live)
        XCTAssertEqual(store.conversationStore.messages(for: running.id).map(\.content), ["已有正文", "离开期间的新正文"])
        socket.emitStatus(.failed("test failure"))
        try await waitForWebSocketStatus(.connecting, store: store)
        XCTAssertEqual(store.conversationReadiness(for: running), .reconnecting)
        store.returnToSessionList()
    }

    func testCapturedGuidedSendAfterSelectingAnotherSessionUsesBackgroundSocketUntilACK() async throws {
        let project = makeProject(id: "proj_guided_navigation")
        let original = makeSession(
            id: "sess_guided_original",
            projectID: project.id,
            title: "原会话",
            status: "running",
            source: "codex",
            activeTurnID: "turn-guided-original"
        )
        let other = makeSession(
            id: "sess_guided_other",
            projectID: project.id,
            title: "另一会话",
            status: "running",
            source: "codex",
            activeTurnID: "turn-guided-other"
        )
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let conversationStore = ConversationStore()
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore(),
            clientFactory: {
                MockSessionStoreClient(projects: [project], sessions: [original, other], messagesResult: [])
            },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            }
        )

        await store.refreshAll(autoAttach: false)
        store.takeOverSession(original)
        await store.selectSession(original)
        let originalSocket = try XCTUnwrap(sockets.first)
        originalSocket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        let submissionContext = store.captureTurnSubmissionContext()

        store.takeOverSession(other)
        await store.selectSession(other)
        XCTAssertEqual(sockets.count, 2)
        let otherSocket = try XCTUnwrap(sockets.dropFirst().first)
        otherSocket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        let didSend = await store.sendTurn(
            CodexAppServerTurnPayload(prompt: "切页后的引导"),
            runningDelivery: .guided,
            submissionContext: submissionContext
        )

        XCTAssertTrue(didSend)
        XCTAssertEqual(store.selectedSessionID, other.id)
        XCTAssertEqual(sockets.count, 3)
        XCTAssertEqual(otherSocket.disconnectCallCount, 0)
        let backgroundSocket = try XCTUnwrap(sockets.dropFirst(2).first)
        backgroundSocket.emitStatus(.connected)
        try await waitForSentGuidanceCount(1, socket: backgroundSocket)
        let firstClientMessageID = try XCTUnwrap(backgroundSocket.sentGuidance.first?.clientMessageID)
        XCTAssertEqual(backgroundSocket.sentGuidance.first?.payload.textPrompt, "切页后的引导")
        XCTAssertEqual(backgroundSocket.sentGuidance.first?.expectedTurnID, "turn-guided-original")

        backgroundSocket.onTurnSendOutcome?(firstClientMessageID, .guidanceAccepted)
        try await waitForMessageStatus(
            .sent,
            content: "切页后的引导",
            sessionID: original.id,
            conversationStore: conversationStore
        )
        XCTAssertEqual(backgroundSocket.disconnectCallCount, 1)
        XCTAssertEqual(store.selectedSessionID, other.id)

        let didSendUncertain = await store.sendTurn(
            CodexAppServerTurnPayload(prompt: "断连后的引导"),
            runningDelivery: .guided,
            submissionContext: submissionContext
        )
        XCTAssertTrue(didSendUncertain)
        XCTAssertEqual(sockets.count, 4)
        let disconnectedSocket = try XCTUnwrap(sockets.dropFirst(3).first)
        disconnectedSocket.emitStatus(.connected)
        try await waitForSentGuidanceCount(1, socket: disconnectedSocket)
        disconnectedSocket.emitStatus(.disconnected)
        try await waitForMessageStatus(
            .uncertain,
            content: "断连后的引导",
            sessionID: original.id,
            conversationStore: conversationStore
        )
        XCTAssertEqual(disconnectedSocket.sentGuidance.count, 1, "未知结果不能自动重发")
        XCTAssertEqual(store.selectedSessionID, other.id)
    }

    func testForegroundGuidedSendACKAfterNavigationStillSettlesOriginalEcho() async throws {
        let project = makeProject(id: "proj_guided_foreground_ack")
        let original = makeSession(
            id: "sess_guided_foreground_original",
            projectID: project.id,
            title: "原会话",
            status: "running",
            source: "codex",
            activeTurnID: "turn-guided-foreground"
        )
        let other = makeSession(
            id: "sess_guided_foreground_other",
            projectID: project.id,
            title: "另一会话",
            status: "completed",
            source: "codex",
            resumeID: "thread-guided-other"
        )
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let conversationStore = ConversationStore()
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore(),
            clientFactory: {
                MockSessionStoreClient(projects: [project], sessions: [original, other], messagesResult: [])
            },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            }
        )

        await store.refreshAll(autoAttach: false)
        store.takeOverSession(original)
        await store.selectSession(original)
        let originalSocket = try XCTUnwrap(sockets.first)
        originalSocket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        let didSend = await store.sendTurn(
            CodexAppServerTurnPayload(prompt: "前台已提交"),
            runningDelivery: .guided
        )
        XCTAssertTrue(didSend)
        let clientMessageID = try XCTUnwrap(originalSocket.sentGuidance.first?.clientMessageID)

        await store.selectSession(other)
        XCTAssertEqual(originalSocket.disconnectCallCount, 1)
        originalSocket.onTurnSendOutcome?(clientMessageID, .guidanceAccepted)

        try await waitForMessageStatus(
            .sent,
            content: "前台已提交",
            sessionID: original.id,
            conversationStore: conversationStore
        )
        XCTAssertEqual(store.selectedSessionID, other.id)
    }

    func testRunningQueuedSendDuringModelLookupSurvivesReturnToList() async throws {
        let project = makeProject(id: "proj_send_navigation_running")
        let running = makeSession(
            id: "sess_send_navigation_running",
            projectID: project.id,
            title: "运行中",
            status: "running",
            source: "codex",
            activeTurnID: "turn-active"
        )
        let gate = TurnSubmissionClientGate()
        let client = TurnSubmissionGateClient(projects: [project], sessions: [running], gate: gate)
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            }
        )

        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        let submissionContext = store.captureTurnSubmissionContext()
        let sendTask = Task {
            await store.sendTurn(
                CodexAppServerTurnPayload(prompt: "返回后仍发送"),
                submissionContext: submissionContext
            )
        }

        await gate.waitForModelRequest()
        XCTAssertTrue(store.isLoading)
        XCTAssertEqual(store.conversationReadiness(for: running), .sending)
        store.returnToSessionList()
        XCTAssertFalse(store.isLoading, "切页要立即释放模型准备状态")
        await gate.resolveModels([])

        let didSend = await sendTask.value
        let createRequestCount = await gate.createRequestCount()
        XCTAssertTrue(didSend)
        XCTAssertNil(store.selectedSessionID)
        XCTAssertEqual(store.queuedTurns(sessionID: running.id).map(\.previewText), ["返回后仍发送"])
        XCTAssertEqual(createRequestCount, 0)
        XCTAssertEqual(sockets.last?.connectedSessionIDs.last, running.id)
    }

    func testLocalDraftSendSurvivesDiscardAndKeepsNewDraftSelectedAfterCreateACK() async throws {
        let project = makeProject(id: "proj_send_navigation_draft")
        let gate = TurnSubmissionClientGate()
        let client = TurnSubmissionGateClient(projects: [project], sessions: [], gate: gate)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )

        await store.refreshAll(autoAttach: false)
        let didCreateSubmittedDraft = await store.createSession(projectID: project.id, prompt: "", resume: nil)
        XCTAssertTrue(didCreateSubmittedDraft)
        let submittedDraftID = try XCTUnwrap(store.selectedSessionID)
        let submissionContext = store.captureTurnSubmissionContext()
        store.returnToSessionList()
        XCTAssertFalse(store.sessions.contains { $0.id == submittedDraftID })

        let sendTask = Task {
            await store.sendTurn(
                CodexAppServerTurnPayload(prompt: "首发内容"),
                submissionContext: submissionContext
            )
        }
        await gate.waitForModelRequest()
        await gate.resolveModels([])
        await gate.waitForCreateRequestCount(1)

        let didCreateNewDraft = await store.createSession(projectID: project.id, prompt: "", resume: nil)
        XCTAssertTrue(didCreateNewDraft)
        let newDraftID = try XCTUnwrap(store.selectedSessionID)
        XCTAssertNotEqual(newDraftID, submittedDraftID)
        let created = makeSession(
            id: "sess_send_navigation_created",
            projectID: project.id,
            title: "首发内容",
            status: "running",
            source: "codex"
        )
        await gate.resolveCreate(.success(try makeCreateSessionResponse(session: created)))

        let didSend = await sendTask.value
        XCTAssertTrue(didSend)
        XCTAssertEqual(store.selectedSessionID, newDraftID)
        XCTAssertTrue(store.sessions.contains { $0.id == newDraftID && $0.isLocalDraft })
        XCTAssertTrue(store.sessions.contains { $0.id == created.id })
        let requests = await gate.createRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.prompt, "首发内容")
        XCTAssertEqual(requests.first?.resumeID, "")
    }

    func testContinuationCreateACKDoesNotReplaceNewSessionSelection() async throws {
        let project = makeProject(id: "proj_send_navigation_resume")
        let original = makeSession(
            id: "sess_send_navigation_original",
            projectID: project.id,
            title: "原会话",
            status: "completed",
            source: "codex",
            resumeID: "thread-original"
        )
        let other = makeSession(
            id: "sess_send_navigation_other",
            projectID: project.id,
            title: "另一会话",
            status: "completed",
            source: "codex",
            resumeID: "thread-other"
        )
        let gate = TurnSubmissionClientGate()
        let client = TurnSubmissionGateClient(projects: [project], sessions: [original, other], gate: gate)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )

        await store.refreshAll(autoAttach: false)
        await store.selectSession(original)
        let submissionContext = store.captureTurnSubmissionContext()
        let sendTask = Task {
            await store.sendTurn(
                CodexAppServerTurnPayload(prompt: "继续原会话"),
                submissionContext: submissionContext
            )
        }
        await gate.waitForModelRequest()
        await gate.resolveModels([])
        await gate.waitForCreateRequestCount(1)
        XCTAssertTrue(store.isLoading)
        await store.selectSession(other)
        XCTAssertFalse(store.isLoading)

        let otherSendTask = Task {
            await store.sendTurn(CodexAppServerTurnPayload(prompt: "继续另一会话"))
        }
        await gate.waitForCreateRequestCount(2)
        XCTAssertTrue(store.isLoading)

        var resumed = original
        resumed.status = "running"
        await gate.resolveCreate(.success(try makeCreateSessionResponse(session: resumed)), at: 0)

        let didSend = await sendTask.value
        XCTAssertTrue(didSend)
        XCTAssertEqual(store.selectedSessionID, other.id)
        XCTAssertTrue(store.isLoading, "A 的迟到 ACK 不能清除 B 的创建 loading")
        XCTAssertEqual(store.conversationReadiness(for: other), .sending)
        XCTAssertNotEqual(store.conversationReadiness(for: original), .sending)

        var otherResumed = other
        otherResumed.status = "running"
        await gate.resolveCreate(.success(try makeCreateSessionResponse(session: otherResumed)), at: 1)
        let didSendOther = await otherSendTask.value
        XCTAssertTrue(didSendOther)
        XCTAssertFalse(store.isLoading)
        let requests = await gate.createRequests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].resumeID, "thread-original")
        XCTAssertEqual(requests[0].prompt, "继续原会话")
        XCTAssertEqual(requests[1].resumeID, "thread-other")
        XCTAssertEqual(requests[1].prompt, "继续另一会话")
    }

    func testHostChangeDuringModelLookupCancelsCapturedSubmission() async throws {
        let project = makeProject(id: "proj_send_navigation_host")
        let gate = TurnSubmissionClientGate()
        var client = TurnSubmissionGateClient(projects: [project], sessions: [], gate: gate)
        let appStore = makeIsolatedAppStore()
        appStore.token = "old-token"
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )

        await store.refreshAll(autoAttach: false)
        store.selectedProjectID = project.id
        let submissionContext = store.captureTurnSubmissionContext()
        let sendTask = Task {
            await store.sendTurn(
                CodexAppServerTurnPayload(prompt: "不能发到新主机"),
                submissionContext: submissionContext
            )
        }
        await gate.waitForModelRequest()
        XCTAssertTrue(store.isLoading)
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:9988",
            token: "new-token"
        ))
        XCTAssertNotEqual(appStore.activeHostScope, submissionContext.hostScope)
        XCTAssertFalse(store.isLoading, "主机切换应立即解除旧模型准备的页面占用")
        XCTAssertNil(store.sessionCreationLoadingLease)
        let newGate = TurnSubmissionClientGate()
        client = TurnSubmissionGateClient(projects: [project], sessions: [], gate: newGate)
        await store.refreshAll(autoAttach: false)
        let didCreateNewDraft = await store.createSession(projectID: project.id, prompt: "", resume: nil)
        XCTAssertTrue(didCreateNewDraft)
        let newDraft = try XCTUnwrap(store.selectedSession)
        let newSend = Task { await store.sendTurn(CodexAppServerTurnPayload(prompt: "新主机发送")) }
        await newGate.waitForModelRequest()
        await gate.resolveModels([.init(id: "old-host-model", provider: "openai")])

        let didSend = await sendTask.value
        let createRequestCount = await gate.createRequestCount()
        XCTAssertFalse(didSend)
        XCTAssertEqual(createRequestCount, 0)
        XCTAssertTrue(store.isLoading, "旧模型请求不能清除新主机的发送状态")
        XCTAssertEqual(store.conversationReadiness(for: newDraft), .sending)
        XCTAssertTrue(store.appServerModelOptions.isEmpty)
        await newGate.resolveModels([.init(id: "new-host-model", provider: "openai", isDefault: true)])
        await newGate.waitForCreateRequestCount(1)
        let requests = await newGate.createRequests()
        XCTAssertEqual(requests.first?.turnOptions.model, "new-host-model", "旧请求不能清除新主机在途目录")
        await newGate.resolveCreate(.failure(MockError.unimplemented))
        let newDidSend = await newSend.value
        XCTAssertFalse(newDidSend)
        XCTAssertFalse(store.isLoading)
    }

    // MARK: - #1528 本地草稿统一入口、目标切换与发送闸门

    private func makeIsolatedDraftDefaults() -> UserDefaults {
        let suiteName = "LocalDraftSessionTests.Defaults.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("无法创建隔离 UserDefaults suite: \(suiteName)")
        }
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    private func makeConfiguredDraftAppStore() -> AppStore {
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        return appStore
    }

    func testBeginCompactDraftSessionResolvesAndPersistsWorkspaceAndRuntimePreferences() async throws {
        let defaults = makeIsolatedDraftDefaults()
        let projectA = AgentProject(id: "proj_draft_a", name: "Alpha", path: "/workspace/alpha")
        let projectB = AgentProject(id: "proj_draft_b", name: "Beta", path: "/workspace/beta")
        let client = MockSessionStoreClient(projects: [projectA, projectB], sessions: [])
        let store = SessionStore(
            appStore: makeConfiguredDraftAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() }
        )
        await store.refreshAll(autoAttach: false)

        let firstDraftID = try XCTUnwrap(
            store.beginCompactDraftSession(
                preferredProjectID: projectB.id,
                preferredRuntimeProvider: "claude",
                defaults: defaults
            )
        )
        let firstDraft = try XCTUnwrap(store.selectedSession)
        XCTAssertEqual(firstDraft.id, firstDraftID)
        XCTAssertTrue(firstDraft.isLocalDraft)
        XCTAssertEqual(firstDraft.projectID, projectB.id)
        XCTAssertEqual(firstDraft.dir, projectB.path)
        XCTAssertEqual(firstDraft.runtimeProvider, "claude")
        XCTAssertEqual(store.selectedProjectID, projectB.id)
        XCTAssertEqual(store.lastSelectionCommit?.sessionID, firstDraftID)
        XCTAssertEqual(store.lastSelectionCommit?.reason, .userOpen)
        XCTAssertEqual(defaults.string(forKey: NewSessionTargetPreferences.lastWorkspaceIDKey), projectB.id)
        XCTAssertEqual(defaults.string(forKey: NewSessionTargetPreferences.lastRuntimeIDKey), "claude")

        // 再次调用不传参数时应沿用最近记忆的目录与助手，且丢弃上一个未发送草稿保持单活。
        let secondDraftID = try XCTUnwrap(
            store.beginCompactDraftSession(
                preferredProjectID: nil,
                preferredRuntimeProvider: nil,
                defaults: defaults
            )
        )
        XCTAssertNotEqual(secondDraftID, firstDraftID)
        XCTAssertNil(store.sessionsByID[firstDraftID])
        let secondDraft = try XCTUnwrap(store.selectedSession)
        XCTAssertEqual(secondDraft.projectID, projectB.id)
        XCTAssertEqual(secondDraft.runtimeProvider, "claude")
        XCTAssertTrue(store.canSendInSelectedSession)
        XCTAssertNil(store.selectedSendBlocker)
    }

    func testUnavailableExplicitDraftWorkspaceNeverFallsBackToAnotherProject() async throws {
        let defaults = makeIsolatedDraftDefaults()
        let unavailable = makeProject(id: "missing-draft-target")
        let other = makeProject(id: "last-used-draft-target")
        defaults.set(other.id, forKey: NewSessionTargetPreferences.lastWorkspaceIDKey)
        let client = MockSessionStoreClient(projects: [unavailable, other], sessions: [])
        let store = SessionStore(
            appStore: makeConfiguredDraftAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        await store.refreshAll(autoAttach: false)
        store.markWorkspaceUnavailable(unavailable.id)
        let draftID = try XCTUnwrap(store.beginCompactDraftSession(
            preferredProjectID: unavailable.id, preferredRuntimeProvider: "codex", defaults: defaults
        ))
        XCTAssertNil(store.selectedProjectID)
        XCTAssertEqual(store.selectedSendBlocker, .missingDraftWorkspace)
        XCTAssertFalse(store.canSendInSelectedSession)
        let sent = await store.sendTurn(CodexAppServerTurnPayload(prompt: "等待选目录"))
        XCTAssertFalse(sent)
        XCTAssertTrue(client.createPayloads.isEmpty)
        XCTAssertFalse(store.updateLocalDraftSession(sessionID: draftID, projectID: unavailable.id, defaults: defaults))
        _ = store.ensureWorkspace(for: other)
        await store.refreshAll(autoAttach: true)
        XCTAssertTrue(store.sidebarProjects.contains { $0.id == other.id })
        XCTAssertEqual(store.selectedSessionID, draftID)
        XCTAssertNil(store.selectedProjectID)
        XCTAssertEqual(store.selectedSendBlocker, .missingDraftWorkspace)
        XCTAssertTrue(store.updateLocalDraftSession(sessionID: draftID, projectID: other.id, defaults: defaults))
        XCTAssertEqual(store.selectedSession?.projectID, other.id)
        XCTAssertTrue(store.canSendInSelectedSession)
        store.clearWorkspaceUnavailable(unavailable.id)
        _ = store.beginCompactDraftSession(preferredProjectID: unavailable.id, defaults: defaults)
        XCTAssertEqual(store.selectedSession?.projectID, unavailable.id)
    }

    func testUnassignedDraftSurvivesForegroundAndReconnectRefresh() async throws {
        let client = MockSessionStoreClient(projects: [], sessions: [])
        let store = SessionStore(
            appStore: makeConfiguredDraftAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        let draftID = try XCTUnwrap(store.beginCompactDraftSession(defaults: makeIsolatedDraftDefaults()))
        let draft = try XCTUnwrap(store.selectedSession)
        let selected = await store.selectSession(draft)
        XCTAssertTrue(selected)
        XCTAssertNil(store.selectedProjectID)
        let selection = store.lastSelectionCommit
        let scope = ComposerDraftScopeKey.session(draftID)
        let input = ComposerDraftSnapshot(
            text: "稍后再选目录", attachments: [.skill(name: "review", path: "/tmp/skills/review")],
            voiceDraftNeedsReview: false
        )
        store.saveComposerDraft(input, for: scope)
        func assertUnchanged(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(store.lastSelectionCommit, selection, file: file, line: line)
            XCTAssertEqual(store.selectedSessionID, draftID, file: file, line: line)
            XCTAssertNil(store.selectedProjectID, file: file, line: line)
            XCTAssertEqual(store.selectedSendBlocker, .missingDraftWorkspace, file: file, line: line)
            XCTAssertEqual(store.composerDraft(for: scope), input, file: file, line: line)
        }
        store.suspendForBackground()
        await store.resumeFromForeground()
        assertUnchanged()
        await store.refreshAll(autoAttach: false)
        assertUnchanged()
    }

    private func makeDisconnectedDraftHost(probe: @escaping ConnectionRouteProbe) -> AppStore {
        let app = AppStore(
            defaults: makeIsolatedDraftDefaults(),
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: probe
        )
        app.endpoint = "https://draft.example.invalid"
        app.token = UUID().uuidString
        app.connectionStatus = .failed("探测失败")
        return app
    }

    func testReconnectUnassignedDraftRefreshesHostWithoutSelectingAWorkspace() async throws {
        let probe = expectation(description: "重连执行主机探测")
        let app = makeDisconnectedDraftHost { _, _, _ in probe.fulfill() }
        let project = makeProject(id: "available-after-reconnect")
        let client = MockSessionStoreClient(projects: [project], sessions: [])
        let runtimeRefresh = expectation(description: "重连刷新助手配置")
        client.runtimeConfigurationRefreshHandler = { runtimeRefresh.fulfill() }
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        let id = try XCTUnwrap(store.beginCompactDraftSession(defaults: makeIsolatedDraftDefaults()))
        let selection = store.lastSelectionCommit
        let input = ComposerDraftSnapshot(
            text: "重连后继续编辑", attachments: [.skill(name: "review", path: "/tmp/skills/review")],
            voiceDraftNeedsReview: false
        )
        store.saveComposerDraft(input, for: .session(id))
        store.setErrorMessage("主机暂不可用")
        XCTAssertTrue(store.isHostDisconnectedForSending)
        XCTAssertTrue(store.projects.isEmpty)

        await store.reconnectHostForCurrentDraft()
        await fulfillment(of: [probe, runtimeRefresh], timeout: 2, enforceOrder: true)

        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.projects.map(\.id), [project.id])
        XCTAssertEqual(store.lastSelectionCommit, selection)
        XCTAssertEqual(store.selectedSessionID, id)
        XCTAssertNil(store.selectedProjectID)
        XCTAssertEqual(store.selectedSendBlocker, .missingDraftWorkspace)
        XCTAssertEqual(store.composerDraft(for: .session(id)), input)
    }

    func testDraftReconnectPreflightCannotClearNewDraftErrorOrStartRefresh() async throws {
        let started = expectation(description: "旧草稿的重连探测已开始")
        let gate = InitialLibrarySleepGate()
        let app = makeDisconnectedDraftHost { _, _, _ in
            started.fulfill()
            await gate.wait(0)
        }
        let client = MockSessionStoreClient(projects: [], sessions: [], projectsHandler: {
            XCTFail("切换草稿后不应再由旧请求刷新工作区")
            return []
        })
        client.runtimeConfigurationRefreshHandler = { XCTFail("旧请求不应刷新新草稿的助手配置") }
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        let defaults = makeIsolatedDraftDefaults()
        let previous = try XCTUnwrap(store.beginCompactDraftSession(defaults: defaults))
        let reconnect = Task { await store.reconnectHostForCurrentDraft() }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(app.connectionStatus, .testing)

        // 同一主机上换一份草稿，单独检查 hostScope 无法发现这次切换。
        let next = store.beginCompactDraftSession(defaults: defaults)
        let selection = store.lastSelectionCommit
        store.setErrorMessage("新草稿的错误")
        await gate.release()
        await reconnect.value

        XCTAssertTrue(app.connectionStatus.isConnected, "探测本身应返回成功")
        XCTAssertNotNil(next)
        XCTAssertNotEqual(next, previous)
        XCTAssertEqual(store.selectedSessionID, next)
        XCTAssertEqual(store.lastSelectionCommit, selection)
        XCTAssertEqual(store.errorMessage, "新草稿的错误")
    }

    func testBeginCompactDraftSessionCreatesPendingWorkspaceDraftAndBindsDirectoryLater() async throws {
        let defaults = makeIsolatedDraftDefaults()
        let openedProject = AgentProject(id: "proj_draft_opened", name: "NewlyOpened", path: "/workspace/newly-opened")
        let refresh = InitialLibrarySleepGate()
        let workspace = AgentWorkspace(project: openedProject)
        let client = MockSessionStoreClient(
            projects: [], sessions: [], resolveResults: [workspace.path: .success(workspace)]
        )
        client.workspacePageHandler = { _, _ in
            await refresh.wait(0)
            return SessionsPage(sessions: [])
        }
        let store = SessionStore(
            appStore: makeConfiguredDraftAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() }
        )

        let draftID = try XCTUnwrap(
            store.beginCompactDraftSession(
                preferredProjectID: nil,
                preferredRuntimeProvider: "codex",
                defaults: defaults
            )
        )
        let draft = try XCTUnwrap(store.selectedSession)
        XCTAssertEqual(draft.id, draftID)
        XCTAssertTrue(draft.isLocalDraft)
        XCTAssertTrue(draft.projectID.isEmpty)
        XCTAssertNil(store.selectedProjectID)
        XCTAssertFalse(store.localDraftHasValidWorkspace(draft))
        XCTAssertEqual(store.selectedSendBlocker, .missingDraftWorkspace)
        XCTAssertFalse(store.canSendInSelectedSession)

        // 无目录草稿在发送与目标发送入口均被拦截，不会发起服务端创建。
        let sentPlain = await store.sendTurn(CodexAppServerTurnPayload(prompt: "没有目录的消息"))
        XCTAssertFalse(sentPlain)
        let sentGoal = await store.startGoalTurn(
            payload: CodexAppServerTurnPayload(prompt: "没有目录的目标"),
            objective: "完成检查"
        )
        XCTAssertFalse(sentGoal)
        XCTAssertTrue(client.createPayloads.isEmpty)

        let scope = ComposerDraftScopeKey.session(draftID)
        let input = ComposerDraftSnapshot(
            text: "先填好输入，再打开目录",
            attachments: [.skill(name: "swift-review", path: "/tmp/skills/swift-review")],
            voiceDraftNeedsReview: false
        )
        store.saveComposerDraft(input, for: scope)
        let presenter = OpenWorkspaceSheetPresenter()
        presenter.present(draftSessionID: draftID)
        let presentation = try XCTUnwrap(presenter.presentation)
        presentation.model.attach(sessionStore: store)
        let opening = Task {
            await presentation.model.open(
                path: workspace.path, draftSessionID: presentation.draftSessionID, draftDefaults: defaults
            )
        }
        await refresh.waitUntilStarted()
        XCTAssertTrue(presentation.model.isOpenCommitted)
        XCTAssertEqual(store.lastSelectionCommit?.sessionID, draftID)
        XCTAssertEqual(store.selectedSessionID, draftID)
        XCTAssertEqual(store.selectedSession?.projectID, openedProject.id)
        XCTAssertEqual(store.composerDraft(for: scope), input)
        await refresh.release()
        let openedID = await opening.value
        XCTAssertEqual(openedID, openedProject.id)
        XCTAssertEqual(store.composerDraft(for: scope), input)
        XCTAssertEqual(defaults.string(forKey: NewSessionTargetPreferences.lastWorkspaceIDKey), openedProject.id)
        let boundDraft = try XCTUnwrap(store.selectedSession)
        XCTAssertEqual(boundDraft.id, draftID)
        XCTAssertEqual(boundDraft.projectID, openedProject.id)
        XCTAssertEqual(boundDraft.dir, openedProject.path)
        XCTAssertTrue(store.localDraftHasValidWorkspace(boundDraft))
        XCTAssertNil(store.selectedSendBlocker)
        XCTAssertTrue(store.canSendInSelectedSession)
    }

    func testUpdateLocalDraftSessionSwitchesProjectAndRuntimeInPlaceWithoutLosingComposerDraft() async throws {
        let defaults = makeIsolatedDraftDefaults()
        let projectA = AgentProject(id: "proj_switch_a", name: "RepoA", path: "/workspace/repo-a")
        let projectB = AgentProject(id: "proj_switch_b", name: "RepoB", path: "/workspace/repo-b")
        let client = MockSessionStoreClient(projects: [projectA, projectB], sessions: [])
        let store = SessionStore(
            appStore: makeConfiguredDraftAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() }
        )
        await store.refreshAll(autoAttach: false)

        let draftID = try XCTUnwrap(
            store.beginCompactDraftSession(
                preferredProjectID: projectA.id,
                preferredRuntimeProvider: "codex",
                defaults: defaults
            )
        )
        let draftScope = ComposerDraftScopeKey.session(draftID)
        let savedDraft = ComposerDraftSnapshot(
            text: "请帮我重构登录流程并保留所有单测",
            attachments: [.skill(name: "swift-review", path: "/tmp/skills/swift-review")],
            voiceDraftNeedsReview: false
        )
        store.saveComposerDraft(savedDraft, for: draftScope)

        let switchedProject = store.updateLocalDraftSession(
            sessionID: draftID,
            projectID: projectB.id,
            runtimeProvider: nil,
            defaults: defaults
        )
        XCTAssertTrue(switchedProject)
        XCTAssertEqual(store.selectedSessionID, draftID, "切项目必须原地更新草稿，不更换 sessionID")
        XCTAssertEqual(store.selectedSession?.projectID, projectB.id)
        XCTAssertEqual(store.selectedSession?.project, projectB.name)
        XCTAssertEqual(store.selectedSession?.dir, projectB.path)
        XCTAssertEqual(store.selectedProjectID, projectB.id)
        XCTAssertEqual(store.composerDraft(for: draftScope), savedDraft, "切项目后草稿文字与附件不能丢失")

        let switchedRuntime = store.updateLocalDraftSession(
            sessionID: draftID,
            projectID: nil,
            runtimeProvider: "claude",
            defaults: defaults
        )
        XCTAssertTrue(switchedRuntime)
        XCTAssertEqual(store.selectedSessionID, draftID)
        XCTAssertEqual(store.selectedSession?.runtimeProvider, "claude")
        XCTAssertEqual(store.runtimeProviderForTurn(session: store.selectedSession), "claude")
        XCTAssertEqual(store.composerDraft(for: draftScope), savedDraft, "切助手后草稿文字与附件不能丢失")
        XCTAssertEqual(defaults.string(forKey: NewSessionTargetPreferences.lastWorkspaceIDKey), projectB.id)
        XCTAssertEqual(defaults.string(forKey: NewSessionTargetPreferences.lastRuntimeIDKey), "claude")
    }

    func testLocalDraftLocksProjectAndRuntimeBeforeModelLookupForPlainAndGoalSends() async throws {
        for startsGoal in [false, true] {
            let defaults = makeIsolatedDraftDefaults()
            let original = makeProject(id: "draft-locked-original")
            let other = makeProject(id: "draft-locked-other")
            let gate = TurnSubmissionClientGate()
            let client = TurnSubmissionGateClient(projects: [original, other], sessions: [], gate: gate)
            let store = SessionStore(
                appStore: makeConfiguredDraftAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
            )
            await store.refreshAll(autoAttach: false)
            let draftID = try XCTUnwrap(store.beginCompactDraftSession(
                preferredProjectID: original.id, preferredRuntimeProvider: "codex", defaults: defaults
            ))
            let sending = Task {
                let payload = CodexAppServerTurnPayload(prompt: "保持原目标")
                if startsGoal {
                    return await store.startGoalTurn(payload: payload, objective: "保持原目标")
                }
                return await store.sendTurn(payload)
            }
            await gate.waitForModelRequest()
            XCTAssertTrue(store.selectedSession?.isLocalDraft == true)
            XCTAssertTrue(store.isAwaitingSessionCreation(store.selectedSession))
            XCTAssertFalse(store.canSendInSelectedSession)
            XCTAssertFalse(store.updateLocalDraftSession(sessionID: draftID, projectID: other.id, defaults: defaults))
            XCTAssertFalse(store.updateLocalDraftSession(sessionID: draftID, runtimeProvider: "claude", defaults: defaults))
            XCTAssertEqual(store.selectedProjectID, original.id)
            XCTAssertEqual(defaults.string(forKey: NewSessionTargetPreferences.lastWorkspaceIDKey), original.id)
            XCTAssertEqual(defaults.string(forKey: NewSessionTargetPreferences.lastRuntimeIDKey), "codex")
            await gate.resolveModels([])
            await gate.waitForCreateRequestCount(1)
            let requests = await gate.createRequests()
            XCTAssertEqual(requests.first?.projectID, original.id)
            await gate.resolveCreate(.failure(URLError(.timedOut)))
            let accepted = await sending.value
            XCTAssertFalse(accepted)
            XCTAssertFalse(store.isAwaitingSessionCreation(store.selectedSession))
            XCTAssertTrue(store.updateLocalDraftSession(
                sessionID: draftID, projectID: other.id, runtimeProvider: "claude", defaults: defaults
            ))
        }
    }

    func testPiRetryAfterUnconfirmedStartKeepsMessageIdentity() async throws {
        let project = makeProject(id: "pi-retry")
        let session = makeSession(
            id: "pi-thread", projectID: project.id, title: "Pi", status: "history",
            source: "pi", runtimeProvider: "pi", resumeID: "pi-thread"
        )
        var page = HistoryMessagesPage(messages: [])
        page.piBranchID = "leaf:abc"
        let client = MockSessionStoreClient(
            projects: [project], sessions: [session],
            createSessionResults: Array(repeating: .failure(URLError(.timedOut)), count: 4),
            historyPages: [session.id: page]
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        await store.refreshAll(autoAttach: false)
        await store.selectSession(session)
        var options = CodexAppServerTurnOptions.default
        options.runtimeProvider = "pi"
        ComposerPermissionMode.fullAccess.apply(to: &options)
        let payload = CodexAppServerTurnPayload(prompt: "继续", options: options)
        _ = await store.sendTurn(payload)
        let failed = try XCTUnwrap(store.conversationStore.messages(for: session.id).first { $0.sendStatus == .failed })
        let id = try XCTUnwrap(failed.clientMessageID)
        _ = await store.retryFailedUserMessage(failed)
        XCTAssertEqual(client.createPayloads.map(\.clientMessageID), [id, id])
        XCTAssertEqual(client.createPayloads.map(\.turnOptions.piBranchID), ["leaf:abc", "leaf:abc"])
        let retry = try XCTUnwrap(store.conversationStore.messages(for: session.id).first { $0.sendStatus == .failed })
        store.permissionTurnRetryRequirementsByClientMessageID[id] = PendingPermissionTurnBoundary(
            sessionID: session.id, clientMessageID: id,
            permissionSelection: ComposerPermissionSelectionSnapshot(options: options, requiresNewTurn: true)
        )
        _ = await store.retryFailedUserMessage(retry)
        XCTAssertEqual(client.createPayloads.map(\.clientMessageID), [id, id, id])
        XCTAssertEqual(client.createPayloads.last?.turnOptions.piBranchID, "leaf:abc")
        XCTAssertEqual(store.conversationStore.messages(for: session.id).filter { $0.role == .user }.count, 1)
        _ = await store.sendTurn(payload)
        XCTAssertEqual(client.createPayloads.count, 4)
        XCTAssertNotEqual(client.createPayloads.last?.clientMessageID, id)
    }

    func testRetryFailedMessageOnlySubmitsOnceUntilAnotherFailure() async throws {
        let project = makeProject(id: "retry-once")
        let session = makeSession(
            id: "history", projectID: project.id, title: "重试", status: "history", source: "codex"
        )
        let delayed = DelayedCreateSessionClient(projects: [project], sessions: [session])
        let next = MockSessionStoreClient(projects: [project], sessions: [session], messagesResult: [])
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: {
                if delayed.createPayloads.isEmpty { return delayed }
                return next
            },
            webSocketFactory: { MockWebSocketClient() }
        )
        await store.refreshAll(autoAttach: false)
        await store.refreshSessionLibraryIndex()
        await store.selectSession(session)
        let conversation = store.conversationStore
        conversation.appendLocalUser(
            "重试", sessionID: session.id, clientMessageID: "original", sendStatus: .failed, userDelivery: .guided
        )
        XCTAssertTrue(conversation.bindTurnID("previous", clientMessageID: "original", sessionID: session.id))
        conversation.updateTurnLifecycle(
            .completed,
            metadata: AgentEventMetadata(
                seq: 1, sessionID: session.id, turnID: "previous", itemID: nil,
                messageID: nil, clientMessageID: nil, revision: nil, createdAt: nil
            ),
            fallbackSessionID: session.id
        )
        let failed = try XCTUnwrap(conversation.messages(for: session.id).first)
        XCTAssertEqual(failed.turnLifecycle, .completed)

        let first = Task { await store.retryFailedUserMessage(failed) }
        await delayed.waitForCreateRequestCount(1)
        // 两个入口都可能持有点击前的失败快照，此时第一笔请求还没有返回。
        let duplicate = await store.retryFailedUserMessage(failed)
        XCTAssertFalse(duplicate)
        XCTAssertTrue(next.createPayloads.isEmpty)
        XCTAssertEqual(delayed.createPayloads.first?.clientMessageID, "original")
        XCTAssertEqual(conversation.messages(for: session.id).map(\.sendStatus), [.sending])
        let pending = try XCTUnwrap(conversation.messages(for: session.id).first)
        XCTAssertNil(pending.turnID)
        XCTAssertNil(pending.turnLifecycle)
        XCTAssertNil(pending.userDelivery)

        delayed.resolveCreate(with: .failure(URLError(.timedOut)))
        let accepted = await first.value
        XCTAssertFalse(accepted)
        let failedAgain = try XCTUnwrap(conversation.messages(for: session.id).first)
        XCTAssertEqual(failedAgain.sendStatus, .failed)
        let staleTap = await store.retryFailedUserMessage(failed)
        XCTAssertFalse(staleTap)
        XCTAssertTrue(next.createPayloads.isEmpty)
        next.createSessionResults = [.success(try makeCreateSessionResponse(session: session))]
        let recovered = await store.retryFailedUserMessage(failedAgain)
        XCTAssertTrue(recovered)
        let afterSuccess = await store.retryFailedUserMessage(failedAgain)
        XCTAssertFalse(afterSuccess)
        XCTAssertEqual(next.createPayloads.count, 1)
        XCTAssertTrue(conversation.bindTurnID("new", clientMessageID: "original", sessionID: session.id))
        conversation.completeMessage(
            AgentMessage(
                id: "new-user", sessionID: session.id, clientMessageID: "original", turnID: "new",
                itemID: "user", role: .user, content: "重试", createdAt: Date(), revision: 1, sendStatus: .confirmed
            ),
            metadata: AgentEventMetadata(
                seq: 2, sessionID: session.id, turnID: "new", itemID: "user", messageID: nil,
                clientMessageID: "original", revision: 1, createdAt: nil
            ),
            fallbackSessionID: session.id
        )
        let messages = conversation.messages(for: session.id)
        XCTAssertEqual(messages.map(\.id), [failed.id])
        XCTAssertEqual(messages.first?.turnID, "new")
        XCTAssertEqual(messages.first?.sendStatus, .confirmed)
    }

    func testRetryDuringModelLookupIsPerMessageAndIgnoresOldButtons() async throws {
        let project = makeProject(id: "retry-model")
        let running = makeSession(
            id: "running", projectID: project.id, title: "重试", status: "running",
            source: "codex", activeTurnID: "active"
        )
        let gate = TurnSubmissionClientGate()
        let client = TurnSubmissionGateClient(projects: [project], sessions: [running], gate: gate)
        let conversation = ConversationStore()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: conversation, logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        conversation.appendLocalUser("相同内容", sessionID: running.id, clientMessageID: "tracked", sendStatus: .failed)
        conversation.appendLocalUser("相同内容", sessionID: running.id, clientMessageID: nil, sendStatus: .failed)
        let tracked = try XCTUnwrap(conversation.messages(for: running.id).first)
        let legacy = try XCTUnwrap(conversation.messages(for: running.id).last)
        let first = Task { await store.retryFailedUserMessage(tracked) }
        await gate.waitForModelRequest()
        let repeated = Task { await store.retryFailedUserMessage(tracked) }
        let other = Task { await store.retryFailedUserMessage(legacy) }
        await gate.resolveModels([])
        let results = await [first.value, repeated.value, other.value]
        XCTAssertEqual(results, [true, false, true])
        let oldButton = await store.retryFailedUserMessage(legacy)
        XCTAssertFalse(oldButton)
        XCTAssertEqual(store.selectedQueuedTurns.count, 2)
        XCTAssertEqual(store.selectedQueuedTurns.filter { $0.clientMessageID == "tracked" }.count, 1)
        XCTAssertFalse(conversation.messages(for: running.id).contains { $0.sendStatus == .failed })
    }

    func testLegacyMessageRetryTimeoutLeavesOneRetryableMessage() async throws {
        let project = makeProject(id: "retry-legacy")
        let session = makeSession(
            id: "legacy", projectID: project.id, title: "重试", status: "history", source: "codex"
        )
        let client = MockSessionStoreClient(
            projects: [project], sessions: [session],
            createSessionResults: [.failure(URLError(.timedOut)), .success(try makeCreateSessionResponse(session: session))],
            messagesResult: []
        )
        let conversation = ConversationStore()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: conversation, logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        await store.refreshAll(autoAttach: false)
        await store.refreshSessionLibraryIndex()
        await store.selectSession(session)
        conversation.appendLocalUser("旧消息", sessionID: session.id, clientMessageID: nil, sendStatus: .failed)
        let legacy = try XCTUnwrap(conversation.messages(for: session.id).first { $0.sendStatus == .failed })
        let timedOut = await store.retryFailedUserMessage(legacy)
        XCTAssertFalse(timedOut)
        let stale = await store.retryFailedUserMessage(legacy)
        XCTAssertFalse(stale)
        XCTAssertEqual(client.createPayloads.count, 1)
        XCTAssertEqual(conversation.messages(for: session.id).map(\.sendStatus), [.failed])
        let replacement = try XCTUnwrap(conversation.messages(for: session.id).first)
        XCTAssertNotNil(replacement.clientMessageID)
        let recovered = await store.retryFailedUserMessage(replacement)
        XCTAssertTrue(recovered)
        XCTAssertEqual(client.createPayloads.map(\.clientMessageID), [replacement.clientMessageID, replacement.clientMessageID])
    }

    func testRetrySwitchingToQueueDuringModelLookupUpdatesOriginalRow() async throws {
        let project = makeProject(id: "retry-queue")
        let session = makeSession(
            id: "waiting", projectID: project.id, title: "重试", status: "history", source: "codex"
        )
        let gate = TurnSubmissionClientGate()
        let client = TurnSubmissionGateClient(projects: [project], sessions: [session], gate: gate)
        let conversation = ConversationStore()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: conversation, logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        await store.refreshAll(autoAttach: false)
        await store.refreshSessionLibraryIndex()
        store.takeOverSession(session)
        await store.selectSession(session)
        conversation.appendLocalUser("重试入队", sessionID: session.id, clientMessageID: "retry", sendStatus: .failed)
        let failed = try XCTUnwrap(conversation.messages(for: session.id).first)
        let first = Task { await store.retryFailedUserMessage(failed) }
        await gate.waitForModelRequest()
        store.queuedTurnAwaitingStartSessionIDs.insert(session.id)
        await gate.resolveModels([])
        let accepted = await first.value
        XCTAssertTrue(accepted)
        XCTAssertEqual(conversation.messages(for: session.id).map(\.sendStatus), [.local])
        let duplicate = await store.retryFailedUserMessage(failed)
        XCTAssertFalse(duplicate)
        XCTAssertEqual(store.queuedTurns(sessionID: session.id).map(\.clientMessageID), ["retry"])
    }

    func testPiFirstTurnRetryResumesCreatedThreadWithOriginalMessageID() async throws {
        enum Scenario { case lostACK, rejected, matchingStart, unrelatedStart }
        for scenario in [Scenario.lostACK, .rejected, .matchingStart, .unrelatedStart] {
            let project = AgentProject(id: "pi-first-turn", name: "Pi", path: "/workspace/pi-first-turn")
            let pool = FakeCodexAppServerTransportPool()
            let config = makeDirectAppServerConfig(project: project, channels: [
                CodexAppServerChannelMetadata(
                    id: "pi", runtimeID: "pi", title: "Pi", provider: "pi", type: "pi_bridge",
                    protocolName: nil, gatewayWSURL: "ws://localhost/api/app-server/ws?runtime=pi",
                    gatewayAvailable: true, managed: false, experimental: nil, lifecycle: nil, bridge: nil,
                    methods: ["initialize", "initialized", "thread/start", "thread/resume", "turn/start", "thread/turns/list"],
                    capabilities: nil
                )
            ])
            let runtime = CodexAppServerSessionRuntime(
                endpoint: "http://localhost:8787", token: "test-token", runtimeProvider: "pi",
                transportFactory: { pool.make() }, gatewayDefaults: makeIsolatedDraftDefaults(),
                configProvider: { config }
            )
            let client = CodexAppServerSessionAPIClient(runtime: runtime)
            let store = SessionStore(
                appStore: makeConfiguredDraftAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
            )
            store.appServerModelOptions = [.init(id: "draft-model", runtimeProvider: "pi", isDefault: true)]
            await store.startNewSession(in: project, runtimeProvider: "pi")
            let draftID = try XCTUnwrap(store.selectedSessionID)
            var options = CodexAppServerTurnOptions.default
            options.runtimeProvider = "pi"
            options.model = "draft-model"
            ComposerPermissionMode.fullAccess.apply(to: &options)
            let payload = CodexAppServerTurnPayload(prompt: "执行一次", options: options)
            let sending = Task { await store.sendTurn(payload) }
            let first = try await waitForFakeAppServerTransport(in: pool, index: 0)
            let initialize = try await waitForFakeAppServerRequest(first, method: "initialize")
            transportResponse(first, id: initialize.id, result: #"{"userAgent":"fake-pi","platformFamily":"macos"}"#)
            let start = try await waitForFakeAppServerRequest(first, method: "thread/start")
            XCTAssertEqual(start.params?["cwd"]?.stringValue, project.path)
            let threadID = "pi-created"
            let thread = appServerThreadJSON(id: threadID, cwd: project.path, source: "cli", updatedAt: 1_780_500_000)
            transportResponse(first, id: start.id, result: #"{"thread":\#(thread)}"#)
            let turn = try await waitForFakeAppServerRequest(first, method: "turn/start")
            let id = try XCTUnwrap(turn.params?["clientUserMessageId"]?.stringValue)
            XCTAssertEqual(turn.params?["threadId"]?.stringValue, threadID)
            XCTAssertEqual(turn.params?["piBranchId"]?.stringValue, "root")
            XCTAssertNil(turn.params?["model"], "模型由 Pi 决定，手机不得覆盖会话选择")
            await runtime.handle(try decodeAppServerNotification(#"""
            {"method":"_mimi/pi/modelChanged","params":{"threadId":"\#(threadID)",
            "piModel":{"id":"session-model","source":"live","name":"Session Model","provider":"test"}}}
            """#))
            let lostACK = scenario != .rejected
            if scenario == .matchingStart || scenario == .unrelatedStart {
                let sender = scenario == .matchingStart ? id : "another-client"
                await runtime.handle(try decodeAppServerNotification(#"""
                {"method":"turn/started","params":{"threadId":"\#(threadID)","clientUserMessageId":"\#(sender)",
                "turn":{"id":"live","status":"inProgress","items":[]}}}
                """#))
            }
            if lostACK {
                first.failReceive(URLError(.networkConnectionLost))
            } else {
                transportErrorResponse(first, id: turn.id, code: -32602, message: "Pi configuration rejected")
            }
            let accepted = await sending.value
            XCTAssertEqual(store.selectedSession?.resumeID, threadID)
            XCTAssertEqual(store.selectedSession?.piModel?.id, "session-model")
            XCTAssertNil(store.sessionsByID[draftID])
            if scenario == .matchingStart {
                XCTAssertTrue(accepted, "匹配的 started 已证明首条消息送达，不能恢复到输入栏")
                XCTAssertNil(store.errorMessage)
                XCTAssertEqual(store.selectedSession?.activeTurnID, "live")
                XCTAssertEqual(store.conversationStore.messages(for: threadID).map(\.sendStatus), [.sent])
                continue
            }
            XCTAssertFalse(accepted)
            XCTAssertNotNil(store.errorMessage)
            let failed = try XCTUnwrap(store.conversationStore.messages(for: threadID).first { $0.sendStatus == .failed })
            XCTAssertEqual(failed.clientMessageID, id)
            XCTAssertEqual(failed.turnPayload?.input, payload.input)
            if scenario == .unrelatedStart { continue }
            XCTAssertFalse(store.selectedSession?.isRunning == true)

            let offset = lostACK ? 0 : await first.sentMessages().count
            let retry = Task { await store.retryFailedUserMessage(failed) }
            let transport = try await waitForFakeAppServerTransport(in: pool, index: lostACK ? 1 : 0)
            if lostACK {
                let reconnect = try await waitForFakeAppServerRequest(transport, method: "initialize")
                transportResponse(transport, id: reconnect.id, result: #"{"userAgent":"fake-pi","platformFamily":"macos"}"#)
            }
            let resume = try await waitForFakeAppServerRequest(transport, method: "thread/resume", after: offset)
            XCTAssertEqual(resume.params?["threadId"]?.stringValue, threadID)
            XCTAssertEqual(resume.params?["cwd"]?.stringValue, project.path)
            transportResponse(transport, id: resume.id, result: #"{"thread":\#(thread)}"#)
            let retried = try await waitForFakeAppServerRequest(transport, method: "turn/start", after: offset)
            XCTAssertEqual(retried.params?["threadId"]?.stringValue, threadID)
            XCTAssertEqual(retried.params?["clientUserMessageId"]?.stringValue, id)
            XCTAssertEqual(retried.params?["input"], turn.params?["input"])
            let status = lostACK ? "completed" : "inProgress"
            transportResponse(transport, id: retried.id, result: #"{"turn":{"id":"original-turn","status":"\#(status)"}}"#)
            let history = try await waitForFakeAppServerRequest(transport, method: "thread/turns/list", after: offset)
            transportResponse(transport, id: history.id, result: #"""
            {"data":[{"id":"original-turn","status":"\#(status)","itemsView":"full","items":[
                {"type":"userMessage","id":"user-1","clientId":"\#(id)","content":[{"type":"text","text":"执行一次"}]}
            ]}],"nextCursor":null}
            """#)
            let succeeded = await retry.value
            XCTAssertTrue(succeeded)
            XCTAssertEqual(store.selectedSession?.isRunning, !lostACK)
            let users = store.conversationStore.messages(for: threadID).filter { $0.role == .user }
            XCTAssertEqual(users.map(\.clientMessageID), [id])
            XCTAssertEqual(users.first?.sendStatus, .confirmed)
            let writes = await transport.sentMessages().dropFirst(offset)
                .compactMap { try? decodeAppServerRequest($0).method }
                .filter { ["thread/start", "thread/resume", "turn/start"].contains($0) }
            XCTAssertEqual(writes, ["thread/resume", "turn/start"])
        }
    }

    func testPiDraftRetryAfterThreadStartFailureCanStillCreateAndRejectsStaleRetry() async throws {
        let project = makeProject(id: "pi-draft")
        let created = makeSession(
            id: "new-pi", projectID: project.id, title: "Pi", status: "running",
            source: "pi", runtimeProvider: "pi", resumeID: "new-pi"
        )
        let client = MockSessionStoreClient(
            projects: [project], sessions: [], createSessionResults: [
                .failure(URLError(.cannotConnectToHost)), .success(try makeCreateSessionResponse(session: created))
            ]
        )
        let store = SessionStore(
            appStore: makeConfiguredDraftAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        await store.startNewSession(in: project, runtimeProvider: "pi")
        let draftID = try XCTUnwrap(store.selectedSessionID)
        var options = CodexAppServerTurnOptions.default
        options.runtimeProvider = "pi"
        ComposerPermissionMode.fullAccess.apply(to: &options)
        _ = await store.sendTurn(.init(prompt: "首条消息", options: options))
        XCTAssertTrue(store.selectedSession?.isLocalDraft == true)
        let failed = try XCTUnwrap(store.conversationStore.messages(for: draftID).first { $0.sendStatus == .failed })
        let id = try XCTUnwrap(failed.clientMessageID)
        let retried = await store.retryFailedUserMessage(failed)
        XCTAssertTrue(retried)
        XCTAssertEqual(client.createPayloads.map(\.resumeID), ["", ""])
        XCTAssertEqual(client.createPayloads.map(\.clientMessageID), [id, id])
        XCTAssertEqual(store.selectedSessionID, created.id)
        await store.startNewSession(in: makeProject(id: "other-project"), runtimeProvider: "pi")
        let stale = await store.retryFailedUserMessage(failed)
        XCTAssertFalse(stale)
        XCTAssertEqual(client.createPayloads.count, 2)
    }

    func testFailedFirstSendKeepsDraftReconnectGuidanceUntilRetry() async throws {
        let project = makeProject(id: "draft-recovery")
        let created = makeSession(
            id: "remote-recovered", projectID: project.id, title: "重试首发", status: "running", source: "codex"
        )
        let client = MockSessionStoreClient(
            projects: [project], sessions: [],
            createSessionResults: [
                .failure(URLError(.networkConnectionLost)),
                .success(try makeCreateSessionResponse(session: created)),
            ]
        )
        let appStore = makeConfiguredDraftAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
            networkPathStatusSource: TestNetworkPathStatusSource(initialStatus: .satisfied)
        )
        await store.refreshAll(autoAttach: false)
        let draftID = try XCTUnwrap(store.beginCompactDraftSession(
            preferredProjectID: project.id, preferredRuntimeProvider: "codex", defaults: makeIsolatedDraftDefaults()
        ))
        let accepted = await store.sendTurn(CodexAppServerTurnPayload(prompt: "重试首发"))
        XCTAssertFalse(accepted)
        let failed = try XCTUnwrap(store.conversationStore.messages(for: draftID).first { $0.sendStatus == .failed })
        XCTAssertTrue(store.selectedSession?.isLocalDraft == true)
        appStore.connectionStatus = .failed("connection refused")
        XCTAssertFalse(store.isNetworkUnavailable)
        guard case .hostDisconnected = store.selectedSendBlocker else { return XCTFail("应显示断连说明") }
        for embedsMenu in [false, true] {
            XCTAssertTrue(ConversationTimelineView.showsDraftGuidanceAfterMessages(
                blocker: store.selectedSendBlocker, headerEmbedsTargetMenu: embedsMenu
            ))
        }
        let blocked = await store.retryFailedUserMessage(failed)
        XCTAssertFalse(blocked)
        XCTAssertEqual(client.createPayloads.count, 1)
        appStore.connectionStatus = .connected("LAN")
        XCTAssertTrue(store.canSendInSelectedSession)
        XCTAssertFalse(ConversationTimelineView.showsDraftGuidanceAfterMessages(
            blocker: store.selectedSendBlocker, headerEmbedsTargetMenu: true
        ))
        let retried = await store.retryFailedUserMessage(failed)
        XCTAssertTrue(retried)
        XCTAssertEqual(client.createPayloads.count, 2)
        XCTAssertEqual(store.selectedSessionID, created.id)
    }

    func testUpdateLocalDraftSessionLocksAfterConversionViaSendTurnAndStartGoalTurn() async throws {
        let defaults = makeIsolatedDraftDefaults()
        let projectA = AgentProject(id: "proj_lock_a", name: "LockA", path: "/workspace/lock-a")
        let projectB = AgentProject(id: "proj_lock_b", name: "LockB", path: "/workspace/lock-b")
        let convertedPlain = makeSession(
            id: "sess_converted_plain",
            projectID: projectA.id,
            title: "首条普通消息",
            status: "running",
            source: "codex"
        )
        let convertedGoal = makeSession(
            id: "sess_converted_goal",
            projectID: projectA.id,
            title: "首条目标消息",
            status: "running",
            source: "codex"
        )
        let client = MockSessionStoreClient(
            projects: [projectA, projectB],
            sessions: [],
            createSessionResults: [
                .success(try makeCreateSessionResponse(session: convertedPlain)),
                .success(try makeCreateSessionResponse(session: convertedGoal)),
            ]
        )
        let store = SessionStore(
            appStore: makeConfiguredDraftAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() }
        )
        await store.refreshAll(autoAttach: false)

        // 1. 普通首条消息发送后自动锁定。
        let draftID1 = try XCTUnwrap(
            store.beginCompactDraftSession(
                preferredProjectID: projectA.id,
                preferredRuntimeProvider: "codex",
                defaults: defaults
            )
        )
        let didSendPlain = await store.sendTurn(CodexAppServerTurnPayload(prompt: "首条普通消息"))
        XCTAssertTrue(didSendPlain)
        XCTAssertEqual(store.selectedSessionID, convertedPlain.id)
        XCTAssertFalse(store.selectedSession?.isLocalDraft == true)
        XCTAssertFalse(store.updateLocalDraftSession(sessionID: draftID1, projectID: projectB.id, runtimeProvider: "claude", defaults: defaults))
        XCTAssertFalse(store.updateLocalDraftSession(sessionID: convertedPlain.id, projectID: projectB.id, runtimeProvider: "claude", defaults: defaults))
        XCTAssertEqual(store.selectedSession?.projectID, projectA.id)

        // 2. 目标模式首条消息发送后同样自动锁定。
        let draftID2 = try XCTUnwrap(
            store.beginCompactDraftSession(
                preferredProjectID: projectA.id,
                preferredRuntimeProvider: "codex",
                defaults: defaults
            )
        )
        let didSendGoal = await store.startGoalTurn(
            payload: CodexAppServerTurnPayload(prompt: "首条目标消息"),
            objective: "完成验证"
        )
        XCTAssertTrue(didSendGoal)
        XCTAssertEqual(store.selectedSessionID, convertedGoal.id)
        XCTAssertFalse(store.updateLocalDraftSession(sessionID: draftID2, projectID: projectB.id, runtimeProvider: "claude", defaults: defaults))
        XCTAssertFalse(store.updateLocalDraftSession(sessionID: convertedGoal.id, projectID: projectB.id, runtimeProvider: "claude", defaults: defaults))
    }

    func testSendGateBlocksNoConfiguredHostDisconnectedOfflineAndUnavailableRuntime() async throws {
        let defaults = makeIsolatedDraftDefaults()

        // 1. 未配置任何电脑：允许进入草稿展示引导，但禁用发送。
        let unconfiguredStore = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            webSocketFactory: { MockWebSocketClient() }
        )
        XCTAssertTrue(unconfiguredStore.appStore.hasNoConfiguredHost)
        let unpairedDraftID = try XCTUnwrap(
            unconfiguredStore.beginCompactDraftSession(
                preferredProjectID: nil,
                preferredRuntimeProvider: nil,
                defaults: defaults
            )
        )
        XCTAssertEqual(unconfiguredStore.selectedSessionID, unpairedDraftID)
        XCTAssertEqual(unconfiguredStore.selectedSendBlocker, .noConfiguredHost)
        XCTAssertFalse(unconfiguredStore.canSendInSelectedSession)

        // 2. 已配对电脑：连接失败 / 离线 / 终止态均阻断发送，恢复后解锁。
        let project = AgentProject(id: "proj_gate", name: "GateRepo", path: "/workspace/gate-repo")
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [],
            runtimeChannelAvailability: [
                "codex": true,
                "claude": false,
                "agy": false,
                "deepseek": false,
            ]
        )
        client.runtimeChannelDiagnosticsHandler = {
            [
                "claude": RuntimeChannelDiagnostic(
                    provider: "claude",
                    status: "claude_signed_out",
                    cliVersion: nil,
                    minimumCLIVersion: nil,
                    lastProbeError: nil,
                    fix: nil
                ),
            ]
        }
        let appStore = makeConfiguredDraftAppStore()
        let pathSource = TestNetworkPathStatusSource(initialStatus: .satisfied)
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() },
            networkPathStatusSource: pathSource
        )
        await store.refreshAll(autoAttach: false)

        let draftID = try XCTUnwrap(
            store.beginCompactDraftSession(
                preferredProjectID: project.id,
                preferredRuntimeProvider: "codex",
                defaults: defaults
            )
        )
        XCTAssertNil(store.selectedSendBlocker)
        XCTAssertTrue(store.canSendInSelectedSession)

        // 主机连接失败阻断发送；预热窗口中不误报，预热结束后继续阻断。
        appStore.connectionStatus = .failed("connection refused")
        XCTAssertFalse(store.canSendInSelectedSession)
        if case .hostDisconnected = store.selectedSendBlocker {} else {
            XCTFail("连接失败应触发 hostDisconnected 阻断，实际为 \(String(describing: store.selectedSendBlocker))")
        }
        let blockedByDisconnect = await store.sendTurn(CodexAppServerTurnPayload(prompt: "断线消息"))
        XCTAssertFalse(blockedByDisconnect)
        XCTAssertTrue(client.createPayloads.isEmpty)

        let warmUpToken = store.beginConnectionWarmUp()
        XCTAssertTrue(store.isEstablishingConnection)
        XCTAssertTrue(store.canSendInSelectedSession, "连接预热窗口内不把瞬时探测失败当成终态断线")
        store.endConnectionWarmUp(warmUpToken)
        XCTAssertFalse(store.canSendInSelectedSession)

        appStore.connectionStatus = .connected("LAN")
        XCTAssertTrue(store.canSendInSelectedSession)

        // 设备离线阻断发送。
        store.networkReachabilityStatus = .unsatisfied
        XCTAssertFalse(store.canSendInSelectedSession)
        if case .hostDisconnected = store.selectedSendBlocker {} else {
            XCTFail("离线应触发 hostDisconnected 阻断")
        }
        store.networkReachabilityStatus = .satisfied
        XCTAssertTrue(store.canSendInSelectedSession)

        // 连接终止阻断发送。
        store.connectionTermination = .credentialsInvalid
        XCTAssertFalse(store.canSendInSelectedSession)
        store.connectionTermination = nil
        XCTAssertTrue(store.canSendInSelectedSession)

        // 3. 探测确认助手不可用时禁用发送并暴露可用替代助手；切回可用助手后立即恢复。
        let check = await store.checkRuntimeAvailability(
            expectedHostScope: appStore.activeHostScope,
            now: Date()
        )
        guard case .checked(let observation) = check else {
            return XCTFail("预期完成助手可用性探测")
        }
        let observed = store.runtimeAvailability(since: observation)
        XCTAssertEqual(observed["codex"], true)
        XCTAssertEqual(observed["claude"], false)

        XCTAssertTrue(
            store.updateLocalDraftSession(
                sessionID: draftID,
                projectID: nil,
                runtimeProvider: "claude",
                defaults: defaults
            )
        )
        XCTAssertFalse(store.canSendInSelectedSession)
        guard case .unavailableDraftRuntime(let provider, let message) = store.selectedSendBlocker else {
            return XCTFail("不可用助手应触发 unavailableDraftRuntime 阻断，实际为 \(String(describing: store.selectedSendBlocker))")
        }
        XCTAssertEqual(provider, "claude")
        XCTAssertEqual(
            message,
            L10n.format("ui.new_session_runtime_signed_out_hint", LocalDraftRuntimeAvailability.runtimeTitle(for: .claude))
        )
        let blockedByRuntime = await store.sendTurn(CodexAppServerTurnPayload(prompt: "发往不可用助手"))
        XCTAssertFalse(blockedByRuntime)
        XCTAssertTrue(client.createPayloads.isEmpty)

        let alternatives = LocalDraftRuntimeAvailability.alternativeAvailableChoices(
            sessionStore: store,
            excludingProvider: "claude",
            enabledRuntimes: Set(WorkspaceSessionRuntimeChoice.allCases),
            observedAvailability: observed
        )
        XCTAssertEqual(alternatives, [.codex])

        XCTAssertTrue(
            store.updateLocalDraftSession(
                sessionID: draftID,
                projectID: nil,
                runtimeProvider: "codex",
                defaults: defaults
            )
        )
        XCTAssertNil(store.selectedSendBlocker)
        XCTAssertTrue(store.canSendInSelectedSession)
    }

    func testSharedFormattingAndWorkspaceMenuTitleDisambiguation() {
        let project1 = AgentProject(id: "p1", name: "app", path: "/Users/alice/work/app")
        let project2 = AgentProject(id: "p2", name: "app", path: "/Users/alice/personal/app")
        let project3 = AgentProject(id: "p3", name: "unique", path: "/Users/alice/unique")

        XCTAssertEqual(LocalDraftRuntimeAvailability.compactWorkspacePath(project1.path), "~/work/app")
        XCTAssertEqual(LocalDraftRuntimeAvailability.compactWorkspacePath("/tmp/demo"), "/tmp/demo")
        XCTAssertEqual(
            LocalDraftRuntimeAvailability.workspaceMenuTitle(for: project1, in: [project1, project2, project3]),
            "app — work"
        )
        XCTAssertEqual(
            LocalDraftRuntimeAvailability.workspaceMenuTitle(for: project3, in: [project1, project2, project3]),
            "unique"
        )
        XCTAssertEqual(
            LocalDraftRuntimeAvailability.runtimeTitle(for: .claude),
            NewSessionSheet.runtimeTitle(for: .claude)
        )
        XCTAssertEqual(
            LocalDraftRuntimeAvailability.runtimeTitle(for: .deepseek),
            "DeepSeek"
        )
        XCTAssertEqual(
            L10n.formatTemplate(
                L10n.text("ui.switch_to_runtime", language: .english),
                arguments: ["Codex"]
            ),
            "Switch to Codex"
        )
        XCTAssertEqual(
            L10n.formatTemplate(
                L10n.text("ui.switch_to_runtime", language: .simplifiedChinese),
                arguments: ["Codex"]
            ),
            "切换至 Codex"
        )
    }

    @MainActor
    func testLocalDraftRuntimeCheckStateSettlesToIdleWhenCancelledOrStale() {
        let appStore = makeConfiguredDraftAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            webSocketFactory: { MockWebSocketClient() }
        )

        let request = NewSessionRuntimeCheckRequest(
            sessionStore: store,
            retryCount: 0,
            requiresOpenedWorkspace: false,
            requiresConnectedHost: true
        )
        XCTAssertTrue(request.canCheck)

        let checkingState = LocalDraftRuntimeCheckState.resolve(
            request: request,
            completedCheck: nil,
            sessionStore: store,
            enabledRuntimesRawValue: WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
        )
        XCTAssertTrue(checkingState.isChecking)

        let cancelledState = LocalDraftRuntimeCheckState.resolve(
            request: request,
            completedCheck: (request: request, result: .cancelledOrStale),
            sessionStore: store,
            enabledRuntimesRawValue: WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
        )
        XCTAssertEqual(cancelledState, LocalDraftRuntimeCheckState.idle)
        XCTAssertFalse(cancelledState.isChecking)
        XCTAssertFalse(cancelledState.didFailCheck)
    }
}

@MainActor
private func waitForSentGuidanceCount(_ expected: Int, socket: MockWebSocketClient) async throws {
    for _ in 0..<80 {
        if socket.sentGuidance.count == expected { return }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("guided 数量未在超时前变为 \(expected)，当前为 \(socket.sentGuidance.count)")
}

@MainActor
private func waitForMessageStatus(
    _ expected: MessageSendStatus,
    content: String,
    sessionID: SessionID,
    conversationStore: ConversationStore
) async throws {
    for _ in 0..<80 {
        if conversationStore.messages(for: sessionID).contains(where: {
            $0.content == content && $0.sendStatus == expected
        }) { return }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("消息 \(content) 未在超时前变为 \(expected)")
}

private actor TurnSubmissionClientGate {
    private var modelContinuations: [CheckedContinuation<[CodexAppServerModelOption], Never>] = []
    private var modelRequestWaiters: [CheckedContinuation<Void, Never>] = []
    private var didRequestModels = false
    private var recordedModelRequestCount = 0
    private var resolvedModels: [CodexAppServerModelOption]?
    private var createContinuations: [CheckedContinuation<CreateSessionResponse, Error>] = []
    private var createRequestWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var recordedCreateRequests: [CreateSessionRequest] = []

    func requestModels() async -> [CodexAppServerModelOption] {
        recordedModelRequestCount += 1
        didRequestModels = true
        modelRequestWaiters.forEach { $0.resume() }
        modelRequestWaiters.removeAll()
        if let resolvedModels { return resolvedModels }
        return await withCheckedContinuation { continuation in
            modelContinuations.append(continuation)
        }
    }

    func waitForModelRequest() async {
        guard !didRequestModels else { return }
        await withCheckedContinuation { continuation in
            modelRequestWaiters.append(continuation)
        }
    }

    func resolveModels(_ options: [CodexAppServerModelOption]) {
        resolvedModels = options
        modelContinuations.forEach { $0.resume(returning: options) }
        modelContinuations.removeAll()
    }

    func modelRequestCount() -> Int { recordedModelRequestCount }

    func requestCreate(_ request: CreateSessionRequest) async throws -> CreateSessionResponse {
        recordedCreateRequests.append(request)
        notifyCreateWaiters()
        return try await withCheckedThrowingContinuation { continuation in
            createContinuations.append(continuation)
            notifyCreateWaiters()
        }
    }

    func waitForCreateRequestCount(_ count: Int) async {
        guard createReadyCount >= count else {
            await withCheckedContinuation { continuation in
                createRequestWaiters.append((count, continuation))
            }
            return
        }
    }

    func resolveCreate(_ result: Result<CreateSessionResponse, Error>, at index: Int = 0) {
        switch result {
        case .success(let response):
            createContinuations[index].resume(returning: response)
        case .failure(let error):
            createContinuations[index].resume(throwing: error)
        }
    }

    func createRequests() -> [CreateSessionRequest] {
        recordedCreateRequests
    }

    func createRequestCount() -> Int {
        recordedCreateRequests.count
    }

    private var createReadyCount: Int {
        min(recordedCreateRequests.count, createContinuations.count)
    }

    private func notifyCreateWaiters() {
        var pending: [(Int, CheckedContinuation<Void, Never>)] = []
        for waiter in createRequestWaiters {
            if createReadyCount >= waiter.0 {
                waiter.1.resume()
            } else {
                pending.append(waiter)
            }
        }
        createRequestWaiters = pending
    }
}

private final class TurnSubmissionGateClient: SessionStoreAPIClient {
    let projectsResult: [AgentProject]
    let sessionsResult: [AgentSession]
    let gate: TurnSubmissionClientGate

    init(projects: [AgentProject], sessions: [AgentSession], gate: TurnSubmissionClientGate) {
        projectsResult = projects
        sessionsResult = sessions
        self.gate = gate
    }

    func projects() async throws -> [AgentProject] {
        projectsResult
    }

    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        sessionsResult
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw MockError.unimplemented
    }

    func modelOptions() async throws -> [CodexAppServerModelOption] {
        await gate.requestModels()
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        try await gate.requestCreate(payload)
    }

    func stopSession(id: String) async throws {
        throw MockError.unimplemented
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        []
    }
}
