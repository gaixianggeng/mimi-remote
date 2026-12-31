import XCTest
@testable import MimiRemote

@MainActor
final class DesktopQueueStoreTests: XCTestCase {
    func testDesktopSyncOnlyMovesIntoAnAvailableIdleComposerDuringComputerWork() {
        let (fixture, _) = prepareDesktopFixture(sourceStatus: "history")
        let store = fixture.store
        var source = fixture.source
        source.writerHeldElsewhere = true
        store.upsert(source)
        XCTAssertFalse(store.showsDesktopSyncInComposer)

        source.externalSyncState = ExternalSessionSyncState(activity: .busy)
        store.upsert(source)
        XCTAssertTrue(store.showsDesktopSyncInComposer)
        store.desktopQueues[fixture.sourceLease]?.pendingID = "pending"
        XCTAssertFalse(store.showsDesktopSyncInComposer)
        store.desktopQueues[fixture.sourceLease] = DesktopQueueState(available: false)
        XCTAssertFalse(store.showsDesktopSyncInComposer)
        store.desktopQueues[fixture.sourceLease] = DesktopQueueState(available: true)
        source.externalSyncState = ExternalSessionSyncState(activity: .waiting)
        store.upsert(source)
        XCTAssertFalse(store.showsDesktopSyncInComposer)
    }

    func testDesktopKeyboardUsesOnlyTheDockedOverlapInsideItsWindow() {
        func inset(_ keyboard: CGRect) -> CGFloat {
            DesktopKeyboardInset.height(
                window: CGRect(x: 0, y: 0, width: 1158, height: 756), bottomSafeArea: 20, keyboard: keyboard
            )
        }
        XCTAssertEqual(inset(CGRect(x: 0, y: 383, width: 1158, height: 373)), 353)
        XCTAssertEqual(inset(CGRect(x: -200, y: 400, width: 1558, height: 420)), 336)
        XCTAssertEqual(inset(CGRect(x: 0, y: 756, width: 1158, height: 373)), 0)
        XCTAssertEqual(inset(CGRect(x: 740, y: 500, width: 360, height: 256)), 0)
        XCTAssertEqual(inset(CGRect(x: 0, y: 180, width: 1158, height: 373)), 0)
        XCTAssertEqual(inset(.null), 0)
    }

