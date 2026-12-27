import Foundation
import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class PushSourceRegistryTests: XCTestCase {
    func testCompletedReplyIsReadableBeforeHistoryWithoutSelectingOrGrantingControl() async throws {
        let flow = try Flow()
        defer { flow.close() }
        let (app, notification) = try await flow.resultSource()
        let client = flow.client("r")
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore())
        store.pushRegistrationStore = flow.store
        let inbox = LockScreenApprovalInbox()
        inbox.navigationOwnership = store.notificationNavigation
        XCTAssertTrue(inbox.receive(userInfo: notification, actionIdentifier: LockScreenApprovalCategory.detailsActionID))
        let delivery = try XCTUnwrap(inbox.pending)
        let proof = try await flow.store.verifiedRouteTicket(delivery.notification, id: "r", client: client)
        let device = delivery.notification.deviceID
        let regular = try await client.pushActionRoute(actionID: "notice", deviceID: device, ticket: proof)
        XCTAssertNil(regular.resultPreview, "普通对账没有请求正文")
        store.beginNotificationReading(delivery, destination: regular, authorizedAt: Date())
        XCTAssertNil(store.notificationNavigation.reading)
        let route = try await client.pushActionRoute(actionID: "notice", deviceID: device, ticket: proof, includeResult: true)
        store.beginNotificationReading(delivery, destination: route, authorizedAt: Date())
        let reading = try XCTUnwrap(store.notificationNavigation.reading)
        XCTAssertTrue(reading.isTarget)
        XCTAssertEqual(reading.reply?.text, "本轮结果已生成。")
        XCTAssertNil(store.selectedSessionID)
        XCTAssertNil(store.connectedSessionID)
        XCTAssertTrue(store.conversationStore.messages(for: route.threadID).isEmpty)
        XCTAssertFalse(store.notificationNavigation.hasCommitted(delivery.navigationIntent))
        store.finishNotificationReading(delivery.navigationIntent, outcome: .unavailable(message: "offline"))
        XCTAssertEqual(store.notificationNavigation.reading?.phase, .retry)
        let message = ConversationMessage(turnID: reading.turnID, itemID: "other", role: .assistant,
                                          content: "不是该条回复", sendStatus: .confirmed, turnLifecycle: .completed)
        XCTAssertFalse(reading.matchesHistory([message]))
        store.notificationNavigation.reading?.historyLoaded = true
        store.finishNotificationReading(delivery.navigationIntent, outcome: .opened)
        XCTAssertEqual(store.notificationNavigation.reading?.phase, .historyAvailable, "不能拿历史首屏里的另一条消息覆盖本轮回复")
        store.notificationNavigation.userNavigated()
        store.beginNotificationReading(delivery, destination: route, authorizedAt: Date())
        XCTAssertNil(store.notificationNavigation.reading, "失效点击不能重新显示正文")

        var wrongDevice = try XCTUnwrap(notification["mimi"] as? [String: Any])
        wrongDevice["device_id"] = "other"
        XCTAssertTrue(inbox.receive(userInfo: ["mimi": wrongDevice], actionIdentifier: LockScreenApprovalCategory.detailsActionID))
        store.beginNotificationReading(try XCTUnwrap(inbox.pending), destination: route, authorizedAt: Date())
        XCTAssertNil(store.notificationNavigation.reading, "同一来源的其他设备不能复用定位结果")
    }

    func testNotificationWaitsForVisibleReplyAndKeepsReadingPositionInsteadOfJumpingToNewerTurn() async throws {
        try await checkNotificationHandoff(runtime: "codex")
    }

    func testClaudeNotificationDoesNotReadNewerRepliesBehindPreview() async throws {
        try await checkNotificationHandoff(runtime: "claude")
    }

    func testClaudeHistoryRecheckCannotAcknowledgeAnUndisplayedReply() async throws {
        var session = makeSession(id: "thread", projectID: "demo", title: "会话", status: "history",
                                  source: "claude", runtimeProvider: "claude")
        let replies = ["earlier", "newer"].enumerated().map { index, turn in
            CodexHistoryMessage(id: turn, role: "assistant", content: turn, createdAt: Date(timeIntervalSince1970: Double(index)),
                                turnID: turn, itemID: "reply", sendStatus: .confirmed, turnLifecycle: .completed)
        }
        let client = MockSessionStoreClient(projects: [makeProject(id: "demo")], sessions: [session], messagesResult: replies)
        let messages = ConversationStore()
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: messages, logStore: LogStore(),
                                 clientFactory: { client })
        store.sessions = [session]
        let lease = try XCTUnwrap(store.commitSelection(projectID: session.projectID, sessionID: session.id, reason: .notification))
        store.deferredNotificationRead = (lease, nil)
        client.messagesPageHandler = { _ in HistoryMessagesPage(messages: [replies[0]]) }
        await store.loadHistory(for: session, quiet: true)
        let visible = try XCTUnwrap(messages.messages(for: session.id).last)
        let replyID = try XCTUnwrap(visible.stableID)
        func checkAfterListUpdate(at time: TimeInterval) async throws {
            session.updatedAt = Date(timeIntervalSince1970: time)
            store.sessions = [session]
            let completion = try XCTUnwrap(store.historyReadStateBySessionID[session.id]?.latestCompletion)
            let target = VisibleSessionResult(
                lease: lease, connectionID: nil, receipt: nil,
                local: .init(completion: completion, revision: messages.timelineSource(for: session.id).revision, replyID: replyID),
                turnID: "earlier", messageID: ConversationTimelineItem.message(visible).id
            )
            await store.acknowledgeVisibleResult(target) { true }
        }
        client.messagesPageHandler = { _ in HistoryMessagesPage(messages: []) }
        try await checkAfterListUpdate(at: 40)
        XCTAssertEqual(messages.messages(for: session.id).last?.turnID, "earlier")
        XCTAssertTrue(store.isHistorySessionUnread(session), "空页保留旧气泡，不能证明用户看到了更新后的结果")
        try await checkAfterListUpdate(at: 40)
        XCTAssertTrue(store.isHistorySessionUnread(session), "重新停留在旧行时仍不能用空页确认已读")
        XCTAssertEqual(client.requestedMessageSessionIDs.count, 2, "同一版本不能因空页反复补查")
        client.messagesPageHandler = nil
        try await checkAfterListUpdate(at: 50)
        XCTAssertEqual(messages.messages(for: session.id).last?.turnID, "newer")
        XCTAssertEqual(client.requestedMessageSessionIDs.count, 3)
        XCTAssertTrue(store.isHistorySessionUnread(session), "补查带回另一条回复，不能用旧行的停留时间确认已读")
    }

    private func checkNotificationHandoff(runtime: String) async throws {
        let flow = try Flow()
        defer { flow.close() }
        let (app, payload) = try await flow.resultSource(runtime: runtime)
        var session = makeSession(id: "thread-1", projectID: "demo", title: "会话", status: "history",
                                  source: runtime, runtimeProvider: runtime)
        if runtime == "codex" { session.codexStateConnection = UUID() }
        let text = (0..<90).map { "第 \($0) 段，继续阅读。" }.joined(separator: "\n\n")
        let history = ["older", "target", "newer"].enumerated().map { index, turn in
            CodexHistoryMessage(id: turn, role: "assistant", content: turn == "newer" ? "简短回复" : text,
                                createdAt: Date(timeIntervalSince1970: Double(index)), turnID: turn, itemID: "reply",
                                sendStatus: .confirmed, turnLifecycle: .completed)
        }
        let other = makeSession(id: "thread-2", projectID: session.projectID, title: "另一会话", status: "history",
                                source: runtime, runtimeProvider: runtime)
        let client = MockSessionStoreClient(projects: [makeProject(id: "demo")], sessions: [session],
                                            sessionResponses: [other.id: SessionResponse(session: other)], messagesResult: history)
        let messages = ConversationStore()
        let store = SessionStore(appStore: app, conversationStore: messages, logStore: LogStore(),
                                 sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: flow.defaults),
                                 clientFactory: { client }, webSocketFactory: { MockWebSocketClient() })
        defer { store.disconnectWebSocket() }
        store.sessions = [session]
        if runtime == "codex" {
            store.markHistorySessionUnread(session.id)
        } else {
            session.updatedAt = Date(timeIntervalSince1970: 20)
            store.sessions = [session]
        }
        XCTAssertTrue(store.isHistorySessionUnread(session))
        store.pushRegistrationStore = flow.store
        let delivery = try XCTUnwrap(LockScreenApprovalDelivery(userInfo: payload, actionIdentifier: LockScreenApprovalCategory.detailsActionID))
        func showReply(_ turn: String, text: String, scrolling: Bool) async {
            let intent = store.notificationNavigation.accept(delivery.navigationIntent)
            let route = PushActionRouteResponse(runtime: runtime, threadID: session.id, projectID: "demo", scopeID: "demo",
                                                cwd: session.dir, kind: "message", threadAuthorized: true,
                                                resultPreview: .init(turnID: turn, itemID: "reply", text: text))
            store.beginNotificationReading(delivery, destination: route, authorizedAt: Date())
            store.notificationNavigation.reading?.isScrolling = scrolling
            let target = SessionNotificationRoute.current(profileID: app.notificationRoutingProfileID, projectID: session.projectID,
                                                          sessionID: session.id, runtimeProvider: runtime)
            let outcome = await store.openSessionFromNotification(target, navigationIntent: intent)
            XCTAssertEqual(outcome, .opened)
            store.finishNotificationReading(intent, outcome: outcome)
        }
        func rowID(_ turn: String) throws -> String {
            let message = try XCTUnwrap(messages.messages(for: session.id).first { $0.turnID == turn })
            return ConversationTimelineItem.message(message).id
        }
        await showReply("outside", text: "首屏之外的旧回复", scrolling: false)
        XCTAssertEqual(store.notificationNavigation.reading?.phase, .historyAvailable)
        XCTAssertTrue(store.isHistorySessionUnread(session), "停在旧通知时，选中会话不能清掉新回复的未读")
        session.updatedAt = Date(timeIntervalSince1970: 30)
        store.sessions = [session]
        XCTAssertTrue(store.isHistorySessionUnread(session), "预览挡住时间线期间的列表刷新也不能代读")

        let reminder = SessionNotificationRoute.current(profileID: app.notificationRoutingProfileID, projectID: other.projectID,
                                                        sessionID: other.id, runtimeProvider: runtime)
        let opened = await store.openSessionFromNotification(reminder)
        XCTAssertEqual(opened, .opened)
        XCTAssertEqual(store.selectedSessionID, other.id)
        XCTAssertTrue(store.isHistorySessionUnread(session), "另一条无预览的通知补入索引时，不能代读上一会话")

        await showReply("target", text: text, scrolling: true)
        XCTAssertEqual(store.notificationNavigation.reading?.phase, .positioning)

        let root = ConversationView()
            .environment(\.scenePhase, .active)
            .environmentObject(store).environmentObject(messages).environmentObject(ThemeStore(defaults: flow.defaults))
        let host = UIHostingController(rootView: root.disabled(true))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 744, height: 1133)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKey()
        }
        let list = try await waitForConversationTimelineAtBottom(in: host.view, timeout: 8)
        let layout = try XCTUnwrap((list as? UICollectionView)?.collectionViewLayout as? ConversationTimelineCollectionLayout)
        func readingOffset(_ row: String) async throws -> CGFloat {
            for _ in 0..<100 where store.notificationNavigation.reading != nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(store.notificationNavigation.reading)
            let frame = try XCTUnwrap(layout.frame(forItemID: row))
            return list.contentOffset.y + list.adjustedContentInset.top - frame.minY
        }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNotNil(store.notificationNavigation.reading, "惯性滚动结束前不能撤掉正文")
        XCTAssertTrue(store.isHistorySessionUnread(session), "预览旧回复时，被遮住的最新一轮不能标为已读")
        store.notificationNavigation.reading?.scrollOffset = 420
        store.notificationNavigation.reading?.isScrolling = false
        let longOffset = try await readingOffset(rowID("target"))
        XCTAssertEqual(longOffset, 420, accuracy: 2)
        host.rootView = root.disabled(false)
        store.synchronizeHistoryReadStates()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(store.isHistorySessionUnread(session), "接替预览后停在旧回复处，仍未读到末尾")

        let requests = client.requestedMessageSessionIDs.count
        if runtime == "claude" {
            // 列表晚于首屏返回，只有时间戳推进，本轮正文没有变。
            session.updatedAt = Date(timeIntervalSince1970: 40)
            store.sessions = [session]
        }
        list.delegate?.scrollViewWillBeginDragging?(list)
        await Task.yield()
        let bottom = list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom
        list.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        list.delegate?.scrollViewDidScroll?(list)
        list.delegate?.scrollViewDidEndDragging?(list, willDecelerate: false)
        for _ in 0..<100 where store.isHistorySessionUnread(session) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(store.isHistorySessionUnread(session), "在原页面滚到最新一轮也应确认已读")
        XCTAssertEqual(client.requestedMessageSessionIDs.count - requests, runtime == "claude" ? 1 : 0)
        store.markHistorySessionUnread(session.id)
        host.rootView = root.disabled(true)
        await showReply("newer", text: "简短回复", scrolling: false)
        XCTAssertEqual(store.notificationNavigation.reading?.phase, .positioning)
        let shortOffset = try await readingOffset(rowID("newer"))
        XCTAssertEqual(shortOffset, 0, accuracy: 2, "补齐前面的历史不能把短回复从页首推到页尾")
        host.rootView = root.disabled(false)
        for _ in 0..<100 where store.isHistorySessionUnread(session) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(store.isHistorySessionUnread(session), "最新一轮真正可见后应恢复已读确认")
        store.markHistorySessionUnread(session.id)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(store.isHistorySessionUnread(session), "当前页面不能撤销用户手动标记的未读")
        messages.append(ConversationMessage(turnID: "next", itemID: "reply", role: .assistant, content: "下一条消息",
                                            sendStatus: .confirmed, turnLifecycle: .completed), sessionID: session.id)
        let next = try rowID("next")
        for _ in 0..<100 where layout.frame(forItemID: next) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let end = try XCTUnwrap(layout.frame(forItemID: next)).maxY
        XCTAssertEqual(list.contentSize.height - end, ConversationMetrics.timelineTailSentinelHeight, accuracy: 1)
    }

    func testLocalResultNeedsFreshAuthorizationAndNeverLabelsAnotherTurnAsCurrent() async throws {
        let flow = try Flow()
        defer { flow.close() }
        let (app, notification) = try await flow.resultSource()
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore())
        store.pushRegistrationStore = flow.store
        let session = makeSession(id: "thread-1", projectID: "demo", title: "会话", status: "history",
                                  source: "codex", runtimeProvider: "codex")
        store.sessions = [session]
        let key = try XCTUnwrap(flow.store.resultKey(scope: app.activeHostScope, runtime: "codex", threadID: session.id, cwd: session.dir))
        for (kind, lifecycle) in [(MessageKind.commentary, ConversationTurnLifecycle.completed), (.message, .failed), (.message, .inProgress)] {
            store.conversationStore.append(ConversationMessage(
                turnID: "private", itemID: "i", role: .assistant, kind: kind, content: "非最终回复",
                sendStatus: .confirmed, turnLifecycle: lifecycle
            ), sessionID: session.id)
        }
        store.saveNotificationReply(sessionID: session.id)
        let excluded = await flow.store.resultCache.read(key)
        XCTAssertNil(excluded)
        store.conversationStore.append(ConversationMessage(
            turnID: "older", itemID: "answer", role: .assistant, content: "已有回复", sendStatus: .confirmed, turnLifecycle: .completed
        ), sessionID: session.id)
        store.saveNotificationReply(sessionID: session.id, completedTurn: "older")
        flow.restart()
        store.pushRegistrationStore = flow.store
        let delivery = try XCTUnwrap(LockScreenApprovalDelivery(userInfo: notification, actionIdentifier: LockScreenApprovalCategory.detailsActionID))
        let intent = store.notificationNavigation.accept(delivery.navigationIntent)
        for authorized in [false, true] {
            let response = PushActionRouteResponse(
                runtime: "codex", threadID: session.id, projectID: "demo", scopeID: "demo", cwd: session.dir,
                kind: "message", threadAuthorized: authorized,
                resultPreview: .init(turnID: "newer", itemID: nil, text: nil)
            )
            store.beginNotificationReading(delivery, destination: response, authorizedAt: Date())
            if !authorized { XCTAssertNil(store.notificationNavigation.reading) }
        }
        for _ in 0..<100 where store.notificationNavigation.reading?.reply == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let reading = try XCTUnwrap(store.notificationNavigation.reading)
        XCTAssertEqual(reading.reply?.text, "已有回复")
        XCTAssertFalse(reading.isTarget)
        XCTAssertFalse(reading.matchesHistory(store.conversationStore.messages(for: session.id)))
        store.notificationNavigation.reading?.historyLoaded = true
        store.finishNotificationReading(intent, outcome: .opened)
        XCTAssertNil(store.notificationNavigation.reading)
        let miss = PushActionRouteResponse(
            runtime: "codex", threadID: session.id, projectID: "demo", scopeID: "demo", cwd: "/other",
            kind: "message", threadAuthorized: true, resultPreview: .init(turnID: "newer", itemID: nil, text: nil)
        )
        store.beginNotificationReading(delivery, destination: miss, authorizedAt: Date())
        for _ in 0..<100 where store.notificationNavigation.reading != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(store.notificationNavigation.reading, "未命中时应让出会话页，不能盖住已有历史")
        flow.store.setNotificationsEnabled(false)
        let removed = await flow.store.resultCache.read(key)
        XCTAssertNil(removed)
    }

    func testResultCacheProtectionScopeExpiryAndProfileRemoval() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let cache = NotificationResultCache(directory: directory)
        defer { cache.clear() }
        func key(_ profile: String = "mac", _ installation: String = "install", _ runtime: String = "codex",
                 _ thread: String = "thread", _ cwd: String = "/project") throws -> NotificationResultCache.Key {
            try XCTUnwrap(.init(scope: HostScope(profileID: profile, installationID: installation, generation: 0),
                                runtime: runtime, threadID: thread, cwd: cwd))
        }
        let reply = NotificationResultPreview(turnID: "one", itemID: "i", text: "answer")
        let target = try key()
        cache.save(reply, for: target)
        for other in try [key("b"), key("mac", "new"), key("mac", "install", "claude"),
                          key("mac", "install", "codex", "other"), key("mac", "install", "codex", "thread", "/other")] {
            let miss = await cache.read(other)
            XCTAssertNil(miss)
        }
        let url = directory.appending(path: target.filename)
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
#if !targetEnvironment(simulator)
        // Simulator 的文件系统不提供 iOS 数据保护等级，必须在设备上核对。
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .complete)
#endif
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86401)], ofItemAtPath: url.path)
        let expired = await cache.read(target)
        XCTAssertNil(expired)
        cache.save(reply, for: target)
        cache.save(reply, for: try key("b"))
        cache.remove(profileID: "mac")
        let removed = await cache.read(target)
        let kept = await cache.read(try key("b"))
        XCTAssertNil(removed)
        XCTAssertEqual(kept, reply)
    }

    func testTwoSourcesSurviveRestartRenewIndependentlyAndForgetOnlyOne() async throws {
        let flow = try Flow()
        defer { flow.close() }
        await flow.sync("a")
        await flow.sync("b")
        XCTAssertEqual(flow.store.notificationProfileIDs, ["a", "b"])
        XCTAssertEqual(SourceTransport.issues, 2)
        let first = try flow.record("a")
        let second = try flow.record("b")
        XCTAssertNotEqual(first.current?.ticket, second.current?.ticket)
        flow.restart()
        XCTAssertEqual(flow.store.notificationProfileIDs, ["a", "b"])
        await flow.sync("a")
        XCTAssertEqual(SourceTransport.issues, 2)
        SourceTransport.pause("a")
        await flow.sync("a")
        XCTAssertEqual(SourceTransport.issues, 3)
        XCTAssertEqual(try flow.record("a").version, 2)
        XCTAssertEqual(try flow.record("b").version, second.version)
        await flow.store.forgetSource("a", client: flow.client("a"))
        XCTAssertNil(try flow.read("a"))
        XCTAssertEqual(flow.store.notificationProfileIDs, ["b"])
        XCTAssertTrue(SourceTransport.contains("b"))
        XCTAssertFalse(SourceTransport.contains("a"))
        XCTAssertEqual(SourceTransport.revoked, 2)
    }

    func testLostResponseRestoresCandidateWithoutSecondIssueOrSecondPut() async throws {
        let flow = try Flow()
        defer { flow.close() }
        SourceTransport.loseResponse()
        await flow.sync("a")
        XCTAssertNotNil(try flow.record("a").candidate)
        flow.restart()
        await flow.sync("a")
        XCTAssertNil(try flow.record("a").candidate)
        XCTAssertEqual(try flow.record("a").version, 1)
        XCTAssertEqual(SourceTransport.puts, 1)
        XCTAssertEqual(SourceTransport.issues, 1)
        XCTAssertEqual(SourceTransport.revoked, 0)
        XCTAssertEqual(flow.store.notificationProfileIDs, ["a"])
    }

    func testLostResponseThenRetirementRequiresFreshTicket() async throws {
        let flow = try Flow()
        defer { flow.close() }
        SourceTransport.loseResponse()
        await flow.sync("a")
        SourceTransport.retire("a")
        await flow.sync("a")
        XCTAssertEqual(SourceTransport.issues, 2)
        XCTAssertEqual(SourceTransport.revoked, 1)
        XCTAssertEqual(flow.store.notificationProfileIDs, ["a"])
    }

    func testWrongHostAndLockedKeychainDoNotReplaceAnExistingRegistration() async throws {
        let flow = try Flow()
        defer { flow.close() }
        await flow.sync("a")
        let before = try flow.record("a")
        await flow.store.synchronize(client: flow.client("b"), profileID: "a", expectedTag: "a")
        XCTAssertEqual(flow.store.sourceWarnings["a"], "ui.push_source_changed")
        flow.keychain.forcedCopyStatus = errSecInteractionNotAllowed
        await flow.sync("a")
        flow.keychain.forcedCopyStatus = nil
        XCTAssertTrue(before.current?.ticket == (try flow.record("a")).current?.ticket)
        XCTAssertEqual(SourceTransport.issues, 1)
        XCTAssertEqual(SourceTransport.puts, 1)
    }

    func testCloseWhileRegisteringIsRetriedAcrossRestart() async throws {
        let flow = try Flow()
        defer { flow.close() }
        await flow.sync("a")
        await flow.sync("b")
        flow.store.setNotificationsEnabled(false)
        flow.restart()
        XCTAssertTrue(flow.store.hasPendingDisable)
        XCTAssertTrue(flow.store.notificationProfileIDs.isEmpty)
        await flow.store.forgetSource("a", client: nil)
        await flow.store.forgetSource("b", client: flow.client("b"))
        XCTAssertEqual(SourceTransport.revoked, 2)
        XCTAssertFalse(flow.store.hasPendingDisable)
    }

    func testMaintenanceSkipsHealthySourceUntilTokenChangeOrExpiry() async throws {
        let flow = try Flow()
        defer { flow.close() }
        await flow.sync("a")
        let registry = try flow.registry()
        let fingerprint = try flow.record("a").current?.fingerprint
        XCTAssertFalse(registry.due("a", tokenFingerprint: fingerprint))
        XCTAssertTrue(registry.due("a", tokenFingerprint: "changed"))
        XCTAssertTrue(registry.due("a", tokenFingerprint: fingerprint, now: Date().addingTimeInterval(3700)))
        XCTAssertTrue(registry.due("b", tokenFingerprint: fingerprint))
    }

    func testLiveActivityBindingSurvivesLegacyToV2Migration() async throws {
        let flow = try Flow()
        defer { flow.close() }
        let hostTag = NotificationSessionTag.hostTag(installationID: "install-a")
        let providerURL = try XCTUnwrap(LockScreenApprovalStore.normalizedProviderURL(PushProviderClient.defaultBaseURL))
        let legacyTicket = "legacy-ticket-1"
        try PushTicketStore(keychain: flow.keychain).save(legacyTicket)
        flow.defaults.set(true, forKey: "lockScreenApproval.enabled")
        flow.defaults.set("a", forKey: "lockScreenApproval.registeredProfileID")
        flow.defaults.set(providerURL, forKey: "lockScreenApproval.registeredProviderURL")
        flow.defaults.set(Date().addingTimeInterval(30 * 86_400), forKey: "lockScreenApproval.ticketExpiresAt")
        LiveActivityPreferences.setToggle(true, in: flow.defaults)
        flow.restart()
        SourceTransport.seedLegacy("a", deviceID: flow.store.deviceID, ticket: legacyTicket)

        let liveTickets = LiveActivityTicketStore(keychain: TestKeychainOperations())
        liveTickets.save(LiveActivityTicketRecord(
            profileID: "a",
            providerURL: providerURL,
            hostTag: hostTag,
            start: .init(ticket: "la-start-legacy", expiresAt: Date().addingTimeInterval(30 * 86_400), tokenFingerprint: "fp-start"),
            updates: ["act-1": .init(ticket: "la-update-legacy", expiresAt: Date().addingTimeInterval(3_600), tokenFingerprint: "fp-update")]
        ))
        let coordinator = flow.makeLiveActivityCoordinator(tickets: liveTickets, profiles: ["a"])
        XCTAssertEqual(coordinator.availability, .ready)
        XCTAssertEqual(flow.store.registeredProfileID, "a")

        await flow.sync("a")
        XCTAssertNil(flow.store.registeredProfileID, "迁入 v2 后应清掉旧绑定键")
        XCTAssertNil(flow.store.registeredProviderURL)
        XCTAssertTrue(flow.store.isEnabled)
        XCTAssertEqual(flow.store.notificationProfileIDs, ["a"])

        coordinator.synchronize(client: flow.client("a"), profileID: "a")
        await coordinator.waitForPendingOperations()
        XCTAssertEqual(coordinator.availability, .ready, "迁入 v2 后同步不应降级为 requiresNotifications")
        XCTAssertEqual(liveTickets.load()?.start?.ticket, "la-start-legacy")
        XCTAssertEqual(liveTickets.load()?.updates["act-1"]?.ticket, "la-update-legacy")
        XCTAssertNil(liveTickets.loadBacklog())

        // 重启后仅靠 PushSourceRegistry 仍能解析 v2 绑定并保持实时活动就绪。
        flow.restart()
        let restartedCoordinator = flow.makeLiveActivityCoordinator(tickets: liveTickets, profiles: ["a"])
        restartedCoordinator.synchronize(client: flow.client("a"), profileID: "a")
        await restartedCoordinator.waitForPendingOperations()
        XCTAssertEqual(restartedCoordinator.availability, .ready)
        XCTAssertEqual(liveTickets.load()?.start?.ticket, "la-start-legacy")

        // 忘记该来源后才应清理活动并撤销票据。
        await flow.store.forgetSource("a", client: flow.client("a"))
        restartedCoordinator.notificationBindingDidChange()
        await restartedCoordinator.waitForPendingOperations()
        XCTAssertEqual(restartedCoordinator.availability, .requiresNotifications)
        XCTAssertNil(liveTickets.load())
        XCTAssertNil(liveTickets.loadBacklog())
    }

    func testLiveActivityRegistersAndUnregistersWithFreshV2SourceDeviceID() async throws {
        let flow = try Flow()
        defer { flow.close() }
        let hostTagA = NotificationSessionTag.hostTag(installationID: "install-a")
        LiveActivityPreferences.setToggle(true, in: flow.defaults)

        await flow.sync("a")
        XCTAssertNil(flow.store.registeredProfileID)
        XCTAssertNil(flow.store.registeredProviderURL)
        let v2DeviceID = try flow.record("a").deviceID
        XCTAssertNotEqual(v2DeviceID, flow.store.deviceID, "新建 v2 来源应使用独立 deviceID")

        let liveTickets = LiveActivityTicketStore(keychain: TestKeychainOperations())
        let coordinator = flow.makeLiveActivityCoordinator(tickets: liveTickets, profiles: ["a", "b"])
        coordinator.synchronize(client: flow.client("a"), profileID: "a")
        coordinator.didReceiveStartToken("deadbeef")
        coordinator.didReceiveUpdateToken("ab12", activityID: "act-v2", hostTag: hostTagA)
        await coordinator.waitForPendingOperations()

        XCTAssertEqual(coordinator.availability, .ready)
        XCTAssertEqual(liveTickets.load()?.profileID, "a")
        XCTAssertEqual(liveTickets.load()?.deviceID, v2DeviceID)
        XCTAssertNotNil(liveTickets.load()?.start)
        XCTAssertNotNil(liveTickets.load()?.updates["act-v2"])
        XCTAssertEqual(SourceTransport.liveActivityRegistrations.map(\.deviceID), [v2DeviceID, v2DeviceID])

        // 新增第二台 v2 电脑并对其同步，不应拆掉第一台电脑已登记的实时活动。
        await flow.sync("b")
        coordinator.synchronize(client: flow.client("b"), profileID: "b")
        await coordinator.waitForPendingOperations()
        XCTAssertEqual(coordinator.availability, .ready)
        XCTAssertEqual(liveTickets.load()?.profileID, "a")
        XCTAssertEqual(liveTickets.load()?.deviceID, v2DeviceID)

        // 关闭实时活动时按该 v2 来源的独立 deviceID 向主机注销。
        coordinator.setToggle(false)
        await coordinator.waitForPendingOperations()
        XCTAssertEqual(coordinator.availability, .off)
        XCTAssertNil(liveTickets.load())
        XCTAssertNil(liveTickets.loadBacklog())
        XCTAssertEqual(SourceTransport.liveActivityUnregistrations, [v2DeviceID])
    }

    func testLiveActivityRepairsBoundSourceWhenSynchronizingAnotherActiveProfile() async throws {
        let flow = try Flow()
        defer { flow.close() }
        let hostTagA = NotificationSessionTag.hostTag(installationID: "install-a")
        LiveActivityPreferences.setToggle(true, in: flow.defaults)

        await flow.sync("a")
        await flow.sync("b")
        let deviceA = try flow.record("a").deviceID

        let liveTickets = LiveActivityTicketStore(keychain: TestKeychainOperations())
        let coordinator = flow.makeLiveActivityCoordinator(tickets: liveTickets, profiles: ["a", "b"])
        coordinator.synchronize(client: flow.client("a"), profileID: "a")
        coordinator.didReceiveStartToken("deadbeef")
        coordinator.didReceiveUpdateToken("ab12", activityID: "act-a", hostTag: hostTagA)
        await coordinator.waitForPendingOperations()
        let initialStart = try XCTUnwrap(liveTickets.load()?.start?.ticket)
        let initialUpdate = try XCTUnwrap(liveTickets.load()?.updates["act-a"]?.ticket)
        XCTAssertEqual(SourceTransport.liveActivityRegistrations.count, 2)

        // 模拟用户在电脑 B 上工作时，电脑 A 的 v2 通知续签清空了 A 侧的实时活动票据。
        SourceTransport.clearLiveActivityOnWrite = true
        SourceTransport.pause("a")
        await flow.sync("a")
        await coordinator.waitForPendingOperations()
        let autoRepairedStart = try XCTUnwrap(liveTickets.load()?.start?.ticket)
        let autoRepairedUpdate = try XCTUnwrap(liveTickets.load()?.updates["act-a"]?.ticket)
        XCTAssertNotEqual(autoRepairedStart, initialStart, "v2 登记写入清空活动票据后应自动向原绑定电脑 A 补登记 start")
        XCTAssertNotEqual(autoRepairedUpdate, initialUpdate, "v2 登记写入清空活动票据后应自动向原绑定电脑 A 补登记 update")

        // 即使没有触发通知续签，A 侧活动票据独立丢失后，在电脑 B 上同步也应修复 A。
        SourceTransport.clearLiveActivityTickets("a")
        coordinator.synchronize(client: flow.client("b"), profileID: "b")
        await coordinator.waitForPendingOperations()

        XCTAssertEqual(coordinator.availability, .ready)
        XCTAssertEqual(liveTickets.load()?.profileID, "a")
        XCTAssertEqual(liveTickets.load()?.deviceID, deviceA)
        XCTAssertNotEqual(liveTickets.load()?.start?.ticket, autoRepairedStart, "应向原绑定电脑 A 强制补登记 start 票据")
        XCTAssertNotEqual(liveTickets.load()?.updates["act-a"]?.ticket, autoRepairedUpdate, "应向原绑定电脑 A 强制补登记 update 票据")
        let repaired = Array(SourceTransport.liveActivityRegistrations.dropFirst(2))
        XCTAssertEqual(repaired.map(\.sourceID), ["a", "a", "a", "a"])
        XCTAssertEqual(repaired.map(\.deviceID), [deviceA, deviceA, deviceA, deviceA])
        XCTAssertEqual(repaired.filter { $0.kind == "start" }.count, 2)
        XCTAssertEqual(repaired.filter { $0.kind == "update" }.count, 2)
    }

    @MainActor
    private final class Flow {
        let suite = UUID().uuidString
        let defaults: UserDefaults
        let keychain = TestKeychainOperations()
        let cache = NotificationResultCache(directory: URL.temporaryDirectory.appending(path: UUID().uuidString))
        let session: URLSession
        var store: LockScreenApprovalStore!

        init() throws {
            SourceTransport.reset()
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [SourceTransport.self]
            session = URLSession(configuration: config)
            restart()
        }

        func restart() {
            let transport = session
            store = LockScreenApprovalStore(
                defaults: defaults, ticketStore: PushTicketStore(keychain: keychain),
                identityStore: PushInstallationIdentityStore(keychain: keychain), resultCache: cache, clearNotificationTitleCache: {},
                providerClientFactory: { PushProviderClient(baseURL: $0, session: transport) },
                requestAuthorization: { true }
            )
            store.handleDeviceToken(Data([0x77]))
        }

        func registry() throws -> PushSourceRegistry {
            let identity = try XCTUnwrap(PushInstallationIdentityStore(keychain: keychain).load())
            return PushSourceRegistry(defaults: defaults, tickets: .init(keychain: keychain),
                                      identity: identity, provider: { PushProviderClient(baseURL: $0) })
        }

        func read(_ id: String) throws -> PushSourceRegistry.Registration? { try registry().read(id) }
        func record(_ id: String) throws -> PushSourceRegistry.Registration { try XCTUnwrap(read(id)) }

        func client(_ id: String) -> AgentAPIClient {
            AgentAPIClient(endpoint: "https://\(id).example", token: "fixture", session: session)
        }

        func sync(_ id: String) async {
            await store.synchronize(client: client(id), profileID: id, expectedTag: id)
        }

        func resultSource(runtime: String = "codex") async throws -> (AppStore, [AnyHashable: Any]) {
            let profile = ConnectionProfile(id: "r", displayName: "Mac", endpoint: "https://r.example",
                                            lastSuccessfulAt: nil, installationID: "install-r")
            defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
            defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
            let tokens = TokenStore(keychain: keychain)
            try tokens.save("fixture", profileID: profile.id)
            let app = AppStore(defaults: defaults, tokenStore: tokens, prefersLocalConnection: false, agentAPISession: session)
            let tag = NotificationSessionTag.profileTag(installationID: "install-r")
            await store.synchronize(client: client(profile.id), profileID: profile.id, expectedTag: tag)
            let payload: [String: Any] = [
                "version": 1, "event": "turn.completed", "action_id": "notice", "runtime": runtime,
                "profile_id": tag, "device_id": try record(profile.id).deviceID, "host_tag": "A1C3",
                "session_tag": NotificationSessionTag.messageTag(threadID: "thread-1"),
                "expires_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(300))
            ]
            return (app, ["mimi": payload])
        }

        func makeLiveActivityCoordinator(
            tickets: LiveActivityTicketStore,
            profiles: Set<String>
        ) -> LiveActivityCoordinator {
            let transport = session
            let coordinator = LiveActivityCoordinator(
                defaults: defaults,
                ticketStore: tickets,
                environment: .sandbox,
                providerClientFactory: { PushProviderClient(baseURL: $0, session: transport) },
                system: LiveActivitySystemHooks(
                    activitiesEnabled: { true },
                    isActivityAlive: { _ in true },
                    beginBackgroundExecution: { _ in {} }
                )
            )
            coordinator.makeClient = { [weak self] id in
                guard let self else { throw URLError(.cancelled) }
                return self.client(id)
            }
            coordinator.profileExists = { profiles.contains($0) }
            coordinator.installationIDForProfile = { "install-\($0)" }
            coordinator.attach(lockScreenStore: store)
            return coordinator
        }

        func close() {
            cache.clear()
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: suite)
            SourceTransport.reset()
        }
    }
}

