import XCTest
@testable import MimiRemote

final class ConversationTimelineProviderPresentationTests: XCTestCase {
    func testActiveTurnCollapsesProcessByDefaultUntilManuallyExpanded() throws {
        var read = makeActivity(id: "read", turnID: "turn", category: .runCommand, title: "读取")
        read.turnLifecycle = .inProgress
        var commentary = makeMessage(id: "commentary", turnID: "turn", role: .assistant, kind: .commentary, content: "正在核对配置")
        commentary.turnLifecycle = .inProgress
        var final = makeMessage(id: "final", turnID: "turn", role: .assistant, kind: .message, content: "完成说明")
        final.turnLifecycle = .inProgress
        for provider in [ConversationTimelineProvider.codex, .claude] {
            let cache = ConversationTimelineItemCache()
            let running = cache.snapshot(from: [read, commentary, final], provider: provider, activeTurn: .init(id: "turn"))
            XCTAssertEqual(running.rows.count, 3)
            XCTAssertFalse(try group(in: running.rows[0]).isExpanded, "进行中轮次的过程步骤一律默认收起")
            XCTAssertEqual(try message(in: running.rows[1]).id, commentary.id, "阶段性文字汇报保持直接展示")
            XCTAssertEqual(try message(in: running.rows[2]).id, final.id)

            // 用户手动展开后，即使收到新流式步骤或本轮结束也不重置展开态。
            let expanded = cache.snapshot(
                from: [read, commentary, final],
                provider: provider,
                expandedProcessMessageIDs: [read.id],
                activeTurn: .init(id: "turn")
            )
            XCTAssertTrue(try group(in: expanded.rows[0]).isExpanded)
            XCTAssertEqual(try activity(in: expanded.rows[1]).id, read.id)
            let finished = cache.snapshot(
                from: [read, commentary, final],
                provider: provider,
                expandedProcessMessageIDs: [read.id]
            )
            XCTAssertTrue(try group(in: finished.rows[0]).isExpanded)
            XCTAssertTrue(finished.changes.contains(.live))
        }
    }

    func testExplicitCompletionKeepsProcessCollapsedAndUpdatesLifecycle() throws {
        var process = makeActivity(id: "read", turnID: "turn", category: .toolCall, title: "读取")
        process.turnLifecycle = .inProgress
        let cache = ConversationTimelineItemCache()
        let running = cache.snapshot(from: [process], activeTurn: .init(id: "turn"))
        XCTAssertFalse(try group(in: running.rows[0]).isExpanded)
        XCTAssertEqual(try group(in: running.rows[0]).lifecycle, .inProgress)
        process.turnLifecycle = .completed
        let finished = cache.snapshot(from: [process], activeTurn: .init(id: "turn"))
        XCTAssertFalse(try group(in: finished.rows[0]).isExpanded)
        XCTAssertEqual(try group(in: finished.rows[0]).lifecycle, .completed)
    }

    func testActiveTurnCollapsesBothOldAndCurrentUserTurnByDefault() throws {
        var old = makeActivity(id: "old", turnID: "old", category: .toolCall, title: "旧过程")
        old.turnLifecycle = .inProgress
        var user = makeMessage(id: "user", turnID: "new", role: .user, kind: .message, content: "继续")
        user.turnLifecycle = nil
        var current = makeActivity(id: "new", turnID: "new", category: .toolCall, title: "新过程")
        current.turnLifecycle = .inProgress
        let rows = ConversationTimelineItemBuilder.items(from: [old, user, current], activeTurn: .init(id: "new"))
        XCTAssertFalse(try group(in: rows[0]).isExpanded)
        XCTAssertFalse(try group(in: rows[2]).isExpanded)
        let manual = ConversationTimelineItemBuilder.items(
            from: [old, user, current],
            expandedProcessMessageIDs: [current.id],
            activeTurn: .init(id: "new")
        )
        XCTAssertFalse(try group(in: manual[0]).isExpanded)
        XCTAssertTrue(try group(in: manual[2]).isExpanded)
        let sending = ConversationTimelineItemBuilder.items(from: [old, user], activeTurn: .init(id: nil))
        XCTAssertFalse(try group(in: sending[0]).isExpanded)
    }

    func testManualExpansionSurvivesLiveUpdatesAndDetailedMode() throws {
        var first = makeActivity(id: "first", turnID: "turn", category: .thinking, title: "思考")
        first.turnLifecycle = .inProgress
        var next = makeActivity(id: "next", turnID: "turn", category: .toolCall, title: "读取")
        next.turnLifecycle = .inProgress
        let cache = ConversationTimelineItemCache()
        let initial = cache.snapshot(from: [first], activeTurn: .init(id: "turn"))
        XCTAssertFalse(try group(in: initial.rows[0]).isExpanded)
        let manuallyOpened = cache.snapshot(
            from: [first],
            expandedProcessMessageIDs: [first.id],
            activeTurn: .init(id: "turn")
        )
        XCTAssertTrue(try group(in: manuallyOpened.rows[0]).isExpanded)
        XCTAssertTrue(manuallyOpened.changes.contains(.presentation))
        // 流式追加新过程步骤后，手动展开态不被重置。
        let streamed = cache.snapshot(
            from: [first, next],
            expandedProcessMessageIDs: [first.id],
            activeTurn: .init(id: "turn")
        )
        XCTAssertTrue(try group(in: streamed.rows[0]).isExpanded)
        XCTAssertEqual(streamed.rows.count, 3)
        let detailed = cache.snapshot(
            from: [first, next],
            showsDetailedTranscript: true,
            activeTurn: .init(id: "turn")
        )
        XCTAssertTrue(try group(in: detailed.rows[0]).isExpanded)
        let restored = cache.snapshot(from: [first, next], activeTurn: .init(id: "turn"))
        XCTAssertFalse(try group(in: restored.rows[0]).isExpanded)
        let manuallyReopened = cache.snapshot(from: [first, next], expandedProcessMessageIDs: [first.id])
        XCTAssertTrue(try group(in: manuallyReopened.rows[0]).isExpanded, "手动展开后完成仍保持展开")
    }

