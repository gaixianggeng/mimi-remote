import XCTest
@testable import MimiRemote

extension CodexAppServerProtocolTests {
    func testProjectorMapsLiveCollabReceiversWithoutUsingToolItemID() throws {
        let notification = CodexAppServerNotification(method: "item/completed", params: .object([
            "threadId": .string("parent-thread"),
            "turnId": .string("turn-1"),
            "item": .object([
                "id": .string("tool-item-is-not-thread"),
                "type": .string("collabAgentToolCall"),
                "tool": .string("review"),
                "receiverThreadIds": .array([
                    .string("child-a"),
                    .string("child-b"),
                    .string(" child-padded "),
                ]),
                "agentsStates": .object([
                    "child-a": .object([
                        "status": .string("running"),
                        "sessionId": .string("session-a"),
                        "canAcceptDirectInput": .bool(false),
                    ]),
                    "child-b": .object([
                        "status": .string("completed"),
                        "message": .string("done"),
                    ]),
                ]),
            ]),
        ]))

        var projector = CodexAppServerEventProjector()
        guard case .processItemCompleted(let message, let projectedContext, let metadata) = projector.project(notification) else {
            return XCTFail("expected completed activity and live session context")
        }
        let context = try XCTUnwrap(projectedContext)
        XCTAssertEqual(message.content, "done")
        XCTAssertEqual(metadata.sessionID, "parent-thread")
        XCTAssertEqual(context.subagents.map(\.id), ["child-a", "child-b"])
        XCTAssertFalse(context.subagents.contains { $0.id == "tool-item-is-not-thread" })
        XCTAssertFalse(context.subagents.contains { $0.id.contains("padded") })
        XCTAssertEqual(context.subagents[0].parentThreadID, "parent-thread")
        XCTAssertEqual(context.subagents[0].sessionID, "session-a")
        XCTAssertEqual(context.subagents[0].status, "running")
        XCTAssertEqual(context.subagents[0].canAcceptDirectInput, false)
        XCTAssertEqual(context.subagents[1].statusMessage, "done")
    }

