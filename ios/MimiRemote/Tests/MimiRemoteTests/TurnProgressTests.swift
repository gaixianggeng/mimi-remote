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

    func testMemberHeaderOnlyCombinesIdenticalRunningStatuses() throws {
        let store = store()
        let members = ["Conversation", "Delivery"].map {
            SessionContextSubagent(id: $0, parentThreadID: scope.sessionID, nickname: $0, status: "running")
        }
        apply(.init(turnID: "pair", members: members), to: store)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "pair"))
        let pair = slot.content
        XCTAssertEqual(pair.headerStatus, .running)
        XCTAssertTrue(pair.allMembersRunning)
        XCTAssertEqual(pair.members.count, 2)
        XCTAssertTrue(pair.members.allSatisfy { !pair.showsStatusPill(for: $0) })

        for execution in [
            ClaudeMemberExecution(background: true, workerRestart: false),
            ClaudeMemberExecution(background: false, workerRestart: true)
        ] {
            var flagged = pair
            flagged.members[1].relation.claude = execution
            flagged.indexPresentation()
            XCTAssertTrue(flagged.members.allSatisfy { flagged.showsStatusPill(for: $0) })
        }

        var mixed = pair
        mixed.members[1].inputCount = 2
        mixed.indexPresentation()
        XCTAssertFalse(mixed.allMembersRunning)
        XCTAssertEqual(mixed.counts[.awaitingInput], 2)
        XCTAssertTrue(mixed.members.allSatisfy { mixed.showsStatusPill(for: $0) })
        XCTAssertNotEqual(mixed.headerStatus, .running)
        mixed.members[1].inputCount = 0
        mixed.members[1].status = .failed
        mixed.indexPresentation()
        XCTAssertEqual(mixed.headerStatus, .failed)
        mixed.members[0].approvals = 1
        mixed.indexPresentation()
        XCTAssertEqual(mixed.headerStatus, .awaitingApproval)

        var planned = pair
        planned.plan = TurnPlanSnapshot(steps: [.init(title: "Review", status: "failed")])
        planned.indexPresentation()
        XCTAssertEqual(planned.headerStatus, .failed)
        XCTAssertTrue(planned.members.allSatisfy { planned.showsStatusPill(for: $0) })
        store.clearLiveApprovals(parent: scope.sessionID)
        XCTAssertEqual(slot.content.headerStatus, .awaitingSync)
        XCTAssertFalse(slot.content.allMembersRunning)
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
            ("members", nil, ["running", "running"]),
            ("members-large", nil, ["running", "running"]),
            ("members-mixed", nil, ["running", "failed"]),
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
            if label.hasPrefix("members") {
                for i in members.indices {
                    members[i].nickname = i == 0 ? "Conversation" : "Delivery"
                    members[i].assignment = nil
                }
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
            let width: CGFloat = ["failure-batch", "members-large"].contains(label) ? 320 : 390
            for appearance in [ColorScheme.light, .dark] {
                let card = ConversationTurnProgressCard(slot: slot, canNavigate: true)
                    .padding(16)
                    .frame(width: width)
                    .background(theme.tokens(for: appearance).conversationCanvasBackground)
                    .environmentObject(theme)
                    .environment(\.colorScheme, appearance)
                    .environment(\.dynamicTypeSize, ["approval", "failure-batch", "members-large"].contains(label) ? .accessibility1 : .large)
                let renderer = ImageRenderer(content: card)
                renderer.scale = 2
                let image = try XCTUnwrap(renderer.uiImage)
                XCTAssertEqual(image.size.width, width, accuracy: 1)
                if label == "complete" {
                    XCTAssertGreaterThan(image.size.height, 50)
                    XCTAssertLessThan(image.size.height, 96, "A completed turn should collapse into a single-line strip by default")
                } else {
                    XCTAssertGreaterThan(image.size.height, 85)
                }
                if label == "members" {
                    XCTAssertGreaterThanOrEqual(image.size.height, 3 * 44 + 32)
                    XCTAssertLessThan(image.size.height, 190)
                }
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
    private func harnessRows(running: Bool = false, siblings: Bool = false) throws -> [AgentSession] {
        let values: HarnessJSONValue = .object(["items": .array([
            .object(["sessionId": .string(scope.sessionID), "cwd": .string("/workspace")]),
            .object(["sessionId": .string("member"), "parentSessionId": .string(scope.sessionID),
                     "running": .bool(running), "cwd": .string("/workspace")]),
            .object(["sessionId": .string("other"), "parentSessionId": .string(siblings ? scope.sessionID : "foreign"),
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

    func testCatalogRemovalAndReplacementRetireOnlyTheAffectedMember() throws {
        let store = store()
        let owner = HarnessMemberOwner(host: .init(profileID: "one", installationID: "one", generation: 1),
                                       bundle: ObjectIdentifier(store))
        let index = MemberAttentionIndex()
        let interactions = HarnessInteractionStore()
        let parent = attentionSession("deepseek")
        var removed: [Set<SessionID>] = []
        store.onHarnessRevocation = { _, ids in
            removed.append(ids)
            for id in ids { interactions.forgetSession(id) }
        }
        store.onHarnessMembers = { index.replaceHarness($0, requests: interactions.pendingInteractions) }
        store.replaceHarnessDirectory(try harnessRows(siblings: true), workspace: "w", owner: owner)
        let a = Fact.Child(id: "member", created: 100, label: "Reviewer", local: true, mode: "one-shot")
        let b = Fact.Child(id: "other", created: 101, label: "Reviewer", local: true, mode: "continuable")
        let address = HarnessMemberAddress(parent: parent.id, child: b.id, mode: "continuable", created: 101)
        send([.init(seq: 1, turn: "t", payload: .catalog(a)),
              .init(seq: 2, turn: "t", payload: .catalog(b)),
              .init(seq: 3, turn: "t", payload: .settlement(a.id, "completed"))], to: store)
        func request(_ id: String) {
            _ = interactions.deliver(eventID: "ask-\(id)", sessionID: id, event: HarnessWireWaterfallEvent.approvalRequest,
                                     request: .init(toolName: "write", callId: id, reason: nil, questions: nil), generation: 1)
            index.refreshHarness(interactions.pendingInteractions)
        }
        for id in [parent.id, a.id, b.id] { request(id) }
        XCTAssertEqual(index.slot(for: parent)?.value.queue.approvals, 2)
        XCTAssertEqual(store.context(for: parent.id)?.subagents.map(\.status), ["completed", "running"])
        let removal = Fact(seq: 4, turn: nil, payload: .catalogSnapshot([b]))
        send([removal, removal, .init(seq: 3, turn: nil, payload: .catalogSnapshot([a, b]))], to: store)
        XCTAssertTrue(store.permitsMemberRead(address, owner: owner))
        XCTAssertEqual(removed, [[a.id]])
        XCTAssertEqual(Set(interactions.pendingInteractions.map(\.sessionID)), [parent.id, b.id])
        XCTAssertEqual(index.slot(for: parent)?.value.running, 1)
        XCTAssertEqual(index.slot(for: parent)?.value.queue.approvals, 1)
        let replacement = Fact.Child(id: a.id, created: 200, label: "New", local: true, mode: "one-shot")
        send([.init(seq: 5, turn: "t", payload: .settlement(a.id, "failed")),
              .init(seq: 6, turn: nil, payload: .catalogSnapshot([replacement, b]))], to: store)
        XCTAssertEqual(store.context(for: parent.id)?.subagents.map(\.status), ["unknown", "running"])
        XCTAssertEqual(index.slot(for: parent)?.value.queue.approvals, 1)
        request(a.id)
        XCTAssertEqual(index.slot(for: parent)?.value.queue.approvals, 2)
        let changed = Fact.Child(id: a.id, created: 200, label: "New", local: true, mode: "continuable")
        send([.init(seq: 7, turn: "t", payload: .catalog(changed))], to: store)
        XCTAssertEqual(removed, [[a.id], [a.id]])
        XCTAssertEqual(index.slot(for: parent)?.value.queue.approvals, 1)
        XCTAssertTrue(store.permitsMemberRead(address, owner: owner))
    }

    func testInvalidCatalogSuspendsReadsButOnlyVerifiedRemovalForgetsRequests() throws {
        let store = store()
        let owner = HarnessMemberOwner(host: .init(profileID: "one", installationID: "one", generation: 1),
                                       bundle: ObjectIdentifier(store))
        let address = HarnessMemberAddress(parent: scope.sessionID, child: "member", mode: "one-shot", created: 10)
        var removed: [Set<String>] = []
        store.onHarnessRevocation = { source, ids in
            XCTAssertEqual(source, owner)
            removed.append(ids)
        }
        store.replaceHarnessDirectory(try harnessRows(running: true), workspace: "w", owner: owner)
        func baseline(
            _ cursor: Int, _ catalog: [HarnessJSONValue]?, through: Int? = nil, kind: String = "sequenced"
        ) -> [Fact] {
            let values: HarnessJSONValue = .object(catalog.map { ["subagentCatalog": .array($0)] } ?? [:])
            let projection: HarnessJSONValue = .object([
                "asOfSeq": .number(Double(through ?? cursor)), "values": values, "kind": .string(kind)
            ])
            return Fact.baseline(.init(type: "snapshot", header: nil, cursor: cursor, records: nil,
                                       hasMore: false, projections: projection, assistantStream: nil), turn: nil)
        }
        let member: HarnessJSONValue = .object([
            "id": .string("member"), "createdAt": .number(10), "mode": .string("one-shot")
        ])
        send(baseline(1, [member]), to: store)
        XCTAssertTrue(store.permitsMemberRead(address, owner: owner))
        XCTAssertTrue(baseline(2, nil).isEmpty)
        XCTAssertTrue(baseline(2, [], through: 1).isEmpty)
        let incomplete: HarnessJSONValue = .object(["id": .string("member"), "createdAt": .number(10)])
        let noLabel: HarnessJSONValue = .object([
            "id": .string("member"), "createdAt": .number(10), "mode": .string("continuable")
        ])
        for facts in [baseline(2, [member, member]), baseline(2, [incomplete]),
                      baseline(2, [noLabel]), baseline(2, [], kind: "cached")] {
            XCTAssertEqual(facts.first?.payload, .catalogUnavailable)
            send(facts, to: store)
        }
        XCTAssertFalse(store.permitsMemberRead(address, owner: owner))
        XCTAssertTrue(store.context(for: scope.sessionID)?.subagents.isEmpty == true)
        send(baseline(1, [member]), to: store)
        XCTAssertFalse(store.permitsMemberRead(address, owner: owner))
        send(baseline(3, [member]), to: store)
        XCTAssertTrue(store.permitsMemberRead(address, owner: owner))
        XCTAssertTrue(removed.isEmpty)
        send(baseline(4, []), to: store)
        XCTAssertFalse(store.permitsMemberRead(address, owner: owner))
        XCTAssertEqual(removed, [["member"]])
        let next = HarnessMemberOwner(host: owner.host, bundle: ObjectIdentifier(self))
        store.replaceHarnessDirectory([], workspace: "w", owner: next)
        XCTAssertEqual(removed.count, 1)
    }

    func testSettlementBeforeFirstCatalogSnapshotSurvivesTruncatedHistory() throws {
        let store = store()
        let a = Fact.Child(id: "member", created: 100, label: "Analyst", local: true)
        store.replaceHarnessDirectory(try harnessRows(running: true), workspace: "w")
        send([.init(seq: 20, turn: "t", payload: .settlement(a.id, "completed")),
              .init(seq: 21, turn: nil, payload: .catalogSnapshot([a]))], to: store)
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.first?.status, "running")
        store.replaceHarnessDirectory(try harnessRows(), workspace: "w")
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.first?.status, "completed")
    }

    func testSettlementCannotOverrideActiveDirectoryOrAYoungerMember() throws {
        let store = store()
        let a = Fact.Child(id: "member", created: 100, label: "Reviewer", local: true)
        let b = Fact.Child(id: "other", created: 101, label: "Writer", local: true)
        store.replaceHarnessDirectory(try harnessRows(running: true, siblings: true), workspace: "w")
        send([.init(seq: 5, turn: "t", payload: .catalog(a)), .init(seq: 6, turn: "t", payload: .catalog(b)),
              .init(seq: 7, turn: "t", payload: .settlement(a.id, "completed")),
              .init(seq: 4, turn: nil, payload: .catalogSnapshot([]))], to: store)
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.map(\.status), ["running", "running"])
        store.replaceHarnessDirectory(try harnessRows(siblings: true), workspace: "w")
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.map(\.status), ["completed", "running"])
    }

    func testDeepSeekReaderRequiresCurrentCatalogAndHost() throws {
        let store = store()
        let owner = HarnessMemberOwner(host: .init(profileID: "one", installationID: "one", generation: 1),
                                       bundle: ObjectIdentifier(store))
        let other = HarnessMemberOwner(host: .init(profileID: "one", installationID: "one", generation: 2),
                                       bundle: ObjectIdentifier(store))
        var publications: [[SessionID: [SessionContextSubagent]]] = []
        store.onHarnessMembers = { publications.append($0) }
        let child = Fact.Child(id: "member", created: 100, label: "Reviewer", local: true, mode: "one-shot")
        let address = HarnessMemberAddress(parent: "parent", child: "member", mode: "one-shot", created: 100)
        send([.init(seq: 1, turn: "t", payload: .catalog(child))], to: store)
        XCTAssertFalse(store.permitsMemberRead(address, owner: owner))
        store.replaceHarnessDirectory(try harnessRows(), workspace: "w", owner: owner)
        XCTAssertTrue(store.permitsMemberRead(address, owner: owner))
        XCTAssertFalse(store.permitsMemberRead(address, owner: other))
        let rows = try harnessRows()
        for _ in 0..<100 { store.replaceHarnessDirectory(rows, workspace: "w", owner: owner) }
        XCTAssertEqual(publications.count, 1)
        store.replaceHarnessDirectory(rows, workspace: "w", owner: other)
        XCTAssertEqual(publications.count, 2)
        XCTAssertEqual(publications.last?["parent"]?.map(\.id), ["member"])
        XCTAssertFalse(store.permitsMemberRead(address, owner: owner))
        XCTAssertTrue(store.permitsMemberRead(address, owner: other))
        let new = Fact.Child(id: "member", created: 101, label: "Reviewer", local: true, mode: "one-shot")
        send([.init(seq: 2, turn: "t", payload: .catalog(new))], to: store)
        XCTAssertFalse(store.permitsMemberRead(address, owner: other))
        store.clearHarnessAccess()
        XCTAssertNil(store.context(for: scope.sessionID)?.subagents.first?.harnessAddress)
    }

    func testDeepSeekMultiParentDirectoryRefreshPublishesOneBatchPerBundle() throws {
        let store = store()
        let first = HarnessMemberOwner(host: .init(profileID: "one", installationID: "one", generation: 1),
                                       bundle: ObjectIdentifier(store))
        let second = HarnessMemberOwner(host: first.host, bundle: ObjectIdentifier(self))
        var sessions: [HarnessJSONValue] = []
        for i in 0..<33 {
            let parent = "p-\(i)"
            let member = "m-\(i)"
            sessions.append(.object(["sessionId": .string(parent), "cwd": .string("/workspace")]))
            sessions.append(.object(["sessionId": .string(member), "parentSessionId": .string(parent),
                                     "running": .bool(true), "cwd": .string("/workspace")]))
            var state = SessionContextSnapshot(sessionID: parent)
            state.harnessFacts = [.init(seq: 1, turn: "t", payload: .catalog(.init(
                id: member, created: 100, label: "Reviewer", local: true
            )))]
            store.upsert(state, fallbackSessionID: nil)
        }
        let rows = try HarnessSessionDirectoryDecoding.sessionsPage(
            from: .object(["items": .array(sessions)]), runtimeProvider: "deepseek", workspace: nil
        ).sessions
        let index = MemberAttentionIndex()
        var batches: [Int] = []
        store.onHarnessMembers = { updates in
            batches.append(updates.count)
            index.replaceHarness(updates)
        }
        var revocations: [Int] = []
        store.onHarnessRevocation = { _, removed in revocations.append(removed.count) }
        store.replaceHarnessDirectory(rows, workspace: "w", owner: first)
        XCTAssertEqual(index.groups.values.count, 33)
        for _ in 0..<100 { store.replaceHarnessDirectory(rows, workspace: "w", owner: first) }
        XCTAssertEqual(batches, [33])
        index.clear()
        store.replaceHarnessDirectory(rows, workspace: "w", owner: second)
        XCTAssertEqual(index.groups.values.count, 33)
        store.replaceHarnessDirectory([], workspace: "w", owner: second)
        XCTAssertTrue(index.groups.values.isEmpty)
        XCTAssertEqual(batches, [33, 33, 33])
        XCTAssertEqual(revocations, [33])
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

    func testDeepSeekColdAssignmentWaitsForEarlierMatchingCatalogEvidence() throws {
        let child = Fact.Child(id: "member", created: 10, label: "Tester", local: true, mode: "continuable")
        let replacement = Fact.Child(id: child.id, created: 20, label: "New", local: true, mode: child.mode)
        let changedMode = Fact.Child(id: child.id, created: 10, label: "New", local: true, mode: "one-shot")
        let assigned = task("Tests", 2, "in_progress")
        for observation in [child, replacement, changedMode] {
            let store = store()
            store.replaceHarnessDirectory(try harnessRows(), workspace: "w")
            func owner() -> String? {
                store.context(for: scope.sessionID)?.harnessTeam?.steps.first?.ownerLabel
            }
            send([.init(seq: 95, turn: "work", payload: .teamChange(assigned)),
                  .init(seq: 101, turn: nil, payload: .catalogSnapshot([observation])),
                  .init(seq: 101, turn: nil, payload: .teamSnapshot([assigned], frozen: false))], to: store)
            XCTAssertNil(owner())
            send([.init(seq: 102, turn: "work", payload: .teamChange(task("Tests", 3, "completed"))),
                  .init(seq: 98, turn: nil, payload: .catalog(observation))], to: store)
            XCTAssertNil(owner())
            send([.init(seq: 43, turn: nil, payload: .catalog(child))], to: store)
            XCTAssertEqual(owner(), observation == child ? "Tester" : nil)
            send([.init(seq: 103, turn: "again", payload: .catalog(observation))], to: store)
            XCTAssertEqual(owner(), observation == child ? "Tester" : nil)
            send([.init(seq: 104, turn: nil, payload: .catalogSnapshot([replacement])),
                  .init(seq: 104, turn: nil, payload: .teamSnapshot([task("Tests", 3, "completed")], frozen: false))],
                 to: store)
            XCTAssertNil(owner())
            store.clearHarnessAccess(revoking: ["member"])
            send([.init(seq: 43, turn: "first", payload: .catalog(child))], to: store)
            XCTAssertNil(owner())
        }
    }

    func testDeepSeekPendingAssignmentsSurviveGapsWithoutFollowingAReusedID() throws {
        for reused in [false, true] {
            let store = store()
            store.replaceHarnessDirectory(try harnessRows(), workspace: "w")
            let first = Fact.Child(id: "member", created: 1, label: "Reviewer", local: true, mode: "one-shot")
            let after = Fact.Child(id: first.id, created: 5, label: "Replacement", local: true, mode: first.mode)
            let gap = task("inspect", 3, "in_progress")
            let sibling = task("check", 1)
            send([
                .init(seq: 1, turn: "first", payload: .catalog(first)),
                .init(seq: 3, turn: "t", payload: .teamChange(gap)),
                .init(seq: 4, turn: "t", payload: .teamChange(sibling)),
                .init(seq: 5, turn: nil, payload: .catalogSnapshot([reused ? after : first])),
                .init(seq: 5, turn: nil, payload: .teamSnapshot([gap, sibling], frozen: true)),
                .init(seq: 6, turn: nil, payload: .teamSnapshot([gap, sibling], frozen: false))
            ], to: store)
            let restored = try XCTUnwrap(store.context(for: scope.sessionID)?.harnessTeam)
            XCTAssertEqual(restored.steps.map(\.taskID), ["inspect", "check"])
            for step in restored.steps {
                XCTAssertEqual(step.memberID, reused ? nil : "member")
                XCTAssertEqual(step.ownerLabel, reused ? nil : "Reviewer")
            }
            send([.init(seq: 7, turn: "t", payload: .teamChange(task("new", 1)))], to: store)
            let next = try XCTUnwrap(store.context(for: scope.sessionID)?.harnessTeam)
            XCTAssertEqual(next.steps.last?.ownerLabel, reused ? "Replacement" : "Reviewer")
        }
    }

    func testDeepSeekTeamAssignmentsDoNotFollowAReusedMemberID() throws {
        let store = store()
        store.replaceHarnessDirectory(try harnessRows(siblings: true), workspace: "w")
        let first = Fact.Child(id: "member", created: 1, label: "Review", local: true, mode: "one-shot")
        let sibling = Fact.Child(id: "other", created: 2, label: "Review", local: true, mode: "one-shot")
        var coordinator = task("root", 1)
        coordinator.owner = scope.sessionID
        let existing = task("inspect", 1)
        send([.init(seq: 1, turn: "t", payload: .catalog(first)),
              .init(seq: 2, turn: "t", payload: .catalog(sibling)),
              .init(seq: 3, turn: "t", payload: .teamChange(existing)),
              .init(seq: 4, turn: "t", payload: .teamChange(coordinator))], to: store)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "t"))
        let steps = try XCTUnwrap(slot.content.team?.steps)
        XCTAssertEqual(steps.first?.memberID, first.id)
        XCTAssertEqual(steps.first?.memberID.flatMap { slot.directory.labels[$0] }, "Review #1")
        XCTAssertEqual(steps.last?.ownerLabel, L10n.text("ui.turn_progress_main_agent"))
        XCTAssertNil(steps.last?.memberID)
        let replacement = Fact.Child(id: first.id, created: 6, label: "New", local: true, mode: first.mode)
        send([.init(seq: 6, turn: nil, payload: .catalogSnapshot([replacement, sibling])),
              .init(seq: 6, turn: nil, payload: .teamSnapshot([existing, coordinator], frozen: false)),
              .init(seq: 7, turn: "t", payload: .teamChange(task("inspect", 2, "completed"))),
              .init(seq: 8, turn: "t", payload: .teamChange(task("new", 1)))], to: store)
        let latest = try XCTUnwrap(store.context(for: scope.sessionID)?.harnessTeam)
        XCTAssertEqual(latest, slot.content.team)
        XCTAssertNil(latest.steps.first?.memberID)
        XCTAssertNil(latest.steps.first?.ownerLabel)
        XCTAssertEqual(latest.steps.first?.status, "completed")
        XCTAssertEqual(latest.steps.last?.ownerLabel, "New")
        XCTAssertEqual(latest.steps.last?.memberID, replacement.id)
        var reassigned = task("new", 2)
        reassigned.owner = sibling.id
        send([.init(seq: 9, turn: "t", payload: .teamChange(reassigned))], to: store)
        XCTAssertEqual(slot.content.team?.steps.last?.ownerLabel, "Review")
        XCTAssertEqual(slot.content.team?.steps.last?.memberID, sibling.id)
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

extension TurnProgressTests {
    private func attentionSession(_ provider: String = "codex") -> AgentSession {
        makeSession(id: "parent", projectID: "sample", title: "检查会话恢复",
                    status: "completed", source: provider, runtimeProvider: provider)
    }

    func testMemberAttentionKeepsParentIdleAndInvalidatesOnlyCategoryChanges() throws {
        let root = attentionSession()
        let index = MemberAttentionIndex()
        let sessions = [root]
        let now = Date(timeIntervalSince1970: 1_785_105_600)
        let cache = WorkspaceDetailGroupingCache()
        func group() -> WorkspaceSessionGroup? {
            cache.snapshot(recentSessions: sessions, pinnedSessionIDs: [], unreadHistorySessionIDs: [],
                           attentionNow: now, boundaryNow: now, calendar: .current, timeZone: .current,
                           members: index.groups).sections.first?.key
        }
        XCTAssertEqual(group(), .recent)
        index.receive(.activity(.init(root), ["first": .init(status: .running)]))
        XCTAssertEqual(group(), .running)
        XCTAssertFalse(root.isRunning)
        XCTAssertFalse(SessionLibraryStatusFilter.history.includes(root, members: index.groups))
        index.receive(.queues("codex", ["parent": .init(approvals: 1)]))
        let slot = try XCTUnwrap(index.slot(for: root))
        XCTAssertEqual(group(), .needsAttention)
        XCTAssertTrue(SessionLibraryStatusFilter.needsAttention.includes(root, members: index.groups))
        XCTAssertEqual(SessionListPresentation.sidebarSections([root], members: index.groups).first?.kind, .needYou)
        XCTAssertNil(index.slot(for: attentionSession("claude")))
        let misses = cache.missCount
        var samples: [UInt64] = []
        for n in 1...1_000 {
            let start = DispatchTime.now().uptimeNanoseconds
            index.receive(.queues("codex", ["parent": .init(approvals: n % 3 + 1, questions: 1)]))
            samples.append(DispatchTime.now().uptimeNanoseconds - start)
            XCTAssertEqual(group(), .needsAttention)
        }
        XCTAssertEqual(cache.missCount, misses)
        XCTAssertEqual(slot.value.queue.approvals, 2)
        XCTAssertEqual(slot.value.queue.questions, 1)
        XCTAssertEqual(slot.value.running, 1)
        let attachment = XCTAttachment(string: samples.map(String.init).joined(separator: "\n"))
        attachment.name = "attention-ns"
        attachment.lifetime = .keepAlways
        add(attachment)
        index.receive(.queues("codex", [:]))
        XCTAssertEqual(group(), .running)
        index.receive(.reset("codex"))
        XCTAssertEqual(group(), .recent)
        XCTAssertNil(slot.value.group)
        XCTAssertNil(index.slot(for: root))
    }

    func testDisconnectedApprovalHasOnlyARefreshHintUntilNewEvidence() async throws {
        let session = attentionSession()
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        let (events, sink) = AsyncStream<MemberIndexUpdate>.makeStream()
        await runtime.setMemberIndexObserver { sink.yield($0) }
        await runtime.recordSubagentOwner(child: "worker", parent: "parent")
        await runtime.handle(CodexAppServerServerRequest(
            id: .int(21), method: "item/commandExecution/requestApproval",
            params: .object(["threadId": .string("worker"), "itemId": .string("check"), "command": .string("sample")])
        ))
        _ = await runtime.clearAllPendingServerRequests()
        sink.finish()
        let index = MemberAttentionIndex()
        index.receive(.reset("codex"))
        XCTAssertNil(index.presentationSlot(for: session))
        for await update in events { index.receive(update) }
        index.receive(.queues("codex", [:]))
        XCTAssertNil(index.slot(for: session))
        XCTAssertTrue(index.groups.values.isEmpty)
        let hint = try XCTUnwrap(index.presentationSlot(for: session))
        XCTAssertEqual(hint.value, .init(needsRefresh: true))
        XCTAssertNil(index.presentationSlot(for: attentionSession("claude")))
        index.receive(.activity(.init(session), ["worker": .init(status: .completed)]))
        XCTAssertNil(index.presentationSlot(for: session))
        XCTAssertFalse(hint.value.needsRefresh)
        XCTAssertTrue(index.groups.values.isEmpty)
        index.receive(.queues("codex", ["parent": .init(questions: 1)]))
        index.didRefreshMembers(in: session)
        XCTAssertEqual(index.slot(for: session)?.value.queue.questions, 1)
        index.receive(.reset("codex"))
        index.didRefreshMembers(in: attentionSession("claude"))
        XCTAssertTrue(index.presentationSlot(for: session)?.value.needsRefresh == true)
        index.didRefreshMembers(in: session)
        XCTAssertNil(index.presentationSlot(for: session))
        index.receive(.queues("codex", ["parent": .init(questions: 1)]))
        index.receive(.reset("codex"))
        index.clear()
        XCTAssertNil(index.presentationSlot(for: session))
        index.receive(.queues("deepseek", ["parent": .init(approvals: 1)]))
        index.receive(.reset("deepseek"))
        XCTAssertNil(index.presentationSlot(for: attentionSession("deepseek")))
    }

    func testMemberQueueWithoutPageDeduplicatesRequestsAndReconcilesDesktopResolution() async throws {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        let (events, sink) = AsyncStream<MemberIndexUpdate>.makeStream()
        await runtime.setMemberIndexObserver { sink.yield($0) }
        await runtime.recordSubagentOwner(child: "worker", parent: "parent")
        await runtime.recordSubagentOwner(child: "leaf", parent: "worker")
        func request(_ id: Int64, worker: String, form: Bool = false) -> CodexAppServerServerRequest {
            .init(id: .int(id), method: form ? "item/tool/requestUserInput" : "item/commandExecution/requestApproval",
                  params: .object(["threadId": .string(worker), "itemId": .string("item-\(id)"),
                                   "command": .string("sample"), "questions": .array([])]))
        }
        await runtime.handle(request(1, worker: "worker"))
        await runtime.handle(request(1, worker: "worker"))
        await runtime.handle(request(2, worker: "leaf"))
        await runtime.handle(request(3, worker: "worker", form: true))
        let live = await runtime.activeApprovalTickets
        let expected = try XCTUnwrap(live.values.first { $0.memberID == "worker" }?.id)
        for (id, worker) in [(Int64(1), "worker"), (2, "leaf"), (3, "worker")] {
            await runtime.handle(CodexAppServerNotification(
                method: "serverRequest/resolved",
                params: .object(["threadId": .string(worker), "requestId": .int(id)])
            ))
        }
        sink.finish()
        let index = MemberAttentionIndex()
        var states: [MemberQueueSummary] = []
        for await update in events {
            index.receive(update)
            let queue = index.slot(for: attentionSession())?.value.queue ?? .init()
            if states.last != queue { states.append(queue) }
        }
        XCTAssertEqual(states.map(\.approvals), [0, 1, 2, 2, 1, 0, 0])
        XCTAssertEqual(states.map(\.questions), [0, 0, 0, 1, 1, 1, 0])
        XCTAssertEqual(states.first { $0.approvals == 2 }?.firstTicket, expected)
        XCTAssertEqual(states.first { $0.approvals == 2 }?.indirect, 1)
        XCTAssertNil(states.last?.firstTicket)
        XCTAssertTrue(index.groups.values.isEmpty)
    }

    func testNativeMemberQueueRequiresCurrentCatalogAndRevokesOnRemoval() throws {
        let session = attentionSession("deepseek")
        let index = MemberAttentionIndex()
        let question = HarnessInteractionStore.PendingInteraction(
            eventID: "e", sessionID: "member", event: HarnessWireWaterfallEvent.userQuestions,
            request: .init(toolName: nil, callId: nil, reason: nil, questions: []), state: .pending, generation: 1
        )
        index.refreshHarness([question])
        XCTAssertNil(index.slot(for: session))
        var row = SessionContextSubagent(id: "member", parentThreadID: "parent", status: "running")
        row.harnessMember = true
        index.replaceHarness(["parent": [row]])
        index.refreshHarness([question, question])
        let slot = try XCTUnwrap(index.slot(for: session))
        XCTAssertEqual(slot.value.queue.questions, 1)
        index.replaceHarness(["parent": [row]], requests: [question])
        XCTAssertTrue(slot === index.slot(for: session))
        index.replaceHarness(["parent": []])
        index.refreshHarness([question])
        XCTAssertNil(index.slot(for: session))
        XCTAssertNil(slot.value.group)
    }

    func testMemberIndexReadsActualActivityAndIgnoresPriorRunWithoutAnOpenPage() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        let (events, sink) = AsyncStream<MemberIndexUpdate>.makeStream()
        await runtime.setMemberIndexObserver { sink.yield($0) }
        for (turn, kind) in [("one", "started"), ("two", "started"), ("one", "completed"), ("two", "completed")] {
            await runtime.handle(CodexAppServerNotification(method: "item/completed", params: .object([
                "threadId": .string("parent"), "turnId": .string(turn),
                "item": .object(["id": .string(turn + kind), "type": .string("subAgentActivity"),
                                 "agentThreadId": .string("worker"), "kind": .string(kind)])
            ])))
        }
        sink.finish()
        let index = MemberAttentionIndex()
        var values: [Int] = []
        for await event in events {
            guard case .activity = event else { continue }
            index.receive(event)
            values.append(index.slot(for: attentionSession())?.value.running ?? 0)
        }
        XCTAssertEqual(values, [1, 1, 1, 0])
    }

    func testHarnessAttentionRestoresOnlyOnAuthoritativeRefreshAndRevokesOldRequests() throws {
        let store = store()
        let index = MemberAttentionIndex()
        let interactions = HarnessInteractionStore()
        let session = attentionSession("deepseek")
        let rows = try harnessRows(running: true)
        var revoked: Set<String> = []
        store.onHarnessMembers = { roster in
            index.replaceHarness(roster, requests: interactions.pendingInteractions)
        }
        store.onHarnessRevocation = { _, members in
            revoked.formUnion(members)
            for id in members { interactions.forgetSession(id) }
        }
        store.replaceHarnessDirectory(rows, workspace: "w")
        send([.init(seq: 1, turn: "t", payload: .catalog(.init(
            id: "member", created: 100, label: "Reviewer", local: true
        )))], to: store)
        _ = interactions.deliver(eventID: "event", sessionID: "member", event: HarnessWireWaterfallEvent.approvalRequest,
                                 request: .init(toolName: "write", callId: "call", reason: nil, questions: nil), generation: 1)
        index.refreshHarness(interactions.pendingInteractions)
        XCTAssertEqual(index.slot(for: session)?.value.queue.approvals, 1)
        index.clear()
        index.refreshHarness(interactions.pendingInteractions)
        XCTAssertNil(index.slot(for: session))
        store.replaceHarnessDirectory(rows, workspace: "w")
        XCTAssertEqual(index.slot(for: session)?.value.queue.approvals, 1)
        store.replaceHarnessDirectory([], workspace: "w")
        XCTAssertTrue(revoked.contains("member"))
        XCTAssertTrue(interactions.pendingInteractions.isEmpty)
        XCTAssertNil(index.slot(for: session))
    }

    func testMemberLabelsFollowParentDirectoryAcrossTurnsAndFilteredQuestions() throws {
        let store = store()
        var members = (1...33).map {
            SessionContextSubagent(id: "worker-\($0)", parentThreadID: "parent", nickname: "Review", status: "running")
        }
        members[1].liveInputCount = 1
        members[32].liveInputCount = 1
        apply(.init(turnID: "a", members: members), to: store)
        apply(.init(turnID: "b", members: [members[32], members[1]]), to: store)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "b"))
        let first = try XCTUnwrap(slot.content.members.first)
        XCTAssertEqual(first.id, "worker-33")
        XCTAssertEqual(slot.directory.labels[first.id], "Review #33")
        XCTAssertEqual(slot.directory.labels["worker-2"], "Review #2")
        XCTAssertEqual(slot.directory.labels, store.memberNames(parent: "parent"))
        var ticketUpdate = SessionContextSubagent(id: "worker-33", parentThreadID: "parent", nickname: "Old name")
        ticketUpdate.liveApprovals = []
        store.upsert(.init(sessionID: "parent", subagents: [ticketUpdate]), fallbackSessionID: nil)
        XCTAssertEqual(slot.directory.labels[first.id], "Review #33")
        members[1].liveInputCount = 0
        store.upsert(.init(sessionID: "parent", subagents: [members[1]]), fallbackSessionID: nil)
        XCTAssertEqual(store.memberNames(parent: "parent")["worker-33"], "Review #33")
        let directory = slot.directory
        members[0].nickname = "Review #33"
        store.upsert(.init(sessionID: "parent", subagents: [members[0]]), fallbackSessionID: nil)
        XCTAssertEqual(Set(directory.labels.values).count, 33)
        store.activate(profileID: "other")
        XCTAssertTrue(store.memberNames(parent: "parent").isEmpty)
        store.remove(profileID: scope.profileID)
        XCTAssertTrue(directory.labels.isEmpty)
    }

    func testSameNameRequestsKeepTheirNumbersOnNarrowScreens() throws {
        let suite = "request-labels-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let session = attentionSession("claude")
        let app = makeIsolatedAppStore()
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore())
        store.upsert(session)
        store.selectedSessionID = session.id
        let rows = (1...33).map { n -> SessionContextSubagent in
            var row = SessionContextSubagent(id: "subagent-\(n)", parentThreadID: session.id,
                                             nickname: "登录流程检查员", status: "completed")
            if n == 2 { row.liveInputCount = 1 }
            if n == 33 {
                let approval = ApprovalSummary(id: "check-\(n)", title: "检查本次更改", body: "git diff --stat",
                    kind: "command", count: nil, owningSessionID: session.id, parentSessionID: session.id)
                row.liveApprovals = [.init(id: UUID(), approval: approval, order: UInt64(n), sourceMemberID: row.id)]
            }
            return row
        }
        store.contextStore.upsert(.init(sessionID: session.id, subagents: rows), fallbackSessionID: nil)
        let names = store.contextStore.memberNames(parent: session.id)
        XCTAssertEqual(names["subagent-2"], "登录流程检查员 #2")
        XCTAssertEqual(names["subagent-33"], "登录流程检查员 #33")
        for scheme in [ColorScheme.light, .dark] {
            let sample = VStack(alignment: .leading, spacing: 14) {
                SubagentApprovalCards(parent: session.id, child: "subagent-33", contextStore: store.contextStore)
                    .environment(\.phoneApprovalMaximumHeight, 200)
                MemberQuestionAttribution(parent: session.id, member: "subagent-2")
            }
            .padding(12)
            .frame(width: 320)
            .background(theme.tokens(for: scheme).conversationCanvasBackground)
            .environmentObject(store.contextStore)
            .environmentObject(store)
            .environmentObject(theme)
            .environment(\.colorScheme, scheme)
            .environment(\.dynamicTypeSize, .accessibility3)
            let renderer = ImageRenderer(content: sample)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, 320, accuracy: 1)
            XCTAssertGreaterThan(image.size.height, 110)
            let attachment = XCTAttachment(image: image)
            attachment.name = "member-sources-\(scheme == .light ? "light" : "dark")"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testParentQuestionShortcutRequiresExactMemberAndCurrentTurn() throws {
        let store = store()
        var session = attentionSession("claude")
        var a = SessionContextSubagent(id: "subagent-a", parentThreadID: "parent", nickname: "Review")
        var b = SessionContextSubagent(id: "subagent-b", parentThreadID: "parent", nickname: "Review")
        a.liveInputCount = 1
        b.liveInputCount = 1
        apply(.init(turnID: "now", members: [a, b]), to: store)
        a.displayedTurn = "now"
        let input = AgentUserInputRequest(id: "item", threadID: "parent", turnID: "now", itemID: "item",
                                          questions: [], sourceMemberID: a.id)
        session.pendingUserInput = input
        XCTAssertEqual(store.memberQuestion(a, in: session, observing: false), input)
        XCTAssertNil(store.memberQuestion(b, in: session, observing: false))
        XCTAssertNil(store.memberQuestion(a, in: session, observing: true))
        var prior = a
        prior.displayedTurn = "old"
        XCTAssertNil(store.memberQuestion(prior, in: session, observing: false))
        let stale = AgentUserInputRequest(id: "item", threadID: "parent", turnID: "old", itemID: "item",
                                          questions: [], sourceMemberID: a.id)
        session.pendingUserInput = stale
        XCTAssertNil(store.memberQuestion(a, in: session, observing: false))
        XCTAssertNotEqual(PendingUserInputPresentation.id(for: input), PendingUserInputPresentation.id(for: stale))
        var next = input
        next.sourceMemberID = b.id
        XCTAssertNotEqual(PendingUserInputPresentation.id(for: input), PendingUserInputPresentation.id(for: next))
        let restored = try JSONDecoder().decode(AgentUserInputRequest.self, from: JSONEncoder().encode(input))
        XCTAssertNil(restored.sourceMemberID)
        session.pendingUserInput = restored
        XCTAssertNil(store.memberQuestion(a, in: session, observing: false))
        session.pendingUserInput = input
        store.clearLiveApprovals(parent: "parent")
        XCTAssertNil(store.memberQuestion(a, in: session, observing: false))
    }

    func testWideMemberQuestionSheetFollowsReplacementWithoutSharingDrafts() {
        let session = attentionSession("claude")
        let question = AgentUserInputQuestion(id: "scope", header: "范围", question: "检查范围",
            isOther: false, isSecret: false, options: [.init(label: "登录", description: nil)])
        func form(_ member: String) -> PendingUserInputPresentation {
            let input = AgentUserInputRequest(id: "same", threadID: session.id, turnID: "t", itemID: "same",
                                             questions: [question], sourceMemberID: member)
            return PendingUserInputPresentation(request: input, runtimePresentation: .init(session: session))
        }
        let a = form("subagent-a"), b = form("subagent-b")
        var state = PendingUserInputFormState()
        XCTAssertNil(state.synchronize(a, narrow: false, presented: nil))
        state.draft.toggleOption("登录", for: question)
        XCTAssertEqual(state.synchronize(a, narrow: false, presented: a), a)
        XCTAssertNotEqual(state.draft, PendingUserInputDraft())
        XCTAssertEqual(state.synchronize(b, narrow: false, presented: a), b)
        XCTAssertEqual(state.draft, PendingUserInputDraft())
        XCTAssertEqual(state.activePresentationID, b.id)
        XCTAssertEqual(state.synchronize(a, narrow: true, presented: nil), a)
    }

    func testOnlyCoordinatorMemberQuestionsCarryTheSourceOnReattach() async throws {
        for (provider, kind, key, member) in [("claude", "claude_agent", "claudeMemberId", "subagent-review"),
                                               ("agy", "swarm_member", "swarmMemberId", "review"),
                                               ("codex", "claude_agent", "claudeMemberId", "subagent-review")] {
            let runtime = CodexAppServerSessionRuntime(endpoint: "http://localhost", token: "test", runtimeProvider: provider)
            let request = CodexAppServerServerRequest(id: .int(8), method: "item/tool/requestUserInput",
                params: .object(["threadId": .string("parent"), "itemId": .string("ask"), "questions": .array([]),
                                 "sourceKind": .string(kind), key: .string(member)]))
            await runtime.handle(request)
            let events = await runtime.pendingInteractionEvents(sessionID: "parent")
            guard case .userInputRequest(let form, _) = events.first else { return XCTFail("missing form") }
            XCTAssertEqual(form.threadID, "parent")
            XCTAssertEqual(form.sourceMemberID, provider == "codex" ? nil : member)
            let childEvents = await runtime.pendingInteractionEvents(sessionID: member)
            XCTAssertTrue(childEvents.isEmpty)
        }
    }

    func testClaudeMemberQuestionRemainsOnCoordinatorAndIsCountedOnce() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test", runtimeProvider: "claude")
        let (events, sink) = AsyncStream<MemberIndexUpdate>.makeStream()
        await runtime.setMemberIndexObserver { sink.yield($0) }
        let request = CodexAppServerServerRequest(
            id: .int(7), method: "item/tool/requestUserInput",
            params: .object(["threadId": .string("parent"), "itemId": .string("ask"), "questions": .array([]),
                             "sourceKind": .string("claude_agent"), "claudeMemberId": .string("subagent-review")])
        )
        await runtime.handle(request)
        await runtime.handle(request)
        let stream = await runtime.attachEvents(sessionID: "parent")
        await runtime.handle(CodexAppServerNotification(method: "serverRequest/resolved", params: .object([
            "threadId": .string("parent"), "requestId": .int(7)
        ])))
        await runtime.finishAttachedEventStreams(sessionID: "parent")
        sink.finish()
        var counts: [Int] = []
        for await event in stream {
            if case .sessionContext(let context, _) = event {
                counts += context.subagents.filter { $0.id == "subagent-review" }.compactMap(\.liveInputCount)
            }
        }
        XCTAssertEqual(counts, [1, 0])
        var summaries: [Int] = []
        for await event in events {
            if case .queues("claude", let queues) = event {
                summaries.append(queues["parent"]?.questions ?? 0)
                XCTAssertNil(queues["subagent-review"])
            }
        }
        XCTAssertEqual(summaries, [0, 1, 0])
    }

    func testUnopenedChildCloseAndRootCompletionHaveDifferentEffects() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1", token: "test")
        let (events, sink) = AsyncStream<MemberIndexUpdate>.makeStream()
        await runtime.setMemberIndexObserver { sink.yield($0) }
        await runtime.handle(CodexAppServerNotification(method: "item/completed", params: .object([
            "threadId": .string("parent"), "turnId": .string("t"), "item": .object([
                "id": .string("i"), "type": .string("subAgentActivity"),
                "agentThreadId": .string("worker"), "kind": .string("started")
            ])
        ])))
        for id in ["parent", "worker"] {
            await runtime.handle(CodexAppServerNotification(
                method: "thread/closed", params: .object(["threadId": .string(id)])
            ))
        }
        sink.finish()
        var values: [Int] = []
        let index = MemberAttentionIndex()
        for await event in events {
            guard case .activity = event else { continue }
            index.receive(event)
            values.append(index.slot(for: attentionSession())?.value.running ?? 0)
        }
        XCTAssertEqual(values, [1, 0])
    }

    func testReturningToMemberQueueWaitsForTheRealTicketAndRejectsForeignRuntime() {
        let indexed = UUID()
        let other = UUID()
        let queue = MemberQueueSummary(approvals: 2, firstTicket: indexed)
        XCTAssertNil(queue.visibleTicket(in: [other], selected: nil))
        XCTAssertEqual(queue.visibleTicket(in: [other, indexed], selected: nil), indexed)
        XCTAssertEqual(queue.visibleTicket(in: [other, indexed], selected: other), other)
        let app = makeIsolatedAppStore()
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore())
        let session = attentionSession()
        store.upsert(session)
        var different = attentionSession("claude")
        different.status = "running"
        store.applyLiveSessionIndexUpdate(different)
        XCTAssertEqual(store.sessionsByID[session.id]?.status, "completed")
    }

    func testAttentionRowLightAndDarkSamples() throws {
        let suite = "member-index-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let session = attentionSession()
        let index = MemberAttentionIndex()
        index.receive(.activity(.init(session), ["member": .init(status: .running)]))
        index.receive(.queues("codex", ["parent": .init(approvals: 2, questions: 1)]))
        for (label, appearance) in ["attention", "refresh"].flatMap({ name in
            [ColorScheme.light, .dark].map { (name, $0) }
        }) {
            if label == "refresh" { index.receive(.reset("codex")) }
            let row = SessionIndexRow(
                session: session, foregroundActivity: nil, isSelected: false, isPinned: false, isArchived: false,
                reminder: nil, isObserving: false, density: .compact, leadingSlot: .runtimeIcon,
                currentDate: { Date(timeIntervalSince1970: 60) }, memberSlot: index.presentationSlot(for: session)
            )
            .padding(12)
            .frame(width: 390)
            .background(theme.tokens(for: appearance).conversationCanvasBackground)
            .environmentObject(theme)
            .environment(\.colorScheme, appearance)
            let renderer = ImageRenderer(content: row)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertGreaterThan(image.size.height, 60)
            let sample = XCTAttachment(image: image)
            sample.name = "progress-\(label)-\(appearance == .dark ? "dark" : "light")"
            sample.lifetime = .keepAlways
            add(sample)
        }
    }

    func testPrepareRelatedSessionSurvivesParentHistoryRefreshWithoutFlickeringToLocalDetails() async throws {
        let project = makeProject(id: "project-subagent-refresh")
        let parent = makeSession(id: "main", projectID: project.id, title: "Main", status: "completed", source: "codex")
        var child = makeSession(
            id: "worker", projectID: project.id, title: "Release delta review",
            status: "completed", source: "codex"
        )
        child.parentThreadID = parent.id
        let app = makeIsolatedAppStore()
        app.token = "test-token"
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [parent],
            sessionHandler: { id, _ in
                if id == parent.id { return try makeSessionResponse(session: parent, recentOutput: nil) }
                return try makeSessionResponse(session: child, recentOutput: nil)
            },
            messagesResult: []
        )
        let store = SessionStore(
            appStore: app,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() }
        )
        await store.refreshAll(autoAttach: false)
        await store.selectSession(parent)

        // Simulate a subagent populated by asynchronous history item enrichment or an earlier page.
        var enrichedMember = SessionContextSubagent(
            id: child.id, parentThreadID: parent.id,
            status: "completed", agentPath: "/root/release_delta_review"
        )
        enrichedMember.isHistory = true
        enrichedMember.historyPosition = MemberHistoryPosition(page: 0, turn: 2, offset: 1)
        var enrichedDelta = SessionContextSnapshot(sessionID: parent.id, subagents: [enrichedMember])
        enrichedDelta.progressChanges = [
            TurnProgressUpdate(turnID: "turn-enriched", members: [enrichedMember], isHistory: true)
        ]
        store.contextStore.upsert(enrichedDelta, fallbackSessionID: parent.id)

        var selected = enrichedMember
        selected.displayedTurn = "turn-enriched"
        XCTAssertTrue(store.contextStore.ownsDisplayedTurn(selected, parent: parent.id))
        XCTAssertFalse(store.contextStore.isDisplayedTurnSuperseded(selected, parent: parent.id))
        XCTAssertFalse(store.usesLocalMemberDetails(selected, parent: parent.id))

        // Refreshing parent first-page history without this member (still awaiting enrichment / on earlier page)
        // must not wipe ownership or flip usesLocalMemberDetails to true and abort prepareRelatedSession.
        let opened = await store.prepareRelatedSession(selected, parentSessionID: parent.id)
        XCTAssertEqual(opened?.id, child.id)
        XCTAssertFalse(store.usesLocalMemberDetails(selected, parent: parent.id))
        XCTAssertTrue(store.contextStore.ownsDisplayedTurn(selected, parent: parent.id))

        // Re-ingesting the same turn from background enrichment keeps ownership stable.
        store.contextStore.upsert(enrichedDelta, fallbackSessionID: parent.id)
        XCTAssertFalse(store.contextStore.isDisplayedTurnSuperseded(selected, parent: parent.id))
        XCTAssertFalse(store.usesLocalMemberDetails(selected, parent: parent.id))

        // Connection retirement invalidates live ownership (for live questions) without falsely marking
        // the viewed turn as a superseded prior run.
        store.contextStore.clearLiveApprovals(parent: parent.id)
        XCTAssertFalse(store.contextStore.ownsDisplayedTurn(selected, parent: parent.id))
        XCTAssertFalse(store.contextStore.isDisplayedTurnSuperseded(selected, parent: parent.id))
        XCTAssertFalse(store.usesLocalMemberDetails(selected, parent: parent.id))

        // Only a newer turn taking ownership marks the older displayedTurn as superseded.
        var newerMember = enrichedMember
        newerMember.historyPosition = MemberHistoryPosition(page: 0, turn: 5, offset: 0)
        var newerDelta = SessionContextSnapshot(sessionID: parent.id, subagents: [newerMember])
        newerDelta.progressChanges = [
            TurnProgressUpdate(turnID: "turn-newer", members: [newerMember], isHistory: true)
        ]
        store.contextStore.upsert(newerDelta, fallbackSessionID: parent.id)
        XCTAssertTrue(store.contextStore.isDisplayedTurnSuperseded(selected, parent: parent.id))
        XCTAssertTrue(store.usesLocalMemberDetails(selected, parent: parent.id))
    }

    func testQuietHistoryRefreshDoesNotBlacklistRetainedOwnerWhenOlderTurnReplaysFirst() throws {
        let store = store()
        func historyMember(status: String, turn: Int) -> SessionContextSubagent {
            var member = SessionContextSubagent(id: "worker", parentThreadID: scope.sessionID, status: status)
            member.isHistory = true
            member.historyPosition = MemberHistoryPosition(page: 0, turn: turn, offset: 0)
            return member
        }

        // Start with only turn-b known from history enrichment (turn-a has not been seen yet).
        let memberB = historyMember(status: "running", turn: 5)
        var initialB = SessionContextSnapshot(sessionID: scope.sessionID, subagents: [memberB])
        initialB.progressChanges = [.init(turnID: "turn-b", members: [memberB], isHistory: true)]
        store.upsert(initialB, fallbackSessionID: nil)
        XCTAssertTrue(store.turnProgress.owns("worker", turn: "turn-b", in: scope))

        // Quiet refresh clears turn-b's position and replays older turn-a before turn-b's enrichment arrives.
        let memberA = historyMember(status: "completed", turn: 1)
        var replayA = SessionContextSnapshot(sessionID: scope.sessionID, subagents: [memberA])
        replayA.progressChanges = [.init(turnID: "turn-a", members: [memberA], isHistory: true)]
        let preparedA = try XCTUnwrap(store.prepareHistory(replayA, parent: scope.sessionID, earlier: false))
        store.upsert(preparedA, fallbackSessionID: nil)
        XCTAssertTrue(store.turnProgress.owns("worker", turn: "turn-a", in: scope))

        // A subsequent live update for turn-b must NOT be blacklisted by provisional replay of turn-a.
        var liveB = SessionContextSubagent(id: "worker", parentThreadID: scope.sessionID, status: "running", startsExecution: true)
        liveB.liveInputCount = 1
        let liveChange = TurnProgressUpdate(turnID: "turn-b", members: [liveB], sequence: 20)
        XCTAssertTrue(store.turnProgress.mayUpdateDirectory("worker", change: liveChange, in: scope))
        var liveSnapshot = SessionContextSnapshot(sessionID: scope.sessionID, subagents: [liveB])
        liveSnapshot.progressChanges = [liveChange]
        store.upsert(liveSnapshot, fallbackSessionID: nil)

        XCTAssertTrue(store.turnProgress.owns("worker", turn: "turn-b", in: scope))
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.first?.status, "running")
        XCTAssertEqual(store.context(for: scope.sessionID)?.subagents.first?.liveInputCount, 1)
        XCTAssertEqual(store.turnProgress.slot(for: scope, turn: "turn-b")?.content.members.first?.status, .awaitingInput)

        // When turn-b already proved turn-a is earlier, a subsequent quiet refresh replaying turn-a first
        // keeps turn-b as owner without temporarily flipping ownership back to turn-a.
        store.clearLiveApprovals(parent: scope.sessionID)
        store.upsert(replayA, fallbackSessionID: nil)
        store.upsert(initialB, fallbackSessionID: nil)
        XCTAssertTrue(store.turnProgress.owns("worker", turn: "turn-b", in: scope))

        let secondReplayA = try XCTUnwrap(store.prepareHistory(replayA, parent: scope.sessionID, earlier: false))
        store.upsert(secondReplayA, fallbackSessionID: nil)
        XCTAssertTrue(store.turnProgress.owns("worker", turn: "turn-b", in: scope))
        XCTAssertFalse(store.turnProgress.isSuperseded("worker", turn: "turn-b", in: scope))
    }

    func testCompletedProgressCollapsesToCompactStripAndHumanizesCodexAgentPaths() throws {
        let darwin = SessionContextSubagent(
            id: "ci-1", parentThreadID: scope.sessionID,
            role: "default", status: "completed",
            agentPath: "/root/darwin_ci_check",
            assignment: "Check Darwin CI workflow failures"
        )
        let windows = SessionContextSubagent(
            id: "ci-2", parentThreadID: scope.sessionID,
            role: "worker", status: "completed",
            statusMessage: "Lifecycle cleanup race isolated",
            agentPath: "/root/windows_test_lifecycle"
        )
        let doctor = SessionContextSubagent(
            id: "ci-3", parentThreadID: scope.sessionID,
            nickname: "/root/doctor_check_failure",
            status: "completed",
            agentPath: "/root/doctor_check_failure"
        )
        let review = SessionContextSubagent(
            id: "ci-4", parentThreadID: scope.sessionID,
            status: "running",
            agentPath: "crew/review"
        )
        let rootOnly = SessionContextSubagent(
            id: "ci-5", parentThreadID: scope.sessionID,
            role: "explorer", status: "completed",
            agentPath: "/root"
        )
        let named = SessionContextSubagent(
            id: "ci-6", parentThreadID: scope.sessionID,
            nickname: "Noether", status: "completed",
            agentPath: "/root/ignored_path"
        )

        XCTAssertEqual(darwin.displayName, "Darwin CI check")
        XCTAssertEqual(darwin.agentPath, "/root/darwin_ci_check")
        XCTAssertEqual(windows.displayName, "Windows test lifecycle")
        XCTAssertEqual(doctor.displayName, "Doctor check failure")
        XCTAssertEqual(review.displayName, "Review")
        XCTAssertEqual(rootOnly.displayName, "explorer")
        XCTAssertEqual(named.displayName, "Noether")

        let store = store()
        apply(.init(turnID: "done", members: [darwin, windows, doctor]), to: store)
        let doneSlot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "done"))
        XCTAssertTrue(doneSlot.content.isAllCompleted)
        XCTAssertFalse(doneSlot.content.defaultExpanded)

        let partialPlan = TurnPlanSnapshot(steps: [.init(title: "Done", status: "completed")], isCompleteList: false)
        apply(.init(turnID: "partial-plan", plan: partialPlan, members: [darwin]), to: store)
        let partialPlanSlot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "partial-plan"))
        XCTAssertFalse(partialPlanSlot.content.isAllCompleted)

        let frozenTeam = TurnPlanSnapshot(steps: [], isCompleteList: false)
        apply(.init(turnID: "frozen-team", harnessReplacement: true, team: frozenTeam), to: store)
        let frozenTeamSlot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "frozen-team"))
        XCTAssertFalse(frozenTeamSlot.content.isAllCompleted)
        XCTAssertEqual(doneSlot.content.summary, L10n.plural("ui.turn_progress_subtasks_completed", count: 3))
        XCTAssertFalse(doneSlot.content.summary.contains(L10n.format("ui.turn_progress_loaded_members", 3)))
        XCTAssertFalse(try XCTUnwrap(doneSlot.content.members.first).needsStatusPill)
        XCTAssertEqual(doneSlot.content.members[0].primaryDetail(skippingAssignment: false), "Check Darwin CI workflow failures")
        XCTAssertNil(doneSlot.content.members[0].primaryDetail(skippingAssignment: true))
        XCTAssertEqual(doneSlot.content.members[1].primaryDetail(skippingAssignment: false), "Lifecycle cleanup race isolated")

        var runningWorker = windows
        runningWorker.status = "running"
        runningWorker.statusMessage = "Inspecting Windows lifecycle tests"
        apply(.init(turnID: "active", members: [runningWorker, darwin, doctor]), to: store)
        let activeSlot = try XCTUnwrap(store.turnProgress.slot(for: scope, turn: "active"))
        XCTAssertFalse(activeSlot.content.isAllCompleted)
        XCTAssertTrue(try XCTUnwrap(activeSlot.content.members.first).needsStatusPill)
        XCTAssertFalse(activeSlot.content.summary.contains(L10n.format("ui.turn_progress_loaded_members", 3)))

        let suite = "progress-scheme-a-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)

        func render(_ slot: TurnProgressSlot, scheme: ColorScheme) throws -> UIImage {
            let view = ConversationTurnProgressCard(slot: slot, canNavigate: true)
                .padding(16)
                .frame(width: 390)
                .background(theme.tokens(for: scheme).conversationCanvasBackground)
                .environmentObject(theme)
                .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            return try XCTUnwrap(renderer.uiImage)
        }

        let collapsedLight = try render(doneSlot, scheme: .light)
        let collapsedDark = try render(doneSlot, scheme: .dark)
        XCTAssertLessThan(collapsedLight.size.height, 96)

        doneSlot.disclosure.expansionOverride = true
        let expandedLight = try render(doneSlot, scheme: .light)
        let expandedDark = try render(doneSlot, scheme: .dark)
        XCTAssertGreaterThan(expandedLight.size.height, collapsedLight.size.height + 120)

        let activeFoldedLight = try render(activeSlot, scheme: .light)
        let activeFoldedDark = try render(activeSlot, scheme: .dark)
        XCTAssertGreaterThan(activeFoldedLight.size.height, 140)

        activeSlot.disclosure.expansionOverride = true
        activeSlot.disclosure.showsCompletedMembers = true
        let activeExpandedLight = try render(activeSlot, scheme: .light)
        XCTAssertGreaterThan(activeExpandedLight.size.height, activeFoldedLight.size.height + 70)

        let attachments: [(String, UIImage)] = [
            ("scheme-a-completed-collapsed-light", collapsedLight),
            ("scheme-a-completed-collapsed-dark", collapsedDark),
            ("scheme-a-completed-expanded-light", expandedLight),
            ("scheme-a-completed-expanded-dark", expandedDark),
            ("scheme-a-active-folded-light", activeFoldedLight),
            ("scheme-a-active-folded-dark", activeFoldedDark),
            ("scheme-a-active-expanded-light", activeExpandedLight)
        ]
        for (name, image) in attachments {
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