    func testWaitingInteractionsAndErrorsRemainVisibleWhileProcessStaysCollapsed() throws {
        var process = makeActivity(id: "read", turnID: "turn", category: .toolCall, title: "读取")
        process.turnLifecycle = .inProgress
        for kind in [MessageKind.approval, .userInput, .error] {
            var prompt = makeMessage(id: "prompt", turnID: "turn", role: .system, kind: kind, content: "需要你处理")
            prompt.turnLifecycle = nil
            let active = ConversationTimelineItemBuilder.items(from: [process, prompt], activeTurn: .init(id: "turn"))
            XCTAssertFalse(try group(in: active[0]).isExpanded)
            XCTAssertEqual(try message(in: XCTUnwrap(active.last)).id, prompt.id)
            let finished = ConversationTimelineItemBuilder.items(from: [process, prompt])
            XCTAssertEqual(try message(in: XCTUnwrap(finished.last)).id, prompt.id)
        }
        for lifecycle in [ConversationTurnLifecycle.failed, .interrupted] {
            process.turnLifecycle = lifecycle
            let rows = ConversationTimelineItemBuilder.items(from: [process], activeTurn: .init(id: "turn"))
            XCTAssertEqual(try group(in: rows[0]).lifecycle, lifecycle)
            XCTAssertFalse(try group(in: rows[0]).isExpanded)
        }
    }

    func testLegacyActiveProcessStaysCollapsedByDefaultWhileFinalTextArrives() throws {
        var process = makeActivity(id: "legacy", turnID: "", category: .toolCall, title: "读取")
        process.turnID = nil
        process.turnLifecycle = nil
        var final = makeMessage(id: "final", turnID: "", role: .assistant, kind: .message, content: "答复")
        final.turnID = nil
        final.turnLifecycle = nil
        let active = ConversationTimelineItemBuilder.items(from: [process, final], activeTurn: .init(id: nil))
        XCTAssertFalse(try group(in: active[0]).isExpanded)
        XCTAssertEqual(try message(in: active[1]).id, final.id)
        let finished = ConversationTimelineItemBuilder.items(from: [process, final])
        XCTAssertFalse(try group(in: finished[0]).isExpanded)
    }

    func testKnownActiveTurnKeepsMissingMessageTurnIDCollapsedUnlessManuallyExpanded() throws {
        var old = makeActivity(id: "old", turnID: "", category: .toolCall, title: "旧过程")
        old.turnID = nil
        old.turnLifecycle = nil
        var user = makeMessage(id: "user", turnID: "turn", role: .user, kind: .message, content: "继续")
        user.turnLifecycle = nil
        var process = makeActivity(id: "current", turnID: "", category: .toolCall, title: "读取")
        process.turnID = nil
        process.turnLifecycle = nil
        var final = makeMessage(id: "final", turnID: "turn", role: .assistant, kind: .message, content: "答复")
        final.turnLifecycle = .inProgress
        for provider in [ConversationTimelineProvider.codex, .claude] {
            let cache = ConversationTimelineItemCache()
            let messages = [old, user, process, final]
            let active = cache.snapshot(from: messages, provider: provider, activeTurn: .init(id: "turn"))
            XCTAssertFalse(try group(in: active.rows[0]).isExpanded)
            XCTAssertFalse(try group(in: active.rows[2]).isExpanded)
            XCTAssertEqual(try message(in: active.rows[3]).id, final.id)
            let manual = cache.snapshot(from: messages, provider: provider,
                                        expandedProcessMessageIDs: [process.id], activeTurn: .init(id: "turn"))
            XCTAssertTrue(try group(in: manual.rows[2]).isExpanded)
            let finished = cache.snapshot(from: messages, provider: provider)
            XCTAssertFalse(try group(in: finished.rows[2]).isExpanded)
        }
    }

    func testScrollInteractionFreezesUpdatesAndPreservesManualExpansion() throws {
        var process = makeActivity(id: "read", turnID: "turn", category: .toolCall, title: "读取")
        process.turnLifecycle = .inProgress
        let cache = ConversationTimelineItemCache()
        let running = cache.snapshot(
            from: [process],
            expandedProcessMessageIDs: [process.id],
            activeTurn: .init(id: "turn")
        )
        let frozen = cache.snapshot(
            from: [process],
            expandedProcessMessageIDs: [process.id],
            activeTurn: .init(id: "turn"),
            suspendingUpdates: true
        )
        XCTAssertEqual(frozen.revision, running.revision)
        XCTAssertTrue(try group(in: frozen.rows[0]).isExpanded)
        let finishing = cache.snapshot(from: [process], suspendingUpdates: true)
        XCTAssertEqual(finishing.revision, running.revision)
        XCTAssertEqual(finishing.rowIDs, running.rowIDs)
        XCTAssertTrue(try group(in: finishing.rows[0]).isExpanded, "滚动期间不能突然删除过程子行")
        let finished = cache.snapshot(from: [process])
        XCTAssertFalse(try group(in: finished.rows[0]).isExpanded)
        let pinned = cache.snapshot(from: [process], expandedProcessMessageIDs: [process.id], activeTurn: .init(id: "turn"))
        let pinnedFinished = cache.snapshot(from: [process], expandedProcessMessageIDs: [process.id])
        XCTAssertEqual(pinned.rows, pinnedFinished.rows)
    }

    func testStreamingUpdateRebuildsOnlyLatestUserTurn() throws {
        let oldUser = makeMessage(id: "old-user", turnID: "old", role: .user, kind: .message, content: "旧问题")
        let oldAnswer = makeMessage(id: "old-answer", turnID: "old", role: .assistant, kind: .message, content: "旧回答")
        let currentUser = makeMessage(id: "current-user", turnID: "current", role: .user, kind: .message, content: "新问题")
        var streaming = makeMessage(id: "streaming", turnID: "current", role: .assistant, kind: .message, content: "第一段")
        let cache = ConversationTimelineItemCache()

        let initial = cache.snapshot(from: [oldUser, oldAnswer, currentUser, streaming])
        XCTAssertEqual(initial.projectionMode, .full)
        XCTAssertEqual(initial.projectedMessageCount, 4)

        streaming.content = "第一段和第二段"
        let updated = cache.snapshot(from: [oldUser, oldAnswer, currentUser, streaming])

        XCTAssertEqual(updated.projectionMode, .tail)
        XCTAssertEqual(updated.projectedMessageCount, 2)
        XCTAssertEqual(try message(in: updated.rows[0]).id, oldUser.id)
        XCTAssertEqual(try message(in: updated.rows[1]).id, oldAnswer.id)
        XCTAssertEqual(try message(in: updated.rows[3]).content, "第一段和第二段")
    }

