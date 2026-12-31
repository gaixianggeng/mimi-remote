import CryptoKit
import XCTest
@testable import MimiRemote

@MainActor
final class ConversationHistoryContinuityTests: XCTestCase {
    func testPiTreeSwitchDiscardsLatePagesAndPreservesRetryableInput() async throws {
        let appStore = makeIsolatedAppStore()
        let history = HistoryFixture(appStore: appStore, provider: "pi")
        try await history.read(3...5, next: "older", piBranch: "root")
        let oldPage = Task { await history.store.loadEarlierHistoryForSelectedSession() }
        try await history.waitUntil("旧分支开始翻页") { history.client.requestedMessageCursors.count == 2 }
        history.store.conversationStore.appendLocalUser(
            "待重试", sessionID: history.session.id, clientMessageID: "retry", sendStatus: .failed
        )
        let id = history.session.id
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://localhost:8787", token: "test", runtimeProvider: "pi")
        let events = await runtime.attachEvents(sessionID: id)
        await runtime.handle(CodexAppServerNotification(method: "item/completed", params: .object([
            "threadId": .string(id), "turnId": .string("t6"),
            "item": .object(["type": .string("agentMessage"), "id": .string("a6"), "text": .string("旧分支末条回复")])
        ])))
        await runtime.handle(CodexAppServerNotification(method: "_mimi/pi/branchChanged", params: .object(["threadId": .string(id)])))
        await runtime.finishAttachedEventStreams(sessionID: id)
        var batch: [AgentEvent] = []
        for await event in events { batch.append(event) }
        XCTAssertTrue(batch.contains { if case .messageCompleted = $0 { return true }; return false })
        await history.store.applyRuntimeEventBatch(batch, lease: HostSessionLease(hostScope: appStore.activeHostScope, sessionID: id))
        try await history.waitUntil("切树后重新请求首屏") { history.client.requestedMessageCursors.count == 3 }
        XCTAssertEqual(history.client.requestedMessageCursors, [nil, "older", nil])
        history.client.resolveHistoryRequest(at: 2, with: HistoryMessagesPage(messages: history.rows(3)))
        try await history.waitUntil("新分支加载完成") { history.messages.contains { $0.content == "a3" } }
        history.client.resolveHistoryRequest(at: 1, with: HistoryMessagesPage(messages: history.rows(2)))
        await oldPage.value
        XCTAssertEqual(history.messages.map(\.content), ["q3", "a3", "待重试"])
        XCTAssertEqual(history.messages.last?.clientMessageID, "retry")
        XCTAssertFalse(history.canLoadEarlier)

        appStore.piBranchObserver?(history.session.id)
        try await history.waitUntil("切回空分支") { history.client.requestedMessageCursors.count == 4 }
        history.client.resolveHistoryRequest(at: 3, with: HistoryMessagesPage(messages: []))
        try await history.waitUntil("空分支加载完成") { !history.store.isShowingHistoryLoading(sessionID: history.session.id) }
        XCTAssertEqual(history.messages.map(\.content), ["待重试"])
    }

