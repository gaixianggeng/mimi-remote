import XCTest
@testable import MimiRemote

/// H01 接缝验收。
///
/// 目标不是验证原生协议本身（H02 起才实现），而是证明三件事：
/// 1. 原生通道可以并列接入，且 DeepSeek 分发不再依赖 Codex actor；
/// 2. 正式构建始终装配原生客户端，但是否启用仍由宿主 channel 决定；
/// 3. 单个 runtime 失败不拖垮其他 runtime，且骨架只显式失败、不伪装空成功。
@MainActor
final class HarnessNativeRoutingSeamTests: XCTestCase {

#if DEBUG
    func testFormalNativeHarnessFactoryDoesNotRequireTestLaunchArgument() {
        let appStore = makeIsolatedAppStore()
        let bundle = AppServerRuntimeBundle(
            endpoint: "http://127.0.0.1:8787", token: "fixture",
            harnessFactory: appStore.nativeHarnessFactory
        )
        XCTAssertTrue(bundle.harness is HarnessSessionAPIClient)
        XCTAssertNotNil(
            bundle.nativeClient(for: "deepseek"),
            "正式入口必须在没有 --test-native-harness 时装配原生客户端"
        )
    }

    func testSameHostReusesOneNativeHarnessClient() {
        let appStore = makeIsolatedAppStore()
        let first = appStore.runtimeBundle(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture"
        )
        let second = appStore.runtimeBundle(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture"
        )

        XCTAssertTrue(first === second)
        XCTAssertTrue(first.harness === second.harness)
    }

    /// 正式 factory 注入后 native 独占 deepseek，不能同时保留旧 Codex actor 作为
    /// 写失败后的自动回退。
    func testLiveFactoryBuildsNativeClientWithoutDeepSeekFallback() {
        let bundle = AppServerRuntimeBundle(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            harnessFactory: HarnessSessionAPIClient.liveFactory
        )

        XCTAssertTrue(bundle.harness is HarnessSessionAPIClient)
        XCTAssertThrowsError(
            try bundle.runtime(for: "deepseek"),
            "原生写路径启用后不得保留旧 deepseek 写回退"
        ) { error in
            XCTAssertEqual(error as? HarnessNativeUnavailableError, .routedNatively(runtimeProvider: "deepseek"))
        }
    }
#endif

    // MARK: - 硬绑定解除

    func testInjectedNativeClientDoesNotInstantiateDeepSeekCodexActor() {
        let bundle = makeBundle(harness: FakeHarnessSessionClient())
        XCTAssertThrowsError(
            try bundle.runtime(for: "deepseek"),
            "原生通道激活后不得再构造 deepseek Codex actor"
        ) { error in
            XCTAssertEqual(error as? HarnessNativeUnavailableError, .routedNatively(runtimeProvider: "deepseek"))
        }
        XCTAssertNotNil(bundle.nativeClient(for: "deepseek"))
        XCTAssertNil(bundle.nativeClient(for: "codex"), "原生通道只承接 deepseek")
        XCTAssertNil(bundle.nativeClient(for: "claude"), "原生通道只承接 deepseek")
    }

    func testRuntimeLookupForNativeProviderIsExplicitlyRejected() {
        let bundle = makeBundle(harness: FakeHarnessSessionClient())
        XCTAssertThrowsError(try bundle.runtime(for: "deepseek")) { error in
            XCTAssertEqual(
                error as? HarnessNativeUnavailableError,
                .routedNatively(runtimeProvider: "deepseek"),
                "原生通道激活后 runtime(for:) 不得回退到 Codex actor"
            )
        }
    }

    /// deepseek 的 app-server 翻译层已删除：即使没有注入原生客户端，也没有可回退的 actor，
    /// `runtime(for:)` 必须显式抛 `routedNatively`，绝不能静默落到 Codex actor 假装 native。
    func testDefaultBundleWithoutNativeClientStillRejectsDeepSeekActorLookup() throws {
        let bundle = makeBundle()
        XCTAssertNil(bundle.harness, "默认不注入原生客户端")
        XCTAssertNil(bundle.nativeClient(for: "deepseek"))
        XCTAssertThrowsError(try bundle.runtime(for: "deepseek")) { error in
            XCTAssertEqual(
                error as? HarnessNativeUnavailableError,
                .routedNatively(runtimeProvider: "deepseek"),
                "旧 app-server 桥接路径已删除，deepseek 必须显式失败而不是回退到 actor"
            )
        }
    }

    func testCodexAndClaudeStillResolveToCodexActorsWhenNativeInjected() throws {
        let bundle = makeBundle(harness: FakeHarnessSessionClient())
        XCTAssertTrue(try bundle.runtime(for: "codex") === bundle.codex)
        XCTAssertTrue(try bundle.runtime(for: "claude") === bundle.claude)
    }

    func testUnknownRuntimeIsStillRejectedWhenNativeInjected() {
        let bundle = makeBundle(harness: FakeHarnessSessionClient())
        XCTAssertThrowsError(try bundle.runtime(for: "not-a-runtime"))
    }

    func testHarnessOnlyConnectionProbeUsesNativeHealthWithoutAppServerFallback() async throws {
        let harness = FakeHarnessSessionClient()
        let appServer = HarnessProbeForbiddenTransport()
        let config = makeDirectAppServerConfig(
            project: makeProject(id: "harness-only"),
            gatewayAvailable: false,
            channels: [makeNativeChannel(enabled: true)]
        )

        try await AppStore.validateAvailableGateway(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            timeout: 1,
            config: config,
            transportFactory: { appServer },
            harnessFactory: { _, _ in harness }
        )

        XCTAssertEqual(harness.channelAvailableCallCount, 1)
        let successProbeAppServerConnects = await appServer.connectCallCount()
        XCTAssertEqual(successProbeAppServerConnects, 0, "Harness-only 探测不得打开 app-server")
    }

    func testNativeHealthFailureDoesNotRetryThroughAppServer() async throws {
        let harness = FakeHarnessSessionClient()
        harness.channelAvailableResult = .failure(HarnessTransportError.closed)
        let appServer = HarnessProbeForbiddenTransport()
        let config = makeDirectAppServerConfig(
            project: makeProject(id: "harness-offline"),
            gatewayAvailable: false,
            channels: [makeNativeChannel(enabled: true)]
        )

        do {
            try await AppStore.validateAvailableGateway(
                endpoint: "http://127.0.0.1:8787",
                token: "fixture",
                timeout: 1,
                config: config,
                transportFactory: { appServer },
                harnessFactory: { _, _ in harness }
            )
            XCTFail("原生健康探测失败必须显式失败")
        } catch {
            XCTAssertEqual(error as? HarnessTransportError, .closed)
        }
        XCTAssertEqual(harness.channelAvailableCallCount, 1)
        let failedProbeAppServerConnects = await appServer.connectCallCount()
        XCTAssertEqual(failedProbeAppServerConnects, 0, "失败后不得改投旧 app-server")
    }

    // MARK: - 分发不触碰 Codex 通道

