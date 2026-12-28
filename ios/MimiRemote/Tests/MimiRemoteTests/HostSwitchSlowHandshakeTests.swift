import Combine
import Security
import XCTest
@testable import MimiRemote

/// #801：一台电脑的网关握手挂起时，切换到其他电脑不能被它拖住；连续切换始终可用，
/// 被改选或失败的候选不能拆掉当前电脑的链路，提交后的 Runtime 也不能继承预热剩余时间。
/// 用例走真实的切换预热（version + config + 网关 initialize），只把 REST 与网关传输换成假主机。
@MainActor
final class HostSwitchSlowHandshakeTests: XCTestCase {
    func testUpgradeKeepsSavedHostAndResidentSessionWhenAddingClientPresence() async throws {
        let suite = "HostUpgrade.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let primary = ConnectionProfile(
            id: "desk", displayName: "Desk", endpoint: "http://desk.local:8787",
            lastSuccessfulAt: nil, installationID: "desk-installation"
        )
        let other = ConnectionProfile(
            id: "other", displayName: "Other", endpoint: "http://other.local:8787", lastSuccessfulAt: nil
        )
        // 覆盖前已保存两台电脑，单机时代的旧地址和凭据都不属于当前电脑。
        defaults.set(try JSONEncoder().encode([other, primary]), forKey: "agentd.connectionProfiles.v1")
        defaults.set(primary.id, forKey: "agentd.activeConnectionProfileID.v1")
        defaults.set(other.endpoint, forKey: "agentd.endpoint")
        let keychain = TestKeychainOperations(itemData: Data("unused".utf8))
        let original = UUID().uuidString
        keychain.setData(Data(original.utf8), account: "agentd-profile.desk")
        keychain.setData(Data("different".utf8), account: "agentd-profile.other")
        let sessionKey = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        defaults.set(sessionKey, forKey: "appServer.gatewaySessionKey")
        CodexAppServerSessionRuntime.storeGatewayLastSeenSequence(
            17, endpoint: primary.endpoint, gatewaySession: "\(sessionKey)-claude",
            runtimeProvider: "claude", defaults: defaults
        )