    func testPiMissedTreeSwitchReplacesSharedAncestorHistoryOnRecovery() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore(), provider: "pi")
        try await history.read(1...4, piBranch: "root")
        try await history.read(2...3, recovering: true, piBranch: "leaf:3")
        history.assertTimeline(2...3)
    }

    func testPiRecoveryBeforeFirstHistoryReadReplacesConfirmedRowsOnly() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore(), provider: "pi")
        let conversation = history.store.conversationStore
        let id = history.session.id
        conversation.appendLocalUser("旧分支", sessionID: id, clientMessageID: "old", sendStatus: .confirmed)
        conversation.appendLocalUser("待确认", sessionID: id, clientMessageID: "pending", sendStatus: .uncertain)
        try await history.read(2...2, recovering: true, piBranch: "fork:2")
        XCTAssertEqual(history.messages.map(\.content), ["q2", "a2", "待确认"])
        XCTAssertEqual(history.messages.last?.clientMessageID, "pending")
    }

    func testHistoryChunkRoundTripAndRejectionOfPartialPages() async throws {
        let size = 512 * 1024
        let prefix = #"{"data":" "#
        let bytes = Data((prefix + String(repeating: "x", count: size - prefix.utf8.count - 1)
            + "中文" + #"","nextCursor":"older"}"#).utf8)
        let ids = [String(repeating: "a", count: 22), String(repeating: "b", count: 22)]
        let expectedHash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let manifest: CodexAppServerJSONValue = .object([
            "ids": .array(ids.map(CodexAppServerJSONValue.string)),
            "byteCount": .int(Int64(bytes.count)), "sha256": .string(expectedHash)
        ])
        func chunk(_ id: String, invalid: Bool = false) -> FileReadResponse {
            var data = id == ids[0] ? bytes.prefix(size) : bytes.suffix(bytes.count - size)
            if invalid { data[data.startIndex] ^= 1 }
            return FileReadResponse(path: "agentd-history-output://" + id, name: "part",
                                    contentType: "application/octet-stream", size: Int64(data.count),
                                    contentBase64: data.base64EncodedString())
        }
        let result = try await CodexAppServerSessionRuntime.readHistoryChunks(manifest) { chunk($0) }
        XCTAssertEqual(result.objectValue?["nextCursor"]?.stringValue, "older")
        XCTAssertEqual(result.objectValue?["data"]?.stringValue?.hasSuffix("中文"), true)
        for corrupt in [false, true] {
            var reads: [String] = []
            do {
                _ = try await CodexAppServerSessionRuntime.readHistoryChunks(manifest) { id in
                    reads.append(id)
                    if id == ids[1] && !corrupt { throw URLError(.networkConnectionLost) }
                    return chunk(id, invalid: id == ids[1])
                }
                XCTFail("缺块或内容不匹配不能发布半页")
            } catch HistoryChunkFailure.invalidContent {
                XCTAssertTrue(corrupt)
                XCTAssertEqual(reads, ids)
            } catch HistoryChunkFailure.retriesExhausted(let cause) {
                XCTAssertFalse(corrupt)
                XCTAssertEqual((cause as? URLError)?.code, .networkConnectionLost)
                XCTAssertEqual(reads, [ids[0], ids[1], ids[1], ids[1]])
            }
        }
    }

    func testExpiredAndMalformedChunkResponsesDoNotInvalidateCursorOrMaskCredentialFailure() async throws {
        let manifest: CodexAppServerJSONValue = .object([
            "ids": .array([.string(String(repeating: "a", count: 22))]),
            "byteCount": .int(1), "sha256": .string(String(repeating: "0", count: 64))
        ])
        for error in [AgentAPIError.invalidResponse, .server(status: 404, message: ""), .credentialsInvalid(status: 401)] {
            do {
                _ = try await CodexAppServerSessionRuntime.readHistoryChunks(manifest) { _ in throw error }
                XCTFail("不能返回损坏或缺失的页面")
            } catch HistoryChunkFailure.invalidContent {
                XCTAssertFalse(error.invalidatesCredentials)
            } catch let rejection as AgentAPIError {
                XCTAssertTrue(error.invalidatesCredentials)
                XCTAssertTrue(rejection.invalidatesCredentials)
            }
        }
    }

    func testChunkFailuresKeepOlderCursorForManualRetryWithoutRestartingPage() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore())
        let id = history.session.id
        try await history.read(21...30, next: "21")
        try await history.read(11...20, before: "21", next: "11")
        for error in [HistoryChunkFailure.invalidContent, .retriesExhausted(URLError(.networkConnectionLost))] {
            let index = history.client.requestedMessageCursors.count
            let load = Task { await history.store.loadEarlierHistoryForSelectedSession() }
            try await history.waitUntil("等待按原游标请求") { history.client.requestedMessageCursors.count > index }
            XCTAssertEqual(history.client.requestedMessageCursors[index], "11")
            history.client.failHistoryRequest(at: index, with: error)
            try await history.waitUntil("分块失败应停止自动重试") {
                !history.store.isLoadingEarlierHistory(sessionID: id)
            }
            await load.value
            XCTAssertEqual(history.client.requestedMessageCursors.count, index + 1)
            XCTAssertTrue(history.store.earlierHistoryFailures.contains(id))
            XCTAssertTrue(history.canLoadEarlier)
            history.assertTimeline(11...30)
            try await history.read(21...30, next: "21")
            XCTAssertEqual(history.store.historyPreviousCursorBySessionID[id], "11")
        }
        try await history.read(1...10, before: "11")
        history.assertTimeline(1...30)
        XCTAssertFalse(history.store.earlierHistoryFailures.contains(id))
        XCTAssertFalse(history.canLoadEarlier)
    }

    func testChunkRetryExhaustionDoesNotRestartItemList() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore())
        try await history.read(1...3, detail: 2)
        try await history.waitForItem(at: 0, turn: 2, cursor: nil)
        history.client.resolveHistoryItemRequest(
            at: 0, result: .failure(HistoryChunkFailure.retriesExhausted(URLError(.timedOut)))
        )
        try await history.waitUntil("停止自动请求，等待手动重试") { history.itemsFinished }
        XCTAssertEqual(history.client.requestedItemContinuations.count, 1)
        history.store.retryHistoryItem(sessionID: history.session.id, turnID: "t2")
        try await history.waitForItem(at: 1, turn: 2, cursor: nil)
        history.client.resolveHistoryItemRequest(at: 1, with: HistoryTurnItemsPage(
            messages: history.rows(2, includeDetail: true), itemIDs: ["q2", "tool2", "a2"], continuation: nil
        ))
        try await history.waitUntil("手动重试应补齐明细") { history.itemsFinished }
        history.assertTimeline(1...3, detail: 2)
    }

    func testSummaryPagesShrinkAtSameCursorWithoutChangingLoadMode() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore())
        for cursor in [nil, "earlier"] as [String?] {
            let start = history.client.requestedMessageLimits.count
            let task = Task { @MainActor in
                if cursor == nil {
                    let didLoad = await history.store.loadHistory(for: history.session, force: true)
                    XCTAssertTrue(didLoad)
                } else {
                    await history.store.loadEarlierHistoryForSelectedSession()
                }
            }
            defer { task.cancel() }
            for (offset, limit) in [20, 5, 2, 1].enumerated() {
                let index = start + offset
                try await history.waitUntil("按原游标缩页") { history.client.requestedMessageLimits.count > index }
                XCTAssertEqual(history.client.requestedMessageLimits[index], limit)
                XCTAssertEqual(history.client.requestedMessageCursors[index], cursor)
                XCTAssertEqual(history.client.requestedMessageLoadModes[index], .full)
                XCTAssertNil(history.store.selectedHistorySavingsNotice)
                if limit > 1 {
                    history.client.failHistoryRequest(at: index, with: historyPolicyError(
                        reason: "history_response_too_large", responseBytes: 6 << 20, maxResponseBytes: 5 << 20,
                        itemsView: "summary"
                    ))
                } else {
                    history.client.resolveHistoryRequest(at: index, with: HistoryMessagesPage(
                        messages: history.rows(cursor == nil ? 2 : 1),
                        previousCursor: cursor == nil ? "earlier" : nil, hasMoreBefore: cursor == nil
                    ))
                }
            }
            await task.value
        }
        history.assertTimeline(1...2)
        XCTAssertFalse(history.canLoadEarlier)
    }

    func testRetryRestoresOnlyTheFailedTurnAndKeepsOtherGapsVisible() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore())
        let sessionID = history.session.id
        let items = (1...2).map { number in
            HistoryTurnItemsContinuation(
                turnID: "t\(number)", turn: ["id": .string("t\(number)"), "status": .string("completed")],
                turnIndex: number - 1, itemOffset: 0, cursor: nil, pageLimit: 50, threadIsActive: false,
                isLatestTurn: number == 2, hasVisibleUserMessageBefore: false
            )
        }
        let page = HistoryMessagesPage(messages: (1...2).flatMap { history.rows($0) }, itemContinuations: items)
        history.store.applyHistoryFirstPage(page, sessionID: sessionID)
        history.store.updateHistoryPageState(
            sessionID: sessionID, page: page, preserveExistingCursorOnEmptyPage: false
        )
        try await history.waitForItem(at: 0, turn: 2, cursor: nil)
        // 最新轮的第一段只缓存在本机，直到最后一段到齐才能替代摘要。
        let follow = items[1].continuing(cursor: "tail", loadedItemCount: 2, hasVisibleUserMessage: true)
        let rows = history.rows(2, includeDetail: true)
        history.client.resolveHistoryItemRequest(at: 0, with: HistoryTurnItemsPage(
            messages: Array(rows.prefix(2)), itemIDs: ["q2", "tool2"], continuation: follow
        ))
        try await history.waitForItem(at: 1, turn: 1, cursor: nil)
        history.client.resolveHistoryItemRequest(at: 1, result: .failure(AgentAPIError.invalidResponse))
        try await history.waitForItem(at: 2, turn: 2, cursor: "tail")
        history.client.resolveHistoryItemRequest(at: 2, result: .failure(CancellationError()))
        try await history.waitUntil("缺页分别保留") { history.itemsFinished }
        history.assertTimeline(1...2)
        XCTAssertEqual(history.store.historyItemFailures[sessionID]?.count, 2)
        history.store.retryHistoryItem(sessionID: sessionID, turnID: "t2")
        try await history.waitForItem(at: 3, turn: 2, cursor: "tail")
        history.client.resolveHistoryItemRequest(at: 3, with: HistoryTurnItemsPage(
            messages: Array(rows.suffix(1)), itemIDs: ["a2"], continuation: nil
        ))
        try await history.waitUntil("重试后第一段也必须发布") { history.itemsFinished }
        history.assertTimeline(1...2, detail: 2)
        XCTAssertEqual(history.store.historyLoadedQualityBySessionID[sessionID], .summary)
        XCTAssertEqual(history.store.historyItemFailures[sessionID]?.count, 1)
        history.store.retryHistoryItem(sessionID: sessionID, turnID: "t1")
        try await history.waitForItem(at: 4, turn: 1, cursor: nil)
        history.client.resolveHistoryItemRequest(at: 4, with: HistoryTurnItemsPage(
            messages: history.rows(1), itemIDs: ["q1", "a1"], continuation: nil
        ))
        try await history.waitUntil("两轮补齐后才是完整首屏") { history.itemsFinished }
        history.assertTimeline(1...2, detail: 2)
        XCTAssertNil(history.store.historyItemFailures[sessionID])
        XCTAssertEqual(history.store.historyLoadedQualityBySessionID[sessionID], .full)
        XCTAssertTrue(history.client.requestedMessageCursors.isEmpty)
    }

    func testOverlappingPagesKeepOlderDetailDuringFirstPageRefresh() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore())
        try await history.read(31...40, next: "31")
        try await history.read(22...31, before: "31", next: "22")
        try await history.read(13...22, before: "22", next: "13")
        try await history.read(4...13, before: "13", next: "4", detail: 8)
        try await history.waitForItem(at: 0, turn: 8, cursor: nil)
        try await history.read(1...4, before: "4")
        history.assertTimeline(1...40)
        let originalIDs = history.messages.map(\.id)

        // 首屏向前滑动，仍与前一次首屏重叠。第 8 轮的详情请求尚未返回。
        try await history.read(35...44, next: "35")
        XCTAssertFalse(history.canLoadEarlier)
        let detail = HistoryTurnItemsPage(
            messages: history.rows(8, includeDetail: true),
            itemIDs: ["q8", "tool8", "a8"],
            continuation: nil
        )
        // 允许继续接收原请求，或换代后重发。旧请求即使迟到也只能合并一次。
        history.client.resolveHistoryItemRequest(at: 0, with: detail)
        try await history.waitUntil("等待早期轮次的详情完成或重新发起") {
            history.client.requestedItemContinuations.count > 1 || history.itemsFinished
        }
        if history.client.requestedItemContinuations.count > 1 {
            try await history.waitForItem(at: 1, turn: 8, cursor: nil)
            history.client.resolveHistoryItemRequest(at: 1, with: detail)
        }
        try await history.waitUntil("刷新后旧页仍应补齐") { history.itemsFinished }
        history.assertTimeline(1...44, detail: 8)
        let retained = history.messages.filter { $0.itemID != "tool8" }.prefix(originalIDs.count)
        XCTAssertEqual(retained.map(\.id), originalIDs)
        XCTAssertEqual(history.client.requestedMessageCursors, [nil, "31", "22", "13", "4", nil])
        XCTAssertNil(history.store.selectedHistorySavingsNotice)
    }

    func testReconnectAfterMoreThanOneNewPageReopensExhaustedHistory() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore())
        try await history.read(3...12, next: "3")
        try await history.read(1...3, before: "3")
        XCTAssertFalse(history.canLoadEarlier)
        history.assertTimeline(1...12)
        let originalIDs = history.messages.map(\.id)

        // App Server 不设置原生 Harness 的 resetsPaginationContext。恢复首屏与旧窗口没有交集。
        try await history.read(28...37, next: "28", recovering: true)
        XCTAssertEqual(Array(history.messages.prefix(originalIDs.count)).map(\.id), originalIDs)
        XCTAssertTrue(history.canLoadEarlier)
        // 这两页位于现有正文中间，无需用户滚回旧会话的最上方再发起分页。
        for (index, range) in [(3, 19...28), (4, 10...19)] {
            try await history.waitUntil("自动补回断线期间缺失的中间页") {
                history.client.requestedMessageCursors.count > index
            }
            XCTAssertEqual(history.client.requestedMessageCursors[index], String(range.upperBound))
            history.client.resolveHistoryRequest(at: index, with: HistoryMessagesPage(
                messages: range.flatMap { history.rows($0) },
                previousCursor: String(range.lowerBound), hasMoreBefore: true
            ))
        }
        try await history.waitUntil("交集页已提交") { !history.store.isLoadingEarlierHistory(sessionID: history.session.id) }
        XCTAssertEqual(history.client.requestedMessageCursors, [nil, "3", nil, "28", "19"])
        XCTAssertNil(history.store.historyPreviousCursorBySessionID[history.session.id])
        history.assertTimeline(1...37)
        XCTAssertEqual(history.messages.prefix(originalIDs.count).map(\.id), originalIDs)
        XCTAssertFalse(history.canLoadEarlier)
        XCTAssertNil(history.store.selectedHistorySavingsNotice)
    }

    func testDisjointPagesKeepCursorOrderAtEqualTimestampsAndReconnectToDeepCursor() async throws {
        for exhausted in [false, true] {
            let history = HistoryFixture(appStore: makeIsolatedAppStore())
            history.sameTime = true
            try await history.read(11...20, next: "11")
            try await history.read(1...10, before: "11", next: exhausted ? nil : "deep")
            history.assertTimeline(1...20)
            let originalIDs = history.messages.map(\.id)
            try await history.read(31...40, next: "31", recovering: true)
            for (index, range) in [(3, 21...30), (4, 11...20)] {
                try await history.waitUntil("等待排他游标自动补页") {
                    history.client.requestedMessageCursors.count > index
                }
                history.client.resolveHistoryRequest(at: index, with: HistoryMessagesPage(
                    messages: range.flatMap { history.rows($0) },
                    previousCursor: String(range.lowerBound), hasMoreBefore: true
                ))
            }
            let id = history.session.id
            try await history.waitUntil("等交集提交") { !history.store.isLoadingEarlierHistory(sessionID: id) }
            history.assertTimeline(1...40)
            XCTAssertEqual(history.messages.prefix(originalIDs.count).map(\.id), originalIDs)
            XCTAssertEqual(history.client.requestedMessageCursors, [nil, "11", nil, "31", "21"])
            XCTAssertNil(history.store.historyGapBoundaries[id])
            XCTAssertEqual(history.canLoadEarlier, !exhausted)
            XCTAssertEqual(history.store.historyPreviousCursorBySessionID[id], exhausted ? nil : "deep")
            if !exhausted {
                try await history.read(0...0, before: "deep")
                history.assertTimeline(0...40)
            }
        }
    }

    func testSecondReconnectResumesInterruptedGapInCursorOrderAndIgnoresLateResponse() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore())
        history.sameTime = true
        try await history.read(11...20, next: "11")
        try await history.read(1...10, before: "11", next: "deep")
        let originalIDs = history.messages.map(\.id)
        try await history.read(31...40, next: "31", recovering: true)
        try await history.waitUntil("第一次重连已经开始补页") { history.client.requestedMessageCursors.count == 4 }
        try await history.read(51...60, next: "51", recovering: true)
        // 旧请求在新的首屏之后才返回，不得清掉新一代游标或插入错误内容。
        history.client.resolveHistoryRequest(at: 3, with: HistoryMessagesPage(messages: history.rows(99)))
        for (index, range) in [(5, 41...50), (6, 31...40), (7, 21...30), (8, 11...20)] {
            try await history.waitUntil("先接回第二次重连的窗口，再继续第一次补页") {
                history.client.requestedMessageCursors.count > index
            }
            history.client.resolveHistoryRequest(at: index, with: HistoryMessagesPage(
                messages: range.flatMap { history.rows($0) },
                previousCursor: String(range.lowerBound), hasMoreBefore: true
            ))
        }
        let id = history.session.id
        try await history.waitUntil("所有缺口都已补齐") { history.store.historyGapBoundaries[id] == nil }
        history.assertTimeline(1...60)
        XCTAssertEqual(history.messages.prefix(originalIDs.count).map(\.id), originalIDs)
        XCTAssertEqual(history.client.requestedMessageCursors, [nil, "11", nil, "31", nil, "51", "41", "31", "21"])
        XCTAssertEqual(history.store.historyPreviousCursorBySessionID[id], "deep")
        XCTAssertEqual(history.store.historySeenPreviousCursorsBySessionID[id], ["11", "deep"])
    }

    func testWiderPageCrossingShortReconnectWindowKeepsEarlierTurnsInPlace() async throws {
        for refresh in [false, true] {
            let history = HistoryFixture(appStore: makeIsolatedAppStore())
            history.sameTime = true
            try await history.read(11...20, next: "11")
            try await history.read(1...10, before: "11", next: "deep")
            let originalIDs = history.messages.map(\.id)
            try await history.read(31...35, next: "31", recovering: true)
            try await history.waitUntil("缩页后的补页已发出") { history.client.requestedMessageCursors.count == 4 }
            // 10 轮覆盖上一次只读到的 5 轮，并多带回 29、30。无论它是刷新还是补页，
            // 这两轮都应排在旧窗口之后，不能因为时间戳相同而被插到第 1 轮前。
            let window = refresh ? 29...38 : 39...48
            try await history.read(window, next: String(window.lowerBound), recovering: true)
            history.client.resolveHistoryRequest(at: 3, with: HistoryMessagesPage(messages: history.rows(99)))
            let pages = refresh ? [19...28] : [29...38, 21...30, 11...20]
            for (offset, page) in pages.enumerated() {
                let index = 5 + offset
                try await history.waitUntil("跨窗口补页") { history.client.requestedMessageCursors.count > index }
                XCTAssertEqual(history.messages.prefix(originalIDs.count).map(\.id), originalIDs)
                history.client.resolveHistoryRequest(at: index, with: HistoryMessagesPage(
                    messages: page.flatMap { history.rows($0) },
                    previousCursor: String(page.lowerBound), hasMoreBefore: true
                ))
            }
            let id = history.session.id
            try await history.waitUntil("恢复到原分页位置") { history.store.historyGapBoundaries[id] == nil }
            history.assertTimeline(1...window.upperBound)
            XCTAssertEqual(history.store.historyPreviousCursorBySessionID[id], "deep")
            XCTAssertEqual(history.client.requestedMessageCursors.dropFirst(5), refresh ? ["29"] : ["39", "31", "21"])
        }
    }

    func testSummaryChoiceWithOldItemFailureKeepsEarlierPagesInEconomyMode() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore())
        try await history.read(11...20, next: "11", detail: 18)
        try await history.waitForItem(at: 0, turn: 18, cursor: nil)
        history.client.resolveHistoryItemRequest(at: 0, result: .failure(AgentAPIError.invalidResponse))
        try await history.waitUntil("保留失败的明细") { history.itemsFinished }
        XCTAssertNotNil(history.store.historyItemFailures[history.session.id]?["t18"])
        try await history.read(11...20, next: "11", economy: true)
        try await history.read(1...10, before: "11", economy: true)
        XCTAssertEqual(history.client.requestedMessageLoadModes, [.full, .economy, .economy])
        XCTAssertEqual(history.client.requestedItemContinuations.count, 1)
        history.assertTimeline(1...20)
        try await history.read(11...20, next: "full-11")
        XCTAssertEqual(history.store.historyPreviousCursorBySessionID[history.session.id], "full-11")
        try await history.read(1...10, before: "full-11")
        XCTAssertEqual(history.client.requestedMessageLoadModes.suffix(2), [.full, .full])
    }

    func testNewPaginationContextDiscardsPreviousGapAndDeepCursor() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore())
        try await history.read(11...20, next: "11")
        try await history.read(1...10, before: "11", next: "deep")
        let id = history.session.id
        history.store.selectedSessionID = nil
        history.store.updateHistoryPageState(
            sessionID: id, page: HistoryMessagesPage(
                messages: history.rows(40), previousCursor: "40", hasMoreBefore: true
            ), preserveExistingCursorOnEmptyPage: false
        )
        XCTAssertNotNil(history.store.historyGapBoundaries[id])
        history.store.updateHistoryPageState(
            sessionID: id, page: HistoryMessagesPage(
                messages: history.rows(20), previousCursor: "new", hasMoreBefore: true,
                resetsPaginationContext: true
            ), preserveExistingCursorOnEmptyPage: false
        )
        XCTAssertNil(history.store.historyGapBoundaries[id])
        XCTAssertEqual(history.store.historyPreviousCursorBySessionID[id], "new")
        XCTAssertEqual(history.store.historySeenPreviousCursorsBySessionID[id], ["new"])
    }

    func testEarlierTurnPageRetriesTemporaryDisconnectAtOriginalCursor() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore())
        try await history.read(11...20, next: "older")
        try await history.read(1...10, before: "older", disconnectOnce: true)
        history.assertTimeline(1...20)
        XCTAssertEqual(history.client.requestedMessageCursors, [nil, "older", "older"])
        XCTAssertEqual(history.client.requestedMessageLoadModes, [.full, .full, .full])
        XCTAssertFalse(history.canLoadEarlier)
        XCTAssertNil(history.store.selectedHistorySavingsNotice)
        XCTAssertNil(history.store.errorMessage)
    }

    func testEarlierItemPageRetriesTemporaryDisconnectWithoutReloadingTurns() async throws {
        let history = HistoryFixture(appStore: makeIsolatedAppStore())
        try await history.read(11...20, next: "older")
        try await history.read(1...10, before: "older", detail: 8)
        try await history.waitForItem(at: 0, turn: 8, cursor: nil)
        let first = try XCTUnwrap(history.client.requestedItemContinuations.first)
        let second = first.continuing(cursor: "rest", loadedItemCount: 1, hasVisibleUserMessage: true)
        let rows = history.rows(8, includeDetail: true)
        history.client.resolveHistoryItemRequest(at: 0, with: HistoryTurnItemsPage(
            messages: Array(rows.prefix(1)), itemIDs: ["q8"], continuation: second
        ))
        try await history.waitForItem(at: 1, turn: 8, cursor: "rest")
        history.client.resolveHistoryItemRequest(at: 1, result: .failure(URLError(.networkConnectionLost)))
        try await history.waitForItem(at: 2, turn: 8, cursor: "rest")
        XCTAssertEqual(history.client.requestedItemContinuations.last, second)
        XCTAssertNil(history.store.selectedHistorySavingsNotice)
        history.client.resolveHistoryItemRequest(at: 2, with: HistoryTurnItemsPage(
            messages: Array(rows.dropFirst()), itemIDs: ["tool8", "a8"], continuation: nil
        ))
        try await history.waitUntil("旧轮次的详情重试后应完整提交") { history.itemsFinished }
        history.assertTimeline(1...20, detail: 8)
        XCTAssertEqual(history.client.requestedMessageCursors, [nil, "older"])
        XCTAssertEqual(history.client.requestedItemContinuations.map(\.cursor), [nil, "rest", "rest"])
        XCTAssertEqual(history.store.historyLoadedQualityBySessionID[history.session.id], .full)
        XCTAssertNil(history.store.selectedHistorySavingsNotice)
        XCTAssertNil(history.store.errorMessage)
    }
}