/// 全部流量由 URLProtocol 在本进程响应，包括签发和撤销。
private final class SourceTransport: URLProtocol {
    struct LiveActivityCall {
        let sourceID: String
        let deviceID: String
        let kind: String
    }
    private struct Entry {
        let proof: String
        var response: [String: Any]
    }
    private static let lock = NSLock()
    private static var entries = [String: Entry]()
    private static var lost = false
    private static var issued = 0
    private static var deletions = 0
    private static var writes = 0
    private static var laRegistrations: [LiveActivityCall] = []
    private static var laUnregistrations: [String] = []
    private static var clearsLAOnWrite = false
    static var issues: Int { lock.withLock { issued } }
    static var revoked: Int { lock.withLock { deletions } }
    static var puts: Int { lock.withLock { writes } }
    static var liveActivityRegistrations: [LiveActivityCall] { lock.withLock { laRegistrations } }
    static var liveActivityUnregistrations: [String] { lock.withLock { laUnregistrations } }
    static var clearLiveActivityOnWrite: Bool {
        get { lock.withLock { clearsLAOnWrite } }
        set { lock.withLock { clearsLAOnWrite = newValue } }
    }
    static func contains(_ id: String) -> Bool { lock.withLock { entries[id] != nil } }
    static func loseResponse() { lock.withLock { lost = true } }
    static func retire(_ id: String) { lock.withLock { entries[id] = nil } }
    static func seedLegacy(_ id: String, deviceID: String, ticket: String) {
        lock.withLock {
            entries[id] = Entry(proof: ticket, response: [
                "device_id": deviceID,
                "status": "active",
                "registration_version": 0,
                "terminal_only": true,
                "supports_deepseek_messages": true,
                "live_activity_start": true,
                "live_activity_update": true,
            ])
        }
    }
    static func pause(_ id: String) {
        lock.withLock {
            entries[id]?.response["status"] = "paused"
            entries[id]?.response["reason"] = "invalid_ticket"
        }
    }
    static func clearLiveActivityTickets(_ id: String) {
        lock.withLock {
            entries[id]?.response["live_activity_start"] = false
            entries[id]?.response["live_activity_update"] = false
        }
    }
    static func reset() {
        lock.withLock {
            entries = [:]; lost = false; issued = 0; deletions = 0; writes = 0
            laRegistrations = []; laUnregistrations = []; clearsLAOnWrite = false
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let (status, json) = Self.lock.withLock { handle(url) }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func handle(_ url: URL) -> (Int, [String: Any]) {
        let id = String(url.host!.prefix(1))
        if url.path == "/api/push/actions/route" {
            guard let entry = Self.entries[id], request.value(forHTTPHeaderField: "X-Mimi-Push-Ticket") == entry.proof else { return (403, [:]) }
            var route: [String: Any] = ["runtime": "codex", "thread_id": "thread-1", "project_id": "demo",
                                         "scope_id": "demo", "cwd": "/tmp/demo", "kind": "message", "thread_authorized": true]
            if url.query?.contains("include_result=1") == true {
                route["result_preview"] = ["turn_id": "one", "item_id": "answer-1", "text": "本轮结果已生成。"]
            }
            return (200, route)
        }
        if url.path.hasSuffix("/status") {
            let tag = id == "r" ? NotificationSessionTag.profileTag(installationID: "install-r") : id
            return (200, ["enabled": true, "provider_configured": true, "profile_id": tag,
                          "supports_registration_v2": true, "supports_terminal_only": true,
                          "live_activity": true, "devices": []])
        }
        if url.path.hasSuffix("/ticket") {
            Self.issued += 1
            return (200, ["ticket": "synthetic-\(Self.issued)", "expires_at": "2099-01-01T00:00:00Z"])
        }
        if url.path.hasSuffix("/revoke") {
            Self.deletions += 1
            return (200, [:])
        }
        if url.path == "/api/push/live-activities" {
            if request.httpMethod == "DELETE" {
                let device = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "device_id" })?.value ?? ""
                Self.laUnregistrations.append(device)
                return (200, ["removed": true])
            }
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buffer, maxLength: buffer.count)
                    guard n > 0 else { break }
                    data.append(contentsOf: buffer.prefix(n))
                }
            }
            let fields = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let device = fields["device_id"] as? String ?? ""
            let kind = fields["kind"] as? String ?? ""
            if kind == "start" { Self.entries[id]?.response["live_activity_start"] = true }
            if kind == "update" { Self.entries[id]?.response["live_activity_update"] = true }
            Self.laRegistrations.append(LiveActivityCall(sourceID: id, deviceID: device, kind: kind))
            return (200, ["device_id": device, "kind": kind, "expires_at": "2099-01-01T00:00:00Z"])
        }
        guard url.path == "/api/push/v2/registration" else { return (404, [:]) }
        let current = Self.entries[id]
        guard request.value(forHTTPHeaderField: "X-Mimi-Push-Ticket") == current?.proof ||
                (current == nil && request.httpMethod == "GET") else { return (403, [:]) }
        if request.httpMethod == "GET" {
            let device = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
            return (200, current?.response ?? ["device_id": device, "status": "missing", "registration_version": 0])
        }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                guard n > 0 else { break }
                data.append(contentsOf: buffer.prefix(n))
            }
        }
        guard var fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = fields["registration_version"] as? Int,
              version == current?.response["registration_version"] as? Int ?? 0 else { return (409, [:]) }
        if request.httpMethod == "DELETE" {
            Self.entries[id] = nil
            return (200, ["removed": true])
        }
        guard let proof = fields.removeValue(forKey: "ticket") as? String else { return (400, [:]) }
        Self.writes += 1
        fields["registration_version"] = version + 1
        fields["status"] = "active"
        if Self.clearsLAOnWrite {
            fields["live_activity_start"] = false
            fields["live_activity_update"] = false
        }
        Self.entries[id] = Entry(proof: proof, response: fields)
        if Self.lost {
            Self.lost = false
            return (502, [:])
        }
        return (200, fields)
    }
}