    func testStreamingTextGrowthWaitsForScrollInteraction() throws {
        var streaming = makeMessage(
            id: "streaming",
            turnID: "current",
            role: .assistant,
            kind: .message,
            content: "短回答"
        )
        let cache = ConversationTimelineItemCache()
        let initial = cache.snapshot(from: [streaming])

        streaming.content = "增长后会换行并改变行高的长回答"
        let duringScroll = cache.snapshot(from: [streaming], suspendingUpdates: true)

        XCTAssertEqual(duringScroll.revision, initial.revision)
        XCTAssertEqual(try message(in: duringScroll.rows[0]).content, "短回答")
        XCTAssertEqual(duringScroll.projectionMode, initial.projectionMode)

        let afterScroll = cache.snapshot(from: [streaming])
        XCTAssertGreaterThan(afterScroll.revision, initial.revision)
        XCTAssertEqual(try message(in: afterScroll.rows[0]).content, streaming.content)
    }

    func testSteerAndLaterFailureRebuildEarlierProcessGroupInSameTurn() throws {
        var user = makeMessage(id: "user", turnID: "turn", role: .user, kind: .message, content: "Start")
        user.turnLifecycle = nil
        var process = makeActivity(id: "process", turnID: "turn", category: .toolCall, title: "Working")
        process.turnLifecycle = .inProgress
        var steer = makeMessage(id: "steer", turnID: "turn", role: .user, kind: .message, content: "Continue")
        steer.turnLifecycle = nil
        steer.userDelivery = .guided
        var reply = makeMessage(id: "reply", turnID: "turn", role: .assistant, kind: .message, content: "Result")
        reply.sendStatus = .sending
        reply.turnLifecycle = .inProgress
        let activeTurn = ConversationTimelineActiveTurn(id: "turn")
        let cache = ConversationTimelineItemCache()
        let initial = cache.snapshot(from: [user, process], activeTurn: activeTurn)
        XCTAssertFalse(try group(in: initial.rows[1]).isExpanded)

        let guided = cache.snapshot(from: [user, process, steer], activeTurn: activeTurn)
        XCTAssertFalse(try group(in: guided.rows[1]).isExpanded)
        XCTAssertEqual(guided.rows, ConversationTimelineItemBuilder.items(from: [user, process, steer], activeTurn: activeTurn))

        _ = cache.snapshot(from: [user, process, steer, reply], activeTurn: activeTurn)
        reply.sendStatus = .failed
        let messages = [user, process, steer, reply]
        let failed = cache.snapshot(from: messages, activeTurn: activeTurn)
        XCTAssertEqual(try group(in: failed.rows[1]).lifecycle, .failed)
        XCTAssertEqual(failed.rows, ConversationTimelineItemBuilder.items(from: messages, activeTurn: activeTurn))
    }

    func testScrollingDefersConcurrentHistoryStructureAndExpansionChange() throws {
        let scope = ScopedSessionID(profileID: "profile", sessionID: "session")
        var user = makeMessage(id: "user", turnID: "current", role: .user, kind: .message, content: "继续")
        user.turnLifecycle = nil
        var process = makeActivity(id: "process", turnID: "current", category: .toolCall, title: "处理中")
        process.turnLifecycle = .inProgress
        let earlier = makeActivity(id: "earlier", turnID: "old", category: .thinking, title: "历史过程")
        var initialVersions = ConversationTimelineSourceVersions(lifetime: 1)
        initialVersions.record(.live, revision: 1)
        let cache = ConversationTimelineItemCache()
        let initial = cache.snapshot(
            from: .init(scope: scope, messages: [user, process], versions: initialVersions),
            expandedProcessMessageIDs: [process.id],
            activeTurn: .init(id: "current")
        )
        XCTAssertTrue(try group(in: initial.rows[1]).isExpanded)

        var combinedVersions = initialVersions
        combinedVersions.record(.historyEnrichment, revision: 2)
        combinedVersions.record(.live, revision: 3)
        process.turnLifecycle = .completed
        let duringScroll = cache.snapshot(
            from: .init(scope: scope, messages: [earlier, user, process], versions: combinedVersions),
            activeTurn: nil,
            suspendingUpdates: true
        )

        XCTAssertEqual(duringScroll.revision, initial.revision)
        XCTAssertEqual(duringScroll.rowIDs, initial.rowIDs)
        XCTAssertTrue(try group(in: duringScroll.rows[1]).isExpanded)
        XCTAssertFalse(duringScroll.rows.flatMap(\.anchorMessageIDs).contains(earlier.id))

        let afterScroll = cache.snapshot(
            from: .init(scope: scope, messages: [earlier, user, process], versions: combinedVersions),
            activeTurn: nil
        )
        XCTAssertTrue(afterScroll.rows.flatMap(\.anchorMessageIDs).contains(earlier.id))
        XCTAssertFalse(try group(in: afterScroll.rows[2]).isExpanded)
        XCTAssertTrue(afterScroll.changes.contains(.historyEnrichment))
    }

