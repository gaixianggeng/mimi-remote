import XCTest
@testable import MimiRemote

@MainActor
final class ClaudeSkillCatalogTests: XCTestCase {
    func testSameWorkspaceKeepsCodexAndClaudeCatalogsSeparate() async throws {
        let client = SkillCatalogClient()
        let store = makeStore(client)
        let codex = session("codex")
        let claude = session("claude")
        store.upsert(codex)
        store.upsert(claude)

        select(codex, in: store)
        await store.refreshCapabilities()
        let codexRequest = try request(store, for: codex)
        XCTAssertEqual(store.conversationSkills(for: codexRequest).map(\.name), ["codex-review"])

        select(claude, in: store)
        let claudeRequest = try request(store, for: claude)
        XCTAssertTrue(store.conversationSkills(for: claudeRequest).isEmpty)
        await store.refreshClaudeSkills(claudeRequest)

        XCTAssertEqual(client.resolvePaths, ["/workspace/link"])
        XCTAssertEqual(client.rpcPaths, ["/workspace/canonical"])
        XCTAssertEqual(store.conversationSkills(for: claudeRequest).map(\.name), ["claude-review"])
        XCTAssertEqual(store.conversationSkills(for: codexRequest).map(\.name), ["codex-review"])
        XCTAssertEqual(store.capabilityList?.skills.map(\.name), ["codex-review"])
        XCTAssertNil(store.capabilityErrorMessage)
    }

    func testFailedRefreshRetainsVerifiedSkillsUntilRetrySucceeds() async throws {
        let client = SkillCatalogClient()
        let store = makeStore(client)
        let claude = session("claude")
        store.upsert(claude)
        select(claude, in: store)
        let current = try request(store, for: claude)
        await store.refreshClaudeSkills(current)
        let paths = store.conversationSkills(for: current).map(\.path)
        XCTAssertEqual(paths.count, 1)

        let started = expectation(description: "forced refresh started")
        client.holdFirstRPC = started
        let pending = Task { await store.refreshClaudeSkills(current, forceReload: true) }
        await fulfillment(of: [started], timeout: 4)
        let key = current.catalogKey
        XCTAssertNotNil(store.claudeSkillCatalogs[key]?.requestID)
        XCTAssertNil(store.claudeSkillCatalogs[key]?.errorMessage)
        try XCTUnwrap(client.firstRPC).resume(throwing: URLError(.timedOut))
        await pending.value

        XCTAssertEqual(store.conversationSkills(for: current).map(\.path), paths)
        XCTAssertNil(store.claudeSkillCatalogs[key]?.requestID)
        XCTAssertFalse(try XCTUnwrap(store.claudeSkillCatalogs[key]?.errorMessage).isEmpty)
        await store.refreshClaudeSkills(current, forceReload: true)
        XCTAssertEqual(client.rpcPaths.count, 3)
        XCTAssertNil(store.claudeSkillCatalogs[key]?.errorMessage)
        XCTAssertEqual(store.conversationSkills(for: current).map(\.path), paths)
    }

    func testLateClaudeFailureCannotFinishNewSelectionAtSamePath() async throws {
        let client = SkillCatalogClient()
        let store = makeStore(client)
        let first = session("claude", id: "first")
        let second = session("claude", id: "second")
        store.upsert(first)
        store.upsert(second)
        select(first, in: store)
        let firstRequest = try request(store, for: first)
        let firstStarted = expectation(description: "first Claude request started")
        client.holdFirstRPC = firstStarted

        let pending = Task { await store.refreshClaudeSkills(firstRequest) }
        await fulfillment(of: [firstStarted], timeout: 4)
        XCTAssertNotNil(client.firstRPC)
        select(second, in: store)
        let secondRequest = try request(store, for: second)
        XCTAssertEqual(firstRequest.scope, secondRequest.scope)
        await store.refreshClaudeSkills(secondRequest)
        client.firstRPC?.resume(throwing: MockError.unimplemented)
        await pending.value

        XCTAssertEqual(client.rpcPaths, ["/workspace/canonical", "/workspace/canonical"])
        XCTAssertEqual(store.conversationSkills(for: secondRequest).map(\.name), ["claude-review"])
        XCTAssertNil(store.claudeSkillCatalogs[secondRequest.catalogKey]?.errorMessage)
        XCTAssertNil(store.claudeSkillCatalogs[secondRequest.catalogKey]?.requestID)
    }

