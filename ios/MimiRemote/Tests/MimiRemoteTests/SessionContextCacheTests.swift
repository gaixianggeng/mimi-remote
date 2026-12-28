import XCTest
@testable import MimiRemote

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

extension ConversationDataFlowTests {
    func testRecreatedAliasKeepsRetainedOrderAndFieldsAfterSparseOrDuplicateReplay() throws {
        for source in ["root", "codex_root"] {
            for replay in [["B", "A"], ["B", "B"], ["B", "B", "A"], ["B"]] {
                let store = makeBatchContextStore()
                let contexts = store.contextStore
                store.replaceSessionsIfChanged(with: [historyRow(source)], projectID: "sample")
                store.selectedSessionID = source
                func add(_ names: [String], sparse: Bool) {
                    let members = names.map { member in
                        var row = SessionContextSubagent(
                            id: member, parentThreadID: "root", nickname: sparse ? nil : "Twin",
                            status: "completed", assignment: sparse ? nil : "Task " + member
                        )
                        row.isHistory = true
                        return row
                    }
                    let page = SessionContextSnapshot(sessionID: source, threadID: "root", subagents: members)
                    store.ingestMemberHistory(page, sessionID: source, earlier: false)
                }
                add(["A","B"], sparse: false)
                store.conversationStore.appendSystem("Fixture", sessionID: source, createdAt: Date(timeIntervalSince1970: 1))
                for index in 0..<ConversationStore.retainedSessionLimit {
                    replayMemberPage(store, parent: "other-\(index)")
                }
                let other = source == "root" ? "codex_root" : "root"
                XCTAssertTrue(contexts.context(for: other)?.subagents.isEmpty != false)
                add(replay, sparse: true)
                for key in [source, other] {
                    let rows = try XCTUnwrap(contexts.context(for: key)).subagents
                    XCTAssertEqual(rows.map(\.id), ["A", "B"], key)
                    XCTAssertEqual(rows.map(\.assignment), ["Task A", "Task B"], key)
                    XCTAssertEqual(contexts.memberNames(parent: key), ["A": "Twin #1", "B": "Twin #2"], key)
                }
            }
        }
    }

    func testSparseListCannotEraseAnIndependentThreadAndAcquireAnotherParentsMembers() throws {
        for target in ["root", "codex_root"] {
            for useContext in [false, true] {
                let store = makeBatchContextStore()
                let contexts = store.contextStore
                let other = target == "root" ? "codex_root" : "root"
                contexts.upsert(.init(
                    sessionID: target, threadID: "independent", environment: .init(runtimeProvider: "codex")
                ), fallbackSessionID: nil)
                let sparse = historyRow(target, context: useContext
                    ? .init(sessionID: target, threadID: target, status: .init(type: "idle"))
                    : nil)
                contexts.upsertSessions([sparse])
                XCTAssertEqual(contexts.context(for: target)?.threadID, "independent")
                contexts.upsertSessions((0..<64).map { historyRow("later-\($0)") })
                contexts.trimListSummaries(keeping: []) { _ in false }
                XCTAssertNil(contexts.context(for: "later-0"))
                XCTAssertEqual(contexts.context(for: target)?.threadID, "independent")
                contexts.upsertSessions([sparse])
                replayMemberPage(store, parent: "root", key: other)
                let protected = try XCTUnwrap(contexts.context(for: target))
                XCTAssertEqual(protected.threadID, "independent")
                XCTAssertTrue(protected.subagents.isEmpty)
                XCTAssertEqual(contexts.context(for: other)?.subagents.map(\.id), ["member-root"])
            }
        }
    }
}