    func testSessionListForNativeProviderNeverTouchesCodexTransport() async throws {
        let fake = FakeHarnessSessionClient()
        fake.sessionsPageResult = .success(SessionsPage(sessions: [
            makeSession(id: "native-a", runtime: "deepseek")
        ]))
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: fake
        ))

        let page = try await client.sessionsPage(
            projectID: nil,
            runtimeProvider: "deepseek",
            cursor: nil,
            limit: nil,
            consistency: .fastIndexed
        )

        XCTAssertEqual(page.sessions.map(\.id), ["native-a"])
        XCTAssertEqual(fake.sessionsPageCallCount, 1)
        let codexSent = await codexTransport.sentMessages()
        XCTAssertTrue(codexSent.isEmpty, "DeepSeek 分发不得触碰 Codex 通道")
    }

    func testNativeCreateSelectsModelAndQueuesPromptWithoutCodexFallback() async throws {
        let fake = FakeHarnessSessionClient()
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: fake
        ))
        let response = try await client.createSession(CreateSessionRequest(
            projectID: "seam",
            projectPath: "/tmp/seam",
            projectName: "Seam",
            prompt: "hello harness",
            turnOptions: CodexAppServerTurnOptions(
                runtimeProvider: "deepseek",
                model: "model-a",
                modelProvider: "provider-a",
                reasoningEffort: .high
            ),
            resumeID: "",
            clientMessageID: "request-create"
        ))

        XCTAssertEqual(fake.createdCWDs, ["/tmp/seam"])
        XCTAssertEqual(fake.selectedModels, [
            .init(sessionID: "created-fixture", provider: "provider-a", model: "model-a", effort: "high")
        ])
        XCTAssertEqual(response.session.id, "created-fixture")
        XCTAssertEqual(response.session.resumeID, "created-fixture")
        XCTAssertEqual(response.session.runtimeProvider, "deepseek")
        XCTAssertEqual(response.requiresQueuedInitialInput, true)
        let codexSent = await codexTransport.sentMessages()
        XCTAssertTrue(codexSent.isEmpty)
    }

    func testNativeResumeKeepsExistingSessionWithoutCreatingAnother() async throws {
        let fake = FakeHarnessSessionClient()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(harness: fake))

        let response = try await client.createSession(CreateSessionRequest(
            projectID: "seam",
            projectPath: "/tmp/seam",
            projectName: "Seam",
            prompt: "continue",
            turnOptions: CodexAppServerTurnOptions(runtimeProvider: "deepseek"),
            resumeID: "existing-session",
            clientMessageID: "request-resume"
        ))

        XCTAssertEqual(fake.createSessionCallCount, 0)
        XCTAssertEqual(response.session.id, "existing-session")
        XCTAssertEqual(response.session.resumeID, "existing-session")
        XCTAssertEqual(response.requiresQueuedInitialInput, true)
    }

    func testLegacyCachedNativeSessionUsesItsIDForResume() async {
        let project = AgentProject(id: "seam", name: "Seam", path: "/tmp/seam")
        let history = AgentSession(
            id: "existing-session",
            projectID: project.id,
            project: project.name,
            dir: project.path,
            title: "Existing",
            status: "history",
            source: "deepseek",
            runtimeProvider: "deepseek",
            resumeID: nil,
            createdAt: nil,
            updatedAt: nil
        )
        let client = MockSessionStoreClient(projects: [project], sessions: [history])
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [AgentWorkspace(project: project)]
        store.rebuildWorkspaceIndex()
        store.appServerModelOptions = [CodexAppServerModelOption(
            id: "model-a", provider: "provider-a", runtimeProvider: "deepseek"
        )]

        _ = await store.createSession(
            projectID: project.id,
            prompt: "continue",
            resume: history,
            runtimeProvider: "deepseek"
        )

        XCTAssertEqual(client.createPayloads.first?.resumeID, history.id)
    }

    func testNativeStopUsesHarnessWithoutCodexFallback() async throws {
        let fake = FakeHarnessSessionClient()
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: fake
        ))
        client.rememberRuntimeRoute("deepseek", forSessionID: "native-stop")

        try await client.stopSession(id: "native-stop")

        XCTAssertEqual(fake.cancelledSessionIDs, ["native-stop"])
        let codexSent = await codexTransport.sentMessages()
        XCTAssertTrue(codexSent.isEmpty)
    }

    func testHostSwitchShutsDownSharedHarnessRuntime() async {
        let fake = FakeHarnessSessionClient()
        let bundle = makeBundle(harness: fake)

        await bundle.shutdownForHostSwitch()

        XCTAssertEqual(fake.shutdownCallCount, 1, "主机切换必须终止原生 reader，不能遗留上一主机的连接")
    }

    func testNativeSessionListRejectsNonemptyProjectIDWithoutGlobalFallback() async {
        let rpc = FailingHarnessRPCTransport(error: HarnessTransportError.timedOut)
        let client = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: rpc
        )

        do {
            _ = try await client.sessionsPage(
                projectID: "project-must-not-be-dropped",
                cursor: nil,
                limit: nil,
                consistency: .fastIndexed
            )
            XCTFail("非空 projectID 不得静默退化成全局查询")
        } catch {
            XCTAssertEqual(
                error as? HarnessNativeUnavailableError,
                .unsupported(operation: "session/list(projectID)")
            )
        }
        XCTAssertEqual(rpc.callCount, 0, "拒绝必须发生在调用上游之前")
    }

    // MARK: - 单 runtime 失败隔离

    func testCodexSearchFailureStillReturnsNativeResults() async throws {
        let fake = FakeHarnessSessionClient()
        fake.searchResult = .success(ThreadSearchPage(results: [
            ThreadSearchResult(session: makeSession(id: "native-hit", runtime: "deepseek"), snippet: "native")
        ]))
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: fake
        ))

        let task = Task { try await client.searchSessions(query: "q", cursor: nil, limit: 50) }
        try await initialize(codexTransport)
        let codexSearch = try await waitForFakeAppServerRequest(codexTransport, method: "thread/search")
        transportErrorResponse(codexTransport, id: codexSearch.id, code: -32000, message: "Codex unavailable")

        let page = try await task.value
        XCTAssertEqual(page.sessions.map(\.id), ["native-hit"])
        XCTAssertEqual(page.unavailableRuntimeProviders, ["codex"])
        XCTAssertEqual(fake.searchCallCount, 1)
    }

    func testNativeSearchFailureKeepsCodexResults() async throws {
        let fake = FakeHarnessSessionClient()
        fake.searchResult = .failure(HarnessNativeUnavailableError.notImplemented(operation: "session/search"))
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: fake
        ))

        let task = Task { try await client.searchSessions(query: "q", cursor: nil, limit: 50) }
        try await initialize(codexTransport)
        let codexSearch = try await waitForFakeAppServerRequest(codexTransport, method: "thread/search")
        transportResponse(codexTransport, id: codexSearch.id, result: #"{"data":[{"thread":{"id":"codex-hit","cwd":"/tmp/seam"},"snippet":"codex"}],"nextCursor":null}"#)

        let page = try await task.value
        XCTAssertEqual(page.sessions.map(\.id), ["codex-hit"], "原生失败不能拖垮 Codex 搜索")
        XCTAssertEqual(page.unavailableRuntimeProviders, ["deepseek"])
    }

    func testAllRuntimesFailingWithNativeDoesNotReportSuccessfulEmptySearch() async throws {
        let fake = FakeHarnessSessionClient()
        fake.searchResult = .failure(HarnessNativeUnavailableError.notImplemented(operation: "session/search"))
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: fake
        ))

        let task = Task { try await client.searchSessions(query: "q", cursor: nil, limit: 50) }
        try await initialize(codexTransport)
        let codexSearch = try await waitForFakeAppServerRequest(codexTransport, method: "thread/search")
        transportErrorResponse(codexTransport, id: codexSearch.id, code: -32000, message: "Codex unavailable")

        do {
            _ = try await task.value
            XCTFail("全部搜索失败必须保留错误，不能伪装成零命中")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
    }

    func testNativeModelCatalogFailureKeepsCodexOptions() async throws {
        let fake = FakeHarnessSessionClient()
        fake.modelOptionsResult = .failure(HarnessNativeUnavailableError.notImplemented(operation: "session/modelCatalog"))
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: fake
        ))

        let task = Task { try await client.modelOptions() }
        try await initialize(codexTransport)
        let codexModelList = try await waitForFakeAppServerRequest(codexTransport, method: "model/list")
        transportResponse(codexTransport, id: codexModelList.id,
                          result: #"{"models":[{"id":"gpt-live","title":"GPT Live","provider":"openai","isDefault":true}]}"#)

        let options = try await task.value
        XCTAssertEqual(options.map(\.model), ["gpt-live"], "原生模型目录失败不能拖垮 Codex 主路径")
    }

    func testNativeModelCatalogSurvivesCodexFailure() async throws {
        let fake = FakeHarnessSessionClient()
        fake.modelOptionsResult = .success([
            CodexAppServerModelOption(id: "harness-model", provider: "provider-a", runtimeProvider: "deepseek")
        ])
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: fake
        ))

        let task = Task { try await client.modelOptions() }
        try await initialize(codexTransport)
        let codexModelList = try await waitForFakeAppServerRequest(codexTransport, method: "model/list")
        transportErrorResponse(codexTransport, id: codexModelList.id, code: -32000, message: "Codex unavailable")

        let options = try await task.value
        XCTAssertEqual(options.map(\.model), ["harness-model"],
                       "Codex 上游不可用时仍应能进入已配置的 native 通道准备流程")
        XCTAssertEqual(options.first?.runtimeProvider, "deepseek")
    }

    func testCodexModelPreparationDoesNotWaitForBlockedHarnessCatalog() async throws {
        let harness = FakeHarnessSessionClient()
        let entered = expectation(description: "Harness 目录请求已挂起")
        let release = AsyncStream<Void>.makeStream()
        harness.modelOptionsGate = {
            entered.fulfill()
            for await _ in release.stream { return }
        }
        defer { release.continuation.finish() }
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: harness
        ))
        let nativeTask = Task { try await client.modelOptions(runtimeProvider: "deepseek") }
        await fulfillment(of: [entered], timeout: 1)

        let codexFinished = expectation(description: "Codex 在 Harness 目录释放前完成")
        let codexTask = Task {
            defer { codexFinished.fulfill() }
            return try await client.modelOptions(runtimeProvider: "codex")
        }
        try await initialize(codexTransport)
        let request = try await waitForFakeAppServerRequest(codexTransport, method: "model/list")
        transportResponse(codexTransport, id: request.id,
                          result: #"{"models":[{"id":"gpt-live","provider":"openai","isDefault":true}]}"#)
        await fulfillment(of: [codexFinished], timeout: 1)
        XCTAssertEqual(harness.modelOptionsCallCount, 1, "Codex 准备不得追加原生目录请求")
        XCTAssertEqual(harness.channelAvailableCallCount, 0, "原生目录本身已验证健康，不重复探测")
        release.continuation.finish()
        let options = try await codexTask.value
        XCTAssertEqual(options.map(\.model), ["gpt-live"])
        _ = try await nativeTask.value
    }

    func testNativeModelPreparationReadsCatalogOnceWithoutCodexConnection() async throws {
        let harness = FakeHarnessSessionClient()
        harness.modelOptionsResult = .success([
            CodexAppServerModelOption(id: "native-live", provider: "provider-a", runtimeProvider: "deepseek")
        ])
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: harness
        ))

        let options = try await client.modelOptions(runtimeProvider: "deepseek")

        XCTAssertEqual(options.map(\.model), ["native-live"])
        XCTAssertEqual(harness.modelOptionsCallCount, 1)
        XCTAssertEqual(harness.channelAvailableCallCount, 0)
        let codexSent = await codexTransport.sentMessages()
        XCTAssertTrue(codexSent.isEmpty)
    }

    // MARK: - 原生通道准备流程不依赖 Codex 上游

    func testNativeChannelAvailabilityNeverConsultsCodexUpstream() async throws {
        let fake = FakeHarnessSessionClient()
        fake.channelAvailableResult = .success(true)
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: fake
        ))

        let available = try await client.runtimeChannelAvailable(runtimeProvider: "deepseek")

        XCTAssertTrue(available)
        XCTAssertEqual(fake.channelAvailableCallCount, 1, "原生通道可用性必须问原生客户端")
        let codexSent = await codexTransport.sentMessages()
        XCTAssertTrue(codexSent.isEmpty, "原生通道准备流程不得依赖 Codex 上游可用性")
    }

    func testNativeChannelAvailabilityFailureDoesNotFallBackToCodex() async throws {
        let fake = FakeHarnessSessionClient()
        fake.channelAvailableResult = .failure(
            HarnessNativeUnavailableError.notImplemented(operation: "channelAvailable")
        )
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: fake
        ))

        do {
            _ = try await client.runtimeChannelAvailable(runtimeProvider: "deepseek")
            XCTFail("原生通道不可用时必须显式失败，不得静默回落 Codex 通道")
        } catch {
            XCTAssertEqual(
                error as? HarnessNativeUnavailableError,
                .notImplemented(operation: "channelAvailable")
            )
        }
        let codexSent = await codexTransport.sentMessages()
        XCTAssertTrue(codexSent.isEmpty, "回落 Codex 会掩盖原生通道尚未就绪")
    }

    func testHarnessOnlyHostPreparesWithoutCodexOrClaude() async throws {
        let fake = FakeHarnessSessionClient()
        let codexTransport = FakeCodexAppServerTransport()
        let bundle = makeBundle(
            codexTransport: codexTransport,
            harness: fake,
            includeCodexChannel: false
        )

        try await bundle.prepareForHostActivation()

        let codexSent = await codexTransport.sentMessages()
        XCTAssertTrue(
            codexSent.isEmpty,
            "仅启用 Harness 时准备宿主不得初始化已关闭的 Codex/Claude"
        )
        XCTAssertEqual(fake.channelAvailableCallCount, 0, "准备阶段只判配置能力，不混入健康探测")
    }

    func testNativeChannelSeparatesUserEnableCapabilityAndHealth() async throws {
        let disabledFake = FakeHarnessSessionClient()
        let disabledClient = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            harness: disabledFake,
            nativeChannel: makeNativeChannel(enabled: false)
        ))
        let disabledAvailable = try await disabledClient.runtimeChannelAvailable(runtimeProvider: "deepseek")
        XCTAssertFalse(disabledAvailable)
        XCTAssertEqual(disabledFake.channelAvailableCallCount, 0, "用户关闭时不应探测 Harness 健康")

        let unsupportedFake = FakeHarnessSessionClient()
        let unsupportedClient = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            harness: unsupportedFake,
            nativeChannel: makeNativeChannel(
                enabled: true,
                type: "deepseek_harness_service",
                protocolName: "app_server_jsonrpc_stdio_v1"
            )
        ))
        do {
            _ = try await unsupportedClient.runtimeChannelAvailable(runtimeProvider: "deepseek")
            XCTFail("不支持的 agentd 协议必须明确要求升级")
        } catch {
            XCTAssertEqual(error as? HarnessNativeUnavailableError, .agentdUpgradeRequired)
        }
        XCTAssertEqual(unsupportedFake.channelAvailableCallCount, 0, "能力不兼容时不应触达 Harness")

        let offlineFake = FakeHarnessSessionClient()
        offlineFake.channelAvailableResult = .success(false)
        let offlineClient = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            harness: offlineFake,
            nativeChannel: makeNativeChannel(enabled: true)
        ))
        let offlineAvailable = try await offlineClient.runtimeChannelAvailable(runtimeProvider: "deepseek")
        XCTAssertFalse(offlineAvailable)
        XCTAssertEqual(offlineFake.channelAvailableCallCount, 1, "能力兼容后健康状态由真实原生探测决定")
    }

    /// Codex-only 宿主（`/api-app-server/config` 不含 `deepseek` channel，或 `enabled == false`）
    /// 不得触发任何 `POST /api/harness/rpc` 请求（#1157）。
    func testCodexOnlyHostWithoutDeepSeekChannelNeverIssuesHarnessRPC() async throws {
        let rpcSpy = FailingHarnessRPCTransport(
            error: HarnessTransportError.server(status: 503, message: "DeepSeek Harness runtime 未启用")
        )
        let harnessAPI = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: rpcSpy
        )
        let project = AgentProject(id: "seam", name: "Seam", path: "/tmp/seam")
        let workspace = AgentWorkspace(project: project)
        let codexTransport = FakeCodexAppServerTransport()
        let bundle = makeCodexOnlyBundle(codexTransport: codexTransport, harness: harnessAPI)
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: bundle)

        // 1) 通道探测直接返回 false，不发 RPC。
        let available = try await client.runtimeChannelAvailable(runtimeProvider: "deepseek")
        XCTAssertFalse(available)
        XCTAssertEqual(rpcSpy.callCount, 0)

        // 2) 全局列表、工作区列表、定向模型目录、创建/停止/历史读取全部在路由层门控，不发 RPC。
        do {
            _ = try await client.controlledGlobalSessionsPage(runtimeProvider: "deepseek", cursor: nil, limit: 50)
            XCTFail("未启用 DeepSeek 时受控全局发现不得放行到 Harness")
        } catch {
            assertGatewayUnavailable(error)
        }
        do {
            _ = try await client.sessionsPage(
                projectID: nil, runtimeProvider: "deepseek", cursor: nil, limit: nil, consistency: .fastIndexed
            )
            XCTFail("未启用 DeepSeek 时列表请求不得放行到 Harness")
        } catch {
            assertGatewayUnavailable(error)
        }
        do {
            _ = try await client.sessionsPage(
                workspace: workspace, runtimeProvider: "deepseek", cursor: nil, limit: nil, consistency: .fastIndexed
            )
            XCTFail("未启用 DeepSeek 时工作区列表请求不得放行到 Harness")
        } catch {
            assertGatewayUnavailable(error)
        }
        do {
            _ = try await client.modelOptions(runtimeProvider: "deepseek")
            XCTFail("未启用 DeepSeek 时模型目录请求不得放行到 Harness")
        } catch {
            assertGatewayUnavailable(error)
        }
        do {
            _ = try await client.createSession(CreateSessionRequest(
                projectID: project.id,
                projectPath: project.path,
                projectName: project.name,
                prompt: "hi",
                turnOptions: CodexAppServerTurnOptions(runtimeProvider: "deepseek"),
                resumeID: "",
                clientMessageID: "req-disabled"
            ))
            XCTFail("未启用 DeepSeek 时创建会话不得放行到 Harness")
        } catch {
            assertGatewayUnavailable(error)
        }
        client.rememberRuntimeRoute("deepseek", forSessionID: "stale-deepseek-session")
        do {
            try await client.stopSession(id: "stale-deepseek-session")
            XCTFail("未启用 DeepSeek 时停止会话不得放行到 Harness")
        } catch {
            assertGatewayUnavailable(error)
        }
        do {
            _ = try await client.messagesPage(sessionID: "stale-deepseek-session", before: nil, limit: nil)
            XCTFail("未启用 DeepSeek 时历史分页不得放行到 Harness")
        } catch {
            assertGatewayUnavailable(error)
        }
        XCTAssertEqual(rpcSpy.callCount, 0, "上述未启用路径均不得发出任何 /api/harness/rpc")

        // 3) 聚合搜索与聚合模型目录只查 Codex，不探测 Harness，且不把未启用的 deepseek 标为 unavailable。
        let searchTask = Task { try await client.searchSessions(query: "q", cursor: nil, limit: 50) }
        try await initialize(codexTransport)
        let searchRequest = try await waitForFakeAppServerRequest(codexTransport, method: "thread/search")
        transportResponse(
            codexTransport,
            id: searchRequest.id,
            result: #"{"data":[{"thread":{"id":"codex-only-hit","cwd":"/tmp/seam"},"snippet":"codex"}],"nextCursor":null}"#
        )
        let searchPage = try await searchTask.value
        XCTAssertEqual(searchPage.sessions.map(\.id), ["codex-only-hit"])
        XCTAssertTrue(searchPage.unavailableRuntimeProviders.isEmpty)
        XCTAssertEqual(rpcSpy.callCount, 0, "Codex-only 搜索不得调用 Harness RPC")

        let beforeModelList = await codexTransport.sentMessages().count
        let modelsTask = Task { try await client.modelOptions() }
        let modelRequest = try await waitForFakeAppServerRequest(codexTransport, method: "model/list", after: beforeModelList)
        transportResponse(
            codexTransport,
            id: modelRequest.id,
            result: #"{"models":[{"id":"gpt-5-codex","title":"GPT-5 Codex","provider":"openai","isDefault":true}]}"#
        )
        let models = try await modelsTask.value
        XCTAssertEqual(models.map(\.model), ["gpt-5-codex"])
        XCTAssertEqual(rpcSpy.callCount, 0, "Codex-only 模型目录不得调用 Harness RPC")

        // 4) 端到端模拟 SessionStore 周期性会话库刷新（含受控全局发现遍历全部 runtimeProviders）：零 Harness RPC。
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        store.rebuildWorkspaceIndex()
        let codexRow = appServerThreadJSON(
            id: "codex-only-hit",
            cwd: workspace.path,
            source: "cli",
            updatedAt: 100
        )
        let beforeRefresh = await codexTransport.sentMessages().count
        let refreshTask = Task { await store.refreshSessionLibraryIndex() }
        let workspaceList = try await waitForFakeAppServerRequest(codexTransport, method: "thread/list", after: beforeRefresh)
        let afterWorkspaceList = await codexTransport.sentMessages().count
        transportResponse(codexTransport, id: workspaceList.id, result: appServerThreadListResult([codexRow], nextCursor: nil))
        let globalList = try await waitForFakeAppServerRequest(codexTransport, method: "thread/list", after: afterWorkspaceList)
        transportResponse(codexTransport, id: globalList.id, result: appServerThreadListResult([codexRow], nextCursor: nil))
        await refreshTask.value
        XCTAssertTrue(store.sessions.contains { $0.id == "codex-only-hit" })
        XCTAssertEqual(rpcSpy.callCount, 0, "Codex-only 宿主周期性刷新会话库不得发出 /api/harness/rpc")
    }

    func testDisabledDeepSeekChannelNeverIssuesHarnessRPC() async throws {
        let rpcSpy = FailingHarnessRPCTransport(
            error: HarnessTransportError.server(status: 503, message: "DeepSeek Harness runtime 未启用")
        )
        let harnessAPI = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: rpcSpy
        )
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: harnessAPI,
            nativeChannel: makeNativeChannel(enabled: false)
        ))

        let available = try await client.runtimeChannelAvailable(runtimeProvider: "deepseek")
        XCTAssertFalse(available)

        do {
            _ = try await client.controlledGlobalSessionsPage(runtimeProvider: "deepseek", cursor: nil, limit: 50)
            XCTFail("enabled == false 时不得发起 Harness 全局发现")
        } catch {
            assertGatewayUnavailable(error)
        }

        let searchTask = Task { try await client.searchSessions(query: "q", cursor: nil, limit: 50) }
        try await initialize(codexTransport)
        let searchRequest = try await waitForFakeAppServerRequest(codexTransport, method: "thread/search")
        transportResponse(
            codexTransport,
            id: searchRequest.id,
            result: #"{"data":[],"nextCursor":null}"#
        )
        let page = try await searchTask.value
        XCTAssertTrue(page.unavailableRuntimeProviders.isEmpty)
        XCTAssertEqual(rpcSpy.callCount, 0, "channel.enabled == false 时不得发出任何 /api/harness/rpc")
    }

    func testConfigReadFailureBlocksHarnessOnColdStartAndAfterInvalidation() async throws {
        let project = AgentProject(id: "seam", name: "Seam", path: "/tmp/seam")
        let enabledConfig = makeDirectAppServerConfig(
            project: project,
            channels: [makeCodexChannelMetadata(), makeNativeHarnessChannelMetadata(enabled: true)]
        )

        for initialConfig in [nil, enabledConfig] {
            let rpc = FailingHarnessRPCTransport(error: HarnessTransportError.notConnected)
            let harness = HarnessSessionAPIClient(endpoint: "http://127.0.0.1:8787", token: "fixture", rpc: rpc)
            let configState = LiveConfigStubState(currentConfig: enabledConfig)
            let runtime = CodexAppServerSessionRuntime(
                endpoint: "http://127.0.0.1:8787",
                token: "fixture",
                initialConfig: initialConfig,
                configProvider: {
                    _ = try configState.recordConfigRead()
                    throw AgentAPIError.server(status: 500, message: "config endpoint failed")
                }
            )
            let bundle = AppServerRuntimeBundle(codexRuntime: runtime, claudeRuntime: runtime, harness: harness)
            let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: bundle)
            if initialConfig != nil {
                await runtime.invalidateConfigSnapshot()
            }

            do {
                _ = try await client.modelOptions(runtimeProvider: "deepseek")
                XCTFail("配置读取失败时不得发原生模型目录 RPC")
            } catch {
                guard case .server(500, _)? = error as? AgentAPIError else { throw error }
            }
            do {
                try await harness.cancelSession(sessionID: "open-session")
                XCTFail("配置读取失败时不得直发原生取消 RPC")
            } catch {
                guard case .server(500, _)? = error as? AgentAPIError else { throw error }
            }
            do {
                try await harness.submitPrompt(
                    sessionID: "open-session", requestID: "direct-prompt", text: "hello",
                    mode: HarnessSessionAPIClient.defaultPromptMode, clientTimeZone: nil
                )
                XCTFail("直接提交 API 必须透传配置读取错误")
            } catch {
                guard case .server(500, _)? = error as? AgentAPIError else { throw error }
            }
            XCTAssertEqual(configState.configRequestCount, 3)
            XCTAssertEqual(rpc.callCount, 0)
        }
    }

    func testColdHarnessGateUsesInFlightConfigurationAndBlocksDisabledRPC() async throws {
        let project = AgentProject(id: "seam", name: "Seam", path: "/tmp/seam")
        let disabledConfig = makeDirectAppServerConfig(
            project: project,
            channels: [makeCodexChannelMetadata(), makeNativeHarnessChannelMetadata(enabled: false)]
        )
        let deferredConfig = DeferredHarnessConfiguration(disabledConfig)
        defer { deferredConfig.release() }
        let rpc = FailingHarnessRPCTransport(error: HarnessTransportError.notConnected)
        let harness = HarnessSessionAPIClient(endpoint: "http://127.0.0.1:8787", token: "fixture", rpc: rpc)
        let codex = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787", token: "fixture",
            configProvider: { throw MockError.unimplemented }
        )
        let claude = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787", token: "fixture", runtimeProvider: "claude",
            configProvider: { await deferredConfig.read() }
        )
        let bundle = AppServerRuntimeBundle(codexRuntime: codex, claudeRuntime: claude, harness: harness)
        let reading = Task { try await claude.ensureConfig() }
        try await waitUntilCondition { deferredConfig.isWaiting }
        let sending = Task {
            try await harness.cancelSession(sessionID: "cold-session")
        }
        await Task.yield()
        deferredConfig.release()
        _ = try await reading.value

        do {
            try await sending.value
            XCTFail("冷启动必须等待在途配置确认，禁用时不得发 RPC")
        } catch {
            assertGatewayUnavailable(error)
        }
        XCTAssertEqual(rpc.callCount, 0)
        withExtendedLifetime(bundle) {}
    }

    func testRetiredOrReleasedBundleBlocksHarnessRPC() async throws {
        let rpc = FailingHarnessRPCTransport(error: HarnessTransportError.notConnected)
        let harness = HarnessSessionAPIClient(endpoint: "http://127.0.0.1:8787", token: "fixture", rpc: rpc)
        var bundle: AppServerRuntimeBundle? = makeBundle(harness: harness)
        try await bundle?.refreshConfiguration()

        await bundle?.shutdownForHostSwitch()
        do {
            try await harness.cancelSession(sessionID: "open-session")
            XCTFail("退役后不得发送原生 RPC")
        } catch is CancellationError {}

        bundle = nil
        do {
            try await harness.cancelSession(sessionID: "open-session")
            XCTFail("bundle 释放后不得发送原生 RPC")
        } catch is CancellationError {}
        XCTAssertEqual(rpc.callCount, 0)
    }

    func testAppStoreHostSwitchImmediatelyRetiresOldHarnessGate() async throws {
        let appStore = makeIsolatedAppStore()

        func prepareHost(
            _ name: String, enabled: Bool, rpc: OpenSessionGateRPCTransport
        ) -> (PreparedConnectionSettings, HarnessSessionAPIClient) {
            let endpoint = "https://\(name).example.invalid"
            let token = "fixture-\(name)"
            let installationID = "installation-\(name)"
            let target = PreparedConnectionProfileTarget.newProfile(id: name, displayName: name)
            let project = AgentProject(id: name, name: name, path: "/tmp/seam")
            let config = makeDirectAppServerConfig(
                project: project,
                channels: [makeCodexChannelMetadata(), makeNativeHarnessChannelMetadata(enabled: enabled)]
            )
            let harness = HarnessSessionAPIClient(endpoint: endpoint, token: token, rpc: rpc)
            let bundle = AppServerRuntimeBundle(
                endpoint: endpoint, token: token, preparedConfig: config, harnessFactory: { _, _ in harness }
            )
            let context = PreparedHostContext(
                lease: PreparedHostLease(
                    endpoint: endpoint, installationID: installationID, profileTarget: target,
                    profileRevision: nil, tokenFingerprint: connectionCredentialFingerprint(token)
                ),
                runtimeBundle: bundle,
                expiresAt: Date().addingTimeInterval(8)
            )
            return (PreparedConnectionSettings(
                endpoint: endpoint, token: token, profileTarget: target,
                installationID: installationID, hostContext: context
            ), harness)
        }

        let oldRPC = OpenSessionGateRPCTransport()
        let (oldHost, oldHarness) = prepareHost("old-host", enabled: true, rpc: oldRPC)
        try await appStore.commitConnectionSettings(oldHost)
        let oldBundle = try XCTUnwrap(appStore.activeRuntimeBundle)
        XCTAssertEqual(try oldBundle.loadedNativeHarnessConfigured(), true)
        let oldChannelAvailable = try await oldHarness.channelAvailable()
        XCTAssertTrue(oldChannelAvailable)
        let oldCalls = oldRPC.recordedMethods

        let newRPC = OpenSessionGateRPCTransport()
        let (newHost, newHarness) = prepareHost("new-host", enabled: false, rpc: newRPC)
        try await appStore.commitConnectionSettings(newHost)
        // 切换返回后先同步检查，异步清理不能替代这一步。
        XCTAssertThrowsError(try oldBundle.loadedNativeHarnessConfigured()) { error in
            XCTAssertTrue(error is CancellationError)
        }
        do {
            _ = try await oldHarness.channelAvailable()
            XCTFail("切换后旧客户端必须拒绝原生 RPC")
        } catch is CancellationError {}
        XCTAssertEqual(oldRPC.recordedMethods, oldCalls)

        let newBundle = try XCTUnwrap(appStore.activeRuntimeBundle)
        XCTAssertFalse(newBundle === oldBundle)
        XCTAssertEqual(try newBundle.loadedNativeHarnessConfigured(), false)
        do {
            _ = try await newHarness.channelAvailable()
            XCTFail("新宿主必须按自己的禁用配置拒绝原生 RPC")
        } catch {
            assertGatewayUnavailable(error)
        }
        XCTAssertTrue(newRPC.recordedMethods.isEmpty)
    }

    /// 生产配对路径采纳的 `AppServerRuntimeBundle` 必须绑定实时 `configProvider`，
    /// 刷新后能双向观测 DeepSeek 启用与禁用切换（disabled -> enabled -> disabled）。
    @MainActor
    func testProductionPairedRuntimeBundleObservesLiveConfigRefreshOnEnableAndDisableTransitions() async throws {
        let suiteName = "HarnessNativeRoutingSeamTests.LiveConfig.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let project = AgentProject(id: "live-cfg", name: "Live", path: "/tmp/live-cfg")
        let disabledConfig = makeDirectAppServerConfig(
            project: project,
            channels: [makeCodexChannelMetadata(), makeNativeHarnessChannelMetadata(enabled: false)]
        )
        let enabledConfig = makeDirectAppServerConfig(
            project: project,
            channels: [makeCodexChannelMetadata(), makeNativeHarnessChannelMetadata(enabled: true)]
        )
        let versionData = try JSONSerialization.data(withJSONObject: [
            "name": "agentd",
            "version": "test",
            "installation_id": "inst-live-cfg",
            "platform": "macos",
            "protocol_revision": 2,
            "minimum_client_protocol_revision": 1
        ])

        let stubState = LiveConfigStubState(currentConfig: disabledConfig)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LiveConfigStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        LiveConfigStubURLProtocol.install(state: stubState, versionData: versionData)
        defer { LiveConfigStubURLProtocol.reset() }

        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            agentAPISession: session,
            gatewayTransportFactory: { AutoInitializeAppServerTransport() }
        )
        let prepared = try await appStore.prepareConnectionSettings(
            endpoint: "http://100.64.0.77:8787",
            token: "live-token"
        )
        _ = try await appStore.commitConnectionSettings(prepared)
        let bundle = try XCTUnwrap(appStore.activeRuntimeBundle)
        defer { Task { await bundle.shutdownForHostSwitch() } }

        let initialConfigRequests = stubState.configRequestCount
        let initialEnabled = try bundle.loadedNativeHarnessConfigured()
        XCTAssertEqual(initialEnabled, false, "初始配对快照 DeepSeek 为禁用")
        do {
            try await bundle.requireLoadedNativeHarnessAllowed()
            XCTFail("初始禁用态门控必须拦截")
        } catch {
            assertGatewayUnavailable(error)
        }
        XCTAssertEqual(stubState.configRequestCount, initialConfigRequests, "门控检查不得追加 GET /api/app-server/config")

        // 1) disabled -> enabled
        stubState.setConfig(enabledConfig)
        try await bundle.refreshConfiguration()
        XCTAssertEqual(stubState.configRequestCount, initialConfigRequests + 1, "刷新必须调用实时 configProvider")
        let afterEnable = try bundle.loadedNativeHarnessConfigured()
        XCTAssertEqual(afterEnable, true, "刷新后应立即观测到 DeepSeek 已启用")
        try await bundle.requireLoadedNativeHarnessAllowed()
        XCTAssertEqual(stubState.configRequestCount, initialConfigRequests + 1)

        // 2) enabled -> disabled
        stubState.setConfig(disabledConfig)
        try await bundle.refreshConfiguration()
        XCTAssertEqual(stubState.configRequestCount, initialConfigRequests + 2, "再次刷新必须再次读取实时配置")
        let afterDisable = try bundle.loadedNativeHarnessConfigured()
        XCTAssertEqual(afterDisable, false, "刷新后应立即观测到 DeepSeek 已禁用")
        do {
            try await bundle.requireLoadedNativeHarnessAllowed()
            XCTFail("禁用刷新后门控必须重新拦截")
        } catch {
            assertGatewayUnavailable(error)
        }
        XCTAssertEqual(stubState.configRequestCount, initialConfigRequests + 2)
    }

    /// 共享宿主级 Harness RPC 门控必须覆盖已打开的 DeepSeek 会话：
    /// 宿主刷新配置禁用渠道后，正在运行的事件客户端发起 prompt / selectModel / cancel 均不得再 POST `/api/harness/rpc`；
    /// 启用状态下真实 Harness 错误仍原样透传，重新启用后该会话仍可继续发送。
    @MainActor
    func testLateClaudeConfigCannotReenableRPCsForAnOpenDeepSeekSession() async throws {
        let project = AgentProject(id: "open-gate", name: "OpenGate", path: "/tmp/open-gate")
        let enabledConfig = makeDirectAppServerConfig(
            project: project,
            channels: [makeCodexChannelMetadata(), makeNativeHarnessChannelMetadata(enabled: true)]
        )
        let disabledConfig = makeDirectAppServerConfig(
            project: project,
            channels: [makeCodexChannelMetadata(), makeNativeHarnessChannelMetadata(enabled: false)]
        )
        let configState = LiveConfigStubState(currentConfig: enabledConfig)
        let rpcSpy = OpenSessionGateRPCTransport()
        let stream = FakeHarnessStreamTransport()
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: rpcSpy,
            stream: stream
        )
        let oldConfig = DeferredHarnessConfiguration(enabledConfig)
        defer { oldConfig.release() }
        let codex = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787", token: "fixture", initialConfig: enabledConfig,
            configProvider: { try configState.recordConfigRead() }
        )
        let claude = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787", token: "fixture", runtimeProvider: "claude",
            initialConfig: enabledConfig, configProvider: { await oldConfig.read() }
        )
        let bundle = AppServerRuntimeBundle(codexRuntime: codex, claudeRuntime: claude, harness: api)
        defer { Task { await bundle.shutdownForHostSwitch() } }

        // 打开会话并建立 opening snapshot 基线（带活跃轮次 turn=1）。
        let sessionID = "native-open-session"
        let eventClient = api.makeEventClient(sessionID: sessionID)
        var connected = false
        var lastOutcome: TurnSendOutcome?
        var lastSendFailure: String?
        var lastControlFailure: ControlCommandFailure?
        eventClient.onStatus = { status in
            if status == .connected { connected = true }
        }
        eventClient.onTurnSendOutcome = { _, outcome in lastOutcome = outcome }
        eventClient.onSendFailure = { _, message in lastSendFailure = message }
        eventClient.onControlFailure = { failure in lastControlFailure = failure }
        eventClient.connect(sessionID: sessionID)

        let followStreamID = try await waitForHarnessOpenStream(stream: stream)
        stream.push(HarnessCarrierFrame(
            type: HarnessWireCarrier.item,
            streamId: followStreamID,
            value: .object([
                "type": .string(HarnessWireFrame.snapshot),
                "header": .object([
                    "version": .number(3),
                    "id": .string(sessionID),
                    "cwd": .string(project.path),
                    "isSeeded": .bool(false),
                ]),
                "cursor": .number(1),
                "records": .array([
                    .object([
                        "seq": .number(1),
                        "type": .string(HarnessWireEventType.turnStart),
                        "data": .object(["turn": .number(1)]),
                    ])
                ]),
                "hasMore": .bool(false),
                "assistantStream": .object(["revision": .number(0)]),
            ]),
            error: nil
        ))
        try await waitUntilCondition { connected }

        // 1) 启用态：prompt 正常发往 Harness；启用态的真实 Harness 错误也原样透传。
        XCTAssertTrue(eventClient.sendInput("while-enabled", clientMessageID: "req-enabled"))
        try await waitUntilCondition { lastOutcome != nil }
        XCTAssertEqual(rpcSpy.recordedMethods, [HarnessWireMethod.sessionPrompt])
        if case .accepted? = lastOutcome {} else {
            XCTFail("启用态发送应成功，实际是 \(String(describing: lastOutcome))")
        }

        let realError = HarnessTransportError.server(status: 500, message: "upstream harness boom")
        rpcSpy.setNextError(realError)
        do {
            try await api.cancelSession(sessionID: sessionID)
            XCTFail("启用态真实 Harness 错误必须原样透传")
        } catch let error as HarnessTransportError {
            XCTAssertEqual(error, realError)
        }
        XCTAssertEqual(rpcSpy.recordedMethods, [HarnessWireMethod.sessionPrompt, HarnessWireMethod.sessionCancel])
        rpcSpy.setNextError(nil)

        // 2) Claude 的旧启用响应在途时使配置失效，先完成禁用刷新，再交付旧响应。
        let oldRead = Task { try await claude.ensureConfig(forceRefresh: true) }
        try await waitUntilCondition { oldConfig.isWaiting }
        await codex.invalidateConfigSnapshot()
        configState.setConfig(disabledConfig)
        try await bundle.refreshConfiguration()
        oldConfig.release()
        do {
            _ = try await oldRead.value
            XCTFail("已失效的配置读取不得返回旧启用响应")
        } catch is CancellationError {}
        let currentClaudeConfig = try await claude.ensureConfig()
        XCTAssertFalse(try AppServerRuntimeBundle.nativeHarnessIsConfigured(in: currentClaudeConfig))
        let rpcCountAtDisable = rpcSpy.recordedMethods.count
        let configReadsAtDisable = configState.configRequestCount

        lastOutcome = nil
        lastSendFailure = nil
        XCTAssertTrue(eventClient.sendInput("blocked-prompt", clientMessageID: "req-disabled-prompt"))
        try await waitUntilCondition { lastOutcome != nil }
        if case .rejected? = lastOutcome {} else {
            XCTFail("禁用态 prompt 应按本地拒绝返回，实际是 \(String(describing: lastOutcome))")
        }

        lastSendFailure = nil
        let modelPayload = CodexAppServerTurnPayload(
            prompt: "blocked-model-select",
            options: CodexAppServerTurnOptions(
                runtimeProvider: "deepseek",
                model: "deepseek-chat",
                modelProvider: "deepseek"
            )
        )
        XCTAssertTrue(eventClient.sendTurn(modelPayload, clientMessageID: "req-disabled-model"))
        try await waitUntilCondition { lastSendFailure != nil }
        XCTAssertFalse(lastSendFailure?.contains("gatewayUnavailable") == true, "错误文案应使用本地化描述而非原始枚举名")

        lastControlFailure = nil
        XCTAssertTrue(eventClient.sendCtrlC(expectedTurnID: "h-turn-1"))
        try await waitUntilCondition { lastControlFailure != nil }

        XCTAssertEqual(rpcSpy.recordedMethods.count, rpcCountAtDisable, "禁用后已打开会话不得 POST prompt/selectModel/cancel RPC")
        XCTAssertEqual(configState.configRequestCount, configReadsAtDisable, "门控检查不得触发额外 GET /api/app-server/config")

        // 3) 重新启用并刷新后，同一个已打开会话仍可正常发送（证明禁用拦截没有把会话锁死在 responseUnknown）。
        configState.setConfig(enabledConfig)
        try await bundle.refreshConfiguration()
        lastOutcome = nil
        XCTAssertTrue(eventClient.sendInput("after-reenable", clientMessageID: "req-reenabled"))
        try await waitUntilCondition { lastOutcome != nil }
        if case .accepted? = lastOutcome {} else {
            XCTFail("重新启用后发送应恢复成功，实际是 \(String(describing: lastOutcome))")
        }
        try await api.selectModel(
            sessionID: sessionID, provider: "deepseek", model: "deepseek-chat", reasoningEffort: nil
        )
        try await api.cancelSession(sessionID: sessionID)
        XCTAssertEqual(Array(rpcSpy.recordedMethods.dropFirst(rpcCountAtDisable)), [
            HarnessWireMethod.sessionPrompt, HarnessWireMethod.sessionSelectModel, HarnessWireMethod.sessionCancel
        ])

        let callsBeforeConfigFailure = rpcSpy.recordedMethods.count
        let configError = AgentAPIError.server(status: 500, message: "config endpoint failed")
        configState.setReadError(configError)
        await codex.invalidateConfigSnapshot()
        lastOutcome = nil
        XCTAssertTrue(eventClient.sendInput("during-config-failure", clientMessageID: "req-config-failure"))
        try await waitUntilCondition { lastOutcome != nil }
        XCTAssertEqual(lastOutcome, .rejected(message: configError.localizedDescription))
        XCTAssertEqual(rpcSpy.recordedMethods.count, callsBeforeConfigFailure)

        configState.setReadError(nil)
        try await bundle.refreshConfiguration()
        lastOutcome = nil
        XCTAssertTrue(eventClient.sendInput("after-config-recovery", clientMessageID: "req-config-recovery"))
        try await waitUntilCondition { lastOutcome != nil }
        XCTAssertEqual(lastOutcome, .accepted(turnID: nil))
        XCTAssertEqual(Array(rpcSpy.recordedMethods.dropFirst(callsBeforeConfigFailure)), [HarnessWireMethod.sessionPrompt])

        let timeout = HarnessTransportError.timedOut
        rpcSpy.setNextError(timeout)
        lastOutcome = nil
        XCTAssertTrue(eventClient.sendInput("transport-timeout", clientMessageID: "req-timeout"))
        try await waitUntilCondition { lastOutcome != nil }
        XCTAssertEqual(lastOutcome, .uncertain(message: timeout.diagnosticSummary))
        XCTAssertEqual(Array(rpcSpy.recordedMethods.dropFirst(callsBeforeConfigFailure + 1)), [HarnessWireMethod.sessionPrompt])

        eventClient.disconnect()
    }

    /// DeepSeek RPC 门控必须跨过 Codex 断线与配置失效存活：
    /// 1) 禁用宿主发生 Codex 断线/配置失效后，重读前保留明确的“未启用”门控且零配置请求、零 Harness RPC；
    /// 2) 禁用宿主经 Codex 重连重新加载配置（含完整会话库刷新）后，零原生 RPC；
    /// 3) 重连加载到最新配置时实时发布到门控（disabled -> enabled 立即放行并透传真实错误；
    ///    enabled -> disabled 在重连后立即重新拦截，零新 Harness RPC）。
    @MainActor
    func testDeepSeekGateSurvivesCodexDisconnectAndPublishesFreshConfigOnReconnect() async throws {
        let project = AgentProject(id: "reconnect-gate", name: "ReconnectGate", path: "/tmp/reconnect-gate")
        let workspace = AgentWorkspace(project: project)
        let methods = ["initialize", "initialized", "model/list", "thread/list", "thread/search"]
        let disabledConfig = makeDirectAppServerConfig(
            project: project,
            allowedMethods: methods,
            channels: [makeCodexChannel(methods: methods), makeNativeHarnessChannelMetadata(enabled: false)]
        )
        let enabledConfig = makeDirectAppServerConfig(
            project: project,
            allowedMethods: methods,
            channels: [makeCodexChannel(methods: methods), makeNativeHarnessChannelMetadata(enabled: true)]
        )
        let configState = LiveConfigStubState(currentConfig: disabledConfig)
        let expectedHarnessError = HarnessTransportError.server(status: 502, message: "real harness error after reconnect")
        let rpcSpy = FailingHarnessRPCTransport(error: expectedHarnessError)
        let harnessAPI = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: rpcSpy
        )
        let codexPool = FakeCodexAppServerTransportPool()
        let bundle = AppServerRuntimeBundle(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            preparedConfig: disabledConfig,
            harnessFactory: { _, _ in harnessAPI },
            configProvider: { try configState.recordConfigRead() },
            transportFactory: { codexPool.make() }
        )
        defer { Task { await bundle.shutdownForHostSwitch() } }
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: bundle)

        struct DisconnectTimeout: LocalizedError {
            let stage: String
            var errorDescription: String? { "\(stage)：等待 Codex 运行时清空连接超时" }
        }

        func waitForCodexDisconnect(stage: String) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            while clock.now < deadline {
                // 运行时在同一个 actor 上清空连接并同步使配置失效。
                if await bundle.codex.connection == nil { return }
                let nextPoll = clock.now.advanced(by: .milliseconds(10))
                try await clock.sleep(until: min(nextPoll, deadline))
            }
            throw DisconnectTimeout(stage: stage)
        }

        // 先建立首条 Codex 连接，再模拟底层连接断开触发 handleNotificationStreamEnded -> invalidateConfigSnapshot。
        let firstActivation = Task { try await bundle.prepareForHostActivation() }
        let firstTransport = try await waitForFakeAppServerTransport(in: codexPool, index: 0)
        try await initialize(firstTransport)
        try await firstActivation.value
        XCTAssertEqual(configState.configRequestCount, 0, "初始 preparedConfig 尚未触发额外配置读取")

        firstTransport.failReceive()
        try await waitForCodexDisconnect(stage: "首次连接断开")
        let stillReadyAfterFirstDrop = await bundle.codex.hasReadyConnectionForTesting()
        XCTAssertFalse(stillReadyAfterFirstDrop)

        // 1) 禁用宿主断线失效、尚未重读前：显式 disabled 必须保留，零 config 请求、零 Harness RPC。
        let stateWhileInvalidated = try bundle.loadedNativeHarnessConfigured()
        XCTAssertEqual(stateWhileInvalidated, false, "禁用宿主断线失效后必须保留显式禁用状态")
        do {
            _ = try await client.controlledGlobalSessionsPage(runtimeProvider: "deepseek", cursor: nil, limit: 20)
            XCTFail("断线失效窗口内不得放行 DeepSeek 全局发现")
        } catch {
            assertGatewayUnavailable(error)
        }
        do {
            try await harnessAPI.submitPrompt(
                sessionID: "stale-native", requestID: "req-while-down", text: "hi", mode: "queue", clientTimeZone: nil
            )
            XCTFail("断线失效窗口内不得直发 Harness RPC")
        } catch {
            assertGatewayUnavailable(error)
        }
        XCTAssertEqual(rpcSpy.callCount, 0, "禁用宿主断线失效期间不得发出 /api/harness/rpc")
        XCTAssertEqual(configState.configRequestCount, 0, "门控本身不得发起 GET /api/app-server/config")

        // 2) 禁用宿主重连：Codex 自主重连通过 ensureConfig 重读配置并刷新会话库，期间与重连后均零原生 RPC。
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        store.rebuildWorkspaceIndex()
        let codexRow = appServerThreadJSON(
            id: "codex-after-reconnect",
            cwd: workspace.path,
            source: "cli",
            updatedAt: 200
        )
        let refreshTask = Task { await store.refreshSessionLibraryIndex() }
        let secondTransport = try await waitForFakeAppServerTransport(in: codexPool, index: 1)
        try await initialize(secondTransport)
        let workspaceList = try await waitForFakeAppServerRequest(secondTransport, method: "thread/list")
        let afterWorkspaceList = await secondTransport.sentMessages().count
        transportResponse(secondTransport, id: workspaceList.id, result: appServerThreadListResult([codexRow], nextCursor: nil))
        let globalList = try await waitForFakeAppServerRequest(secondTransport, method: "thread/list", after: afterWorkspaceList)
        transportResponse(secondTransport, id: globalList.id, result: appServerThreadListResult([codexRow], nextCursor: nil))
        await refreshTask.value

        XCTAssertTrue(store.sessions.contains { $0.id == "codex-after-reconnect" })
        let configReadsAfterReconnectRefresh = configState.configRequestCount
        XCTAssertGreaterThanOrEqual(configReadsAfterReconnectRefresh, 1, "Codex 重连刷新应重读实时配置")
        XCTAssertEqual(rpcSpy.callCount, 0, "禁用宿主重连并刷新会话库后必须零原生 RPC")

        let beforeSearch = await secondTransport.sentMessages().count
        let searchTask = Task { try await client.searchSessions(query: "q", cursor: nil, limit: 20) }
        let searchRequest = try await waitForFakeAppServerRequest(secondTransport, method: "thread/search", after: beforeSearch)
        transportResponse(secondTransport, id: searchRequest.id, result: #"{"data":[],"nextCursor":null}"#)
        let searchPage = try await searchTask.value
        XCTAssertTrue(searchPage.unavailableRuntimeProviders.isEmpty)
        do {
            try await harnessAPI.cancelSession(sessionID: "stale-native")
            XCTFail("禁用宿主重连后直接取消 RPC 仍应被门控拦截")
        } catch {
            assertGatewayUnavailable(error)
        }
        XCTAssertEqual(rpcSpy.callCount, 0, "禁用宿主重连后搜索与直达 RPC 均不得触发 /api/harness/rpc")
        XCTAssertEqual(configState.configRequestCount, configReadsAfterReconnectRefresh, "门控检查不得触发额外配置请求")

        // 3) 宿主启用 DeepSeek 后发生断线重连：Codex ensureConfig 重读新配置即发布到门控，立即放行并透传真实 Harness 错误。
        configState.setConfig(enabledConfig)
        secondTransport.failReceive()
        try await waitForCodexDisconnect(stage: "禁用态重连后断开")
        let reconnectEnableTask = Task {
            try await client.sessionsPage(
                workspace: workspace, runtimeProvider: "codex", cursor: nil, limit: nil, consistency: .fastIndexed
            )
        }
        let thirdTransport = try await waitForFakeAppServerTransport(in: codexPool, index: 2)
        try await initialize(thirdTransport)
        let enableListRequest = try await waitForFakeAppServerRequest(thirdTransport, method: "thread/list")
        transportResponse(thirdTransport, id: enableListRequest.id, result: appServerThreadListResult([codexRow], nextCursor: nil))
        _ = try await reconnectEnableTask.value

        XCTAssertEqual(configState.configRequestCount, configReadsAfterReconnectRefresh + 1)
        let stateAfterEnableReconnect = try bundle.loadedNativeHarnessConfigured()
        XCTAssertEqual(stateAfterEnableReconnect, true, "重连加载到启用配置后应立即发布给门控")
        do {
            try await harnessAPI.submitPrompt(
                sessionID: "enabled-native", requestID: "req-after-enable", text: "hi", mode: "queue", clientTimeZone: nil
            )
            XCTFail("启用态应放行并透传真实 Harness 错误")
        } catch let error as HarnessTransportError {
            XCTAssertEqual(error, expectedHarnessError)
        }
        XCTAssertEqual(rpcSpy.callCount, 1)
        XCTAssertEqual(configState.configRequestCount, configReadsAfterReconnectRefresh + 1)

        // 4) 已启用宿主断线后首次 Harness 请求先读取新配置，读到禁用时不得发送 RPC。
        configState.setConfig(disabledConfig)
        thirdTransport.failReceive()
        try await waitForCodexDisconnect(stage: "启用态重连后断开")
        let stateWhileEnabledInvalidated = try bundle.loadedNativeHarnessConfigured()
        XCTAssertNil(stateWhileEnabledInvalidated)
        do {
            try await harnessAPI.submitPrompt(
                sessionID: "enabled-native", requestID: "req-while-enabled-down", text: "hi", mode: "queue", clientTimeZone: nil
            )
            XCTFail("断线失效后读取到禁用配置时不得发送 Harness RPC")
        } catch {
            assertGatewayUnavailable(error)
        }
        XCTAssertEqual(rpcSpy.callCount, 1)
        XCTAssertEqual(configState.configRequestCount, configReadsAfterReconnectRefresh + 2)

        let reconnectDisableTask = Task {
            try await client.sessionsPage(
                workspace: workspace, runtimeProvider: "codex", cursor: nil, limit: nil, consistency: .fastIndexed
            )
        }
        let fourthTransport = try await waitForFakeAppServerTransport(in: codexPool, index: 3)
        try await initialize(fourthTransport)
        let disableListRequest = try await waitForFakeAppServerRequest(fourthTransport, method: "thread/list")
        transportResponse(fourthTransport, id: disableListRequest.id, result: appServerThreadListResult([codexRow], nextCursor: nil))
        _ = try await reconnectDisableTask.value

        XCTAssertEqual(configState.configRequestCount, configReadsAfterReconnectRefresh + 2)
        let stateAfterDisableReconnect = try bundle.loadedNativeHarnessConfigured()
        XCTAssertEqual(stateAfterDisableReconnect, false, "重连加载到禁用配置后门控应立即恢复拦截")
        do {
            _ = try await client.controlledGlobalSessionsPage(runtimeProvider: "deepseek", cursor: nil, limit: 20)
            XCTFail("重连加载到禁用配置后不得再发 DeepSeek RPC")
        } catch {
            assertGatewayUnavailable(error)
        }
        do {
            try await harnessAPI.submitPrompt(
                sessionID: "enabled-native", requestID: "req-after-disable", text: "hi", mode: "queue", clientTimeZone: nil
            )
            XCTFail("重连加载到禁用配置后直达 RPC 必须被拦截")
        } catch {
            assertGatewayUnavailable(error)
        }
        XCTAssertEqual(rpcSpy.callCount, 1, "重连读到禁用配置后不得再发出任何 /api/harness/rpc")
        XCTAssertEqual(configState.configRequestCount, configReadsAfterReconnectRefresh + 2)
    }

    // MARK: - 事件客户端与骨架

    /// 原生事件客户端必须显式拒绝 guidance，且**不得**把它当成 prompt 发出去。
    ///
    /// H08 之前这一层是纯骨架（连接即 failed、所有发送 notImplemented）。H08 之后
    /// 它有了真实实现，因此两处断言随之迁移到新语义：
    /// - guidance 仍被拒，但文案来自原生实现（Harness 从不支持它，不是"还没实现"）；
    /// - `sendGuidance` 返回 false 且**不产生任何 prompt**——这是真正要守住的：
    ///   把它当 prompt 发会让一次"引导"变成一条新的用户消息。
    ///
    /// 风险意图保持不变：这一层绝不能假装成功，也不能为未知操作编造一个替代动作。
    @MainActor
    func testNativeEventClientRejectsGuidanceInsteadOfSendingAsPrompt() async {
        let sink = GuidanceProbeSink()
        let client = HarnessSessionWebSocketClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            sessionID: "native-session",
            submission: HarnessSubmissionController(
                sendPrompt: { sessionID, requestID, text in
                    await sink.record(sessionID: sessionID, requestID: requestID, text: text)
                },
                sendCancel: { _ in }
            )
        )

        var failureMessage: String?
        client.onSendFailure = { _, message in failureMessage = message }

        let accepted = client.sendGuidance(
            CodexAppServerTurnPayload(prompt: "hi"),
            clientMessageID: "cmid-1",
            expectedTurnID: "turn-1"
        )

        XCTAssertFalse(accepted, "Harness 不支持 guidance，必须显式拒绝")
        XCTAssertNotNil(failureMessage, "必须回传可读的失败文案")
        let recorded = await sink.count
        XCTAssertEqual(recorded, 0, "guidance 不得被当成 prompt 发出去")
    }

    // 原生骨架的旧断言（H01 时代）已迁移，去向记录在这里：
    // 原文断言"连接必须显式报 failed"，理由是"骨架尚未实现事件流"。H08 实现事件流后
    // 这条不再成立——但它的**风险意图**（不得假装已连上）由
    // `HarnessEventClientTests.testConnectWithoutSnapshotSourceReportsFailure`
    // 在真实语义下继续覆盖：没有基线来源时连接必须 failed，且不得出现 .connected。

    /// 上游失败时不得伪装成"空成功"，也不得回落到旧网关。
    ///
    /// H01 时这条断言的是「骨架返回 `notImplemented`」。H05 把只读三件套换成了真实 RPC，
    /// `notImplemented` 不再是这些方法的行为，原断言随之失效——**但它的风险意图仍然成立**：
    /// 一次上游失败不能被翻译成"Harness 没有会话 / 没有模型"。
    ///
    /// 所以这里把断言迁移到新语义上，而不是删掉这条风险测试：
    /// 让传输层抛出真实的链路失败，方法必须**抛出**，且不得退化成空列表。
    /// 唯一的例外是 `channelAvailable`——它按设计把失败如实转成 throw，同样不允许返回 false。
    func testNativeClientPropagatesUpstreamFailureInsteadOfEmptySuccess() async throws {
        let failure = HarnessTransportError.server(status: 503, message: "上游不可用")
        let client = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: FailingHarnessRPCTransport(error: failure)
        )

        // 每条都要求"抛错"，而不是"返回空"。返回空列表会让上层显示
        // "没有会话/没有模型"——那是一个业务结论，而这里根本没拿到业务结论。
        do {
            let page = try await client.sessionsPage(
                projectID: nil, cursor: nil, limit: nil, consistency: .fastIndexed
            )
            XCTFail("上游失败不得返回空成功来冒充「没有会话」：\(page.sessions.count) 条")
        } catch {
            XCTAssertEqual(error as? HarnessTransportError, failure)
        }

        do {
            let options = try await client.modelOptions()
            XCTFail("上游失败不得返回空模型列表：\(options.count) 个")
        } catch {
            XCTAssertEqual(error as? HarnessTransportError, failure)
        }

        do {
            let available = try await client.channelAvailable()
            XCTFail("探测失败不得声称通道可用：\(available)")
        } catch {
            XCTAssertEqual(error as? HarnessTransportError, failure)
        }
    }

    /// 仍未开放的操作必须显式拒绝，不能返回空成功。
    ///
    /// `session(snapshot)` 原生路径没有等价入口（会话元数据走目录，消息走 follow 与
    /// `session/page`）。历史分页**已经**接通，因此这里换成了真正未开放的那一条，
    /// 免得用一条已经实现的调用去证明"尚未开放"。
    func testOperationsOutsideCurrentScopeStayExplicitlyUnimplemented() async {
        let client = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: FailingHarnessRPCTransport(error: HarnessTransportError.server(status: 503, message: "上游不可用"))
        )

        do {
            _ = try await client.session(id: "session-a", afterSeq: nil)
            XCTFail("会话快照读取在原生路径没有等价入口，不得返回空会话冒充成功")
        } catch {
            XCTAssertEqual(
                error as? HarnessNativeUnavailableError,
                .unsupported(operation: "session(snapshot)")
            )
        }
    }

    /// 历史分页在原生会话上必须走 `session/page`，不能落到 Codex actor。
    ///
    /// 落过去会 `routedNatively` 抛错，用户完全看不到历史；而返回空页更糟——
    /// 它把"读不了"伪装成"没有历史"。
    func testNativeSessionHistoryRoutesToHarnessInsteadOfCodexActor() async throws {
        let fake = FakeHarnessSessionClient()
        fake.messagesPageResult = .failure(HarnessTransportError.notConnected)
        let codexTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: makeBundle(
            codexTransport: codexTransport,
            harness: fake
        ))
        // 会话被登记为原生承接，历史入口才会走 `nativeClient` 分支。
        client.rememberRuntimeRoute("deepseek", forSessionID: "native-history")

        do {
            _ = try await client.messagesPage(sessionID: "native-history", before: nil, limit: nil)
            XCTFail("原生失败必须如实抛出，不得返回空历史")
        } catch {
            // 错误来自原生通道（未连接）而不是 Codex actor 的 routedNatively。
            XCTAssertNotEqual(
                error as? HarnessNativeUnavailableError,
                .routedNatively(runtimeProvider: "deepseek"),
                "历史入口必须真正走原生通道，而不是被 routedNatively 拒绝"
            )
        }
        XCTAssertEqual(fake.messagesPageCallCount, 1, "必须调用原生历史读取")
    }

    // MARK: - 支撑

    private func initialize(_ transport: FakeCodexAppServerTransport) async throws {
        let request = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: request.id, result: #"{"userAgent":"fixture"}"#)
    }

    private func makeSession(id: String, runtime: String) -> AgentSession {
        AgentSession(
            id: id,
            projectID: "seam",
            project: "Seam",
            dir: "/tmp/seam",
            title: id,
            status: "history",
            source: runtime,
            resumeID: nil,
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 2)
        )
    }

    private func makeBundle(
        codexTransport: FakeCodexAppServerTransport = FakeCodexAppServerTransport(),
        harness: HarnessSessionClient? = nil,
        nativeChannel: CodexAppServerChannelMetadata? = nil,
        includeCodexChannel: Bool = true
    ) -> AppServerRuntimeBundle {
        let project = AgentProject(id: "seam", name: "Seam", path: "/tmp/seam")
        let methods = ["initialize", "initialized", "model/list", "thread/search"]
        var channels = [nativeChannel ?? makeNativeChannel(enabled: true)]
        if includeCodexChannel {
            channels.insert(makeCodexChannel(methods: methods), at: 0)
        }
        let config = makeDirectAppServerConfig(
            project: project,
            allowedMethods: methods,
            channels: channels
        )
        func runtime(_ provider: String, _ transport: FakeCodexAppServerTransport) -> CodexAppServerSessionRuntime {
            CodexAppServerSessionRuntime(
                endpoint: "http://127.0.0.1:8787",
                token: "fixture",
                runtimeProvider: provider,
                transportFactory: { transport },
                configProvider: { config }
            )
        }
        return AppServerRuntimeBundle(
            codexRuntime: runtime("codex", codexTransport),
            claudeRuntime: runtime("claude", FakeCodexAppServerTransport()),
            harness: harness
        )
    }

    private func assertGatewayUnavailable(
        _ error: Error,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .gatewayUnavailable? = error as? CodexAppServerSessionRuntimeError else {
            XCTFail("预期 gatewayUnavailable，实际是 \(error)", file: file, line: line)
            return
        }
    }

    private func makeCodexOnlyBundle(
        codexTransport: FakeCodexAppServerTransport = FakeCodexAppServerTransport(),
        harness: HarnessSessionClient? = nil
    ) -> AppServerRuntimeBundle {
        let project = AgentProject(id: "seam", name: "Seam", path: "/tmp/seam")
        let methods = ["initialize", "initialized", "model/list", "thread/list", "thread/search"]
        let config = makeDirectAppServerConfig(
            project: project,
            allowedMethods: methods,
            channels: [makeCodexChannel(methods: methods)]
        )
        func runtime(_ provider: String, _ transport: FakeCodexAppServerTransport) -> CodexAppServerSessionRuntime {
            CodexAppServerSessionRuntime(
                endpoint: "http://127.0.0.1:8787",
                token: "fixture",
                runtimeProvider: provider,
                transportFactory: { transport },
                configProvider: { config }
            )
        }
        return AppServerRuntimeBundle(
            codexRuntime: runtime("codex", codexTransport),
            claudeRuntime: runtime("claude", FakeCodexAppServerTransport()),
            additionalRuntimes: ["agy": runtime("agy", FakeCodexAppServerTransport())],
            harness: harness
        )
    }

    private func makeCodexChannel(methods: [String]) -> CodexAppServerChannelMetadata {
        CodexAppServerChannelMetadata(
            id: "codex", runtimeID: "codex", title: "Codex", provider: "openai",
            type: "codex_app_server", protocolName: "app_server_jsonrpc_ws", enabled: true,
            gatewayWSURL: "ws://127.0.0.1:7777/api/app-server/ws",
            gatewayAvailable: true, managed: false, experimental: false, lifecycle: "shared_ssh",
            bridge: nil, methods: methods, capabilities: ["history": true, "streaming": true]
        )
    }

    private func makeNativeChannel(
        enabled: Bool,
        type: String = "harness_native",
        protocolName: String = AppServerRuntimeBundle.nativeHarnessProtocol
    ) -> CodexAppServerChannelMetadata {
        CodexAppServerChannelMetadata(
            id: "deepseek", runtimeID: "deepseek", title: "DeepSeek Harness", provider: "deepseek",
            type: type, protocolName: protocolName, enabled: enabled,
            gatewayWSURL: "ws://127.0.0.1:7777/api/harness/ws",
            gatewayAvailable: true, managed: false, experimental: false, lifecycle: "shared_native_client",
            bridge: nil,
            methods: ["session/list", "session/follow", "session/page", "session/prompt"],
            capabilities: ["history": true, "streaming": true, "approval": true]
        )
    }
}

