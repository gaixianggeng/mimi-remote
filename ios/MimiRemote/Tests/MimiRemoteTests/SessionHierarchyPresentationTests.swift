import XCTest
@testable import MimiRemote

/// Claude 桌面版派生会话的列表分组：只认 `spawnedFromThreadID`，父会话不在同一列表时平铺。
final class SessionHierarchyPresentationTests: XCTestCase {
    func testFamilyTakesThePositionOfItsMostRecentMember() {
        // 输入顺序就是列表排序：子会话最近活动，所以整个家族排到它的位置。
        let sessions = [
            session("child-a", spawnedFrom: "root"),
            session("other"),
            session("root"),
            session("child-b", spawnedFrom: "root")
        ]
        let families = SessionHierarchy.families(sessions)
        XCTAssertEqual(families.map(\.root.id), ["root", "other"])
        XCTAssertEqual(families.first?.children.map(\.id), ["child-a", "child-b"])
        XCTAssertEqual(families.first?.leader.id, "child-a")

        let rows = SessionHierarchy.rows(families, collapsedRootIDs: [])
        XCTAssertEqual(rows.map(\.id), ["root", "child-a", "child-b", "other"])
        XCTAssertEqual(rows[0].role, .root(childCount: 2, isExpanded: true))
        XCTAssertEqual(rows[1].role, .child(parent: sessions[2], isLast: false))
        XCTAssertEqual(rows[2].role, .child(parent: sessions[2], isLast: true))
        XCTAssertEqual(rows[3].role, .root(childCount: 0, isExpanded: true))
    }

    func testCollapsedRootHidesItsChildren() {
        let families = SessionHierarchy.families([session("root"), session("child", spawnedFrom: "root")])
        let rows = SessionHierarchy.rows(families, collapsedRootIDs: ["root"])
        XCTAssertEqual(rows.map(\.id), ["root"])
        XCTAssertEqual(rows.first?.role, .root(childCount: 1, isExpanded: false))
    }

    func testChildStaysFlatWhenItsParentIsNotInTheList() {
        let families = SessionHierarchy.families([session("child", spawnedFrom: "elsewhere"), session("other")])
        XCTAssertEqual(families.map(\.root.id), ["child", "other"])
        XCTAssertTrue(families.allSatisfy(\.children.isEmpty))
    }

    func testGrandchildrenAttachToTheTopAncestorWithOneIndent() {
        let families = SessionHierarchy.families([
            session("grandchild", spawnedFrom: "child"),
            session("root"),
            session("child", spawnedFrom: "root")
        ])
        XCTAssertEqual(families.map(\.root.id), ["root"])
        XCTAssertEqual(families.first?.children.map(\.id), ["grandchild", "child"])

        // 中间那层不在列表里时，链断开：孙会话找不到父会话，保持平铺。
        let broken = SessionHierarchy.families([session("grandchild", spawnedFrom: "child"), session("root")])
        XCTAssertEqual(broken.map(\.root.id), ["grandchild", "root"])
    }

    func testCyclesAndSelfReferencesStayFlat() {
        let families = SessionHierarchy.families([
            session("a", spawnedFrom: "b"),
            session("b", spawnedFrom: "a"),
            session("self", spawnedFrom: "self")
        ])
        XCTAssertEqual(families.map(\.root.id), ["a", "b", "self"])
        XCTAssertTrue(families.allSatisfy(\.children.isEmpty))
        XCTAssertNil(session("self", spawnedFrom: "self").spawnedFromThreadID)
    }

    func testParentMatchesByThreadIDAndOnlyWithinTheSameRuntime() {
        // App 内会话 ID 可能与线程 ID 不同；派生来源记录的是线程 ID。
        let root = session("app-root", resumeID: "thread-root")
        let child = session("child", spawnedFrom: "thread-root")
        XCTAssertEqual(SessionHierarchy.families([root, child]).map(\.root.id), ["app-root"])

        let codexRoot = session("thread-root", runtime: "codex")
        XCTAssertEqual(SessionHierarchy.families([codexRoot, child]).map(\.root.id), ["thread-root", "child"])
    }

    func testListsWithoutSpawnedSessionsKeepTheirOrder() {
        let sessions = [session("b"), session("a"), session("c")]
        let families = SessionHierarchy.families(sessions)
        XCTAssertEqual(families.map(\.root.id), ["b", "a", "c"])
        XCTAssertEqual(SessionHierarchy.rows(families, collapsedRootIDs: []).map(\.id), ["b", "a", "c"])
    }

