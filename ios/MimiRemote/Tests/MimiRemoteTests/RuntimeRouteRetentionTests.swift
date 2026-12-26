import XCTest
@testable import MimiRemote

/// #784：回前台后 bundle 重建不能丢掉「会话属于哪个 Runtime」，Claude 会话的请求不能默认落到 Codex，
/// 重新授权也不能为别的 Runtime 的会话翻列表。
@MainActor
final class RuntimeRouteRetentionTests: XCTestCase {
    func testRoutesSurviveBundleRebuildAfterBackgroundCredentialSuspension() async throws {
        let suiteName = "RuntimeRouteRetentionTests.Background.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profile = ConnectionProfile(
            id: "mac-a",
            displayName: "当前 Mac",
            endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: nil
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v1")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        defaults.set(profile.endpoint, forKey: "agentd.endpoint")
        let keychain = TestKeychainOperations()
        keychain.setData(Data("token-a".utf8), account: "agentd-profile.mac-a")
        let store = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain))

        let beforeBackground = store.runtimeBundle(endpoint: store.connectionEndpoint, token: store.token)
        beforeBackground.routes.remember("claude", for: "claude-selected")

        store.suspendCredentialsForBackground()
        try await store.restoreCredentialsForForeground()
        let afterForeground = store.runtimeBundle(endpoint: store.connectionEndpoint, token: store.token)

        XCTAssertFalse(beforeBackground === afterForeground, "回后台清凭据仍会重建 bundle")
        XCTAssertEqual(afterForeground.routes.runtimeProvider(for: "claude-selected"), "claude")
        XCTAssertTrue(try afterForeground.runtime(forSessionID: "claude-selected") === afterForeground.claude)
    }

    func testRememberMissingKeepsLearnedRoutesAndSkipsSessionsWithoutKnownRuntime() {
        let routes = AppServerRuntimeRouteStore()
        routes.remember("codex", for: "learned")
        let sessions = [
            makeSession(id: "learned", projectID: "p", title: "t", status: "history", source: "claude", runtimeProvider: "claude"),
            makeSession(id: "explicit", projectID: "p", title: "t", status: "history", source: "vscode", runtimeProvider: "claude"),
            makeSession(id: "by-source", projectID: "p", title: "t", status: "history", source: "claude"),
            makeSession(id: "unknown-source", projectID: "p", title: "t", status: "history", source: "vscode"),
            makeSession(id: "blank", projectID: "p", title: "t", status: "history", source: " ")
        ]

        routes.rememberMissing(sessions)

        XCTAssertEqual(routes.runtimeProvider(for: "learned"), "codex", "网络学到的路由不被本地快照覆盖")
        XCTAssertEqual(routes.runtimeProvider(for: "explicit"), "claude")
        XCTAssertEqual(routes.runtimeProvider(for: "by-source"), "claude")
        XCTAssertNil(routes.runtimeProvider(for: "unknown-source"), "认不出 Runtime 时不替它写成 Codex")
        XCTAssertNil(routes.runtimeProvider(for: "blank"))
    }

    /// 评审 #786：路由只在同一档案内沿用。换到另一台 Mac 后同名会话不能沿用旧档案的 Runtime，
    /// 旧 bundle 迟到的列表写入也只落在旧档案的表里。
    func testProfileSwitchUsesSeparateRoutesAndOldBundleWritesStayInOldProfile() async throws {
        let suiteName = "RuntimeRouteRetentionTests.ProfileSwitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("http://100.64.0.10:8787", forKey: "agentd.endpoint")
        let keychain = TestKeychainOperations(itemData: Data("token-a".utf8))
        let store = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain))
        let profileARoutes = store.runtimeRoutesForActiveHost()
        let profileABundle = store.runtimeBundle(endpoint: store.connectionEndpoint, token: store.token)
        XCTAssertTrue(profileABundle.routes === profileARoutes)
        profileARoutes.remember("claude", for: "shared-id")

        try await store.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787/",
            token: "token-b",
            profileTarget: .newProfile(id: "mac-b", displayName: "工作室 Mac")
        ))
        profileABundle.routes.remember("claude", for: "late-from-a")
        let profileBRoutes = store.runtimeRoutesForActiveHost()
        let profileBBundle = store.runtimeBundle(endpoint: store.connectionEndpoint, token: store.token)

        XCTAssertFalse(profileBRoutes === profileARoutes)
        XCTAssertTrue(profileBBundle.routes === profileBRoutes)
        XCTAssertNil(profileBRoutes.runtimeProvider(for: "shared-id"))
        XCTAssertNil(profileBRoutes.runtimeProvider(for: "late-from-a"))
        XCTAssertTrue(try profileBBundle.runtime(forSessionID: "shared-id") === profileBBundle.codex)
    }

    func testRememberMissingFromCarriesKnownRoutesWithoutOverwriting() {
        let previous = AppServerRuntimeRouteStore()
        previous.remember("claude", for: "carried")
        previous.remember("claude", for: "conflict")
        let next = AppServerRuntimeRouteStore()
        next.remember("codex", for: "conflict")

        next.rememberMissing(from: previous)

        XCTAssertEqual(next.runtimeProvider(for: "carried"), "claude")
        XCTAssertEqual(next.runtimeProvider(for: "conflict"), "codex")
        next.removeAll()
        XCTAssertNil(next.runtimeProvider(for: "carried"))
    }

    func testSessionStoreFillsRoutesForSessionsKnownBeforeTheirRuntimeList() throws {
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore())

        // 冷启动恢复快照或回前台时，Claude 会话先回到 Store，Claude 列表还没拉。
        store.upsert(makeSession(
            id: "claude-restored", projectID: "proj", title: "restored", status: "history",
            source: "claude", runtimeProvider: "claude"
        ))

        XCTAssertEqual(appStore.runtimeRoutesForActiveHost().runtimeProvider(for: "claude-restored"), "claude")
        let bundle = appStore.runtimeBundle(endpoint: "http://127.0.0.1:8787", token: "token")
        XCTAssertTrue(try bundle.runtime(forSessionID: "claude-restored") === bundle.claude)
    }

    func testCodexRuntimeSkipsReauthorizationListingForThreadOwnedByAnotherRuntime() async throws {
        let project = AgentProject(id: "proj_route_owner", name: "Owner", path: "/tmp/proj_route_owner")
        let transport = FakeCodexAppServerTransport()
        let codex = CodexAppServerSessionRuntime(
            endpoint: "http://localhost:8787", token: "test-token",
            transportFactory: { transport },
            configProvider: {
                makeDirectAppServerConfig(project: project, allowedMethods: [
                    "initialize", "initialized", "thread/list", "thread/read", "thread/turns/list"
                ])
            }
        )
        let claude = CodexAppServerSessionRuntime(
            endpoint: "http://localhost:8787", token: "test-token", runtimeProvider: "claude"
        )
        let session = makeSession(
            id: "claude_owned", projectID: project.id, title: "claude", status: "history",
            source: "claude", runtimeProvider: "claude"
        )
        await codex.rememberForkedSession(session)
        let routes = AppServerRuntimeRouteStore()
        routes.remember("claude", for: session.id)
        let bundle = AppServerRuntimeBundle(codexRuntime: codex, claudeRuntime: claude, routes: routes)
        for _ in 0..<200 {
            if await codex.threadRuntimeOwnerLookup != nil { break }
            await Task.yield()
        }
        let lookupInstalled = await codex.threadRuntimeOwnerLookup != nil
        XCTAssertTrue(lookupInstalled, "bundle 应把路由查询注入 Runtime")

        let page = Task {
            try await codex.messagesPageFromTurnPages(
                sessionID: session.id, before: nil, limit: 20, loadMode: .economy, projects: [project],
                canHydrateTurnItems: false, recoveringInterruptedTurnID: nil
            )
        }
        let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initialize.id, result: #"{"userAgent":"fake","platformFamily":"macos"}"#)
        let rejected = try await waitForFakeAppServerRequest(transport, method: "thread/turns/list")
        let sentAtRejection = await transport.sentMessages().count
        transportErrorResponse(
            transport, id: rejected.id, code: -32080,
            message: "thread/turns/list.threadId 未由当前 gateway 连接授权"
        )
        do {
            _ = try await page.value
            XCTFail("别的 Runtime 的会话应直接报原错误")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("-32080"), "\(error)")
        }
        let methods = await transport.sentMessages().dropFirst(sentAtRejection).compactMap { message -> String? in
            (try? decodeAppServerRequest(message))?.method
        }
        XCTAssertFalse(methods.contains("thread/list"), "不为 Claude 会话翻 Codex 列表：\(methods)")
        withExtendedLifetime(bundle) {}
        await codex.shutdownForHostSwitch()
    }

    func testSessionCWDSurvivesBundleRebuildAndRememberMissingFillsMissingCWD() async throws {
        let suiteName = "RuntimeRouteRetentionTests.CWD.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profile = ConnectionProfile(
            id: "mac-a",
            displayName: "当前 Mac",
            endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: nil
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v1")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        defaults.set(profile.endpoint, forKey: "agentd.endpoint")
        let keychain = TestKeychainOperations()
        keychain.setData(Data("token-a".utf8), account: "agentd-profile.mac-a")
        let store = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain))

        let beforeBackground = store.runtimeBundle(endpoint: store.connectionEndpoint, token: store.token)
        // 先只记住 runtime，再通过会话缓存补齐缺失的 cwd（不能因 runtime 已有而跳过 cwd）。
        beforeBackground.routes.remember("agy", for: "agy-selected")
        let cachedSession = AgentSession(
            id: "agy-selected",
            projectID: "proj-a",
            project: "Project A",
            dir: "/tmp/proj-a",
            title: "Selected",
            status: "running",
            source: "agy",
            runtimeProvider: "agy",
            resumeID: nil,
            createdAt: nil,
            updatedAt: nil
        )
        beforeBackground.routes.rememberMissing([cachedSession])

        store.suspendCredentialsForBackground()
        try await store.restoreCredentialsForForeground()
        let afterForeground = store.runtimeBundle(endpoint: store.connectionEndpoint, token: store.token)

        XCTAssertFalse(beforeBackground === afterForeground)
        XCTAssertEqual(afterForeground.routes.cwd(for: "agy-selected"), "/tmp/proj-a")
        // 新 bundle 构造即同步注入查询闭包，不依赖异步 Task 抢跑。
        let agyRuntime = try afterForeground.runtime(for: "agy")
        let ownerLookupInstalled = await agyRuntime.threadRuntimeOwnerLookup != nil
        let cwdLookupInstalled = await agyRuntime.threadCWDLookup != nil
        XCTAssertTrue(ownerLookupInstalled)
        XCTAssertTrue(cwdLookupInstalled)

        // rememberMissing(from:) 搬运缺失 cwd 且不覆盖已有 cwd；remove / removeAll 同步清理。
        let carried = AppServerRuntimeRouteStore()
        carried.remember(cwd: "/tmp/keep", for: "conflict")
        beforeBackground.routes.remember(cwd: "/tmp/other", for: "conflict")
        carried.rememberMissing(from: beforeBackground.routes)
        XCTAssertEqual(carried.cwd(for: "agy-selected"), "/tmp/proj-a")
        XCTAssertEqual(carried.cwd(for: "conflict"), "/tmp/keep")
        carried.remove(sessionID: "agy-selected")
        XCTAssertNil(carried.cwd(for: "agy-selected"))
        carried.removeAll()
        XCTAssertNil(carried.cwd(for: "conflict"))
    }

    func testReauthorizationAfterBundleRebuildUsesRememberedCWDInsteadOfGlobalList() async throws {
        let project = AgentProject(id: "proj_reauth_cwd", name: "ReauthCWD", path: "/tmp/proj_reauth_cwd")
        let transport = FakeCodexAppServerTransport()
        let methods = ["initialize", "initialized", "thread/list", "thread/read", "thread/turns/list"]
        let config = makeDirectAppServerConfig(
            project: project,
            allowedMethods: methods,
            channels: [
                CodexAppServerChannelMetadata(
                    id: "codex",
                    runtimeID: "codex",
                    title: "Codex",
                    provider: "codex",
                    type: "app_server",
                    protocolName: nil,
                    enabled: true,
                    gatewayWSURL: "ws://127.0.0.1:7777/api/codex/app-server/ws",
                    gatewayAvailable: true,
                    managed: true,
                    experimental: nil,
                    lifecycle: nil,
                    bridge: nil,
                    methods: methods,
                    capabilities: nil
                ),
                CodexAppServerChannelMetadata(
                    id: "agy",
                    runtimeID: "agy",
                    title: "Antigravity",
                    provider: "agy",
                    type: "app_server",
                    protocolName: nil,
                    enabled: true,
                    gatewayWSURL: "ws://127.0.0.1:7777/api/agy/app-server/ws",
                    gatewayAvailable: true,
                    managed: true,
                    experimental: nil,
                    lifecycle: nil,
                    bridge: nil,
                    methods: methods,
                    capabilities: nil
                )
            ]
        )
        let routes = AppServerRuntimeRouteStore()
        routes.remember(AgentSession(
            id: "agy_reauth_target",
            projectID: project.id,
            project: project.name,
            dir: project.path,
            title: "Reauth Target",
            status: "running",
            source: "agy",
            runtimeProvider: "agy",
            resumeID: nil,
            createdAt: nil,
            updatedAt: nil
        ))
        // 模拟回后台清凭据后重建的新 bundle：runtime 内 contextsBySessionID 为空，但 routes 保留了 cwd。
        let bundle = AppServerRuntimeBundle(
            endpoint: "http://localhost:8787",
            token: "test-token",
            preparedConfig: config,
            routes: routes,
            transportFactory: { transport }
        )
        let agy = try bundle.runtime(for: "agy")

        let pageTask = Task {
            try await agy.messagesPageFromTurnPages(
                sessionID: "agy_reauth_target",
                before: nil,
                limit: 20,
                loadMode: .economy,
                projects: [project],
                canHydrateTurnItems: false,
                canRefreshThreadMetadata: true,
                recoveringInterruptedTurnID: nil
            )
        }

        let initReq = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initReq.id, result: #"{"userAgent":"fake","platformFamily":"macos"}"#)

        let readReq1 = try await waitForFakeAppServerRequest(transport, method: "thread/read")
        let afterFirstRead = await transport.sentMessages().count
        transportErrorResponse(
            transport,
            id: readReq1.id,
            code: -32080,
            message: "thread/read.threadId 未由当前 gateway 连接授权"
        )

        let listReq = try await waitForFakeAppServerRequest(transport, method: "thread/list", after: afterFirstRead)
        XCTAssertEqual(
            listReq.params?.objectValue?["cwd"]?.stringValue,
            project.path,
            "回前台重建 bundle 后重授权应按记住的 cwd 走目录列表，不能退化为无 cwd 全局扫描"
        )
        XCTAssertNil(
            listReq.params?.objectValue?["sourceKinds"],
            "目录作用域重授权不应退化为 controlledGlobalThreadList"
        )
        let afterList = await transport.sentMessages().count
        transportResponse(transport, id: listReq.id, result: """
        {"data":[{"id":"agy_reauth_target","cwd":"\(project.path)","name":"Reauth Target","updatedAt":1700000010,"status":{"type":"idle"}}],"nextCursor":null}
        """)

        let readReq2 = try await waitForFakeAppServerRequest(transport, method: "thread/read", after: afterList)
        transportResponse(transport, id: readReq2.id, result: """
        {"thread":{"id":"agy_reauth_target","cwd":"\(project.path)","name":"Reauth Target","updatedAt":1700000010,"status":{"type":"idle"}}}
        """)

        let turnsReq = try await waitForFakeAppServerRequest(transport, method: "thread/turns/list", after: afterList)
        transportResponse(transport, id: turnsReq.id, result: """
        {"data":[{"id":"turn-done","status":"completed","items":[{"id":"msg-1","type":"agentMessage","text":"DONE"}]}],"nextCursor":null}
        """)

        let page = try await pageTask.value
        XCTAssertEqual(page.messages.last?.content, "DONE")
        XCTAssertEqual(page.turnStates.last?.lifecycle, .completed)
        withExtendedLifetime(bundle) {}
        await bundle.shutdownForHostSwitch()
    }

    func testReauthorizationFallsBackToGlobalListWhenRememberedCWDIsOutsideAllowlist() async throws {
        let project = AgentProject(id: "proj_reauth_main", name: "Main", path: "/tmp/proj_reauth_main")
        let worktreePath = "/tmp/proj_reauth_main-wt"
        let transport = FakeCodexAppServerTransport()
        let methods = ["initialize", "initialized", "thread/list", "thread/read", "thread/turns/list"]
        let config = makeDirectAppServerConfig(
            project: project,
            allowedMethods: methods,
            channels: [
                CodexAppServerChannelMetadata(
                    id: "codex",
                    runtimeID: "codex",
                    title: "Codex",
                    provider: "codex",
                    type: "app_server",
                    protocolName: nil,
                    enabled: true,
                    gatewayWSURL: "ws://127.0.0.1:7777/api/codex/app-server/ws",
                    gatewayAvailable: true,
                    managed: true,
                    experimental: nil,
                    lifecycle: nil,
                    bridge: nil,
                    methods: methods,
                    capabilities: nil
                ),
                CodexAppServerChannelMetadata(
                    id: "agy",
                    runtimeID: "agy",
                    title: "Antigravity",
                    provider: "agy",
                    type: "app_server",
                    protocolName: nil,
                    enabled: true,
                    gatewayWSURL: "ws://127.0.0.1:7777/api/agy/app-server/ws",
                    gatewayAvailable: true,
                    managed: true,
                    experimental: nil,
                    lifecycle: nil,
                    bridge: nil,
                    methods: methods,
                    capabilities: nil
                )
            ]
        )
        let routes = AppServerRuntimeRouteStore()
        routes.remember(AgentSession(
            id: "agy_wt_target",
            projectID: project.id,
            project: project.name,
            dir: worktreePath,
            title: "Worktree Target",
            status: "running",
            source: "agy",
            runtimeProvider: "agy",
            resumeID: nil,
            createdAt: nil,
            updatedAt: nil
        ))
        let bundle = AppServerRuntimeBundle(
            endpoint: "http://localhost:8787",
            token: "test-token",
            preparedConfig: config,
            routes: routes,
            transportFactory: { transport }
        )
        let agy = try bundle.runtime(for: "agy")

        let pageTask = Task {
            try await agy.messagesPageFromTurnPages(
                sessionID: "agy_wt_target",
                before: nil,
                limit: 20,
                loadMode: .economy,
                projects: [project],
                canHydrateTurnItems: false,
                canRefreshThreadMetadata: true,
                recoveringInterruptedTurnID: nil
            )
        }

        let initReq = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initReq.id, result: #"{"userAgent":"fake","platformFamily":"macos"}"#)

        let readReq1 = try await waitForFakeAppServerRequest(transport, method: "thread/read")
        let afterFirstRead = await transport.sentMessages().count
        transportErrorResponse(
            transport,
            id: readReq1.id,
            code: -32080,
            message: "thread/read.threadId 未由当前 gateway 连接授权"
        )

        let listReq = try await waitForFakeAppServerRequest(transport, method: "thread/list", after: afterFirstRead)
        XCTAssertNil(
            listReq.params?.objectValue?["cwd"],
            "不在项目白名单内的 worktree 目录应继续安全回退到受控全局列表"
        )
        XCTAssertNotNil(listReq.params?.objectValue?["sourceKinds"])
        let afterList = await transport.sentMessages().count
        transportResponse(transport, id: listReq.id, result: """
        {"data":[{"id":"agy_wt_target","cwd":"\(worktreePath)","name":"Worktree Target","updatedAt":1700000010,"status":{"type":"idle"}}],"nextCursor":null}
        """)

        let readReq2 = try await waitForFakeAppServerRequest(transport, method: "thread/read", after: afterList)
        transportResponse(transport, id: readReq2.id, result: """
        {"thread":{"id":"agy_wt_target","cwd":"\(worktreePath)","name":"Worktree Target","updatedAt":1700000010,"status":{"type":"idle"}}}
        """)

        let turnsReq = try await waitForFakeAppServerRequest(transport, method: "thread/turns/list", after: afterList)
        transportResponse(transport, id: turnsReq.id, result: """
        {"data":[{"id":"turn-wt","status":"completed","items":[{"id":"msg-wt","type":"agentMessage","text":"WT_DONE"}]}],"nextCursor":null}
        """)

        let page = try await pageTask.value
        XCTAssertEqual(page.messages.last?.content, "WT_DONE")
        XCTAssertEqual(page.turnStates.last?.lifecycle, .completed)
        withExtendedLifetime(bundle) {}
        await bundle.shutdownForHostSwitch()
    }
}