@MainActor
private final class HistoryFixture {
    let session: AgentSession
    let client: OrderedHistoryPageClient
    let store: SessionStore

    init(appStore: AppStore, provider: String = "codex") {
        let project = makeProject(id: "history-pages")
        let session = makeSession(
            id: "long-history", projectID: project.id, title: "历史连续性",
            status: "history", source: provider
        )
        let client = OrderedHistoryPageClient(projects: [project], page: SessionsPage(sessions: [session]))
        self.session = session
        self.client = client
        store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.sessions = [session]
        store.selectedSessionID = session.id
    }

    var sameTime = false
    var messages: [ConversationMessage] { store.conversationStore.messages(for: session.id) }
    var canLoadEarlier: Bool { store.canLoadEarlierHistory(sessionID: session.id) }
    var itemsFinished: Bool { store.historyItemEnrichmentBySessionID[session.id] == nil }

    func rows(_ number: Int, includeDetail: Bool = false) -> [CodexHistoryMessage] {
        func row(_ key: String, _ role: String, _ offset: Int) -> CodexHistoryMessage {
            let item = "\(key)\(number)"
            return CodexHistoryMessage(
                id: "appserver:t\(number):\(item)", role: role,
                kind: key == "tool" ? .commandSummary : .message, content: item,
                createdAt: Date(timeIntervalSince1970: sameTime ? 100 : Double(number * 10 + offset)),
                turnID: "t\(number)", itemID: item, timelineOrdinal: includeDetail ? Int64(offset) : nil,
                turnLifecycle: .completed
            )
        }
        let question = row("q", "user", 0)
        let answer = row("a", "assistant", 2)
        return includeDetail ? [question, row("tool", "system", 1), answer] : [question, answer]
    }

