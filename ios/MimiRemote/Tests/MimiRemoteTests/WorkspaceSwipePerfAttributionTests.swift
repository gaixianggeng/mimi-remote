#if DEBUG
import Foundation
import XCTest
@testable import MimiRemote

/// 验证 Codex r9 观测归因契约（仅观测，不改业务行为）：
/// 1. Codex WebSocket 连接中止（接收循环先失败 / 主动断连）与 `transport.send` 取消竞争时，
///    准确归因 `layer=transport` 一次，不抬高普通 RPC 错误，不与 `local_wait`/响应/超时重复计数；
/// 2. 「全部」模式下 Harness 底层传输取消不误报 `page_task/scope_change`，单路取消与成功并存记 `.partial`；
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
        WorkspaceSwipeSignpost.resetCounters()
        WorkspaceSwipeSignpost.setHighFrequencyEnabled(previousHighFrequency)
        WorkspaceSwipeSignpost.setCountersEnabled(previousCounters)
        super.tearDown()
    }

    // MARK: - A. Codex 连接先收口与底层传输取消归因

    func testCodexConnectionAbortedBeforeSendCancellationAttributesTransportOnce() async throws {
        let singleCtx = WorkspaceSwipeSignpost.RPCContext(workspaceID: "ws-attr", runtime: "codex", mode: .single)

        // 1) 接收循环先抛断连错误（failAllPending 先收口），随后 transport.send 抛 URLError.cancelled：
        //    必须计入 layer=transport 一次，普通 RPC 错误与 local_wait 均为 0，activeIntervalCount 归零。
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

            sendGate.release()
            try await waitUntil { transport.didFinishThreadListSend && WorkspaceSwipeSignpost.snapshot().activeIntervalCount == 0 }
            let snap = WorkspaceSwipeSignpost.snapshot()
            XCTAssertEqual(snap.rpcSentCount, 1)
            XCTAssertEqual(snap.cancelTransportCount, 1, "接收循环先收口后 send 抛取消仍须记 transport 一次")
            XCTAssertEqual(snap.cancelTransportSingleCount, 1)
            XCTAssertEqual(snap.rpcTransportCancelledCount, 1)
            XCTAssertEqual(snap.rpcErrorCount, 0, "不得抬高普通 RPC 错误计数")
            XCTAssertEqual(snap.cancelLocalWaitCount, 0)
            XCTAssertEqual(snap.cancelByCause[WorkspaceSwipeSignpost.CancelCause.transportAborted.rawValue], 1)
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

            sendGate.release()
            try await waitUntil { transport.didFinishThreadListSend && WorkspaceSwipeSignpost.snapshot().activeIntervalCount == 0 }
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

            sendGate.release()
            try await waitUntil { transport.didFinishThreadListSend && WorkspaceSwipeSignpost.snapshot().activeIntervalCount == 0 }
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
