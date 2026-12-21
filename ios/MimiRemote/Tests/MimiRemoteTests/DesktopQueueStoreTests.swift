import XCTest
@testable import MimiRemote

@MainActor
final class DesktopQueueStoreTests: XCTestCase {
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
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [source],
            sessionForkResults: [sourceThreadID: forkResult ?? .success(forked)],
            resolveResults: [project.path: .success(workspace)],
            latestTurnHistoryHandler: latest
        )
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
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

private final class TestDesktopQueue: DesktopQueueClient {
    var writes: [String] = []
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
        DesktopQueueSettings(model: "GPT-6", access: .workspaceWrite)
    }
    func probeDesktopQueue(sessionID: SessionID) async throws {
        if let probeError { throw probeError }
    }
    func enqueueDesktopText(sessionID: SessionID, text: String, id: ClientMessageID) async -> DesktopQueueDelivery {
        writes.append(text)
        return response
    }
    func desktopDelivery(sessionID: SessionID, id: ClientMessageID) async throws -> DesktopQueueDelivery { checked }
}