        // 首次读旧格式、再次读现有格式，覆盖正常启动和解锁恢复。
        for status: OSStatus? in [nil, errSecInteractionNotAllowed, errSecNotAvailable] {
            keychain.forcedCopyStatus = status
            let store = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain), prefersLocalConnection: false)
            XCTAssertEqual(store.activeConnectionProfileID, primary.id)
            XCTAssertEqual(store.endpoint, primary.endpoint)
            XCTAssertEqual(store.activeHostScope.installationID, primary.installationID)
            XCTAssertEqual(store.needsStartupCredentialRecovery, status != nil)
            if status != nil {
                XCTAssertNil(store.authenticatedCredentialFingerprint)
                XCTAssertFalse(store.hasNoConfiguredHost)
                keychain.forcedCopyStatus = nil
                try await ForegroundResumeLifecycleAction.restoreForegroundCredentials(
                    appStore: store, scope: ForegroundCredentialRestoreScope(store)
                ) {}
            }
            XCTAssertTrue(store.isConfigured)
            XCTAssertFalse(store.needsStartupCredentialRecovery)
            XCTAssertFalse(store.requiresRePairing)
            XCTAssertEqual(store.token, original)
            for runtime in ["codex", "agy", "claude"] {
                let url = try CodexAppServerSessionRuntime.gatewayURL(
                    endpoint: store.connectionEndpoint, sessionID: "", runtimeProvider: runtime, defaults: defaults
                )
                let request = URLSessionCodexAppServerTransport.makeConnectRequest(url: url, token: store.token)
                let query = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(query?.first { $0.name == "session" }?.value, "\(sessionKey)-\(runtime)")
                XCTAssertEqual(query?.first { $0.name == "last_seen" }?.value, runtime == "claude" ? "17" : nil)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(original)")
                XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Mimi-Client-Platform"))
                XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Mimi-Client-Instance"))
            }
        }
        XCTAssertEqual(keychain.updateCallCount + keychain.addCallCount + keychain.deleteCallCount, 0)
    }

    func testLockedUpgradeRestoresOnlyTheSelectedComputersBuiltInRoute() async throws {
        let suite = "HostUpgrade.Route.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = TestKeychainOperations()
        let tokens = TokenStore(keychain: keychain)
        let profiles = [
            ConnectionProfile(id: "a", displayName: "A", endpoint: "http://a.local:8787",
                              lastSuccessfulAt: nil, connectionRoute: .customTailcat),
            ConnectionProfile(id: "b", displayName: "B", endpoint: "http://b.local:8787",
                              lastSuccessfulAt: nil, connectionRoute: .managedTailcat)
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
        defaults.set("b", forKey: "agentd.activeConnectionProfileID.v1")
        try tokens.saveTailcatExperimentPrivateKey("fixture-key")
        try tokens.saveTailcatExperimentAddress("tailcat:unused")
        for profile in profiles {
            try tokens.save("fixture-\(profile.id)", profileID: profile.id)
            try tokens.saveTailcatAddress("tailcat:\(profile.id)", profileID: profile.id)
        }
        keychain.forcedCopyStatus = errSecInteractionNotAllowed
        let store = AppStore(defaults: defaults, tokenStore: tokens, prefersLocalConnection: false)
        let endpoint = "http://127.0.0.1:49152"
        let runtime = TailcatExperimentRuntimeStub(startResults: [.success(endpoint)])
        let controller = TailcatExperimentController(
            appStore: store, defaults: defaults, tokenStore: tokens, runtime: runtime,
            bridge: .init(isAvailable: true, generatePrivateKey: {
                XCTFail("恢复不得重新生成密钥")
                return ""
            }, publicKey: { _ in "nodekey:fixture" })
        )
        XCTAssertTrue(controller.isEnabled)
        XCTAssertTrue(controller.address.isEmpty)
        XCTAssertNil(store.authenticatedCredentialFingerprint)
        XCTAssertNotEqual(store.connectionEndpoint, profiles[1].endpoint)
        keychain.forcedCopyStatus = nil
        try await store.restoreCredentialsForForeground()
        // 凭据已恢复，线路地址仍短暂不可读时，不能用全局地址或其它电脑的地址代替。
        keychain.forcedCopyStatus = errSecNotAvailable
        let blocked = await controller.recoverRouteFromForeground(appStore: store, refreshPathDiagnosticAfterPreparation: false)
        XCTAssertFalse(blocked)
        XCTAssertTrue(controller.hasDeferredStartupRoute)
        XCTAssertTrue(controller.address.isEmpty)
        keychain.forcedCopyStatus = nil
        let ready = await controller.recoverRouteFromForeground(appStore: store, refreshPathDiagnosticAfterPreparation: false)
        XCTAssertTrue(ready)
        XCTAssertFalse(controller.hasDeferredStartupRoute)
        XCTAssertEqual(controller.address, "tailcat:b")
        XCTAssertEqual(store.token, "fixture-b")
        XCTAssertEqual(store.connectionEndpoint, endpoint)
        XCTAssertEqual(store.activeConnectionProfile?.connectionRoute, .managedTailcat)
        XCTAssertEqual(try tokens.loadTailcatExperimentAddress(), "tailcat:unused")
        XCTAssertEqual(try tokens.loadTailcatAddress(profileID: "a"), "tailcat:a")
    }

    func testForegroundCredentialErrorAfterBackgroundIsRetired() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "RetiredForegroundRead")
        defer { fixture.tearDown() }
        let appStore = fixture.appStore
        appStore.suspendCredentialsForBackground()
        let scope = ForegroundCredentialRestoreScope(appStore)
        fixture.keychain.blockReads(
            account: "agentd-profile.\(FakeHost.a.profileID)",
            failingWith: errSecInteractionNotAllowed
        )
        let restore = Task { @MainActor in
            try await ForegroundResumeLifecycleAction.restoreForegroundCredentials(
                appStore: appStore,
                scope: scope
            ) {}
        }
        try await waitUntil { fixture.keychain.isBlocking }

        restore.cancel()
        fixture.store.suspendForBackground()
        appStore.suspendCredentialsForBackground()
        fixture.keychain.release()

        guard case .failure(let error) = await restore.result else {
            return XCTFail("迟到的旧读取失败不能成为当前恢复结论")
        }
        XCTAssertTrue(error is CancellationError)
        let outcome = await ForegroundResumeLifecycleAction.settleCredentialRestoreFailure(
            error, appStore: appStore, sessionStore: fixture.store, scope: scope
        )
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertTrue(fixture.store.isAppInBackground)
        XCTAssertNotEqual(appStore.credentialLifecycleGeneration, scope.credentialLifecycleGeneration)
        XCTAssertTrue(appStore.isCredentialMemorySuspended)
        XCTAssertTrue(appStore.token.isEmpty)
        XCTAssertNil(appStore.lastError)
    }

    func testCurrentForegroundCredentialReadFailureSurvivesCancellationFlag() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "CurrentForegroundRead")
        defer { fixture.tearDown() }
        let appStore = fixture.appStore
        appStore.suspendCredentialsForBackground()
        let scope = ForegroundCredentialRestoreScope(appStore)
        fixture.keychain.blockReads(
            account: "agentd-profile.\(FakeHost.a.profileID)",
            failingWith: errSecInteractionNotAllowed
        )
        let restore = Task { @MainActor in
            do {
                try await ForegroundResumeLifecycleAction.restoreForegroundCredentials(
                    appStore: appStore, scope: scope
                ) {}
                XCTFail("当前恢复应保留真实读取错误")
                return ForegroundResumeOutcome.completed
            } catch {
                if case TokenStoreError.loadFailed(errSecInteractionNotAllowed) = error {
                    return await ForegroundResumeLifecycleAction.settleCredentialRestoreFailure(
                        error, appStore: appStore, sessionStore: fixture.store, scope: scope
                    )
                }
                XCTFail("当前真实读取错误被替换：\(error)")
                return ForegroundResumeOutcome.cancelled
            }
        }
        try await waitUntil { fixture.keychain.isBlocking }

        restore.cancel()
        fixture.keychain.release()

        let outcome = await restore.value
        XCTAssertEqual(outcome, .credentialsUnavailable)
        XCTAssertEqual(appStore.lastError, TokenStoreError.loadFailed(errSecInteractionNotAllowed).localizedDescription)
        XCTAssertEqual(appStore.connectionStatus, .failed(try XCTUnwrap(appStore.lastError)))
        XCTAssertEqual(appStore.credentialLifecycleGeneration, scope.credentialLifecycleGeneration)
        XCTAssertFalse(appStore.isCredentialMemorySuspended)
        XCTAssertTrue(appStore.hasPendingKeychainRecovery)
    }

    func testExplicitForegroundKeychainCancellationAllowsSwitchingHostsWithoutReportingFailure() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "ExplicitCancelForegroundRead")
        defer { fixture.tearDown() }
        let appStore = fixture.appStore
        fixture.store.suspendForBackground()
        appStore.suspendCredentialsForBackground()
        XCTAssertTrue(appStore.connectionStatus.isConnected)
        let oldConnectCount = fixture.gateway.connectCount(.a)
        let scope = ForegroundCredentialRestoreScope(appStore)
        fixture.keychain.blockReads(
            account: "agentd-profile.\(FakeHost.a.profileID)",
            failingWith: errSecUserCanceled
        )
        let restore = Task { @MainActor in
            try await ForegroundResumeLifecycleAction.restoreForegroundCredentials(
                appStore: appStore,
                scope: scope
            ) {}
        }
        try await waitUntil { fixture.keychain.isBlocking }
        fixture.keychain.release()

        guard case .failure(let error) = await restore.result else {
            return XCTFail("系统取消没有恢复凭据")
        }
        let outcome = await ForegroundResumeLifecycleAction.settleCredentialRestoreFailure(
            error, appStore: appStore, sessionStore: fixture.store, scope: scope
        )

        XCTAssertEqual(outcome, .credentialsUnavailable)
        XCTAssertTrue(outcome.blocksNotificationRouting)
        XCTAssertFalse(fixture.store.isAppInBackground)
        XCTAssertEqual(fixture.gateway.connectCount(.a), oldConnectCount)
        let presentation = DeviceConnectionPresentation(appStore: appStore, sessionStore: fixture.store, phase: .settled)
        XCTAssertEqual(presentation.status, .idle)
        XCTAssertFalse(presentation.status.isConnected)
        XCTAssertNil(presentation.blockingDiagnosis)
        XCTAssertNil(appStore.lastError)
        XCTAssertEqual(appStore.credentialLifecycleGeneration, scope.credentialLifecycleGeneration)
        XCTAssertFalse(appStore.isCredentialMemorySuspended)
        XCTAssertTrue(appStore.hasPendingKeychainRecovery)
        XCTAssertTrue(appStore.token.isEmpty)
        XCTAssertNil(appStore.authenticatedCredentialFingerprint)

        let didSwitch = try await fixture.store.switchConnectionProfile(id: FakeHost.b.profileID)
        XCTAssertTrue(didSwitch)
        XCTAssertEqual(appStore.activeConnectionProfileID, FakeHost.b.profileID)
        XCTAssertNotNil(appStore.authenticatedCredentialFingerprint)
        XCTAssertFalse(appStore.hasPendingKeychainRecovery)
    }

    func testExplicitForegroundLegacyCancellationKeepsPendingReadRetry() async throws {
        let suiteName = "ForegroundLegacyCancellation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = GatedKeychainOperations(wrapping: TestKeychainOperations(
            itemData: Data("legacy-token".utf8), forcedAddStatus: errSecAuthFailed
        ))
        defer { keychain.release() }
        let appStore = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain), prefersLocalConnection: false)
        XCTAssertTrue(appStore.hasValidLegacySingleHostCredential)
        let previousFailure = "Earlier connection failure"
        appStore.connectionStatus = .failed(previousFailure)
        appStore.lastError = previousFailure
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: {
                XCTFail("取消后的本地恢复不得创建会话客户端")
                throw AgentAPIError.invalidResponse
            }
        )
        store.suspendForBackground()
        appStore.suspendCredentialsForBackground()
        let scope = ForegroundCredentialRestoreScope(appStore)
        keychain.blockReads(account: "agentd-token", failingWith: errSecUserCanceled)
        let restore = Task { @MainActor in
            try await ForegroundResumeLifecycleAction.restoreForegroundCredentials(appStore: appStore, scope: scope) {}
        }
        try await waitUntil { keychain.isBlocking }
        keychain.release()

        guard case .failure(let error) = await restore.result else {
            return XCTFail("取消的旧凭据读取不应返回成功")
        }
        let outcome = await ForegroundResumeLifecycleAction.settleCredentialRestoreFailure(
            error, appStore: appStore, sessionStore: store, scope: scope
        )

        XCTAssertEqual(outcome, .credentialsUnavailable)
        XCTAssertFalse(store.isAppInBackground)
        XCTAssertFalse(appStore.isCredentialMemorySuspended)
        XCTAssertTrue(appStore.hasPendingKeychainRecovery)
        XCTAssertFalse(appStore.hasNoConfiguredHost)
        XCTAssertTrue(appStore.token.isEmpty)
        XCTAssertEqual(appStore.connectionStatus, .failed(previousFailure))
        XCTAssertEqual(appStore.lastError, previousFailure)
        try await appStore.restoreCredentialsForForeground()
        XCTAssertEqual(appStore.token, "legacy-token")
        XCTAssertFalse(appStore.hasPendingKeychainRecovery)
    }

    func testForegroundReconciliationCannotRestoreAReplacementHost() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "ForegroundHostReplacement")
        defer { fixture.tearDown() }
        let appStore = fixture.appStore
        let scope = ForegroundCredentialRestoreScope(appStore)
        let oldHost = appStore.activeHostScope
        let reconcile = PreparedConnectionGate()
        let restore = Task { @MainActor in
            try await ForegroundResumeLifecycleAction.restoreForegroundCredentials(
                appStore: appStore,
                scope: scope
            ) {
                await reconcile.wait()
            }
        }
        await reconcile.waitUntilStarted()
        defer { Task { await reconcile.release() } }

        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: FakeHost.b.endpoint,
            token: "token-b",
            profileTarget: .existingProfile(id: FakeHost.b.profileID),
            installationID: FakeHost.b.installationID
        ))
        let currentStatus = appStore.connectionStatus
        await reconcile.release()
        let result = await restore.result

        XCTAssertThrowsError(try result.get()) { error in
            XCTAssertTrue(error is CancellationError, "旧电脑的恢复任务不得接管新电脑")
        }
        XCTAssertNotEqual(appStore.activeHostScope, oldHost)
        XCTAssertEqual(appStore.credentialLifecycleGeneration, scope.credentialLifecycleGeneration)
        XCTAssertEqual(appStore.activeConnectionProfileID, FakeHost.b.profileID)
        XCTAssertEqual(appStore.connectionStatus, currentStatus)
        XCTAssertNil(appStore.lastError)
    }

    func testPreviousSessionIndexStaysDiscardedWhenRevokedDuringHostSwitch() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "RevokeDuringSwitch")
        defer { fixture.tearDown() }
        let previous = FakeHost.a
        let store = fixture.store
        try await switchWhileUpdatingIndex(fixture) {
            fixture.appStore.markCredentialsInvalid()
            XCTAssertTrue(fixture.appStore.requiresRePairing)
            XCTAssertNil(store.hostWarmSnapshotCache.snapshot(for: previous.profileID))
        }
        XCTAssertFalse(fixture.appStore.requiresRePairing)

        // 若已清理的快照被异步编码并重新装入，切回 A 会直接显示撤销前的会话。
        let deadline = ContinuousClock.now + .milliseconds(300)
        while store.hostWarmSnapshotCache.snapshot(for: previous.profileID) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(store.hostWarmSnapshotCache.snapshot(for: previous.profileID))
        try await switchBackToPreviousHost(store)
        XCTAssertNil(store.sessionsByID[previous.session.id])
    }

    func testReturningToWarmHostKeepsExternalWorktreeOutOfDirectoryCacheAfterLivePush() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "GlobalOnlyDuringSwitch")
        defer { fixture.tearDown() }
        let store = fixture.store
        await store.sessionLibraryIndexRefreshJob?.task.value
        let previous = FakeHost.a
        let workspace = AgentWorkspace(project: previous.project)
        store.recentWorkspaces = [workspace]
        store.recordWorkspaceDirectorySessionPage([previous.session], in: workspace, runtimeProvider: "codex", replacing: true)
        var external = AgentSession(
            id: "external", projectID: workspace.id, project: workspace.name, dir: "/work/elsewhere",
            title: "External", status: "history", source: "codex", runtimeProvider: "codex",
            resumeID: nil, createdAt: nil, updatedAt: nil, canAcceptDirectInput: false
        )
        let ids: Set<SessionID> = [previous.session.id, external.id]
        store.commitControlledGlobalSessions(
            [SessionsPage(sessions: [previous.session, external])], ids: ids, revokedSessionIDs: [],
            settledControlledGlobalIDs: ids, hostScope: fixture.appStore.activeHostScope,
            generation: fixture.appStore.connectionGeneration
        )
        try await switchWhileUpdatingIndex(fixture) {}
        try await waitUntil { store.hostWarmSnapshotCache.snapshot(for: previous.profileID) != nil }
        try await switchBackToPreviousHost(store)
        XCTAssertEqual(store.sessionsByID[external.id]?.dir, external.dir)
        XCTAssertTrue(store.sessionLibrarySessions.contains { $0.id == external.id })
        let opened = store.directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: "codex")
        XCTAssertEqual(opened.map(\.id), [previous.session.id])
        external.updatedAt = Date()
        store.applyLiveSessionIndexUpdate(external)
        XCTAssertEqual(store.sessionsByID[external.id]?.updatedAt, external.updatedAt)
        store.cancelPendingSessionIndexDiskCachePersist()
        await store.persistSessionIndexSnapshotNow()
        let disk = try XCTUnwrap(store.sessionIndexDiskCache.load(profileID: previous.profileID))
        XCTAssertEqual(disk.sessions.map(\.id), [previous.session.id])
    }

    func testHostSwitchPreservesOnlyUnrevokedRowsDuringKeychainWrite() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "RevokeOneDuringSwitch")
        defer { fixture.tearDown() }
        let previous = FakeHost.a
        let store = fixture.store
        let retained = makeSession(
            id: "retained", projectID: previous.project.id, title: "Retained", status: "completed", source: "codex"
        )
        store.commitLiveSessionIndex([previous.session, retained], liveIDs: [previous.session.id, retained.id])
        try await switchWhileUpdatingIndex(fixture) {
            store.commitControlledGlobalSessions(
                [], ids: [], revokedSessionIDs: [previous.session.id], settledControlledGlobalIDs: [],
                hostScope: fixture.appStore.activeHostScope, generation: fixture.appStore.connectionGeneration
            )
            XCTAssertNil(store.sessionsByID[previous.session.id])
            XCTAssertNotNil(store.sessionsByID[retained.id])
        }

        try await waitUntil { store.hostWarmSnapshotCache.snapshot(for: previous.profileID) != nil }
        let cached = try XCTUnwrap(store.hostWarmSnapshotCache.snapshot(for: previous.profileID))
        XCTAssertEqual(cached.sessions.map(\.id), [retained.id])
        try await switchBackToPreviousHost(store)
        XCTAssertNil(store.sessionsByID[previous.session.id])
        XCTAssertNotNil(store.sessionsByID[retained.id])
    }

    func testForgottenWorkspaceStaysForgottenDuringKeychainWrite() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "ForgetWorkspaceDuringSwitch")
        defer { fixture.tearDown() }
        let previous = FakeHost.a
        let store = fixture.store
        let workspace = makeChildWorkspace(id: "recent", name: "Recent", root: previous.project)
        let recent = makeSession(
            id: "recent-row", projectID: workspace.id, title: "Recent", status: "completed", source: "codex"
        )
        store.recentWorkspaces = [workspace]
        store.commitLiveSessionIndex([previous.session, recent], liveIDs: [previous.session.id, recent.id])
        try await switchWhileUpdatingIndex(fixture) {
            store.forgetWorkspace(workspace.project)
            XCTAssertNil(store.sessionsByID[recent.id])
        }
        try await waitUntil { store.hostWarmSnapshotCache.snapshot(for: previous.profileID) != nil }
        let cached = try XCTUnwrap(store.hostWarmSnapshotCache.snapshot(for: previous.profileID))
        XCTAssertEqual(cached.sessions.map(\.id), [previous.session.id])
        XCTAssertFalse(cached.recentWorkspaces.contains { $0.id == workspace.id })
        try await switchBackToPreviousHost(store)
        XCTAssertNil(store.sessionsByID[recent.id])
        XCTAssertFalse(store.recentWorkspaces.contains { $0.id == workspace.id })
        XCTAssertNotNil(store.sessionsByID[previous.session.id])
    }

    private func switchWhileUpdatingIndex(_ fixture: HostSwitchFixture, update: () -> Void) async throws {
        let target = FakeHost.b
        let store = fixture.store
        XCTAssertNotNil(store.sessionsByID[FakeHost.a.session.id])
        fixture.keychain.blockMutation(.update, profileID: target.profileID)
        defer { fixture.keychain.release() }
        let switching = Task { @MainActor in
            try await store.commitPreparedConnection(PreparedConnectionSettings(
                endpoint: target.endpoint,
                token: UUID().uuidString,
                profileTarget: .existingProfile(id: target.profileID),
                installationID: target.installationID
            ))
        }
        try await waitUntil { fixture.keychain.isBlocking }
        update()
        fixture.keychain.release()
        let changed = try await switching.value
        XCTAssertTrue(changed)
        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, target.profileID)
    }

    private func switchBackToPreviousHost(_ store: SessionStore) async throws {
        let previous = FakeHost.a
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: previous.endpoint,
            token: UUID().uuidString,
            profileTarget: .existingProfile(id: previous.profileID),
            installationID: previous.installationID
        ))
    }

    private func suspendExternalPairingCommit(
        to target: FakeHost, in fixture: HostSwitchFixture
    ) async throws -> Task<Void, Never> {
        let url = try XCTUnwrap(URL(string: "mimiremote://pair?endpoint=\(target.endpoint)&token=replacement"))
        fixture.keychain.blockMutation(.update, profileID: target.profileID)
        let opening = Task { await fixture.store.openPairingLink(url) }
        try await waitUntil { fixture.keychain.isBlocking }
        return opening
    }

    func testDirectCommitCannotInterleaveWithPendingExternalWrite() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "DirectCommitDuringPairing")
        defer { fixture.tearDown() }
        let app = fixture.appStore
        let target = try XCTUnwrap(app.connectionProfiles.first { $0.id == FakeHost.b.profileID })
        let previous = try await app.credentialVault.token(for: target.id)
        let opening = try await suspendExternalPairingCommit(to: .b, in: fixture)
        let competing = PreparedConnectionSettings(
            endpoint: target.endpoint, token: UUID().uuidString,
            profileTarget: .existingProfile(id: target.id), installationID: target.installationID
        )
        await XCTAssertThrowsErrorAsync(try await app.commitConnectionSettings(competing)) {
            XCTAssertEqual($0 as? ConnectionProfileError, .operationInProgress)
        }
        _ = fixture.store.notificationNavigation.accept()
        fixture.keychain.release()
        await opening.value
        let restored = try await app.credentialVault.token(for: target.id)
        XCTAssertTrue(restored == previous)
        XCTAssertEqual(app.activeConnectionProfileID, FakeHost.a.profileID)
    }

    func testRejectedExternalRollbackReportsFailureWithoutOverwritingFreshFeedback() async throws {
        for hasNewFeedback in [false, true] {
            let fixture = try await makeHostSwitchFixture(testName: "RollbackFeedback")
            defer { fixture.tearDown() }
            let app = fixture.appStore
            let saved = try XCTUnwrap(app.activeConnectionProfile)
            let opening = try await suspendExternalPairingCommit(to: .b, in: fixture)
            _ = fixture.store.notificationNavigation.accept()
            let currentMessage = "More recent connection result"
            if hasNewFeedback {
                app.connectionStatus = .failed(currentMessage)
                app.lastError = currentMessage
            }
            let status = app.connectionStatus
            fixture.keychain.rejectNextUpdate(profileID: FakeHost.b.profileID)
            fixture.keychain.release()
            await opening.value
            XCTAssertEqual(app.activeConnectionProfile, saved)
            XCTAssertEqual(app.connectionStatus, status)
            XCTAssertEqual(app.lastError, hasNewFeedback ? currentMessage : L10n.text("ui.need_to_re_pair"))
            let target = try? await app.hostProbeDescriptor(profileID: FakeHost.b.profileID)
            XCTAssertTrue(target == nil)
            XCTAssertEqual(fixture.initialSocket.disconnectCallCount, 0)
        }
    }

    func testExpiredExternalPairingCannotCommitWhileCredentialWriteIsBlocked() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "ExpiredExternalPairing", preparationTimeout: 2)
        defer { fixture.tearDown() }
        let app = fixture.appStore
        let oldScope = app.activeHostScope
        let profiles = app.connectionProfiles
        let targetID = FakeHost.b.profileID
        let storage = TokenStore(keychain: fixture.keychain)
        let prior = try storage.load(profileID: targetID)
        XCTAssertFalse(prior.isEmpty)

        // 此时已完成真实预热和首次租约校验，写入仍停在 Vault 中。
        let opening = try await suspendExternalPairingCommit(to: .b, in: fixture)
        do {
            XCTAssertEqual(fixture.gateway.connectCount(.b), 1)
            // 以候选连接实际关闭为准，不能只等一个估计的剩余时长。
            try await waitUntil(timeout: 5) { fixture.gateway.openConnectionCount(.b) == 0 }
            XCTAssertTrue(fixture.keychain.isBlocking)
        } catch {
            fixture.keychain.release()
            await opening.value
            throw error
        }
        fixture.keychain.release()
        await opening.value

        XCTAssertEqual(app.lastError, ConnectionProfileError.preparedContextExpired.localizedDescription)
        XCTAssertEqual(app.activeHostScope, oldScope)
        XCTAssertEqual(app.connectionProfiles, profiles)
        XCTAssertEqual(fixture.initialSocket.disconnectCallCount, 0)
        XCTAssertEqual(fixture.store.selectedSessionID, FakeHost.a.sessionID)
        XCTAssertNil(fixture.store.inFlightConnectionChangeGeneration)
        let restored = try await app.credentialVault.token(for: targetID)
        XCTAssertTrue(restored == prior)
        XCTAssertTrue(try storage.load(profileID: targetID) == prior)
        let reopened = AppStore(defaults: fixture.defaults, tokenStore: storage, prefersLocalConnection: false)
        XCTAssertEqual(reopened.activeConnectionProfileID, oldScope.profileID)
        XCTAssertEqual(reopened.connectionProfiles, profiles)
    }

    func testExternalPairingKeepsPlatformRefreshDuringCommit() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "PairingPlatformDuringCommit")
        defer { fixture.tearDown() }
        let app = fixture.appStore
        let saved = try XCTUnwrap(app.activeConnectionProfile)
        let target = try XCTUnwrap(app.connectionProfiles.first { $0.id == FakeHost.b.profileID })
        let opening = try await suspendExternalPairingCommit(to: .b, in: fixture)

        app.rememberHostPlatform(.linux, profileID: saved.id, expectedRevision: saved.revision)
        app.rememberHostPlatform(.windows, profileID: target.id, expectedRevision: target.revision)
        XCTAssertEqual(app.activeConnectionProfile?.hostPlatform, .linux)
        fixture.keychain.release()
        await opening.value

        XCTAssertEqual(app.activeConnectionProfileID, target.id)
        XCTAssertEqual(app.activeConnectionProfile?.hostPlatform, .apple, "目标电脑以本次验证的平台为准")
        XCTAssertEqual(app.connectionProfiles.first { $0.id == saved.id }?.hostPlatform, .linux)
        let restored = AppStore(
            defaults: fixture.defaults, tokenStore: TokenStore(keychain: fixture.keychain),
            prefersLocalConnection: false, routeProbe: { _, _, _ in }
        )
        XCTAssertEqual(restored.activeConnectionProfileID, target.id)
        XCTAssertEqual(restored.connectionProfiles.first { $0.id == saved.id }?.hostPlatform, .linux)
    }

    func testExternalPairingRollsBackSupersededCommit() async throws {
        enum Change: CaseIterable { case rename, installation, notification }
        for change in Change.allCases {
            let fixture = try await makeHostSwitchFixture(testName: "PairingSupersededDuringCommit")
            defer { fixture.tearDown() }
            let app = fixture.appStore
            let saved = try XCTUnwrap(app.activeConnectionProfile)
            let target = FakeHost.b
            let memory = TokenStore(keychain: fixture.keychain)
            let original = try memory.load(profileID: target.profileID)
            let opening = try await suspendExternalPairingCommit(to: target, in: fixture)

            switch change {
            case .rename:
                XCTAssertTrue(try app.renameConnectionProfile(id: saved.id, displayName: "Edited"))
            case .installation:
                // 身份单独变化，即使没有递增 revision 也不能放行。
                var profiles = app.connectionProfiles
                let index = try XCTUnwrap(profiles.firstIndex { $0.id == target.profileID })
                profiles[index].installationID = "replacement-installation"
                app.replaceConnectionProfiles(profiles)
            case .notification:
                _ = fixture.store.notificationNavigation.accept()
            }
            let latest = app.connectionProfiles
            fixture.keychain.release()
            await opening.value

            XCTAssertEqual(app.activeConnectionProfileID, saved.id, "\(change)")
            XCTAssertEqual(app.connectionProfiles, latest, "\(change)")
            XCTAssertNil(app.lastError, "\(change)")
            XCTAssertEqual(fixture.initialSocket.disconnectCallCount, 0, "\(change)")
            XCTAssertTrue(try memory.load(profileID: target.profileID) == original, "\(change)")
        }
    }

    func testLaterCrossHostNotificationSupersedesExternalPairing() async throws {
        for pairingInFlight in [false, true] {
            let fixture = try await makeHostSwitchFixture(testName: "NotificationDuringPairing")
            defer { fixture.tearDown() }
            let store = fixture.store
            let app = fixture.appStore
            let savedB = try XCTUnwrap(app.connectionProfiles.first { $0.id == FakeHost.b.profileID })
            let destination = FakeHost.c
            let inbox = LockScreenApprovalInbox()
            inbox.navigationOwnership = store.notificationNavigation
            let registration = try notificationRegistration(for: destination, defaults: fixture.defaults)
            let opening: Task<Void, Never>?
            if pairingInFlight {
                // 握手挂起时 Vault 仍能读取 C；不能把 B 停在写凭据处，否则通知也会一直等 Vault。
                fixture.gateway.setBehavior(.b, FakeHostBehavior(hangsHandshake: true))
                let url = try XCTUnwrap(URL(string: "mimiremote://pair?endpoint=\(FakeHost.b.endpoint)&token=replacement"))
                opening = Task { await store.openPairingLink(url) }
                try await waitUntil { fixture.gateway.connectCount(.b) == 1 }
            } else {
                opening = nil
            }
            defer { opening?.cancel() }

            let delivery = try receiveMessage(from: destination, deviceID: registration.deviceID, inbox: inbox)
            let notification = delivery.notification
            let intent = delivery.navigationIntent
            XCTAssertTrue(store.notificationNavigation.isCurrent(intent))
            XCTAssertFalse(LockScreenApprovalRouting.isLocalRouteEligible(
                notification, activeProfileID: app.activeConnectionProfileID, profiles: app.connectionProfiles
            ))
            _ = try registration.ticketForRoute(notification, id: destination.profileID)
            let source = try await LockScreenApprovalRouting.sourceClient(
                for: notification, appStore: app, sessionStore: store,
                recoverRouteFromBackground: false, navigationIntent: intent
            )
            // RootView 在直连电脑上先定位再切机。只替换远端定位结果，不向真实服务发送请求。
            let located = PushActionRouteResponse(
                runtime: "codex", threadID: destination.sessionID, projectID: destination.project.id,
                kind: "message", threadAuthorized: true
            )
            XCTAssertTrue(located.matches(notification, requireAuthorization: registration.isMultiSource(source.profileID)))
            _ = try registration.ticketForRoute(notification, id: source.profileID)
            XCTAssertEqual(source.profileID, destination.profileID)
            XCTAssertEqual(app.activeConnectionProfileID, FakeHost.a.profileID)
            do {
                _ = try await store.switchConnectionProfile(id: source.profileID, notificationIntent: intent)
            } catch {
                opening?.cancel()
                await opening?.value
                throw error
            }
            await opening?.value

            XCTAssertEqual(app.activeConnectionProfileID, destination.profileID)
            XCTAssertTrue(store.notificationNavigation.isCurrent(intent))
            XCTAssertEqual(app.connectionProfiles.first { $0.id == savedB.id }, savedB)
            XCTAssertNil(app.lastError)
        }
    }

    func testNotificationLookupWaitsForExternalRollbackOnTheSameHost() async throws {
        for replaceIntent in [false, true] {
            let fixture = try await makeHostSwitchFixture(testName: "NotificationLookupDuringRollback")
            defer { fixture.tearDown() }
            let store = fixture.store
            let app = fixture.appStore
            let target = FakeHost.b
            let previous = try await app.credentialVault.token(for: target.profileID)
            let inbox = LockScreenApprovalInbox()
            inbox.navigationOwnership = store.notificationNavigation
            let registration = try notificationRegistration(for: target, defaults: fixture.defaults)
            let opening = try await suspendExternalPairingCommit(to: target, in: fixture)
            defer { opening.cancel() }

            let delivery = try receiveMessage(from: target, deviceID: registration.deviceID, inbox: inbox)
            let intent = delivery.navigationIntent
            _ = try registration.ticketForRoute(delivery.notification, id: target.profileID)
            // 直连通知先定位，直接调用 switchConnectionProfile 会跳过这次凭据读取。
            let lookup = Task { @MainActor in
                let source = try await LockScreenApprovalRouting.sourceClient(
                    for: delivery.notification, appStore: app, sessionStore: store,
                    recoverRouteFromBackground: false, navigationIntent: intent
                )
                XCTAssertTrue(source.client.token == previous, "定位只能使用回滚后的原凭据")
                return source.profileID
            }
            defer { lookup.cancel() }
            try await waitUntil { !store.connectionSwitchSupersession.idleWaiters.isEmpty }
            if replaceIntent { _ = store.notificationNavigation.accept() }
            fixture.keychain.release()
            await opening.value
            let result = await lookup.result
            XCTAssertTrue(store.connectionSwitchSupersession.idleWaiters.isEmpty)
            XCTAssertEqual(app.activeConnectionProfileID, FakeHost.a.profileID)
            if replaceIntent {
                XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
            } else {
                let sourceID = try result.get()
                XCTAssertEqual(sourceID, target.profileID)
                _ = try await store.switchConnectionProfile(id: sourceID, notificationIntent: intent)
                XCTAssertEqual(app.activeConnectionProfileID, target.profileID)
                XCTAssertNil(app.lastError)
            }
        }
    }

    func testNotificationSwitchWaitsForExternalRollbackAndRechecksNavigation() async throws {
        enum Action: CaseIterable { case proceed, cancel, navigate, replace }
        for action in Action.allCases {
            let fixture = try await makeHostSwitchFixture(testName: "NotificationDuringExternalRollback")
            defer { fixture.tearDown() }
            let store = fixture.store
            let vault = fixture.appStore.credentialVault
            let previous = try await vault.token(for: FakeHost.b.profileID)
            let opening = try await suspendExternalPairingCommit(to: .b, in: fixture)
            let intent = store.notificationNavigation.accept()
            let switching = Task {
                try await store.switchConnectionProfile(id: FakeHost.c.profileID, notificationIntent: intent)
            }
            try await waitUntil { !store.connectionSwitchSupersession.idleWaiters.isEmpty }
            XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.a.profileID)
            XCTAssertEqual(fixture.initialSocket.disconnectCallCount, 0)
            XCTAssertEqual(fixture.gateway.connectCount(.c), 0)

            switch action {
            case .proceed: break
            case .cancel:
                switching.cancel()
                try await waitUntil { store.connectionSwitchSupersession.idleWaiters.isEmpty }
            case .navigate:
                store.returnToSessionList()
            case .replace:
                _ = store.notificationNavigation.accept()
            }
            fixture.keychain.release()
            await opening.value
            let result = await switching.result
            let restored = try await vault.token(for: FakeHost.b.profileID)
            XCTAssertTrue(previous == restored)
            XCTAssertTrue(store.connectionSwitchSupersession.idleWaiters.isEmpty)
            if action == .proceed {
                XCTAssertTrue(try result.get())
                XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.c.profileID)
                XCTAssertTrue(store.notificationNavigation.isCurrent(intent))
            } else {
                XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
                XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.a.profileID)
                XCTAssertEqual(fixture.gateway.connectCount(.c), 0)
            }
        }
    }

    private func notificationRegistration(for host: FakeHost, defaults: UserDefaults) throws -> LockScreenApprovalStore {
        let keychain = TestKeychainOperations()
        let identity = PushInstallationIdentityStore(keychain: keychain)
        try identity.save(.make())
        defaults.set(true, forKey: "lockScreenApproval.enabled")
        defaults.set(host.profileID, forKey: "lockScreenApproval.registeredProfileID")
        return LockScreenApprovalStore(
            defaults: defaults, ticketStore: PushTicketStore(keychain: keychain), identityStore: identity,
            environment: .sandbox,
            resultCache: NotificationResultCache(directory: URL.temporaryDirectory.appending(path: UUID().uuidString)),
            clearNotificationTitleCache: {}, requestAuthorization: { false }
        )
    }

    private func receiveMessage(
        from host: FakeHost, deviceID: String, inbox: LockScreenApprovalInbox
    ) throws -> LockScreenApprovalDelivery {
        let payload: [String: Any] = [
            "version": 1, "event": "turn.completed", "runtime": "codex", "approval_kind": "",
            "action_id": "act-notification-switch", "device_id": deviceID, "host_tag": "A1C3",
            "profile_id": LockScreenApprovalRouting.profileTag(installationID: host.installationID),
            "session_tag": LockScreenApprovalRouting.messageSessionTag(threadID: host.sessionID),
            "expires_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(300))
        ]
        XCTAssertTrue(inbox.receive(userInfo: ["mimi": payload], actionIdentifier: "open"))
        return try XCTUnwrap(inbox.pending)
    }

    func testExternalPairingCommitExcludesDeletionAndForgetting() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "PairingBeforeDelete")
        defer { fixture.tearDown() }
        let target = FakeHost.b
        let opening = try await suspendExternalPairingCommit(to: target, in: fixture)

        await XCTAssertThrowsErrorAsync(try await fixture.store.deleteConnectionProfile(id: target.profileID)) {
            XCTAssertEqual($0 as? ConnectionProfileError, .operationInProgress)
        }
        await XCTAssertThrowsErrorAsync(try await fixture.store.clearCurrentConnectionProfile()) {
            XCTAssertEqual($0 as? ConnectionProfileError, .operationInProgress)
        }
        fixture.keychain.release()
        await opening.value

        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, target.profileID)
        XCTAssertEqual(fixture.appStore.connectionProfiles.count, FakeHost.allCases.count)
        XCTAssertEqual(try TokenStore(keychain: fixture.keychain).load(profileID: target.profileID), "replacement")
    }

    func testSavedHostDeletionExcludesExternalPairingCommit() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "DeleteBeforePairing")
        defer { fixture.tearDown() }
        let target = FakeHost.b
        let url = try XCTUnwrap(URL(string: "mimiremote://pair?endpoint=\(target.endpoint)&token=replacement"))
        fixture.keychain.blockMutation(.delete, profileID: target.profileID)
        let deletion = Task { try await fixture.store.deleteConnectionProfile(id: target.profileID) }
        try await waitUntil { fixture.keychain.isBlocking }

        await fixture.store.openPairingLink(url)
        XCTAssertEqual(fixture.appStore.lastError, ConnectionProfileError.operationInProgress.localizedDescription)
        fixture.keychain.release()
        try await deletion.value

        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.a.profileID)
        XCTAssertEqual(fixture.appStore.connectionProfiles.map(\.id), [FakeHost.a.profileID, FakeHost.c.profileID])
        XCTAssertEqual(try TokenStore(keychain: fixture.keychain).load(profileID: target.profileID), "")
    }

    func testSlowHostHandshakeDoesNotBlockSwitchingToAnotherHost() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "SupersedeSlowHost")
        defer { fixture.tearDown() }
        fixture.gateway.setBehavior(.b, FakeHostBehavior(hangsHandshake: true))

        var capturedPreviousForSlowSwitch: HostSwitchPreviousHost?
        let slowSwitch = Task { @MainActor in
            try await fixture.store.switchConnectionProfile(id: FakeHost.b.profileID) {
                capturedPreviousForSlowSwitch = $0
            }
        }
        defer { slowSwitch.cancel() }
        try await waitUntil { fixture.gateway.connectCount(.b) == 1 }
        XCTAssertEqual(fixture.store.connectionSwitchTargetProfileID, FakeHost.b.profileID)
        let expectedPrevious = HostSwitchPreviousHost(
            profileID: FakeHost.a.profileID,
            displayName: FakeHost.a.displayName,
            method: .tailscale
        )
        XCTAssertEqual(capturedPreviousForSlowSwitch, expectedPrevious)
        XCTAssertNil(fixture.store.hostSwitchNotice, "切换进行中不发布连接中通知")
        XCTAssertTrue(
            fixture.store.isPreviousHostStillConnected(
                previous: capturedPreviousForSlowSwitch,
                attemptedTargetRoute: .tailscale
            )
        )

        let startedAt = Date()
        let committed: Bool
        do {
            committed = try await fixture.store.switchConnectionProfile(id: FakeHost.c.profileID) { _ in }
        } catch {
            return XCTFail("另一台电脑握手挂起时，改选其他电脑不应被拒绝：\(error)")
        }
        XCTAssertTrue(committed)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 3, "改选不能等满挂起主机的握手时限")
        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.c.profileID)
        XCTAssertEqual(fixture.store.hostSwitchNotice?.previous, expectedPrevious)
        XCTAssertEqual(fixture.store.hostSwitchNotice?.targetRoute, .tailscale)
        XCTAssertEqual(fixture.store.hostSwitchNotice?.thisTimeMethod, .tailscale)
        XCTAssertEqual(fixture.store.hostSwitchNotice?.targetName, FakeHost.c.displayName)
        XCTAssertEqual(fixture.store.hostSwitchNotice?.didSwitch, true)

        do {
            _ = try await slowSwitch.value
            XCTFail("被改选的切换不能提交")
        } catch is CancellationError {
            // 被新选择取代的切换以取消结束，界面不弹失败。
        } catch {
            XCTFail("被改选的切换应以取消结束：\(error)")
        }
        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.c.profileID, "迟到的旧候选不能覆盖新选择")
        XCTAssertFalse(fixture.store.isConnectionSwitchInProgress)
        try await waitUntil { fixture.gateway.openConnectionCount(.b) == 0 }

        let refreshed = await fixture.store.refreshAfterConnectionCommit(maxWait: 2)
        XCTAssertTrue(refreshed)
        XCTAssertEqual(fixture.store.projects.map(\.id), [FakeHost.c.project.id], "工作区目录来自新电脑")
        XCTAssertFalse(fixture.store.sessions.contains { $0.id == FakeHost.a.sessionID })
    }

    func testSwitchPreservesSavedOrderAndRestoresOnlyTheChosenProfile() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "StableSavedOrder")
        defer { fixture.tearDown() }
        let app = fixture.appStore
        let ids = FakeHost.allCases.map(\.profileID)
        let defaults = fixture.defaults
        func reopen() -> AppStore {
            AppStore(defaults: defaults, tokenStore: TokenStore(keychain: fixture.keychain), prefersLocalConnection: false)
        }

        // 依次选中中间、首个档案，重新启动必须按已选 ID 恢复，不能把数组末尾当作当前电脑。
        for host in [FakeHost.b, .a] {
            let changed = try await fixture.store.switchConnectionProfile(id: host.profileID)
            XCTAssertTrue(changed)
            XCTAssertEqual(app.connectionProfiles.map(\.id), ids)
            XCTAssertEqual(AppStore.loadConnectionProfiles(from: defaults).map(\.id), ids)
            XCTAssertEqual(defaults.data(forKey: "agentd.connectionProfiles.v1"),
                           defaults.data(forKey: "agentd.connectionProfiles.v2"))
            let reopened = reopen()
            XCTAssertEqual(reopened.activeConnectionProfileID, host.profileID)
            XCTAssertEqual(reopened.endpoint, host.endpoint)
            XCTAssertTrue(reopened.isConfigured)
        }

        try await fixture.store.deleteConnectionProfile(id: FakeHost.b.profileID)
        XCTAssertEqual(reopen().connectionProfiles.map(\.id), [FakeHost.a.profileID, FakeHost.c.profileID])
        XCTAssertEqual(reopen().activeConnectionProfileID, FakeHost.a.profileID)

        // 待修复或失效的当前档案都不能让其它电脑自动接管。
        let pending = PendingHostCredential(FakeHost.a.profileID, in: defaults)
        pending.begin()
        let interrupted = reopen()
        XCTAssertNil(interrupted.activeConnectionProfileID)
        XCTAssertFalse(interrupted.isConfigured)
        XCTAssertFalse(interrupted.needsStartupCredentialRecovery)
        pending.finish()
        defaults.set(FakeHost.b.profileID, forKey: "agentd.activeConnectionProfileID.v1")
        let missing = reopen()
        XCTAssertNil(missing.activeConnectionProfileID)
        XCTAssertFalse(missing.isConfigured)
    }

    func testCompletedSwitchPublishesOnlySingleSuccessNotice() async throws {
        let loopbackEndpoint = "http://127.0.0.1:8787"
        let fixture = try await makeHostSwitchFixture(testName: "SingleSuccessNotice", initialEndpoint: loopbackEndpoint)
        defer { fixture.tearDown() }
        XCTAssertEqual(fixture.appStore.connectionEndpoint, loopbackEndpoint)
        XCTAssertFalse(fixture.appStore.isUsingLocalConnection)
        fixture.gateway.setBehavior(.c, FakeHostBehavior(initializeDelay: 0.15))

        var publishedNotices: [HostSwitchNotice] = []
        let cancellable = fixture.store.$hostSwitchNotice
            .dropFirst()
            .compactMap { $0 }
            .sink { publishedNotices.append($0) }
        defer { cancellable.cancel() }

        var capturedPrevious: HostSwitchPreviousHost?
        let switchTask = Task { @MainActor in
            try await fixture.store.switchConnectionProfile(id: FakeHost.c.profileID) {
                capturedPrevious = $0
            }
        }
        try await waitUntil { fixture.gateway.connectCount(.c) == 1 }
        XCTAssertNil(fixture.store.hostSwitchNotice, "切换进行中不应发布连接中通知")

        let committed = try await switchTask.value
        XCTAssertTrue(committed)

        let expectedPrevious = HostSwitchPreviousHost(
            profileID: FakeHost.a.profileID,
            displayName: FakeHost.a.displayName,
            method: .local
        )
        XCTAssertEqual(capturedPrevious, expectedPrevious)
        XCTAssertFalse(publishedNotices.contains { !$0.didSwitch }, "切换过程不应发布 didSwitch == false 的通知")
        XCTAssertEqual(publishedNotices.count, 1, "一次完成的切换只应发布一条成功通知")
        let notice = try XCTUnwrap(publishedNotices.first)
        XCTAssertTrue(notice.didSwitch)
        XCTAssertEqual(notice.targetName, FakeHost.c.displayName)
        XCTAssertEqual(notice.targetRoute, .tailscale)
        XCTAssertEqual(notice.thisTimeMethod, .tailscale)
        XCTAssertEqual(notice.previous, expectedPrevious)
    }

    func testLateSettingsRefreshKeepsNewerHostSwitchFailure() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "LateSettingsRefresh")
        defer { fixture.tearDown() }
        let draft = ConnectionSettingsDraft()
        let bRequestID = UUID()
        draft.hostSwitchRequestID = bRequestID
        let committed = try await fixture.store.switchConnectionProfile(id: FakeHost.b.profileID)
        XCTAssertTrue(committed)

        let target = try XCTUnwrap(fixture.appStore.connectionProfiles.first { $0.id == FakeHost.c.profileID })
        try await fixture.appStore.credentialVault.delete(profileID: target.id)
        draft.hostSwitchRequestID = UUID()
        var previousHost: HostSwitchPreviousHost?
        let failure: HostSwitchFailure
        do {
            try await fixture.store.switchConnectionProfile(id: target.id) { previousHost = $0 }
            return XCTFail("C 缺少访问码，不能提交切换")
        } catch {
            XCTAssertEqual(error as? ConnectionProfileError, .missingToken)
            failure = HostSwitchFailure.make(
                targetProfileID: target.id,
                targetName: target.displayName,
                targetRoute: target.routeForHostSwitch,
                targetMethod: HostSwitchConnectionMethod.forHostSwitch(profile: target),
                error: error,
                previous: previousHost,
                previousStillConnected: fixture.store.isPreviousHostStillConnected(
                    previous: previousHost,
                    attemptedTargetRoute: target.routeForHostSwitch
                ),
                hasActiveMimiEntitlement: false
            )
            draft.hostSwitchFailure = failure
            draft.hostSwitchRequestID = nil
        }

        // C 的失败已经展示，再交付 B 的首屏成功结果，走设置页实际使用的错误回写。
        draft.applyCommittedConnectionRefresh(
            didLoad: true,
            route: .tailscale,
            forAddComputer: false,
            switchRequestID: bRequestID,
            error: nil
        )
        XCTAssertEqual(draft.hostSwitchFailure, failure)
    }

    func testSwitchAwayFromSavedIPv6LoopbackShowsPreviousMethodAsLocal() async throws {
        let loopbackEndpoint = "http://[::1]:8787"
        let fixture = try await makeHostSwitchFixture(testName: "SavedIPv6Loopback", initialEndpoint: loopbackEndpoint)
        defer { fixture.tearDown() }
        XCTAssertEqual(fixture.appStore.activeConnectionProfile?.endpoint, loopbackEndpoint)
        XCTAssertEqual(fixture.appStore.connectionEndpoint, loopbackEndpoint)
        XCTAssertFalse(fixture.appStore.isUsingLocalConnection)

        let committed = try await fixture.store.switchConnectionProfile(id: FakeHost.c.profileID) { _ in }
        XCTAssertTrue(committed)
        let previous = try XCTUnwrap(fixture.store.hostSwitchNotice?.previous)
        XCTAssertEqual(previous.profileID, FakeHost.a.profileID)
        XCTAssertEqual(previous.method, .local)
    }

    func testSameNameSwitchAndRenameUseRawProfilesAndLiveDisplayNames() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "SameNameSwitch")
        defer { fixture.tearDown() }
        let app = fixture.appStore
        let store = fixture.store
        let first = FakeHost.a.profileID
        let second = FakeHost.b.profileID
        try app.renameConnectionProfile(id: first, displayName: "Studio")
        try app.renameConnectionProfile(id: second, displayName: "Studio")

        func toast() throws -> InAppToast {
            try XCTUnwrap(OperationFeedbackToastHost.visibleToast(
                in: store, showsHostSwitchNotice: true, inSettingsSheet: false
            ))
        }

        _ = try await store.switchConnectionProfile(id: second) { _ in }
        let numbered = L10n.format("ui.host_switch_completed", "Studio (2)")
        XCTAssertEqual(try toast().title, numbered)
        XCTAssertTrue(try toast().accessibilityAnnouncement.hasPrefix(numbered))
        let current = try XCTUnwrap(app.connectionProfileSettingsModel.current)
        XCTAssertEqual(current.displayName, "Studio (2)")
        XCTAssertEqual(ConnectionProfileRenameRoute(profile: current.profile).initialDisplayName, "Studio")
        let forget = ConnectionCredentialRemovalConfirmation.forgettingCurrent(
            current.profile, displayName: current.displayName
        )
        XCTAssertEqual(forget.target, .current(profileID: second))
        XCTAssertTrue(forget.message.contains("Studio (2)"))

        _ = try await store.switchConnectionProfile(id: first) { _ in }
        XCTAssertEqual(try toast().title, L10n.format("ui.host_switch_completed", "Studio"))
        XCTAssertTrue(try toast().accessibilityAnnouncement.contains("Studio (2)"))
        let saved = try XCTUnwrap(app.connectionProfileSettingsModel.others.first { $0.id == second })
        let deletion = ConnectionCredentialRemovalConfirmation.deletingSavedProfile(
            saved.profile, displayName: saved.displayName
        )
        XCTAssertEqual(deletion.target, .savedProfile(profileID: second))
        XCTAssertTrue(deletion.title.contains("Studio (2)"))
        XCTAssertTrue(deletion.message.contains("Studio (2)"))

        _ = try await store.switchConnectionProfile(id: second) { _ in }
        XCTAssertEqual(try toast().title, numbered)
        let stored = AppStore.loadConnectionProfiles(from: fixture.defaults)
        XCTAssertEqual(stored.map(\.displayName), ["Studio", "Studio", FakeHost.c.displayName])
        try app.renameConnectionProfile(id: first, displayName: "Office")
        XCTAssertEqual(app.connectionProfileSettingsModel.current?.displayName, "Studio")
        XCTAssertNil(app.connectionProfileSettingsModel.current?.methodTitle)
        XCTAssertEqual(try toast().title, L10n.format("ui.host_switch_completed", "Studio"))
        XCTAssertFalse(try toast().accessibilityAnnouncement.contains("(2)"))
        XCTAssertTrue(try toast().accessibilityAnnouncement.contains("Office"))
    }

    func testHostSwitchToastHasOneHostAcrossSettingsSheetDismissal() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "ToastHostHandoff")
        defer { fixture.tearDown() }
        let store = fixture.store
        var settingsSheetIsPresented = true

        func visibleToast(inSettingsSheet: Bool) -> InAppToast? {
            OperationFeedbackToastHost.visibleToast(
                in: store,
                showsHostSwitchNotice: settingsSheetIsPresented == inSettingsSheet,
                inSettingsSheet: inSettingsSheet
            )
        }

        let firstSwitchCommitted = try await store.switchConnectionProfile(id: FakeHost.c.profileID) { _ in }
        XCTAssertTrue(firstSwitchCommitted)
        let oldNotice = try XCTUnwrap(store.hostSwitchNotice)
        let oldToast = try XCTUnwrap(visibleToast(inSettingsSheet: true))
        XCTAssertEqual(oldToast.id, AnyHashable(oldNotice.id))
        XCTAssertNil(visibleToast(inSettingsSheet: false))

        store.setStatusMessage("操作已完成")
        let feedback = try XCTUnwrap(store.operationFeedback)
        XCTAssertEqual(visibleToast(inSettingsSheet: false)?.id, AnyHashable(feedback.id))
        store.dismissOperationFeedback(id: feedback.id)

        // 第一次关闭设置前结束已显示的提示，工作台接手后不能重播。
        let presentedID = try XCTUnwrap(oldToast.id.base as? UUID)
        XCTAssertTrue(OperationFeedbackToastHost.dismissHostSwitchNotice(id: presentedID, in: store))
        settingsSheetIsPresented = false
        XCTAssertNil(visibleToast(inSettingsSheet: false))

        settingsSheetIsPresented = true
        let nextSwitchCommitted = try await store.switchConnectionProfile(id: FakeHost.b.profileID) { _ in
            XCTAssertNil(visibleToast(inSettingsSheet: true))
            settingsSheetIsPresented = false
        }
        XCTAssertTrue(nextSwitchCommitted)
        let newNotice = try XCTUnwrap(store.hostSwitchNotice)
        XCTAssertNotEqual(newNotice.id, presentedID)
        XCTAssertFalse(OperationFeedbackToastHost.dismissHostSwitchNotice(id: presentedID, in: store))
        XCTAssertEqual(visibleToast(inSettingsSheet: false)?.id, AnyHashable(newNotice.id))
        XCTAssertNil(visibleToast(inSettingsSheet: true))
    }

    func testCancellingSlowSwitchKeepsCurrentHost() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "CancelSlowHost")
        defer { fixture.tearDown() }
        fixture.gateway.setBehavior(.b, FakeHostBehavior(hangsHandshake: true))

        var capturedPrevious: HostSwitchPreviousHost?
        let slowSwitch = Task { @MainActor in
            try await fixture.store.switchConnectionProfile(id: FakeHost.b.profileID) {
                capturedPrevious = $0
            }
        }
        defer { slowSwitch.cancel() }
        try await waitUntil { fixture.gateway.connectCount(.b) == 1 }
        XCTAssertTrue(fixture.store.isConnectionSwitchInProgress)
        XCTAssertEqual(
            capturedPrevious,
            HostSwitchPreviousHost(
                profileID: FakeHost.a.profileID,
                displayName: FakeHost.a.displayName,
                method: .tailscale
            )
        )
        XCTAssertNil(fixture.store.hostSwitchNotice, "切换进行中不应显示连接中通知")

        let startedAt = Date()
        fixture.store.cancelConnectionSwitch()
        do {
            _ = try await slowSwitch.value
            XCTFail("取消后不能提交")
        } catch is CancellationError {
            // 用户取消不显示为切换失败。
        } catch {
            XCTFail("取消应以 CancellationError 结束：\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 1, "取消不能等满握手时限")
        XCTAssertFalse(fixture.store.isConnectionSwitchInProgress)
        XCTAssertNil(fixture.store.connectionSwitchTargetProfileID)
        XCTAssertNil(fixture.store.hostSwitchNotice)
        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.a.profileID)
        XCTAssertEqual(fixture.appStore.connectionStatus, .connected(FakeHost.a.displayName))
        XCTAssertEqual(fixture.initialSocket.disconnectCallCount, 0, "取消的候选不能拆掉当前电脑的链路")
        XCTAssertEqual(fixture.store.webSocketStatus, .connected)
        try await waitUntil { fixture.gateway.openConnectionCount(.b) == 0 }
    }

    func testLatestChoiceWinsWhenSeveralArriveWhileOneHostHangs() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "LatestChoiceWins")
        defer { fixture.tearDown() }
        fixture.gateway.setBehavior(.b, FakeHostBehavior(hangsHandshake: true))

        let slowSwitch = Task { @MainActor in
            try await fixture.store.switchConnectionProfile(id: FakeHost.b.profileID)
        }
        defer { slowSwitch.cancel() }
        try await waitUntil { fixture.gateway.connectCount(.b) == 1 }

        // 两次改选在挂起的候选回收前先后到达：只有最后一次（留在 A）生效。
        let staleChoice = Task { @MainActor in
            try await fixture.store.switchConnectionProfile(id: FakeHost.c.profileID)
        }
        let latestChoice = Task { @MainActor in
            try await fixture.store.switchConnectionProfile(id: FakeHost.a.profileID)
        }
        _ = try await latestChoice.value
        do {
            _ = try await staleChoice.value
            XCTFail("被后来的选择取代的请求不能提交")
        } catch is CancellationError {
            // 预期路径。
        } catch {
            XCTFail("被取代的请求应以取消结束：\(error)")
        }
        let slowOutcome = await slowSwitch.result
        XCTAssertThrowsError(try slowOutcome.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.a.profileID)
        XCTAssertFalse(fixture.store.isConnectionSwitchInProgress)
        try await waitUntil {
            fixture.gateway.openConnectionCount(.b) == 0 && fixture.gateway.openConnectionCount(.c) == 0
        }
    }

    func testCancelWhileCommitIsSuspendedKeepsCurrentHost() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "CancelDuringCommit")
        defer { fixture.tearDown() }
        let slowSwitch = try await suspendSwitchInCommit(to: .c, fixture: fixture)
        defer { slowSwitch.cancel() }

        fixture.store.cancelConnectionSwitch()
        fixture.keychain.release()
        do {
            _ = try await slowSwitch.value
            XCTFail("提交途中被取消的切换不能生效")
        } catch is CancellationError {
            // 取消越过提交门之前的最后一次 await 也要生效。
        } catch {
            XCTFail("取消应以 CancellationError 结束：\(error)")
        }
        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.a.profileID)
        XCTAssertEqual(fixture.initialSocket.disconnectCallCount, 0, "被取消的候选不能拆掉当前电脑的链路")
        XCTAssertFalse(fixture.store.isConnectionSwitchInProgress)
        try await waitUntil { fixture.gateway.openConnectionCount(.c) == 0 }
    }

    func testReselectWhileCommitIsSuspendedNeverActivatesSupersededHost() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "ReselectDuringCommit", preparationTimeout: 1.5)
        defer { fixture.tearDown() }
        fixture.gateway.setBehavior(.b, FakeHostBehavior(hangsHandshake: true))
        let slowSwitch = try await suspendSwitchInCommit(to: .c, fixture: fixture)
        defer { slowSwitch.cancel() }

        // 提交 C 停在凭据保管库时改选 B；B 握手挂起、超时失败后应退回 A，而不是留在已被放弃的 C。
        let replacement = Task { @MainActor in
            try await fixture.store.switchConnectionProfile(id: FakeHost.b.profileID)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        fixture.keychain.release()
        let staleOutcome = await slowSwitch.result
        XCTAssertThrowsError(try staleOutcome.get(), "被改选的切换不能提交") {
            XCTAssertTrue($0 is CancellationError, "\($0)")
        }
        let replacementOutcome = await replacement.result
        XCTAssertThrowsError(try replacementOutcome.get(), "B 握手挂起，应在时限内失败")
        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.a.profileID)
        XCTAssertEqual(fixture.initialSocket.disconnectCallCount, 0)
        XCTAssertFalse(fixture.store.isConnectionSwitchInProgress)
    }

    /// 让切换到 `host` 的预热走完，并停在提交里对凭据保管库的 await 上。
    private func suspendSwitchInCommit(
        to host: FakeHost,
        fixture: HostSwitchFixture
    ) async throws -> Task<Bool, Error> {
        fixture.gateway.setBehavior(host, FakeHostBehavior(initializeDelay: 0.3))
        let pendingSwitch = Task { @MainActor in
            try await fixture.store.switchConnectionProfile(id: host.profileID)
        }
        try await waitUntil { fixture.gateway.connectCount(host) == 1 }
        // 预热已读过目标电脑的访问码；用一次未缓存的读取把保管库 actor 占住。
        fixture.keychain.blockReads(account: "agentd-profile.\(FakeHost.a.profileID)")
        let vault = fixture.appStore.credentialVault
        Task.detached { _ = try? await vault.token(for: FakeHost.a.profileID) }
        try await waitUntil { fixture.keychain.isBlocking }
        try await waitUntil { fixture.gateway.initializeAnswerCount(host) == 1 }
        // initialize 应答后预热即结束，提交随即排在被占住的保管库后面。
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.a.profileID, "提交应停在保管库上")
        XCTAssertTrue(fixture.store.isConnectionSwitchInProgress)
        return pendingSwitch
    }

    func testRepeatedSwitchingStaysAvailableWhileOneHostHangs() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "RepeatedSwitching")
        defer { fixture.tearDown() }
        fixture.gateway.setBehavior(.b, FakeHostBehavior(hangsHandshake: true))

        for round in 0..<20 {
            let target: FakeHost = round.isMultiple(of: 2) ? .c : .a
            let other: FakeHost = target == .c ? .a : .c
            var slowSwitch: Task<Bool, Error>?
            if round.isMultiple(of: 5) {
                let attemptsBefore = fixture.gateway.connectCount(.b)
                slowSwitch = Task { @MainActor in
                    try await fixture.store.switchConnectionProfile(id: FakeHost.b.profileID)
                }
                try await waitUntil { fixture.gateway.connectCount(.b) == attemptsBefore + 1 }
            }
            do {
                let committed = try await fixture.store.switchConnectionProfile(id: target.profileID)
                XCTAssertTrue(committed, "第 \(round) 次切换")
            } catch {
                slowSwitch?.cancel()
                return XCTFail("第 \(round) 次切换到 \(target.profileID) 失败：\(error)")
            }
            if let slowSwitch {
                let outcome = await slowSwitch.result
                XCTAssertThrowsError(try outcome.get(), "第 \(round) 次：挂起的候选不能提交") { error in
                    XCTAssertTrue(error is CancellationError, "第 \(round) 次：\(error)")
                }
            }
            XCTAssertEqual(fixture.appStore.activeConnectionProfileID, target.profileID, "第 \(round) 次")
            XCTAssertFalse(fixture.store.isConnectionSwitchInProgress, "第 \(round) 次")
            let refreshed = await fixture.store.refreshAfterConnectionCommit(maxWait: 2)
            XCTAssertTrue(refreshed, "第 \(round) 次刷新")
            // 新配对的电脑没有打开过的工作区时会话列表本就为空（#554），这里核对工作区目录
            // 每次都来自当前电脑，另一台的会话也不会留在列表里。
            XCTAssertEqual(fixture.store.projects.map(\.id), [target.project.id], "第 \(round) 次工作区")
            XCTAssertNil(fixture.store.errorMessage, "第 \(round) 次")
            XCTAssertFalse(fixture.store.sessions.contains { $0.id == other.sessionID }, "第 \(round) 次列表串写")
        }

        // 每次提交都退役上一台的 Bundle，挂起的候选也已关闭：最后只剩当前电脑的一条网关连接。
        try await waitUntil {
            fixture.gateway.openConnectionCount(.a) == 1
                && fixture.gateway.openConnectionCount(.b) == 0
                && fixture.gateway.openConnectionCount(.c) == 0
        }
    }

    func testSlowPreparationDoesNotShortenRequestTimeoutAfterSwitch() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "RequestTimeout", preparationTimeout: 3)
        defer { fixture.tearDown() }
        // 预热 REST 用掉 1.5 秒，只剩约 1.5 秒；提交后的普通请求需要 2.5 秒才返回。
        fixture.gateway.setBehavior(.c, FakeHostBehavior(restDelay: 1.5, rpcDelay: 2.5))

        let committed = try await fixture.store.switchConnectionProfile(id: FakeHost.c.profileID)
        XCTAssertTrue(committed)
        let bundle = try XCTUnwrap(fixture.appStore.activeRuntimeBundle)

        let startedAt = Date()
        do {
            _ = try await bundle.codex.modelOptions()
        } catch {
            return XCTFail("提交后的请求不能沿用预热剩余的几秒作为超时：\(error)")
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(startedAt), 2.4)
    }

    func testHungHandshakeFailsWithinDeadlineAndKeepsCurrentHost() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "HandshakeDeadline", preparationTimeout: 1.5)
        defer { fixture.tearDown() }
        fixture.gateway.setBehavior(.b, FakeHostBehavior(hangsHandshake: true))

        let startedAt = Date()
        var previousHost: HostSwitchPreviousHost?
        do {
            _ = try await fixture.store.switchConnectionProfile(id: FakeHost.b.profileID) { previousHost = $0 }
            XCTFail("握手挂起的电脑不能提交")
        } catch is CancellationError {
            XCTFail("握手超时应作为失败报告，不能当成取消吞掉")
        } catch {
            // 预期：网关 initialize 在预热时限内超时。
        }
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 3, "握手必须受预热总时限约束")
        XCTAssertEqual(fixture.appStore.activeConnectionProfileID, FakeHost.a.profileID)
        XCTAssertEqual(
            previousHost,
            HostSwitchPreviousHost(
                profileID: FakeHost.a.profileID,
                displayName: FakeHost.a.displayName,
                method: .tailscale
            )
        )
        XCTAssertTrue(
            fixture.store.isPreviousHostStillConnected(previous: previousHost, attemptedTargetRoute: .tailscale)
        )
        XCTAssertNil(fixture.store.hostSwitchNotice)
        XCTAssertEqual(fixture.initialSocket.disconnectCallCount, 0, "失败的候选不能拆掉当前电脑的链路")
        XCTAssertEqual(fixture.store.webSocketStatus, .connected)
        XCTAssertFalse(fixture.store.isConnectionSwitchInProgress)
        try await waitUntil { fixture.gateway.openConnectionCount(.b) == 0 }
    }

    func testConnectionMethodNamingTableAndDevicePageConsistency() {
        XCTAssertEqual(HostSwitchConnectionMethod.lan.displayTitle, L10n.text("ui.local_network"))
        XCTAssertEqual(HostSwitchConnectionMethod.tailscale.displayTitle, "Tailscale")
        XCTAssertEqual(HostSwitchConnectionMethod.mimiRelay.displayTitle, L10n.text("ui.managed_subscription_title"))
        XCTAssertEqual(HostSwitchConnectionMethod.builtIn.displayTitle, L10n.text("ui.relay_builtin"))
        XCTAssertEqual(HostSwitchConnectionMethod.https.displayTitle, "HTTPS")
        XCTAssertEqual(
            HostSwitchConnectionMethod.local.displayTitle,
            L10n.text("ui.direct_connection_to_this_machine")
        )
        XCTAssertEqual(
            HostSwitchConnectionMethod.unknown.displayTitle,
            L10n.text("ui.host_switch_method_not_recorded")
        )

        // 设备页区分 Mimi 中转与内置连接，与切换场景共用同一张命名表。
        XCTAssertEqual(
            ManagedConnectionDevicesView.connectionMethodTitle(route: .managedTailcat),
            HostSwitchConnectionMethod.mimiRelay.displayTitle
        )
        XCTAssertEqual(
            ManagedConnectionDevicesView.connectionMethodTitle(route: .customTailcat),
            HostSwitchConnectionMethod.builtIn.displayTitle
        )
        XCTAssertEqual(
            ManagedConnectionDevicesView.connectionMethodTitle(route: .lan),
            HostSwitchConnectionMethod.lan.displayTitle
        )
        XCTAssertEqual(
            ManagedConnectionDevicesView.connectionMethodTitle(route: .tailscale),
            HostSwitchConnectionMethod.tailscale.displayTitle
        )
        XCTAssertEqual(
            ManagedConnectionDevicesView.connectionMethodTitle(route: .https),
            HostSwitchConnectionMethod.https.displayTitle
        )
        XCTAssertEqual(
            ManagedConnectionDevicesView.connectionMethodTitle(route: nil),
            L10n.text("ui.not_connected")
        )
    }

    func testHostSwitchMethodsDistinguishDirectLoopbackFromTailcatProxy() {
        let proxyEndpoint = "http://127.0.0.1:8787"
        let cases: [(route: PreparedConnectionRoute, endpoint: String, method: HostSwitchConnectionMethod)] = [
            (.lan, "http://LOCALHOST:8787", .local),
            (.lan, "http://127.0.0.2:8787", .local),
            (.lan, "http://[::1]:8787", .local),
            (.managedTailcat(address: "tailcat:managed-address"), proxyEndpoint, .mimiRelay),
            (.customTailcat(address: "tailcat:custom-address"), proxyEndpoint, .builtIn),
        ]
        for (route, endpoint, method) in cases {
            let profile = ConnectionProfile(
                id: FakeHost.a.profileID,
                displayName: FakeHost.a.displayName,
                endpoint: endpoint,
                lastSuccessfulAt: nil,
                connectionRoute: route.profileRoute
            )
            XCTAssertEqual(HostSwitchConnectionMethod(preparedRoute: route, activeEndpoint: endpoint), method, endpoint)
            XCTAssertEqual(HostSwitchConnectionMethod.forHostSwitch(profile: profile), method, endpoint)
        }
    }

    func testHostSwitchFailureModelsReachabilityNonReachabilityAndUnknownMethod() {
        let previous = HostSwitchPreviousHost(
            profileID: "mimi",
            displayName: "Mimi",
            method: .mimiRelay
        )

        let reachability = HostSwitchFailure.make(
            targetProfileID: "gaga",
            targetName: "Gaga",
            targetRoute: .tailscale,
            targetMethod: .tailscale,
            error: URLError(.timedOut),
            previous: previous,
            previousStillConnected: true,
            hasActiveMimiEntitlement: false
        )
        XCTAssertEqual(reachability.summary.thisTimeMethod, .tailscale)
        XCTAssertTrue(reachability.summary.thisTimeFailedToConnect)
        XCTAssertEqual(reachability.summary.previous, previous)
        XCTAssertTrue(reachability.summary.previousStillConnected)
        XCTAssertEqual(reachability.guidance, L10n.text("ui.the_current_device_cannot_find_this_mac_at"))
        XCTAssertFalse(reachability.summary.accessibilityText.contains("·"))

        // 非可达性错误不能标记为「没连上」。
        let credentialFailure = HostSwitchFailure.make(
            targetProfileID: "gaga",
            targetName: "Gaga",
            targetRoute: .lan,
            targetMethod: .lan,
            error: ConnectionProfileError.missingToken,
            previous: previous,
            previousStillConnected: false,
            hasActiveMimiEntitlement: false
        )
        XCTAssertEqual(credentialFailure.summary.thisTimeMethod, .lan)
        XCTAssertFalse(credentialFailure.summary.thisTimeFailedToConnect)
        XCTAssertFalse(credentialFailure.summary.previousStillConnected)
        XCTAssertEqual(credentialFailure.guidance, ConnectionProfileError.missingToken.localizedDescription)

        // 切换失败且方式未记录时给通用指引，不回落到局域网 + Tailscale 条件指引。
        let unknownMethodFailure = HostSwitchFailure.make(
            targetProfileID: "gaga",
            targetName: "Gaga",
            targetRoute: nil,
            targetMethod: .unknown,
            error: URLError(.cannotConnectToHost),
            previous: previous,
            previousStillConnected: false,
            hasActiveMimiEntitlement: false
        )
        XCTAssertEqual(unknownMethodFailure.summary.thisTimeMethod, .unknown)
        XCTAssertEqual(
            unknownMethodFailure.summary.thisTimeLine,
            L10n.format("ui.host_switch_this_time", L10n.text("ui.host_switch_method_not_recorded"))
        )
        XCTAssertEqual(
            unknownMethodFailure.guidance,
            L10n.text("ui.please_check_mac_assistant_and_network_connections")
        )

        // 非可达性错误且方式未记录时不能把 Tailcat 当成已开启；Tailcat 路由则应走 Tailcat 对应指引。
        let savedCredentialsError = NSError(
            domain: "HostSwitchSlowHandshakeTests",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: L10n.text("ui.the_connection_credentials_have_been_saved_safely_but")
            ]
        )
        let unknownRouteNonReachability = HostSwitchFailure.make(
            targetProfileID: "gaga",
            targetName: "Gaga",
            targetRoute: nil,
            targetMethod: .unknown,
            error: savedCredentialsError,
            previous: previous,
            previousStillConnected: false,
            hasActiveMimiEntitlement: false
        )
        XCTAssertEqual(
            unknownRouteNonReachability.guidance,
            ConnectionFailureGuidance.message(
                for: savedCredentialsError,
                route: nil,
                tailcatExperimentEnabled: false,
                hasActiveMimiEntitlement: false
            )
        )
        XCTAssertNotEqual(
            unknownRouteNonReachability.guidance,
            L10n.text("ui.connection_credentials_saved_load_failed_tailcat")
        )

        let tailcatRouteNonReachability = HostSwitchFailure.make(
            targetProfileID: "gaga",
            targetName: "Gaga",
            targetRoute: .managedTailcat,
            targetMethod: .mimiRelay,
            error: savedCredentialsError,
            previous: previous,
            previousStillConnected: false,
            hasActiveMimiEntitlement: false
        )
        XCTAssertEqual(
            tailcatRouteNonReachability.guidance,
            ConnectionFailureGuidance.message(
                for: savedCredentialsError,
                route: .managedTailcat,
                tailcatExperimentEnabled: true,
                hasActiveMimiEntitlement: false
            )
        )
    }

    func testPreviousHostStillConnectedRequiresVerifiedWebSocketAndRejectsTailcatToTailcat() async throws {
        let fixture = try await makeHostSwitchFixture(testName: "PreviousStillConnected")
        defer { fixture.tearDown() }
        let directPrevious = HostSwitchPreviousHost(
            profileID: FakeHost.a.profileID,
            displayName: FakeHost.a.displayName,
            method: .tailscale
        )
        XCTAssertTrue(
            fixture.store.isPreviousHostStillConnected(previous: directPrevious, attemptedTargetRoute: .lan)
        )

        let tailcatPrevious = HostSwitchPreviousHost(
            profileID: FakeHost.a.profileID,
            displayName: FakeHost.a.displayName,
            method: .mimiRelay
        )
        XCTAssertFalse(
            fixture.store.isPreviousHostStillConnected(previous: tailcatPrevious, attemptedTargetRoute: .customTailcat),
            "Tailcat 候选准备会先关旧代理，不能对上一台 Tailcat 连接打包票"
        )

        fixture.store.webSocketStatus = .disconnected
        XCTAssertFalse(
            fixture.store.isPreviousHostStillConnected(previous: directPrevious, attemptedTargetRoute: .lan)
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("等待条件超时", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

// MARK: - 假主机

private enum FakeHost: String, CaseIterable {
    case a, b, c

    var profileID: String { "mac-\(rawValue)" }
    var displayName: String { "Mac \(rawValue.uppercased())" }
    var ip: String {
        switch self {
        case .a: return "100.64.0.10"
        case .b: return "100.64.0.20"
        case .c: return "100.64.0.30"
        }
    }
    var endpoint: String { "http://\(ip):8787" }
    var installationID: String { "installation-\(rawValue)" }
    var project: AgentProject { makeProject(id: "proj_host_switch_\(rawValue)") }
    var sessionID: String { "sess_host_switch_\(rawValue)" }
    var session: AgentSession {
        makeSession(id: sessionID, projectID: project.id, title: displayName, status: "running", source: "codex")
    }

    static func matching(host: String?) -> FakeHost? {
        allCases.first { $0.ip == host }
    }
}

private struct FakeHostBehavior {
    var restDelay: TimeInterval = 0
    /// 模拟 TCP 已建立但 HTTP Upgrade 不回：URLSessionWebSocketTask 的 send 一直挂到任务被关闭。
    var hangsHandshake = false
    /// 握手完成后普通 RPC（这里用 model/list）的响应延迟。
    var rpcDelay: TimeInterval = 0
    /// initialize 的响应延迟，给用例留出在预热结束前布置现场的时间。
    var initializeDelay: TimeInterval = 0
}

private final class FakeHostGateway: @unchecked Sendable {
    private let lock = NSLock()
    private var behaviors: [FakeHost: FakeHostBehavior] = [:]
    private var connects: [FakeHost: Int] = [:]
    private var closes: [FakeHost: Int] = [:]
    private var initializeAnswers: [FakeHost: Int] = [:]

    func setBehavior(_ host: FakeHost, _ behavior: FakeHostBehavior) {
        lock.withLock { behaviors[host] = behavior }
    }

    func behavior(_ host: FakeHost?) -> FakeHostBehavior {
        guard let host else { return FakeHostBehavior() }
        return lock.withLock { behaviors[host] ?? FakeHostBehavior() }
    }

    func recordConnect(_ host: FakeHost?) {
        guard let host else { return }
        lock.withLock { connects[host, default: 0] += 1 }
    }

    func recordClose(_ host: FakeHost?) {
        guard let host else { return }
        lock.withLock { closes[host, default: 0] += 1 }
    }

    func connectCount(_ host: FakeHost) -> Int {
        lock.withLock { connects[host] ?? 0 }
    }

    func recordInitializeAnswer(_ host: FakeHost?) {
        guard let host else { return }
        lock.withLock { initializeAnswers[host, default: 0] += 1 }
    }

    func initializeAnswerCount(_ host: FakeHost) -> Int {
        lock.withLock { initializeAnswers[host] ?? 0 }
    }

    func openConnectionCount(_ host: FakeHost) -> Int {
        lock.withLock { (connects[host] ?? 0) - (closes[host] ?? 0) }
    }
}

/// 每条网关连接一个实例；connect 时按 URL 主机决定扮演哪台电脑。
private final class FakeHostGatewayTransport: CodexAppServerTransport, @unchecked Sendable {
    private let gateway: FakeHostGateway
    private let lock = NSLock()
    private var host: FakeHost?
    private var isClosed = false
    private var handshakeWaiters: [CheckedContinuation<Void, Error>] = []
    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    private var iterator: AsyncThrowingStream<String, Error>.Iterator

    init(gateway: FakeHostGateway) {
        self.gateway = gateway
        var captured: AsyncThrowingStream<String, Error>.Continuation?
        let stream = AsyncThrowingStream<String, Error> { captured = $0 }
        continuation = captured!
        iterator = stream.makeAsyncIterator()
    }

    func connect(url: URL, token: String) async throws {
        let host = FakeHost.matching(host: url.host)
        lock.withLock { self.host = host }
        gateway.recordConnect(host)
    }

    func send(_ text: String) async throws {
        let host = lock.withLock { self.host }
        let behavior = gateway.behavior(host)
        if behavior.hangsHandshake {
            try await waitUntilClosed()
        }
        guard let request = try? decodeAppServerRequest(text) else { return }
        let id = try jsonFragment(for: request.id)
        switch request.method {
        case "initialize":
            let continuation = continuation
            let gateway = gateway
            let delay = behavior.initializeDelay
            Task {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                gateway.recordInitializeAnswer(host)
                continuation.yield(#"{"id":\#(id),"result":{"userAgent":"fake-host","platformFamily":"macos"}}"#)
            }
        default:
            let continuation = continuation
            let delay = behavior.rpcDelay
            Task {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                continuation.yield(#"{"id":\#(id),"result":{"data":[],"nextCursor":null}}"#)
            }
        }
    }

    func receive() async throws -> String? {
        try await iterator.next()
    }

    func close() async {
        let (wasClosed, waiters, host) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Error>], FakeHost?) in
            let wasClosed = isClosed
            isClosed = true
            let waiters = handshakeWaiters
            handshakeWaiters.removeAll()
            return (wasClosed, waiters, self.host)
        }
        guard !wasClosed else { return }
        gateway.recordClose(host)
        continuation.finish()
        for waiter in waiters {
            waiter.resume(throwing: URLError(.cancelled))
        }
    }

    private func waitUntilClosed() async throws {
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
            let alreadyClosed = lock.withLock { () -> Bool in
                if isClosed { return true }
                handshakeWaiters.append(waiter)
                return false
            }
            if alreadyClosed {
                waiter.resume(throwing: URLError(.cancelled))
            }
        }
    }
}

/// 假主机的 `/api/version` 与 `/api/app-server/config`，可按主机延迟返回。
private final class FakeHostURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var gateway: FakeHostGateway?
    private var pending: DispatchWorkItem?

    static func install(_ gateway: FakeHostGateway) {
        lock.withLock { self.gateway = gateway }
    }

    static func uninstall(_ gateway: FakeHostGateway) {
        lock.withLock {
            if self.gateway === gateway { self.gateway = nil }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let gateway = Self.lock.withLock { Self.gateway }
        guard let url = request.url, let host = FakeHost.matching(host: url.host), let gateway else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let body: Data
        do {
            body = try Self.responseBody(path: url.path, host: host)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ) else { return }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        pending = work
        DispatchQueue.global().asyncAfter(deadline: .now() + gateway.behavior(host).restDelay, execute: work)
    }

    override func stopLoading() {
        pending?.cancel()
        pending = nil
    }

    private static func responseBody(path: String, host: FakeHost) throws -> Data {
        switch path {
        case "/api/version":
            return try JSONSerialization.data(withJSONObject: [
                "name": "agentd",
                "version": "test",
                "installation_id": host.installationID,
                "platform": "macos",
                "protocol_revision": 2,
                "minimum_client_protocol_revision": 1
            ])
        case "/api/app-server/config":
            return try JSONEncoder().encode(makeDirectAppServerConfig(project: host.project))
        default:
            throw URLError(.fileDoesNotExist)
        }
    }
}

// MARK: - 夹具

private struct HostSwitchFixture {
    let suiteName: String
    let defaults: UserDefaults
    let appStore: AppStore
    let store: SessionStore
    let gateway: FakeHostGateway
    let initialSocket: MockWebSocketClient
    let keychain: GatedKeychainOperations

    func tearDown() {
        keychain.release()
        FakeHostURLProtocol.uninstall(gateway)
        defaults.removePersistentDomain(forName: suiteName)
    }
}

/// 三台已保存的电脑，当前连着 A，且 A 的会话事件 WebSocket 已连接。
@MainActor
private func makeHostSwitchFixture(
    testName: String,
    initialEndpoint: String = FakeHost.a.endpoint,
    preparationTimeout: TimeInterval = 8
) async throws -> HostSwitchFixture {
    let suiteName = "HostSwitchSlowHandshakeTests.\(testName).\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    let profiles = FakeHost.allCases.map { host in
        ConnectionProfile(
            id: host.profileID,
            displayName: host.displayName,
            endpoint: host == .a ? initialEndpoint : host.endpoint,
            lastSuccessfulAt: nil,
            installationID: host.installationID
        )
    }
    defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
    defaults.set(FakeHost.a.profileID, forKey: "agentd.activeConnectionProfileID.v1")
    defaults.set(initialEndpoint, forKey: "agentd.endpoint")
    let storedKeychain = TestKeychainOperations()
    for host in FakeHost.allCases {
        storedKeychain.setData(Data("token-\(host.rawValue)".utf8), account: "agentd-profile.\(host.profileID)")
    }
    let keychain = GatedKeychainOperations(wrapping: storedKeychain)

    let gateway = FakeHostGateway()
    FakeHostURLProtocol.install(gateway)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FakeHostURLProtocol.self]
    let appStore = AppStore(
        defaults: defaults,
        tokenStore: TokenStore(keychain: keychain),
        prefersLocalConnection: false,
        agentAPISession: URLSession(configuration: configuration),
        gatewayTransportFactory: { FakeHostGatewayTransport(gateway: gateway) },
        hostSwitchPreparationTimeout: preparationTimeout
    )
    appStore.connectionStatus = .connected(FakeHost.a.displayName)

    let clients = Dictionary(uniqueKeysWithValues: FakeHost.allCases.map { host in
        (host.profileID, MockSessionStoreClient(projects: [host.project], sessions: [host.session]))
    })
    var sockets: [MockWebSocketClient] = []
    let store = SessionStore(
        appStore: appStore,
        conversationStore: ConversationStore(),
        logStore: LogStore(),
        clientFactory: { [unowned appStore] in
            // 列表永远来自当前电脑：串写会让另一台的会话出现在列表里。
            try XCTUnwrap(clients[appStore.activeConnectionProfileID ?? ""])
        },
        webSocketFactory: {
            let socket = MockWebSocketClient()
            sockets.append(socket)
            return socket
        }
    )
    await store.refreshAll(autoAttach: false)
    store.takeOverSession(FakeHost.a.session)
    await store.selectSession(FakeHost.a.session)
    let socket = try XCTUnwrap(sockets.first)
    socket.emitStatus(.connected)
    try await waitForWebSocketStatus(.connected, store: store)
    return HostSwitchFixture(
        suiteName: suiteName,
        defaults: defaults,
        appStore: appStore,
        store: store,
        gateway: gateway,
        initialSocket: socket,
        keychain: keychain
    )
}

