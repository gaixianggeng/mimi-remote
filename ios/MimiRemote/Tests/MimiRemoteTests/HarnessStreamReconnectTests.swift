import Foundation
import XCTest
@testable import MimiRemote

/// 真实传输的重连验收。
///
/// ## 为什么这一组必须用真实 WebSocket
///
/// `FakeHarnessStreamTransport` 自己会建立"连接"，因此它**看不见**
/// `URLSessionHarnessStreamTransport` 把 `closed` 设成终态之后 `connect()` 直接返回的缺陷：
/// fake 的 `connectCount` 照样增加，runtime 照样把自己标成已连接，只有真实 socket
/// 没有建起来，随后 send/receive 全部 `notConnected`。
///
/// 所以这里对着一个本机 listener 跑完整链路：连接 → 收到帧 → 服务端断流 →
/// 再次连接 → 收到新帧。
@MainActor
final class HarnessStreamReconnectTests: XCTestCase {

    /// 一次真实断开之后，同一个 transport 必须能重新连上并收到新帧。
    ///
    /// 这是"断线自动恢复在真实链路能不能走通"的最小证据。分类改对了只让代码**决定**
    /// 重试；能不能真的连起来取决于 transport 是否可重建。
    func testRealTransportReconnectsAfterCloseAndReceivesNewFrames() async throws {
        let server = try LocalWebSocketServer()
        defer { server.stop() }
        let baseURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))

        let transport = URLSessionHarnessStreamTransport(
            baseURL: baseURL,
            token: "fixture",
            pingTimeout: 2
        )
        defer { Task { await transport.close() } }

        // 1. 首连必须是全新的。
        XCTAssertFalse(
            server.acceptedConnectionCount > 0,
            "前置条件：还没连过"
        )

        // 2. 第一代连接：连上、服务端推一帧、客户端读到它。
        try await transport.connect()
        try await waitFor { server.upgradedConnectionCount == 1 }
        server.send(#"{"type":"item","streamId":"s1","value":{"type":"ready"}}"#)

        let first = try await receiveFrame(from: transport)
        XCTAssertEqual(first?.streamId, "s1", "第一代连接必须真的收到帧")

        // 3. 断流：当前实现把它当作一代连接的结束。
        await transport.close()

        // 4. 第二代连接：同一个 transport 必须能重建。
        //    这正是原先坏掉的地方——`closed` 是终态，connect() 直接返回，
        //    runtime 却继续把自己标成已连接。
        try await transport.connect()
        try await waitFor { server.upgradedConnectionCount == 2 }
        XCTAssertEqual(
            server.acceptedConnectionCount, 2,
            "close 之后必须能重新建连，而不是被当成永久退役"
        )

        // 5. 新连接上必须真的能收到新帧。
        server.send(#"{"type":"item","streamId":"s2","value":{"type":"ready"}}"#)
        let second = try await receiveFrame(from: transport)
        XCTAssertEqual(second?.streamId, "s2", "重连后必须能收到新帧，而不是 notConnected")
    }

    /// 重连之后仍然能发帧。
    func testRealTransportCanSendAfterReconnect() async throws {
        let server = try LocalWebSocketServer()
        defer { server.stop() }
        let baseURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)"))

        let transport = URLSessionHarnessStreamTransport(
            baseURL: baseURL,
            token: "fixture",
            pingTimeout: 2
        )
        defer { Task { await transport.close() } }

        try await transport.connect()
        try await waitFor { server.upgradedConnectionCount == 1 }
        try await transport.send(.open(streamID: "s1", endpoint: HarnessWireEndpoint.events, args: nil))
        try await waitFor { server.receivedTexts.count == 1 }

        await transport.close()
        try await transport.connect()
        try await waitFor { server.upgradedConnectionCount == 2 }
        try await transport.send(.open(streamID: "s2", endpoint: HarnessWireEndpoint.events, args: nil))

        try await waitFor { server.receivedTexts.count == 2 }
        XCTAssertEqual(server.receivedTexts.count, 2, "重连后必须能继续发帧")
        XCTAssertTrue(
            server.receivedTexts.last?.contains("\"s2\"") == true,
            "第二帧必须发在新连接上"
        )
    }

    /// 连接未建立时 send/receive 必须显式失败，不能假装成功。
    func testSendBeforeConnectFailsExplicitly() async throws {
        let baseURL = try XCTUnwrap(URL(string: "http://127.0.0.1:9"))
        let transport = URLSessionHarnessStreamTransport(baseURL: baseURL, token: "fixture")

        do {
            try await transport.send(.open(streamID: "s1", endpoint: HarnessWireEndpoint.events, args: nil))
            XCTFail("未连接时发送必须抛错")
        } catch {
            XCTAssertEqual(error as? HarnessTransportError, .notConnected)
        }
    }

    // MARK: - 支撑

    private func receiveFrame(
        from transport: URLSessionHarnessStreamTransport,
        timeout: TimeInterval = 5
    ) async throws -> HarnessCarrierFrame? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let frame = try await transport.receive() { return frame }
        }
        throw HarnessTransportError.timedOut
    }

    private func waitFor(
        _ condition: @MainActor () -> Bool,
        iterations: Int = 200
    ) async throws {
        for _ in 0..<iterations {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
        throw HarnessTransportError.timedOut
    }
}

