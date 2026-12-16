#if DEBUG
import Foundation
import os
import XCTest
@testable import MimiRemote

/// 验证 Codex r9 / r10 观测归因契约（仅观测，不改业务行为）：
/// 1. Codex WebSocket 连接中止先收口时立即结束 RPC interval（不等挂起 `transport.send`）：
///    断连错误本身为明确取消时立即记 `layer=transport` 一次；断连为非取消错误且 `send` 仍在途时，
///    先归零区间、待 `send` 返回或抛错后一次性结合发送结果归因（取消记 `transport`，其余记 `err`）；
///    未进入 `transport.send` 的 pending 不误记 `transport` 取消，不与 `local_wait`/响应/超时重复计数；
/// 2. 「全部」模式下 Harness 底层传输取消不误报 `page_task/scope_change`，单路取消与成功并存记 `.partial`；
///    同 ID 路径迁移、Host 变化与调用被取代均准确归因取消/取代而非误记 `.ok`；
/// 3. 单运行时 `workspaceRuntimeSessionsPage` 尝试结果标签覆盖回写前 Host 租约与请求代次校验。
@MainActor
final class WorkspaceSwipePerfAttributionTests: XCTestCase {
    private var previousHighFrequency = false
    private var previousCounters = false

    override func setUp() {
        super.setUp()
        previousHighFrequency = WorkspaceSwipeSignpost.isHighFrequencyEnabled
        previousCounters = WorkspaceSwipeSignpost.isCountersEnabled
        WorkspaceSwipeSignpost.setHighFrequencyEnabled(true)
        WorkspaceSwipeSignpost.setCountersEnabled(true)
        WorkspaceSwipeSignpost.resetCounters()
    }

    override func tearDown() {
        WorkspaceSwipeSignpost.setEmittedSystemEventObserverForTesting(nil)
        WorkspaceSwipeSignpost.resetCounters()
        WorkspaceSwipeSignpost.setHighFrequencyEnabled(previousHighFrequency)
        WorkspaceSwipeSignpost.setCountersEnabled(previousCounters)
        super.tearDown()
    }

    // MARK: - A. Codex 连接先收口与底层传输取消归因