    func testIdleWriterKeepsCurrentConnectionAndIgnoresStaleObservations() async throws {
        let fixture = makeFixture(sourceStatus: "history")
        let store = fixture.store
        let lease = fixture.sourceLease
        let queue = TestDesktopQueue()
        fixture.client.desktopQueueClient = queue
        store.appStore.token = "test"
        store.connectedHostScope = lease.hostScope
        store.connectedSessionID = lease.sessionID
        store.setWebSocketStatus(.connected)
        let first = try XCTUnwrap(store.idleWriterObservation)
        store.isAppInBackground = true
        XCTAssertNil(store.idleWriterObservation)
        store.isAppInBackground = false
        store.queuedTurnAwaitingStartSessionIDs.insert(lease.sessionID)
        XCTAssertNil(store.idleWriterObservation)
        store.queuedTurnAwaitingStartSessionIDs.remove(lease.sessionID)
        store.pendingApprovalDecisionIDsBySessionID[lease.sessionID] = ["approval"]
        XCTAssertNil(store.idleWriterObservation)
        store.pendingApprovalDecisionIDsBySessionID[lease.sessionID] = nil
        store.webSocketConnectionGeneration += 1
        try await store.checkIdleWriter(first)
        XCTAssertFalse(store.hasActiveWriterConflict(sessionID: lease.sessionID))
        // 草稿只阻止退订，已让出写入权时继续观察电脑端。
        let draftScope = ComposerDraftScopeKey.session(lease.sessionID)
        store.appendComposerDraftText("typing", to: draftScope)
        let blockedByDraft = try await store.checkIdleWriter(XCTUnwrap(store.idleWriterObservation))
        XCTAssertEqual(blockedByDraft, .busy)
        XCTAssertFalse(store.hasActiveWriterConflict(sessionID: lease.sessionID))
        queue.alreadyReleased = true
        try await store.checkIdleWriter(XCTUnwrap(store.idleWriterObservation))
        XCTAssertNil(store.idleWriterObservation)
        XCTAssertEqual(store.webSocketStatus, .connected)
        XCTAssertEqual(store.desktopQueueLease, lease)
        await store.prepareDesktopQueue(for: lease)
        XCTAssertTrue(store.desktopQueues[lease]?.available == true)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "typing")
        await store.refreshDesktopSettings(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.settings?.access, .workspaceWrite)
        XCTAssertTrue(queue.writes.isEmpty)
    }

    func testDesktopStatusFollowsPendingMessageAcrossPriorTurnReplies() {
        var state = DesktopQueueState(available: true, pendingID: "pending", delivery: .queued)
        var message = ConversationMessage(
            clientMessageID: "pending", role: .user, content: "Hello", sendStatus: .sent, userDelivery: .desktopQueued
        )
        let reply = ConversationMessage(role: .assistant, content: "Earlier turn")
        let other = ConversationMessage(
            clientMessageID: "other", role: .user, content: message.content, sendStatus: .sent, userDelivery: .desktopQueued
        )
        XCTAssertNil(state.statusBubbleID(in: [other]))
        XCTAssertEqual(state.statusBubbleID(in: [message, reply, other]), message.id)
        state.queueWaitTimedOut = true
        XCTAssertNil(state.statusBubbleID(in: [message]))
        state.queueWaitTimedOut = false
        message.sendStatus = .confirmed
        XCTAssertNil(state.statusBubbleID(in: [message]))
    }

    func testPreviewQuoteForDesktopIsExplicitTextOnlyAndNeverEnqueuesOrDropsOrdinaryAttachments() async throws {
        let fixture = makeFixture(sourceStatus: "history")
        let store = fixture.store
        let lease = fixture.sourceLease
        let queue = TestDesktopQueue()
        fixture.client.desktopQueueClient = queue
        store.appStore.token = "fixture"
        let scope = ComposerDraftScopeKey.session(lease.sessionID)
        let snapshot = ComposerDraftSnapshot(text: "local", attachments: [.image(url: "existing", detail: .auto)],
                                             voiceDraftNeedsReview: false)
        store.saveComposerDraft(snapshot, for: scope)
        store.setErrorMessage("-32600 thread already has an active writer", sessionID: lease.sessionID)
        await store.prepareDesktopQueue(for: lease)
        let selection = store.currentSelectionLease()
        let quote = ConversationQuote(selection: selection)
        let destination = try XCTUnwrap(store.quoteDestination(for: selection))
        XCTAssertEqual(destination, .desktop(lease))
        store.updateDesktopText("existing", for: lease)
        let image = PreparedImageAttachment(dataURL: "data:image/jpeg;base64,AA==", encodedByteCount: 1,
                                            pixelWidth: 1, pixelHeight: 1)
        XCTAssertThrowsError(try quote.append(to: store, destination: destination, text: "caption", image: image))
        XCTAssertEqual(store.desktopQueues[lease]?.text, "existing")
        try quote.append(to: store, destination: destination, text: "caption")
        XCTAssertEqual(store.desktopQueues[lease]?.text, "existing\n\ncaption")
        XCTAssertEqual(store.composerDraft(for: scope), snapshot)
        XCTAssertTrue(queue.writes.isEmpty)
    }

    func testDesktopQueueRequiresWriterConflictAndWaitsForMatchingHistory() async throws {
        let fixture = makeFixture(sourceStatus: "history")
        let store = fixture.store
        let lease = fixture.sourceLease
        let queue = TestDesktopQueue()
        fixture.client.desktopQueueClient = queue
        store.appStore.token = "test-token"
        XCTAssertNil(store.desktopQueueLease)
        store.setErrorMessage("-32600 thread already has an active writer", sessionID: lease.sessionID)
        XCTAssertEqual(store.desktopQueueLease, lease)
        XCTAssertNil(store.visibleConversationError)
        store.setErrorMessage("unrelated error")
        XCTAssertEqual(store.visibleConversationError, "unrelated error")
        XCTAssertTrue(store.isEligibleForExternalLiveSync(
            session: try XCTUnwrap(store.sessionsByID[lease.sessionID]),
            hostScope: lease.hostScope
        ))
        XCTAssertNotNil(store.externalLiveSyncState.trackersBySessionID[lease.sessionID])
        // 普通输入框的纯文字草稿在切入桌面队列时自动带入，避免用户丢字。
        let draftScope = ComposerDraftScopeKey.session(lease.sessionID)
        store.appendComposerDraftText("hello", to: draftScope)
        await store.prepareDesktopQueue(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "hello")
        XCTAssertTrue(store.composerDraft(for: draftScope).isEmpty)
        await store.sendDesktopText(for: lease)
        await store.sendDesktopText(for: lease)
        XCTAssertEqual(queue.writes, ["hello"])
        let id = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        XCTAssertEqual(store.desktopQueues[lease]?.delivery, .unconfirmed)
        // 发送瞬间已插入待确认气泡，但未确认气泡不能提前解锁输入框。
        XCTAssertEqual(
            store.conversationStore.messages(for: lease.sessionID).last?.sendStatus,
            .uncertain
        )
        store.reconcileDesktopQueueHistory(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.pendingID, id)
        await store.checkDesktopQueue(for: lease, id: id)
        XCTAssertEqual(store.desktopQueues[lease]?.delivery, .queued)
        XCTAssertEqual(
            store.conversationStore.messages(for: lease.sessionID).last?.sendStatus,
            .sent
        )
        XCTAssertEqual(queue.writes.count, 1)
        func receive(_ clientID: String) {
            _ = store.conversationStore.mergeExternalLiveTurnSnapshot([
                CodexHistoryMessage(role: "user", content: "hello", createdAt: Date(), clientMessageID: clientID, turnID: clientID)
            ], sessionID: lease.sessionID)
            store.reconcileDesktopQueueHistory(for: lease)
        }
        // 电脑发了相同短句但缺 client ID。本地待发送气泡及等待状态都必须保留。
        _ = store.conversationStore.mergeExternalLiveTurnSnapshot([
            CodexHistoryMessage(role: "user", content: "hello", createdAt: Date(), turnID: "other", itemID: "desktop")
        ], sessionID: lease.sessionID)
        store.reconcileDesktopQueueHistory(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.pendingID, id)
        XCTAssertEqual(store.conversationStore.messages(for: lease.sessionID).count, 2)
        receive("different")
        XCTAssertEqual(store.desktopQueues[lease]?.pendingID, id)
        receive(id)
        XCTAssertNil(store.desktopQueues[lease]?.pendingID)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "")
        XCTAssertEqual(
            store.conversationStore.messages(for: lease.sessionID).first(where: { $0.clientMessageID == id })?.sendStatus,
            .confirmed
        )
        XCTAssertTrue(store.hasActiveWriterConflict(sessionID: lease.sessionID))
        store.stopAllExternalLiveSync()
    }

    func testDesktopQueueClearsOnlyAfterExplicitCheckOrMatchingServerItem() async throws {
        let fixture = makeFixture(sourceStatus: "running")
        let store = fixture.store
        let lease = fixture.sourceLease
        let queue = TestDesktopQueue()
        fixture.client.desktopQueueClient = queue
        store.appStore.token = "test-token"
        store.setActiveWriterConflict(true, sessionID: lease.sessionID)
        await store.prepareDesktopQueue(for: lease)
        store.updateDesktopText("first", for: lease)
        await store.sendDesktopText(for: lease)
        let firstID = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        store.dismissUnconfirmedDesktopText(for: lease, id: "stale")
        XCTAssertEqual(store.desktopQueues[lease]?.pendingID, firstID)
        store.dismissUnconfirmedDesktopText(for: lease, id: firstID)
        XCTAssertNil(store.desktopQueues[lease]?.pendingID)
        XCTAssertFalse(store.conversationStore.messages(for: lease.sessionID).contains { $0.clientMessageID == firstID })
        queue.response = .queued
        store.updateDesktopText("second", for: lease)
        await store.sendDesktopText(for: lease)
        let secondID = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        store.dismissUnconfirmedDesktopText(for: lease, id: secondID)
        XCTAssertEqual(store.desktopQueues[lease]?.pendingID, secondID)
        // 未超时前不允许解除排队等待；超时后才允许解除锁定继续输入。
        store.dismissStalledDesktopText(for: lease, id: secondID)
        XCTAssertEqual(store.desktopQueues[lease]?.pendingID, secondID)
        store.desktopQueues[lease]?.isChecking = true
        let shouldContinue = await store.checkDesktopQueue(for: lease, id: secondID)
        XCTAssertTrue(shouldContinue)
        store.desktopQueues[lease]?.waitDeadline = .now.advanced(by: .seconds(-1))
        await store.waitForDesktopQueueDeadline(for: lease, id: secondID)
        XCTAssertTrue(store.desktopQueues[lease]?.queueWaitTimedOut == true)
        store.dismissStalledDesktopText(for: lease, id: secondID)
        XCTAssertNil(store.desktopQueues[lease]?.pendingID)
        store.updateDesktopText("third", for: lease)
        await store.sendDesktopText(for: lease)
        let thirdID = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        queue.checked = .started
        let waiting = await store.checkDesktopQueue(for: lease, id: thirdID)
        XCTAssertFalse(waiting)
        XCTAssertNil(store.desktopQueues[lease]?.pendingID)
        XCTAssertEqual(queue.writes, ["first", "second", "third"])
        store.stopAllExternalLiveSync()
    }

    func testIdleWriterKeepsObservationThroughActiveListAndAlignsAfterResume() async throws {
        var calls = 0
        var source = makeSession(id: "watched", projectID: "project", title: "Watch", status: "history", source: "codex")
        let fixture = makeFixture(source: source, latest: { _ in
            calls += 1
            return HistoryMessagesPage(messages: [
                CodexHistoryMessage(role: "assistant", content: "recovered", createdAt: Date(), turnID: "t1")
            ])
        })
        let store = fixture.store
        let queue = TestDesktopQueue()
        fixture.client.desktopQueueClient = queue
        store.appStore.token = "test"
        store.connectedHostScope = fixture.sourceLease.hostScope
        store.connectedSessionID = source.id
        store.setWebSocketStatus(.connected)
        let observation = try XCTUnwrap(store.idleWriterObservation)
        queue.step = .observing
        let released = try await store.checkIdleWriter(observation)
        XCTAssertEqual(released, .observing)

        for status in ["running", "waiting_for_approval", "waiting_for_input"] {
            source.status = status
            store.sessions = [source]
            XCTAssertEqual(store.selectedSession?.status, status)
            XCTAssertEqual(store.idleWriterObservation, observation)
            // 即使 runtime 仍看到旧 idle，页面已有活跃证据时也不能批准退订。
            let blocked = try await store.checkIdleWriter(observation)
            XCTAssertEqual(blocked, .busy)
        }
        queue.alreadyReleased = true
        queue.step = .rebound
        let resumed = try await store.checkIdleWriter(observation)
        XCTAssertEqual(resumed, .rebound)
        for _ in 0..<100 where store.idleHistoryAlignmentTask != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(store.conversationStore.messages(for: source.id).last?.content, "recovered")
    }

    func testIdleAlignmentRetriesWithoutAnotherRemoteChangeAndStopsOnReconnect() async throws {
        var calls = 0
        let source = makeSession(id: "retry", projectID: "project", title: "Retry", status: "history", source: "codex")
        let fixture = makeFixture(source: source, latest: { _ in
            calls += 1
            if calls == 1 { throw MockError.timeout }
            return HistoryMessagesPage(messages: [
                CodexHistoryMessage(role: "assistant", content: "synced", createdAt: Date(), turnID: "t1")
            ])
        })
        let store = fixture.store
        let lease = fixture.sourceLease
        store.appStore.token = "test"
        store.connectedHostScope = lease.hostScope
        store.connectedSessionID = lease.sessionID
        store.setWebSocketStatus(.connected)
        store.externalLiveSyncState.configuration.transientErrorBackoffStepsNanoseconds = [1_000_000]
        let observation = try XCTUnwrap(store.idleWriterObservation)
        store.scheduleIdleHistoryAlignment(observation)
        for _ in 0..<100 where store.idleHistoryAlignmentTask != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(store.conversationStore.messages(for: lease.sessionID).last?.content, "synced")
        store.webSocketConnectionGeneration += 1
        store.scheduleIdleHistoryAlignment(observation)
        XCTAssertNil(store.idleHistoryAlignmentTask)
    }

    func testRouteResetRestoresOnlyUnsentDraftAndKeepsUncertainID() async throws {
        let fixture = makeFixture(sourceStatus: "history")
        let store = fixture.store
        let lease = fixture.sourceLease
        let scope = ComposerDraftScopeKey.session(lease.sessionID)
        let queue = TestDesktopQueue()
        fixture.client.desktopQueueClient = queue
        store.appStore.token = "test"
        store.setActiveWriterConflict(true, sessionID: lease.sessionID)
        store.appendComposerDraftText("draft", to: scope)
        await store.prepareDesktopQueue(for: lease)
        store.updateDesktopText("edited", for: lease)
        store.resetConnectionForSettingsChange()
        XCTAssertEqual(store.composerDraft(for: scope).text, "edited")
        XCTAssertNil(store.desktopQueues[lease])
        store.setActiveWriterConflict(true, sessionID: lease.sessionID)
        await store.prepareDesktopQueue(for: lease)
        await store.sendDesktopText(for: lease)
        let id = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        store.desktopQueues[lease]?.delivery = nil
        store.resetConnectionForSettingsChange()
        XCTAssertEqual(store.desktopQueues[lease]?.pendingID, id)
        XCTAssertEqual(store.desktopQueues[lease]?.delivery, .unconfirmed)
        XCTAssertTrue(store.composerDraft(for: scope).isEmpty)
        XCTAssertEqual(queue.writes, ["edited"])
        let different = HostScope(profileID: lease.hostScope.profileID, installationID: "other", generation: 17)
        let key = HostSessionLease(hostScope: different, sessionID: lease.sessionID)
        store.restoreDesktopQueues([key: DesktopQueueState(text: "private")], from: different)
        XCTAssertTrue(store.composerDraft(for: scope).isEmpty)
    }

    func testDesktopQueuePreservesRejectedDraftOnReleaseAndDoesNotSendToNewSelection() async {
        let fixture = makeFixture(sourceStatus: "history")
        let store = fixture.store
        let lease = fixture.sourceLease
        let queue = TestDesktopQueue()
        queue.response = .rejected
        fixture.client.desktopQueueClient = queue
        store.appStore.token = "test-token"
        store.setActiveWriterConflict(true, sessionID: lease.sessionID)
        await store.prepareDesktopQueue(for: lease)
        store.updateDesktopText("new", for: lease)
        store.selectedSessionID = nil
        await store.sendDesktopText(for: lease)
        XCTAssertTrue(queue.writes.isEmpty)
        store.selectedSessionID = lease.sessionID
        await store.sendDesktopText(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.delivery, .rejected)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "new")
        XCTAssertTrue(store.conversationStore.messages(for: lease.sessionID).isEmpty)
        let scope = ComposerDraftScopeKey.session(lease.sessionID)
        store.appendComposerDraftText("original", to: scope)
        store.setActiveWriterConflict(false, sessionID: lease.sessionID)
        XCTAssertEqual(store.composerDraft(for: scope).text, "original\n\nnew")
        XCTAssertNil(store.desktopQueues[lease])
    }

    func testUnavailableDesktopQueueRecoversWithoutForkingOrResending() async {
        let fixture = makeFixture(sourceStatus: "running")
        let store = fixture.store
        let lease = fixture.sourceLease
        let queue = TestDesktopQueue()
        fixture.client.desktopQueueClient = queue
        store.appStore.token = "test-token"
        store.setActiveWriterConflict(true, sessionID: lease.sessionID)
        let scope = ComposerDraftScopeKey.session(lease.sessionID)
        store.appendComposerDraftText("continue", to: scope)

        queue.probeError = MockError.timeout
        await store.prepareDesktopQueue(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.available, false)
        XCTAssertEqual(store.composerDraft(for: scope).text, "continue")
        queue.probeError = CodexAppServerSessionRuntimeError.serverQueueUnavailable("thread/queue/add")
        await store.prepareDesktopQueue(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.delivery, .unsupported)
        queue.probeError = nil
        await store.prepareDesktopQueue(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.canSend, true)
        XCTAssertTrue(queue.writes.isEmpty)

        queue.response = .unsupported
        await store.sendDesktopText(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "continue")
        XCTAssertEqual(store.desktopQueues[lease]?.canSend, false)
        await store.sendDesktopText(for: lease)
        await store.prepareDesktopQueue(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.canSend, true)
        XCTAssertEqual(queue.writes, ["continue"])
        XCTAssertEqual(store.selectedSessionID, lease.sessionID)
        XCTAssertTrue(fixture.client.requestedSessionForks.isEmpty)
    }

    func testManualDuplicateOfIdleSessionKeepsSourceWriterState() async {
        let fixture = makeFixture(sourceStatus: "history")
        fixture.store.setErrorMessage(
            "app-server 错误 -32600: thread source-thread already has an active writer",
            sessionID: fixture.source.id
        )
        XCTAssertEqual(fixture.store.errorMessage, L10n.text("ui.codex_active_writer_conflict"))

        let duplicated = await fixture.store.duplicateSessionInCurrentWorkspace(fixture.source)

        XCTAssertTrue(duplicated)
        XCTAssertEqual(fixture.client.requestedSessionForks, [
            RequestedSessionFork(
                threadID: fixture.source.resumeID ?? fixture.source.id,
                workspaceID: fixture.workspace.id,
                reason: .duplicate,
                lastTurnID: nil
            )
        ])
        XCTAssertEqual(fixture.store.selectedSessionID, fixture.forked.id)
        XCTAssertNil(fixture.store.errorMessage, "原会话的占用提示不能留在复制出的新会话中。")
        XCTAssertFalse(fixture.store.selectedSessionHasActiveWriterConflict)
        XCTAssertTrue(
            fixture.store.hasActiveWriterConflict(sessionID: fixture.source.id),
            "复制成功只能打开新 Thread，不能清除原会话的 writer 结论。"
        )
    }

    func testManualDuplicateCanSendFirstPromptToNewSession() async throws {
        let fixture = makeFixture(sourceStatus: "history")
        fixture.store.setErrorMessage(
            "app-server 错误 -32600: thread source-thread already has an active writer",
            sessionID: fixture.source.id
        )
        fixture.client.createSessionResults = [
            .success(try makeCreateSessionResponse(session: fixture.forked))
        ]

        let duplicated = await fixture.store.duplicateSessionInCurrentWorkspace(fixture.source)
        XCTAssertTrue(duplicated)
        XCTAssertNil(fixture.store.errorMessage)

        let sent = await fixture.store.sendTurn(CodexAppServerTurnPayload(
            prompt: "继续这个副本",
            options: .init(model: "gpt-test", modelProvider: "openai")
        ))

        XCTAssertTrue(sent)
        XCTAssertEqual(fixture.client.createPayloads.count, 1)
        XCTAssertEqual(fixture.client.createPayloads.first?.resumeID, fixture.forked.id)
        XCTAssertEqual(fixture.client.createPayloads.first?.prompt, "继续这个副本")
        XCTAssertNil(fixture.store.errorMessage)
        XCTAssertFalse(fixture.store.selectedSessionHasActiveWriterConflict)
        XCTAssertTrue(fixture.store.hasActiveWriterConflict(sessionID: fixture.source.id))
        fixture.store.clearConnectionData()
    }

    func testRetryReloadsLatestMessagesBeforeRecheckingWriterAccess() async throws {
        let project = makeProject(id: "proj-writer-retry-refresh")
        let source = makeSession(
            id: "source-writer-retry-refresh",
            projectID: project.id,
            title: "Desktop source",
            status: "running",
            source: "codex",
            resumeID: "source-writer-retry-refresh"
        )
        let client = OrderedHistoryPageClient(
            projects: [project],
            page: SessionsPage(sessions: [source])
        )
        let appStore = makeIsolatedAppStore()
        appStore.token = "writer-retry-token"
        let conversationStore = ConversationStore()
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            }
        )
        select(source: source, project: project, in: store)

        let staleHistoryTask = Task {
            await store.loadHistory(
                for: source,
                quiet: true,
                loadMode: .full,
                reason: .automatic
            )
        }
        await client.waitForHistoryRequestCount(1)

        let retryTask = Task { await store.retrySelectedSessionWriterAccess() }
        await client.waitForHistoryRequestCount(2)

        XCTAssertTrue(store.isRetryingSelectedWriterConflict)
        XCTAssertTrue(sockets.isEmpty, "最新历史返回前不能提前重判 writer。")
        XCTAssertTrue(store.hasActiveWriterConflict(sessionID: source.id))

        client.resolveHistoryRequest(
            at: 0,
            with: HistoryMessagesPage(messages: [
                CodexHistoryMessage(
                    id: "rollout:writer-retry-stale",
                    role: "assistant",
                    content: "后台旧快照",
                    createdAt: Date(timeIntervalSince1970: 207)
                )
            ])
        )
        _ = await staleHistoryTask.value
        XCTAssertTrue(sockets.isEmpty, "被替换的旧历史请求完成后不能开始 writer 重判。")
        XCTAssertTrue(conversationStore.messages(for: source.id).isEmpty)

        client.resolveHistoryRequest(
            at: 1,
            with: HistoryMessagesPage(messages: [
                CodexHistoryMessage(
                    id: "rollout:writer-retry-latest",
                    role: "assistant",
                    content: "Desktop 最新回复",
                    createdAt: Date(timeIntervalSince1970: 208)
                )
            ])
        )
        await retryTask.value

        XCTAssertEqual(client.requestedMessageLoadModes, [.full, .full])
        XCTAssertEqual(
            conversationStore.messages(for: source.id).map(\.content),
            ["Desktop 最新回复"]
        )
        XCTAssertEqual(sockets.count, 1)
        XCTAssertTrue(store.hasActiveWriterConflict(sessionID: source.id))

        let retrySocket = try XCTUnwrap(sockets.first)
        retrySocket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)

        XCTAssertFalse(store.hasActiveWriterConflict(sessionID: source.id))
        XCTAssertFalse(store.isRetryingSelectedWriterConflict)
    }

    func testRetryKeepsWriterConflictWhenLatestMessagesFailToLoad() async {
        let project = makeProject(id: "proj-writer-retry-failure")
        let source = makeSession(
            id: "source-writer-retry-failure",
            projectID: project.id,
            title: "Desktop source",
            status: "running",
            source: "codex",
            resumeID: "source-writer-retry-failure"
        )
        let client = OrderedHistoryPageClient(
            projects: [project],
            page: SessionsPage(sessions: [source])
        )
        let appStore = makeIsolatedAppStore()
        appStore.token = "writer-retry-failure-token"
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            }
        )
        select(source: source, project: project, in: store)

        let retryTask = Task { await store.retrySelectedSessionWriterAccess() }
        await client.waitForHistoryRequestCount(1)
        client.failHistoryRequest(at: 0, with: MockError.timeout)
        await retryTask.value

        XCTAssertTrue(sockets.isEmpty, "历史刷新失败时不能用旧快照继续重判 writer。")
        XCTAssertTrue(store.hasActiveWriterConflict(sessionID: source.id))
        XCTAssertFalse(store.isRetryingSelectedWriterConflict)
        XCTAssertEqual(store.selectedHistorySavingsNotice?.kind, .fullFailed)
        XCTAssertNil(store.visibleConversationError)
    }

    func testRunningOrReadOnlySessionCannotBypassForkGuard() async {
        let running = makeFixture(sourceStatus: "running")
        running.store.setActiveWriterConflict(true, sessionID: running.source.id)

        let ordinaryDuplicate = await running.store.duplicateSessionInCurrentWorkspace(running.source)

        XCTAssertFalse(ordinaryDuplicate)
        XCTAssertTrue(running.client.requestedSessionForks.isEmpty)

        var readOnlySource = makeFixture(sourceStatus: "history").source
        readOnlySource.canAcceptDirectInput = false
        let readOnly = makeFixture(source: readOnlySource)
        readOnly.store.setActiveWriterConflict(true, sessionID: readOnly.source.id)

        XCTAssertNil(readOnly.store.desktopQueueLease)
        let readOnlyDuplicate = await readOnly.store.duplicateSessionInCurrentWorkspace(readOnly.source)
        XCTAssertFalse(readOnlyDuplicate)
        XCTAssertTrue(readOnly.client.requestedSessionForks.isEmpty)
    }

    func testManualDuplicateReportsFailureAndRejectsConcurrentOperation() async {
        let failure = AgentAPIError.server(status: 409, message: "JSON-RPC fork rejected")
        let fixture = makeFixture(
            sourceStatus: "history",
            forkResult: .failure(failure)
        )
        fixture.store.setErrorMessage(
            "app-server 错误 -32600: thread source-thread already has an active writer",
            sessionID: fixture.source.id
        )
        fixture.store.duplicatingSessionIDs.insert(fixture.source.id)

        let blocked = await fixture.store.duplicateSessionInCurrentWorkspace(fixture.source)

        XCTAssertFalse(blocked)
        XCTAssertTrue(fixture.client.requestedSessionForks.isEmpty)
        fixture.store.duplicatingSessionIDs.remove(fixture.source.id)

        let duplicated = await fixture.store.duplicateSessionInCurrentWorkspace(fixture.source)

        XCTAssertFalse(duplicated)
        XCTAssertEqual(fixture.client.requestedSessionForks.count, 1)
        XCTAssertEqual(
            fixture.store.operationFeedback?.message,
            L10n.format("ui.duplicate_session_failed_value", L10n.text("ui.error_rejected"))
        )
        XCTAssertTrue(fixture.store.hasActiveWriterConflict(sessionID: fixture.source.id))
        XCTAssertEqual(fixture.store.selectedSessionID, fixture.source.id)
        XCTAssertEqual(fixture.store.errorMessage, L10n.text("ui.codex_active_writer_conflict"))
    }

    func testOldHostCompletionDoesNotReleaseNewHostDuplicateLock() async throws {
        let project = makeProject(id: "proj-host-scoped-fork")
        let source = makeSession(
            id: "same-session-id",
            projectID: project.id,
            title: "Shared source",
            status: "history",
            source: "codex",
            resumeID: "same-thread-id"
        )
        let workspace = AgentWorkspace(project: project)
        let forked = makeSession(
            id: "forked-thread",
            projectID: project.id,
            title: "Forked",
            status: "history",
            source: "codex",
            resumeID: "forked-thread"
        )
        let firstGate = WorkspaceResolveGate()
        let secondGate = WorkspaceResolveGate()
        let firstClient = MockSessionStoreClient(
            projects: [project],
            sessions: [source],
            sessionForkResults: ["same-thread-id": .success(forked)],
            resolveWorkspaceHandler: { _ in try await firstGate.response() }
        )
        let secondClient = MockSessionStoreClient(
            projects: [project],
            sessions: [source],
            sessionForkResults: ["same-thread-id": .success(forked)],
            resolveWorkspaceHandler: { _ in try await secondGate.response() }
        )
        let appStore = makeIsolatedAppStore()
        var activeClient = firstClient
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { activeClient }
        )

        select(source: source, project: project, in: store)
        let firstTask = Task { await store.duplicateSessionInCurrentWorkspace(source) }
        await firstGate.waitUntilRequested()

        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.208:8787",
            token: "host-b-token",
            profileTarget: .newProfile(id: "writer-host-b", displayName: "Writer Host B"),
            installationID: "writer-host-b-installation"
        ))
        store.clearConnectionData()
        activeClient = secondClient
        select(source: source, project: project, in: store)

        let secondTask = Task { await store.duplicateSessionInCurrentWorkspace(source) }
        await secondGate.waitUntilRequested()

        firstGate.resolve(workspace)
        let firstResult = await firstTask.value
        XCTAssertFalse(firstResult)
        XCTAssertTrue(
            store.duplicatingSessionIDs.contains(source.id),
            "旧 Host 的 defer 不能释放新 Host 上同名 Session 的操作锁。"
        )

        secondGate.resolve(workspace)
        let secondResult = await secondTask.value
        XCTAssertTrue(secondResult)
        XCTAssertFalse(store.duplicatingSessionIDs.contains(source.id))
    }

    private func prepareDesktopFixture(
        sourceStatus: String = "running", forkResult: Result<AgentSession, Error>? = nil
    ) -> (DesktopQueueFixture, TestDesktopQueue) {
        let fixture = makeFixture(sourceStatus: sourceStatus, forkResult: forkResult)
        let desktop = TestDesktopQueue()
        fixture.client.desktopQueueClient = desktop
        fixture.store.appStore.token = "fixture"
        fixture.store.setActiveWriterConflict(true, sessionID: fixture.source.id)
        fixture.store.desktopQueues[fixture.sourceLease] = DesktopQueueState(available: true)
        return (fixture, desktop)
    }

    func testDesktopReceiptsAreIndependentOfTheNextDraftAndLateHistory() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        desktop.response = .queued
        store.updateDesktopText("one", for: lease)
        await store.sendDesktopText(for: lease)
        let first = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        store.updateDesktopText("two", for: lease)
        await store.sendDesktopText(for: lease)
        let second = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(store.desktopQueues[lease]?.receipts.map(\.id), [first, second])
        store.updateDesktopText("three", for: lease)
        _ = store.conversationStore.updateSendStatus(clientMessageID: first, sessionID: lease.sessionID, status: .confirmed)
        store.reconcileDesktopQueueHistory(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.receipts.map(\.id), [second])
        desktop.checked = .started
        await store.checkDesktopQueue(for: lease, id: second)
        XCTAssertEqual(store.desktopQueues[lease]?.receipts, [])
        XCTAssertEqual(store.desktopQueues[lease]?.text, "three")
        XCTAssertEqual(desktop.writes, ["one", "two"])
    }

    func testPriorReceiptConfirmationKeepsRejectedDraftVisibleUntilEdited() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        desktop.response = .queued
        store.updateDesktopText("first", for: lease)
        await store.sendDesktopText(for: lease)
        let first = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        desktop.response = .rejected
        store.updateDesktopText("second", for: lease)
        await store.sendDesktopText(for: lease)

        desktop.checked = .started
        await store.checkDesktopQueue(for: lease, id: first)
        XCTAssertNil(store.desktopQueues[lease]?.pendingID)
        XCTAssertEqual(store.desktopQueues[lease]?.delivery, .rejected)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "second")
        store.updateDesktopText("revised", for: lease)
        XCTAssertNil(store.desktopQueues[lease]?.delivery)
        XCTAssertEqual(desktop.writes, ["first", "second"])
    }

    func testDesktopUncertainSubmissionBlocksOnlySendingAndPreservesPreviousReceipt() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        desktop.response = .queued
        store.updateDesktopText("accepted", for: lease)
        await store.sendDesktopText(for: lease)
        let first = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        desktop.response = .rejected
        store.updateDesktopText("refused", for: lease)
        await store.sendDesktopText(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.pendingID, first)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "refused")
        XCTAssertTrue(store.desktopQueues[lease]?.rejectedDraft == true)
        desktop.response = .unconfirmed
        store.updateDesktopText("unknown", for: lease)
        await store.sendDesktopText(for: lease)
        let id = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        store.updateDesktopText("unsent", for: lease)
        await store.sendDesktopText(for: lease)
        XCTAssertEqual(desktop.writes, ["accepted", "refused", "unknown"])
        store.dismissUnconfirmedDesktopText(for: lease, id: id)
        XCTAssertEqual(store.desktopQueues[lease]?.pendingID, first)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "unsent")
        store.releaseDesktopQueue(for: lease)
        XCTAssertEqual(store.composerDraft(for: .session(lease.sessionID)).text, "unsent")
    }

    func testUnsupportedFollowUpDoesNotLosePriorReceiptOrRetryTheDraft() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        desktop.response = .queued
        store.updateDesktopText("queued", for: lease)
        await store.sendDesktopText(for: lease)
        let first = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        desktop.response = .unsupported
        store.updateDesktopText("keep", for: lease)
        await store.sendDesktopText(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.pendingID, first)
        XCTAssertEqual(store.desktopQueues[lease]?.canSend, false)
        desktop.checked = .started
        await store.checkDesktopQueue(for: lease, id: first)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "keep")
        XCTAssertEqual(store.desktopQueues[lease]?.canSend, false)
        await store.prepareDesktopQueue(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.canSend, true)
        XCTAssertEqual(desktop.writes, ["queued", "keep"])
    }

    func testDesktopInterruptionRequiresEndedTurnAndQueueAndNeverResumesByItself() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        let id = lease.sessionID
        store.updateDesktopText("draft", for: lease)
        func snapshot(ended: Bool, queued: Bool, goal: ThreadGoalStatus? = nil) -> DesktopTurnSnapshot {
            .init(sessionID: id, cwd: fixture.source.dir, turnID: "last", interruptedAt: ended ? Date() : nil,
                  goal: goal, firstQueued: queued ? .init(id: "head", clientID: "q", preview: "text") : nil,
                  supportsQueueStart: true)
        }
        for current in [snapshot(ended: false, queued: true), snapshot(ended: true, queued: false),
                        snapshot(ended: true, queued: true, goal: .active)] {
            desktop.snapshots[id] = current
            await store.refreshDesktopQueueInterruption(for: lease)
            XCTAssertNil(store.desktopQueues[lease]?.interruptedTurnID)
        }
        desktop.snapshots[id] = snapshot(ended: true, queued: true)
        await store.refreshDesktopQueueInterruption(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.interruptedTurnID, "last")
        await store.sendDesktopText(for: lease)
        XCTAssertTrue(desktop.writes.isEmpty)
        XCTAssertTrue(desktop.resumed.isEmpty)
        XCTAssertTrue(desktop.handoff.isEmpty)
        desktop.snapshots[id] = snapshot(ended: false, queued: false)
        await store.refreshDesktopQueueInterruption(for: lease)
        XCTAssertTrue(store.desktopQueues[lease]?.canSend == true)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "draft")
    }

    func testOfflineDesktopDraftCanBeEditedButCannotDispatch() async {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        store.networkReachabilityStatus = .unsatisfied
        store.updateDesktopText("offline", for: fixture.sourceLease)
        await store.sendDesktopText(for: fixture.sourceLease)
        XCTAssertTrue(desktop.writes.isEmpty)
        XCTAssertEqual(store.desktopQueues[fixture.sourceLease]?.text, "offline")
    }

    func testDesktopForkCanLeaveAnUnsentDraftWithTheOriginalQueue() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        desktop.response = .queued
        store.updateDesktopText("accepted", for: lease)
        await store.sendDesktopText(for: lease)
        store.updateDesktopText("keep", for: lease)
        try await store.forkDesktopSession(lease, title: "branch", separateWorktree: false, includeDraft: false)
        XCTAssertEqual(store.selectedDesktopOrigin?.id, fixture.source.id)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "keep")
        XCTAssertEqual(store.desktopQueues[lease]?.receipts.map(\.text), ["accepted"])
        XCTAssertTrue(store.composerDraft(for: .session(fixture.forked.id)).isEmpty)
        XCTAssertEqual(desktop.writes, ["accepted"])
    }

    func testDesktopSideChatCopiesOnlyReviewedTextIntoLocalDraft() throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        store.updateDesktopText("original", for: lease)
        _ = store.conversationStore.mergeExternalLiveTurnSnapshot([
            CodexHistoryMessage(role: "user", content: "confirmed", createdAt: Date(), turnID: "one")
        ], sessionID: lease.sessionID)
        store.conversationStore.appendLocalUser("pending", sessionID: lease.sessionID, clientMessageID: "pending",
                                                sendStatus: .sent, userDelivery: .desktopQueued)
        let excerpt = try XCTUnwrap(store.desktopSideChatExcerpt(for: lease))
        XCTAssertTrue(excerpt.contains("confirmed"))
        XCTAssertFalse(excerpt.contains("pending"))
        try store.openDesktopSideChat(lease, excerpt: excerpt)
        let draft = try XCTUnwrap(store.selectedSession)
        XCTAssertTrue(draft.isLocalDraft)
        XCTAssertEqual(store.selectedDesktopOrigin?.id, fixture.source.id)
        XCTAssertEqual(store.composerDraft(for: .session(draft.id)).text, excerpt)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "original")
        XCTAssertTrue(fixture.client.createPayloads.isEmpty)
        XCTAssertTrue(desktop.writes.isEmpty)
        XCTAssertThrowsError(try store.openDesktopSideChat(lease, excerpt: excerpt))
    }

    func testDesktopForkOnlyCopiesCompleteHistoryAndNeverReplaysAnAcceptedMessage() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        desktop.response = .queued
        store.updateDesktopText("already queued", for: lease)
        await store.sendDesktopText(for: lease)
        let pending = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        let title = DesktopForkTitle.suggested(fixture.source.title)
        try await store.forkDesktopSession(lease, title: title, separateWorktree: false)
        XCTAssertEqual(desktop.completedReads, ["source-resume"])
        XCTAssertEqual(fixture.client.requestedSessionForks, [
            RequestedSessionFork(threadID: "source-resume", workspaceID: fixture.workspace.id,
                                 reason: .desktopContinuation, lastTurnID: "complete")
        ])
        XCTAssertEqual(fixture.client.requestedThreadNames, [
            RequestedThreadName(threadID: fixture.forked.id, name: "mimi · Desktop source")
        ])
        XCTAssertTrue(store.hasActiveWriterConflict(sessionID: lease.sessionID))
        XCTAssertEqual(store.desktopQueues[lease]?.pendingID, pending)
        XCTAssertEqual(store.desktopQueues[lease]?.delivery, .queued)
        XCTAssertTrue(store.composerDraft(for: .session(fixture.forked.id)).isEmpty)
        XCTAssertEqual(store.selectedSessionID, fixture.forked.id)
        XCTAssertEqual(desktop.writes, ["already queued"])
        XCTAssertTrue(desktop.resumed.isEmpty)
        XCTAssertTrue(fixture.client.createPayloads.isEmpty)
    }

    func testDesktopForkTransfersUnsentDraftAndSurvivesRenameFailure() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        store.updateDesktopText("continue here", for: fixture.sourceLease)
        fixture.client.setThreadNameError = MockError.unimplemented
        try await store.forkDesktopSession(fixture.sourceLease, title: "Custom", separateWorktree: false)
        XCTAssertEqual(store.selectedSessionID, fixture.forked.id)
        XCTAssertEqual(store.composerDraft(for: .session(fixture.forked.id)).text, "continue here")
        XCTAssertEqual(store.desktopQueues[fixture.sourceLease]?.text, "")
        XCTAssertTrue(desktop.writes.isEmpty)
        XCTAssertEqual(fixture.client.requestedThreadNames.first?.name, "Custom")
        XCTAssertEqual(fixture.client.requestedSessionForks.count, 1)
    }

    func testDesktopWorktreeForkKeepsOriginalAttachmentsAndSendsOnlyTheChosenTitle() async throws {
        let target = makeSession(id: "other", projectID: "new-worktree", title: "copy", status: "history", source: "codex")
        let (fixture, desktop) = prepareDesktopFixture(forkResult: .success(target))
        let store = fixture.store
        let lease = fixture.sourceLease
        let original = ComposerDraftSnapshot(
            text: "original", attachments: [.localImage(path: "/tmp/proj-writer-fork/image.png")],
            voiceDraftNeedsReview: false
        )
        store.saveComposerDraft(original, for: .session(lease.sessionID))
        store.updateDesktopText("only text", for: lease)
        try await store.forkDesktopSession(lease, title: "  新标题  ", separateWorktree: true)
        XCTAssertEqual(store.selectedSessionID, target.id)
        XCTAssertEqual(fixture.client.requestedWorktreeCreates.count, 1)
        XCTAssertEqual(fixture.client.requestedSessionForks.first?.workspaceID, target.projectID)
        XCTAssertEqual(fixture.client.requestedThreadNames, [.init(threadID: target.id, name: "新标题")])
        XCTAssertEqual(store.composerDraft(for: .session(lease.sessionID)), original)
        XCTAssertEqual(store.composerDraft(for: .session(target.id)).text, "only text")
        XCTAssertTrue(store.composerDraft(for: .session(target.id)).attachments.isEmpty)
        XCTAssertTrue(desktop.writes.isEmpty)
        XCTAssertFalse(store.isCreatingWorktree)
    }

    func testDesktopForkRejectsSourceEchoBeforeRenaming() async {
        let source = makeSession(id: "source-resume", projectID: "proj-writer-fork", title: "source",
                                 status: "running", source: "codex")
        let (fixture, _) = prepareDesktopFixture(forkResult: .success(source))
        await XCTAssertThrowsErrorAsync(
            try await fixture.store.forkDesktopSession(fixture.sourceLease, title: "new", separateWorktree: false)
        )
        XCTAssertTrue(fixture.client.requestedThreadNames.isEmpty)
        XCTAssertEqual(fixture.store.selectedSessionID, fixture.sourceLease.sessionID)
    }

    func testDesktopForkRequiresCompleteTurnBeforeAnyCreation() async {
        let (fixture, desktop) = prepareDesktopFixture()
        desktop.completed = nil
        let store = fixture.store
        store.updateDesktopText("draft", for: fixture.sourceLease)
        do {
            try await store.forkDesktopSession(fixture.sourceLease, title: "new", separateWorktree: true)
            XCTFail("must not fork at an in-flight turn")
        } catch DesktopContinuationError.noCompleteTurn {}
        catch { XCTFail("unexpected error \(error)") }
        XCTAssertTrue(fixture.client.requestedWorktreeCreates.isEmpty)
        XCTAssertTrue(fixture.client.requestedSessionForks.isEmpty)
        XCTAssertTrue(fixture.client.requestedThreadNames.isEmpty)
        XCTAssertEqual(store.selectedSessionID, fixture.source.id)
        XCTAssertEqual(store.desktopQueues[fixture.sourceLease]?.text, "draft")
        XCTAssertTrue(store.duplicatingSessionIDs.isEmpty)
        XCTAssertFalse(store.isCreatingWorktree)
    }

    func testDesktopForkRejectsOrdinaryThreadsAndStaleSelection() async {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        store.setActiveWriterConflict(false, sessionID: lease.sessionID)
        await XCTAssertThrowsErrorAsync(try await store.forkDesktopSession(lease, title: "new", separateWorktree: false))
        XCTAssertTrue(desktop.completedReads.isEmpty)
        store.setActiveWriterConflict(true, sessionID: lease.sessionID)
        desktop.onReadBoundary = { @MainActor in store.selectedSessionID = "other" }
        await XCTAssertThrowsErrorAsync(try await store.forkDesktopSession(lease, title: "new", separateWorktree: false))
        XCTAssertTrue(fixture.client.requestedSessionForks.isEmpty)
        XCTAssertEqual(store.selectedSessionID, "other")
    }

    func testDesktopTitleStripsRepeatedPrefixAndKeepsUnicodeBoundaries() {
        XCTAssertEqual(DesktopForkTitle.suggested("  mimi · MIMI · A\nB · 副本 "), "mimi · A B")
        XCTAssertEqual(DesktopForkTitle.suggested("mimi · Chat · Copy"), "mimi · Chat")
        XCTAssertTrue(DesktopForkTitle.suggested("").hasPrefix("mimi · "))
        XCTAssertEqual(DesktopForkTitle.suggested("mimi · "), DesktopForkTitle.suggested(""))
        XCTAssertEqual(DesktopForkTitle.suggested("发布 · 副本 · Copy · 续聊"), "mimi · 发布")
        let title = DesktopForkTitle.suggested(String(repeating: "🥑", count: 300))
        XCTAssertLessThanOrEqual(title.utf8.count, 256)
        XCTAssertTrue(title.hasSuffix("🥑"))
        XCTAssertEqual(DesktopForkTitle.limited("  新标题  "), "新标题")
    }

    func testDesktopHandoffChecksAgainBeforeQuitAndNeverResumesAnUncheckedGoal() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        let names = ["goal", "manual", "completed", "old", "changed", "other", "paused"]
        for id in names {
            store.sessions.append(makeSession(
                id: id, projectID: fixture.source.projectID, title: id, status: "history", source: "codex"
            ))
        }
        let originals = store.sessions
        // A recent thread can be missing from the current sidebar. The
        // selected source may also be returned by the same discovery page.
        desktop.recent = [fixture.source, try XCTUnwrap(originals.first { $0.id == "other" })]
        store.sessions.removeAll { $0.id == "other" }
        func snapshot(_ session: AgentSession, _ ended: Bool, turn: String = "turn") -> DesktopTurnSnapshot {
            DesktopTurnSnapshot(
                sessionID: session.id, cwd: session.dir, turnID: turn,
                interruptedAt: ended ? Date(timeIntervalSince1970: 3) : nil,
                goal: session.id == "goal" ? .active : (session.id == "paused" ? .paused : nil),
                firstQueued: nil, supportsQueueStart: true
            )
        }
        for session in originals { desktop.snapshots[session.id] = snapshot(session, session.id == "old") }
        let plan = try await store.prepareDesktopHandoff(for: lease)
        XCTAssertTrue(plan.canQuit)
        XCTAssertEqual(plan.candidates.filter { $0.id == lease.sessionID }.count, 1)
        XCTAssertTrue(plan.candidates.contains { $0.id == "other" })
        XCTAssertNil(store.sessionsByID["other"])
        XCTAssertFalse(plan.candidates.contains(where: { $0.id == "old" }))
        XCTAssertTrue(desktop.resumed.isEmpty)
        let manual = try XCTUnwrap(originals.first(where: { $0.id == "manual" }))
        desktop.snapshots["manual"] = snapshot(manual, true)
        let result = try await store.confirmDesktopQuit(plan)
        XCTAssertFalse(result.candidates.contains(where: { $0.id == "manual" }))
        XCTAssertEqual(desktop.handoff.map(\.action), ["prepare", "quit"])
        XCTAssertEqual(desktop.handoff.last?.confirmationID, "preview")
        XCTAssertEqual(desktop.handoff.last?.confirmed, true)
        XCTAssertTrue(desktop.resumed.isEmpty)
        for session in originals {
            desktop.snapshots[session.id] = snapshot(session, true, turn: session.id == "changed" ? "new" : "turn")
        }
        desktop.snapshots["completed"] = nil
        try await store.checkDesktopInterruptions(result)
        let batch = try XCTUnwrap(store.desktopRecovery)
        XCTAssertEqual(Set(batch.selection.map(\.id)), [lease.sessionID, "goal", "other"])
        XCTAssertTrue(batch.allSelected)
        XCTAssertTrue(desktop.resumed.isEmpty)
        store.desktopRecovery?.selectAll(false)
        XCTAssertEqual(store.desktopRecovery?.selection.count, 0)
        store.desktopRecovery?.selectAll(true)
        let goalIndex = try XCTUnwrap(batch.rows.firstIndex(where: { $0.id == "goal" }))
        store.desktopRecovery?.rows[goalIndex].selected = false
        desktop.failures["other"] = .busy
        desktop.outcomes[lease.sessionID] = .finished
        await store.startSelectedDesktopTasks(batchID: batch.id)
        XCTAssertEqual(Set(desktop.resumed), [lease.sessionID, "other"])
        XCTAssertEqual(store.desktopRecovery?.selection.map(\.id), ["other"])
        XCTAssertEqual(store.sessionsByID[lease.sessionID]?.status, "completed")
        XCTAssertNil(store.sessionsByID[lease.sessionID]?.activeTurnID)
        desktop.failures["other"] = nil
        desktop.outcomes["other"] = .unknown
        await store.startSelectedDesktopTasks(batchID: batch.id)
        store.desktopRecovery?.selectAll(true)
        XCTAssertEqual(store.desktopRecovery?.selection.map(\.id), ["goal"])
        XCTAssertEqual(desktop.resumed.filter { $0 == "other" }.count, 2)
        XCTAssertEqual(desktop.resumed.filter { $0 == lease.sessionID }.count, 1)
        XCTAssertFalse(desktop.resumed.contains("goal"))
        for id in [lease.sessionID, "other", "goal"] {
            XCTAssertNil(store.sessionControlStateByID[id], "finished, uncertain and unselected rows must not claim control")
        }
        let goalSession = try XCTUnwrap(store.sessionsByID["goal"])
        store.selectedSessionID = goalSession.id
        XCTAssertTrue(store.awaitingDesktopRecovery(goalSession.id))
        XCTAssertFalse(store.canControlSession(goalSession))
        store.disconnectWebSocket()
        store.connectWebSocket(goalSession, allowNonRunning: true)
        XCTAssertNil(store.connectedSessionID)
        XCTAssertFalse(store.shouldAutoReconnectWebSocket(sessionID: goalSession.id))
        XCTAssertEqual(store.selectedDesktopRecovery?.id, batch.id)
        XCTAssertTrue(desktop.writes.isEmpty)
        XCTAssertTrue(fixture.client.requestedSessionForks.isEmpty)
    }

    func testDesktopQuitRejectionOrExpiredSelectionNeverStartsRecovery() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let plan = try await store.prepareDesktopHandoff(for: fixture.sourceLease)
        desktop.quitState = "waiting"
        let waiting = try await store.confirmDesktopQuit(plan)
        await XCTAssertThrowsErrorAsync(try await store.checkDesktopInterruptions(waiting))
        await XCTAssertThrowsErrorAsync(try await store.checkDesktopInterruptions(waiting, manual: true))
        XCTAssertNil(store.desktopRecovery)
        store.selectedSessionID = "other"
        await XCTAssertThrowsErrorAsync(try await store.confirmDesktopQuit(plan))
        XCTAssertEqual(desktop.handoff.map(\.action), ["prepare", "quit", "status", "status", "status"])
        XCTAssertTrue(desktop.resumed.isEmpty)
    }

    func testDelayedQuitAndLostReceiptAutomaticallyReachSelectionWithoutResendingQuit() async throws {
        for scenario in ["waiting", "lost", "not_running"] {
            let (fixture, desktop) = prepareDesktopFixture()
            let store = fixture.store
            let lease = fixture.sourceLease
            func snapshot(_ ended: Date?) -> DesktopTurnSnapshot {
                .init(sessionID: lease.sessionID, cwd: fixture.source.dir, turnID: "original", interruptedAt: ended,
                      goal: nil, firstQueued: nil, supportsQueueStart: true)
            }
            desktop.snapshots[lease.sessionID] = snapshot(nil)
            let plan = try await store.prepareDesktopHandoff(for: lease)
            desktop.quitState = scenario
            desktop.statuses = scenario == "waiting" ? ["waiting", "not_running"] : ["not_running"]
            desktop.onStatus = { store.setActiveWriterConflict(false, sessionID: lease.sessionID) }
            let result = try await store.confirmDesktopQuit(plan)
            XCTAssertTrue(result.desktopClosed, scenario)
            desktop.snapshots[lease.sessionID] = snapshot(Date(timeIntervalSince1970: 4))
            try await store.checkDesktopInterruptions(result)
            XCTAssertEqual(store.desktopRecovery?.selection.map(\.id), [lease.sessionID])
            let count = scenario == "waiting" ? 2 : (scenario == "lost" ? 1 : 0)
            XCTAssertEqual(desktop.handoff.map(\.action), ["prepare", "quit"] + Array(repeating: "status", count: count))
            XCTAssertTrue(desktop.handoff.dropFirst(2).allSatisfy { !$0.confirmed && $0.confirmationID == "preview" })
            XCTAssertTrue(desktop.resumed.isEmpty)
        }
    }

    func testQuitRecheckStopsAtRelaunchOrSelectionChange() async throws {
        for changed in [false, true] {
            let (fixture, desktop) = prepareDesktopFixture()
            let store = fixture.store
            let plan = try await store.prepareDesktopHandoff(for: fixture.sourceLease)
            desktop.quitState = "unknown"
            desktop.statuses = [changed ? "not_running" : "changed", "not_running"]
            if changed {
                desktop.onStatus = { store.selectedSessionID = "other" }
                await XCTAssertThrowsErrorAsync(try await store.confirmDesktopQuit(plan))
            } else {
                let result = try await store.confirmDesktopQuit(plan)
                XCTAssertEqual(result.response.state, "changed")
                XCTAssertFalse(result.canCheckInterruptions)
            }
            XCTAssertEqual(desktop.handoff.map(\.action), ["prepare", "quit", "status"])
            XCTAssertNil(store.desktopRecovery)
            XCTAssertNil(store.desktopHandoffInFlight)
            XCTAssertTrue(desktop.resumed.isEmpty)
        }
    }

    func testPendingQuitRecheckPreservesOriginalTurnAndExplicitDeselection() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        func snapshot(_ ended: Date?) -> DesktopTurnSnapshot {
            .init(sessionID: lease.sessionID, cwd: fixture.source.dir, turnID: "same", interruptedAt: ended,
                  goal: nil, firstQueued: nil, supportsQueueStart: true)
        }
        desktop.snapshots[lease.sessionID] = snapshot(nil)
        let plan = try await store.prepareDesktopHandoff(for: lease)
        desktop.quitState = "unknown"
        desktop.statuses = ["unsupported"]
        let uncertain = try await store.confirmDesktopQuit(plan)
        XCTAssertFalse(uncertain.canCheckInterruptions)
        desktop.prepareState = "not_running"
        desktop.snapshots[lease.sessionID] = snapshot(Date(timeIntervalSince1970: 4))
        let checked = try await store.refreshDesktopHandoff(uncertain)
        try await store.checkDesktopInterruptions(checked, manual: true)
        XCTAssertEqual(store.desktopRecovery?.selection.map(\.id), [lease.sessionID])
        store.desktopRecovery?.selectAll(false)
        try await store.checkDesktopInterruptions(checked, manual: true)
        XCTAssertEqual(store.desktopRecovery?.selection.count, 0)
        XCTAssertEqual(desktop.handoff.map(\.action), ["prepare", "quit", "status", "prepare"])
        XCTAssertTrue(desktop.resumed.isEmpty)
    }

    func testAnotherTurnAfterPreviewPreventsQuit() async throws {
        for state in ["running", "interrupted", "idle"] {
            let (fixture, desktop) = prepareDesktopFixture()
            let lease = fixture.sourceLease
            func snapshot(_ id: String, ended: Date? = nil) -> DesktopTurnSnapshot {
                .init(sessionID: lease.sessionID, cwd: fixture.source.dir, turnID: id, interruptedAt: ended,
                      goal: nil, firstQueued: nil, supportsQueueStart: true)
            }
            if state != "idle" {
                desktop.snapshots[lease.sessionID] = snapshot("before", ended: state == "interrupted" ? Date() : nil)
            }
            let plan = try await fixture.store.prepareDesktopHandoff(for: lease)
            desktop.snapshots[lease.sessionID] = snapshot("new")
            await XCTAssertThrowsErrorAsync(try await fixture.store.confirmDesktopQuit(plan))
            XCTAssertEqual(desktop.handoff.map(\.action), ["prepare"], state)
            XCTAssertNil(fixture.store.desktopRecovery)
        }
    }

    func testUnconfirmedForkNeverRenamesOrMovesTheDraft() async throws {
        let (fixture, _) = prepareDesktopFixture(
            forkResult: .failure(CodexAppServerSessionRuntimeError.forkResultUnconfirmed)
        )
        let lease = fixture.sourceLease
        let store = fixture.store
        store.updateDesktopText("draft", for: lease)
        do {
            try await store.forkDesktopSession(lease, title: "copy", separateWorktree: false)
            XCTFail("Missing copy confirmation")
        } catch DesktopContinuationError.uncertain {}
        XCTAssertEqual(fixture.client.requestedSessionForks.count, 1)
        XCTAssertTrue(fixture.client.requestedThreadNames.isEmpty)
        XCTAssertEqual(store.selectedSessionID, lease.sessionID)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "draft")
    }

    func testCorrectedInputCapabilityRestoresOnlyInitiatingDeviceControl() throws {
        let phone = makeFixture(sourceStatus: "running")
        let pad = makeFixture(source: phone.source)
        phone.store.setSessionControlState(.takenOver, sessionID: phone.source.id)
        var snapshot = phone.source
        snapshot.canAcceptDirectInput = false
        for device in [phone, pad] {
            device.store.applyLiveSessionIndexUpdate(snapshot)
            XCTAssertFalse(device.store.canControlSession(device.store.selectedSession))
            XCTAssertFalse(device.store.selectedSessionAllowsTakeOver)
            let row = SessionRowActionState(session: snapshot, sessionStore: device.store)
            XCTAssertTrue(row.isObserving)
            XCTAssertFalse(row.canTakeOver)
        }
        snapshot.canAcceptDirectInput = true
        for device in [phone, pad] { device.store.applyLiveSessionIndexUpdate(snapshot) }
        XCTAssertTrue(phone.store.canControlSession(phone.store.selectedSession))
        XCTAssertFalse(pad.store.canControlSession(pad.store.selectedSession))
        XCTAssertTrue(pad.store.selectedSessionAllowsTakeOver)
        XCTAssertTrue(SessionRowActionState(session: snapshot, sessionStore: pad.store).canTakeOver)
        snapshot.cwdMissing = true
        phone.store.applyLiveSessionIndexUpdate(snapshot)
        XCTAssertFalse(phone.store.canControlSession(phone.store.selectedSession))
        XCTAssertFalse(phone.store.selectedSessionAllowsTakeOver)
    }

    func testTakeoverMenuRejectsOldHostAndOldTurnBeforeConnecting() {
        let fixture = makeFixture(sourceStatus: "running")
        let store = fixture.store
        store.appStore.token = "fixture"
        var session = fixture.source
        session.activeTurnID = "live"
        store.upsert(session)
        let host = store.appStore.activeHostScope
        let old = HostScope(profileID: "previous", installationID: "other", generation: 1)
        var stale = session
        stale.activeTurnID = "previous"
        for action in [SessionRowAction.takeOver(stale, hostScope: host), .takeOver(session, hostScope: old)] {
            SessionRowActionDispatcher.perform(action, in: store) { _ in XCTFail("unexpected sheet") }
            XCTAssertNil(store.connectedSessionID)
            XCTAssertNil(store.sessionControlStateByID[session.id])
        }
        SessionRowActionDispatcher.perform(.takeOver(session, hostScope: host), in: store) { _ in XCTFail("unexpected sheet") }
        XCTAssertEqual(store.connectedSessionID, session.id)
        XCTAssertFalse(store.canControlSession(session))
        store.disconnectWebSocket()
    }

    func testSlowObservationHistoryCannotDetachAnInFlightOrConfirmedTakeover() async throws {
        let project = makeProject(id: "desktop")
        let running = makeSession(id: "main", projectID: project.id, title: "Running",
                                  status: "running", source: "codex", activeTurnID: "current")
        for alreadyConnected in [false, true] {
            let client = OrderedHistoryPageClient(projects: [project], page: SessionsPage(sessions: [running]))
            let appStore = makeIsolatedAppStore()
            appStore.token = "test-token"
            let socket = MockWebSocketClient()
            let store = SessionStore(
                appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }, webSocketFactory: { socket }
            )
            await store.refreshAll(autoAttach: false)
            let opening = Task { await store.selectSession(running) }
            await client.waitForHistoryRequestCount(1)
            store.takeOverSelectedSession()
            if alreadyConnected {
                socket.emitStatus(.connected)
                try await waitForWebSocketStatus(.connected, store: store)
            }
            client.resolveHistoryRequest(at: 0, with: HistoryMessagesPage(messages: []))
            let opened = await opening.value
            XCTAssertTrue(opened)
            XCTAssertEqual(store.connectedSessionID, running.id)
            if !alreadyConnected {
                XCTAssertFalse(store.canControlSession(running))
                socket.emitStatus(.connected)
                try await waitForWebSocketStatus(.connected, store: store)
            }
            XCTAssertTrue(store.canControlSession(running))
            XCTAssertEqual(socket.connectedSessionIDs, [running.id])
            XCTAssertTrue(socket.sentTurns.isEmpty)
            store.disconnectWebSocket()
        }
    }

    func testCodexTakeoverRejectsConflictStaleConnectionAndReadOnlyOpeningState() async throws {
        let project = makeProject(id: "takeover")
        let running = makeSession(id: "main", projectID: project.id, title: "Running",
                                  status: "running", source: "codex", activeTurnID: "turn")
        for scenario in ["conflict", "replaced", "ended", "readOnly", "differentTurn", "selection"] {
            let appStore = makeIsolatedAppStore()
            appStore.token = "test-token"
            let client = MockSessionStoreClient(projects: [project], sessions: [running], messagesResult: [])
            let socket = MockWebSocketClient()
            let store = SessionStore(
                appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }, webSocketFactory: { socket }
            )
            store.sessions = [running]
            store.selectedSessionID = running.id
            store.takeOverSelectedSession()
            let callback = try XCTUnwrap(socket.onStatus)
            if scenario == "conflict" {
                let conflict = "app-server -32600: already has an active writer"
                callback(.failed(conflict))
                try await waitForWebSocketStatus(.failed(conflict), store: store)
                XCTAssertTrue(store.hasActiveWriterConflict(sessionID: running.id))
            } else if scenario == "replaced" {
                store.disconnectWebSocket()
                store.connectWebSocket(running)
                callback(.connected)
                socket.emitStatus(.connected)
                try await waitForWebSocketStatus(.connected, store: store)
            } else {
                var latest = running
                switch scenario {
                case "ended":
                    latest.status = "completed"
                    latest.activeTurnID = nil
                case "differentTurn": latest.activeTurnID = "next"
                case "selection": _ = store.reserveSelectionIntent()
                default: latest.canAcceptDirectInput = false
                }
                callback(.connected)
                socket.emitEvent(.session(latest))
                try await waitForWebSocketStatus(.connected, store: store)
                await store.flushRuntimeEvents(lease: .init(hostScope: appStore.activeHostScope, sessionID: running.id))
            }
            XCTAssertNil(store.sessionControlStateByID[running.id], scenario)
            XCTAssertNotEqual(store.statusMessage, L10n.text("ui.taken_over_to_ipad"), scenario)
            XCTAssertTrue(socket.sentTurns.isEmpty, scenario)
            XCTAssertTrue(socket.sentGuidance.isEmpty, scenario)
            store.disconnectWebSocket()
        }
    }

    func testQuitPreservesPreviouslyInterruptedSourceForExplicitRecovery() async throws {
        for quitState in ["exited", "lost"] {
            let (fixture, desktop) = prepareDesktopFixture()
            let store = fixture.store
            let lease = fixture.sourceLease
            let active = makeSession(
                id: "active-at-preview", projectID: fixture.source.projectID,
                title: "Active", status: "history", source: "codex"
            )
            store.sessions.append(active)
            let old = DesktopTurnSnapshot(
                sessionID: lease.sessionID, cwd: fixture.source.dir, turnID: "old",
                interruptedAt: Date(timeIntervalSince1970: 5), goal: nil,
                firstQueued: .init(id: "first", clientID: "mobile", preview: "queued"), supportsQueueStart: true
            )
            desktop.snapshots[lease.sessionID] = old
            desktop.snapshots[active.id] = .init(
                sessionID: active.id, cwd: active.dir, turnID: "active", interruptedAt: nil,
                goal: nil, firstQueued: nil, supportsQueueStart: true
            )
            let plan = try await store.prepareDesktopHandoff(for: lease)
            desktop.quitState = quitState
            desktop.statuses = ["not_running"]
            let result = try await store.confirmDesktopQuit(plan)
            XCTAssertTrue(result.desktopClosed, quitState)
            XCTAssertEqual(result.candidates.first { $0.id == lease.sessionID }?.snapshot, old)
            desktop.snapshots[active.id] = .init(
                sessionID: active.id, cwd: active.dir, turnID: "active",
                interruptedAt: Date(timeIntervalSince1970: 6), goal: nil, firstQueued: nil, supportsQueueStart: true
            )

            try await store.checkDesktopInterruptions(result)
            XCTAssertEqual(store.desktopRecovery?.selection.map(\.id), [active.id])
            try await store.checkDesktopInterruptions(result, manual: true)
            let batch = try XCTUnwrap(store.desktopRecovery)
            let sourceIndex = try XCTUnwrap(batch.rows.firstIndex { $0.id == lease.sessionID })
            XCTAssertFalse(batch.rows[sourceIndex].selected)
            XCTAssertFalse(batch.rows[sourceIndex].newlyInterrupted)
            XCTAssertEqual(batch.selection.map(\.id), [active.id])
            XCTAssertTrue(desktop.resumed.isEmpty)

            let changedSource = DesktopCandidate(session: fixture.source, snapshot: .init(
                sessionID: lease.sessionID, cwd: fixture.source.dir, turnID: "newer",
                interruptedAt: Date(timeIntervalSince1970: 7), goal: nil, firstQueued: nil, supportsQueueStart: true
            ))
            XCTAssertTrue(DesktopRecoveryBatch.match(
                before: result.candidates, after: [changedSource], source: lease, manual: true
            ).isEmpty)

            store.desktopRecovery?.selectAll(false)
            store.desktopRecovery?.rows[sourceIndex].selected = true
            store.desktopRecovery?.rows[sourceIndex].action = .startQueued
            await store.startSelectedDesktopTasks(batchID: batch.id)
            XCTAssertEqual(desktop.resumed, [lease.sessionID])
            XCTAssertEqual(desktop.actions, [.startQueued])
            XCTAssertEqual(desktop.handoff.filter { $0.action == "quit" }.count, 1)
        }
    }

    func testManualResumeOfOldInterruptedQueueRequiresExplicitSelectionAndExactAction() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        desktop.prepareState = "not_running"
        desktop.snapshots[lease.sessionID] = .init(
            sessionID: lease.sessionID, cwd: fixture.source.dir, turnID: "old", interruptedAt: Date(timeIntervalSince1970: 5),
            goal: nil, firstQueued: .init(id: "first", clientID: "mobile", preview: "queued"), supportsQueueStart: true
        )
        let plan = try await store.prepareDesktopHandoff(for: lease)
        XCTAssertFalse(plan.canQuit)
        try await store.checkDesktopInterruptions(plan, manual: true)
        let batch = try XCTUnwrap(store.desktopRecovery)
        XCTAssertEqual(batch.rows.count, 1)
        XCTAssertTrue(batch.selection.isEmpty)
        await store.startSelectedDesktopTasks(batchID: batch.id)
        XCTAssertTrue(desktop.resumed.isEmpty)
        store.desktopRecovery?.selectAll(true)
        store.desktopRecovery?.rows[0].action = .startQueued
        await store.startSelectedDesktopTasks(batchID: batch.id)
        XCTAssertEqual(desktop.actions, [.startQueued])
        XCTAssertEqual(desktop.resumed, [lease.sessionID])
        XCTAssertFalse(store.hasActiveWriterConflict(sessionID: lease.sessionID))
        let resumed = try XCTUnwrap(store.sessionsByID[lease.sessionID])
        XCTAssertEqual(resumed.activeTurnID, "new")
        XCTAssertEqual(store.controlState(for: resumed), .takenOver)
        XCTAssertTrue(store.canControlSession(resumed))
        let observer = makeFixture(source: resumed).store
        XCTAssertEqual(observer.controlState(for: resumed), .observing)
        XCTAssertFalse(observer.canControlSession(resumed))
        XCTAssertTrue(desktop.writes.isEmpty)
    }

    func testManualSteerExcludesSubmittedItemsAndPriorPermissionBoundaries() {
        var entry = QueuedTurnEntry(sessionID: "source", payload: .init(prompt: "hi"), clientMessageID: "one", intent: .standard)
        XCTAssertTrue([entry].permitsManualSteer(entry))
        entry.serverSubmissionID = "server"
        XCTAssertFalse([entry].permitsManualSteer(entry))
        entry.serverSubmissionID = nil
        entry.waitsForAcceptedTurnStart = true
        XCTAssertFalse([entry].permitsManualSteer(entry))
        entry.waitsForAcceptedTurnStart = nil
        entry.dispatchState = .needsConfirmation
        XCTAssertFalse([entry].permitsManualSteer(entry))
        entry.dispatchState = .waiting
        let boundary = QueuedTurnEntry(sessionID: "source", payload: .init(prompt: "boundary"),
                                       clientMessageID: "first", intent: .standard, requiresFreshTurn: true)
        XCTAssertFalse([boundary, entry].permitsManualSteer(entry))
        XCTAssertFalse([boundary, entry].permitsManualSteer(boundary))
    }

    func testDesktopHeldCodexSkipsWriterAttachOnOpenReenterAndForegroundRefresh() async throws {
        let project = makeProject(id: "proj-fast-open")
        var first = makeSession(
            id: "desktop-held-1",
            projectID: project.id,
            title: "Desktop 1",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        first.writerHeldElsewhere = true
        var second = makeSession(
            id: "desktop-held-2",
            projectID: project.id,
            title: "Desktop 2",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        second.writerHeldElsewhere = true

        let appStore = makeIsolatedAppStore()
        appStore.token = "fast-open-token"
        let queue = TestDesktopQueue()
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [first, second],
            messagesResult: []
        )
        client.desktopQueueClient = queue
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            }
        )
        store.projects = [project]
        store.sidebarProjects = [project]
        store.sessions = [first, second]
        store.selectedProjectID = project.id

        // 1) 首次打开已标注 writerHeldElsewhere 的会话：直接进桌面队列态，不发注定被拒的 thread/resume。
        let firstOpened = await store.selectSession(first)
        XCTAssertTrue(firstOpened)
        let firstLease = HostSessionLease(hostScope: appStore.activeHostScope, sessionID: first.id)
        XCTAssertEqual(store.selectedWriterConflictLease, firstLease)
        XCTAssertEqual(store.desktopQueueLease, firstLease)
        XCTAssertFalse(store.isRetryingSelectedWriterConflict)
        XCTAssertTrue(sockets.isEmpty, "已知电脑端占用时不应发起阻塞式 WebSocket/thread/resume")

        await store.prepareDesktopQueue(for: firstLease)
        XCTAssertEqual(queue.probeCount, 1)
        XCTAssertEqual(store.desktopQueues[firstLease]?.available, true)

        // 2) 返回列表再重进：沿用已可用队列输入框，零连接等待，不再触发「正在连接…」。
        store.returnToSessionList()
        let reopened = await store.selectSession(first)
        XCTAssertTrue(reopened)
        XCTAssertTrue(sockets.isEmpty)
        XCTAssertFalse(store.isRetryingSelectedWriterConflict)
        XCTAssertEqual(store.desktopQueueLease, firstLease)
        XCTAssertEqual(store.desktopQueues[firstLease]?.available, true)

        // 3) 前台/列表刷新：不重连 WebSocket，同时后台做一次只读 thread/read 对齐设置和释放监听。
        await store.prepareSelectedSessionAfterRefresh(
            first,
            autoAttach: true,
            selectionLease: store.currentSelectionLease()
        )
        XCTAssertTrue(sockets.isEmpty)
        XCTAssertFalse(store.isRetryingSelectedWriterConflict)
        try await waitUntil { queue.settingsReads.contains(first.id) }

        // 4) 同主机打开另一条锁定会话：复用已验证的宿主队列能力，首帧即带入纯文字草稿且无需重复探测。
        let secondDraftScope = ComposerDraftScopeKey.session(second.id)
        store.appendComposerDraftText("继续处理第二条", to: secondDraftScope)
        let secondOpened = await store.selectSession(second)
        XCTAssertTrue(secondOpened)
        let secondLease = HostSessionLease(hostScope: appStore.activeHostScope, sessionID: second.id)
        XCTAssertTrue(sockets.isEmpty)
        XCTAssertEqual(store.desktopQueueLease, secondLease)
        XCTAssertEqual(store.desktopQueues[secondLease]?.available, true)
        XCTAssertEqual(store.desktopQueues[secondLease]?.text, "继续处理第二条")
        XCTAssertTrue(store.composerDraft(for: secondDraftScope).isEmpty)
        await store.prepareDesktopQueue(for: secondLease)
        XCTAssertEqual(queue.probeCount, 1, "同主机已验证队列能力后不应对其他锁定会话重复探测")
    }

    func testReopenAfterListReportsDesktopReleaseRestoresNormalComposerAndDraft() async throws {
        let fixture = makeFixture(sourceStatus: "history")
        let store = fixture.store
        let lease = fixture.sourceLease
        let queue = TestDesktopQueue()
        fixture.client.desktopQueueClient = queue
        store.appStore.token = "fixture"
        store.setActiveWriterConflict(true, sessionID: lease.sessionID)
        await store.prepareDesktopQueue(for: lease)
        store.updateDesktopText("尚未发送", for: lease)
        store.returnToSessionList()

        // 离页后可能错过释放事件。列表没有占用字段时保留原判断，明确释放后重新连接核实。
        store.mergeSessionPage([fixture.source])
        let unknown = try XCTUnwrap(store.sessionsByID[lease.sessionID])
        XCTAssertTrue(store.shouldEnterDesktopHeldModeWithoutWriterAttach(unknown))
        var released = fixture.source
        released.writerHeldElsewhere = false
        store.mergeSessionPage([released])
        let opened = await store.selectSession(try XCTUnwrap(store.sessionsByID[lease.sessionID]))
        XCTAssertTrue(opened)
        let socket = try XCTUnwrap(store.webSocket as? MockWebSocketClient)
        XCTAssertFalse(store.canControlSession(store.selectedSession))
        XCTAssertEqual(store.desktopQueues[lease]?.text, "尚未发送")
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        XCTAssertNil(store.desktopQueueLease)
        XCTAssertTrue(store.canControlSession(store.selectedSession))
        XCTAssertEqual(store.composerDraft(for: .session(lease.sessionID)).text, "尚未发送")
        XCTAssertTrue(socket.sentTurns.isEmpty)
        XCTAssertTrue(queue.writes.isEmpty)
    }

    func testReopenAfterListReleaseSurvivesSparseRefreshAndBlocksQueueDuringReconnect() async throws {
        let fixture = makeFixture(sourceStatus: "history")
        let store = fixture.store
        let lease = fixture.sourceLease
        let queue = TestDesktopQueue()
        fixture.client.desktopQueueClient = queue
        store.appStore.token = "fixture"
        store.setActiveWriterConflict(true, sessionID: lease.sessionID)
        await store.prepareDesktopQueue(for: lease)
        store.updateDesktopText("重连中保留草稿", for: lease)
        store.returnToSessionList()

        var released = fixture.source
        released.writerHeldElsewhere = false
        store.mergeSessionPage([released])
        // 后续稀疏刷新不含 writerHeldElsewhere 时，不能把已确认释放的会话重新翻回占用态。
        store.mergeSessionPage([fixture.source])
        let afterSparse = try XCTUnwrap(store.sessionsByID[lease.sessionID])
        XCTAssertEqual(afterSparse.writerHeldElsewhere, false)
        XCTAssertFalse(store.shouldEnterDesktopHeldModeWithoutWriterAttach(afterSparse))

        let opened = await store.selectSession(afterSparse)
        XCTAssertTrue(opened)
        XCTAssertTrue(store.isRetryingSelectedWriterConflict)
        XCTAssertNil(store.desktopQueueLease)
        await store.sendDesktopText(for: lease)
        XCTAssertTrue(queue.writes.isEmpty)

        let socket = try XCTUnwrap(store.webSocket as? MockWebSocketClient)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        XCTAssertFalse(store.isRetryingSelectedWriterConflict)
        XCTAssertTrue(store.canControlSession(store.selectedSession))
        XCTAssertEqual(store.composerDraft(for: .session(lease.sessionID)).text, "重连中保留草稿")
    }

    func testDesktopInterruptionClearsOnNextTurnWithNormalizedPathAndIgnoresStaleTurn() async {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        let id = lease.sessionID
        store.desktopQueues[lease]?.latestTurnID = "turn-1"
        store.updateDesktopText("继续", for: lease)

        desktop.snapshots[id] = DesktopTurnSnapshot(
            sessionID: id, cwd: fixture.source.dir + "/", turnID: "turn-1", interruptedAt: Date(),
            goal: nil, firstQueued: .init(id: "head", clientID: "q", preview: "text"), supportsQueueStart: true
        )
        await store.refreshDesktopQueueInterruption(for: lease, userInitiated: true)
        XCTAssertEqual(store.desktopQueues[lease]?.interruptedTurnID, "turn-1")
        XCTAssertEqual(store.desktopQueues[lease]?.isChecking, false)
        XCTAssertEqual(store.desktopQueues[lease]?.canSend, false)

        // 电脑恢复并启动新回合时，即使本机 latestTurnID 尚未刷新，也应解除暂停态。
        desktop.snapshots[id] = DesktopTurnSnapshot(
            sessionID: id, cwd: fixture.source.dir + "/", turnID: "turn-2", interruptedAt: nil,
            goal: nil, firstQueued: nil, supportsQueueStart: true
        )
        await store.refreshDesktopQueueInterruption(for: lease, userInitiated: true)
        XCTAssertNil(store.desktopQueues[lease]?.interruptedTurnID)
        XCTAssertEqual(store.desktopQueues[lease]?.canSend, true)

        // 本机已推进到 turn-2 时，旧回合 turn-1 的中断快照不得重新锁住输入。
        store.desktopQueues[lease]?.latestTurnID = "turn-2"
        desktop.snapshots[id] = DesktopTurnSnapshot(
            sessionID: id, cwd: fixture.source.dir, turnID: "turn-1", interruptedAt: Date(),
            goal: nil, firstQueued: .init(id: "head", clientID: "q", preview: "text"), supportsQueueStart: true
        )
        await store.refreshDesktopQueueInterruption(for: lease)
        XCTAssertEqual(store.desktopQueues[lease]?.interruptedTurnID, nil)
    }

    func testSupersedingAutomaticInterruptionRefreshTransfersCheckingCleanup() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        let id = fixture.source.id
        var gates: [CheckedContinuation<Void, Never>] = []
        desktop.onSnapshot = { _ in
            await withCheckedContinuation { continuation in
                gates.append(continuation)
            }
        }
        desktop.snapshots[id] = DesktopTurnSnapshot(
            sessionID: id, cwd: fixture.source.dir, turnID: "turn-1", interruptedAt: Date(),
            goal: nil, firstQueued: .init(id: "head", clientID: "q", preview: "text"), supportsQueueStart: true
        )

        // 场景 1：先发手动检查早于后发自动检查返回，isChecking 保持到后发结束才归零。
        let manual = Task { await store.refreshDesktopQueueInterruption(for: lease, userInitiated: true) }
        for _ in 0..<20 where gates.count < 1 { await Task.yield() }
        XCTAssertEqual(gates.count, 1)
        XCTAssertEqual(store.desktopQueues[lease]?.isChecking, true)

        let auto = Task { await store.refreshDesktopQueueInterruption(for: lease, userInitiated: false) }
        for _ in 0..<20 where gates.count < 2 { await Task.yield() }
        XCTAssertEqual(gates.count, 2)
        XCTAssertEqual(store.desktopQueues[lease]?.isChecking, true)

        desktop.snapshots[id] = nil
        gates[0].resume()
        await manual.value
        XCTAssertEqual(store.desktopQueues[lease]?.isChecking, true)

        gates[1].resume()
        await auto.value
        XCTAssertEqual(store.desktopQueues[lease]?.isChecking, false)
        XCTAssertNil(store.desktopProgressCheckIDs[lease])
        XCTAssertNil(store.desktopQueues[lease]?.interruptedTurnID)

        // 场景 2：后发自动检查先返回，isChecking 立即归零，早发手动检查晚到不覆盖。
        gates.removeAll()
        desktop.snapshots[id] = DesktopTurnSnapshot(
            sessionID: id, cwd: fixture.source.dir, turnID: "turn-2", interruptedAt: Date(),
            goal: nil, firstQueued: .init(id: "head", clientID: "q", preview: "text"), supportsQueueStart: true
        )
        let manual2 = Task { await store.refreshDesktopQueueInterruption(for: lease, userInitiated: true) }
        for _ in 0..<20 where gates.count < 1 { await Task.yield() }
        XCTAssertEqual(gates.count, 1)
        XCTAssertEqual(store.desktopQueues[lease]?.isChecking, true)

        let auto2 = Task { await store.refreshDesktopQueueInterruption(for: lease, userInitiated: false) }
        for _ in 0..<20 where gates.count < 2 { await Task.yield() }
        XCTAssertEqual(gates.count, 2)

        gates[1].resume()
        await auto2.value
        XCTAssertEqual(store.desktopQueues[lease]?.isChecking, false)
        XCTAssertEqual(store.desktopQueues[lease]?.interruptedTurnID, "turn-2")

        desktop.snapshots[id] = nil
        gates[0].resume()
        await manual2.value
        XCTAssertEqual(store.desktopQueues[lease]?.isChecking, false)
        XCTAssertNil(store.desktopProgressCheckIDs[lease])
        XCTAssertEqual(store.desktopQueues[lease]?.interruptedTurnID, "turn-2")
    }

    func testInterruptionRefreshTrackingIsIsolatedPerLease() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease1 = fixture.sourceLease
        let second = makeSession(
            id: "desktop-second", projectID: fixture.source.projectID, title: "Second",
            status: "running", source: "codex", resumeID: "thread-2"
        )
        store.sessions.append(second)
        let lease2 = HostSessionLease(hostScope: lease1.hostScope, sessionID: second.id)
        store.activeWriterConflictLeases.insert(lease2)
        store.desktopQueues[lease2] = DesktopQueueState(available: true)

        var firstGate: CheckedContinuation<Void, Never>?
        desktop.onSnapshot = { sessionID in
            guard sessionID == fixture.source.id else { return }
            await withCheckedContinuation { continuation in
                firstGate = continuation
            }
        }

        let check1 = Task { await store.refreshDesktopQueueInterruption(for: lease1, userInitiated: true) }
        for _ in 0..<20 where firstGate == nil { await Task.yield() }
        XCTAssertNotNil(firstGate)
        XCTAssertEqual(store.desktopQueues[lease1]?.isChecking, true)

        store.selectedSessionID = second.id
        await store.refreshDesktopQueueInterruption(for: lease2, userInitiated: false)
        XCTAssertNil(store.desktopProgressCheckIDs[lease2])
        XCTAssertNotNil(store.desktopProgressCheckIDs[lease1])
        XCTAssertEqual(store.desktopQueues[lease1]?.isChecking, true)

        firstGate?.resume()
        await check1.value
        XCTAssertEqual(store.desktopQueues[lease1]?.isChecking, false)
        XCTAssertNil(store.desktopProgressCheckIDs[lease1])
    }

    func testDismissStalledDesktopTextClearsAllQueuedReceiptsInOneAction() async throws {
        let (fixture, desktop) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        desktop.response = .queued
        store.updateDesktopText("first", for: lease)
        await store.sendDesktopText(for: lease)
        store.updateDesktopText("second", for: lease)
        await store.sendDesktopText(for: lease)
        store.updateDesktopText("unsent", for: lease)
        let latestID = try XCTUnwrap(store.desktopQueues[lease]?.pendingID)
        store.desktopQueues[lease]?.earlierReceipts[0].deadline = .now.advanced(by: .seconds(-5))
        store.desktopQueues[lease]?.waitDeadline = .now.advanced(by: .seconds(-1))
        await store.waitForDesktopQueueDeadline(for: lease, id: latestID)
        XCTAssertEqual(store.desktopQueues[lease]?.queueWaitTimedOut, true)

        store.dismissStalledDesktopText(for: lease, id: latestID)
        XCTAssertNil(store.desktopQueues[lease]?.pendingID)
        XCTAssertEqual(store.desktopQueues[lease]?.receipts, [])
        XCTAssertEqual(store.desktopQueues[lease]?.queueWaitTimedOut, false)
        XCTAssertEqual(store.desktopQueues[lease]?.text, "unsent")
        XCTAssertEqual(desktop.writes, ["first", "second"])
    }

    func testCanOpenDesktopSideChatMatchesDirectoryBoundary() {
        let (fixture, _) = prepareDesktopFixture()
        let store = fixture.store
        let lease = fixture.sourceLease
        XCTAssertTrue(store.canOpenDesktopSideChat(for: lease))
        store.projects = [AgentProject(id: fixture.source.projectID, name: fixture.source.project, path: fixture.source.dir + "/other")]
        XCTAssertFalse(store.canOpenDesktopSideChat(for: lease))
    }

    func testUnsupportedDesktopQueueStillReprobesOnReenterWithoutPassiveConnectingOverlay() async throws {
        let project = makeProject(id: "proj-unsupported-reenter")
        let session = makeSession(
            id: "ssh-held-session",
            projectID: project.id,
            title: "SSH Desktop",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let appStore = makeIsolatedAppStore()
        appStore.token = "ssh-reenter-token"
        let client = MockSessionStoreClient(projects: [project], sessions: [session], messagesResult: [])
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            }
        )
        store.projects = [project]
        store.sidebarProjects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        let lease = HostSessionLease(hostScope: appStore.activeHostScope, sessionID: session.id)
        store.setActiveWriterConflict(true, sessionID: session.id)
        store.desktopQueues[lease] = DesktopQueueState(available: false, delivery: .unsupported)

        // SSH / 旧版 Codex 不支持桌面队列：重入时仍应发一次 thread/resume 核对是否已释放，
        // 但被动连接阶段不把 isRetryingSelectedWriterConflict 置真。
        let reopened = await store.selectSession(session)
        XCTAssertTrue(reopened)
        XCTAssertEqual(sockets.count, 1)
        XCTAssertEqual(store.webSocketStatus, .connecting)
        XCTAssertFalse(store.isRetryingSelectedWriterConflict)

        sockets[0].emitStatus(.failed("-32600 already has an active writer"))
        try await waitForWebSocketStatus(.failed("-32600 already has an active writer"), store: store)

        // 用户显式点重试时，才进入 retrying 状态。
        let retryTask = Task { await store.retrySelectedSessionWriterAccess() }
        try await waitUntil { sockets.count == 2 }
        XCTAssertTrue(store.isRetryingSelectedWriterConflict)
        sockets[1].emitStatus(.failed("-32600 already has an active writer"))
        await retryTask.value
        try await waitForWebSocketStatus(.failed("-32600 already has an active writer"), store: store)
        XCTAssertFalse(store.isRetryingSelectedWriterConflict)
    }

    private func waitUntil(
        _ condition: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Condition not met within timeout", file: file, line: line)
    }

    private func select(source: AgentSession, project: AgentProject, in store: SessionStore) {
        store.projects = [project]
        store.sidebarProjects = [project]
        store.sessions = [source]
        store.selectedProjectID = project.id
        store.selectedSessionID = source.id
        store.setActiveWriterConflict(true, sessionID: source.id)
    }

    private func makeFixture(
        sourceStatus: String,
        forkResult: Result<AgentSession, Error>? = nil
    ) -> DesktopQueueFixture {
        let project = makeProject(id: "proj-writer-fork")
        let source = makeSession(
            id: "source-thread",
            projectID: project.id,
            title: "Desktop source",
            status: sourceStatus,
            source: "codex",
            resumeID: "source-resume"
        )
        return makeFixture(source: source, forkResult: forkResult)
    }

    private func makeFixture(
        source: AgentSession,
        forkResult: Result<AgentSession, Error>? = nil,
        latest: ((String) async throws -> HistoryMessagesPage?)? = nil
    ) -> DesktopQueueFixture {
        let project = makeProject(id: source.projectID)
        let workspace = AgentWorkspace(project: project)
        let forked = makeSession(
            id: "forked-thread",
            projectID: project.id,
            title: "Forked",
            status: "history",
            source: "codex",
            resumeID: "forked-thread"
        )
        let sourceThreadID = source.resumeID ?? source.id
        let target = AgentWorkspace(
            id: "new-worktree", name: "new-worktree", path: "/tmp/new-worktree",
            rootProjectID: project.id, rootProjectName: project.name, rootProjectPath: project.path
        )
        let descriptor = WorktreeDescriptor(
            path: target.path, repositoryPath: project.path, base: "main", branch: "test",
            rootProjectID: project.id, rootProjectName: project.name, rootProjectPath: project.path
        )
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [source],
            sessionForkResults: [sourceThreadID: forkResult ?? .success(forked)],
            resolveResults: [project.path: .success(workspace)],
            worktreeCreateResults: [
                WorkspacePathIdentity.normalizedPath(project.path): .success(.init(workspace: target, worktree: descriptor))
            ],
            latestTurnHistoryHandler: latest
        )
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() }
        )
        store.projects = [project]
        store.sidebarProjects = [project]
        store.sessions = [source]
        store.selectedProjectID = project.id
        store.selectedSessionID = source.id

        return DesktopQueueFixture(
            store: store,
            client: client,
            source: source,
            forked: forked,
            workspace: workspace,
            sourceLease: HostSessionLease(
                hostScope: appStore.activeHostScope,
                sessionID: source.id
            )
        )
    }
}