extension ConversationDataFlowTests {
    func testEqualSizeReplayCannotReviveOnlyTheProjectedMember() throws {
        for source in ["root", "codex_root"] {
            for event in ["history", "progress", "start"] {
                let store = makeBatchContextStore()
                let contexts = store.contextStore
                store.replaceSessionsIfChanged(with: [historyRow(source)], projectID: "sample")
                store.selectedSessionID = source
                var row = SessionContextSubagent(
                    id: "child", parentThreadID: "root", nickname: "Review",
                    status: "completed", assignment: "Retained"
                )
                row.isHistory = true
                store.ingestMemberHistory(
                    .init(sessionID: source, threadID: "root", subagents: [row]),
                    sessionID: source, earlier: false
                )
                store.conversationStore.appendSystem("Fixture", sessionID: source, createdAt: Date(timeIntervalSince1970: 1))
                for index in 0..<ConversationStore.retainedSessionLimit {
                    replayMemberPage(store, parent: "other-\(index)")
                }
                var sparse = SessionContextSubagent(id: row.id, parentThreadID: "root", status: "running")
                sparse.isHistory = event == "history"
                sparse.startsExecution = event == "start"
                let update = SessionContextSnapshot(sessionID: source, threadID: "root", subagents: [sparse])
                if !sparse.isHistory {
                    contexts.upsert(update, fallbackSessionID: nil)
                } else {
                    store.ingestMemberHistory(update, sessionID: source, earlier: false)
                }
                for key in ["root", "codex_root"] {
                    let member = try XCTUnwrap(contexts.context(for: key)?.subagents.first)
                    XCTAssertEqual(member.id, "child")
                    XCTAssertEqual(member.nickname, "Review")
                    XCTAssertEqual(member.assignment, "Retained")
                    XCTAssertEqual(member.status, event == "start" ? "running" : "completed", event)
                }
            }
        }
    }

    func testListReclamationProtectsBothParentSpellingsForASparseChild() {
        for parent in ["root", "codex_root"] {
            let contexts = makeBatchContextStore().contextStore
            let child = SessionContextSnapshot(
                sessionID: "child", parentThreadID: parent, isSubagent: true, status: .init(type: "notLoaded")
            )
            contexts.upsertSessions([historyRow("root"), historyRow("codex_root"), historyRow("child", context: child)])
            contexts.upsertSessions((0..<64).map { historyRow("later-\($0)") })
            contexts.trimListSummaries(keeping: []) { _ in false }
            XCTAssertEqual(contexts.context(for: "child")?.parentThreadID, parent)
            XCTAssertNotNil(contexts.context(for: "root"))
            XCTAssertNotNil(contexts.context(for: "codex_root"))
            XCTAssertNil(contexts.context(for: "later-0"))
        }
    }

    func testListReclamationCannotDropMetadataContributedOnlyByAnEarlierRow() throws {
        let store = makeBatchContextStore()
        let contexts = store.contextStore
        let source = SessionContextSource(id: "thread_source", kind: "thread", label: "External", subtitle: nil)
        let rich = SessionContextSnapshot(
            sessionID: "rich", threadID: "rich", status: .init(type: "idle"), sources: [source]
        )
        contexts.upsertSessions([historyRow("rich", context: rich)])
        contexts.upsertSessions([historyRow("rich")])
        let current = try XCTUnwrap(contexts.context(for: "rich"))
        XCTAssertTrue(current.sources.contains(source))
        contexts.upsertSessions((0..<64).map { historyRow("later-\($0)") })
        contexts.trimListSummaries(keeping: []) { _ in false }
        XCTAssertTrue(contexts.context(for: "rich")?.sources.contains(source) == true)
        XCTAssertNil(contexts.context(for: "later-0"))
    }
}