    func testCodexConnectionAbortedBeforeSendCancellationAttributesTransportOnce() async throws {
        let singleCtx = WorkspaceSwipeSignpost.RPCContext(workspaceID: "ws-attr", runtime: "codex", mode: .single)

        // 1) 接收循环先抛断连错误（failAllPending 先收口），随后 transport.send 抛 URLError.cancelled：
        //    不释放 sendGate 时区间已立即归零且暂不累加结果计数；send 抛取消后计入 layer=transport 一次，
        //    普通 RPC 错误与 local_wait 均为 0，activeIntervalCount 归零。
        do {
            let sendGate = AttributionGate()
            defer { sendGate.release() }
            let transport = ControllableCodexTransport(sendGate: sendGate, sendError: URLError(.cancelled))
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { sendGate.hasEntered }
            transport.failReceive(URLError(.networkConnectionLost))
            do {
                _ = try await sendTask.value
                XCTFail("接收循环断连应使在途请求抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}

            // r10：不释放发送门闩时，activeIntervalCount 必须已立即归零；非取消断连暂不提前记 err。
            XCTAssertFalse(transport.didFinishThreadListSend, "前置条件：transport.send 仍应处于挂起状态")
            let pendingSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(pendingSnap.activeIntervalCount, 0, "连接先收口后不得等 send 返回才归零区间")
            XCTAssertEqual(pendingSnap.intervalBeginCount, pendingSnap.intervalEndCount)
            XCTAssertEqual(pendingSnap.rpcErrorCount, 0)
            XCTAssertEqual(pendingSnap.cancelTransportCount, 0)
            XCTAssertEqual(pendingSnap.rpcTransportCancelledCount, 0)

            sendGate.release()
            try await waitUntil {
                transport.didFinishThreadListSend
                    && WorkspaceSwipeSignpost.snapshot().cancelTransportCount == 1
                    && WorkspaceSwipeSignpost.snapshot().activeIntervalCount == 0
            }
            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.rpcSentCount, 1)
            XCTAssertEqual(snap.cancelTransportCount, 1, "接收循环先收口后 send 抛取消仍须记 transport 一次")
            XCTAssertEqual(snap.cancelTransportSingleCount, 1)
            XCTAssertEqual(snap.rpcTransportCancelledCount, 1)
            XCTAssertEqual(snap.rpcErrorCount, 0, "不得抬高普通 RPC 错误计数")
            XCTAssertEqual(snap.cancelLocalWaitCount, 0)
            XCTAssertEqual(snap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.transportAborted.rawValue], 1)
            XCTAssertEqual(snap.intervalBeginCount, snap.intervalEndCount, "补记结果不得二次结束区间")
            XCTAssertEqual(snap.activeIntervalCount, 0)
            await conn.disconnect()
        }

        // 2) send 已返回（等待响应中），接收循环抛 URLError.cancelled -> 直接归因 transport 取消。
        do {
            let transport = ControllableCodexTransport()
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { transport.didFinishThreadListSend }
            transport.failReceive(URLError(.cancelled))
            do {
                _ = try await sendTask.value
                XCTFail("接收循环取消应抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}

            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.cancelTransportCount, 1)
            XCTAssertEqual(snap.rpcTransportCancelledCount, 1)
            XCTAssertEqual(snap.rpcErrorCount, 0)
            XCTAssertEqual(snap.cancelLocalWaitCount, 0)
            XCTAssertEqual(snap.activeIntervalCount, 0)
            await conn.disconnect()
        }

        // 3) 主动 disconnect() 先触发 failAllPending(.disconnected)，随后 send 抛 CancellationError -> 记 transport 一次。
        do {
            let sendGate = AttributionGate()
            defer { sendGate.release() }
            let transport = ControllableCodexTransport(sendGate: sendGate, sendError: CancellationError())
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { sendGate.hasEntered }
            await conn.disconnect()
            do {
                _ = try await sendTask.value
                XCTFail("主动断连应使在途请求抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}

            XCTAssertFalse(transport.didFinishThreadListSend)
            let pendingSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(pendingSnap.activeIntervalCount, 0, "主动断连先收口后不得等 send 返回才归零区间")
            XCTAssertEqual(pendingSnap.rpcErrorCount, 0)
            XCTAssertEqual(pendingSnap.cancelTransportCount, 0)

            sendGate.release()
            try await waitUntil {
                transport.didFinishThreadListSend
                    && WorkspaceSwipeSignpost.snapshot().cancelTransportCount == 1
                    && WorkspaceSwipeSignpost.snapshot().activeIntervalCount == 0
            }
            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.cancelTransportCount, 1, "主动断连先收口后 send 抛取消应记 transport 一次")
            XCTAssertEqual(snap.rpcTransportCancelledCount, 1)
            XCTAssertEqual(snap.rpcErrorCount, 0)
            XCTAssertEqual(snap.cancelLocalWaitCount, 0)
            XCTAssertEqual(snap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.requestCancelled.rawValue], 1)
            XCTAssertEqual(snap.activeIntervalCount, 0)
        }

        // 4) 主动 disconnect() 先收口，随后 send 抛普通错误 URLError.timedOut -> 记普通错误 1 次、不记 transport。
        do {
            let sendGate = AttributionGate()
            defer { sendGate.release() }
            let transport = ControllableCodexTransport(sendGate: sendGate, sendError: URLError(.timedOut))
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { sendGate.hasEntered }
            await conn.disconnect()
            do {
                _ = try await sendTask.value
                XCTFail("主动断连应抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}

            XCTAssertFalse(transport.didFinishThreadListSend)
            let pendingSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(pendingSnap.activeIntervalCount, 0, "主动断连先收口后不得等 send 返回才归零区间")
            XCTAssertEqual(pendingSnap.rpcErrorCount, 0)
            XCTAssertEqual(pendingSnap.cancelTransportCount, 0)

            sendGate.release()
            try await waitUntil {
                transport.didFinishThreadListSend
                    && WorkspaceSwipeSignpost.snapshot().rpcErrorCount == 1
                    && WorkspaceSwipeSignpost.snapshot().activeIntervalCount == 0
            }
            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.rpcErrorCount, 1)
            XCTAssertEqual(snap.cancelTransportCount, 0)
            XCTAssertEqual(snap.rpcTransportCancelledCount, 0)
            XCTAssertEqual(snap.cancelLocalWaitCount, 0)
            XCTAssertEqual(snap.activeIntervalCount, 0)
        }

        // 5) 响应先于 send 完成收口（.response），随后 send 抛 URLError.cancelled -> 不覆写也不记 transport。
        do {
            let sendGate = AttributionGate()
            defer { sendGate.release() }
            let transport = ControllableCodexTransport(sendGate: sendGate, sendError: URLError(.cancelled))
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { sendGate.hasEntered && transport.lastThreadListRequestID != nil }
            let reqID = try XCTUnwrap(transport.lastThreadListRequestID)
            await conn.ingestTextForTesting(#"{"id":\#(try jsonFragment(for: reqID)),"result":{"data":[],"nextCursor":null}}"#)
            _ = try await sendTask.value

            sendGate.release()
            try await waitUntil { transport.didFinishThreadListSend }
            await conn.disconnect()
            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.cancelTransportCount, 0, "响应已收口后不得再记 transport 取消")
            XCTAssertEqual(snap.rpcTransportCancelledCount, 0)
            XCTAssertEqual(snap.rpcErrorCount, 0)
            XCTAssertEqual(snap.cancelLocalWaitCount, 0)
            XCTAssertEqual(snap.activeIntervalCount, 0)
        }

        // 6) 保留三类既有回归：发送先抛取消、发送先抛普通错误、本地等待先取消后 send 再抛取消。
        do {
            let cancelTransport = ControllableCodexTransport(sendError: URLError(.cancelled))
            let cancelConn = CodexAppServerConnection(transport: cancelTransport, requestTimeout: 2)
            try await connectControllable(cancelConn, transport: cancelTransport)
            WorkspaceSwipeSignpost.resetCounters()
            do {
                _ = try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await cancelConn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
                XCTFail("预期抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}
            let cancelSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(cancelSnap.cancelTransportCount, 1)
            XCTAssertEqual(cancelSnap.rpcErrorCount, 0)
            XCTAssertEqual(cancelSnap.activeIntervalCount, 0)
            await cancelConn.disconnect()

            let errTransport = ControllableCodexTransport(sendError: URLError(.timedOut))
            let errConn = CodexAppServerConnection(transport: errTransport, requestTimeout: 2)
            try await connectControllable(errConn, transport: errTransport)
            WorkspaceSwipeSignpost.resetCounters()
            do {
                _ = try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await errConn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
                XCTFail("预期抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}
            let errSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(errSnap.rpcErrorCount, 1)
            XCTAssertEqual(errSnap.cancelTransportCount, 0)
            XCTAssertEqual(errSnap.activeIntervalCount, 0)
            await errConn.disconnect()

            let localGate = AttributionGate()
            defer { localGate.release() }
            let localTransport = ControllableCodexTransport(sendGate: localGate, sendError: URLError(.cancelled))
            let localConn = CodexAppServerConnection(transport: localTransport, requestTimeout: 2)
            try await connectControllable(localConn, transport: localTransport)
            WorkspaceSwipeSignpost.resetCounters()
            let localTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await localConn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { localGate.hasEntered }
            localTask.cancel()
            do {
                _ = try await localTask.value
                XCTFail("预期抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}
            localGate.release()
            try await waitUntil { localTransport.didFinishThreadListSend }
            await localConn.disconnect()
            let localSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(localSnap.cancelLocalWaitCount, 1)
            XCTAssertEqual(localSnap.rpcLocalWaitCancelledCount, 1)
            XCTAssertEqual(localSnap.cancelTransportCount, 0)
            XCTAssertEqual(localSnap.rpcErrorCount, 0)
            XCTAssertEqual(localSnap.activeIntervalCount, 0)
        }

        // 7) 接收循环先抛明确取消 URLError.cancelled 且 send 仍挂起：
        //    不释放 sendGate 即立即归零区间并记 transport 1 次；随后 send 抛取消不得重复计数。
        do {
            let sendGate = AttributionGate()
            defer { sendGate.release() }
            let transport = ControllableCodexTransport(sendGate: sendGate, sendError: URLError(.cancelled))
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { sendGate.hasEntered }
            transport.failReceive(URLError(.cancelled))
            do {
                _ = try await sendTask.value
                XCTFail("接收循环取消应抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}

            XCTAssertFalse(transport.didFinishThreadListSend)
            let immediateSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(immediateSnap.cancelTransportCount, 1)
            XCTAssertEqual(immediateSnap.rpcTransportCancelledCount, 1)
            XCTAssertEqual(immediateSnap.rpcErrorCount, 0)
            XCTAssertEqual(immediateSnap.activeIntervalCount, 0)

            sendGate.release()
            try await waitUntil { transport.didFinishThreadListSend }
            try await Task.sleep(for: .milliseconds(10))
            await conn.disconnect()
            let afterSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(afterSnap.cancelTransportCount, 1, "已因明确取消断连收口后不得重复记 transport")
            XCTAssertEqual(afterSnap.rpcTransportCancelledCount, 1)
            XCTAssertEqual(afterSnap.rpcErrorCount, 0)
            XCTAssertEqual(afterSnap.activeIntervalCount, 0)
        }

        // 8) 主动 disconnect() 先收口且 send 仍挂起，随后 send 正常返回（未抛错）-> 补记普通错误 1 次、不记 transport。
        do {
            let sendGate = AttributionGate()
            defer { sendGate.release() }
            let transport = ControllableCodexTransport(sendGate: sendGate, sendError: nil)
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { sendGate.hasEntered }
            await conn.disconnect()
            do {
                _ = try await sendTask.value
                XCTFail("主动断连应抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}

            XCTAssertFalse(transport.didFinishThreadListSend)
            let pendingSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(pendingSnap.activeIntervalCount, 0)
            XCTAssertEqual(pendingSnap.rpcErrorCount, 0)
            XCTAssertEqual(pendingSnap.cancelTransportCount, 0)

            sendGate.release()
            try await waitUntil {
                transport.didFinishThreadListSend
                    && WorkspaceSwipeSignpost.snapshot().rpcErrorCount == 1
            }
            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.rpcErrorCount, 1)
            XCTAssertEqual(snap.cancelTransportCount, 0)
            XCTAssertEqual(snap.rpcTransportCancelledCount, 0)
            XCTAssertEqual(snap.intervalBeginCount, snap.intervalEndCount)
            XCTAssertEqual(snap.activeIntervalCount, 0)
        }

        // 9) send 已正常返回（等待响应中），接收循环抛非取消断连 -> 立即记普通错误 1 次、区间归零。
        do {
            let transport = ControllableCodexTransport()
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { transport.didFinishThreadListSend }
            try await Task.sleep(for: .milliseconds(5))
            await conn.setBeforeBeginSendingHookForTesting(nil)
            transport.failReceive(URLError(.networkConnectionLost))
            do {
                _ = try await sendTask.value
                XCTFail("接收循环断连应抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}

            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.rpcErrorCount, 1)
            XCTAssertEqual(snap.cancelTransportCount, 0)
            XCTAssertEqual(snap.rpcTransportCancelledCount, 0)
            XCTAssertEqual(snap.activeIntervalCount, 0)
            await conn.disconnect()
        }
    }

    func testCodexUnstartedPendingAbortDoesNotRecordTransportCancel() async throws {
        let singleCtx = WorkspaceSwipeSignpost.RPCContext(workspaceID: "ws-unsent", runtime: "codex", mode: .single)

        // 1) pending 已注册（.registered）但发送任务尚未调用 beginSendingRequest，接收循环抛 URLError.cancelled：
        //    实发数为 0，不得记 transport 取消，应按 cancelled_before_send 归类且区间为 0。
        do {
            let preSendGate = AttributionGate()
            defer { preSendGate.release() }
            let transport = ControllableCodexTransport()
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            await conn.setBeforeBeginSendingHookForTesting {
                await preSendGate.markEnteredAndWait()
            }
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil(message: "等待发送任务停在 beginSendingRequest 之前超时") { preSendGate.hasEntered }
            transport.failReceive(URLError(.cancelled))
            do {
                _ = try await sendTask.value
                XCTFail("未发送即连接中止应原样抛出 transport 错误")
            } catch CodexAppServerConnectionError.transport {}

            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.rpcSentCount, 0, "未进入 transport.send 时实发数必须为 0")
            XCTAssertEqual(snap.cancelTransportCount, 0, "未发送的 pending 不得记 transport 取消")
            XCTAssertEqual(snap.rpcTransportCancelledCount, 0)
            XCTAssertEqual(snap.rpcErrorCount, 0)
            XCTAssertEqual(snap.cancelPageTaskCount, 0)
            XCTAssertEqual(snap.cancelLocalWaitCount, 1)
            XCTAssertEqual(snap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.cancelledBeforeSend.rawValue], 1)
            XCTAssertEqual(snap.activeIntervalCount, 0)

            preSendGate.release()
            try await Task.sleep(for: .milliseconds(10))
            await conn.setBeforeBeginSendingHookForTesting(nil)
            await conn.disconnect()
            XCTAssertFalse(transport.didFinishThreadListSend, "pending 已被移除，发送任务不得继续调用 transport.send")
            let afterSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(afterSnap.rpcSentCount, 0)
            XCTAssertEqual(afterSnap.cancelTransportCount, 0)
            XCTAssertEqual(afterSnap.cancelLocalWaitCount, 1)
            XCTAssertEqual(afterSnap.activeIntervalCount, 0)
        }

        // 2) 同一未发送窗口接收循环抛普通断连错误 -> 不记 transport，也不虚增 rpcErrorCount。
        do {
            let preSendGate = AttributionGate()
            defer { preSendGate.release() }
            let transport = ControllableCodexTransport()
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            await conn.setBeforeBeginSendingHookForTesting {
                await preSendGate.markEnteredAndWait()
            }
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil(message: "等待发送任务停在 beginSendingRequest 之前超时") { preSendGate.hasEntered }
            transport.failReceive(URLError(.networkConnectionLost))
            do {
                _ = try await sendTask.value
                XCTFail("未发送即连接断连应抛出 transport 错误")
            } catch CodexAppServerConnectionError.transport {}

            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.rpcSentCount, 0)
            XCTAssertEqual(snap.cancelTransportCount, 0)
            XCTAssertEqual(snap.cancelLocalWaitCount, 0)
            XCTAssertEqual(snap.rpcErrorCount, 0)
            XCTAssertEqual(snap.activeIntervalCount, 0)

            preSendGate.release()
            try await Task.sleep(for: .milliseconds(10))
            await conn.setBeforeBeginSendingHookForTesting(nil)
            await conn.disconnect()
            XCTAssertFalse(transport.didFinishThreadListSend)
        }
    }

    func testCodexDeferredOutcomeIgnoredAfterResetCountersAndIdempotent() async throws {
        let singleCtx = WorkspaceSwipeSignpost.RPCContext(workspaceID: "ws-deferred", runtime: "codex", mode: .single)

        // 1) awaitingSendResult 期间执行 resetCounters()，随后 send 抛 URLError.cancelled：
        //    新一轮采样不得收到旧请求的 cancelTransportCount / rpcTransportCancelledCount / rpcErrorCount。
        do {
            let sendGate = AttributionGate()
            let sendHandledGate = AttributionGate()
            defer { sendGate.release() }
            let transport = ControllableCodexTransport(sendGate: sendGate, sendError: URLError(.cancelled))
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            await conn.setOnThreadListSendHandledForTesting { sendHandledGate.release() }
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { sendGate.hasEntered }
            transport.failReceive(URLError(.networkConnectionLost))
            do {
                _ = try await sendTask.value
                XCTFail("接收循环断连应抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}
            let pendingSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(pendingSnap.activeIntervalCount, 0)
            XCTAssertEqual(pendingSnap.cancelTransportCount, 0)
            XCTAssertEqual(pendingSnap.rpcErrorCount, 0)

            WorkspaceSwipeSignpost.resetCounters()
            sendGate.release()
            try await waitUntil(message: "等待 Codex 延迟取消收口处理完成超时") {
                transport.didFinishThreadListSend && sendHandledGate.isReleased
            }
            await conn.disconnect()

            let afterResetSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(afterResetSnap.cancelTransportCount, 0, "跨 resetCounters 后不得补记旧请求 cancelTransportCount")
            XCTAssertEqual(afterResetSnap.cancelTransportSingleCount, 0)
            XCTAssertEqual(afterResetSnap.rpcTransportCancelledCount, 0, "跨 resetCounters 后不得补记旧请求 rpcTransportCancelledCount")
            XCTAssertEqual(afterResetSnap.rpcErrorCount, 0)
            XCTAssertTrue(afterResetSnap.cancelByCause.isEmpty)
            XCTAssertEqual(afterResetSnap.activeIntervalCount, 0)
        }

        // 2) awaitingSendResult 期间执行 resetCounters()，随后 send 抛普通错误 URLError.timedOut -> 新一轮计数保持为 0。
        do {
            let sendGate = AttributionGate()
            let sendHandledGate = AttributionGate()
            defer { sendGate.release() }
            let transport = ControllableCodexTransport(sendGate: sendGate, sendError: URLError(.timedOut))
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            await conn.setOnThreadListSendHandledForTesting { sendHandledGate.release() }
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { sendGate.hasEntered }
            transport.failReceive(URLError(.networkConnectionLost))
            do {
                _ = try await sendTask.value
                XCTFail("接收循环断连应抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}

            WorkspaceSwipeSignpost.resetCounters()
            sendGate.release()
            try await waitUntil(message: "等待 Codex 延迟普通错误收口处理完成超时") {
                transport.didFinishThreadListSend && sendHandledGate.isReleased
            }
            await conn.disconnect()

            let afterResetSnap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(afterResetSnap.cancelTransportCount, 0)
            XCTAssertEqual(afterResetSnap.rpcTransportCancelledCount, 0)
            XCTAssertEqual(afterResetSnap.rpcErrorCount, 0)
            XCTAssertEqual(afterResetSnap.activeIntervalCount, 0)
        }

        // 3) 延迟 err 与延迟取消原子补记幂等，各只记账一次；跨 resetCounters 调用返回 false 且不写入任何计数。
        WorkspaceSwipeSignpost.resetCounters()
        let errToken = WorkspaceSwipeSignpost.beginRPC(method: "thread/list", context: singleCtx)
        WorkspaceSwipeSignpost.endRPCDeferringOutcome(errToken)
        XCTAssertTrue(WorkspaceSwipeSignpost.recordDeferredRPCOutcome(errToken, outcome: .err))
        XCTAssertFalse(WorkspaceSwipeSignpost.recordDeferredRPCOutcome(errToken, outcome: .err))
        let errSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(errSnap.rpcErrorCount, 1)
        XCTAssertEqual(errSnap.intervalBeginCount, errSnap.intervalEndCount)
        XCTAssertEqual(errSnap.activeIntervalCount, 0)

        WorkspaceSwipeSignpost.resetCounters()
        let cancelToken = WorkspaceSwipeSignpost.beginRPC(method: "thread/list", context: singleCtx)
        WorkspaceSwipeSignpost.endRPCDeferringOutcome(cancelToken)
        XCTAssertTrue(WorkspaceSwipeSignpost.recordDeferredTransportCancel(
            token: cancelToken,
            mode: .single,
            workspaceID: "ws-deferred",
            runtime: "codex",
            cause: .transportAborted
        ))
        XCTAssertFalse(WorkspaceSwipeSignpost.recordDeferredTransportCancel(
            token: cancelToken,
            mode: .single,
            workspaceID: "ws-deferred",
            runtime: "codex",
            cause: .transportAborted
        ))
        let cancelSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(cancelSnap.rpcTransportCancelledCount, 1)
        XCTAssertEqual(cancelSnap.cancelTransportCount, 1)
        XCTAssertEqual(cancelSnap.cancelTransportSingleCount, 1)
        XCTAssertEqual(cancelSnap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.transportAborted.rawValue], 1)
        XCTAssertEqual(cancelSnap.rpcErrorCount, 0)
        XCTAssertEqual(cancelSnap.intervalBeginCount, cancelSnap.intervalEndCount)
        XCTAssertEqual(cancelSnap.activeIntervalCount, 0)

        WorkspaceSwipeSignpost.resetCounters()
        let staleToken = WorkspaceSwipeSignpost.beginRPC(method: "thread/list", context: singleCtx)
        WorkspaceSwipeSignpost.endRPCDeferringOutcome(staleToken)
        WorkspaceSwipeSignpost.resetCounters()
        XCTAssertFalse(WorkspaceSwipeSignpost.recordDeferredTransportCancel(
            token: staleToken,
            mode: .single,
            workspaceID: "ws-deferred",
            runtime: "codex",
            cause: .transportAborted
        ))
        let staleSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(staleSnap.rpcTransportCancelledCount, 0)
        XCTAssertEqual(staleSnap.cancelTransportCount, 0)
        XCTAssertTrue(staleSnap.cancelByCause.isEmpty)

        WorkspaceSwipeSignpost.resetCounters()
        let staleErrToken = WorkspaceSwipeSignpost.beginRPC(method: "thread/list", context: singleCtx)
        WorkspaceSwipeSignpost.endRPCDeferringOutcome(staleErrToken)
        WorkspaceSwipeSignpost.resetCounters()
        XCTAssertFalse(WorkspaceSwipeSignpost.recordDeferredRPCOutcome(staleErrToken, outcome: .err))
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().rpcErrorCount, 0)
    }

    func testImmediateTransportCancelIgnoredAfterResetCounters() async throws {
        let singleCtx = WorkspaceSwipeSignpost.RPCContext(workspaceID: "ws-immediate-reset", runtime: "codex", mode: .single)

        // 1) Codex 即时发送取消跨越 resetCounters()：两项计数均不得写入新一轮采样。
        do {
            let sendGate = AttributionGate()
            let sendHandledGate = AttributionGate()
            defer { sendGate.release() }
            let transport = ControllableCodexTransport(sendGate: sendGate, sendError: URLError(.cancelled))
            let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
            try await connectControllable(conn, transport: transport)
            await conn.setOnThreadListSendHandledForTesting { sendHandledGate.release() }
            WorkspaceSwipeSignpost.resetCounters()

            let sendTask = Task {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                    try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
                }
            }
            try await waitUntil { sendGate.hasEntered }
            WorkspaceSwipeSignpost.resetCounters()
            sendGate.release()
            do {
                _ = try await sendTask.value
                XCTFail("发送抛取消应使请求抛 outcomeUnknown")
            } catch CodexAppServerConnectionError.outcomeUnknown {}
            try await waitUntil(message: "等待 Codex 即时取消收口处理完成超时") { sendHandledGate.isReleased }
            await conn.disconnect()

            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.cancelTransportCount, 0, "Codex 即时取消跨 resetCounters 不得留下孤立 cancelTransportCount")
            XCTAssertEqual(snap.cancelTransportSingleCount, 0)
            XCTAssertEqual(snap.rpcTransportCancelledCount, 0)
            XCTAssertTrue(snap.cancelByCause.isEmpty)
            XCTAssertEqual(snap.activeIntervalCount, 0)
        }

        // 2) Harness 传输取消跨越 resetCounters()：两项计数均不得写入新一轮采样。
        do {
            let sessionConfig = URLSessionConfiguration.ephemeral
            sessionConfig.protocolClasses = [ResettingCancellingHarnessURLProtocol.self]
            let urlSession = URLSession(configuration: sessionConfig)
            defer { urlSession.invalidateAndCancel() }
            let harnessTransport = URLSessionHarnessRPCTransport(
                baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:7777")),
                token: "test-token",
                session: urlSession
            )
            let allCtx = WorkspaceSwipeSignpost.RPCContext(
                workspaceID: "ws-harness-reset",
                runtime: "deepseek",
                mode: .all
            )
            WorkspaceSwipeSignpost.resetCounters()
            do {
                _ = try await WorkspaceSwipeSignpost.$rpcContext.withValue(allCtx) {
                    try await harnessTransport.call(HarnessRPCRequest(
                        rpcId: "attr-reset-1",
                        method: HarnessWireMethod.sessionList,
                        args: nil,
                        cwd: "/tmp/ws-harness-reset"
                    ))
                }
                XCTFail("预期 Harness 返回 cancelled")
            } catch HarnessTransportError.cancelled {}

            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.cancelTransportCount, 0, "Harness 取消跨 resetCounters 不得留下孤立 cancelTransportCount")
            XCTAssertEqual(snap.cancelTransportAllCount, 0)
            XCTAssertEqual(snap.rpcTransportCancelledCount, 0)
            XCTAssertTrue(snap.cancelByCause.isEmpty)
            XCTAssertEqual(snap.activeIntervalCount, 0)
        }

        // 3) 同一 token 重复调用 recordTransportCancelEndingRPC + endRPC 保持幂等（只记一次）。
        WorkspaceSwipeSignpost.resetCounters()
        let token = WorkspaceSwipeSignpost.beginRPC(method: "thread/list", context: singleCtx)
        WorkspaceSwipeSignpost.recordTransportCancelEndingRPC(
            token: token,
            mode: .single,
            workspaceID: "ws-immediate-reset",
            runtime: "codex",
            cause: .transportAborted
        )
        WorkspaceSwipeSignpost.recordTransportCancelEndingRPC(
            token: token,
            mode: .single,
            workspaceID: "ws-immediate-reset",
            runtime: "codex",
            cause: .transportAborted
        )
        WorkspaceSwipeSignpost.endRPC(token, outcome: .transportCancelled)
        let snap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(snap.cancelTransportCount, 1)
        XCTAssertEqual(snap.rpcTransportCancelledCount, 1)
        XCTAssertEqual(snap.intervalBeginCount, snap.intervalEndCount)
        XCTAssertEqual(snap.activeIntervalCount, 0)

        // 4) beginRPC 时观测关闭产生 nil token，取消时观测已开启 -> 回退 recordCancel 记录独立传输取消事件。
        WorkspaceSwipeSignpost.resetCounters()
        WorkspaceSwipeSignpost.recordTransportCancelEndingRPC(
            token: nil,
            mode: .single,
            workspaceID: "ws-nil-token",
            runtime: "codex",
            cause: .transportAborted
        )
        let nilTokenSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(nilTokenSnap.cancelTransportCount, 1)
        XCTAssertEqual(nilTokenSnap.cancelTransportSingleCount, 1)
        XCTAssertEqual(nilTokenSnap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.transportAborted.rawValue], 1)
        XCTAssertEqual(nilTokenSnap.rpcTransportCancelledCount, 0)
        XCTAssertEqual(nilTokenSnap.activeIntervalCount, 0)
    }

    /// Issue #1277 P3：延迟取消在旧 token 跨 `resetCounters()` 或空 token 场景下，
    /// 仍须照常发出系统事件（`workspace_session_rpc_final` / `workspace_session_cancel`），
    /// 同时旧 token 不得污染新一轮 DEBUG 计数器（与即时取消解耦逻辑一致）。
    func testDeferredTransportCancelDecouplesSystemEventsFromCounterResetAndHandlesNilToken() async throws {
        let singleCtx = WorkspaceSwipeSignpost.RPCContext(
            workspaceID: "ws-deferred-decouple",
            runtime: "codex",
            mode: .single
        )
        let recordedEvents = OSAllocatedUnfairLock(initialState: [WorkspaceSwipeSignpost.EmittedSystemEventForTesting]())
        WorkspaceSwipeSignpost.setEmittedSystemEventObserverForTesting { event in
            recordedEvents.withLock { $0.append(event) }
        }
        defer { WorkspaceSwipeSignpost.setEmittedSystemEventObserverForTesting(nil) }

        // 1) 旧 token 跨 resetCounters()：不污染新一轮 DEBUG 计数，但首次补记仍关联原 signpostID 发出两条系统事件，二次补记幂等静默。
        WorkspaceSwipeSignpost.resetCounters()
        let staleToken = try XCTUnwrap(WorkspaceSwipeSignpost.beginRPC(method: "thread/list", context: singleCtx))
        WorkspaceSwipeSignpost.endRPCDeferringOutcome(staleToken)
        WorkspaceSwipeSignpost.resetCounters()
        recordedEvents.withLock { $0.removeAll() }

        XCTAssertFalse(WorkspaceSwipeSignpost.recordDeferredTransportCancel(
            token: staleToken,
            mode: .single,
            workspaceID: "ws-deferred-decouple",
            runtime: "codex",
            cause: .transportAborted
        ))
        XCTAssertFalse(WorkspaceSwipeSignpost.recordDeferredTransportCancel(
            token: staleToken,
            mode: .single,
            workspaceID: "ws-deferred-decouple",
            runtime: "codex",
            cause: .transportAborted
        ))
        let staleSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(staleSnap.rpcTransportCancelledCount, 0)
        XCTAssertEqual(staleSnap.cancelTransportCount, 0)
        XCTAssertTrue(staleSnap.cancelByCause.isEmpty)

        let staleEvents = recordedEvents.withLock { $0 }
        XCTAssertEqual(staleEvents.map(\.name), ["workspace_session_rpc_final", "workspace_session_cancel"])
        XCTAssertEqual(staleEvents[0].signpostRawID, staleToken.signpostID.rawValue)
        XCTAssertTrue(staleEvents[0].metadata.contains("outcome=transport_cancelled"))
        XCTAssertEqual(staleEvents[1].signpostRawID, staleToken.signpostID.rawValue)
        XCTAssertTrue(staleEvents[1].metadata.contains("layer=transport"))
        XCTAssertTrue(staleEvents[1].metadata.contains("cause=transport_aborted"))

        // 2) 旧 token 延迟普通结果补记跨 resetCounters()：同样不污染计数但仍发出 workspace_session_rpc_final，且幂等。
        WorkspaceSwipeSignpost.resetCounters()
        let staleErrToken = try XCTUnwrap(WorkspaceSwipeSignpost.beginRPC(method: "thread/list", context: singleCtx))
        WorkspaceSwipeSignpost.endRPCDeferringOutcome(staleErrToken)
        WorkspaceSwipeSignpost.resetCounters()
        recordedEvents.withLock { $0.removeAll() }

        XCTAssertFalse(WorkspaceSwipeSignpost.recordDeferredRPCOutcome(staleErrToken, outcome: .err))
        XCTAssertFalse(WorkspaceSwipeSignpost.recordDeferredRPCOutcome(staleErrToken, outcome: .err))
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().rpcErrorCount, 0)
        let staleErrEvents = recordedEvents.withLock { $0 }
        XCTAssertEqual(staleErrEvents.map(\.name), ["workspace_session_rpc_final"])
        XCTAssertEqual(staleErrEvents[0].signpostRawID, staleErrToken.signpostID.rawValue)
        XCTAssertTrue(staleErrEvents[0].metadata.contains("outcome=err"))

        // 3) 空 token（请求开始时观测关闭、取消时已开启）：回退 recordCancel 发出 workspace_session_cancel；
        //    计数器关闭时仅发系统事件且保持 DEBUG 计数为零。
        WorkspaceSwipeSignpost.resetCounters()
        WorkspaceSwipeSignpost.setCountersEnabled(false)
        recordedEvents.withLock { $0.removeAll() }
        XCTAssertFalse(WorkspaceSwipeSignpost.recordDeferredTransportCancel(
            token: nil,
            mode: .single,
            workspaceID: "ws-deferred-nil-nocount",
            runtime: "codex",
            cause: .requestCancelled
        ))
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().cancelTransportCount, 0)
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().rpcTransportCancelledCount, 0)
        let nilNoCountEvents = recordedEvents.withLock { $0 }
        XCTAssertEqual(nilNoCountEvents.map(\.name), ["workspace_session_cancel"])
        XCTAssertTrue(nilNoCountEvents[0].metadata.contains("cause=request_cancelled"))

        WorkspaceSwipeSignpost.setCountersEnabled(true)
        WorkspaceSwipeSignpost.resetCounters()
        recordedEvents.withLock { $0.removeAll() }
        XCTAssertFalse(WorkspaceSwipeSignpost.recordDeferredTransportCancel(
            token: nil,
            mode: .single,
            workspaceID: "ws-deferred-nil",
            runtime: "codex",
            cause: .transportAborted
        ))
        let nilSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(nilSnap.cancelTransportCount, 1)
        XCTAssertEqual(nilSnap.cancelTransportSingleCount, 1)
        XCTAssertEqual(nilSnap.rpcTransportCancelledCount, 0)
        XCTAssertEqual(recordedEvents.withLock { $0 }.map(\.name), ["workspace_session_cancel"])

        // 4) 端到端 Codex 延迟取消跨 resetCounters()：非取消断连先收口区间 -> resetCounters -> send 抛取消，
        //    新一轮 DEBUG 计数保持为零，但两条关联系统事件仍按原 signpostID 发出。
        let sendGate = AttributionGate()
        let sendHandledGate = AttributionGate()
        defer { sendGate.release() }
        let transport = ControllableCodexTransport(sendGate: sendGate, sendError: URLError(.cancelled))
        let conn = CodexAppServerConnection(transport: transport, requestTimeout: 2)
        try await connectControllable(conn, transport: transport)
        await conn.setOnThreadListSendHandledForTesting { sendHandledGate.release() }
        WorkspaceSwipeSignpost.resetCounters()

        let sendTask = Task {
            try await WorkspaceSwipeSignpost.$rpcContext.withValue(singleCtx) {
                try await conn.send(CodexAppServerRequestSpec(method: "thread/list"))
            }
        }
        try await waitUntil { sendGate.hasEntered }
        transport.failReceive(URLError(.networkConnectionLost))
        do {
            _ = try await sendTask.value
            XCTFail("接收循环断连应抛 outcomeUnknown")
        } catch CodexAppServerConnectionError.outcomeUnknown {}

        WorkspaceSwipeSignpost.resetCounters()
        recordedEvents.withLock { $0.removeAll() }
        sendGate.release()
        try await waitUntil(message: "等待 Codex 延迟取消收口处理完成超时") {
            transport.didFinishThreadListSend && sendHandledGate.isReleased
        }
        await conn.disconnect()

        let e2eSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(e2eSnap.cancelTransportCount, 0)
        XCTAssertEqual(e2eSnap.rpcTransportCancelledCount, 0)
        XCTAssertEqual(e2eSnap.activeIntervalCount, 0)
        let e2eEvents = recordedEvents.withLock { $0 }
        XCTAssertEqual(e2eEvents.map(\.name), ["workspace_session_rpc_final", "workspace_session_cancel"])
        XCTAssertEqual(e2eEvents[0].signpostRawID, e2eEvents[1].signpostRawID)
        XCTAssertNotEqual(e2eEvents[0].signpostRawID, 0)
    }

    func testHarnessPreCancelledTaskStillCountsSentAndAttributesTransport() async throws {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [CancellingHarnessURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfig)
        defer { urlSession.invalidateAndCancel() }
        let harnessTransport = URLSessionHarnessRPCTransport(
            baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:7777")),
            token: "test-token",
            session: urlSession
        )
        let allCtx = WorkspaceSwipeSignpost.RPCContext(
            workspaceID: "ws-harness-precancel",
            runtime: "deepseek",
            mode: .all
        )
        let startGate = AttributionGate()
        defer { startGate.release() }
        WorkspaceSwipeSignpost.resetCounters()

        let cancelledTask = Task {
            await startGate.markEnteredAndWait()
            XCTAssertTrue(Task.isCancelled, "前置条件：调用 Harness transport.call 时 Task 必须已取消")
            return try await WorkspaceSwipeSignpost.$rpcContext.withValue(allCtx) {
                try await harnessTransport.call(HarnessRPCRequest(
                    rpcId: "attr-precancel-1",
                    method: HarnessWireMethod.sessionList,
                    args: nil,
                    cwd: "/tmp/ws-harness-precancel"
                ))
            }
        }
        try await waitUntil(message: "等待预取消 Task 进入门闩超时") { startGate.hasEntered }
        cancelledTask.cancel()
        startGate.release()
        do {
            _ = try await cancelledTask.value
            XCTFail("预取消任务调用 Harness session/list 应抛出取消错误")
        } catch HarnessTransportError.cancelled {
        } catch let HarnessTransportError.server(status, _) where status == 0 {
        }

        let snap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(snap.rpcSentCount, 1, "预取消仍调用 URLSession.data(for:)，必须计入实发 RPC")
        XCTAssertEqual(snap.cancelTransportCount, 1, "预取消的 Harness 调用取消应归因 layer=transport")
        XCTAssertEqual(snap.cancelTransportAllCount, 1)
        XCTAssertEqual(snap.cancelPageTaskCount, 0, "不得再标为 page_task/cancelled_before_send")
        XCTAssertNil(snap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.cancelledBeforeSend.rawValue])
        XCTAssertEqual(snap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.requestCancelled.rawValue], 1, "调用方 Task 已取消时应统一标为 request_cancelled")
        XCTAssertNil(snap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.transportAborted.rawValue], "调用方 Task 已取消时不得标为 transport_aborted")
        XCTAssertEqual(snap.rpcTransportCancelledCount, 1)
        XCTAssertEqual(snap.rpcErrorCount, 0)
        XCTAssertEqual(snap.activeIntervalCount, 0)
    }

    // MARK: - B. 「全部」模式 Harness 传输取消与部分取消汇总

    func testMergedAllModeHarnessTransportCancelReportsPartialWithoutPageTaskCancel() async throws {
        let project = makeProject(id: "workspace_merged_harness_cancel")
        let workspace = AgentWorkspace(project: project)
        let codexSession = makeSession(
            id: "merged_codex_ok_0",
            projectID: project.id,
            title: "Codex OK",
            status: "history",
            source: "codex"
        )
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [CancellingHarnessURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfig)
        defer { urlSession.invalidateAndCancel() }
        let harnessTransport = URLSessionHarnessRPCTransport(
            baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:7777")),
            token: "test-token",
            session: urlSession
        )

        // 1) 一路真实 Harness 传输取消（URLError.cancelled -> HarnessTransportError.cancelled）+ 另一路 Codex 成功：
        //    页面任务活跃且范围未变 -> 逻辑结果记 `.partial`、transport 取消 +1、page_task 取消不增。
        let partialClient = AttributionRuntimeClient(projects: [project]) { ws, runtime in
            if runtime == "deepseek" {
                _ = try await harnessTransport.call(HarnessRPCRequest(
                    rpcId: "attr-cancel-1",
                    method: HarnessWireMethod.sessionList,
                    args: nil,
                    cwd: ws.path
                ))
            }
            return SessionsPage(sessions: [codexSession], nextCursor: nil, hasMore: false)
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { partialClient }
        )
        store.setProjectsIfChanged([project])
        store.setRecentWorkspacesIfChanged([workspace])
        store.availableRuntimeProviders = ["codex", "deepseek"]

        let coordinator = WorkspaceMergedSessionCoordinator()
        let key = WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: [.codex, .deepseek]
        )

        WorkspaceSwipeSignpost.resetCounters()
        await coordinator.refresh(project: project, key: key, sessionStore: store, reason: .swipe)
        let partialSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(partialSnap.logicalRefreshOutcomeCounts["partial"], 1, "单路取消与成功并存应记为 partial")
        XCTAssertNil(partialSnap.logicalRefreshOutcomeCounts["ok"], "不得忽略单路取消直接记 ok")
        XCTAssertEqual(partialSnap.cancelTransportCount, 1, "Harness 底层传输取消应记 transport 1 次")
        XCTAssertEqual(partialSnap.cancelTransportAllCount, 1)
        XCTAssertEqual(partialSnap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.transportAborted.rawValue], 1, "页面任务未取消时 Harness 传输取消应标为 transport_aborted")
        XCTAssertNil(partialSnap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.requestCancelled.rawValue])
        XCTAssertEqual(partialSnap.rpcTransportCancelledCount, 1)
        XCTAssertEqual(partialSnap.cancelPageTaskCount, 0, "页面任务活跃且范围未变时不得误报 page_task")
        XCTAssertEqual(partialSnap.cancelPageTaskAllCount, 0)
        XCTAssertEqual(partialSnap.activeIntervalCount, 0)

        // 2) 真正的页面任务取消（scope_change）仍须记录 page_task。
        let holdGate = AttributionGate()
        defer { holdGate.release() }
        let cancelClient = AttributionRuntimeClient(projects: [project]) { _, _ in
            await holdGate.markEnteredAndWait()
            throw CancellationError()
        }
        let cancelStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { cancelClient }
        )
        cancelStore.setProjectsIfChanged([project])
        cancelStore.setRecentWorkspacesIfChanged([workspace])
        cancelStore.availableRuntimeProviders = ["codex", "deepseek"]
        let cancelCoord = WorkspaceMergedSessionCoordinator()

        WorkspaceSwipeSignpost.resetCounters()
        let refreshTask = Task { @MainActor in
            await cancelCoord.refresh(project: project, key: key, sessionStore: cancelStore, reason: .swipe)
        }
        try await waitUntil { holdGate.hasEntered }
        refreshTask.cancel()
        holdGate.release()
        await refreshTask.value
        let cancelSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(cancelSnap.logicalRefreshOutcomeCounts["cancelled"], 1)
        XCTAssertGreaterThanOrEqual(cancelSnap.cancelPageTaskCount, 1, "真实取消页面任务必须记录 page_task")
        XCTAssertGreaterThanOrEqual(cancelSnap.cancelPageTaskAllCount, 1)
        XCTAssertGreaterThanOrEqual(cancelSnap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.scopeChange.rawValue] ?? 0, 1)
        XCTAssertEqual(cancelSnap.activeIntervalCount, 0)

        // 3) 请求期间工作区范围变化（从 workspacesByID 移除）导致单路取消，仍记 page_task。
        let scopeClient = AttributionRuntimeClient(projects: [project]) { _, runtime in
            if runtime == "deepseek" {
                throw CancellationError()
            }
            return SessionsPage(sessions: [codexSession], nextCursor: nil, hasMore: false)
        }
        let scopeCheckStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { scopeClient }
        )
        scopeCheckStore.setProjectsIfChanged([project])
        scopeCheckStore.setRecentWorkspacesIfChanged([workspace])
        scopeCheckStore.availableRuntimeProviders = ["codex", "deepseek"]
        scopeClient.onRequest = { runtime in
            if runtime == "deepseek" {
                await MainActor.run {
                    scopeCheckStore.setProjectsIfChanged([])
                    scopeCheckStore.setRecentWorkspacesIfChanged([])
                    scopeCheckStore.workspacesByID.removeValue(forKey: project.id)
                }
            }
        }
        let scopeCoord = WorkspaceMergedSessionCoordinator()
        WorkspaceSwipeSignpost.resetCounters()
        await scopeCoord.refresh(project: project, key: key, sessionStore: scopeCheckStore, reason: .swipe)
        let scopeSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertGreaterThanOrEqual(scopeSnap.cancelPageTaskAllCount, 1, "工作区范围变化导致的取消仍应记 page_task")
        XCTAssertEqual(scopeSnap.activeIntervalCount, 0)
    }

    func testMergedAllModeStaleScopePathMigrationAndHostChangeAttribution() async throws {
        let project = makeProject(id: "workspace_merged_stale_scope")
        let workspace = AgentWorkspace(project: project)
        let codexSession = makeSession(
            id: "merged_stale_codex_0",
            projectID: project.id,
            title: "Codex Stale Check",
            status: "history",
            source: "codex"
        )

        // 1) 同 ID 路径迁移：workspacesByID[id] 仍存在但 path 已变 -> 必须记 page_task/scope_change。
        do {
            let migratedProject = AgentProject(
                id: project.id,
                name: project.name,
                path: "/tmp/\(project.id)_migrated"
            )
            let migratedWorkspace = AgentWorkspace(project: migratedProject)
            let appStore = makeIsolatedAppStore()
            let migrateClient = AttributionRuntimeClient(projects: [project]) { _, runtime in
                if runtime == "deepseek" {
                    throw CancellationError()
                }
                return SessionsPage(sessions: [codexSession], nextCursor: nil, hasMore: false)
            }
            let store = SessionStore(
                appStore: appStore,
                conversationStore: ConversationStore(),
                logStore: LogStore(),
                clientFactory: { migrateClient }
            )
            store.setProjectsIfChanged([project])
            store.setRecentWorkspacesIfChanged([workspace])
            store.availableRuntimeProviders = ["codex", "deepseek"]
            migrateClient.onRequest = { runtime in
                if runtime == "deepseek" {
                    await MainActor.run {
                        store.setProjectsIfChanged([migratedProject])
                        store.setRecentWorkspacesIfChanged([migratedWorkspace])
                        store.workspacesByID[project.id] = migratedWorkspace
                    }
                }
            }
            let key = WorkspaceMergedPresentationKey(
                hostScope: appStore.activeHostScope,
                workspaceID: project.id,
                workspacePath: project.path,
                enabledRuntimes: [.codex, .deepseek]
            )
            let coord = WorkspaceMergedSessionCoordinator()
            WorkspaceSwipeSignpost.resetCounters()
            await coord.refresh(project: project, key: key, sessionStore: store, reason: .swipe)
            XCTAssertEqual(store.workspacesByID[project.id]?.path, migratedProject.path, "前置条件：工作区同 ID 迁移至新路径")
            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertGreaterThanOrEqual(snap.cancelPageTaskAllCount, 1, "同 ID 路径迁移导致的取消必须记 page_task")
            XCTAssertGreaterThanOrEqual(snap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.scopeChange.rawValue] ?? 0, 1)
            XCTAssertEqual(snap.cancelTransportCount, 0)
            XCTAssertEqual(snap.activeIntervalCount, 0)
        }

        // 2) Host 变化且旧 slots[key] 尚未被界面清理、父任务未被取消：
        //    pumpPages 在结果循环前退出返回空 summary，外层必须记 cancelled/host_change 而非 ok。
        do {
            let hostAppStore = makeIsolatedAppStore()
            let initialScope = hostAppStore.activeHostScope
            let holdGate = AttributionGate()
            defer { holdGate.release() }
            let hostClient = AttributionRuntimeClient(projects: [project]) { _, _ in
                await holdGate.markEnteredAndWait()
                return SessionsPage(sessions: [codexSession], nextCursor: nil, hasMore: false)
            }
            let hostStore = SessionStore(
                appStore: hostAppStore,
                conversationStore: ConversationStore(),
                logStore: LogStore(),
                clientFactory: { hostClient }
            )
            hostStore.setProjectsIfChanged([project])
            hostStore.setRecentWorkspacesIfChanged([workspace])
            hostStore.availableRuntimeProviders = ["codex", "deepseek"]
            let key = WorkspaceMergedPresentationKey(
                hostScope: initialScope,
                workspaceID: project.id,
                workspacePath: project.path,
                enabledRuntimes: [.codex, .deepseek]
            )
            let hostCoord = WorkspaceMergedSessionCoordinator()

            WorkspaceSwipeSignpost.resetCounters()
            let refreshTask = Task { @MainActor in
                await hostCoord.refresh(project: project, key: key, sessionStore: hostStore, reason: .swipe)
            }
            try await waitUntil(message: "等待 Host 变化测试进入请求门闩超时") { holdGate.hasEntered }
            _ = try await hostAppStore.commitConnectionSettings(PreparedConnectionSettings(
                endpoint: "http://localhost:8789",
                token: "test-token-host-c",
                profileTarget: .newProfile(id: "attr-host-c", displayName: "Host C"),
                installationID: "attr-installation-c"
            ))
            XCTAssertNotEqual(hostAppStore.activeHostScope, initialScope)
            holdGate.release()
            await refreshTask.value

            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.logicalRefreshOutcomeCounts["cancelled"], 1, "Host 变化提前退出不得把空 summary 记成 ok")
            XCTAssertNil(snap.logicalRefreshOutcomeCounts["ok"])
            XCTAssertGreaterThanOrEqual(snap.cancelPageTaskAllCount, 1)
            XCTAssertGreaterThanOrEqual(snap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.hostChange.rawValue] ?? 0, 1)
            XCTAssertEqual(snap.activeIntervalCount, 0)
        }

        // 3) 同一 slot 被新调用取代（invocationSuperseded）-> 旧调用记 superseded + invocation_superseded，新调用记 ok。
        do {
            let supAppStore = makeIsolatedAppStore()
            let firstGate = AttributionGate()
            defer { firstGate.release() }
            let supClient = AttributionRuntimeClient(projects: [project]) { _, _ in
                await firstGate.markEnteredAndWait()
                return SessionsPage(sessions: [codexSession], nextCursor: nil, hasMore: false)
            }
            let supStore = SessionStore(
                appStore: supAppStore,
                conversationStore: ConversationStore(),
                logStore: LogStore(),
                clientFactory: { supClient }
            )
            supStore.setProjectsIfChanged([project])
            supStore.setRecentWorkspacesIfChanged([workspace])
            supStore.availableRuntimeProviders = ["codex", "deepseek"]
            let key = WorkspaceMergedPresentationKey(
                hostScope: supAppStore.activeHostScope,
                workspaceID: project.id,
                workspacePath: project.path,
                enabledRuntimes: [.codex, .deepseek]
            )
            let supCoord = WorkspaceMergedSessionCoordinator()

            WorkspaceSwipeSignpost.resetCounters()
            let firstTask = Task { @MainActor in
                await supCoord.refresh(project: project, key: key, sessionStore: supStore, reason: .swipe)
            }
            try await waitUntil(message: "等待首次合并刷新进入门闩超时") { firstGate.hasEntered }
            let secondTask = Task { @MainActor in
                await supCoord.refresh(project: project, key: key, sessionStore: supStore, restartFromFirst: true, reason: .manual)
            }
            try await waitUntil(message: "等待第二次合并刷新接管 slot 超时") {
                WorkspaceSwipeSignpost.snapshot().logicalRefreshCount == 2
            }
            firstGate.release()
            await secondTask.value
            await firstTask.value

            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.logicalRefreshOutcomeCounts["superseded"], 1, "被新调用取代的旧合并刷新必须记 superseded")
            XCTAssertEqual(snap.logicalRefreshOutcomeCounts["ok"], 1)
            XCTAssertEqual(snap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.invocationSuperseded.rawValue], 1)
            XCTAssertEqual(snap.activeIntervalCount, 0)
        }
    }

    // MARK: - C. 单运行时尝试结果覆盖回写前校验

    func testSingleRuntimeAttemptOutcomeCoversPreWriteValidation() async throws {
        let project = makeProject(id: "workspace_single_attempt_outcome")
        let workspace = AgentWorkspace(project: project)
        let session = makeSession(id: "single_ok_0", projectID: project.id, title: "OK", status: "history", source: "codex")

        // 1) 请求代次（lineage）在回写前过期 -> 抛 CancellationError 且尝试结果记为 cancelled（非 ok）。
        let lineageAppStore = makeIsolatedAppStore()
        var rotateLineage: (@MainActor () -> Void)?
        let lineageClient = AttributionRuntimeClient(projects: [project]) { _, _ in
            await MainActor.run { rotateLineage?() }
            return SessionsPage(sessions: [session], nextCursor: nil, hasMore: false)
        }
        let lineageStore = SessionStore(
            appStore: lineageAppStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { lineageClient }
        )
        lineageStore.setProjectsIfChanged([project])
        lineageStore.setRecentWorkspacesIfChanged([workspace])
        let completionKey = lineageStore.workspaceSessionFirstPageKey(for: workspace, runtimeProvider: "codex")
        rotateLineage = {
            lineageStore.sessionListRequestLineageByWorkspaceKey[completionKey] = UUID()
        }

        WorkspaceSwipeSignpost.resetCounters()
        do {
            _ = try await lineageStore.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "codex",
                cursor: nil,
                limit: SessionStore.initialSessionPageLimit
            )
            XCTFail("过期 lineage 应在回写前抛 CancellationError")
        } catch is CancellationError {}
        let lineageSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(lineageSnap.refreshAttemptCount, 1)
        XCTAssertEqual(lineageSnap.refreshAttemptOutcomeCounts["cancelled"], 1, "回写前 lineage 校验取消应记 cancelled")
        XCTAssertNil(lineageSnap.refreshAttemptOutcomeCounts["ok"], "不得提前记 ok")
        XCTAssertEqual(lineageSnap.activeIntervalCount, 0)

        // 2) Host 租约在 sharedInFlight 返回后失效（requireCurrentProjectsGitHost）-> 记 cancelled（非 ok）。
        let hostAppStore = makeIsolatedAppStore()
        let hostClient = AttributionRuntimeClient(projects: [project]) { _, _ in
            SessionsPage(sessions: [session], nextCursor: nil, hasMore: false)
        }
        let hostStore = SessionStore(
            appStore: hostAppStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { hostClient }
        )
        hostStore.setProjectsIfChanged([project])
        hostStore.setRecentWorkspacesIfChanged([workspace])
        let initialScope = hostAppStore.activeHostScope
        let inFlightKey = SessionListFirstPageRequestKey(
            profileID: initialScope.profileID,
            connectionGeneration: Int(truncatingIfNeeded: initialScope.generation),
            workspaceID: workspace.id,
            workspacePath: workspace.path,
            runtimeProvider: "codex",
            limit: SessionStore.initialSessionPageLimit,
            consistency: .authoritative,
            cursor: nil
        )
        let inFlightGate = AttributionGate()
        defer { inFlightGate.release() }
        let sharedTask = Task<SessionsPage, Error> {
            await inFlightGate.markEnteredAndWait()
            return SessionsPage(sessions: [session], nextCursor: nil, hasMore: false)
        }
        hostStore.sessionListFirstPageInFlightByKey[inFlightKey] = SessionListFirstPageInFlight(
            id: UUID(),
            task: sharedTask,
            traversalControl: SessionListFirstPageTraversalControl(),
            requestLineage: hostStore.currentSessionListRequestLineage(
                workspace: workspace,
                hostScope: initialScope,
                runtimeProvider: "codex"
            ),
            fillsPresentationWindow: true
        )

        WorkspaceSwipeSignpost.resetCounters()
        let waiterTask = Task { @MainActor in
            try await hostStore.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "codex",
                cursor: nil,
                limit: SessionStore.initialSessionPageLimit
            )
        }
        try await waitUntil { WorkspaceSwipeSignpost.snapshot().reuseSharedInFlightCount == 1 }
        _ = try await hostAppStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://localhost:8788",
            token: "test-token-b",
            profileTarget: .newProfile(id: "attr-host-b", displayName: "Host B"),
            installationID: "attr-installation-b"
        ))
        XCTAssertNotEqual(hostAppStore.activeHostScope, initialScope)
        inFlightGate.release()
        do {
            _ = try await waiterTask.value
            XCTFail("Host 租约失效应在回写前抛 CancellationError")
        } catch is CancellationError {}
        let hostSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(hostSnap.refreshAttemptCount, 1)
        XCTAssertEqual(hostSnap.refreshAttemptOutcomeCounts["cancelled"], 1, "Host 租约校验取消应记 cancelled")
        XCTAssertNil(hostSnap.refreshAttemptOutcomeCounts["ok"], "不得提前记 ok")
        XCTAssertEqual(hostSnap.activeIntervalCount, 0)

        // 3) 校验正常通过 -> 尝试结果记为 ok。
        rotateLineage = nil
        WorkspaceSwipeSignpost.resetCounters()
        let okPage = try await lineageStore.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit
        )
        XCTAssertEqual(okPage.sessions.map(\.id), [session.id])
        let okSnap = WorkspaceSwipeSignpost.snapshot()
        XCTAssertEqual(okSnap.refreshAttemptCount, 1)
        XCTAssertEqual(okSnap.refreshAttemptOutcomeCounts["ok"], 1)
        XCTAssertNil(okSnap.refreshAttemptOutcomeCounts["cancelled"])
        XCTAssertEqual(okSnap.activeIntervalCount, 0)
    }

    // MARK: - 私有辅助

    private struct WaitTimeoutError: Error {}

    private func waitUntil(
        message: String = "等待条件超时",
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        for _ in 0..<500 {
            if condition() { return }
            await Task.yield()
            try await Task.sleep(for: .milliseconds(2))
        }
        if condition() { return }
        XCTFail(message, file: file, line: line)
        throw WaitTimeoutError()
    }

    private func connectControllable(
        _ connection: CodexAppServerConnection,
        transport: ControllableCodexTransport
    ) async throws {
        let connectTask = Task {
            try await connection.connect(
                url: try XCTUnwrap(URL(string: "ws://127.0.0.1:7777/api/app-server/ws")),
                token: "test-token"
            )
        }
        defer { connectTask.cancel() }
        try await waitUntil(message: "等待 initialize 请求超时") { transport.firstSent != nil }
        let initReq = try decodeAppServerRequest(try XCTUnwrap(transport.firstSent))
        transport.enqueue(
            #"{"id":\#(try jsonFragment(for: initReq.id)),"result":{"userAgent":"fake-codex","platformFamily":"macos"}}"#
        )
        try await connectTask.value
    }

    private final class AttributionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var released = false
        private var continuations: [CheckedContinuation<Void, Never>] = []

        var hasEntered: Bool { lock.withLock { entered } }
        var isReleased: Bool { lock.withLock { released } }

        func markEnteredAndWait() async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResume: Bool = lock.withLock {
                    entered = true
                    if released { return true }
                    continuations.append(cont)
                    return false
                }
                if shouldResume { cont.resume() }
            }
        }

        func release() {
            let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
                released = true
                let current = continuations
                continuations.removeAll(keepingCapacity: false)
                return current
            }
            for continuation in pending {
                continuation.resume()
            }
        }
    }

    private final class ControllableCodexTransport: CodexAppServerTransport, @unchecked Sendable {
        private let lock = NSLock()
        private let sendGate: AttributionGate?
        private let sendError: Error?
        private var sent: [String] = []
        private var lastListID: CodexAppServerRequestID?
        private var finishedListSend = false
        private var receiveContinuation: AsyncThrowingStream<String, Error>.Continuation?
        private var receiveIterator: AsyncThrowingStream<String, Error>.Iterator

        var firstSent: String? { lock.withLock { sent.first } }
        var lastThreadListRequestID: CodexAppServerRequestID? { lock.withLock { lastListID } }
        var didFinishThreadListSend: Bool { lock.withLock { finishedListSend } }

        init(sendGate: AttributionGate? = nil, sendError: Error? = nil) {
            self.sendGate = sendGate
            self.sendError = sendError
            var continuation: AsyncThrowingStream<String, Error>.Continuation?
            let stream = AsyncThrowingStream<String, Error> { continuation = $0 }
            self.receiveContinuation = continuation
            self.receiveIterator = stream.makeAsyncIterator()
        }

        func enqueue(_ text: String) {
            receiveContinuation?.yield(text)
        }

        func failReceive(_ error: Error) {
            receiveContinuation?.finish(throwing: error)
        }

        func connect(url: URL, token: String) async throws {}

        func send(_ text: String) async throws {
            lock.withLock { sent.append(text) }
            if let request = try? decodeAppServerRequest(text), request.method == "thread/list" {
                lock.withLock { lastListID = request.id }
                if let sendGate { await sendGate.markEnteredAndWait() }
                lock.withLock { finishedListSend = true }
                if let sendError { throw sendError }
            }
        }

        func receive() async throws -> String? {
            try await receiveIterator.next()
        }

        func close() async {
            receiveContinuation?.finish()
        }
    }

    private final class CancellingHarnessURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
        }

        override func stopLoading() {}
    }

    private final class ResettingCancellingHarnessURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            WorkspaceSwipeSignpost.resetCounters()
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
        }

        override func stopLoading() {}
    }

    private final class AttributionRuntimeClient: SessionStoreAPIClient {
        let projectsResult: [AgentProject]
        let handler: (AgentWorkspace, String) async throws -> SessionsPage
        var onRequest: ((String) async -> Void)?

        init(
            projects: [AgentProject],
            handler: @escaping (AgentWorkspace, String) async throws -> SessionsPage
        ) {
            self.projectsResult = projects
            self.handler = handler
        }

        func projects() async throws -> [AgentProject] { projectsResult }
        func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] { [] }
        func sessionsPage(
            workspace: AgentWorkspace,
            runtimeProvider: String,
            cursor: String?,
            limit: Int?,
            consistency: SessionListConsistency
        ) async throws -> SessionsPage {
            await onRequest?(runtimeProvider.lowercased())
            return try await handler(workspace, runtimeProvider.lowercased())
        }
        func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse { throw MockError.unimplemented }
        func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse { throw MockError.unimplemented }
        func stopSession(id: String) async throws { throw MockError.unimplemented }
        func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] { [] }
        func messagesPage(sessionID: String, before: String?, limit: Int?) async throws -> HistoryMessagesPage {
            HistoryMessagesPage(messages: [])
        }
    }
}
#endif