    func testDefaultProvidersCollapseProcessAndKeepCommentaryFinalAndFileEntry() throws {
        let narrative = makeMessage(id: "progress", turnID: "turn", role: .assistant, kind: .commentary, content: "检查中")
        let read = makeActivity(id: "read", turnID: "turn", category: .runCommand, title: "读取", commandKind: .exploration)
        let edit = makeActivity(id: "edit", turnID: "turn", category: .editFile, title: "修改", content: "full patch")
        let final = makeMessage(id: "final", turnID: "turn", role: .assistant, kind: .message, content: "完成")
        for provider in [ConversationTimelineProvider.codex, .claude] {
            let rows = ConversationTimelineItemBuilder.items(from: [narrative, read, edit, final], provider: provider)
            XCTAssertEqual(rows.count, 4)
            XCTAssertEqual(try message(in: rows[0]).id, narrative.id, "阶段性文字汇报直接留在主时间线")
            let process = try group(in: rows[1])
            XCTAssertEqual(process.messages.map(\.id), [read.id, edit.id])
            XCTAssertFalse(process.isExpanded)
            XCTAssertEqual(try message(in: rows[2]).id, final.id)
            guard case .fileChanges(let files) = rows[3] else { return XCTFail("需要单一文件结果入口") }
            XCTAssertEqual(files.messageIDs, [edit.id])
            XCTAssertEqual(files.firstActivityID, ConversationTimelineItem.activityID(for: edit))
        }
    }

    func testGeneratedPlanStaysReadableAfterTurnCompletesAndHistoryReloads() throws {
        var read = makeActivity(id: "read", turnID: "turn", category: .runCommand, title: "读取")
        read.turnLifecycle = .inProgress
        let body = "## 会话历史加载与提示优化\n\n1. 先加载首屏。\n2. 显示明确提示。"
        var plan = makeMessage(id: "plan", turnID: "turn", role: .system, kind: .plan, content: body)
        plan.itemID = "plan-item"
        plan.activityPayload = ConversationActivityPayload(category: .plan, displayTitle: "计划", subtitle: body)
        plan.turnLifecycle = .inProgress

        for provider in [ConversationTimelineProvider.codex, .claude] {
            let cache = ConversationTimelineItemCache()
            let live = cache.snapshot(from: [read, plan], provider: provider, activeTurn: .init(id: "turn"))
            XCTAssertFalse(try group(in: live.rows[0]).isExpanded)
            XCTAssertEqual(try message(in: live.rows[1]).content, body)

            var completedRead = read
            completedRead.turnLifecycle = .completed
            var completedPlan = plan
            completedPlan.turnLifecycle = .completed
            let completed = cache.snapshot(from: [completedRead, completedPlan], provider: provider)
            XCTAssertFalse(try group(in: completed.rows[0]).isExpanded)
            XCTAssertEqual(try message(in: completed.rows[1]).content, body)

            let reloaded = ConversationTimelineItemBuilder.items(from: [completedRead, completedPlan], provider: provider)
            XCTAssertEqual(try message(in: reloaded[1]).content, body)
        }
    }

    func testTurnPlanUpdateRemainsInsideProcess() throws {
        let read = makeActivity(id: "read", turnID: "turn", category: .runCommand, title: "读取")
        var checklist = makeMessage(id: "steps", turnID: "turn", role: .system, kind: .plan, content: "→ 读取\n· 验证")
        checklist.itemID = "turn-plan"

        let rows = ConversationTimelineItemBuilder.items(from: [read, checklist])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(try group(in: rows[0]).messages.map(\.id), [read.id, checklist.id])
    }

    func testCommentaryRemainsVisibleBetweenCollapsedAndExpandedProcessGroups() throws {
        let first = makeActivity(id: "read", turnID: "turn", category: .runCommand, title: "读取", commandKind: .exploration)
        let progress = makeMessage(id: "progress", turnID: "turn", role: .assistant, kind: .commentary, content: "继续")
        let second = makeActivity(id: "search", turnID: "turn", category: .runCommand, title: "搜索", commandKind: .exploration)
        for provider in [ConversationTimelineProvider.codex, .claude] {
            let collapsed = ConversationTimelineItemBuilder.items(from: [first, progress, second], provider: provider)
            XCTAssertEqual(collapsed.count, 3)
            XCTAssertFalse(try group(in: collapsed[0]).isExpanded)
            XCTAssertEqual(try message(in: collapsed[1]).id, progress.id)
            XCTAssertFalse(try group(in: collapsed[2]).isExpanded)

            let expanded = ConversationTimelineItemBuilder.items(
                from: [first, progress, second],
                provider: provider,
                expandedProcessMessageIDs: [first.id, second.id]
            )
            XCTAssertEqual(expanded.count, 5)
            XCTAssertTrue(try group(in: expanded[0]).isExpanded)
            XCTAssertEqual(try activity(in: expanded[1]).id, first.id)
            XCTAssertEqual(try message(in: expanded[2]).id, progress.id)
            XCTAssertTrue(try group(in: expanded[3]).isExpanded)
            XCTAssertEqual(try activity(in: expanded[4]).id, second.id)
        }
    }

    func testDetailedModeRestoresManualExpansionAndPreservesEveryAnchor() throws {
        let first = makeActivity(id: "a", turnID: "a", category: .toolCall, title: "读取")
        let second = makeActivity(id: "b", turnID: "b", category: .toolCall, title: "搜索")
        let cache = ConversationTimelineItemCache()
        let manual = cache.snapshot(from: [first, second], expandedProcessMessageIDs: [first.id])
        let detailed = cache.snapshot(from: [first, second], showsDetailedTranscript: true, expandedProcessMessageIDs: [first.id])
        let restored = cache.snapshot(from: [first, second], expandedProcessMessageIDs: [first.id])
        XCTAssertEqual(manual.rows.count, 3)
        XCTAssertEqual(detailed.rows.count, 4)
        XCTAssertEqual(restored.rows, manual.rows)
        XCTAssertTrue(detailed.changes.contains(.presentation))
        XCTAssertTrue(restored.changes.contains(.historyReplacement))
        for snapshot in [manual, detailed, restored] {
            XCTAssertEqual(snapshot.rows.flatMap(\.anchorMessageIDs).sorted(by: { $0.uuidString < $1.uuidString }),
                           [first.id, second.id].sorted(by: { $0.uuidString < $1.uuidString }))
        }
    }

