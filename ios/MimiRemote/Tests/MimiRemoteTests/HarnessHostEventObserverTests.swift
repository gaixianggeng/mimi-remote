import Foundation
import XCTest
@testable import MimiRemote

/// #499 宿主级 `$events`（H09）：接受、归属与页面无关性。
///
/// 这一组回答审查提出的两件事，都用**真实 runtime + 真实 store**，不是直接调客户端类：
///
/// 1. **不打开会话也要能收到并回答审批。** 全程没有任何会话页面参与：
///    没有 follow 订阅、没有页面客户端，瀑布照样登记进宿主级 store。
/// 2. **切会话不得反复拆共享连接。** `$events` 归宿主，页面释放只退订自己的 follow。
///
/// 这是审查明确要求"至少一组用真实传输、而不是只让 fake 的 receive() 返回 nil"的落点。
@MainActor
final class HarnessHostEventObserverTests: XCTestCase {

    private let sessionA = "session-a-current"
    private let sessionB = "session-b-unopened"

    // MARK: - 1. 宿主级接收

    /// 未打开会话的审批必须登记并产出 UI 事件。
    ///
    /// 归属只能来自瀑布自己的 `agentId`（契约 §2.8：Harness 的 agent 注册表 id 等于
    /// 会话 id）。若拿"当前打开的是哪个会话"兜底，B 的审批会落到 A 上，用户对着错的
    /// 会话做决定。
    func testUnopenedSessionApprovalIsDeliveredAndAttributedByAgentID() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let store = HarnessInteractionStore()
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: store,
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        var events: [AgentEvent] = []
        observer.onEvent = { events.append($0) }