    func testRetargetedAliasResolvesBeforeSharingSkillsWithNewSelectionOrHistory() async throws {
        let client = SkillCatalogClient()
        let store = makeStore(client)
        let first = session("claude", id: "first")
        let second = session("claude", id: "second")
        store.upsert(first)
        store.upsert(second)
        select(first, in: store)
        let firstRequest = try request(store, for: first)
        await store.refreshClaudeSkills(firstRequest)
        let firstSkills = store.conversationSkills(for: firstRequest)
        XCTAssertEqual(firstSkills.map(\.path), ["/workspace/canonical/.claude/skills/review/SKILL.md"])
        let frozen = ConversationTimelineFrozenRowContext(
            skills: firstSkills, skillScope: firstRequest.scope, skillSessionID: first.id
        )

        client.resolvedPath = "/workspace/replaced"
        let resolving = expectation(description: "new selection resolves the shared alias")
        client.holdResolve = resolving
        let loading = expectation(description: "skills load from the replacement directory")
        client.holdFirstRPC = loading
        select(second, in: store)
        let secondRequest = try request(store, for: second)
        XCTAssertEqual(firstRequest.scope, secondRequest.scope)
        XCTAssertTrue(store.conversationSkills(for: secondRequest).isEmpty)
        let relatedRequest = try request(store, for: first)
        XCTAssertTrue(frozen.resolvedSkills(
            for: relatedRequest.scope, sessionID: first.id,
            currentClaudeSkills: store.conversationSkills(for: relatedRequest)
        ).isEmpty)

        let pending = Task { await store.refreshClaudeSkills(secondRequest) }
        await fulfillment(of: [resolving], timeout: 4)
        XCTAssertTrue(store.conversationSkills(for: secondRequest).isEmpty)
        client.resolveContinuation?.resume(returning: client.resolvedWorkspace)
        await fulfillment(of: [loading], timeout: 4)
        XCTAssertTrue(store.conversationSkills(for: secondRequest).isEmpty)
        client.firstRPC?.resume(returning: [client.skill("claude", cwd: client.resolvedPath)])
        await pending.value
        XCTAssertEqual(store.conversationSkills(for: secondRequest).map(\.path), [
            "/workspace/replaced/.claude/skills/review/SKILL.md"
        ])

        select(first, in: store)
        let returnedRequest = try request(store, for: first)
        XCTAssertTrue(store.conversationSkills(for: returnedRequest).isEmpty)
        await store.refreshClaudeSkills(returnedRequest)
        XCTAssertEqual(client.resolvePaths, Array(repeating: "/workspace/link", count: 3))
        XCTAssertEqual(client.rpcPaths, ["/workspace/canonical", "/workspace/replaced"])
        XCTAssertEqual(store.conversationSkills(for: returnedRequest).map(\.path), [
            "/workspace/replaced/.claude/skills/review/SKILL.md"
        ])
    }

    func testTimelineMetadataCannotSurviveDirectoryRuntimeOrHostChange() {
        let host = HostScope(profileID: "profile", installationID: "install", generation: 1)
        let scope = ConversationSkillScope(hostScope: host, runtimeProvider: "claude", cwd: "/workspace")
        let skill = SkillCapability(name: "review", description: nil, scope: "repo",
                                    path: "/workspace/.claude/skills/review/SKILL.md", enabled: true)
        let frozen = ConversationTimelineFrozenRowContext(skills: [skill], skillScope: scope, skillSessionID: "same")
        XCTAssertEqual(frozen.resolvedSkills(for: scope, sessionID: "same"), [skill])
        XCTAssertTrue(frozen.resolvedSkills(for: scope, sessionID: "other").isEmpty)
        for changedScope in [
            ConversationSkillScope(hostScope: host, runtimeProvider: "claude", cwd: "/other"),
            ConversationSkillScope(hostScope: host, runtimeProvider: "codex", cwd: "/workspace"),
            ConversationSkillScope(
                hostScope: HostScope(profileID: "profile", installationID: "other-install", generation: 2),
                runtimeProvider: "claude", cwd: "/workspace"
            )
        ] {
            XCTAssertTrue(frozen.resolvedSkills(for: changedScope, sessionID: "same").isEmpty)
        }
    }

