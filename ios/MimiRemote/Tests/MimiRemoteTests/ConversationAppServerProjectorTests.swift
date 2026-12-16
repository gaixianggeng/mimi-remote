import XCTest
@testable import MimiRemote

@MainActor
extension ConversationDataFlowTests {
    func testClaudeQuotaPresentationFiltersCompatibilityWarningsAndUsesRuntimeName() throws {
        var projector = CodexAppServerEventProjector()

        let claudeQuotaWarning = try decodeAppServerNotification(#"{"method":"warning","params":{"threadId":"thr_demo","message":"claude rate-limit status: allowed_warning (resets_at=123)"}}"#)
        XCTAssertNil(projector.project(claudeQuotaWarning))

        let interruptMarker = try decodeAppServerNotification(#"{"method":"item/completed","params":{"threadId":"thr_demo","turnId":"turn_demo","item":{"type":"userMessage","id":"interrupt_marker","clientId":"client_interrupt","content":[{"type":"text","text":"[Request interrupted by user]\n"}]}}}"#)
        XCTAssertNil(projector.project(interruptMarker))
        XCTAssertFalse(isVisibleAppServerUserMessageText("[Request interrupted by user]\n"))
        XCTAssertTrue(isVisibleAppServerUserMessageText("讨论 [Request interrupted by user] 的含义"))

        let now = Date(timeIntervalSince1970: 1_780_490_700)
        let claudeNotice = try XCTUnwrap(CodexQuotaNotice.make(
            rateLimit: RateLimitSummary(
                limitID: "claude",
                limitName: "Claude",
                reachedType: "rejected",
                primaryUsedPercent: 91,
                primaryResetsAt: Int64(now.timeIntervalSince1970) + 3_600
            ),
            errorMessage: nil,
            now: now
        ))
        XCTAssertEqual(claudeNotice.title, L10n.format("ui.value_message_quota_has_been_exhausted", "Claude"))
        XCTAssertTrue(claudeNotice.blocksSending)
    }

    func testCodexAppServerProjectorKeepsLiveToolActionAndLifecycleSemantics() throws {
        var projector = CodexAppServerEventProjector()

        let started = try decodeAppServerNotification(#"{"method":"item/started","params":{"threadId":"thr_tools","turnId":"turn_tools","item":{"type":"dynamicToolCall","id":"task_list","namespace":"codex_app","tool":"list_threads"}}}"#)
        guard case .processItemCompleted(let runningMessage, let runningContext, let runningMetadata) = try XCTUnwrap(projector.project(started)) else {
            return XCTFail("Tool started 应立即投影为可见过程行")
        }
        XCTAssertEqual(runningMessage.activityPayload?.displayTitle, L10n.text("ui.query_task_list"))
        XCTAssertEqual(runningMessage.activityPayload?.displayStatusText, L10n.text("ui.in_progress"))
        XCTAssertEqual(runningMessage.activityPayload?.toolPresentationKind, .independentTaskQuery)
        XCTAssertEqual(runningContext?.tasks.first?.status, "inProgress")

        let completed = try decodeAppServerNotification(#"{"method":"item/completed","params":{"threadId":"thr_tools","turnId":"turn_tools","item":{"type":"dynamicToolCall","id":"task_list","namespace":"codex_app","tool":"list_threads","status":"completed"}}}"#)
        guard case .processItemCompleted(let completedMessage, _, let completedMetadata) = try XCTUnwrap(projector.project(completed)) else {
            return XCTFail("Tool completed 应原位更新过程行")
        }
        XCTAssertEqual(completedMessage.id, runningMessage.id)
        XCTAssertEqual(completedMetadata.messageID, runningMetadata.messageID)
        XCTAssertEqual(completedMessage.activityPayload?.displayStatusText, L10n.text("ui.completed_status"))

        let terminalCases: [(id: String, tool: String, status: String, statusKey: String)] = [
            ("task_start", "create_thread", "failed", "ui.failed_status"),
            ("task_wait", "wait_threads", "timed_out", "ui.timed_out_status"),
            ("task_resume", "send_message_to_thread", "interrupted", "ui.interrupted_status"),
        ]
        for terminalCase in terminalCases {
            let event = try decodeAppServerNotification(
                #"{"method":"item/completed","params":{"threadId":"thr_tools","turnId":"turn_tools","item":{"type":"dynamicToolCall","id":"\#(terminalCase.id)","namespace":"codex_app","tool":"\#(terminalCase.tool)","status":"\#(terminalCase.status)"}}}"#
            )
            guard case .processItemCompleted(let message, _, _) = try XCTUnwrap(projector.project(event)) else {
                return XCTFail("Expected visible \(terminalCase.tool) event")
            }
            XCTAssertEqual(message.activityPayload?.displayStatusText, L10n.text(terminalCase.statusKey))
            XCTAssertTrue(message.activityPayload?.accessibilityDescription.contains(L10n.text(terminalCase.statusKey)) == true)
            XCTAssertNotEqual(message.activityPayload?.displayTitle, L10n.text("ui.call_tool"))
        }
    }

    // MIM-120：缺 name/preview 的会话只能拿到稳定占位标题，不能暴露 thread id。
    func testThreadListPlaceholderTitleNeverEmbedsThreadID() async throws {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        let project = AgentProject(id: "repo", name: "Repo", path: "/Users/me/repo")
        let placeholder = L10n.text("ui.unnamed_session")
        let threads: [[String: CodexAppServerJSONValue]] = [
            [
                "id": .string("019f36d2-0000-7000-8000-000000000001"),
                "cwd": .string(project.path),
                "status": .object(["type": .string("idle")]),
            ],
            [
                "id": .string("019f36d2-0000-7000-8000-000000000002"),
                "cwd": .string(project.path),
                "name": .string("   "),
                "preview": .string("  \n "),
                "status": .object(["type": .string("idle")]),
            ],
            [
                "id": .string("sonnet"),
                "cwd": .string(project.path),
                "status": .object(["type": .string("idle")]),
            ],
        ]

        for thread in threads {
            let session = try await runtime.agentSession(
                from: thread,
                projects: [project],
                fallbackProject: project
            )
            let id = try XCTUnwrap(thread["id"]?.stringValue)
            XCTAssertEqual(session.title, placeholder, "缺标题信息时必须使用稳定占位标题")
            XCTAssertFalse(session.title.contains(id), "占位标题不能内嵌 thread id")
            XCTAssertEqual(session.id, id, "占位标题不得改写真实 thread id")
            XCTAssertEqual(session.resumeID, id, "恢复仍要走真实 thread id")
        }
    }

    // 有名称或首条用户消息时不能被占位标题顶掉，空白 name 也必须回退到 preview。
    func testThreadListKeepsRealNameAndPreviewFirstLine() async throws {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        let project = AgentProject(id: "repo", name: "Repo", path: "/Users/me/repo")
        let cases: [([String: CodexAppServerJSONValue], String)] = [
            ([
                "id": .string("thread-named"),
                "cwd": .string(project.path),
                "name": .string("  重构会话列表  "),
                "preview": .string("忽略我"),
            ], "重构会话列表"),
            ([
                "id": .string("thread-preview"),
                "cwd": .string(project.path),
                "preview": .string("修一下底部色差\n第二行不要"),
            ], "修一下底部色差"),
            ([
                "id": .string("thread-blank-name"),
                "cwd": .string(project.path),
                "name": .string("   "),
                "preview": .string("保留这条真实首消息\n第二行不要"),
            ], "保留这条真实首消息"),
        ]

        for (thread, expectedTitle) in cases {
            let session = try await runtime.agentSession(
                from: thread,
                projects: [project],
                fallbackProject: project
            )
            XCTAssertEqual(session.title, expectedTitle)
        }
    }

    private struct LegacyStreamedTextKey: Hashable {
        let sessionID: String?
        let turnID: String?
        let itemID: String?
        let suffix: String
    }

    private struct LegacyReasoningOracle {
        private var streamedTextByKey: [LegacyStreamedTextKey: String] = [:]

        mutating func apply(
            sessionID: String?,
            turnID: String?,
            itemID: String?,
            suffix: String,
            delta: String
        ) -> String? {
            guard !delta.isEmpty else { return nil }
            let key = LegacyStreamedTextKey(
                sessionID: sessionID,
                turnID: turnID,
                itemID: itemID,
                suffix: suffix
            )
            streamedTextByKey[key, default: ""].append(contentsOf: delta)
            return streamedTextByKey.filter {
                $0.key.sessionID == key.sessionID && $0.key.turnID == key.turnID
                    && $0.key.itemID == key.itemID && $0.key.suffix.hasPrefix("reasoning-")
            }.sorted {
                let left = ($0.key.suffix.hasPrefix("reasoning-summary-") ? 0 : 1,
                            Int($0.key.suffix.split(separator: "-").last ?? "0") ?? 0)
                let right = ($1.key.suffix.hasPrefix("reasoning-summary-") ? 0 : 1,
                             Int($1.key.suffix.split(separator: "-").last ?? "0") ?? 0)
                return left < right
            }.map(\.value).joined(separator: "\n\n")
        }
    }

    private func makeReasoningDeltaNotification(
        isSummary: Bool,
        threadID: String = "thread-1",
        turnID: String = "turn-1",
        itemID: String? = "reason-1",
        index: Int,
        delta: String
    ) -> CodexAppServerNotification {
        var params: [String: CodexAppServerJSONValue] = [
            "threadId": .string(threadID),
            "turnId": .string(turnID),
            isSummary ? "summaryIndex" : "contentIndex": .int(Int64(index)),
            "delta": .string(delta),
        ]
        if let itemID {
            params["itemId"] = .string(itemID)
        }
        return CodexAppServerNotification(
            method: isSummary ? "item/reasoning/summaryTextDelta" : "item/reasoning/textDelta",
            params: .object(params)
        )
    }

    private func projectedReasoningContent(from event: AgentEvent?) -> String? {
        guard case .messageCompleted(let message, _) = event else {
            return nil
        }
        XCTAssertEqual(message.kind, .reasoningSummary)
        XCTAssertEqual(message.activityPayload?.category, .thinking)
        XCTAssertEqual(message.activityPayload?.subtitle, message.content)
        return message.content
    }

    func testReasoningDeltaIncrementalConcatMatchesLegacyOracle() {
        var projector = CodexAppServerEventProjector()
        var oracle = LegacyReasoningOracle()

        let steps: [(isSummary: Bool, index: Int, delta: String)] = [
            (true, 0, ""),
            (false, 1, "正文尾段\r"),
            (true, 2, "总结三\r"),
            (true, 0, "开头的🚀"),
            (true, 0, ""),
            (true, 1, "中间段"),
            (true, 0, "补充"),
            (true, 0, "补充"),
            (false, 0, "正文首段"),
            (true, 2, "续写"),
            (false, 1, "再次追加"),
            (false, 0, "·拼接"),
            (false, 2, "最后一段"),
            (false, 2, "最后一段"),
            (true, 1, "\n换行内容"),
        ]

        for (stepIndex, step) in steps.enumerated() {
            let suffix = step.isSummary ? "reasoning-summary-\(step.index)" : "reasoning-content-\(step.index)"
            let notification = makeReasoningDeltaNotification(
                isSummary: step.isSummary,
                index: step.index,
                delta: step.delta
            )
            let actual = projectedReasoningContent(from: projector.project(notification))
            let expected = oracle.apply(
                sessionID: "thread-1",
                turnID: "turn-1",
                itemID: "reason-1",
                suffix: suffix,
                delta: step.delta
            )
            XCTAssertEqual(actual, expected, "step \(stepIndex) (\(suffix)) 与原始拼接结果不一致")
        }
    }

    func testReasoningDeltaBuffersIsolateItemsTurnsAndClearLifecycle() {
        var projector = CodexAppServerEventProjector()

        let itemA0 = projectedReasoningContent(from: projector.project(
            makeReasoningDeltaNotification(isSummary: true, itemID: "item-a", index: 0, delta: "A0")
        ))
        XCTAssertEqual(itemA0, "A0")

        let itemB0 = projectedReasoningContent(from: projector.project(
            makeReasoningDeltaNotification(isSummary: true, itemID: "item-b", index: 0, delta: "B0")
        ))
        XCTAssertEqual(itemB0, "B0")

        let nilItem = projectedReasoningContent(from: projector.project(
            makeReasoningDeltaNotification(isSummary: true, itemID: nil, index: 0, delta: "N0")
        ))
        XCTAssertEqual(nilItem, "N0")

        let planDelta = CodexAppServerNotification(method: "item/plan/delta", params: .object([
            "threadId": .string("thread-1"),
            "turnId": .string("turn-1"),
            "itemId": .string("item-a"),
            "delta": .string("计划步骤"),
        ]))
        if case .messageCompleted(let planMsg, _) = projector.project(planDelta) {
            XCTAssertEqual(planMsg.content, "计划步骤")
        } else {
            XCTFail("expected plan delta message")
        }
        let planUpdated = CodexAppServerNotification(method: "turn/plan/updated", params: .object([
            "threadId": .string("thread-1"),
            "turnId": .string("turn-1"),
            "explanation": .string("完成计划"),
        ]))
        _ = projector.project(planUpdated)

        let itemA1 = projectedReasoningContent(from: projector.project(
            makeReasoningDeltaNotification(isSummary: true, itemID: "item-a", index: 0, delta: "-继续")
        ))
        XCTAssertEqual(itemA1, "A0-继续")

        let itemACompleted = CodexAppServerNotification(method: "item/completed", params: .object([
            "threadId": .string("thread-1"),
            "turnId": .string("turn-1"),
            "itemId": .string("item-a"),
            "item": .object(["type": .string("reasoning"), "id": .string("item-a")]),
        ]))
        _ = projector.project(itemACompleted)

        let itemARestart = projectedReasoningContent(from: projector.project(
            makeReasoningDeltaNotification(isSummary: true, itemID: "item-a", index: 0, delta: "新A")
        ))
        XCTAssertEqual(itemARestart, "新A")

        let itemBContinue = projectedReasoningContent(from: projector.project(
            makeReasoningDeltaNotification(isSummary: true, itemID: "item-b", index: 1, delta: "B1")
        ))
        XCTAssertEqual(itemBContinue, "B0\n\nB1")

        let turnCompleted = CodexAppServerNotification(method: "turn/completed", params: .object([
            "threadId": .string("thread-1"),
            "turnId": .string("turn-1"),
            "turn": .object(["status": .string("completed")]),
        ]))
        _ = projector.project(turnCompleted)

        let itemBAfterTurn = projectedReasoningContent(from: projector.project(
            makeReasoningDeltaNotification(isSummary: true, itemID: "item-b", index: 0, delta: "重启B")
        ))
        XCTAssertEqual(itemBAfterTurn, "重启B")
    }

}