    func testProviderChangePreservesSharedDefaultHierarchy() {
        let read = makeActivity(id: "read", turnID: "turn", category: .runCommand, title: "读取")
        let cache = ConversationTimelineItemCache()
        let codex = cache.snapshot(from: [read], provider: .codex)
        let claude = cache.snapshot(from: [read], provider: .claude)
        XCTAssertEqual(codex.rows, claude.rows)
        XCTAssertTrue(claude.changes.contains(.historyReplacement))
    }

    func testManualExpansionSurvivesCompletionAndEarlierHistoryPrepend() throws {
        var original = makeActivity(id: "running", turnID: "turn", category: .toolCall, title: "执行")
        original.turnLifecycle = .inProgress
        let before = ConversationTimelineItemBuilder.items(from: [original], expandedProcessMessageIDs: [original.id])
        original.turnLifecycle = .completed
        let completed = ConversationTimelineItemBuilder.items(from: [original], expandedProcessMessageIDs: [original.id])
        XCTAssertEqual(before.map(\.id), completed.map(\.id))
        let earlier = makeActivity(id: "earlier", turnID: "turn", category: .thinking, title: "检查")
        let prepended = ConversationTimelineItemBuilder.items(from: [earlier, original], expandedProcessMessageIDs: [original.id])
        XCTAssertTrue(try group(in: prepended[0]).isExpanded)
        XCTAssertEqual(prepended.dropFirst().map(\.stableAnchorMessageID), [earlier.id, original.id])
    }

    func testUnknownTextAndPendingInteractionsStayOutsideProcess() throws {
        let first = makeActivity(id: "first", turnID: "same", category: .toolCall, title: "第一步")
        let pending = makeMessage(id: "approval", turnID: "same", role: .system, kind: .approval, content: "是否批准？")
        let second = makeActivity(id: "second", turnID: "same", category: .toolCall, title: "第二步")
        let unknown = makeMessage(id: "unknown", turnID: "same", role: .assistant, kind: .message, content: "不可猜测成过程")
        let input = makeMessage(id: "input", turnID: "same", role: .system, kind: .userInput, content: "请选择")
        let error = makeMessage(id: "error", turnID: "same", role: .system, kind: .error, content: "连接失败")
        let user = makeMessage(id: "user", turnID: "same", role: .user, kind: .message, content: "继续")
        let third = makeActivity(id: "third", turnID: "same", category: .thinking, title: "继续检查")
        let rows = ConversationTimelineItemBuilder.items(from: [first, pending, second, unknown, input, error, user, third])
        XCTAssertEqual(rows.count, 8)
        XCTAssertEqual(try group(in: rows[0]).messages.map(\.id), [first.id])
        XCTAssertEqual(try group(in: rows[2]).messages.map(\.id), [second.id])
        for (index, expected) in [(1, pending), (3, unknown), (4, input), (5, error), (6, user)] {
            XCTAssertEqual(try message(in: rows[index]).id, expected.id)
        }
        XCTAssertEqual(try group(in: rows[7]).messages.map(\.id), [third.id])
    }

    func testResolvedApprovalJoinsProcessInsteadOfStayingAsPendingCard() throws {
        // #750：远端清理审批请求后正文改写为「审批已解决：…」，不能继续当成待处理交互留在主时间线。
        let command = makeActivity(id: "command", turnID: "same", category: .runCommand, title: "运行命令")
        let resolved = makeMessage(
            id: "approval",
            turnID: "same",
            role: .system,
            kind: .approval,
            content: L10n.format("ui.approval_resolved_value", "Agent 请求执行命令")
        )
        let rows = ConversationTimelineItemBuilder.items(from: [command, resolved])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(try group(in: rows[0]).messages.map(\.id), [command.id, resolved.id])
    }

    func testApprovalOutcomeRecognizesEveryWrittenPrefix() {
        func approval(_ content: String) -> ConversationMessage {
            makeMessage(id: UUID().uuidString, turnID: "turn", role: .system, kind: .approval, content: content)
        }
        let pending = L10n.format(
            "ui.awaiting_approval_value_value",
            "运行 curl",
            L10n.format("ui.risk_value", ApprovalRiskText.localized("high"))
        )
        XCTAssertEqual(approval(pending).approvalOutcome, .pending)
        XCTAssertEqual(approval(L10n.format("ui.approval_resolved_value", "运行 curl")).approvalOutcome, .resolved)
        XCTAssertEqual(approval(L10n.text("ui.approval_resolved")).approvalOutcome, .resolved)
        XCTAssertEqual(approval("\(L10n.text("ui.approval_approved"))：运行 curl").approvalOutcome, .approved)
        XCTAssertEqual(approval("\(L10n.text("ui.approved"))：运行 curl").approvalOutcome, .approved)
        XCTAssertEqual(approval("\(L10n.text("ui.approval_rejected"))：运行 curl").approvalOutcome, .declined)
        XCTAssertEqual(approval("\(L10n.text("ui.rejected"))：运行 curl").approvalOutcome, .declined)
        XCTAssertNil(
            makeMessage(id: "input", turnID: "turn", role: .system, kind: .userInput, content: "请选择").approvalOutcome
        )
    }

    @MainActor
    func testApprovalResolvedInChineseStaysResolvedAfterSwitchingToEnglish() throws {
        // #750 评审：App 可以运行时切语言，已写入的正文仍是中文；结果不能按当前语言重新推断。
        let defaults = UserDefaults.standard
        let previousLanguage = defaults.string(forKey: AppLanguage.preferenceKey)
        defer {
            if let previousLanguage {
                defaults.set(previousLanguage, forKey: AppLanguage.preferenceKey)
            } else {
                defaults.removeObject(forKey: AppLanguage.preferenceKey)
            }
        }
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.preferenceKey)
        let store = ConversationStore()
        let sessionID = "sess_language_switch"
        let metadata = AgentEventMetadata(
            seq: nil, sessionID: sessionID, turnID: "turn", itemID: "approval",
            messageID: nil, clientMessageID: nil, revision: nil, createdAt: nil
        )
        store.appendSystem(
            L10n.format("ui.awaiting_approval_value_value", "运行 curl", L10n.format("ui.risk_value", "高")),
            sessionID: sessionID,
            kind: .approval,
            metadata: metadata
        )
        store.resolveLatestPendingApproval(sessionID: sessionID)