    func testClaudeRequiresItsOwnMethodDeclaration() async {
        let project = AgentProject(id: "fixture", name: "Fixture", path: "/workspace")
        let config = makeDirectAppServerConfig(
            project: project,
            allowedMethods: ["initialize", "skills/list"],
            channels: [
                makeCodexChannelMetadata(),
                CodexAppServerChannelMetadata(
                    id: "claude", runtimeID: "claude", title: "Claude", provider: "anthropic",
                    type: "claude_code_bridge", protocolName: "app_server_jsonrpc_stdio_v1",
                    gatewayWSURL: "ws://127.0.0.1:7777/api/app-server/ws?runtime=claude",
                    gatewayAvailable: true, managed: false, experimental: false, lifecycle: "persistent",
                    bridge: nil, methods: nil, capabilities: nil
                )
            ]
        )
        let claudeTransport = FakeCodexAppServerTransport()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:7777", token: "fixture",
            runtimeProvider: "claude", transportFactory: { claudeTransport }, configProvider: { config }
        )
        do {
            _ = try await runtime.claudeSkills(
                workspace: AgentWorkspace(id: project.id, name: project.name, path: project.path), forceReload: false
            )
            XCTFail("An older Claude channel does not inherit the Codex methods")
        } catch {
            XCTAssertTrue(error is ClaudeSkillCatalogError)
        }
        let requests = await claudeTransport.sentMessages()
        XCTAssertTrue(requests.isEmpty)
    }

    func testRoutingSendsCanonicalCWDAndRejectsUnrelatedEntries() async throws {
        let project = AgentProject(id: "fixture", name: "Fixture", path: "/workspace")
        let config = makeDirectAppServerConfig(
            project: project,
            channels: [makeCodexChannelMetadata(), makeClaudeChannelMetadata(methods: ["initialize", "initialized", "skills/list"])]
        )
        let codexTransport = FakeCodexAppServerTransport()
        let claudeTransport = FakeCodexAppServerTransport()
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(
            codexRuntime: CodexAppServerSessionRuntime(
                endpoint: "http://127.0.0.1:7777", token: "fixture",
                runtimeProvider: "codex", transportFactory: { codexTransport }, configProvider: { config }
            ),
            claudeRuntime: CodexAppServerSessionRuntime(
                endpoint: "http://127.0.0.1:7777", token: "fixture",
                runtimeProvider: "claude", transportFactory: { claudeTransport }, configProvider: { config }
            )
        )
        let workspace = AgentWorkspace(id: "managed", name: "Managed", path: "/workspace/managed")
        let pending = Task { try await client.claudeSkills(workspace: workspace, forceReload: true) }
        let initRequest = try await waitForFakeAppServerRequest(claudeTransport, method: "initialize")
        transportResponse(claudeTransport, id: initRequest.id, result: #"{"userAgent":"fixture"}"#)
        let skillRequest = try await waitForFakeAppServerRequest(claudeTransport, method: "skills/list", after: 1)
        XCTAssertEqual(skillRequest.params?.objectValue?["cwds"]?.arrayValue?.compactMap(\.stringValue), [workspace.path])
        XCTAssertEqual(skillRequest.params?.objectValue?["forceReload"]?.boolValue, true)
        transportResponse(
            claudeTransport, id: skillRequest.id,
            result: #"{"data":[{"cwd":"/workspace/other","skills":[{"name":"other","path":"/workspace/other/.claude/skills/other/SKILL.md"}]}]}"#
        )
        let skills = try await pending.value
        XCTAssertTrue(skills.isEmpty)
        let codexMessages = await codexTransport.sentMessages()
        XCTAssertTrue(codexMessages.isEmpty)
    }

    private func makeStore(_ client: SkillCatalogClient) -> SessionStore {
        SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
                     logStore: LogStore(), clientFactory: { client })
    }

    private func session(_ runtime: String, id: SessionID? = nil) -> AgentSession {
        AgentSession(id: id ?? runtime, projectID: "fixture", project: "Fixture", dir: "/workspace/link",
                     title: runtime, status: "history", source: runtime, resumeID: nil,
                     createdAt: .distantPast, updatedAt: .distantPast)
    }

    private func select(_ session: AgentSession, in store: SessionStore) {
        store.commitSelection(projectID: session.projectID, sessionID: session.id, reason: .userOpen)
    }

    private func request(_ store: SessionStore, for session: AgentSession) throws -> ConversationSkillRequest {
        let scope = store.conversationSkillScope(for: session, runtimeProvider: session.source, fallbackCWD: nil)
        return try XCTUnwrap(store.conversationSkillRequest(for: scope, displayedSessionID: session.id))
    }
}

private final class SkillCatalogClient: SessionStoreAPIClient {
    var holdFirstRPC: XCTestExpectation?
    var resolvedPath = "/workspace/canonical"
    var holdResolve: XCTestExpectation?
    var resolveContinuation: CheckedContinuation<AgentWorkspace, Error>?

    var resolvedWorkspace: AgentWorkspace {
        AgentWorkspace(id: "fixture", name: "Fixture", path: resolvedPath)
    }
    var firstRPC: CheckedContinuation<[SkillCapability], Error>?
    private(set) var resolvePaths: [String] = []
    private(set) var rpcPaths: [String] = []

    func capabilities(path: String?, forceReload: Bool) async throws -> CapabilityListResponse {
        CapabilityListResponse(path: path, skills: [skill("codex")], mcpServers: [], plugins: [])
    }

    func resolveWorkspace(path: String) async throws -> AgentWorkspace {
        resolvePaths.append(path)
        if let holdResolve {
            self.holdResolve = nil
            return try await withCheckedThrowingContinuation { continuation in
                resolveContinuation = continuation
                holdResolve.fulfill()
            }
        }
        return resolvedWorkspace
    }

    func claudeSkills(workspace: AgentWorkspace, forceReload: Bool) async throws -> [SkillCapability] {
        rpcPaths.append(workspace.path)
        if let holdFirstRPC {
            self.holdFirstRPC = nil
            return try await withCheckedThrowingContinuation { continuation in
                self.firstRPC = continuation
                holdFirstRPC.fulfill()
            }
        }
        return [skill("claude", cwd: workspace.path)]
    }

    func skill(_ runtime: String, cwd: String = "/workspace/canonical") -> SkillCapability {
        SkillCapability(name: "\(runtime)-review", description: nil, scope: "repo",
                        path: "\(cwd)/.\(runtime)/skills/review/SKILL.md", enabled: true)
    }

    func projects() async throws -> [AgentProject] { [] }
    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] { [] }
    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse { throw MockError.unimplemented }
    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse { throw MockError.unimplemented }
    func stopSession(id: String) async throws {}
    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] { [] }
}