extension ConversationDataFlowTests {
    private func checkBoundAfterOpeningPages(idle: Bool, member: Bool) throws {
        let store = makeBatchContextStore()
        let limit = ConversationStore.retainedSessionLimit
        let when = Date(timeIntervalSince1970: 3)
        var ids: [String] = []
        for batch in 0..<4 {
            let rows = (0..<limit).map { index in
                let id = "row-\(batch)-\(index)"
                return historyRow(id, context: .init(
                    sessionID: id, threadID: id, isSubagent: false,
                    status: .init(type: "notLoaded"), updatedAt: when
                ))
            }
            store.replaceSessionsIfChanged(with: rows, projectID: "sample")
            for row in rows {
                let id = row.id
                ids.append(id)
                var worker = SessionContextSubagent(id: "worker-\(id)", parentThreadID: id, status: "completed")
                worker.isHistory = true
                let page = SessionContextSnapshot(
                    sessionID: id, threadID: id, status: idle ? .init(type: "idle") : nil,
                    subagents: member ? [worker] : [], updatedAt: when
                )
                store.ingestMemberHistory(page, sessionID: id, earlier: false)
                store.conversationStore.appendSystem("sample", sessionID: id, createdAt: when)
            }
        }
        store.replaceSessionsIfChanged(with: [], projectID: "sample")
        let kept = ids.filter { store.contextStore.context(for: $0) != nil }
        let workers = ids.filter { store.contextStore.context(for: $0)?.subagents.isEmpty == false }
        XCTAssertLessThanOrEqual(kept.count, 2 * limit)
        XCTAssertEqual(workers.count, member ? limit : 0)
        if idle {
            XCTAssertEqual(store.contextStore.context(for: try XCTUnwrap(ids.last))?.status?.type, "idle")
        }
    }

    func testHistoryLoadDoesNotPinEveryFormerListSummary() throws {
        for member in [false, true] { try checkBoundAfterOpeningPages(idle: true, member: member) }
    }

    func testHistoryWithoutStatusKeepsListWindowBounded() throws {
        for member in [false, true] { try checkBoundAfterOpeningPages(idle: false, member: member) }
    }

    private func checkLatestMemberStatus(afterRetiring: Bool) {
        for source in ["root", "codex_root"] {
            let store = makeBatchContextStore()
            let contexts = store.contextStore
            func ingest(_ turn: Int, _ status: String, live: Bool = false) {
                var row = SessionContextSubagent(id: "member", parentThreadID: "root", status: status)
                if !live {
                    row.isHistory = true
                    row.historyPosition = .init(page: 0, turn: turn, offset: 0)
                }
                let page = SessionContextSnapshot(sessionID: source, threadID: "root", subagents: [row])
                if live {
                    contexts.upsert(page, fallbackSessionID: nil)
                } else {
                    store.ingestMemberHistory(page, sessionID: source, earlier: false)
                }
            }
            ingest(7, "running", live: afterRetiring)
            if afterRetiring { contexts.clearLiveApprovals(parent: source) }
            ingest(1, "completed")
            for id in ["root", "codex_root"] {
                let member = contexts.context(for: id)?.subagents.first
                XCTAssertEqual(member?.status, "completed", "\(source) -> \(id)")
                XCTAssertEqual(member?.isHistory, true)
            }
        }
    }

    func testRestartedFirstPageUpdatesPreviousMemberAliasPosition() {
        checkLatestMemberStatus(afterRetiring: false)
    }

    func testRetiredConnectionHistoryAlsoSettlesThePreviousMemberAlias() {
        checkLatestMemberStatus(afterRetiring: true)
    }
}

extension ConversationDataFlowTests {
    func testExplicitCodexParentKeepsItsListedChildWhenBareIDBelongsElsewhere() throws {
        for provider in ["claude", "codex"] {
            try checkChildArrivalOrders(otherProvider: provider)
        }
    }