        defaults.set(AppLanguage.english.rawValue, forKey: AppLanguage.preferenceKey)
        let resolved = try XCTUnwrap(store.messages(for: sessionID).last)
        XCTAssertEqual(resolved.content, "审批已解决：运行 curl")
        XCTAssertEqual(resolved.approvalState, .resolved)
        XCTAssertEqual(resolved.approvalOutcome, .resolved)
        let command = makeActivity(id: "command", turnID: "turn", category: .runCommand, title: "Run command")
        let rows = ConversationTimelineItemBuilder.items(from: [command, resolved])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(try group(in: rows[0]).messages.map(\.id), [command.id, resolved.id])
    }

    func testApprovalTextWithoutStoredStateIsRecognizedInEverySupportedLanguage() {
        // 历史回放等没有记录结果的消息，按全部已支持语言识别，不随当前界面语言变化。
        for language in [AppLanguage.simplifiedChinese, .english] {
            let resolved = L10n.formatTemplate(
                L10n.text("ui.approval_resolved_value", language: language),
                arguments: ["curl"]
            )
            let approved = "\(L10n.text("ui.approval_approved", language: language)): curl"
            let declined = "\(L10n.text("ui.approval_rejected", language: language)): curl"
            XCTAssertEqual(ConversationApprovalOutcome.classify(resolved), .resolved, language.rawValue)
            XCTAssertEqual(ConversationApprovalOutcome.classify(approved), .approved, language.rawValue)
            XCTAssertEqual(ConversationApprovalOutcome.classify(declined), .declined, language.rawValue)
            let pending = L10n.formatTemplate(
                L10n.text("ui.awaiting_approval_value_value", language: language),
                arguments: [
                    "curl",
                    L10n.formatTemplate(L10n.text("ui.risk_value", language: language), arguments: ["high"])
                ]
            )
            XCTAssertEqual(ConversationApprovalOutcome.classify(pending), .pending, language.rawValue)
            XCTAssertEqual(ConversationApprovalOutcome.pendingTitle(from: pending), "curl", language.rawValue)
        }
    }

    func testApprovalRiskTextLocalizesKnownLevelsAndKeepsOthers() {
        XCTAssertEqual(ApprovalRiskText.localized("high"), L10n.text("ui.high"))
        XCTAssertEqual(ApprovalRiskText.localized(" HIGH "), L10n.text("ui.high"))
        XCTAssertEqual(ApprovalRiskText.localized("low"), L10n.text("ui.low"))
        XCTAssertEqual(ApprovalRiskText.localized("critical"), "critical")
        XCTAssertNotEqual(L10n.text("ui.high"), "high")
    }

    func testPlainAnswerHasNoEmptyProcessAndLegacyHistoryOnlyGroupsKnownSegments() throws {
        let answer = makeMessage(id: "answer", turnID: "", role: .assistant, kind: .message, content: "你好")
        XCTAssertEqual(ConversationTimelineItemBuilder.items(from: [answer]).count, 1)
        var progress = makeMessage(id: "progress", turnID: "", role: .assistant, kind: .commentary, content: "检查")
        var thought = makeActivity(id: "thought", turnID: "", category: .thinking, title: "思考")
        var command = makeActivity(id: "cmd", turnID: "", category: .runCommand, title: "命令")
        progress.turnID = nil
        thought.turnID = nil
        command.turnID = nil
        let user = makeMessage(id: "user", turnID: "", role: .user, kind: .message, content: "另一个问题")
        let rows = ConversationTimelineItemBuilder.items(from: [progress, thought, command, answer, user, thought])
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(try message(in: rows[0]).id, progress.id)
        XCTAssertEqual(try group(in: rows[1]).messages.count, 2)
        XCTAssertEqual(try group(in: rows[4]).messages.count, 1)
    }

    func testFileEntrySurvivesMissingFinalAndTargetsOnlyThisTurn() throws {
        let first = makeActivity(id: "edit-a", turnID: "a", category: .editFile, title: "修改 A")
        let user = makeMessage(id: "user", turnID: "b", role: .user, kind: .message, content: "下一轮")
        let second = makeActivity(id: "edit-b", turnID: "b", category: .editFile, title: "修改 B")
        let final = makeMessage(id: "final", turnID: "b", role: .assistant, kind: .message, content: "完成")
        let rows = ConversationTimelineItemBuilder.items(from: [first, user, second, final])
        let links = rows.compactMap { item -> ConversationFileChanges? in
            if case .fileChanges(let files) = item { return files }; return nil
        }
        XCTAssertEqual(links.map(\.messageIDs), [[first.id], [second.id]])
        let expanded = ConversationTimelineItemBuilder.items(from: [first, user, second, final], expandedProcessMessageIDs: Set(links[1].messageIDs))
        XCTAssertTrue(expanded.map(\.id).contains(links[1].firstActivityID))
        XCTAssertFalse(try group(in: expanded[0]).isExpanded)
    }

    func testTranscriptPreferenceIsTemporaryAndScopedToComputerAndSession() {
        let a = ScopedSessionID(profileID: "computer-a", sessionID: "same")
        let b = ScopedSessionID(profileID: "computer-b", sessionID: "same")
        var presentation = ConversationTranscriptPresentation()
        XCTAssertFalse(presentation.isEnabled(for: a))
        presentation.setEnabled(true, for: a)
        XCTAssertTrue(presentation.isEnabled(for: a))
        XCTAssertFalse(presentation.isEnabled(for: b))
        XCTAssertFalse(presentation.isEnabled(for: nil))
        presentation.reset()
        XCTAssertFalse(presentation.isEnabled(for: a))
    }

    func testLegacyFileEntryStaysBeforeFollowingKnownTurn() throws {
        var legacy = makeActivity(id: "legacy-edit", turnID: "", category: .editFile, title: "旧修改")
        legacy.turnID = nil
        let next = makeActivity(id: "next", turnID: "next", category: .runCommand, title: "下一轮")
        let rows = ConversationTimelineItemBuilder.items(from: [legacy, next])
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(try group(in: rows[0]).messages.map(\.id), [legacy.id])
        guard case .fileChanges(let files) = rows[1] else { return XCTFail("旧文件入口必须留在旧过程之后") }
        XCTAssertEqual(files.messageIDs, [legacy.id])
        XCTAssertEqual(try group(in: rows[2]).turnID, "next")
    }

    func testExpandedDetailUsesFullContentAndOldHistoryFallsBackToPreview() {
        let full = makeActivity(
            id: "full",
            turnID: "turn",
            category: .runCommand,
            title: "运行",
            content: "full stdout\nfull stderr",
            outputPreview: "short preview"
        )
        let payload = full.activityPayload
        let legacy = ConversationMessage(
            stableID: "legacy",
            turnID: "turn",
            role: .system,
            kind: .commandSummary,
            content: payload?.summaryText ?? "",
            sendStatus: .confirmed,
            activityPayload: payload
        )

        XCTAssertEqual(ConversationActivityPresentationText.fullDetail(for: full), "full stdout\nfull stderr")
        XCTAssertEqual(ConversationActivityPresentationText.fullDetail(for: legacy), "short preview")
        XCTAssertEqual(ConversationActivityPresentationText.compactPreview(for: full), "short preview")
    }

    func testReasoningSelectionUsesSummaryUntilExpandedThenReadsFullContent() {
        let reasoning = makeActivity(
            id: "reasoning",
            turnID: "turn",
            category: .thinking,
            title: "确认状态映射",
            content: "第一段完整推理。\n\n第二段完整推理。"
        )

        XCTAssertEqual(
            ConversationActivityPresentationText.reasoningText(for: reasoning, isExpanded: false),
            "确认状态映射"
        )
        XCTAssertEqual(
            ConversationActivityPresentationText.reasoningText(for: reasoning, isExpanded: true),
            "第一段完整推理。\n\n第二段完整推理。"
        )
    }

    func testReasoningPreviewShowsFirstThinkingLineInsteadOfGenericTitle() {
        let thinking = "I should read the guide first.\n\nThen search for duplicate issues."
        let payload = ConversationActivityPayload(
            category: .thinking,
            displayTitle: L10n.text("ui.reasoning_summary"),
            subtitle: thinking,
            status: "completed"
        )
        let claude = ConversationMessage(
            stableID: "claude-thinking",
            turnID: "turn",
            role: .system,
            kind: .reasoningSummary,
            content: thinking,
            sendStatus: .confirmed,
            activityPayload: payload
        )

        XCTAssertEqual(ConversationActivityPresentationText.reasoningPreview(for: claude), "I should read the guide first.")
        XCTAssertEqual(ConversationActivityPresentationText.reasoningText(for: claude, isExpanded: true), thinking)
    }

    func testReasoningAccessibilityLabelKeepsStatusHiddenFromRow() {
        func message(status: String) -> ConversationMessage {
            let thinking = "Checking the guide.\n\nThen searching."
            return ConversationMessage(
                stableID: "thinking-a11y", turnID: "turn", role: .system, kind: .reasoningSummary,
                content: thinking, sendStatus: .confirmed,
                activityPayload: ConversationActivityPayload(
                    category: .thinking, displayTitle: L10n.text("ui.reasoning_summary"), subtitle: thinking, status: status
                )
            )
        }
        let separator = L10n.text("ui.list_separator")

        XCTAssertEqual(
            ConversationActivityPresentationText.reasoningAccessibilityLabel(for: message(status: "inProgress"), isExpanded: false),
            "Checking the guide.\(separator)\(L10n.text("ui.in_progress"))",
            "视觉上去掉的进行中状态，旁白仍要读出"
        )
        XCTAssertEqual(
            ConversationActivityPresentationText.reasoningAccessibilityLabel(for: message(status: "failed"), isExpanded: true),
            "Checking the guide.\n\nThen searching.\(separator)\(L10n.text("ui.failed_status"))"
        )
    }

    func testCompactStepDetailOnlyNamesNoteworthyStatus() {
        func status(_ status: String, exitCode: Int? = nil) -> String? {
            ConversationActivityPresentationText.noteworthyStatus(for: ConversationActivityPayload(
                category: .runCommand, displayTitle: "运行 make", status: status, command: "make", exitCode: exitCode
            ))
        }

        XCTAssertNil(status("completed"), "成功由图标表达")
        XCTAssertNil(status("inProgress"), "进行中由转圈和底部状态行表达")
        XCTAssertEqual(status("failed"), L10n.text("ui.failed_status"))
        XCTAssertEqual(status("failed", exitCode: 2), L10n.format("ui.exit_code_value", 2))
        XCTAssertEqual(status("interrupted"), L10n.text("ui.interrupted_status"))
        XCTAssertEqual(status("queued"), L10n.text("ui.waiting"))
    }

    func testRawCommandTitleDropsLeadingDirectoryChange() {
        func payload(_ command: String, title: String? = nil) -> ConversationActivityPayload {
            ConversationActivityPayload(
                category: .runCommand,
                displayTitle: title ?? L10n.format("ui.run_value", command),
                status: "completed",
                command: command
            )
        }

        let plain = payload("cd /Users/me/code/app && git status --short")
        XCTAssertTrue(ConversationActivityPresentationText.isRawCommandTitle(plain))
        XCTAssertEqual(ConversationActivityPresentationText.title(for: plain), L10n.format("ui.run_value", "git status --short"))
        XCTAssertEqual(
            ConversationActivityPresentationText.title(for: payload(#"cd "/Users/me/My App" && ls"#)),
            L10n.format("ui.run_value", "ls")
        )
        XCTAssertEqual(
            ConversationActivityPresentationText.title(for: payload("cd /tmp")),
            L10n.format("ui.run_value", "cd /tmp"),
            "只有 cd 时保留原命令"
        )

        let action = payload("cat A.swift", title: "读取 A.swift")
        XCTAssertFalse(ConversationActivityPresentationText.isRawCommandTitle(action))
        XCTAssertEqual(ConversationActivityPresentationText.title(for: action), "读取 A.swift")
    }

    func testClaudeFailureStaysVisibleAndActivityIdentitySurvivesCompletion() throws {
        let messageID = UUID()
        func message(status: String, content: String) -> ConversationMessage {
            let payload = ConversationActivityPayload(
                category: .toolCall,
                displayTitle: "MCP request",
                status: status,
                outputPreview: "short result"
            )
            return ConversationMessage(
                id: messageID,
                stableID: "mcp-call",
                turnID: "claude-turn",
                role: .system,
                kind: .commandSummary,
                content: content,
                sendStatus: .confirmed,
                activityPayload: payload,
                turnLifecycle: status == "running" ? .inProgress : .completed
            )
        }
        let running = ConversationTimelineItemBuilder.items(
            from: [message(status: "running", content: "partial result")],
            provider: .claude
        )
        let failed = ConversationTimelineItemBuilder.items(
            from: [message(status: "failed", content: "permission denied")],
            provider: .claude
        )

        XCTAssertEqual(running.first?.id, failed.first?.id, "用户展开状态依赖稳定 activity ID")
        let failedGroup = try group(in: XCTUnwrap(failed.first))
        XCTAssertEqual(failedGroup.failedCount, 1)
        let failedMessage = try XCTUnwrap(failedGroup.messages.first)
        XCTAssertTrue(failedMessage.activityPayload?.isFailure == true)
        XCTAssertEqual(ConversationActivityPresentationText.fullDetail(for: failedMessage), "permission denied")
    }

    func testReasoningDeltaCarriesThinkingPayload() throws {
        let notification = try AgentAPIClient.decoder.decode(
            CodexAppServerNotification.self,
            from: Data(#"{"method":"item/reasoning/summaryTextDelta","params":{"threadId":"thread-live","turnId":"turn-live","itemId":"reasoning-live","summaryIndex":0,"delta":"正在检查实现"}}"#.utf8)
        )
        var projector = CodexAppServerEventProjector()

        guard case .messageCompleted(let message, _) = try XCTUnwrap(projector.project(notification)) else {
            return XCTFail("reasoning delta 应投影为流式系统消息")
        }
        XCTAssertEqual(message.kind, .reasoningSummary)
        XCTAssertEqual(message.activityPayload?.category, .thinking)
        XCTAssertEqual(message.activityPayload?.subtitle, "正在检查实现")
        XCTAssertTrue(message.activityPayload?.isInProgress == true)
    }

    func testProcessFailureCountBelongsToItsImmutableSnapshot() {
        var message = makeActivity(
            id: "failure-count", turnID: "turn", category: .toolCall, title: "工具"
        )
        let completed = ConversationProcessGroup(messages: [message], lifecycle: .completed, isExpanded: false)
        message.activityPayload = ConversationActivityPayload(
            category: .toolCall, displayTitle: "工具", status: "failed"
        )
        let failed = ConversationProcessGroup(messages: [message], lifecycle: .failed, isExpanded: false)

        XCTAssertEqual(completed.failedCount, 0, "后续状态不能改变已发布快照的统计")
        XCTAssertEqual(failed.failedCount, 1, "新快照必须重新统计失败状态")
        XCTAssertEqual(completed.id, failed.id)
    }

    func testLiveAgentMessageKeepsCommentaryKind() throws {
        let started = try AgentAPIClient.decoder.decode(
            CodexAppServerNotification.self,
            from: Data(#"{"method":"item/started","params":{"threadId":"thread-live","turnId":"turn-live","item":{"type":"agentMessage","id":"commentary-live","text":"","phase":"commentary"}}}"#.utf8)
        )
        let delta = try AgentAPIClient.decoder.decode(
            CodexAppServerNotification.self,
            from: Data(#"{"method":"item/agentMessage/delta","params":{"threadId":"thread-live","turnId":"turn-live","itemId":"commentary-live","delta":"链路已经确认"}}"#.utf8)
        )
        var projector = CodexAppServerEventProjector()

        XCTAssertNil(projector.project(started))
        guard case .assistantDelta(let projectedDelta, _) = try XCTUnwrap(projector.project(delta)) else {
            return XCTFail("commentary delta 应保持助手正文语义")
        }
        XCTAssertEqual(projectedDelta.kind, .commentary)
    }

    private func makeActivity(
        id: String,
        turnID: TurnID,
        category: ConversationActivityCategory,
        title: String,
        content: String? = nil,
        outputPreview: String? = nil,
        commandKind: ConversationCommandPresentationKind? = nil
    ) -> ConversationMessage {
        let payload = ConversationActivityPayload(
            category: category,
            displayTitle: title,
            subtitle: category == .thinking ? title : nil,
            status: "completed",
            outputPreview: outputPreview,
            commandPresentationKind: commandKind
        )
        return ConversationMessage(
            stableID: id,
            turnID: turnID,
            role: .system,
            kind: payload.messageKind,
            content: content ?? payload.summaryText,
            sendStatus: .confirmed,
            activityPayload: payload,
            turnLifecycle: .completed
        )
    }

    private func makeMessage(
        id: String,
        turnID: TurnID,
        role: ConversationMessage.Role,
        kind: MessageKind,
        content: String
    ) -> ConversationMessage {
        ConversationMessage(
            stableID: id,
            turnID: turnID,
            role: role,
            kind: kind,
            content: content,
            sendStatus: .confirmed,
            turnLifecycle: .completed
        )
    }

    private func activity(in item: ConversationTimelineItem) throws -> ConversationMessage {
        guard case .activity(let message) = item else { throw TestError.expectedActivity }
        return message
    }

    private func group(in item: ConversationTimelineItem) throws -> ConversationProcessGroup {
        guard case .processGroup(let group) = item else { throw TestError.expectedBatch }
        return group
    }

    private func message(in item: ConversationTimelineItem) throws -> ConversationMessage {
        guard case .message(let message) = item else { throw TestError.expectedMessage }
        return message
    }
}

private enum TestError: Error {
    case expectedActivity
    case expectedBatch
    case expectedMessage
}
