import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class TurnProgressTests: XCTestCase {
    private let scope = ScopedSessionID(profileID: "one", sessionID: "parent")
    private func message(_ role: ConversationMessage.Role, turn: String) -> ConversationMessage {
        var message = ConversationMessage(role: role, content: "Sample")
        message.turnID = turn
        return message
    }

    private func store() -> SessionContextStore {
        let store = SessionContextStore()
        store.activate(profileID: scope.profileID)
        return store
    }

    private func apply(_ update: TurnProgressUpdate, to store: SessionContextStore) {
        var delta = SessionContextSnapshot(sessionID: scope.sessionID, subagents: update.members)
        delta.progressChanges = [update]
        store.upsert(delta, fallbackSessionID: nil)
    }

    func testHistoricalWaitsAreNotLiveTicketsAndRetiredProgressKeepsEvidence() throws {
        let store = store()
        let when = Date(timeIntervalSince1970: 43_200)
        let plan = TurnPlanSnapshot(steps: [.init(title: "Inspect", status: "inProgress")])
        var worker = SessionContextSubagent(id: "a", parentThreadID: scope.sessionID, status: "running")
        worker.executionItemID = "a-1"
        let finished = SessionContextSubagent(id: "b", parentThreadID: scope.sessionID, status: "completed")
        apply(.init(turnID: "t", plan: plan, members: [worker, finished], sequence: 1, timestamp: when), to: store)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
        store.clearLiveApprovals(parent: scope.sessionID)
        apply(.init(turnID: "t", ended: true), to: store)
        XCTAssertNil(slot.content.counts[.running])
        XCTAssertEqual(slot.content.counts[.completed], 1)
        XCTAssertEqual(slot.content.plan, plan)
        XCTAssertTrue(slot.content.summary.contains(L10n.text("ui.turn_progress_sync")))
        let waits = ["waiting_for_approval", "waiting_for_input"].map { status in
            var old = SessionContextSubagent(id: status, parentThreadID: scope.sessionID, status: status)
            old.isHistory = true
            return old
        }
        apply(.init(turnID: "t", members: waits, isHistory: true), to: store)
        XCTAssertTrue(slot.content.attention.isEmpty)
        XCTAssertNil(slot.content.counts[.awaitingInput])
        XCTAssertNil(slot.content.counts[.awaitingApproval])
        XCTAssertEqual(slot.content.planUpdatedAt, when)
        XCTAssertEqual(slot.content.counts[.awaitingSync], 3)
        XCTAssertEqual(slot.content.members.first?.updatedAt, when)
        XCTAssertTrue(slot.content.members.first?.statusLabel.contains(L10n.text("ui.turn_progress_sync")) == true)
    }

    func testIndependentPlanAndMemberConfirmationAfterSparseReplay() throws {
        let store = store()
        let when = Date(timeIntervalSince1970: 60)
        let plan = TurnPlanSnapshot(steps: [.init(title: "Inspect", status: "inProgress")])
        let worker = SessionContextSubagent(id: "a", parentThreadID: scope.sessionID, status: "running")
        apply(.init(turnID: "t", plan: plan, members: [worker], sequence: 10, timestamp: when), to: store)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
        store.clearLiveApprovals(parent: scope.sessionID)
        let later = when.addingTimeInterval(90)
        let sparse = SessionContextSubagent(id: "a", parentThreadID: scope.sessionID, nickname: "Analyst")
        apply(.init(turnID: "t", members: [sparse], sequence: 11, timestamp: later), to: store)
        apply(.init(turnID: "t", plan: plan, sequence: 9, timestamp: later), to: store)
        XCTAssertTrue(slot.content.planNeedsSync)
        XCTAssertEqual(slot.content.planUpdatedAt, when)
        XCTAssertEqual(slot.content.members.first?.displayStatus, .awaitingSync)
        XCTAssertEqual(slot.content.members.first?.updatedAt, when)
        XCTAssertEqual(SubagentStatusPresentation.displayStatus(
            for: try XCTUnwrap(store.context(for: scope.sessionID)?.subagents.first)), .awaitingSync)
        apply(.init(turnID: "t", members: [worker], sequence: 12, timestamp: later), to: store)
        XCTAssertTrue(slot.content.planNeedsSync)
        XCTAssertEqual(slot.content.members.first?.displayStatus, .running)
        XCTAssertEqual(slot.content.members.first?.updatedAt, later)
        apply(.init(turnID: "t", plan: plan, sequence: 13, timestamp: later), to: store)
        XCTAssertFalse(slot.content.planNeedsSync)
        XCTAssertEqual(slot.content.planUpdatedAt, later)
        apply(.init(turnID: "t", plan: plan, sequence: 14, timestamp: Date()), to: store)
        XCTAssertEqual(slot.content.planUpdatedAt, later)
    }

    func testPlanIsAnOrderedReplacementNotATranscriptAndEmptyClearsIt() async throws {
        let store = store()
        var projector = CodexAppServerEventProjector()
        let reducer = EventReducer()
        func send(_ plan: CodexAppServerJSONValue) async throws {
            let notification = CodexAppServerNotification(method: "turn/plan/updated", params: .object([
                "threadId": .string(scope.sessionID), "turnId": .string("turn"), "plan": plan
            ]))
            let event = try XCTUnwrap(projector.project(notification))
            let output = await reducer.reduce(event, fallbackSessionID: scope.sessionID, outputIdleClearDelay: 0)
            XCTAssertTrue(output.messageMutations.isEmpty)
            for (delta, fallback) in output.contextUpdates { store.upsert(delta, fallbackSessionID: fallback) }
        }
        let steps: [CodexAppServerJSONValue] = (0..<12).map { i in
            .object(["step": .string("step-\(i)"), "status": .string(i == 2 ? "completed" : "pending")])
        }
        try await send(.array(steps))
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "turn"))
        XCTAssertEqual(slot.content.plan?.steps.count, 12)
        XCTAssertEqual(slot.content.completedSteps, 1)
        XCTAssertTrue(slot.content.members.isEmpty)
        try await send(.array([steps[2], steps[1]]))
        XCTAssertEqual(slot.content.plan?.steps.map(\.title), ["step-2", "step-1"])
        XCTAssertEqual(store.turnProgress.layout(for: scope).turns, ["turn"])
        try await send(.array([]))
        XCTAssertTrue(slot.content.isEmpty)
        XCTAssertTrue(store.turnProgress.layout(for: scope).turns.isEmpty)
    }

    func testIncompletePlanDoesNotEraseUsefulStateOrConvertOrdinaryText() throws {
        XCTAssertNil(TurnPlanSnapshot.parse(nil, explanation: "plain"))
        XCTAssertNil(TurnPlanSnapshot.parse(.array([.object(["step": .string("")])]), explanation: nil))
        var projector = CodexAppServerEventProjector()
        let event = projector.project(CodexAppServerNotification(method: "item/plan/delta", params: .object([
            "threadId": .string(scope.sessionID), "turnId": .string("turn"), "itemId": .string("plan"),
            "delta": .string("✓ Looks like a checklist")
        ])))
        guard case .messageCompleted(let message, _) = event else { return XCTFail("expected normal plan text") }
        XCTAssertNil(message.turnPlan)
        let store = store()
        let current = TurnPlanSnapshot(steps: [.init(title: "latest", status: "pending")])
        apply(.init(turnID: "turn", plan: current, revision: 3), to: store)
        apply(.init(turnID: "turn", plan: .init(steps: []), revision: 2), to: store)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "turn")?.content.plan, current)
    }

    func testProgressInsertsOnceAndDoesNotDisturbPlainRowsOrSteering() {
        let first = message(.user, turn: "one")
        let reply = message(.assistant, turn: "one")
        let second = message(.user, turn: "two")
        let rows: [ConversationTimelineItem] = [.message(first), .message(reply), .message(second)]
        let layout = TurnProgressLayout(turns: ["one", "hidden"])
        let expected: [ConversationTimelineItem] = [.message(first), .progress("one"), .message(reply), .message(second)]
        XCTAssertEqual(layout.insertingRows(in: rows, activeTurn: "two"), expected)
        XCTAssertEqual(layout.insertingRows(in: expected, activeTurn: "two"), expected)
        XCTAssertEqual(layout.insertingRows(in: [.message(reply)], activeTurn: nil), [.progress("one"), .message(reply)])
        XCTAssertEqual(layout.insertingRows(in: [], activeTurn: "one"), [.progress("one")])
        XCTAssertEqual(TurnProgressLayout().insertingRows(in: rows, activeTurn: "two"), rows)
        XCTAssertTrue(ConversationTimelineItem.progress("one").anchorMessageIDs.isEmpty)
    }

    func testOnlyLayoutChangesInvalidateRowsAndScrollDefersInsertion() {
        let source = ConversationTimelineSourceSnapshot(
            scope: scope, messages: [message(.user, turn: "t"), message(.assistant, turn: "t")], versions: .init()
        )
        let cache = ConversationTimelineItemCache()
        let plain = cache.snapshot(from: source)
        let layout = TurnProgressLayout(turns: ["t"])
        let suspended = cache.snapshot(from: source, progress: layout, suspendingUpdates: true)
        XCTAssertEqual(suspended.rowIDs, plain.rowIDs)
        let added = cache.snapshot(from: source, progress: layout)
        XCTAssertEqual(added.rowIDs.count, plain.rowIDs.count + 1)
        XCTAssertEqual(added.rowIDs[1], "progress:t")
        XCTAssertFalse(added.changes.contains(.presentation), "A new card is not an explicit request to stop following.")
        XCTAssertEqual(cache.snapshot(from: source, progress: layout).revision, added.revision)
        XCTAssertEqual(cache.snapshot(from: source).rowIDs, plain.rowIDs)
    }

    func testOneHundredMembersDoNotRepublishOnDuplicateAndFourthCanNeedAttention() throws {
        let store = store()
        var rows = (0..<100).map { i in
            SessionContextSubagent(id: "member-\(i)", parentThreadID: scope.sessionID,
                                   nickname: "reviewer", status: i == 3 ? "failed" : "running")
        }
        apply(.init(turnID: "turn", members: rows), to: store)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "turn"))
        XCTAssertFalse(slot.content.defaultExpanded)
        XCTAssertEqual(slot.content.attention.map(\.id), ["member-3"])
        XCTAssertNotEqual(slot.content.name(for: slot.content.members[0]), slot.content.name(for: slot.content.members[1]))
        var publications = 0
        let observation = slot.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }
        for i in 0..<1_000 { apply(.init(turnID: "turn", members: [rows[i % 100]], timestamp: Date()), to: store) }
        XCTAssertEqual(publications, 0)
        rows[0].status = "completed"
        apply(.init(turnID: "turn", members: [rows[0]]), to: store)
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(slot.content.members.first?.status, .completed)
        XCTAssertNil(store.turnProgress.slot(for: .init(profileID: "two", sessionID: scope.sessionID), turn: "turn"))
        store.remove(profileID: scope.profileID)
        XCTAssertTrue(store.turnProgress.layout(for: scope).turns.isEmpty)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "turn"))
    }

    func testSingleMemberEditRefreshesDuplicateNamesAndPinnedFailures() throws {
        let store = store()
        var a = SessionContextSubagent(id: "a", parentThreadID: scope.sessionID, nickname: "A", status: "running")
        let b = SessionContextSubagent(id: "b", parentThreadID: scope.sessionID, nickname: "B", status: "running")
        apply(.init(turnID: "t", members: [a, b]), to: store)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
        a.nickname = "B"
        apply(.init(turnID: "t", members: [a]), to: store)
        XCTAssertEqual(slot.content.nameByID, ["a": "B #1", "b": "B #2"])
        a.status = "failed"
        apply(.init(turnID: "t", members: [a]), to: store)
        a.statusMessage = "Latest failure"
        apply(.init(turnID: "t", members: [a]), to: store)
        XCTAssertEqual(slot.content.attention.first?.relation.statusMessage, "Latest failure")
        XCTAssertEqual(slot.content.counts, [.running: 1, .failed: 1])
    }

    func testInteractionFollowsOnlyItsMemberAndCannotLeakFromNewTurnToOld() throws {
        let store = store()
        let member = SessionContextSubagent(id: "child", parentThreadID: scope.sessionID, status: "running")
        apply(.init(turnID: "new", members: [member]), to: store)
        var old = member
        old.status = "completed"
        apply(.init(turnID: "old", members: [old], isHistory: true), to: store)
        var incoming = SessionContextSubagent(id: "child", parentThreadID: scope.sessionID)
        incoming.liveInputCount = 1
        store.upsert(.init(sessionID: scope.sessionID, subagents: [incoming]), fallbackSessionID: nil)
        let recent = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "new"))
        XCTAssertEqual(recent.content.members.first?.status, .awaitingInput)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "old")?.content.members.first?.status, .completed)
        store.clearLiveApprovals(parent: scope.sessionID)
        XCTAssertEqual(recent.content.members.first?.status, .running)
    }
}