    private func checkChildArrivalOrders(otherProvider: String) throws {
        enum Update { case bare, qualified, child }
        let orders: [[Update]] = [
            [.bare, .qualified, .child], [.bare, .child, .qualified],
            [.qualified, .bare, .child], [.qualified, .child, .bare],
            [.child, .bare, .qualified], [.child, .qualified, .bare]
        ]
        for order in orders {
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
            for step in order {
                switch step {
                case .bare:
                    contexts.upsert(.init(
                        sessionID: "parent", threadID: "independent", environment: .init(runtimeProvider: otherProvider)
                    ), fallbackSessionID: nil)
                case .qualified:
                    contexts.upsert(.init(
                        sessionID: "codex_parent", threadID: "parent", environment: .init(runtimeProvider: "codex")
                    ), fallbackSessionID: nil)
                case .child:
                    contexts.upsertSessions([child])
                }
            }
            for _ in 0..<2 {
                let direct = try XCTUnwrap(contexts.context(for: "codex_parent"))
                XCTAssertEqual(direct.threadID, "parent")
                XCTAssertEqual(direct.subagents.map(\.id), ["child"], "\(order) / \(otherProvider)")
                XCTAssertEqual(contexts.memberNames(parent: "codex_parent")["child"], "Worker")
                let other = try XCTUnwrap(contexts.context(for: "parent"))
                XCTAssertEqual(other.threadID, "independent")
                XCTAssertTrue(other.subagents.isEmpty)
                XCTAssertTrue(contexts.memberNames(parent: "parent").isEmpty)
                contexts.upsertSessions([child])
            }
            contexts.setSubagentPendingApproval(
                parentSessionID: "parent", childSessionID: "child",
                approval: .init(id: "review", title: "Review", kind: "command", count: nil)
            )
            XCTAssertTrue(try XCTUnwrap(contexts.context(for: "parent")).subagents.isEmpty)
            let pending = contexts.context(for: "codex_parent")?.subagents.first?.pendingApproval
            XCTAssertEqual(pending?.id, "review")
            XCTAssertEqual(pending?.owningSessionID, "child")
            contexts.setSubagentPendingApproval(
                parentSessionID: "parent", childSessionID: "child", approval: nil, resolvedApprovalID: "review"
            )
            XCTAssertNil(contexts.context(for: "codex_parent")?.subagents.first?.pendingApproval)
            XCTAssertTrue(try XCTUnwrap(contexts.context(for: "parent")).subagents.isEmpty)
        }
    }
}

extension ConversationDataFlowTests {
    func testSelectedMemberKeepsTurnOrderWhenTranscriptLeavesMemory() {
        for (evict, retire) in [(false, false), (true, false), (true, true)] {
            let store = makeBatchContextStore()
            store.selectedSessionID = "root"
            store.ingestMemberHistory(nil, sessionID: "root", earlier: false)
            let when = Date(timeIntervalSince1970: 3)
            store.conversationStore.appendSystem("sample", sessionID: "root", createdAt: when)
            func apply(_ turn: String, _ status: String, _ sequence: EventSequence) {
                let row = SessionContextSubagent(id: "child", parentThreadID: "root", status: status)
                var page = SessionContextSnapshot(sessionID: "root", threadID: "root", subagents: [row])
                page.progressChanges = [.init(turnID: turn, members: [row], sequence: sequence)]
                store.contextStore.upsert(page, fallbackSessionID: nil)
            }
            apply("newer", "running", 20)
            if evict {
                for i in 0..<ConversationStore.retainedSessionLimit {
                    store.conversationStore.appendSystem("sample", sessionID: "unrelated-\(i)", createdAt: when)
                }
            }
            if retire {
                let key = ScopedSessionID(profileID: store.appStore.activeHostScope.profileID, sessionID: "root")
                XCTAssertNil(store.contextStore.turnProgress.slot(for: key, turn: "newer"))
                store.contextStore.resetMemberHistory(parent: "root", retiringConnection: true)
                apply("replacement", "running", 1)
                XCTAssertEqual(store.contextStore.turnProgress.layout(for: key).latestLiveTurn, "replacement")
                continue
            }
            apply("earlier", "completed", 10)
            for key in ["root", "codex_root"] {
                let row = store.contextStore.context(for: key)?.subagents.first
                XCTAssertEqual(row?.status, "running", "evicted=\(evict) key=\(key)")
            }
            apply("newer", "completed", 21)
            XCTAssertEqual(store.contextStore.context(for: "root")?.subagents.first?.status, "completed")
        }
    }