    func testContextSubagentsUsesAllReceiversAndNeverToolItemID() async {
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "test"
        )
        let thread: [String: CodexAppServerJSONValue] = [
            "id": .string("parent-thread"),
            "turns": .array([
                .object([
                    "status": .string("completed"),
                    "items": .array([
                        .object([
                            "id": .string("tool-item-is-not-thread"),
                            "type": .string("collabAgentToolCall"),
                            "receiverThreadIds": .array([
                                .string("child-a"),
                                .string("child-b"),
                            ]),
                            "agentsStates": .object([
                                "child-a": .object([
                                    "agentNickname": .string("Noether"),
                                    "agentRole": .string("review"),
                                    "status": .string("running"),
                                    "message": .string("checking"),
                                    "sessionId": .string("session-a"),
                                    "canAcceptDirectInput": .bool(false),
                                ]),
                                "child-b": .object([
                                    "status": .string("completed"),
                                    "canAcceptDirectInput": .bool(true),
                                ]),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
        ]

        let subagents = await runtime.contextSubagents(from: thread, status: "history")

        XCTAssertEqual(subagents.map(\.id), ["child-a", "child-b"])
        XCTAssertFalse(subagents.contains { $0.id == "tool-item-is-not-thread" })
        XCTAssertEqual(subagents[0].parentThreadID, "parent-thread")
        XCTAssertEqual(subagents[0].sessionID, "session-a")
        XCTAssertEqual(subagents[0].nickname, "Noether")
        XCTAssertEqual(subagents[0].role, "review")
        XCTAssertEqual(subagents[0].status, "running")
        XCTAssertEqual(subagents[0].statusMessage, "checking")
        XCTAssertEqual(subagents[0].canAcceptDirectInput, false)
        XCTAssertEqual(subagents[1].canAcceptDirectInput, true)
    }

    func testThreadProjectionRecognizesSourceOnlySubagentAndSnakeCaseOwnership() async throws {
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "test"
        )
        let createdAt = Date(timeIntervalSince1970: 1_780_490_200)
        let sourceOnlyThread: [String: CodexAppServerJSONValue] = [
            "id": .string("source-only-child"),
            "cwd": .string("/tmp/source-only-child"),
            "status": .object(["type": .string("idle")]),
            "created_at": .double(createdAt.timeIntervalSince1970),
            "source": .object(["subAgent": .object(["thread_spawn": .object([:])])]),
        ]

        let sourceOnly = try await runtime.agentSession(
            from: sourceOnlyThread,
            projects: [],
            fallbackProject: nil
        )

        XCTAssertNil(sourceOnly.parentThreadID)
        XCTAssertEqual(sourceOnly.isSubagent, true)
        XCTAssertTrue(sourceOnly.isSubagentThread)
        XCTAssertFalse(sourceOnly.allowsDirectInput, "source-only 子 Agent 缺 capability 时必须 fail-closed")
        XCTAssertEqual(sourceOnly.createdAt, createdAt)
        XCTAssertEqual(sourceOnly.context?.createdAt, createdAt)
        XCTAssertNil(sourceOnly.context?.parentThreadID)
        XCTAssertEqual(sourceOnly.context?.isSubagent, true)

        let snakeCaseParent = try await runtime.agentSession(
            from: [
                "id": .string("snake-case-child"),
                "cwd": .string("/tmp/snake-case-child"),
                "status": .object(["type": .string("idle")]),
                "parent_thread_id": .string("snake-case-parent"),
                "thread_source": .string("SubAgent/worker"),
            ],
            projects: [],
            fallbackProject: nil
        )
        XCTAssertEqual(snakeCaseParent.parentThreadID, "snake-case-parent")
        XCTAssertTrue(snakeCaseParent.isSubagentThread)
        XCTAssertEqual(snakeCaseParent.context?.parentThreadID, "snake-case-parent")
        XCTAssertEqual(snakeCaseParent.context?.subagents.first?.parentThreadID, "snake-case-parent")
    }

    func testThreadProjectionNeverTreatsOrdinaryForkAsSubagent() async throws {
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "test"
        )
        let session = try await runtime.agentSession(
            from: [
                "id": .string("ordinary-fork"),
                "cwd": .string("/tmp/ordinary-fork"),
                "status": .object(["type": .string("idle")]),
                "forkedFromId": .string("root-thread"),
                "threadSource": .string("user"),
                "source": .string("vscode"),
            ],
            projects: [],
            fallbackProject: nil
        )

        XCTAssertNil(session.parentThreadID)
        XCTAssertNotEqual(session.isSubagent, true)
        XCTAssertFalse(session.isSubagentThread)
        XCTAssertTrue(session.allowsDirectInput)
        XCTAssertEqual(session.context?.sources.first(where: { $0.kind == "fork" })?.label, "root-thread")
    }

    func testSparseThreadProjectionDoesNotDowngradeCachedSubagentOwnership() async throws {
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "test"
        )
        let createdAt = Date(timeIntervalSince1970: 1_780_490_300)
        await runtime.handle(CodexAppServerNotification(
            method: "thread/started",
            params: .object([
                "thread": .object([
                    "id": .string("sticky-source-child"),
                    "cwd": .string("/tmp/sticky-source-child"),
                    "status": .object(["type": .string("active")]),
                    "createdAt": .double(createdAt.timeIntervalSince1970),
                    "source": .string("subAgent"),
                ]),
            ])
        ))

        let sparse = try await runtime.agentSession(
            from: [
                "id": .string("sticky-source-child"),
                "cwd": .string("/tmp/sticky-source-child"),
                "status": .object(["type": .string("idle")]),
            ],
            projects: [],
            fallbackProject: nil
        )

        XCTAssertEqual(sparse.createdAt, createdAt)
        XCTAssertEqual(sparse.isSubagent, true)
        XCTAssertTrue(sparse.isSubagentThread)
        XCTAssertEqual(sparse.context?.createdAt, createdAt)
        XCTAssertEqual(sparse.context?.isSubagent, true)
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testAgentSessionOwnershipCodableRemainsBackwardCompatible() throws {
        let legacyJSON = #"{"id":"legacy","project_id":"repo","project":"Repo","dir":"/tmp/repo","title":"Legacy","status":"history","source":"codex"}"#
        let legacy = try JSONDecoder().decode(AgentSession.self, from: Data(legacyJSON.utf8))

        XCTAssertNil(legacy.isSubagent)
        XCTAssertFalse(legacy.isSubagentThread)
        XCTAssertTrue(legacy.allowsDirectInput)

        let child = AgentSession(
            id: "source-child",
            projectID: "repo",
            project: "Repo",
            dir: "/tmp/repo",
            title: "Child",
            status: "history",
            source: "codex",
            resumeID: "source-child",
            createdAt: Date(timeIntervalSince1970: 123),
            updatedAt: nil,
            isSubagent: true
        )
        let roundTrip = try JSONDecoder().decode(
            AgentSession.self,
            from: JSONEncoder().encode(child)
        )
        XCTAssertEqual(roundTrip.isSubagent, true)
        XCTAssertTrue(roundTrip.isSubagentThread)
        XCTAssertFalse(roundTrip.allowsDirectInput)
    }

    func testDataFlowSessionRowRestoresOwnershipFromContext() throws {
        let rowJSON = #"{"id":"row-child","project_id":"repo","project_name":"Repo","project_path":"/tmp/repo","title":"Row child","status":"history","source":"codex","context":{"session_id":"row-child","created_at":789,"parent_thread_id":"row-parent","is_subagent":true}}"#
        let row = try JSONDecoder().decode(DataFlowSessionRow.self, from: Data(rowJSON.utf8))
        let session = AgentSession(row: row)

        XCTAssertEqual(session.createdAt, Date(timeIntervalSinceReferenceDate: 789))
        XCTAssertEqual(session.parentThreadID, "row-parent")
        XCTAssertEqual(session.isSubagent, true)
        XCTAssertTrue(session.isSubagentThread)
        XCTAssertFalse(session.allowsDirectInput)
    }

    func testSessionStoreSparseMergePreservesKnownSubagentOwnership() {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        let createdAt = Date(timeIntervalSince1970: 1_234)
        let knownChild = AgentSession(
            id: "sticky-store-child",
            projectID: "repo",
            project: "Repo",
            dir: "/tmp/repo",
            title: "Known child",
            status: "running",
            source: "codex",
            resumeID: "sticky-store-child",
            createdAt: createdAt,
            updatedAt: nil,
            parentThreadID: "sticky-store-parent",
            isSubagent: true
        )
        store.sessions = [knownChild]

        let sparse = AgentSession(
            id: knownChild.id,
            projectID: knownChild.projectID,
            project: knownChild.project,
            dir: knownChild.dir,
            title: knownChild.title,
            status: "history",
            source: knownChild.source,
            resumeID: knownChild.resumeID,
            createdAt: nil,
            updatedAt: Date()
        )
        store.mergeSessionPage([sparse])

        let merged = store.sessionsByID[knownChild.id]
        XCTAssertEqual(merged?.createdAt, createdAt)
        XCTAssertEqual(merged?.parentThreadID, "sticky-store-parent")
        XCTAssertEqual(merged?.isSubagent, true)
        XCTAssertTrue(merged?.isSubagentThread == true)
    }

    func testWorkspaceFirstPageRefreshKeepsChildCanonicalButHiddenFromTopLevel() {
        let project = makeProject(id: "proj-child-refresh")
        let parent = makeSession(
            id: "refresh-parent",
            projectID: project.id,
            title: "Parent",
            status: "history",
            source: "codex"
        )
        var child = makeSession(
            id: "refresh-child",
            projectID: project.id,
            title: "Child",
            status: "history",
            source: "codex"
        )
        child.parentThreadID = parent.id
        child.isSubagent = true
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [project], sessions: [parent]) }
        )
        store.projects = [project]
        store.sessions = [parent, child]

        let refreshedPage = store.pageSessionsPreservingLoadedWindow(
            [parent],
            projectID: project.id
        )
        store.replaceSessionsIfChanged(with: refreshedPage, projectID: project.id)

        XCTAssertNotNil(store.sessionsByID[child.id], "顶层首屏缺少 child 时不能删除 canonical 父子关系")
        XCTAssertEqual(store.sessions(forProjectID: project.id).map(\.id), [parent.id])
        XCTAssertEqual(store.sessionLibrarySessions.map(\.id), [parent.id])
    }

    func testSessionContextOwnershipSurvivesSparseUpdatesAndCodableRoundTrip() throws {
        let store = SessionContextStore()
        let createdAt = Date(timeIntervalSince1970: 456)
        let child = AgentSession(
            id: "sticky-child",
            projectID: "repo",
            project: "Repo",
            dir: "/tmp/repo",
            title: "Child",
            status: "running",
            source: "codex",
            resumeID: "sticky-child",
            createdAt: createdAt,
            updatedAt: nil,
            parentThreadID: "parent-thread",
            isSubagent: true
        )

        store.upsert(from: child)
        store.upsert(
            SessionContextSnapshot(
                sessionID: child.id,
                status: SessionContextStatus(type: "idle"),
                updatedAt: Date()
            ),
            fallbackSessionID: child.id
        )

        let merged = try XCTUnwrap(store.context(for: child.id))
        XCTAssertEqual(merged.createdAt, createdAt)
        XCTAssertEqual(merged.parentThreadID, "parent-thread")
        XCTAssertEqual(merged.isSubagent, true)

        let roundTrip = try JSONDecoder().decode(
            SessionContextSnapshot.self,
            from: JSONEncoder().encode(merged)
        )
        XCTAssertEqual(roundTrip.createdAt, createdAt)
        XCTAssertEqual(roundTrip.parentThreadID, "parent-thread")
        XCTAssertEqual(roundTrip.isSubagent, true)

        let legacyContextJSON = #"{"session_id":"legacy-context","tasks":[],"sources":[],"subagents":[]}"#
        let legacy = try JSONDecoder().decode(
            SessionContextSnapshot.self,
            from: Data(legacyContextJSON.utf8)
        )
        XCTAssertNil(legacy.createdAt)
        XCTAssertNil(legacy.parentThreadID)
        XCTAssertNil(legacy.isSubagent)
    }

    func testSessionContextStoreMergesUpdatesAndAttachesSubagents() {
        let store = SessionContextStore()
        store.upsert(
            SessionContextSnapshot(
                sessionID: "thr_parent",
                threadID: "thr_parent",
                status: SessionContextStatus(type: "idle"),
                environment: SessionContextEnvironment(
                    id: "local",
                    kind: "local",
                    label: "本地",
                    cwd: "/tmp/parent",
                    provider: "openai"
                ),
                sources: [
                    SessionContextSource(
                        id: "session_source",
                        kind: "session",
                        label: "appServer"
                    ),
                ]
            ),
            fallbackSessionID: nil
        )
        store.upsert(
            SessionContextSnapshot(
                sessionID: "thr_parent",
                status: SessionContextStatus(
                    type: "active",
                    activeFlags: ["waitingOnApproval"]
                ),
                tasks: [
                    SessionContextTask(
                        id: "cmd_1",
                        kind: "command",
                        title: "go test ./...",
                        subtitle: "/tmp/parent",
                        status: "running"
                    ),
                ]
            ),
            fallbackSessionID: nil
        )
        store.upsert(
            SessionContextSnapshot(
                sessionID: "thr_child",
                threadID: "thr_child",
                subagents: [
                    SessionContextSubagent(
                        id: "thr_child",
                        parentThreadID: "thr_parent",
                        sessionID: "session_child",
                        nickname: "Noether",
                        role: "review",
                        status: "running",
                        canAcceptDirectInput: false
                    ),
                ]
            ),
            fallbackSessionID: nil
        )
        store.upsert(
            SessionContextSnapshot(
                sessionID: "thr_child",
                threadID: "thr_child",
                subagents: [
                    SessionContextSubagent(
                        id: "thr_child",
                        status: "completed",
                        statusMessage: "done",
                        canAcceptDirectInput: true
                    ),
                ]
            ),
            fallbackSessionID: nil
        )

        let parent = store.context(for: "thr_parent")
        XCTAssertEqual(parent?.status?.activeFlags, ["waitingOnApproval"])
        XCTAssertEqual(parent?.environment?.cwd, "/tmp/parent")
        XCTAssertEqual(parent?.tasks.first?.title, "go test ./...")
        XCTAssertEqual(parent?.subagents.first?.displayName, "Noether")
        XCTAssertEqual(parent?.subagents.first?.sessionID, "session_child")
        XCTAssertEqual(parent?.subagents.first?.status, "completed")
        XCTAssertEqual(parent?.subagents.first?.statusMessage, "done")
        XCTAssertEqual(parent?.subagents.first?.canAcceptDirectInput, false)
        XCTAssertEqual(
            store.context(for: "codex_thr_parent")?.subagents.first?.id,
            "thr_child"
        )
    }

    func testContextStoreKeepsSubagentApprovalCopyOnParentCatalog() {
        let store = SessionContextStore()
        store.activate(profileID: "profile")
        store.setSubagentPendingApproval(
            parentSessionID: "parent",
            childSessionID: "child",
            approval: ApprovalSummary(
                id: "req-1",
                title: "git push",
                kind: "command",
                count: nil
            ),
            nickname: "Faraday",
            role: "worker"
        )

        let pending = store.context(for: "parent")?.subagents.first
        XCTAssertEqual(pending?.id, "child")
        XCTAssertEqual(pending?.nickname, "Faraday")
        XCTAssertEqual(pending?.status, SessionStatus.waitingForApproval.rawValue)
        XCTAssertEqual(pending?.pendingApproval?.id, "req-1")
        XCTAssertEqual(pending?.pendingApproval?.owningSessionID, "child")
        XCTAssertEqual(pending?.pendingApproval?.parentSessionID, "parent")
        XCTAssertEqual(pending?.pendingApproval?.sourceSubagentNickname, "Faraday")

        store.setSubagentPendingApproval(
            parentSessionID: "parent",
            childSessionID: "child",
            approval: nil
        )
        XCTAssertNil(store.context(for: "parent")?.subagents.first?.pendingApproval)
        XCTAssertNil(store.context(for: "parent")?.subagents.first?.status)
    }

    func testSecondChildApprovalSurvivesPreviousResolutionAndSparseRefresh() {
        let store = SessionContextStore()
        store.activate(profileID: "profile")
        func update(_ id: String?) {
            store.setSubagentPendingApproval(
                parentSessionID: "parent",
                childSessionID: "child",
                approval: id.map { ApprovalSummary(id: $0, title: $0, kind: "command", count: nil) }
            )
        }
        update("first")
        update(nil)
        update("second")
        store.upsert(
            SessionContextSnapshot(
                sessionID: "parent", threadID: "parent",
                subagents: [SessionContextSubagent(id: "child", nickname: "Reviewer")],
                updatedAt: Date()
            ),
            fallbackSessionID: "parent"
        )
        let child = store.context(for: "parent")?.subagents.first
        XCTAssertEqual(child?.pendingApproval?.id, "second")
        XCTAssertEqual(child?.pendingApproval?.owningSessionID, "child")
        XCTAssertEqual(child?.nickname, "Reviewer")
        store.setSubagentPendingApproval(
            parentSessionID: "parent", childSessionID: "child", approval: nil, resolvedApprovalID: "first"
        )
        for parent in ["parent", "codex_parent"] {
            XCTAssertEqual(store.context(for: parent)?.subagents.first?.pendingApproval?.id, "second")
        }
        update(nil)
        for parent in ["parent", "codex_parent"] {
            XCTAssertNil(store.context(for: parent)?.subagents.first?.pendingApproval)
        }
    }

    func testBatchCatalogKeepsOrderAndTerminalStatusOnApprovalClear() {
        let store = SessionContextStore()
        let members = (0..<100).map {
            SessionContextSubagent(id: "member-\($0)", parentThreadID: "parent", status: "completed")
        }
        store.upsert(
            SessionContextSnapshot(sessionID: "parent", threadID: "parent", subagents: members),
            fallbackSessionID: "parent"
        )
        let approval = ApprovalSummary(id: "decision", title: "Review", kind: "command", count: nil)
        store.setSubagentPendingApproval(
            parentSessionID: "parent", childSessionID: "member-32", approval: approval
        )
        store.setSubagentPendingApproval(
            parentSessionID: "parent", childSessionID: "member-32", approval: nil, resolvedApprovalID: approval.id
        )
        for parent in ["parent", "codex_parent"] {
            XCTAssertEqual(store.context(for: parent)?.subagents, members)
        }
    }

    func testContextStorePrefersIncomingSubagentApprovalOverCachedCopy() {
        let store = SessionContextStore()
        store.activate(profileID: "profile")
        store.setSubagentPendingApproval(
            parentSessionID: "parent",
            childSessionID: "child",
            approval: ApprovalSummary(
                id: "req-old",
                title: "old",
                kind: "command",
                count: nil
            ),
            nickname: "Faraday"
        )
        store.upsert(
            SessionContextSnapshot(
                sessionID: "parent",
                threadID: "parent",
                subagents: [
                    SessionContextSubagent(
                        id: "child",
                        parentThreadID: "parent",
                        nickname: "Faraday",
                        status: SessionStatus.waitingForApproval.rawValue,
                        pendingApproval: ApprovalSummary(
                            id: "req-new",
                            title: "new",
                            kind: "command",
                            count: nil,
                            owningSessionID: "child",
                            parentSessionID: "parent",
                            sourceSubagentNickname: "Faraday"
                        )
                    )
                ],
                updatedAt: Date()
            ),
            fallbackSessionID: "parent"
        )

        XCTAssertEqual(store.context(for: "parent")?.subagents.first?.pendingApproval?.id, "req-new")

        store.upsert(
            SessionContextSnapshot(
                sessionID: "parent",
                threadID: "parent",
                subagents: [
                    SessionContextSubagent(
                        id: "child",
                        parentThreadID: "parent",
                        status: "running",
                        clearsPendingApproval: true
                    )
                ],
                updatedAt: Date()
            ),
            fallbackSessionID: "parent"
        )
        XCTAssertNil(store.context(for: "parent")?.subagents.first?.pendingApproval)
    }
}

extension CodexAppServerProtocolTests {
    func testSubAgentActivityProjectsLifecycleIntoParentContext() {
        var projector = CodexAppServerEventProjector()
        let notification = CodexAppServerNotification(method: "item/completed", params: .object([
            "threadId": .string("parent-thread"),
            "turnId": .string("turn-1"),
            "item": .object([
                "id": .string("activity-1"),
                "type": .string("subAgentActivity"),
                "kind": .string("interrupted"),
                "agentThreadId": .string("child-activity"),
                "agentPath": .string("reviewer"),
                "agentNickname": .string("Curie"),
            ]),
        ]))

        guard case .sessionContext(let context, _) = projector.project(notification) else {
            return XCTFail("expected session context from subAgentActivity")
        }
        XCTAssertEqual(context.subagents.map(\.id), ["child-activity"])
        XCTAssertEqual(context.subagents.first?.nickname, "Curie")
        XCTAssertEqual(context.subagents.first?.status, "interrupted")
        XCTAssertEqual(
            SubagentProductStatus.resolve(status: context.subagents.first?.status),
            .cancelled
        )
    }

    func testApprovalSummaryKeepsSubagentAttributionSeparateFromMainSession() {
        let main = ApprovalSummary(
            id: "a-main",
            title: "ls",
            kind: "command",
            count: nil,
            owningSessionID: "parent"
        )
        let child = ApprovalSummary(
            id: "a-child",
            title: "rm -rf /tmp/x",
            kind: "command",
            count: nil,
            owningSessionID: "child",
            parentSessionID: "parent",
            sourceSubagentNickname: "Noether",
            sourceSubagentRole: "review"
        )

        XCTAssertFalse(main.isFromSubagent)
        XCTAssertNil(main.sourceSubagentDisplayName)
        XCTAssertTrue(child.isFromSubagent)
        XCTAssertEqual(child.sourceSubagentDisplayName, "Noether")

        XCTAssertEqual(
            SubagentProductStatus.resolve(status: "pendingInit"),
            .preparing
        )
        XCTAssertEqual(
            SubagentProductStatus.resolve(status: "errored"),
            .failed
        )
        XCTAssertEqual(
            SubagentProductStatus.resolve(status: "running", hasPendingApproval: true),
            .awaitingApproval
        )
        XCTAssertEqual(
            SubagentProductStatus.resolve(status: "shutdown"),
            .closed
        )
    }
}

extension CodexAppServerProtocolTests {
    func testApprovalResolutionUsesOwnerAndTypedRPCID() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        func request(_ owner: String, _ id: CodexAppServerRequestID, _ item: String) -> CodexAppServerServerRequest {
            CodexAppServerServerRequest(
                id: id, method: "item/commandExecution/requestApproval",
                params: .object(["threadId": .string(owner), "itemId": .string(item)])
            )
        }
        let parent = request("parent", .int(7), "same")
        let child = request("child", .string("7"), "same")
        let sibling = request("other", .int(7), "same")
        for approval in [parent, child, sibling] {
            await runtime.rememberPendingApprovalRequest(approval)
        }
        let unknown = await runtime.pendingApproval(sessionID: "unknown", approvalID: "same")
        XCTAssertNil(unknown)
        let lookup = await runtime.pendingApproval(sessionID: "child", approvalID: "same")
        XCTAssertEqual(lookup, child)
        let ambiguous = await runtime.clearResolvedServerRequest(from: CodexAppServerNotification(
            method: "serverRequest/resolved", params: .object(["requestId": .int(7)])
        ))
        XCTAssertTrue(ambiguous.approvalRequests.isEmpty)
        let unique = await runtime.clearResolvedServerRequest(from: CodexAppServerNotification(
            method: "serverRequest/resolved", params: .object(["requestId": .string("7")])
        ))
        XCTAssertEqual(unique.approvalRequests, [child])
        let scoped = await runtime.clearResolvedServerRequest(from: CodexAppServerNotification(
            method: "serverRequest/resolved",
            params: .object(["threadId": .string("parent"), "requestId": .int(7)])
        ))
        XCTAssertEqual(scoped.approvalRequests, [parent])
        let remaining = await runtime.pendingApproval(sessionID: "other", approvalID: "same")
        XCTAssertEqual(remaining, sibling)
        let stale = await runtime.isResolvedServerRequestTombstoned(sibling)
        XCTAssertFalse(stale)
        let next = request("child", .int(8), "same")
        let reusedItem = await runtime.isResolvedServerRequestTombstoned(next)
        XCTAssertFalse(reusedItem)
    }

    func testApprovalAndInputDoNotClearEachOtherByItemAlias() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        let params: CodexAppServerJSONValue = .object(["threadId": .string("child"), "itemId": .string("shared")])
        let approval = CodexAppServerServerRequest(
            id: .int(12), method: "item/commandExecution/requestApproval", params: params
        )
        let input = CodexAppServerServerRequest(
            id: .int(13), method: "item/tool/requestUserInput", params: params
        )
        await runtime.rememberPendingApprovalRequest(approval)
        await runtime.rememberPendingUserInputRequest(input)
        let resolved = await runtime.clearResolvedServerRequest(from: CodexAppServerNotification(
            method: "serverRequest/resolved",
            params: .object(["threadId": .string("child"), "requestId": .int(12), "itemId": .string("shared")])
        ))
        XCTAssertEqual(resolved.approvalRequests, [approval])
        XCTAssertTrue(resolved.userInputRequests.isEmpty)
        let remaining = await runtime.pendingUserInputRequestsByID
        XCTAssertEqual(Array(remaining.values), [input])
    }
}

extension CodexAppServerProtocolTests {
    func testChildApprovalsReachParentWithoutOpeningChildAndSurviveDeferredReplay() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        func approval(_ id: Int64) -> CodexAppServerServerRequest {
            CodexAppServerServerRequest(
                id: .int(id), method: "item/commandExecution/requestApproval",
                params: .object([
                    "threadId": .string("worker"), "turnId": .string("run"),
                    "itemId": .string("item-\(id)"), "command": .string("test")
                ])
            )
        }
        func resolve(_ id: Int64) -> CodexAppServerNotification {
            CodexAppServerNotification(method: "serverRequest/resolved", params: .object([
                "threadId": .string("worker"), "requestId": .int(id)
            ]))
        }
        let stream = await runtime.attachEvents(sessionID: "parent")
        await runtime.handle(approval(1))
        let before = await runtime.activeApprovalTickets
        XCTAssertTrue(before.isEmpty)
        await runtime.handle(CodexAppServerNotification(method: "item/completed", params: .object([
            "threadId": .string("parent"), "turnId": .string("dispatch"),
            "item": .object([
                "id": .string("activity"), "type": .string("subAgentActivity"),
                "agentThreadId": .string("worker"), "kind": .string("started")
            ])
        ])))
        await runtime.handle(approval(2))
        await runtime.handle(approval(2))
        await runtime.handle(resolve(1))
        await runtime.finishAttachedEventStreams(sessionID: "parent")
        var queues: [[SubagentApproval]] = []
        for await event in stream {
            if case .sessionContext(let context, _) = event,
               let tickets = context.subagents.first?.liveApprovals { queues.append(tickets) }
        }
        XCTAssertEqual(queues.map(\.count), [1, 2, 1])
        let last = queues.last?.first
        XCTAssertEqual(last?.approval.id, "item-2")
        XCTAssertEqual(last?.approval.owningSessionID, "worker")
        XCTAssertEqual(last?.approval.parentSessionID, "parent")

        let deferred = await runtime.attachEventsDeferringStateReplay(sessionID: "parent")
        await runtime.completeDeferredStateReplay(sessionID: "parent", token: deferred.token)
        await runtime.handle(resolve(2))
        await runtime.finishAttachedEventStreams(sessionID: "parent")
        var restored: [[SubagentApproval]] = []
        for await event in deferred.events {
            if case .sessionContext(let context, _) = event,
               let tickets = context.subagents.first?.liveApprovals { restored.append(tickets) }
        }
        XCTAssertEqual(restored.map(\.count), [1, 0])
        XCTAssertEqual(restored.first?.first?.id, last?.id)
    }

    func testWorkerReplyBeforeParentLoadNeverReversesMemberOrApprovalOwnership() async throws {
        let reply: [String: CodexAppServerJSONValue] = [
            "type": .string("subAgentActivity"), "kind": .string("interacted"),
            "id": .string("reply"), "agentThreadId": .string("main"), "agentPath": .string("/root")
        ]
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        let worker = try await runtime.agentSession(from: [
            "id": .string("worker"), "parentThreadId": .string("main"),
            "cwd": .string("/project"), "status": .object(["type": .string("idle")]),
            "turns": .array([.object(["id": .string("turn"), "items": .array([.object(reply)])])])
        ], projects: [], fallbackProject: nil)
        XCTAssertEqual(worker.parentThreadID, "main")
        XCTAssertFalse(worker.context?.subagents.contains { $0.id == "main" } == true)
        let historyOwners = await runtime.subagentParentByID
        XCTAssertEqual(historyOwners, ["worker": "main"])

        let live = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        var peer = reply
        peer["agentPath"] = .string("/root/sibling")
        for item in [reply, peer] {
            await live.handle(CodexAppServerNotification(method: "item/completed", params: .object([
                "threadId": .string("worker"), "turnId": .string("turn"), "item": .object(item)
            ])))
            XCTAssertTrue(CodexSubagentItemProjection.contextSubagents(from: item, parentThreadID: "worker").isEmpty)
        }
        let before = await live.subagentParentByID
        XCTAssertTrue(before.isEmpty)
        await live.recordSubagentOwnership(from: [
            "type": .string("subAgentActivity"), "kind": .string("started"), "agentThreadId": .string("worker")
        ], parent: "main")
        let after = await live.subagentParentByID
        XCTAssertEqual(after, ["worker": "main"])
    }

    func testMessageReceiverDoesNotGrantParentApprovalControl() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        for tool in ["sendInput", "sendMessage"] {
            let item: [String: CodexAppServerJSONValue] = [
                "type": .string("collabAgentToolCall"), "tool": .string(tool),
                "receiverThreadIds": .array([.string("other")])
            ]
            await runtime.recordSubagentOwnership(from: item, parent: "parent")
            XCTAssertTrue(CodexSubagentItemProjection.contextSubagents(from: item, parentThreadID: "parent").isEmpty)
        }
        await runtime.recordSubagentOwner(child: "parent", parent: "parent")
        let parents = await runtime.subagentParentByID
        XCTAssertTrue(parents.isEmpty)
        await runtime.recordSubagentOwner(child: "child", parent: "parent")
        await runtime.recordSubagentOwner(child: "parent", parent: "child")
        let cycle = await runtime.subagentParentByID
        XCTAssertEqual(cycle, ["child": "parent"])
    }
}