@MainActor
private struct DesktopQueueFixture {
    let store: SessionStore
    let client: MockSessionStoreClient
    let source: AgentSession
    let forked: AgentSession
    let workspace: AgentWorkspace
    let sourceLease: HostSessionLease
}

private final class WorkspaceResolveGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<AgentWorkspace, Error>?
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []

    func response() async throws -> AgentWorkspace {
        try await withCheckedThrowingContinuation { continuation in
            let waiters = lock.withLock {
                self.continuation = continuation
                let waiters = requestWaiters
                requestWaiters.removeAll()
                return waiters
            }
            waiters.forEach { $0.resume() }
        }
    }

    func waitUntilRequested() async {
        await withCheckedContinuation { continuation in
            let shouldResume = lock.withLock {
                guard self.continuation == nil else { return true }
                requestWaiters.append(continuation)
                return false
            }
            if shouldResume {
                continuation.resume()
            }
        }
    }

    func resolve(_ workspace: AgentWorkspace) {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume(returning: workspace)
    }
}

private final class TestDesktopQueue: DesktopContinuationClient {
    var completed: TurnID? = "complete"
    var completedReads: [SessionID] = []
    var onReadBoundary: (@MainActor () -> Void)?
    var prepareState = "ready"
    var quitState = "exited"
    var statuses: [String] = []
    var onStatus: (@MainActor () -> Void)?
    var snapshots: [SessionID: DesktopTurnSnapshot] = [:]
    var onSnapshot: (@MainActor (SessionID) async -> Void)?
    var handoff: [DesktopHandoffRequest] = []
    var resumed: [SessionID] = []
    var actions: [DesktopResumeAction] = []
    var failures: [SessionID: DesktopContinuationError] = [:]
    var outcomes: [SessionID: DesktopResumeResult] = [:]