extension TurnProgressTests {
    func testReceiptBeforeUserAndResetNeverRevivesProgress() throws {
        let store = store()
        let conversation = ConversationStore()
        conversation.turnProgress = store.turnProgress
        conversation.activate(profileID: scope.profileID)
        let member = SessionContextSubagent(id: "worker", parentThreadID: scope.sessionID, status: "running")
        apply(.init(turnID: "now", members: [member]), to: store)
        let old = ConversationTimelineItem.message(message(.assistant, turn: "old"))
        let layout = store.turnProgress.layout(for: scope)
        XCTAssertEqual(layout.insertingRows(in: [old], activeTurn: nil), [old, .progress("now")])
        XCTAssertEqual(layout.insertingRows(in: [], activeTurn: nil), [.progress("now")])
        apply(.init(turnID: "now", ended: true), to: store)
        XCTAssertEqual(store.turnProgress.layout(for: scope).insertingRows(in: [old], activeTurn: nil), [old])
        conversation.reset(sessionID: scope.sessionID)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "now"))
    }

    func testHistoryDoesNotResurrectClearedPlanAndDetachedReplayKeepsItsOriginalTurn() async throws {
        var projector = CodexAppServerEventProjector()
        let event = projector.project(CodexAppServerNotification(method: "turn/plan/updated", params: .object([
            "threadId": .string(scope.sessionID), "turnId": .string("history"),
            "plan": .array([.object(["step": .string("old"), "status": .string("pending")])])
        ])))
        guard case .messageCompleted(let message, _) = event else { return XCTFail("missing snapshot") }
        let metadata = AgentEventMetadata(seq: 9, sessionID: scope.sessionID, turnID: nil, itemID: "turn-plan",
                                          messageID: nil, clientMessageID: nil, revision: 9, createdAt: nil)
        let reducer = EventReducer()
        let output = await reducer.reduce(.messageCompleted(message, metadata), fallbackSessionID: scope.sessionID,
                                          outputIdleClearDelay: 0)
        XCTAssertTrue(output.messageMutations.isEmpty)
        XCTAssertTrue(output.activeTurnMutations.isEmpty)
        let replay = try XCTUnwrap(output.contextUpdates.first?.0.progressChanges.first)
        XCTAssertTrue(replay.detached)
        XCTAssertEqual(replay.turnID, "history")
        let store = store()
        apply(replay, to: store)
        XCTAssertEqual(store.turnProgress.layout(for: scope).turns, ["history"])
        apply(.init(turnID: "history", plan: .init(steps: []), revision: 10), to: store)
        store.clearLiveApprovals(parent: scope.sessionID)
        apply(replay, to: store)
        XCTAssertTrue(store.turnProgress.layout(for: scope).turns.isEmpty)
        var newer = replay
        newer.revision = 11
        newer.sequence = 11
        apply(newer, to: store)
        XCTAssertEqual(store.turnProgress.layout(for: scope).turns, ["history"])
        XCTAssertNil(store.turnProgress.layout(for: scope).latestLiveTurn)
        newer.plan = .init(steps: [])
        newer.revision = 12
        newer.sequence = 12
        apply(newer, to: store)
        XCTAssertTrue(store.turnProgress.layout(for: scope).turns.isEmpty)
    }

    func testHistoryAndLateLiveOwnerCannotStealPendingInput() throws {
        let store = store()
        let row = SessionContextSubagent(id: "worker", parentThreadID: scope.sessionID, status: "running")
        func sendQuestion() {
            var input = SessionContextSubagent(id: row.id, parentThreadID: scope.sessionID)
            input.liveInputCount = 1
            store.upsert(.init(sessionID: scope.sessionID, subagents: [input]), fallbackSessionID: nil)
        }
        apply(.init(turnID: "latest", members: [row], sequence: 10), to: store)
        apply(.init(turnID: "old", members: [row], sequence: 9), to: store)
        sendQuestion()
        XCTAssertEqual(store.turnProgress.layout(for: scope).latestLiveTurn, "latest")
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "latest")?.content.members.first?.status, .awaitingInput)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "old")?.content.members.first?.status, .running)
        store.clearLiveApprovals(parent: scope.sessionID)
        func page(_ turn: String, earlier: Bool) throws {
            var history = row
            history.isHistory = true
            history.historyPosition = MemberHistoryPosition(page: 0, turn: earlier ? 90 : 0, offset: 0)
            var context = SessionContextSnapshot(sessionID: scope.sessionID, subagents: [history])
            context.progressChanges = [.init(turnID: turn, members: [history], isHistory: true)]
            let prepared = try XCTUnwrap(store.prepareHistory(context, parent: scope.sessionID, earlier: earlier))
            store.upsert(prepared, fallbackSessionID: nil)
        }
        try page("after-reconnect", earlier: false)
        try page("earlier", earlier: true)
        var late = row
        late.status = "failed"
        apply(.init(turnID: "earlier", members: [late], sequence: 12), to: store)
        sendQuestion()
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "after-reconnect")?.content.members.first?.status, .awaitingInput)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "earlier")?.content.members.first?.status, .failed)
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.first?.status, "running")
        try page("refreshed", earlier: false)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "refreshed")?.content.members.first?.status, .awaitingInput)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "after-reconnect")?.content.members.first?.status, .running)
    }

    func testRuntimeAndInstallationChangesClearOldProgress() {
        let store = store()
        store.activate(profileID: scope.profileID, installationID: "original")
        let row = SessionContextSubagent(id: "child", parentThreadID: scope.sessionID, status: "running")
        func runtime(_ provider: String) {
            store.upsert(.init(sessionID: scope.sessionID, environment: .init(runtimeProvider: provider)), fallbackSessionID: nil)
        }
        runtime("codex")
        apply(.init(turnID: "t", members: [row]), to: store)
        runtime("agy")
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "t"))
        apply(.init(turnID: "t", members: [row]), to: store)
        store.activate(profileID: scope.profileID, installationID: "replacement")
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "t"))
    }

    func testLightAndDarkCardsForStructuredFixtures() throws {
        let suite = "progress-appearance-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let plan = TurnPlanSnapshot(steps: [
            .init(title: "确认任务范围", status: "completed"),
            .init(title: "核对会话恢复", status: "inProgress", memberID: "m0"),
            .init(title: "回顾变化并整理结果", status: "pending")
        ])
        let samples: [(String, TurnPlanSnapshot?, [String])] = [
            ("agy", .init(steps: [
                .init(title: "整理需求", status: "completed", priority: "medium"),
                .init(title: "并行核对结果", status: "inProgress", priority: "high"),
                .init(title: "复核待定项", status: "unknown", priority: "low", rawStatus: "deferred")
            ]), ["running", "dispatched"]),
            ("deepseek", .init(steps: [
                .init(title: "核对并行状态", status: "inProgress"),
                .init(title: "检查断线重连", status: "inProgress")
            ]), []),
            ("sync", plan, ["running", "completed"]),
            ("history", nil, ["running", "completed"]),
            ("plan", plan, []), ("parallel", nil, ["running", "running"]),
            ("approval", plan, ["running", "completed", "running", "waiting_for_approval"]),
            ("failure-batch", .init(steps: (1...9).map {
                .init(title: "检查任务 \($0)", status: $0 == 9 ? "failed" : "completed")
            }), Array(repeating: "failed", count: 1_000) + ["running", "running"]),
            ("failure", nil, ["failed", "cancelled"]), ("complete", nil, ["completed"]),
            ("claude", .init(steps: [.init(title: "文档核对", status: "completed", taskID: "1", ownerLabel: "文档"),
                                      .init(title: "回归测试", status: "inProgress", dependencies: ["1"])],
                             isCompleteList: false), ["completed", "paused"])
        ]
        for (label, steps, statuses) in samples {
            let store = store()
            var members = statuses.enumerated().map { i, status in
                SessionContextSubagent(
                    id: "m\(i)", parentThreadID: scope.sessionID,
                    nickname: i == 3 ? "文档" : "检查员", status: status,
                    statusMessage: status == "failed" ? "用例未通过" : nil,
                    assignment: i == 0 ? "核对会话恢复" : "检查记录"
                )
            }
            if label == "history" {
                members[0].priorExecutions = [
                    .init(id: .codex("earlier"), status: .failed, assignment: "检查记录", detail: "用例未通过")
                ]
            }
            if label == "claude" {
                members[0].nickname = "文档"
                members[0].assignment = "核对变更说明"
                members[1].nickname = "测试"
                members[1].assignment = "检查恢复流程"
                members[1].claude = ClaudeMemberExecution(background: true, workerRestart: false)
            }
            if label == "deepseek" {
                apply(.init(turnID: "demo", harnessReplacement: true, team: .init(steps: [
                    .init(title: "梳理目录", status: "completed", taskID: "a"),
                    .init(title: "验收报告", status: "pending", taskID: "b", dependencies: ["a"])
                ])), to: store)
            }
            if label == "approval" {
                members[3].pendingApproval = .init(id: "review", title: "核对", kind: "command", count: 1)
            }
            if label == "failure-batch" {
                members[1_000].nickname = "校对员"
                members[1_000].assignment = "核对译文"
                members[1_000].liveInputCount = 1
                members[1_001].nickname = "测试员"
                members[1_001].assignment = "运行测试"
                members[1_001].pendingApproval = .init(id: "verify", title: "运行测试", kind: "command", count: 1)
            }
            let timestamp = label == "sync" ? Date(timeIntervalSince1970: 1_765_000_000) : nil
            apply(.init(turnID: "demo", plan: steps, members: members, timestamp: timestamp), to: store)
            if label == "sync" { store.clearLiveApprovals(parent: scope.sessionID) }
            let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "demo"))
            let width: CGFloat = label == "failure-batch" ? 320 : 390
            for appearance in [ColorScheme.light, .dark] {
                let card = ConversationTurnProgressCard(slot: slot, canNavigate: true)
                    .padding(16)
                    .frame(width: width)
                    .background(theme.tokens(for: appearance).conversationCanvasBackground)
                    .environmentObject(theme)
                    .environment(\.colorScheme, appearance)
                    .environment(\.dynamicTypeSize, ["approval", "failure-batch"].contains(label) ? .accessibility1 : .large)
                let renderer = ImageRenderer(content: card)
                renderer.scale = 2
                let image = try XCTUnwrap(renderer.uiImage)
                XCTAssertEqual(image.size.width, width, accuracy: 1)
                XCTAssertGreaterThan(image.size.height, 85)
                if label == "failure-batch" {
                    XCTAssertLessThan(image.size.height, 650, "A collapsed card must not render the entire failure list")
                }
                let capture = XCTAttachment(image: image)
                capture.name = "progress-\(label)-\(appearance == .dark ? "dark" : "light")"
                capture.lifetime = .keepAlways
                add(capture)
            }
        }
    }
}