extension ConversationDataFlowTests {
    func testMemberQuestionsUseOriginalTypedRPCWithoutReplayingOverTheCurrentForm() async throws {
        let project = AgentProject(id: "project", name: "Project", path: "/workspace")
        let transport = FakeCodexAppServerTransport()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1", token: "test", runtimeProvider: "claude",
            transportFactory: { transport },
            configProvider: { makeDirectAppServerConfig(project: project, channels: [makeClaudeChannelMetadata()]) }
        )
        let opening = Task { try await runtime.ensureConnection() }
        let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initialize.id, result: #"{"userAgent":"test","platformFamily":"macos"}"#)
        let source = try await opening.value
        func ask(_ member: String, _ id: CodexAppServerRequestID) -> CodexAppServerServerRequest {
            .init(id: id, method: "item/tool/requestUserInput", params: .object([
                "threadId": .string("parent"), "turnId": .string("t"), "itemId": .string("same"),
                "sourceKind": .string("claude_agent"), "claudeMemberId": .string(member), "questions": .array([])
            ]))
        }
        let a = ask("subagent-a", .int(7)), b = ask("subagent-b", .string("7"))
        let stream = await runtime.attachEvents(sessionID: "parent")
        await runtime.handle(a, from: source)
        await runtime.handle(b, from: source)
        await runtime.handle(a, from: source)
        await runtime.handle(CodexAppServerNotification(method: "serverRequest/replay", params: .object([
            "outstanding": .array([.object(["method": .string(a.method), "id": .int(7), "params": try XCTUnwrap(a.params)])])
        ])))
        await runtime.finishAttachedEventStreams(sessionID: "parent")
        var forms: [AgentUserInputRequest] = []
        for await event in stream {
            if case .userInputRequest(let form, _) = event { forms.append(form) }
        }
        XCTAssertEqual(forms.compactMap(\.sourceMemberID), ["subagent-a", "subagent-b"])
        XCTAssertEqual(forms.map(\.itemID), ["same", "same"])
        let first = try XCTUnwrap(forms.first), second = try XCTUnwrap(forms.last)
        XCTAssertNotEqual(first.id, second.id)
        let ambiguous = await runtime.clearResolvedServerRequest(from: .init(method: "serverRequest/resolved",
            params: .object(["threadId": .string("parent"), "itemId": .string("same")])))
        XCTAssertTrue(ambiguous.userInputRequests.isEmpty)
        let restored = await runtime.pendingInteractionEvents(sessionID: "parent")
        XCTAssertEqual(restored.compactMap { event -> String? in
            if case .userInputRequest(let value, _) = event { return value.id }
            return nil
        }, forms.map(\.id))
        let next = await runtime.remainingPendingUserInputRequest(sessionID: "parent", turnID: "t")
        XCTAssertEqual(next, b)
        await runtime.handle(CodexAppServerNotification(method: "serverRequest/resolved", params: .object([
            "threadId": .string("parent"), "requestId": .int(7)
        ])))
        do {
            try await runtime.respondToUserInput(sessionID: "parent", requestID: first.id, answers: [:])
            XCTFail("A retired request must never be answered through its replacement")
        } catch CodexAppServerSessionRuntimeError.userInputRequestNotFound { }
        try await runtime.respondToUserInput(sessionID: "parent", requestID: second.id, answers: ["q": ["B"]])
        let response = try await waitForFakeAppServerResponse(transport, id: .string("7"))
        XCTAssertEqual(response.id, .string("7"))
        let resolved = await runtime.clearResolvedServerRequest(from: .init(method: "serverRequest/resolved",
            params: .object(["threadId": .string("parent"), "itemId": .string("same")])))
        XCTAssertEqual(resolved.userInputRequests.first?.localID, second.id)
        await runtime.handle(ask("subagent-a", .int(9)), from: source)
        await runtime.retireConnection(source)
        let remaining = await runtime.inputPresentations
        XCTAssertTrue(remaining.isEmpty)
    }

    func testChildTicketRespondsOnceToOriginalRPCAndExpiresWithConnection() async throws {
        let project = AgentProject(id: "project", name: "Project", path: "/workspace")
        let transport = FakeCodexAppServerTransport()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1", token: "test",
            transportFactory: { transport },
            configProvider: { makeDirectAppServerConfig(project: project, allowedMethods: ["initialize", "initialized"]) }
        )
        let opening = Task { try await runtime.ensureConnection() }
        let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initialize.id, result: #"{"userAgent":"fake-codex","platformFamily":"macos"}"#)
        let source = try await opening.value
        func request(_ owner: String, _ id: CodexAppServerRequestID) -> CodexAppServerServerRequest {
            CodexAppServerServerRequest(
                id: id, method: "item/commandExecution/requestApproval",
                params: .object(["threadId": .string(owner), "itemId": .string("same"), "command": .string("test")])
            )
        }
        await runtime.recordSubagentOwner(child: "worker", parent: "main")
        await runtime.handle(request("main", .string("4")), from: source)
        await runtime.handle(request("worker", .int(4)), from: source)
        let live = await runtime.activeApprovalTickets
        let ticket = try XCTUnwrap(live.values.first)
        do {
            try await runtime.respondToSubagentApproval(parent: "other", ticket: ticket, decision: "accept")
            XCTFail("Only the owning parent can reply")
        } catch CodexAppServerSessionRuntimeError.approvalNotFound { }
        try await runtime.respondToSubagentApproval(parent: "main", ticket: ticket, decision: "decline")
        let reply = try await waitForFakeAppServerResponse(transport, id: .int(4))
        XCTAssertEqual(reply.result, .object(["decision": .string("decline")]))
        do {
            try await runtime.respondToSubagentApproval(parent: "main", ticket: ticket, decision: "accept")
            XCTFail("A pending response must not be sent twice")
        } catch CodexAppServerSessionRuntimeError.approvalNotFound { }
        let frames = await transport.sentMessages()
        let replies = try frames.compactMap { frame -> CodexAppServerResponse? in
            guard case .response(let response) = try JSONDecoder().decode(
                CodexAppServerMessage.self, from: Data(frame.utf8)
            ) else { return nil }
            return response
        }
        XCTAssertEqual(replies.map(\.id), [.int(4)])
        await runtime.retireConnection(source)
        await runtime.handle(request("worker", .int(4)), from: source)
        let remaining = await runtime.pendingApprovalRequestsByID
        XCTAssertTrue(remaining.isEmpty)
        do {
            try await runtime.respondToSubagentApproval(parent: "main", ticket: ticket, decision: "accept")
            XCTFail("A retired connection cannot authorize a new decision")
        } catch CodexAppServerSessionRuntimeError.approvalNotFound { }
    }
}

extension CodexAppServerProtocolTests {
    func testHistoryPreservesAllMembersAndIndividualStateWithoutInferringToolSuccess() async throws {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        let ids = (0..<100).map { "worker-\($0)" }
        let receivers = ids.map(CodexAppServerJSONValue.string)
        let dispatch: [String: CodexAppServerJSONValue] = [
            "type": .string("collabAgentToolCall"), "tool": .string("spawnAgent"), "status": .string("completed"),
            "receiverThreadIds": .array(receivers + [.string("worker-0"), .string("main"), .string(" padded ")]),
            "agentNickname": .string("not-a-shared-name"), "prompt": .string("not-a-shared-task"),
            "agentsStates": .object([
                "worker-99": .object(["nickname": .string("Ada"), "role": .string("review"), "status": .string("running")]),
                "worker-33": .string("waiting_for_input")
            ])
        ]
        let activity: [String: CodexAppServerJSONValue] = [
            "type": .string("subAgentActivity"), "kind": .string("completed"),
            "agentThreadId": .string("worker-99"), "agentPath": .string("crew/review")
        ]
        let wait: [String: CodexAppServerJSONValue] = [
            "type": .string("collabAgentToolCall"), "tool": .string("wait"),
            "receiverThreadIds": .array(receivers), "status": .string("completed")
        ]
        let thread: [String: CodexAppServerJSONValue] = [
            "id": .string("main"), "turns": .array([.object(["status": .string("completed"),
                "items": .array([.object(dispatch), .object(activity), .object(wait)])
            ])])
        ]
        let members = await runtime.contextSubagents(from: thread, status: "completed")
        XCTAssertEqual(members.map(\.id), ids)
        guard members.count == 100 else { return }
        XCTAssertEqual(members[0].status, "dispatched")
        XCTAssertNil(members[0].nickname)
        XCTAssertNil(members[0].assignment)
        XCTAssertEqual(SubagentStatusPresentation.productStatus(for: members[33]), .awaitingInput)
        XCTAssertEqual(members[99].nickname, "Ada")
        XCTAssertEqual(members[99].role, "review")
        XCTAssertEqual(members[99].agentPath, "crew/review")
        XCTAssertNil(members[99].statusMessage)
        XCTAssertEqual(members[99].status, "completed")
        let live = CodexSubagentItemProjection.contextSubagents(from: wait, parentThreadID: "main")
        XCTAssertEqual(live.map(\.id), ids)
        XCTAssertEqual(SubagentProductStatus.resolve(status: live.first?.status), .unknown)
        XCTAssertEqual(SubagentProductStatus.resolve(status: "notFound"), .unavailable)
        XCTAssertEqual(SubagentProductStatus.resolve(status: "future"), .unknown)
    }

    func testNestedSpawnSourceAndBoundedAssignment() async throws {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        let session = try await runtime.agentSession(from: [
            "id": .string("child"), "cwd": .string("/workspace"),
            "source": .object(["subAgent": .object(["thread_spawn": .object([
                "parent_thread_id": .string("main"), "agent_nickname": .string("Ada"),
                "agent_role": .string("review"), "agent_path": .string("crew/review")
            ])])])
        ], projects: [], fallbackProject: nil)
        XCTAssertEqual(session.parentThreadID, "main")
        XCTAssertEqual(session.agentNickname, "Ada")
        XCTAssertEqual(session.agentRole, "review")
        XCTAssertEqual(session.context?.subagents.first?.agentPath, "crew/review")
        let dispatch: [String: CodexAppServerJSONValue] = [
            "type": .string("collabAgentToolCall"), "tool": .string("spawnAgent"),
            "receiverThreadIds": .array([.string("child")]), "prompt": .string(String(repeating: "审", count: 1000))
        ]
        let rows = CodexSubagentItemProjection.contextSubagents(from: dispatch, parentThreadID: "main")
        XCTAssertEqual(rows.first?.assignment?.count, 161)
        XCTAssertNil(rows.first?.nickname)
        XCTAssertNil(rows.first?.status)
    }
}