        observer.start()
        let eventsID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.waterfall),
            "eventId": .string("approval-b"),
            "event": .string(HarnessWireWaterfallEvent.approvalRequest),
            "agentId": .string(sessionB),
            "request": .object([
                "toolName": .string("shell"),
                "callId": .string("call-b"),
            ]),
        ])))

        await waitFor { store.interaction(eventID: "approval-b") != nil }
        XCTAssertEqual(
            store.interaction(eventID: "approval-b")?.sessionID,
            sessionB,
            "归属必须用瀑布自己的 agentId，不是任何页面的当前会话"
        )
        await waitFor {
            events.contains {
                guard case .approvalRequest(let request, let metadata) = $0 else { return false }
                return request.id == "approval-b" && metadata.sessionID == self.sessionB
            }
        }
        XCTAssertTrue(events.contains {
            guard case .approvalRequest(_, let metadata) = $0 else { return false }
            return metadata.sessionID == sessionB
        }, "未打开会话的审批必须产出 UI 事件，否则用户永远看不到它")

        await observer.stop()
    }

    /// 旧字段不能替代 agentId；缺少权威归属时不登记、不展示，也不能取得应答资格。
    func testWaterfallWithoutAgentIDRejectsLegacySessionHints() async throws {
        for agentID in [nil, "", "  "] as [String?] {
            let stream = FakeHarnessStreamTransport()
            let runtime = makeRuntime(stream: stream)
            let store = HarnessInteractionStore()
            let observer = HarnessHostEventObserver(
                runtime: runtime,
                interactionStore: store,
                recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
            )
            var events: [AgentEvent] = []
            var failed = false
            observer.onEvent = { events.append($0) }
            observer.onStatus = { if case .failed = $0 { failed = true } }
            observer.start()
            let streamID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
            stream.push(carrierValue(streamID: streamID, value: .object([
                "type": .string(HarnessWireFrame.ready),
            ])))
            var waterfall: [String: HarnessJSONValue] = [
                "type": .string(HarnessWireFrame.waterfall),
                "eventId": .string("unattributed-approval"),
                "event": .string(HarnessWireWaterfallEvent.approvalRequest),
                "sessionId": .string(sessionB),
                "threadId": .string(sessionB),
                "request": .object(["toolName": .string("shell")]),
            ]
            if let agentID { waterfall["agentId"] = .string(agentID) }
            stream.push(carrierValue(streamID: streamID, value: .object(waterfall)))
            await waitFor { failed }

            XCTAssertTrue(failed, "缺少有效 agentId 必须显式失败")
            XCTAssertNil(store.interaction(eventID: "unattributed-approval"))
            XCTAssertTrue(events.isEmpty, "旧归属提示不能产生可应答的 UI 卡片")
            await observer.stop()
            await runtime.shutdown()
        }
    }

    /// 宿主级订阅只开一条，重复 start 是幂等的。
    ///
    /// 中继规定一条移动连接只绑定一个 `$events` 生命周期（再开会被拒），
    /// 而且退订它会关闭整条连接。重复 start 若真去开第二条，就会把一条正在工作的
    /// 订阅换成一个必然失败的请求。
    func testStartIsIdempotentAndOpensExactlyOneEventsStream() async throws {
        let stream = FakeHarnessStreamTransport()
        let observer = HarnessHostEventObserver(
            runtime: makeRuntime(stream: stream),
            interactionStore: HarnessInteractionStore(),
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )

        observer.start()
        _ = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        observer.start()
        observer.start()
        try? await Task.sleep(for: .milliseconds(150))

        let opens = stream.sentFrames.filter {
            if case .open(_, let endpoint, _) = $0 { return endpoint == HarnessWireEndpoint.events }
            return false
        }
        XCTAssertEqual(opens.count, 1, "宿主级 $events 只允许一条")

        await observer.stop()
    }

    func testCarrierEndReconnectsOnFreshTransportBeforeSocketEOF() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: HarnessInteractionStore(),
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        var readyCount = 0
        observer.onStatus = { status in
            if case .connected = status { readyCount += 1 }
        }
        observer.start()
        let first = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: first, value: .object(["type": .string(HarnessWireFrame.ready)])))
        await waitFor { readyCount == 1 }
        XCTAssertEqual(readyCount, 1)
        let firstGeneration = await runtime.connectionGeneration

        let firstFrameCount = stream.sentFrames.count
        // 中继先交付流结束，Socket EOF 仍未到达。替身不主动关闭传输。
        stream.push(HarnessCarrierFrame(type: HarnessWireCarrier.end, streamId: first, value: nil, error: nil))
        let second = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.events, stream: stream, after: firstFrameCount
        )

        let secondGeneration = await runtime.connectionGeneration
        XCTAssertNotEqual(first, second)
        XCTAssertGreaterThan(secondGeneration, firstGeneration)
        XCTAssertEqual(stream.connectCount, 2)
        XCTAssertEqual(stream.closeCount, 1)
        stream.push(carrierValue(streamID: second, value: .object(["type": .string(HarnessWireFrame.ready)])))
        await waitFor { readyCount == 2 }
        XCTAssertEqual(readyCount, 2)

        await observer.stop()
        await runtime.shutdown()
    }

    func testRetiringAnOldHostEventsGenerationCannotCloseItsReplacement() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let oldGeneration = try await runtime.connect()
        await runtime.retireHostEventsConnection(expectedGeneration: oldGeneration)
        let newGeneration = try await runtime.connect()

        await runtime.retireHostEventsConnection(expectedGeneration: oldGeneration)

        let remainsCurrent = await runtime.isConnectionCurrent(newGeneration)
        XCTAssertTrue(remainsCurrent)
        XCTAssertEqual(stream.connectCount, 2)
        XCTAssertEqual(stream.closeCount, 1)

        await runtime.shutdown()
    }

    func testStopThenStartReopensEventsOnANewCarrierWithoutWaitingForPeerEOF() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: HarnessInteractionStore(),
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        observer.start()
        let first = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        let beforeStop = await runtime.connectionGeneration
        let previousFrameCount = stream.sentFrames.count

        await observer.stop()
        XCTAssertEqual(stream.closeCount, 1)
        // 替身不会把 cancel 写出自动转成外层 EOF。立即恢复也必须换一条载体。
        observer.start()
        let next = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.events, stream: stream, after: previousFrameCount
        )

        let afterRestart = await runtime.connectionGeneration
        XCTAssertNotEqual(first, next)
        XCTAssertGreaterThan(afterRestart, beforeStop)
        XCTAssertEqual(stream.connectCount, 2)
        XCTAssertNotNil(observer.eventsStreamID)

        await observer.stop()
        await runtime.shutdown()
    }

    /// 宿主观察者**不**开 follow：它只订宿主通道。
    func testHostObserverDoesNotOpenSessionFollow() async throws {
        let stream = FakeHarnessStreamTransport()
        let observer = HarnessHostEventObserver(
            runtime: makeRuntime(stream: stream),
            interactionStore: HarnessInteractionStore(),
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )

        observer.start()
        _ = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        try? await Task.sleep(for: .milliseconds(150))

        let follows = stream.sentFrames.filter {
            if case .open(_, let endpoint, _) = $0 { return endpoint == HarnessWireEndpoint.sessionFollow }
            return false
        }
        XCTAssertTrue(follows.isEmpty, "会话观察是页面的职责，宿主不代劳")

        await observer.stop()
    }

    // MARK: - 2. 页面释放不影响宿主订阅

    /// 页面断开**只退订它自己的 follow**，不动宿主 `$events`。
    ///
    /// 这是"切会话不反复断共享连接"的核心：中继在 `$events` 退役时会关闭整条移动连接，
    /// 页面退订它等于每次换会话都重连一次，还会波及其它会话的订阅。
    func testPageDisconnectKeepsHostEventsStream() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let store = HarnessInteractionStore()
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: store,
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        observer.start()
        let eventsID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))

        // 一个会话页面接入同一 runtime，然后像切会话那样断开它。
        let page = HarnessSessionWebSocketClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            sessionID: sessionA,
            submission: HarnessSubmissionController(sendPrompt: { _, _, _ in }, sendCancel: { _ in }),
            runtime: runtime,
            interactionStore: store,
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        page.connect(sessionID: sessionA)
        let followID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.sessionFollow, stream: stream)
        stream.push(carrierValue(
            streamID: followID,
            value: snapshotValue(sessionID: sessionA, cursor: 5)
        ))
        await waitFor { page.journal?.hasOpenedSnapshot == true }

        page.disconnect()
        await waitFor {
            stream.sentFrames.contains { frame in
                if case .cancel(let streamID) = frame { return streamID == followID }
                return false
            }
        }

        // 页面退订了 follow，但没有退订 $events，也没有关连接。
        let cancels = stream.sentFrames.compactMap { frame -> String? in
            if case .cancel(let streamID) = frame { return streamID }
            return nil
        }
        XCTAssertTrue(cancels.contains(followID), "页面断开必须退订自己的 follow")
        XCTAssertFalse(cancels.contains(eventsID), "页面断开不得退订宿主级 $events")
        XCTAssertFalse(stream.isClosed, "退订 follow 不得关闭共享连接")

        // 断开页面之后，宿主订阅仍然工作：未打开会话的审批照样到达。
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.waterfall),
            "eventId": .string("approval-after-page-close"),
            "event": .string(HarnessWireWaterfallEvent.approvalRequest),
            "agentId": .string(sessionB),
            "request": .object(["toolName": .string("shell")]),
        ])))
        await waitFor { store.interaction(eventID: "approval-after-page-close") != nil }
        XCTAssertNotNil(
            store.interaction(eventID: "approval-after-page-close"),
            "页面离开不是应答，也不是放弃授权请求（契约 D5）"
        )

        await observer.stop()
    }

    // MARK: - 3. 应答与撤卡

    /// 撤卡只认关联回执：写进 socket 不等于上游已接受。
    ///
    /// 中继在"上游接受/明确拒绝"时才回带 eventId 的帧。在此之前卡片必须停在
    /// 提交中——否则上游随后拒绝时，用户已经看到一个消失的卡片。
    func testRespondAckIsTheOnlyPathThatRemovesTheCard() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let store = HarnessInteractionStore()
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: store,
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        observer.start()
        let eventsID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.waterfall),
            "eventId": .string("approval-ack"),
            "event": .string(HarnessWireWaterfallEvent.approvalRequest),
            "agentId": .string(sessionB),
            "request": .object(["toolName": .string("shell")]),
        ])))
        await waitFor { store.interaction(eventID: "approval-ack") != nil }

        // 认领并写出应答（等价于页面提交的那一步）。
        _ = store.claim(eventID: "approval-ack", generation: await runtime.connectionGeneration)
        XCTAssertNotNil(store.interaction(eventID: "approval-ack"), "提交中不得撤卡")

        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.responded),
            "eventId": .string("approval-ack"),
            "outcome": .string(HarnessRespondOutcome.accepted),
            "responded": .bool(true),
        ])))
        await waitFor { store.interaction(eventID: "approval-ack") == nil }
        XCTAssertNil(store.interaction(eventID: "approval-ack"), "收到明确接受回执后才撤卡")

        await observer.stop()
    }

    /// 上游明确拒绝：卡片回到待应答，并如实回传原因。
    func testRejectedResponseReopensCardAndReportsReason() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let store = HarnessInteractionStore()
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: store,
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        var rejections: [(String, String, String)] = []
        observer.onInteractionRejected = { sessionID, eventID, _, message in
            rejections.append((sessionID, eventID, message))
        }
        observer.start()
        let eventsID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.waterfall),
            "eventId": .string("approval-rejected"),
            "event": .string(HarnessWireWaterfallEvent.approvalRequest),
            "agentId": .string(sessionB),
            "request": .object(["toolName": .string("shell")]),
        ])))
        await waitFor { store.interaction(eventID: "approval-rejected") != nil }

        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.responded),
            "eventId": .string("approval-rejected"),
            "outcome": .string(HarnessRespondOutcome.rejected),
            "responded": .bool(true),
            "error": .object([
                "code": .string("harness/rejected"),
                "message": .string("目标会话不在授权目录内"),
            ]),
        ])))

        await waitFor { !rejections.isEmpty }
        XCTAssertEqual(rejections.first?.0, sessionB, "拒绝也要按事件自己的会话归属")
        XCTAssertEqual(rejections.first?.2, "目标会话不在授权目录内", "拒绝原因必须如实回传")
        // 明确拒绝 = 没生效，允许用户重试。
        XCTAssertEqual(store.interaction(eventID: "approval-rejected")?.state, .pending)

        await observer.stop()
    }

    /// **结果未知绝不能当成"明确拒绝"。**
    ///
    /// 这是回执四态里最容易写错的一处：上游可能已经接受了这次应答、只是 HTTP 响应丢了。
    /// 把它判成可重试的拒绝，会让用户重新回答一次已经生效的审批——重复执行副作用。
    /// 因此它必须保持锁定，等对账或上游重投。
    func testUnknownOutcomeKeepsCardLockedInsteadOfReopening() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let store = HarnessInteractionStore()
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: store,
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        observer.start()
        let eventsID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.waterfall),
            "eventId": .string("approval-unknown"),
            "event": .string(HarnessWireWaterfallEvent.approvalRequest),
            "agentId": .string(sessionB),
            "request": .object(["toolName": .string("shell")]),
        ])))
        await waitFor { store.interaction(eventID: "approval-unknown") != nil }
        // 先认领，模拟"已经提交出去"。
        _ = store.claim(eventID: "approval-unknown", generation: await runtime.connectionGeneration)

        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.responded),
            "eventId": .string("approval-unknown"),
            "outcome": .string(HarnessRespondOutcome.unknown),
            "responded": .bool(true),
            "error": .object([
                "code": .string("gateway/service-unavailable"),
                "message": .string("上游结果未知"),
            ]),
        ])))
        await waitFor {
            guard case .responseUnknown? = store.interaction(eventID: "approval-unknown")?.state else {
                return false
            }
            return true
        }

        guard case .responseUnknown = store.interaction(eventID: "approval-unknown")?.state else {
            XCTFail("结果未知必须保持锁定，实际 \(String(describing: store.interaction(eventID: "approval-unknown")?.state))")
            return
        }
        // 卡片还在，但不可再次应答——重发可能让一次审批被应用两次。
        XCTAssertNotNil(store.interaction(eventID: "approval-unknown"))

        await observer.stop()
    }

    /// 他端终结（`settled`）撤卡，但**不**声称本端回答获胜。
    func testSettledOutcomeRemovesCardWithoutClaimingLocalWin() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let store = HarnessInteractionStore()
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: store,
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        var events: [AgentEvent] = []
        observer.onEvent = { events.append($0) }
        observer.start()
        let eventsID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.waterfall),
            "eventId": .string("approval-settled"),
            "event": .string(HarnessWireWaterfallEvent.approvalRequest),
            "agentId": .string(sessionB),
            "request": .object(["toolName": .string("shell")]),
        ])))
        await waitFor { store.interaction(eventID: "approval-settled") != nil }

        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.responded),
            "eventId": .string("approval-settled"),
            "outcome": .string(HarnessRespondOutcome.settled),
            "responded": .bool(true),
        ])))
        await waitFor { store.interaction(eventID: "approval-settled") == nil }

        XCTAssertNil(store.interaction(eventID: "approval-settled"), "已由他端终结的卡片必须撤下")
        XCTAssertTrue(events.contains {
            if case .approvalResolved = $0 { return true }
            return false
        }, "撤卡要通知 UI；但事件本身不表达'哪一端回答获胜'")

        await observer.stop()
    }

    // MARK: - 3. 拒绝后按钮必须真的能再操作

    /// 明确拒绝要清掉 Store 的"提交中"标记，否则用户第二次点击会被自己挡住。
    ///
    /// 底层 `HarnessInteractionStore` 放回待应答**不等于**上层按钮恢复可操作——
    /// 那是两份状态。宿主回执原先只显示错误，没做这一步，于是按钮一直停在
    /// "正在发送"，用户看到的只是文案变了。
    func testExplicitRejectionClearsPendingFlagSoUserCanRetry() async throws {
        let fixture = try makeStoreFixture()
        defer { fixture.tearDown() }

        // 模拟用户已点过一次：Store 记下"提交中"。
        fixture.store.markApprovalDecisionPending(
            NativeHostInteractionFixture.approvalID, sessionID: fixture.sessionID
        )
        XCTAssertTrue(
            fixture.store.isApprovalDecisionPending(fixture.approval(), sessionID: fixture.sessionID),
            "前置条件：已提交"
        )

        fixture.store.handleNativeInteractionRejected(
            sessionID: fixture.sessionID,
            eventID: NativeHostInteractionFixture.approvalID,
            outcome: HarnessRespondOutcome.rejected,
            message: "上游拒绝"
        )

        XCTAssertFalse(
            fixture.store.isApprovalDecisionPending(fixture.approval(), sessionID: fixture.sessionID),
            "明确拒绝后必须清掉提交中标记，让用户能再点一次"
        )
    }

    /// 结果未知**不得**清锁：清了就等于允许重发，而可能已生效。
    func testUnknownOutcomeKeepsPendingFlagLocked() async throws {
        let fixture = try makeStoreFixture()
        defer { fixture.tearDown() }

        fixture.store.markApprovalDecisionPending(
            NativeHostInteractionFixture.approvalID, sessionID: fixture.sessionID
        )

        fixture.store.handleNativeInteractionRejected(
            sessionID: fixture.sessionID,
            eventID: NativeHostInteractionFixture.approvalID,
            outcome: HarnessRespondOutcome.unknown,
            message: "结果未知"
        )

        XCTAssertTrue(
            fixture.store.isApprovalDecisionPending(fixture.approval(), sessionID: fixture.sessionID),
            "结果未知时必须保持锁定，重发可能让一次已生效的审批执行两次"
        )
    }

    /// 旧宿主异步退役前仍可能送达回调；同名会话不能让它改写新宿主的待办。
    func testHostSwitchRejectsRetiredHarnessEventsAndRejections() async throws {
        let fixture = try makeStoreFixture()
        let oldClient = try await installHostClient("old", client: FakeHarnessSessionClient(), fixture: fixture)
        let oldScope = fixture.appStore.activeHostScope
        let currentClient = try await installHostClient("current", client: FakeHarnessSessionClient(), fixture: fixture)
        XCTAssertNotEqual(fixture.appStore.activeHostScope, oldScope)
        XCTAssertEqual(oldClient.startHostEventsCallCount, 1)
        XCTAssertEqual(currentClient.startHostEventsCallCount, 1)

        fixture.store.markApprovalDecisionPending(
            NativeHostInteractionFixture.approvalID, sessionID: fixture.sessionID
        )
        oldClient.emitHostFailure(message: "retired-host-channel-failure")
        oldClient.emitHostRejection(
            sessionID: fixture.sessionID,
            eventID: NativeHostInteractionFixture.approvalID,
            outcome: HarnessRespondOutcome.rejected,
            message: "retired-host-error"
        )
        XCTAssertTrue(fixture.store.isApprovalDecisionPending(fixture.approval(), sessionID: fixture.sessionID))
        XCTAssertNil(fixture.store.errorMessage)

        oldClient.emitHostEvent(hostApproval("retired-host-approval", sessionID: fixture.sessionID))
        currentClient.emitHostEvent(hostApproval("current-host-approval", sessionID: fixture.sessionID))
        await waitFor {
            fixture.store.conversationStore.messages(for: fixture.sessionID)
                .contains { $0.content.contains("current-host-approval") }
        }
        let messages = fixture.store.conversationStore.messages(for: fixture.sessionID)
        XCTAssertTrue(messages.contains { $0.content.contains("current-host-approval") })
        XCTAssertFalse(messages.contains { $0.content.contains("retired-host-approval") })

        // 当前宿主的明确拒绝仍然必须解除提交锁，不能把所有回调一并屏蔽。
        currentClient.emitHostRejection(
            sessionID: fixture.sessionID,
            eventID: NativeHostInteractionFixture.approvalID,
            outcome: HarnessRespondOutcome.rejected,
            message: "current-host-error"
        )
        XCTAssertFalse(fixture.store.isApprovalDecisionPending(fixture.approval(), sessionID: fixture.sessionID))
        XCTAssertEqual(fixture.store.errorMessage, "current-host-error")
        currentClient.emitHostFailure(message: "current-host-channel-failure")
        XCTAssertEqual(fixture.store.errorMessage, "current-host-channel-failure")
    }

    func testCachedWorkspaceModelRefreshReattachesCrossSessionEventsAfterCredentialSuspension() async throws {
        let originalStream = FakeHarnessStreamTransport()
        let resumedStream = FakeHarnessStreamTransport()
        var harnessClients: [HarnessSessionAPIClient] = []
        let appStore = makeIsolatedAppStoreForHarnessHostEvents { endpoint, token in
            let client = HarnessSessionAPIClient(
                endpoint: endpoint,
                token: token,
                rpc: FakeHarnessRPCTransport(),
                stream: harnessClients.isEmpty ? originalStream : resumedStream
            )
            harnessClients.append(client)
            return client
        }
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://workspace-resume.example.invalid", token: "fixture"
        ))
        let catalog = MockSessionStoreClient(
            projects: [], sessions: [], runtimeChannelAvailability: ["codex": true, "deepseek": true]
        )
        var probeCount = 0
        catalog.runtimeChannelDiagnosticsHandler = {
            probeCount += 1
            return [:]
        }
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { catalog }
        )
        store.upsert(makeSession(id: sessionB, projectID: "workspace", title: "Other session", status: "history", source: "deepseek"))
        let initialTime = Date(timeIntervalSince1970: 1_000)
        let hostScope = appStore.activeHostScope
        let ttl = SessionStore.runtimeChannelCapabilityRefreshCooldown
        await store.refreshAppServerModelOptions(channelCapabilityCooldown: ttl, now: initialTime)
        _ = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: originalStream)
        store.setSelectedSessionID(sessionA)

        appStore.suspendCredentialsForBackground()
        XCTAssertNil(appStore.activeRuntimeBundle)
        await store.refreshAppServerModelOptions(channelCapabilityCooldown: ttl, now: initialTime.addingTimeInterval(2))
        XCTAssertEqual(harnessClients.count, 1, "凭据挂起时不应构建新的客户端")
        try await appStore.restoreCredentialsForForeground()
        XCTAssertEqual(appStore.activeHostScope, hostScope)
        XCTAssertGreaterThan(originalStream.closeCount, 0)

        await store.refreshAppServerModelOptions(channelCapabilityCooldown: ttl, now: initialTime.addingTimeInterval(5))
        let resumedEventsID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: resumedStream)
        await store.refreshAppServerModelOptions(channelCapabilityCooldown: ttl, now: initialTime.addingTimeInterval(6))
        XCTAssertEqual(harnessClients.count, 2)
        XCTAssertEqual(probeCount, 1, "回工作区时应复用通道能力缓存")
        XCTAssertEqual(catalog.modelOptionsCallCount, 1, "重挂订阅不应拉取模型目录")

        resumedStream.push(carrierValue(streamID: resumedEventsID, value: .object(["type": .string(HarnessWireFrame.ready)])))
        resumedStream.push(carrierValue(streamID: resumedEventsID, value: .object([
            "type": .string(HarnessWireFrame.waterfall),
            "eventId": .string("resumed-approval"),
            "event": .string(HarnessWireWaterfallEvent.approvalRequest),
            "agentId": .string(sessionB),
            "request": .object(["toolName": .string("fixture tool")]),
        ])))
        resumedStream.push(carrierValue(streamID: resumedEventsID, value: .object([
            "type": .string(HarnessWireFrame.waterfall),
            "eventId": .string("resumed-question"),
            "event": .string(HarnessWireWaterfallEvent.userQuestions),
            "agentId": .string(sessionB),
            "request": .object(["questions": .array([.object([
                "id": .string("fixture-question"), "question": .string("Which option?"),
                "options": .array([.object(["label": .string("First")])]),
            ])])]),
        ])))
        await waitFor {
            store.sessionsByID[self.sessionB]?.pendingApproval?.id == "resumed-approval"
                && store.sessionsByID[self.sessionB]?.pendingUserInput?.id == "resumed-question"
        }
        XCTAssertEqual(store.selectedSessionID, sessionA)
        XCTAssertEqual(store.sessionsByID[sessionB]?.pendingApproval?.id, "resumed-approval")
        XCTAssertEqual(store.sessionsByID[sessionB]?.pendingUserInput?.id, "resumed-question")
        XCTAssertEqual(resumedStream.sentFrames.filter {
            if case .open(_, HarnessWireEndpoint.events, _) = $0 { return true }
            return false
        }.count, 1, "同一个 runtime 只开一条宿主流")
        await harnessClients.last?.shutdownForHostSwitch()
    }

    func testForegroundRestoresKnownEnabledHarnessWithoutWorkspaceAndIgnoresRetiredClient() async throws {
        var clients: [FakeHarnessSessionClient] = []
        let appStore = makeIsolatedAppStoreForHarnessHostEvents { _, _ in
            let client = FakeHarnessSessionClient()
            clients.append(client)
            return client
        }
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://foreground-resume.example.invalid", token: "fixture"
        ))
        let catalog = MockSessionStoreClient(projects: [], sessions: [])
        var probeCount = 0
        catalog.runtimeChannelDiagnosticsHandler = {
            probeCount += 1
            return [:]
        }
        let initialTime = Date(timeIntervalSince1970: 2_000)
        var now = initialTime
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { catalog }, sessionListNow: { now }
        )
        let ttl = SessionStore.runtimeChannelCapabilityRefreshCooldown
        catalog.runtimeChannelErrors = ["deepseek"]
        await store.refreshAppServerModelOptions(channelCapabilityCooldown: ttl, now: initialTime)
        XCTAssertTrue(clients.isEmpty, "未确认启用时遇到瞬时失败，不得启动宿主流")

        catalog.runtimeChannelErrors = []
        await store.refreshAppServerModelOptions(channelCapabilityCooldown: ttl, now: initialTime.addingTimeInterval(1))
        XCTAssertTrue(clients.isEmpty, "明确禁用时不得启动宿主流")
        catalog.runtimeChannelAvailability["deepseek"] = true
        await store.refreshAppServerModelOptions(force: true, channelCapabilityCooldown: ttl, now: initialTime.addingTimeInterval(2))
        let original = try XCTUnwrap(clients.first)
        let hostScope = appStore.activeHostScope
        XCTAssertEqual(original.startHostEventsCallCount, 1)

        store.suspendForBackground()
        appStore.suspendCredentialsForBackground()
        try await appStore.restoreCredentialsForForeground()
        now = initialTime.addingTimeInterval(3)
        await store.resumeFromForeground()
        XCTAssertEqual(probeCount, 3, "30 秒内回前台不重探通道能力")
        XCTAssertEqual(appStore.activeHostScope, hostScope)
        XCTAssertEqual(clients.count, 2)
        let resumed = try XCTUnwrap(clients.last)
        XCTAssertEqual(resumed.startHostEventsCallCount, 1)

        original.emitHostFailure(message: "retired runtime failure")
        XCTAssertNil(store.errorMessage)
        resumed.emitHostFailure(message: "current runtime failure")
        XCTAssertEqual(store.errorMessage, "current runtime failure")

        catalog.runtimeChannelAvailability["deepseek"] = false
        await store.refreshAppServerModelOptions(force: true, channelCapabilityCooldown: ttl, now: initialTime.addingTimeInterval(3))
        await waitFor { resumed.stopHostEventsCallCount == 1 }
        XCTAssertEqual(resumed.stopHostEventsCallCount, 1)
        store.suspendForBackground()
        appStore.suspendCredentialsForBackground()
        try await appStore.restoreCredentialsForForeground()
        await store.resumeFromForeground()
        XCTAssertEqual(clients.count, 2, "明确禁用的通道回前台时不应重挂")
    }

    func testForegroundRechecksExpiredCapabilityBeforeStartingHarnessThatWasDisabledInBackground() async throws {
        var clients: [FakeHarnessSessionClient] = []
        let appStore = makeIsolatedAppStoreForHarnessHostEvents { _, _ in
            let client = FakeHarnessSessionClient()
            clients.append(client)
            return client
        }
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://disabled-harness.example.invalid", token: "fixture"
        ))
        let catalog = MockSessionStoreClient(
            projects: [], sessions: [], runtimeChannelAvailability: ["codex": true, "deepseek": true]
        )
        var now = Date(timeIntervalSince1970: 3_000)
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { catalog }, sessionListNow: { now }
        )
        let hostScope = appStore.activeHostScope
        let ttl = SessionStore.runtimeChannelCapabilityRefreshCooldown
        await store.refreshAppServerModelOptions(channelCapabilityCooldown: ttl, now: now)
        XCTAssertEqual(clients.first?.startHostEventsCallCount, 1)

        store.suspendForBackground()
        appStore.suspendCredentialsForBackground()
        catalog.runtimeChannelAvailability["deepseek"] = false
        now = now.addingTimeInterval(ttl + 1)
        let probe = PreparedConnectionGate()
        defer { Task { await probe.release() } }
        catalog.runtimeChannelDiagnosticsHandler = {
            await probe.wait()
            return [:]
        }
        try await appStore.restoreCredentialsForForeground()
        await store.resumeFromForeground()
        await probe.waitUntilStarted()
        XCTAssertEqual(appStore.activeHostScope, hostScope)
        XCTAssertEqual(clients.count, 1, "新 bundle 必须等到拿到最新通道状态才能开流")

        await probe.release()
        await waitFor { !store.isNativeHarnessDirectoryEnabled }
        XCTAssertFalse(store.isNativeHarnessDirectoryEnabled)
        XCTAssertEqual(clients.count, 1, "后台期间关闭的通道不能重新打开")
    }

    func testForegroundRetriesUnknownExpiredHarnessAvailabilityAndStartsOneReplacementStream() async throws {
        var clients: [FakeHarnessSessionClient] = []
        let appStore = makeIsolatedAppStoreForHarnessHostEvents { _, _ in
            let client = FakeHarnessSessionClient()
            clients.append(client)
            return client
        }
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://retry-harness.example.invalid", token: "fixture"
        ))
        let catalog = MockSessionStoreClient(
            projects: [], sessions: [], runtimeChannelAvailability: ["codex": true, "deepseek": true]
        )
        var now = Date(timeIntervalSince1970: 4_000)
        let retryDelay = PreparedConnectionGate()
        defer { Task { await retryDelay.release() } }
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { catalog }, sessionListNow: { now },
            sessionListSleep: { delay in
                if delay == 300_000_000 {
                    await retryDelay.wait()
                }
            }
        )
        let ttl = SessionStore.runtimeChannelCapabilityRefreshCooldown
        await store.refreshAppServerModelOptions(channelCapabilityCooldown: ttl, now: now)
        XCTAssertEqual(clients.first?.startHostEventsCallCount, 1)

        store.suspendForBackground()
        appStore.suspendCredentialsForBackground()
        now = now.addingTimeInterval(ttl + 1)
        catalog.runtimeChannelErrors = ["deepseek"]
        var observations = 0
        catalog.runtimeChannelDiagnosticsHandler = { [weak catalog] in
            observations += 1
            catalog?.runtimeChannelErrors = []
            return [:]
        }
        try await appStore.restoreCredentialsForForeground()
        await store.resumeFromForeground()
        await retryDelay.waitUntilStarted()
        XCTAssertEqual(observations, 1)
        XCTAssertEqual(clients.count, 1, "过期能力在瞬时未知时不能先开流")

        await retryDelay.release()
        await waitFor { observations == 2 && store.nativeHarnessRecovery == nil }
        XCTAssertEqual(observations, 2, "无需回工作区，由前台恢复补一次定向探测")
        XCTAssertEqual(clients.count, 2)
        XCTAssertEqual(clients.last?.startHostEventsCallCount, 1)
    }

    func testForegroundRetriesAnInterruptedFirstWorkspaceProbeWithoutReopeningTheTab() async throws {
        let harness = FakeHarnessSessionClient()
        let appStore = makeIsolatedAppStoreForHarnessHostEvents { _, _ in harness }
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://initial-workspace-probe.example.invalid", token: "fixture"
        ))
        let catalog = MockSessionStoreClient(projects: [], sessions: [])
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { catalog }
        )
        let firstProbe = PreparedConnectionGate()
        var aggregateProbes = 0
        catalog.runtimeChannelDiagnosticsHandler = {
            aggregateProbes += 1
            if aggregateProbes == 1 { await firstProbe.wait() }
            return [:]
        }
        let initialRefresh = Task {
            await store.refreshAppServerModelOptions(
                channelCapabilityCooldown: SessionStore.runtimeChannelCapabilityRefreshCooldown
            )
        }
        await firstProbe.waitUntilStarted()
        let hostScope = appStore.activeHostScope
        XCTAssertEqual(harness.startHostEventsCallCount, 0)

        store.suspendForBackground()
        appStore.suspendCredentialsForBackground()
        try await appStore.restoreCredentialsForForeground()
        catalog.runtimeChannelAvailability["deepseek"] = true
        await store.resumeFromForeground()
        await waitFor { harness.startHostEventsCallCount == 1 }
        XCTAssertEqual(appStore.activeHostScope, hostScope)
        XCTAssertEqual(aggregateProbes, 2, "视图没有重新进入时，前台恢复必须补上被打断的探测")
        XCTAssertEqual(harness.startHostEventsCallCount, 1)

        await firstProbe.release()
        await initialRefresh.value
        XCTAssertTrue(store.isNativeHarnessDirectoryEnabled)
        XCTAssertEqual(harness.stopHostEventsCallCount, 0, "旧探测迟到的禁用结果不能关闭新订阅")
    }

    /// 缺少会话归属属于宿主通道错误，真实 API 接线必须把失败送到 Store，不能静默停掉审批。
    func testUnattributedHostInteractionSurfacesFailureThroughNativeClient() async throws {
        let fixture = try makeStoreFixture()
        let stream = FakeHarnessStreamTransport()
        let client = HarnessSessionAPIClient(
            endpoint: "https://malformed.example.invalid",
            token: "fixture",
            rpc: FakeHarnessRPCTransport(),
            stream: stream
        )
        _ = try await installHostClient("malformed", client: client, fixture: fixture)
        fixture.store.markApprovalDecisionPending(
            NativeHostInteractionFixture.approvalID, sessionID: fixture.sessionID
        )
        let streamID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: streamID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))
        stream.push(carrierValue(streamID: streamID, value: .object([
            "type": .string(HarnessWireFrame.waterfall),
            "eventId": .string("unattributed-approval"),
            "event": .string(HarnessWireWaterfallEvent.approvalRequest),
            "sessionId": .string(fixture.sessionID),
            "threadId": .string(fixture.sessionID),
            "request": .object(["toolName": .string("shell")]),
        ])))
        await waitFor { fixture.store.errorMessage != nil }

        XCTAssertEqual(
            fixture.store.errorMessage,
            HarnessTransportError.unsupportedInteraction(
                HarnessInteractionAnswerError.missingAgentID.localizedMessage
            ).diagnosticSummary
        )
        XCTAssertTrue(fixture.store.isApprovalDecisionPending(fixture.approval(), sessionID: fixture.sessionID))
        XCTAssertTrue(client.hostPendingInteractions().isEmpty)
        XCTAssertTrue(fixture.store.conversationStore.messages(for: fixture.sessionID).isEmpty)
        XCTAssertFalse(stream.sentFrames.contains {
            if case .respond = $0 { return true }
            return false
        })
        await client.shutdownForHostSwitch()
    }

    // MARK: - 4. 事件驱动宿主流（PR-2a）

    /// `$events` 静息等待期间必须零轮询唤醒（harness_poll_wakeup(stream=events) == 0），
    /// 且突发到达的多个瀑布事件仍严格按 FIFO 顺序投递。
    func testIdleHostEventsObserverEmitsZeroPollWakeupsAndDeliversInFIFOOrder() async throws {
        let previousCounters = WorkspaceSwipeSignpost.isCountersEnabled
        WorkspaceSwipeSignpost.setCountersEnabled(true)
        WorkspaceSwipeSignpost.resetCounters()
        defer {
            WorkspaceSwipeSignpost.setCountersEnabled(previousCounters)
            WorkspaceSwipeSignpost.resetCounters()
        }

        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let store = HarnessInteractionStore()
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: store,
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        var deliveredIDs: [String] = []
        var isConnected = false
        observer.onStatus = { status in
            if case .connected = status { isConnected = true }
        }
        observer.onEvent = { event in
            if case .approvalRequest(let request, _) = event {
                deliveredIDs.append(request.id)
            }
        }

        observer.start()
        let eventsID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))
        await waitFor { isConnected }
        let parked = await waitForRuntime { await runtime.pendingWaiterCount(streamID: eventsID) == 1 }
        XCTAssertTrue(parked, "静息时应挂起在 runtime 等待队列而非 10ms 轮询")

        // 静息 120ms：旧 10ms 轮询至少会触发 ~10 次 harness_poll_wakeup(stream=events)，事件驱动必须为 0。
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(
            WorkspaceSwipeSignpost.snapshot().harnessWakeupEventsCount,
            0,
            "事件驱动宿主流静息期间 harness_poll_wakeup(stream=events) 必须归零"
        )

        let expectedIDs = ["approval-fifo-1", "approval-fifo-2", "approval-fifo-3"]
        for eventID in expectedIDs {
            stream.push(carrierValue(streamID: eventsID, value: .object([
                "type": .string(HarnessWireFrame.waterfall),
                "eventId": .string(eventID),
                "event": .string(HarnessWireWaterfallEvent.approvalRequest),
                "agentId": .string(sessionB),
                "request": .object(["toolName": .string("shell")]),
            ])))
        }
        await waitFor { deliveredIDs.count == expectedIDs.count }
        XCTAssertEqual(deliveredIDs, expectedIDs, "事件驱动到达必须保持 FIFO 顺序")
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().harnessWakeupEventsCount, 0)

        await observer.stop()
        let remainingWaiters = await runtime.totalPendingWaiterCount()
        XCTAssertEqual(remainingWaiters, 0, "stop() 后不得残留挂起续体")
        await runtime.shutdown()
    }

    /// 慢消费者导致 `$events` 缓冲溢出时，必须识别 continuityLost、退役旧连接并在新代次恢复接收。
    func testHostEventsSlowConsumerOverflowTriggersContinuityLostRecovery() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream, bufferCapacity: 2)
        let store = HarnessInteractionStore()
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: store,
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        var connectedCount = 0
        var overflowInjected = false
        var firstEventsID = ""
        observer.onStatus = { status in
            guard case .connected = status else { return }
            connectedCount += 1
            if connectedCount == 1, !overflowInjected {
                overflowInjected = true
                // 在 @MainActor 同步回调内塞满容量为 2 的缓冲并等待后台 reader 落盘溢出，
                // 确定性复现慢消费者丢帧而不依赖时间竞态。
                for index in 0..<6 {
                    stream.push(self.carrierValue(streamID: firstEventsID, value: .object([
                        "type": .string(HarnessWireFrame.waterfall),
                        "eventId": .string("dropped-\(index)"),
                        "event": .string(HarnessWireWaterfallEvent.approvalRequest),
                        "agentId": .string(self.sessionB),
                        "request": .object(["toolName": .string("shell")]),
                    ])))
                }
                let gate = DispatchSemaphore(value: 0)
                let targetStreamID = firstEventsID
                Task.detached {
                    for _ in 0..<400 {
                        if await runtime.droppedFrameCount(streamID: targetStreamID) > 0 {
                            gate.signal()
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(1))
                    }
                    gate.signal()
                }
                _ = gate.wait(timeout: .now() + 2)
            }
        }

        observer.start()
        firstEventsID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        let firstGeneration = await runtime.connectionGeneration
        let framesBeforeOverflow = stream.sentFrames.count
        stream.push(carrierValue(streamID: firstEventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))

        let secondEventsID = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.events,
            stream: stream,
            after: framesBeforeOverflow
        )
        let secondGeneration = await runtime.connectionGeneration
        XCTAssertNotEqual(firstEventsID, secondEventsID)
        XCTAssertGreaterThan(secondGeneration, firstGeneration, "丢帧恢复必须切换至新连接代次")
        XCTAssertEqual(stream.closeCount, 1, "丢帧恢复必须退役旧连接")

        stream.push(carrierValue(streamID: secondEventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))
        stream.push(carrierValue(streamID: secondEventsID, value: .object([
            "type": .string(HarnessWireFrame.waterfall),
            "eventId": .string("approval-after-recovery"),
            "event": .string(HarnessWireWaterfallEvent.approvalRequest),
            "agentId": .string(sessionB),
            "request": .object(["toolName": .string("shell")]),
        ])))
        await waitFor { store.interaction(eventID: "approval-after-recovery") != nil }
        XCTAssertNotNil(store.interaction(eventID: "approval-after-recovery"))

        await observer.stop()
        await runtime.shutdown()
    }

    /// 传输层直接断开（EOF）必须立刻唤醒挂起中的 `$events` 观察者并完成重连恢复。
    func testHostEventsDisconnectWakesWaiterAndReconnects() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: HarnessInteractionStore(),
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in })
        )
        var connectedCount = 0
        observer.onStatus = { status in
            if case .connected = status { connectedCount += 1 }
        }

        observer.start()
        let firstEventsID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: firstEventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))
        await waitFor { connectedCount == 1 }
        let parked = await waitForRuntime { await runtime.pendingWaiterCount(streamID: firstEventsID) == 1 }
        XCTAssertTrue(parked)

        let framesBeforeEOF = stream.sentFrames.count
        stream.releasePendingWaiters()

        let secondEventsID = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.events,
            stream: stream,
            after: framesBeforeEOF
        )
        stream.push(carrierValue(streamID: secondEventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))
        await waitFor { connectedCount == 2 }
        XCTAssertEqual(connectedCount, 2)
        XCTAssertNotEqual(firstEventsID, secondEventsID)

        await observer.stop()
        await runtime.shutdown()
    }

    /// 宿主流帧解码必须经后台 actor 脱离主线程执行，不能通过同步 nonisolated 留在主线程。
    func testHostEventsDecodingRunsOffMainActor() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeRuntime(stream: stream)
        let store = HarnessInteractionStore()
        let lock = NSLock()
        var mainThreadFlags: [Bool] = []
        let decoder = HarnessFrameDecoder(onDecodeInvocation: {
            let isMain = Thread.isMainThread
            lock.withLock { mainThreadFlags.append(isMain) }
        })
        let observer = HarnessHostEventObserver(
            runtime: runtime,
            interactionStore: store,
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in }),
            frameDecoder: decoder
        )

        observer.start()
        let eventsID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.ready),
        ])))
        stream.push(carrierValue(streamID: eventsID, value: .object([
            "type": .string(HarnessWireFrame.waterfall),
            "eventId": .string("approval-off-main"),
            "event": .string(HarnessWireWaterfallEvent.approvalRequest),
            "agentId": .string(sessionB),
            "request": .object([
                "toolName": .string("shell"),
                "callId": .string("call-off-main"),
                "reason": .string("run command"),
            ]),
        ])))

        await waitFor { store.interaction(eventID: "approval-off-main") != nil }
        let recorded = lock.withLock { mainThreadFlags }
        XCTAssertGreaterThanOrEqual(recorded.count, 2, "ready 与 waterfall 均应经过后台解码器")
        XCTAssertTrue(
            recorded.allSatisfy { !$0 },
            "Harness 宿主流帧解码必须实际运行在非主线程，实际 mainThreadFlags=\(recorded)"
        )

        await observer.stop()
        await runtime.shutdown()
    }

    // MARK: - 支撑

    private func installHostClient<Client: HarnessSessionClient>(
        _ name: String,
        client: Client,
        fixture: NativeHostInteractionFixture
    ) async throws -> Client {
        let endpoint = "https://\(name).example.invalid"
        let token = "fixture-\(name)"
        let target = PreparedConnectionProfileTarget.newProfile(id: name, displayName: name)
        let bundle = AppServerRuntimeBundle(
            codexRuntime: CodexAppServerSessionRuntime(endpoint: endpoint, token: token),
            claudeRuntime: CodexAppServerSessionRuntime(endpoint: endpoint, token: token, runtimeProvider: "claude"),
            harness: client
        )
        let context = PreparedHostContext(
            lease: PreparedHostLease(
                endpoint: endpoint,
                installationID: "installation-\(name)",
                profileTarget: target,
                profileRevision: nil,
                tokenFingerprint: connectionCredentialFingerprint(token)
            ),
            runtimeBundle: bundle,
            expiresAt: Date().addingTimeInterval(8)
        )
        _ = try await fixture.appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: endpoint,
            token: token,
            profileTarget: target,
            installationID: "installation-\(name)",
            hostContext: context
        ))
        fixture.store.availableRuntimeProviders.insert("deepseek")
        fixture.store.recordNativeHarnessAvailability(true, at: fixture.store.sessionListNow())
        return client
    }

    private func hostApproval(_ title: String, sessionID: String) -> AgentEvent {
        .approvalRequest(
            AgentApprovalRequest(id: title, title: title, body: nil, kind: "harness_tool", risk: nil),
            AgentEventMetadata(
                seq: nil, sessionID: sessionID, turnID: nil, itemID: title,
                messageID: title, clientMessageID: nil, revision: nil, createdAt: Date()
            )
        )
    }

    /// 真实 SessionStore + 真实 native client，验证状态交接（不是纯函数）。
    private func makeStoreFixture() throws -> NativeHostInteractionFixture {
        let appStore = makeIsolatedAppStoreForHarnessHostEvents()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore()
        )
        let sessionID: SessionID = "h498-host-session"
        return NativeHostInteractionFixture(appStore: appStore, store: store, sessionID: sessionID)
    }



    private func makeRuntime(
        stream: FakeHarnessStreamTransport,
        bufferCapacity: Int = 256
    ) -> HarnessSessionRuntime {
        HarnessSessionRuntime(
            configuration: HarnessSessionRuntime.Configuration(
                endpoint: "http://127.0.0.1:8787",
                token: "fixture",
                bufferCapacity: bufferCapacity,
                pingInterval: .seconds(30)
            ),
            transports: HarnessSessionRuntime.TransportPair(
                rpc: FakeHarnessRPCTransport(),
                stream: stream
            )
        )
    }

    private func waitForOpenStream(
        endpoint: String,
        stream: FakeHarnessStreamTransport,
        after frameIndex: Int = 0
    ) async throws -> String {
        for _ in 0..<400 {
            for frame in stream.sentFrames.dropFirst(frameIndex) {
                if case .open(let streamID, let openedEndpoint, _) = frame,
                   openedEndpoint == endpoint {
                    return streamID
                }
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        throw HarnessTransportError.timedOut
    }

    private func carrierValue(streamID: String, value: HarnessJSONValue) -> HarnessCarrierFrame {
        HarnessCarrierFrame(
            type: HarnessWireCarrier.item,
            streamId: streamID,
            value: value,
            error: nil
        )
    }

    private func snapshotValue(sessionID: String, cursor: Int) -> HarnessJSONValue {
        .object([
            "type": .string(HarnessWireFrame.snapshot),
            "header": .object([
                "id": .string(sessionID),
                "cwd": .string("/h498/workspace"),
            ]),
            "cursor": .number(Double(cursor)),
            "records": .array([]),
            "hasMore": .bool(false),
        ])
    }

    private func waitFor(_ condition: @MainActor () -> Bool, iterations: Int = 400) async {
        for _ in 0..<iterations {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    private func waitForRuntime(
        _ condition: @escaping () async -> Bool,
        iterations: Int = 400
    ) async -> Bool {
        for _ in 0..<iterations {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }
}


/// 宿主交互状态交接的测试夹具。
@MainActor
struct NativeHostInteractionFixture {
    let appStore: AppStore
    let store: SessionStore
    let sessionID: SessionID

    /// 夹具用的审批 id。用例与断言共用同一个值，避免两边各写一个字符串。
    static let approvalID = "approval-x"

    func approval() -> ApprovalSummary {
        ApprovalSummary(
            id: Self.approvalID,
            title: "需要授权",
            kind: "harness_tool",
            risk: "high",
            count: nil
        )
    }

    func tearDown() {}
}

@MainActor
private func makeIsolatedAppStoreForHarnessHostEvents(
    nativeHarnessFactory: @escaping HarnessSessionClientFactory = HarnessSessionAPIClient.liveFactory
) -> AppStore {
    let suiteName = "MimiRemoteTests.HarnessHostEvents.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    return AppStore(
        defaults: defaults,
        tokenStore: TokenStore(keychain: TestKeychainOperations()),
        nativeHarnessFactory: nativeHarnessFactory
    )
}