/// 在指定账号的一次 Keychain 操作中暂停 Vault，便于从 MainActor 发起竞争操作。
final class GatedKeychainOperations: KeychainOperating, @unchecked Sendable {
    enum Operation { case read, update, delete }
    private var blockedOperation: Operation = .read
    private let wrapped: TestKeychainOperations
    private let lock = NSLock()
    private var blockedAccount: String?
    private var blockedReadStatus: OSStatus?
    private var rejectedUpdateAccount: String?

    func rejectNextUpdate(profileID: String) {
        lock.withLock { rejectedUpdateAccount = "agentd-profile." + profileID }
    }
    private var gate = DispatchSemaphore(value: 0)
    private var blockingCount = 0

    init(wrapping wrapped: TestKeychainOperations) {
        self.wrapped = wrapped
    }

    var isBlocking: Bool { lock.withLock { blockingCount > 0 } }

    func blockReads(account: String, failingWith status: OSStatus? = nil) {
        block(.read, account: account, failingWith: status)
    }

    func blockMutation(_ operation: Operation, profileID: String) {
        block(operation, account: "agentd-profile." + profileID, failingWith: nil)
    }

    private func block(_ operation: Operation, account: String, failingWith status: OSStatus?) {
        lock.withLock {
            blockedOperation = operation
            blockedAccount = account
            blockedReadStatus = status
            gate = DispatchSemaphore(value: 0)
        }
    }

