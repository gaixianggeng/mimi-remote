import XCTest
@testable import MimiRemote

@MainActor
extension ConversationDataFlowTests {
    func testQueueWritesSkipUnrelatedImageQueue() async {
        let (store, disk) = makeQueueWriteFixture()
        let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: "active")
        let image = "data:image/jpeg;base64," + String(repeating: "A", count: 8 * 1_024 * 1_024)
        let other = QueuedTurnEntry(
            sessionID: "other",
            payload: CodexAppServerTurnPayload(input: [.text("稍后发送"), .image(url: image)]),
            clientMessageID: "image", intent: .standard
        )
        store.queuedRunningTurnsBySessionID["other"] = [other]
        // 恢复失败后的错误不能被无关回合的空保存清掉。
        store.queuedTurnStorageErrorMessage = "restore failed"

        await store.applyRuntimeEvent(
            .turnStarted(queueEventMetadata(1)), lease: lease, sendsNotification: false
        )
        XCTAssertEqual(store.queuedTurnStartedIDBySessionID["active"], "current")
        await store.applyRuntimeEvent(
            .turnCompleted(queueEventMetadata(2)), lease: lease, sendsNotification: false
        )

        XCTAssertNil(store.queuedTurnStartedIDBySessionID["active"])
        XCTAssertEqual(disk.attempts, 0)
        XCTAssertEqual(store.queuedTurns(sessionID: "other"), [other])
        XCTAssertEqual(store.queuedTurnStorageErrorMessage, "restore failed")
    }

    func testQueueWritesOnlyWhenWaitingBindingsChange() async {
        let (store, disk) = makeQueueWriteFixture()
        let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: "active")
        var waiting = waitingEntry()
        waiting.waitsForAcceptedTurnStart = true
        waiting.blockedCompletionID = "previous"
        store.queuedRunningTurnsBySessionID["active"] = [waiting]

        // 即使 expectedTurnID 已相同，首次 started 仍须持久化解除门闩的结果。
        await store.applyRuntimeEvent(
            .turnStarted(queueEventMetadata(1)), lease: lease, sendsNotification: false
        )
        waiting.waitsForAcceptedTurnStart = nil
        waiting.blockedCompletionID = nil
        XCTAssertEqual(disk.savedQueues, [[waiting]])
        await store.applyRuntimeEvent(
            .turnStarted(queueEventMetadata(2)), lease: lease, sendsNotification: false
        )
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "old")
        XCTAssertEqual(disk.attempts, 1)
        XCTAssertEqual(store.queuedTurns(sessionID: "active"), [waiting])

        await store.applyRuntimeEvent(
            .turnCompleted(queueEventMetadata(3)), lease: lease, sendsNotification: false
        )
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "current")
        waiting.expectedTurnID = nil
        XCTAssertEqual(disk.attempts, 2)
        XCTAssertEqual(disk.savedQueues.last, [waiting])
    }

    func testQueueWritesKeepCompletionBarriersAndNonWaitingEntries() {
        let (store, disk) = makeQueueWriteFixture()
        var dispatching = waitingEntry("sending")
        dispatching.dispatchState = .dispatching
        var uncertain = waitingEntry("uncertain")
        uncertain.dispatchState = .needsConfirmation
        store.queuedRunningTurnsBySessionID["active"] = [dispatching, uncertain]
        store.updateQueuedTurnBindings(sessionID: "active", event: .started("next"))
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "current")
        XCTAssertEqual(disk.attempts, 0)

        var blocked = waitingEntry("blocked")
        blocked.waitsForAcceptedTurnStart = true
        blocked.blockedCompletionID = "old"
        var unrelated = waitingEntry("unrelated")
        unrelated.expectedTurnID = "another"
        store.queuedRunningTurnsBySessionID["active"] = [dispatching, uncertain, blocked, unrelated]
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "old")
        XCTAssertEqual(disk.attempts, 0)

        // 缺少 started 的新终态解开已接受的项，不释放绑定其他回合的等待项。
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "new")
        blocked.expectedTurnID = nil
        blocked.waitsForAcceptedTurnStart = nil
        blocked.blockedCompletionID = nil
        XCTAssertEqual(disk.savedQueues, [[dispatching, uncertain, blocked, unrelated]])

        store.queuedTurnAwaitingStartSessionIDs.insert("active")
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "later")
        unrelated.expectedTurnID = nil
        XCTAssertEqual(disk.attempts, 2)
        XCTAssertEqual(disk.savedQueues.last, [dispatching, uncertain, blocked, unrelated])
    }

    func testQueueHistoryTimeoutCannotRebindRetryToEarlierTurn() async {
        await checkQueueHistoryDuringRetry(delivered: false, changeRoute: false)
    }

    func testQueueHistoryTimeoutAfterReachabilityChangeCannotRebindRetryToEarlierTurn() async {
        await checkQueueHistoryDuringRetry(delivered: false, changeRoute: true)
    }

    func testQueueHistoryConfirmedMessageRetiresRetryWithoutResending() async {
        await checkQueueHistoryDuringRetry(delivered: true, changeRoute: false)
    }

    private func checkQueueHistoryDuringRetry(delivered: Bool, changeRoute: Bool) async {
        let previous = makeSession(
            id: "active", projectID: "project", title: "Queue", status: "running",
            source: "codex", activeTurnID: "older"
        )
        let history = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [previous]))
        let socket = MockWebSocketClient()
        let disk = QueueWriteRecorder()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            queuedTurnStore: disk, clientFactory: { history }, webSocketFactory: { socket },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.sessions = [previous]
        store.sessionControlStateByID["active"] = .takenOver
        store.queuedSessionSockets["active"] = socket
        store.queuedSessionReadyIDs.insert("active")
        var item = waitingEntry()
        item.dispatchState = .needsConfirmation
        item.expectedTurnID = "older"
        store.queuedRunningTurnsBySessionID["active"] = [item]
        let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: "active")

        let recovery = Task { await store.reconcilePersistedQueuedTurns() }
        await history.waitForHistoryRequestCount(1)
        if changeRoute {
            store.applyNetworkReachabilityStatus(.init(sequence: 101, status: .unknown))
            let generation = store.networkPathGeneration
            store.applyNetworkReachabilityStatus(.init(sequence: 102, status: .satisfied))
            XCTAssertGreaterThan(store.networkPathGeneration, generation)
            XCTAssertEqual(store.appStore.activeHostScope, lease.hostScope)
        }
        XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.clientMessageID))
        await store.applyRuntimeEvent(.turnStarted(queueEventMetadata(1)), lease: lease, sendsNotification: false)
        XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.expectedTurnID, "current")
        XCTAssertTrue(socket.sentTurns.isEmpty)

        if delivered {
            history.resolveHistoryRequest(at: 0, with: HistoryMessagesPage(messages: [
                CodexHistoryMessage(
                    role: "user", content: "next", createdAt: Date(timeIntervalSince1970: 1),
                    clientMessageID: item.clientMessageID, turnID: "older"
                )
            ]))
        } else {
            history.failHistoryRequest(at: 0, with: URLError(.timedOut))
        }
        await recovery.value
        if delivered {
            XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty)
        } else {
            XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.expectedTurnID, "current")
            XCTAssertEqual(disk.savedQueues.last?.first?.expectedTurnID, "current")
        }
        await store.applyRuntimeEvent(.turnCompleted(queueEventMetadata(2)), lease: lease, sendsNotification: false)
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), delivered ? [] : [item.clientMessageID])
    }

    func testQueueWritesRollbackAndRetryBeforeSending() {
        let (store, disk) = makeQueueWriteFixture()
        let socket = MockWebSocketClient()
        store.sessions = [
            makeSession(id: "active", projectID: "project", title: "Queue", status: "completed", source: "codex")
        ]
        store.queuedSessionSockets["active"] = socket
        store.queuedSessionReadyIDs.insert("active")
        let item = waitingEntry()
        store.queuedRunningTurnsBySessionID["active"] = [item]

        disk.failOnAttempt = 1
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "current")
        XCTAssertEqual(store.queuedTurns(sessionID: "active"), [item])
        XCTAssertTrue(socket.sentTurns.isEmpty)
        XCTAssertNotNil(store.queuedTurnStorageErrorMessage)

        // 解除等待已保存，但派发状态保存失败。重试时不能再保存一次未变化的等待项。
        disk.failOnAttempt = 3
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "current")
        var ready = item
        ready.expectedTurnID = nil
        XCTAssertEqual(disk.savedQueues, [[ready]])
        XCTAssertEqual(store.queuedTurns(sessionID: "active"), [ready])
        XCTAssertTrue(socket.sentTurns.isEmpty)

        disk.failOnAttempt = nil
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "current")
        XCTAssertEqual(disk.attempts, 4)
        XCTAssertEqual(disk.savedQueues.last?.first?.dispatchState, .dispatching)
        XCTAssertNil(store.queuedTurnStorageErrorMessage)
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [item.clientMessageID])
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "current")
        XCTAssertEqual(socket.sentTurns.count, 1)
        XCTAssertEqual(disk.attempts, 4)
    }

    private func makeQueueWriteFixture() -> (SessionStore, QueueWriteRecorder) {
        let disk = QueueWriteRecorder()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            queuedTurnStore: disk,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            webSocketFactory: { MockWebSocketClient() }
        )
        return (store, disk)
    }

    private func waitingEntry(_ id: String = "queued") -> QueuedTurnEntry {
        QueuedTurnEntry(
            sessionID: "active", payload: CodexAppServerTurnPayload(prompt: "next"),
            clientMessageID: id, intent: .standard, expectedTurnID: "current"
        )
    }

    private func queueEventMetadata(_ seq: EventSequence) -> AgentEventMetadata {
        AgentEventMetadata(
            seq: seq, sessionID: "active", turnID: "current",
            itemID: nil, messageID: nil, clientMessageID: nil, revision: nil, createdAt: nil
        )
    }
}

private final class QueueWriteRecorder: QueuedTurnPersisting {
    var initial: QueuedTurnProfileSnapshot?
    var failOnAttempt: Int?
    var readError: Error?
    var rejectWrites = false
    private(set) var loads = 0
    private(set) var attempts = 0
    private(set) var savedQueues: [[QueuedTurnEntry]] = []

    func load(profileID: String) throws -> QueuedTurnProfileSnapshot {
        loads += 1
        if let readError { throw readError }
        return initial ?? QueuedTurnProfileSnapshot(profileID: profileID, queuesBySessionID: [:])
    }

    func save(_ snapshot: QueuedTurnProfileSnapshot) throws {
        attempts += 1
        if rejectWrites || attempts == failOnAttempt { throw CocoaError(.fileWriteOutOfSpace) }
        savedQueues.append(snapshot.queuesBySessionID["active"] ?? [])
    }

    func remove(profileID: String) throws {}
}

@MainActor
extension ConversationDataFlowTests {
    private func isolatedQueueFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testUnreadableQueueSurvivesNewSendUntilSuccessfulRestore() async throws {
        let app = makeIsolatedAppStore()
        app.token = UUID().uuidString
        let profile = app.notificationRoutingProfileID
        let disk = FileQueuedTurnStore(directoryURL: try isolatedQueueFolder())
        let url = disk.fileURL(profileID: profile)
        let invalid = Data(#"{"version":1,"queuesBySessionID":{"prior":["#.utf8)
        try invalid.write(to: url)
        let project = makeProject(id: "demo")
        let running = makeSession(id: "busy", projectID: project.id, title: "Running",
                                  status: "running", source: "codex", activeTurnID: "in-progress")
        let client = MockSessionStoreClient(projects: [project], sessions: [running], messagesResult: [])
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            queuedTurnStore: disk, clientFactory: { client }, webSocketFactory: { socket }
        )
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
        let accepted = await store.sendTurn(CodexAppServerTurnPayload(prompt: "new message"))
        XCTAssertFalse(accepted)
        XCTAssertTrue(socket.sentTurns.isEmpty)
        XCTAssertTrue(store.queuedTurns(sessionID: running.id).isEmpty)
        XCTAssertEqual(store.queuedTurnStorageErrorMessage, L10n.text("ui.queue_restore_failed"))
        XCTAssertThrowsError(try store.persistQueuedTurns())
        XCTAssertEqual(try Data(contentsOf: url), invalid)

        // A subsequent successful read must admit edits again, preserving previous work.
        let prior = QueuedTurnEntry(
            sessionID: running.id, payload: CodexAppServerTurnPayload(prompt: "previous message"),
            clientMessageID: "earlier", intent: .standard, expectedTurnID: running.activeTurnID
        )
        try disk.save(.init(profileID: profile, queuesBySessionID: [running.id: [prior]]))
        await store.reconcilePersistedQueuedTurns()
        XCTAssertNil(store.queuedTurnStorageErrorMessage)
        let retried = await store.sendTurn(CodexAppServerTurnPayload(prompt: "new message"))
        XCTAssertTrue(retried)
        let stored = try disk.load(profileID: profile).queuesBySessionID[running.id] ?? []
        XCTAssertEqual(stored.map(\.previewText), ["previous message", "new message"])
        XCTAssertTrue(socket.sentTurns.isEmpty)
    }