    func read(
        _ turns: ClosedRange<Int>,
        before cursor: String? = nil,
        next: String? = nil,
        detail: Int? = nil,
        recovering: Bool = false,
        disconnectOnce: Bool = false,
        economy: Bool = false,
        piBranch: String? = nil
    ) async throws {
        let continuation = detail.map { number in
            HistoryTurnItemsContinuation(
                turnID: "t\(number)", turn: ["id": .string("t\(number)"), "status": .string("completed")],
                turnIndex: number - turns.lowerBound, itemOffset: 0, cursor: nil, pageLimit: 50,
                threadIsActive: false, isLatestTurn: false, hasVisibleUserMessageBefore: false
            )
        }
        var page = HistoryMessagesPage(
            messages: turns.flatMap { rows($0) }, previousCursor: next, hasMoreBefore: next != nil,
            loadMode: economy ? .economy : .full,
            itemContinuations: continuation.map { [$0] } ?? [],
            turnStates: turns.map { HistoryTurnState(id: "t\($0)", lifecycle: .completed) }
        )
        page.piBranchID = piBranch
        var index = client.requestedMessageCursors.count
        var finished = false
        let request = Task { @MainActor [store, session] in
            defer { finished = true }
            if cursor != nil {
                await store.loadEarlierHistoryForSelectedSession()
            } else if economy {
                await store.loadSummaryHistoryForSelectedSession()
            } else if recovering {
                let generation = store.beginRecoveryHistoryGeneration()
                let loaded = await store.reconcileHistoryForRecovery(
                    sessionID: session.id, generation: generation, reconcilesSessionState: false
                )
                XCTAssertTrue(loaded)
            } else {
                let loaded = await store.loadHistory(for: session, force: true)
                XCTAssertTrue(loaded)
            }
        }
        defer { request.cancel() }
        if disconnectOnce {
            try await waitUntil("等待旧页首次请求") { self.client.requestedMessageCursors.count > index }
            XCTAssertEqual(client.requestedMessageCursors[index], cursor)
            client.failHistoryRequest(at: index, with: URLError(.networkConnectionLost))
            index += 1
        }
        try await waitUntil("等待第 \(turns) 轮历史页请求") { self.client.requestedMessageCursors.count > index }
        XCTAssertEqual(client.requestedMessageCursors[index], cursor)
        client.resolveHistoryRequest(at: index, with: page)
        try await waitUntil("等待第 \(turns) 轮历史页提交") { finished }
    }

