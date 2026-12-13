import XCTest
@testable import MimiRemote

/// opening snapshot 只补历史页之后的缺口，同时仍用完整快照恢复与对账状态。
@MainActor
final class HarnessSnapshotReplayTests: XCTestCase {
    private let sessionID: SessionID = "h00-replay-session"

    func testReplayDisabledProjectsOnlyRecordsAfterCoveredSequenceButReconcilesAll() async throws {
        let oldUser = messageEvent(type: HarnessWireEventType.userMessage, seq: 10, text: "旧用户消息")
        let oldAssistant = messageEvent(
            type: HarnessWireEventType.assistantMessage,
            seq: 11,
            text: "旧助手消息"
        )
        let oldTurnStart = turnEvent(type: HarnessWireEventType.turnStart, seq: 12, turn: 3)
        let oldTurnEnd = turnEvent(type: HarnessWireEventType.turnEnd, seq: 13, turn: 3)
        let gapUser = messageEvent(type: HarnessWireEventType.userMessage, seq: 21, text: "缺口消息")
        let opening = snapshot(
            cursor: 21,
            events: [gapUser, oldTurnEnd, oldAssistant, oldTurnStart, oldUser]
        )
        var reconciledSequences: [Int] = []
        var reportedSequences: [Int] = []
        var events: [AgentEvent] = []
        let client = makeClient(
            snapshot: opening,
            coveredSequence: { _ in 20 },
            reportCoveredSequence: { _, seq in reportedSequences.append(seq) },
            reconcile: { _, event in
                if let seq = event.seq { reconciledSequences.append(seq) }
                return HarnessDurableReconciliation()
            }
        )
        client.onEvent = { events.append($0) }

        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        await waitFor { client.journal?.hasOpenedSnapshot == true }

        XCTAssertEqual(Set(reconciledSequences), [10, 11, 12, 13, 21], "过滤展示不能跳过状态对账")
        XCTAssertEqual(messageContents(in: events), ["缺口消息"])
        XCTAssertTrue(turnStartedIDs(in: events).isEmpty)
        XCTAssertTrue(turnCompletedIDs(in: events).isEmpty, "旧 turn/end 不得重演完成副作用")
        XCTAssertEqual(sessionStatuses(in: events), ["completed"], "明确结束的旧轮次只恢复当前状态")
        XCTAssertTrue(reportedSequences.isEmpty, "只送到 onEvent 不能冒充 Store 已应用")

        for event in events { client.acknowledgeAppliedEvent(event) }
        XCTAssertEqual(reportedSequences, [21], "只有 Store 确认应用后才能推进覆盖位置")
    }

    func testReplayDisabledWithoutKnownCoverageReplaysOpeningRecords() async throws {
        let opening = snapshot(
            cursor: 30,
            events: [
                messageEvent(type: HarnessWireEventType.userMessage, seq: 30, text: "快照末尾"),
                messageEvent(type: HarnessWireEventType.assistantMessage, seq: 29, text: "快照历史"),
            ]
        )
        var reconciledSequences: [Int] = []
        var reportedSequences: [Int] = []
        var events: [AgentEvent] = []
        let client = makeClient(
            snapshot: opening,
            coveredSequence: { _ in nil },
            reportCoveredSequence: { _, seq in reportedSequences.append(seq) },
            reconcile: { _, event in
                if let seq = event.seq { reconciledSequences.append(seq) }
                return HarnessDurableReconciliation()
            }
        )
        client.onEvent = { events.append($0) }

        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        await waitFor { client.journal?.hasOpenedSnapshot == true }

        XCTAssertEqual(Set(reconciledSequences), [29, 30])
        XCTAssertEqual(
            messageContents(in: events),
            ["快照历史", "快照末尾"],
            "没有已应用序列证据时必须 fail-open，不能用 snapshot.cursor 猜测 UI 已读"
        )
        XCTAssertTrue(reportedSequences.isEmpty)

        for event in events { client.acknowledgeAppliedEvent(event) }
        XCTAssertEqual(reportedSequences, [29, 30])
    }

    func testLatestHistoryPageSequenceLetsFollowPublishOnlyPageToSnapshotGap() async throws {
        let rpc = FakeHarnessRPCTransport()
        let stream = FakeHarnessStreamTransport()
        let pageRecord = messageRecordValue(
            type: HarnessWireEventType.assistantMessage,
            seq: 20,
            text: "历史页末尾"
        )
        rpc.handler = { request in
            guard request.method == HarnessWireMethod.sessionPage else {
                return .failure(.rejected(status: 400, message: "unexpected method"))
            }
            return .success(.object([
                "hasMore": .bool(false),
                "records": .array([pageRecord]),
            ]))
        }
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: rpc,
            stream: stream
        )
        let page = try await loadLatestPage(api: api, stream: stream, snapshotCursor: 20)
        XCTAssertEqual(page.snapshotSeq, 20, "页面覆盖位置必须来自实际 page records，而不是 follow cursor")

        let client = try XCTUnwrap(
            api.makeEventClient(sessionID: sessionID) as? HarnessSessionWebSocketClient
        )
        var events: [AgentEvent] = []
        client.onEvent = { events.append($0) }
        let frameIndex = stream.sentFrames.count
        client.connect(
            sessionID: sessionID,
            replayBufferedEvents: false,
            afterSequence: page.snapshotSeq
        )
        let followID = try await waitForOpenStream(stream: stream, after: frameIndex)
        stream.push(carrierValue(
            streamID: followID,
            value: snapshotValue(cursor: 22, records: [
                messageRecordValue(type: HarnessWireEventType.assistantMessage, seq: 22, text: "缺口二"),
                messageRecordValue(type: HarnessWireEventType.userMessage, seq: 19, text: "旧消息"),
                messageRecordValue(type: HarnessWireEventType.userMessage, seq: 21, text: "缺口一"),
            ])
        ))
        await waitFor { client.journal?.snapshotCursor == 22 }