private actor HarnessProbeForbiddenTransportState {
    var connects = 0

    func recordConnect() {
        connects += 1
    }
}

private final class HarnessProbeForbiddenTransport: CodexAppServerTransport {
    private let state = HarnessProbeForbiddenTransportState()

    func connect(url: URL, token: String) async throws {
        await state.recordConnect()
        throw CodexAppServerSessionRuntimeError.gatewayUnavailable
    }

    func send(_ text: String) async throws {}
    func receive() async throws -> String? { nil }
    func close() async {}
    func connectCallCount() async -> Int { await state.connects }
}

/// 总是失败的 RPC 传输替身。
///
/// 用来把"上游失败"与"没有数据"这两件事分开：如果被测方法把失败吞成空列表，
/// 断言就会看到"成功但为空"，这正是要挡住的那类静默降级。
final class FailingHarnessRPCTransport: HarnessRPCTransport {
    private let error: Error
    private(set) var callCount = 0

    init(error: Error) {
        self.error = error
    }

    func call(_ request: HarnessRPCRequest) async throws -> HarnessJSONValue {
        callCount += 1
        throw error
    }
}

/// 记录"有没有被当成 prompt 发出去"的替身。
///
/// guidance 被拒的正确证据不是"返回 false"（那可能是空实现），而是**一次 prompt 都没发生**。
@MainActor
private final class GuidanceProbeSink {
    private(set) var count = 0