    func testRejectedQueueRestoreNeverPublishesOrOverwritesAnEmptyReplacement() throws {
        let app = makeIsolatedAppStore()
        let profile = app.notificationRoutingProfileID
        let disk = FileQueuedTurnStore(directoryURL: try isolatedQueueFolder())
        let url = disk.fileURL(profileID: profile)
        let snapshots: [QueuedTurnProfileSnapshot] = [
            .init(version: 99, profileID: profile, queuesBySessionID: [:]),
            .init(profileID: "different-profile", queuesBySessionID: [:])
        ]
        for snapshot in snapshots {
            let invalid = try JSONEncoder().encode(snapshot)
            try invalid.write(to: url)
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
            )
            let issue = try XCTUnwrap(store.queuedTurnStorageErrorMessage)
            var entered = false
            XCTAssertFalse(store.mutateAndPersistQueuedTurns { entered = true })
            XCTAssertFalse(entered)
            XCTAssertEqual(store.queuedTurnStorageErrorMessage, issue)
            XCTAssertEqual(try Data(contentsOf: url), invalid)
        }
    }

    func testQueueDecodingPreservesLegacyBoundaryAndRefusesMalformedMetadata() throws {
        let boundary = PendingPermissionTurnBoundary(
            sessionID: "busy", clientMessageID: "original",
            permissionSelection: ComposerState().permissionSelectionSnapshot()
        )
        let snapshot = QueuedTurnProfileSnapshot(
            profileID: "sample", queuesBySessionID: [:],
            pendingPermissionTurnBoundariesBySessionID: ["busy": [boundary]]
        )
        let raw = try JSONEncoder().encode(snapshot)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let field = "pendingPermissionTurnBoundariesBySessionID"
        let legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(["busy": boundary]))
        json[field] = legacy
        let decoded = try JSONDecoder().decode(
            QueuedTurnProfileSnapshot.self, from: JSONSerialization.data(withJSONObject: json)
        )
        XCTAssertEqual(decoded, snapshot)
        json[field] = ["busy": [["unexpected": "value"]]]
        let malformed = try JSONSerialization.data(withJSONObject: json)
        XCTAssertThrowsError(try JSONDecoder().decode(QueuedTurnProfileSnapshot.self, from: malformed))
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testQueueReadLimitIsCheckedBeforeReplacementAndMissingFilesRemainValid() throws {
        let root = try isolatedQueueFolder()
        let disk = FileQueuedTurnStore(directoryURL: root)
        let app = makeIsolatedAppStore()
        let profile = app.notificationRoutingProfileID
        XCTAssertTrue(try disk.load(profileID: profile).queuesBySessionID.isEmpty)
        let snapshot = QueuedTurnProfileSnapshot(profileID: profile, queuesBySessionID: ["active": [waitingEntry()]])
        try disk.save(snapshot)
        let url = disk.fileURL(profileID: profile)
        let bytes = try Data(contentsOf: url)
        let exact = FileQueuedTurnStore(directoryURL: root, maximumEncodedByteCount: bytes.count)
        XCTAssertEqual(try exact.load(profileID: profile), snapshot)
        let smaller = FileQueuedTurnStore(directoryURL: root, maximumEncodedByteCount: bytes.count - 1)
        XCTAssertThrowsError(try smaller.load(profileID: profile)) { error in
            guard case QueuedTurnStoreError.storageTooLarge = error else {
                return XCTFail("Expected an oversized file error")
            }
        }
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            queuedTurnStore: smaller, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        XCTAssertFalse(store.mutateAndPersistQueuedTurns { store.queuedRunningTurnsBySessionID = [:] })
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testQueueRecoveryWriteFailureRemainsReadOnlyUntilRepairSucceeds() async throws {
        let (store, disk) = makeQueueWriteFixture()
        var unsent = waitingEntry()
        unsent.dispatchState = .dispatching
        disk.initial = .init(profileID: store.appStore.notificationRoutingProfileID,
                             queuesBySessionID: ["active": [unsent]])
        disk.failOnAttempt = 1
        store.reloadQueuedTurns()
        XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
        XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty)
        XCTAssertFalse(store.mutateAndPersistQueuedTurns { XCTFail("cannot mutate an unrecovered file") })
        XCTAssertEqual(disk.attempts, 1)
        disk.failOnAttempt = nil
        await store.reconcilePersistedQueuedTurns()
        XCTAssertEqual(disk.attempts, 2)
        XCTAssertNil(store.queuedTurnStorageErrorMessage)
        XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.dispatchState, .needsConfirmation)
    }

    func testQueueReconciliationSkipsUnchangedActiveAndIdleBindings() async {
        let (store, disk) = makeQueueWriteFixture()
        let active = makeSession(id: "active", projectID: "sample", title: "Queue",
                                 status: "running", source: "codex", activeTurnID: "current")
        let idle = makeSession(id: "active", projectID: "sample", title: "Queue",
                               status: "completed", source: "codex")
        var waiting = waitingEntry()
        store.sessions = [active]
        store.queuedRunningTurnsBySessionID["active"] = [waiting]
        await store.reconcilePersistedQueuedTurns()
        XCTAssertEqual(disk.attempts, 0)
        waiting.expectedTurnID = "previous"
        store.queuedRunningTurnsBySessionID["active"] = [waiting]
        await store.reconcilePersistedQueuedTurns()
        waiting.expectedTurnID = "current"
        XCTAssertEqual(disk.savedQueues, [[waiting]])
        store.sessions = [idle]
        await store.reconcilePersistedQueuedTurns()
        await store.reconcilePersistedQueuedTurns()
        waiting.expectedTurnID = nil
        XCTAssertEqual(disk.savedQueues.last, [waiting])
        XCTAssertEqual(disk.attempts, 2)
        waiting.waitsForAcceptedTurnStart = true
        waiting.blockedCompletionID = "previous"
        store.queuedRunningTurnsBySessionID["active"] = [waiting]
        await store.reconcilePersistedQueuedTurns()
        XCTAssertEqual(store.queuedTurns(sessionID: "active"), [waiting])
        XCTAssertEqual(disk.attempts, 2)
    }

    func testQueueTrayLookupFollowsTranscriptReplacementAndProfile() {
        let (store, _) = makeQueueWriteFixture()
        store.selectedSessionID = "active"
        var sending = waitingEntry()
        sending.dispatchState = .dispatching
        store.queuedRunningTurnsBySessionID["active"] = [sending]
        let history = store.conversationStore
        history.activate(profileID: "first")
        history.appendLocalUser("copy", sessionID: "active", clientMessageID: sending.clientMessageID)
        XCTAssertTrue(store.selectedComposerTrayQueuedTurns.isEmpty)
        history.activate(profileID: "second")
        XCTAssertEqual(store.selectedComposerTrayQueuedTurns, [sending])
        history.activate(profileID: "first")
        XCTAssertTrue(store.selectedComposerTrayQueuedTurns.isEmpty)
        history.reset(sessionID: "active")
        XCTAssertEqual(store.selectedComposerTrayQueuedTurns, [sending])
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testDeletingLastQueuedItemRestoresStartedTurnWhenSaveFails() {
        let (store, disk) = makeQueueWriteFixture()
        let entry = waitingEntry()
        store.queuedRunningTurnsBySessionID["active"] = [entry]
        store.queuedTurnStartedIDBySessionID["active"] = "current"
        store.pendingQueueHistoryChecks.runningTurnBySessionID["active"] = "current"
        disk.failOnAttempt = 1

        XCTAssertFalse(store.deleteQueuedTurn(clientMessageID: entry.id))
        XCTAssertEqual(store.queuedTurns(sessionID: "active"), [entry])
        XCTAssertEqual(store.queuedTurnStartedIDBySessionID["active"], "current")
        XCTAssertEqual(store.pendingQueueHistoryChecks.runningTurnBySessionID["active"], "current")
        XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
        XCTAssertTrue(store.deleteQueuedTurn(clientMessageID: entry.id))
        XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty)
        XCTAssertNil(store.queuedTurnStartedIDBySessionID["active"])
        XCTAssertNil(store.pendingQueueHistoryChecks.runningTurnBySessionID["active"])
        XCTAssertNil(store.queuedTurnStorageErrorMessage)
    }

    func testQueueWritesSkipIrrelevantRejectionsAndUnchangedEdits() {
        let (store, disk) = makeQueueWriteFixture()
        let first = waitingEntry("first")
        var second = waitingEntry("second")
        second.lastError = "try again"
        store.selectedSessionID = "active"
        store.queuedRunningTurnsBySessionID["active"] = [first, second]
        store.preservePermissionTurnRetryRequirementAfterRejection(sessionID: "active", clientMessageID: "absent")
        XCTAssertTrue(store.moveSelectedQueuedTurns(fromOffsets: IndexSet(integer: 0), toOffset: 1))
        XCTAssertTrue(store.moveSelectedQueuedTurns(fromOffsets: IndexSet(integersIn: 0..<2), toOffset: 0))
        XCTAssertTrue(store.updateQueuedTurn(clientMessageID: first.id, payload: first.payload))
        XCTAssertEqual(disk.attempts, 0)

        // Clearing an earlier failure is a real edit even if the text is unchanged.
        XCTAssertTrue(store.updateQueuedTurn(clientMessageID: second.id, payload: second.payload))
        XCTAssertEqual(disk.attempts, 1)
        XCTAssertNil(disk.savedQueues.last?.last?.lastError)
        XCTAssertTrue(store.moveSelectedQueuedTurns(fromOffsets: IndexSet(integer: 1), toOffset: 0))
        XCTAssertEqual(disk.savedQueues.last?.map(\.clientMessageID), ["second", "first"])
    }

    func testQueueRejectsMisplacedEntriesAndDuplicateIdentifiers() throws {
        let (store, disk) = makeQueueWriteFixture()
        let profile = store.appStore.notificationRoutingProfileID
        let entry = waitingEntry()
        for queue in [["other": [entry]], ["active": [entry, entry]]] {
            disk.initial = QueuedTurnProfileSnapshot(profileID: profile, queuesBySessionID: queue)
            store.reloadQueuedTurns()
            XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
            XCTAssertTrue(store.queuedRunningTurnsBySessionID.isEmpty)
            XCTAssertThrowsError(try store.persistQueuedTurns())
            XCTAssertEqual(disk.attempts, 0)
        }
        disk.initial = QueuedTurnProfileSnapshot(profileID: profile, queuesBySessionID: ["active": [entry]])
        store.reloadQueuedTurns()
        XCTAssertNil(store.queuedTurnStorageErrorMessage)
        XCTAssertEqual(store.queuedTurns(sessionID: "active"), [entry])
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testImageQueueUsesPlainV1JSONAndPreservesUnusualURLs() throws {
        let disk = FileQueuedTurnStore(directoryURL: try isolatedQueueFolder())
        let base = "data:image/jpeg;base64," + String(repeating: "AbCd0+/=", count: 32 * 1_024)
        let escaped = [base + "\"", base + "\\", base + "\n", base + "\0", base + "🐈"]
        let mixed: [CodexAppServerUserInput] = [.image(url: base, detail: .high), .text("先看图\n第二行")]
            + escaped.map { .image(url: $0) } + [.image(url: base, detail: .low)]
        for text in ["ordinary", "__mimi_queue_image_0", "\"__mimi_queue_image_1\"", "__mimi_queue_image_not_an_index"] {
            var first = waitingEntry("a")
            first.payload = .init(input: mixed)
            first.lastError = text
            let second = QueuedTurnEntry(
                sessionID: "中文 \"other\"", payload: .init(input: [.text(text), .image(url: base + "A")]),
                clientMessageID: "b", intent: .plan, dispatchState: .needsConfirmation
            )
            let profile = QueuedTurnProfileSnapshot(
                profileID: "sample", queuesBySessionID: [first.sessionID: [first], second.sessionID: [second]]
            )
            try disk.save(profile)
            let data = try Data(contentsOf: disk.fileURL(profileID: profile.profileID))
            // Compare the entire wire object, not just what our Codable model happens to read.
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
            let original = try JSONEncoder().encode(profile)
            let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? NSDictionary)
            XCTAssertTrue(json.isEqual(expected))
            XCTAssertTrue(try JSONDecoder().decode(QueuedTurnProfileSnapshot.self, from: data) == profile)
            XCTAssertTrue(try disk.load(profileID: profile.profileID) == profile)
        }
    }

    func testImageQueueExactByteLimitAndOversizeNeverReplaceLastGoodFile() throws {
        let directory = try isolatedQueueFolder()
        var entry = waitingEntry("image")
        let url = "data:image/png;base64," + String(repeating: "A+/a", count: 80 * 1_024)
        entry.payload = .init(input: [.text("图"), .image(url: url)])
        let profile = QueuedTurnProfileSnapshot(profileID: "test", queuesBySessionID: ["active": [entry]])
        let reference = JSONEncoder()
        reference.outputFormatting = [.withoutEscapingSlashes]
        let bytes = try reference.encode(profile).count
        let disk = FileQueuedTurnStore(directoryURL: directory, maximumEncodedByteCount: bytes)
        try disk.save(profile)
        let file = disk.fileURL(profileID: profile.profileID)
        let previous = try Data(contentsOf: file)
        XCTAssertEqual(previous.count, bytes)
        XCTAssertTrue(try disk.load(profileID: profile.profileID) == profile)
        for limit in [bytes - 1, 256, 0] {
            let smaller = FileQueuedTurnStore(directoryURL: directory, maximumEncodedByteCount: limit)
            XCTAssertThrowsError(try smaller.save(profile)) { error in
                guard case QueuedTurnStoreError.storageTooLarge(let allowed) = error else {
                    return XCTFail("Unexpected storage error")
                }
                XCTAssertEqual(allowed, limit)
            }
            XCTAssertTrue(try Data(contentsOf: file) == previous)
        }
    }

    func testEditingQueuedTextPreservesExactBytesDespiteUnicodeEquivalence() {
        let (store, disk) = makeQueueWriteFixture()
        var first = waitingEntry()
        first.payload = .init(prompt: "café")
        store.queuedRunningTurnsBySessionID["active"] = [first]
        let edited = "cafe\u{301}"
        XCTAssertTrue(store.updateQueuedTurn(clientMessageID: first.id, payload: .init(prompt: edited)))
        XCTAssertEqual(disk.attempts, 1)
        XCTAssertEqual(disk.savedQueues.last?.first?.payload.textPrompt.utf8.map { $0 }, Array(edited.utf8))
    }
}