    var recent: [AgentSession] = []
    func desktopSessionsPage() async throws -> SessionsPage { SessionsPage(sessions: recent) }

    func latestCompletedTurn(sessionID: SessionID) async throws -> TurnID? {
        completedReads.append(sessionID)
        await onReadBoundary?()
        return completed
    }
    func desktopHandoff(_ request: DesktopHandoffRequest) async throws -> DesktopHandoffResponse {
        handoff.append(request)
        if request.action == "status" {
            await onStatus?()
            let state = statuses.isEmpty ? "waiting" : statuses.removeFirst()
            if state == "unsupported" { throw AgentAPIError.server(status: 400, message: "unsupported") }
            return .init(state: state, confirmationID: nil)
        }
        if request.confirmed && quitState == "lost" { throw URLError(.timedOut) }
        return .init(state: request.confirmed ? quitState : prepareState,
                     confirmationID: !request.confirmed && prepareState == "ready" ? "preview" : nil)
    }
    func desktopSnapshot(sessionID: SessionID, includeInterrupted: Bool) async throws -> DesktopTurnSnapshot? {
        if let onSnapshot { await onSnapshot(sessionID) }
        return await MainActor.run { snapshots[sessionID] }
    }
    func resumeDesktopTurn(
        _ snapshot: DesktopTurnSnapshot, action: DesktopResumeAction,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> DesktopResumeResult {
        guard await isCurrent() else { throw DesktopContinuationError.stale }
        resumed.append(snapshot.sessionID)
        actions.append(action)
        if let error = failures[snapshot.sessionID] { throw error }
        return outcomes[snapshot.sessionID] ?? .started("new")
    }

    var writes: [String] = []
    var probeCount = 0
    var settingsReads: [SessionID] = []
    var probeError: Error?
    var response = DesktopQueueDelivery.unconfirmed
    var checked = DesktopQueueDelivery.queued
    var alreadyReleased = false
    var step: IdleWriterStep = .desktop
    func idleWriterStep(
        sessionID: SessionID, hasPersistedHistory: Bool, mayRelease: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> IdleWriterStep {
        if alreadyReleased { return step }
        return await mayRelease() ? step : .busy
    }
    func desktopQueueSettings(sessionID: SessionID) async throws -> DesktopQueueSettings {
        settingsReads.append(sessionID)
        return DesktopQueueSettings(model: "GPT-6", access: .workspaceWrite)
    }
    func probeDesktopQueue(sessionID: SessionID) async throws {
        probeCount += 1
        if let probeError { throw probeError }
    }
    func enqueueDesktopText(sessionID: SessionID, text: String, id: ClientMessageID) async -> DesktopQueueDelivery {
        writes.append(text)
        return response
    }
    func desktopDelivery(sessionID: SessionID, id: ClientMessageID) async throws -> DesktopQueueDelivery { checked }
}