extension ConversationDataFlowTests {
    func testDuplicateMemberUpdatesDoNotPublishAndOldHistoryCannotReopenTerminal() {
        let store = SessionContextStore()
        store.activate(profileID: "one")
        let members = (0..<100).map {
            SessionContextSubagent(id: "member-\($0)", parentThreadID: "main", status: "completed")
        }
        func apply(_ rows: [SessionContextSubagent]) {
            store.upsert(SessionContextSnapshot(sessionID: "main", threadID: "main", subagents: rows, updatedAt: Date()),
                         fallbackSessionID: "main")
        }
        apply(members)
        var changes = 0
        let observation = store.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        for index in 0..<1000 { apply([members[index % members.count]]) }
        apply(members)
        XCTAssertEqual(changes, 0)
        var stale = SessionContextSubagent(id: "member-99", parentThreadID: "main", nickname: "Ada", status: "running")
        stale.isHistory = true
        stale.startsExecution = true
        apply([stale])
        XCTAssertEqual(store.context(for: "main")?.subagents.last?.status, "completed")
        XCTAssertEqual(store.context(for: "main")?.subagents.last?.nickname, "Ada")
        stale.isHistory = false
        apply([stale])
        XCTAssertEqual(store.context(for: "main")?.subagents.last?.status, "running")
        store.activate(profileID: "two")
        XCTAssertNil(store.context(for: "main"))
        store.remove(profileID: "one")
        store.activate(profileID: "one")
        apply([members[99]])
        XCTAssertEqual(store.context(for: "main")?.subagents.count, 1)
    }
}

extension ConversationDataFlowTests {
    func testParentApprovalCardsRespectControlFailuresAndIndependentRequests() async throws {
        let project = makeProject(id: "project-review")
        let parent = makeSession(id: "main", projectID: project.id, title: "Main", status: "running", source: "codex")
        let app = makeIsolatedAppStore()
        app.token = "test-token"
        let client = MockSessionStoreClient(projects: [project], sessions: [parent])
        let socket = MockWebSocketClient()
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                                 clientFactory: { client }, webSocketFactory: { socket })
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(parent)
        await store.selectSession(parent)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)

        func request(_ number: UInt64) -> SubagentApproval {
            let summary = ApprovalSummary(id: "same", title: "verify", kind: "command", count: nil,
                                          owningSessionID: "child", parentSessionID: parent.id)
            return SubagentApproval(id: UUID(), approval: summary, order: number)
        }
        let first = request(1), second = request(2)
        var row = SessionContextSubagent(id: "child", parentThreadID: parent.id, status: "running")
        row.liveApprovals = [first, second]
        let snapshot = SessionContextSnapshot(sessionID: parent.id, threadID: parent.id, subagents: [row])
        let decoded = try JSONDecoder().decode(SessionContextSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertNil(decoded.subagents.first?.liveApprovals)
        store.contextStore.upsert(snapshot, fallbackSessionID: parent.id)
        store.sessionControlStateByID[parent.id] = .observing
        store.decideSubagentApproval(first, decision: "accept")
        XCTAssertTrue(socket.childDecisions.isEmpty)
        store.sessionControlStateByID[parent.id] = .takenOver
        store.decideSubagentApproval(request(3), decision: "accept")
        XCTAssertTrue(socket.childDecisions.isEmpty)
        store.decideSubagentApproval(first, decision: "decline")
        store.decideSubagentApproval(first, decision: "accept")
        store.decideSubagentApproval(second, decision: "accept")
        XCTAssertEqual(socket.childDecisions.map { $0.1 }, [first.id, second.id])
        XCTAssertTrue(socket.sentApprovals.isEmpty)
        guard socket.childDecisions.count == 2 else { return }
        store.clearPendingApprovalDecisions(sessionID: "child")
        XCTAssertTrue(store.isSubagentApprovalPending(first))
        socket.childDecisions[1].3("transport unavailable")
        XCTAssertFalse(store.isSubagentApprovalPending(second))
        XCTAssertTrue(store.isSubagentApprovalPending(first))
        store.decideSubagentApproval(second, decision: "decline")
        XCTAssertEqual(socket.childDecisions.map { $0.1 }, [first.id, second.id, second.id])
        XCTAssertTrue(store.isSubagentApprovalPending(second))
        row.liveApprovals = [second]
        store.reconcileSubagentDecisions([row])
        XCTAssertFalse(store.isSubagentApprovalPending(first))
        XCTAssertTrue(store.isSubagentApprovalPending(second))
        store.disconnectWebSocket()
        XCTAssertTrue(store.contextStore.context(for: parent.id)?.subagents.first?.liveApprovals?.isEmpty == true)
        XCTAssertNil(store.contextStore.context(for: parent.id)?.subagents.first?.pendingApproval)
    }

    func testRelatedReadCannotSwapAnotherChildOrReopenAfterDismissal() async throws {
        let project = makeProject(id: "project-subagent")
        let parent = makeSession(id: "main", projectID: project.id, title: "Main", status: "running", source: "codex")
        let child = makeSession(id: "worker", projectID: project.id, title: "Worker", status: "running", source: "codex")
        let app = makeIsolatedAppStore()
        app.token = "test-token"
        let response = try makeSessionResponse(session: child, recentOutput: nil)
        var stop: (@MainActor () -> Void)?
        let client = MockSessionStoreClient(projects: [project], sessions: [parent], sessionHandler: { id, _ in
            if id == parent.id { return try makeSessionResponse(session: parent, recentOutput: nil) }
            if id == "worker" { stop?() }
            return response
        })
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                                 clientFactory: { client }, webSocketFactory: { MockWebSocketClient() })
        await store.refreshAll(autoAttach: false)
        await store.selectSession(parent)
        stop = { [weak store] in store?.stopRelatedSessionObservation(sessionID: "worker") }
        for id in ["other", "worker"] {
            let relation = SessionContextSubagent(id: id, parentThreadID: parent.id)
            let result = await store.prepareRelatedSession(relation, parentSessionID: parent.id)
            XCTAssertNil(result)
            XCTAssertNil(store.relatedSessionSocket)
            XCTAssertNil(store.sessionsByID[child.id])
        }
        XCTAssertTrue(client.requestedSessionIDs.contains("other"))
        XCTAssertTrue(client.requestedSessionIDs.contains("worker"))
        XCTAssertEqual(store.selectedSessionID, parent.id)
    }
}

extension ConversationDataFlowTests {
    func testReconnectedParentRequiresFreshOwnershipAndReissuesOneTicket() async throws {
        let project = AgentProject(id: "project", name: "Project", path: "/workspace")
        let pool = FakeCodexAppServerTransportPool()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1", token: "test", transportFactory: { pool.make() },
            configProvider: { makeDirectAppServerConfig(project: project, allowedMethods: ["initialize", "initialized"]) }
        )
        func connect(_ index: Int) async throws -> CodexAppServerConnection {
            let opening = Task { try await runtime.ensureConnection() }
            let transport = try await waitForFakeAppServerTransport(in: pool, index: index)
            let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
            transportResponse(transport, id: initialize.id, result: #"{"userAgent":"fake-codex","platformFamily":"macos"}"#)
            return try await opening.value
        }
        let request = CodexAppServerServerRequest(
            id: .int(3), method: "item/commandExecution/requestApproval",
            params: .object(["threadId": .string("worker"), "itemId": .string("same"), "command": .string("ls")])
        )
        let original = try await connect(0)
        await runtime.recordSubagentOwner(child: "worker", parent: "main")
        await runtime.handle(request, from: original)
        let tickets = await runtime.activeApprovalTickets
        let old = try XCTUnwrap(tickets.values.first)
        await runtime.retireConnection(original)
        let fresh = try await connect(1)
        let subscription = await runtime.attachEventsDeferringStateReplay(sessionID: "main")
        await runtime.handle(request, from: fresh)
        let activity: [String: CodexAppServerJSONValue] = [
            "type": .string("subAgentActivity"), "agentThreadId": .string("worker"), "kind": .string("started")
        ]
        let notice = CodexAppServerNotification(method: "item/started", params: .object([
            "threadId": .string("main"), "item": .object(activity)
        ]))
        await runtime.handle(notice, from: original)
        let unverified = await runtime.activeApprovalTickets
        XCTAssertTrue(unverified.isEmpty)
        _ = await runtime.historyMembers([activity], parent: "main")
        await runtime.handle(request, from: fresh)
        await runtime.completeDeferredStateReplay(sessionID: "main", token: subscription.token)
        await runtime.finishAttachedEventStreams(sessionID: "main")
        var restored: [SubagentApproval] = []
        for await event in subscription.events {
            if case .sessionContext(let context, _) = event {
                restored += context.subagents.flatMap { $0.liveApprovals ?? [] }
            }
        }
        XCTAssertEqual(restored.count, 1)
        let current = try XCTUnwrap(restored.first)
        XCTAssertNotEqual(current.id, old.id)
        do {
            try await runtime.respondToSubagentApproval(parent: "main", ticket: old, decision: "accept")
            XCTFail("old approval must stay inactive")
        } catch CodexAppServerSessionRuntimeError.approvalNotFound { }
        try await runtime.respondToSubagentApproval(parent: "main", ticket: current, decision: "decline")
        let transport = try XCTUnwrap(pool.transport(at: 1))
        let reply = try await waitForFakeAppServerResponse(transport, id: request.id)
        XCTAssertEqual(reply.result, .object(["decision": .string("decline")]))
        await runtime.retireConnection(fresh)
    }

    func testParentSeesPendingQuestionWithoutCopyingPrivateFormOrOverridingExecution() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        let question = CodexAppServerServerRequest(
            id: .int(2), method: "item/tool/requestUserInput",
            params: .object(["threadId": .string("worker"), "itemId": .string("question"), "questions": .array([])])
        )
        await runtime.handle(question)
        await runtime.recordSubagentOwner(child: "worker", parent: "main")
        let stream = await runtime.attachEvents(sessionID: "main")
        await runtime.handle(CodexAppServerNotification(
            method: "serverRequest/resolved", params: .object(["threadId": .string("worker"), "requestId": .int(2)])
        ))
        await runtime.finishAttachedEventStreams(sessionID: "main")
        let store = SessionContextStore()
        store.upsert(SessionContextSnapshot(sessionID: "main", subagents: [
            SessionContextSubagent(id: "worker", parentThreadID: "main", status: "running")
        ]), fallbackSessionID: nil)
        var states: [SubagentProductStatus] = []
        for await event in stream {
            if case .userInputRequest = event { XCTFail("form belongs to child") }
            if case .sessionContext(let context, _) = event {
                store.upsert(context, fallbackSessionID: nil)
                if let member = store.context(for: "main")?.subagents.first {
                    states.append(SubagentStatusPresentation.productStatus(for: member))
                }
            }
        }
        XCTAssertEqual(states, [.awaitingInput, .running])
    }
}

extension ConversationDataFlowTests {
    func testNestedMemberRequiresDirectParentAndOnlyObservesOneLeaf() async throws {
        let project = makeProject(id: "nested-project")
        func member(_ id: String, parent: String?) -> AgentSession {
            var session = makeSession(id: id, projectID: project.id, title: id, status: "running",
                                      source: "codex", runtimeProvider: "codex")
            session.parentThreadID = parent
            return session
        }
        let root = member("root", parent: nil)
        let child = member("worker", parent: root.id)
        let leaf = member("leaf", parent: child.id)
        let mismatched = member("other", parent: root.id)
        let app = makeIsolatedAppStore()
        app.token = "test-token"
        let client = MockSessionStoreClient(
            projects: [project], sessions: [root],
            sessionHandler: { id, _ in
                let source = [root, child, leaf, mismatched].first { $0.id == id } ?? root
                return SessionResponse(session: source)
            },
            messagesResult: []
        )
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                                 clientFactory: { client }, webSocketFactory: { MockWebSocketClient() })
        await store.refreshAll(autoAttach: false)
        await store.selectSession(root)
        store.upsert(child)
        let direct = SessionContextSubagent(id: child.id, parentThreadID: root.id)
        let nested = SessionContextSubagent(id: leaf.id, parentThreadID: child.id)
        let wrong = SessionContextSubagent(id: mismatched.id, parentThreadID: child.id)
        store.contextStore.upsert(.init(sessionID: root.id, subagents: [direct]), fallbackSessionID: nil)
        XCTAssertNil(store.relatedParent(nested, parent: child.id, ancestors: [root.id]))
        store.contextStore.upsert(.init(sessionID: child.id, subagents: [nested, wrong]), fallbackSessionID: nil)
        XCTAssertNil(store.relatedParent(.init(id: root.id, parentThreadID: child.id),
                                         parent: child.id, ancestors: [root.id]))
        XCTAssertNil(store.relatedParent(direct, parent: child.id, ancestors: [root.id]))
        XCTAssertNil(store.relatedParent(nested, parent: child.id, ancestors: [root.id, child.id]))
        XCTAssertEqual(store.sessionsByID[child.id]?.parentThreadID, root.id)
        XCTAssertEqual(store.contextStore.context(for: root.id)?.subagents.first?.id, child.id)
        XCTAssertEqual(store.contextStore.context(for: child.id)?.subagents.first?.id, leaf.id)
        XCTAssertEqual(store.selectedSession?.dir, store.sessionsByID[child.id]?.dir)
        XCTAssertEqual(store.relatedParent(nested, parent: child.id, ancestors: [root.id])?.id, child.id)
        let denied = await store.prepareRelatedSession(wrong, parentSessionID: child.id, ancestors: [root.id])
        XCTAssertNil(denied)
        XCTAssertNil(store.relatedSessionSocketID)
        XCTAssertNil(store.sessionsByID[mismatched.id])
        store.observeRelatedSession(child)
        let opened = await store.prepareRelatedSession(nested, parentSessionID: child.id, ancestors: [root.id])
        XCTAssertEqual(opened?.id, leaf.id)
        XCTAssertFalse(opened?.allowsDirectInput == true)
        XCTAssertEqual(store.selectedSessionID, root.id)
        store.stopRelatedSessionObservation(sessionID: child.id)
        XCTAssertEqual(store.relatedSessionSocketID, leaf.id)
        XCTAssertNotNil(store.relatedSessionSocket)
        XCTAssertFalse(store.canSubmitSubagentApproval(parent: child.id))
        var moved = leaf
        moved.parentThreadID = root.id
        store.upsert(moved)
        XCTAssertNil(store.relatedParent(nested, parent: child.id, ancestors: [root.id]))
        store.stopRelatedSessionObservation(sessionID: leaf.id)
        XCTAssertNil(store.relatedSessionSocket)
    }
}