@MainActor
extension ConversationDataFlowTests {
    private func idleSubmissionFixture(
        owner: SessionID = "active",
        state: QueuedTurnDispatchState = .needsConfirmation,
        readError: Error? = CocoaError(.fileReadNoPermission),
        rejectRepair: Bool = false
    ) -> (SessionStore, QueueWriteRecorder, MockSessionStoreClient, MockWebSocketClient) {
        let app = makeIsolatedAppStore()
        let project = makeProject(id: "sample")
        let session = makeSession(id: "active", projectID: project.id, title: "Idle",
                                  status: "completed", source: "codex", resumeID: "active")
        let old = QueuedTurnEntry(
            sessionID: owner, payload: .init(prompt: "older"), clientMessageID: "older",
            intent: .standard, dispatchState: state
        )
        let disk = QueueWriteRecorder()
        disk.initial = .init(profileID: app.notificationRoutingProfileID, queuesBySessionID: [owner: [old]])
        disk.readError = readError
        disk.rejectWrites = rejectRepair
        let client = MockSessionStoreClient(projects: [project], sessions: [session], messagesResult: [])
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            queuedTurnStore: disk, clientFactory: { client }, webSocketFactory: { socket }
        )
        store.projects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        return (store, disk, client, socket)
    }

    private var idleSubmissionPayload: CodexAppServerTurnPayload {
        var payload = CodexAppServerTurnPayload(prompt: "newer")
        payload.options.runtimeProvider = "codex"
        payload.options.modelSelectionPolicy = .allowUnlisted
        payload.options.model = "offline"
        return payload
    }

    func testIdleMessageAndGoalRecoverQueueBeforeResuming() async throws {
        for goal in [false, true] {
            let (store, disk, client, socket) = idleSubmissionFixture()
            XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
            func submit() async -> Bool {
                if goal { return await store.startGoalTurn(payload: idleSubmissionPayload, objective: "keep order") }
                return await store.sendTurn(idleSubmissionPayload)
            }

            let locked = await submit()
            XCTAssertFalse(locked)
            XCTAssertTrue(client.createPayloads.isEmpty)
            XCTAssertTrue(socket.sentTurns.isEmpty)
            XCTAssertEqual(disk.attempts, 0)
            XCTAssertEqual(disk.loads, 2)

            disk.readError = nil
            let enqueued = await submit()
            XCTAssertTrue(enqueued)
            XCTAssertTrue(client.createPayloads.isEmpty)
            XCTAssertTrue(socket.sentTurns.isEmpty)
            XCTAssertNil(store.queuedTurnStorageErrorMessage)
            XCTAssertEqual(disk.loads, 3)
            XCTAssertEqual(disk.attempts, 1)
            let queue = try XCTUnwrap(disk.savedQueues.last)
            XCTAssertEqual(queue.map(\.previewText), ["older", "newer"])
            XCTAssertEqual(queue.map(\.dispatchState), [.needsConfirmation, .waiting])
            XCTAssertEqual(queue.last?.intent, goal ? .goal(objective: "keep order", tokenBudget: nil) : .standard)
        }
    }

    func testIdleFailedMessageRetryRecoversQueueBeforeResuming() async throws {
        let (store, disk, client, socket) = idleSubmissionFixture()
        let payload = idleSubmissionPayload
        store.conversationStore.appendLocalUser(
            payload.previewText, sessionID: "active", clientMessageID: "retry",
            sendStatus: .failed, turnPayload: payload
        )
        let failed = try XCTUnwrap(store.conversationStore.messages(for: "active").first)
        let locked = await store.retryFailedUserMessage(failed)
        XCTAssertFalse(locked)
        XCTAssertEqual(disk.attempts, 0)
        disk.readError = nil
        let accepted = await store.retryFailedUserMessage(failed)
        XCTAssertTrue(accepted)
        XCTAssertTrue(client.createPayloads.isEmpty)
        XCTAssertTrue(socket.sentTurns.isEmpty)
        XCTAssertEqual(disk.savedQueues.last?.map(\.clientMessageID), ["older", "retry"])
    }

    func testIdleRecoveryDoesNotQueueBehindAnotherSessionOrRereadHealthyStorage() async {
        for failedAtStartup in [true, false] {
            let (store, disk, client, _) = idleSubmissionFixture(
                owner: "other", readError: failedAtStartup ? CocoaError(.fileReadNoPermission) : nil
            )
            disk.readError = nil
            _ = await store.sendTurn(idleSubmissionPayload)
            XCTAssertEqual(client.createPayloads.map(\.resumeID), ["active"])
            XCTAssertEqual(disk.loads, failedAtStartup ? 2 : 1)
            XCTAssertEqual(disk.attempts, 0)
            XCTAssertEqual(store.queuedTurns(sessionID: "other").map(\.clientMessageID), ["older"])
        }
    }

    func testRepairWriteFailureOnlyBlocksSessionsWithRecoveredState() async throws {
        for owner in ["active", "other"] {
            let (store, disk, client, socket) = idleSubmissionFixture(
                owner: owner, state: .dispatching, readError: nil, rejectRepair: true
            )
            XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
            _ = await store.sendTurn(idleSubmissionPayload)
            XCTAssertEqual(client.createPayloads.count, owner == "active" ? 0 : 1)
            XCTAssertTrue(socket.sentTurns.isEmpty)
            XCTAssertEqual(disk.attempts, 2)
            XCTAssertTrue(disk.savedQueues.isEmpty)
            if owner == "active" {
                disk.rejectWrites = false
                let sent = await store.sendTurn(idleSubmissionPayload)
                XCTAssertTrue(sent)
                XCTAssertEqual(disk.savedQueues.first?.map(\.dispatchState), [.needsConfirmation])
                XCTAssertEqual(disk.savedQueues.last?.map(\.dispatchState), [.needsConfirmation, .waiting])
                XCTAssertTrue(client.createPayloads.isEmpty)
            }
        }
    }

    func testUnusableQueueStaysReadOnlyWithoutLockingIdleConversations() async {
        let failures: [Error] = [
            QueuedTurnStoreError.unsupportedVersion(99),
            CocoaError(.fileReadCorruptFile),
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "corrupt fixture"))
        ]
        for failure in failures {
            let (store, disk, client, _) = idleSubmissionFixture(readError: failure)
            _ = await store.sendTurn(idleSubmissionPayload)
            XCTAssertEqual(client.createPayloads.map(\.resumeID), ["active"])
            XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
            XCTAssertThrowsError(try store.persistQueuedTurns())
            XCTAssertEqual(disk.attempts, 0)
        }
    }

    func testIdleQueueRecoveryRequiresCurrentProfileAndSkipsNewThreads() async {
        let (store, disk, client, _) = idleSubmissionFixture()
        XCTAssertTrue(store.prepareQueuedSubmission(for: nil, delivery: .queued))
        XCTAssertTrue(store.prepareQueuedSubmission(for: store.selectedSession, delivery: .guided))
        store.currentQueuedTurnProfileID = "another"
        disk.readError = nil
        let sent = await store.sendTurn(idleSubmissionPayload)
        XCTAssertFalse(sent)
        XCTAssertEqual(disk.loads, 1)
        XCTAssertTrue(client.createPayloads.isEmpty)
        XCTAssertEqual(disk.attempts, 0)
    }

    func testRecoveryWriteFailureProtectsBothKindsOfPermissionBoundary() {
        for pending in [true, false] {
            let (store, disk, client, _) = idleSubmissionFixture(
                owner: "other", state: .dispatching, readError: nil, rejectRepair: true
            )
            let boundary = PendingPermissionTurnBoundary(
                sessionID: "active", clientMessageID: "permission",
                permissionSelection: ComposerState().permissionSelectionSnapshot()
            )
            if pending {
                disk.initial?.pendingPermissionTurnBoundariesBySessionID["active"] = [boundary]
            } else {
                disk.initial?.permissionTurnRetryRequirementsByClientMessageID["permission"] = boundary
            }
            XCTAssertFalse(store.prepareQueuedSubmission(for: store.selectedSession, delivery: .queued))
            XCTAssertTrue(client.createPayloads.isEmpty)
            XCTAssertTrue(disk.savedQueues.isEmpty)
            disk.rejectWrites = false
            XCTAssertTrue(store.prepareQueuedSubmission(for: store.selectedSession, delivery: .queued))
            XCTAssertEqual(store.hasQueuedTurnBarrier("active"), pending)
            if !pending {
                XCTAssertEqual(store.permissionTurnRetryRequirementsByClientMessageID["permission"], boundary)
            }
        }
    }

    func testLockedQueueDoesNotBlockCreatingAnUnrelatedThread() async {
        let (store, disk, client, _) = idleSubmissionFixture()
        store.selectedSessionID = nil
        _ = await store.sendTurn(idleSubmissionPayload)
        XCTAssertEqual(client.createPayloads.map(\.resumeID), [""])
        XCTAssertEqual(disk.loads, 1)
        XCTAssertEqual(disk.attempts, 0)
        XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
    }
}

extension ConversationDataFlowTests {
    func testQueueRepairAtByteLimitStillAllowsSafeReduction() throws {
        for hasAttemptTime in [true, false] {
            let directory = try isolatedQueueFolder()
            let app = makeIsolatedAppStore()
            let profile = app.notificationRoutingProfileID
            var interrupted = waitingEntry("uncertain")
            interrupted.payload = .init(prompt: String(repeating: "A", count: 900))
            interrupted.dispatchState = .dispatching
            interrupted.lastAttemptAt = hasAttemptTime ? Date(timeIntervalSince1970: 50) : nil
            interrupted.expectedTurnID = nil
            var receipt = waitingEntry("accepted")
            receipt.dispatchState = .dispatching
            receipt.serverSubmissionID = "already-accepted"
            let remaining = waitingEntry("following")
            let boundary = PendingPermissionTurnBoundary(
                sessionID: "active", clientMessageID: interrupted.id,
                permissionSelection: ComposerState().permissionSelectionSnapshot()
            )
            let snapshot = QueuedTurnProfileSnapshot(
                profileID: profile, queuesBySessionID: ["active": [interrupted, receipt, remaining]],
                pendingPermissionTurnBoundariesBySessionID: ["active": [boundary]]
            )
            let disk = FileQueuedTurnStore(directoryURL: directory)
            try disk.save(snapshot)
            let url = disk.fileURL(profileID: profile)
            let original = try Data(contentsOf: url)
            let full = FileQueuedTurnStore(directoryURL: directory, maximumEncodedByteCount: original.count)
            let socket = MockWebSocketClient()
            func open() -> SessionStore {
                SessionStore(
                    appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                    queuedTurnStore: full, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
                    webSocketFactory: { socket }
                )
            }
            let store = open()
            let queue = store.queuedTurns(sessionID: "active")
            XCTAssertEqual(queue.map(\.id), [interrupted.id, receipt.id, remaining.id])
            XCTAssertEqual(queue.map(\.dispatchState), [.needsConfirmation, .dispatching, .waiting])
            XCTAssertEqual(queue.first?.lastAttemptAt, interrupted.lastAttemptAt)
            XCTAssertEqual(queue.first?.payload, interrupted.payload)
            XCTAssertEqual(store.pendingPermissionTurnBoundariesBySessionID["active"], [boundary])
            XCTAssertTrue(store.hasQueuedTurnBarrier("active"))
            XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
            XCTAssertTrue(try Data(contentsOf: url) == original)
            store.sessions = [
                makeSession(id: "active", projectID: "sample", title: "Queue", status: "completed", source: "codex")
            ]
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
            XCTAssertTrue(socket.sentTurns.isEmpty)
            let larger = CodexAppServerTurnPayload(prompt: String(repeating: "A", count: 1_400))
            XCTAssertFalse(store.updateQueuedTurn(clientMessageID: interrupted.id, payload: larger))
            XCTAssertEqual(store.queuedTurns(sessionID: "active"), queue)
            XCTAssertTrue(try Data(contentsOf: url) == original)

            let reopened = open()
            XCTAssertEqual(reopened.queuedTurns(sessionID: "active"), queue)
            XCTAssertTrue(reopened.updateQueuedTurn(clientMessageID: interrupted.id, payload: .init(prompt: "short")))
            XCTAssertNil(reopened.queuedTurnStorageErrorMessage)
            let persisted = try full.load(profileID: profile)
            let rows = try XCTUnwrap(persisted.queuesBySessionID["active"])
            XCTAssertEqual(rows.first?.dispatchState, .needsConfirmation)
            XCTAssertEqual(rows.first?.payload.textPrompt, "short")
            XCTAssertEqual(Array(rows.dropFirst()), [receipt, remaining])
            XCTAssertEqual(persisted.pendingPermissionTurnBoundariesBySessionID["active"], [boundary])
            XCTAssertEqual(open().queuedTurns(sessionID: "active"), rows)
            XCTAssertTrue(socket.sentTurns.isEmpty)
        }
    }

