import BasicCatalog
import Combine
import CryptoKit
import Foundation
import XCTest
@testable import MimiRemote

final class A2UIIntegrationTests: XCTestCase {
    private let validBlockID = "0123456789abcdef0123456789abcdef"
    private let validArtifactID = "fedcba9876543210fedcba9876543210"
    private let validItem = HTMLArtifact.Item(turnID: "turn-1", itemID: "item-1")!

    func testCatalogNegotiationHeadersAcrossAllRuntimes() throws {
        let codexURL = URL(string: "wss://host.invalid/api/app-server/ws")!
        let claudeURL = URL(string: "wss://host.invalid/api/app-server/ws?runtime=claude")!
        let agyURL = URL(string: "wss://host.invalid/api/app-server/ws?runtime=agy")!
        let deepseekURL = URL(string: "wss://host.invalid/api/app-server/ws?runtime=deepseek")!

        // 未协商 a2ui_artifact_v1：Codex 省略能力头保持旧网关兼容；Claude/Agy 不建绑定。
        let codexLegacy = try XCTUnwrap(CodexHTMLCatalog(gateway: codexURL, allowsA2UI: false))
        XCTAssertEqual(codexLegacy.binding.count, 64)
        XCTAssertNil(codexLegacy.capabilitiesHeader)
        XCTAssertFalse(codexLegacy.allowsA2UI)
        XCTAssertNil(CodexHTMLCatalog(gateway: claudeURL, allowsA2UI: false))
        XCTAssertNil(CodexHTMLCatalog(gateway: agyURL, allowsA2UI: false))

        // 协商启用 a2ui_artifact_v1：Codex 同时声明 HTML+A2UI，Claude/Agy 仅声明 A2UI，DeepSeek 拒绝。
        let codexA2UI = try XCTUnwrap(CodexHTMLCatalog(gateway: codexURL, allowsA2UI: true))
        XCTAssertEqual(codexA2UI.capabilitiesHeader, "interactive_artifact_v1, a2ui_artifact_v1")
        XCTAssertTrue(codexA2UI.allowsA2UI)

        let claudeA2UI = try XCTUnwrap(CodexHTMLCatalog(gateway: claudeURL, allowsA2UI: true))
        XCTAssertEqual(claudeA2UI.capabilitiesHeader, "a2ui_artifact_v1")
        XCTAssertTrue(claudeA2UI.allowsA2UI)

        let agyA2UI = try XCTUnwrap(CodexHTMLCatalog(gateway: agyURL, allowsA2UI: true))
        XCTAssertEqual(agyA2UI.capabilitiesHeader, "a2ui_artifact_v1")
        XCTAssertTrue(agyA2UI.allowsA2UI)

        XCTAssertNil(CodexHTMLCatalog(gateway: deepseekURL, allowsA2UI: true))
    }

    func testCatalogRecordsLiveAndHistoryA2UIBlocksAndRejectsInvalid() throws {
        let codexURL = URL(string: "wss://host.invalid/api/app-server/ws")!
        let claudeURL = URL(string: "wss://host.invalid/api/app-server/ws?runtime=claude")!
        var catalog = try XCTUnwrap(CodexHTMLCatalog(gateway: codexURL, allowsA2UI: true))
        var claudeCatalog = try XCTUnwrap(CodexHTMLCatalog(gateway: claudeURL, allowsA2UI: true))
        var legacyCatalog = try XCTUnwrap(CodexHTMLCatalog(gateway: codexURL, allowsA2UI: false))

        let htmlBlockID = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let htmlArtifactID = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let validA2UIBlock: [String: Any] = [
            "blockId": validBlockID,
            "artifactId": validArtifactID,
            "threadId": "thread-1",
            "turnId": "turn-1",
            "itemId": "item-1",
            "anchor": 0,
            "kind": "a2ui",
            "relativePath": "plans/options.a2ui.jsonl"
        ]
        let validHTMLBlock: [String: Any] = [
            "blockId": htmlBlockID,
            "artifactId": htmlArtifactID,
            "threadId": "thread-1",
            "turnId": "turn-1",
            "itemId": "item-1",
            "anchor": 0,
            "kind": "html"
        ]

        // Codex 上同一条消息同时包含 HTML 与 A2UI 块互不干扰，且通知正文不泄露 artifactId。
        let mixedEvent: [String: Any] = [
            "method": "item/completed",
            "params": [
                "threadId": "thread-1",
                "turnId": "turn-1",
                "item": [
                    "id": "item-1",
                    "type": "agentMessage",
                    "phase": "final_answer",
                    "status": "completed",
                    "text": "<mimi-visualization id=\"\(htmlBlockID)\"></mimi-visualization>\nSee `plans/options.a2ui.jsonl`."
                ]
            ],
            "mimiPresentation": ["blocks": [validHTMLBlock, validA2UIBlock]]
        ]
        let mixedFrame = try JSONDecoder().decode(
            CodexInboundFrame.self,
            from: JSONSerialization.data(withJSONObject: mixedEvent)
        )
        let granted = catalog.record(mixedFrame)
        XCTAssertEqual(granted.count, 1)
        XCTAssertEqual(granted[0].relativePath, "plans/options.a2ui.jsonl")
        XCTAssertNotNil(catalog.access(sessionID: "thread-1", item: validItem, blockID: htmlBlockID))
        XCTAssertEqual(
            catalog.a2uiAccess(sessionID: "thread-1", item: validItem, blockID: validBlockID)?.artifactID,
            validArtifactID
        )
        if case .notification(let note) = mixedFrame.message {
            let encoded = try JSONEncoder().encode(note)
            XCTAssertNil(encoded.range(of: Data(validArtifactID.utf8)))
        } else {
            XCTFail("Expected notification")
        }

        // 未协商 catalog 绝不记录 A2UI 块。
        XCTAssertTrue(legacyCatalog.record(mixedFrame).isEmpty)
        XCTAssertNil(legacyCatalog.a2uiAccess(sessionID: "thread-1", item: validItem, blockID: validBlockID))

        // Claude 通道省略 phase/status 同样放行 A2UI，且忽略 HTML 块。
        let claudeLive: [String: Any] = [
            "method": "item/completed",
            "params": [
                "threadId": "thread-c",
                "turnId": "turn-1",
                "item": [
                    "id": "item-1",
                    "type": "agentMessage",
                    "text": "See `plans/options.a2ui.jsonl`."
                ]
            ],
            "mimiPresentation": ["blocks": [
                [
                    "blockId": validBlockID,
                    "artifactId": validArtifactID,
                    "threadId": "thread-c",
                    "turnId": "turn-1",
                    "itemId": "item-1",
                    "anchor": 0,
                    "kind": "a2ui",
                    "relativePath": "plans/options.a2ui.jsonl"
                ]
            ]]
        ]
        let claudeFrame = try JSONDecoder().decode(
            CodexInboundFrame.self,
            from: JSONSerialization.data(withJSONObject: claudeLive)
        )
        XCTAssertEqual(claudeCatalog.record(claudeFrame).count, 1)

        // 历史 RPC：thread/turns/list（completed）、thread/read、thread/items/list 均支持。
        let turnsResponse: [String: Any] = [
            "id": 10,
            "result": [
                "data": [[
                    "id": "turn-hist",
                    "status": "completed",
                    "items": [[
                        "id": "item-hist",
                        "type": "agentMessage",
                        "text": "Pick `forms/rollout.a2ui.jsonl`"
                    ]]
                ]]
            ],
            "mimiPresentation": ["blocks": [[
                "blockId": validBlockID,
                "artifactId": validArtifactID,
                "threadId": "thread-1",
                "turnId": "turn-hist",
                "itemId": "item-hist",
                "anchor": 1,
                "kind": "a2ui",
                "relativePath": "forms/rollout.a2ui.jsonl"
            ]]]
        ]
        let turnsFrame = try JSONDecoder().decode(
            CodexInboundFrame.self,
            from: JSONSerialization.data(withJSONObject: turnsResponse)
        )
        XCTAssertEqual(catalog.record(turnsFrame, method: "thread/turns/list").count, 1)

        // 拒绝 commentary、子代理 parentItemId、失败历史回合、非法路径与越界 anchor。
        let invalidPayloads: [([String: Any], String?)] = [
            ([
                "method": "item/completed",
                "params": [
                    "threadId": "thread-1",
                    "turnId": "turn-bad-1",
                    "item": ["id": "item-1", "type": "agentMessage", "phase": "commentary", "text": "x"]
                ],
                "mimiPresentation": ["blocks": [[
                    "blockId": validBlockID, "artifactId": validArtifactID,
                    "threadId": "thread-1", "turnId": "turn-bad-1", "itemId": "item-1",
                    "anchor": 0, "kind": "a2ui", "relativePath": "a.a2ui.jsonl"
                ]]]
            ], nil),
            ([
                "method": "item/completed",
                "params": [
                    "threadId": "thread-1",
                    "turnId": "turn-bad-2",
                    "parentItemId": "subagent-parent",
                    "item": ["id": "item-1", "type": "agentMessage", "text": "x"]
                ],
                "mimiPresentation": ["blocks": [[
                    "blockId": validBlockID, "artifactId": validArtifactID,
                    "threadId": "thread-1", "turnId": "turn-bad-2", "itemId": "item-1",
                    "anchor": 0, "kind": "a2ui", "relativePath": "a.a2ui.jsonl"
                ]]]
            ], nil),
            ([
                "id": 11,
                "result": [
                    "data": [[
                        "id": "turn-bad-3",
                        "status": "failed",
                        "items": [["id": "item-1", "type": "agentMessage", "text": "x"]]
                    ]]
                ],
                "mimiPresentation": ["blocks": [[
                    "blockId": validBlockID, "artifactId": validArtifactID,
                    "threadId": "thread-1", "turnId": "turn-bad-3", "itemId": "item-1",
                    "anchor": 0, "kind": "a2ui", "relativePath": "a.a2ui.jsonl"
                ]]]
            ], "thread/turns/list"),
            ([
                "method": "item/completed",
                "params": [
                    "threadId": "thread-1",
                    "turnId": "turn-bad-4",
                    "item": ["id": "item-1", "type": "agentMessage", "text": "x"]
                ],
                "mimiPresentation": ["blocks": [[
                    "blockId": validBlockID, "artifactId": validArtifactID,
                    "threadId": "thread-1", "turnId": "turn-bad-4", "itemId": "item-1",
                    "anchor": 0, "kind": "a2ui", "relativePath": "../secret.a2ui.jsonl"
                ]]]
            ], nil),
            ([
                "method": "item/completed",
                "params": [
                    "threadId": "thread-1",
                    "turnId": "turn-bad-5",
                    "item": ["id": "item-1", "type": "agentMessage", "text": "x"]
                ],
                "mimiPresentation": ["blocks": [[
                    "blockId": validBlockID, "artifactId": validArtifactID,
                    "threadId": "thread-1", "turnId": "turn-bad-5", "itemId": "item-1",
                    "anchor": 0, "kind": "a2ui", "relativePath": ".a2ui.jsonl"
                ]]]
            ], nil),
        ]
        for (payload, method) in invalidPayloads {
            let frame = try JSONDecoder().decode(
                CodexInboundFrame.self,
                from: JSONSerialization.data(withJSONObject: payload)
            )
            XCTAssertTrue(catalog.record(frame, method: method).isEmpty)
        }
    }

    func testReaderHandlesFullP03StatusMatrixAndIntegrityChecks() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [A2UIReaderTestProtocol.self]
        let reader = A2UIArtifactReader(configuration: config)
        let access = CodexHTMLAccess(
            binding: String(repeating: "c", count: 64),
            artifactID: validArtifactID
        )
        let expectedBytes = Data(A2UIP0Prompt.writableExampleJSONL.utf8)
        let expectedVersion = Self.sha256Hex(expectedBytes)

        // 200 OK
        let ok = try await reader.read(endpoint: "https://ok.a2ui.invalid", token: "tok", access: access)
        XCTAssertEqual(ok, .loaded(data: expectedBytes, contentVersion: expectedVersion))

        // 204 No Content with knownContentVersion
        let unchanged = try await reader.read(
            endpoint: "https://unchanged.a2ui.invalid",
            token: "tok",
            access: access,
            knownContentVersion: expectedVersion
        )
        XCTAssertEqual(unchanged, .unchanged(contentVersion: expectedVersion))

        // 404 without X-Mimi-Artifact-Error -> .grantNotFound (distinguished from file_not_found & 401)
        let grantMissing = try await reader.read(endpoint: "https://grant-missing.a2ui.invalid", token: "tok", access: access)
        XCTAssertEqual(grantMissing, .grantNotFound)