extension TurnProgressTests {
    func testChildSnapshotAndSimultaneousRequestsAreScopedToLatestTurn() throws {
        let store = store()
        let member = SessionContextSubagent(id: "child", parentThreadID: scope.sessionID, status: "running")
        apply(.init(turnID: "t", members: [member]), to: store)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
        var request = SessionContextSubagent(id: member.id, parentThreadID: scope.sessionID)
        request.liveInputCount = 2
        request.pendingApproval = .init(id: "one", title: "Review", kind: "command", count: 1)
        store.upsert(.init(sessionID: scope.sessionID, subagents: [request]), fallbackSessionID: nil)
        XCTAssertEqual(slot.content.counts[.awaitingInput], 2)
        XCTAssertEqual(slot.content.counts[.awaitingApproval], 1)
        XCTAssertEqual(slot.content.attention.count, 1)
        XCTAssertNil(slot.content.members.first?.relation.pendingApproval)
        store.setSubagentPendingApproval(parentSessionID: scope.sessionID, childSessionID: member.id,
                                          approval: nil, resolvedApprovalID: "one")
        XCTAssertEqual(slot.content.counts[.awaitingInput], 2)
        XCTAssertNil(slot.content.counts[.awaitingApproval])
        var finished = member
        finished.status = "completed"
        finished.nickname = "Reviewer"
        store.upsert(.init(sessionID: member.id, parentThreadID: scope.sessionID, isSubagent: true,
                           subagents: [finished]), fallbackSessionID: nil)
        XCTAssertEqual(slot.content.members.first?.status, .awaitingInput)
        request.pendingApproval = nil
        request.liveInputCount = 0
        store.upsert(.init(sessionID: scope.sessionID, subagents: [request]), fallbackSessionID: nil)
        XCTAssertEqual(slot.content.members.first?.status, .completed)
        XCTAssertEqual(slot.content.members.first?.relation.nickname, "Reviewer")
        XCTAssertTrue(store.turnProgress.layout(for: .init(profileID: "one", sessionID: "child")).turns.isEmpty)
    }

