import Foundation
import SwiftUI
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

    func testComposerKeepsNewerWorkspaceModelWhenGlobalPageArrivesBeforeFollowSnapshot() async throws {
        let project = makeProject(id: "directory-models")
        let sessionID = "directory-session"
        let fixture = makeComposerFixture(project: project, sessionID: sessionID)
        let store = fixture.store
        let rpc = FakeHarnessRPCTransport()
        func directory(_ model: String, sequence: Int) -> HarnessJSONValue {
            .object(["items": .array([.object([
                "sessionId": .string(sessionID), "cwd": .string(project.path),
                "projections": modelProjection(model, sequence: sequence)
            ])])])
        }
        let global = directory("A", sequence: 2)
        let workspaceDirectory = directory("B", sequence: 8)
        rpc.handler = { .success($0.cwd == nil ? global : workspaceDirectory) }
        let stream = FakeHarnessStreamTransport()
        let api = try await installHostClient("directory-models", client: HarnessSessionAPIClient(
            endpoint: "https://directory-models.example.invalid", token: "fixture", rpc: rpc, stream: stream
        ), fixture: fixture)
        let events = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: events, value: .object(["type": .string(HarnessWireFrame.ready)])))
        let page = try XCTUnwrap(api.makeEventClient(sessionID: sessionID) as? HarnessSessionWebSocketClient)
        page.connect(sessionID: sessionID)
        defer { page.disconnect() }
        let follow = try await waitForOpenStream(endpoint: HarnessWireEndpoint.sessionFollow, stream: stream)

        // 全局发现先取页，等待其他渠道时工作区已合并新模型；follow 的开场快照仍在途。
        let older = try await api.controlledGlobalSessionsPage(cursor: nil, limit: nil)
        let workspace = AgentWorkspace(project: project)
        store.recentWorkspaces = [workspace]
        let newer = try await api.sessionsPage(workspace: workspace, cursor: nil, limit: nil, consistency: .fastIndexed)
        store.mergeSessionLibraryPages(
            [(workspace, newer, nil, nil)], generation: fixture.appStore.connectionGeneration,
            consistency: .authoritative, runtimeProvider: "deepseek"
        )
        store.selectedSessionID = sessionID
        let window = try showComposer(for: store)
        defer { window.isHidden = true }
        let scope = ComposerDraftScopeKey.session(sessionID)
        await waitFor({ store.composerModelSelection(for: scope)?.model == "B" }, iterations: 3000)
        let displayed = try XCTUnwrap(store.composerModelSelection(for: scope))
        XCTAssertEqual(displayed.model, "B")

        store.controlledGlobalSessionIDs.insert(sessionID)
        store.mergeSessionPage(older.sessions.map(store.alignGlobalSessionToKnownDirectoryScope))
        XCTAssertEqual(store.selectedSession?.harnessModelSelection?.model, "A")
        XCTAssertEqual(store.selectedSessionForComposerModel?.harnessModelSelection?.model, "B")
        // 旧序号即使在工作区之后才由 API 解码，也不能让 Composer 回退。
        _ = try await api.controlledGlobalSessionsPage(cursor: nil, limit: nil)
        XCTAssertEqual(store.selectedSessionForComposerModel?.harnessModelSelection?.model, "B")
        XCTAssertEqual(store.composerModelSelection(for: scope), displayed)

        // 目录网关会省略 next 的空值；显式清除从原样转发的 follow 快照进入 Composer。
        var snapshot = try XCTUnwrap(snapshotValue(sessionID: sessionID, cursor: 14).objectValue)
        snapshot["projections"] = modelProjection(nil, sequence: 14)
        stream.push(carrierValue(streamID: follow, value: .object(snapshot)))
        await waitFor({ page.journal?.snapshotCursor == 14 && store.composerModelSelection(for: scope)?.model == nil },
                      iterations: 3000)
        XCTAssertEqual(page.journal?.snapshotCursor, 14)
        XCTAssertNil(store.composerModelSelection(for: scope)?.model)
        XCTAssertEqual(store.composerModelSelection(for: scope)?.policy, .inheritHarnessSession)
        await api.shutdownForHostSwitch()
    }

    func testInFlightDirectoryCannotReplaceConfirmedCreateModel() async throws {
        let sessionID = "created-session"
        let rpc = FakeHarnessRPCTransport()
        let gate = RPCRegistryGate()
        let directory: HarnessJSONValue = .object(["items": .array([.object([
            "sessionId": .string(sessionID), "projections": modelProjection("old", sequence: 2)
        ])])])
        rpc.handler = { request in
            switch request.method {
            case HarnessWireMethod.sessionList:
                gate.wait()
                return .success(directory)
            case HarnessWireMethod.sessionCreate:
                return .success(.object(["sessionId": .string(sessionID)]))
            case HarnessWireMethod.sessionSelectModel:
                return .success(.object(["selected": .object(["model": .string("chosen"), "provider": .string("fixture")])]))
            default:
                return .failure(.notConnected)
            }
        }
        let api = HarnessSessionAPIClient(endpoint: "https://create.example.invalid", token: "fixture",
                                          rpc: rpc, stream: FakeHarnessStreamTransport())
        let bundle = AppServerRuntimeBundle(endpoint: api.endpoint, token: api.token, harnessFactory: { _, _ in api })
        let router = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: bundle)
        let pendingDirectory = Task { try await api.controlledGlobalSessionsPage(cursor: nil, limit: nil) }
        defer { gate.open() }
        await waitFor { rpc.requests.contains { $0.method == HarnessWireMethod.sessionList } }
        XCTAssertEqual(rpc.requests.first?.method, HarnessWireMethod.sessionList)
        let created = try await router.createSession(.init(
            projectID: "project", projectPath: "/tmp/project", prompt: "first",
            turnOptions: .init(runtimeProvider: "deepseek", model: "chosen", modelProvider: "fixture"), resumeID: ""
        ))
        XCTAssertEqual(api.modelSelection(for: created.session)?.model, "chosen")
        gate.open()
        let stale = try await pendingDirectory.value
        let row = try XCTUnwrap(stale.sessions.first)
        XCTAssertEqual(row.harnessModelSelection?.model, "old")
        XCTAssertEqual(api.modelSelection(for: row)?.model, "chosen")
        _ = try await api.controlledGlobalSessionsPage(cursor: nil, limit: nil)
        XCTAssertEqual(api.modelSelection(for: row)?.model, "chosen")
        let newer: HarnessJSONValue = .object(["items": .array([.object([
            "sessionId": .string(sessionID), "projections": modelProjection("newer", sequence: 5)
        ])])])
        rpc.handler = { _ in .success(newer) }
        _ = try await api.controlledGlobalSessionsPage(cursor: nil, limit: nil)
        XCTAssertEqual(api.modelSelection(for: row)?.model, "newer")
        await api.shutdownForHostSwitch()
    }

    func testComposerFollowsOpeningModelBeforeDirectoryRefreshAndFirstSendOnlyPrompts() async throws {
        let project = makeProject(id: "models")
        let sessionID = "model-session"
        let fixture = makeComposerFixture(project: project, sessionID: sessionID)
        let store = fixture.store
        let rpc = FakeHarnessRPCTransport()
        let directory: HarnessJSONValue = .object(["items": .array([.object([
            "sessionId": .string(sessionID), "projections": modelProjection("A", sequence: 2)
        ])])])
        rpc.handler = { .success($0.method == HarnessWireMethod.sessionList ? directory : .object([:])) }
        let stream = FakeHarnessStreamTransport()
        let api = try await installHostClient("models", client: HarnessSessionAPIClient(
            endpoint: "https://models.example.invalid", token: "fixture-models", rpc: rpc, stream: stream
        ), fixture: fixture)
        let events = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: events, value: .object(["type": .string(HarnessWireFrame.ready)])))
        let listed = try await api.controlledGlobalSessionsPage(cursor: nil, limit: nil)
        store.sessions = store.sessions(listed.sessions, in: AgentWorkspace(project: project))
        store.selectedSessionID = sessionID
        let scope = ComposerDraftScopeKey.session(sessionID)

        let window = try showComposer(for: store)
        defer { window.isHidden = true }
        await waitFor({ store.composerModelSelection(for: scope)?.model == "A" }, iterations: 3000)
        XCTAssertEqual(store.composerModelSelection(for: scope)?.model, "A")

        let page = try XCTUnwrap(api.makeEventClient(sessionID: sessionID) as? HarnessSessionWebSocketClient)
        page.connect(sessionID: sessionID)
        defer { page.disconnect() }
        let follow = try await waitForOpenStream(endpoint: HarnessWireEndpoint.sessionFollow, stream: stream)
        var snapshot = try XCTUnwrap(snapshotValue(sessionID: sessionID, cursor: 20).objectValue)
        snapshot["projections"] = modelProjection("B", sequence: 10)
        stream.push(carrierValue(streamID: follow, value: .object(snapshot)))
        await waitFor({ store.composerModelSelection(for: scope)?.model == "B" }, iterations: 3000)
        let displayed = try XCTUnwrap(store.composerModelSelection(for: scope))
        XCTAssertEqual(store.selectedSession?.harnessModelSelection?.model, "A")
        XCTAssertEqual(displayed.model, "B")
        XCTAssertEqual(displayed.modelProvider, "fixture")
        XCTAssertEqual(displayed.reasoningEffort, .high)
        XCTAssertEqual(displayed.policy, .inheritHarnessSession)

        var options = CodexAppServerTurnOptions.default
        displayed.apply(to: &options)
        let payload = await store.payloadResolvingRequiredModel(.init(prompt: "first", options: options))
        let beforeSend = rpc.requests.count
        let accepted = expectation(description: "prompt accepted")
        page.onSendAccepted = { _ in accepted.fulfill() }
        XCTAssertTrue(page.sendTurn(payload, clientMessageID: "first"))
        await fulfillment(of: [accepted], timeout: 5)
        XCTAssertEqual(rpc.requests.dropFirst(beforeSend).map(\.method), [HarnessWireMethod.sessionPrompt])

        // 只以投影的 asOfSeq 排序。有效变更可能比 snapshot.cursor 小。
        for (model, sequence) in [("C", 12), ("late", 11)] {
            stream.push(carrierValue(streamID: follow, value: .object([
                "type": .string("event"), "event": .object([
                    "type": .string("model/selection"), "seq": .number(Double(sequence)),
                    "data": .object(["model": .string(model), "provider": .string("live")])
                ])
            ])))
        }
        await waitFor({ page.journal?.record(atSeq: 11) != nil && store.composerModelSelection(for: scope)?.model == "C" },
                      iterations: 3000)
        XCTAssertNotNil(page.journal?.record(atSeq: 11))
        _ = try await api.controlledGlobalSessionsPage(cursor: nil, limit: nil)
        XCTAssertEqual(store.selectedSessionForComposerModel?.harnessModelSelection?.model, "C")
        let live = try XCTUnwrap(store.composerModelSelection(for: scope))
        XCTAssertEqual(live.model, "C")
        XCTAssertEqual(live.modelProvider, "live")
        XCTAssertNil(live.reasoningEffort)

        let updated: HarnessJSONValue = .object(["items": .array([.object([
            "sessionId": .string(sessionID), "projections": modelProjection("D", sequence: 14)
        ])])])
        rpc.handler = { _ in .success(updated) }
        _ = try await api.controlledGlobalSessionsPage(cursor: nil, limit: nil)
        await waitFor({ store.composerModelSelection(for: scope)?.model == "D" }, iterations: 3000)
        XCTAssertEqual(store.composerModelSelection(for: scope)?.model, "D")
        XCTAssertEqual(store.composerModelSelection(for: scope)?.policy, .inheritHarnessSession)
        await api.shutdownForHostSwitch()
    }

    func testComposerResumesHistoricalHarnessSessionAndQueuesFirstPrompt() async throws {
        let project = makeProject(id: "composer-resume")
        var history = makeSession(id: "previous-session", projectID: project.id, title: "History",
                                  status: "history", source: "deepseek", runtimeProvider: "deepseek")
        history.harnessModelSelection = try XCTUnwrap(HarnessModelSelection(.object([
            "model": .string("historical-model"), "provider": .string("fixture")
        ])))
        let appStore = makeIsolatedAppStore()
        let client = MockSessionStoreClient(projects: [project], sessions: [history],
                                            runtimeChannelAvailability: ["deepseek": true])
        // 目录和历史读取使用夹具，续聊请求交给真实路由，才能捕获准备会话时多发的 RPC。
        client.createSessionHandler = { request in
            try await appStore.makeSessionStoreAPIClient().createSession(request)
        }
        let store = SessionStore(appStore: appStore, conversationStore: ConversationStore(),
                                 logStore: LogStore(), clientFactory: { client })
        let rpc = FakeHarnessRPCTransport()
        rpc.handler = { _ in .success(.object([:])) }
        let stream = FakeHarnessStreamTransport()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let api = try await installHostClient("composer-resume", client: HarnessSessionAPIClient(
            endpoint: "https://composer-resume.example.invalid", token: "fixture-composer-resume", rpc: rpc, stream: stream
        ), fixture: NativeHostInteractionFixture(appStore: appStore, store: store, sessionID: history.id))
        addTeardownBlock { @MainActor in
            store.disconnectWebSocket()
            await api.shutdownForHostSwitch()
            window.isHidden = true
            window.rootViewController = nil
        }
        let events = try await waitForOpenStream(endpoint: HarnessWireEndpoint.events, stream: stream)
        stream.push(carrierValue(streamID: events, value: .object(["type": .string(HarnessWireFrame.ready)])))
        store.projects = [project]
        store.sessions = [history]
        _ = store.commitSelection(projectID: project.id, sessionID: history.id, reason: .userOpen)
        let scope = ComposerDraftScopeKey.session(history.id)
        // 模拟用户已为此会话选择完全访问，否则 DeepSeek 会在打开会话流前拒绝发送。
        var permissions = CodexAppServerTurnOptions.default
        ComposerPermissionMode.fullAccess.apply(to: &permissions)
        store.saveComposerPermissionSelection(.init(options: permissions), for: scope)
        let prompt = "Continue this conversation"
        store.saveComposerDraft(.init(text: prompt, attachments: [], voiceDraftNeedsReview: false), for: scope)

        let host = UIHostingController(rootView: ComposerView(availableWidth: 744)
            .environmentObject(store).environmentObject(ThemeStore()))
        window.rootViewController = host
        // 恢复草稿后直接走编辑器的提交入口，测试窗口无需接管键盘和文本选择手势。
        window.isHidden = false
        host.view.layoutIfNeeded()

        func editor(in view: UIView) -> CommandSubmitTextView? {
            if let input = view as? CommandSubmitTextView { return input }
            return view.subviews.lazy.compactMap { editor(in: $0) }.first
        }
        await waitFor({
            store.composerModelSelection(for: scope)?.model == "historical-model" && editor(in: host.view)?.text == prompt
        }, iterations: 3000)
        XCTAssertEqual(store.composerModelSelection(for: scope)?.model, "historical-model")
        let input = try XCTUnwrap(editor(in: host.view))
        XCTAssertEqual(input.text, prompt)
        let beforeSubmit = rpc.requests.count
        let submitted = input.onCommandSubmit?()
        XCTAssertEqual(submitted, true)

        // 暂不交付开场快照，让队列稳定停在首条消息尚未派发的位置。
        let follow = try await waitForOpenStream(endpoint: HarnessWireEndpoint.sessionFollow, stream: stream)
        XCTAssertEqual(client.createPayloads.map(\.resumeID), [history.id])
        let queue = store.queuedRunningTurnsBySessionID[history.id] ?? []
        XCTAssertEqual(queue.map(\.payload.textPrompt), [prompt])
        let messageID = try XCTUnwrap(queue.first?.clientMessageID)
        XCTAssertEqual(rpc.requests.count, beforeSubmit)
        stream.push(carrierValue(streamID: follow, value: snapshotValue(sessionID: history.id, cursor: 1)))
        await waitFor({ store.queuedTurnLocation(clientMessageID: messageID) == nil }, iterations: 3000)
        XCTAssertNil(store.queuedTurnLocation(clientMessageID: messageID))

        let message = try XCTUnwrap(store.conversationStore.messages(for: history.id).first {
            $0.clientMessageID == messageID
        })
        XCTAssertEqual(message.sendStatus, .sent)
        let requests = rpc.requests.dropFirst(beforeSubmit)
        XCTAssertEqual(requests.map(\.method), [HarnessWireMethod.sessionPrompt])
        let request = try XCTUnwrap(requests.first?.args?["request"])
        XCTAssertEqual(request["sessionId"]?.stringValue, history.id)
        XCTAssertEqual(request["requestId"]?.stringValue, messageID)
        XCTAssertEqual(request["content"], .array([.object(["type": .string("text"), "text": .string(prompt)])]))
    }

    func testModelProjectionIsScopedToHostAndSessionAndPreservesExplicitChoice() async throws {
        let fixture = try makeStoreFixture()
        func install(_ name: String) async throws -> HarnessSessionAPIClient {
            try await installHostClient(name, client: HarnessSessionAPIClient(
                endpoint: "https://\(name).example.invalid", token: "fixture-\(name)",
                rpc: FakeHarnessRPCTransport(), stream: FakeHarnessStreamTransport()
            ), fixture: fixture)
        }
        func change(_ model: String, seq: Int) -> HarnessDurableEvent {
            HarnessDurableEvent(type: "model/selection", seq: seq, time: nil,
                                data: .object(["model": .string(model), "provider": .string("fixture")]))
        }
        let old = try await install("old")
        let current = try await install("current")
        let sessionID = fixture.sessionID
        let store = fixture.store
        store.sessions = [makeSession(id: sessionID, projectID: "p", title: "", status: "idle",
                                      source: "deepseek", runtimeProvider: "deepseek")]
        store.selectedSessionID = sessionID
        current.reconcileCommittedEvent(change("active", seq: 3), sessionID: sessionID)
        old.reconcileCommittedEvent(change("retired", seq: 90), sessionID: sessionID)
        current.reconcileCommittedEvent(change("other", seq: 80), sessionID: "other-session")
        current.reconcileCommittedEvent(change("duplicate", seq: 3), sessionID: sessionID)
        let projection = try XCTUnwrap(store.selectedSessionForComposerModel?.harnessModelSelection)
        XCTAssertEqual(projection.model, "active")

        var composer = ComposerState()
        composer.updateTurnOptions {
            ModelReasoningGridCatalog.applySelection(
                option: .init(id: "chosen", provider: "manual", runtimeProvider: "deepseek"),
                effort: nil, preservesServerDefault: false, fallbackRuntimeProvider: "deepseek", to: &$0
            )
        }
        composer.synchronizeInheritedHarnessModel(projection)
        XCTAssertEqual(composer.turnOptions.model, "chosen")
        XCTAssertEqual(composer.turnOptions.modelProvider, "manual")
        await current.shutdownForHostSwitch()
    }

    private func modelProjection(_ model: String?, sequence: Int) -> HarnessJSONValue {
        let next: HarnessJSONValue = model.map {
            .object(["model": .string($0), "provider": .string("fixture"), "reasoningEffort": .string("high")])
        } ?? .null
        return .object(["asOfSeq": .number(Double(sequence)),
                        "values": .object(["modelSelection": .object(["next": next])])])
    }

    // MARK: - 支撑

    private func makeComposerFixture(project: AgentProject, sessionID: String) -> NativeHostInteractionFixture {
        let appStore = makeIsolatedAppStore()
        let mock = MockSessionStoreClient(projects: [project], sessions: [], runtimeChannelAvailability: ["deepseek": true])
        let store = SessionStore(appStore: appStore, conversationStore: ConversationStore(),
                                 logStore: LogStore(), clientFactory: { mock })
        return NativeHostInteractionFixture(appStore: appStore, store: store, sessionID: sessionID)
    }

    private func showComposer(for store: SessionStore) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: ComposerView(availableWidth: 744)
            .environmentObject(store).environmentObject(ThemeStore()))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        return window
    }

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
        fixture.store.installNativeHarnessHostEvents()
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



    private func makeRuntime(stream: FakeHarnessStreamTransport) -> HarnessSessionRuntime {
        HarnessSessionRuntime(
            configuration: HarnessSessionRuntime.Configuration(
                endpoint: "http://127.0.0.1:8787",
                token: "fixture",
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
private func makeIsolatedAppStoreForHarnessHostEvents() -> AppStore {
    let suiteName = "MimiRemoteTests.HarnessHostEvents.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    return AppStore(defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()))
}