    func testCompletedTasksFromReadDoNotPinColdSummariesOrEraseIncrementalTasks() throws {
        let store = makeBatchContextStore()
        let limit = ConversationStore.retainedSessionLimit
        let contexts = store.contextStore
        let when = Date(timeIntervalSince1970: 3)
        var ids: [String] = []
        let kinds = ["command", "file_change", "mcp_tool", "subagent", "web_search", "dynamic_tool"]
        for batch in 0..<4 {
            let rows = (0..<limit).map { historyRow("summary-\(batch)-\($0)") }
            store.replaceSessionsIfChanged(with: rows, projectID: "sample")
            for row in rows {
                let id = row.id
                ids.append(id)
                let task = SessionContextTask(
                    id: "task-\(id)", kind: ids.count == 4 ? "unknown" : kinds[ids.count % kinds.count],
                    title: "Sample", status: ids.count == 3 ? "running" : "completed"
                )
                let page = SessionContextSnapshot(
                    sessionID: id, threadID: id, status: .init(type: "idle"),
                    environment: .init(runtimeProvider: "codex"), tasks: [task],
                    sources: [.init(id: "thread_source", kind: "session", label: "codex", subtitle: nil)]
                )
                if ids.count == 1 || ids.count == 2 {
                    let external = SessionContextTask(
                        id: "separate", kind: "web_search", title: "Earlier", status: "completed"
                    )
                    if ids.count == 1 { contexts.upsert(.init(sessionID: id, tasks: [external]), fallbackSessionID: nil) }
                    store.ingestMemberHistory(page, sessionID: id, earlier: false)
                    if ids.count == 2 { contexts.upsert(.init(sessionID: id, tasks: [external]), fallbackSessionID: nil) }
                } else {
                    store.ingestMemberHistory(page, sessionID: id, earlier: false)
                }
                store.conversationStore.appendSystem("sample", sessionID: id, createdAt: when)
            }
        }
        store.replaceSessionsIfChanged(with: [], projectID: "sample")
        // The first four rows have an independent update, an active task or an unknown kind.
        let cold = ids.dropFirst(4).filter { contexts.context(for: $0) != nil }
        XCTAssertLessThanOrEqual(cold.count, 2 * limit)
        for id in ids.prefix(2) {
            XCTAssertTrue(try XCTUnwrap(contexts.context(for: id)).tasks.contains { $0.id == "separate" })
        }
        XCTAssertEqual(contexts.context(for: ids[2])?.tasks.first?.status, "running")
        XCTAssertEqual(contexts.context(for: ids[3])?.tasks.first?.kind, "unknown")
        for id in ids.dropFirst(4).prefix(kinds.count) {
            XCTAssertNil(contexts.context(for: id))
        }
        XCTAssertEqual(contexts.context(for: try XCTUnwrap(ids.last))?.tasks.first?.status, "completed")
    }
}

extension ConversationDataFlowTests {
    func testDirectHistoryEvictionKeepsSelectionAndRestoresCompletedTasks() throws {
        let store = makeBatchContextStore()
        let limit = ConversationStore.retainedSessionLimit
        let when = Date(timeIntervalSince1970: 3)
        let ids = (0..<(limit * 4)).map { "direct-\($0)" }
        store.selectedSessionID = ids[0]
        let kinds = ["command", "file_change", "mcp_tool", "subagent", "web_search", "dynamic_tool"]
        func visit(_ id: String) {
            let page = SessionContextSnapshot(
                sessionID: id, threadID: id, status: .init(type: "idle"),
                environment: .init(runtimeProvider: "codex"),
                tasks: kinds.map {
                    SessionContextTask(id: "\($0)-\(id)", kind: $0, title: "Sample", status: "completed")
                }
            )
            store.ingestMemberHistory(page, sessionID: id, earlier: false)
            store.conversationStore.appendSystem("sample", sessionID: id, createdAt: when)
        }
        ids.forEach { visit($0) }
        let contexts = store.contextStore
        XCTAssertNotNil(contexts.context(for: ids[0]))
        XCTAssertNil(contexts.context(for: ids[1]))
        XCTAssertEqual(ids.filter { contexts.context(for: $0) != nil }.count, limit + 1)
        visit(ids[1])
        let restored = try XCTUnwrap(contexts.context(for: ids[1]))
        XCTAssertEqual(Set(restored.tasks.map(\.id)), Set(kinds.map { "\($0)-\(ids[1])" }))
        XCTAssertEqual(ids.filter { contexts.context(for: $0) != nil }.count, limit + 1)
    }
}