    func testNativeSwarmDispatchAndCodexActivitiesKeepSeparateTurnCounts() async throws {
        let store = store()
        var projector = CodexAppServerEventProjector()
        let reducer = EventReducer()
        func receive(_ turn: String, _ item: CodexSubagentItemProjection.Object) async throws {
            let event = try XCTUnwrap(projector.project(.init(method: "item/completed", params: .object([
                "threadId": .string(scope.sessionID), "turnId": .string(turn), "item": .object(item)
            ]))))
            let result = await reducer.reduce(event, fallbackSessionID: scope.sessionID, outputIdleClearDelay: 0)
            for (context, fallback) in result.contextUpdates { store.upsert(context, fallbackSessionID: fallback) }
        }
        try await receive("first", [
            "type": .string("collabAgentToolCall"), "tool": .string("spawnAgent"),
            "id": .string("roster"), "status": .string("completed"),
            "receiverThreadIds": .array([.string("worker"), .string("other"), .string("worker")]),
            "agentsStates": .object([
                "worker": .object(["memberStatus": .string("parked"), "statusSource": .string("roster"),
                                   "pendingApprovalCount": .int(2), "dispatchItemId": .string("call")]),
                "other": .object(["status": .string("running")])
            ])
        ])
        let first = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "first"))
        XCTAssertEqual(first.content.counts[.awaitingApproval], 2)
        XCTAssertEqual(first.content.members.count, 2)
        try await receive("second", [
            "type": .string("subAgentActivity"), "id": .string("activity"), "kind": .string("started"),
            "agentThreadId": .string("worker"), "message": .string("checking")
        ])
        XCTAssertNil(first.content.counts[.awaitingApproval])
        XCTAssertEqual(first.content.counts[.parked], 1)
        let second = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "second"))
        XCTAssertEqual(second.content.members.first?.status, .running)
    }

    func testHistoryRevisionCannotBlockFirstLivePlan() throws {
        let store = store()
        let plan = TurnPlanSnapshot(steps: [.init(title: "old", status: "pending")])
        apply(.init(turnID: "t", plan: plan, revision: 88, sequence: 90, isHistory: true), to: store)
        apply(.init(turnID: "t", plan: .init(steps: []), revision: 1, sequence: 1), to: store)
        XCTAssertTrue(store.turnProgress.layout(for: scope).turns.isEmpty)
    }
}

extension TurnProgressTests {
    func testSingleMemberWorkloadDoesNotRebuildRowsOrPublishDuplicateChanges() throws {
        var rows = ["members,steps,iteration,duplicate_ns,change_ns"]
        for count in [1, 3, 33, 100, 1_000] {
            let store = store()
            var members = (0..<count).map {
                SessionContextSubagent(id: "worker-\($0)", parentThreadID: scope.sessionID, status: "running")
            }
            let steps = (0..<(count < 10 ? 9 : 100)).map {
                TurnPlanSnapshot.Step(title: "Step \($0)", status: "pending")
            }
            apply(.init(turnID: "t", plan: .init(steps: steps), members: members), to: store)
            let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
            let original = store.turnProgress.layout(for: scope)
            var publications = 0
            let observation = slot.objectWillChange.sink { publications += 1 }
            defer { observation.cancel() }
            for iteration in 0..<1_000 {
                let index = iteration % count
                let before = DispatchTime.now().uptimeNanoseconds
                apply(.init(turnID: "t", members: [members[index]]), to: store)
                let middle = DispatchTime.now().uptimeNanoseconds
                members[index].statusMessage = "Operation \(iteration)"
                apply(.init(turnID: "t", members: [members[index]]), to: store)
                let end = DispatchTime.now().uptimeNanoseconds
                rows.append("\(count),\(steps.count),\(iteration),\(middle - before),\(end - middle)")
            }
            XCTAssertEqual(publications, 1_000)
            XCTAssertEqual(store.turnProgress.layout(for: scope), original)
            XCTAssertEqual(slot.content.members.count, count)
            XCTAssertEqual(slot.content.plan?.steps.count, steps.count)
        }
        let samples = XCTAttachment(string: rows.joined(separator: "\n"))
        samples.name = "turn-progress-samples"
        samples.lifetime = .keepAlways
        add(samples)
    }
}

extension TurnProgressTests {
    private func claudeProgress(status: String, run: String) -> CodexAppServerJSONValue {
        .object([
            "members": .array([.object([
                "id": .string("subagent-a"), "status": .string(status), "nickname": .string("review"),
                "taskId": .string("task"), "runId": .string(run), "background": .bool(true)
            ])]),
            "checklist": .object([
                "isCompleteList": .bool(false),
                "plan": .array([.object([
                    "taskId": .string("7"), "step": .string("verify"), "status": .string("inProgress"),
                    "dependencies": .array([.string("6")]), "owner": .string("review")
                ])])
            ])
        ])
    }