    func testDeletingInterruptedItemAtByteLimitPreservesUnrelatedQueue() throws {
        let directory = try isolatedQueueFolder()
        let app = makeIsolatedAppStore()
        let profile = app.notificationRoutingProfileID
        var interrupted = waitingEntry("uncertain")
        interrupted.dispatchState = .dispatching
        let other = QueuedTurnEntry(
            sessionID: "other", payload: .init(prompt: "keep"), clientMessageID: "other-message", intent: .standard
        )
        let disk = FileQueuedTurnStore(directoryURL: directory)
        try disk.save(.init(profileID: profile, queuesBySessionID: ["active": [interrupted], "other": [other]]))
        let bytes = try Data(contentsOf: disk.fileURL(profileID: profile))
        let full = FileQueuedTurnStore(directoryURL: directory, maximumEncodedByteCount: bytes.count)
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            queuedTurnStore: full, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        XCTAssertTrue(store.deleteQueuedTurn(clientMessageID: interrupted.id))
        XCTAssertEqual(try full.load(profileID: profile).queuesBySessionID, ["other": [other]])
        XCTAssertNil(store.queuedTurnStorageErrorMessage)
    }
}

extension ConversationDataFlowTests {
    func testAFullQueueWithSeveralInterruptionsCanBeReducedOneRowAtATime() throws {
        let directory = try isolatedQueueFolder()
        let app = makeIsolatedAppStore()
        let profile = app.notificationRoutingProfileID
        let disk = FileQueuedTurnStore(directoryURL: directory)
        let items = (0..<12).map { n in
            QueuedTurnEntry(
                sessionID: "group-\(n)", payload: .init(prompt: "next"), clientMessageID: "item-\(n)",
                intent: .standard, dispatchState: .dispatching, lastAttemptAt: Date(timeIntervalSince1970: 10)
            )
        }
        let queues = Dictionary(uniqueKeysWithValues: items.map { ($0.sessionID, [$0]) })
        try disk.save(.init(profileID: profile, queuesBySessionID: queues))
        let url = disk.fileURL(profileID: profile)
        let bytes = try Data(contentsOf: url)
        let full = FileQueuedTurnStore(directoryURL: directory, maximumEncodedByteCount: bytes.count)
        func open() -> SessionStore {
            SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: full, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
            )
        }
        let first = open()
        XCTAssertTrue(try Data(contentsOf: url) == bytes)
        XCTAssertEqual(first.queuedRunningTurnsBySessionID.count, items.count)
        XCTAssertTrue(first.deleteQueuedTurn(clientMessageID: items[0].id))
        let smaller = try Data(contentsOf: url)
        XCTAssertLessThan(smaller.count, bytes.count)
        let reopened = open()
        XCTAssertTrue(reopened.queuedTurns(sessionID: items[0].sessionID).isEmpty)
        for item in items.dropFirst() {
            let row = try XCTUnwrap(reopened.queuedTurns(sessionID: item.sessionID).first)
            XCTAssertEqual(row.id, item.id)
            XCTAssertEqual(row.payload, item.payload)
            XCTAssertEqual(row.lastAttemptAt, item.lastAttemptAt)
            XCTAssertEqual(row.dispatchState, .needsConfirmation)
        }
        XCTAssertTrue(reopened.deleteQueuedTurn(clientMessageID: items[1].id))
        XCTAssertEqual(try full.load(profileID: profile).queuesBySessionID.count, items.count - 2)
        let edited = items[2]
        XCTAssertTrue(reopened.updateQueuedTurn(clientMessageID: edited.id, payload: .init(prompt: "changed")))
        let afterEdit = try full.load(profileID: profile).queuesBySessionID[edited.sessionID]?.first
        XCTAssertEqual(afterEdit?.dispatchState, .needsConfirmation)
        XCTAssertEqual(afterEdit?.payload.textPrompt, "changed")
        let afterRestart = open()
        XCTAssertEqual(afterRestart.queuedTurns(sessionID: edited.sessionID).first, afterEdit)
        for item in items.dropFirst(3) {
            XCTAssertEqual(afterRestart.queuedTurns(sessionID: item.sessionID).first?.dispatchState, .needsConfirmation)
            XCTAssertTrue(afterRestart.deleteQueuedTurn(clientMessageID: item.id))
        }
        XCTAssertNil(afterRestart.queuedTurnStorageErrorMessage)
        XCTAssertEqual(try full.load(profileID: profile).queuesBySessionID.count, 1)
        XCTAssertEqual(open().queuedTurns(sessionID: edited.sessionID).first, afterEdit)
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testGuidanceHonorsPermissionBoundariesDuringQueueRepair() async throws {
        try await checkGuidanceDuringRepair(goal: false)
    }

    func testGoalGuidanceChecksPermissionsBeforeWritingTheGoal() async throws {
        try await checkGuidanceDuringRepair(goal: true)
    }

    private func checkGuidanceDuringRepair(goal: Bool) async throws {
        for path in [
            "read", "corrupt", "future", "oversize", "owner", "decode",
            "repair", "repaired", "healthy", "other", "ordinary", "fresh"
        ] {
            let (store, disk, client, socket) = idleSubmissionFixture(
                owner: "other", state: .dispatching, readError: nil, rejectRepair: true
            )
            let running = makeSession(
                id: "active", projectID: "sample", title: "Running", status: "running",
                source: "codex", activeTurnID: "current"
            )
            store.sessions = [running]
            store.webSocket = socket
            store.webSocketStatus = .connected
            store.connectedHostScope = store.appStore.activeHostScope
            store.connectedSessionID = running.id
            let owner = path == "other" ? "other" : running.id
            var composer = ComposerState()
            composer.applyPermissionMode(.readOnly, sessionIsRunning: true)
            let permission = composer.permissionSelectionSnapshot()
            XCTAssertTrue(permission.requiresNewTurn)
            let boundary = PendingPermissionTurnBoundary(
                sessionID: owner, clientMessageID: "permission",
                permissionSelection: permission
            )
            if path != "ordinary" && path != "fresh" {
                disk.initial?.pendingPermissionTurnBoundariesBySessionID[owner] = [boundary]
            }
            if path == "read" { disk.readError = CocoaError(.fileReadNoPermission) }
            if path == "corrupt" { disk.readError = CocoaError(.fileReadCorruptFile) }
            if path == "future" { disk.readError = QueuedTurnStoreError.unsupportedVersion(99) }
            if path == "oversize" { disk.readError = QueuedTurnStoreError.storageTooLarge(maximumBytes: 512) }
            if path == "owner" { disk.readError = QueuedTurnStoreError.invalidProfile }
            if path == "decode" {
                disk.readError = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "invalid"))
            }
            if path == "healthy" || path == "fresh" { disk.rejectWrites = false }
            store.reloadQueuedTurns()
            XCTAssertEqual(store.queuedTurnStorageErrorMessage == nil, path == "healthy" || path == "fresh", path)
            let known = ["repair", "repaired", "healthy"].contains(path)
            XCTAssertEqual(store.hasPendingPermissionTurnBoundaryForSelectedSession, known, path)
            if path == "repaired" { disk.rejectWrites = false }