        // Error matrix
        let expectedFailures: [(String, A2UIArtifactFetchFailure)] = [
            ("file-not-found", .fileNotFound),
            ("too-large", .tooLarge),
            ("stream-overflow", .tooLarge),
            ("busy", .busy(retryAfterSeconds: 3)),
            ("unauthorized", .unauthorized),
            ("wrong-sha", .corrupted),
            ("wrong-mime", .corrupted),
            ("redirect", .unavailable),
        ]
        for (host, expected) in expectedFailures {
            do {
                _ = try await reader.read(endpoint: "https://\(host).a2ui.invalid", token: "tok", access: access)
                XCTFail("Expected \(expected) for \(host)")
            } catch let failure as A2UIArtifactFetchFailure {
                XCTAssertEqual(failure, expected, "Mismatch for \(host)")
            }
        }
    }

    func testRuntimeReadA2UIAcrossCodexClaudeAgyAndStrictRefreshPolicy() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [A2UIReaderTestProtocol.self]

        for provider in ["codex", "claude", "agy"] {
            let transport = A2UIScriptedTransport(
                sessionID: "session-\(provider)",
                turnID: "turn-1",
                itemID: "item-1",
                blockID: validBlockID,
                artifactID: validArtifactID,
                grantOnConnect: true
            )
            let runtime = Self.makeRuntime(
                provider: provider,
                endpoint: "https://ok.a2ui.invalid",
                allowsA2UI: true,
                transport: transport,
                configuration: config
            )
            let result = try await runtime.readA2UIArtifact(
                sessionID: "session-\(provider)",
                item: validItem,
                blockID: validBlockID,
                allowHistoryRefresh: false
            )
            guard case .loaded(let data, _) = result else {
                return XCTFail("Expected loaded payload for \(provider)")
            }
            XCTAssertEqual(data, Data(A2UIP0Prompt.writableExampleJSONL.utf8))
            let expectedCap = provider == "codex"
                ? "interactive_artifact_v1, a2ui_artifact_v1"
                : "a2ui_artifact_v1"
            XCTAssertEqual(transport.capturedCapabilitiesHeader, expectedCap)
            XCTAssertEqual(transport.capturedBindingHeader?.count, 64)
            XCTAssertEqual(transport.historyRefreshCount, 0)
            await runtime.shutdownForHostSwitch()
        }

        // 冷缺失授权：allowHistoryRefresh=false 不发 thread/items/list；allowHistoryRefresh=true 至多发一次并成功。
        let coldTransport = A2UIScriptedTransport(
            sessionID: "session-claude",
            turnID: "turn-1",
            itemID: "item-1",
            blockID: validBlockID,
            artifactID: validArtifactID,
            grantOnConnect: false
        )
        let coldRuntime = Self.makeRuntime(
            provider: "claude",
            endpoint: "https://ok.a2ui.invalid",
            allowsA2UI: true,
            transport: coldTransport,
            configuration: config
        )
        do {
            _ = try await coldRuntime.readA2UIArtifact(
                sessionID: "session-claude",
                item: validItem,
                blockID: validBlockID,
                allowHistoryRefresh: false
            )
            XCTFail("Expected unauthorized without history refresh")
        } catch let failure as A2UIArtifactFetchFailure {
            XCTAssertEqual(failure, .unauthorized)
        }
        XCTAssertEqual(coldTransport.historyRefreshCount, 0)

        let refreshed = try await coldRuntime.readA2UIArtifact(
            sessionID: "session-claude",
            item: validItem,
            blockID: validBlockID,
            allowHistoryRefresh: true
        )
        if case .loaded = refreshed {
            XCTAssertEqual(coldTransport.historyRefreshCount, 1)
        } else {
            XCTFail("Expected loaded after single history refresh")
        }
        await coldRuntime.shutdownForHostSwitch()

        // 429 / 413 / 404 file_not_found / 401 绝不触发历史重放。
        for (host, expected) in [
            ("busy", A2UIArtifactFetchFailure.busy(retryAfterSeconds: 3)),
            ("too-large", .tooLarge),
            ("file-not-found", .fileNotFound),
            ("unauthorized", .unauthorized),
        ] {
            let errTransport = A2UIScriptedTransport(
                sessionID: "session-agy",
                turnID: "turn-1",
                itemID: "item-1",
                blockID: validBlockID,
                artifactID: validArtifactID,
                grantOnConnect: true
            )
            let errRuntime = Self.makeRuntime(
                provider: "agy",
                endpoint: "https://\(host).a2ui.invalid",
                allowsA2UI: true,
                transport: errTransport,
                configuration: config
            )
            do {
                _ = try await errRuntime.readA2UIArtifact(
                    sessionID: "session-agy",
                    item: validItem,
                    blockID: validBlockID,
                    allowHistoryRefresh: true
                )
                XCTFail("Expected failure \(expected)")
            } catch let failure as A2UIArtifactFetchFailure {
                XCTAssertEqual(failure, expected)
            }
            XCTAssertEqual(errTransport.historyRefreshCount, 0, "Must not replay history for \(host)")
            await errRuntime.shutdownForHostSwitch()
        }
    }

    func testHTMLAndA2UIShareConnectionReadSlotAndCancelQueuedRead() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [A2UIReaderTestProtocol.self]
        let htmlBlock = String(repeating: "a", count: 32)
        let htmlArtifact = String(repeating: "b", count: 32)
        let transport = A2UIScriptedTransport(
            sessionID: "session-codex", turnID: "turn-1", itemID: "item-1",
            blockID: validBlockID, artifactID: validArtifactID, grantOnConnect: true
        )
        try transport.injectHTMLGrant(blockID: htmlBlock, artifactID: htmlArtifact)
        let runtime = Self.makeRuntime(
            provider: "codex", endpoint: "https://scripted-by-artifact.a2ui.invalid", allowsA2UI: true,
            transport: transport, configuration: configuration
        )
        let active = try await runtime.ensureConnection()
        let lock = NSLock()
        var requests: [String] = []
        A2UIReaderTestProtocol.setScriptedHandler { id in
            lock.withLock { requests.append(id) }
            return 200
        }
        defer { A2UIReaderTestProtocol.setScriptedHandler(nil) }

        // 先占住网关唯一的位置，确保两种 runtime 入口都进同一队列。
        let gate = AsyncGate()
        let entered = expectation(description: "first read holds slot")
        let cancelling = expectation(description: "active read cancelling")
        let first = Task {
            try await active.withArtifactReadSlot {
                entered.fulfill()
                await withTaskCancellationHandler {
                    await gate.wait()
                } onCancel: {
                    cancelling.fulfill()
                }
            }
        }
        defer { Task { await gate.open() } }
        await fulfillment(of: [entered], timeout: 3)
        let item = validItem
        let block = validBlockID
        let html = Task {
            try await runtime.readHTMLVisualization(sessionID: "session-codex", item: item, blockID: htmlBlock)
        }
        try await waitForArtifactQueue(active, count: 1)
        let cancelled = Task {
            try await runtime.readA2UIArtifact(sessionID: "session-codex", item: item, blockID: block)
        }
        try await waitForArtifactQueue(active, count: 2)
        let form = Task {
            try await runtime.readA2UIArtifact(sessionID: "session-codex", item: item, blockID: block)
        }
        try await waitForArtifactQueue(active, count: 3)
        cancelled.cancel()
        try await waitForArtifactQueue(active, count: 2)
        // 取消在途任务后，它的清理尚未结束，不能提前让下一次读取占用连接。
        first.cancel()
        await fulfillment(of: [cancelling], timeout: 3)
        let queued = await active.queuedArtifactReadCountForTesting
        XCTAssertEqual(queued, 2)
        XCTAssertTrue(lock.withLock { requests.isEmpty })

        // 排队时同一张卡收到新授权。真正读取时必须使用新的记录。
        let fresh = String(repeating: "d", count: 32)
        transport.injectLiveGrant(artifactID: fresh)
        let deadline = ContinuousClock.now + .seconds(3)
        while await active.a2uiAccess(sessionID: "session-codex", item: item, blockID: block)?.artifactID != fresh {
            guard ContinuousClock.now < deadline else {
                XCTFail("Expected a fresh grant while waiting for the read slot")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        await gate.open()
        do {
            try await first.value
            XCTFail("Cancelled active read must not deliver a result")
        } catch is CancellationError {}
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled read must not run")
        } catch is CancellationError {}
        _ = try await html.value
        _ = try await form.value
        XCTAssertEqual(lock.withLock { requests }, [htmlArtifact, fresh])
        XCTAssertEqual(transport.historyRefreshCount, 0)
        await runtime.shutdownForHostSwitch()
    }

    func testDisconnectCancelsActiveAndQueuedArtifactReadsWithoutBlockingReconnect() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [A2UIReaderTestProtocol.self]
        let block = validBlockID
        let artifact = validArtifactID
        let runtime = Self.makeRuntime(
            provider: "codex", endpoint: "https://ok.a2ui.invalid", allowsA2UI: true,
            transportFactory: {
                A2UIScriptedTransport(
                    sessionID: "session-codex", turnID: "turn-1", itemID: "item-1",
                    blockID: block, artifactID: artifact, grantOnConnect: true
                )
            }, configuration: configuration
        )
        let active = try await runtime.ensureConnection()
        let entered = expectation(description: "read started")
        let interrupted = expectation(description: "active read cancelled")
        let first = Task {
            try await active.withArtifactReadSlot {
                entered.fulfill()
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch is CancellationError {
                    interrupted.fulfill()
                    throw CancellationError()
                }
            }
        }
        defer { first.cancel() }
        await fulfillment(of: [entered], timeout: 3)
        let item = validItem
        let pending = Task {
            try await runtime.readA2UIArtifact(sessionID: "session-codex", item: item, blockID: block)
        }
        try await waitForArtifactQueue(active, count: 1)
        await runtime.retireConnection(active)
        await fulfillment(of: [interrupted], timeout: 3)
        do {
            _ = try await pending.value
            XCTFail("Queued read must not migrate to a replacement socket")
        } catch CodexAppServerConnectionError.disconnected {}
        do {
            try await first.value
            XCTFail("Retired socket must not deliver a result")
        } catch CodexAppServerConnectionError.disconnected {}
        _ = try await runtime.readA2UIArtifact(sessionID: "session-codex", item: item, blockID: block)
        await runtime.shutdownForHostSwitch()
    }

    private func waitForArtifactQueue(_ active: CodexAppServerConnection, count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while await active.queuedArtifactReadCountForTesting != count {
            guard ContinuousClock.now < deadline else {
                XCTFail("Expected \(count) queued artifact reads")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testLiveTurnRevocationClearsGrantsOnFailedOrInterruptedTurn() async throws {
        let transport = A2UIScriptedTransport(
            sessionID: "session-rev",
            turnID: "turn-1",
            itemID: "item-1",
            blockID: validBlockID,
            artifactID: validArtifactID,
            grantOnConnect: true
        )
        let connection = CodexAppServerConnection(transport: transport)
        let eventsLock = NSLock()
        var events: [A2UIArtifactEvent] = []
        await connection.setA2UIEventHandler { event in
            eventsLock.withLock { events.append(event) }
        }
        try await connection.connect(
            url: URL(string: "wss://host.invalid/api/app-server/ws?runtime=claude")!,
            token: "tok",
            allowsA2UIArtifact: true
        )
        let grantedFrame = #"{"method":"item/completed","params":{"threadId":"session-rev","turnId":"turn-1","item":{"id":"item-1","type":"agentMessage","text":"See options.a2ui.jsonl"}},"mimiPresentation":{"blocks":[{"blockId":"0123456789abcdef0123456789abcdef","artifactId":"fedcba9876543210fedcba9876543210","threadId":"session-rev","turnId":"turn-1","itemId":"item-1","anchor":0,"kind":"a2ui","relativePath":"options.a2ui.jsonl"}]}}"#
        await connection.ingestTextForTesting(grantedFrame)
        let before = await connection.a2uiAccess(sessionID: "session-rev", item: validItem, blockID: validBlockID)
        XCTAssertNotNil(before)

        // willRetry == true 不得吊销授权。
        let retryError = #"{"method":"error","params":{"threadId":"session-rev","turnId":"turn-1","willRetry":true,"message":"transient"}}"#
        await connection.ingestTextForTesting(retryError)
        let afterRetry = await connection.a2uiAccess(sessionID: "session-rev", item: validItem, blockID: validBlockID)
        XCTAssertNotNil(afterRetry)

        // turn/completed (interrupted) 必须立即吊销授权并通知上层。
        let interrupted = #"{"method":"turn/completed","params":{"threadId":"session-rev","turn":{"id":"turn-1","status":"interrupted"}}}"#
        await connection.ingestTextForTesting(interrupted)
        let afterInterrupt = await connection.a2uiAccess(sessionID: "session-rev", item: validItem, blockID: validBlockID)
        XCTAssertNil(afterInterrupt)

        let captured = eventsLock.withLock { events }
        XCTAssertTrue(captured.contains(.revokedTurn(runtimeProvider: "claude", sessionID: "session-rev", turnID: "turn-1")))
        await connection.disconnect()
    }

    @MainActor
    func testHistoryTurnRevocationsUseRequestScopeEvenAfterGrantEviction() async throws {
        let (_, store, session) = Self.makeStores(
            provider: "codex",
            negotiated: true,
            apiClient: A2UIStubSessionAPIClient()
        )
        let transport = A2UIScriptedTransport(
            sessionID: session.id,
            turnID: validItem.turnID,
            itemID: validItem.itemID,
            blockID: validBlockID,
            artifactID: validArtifactID,
            grantOnConnect: true,
            historyResults: [
                "thread/read": ["thread": [
                    "id": session.id,
                    "turns": [["id": validItem.turnID, "status": "failed"]]
                ]],
                "thread/turns/list": ["data": [
                    ["id": " turn-1 ", "status": " interrupted "],
                    ["id": "turn-2", "status": "inProgress"],
                    ["id": "turn-3", "status": "completed"],
                    ["id": "turn-4", "status": " "],
                    ["id": "turn-5"]
                ]],
                "thread/resume": ["thread": ["turns": [["id": "turn-6", "status": "failed"]]]]
            ]
        )
        let connection = CodexAppServerConnection(transport: transport)
        let (events, continuation) = AsyncStream<A2UIArtifactEvent>.makeStream()
        await connection.setA2UIEventHandler { event in continuation.yield(event) }
        try await connection.connect(
            url: URL(string: "wss://host.invalid/api/app-server/ws")!,
            token: "tok",
            allowsA2UIArtifact: true
        )
        let builder = CodexAppServerRequestBuilder(allowlistedProjects: [])
        // 请求与响应的会话不匹配，不得撤销 session 上的卡片。
        _ = try await connection.send(builder.threadRead(threadID: "other", includeTurns: true))
        let evicted = await connection.evictA2UIAccess(
            sessionID: session.id,
            item: validItem,
            blockID: validBlockID,
            matchingArtifactID: validArtifactID
        )
        XCTAssertTrue(evicted)

        _ = try await connection.send(builder.threadTurnsList(threadID: " \(session.id) ", itemsView: "summary"))
        _ = try await connection.send(.init(
            method: "thread/resume",
            params: .object(["threadId": .string(session.id)])
        ))
        continuation.finish()
        var revoked: [A2UIArtifactEvent] = []
        for await event in events {
            store.applyA2UIArtifactEvent(event)
            if case .granted = event {
                XCTAssertFalse(store.a2uiDescriptorsByItem.isEmpty)
            } else if case .revokedTurn = event {
                revoked.append(event)
            }
        }
        XCTAssertEqual(revoked, ["turn-1", "turn-2", "turn-6"].map {
            .revokedTurn(runtimeProvider: "codex", sessionID: session.id, turnID: $0)
        })
        XCTAssertTrue(store.a2uiDescriptorsByItem.isEmpty)
        await connection.disconnect()
    }

    @MainActor
    func testChunkedTurnHistoryRevokesOnlyNonCompletedTurnsEvenAfterEviction() async throws {
        try await verifyChunkedTurn(status: " failed ", shouldRevoke: true)
        try await verifyChunkedTurn(status: "interrupted", during: .eviction, shouldRevoke: true)
        try await verifyChunkedTurn(status: "inProgress", during: .unrelatedTurn, shouldRevoke: true)
        try await verifyChunkedTurn(status: "completed", shouldRevoke: false)
        try await verifyChunkedTurn(status: " ", shouldRevoke: false)
        try await verifyChunkedTurn(status: nil, shouldRevoke: false)
        try await verifyChunkedTurn(status: "failed", during: .otherThread, shouldRevoke: false)
        try await verifyChunkedTurn(status: "failed", during: .corruptChunk, shouldRevoke: false)
    }

    @MainActor
    func testChunkedTurnHistoryDoesNotOverwriteNewerGrantOutcomeOrConnection() async throws {
        try await verifyChunkedTurn(status: "failed", during: .grant, shouldRevoke: false)
        try await verifyChunkedTurn(status: "inProgress", during: .completion, shouldRevoke: false)
        try await verifyChunkedTurn(status: "interrupted", during: .reconnect, shouldRevoke: false)
        try await verifyChunkedTurn(status: "failed", during: .newerChunk, shouldRevoke: true)
    }

    private enum ChunkScenario {
        case unchanged, eviction, unrelatedTurn, otherThread, corruptChunk, grant, completion, reconnect, newerChunk
    }

    @MainActor
    private func verifyChunkedTurn(
        status: String?, during scenario: ChunkScenario = .unchanged, shouldRevoke: Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let (_, store, session) = Self.makeStores(
            provider: "codex", negotiated: true, apiClient: A2UIStubSessionAPIClient()
        )
        let thread = session.id
        let item = validItem
        let block = validBlockID
        let original = validArtifactID
        let replacement = String(repeating: "c", count: 32)
        var turn: [String: Any] = [
            "id": item.turnID,
            "items": [["type": "agentMessage", "id": item.itemID, "text": "[Example](./example.a2ui.jsonl)"]]
        ]
        turn["status"] = status
        if scenario == .otherThread { turn["threadId"] = "another-thread" }
        let bytes = try JSONSerialization.data(withJSONObject: ["data": [turn], "nextCursor": NSNull()] as [String: Any])
        let manifest: [String: Any] = [
            "ids": [String(repeating: "a", count: 22)], "byteCount": bytes.count,
            "sha256": scenario == .corruptChunk ? String(repeating: "0", count: 64) : Self.sha256Hex(bytes)
        ]
        let runtime = Self.makeRuntime(
            provider: "codex", endpoint: "https://ok.a2ui.invalid", allowsA2UI: true,
            transportFactory: {
                A2UIScriptedTransport(
                    sessionID: thread, turnID: item.turnID, itemID: item.itemID, blockID: block,
                    artifactID: original, grantOnConnect: false,
                    historyResults: ["thread/turns/list": ["mimiHistoryPage": manifest]]
                )
            }, configuration: .ephemeral
        )
        let active = try await runtime.ensureConnection()
        let (events, continuation) = AsyncStream<A2UIArtifactEvent>.makeStream()
        await active.setA2UIEventHandler { continuation.yield($0) }
        func grant(_ id: String) -> String {
            #"""
            {"method":"item/completed","params":{"threadId":"\#(thread)","turnId":"turn-1",
             "item":{"id":"item-1","type":"agentMessage","text":"Options"}},"mimiPresentation":{"blocks":[
             {"blockId":"\#(block)","artifactId":"\#(id)","threadId":"\#(thread)","turnId":"turn-1",
              "itemId":"item-1","anchor":0,"kind":"a2ui","relativePath":"options.a2ui.jsonl"}]}}
            """#
        }
        await active.ingestTextForTesting(grant(original))
        let freshGrant = grant(replacement)
        let request = CodexAppServerRequestBuilder(allowlistedProjects: []).threadTurnsList(threadID: thread, limit: 1)
        do {
            _ = try await runtime.sendHistoryPage(request, timeout: 3) { id in
                let chunk = FileReadResponse(
                    path: "agentd-history-output://" + id, name: "part", contentType: "application/octet-stream",
                    size: Int64(bytes.count), contentBase64: bytes.base64EncodedString()
                )
                switch scenario {
                case .eviction:
                    _ = await active.evictA2UIAccess(
                        sessionID: thread, item: item, blockID: block, matchingArtifactID: original
                    )
                case .grant:
                    await active.ingestTextForTesting(freshGrant)
                case .completion, .unrelatedTurn:
                    let target = scenario == .completion ? item.turnID : "other-turn"
                    await active.ingestTextForTesting(
                        #"{"method":"turn/completed","params":{"threadId":"\#(thread)","turn":{"id":"\#(target)","status":"completed"}}}"#
                    )
                case .reconnect:
                    await runtime.retireConnection(active)
                    let next = try await runtime.ensureConnection()
                    await next.setA2UIEventHandler { continuation.yield($0) }
                    await next.ingestTextForTesting(freshGrant)
                case .newerChunk:
                    // 相同清单再次到达且先下载完，旧页不能再发第二次撤销。
                    _ = try await runtime.sendHistoryPage(request, timeout: 3) { _ in chunk }
                default:
                    break
                }
                return chunk
            }
            XCTAssertNotEqual(scenario, .corruptChunk, file: file, line: line)
        } catch HistoryChunkFailure.invalidContent where scenario == .corruptChunk {}
        continuation.finish()
        var revoked: [A2UIArtifactEvent] = []
        var grants = 0
        for await event in events {
            store.applyA2UIArtifactEvent(event)
            if case .revokedTurn = event { revoked.append(event) }
            if case .granted = event { grants += 1 }
        }
        let replaced = scenario == .grant || scenario == .reconnect
        XCTAssertEqual(grants, replaced ? 2 : 1, file: file, line: line)
        let expected: A2UIArtifactEvent = .revokedTurn(runtimeProvider: "codex", sessionID: thread, turnID: item.turnID)
        XCTAssertEqual(revoked, shouldRevoke ? [expected] : [], file: file, line: line)
        XCTAssertEqual(store.a2uiDescriptorsByItem.isEmpty, shouldRevoke, file: file, line: line)
        let current = try await runtime.ensureConnection()
        let access = await current.a2uiAccess(sessionID: thread, item: item, blockID: block)
        XCTAssertEqual(access?.artifactID, shouldRevoke ? nil : (replaced ? replacement : original), file: file, line: line)
        await runtime.shutdownForHostSwitch()
    }

    @MainActor
    func testRawProseLinkWithoutServerDescriptorProducesZeroCardsAndZeroFileReads() async throws {
        let mockClient = A2UIStubSessionAPIClient()
        let (appStore, sessionStore, session) = Self.makeStores(
            provider: "codex",
            negotiated: true,
            apiClient: mockClient
        )

        // 未收到服务端 mimiPresentation.blocks 授权，即使正文含 .a2ui.jsonl 链接也不得生成卡片或读 /api/files/read。
        XCTAssertTrue(sessionStore.a2uiDescriptors(forSessionID: session.id, turnID: "turn-1", itemID: "item-1").isEmpty)

        let forged = A2UIArtifactDescriptor(
            sessionID: session.id,
            item: validItem,
            blockID: validBlockID,
            anchor: 0,
            relativePath: "plans/forged.a2ui.jsonl"
        )
        do {
            _ = try await sessionStore.readA2UIArtifact(
                forged,
                scope: sessionStore.a2uiConversationScope,
                knownContentVersion: nil,
                allowHistoryRefresh: true
            )
            XCTFail("Forged descriptor must be rejected")
        } catch let failure as A2UIArtifactFetchFailure {
            XCTAssertEqual(failure, .unavailable)
        }
        XCTAssertEqual(mockClient.readA2UICount, 0)
        XCTAssertEqual(mockClient.readFileCount, 0)

        // 取消协商后，即使手动事件注入也必须拒绝展示与读取。
        appStore.replaceCapabilityNegotiation(.notNegotiated, preserving: appStore.activeHostState)
        sessionStore.applyA2UIArtifactEvent(.granted(runtimeProvider: "codex", descriptors: [forged]))
        XCTAssertFalse(sessionStore.a2uiConversationScope.isEligible)
        XCTAssertTrue(sessionStore.a2uiDescriptors(forSessionID: session.id, turnID: "turn-1", itemID: "item-1").isEmpty)
    }

    @MainActor
    func testController204PreservesEdits200MergesConflictsAndMalformedStaysSafe() async throws {
        let mockClient = A2UIStubSessionAPIClient()
        let (_, sessionStore, session) = Self.makeStores(
            provider: "claude",
            negotiated: true,
            apiClient: mockClient
        )
        let descriptor = A2UIArtifactDescriptor(
            sessionID: session.id,
            item: validItem,
            blockID: validBlockID,
            anchor: 0,
            relativePath: "plans/rollout.a2ui.jsonl"
        )
        sessionStore.applyA2UIArtifactEvent(.granted(runtimeProvider: "claude", descriptors: [descriptor]))

        let controller = A2UIConversationController()
        let scope = sessionStore.a2uiConversationScope
        let cardScope = controller.cardScope(for: descriptor, messageID: "msg-1", in: scope)

        let initialData = Data(A2UIP0Prompt.writableExampleJSONL.utf8)
        let initialVersion = Self.sha256Hex(initialData)
        mockClient.nextReadHandler = { _, _, _, _, _ in
            .loaded(data: initialData, contentVersion: initialVersion)
        }

        controller.open(descriptor, messageID: "msg-1", in: scope, sessionStore: sessionStore, automatic: true)
        try await Self.waitUntil { controller.state(for: cardScope, in: scope) == .ready }

        let runtime = try XCTUnwrap(controller.formStore.runtime(for: cardScope))
        runtime.setValue(.single("device"), forFieldID: "frameworkPicker")
        let editGenBefore204 = runtime.editGeneration

        // 手动刷新返回 204 No Content：必须携带 knownContentVersion 且完整保留用户编辑。
        var capturedKnownVersion: String?
        mockClient.nextReadHandler = { _, _, _, knownVersion, allowRefresh in
            capturedKnownVersion = knownVersion
            XCTAssertTrue(allowRefresh)
            return .unchanged(contentVersion: initialVersion)
        }
        controller.refresh(descriptor, messageID: "msg-1", in: scope, sessionStore: sessionStore)
        try await Self.waitUntil { !controller.isRefreshing(cardScope) && controller.inFlightCount == 0 }
        XCTAssertEqual(capturedKnownVersion, initialVersion)
        XCTAssertEqual(runtime.valuesByFieldID["frameworkPicker"], .single("device"))
        XCTAssertEqual(runtime.editGeneration, editGenBefore204)

        // 手动刷新返回 200 默认值变化：进入冲突态阻止预览，解决后恢复并可追加草稿且保留既有草稿与附件。
        let updatedDefaultJSONL = A2UIP0Prompt.writableExampleJSONL.replacingOccurrences(
            of: "\"target\":[\"simulator\"]",
            with: "\"target\":[\"catalyst\"]"
        )
        let updatedData = Data(updatedDefaultJSONL.utf8)
        let updatedVersion = Self.sha256Hex(updatedData)
        mockClient.nextReadHandler = { _, _, _, _, _ in
            .loaded(data: updatedData, contentVersion: updatedVersion)
        }
        controller.refresh(descriptor, messageID: "msg-1", in: scope, sessionStore: sessionStore)
        try await Self.waitUntil { runtime.hasUnresolvedConflicts }
        XCTAssertNil(controller.formStore.captureReviewSnapshot(for: cardScope, sessionStore: sessionStore))

        runtime.resolveDefaultConflict(fieldID: "frameworkPicker", keepUserEdit: true)
        XCTAssertFalse(runtime.hasUnresolvedConflicts)

        // 冻结快照追加草稿保留既有草稿与附件，且二次确认幂等去重。
        let existingDraft = ComposerDraftSnapshot(
            text: "Keep me",
            attachments: [.image(url: "data:image/jpeg;base64,AA==", detail: .auto)],
            voiceDraftNeedsReview: false
        )
        sessionStore.saveComposerDraft(existingDraft, for: .session(session.id))
        let snapshot = try XCTUnwrap(controller.formStore.captureReviewSnapshot(for: cardScope, sessionStore: sessionStore))
        let reviewSession = A2UIFrozenReviewSession(snapshot: snapshot)
        try reviewSession.confirmAppend(asJSON: false, note: "Ready", formStore: controller.formStore, sessionStore: sessionStore)
        try reviewSession.confirmAppend(asJSON: false, note: "Ready", formStore: controller.formStore, sessionStore: sessionStore)
        let afterDraft = sessionStore.composerDraft(for: .session(session.id))
        XCTAssertTrue(afterDraft.text.hasPrefix("Keep me"))
        XCTAssertEqual(afterDraft.text.components(separatedBy: "Target runtime: Physical iPad").count - 1, 1)
        XCTAssertEqual(afterDraft.attachments.count, 1)

        // 畸形载荷安全降级为 validationFailed。
        let badData = Data("{\"version\":\"1.0\",\"createSurface\":{\"surfaceId\":\"broken\"}}".utf8)
        mockClient.nextReadHandler = { _, _, _, _, _ in
            .loaded(data: badData, contentVersion: Self.sha256Hex(badData))
        }
        controller.refresh(descriptor, messageID: "msg-1", in: scope, sessionStore: sessionStore)
        try await Self.waitUntil {
            if case .validationFailed = controller.state(for: cardScope, in: scope) { return true }
            return false
        }
        XCTAssertEqual(mockClient.readFileCount, 0)
    }

    @MainActor
    func testControllerCancellationLateResponseDropLRUEvictionAndAutoExpandBudget() async throws {
        let mockClient = A2UIStubSessionAPIClient()
        let (_, sessionStore, session) = Self.makeStores(
            provider: "agy",
            negotiated: true,
            apiClient: mockClient
        )
        let payload = Data(A2UIP0Prompt.writableExampleJSONL.utf8)
        let version = Self.sha256Hex(payload)

        // 1. 并发上限 = 2，切换会话/连接代次立即取消在途请求并丢弃迟到响应。
        var descriptors: [A2UIArtifactDescriptor] = []
        for idx in 0..<10 {
            descriptors.append(A2UIArtifactDescriptor(
                sessionID: session.id,
                item: HTMLArtifact.Item(turnID: "turn-\(idx)", itemID: "item-\(idx)")!,
                blockID: String(format: "%032x", idx + 1),
                anchor: 0,
                relativePath: "plans/form-\(idx).a2ui.jsonl"
            ))
        }
        sessionStore.applyA2UIArtifactEvent(.granted(runtimeProvider: "agy", descriptors: descriptors))

        let controller = A2UIConversationController()
        let scope = sessionStore.a2uiConversationScope

        var activeConcurrent = 0
        var maxObservedConcurrent = 0
        mockClient.nextReadHandler = { _, _, _, _, _ in
            activeConcurrent += 1
            maxObservedConcurrent = max(maxObservedConcurrent, activeConcurrent)
            try await Task.sleep(for: .milliseconds(40))
            activeConcurrent -= 1
            return .loaded(data: payload, contentVersion: version)
        }

        // 同一绑定下串行读取 9 张卡片。缓存上限为 8，第 0 张的预览快照应在驱逐后失效。
        let firstScope = controller.cardScope(for: descriptors[0], messageID: "msg-0", in: scope)
        controller.open(descriptors[0], messageID: "msg-0", in: scope, sessionStore: sessionStore, automatic: false)
        try await Self.waitUntil { controller.state(for: firstScope, in: scope) == .ready }
        let firstSnapshot = try XCTUnwrap(controller.formStore.captureReviewSnapshot(for: firstScope, sessionStore: sessionStore))
        XCTAssertTrue(controller.formStore.isSnapshotCurrent(firstSnapshot, sessionStore: sessionStore))

        for idx in 1..<9 {
            controller.open(descriptors[idx], messageID: "msg-\(idx)", in: scope, sessionStore: sessionStore, automatic: false)
        }
        try await Self.waitUntil { controller.inFlightCount == 0 && controller.queuedFetchCount == 0 }
        XCTAssertEqual(maxObservedConcurrent, 1, "The gateway accepts a single read per binding")
        XCTAssertEqual(controller.cachedCardCount, A2UIConversationController.maxCachedCards)
        XCTAssertNil(controller.formStore.runtime(for: firstScope))
        XCTAssertFalse(controller.formStore.isSnapshotCurrent(firstSnapshot, sessionStore: sessionStore))

        // 2. 折叠后自动展开不得再次打开，且同一消息自动展开上限为 2。
        let autoDescriptors = (0..<3).map { anchor in
            A2UIArtifactDescriptor(
                sessionID: session.id,
                item: HTMLArtifact.Item(turnID: "turn-auto", itemID: "item-auto")!,
                blockID: String(format: "%032x", 100 + anchor),
                anchor: anchor,
                relativePath: "plans/auto-\(anchor).a2ui.jsonl"
            )
        }
        sessionStore.applyA2UIArtifactEvent(.granted(runtimeProvider: "agy", descriptors: autoDescriptors))
        mockClient.nextReadHandler = { _, _, _, _, _ in
            .loaded(data: payload, contentVersion: version)
        }
        for d in autoDescriptors {
            controller.open(d, messageID: "msg-auto", in: scope, sessionStore: sessionStore, automatic: true)
        }
        try await Self.waitUntil { controller.inFlightCount == 0 && controller.queuedFetchCount == 0 }
        let auto0 = controller.cardScope(for: autoDescriptors[0], messageID: "msg-auto", in: scope)
        let auto1 = controller.cardScope(for: autoDescriptors[1], messageID: "msg-auto", in: scope)
        let auto2 = controller.cardScope(for: autoDescriptors[2], messageID: "msg-auto", in: scope)
        XCTAssertEqual(controller.state(for: auto0, in: scope), .ready)
        XCTAssertEqual(controller.state(for: auto1, in: scope), .ready)
        XCTAssertEqual(controller.state(for: auto2, in: scope), .collapsed)

        controller.collapse(auto0)
        controller.open(autoDescriptors[0], messageID: "msg-auto", in: scope, sessionStore: sessionStore, automatic: true)
        XCTAssertEqual(controller.state(for: auto0, in: scope), .collapsed)

        // 3. 在途请求在连接代次变化后被取消并丢弃迟到响应。
        let gate = AsyncGate()
        mockClient.nextReadHandler = { _, _, _, _, _ in
            await gate.wait()
            return .loaded(data: payload, contentVersion: version)
        }
        let targetScope = controller.cardScope(for: descriptors[9], messageID: "msg-9", in: scope)
        controller.open(descriptors[9], messageID: "msg-9", in: scope, sessionStore: sessionStore, automatic: false)
        XCTAssertEqual(controller.state(for: targetScope, in: scope), .loading)

        sessionStore.webSocketConnectionGeneration += 1
        controller.reset(for: sessionStore.a2uiConversationScope)
        await gate.open()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(controller.formStore.runtime(for: targetScope))
        XCTAssertEqual(controller.cachedCardCount, 0)
    }

    @MainActor
    func testFailedInterruptedAndStreamingTurnsNeverAutoExpandAndComposerShortcutIsValid() throws {
        func assistantRow(id: String, lifecycle: ConversationTurnLifecycle, status: MessageSendStatus = .confirmed) -> ConversationTimelineItem {
            .message(ConversationMessage(
                id: UUID(),
                stableID: id,
                turnID: "turn-1",
                itemID: id,
                role: .assistant,
                content: "See `plans/options.a2ui.jsonl`.",
                createdAt: Date(),
                sendStatus: status,
                turnLifecycle: lifecycle
            ))
        }

        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [assistantRow(id: "a1", lifecycle: .failed)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [assistantRow(id: "a2", lifecycle: .interrupted)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [assistantRow(id: "a3", lifecycle: .inProgress)]))
        XCTAssertNil(ConversationPreviewTarget.latestReply(in: [assistantRow(id: "a4", lifecycle: .completed, status: .sending)]))
        XCTAssertEqual(ConversationPreviewTarget.latestReply(in: [assistantRow(id: "a5", lifecycle: .completed)]), "a5")

        // 纵深防御：非完成生命周期的助手消息连折叠态 A2UI 卡片也不得渲染；
        // 但已完成回合中若早期 shell 命令返回非零退出码（如 FILE_NOT_FOUND），仍允许展示与自动展开。
        let failedCommand = ConversationMessage(
            id: UUID(),
            stableID: "cmd-failed",
            turnID: "turn-completed-with-failed-cmd",
            itemID: "cmd-1",
            role: .system,
            kind: .commandSummary,
            content: "FILE_NOT_FOUND",
            createdAt: Date(),
            sendStatus: .confirmed,
            activityPayload: ConversationActivityPayload(
                category: .runCommand,
                displayTitle: "Check file",
                status: "failed",
                command: "cat release-check.a2ui.jsonl",
                exitCode: 1
            ),
            turnLifecycle: .completed
        )
        let finalReplyAfterFailedCmd = ConversationMessage(
            id: UUID(),
            stableID: "msg-after-failed-cmd",
            turnID: "turn-completed-with-failed-cmd",
            itemID: "item-final",
            role: .assistant,
            content: "Saved [release-check.a2ui.jsonl](./release-check.a2ui.jsonl).",
            createdAt: Date(),
            sendStatus: .confirmed,
            turnLifecycle: .completed
        )
        let completedGroup = ConversationProcessGroup(
            messages: [failedCommand],
            lifecycle: .completed,
            isExpanded: false
        )
        XCTAssertEqual(completedGroup.failedCount, 1)
        XCTAssertEqual(
            ConversationPreviewTarget.latestReply(in: [
                .processGroup(completedGroup),
                .message(finalReplyAfterFailedCmd)
            ]),
            "msg-after-failed-cmd"
        )
        XCTAssertTrue(ConversationMessageContent.permitsA2UICards(for: finalReplyAfterFailedCmd))

        let interruptedGroup = ConversationProcessGroup(
            messages: [failedCommand],
            lifecycle: .interrupted,
            isExpanded: false
        )
        XCTAssertNil(
            ConversationPreviewTarget.latestReply(in: [
                .processGroup(interruptedGroup),
                .message(finalReplyAfterFailedCmd)
            ])
        )

        func assistantMessage(lifecycle: ConversationTurnLifecycle?, status: MessageSendStatus = .confirmed) -> ConversationMessage {
            ConversationMessage(
                id: UUID(),
                stableID: "msg-guard",
                turnID: "turn-1",
                itemID: "item-1",
                role: .assistant,
                content: "See `plans/options.a2ui.jsonl`.",
                createdAt: Date(),
                sendStatus: status,
                turnLifecycle: lifecycle
            )
        }
        XCTAssertFalse(ConversationMessageContent.permitsA2UICards(for: assistantMessage(lifecycle: .failed)))
        XCTAssertFalse(ConversationMessageContent.permitsA2UICards(for: assistantMessage(lifecycle: .interrupted)))
        XCTAssertFalse(ConversationMessageContent.permitsA2UICards(for: assistantMessage(lifecycle: .inProgress)))
        XCTAssertFalse(ConversationMessageContent.permitsA2UICards(for: assistantMessage(lifecycle: .completed, status: .sending)))
        XCTAssertTrue(ConversationMessageContent.permitsA2UICards(for: assistantMessage(lifecycle: .completed)))
        XCTAssertTrue(ConversationMessageContent.permitsA2UICards(for: assistantMessage(lifecycle: .unknown)))
        XCTAssertTrue(ConversationMessageContent.permitsA2UICards(for: assistantMessage(lifecycle: nil)))

        // Composer 可见快捷提示词包含严格可通过校验的示例，插入时保留既有草稿文本且不自动发送。
        let visiblePrompt = A2UIP0Prompt.visiblePrompt(for: .english)
        XCTAssertTrue(visiblePrompt.contains(A2UIP0Prompt.writableExampleJSONL))
        let validated = try A2UIFormValidator.validate(jsonl: A2UIP0Prompt.writableExampleJSONL)
        XCTAssertEqual(validated.fields.count, 3)

        var composer = ComposerState()
        composer.draft = "Existing note"
        composer.insertShortcut(visiblePrompt)
        XCTAssertTrue(composer.draft.hasPrefix("Existing note\n"))
        XCTAssertTrue(composer.draft.contains(A2UIP0Prompt.writableExampleJSONL))
    }

    @MainActor
    func testRepeatedReconnectReloadsCardHistoryDespiteWarmFullPageAndUnchangedSignature() async throws {
        for provider in ["claude", "codex", "agy"] {
            let client = A2UIStubSessionAPIClient()
            let (_, store, session) = Self.makeStores(provider: provider, negotiated: true, apiClient: client)
            client.reconnectSession = try makeSessionResponse(session: session, recentOutput: nil)
            let card = A2UIArtifactDescriptor(
                sessionID: session.id, item: validItem, blockID: validBlockID,
                anchor: 0, relativePath: "plans/plan.a2ui.jsonl"
            )
            func preflight() async -> AgentSession? {
                await store.refreshSessionSnapshotBeforeReconnect(
                    sessionID: session.id, reconnectGeneration: store.webSocketReconnectGeneration
                )
            }
            let initial = await preflight()
            let snapshot = try XCTUnwrap(initial)
            XCTAssertEqual(client.historyRequestCount, 1, provider)
            for attempt in 1...3 {
                XCTAssertTrue(store.hasRecentFullHistoryFirstPage(sessionID: session.id), provider)
                XCTAssertTrue(store.canReuseLoadedHistory(for: snapshot, loadMode: .full), provider)
                store.applyA2UIArtifactEvent(.granted(runtimeProvider: provider, descriptors: [card]))
                XCTAssertTrue(store.isA2UIDescriptorAuthorized(card))
                store.applyA2UIArtifactEvent(.cleared(runtimeProvider: provider))
                store.applyA2UIArtifactEvent(.cleared(runtimeProvider: provider))
                XCTAssertFalse(store.isA2UIDescriptorAuthorized(card))
                XCTAssertTrue(store.hasLoadedFullHistorySnapshot(sessionID: session.id))
                _ = await preflight()
                XCTAssertEqual(client.historyRequestCount, attempt + 1, provider)
                XCTAssertFalse(store.isA2UIDescriptorAuthorized(card))
            }
            // 没有再签发卡片时，普通断线仍能命中短缓存。
            store.applyA2UIArtifactEvent(.cleared(runtimeProvider: provider))
            _ = await preflight()
            XCTAssertEqual(client.historyRequestCount, 4, provider)
        }
    }

    @MainActor
    func testReconnectDefersRegrantedCardUntilSelectedSessionSubscriptionIsReady() async throws {
        let client = A2UIStubSessionAPIClient()
        let (app, store, session) = Self.makeStores(provider: "agy", negotiated: true, apiClient: client)
        let card = A2UIArtifactDescriptor(
            sessionID: session.id, item: validItem, blockID: validBlockID,
            anchor: 0, relativePath: "plans/plan.a2ui.jsonl"
        )
        let originalScope = store.a2uiConversationScope
        store.webSocketReconnectAttemptBySessionID[session.id] = 1
        store.webSocketStatusLease = HostSessionLease(hostScope: app.activeHostScope, sessionID: "other")
        store.setWebSocketStatus(.connecting)
        XCTAssertTrue(store.a2uiConversationScope.isEligible)
        store.webSocketStatusLease = HostSessionLease(hostScope: app.activeHostScope, sessionID: session.id)
        store.applyA2UIArtifactEvent(.granted(runtimeProvider: "agy", descriptors: [card]))
        XCTAssertFalse(store.a2uiConversationScope.isEligible)
        XCTAssertFalse(store.canDisplayA2UI(scope: originalScope, sessionID: session.id))
        XCTAssertTrue(store.a2uiDescriptors(forSessionID: session.id, turnID: "turn-1", itemID: "item-1").isEmpty)
        store.webSocketConnectionGeneration += 1
        XCTAssertFalse(store.a2uiConversationScope.isEligible)
        store.applyWebSocketStatus(.connected, sessionID: session.id)
        XCTAssertTrue(store.a2uiConversationScope.isEligible)
        XCTAssertFalse(store.canDisplayA2UI(scope: originalScope, sessionID: session.id))
        XCTAssertEqual(store.a2uiDescriptors(forSessionID: session.id, turnID: "turn-1", itemID: "item-1"), [card])
    }

    @MainActor
    func testSuspendedCardWaitsForRecoveryButReadOnlyHistoryDoesNotRequireSubscription() async throws {
        for foreground in [true, false] {
            let client = A2UIStubSessionAPIClient()
            let (app, store, session) = Self.makeStores(provider: "codex", negotiated: true, apiClient: client)
            let card = A2UIArtifactDescriptor(
                sessionID: session.id, item: validItem, blockID: validBlockID,
                anchor: 0, relativePath: "plans/plan.a2ui.jsonl"
            )
            let selection = store.currentSelectionLease()
            await store.loadHistory(for: session)
            XCTAssertTrue(store.hasRecentFullHistoryFirstPage(sessionID: session.id))
            store.applyA2UIArtifactEvent(.granted(runtimeProvider: "codex", descriptors: [card]))
            if foreground {
                store.connectedSessionID = session.id
                store.suspendForBackground()
                store.isAppInBackground = false
            } else {
                store.suspendWebSocketForNetworkLoss(sessionID: session.id)
                store.applyA2UIArtifactEvent(.clearedAll)
            }
            XCTAssertFalse(store.isA2UIDescriptorAuthorized(card))
            XCTAssertFalse(store.hasRecentFullHistoryFirstPage(sessionID: session.id))
            XCTAssertFalse(store.canReuseLoadedHistory(for: session, loadMode: .full))
            store.applyA2UIArtifactEvent(.granted(runtimeProvider: "codex", descriptors: [card]))
            XCTAssertFalse(store.a2uiConversationScope.isEligible)
            XCTAssertTrue(store.takeSuspendedWebSocket(for: session.id, selection: selection))
            XCTAssertEqual(store.webSocketStatus, .disconnected)
            XCTAssertTrue(store.a2uiConversationScope.isEligible)
            // 若需要订阅，此时已在同一 MainActor 调用中完成切代，普通挂接不会再驱逐编辑。
            store.webSocketConnectionGeneration += 1
            store.webSocketStatusLease = HostSessionLease(hostScope: app.activeHostScope, sessionID: session.id)
            store.setWebSocketStatus(.connecting)
            XCTAssertTrue(store.a2uiConversationScope.isEligible)
            store.setWebSocketStatus(.failed("unavailable"))
            XCTAssertTrue(store.a2uiConversationScope.isEligible)
        }
    }

    @MainActor
    func testClearedDuringInFlightHistoryLoadPreservesRetryWithoutCachingStaleReuse() async throws {
        let client = A2UIStubSessionAPIClient()
        let (_, store, session) = Self.makeStores(provider: "codex", negotiated: true, apiClient: client)
        let card = A2UIArtifactDescriptor(
            sessionID: session.id, item: validItem, blockID: validBlockID,
            anchor: 0, relativePath: "plans/plan.a2ui.jsonl"
        )
        await store.loadHistory(for: session)
        store.applyA2UIArtifactEvent(.granted(runtimeProvider: "codex", descriptors: [card]))
        client.messagesHandler = { _, _, _ in
            if client.historyRequestCount == 2 {
                // 模拟旧连接在途断开：发 `.cleared` 后由 readHistoryWindow 切新连接重试。
                await MainActor.run { store.applyA2UIArtifactEvent(.cleared(runtimeProvider: "codex")) }
                throw CodexAppServerConnectionError.disconnected
            }
            await MainActor.run { store.applyA2UIArtifactEvent(.granted(runtimeProvider: "codex", descriptors: [card])) }
            return []
        }
        let didLoad = await store.loadHistory(for: session, force: true)
        XCTAssertTrue(didLoad)
        XCTAssertEqual(client.historyRequestCount, 3)
        XCTAssertTrue(store.isA2UIDescriptorAuthorized(card))
        XCTAssertFalse(store.hasRecentFullHistoryFirstPage(sessionID: session.id))
        XCTAssertFalse(store.canReuseLoadedHistory(for: session, loadMode: .full))

        // 若旧连接在断线前抢先返回响应且无重签，也不得写回签名阻塞后续补拉。
        client.messagesHandler = { _, _, _ in
            if client.historyRequestCount == 4 {
                await MainActor.run { store.applyA2UIArtifactEvent(.cleared(runtimeProvider: "codex")) }
            }
            return []
        }
        let staleLoaded = await store.loadHistory(for: session, force: true)
        XCTAssertTrue(staleLoaded)
        XCTAssertFalse(store.isA2UIDescriptorAuthorized(card))
        XCTAssertFalse(store.hasRecentFullHistoryFirstPage(sessionID: session.id))
        XCTAssertFalse(store.canReuseLoadedHistory(for: session, loadMode: .full))
        let reloaded = await store.loadHistory(for: session)
        XCTAssertTrue(reloaded)
        XCTAssertEqual(client.historyRequestCount, 5)
    }

    @MainActor
    func testReconnectPreflightReloadsHistoryWhenClearedArrivesDuringSessionRead() async throws {
        let client = A2UIStubSessionAPIClient()
        let (_, store, session) = Self.makeStores(provider: "claude", negotiated: true, apiClient: client)
        let response = try makeSessionResponse(session: session, recentOutput: nil)
        client.reconnectSession = response
        let card = A2UIArtifactDescriptor(
            sessionID: session.id, item: validItem, blockID: validBlockID,
            anchor: 0, relativePath: "plans/plan.a2ui.jsonl"
        )
        _ = await store.refreshSessionSnapshotBeforeReconnect(
            sessionID: session.id, reconnectGeneration: store.webSocketReconnectGeneration
        )
        XCTAssertEqual(client.historyRequestCount, 1)
        XCTAssertTrue(store.hasRecentFullHistoryFirstPage(sessionID: session.id))
        store.applyA2UIArtifactEvent(.granted(runtimeProvider: "claude", descriptors: [card]))

        client.sessionHandler = { _, _ in
            await MainActor.run { store.applyA2UIArtifactEvent(.cleared(runtimeProvider: "claude")) }
            return response
        }
        _ = await store.refreshSessionSnapshotBeforeReconnect(
            sessionID: session.id, reconnectGeneration: store.webSocketReconnectGeneration
        )
        XCTAssertEqual(client.historyRequestCount, 2)
        // 无失效事件时，4 秒短缓存窗仍跳过重复首屏拉取。
        client.sessionHandler = nil
        _ = await store.refreshSessionSnapshotBeforeReconnect(
            sessionID: session.id, reconnectGeneration: store.webSocketReconnectGeneration
        )
        XCTAssertEqual(client.historyRequestCount, 2)
    }

    @MainActor
    func testRevocationVersionPrunesClearedDisconnectAndCoalescedMultiTurnRevocations() async throws {
        let mockClient = A2UIStubSessionAPIClient()
        let (_, sessionStore, session) = Self.makeStores(
            provider: "claude",
            negotiated: true,
            apiClient: mockClient
        )
        let payload = Data(A2UIP0Prompt.writableExampleJSONL.utf8)
        let version = Self.sha256Hex(payload)

        let dTurn1 = A2UIArtifactDescriptor(
            sessionID: session.id,
            item: HTMLArtifact.Item(turnID: "turn-1", itemID: "item-1")!,
            blockID: "11111111111111111111111111111111",
            anchor: 0,
            relativePath: "plans/t1.a2ui.jsonl"
        )
        let dTurn2 = A2UIArtifactDescriptor(
            sessionID: session.id,
            item: HTMLArtifact.Item(turnID: "turn-2", itemID: "item-2")!,
            blockID: "22222222222222222222222222222222",
            anchor: 0,
            relativePath: "plans/t2.a2ui.jsonl"
        )
        let dTurn3 = A2UIArtifactDescriptor(
            sessionID: session.id,
            item: HTMLArtifact.Item(turnID: "turn-3", itemID: "item-3")!,
            blockID: "33333333333333333333333333333333",
            anchor: 0,
            relativePath: "plans/t3.a2ui.jsonl"
        )
        sessionStore.applyA2UIArtifactEvent(
            .granted(runtimeProvider: "claude", descriptors: [dTurn1, dTurn2, dTurn3])
        )

        let controller = A2UIConversationController()
        let scope = sessionStore.a2uiConversationScope
        let scope1 = controller.cardScope(for: dTurn1, messageID: "m1", in: scope)
        let scope2 = controller.cardScope(for: dTurn2, messageID: "m2", in: scope)
        let scope3 = controller.cardScope(for: dTurn3, messageID: "m3", in: scope)

        // 先加载 turn-1 与 turn-3 并为两者捕获冻结预览会话，再让 turn-2 处于在途读取态。
        mockClient.nextReadHandler = { _, _, _, _, _ in
            .loaded(data: payload, contentVersion: version)
        }
        controller.open(dTurn1, messageID: "m1", in: scope, sessionStore: sessionStore, automatic: false)
        controller.open(dTurn3, messageID: "m3", in: scope, sessionStore: sessionStore, automatic: false)
        try await Self.waitUntil {
            controller.state(for: scope1, in: scope) == .ready
                && controller.state(for: scope3, in: scope) == .ready
        }
        let review1 = A2UIFrozenReviewSession(
            snapshot: try XCTUnwrap(controller.formStore.captureReviewSnapshot(for: scope1, sessionStore: sessionStore))
        )
        let review3 = A2UIFrozenReviewSession(
            snapshot: try XCTUnwrap(controller.formStore.captureReviewSnapshot(for: scope3, sessionStore: sessionStore))
        )
        XCTAssertTrue(review1.isCurrent(in: controller.formStore, sessionStore: sessionStore))
        XCTAssertTrue(review3.isCurrent(in: controller.formStore, sessionStore: sessionStore))

        let gate2 = AsyncGate()
        mockClient.nextReadHandler = { _, _, _, _, _ in
            await gate2.wait()
            return .loaded(data: payload, contentVersion: version)
        }
        controller.open(dTurn2, messageID: "m2", in: scope, sessionStore: sessionStore, automatic: false)
        XCTAssertEqual(controller.state(for: scope2, in: scope), .loading)

        // 1. 同一轮事件循环连续触发两次 .revokedTurn（turn-1 和 turn-2），lastRevokedA2UITurn 仅保留后者；
        //    通过 a2uiRevocationVersion 触发 pruneUnauthorized 后，两者都必须被取消/驱逐，而 turn-3 保持完好。
        let versionBeforeMultiRevoke = sessionStore.a2uiRevocationVersion
        sessionStore.applyA2UIArtifactEvent(.revokedTurn(runtimeProvider: "claude", sessionID: session.id, turnID: "turn-1"))
        sessionStore.applyA2UIArtifactEvent(.revokedTurn(runtimeProvider: "claude", sessionID: session.id, turnID: "turn-2"))
        XCTAssertEqual(sessionStore.a2uiRevocationVersion, versionBeforeMultiRevoke + 2)
        XCTAssertEqual(sessionStore.lastRevokedA2UITurn?.turnID, "turn-2")

        controller.pruneUnauthorized(using: sessionStore)
        await gate2.open()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertNil(controller.formStore.runtime(for: scope1))
        XCTAssertNil(controller.formStore.runtime(for: scope2))
        XCTAssertFalse(review1.isCurrent(in: controller.formStore, sessionStore: sessionStore))
        XCTAssertThrowsError(try review1.confirmAppend(asJSON: false, note: "", formStore: controller.formStore, sessionStore: sessionStore))
        XCTAssertNotNil(controller.formStore.runtime(for: scope3))
        XCTAssertTrue(review3.isCurrent(in: controller.formStore, sessionStore: sessionStore))

        // 2. 瞬态断连触发 .cleared(runtimeProvider:)：a2uiConversationScope 与 lastRevokedA2UITurn 未变，
        //    但 a2uiRevocationVersion 递增；pruneUnauthorized 必须取消在途读取、驱逐剩余卡片并使 review3 失效。
        let dTurn4 = A2UIArtifactDescriptor(
            sessionID: session.id,
            item: HTMLArtifact.Item(turnID: "turn-4", itemID: "item-4")!,
            blockID: "44444444444444444444444444444444",
            anchor: 0,
            relativePath: "plans/t4.a2ui.jsonl"
        )
        sessionStore.applyA2UIArtifactEvent(.granted(runtimeProvider: "claude", descriptors: [dTurn4]))
        let gate4 = AsyncGate()
        mockClient.nextReadHandler = { _, _, _, _, _ in
            await gate4.wait()
            return .loaded(data: payload, contentVersion: version)
        }
        let scope4 = controller.cardScope(for: dTurn4, messageID: "m4", in: scope)
        controller.open(dTurn4, messageID: "m4", in: scope, sessionStore: sessionStore, automatic: false)
        XCTAssertEqual(controller.state(for: scope4, in: scope), .loading)

        let scopeBeforeClear = sessionStore.a2uiConversationScope
        let versionBeforeClear = sessionStore.a2uiRevocationVersion
        sessionStore.applyA2UIArtifactEvent(.cleared(runtimeProvider: "claude"))
        XCTAssertEqual(sessionStore.a2uiConversationScope, scopeBeforeClear)
        XCTAssertEqual(sessionStore.a2uiRevocationVersion, versionBeforeClear + 1)

        controller.pruneUnauthorized(using: sessionStore)
        await gate4.open()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertNil(controller.formStore.runtime(for: scope3))
        XCTAssertNil(controller.formStore.runtime(for: scope4))
        XCTAssertEqual(controller.cachedCardCount, 0)
        XCTAssertEqual(controller.inFlightCount, 0)
        XCTAssertFalse(review3.isCurrent(in: controller.formStore, sessionStore: sessionStore))
        XCTAssertThrowsError(try review3.confirmAppend(asJSON: false, note: "", formStore: controller.formStore, sessionStore: sessionStore))
    }

    func testHostUpgradeCapabilityRefreshAndWebSocketRecycleEnablesA2UIWithoutRelaunch() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [A2UIReaderTestProtocol.self]

        // 1. Runtime 层：WS 初次握手在 pre-A2UI 状态下省略能力头；主机升级后调用
        // setAllowsA2UIArtifact(true) 在空闲时回收旧 WS 并清除旧授权，下次重连即携带 a2ui_artifact_v1。
        let lock = NSLock()
        var transports: [A2UIScriptedTransport] = []
        var clearEvents = 0
        let transportFactory: () -> CodexAppServerTransport = {
            let transport = A2UIScriptedTransport(
                sessionID: "session-codex",
                turnID: "turn-1",
                itemID: "item-1",
                blockID: self.validBlockID,
                artifactID: self.validArtifactID,
                grantOnConnect: true
            )
            lock.lock()
            transports.append(transport)
            lock.unlock()
            return transport
        }
        let runtime = Self.makeRuntime(
            provider: "codex",
            endpoint: "https://ok.a2ui.invalid",
            allowsA2UI: false,
            transportFactory: transportFactory,
            configuration: config
        )
        await runtime.setA2UIArtifactObserver { event in
            if case .cleared(let provider) = event, provider == "codex" {
                lock.lock()
                clearEvents += 1
                lock.unlock()
            }
        }

        // 建立首条 pre-A2UI 连接。
        _ = try await runtime.ensureConnection()
        let firstTransport = lock.withLock { transports.first }
        XCTAssertEqual(lock.withLock { transports.count }, 1)
        XCTAssertNil(firstTransport?.capturedCapabilitiesHeader)

        // 进行中回合存在时，能力升级先挂起回收，绝不打断正在流式输出的回合。
        let activeSession = AgentSession(
            id: "session-codex",
            projectID: "proj",
            project: "Demo",
            dir: "/tmp/repo",
            title: "Active",
            status: "running",
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "session-codex",
            createdAt: Date(),
            updatedAt: Date(),
            activeTurnID: "turn-live"
        )
        await runtime.seedActiveTurnForA2UITest(session: activeSession)
        await runtime.setAllowsA2UIArtifact(true)
        XCTAssertEqual(firstTransport?.isClosed, false)

        // 回合结束后触发空闲回收，关闭旧连接并触发 `.cleared`。
        await runtime.clearActiveTurnForA2UITest(sessionID: "session-codex")
        await runtime.recycleConnectionIfA2UICapabilityMismatched()
        XCTAssertEqual(firstTransport?.isClosed, true)
        XCTAssertGreaterThanOrEqual(lock.withLock { clearEvents }, 1)

        // 重连后的新 WS 携带 `interactive_artifact_v1, a2ui_artifact_v1`，成功读取 A2UI 载荷。
        let result = try await runtime.readA2UIArtifact(
            sessionID: "session-codex",
            item: validItem,
            blockID: validBlockID,
            allowHistoryRefresh: false
        )
        guard case .loaded(let data, _) = result else {
            return XCTFail("Expected loaded A2UI payload after WS upgrade")
        }
        XCTAssertEqual(data, Data(A2UIP0Prompt.writableExampleJSONL.utf8))
        let secondTransport = lock.withLock { transports.count >= 2 ? transports[1] : nil }
        XCTAssertEqual(secondTransport?.capturedCapabilitiesHeader, "interactive_artifact_v1, a2ui_artifact_v1")

        // 降级 `true -> false`：若当前仍有未收到 turn/completed 的回填活跃回合，先立即清掉本地授权，
        // 待回合完成后再空闲回收 WS，后续重连不再声明 `a2ui_artifact_v1`。
        await runtime.clearActiveTurnForA2UITest(sessionID: "session-codex")
        await runtime.setAllowsA2UIArtifact(false)
        XCTAssertEqual(secondTransport?.isClosed, true)
        _ = try await runtime.ensureConnection()
        let thirdTransport = lock.withLock { transports.count >= 3 ? transports[2] : nil }
        XCTAssertNil(thirdTransport?.capturedCapabilitiesHeader)
        await runtime.shutdownForHostSwitch()

        // 同一台电脑的 Codex 支持 A2UI，Pi 不支持。首次协商和后续刷新都不能踢掉 Pi 订阅。
        let pi = Self.makeRuntime(
            provider: "pi", endpoint: "https://ok.a2ui.invalid", allowsA2UI: true,
            transportFactory: transportFactory, configuration: config
        )
        let subscription = try await pi.ensureConnection()
        _ = try await pi.modelOptions()
        await pi.setAllowsA2UIArtifact(true)
        let stillConnected = await subscription.isReadyForRequests()
        XCTAssertTrue(stillConnected)
        XCTAssertNil(lock.withLock { transports.last?.capturedCapabilitiesHeader })
        await pi.shutdownForHostSwitch()

        // 2. AppStore + SessionStore + HostStatusStore + LocalDraftHostConnectionSnapshot 层：
        // 模拟 agentd 重启前后 `/api/version` 能力从不含 a2ui_artifact_v1 升级到包含 a2ui_artifact_v1。
        await verifyAppStoreCapabilityUpgradeFlow()
    }

    @MainActor
    private func verifyAppStoreCapabilityUpgradeFlow() async {
        final class VersionState: @unchecked Sendable {
            private let lock = NSLock()
            private var upgraded = false
            func setUpgraded(_ value: Bool) { lock.withLock { upgraded = value } }
            func response() -> VersionResponse {
                let isUpgraded = lock.withLock { upgraded }
                let caps = isUpgraded
                    ? [CodexHTMLAccess.htmlCapability, CodexHTMLAccess.a2uiCapability]
                    : [CodexHTMLAccess.htmlCapability]
                return VersionResponse(
                    name: "agentd",
                    version: "0.1.0+mac.1",
                    installationID: "inst-upgrade-1",
                    capabilities: caps
                )
            }
        }

        let suiteName = "MimiRemote.A2UICapabilityUpgrade.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profile = ConnectionProfile(
            id: "host-upgrade",
            displayName: "Mac",
            endpoint: "http://127.0.0.1:8787",
            lastSuccessfulAt: Date(),
            installationID: "inst-upgrade-1"
        )
        defaults.set(try? JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try? tokenStore.save("tok-upgrade", profileID: profile.id)

        let versionState = VersionState()
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in },
            routeVersionProbe: { _, _, _ in versionState.response() }
        )
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { A2UIStubSessionAPIClient() }
        )

        // 初始（旧 agentd）只含 interactive_artifact_v1。
        appStore.replaceCapabilityNegotiation(
            versionState.response().capabilityNegotiation,
            preserving: appStore.activeHostState
        )
        XCTAssertTrue(appStore.activeHostState.capabilityNegotiation.wasNegotiated)
        XCTAssertTrue(appStore.allowsCodexHTMLPreview)
        XCTAssertFalse(appStore.allowsA2UIArtifact)
        let beforeSnapshot = LocalDraftHostConnectionSnapshot(appStore: appStore)
        XCTAssertFalse(beforeSnapshot.allowsA2UIArtifact)

        // HostStatusStore 探活拿到升级后的 `/api/version` -> activeHostState 与快照同步翻转为 true。
        versionState.setUpgraded(true)
        appStore.applyVerifiedHostCapabilities(
            versionState.response(),
            profileID: profile.id,
            expectedInstallationID: "inst-upgrade-1"
        )
        XCTAssertTrue(appStore.allowsA2UIArtifact)
        let afterHostStatusSnapshot = LocalDraftHostConnectionSnapshot(appStore: appStore)
        XCTAssertTrue(afterHostStatusSnapshot.allowsA2UIArtifact)
        XCTAssertNotEqual(beforeSnapshot, afterHostStatusSnapshot)

        // 重置为旧能力，再验证重连/回前台路径 `refreshHostCapabilitiesIfApplicable()` 无需强杀即可升级。
        versionState.setUpgraded(false)
        appStore.applyVerifiedHostCapabilities(
            versionState.response(),
            profileID: profile.id,
            expectedInstallationID: "inst-upgrade-1"
        )
        XCTAssertFalse(appStore.allowsA2UIArtifact)
        versionState.setUpgraded(true)
        await sessionStore.refreshHostCapabilitiesIfApplicable()
        XCTAssertTrue(appStore.allowsA2UIArtifact)

        // 模拟在会话列表页（未打开对话）时发生网关意外断线：标记 needsCapabilityRefreshAfterDisconnect，
        // 下次建连前 refreshCapabilitiesIfNeededBeforeConnect() 自动补查升级并清掉脏标记。
        versionState.setUpgraded(false)
        appStore.applyVerifiedHostCapabilities(
            versionState.response(),
            profileID: profile.id,
            expectedInstallationID: "inst-upgrade-1"
        )
        XCTAssertFalse(appStore.allowsA2UIArtifact)
        appStore.needsCapabilityRefreshAfterDisconnect = true
        versionState.setUpgraded(true)
        await appStore.refreshCapabilitiesIfNeededBeforeConnect()
        XCTAssertTrue(appStore.allowsA2UIArtifact)
        XCTAssertFalse(appStore.needsCapabilityRefreshAfterDisconnect)
    }

    func testExpiredGrantAutoRecoversOnConcurrentRegrantAndSoftTTLWithoutLooping() async throws {
        let oldArtifactID = "11111111111111111111111111111111"
        let newArtifactID = "22222222222222222222222222222222"

        // 1. CodexHTMLCatalog CAS 驱逐：不会误删期间并发写入的 newArtifactID。
        let codexURL = URL(string: "wss://host.invalid/api/app-server/ws")!
        var catalog = try XCTUnwrap(CodexHTMLCatalog(gateway: codexURL, allowsA2UI: true))
        func makeFrame(artifactID: String) throws -> CodexInboundFrame {
            let payload: [String: Any] = [
                "method": "item/completed",
                "params": [
                    "threadId": "thread-cas",
                    "turnId": "turn-1",
                    "item": ["id": "item-1", "type": "agentMessage", "text": "See plans/options.a2ui.jsonl"]
                ],
                "mimiPresentation": ["blocks": [[
                    "blockId": validBlockID,
                    "artifactId": artifactID,
                    "threadId": "thread-cas",
                    "turnId": "turn-1",
                    "itemId": "item-1",
                    "anchor": 0,
                    "kind": "a2ui",
                    "relativePath": "plans/options.a2ui.jsonl"
                ]]]
            ]
            return try JSONDecoder().decode(
                CodexInboundFrame.self,
                from: JSONSerialization.data(withJSONObject: payload)
            )
        }
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        _ = catalog.record(try makeFrame(artifactID: oldArtifactID), now: t0)
        XCTAssertEqual(catalog.a2uiAccessRecord(sessionID: "thread-cas", item: validItem, blockID: validBlockID)?.access.artifactID, oldArtifactID)
        XCTAssertTrue(try XCTUnwrap(catalog.a2uiAccessRecord(sessionID: "thread-cas", item: validItem, blockID: validBlockID)).isSoftExpired(now: t0.addingTimeInterval(15 * 60)))
        XCTAssertFalse(try XCTUnwrap(catalog.a2uiAccessRecord(sessionID: "thread-cas", item: validItem, blockID: validBlockID)).isSoftExpired(now: t0.addingTimeInterval(10 * 60)))

        _ = catalog.record(try makeFrame(artifactID: newArtifactID), now: t0.addingTimeInterval(60))
        XCTAssertFalse(catalog.evictA2UIAccess(sessionID: "thread-cas", item: validItem, blockID: validBlockID, matchingArtifactID: oldArtifactID))
        XCTAssertEqual(catalog.a2uiAccess(sessionID: "thread-cas", item: validItem, blockID: validBlockID)?.artifactID, newArtifactID)
        XCTAssertTrue(catalog.evictA2UIAccess(sessionID: "thread-cas", item: validItem, blockID: validBlockID, matchingArtifactID: newArtifactID))
        XCTAssertNil(catalog.a2uiAccess(sessionID: "thread-cas", item: validItem, blockID: validBlockID))

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [A2UIReaderTestProtocol.self]

        // 2. 在途 404 期间并发到达 newArtifactID（如 session-entry `thread/turns/list`）：
        // 即使 allowHistoryRefresh=false，CAS 驱逐不会删除 newArtifactID，并以 0 次额外 RPC 直接重试成功。
        let concurrentTransport = A2UIScriptedTransport(
            sessionID: "session-codex",
            turnID: "turn-1",
            itemID: "item-1",
            blockID: validBlockID,
            artifactID: oldArtifactID,
            refreshArtifactID: newArtifactID,
            grantOnConnect: true
        )
        let concurrentRuntime = Self.makeRuntime(
            provider: "codex",
            endpoint: "https://scripted-by-artifact.a2ui.invalid",
            allowsA2UI: true,
            transport: concurrentTransport,
            configuration: config
        )
        let requestedIDsLock = NSLock()
        var requestedIDs: [String] = []
        A2UIReaderTestProtocol.setScriptedHandler { artifactID in
            requestedIDsLock.withLock { requestedIDs.append(artifactID) }
            if artifactID == oldArtifactID {
                // 在 404 返回前模拟并发到达的新授权帧。
                concurrentTransport.injectLiveGrant(artifactID: newArtifactID)
                Thread.sleep(forTimeInterval: 0.05)
                return 404
            }
            return artifactID == newArtifactID ? 200 : 404
        }
        defer { A2UIReaderTestProtocol.setScriptedHandler(nil) }

        let concurrentResult = try await concurrentRuntime.readA2UIArtifact(
            sessionID: "session-codex",
            item: validItem,
            blockID: validBlockID,
            allowHistoryRefresh: false
        )
        if case .loaded(let data, _) = concurrentResult {
            XCTAssertEqual(data, Data(A2UIP0Prompt.writableExampleJSONL.utf8))
        } else {
            XCTFail("Expected zero-RPC recovery using concurrently arrived artifactId_new")
        }
        XCTAssertEqual(concurrentTransport.historyRefreshCount, 0)
        XCTAssertEqual(requestedIDsLock.withLock { requestedIDs }, [oldArtifactID, newArtifactID])
        await concurrentRuntime.shutdownForHostSwitch()

        // 3. 超过 14m 软有效期的缓存授权：开启 allowHistoryRefresh 时先做 1 次同连接刷新，
        // 跳过必败的旧 404，首笔 HTTP 请求直接命中新 artifactId 返回 200。
        let ttlTransport = A2UIScriptedTransport(
            sessionID: "session-codex",
            turnID: "turn-1",
            itemID: "item-1",
            blockID: validBlockID,
            artifactID: oldArtifactID,
            refreshArtifactID: newArtifactID,
            grantOnConnect: true
        )
        let ttlRuntime = Self.makeRuntime(
            provider: "codex",
            endpoint: "https://scripted-by-artifact.a2ui.invalid",
            allowsA2UI: true,
            transport: ttlTransport,
            configuration: config
        )
        _ = try await ttlRuntime.ensureConnection()
        await ttlRuntime.setA2UIClockForTest { Date().addingTimeInterval(15 * 60) }
        requestedIDsLock.withLock { requestedIDs.removeAll() }
        A2UIReaderTestProtocol.setScriptedHandler { artifactID in
            requestedIDsLock.withLock { requestedIDs.append(artifactID) }
            return artifactID == newArtifactID ? 200 : 404
        }

        let ttlResult = try await ttlRuntime.readA2UIArtifact(
            sessionID: "session-codex",
            item: validItem,
            blockID: validBlockID,
            allowHistoryRefresh: true
        )
        if case .loaded(let data, _) = ttlResult {
            XCTAssertEqual(data, Data(A2UIP0Prompt.writableExampleJSONL.utf8))
        } else {
            XCTFail("Expected proactive soft-TTL refresh to load without 404 flash")
        }
        XCTAssertEqual(ttlTransport.historyRefreshCount, 1)
        XCTAssertEqual(requestedIDsLock.withLock { requestedIDs }, [newArtifactID])
        await ttlRuntime.shutdownForHostSwitch()

        // 4. 持续 404（真正已吊销/未授权）：至多做 1 次受控刷新后干净返回 .unauthorized，绝不循环。
        let persistentTransport = A2UIScriptedTransport(
            sessionID: "session-codex",
            turnID: "turn-1",
            itemID: "item-1",
            blockID: validBlockID,
            artifactID: oldArtifactID,
            refreshArtifactID: newArtifactID,
            grantOnConnect: true
        )
        let persistentRuntime = Self.makeRuntime(
            provider: "codex",
            endpoint: "https://scripted-by-artifact.a2ui.invalid",
            allowsA2UI: true,
            transport: persistentTransport,
            configuration: config
        )
        requestedIDsLock.withLock { requestedIDs.removeAll() }
        A2UIReaderTestProtocol.setScriptedHandler { artifactID in
            requestedIDsLock.withLock { requestedIDs.append(artifactID) }
            return 404
        }

        do {
            _ = try await persistentRuntime.readA2UIArtifact(
                sessionID: "session-codex",
                item: validItem,
                blockID: validBlockID,
                allowHistoryRefresh: true
            )
            XCTFail("Expected .unauthorized on persistent 404")
        } catch let failure as A2UIArtifactFetchFailure {
            XCTAssertEqual(failure, .unauthorized)
        }
        XCTAssertEqual(persistentTransport.historyRefreshCount, 1)
        XCTAssertEqual(requestedIDsLock.withLock { requestedIDs }, [oldArtifactID, newArtifactID])
        await persistentRuntime.shutdownForHostSwitch()
    }

    @MainActor
    func testFreshGrantEventRecoversUnauthorizedCardOnIdenticalDescriptorAndClearsOnBackground() async throws {
        let mockClient = A2UIStubSessionAPIClient()
        let (appStore, sessionStore, session) = Self.makeStores(
            provider: "codex",
            negotiated: true,
            apiClient: mockClient
        )
        let payload = Data(A2UIP0Prompt.writableExampleJSONL.utf8)
        let version = Self.sha256Hex(payload)

        let dUnauthorized = A2UIArtifactDescriptor(
            sessionID: session.id,
            item: HTMLArtifact.Item(turnID: "turn-1", itemID: "item-1")!,
            blockID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            anchor: 0,
            relativePath: "plans/expired.a2ui.jsonl"
        )
        let dMissingFile = A2UIArtifactDescriptor(
            sessionID: session.id,
            item: HTMLArtifact.Item(turnID: "turn-1", itemID: "item-1")!,
            blockID: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            anchor: 1,
            relativePath: "plans/missing.a2ui.jsonl"
        )
        sessionStore.applyA2UIArtifactEvent(
            .granted(runtimeProvider: "codex", descriptors: [dUnauthorized, dMissingFile])
        )
        let firstGrantVersion = sessionStore.a2uiGrantRefreshVersion

        let controller = A2UIConversationController()
        let scope = sessionStore.a2uiConversationScope
        let scopeUnauthorized = controller.cardScope(for: dUnauthorized, messageID: "m1", in: scope)
        let scopeMissing = controller.cardScope(for: dMissingFile, messageID: "m1", in: scope)

        mockClient.nextReadHandler = { _, _, blockID, _, _ in
            if blockID == dUnauthorized.blockID {
                throw A2UIArtifactFetchFailure.unauthorized
            }
            throw A2UIArtifactFetchFailure.fileNotFound
        }
        controller.open(dUnauthorized, messageID: "m1", in: scope, sessionStore: sessionStore, automatic: true)
        controller.open(dMissingFile, messageID: "m1", in: scope, sessionStore: sessionStore, automatic: true)
        try await Self.waitUntil {
            controller.state(for: scopeUnauthorized, in: scope) == .fetchFailed(.unauthorized)
                && controller.state(for: scopeMissing, in: scope) == .fetchFailed(.fileNotFound)
        }

        // 在卡片报错后开始订阅，不得重放初次授权。相同描述符的两次重签在同一帧内分别送达。
        var refreshes: [A2UIGrantRefreshEvent] = []
        let subscription = sessionStore.a2uiGrantRefreshes.sink { refresh in
            refreshes.append(refresh)
            controller.recoverUnauthorizedCards(from: refresh, in: scope, sessionStore: sessionStore)
        }
        defer { subscription.cancel() }
        XCTAssertTrue(refreshes.isEmpty)
        var recoveredBlocks: [(blockID: String, allowHistoryRefresh: Bool)] = []
        mockClient.nextReadHandler = { _, _, blockID, _, allowRefresh in
            recoveredBlocks.append((blockID, allowRefresh))
            return .loaded(data: payload, contentVersion: version)
        }
        let descriptorsBefore = sessionStore.a2uiDescriptorsByItem
        sessionStore.applyA2UIArtifactEvent(.granted(runtimeProvider: "codex", descriptors: [dUnauthorized]))
        sessionStore.applyA2UIArtifactEvent(.granted(runtimeProvider: "codex", descriptors: [dMissingFile]))
        XCTAssertEqual(sessionStore.a2uiDescriptorsByItem, descriptorsBefore)
        XCTAssertEqual(refreshes.map(\.version), [firstGrantVersion + 1, firstGrantVersion + 2])
        try await Self.waitUntil { controller.state(for: scopeUnauthorized, in: scope) == .ready }
        XCTAssertEqual(recoveredBlocks.count, 1)
        XCTAssertEqual(recoveredBlocks.first?.blockID, dUnauthorized.blockID)
        XCTAssertEqual(recoveredBlocks.first?.allowHistoryRefresh, false)
        XCTAssertEqual(controller.state(for: scopeMissing, in: scope), .fetchFailed(.fileNotFound))

        // 持续未授权场景：同一 grant version 重复触发不会循环重试。
        let dStillDenied = A2UIArtifactDescriptor(
            sessionID: session.id,
            item: HTMLArtifact.Item(turnID: "turn-2", itemID: "item-2")!,
            blockID: "cccccccccccccccccccccccccccccccc",
            anchor: 0,
            relativePath: "plans/denied.a2ui.jsonl"
        )
        sessionStore.applyA2UIArtifactEvent(.granted(runtimeProvider: "codex", descriptors: [dStillDenied]))
        let scopeDenied = controller.cardScope(for: dStillDenied, messageID: "m2", in: scope)
        mockClient.nextReadHandler = { _, _, _, _, _ in throw A2UIArtifactFetchFailure.unauthorized }
        let readsBeforeOpen = mockClient.readA2UICount
        controller.open(dStillDenied, messageID: "m2", in: scope, sessionStore: sessionStore, automatic: false)
        // 在首次读取仍在进行时送达的刷新不能提前触发第二次读取，或留到失败后重放。
        sessionStore.applyA2UIArtifactEvent(.granted(runtimeProvider: "codex", descriptors: [dStillDenied]))
        try await Self.waitUntil { controller.state(for: scopeDenied, in: scope) == .fetchFailed(.unauthorized) }
        XCTAssertEqual(mockClient.readA2UICount, readsBeforeOpen + 1)

        let readsBeforeDeniedRecovery = mockClient.readA2UICount
        sessionStore.applyA2UIArtifactEvent(.granted(runtimeProvider: "codex", descriptors: [dStillDenied]))
        let deniedGrant = try XCTUnwrap(refreshes.last)
        try await Self.waitUntil {
            mockClient.readA2UICount == readsBeforeDeniedRecovery + 1
                && controller.state(for: scopeDenied, in: scope) == .fetchFailed(.unauthorized)
        }
        controller.recoverUnauthorizedCards(from: deniedGrant, in: scope, sessionStore: sessionStore)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(mockClient.readA2UICount, readsBeforeDeniedRecovery + 1)

        // Bug B 回归：退后台（suspendForBackground）与 activeRuntimeBundle 退役均立即清空旧描述符，
        // 避免回前台或切路由后拿死 bundle 的描述符误发请求并首开报 .unauthorized。
        XCTAssertFalse(sessionStore.a2uiDescriptorsByItem.isEmpty)
        let revBeforeBackground = sessionStore.a2uiRevocationVersion
        sessionStore.suspendForBackground()
        XCTAssertTrue(sessionStore.a2uiDescriptorsByItem.isEmpty)
        XCTAssertEqual(sessionStore.a2uiRevocationVersion, revBeforeBackground + 1)

        // 验证 activeRuntimeBundle 置空（resetConnectionRoute / suspendCredentialsForBackground）也会立即清空。
        _ = appStore.runtimeBundle(endpoint: "http://127.0.0.1:8787", token: "tok")
        sessionStore.applyA2UIArtifactEvent(.granted(runtimeProvider: "codex", descriptors: [dUnauthorized]))
        XCTAssertFalse(sessionStore.a2uiDescriptorsByItem.isEmpty)
        appStore.resetConnectionRoute()
        XCTAssertTrue(sessionStore.a2uiDescriptorsByItem.isEmpty)
    }
}

// MARK: - Test Support

extension A2UIIntegrationTests {
    @MainActor
    static func waitUntil(
        timeoutSeconds: TimeInterval = 3,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    @MainActor
    static func makeStores(
        provider: String,
        negotiated: Bool,
        apiClient: SessionStoreAPIClient
    ) -> (AppStore, SessionStore, AgentSession) {
        let suiteName = "MimiRemote.A2UIIntegrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: A2UITestKeychain())
        )
        if negotiated {
            appStore.replaceCapabilityNegotiation(
                .init(
                    wasNegotiated: true,
                    declared: [CodexHTMLAccess.htmlCapability, CodexHTMLAccess.a2uiCapability],
                    statuses: []
                ),
                preserving: appStore.activeHostState
            )
        }
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { apiClient }
        )
        let project = AgentProject(id: "proj-1", name: "Repo", path: "/tmp/repo")
        let session = AgentSession(
            id: "sess-\(provider)",
            projectID: project.id,
            project: project.name,
            dir: project.path,
            title: "Session",
            status: "history",
            source: provider,
            runtimeProvider: provider,
            resumeID: "sess-\(provider)",
            createdAt: Date(),
            updatedAt: Date(),
            canAcceptDirectInput: true
        )
        store.projects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id
        return (appStore, store, session)
    }
}

private extension A2UIIntegrationTests {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func makeRuntime(
        provider: String,
        endpoint: String,
        allowsA2UI: Bool,
        transport: A2UIScriptedTransport,
        configuration: URLSessionConfiguration
    ) -> CodexAppServerSessionRuntime {
        makeRuntime(
            provider: provider,
            endpoint: endpoint,
            allowsA2UI: allowsA2UI,
            transportFactory: { transport },
            configuration: configuration
        )
    }

    static func makeRuntime(
        provider: String,
        endpoint: String,
        allowsA2UI: Bool,
        transportFactory: @escaping () -> CodexAppServerTransport,
        configuration: URLSessionConfiguration
    ) -> CodexAppServerSessionRuntime {
        let wsHost = URL(string: endpoint)?.host ?? "host.invalid"
        let wsURL = provider == "codex"
            ? "wss://\(wsHost)/api/app-server/ws"
            : "wss://\(wsHost)/api/app-server/ws?runtime=\(provider)"
        let project = AgentProject(id: "proj", name: "Demo", path: "/tmp/repo")
        let channel = CodexAppServerChannelMetadata(
            id: provider,
            runtimeID: provider,
            title: provider.capitalized,
            provider: provider,
            type: "app_server",
            protocolName: nil,
            enabled: true,
            gatewayWSURL: wsURL,
            gatewayAvailable: true,
            managed: true,
            experimental: nil,
            lifecycle: nil,
            bridge: nil,
            methods: ["thread/items/list"],
            capabilities: nil
        )
        let config = CodexAppServerConfigResponse(
            gatewayWSURL: wsURL,
            runtime: .init(
                type: provider,
                transport: "local",
                managed: true,
                gatewayAvailable: true,
                upstreamConfigured: true,
                running: true,
                initialized: true,
                pendingRequests: 0
            ),
            channels: [channel],
            projects: [project],
            policy: .init(allowedMethods: ["thread/items/list"], projectsSource: "fixture")
        )
        return CodexAppServerSessionRuntime(
            endpoint: endpoint,
            token: "tok",
            runtimeProvider: provider,
            allowsA2UIArtifact: allowsA2UI,
            transportFactory: transportFactory,
            htmlReader: CodexHTMLReader(configuration: configuration),
            a2uiReader: A2UIArtifactReader(configuration: configuration),
            initialConfig: config,
            configProvider: { config }
        )
    }
}

private extension CodexAppServerSessionRuntime {
    func seedActiveTurnForA2UITest(session: AgentSession) {
        contextsBySessionID[session.id] = CodexAppServerSessionContext(
            session: session,
            cwd: session.dir,
            activeTurnID: session.activeTurnID
        )
    }

    func clearActiveTurnForA2UITest(sessionID: SessionID) {
        contextsBySessionID[sessionID]?.activeTurnID = nil
    }

    func setA2UIClockForTest(_ clock: @escaping @Sendable () -> Date) {
        a2uiClock = clock
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

final class A2UIStubSessionAPIClient: SessionStoreAPIClient {
    var reconnectSession: SessionResponse?
    var sessionHandler: ((String, EventSequence?) async throws -> SessionResponse)?
    var messagesHandler: ((SessionID, String?, Int?) async throws -> [CodexHistoryMessage])?
    var historyRequestCount = 0
    var readA2UICount = 0
    var readFileCount = 0
    var nextReadHandler: ((SessionID, HTMLArtifact.Item, String, String?, Bool) async throws -> A2UIArtifactFetchResult)?

    func readA2UIArtifact(
        sessionID: SessionID,
        item: HTMLArtifact.Item,
        blockID: String,
        knownContentVersion: String?,
        allowHistoryRefresh: Bool
    ) async throws -> A2UIArtifactFetchResult {
        readA2UICount += 1
        if let nextReadHandler {
            return try await nextReadHandler(sessionID, item, blockID, knownContentVersion, allowHistoryRefresh)
        }
        throw A2UIArtifactFetchFailure.unavailable
    }

    func readFile(path: String) async throws -> FileReadResponse {
        readFileCount += 1
        throw AgentAPIError.invalidResponse
    }

    func readFile(path: String, maxBytes: Int?) async throws -> FileReadResponse {
        readFileCount += 1
        throw AgentAPIError.invalidResponse
    }

    func readImageFile(path: String, variant: FileImageVariant, ifVersion: String?) async throws -> FileImageReadResponse {
        throw AgentAPIError.invalidResponse
    }

    func projects() async throws -> [AgentProject] { [] }
    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        reconnectSession.map { [$0.session] } ?? []
    }
    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        if let sessionHandler { return try await sessionHandler(id, afterSeq) }
        guard let reconnectSession, reconnectSession.session.id == id else { throw AgentAPIError.invalidResponse }
        return reconnectSession
    }
    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        throw AgentAPIError.invalidResponse
    }
    func stopSession(id: String) async throws {}
    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        historyRequestCount += 1
        if let messagesHandler { return try await messagesHandler(sessionID, before, limit) }
        return []
    }
}

private final class A2UIScriptedTransport: CodexAppServerTransport {
    private let sessionID: SessionID
    private let turnID: TurnID
    private let itemID: String
    private let blockID: String
    private let artifactID: String
    private let refreshArtifactID: String
    private let grantOnConnect: Bool
    private let historyResults: [String: [String: Any]]
    private let lock = NSLock()
    private var inbound: [String] = []
    private var waiter: CheckedContinuation<String?, Error>?
    private var closed = false
    private(set) var capturedBindingHeader: String?
    private(set) var capturedCapabilitiesHeader: String?
    private(set) var historyRefreshCount = 0
    var isClosed: Bool { lock.withLock { closed } }

    init(
        sessionID: SessionID,
        turnID: TurnID,
        itemID: String,
        blockID: String,
        artifactID: String,
        refreshArtifactID: String? = nil,
        grantOnConnect: Bool,
        historyResults: [String: [String: Any]] = [:]
    ) {
        self.sessionID = sessionID
        self.turnID = turnID
        self.itemID = itemID
        self.blockID = blockID
        self.artifactID = artifactID
        self.refreshArtifactID = refreshArtifactID ?? artifactID
        self.grantOnConnect = grantOnConnect
        self.historyResults = historyResults
    }

    func injectHTMLGrant(blockID: String, artifactID: String) throws {
        let text = "<mimi-visualization id=\"\(blockID)\"></mimi-visualization>"
        let frame: [String: Any] = [
            "method": "item/completed",
            "params": [
                "threadId": sessionID, "turnId": turnID,
                "item": ["id": itemID, "type": "agentMessage", "text": text]
            ] as [String: Any],
            "mimiPresentation": ["blocks": [[
                "blockId": blockID, "artifactId": artifactID, "kind": "html",
                "threadId": sessionID, "turnId": turnID, "itemId": itemID, "anchor": 0
            ] as [String: Any]]]
        ]
        enqueue(String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self))
    }

    func injectLiveGrant(artifactID: String) {
        let live: [String: Any] = [
            "method": "item/completed",
            "params": [
                "threadId": sessionID,
                "turnId": turnID,
                "item": ["id": itemID, "type": "agentMessage", "text": "See options.a2ui.jsonl"]
            ],
            "mimiPresentation": ["blocks": [[
                "blockId": blockID,
                "artifactId": artifactID,
                "threadId": sessionID,
                "turnId": turnID,
                "itemId": itemID,
                "anchor": 0,
                "kind": "a2ui",
                "relativePath": "plans/options.a2ui.jsonl"
            ]]]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: live) {
            enqueue(String(decoding: data, as: UTF8.self))
        }
    }

    func connect(url: URL, token: String) async throws {}

    func connect(url: URL, token: String, htmlBinding: String?, artifactCapabilities: String?) async throws {
        lock.lock()
        capturedBindingHeader = htmlBinding
        capturedCapabilitiesHeader = artifactCapabilities
        lock.unlock()
        if grantOnConnect {
            injectLiveGrant(artifactID: artifactID)
        }
    }

    func send(_ text: String) async throws {
        guard let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let method = obj["method"] as? String,
              let id = obj["id"] else { return }
        let response: [String: Any]
        switch method {
        case "initialize":
            response = ["id": id, "result": ["userAgent": "scripted"]]
        case "thread/items/list":
            lock.lock()
            historyRefreshCount += 1
            lock.unlock()
            response = [
                "id": id,
                "result": [
                    "data": [[
                        "turnId": turnID,
                        "turnStatus": "completed",
                        "item": ["id": itemID, "type": "agentMessage", "text": "See options.a2ui.jsonl"]
                    ]],
                    "nextCursor": NSNull()
                ],
                "mimiPresentation": ["blocks": [[
                    "blockId": blockID,
                    "artifactId": refreshArtifactID,
                    "threadId": sessionID,
                    "turnId": turnID,
                    "itemId": itemID,
                    "anchor": 0,
                    "kind": "a2ui",
                    "relativePath": "plans/options.a2ui.jsonl"
                ]]]
            ]
        default:
            response = ["id": id, "result": historyResults[method] ?? [:]]
        }
        let data = try JSONSerialization.data(withJSONObject: response)
        enqueue(String(decoding: data, as: UTF8.self))
    }

    func receive() async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !inbound.isEmpty {
                let next = inbound.removeFirst()
                lock.unlock()
                continuation.resume(returning: next)
            } else if closed {
                lock.unlock()
                continuation.resume(returning: nil)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    func close() async {
        lock.lock()
        closed = true
        let pending = waiter
        waiter = nil
        lock.unlock()
        pending?.resume(returning: nil)
    }

    private func enqueue(_ text: String) {
        lock.lock()
        if let pending = waiter {
            waiter = nil
            lock.unlock()
            pending.resume(returning: text)
        } else {
            inbound.append(text)
            lock.unlock()
        }
    }
}

private final class A2UIReaderTestProtocol: URLProtocol {
    private static let handlerLock = NSLock()
    private static var scriptedHandler: ((String) -> Int)?

    static func setScriptedHandler(_ handler: ((String) -> Int)?) {
        handlerLock.withLock { scriptedHandler = handler }
    }

    private static func requestArtifactID(from request: URLRequest) -> String? {
        let bodyData: Data?
        if let body = request.httpBody {
            bodyData = body
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let read = stream.read(&chunk, maxLength: chunk.count)
                if read > 0 { buffer.append(chunk, count: read) } else { break }
            }
            bodyData = buffer
        } else {
            bodyData = nil
        }
        guard let bodyData,
              let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] else {
            return nil
        }
        return json["artifactId"] as? String
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url,
              url.path == "/api/artifacts/read",
              url.query == nil,
              request.httpMethod == "POST",
              !request.httpShouldHandleCookies,
              request.value(forHTTPHeaderField: CodexHTMLAccess.header)?.count == 64 else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let payload = Data(A2UIP0Prompt.writableExampleJSONL.utf8)
        let version = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        var status = 200
        var headers: [String: String] = [
            "Content-Type": "application/octet-stream",
            "X-Mimi-Content-Version": version
        ]
        var body = payload

        switch url.host {
        case "scripted-by-artifact.a2ui.invalid":
            let artifactID = Self.requestArtifactID(from: request) ?? ""
            let scriptedStatus = Self.handlerLock.withLock { Self.scriptedHandler }?(artifactID) ?? 404
            status = scriptedStatus
            if status != 200 {
                body = Data()
                headers = [:]
            }
        case "ok.a2ui.invalid":
            break
        case "unchanged.a2ui.invalid":
            status = 204
            body = Data()
            headers = ["X-Mimi-Content-Version": version]
        case "grant-missing.a2ui.invalid":
            status = 404
            body = Data()
            headers = [:]
        case "file-not-found.a2ui.invalid":
            status = 404
            body = Data()
            headers = [CodexHTMLAccess.errorHeader: CodexHTMLAccess.fileNotFoundError]
        case "too-large.a2ui.invalid":
            status = 413
            body = Data()
            headers = [:]
        case "stream-overflow.a2ui.invalid":
            body = Data(repeating: 0x61, count: A2UIFormLimits.maxPayloadBytes + 64)
            headers["X-Mimi-Content-Version"] = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        case "busy.a2ui.invalid":
            status = 429
            body = Data()
            headers = ["Retry-After": "3"]
        case "unauthorized.a2ui.invalid":
            status = 401
            body = Data()
            headers = [:]
        case "wrong-sha.a2ui.invalid":
            headers["X-Mimi-Content-Version"] = String(repeating: "0", count: 64)
        case "wrong-mime.a2ui.invalid":
            headers["Content-Type"] = "text/plain"
        case "redirect.a2ui.invalid":
            status = 302
            body = Data()
            headers = ["Location": "https://other.invalid/x"]
        default:
            status = 500
            body = Data()
        }

        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class A2UITestKeychain: KeychainOperating {
    func copyMatching(_ query: CFDictionary, result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { errSecItemNotFound }
    func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus { errSecItemNotFound }
    func add(_ attributes: CFDictionary) -> OSStatus { errSecSuccess }
    func delete(_ query: CFDictionary) -> OSStatus { errSecSuccess }
}