    func testClaudeWorkerProgressNeverReopensItsParentDuringDeferredReplay() async throws {
        let store = store()
        var projector = CodexAppServerEventProjector()
        let reducer = EventReducer()
        func notification(_ status: String, _ run: String) -> CodexAppServerNotification {
            .init(method: "thread/claudeProgress/updated", params: .object([
                "threadId": .string(scope.sessionID), "sourceTurnId": .string("origin"),
                "progress": claudeProgress(status: status, run: run)
            ]))
        }
        for active in [nil, "origin", "other"] as [String?] {
            var parent = makeSession(id: scope.sessionID, projectID: "sample", title: "main",
                                     status: active == nil ? "completed" : "running",
                                     source: "claude", runtimeProvider: "claude")
            parent.activeTurnID = active
            let event = try XCTUnwrap(projector.project(notification("completed", "01")))
            let replay = CodexAppServerBufferedEventReplay.stateOnly(
                [event], currentSession: parent, pendingInteractionIDs: []
            )
            XCTAssertEqual(replay.count, 2)
            guard case .sessionContext(let change, let metadata) = replay.last else { return XCTFail("missing final state") }
            XCTAssertNil(metadata.turnID)
            XCTAssertEqual(change.progressChanges.first?.turnID, "origin")
            XCTAssertEqual(change.progressChanges.first?.detached, true)
            let result = await reducer.reduce(event, fallbackSessionID: scope.sessionID, outputIdleClearDelay: 0)
            XCTAssertTrue(result.messageMutations.isEmpty)
            XCTAssertTrue(result.activeTurnMutations.isEmpty)
            for (context, fallback) in result.contextUpdates { store.upsert(context, fallbackSessionID: fallback) }
            let other = makeSession(id: "unrelated", projectID: "sample", title: "other",
                                    status: "running", source: "claude", runtimeProvider: "claude")
            let foreign = CodexAppServerBufferedEventReplay.stateOnly([event], currentSession: other, pendingInteractionIDs: [])
            XCTAssertEqual(foreign.count, 1)
        }
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "origin"))
        XCTAssertEqual(slot.content.members.first?.status, .completed)
        XCTAssertNil(store.turnProgress.layout(for: scope).latestLiveTurn)
        XCTAssertEqual(slot.content.plan?.isCompleteList, false)
        XCTAssertEqual(slot.content.plan?.steps.first?.dependencies, ["6"])
        XCTAssertEqual(slot.content.taskTitles["7"], "verify")
        XCTAssertEqual(slot.content.plan?.steps.first?.ownerLabel, "review")
        XCTAssertNil(slot.content.plan?.steps.first?.memberID, "An owner name is not a session id")
        for (status, run) in [("running", "02"), ("paused", "02"), ("failed", "01")] {
            let event = try XCTUnwrap(projector.project(notification(status, run)))
            guard case .sessionContext(let change, _) = event else { return XCTFail("missing progress") }
            store.upsert(change, fallbackSessionID: nil)
        }
        XCTAssertEqual(slot.content.members.first?.status, .paused)
        XCTAssertEqual(slot.content.members.first?.relation.claude?.background, true)
        XCTAssertEqual(slot.content.members.first?.relation.priorExecutions.map(\.status), [.completed])
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.first?.claude?.runID, "02")
        XCTAssertNil(store.context(for: "codex_" + scope.sessionID))
        store.clearLiveApprovals(parent: scope.sessionID)
        let update = try XCTUnwrap(claudeProgress(status: "completed", run: "02").objectValue)
        let rows = ClaudeProgressProjection.members(update, parent: scope.sessionID, history: true)
        apply(.init(turnID: "origin", plan: .init(steps: []), members: rows, isHistory: true), to: store)
        XCTAssertNil(slot.content.plan)
        XCTAssertEqual(slot.content.members.first?.status, .completed)
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.first?.status, "completed")
    }

    private func agyItem(_ count: Int) -> [String: CodexAppServerJSONValue] {
        let rows: [CodexAppServerJSONValue] = (0..<count).map { i in
            .object(["step": .string("Step \(i)"), "status": .string(i == 1 ? "unknown" : "inProgress"),
                     "priority": .string("high"), "rawStatus": .string("waiting"), "memberThreadId": .string("fake")])
        }
        return ["type": .string("plan"), "id": .string("t:plan"), "text": .string("- [ ] old"),
                "agyPlan": .array(rows)]
    }

    func testAgyReplacesPlanLiveAndAfterReconnectWithoutRevivingClearedSteps() async throws {
        let store = store()
        store.upsert(.init(sessionID: scope.sessionID, environment: .init(runtimeProvider: "agy")), fallbackSessionID: nil)
        var projector = CodexAppServerEventProjector()
        let reducer = EventReducer()
        func send(_ n: Int) async throws {
            let notification = CodexAppServerNotification(method: "item/completed", params: .object([
                "threadId": .string(scope.sessionID), "turnId": .string("t"), "item": .object(agyItem(n))
            ]))
            let event = try XCTUnwrap(projector.project(notification, runtimeProvider: "agy"))
            let output = await reducer.reduce(event, fallbackSessionID: scope.sessionID, outputIdleClearDelay: 0)
            XCTAssertTrue(output.messageMutations.isEmpty)
            for (delta, fallback) in output.contextUpdates { store.upsert(delta, fallbackSessionID: fallback) }
        }
        try await send(100)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
        let rows = try XCTUnwrap(slot.content.plan?.steps)
        XCTAssertEqual(rows.count, 100)
        XCTAssertEqual(rows[0].priority, "high")
        XCTAssertNil(rows[0].memberID)
        XCTAssertNil(rows[0].rawStatus)
        XCTAssertEqual(rows[1].rawStatus, "waiting")
        try await send(0)
        let old = try XCTUnwrap(TurnPlanSnapshot.agyItem(agyItem(9)))
        apply(.init(turnID: "t", plan: old, isHistory: true), to: store)
        XCTAssertTrue(slot.content.isEmpty)
        store.resetMemberHistory(parent: scope.sessionID, retiringConnection: true)
        apply(.init(turnID: "t", plan: old, isHistory: true), to: store)
        XCTAssertEqual(slot.content.plan?.steps.count, 9)
        apply(.init(turnID: "t", plan: .init(steps: []), isHistory: true), to: store)
        apply(.init(turnID: "t", plan: old, isHistory: true, isSupplementalPlan: true), to: store)
        XCTAssertTrue(slot.content.isEmpty)
        try await send(1)
        apply(.init(turnID: "t", plan: old, isHistory: true), to: store)
        XCTAssertEqual(slot.content.plan?.steps.count, 1)
        apply(.init(turnID: "other", plan: old, isHistory: true, isSupplementalPlan: true), to: store)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "other")?.content.plan, old)
    }

    func testAgySummaryUsesOneStructuredPlanAndKeepsOldBridgeMarkdown() async throws {
        for provider in ["agy", "codex"] {
            let runtime = CodexAppServerSessionRuntime(endpoint: "http://localhost", token: "test", runtimeProvider: provider)
            for shape in ["full", "summary", "legacy", "malformed"] {
                var item = agyItem(9)
                if shape == "legacy" { item["agyPlan"] = nil }
                if shape == "malformed" { item["agyPlan"] = .array([.null]) }
                let thread: [String: CodexAppServerJSONValue] = [
                    "id": .string(scope.sessionID), "turns": .array([.object([
                        "id": .string("t"), "items": .array([.object(item)]), "itemsView": .string(shape)
                    ])])
                ]
                let context = await runtime.sessionContext(
                    from: thread, sessionID: scope.sessionID, cwd: "/project", status: "history",
                    statusValue: nil, project: nil, goal: nil, createdAt: nil, parentThreadID: nil, isSubagent: false
                )
                let messages = await runtime.historyMessages(from: thread, sessionID: scope.sessionID, snapshotReadAt: Date())
                let structured = provider == "agy" && ["full", "summary"].contains(shape)
                XCTAssertEqual(messages.count, structured ? 0 : 1)
                XCTAssertEqual(context.progressChanges.first?.plan?.steps.count, structured ? 9 : nil)
                XCTAssertTrue(context.subagents.isEmpty)
            }
        }
    }

    func testClaudeSummaryPageRestoresChecklistWithoutToolItemsAndRespectsProvider() async throws {
        for provider in ["claude", "codex"] {
            let runtime = CodexAppServerSessionRuntime(endpoint: "http://localhost", token: "test", runtimeProvider: provider)
            let context = await runtime.sessionContext(
                from: ["id": .string(scope.sessionID), "turns": .array([.object([
                    "id": .string("t"), "items": .array([]), "itemsView": .string("summary"),
                    "claudeProgress": claudeProgress(status: "dispatched", run: "01")
                ])])],
                sessionID: scope.sessionID, cwd: "/project", status: "history", statusValue: nil, project: nil,
                goal: nil, createdAt: nil, parentThreadID: nil, isSubagent: false
            )
            if provider == "codex" {
                XCTAssertTrue(context.progressChanges.isEmpty)
                XCTAssertTrue(context.subagents.isEmpty)
                continue
            }
            let store = store()
            store.upsert(context, fallbackSessionID: nil)
            let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
            XCTAssertEqual(slot.content.members.first?.status, .dispatched)
            XCTAssertEqual(slot.content.plan?.steps.first?.taskID, "7")
            XCTAssertEqual(slot.content.members.first?.relation.canAcceptDirectInput, false)
        }
    }
}

// Synthetic native journal shapes based on the Harness protocol source.
extension TurnProgressTests {
    private typealias Fact = HarnessProgressFact
    private func harnessRows(running: Bool = false) throws -> [AgentSession] {
        let values: HarnessJSONValue = .object(["items": .array([
            .object(["sessionId": .string(scope.sessionID), "cwd": .string("/workspace")]),
            .object(["sessionId": .string("member"), "parentSessionId": .string(scope.sessionID),
                     "running": .bool(running), "cwd": .string("/workspace")]),
            .object(["sessionId": .string("other"), "parentSessionId": .string("foreign"),
                     "running": .bool(true), "cwd": .string("/workspace")])
        ])])
        return try HarnessSessionDirectoryDecoding.sessionsPage(from: values, runtimeProvider: "deepseek", workspace: nil).sessions
    }

    private func send(_ facts: [Fact], to store: SessionContextStore) {
        var state = SessionContextSnapshot(sessionID: scope.sessionID)
        state.harnessFacts = facts
        store.upsert(state, fallbackSessionID: nil)
    }

    private func task(_ id: String, _ rev: Int, _ state: String = "pending", blocked: [String] = []) -> Fact.Task {
        Fact.Task(id: id, revision: rev, title: "Task \(id)", status: state,
                  owner: "member", dependencies: blocked)
    }