extension ConversationDataFlowTests {
    private func makeBatchContextStore() -> SessionStore {
        SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
    }

    func testThousandSessionPagePublishesOnlyForChanges() {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        var page = (0..<1_000).map { index in
            makeSession(id: "row-\(index)", projectID: "sample", title: "Row", status: "history", source: "codex")
        }
        var publications = 0
        var priorStatus: [String?] = []
        let observation = contexts.objectWillChange.sink {
            publications += 1
            priorStatus.append(contexts.context(for: "row-998")?.status?.type)
        }
        defer { observation.cancel() }

        func ingest() -> UInt64 {
            let start = DispatchTime.now().uptimeNanoseconds
            store.ingestSessionContexts(page)
            return (DispatchTime.now().uptimeNanoseconds - start) / 1_000
        }

        store.ingestSessionContexts([])
        XCTAssertEqual(publications, 0)
        let first = ingest()
        let initialCount = publications
        XCTAssertEqual(initialCount, 1)
        XCTAssertEqual(page.filter { contexts.context(for: $0.id) != nil }.count, page.count)
        let replay = ingest()
        let replayCount = publications - initialCount
        XCTAssertEqual(replayCount, 0)
        page[998].status = "running"
        page[999].status = "waiting_for_input"
        let refresh = ingest()
        let changeCount = publications - initialCount - replayCount
        print("MIMI_CONTEXT_BATCH rows=\(page.count) first_us=\(first) replay_us=\(replay) refresh_us=\(refresh) " +
              "notifications=\(initialCount),\(replayCount),\(changeCount)")
        XCTAssertEqual(changeCount, 1)
        XCTAssertEqual(priorStatus, [nil, "notLoaded"])
        XCTAssertEqual(contexts.context(for: "row-998")?.status?.type, "active")
        XCTAssertEqual(contexts.context(for: "row-999")?.status?.type, "active")

        contexts.updateStatus(sessionID: "row-998", status: "failed")
        XCTAssertEqual(publications, 3)
        XCTAssertEqual(priorStatus, [nil, "notLoaded", "active"])
        XCTAssertEqual(contexts.context(for: "row-998")?.status?.type, "systemError")
    }

    func testBatchPreservesOwnershipAcrossSparseRowsAndProfileSwitches() {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        contexts.activate(profileID: "first")
        let member = SessionContextSubagent(
            id: "child", parentThreadID: "parent", nickname: "Worker", status: "running"
        )
        let child = AgentSession(
            id: "child", projectID: "sample", project: "Sample", dir: "/sample", title: "Child",
            status: "running", source: "codex", resumeID: nil, createdAt: Date(timeIntervalSince1970: 3),
            updatedAt: nil, parentThreadID: "parent", context: SessionContextSnapshot(subagents: [member])
        )
        let sparse = makeSession(id: "child", projectID: "sample", title: "Child", status: "history", source: "codex")
        var publications = 0
        let observation = contexts.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }
        store.ingestSessionContexts([child, sparse])
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(contexts.context(for: child.id)?.createdAt, child.createdAt)
        XCTAssertEqual(contexts.context(for: child.id)?.parentThreadID, "parent")
        XCTAssertEqual(contexts.context(for: child.id)?.isSubagent, true)
        XCTAssertEqual(contexts.context(for: child.id)?.status?.type, "notLoaded")
        XCTAssertEqual(contexts.context(for: "parent")?.subagents.first?.nickname, "Worker")
        XCTAssertEqual(contexts.context(for: "codex_parent")?.subagents.first?.id, child.id)

        contexts.activate(profileID: "second")
        XCTAssertNil(contexts.context(for: "parent"))
        store.ingestSessionContexts([sparse])
        XCTAssertNil(contexts.context(for: child.id)?.parentThreadID)
        contexts.activate(profileID: "first")
        XCTAssertEqual(contexts.context(for: child.id)?.parentThreadID, "parent")
        let beforeRemoval = publications
        contexts.remove(profileID: "first")
        XCTAssertEqual(publications, beforeRemoval + 1)
        XCTAssertNil(contexts.context(for: "codex_parent"))
        XCTAssertNil(contexts.context(for: child.id))
        contexts.activate(profileID: "second")
        XCTAssertNotNil(contexts.context(for: child.id))
    }

    func testRebuildMemberIndexAfterTranscriptEviction() {
        let contexts = SessionContextStore()
        contexts.activate(profileID: "profile")
        let key = ScopedSessionID(profileID: "profile", sessionID: "parent")
        func apply(_ id: String, _ status: String) {
            let member = SessionContextSubagent(id: id, parentThreadID: key.sessionID, status: status)
            contexts.upsert(.init(sessionID: key.sessionID, subagents: [member]), fallbackSessionID: nil)
        }
        apply("old", "completed")
        contexts.turnProgress.remove(scope: key)
        XCTAssertEqual(contexts.context(for: key.sessionID)?.subagents.count, 0)
        apply("replacement", "running")
        apply("replacement", "completed")
        let members = contexts.context(for: key.sessionID)?.subagents
        XCTAssertEqual(members?.map(\.id), ["replacement"])
        XCTAssertEqual(members?.first?.status, "completed")
    }
}

extension ConversationDataFlowTests {
    private func historyRow(_ id: String, status: String = "history",
                            context: SessionContextSnapshot? = nil) -> AgentSession {
        AgentSession(
            id: id, projectID: "sample", project: "Sample", dir: "/sample", title: id, status: status,
            source: "codex", runtimeProvider: "codex", resumeID: id,
            createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2), context: context
        )
    }

    func testContextWindowBoundsListSummariesAndRestoresEvictedRows() throws {
        let store = makeBatchContextStore()
        var identifiers: [String] = []
        let contexts = store.contextStore
        var first: SessionContextSnapshot?
        var original: AgentSession?
        for window in 0..<20 {
            let rows = (0..<100).map { row -> AgentSession in
                let id = "window-\(window)-\(row)"
                let snapshot = SessionContextSnapshot(
                    sessionID: id, threadID: id, isSubagent: false, status: .init(type: "notLoaded"),
                    sources: [.init(id: "session_source", kind: "session", label: "cli", subtitle: nil)],
                    updatedAt: Date(timeIntervalSince1970: 2)
                )
                return historyRow(id, context: row.isMultiple(of: 2) ? snapshot : nil)
            }
            identifiers += rows.map(\.id)
            store.replaceSessionsIfChanged(with: rows, projectID: nil)
            XCTAssertEqual(rows.filter { contexts.context(for: $0.id) != nil }.count, 100)
            if window == 0 {
                original = rows[0]
                first = try XCTUnwrap(contexts.context(for: rows[0].id))
            }
        }
        let retained = identifiers.compactMap { contexts.context(for: $0) }
        XCTAssertEqual(retained.count, 100 + ConversationStore.retainedSessionLimit)
        XCTAssertNil(contexts.context(for: identifiers[0]))
        XCTAssertNotNil(contexts.context(for: "window-18-99"))
        let row = try XCTUnwrap(original)
        store.replaceSessionsIfChanged(with: [row], projectID: nil)
        XCTAssertEqual(contexts.context(for: row.id), first)
        contexts.upsert(.init(sessionID: row.id, status: .init(type: "active")), fallbackSessionID: nil)
        XCTAssertEqual(contexts.context(for: row.id)?.createdAt, row.createdAt)
        XCTAssertEqual(contexts.context(for: row.id)?.threadID, row.resumeID)
        XCTAssertEqual(contexts.context(for: row.id)?.sources.first?.label, "cli")
    }

    func testContextWindowKeepsSelectedQueuedLiveAndParentScopes() {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        let child = SessionContextSnapshot(sessionID: "child", parentThreadID: "root", isSubagent: true,
                                           status: .init(type: "notLoaded"))
        let task = SessionContextTask(id: "item", kind: "pending", title: "Check", status: "running")
        let protected = [
            historyRow("selected"), historyRow("connected"), historyRow("queued"),
            historyRow("running", status: "running"), historyRow("approval", status: "waiting_for_approval"),
            historyRow("input", status: "waiting_for_input"), historyRow("root"), historyRow("codex_root"),
            historyRow("child", context: child), historyRow("task"), historyRow("live"), historyRow("transcript"),
            historyRow("search"), historyRow("progress"), historyRow("pinned")
        ]
        store.replaceSessionsIfChanged(with: protected, projectID: nil)
        store.selectedSessionID = "selected"
        store.connectedSessionID = "connected"
        store.pinnedSessionIDs = ["pinned"]
        store.remoteSessionSearchResults = [historyRow("search")]
        store.queuedRunningTurnsBySessionID["queued"] = [
            QueuedTurnEntry(sessionID: "queued", payload: .init(prompt: "sample"), clientMessageID: "local", intent: .standard)
        ]
        store.conversationStore.replaceMessagesWithoutEquivalenceCheck(
            [ConversationMessage(role: .user, content: "text", createdAt: Date())], sessionID: "transcript"
        )
        contexts.upsert(.init(sessionID: "task", tasks: [task]), fallbackSessionID: nil)
        contexts.updateStatus(sessionID: "live", status: "running")
        _ = contexts.prepareHistory(nil, parent: "progress", earlier: false)
        store.replaceSessionsIfChanged(with: (0..<200).map { historyRow("new-\($0)") }, projectID: nil)
        store.replaceSessionsIfChanged(with: [historyRow("last")], projectID: nil)
        for row in protected {
            XCTAssertNotNil(contexts.context(for: row.id), row.id)
        }
        XCTAssertEqual(contexts.context(for: "task")?.tasks.first?.id, task.id)
        XCTAssertNil(contexts.context(for: "new-0"))
        contexts.upsert(.init(sessionID: "child", tasks: [task]), fallbackSessionID: nil)
        XCTAssertEqual(contexts.context(for: "child")?.parentThreadID, "root")
        XCTAssertEqual(contexts.context(for: "child")?.isSubagent, true)
    }

    func testContextWindowIsScopedAndDoesNotRecycleRicherUpdates() {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        let first = (0..<128).map { historyRow("common-\($0)") }
        contexts.activate(profileID: "one")
        store.replaceSessionsIfChanged(with: first, projectID: nil)
        let custom = SessionContextSource(id: "source_custom", kind: "custom", label: "External", subtitle: nil)
        contexts.upsert(.init(sessionID: "common-0", sources: [custom]), fallbackSessionID: nil)
        store.ingestSessionContexts(first)
        contexts.activate(profileID: "two")
        store.ingestSessionContexts(first)
        store.replaceSessionsIfChanged(with: [], projectID: nil)
        XCTAssertNil(contexts.context(for: "common-0"))
        contexts.activate(profileID: "one")
        XCTAssertEqual(contexts.context(for: "common-0")?.sources.last, custom)
        store.replaceSessionsIfChanged(with: [historyRow("new")], projectID: nil)
        XCTAssertNil(contexts.context(for: "common-1"))
        XCTAssertEqual(contexts.context(for: "common-0")?.sources.last, custom)
        contexts.remove(profileID: "one")
        XCTAssertNil(contexts.context(for: "common-0"))
        contexts.activate(profileID: "two")
        XCTAssertNotNil(contexts.context(for: "common-127"))
        contexts.activate(profileID: "one")
        store.replaceSessionsIfChanged(with: first, projectID: nil)
        XCTAssertEqual(contexts.context(for: "common-0")?.sources.count, 1)
    }
}

extension ConversationDataFlowTests {
    func testStableMessageEvictionKeepsOtherSessionsAndProfilesIndependent() throws {
        let messages = ConversationStore()
        func receive(_ text: String, session: String = "one", revision: ModelRevision) {
            messages.applyAssistantDelta(
                AgentDelta(text: text, role: .assistant, kind: .message),
                metadata: AgentEventMetadata(
                    seq: nil, sessionID: session, turnID: "same-turn", itemID: "same-item",
                    messageID: nil, clientMessageID: nil, revision: revision, createdAt: nil
                ),
                fallbackSessionID: session
            )
        }
        messages.activate(profileID: "first")
        receive("a", revision: 10)
        receive("b", session: "two", revision: 10)
        let one = try XCTUnwrap(messages.messages(for: "one").first?.id)
        let two = try XCTUnwrap(messages.messages(for: "two").first?.id)
        XCTAssertNotEqual(one, two)

        messages.activate(profileID: "second")
        receive("c", revision: 10)
        let otherHost = try XCTUnwrap(messages.messages(for: "one").first?.id)
        XCTAssertNotEqual(one, otherHost)
        messages.activate(profileID: "first")
        messages.reset(sessionID: "one")
        receive("new", revision: 1)
        receive("stale", session: "two", revision: 1)
        XCTAssertEqual(messages.messages(for: "one").first?.content, "new")
        XCTAssertNotEqual(messages.messages(for: "one").first?.id, one)
        XCTAssertEqual(messages.messages(for: "two").first?.content, "b")
        XCTAssertEqual(messages.messages(for: "two").first?.id, two)
        messages.activate(profileID: "second")
        messages.remove(profileID: "first")
        receive("stale", revision: 1)
        XCTAssertEqual(messages.messages(for: "one").first?.content, "c")
        XCTAssertEqual(messages.messages(for: "one").first?.id, otherHost)
        messages.activate(profileID: "first")
        receive("replacement", session: "two", revision: 1)
        XCTAssertEqual(messages.messages(for: "two").first?.content, "replacement")
        XCTAssertNotEqual(messages.messages(for: "two").first?.id, two)
    }

