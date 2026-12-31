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
        let oldSkill = client.skill("claude", cwd: "/workspace/old")
        XCTAssertTrue(store.isUnlistedClaudeSkill(name: oldSkill.name, path: oldSkill.path, for: current))

        let started = expectation(description: "forced refresh started")
        client.holdFirstRPC = started
        let pending = Task { await store.refreshClaudeSkills(current, forceReload: true) }
        await fulfillment(of: [started], timeout: 4)
        let key = current.catalogKey
        XCTAssertNotNil(store.claudeSkillCatalogs[key]?.requestID)
        XCTAssertNil(store.claudeSkillCatalogs[key]?.errorMessage)
        XCTAssertFalse(store.isUnlistedClaudeSkill(name: oldSkill.name, path: oldSkill.path, for: current))
        try XCTUnwrap(client.firstRPC).resume(throwing: URLError(.timedOut))
        await pending.value

        XCTAssertEqual(store.conversationSkills(for: current).map(\.path), paths)
        XCTAssertNil(store.claudeSkillCatalogs[key]?.requestID)
        XCTAssertFalse(try XCTUnwrap(store.claudeSkillCatalogs[key]?.errorMessage).isEmpty)
        XCTAssertFalse(store.isUnlistedClaudeSkill(name: oldSkill.name, path: oldSkill.path, for: current))
        await store.refreshClaudeSkills(current, forceReload: true)
        XCTAssertEqual(client.rpcPaths.count, 3)
        XCTAssertNil(store.claudeSkillCatalogs[key]?.errorMessage)
        XCTAssertEqual(store.conversationSkills(for: current).map(\.path), paths)
        XCTAssertTrue(store.isUnlistedClaudeSkill(name: oldSkill.name, path: oldSkill.path, for: current))
    }

    func testDraftSkillHintRequiresFreshNonemptyClaudeListAndCurrentSelection() async throws {
        let client = SkillCatalogClient()
        let store = makeStore(client)
        let claude = session("claude")
        let codex = session("codex", id: "other")
        store.upsert(claude)
        store.upsert(codex)
        select(claude, in: store)
        let current = try request(store, for: claude)
        let key = current.catalogKey
        let selected = client.skill("claude")
        let sameName = client.skill("claude", cwd: "/workspace/other")
        XCTAssertFalse(store.isUnlistedClaudeSkill(name: selected.name, path: selected.path, for: current))
        await store.refreshClaudeSkills(current)
        XCTAssertFalse(store.isUnlistedClaudeSkill(name: selected.name, path: selected.path, for: current))
        XCTAssertTrue(store.isUnlistedClaudeSkill(name: sameName.name, path: sameName.path, for: current))

        XCTAssertTrue(store.isUnlistedClaudeSkill(name: selected.name.uppercased(), path: selected.path, for: current))
        XCTAssertTrue(store.isUnlistedClaudeSkill(name: "manual", path: selected.path, for: current))

        let original = try XCTUnwrap(store.claudeSkillCatalogs[key]?.snapshot)
        store.claudeSkillCatalogs[key]?.snapshot = ClaudeSkillSnapshot(
            canonicalCWD: original.canonicalCWD, skills: [], loadedAt: Date()
        )
        XCTAssertFalse(store.isUnlistedClaudeSkill(name: selected.name, path: selected.path, for: current))
        store.claudeSkillCatalogs[key]?.snapshot = ClaudeSkillSnapshot(
            canonicalCWD: original.canonicalCWD, skills: [sameName], loadedAt: .distantPast
        )
        XCTAssertFalse(store.isUnlistedClaudeSkill(name: selected.name, path: selected.path, for: current))
        store.claudeSkillCatalogs[key]?.snapshot = ClaudeSkillSnapshot(
            canonicalCWD: original.canonicalCWD, skills: [sameName], loadedAt: Date()
        )
        XCTAssertTrue(store.isUnlistedClaudeSkill(name: selected.name, path: selected.path, for: current))
        store.claudeSkillCatalogs[key]?.snapshot = original
        XCTAssertFalse(store.isUnlistedClaudeSkill(name: selected.name, path: selected.path, for: current))

        select(codex, in: store)
        XCTAssertFalse(store.isUnlistedClaudeSkill(name: sameName.name, path: sameName.path, for: current))
        let other = try request(store, for: codex)
        XCTAssertFalse(store.isUnlistedClaudeSkill(name: sameName.name, path: sameName.path, for: other))
    }

    func testClaudeManualSkillKeepsNameAndPathThroughSelectionAndSend() throws {
        let path = "/workspace/.claude/skills/build/SKILL.md"
        let skill = SkillCapability(name: "build", description: "Run build", scope: "repo", path: path, enabled: true)
        let manual = CodexAppServerUserInput.skill(name: "Build", path: path)
        let otherPath = "/other/.claude/skills/build/SKILL.md"
        let other = CodexAppServerUserInput.skill(name: skill.name, path: otherPath)
        var state = ComposerState()
        state.draft = "check"
        state.addManualSkill(manual)
        state.addManualSkill(other)
        XCTAssertTrue(state.selectedSkillPaths(in: [skill], requiresExactName: true).isEmpty)
        XCTAssertNil(state.skillAttachmentIndex(for: skill, requiresExactName: true))
        XCTAssertFalse(skill.matchesAttachment(name: "Build", path: path, requiresExactName: true))
        let metadata = SkillVisualMetadata(name: "Build", path: path, skills: [skill], allowsNameFallback: false)
        XCTAssertEqual(metadata.displayName, "Build")
        XCTAssertNil(metadata.description)
        XCTAssertEqual(SkillVisualMetadata(
            name: skill.name, path: path, skills: [skill], allowsNameFallback: false
        ).description, "Run build")
        XCTAssertNil(SkillVisualMetadata(
            name: skill.name, path: otherPath, skills: [skill], allowsNameFallback: false
        ).description)

        state.addAttachment(.skill(name: skill.name, path: path))
        XCTAssertEqual(state.selectedSkillCount(requiresExactName: true), 3)
        XCTAssertEqual(state.selectedSkillPaths(in: [skill], requiresExactName: true), [path])
        let selected = try XCTUnwrap(state.skillAttachmentIndex(for: skill, requiresExactName: true))
        XCTAssertEqual(selected, 2)
        state.removeAttachment(at: selected)
        XCTAssertEqual(state.attachments, [manual, other])
        let submitted = try XCTUnwrap(state.takeDraftForSubmit(isLoading: false))
        XCTAssertEqual(submitted.payload.input, [.text("check"), manual, other])
        let firstSkill = try XCTUnwrap(submitted.payload.input.dropFirst().first)
        XCTAssertEqual(firstSkill.jsonValue, .object([
            "type": .string("skill"), "name": .string("Build"), "path": .string(path)
        ]))
    }

    func testManualSkillRequestRejectsChangedSelectionDirectoryRuntimeAndReopenedSheet() {
        let store = makeStore(SkillCatalogClient())
        let first = session("claude")
        let second = session("claude", id: "second")
        store.upsert(first)
        store.upsert(second)
        select(first, in: store)
        func target(_ runtime: String = "claude", cwd: String? = "/workspace/link") -> ManualSkillInputRequest.Target {
            .init(selection: store.currentSelectionLease(), runtimeProvider: runtime, cwd: cwd)
        }
        let request = ManualSkillInputRequest(target: target())
        XCTAssertTrue(request.accepts(target(), presentedID: request.id))
        XCTAssertFalse(request.accepts(target("codex"), presentedID: request.id))
        XCTAssertFalse(request.accepts(target(cwd: "/other"), presentedID: request.id))
        XCTAssertFalse(request.accepts(nil, presentedID: request.id))
        XCTAssertFalse(request.accepts(target(), presentedID: nil))
        let reopened = ManualSkillInputRequest(target: target())
        XCTAssertFalse(request.accepts(target(), presentedID: reopened.id))

        store.commitSelection(projectID: second.projectID, sessionID: second.id, reason: .notification)
        XCTAssertFalse(request.accepts(target(), presentedID: request.id))
        select(first, in: store)
        XCTAssertFalse(request.accepts(target(), presentedID: request.id))

        // 没有可用目录时仍允许手填。
        let manual = ManualSkillInputRequest(target: target(cwd: nil))
        XCTAssertTrue(manual.accepts(target(cwd: nil), presentedID: manual.id))
    }

    func testSkillCardDescribesAttachmentWithoutClaimingInvocationInEitherLanguage() {
        let skill = SkillCapability(
            name: "build", description: "Run build", scope: "repo",
            path: "/workspace/.claude/skills/build/SKILL.md", enabled: true, displayName: "Build project"
        )
        let manual = SkillVisualMetadata(name: "Build", path: skill.path, skills: [skill], allowsNameFallback: false)
        let listed = SkillVisualMetadata(capability: skill)
        XCTAssertEqual(manual.messageDetail, L10n.text("ui.skill_attachment"))
        XCTAssertEqual(manual.messageAccessibilityLabel, L10n.format("ui.skill_attachment_value", "Build"))
        XCTAssertEqual(listed.messageDetail, "Run build")
        XCTAssertEqual(listed.messageAccessibilityLabel, L10n.format("ui.skill_attachment_value", "Build project"))

        for (language, detail, label) in [
            (AppLanguage.english, "Skill attachment", "Skill attachment, Build"),
            (AppLanguage.simplifiedChinese, "技能附件", "技能附件 Build")
        ] {
            XCTAssertEqual(L10n.text("ui.skill_attachment", language: language), detail)
            let template = L10n.text("ui.skill_attachment_value", language: language)
            XCTAssertEqual(L10n.formatTemplate(template, arguments: [manual.displayName]), label)
        }
    }

    func testRefreshedClaudeSkillRequiresMatchingNameAndPathWhileCodexKeepsPathSelection() {
        let path = "/workspace/skills/build/SKILL.md"
        let old = SkillCapability(name: "Build", description: nil, scope: "repo", path: path, enabled: true)
        let fresh = SkillCapability(name: "build", description: "Current", scope: "repo", path: path, enabled: true)
        var state = ComposerState()
        state.addAttachment(.skill(name: old.name, path: path))
        XCTAssertEqual(state.selectedSkillPaths(in: [old], requiresExactName: true), [path])
        XCTAssertTrue(state.selectedSkillPaths(in: [fresh], requiresExactName: true).isEmpty)
        XCTAssertFalse(fresh.matchesAttachment(name: old.name, path: old.path, requiresExactName: true))
        XCTAssertTrue(fresh.matchesAttachment(name: old.name, path: old.path, requiresExactName: false))
        XCTAssertEqual(state.selectedSkillPaths(in: [fresh], requiresExactName: false), [path])
        XCTAssertEqual(state.skillAttachmentIndex(for: fresh, requiresExactName: false), 0)
        XCTAssertEqual(SkillVisualMetadata(
            name: old.name, path: path, skills: [fresh], allowsNameFallback: true
        ).description, "Current")
        XCTAssertEqual(SkillVisualMetadata(
            name: fresh.name, path: "/other/SKILL.md", skills: [fresh], allowsNameFallback: true
        ).description, "Current")
        XCTAssertEqual(state.attachments, [.skill(name: old.name, path: path)])
    }

    func testManualSkillOnlySkipsExactNewDuplicatesAndKeepsRestoredDraft() {
        var state = ComposerState()
        let skill = CodexAppServerUserInput.skill(name: "build", path: "/a/SKILL.md")
        state.addManualSkill(skill)
        state.addManualSkill(skill)
        XCTAssertEqual(state.attachments, [skill])
        state.restoreDraftSnapshot(ComposerDraftSnapshot(
            text: "keep", attachments: [skill, skill], voiceDraftNeedsReview: false
        ))
        state.addManualSkill(skill)
        let sameName = CodexAppServerUserInput.skill(name: "build", path: "/b/SKILL.md")
        let samePath = CodexAppServerUserInput.skill(name: "Build", path: "/a/SKILL.md")
        state.addManualSkill(sameName)
        state.addManualSkill(samePath)
        XCTAssertEqual(state.attachments, [skill, skill, sameName, samePath])
        XCTAssertEqual(state.draft, "keep")
        XCTAssertEqual(state.selectedSkillCount(requiresExactName: true), 3)
        XCTAssertEqual(state.selectedSkillCount(requiresExactName: false), 2)
    }

    func testSkillSearchCanBeClearedAfterRefreshShrinksCatalogFromEightToSeven() {
        let skills = (1...8).map { index in
            SkillCapability(name: "tool-\(index)", description: nil, scope: "repo",
                            path: "/skills/tool-\(index)/SKILL.md", enabled: true)
        }
        let query = "tool-8"
        XCTAssertTrue(SkillSelectionContent.showsSearchField(skillCount: skills.count, searchText: ""))
        XCTAssertEqual(SkillSelectionContent.filteredSkills(skills, searchText: query), [skills[7]])
        let refreshed = Array(skills.dropLast())
        XCTAssertTrue(SkillSelectionContent.filteredSkills(refreshed, searchText: query).isEmpty)
        XCTAssertTrue(SkillSelectionContent.showsSearchField(skillCount: refreshed.count, searchText: query))
        XCTAssertEqual(SkillSelectionContent.filteredSkills(refreshed, searchText: ""), refreshed)
        XCTAssertFalse(SkillSelectionContent.showsSearchField(skillCount: refreshed.count, searchText: ""))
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
