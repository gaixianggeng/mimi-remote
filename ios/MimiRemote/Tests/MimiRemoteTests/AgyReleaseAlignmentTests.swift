import XCTest
@testable import MimiRemote

extension ExternalComputerLiveSyncTests {
    @MainActor
    func testAgyRepeatedReleaseAlignsOncePerRevisionAndResetsOnReacquire() async throws {
        let (store, box, project) = makeTestStore()
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        var row = makeSession(
            id: "agy-replay", projectID: project.id, title: "AGY",
            status: "history", source: "agy", runtimeProvider: "agy"
        )
        row.canAcceptDirectInput = true
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        var reads = 0
        box.handler = { _ in
            reads += 1
            try await Task.sleep(nanoseconds: 30_000_000)
            return HistoryMessagesPage(messages: [])
        }
        row.externalSyncState = ExternalSessionSyncState(
            activity: .idle, transcriptRevision: "release-1", lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { reads == 1 }
        for _ in 0..<64 {
            store.applyLiveSessionIndexUpdate(row)
            await Task.yield()
        }
        try await waitUntil { store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        XCTAssertEqual(reads, 1, "同一批回放只需一次终态对账")
        store.applyLiveSessionIndexUpdate(row)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(reads, 1, "行内清除持有信息后仍能识别重复释放")
        store.applyWebSocketStatus(.connected, sessionID: row.id)
        store.applyLiveSessionIndexUpdate(row)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(reads, 1, "同一会话重连后重放相同释放，不应再次请求历史")
        row.externalSyncState?.transcriptRevision = "release-2"
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { reads >= 2 && store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        XCTAssertEqual(reads, 2)
        var held = row
        held.canAcceptDirectInput = false
        held.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: 42)
        held.externalSyncState = ExternalSessionSyncState(activity: .busy, lastSyncReason: .ownership)
        store.applyLiveSessionIndexUpdate(held)
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { reads >= 3 }
        XCTAssertEqual(reads, 3, "重新占用后，即使版本不变也必须重新确认终态")
        store.stopAllExternalLiveSync()
    }

    @MainActor
    func testAgyNetworkLossPreservesCompletedReleaseAndLimitsOnlyForSameSelection() async throws {
        var row = makeSession(
            id: "agy-restore", projectID: "proj-1", title: "AGY",
            status: "history", source: "agy", runtimeProvider: "agy"
        )
        row.canAcceptDirectInput = true
        let (store, box, _) = makeTestStore(sessions: [row])
        defer { store.stopAllExternalLiveSync() }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        var reads: [Date] = []
        box.handler = { _ in
            reads.append(Date())
            if reads.count == 2 {
                throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                    code: -32080, message: "history budget limited",
                    data: .object(["reason": .string("history_budget_limited"), "retryAfterMs": .int(400)])
                ))
            }
            return HistoryMessagesPage(messages: [])
        }
        func release(_ revision: String) {
            row.externalSyncState = ExternalSessionSyncState(
                activity: .idle, transcriptRevision: revision, lastSyncReason: .released
            )
            store.applyLiveSessionIndexUpdate(row)
        }
        func reconnect(_ sequence: UInt64) async {
            store.applyNetworkReachabilityStatus(.init(sequence: sequence, status: .unsatisfied))
            XCTAssertTrue(store.isNetworkUnavailable)
            XCTAssertNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id])
            store.applyNetworkReachabilityStatus(.init(sequence: sequence + 1, status: .satisfied))
            await store.networkRecoveryTask?.value
            XCTAssertEqual(store.selectedSessionID, row.id)
        }
        release("r1")
        try await waitUntil { reads.count == 1 && store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        await reconnect(11)
        release("r1")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(reads.count, 1, "系统在线后重放同一版本不应重复对账")
        store.suspendForBackground()
        await store.resumeFromForeground(resumesRemoteWork: false)
        release("r1")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(reads.count, 1, "回到前台不应重新读取已经完成的版本")
        release("r2")
        try await waitUntil { reads.count >= 2 }
        await reconnect(13)
        try await waitUntil { reads.count >= 3 && store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        XCTAssertEqual(store.externalLiveSyncState.agyRelease?.completed?.transcriptRevision, "r2")
        XCTAssertGreaterThanOrEqual(reads[2].timeIntervalSince(reads[1]), 0.39, "恢复网络时仍要遵守电脑的限流")
        release("r3")
        try await waitUntil { reads.count >= 4 }
        XCTAssertEqual(reads.count, 4)
        store.setSelectedSessionID(nil)
        XCTAssertNil(store.externalLiveSyncState.agyRelease)
    }

    @MainActor
    func testAgyReleaseSurvivesNetworkLossReportedAfterTransientRetriesEnd() async throws {
        try await checkAgyLateNetworkLoss(hasRevision: true)
        try await checkAgyLateNetworkLoss(hasRevision: false)
    }

    @MainActor
    private func checkAgyLateNetworkLoss(hasRevision: Bool) async throws {
        var row = agyWritableRow()
        let (store, box, _) = makeTestStore(sessions: [row], socket: MockWebSocketClient())
        defer { store.stopAllExternalLiveSync() }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        var reads = 0
        box.handler = { _ in
            reads += 1
            if reads <= 2 { throw URLError(.timedOut) }
            return HistoryMessagesPage(messages: [])
        }
        if hasRevision {
            row.externalSyncState = ExternalSessionSyncState(
                activity: .idle, transcriptRevision: "last", lastSyncReason: .released
            )
        } else {
            store.applyLiveSessionIndexUpdate(agyHeldRow(row))
        }
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { reads == 2 && store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        store.reconcileExternalLiveSyncForSelectedSession()
        XCTAssertNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id], "在线时重试必须有上限")
        XCTAssertNil(store.externalLiveSyncState.agyRelease?.completed)

        // NWPath 的断网通知可能晚于两次历史超时。恢复连接时服务端不一定再发一遍释放。
        store.applyNetworkReachabilityStatus(.init(sequence: 11, status: .unsatisfied))
        XCTAssertTrue(store.isNetworkUnavailable)
        store.applyNetworkReachabilityStatus(.init(sequence: 12, status: .satisfied))
        await store.networkRecoveryTask?.value
        await store.externalLiveSyncState.releaseTasksBySessionID[row.id]?.value
        XCTAssertEqual(reads, 3, "系统晚报断网时应补齐未完成的终态")
        if hasRevision {
            XCTAssertEqual(store.externalLiveSyncState.agyRelease?.completed?.transcriptRevision, "last")
        }
        store.applyNetworkReachabilityStatus(.init(sequence: 13, status: .unsatisfied))
        store.applyNetworkReachabilityStatus(.init(sequence: 14, status: .satisfied))
        await store.networkRecoveryTask?.value
        await store.externalLiveSyncState.releaseTasksBySessionID[row.id]?.value
        XCTAssertEqual(reads, 3, "已完成的补读不能在下一次恢复时重复执行")
    }

    @MainActor
    func testAgyReleaseRetransmittedDuringTimeoutRetriesOnceAndCommitsLatest() async throws {
        try await checkAgyReleaseRetry(URLError(.timedOut), shouldRetry: true)
    }

    @MainActor
    func testAgyReleaseRetriesUnknownHistoryReadButNotUnknownWrite() async throws {
        for method in ["thread/turns/list", "thread/items/list", "thread/read", "turn/start"] {
            let failure = CodexAppServerConnectionError.outcomeUnknown(
                method: method, id: .int(1), cause: L10n.text("ui.request_timed_out_after_sending")
            )
            try await checkAgyReleaseRetry(failure, shouldRetry: method != "turn/start")
        }
    }

    @MainActor
    private func checkAgyReleaseRetry(_ error: Error, shouldRetry: Bool) async throws {
        let (store, box, project) = makeTestStore()
        defer { store.stopAllExternalLiveSync() }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        var row = makeSession(
            id: "agy-release-timeout", projectID: project.id, title: "AGY",
            status: "history", source: "agy", runtimeProvider: "agy"
        )
        row.canAcceptDirectInput = true
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        row.externalSyncState = ExternalSessionSyncState(
            activity: .idle, transcriptRevision: "r1", lastSyncReason: .released
        )
        var reads = 0
        var resumeFirst: CheckedContinuation<Void, Never>?
        box.handler = { _ in
            reads += 1
            if reads == 1 {
                await withCheckedContinuation { resumeFirst = $0 }
                throw error
            }
            return HistoryMessagesPage(messages: [])
        }
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { resumeFirst != nil }
        for _ in 0..<10 { store.applyLiveSessionIndexUpdate(row) }
        resumeFirst?.resume()
        try await waitUntil { store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        XCTAssertEqual(reads, shouldRetry ? 2 : 1, "仅在暂时的历史读取错误后补读")
        let completed = store.externalLiveSyncState.agyRelease?.completed?.transcriptRevision
        XCTAssertEqual(completed, shouldRetry ? "r1" : nil)
    }

    @MainActor
    func testAgyReleaseSharesBackoffAndCancelsOnSelectionChange() async throws {
        let (store, box, project) = makeTestStore()
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        var row = makeSession(
            id: "agy-backoff", projectID: project.id, title: "AGY",
            status: "history", source: "agy", runtimeProvider: "agy"
        )
        row.canAcceptDirectInput = true
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        var reads: [Date] = []
        box.handler = { _ in
            reads.append(Date())
            throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                code: -32080, message: "history budget limited",
                data: .object(["reason": .string("history_budget_limited"), "retryAfterMs": .int(200)])
            ))
        }
        row.externalSyncState = ExternalSessionSyncState(
            activity: .idle, transcriptRevision: "r1", lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { !reads.isEmpty }
        store.applyWebSocketStatus(.connected, sessionID: row.id)
        for index in 2...100 {
            row.externalSyncState?.transcriptRevision = "r" + String(index)
            store.applyLiveSessionIndexUpdate(row)
        }
        try await waitUntil { reads.count >= 2 }
        XCTAssertGreaterThanOrEqual(reads[1].timeIntervalSince(reads[0]), 0.19)
        store.setSelectedSessionID(nil)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(reads.count, 2)
        XCTAssertNil(store.externalLiveSyncState.agyRelease)
        XCTAssertNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id])
    }

    @MainActor
    func testAgyHeldHistoryLimitSurvivesReleaseAndNetworkLoss() async throws {
        try await verifyHeldRateLimit(disconnectBeforeRelease: false)
    }

    @MainActor
    func testAgyHeldLimitSurvivesNetworkLossBeforeRelease() async throws {
        try await verifyHeldRateLimit(disconnectBeforeRelease: true)
    }

    @MainActor
    private func verifyHeldRateLimit(disconnectBeforeRelease: Bool) async throws {
        var row = agyWritableRow()
        let socket = MockWebSocketClient()
        let (store, box, _) = makeTestStore(sessions: [row], socket: socket)
        defer { store.stopAllExternalLiveSync() }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        let readDates = limitFirstHistoryRead(box)
        var held = agyHeldRow(row)
        held.externalSyncState = ExternalSessionSyncState(
            activity: .busy, transcriptRevision: "working", lastSyncReason: .transcriptGrowth
        )
        store.applyLiveSessionIndexUpdate(held)
        try await waitUntil { store.externalLiveSyncState.trackersBySessionID[row.id]?.backoffUntil != nil }
        let deadline = try XCTUnwrap(store.externalLiveSyncState.trackersBySessionID[row.id]?.backoffUntil)
        if disconnectBeforeRelease {
            store.applyNetworkReachabilityStatus(.init(sequence: 11, status: .unsatisfied))
            store.applyLiveSessionIndexUpdate(held)
            store.reconcileExternalLiveSyncForSelectedSession()
        }
        row.externalSyncState = ExternalSessionSyncState(
            activity: .idle, transcriptRevision: "released", lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(row)
        if disconnectBeforeRelease {
            XCTAssertNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id])
        } else {
            await Task.yield()
            XCTAssertNotNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id])
            store.applyNetworkReachabilityStatus(.init(sequence: 11, status: .unsatisfied))
        }
        store.applyNetworkReachabilityStatus(.init(sequence: 12, status: .satisfied))
        await store.networkRecoveryTask?.value
        try await waitUntil { readDates().count >= 2 && store.externalLiveSyncState.releaseTasksBySessionID[row.id] == nil }
        let resumed = try XCTUnwrap(readDates().dropFirst().first)
        XCTAssertGreaterThanOrEqual(resumed.timeIntervalSince(deadline), -0.01, "联网后仍需遵守电脑持有期间的限流")
        XCTAssertEqual(readDates().count, 2)
        XCTAssertEqual(store.externalLiveSyncState.agyRelease?.completed?.transcriptRevision, "released")
        XCTAssertEqual(socket.connectedSessionIDs, [row.id])
        socket.onStatus?(.connected)
        try await waitUntil { store.webSocketStatus == .connected }
        store.applyLiveSessionIndexUpdate(row)
        XCTAssertNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id])
        XCTAssertEqual(store.externalLiveSyncState.agyRelease?.completed?.transcriptRevision, "released")

        socket.onStatus?(.terminated(.credentialsInvalid))
        try await waitUntil { store.connectionTermination == .credentialsInvalid }
        XCTAssertNil(store.externalLiveSyncState.agyRelease, "凭据失效后必须清空旧电脑的对账状态")
        XCTAssertNil(store.externalLiveSyncState.agyReadLimit)
        XCTAssertEqual(readDates().count, 2)
    }

    @MainActor
    func testAgyLegacyReleaseResumesAfterInterruptedReadWithoutRevision() async throws {
        let row = agyWritableRow()
        let (store, box, _) = makeTestStore(sessions: [row])
        defer { store.stopAllExternalLiveSync() }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        var attempts = 0
        var completed = 0
        box.handler = { _ in
            attempts += 1
            if attempts == 1 { try await Task.sleep(for: .seconds(3)) }
            completed += 1
            return HistoryMessagesPage(messages: [])
        }
        store.applyLiveSessionIndexUpdate(agyHeldRow(row))
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { attempts == 1 }
        XCTAssertNil(row.externalSyncState)
        XCTAssertEqual(store.externalLiveSyncState.agyRelease?.reconnect, true)
        store.applyNetworkReachabilityStatus(.init(sequence: 11, status: .unsatisfied))
        XCTAssertNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id])
        XCTAssertEqual(store.externalLiveSyncState.agyRelease?.reconnect, true, "无版本号也要保留恢复订阅的意图")
        store.applyNetworkReachabilityStatus(.init(sequence: 12, status: .satisfied))
        await store.networkRecoveryTask?.value
        await store.externalLiveSyncState.releaseTasksBySessionID[row.id]?.value
        XCTAssertEqual(attempts, 2, "恢复时补齐没有版本号的释放事件")
        XCTAssertEqual(completed, 1)
        store.reconcileExternalLiveSyncForSelectedSession()
        XCTAssertNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id])
    }

    @MainActor
    func testAgyReleaseArrivingDuringSuspensionWaitsForForeground() async throws {
        var row = agyWritableRow()
        let (store, box, _) = makeTestStore(sessions: [row])
        defer { store.stopAllExternalLiveSync() }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        var reads = 0
        box.handler = { _ in
            reads += 1
            return HistoryMessagesPage(messages: [])
        }
        store.applyLiveSessionIndexUpdate(agyHeldRow(row))
        store.suspendForBackground()
        row.externalSyncState = ExternalSessionSyncState(
            activity: .idle, transcriptRevision: "final", lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(row)
        XCTAssertEqual(store.sessionsByID[row.id]?.isExternallyHeldOnComputer, false)
        XCTAssertNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id])
        XCTAssertEqual(reads, 0)
        await store.resumeFromForeground(resumesRemoteWork: false)
        store.reconcileExternalLiveSyncForSelectedSession()
        await store.externalLiveSyncState.releaseTasksBySessionID[row.id]?.value
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(store.externalLiveSyncState.agyRelease?.completed?.transcriptRevision, "final")
    }

    @MainActor
    func testAgyReleaseWaitsForCredentialsAcrossBackgroundNetworkChanges() async throws {
        for late in [false, true] {
            try await verifyReleaseWhileCredentialsSuspended(late: late)
        }
    }

    @MainActor
    private func verifyReleaseWhileCredentialsSuspended(late: Bool) async throws {
        let app = makeIsolatedAppStore()
        let accepted = try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://agy.example.invalid:8787", token: UUID().uuidString,
            profileTarget: .newProfile(id: "desktop", displayName: "Desktop"), installationID: "test-desktop"
        ))
        XCTAssertTrue(accepted)
        var row = agyWritableRow()
        let (store, box, _) = makeTestStore(sessions: [row], configuredApp: app)
        defer { store.stopAllExternalLiveSync() }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        var reads = 0
        var completed = 0
        box.handler = { _ in
            reads += 1
            if !late && reads == 1 { try await Task.sleep(for: .seconds(4)) }
            completed += 1
            return HistoryMessagesPage(messages: [])
        }
        store.applyLiveSessionIndexUpdate(agyHeldRow(row))
        row.externalSyncState = ExternalSessionSyncState(
            activity: .idle, transcriptRevision: "settled", lastSyncReason: .released
        )
        if !late {
            store.applyLiveSessionIndexUpdate(row)
            try await waitUntil { reads == 1 }
        }
        store.suspendForBackground()
        app.suspendCredentialsForBackground()
        XCTAssertTrue(app.isCredentialMemorySuspended)
        XCTAssertFalse(app.isConfigured)
        store.applyNetworkReachabilityStatus(.init(sequence: 11, status: .unsatisfied))
        if late { store.applyLiveSessionIndexUpdate(row) }
        store.applyNetworkReachabilityStatus(.init(sequence: 12, status: .satisfied))
        await store.networkRecoveryTask?.value
        store.reconcileExternalLiveSyncForSelectedSession()
        XCTAssertEqual(reads, late ? 0 : 1)
        XCTAssertNil(store.externalLiveSyncState.releaseTasksBySessionID[row.id])
        XCTAssertEqual(store.externalLiveSyncState.agyRelease?.needsResume, true)
        try await app.restoreCredentialsForForeground()
        XCTAssertTrue(app.isConfigured)
        await store.resumeFromForeground(resumesRemoteWork: false)
        store.reconcileExternalLiveSyncForSelectedSession()
        await store.externalLiveSyncState.releaseTasksBySessionID[row.id]?.value
        XCTAssertEqual(reads, late ? 1 : 2)
        XCTAssertEqual(completed, 1)
        XCTAssertEqual(store.externalLiveSyncState.agyRelease?.completed?.transcriptRevision, "settled")
    }

    @MainActor
    func testAgyReacquisitionRespectsReleaseReadLimit() async throws {
        var row = agyWritableRow()
        let (store, box, _) = makeTestStore(sessions: [row])
        defer { store.stopAllExternalLiveSync() }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        let readDates = limitFirstHistoryRead(box)
        row.externalSyncState = ExternalSessionSyncState(
            activity: .idle, transcriptRevision: "released", lastSyncReason: .released
        )
        store.applyLiveSessionIndexUpdate(row)
        try await waitUntil { (store.externalLiveSyncState.agyRelease?.nextRead ?? .distantPast) > Date() }
        let deadline = try XCTUnwrap(store.externalLiveSyncState.agyRelease?.nextRead)
        var held = agyHeldRow(row)
        held.externalSyncState = ExternalSessionSyncState(
            activity: .busy, transcriptRevision: "working", lastSyncReason: .transcriptGrowth
        )
        store.applyLiveSessionIndexUpdate(held)
        XCTAssertNil(store.externalLiveSyncState.agyRelease)
        try await waitUntil { readDates().count >= 2 }
        let resumed = try XCTUnwrap(readDates().dropFirst().first)
        XCTAssertGreaterThanOrEqual(resumed.timeIntervalSince(deadline), -0.01, "重新占用不能重置网关限流")
        XCTAssertEqual(readDates().count, 2)
    }

    @MainActor
    private func limitFirstHistoryRead(_ box: LatestTurnHandlerBox) -> @MainActor () -> [Date] {
        var reads: [Date] = []
        box.handler = { _ in
            reads.append(Date())
            if reads.count == 1 {
                throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                    code: -32080, message: "history budget limited",
                    data: .object(["reason": .string("history_budget_limited"), "retryAfterMs": .int(500)])
                ))
            }
            return HistoryMessagesPage(messages: [])
        }
        return { reads }
    }

    @MainActor
    func testAgyRejectedReleaseReadStopsBeforeResubscribe() async throws {
        try await verifyAgyCredentialRejection(duringPolling: false)
    }

    @MainActor
    func testAgyRejectedPollStopsWithoutWaitingForRelease() async throws {
        try await verifyAgyCredentialRejection(duringPolling: true)
    }

    @MainActor
    private func verifyAgyCredentialRejection(duringPolling: Bool) async throws {
        var row = agyWritableRow()
        let socket = MockWebSocketClient()
        let (store, box, _) = makeTestStore(sessions: [row], socket: socket)
        defer { store.stopAllExternalLiveSync() }
        store.externalLiveSyncState.configuration = fastTestSyncConfiguration()
        store.upsert(row)
        store.setSelectedSessionID(row.id)
        let current = try XCTUnwrap(store.appStore.authenticatedCredentialFingerprint)
        var reads = 0
        box.handler = { _ in
            reads += 1
            throw AgentAPIError.credentialsInvalid(status: 401, credentialFingerprint: current)
        }
        var held = agyHeldRow(row)
        if duringPolling {
            held.externalSyncState = ExternalSessionSyncState(
                activity: .busy, transcriptRevision: "in-progress", lastSyncReason: .transcriptGrowth
            )
        }
        store.applyLiveSessionIndexUpdate(held)
        if !duringPolling {
            row.externalSyncState = ExternalSessionSyncState(
                activity: .idle, transcriptRevision: "final", lastSyncReason: .released
            )
            store.applyLiveSessionIndexUpdate(row)
        }
        try await waitUntil { reads > 0 }
        await store.externalLiveSyncState.trackersBySessionID[row.id]?.inFlightTask?.value
        await store.externalLiveSyncState.releaseTasksBySessionID[row.id]?.value
        XCTAssertEqual(store.connectionTermination, .credentialsInvalid)
        XCTAssertTrue(store.appStore.requiresRePairing)
        XCTAssertNil(store.externalLiveSyncState.agyRelease)
        XCTAssertNil(store.externalLiveSyncState.trackersBySessionID[row.id])
        XCTAssertEqual(store.selectedSessionID, row.id)
        XCTAssertTrue(socket.connectedSessionIDs.isEmpty, "确认凭据失效后不能再尝试订阅")
        XCTAssertEqual(reads, 1)
    }

    @MainActor
    func testAgyLateCredentialRejectionCannotRetireNewSelectionOrCredentials() async throws {
        for changedSelection in [false, true] {
            var row = agyWritableRow()
            let (store, box, _) = makeTestStore(sessions: [row])
            defer {
                box.handler = nil
                store.stopAllExternalLiveSync()
            }
            store.upsert(row)
            store.setSelectedSessionID(row.id)
            let current = try XCTUnwrap(store.appStore.authenticatedCredentialFingerprint)
            var rejected = false
            box.handler = { _ in
                if changedSelection { store.setSelectedSessionID(nil) }
                rejected = true
                throw AgentAPIError.credentialsInvalid(
                    status: 401, credentialFingerprint: changedSelection ? current : UUID().uuidString
                )
            }
            row.externalSyncState = ExternalSessionSyncState(activity: .idle, lastSyncReason: .released)
            store.applyLiveSessionIndexUpdate(row)
            await store.externalLiveSyncState.releaseTasksBySessionID[row.id]?.value
            XCTAssertTrue(rejected)
            XCTAssertNil(store.connectionTermination)
            XCTAssertFalse(store.appStore.requiresRePairing)
        }
    }

    @MainActor
    private func agyWritableRow() -> AgentSession {
        var row = makeSession(
            id: "agy-ownership", projectID: "proj-1", title: "AGY",
            status: "history", source: "agy", runtimeProvider: "agy"
        )
        row.canAcceptDirectInput = true
        return row
    }

    private func agyHeldRow(_ row: AgentSession) -> AgentSession {
        var held = row
        held.canAcceptDirectInput = false
        held.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: 42)
        held.externalSyncState = ExternalSessionSyncState(activity: .busy, lastSyncReason: .ownership)
        return held
    }
}