    func testHistoryEvictionRebuildsStableIDsButLiveSessionKeepsItsIdentity() throws {
        let messages = ConversationStore()
        let page = (0..<100).map { i in
            CodexHistoryMessage(id: "item-\(i)", role: "assistant", content: "history-\(i)",
                                createdAt: Date(timeIntervalSince1970: TimeInterval(i + 1)), revision: 2)
        }
        messages.replaceHistorySnapshot(page, sessionID: "first")
        let oldIDs = messages.messages(for: "first").map(\.id)
        XCTAssertEqual(oldIDs.count, page.count)
        for i in 0..<ConversationStore.retainedSessionLimit {
            messages.setHistory(page, sessionID: "window-\(i)")
        }
        XCTAssertFalse(messages.hasLoadedHistory(sessionID: "first"))
        XCTAssertTrue(messages.messages(for: "first").isEmpty)
        let live = "window-1"
        let liveIDs = messages.messages(for: live).map(\.id)
        messages.replaceHistorySnapshot(page, sessionID: "first")
        messages.replaceHistorySnapshot(page, sessionID: live)
        XCTAssertEqual(messages.messages(for: live).map(\.id), liveIDs)
        let freshIDs = messages.messages(for: "first").map(\.id)
        XCTAssertEqual(freshIDs.count, page.count)
        XCTAssertTrue(Set(freshIDs).isDisjoint(with: oldIDs))
        XCTAssertTrue(Set(freshIDs).isDisjoint(with: liveIDs))
    }
}

extension ConversationDataFlowTests {
    func testSwitchingAwayBoundsOldSummariesAndRestoresWarmSelection() async throws {
        let store = makeBatchContextStore()
        let first = "first"
        let second = "second"
        let sampleKey = UUID().uuidString
        let a = PreparedConnectionSettings(
            endpoint: "https://first.invalid", token: sampleKey,
            profileTarget: .newProfile(id: first, displayName: "First")
        )
        let b = PreparedConnectionSettings(
            endpoint: "https://second.invalid", token: UUID().uuidString,
            profileTarget: .newProfile(id: second, displayName: "Second")
        )
        _ = try await store.commitPreparedConnection(a)
        let rows = (0..<400).map { historyRow("row-\($0)") }
        store.replaceSessionsIfChanged(with: rows, projectID: nil)
        store.selectedSessionID = rows[0].id
        let prior = try XCTUnwrap(store.contextStore.context(for: rows[0].id))
        _ = try await store.commitPreparedConnection(b)
        XCTAssertNil(store.contextStore.context(for: rows[0].id))
        store.replaceSessionsIfChanged(with: [historyRow(rows[0].id, status: "running")], projectID: nil)
        XCTAssertEqual(store.contextStore.context(for: rows[0].id)?.status?.type, "active")

        let deadline = ContinuousClock.now + .seconds(3)
        while store.hostWarmSnapshotCache.snapshot(for: first) == nil, ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertNotNil(store.hostWarmSnapshotCache.snapshot(for: first))
        _ = try await store.commitPreparedConnection(.init(
            endpoint: a.endpoint, token: sampleKey, profileTarget: .existingProfile(id: first)
        ))
        XCTAssertEqual(store.selectedSessionID, rows[0].id)
        XCTAssertEqual(store.contextStore.context(for: rows[0].id), prior)
        XCTAssertEqual(store.sessions.count, SessionStore.initialSessionPageLimit)
        XCTAssertEqual(store.sessions.filter { store.contextStore.context(for: $0.id) != nil }.count, store.sessions.count)
        let count = rows.filter { store.contextStore.context(for: $0.id) != nil }.count
        XCTAssertLessThanOrEqual(count, store.sessions.count + ConversationStore.retainedSessionLimit)
        XCTAssertNil(store.contextStore.context(for: "row-200"))
    }
}

extension ConversationDataFlowTests {
    func testListReplayIgnoresDeliveryTimeButPreservesNewDetailsAndUnknownGitState() throws {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        var summary = SessionContextSnapshot(
            sessionID: "sample", threadID: "sample", status: .init(type: "notLoaded"),
            git: .init(branch: "main"),
            sources: [.init(id: "session_source", kind: "session", label: "cli", subtitle: nil)],
            updatedAt: Date(timeIntervalSince1970: 10)
        )
        store.replaceSessionsIfChanged(with: [historyRow("sample", context: summary)], projectID: nil)
        let initial = try XCTUnwrap(contexts.context(for: "sample"))
        var notifications = 0
        let token = contexts.objectWillChange.sink { notifications += 1 }
        defer { token.cancel() }
        summary.updatedAt = Date(timeIntervalSince1970: 20)
        store.ingestSessionContexts([historyRow("sample", context: summary)])
        XCTAssertEqual(notifications, 0)
        XCTAssertEqual(contexts.context(for: "sample"), initial)
        summary.git?.branch = "feature"
        store.ingestSessionContexts([historyRow("sample", context: summary)])
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(contexts.context(for: "sample")?.git?.branch, "feature")
        XCTAssertEqual(contexts.context(for: "sample")?.updatedAt, summary.updatedAt)

        // Fresh list data cannot reconstruct Git details omitted on a sparse row.
        summary.git = nil
        store.ingestSessionContexts([historyRow("sample", context: summary)])
        store.replaceSessionsIfChanged(with: (0..<200).map { historyRow("row-\($0)") }, projectID: nil)
        store.replaceSessionsIfChanged(with: [], projectID: nil)
        XCTAssertEqual(contexts.context(for: "sample")?.git?.branch, "feature")
        XCTAssertNil(contexts.context(for: "row-0"))
    }
}

extension ConversationDataFlowTests {
    func testIncrementalMemberNamesPreserveNumberingAndApprovalOwners() throws {
        let store = SessionContextStore()
        store.activate(profileID: "first")
        let names: [String?] = [
            "Ada", "Ada", "Ada #1", "Ada", "Ada #1 #1", "Ada #1", "Ada #8", "Ada",
            nil, nil, "Ada #11", "Ada #11", "Ada", "林", "林", "/root/draft_notes"
        ]
        func checkDirectory() throws {
            let members = try XCTUnwrap(store.context(for: "parent")?.subagents)
            let labels = store.memberNames(parent: "parent")
            XCTAssertEqual(labels, MemberDirectoryNames.makeLabels(members))
            XCTAssertEqual(Set(labels.values).count, members.count)
        }
        for (index, name) in names.enumerated() {
            let member = SessionContextSubagent(id: "worker-\(index)", parentThreadID: "parent", nickname: name)
            store.upsert(.init(sessionID: "parent", subagents: [member]), fallbackSessionID: nil)
            if index == 1 {
                store.setSubagentPendingApproval(
                    parentSessionID: "parent", childSessionID: "worker-1",
                    approval: .init(id: "approval", title: "Review", kind: "command", count: nil)
                )
            }
            try checkDirectory()
        }
        XCTAssertEqual(store.memberNames(parent: "parent")["worker-7"], "Ada #8 #8")
        let rename = SessionContextSubagent(id: "worker-0", parentThreadID: "parent", nickname: "Renamed")
        let extra = SessionContextSubagent(id: "extra", parentThreadID: "parent", nickname: "Renamed")
        store.upsert(.init(sessionID: "parent", subagents: [rename, extra]), fallbackSessionID: nil)
        try checkDirectory()
        XCTAssertEqual(store.memberNames(parent: "parent")["worker-0"], "Renamed #1")
        let members = try XCTUnwrap(store.context(for: "parent")?.subagents)
        XCTAssertEqual(members.compactMap(\.pendingApproval).map(\.owningSessionID), ["worker-1"])
        store.activate(profileID: "second")
        XCTAssertTrue(store.memberNames(parent: "parent").isEmpty)
        store.activate(profileID: "first")
        try checkDirectory()
    }
}

extension ConversationDataFlowTests {
    func testReplayedListNormalizesDuplicateAndAnonymousSourcesBeforeSkipping() throws {
        let store = SessionContextStore()
        store.activate(profileID: "first")
        let a = SessionContextSource(id: "thread_source", kind: "thread", label: "CLI", subtitle: nil)
        let b = SessionContextSource(id: "thread_source", kind: "thread", label: "old", subtitle: nil)
        let c = SessionContextSource(id: "", kind: "session", label: "editor", subtitle: nil)
        let d = SessionContextSource(id: "session:editor", kind: "session", label: "duplicate", subtitle: nil)
        let row = SessionContextSnapshot(sessionID: "example", sources: [a, b, c, d])
        store.upsert(row, fallbackSessionID: nil)
        store.upsert(row, fallbackSessionID: nil)
        XCTAssertEqual(store.context(for: "example")?.sources, [a, c])
        let updated = SessionContextSnapshot(sessionID: "example", sources: [b, d])
        store.upsert(updated, fallbackSessionID: nil)
        store.upsert(updated, fallbackSessionID: nil)
        XCTAssertEqual(store.context(for: "example")?.sources, [b, d])
    }
}

extension ConversationDataFlowTests {
    private func replayMemberPage(_ store: SessionStore, parent: String, key: String? = nil, status: String = "completed") {
        let sessionID = key ?? parent
        var member = SessionContextSubagent(id: "member-\(parent)", parentThreadID: parent, status: status)
        member.isHistory = true
        let page = SessionContextSnapshot(sessionID: sessionID, threadID: parent, subagents: [member])
        store.ingestMemberHistory(page, sessionID: sessionID, earlier: false)
        store.conversationStore.appendSystem("Sample", sessionID: sessionID, createdAt: Date(timeIntervalSince1970: 1))
    }

    func testEvictedMemberHistoryReclaimsBothKeysAndRebuildsOnReopen() throws {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        let limit = ConversationStore.retainedSessionLimit
        for index in 0..<(limit * 4) {
            let parent = "parent-\(index)"
            let alias = "codex_" + parent
            replayMemberPage(store, parent: parent, key: index.isMultiple(of: 2) ? parent : alias)
            for id in [parent, alias] {
                XCTAssertEqual(contexts.context(for: id)?.subagents.first?.id, "member-" + parent)
            }
        }
        for spelling in ["", "codex_"] {
            let kept = (0..<(limit * 4)).filter { contexts.context(for: spelling + "parent-\($0)") != nil }
            XCTAssertEqual(kept, Array((limit * 3)..<(limit * 4)))
        }
        for index in 0..<2 {
            let parent = "parent-\(index)"
            replayMemberPage(store, parent: parent, key: index == 0 ? parent : "codex_" + parent)
            for id in [parent, "codex_" + parent] {
                let member = try XCTUnwrap(contexts.context(for: id)?.subagents.first)
                XCTAssertEqual(member.id, "member-" + parent)
                XCTAssertEqual(member.parentThreadID, parent)
            }
        }
    }

    func testEvictionPreservesIndependentAndActiveAliasState() {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        for parent in ["separate", "waiting", "running", "direct", "pending"] {
            replayMemberPage(store, parent: parent, status: parent == "running" ? "running" : "completed")
        }
        contexts.upsert(.init(sessionID: "codex_separate", tasks: [.init(id: "task", kind: "task", title: "Test")]),
                        fallbackSessionID: nil)
        contexts.setSubagentPendingApproval(
            parentSessionID: "waiting", childSessionID: "member-waiting",
            approval: ApprovalSummary(id: "review", title: "Review", kind: "command", count: nil)
        )
        var row = SessionContextSubagent(id: "owner", parentThreadID: "direct", status: "running")
        row.liveInputCount = 1
        contexts.upsert(.init(sessionID: "direct", subagents: [row]), fallbackSessionID: nil)
        store.queuedRunningTurnsBySessionID["codex_pending"] = [
            QueuedTurnEntry(sessionID: "codex_pending", payload: .init(prompt: "Sample"), clientMessageID: "local", intent: .standard)
        ]
        for index in 0..<ConversationStore.retainedSessionLimit { replayMemberPage(store, parent: "new-\(index)") }
        XCTAssertEqual(contexts.context(for: "codex_separate")?.tasks.first?.id, "task")
        XCTAssertEqual(contexts.context(for: "codex_waiting")?.subagents.first?.pendingApproval?.id, "review")
        XCTAssertEqual(contexts.context(for: "codex_running")?.subagents.first?.status, "running")
        XCTAssertEqual(contexts.context(for: "codex_direct")?.subagents.last?.liveInputCount, 1)
        XCTAssertEqual(contexts.context(for: "codex_pending")?.subagents.first?.id, "member-pending")
        store.queuedRunningTurnsBySessionID["codex_pending"] = nil
        store.trimListContexts(keeping: [])
        XCTAssertNil(contexts.context(for: "codex_pending"))
    }

    func testReplayedAliasesRespectProfileAndIndependentHistory() {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        let original = store.appStore.activeHostScope.profileID
        replayMemberPage(store, parent: "same")
        replayMemberPage(store, parent: "owned")
        // An independent page can be byte-for-byte identical to the derived entry.
        replayMemberPage(store, parent: "owned", key: "codex_owned")
        for index in 0..<(ConversationStore.retainedSessionLimit - 1) {
            replayMemberPage(store, parent: "sample-\(index)")
        }
        XCTAssertNil(contexts.context(for: "codex_same"))
        XCTAssertEqual(contexts.context(for: "codex_owned")?.subagents.first?.id, "member-owned")

        let second = original + "-other"
        contexts.activate(profileID: second)
        store.conversationStore.activate(profileID: second)
        replayMemberPage(store, parent: "sample-0")
        contexts.turnProgress.remove(scope: ScopedSessionID(profileID: original, sessionID: "sample-0"))
        XCTAssertEqual(contexts.context(for: "codex_sample-0")?.subagents.first?.id, "member-sample-0")
        contexts.activate(profileID: original)
        XCTAssertNil(contexts.context(for: "codex_sample-0"))
        contexts.remove(profileID: second)
        contexts.activate(profileID: second)
        XCTAssertNil(contexts.context(for: "codex_sample-0"))
    }
}