    func record(sessionID: String, requestID: String, text: String) async {
        count += 1
    }
}

/// 可控的原生客户端替身：用来证明分发路径、并制造单 runtime 失败。
@MainActor
final class FakeHarnessSessionClient: HarnessSessionClient {
    struct SelectedModel: Equatable {
        let sessionID: String
        let provider: String
        let model: String
        let effort: String?
    }

    var sessionsPageResult: Result<SessionsPage, Error> = .success(SessionsPage(sessions: []))
    var searchResult: Result<ThreadSearchPage, Error> = .success(ThreadSearchPage(results: []))
    var modelOptionsResult: Result<[CodexAppServerModelOption], Error> = .success([])
    var channelAvailableResult: Result<Bool, Error> = .success(true)
    var modelOptionsGate: (() async -> Void)?

    private(set) var sessionsPageCallCount = 0
    private(set) var searchCallCount = 0
    private(set) var modelOptionsCallCount = 0
    private(set) var channelAvailableCallCount = 0
    private(set) var shutdownCallCount = 0
    var eventClientFactory: ((SessionID) -> any SessionWebSocketClient)?

    func makeEventClient(sessionID: SessionID) -> any SessionWebSocketClient {
        if let eventClientFactory { return eventClientFactory(sessionID) }
        return HarnessSessionWebSocketClient(
            endpoint: "http://127.0.0.1:8787", token: "fixture", sessionID: sessionID,
            submission: HarnessSubmissionController(
                sendPrompt: { _, _, _ in }, sendCancel: { _ in }
            )
        )
    }