        XCTAssertEqual(messageContents(in: events), ["缺口一", "缺口二"])
        for event in events { client.acknowledgeAppliedEvent(event) }
        client.disconnect()
        await api.shutdownForHostSwitch()
    }

    func testUnappliedHistoryPageDoesNotAdvanceAPICoverage() async throws {
        let rpc = FakeHarnessRPCTransport()
        let stream = FakeHarnessStreamTransport()
        let pageRecord = messageRecordValue(
            type: HarnessWireEventType.assistantMessage,
            seq: 20,
            text: "尚未应用的历史页"
        )
        rpc.handler = { request in
            guard request.method == HarnessWireMethod.sessionPage else {
                return .failure(.rejected(status: 400, message: "unexpected method"))
            }
            return .success(.object([
                "hasMore": .bool(false),
                "records": .array([pageRecord]),
            ]))
        }
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: rpc,
            stream: stream
        )
        let page = try await loadLatestPage(api: api, stream: stream, snapshotCursor: 20)
        XCTAssertEqual(page.snapshotSeq, 20)

        let client = try XCTUnwrap(
            api.makeEventClient(sessionID: sessionID) as? HarnessSessionWebSocketClient
        )
        var events: [AgentEvent] = []
        client.onEvent = { events.append($0) }
        let frameIndex = stream.sentFrames.count
        // 模拟历史页尚未写入 Store：不传 afterSequence。API 也不能因“读取成功”猜测已应用。
        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        let followID = try await waitForOpenStream(stream: stream, after: frameIndex)
        stream.push(carrierValue(
            streamID: followID,
            value: snapshotValue(cursor: 20, records: [pageRecord])
        ))
        await waitFor { client.journal?.snapshotCursor == 20 }

        XCTAssertEqual(messageContents(in: events), ["尚未应用的历史页"])
        client.disconnect()
        await api.shutdownForHostSwitch()
    }

    func testReplayDisabledRestoresActiveTurnWithoutReplayingCoveredContent() async throws {
        let opening = snapshot(
            cursor: 20,
            events: [
                messageEvent(type: HarnessWireEventType.userMessage, seq: 10, text: "旧正文"),
                turnEvent(type: HarnessWireEventType.turnStart, seq: 19, turn: 7),
            ]
        )
        var events: [AgentEvent] = []
        let client = makeClient(
            snapshot: opening,
            coveredSequence: { _ in 20 },
            reportCoveredSequence: { _, _ in },
            reconcile: { _, _ in HarnessDurableReconciliation() }
        )
        client.onEvent = { events.append($0) }

        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        await waitFor { client.journal?.hasOpenedSnapshot == true }

        XCTAssertEqual(client.journal?.activeTurnNumber, 7)
        XCTAssertEqual(client.currentKnownTurnID(), "h-turn-7")
        XCTAssertTrue(messageContents(in: events).isEmpty)
        XCTAssertEqual(turnStartedIDs(in: events), ["h-turn-7"], "活动轮次只恢复一次状态事件")
    }

    func testReplayDisabledRestoresActiveAttemptPrefix() async throws {
        let activeAttempt = HarnessActiveAttempt(
            attemptId: "attempt-replay",
            startedAfterSeq: 20,
            turn: 8,
            step: 1,
            nextIndex: 1,
            stream: [.text(time0: 1, index: 0, dt: [], texts: ["进行中的前缀"])]
        )
        let opening = snapshot(
            cursor: 20,
            events: [turnEvent(type: HarnessWireEventType.turnStart, seq: 19, turn: 8)],
            assistantStream: HarnessAssistantStreamBaseline(
                revision: 1,
                activeAttempt: activeAttempt
            )
        )
        var events: [AgentEvent] = []
        let client = makeClient(
            snapshot: opening,
            coveredSequence: { _ in 20 },
            reportCoveredSequence: { _, _ in },
            reconcile: { _, _ in HarnessDurableReconciliation() }
        )
        client.onEvent = { events.append($0) }

        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        await waitFor { client.journal?.activeAttempt?.attemptID == "attempt-replay" }

        XCTAssertEqual(client.currentKnownTurnID(), "h-turn-8")
        XCTAssertEqual(assistantDeltas(in: events), ["进行中的前缀"])
        XCTAssertEqual(turnStartedIDs(in: events), ["h-turn-8"])
    }

    func testAcknowledgedGapAndLiveEventsDoNotReplayOnReconnectOrCachedClientReopen() async throws {
        let rpc = FakeHarnessRPCTransport()
        let stream = FakeHarnessStreamTransport()
        let pageRecord = messageRecordValue(
            type: HarnessWireEventType.assistantMessage,
            seq: 20,
            text: "历史页末尾"
        )
        rpc.handler = { request in
            guard request.method == HarnessWireMethod.sessionPage else {
                return .failure(.rejected(status: 400, message: "unexpected method"))
            }
            return .success(.object([
                "hasMore": .bool(false),
                "records": .array([pageRecord]),
            ]))
        }
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: rpc,
            stream: stream
        )
        let page = try await loadLatestPage(api: api, stream: stream, snapshotCursor: 20)
        let client = try XCTUnwrap(
            api.makeEventClient(sessionID: sessionID) as? HarnessSessionWebSocketClient
        )
        var events: [AgentEvent] = []
        client.onEvent = { events.append($0) }

        let firstFrameIndex = stream.sentFrames.count
        client.connect(
            sessionID: sessionID,
            replayBufferedEvents: false,
            afterSequence: page.snapshotSeq
        )
        let firstFollow = try await waitForOpenStream(stream: stream, after: firstFrameIndex)
        let gapRecord = messageRecordValue(
            type: HarnessWireEventType.userMessage,
            seq: 21,
            text: "只发布一次的缺口"
        )
        stream.push(carrierValue(
            streamID: firstFollow,
            value: snapshotValue(cursor: 21, records: [gapRecord])
        ))
        await waitFor { messageContents(in: events).count == 1 }
        client.acknowledgeAppliedEvent(events[0])

        let liveRecord = messageRecordValue(
            type: HarnessWireEventType.assistantMessage,
            seq: 22,
            text: "只发布一次的直播"
        )
        stream.push(carrierValue(
            streamID: firstFollow,
            value: durableValue(record: liveRecord)
        ))
        await waitFor { messageContents(in: events).count == 2 }
        client.acknowledgeAppliedEvent(events[1])

        let reconnectFrameIndex = stream.sentFrames.count
        stream.push(HarnessCarrierFrame(
            type: HarnessWireCarrier.end,
            streamId: firstFollow,
            value: nil,
            error: nil
        ))
        let reconnectedFollow = try await waitForOpenStream(
            stream: stream,
            after: reconnectFrameIndex
        )
        stream.push(carrierValue(
            streamID: reconnectedFollow,
            value: snapshotValue(cursor: 22, records: [gapRecord, liveRecord])
        ))
        await waitFor { client.journal?.snapshotCursor == 22 }
        XCTAssertEqual(messageContents(in: events).count, 2, "自动重连不得重演已确认事件")

        client.disconnect()
        let reopenedFrameIndex = stream.sentFrames.count
        let reopened = try XCTUnwrap(
            api.makeEventClient(sessionID: sessionID) as? HarnessSessionWebSocketClient
        )
        reopened.onEvent = { events.append($0) }
        reopened.connect(
            sessionID: sessionID,
            replayBufferedEvents: false,
            afterSequence: page.snapshotSeq
        )
        let reopenedFollow = try await waitForOpenStream(
            stream: stream,
            after: reopenedFrameIndex
        )
        stream.push(carrierValue(
            streamID: reopenedFollow,
            value: snapshotValue(cursor: 22, records: [gapRecord, liveRecord])
        ))
        await waitFor { reopened.journal?.snapshotCursor == 22 }

        XCTAssertEqual(messageContents(in: events).count, 2, "同 API 缓存重开不得重演旧副作用")
        reopened.disconnect()
        await api.shutdownForHostSwitch()
    }

    func testOldClientAcknowledgementCannotConfirmNewClientEventWithSameSequence() async throws {
        let opening = snapshot(
            cursor: 21,
            events: [messageEvent(
                type: HarnessWireEventType.userMessage,
                seq: 21,
                text: "相同序列的新事件"
            )]
        )
        var coveredSequence: Int? = 20
        var reports: [Int] = []
        let report: @MainActor (SessionID, Int) -> Void = { _, seq in
            reports.append(seq)
            coveredSequence = max(coveredSequence ?? seq, seq)
        }
        let first = makeClient(
            snapshot: opening,
            coveredSequence: { _ in coveredSequence },
            reportCoveredSequence: report,
            reconcile: { _, _ in HarnessDurableReconciliation() }
        )
        var firstEvents: [AgentEvent] = []
        first.onEvent = { firstEvents.append($0) }
        first.connect(sessionID: sessionID, replayBufferedEvents: false)
        await waitFor { firstEvents.count == 1 }
        XCTAssertTrue(reports.isEmpty, "未确认的旧客户端事件不得推进前沿")

        let second = makeClient(
            snapshot: opening,
            coveredSequence: { _ in coveredSequence },
            reportCoveredSequence: report,
            reconcile: { _, _ in HarnessDurableReconciliation() }
        )
        var secondEvents: [AgentEvent] = []
        second.onEvent = { secondEvents.append($0) }
        second.connect(sessionID: sessionID, replayBufferedEvents: false)
        await waitFor { secondEvents.count == 1 }

        // Store 的旧 mailbox 可能在新客户端建立后才完成；全局 epoch 必须拒绝这次迟到确认。
        second.acknowledgeAppliedEvent(firstEvents[0])
        XCTAssertTrue(reports.isEmpty)
        second.acknowledgeAppliedEvent(secondEvents[0])
        XCTAssertEqual(reports, [21])
        first.disconnect()
        second.disconnect()
    }

    func testPendingAssistantDurableBlocksCoverageUntilSettlementPublishesIt() async throws {
        var reports: [Int] = []
        var events: [AgentEvent] = []
        let client = makeClient(
            snapshot: snapshot(cursor: 20, events: []),
            coveredSequence: { _ in 20 },
            reportCoveredSequence: { _, seq in reports.append(seq) },
            reconcile: { _, _ in HarnessDurableReconciliation() }
        )
        client.onEvent = { events.append($0) }
        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        await waitFor { client.journal?.hasOpenedSnapshot == true }

        XCTAssertNil(client.apply(assistantStream: HarnessAssistantStreamFrame(
            type: HarnessWireAssistantFrame.start,
            revision: 1,
            index: nil,
            chunk: nil,
            outcome: nil,
            attemptId: "attempt-barrier",
            turn: 9,
            step: 1,
            startedAfterSeq: 20
        )))
        XCTAssertNil(client.apply(assistantStream: HarnessAssistantStreamFrame(
            type: HarnessWireAssistantFrame.chunk,
            revision: 2,
            index: 0,
            chunk: HarnessAssistantChunk(
                type: HarnessWireChunkType.textDelta,
                index: 0,
                text: "等待结算",
                blockType: nil,
                argumentsDelta: nil
            ),
            outcome: nil,
            attemptId: "attempt-barrier",
            turn: nil,
            step: nil,
            startedAfterSeq: nil
        )))
        XCTAssertTrue(client.apply(durableEvent: messageEvent(
            type: HarnessWireEventType.assistantMessage,
            seq: 21,
            text: "等待结算"
        )))
        XCTAssertTrue(client.apply(durableEvent: messageEvent(
            type: HarnessWireEventType.userMessage,
            seq: 22,
            text: "更晚的事件"
        )))
        let later = try XCTUnwrap(events.first { replayBoundary(of: $0) == 22 })
        client.acknowledgeAppliedEvent(later)
        XCTAssertTrue(reports.isEmpty, "不能越过等待 end 的 assistant durable 推进覆盖位置")

        XCTAssertNil(client.apply(assistantStream: HarnessAssistantStreamFrame(
            type: HarnessWireAssistantFrame.end,
            revision: 3,
            index: 1,
            chunk: nil,
            outcome: HarnessAssistantStreamOutcome(
                kind: "committed",
                eventType: HarnessWireSettlement.assistantMessage,
                seq: 21
            ),
            attemptId: "attempt-barrier",
            turn: nil,
            step: nil,
            startedAfterSeq: nil
        )))
        client.settleActiveAttempt()
        let settled = try XCTUnwrap(events.first { replayBoundary(of: $0) == 21 })
        client.acknowledgeAppliedEvent(settled)

        XCTAssertEqual(reports, [22], "较早 pending 发布并确认后才可一次推进到已确认前沿")
    }

    func testOpeningAssistantDurableWaitsForActiveAttemptSettlement() async throws {
        let attempt = HarnessActiveAttempt(
            attemptId: "attempt-opening-pending",
            startedAfterSeq: 20,
            turn: 10,
            step: 1,
            nextIndex: 1,
            stream: [.text(time0: 1, index: 0, dt: [], texts: ["同一条回复"])]
        )
        let opening = snapshot(
            cursor: 21,
            events: [messageEvent(
                type: HarnessWireEventType.assistantMessage,
                seq: 21,
                text: "同一条回复"
            )],
            assistantStream: HarnessAssistantStreamBaseline(revision: 1, activeAttempt: attempt)
        )
        var reports: [Int] = []
        var events: [AgentEvent] = []
        let client = makeClient(
            snapshot: opening,
            coveredSequence: { _ in 20 },
            reportCoveredSequence: { _, seq in reports.append(seq) },
            reconcile: { _, _ in HarnessDurableReconciliation() }
        )
        client.onEvent = { events.append($0) }
        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        await waitFor { client.journal?.activeAttempt?.attemptID == "attempt-opening-pending" }

        let prefixID = try XCTUnwrap(events.compactMap { event -> MessageID? in
            guard case .assistantDelta(_, let metadata) = event else { return nil }
            return metadata.messageID
        }.first)
        XCTAssertEqual(prefixID, "h-attempt-attempt-opening-pending-assistant")
        XCTAssertFalse(events.contains { replayBoundary(of: $0) == 21 })
        XCTAssertTrue(reports.isEmpty)

        XCTAssertNil(client.apply(assistantStream: HarnessAssistantStreamFrame(
            type: HarnessWireAssistantFrame.end,
            revision: 2,
            index: 1,
            chunk: nil,
            outcome: HarnessAssistantStreamOutcome(
                kind: "committed",
                eventType: HarnessWireSettlement.assistantMessage,
                seq: 21
            ),
            attemptId: "attempt-opening-pending",
            turn: nil,
            step: nil,
            startedAfterSeq: nil
        )))
        client.settleActiveAttempt()

        let applied = try XCTUnwrap(events.first { replayBoundary(of: $0) == 21 })
        guard case .messageCompleted(let message, _) = applied else {
            return XCTFail("结算后必须发布等待中的 durable assistant")
        }
        XCTAssertEqual(message.id, prefixID, "durable 必须复用已经展示的 attempt 身份")
        client.acknowledgeAppliedEvent(applied)
        XCTAssertEqual(reports, [21])
    }

    /// #917：经客户端应用的直播片段同样原地追加，长回复不随已收片段数线性复制。
    func testLiveChunksThroughClientAppendWithoutCopyingEarlierChunks() async throws {
        let client = makeClient(
            snapshot: snapshot(cursor: 20, events: [turnEvent(type: HarnessWireEventType.turnStart, seq: 19, turn: 8)]),
            coveredSequence: { _ in 20 },
            reportCoveredSequence: { _, _ in },
            reconcile: { _, _ in HarnessDurableReconciliation() }
        )
        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        await waitFor { client.journal?.hasOpenedSnapshot == true }
        XCTAssertNil(client.apply(assistantStream: HarnessAssistantStreamFrame(
            type: HarnessWireAssistantFrame.start, revision: 1, index: nil, chunk: nil, outcome: nil,
            attemptId: "attempt-client-append", turn: 8, step: 1, startedAfterSeq: 20
        )))
        func chunk(_ index: Int) -> HarnessAssistantStreamFrame {
            HarnessAssistantStreamFrame(
                type: HarnessWireAssistantFrame.chunk, revision: index + 2, index: index,
                chunk: HarnessAssistantChunk(
                    type: HarnessWireChunkType.textDelta, index: 0, text: "片段\(index)",
                    blockType: nil, argumentsDelta: nil
                ),
                outcome: nil, attemptId: "attempt-client-append", turn: nil, step: nil, startedAfterSeq: nil
            )
        }
        func storage() -> (address: UInt?, count: Int, capacity: Int) {
            client.journal?.activeAttemptChunkStorage() ?? (nil, 0, 0)
        }
        var next = 0
        repeat {
            XCTAssertNil(client.apply(assistantStream: chunk(next)))
            next += 1
        } while next < 64 || storage().count == storage().capacity

        let before = storage()
        XCTAssertNil(client.apply(assistantStream: chunk(next)))
        let after = storage()
        XCTAssertEqual(after.count, before.count + 1)
        XCTAssertEqual(after.address, before.address, "容量够用时追加片段不应重新分配并复制前缀")
    }

    // Synthetic examples derived from the upstream protocol. No account is used.
    private func todos(_ seq: Int, titles: [String]) -> HarnessDurableEvent {
        .init(type: "todo/write", seq: seq, time: nil, data: .object([
            "todos": .array(titles.map { .object(["status": .string("in_progress"), "content": .string($0)]) })
        ]))
    }

    func testOnlyFreshConfirmedMemberDeliveryRequestsDirectoryWithoutAnotherAck() async throws {
        func call(_ seq: Int, name: String = "send_message") -> HarnessDurableEvent {
            .init(type: "tool/call", seq: seq, time: nil, data: .object([
                "turn": .number(3), "step": .number(1), "name": .string(name), "callId": .string("call")
            ]))
        }
        func result(_ seq: Int, id: String = "call", failed: Bool = false, turn: Int = 3) -> HarnessDurableEvent {
            .init(type: "tool/result", seq: seq, time: nil, data: .object([
                "turn": .number(Double(turn)), "step": .number(1), "message": .object([
                    "role": .string("tool"), "toolCallId": .string(id), "isError": .bool(failed),
                    "source": .object(["kind": .string("tool"), "callId": .string("call")])
                ])
            ]))
        }
        var acknowledged: [Int] = []
        let opening = snapshot(cursor: 4, events: [call(1), result(2), call(3), result(4)])
        let client = makeClient(snapshot: opening, coveredSequence: { _ in nil },
            reportCoveredSequence: { _, seq in acknowledged.append(seq) }, reconcile: { _, _ in .init() })
        var events: [AgentEvent] = []
        client.onEvent = { events.append($0) }
        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        defer { client.disconnect() }
        await waitFor { client.journal?.hasOpenedSnapshot == true }
        func hints() -> [SessionContextSnapshot] {
            events.compactMap {
                guard case .processItemCompleted(_, let context?, _) = $0, context.refreshHarnessDirectory else {
                    return nil
                }
                return context
            }
        }
        XCTAssertTrue(hints().isEmpty)
        for event in events { client.acknowledgeAppliedEvent(event) }
        for event in [call(5, name: "other"), result(6), call(7), result(8, failed: true),
                      call(9), result(10, id: "mismatch"), call(11), result(12, turn: 4),
                      call(13), result(15), call(16), turnEvent(type: "step/end", seq: 17, turn: 3),
                      result(18), call(19)] {
            XCTAssertTrue(client.apply(durableEvent: event))
        }
        XCTAssertTrue(hints().isEmpty)
        for event in events { client.acknowledgeAppliedEvent(event) }
        events.removeAll()
        XCTAssertTrue(client.apply(durableEvent: result(20)))
        XCTAssertFalse(client.apply(durableEvent: result(20)))
        XCTAssertEqual(events.count, 1)
        let hint = try XCTUnwrap(hints().first)
        XCTAssertEqual(hint.sessionID, sessionID)
        XCTAssertFalse(try JSONDecoder().decode(SessionContextSnapshot.self, from: JSONEncoder().encode(hint))
            .refreshHarnessDirectory)
        XCTAssertFalse(acknowledged.contains(20))
        client.acknowledgeAppliedEvent(try XCTUnwrap(events.first))
        XCTAssertEqual(acknowledged.filter { $0 == 20 }, [20])
    }

    func testHarnessProgressUsesTheOriginalTurnAndAcknowledgesAfterApplication() async throws {
        let start = turnEvent(type: "turn/start", seq: 6, turn: 3)
        let user = messageEvent(type: "user/message", seq: 7, text: "Scope")
        let plan = todos(8, titles: ["A", "B"])
        let opening = snapshot(cursor: 8, events: [plan, user, start])
        var events: [AgentEvent] = []
        var acknowledged: [Int] = []
        let client = makeClient(
            snapshot: opening, coveredSequence: { _ in 7 },
            reportCoveredSequence: { _, value in acknowledged.append(value) },
            reconcile: { _, _ in .init() }
        )
        client.onEvent = { events.append($0) }
        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        defer { client.disconnect() }
        await waitFor { client.journal?.hasOpenedSnapshot == true }
        let event = try XCTUnwrap(events.first { if case .sessionContext = $0 { return true }; return false })
        guard case .sessionContext(let context, let metadata) = event else { return XCTFail("missing context") }
        XCTAssertEqual(metadata.turnID, "h-turn-3")
        XCTAssertTrue(acknowledged.isEmpty)
        client.acknowledgeAppliedEvent(event)
        XCTAssertEqual(acknowledged, [8])
        XCTAssertFalse(client.apply(durableEvent: plan))
        let store = SessionContextStore()
        store.activate(profileID: "host")
        let key = ScopedSessionID(profileID: "host", sessionID: sessionID)
        store.upsert(context, fallbackSessionID: nil)
        let slot = try XCTUnwrap(store.turnProgress.slot(for: key, turn: "h-turn-3"))
        XCTAssertEqual(slot.content.plan?.steps.map(\.status), ["inProgress", "inProgress"])
        let history = HarnessHistoryProjection.messages(from: [start, user, plan], sessionID: sessionID)
        XCTAssertEqual(history.map(\.turnID), ["h-turn-3"])
        XCTAssertTrue(client.apply(durableEvent: turnEvent(type: "turn/end", seq: 9, turn: 3)))
        XCTAssertTrue(client.apply(durableEvent: turnEvent(type: "turn/start", seq: 10, turn: 4)))
        XCTAssertTrue(client.apply(durableEvent: todos(11, titles: ["C"])))
        for case .sessionContext(let delta, _) in events { store.upsert(delta, fallbackSessionID: nil) }
        XCTAssertEqual(slot.content.plan?.steps.count, 2)
        XCTAssertEqual(store.turnProgress.slot(for: key, turn: "h-turn-4")?.content.plan?.steps.first?.title, "C")
        XCTAssertTrue(client.apply(durableEvent: todos(12, titles: [])))
        for case .sessionContext(let delta, _) in events.reversed() { store.upsert(delta, fallbackSessionID: nil) }
        XCTAssertNil(store.turnProgress.slot(for: key, turn: "h-turn-4")?.content.plan)
        XCTAssertTrue(HarnessPresentationProjector.project(durableEvent: plan, sessionID: sessionID).isEmpty)
    }

    func testProjectionOnlyOpeningRestoresWithoutClaimingJournalAck() async throws {
        let start = turnEvent(type: "turn/start", seq: 1, turn: 5)
        let base = snapshot(cursor: 8, events: [start])
        let opening = HarnessSnapshot(type: base.type, header: base.header, cursor: 8,
            records: base.records, hasMore: true, projections: .object([
                "asOfSeq": .number(8), "values": .object(["todos": todos(5, titles: ["sample"]).data!["todos"]!])
            ]), assistantStream: base.assistantStream)
        var events: [AgentEvent] = []
        var acknowledged: [Int] = []
        let client = makeClient(
            snapshot: opening, coveredSequence: { _ in nil },
            reportCoveredSequence: { _, seq in acknowledged.append(seq) }, reconcile: { _, _ in .init() }
        )
        client.onEvent = { events.append($0) }
        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        defer { client.disconnect() }
        await waitFor { client.journal?.hasOpenedSnapshot == true }
        for event in events { client.acknowledgeAppliedEvent(event) }
        XCTAssertEqual(acknowledged, [1])
        let facts = events.compactMap { event -> HarnessProgressFact? in
            if case .sessionContext(let context, _) = event { return context.harnessFacts.first }
            return nil
        }
        XCTAssertEqual(facts.first?.seq, 8)
        XCTAssertEqual(facts.first?.turn, "h-turn-5")
    }

    func testOpeningWithStartOutsideWindowUsesAttemptOnlyForCurrentFacts() async throws {
        let attempt = HarnessActiveAttempt(attemptId: "active", startedAfterSeq: 8, turn: 3,
                                          step: 1, nextIndex: 0, stream: [])
        let base = snapshot(cursor: 9, events: [todos(6, titles: ["no anchor"])],
                            assistantStream: .init(revision: 1, activeAttempt: attempt))
        let opening = HarnessSnapshot(type: base.type, header: base.header, cursor: 9, records: base.records,
            hasMore: true, projections: .object([
                "asOfSeq": .number(9), "values": .object(["todos": todos(9, titles: ["latest"]).data!["todos"]!])
            ]), assistantStream: base.assistantStream)
        var rows: [HarnessProgressFact] = []
        let client = makeClient(snapshot: opening, coveredSequence: { _ in nil },
            reportCoveredSequence: { _, _ in }, reconcile: { _, _ in .init() })
        client.onEvent = { if case .sessionContext(let context, _) = $0 { rows += context.harnessFacts } }
        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        defer { client.disconnect() }
        await waitFor { client.journal?.hasOpenedSnapshot == true }
        XCTAssertTrue(client.apply(durableEvent: todos(10, titles: ["next"])))
        XCTAssertEqual(rows.map(\.seq), [9, 10])
        XCTAssertEqual(rows.map(\.turn), ["h-turn-3", "h-turn-3"])
    }

    func testOlderDirectoryCannotGrantConflictingIdentity() throws {
        func row(_ id: String, _ parent: String, _ cwd: String) -> HarnessJSONValue {
            .object(["sessionId": .string(id), "parentSessionId": .string(parent), "cwd": .string(cwd)])
        }
        let items: [HarnessJSONValue] = [
            row("worker", "root", "/workspace"), row("worker", "different", "/workspace"),
            row("elsewhere", "root", "/a"), row("elsewhere", "root", "/b"),
            row("valid", "root", "/a"), row("valid", "root", "/a")
        ]
        let page = try HarnessSessionDirectoryDecoding.sessionsPage(from: .object(["items": .array(items)]),
                                                                     runtimeProvider: "deepseek", workspace: nil)
        XCTAssertEqual(page.sessions.map(\.id), ["valid"])
    }

    func testTeamProjectionDoesNotBorrowTheOpeningTurnOrTrustPartialData() throws {
        let base = snapshot(cursor: 12, events: [])
        let row: HarnessJSONValue = .object([
            "revision": .number(1), "id": .string("A"), "subject": .string("Review"),
            "status": .string("pending"), "blockedBy": .array([])
        ])
        for broken in [false, true] {
            let values: HarnessJSONValue = .object([
                "todos": todos(12, titles: ["Checklist"]).data!["todos"]!,
                "agentTeam": .object(["tasks": .array(broken ? [row, .null] : [row])])
            ])
            let opening = HarnessSnapshot(type: base.type, header: base.header, cursor: 12,
                records: [], hasMore: true, projections: .object(["asOfSeq": .number(12), "values": values]),
                assistantStream: base.assistantStream)
            let facts = HarnessProgressFact.baseline(opening, turn: "h-turn-2")
            XCTAssertEqual(facts.first?.turn, "h-turn-2")
            guard let team = facts.last, case .teamSnapshot(_, let failed) = team.payload else {
                return XCTFail("missing team observation")
            }
            XCTAssertNil(team.turn)
            XCTAssertEqual(failed, broken)
        }
    }

    func testColdTeamOwnerUsesOnlyMatchingCatalogFromWiderFollow() throws {
        let child: HarnessJSONValue = .object([
            "id": .string("worker"), "createdAt": .number(10), "mode": .string("one-shot")
        ])
        let row: HarnessJSONValue = .object([
            "revision": .number(2), "id": .string("A"), "subject": .string("Tests"),
            "ownerId": .string("worker"), "status": .string("in_progress"), "blockedBy": .array([])
        ])
        let base = snapshot(cursor: 101, events: [])
        let projection: HarnessJSONValue = .object(["asOfSeq": .number(101), "values": .object([
            "subagentCatalog": .array([child]), "agentTeam": .object(["tasks": .array([row])])
        ])])
        let opening = HarnessSnapshot(type: base.type, header: base.header, cursor: 101, records: [],
                                      hasMore: true, projections: projection, assistantStream: base.assistantStream)
        func event(_ seq: Int, created: Double) -> HarnessDurableEvent {
            HarnessDurableEvent(type: "subagent/catalog", seq: seq, time: nil, data: .object([
                "version": .number(1), "childId": .string("worker"), "childCreatedAt": .number(created),
                "mode": .string("one-shot")
            ]))
        }
        func origin(_ records: [HarnessDurableEvent]) throws -> Int? {
            let facts = HarnessProgressFact.baseline(opening, turn: nil, ordered: records)
            guard case .catalogSnapshot(let children) = facts.first?.payload else {
                XCTFail("missing catalog")
                return nil
            }
            return try XCTUnwrap(children.first).journalSequence
        }
        let matching = event(43, created: 10)
        XCTAssertEqual(try origin([matching]), 43)
        XCTAssertNil(try origin([]))
        XCTAssertNil(try origin([event(102, created: 10)]))
        XCTAssertNil(try origin([matching, event(80, created: 20)]))
    }

    func testTeamLocationFollowsLastDeletionAcrossPagesAndWideOpening() async throws {
        func row(_ type: String, _ seq: Int, _ data: HarnessJSONValue) -> HarnessJSONValue {
            .object(["type": .string("event"), "event": .object([
                "type": .string(type), "seq": .number(Double(seq)), "data": data
            ])])
        }
        func task(_ id: String, _ status: String) -> HarnessJSONValue {
            .object(["id": .string(id), "revision": .number(3), "subject": .string(id),
                     "status": .string(status), "blockedBy": .array([])])
        }
        func change(_ seq: Int, _ task: HarnessJSONValue, root: String? = nil) -> HarnessJSONValue {
            row("team/task", seq, .object(["version": .number(2), "teamId": .string(root ?? sessionID), "task": task]))
        }
        let survivor = task("Tests", "completed")
        let completion = [
            row("turn/start", 0, .object(["turn": .number(7)])), change(1, survivor),
            row("turn/end", 2, .object(["turn": .number(7)]))
        ]
        let ordinary = [row("turn/start", 9, .object(["turn": .number(9)])),
                        row("turn/end", 10, .object(["turn": .number(9)]))]
        let deletion = task("Review", "deleted")
        enum Window { case wide, narrow, gap, conflict, foreign, outside }
        for window in [Window.wide, .narrow, .gap, .conflict, .foreign, .outside] {
            let rpc = FakeHarnessRPCTransport()
            let stream = FakeHarnessStreamTransport()
            let api = HarnessSessionAPIClient(endpoint: "http://localhost", token: "fixture", rpc: rpc, stream: stream)
            let earlier = [
                row("turn/start", 3, .object(["turn": .number(8)])),
                messageRecordValue(type: "assistant/message", seq: 4, text: "Cleanup"),
                change(5, task("Summary", "deleted"))
            ]
            var recent = [
                change(6, deletion, root: window == .foreign ? "other" : nil),
                row("step/end", 7, .object(["turn": .number(window == .conflict ? 7 : 8)])),
                row("turn/end", 8, .object(["turn": .number(8)]))
            ]
            if window == .gap { recent.remove(at: 1) }
            if window == .outside {
                recent[0] = row("turn/end", 6, .object(["turn": .number(8)]))
                recent[1] = change(7, deletion)
            }
            let pages = [ordinary, recent, earlier, completion]
            let opening = window == .wide ? pages.reversed().flatMap { $0 } : ordinary
            var frame = try XCTUnwrap(snapshotValue(cursor: 10, records: opening).objectValue)
            frame["hasMore"] = .bool(window != .wide)
            frame["projections"] = .object(["asOfSeq": .number(10), "values": .object([
                "agentTeam": .object(["tasks": .array([survivor])])
            ])])
            let store = SessionContextStore()
            store.activate(profileID: "host")
            let key = ScopedSessionID(profileID: "host", sessionID: sessionID)
            let conversation = ConversationStore()
            var history: [CodexHistoryMessage] = []
            var before: String?
            for (index, records) in pages.enumerated() {
                rpc.handler = { _ in .success(.object([
                    "hasMore": .bool(index < 3), "records": .array(records.reversed())
                ])) }
                let page: HistoryMessagesPage
                if index == 0 {
                    let first = Task {
                        try await api.messagesPage(sessionID: sessionID, before: nil, limit: 2, loadMode: .full)
                    }
                    let id = try await waitForOpenStream(stream: stream, after: 0)
                    stream.push(carrierValue(streamID: id, value: .object(frame)))
                    page = try await first.value
                } else {
                    let cursor = try XCTUnwrap(before)
                    if window == .narrow {
                        // The caller abandons a page before applying its context.
                        _ = try await api.messagesPage(sessionID: sessionID, before: cursor, limit: 3, loadMode: .full)
                    }
                    page = try await api.messagesPage(sessionID: sessionID, before: cursor, limit: 3, loadMode: .full)
                }
                before = page.previousCursor
                if let context = page.context { store.upsert(context, fallbackSessionID: nil) }
                XCTAssertEqual(store.context(for: sessionID)?.harnessTeam?.steps.map(\.title), ["Tests"])
                let proven = window == .wide || (window == .narrow && index >= 2)
                let placed = store.turnProgress.slot(for: key, turn: "h-turn-8")?.content.team
                XCTAssertEqual(placed?.steps.map(\.title), proven ? ["Tests"] : nil, "\(window) page \(index)")
                XCTAssertNil(store.turnProgress.slot(for: key, turn: "h-turn-7")?.content.team)
                XCTAssertNil(store.turnProgress.slot(for: key, turn: "h-turn-9")?.content.team)
                history.insert(contentsOf: page.messages, at: 0)
                let messages = conversation.projectedHistoryMessages(history, sessionID: sessionID)
                let rows = store.turnProgress.layout(for: key).insertingRows(
                    in: messages.map(ConversationTimelineItem.message), activeTurn: nil
                )
                let cards = rows.filter { if case .progress = $0 { return true }; return false }
                XCTAssertEqual(cards, proven && index >= 2 ? [.progress("h-turn-8")] : [])
            }
            await api.shutdownForHostSwitch()
        }
    }

    func testTeamMutationRequiresContinuousTurnEvenInTheFirstWindow() {
        let start = turnEvent(type: "turn/start", seq: 1, turn: 7)
        let end = turnEvent(type: "turn/end", seq: 5, turn: 8)
        let mutation = HarnessDurableEvent(type: "team/task", seq: 4, time: nil, data: .object([:]))
        let step = turnEvent(type: "step/start", seq: 2, turn: 7)
        let other = turnEvent(type: "step/end", seq: 3, turn: 8)
        for records in [[start, mutation, end], [start, step, other, mutation, end]] {
            var history = HarnessProgressScan()
            var live = HarnessProgressScan()
            let turns = HarnessProgressScan.progressTurns(in: records)
            for raw in records {
                let projected = history.accept(raw, progressTurns: turns)
                let streamed = live.accept(raw)
                if raw.type == "team/task" {
                    XCTAssertNil(projected.data?["turn"])
                    XCTAssertNil(streamed.data?["turn"])
                }
            }
        }
    }

    func testMidTurnChecklistUsesOnlyConsistentContinuousEvidence() {
        let todo = todos(11, titles: ["Check"])
        let step = turnEvent(type: "step/start", seq: 10, turn: 7)
        let end = turnEvent(type: "turn/end", seq: 12, turn: 7)
        XCTAssertEqual(HarnessProgressScan.progressTurns(in: [todo, end]), [11: 7])
        XCTAssertEqual(HarnessProgressScan.progressTurns(in: [step, todo]), [11: 7])
        XCTAssertEqual(HarnessProgressScan.progressTurns(in: [todo, turnEvent(type: "step/end", seq: 12, turn: 7)]), [11: 7])
        let invalid: [[HarnessDurableEvent]] = [
            [todo], [todo, turnEvent(type: "turn/start", seq: 12, turn: 8)],
            [todo, turnEvent(type: "turn/end", seq: 13, turn: 7)],
            [step, todo, turnEvent(type: "turn/end", seq: 12, turn: 8)],
            [step, todo, todo], [turnEvent(type: "turn/start", seq: 9, turn: 6), todo]
        ]
        for records in invalid {
            let turns = HarnessProgressScan.progressTurns(in: records)
            XCTAssertTrue(turns.isEmpty)
            var scan = HarnessProgressScan()
            let events = records.map { scan.accept($0, progressTurns: turns) }
            XCTAssertTrue(events.filter { $0.type == "todo/write" }.allSatisfy { $0.data?["turn"] == nil })
        }
    }

    func testMidTurnOpeningRestoresBothCoveredAndUncoveredChecklists() async throws {
        let first = todos(11, titles: ["Review"])
        let second = todos(14, titles: ["Report"])
        let opening = snapshot(cursor: 14, events: [
            second, turnEvent(type: "turn/start", seq: 13, turn: 8),
            turnEvent(type: "turn/end", seq: 12, turn: 7), first
        ])
        for covered in [nil, 11] as [Int?] {
            var facts: [HarnessProgressFact] = []
            let client = makeClient(snapshot: opening, coveredSequence: { _ in covered },
                reportCoveredSequence: { _, _ in }, reconcile: { _, _ in .init() })
            client.onEvent = { if case .sessionContext(let context, _) = $0 { facts += context.harnessFacts } }
            client.connect(sessionID: sessionID, replayBufferedEvents: false)
            defer { client.disconnect() }
            await waitFor { client.journal?.hasOpenedSnapshot == true }
            XCTAssertEqual(facts.map(\.seq), [11, 14])
            XCTAssertEqual(facts.map(\.turn), ["h-turn-7", "h-turn-8"])
        }
    }

    func testStepOnlyOpeningScopesLiveChecklistClearWithoutClaimingMembersOrCrossingGaps() async throws {
        let step = turnEvent(type: "step/start", seq: 10, turn: 7)
        let opening = snapshot(cursor: 11, events: [step, todos(11, titles: ["Review"])])
        var facts: [HarnessProgressFact] = []
        let client = makeClient(snapshot: opening, coveredSequence: { _ in nil },
            reportCoveredSequence: { _, _ in }, reconcile: { _, _ in .init() })
        client.onEvent = { if case .sessionContext(let context, _) = $0 { facts += context.harnessFacts } }
        client.connect(sessionID: sessionID, replayBufferedEvents: false)
        defer { client.disconnect() }
        await waitFor { client.journal?.hasOpenedSnapshot == true }
        XCTAssertTrue(client.apply(durableEvent: todos(12, titles: [])))
        XCTAssertEqual(facts.map(\.seq), [11, 12])
        XCTAssertEqual(facts.map(\.turn), ["h-turn-7", "h-turn-7"])
        guard case .checklist(let cleared) = facts.last?.payload else { return XCTFail("missing clear") }
        XCTAssertTrue(cleared.steps.isEmpty)
        var scan = HarnessProgressScan()
        _ = scan.accept(step)
        XCTAssertNil(scan.active)
        XCTAssertEqual(scan.latest, "h-turn-7")
        XCTAssertNil(scan.accept(todos(13, titles: ["unknown"])).data?["turn"])
        _ = scan.accept(turnEvent(type: "step/end", seq: 14, turn: 7))
        _ = scan.accept(turnEvent(type: "step/start", seq: 15, turn: 8))
        XCTAssertNil(scan.accept(todos(16, titles: ["conflict"])).data?["turn"])
    }

    func testMidTurnHistoryPageKeepsNewerWriteOrClearWhenOlderPageArrives() async throws {
        func row(_ type: String, _ seq: Int, _ data: HarnessJSONValue) -> HarnessJSONValue {
            .object(["type": .string("event"), "event": .object([
                "type": .string(type), "seq": .number(Double(seq)), "data": data
            ])])
        }
        for titles in [["Current"], []] {
            let rpc = FakeHarnessRPCTransport()
            let stream = FakeHarnessStreamTransport()
            let recent = [
                row("todo/write", 11, todos(11, titles: titles).data!),
                row("turn/end", 12, .object(["turn": .number(7)])),
                row("turn/start", 13, .object(["turn": .number(8)])),
                row("todo/write", 14, todos(14, titles: ["Next"]).data!)
            ]
            let older = [
                row("turn/start", 8, .object(["turn": .number(7)])),
                row("todo/write", 9, todos(9, titles: ["Obsolete"]).data!)
            ]
            rpc.handler = { _ in .success(.object(["hasMore": .bool(true), "records": .array(recent.reversed())])) }
            let api = HarnessSessionAPIClient(endpoint: "http://localhost", token: "fixture", rpc: rpc, stream: stream)
            let page = try await loadLatestPage(api: api, stream: stream, snapshotCursor: 14)
            let cursor = try XCTUnwrap(page.previousCursor)
            rpc.handler = { _ in .success(.object(["hasMore": .bool(false), "records": .array(older)])) }
            let previous = try await api.messagesPage(sessionID: sessionID, before: cursor, limit: nil, loadMode: .full)
            let store = SessionContextStore()
            store.activate(profileID: "host")
            let key = ScopedSessionID(profileID: "host", sessionID: sessionID)
            for part in [page, previous] {
                store.upsert(try XCTUnwrap(part.context), fallbackSessionID: nil)
                XCTAssertEqual(store.turnProgress.slot(for: key, turn: "h-turn-7")?.content.plan?.steps.first?.title, titles.first)
                XCTAssertEqual(store.turnProgress.slot(for: key, turn: "h-turn-8")?.content.plan?.steps.first?.title, "Next")
            }
            await api.shutdownForHostSwitch()
        }
    }

    func testHistoryPageCarriesDurableTaskFactsWithoutExposingSettlementText() async throws {
        let rpc = FakeHarnessRPCTransport()
        let stream = FakeHarnessStreamTransport()
        func row(_ type: String, _ seq: Int, _ data: HarnessJSONValue) -> HarnessJSONValue {
            .object(["type": .string("event"), "event": .object([
                "type": .string(type), "seq": .number(Double(seq)), "data": data
            ])])
        }
        let board: HarnessJSONValue = .object([
            "version": .number(2), "teamId": .string(sessionID),
            "task": .object(["revision": .number(1), "id": .string("task-a"), "subject": .string("scope"),
                             "status": .string("pending"), "blockedBy": .array([])])
        ])
        let settlement: HarnessJSONValue = .object([
            "source": .object(["kind": .string("subagent-settled"), "senderSessionId": .string("child"),
                               "stopReason": .string("aborted")]),
            "content": .array([.object(["type": .string("text"), "text": .string("child-only")])])
        ])
        let records = [
            row("turn/start", 3, .object(["turn": .number(2)])),
            messageRecordValue(type: "assistant/message", seq: 4, text: "anchor"),
            row("todo/write", 5, todos(5, titles: ["scope"]).data!),
            row("team/task", 6, board), row("user/message", 7, settlement)
        ]
        rpc.handler = { _ in .success(.object(["hasMore": .bool(false), "records": .array(records.reversed())])) }
        let api = HarnessSessionAPIClient(endpoint: "http://localhost", token: "fixture", rpc: rpc, stream: stream)
        let page = try await loadLatestPage(api: api, stream: stream, snapshotCursor: 8)
        XCTAssertEqual(page.messages.map(\.content), ["anchor"])
        XCTAssertEqual(page.messages.first?.turnID, "h-turn-2")
        XCTAssertEqual(page.snapshotSeq, 7)
        let progress = try XCTUnwrap(page.context)
        XCTAssertEqual(progress.harnessFacts.map(\.seq), [5, 6, 7])
        XCTAssertEqual(progress.harnessFacts.last?.payload, .settlement("child", "cancelled"))
    }

    private func makeClient(
        snapshot: HarnessSnapshot,
        coveredSequence: @escaping @MainActor (SessionID) -> Int?,
        reportCoveredSequence: @escaping @MainActor (SessionID, Int) -> Void,
        reconcile: @escaping @MainActor (
            SessionID,
            HarnessDurableEvent
        ) -> HarnessDurableReconciliation,
        settleAssistantIdentity: @escaping @MainActor (
            SessionID,
            Int,
            MessageID
        ) -> MessageID = { _, _, attemptMessageID in attemptMessageID }
    ) -> HarnessSessionWebSocketClient {
        HarnessSessionWebSocketClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            sessionID: sessionID,
            submission: HarnessSubmissionController(
                sendPrompt: { _, _, _ in },
                sendCancel: { _ in }
            ),
            fetchSnapshot: { _ in snapshot },
            reconcileDurableEvent: reconcile,
            settleAssistantIdentity: settleAssistantIdentity,
            coveredDurableSequence: coveredSequence,
            reportCoveredDurableSequence: reportCoveredSequence
        )
    }

    private func snapshot(
        cursor: Int,
        events: [HarnessDurableEvent],
        assistantStream: HarnessAssistantStreamBaseline = HarnessAssistantStreamBaseline(
            revision: 0,
            activeAttempt: nil
        )
    ) -> HarnessSnapshot {
        HarnessSnapshot(
            type: HarnessWireFrame.snapshot,
            header: HarnessSnapshotHeader(
                version: 3,
                id: sessionID,
                createdAt: nil,
                cwd: "/fixture",
                isSeeded: false,
                agentPreset: nil
            ),
            cursor: cursor,
            records: events.map { HarnessSnapshotRecord(type: "event", event: $0) },
            hasMore: false,
            projections: nil,
            assistantStream: assistantStream
        )
    }

    private func turnEvent(type: String, seq: Int, turn: Int) -> HarnessDurableEvent {
        HarnessDurableEvent(
            type: type,
            seq: seq,
            time: nil,
            data: .object(["turn": .number(Double(turn))])
        )
    }

    private func messageEvent(type: String, seq: Int, text: String) -> HarnessDurableEvent {
        let message: HarnessJSONValue = .object([
            "id": .string("message-\(seq)"),
            "role": .string(type == HarnessWireEventType.userMessage ? "user" : "assistant"),
            "content": .array([.object([
                "type": .string("text"),
                "text": .string(text),
            ])]),
        ])
        var data: [String: HarnessJSONValue] = ["message": message]
        if type == HarnessWireEventType.userMessage {
            data["content"] = message["content"]
            data["source"] = .object(["kind": .string("user")])
        }
        return HarnessDurableEvent(type: type, seq: seq, time: nil, data: .object(data))
    }

    private func messageContents(in events: [AgentEvent]) -> [String] {
        events.compactMap { event in
            guard case .messageCompleted(let message, _) = event else { return nil }
            return message.content
        }
    }

    private func assistantDeltas(in events: [AgentEvent]) -> [String] {
        events.compactMap { event in
            guard case .assistantDelta(let delta, _) = event else { return nil }
            return delta.text
        }
    }

    private func turnStartedIDs(in events: [AgentEvent]) -> [TurnID] {
        events.compactMap { event in
            guard case .turnStarted(let metadata) = event else { return nil }
            return metadata.turnID
        }
    }

    private func turnCompletedIDs(in events: [AgentEvent]) -> [TurnID] {
        events.compactMap { event in
            guard case .turnCompleted(let metadata) = event else { return nil }
            return metadata.turnID
        }
    }

    private func sessionStatuses(in events: [AgentEvent]) -> [String] {
        events.compactMap { event in
            guard case .sessionStatus(let status, _) = event else { return nil }
            return status
        }
    }

    private func replayBoundary(of event: AgentEvent) -> UInt64? {
        switch event {
        case .turnStarted(let metadata), .turnCompleted(let metadata),
             .messageCompleted(_, let metadata), .processItemCompleted(_, _, let metadata):
            return metadata.replayBoundarySequence
        default:
            return nil
        }
    }

    private func loadLatestPage(
        api: HarnessSessionAPIClient,
        stream: FakeHarnessStreamTransport,
        snapshotCursor: Int
    ) async throws -> HistoryMessagesPage {
        let frameIndex = stream.sentFrames.count
        let task = Task {
            try await api.messagesPage(
                sessionID: sessionID,
                before: nil,
                limit: 20,
                loadMode: .full
            )
        }
        let followID = try await waitForOpenStream(stream: stream, after: frameIndex)
        stream.push(carrierValue(
            streamID: followID,
            value: snapshotValue(cursor: snapshotCursor, records: [])
        ))
        return try await task.value
    }

    private func waitForOpenStream(
        stream: FakeHarnessStreamTransport,
        after frameIndex: Int
    ) async throws -> String {
        for _ in 0..<400 {
            for frame in stream.sentFrames.dropFirst(frameIndex) {
                if case .open(let streamID, let endpoint, _) = frame,
                   endpoint == HarnessWireEndpoint.sessionFollow {
                    return streamID
                }
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        throw HarnessTransportError.timedOut
    }

    private func carrierValue(
        streamID: String,
        value: HarnessJSONValue
    ) -> HarnessCarrierFrame {
        HarnessCarrierFrame(
            type: HarnessWireCarrier.item,
            streamId: streamID,
            value: value,
            error: nil
        )
    }

    private func snapshotValue(
        cursor: Int,
        records: [HarnessJSONValue]
    ) -> HarnessJSONValue {
        .object([
            "type": .string(HarnessWireFrame.snapshot),
            "header": .object([
                "version": .number(3),
                "id": .string(sessionID),
                "cwd": .string("/fixture"),
                "isSeeded": .bool(false),
            ]),
            "cursor": .number(Double(cursor)),
            "records": .array(records),
            "hasMore": .bool(false),
            "assistantStream": .object(["revision": .number(0)]),
        ])
    }

    private func messageRecordValue(
        type: String,
        seq: Int,
        text: String
    ) -> HarnessJSONValue {
        let content: HarnessJSONValue = .array([.object([
            "type": .string("text"),
            "text": .string(text),
        ])])
        var data: [String: HarnessJSONValue] = [
            "message": .object([
                "id": .string("message-\(seq)"),
                "role": .string(type == HarnessWireEventType.userMessage ? "user" : "assistant"),
                "content": content,
            ]),
        ]
        if type == HarnessWireEventType.userMessage {
            data["content"] = content
            data["source"] = .object(["kind": .string("user")])
        }
        return .object([
            "type": .string("event"),
            "event": .object([
                "type": .string(type),
                "seq": .number(Double(seq)),
                "data": .object(data),
            ]),
        ])
    }

    private func durableValue(record: HarnessJSONValue) -> HarnessJSONValue {
        .object([
            "type": .string(HarnessWireFrame.durableEvent),
            "event": record["event"] ?? .object([:]),
        ])
    }

    private func waitFor(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<1_200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("等待 Harness opening snapshot 超时")
    }
}
