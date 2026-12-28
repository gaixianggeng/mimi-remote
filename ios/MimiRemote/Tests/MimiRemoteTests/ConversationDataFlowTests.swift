import XCTest
import Combine
import Security
import SwiftUI
import UIKit
@testable import MimiRemote

@MainActor
final class ConversationDataFlowTests: XCTestCase {
    func testConnectionCommitFailureKeepsPreviousConnectionAndSessionState() async throws {
        let suiteName = "ConversationDataFlowTests.ConnectionCommitFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let oldEndpoint = "http://100.64.0.10:8787"
        let oldToken = "old-token"
        defaults.set(oldEndpoint, forKey: "agentd.endpoint")
        let keychain = TestKeychainOperations(itemData: Data(oldToken.utf8))
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: keychain)
        )
        let project = makeProject(id: "proj_connection_commit_failure")
        let running = makeSession(
            id: "sess_connection_commit_failure",
            projectID: project.id,
            title: "保留中的会话",
            status: "running",
            source: "codex"
        )
        let client = MockSessionStoreClient(projects: [project], sessions: [running])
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

        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        let socket = try XCTUnwrap(sockets.first)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        let oldGeneration = appStore.connectionGeneration

        // 模拟系统 Keychain 暂时不可写。提交失败后不能先拆旧 WebSocket，也不能清空会话列表。
        keychain.forcedUpdateStatus = errSecInteractionNotAllowed
        await XCTAssertThrowsErrorAsync(
            try await store.commitPreparedConnection(
                PreparedConnectionSettings(
                    endpoint: "http://100.64.0.20:8787",
                    token: "new-token"
                )
            )
        )

        XCTAssertEqual(appStore.endpoint, oldEndpoint)
        XCTAssertEqual(appStore.token, oldToken)
        XCTAssertEqual(appStore.connectionGeneration, oldGeneration)
        XCTAssertEqual(defaults.string(forKey: "agentd.endpoint"), oldEndpoint)
        XCTAssertEqual(keychain.itemData, Data(oldToken.utf8))
        XCTAssertEqual(socket.disconnectCallCount, 0)
        XCTAssertEqual(socket.connectedSessionIDs, [running.id])
        XCTAssertEqual(sockets.count, 1)
        XCTAssertEqual(store.webSocketStatus, .connected)
        XCTAssertEqual(store.projects.map(\.id), [project.id])
        XCTAssertEqual(store.sessions.map(\.id), [running.id])
        XCTAssertEqual(store.selectedProjectID, project.id)
        XCTAssertEqual(store.selectedSessionID, running.id)
    }

    func testConnectionProfileSwitchCommitsBeforeRetiringOldWebSocket() async throws {
        let suiteName = "ConversationDataFlowTests.ProfileSwitchSuccess.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = [
            ConnectionProfile(id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787", lastSuccessfulAt: nil),
            ConnectionProfile(id: "mac-b", displayName: "Mac B", endpoint: "http://100.64.0.20:8787", lastSuccessfulAt: nil)
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v1")
        defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
        let keychain = TestKeychainOperations()
        keychain.setData(Data("token-a".utf8), account: "agentd-profile.mac-a")
        keychain.setData(Data("token-b".utf8), account: "agentd-profile.mac-b")
        let appStore = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain))
        let project = makeProject(id: "proj_profile_switch")
        let running = makeSession(id: "sess_profile_switch", projectID: project.id, title: "旧 Mac 会话", status: "running", source: "codex")
        let client = MockSessionStoreClient(projects: [project], sessions: [running])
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
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        let oldSocket = try XCTUnwrap(sockets.first)
        oldSocket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        let validatedAt = Date(timeIntervalSince1970: 1_720_000_000)

        let changed = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: profiles[1].endpoint,
            token: "token-b",
            profileTarget: .existingProfile(id: "mac-b"),
            validatedAt: validatedAt
        ))

        XCTAssertTrue(changed)
        XCTAssertEqual(appStore.activeConnectionProfileID, "mac-b")
        XCTAssertEqual(appStore.endpoint, profiles[1].endpoint)
        XCTAssertEqual(appStore.token, "token-b")
        XCTAssertEqual(appStore.activeConnectionProfile?.lastSuccessfulAt, validatedAt)
        XCTAssertEqual(oldSocket.disconnectCallCount, 1)
        XCTAssertEqual(sockets.count, 1, "提交只退役旧连接，不应同时连接两台 Mac")
        XCTAssertTrue(store.projects.isEmpty)
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertNil(store.selectedSessionID)
    }

    func testConnectionProfileSwitchKeychainFailureKeepsOldConnection() async throws {
        let suiteName = "ConversationDataFlowTests.ProfileSwitchKeychainFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = [
            ConnectionProfile(id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787", lastSuccessfulAt: nil),
            ConnectionProfile(id: "mac-b", displayName: "Mac B", endpoint: "http://100.64.0.20:8787", lastSuccessfulAt: nil)
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v1")
        defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
        let keychain = TestKeychainOperations()
        keychain.setData(Data("token-a".utf8), account: "agentd-profile.mac-a")
        keychain.setData(Data("token-b".utf8), account: "agentd-profile.mac-b")
        let appStore = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain))
        let project = makeProject(id: "proj_profile_keychain_failure")
        let running = makeSession(id: "sess_profile_keychain_failure", projectID: project.id, title: "必须保留", status: "running", source: "codex")
        let client = MockSessionStoreClient(projects: [project], sessions: [running])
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
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        let oldSocket = try XCTUnwrap(sockets.first)
        oldSocket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        keychain.forcedUpdateStatus = errSecInteractionNotAllowed

        await XCTAssertThrowsErrorAsync(try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: profiles[1].endpoint,
            token: "replacement-token-b",
            profileTarget: .existingProfile(id: "mac-b")
        )))

        XCTAssertEqual(appStore.activeConnectionProfileID, "mac-a")
        XCTAssertEqual(appStore.endpoint, profiles[0].endpoint)
        XCTAssertEqual(appStore.token, "token-a")
        XCTAssertEqual(oldSocket.disconnectCallCount, 0)
        XCTAssertEqual(store.projects.map(\.id), [project.id])
        XCTAssertEqual(store.sessions.map(\.id), [running.id])
        XCTAssertEqual(store.selectedSessionID, running.id)
    }

    func testConnectionProfileValidationFailureNeverRetiresOldConnection() async throws {
        let suiteName = "ConversationDataFlowTests.ProfileSwitchValidationFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = [
            ConnectionProfile(id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787", lastSuccessfulAt: nil),
            ConnectionProfile(id: "mac-b", displayName: "Mac B", endpoint: "http://100.64.0.20:8787", lastSuccessfulAt: nil)
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v1")
        defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
        let keychain = TestKeychainOperations()
        keychain.setData(Data("token-a".utf8), account: "agentd-profile.mac-a")
        keychain.setData(Data("token-b".utf8), account: "agentd-profile.mac-b")
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: keychain),
            routeProbeTimeout: 0.1,
            routeProbe: { _, _, _ in
                throw URLError(.cannotConnectToHost)
            }
        )
        let project = makeProject(id: "proj_profile_validation_failure")
        let running = makeSession(id: "sess_profile_validation_failure", projectID: project.id, title: "旧连接", status: "running", source: "codex")
        let client = MockSessionStoreClient(projects: [project], sessions: [running])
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
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        let oldSocket = try XCTUnwrap(sockets.first)
        oldSocket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        appStore.connectionStatus = .connected("旧 Mac")
        appStore.lastError = "旧连接现场"

        do {
            _ = try await store.switchConnectionProfile(id: "mac-b")
            XCTFail("目标 Mac 验证失败时不应提交切换")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost)
        }

        XCTAssertEqual(appStore.activeConnectionProfileID, "mac-a")
        XCTAssertEqual(appStore.token, "token-a")
        XCTAssertEqual(appStore.connectionStatus, .connected("旧 Mac"))
        XCTAssertEqual(appStore.lastError, "旧连接现场")
        XCTAssertEqual(oldSocket.disconnectCallCount, 0)
        XCTAssertEqual(store.selectedSessionID, running.id)
        XCTAssertEqual(sockets.count, 1)
    }

    func testConcurrentProfileChangeIsRejectedAndCancelledChangeCannotCommit() async throws {
        let fixture = try await makeConnectedProfileFixture(testName: "ConcurrentCancel")
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let gate = PreparedConnectionGate()
        let prepared = PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787",
            token: "token-b",
            profileTarget: .existingProfile(id: "mac-b")
        )
        let firstTask = Task { @MainActor in
            try await fixture.store.performPreparedConnectionChange {
                await gate.wait()
                return prepared
            }
        }
        await gate.waitUntilStarted()

        var didRunSecondPrepare = false
        do {
            _ = try await fixture.store.performPreparedConnectionChange {
                didRunSecondPrepare = true
                return prepared
            }
            XCTFail("已有连接切换时不应启动第二个 prepare")
        } catch let error as ConnectionProfileError {
            XCTAssertEqual(error, .operationInProgress)
        }
        XCTAssertFalse(didRunSecondPrepare)

        firstTask.cancel()
        await gate.release()
        do {
            _ = try await firstTask.value
            XCTFail("已取消任务不能越过提交门")
        } catch is CancellationError {
            // 预期路径。
        }

        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, "mac-a")
        XCTAssertEqual(fixture.appStore.token, "token-a")
        XCTAssertEqual(fixture.socket.disconnectCallCount, 0)
        XCTAssertEqual(fixture.store.selectedSessionID, fixture.session.id)
        XCTAssertEqual(fixture.store.webSocketStatus, .connected)
    }

    func testRenamingActiveProfileDoesNotRetireWebSocketOrClearSession() async throws {
        let fixture = try await makeConnectedProfileFixture(testName: "RenameActive")
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let generation = fixture.appStore.connectionGeneration
        let endpoint = fixture.appStore.endpoint
        let token = fixture.appStore.token

        XCTAssertTrue(try fixture.appStore.renameConnectionProfile(
            id: "mac-a",
            displayName: "重命名后的 Mac"
        ))

        XCTAssertEqual(fixture.appStore.activeConnectionProfile?.displayName, "重命名后的 Mac")
        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, "mac-a")
        XCTAssertEqual(fixture.appStore.endpoint, endpoint)
        XCTAssertEqual(fixture.appStore.token, token)
        XCTAssertEqual(fixture.appStore.connectionGeneration, generation)
        XCTAssertEqual(fixture.appStore.connectionStatus, .connected("旧 Mac"))
        XCTAssertEqual(fixture.socket.disconnectCallCount, 0)
        XCTAssertEqual(fixture.store.webSocketStatus, .connected)
        XCTAssertEqual(fixture.store.selectedSessionID, fixture.session.id)
        XCTAssertTrue(fixture.store.sessions.contains(where: { $0.id == fixture.session.id }))
    }

    func testUserNavigationInvalidatesNotificationProfileChangeBeforeCommit() async throws {
        let fixture = try await makeConnectedProfileFixture(testName: "NotificationNavigationCancel")
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let gate = PreparedConnectionGate()
        let navigation = fixture.store.notificationNavigation
        let intent = navigation.accept()
        let prepared = PreparedConnectionSettings(
            endpoint: "http://127.0.0.1:8788", token: "test-token-b",
            profileTarget: .existingProfile(id: "mac-b")
        )
        let task = Task { @MainActor in
            try await fixture.store.performPreparedConnectionChange(
                isNavigationCurrent: { navigation.isCurrent(intent) }
            ) {
                await gate.wait()
                return prepared
            }
        }
        await gate.waitUntilStarted()
        fixture.store.returnToSessionList()
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("返回列表后，旧通知不得提交准备中的电脑切换")
        } catch is CancellationError {
            // 等待期间的手动操作撤销通知导航权。
        }
        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, "mac-a")
        XCTAssertNil(fixture.store.selectedSessionID)
    }

    func testBackgroundInvalidatesPendingProfileChangeBeforeCommit() async throws {
        let fixture = try await makeConnectedProfileFixture(testName: "BackgroundCancel")
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let gate = PreparedConnectionGate()
        let prepared = PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787",
            token: "token-b",
            profileTarget: .existingProfile(id: "mac-b")
        )
        let task = Task { @MainActor in
            try await fixture.store.performPreparedConnectionChange {
                await gate.wait()
                return prepared
            }
        }
        await gate.waitUntilStarted()

        fixture.store.suspendForBackground()
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("退后台后不能提交仍在途的档案切换")
        } catch is CancellationError {
            // 预期路径。
        }

        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, "mac-a")
        XCTAssertEqual(fixture.appStore.token, "token-a")
        XCTAssertEqual(fixture.socket.disconnectCallCount, 1, "仅允许后台生命周期退役旧 WS")
        XCTAssertEqual(fixture.store.webSocketStatus, .disconnected)
        XCTAssertEqual(fixture.store.selectedSessionID, fixture.session.id)
    }

    func testFailedProfileChangeDoesNotOverwriteCredentialTerminalStateArrivingInFlight() async throws {
        let fixture = try await makeConnectedProfileFixture(testName: "TerminalDuringSwitch")
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let gate = PreparedConnectionGate()
        fixture.appStore.connectionStatus = .connected("旧 Mac")
        let task = Task { @MainActor in
            try await fixture.store.performPreparedConnectionChange {
                await gate.wait()
                throw URLError(.cannotConnectToHost)
            }
        }
        await gate.waitUntilStarted()

        fixture.socket.emitStatus(.terminated(.credentialsInvalid))
        try await waitForWebSocketStatus(.terminated(.credentialsInvalid), store: fixture.store)
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("目标档案验证应失败")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotConnectToHost)
        }

        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, "mac-a")
        XCTAssertEqual(fixture.store.connectionTermination, .credentialsInvalid)
        XCTAssertEqual(fixture.store.webSocketStatus, .terminated(.credentialsInvalid))
        XCTAssertEqual(
            fixture.appStore.connectionStatus,
            .failed(ConnectionTerminationStatus.credentialsInvalid.message)
        )
        XCTAssertEqual(fixture.appStore.lastError, ConnectionTerminationStatus.credentialsInvalid.message)
    }

    func testThemeStorePersistsThemePresetFontsAndFontScale() throws {
        let suiteName = "ThemeStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ThemeStore(defaults: defaults)
        XCTAssertEqual(store.mode, .system)
        XCTAssertEqual(store.preset, .codex)
        XCTAssertEqual(store.uiFontPreset, .system)
        XCTAssertEqual(store.codeFontPreset, .systemMono)
        XCTAssertEqual(store.fontScale, 1.0, accuracy: 0.001)

        let initialVersion = store.themeVersion
        store.mode = .dark
        store.preset = .gruvbox
        store.uiFontPreset = .rounded
        store.codeFontPreset = .menlo
        store.setFontScale(1.2)

        XCTAssertEqual(store.mode, .dark)
        XCTAssertEqual(store.preset, .gruvbox)
        XCTAssertEqual(store.uiFontPreset, .rounded)
        XCTAssertEqual(store.codeFontPreset, .menlo)
        XCTAssertEqual(store.fontScale, 1.2, accuracy: 0.001)
        XCTAssertGreaterThan(store.themeVersion, initialVersion)

        let reloaded = ThemeStore(defaults: defaults)
        XCTAssertEqual(reloaded.mode, .dark)
        XCTAssertEqual(reloaded.preset, .gruvbox)
        XCTAssertEqual(reloaded.uiFontPreset, .rounded)
        XCTAssertEqual(reloaded.codeFontPreset, .menlo)
        XCTAssertEqual(reloaded.fontScale, 1.2, accuracy: 0.001)
        XCTAssertEqual(reloaded.themeVersion, store.themeVersion)
    }

    func testThemeStoreClampsFontScaleAndScalesSizes() throws {
        let suiteName = "ThemeStoreScaleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ThemeStore(defaults: defaults)

        store.setFontScale(9.0)
        XCTAssertEqual(store.fontScale, ThemeStore.maximumFontScale, accuracy: 0.001)
        XCTAssertEqual(store.scaledFontSize(16), 16 * CGFloat(ThemeStore.maximumFontScale), accuracy: 0.001)

        store.setFontScale(0.1)
        XCTAssertEqual(store.fontScale, ThemeStore.minimumFontScale, accuracy: 0.001)
        XCTAssertEqual(store.scaledFontSize(20), 20 * CGFloat(ThemeStore.minimumFontScale), accuracy: 0.001)
    }

    func testConversationMessageRenderFingerprintTracksContentRevision() {
        var message = ConversationMessage(
            role: .assistant,
            content: String(repeating: "长消息", count: 4_000),
            sendStatus: .sending
        )
        let initial = message.renderFingerprint

        message.sendStatus = .confirmed
        XCTAssertEqual(message.renderFingerprint, initial)
        XCTAssertEqual(message.contentRevision, 0)

        message.content += "尾部增量"
        XCTAssertNotEqual(message.renderFingerprint, initial)
        XCTAssertEqual(message.contentRevision, 1)
        XCTAssertGreaterThan(message.contentByteCount, initial.contentByteCount)
    }

    func testConversationMessageIncrementalAppendMatchesFullFingerprint() {
        var streaming = ConversationMessage(role: .assistant, content: "开头", sendStatus: .sending)
        streaming.appendContent("-中间")
        streaming.appendContent("-结尾🙂")
        let completed = ConversationMessage(role: .assistant, content: "开头-中间-结尾🙂", sendStatus: .confirmed)

        XCTAssertEqual(streaming.content, completed.content)
        XCTAssertEqual(streaming.contentDigest, completed.contentDigest)
        XCTAssertEqual(streaming.contentByteCount, completed.contentByteCount)
        XCTAssertEqual(streaming.contentRevision, 2)
    }

    func testConversationTimelineLocalSubmissionReturnsToTailButOtherUpdatesKeepReadingPosition() {
        let scope = ScopedSessionID(profileID: "timeline-controller", sessionID: "local-submission")
        let localSubmission = ConversationMessage(
            clientMessageID: "client-tail",
            role: .user,
            content: "继续修复滚动",
            sendStatus: .sending
        )
        let localController = makeTimelineControllerReadingHistory(scope: scope)
        _ = localController.prepare(timelineSnapshot(
            scope: scope,
            revision: 2,
            changes: .localSubmission,
            message: localSubmission
        ))
        XCTAssertEqual(localController.mode, .followingTail)

        let passiveUpdates: [(ConversationMessage, ConversationTimelineChangeReasons)] = [
            (ConversationMessage(role: .user, content: "历史里的旧问题", sendStatus: .confirmed), .historyReplacement),
            (ConversationMessage(clientMessageID: "client-ignored", role: .assistant, content: "收到", sendStatus: .sending), .live),
            (ConversationMessage(
                clientMessageID: "client-process",
                role: .user,
                kind: .commandSummary,
                content: "命令：go test ./...",
                sendStatus: .sent
            ), .live)
        ]
        for (index, update) in passiveUpdates.enumerated() {
            let controller = makeTimelineControllerReadingHistory(scope: scope)
            _ = controller.prepare(timelineSnapshot(
                scope: scope,
                revision: 2 + index,
                changes: update.1,
                message: update.0
            ))
            XCTAssertEqual(controller.mode, .readingHistory, "非本地提交不能把阅读者拉回尾部")
        }
    }

    func testConversationTimelineInlineHistoryLoadingConditions() {
        XCTAssertTrue(
            ConversationTimelineView.shouldShowInlineHistoryLoading(
                timelineItemsAreEmpty: false,
                isHistoryLoading: true,
                isLoadingEarlierHistory: false,
                hasHistorySavingsNotice: false,
                liveStatusReadiness: nil
            )
        )
        XCTAssertFalse(
            ConversationTimelineView.shouldShowInlineHistoryLoading(
                timelineItemsAreEmpty: true,
                isHistoryLoading: true,
                isLoadingEarlierHistory: false,
                hasHistorySavingsNotice: false,
                liveStatusReadiness: nil
            ),
            "空时间线由静态的历史加载文案负责"
        )
        XCTAssertFalse(
            ConversationTimelineView.shouldShowInlineHistoryLoading(
                timelineItemsAreEmpty: false,
                isHistoryLoading: true,
                isLoadingEarlierHistory: true,
                hasHistorySavingsNotice: false,
                liveStatusReadiness: nil
            ),
            "加载更早历史时只保留顶部按钮 spinner"
        )
        XCTAssertFalse(
            ConversationTimelineView.shouldShowInlineHistoryLoading(
                timelineItemsAreEmpty: false,
                isHistoryLoading: true,
                isLoadingEarlierHistory: false,
                hasHistorySavingsNotice: true,
                liveStatusReadiness: nil
            ),
            "已有 savings notice 时不重复显示 inline 状态行"
        )
        XCTAssertFalse(
            ConversationTimelineView.shouldShowInlineHistoryLoading(
                timelineItemsAreEmpty: false,
                isHistoryLoading: false,
                isLoadingEarlierHistory: false,
                hasHistorySavingsNotice: false,
                liveStatusReadiness: nil
            )
        )
    }

    func testConversationTimelineBatchedRuntimeUpdatesStayDetachedWhileReadingHistory() {
        let scope = ScopedSessionID(profileID: "timeline-controller", sessionID: "batched-updates")
        let controller = makeTimelineControllerReadingHistory(scope: scope)
        let command = ConversationMessage(
            role: .system,
            kind: .commandSummary,
            content: "命令输出增量",
            sendStatus: .confirmed
        )
        let commentary = ConversationMessage(
            role: .assistant,
            kind: .commentary,
            content: "继续处理。",
            sendStatus: .sending
        )

        _ = controller.prepare(timelineSnapshot(scope: scope, revision: 2, changes: .live, message: command))
        XCTAssertEqual(controller.mode, .readingHistory)
        XCTAssertTrue(controller.hasUnseenTail)
        _ = controller.prepare(timelineSnapshot(scope: scope, revision: 3, changes: .live, message: commentary))
        XCTAssertEqual(controller.mode, .readingHistory)
        XCTAssertTrue(controller.hasUnseenTail)
    }

    func testConversationTimelineControllerTracksUserDrivenScrollPhases() {
        let phases: [ScrollPhase] = [.tracking, .interacting, .decelerating, .animating]
        for phase in phases {
            let controller = ConversationTimelineScrollController()
            let scope = ScopedSessionID(profileID: "timeline-controller", sessionID: "phase-\(phase)")
            _ = controller.prepare(timelineSnapshot(
                scope: scope,
                revision: 1,
                changes: .historyReplacement,
                message: ConversationMessage(role: .assistant, content: "初始")
            ))
            controller.phaseChanged(phase)
            XCTAssertTrue(controller.isInteracting, "\(phase) 期间必须冻结投影与自动滚动")
            controller.phaseChanged(.idle)
            XCTAssertFalse(controller.isInteracting)
        }
    }

    func testConversationTimelineCacheCatchesUpAfterUserScrollingStops() {
        let first = ConversationMessage(role: .user, content: "第一条")
        let second = ConversationMessage(role: .assistant, content: "第二条")
        let cache = ConversationTimelineItemCache()

        let initial = cache.snapshot(from: [first])
        let suspended = cache.snapshot(from: [first, second], suspendingUpdates: true)
        let refreshed = cache.snapshot(from: [first, second])

        XCTAssertEqual(initial.rowIDs, suspended.rowIDs)
        XCTAssertEqual(suspended.rows.count, 1)
        XCTAssertEqual(refreshed.rows.count, 2)
        XCTAssertNotEqual(refreshed.rowIDs, suspended.rowIDs)
    }

    func testConversationTimelineInitialPositioningYieldsOnlyToExplicitUserScrollOrSubmission() async {
        let scope = ScopedSessionID(profileID: "timeline-controller", sessionID: "initial-position")
        let controller = ConversationTimelineScrollController()
        _ = controller.prepare(timelineSnapshot(
            scope: scope,
            revision: 1,
            changes: .historyReplacement,
            message: ConversationMessage(role: .assistant, content: "初始历史")
        ))
        controller.geometryChanged(
            timelineMetrics(offset: 200, nearBottom: false),
            epoch: controller.epoch
        )
        XCTAssertEqual(controller.mode, .initialPositioning, "旧 List 几何不能取消新会话首屏定位")

        controller.connect(epoch: controller.epoch) { _ in }
        controller.geometryChanged(timelineMetrics(offset: 1_000, nearBottom: true), epoch: controller.epoch)
        controller.tailVisibilityChanged(true, epoch: controller.epoch)
        for _ in 0..<8 { await Task.yield() }
        XCTAssertTrue(controller.isReadable, "正文可交互前必须完成首屏交接")
        controller.phaseChanged(.tracking)
        controller.geometryChanged(
            timelineMetrics(offset: 160, nearBottom: false),
            epoch: controller.epoch
        )
        controller.phaseChanged(.idle)
        XCTAssertEqual(controller.mode, .readingHistory, "明确上翻后必须停止尾随")

        _ = controller.prepare(timelineSnapshot(
            scope: scope,
            revision: 2,
            changes: .live,
            message: ConversationMessage(role: .assistant, content: "后台回复")
        ))
        XCTAssertEqual(controller.mode, .readingHistory)
        _ = controller.prepare(timelineSnapshot(
            scope: scope,
            revision: 3,
            changes: .localSubmission,
            message: ConversationMessage(clientMessageID: "local", role: .user, content: "继续")
        ))
        XCTAssertEqual(controller.mode, .followingTail, "用户本地提交必须显式回到最新上下文")
    }

    func testConversationTimelineControllerDoesNotDetachForTailTapOrMicroDrag() {
        let scope = ScopedSessionID(profileID: "timeline-controller", sessionID: "detach-threshold")
        let lightTouchController = makeTimelineFollowingTail(scope: scope)
        lightTouchController.phaseChanged(.tracking)
        lightTouchController.geometryChanged(
            timelineMetrics(offset: 999.75, nearBottom: true),
            epoch: lightTouchController.epoch
        )
        lightTouchController.phaseChanged(.idle)
        XCTAssertEqual(lightTouchController.mode, .followingTail)

        for distanceFromTail in [20.0, 60.0, 119.0] {
            let controller = makeTimelineFollowingTail(scope: scope)
            controller.phaseChanged(.tracking)
            controller.geometryChanged(
                timelineMetrics(offset: 1_000 - distanceFromTail, nearBottom: distanceFromTail < 120),
                epoch: controller.epoch
            )
            controller.phaseChanged(.idle)
            XCTAssertEqual(controller.mode, .readingHistory, "用户主动上翻 \(distanceFromTail)pt 后必须锁定阅读位置")
        }

        let passiveGeometryController = makeTimelineFollowingTail(scope: scope)
        passiveGeometryController.geometryChanged(
            timelineMetrics(offset: 880, nearBottom: false),
            epoch: passiveGeometryController.epoch
        )
        XCTAssertEqual(passiveGeometryController.mode, .followingTail, "没有手势时不能把布局位移解释为用户上翻")
    }

    func testMixedHistoryAndLiveSnapshotPreservesBothReasons() {
        let snapshot = timelineSnapshot(
            scope: ScopedSessionID(profileID: "timeline-controller", sessionID: "mixed"),
            revision: 1,
            changes: [.historyPrepend, .live],
            message: ConversationMessage(role: .assistant, content: "实时与历史同批发布")
        )
        XCTAssertTrue(snapshot.changes.contains(.historyPrepend))
        XCTAssertTrue(snapshot.changes.contains(.live))
        XCTAssertTrue(snapshot.changes.containsHistoryChange)
    }

    func testConversationTimelineRevealsOnlyAfterInitialCommandAndTailVisibilityAgree() {
        let scope = ScopedSessionID(profileID: "timeline-controller", sessionID: "readable")
        let controller = ConversationTimelineScrollController()
        _ = controller.prepare(timelineSnapshot(
            scope: scope,
            revision: 1,
            changes: .historyReplacement,
            message: ConversationMessage(role: .assistant, content: "长历史尾部")
        ))
        controller.geometryChanged(timelineMetrics(offset: 1_000, nearBottom: true), epoch: controller.epoch)
        XCTAssertFalse(controller.isReadable, "只有几何贴底还不能提前揭开正文")
        controller.tailVisibilityChanged(true, epoch: controller.epoch)
        XCTAssertFalse(controller.isReadable, "尚未实际执行初始命令时不能把 sentinel 当成完成")

        let positioned = ConversationTimelineScrollController()
        _ = positioned.prepare(timelineSnapshot(
            scope: scope,
            revision: 1,
            changes: .historyReplacement,
            message: ConversationMessage(role: .assistant, content: "长历史尾部")
        ))
        var commands: [ConversationTimelineScrollCommand] = []
        positioned.connect(epoch: positioned.epoch) { commands.append($0) }
        positioned.geometryChanged(timelineMetrics(offset: 1_000, nearBottom: true), epoch: positioned.epoch)
        XCTAssertEqual(commands.map(\.target), [.tail])
        XCTAssertFalse(positioned.isReadable, "命令执行后仍需确认真实 sentinel 可见")
        positioned.tailVisibilityChanged(true, epoch: positioned.epoch)
        XCTAssertTrue(positioned.isReadable)
    }

    private func makeTimelineControllerReadingHistory(
        scope: ScopedSessionID
    ) -> ConversationTimelineScrollController {
        let controller = makeTimelineFollowingTail(scope: scope)
        controller.phaseChanged(.tracking)
        controller.geometryChanged(timelineMetrics(offset: 900, nearBottom: false), epoch: controller.epoch)
        controller.phaseChanged(.idle)
        XCTAssertEqual(controller.mode, .readingHistory)
        return controller
    }

    private func makeTimelineFollowingTail(
        scope: ScopedSessionID
    ) -> ConversationTimelineScrollController {
        let controller = ConversationTimelineScrollController()
        _ = controller.prepare(timelineSnapshot(
            scope: scope,
            revision: 1,
            changes: .historyReplacement,
            message: ConversationMessage(role: .assistant, content: "初始历史")
        ))
        controller.connect(epoch: controller.epoch) { _ in }
        controller.geometryChanged(timelineMetrics(offset: 1_000, nearBottom: true), epoch: controller.epoch)
        controller.tailVisibilityChanged(true, epoch: controller.epoch)
        XCTAssertTrue(controller.isReadable)
        XCTAssertEqual(controller.mode, .followingTail)
        return controller
    }

    private func timelineSnapshot(
        scope: ScopedSessionID,
        revision: Int,
        changes: ConversationTimelineChangeReasons,
        message: ConversationMessage
    ) -> ConversationTimelineSnapshot {
        let rows = ConversationTimelineItemBuilder.items(from: [message])
        return ConversationTimelineSnapshot(
            scope: scope,
            rows: rows,
            rowIDs: rows.map(\.id),
            tail: ConversationTimelineTailDescriptor(
                rowID: rows.last?.id,
                messageID: message.id,
                clientMessageID: message.clientMessageID,
                renderFingerprint: message.renderFingerprint,
                role: message.role,
                kind: message.kind,
                sendStatus: message.sendStatus
            ),
            changes: changes,
            revision: revision
        )
    }

    private func timelineMetrics(offset: CGFloat, nearBottom: Bool) -> ConversationTimelineScrollMetrics {
        ConversationTimelineScrollMetrics(
            isNearBottom: nearBottom,
            contentOffsetY: offset,
            contentHeight: 1_800,
            minimumOffsetY: -20,
            maximumOffsetY: 1_000
        )
    }

    func testConversationTimelineStartsAtTailAfterSwitchingFromScrolledSession() async throws {
        let firstSessionID = "tail-position-first"
        let secondSessionID = "tail-position-second"
        let appStore = makeIsolatedAppStore()
        let conversationStore = ConversationStore()
        conversationStore.activate(profileID: appStore.activeHostScope.profileID)
        for index in 0..<36 {
            conversationStore.appendSystem("会话 A 消息 \(index)", sessionID: firstSessionID)
            conversationStore.appendSystem("会话 B 消息 \(index)", sessionID: secondSessionID)
        }

        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore()
        )
        sessionStore.selectedSessionID = firstSessionID
        let themeSuiteName = "TailPositionTests.\(UUID().uuidString)"
        let themeDefaults = try XCTUnwrap(UserDefaults(suiteName: themeSuiteName))
        let themeStore = ThemeStore(defaults: themeDefaults)

        let view = ConversationView()
            .environmentObject(sessionStore)
            .environmentObject(conversationStore)
            .environmentObject(themeStore)
            .environment(\.colorScheme, .light)
        let host = UIHostingController(rootView: view)
        let windowScene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: windowScene)
        window.frame = CGRect(x: 0, y: 0, width: 420, height: 820)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            themeDefaults.removePersistentDomain(forName: themeSuiteName)
        }

        host.view.frame = window.bounds
        host.view.layoutIfNeeded()

        let firstReadableScrollView = try XCTUnwrap(
            conversationTimelineScrollView(in: host.view),
            "缓存时间线应在首轮布局形成可读 List"
        )
        XCTAssertTrue(
            distanceFromBottom(firstReadableScrollView) <= 4
                || conversationTimelineIsStabilizing(in: host.view),
            "首轮布局若尚未贴底，时间线必须保持不可见，不能暴露顶部画面"
        )

        // 全量套件下 List 快照提交可能明显晚于固定 sleep；轮询真实几何但不主动滚动，
        // 仍严格要求业务逻辑自行收敛到尾部 4pt 内。
        let firstScrollView = try await waitForConversationTimelineAtBottom(
            in: host.view,
            timeout: 8
        )
        XCTAssertLessThanOrEqual(distanceFromBottom(firstScrollView), 4)
        XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view))

        // 先把会话 A 人工停在顶部，再切换会话；会话 B 必须丢弃旧 contentOffset 并默认展示最新消息。
        firstScrollView.setContentOffset(
            CGPoint(x: 0, y: -firstScrollView.adjustedContentInset.top),
            animated: false
        )
        XCTAssertGreaterThan(distanceFromBottom(firstScrollView), 200)
        let expected = conversationStore.messages(for: secondSessionID).map(\.id)
        let expectedIDs = Set(expected)
        let last = try XCTUnwrap(expected.last)
        sessionStore.selectedSessionID = secondSessionID

        // 列表可以跨会话复用。以首个显示 B 内容的帧开始取样，不能等贴底后才检查。
        let timeout = Date().addingTimeInterval(8)
        var sampleUntil: Date?
        repeat {
            host.view.layoutIfNeeded()
            if let list = conversationTimelineScrollView(in: host.view) as? UICollectionView,
               let layout = list.collectionViewLayout as? ConversationTimelineCollectionLayout,
               isViewEffectivelyVisible(list, within: host.view),
               !conversationTimelineIsStabilizing(in: host.view),
               layout.items.contains(where: { !expectedIDs.isDisjoint(with: $0.anchorMessageIDs) }) {
                XCTAssertLessThanOrEqual(distanceFromBottom(list), 4)
                XCTAssertEqual(layout.items.flatMap(\.anchorMessageIDs), expected)
                var visible = Set<UUID>()
                var pending: [UIView] = list.visibleCells
                while let view = pending.popLast() {
                    guard !view.isHidden, view.alpha > 0.01 else { continue }
                    if let marker = view as? ConversationHistoryAnchorView.MarkerView {
                        visible.formUnion(marker.messageIDs)
                    } else if !(view is UITextView) {
                        pending.append(contentsOf: view.subviews)
                    }
                }
                XCTAssertTrue(visible.isSubset(of: expectedIDs), "切换后仍在显示 A 的消息")
                XCTAssertTrue(visible.contains(last), "B 的最后一条消息不可见")
                if sampleUntil == nil { sampleUntil = Date().addingTimeInterval(1.1) }
            } else if sampleUntil != nil {
                return XCTFail("切换后的可读时间线不能再次消失或退回旧会话")
            }
            try await Task.sleep(nanoseconds: 16_000_000)
        } while Date() < (sampleUntil ?? timeout)
        XCTAssertNotNil(sampleUntil, "一直没有显示 B 的消息")

        let secondScrollView = try await waitForConversationTimelineAtBottom(
            in: host.view,
            timeout: 8
        )
        XCTAssertLessThanOrEqual(distanceFromBottom(secondScrollView), 4)
        XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view))
    }

    func testConversationTopUnderlapOnlyDependsOnTransparencyPreference() {
        // WebSocket error、history/quota notice 不进入这个策略：瞬态业务状态只能显示提示，
        // 不能切换导航栏与 List 的 safe-area 几何。
        // 设备形态同样不参与：iPhone、iPad 竖屏、iPad 横屏共用同一条顶部材质语义，
        // 否则 iPad 横屏会退回没有顶部过渡的旧行为。
        XCTAssertTrue(ConversationView.shouldAllowTopUnderlap(reduceTransparency: false))
        XCTAssertFalse(ConversationView.shouldAllowTopUnderlap(reduceTransparency: true))
    }

    func testWideComposerGlassDoesNotSitOnSolidPlate() {
        // iPad mini 竖屏走宽档输入卡，且 phoneConversationKeyboardVisible 保持 nil。
        // 玻璃风格下这张卡必须自己折射正文：关掉底部全宽 soft edge、不再铺画布底板，
        // 并像顶栏胶囊一样放进 GlassEffectContainer。否则卡片采到雾带或底板，看起来仍是实色。
        let glass = ComposerCardResolvedSurface.resolve(
            usesFloatingGlass: true,
            interfaceStyle: .glass,
            reduceTransparency: false,
            increasedContrast: false,
            supportsLiquidGlass: true
        )
        XCTAssertEqual(glass, .liquidGlass)
        let wide = ConversationComposerChromeUnderlay.resolve(
            surface: glass,
            usesPhoneIntegratedChrome: false
        )
        XCTAssertTrue(wide.hidesBottomScrollEdge)
        XCTAssertFalse(wide.paintsBackingPlate)
        XCTAssertTrue(wide.groupsLiquidGlass)

        let phone = ConversationComposerChromeUnderlay.resolve(
            surface: glass,
            usesPhoneIntegratedChrome: true
        )
        XCTAssertFalse(phone.hidesBottomScrollEdge)
        XCTAssertTrue(phone.paintsBackingPlate)
        XCTAssertFalse(phone.groupsLiquidGlass)

        let legacy = ComposerCardResolvedSurface.resolve(
            usesFloatingGlass: true,
            interfaceStyle: .glass,
            reduceTransparency: false,
            increasedContrast: false,
            supportsLiquidGlass: false
        )
        XCTAssertEqual(legacy, .ultraThinMaterial)
        let legacyWide = ConversationComposerChromeUnderlay.resolve(
            surface: legacy,
            usesPhoneIntegratedChrome: false
        )
        XCTAssertTrue(legacyWide.hidesBottomScrollEdge)
        XCTAssertFalse(legacyWide.paintsBackingPlate)
        XCTAssertFalse(legacyWide.groupsLiquidGlass)

        let classic = ConversationComposerChromeUnderlay.resolve(
            usesFloatingGlass: true,
            interfaceStyle: .classic,
            reduceTransparency: false,
            increasedContrast: false,
            usesPhoneIntegratedChrome: false,
            supportsLiquidGlass: true
        )
        XCTAssertFalse(classic.hidesBottomScrollEdge)
        XCTAssertTrue(classic.paintsBackingPlate)
        XCTAssertFalse(classic.groupsLiquidGlass)

        let increasedContrast = ConversationComposerChromeUnderlay.resolve(
            usesFloatingGlass: true,
            interfaceStyle: .glass,
            reduceTransparency: false,
            increasedContrast: true,
            usesPhoneIntegratedChrome: false,
            supportsLiquidGlass: true
        )
        XCTAssertFalse(increasedContrast.hidesBottomScrollEdge)
        XCTAssertTrue(increasedContrast.paintsBackingPlate)
        XCTAssertFalse(increasedContrast.groupsLiquidGlass)
    }

    func testComposerBackdropExtendsIntoBottomSafeAreaOnlyWithoutKeyboard() {
        XCTAssertTrue(
            ConversationView.shouldExtendComposerBackdropIntoBottomSafeArea(
                paintsBackingPlate: true,
                phoneKeyboardVisible: false
            )
        )
        XCTAssertTrue(
            ConversationView.shouldExtendComposerBackdropIntoBottomSafeArea(
                paintsBackingPlate: true,
                phoneKeyboardVisible: nil
            )
        )
        XCTAssertFalse(
            ConversationView.shouldExtendComposerBackdropIntoBottomSafeArea(
                paintsBackingPlate: true,
                phoneKeyboardVisible: true
            )
        )
        XCTAssertFalse(
            ConversationView.shouldExtendComposerBackdropIntoBottomSafeArea(
                paintsBackingPlate: false,
                phoneKeyboardVisible: false
            )
        )
    }

    func testTranslucentComposerBackdropRequiresSystemSoftScrollEdge() {
        // 半透明底衬只覆盖仍铺底板的路径。宽档玻璃卡不铺这块底板，见
        // testWideComposerGlassDoesNotSitOnSolidPlate。没有 soft edge 的 iOS 18–25 必须退回实色。
        XCTAssertTrue(
            ConversationView.usesTranslucentComposerBackdrop(
                reduceTransparency: false,
                hasSoftScrollEdge: true
            )
        )
        XCTAssertFalse(
            ConversationView.usesTranslucentComposerBackdrop(
                reduceTransparency: false,
                hasSoftScrollEdge: false
            )
        )
        XCTAssertFalse(
            ConversationView.usesTranslucentComposerBackdrop(
                reduceTransparency: true,
                hasSoftScrollEdge: true
            )
        )
    }

    func testConversationTimelineRapidSessionSwitchesKeepValidTailTarget() async throws {
#if targetEnvironment(macCatalyst)
        // 该回归用例专门覆盖 iOS 27 UICollectionView 的快照/IndexPath 竞态；
        // Catalyst 的 List 滚动宿主行为不同，常规会话切换与尾部跟随由相邻用例继续覆盖。
        try XCTSkipIf(true, "仅适用于 iOS 27 UICollectionView 快照竞态")
#endif
        let longSessionID = "tail-race-long"
        let shortSessionID = "tail-race-short"
        let scrollDiagnostics = ConversationScrollDiagnostics.shared
        scrollDiagnostics.start()
        defer { scrollDiagnostics.stop() }
        let appStore = makeIsolatedAppStore()
        let conversationStore = ConversationStore()
        conversationStore.activate(profileID: appStore.activeHostScope.profileID)
        for index in 0..<72 {
            conversationStore.appendSystem("长会话消息 \(index)", sessionID: longSessionID)
        }
        for index in 0..<3 {
            conversationStore.appendSystem("短会话消息 \(index)", sessionID: shortSessionID)
        }

        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore()
        )
        sessionStore.selectedSessionID = shortSessionID
        let themeSuiteName = "TailRaceTests.\(UUID().uuidString)"
        let themeDefaults = try XCTUnwrap(UserDefaults(suiteName: themeSuiteName))
        let themeStore = ThemeStore(defaults: themeDefaults)

        let view = ConversationView()
            .environmentObject(sessionStore)
            .environmentObject(conversationStore)
            .environmentObject(themeStore)
            .environment(\.colorScheme, .light)
        let host = UIHostingController(rootView: view)
        let windowScene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: windowScene)
        window.frame = CGRect(x: 0, y: 0, width: 420, height: 820)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            themeDefaults.removePersistentDomain(forName: themeSuiteName)
        }

        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 300_000_000)

        // iOS 27 的 List 底层使用 UICollectionView；快速从 3 行切到 72 行时，
        // 不能把新尾行 ID 解析成旧快照中的 IndexPath，否则 UIKit 会直接断言崩溃。
        for index in 0..<24 {
            sessionStore.selectedSessionID = index.isMultiple(of: 2) ? longSessionID : shortSessionID
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        sessionStore.selectedSessionID = longSessionID

        // 同一会话持续追加过程项时，SwiftUI 数据已经包含新尾行，但 UICollectionView
        // 可能还在提交上一份快照；这是线上自动跟随最常见的竞态窗口。
        for index in 0..<48 {
            conversationStore.appendSystem("流式过程 \(index)", sessionID: longSessionID)
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        // 全量套件会同时制造较多 MainActor/UI 工作，固定等待 700ms 容易在 List
        // 尚未提交最终快照时提前断言。轮询只等待现有重锚逻辑收敛，不主动改滚动位置，
        // 因此仍然保留“最终必须贴底 4pt 以内”的真实验收标准。
        let scrollView = try await waitForConversationTimelineAtBottom(
            in: host.view,
            timeout: 8
        )
        let distance = distanceFromBottom(scrollView)
        let isReadable = scrollView.window === window
            && isViewEffectivelyVisible(scrollView, within: host.view)
            && !conversationTimelineIsStabilizing(in: host.view)
        if distance > 4 || !isReadable {
            let attachment = XCTAttachment(string: scrollDiagnostics.export())
            attachment.name = "Timeline tail handoff trace"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertLessThanOrEqual(distance, 4)
        XCTAssertTrue(isReadable, "The final tail must be in the current window and uncovered")
    }

    func testTimestampCaptionMarksFallbackTimes() {
        let fallback = ConversationMessage(
            role: .assistant,
            content: "历史时间缺失",
            createdAt: Date(timeIntervalSince1970: 100),
            sendStatus: .confirmed,
            isTimestampFallback: true
        )
        let normal = ConversationMessage(
            role: .assistant,
            content: "历史时间可信",
            createdAt: Date(timeIntervalSince1970: 100),
            sendStatus: .confirmed
        )

        XCTAssertEqual(fallback.timestampCaptionText, normal.timestampCaptionText)
        XCTAssertTrue(fallback.isTimestampFallback)
        XCTAssertFalse(normal.isTimestampFallback)
    }

    func testStreamingAssistantDeltaRefreshesLatestTimestamp() throws {
        let store = ConversationStore()
        let sessionID = "sess_stream_timestamp"
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let latestAt = Date(timeIntervalSince1970: 1_090)
        let baseMetadata = AgentEventMetadata(
            seq: 1,
            sessionID: sessionID,
            turnID: "turn_stream_timestamp",
            itemID: "item_stream_timestamp",
            messageID: "message_stream_timestamp",
            clientMessageID: nil,
            revision: 1,
            createdAt: startedAt
        )
        store.applyAssistantDelta(
            AgentDelta(text: "第一段", role: .assistant, kind: .message),
            metadata: baseMetadata,
            fallbackSessionID: sessionID
        )
        store.applyAssistantDelta(
            AgentDelta(text: "第二段", role: .assistant, kind: .message),
            metadata: AgentEventMetadata(
                seq: 2,
                sessionID: sessionID,
                turnID: "turn_stream_timestamp",
                itemID: "item_stream_timestamp",
                messageID: "message_stream_timestamp",
                clientMessageID: nil,
                revision: 2,
                createdAt: latestAt
            ),
            fallbackSessionID: sessionID
        )
        store.appendSystem("flush pending delta", sessionID: sessionID)

        let assistant = try XCTUnwrap(store.messages(for: sessionID).first { $0.role == .assistant })
        XCTAssertEqual(assistant.content, "第一段第二段")
        XCTAssertEqual(assistant.createdAt, startedAt)
        XCTAssertEqual(assistant.updatedAt, latestAt)
        XCTAssertTrue(assistant.timestampCaptionText.contains(L10n.text("ui.recently")))
    }

    func testPiStreamingSnapshotAndReplayedDeltasShareOneTextPosition() throws {
        let store = ConversationStore()
        let sessionID = "pi-resume"
        let prefix = "Turn 3: "
        store.setHistory([CodexHistoryMessage(
            id: "appserver:turn:item", role: "assistant", content: prefix, createdAt: nil,
            turnID: "turn", itemID: "item", sendStatus: .sending
        )], sessionID: sessionID)
        var projector = CodexAppServerEventProjector()
        func event(_ text: String, through cumulative: String) throws -> AgentEvent {
            try XCTUnwrap(projector.project(.init(method: "item/agentMessage/delta", params: .object([
                "threadId": .string(sessionID), "turnId": .string("turn"), "itemId": .string("item"),
                "delta": .string(text), "utf8End": .int(Int64(cumulative.utf8.count))
            ])), runtimeProvider: "pi"))
        }
        func apply(_ event: AgentEvent) {
            guard case .assistantDelta(let delta, let metadata) = event else { return XCTFail("expected delta") }
            store.applyAssistantDelta(delta, metadata: metadata, fallbackSessionID: sessionID)
        }

        apply(try event(prefix, through: prefix))
        store.flushPendingAssistantDelta(sessionID: sessionID)
        XCTAssertEqual(store.messages(for: sessionID).map(\.content), [prefix])

        // A replay can overlap only part of a coalesced chunk. Identical text at
        // a new byte position is still real output, even before the UI flushes.
        let replay = try event(prefix, through: prefix)
        let tail = try event("好🙂", through: prefix + "好🙂")
        XCTAssertNil(replay.mergingContiguous(with: replay))
        apply(try XCTUnwrap(replay.mergingContiguous(with: tail)))
        apply(try event("好🙂", through: prefix + "好🙂"))
        apply(try event("好🙂", through: prefix + "好🙂好🙂"))
        store.flushPendingAssistantDelta(sessionID: sessionID)
        XCTAssertEqual(store.messages(for: sessionID).map(\.content), [prefix + "好🙂好🙂"])
    }

    func testHistoryHydrationKeepsLiveActivityPayloadWhenSnapshotLacksPayload() throws {
        let store = ConversationStore()
        let sessionID = "sess_activity_payload_merge"
        let turnID = "turn_activity_payload_merge"
        let itemID = "cmd_activity_payload_merge"
        let item: [String: CodexAppServerJSONValue] = [
            "type": .string("commandExecution"),
            "id": .string(itemID),
            "command": .string("go test ./..."),
            "cwd": .string("/tmp/activity"),
            "status": .string("completed"),
            "commandActions": .array([.object(["name": .string("search"), "query": .string("ConversationStore")])]),
            "aggregatedOutput": .string("ok"),
            "exitCode": .int(0)
        ]
        let payload = try XCTUnwrap(ConversationActivityPayload(item: item))
        let stableID = "appserver:\(turnID):\(itemID)"
        let createdAt = Date(timeIntervalSince1970: 100)
        store.completeMessage(
            AgentMessage(
                id: stableID,
                sessionID: sessionID,
                turnID: turnID,
                itemID: itemID,
                role: .system,
                kind: .commandSummary,
                content: payload.summaryText,
                activityPayload: payload,
                createdAt: createdAt,
                revision: 1
            ),
            metadata: AgentEventMetadata(
                seq: 1,
                sessionID: sessionID,
                turnID: turnID,
                itemID: itemID,
                messageID: stableID,
                clientMessageID: nil,
                revision: 1,
                createdAt: createdAt
            ),
            fallbackSessionID: sessionID
        )

        store.setHistory([
            CodexHistoryMessage(
                id: stableID,
                role: "system",
                kind: .commandSummary,
                content: payload.summaryText,
                createdAt: createdAt,
                turnID: turnID,
                itemID: itemID,
                timelineOrdinal: 1
            )
        ], sessionID: sessionID)

        let message = try XCTUnwrap(store.messages(for: sessionID).first)
        XCTAssertEqual(message.activityPayload, payload)
        XCTAssertEqual(message.activityPayload?.displayTitle, L10n.format("ui.search_query", "ConversationStore"))
        XCTAssertEqual(message.activityPayload?.commandPresentationKind, .exploration)
        XCTAssertEqual(message.content, payload.summaryText)
    }

    func testLegacyActivityPayloadDecodesWithoutCommandPresentationKind() throws {
        let data = Data(#"{"category":"run_command","display_title":"运行命令","status":"completed","command":"echo ok","file_paths":[]}"#.utf8)

        let payload = try JSONDecoder().decode(ConversationActivityPayload.self, from: data)

        XCTAssertEqual(payload.category, .runCommand)
        XCTAssertNil(payload.commandPresentationKind)
        XCTAssertNil(payload.toolPresentationKind)
    }

    func testActivityPayloadToleratesFutureCommandPresentationKind() throws {
        let data = Data(#"{"category":"run_command","display_title":"运行命令","status":"completed","command":"echo ok","file_paths":[],"command_presentation_kind":"future_kind"}"#.utf8)

        let payload = try JSONDecoder().decode(ConversationActivityPayload.self, from: data)

        XCTAssertEqual(payload.commandPresentationKind, .execution)
    }

    func testActivityPayloadToleratesFutureToolPresentationKind() throws {
        let data = Data(#"{"category":"tool_call","display_title":"调用工具","status":"completed","tool_name":"future_runtime.unknown_action","file_paths":[],"tool_presentation_kind":"future_kind"}"#.utf8)

        let payload = try JSONDecoder().decode(ConversationActivityPayload.self, from: data)

        XCTAssertEqual(payload.toolPresentationKind, .generic)
    }

    func testActivityPayloadPreservesLazyHistoryOutputReferenceAndOriginalMagnitude() throws {
        let item: [String: CodexAppServerJSONValue] = [
            "type": .string("commandExecution"),
            "command": .string("go test ./..."),
            "status": .string("completed"),
            "aggregatedOutput": .string("预览输出"),
            "historyOutputRef": .string("agentd-history-output://output-123"),
            "historyOutputPreview": .string("预览输出"),
            "historyOutputByteCount": .int(9_786_022),
            "historyOutputRedacted": .bool(true),
        ]

        let payload = try XCTUnwrap(ConversationActivityPayload(item: item))

        XCTAssertEqual(payload.historyOutputID, "output-123")
        XCTAssertEqual(payload.outputPreview, "预览输出")
        XCTAssertEqual(payload.outputByteCount, 9_786_022)

        var invalidItem = item
        invalidItem["historyOutputRef"] = .string("agentd-history-output://unsafe/path")
        XCTAssertNil(try XCTUnwrap(ConversationActivityPayload(item: invalidItem)).historyOutputID)
    }

    func testActivityPresentationHidesProtocolNoiseAndKeepsRawDiagnostics() throws {
        let failedTool: [String: CodexAppServerJSONValue] = [
            "type": .string("mcpToolCall"),
            "id": .string("tool_xcode_test"),
            "server": .string("xcodebuildmcp"),
            "tool": .string("test_sim"),
            "status": .string("failed")
        ]
        let failedPayload = try XCTUnwrap(ConversationActivityPayload(item: failedTool))

        XCTAssertEqual(failedPayload.displayTitle, L10n.text("ui.run_emulator_tests"))
        XCTAssertEqual(failedPayload.toolName, "xcodebuildmcp.test_sim", "底层工具标识仍保留给诊断数据")
        XCTAssertEqual(failedPayload.displayStatusText, L10n.text("ui.failed_status"))
        XCTAssertTrue(failedPayload.isFailure)
        XCTAssertEqual(
            failedPayload.summaryText,
            L10n.format(
                "ui.tool_value_status_value",
                L10n.text("ui.run_emulator_tests"),
                L10n.text("ui.failed_status")
            )
        )

        let futureStatus: [String: CodexAppServerJSONValue] = [
            "type": .string("dynamicToolCall"),
            "namespace": .string("future_runtime"),
            "tool": .string("unknown_action"),
            "status": .string("unknown")
        ]
        let futurePayload = try XCTUnwrap(ConversationActivityPayload(item: futureStatus))

        XCTAssertEqual(futurePayload.displayTitle, L10n.text("ui.call_tool"))
        XCTAssertEqual(futurePayload.subtitle, "future_runtime.unknown_action")
        XCTAssertEqual(futurePayload.toolName, "future_runtime.unknown_action")
        XCTAssertNil(futurePayload.displayStatusText)
        XCTAssertFalse(futurePayload.summaryText.lowercased().contains("unknown"))
        XCTAssertEqual(
            ConversationActivityPayload.plainProgressText("**Planning release build**\n`ENABLE_TESTABILITY=YES`"),
            "Planning release build\nENABLE_TESTABILITY=YES"
        )
    }

    func testToolActivityUsesTrustedLinearTaskAndSubagentSemantics() throws {
        let cases: [(
            type: String,
            namespaceKey: String,
            namespace: String,
            tool: String,
            titleKey: String,
            kind: ConversationToolPresentationKind
        )] = [
            ("mcpToolCall", "server", "linear", "list_issues", "ui.query_linear_issues", .linearQuery),
            ("mcpToolCall", "server", "linear", "get_issue", "ui.read_linear_issue", .linearQuery),
            ("mcpToolCall", "server", "linear", "list_comments", "ui.read_issue_comments", .linearComment),
            ("mcpToolCall", "server", "linear", "save_issue", "ui.update_linear_issue", .linearUpdate),
            ("mcpToolCall", "server", "linear", "save_comment", "ui.update_issue_comments", .linearUpdate),
            ("dynamicToolCall", "namespace", "codex_app", "list_threads", "ui.query_task_list", .independentTaskQuery),
            ("dynamicToolCall", "namespace", "codex_app", "create_thread", "ui.start_independent_task", .independentTaskStart),
            ("dynamicToolCall", "namespace", "codex_app", "send_message_to_thread", "ui.resume_independent_task", .independentTaskResume),
            ("dynamicToolCall", "namespace", "codex_app", "wait_threads", "ui.wait_for_task_results", .independentTaskWait),
            ("collabAgentToolCall", "namespace", "collaboration", "spawn_agent", "ui.start_subagent", .subagent),
        ]

        for testCase in cases {
            let item: [String: CodexAppServerJSONValue] = [
                "type": .string(testCase.type),
                testCase.namespaceKey: .string(testCase.namespace),
                "tool": .string(testCase.tool),
                "status": .string("completed"),
                // 真实样本包含 prompt/body/path 等参数；标题映射不得读取它们。
                "arguments": .object([
                    "prompt": .string("private user prompt"),
                    "path": .string("/Users/private/project"),
                    "token": .string("secret-token"),
                ]),
            ]

            let payload = try XCTUnwrap(ConversationActivityPayload(item: item))

            XCTAssertEqual(payload.displayTitle, L10n.text(testCase.titleKey), testCase.tool)
            XCTAssertEqual(payload.toolPresentationKind, testCase.kind, testCase.tool)
            XCTAssertEqual(payload.displayStatusText, L10n.text("ui.completed_status"), testCase.tool)
            XCTAssertTrue(payload.accessibilityDescription.contains(L10n.text("ui.completed_status")), testCase.tool)
            XCTAssertFalse(payload.summaryText.contains("private user prompt"), testCase.tool)
            XCTAssertFalse(payload.summaryText.contains("secret-token"), testCase.tool)
            XCTAssertFalse(payload.summaryText.contains("/Users/private"), testCase.tool)
        }
        XCTAssertNotEqual(
            ConversationToolPresentationKind.independentTaskStart.systemImageName,
            ConversationToolPresentationKind.subagent.systemImageName,
            "独立 Codex 任务与真实子 Agent 必须有不同图标语义"
        )
    }

    func testToolActivityKeepsSpecificFailureTimeoutAndInterruptionStates() throws {
        let cases: [(tool: String, status: String, expectedKey: String, failure: Bool, interrupted: Bool)] = [
            ("list_threads", "inProgress", "ui.in_progress", false, false),
            ("create_thread", "failed", "ui.failed_status", true, false),
            ("wait_threads", "timed_out", "ui.timed_out_status", true, false),
            ("send_message_to_thread", "interrupted", "ui.interrupted_status", false, true),
        ]

        for testCase in cases {
            let payload = try XCTUnwrap(ConversationActivityPayload(item: [
                "type": .string("dynamicToolCall"),
                "namespace": .string("codex_app"),
                "tool": .string(testCase.tool),
                "status": .string(testCase.status),
            ]))

            XCTAssertEqual(payload.displayStatusText, L10n.text(testCase.expectedKey), testCase.tool)
            XCTAssertEqual(payload.isFailure, testCase.failure, testCase.tool)
            XCTAssertEqual(payload.isInterrupted, testCase.interrupted, testCase.tool)
            XCTAssertTrue(payload.accessibilityDescription.contains(L10n.text(testCase.expectedKey)), testCase.tool)
            XCTAssertNotEqual(payload.displayTitle, L10n.text("ui.call_tool"), testCase.tool)
        }
    }

    func testHistoryProjectionReplaysToolActionsAcrossAllLifecycleStates() async throws {
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "test"
        )
        let cases: [(
            item: [String: CodexAppServerJSONValue],
            titleKey: String,
            statusKey: String
        )] = [
            ([
                "type": .string("mcpToolCall"),
                "id": .string("linear_done"),
                "server": .string("linear"),
                "tool": .string("list_issues"),
                "status": .string("completed"),
            ], "ui.query_linear_issues", "ui.completed_status"),
            ([
                "type": .string("dynamicToolCall"),
                "id": .string("tasks_running"),
                "namespace": .string("codex_app"),
                "tool": .string("list_threads"),
                "status": .string("inProgress"),
            ], "ui.query_task_list", "ui.in_progress"),
            ([
                "type": .string("dynamicToolCall"),
                "id": .string("task_failed"),
                "namespace": .string("codex_app"),
                "tool": .string("create_thread"),
                "status": .string("failed"),
            ], "ui.start_independent_task", "ui.failed_status"),
            ([
                "type": .string("dynamicToolCall"),
                "id": .string("task_timeout"),
                "namespace": .string("codex_app"),
                "tool": .string("wait_threads"),
                "status": .string("timed_out"),
            ], "ui.wait_for_task_results", "ui.timed_out_status"),
            ([
                "type": .string("dynamicToolCall"),
                "id": .string("task_interrupted"),
                "namespace": .string("codex_app"),
                "tool": .string("send_message_to_thread"),
                "status": .string("interrupted"),
            ], "ui.resume_independent_task", "ui.interrupted_status"),
        ]

        for (index, testCase) in cases.enumerated() {
            let projected = await runtime.historyMessage(
                from: testCase.item,
                sessionID: "history_tools",
                turnID: "turn_tools",
                timelineOrdinal: Int64(index),
                isInjectedUserMessage: false,
                startedAt: Date(timeIntervalSince1970: 100),
                completedAt: Date(timeIntervalSince1970: 101),
                estimatedAt: nil,
                turnIsInProgress: testCase.statusKey == "ui.in_progress",
                snapshotReadAt: Date(timeIntervalSince1970: 102)
            )
            let message = try XCTUnwrap(projected)

            XCTAssertEqual(message.activityPayload?.displayTitle, L10n.text(testCase.titleKey))
            XCTAssertEqual(message.activityPayload?.displayStatusText, L10n.text(testCase.statusKey))
            XCTAssertTrue(message.activityPayload?.accessibilityDescription.contains(L10n.text(testCase.statusKey)) == true)
        }
    }

    func testUnknownToolOnlyExposesSanitizedIdentifier() throws {
        let safePayload = try XCTUnwrap(ConversationActivityPayload(item: [
            "type": .string("dynamicToolCall"),
            "namespace": .string("future_runtime"),
            "tool": .string("unknown_action"),
            "status": .string("completed"),
            "arguments": .object(["account": .string("person@example.com")]),
        ]))
        XCTAssertEqual(safePayload.subtitle, "future_runtime.unknown_action")
        XCTAssertFalse(safePayload.accessibilityDescription.contains("person@example.com"))

        let unsafePayload = try XCTUnwrap(ConversationActivityPayload(item: [
            "type": .string("dynamicToolCall"),
            "namespace": .string("/Users/private/runtime"),
            "tool": .string("read@person.example"),
            "status": .string("completed"),
            "arguments": .object(["token": .string("secret-token")]),
        ]))
        XCTAssertNil(unsafePayload.toolName)
        XCTAssertNil(unsafePayload.subtitle)
        XCTAssertEqual(unsafePayload.displayTitle, L10n.text("ui.call_tool"))
        XCTAssertFalse(unsafePayload.summaryText.contains("private"))
        XCTAssertFalse(unsafePayload.summaryText.contains("secret-token"))

        let webSearchPayload = try XCTUnwrap(ConversationActivityPayload(item: [
            "type": .string("webSearch"),
            "query": .string("private account person@example.com token secret-token"),
            "status": .string("completed"),
        ]))
        XCTAssertEqual(webSearchPayload.displayTitle, L10n.text("ui.web_search"))
        XCTAssertFalse(webSearchPayload.summaryText.contains("person@example.com"))
        XCTAssertFalse(webSearchPayload.accessibilityDescription.contains("secret-token"))
    }

    func testUnknownCommandActionUsesGenericTitleButKeepsCommandDetails() throws {
        let command = "/bin/zsh -lc 'ssh example.test run diagnostics'"
        let item: [String: CodexAppServerJSONValue] = [
            "type": .string("commandExecution"),
            "command": .string(command),
            "cwd": .string("/tmp/diagnostics"),
            "status": .string("completed"),
            "commandActions": .array([.object([
                "type": .string("unknown"),
                "command": .string(command)
            ])])
        ]

        let payload = try XCTUnwrap(ConversationActivityPayload(item: item))

        XCTAssertEqual(payload.displayTitle, L10n.text("ui.run_command"))
        XCTAssertEqual(payload.command, command, "完整命令仍保留在展开详情与诊断数据中")
        XCTAssertEqual(payload.commandPresentationKind, .execution)
        XCTAssertFalse(payload.displayTitle.lowercased().contains("unknown"))
        XCTAssertTrue(payload.summaryText.contains(command))
    }

    func testOfficialReadAndListFileActionsAreExplorationCommands() throws {
        let readItem: [String: CodexAppServerJSONValue] = [
            "type": .string("commandExecution"),
            "command": .string("sed -n '1,80p' Sources/App.swift"),
            "status": .string("completed"),
            "commandActions": .array([.object([
                "type": .string("read"),
                "command": .string("sed -n '1,80p' Sources/App.swift"),
                "name": .string("sed"),
                "path": .string("Sources/App.swift")
            ])])
        ]
        let listItem: [String: CodexAppServerJSONValue] = [
            "type": .string("commandExecution"),
            "command": .string("find Sources -maxdepth 1"),
            "status": .string("completed"),
            "commandActions": .array([.object([
                "type": .string("listFiles"),
                "command": .string("find Sources -maxdepth 1"),
                "path": .string("Sources")
            ])])
        ]

        let readPayload = try XCTUnwrap(ConversationActivityPayload(item: readItem))
        let listPayload = try XCTUnwrap(ConversationActivityPayload(item: listItem))

        XCTAssertEqual(readPayload.commandPresentationKind, .exploration)
        XCTAssertEqual(readPayload.displayTitle, "查看 App.swift")
        XCTAssertEqual(listPayload.commandPresentationKind, .exploration)
        XCTAssertEqual(listPayload.displayTitle, "列出 Sources")
    }

    func testFileChangeProgressUsesCompactFilenameButKeepsFullPath() throws {
        let path = "/Users/me/code/CatName/Features/Me/MeView.swift"
        let item: [String: CodexAppServerJSONValue] = [
            "type": .string("fileChange"),
            "status": .string("completed"),
            "changes": .array([.object(["path": .string(path), "kind": .string("update")])])
        ]
        let payload = try XCTUnwrap(ConversationActivityPayload(item: item))

        XCTAssertEqual(payload.displayTitle, L10n.format("ui.modify_value", "MeView.swift"))
        XCTAssertEqual(payload.filePaths, [path])
        XCTAssertEqual(payload.displayStatusText, L10n.text("ui.completed_status"))
    }

    func testSessionDisplayStatusUsesForegroundAndGoalProgress() {
        let goal = ThreadGoal(
            threadID: "session-1",
            objective: "完成 iPad 对话体验优化",
            status: .active,
            tokenBudget: 1_000,
            tokensUsed: 250,
            timeUsedSeconds: 75
        )
        let session = AgentSession(
            id: "session-1",
            projectID: "project-1",
            project: "Mimi",
            dir: "/tmp/mimi",
            title: "修复会话体验",
            status: SessionStatus.running.rawValue,
            source: "codex",
            resumeID: nil,
            createdAt: nil,
            updatedAt: nil,
            activeTurnID: "turn-1",
            goal: goal
        )

        XCTAssertEqual(session.displayStatus(foregroundActivity: .receivingAssistant).title, L10n.text("ui.replying"))
        XCTAssertEqual(goal.budgetPercentText, "25%")
        XCTAssertEqual(try XCTUnwrap(goal.budgetProgressFraction), 0.25, accuracy: 0.001)
        XCTAssertTrue(session.statusBadges(foregroundActivity: .receivingAssistant).contains { badge in
            badge.title == L10n.format("ui.target_value", goal.sidebarProgressText)
        })

        let approvalSession = AgentSession(
            id: "session-2",
            projectID: "project-1",
            project: "Mimi",
            dir: "/tmp/mimi",
            title: "审批会话",
            status: SessionStatus.waitingForApproval.rawValue,
            source: "codex",
            resumeID: nil,
            createdAt: nil,
            updatedAt: nil,
            pendingApproval: ApprovalSummary(id: "approval-1", title: "写入文件", kind: "command", count: 1)
        )

        XCTAssertEqual(approvalSession.displayStatus(foregroundActivity: .receivingAssistant).title, L10n.text("ui.pending_approval"))
    }

    func testSessionListSeparatesActiveLifecycleFromHistory() {
        let sessions = [
            makeSession(
                id: "running",
                projectID: "project-1",
                title: "正在执行",
                status: SessionStatus.running.rawValue,
                source: "codex"
            ),
            makeSession(
                id: "approval",
                projectID: "project-1",
                title: "等待审批",
                status: SessionStatus.waitingForApproval.rawValue,
                source: "codex"
            ),
            makeSession(
                id: "failed",
                projectID: "project-1",
                title: "执行失败",
                status: SessionStatus.failed.rawValue,
                source: "codex"
            ),
            makeSession(
                id: "history",
                projectID: "project-1",
                title: "历史会话",
                status: SessionStatus.history.rawValue,
                source: "codex"
            )
        ]

        let partition = SessionListPartition(sessions: sessions)

        XCTAssertEqual(partition.attention.map(\.id), ["approval"])
        XCTAssertEqual(partition.active.map(\.id), ["running"])
        XCTAssertEqual(partition.history.map(\.id), ["failed", "history"])
        let failedAt = SessionIndexStore.orderingDate(for: sessions[2])
        let withinWindow = SessionListPartition(sessions: sessions, now: failedAt.addingTimeInterval(60))
        XCTAssertEqual(withinWindow.attention.map(\.id), ["approval", "failed"])
        XCTAssertEqual(withinWindow.active.map(\.id), ["running"])
        XCTAssertEqual(withinWindow.history.map(\.id), ["history"])
        XCTAssertTrue(SessionLibraryStatusFilter.active.includes(sessions[1]))
        XCTAssertTrue(SessionLibraryStatusFilter.needsAttention.includes(sessions[1]))
        XCTAssertTrue(SessionLibraryStatusFilter.history.includes(sessions[2]))
        XCTAssertTrue(SessionLibraryStatusFilter.needsAttention.includes(sessions[2], now: failedAt.addingTimeInterval(60)))
        XCTAssertFalse(
            SessionLibraryStatusFilter.needsAttention.includes(
                sessions[2],
                now: failedAt.addingTimeInterval(SessionAttentionPolicy.failedAttentionWindow + 1)
            ),
            "会话页的「待你处理」筛选与侧栏、工作区页同一 12 小时窗口（#546）"
        )
    }

    func testSessionListPresentationRequiresOpenedWorkspaceOnlyAfterConnectionSucceeds() {
        let state = SessionListPresentationState.resolve(
            hasVisibleSessions: false,
            hasOpenedWorkspace: false,
            isLoading: false,
            isSearching: false,
            isFiltering: false,
            isNetworkUnavailable: false,
            errorMessage: nil,
            connectionStatus: .connected("Mac")
        )

        XCTAssertEqual(state, .needsWorkspace)
    }

    func testSessionListPresentationKeepsNoSessionsDistinctFromMissingWorkspace() {
        let state = SessionListPresentationState.resolve(
            hasVisibleSessions: false,
            hasOpenedWorkspace: true,
            isLoading: false,
            isSearching: false,
            isFiltering: false,
            isNetworkUnavailable: false,
            errorMessage: nil,
            connectionStatus: .connected("Mac")
        )

        XCTAssertEqual(state, .noSessions)
    }

    func testSessionListPresentationDoesNotCoverLoadingOrFailuresWithWorkspaceGuidance() {
        let loading = SessionListPresentationState.resolve(
            hasVisibleSessions: false,
            hasOpenedWorkspace: false,
            isLoading: true,
            isSearching: false,
            isFiltering: false,
            isNetworkUnavailable: false,
            errorMessage: nil,
            connectionStatus: .connected("Mac")
        )
        let loadFailure = SessionListPresentationState.resolve(
            hasVisibleSessions: false,
            hasOpenedWorkspace: false,
            isLoading: false,
            isSearching: false,
            isFiltering: false,
            isNetworkUnavailable: false,
            errorMessage: "thread/list failed",
            connectionStatus: .connected("Mac")
        )
        let runtimeFailure = SessionListPresentationState.resolve(
            hasVisibleSessions: false,
            hasOpenedWorkspace: false,
            isLoading: false,
            isSearching: false,
            isFiltering: false,
            isNetworkUnavailable: false,
            errorMessage: "stale list error",
            connectionStatus: .failed("Runtime unavailable")
        )
        let networkFailure = SessionListPresentationState.resolve(
            hasVisibleSessions: false,
            hasOpenedWorkspace: false,
            isLoading: false,
            isSearching: false,
            isFiltering: false,
            isNetworkUnavailable: true,
            errorMessage: nil,
            connectionStatus: .connected("Mac")
        )

        XCTAssertEqual(loading, .loading)
        XCTAssertEqual(loadFailure, .loadFailed("thread/list failed"))
        XCTAssertEqual(runtimeFailure, .runtimeUnavailable("Runtime unavailable"))
        XCTAssertEqual(networkFailure, .networkUnavailable)
    }

    func testSessionListPresentationKeepsFilteredEmptyStateDistinct() {
        let state = SessionListPresentationState.resolve(
            hasVisibleSessions: false,
            hasOpenedWorkspace: true,
            isLoading: false,
            isSearching: false,
            isFiltering: true,
            isNetworkUnavailable: false,
            errorMessage: nil,
            connectionStatus: .connected("Mac")
        )

        XCTAssertEqual(state, .noMatches)
    }

    func testConversationFileReferenceDetectorFindsPreviewableAbsolutePaths() {
        let text = """
        已生成：
        - `/tmp/report.pdf`
        - file:///tmp/chart.png?download=1
        - /tmp/report.pdf
        - /tmp/source.swift:12
        - https://example.com/file.pdf
        - /tmp/output
        """

        let references = ConversationFileReferenceDetector.references(in: text)

        XCTAssertEqual(references.map(\.path), ["/tmp/report.pdf", "/tmp/chart.png"])
        XCTAssertEqual(references.map(\.name), ["report.pdf", "chart.png"])
    }

    func testConversationImageSourceRecognizesHistoryMediaPlaceholder() {
        let source = ConversationImageSource.markdown("agentd-history-media://media_abc")

        XCTAssertEqual(source, .historyMedia(id: "media_abc"))
    }

    func testConversationMessageEqualityAndHashIncludeTurnPayload() {
        let id = UUID()
        let createdAt = Date(timeIntervalSince1970: 42)
        let firstPayload = CodexAppServerTurnPayload(input: [
            .text("看图"),
            .image(url: "data:image/png;base64,AA==", detail: .high)
        ])
        let secondPayload = CodexAppServerTurnPayload(input: [
            .text("看图"),
            .image(url: "data:image/png;base64,BBBB", detail: .high)
        ])
        let first = ConversationMessage(
            id: id,
            stableID: "message-1",
            clientMessageID: "client-1",
            turnID: "turn-1",
            itemID: "item-1",
            role: .user,
            content: "看图 [图片]",
            createdAt: createdAt,
            sendStatus: .sent,
            revision: 1,
            turnPayload: firstPayload
        )
        let second = ConversationMessage(
            id: id,
            stableID: "message-1",
            clientMessageID: "client-1",
            turnID: "turn-1",
            itemID: "item-1",
            role: .user,
            content: "看图 [图片]",
            createdAt: createdAt,
            sendStatus: .sent,
            revision: 1,
            turnPayload: secondPayload
        )

        XCTAssertNotEqual(first, second)
        XCTAssertEqual(Set([first, second]).count, 2)
    }

    func testTimelineBuilderKeepsActivitiesBeforeCompletedAssistant() throws {
        let base = Date(timeIntervalSince1970: 1_000)
        let user = ConversationMessage(
            stableID: "user-1",
            role: .user,
            content: "检查 UI 展示",
            createdAt: base,
            sendStatus: .confirmed
        )
        let command = ConversationMessage(
            stableID: "cmd-1",
            turnID: "turn-processed",
            role: .system,
            kind: .commandSummary,
            content: "命令：xcodebuild test",
            createdAt: base.addingTimeInterval(1),
            sendStatus: .confirmed
        )
        let diff = ConversationMessage(
            stableID: "diff-1",
            turnID: "turn-processed",
            role: .system,
            kind: .fileChangeSummary,
            content: "文件变更：ConversationView.swift modified",
            createdAt: base.addingTimeInterval(4),
            sendStatus: .confirmed
        )
        let assistant = ConversationMessage(
            stableID: "assistant-1",
            turnID: "turn-processed",
            role: .assistant,
            content: "已完成，最终回答保持展开。",
            createdAt: base.addingTimeInterval(10),
            sendStatus: .confirmed
        )

        let items = ConversationTimelineItemBuilder.items(from: [user, command, diff, assistant])

        XCTAssertEqual(items.count, 4)
        guard case .message(let visibleUser) = items[0], case .processGroup(let group) = items[1],
              case .message(let final) = items[2], case .fileChanges(let files) = items[3] else {
            return XCTFail("默认按用户、过程摘要、最终答复、文件入口展示")
        }
        XCTAssertEqual(visibleUser.id, user.id)
        XCTAssertEqual(group.messages.map(\.id), [command.id, diff.id])
        XCTAssertFalse(group.isExpanded)
        XCTAssertEqual(final.id, assistant.id)
        XCTAssertEqual(files.messageIDs, [diff.id])
    }

    func testTimelineBuilderKeepsActivitySeparateFromDifferentTurn() {
        let base = Date(timeIntervalSince1970: 1_500)
        let command = ConversationMessage(
            stableID: "cmd-other-turn",
            turnID: "turn-a",
            role: .system,
            kind: .commandSummary,
            content: "命令：go test ./...",
            createdAt: base,
            sendStatus: .confirmed
        )
        let assistant = ConversationMessage(
            stableID: "assistant-other-turn",
            turnID: "turn-b",
            role: .assistant,
            content: "这是另一个 turn 的最终回复。",
            createdAt: base.addingTimeInterval(5),
            sendStatus: .confirmed
        )

        let items = ConversationTimelineItemBuilder.items(from: [command, assistant])

        XCTAssertEqual(items.count, 2)
        if case .processGroup(let activity) = items[0] {
            XCTAssertEqual(activity.turnID, "turn-a")
        } else {
            XCTFail("过程消息应保持独立，不得并入另一个 turn 的 assistant")
        }
        if case .message(let final) = items[1] {
            XCTAssertEqual(final.turnID, "turn-b")
        } else {
            XCTFail("另一个 turn 的 assistant 必须独立展示")
        }
    }

    func testTimelineBuilderKeepsLateActivitiesInSourceOrder() throws {
        let base = Date(timeIntervalSince1970: 1_700)
        let user = ConversationMessage(
            stableID: "user-late-process",
            role: .user,
            content: "先出最终回复再出 diff",
            createdAt: base,
            sendStatus: .confirmed
        )
        let assistant = ConversationMessage(
            stableID: "assistant-late-process",
            turnID: "turn-late-process",
            role: .assistant,
            content: "最终回答仍然完整展示。",
            createdAt: base.addingTimeInterval(5),
            sendStatus: .confirmed
        )
        let diff = ConversationMessage(
            stableID: "diff-late-process",
            turnID: "turn-late-process",
            role: .system,
            kind: .fileChangeSummary,
            content: "文件变更：README.md modified",
            createdAt: base.addingTimeInterval(9),
            sendStatus: .confirmed
        )

        let items = ConversationTimelineItemBuilder.items(from: [user, assistant, diff])

        XCTAssertEqual(items.count, 4)
        if case .message(let first) = items[0] {
            XCTAssertEqual(first.role, .user)
        } else {
            XCTFail("用户消息应保持在首位")
        }
        if case .message(let final) = items[1] {
            XCTAssertEqual(final.content, "最终回答仍然完整展示。")
        } else {
            XCTFail("最终 assistant 消息仍应独立展示")
        }
        guard case .processGroup(let visibleDiff) = items[2] else {
            return XCTFail("迟到的过程消息必须保留首次出现槽位，不能跨 final 搬运")
        }
        XCTAssertEqual(visibleDiff.messages.first?.content, "文件变更：README.md modified")
    }

    func testTimelineBuilderKeepsActivityVisibleWhileAssistantIsStreaming() {
        let base = Date(timeIntervalSince1970: 2_000)
        let command = ConversationMessage(
            stableID: "cmd-streaming",
            turnID: "turn-streaming",
            role: .system,
            kind: .commandSummary,
            content: "命令仍在运行",
            createdAt: base,
            sendStatus: .confirmed
        )
        let assistant = ConversationMessage(
            stableID: "assistant-streaming",
            turnID: "turn-streaming",
            role: .assistant,
            content: "正在输出",
            createdAt: base.addingTimeInterval(2),
            sendStatus: .sending
        )

        let items = ConversationTimelineItemBuilder.items(from: [command, assistant])

        XCTAssertEqual(items.count, 2)
        guard case .processGroup(let visibleCommand) = items[0] else {
            return XCTFail("运行中的真实命令应保留过程入口")
        }
        XCTAssertEqual(visibleCommand.messages.first?.kind, .commandSummary)
        guard case .message(let streamingAssistant) = items[1] else {
            return XCTFail("assistant streaming 内容仍应直接展示")
        }
        XCTAssertEqual(streamingAssistant.sendStatus, .sending)
    }

    func testTimelineBuilderGroupsProcessAndKeepsStableID() throws {
        let base = Date(timeIntervalSince1970: 2_100)
        let read = ConversationMessage(
            stableID: "read-active",
            turnID: "turn-exploration",
            role: .system,
            kind: .commandSummary,
            content: "命令：sed -n 1,80p App.swift",
            createdAt: base,
            sendStatus: .confirmed,
            activityPayload: ConversationActivityPayload(
                category: .runCommand,
                displayTitle: "查看 App.swift",
                status: "running",
                command: "sed -n 1,80p App.swift",
                commandPresentationKind: .exploration
            )
        )
        let search = ConversationMessage(
            stableID: "search-active",
            turnID: "turn-exploration",
            role: .system,
            kind: .commandSummary,
            content: "命令：rg ComposerView",
            createdAt: base.addingTimeInterval(1),
            sendStatus: .confirmed,
            activityPayload: ConversationActivityPayload(
                category: .runCommand,
                displayTitle: "搜索 ComposerView",
                status: "running",
                command: "rg ComposerView",
                commandPresentationKind: .exploration
            )
        )
        let build = ConversationMessage(
            stableID: "build-active",
            turnID: "turn-exploration",
            role: .system,
            kind: .commandSummary,
            content: "命令：xcodebuild test",
            createdAt: base.addingTimeInterval(2),
            sendStatus: .confirmed,
            activityPayload: ConversationActivityPayload(
                category: .runCommand,
                displayTitle: "运行 xcodebuild test",
                status: "running",
                command: "xcodebuild test",
                commandPresentationKind: .execution
            )
        )
        let assistant = ConversationMessage(
            stableID: "assistant-exploration",
            turnID: "turn-exploration",
            role: .assistant,
            content: "检查完成。",
            createdAt: base.addingTimeInterval(3),
            sendStatus: .confirmed
        )

        let activeItems = ConversationTimelineItemBuilder.items(from: [read, search, build])
        XCTAssertEqual(activeItems.count, 1)
        guard case .processGroup(let activeGroup) = activeItems[0] else { return XCTFail("过程应聚合成单行") }
        XCTAssertEqual(activeGroup.messages.map(\.id), [read.id, search.id, build.id])
        XCTAssertEqual(activeGroup.lifecycle, .inProgress)
        let completedItems = ConversationTimelineItemBuilder.items(from: [read, search, build, assistant])
        guard case .processGroup(let completedGroup) = completedItems[0] else { return XCTFail("完成后保留入口") }
        XCTAssertEqual(completedGroup.id, activeGroup.id)
        XCTAssertEqual(completedGroup.lifecycle, .completed)
        XCTAssertEqual(completedItems.count, 2)
    }

    func testTimelineBuilderKeepsExecutionCommandsAroundCommentary() {
        let turnID = "turn-command-bursts"
        func command(_ index: Int) -> ConversationMessage {
            ConversationMessage(
                stableID: "burst-command-\(index)",
                turnID: turnID,
                role: .system,
                kind: .commandSummary,
                content: "运行命令 \(index)",
                sendStatus: .confirmed,
                activityPayload: ConversationActivityPayload(
                    category: .runCommand,
                    displayTitle: "运行命令",
                    status: "completed",
                    command: "echo \(index)",
                    commandPresentationKind: .execution
                ),
                turnLifecycle: .inProgress
            )
        }
        let commentary = ConversationMessage(
            stableID: "burst-commentary",
            turnID: turnID,
            role: .assistant,
            kind: .commentary,
            content: "初步结果已经确认，继续核对剩余配置。",
            sendStatus: .confirmed,
            turnLifecycle: .inProgress
        )
        let messages = Array((0..<12).map(command)) + [commentary] + Array((12..<20).map(command))

        let collapsed = ConversationTimelineItemBuilder.items(from: messages)
        XCTAssertEqual(collapsed.count, 3)
        guard case .processGroup(let beforeGroup) = collapsed[0],
              case .message(let collapsedCommentary) = collapsed[1],
              case .processGroup(let afterGroup) = collapsed[2] else {
            return XCTFail("默认折叠态应保留阶段文字汇报，并将其前后命令分别收起")
        }
        XCTAssertFalse(beforeGroup.isExpanded)
        XCTAssertEqual(beforeGroup.messages.count, 12)
        XCTAssertEqual(collapsedCommentary.id, commentary.id)
        XCTAssertFalse(afterGroup.isExpanded)
        XCTAssertEqual(afterGroup.messages.count, 8)

        let items = ConversationTimelineItemBuilder.items(from: messages, showsDetailedTranscript: true)
        XCTAssertEqual(items.count, 23)
        guard case .processGroup = items[0],
              case .message(let visibleCommentary) = items[13],
              case .processGroup = items[14] else { return XCTFail("说明必须保留原始顺序") }
        XCTAssertTrue(items[1..<13].allSatisfy { if case .activity = $0 { return true }; return false })
        XCTAssertEqual(visibleCommentary.id, commentary.id)
        XCTAssertTrue(items[15...].allSatisfy { if case .activity = $0 { return true }; return false })
    }

    func testExpandedProcessPreservesCommentaryPositionWhileTurnContinues() {
        let turnID = "turn-commentary-boundary"
        let command = ConversationMessage(
            stableID: "command-before-commentary",
            turnID: turnID,
            role: .system,
            kind: .commandSummary,
            content: "运行命令",
            sendStatus: .confirmed,
            activityPayload: ConversationActivityPayload(
                category: .runCommand,
                displayTitle: "运行命令",
                status: "completed",
                command: "pwd",
                commandPresentationKind: .execution
            ),
            turnLifecycle: .inProgress
        )
        let commentary = ConversationMessage(
            stableID: "commentary-after-command",
            turnID: turnID,
            role: .assistant,
            kind: .commentary,
            content: "目录已确认，继续检查配置。",
            sendStatus: .confirmed,
            turnLifecycle: .inProgress
        )

        let items = ConversationTimelineItemBuilder.items(from: [command, commentary], showsDetailedTranscript: true)
        XCTAssertEqual(items.count, 3)
        guard case .processGroup = items[0], case .activity = items[1], case .message = items[2] else {
            return XCTFail("展开后命令与说明仍按顺序显示")
        }
    }

    func testProcessSummaryUsesWeakFailureUntilTurnFails() {
        let turnID = "turn-command-recovery"
        let first = ConversationMessage(
            stableID: "recovery-first",
            turnID: turnID,
            role: .system,
            kind: .commandSummary,
            content: "尝试第一条命令",
            sendStatus: .confirmed,
            activityPayload: ConversationActivityPayload(
                category: .runCommand,
                displayTitle: "运行命令",
                status: "failed",
                command: "missing-command",
                exitCode: 127,
                commandPresentationKind: .exploration
            ),
            turnLifecycle: .inProgress
        )
        let second = ConversationMessage(
            stableID: "recovery-second",
            turnID: turnID,
            role: .system,
            kind: .commandSummary,
            content: "尝试备用命令",
            sendStatus: .confirmed,
            activityPayload: ConversationActivityPayload(
                category: .runCommand,
                displayTitle: "运行备用命令",
                status: "completed",
                command: "working-command",
                exitCode: 0,
                commandPresentationKind: .exploration
            ),
            turnLifecycle: .inProgress
        )

        let runningItems = ConversationTimelineItemBuilder.items(from: [first, second])
        guard case .processGroup(let runningBatch) = runningItems.first else {
            return XCTFail("恢复过程应显示为活动批次")
        }
        XCTAssertEqual(runningBatch.lifecycle, .inProgress)
        XCTAssertEqual(runningBatch.failedCount, 1)

        let completedMessages = [first, second].map { message -> ConversationMessage in
            var next = message
            next.turnLifecycle = .completed
            return next
        }
        guard case .processGroup(let completedBatch) = ConversationTimelineItemBuilder.items(from: completedMessages).first else {
            return XCTFail("恢复成功后仍应保留活动批次")
        }
        XCTAssertEqual(completedBatch.id, runningBatch.id)
        XCTAssertEqual(completedBatch.lifecycle, .completed)
        XCTAssertEqual(completedBatch.failedCount, 1)

        let failedMessages = [first, second].map { message -> ConversationMessage in
            var next = message
            next.turnLifecycle = .failed
            return next
        }
        guard case .processGroup(let failedBatch) = ConversationTimelineItemBuilder.items(from: failedMessages).first else {
            return XCTFail("turn 失败后仍应保留活动批次")
        }
        XCTAssertEqual(failedBatch.lifecycle, .failed)

        let interruptedMessages = [first, second].map { message -> ConversationMessage in
            var next = message
            next.turnLifecycle = .interrupted
            return next
        }
        guard case .processGroup(let interruptedBatch) = ConversationTimelineItemBuilder.items(from: interruptedMessages).first else {
            return XCTFail("turn 中断后仍应保留活动批次")
        }
        XCTAssertEqual(interruptedBatch.lifecycle, .interrupted)
    }

    func testProcessSummaryRowIgnoresOutputOnlyChanges() {
        let messageID = UUID()
        func message(output: String, digest: UInt64) -> ConversationMessage {
            ConversationMessage(
                id: messageID,
                stableID: "output-command",
                turnID: "turn-output-command",
                role: .system,
                kind: .commandSummary,
                content: "运行命令",
                sendStatus: .confirmed,
                activityPayload: ConversationActivityPayload(
                    category: .runCommand,
                    displayTitle: "运行命令",
                    status: "running",
                    command: "long-running-command",
                    outputPreview: output,
                    outputDigest: digest,
                    outputByteCount: output.utf8.count,
                    commandPresentationKind: .execution
                )
            )
        }
        let firstGroup = ConversationProcessGroup(messages: [message(output: "first chunk", digest: 1)], lifecycle: .inProgress, isExpanded: false)
        let secondGroup = ConversationProcessGroup(messages: [message(output: "first chunk\nsecond chunk", digest: 2)], lifecycle: .inProgress, isExpanded: false)
        let expandedGroup = ConversationProcessGroup(messages: secondGroup.messages, lifecycle: .inProgress, isExpanded: true)
        let layout = ConversationLayout(containerWidth: 1_024, horizontalSizeClass: .regular)
        let before = ConversationProcessGroupRow(group: firstGroup, layout: layout, showsDetailedTranscript: false, toggle: {})
        let after = ConversationProcessGroupRow(group: secondGroup, layout: layout, showsDetailedTranscript: false, toggle: {})
        let expanded = ConversationProcessGroupRow(group: expandedGroup, layout: layout, showsDetailedTranscript: false, toggle: {})
        XCTAssertEqual(before, after, "隐藏输出增量不应重绘过程标题")
        XCTAssertNotEqual(before, expanded)
    }

    func testTimelineBuilderDoesNotMergeExplorationAcrossTurns() {
        let base = Date(timeIntervalSince1970: 2_150)
        let first = ConversationMessage(
            stableID: "read-turn-a",
            turnID: "turn-a",
            role: .system,
            kind: .commandSummary,
            content: "命令：cat A.swift",
            createdAt: base,
            sendStatus: .confirmed,
            activityPayload: ConversationActivityPayload(
                category: .runCommand,
                displayTitle: "查看 A.swift",
                status: "completed",
                command: "cat A.swift",
                commandPresentationKind: .exploration
            )
        )
        let second = ConversationMessage(
            stableID: "read-turn-b",
            turnID: "turn-b",
            role: .system,
            kind: .commandSummary,
            content: "命令：cat B.swift",
            createdAt: base.addingTimeInterval(1),
            sendStatus: .confirmed,
            activityPayload: ConversationActivityPayload(
                category: .runCommand,
                displayTitle: "查看 B.swift",
                status: "completed",
                command: "cat B.swift",
                commandPresentationKind: .exploration
            )
        )

        let items = ConversationTimelineItemBuilder.items(from: [first, second])

        XCTAssertEqual(items.count, 2)
        guard case .processGroup(let firstGroup) = items[0],
              case .processGroup(let secondGroup) = items[1]
        else {
            return XCTFail("不同 turn 的探索必须保留各自的时间线身份")
        }
        XCTAssertEqual(firstGroup.turnID, "turn-a")
        XCTAssertEqual(secondGroup.turnID, "turn-b")
        XCTAssertNotEqual(firstGroup.id, secondGroup.id)
    }

    func testTimelineBuilderCompactsResolvedUserInputButKeepsPendingInputVisible() {
        let base = Date(timeIntervalSince1970: 2_180)
        let pending = ConversationMessage(
            stableID: "input-pending",
            turnID: "turn-input",
            role: .system,
            kind: .userInput,
            content: "请选择语音语言",
            createdAt: base,
            sendStatus: .confirmed
        )
        let submitted = ConversationMessage(
            stableID: "input-submitted",
            turnID: "turn-input",
            role: .system,
            kind: .userInput,
            content: "补充信息已提交：固定中文",
            createdAt: base.addingTimeInterval(1),
            sendStatus: .confirmed
        )

        let items = ConversationTimelineItemBuilder.items(from: [pending, submitted])

        XCTAssertEqual(items.count, 2)
        guard case .message(let visiblePending) = items[0] else {
            return XCTFail("等待输入时必须保留可交互卡片")
        }
        XCTAssertEqual(visiblePending.stableID, "input-pending")
        guard case .processGroup(let compactSubmitted) = items[1] else {
            return XCTFail("已提交补充信息应压缩为单行里程碑")
        }
        XCTAssertEqual(compactSubmitted.messages.first?.stableID, "input-submitted")
    }

    func testTimelineRecognizesResolvedHistoryInEitherLanguageWithoutHidingPrompts() {
        for language in [AppLanguage.simplifiedChinese, .english] {
            func input(_ key: String) -> ConversationMessage {
                ConversationMessage(role: .system, kind: .userInput, content: L10n.text(key, language: language))
            }
            XCTAssertEqual(input("ui.additional_information_has_been_submitted").timelineUserInputOutcome, .submitted)
            XCTAssertEqual(input("ui.boot_input_submitted").timelineUserInputOutcome, .submitted)
            XCTAssertEqual(input("ui.additional_information_skipped").timelineUserInputOutcome, .skipped)
            XCTAssertEqual(input("ui.boot_input_skipped").timelineUserInputOutcome, .skipped)
            XCTAssertNil(input("ui.waiting_for_boot_input").timelineUserInputOutcome)
        }
    }

    func testTimelineBuilderKeepsInteractiveMessagesVisibleDuringActiveTurn() {
        let base = Date(timeIntervalSince1970: 2_200)
        let command = ConversationMessage(
            stableID: "cmd-active-interactive",
            turnID: "turn-active-interactive",
            role: .system,
            kind: .commandSummary,
            content: "命令仍在运行",
            createdAt: base,
            sendStatus: .confirmed
        )
        let approval = ConversationMessage(
            stableID: "approval-active-interactive",
            turnID: "turn-active-interactive",
            role: .system,
            kind: .approval,
            content: "需要批准运行命令",
            createdAt: base.addingTimeInterval(1),
            sendStatus: .confirmed
        )
        let assistant = ConversationMessage(
            stableID: "assistant-active-interactive",
            turnID: "turn-active-interactive",
            role: .assistant,
            content: "等待确认",
            createdAt: base.addingTimeInterval(2),
            sendStatus: .sending
        )

        let items = ConversationTimelineItemBuilder.items(from: [command, approval, assistant])

        // 命令、审批和 streaming assistant 都直接可见；审批仍然保留交互卡片。
        XCTAssertEqual(items.count, 3)
        guard case .processGroup(let visibleCommand) = items[0] else {
            return XCTFail("运行中的命令应保持独立活动行")
        }
        XCTAssertEqual(visibleCommand.messages.first?.kind, .commandSummary)
        guard case .message(let visibleApproval) = items[1] else {
            return XCTFail("运行中的审批必须保持可见可操作")
        }
        XCTAssertEqual(visibleApproval.kind, .approval)
        guard case .message(let streamingAssistant) = items[2] else {
            return XCTFail("assistant streaming 内容仍应保留")
        }
        XCTAssertEqual(streamingAssistant.sendStatus, .sending)
    }

    func testTimelineBuilderKeepsActivityAndFailedAssistantVisible() {
        let base = Date(timeIntervalSince1970: 2_500)
        let command = ConversationMessage(
            stableID: "cmd-failed",
            turnID: "turn-failed",
            role: .system,
            kind: .commandSummary,
            content: "命令执行失败",
            createdAt: base,
            sendStatus: .confirmed
        )
        let assistant = ConversationMessage(
            stableID: "assistant-failed",
            turnID: "turn-failed",
            role: .assistant,
            content: "无法完成。",
            createdAt: base.addingTimeInterval(2),
            sendStatus: .failed
        )

        let items = ConversationTimelineItemBuilder.items(from: [command, assistant])

        XCTAssertEqual(items.count, 2)
        guard case .processGroup(let failedCommand) = items[0] else {
            return XCTFail("失败回合的命令仍应保留独立活动行")
        }
        XCTAssertEqual(failedCommand.messages.first?.kind, .commandSummary)
        guard case .message(let failedAssistant) = items[1] else {
            return XCTFail("失败 assistant 必须直接可见")
        }
        XCTAssertEqual(failedAssistant.sendStatus, .failed)
    }

    func testTimelineBuilderKeepsErrorMessagesVisible() {
        let base = Date(timeIntervalSince1970: 3_000)
        let error = ConversationMessage(
            stableID: "error-1",
            role: .system,
            kind: .error,
            content: "运行错误：网络断开",
            createdAt: base,
            sendStatus: .confirmed
        )
        let assistant = ConversationMessage(
            stableID: "assistant-after-error",
            role: .assistant,
            content: "失败原因如上。",
            createdAt: base.addingTimeInterval(3),
            sendStatus: .confirmed
        )

        let items = ConversationTimelineItemBuilder.items(from: [error, assistant])

        XCTAssertEqual(items.count, 2)
        if case .message(let first) = items[0] {
            XCTAssertEqual(first.kind, .error)
        } else {
            XCTFail("错误消息必须直接可见")
        }
    }

    func testAppendSystemPreservesRuntimeTurnMetadata() throws {
        let store = ConversationStore()
        let sessionID = "sess-runtime-metadata"
        let metadata = AgentEventMetadata(
            seq: 9,
            sessionID: sessionID,
            turnID: "turn-runtime",
            itemID: "item-diff",
            messageID: "message-diff",
            clientMessageID: nil,
            revision: 3,
            createdAt: Date(timeIntervalSince1970: 4_000)
        )

        store.appendSystem(
            "文件变更：ConversationView.swift modified",
            sessionID: sessionID,
            kind: .fileChangeSummary,
            metadata: metadata
        )

        let message = try XCTUnwrap(store.messages(for: sessionID).first)
        XCTAssertEqual(message.turnID, "turn-runtime")
        XCTAssertEqual(message.itemID, "item-diff")
        XCTAssertEqual(message.revision, 3)
        XCTAssertEqual(message.createdAt, Date(timeIntervalSince1970: 4_000))
        XCTAssertNil(message.clientMessageID)
    }

    func testSystemRuntimeMetadataDoesNotStealUserClientMessageIndex() throws {
        let store = ConversationStore()
        let sessionID = "sess-client-index"
        let clientMessageID = "client-shared"
        store.appendLocalUser("运行测试", sessionID: sessionID, clientMessageID: clientMessageID, sendStatus: .sending)
        store.appendSystem(
            "文件变更：README.md modified",
            sessionID: sessionID,
            kind: .fileChangeSummary,
            metadata: AgentEventMetadata(
                seq: 11,
                sessionID: sessionID,
                turnID: "turn-client-index",
                itemID: "diff-client-index",
                messageID: nil,
                clientMessageID: clientMessageID,
                revision: 1,
                createdAt: nil
            )
        )

        store.updateSendStatus(clientMessageID: clientMessageID, sessionID: sessionID, status: .confirmed)

        let messages = store.messages(for: sessionID)
        let user = try XCTUnwrap(messages.first)
        let system = try XCTUnwrap(messages.last)
        XCTAssertEqual(user.role, .user)
        XCTAssertEqual(user.sendStatus, .confirmed)
        XCTAssertEqual(system.role, .system)
        XCTAssertNil(system.clientMessageID)
    }

    func testCompletedRuntimeMessageDoesNotStealUserClientMessageIndex() throws {
        let store = ConversationStore()
        let sessionID = "sess-completed-client-index"
        let clientMessageID = "client-completed-shared"
        store.appendLocalUser("运行命令", sessionID: sessionID, clientMessageID: clientMessageID, sendStatus: .sending)
        store.completeMessage(
            AgentMessage(
                id: "tool-completed",
                sessionID: sessionID,
                clientMessageID: clientMessageID,
                turnID: "turn-completed-client-index",
                itemID: "tool-item",
                role: .tool,
                kind: .message,
                content: "go test ./...",
                // 时间戳保持不早于上面的本地回显：本测试只关注 client index 不被抢占，
                // 更早时间戳的 completed 消息如今会按时间线插回前面（有专门的排序测试覆盖）。
                createdAt: Date(),
                revision: 1,
                sendStatus: .confirmed
            ),
            metadata: .empty,
            fallbackSessionID: sessionID
        )

        store.updateSendStatus(clientMessageID: clientMessageID, sessionID: sessionID, status: .confirmed)

        let messages = store.messages(for: sessionID)
        let user = try XCTUnwrap(messages.first)
        let runtime = try XCTUnwrap(messages.last)
        XCTAssertEqual(user.role, .user)
        XCTAssertEqual(user.sendStatus, .confirmed)
        XCTAssertEqual(runtime.role, .system)
        XCTAssertEqual(runtime.kind, .commandSummary)
        XCTAssertNil(runtime.clientMessageID)
    }

    func testCompletedUserEchoBindsLocalMessageToAuthoritativeTurn() throws {
        let store = ConversationStore()
        let sessionID = "sess-user-turn-binding"
        let clientMessageID = "client-user-turn-binding"
        let turnID = "turn-user-turn-binding"
        store.appendLocalUser(
            "继续原请求",
            sessionID: sessionID,
            clientMessageID: clientMessageID,
            sendStatus: .sending,
            turnPayload: CodexAppServerTurnPayload(prompt: "继续原请求")
        )

        store.completeMessage(
            AgentMessage(
                id: "runtime-user-item",
                sessionID: sessionID,
                clientMessageID: clientMessageID,
                turnID: turnID,
                itemID: "runtime-user-item",
                role: .user,
                content: "继续原请求",
                revision: 1
            ),
            metadata: AgentEventMetadata(
                seq: 1,
                sessionID: sessionID,
                turnID: turnID,
                itemID: "runtime-user-item",
                messageID: "runtime-user-item",
                clientMessageID: clientMessageID,
                revision: 1,
                createdAt: Date(timeIntervalSince1970: 10)
            ),
            fallbackSessionID: sessionID
        )

        let user = try XCTUnwrap(store.messages(for: sessionID).first)
        XCTAssertEqual(user.turnID, turnID)
        XCTAssertEqual(user.itemID, "runtime-user-item")
        XCTAssertEqual(user.sendStatus, .confirmed)
        XCTAssertTrue(store.bindTurnID(turnID, clientMessageID: clientMessageID, sessionID: sessionID))
        XCTAssertFalse(store.bindTurnID("other-turn", clientMessageID: clientMessageID, sessionID: sessionID))
        XCTAssertEqual(store.messages(for: sessionID).first?.turnID, turnID)
    }

    func testMessageRenderPlanCacheReusesAppendOnlyStreamingPrefix() {
        let cache = MessageRenderPlanCache(limit: 4)
        var message = ConversationMessage(
            stableID: "assistant:render",
            role: .assistant,
            content: "先解释一下\n```swift\nlet a = 1\n",
            sendStatus: .sending
        )

        let first = cache.plan(for: message)
        XCTAssertTrue(first.blocks.contains { block in
            if case let .codeBlock(language, code) = block.kind {
                return language == "swift" && code.contains("let a = 1")
            }
            return false
        })
        XCTAssertEqual(first.openTailByteOffset, "先解释一下\n".utf8.count)

        message.content += "let b = 2\n```"
        let second = cache.plan(for: message)

        XCTAssertEqual(cache.incrementalReuseCountForTesting, 1)
        XCTAssertEqual(second.messageKey, "assistant:render")
        XCTAssertTrue(second.blocks.contains { block in
            if case let .codeBlock(language, code) = block.kind {
                return language == "swift" && code.contains("let b = 2")
            }
            return false
        })
    }

    func testThemeSwitchDuringStreamingDoesNotRebuildConversationData() throws {
        let suiteName = "ThemeStoreStreamingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let conversationStore = ConversationStore()
        let themeStore = ThemeStore(defaults: defaults)
        let sessionID = "sess_theme_streaming"
        let metadata = AgentEventMetadata(
            seq: 12,
            sessionID: sessionID,
            turnID: "turn_theme",
            itemID: "assistant_theme",
            messageID: "message_theme",
            clientMessageID: nil,
            revision: 1,
            createdAt: nil
        )

        conversationStore.applyAssistantDelta(
            AgentDelta(text: "```swift\nlet theme = \"dark\"\n```", role: .assistant, kind: .message),
            metadata: metadata,
            fallbackSessionID: sessionID
        )
        let beforeMessages = conversationStore.messages(for: sessionID)
        let beforePlan = try XCTUnwrap(beforeMessages.first).renderFingerprint
        let renderPlan = MessageRenderPlanCache(limit: 4).plan(for: try XCTUnwrap(beforeMessages.first))

        themeStore.mode = .dark
        themeStore.preset = .gruvbox
        themeStore.uiFontPreset = .rounded
        themeStore.setFontScale(1.2)

        let afterMessages = conversationStore.messages(for: sessionID)
        XCTAssertEqual(afterMessages.map(\.id), beforeMessages.map(\.id))
        XCTAssertEqual(afterMessages.map(\.stableID), beforeMessages.map(\.stableID))
        XCTAssertEqual(try XCTUnwrap(afterMessages.first).renderFingerprint, beforePlan)
        XCTAssertEqual(conversationStore.lastSeenSeq(for: sessionID), 12)
        XCTAssertEqual(MessageRenderPlanCache(limit: 4).plan(for: try XCTUnwrap(afterMessages.first)).blocks, renderPlan.blocks)
    }

    func testEventReducerActorProducesBatchedStoreMutations() async {
        let reducer = EventReducer()
        let metadata = AgentEventMetadata(
            seq: 44,
            sessionID: "sess_reducer",
            turnID: "turn_reducer",
            itemID: "item_reducer",
            messageID: "message_reducer",
            clientMessageID: nil,
            revision: 2,
            createdAt: nil
        )

        let output = await reducer.reduce(
            .assistantDelta(AgentDelta(text: "后台 reducer 输出 mutation", role: .assistant, kind: .message), metadata),
            fallbackSessionID: "fallback",
            outputIdleClearDelay: 80_000_000
        )

        XCTAssertEqual(output.foregroundUpdates.count, 1)
        XCTAssertEqual(output.activeTurnMutations.count, 1)
        XCTAssertEqual(output.logAppends.count, 0)
        XCTAssertEqual(output.messageMutations.count, 1)
        if case .assistantDelta(let delta, let returnedMetadata, let fallbackSessionID) = output.messageMutations[0] {
            XCTAssertEqual(delta.text, "后台 reducer 输出 mutation")
            XCTAssertEqual(returnedMetadata.seq, 44)
            XCTAssertEqual(fallbackSessionID, "fallback")
        } else {
            XCTFail("Expected assistant delta mutation")
        }
    }

    func testEventReducerOutputBatchesSessionFieldsAndPublishesOnce() throws {
        let store = makeEventReducerTestStore()
        let sessionID = "session_batch_fields"
        var session = makeSession(
            id: sessionID,
            projectID: "project_batch",
            title: "批处理会话",
            status: SessionStatus.waitingForApproval.rawValue,
            source: "codex",
            activeTurnID: "turn_batch"
        )
        let approval = ApprovalSummary(
            id: "approval_batch",
            title: "允许批处理命令",
            kind: "command",
            count: 1
        )
        let input = AgentUserInputRequest(
            id: "input_batch",
            threadID: sessionID,
            turnID: "turn_batch",
            itemID: "item_batch",
            questions: [
                AgentUserInputQuestion(
                    id: "question_batch",
                    header: "范围",
                    question: "选择范围",
                    isOther: false,
                    isSecret: false,
                    options: []
                )
            ]
        )
        session.pendingApproval = approval
        session.pendingUserInput = input
        store.sessions = [session]

        var output = EventReducerOutput()
        output.statusUpdates = [(sessionID, SessionStatus.completed.rawValue)]
        output.activeTurnMutations = [.clear(sessionID, "turn_batch")]
        output.pendingApprovalUpdates = [(sessionID, nil)]
        output.pendingUserInputUpdates = [(sessionID, nil)]

        var publishCount = 0
        let cancellable = store.$sessions.dropFirst().sink { _ in
            publishCount += 1
        }
        store.applyEventReducerOutput(output)
        withExtendedLifetime(cancellable) {}

        let finalSession = try XCTUnwrap(store.sessionsByID[sessionID])
        XCTAssertEqual(publishCount, 1)
        XCTAssertEqual(finalSession.status, SessionStatus.completed.rawValue)
        XCTAssertNil(finalSession.activeTurnID)
        XCTAssertNil(finalSession.pendingApproval)
        XCTAssertNil(finalSession.pendingUserInput)
        XCTAssertEqual(store.sessions.map(\.id), [sessionID])
        XCTAssertEqual(store.sessionIndexByID[sessionID], 0)
    }

    func testEventReducerBatchMakesUpsertVisibleToLaterMutations() throws {
        let store = makeEventReducerTestStore()
        let sessionID = "session_batch_upsert"
        let goal = ThreadGoal(
            threadID: sessionID,
            objective: "完成批处理验证",
            status: .active,
            tokenBudget: 1_000
        )
        let incoming = makeSession(
            id: sessionID,
            projectID: "project_batch",
            title: "新会话",
            status: SessionStatus.history.rawValue,
            source: "codex"
        )

        var output = EventReducerOutput()
        output.upsertSessions = [incoming]
        output.statusUpdates = [(sessionID, SessionStatus.running.rawValue)]
        output.activeTurnMutations = [.set(sessionID, "turn_after_upsert")]
        output.goalUpdates = [(sessionID, goal)]

        var publishCount = 0
        let cancellable = store.$sessions.dropFirst().sink { _ in
            publishCount += 1
        }
        store.applyEventReducerOutput(output)
        withExtendedLifetime(cancellable) {}

        let finalSession = try XCTUnwrap(store.sessionsByID[sessionID])
        XCTAssertEqual(publishCount, 1)
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertEqual(finalSession.status, SessionStatus.running.rawValue)
        XCTAssertEqual(finalSession.activeTurnID, "turn_after_upsert")
        XCTAssertEqual(finalSession.goal, goal)
        XCTAssertEqual(store.sessionIndexByID[sessionID], 0)
    }

    func testEventReducerBatchUsesLastMutationForDuplicateFields() throws {
        let store = makeEventReducerTestStore()
        let sessionID = "session_batch_last_write"
        var session = makeSession(
            id: sessionID,
            projectID: "project_batch",
            title: "覆盖顺序",
            status: SessionStatus.running.rawValue,
            source: "codex",
            activeTurnID: "turn_initial"
        )
        let firstApproval = ApprovalSummary(id: "approval_first", title: "第一次", kind: "command", count: 1)
        let lastApproval = ApprovalSummary(
            id: "approval_last", title: "最后一次", kind: "command", count: 2, owningSessionID: sessionID
        )
        let firstInput = AgentUserInputRequest(
            id: "input_first",
            threadID: sessionID,
            turnID: "turn_initial",
            itemID: "item_first",
            questions: []
        )
        let lastInput = AgentUserInputRequest(
            id: "input_last",
            threadID: sessionID,
            turnID: "turn_initial",
            itemID: "item_last",
            questions: []
        )
        session.pendingApproval = firstApproval
        session.pendingUserInput = firstInput
        store.sessions = [session]

        var output = EventReducerOutput()
        output.statusUpdates = [
            (sessionID, SessionStatus.waitingForApproval.rawValue),
            (sessionID, SessionStatus.waitingForInput.rawValue)
        ]
        output.activeTurnMutations = [
            .set(sessionID, "turn_first"),
            .set(sessionID, "turn_last")
        ]
        output.pendingApprovalUpdates = [(sessionID, firstApproval), (sessionID, lastApproval)]
        output.pendingUserInputUpdates = [(sessionID, firstInput), (sessionID, lastInput)]

        var publishCount = 0
        let cancellable = store.$sessions.dropFirst().sink { _ in
            publishCount += 1
        }
        store.applyEventReducerOutput(output)
        withExtendedLifetime(cancellable) {}

        let finalSession = try XCTUnwrap(store.sessionsByID[sessionID])
        XCTAssertEqual(publishCount, 1)
        XCTAssertEqual(finalSession.status, SessionStatus.waitingForInput.rawValue)
        XCTAssertEqual(finalSession.activeTurnID, "turn_last")
        XCTAssertEqual(finalSession.pendingApproval, lastApproval)
        XCTAssertEqual(finalSession.pendingUserInput, lastInput)
    }

    func testEventReducerBatchNoOpDoesNotPublish() throws {
        let store = makeEventReducerTestStore()
        let sessionID = "session_batch_noop"
        let session = makeSession(
            id: sessionID,
            projectID: "project_batch",
            title: "无变化",
            status: SessionStatus.running.rawValue,
            source: "codex",
            activeTurnID: "turn_noop"
        )
        store.sessions = [session]

        var output = EventReducerOutput()
        output.statusUpdates = [(sessionID, SessionStatus.running.rawValue)]
        output.activeTurnMutations = [
            .clear(sessionID, "turn_noop"),
            .set(sessionID, "turn_noop")
        ]

        var publishCount = 0
        let cancellable = store.$sessions.dropFirst().sink { _ in
            publishCount += 1
        }
        store.applyEventReducerOutput(output)
        withExtendedLifetime(cancellable) {}

        XCTAssertEqual(publishCount, 0)
        XCTAssertEqual(store.sessions, [session])
        XCTAssertEqual(store.sessionsByID[sessionID], session)
        XCTAssertEqual(store.sessionIndexByID[sessionID], 0)
    }

    func testEventReducerBatchDefersNestedCommitToOutermostOutput() throws {
        let store = makeEventReducerTestStore()
        let sessionID = "session_batch_reentrant"
        let session = makeSession(
            id: sessionID,
            projectID: "project_batch",
            title: "同步重入",
            status: SessionStatus.running.rawValue,
            source: "codex"
        )
        let nestedApproval = ApprovalSummary(
            id: "approval_reentrant",
            title: "重入审批",
            kind: "command",
            count: 1,
            owningSessionID: sessionID
        )
        store.sessions = [session]

        var nestedOutput = EventReducerOutput()
        nestedOutput.pendingApprovalUpdates = [(sessionID, nestedApproval)]

        let metadata = AgentEventMetadata(
            seq: 1,
            sessionID: sessionID,
            turnID: "turn_reentrant",
            itemID: "message_reentrant",
            messageID: "message_reentrant",
            clientMessageID: nil,
            revision: 1,
            createdAt: Date()
        )
        var outerOutput = EventReducerOutput()
        outerOutput.statusUpdates = [(sessionID, SessionStatus.waitingForApproval.rawValue)]
        // foregroundActivityBySessionID 是 @Published；订阅者会在外层批次尚未提交时同步重入。
        outerOutput.foregroundUpdates = [(sessionID, .receivingAssistant, nil)]
        outerOutput.messageMutations = [
            .completed(
                AgentMessage(
                    id: "message_reentrant",
                    sessionID: sessionID,
                    turnID: "turn_reentrant",
                    itemID: "message_reentrant",
                    role: .assistant,
                    content: "外层提交后的预览",
                    revision: 1
                ),
                metadata,
                sessionID
            )
        ]

        var publishCount = 0
        let sessionsCancellable = store.$sessions.dropFirst().sink { _ in
            publishCount += 1
        }
        let reentrantCancellable = store.$foregroundActivityBySessionID
            .dropFirst()
            .prefix(1)
            .sink { _ in
                store.applyEventReducerOutput(nestedOutput)
            }

        store.applyEventReducerOutput(outerOutput)
        withExtendedLifetime((sessionsCancellable, reentrantCancellable)) {}

        let finalSession = try XCTUnwrap(store.sessionsByID[sessionID])
        XCTAssertEqual(publishCount, 1)
        XCTAssertEqual(finalSession.status, SessionStatus.waitingForApproval.rawValue)
        XCTAssertEqual(finalSession.pendingApproval, nestedApproval)
        XCTAssertEqual(finalSession.preview, "外层提交后的预览")
        XCTAssertEqual(store.sessions, [finalSession])
        XCTAssertEqual(store.sessionIndexByID[sessionID], 0)
        XCTAssertNil(store.eventReducerSessionMutationBatch)
    }

    func testEventReducerDefersSessionsPublisherReentryUntilCommitCompletes() throws {
        let store = makeEventReducerTestStore()
        let sessionID = "session_batch_publisher_reentrant"
        let session = makeSession(
            id: sessionID,
            projectID: "project_batch",
            title: "发布期间重入",
            status: SessionStatus.running.rawValue,
            source: "codex"
        )
        let nestedApproval = ApprovalSummary(
            id: "approval_publisher_reentrant",
            title: "发布期间审批",
            kind: "command",
            count: 1,
            owningSessionID: sessionID
        )
        store.sessions = [session]

        var nestedOutput = EventReducerOutput()
        nestedOutput.pendingApprovalUpdates = [(sessionID, nestedApproval)]
        var outerOutput = EventReducerOutput()
        outerOutput.statusUpdates = [(sessionID, SessionStatus.waitingForApproval.rawValue)]

        var publishCount = 0
        var publishedApprovalFlags: [Bool] = []
        let cancellable = store.$sessions.dropFirst().sink { publishedSessions in
            publishCount += 1
            publishedApprovalFlags.append(publishedSessions.first?.pendingApproval == nestedApproval)
            if publishCount == 1 {
                // @Published 在 canonical sessions 实际写入前调用这里；内层 output 必须延后，
                // 否则外层 setter 返回时会把它覆盖。
                store.applyEventReducerOutput(nestedOutput)
            }
        }

        store.applyEventReducerOutput(outerOutput)
        withExtendedLifetime(cancellable) {}

        let finalSession = try XCTUnwrap(store.sessionsByID[sessionID])
        XCTAssertEqual(publishCount, 2)
        XCTAssertEqual(publishedApprovalFlags, [false, true])
        XCTAssertEqual(finalSession.status, SessionStatus.waitingForApproval.rawValue)
        XCTAssertEqual(finalSession.pendingApproval, nestedApproval)
        XCTAssertEqual(store.sessions, [finalSession])
        XCTAssertEqual(store.sessionIndexByID[sessionID], 0)
        XCTAssertNil(store.eventReducerSessionMutationBatch)
        XCTAssertFalse(store.isPublishingEventReducerSessions)
        XCTAssertTrue(store.deferredEventReducerOutputs.isEmpty)
        XCTAssertFalse(store.isDrainingDeferredEventReducerOutputs)
    }

    private func makeEventReducerTestStore() -> SessionStore {
        SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
    }

    func testTurnCompletedNotificationPreservesFailedAndInterruptedLifecycle() async throws {
        for (wireStatus, expectedLifecycle, expectedSessionStatus) in [
            ("failed", ConversationTurnLifecycle.failed, SessionStatus.failed.rawValue),
            ("interrupted", ConversationTurnLifecycle.interrupted, SessionStatus.completed.rawValue)
        ] {
            var projector = CodexAppServerEventProjector()
            let notification = try decodeAppServerNotification(
                #"{"method":"turn/completed","params":{"threadId":"thr_terminal","turn":{"id":"turn_terminal","status":"STATUS"}}}"#
                    .replacingOccurrences(of: "STATUS", with: wireStatus)
            )
            let event = try XCTUnwrap(projector.project(notification))
            guard case .turnCompleted(let metadata) = event else {
                return XCTFail("Expected turnCompleted")
            }
            XCTAssertEqual(metadata.turnLifecycle, expectedLifecycle)

            let output = await EventReducer().reduce(
                event,
                fallbackSessionID: "fallback",
                outputIdleClearDelay: 0
            )
            XCTAssertEqual(output.statusUpdates.first?.1, expectedSessionStatus)
            let lifecycle = output.messageMutations.compactMap { mutation -> ConversationTurnLifecycle? in
                guard case .turnLifecycle(let lifecycle, _, _) = mutation else { return nil }
                return lifecycle
            }.first
            XCTAssertEqual(lifecycle, expectedLifecycle)
        }
    }

    func testEventReducerReportsEachUnsupportedEventTypeOnlyOnce() async {
        let reducer = EventReducer()

        let first = await reducer.reduce(
            .unknown("future/progress"),
            fallbackSessionID: "session",
            outputIdleClearDelay: 0
        )
        let duplicate = await reducer.reduce(
            .unknown("future/progress"),
            fallbackSessionID: "session",
            outputIdleClearDelay: 0
        )
        let nextType = await reducer.reduce(
            .unknown("future/status"),
            fallbackSessionID: "session",
            outputIdleClearDelay: 0
        )

        XCTAssertEqual(first.logAppends.count, 1)
        XCTAssertTrue(first.logAppends[0].text.contains("已忽略暂不支持的事件：future/progress"))
        XCTAssertTrue(duplicate.logAppends.isEmpty)
        XCTAssertEqual(nextType.logAppends.count, 1)
    }

    func testEventReducerRoutesRuntimeErrorToOwningSessionAndMarksFailed() async throws {
        let reducer = EventReducer()
        let metadata = AgentEventMetadata(
            seq: 45,
            sessionID: "claude_thread",
            turnID: "claude_turn",
            itemID: nil,
            messageID: nil,
            clientMessageID: nil,
            revision: nil,
            createdAt: nil
        )

        let output = await reducer.reduce(
            .error(
                AgentErrorPayload(message: "Invalid authentication credentials", code: "authentication_failed", retryable: false),
                metadata
            ),
            fallbackSessionID: "wrong_fallback",
            outputIdleClearDelay: 80_000_000
        )

        XCTAssertEqual(output.statusUpdates.first?.0, "claude_thread")
        XCTAssertEqual(output.statusUpdates.first?.1, SessionStatus.failed.rawValue)
        XCTAssertEqual(output.foregroundClears, ["claude_thread"])
        XCTAssertEqual(output.errorMessage, "Invalid authentication credentials")
        if case .completed(let message, _, _) = try XCTUnwrap(output.messageMutations.first) {
            XCTAssertEqual(message.sessionID, "claude_thread")
            XCTAssertEqual(message.kind, .error)
            XCTAssertTrue(message.content.contains("Invalid authentication credentials"))
        } else {
            XCTFail("Expected runtime error system message")
        }
    }

    func testEventReducerPresentsWarningWithoutErrorSemantics() async throws {
        let metadata = AgentEventMetadata(
            seq: 44,
            sessionID: "codex_thread",
            turnID: nil,
            itemID: nil,
            messageID: nil,
            clientMessageID: nil,
            revision: nil,
            createdAt: nil
        )

        let output = await EventReducer().reduce(
            .warning(AgentErrorPayload(message: "deprecated option", code: "warning", retryable: false), metadata),
            fallbackSessionID: "codex_thread",
            outputIdleClearDelay: 0
        )

        XCTAssertTrue(output.statusUpdates.isEmpty)
        if case .system(let text, let sessionID, let kind, _) = try XCTUnwrap(output.messageMutations.first) {
            XCTAssertEqual(sessionID, "codex_thread")
            XCTAssertEqual(kind, .warning)
            XCTAssertEqual(text, "deprecated option")
        } else {
            XCTFail("Expected runtime warning system message")
        }
    }

    func testEventReducerKeepsInternalSkillBudgetWarningOutOfConversation() async throws {
        let metadata = AgentEventMetadata(
            seq: 45,
            sessionID: "codex_thread",
            turnID: nil,
            itemID: nil,
            messageID: nil,
            clientMessageID: nil,
            revision: nil,
            createdAt: nil
        )
        let warning = "Skill descriptions were shortened to fit the 2% skills context budget. Codex can still see every skill."

        let output = await EventReducer().reduce(
            .warning(AgentErrorPayload(message: warning, code: "warning", retryable: false), metadata),
            fallbackSessionID: "codex_thread",
            outputIdleClearDelay: 0
        )

        XCTAssertTrue(output.messageMutations.isEmpty)
        XCTAssertEqual(output.logAppends.count, 1)
        XCTAssertTrue(output.logAppends[0].text.contains(warning))
    }

    func testEventReducerPresentsClaudeAuthenticationFailureAsRecoverableChineseNotice() async throws {
        let reducer = EventReducer()
        let metadata = AgentEventMetadata(
            seq: 46,
            sessionID: "claude_thread",
            turnID: "claude_turn",
            itemID: nil,
            messageID: nil,
            clientMessageID: nil,
            revision: nil,
            createdAt: Date(timeIntervalSince1970: 100)
        )
        let rawError = "Failed to authenticate: OAuth session expired and could not be refreshed"

        let output = await reducer.reduce(
            .error(
                AgentErrorPayload(
                    message: rawError,
                    code: ClaudeAuthenticationRecovery.errorCode,
                    retryable: false
                ),
                metadata
            ),
            fallbackSessionID: "wrong_fallback",
            outputIdleClearDelay: 80_000_000
        )

        XCTAssertEqual(output.errorMessage, ClaudeAuthenticationRecovery.title)
        XCTAssertTrue(output.logAppends.contains { $0.text.contains(rawError) })
        guard case .completed(let message, _, _) = try XCTUnwrap(output.messageMutations.first) else {
            return XCTFail("Expected structured authentication recovery message")
        }
        XCTAssertEqual(message.role, .system)
        XCTAssertEqual(message.kind, .error)
        XCTAssertEqual(message.content, ClaudeAuthenticationRecovery.recoveryMessage)
        XCTAssertTrue(message.activityPayload?.isClaudeAuthenticationRecovery == true)
        XCTAssertFalse(message.content.contains(rawError))
    }

    func testClaudeAuthenticationRecoveryUsesTerminalLoginCommand() {
        XCTAssertEqual(ClaudeAuthenticationRecovery.loginCommand, "claude auth login")
    }

    func testLargeDiffPanelItemsDeduplicateAndCollapseTail() throws {
        let fileChangePrefix = L10n.text("ui.file_changes_766e4292")
        let old = ConversationMessage(
            role: .system,
            kind: .fileChangeSummary,
            content: "\(fileChangePrefix)Sources/App.swift modified\n旧 diff",
            createdAt: Date(timeIntervalSince1970: 10)
        )
        let longBody = String(repeating: "+ changed line\n", count: 180) + "tail-marker"
        let latest = ConversationMessage(
            role: .system,
            kind: .fileChangeSummary,
            content: "\(fileChangePrefix)Sources/App.swift modified\n\(longBody)",
            createdAt: Date(timeIntervalSince1970: 20)
        )
        let other = ConversationMessage(
            role: .system,
            kind: .fileChangeSummary,
            content: "\(fileChangePrefix)Sources/Other.swift added\nsmall diff",
            createdAt: Date(timeIntervalSince1970: 15)
        )

        let items = DiffPanelItem.items(from: [old, latest, other])
        let appItem = try XCTUnwrap(items.first { $0.fileKey == "Sources/App.swift" })

        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(appItem.count, 2)
        XCTAssertEqual(appItem.title, L10n.plural("ui.files_changed_count", count: 2))
        XCTAssertTrue(appItem.wasCollapsed)
        XCTAssertLessThanOrEqual(appItem.latestContent.count, 1_200)
        XCTAssertTrue(appItem.latestContent.hasSuffix("tail-marker"))
        XCTAssertTrue(
            appItem.displaySubtitle.contains(
                L10n.text("ui.long_diffs_have_been_collapsed_showing_only_the")
            )
        )
    }

    func testComposerStateRapidTypingDoesNotPublishGlobalStores() {
        let conversationStore = ConversationStore()
        let logStore = LogStore()
        var conversationPublishCount = 0
        var logPublishCount = 0
        let conversationCancellable = conversationStore.objectWillChange.sink {
            conversationPublishCount += 1
        }
        let logCancellable = logStore.objectWillChange.sink {
            logPublishCount += 1
        }

        var composerState = ComposerState()
        for _ in 0..<500 {
            composerState.draft.append("字")
        }

        XCTAssertEqual(composerState.draft.count, 500)
        XCTAssertTrue(composerState.canSubmit(isLoading: false))
        XCTAssertEqual(conversationPublishCount, 0)
        XCTAssertEqual(logPublishCount, 0)
        withExtendedLifetime((conversationCancellable, logCancellable)) {}
    }

    func testComposerStateInsertsPluginMentionWithoutUsingFileMentionPayload() {
        var composerState = ComposerState()

        composerState.insertPluginMention("  GitHub  ")
        XCTAssertEqual(composerState.draft, "@GitHub ")
        XCTAssertTrue(composerState.attachments.isEmpty)

        composerState.draft += "检查这个 PR"
        composerState.insertPluginMention("Linear")
        XCTAssertEqual(composerState.draft, "@GitHub 检查这个 PR @Linear ")
        XCTAssertTrue(composerState.attachments.isEmpty)
    }

    func testComposerStateTracksSubmitEligibilityWithoutTrimmingDraft() {
        var composerState = ComposerState()

        composerState.draft = " \n\t "
        XCTAssertFalse(composerState.canSubmit(isLoading: false))

        composerState.draft = " \n\t 执行一次诊断"
        XCTAssertTrue(composerState.canSubmit(isLoading: false))
        XCTAssertFalse(composerState.canSubmit(isLoading: true))

        _ = composerState.takeDraftForSubmit(isLoading: false)
        XCTAssertEqual(composerState.draft, "")
        XCTAssertFalse(composerState.canSubmit(isLoading: false))

        composerState.restore("继续检查输入卡顿")
        XCTAssertTrue(composerState.canSubmit(isLoading: false))
    }

    func testComposerStateBuildsStructuredPayloadAndRestoresAttachments() throws {
        var composerState = ComposerState()
        composerState.draft = "看下这张图"
        composerState.addAttachment(.image(url: "data:image/png;base64,AA==", detail: .high))
        composerState.addAttachment(.mention(name: "README", path: "/tmp/project/README.md"))
        composerState.turnOptions.model = "gpt-5-codex"
        composerState.turnOptions.reasoningEffort = .high

        let submitted = try XCTUnwrap(composerState.takeDraftForSubmit(isLoading: false))

        XCTAssertTrue(composerState.draft.isEmpty)
        XCTAssertTrue(composerState.attachments.isEmpty)
        XCTAssertEqual(submitted.payload.textPrompt, "看下这张图")
        XCTAssertEqual(submitted.payload.input.count, 3)
        XCTAssertEqual(submitted.payload.options.model, "gpt-5-codex")
        XCTAssertEqual(submitted.payload.options.reasoningEffort, .high)

        composerState.restore(submitted)
        XCTAssertEqual(composerState.draft, "看下这张图")
        XCTAssertEqual(composerState.attachments.count, 2)
        XCTAssertTrue(composerState.canSubmit(isLoading: false))
    }

    func testComposerPermissionModeAppliesSafePresets() {
        var composerState = ComposerState()

        composerState.applyPermissionMode(.readOnly)
        XCTAssertEqual(composerState.permissionMode, .readOnly)
        XCTAssertEqual(composerState.turnOptions.approvalPolicy, .onRequest)
        XCTAssertEqual(composerState.turnOptions.approvalsReviewer, "user")
        XCTAssertEqual(composerState.turnOptions.sandboxMode, .readOnly)
        XCTAssertFalse(composerState.turnOptions.networkAccess)

        composerState.applyPermissionMode(.autoApprove)
        XCTAssertEqual(composerState.permissionMode, .autoApprove)
        XCTAssertEqual(composerState.turnOptions.approvalPolicy, .onRequest)
        XCTAssertEqual(composerState.turnOptions.approvalsReviewer, "auto_review")
        XCTAssertEqual(composerState.turnOptions.sandboxMode, .workspaceWrite)
        XCTAssertFalse(composerState.turnOptions.networkAccess)

        composerState.applyPermissionMode(.requestApproval)
        XCTAssertEqual(composerState.permissionMode, .requestApproval)
        XCTAssertEqual(composerState.turnOptions.approvalPolicy, .onRequest)
        XCTAssertEqual(composerState.turnOptions.approvalsReviewer, "user")
        XCTAssertEqual(composerState.turnOptions.sandboxMode, .workspaceWrite)

        composerState.applyPermissionMode(.fullAccess)
        XCTAssertEqual(composerState.permissionMode, .fullAccess)
        XCTAssertEqual(composerState.turnOptions.approvalPolicy, .never)
        XCTAssertEqual(composerState.turnOptions.approvalsReviewer, "user")
        XCTAssertEqual(composerState.turnOptions.sandboxMode, .dangerFullAccess)
        XCTAssertFalse(composerState.turnOptions.networkAccess)
    }

    func testComposerPermissionMenuLabelDistinguishesCurrentAndNextTurn() {
        XCTAssertEqual(
            ComposerPermissionMenuLabel.resolve(
                preservesThreadSettings: true,
                selectedMode: .fullAccess,
                selectedProfileID: "stale-profile",
                activeProfileID: nil
            ),
            .inherited
        )
        XCTAssertEqual(
            ComposerPermissionMenuLabel.resolve(
                preservesThreadSettings: true,
                selectedMode: .fullAccess,
                selectedProfileID: nil,
                activeProfileID: ":read-only"
            ),
            .sessionProfile(":read-only")
        )
        XCTAssertEqual(
            ComposerPermissionMenuLabel.resolve(
                preservesThreadSettings: false,
                selectedMode: .readOnly,
                selectedProfileID: nil,
                activeProfileID: ":workspace"
            ),
            .nextMode(.readOnly)
        )
        XCTAssertEqual(
            ComposerPermissionMenuLabel.resolve(
                preservesThreadSettings: false,
                selectedMode: .requestApproval,
                selectedProfileID: "team-profile",
                activeProfileID: ":workspace"
            ),
            .nextProfile("team-profile")
        )
    }

    func testBuiltInPermissionProfilesCollapseIntoUserModes() {
        XCTAssertEqual(ComposerPermissionMode(builtInPermissionProfileID: ":read-only"), .readOnly)
        XCTAssertEqual(ComposerPermissionMode(builtInPermissionProfileID: ":workspace"), .requestApproval)
        XCTAssertEqual(ComposerPermissionMode(builtInPermissionProfileID: ":danger-full-access"), .fullAccess)
        XCTAssertNil(ComposerPermissionMode(builtInPermissionProfileID: "team-profile"))
        XCTAssertEqual(CodexAppServerApprovalPolicy.forPermissionProfileID(":danger-full-access"), .never)
        XCTAssertEqual(CodexAppServerApprovalPolicy.forPermissionProfileID(":workspace"), .onRequest)
    }

    func testUnavailableCustomPermissionProfileFallsBackWithoutEscalation() {
        var state = ComposerState()
        state.updateTurnOptions { options in
            options.preservesThreadPermissionSettings = false
            options.permissionProfileID = "team-profile"
            options.approvalPolicy = .onRequest
            options.approvalsReviewer = "user"
            options.sandboxMode = .dangerFullAccess
        }

        state.resetUnavailablePermissionProfile()

        XCTAssertNil(state.turnOptions.permissionProfileID)
        XCTAssertFalse(state.turnOptions.preservesThreadPermissionSettings)
        XCTAssertEqual(state.turnOptions.approvalPolicy, .onRequest)
        XCTAssertEqual(state.turnOptions.approvalsReviewer, "user")
        XCTAssertEqual(state.turnOptions.sandboxMode, .workspaceWrite)
        XCTAssertFalse(state.turnOptions.networkAccess)
    }

    func testComposerPermissionSelectionCacheKeepsExistingThreadPreservationUntilExplicitOverride() throws {
        var state = ComposerState()
        state.preserveThreadPermissionSettings()
        XCTAssertTrue(state.turnOptions.preservesThreadPermissionSettings)

        let sessionScope = ComposerDraftScopeKey.session("thread-1")
        var cache = ComposerPermissionSelectionCache()
        cache.save(state.permissionSelectionSnapshot(), for: sessionScope)

        state.applyPermissionMode(.readOnly)
        XCTAssertFalse(state.turnOptions.preservesThreadPermissionSettings)
        state.restorePermissionSelectionSnapshot(try XCTUnwrap(cache.snapshot(for: sessionScope)))
        XCTAssertTrue(state.turnOptions.preservesThreadPermissionSettings)
        XCTAssertNil(state.turnOptions.permissionProfileID)

        state.applyPermissionMode(.fullAccess)
        XCTAssertFalse(state.turnOptions.preservesThreadPermissionSettings)
        XCTAssertEqual(state.turnOptions.sandboxMode, .dangerFullAccess)
    }

    func testComposerPermissionSelectionCachePreservesPendingNewTurnBoundary() throws {
        var state = ComposerState()
        state.applyPermissionMode(.fullAccess)
        state.markPermissionSelectionRequiresNewTurn()

        let sessionScope = ComposerDraftScopeKey.session("thread-1")
        var cache = ComposerPermissionSelectionCache()
        cache.save(state.permissionSelectionSnapshot(), for: sessionScope)

        state.preserveThreadPermissionSettings()
        XCTAssertFalse(state.permissionSelectionRequiresNewTurn)
        state.restorePermissionSelectionSnapshot(try XCTUnwrap(cache.snapshot(for: sessionScope)))

        XCTAssertTrue(state.permissionSelectionRequiresNewTurn)
        XCTAssertEqual(state.permissionMode, .fullAccess)
    }

    func testComposerCanInitializeWithGlobalDefaultPermissionMode() {
        let composerState = ComposerState(defaultPermissionMode: .requestApproval)

        XCTAssertEqual(composerState.permissionMode, .requestApproval)
        XCTAssertEqual(composerState.turnOptions.approvalPolicy, .onRequest)
        XCTAssertEqual(composerState.turnOptions.approvalsReviewer, "user")
        XCTAssertEqual(composerState.turnOptions.sandboxMode, .workspaceWrite)
        XCTAssertFalse(composerState.turnOptions.networkAccess)
        XCTAssertEqual(ComposerPermissionMode.stored("missing"), .fullAccess)
    }

    func testComposerDefaultsToFullAccessWithoutApproval() {
        let composerState = ComposerState()

        XCTAssertNil(composerState.turnOptions.model)
        XCTAssertEqual(composerState.turnOptions.reasoningEffort, .medium)
        XCTAssertEqual(composerState.permissionMode, .fullAccess)
        XCTAssertEqual(composerState.turnOptions.approvalPolicy, .never)
        XCTAssertEqual(composerState.turnOptions.approvalsReviewer, "user")
        XCTAssertEqual(composerState.turnOptions.sandboxMode, .dangerFullAccess)
        XCTAssertFalse(composerState.turnOptions.networkAccess)
    }

    func testComposerStateResetsTransientSendModeForSessionSwitch() {
        var composerState = ComposerState()

        composerState.toggleGoalMode()
        XCTAssertTrue(composerState.isGoalModeSelected)
        composerState.resetTransientSendMode()
        XCTAssertFalse(composerState.isGoalModeSelected)
        XCTAssertEqual(composerState.sendMode, .standard)

        composerState.togglePlanMode()
        XCTAssertTrue(composerState.isPlanModeSelected)
        composerState.resetTransientSendMode()
        XCTAssertFalse(composerState.isPlanModeSelected)
        XCTAssertEqual(composerState.sendMode, .standard)
    }

    func testSessionStoreRetainsComposerSendModeAcrossComposerRecreation() {
        let sessionStore = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore()
        )
        let scope = ComposerDraftScopeKey.session("thread-a")
        sessionStore.saveComposerSendMode(.goal, for: scope)

        // 模拟横屏令 ComposerView 重建：新 ComposerState 从同一个 SessionStore 恢复。
        var recreatedComposer = ComposerState()
        let restoredMode = sessionStore.composerSendModeForScopeActivation(
            previousScope: .none,
            nextScope: scope,
            currentMode: .standard,
            isOptimisticSessionHandoff: false
        )
        recreatedComposer.setSendMode(restoredMode)

        XCTAssertTrue(recreatedComposer.isGoalModeSelected, "横竖屏导致 View 重建时应恢复同一会话的目标模式")
    }

    func testComposerSendModeResetsForRealScopeSwitch() {
        let previousScope = ComposerDraftScopeKey.session("thread-a")
        let nextScope = ComposerDraftScopeKey.session("thread-b")
        var cache = ComposerSendModeCache()
        cache.save(.plan, for: previousScope)

        let restoredMode = cache.modeForScopeActivation(
            previousScope: previousScope,
            nextScope: nextScope,
            currentMode: .plan,
            isOptimisticSessionHandoff: false
        )

        XCTAssertEqual(restoredMode, .standard, "真正切换会话时不能带入上一会话的计划模式")
    }

    func testComposerSendModeSurvivesOptimisticSessionIDHandoff() {
        var cache = ComposerSendModeCache()
        cache.save(.plan, for: .session("local:thread-a"))

        let restoredMode = cache.modeForScopeActivation(
            previousScope: .session("local:thread-a"),
            nextScope: .session("thread-a"),
            currentMode: .plan,
            isOptimisticSessionHandoff: true
        )

        XCTAssertEqual(restoredMode, .plan)
    }

    func testComposerStateOptionUpdatePreservesDraftAndSendMode() {
        var composerState = ComposerState()
        composerState.draft = "切换选项后继续输入"
        composerState.setSendMode(.goal)

        composerState.updateTurnOptions { options in
            options.runtimeProvider = "codex"
            options.model = "gpt-5.6-sol"
            options.modelProvider = "openai"
            options.reasoningEffort = .high
        }

        XCTAssertEqual(composerState.turnOptions.runtimeProvider, "codex")
        XCTAssertEqual(composerState.turnOptions.model, "gpt-5.6-sol")
        XCTAssertEqual(composerState.turnOptions.modelProvider, "openai")
        XCTAssertEqual(composerState.turnOptions.reasoningEffort, .high)
        XCTAssertEqual(composerState.draft, "切换选项后继续输入")
        XCTAssertTrue(composerState.isGoalModeSelected)
    }

    func testComposerModelSelectionCacheRestoresEachSessionIndependently() throws {
        let codexScope = ComposerDraftScopeKey.session("thread-codex")
        let claudeScope = ComposerDraftScopeKey.session("thread-claude")
        var cache = ComposerModelSelectionCache()
        var codexOptions = CodexAppServerTurnOptions.default
        codexOptions.model = "gpt-5.6-sol"
        codexOptions.modelProvider = "openai"
        codexOptions.reasoningEffort = .xhigh
        var claudeOptions = CodexAppServerTurnOptions.default
        claudeOptions.runtimeProvider = "claude"
        claudeOptions.model = "claude-opus-5"
        claudeOptions.modelProvider = "anthropic"
        claudeOptions.reasoningEffort = .high

        cache.save(ComposerModelSelectionSnapshot(options: codexOptions), for: codexScope)
        cache.save(ComposerModelSelectionSnapshot(options: claudeOptions), for: claudeScope)

        var recreatedComposer = ComposerState()
        recreatedComposer.restoreModelSelectionSnapshot(
            try XCTUnwrap(cache.snapshot(for: claudeScope))
        )
        XCTAssertEqual(recreatedComposer.turnOptions.runtimeProvider, "claude")
        XCTAssertEqual(recreatedComposer.turnOptions.model, "claude-opus-5")
        XCTAssertEqual(recreatedComposer.turnOptions.reasoningEffort, .high)

        recreatedComposer.restoreModelSelectionSnapshot(
            try XCTUnwrap(cache.snapshot(for: codexScope))
        )
        XCTAssertEqual(recreatedComposer.turnOptions.runtimeProvider, codexOptions.runtimeProvider)
        XCTAssertEqual(recreatedComposer.turnOptions.model, "gpt-5.6-sol")
        XCTAssertEqual(recreatedComposer.turnOptions.reasoningEffort, .xhigh)
    }

    func testComposerModelSelectionCacheKeepsExplicitDefaultWhenDraftIsEmpty() throws {
        let scope = ComposerDraftScopeKey.session("thread-server-default")
        var cache = ComposerModelSelectionCache()
        var options = CodexAppServerTurnOptions.default
        options.model = nil
        options.modelProvider = nil
        options.reasoningEffort = .high
        options.serviceTier = "priority"

        cache.save(ComposerModelSelectionSnapshot(options: options), for: scope)

        let restored = try XCTUnwrap(cache.snapshot(for: scope))
        XCTAssertNil(restored.model, "显式选择服务端默认模型时必须保留 nil 语义")
        XCTAssertEqual(restored.reasoningEffort, .high)
        XCTAssertEqual(restored.serviceTier, "priority")
    }

    func testCodexFollowsDefaultWithoutPinningOfflineModel() throws {
        let suiteName = "DefaultModelPreferencesInitialTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var options = CodexAppServerTurnOptions.default
        DefaultModelPreferences.applyDefault(
            for: "codex",
            allOptions: [],
            defaults: defaults,
            to: &options
        )

        XCTAssertNil(options.model)
        XCTAssertNil(options.modelProvider)
        XCTAssertEqual(options.reasoningEffort, .medium)
        XCTAssertEqual(CodexAppServerModelOption.builtInFallback.filter(\.isDefault).map(\.model), ["gpt-6-astra"])
        XCTAssertEqual(CodexAppServerModelOption.builtInFallback.first?.defaultReasoningEffort, "medium")
        XCTAssertNil(DefaultModelPreferences.storedModelOptionID(for: "codex", in: defaults))
        XCTAssertNil(DefaultModelPreferences.storedReasoningEffort(for: "codex", in: defaults))
    }

    func testDefaultModelPreferencesKeepCodexAndClaudeIndependent() throws {
        let suiteName = "DefaultModelPreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let options = CodexAppServerModelOption.builtInFallback
            + CodexAppServerModelOption.builtInClaudeFallback
        let luna = try XCTUnwrap(
            options.first { $0.model == "gpt-6-luna" }
        )
        let opus = try XCTUnwrap(
            options.first { $0.model == "opus" }
        )
        defaults.set(luna.id, forKey: DefaultModelPreferences.codexModelOptionIDKey)
        defaults.set(CodexAppServerReasoningEffort.max.rawValue, forKey: DefaultModelPreferences.codexReasoningEffortKey)
        defaults.set(opus.id, forKey: DefaultModelPreferences.claudeModelOptionIDKey)
        defaults.set(CodexAppServerReasoningEffort.xhigh.rawValue, forKey: DefaultModelPreferences.claudeReasoningEffortKey)

        let codex = try XCTUnwrap(
            DefaultModelPreferences.resolvedSelection(
                for: DefaultModelRuntime.codex.rawValue,
                allOptions: options,
                defaults: defaults
            )
        )
        let claude = try XCTUnwrap(
            DefaultModelPreferences.resolvedSelection(
                for: DefaultModelRuntime.claude.rawValue,
                allOptions: options,
                defaults: defaults
            )
        )

        XCTAssertEqual(codex.option.model, "gpt-6-luna")
        XCTAssertEqual(codex.effort, .max)
        XCTAssertEqual(claude.option.model, "opus")
        XCTAssertEqual(claude.effort, .xhigh)

        var codexTurnOptions = CodexAppServerTurnOptions.default
        DefaultModelPreferences.applyDefault(
            for: DefaultModelRuntime.codex.rawValue,
            allOptions: options,
            defaults: defaults,
            to: &codexTurnOptions
        )
        XCTAssertEqual(codexTurnOptions.model, "gpt-6-luna")
        XCTAssertEqual(codexTurnOptions.reasoningEffort, .max)
        XCTAssertNil(codexTurnOptions.runtimeProvider)

        var claudeTurnOptions = CodexAppServerTurnOptions.default
        DefaultModelPreferences.applyDefault(
            for: DefaultModelRuntime.claude.rawValue,
            allOptions: options,
            defaults: defaults,
            to: &claudeTurnOptions
        )
        XCTAssertEqual(claudeTurnOptions.model, "opus")
        XCTAssertEqual(claudeTurnOptions.modelProvider, "anthropic")
        XCTAssertEqual(claudeTurnOptions.reasoningEffort, .xhigh)
        XCTAssertEqual(claudeTurnOptions.runtimeProvider, "claude")
    }

    func testDefaultModelPreferencesFallBackWhenStoredSelectionIsUnavailable() throws {
        let suiteName = "DefaultModelPreferencesFallbackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("removed-model", forKey: DefaultModelPreferences.codexModelOptionIDKey)
        defaults.set(CodexAppServerReasoningEffort.ultra.rawValue, forKey: DefaultModelPreferences.codexReasoningEffortKey)

        let luna = try XCTUnwrap(
            CodexAppServerModelOption.builtInFallback.first { $0.model == "gpt-6-luna" }
        )
        let selection = try XCTUnwrap(
            DefaultModelPreferences.resolvedSelection(
                for: DefaultModelRuntime.codex.rawValue,
                allOptions: [luna],
                defaults: defaults
            )
        )

        XCTAssertEqual(selection.option.model, "gpt-6-luna")
        XCTAssertEqual(selection.effort, .medium)

        var turnOptions = CodexAppServerTurnOptions.default
        DefaultModelPreferences.applyDefault(
            for: DefaultModelRuntime.codex.rawValue,
            allOptions: [luna],
            defaults: defaults,
            to: &turnOptions
        )
        XCTAssertNil(turnOptions.model, "失效的固定项应回到动态跟随，不把临时默认型号固定到草稿")
        XCTAssertEqual(turnOptions.reasoningEffort, .medium)
    }

    func testComposerDraftCacheKeepsDraftsScopedToSessionOrNewProject() {
        let sessionScope = ComposerDraftScopeKey.current(selectedSessionID: "thread-a", selectedProjectID: "project-1")
        let newProjectScope = ComposerDraftScopeKey.current(selectedSessionID: nil, selectedProjectID: "project-1")
        var cache = ComposerDraftCache()
        let sessionDraft = ComposerDraftSnapshot(
            text: "只属于 thread-a 的草稿",
            attachments: [.mention(name: "README", path: "/repo/README.md")],
            voiceDraftNeedsReview: false
        )
        let projectDraft = ComposerDraftSnapshot(
            text: "项目新会话草稿",
            attachments: [],
            voiceDraftNeedsReview: true
        )

        cache.save(sessionDraft, for: sessionScope)
        cache.save(projectDraft, for: newProjectScope)

        XCTAssertEqual(cache.snapshot(for: sessionScope), sessionDraft)
        XCTAssertEqual(cache.snapshot(for: newProjectScope), projectDraft)
        XCTAssertEqual(
            cache.snapshot(for: .session("thread-b")),
            .empty,
            "切到其他会话时不能复用上一个输入框里的草稿"
        )

        cache.save(.empty, for: sessionScope)
        XCTAssertEqual(cache.snapshot(for: sessionScope), .empty)
    }

    func testComposerDraftCacheEvictsOldImageDraftsByByteBudget() {
        var cache = ComposerDraftCache()
        let largeDataURL = "data:image/jpeg;base64," + String(repeating: "A", count: 8 * 1_024 * 1_024)

        for index in 0..<5 {
            cache.save(
                ComposerDraftSnapshot(
                    text: "草稿 \(index)",
                    attachments: [.image(url: largeDataURL, detail: .auto)],
                    voiceDraftNeedsReview: false
                ),
                for: .session("large-draft-\(index)")
            )
        }

        XCTAssertEqual(cache.snapshot(for: .session("large-draft-0")), .empty)
        XCTAssertFalse(cache.snapshot(for: .session("large-draft-4")).isEmpty)
    }

    func testConversationStoreEvictsOldSessionsByRetainedByteBudget() {
        let store = ConversationStore()
        let largeDataURL = "data:image/jpeg;base64," + String(repeating: "A", count: 18 * 1_024 * 1_024)
        let payload = CodexAppServerTurnPayload(input: [.image(url: largeDataURL, detail: .auto)])

        for index in 0..<4 {
            store.appendLocalUser(
                "图片 \(index)",
                sessionID: "large-session-\(index)",
                clientMessageID: "large-client-\(index)",
                turnPayload: payload
            )
        }

        XCTAssertTrue(store.messages(for: "large-session-0").isEmpty)
        XCTAssertFalse(store.messages(for: "large-session-3").isEmpty)
        XCTAssertLessThanOrEqual(store.messagesBySessionID.count, 3)
    }

    func testStreamingAssistantDeltaUpdatesRetainedBytesWithoutRescanningConversation() {
        let store = ConversationStore()
        let metadata = AgentEventMetadata(
            seq: nil,
            sessionID: "stream-byte-session",
            turnID: "stream-byte-turn",
            itemID: "stream-byte-item",
            messageID: "stream-byte-message",
            clientMessageID: nil,
            revision: nil,
            createdAt: Date()
        )

        store.applyAssistantDelta(
            AgentDelta(text: "第一段", role: .assistant, kind: .message),
            metadata: metadata,
            fallbackSessionID: "stream-byte-session"
        )
        store.applyAssistantDelta(
            AgentDelta(text: "第二段", role: .assistant, kind: .message),
            metadata: metadata,
            fallbackSessionID: "stream-byte-session"
        )
        store.resetLiveTranscript(sessionID: "stream-byte-session")

        XCTAssertEqual(store.messages(for: "stream-byte-session").last?.content, "第一段第二段")
        XCTAssertEqual(
            store.retainedByteFullRecalculationCountForTesting,
            0,
            "流式追加只应按消息字节增量更新预算，不能反复扫描整段会话和历史附件"
        )
    }

    func testSessionStoreRetainsComposerDraftAcrossComposerRecreation() {
        let sessionStore = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore()
        )
        let scope = ComposerDraftScopeKey.session("thread-draft-recreation")
        let expected = ComposerDraftSnapshot(
            text: "窗口变化后继续保留这段草稿",
            attachments: [
                .image(url: "data:image/jpeg;base64,AA==", detail: .auto),
                .image(url: "data:image/jpeg;base64,AQ==", detail: .auto)
            ],
            voiceDraftNeedsReview: false
        )

        sessionStore.saveComposerDraft(expected, for: scope)

        // 模拟 ComposerView 被窗口布局重建：新的 ComposerState 从稳定的 SessionStore 恢复。
        var recreatedComposer = ComposerState()
        recreatedComposer.restoreDraftSnapshot(sessionStore.composerDraft(for: scope))
        XCTAssertEqual(recreatedComposer.draftSnapshot(), expected)

        sessionStore.removeComposerDraft(for: scope)
        XCTAssertEqual(sessionStore.composerDraft(for: scope), .empty)
    }

    func testSessionStoreRetainsComposerModelSelectionAcrossComposerRecreation() throws {
        let sessionStore = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore()
        )
        let scope = ComposerDraftScopeKey.session("thread-model-recreation")
        var options = CodexAppServerTurnOptions.default
        options.runtimeProvider = "claude"
        options.model = "opus"
        options.modelProvider = "anthropic"
        options.reasoningEffort = .high
        let expected = ComposerModelSelectionSnapshot(options: options)

        sessionStore.saveComposerModelSelection(expected, for: scope)

        var recreatedComposer = ComposerState()
        recreatedComposer.restoreModelSelectionSnapshot(
            try XCTUnwrap(sessionStore.composerModelSelection(for: scope))
        )
        XCTAssertEqual(recreatedComposer.modelSelectionSnapshot(), expected)

        sessionStore.removeComposerModelSelection(for: scope)
        XCTAssertNil(sessionStore.composerModelSelection(for: scope))
    }

}