    func channelAvailable() async throws -> Bool {
        channelAvailableCallCount += 1
        return try channelAvailableResult.get()
    }

    func sessionsPage(
        projectID: String?,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        sessionsPageCallCount += 1
        return try sessionsPageResult.get()
    }

    func sessionsPage(
        workspace: AgentWorkspace,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        sessionsPageCallCount += 1
        return try sessionsPageResult.get()
    }

    func controlledGlobalSessionsPage(cursor: String?, limit: Int?) async throws -> SessionsPage {
        sessionsPageCallCount += 1
        return try sessionsPageResult.get()
    }

    func searchSessions(query: String, cursor: String?, limit: Int?) async throws -> ThreadSearchPage {
        searchCallCount += 1
        return try searchResult.get()
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw HarnessNativeUnavailableError.notImplemented(operation: "session/read")
    }

    func modelOptions() async throws -> [CodexAppServerModelOption] {
        modelOptionsCallCount += 1
        await modelOptionsGate?()
        return try modelOptionsResult.get()
    }

    // MARK: - H07 写路径

    var createSessionResult: Result<HarnessCreatedSession, Error> =
        .success(HarnessCreatedSession(sessionID: "created-fixture", agentPreset: nil))
    var writeFailure: Error?
    private(set) var createSessionCallCount = 0
    private(set) var selectModelCallCount = 0
    private(set) var submitPromptCallCount = 0
    private(set) var cancelCallCount = 0
    private(set) var submittedRequestIDs: [String] = []
    private(set) var createdCWDs: [String] = []
    private(set) var selectedModels: [SelectedModel] = []
    private(set) var cancelledSessionIDs: [String] = []