    func testDeepSeekDirectoryIntersectionRevocationAndReusedWorker() throws {
        let store = store()
        let first = Fact.Child(id: "member", created: 100, label: "Reviewer", local: true)
        let other = Fact.Child(id: "other", created: 101, label: "Hidden", local: true)
        send([
            .init(seq: 1, turn: "t", payload: .catalog(first)),
            .init(seq: 2, turn: "t", payload: .catalog(other)),
            .init(seq: 3, turn: "t", payload: .checklist(.init(steps: [.init(title: "A", status: "pending")]))),
            .init(seq: 4, turn: "t", payload: .teamChange(task("one", 1)))
        ], to: store)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
        XCTAssertTrue(slot.content.members.isEmpty)
        XCTAssertNil(slot.content.team?.steps.first?.ownerLabel)
        store.replaceHarnessDirectory(try harnessRows(), workspace: "w")
        XCTAssertEqual(slot.content.members.map(\.id), ["member"])
        XCTAssertEqual(slot.content.members.first?.status, .unknown)
        XCTAssertEqual(slot.content.team?.steps.first?.ownerLabel, "Reviewer")
        let settlement = Fact(seq: 5, turn: "t", payload: .settlement("member", "completed"))
        send([settlement], to: store)
        XCTAssertEqual(slot.content.members.first?.status, .completed)
        store.replaceHarnessDirectory(try harnessRows(running: true), workspace: "w")
        send([settlement], to: store)
        XCTAssertEqual(slot.content.members.first?.status, .running)
        store.replaceHarnessDirectory(try harnessRows(), workspace: "w")
        XCTAssertEqual(slot.content.members.first?.status, .unknown)
        store.clearHarnessAccess(revoking: ["member"])
        XCTAssertTrue(slot.content.members.isEmpty)
        XCTAssertNil(slot.content.team?.steps.first?.ownerLabel)
        XCTAssertEqual(slot.content.plan?.steps.count, 1)
        XCTAssertTrue(store.context(for: scope.sessionID)?.subagents.isEmpty == true)
        store.replaceHarnessDirectory(try harnessRows(), workspace: "w")
        XCTAssertTrue(slot.content.members.isEmpty)
    }