extension ConversationDataFlowTests {
    func testClearingMemberHistoryRestoresListBudgetAndPreservesSparseUpdates() throws {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        let limit = ConversationStore.retainedSessionLimit
        let ids = (0..<(limit * 5)).map { "listed-\($0)" }
        for offset in stride(from: 0, to: ids.count, by: limit) {
            let page = ids[offset..<(offset + limit)].map { historyRow($0) }
            store.replaceSessionsIfChanged(with: page, projectID: "sample")
            for row in page { replayMemberPage(store, parent: row.id) }
            if offset == 0 {
                contexts.updateStatus(sessionID: ids[0], status: "running")
                contexts.upsert(.init(sessionID: ids[1], sources: [
                    .init(id: "external", kind: "source", label: "Retain")
                ]), fallbackSessionID: nil)
            }
        }
        store.replaceSessionsIfChanged(with: [], projectID: "sample")
        XCTAssertEqual(contexts.context(for: ids[0])?.status?.type, "active")
        XCTAssertEqual(contexts.context(for: ids[1])?.sources.map(\.id), ["external", "session_source"])
        XCTAssertEqual(ids.filter { contexts.context(for: $0) != nil }.count, limit * 2 + 2)
        XCTAssertEqual(ids.filter { contexts.context(for: "codex_" + $0) != nil }.count, limit)

        let evicted = ids[2]
        XCTAssertNil(contexts.context(for: evicted))
        store.replaceSessionsIfChanged(with: [historyRow(evicted)], projectID: "sample")
        replayMemberPage(store, parent: evicted)
        let restored = try XCTUnwrap(contexts.context(for: evicted))
        XCTAssertEqual(restored.sources.first?.id, "session_source")
        XCTAssertEqual(restored.subagents.first?.id, "member-" + evicted)
    }
}

extension ConversationDataFlowTests {
    func testSelectedMemberHistorySurvivesEvictionUntilSelectionChanges() throws {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        let page = ["visible", "queued"].map { historyRow($0) }
        store.replaceSessionsIfChanged(with: page, projectID: "sample")
        store.selectedSessionID = "visible"
        store.queuedRunningTurnsBySessionID["queued"] = [
            QueuedTurnEntry(sessionID: "queued", payload: .init(prompt: "Sample"), clientMessageID: "draft", intent: .standard)
        ]
        for row in page { replayMemberPage(store, parent: row.id) }
        for index in 0..<ConversationStore.retainedSessionLimit {
            replayMemberPage(store, parent: "inactive-\(index)")
        }
        for row in page {
            XCTAssertTrue(store.conversationStore.messages(for: row.id).isEmpty)
            XCTAssertEqual(contexts.context(for: row.id)?.subagents.first?.id, "member-" + row.id)
        }
        store.selectedSessionID = nil
        store.queuedRunningTurnsBySessionID["queued"] = nil
        store.replaceSessionsIfChanged(with: [historyRow("next")], projectID: "sample")
        for row in page {
            let snapshot = try XCTUnwrap(contexts.context(for: row.id))
            XCTAssertTrue(snapshot.subagents.isEmpty)
            XCTAssertEqual(snapshot.threadID, row.id)
        }
    }
}

extension ConversationDataFlowTests {
    func testSelectedMixedMemberHistoryKeepsDuplicateNamesAcrossEvictionAndReplay() throws {
        for key in ["root", "codex_root"] {
            let store = makeBatchContextStore()
            let contexts = store.contextStore
            store.replaceSessionsIfChanged(with: [historyRow(key)], projectID: "sample")
            store.selectedSessionID = key
            var completed = SessionContextSubagent(
                id: "earlier", parentThreadID: "root", nickname: "Review", status: "completed"
            )
            completed.isHistory = true
            var running = SessionContextSubagent(
                id: "current", parentThreadID: "root", nickname: "Review", status: "running"
            )
            running.isHistory = true
            let page = SessionContextSnapshot(sessionID: key, threadID: "root", subagents: [completed, running])
            let copies = ["root", "codex_root"]
            func checkDirectory(_ stage: String) {
                for id in copies {
                    let rows = contexts.context(for: id)?.subagents ?? []
                    XCTAssertEqual(rows.map(\.id), ["earlier", "current"], "\(key) \(id) \(stage)")
                    XCTAssertEqual(rows.map(\.status), ["completed", "running"], "\(key) \(id) \(stage)")
                    let labels = MemberDirectoryNames.makeLabels(rows)
                    if id == key {
                        XCTAssertEqual(contexts.memberNames(parent: id), labels, "\(id) \(stage)")
                    }
                    XCTAssertEqual(labels["earlier"], "Review #1", "\(key) \(id) \(stage)")
                    XCTAssertEqual(labels["current"], "Review #2", "\(key) \(id) \(stage)")
                }
            }
            store.ingestMemberHistory(page, sessionID: key, earlier: false)
            store.conversationStore.appendSystem("Sample", sessionID: key, createdAt: Date(timeIntervalSince1970: 1))
            checkDirectory("initial")
            for index in 0..<ConversationStore.retainedSessionLimit {
                replayMemberPage(store, parent: "inactive-\(index)")
            }
            XCTAssertTrue(store.conversationStore.messages(for: key).isEmpty)
            checkDirectory("evicted")
            store.ingestMemberHistory(page, sessionID: key, earlier: false)
            checkDirectory("replayed")
        }
    }
}

extension ConversationDataFlowTests {
    func testReplayingUnchangedSelectedHistoryRestoresItsCompatibleParent() {
        for key in ["root", "codex_root"] {
            let store = makeBatchContextStore()
            let contexts = store.contextStore
            store.replaceSessionsIfChanged(with: [historyRow(key)], projectID: "sample")
            store.selectedSessionID = key
            replayMemberPage(store, parent: "root", key: key)
            for index in 0..<ConversationStore.retainedSessionLimit {
                replayMemberPage(store, parent: "other-\(index)")
            }
            XCTAssertTrue(store.conversationStore.messages(for: key).isEmpty)
            XCTAssertEqual(contexts.context(for: key)?.subagents.map(\.id), ["member-root"])
            replayMemberPage(store, parent: "root", key: key)
            for id in ["root", "codex_root"] {
                XCTAssertEqual(contexts.context(for: id)?.subagents.map(\.id), ["member-root"], id)
            }
        }
    }

    func testMemberAliasNeverOverwritesAnotherRuntimeOrThread() throws {
        for (provider, thread) in [("claude", "root"), ("deepseek", "root"), ("codex", "different")] {
            for independentFirst in [true, false] {
                let store = makeBatchContextStore()
                let contexts = store.contextStore
                let alias = "codex_root"
                let foreign = SessionContextSnapshot(
                    sessionID: alias, threadID: thread,
                    environment: .init(runtimeProvider: provider),
                    subagents: [.init(id: "independent", parentThreadID: alias, nickname: "Member", status: "running")]
                )
                if independentFirst { contexts.upsert(foreign, fallbackSessionID: nil) }
                replayMemberPage(store, parent: "root")
                if !independentFirst { contexts.upsert(foreign, fallbackSessionID: nil) }
                let own = try XCTUnwrap(contexts.context(for: alias))
                XCTAssertEqual(own.threadID, thread)
                XCTAssertEqual(own.environment?.runtimeProvider, provider)
                XCTAssertEqual(own.subagents.map(\.id), ["independent"])
                XCTAssertEqual(contexts.context(for: "root")?.subagents.map(\.id), ["member-root"])
                for index in 0..<ConversationStore.retainedSessionLimit {
                    replayMemberPage(store, parent: "other-\(index)")
                }
                XCTAssertEqual(contexts.context(for: alias)?.subagents.map(\.id), ["independent"])
            }
        }
    }
}

extension ConversationDataFlowTests {
    func testActiveMemberRetainsSiblingOrderOutsideTranscriptUntilHistoryRebuilds() throws {
        for waiting in [true, false] {
            let store = makeBatchContextStore()
            let contexts = store.contextStore
            var first = SessionContextSubagent(id: "first", parentThreadID: "root", nickname: "Same", status: "completed")
            first.isHistory = true
            let page = SessionContextSnapshot(sessionID: "root", threadID: "root", subagents: [first])
            store.ingestMemberHistory(page, sessionID: "root", earlier: false)
            store.conversationStore.appendSystem("Fixture", sessionID: "root", createdAt: Date(timeIntervalSince1970: 1))
            var live = SessionContextSubagent(id: "second", parentThreadID: "root", nickname: "Same", status: "running")
            if waiting { live.liveInputCount = 1 }
            contexts.upsert(.init(sessionID: "root", subagents: [live]), fallbackSessionID: nil)
            for index in 0..<ConversationStore.retainedSessionLimit {
                replayMemberPage(store, parent: "other-\(index)")
            }
            store.trimListContexts(keeping: [])
            for id in ["root", "codex_root"] {
                let rows = try XCTUnwrap(contexts.context(for: id)).subagents
                XCTAssertEqual(rows.map(\.id), ["first", "second"])
                XCTAssertEqual(contexts.memberNames(parent: id)["second"], "Same #2")
                XCTAssertEqual(rows.last?.liveInputCount, waiting ? 1 : nil)
            }
        }
    }

    func testProjectedMembersDoNotSurviveALateIncompatibleIdentity() throws {
        for (source, target) in [("root", "codex_root"), ("codex_root", "root")] {
            for viaPage in [true, false] {
                let store = makeBatchContextStore()
                let contexts = store.contextStore
                replayMemberPage(store, parent: "root", key: source)
                XCTAssertEqual(contexts.context(for: target)?.subagents.count, 1)
                contexts.upsert(.init(sessionID: target, tasks: [
                    .init(id: "keep", kind: "task", title: "Task")
                ]), fallbackSessionID: nil)
                let own = SessionContextSnapshot(
                    sessionID: target, threadID: "own", environment: .init(runtimeProvider: "claude"),
                    subagents: [.init(id: "actual", parentThreadID: target, nickname: "Name", status: "running")]
                )
                if viaPage {
                    store.ingestMemberHistory(own, sessionID: target, earlier: false)
                } else {
                    contexts.upsert(own, fallbackSessionID: nil)
                }
                let actual = try XCTUnwrap(contexts.context(for: target))
                XCTAssertEqual(actual.tasks.map(\.id), ["keep"])
                XCTAssertEqual(actual.subagents.map(\.id), ["actual"])
                XCTAssertEqual(actual.threadID, "own")
                XCTAssertEqual(contexts.context(for: source)?.subagents.map(\.id), ["member-root"])
                XCTAssertNil(contexts.memberNames(parent: target)["member-root"])
            }
        }
    }

    func testSessionRuntimeProtectsAliasWhenListContextIsSparse() throws {
        for first in [true, false] {
            let store = makeBatchContextStore()
            let contexts = store.contextStore
            let own = AgentSession(
                id: "codex_root", projectID: "sample", project: "Sample", dir: "/sample", title: "Own",
                status: "history", source: "claude", runtimeProvider: "claude", resumeID: "other",
                createdAt: nil, updatedAt: nil, context: .init(sessionID: "codex_root", status: .init(type: "idle"))
            )
            if first { contexts.upsertSessions([own]) }
            replayMemberPage(store, parent: "root")
            if !first { contexts.upsertSessions([own]) }
            let snapshot = try XCTUnwrap(contexts.context(for: own.id))
            XCTAssertTrue(snapshot.subagents.isEmpty)
            XCTAssertNotEqual(snapshot.threadID, "root")
            XCTAssertEqual(contexts.context(for: "root")?.subagents.map(\.id), ["member-root"])
        }
    }

    func testRebuildingCompatibleParentRestoresAllRetainedHistoryPages() throws {
        for source in ["root", "codex_root"] {
            let store = makeBatchContextStore()
            let contexts = store.contextStore
            store.replaceSessionsIfChanged(with: [historyRow(source)], projectID: "sample")
            store.selectedSessionID = source
            func add(_ member: String, earlier: Bool) {
                var row = SessionContextSubagent(id: member, parentThreadID: "root", nickname: "Same", status: "completed")
                row.isHistory = true
                let page = SessionContextSnapshot(sessionID: source, threadID: "root", subagents: [row])
                store.ingestMemberHistory(page, sessionID: source, earlier: earlier)
            }
            add("newer", earlier: false)
            add("older", earlier: true)
            store.conversationStore.appendSystem("Fixture", sessionID: source, createdAt: Date(timeIntervalSince1970: 1))
            for index in 0..<ConversationStore.retainedSessionLimit {
                replayMemberPage(store, parent: "other-\(index)")
            }
            add("newer", earlier: false)
            for id in ["root", "codex_root"] {
                let rows = try XCTUnwrap(contexts.context(for: id)).subagents
                XCTAssertEqual(rows.map(\.id), ["newer", "older"])
                XCTAssertEqual(contexts.memberNames(parent: id)["newer"], "Same #1")
                XCTAssertEqual(contexts.memberNames(parent: id)["older"], "Same #2")
            }
        }
    }
}

extension ConversationDataFlowTests {
    func testProjectedDirectoryWaitsForDirectIdentityAcrossLiveUpdates() throws {
        for directFirst in [false, true] {
            for live in [false, true] {
                let store = makeBatchContextStore()
                let contexts = store.contextStore
                let alias = "codex_root"
                let sparse = SessionContextSnapshot(
                    sessionID: alias, tasks: [.init(id: "keep", kind: "task", title: "Independent state")]
                )
                if directFirst { contexts.upsert(sparse, fallbackSessionID: nil) }
                replayMemberPage(store, parent: "root")
                if live {
                    let child = SessionContextSubagent(
                        id: "current", parentThreadID: "root", nickname: "Active", status: "running"
                    )
                    contexts.upsert(.init(sessionID: "root", subagents: [child]), fallbackSessionID: nil)
                }
                if !directFirst { contexts.upsert(sparse, fallbackSessionID: nil) }
                let ids = live ? ["member-root", "current"] : ["member-root"]
                XCTAssertEqual(contexts.context(for: alias)?.subagents.map(\.id), ids)
                contexts.upsert(.init(
                    sessionID: alias, threadID: "independent", environment: .init(runtimeProvider: "claude")
                ), fallbackSessionID: nil)
                let actual = try XCTUnwrap(contexts.context(for: alias))
                XCTAssertEqual(actual.tasks.map(\.id), ["keep"])
                XCTAssertTrue(actual.subagents.isEmpty)
                XCTAssertTrue(contexts.memberNames(parent: alias).isEmpty)
                XCTAssertEqual(contexts.context(for: "root")?.subagents.map(\.id), ids)
            }
        }
    }