    func createSession(cwd: String, sessionID: String?) async throws -> HarnessCreatedSession {
        createSessionCallCount += 1
        createdCWDs.append(cwd)
        if let writeFailure { throw writeFailure }
        return try createSessionResult.get()
    }

    func selectModel(
        sessionID: String,
        provider: String,
        model: String,
        reasoningEffort: String?
    ) async throws {
        selectModelCallCount += 1
        selectedModels.append(.init(
            sessionID: sessionID,
            provider: provider,
            model: model,
            effort: reasoningEffort
        ))
        if let writeFailure { throw writeFailure }
    }

    func submitPrompt(
        sessionID: String,
        requestID: String,
        text: String,
        mode: String,
        clientTimeZone: String?
    ) async throws {
        submitPromptCallCount += 1
        submittedRequestIDs.append(requestID)
        if let writeFailure { throw writeFailure }
    }

    func cancelSession(sessionID: String) async throws {
        cancelCallCount += 1
        cancelledSessionIDs.append(sessionID)
        if let writeFailure { throw writeFailure }
    }

    func shutdownForHostSwitch() async {
        shutdownCallCount += 1
    }

    // MARK: - 宿主级事件

    private(set) var startHostEventsCallCount = 0
    private(set) var stopHostEventsCallCount = 0
    private(set) var hostPendingInteractionsCount = 0
    private var hostEventsSink: (@MainActor (AgentEvent) -> Void)?
    private var hostFailureSink: (@MainActor (String) -> Void)?