            let selection = path == "fresh" ? permission : nil
            let sent: Bool
            if goal {
                sent = await store.startGoalTurn(
                    payload: .init(prompt: "adjust"), objective: "adjust", runningDelivery: .guided,
                    permissionSelection: selection
                )
            } else {
                sent = await store.sendTurn(
                    .init(prompt: "adjust"), runningDelivery: .guided, permissionSelection: selection
                )
            }
            let allowed = path == "other" || path == "ordinary"
            XCTAssertEqual(sent, allowed, path)
            XCTAssertEqual(client.requestedThreadGoalSets.count, goal && allowed ? 1 : 0, path)
            XCTAssertEqual(socket.sentGuidance.count, allowed ? 1 : 0, path)
            XCTAssertTrue(socket.sentTurns.isEmpty, path)
            XCTAssertTrue(client.createPayloads.isEmpty, path)
            if path == "repaired" {
                XCTAssertEqual(store.pendingPermissionTurnBoundariesBySessionID[running.id], [boundary])
            }
        }
    }

    func testLiveInterruptedQueueAtCapacityKeepsVisibleConfirmation() throws {
        for failure in [false, true] {
            let directory = try isolatedQueueFolder()
            let app = makeIsolatedAppStore()
            let profile = app.notificationRoutingProfileID
            var interrupted = waitingEntry("live")
            interrupted.payload = .init(prompt: String(repeating: "B", count: 800))
            interrupted.dispatchState = .dispatching
            interrupted.expectedTurnID = nil
            interrupted.lastAttemptAt = Date(timeIntervalSince1970: 9)
            var accepted = waitingEntry("accepted")
            accepted.dispatchState = .dispatching
            accepted.serverSubmissionID = "receipt"
            let snapshot = QueuedTurnProfileSnapshot(
                profileID: profile, queuesBySessionID: ["active": [interrupted, accepted]]
            )
            let plain = FileQueuedTurnStore(directoryURL: directory)
            try plain.save(snapshot)
            let size = try Data(contentsOf: plain.fileURL(profileID: profile)).count
            let limited = FileQueuedTurnStore(directoryURL: try isolatedQueueFolder(), maximumEncodedByteCount: size)
            let file = limited.fileURL(profileID: profile)
            let socket = MockWebSocketClient()
            func open() -> SessionStore {
                SessionStore(
                    appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                    queuedTurnStore: limited, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
                    webSocketFactory: { socket }
                )
            }
            let store = open()
            store.selectedSessionID = "active"
            XCTAssertTrue(store.mutateAndPersistQueuedTurns {
                store.queuedRunningTurnsBySessionID["active"] = [interrupted, accepted]
            })
            let original = try Data(contentsOf: file)
            XCTAssertEqual(original.count, size)
            XCTAssertNil(store.queuedTurnStorageErrorMessage)
            store.conversationStore.appendLocalUser("copy", sessionID: "active", clientMessageID: interrupted.id)
            XCTAssertEqual(store.selectedComposerTrayQueuedTurns.map(\.id), [accepted.id])
            let note = String(repeating: "uncertain ", count: 14)
            if failure {
                XCTAssertTrue(store.handleQueuedSendFailure(clientMessageID: interrupted.id, sessionID: "active", message: note))
            } else {
                store.markDispatchingQueuedTurnsNeedsConfirmation(sessionID: "active", message: note)
            }
            XCTAssertEqual(store.selectedQueuedTurns.first?.dispatchState, .needsConfirmation)
            XCTAssertEqual(store.selectedComposerTrayQueuedTurns.map(\.id), [interrupted.id, accepted.id])
            XCTAssertEqual(store.selectedQueuedTurns.last, accepted)
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
            XCTAssertTrue(socket.sentTurns.isEmpty)
            XCTAssertEqual(open().queuedTurns(sessionID: "active").first?.dispatchState, .needsConfirmation)
            XCTAssertTrue(store.updateQueuedTurn(clientMessageID: interrupted.id, payload: .init(prompt: "short")))
            XCTAssertEqual(open().queuedTurns(sessionID: "active").first?.payload.textPrompt, "short")
            XCTAssertTrue(socket.sentTurns.isEmpty)
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testLiveInterruptedQueueRollsBackOrdinaryWriteErrors() {
        let (store, disk) = makeQueueWriteFixture()
        var first = waitingEntry("interrupted")
        first.dispatchState = .dispatching
        let second = waitingEntry("waiting")
        var accepted = waitingEntry("accepted")
        accepted.dispatchState = .dispatching
        accepted.serverSubmissionID = "receipt"
        let original = [first, second, accepted]
        store.queuedRunningTurnsBySessionID["active"] = original
        disk.rejectWrites = true
        store.markDispatchingQueuedTurnsNeedsConfirmation(sessionID: "active", message: "lost")
        XCTAssertEqual(store.queuedTurns(sessionID: "active"), original)
        XCTAssertEqual(disk.attempts, 1)
        XCTAssertTrue(disk.savedQueues.isEmpty)
        XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
        disk.rejectWrites = false
        store.markDispatchingQueuedTurnsNeedsConfirmation(sessionID: "active", message: "lost")
        first.dispatchState = .needsConfirmation
        first.lastError = "lost"
        XCTAssertEqual(store.queuedTurns(sessionID: "active"), [first, second, accepted])
        XCTAssertEqual(disk.savedQueues, [[first, second, accepted]])
        XCTAssertNil(store.queuedTurnStorageErrorMessage)
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testIdlePreResolvedSubmissionsRespectEarlierQueuedTurns() async throws {
        for goal in [false, true] {
            let (store, disk, client, socket) = idleSubmissionFixture()
            func submit() async -> Bool {
                if goal {
                    return await store.startGoalTurn(
                        payload: idleSubmissionPayload, objective: "keep order", runningDelivery: .guided
                    )
                }
                return await store.sendTurn(idleSubmissionPayload, runningDelivery: .guided)
            }

            let locked = await submit()
            XCTAssertFalse(locked)
            XCTAssertTrue(client.createPayloads.isEmpty)
            XCTAssertEqual(disk.attempts, 0)
            disk.readError = nil
            let saved = await submit()
            XCTAssertTrue(saved)
            XCTAssertTrue(client.createPayloads.isEmpty)
            XCTAssertTrue(client.requestedThreadGoalSets.isEmpty)
            XCTAssertTrue(socket.sentTurns.isEmpty)
            XCTAssertTrue(socket.sentGuidance.isEmpty)
            let queue = try XCTUnwrap(disk.savedQueues.last)
            XCTAssertEqual(queue.map(\.previewText), ["older", "newer"])
            XCTAssertEqual(queue.map(\.dispatchState), [.needsConfirmation, .waiting])
            XCTAssertEqual(queue.last?.intent, goal ? .goal(objective: "keep order", tokenBudget: nil) : .standard)
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testHistoryRetiresProvenRetryBeforeReleasingPermissionWait() async {
        for order in ["one", "two", "offline", "rejected", "unrelated"] {
            let session = makeSession(
                id: "active", projectID: "project", title: "Queue", status: "completed", source: "codex"
            )
            let history = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [session]))
            let socket = MockWebSocketClient()
            let disk = QueueWriteRecorder()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { history }, webSocketFactory: { socket },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            store.sessions = [session]
            store.sessionControlStateByID["active"] = .takenOver
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            var item = waitingEntry()
            item.dispatchState = .needsConfirmation
            item.expectedTurnID = nil
            store.queuedRunningTurnsBySessionID["active"] = [item]
            let boundary = PendingPermissionTurnBoundary(
                sessionID: "active", clientMessageID: "permission",
                permissionSelection: ComposerState().permissionSelectionSnapshot()
            )
            store.pendingPermissionTurnBoundariesBySessionID["active"] = [boundary]
            let recovery = Task { await store.reconcilePersistedQueuedTurns() }
            await history.waitForHistoryRequestCount(1)
            XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.id))
            XCTAssertTrue(socket.sentTurns.isEmpty)
            if order == "offline" {
                store.applyNetworkReachabilityStatus(.init(sequence: 101, status: .unknown))
                store.applyNetworkReachabilityStatus(.init(sequence: 102, status: .satisfied))
            }
            if order == "rejected" { disk.failOnAttempt = disk.attempts + 1 }
            func proof(_ id: String) -> CodexHistoryMessage {
                .init(role: "user", content: "next", createdAt: Date(timeIntervalSince1970: 1),
                      clientMessageID: id, turnID: "older")
            }
            let message = proof(order == "unrelated" ? "other" : item.id)
            if order == "two" {
                history.resolveHistoryRequest(at: 0, with: .init(
                    messages: [proof("permission")], previousCursor: "earlier", hasMoreBefore: true
                ))
                await history.waitForHistoryRequestCount(2)
                XCTAssertTrue(socket.sentTurns.isEmpty)
                history.resolveHistoryRequest(at: 1, with: .init(messages: [message]))
            } else {
                history.resolveHistoryRequest(at: 0, with: .init(messages: [proof("permission"), message]))
            }
            await recovery.value
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), order == "unrelated" ? [item.id] : [], order)
            if order == "rejected" {
                XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
                XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.dispatchState, .waiting)
            } else if order != "unrelated" {
                XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty, order)
                XCTAssertEqual(disk.savedQueues.last, [], order)
            }
            if order == "offline" || order == "rejected" {
                XCTAssertEqual(store.pendingPermissionTurnBoundariesBySessionID["active"], [boundary], order)
            } else {
                XCTAssertNil(store.pendingPermissionTurnBoundariesBySessionID["active"], order)
            }
        }
    }

    func testMissingQueueSessionResponseDoesNotOverwriteNewerStateOrRestoreDeletedWork() async {
        for path in ["existing", "removed", "route", "missing"] {
            let gate = PreparedConnectionGate()
            let previous = makeSession(
                id: "active", projectID: "project", title: "Earlier", status: "running",
                source: "codex", activeTurnID: "older"
            )
            let client = MockSessionStoreClient(
                projects: [], sessions: [], sessionHandler: { _, _ in
                    await gate.wait()
                    return SessionResponse(session: previous)
                }
            )
            let socket = MockWebSocketClient()
            let disk = QueueWriteRecorder()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { client }, webSocketFactory: { socket },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            let item = waitingEntry()
            store.queuedRunningTurnsBySessionID["active"] = [item]
            let recovery = Task { await store.reconcilePersistedQueuedTurns() }
            await gate.waitUntilStarted()
            if path == "existing" {
                store.sessions = [makeSession(
                    id: "active", projectID: "project", title: "Latest", status: "running",
                    source: "codex", activeTurnID: "current"
                )]
            } else if path == "removed" {
                XCTAssertTrue(store.deleteQueuedTurn(clientMessageID: item.id))
            } else if path == "route" {
                store.applyNetworkReachabilityStatus(.init(sequence: 103, status: .unknown))
                store.applyNetworkReachabilityStatus(.init(sequence: 104, status: .satisfied))
            }
            await gate.release()
            await recovery.value
            if path == "removed" || path == "route" {
                XCTAssertNil(store.sessionsByID["active"], path)
            } else {
                XCTAssertEqual(store.sessionsByID["active"]?.activeTurnID, path == "missing" ? "older" : "current", path)
            }
            if path == "removed" {
                XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty)
            } else {
                XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.expectedTurnID, path == "missing" ? "older" : "current", path)
            }
            XCTAssertTrue(socket.sentTurns.isEmpty)
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testAppliedFirstPageCannotSendAConfirmedRetryDuringRecovery() async {
        for order in ["same", "other", "rejected", "unrelated", "nextPage"] {
            let session = makeSession(
                id: "active", projectID: "project", title: "Queue", status: "completed", source: "codex"
            )
            let history = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [session]))
            let socket = MockWebSocketClient()
            let disk = QueueWriteRecorder()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { history }, webSocketFactory: { socket },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            store.sessions = [session]
            store.sessionControlStateByID["active"] = .takenOver
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            var item = waitingEntry()
            item.dispatchState = .needsConfirmation
            item.expectedTurnID = nil
            store.queuedRunningTurnsBySessionID["active"] = [item]
            let boundary = PendingPermissionTurnBoundary(
                sessionID: "active", clientMessageID: "permission",
                permissionSelection: ComposerState().permissionSelectionSnapshot()
            )
            store.pendingPermissionTurnBoundariesBySessionID["active"] = [boundary]
            let recovery = Task { await store.reconcilePersistedQueuedTurns() }
            await history.waitForHistoryRequestCount(1)
            XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.id))
            XCTAssertTrue(socket.sentTurns.isEmpty)
            func proof(_ id: String) -> CodexHistoryMessage {
                .init(role: "user", content: "next", createdAt: Date(timeIntervalSince1970: 1),
                      clientMessageID: id, turnID: "older")
            }
            let message = proof(order == "unrelated" ? "other" : item.id)
            let page = HistoryMessagesPage(
                messages: order == "nextPage" ? [proof("permission")] : [proof("permission"), message],
                previousCursor: order == "nextPage" ? "page2" : nil, hasMoreBefore: order == "nextPage"
            )
            if order == "rejected" { disk.rejectWrites = true }
            store.applyHistoryFirstPage(page, sessionID: order == "other" ? "elsewhere" : "active")
            if order != "unrelated" {
                XCTAssertTrue(socket.sentTurns.isEmpty, order)
            }
            if order == "same" {
                XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty, order)
                XCTAssertEqual(disk.savedQueues.last, [], order)
            } else if order == "rejected" || order == "other" {
                XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.dispatchState, .waiting, order)
                XCTAssertEqual(store.pendingPermissionTurnBoundariesBySessionID["active"], [boundary], order)
            }
            if order == "rejected" { disk.rejectWrites = false }
            history.resolveHistoryRequest(at: 0, with: .init(messages: [proof("permission"), message]))
            await recovery.value
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), order == "unrelated" ? [item.id] : [], order)
            if order != "unrelated" {
                XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty, order)
                XCTAssertEqual(disk.savedQueues.last, [], order)
            }
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testRetryMatchesDelayedUserEchoButNotAnotherSessionOrAssistant() async {
        for event in ["same", "other", "assistant", "firstSend", "differentID", "rejected"] {
            let session = makeSession(
                id: "active", projectID: "project", title: "Queue", status: "running",
                source: "codex", activeTurnID: "current"
            )
            let socket = MockWebSocketClient()
            let disk = QueueWriteRecorder()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
                webSocketFactory: { socket }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            store.sessions = [session]
            store.sessionControlStateByID["active"] = .takenOver
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            var item = waitingEntry()
            item.dispatchState = event == "firstSend" ? .waiting : .needsConfirmation
            if event != "firstSend" { item.lastAttemptAt = Date(timeIntervalSince1970: 4) }
            store.queuedRunningTurnsBySessionID["active"] = [item]
            if event != "firstSend" { XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.id)) }
            XCTAssertTrue(socket.sentTurns.isEmpty)
            let id = event == "other" ? "elsewhere" : "active"
            let key = event == "differentID" ? "another" : item.id
            let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: id)
            let message = AgentMessage(
                id: "proof", sessionID: id, clientMessageID: key, turnID: "old",
                role: event == "assistant" ? .assistant : .user, content: "next"
            )
            let meta = AgentEventMetadata(
                seq: 1, sessionID: id, turnID: "old", itemID: nil,
                messageID: "proof", clientMessageID: key, revision: nil, createdAt: nil
            )
            disk.rejectWrites = event == "rejected"
            await store.applyRuntimeEvent(.messageCompleted(message, meta), lease: lease, sendsNotification: false)
            disk.rejectWrites = false
            if event == "same" {
                XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty, event)
                XCTAssertEqual(disk.savedQueues.last, [], event)
            } else {
                XCTAssertEqual(store.queuedTurns(sessionID: "active").map(\.id), [item.id], event)
            }
            let activeLease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: "active")
            await store.applyRuntimeEvent(.turnStarted(queueEventMetadata(2)), lease: activeLease, sendsNotification: false)
            await store.applyRuntimeEvent(.turnCompleted(queueEventMetadata(3)), lease: activeLease, sendsNotification: false)
            let accepted = event == "same" || event == "rejected"
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), accepted ? [] : [item.id], event)
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testConfirmedEditsSurviveOldDeliveryProofAndSubmitUnderTheirOwnID() async throws {
        for via in ["history", "realTime", "recovery", "reopen"] {
            let session = makeSession(
                id: "active", projectID: "project", title: "Queue", status: "running",
                source: "codex", activeTurnID: "current"
            )
            let history = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [session]))
            let socket = MockWebSocketClient()
            let disk = QueueWriteRecorder()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { history }, webSocketFactory: { socket },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            store.sessions = [session]
            store.sessionControlStateByID["active"] = .takenOver
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            var old = waitingEntry()
            old.dispatchState = .needsConfirmation
            old.lastAttemptAt = Date(timeIntervalSince1970: 8)
            let next = waitingEntry("after")
            store.queuedRunningTurnsBySessionID["active"] = [old, next]
            let message = CodexHistoryMessage(
                role: "user", content: "next", createdAt: Date(timeIntervalSince1970: 1),
                clientMessageID: old.id, turnID: "older"
            )
            var recovery: Task<Void, Never>?
            if via == "recovery" {
                recovery = Task { await store.reconcilePersistedQueuedTurns() }
                await history.waitForHistoryRequestCount(1)
            }
            XCTAssertTrue(store.updateQueuedTurn(clientMessageID: old.id, payload: .init(prompt: "replacement")))
            if via == "reopen" {
                let saved = try XCTUnwrap(disk.savedQueues.last)
                let copy = try JSONDecoder().decode([QueuedTurnEntry].self, from: JSONEncoder().encode(saved))
                store.queuedRunningTurnsBySessionID["active"] = copy
            }
            if via == "realTime" {
                _ = store.handleServerQueueTurnStarted(clientMessageID: old.id, sessionID: "active", turnID: "older")
            } else if let recovery {
                history.resolveHistoryRequest(at: 0, with: .init(messages: [message]))
                await recovery.value
            } else {
                store.applyHistoryFirstPage(.init(messages: [message]), sessionID: "active")
            }
            let queue = store.queuedTurns(sessionID: "active")
            XCTAssertEqual(queue.count, 2, via)
            XCTAssertEqual(queue.first?.payload.textPrompt, "replacement", via)
            XCTAssertEqual(queue.first?.dispatchState, .needsConfirmation, via)
            XCTAssertEqual(queue.last, next, via)
            XCTAssertTrue(socket.sentTurns.isEmpty, via)
            guard let edited = queue.first, edited.payload.textPrompt == "replacement" else { continue }
            disk.rejectWrites = true
            XCTAssertFalse(store.retryQueuedTurn(clientMessageID: edited.id), via)
            XCTAssertEqual(store.queuedTurns(sessionID: "active"), queue, via)
            disk.rejectWrites = false
            XCTAssertTrue(store.retryQueuedTurn(clientMessageID: edited.id), via)
            let item = try XCTUnwrap(store.queuedTurns(sessionID: "active").first)
            XCTAssertNotEqual(item.id, old.id, via)
            XCTAssertEqual(item.payload.textPrompt, "replacement", via)
            XCTAssertTrue(socket.sentTurns.isEmpty, via)
            let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: "active")
            await store.applyRuntimeEvent(.turnStarted(queueEventMetadata(2)), lease: lease, sendsNotification: false)
            await store.applyRuntimeEvent(.turnCompleted(queueEventMetadata(3)), lease: lease, sendsNotification: false)
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [item.id], via)
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testLateProofBeforeRetrySurvivesWriteFailureOrAnOlderPage() async {
        for proof in ["start", "echo", "page", "earlier", "assistant", "wrongStart", "ack"] {
            let session = makeSession(
                id: "active", projectID: "project", title: "Queue", status: "running",
                source: "codex", activeTurnID: "current"
            )
            let history = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [session]))
            let socket = MockWebSocketClient()
            let disk = QueueWriteRecorder()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { history }, webSocketFactory: { socket },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            store.sessions = [session]
            store.sessionControlStateByID["active"] = .takenOver
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            var item = waitingEntry()
            item.dispatchState = .needsConfirmation
            item.lastAttemptAt = Date(timeIntervalSince1970: 5)
            store.queuedRunningTurnsBySessionID["active"] = [item]
            let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: "active")
            let page = HistoryMessagesPage(messages: [
                .init(role: proof == "assistant" ? "assistant" : "user",
                      content: "next", createdAt: Date(timeIntervalSince1970: 8),
                      clientMessageID: item.id, turnID: "current")
            ])
            disk.rejectWrites = ["echo", "ack", "page"].contains(proof)
            switch proof {
            case "start", "wrongStart":
                let event = AgentEventMetadata(
                    seq: 1, sessionID: "active", turnID: "current",
                    itemID: nil, messageID: nil, clientMessageID: proof == "start" ? item.id : "another",
                    revision: nil, createdAt: nil
                )
                await store.applyRuntimeEvent(.turnStarted(event), lease: lease, sendsNotification: false)
            case "earlier":
                store.historyHasMoreBeforeBySessionID["active"] = true
                store.historyPreviousCursorBySessionID["active"] = "older"
                let load = Task { await store.loadEarlierHistory(sessionID: "active") }
                await history.waitForHistoryRequestCount(1)
                history.resolveHistoryRequest(at: 0, with: page)
                await load.value
            case "echo":
                _ = store.handleServerQueueTurnStarted(
                    clientMessageID: item.id, sessionID: "active", turnID: "current"
                )
            case "ack":
                _ = store.handleQueuedSendAccepted(
                    clientMessageID: item.id, sessionID: "active", disposition: .guidance
                )
            default: store.applyHistoryFirstPage(page, sessionID: "active")
            }
            let expectRetry = ["wrongStart", "assistant"].contains(proof)
            if disk.rejectWrites {
                XCTAssertEqual(store.queuedTurns(sessionID: "active"), [item], proof)
                disk.rejectWrites = false
                _ = store.retryQueuedTurn(clientMessageID: item.id)
            } else if expectRetry {
                XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.id), proof)
            }
            XCTAssertTrue(socket.sentTurns.isEmpty, proof)
            if !expectRetry {
                XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty, proof)
                XCTAssertEqual(disk.savedQueues.last?.count, 0, proof)
            }
            await store.applyRuntimeEvent(.turnStarted(queueEventMetadata(2)), lease: lease, sendsNotification: false)
            await store.applyRuntimeEvent(.turnCompleted(queueEventMetadata(3)), lease: lease, sendsNotification: false)
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), expectRetry ? [item.id] : [], proof)
        }
    }

    func testEditedAttemptKeepsItsPermissionSnapshotAcrossRekeyAndRollback() throws {
        for stage in ["unconfirmed", "confirmed", "unchanged", "normalized"] {
            let (store, disk) = makeQueueWriteFixture()
            store.sessions = [makeSession(
                id: "active", projectID: "project", title: "Queue", status: "running",
                source: "codex", activeTurnID: "current"
            )]
            let socket = MockWebSocketClient()
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            var item = waitingEntry()
            item.dispatchState = .needsConfirmation
            item.payload = .init(prompt: "é")
            item.requiresFreshTurn = true
            item.lastError = "interrupted"
            store.queuedRunningTurnsBySessionID["active"] = [item]
            let boundary = PendingPermissionTurnBoundary(
                sessionID: "active", clientMessageID: item.id,
                permissionSelection: ComposerState().permissionSelectionSnapshot()
            )
            store.pendingPermissionTurnBoundariesBySessionID["active"] = [boundary]
            if stage == "confirmed" { XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.id)) }
            let text = stage == "normalized" ? "e\u{301}" : stage == "unchanged" ? "é" : "replacement"
            let before = store.queuedTurns(sessionID: "active")
            disk.rejectWrites = true
            if stage != "unchanged" {
                XCTAssertFalse(store.updateQueuedTurn(clientMessageID: item.id, payload: .init(prompt: text)))
                XCTAssertEqual(store.queuedTurns(sessionID: "active"), before)
                XCTAssertEqual(store.pendingPermissionTurnBoundariesBySessionID["active"], [boundary])
            }
            disk.rejectWrites = false
            XCTAssertTrue(store.updateQueuedTurn(clientMessageID: item.id, payload: .init(prompt: text)))
            if stage == "unchanged" {
                XCTAssertTrue(store.handleServerQueueTurnStarted(clientMessageID: item.id, sessionID: "active", turnID: "old"))
                XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty)
                continue
            }
            if stage != "confirmed" {
                _ = store.handleQueuedSendAccepted(clientMessageID: item.id, sessionID: "active", disposition: .guidance)
                _ = store.handleServerQueueReceiptAccepted(clientMessageID: item.id, sessionID: "active", submissionID: "old")
                store.applyHistoryFirstPage(.init(messages: [
                    .init(role: "user", content: "é", createdAt: Date(timeIntervalSince1970: 5),
                          clientMessageID: item.id, turnID: "old")
                ]), sessionID: "active")
                XCTAssertEqual(store.pendingPermissionTurnBoundariesBySessionID["active"], [boundary], stage)
                disk.rejectWrites = true
                XCTAssertFalse(store.retryQueuedTurn(clientMessageID: item.id))
                XCTAssertEqual(store.pendingPermissionTurnBoundariesBySessionID["active"], [boundary], stage)
                disk.rejectWrites = false
                XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.id))
            }
            let edited = try XCTUnwrap(store.queuedTurns(sessionID: "active").first)
            XCTAssertNotEqual(edited.id, item.id, stage)
            XCTAssertTrue(edited.payload.textPrompt.utf8.elementsEqual(text.utf8), stage)
            XCTAssertEqual(edited.requiresFreshTurn, true, stage)
            XCTAssertEqual(store.pendingPermissionTurnBoundariesBySessionID["active"], [
                .init(sessionID: "active", clientMessageID: edited.id, permissionSelection: boundary.permissionSelection)
            ], stage)
            XCTAssertFalse(store.satisfyPendingPermissionTurnBoundary(sessionID: "active", clientMessageID: item.id))
            XCTAssertTrue(store.satisfyPendingPermissionTurnBoundary(sessionID: "active", clientMessageID: edited.id))
            XCTAssertTrue(socket.sentTurns.isEmpty)
        }
    }

    func testRetryWaitsForBothOverlappingHistoryChecksBeforeDraining() async {
        for confirmed in [true, false] {
            let session = makeSession(
                id: "active", projectID: "project", title: "Queue", status: "completed", source: "codex"
            )
            let history = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [session]))
            let socket = MockWebSocketClient()
            let disk = QueueWriteRecorder()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { history }, webSocketFactory: { socket },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            store.sessions = [session]
            store.sessionControlStateByID["active"] = .takenOver
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            var item = waitingEntry()
            item.dispatchState = .needsConfirmation
            item.expectedTurnID = nil
            store.queuedRunningTurnsBySessionID["active"] = [item]
            let first = Task { await store.reconcilePersistedQueuedTurns() }
            await history.waitForHistoryRequestCount(1)
            let second = Task { await store.reconcilePersistedQueuedTurns() }
            await history.waitForHistoryRequestCount(2)
            XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.id))
            history.failHistoryRequest(at: 1, with: URLError(.timedOut))
            await second.value
            XCTAssertTrue(socket.sentTurns.isEmpty)
            let proof = CodexHistoryMessage(
                role: "user", content: "next", createdAt: Date(timeIntervalSince1970: 1),
                clientMessageID: item.id, turnID: "old"
            )
            history.resolveHistoryRequest(at: 0, with: .init(messages: confirmed ? [proof] : []))
            await first.value
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), confirmed ? [] : [item.id])
            if confirmed { XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty) }
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testSharedQueueHistoryProofPreservesSubmissionOrder() async throws {
        for mode in ["accepted", "uncertain", "lostWrite", "unknown", "different", "inFlight", "two"] {
            let (store, disk) = makeQueueWriteFixture()
            let session = makeSession(
                id: "active", projectID: "project", title: "Queue", status: "running",
                source: "codex", activeTurnID: "current"
            )
            store.sessions = [session]
            let socket = MockWebSocketClient()
            socket.turnDeliveryMode = .sharedServerQueue
            store.queuedSessionSockets[session.id] = socket
            store.queuedSessionReadyIDs.insert(session.id)
            let first = waitingEntry("first")
            let last = waitingEntry("last")
            store.queuedRunningTurnsBySessionID[session.id] = [first, last]
            store.dispatchNextQueuedRunningTurnIfIdle(sessionID: session.id)
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [first.id], mode)
            if mode == "uncertain" || mode == "two" {
                XCTAssertTrue(store.handleQueuedSendFailure(
                    clientMessageID: first.id, sessionID: session.id, message: "offline"
                ))
                if mode == "two" {
                    var second = waitingEntry("second")
                    second.dispatchState = .needsConfirmation
                    store.queuedRunningTurnsBySessionID[session.id]?.insert(second, at: 1)
                }
            } else if mode != "inFlight" {
                store.handleTurnSendOutcome(
                    clientMessageID: first.id, sessionID: session.id,
                    outcome: .serverQueued(submissionID: "receipt", startedTurnID: nil)
                )
                XCTAssertEqual(store.queuedTurns(sessionID: session.id).first?.serverSubmissionID, "receipt", mode)
            }
            func message(_ id: String) -> CodexHistoryMessage {
                .init(role: "user", content: "next", createdAt: Date(timeIntervalSince1970: 7),
                      clientMessageID: id, turnID: "current")
            }
            let page = HistoryMessagesPage(messages: mode == "two" ? [message(first.id), message("second")]
                : [message(mode == "unknown" ? "unknown" : first.id)])
            disk.rejectWrites = mode == "lostWrite"
            store.applyHistoryFirstPage(page, sessionID: mode == "different" ? "other" : session.id)
            if mode == "unknown" || mode == "different" || mode == "lostWrite" {
                XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [first.id], mode)
                XCTAssertEqual(store.queuedTurns(sessionID: session.id).map(\.id), [first.id, last.id], mode)
                if mode != "lostWrite" { continue }
                disk.rejectWrites = false
                store.applyHistoryFirstPage(page, sessionID: session.id)
            }
            if mode == "inFlight" {
                XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [first.id], mode)
                _ = store.handleServerQueueTurnStarted(
                    clientMessageID: first.id, sessionID: session.id, turnID: "current"
                )
                XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [first.id], mode)
                store.handleTurnSendOutcome(
                    clientMessageID: first.id, sessionID: session.id,
                    outcome: .serverQueued(submissionID: "receipt", startedTurnID: nil)
                )
            }
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [first.id, last.id], mode)
            _ = store.handleServerQueueTurnStarted(clientMessageID: first.id, sessionID: session.id, turnID: "current")
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [first.id, last.id], mode)
            XCTAssertEqual(store.queuedTurns(sessionID: session.id).map(\.id), [last.id], mode)
            XCTAssertEqual(disk.savedQueues.last?.first?.dispatchState, .dispatching, mode)
            XCTAssertEqual(store.queuedServerSubmissionAwaitingOutcomeBySessionID[session.id], last.id, mode)
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testOverlappingRecoveryOnlyUsesCurrentDispatchDecision() async {
        for mode in ["new", "stale", "cancel", "staleProof", "cancelProof", "staleOnly", "cancelOnly", "staleAgain"] {
            let confirmed = mode.hasSuffix("Proof")
            let session = makeSession(
                id: "active", projectID: "project", title: "Queue", status: "completed", source: "codex"
            )
            let history = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [session]))
            let socket = MockWebSocketClient()
            let disk = QueueWriteRecorder()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { history }, webSocketFactory: { socket },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            store.sessions = [session]
            store.sessionControlStateByID["active"] = .takenOver
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            var item = waitingEntry()
            item.dispatchState = .needsConfirmation
            item.expectedTurnID = nil
            store.queuedRunningTurnsBySessionID["active"] = [item]
            let first = Task { await store.reconcilePersistedQueuedTurns() }
            await history.waitForHistoryRequestCount(1)
            if mode.hasPrefix("stale") { store.networkPathGeneration += 1 }
            if mode.hasPrefix("cancel") { first.cancel() }
            if mode.hasSuffix("Only") {
                XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.id), mode)
            } else {
                let second = Task { await store.reconcilePersistedQueuedTurns() }
                await history.waitForHistoryRequestCount(2)
                XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.id), mode)
                history.failHistoryRequest(at: 1, with: URLError(.timedOut))
                await second.value
                if mode == "staleAgain" { store.networkPathGeneration += 1 }
            }
            XCTAssertTrue(socket.sentTurns.isEmpty)
            let proof = CodexHistoryMessage(
                role: "user", content: "next", createdAt: Date(timeIntervalSince1970: 1),
                clientMessageID: item.id, turnID: "old"
            )
            history.resolveHistoryRequest(at: 0, with: .init(messages: confirmed ? [proof] : []))
            await first.value
            let dispatched = ["new", "stale", "cancel"].contains(mode)
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), dispatched ? [item.id] : [], mode)
            if confirmed { XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty, mode) }
        }
    }

    func testHistoryProofOfFirstTurnReleasesOnlyMatchingPermissionAfterSave() async {
        for mode in ["first", "earlier", "missingTurn", "retry", "dispatch", "unrelated"] {
            let session = makeSession(
                id: "active", projectID: "project", title: "Queue", status: "completed", source: "codex"
            )
            let history = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [session]))
            let socket = MockWebSocketClient()
            let disk = QueueWriteRecorder()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { history }, webSocketFactory: { socket },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            store.sessions = [session]
            store.sessionControlStateByID["active"] = .takenOver
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            var item = waitingEntry()
            item.dispatchState = .needsConfirmation
            item.expectedTurnID = nil
            item.requiresFreshTurn = true
            var last = waitingEntry("last")
            last.expectedTurnID = nil
            store.queuedRunningTurnsBySessionID["active"] = [item, last]
            let boundary = PendingPermissionTurnBoundary(
                sessionID: "active", clientMessageID: mode == "unrelated" ? "unknown" : item.id,
                permissionSelection: ComposerState().permissionSelectionSnapshot()
            )
            store.pendingPermissionTurnBoundariesBySessionID["active"] = [boundary]
            let page = HistoryMessagesPage(messages: [
                .init(role: "user", content: "next", createdAt: Date(timeIntervalSince1970: 8),
                      clientMessageID: item.id, turnID: mode == "missingTurn" ? nil : "previous")
            ])
            if mode == "earlier" {
                store.historyHasMoreBeforeBySessionID["active"] = true
                store.historyPreviousCursorBySessionID["active"] = "older"
                let load = Task { await store.loadEarlierHistory(sessionID: "active") }
                await history.waitForHistoryRequestCount(1)
                history.resolveHistoryRequest(at: 0, with: page)
                await load.value
            } else {
                disk.rejectWrites = ["retry", "dispatch"].contains(mode)
                store.applyHistoryFirstPage(page, sessionID: "active")
                if disk.rejectWrites {
                    XCTAssertEqual(store.queuedTurns(sessionID: "active"), [item, last], mode)
                    XCTAssertEqual(store.pendingPermissionTurnBoundary(for: "active"), boundary, mode)
                    XCTAssertTrue(socket.sentTurns.isEmpty, mode)
                    disk.rejectWrites = false
                    if mode == "retry" {
                        XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.id), mode)
                    } else {
                        store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
                    }
                }
            }
            let blocked = ["unrelated", "missingTurn"].contains(mode)
            XCTAssertEqual(store.pendingPermissionTurnBoundary(for: "active"), blocked ? boundary : nil, mode)
            XCTAssertEqual(store.queuedTurns(sessionID: "active").map(\.id), [last.id], mode)
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), blocked ? [] : [last.id], mode)
        }
    }

    func testFailedLateSubmissionSaveDoesNotSendTheSameItemAgain() async {
        for mode in ["saved", "failed", "started", "empty"] {
            let session = makeSession(
                id: "active", projectID: "project", title: "Queue", status: "completed", source: "codex"
            )
            let history = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [session]))
            let socket = MockWebSocketClient()
            let disk = QueueWriteRecorder()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { history }, webSocketFactory: { socket },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            socket.turnDeliveryMode = .sharedServerQueue
            store.sessions = [session]
            store.sessionControlStateByID["active"] = .takenOver
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            var item = waitingEntry()
            item.dispatchState = .needsConfirmation
            item.expectedTurnID = nil
            let last = waitingEntry("last")
            store.queuedRunningTurnsBySessionID["active"] = [item, last]
            let recovery = Task { await store.reconcilePersistedQueuedTurns() }
            await history.waitForHistoryRequestCount(1)
            XCTAssertTrue(store.retryQueuedTurn(clientMessageID: item.id), mode)
            disk.rejectWrites = mode == "failed" || mode == "started"
            if mode != "empty" {
                store.handleTurnSendOutcome(
                    clientMessageID: item.id, sessionID: "active",
                    outcome: .serverQueued(submissionID: "receipt", startedTurnID: mode == "started" ? "known" : nil)
                )
            }
            XCTAssertTrue(socket.sentTurns.isEmpty, mode)
            if disk.rejectWrites {
                XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.dispatchState, .waiting, mode)
                store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
                XCTAssertTrue(socket.sentTurns.isEmpty, mode)
                disk.rejectWrites = false
            }
            history.failHistoryRequest(at: 0, with: URLError(.timedOut))
            await recovery.value
            if mode == "empty" {
                XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [item.id], mode)
                continue
            }
            if mode != "started" {
                XCTAssertTrue(socket.sentTurns.isEmpty, mode)
                XCTAssertEqual(disk.savedQueues.last?.first?.serverSubmissionID, "receipt", mode)
                XCTAssertTrue(store.handleServerQueueTurnStarted(
                    clientMessageID: item.id, sessionID: "active", turnID: "known"
                ), mode)
            }
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [last.id], mode)
            XCTAssertEqual(store.queuedTurns(sessionID: "active").map(\.id), [last.id], mode)
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testDirectReceiptArrivingBeforeTimeoutPreventsIdenticalRetry() async {
        for mode in [
            "page", "started", "assistant", "other", "unrelated", "saving", "noTurn", "disconnect",
            "pageWithFollower", "startedWithFollower", "outcomeSaveFailure"
        ] {
            let session = makeSession(
                id: "active", projectID: "project", title: "Queue", status: "completed", source: "codex"
            )
            let history = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [session]))
            let socket = MockWebSocketClient()
            let disk = QueueWriteRecorder()
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                queuedTurnStore: disk, clientFactory: { history }, webSocketFactory: { socket },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            store.sessions = [session]
            store.sessionControlStateByID["active"] = .takenOver
            store.queuedSessionSockets["active"] = socket
            store.queuedSessionReadyIDs.insert("active")
            var item = waitingEntry()
            item.expectedTurnID = nil
            let follower = mode.hasSuffix("WithFollower")
            var second = waitingEntry("second")
            second.expectedTurnID = nil
            store.queuedRunningTurnsBySessionID["active"] = follower ? [item, second] : [item]
            store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [item.id], mode)
            disk.rejectWrites = mode == "saving"
            if mode.hasPrefix("started") {
                let event = AgentEventMetadata(
                    seq: 1, sessionID: "active", turnID: "current", itemID: nil,
                    messageID: nil, clientMessageID: item.id, revision: nil, createdAt: nil
                )
                let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: "active")
                await store.applyRuntimeEvent(.turnStarted(event), lease: lease, sendsNotification: false)
            } else {
                let page = HistoryMessagesPage(messages: [
                    .init(role: mode == "assistant" ? "assistant" : "user",
                          content: "next", createdAt: Date(timeIntervalSince1970: 8),
                          clientMessageID: mode == "other" ? "other" : item.id,
                          turnID: mode == "noTurn" ? "  " : "current")
                ])
                store.applyHistoryFirstPage(page, sessionID: mode == "unrelated" ? "unrelated" : "active")
            }
            disk.rejectWrites = mode == "outcomeSaveFailure"
            if mode == "disconnect" {
                store.markDispatchingQueuedTurnsNeedsConfirmation(sessionID: "active", message: "disconnected")
            } else {
                store.handleTurnSendOutcome(
                    clientMessageID: item.id, sessionID: "active", outcome: .uncertain(message: "timeout")
                )
            }
            if disk.rejectWrites {
                XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.id, item.id)
                XCTAssertEqual(socket.sentTurns.count, 1)
                disk.rejectWrites = false
                store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
            }
            if follower {
                XCTAssertEqual(store.queuedTurns(sessionID: "active").map(\.id), [second.id], mode)
                XCTAssertEqual(disk.savedQueues.last?.map(\.id), [second.id], mode)
                store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
                XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [item.id], mode)
                let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: "active")
                await store.applyRuntimeEvent(
                    .turnCompleted(queueEventMetadata(2)), lease: lease, sendsNotification: false
                )
                store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "current")
                XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [item.id, second.id], mode)
            } else if ["assistant", "other", "unrelated", "noTurn"].contains(mode) {
                XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.dispatchState, .needsConfirmation, mode)
            } else {
                _ = store.retryQueuedTurn(clientMessageID: item.id)
                XCTAssertTrue(store.queuedTurns(sessionID: "active").isEmpty, mode)
                XCTAssertTrue(disk.savedQueues.last?.isEmpty == true, mode)
                XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), [item.id], mode)
            }
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    private func makeDeliveryGap(shared: Bool = false) -> (
        SessionStore, MockWebSocketClient, QueueWriteRecorder, OrderedHistoryPageClient
    ) {
        let session = makeSession(
            id: "active", projectID: "project", title: "Queue", status: shared ? "running" : "completed",
            source: "codex", activeTurnID: shared ? "current" : nil
        )
        let history = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: [session]))
        let socket = MockWebSocketClient()
        if shared { socket.turnDeliveryMode = .sharedServerQueue }
        let disk = QueueWriteRecorder()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            queuedTurnStore: disk, clientFactory: { history }, webSocketFactory: { socket },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.sessions = [session]
        store.sessionControlStateByID["active"] = .takenOver
        store.queuedSessionSockets["active"] = socket
        store.queuedSessionReadyIDs.insert("active")
        store.queuedRunningTurnsBySessionID["active"] = ["first", "second"].map {
            QueuedTurnEntry(
                sessionID: "active", payload: .init(prompt: "repeat"), clientMessageID: $0,
                intent: .standard, expectedTurnID: shared ? "current" : nil
            )
        }
        return (store, socket, disk, history)
    }

    private func gapHistory(_ id: String, turn: String = "current") -> CodexHistoryMessage {
        .init(role: "user", content: "repeat", createdAt: Date(timeIntervalSince1970: 8),
              clientMessageID: id, turnID: turn)
    }

    private func acceptFirstQueuedTurn(_ store: SessionStore) {
        store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
        store.handleTurnSendOutcome(
            clientMessageID: "first", sessionID: "active", outcome: .accepted(turnID: "new")
        )
    }

    func testTerminalHistoryWithoutItemsReleasesOnlyMatchingAcceptedTurn() throws {
        for cold in [true, false] {
            let (store, socket, disk, _) = makeDeliveryGap()
            acceptFirstQueuedTurn(store)
            if cold {
                let saved = try XCTUnwrap(disk.savedQueues.last)
                let encoded = try JSONEncoder().encode(saved)
                let restored = try JSONDecoder().decode([QueuedTurnEntry].self, from: encoded)
                disk.initial = .init(
                    profileID: store.appStore.notificationRoutingProfileID, queuesBySessionID: ["active": restored]
                )
                store.queuedTurnAwaitingStartSessionIDs.removeAll()
                store.reloadQueuedTurns()
            }
            func page(_ turn: String, _ status: ConversationTurnLifecycle) {
                store.applyHistoryFirstPage(.init(
                    messages: [], turnStates: [.init(id: turn, lifecycle: status)]
                ), sessionID: "active")
                store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
            }
            page("old", .completed)
            store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "old")
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first"])
            page("new", .inProgress)
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first"])
            page("new", .completed)
            page("new", .completed)
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first", "second"])
        }
    }

    func testTerminalFirstPageAloneSettlesTheExactAcceptedTurn() {
        let (store, socket, _, _) = makeDeliveryGap()
        acceptFirstQueuedTurn(store)
        store.applyHistoryFirstPage(.init(
            messages: [], turnStates: [.init(id: "old", lifecycle: .completed)]
        ), sessionID: "active")
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first"])
        store.applyHistoryFirstPage(.init(
            messages: [], turnStates: [.init(id: "new", lifecycle: .completed)]
        ), sessionID: "active")
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first", "second"])
    }

    func testEarlierRunningHistoryCannotStrandNextTurnAfterNewerCompletion() async {
        for pageFirst in [false, true] {
            let (store, socket, _, _) = makeDeliveryGap()
            let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: "active")
            func current(_ n: EventSequence) -> AgentEventMetadata {
                .init(seq: n, sessionID: "active", turnID: "new",
                      itemID: nil, messageID: nil, clientMessageID: nil, revision: nil, createdAt: nil)
            }
            store.queuedRunningTurnsBySessionID["active"]?[0].dispatchState = .needsConfirmation
            if !pageFirst { await store.applyRuntimeEvent(.turnStarted(current(10)), lease: lease, sendsNotification: false) }
            store.applyHistoryFirstPage(.init(
                messages: [gapHistory("first")], turnStates: [.init(id: "current", lifecycle: .inProgress)]
            ), sessionID: "active")
            if pageFirst { await store.applyRuntimeEvent(.turnStarted(current(10)), lease: lease, sendsNotification: false) }
            XCTAssertTrue(socket.sentTurns.isEmpty, "pageFirst=\(pageFirst)")
            await store.applyRuntimeEvent(.turnCompleted(current(11)), lease: lease, sendsNotification: false)
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["second"], "pageFirst=\(pageFirst)")
        }
    }

    func testFreshRecoveryCanConfirmTheAcceptedTurnFromEmptyTerminalHistory() async {
        for terminal in [false, true] {
            let (store, socket, _, history) = makeDeliveryGap()
            acceptFirstQueuedTurn(store)
            let load = Task { await store.reconcilePersistedQueuedTurns() }
            await history.waitForHistoryRequestCount(1)
            history.resolveHistoryRequest(at: 0, with: .init(
                messages: [], turnStates: [.init(id: "new", lifecycle: terminal ? .completed : .inProgress)]
            ))
            await load.value
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), terminal ? ["first", "second"] : ["first"])
        }
    }

    func testRetiringBackgroundConnectionLeavesForegroundRequestAlone() {
        let (store, foreground, _, _) = makeDeliveryGap(shared: true)
        store.selectedSessionID = "active"
        store.connectedSessionID = "active"
        store.connectedHostScope = store.appStore.activeHostScope
        store.webSocket = foreground
        store.webSocketStatus = .connected
        let background = MockWebSocketClient()
        background.turnDeliveryMode = .sharedServerQueue
        store.queuedSessionSockets["active"] = background
        store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
        store.stopQueuedSessionMonitoring(sessionID: "active")
        store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
        XCTAssertEqual(store.queuedServerSubmissionAwaitingOutcomeBySessionID["active"], "first")
        XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.dispatchState, .dispatching)
        XCTAssertEqual(foreground.sentTurns.map(\.clientMessageID), ["first"])
        XCTAssertTrue(background.sentTurns.isEmpty)
    }

    func testHistoryProofCannotSendIntoAnInProgressDirectTurn() {
        for busy in [true, false] {
            let (store, socket, _, _) = makeDeliveryGap()
            store.queuedRunningTurnsBySessionID["active"]?[0].dispatchState = .needsConfirmation
            store.applyHistoryFirstPage(.init(
                messages: [gapHistory("first")],
                turnStates: [.init(id: "current", lifecycle: busy ? .inProgress : .completed)]
            ), sessionID: "active")
            XCTAssertEqual(store.queuedTurns(sessionID: "active").map(\.id), ["second"])
            if busy {
                XCTAssertTrue(socket.sentTurns.isEmpty)
                store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
                XCTAssertTrue(socket.sentTurns.isEmpty)
                store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "current")
            }
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["second"])
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testRetiredSharedSubmissionStopsBlockingTheReplacementConnection() {
        for proof in [false, true] {
            let (store, socket, disk, _) = makeDeliveryGap(shared: true)
            store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first"])
            if proof {
                store.applyHistoryFirstPage(.init(messages: [gapHistory("first")]), sessionID: "active")
            }
            store.stopQueuedSessionMonitoring(sessionID: "active")
            let replacement = MockWebSocketClient()
            replacement.turnDeliveryMode = .sharedServerQueue
            store.queuedSessionSockets["active"] = replacement
            store.queuedSessionReadyIDs.insert("active")
            store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
            store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
            if proof {
                XCTAssertEqual(replacement.sentTurns.map(\.clientMessageID), ["second"])
                XCTAssertFalse(store.queuedServerSubmissionStartedBeforeOutcomeClientMessageIDs.contains("first"))
            } else {
                XCTAssertNil(store.queuedServerSubmissionAwaitingOutcomeBySessionID["active"])
                XCTAssertEqual(disk.savedQueues.last?.first?.dispatchState, .needsConfirmation)
                XCTAssertTrue(replacement.sentTurns.isEmpty)
            }
        }
    }

    func testRecoveryRejectsObsoleteOrNonAuthoritativeTerminalPages() async {
        for mode in ["route", "profile", "cancel", "economy", "notice", "lateRunning", "old", "unknown"] {
            let (store, socket, disk, history) = makeDeliveryGap()
            acceptFirstQueuedTurn(store)
            let writes = disk.attempts
            let load = Task { await store.reconcilePersistedQueuedTurns() }
            await history.waitForHistoryRequestCount(1)
            switch mode {
            case "route": store.networkPathGeneration += 1
            case "profile": store.currentQueuedTurnProfileID = "other"
            case "cancel": load.cancel()
            default: break
            }
            var states = [HistoryTurnState(id: mode == "old" ? "old" : "new", lifecycle: .completed)]
            if mode == "lateRunning" || mode == "unknown" {
                states.append(.init(id: "later", lifecycle: mode == "unknown" ? .unknown : .inProgress))
            }
            history.resolveHistoryRequest(at: 0, with: .init(
                messages: [], loadMode: mode == "economy" ? .economy : .full,
                notice: mode == "notice" ? "incomplete" : nil, turnStates: states
            ))
            await load.value
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first"], mode)
            XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.waitsForAcceptedTurnStart, true, mode)
            XCTAssertEqual(disk.attempts, writes + (mode == "lateRunning" ? 1 : 0), mode)
            XCTAssertEqual(disk.savedQueues.last?.first?.expectedTurnID, mode == "lateRunning" ? "later" : "new", mode)
        }
    }

    func testQueueRecoveryDoesNotSendBehindRunningDeliveryUntilMatchingEnd() async {
        let (store, socket, _, history) = makeDeliveryGap()
        store.queuedRunningTurnsBySessionID["active"]?[0].dispatchState = .needsConfirmation
        let load = Task { await store.reconcilePersistedQueuedTurns() }
        await history.waitForHistoryRequestCount(1)
        history.resolveHistoryRequest(at: 0, with: .init(
            messages: [gapHistory("first")], turnStates: [.init(id: "current", lifecycle: .inProgress)]
        ))
        await load.value
        XCTAssertTrue(socket.sentTurns.isEmpty)
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "stale")
        XCTAssertTrue(socket.sentTurns.isEmpty)
        let page = HistoryMessagesPage(messages: [], turnStates: [.init(id: "current", lifecycle: .completed)])
        store.applyHistoryFirstPage(page, sessionID: "active")
        store.applyHistoryFirstPage(page, sessionID: "active")
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["second"])
    }

    func testFailedTerminalQueueWriteCanRecoverWithoutPrematureSend() {
        let (store, socket, disk, _) = makeDeliveryGap()
        acceptFirstQueuedTurn(store)
        disk.rejectWrites = true
        let page = HistoryMessagesPage(messages: [], turnStates: [.init(id: "new", lifecycle: .completed)])
        store.applyHistoryFirstPage(page, sessionID: "active")
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first"])
        XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.waitsForAcceptedTurnStart, true)
        disk.rejectWrites = false
        store.applyHistoryFirstPage(page, sessionID: "active")
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first", "second"])
        XCTAssertEqual(disk.savedQueues.last?.first?.dispatchState, .dispatching)
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testUnchangedImageQueueEditsSkipWritesButPersistPayloadAndOptionChanges() throws {
        let (store, disk) = makeQueueWriteFixture()
        var entry = waitingEntry("media")
        let url = "data:image/png;base64," + String(repeating: "a+/b", count: 256 * 1_024)
        entry.payload = .init(input: [.text("café"), .image(url: url, detail: .high)])
        store.queuedRunningTurnsBySessionID["active"] = [entry]
        for _ in 0..<20 {
            XCTAssertTrue(store.updateQueuedTurn(clientMessageID: entry.id, payload: entry.payload))
        }
        XCTAssertEqual(disk.attempts, 0)
        var change = entry.payload
        change.input[0] = .text("cafe\u{301}")
        XCTAssertTrue(store.updateQueuedTurn(clientMessageID: entry.id, payload: change))
        XCTAssertEqual(disk.attempts, 1)
        XCTAssertEqual(disk.savedQueues.last?.first?.payload.textPrompt.utf8.count, 6)
        change.input[1] = .image(url: url, detail: .low)
        XCTAssertTrue(store.updateQueuedTurn(clientMessageID: entry.id, payload: change))
        change.input[1] = .image(url: url + "AAAA", detail: .low)
        XCTAssertTrue(store.updateQueuedTurn(clientMessageID: entry.id, payload: change))
        change.options.networkAccess.toggle()
        XCTAssertTrue(store.updateQueuedTurn(clientMessageID: entry.id, payload: change))
        XCTAssertEqual(disk.attempts, 4)
        let saved = try XCTUnwrap(disk.savedQueues.last?.first)
        XCTAssertTrue(saved.payload == change)
        disk.rejectWrites = true
        XCTAssertTrue(store.updateQueuedTurn(clientMessageID: entry.id, payload: change))
        XCTAssertFalse(store.updateQueuedTurn(clientMessageID: entry.id, payload: entry.payload))
        XCTAssertTrue(store.queuedTurns(sessionID: "active").first?.payload == change)
        XCTAssertEqual(disk.attempts, 5)
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testQueuedEditRequiresMatchingHostAndRetriesKnownStorageFailure() {
        let (store, disk) = makeQueueWriteFixture()
        var entry = waitingEntry()
        entry.payload = .init(input: [.text("old"), .image(url: "data:image/png;base64,AAAA", detail: .low)])
        store.queuedRunningTurnsBySessionID["active"] = [entry]
        store.currentQueuedTurnProfileID = "previous-host"
        XCTAssertFalse(store.updateQueuedTurn(clientMessageID: entry.id, payload: entry.payload))
        XCTAssertFalse(store.updateQueuedTurn(clientMessageID: entry.id, payload: .init(prompt: "changed")))
        XCTAssertEqual(disk.attempts, 0)
        store.currentQueuedTurnProfileID = store.appStore.notificationRoutingProfileID
        disk.rejectWrites = true
        XCTAssertFalse(store.updateQueuedTurn(clientMessageID: entry.id, payload: .init(prompt: "changed")))
        XCTAssertEqual(store.queuedTurns(sessionID: "active").first?.payload, entry.payload)
        XCTAssertFalse(store.updateQueuedTurn(clientMessageID: entry.id, payload: entry.payload))
        XCTAssertNotNil(store.queuedTurnStorageErrorMessage)
        disk.rejectWrites = false
        XCTAssertTrue(store.updateQueuedTurn(clientMessageID: entry.id, payload: entry.payload))
        XCTAssertNil(store.queuedTurnStorageErrorMessage)
        XCTAssertTrue(store.updateQueuedTurn(clientMessageID: entry.id, payload: entry.payload))
        XCTAssertEqual(disk.attempts, 3)
        XCTAssertEqual(disk.savedQueues.last?.first?.payload, entry.payload)
    }

    func testReplayedStartAndCompletionCannotReplaceAnExactAcceptedQueueTurn() async {
        let (store, socket, disk, _) = makeDeliveryGap()
        store.reconcileQueuedTurnsAfterTurnCompletion(sessionID: "active", completedTurnID: "current")
        store.handleTurnSendOutcome(
            clientMessageID: "first", sessionID: "active", outcome: .accepted(turnID: "new")
        )
        let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: "active")
        await store.applyRuntimeEvent(.turnStarted(queueEventMetadata(22)), lease: lease, sendsNotification: false)
        await store.applyRuntimeEvent(.turnCompleted(queueEventMetadata(23)), lease: lease, sendsNotification: false)
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first"])
        XCTAssertEqual(disk.savedQueues.last?.first?.expectedTurnID, "new")
        XCTAssertEqual(disk.savedQueues.last?.first?.waitsForAcceptedTurnStart, true)
        store.applyHistoryFirstPage(.init(
            messages: [], turnStates: [.init(id: "new", lifecycle: .completed)]
        ), sessionID: "active")
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first", "second"])
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testQueueWaitsThroughNextRunningTurnThenAdvancesFromItsTerminalStateAlone() async {
        for recovery in [false, true] {
            let (store, socket, disk, history) = makeDeliveryGap()
            acceptFirstQueuedTurn(store)
            let busy = HistoryMessagesPage(messages: [], turnStates: [
                .init(id: "new", lifecycle: .completed), .init(id: "later", lifecycle: .inProgress)
            ])
            if recovery {
                let load = Task { await store.reconcilePersistedQueuedTurns() }
                await history.waitForHistoryRequestCount(1)
                history.resolveHistoryRequest(at: 0, with: busy)
                await load.value
            } else {
                store.applyHistoryFirstPage(busy, sessionID: "active")
            }
            store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first"])
            let writes = disk.attempts
            store.applyHistoryFirstPage(busy, sessionID: "active")
            XCTAssertEqual(disk.attempts, writes)
            if recovery {
                disk.initial = .init(
                    profileID: store.appStore.notificationRoutingProfileID,
                    queuesBySessionID: ["active": disk.savedQueues.last ?? []]
                )
                store.queuedTurnAwaitingStartSessionIDs.removeAll()
                store.pendingQueueHistoryChecks = QueuedHistoryChecks()
                store.reloadQueuedTurns()
                store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
                XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first"])
            }
            let finished = HistoryMessagesPage(messages: [], turnStates: [.init(id: "later", lifecycle: .completed)])
            store.applyHistoryFirstPage(finished, sessionID: "active")
            store.applyHistoryFirstPage(finished, sessionID: "active")
            XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first", "second"])
        }
    }

    func testQueuePageAndDispatchWaitForMatchingHostDuringProfileTransition() {
        let (store, socket, disk, _) = makeDeliveryGap()
        acceptFirstQueuedTurn(store)
        let before = disk.attempts
        store.currentQueuedTurnProfileID = "previous-host"
        let page = HistoryMessagesPage(messages: [], turnStates: [.init(id: "new", lifecycle: .completed)])
        store.applyHistoryFirstPage(page, sessionID: "active")
        store.dispatchNextQueuedRunningTurnIfIdle(sessionID: "active")
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first"])
        XCTAssertEqual(disk.attempts, before)
        store.currentQueuedTurnProfileID = store.appStore.notificationRoutingProfileID
        store.applyHistoryFirstPage(page, sessionID: "active")
        XCTAssertEqual(socket.sentTurns.map(\.clientMessageID), ["first", "second"])
    }
}