    func testReclaimedParentCannotTakeRowsFromAnotherProviderOrOtherThreadOnRefresh() throws {
        for (runtime, thread) in [("claude", "root"), ("codex", "independent")] {
            let store = makeBatchContextStore()
            let contexts = store.contextStore
            store.replaceSessionsIfChanged(with: [historyRow("root")], projectID: "sample")
            store.selectedSessionID = "root"
            replayMemberPage(store, parent: "root")
            for index in 0..<ConversationStore.retainedSessionLimit {
                replayMemberPage(store, parent: "other-\(index)")
            }
            let alias = "codex_root"
            contexts.upsert(.init(
                sessionID: alias, threadID: thread, environment: .init(runtimeProvider: runtime),
                subagents: [.init(id: "actual", parentThreadID: alias, status: "running")]
            ), fallbackSessionID: nil)
            contexts.upsert(.init(sessionID: alias, environment: .init(cwd: "/example")), fallbackSessionID: nil)
            replayMemberPage(store, parent: "root")
            replayMemberPage(store, parent: "root", status: "running")
            // A historical update alone cannot restart a completed execution.
            XCTAssertEqual(contexts.context(for: "root")?.subagents.first?.status, "completed")
            var fresh = SessionContextSubagent(id: "member-root", parentThreadID: "root", status: "running")
            fresh.startsExecution = true
            contexts.upsert(.init(sessionID: "root", subagents: [fresh]), fallbackSessionID: nil)
            let own = try XCTUnwrap(contexts.context(for: alias))
            XCTAssertEqual(own.threadID, thread)
            XCTAssertEqual(own.environment?.runtimeProvider, runtime)
            XCTAssertEqual(own.subagents.map(\.id), ["actual"])
            XCTAssertEqual(contexts.context(for: "root")?.subagents.first?.status, "running")
        }
    }
}

extension ConversationDataFlowTests {
    func testSparseHistoryDoesNotTakeOwnershipOfProjectedMembers() throws {
        for (source, target) in [("root", "codex_root"), ("codex_root", "root")] {
            for earlier in [false, true] {
                for hasContext in [false, true] {
                    let store = makeBatchContextStore()
                    let contexts = store.contextStore
                    var row = SessionContextSubagent(
                        id: "projected", parentThreadID: "root", nickname: "Same", status: "running"
                    )
                    row.isHistory = true
                    row.historyPosition = MemberHistoryPosition(page: 0, turn: 1, offset: 1)
                    let page = SessionContextSnapshot(sessionID: source, threadID: "root", subagents: [row])
                    store.ingestMemberHistory(page, sessionID: source, earlier: false)
                    let task = SessionContextSnapshot(
                        sessionID: target, tasks: [.init(id: "own", kind: "task", title: "Own task")]
                    )
                    contexts.upsert(task, fallbackSessionID: nil)
                    store.ingestMemberHistory(hasContext ? task : nil, sessionID: target, earlier: earlier)
                    XCTAssertEqual(contexts.context(for: target)?.subagents.map(\.id), ["projected"])
                    let own = SessionContextSnapshot(
                        sessionID: target, threadID: "different", environment: .init(runtimeProvider: "claude"),
                        subagents: [.init(id: "actual", parentThreadID: target, nickname: "Same", status: "running")]
                    )
                    contexts.upsert(own, fallbackSessionID: nil)
                    let actual = try XCTUnwrap(contexts.context(for: target))
                    XCTAssertEqual(actual.tasks.map(\.id), ["own"])
                    XCTAssertEqual(actual.threadID, "different")
                    XCTAssertEqual(actual.subagents.map(\.id), ["actual"])
                    XCTAssertEqual(contexts.memberNames(parent: target)["actual"], "Same")
                    XCTAssertEqual(contexts.context(for: source)?.subagents.map(\.id), ["projected"])
                }
            }
        }
    }
}

extension ConversationDataFlowTests {
    func testLateIdentityDropsOnlyProjectedRowsAcrossApprovalAndDirectUpdates() throws {
        for (source, target) in [("root", "codex_root"), ("codex_root", "root")] {
            for step in ["ignored", "received", "directFirst", "directLast"] {
                let store = makeBatchContextStore()
                let contexts = store.contextStore
                let direct = SessionContextSubagent(id: "local", parentThreadID: target, nickname: "Own", status: "running")
                let local = SessionContextSnapshot(sessionID: target, subagents: [direct])
                if step == "directFirst" { contexts.upsert(local, fallbackSessionID: nil) }
                replayMemberPage(store, parent: "root", key: source)
                if step == "directLast" { contexts.upsert(local, fallbackSessionID: nil) }
                if step == "ignored" || step == "received" {
                    let child = step == "ignored" ? "missing" : "member-root"
                    contexts.setSubagentPendingApproval(
                        parentSessionID: target, childSessionID: child, approval: nil, resolvedApprovalID: "old"
                    )
                }
                let before = try XCTUnwrap(contexts.context(for: target))
                XCTAssertTrue(before.subagents.contains { $0.id == "member-root" })
                contexts.upsert(.init(
                    sessionID: target, threadID: "different", environment: .init(runtimeProvider: "claude"),
                    subagents: [.init(id: "actual", parentThreadID: target, nickname: "Next", status: "running")]
                ), fallbackSessionID: nil)
                let actual = try XCTUnwrap(contexts.context(for: target))
                let ids = step.hasPrefix("direct") ? ["local", "actual"] : ["actual"]
                XCTAssertEqual(actual.subagents.map(\.id), ids, "\(source) \(step)")
                XCTAssertEqual(actual.threadID, "different")
                XCTAssertEqual(contexts.memberNames(parent: target)["local"], step.hasPrefix("direct") ? "Own" : nil)
                XCTAssertNil(contexts.memberNames(parent: target)["member-root"])
                XCTAssertEqual(contexts.context(for: source)?.subagents.map(\.id), ["member-root"])
            }
        }
    }

    func testLiveMemberAfterEvictionRestoresEarlierSiblingBeforeHistoryReturns() throws {
        for source in ["root", "codex_root"] {
            let store = makeBatchContextStore()
            let contexts = store.contextStore
            store.replaceSessionsIfChanged(with: [historyRow(source)], projectID: "sample")
            store.selectedSessionID = source
            var first = SessionContextSubagent(id: "first", parentThreadID: "root", nickname: "Same", status: "completed")
            first.isHistory = true
            let page = SessionContextSnapshot(sessionID: source, threadID: "root", subagents: [first])
            store.ingestMemberHistory(page, sessionID: source, earlier: false)
            store.conversationStore.appendSystem("Sample", sessionID: source, createdAt: Date(timeIntervalSince1970: 1))
            for index in 0..<ConversationStore.retainedSessionLimit { replayMemberPage(store, parent: "other-\(index)") }
            XCTAssertTrue(store.conversationStore.messages(for: source).isEmpty)
            let alias = source == "root" ? "codex_root" : "root"
            XCTAssertTrue(contexts.context(for: alias)?.subagents.isEmpty != false)
            let live = SessionContextSubagent(id: "second", parentThreadID: "root", nickname: "Same", status: "running")
            contexts.upsert(.init(sessionID: source, subagents: [live]), fallbackSessionID: nil)
            for replay in [false, true] {
                if replay { store.ingestMemberHistory(page, sessionID: source, earlier: false) }
                for key in [source, alias] {
                    let rows = try XCTUnwrap(contexts.context(for: key)).subagents
                    XCTAssertEqual(rows.map(\.id), ["first", "second"])
                    XCTAssertEqual(rows.compactMap(\.status), ["completed", "running"])
                    XCTAssertEqual(contexts.memberNames(parent: key)["first"], "Same #1")
                    XCTAssertEqual(contexts.memberNames(parent: key)["second"], "Same #2")
                }
            }
        }
    }
}

extension ConversationDataFlowTests {
    func testChildListIdentifiesTheParentWithoutOwningTheCompatibleAlias() throws {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        let member = SessionContextSubagent(
            id: "child", parentThreadID: "parent", nickname: "Worker", status: "running"
        )
        let child = AgentSession(
            id: "child", projectID: "sample", project: "Sample", dir: "/sample", title: "Child",
            status: "running", source: "codex", resumeID: nil, createdAt: Date(timeIntervalSince1970: 3),
            updatedAt: nil, parentThreadID: "parent", context: SessionContextSnapshot(subagents: [member])
        )
        contexts.upsertSessions([child])
        let alias = "codex_parent"
        XCTAssertEqual(contexts.memberNames(parent: alias)["child"], "Worker")
        contexts.upsert(.init(
            sessionID: alias, threadID: "different", environment: .init(runtimeProvider: "claude")
        ), fallbackSessionID: nil)
        contexts.upsertSessions([child])
        XCTAssertEqual(contexts.context(for: "parent")?.subagents.map(\.id), ["child"])
        XCTAssertEqual(contexts.context(for: "child")?.parentThreadID, "parent")
        XCTAssertTrue(try XCTUnwrap(contexts.context(for: alias)).subagents.isEmpty)
        XCTAssertTrue(contexts.memberNames(parent: alias).isEmpty)
    }
}

extension ConversationDataFlowTests {
    func testOlderListSourceProtectsProjectedParentsWithoutExplicitRuntime() throws {
        for (source, provider) in [("claude", "claude"), ("antigravity", "agy"), ("dsh", "deepseek")] {
            for first in [true, false] {
                let store = makeBatchContextStore()
                let contexts = store.contextStore
                let own = AgentSession(
                    id: "codex_root", projectID: "sample", project: "Sample", dir: "/sample", title: "Own",
                    status: "history", source: source, resumeID: nil, createdAt: nil, updatedAt: nil,
                    context: .init(sessionID: "codex_root", status: .init(type: "idle"))
                )
                if first { contexts.upsertSessions([own]) }
                replayMemberPage(store, parent: "root")
                if !first { contexts.upsertSessions([own]) }
                let snapshot = try XCTUnwrap(contexts.context(for: own.id))
                XCTAssertTrue(snapshot.subagents.isEmpty)
                XCTAssertEqual(snapshot.environment?.runtimeProvider, provider)
                XCTAssertEqual(contexts.context(for: "root")?.subagents.map(\.id), ["member-root"])
            }
        }
    }

    func testMemberClearAndSparseStatusKeepIndependentThreadIdentity() throws {
        for useApproval in [false, true] {
            let store = makeBatchContextStore()
            let contexts = store.contextStore
            let target = "codex_root"
            contexts.upsert(.init(
                sessionID: target, threadID: "independent", environment: .init(runtimeProvider: "codex")
            ), fallbackSessionID: nil)
            if useApproval {
                contexts.setSubagentPendingApproval(parentSessionID: target, childSessionID: "missing", approval: nil)
            } else {
                contexts.upsert(.init(sessionID: target, threadID: target, status: .init(type: "idle")), fallbackSessionID: nil)
            }
            replayMemberPage(store, parent: "root")
            let own = try XCTUnwrap(contexts.context(for: target))
            XCTAssertEqual(own.threadID, "independent")
            XCTAssertTrue(own.subagents.isEmpty)
        }
    }

    func testCorrectingAnAliasKeepsProgressCardsOnTheCurrentDirectory() throws {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        let scope = ScopedSessionID(profileID: "sample", sessionID: "codex_root")
        contexts.activate(profileID: scope.profileID)
        replayMemberPage(store, parent: "root")
        let plan = TurnPlanSnapshot(steps: [.init(title: "Review", status: "inProgress")])
        var header = SessionContextSnapshot(sessionID: scope.sessionID)
        header.progressChanges = [.init(turnID: "first", plan: plan)]
        contexts.upsert(header, fallbackSessionID: nil)
        let slot = try XCTUnwrap(contexts.turnProgress.slot(for: scope, turn: "first"))
        contexts.upsert(.init(
            sessionID: scope.sessionID, threadID: "other", environment: .init(runtimeProvider: "claude")
        ), fallbackSessionID: nil)
        for item in ["first", "second"] {
            let member = SessionContextSubagent(
                id: item, parentThreadID: scope.sessionID, nickname: "Same", status: "running"
            )
            var update = SessionContextSnapshot(sessionID: scope.sessionID, subagents: [member])
            update.progressChanges = [.init(turnID: item, members: [member])]
            contexts.upsert(update, fallbackSessionID: nil)
        }
        XCTAssertTrue(contexts.turnProgress.slot(for: scope, turn: "first") === slot)
        XCTAssertEqual(slot.directory.labels, ["first": "Same #1", "second": "Same #2"])
        XCTAssertEqual(slot.directory.labels, contexts.memberNames(parent: scope.sessionID))
    }
}

extension ConversationDataFlowTests {
    func testRetiringAnInteractionDoesNotAdoptTheProjectedMember() throws {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        let target = "root"
        var child = SessionContextSubagent(id: "child", parentThreadID: target, nickname: "Worker", status: "running")
        child.liveInputCount = 1
        contexts.upsert(.init(sessionID: "codex_root", threadID: target, subagents: [child]), fallbackSessionID: nil)
        XCTAssertEqual(contexts.context(for: target)?.subagents.first?.liveInputCount, 1)
        contexts.clearLiveApprovals(parent: target)
        XCTAssertEqual(contexts.context(for: target)?.subagents.first?.liveInputCount, 0)
        contexts.upsert(.init(
            sessionID: target, threadID: "independent", status: .init(type: "idle")
        ), fallbackSessionID: nil)
        let own = try XCTUnwrap(contexts.context(for: target))
        XCTAssertEqual(own.threadID, "independent")
        XCTAssertTrue(own.subagents.isEmpty)
        XCTAssertTrue(contexts.memberNames(parent: target).isEmpty)
        XCTAssertEqual(contexts.context(for: "codex_root")?.subagents.map(\.id), ["child"])
    }

    func testListPlaceholderDefersToAnIndependentResumeThread() throws {
        for first in [true, false] {
            let store = makeBatchContextStore()
            let contexts = store.contextStore
            let id = "codex_root"
            let own = AgentSession(
                id: id, projectID: "sample", project: "Sample", dir: "/sample", title: "Sample",
                status: "history", source: "codex", runtimeProvider: "codex", resumeID: "own-thread",
                createdAt: nil, updatedAt: nil, context: .init(sessionID: id, threadID: id, status: .init(type: "idle"))
            )
            if first { contexts.upsertSessions([own]) }
            replayMemberPage(store, parent: "root")
            if !first { contexts.upsertSessions([own]) }
            let actual = try XCTUnwrap(contexts.context(for: id))
            XCTAssertEqual(actual.threadID, "own-thread")
            XCTAssertTrue(actual.subagents.isEmpty)
            XCTAssertEqual(contexts.context(for: "root")?.subagents.map(\.id), ["member-root"])
        }
    }
}