    func release() {
        let (gate, waiters) = lock.withLock { () -> (DispatchSemaphore, Int) in
            blockedAccount = nil
            return (self.gate, blockingCount)
        }
        for _ in 0..<waiters { gate.signal() }
    }

    private func waitIfBlocked(_ operation: Operation, query: CFDictionary) -> OSStatus? {
        let account = (query as NSDictionary)[kSecAttrAccount as String] as? String
        let read = lock.withLock { () -> (DispatchSemaphore, OSStatus?)? in
            guard let account, account == blockedAccount, blockedOperation == operation else { return nil }
            blockingCount += 1
            return (gate, blockedReadStatus)
        }
        if let (gate, status) = read {
            _ = gate.wait(timeout: .now() + 10)
            lock.withLock { blockingCount -= 1 }
            return status
        }
        return nil
    }

    func copyMatching(_ query: CFDictionary, result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        waitIfBlocked(.read, query: query) ?? wrapped.copyMatching(query, result: result)
    }

    func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus {
        let account = (query as NSDictionary)[kSecAttrAccount as String] as? String
        let reject = lock.withLock {
            guard let account, account == rejectedUpdateAccount else { return false }
            rejectedUpdateAccount = nil
            return true
        }
        if reject { return errSecInteractionNotAllowed }
        return waitIfBlocked(.update, query: query) ?? wrapped.update(query, attributesToUpdate: attributesToUpdate)
    }

    func add(_ attributes: CFDictionary) -> OSStatus { wrapped.add(attributes) }

    func delete(_ query: CFDictionary) -> OSStatus {
        waitIfBlocked(.delete, query: query) ?? wrapped.delete(query)
    }
}