// MARK: - 读取基线的建立与取消

/// 冷打开会话时历史读取需要"本次 follow 的 snapshot 游标"。
///
/// Store 的顺序是"先读历史、再连事件"，所以基线必须由**读取方主动建立**。
/// 只被动等待会形成互相等待：历史等连接、连接等历史返回——用户看到的是
/// 一个永远转圈的长会话。
@MainActor
final class HarnessSnapshotBaselineTests: XCTestCase {

    /// 基线入口必须在没有任何页面连接时**自己**建立观察并返回。
    ///
    /// 这一条在旧实现上会一直挂起：它只登记等待者，而建立连接要等历史先返回。
    func testBaselineIsEstablishedWithoutAnyPreexistingConnection() async throws {
        let stream = FakeHarnessStreamTransport()
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: FakeHarnessRPCTransport(),
            stream: stream
        )

        // 全程没有任何页面调用 connect(sessionID:)。
        let cursorTask = Task { await api.awaitSnapshotBaseline(
            for: "h00-session-0001",
            timeout: .seconds(5)
        ) }

        // 基线入口应当自己把 follow 建起来，我们按真实顺序推 opening snapshot。
        let followID = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.sessionFollow,
            stream: stream
        )
        stream.push(carrierValue(
            streamID: followID,
            value: snapshotValue(sessionID: "h00-session-0001", cursor: 42)
        ))

        let baseline = await cursorTask.value
        XCTAssertEqual(baseline?.cursor, 42, "基线入口必须主动建立观察并返回本次 snapshot 的游标")
        await api.shutdownForHostSwitch()
    }

    /// 首屏刷新必须等待新的 opening snapshot，不能复用上一次页面留下的 cursor。
    func testAuthoritativeRefreshWaitsForNewSnapshotContext() async throws {
        let stream = FakeHarnessStreamTransport()
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787", token: "fixture",
            rpc: FakeHarnessRPCTransport(), stream: stream
        )
        let sessionID = "h00-session-refresh"

        let firstTask = Task { await api.awaitSnapshotBaseline(for: sessionID) }
        let firstFollow = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.sessionFollow, stream: stream
        )
        stream.push(carrierValue(
            streamID: firstFollow,
            value: snapshotValue(sessionID: sessionID, cursor: 10)
        ))
        let first = await firstTask.value

        let frameIndex = stream.sentFrames.count
        let refreshTask = Task { await api.awaitSnapshotBaseline(for: sessionID) }
        let refreshFollow = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.sessionFollow, stream: stream, after: frameIndex
        )
        stream.push(carrierValue(
            streamID: refreshFollow,
            value: snapshotValue(sessionID: sessionID, cursor: 20)
        ))
        let refreshed = await refreshTask.value

        XCTAssertEqual(first?.cursor, 10)
        XCTAssertEqual(refreshed?.cursor, 20)
        XCTAssertTrue((refreshed?.contextID ?? 0) > (first?.contextID ?? 0))
        await api.shutdownForHostSwitch()
    }

    /// 两个页面的局部 generation 都会从 1 开始；全局上下文必须按观察开始顺序判断。
    func testLateSnapshotFromOlderPageCannotReplaceNewerBaseline() async throws {
        let stream = FakeHarnessStreamTransport()
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787", token: "fixture",
            rpc: FakeHarnessRPCTransport(), stream: stream
        )
        let sessionID = "h00-session-pages"
        // 权威 factory 是私有实现；通过真实历史预热入口取得各自的全局读取上下文。
        let olderTask = Task { await api.awaitSnapshotBaseline(for: sessionID) }
        let olderFollow = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.sessionFollow, stream: stream
        )
        stream.push(carrierValue(
            streamID: olderFollow,
            value: snapshotValue(sessionID: sessionID, cursor: 10)
        ))
        let olderBaseline = await olderTask.value
        let olderContextID = try XCTUnwrap(olderBaseline?.contextID)

        let frameIndex = stream.sentFrames.count
        let newerTask = Task { await api.awaitSnapshotBaseline(for: sessionID) }
        let newerFollow = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.sessionFollow, stream: stream, after: frameIndex
        )
        stream.push(carrierValue(
            streamID: newerFollow,
            value: snapshotValue(sessionID: sessionID, cursor: 90)
        ))
        let newerBaseline = await newerTask.value
        XCTAssertEqual(newerBaseline?.cursor, 90)
        XCTAssertGreaterThan(try XCTUnwrap(newerBaseline?.contextID), olderContextID)
        // 模拟退役观察在新快照之后才送达的报告，验证实际 API 回调入口拒绝旧上下文。
        api.rememberSnapshotCursor(10, for: sessionID, contextID: olderContextID)
        let baseline = await api.awaitSnapshotBaseline(
            for: sessionID, requiringNewSnapshot: false, timeout: .seconds(1)
        )

        XCTAssertEqual(baseline?.cursor, 90, "迟到的旧页面不得回滚权威读取边界")
        await api.shutdownForHostSwitch()
    }

    /// 分页继续使用首屏上下文；刷新产生新上下文后，旧页游标必须显式作废。
    func testPaginationReusesContextAndRejectsCursorAfterRefresh() async throws {
        let rpc = FakeHarnessRPCTransport()
        let pageValue = historyPageValue(seq: 8, hasMore: true)
        rpc.handler = { request in
            guard request.method == HarnessWireMethod.sessionPage else {
                return .failure(.rejected(status: 400, message: "unexpected method"))
            }
            return .success(pageValue)
        }
        let stream = FakeHarnessStreamTransport()
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787", token: "fixture", rpc: rpc, stream: stream
        )
        let sessionID = "h00-session-pagination"

        let firstTask = Task {
            try await api.messagesPage(sessionID: sessionID, before: nil, limit: 20, loadMode: .full)
        }
        let firstFollow = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.sessionFollow, stream: stream
        )
        stream.push(carrierValue(
            streamID: firstFollow,
            value: snapshotValue(sessionID: sessionID, cursor: 20)
        ))
        let firstPage = try await firstTask.value
        XCTAssertTrue(firstPage.resetsPaginationContext)
        let oldCursor = try XCTUnwrap(firstPage.previousCursor)
        let followCount = stream.sentFrames.filter {
            if case .open(_, let endpoint, _) = $0,
               endpoint == HarnessWireEndpoint.sessionFollow { return true }
            return false
        }.count

        let olderPage = try await api.messagesPage(
            sessionID: sessionID, before: oldCursor, limit: 20, loadMode: .full
        )
        XCTAssertFalse(olderPage.resetsPaginationContext)
        XCTAssertEqual(stream.sentFrames.filter {
            if case .open(_, let endpoint, _) = $0,
               endpoint == HarnessWireEndpoint.sessionFollow { return true }
            return false
        }.count, followCount, "同一快照补页不得另开权威刷新")

        let frameIndex = stream.sentFrames.count
        let refreshTask = Task {
            try await api.messagesPage(sessionID: sessionID, before: nil, limit: 20, loadMode: .full)
        }
        let refreshFollow = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.sessionFollow, stream: stream, after: frameIndex
        )
        stream.push(carrierValue(
            streamID: refreshFollow,
            value: snapshotValue(sessionID: sessionID, cursor: 30)
        ))
        let refreshedPage = try await refreshTask.value
        XCTAssertTrue(refreshedPage.resetsPaginationContext)

        do {
            _ = try await api.messagesPage(
                sessionID: sessionID, before: oldCursor, limit: 20, loadMode: .full
            )
            XCTFail("刷新后的旧游标必须被拒绝")
        } catch let error as HarnessTransportError {
            guard case .continuityLost = error else {
                return XCTFail("应为 continuityLost，实际 \(error)")
            }
        }
        await api.shutdownForHostSwitch()
    }

    func testStoreKeepsLoadedNativeHistoryAndCanPageAfterAuthoritativeRefresh() async throws {
        try await assertStoreCanPageAfterNativeRefresh(failRefresh: false)
    }

    func testStoreRecoversCursorOnceAfterNativeRefreshChangesBaselineButFails() async throws {
        try await assertStoreCanPageAfterNativeRefresh(failRefresh: true)
    }

    private func assertStoreCanPageAfterNativeRefresh(failRefresh: Bool) async throws {
        let rpc = FakeHarnessRPCTransport()
        var requests: [(through: Int, before: Int?)] = []
        rpc.handler = { request in
            guard request.method == HarnessWireMethod.sessionPage,
                  let value = request.args?["request"],
                  let through = value["throughSeq"]?.intValue else {
                return .failure(.rejected(status: 400, message: "unexpected method"))
            }
            let before = value["beforeSeq"]?.intValue
            requests.append((through, before))
            if failRefresh && through == 30 {
                return .failure(.rejected(status: 500, message: "refresh failed"))
            }
            let seq = before == nil ? through - 2 : (through == 20 ? 8 : 4)
            return .success(self.historyPageValue(seq: seq, hasMore: seq != 4))
        }
        let stream = FakeHarnessStreamTransport()
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787", token: "fixture", rpc: rpc, stream: stream
        )
        let bundle = AppServerRuntimeBundle(
            endpoint: "http://127.0.0.1:8787", token: "fixture", harnessFactory: { _, _ in api }
        )
        let client = CodexAppServerRuntimeRoutingSessionAPIClient(bundle: bundle)
        let project = AgentProject(id: "native-history", name: "Native", path: "/tmp/native-history")
        let session = AgentSession(
            id: "native-history-thread", projectID: project.id, project: project.name, dir: project.path,
            title: "Native history", status: "history", source: "deepseek", resumeID: nil,
            createdAt: nil, updatedAt: nil
        )
        bundle.routes.remember(session)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
            logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.sessions = [session]
        _ = store.commitSelection(projectID: project.id, sessionID: session.id, reason: .userOpen)
        let first = Task { await store.loadHistory(for: session) }
        let firstFollow = try await waitForOpenStream(endpoint: HarnessWireEndpoint.sessionFollow, stream: stream)
        stream.push(carrierValue(streamID: firstFollow, value: snapshotValue(sessionID: session.id, cursor: 20)))
        let firstLoaded = await first.value
        XCTAssertTrue(firstLoaded)
        await store.loadEarlierHistory(sessionID: session.id)
        XCTAssertEqual(store.conversationStore.messages(for: session.id).count, 2)
        let loadedIDs = Set(store.conversationStore.messages(for: session.id).map(\.id))
        let oldCursor = store.historyPreviousCursorBySessionID[session.id]

        let refreshFrameIndex = stream.sentFrames.count
        let refresh = Task { await store.loadHistory(for: session, force: true) }
        let refreshFollow = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.sessionFollow, stream: stream, after: refreshFrameIndex
        )
        stream.push(carrierValue(streamID: refreshFollow, value: snapshotValue(sessionID: session.id, cursor: 30)))
        let refreshed = await refresh.value
        XCTAssertEqual(refreshed, !failRefresh)

        if failRefresh {
            let recoveryFrameIndex = stream.sentFrames.count
            let recovery = Task { await store.loadEarlierHistory(sessionID: session.id) }
            let recoveryFollow = try await waitForOpenStream(
                endpoint: HarnessWireEndpoint.sessionFollow, stream: stream, after: recoveryFrameIndex
            )
            stream.push(carrierValue(streamID: recoveryFollow, value: snapshotValue(sessionID: session.id, cursor: 40)))
            await recovery.value
            XCTAssertEqual(requests.count, 4, "一次失效只恢复首屏，不自动递归翻页")
        }

        XCTAssertNotEqual(store.historyPreviousCursorBySessionID[session.id], oldCursor)
        XCTAssertTrue(loadedIDs.isSubset(of: Set(store.conversationStore.messages(for: session.id).map(\.id))))
        XCTAssertTrue(store.canLoadEarlierHistory(sessionID: session.id))
        await store.loadEarlierHistory(sessionID: session.id)
        XCTAssertEqual(requests.last?.through, failRefresh ? 40 : 30)
        XCTAssertEqual(requests.last?.before, failRefresh ? 38 : 28)
        XCTAssertEqual(store.conversationStore.messages(for: session.id).count, 4)
        XCTAssertFalse(store.canLoadEarlierHistory(sessionID: session.id))
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(store.isShowingHistoryLoading(sessionID: session.id))
        await api.shutdownForHostSwitch()
    }

    /// 拿不到基线时必须在超时后**真的返回** nil，不能挂起调用方。
    ///
    /// 旧的实现把续体清理写在任务组外，而任务组退出前要等全部子任务——
    /// 超时子任务返回后仍会等挂起的续体，清理永远到不了，调用方被无限挂起。
    func testBaselineTimeoutActuallyReturns() async throws {
        // 上游从不推 snapshot：基线永远不会就绪。
        let stream = FakeHarnessStreamTransport()
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: FakeHarnessRPCTransport(),
            stream: stream
        )

        let started = Date()
        let cursor = await api.awaitSnapshotBaseline(for: "never", timeout: .milliseconds(300))
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertNil(cursor, "拿不到基线必须返回 nil，让调用方显式处理")
        XCTAssertLessThan(elapsed, 3, "超时必须真的退出，而不是一直挂起")
        await api.shutdownForHostSwitch()
    }

    /// 取消等待必须立刻退出，不占用调用方。
    func testBaselineWaitIsCancellable() async throws {
        let stream = FakeHarnessStreamTransport()
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            rpc: FakeHarnessRPCTransport(),
            stream: stream
        )

        let task = Task { await api.awaitSnapshotBaseline(for: "never", timeout: .seconds(30)) }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()

        let started = Date()
        _ = await task.value
        XCTAssertLessThan(
            Date().timeIntervalSince(started), 3,
            "取消后必须立即返回"
        )
        for _ in 0..<100 where !stream.sentFrames.contains(where: { frame in
                if case .cancel = frame { return true }
                return false
            }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(
            stream.sentFrames.contains { frame in
                if case .cancel = frame { return true }
                return false
            },
            "历史预热取消必须主动退订 follow，不能泄漏全局会话名额"
        )
        await api.shutdownForHostSwitch()
    }

    /// 快速切页会连续取消历史预热；每一条 follow 都必须各自主动退订一次。
    func testRapidHistoryWarmupsCancelEveryFollow() async throws {
        let stream = FakeHarnessStreamTransport()
        let api = HarnessSessionAPIClient(
            endpoint: "http://127.0.0.1:8787", token: "fixture",
            rpc: FakeHarnessRPCTransport(), stream: stream
        )
        var opened: [String] = []

        for index in 0..<3 {
            let frameIndex = stream.sentFrames.count
            let task = Task {
                await api.awaitSnapshotBaseline(
                    for: "h00-rapid-\(index)", timeout: .seconds(30)
                )
            }
            let followID = try await waitForOpenStream(
                endpoint: HarnessWireEndpoint.sessionFollow,
                stream: stream,
                after: frameIndex
            )
            opened.append(followID)
            task.cancel()
            _ = await task.value
            try await waitFor {
                stream.sentFrames.contains {
                    if case .cancel(let streamID) = $0 { return streamID == followID }
                    return false
                }
            }
        }

        let cancelled = stream.sentFrames.compactMap { frame -> String? in
            if case .cancel(let streamID) = frame { return streamID }
            return nil
        }
        XCTAssertEqual(Set(cancelled).intersection(opened).count, opened.count)
        XCTAssertEqual(opened.count, 3, "前置条件：确实快速预热了三个不同页面")
        await api.shutdownForHostSwitch()
    }

    // MARK: - 事件驱动 follow 与离主线程解码（PR-2b）

    /// `session/follow` 在等待 opening snapshot 与静息等待增量帧期间必须零轮询唤醒
    /// （`follow_next` 与 `follow_batch` 均归零），并严格按 FIFO 顺序交付事件。
    func testFollowEventDrivenEmitsZeroPollWakeupsAndPreservesFIFOOrder() async throws {
        let previousCounters = WorkspaceSwipeSignpost.isCountersEnabled
        WorkspaceSwipeSignpost.setCountersEnabled(true)
        WorkspaceSwipeSignpost.resetCounters()
        defer {
            WorkspaceSwipeSignpost.setCountersEnabled(previousCounters)
            WorkspaceSwipeSignpost.resetCounters()
        }

        let stream = FakeHarnessStreamTransport()
        let runtime = makeFollowRuntime(stream: stream)
        let sessionID = "h-pr2b-fifo"
        let client = makeFollowClient(sessionID: sessionID, runtime: runtime)
        var userTexts: [String] = []
        var completedAssistants: [String] = []
        client.onEvent = { event in
            if case .messageCompleted(let message, _) = event {
                if message.role == .user {
                    userTexts.append(message.content)
                } else if message.role == .assistant {
                    completedAssistants.append(message.content)
                }
            }
        }

        client.connect(sessionID: sessionID)
        let followID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.sessionFollow, stream: stream)
        try await waitForRuntime { await runtime.pendingWaiterCount(streamID: followID) == 1 }

        // 等待 opening snapshot 静息 80ms：follow_next 唤醒计数必须为 0。
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(
            WorkspaceSwipeSignpost.snapshot().harnessWakeupFollowNextCount,
            0,
            "等待 opening snapshot 期间 harness_poll_wakeup(stream=follow_next) 必须归零"
        )

        stream.push(carrierValue(
            streamID: followID,
            value: snapshotValue(sessionID: sessionID, cursor: 5)
        ))
        try await waitFor { client.journal?.snapshotCursor == 5 }
        try await waitForRuntime { await runtime.pendingWaiterCount(streamID: followID) == 1 }

        // 已连上后静息 120ms：follow_batch 唤醒计数必须为 0。
        try? await Task.sleep(for: .milliseconds(120))
        let idleSnapshot = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(idleSnapshot.harnessWakeupFollowNextCount, 0)
        XCTAssertEqual(
            idleSnapshot.harnessWakeupFollowBatchCount,
            0,
            "follow 静息期间 harness_poll_wakeup(stream=follow_batch) 必须归零"
        )

        // 按序推送 3 条 durable 用户消息与一组 assistant-stream（start -> 2 chunk -> end）。
        for (offset, text) in ["first", "second", "third"].enumerated() {
            let seq = 6 + offset
            stream.push(carrierValue(streamID: followID, value: .object([
                "type": .string(HarnessWireFrame.durableEvent),
                "event": .object([
                    "type": .string(HarnessWireEventType.userMessage),
                    "seq": .number(Double(seq)),
                    "data": .object([
                        "source": .object(["kind": .string("user")]),
                        "content": .array([.object([
                            "type": .string("text"),
                            "text": .string(text),
                        ])]),
                    ]),
                ]),
            ])))
        }
        stream.push(carrierValue(streamID: followID, value: .object([
            "type": .string(HarnessWireFrame.assistantStream),
            "frame": .object([
                "type": .string(HarnessWireAssistantFrame.start),
                "revision": .number(1),
                "attemptId": .string("att-pr2b-1"),
                "turn": .number(1),
                "step": .number(1),
                "startedAfterSeq": .number(8),
            ]),
        ])))
        stream.push(carrierValue(streamID: followID, value: .object([
            "type": .string(HarnessWireFrame.assistantStream),
            "frame": .object([
                "type": .string(HarnessWireAssistantFrame.chunk),
                "revision": .number(2),
                "index": .number(0),
                "attemptId": .string("att-pr2b-1"),
                "chunk": .object([
                    "type": .string(HarnessWireChunkType.textDelta),
                    "index": .number(0),
                    "text": .string("Hello "),
                ]),
            ]),
        ])))
        stream.push(carrierValue(streamID: followID, value: .object([
            "type": .string(HarnessWireFrame.assistantStream),
            "frame": .object([
                "type": .string(HarnessWireAssistantFrame.chunk),
                "revision": .number(3),
                "index": .number(1),
                "attemptId": .string("att-pr2b-1"),
                "chunk": .object([
                    "type": .string(HarnessWireChunkType.textDelta),
                    "index": .number(0),
                    "text": .string("world"),
                ]),
            ]),
        ])))
        stream.push(carrierValue(streamID: followID, value: .object([
            "type": .string(HarnessWireFrame.assistantStream),
            "frame": .object([
                "type": .string(HarnessWireAssistantFrame.end),
                "revision": .number(4),
                "attemptId": .string("att-pr2b-1"),
                "outcome": .object([
                    "kind": .string("committed"),
                    "eventType": .string(HarnessWireSettlement.assistantMessage),
                    "seq": .number(9),
                ]),
            ]),
        ])))

        try await waitFor { userTexts.count == 3 && completedAssistants.count == 1 }
        XCTAssertEqual(userTexts, ["first", "second", "third"], "事件驱动批量消费必须严格保持 FIFO 顺序")
        XCTAssertEqual(completedAssistants, ["Hello world"])
        let finalSnapshot = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(finalSnapshot.harnessWakeupFollowNextCount, 0)
        XCTAssertEqual(finalSnapshot.harnessWakeupFollowBatchCount, 0)

        client.disconnect()
        try await waitForRuntime { await runtime.totalPendingWaiterCount() == 0 }
        await runtime.shutdown()
    }

    /// opening snapshot、durable event 与 assistant-stream 解码必须实际脱离主线程执行，
    /// 且 `HarnessJSONValueDecoder` 直接解码结果与标准 JSON 编解码语义完全一致。
    func testFollowDecodingRunsOffMainActorAndMatchesJSONDecoderFidelity() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeFollowRuntime(stream: stream)
        let lock = NSLock()
        var mainThreadFlags: [Bool] = []
        let decoder = HarnessFrameDecoder(onDecodeInvocation: {
            let isMain = Thread.isMainThread
            lock.withLock { mainThreadFlags.append(isMain) }
        })
        let sessionID = "h-pr2b-offmain"
        let client = makeFollowClient(sessionID: sessionID, runtime: runtime, frameDecoder: decoder)
        var receivedDeltaTexts: [String] = []
        client.onEvent = { event in
            if case .assistantDelta(let delta, _) = event {
                receivedDeltaTexts.append(delta.text)
            }
        }

        let complexSnapshot: HarnessJSONValue = .object([
            "type": .string(HarnessWireFrame.snapshot),
            "header": .object([
                "version": .number(1),
                "id": .string(sessionID),
                "createdAt": .number(1_700_000_000),
                "cwd": .string("/tmp/pr2b"),
                "isSeeded": .bool(false),
                "agentPreset": .string("default"),
            ]),
            "cursor": .number(12),
            "records": .array([
                .object([
                    "type": .string("event"),
                    "event": .object([
                        "type": .string(HarnessWireEventType.userMessage),
                        "seq": .number(12),
                        "time": .number(1_700_000_001),
                        "data": .object([
                            "source": .object(["kind": .string("user")]),
                            "content": .array([.object([
                                "type": .string("text"),
                                "text": .string("baseline prompt"),
                            ])]),
                        ]),
                    ]),
                ]),
            ]),
            "hasMore": .bool(true),
            "projections": .object(["custom": .string("kept")]),
            "assistantStream": .object([
                "revision": .number(2),
                "activeAttempt": .object([
                    "attemptId": .string("att-baseline"),
                    "startedAfterSeq": .number(12),
                    "turn": .number(1),
                    "step": .number(1),
                    "nextIndex": .number(2),
                    "stream": .array([
                        .object([
                            "type": .string("text-chunks"),
                            "time0": .number(100),
                            "index": .number(0),
                            "dt": .array([.number(5)]),
                            "texts": .array([.string("Hi "), .string("there")]),
                        ]),
                    ]),
                ]),
            ]),
        ])

        // 1. 直接对比 HarnessJSONValueDecoder 与参考 JSONDecoder 的精确一致性。
        let directSnapshot = try HarnessJSONValueDecoder.decode(
            HarnessSnapshot.self,
            from: complexSnapshot,
            label: "opening snapshot"
        )
        let referenceSnapshot = try JSONDecoder().decode(
            HarnessSnapshot.self,
            from: JSONEncoder().encode(complexSnapshot)
        )
        XCTAssertEqual(directSnapshot, referenceSnapshot, "直接解码结果必须与 JSONDecoder 完全一致")

        // 2. 验证非法整数字段（小数）被显式拒绝为 malformedResponse。
        let invalidCursor: HarnessJSONValue = .object(["cursor": .number(12.5)])
        XCTAssertThrowsError(
            try HarnessJSONValueDecoder.decode(HarnessSnapshot.self, from: invalidCursor, label: "opening snapshot")
        ) { error in
            guard case HarnessTransportError.malformedResponse = error else {
                return XCTFail("非整数 cursor 应抛出 malformedResponse，实际 \(error)")
            }
        }

        // 3. 端到端验证 opening snapshot + live chunk 解码全部在非主线程执行。
        client.connect(sessionID: sessionID)
        let followID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.sessionFollow, stream: stream)
        stream.push(carrierValue(streamID: followID, value: complexSnapshot))
        try await waitFor { client.journal?.snapshotCursor == 12 }

        stream.push(carrierValue(streamID: followID, value: .object([
            "type": .string(HarnessWireFrame.assistantStream),
            "frame": .object([
                "type": .string(HarnessWireAssistantFrame.chunk),
                "revision": .number(3),
                "index": .number(2),
                "attemptId": .string("att-baseline"),
                "chunk": .object([
                    "type": .string(HarnessWireChunkType.textDelta),
                    "index": .number(0),
                    "text": .string("!"),
                ]),
            ]),
        ])))
        try await waitFor { receivedDeltaTexts.contains("!") }

        let recorded = lock.withLock { mainThreadFlags }
        XCTAssertGreaterThanOrEqual(recorded.count, 2, "snapshot 与后续 live 帧均须经后台解码器")
        XCTAssertTrue(
            recorded.allSatisfy { !$0 },
            "follow 帧解码必须实际脱离主线程，实际 mainThreadFlags=\(recorded)"
        )

        client.disconnect()
        await runtime.shutdown()
    }

    /// 本地缓冲发生慢消费者丢帧时，follow 客户端必须触发 `continuityLost`、退订旧流并重开新 follow。
    func testFollowSlowConsumerOverflowTriggersContinuityLostAndReopensFollow() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeFollowRuntime(stream: stream, bufferCapacity: 2)
        let sessionID = "h-pr2b-overflow"
        let client = makeFollowClient(sessionID: sessionID, runtime: runtime)

        var firstFollowID = ""
        var connectedCount = 0
        var overflowInjected = false
        client.onStatus = { status in
            guard case .connected = status else { return }
            connectedCount += 1
            if connectedCount == 1, !overflowInjected {
                overflowInjected = true
                for seq in 11...16 {
                    stream.push(self.carrierValue(streamID: firstFollowID, value: .object([
                        "type": .string(HarnessWireFrame.durableEvent),
                        "event": .object([
                            "type": .string(HarnessWireEventType.userMessage),
                            "seq": .number(Double(seq)),
                            "data": .object([
                                "source": .object(["kind": .string("user")]),
                                "content": .array([.object([
                                    "type": .string("text"),
                                    "text": .string("msg-\(seq)"),
                                ])]),
                            ]),
                        ]),
                    ])))
                }
                let gate = DispatchSemaphore(value: 0)
                let targetID = firstFollowID
                Task.detached {
                    for _ in 0..<400 {
                        if await runtime.droppedFrameCount(streamID: targetID) > 0 {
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

        client.connect(sessionID: sessionID)
        firstFollowID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.sessionFollow, stream: stream)
        let framesBeforeOverflow = stream.sentFrames.count
        stream.push(carrierValue(
            streamID: firstFollowID,
            value: snapshotValue(sessionID: sessionID, cursor: 10)
        ))

        let secondFollowID = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.sessionFollow,
            stream: stream,
            after: framesBeforeOverflow
        )
        XCTAssertNotEqual(firstFollowID, secondFollowID)
        XCTAssertTrue(stream.sentFrames.contains { frame in
            if case .cancel(let streamID) = frame { return streamID == firstFollowID }
            return false
        }, "continuityLost 恢复前必须退订旧 follow")

        stream.push(carrierValue(
            streamID: secondFollowID,
            value: snapshotValue(sessionID: sessionID, cursor: 25)
        ))
        try await waitFor { client.journal?.snapshotCursor == 25 && connectedCount >= 2 }
        XCTAssertEqual(client.journal?.snapshotCursor, 25)

        client.disconnect()
        await runtime.shutdown()
    }

    /// 切换会话（旧 lease 失效）与主动 disconnect 必须取消旧等待者、不污染新会话且不残留续体。
    func testFollowLeaseSwitchAndDisconnectInterceptStaleFramesAndCleanUpWaiters() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeFollowRuntime(stream: stream)
        let client = makeFollowClient(sessionID: "h-pr2b-session-a", runtime: runtime)
        var events: [AgentEvent] = []
        client.onEvent = { events.append($0) }

        client.connect(sessionID: "h-pr2b-session-a")
        let followA = try await waitForOpenStream(endpoint: HarnessWireEndpoint.sessionFollow, stream: stream)
        stream.push(carrierValue(
            streamID: followA,
            value: snapshotValue(sessionID: "h-pr2b-session-a", cursor: 5)
        ))
        try await waitFor { client.journal?.snapshotCursor == 5 }
        try await waitForRuntime { await runtime.pendingWaiterCount(streamID: followA) == 1 }

        // 切到会话 B：旧 lease 立即作废。
        let framesBeforeSwitch = stream.sentFrames.count
        client.connect(sessionID: "h-pr2b-session-b")
        let followB = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.sessionFollow,
            stream: stream,
            after: framesBeforeSwitch
        )
        // 向旧 followA 推送迟到帧，绝不能污染会话 B。
        stream.push(carrierValue(streamID: followA, value: .object([
            "type": .string(HarnessWireFrame.durableEvent),
            "event": .object([
                "type": .string(HarnessWireEventType.userMessage),
                "seq": .number(99),
                "data": .object([
                    "source": .object(["kind": .string("user")]),
                    "content": .array([.object([
                        "type": .string("text"),
                        "text": .string("stale-session-a-payload"),
                    ])]),
                ]),
            ]),
        ])))
        stream.push(carrierValue(
            streamID: followB,
            value: snapshotValue(sessionID: "h-pr2b-session-b", cursor: 9)
        ))
        try await waitFor { client.journal?.snapshotCursor == 9 }
        try await waitForRuntime { await runtime.pendingWaiterCount(streamID: followB) == 1 }

        XCTAssertFalse(events.contains { event in
            guard case .messageCompleted(let message, _) = event else { return false }
            return message.content == "stale-session-a-payload"
        }, "旧 lease 的迟到帧不得污染新会话")

        // 主动断开：必须退订 followB 且所有挂起等待者归零。
        client.disconnect()
        try await waitFor {
            stream.sentFrames.contains { frame in
                if case .cancel(let streamID) = frame { return streamID == followB }
                return false
            }
        }
        try await waitForRuntime { await runtime.totalPendingWaiterCount() == 0 }
        await runtime.shutdown()
    }

    /// 传输层断连（EOF）必须立即唤醒事件驱动中的 follow 消费者并重连至新代次。
    func testFollowTransportEOFWakesWaiterAndReconnects() async throws {
        let stream = FakeHarnessStreamTransport()
        let runtime = makeFollowRuntime(stream: stream)
        let sessionID = "h-pr2b-eof"
        let client = makeFollowClient(sessionID: sessionID, runtime: runtime)
        var connectedCount = 0
        client.onStatus = { status in
            if case .connected = status { connectedCount += 1 }
        }

        client.connect(sessionID: sessionID)
        let firstFollowID = try await waitForOpenStream(endpoint: HarnessWireEndpoint.sessionFollow, stream: stream)
        stream.push(carrierValue(
            streamID: firstFollowID,
            value: snapshotValue(sessionID: sessionID, cursor: 7)
        ))
        try await waitFor { connectedCount == 1 }
        try await waitForRuntime { await runtime.pendingWaiterCount(streamID: firstFollowID) == 1 }

        let framesBeforeEOF = stream.sentFrames.count
        stream.releasePendingWaiters()

        let secondFollowID = try await waitForOpenStream(
            endpoint: HarnessWireEndpoint.sessionFollow,
            stream: stream,
            after: framesBeforeEOF
        )
        XCTAssertNotEqual(firstFollowID, secondFollowID)
        XCTAssertGreaterThanOrEqual(stream.connectCount, 2)

        stream.push(carrierValue(
            streamID: secondFollowID,
            value: snapshotValue(sessionID: sessionID, cursor: 14)
        ))
        try await waitFor { connectedCount == 2 && client.journal?.snapshotCursor == 14 }
        XCTAssertEqual(client.journal?.snapshotCursor, 14)

        client.disconnect()
        await runtime.shutdown()
    }

    private func makeFollowRuntime(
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

    private func makeFollowClient(
        sessionID: SessionID,
        runtime: HarnessSessionRuntime,
        frameDecoder: HarnessFrameDecoder = HarnessFrameDecoder()
    ) -> HarnessSessionWebSocketClient {
        HarnessSessionWebSocketClient(
            endpoint: "http://127.0.0.1:8787",
            token: "fixture",
            sessionID: sessionID,
            submission: HarnessSubmissionController(sendPrompt: { _, _, _ in }, sendCancel: { _ in }),
            runtime: runtime,
            interactionStore: HarnessInteractionStore(),
            recovery: HarnessRecoveryCoordinator(random: { 0 }, sleep: { _ in }),
            frameDecoder: frameDecoder
        )
    }

    private func waitForRuntime(
        _ condition: @escaping () async -> Bool,
        iterations: Int = 200
    ) async throws {
        for _ in 0..<iterations {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        throw HarnessTransportError.timedOut
    }

    // MARK: - 支撑

    private func waitForOpenStream(
        endpoint: String,
        stream: FakeHarnessStreamTransport,
        after frameIndex: Int = 0
    ) async throws -> String {
        for _ in 0..<200 {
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

    private func waitFor(
        _ condition: @MainActor () -> Bool,
        iterations: Int = 200
    ) async throws {
        for _ in 0..<iterations {
            if condition() { return }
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

    private func historyPageValue(seq: Int, hasMore: Bool) -> HarnessJSONValue {
        .object([
            "hasMore": .bool(hasMore),
            "records": .array([.object([
                "type": .string("event"),
                "event": .object([
                    "type": .string(HarnessWireEventType.assistantMessage),
                    "seq": .number(Double(seq)),
                    "data": .object([
                        "message": .object([
                            "id": .string("message-\(seq)"),
                            "role": .string("assistant"),
                            "content": .array([.object([
                                "type": .string("text"), "text": .string("history"),
                            ])]),
                        ]),
                    ]),
                ]),
            ])]),
        ])
    }
}