    func waitForItem(at index: Int, turn: Int, cursor: String?) async throws {
        try await waitUntil("等待第 \(turn) 轮详情的第 \(index + 1) 次请求") {
            self.client.requestedItemContinuations.count > index
        }
        let request = client.requestedItemContinuations[index]
        XCTAssertEqual(request.turnID, "t\(turn)")
        XCTAssertEqual(request.cursor, cursor)
    }

    func assertTimeline(_ turns: ClosedRange<Int>, detail: Int? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let expected = turns.flatMap { number -> [String] in
            number == detail ? ["q\(number)", "tool\(number)", "a\(number)"] : ["q\(number)", "a\(number)"]
        }
        let actual = messages
        XCTAssertEqual(actual.map(\.content), expected, file: file, line: line)
        XCTAssertEqual(actual.compactMap(\.itemID), expected, file: file, line: line)
        let stableIDs = turns.flatMap { rows($0, includeDetail: $0 == detail) }.map(\.id)
        XCTAssertEqual(actual.compactMap(\.stableID), stableIDs, file: file, line: line)
        XCTAssertEqual(Set(actual.map(\.id)).count, expected.count, file: file, line: line)
    }

    // OrderedHistoryPageClient 的 continuation 不响应 Task 取消。缺少重试或分页提前关闭时要限时失败。
    func waitUntil(_ operation: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "HistoryContinuity", code: 1, userInfo: [NSLocalizedDescriptionKey: operation])
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