    func testDeepSeekTeamGraphDeletionRevisionGapAndSnapshotRecoveryAcrossTurns() throws {
        let store = store()
        func receive(_ seq: Int, _ task: Fact.Task, _ turn: String = "t") {
            send([.init(seq: seq, turn: turn, payload: .teamChange(task))], to: store)
        }
        receive(1, task("A", 1))
        receive(3, task("B", 1, "in_progress", blocked: ["A"]))
        let before = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
        XCTAssertEqual(before.content.team?.steps.last?.dependencies, ["A"])
        receive(5, task("B", 2), "next")
        XCTAssertTrue(before.content.isEmpty)
        let after = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "next"))
        receive(6, task("A", 2, "deleted"), "next")
        receive(1, task("A", 1))
        XCTAssertEqual(after.content.team?.steps.map(\.taskID), ["B"])
        receive(8, task("B", 4, "completed"), "next")
        XCTAssertFalse(try XCTUnwrap(after.content.team?.isCompleteList))
        XCTAssertEqual(after.content.team?.steps.first?.status, "pending")
        send([.init(seq: 9, turn: "next", payload: .teamSnapshot([task("B", 4, "completed")], frozen: false))], to: store)
        XCTAssertEqual(after.content.team?.steps.first?.status, "completed")
        receive(10, task("C", 1, blocked: ["B"]), "next")
        receive(11, task("B", 5, blocked: ["C"]), "next")
        XCTAssertNotNil(after.content.team?.explanation)
        XCTAssertEqual(after.content.team?.steps.first?.dependencies, [])
        send([.init(seq: 12, turn: "next", payload: .teamSnapshot([], frozen: false))], to: store)
        XCTAssertTrue(after.content.isEmpty)
        XCTAssertNil(store.context(for: scope.sessionID)?.harnessTeam)
    }

    func testDeepSeekTeamGapWaitsForEveryObservedRevisionAndLeavesOrdinaryTurnsAlone() throws {
        let store = store()
        let first = task("A", 1)
        let latest = task("A", 3, "completed")
        let other = task("B", 1, "in_progress")
        func snapshot(_ seq: Int, _ tasks: [Fact.Task], failed: Bool = false) {
            send([.init(seq: seq, turn: "ordinary", payload: .teamSnapshot(tasks, frozen: failed))], to: store)
        }
        send([.init(seq: 1, turn: "first", payload: .teamChange(first))], to: store)
        let original = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "first"))
        snapshot(2, [first])
        XCTAssertEqual(original.content.team?.steps.map(\.taskID), ["A"])
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "ordinary"))
        send([
            .init(seq: 3, turn: "next", payload: .teamChange(latest)),
            .init(seq: 5, turn: "next", payload: .teamChange(other))
        ], to: store)
        snapshot(4, [latest])
        snapshot(5, [first, other])
        snapshot(5, [latest, latest])
        snapshot(5, [latest, other], failed: true)
        XCTAssertFalse(try XCTUnwrap(original.content.team?.isCompleteList))
        XCTAssertEqual(original.content.team?.steps.map(\.status), ["pending"])
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "next"))
        snapshot(5, [latest, other])
        let next = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "next"))
        XCTAssertTrue(original.content.isEmpty)
        XCTAssertEqual(next.content.team?.steps.map(\.status), ["completed", "inProgress"])
        XCTAssertTrue(try XCTUnwrap(next.content.team?.isCompleteList))
        snapshot(6, [latest, other])
        XCTAssertEqual(next.content.team?.steps.count, 2)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "ordinary"))
        snapshot(7, [latest, task("B", 2, "completed")])
        XCTAssertTrue(next.content.isEmpty)
        XCTAssertEqual(store.context(for: scope.sessionID)?.harnessTeam?.steps.last?.status, "completed")
    }

    func testDeepSeekExplicitDeletionSurvivesEmptyProjectionAndDelayedTaskReuse() {
        let store = store()
        send([
            .init(seq: 1, turn: "first", payload: .teamChange(task("A", 1))),
            .init(seq: 2, turn: "first", payload: .teamChange(task("A", 2, "deleted"))),
            .init(seq: 3, turn: nil, payload: .teamSnapshot([], frozen: false)),
            .init(seq: 4, turn: "next", payload: .teamChange(task("A", 1))),
            .init(seq: 5, turn: nil, payload: .teamSnapshot([task("A", 1)], frozen: false))
        ], to: store)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "next")?.content.team)
        XCTAssertEqual(store.context(for: scope.sessionID)?.harnessTeam?.steps.count, 0)
        XCTAssertEqual(store.context(for: scope.sessionID)?.harnessTeam?.isCompleteList, false)
    }

    func testDeepSeekGapDoesNotAnchorOtherUnseenChangesToTheLastKnownTurn() throws {
        let store = store()
        let changed = task("A", 3, "completed")
        send([
            .init(seq: 1, turn: "first", payload: .teamChange(task("A", 1))),
            .init(seq: 2, turn: "first", payload: .teamChange(task("B", 1))),
            .init(seq: 4, turn: "gap", payload: .teamChange(changed)),
            .init(seq: 8, turn: nil, payload: .teamSnapshot([changed, task("B", 2, "completed")], frozen: false))
        ], to: store)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "gap")?.content.team)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "first")?.content.team)
        XCTAssertEqual(store.context(for: scope.sessionID)?.harnessTeam?.steps.map(\.status), ["completed", "completed"])
    }

    func testDeepSeekSurvivingTaskDoesNotMoveTheTeamBeforeLaterDeletions() throws {
        let store = store()
        let survivor = task("Tests", 3, "completed")
        send([.init(seq: 40, turn: nil, payload: .teamSnapshot([survivor], frozen: false))], to: store)
        send([.init(seq: 32, turn: nil, payload: .teamChange(task("Review", 4, "deleted")))], to: store)
        send([.init(seq: 31, turn: "cleanup", payload: .teamChange(task("Summary", 4, "deleted")))], to: store)
        send([.init(seq: 18, turn: "completion", payload: .teamChange(survivor))], to: store)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "completion")?.content.team)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "cleanup")?.content.team)
        XCTAssertEqual(store.context(for: scope.sessionID)?.harnessTeam?.steps.map(\.taskID), ["Tests"])
    }

    func testDeepSeekOnlyConfirmedLocationCanPlaceTheCurrentTeamSnapshot() throws {
        let store = store()
        let latest = task("A", 2, "completed")
        send([.init(seq: 5, turn: nil, payload: .teamSnapshot([latest], frozen: false))], to: store)
        send([.init(seq: 1, turn: "old", payload: .teamChange(task("A", 1)))], to: store)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "old"))
        send([.init(seq: 3, turn: "current", payload: .teamChange(latest))], to: store)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "current"))
        send([.init(seq: 5, turn: "wrong", payload: .teamLocation(task("A", 1))),
              .init(seq: 5, turn: "wrong", payload: .teamLocation(task("A", 3, "deleted"))),
              .init(seq: 4, turn: "wrong", payload: .teamLocation(latest))], to: store)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "wrong"))
        send([.init(seq: 5, turn: "current", payload: .teamLocation(latest))], to: store)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "current")?.content.team?.steps.first?.status, "completed")
        send([.init(seq: 6, turn: "next", payload: .teamSnapshot([], frozen: true))], to: store)
        let stale = try XCTUnwrap(store.context(for: scope.sessionID)?.harnessTeam)
        XCTAssertFalse(stale.isCompleteList)
        XCTAssertEqual(stale.steps.map(\.taskID), ["A"])
        send([.init(seq: 6, turn: "wrong", payload: .teamLocation(latest))], to: store)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "wrong"))
        send([.init(seq: 7, turn: nil, payload: .teamSnapshot([latest, task("B", 1)], frozen: false)),
              .init(seq: 7, turn: "restored", payload: .teamLocation(task("C", 2, "deleted"))),
              .init(seq: 5, turn: "current", payload: .teamLocation(latest))], to: store)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "current")?.content.team)
        let restored = store.turnProgress.slot(for: scope, turn: "restored")?.content.team
        XCTAssertEqual(restored?.steps.map(\.taskID), ["A", "B"])
        send([.init(seq: 8, turn: "live", payload: .teamChange(task("A", 3))),
              .init(seq: 7, turn: "wrong", payload: .teamLocation(latest))], to: store)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "wrong"))
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "live")?.content.team?.steps.count, 2)
    }

    func testDeepSeekLateTeamPlacementAcrossReconnectRequiresUnbrokenUnchangedSuffix() throws {
        let survivor = task("Tests", 3, "completed")
        let earlier = Fact(seq: 10, turn: nil, payload: .teamSnapshot([survivor], frozen: false))
        let deleted = task("Review", 4, "deleted")
        let placement = Fact(seq: 10, turn: "cleanup", payload: .teamLocation(deleted))
        let next = Fact(seq: 12, turn: nil, payload: .teamSnapshot([survivor], frozen: false))
        let ordinary = HarnessDurableEvent(type: "turn/end", seq: 12, time: nil, data: .object(["turn": .number(9)]))
        let start = HarnessDurableEvent(type: "turn/start", seq: 11, time: nil, data: .object(["turn": .number(9)]))
        let unknown = HarnessDurableEvent(type: "team/task", seq: 11, time: nil, data: .object([:]))
        for events in [[start, ordinary], [ordinary], [unknown, ordinary]] {
            let store = store()
            var history = try XCTUnwrap(HarnessTeamHistory(baseline: [next]))
            XCTAssertNil(history.prepend(events, parent: scope.sessionID))
            var reconnect = next
            reconnect.teamUnchangedAfter = history.unchangedAfter
            send([earlier, reconnect, placement], to: store)
            let team = store.turnProgress.slot(for: scope, turn: "cleanup")?.content.team
            if events.first?.type == "turn/start" {
                XCTAssertEqual(team?.steps.map(\.taskID), ["Tests"])
                send([.init(seq: 13, turn: "new", payload: .teamChange(task("Review", 1)))], to: store)
                let board = try XCTUnwrap(store.context(for: scope.sessionID)?.harnessTeam)
                XCTAssertEqual(board.steps.map(\.taskID), ["Tests"])
                XCTAssertFalse(board.isCompleteList)
            } else {
                XCTAssertNil(team)
            }
        }
    }

    func testDeepSeekGapRecoveryCoalescesAndBoundsTrailingRequests() async throws {
        for mode in 0..<3 {
            let store = store()
            send([.init(seq: 3, turn: "t", payload: .teamChange(task("A", 3)))], to: store)
            var calls = 0
            let expected = mode == 2 ? 1 : 2
            let finished = expectation(description: "bounded team refresh")
            func recover() {
                store.recoverHarnessTeam(for: scope.sessionID) {
                    calls += 1
                    if mode == 1 && calls == 1 {
                        self.send([.init(seq: 4, turn: "t", payload: .teamChange(self.task("B", 1)))], to: store)
                    }
                    if calls == expected { finished.fulfill() }
                    if mode == 2 { return .failed }
                    return mode == 0 ? .joined : .loaded
                }
            }
            for _ in 0..<30 { recover() }
            await fulfillment(of: [finished], timeout: 2)
            recover()
            await Task.yield()
            XCTAssertEqual(calls, expected)
        }
    }

    func testDeepSeekSnapshotAndOlderPageCanRecoverOnlyTheOriginalMember() throws {
        let store = store()
        store.replaceHarnessDirectory(try harnessRows(), workspace: "w")
        let first = Fact.Child(id: "member", created: 100, label: "Current", local: true)
        send([.init(seq: 12, turn: nil, payload: .catalogSnapshot([first]))], to: store)
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.count, 1)
        let older = Fact.Child(id: "member", created: 99, label: "Old", local: true)
        send([.init(seq: 3, turn: "bad", payload: .catalog(older))], to: store)
        XCTAssertNil(store.turnProgress.slot(for: scope, turn: "bad"))
        send([.init(seq: 5, turn: "t", payload: .catalog(first))], to: store)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "t")?.content.members.count, 1)
        send([.init(seq: 14, turn: nil, payload: .catalogSnapshot([])),
              .init(seq: 5, turn: "t", payload: .catalog(first))], to: store)
        XCTAssertTrue(store.turnProgress.layout(for: scope).turns.isEmpty)
    }

    func testDeepSeekProtocolVersionsSenderAndOwnerAreNotAuthorization() throws {
        func decode(_ type: String, _ data: [String: HarnessJSONValue]) -> Fact? {
            Fact.event(.init(type: type, seq: 10, time: nil, data: .object(data)), parent: scope.sessionID, turn: "t")
        }
        for version in [0, 1, 2, 3, 99] {
            let raw: [String: HarnessJSONValue] = [
                "childId": .string("member"), "version": .number(Double(version)),
                "childCreatedAt": .number(10), "mode": .string(version == 2 ? "external" : "continuable"),
                "label": .string("Inspect"), "name": .string("Editor")
            ]
            guard case .catalog(let member) = decode("subagent/catalog", raw)?.payload else {
                return XCTFail("catalog entry missing")
            }
            XCTAssertEqual(member.local, [0, 1, 3].contains(version))
        }
        XCTAssertNil(decode("team/task", ["teamId": .string("foreign"), "version": .number(2)]))
        let data: [String: HarnessJSONValue] = [
            "source": .object(["kind": .string("subagent-settled"), "senderSessionId": .string("other")]),
            "content": .array([.object(["text": .string("private"), "type": .string("text")])])
        ]
        let raw = HarnessDurableEvent(type: "user/message", seq: 10, time: nil, data: .object(data))
        XCTAssertTrue(HarnessHistoryProjection.messages(from: [raw], sessionID: scope.sessionID).isEmpty)
        guard case .sessionContext(let context, _) = HarnessPresentationProjector.project(
            durableEvent: raw, sessionID: scope.sessionID
        ).first else { return XCTFail("missing fact") }
        XCTAssertEqual(context.harnessFacts.first?.payload, .settlement("other", "unknown"))
        let store = store()
        store.upsert(context, fallbackSessionID: nil)
        XCTAssertNil(store.context(for: scope.sessionID))
    }
}

extension TurnProgressTests {
    func testLargeDirectoryKeepsLastRequestAndActiveRowsAheadOfCompletedBatches() {
        let states = Array(repeating: SubagentProductStatus.completed, count: 96)
            + [.running, .failed, .awaitingInput, .awaitingApproval]
        let rows = Array(states.indices)
        let first = MemberWindow.visible(rows, limit: 32) { states[$0] }
        XCTAssertEqual(Array(first.prefix(4)), [98, 99, 97, 96])
        XCTAssertEqual(first.count, 35)
        XCTAssertEqual(MemberWindow.visible(rows, limit: 64) { states[$0] }.count, 67)
        XCTAssertEqual(Set(MemberWindow.visible(rows, limit: 128) { states[$0] }), Set(rows))
        XCTAssertEqual(MemberWindow.visible(Array(0..<1_000), limit: 32) { _ in .running }.count, 32)
    }