    // MARK: - 历史分页

    var messagesPageResult: Result<HistoryMessagesPage, Error> =
        .success(HistoryMessagesPage(messages: []))
    private(set) var messagesPageCallCount = 0

    @MainActor
    func messagesPage(
        sessionID: String,
        before: String?,
        limit: Int?,
        loadMode: HistoryMessagesPage.LoadMode
    ) async throws -> HistoryMessagesPage {
        messagesPageCallCount += 1
        return try messagesPageResult.get()
    }

    @MainActor
    func historyTurnItemsPage(
        sessionID: String,
        continuation: HistoryTurnItemsContinuation
    ) async throws -> HistoryTurnItemsPage {
        throw HarnessNativeUnavailableError.unsupported(operation: "historyTurnItemsPage")
    }

    @MainActor
    func latestTurnHistoryPage(sessionID: String) async throws -> HistoryMessagesPage? {
        nil
    }

    func setHostInteractionSinks(
        events: (@MainActor (AgentEvent) -> Void)?,
        changed: (@MainActor () -> Void)?,
        rejected: (@MainActor (String, String, String, String) -> Void)?,
        failed: (@MainActor (String) -> Void)?
    ) {
        hostEventsSink = events
        hostRejectionSink = rejected
        hostFailureSink = failed
    }

