import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class ConversationActivityDetailProjectionTests: XCTestCase {
    func testLiveAndHistoryKeepCommandOutputBeyondCompactPreview() async throws {
        let output = String(repeating: "line of command output\n", count: 100) + "last output line"
        let item = command(output: output)
        var projector = CodexAppServerEventProjector()
        let live = try message(from: projector.project(notification(item)))
        let history = try await history(item)

        XCTAssertEqual(live.content, output)
        XCTAssertEqual(history.content, output)
        XCTAssertEqual(live.id, history.id)
        XCTAssertEqual(live.activityPayload, history.activityPayload)
        XCTAssertLessThan(try XCTUnwrap(live.activityPayload?.outputPreview).count, output.count)
        XCTAssertFalse(try XCTUnwrap(live.activityPayload?.outputPreview).contains("last output line"))
    }

    func testReasoningPartsAccumulateIntoOneItemAndCompletionReplacesThem() throws {
        var projector = CodexAppServerEventProjector()
        let store = ConversationStore()
        for (index, text) in [(0, "**检查文件**\n第一段"), (1, "**确定方案**\n第二段")] {
            let delta = CodexAppServerNotification(method: "item/reasoning/summaryTextDelta", params: .object([
                "threadId": .string("thread-details"), "turnId": .string("turn-details"),
                "itemId": .string("reasoning-details"), "summaryIndex": .int(Int64(index)), "delta": .string(text)
            ]))
            guard case .messageCompleted(let item, let metadata) = try XCTUnwrap(projector.project(delta)) else {
                return XCTFail("reasoning delta must remain visible")
            }
            store.completeMessage(item, metadata: metadata, fallbackSessionID: "thread-details")
        }
        let messages = store.messages(for: "thread-details")
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.content, "**检查文件**\n第一段\n\n**确定方案**\n第二段")
        let originalID = messages.first?.id
        let item: [String: CodexAppServerJSONValue] = [
            "type": .string("reasoning"), "id": .string("reasoning-details"),
            "summary": .array([.string("**检查文件**\n第一段"), .string("**确定方案**\n第二段终稿")]),
            "content": .array([])
        ]
        guard case .processItemCompleted(let final, _, let metadata) = try XCTUnwrap(projector.project(notification(item))) else {
            return XCTFail("reasoning completion must retain the full content")
        }
        store.completeMessage(final, metadata: metadata, fallbackSessionID: "thread-details")
        XCTAssertEqual(store.messages(for: "thread-details").count, 1)
        XCTAssertEqual(store.messages(for: "thread-details").first?.id, originalID)
        XCTAssertTrue(store.messages(for: "thread-details").first?.content.hasSuffix("第二段终稿") == true)
    }

    func testClaudeThinkingTextDeltaUsesTheSameIdentityAsItsCompletion() throws {
        var projector = CodexAppServerEventProjector()
        let delta = CodexAppServerNotification(method: "item/reasoning/textDelta", params: .object([
            "threadId": .string("thread-details"), "turnId": .string("turn-details"),
            "itemId": .string("claude-thinking"), "contentIndex": .int(0), "delta": .string("Live thinking")
        ]))
        let streamed = try message(from: projector.project(delta))
        let completed = try message(from: projector.project(notification([
            "type": .string("reasoning"), "id": .string("claude-thinking"),
            "summary": .array([]), "content": .array([.string("Live thinking finished")])
        ])))
        XCTAssertEqual(streamed.content, "Live thinking")
        XCTAssertEqual(completed.content, "Live thinking finished")
        XCTAssertEqual(streamed.id, completed.id)
        XCTAssertEqual(streamed.itemID, completed.itemID)
    }

    func testReasoningDetailsPreserveAllSuppliedSummaryAndContentBlocks() async throws {
        let item: [String: CodexAppServerJSONValue] = [
            "type": .string("reasoning"), "id": .string("reasoning-details"),
            "summary": .array([.string("First summary"), .string("Second summary")]),
            "content": .array([.string("Additional supplied reasoning")])
        ]
        let result = try await history(item)
        XCTAssertEqual(result.content, "First summary\n\nSecond summary\n\nAdditional supplied reasoning")
    }

    func testFileDiffIsPreservedAndChangesInvalidateThePayload() async throws {
        let diff = "@@ -1 +1 @@\n-old\n+new\n" + String(repeating: "+added\n", count: 200)
        var item: [String: CodexAppServerJSONValue] = [
            "type": .string("fileChange"), "id": .string("edit-details"), "status": .string("completed"),
            "changes": .array([.object(["path": .string("sample.swift"), "kind": .string("update"), "diff": .string(diff)])])
        ]
        let original = try await history(item)
        XCTAssertEqual(original.content, "sample.swift\n" + diff)
        item["changes"] = .array([.object(["path": .string("sample.swift"), "kind": .string("update"), "diff": .string(diff + "+last\n")])])
        let updated = try await history(item)
        XCTAssertNotEqual(original.activityPayload, updated.activityPayload)
        XCTAssertEqual(updated.content, "sample.swift\n" + diff + "+last\n")
    }

    func testMCPAndDynamicResultsUseReadableContentAndKeepFailures() async throws {
        let results: [[String: CodexAppServerJSONValue]] = [
            ["type": .string("mcpToolCall"), "id": .string("mcp-details"), "server": .string("sample"),
             "tool": .string("lookup"), "status": .string("completed"),
             "result": .object(["content": .array([.object(["type": .string("text"), "text": .string("Visible result")])])])],
            ["type": .string("dynamicToolCall"), "id": .string("dynamic-details"), "namespace": .string("claude"),
             "tool": .string("WebSearch"), "status": .string("failed"), "success": .bool(false),
             "contentItems": .array([.object(["type": .string("inputText"), "text": .string("Visible result")])])]
        ]
        for item in results {
            var projector = CodexAppServerEventProjector()
            let live = try message(from: projector.project(notification(item)))
            let restored = try await history(item)
            XCTAssertEqual(live.content, "Visible result")
            XCTAssertEqual(restored.content, live.content)
            XCTAssertEqual(restored.activityPayload?.outputPreview, "Visible result")
        }
        for var item in results {
            item["arguments"] = .object(["query": .string("requested value"), "limit": .int(5)])
            var projector = CodexAppServerEventProjector()
            let live = try message(from: projector.project(notification(item)))
            let restored = try await history(item)
            XCTAssertEqual(live.content, restored.content)
            XCTAssertTrue(live.content.contains("requested value"))
            XCTAssertTrue(live.content.contains("\"limit\""))
            XCTAssertTrue(live.content.contains("Visible result"))
            XCTAssertEqual(restored.activityPayload?.outputPreview, "Visible result")
        }
        XCTAssertTrue(try XCTUnwrap(ConversationActivityPayload(item: results[1])).isFailure)
        XCTAssertEqual(ConversationActivityPayload(item: results[1])?.displayTitle, L10n.text("ui.web_search"))
        let error: [String: CodexAppServerJSONValue] = [
            "type": .string("mcpToolCall"), "id": .string("failure"), "tool": .string("lookup"),
            "status": .string("failed"), "error": .object(["message": .string("Connection failed")])
        ]
        let failed = try await history(error)
        XCTAssertEqual(failed.content, "Connection failed")
        var structuredError = error
        structuredError["error"] = .object([
            "message": .string("Connection failed"), "code": .int(-32000),
            "data": .object(["reason": .string("Upstream timed out")])
        ])
        var projector = CodexAppServerEventProjector()
        let liveFailure = try message(from: projector.project(notification(structuredError)))
        let restoredFailure = try await history(structuredError)
        XCTAssertEqual(liveFailure.content, restoredFailure.content)
        XCTAssertTrue(liveFailure.content.contains("Connection failed"))
        XCTAssertTrue(liveFailure.content.contains("-32000"))
        XCTAssertTrue(liveFailure.content.contains("Upstream timed out"))
    }

    func testMCPDetailsKeepStructuredResultAndDoNotRenderMediaData() {
        let media: CodexAppServerJSONValue = .object([
            "type": .string("image"), "data": .string("BASE64_IMAGE_DATA"), "mimeType": .string("image/png")
        ])
        let result: CodexAppServerJSONValue = .object([
            "content": .array([media, .object(["type": .string("text"), "text": .string("Search complete")])]),
            "structuredContent": .object(["count": .int(3)])
        ])
        let text = ConversationActivityDetailText.render(result)
        XCTAssertTrue(text?.contains("Search complete") == true)
        XCTAssertTrue(text?.contains("\"count\" : 3") == true)
        XCTAssertFalse(text?.contains("BASE64_IMAGE_DATA") == true)
        XCTAssertNil(ConversationActivityDetailText.render(.object(["content": .array([media])])))
    }

    func testSubagentCompletionKeepsBothTimelineResultAndChildRelationship() async throws {
        let item: [String: CodexAppServerJSONValue] = [
            "type": .string("collabAgentToolCall"), "id": .string("agent-details"), "tool": .string("spawn_agent"),
            "status": .string("completed"), "receiverThreadIds": .array([.string("child-details")]),
            "agentsStates": .object(["child-details": .object(["status": .string("completed"), "message": .string("Review finished")])])
        ]
        var projector = CodexAppServerEventProjector()
        guard case .processItemCompleted(let result, let context, _) = try XCTUnwrap(projector.project(notification(item))) else {
            return XCTFail("must preserve the activity and relationship together")
        }
        XCTAssertEqual(result.content, "Review finished")
        XCTAssertEqual(context?.subagents.first?.id, "child-details")
        XCTAssertEqual(context?.subagents.first?.statusMessage, "Review finished")
        let restored = try await history(item)
        XCTAssertEqual(restored.content, result.content)
    }

    func testMCPStructuredBusinessFieldsSurviveLiveAndHistoryProjection() async throws {
        let results: [CodexAppServerJSONValue] = [
            .object(["text": .string("查询完成"), "rows": .array([.object(["id": .string("record-1")])]), "nextCursor": .string("page-2")]),
            .object(["content": .string("业务正文"), "count": .int(3)]),
            .object(["message": .string("业务消息"), "rows": .array([.int(1), .int(2)])]),
            .object(["type": .string("image"), "assetID": .string("business-asset")]),
            .object(["contentItems": .array([.object([
                "text": .string("嵌套正文"), "metadata": .object(["type": .string("audio"), "id": .string("nested-record")])
            ])])])
        ]
        for structured in results {
            let item: [String: CodexAppServerJSONValue] = [
                "type": .string("mcpToolCall"), "id": .string("structured-business"),
                "server": .string("sample"), "tool": .string("lookup"), "status": .string("completed"),
                "result": .object(["content": .array([]), "structuredContent": structured])
            ]
            var projector = CodexAppServerEventProjector()
            let live = try message(from: projector.project(notification(item)))
            let restored = try await history(item)
            XCTAssertEqual(live.content, restored.content)
            // 详细正文仍能还原为原始业务对象，不能因键名碰巧相同就只剩摘要。
            let decoded = try JSONDecoder().decode(CodexAppServerJSONValue.self, from: Data(live.content.utf8))
            XCTAssertEqual(decoded, structured)
        }
    }

    func testNativeSubagentPromptAndWebSearchQueryRemainInDetailedRecords() async throws {
        let prompt = "检查第一项\n" + String(repeating: "继续检查\n", count: 250) + "PROMPT-END"
        let query = "exact query with QUERY-END"
        let subagent: [String: CodexAppServerJSONValue] = [
            "type": .string("collabAgentToolCall"), "id": .string("native-subagent"), "tool": .string("spawn_agent"),
            "status": .string("completed"), "prompt": .string(prompt),
            "receiverThreadIds": .array([.string("child-details")]),
            "agentsStates": .object(["child-details": .object(["status": .string("completed"), "message": .string("Review finished")])])
        ]
        let search: [String: CodexAppServerJSONValue] = [
            "type": .string("webSearch"), "id": .string("native-search"), "query": .string(query)
        ]
        for (item, input) in [(subagent, prompt), (search, query)] {
            var projector = CodexAppServerEventProjector()
            let live = try message(from: projector.project(notification(item)))
            let restored = try await history(item)
            XCTAssertEqual(live.content, restored.content)
            XCTAssertTrue(live.content.contains(input))
            let payload = try XCTUnwrap(restored.activityPayload)
            XCTAssertFalse(payload.displayTitle.contains(input))
            XCTAssertFalse(payload.outputPreview?.contains(input) == true)
        }
        let restoredSubagent = try await history(subagent)
        XCTAssertTrue(restoredSubagent.content.contains("Review finished"))
        let restoredSearch = try await history(search)
        XCTAssertEqual(restoredSearch.activityPayload?.displayTitle, L10n.text("ui.web_search"))
    }

    func testNestedMediaPayloadsAreOmittedWithoutDroppingBusinessFields() async throws {
        let payload = Data("binary-media-payload".utf8).base64EncodedString()
        let media: CodexAppServerJSONValue = .object([
            "preview": .object(["type": .string("image"), "data": .string(payload), "caption": .string("Keep caption")]),
            "attachments": .array([
                .object(["type": .string("audio"), "mimeType": .string("audio/wav"), "data": .string(payload)]),
                .object(["type": .string("image_url"), "image_url": .object(["url": .string("data:image/png;base64," + payload)])]),
                .object(["type": .string("inputImage"), "imageUrl": .string("data:image/png;base64," + payload)])
            ]),
            "business": .object([
                "type": .string("image"), "data": .string("ordinary-business-value"),
                "content": .string("Keep content"), "message": .string("Keep message"),
                "nested": .object(["type": .string("audio"), "id": .string("business-id")]),
                "url": .string("https://example.com/image.png")
            ]),
            "cursor": .string("next-page")
        ])
        let marker = CodexAppServerJSONValue.string(L10n.text("ui.media_data_omitted"))
        // 同时覆盖 MCP structuredContent 与没有已知包装字段的普通 JSON 回退。
        for result in [CodexAppServerJSONValue.object(["content": .array([]), "structuredContent": media]), media] {
            let item: [String: CodexAppServerJSONValue] = [
                "type": .string("mcpToolCall"), "id": .string("nested-media"), "server": .string("sample"),
                "tool": .string("lookup"), "status": .string("completed"), "result": result
            ]
            var projector = CodexAppServerEventProjector()
            let live = try message(from: projector.project(notification(item)))
            let restored = try await history(item)
            XCTAssertEqual(live.content, restored.content)
            XCTAssertFalse(live.content.contains(payload))
            let displayed = try JSONDecoder().decode(CodexAppServerJSONValue.self, from: Data(live.content.utf8))
            XCTAssertEqual(displayed["preview"]?["data"], marker)
            XCTAssertEqual(displayed["preview"]?["caption"], media["preview"]?["caption"])
            let attachments = try XCTUnwrap(displayed["attachments"]?.arrayValue)
            XCTAssertEqual(attachments.count, 3)
            XCTAssertEqual(attachments[0]["data"], marker)
            XCTAssertEqual(attachments[1]["image_url"]?["url"], marker)
            XCTAssertEqual(attachments[2]["imageUrl"], marker)
            XCTAssertEqual(displayed["business"], media["business"])
            XCTAssertEqual(displayed["cursor"], media["cursor"])
        }
    }

    func testAnthropicSourceMediaPayloadsAreOmittedWithoutDroppingBusinessFields() async throws {
        let payload = Data("anthropic-media-payload".utf8).base64EncodedString()
        let media: CodexAppServerJSONValue = .object([
            "blocks": .array([
                .object([
                    "type": .string("image"),
                    "source": .object([
                        "type": .string("base64"), "media_type": .string("image/png"), "data": .string(payload)
                    ])
                ]),
                .object([
                    "type": .string("audio"),
                    "source": .object([
                        "type": .string("base64"), "media_type": .string("audio/wav"), "data": .string(payload)
                    ])
                ]),
                // 外层没有媒体 data，source 也不是 base64 —— 属于业务对象，必须原样保留。
                .object([
                    "type": .string("image"),
                    "source": .object([
                        "type": .string("url"), "url": .string("https://example.com/image.png"),
                        "caption": .string("Keep caption")
                    ])
                ]),
                // 内层 type 同名但载荷不是 base64，不能被误判为媒体。
                .object([
                    "type": .string("image"),
                    "source": .object([
                        "type": .string("base64"), "media_type": .string("image/png"),
                        "data": .string("ordinary-business-value")
                    ])
                ])
            ]),
            "cursor": .string("next-page")
        ])
        let marker = CodexAppServerJSONValue.string(L10n.text("ui.media_data_omitted"))
        // 同时覆盖 MCP structuredContent 与没有已知包装字段的普通 JSON 回退。
        for result in [CodexAppServerJSONValue.object(["content": .array([]), "structuredContent": media]), media] {
            let item: [String: CodexAppServerJSONValue] = [
                "type": .string("mcpToolCall"), "id": .string("anthropic-media"), "server": .string("sample"),
                "tool": .string("lookup"), "status": .string("completed"), "result": result
            ]
            var projector = CodexAppServerEventProjector()
            let live = try message(from: projector.project(notification(item)))
            let restored = try await history(item)
            XCTAssertEqual(live.content, restored.content)
            XCTAssertFalse(live.content.contains(payload))
            let displayed = try JSONDecoder().decode(CodexAppServerJSONValue.self, from: Data(live.content.utf8))
            let blocks = try XCTUnwrap(displayed["blocks"]?.arrayValue)
            let original = try XCTUnwrap(media["blocks"]?.arrayValue)
            XCTAssertEqual(blocks.count, 4)
            for index in 0..<2 {
                XCTAssertEqual(blocks[index]["source"]?["data"], marker)
                XCTAssertEqual(blocks[index]["source"]?["media_type"], original[index]["source"]?["media_type"])
                XCTAssertEqual(blocks[index]["source"]?["type"], original[index]["source"]?["type"])
            }
            XCTAssertEqual(blocks[2], original[2])
            XCTAssertEqual(blocks[3], original[3])
            XCTAssertEqual(displayed["cursor"], media["cursor"])
        }
    }

    func testExternalHistoryOutputKeepsPreviewAndItsFullOutputReference() async throws {
        var item = command(output: "Stored preview")
        item["historyOutputRef"] = .string("agentd-history-output://details")
        item["historyOutputPreview"] = .string("Stored preview")
        item["historyOutputByteCount"] = .int(50_000)
        let restored = try await history(item)
        XCTAssertEqual(restored.content, "Stored preview")
        XCTAssertEqual(restored.activityPayload?.historyOutputID, "details")
        XCTAssertEqual(restored.activityPayload?.outputByteCount, 50_000)
    }

    func testClaudeTaskHistoryRestoresLatestStateWithoutInventingTaskIDs() async throws {
        let create = task(tool: "TaskCreate", args: ["subject": .string("Run tests")], output: #"{"task":{"id":"7"}}"#)
        let update = task(tool: "TaskUpdate", args: ["taskId": .string("7"), "status": .string("completed")])
        let unknown = task(tool: "TaskCreate", args: ["subject": .string("No identity")], output: "Created")
        let turn: [String: CodexAppServerJSONValue] = ["items": .array([create, update, unknown].map(CodexAppServerJSONValue.object))]
        let tasks = ClaudeTaskHistoryProjection.tasks(in: [turn])
        XCTAssertEqual(tasks.count, 1)
        XCTAssertEqual(tasks.first?.title, "Run tests")
        XCTAssertEqual(tasks.first?.status, "completed")
        // Claude 的 deleted 状态必须从重建清单里移除任务；实时轮次计划由桥接层保持同一语义。
        let deleted = task(tool: "TaskUpdate", args: ["taskId": .string("7"), "status": .string("deleted")])
        let removedTurn: [String: CodexAppServerJSONValue] = [
            "items": .array([create, deleted].map(CodexAppServerJSONValue.object))
        ]
        XCTAssertTrue(ClaudeTaskHistoryProjection.tasks(in: [removedTurn]).isEmpty)
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        let context = await runtime.contextTasks(from: ["turns": .array([.object(turn)])])
        XCTAssertEqual(context.map(\.id), ["claude-task:7"])
        var projector = CodexAppServerEventProjector()
        guard case .processItemCompleted(let message, let liveContext, _) = try XCTUnwrap(projector.project(notification(create))) else {
            return XCTFail("task mutation must remain visible in the timeline")
        }
        XCTAssertTrue(message.content.contains("Run tests"))
        XCTAssertTrue(message.content.contains(#"{"task":{"id":"7"}}"#))
        XCTAssertEqual(message.activityPayload?.outputPreview, #"{"task":{"id":"7"}}"#)
        XCTAssertTrue(liveContext?.tasks.isEmpty != false)
    }

    private func command(output: String) -> [String: CodexAppServerJSONValue] {
        ["type": .string("commandExecution"), "id": .string("command-details"), "command": .string("run tests"),
         "status": .string("completed"), "aggregatedOutput": .string(output), "exitCode": .int(0)]
    }

    private func task(tool: String, args: [String: CodexAppServerJSONValue], output: String = "Updated") -> [String: CodexAppServerJSONValue] {
        ["type": .string("dynamicToolCall"), "id": .string(tool), "namespace": .string("claude"),
         "tool": .string(tool), "arguments": .object(args), "status": .string("completed"), "success": .bool(true),
         "contentItems": .array([.object(["type": .string("inputText"), "text": .string(output)])])]
    }

    private func notification(_ item: [String: CodexAppServerJSONValue]) -> CodexAppServerNotification {
        CodexAppServerNotification(method: "item/completed", params: .object([
            "threadId": .string("thread-details"), "turnId": .string("turn-details"), "item": .object(item)
        ]))
    }

    private func message(from event: AgentEvent?) throws -> AgentMessage {
        switch try XCTUnwrap(event) {
        case .processItemCompleted(let message, _, _), .messageCompleted(let message, _): return message
        default: throw NSError(domain: "Unexpected activity event", code: 1)
        }
    }

    private func history(_ item: [String: CodexAppServerJSONValue]) async throws -> CodexHistoryMessage {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        let items = await runtime.historyMessages(from: ["turns": .array([.object([
            "id": .string("turn-details"), "status": .string("completed"), "startedAt": .int(100), "completedAt": .int(101),
            "items": .array([.object(item)])
        ])])], sessionID: "thread-details", snapshotReadAt: Date(timeIntervalSince1970: 102))
        return try XCTUnwrap(items.first)
    }
}

@MainActor
extension ConversationActivityDetailProjectionTests {
    func testFailedTurnCompletionKeepsReasonAndTerminalBehavior() async throws {
        var projector = CodexAppServerEventProjector()
        let turn = failureReasonTestTurn()
        let event = try XCTUnwrap(projector.project(failureReasonTestCompletion(turn)))
        guard case .turnCompleted(let metadata) = event else {
            return XCTFail("展示错误不能改变 completion 的队列与迟到事件语义")
        }
        XCTAssertEqual(metadata.turnLifecycle, .failed)
        XCTAssertEqual(metadata.turnError?.message, failureReasonTestMessage)
        XCTAssertEqual(metadata.turnID, "turn-failure-reason")
        guard case .turnCompleted(let replayMetadata) = event.withReplayBoundarySequence(42, epoch: 3) else {
            return XCTFail("Expected completion with replay boundary")
        }
        XCTAssertEqual(replayMetadata.turnError, metadata.turnError)
        XCTAssertEqual(replayMetadata.replayBoundarySequence, 42)

        let output = await EventReducer().reduce(event, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0)
        XCTAssertEqual(output.statusUpdates.first?.0, "thread-failure-reason")
        XCTAssertEqual(output.statusUpdates.first?.1, SessionStatus.failed.rawValue)
        let completion = try XCTUnwrap(output.messageMutations.last)
        guard case .markCurrentAssistantCompleted(let completionMetadata, _, let errorMessage) = completion else {
            return XCTFail("助手完成与具体原因必须一起写入")
        }
        XCTAssertEqual(completionMetadata, metadata)
        let message = try XCTUnwrap(errorMessage)
        XCTAssertEqual(message.kind, .error)
        XCTAssertTrue(message.content.contains(failureReasonTestMessage))
    }

    func testFailedCompletionFinishesStreamedAssistantAndKeepsErrorWithOneSequence() async throws {
        let conversation = ConversationStore()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: conversation, logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        let reducer = EventReducer()
        var projector = CodexAppServerEventProjector()
        let delta = CodexAppServerNotification(method: "item/agentMessage/delta", params: .object([
            "threadId": .string("thread-failure-reason"), "turnId": .string("turn-failure-reason"),
            "itemId": .string("assistant-failure"), "delta": .string("Partial reply")
        ]))
        let streamed = try XCTUnwrap(projector.project(delta))
        store.applyEventReducerOutput(await reducer.reduce(streamed, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
        let assistant = try XCTUnwrap(conversation.messages(for: "thread-failure-reason").first)
        XCTAssertEqual(assistant.sendStatus, .sending)
        var completion = failureReasonTestCompletion(failureReasonTestTurn())
        var params = try XCTUnwrap(completion.params?.objectValue)
        params["itemId"] = .string("assistant-failure")
        completion = CodexAppServerNotification(method: completion.method, params: .object(params))
        let terminal = try XCTUnwrap(projector.project(completion))
        guard case .turnCompleted(let metadata) = terminal else { return XCTFail("Expected completion") }
        let output = await reducer.reduce(terminal, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0)
        store.applyEventReducerOutput(output)

        let messages = conversation.messages(for: "thread-failure-reason")
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.first?.id, assistant.id)
        XCTAssertEqual(messages.first?.content, "Partial reply")
        XCTAssertEqual(messages.first?.sendStatus, .confirmed)
        XCTAssertEqual(messages.first?.turnLifecycle, .failed)
        XCTAssertEqual(messages.last?.kind, .error)
        XCTAssertTrue(messages.last?.content.contains(failureReasonTestMessage) == true)
        XCTAssertEqual(conversation.lastSeenSeq(for: "thread-failure-reason"), metadata.seq)

        store.applyEventReducerOutput(output)
        store.applyEventReducerOutput(await reducer.reduce(streamed, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
        XCTAssertEqual(conversation.messages(for: "thread-failure-reason"), messages)
        XCTAssertTrue(conversation.messages(for: "wrong-thread").isEmpty)

        let freshReplay = try XCTUnwrap(projector.project(completion))
        store.applyEventReducerOutput(await reducer.reduce(freshReplay, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
        let replayed = conversation.messages(for: "thread-failure-reason")
        XCTAssertEqual(replayed.map(\.id), messages.map(\.id))
        XCTAssertEqual(replayed.map(\.content), messages.map(\.content))
        XCTAssertEqual(replayed.map(\.sendStatus), [.confirmed, .confirmed])
        XCTAssertEqual(replayed.map(\.turnLifecycle), [.failed, .failed])
    }

    func testNativeTurnCompletionWithoutItemFinishesAssistantItemsAndPreservesNextTurn() async throws {
        let conversation = ConversationStore()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: conversation, logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        let reducer = EventReducer()
        var projector = CodexAppServerEventProjector()
        for itemID in ["commentary-item", "partial-final-item"] {
            let delta = CodexAppServerNotification(method: "item/agentMessage/delta", params: .object([
                "threadId": .string("thread-failure-reason"), "turnId": .string("turn-failure-reason"),
                "itemId": .string(itemID), "delta": .string(itemID)
            ]))
            let event = try XCTUnwrap(projector.project(delta))
            store.applyEventReducerOutput(await reducer.reduce(event, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
        }
        XCTAssertEqual(conversation.messages(for: "thread-failure-reason").map(\.sendStatus), [.sending, .sending])
        let notification = failureReasonTestCompletion(failureReasonTestTurn())
        let terminal = try XCTUnwrap(projector.project(notification))
        store.applyEventReducerOutput(await reducer.reduce(terminal, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
        let completed = conversation.messages(for: "thread-failure-reason")
        XCTAssertEqual(completed.map(\.content).prefix(2), ["commentary-item", "partial-final-item"])
        XCTAssertEqual(completed.map(\.sendStatus), [.confirmed, .confirmed, .confirmed])
        XCTAssertEqual(completed.map(\.turnLifecycle), [.failed, .failed, .failed])
        XCTAssertEqual(completed.last?.kind, .error)

        let nextDelta = CodexAppServerNotification(method: "item/agentMessage/delta", params: .object([
            "threadId": .string("thread-failure-reason"), "turnId": .string("next-turn"),
            "itemId": .string("next-assistant"), "delta": .string("Next reply")
        ]))
        let next = try XCTUnwrap(projector.project(nextDelta))
        store.applyEventReducerOutput(await reducer.reduce(next, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
        let beforeReplay = try XCTUnwrap(conversation.messages(for: "thread-failure-reason").last)
        let replay = try XCTUnwrap(projector.project(notification))
        store.applyEventReducerOutput(await reducer.reduce(replay, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
        let afterReplay = conversation.messages(for: "thread-failure-reason")
        XCTAssertEqual(afterReplay.count, 4)
        XCTAssertEqual(afterReplay.last, beforeReplay)
        XCTAssertEqual(afterReplay.last?.sendStatus, .sending)
        XCTAssertEqual(afterReplay.prefix(3).map(\.id), completed.map(\.id))
    }

    func testSeparateErrorThenFailedCompletionFlushesPendingAssistantAndKeepsOneError() async throws {
        let conversation = ConversationStore()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: conversation, logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        let reducer = EventReducer()
        var projector = CodexAppServerEventProjector()
        let turn = failureReasonTestTurn()
        let notifications = [
            CodexAppServerNotification(method: "item/agentMessage/delta", params: .object([
                "threadId": .string("thread-failure-reason"), "turnId": .string("turn-failure-reason"),
                "delta": .string("First")
            ])),
            CodexAppServerNotification(method: "error", params: .object([
                "threadId": .string("thread-failure-reason"), "turnId": .string("turn-failure-reason"),
                "error": turn["error"]!, "willRetry": .bool(false)
            ])),
            CodexAppServerNotification(method: "item/agentMessage/delta", params: .object([
                "threadId": .string("thread-failure-reason"), "turnId": .string("turn-failure-reason"),
                "delta": .string(" tail")
            ])),
            failureReasonTestCompletion(turn)
        ]
        var errorID: UUID?
        for notification in notifications {
            let event = try XCTUnwrap(projector.project(notification))
            store.applyEventReducerOutput(await reducer.reduce(event, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
            if notification.method == "error" {
                errorID = try XCTUnwrap(conversation.messages(for: "thread-failure-reason").last).id
            }
        }
        let messages = conversation.messages(for: "thread-failure-reason")
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.first?.content, "First tail")
        XCTAssertEqual(messages.first?.sendStatus, .confirmed)
        XCTAssertEqual(messages.first?.turnLifecycle, .failed)
        XCTAssertEqual(messages.last?.id, errorID)
        XCTAssertEqual(messages.last?.kind, .error)
        XCTAssertTrue(messages.last?.content.contains(failureReasonTestMessage) == true)
    }

    func testFailedCompletionWithoutAssistantRejectsDuplicateAndStaleErrorChanges() async throws {
        let conversation = ConversationStore()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: conversation, logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        let reducer = EventReducer()
        var projector = CodexAppServerEventProjector()
        _ = projector.project(failureReasonTestCompletion(failureReasonTestTurn()))
        let terminal = try XCTUnwrap(projector.project(failureReasonTestCompletion(failureReasonTestTurn())))
        guard case .turnCompleted(let metadata) = terminal else { return XCTFail("Expected completion") }
        store.applyEventReducerOutput(await reducer.reduce(terminal, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
        let messages = conversation.messages(for: "thread-failure-reason")
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.kind, .error)
        XCTAssertEqual(messages.first?.turnLifecycle, .failed)
        XCTAssertTrue(messages.first?.content.contains(failureReasonTestMessage) == true)
        let sequence = try XCTUnwrap(metadata.seq)
        for replaySequence in [sequence, sequence - 1] {
            let replay = AgentEvent.turnCompleted(AgentEventMetadata(
                seq: replaySequence, sessionID: metadata.sessionID, turnID: metadata.turnID,
                itemID: metadata.itemID, messageID: metadata.messageID, clientMessageID: nil,
                revision: (metadata.revision ?? 0) + 1, createdAt: Date(), turnLifecycle: .failed,
                turnError: AgentErrorPayload(message: "Stale replacement must be rejected", code: nil, retryable: false)
            ))
            store.applyEventReducerOutput(await reducer.reduce(replay, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
            XCTAssertEqual(conversation.messages(for: "thread-failure-reason"), messages)
            XCTAssertEqual(conversation.lastSeenSeq(for: "thread-failure-reason"), sequence)
        }
    }

    func testTerminalCompletionWithoutFailureReasonStillConfirmsAssistant() async throws {
        for (status, lifecycle) in [
            ("failed", ConversationTurnLifecycle.failed), ("completed", .completed), ("interrupted", .interrupted)
        ] {
            let conversation = ConversationStore()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: conversation, logStore: LogStore(),
                clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
            )
            let reducer = EventReducer()
            var projector = CodexAppServerEventProjector()
            let delta = CodexAppServerNotification(method: "item/agentMessage/delta", params: .object([
                "threadId": .string("thread-failure-reason"), "turnId": .string("turn-failure-reason"),
                "delta": .string("Partial reply")
            ]))
            let streamed = try XCTUnwrap(projector.project(delta))
            store.applyEventReducerOutput(await reducer.reduce(streamed, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
            XCTAssertEqual(conversation.messages(for: "thread-failure-reason").first?.sendStatus, .sending)
            var turn = failureReasonTestTurn()
            turn["status"] = .string(status)
            if status == "failed" { turn["error"] = .null }
            let terminal = try XCTUnwrap(projector.project(failureReasonTestCompletion(turn)))
            store.applyEventReducerOutput(await reducer.reduce(terminal, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
            let messages = conversation.messages(for: "thread-failure-reason")
            XCTAssertEqual(messages.count, 1)
            XCTAssertEqual(messages.first?.role, .assistant)
            XCTAssertEqual(messages.first?.content, "Partial reply")
            XCTAssertEqual(messages.first?.sendStatus, .confirmed)
            XCTAssertEqual(messages.first?.turnLifecycle, lifecycle)
        }
    }

    func testLegacyUnsequencedFailedCompletionKeepsAssistantAndErrorOnReplay() async throws {
        let conversation = ConversationStore()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: conversation, logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        let reducer = EventReducer()
        let streamed = try JSONDecoder().decode(AgentEvent.self, from: Data(#"{"type":"assistant_delta","session_id":"legacy-thread","turn_id":"legacy-turn","message_id":"legacy-assistant","delta":{"text":"Partial reply","role":"assistant"}}"#.utf8))
        let terminal = try JSONDecoder().decode(AgentEvent.self, from: Data(#"{"type":"turn_completed","meta":{"session_id":"legacy-thread","turn_id":"legacy-turn","message_id":"legacy-assistant","turn_lifecycle":"failed","turn_error":{"message":"Account error"}}}"#.utf8))
        store.applyEventReducerOutput(await reducer.reduce(streamed, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
        let output = await reducer.reduce(terminal, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0)
        store.applyEventReducerOutput(output)
        let messages = conversation.messages(for: "legacy-thread")
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.first?.sendStatus, .confirmed)
        XCTAssertEqual(messages.first?.content, "Partial reply")
        XCTAssertEqual(messages.last?.kind, .error)
        XCTAssertTrue(messages.last?.content.contains("Account error") == true)
        XCTAssertEqual(messages.map(\.turnLifecycle), [.failed, .failed])
        store.applyEventReducerOutput(output)
        XCTAssertEqual(conversation.messages(for: "legacy-thread").map(\.id), messages.map(\.id))
        XCTAssertNil(conversation.lastSeenSeq(for: "legacy-thread"))
    }

    func testTurnFailureReasonMergesLiveHistoryAndRepeatedNotifications() async throws {
        let conversation = ConversationStore()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: conversation,
            logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        let reducer = EventReducer()
        var projector = CodexAppServerEventProjector()
        let turn = failureReasonTestTurn()
        let separateError = CodexAppServerNotification(method: "error", params: .object([
            "threadId": .string("thread-failure-reason"),
            "turnId": .string("turn-failure-reason"),
            "error": turn["error"]!,
            "willRetry": .bool(false)
        ]))
        for notification in [separateError, failureReasonTestCompletion(turn)] {
            let event = try XCTUnwrap(projector.project(notification))
            store.applyEventReducerOutput(await reducer.reduce(event, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
        }
        let original = try XCTUnwrap(conversation.messages(for: "thread-failure-reason").first)
        XCTAssertEqual(conversation.messages(for: "thread-failure-reason").count, 1)

        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        let history = await runtime.historyMessages(
            fromTurns: [turn], sessionID: "thread-failure-reason", snapshotReadAt: Date()
        )
        conversation.setHistory(history, sessionID: "thread-failure-reason")
        conversation.setHistory(history, sessionID: "thread-failure-reason")
        let replay = try XCTUnwrap(projector.project(failureReasonTestCompletion(turn)))
        store.applyEventReducerOutput(await reducer.reduce(replay, fallbackSessionID: "wrong-thread", outputIdleClearDelay: 0))
        let messages = conversation.messages(for: "thread-failure-reason")
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.id, original.id)
        XCTAssertEqual(messages.first?.turnLifecycle, .failed)
        XCTAssertTrue(messages.first?.content.contains(failureReasonTestMessage) == true)
        guard case .message(let visibleError) = try XCTUnwrap(ConversationTimelineItemBuilder.items(from: messages).first) else {
            return XCTFail("错误原因不能折叠进已处理组")
        }
        XCTAssertEqual(visibleError.kind, .error)
    }

    func testHistoricalFailedTurnShowsReasonAfterUserItem() async throws {
        var turn = failureReasonTestTurn()
        turn["items"] = .array([.object([
            "id": .string("failure-user"), "type": .string("userMessage"),
            "content": .array([.object(["type": .string("text"), "text": .string("test")])])
        ])])
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        let history = await runtime.historyMessages(
            fromTurns: [turn], sessionID: "thread-failure-reason", snapshotReadAt: Date()
        )
        XCTAssertEqual(history.map(\.kind), [.message, .error])
        XCTAssertEqual(history.map(\.role), ["user", "system"])
        XCTAssertEqual(history.last?.createdAt, Date(timeIntervalSince1970: 200))
        XCTAssertTrue(history.last?.content.contains(failureReasonTestMessage) == true)
        XCTAssertGreaterThan(try XCTUnwrap(history.last?.timelineOrdinal), try XCTUnwrap(history.first?.timelineOrdinal))
    }

    func testTurnFailureReasonIgnoresEmptyErrorsAndNonFailedTurns() async throws {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        let cases: [(String, CodexAppServerJSONValue)] = [
            ("failed", .null), ("failed", .string(" \n ")),
            ("failed", .object(["message": .string(" ")])),
            ("completed", .object(["message": .string(failureReasonTestMessage)])),
            ("interrupted", .object(["message": .string(failureReasonTestMessage)]))
        ]
        for (status, error) in cases {
            var turn = failureReasonTestTurn()
            turn["status"] = .string(status)
            turn["error"] = error
            var projector = CodexAppServerEventProjector()
            guard case .turnCompleted(let metadata) = try XCTUnwrap(projector.project(failureReasonTestCompletion(turn))) else {
                return XCTFail("Expected completion")
            }
            XCTAssertNil(metadata.turnError)
            let history = await runtime.historyMessages(
                fromTurns: [turn], sessionID: "thread-failure-reason", snapshotReadAt: Date()
            )
            XCTAssertTrue(history.isEmpty)
        }
    }

    func testHistoricalTurnErrorSupportsStringAndClaudeRecovery() async throws {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        var turn = failureReasonTestTurn()
        turn["error"] = .string("  \(failureReasonTestMessage)\n")
        let stringHistory = await runtime.historyMessages(
            fromTurns: [turn], sessionID: "thread-failure-reason", snapshotReadAt: Date()
        )
        XCTAssertEqual(stringHistory.first?.content, L10n.format("ui.run_error_value", failureReasonTestMessage))
        turn["error"] = .object([
            "message": .string("Failed to authenticate"),
            "code": .string(ClaudeAuthenticationRecovery.errorCode)
        ])
        let recoveryHistory = await runtime.historyMessages(
            fromTurns: [turn], sessionID: "thread-failure-reason", snapshotReadAt: Date()
        )
        XCTAssertEqual(recoveryHistory.first?.content, ClaudeAuthenticationRecovery.recoveryMessage)
        XCTAssertTrue(recoveryHistory.first?.activityPayload?.isClaudeAuthenticationRecovery == true)
    }

    func testTurnErrorMetadataRemainsCompatibleWithOlderEvents() throws {
        let legacyData = Data(#"{"session_id":"thread-failure-reason","turn_id":"turn-failure-reason","turn_lifecycle":"failed"}"#.utf8)
        let legacy = try JSONDecoder().decode(AgentEventMetadata.self, from: legacyData)
        XCTAssertNil(legacy.turnError)
        let updated = legacy.withTurnLifecycle(.failed, error: AgentErrorPayload(
            message: failureReasonTestMessage, code: nil, retryable: false
        ))
        let decoded = try JSONDecoder().decode(AgentEventMetadata.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(decoded, updated)
    }

    private var failureReasonTestMessage: String {
        "The 'gpt-6.1-sol' model is not supported when using Codex with a ChatGPT account."
    }

    private func failureReasonTestTurn() -> [String: CodexAppServerJSONValue] {
        [
            "id": .string("turn-failure-reason"), "status": .string("failed"),
            "startedAt": .int(100), "completedAt": .int(200), "items": .array([]),
            "error": .object(["message": .string(failureReasonTestMessage)])
        ]
    }

    private func failureReasonTestCompletion(_ turn: [String: CodexAppServerJSONValue]) -> CodexAppServerNotification {
        CodexAppServerNotification(method: "turn/completed", params: .object([
            "threadId": .string("thread-failure-reason"), "turn": .object(turn)
        ]))
    }

    func testO21ToolOutputFoldingBoundariesAndRoundTrip() {
        let exact20Lines = (1...20).map { "line-\($0)" }.joined(separator: "\n")
        let exact20LinesTrailingNewline = exact20Lines + "\n"
        let folded20 = ConversationOutputFoldingPolicy.evaluate(exact20Lines, kind: .toolOutput)
        XCTAssertFalse(folded20.isFoldable, "工具输出恰好 20 行不应折叠")
        XCTAssertEqual(folded20.displayedText(isExpanded: false), exact20Lines)
        XCTAssertFalse(
            ConversationOutputFoldingPolicy.evaluate(exact20LinesTrailingNewline, kind: .toolOutput).isFoldable,
            "带结尾换行的 20 行工具输出不应折叠"
        )

        let lines21 = (1...21).map { "line-\($0)" }.joined(separator: "\n")
        let folded21 = ConversationOutputFoldingPolicy.evaluate(lines21, kind: .toolOutput)
        XCTAssertTrue(folded21.isFoldable, "工具输出 21 行应默认折叠")
        XCTAssertEqual(folded21.collapsedText, exact20Lines)
        XCTAssertEqual(folded21.hiddenLineCount, 1)
        XCTAssertFalse(folded21.collapsedText.contains("line-21"), "禁止首尾拼贴，不得包含尾行")
        XCTAssertEqual(folded21.displayedText(isExpanded: false), exact20Lines)
        XCTAssertEqual(folded21.displayedText(isExpanded: true), lines21)
        XCTAssertEqual(folded21.displayedText(isExpanded: false), exact20Lines)

        let exact2000Chars = String(repeating: "a", count: 2_000)
        XCTAssertFalse(
            ConversationOutputFoldingPolicy.evaluate(exact2000Chars, kind: .toolOutput).isFoldable,
            "工具输出恰好 2,000 字符不应折叠"
        )

        let chars2001 = String(repeating: "a", count: 2_000) + "Z"
        let foldedChars = ConversationOutputFoldingPolicy.evaluate(chars2001, kind: .toolOutput)
        XCTAssertTrue(foldedChars.isFoldable, "工具输出 2,001 字符应默认折叠")
        XCTAssertEqual(foldedChars.collapsedText.count, 2_000)
        XCTAssertEqual(foldedChars.hiddenCharacterCount, 1)
        XCTAssertFalse(foldedChars.collapsedText.contains("Z"), "超字符折叠应为纯前缀裁剪")
        XCTAssertEqual(foldedChars.displayedText(isExpanded: true), chars2001)
        XCTAssertEqual(foldedChars.displayedText(isExpanded: false), exact2000Chars)

        let longLinesAndChars = (1...25).map { "L\($0)-" + String(repeating: "x", count: 150) }.joined(separator: "\n")
        let foldedBoth = ConversationOutputFoldingPolicy.evaluate(longLinesAndChars, kind: .toolOutput)
        XCTAssertTrue(foldedBoth.isFoldable)
        XCTAssertLessThanOrEqual(ConversationOutputFoldingPolicy.logicalLines(in: foldedBoth.collapsedText).count, 20)
        XCTAssertLessThanOrEqual(foldedBoth.collapsedText.count, 2_000)
    }

    func testO21ReasoningFoldingBoundariesAndRoundTrip() {
        // 30 行且超过 2,000 字符：reasoning 按 30 行阈值判定，不应用工具输出的 2,000 字符阈值。
        let exact30Lines = (1...30).map { "step-\($0)-" + String(repeating: "思", count: 80) }.joined(separator: "\n")
        let folded30 = ConversationOutputFoldingPolicy.evaluate(exact30Lines, kind: .reasoning)
        XCTAssertFalse(folded30.isFoldable, "reasoning 恰好 30 行不应折叠")
        XCTAssertEqual(folded30.displayedText(isExpanded: false), exact30Lines)

        let lines31 = exact30Lines + "\nstep-31-tail"
        let folded31 = ConversationOutputFoldingPolicy.evaluate(lines31, kind: .reasoning)
        XCTAssertTrue(folded31.isFoldable, "reasoning 31 行应默认折叠（严格 O21 30 行，非 60 行）")
        XCTAssertEqual(folded31.collapsedText, exact30Lines)
        XCTAssertEqual(folded31.hiddenLineCount, 1)
        XCTAssertFalse(folded31.collapsedText.contains("step-31-tail"), "禁止首尾拼贴")
        XCTAssertEqual(folded31.displayedText(isExpanded: true), lines31)
        XCTAssertEqual(folded31.displayedText(isExpanded: false), exact30Lines)
    }

    func testO21SingleHunkAndMultiHunkFoldingBoundariesAndRoundTrip() {
        func makeHunk(index: Int, bodyLineCount: Int) -> String {
            let body = (1...bodyLineCount).map { "+h\(index)-line-\($0)" }.joined(separator: "\n")
            return "@@ -\(index * 100),\(bodyLineCount) +\(index * 100),\(bodyLineCount) @@\n\(body)"
        }

        // 单 hunk 恰好 40 行：不折叠
        let exact40Hunk = "sample.swift\n" + makeHunk(index: 1, bodyLineCount: 40)
        let folded40 = ConversationOutputFoldingPolicy.evaluate(exact40Hunk, kind: .diff)
        XCTAssertFalse(folded40.isFoldable, "单 hunk 恰好 40 行不应折叠")
        XCTAssertEqual(folded40.totalHunkCount, 1)
        XCTAssertEqual(folded40.hiddenHunkCount, 0)

        // 单 hunk 41 行：折叠并保留前 40 行
        let lines41Hunk = "sample.swift\n" + makeHunk(index: 1, bodyLineCount: 41)
        let folded41 = ConversationOutputFoldingPolicy.evaluate(lines41Hunk, kind: .diff)
        XCTAssertTrue(folded41.isFoldable, "单 hunk 41 行应默认折叠")
        XCTAssertEqual(folded41.totalHunkCount, 1)
        XCTAssertEqual(folded41.hiddenHunkCount, 0)
        XCTAssertEqual(folded41.hiddenLineCount, 1)
        XCTAssertTrue(folded41.collapsedText.contains("+h1-line-40"))
        XCTAssertFalse(folded41.collapsedText.contains("+h1-line-41"))
        XCTAssertEqual(folded41.displayedText(isExpanded: true), lines41Hunk)
        XCTAssertEqual(folded41.displayedText(isExpanded: false), folded41.collapsedText)

        // multi-hunk 恰好 3 个 hunk（每个 40 行）：不折叠
        let exact3Hunks = "multi.swift\n" + (1...3).map { makeHunk(index: $0, bodyLineCount: 40) }.joined(separator: "\n")
        let folded3 = ConversationOutputFoldingPolicy.evaluate(exact3Hunks, kind: .diff)
        XCTAssertFalse(folded3.isFoldable, "multi-hunk 恰好 3 个 hunk 且均 <=40 行不应折叠")
        XCTAssertEqual(folded3.totalHunkCount, 3)
        XCTAssertEqual(folded3.hiddenHunkCount, 0)

        // multi-hunk 3 个 hunk 但第 2 个 hunk 41 行：折叠超长 hunk
        let threeHunksOneLong = "multi.swift\n" + [
            makeHunk(index: 1, bodyLineCount: 5),
            makeHunk(index: 2, bodyLineCount: 41),
            makeHunk(index: 3, bodyLineCount: 5),
        ].joined(separator: "\n")
        let foldedThreeOneLong = ConversationOutputFoldingPolicy.evaluate(threeHunksOneLong, kind: .diff)
        XCTAssertTrue(foldedThreeOneLong.isFoldable)
        XCTAssertEqual(foldedThreeOneLong.totalHunkCount, 3)
        XCTAssertEqual(foldedThreeOneLong.hiddenHunkCount, 0)
        XCTAssertEqual(foldedThreeOneLong.hiddenLineCount, 1)
        XCTAssertTrue(foldedThreeOneLong.collapsedText.contains("+h2-line-40"))
        XCTAssertFalse(foldedThreeOneLong.collapsedText.contains("+h2-line-41"))
        XCTAssertTrue(foldedThreeOneLong.collapsedText.contains("+h3-line-5"))

        // multi-hunk 4 个 hunk（跨两文件）：仅展示前 3 个 hunk，且第 4 个 hunk 的文件头不泄露
        let fourHunksMultiFile = [
            "diff --git a/First.swift b/First.swift",
            "--- a/First.swift",
            "+++ b/First.swift",
            makeHunk(index: 1, bodyLineCount: 3),
            makeHunk(index: 2, bodyLineCount: 3),
            makeHunk(index: 3, bodyLineCount: 3),
            "diff --git a/Second.swift b/Second.swift",
            "--- a/Second.swift",
            "+++ b/Second.swift",
            makeHunk(index: 4, bodyLineCount: 3),
        ].joined(separator: "\n")
        let folded4 = ConversationOutputFoldingPolicy.evaluate(fourHunksMultiFile, kind: .diff)
        XCTAssertTrue(folded4.isFoldable, "multi-hunk 4 个 hunk 应默认仅展示前 3 个")
        XCTAssertEqual(folded4.totalHunkCount, 4)
        XCTAssertEqual(folded4.hiddenHunkCount, 1)
        XCTAssertTrue(folded4.collapsedText.contains("+h3-line-3"))
        XCTAssertFalse(folded4.collapsedText.contains("+h4-line-1"))
        XCTAssertFalse(folded4.collapsedText.contains("Second.swift"), "隐藏的第 4 个 hunk 所属文件头不应残留在折叠态")
        XCTAssertEqual(folded4.displayedText(isExpanded: true), fourHunksMultiFile)
        XCTAssertEqual(folded4.displayedText(isExpanded: false), folded4.collapsedText)
    }

    func testO21MessageTextDocumentFoldedDiffCodeBlockAndKindClassification() {
        let tokens = ThemeStore().tokens(for: .light)
        let style = MessageTextStyle(
            markdown: MarkdownStyle.make(role: .assistant, colorScheme: .light, fontScale: 1, tokens: tokens)
        )

        let swiftBlock = MarkdownBlock(
            id: 1,
            sourceByteRange: nil,
            kind: .codeBlock(language: "swift", code: (1...50).map { "let v\($0) = \($0)" }.joined(separator: "\n"))
        )
        XCTAssertNil(MessageTextDocument.foldableDiffBlock(for: swiftBlock), "普通非 diff 代码块不走 diff hunk 折叠")

        let shortDiff = "@@ -1,3 +1,3 @@\n-a\n+b\n c"
        let shortDiffBlock = MarkdownBlock(id: 2, sourceByteRange: nil, kind: .codeBlock(language: "diff", code: shortDiff))
        XCTAssertNil(MessageTextDocument.foldableDiffBlock(for: shortDiffBlock))

        let longDiff = (1...4).map { idx in
            "@@ -\(idx),2 +\(idx),2 @@\n-old-\(idx)\n+new-\(idx)"
        }.joined(separator: "\n")
        let longDiffBlock = MarkdownBlock(id: 3, sourceByteRange: nil, kind: .codeBlock(language: "diff", code: longDiff))
        let foldable = MessageTextDocument.foldableDiffBlock(for: longDiffBlock)
        XCTAssertNotNil(foldable)
        XCTAssertEqual(foldable?.folding.totalHunkCount, 4)
        XCTAssertEqual(foldable?.folding.hiddenHunkCount, 1)

        let collapsedDoc = MessageTextDocument.foldedDiffCodeBlock(
            language: "diff",
            code: longDiff,
            isExpanded: false,
            style: style
        )
        let expandedDoc = MessageTextDocument.foldedDiffCodeBlock(
            language: "diff",
            code: longDiff,
            isExpanded: true,
            style: style
        )
        XCTAssertTrue(collapsedDoc.folding.isFoldable)
        XCTAssertLessThan(collapsedDoc.document.text.length, expandedDoc.document.text.length)
        XCTAssertFalse(collapsedDoc.document.text.string.contains("+new-4"))
        XCTAssertTrue(expandedDoc.document.text.string.contains("+new-4"))

        let reasoningMessage = ConversationMessage(
            role: .system,
            kind: .reasoningSummary,
            content: "thinking",
            activityPayload: ConversationActivityPayload(category: .thinking, displayTitle: "Thinking")
        )
        let diffMessage = ConversationMessage(
            role: .system,
            kind: .fileChangeSummary,
            content: shortDiff,
            activityPayload: ConversationActivityPayload(category: .editFile, displayTitle: "Edit")
        )
        let commandMessage = ConversationMessage(
            role: .system,
            kind: .commandSummary,
            content: "stdout",
            activityPayload: ConversationActivityPayload(category: .runCommand, displayTitle: "Run")
        )
        XCTAssertEqual(ConversationOutputFoldingPolicy.kind(for: reasoningMessage, text: "thinking"), .reasoning)
        XCTAssertEqual(ConversationOutputFoldingPolicy.kind(for: diffMessage, text: shortDiff), .diff)
        XCTAssertEqual(ConversationOutputFoldingPolicy.kind(for: commandMessage, text: "stdout"), .toolOutput)
        XCTAssertEqual(ConversationOutputFoldingPolicy.kind(for: commandMessage, text: shortDiff), .diff)
    }

    func testO21FoldedDiffCodeBlockPreservesFullSourceForCopyAction() throws {
        let tokens = ThemeStore().tokens(for: .light)
        let style = MessageTextStyle(
            markdown: MarkdownStyle.make(role: .assistant, colorScheme: .light, fontScale: 1, tokens: tokens)
        )

        // 4 个 hunk 的 diff 折叠态仅渲染前 3 个 hunk，但 codeBlocks.text 必须保留完整 4 个 hunk 供复制按钮使用。
        let fourHunkDiff = (1...4).map { idx in
            "@@ -\(idx * 10),2 +\(idx * 10),2 @@\n-old-\(idx)\n+new-\(idx)"
        }.joined(separator: "\n")
        let foldedFourHunks = ConversationOutputFoldingPolicy.evaluate(fourHunkDiff, kind: .diff)
        XCTAssertTrue(foldedFourHunks.isFoldable)

        let contentDoc = MessageTextContent.foldedDiffCodeBlock(
            language: "diff",
            displayedCode: foldedFourHunks.collapsedText,
            fullCode: foldedFourHunks.fullText
        ).document(style: style)
        XCTAssertFalse(contentDoc.text.string.contains("+new-4"), "折叠渲染正文不应包含第 4 个 hunk")
        XCTAssertEqual(try XCTUnwrap(contentDoc.codeBlocks.first).text, fourHunkDiff, "折叠态复制源码必须保留完整 4 个 hunk")

        // 单 hunk 45 行折叠态仅渲染前 40 行，但 codeBlocks.text 必须保留完整补丁避免破坏 patch header/body 一致性。
        let singleLongHunk = "@@ -1,45 +1,45 @@\n" + (1...45).map { "+line-\($0)" }.joined(separator: "\n")
        let helperDoc = MessageTextDocument.foldedDiffCodeBlock(
            language: "diff",
            code: singleLongHunk,
            isExpanded: false,
            style: style
        )
        XCTAssertTrue(helperDoc.folding.isFoldable)
        XCTAssertFalse(helperDoc.document.text.string.contains("+line-41"))
        XCTAssertEqual(try XCTUnwrap(helperDoc.document.codeBlocks.first).text, singleLongHunk)
    }

    func testO21FoldingHandlesCRLFAndCRLineEndingsAcrossAllCategories() {
        XCTAssertTrue(ConversationOutputFoldingPolicy.logicalLines(in: "\r\n").isEmpty)
        XCTAssertEqual(
            ConversationOutputFoldingPolicy.logicalLines(in: "a\r\n\r\nb\r\n").map(String.init),
            ["a", "", "b"]
        )
        XCTAssertEqual(
            ConversationOutputFoldingPolicy.logicalLines(in: "x\ry\nz\r\n").map(String.init),
            ["x", "y", "z"]
        )

        // 工具输出：CRLF 20 行不折叠，25 行折叠至 20 行
        let crlf20 = (1...20).map { "line-\($0)" }.joined(separator: "\r\n") + "\r\n"
        XCTAssertFalse(
            ConversationOutputFoldingPolicy.evaluate(crlf20, kind: .toolOutput).isFoldable,
            "CRLF 20 行工具输出不应折叠"
        )
        let crlf25 = (1...25).map { "line-\($0)" }.joined(separator: "\r\n") + "\r\n"
        let foldedCrlf25 = ConversationOutputFoldingPolicy.evaluate(crlf25, kind: .toolOutput)
        XCTAssertTrue(foldedCrlf25.isFoldable, "CRLF 25 行工具输出必须触发 O21 20 行折叠")
        XCTAssertEqual(foldedCrlf25.totalLineCount, 25)
        XCTAssertEqual(foldedCrlf25.hiddenLineCount, 5)
        XCTAssertTrue(foldedCrlf25.collapsedText.contains("line-20"))
        XCTAssertFalse(foldedCrlf25.collapsedText.contains("line-21"))
        XCTAssertEqual(foldedCrlf25.displayedText(isExpanded: true), crlf25)

        // reasoning：CRLF 30 行不折叠，31 行折叠至 30 行
        let crlfReasoning30 = (1...30).map { "think-\($0)" }.joined(separator: "\r\n")
        XCTAssertFalse(ConversationOutputFoldingPolicy.evaluate(crlfReasoning30, kind: .reasoning).isFoldable)
        let crlfReasoning31 = crlfReasoning30 + "\r\nthink-31"
        let foldedCrlfReasoning = ConversationOutputFoldingPolicy.evaluate(crlfReasoning31, kind: .reasoning)
        XCTAssertTrue(foldedCrlfReasoning.isFoldable)
        XCTAssertEqual(foldedCrlfReasoning.hiddenLineCount, 1)
        XCTAssertFalse(foldedCrlfReasoning.collapsedText.contains("think-31"))

        // 单 hunk：CRLF 40 行不折叠，41 行折叠至 40 行
        let crlfHunk40 = "@@ -1,40 +1,40 @@\r\n" + (1...40).map { "+c\($0)" }.joined(separator: "\r\n") + "\r\n"
        XCTAssertFalse(ConversationOutputFoldingPolicy.evaluate(crlfHunk40, kind: .diff).isFoldable)
        let crlfHunk41 = "@@ -1,41 +1,41 @@\r\n" + (1...41).map { "+c\($0)" }.joined(separator: "\r\n") + "\r\n"
        let foldedCrlfHunk41 = ConversationOutputFoldingPolicy.evaluate(crlfHunk41, kind: .diff)
        XCTAssertTrue(foldedCrlfHunk41.isFoldable)
        XCTAssertEqual(foldedCrlfHunk41.totalHunkCount, 1)
        XCTAssertEqual(foldedCrlfHunk41.hiddenLineCount, 1)
        XCTAssertFalse(foldedCrlfHunk41.collapsedText.contains("+c41"))

        // multi-hunk：CRLF 3 个 hunk 不折叠，4 个 hunk 折叠至前 3 个
        let crlf3Hunks = (1...3).map { idx in
            "@@ -\(idx),2 +\(idx),2 @@\r\n-a\(idx)\r\n+b\(idx)"
        }.joined(separator: "\r\n") + "\r\n"
        let foldedCrlf3 = ConversationOutputFoldingPolicy.evaluate(crlf3Hunks, kind: .diff)
        XCTAssertFalse(foldedCrlf3.isFoldable)
        XCTAssertEqual(foldedCrlf3.totalHunkCount, 3)

        let crlf4Hunks = (1...4).map { idx in
            "@@ -\(idx),2 +\(idx),2 @@\r\n-a\(idx)\r\n+b\(idx)"
        }.joined(separator: "\r\n") + "\r\n"
        let foldedCrlf4 = ConversationOutputFoldingPolicy.evaluate(crlf4Hunks, kind: .diff)
        XCTAssertTrue(foldedCrlf4.isFoldable, "CRLF 4 个 hunk 必须触发 multi-hunk 前 3 个折叠")
        XCTAssertEqual(foldedCrlf4.totalHunkCount, 4)
        XCTAssertEqual(foldedCrlf4.hiddenHunkCount, 1)
        XCTAssertTrue(foldedCrlf4.collapsedText.contains("+b3"))
        XCTAssertFalse(foldedCrlf4.collapsedText.contains("+b4"))
    }
}