    func testHistoryGroupsPlaceTheFamilyByItsMostRecentMember() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 18, hour: 12)))
        let yesterday = now.addingTimeInterval(-26 * 3_600)
        // 今天派生的子会话不能和昨天的父会话被拆到两段。
        let groups = SessionHierarchy.historyFamilyGroups(
            [
                session("child", spawnedFrom: "root", recencyAt: now.addingTimeInterval(-600)),
                session("root", recencyAt: yesterday),
                session("old", recencyAt: yesterday)
            ],
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(groups.map(\.bucket), [.today, .yesterday])
        XCTAssertEqual(groups.first?.families.map(\.root.id), ["root"])
        XCTAssertEqual(groups.first?.families.first?.children.map(\.id), ["child"])
        XCTAssertEqual(groups.last?.families.map(\.root.id), ["old"])
    }

    func testActiveChildPullsItsFamilyIntoTheEarlierSection() {
        // 子会话在跑、父会话已完成：整个家族随领头的子会话进入「进行中」，父行的收起也能管到它。
        let sections = SessionHierarchy.sectionedFamilies([
            (key: "active", sessions: [session("child", spawnedFrom: "root")]),
            (key: "history", sessions: [session("root"), session("other")])
        ])
        XCTAssertEqual(sections.map(\.key), ["active", "history"])
        XCTAssertEqual(sections[0].families.map(\.root.id), ["root"])
        XCTAssertEqual(sections[0].families.first?.children.map(\.id), ["child"])
        XCTAssertEqual(sections[1].families.map(\.root.id), ["other"])

        // 成员全被带走的段不再出现，避免留下空标题。
        let emptied = SessionHierarchy.sectionedFamilies([
            (key: "active", sessions: [session("child", spawnedFrom: "root")]),
            (key: "history", sessions: [session("root")])
        ])
        XCTAssertEqual(emptied.map(\.key), ["active"])
    }

    func testSessionListPartitionKeepsFamiliesTogetherAcrossLifecycleSections() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 18, hour: 12)))
        let partition = SessionListFamilyPartition(
            SessionListPartition(
                active: [session("child", spawnedFrom: "root")],
                pinned: [],
                history: [session("root", recencyAt: now), session("other", recencyAt: now)]
            ),
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(partition.active.map(\.root.id), ["root"])
        XCTAssertEqual(partition.active.first?.children.map(\.id), ["child"])
        XCTAssertEqual(partition.historyGroups.flatMap(\.families).map(\.root.id), ["other"])
        XCTAssertEqual(partition.orderedFamilies.map(\.root.id), ["root", "other"])
    }

    func testSessionListFamilyPartitionOrdersAttentionActivePinnedHistoryAndHidesEmptyAttention() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 18, hour: 15)))
        let yesterday = now.addingTimeInterval(-26 * 3_600)

        let approval = session("approval", status: SessionStatus.waitingForApproval.rawValue, recencyAt: now)
        let running = session("running", status: SessionStatus.running.rawValue, recencyAt: now)
        let pinned = session("pinned", status: SessionStatus.history.rawValue, recencyAt: yesterday)
        let todayHistory = session("today-history", status: SessionStatus.history.rawValue, recencyAt: now.addingTimeInterval(-600))
        let yesterdayHistory = session("yesterday-history", status: SessionStatus.history.rawValue, recencyAt: yesterday)

        let withAttention = SessionListFamilyPartition(
            SessionListPartition(
                sessions: [approval, running, pinned, todayHistory, yesterdayHistory],
                pinnedIDs: [pinned.id],
                now: now
            ),
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(withAttention.attention.map(\.root.id), ["approval"])
        XCTAssertEqual(withAttention.active.map(\.root.id), ["running"])
        XCTAssertEqual(withAttention.pinned.map(\.root.id), ["pinned"])
        XCTAssertEqual(withAttention.historyGroups.map(\.bucket), [.today, .yesterday])
        XCTAssertEqual(
            withAttention.orderedFamilies.map(\.root.id),
            ["approval", "running", "pinned", "today-history", "yesterday-history"]
        )

        // 无待处理会话时「待你处理」为空，页面自动隐藏该分组。
        let withoutAttention = SessionListFamilyPartition(
            SessionListPartition(
                sessions: [running, pinned, todayHistory],
                pinnedIDs: [pinned.id],
                now: now
            ),
            now: now,
            calendar: calendar
        )
        XCTAssertTrue(withoutAttention.attention.isEmpty)
        XCTAssertEqual(withoutAttention.orderedFamilies.map(\.root.id), ["running", "pinned", "today-history"])
    }

    func testSessionListPartitionUsesSharedAttentionPolicy12hWindowAndDeduplicatesPinned() throws {
        let baseDate = Date(timeIntervalSince1970: 1_785_110_400)
        let approval = session("approval", status: SessionStatus.waitingForApproval.rawValue, recencyAt: baseDate)
        let waitingInput = session("input", status: SessionStatus.waitingForInput.rawValue, recencyAt: baseDate)
        var computerWaiting = session("computer-wait", status: SessionStatus.running.rawValue, recencyAt: baseDate)
        computerWaiting.canAcceptDirectInput = false
        computerWaiting.claudeOwner = ClaudeSessionOwner(
            entrypoint: "cli", kind: "interactive", status: "waiting", pid: 99, waitingKind: .permission
        )
        let memberBlocked = session("member-blocked", status: SessionStatus.history.rawValue, recencyAt: baseDate)
        let memberWorking = session("member-working", status: SessionStatus.history.rawValue, recencyAt: baseDate)
        let pinnedFailed = session("pinned-failed", status: SessionStatus.failed.rawValue, recencyAt: baseDate)
        let localDraft = AgentSession(
            id: "local:draft", projectID: "demo", project: "Demo", dir: "/tmp/demo",
            title: "draft", status: "draft", source: "local", runtimeProvider: nil,
            resumeID: nil, createdAt: baseDate, updatedAt: baseDate, recencyAt: baseDate
        )
        let normalPinned = session("normal-pinned", status: SessionStatus.history.rawValue, recencyAt: baseDate)

        var members = MemberActivityGroups()
        members.values[MemberIndexKey(memberBlocked)] = .attention
        members.values[MemberIndexKey(memberWorking)] = .working

        let allInputs = [
            approval, waitingInput, computerWaiting, memberBlocked,
            pinnedFailed, pinnedFailed, // 重复输入须去重
            memberWorking, localDraft, normalPinned
        ]

        // 12h 窗口内：已置顶的失败会话只进「待你处理」，不重复出现在「已置顶」。
        let beforeExpiry = baseDate.addingTimeInterval(SessionAttentionPolicy.failedAttentionWindow - 1)
        let fresh = SessionListPartition(
            sessions: allInputs,
            pinnedIDs: [pinnedFailed.id, normalPinned.id, approval.id],
            now: beforeExpiry,
            members: members
        )
        XCTAssertEqual(
            fresh.attention.map(\.id),
            ["approval", "input", "computer-wait", "member-blocked", "pinned-failed"]
        )
        XCTAssertEqual(fresh.active.map(\.id), ["member-working", "local:draft"])
        XCTAssertEqual(fresh.pinned.map(\.id), ["normal-pinned"])
        XCTAssertTrue(fresh.history.isEmpty)

        // 跨过 12h 窗口：失败会话移出「待你处理」，因已置顶自动回到「已置顶」，仍保持每条只出现一次。
        let afterExpiry = baseDate.addingTimeInterval(SessionAttentionPolicy.failedAttentionWindow + 1)
        let expired = SessionListPartition(
            sessions: allInputs,
            pinnedIDs: [pinnedFailed.id, normalPinned.id, approval.id],
            now: afterExpiry,
            members: members
        )
        XCTAssertEqual(
            expired.attention.map(\.id),
            ["approval", "input", "computer-wait", "member-blocked"]
        )
        XCTAssertEqual(expired.pinned.map(\.id), ["pinned-failed", "normal-pinned"])
        XCTAssertTrue(expired.history.isEmpty)

        // 显式分区构造也必须按优先级去重。
        let deduped = SessionListPartition(
            attention: [approval],
            active: [approval, memberWorking],
            pinned: [approval, normalPinned],
            history: [normalPinned]
        )
        XCTAssertEqual(deduped.attention.map(\.id), ["approval"])
        XCTAssertEqual(deduped.active.map(\.id), ["member-working"])
        XCTAssertEqual(deduped.pinned.map(\.id), ["normal-pinned"])
        XCTAssertTrue(deduped.history.isEmpty)
    }

    func testAttentionFamilyStaysIntactWhenEitherChildOrParentNeedsAttention() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 18, hour: 15)))

        // 子会话等待审批、父会话已置顶历史：整个家族整体进入「待你处理」，不被撕裂到两个分组。
        let pinnedParent = session("parent-a", status: SessionStatus.history.rawValue, recencyAt: now)
        let waitingChild = session(
            "child-a",
            spawnedFrom: "parent-a",
            status: SessionStatus.waitingForApproval.rawValue,
            recencyAt: now
        )
        // 父会话 12h 内失败、子会话正在运行：整个家族整体进入「待你处理」。
        let failedParent = session("parent-b", status: SessionStatus.failed.rawValue, recencyAt: now.addingTimeInterval(-3_600))
        let runningChild = session(
            "child-b",
            spawnedFrom: "parent-b",
            status: SessionStatus.running.rawValue,
            recencyAt: now
        )
        let unrelated = session("other", status: SessionStatus.history.rawValue, recencyAt: now)

        let partition = SessionListFamilyPartition(
            SessionListPartition(
                sessions: [waitingChild, runningChild, failedParent, pinnedParent, unrelated],
                pinnedIDs: [pinnedParent.id],
                now: now
            ),
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(partition.attention.map(\.root.id), ["parent-a", "parent-b"])
        XCTAssertEqual(partition.attention[0].children.map(\.id), ["child-a"])
        XCTAssertEqual(partition.attention[1].children.map(\.id), ["child-b"])
        XCTAssertTrue(partition.active.isEmpty, "已被带进待你处理的运行中子会话不得留在进行中")
        XCTAssertTrue(partition.pinned.isEmpty, "已被带进待你处理的置顶父会话不得留在已置顶")
        XCTAssertEqual(partition.historyGroups.flatMap(\.families).map(\.root.id), ["other"])
    }

    func testThreadListFieldProjectsIntoTheSession() async throws {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        let project = AgentProject(id: "repo", name: "Repo", path: "/tmp/repo")
        let thread: [String: CodexAppServerJSONValue] = [
            "id": .string("child-thread"),
            "sessionId": .string("child-thread"),
            "cwd": .string(project.path),
            "name": .string("派生会话"),
            "status": .object(["type": .string("idle")]),
            "canAcceptDirectInput": .bool(true),
            "spawnedFromThreadId": .string("root-thread"),
            "mimiRemote": .object([
                "projectId": .string(project.id),
                "projectName": .string(project.name),
                "projectPath": .string(project.path),
                "readOnly": .bool(false)
            ])
        ]
        let session = try await runtime.agentSession(from: thread, projects: [project], fallbackProject: nil)
        XCTAssertEqual(session.spawnedFromThreadID, "root-thread")
        // 派生会话是完整会话：不是子 Agent，也不因此变成只读。
        XCTAssertFalse(session.isSubagentThread)
        XCTAssertTrue(session.allowsDirectInput)
    }

    @MainActor
    func testPartialSnapshotsKeepTheKnownSpawnSource() {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { DelayedCreateSessionClient(projects: [], sessions: []) }
        )
        let known = session("child", spawnedFrom: "root")
        let partial = session("child")
        XCTAssertEqual(store.sessionPreservingSubagentOwnership(partial, withKnown: known).spawnedFromThreadID, "root")

        let workspace = AgentWorkspace(
            id: "demo", name: "Demo", path: "/tmp/demo",
            rootProjectID: "demo", rootProjectName: "Demo", rootProjectPath: "/tmp/demo", lastOpenedAt: Date()
        )
        XCTAssertEqual(store.session(known, in: workspace).spawnedFromThreadID, "root", "工作区投影不得丢掉派生来源")
    }

    private func session(
        _ id: SessionID,
        spawnedFrom: String? = nil,
        resumeID: String? = nil,
        runtime: String = "claude",
        status: String = "history",
        recencyAt: Date? = nil
    ) -> AgentSession {
        AgentSession(
            id: id,
            projectID: "demo",
            project: "Demo",
            dir: "/tmp/demo",
            title: id,
            status: status,
            source: runtime,
            runtimeProvider: runtime,
            resumeID: resumeID ?? id,
            createdAt: nil,
            updatedAt: recencyAt,
            recencyAt: recencyAt,
            spawnedFromThreadID: spawnedFrom
        )
    }
}