    private var hostRejectionSink: (@MainActor (String, String, String, String) -> Void)?

    /// 造一次"应答未以接受收场"，验证装配方把**结论与原因**都接进了失败处理入口。
    func emitHostRejection(sessionID: String, eventID: String, outcome: String, message: String) {
        hostRejectionSink?(sessionID, eventID, outcome, message)
    }

    /// 造一次宿主级观察终止，验证装配方把错误传到当前宿主的 UI。
    func emitHostFailure(message: String) {
        hostFailureSink?(message)
    }

    func startHostEvents() {
        startHostEventsCallCount += 1
    }

    func stopHostEvents() async {
        stopHostEventsCallCount += 1
    }

    func hostPendingInteractions() -> [HarnessInteractionStore.PendingInteraction] {
        hostPendingInteractionsCount += 1
        return []
    }

    /// 造一条宿主级事件，验证装配方真的把 sink 接上了。
    func emitHostEvent(_ event: AgentEvent) {
        hostEventsSink?(event)
    }
}

private extension HarnessNativeRoutingSeamTests {
    @MainActor
    func waitUntilCondition(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while !condition() {
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                XCTFail("等待条件超时", file: file, line: line)
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor
    func waitForHarnessOpenStream(
        stream: FakeHarnessStreamTransport,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> String {
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            for frame in stream.sentFrames {
                if case .open(let streamID, let endpoint, _) = frame,
                   endpoint == HarnessWireEndpoint.sessionFollow {
                    return streamID
                }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("等待 session/follow 订阅超时", file: file, line: line)
        throw MockError.unimplemented
    }
}

@MainActor
private final class DeferredHarnessConfiguration {
    private let config: CodexAppServerConfigResponse
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    init(_ config: CodexAppServerConfigResponse) {
        self.config = config
    }

    var isWaiting: Bool { continuation != nil }

    func read() async -> CodexAppServerConfigResponse {
        if !released {
            await withCheckedContinuation { continuation = $0 }
        }
        return config
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class LiveConfigStubState: @unchecked Sendable {
    private let lock = NSLock()
    private var currentConfig: CodexAppServerConfigResponse
    private var readError: AgentAPIError?
    private var _configRequestCount = 0

    init(currentConfig: CodexAppServerConfigResponse) {
        self.currentConfig = currentConfig
    }

    var configRequestCount: Int {
        lock.withLock { _configRequestCount }
    }

    func setConfig(_ config: CodexAppServerConfigResponse) {
        lock.withLock { currentConfig = config }
    }

    func setReadError(_ error: AgentAPIError?) {
        lock.withLock { readError = error }
    }

    func recordConfigRead() throws -> CodexAppServerConfigResponse {
        try lock.withLock {
            _configRequestCount += 1
            if let readError { throw readError }
            return currentConfig
        }
    }
}

private final class LiveConfigStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var state: LiveConfigStubState?
    private static var versionData = Data()

    static func install(state: LiveConfigStubState, versionData: Data) {
        lock.withLock {
            self.state = state
            self.versionData = versionData
        }
    }

    static func reset() {
        lock.withLock {
            state = nil
            versionData = Data()
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (state, versionData) = Self.lock.withLock { (Self.state, Self.versionData) }
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body: Data
        let status: Int
        switch url.path {
        case "/api/version":
            status = 200
            body = versionData
        case "/api/app-server/config":
            if let config = try? state?.recordConfigRead(), let encoded = try? JSONEncoder().encode(config) {
                status = 200
                body = encoded
            } else {
                status = 500
                body = Data("{}".utf8)
            }
        default:
            status = 404
            body = Data("{}".utf8)
        }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class AutoInitializeAppServerTransport: CodexAppServerTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var inboundQueue: [String] = []
    private var receiveWaiter: CheckedContinuation<String?, Error>?
    private var isClosed = false

    func connect(url: URL, token: String) async throws {}

    func send(_ text: String) async throws {
        if let request = try? decodeAppServerRequest(text), request.method == "initialize" {
            let idJSON: String
            switch request.id {
            case .int(let value): idJSON = "\(value)"
            case .string(let value): idJSON = "\"\(value)\""
            case .null: idJSON = "null"
            }
            pushInbound(#"{"id":\#(idJSON),"result":{"userAgent":"fixture"}}"#)
        }
    }

    func receive() async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            let next: String?? = lock.withLock {
                if !inboundQueue.isEmpty {
                    return .some(inboundQueue.removeFirst())
                }
                if isClosed {
                    return .some(nil)
                }
                receiveWaiter = continuation
                return nil
            }
            if let next {
                continuation.resume(returning: next)
            }
        }
    }

    func close() async {
        let waiter: CheckedContinuation<String?, Error>? = lock.withLock {
            isClosed = true
            let existing = receiveWaiter
            receiveWaiter = nil
            return existing
        }
        waiter?.resume(returning: nil)
    }

    private func pushInbound(_ text: String) {
        let waiter: CheckedContinuation<String?, Error>? = lock.withLock {
            if let existing = receiveWaiter {
                receiveWaiter = nil
                return existing
            }
            inboundQueue.append(text)
            return nil
        }
        waiter?.resume(returning: text)
    }
}

private final class OpenSessionGateRPCTransport: HarnessRPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var methods: [String] = []
    private var nextError: Error?

    var recordedMethods: [String] {
        lock.withLock { methods }
    }

    func setNextError(_ error: Error?) {
        lock.withLock { nextError = error }
    }

    func call(_ request: HarnessRPCRequest) async throws -> HarnessJSONValue {
        let error = lock.withLock { () -> Error? in
            methods.append(request.method)
            return nextError
        }
        if let error {
            throw error
        }
        return .object(["ok": .bool(true)])
    }
}