    func testManyFailuresKeepRequestsVisibleAndRevealEveryRowInStableBatches() {
        let states = Array(repeating: SubagentProductStatus.failed, count: 1_000)
            + Array(repeating: .running, count: 40) + [.completed, .awaitingInput, .awaitingApproval]
        let rows = Array(states.indices)
        var previous: [Int] = []
        for limit in stride(from: 32, through: 1_056, by: 32) {
            let visible = MemberWindow.visible(rows, limit: limit) { states[$0] }
            XCTAssertEqual(Array(visible.prefix(5)), [1041, 1042, 0, 1, 2])
            XCTAssertEqual(Array(visible.prefix(previous.count)), previous)
            XCTAssertLessThanOrEqual(visible.count, limit + 5)
            XCTAssertTrue(visible.contains(1_000))
            XCTAssertTrue(visible.contains(3))
            previous = visible
        }
        XCTAssertEqual(previous.count, rows.count)
        XCTAssertEqual(Set(previous), Set(rows))
    }

    func testCollapsedFailuresUseBoundedPreviewAndAllActionableRequests() {
        var content = TurnProgressContent()
        content.members = (0..<1_002).map { i in
            let relation = SessionContextSubagent(id: "m\(i)", parentThreadID: scope.sessionID,
                                                  status: i < 1_000 ? "failed" : "running")
            let status: SubagentProductStatus = i < 1_000 ? .failed : (i == 1_000 ? .awaitingInput : .awaitingApproval)
            return .init(relation: relation, status: status, approvals: i == 1_001 ? 2 : 0,
                         updatedAt: nil, inputCount: i == 1_000 ? 1 : 0)
        }
        content.indexPresentation()
        XCTAssertEqual(content.attention.map(\.id), ["m1000", "m1001", "m0", "m1", "m2"])
        XCTAssertEqual(content.hiddenFailures, 997)
        XCTAssertEqual(content.counts[.failed], 1_000)
        XCTAssertEqual(content.counts[.awaitingApproval], 2)
        XCTAssertEqual(content.counts[.awaitingInput], 1)
    }

    func testTurnDisclosureSurvivesUpdatesAndSeparatesTeamPlanAndOtherTurns() throws {
        let store = store()
        var plan = TurnPlanSnapshot(steps: (0..<9).map { .init(title: "Task \($0)", status: $0 == 8 ? "failed" : "pending") })
        apply(.init(turnID: "t", plan: plan), to: store)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
        XCTAssertEqual(slot.content.failedSteps, 1)
        XCTAssertTrue(slot.content.summary.contains(L10n.format("ui.turn_progress_failed_steps", 1)))
        slot.disclosure.expansionOverride = true
        slot.disclosure.memberLimit += MemberWindow.batch
        slot.disclosure.toggleSteps(team: true)
        XCTAssertFalse(slot.disclosure.showsPlan)
        XCTAssertTrue(slot.disclosure.showsTeam)
        slot.disclosure.toggleSteps(team: false)
        slot.disclosure.toggleSteps(team: true)
        let saved = slot.disclosure
        plan = .init(steps: [.init(title: "New", status: "completed")])
        apply(.init(turnID: "t", plan: plan), to: store)
        apply(.init(turnID: "next", plan: plan), to: store)
        let restored = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
        XCTAssertEqual(restored.disclosure, saved)
        XCTAssertEqual(restored.disclosure.memberLimit, 64)
        XCTAssertTrue(restored.disclosure.showsPlan)
        XCTAssertFalse(restored.disclosure.showsTeam)
        XCTAssertEqual(restored.content.failedSteps, 0)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "next")?.disclosure, TurnProgressDisclosure())
        store.turnProgress.remove(scope: scope)
        apply(.init(turnID: "t", plan: plan), to: store)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "t")?.disclosure, TurnProgressDisclosure())
    }

    func testLateHigherSequenceFinishesOldCardOnly() throws {
        let store = store()
        var row = SessionContextSubagent(id: "child", parentThreadID: scope.sessionID, status: "running")
        row.executionItemID = "first"
        apply(.init(turnID: "first", members: [row], sequence: 1), to: store)
        var second = row
        second.executionItemID = "second"
        apply(.init(turnID: "second", members: [second], sequence: 2), to: store)
        row.status = "failed"
        apply(.init(turnID: "first", members: [row], sequence: 3), to: store)
        var input = SessionContextSubagent(id: row.id, parentThreadID: scope.sessionID)
        input.liveInputCount = 1
        store.upsert(.init(sessionID: scope.sessionID, subagents: [input]), fallbackSessionID: nil)
        row.displayedTurn = "first"
        XCTAssertFalse(store.ownsDisplayedTurn(row, parent: scope.sessionID))
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.first?.status, "running")
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.first?.priorExecutions.first?.status, .failed)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "first")?.content.members.first?.status, .failed)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "second")?.content.members.first?.status, .awaitingInput)
    }

    func testRetryAfterFailureRetainsEvidenceAcrossReversePagesAndDuplicateEvents() throws {
        func projected(_ tool: String, _ item: String, _ status: String) throws -> SessionContextSubagent {
            let rows = CodexSubagentItemProjection.contextSubagents(from: [
                "type": .string("collabAgentToolCall"), "id": .string(item),
                "tool": .string(tool), "status": .string("completed"), "receiverThreadIds": .array([.string("worker")]),
                "agentsStates": .object(["worker": .object(["status": .string(status)])])
            ], parentThreadID: scope.sessionID)
            return try XCTUnwrap(rows.first)
        }
        let failed = try projected("spawnAgent", "a", "failed")
        var retry = try projected("resumeAgent", "b", "running")
        retry.supplement(from: failed)
        XCTAssertEqual(retry.status, "running")
        XCTAssertEqual(retry.priorExecutions.map(\.status), [.failed])
        var settled = try projected("wait", "w", "completed")
        settled.supplement(from: retry)
        var duplicate = try projected("resumeAgent", "b", "running")
        duplicate.supplement(from: settled)
        XCTAssertEqual(duplicate.status, "completed")
        var replay = failed
        replay.supplement(from: retry)
        XCTAssertEqual(replay.executionID, .codex("b"))
        XCTAssertEqual(replay.priorExecutions, retry.priorExecutions)
        var latest = try projected("followupTask", "c", "running")
        latest.historyPosition = .init(page: 0, turn: 0, offset: 0)
        latest.isHistory = true
        retry.isHistory = true
        retry.historyPosition = .init(page: -1, turn: 5, offset: 0)
        retry.supplement(from: latest)
        XCTAssertEqual(retry.executionID, .codex("c"))
        XCTAssertEqual(retry.priorExecutions.map(\.id), [.codex("a"), .codex("b")])
        XCTAssertNil(try projected("wait", "wait-tool", "completed").executionID)
        let decoded = try JSONDecoder().decode(SessionContextSubagent.self, from: JSONEncoder().encode(retry))
        XCTAssertTrue(decoded.priorExecutions.isEmpty)
    }

    func testReconnectRestoresLatestCodexRunInBothDirectoryAndTurn() throws {
        for secondID in ["a", "b"] {
            let store = store()
            var row = SessionContextSubagent(id: "worker", parentThreadID: scope.sessionID, status: "running")
            row.executionItemID = "a"
            row.liveInputCount = 1
            apply(.init(turnID: "t", members: [row], sequence: 1), to: store)
            store.clearLiveApprovals(parent: scope.sessionID)
            row.executionItemID = secondID
            row.status = "completed"
            row.liveInputCount = nil
            row.isHistory = true
            row.historyPosition = .init(page: 0, turn: 0, offset: 0)
            apply(.init(turnID: "t", members: [row], isHistory: true), to: store)
            let current = try XCTUnwrap(store.context(for: scope.sessionID)?.subagents.first)
            XCTAssertEqual(current.executionItemID, secondID)
            XCTAssertEqual(current.status, "completed")
            let card = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t")?.content.members.first)
            XCTAssertEqual(card.relation.executionID, current.executionID)
            XCTAssertEqual(card.status, .completed)
            XCTAssertEqual(card.inputCount, 0)
        }
    }

    func testEvictionDropsLedgerAndReplaysTheSameHarnessSequence() throws {
        let store = store()
        let facts: [Fact] = [.init(seq: 1, turn: "t", payload: .catalog(.init(
            id: "member", created: 100, label: "Reviewer", local: true
        )))]
        store.replaceHarnessDirectory(try harnessRows(), workspace: "w")
        for _ in 0..<3 {
            send(facts, to: store)
            XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "t")?.content.members.map(\.id), ["member"])
            store.turnProgress.remove(scope: scope)
            XCTAssertTrue(store.context(for: scope.sessionID)?.subagents.isEmpty == true)
            XCTAssertTrue(store.turnProgress.layout(for: scope).turns.isEmpty)
        }
    }
}
