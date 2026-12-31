import Combine
import XCTest
@testable import MimiRemote

@MainActor
final class WorkspaceHostBoundaryTests: XCTestCase {
    func testWorkspaceNormalizationKeepsProtectedDirectoryNamesDistinct() {
        for suffix in [" ", "  ", "\t", "\r\n", "\u{00a0}", "\u{200b}", "\u{3000}", " \u{200b}"] {
            for (base, separator) in [("/demo/Project", "/"), (#"C:\demo\Project"#, #"\"#),
                                       (#"\\host\share\Project"#, #"\"#), ("D:/demo/Project", "/")] {
                let protected = base + suffix + separator
                var path = protected
                for _ in 0..<3 {
                    path = WorkspacePathIdentity.normalizedPath(path)
                    XCTAssertEqual(path, protected)
                }
                XCTAssertEqual(WorkspacePathIdentity.normalizedPath(base + suffix), protected)
                XCTAssertEqual(WorkspacePathIdentity.normalizedPath(base + separator), base)
            }
        }
        XCTAssertEqual(WorkspacePathIdentity.normalizedPath("/tmp/a/./b /x/../"), "/private/tmp/a/b /")
        XCTAssertEqual(WorkspacePathIdentity.normalizedPath("  /demo/Project/  "), "/demo/Project")
        XCTAssertEqual(WorkspacePathIdentity.normalizedPath(" \t\n"), "")
    }

    func testDirectoryTrailKeepsWhitespaceRootAndDirectParent() async throws {
        for suffix in [" ", "\t", "\u{200b}", "\u{3000}"] {
            let root = "/demo/Team" + suffix
            for listed in [root, root + "/"] {
                try await checkDirectoryTrail(initial: listed, parent: listed, expected: root)
            }
        }
    }

    func testDirectoryTrailReturnsToExactParentOutsideDefaultRoot() async throws {
        for suffix in [" ", "\u{200b}"] {
            let parent = "/allowed/Team" + suffix
            try await checkDirectoryTrail(initial: "/other", parent: parent + "/", expected: parent)
        }
        try await checkDirectoryTrail(initial: "/", parent: "/", expected: "/")
    }

    private func checkDirectoryTrail(initial: String, parent: String, expected: String) async throws {
        let requested = expected == "/" ? "/" : expected + "/"
        let child = requested + "Nested"
        let root = DirectoryListResponse(path: initial, parentPath: nil, entries: [], truncated: false)
        let nested = DirectoryListResponse(path: child, parentPath: parent, entries: [], truncated: false)
        let direct = DirectoryListResponse(path: requested, parentPath: nil, entries: [], truncated: false)
        let client = MockSessionStoreClient(projects: [], sessions: [], directoryListResults: [
            "": .success(root), child: .success(nested), requested: .success(direct),
        ])
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        let model = OpenWorkspaceSheetModel()
        model.attach(sessionStore: store)
        await model.startInitialBrowseIfNeeded()
        XCTAssertEqual(model.browseRootPath, initial == parent ? expected : initial)
        XCTAssertEqual(model.browsePath, initial == parent ? requested : initial)
        XCTAssertNil(model.browseParentPath)
        await model.browse(to: child)
        XCTAssertEqual(model.browsePath, child)
        let target = try XCTUnwrap(model.browseParentPath)
        XCTAssertEqual(target, expected)
        await model.browse(to: target)
        XCTAssertEqual(client.requestedDirectoryPaths, ["", child, requested])
        XCTAssertEqual(model.browsePath, requested)
        XCTAssertNil(model.browseParentPath)
    }

    func testBrowseReopenKeepsWhitespaceDirectoryAndSiblingSeparate() async throws {
        let suite = "WorkspacePathTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = makeIsolatedAppStore()
        let plain = AgentWorkspace(id: "ws_plain", name: "Project", path: "/demo/Project")
        let target = AgentWorkspace(
            id: "ws_space", name: "Project ", path: "/demo/Project /",
            rootProjectID: "space-root", rootProjectPath: "/demo/Project /"
        )
        let listing = DirectoryListResponse(path: target.path, parentPath: "/demo", entries: [], truncated: false)
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            resolveResults: [plain.path: .success(plain), target.path: .success(target)],
            directoryListResults: [target.path: .success(listing)]
        )
        let recent = RecentWorkspaceStore(defaults: defaults)
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }
        )
        _ = store.rememberWorkspace(plain)
        let model = OpenWorkspaceSheetModel()
        model.attach(sessionStore: store)
        await model.browse(to: target.path)
        let opened = await model.openCurrentBrowsePath()
        XCTAssertEqual(opened, target.id)
        XCTAssertEqual(store.selectedProject?.path, target.path)
        XCTAssertEqual(store.workspaceForPath("/demo/Project ")?.id, target.id)
        XCTAssertEqual(store.workspaceForPath("/demo/Project /src")?.id, target.id)
        XCTAssertEqual(store.workspaceForPath(plain.path)?.id, plain.id)
        XCTAssertEqual(store.standardizedSessionListPath("/demo/Project "), target.path)
        XCTAssertEqual(
            store.notificationProjectID(threadID: "unknown", cwd: "/demo/Project ", scopeID: nil, projectID: ""),
            target.id
        )

        let reloaded = RecentWorkspaceStore(defaults: defaults)
        let restored = reloaded.loadReconciled(profileID: app.notificationRoutingProfileID)
        XCTAssertTrue(restored.replacedWorkspaceIDs.isEmpty)
        XCTAssertEqual(Set(restored.workspaces.map(\.id)), [plain.id, target.id])
        let saved = try XCTUnwrap(restored.workspaces.first { $0.id == target.id })
        XCTAssertEqual(saved.path, target.path)
        XCTAssertEqual(saved.rootProjectPath, target.rootProjectPath)
        let reopened = await store.openWorkspace(project: saved.project)
        XCTAssertTrue(reopened)
        XCTAssertEqual(client.requestedResolvePaths, [target.path, target.path])
        XCTAssertEqual(store.selectedProjectID, target.id)
    }

    func testOpenWorkspaceSheetHidesRequestDetailsButKeepsAuthorizationHint() async {
        let requestPath = "/tmp/request-failure"
        let authorizationPath = "/tmp/outside-scope"
        let client = MockSessionStoreClient(
            projects: [],
            sessions: [],
            resolveResults: [
                requestPath: .failure(AgentAPIError.server(status: 500, message: "Synthetic backend detail")),
                authorizationPath: .failure(AgentAPIError.server(status: 403, message: "outside allowlist")),
            ]
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        let model = OpenWorkspaceSheetModel()
        model.attach(sessionStore: store)

        let requestResult = await model.open(path: requestPath)
        XCTAssertNil(requestResult)
        XCTAssertEqual(model.localError, L10n.text("ui.error_host_error"))

        let authorizationResult = await model.open(path: authorizationPath)
        XCTAssertNil(authorizationResult)
        XCTAssertEqual(
            model.localError,
            L10n.format("ui.value_is_not_yet_within_the_authorized_scope", authorizationPath)
        )
    }

    func testExplicitCancelRevokesWorkspaceOpenBeforeViewTaskIsCancelled() async {
        for lateError in [nil, URLError(.timedOut)] {
            let workspace = AgentWorkspace(project: makeProject(id: "cancelled-workspace"))
            let resolver = InitialLibrarySleepGate()
            let client = MockSessionStoreClient(projects: [], sessions: [], resolveWorkspaceHandler: { _ in
                await resolver.wait(0)
                XCTAssertFalse(Task.isCancelled, "The resolver still owns a live task when its result arrives")
                if let lateError { throw lateError }
                return workspace
            })
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }
            )
            let model = OpenWorkspaceSheetModel()
            model.attach(sessionStore: store)
            let opening = Task { await model.open(path: workspace.path) }
            await resolver.waitUntilStarted()
            XCTAssertTrue(model.isOpening)
            XCTAssertTrue(model.cancelOpenBeforeCommit())
            XCTAssertFalse(model.isOpening)
            await resolver.release()

            let result = await opening.value
            XCTAssertNil(result)
            XCTAssertFalse(model.isOpenCommitted)
            XCTAssertNil(model.localError)
            XCTAssertNil(store.errorMessage)
            XCTAssertNil(store.selectedProjectID)
            XCTAssertTrue(store.recentWorkspaces.isEmpty)
        }
    }

    func testOpenWorkspaceSheetRetriesCancelledInitialBrowseOnReappearance() async {
        let response = DirectoryListResponse(path: "/tmp/workspaces", parentPath: nil, entries: [], truncated: false)
        for error in [CancellationError(), URLError(.cancelled)] as [Error] {
            let cancelledClient = MockSessionStoreClient(projects: [], sessions: [], directoryListResults: ["": .failure(error)])
            let readyClient = MockSessionStoreClient(projects: [], sessions: [], directoryListResults: ["": .success(response)])
            var client = cancelledClient
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }
            )
            let model = OpenWorkspaceSheetModel()
            model.attach(sessionStore: store)
            model.updateManualPath("/tmp/draft")
            await model.startInitialBrowseIfNeeded()
            XCTAssertEqual(cancelledClient.requestedDirectoryPaths, [""])
            XCTAssertNil(model.browsePath)
            XCTAssertNil(model.browseFailure)

            client = readyClient
            await model.retryBrowse()
            XCTAssertTrue(readyClient.requestedDirectoryPaths.isEmpty)
            await model.startInitialBrowseIfNeeded()
            await model.startInitialBrowseIfNeeded()
            XCTAssertEqual(readyClient.requestedDirectoryPaths, [""])
            XCTAssertEqual(model.browsePath, response.path)
            XCTAssertEqual(model.path, "/tmp/draft")
        }
    }

    func testOpenWorkspaceSheetPresentsReadableDirectoryBrowseFailures() async {
        let decodingError = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Synthetic decoding detail"))
        let cases: [(path: String, error: Error, messageKey: String)] = [
            ("/offline", URLError(.notConnectedToInternet), "ui.connection_diagnosis_no_network"),
            ("/timeout", URLError(.timedOut), "ui.error_timed_out"),
            ("/server", AgentAPIError.server(status: 500, message: "Synthetic HTTP response"), "ui.error_host_error"),
            ("/decoding", AgentAPIError.decoding(decodingError), "ui.error_invalid_response"),
            ("/forbidden", AgentAPIError.server(status: 403, message: "path outside scope"),
             "ui.the_directory_is_not_within_authorization_scope_or"),
            ("/missing-endpoint", AgentAPIError.server(status: 404, message: "not found"),
             "ui.the_current_agentd_version_does_not_support_directory"),
            ("/unsupported-method", AgentAPIError.server(status: 405, message: "method not allowed"),
             "ui.the_current_agentd_version_does_not_support_directory"),
        ]
        let results: [String: Result<DirectoryListResponse, Error>] = Dictionary(
            uniqueKeysWithValues: cases.map { ($0.path, .failure($0.error)) }
        )
        let client = MockSessionStoreClient(projects: [], sessions: [], directoryListResults: results)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        let model = OpenWorkspaceSheetModel()
        model.attach(sessionStore: store)

        for (path, _, messageKey) in cases {
            await model.browse(to: path)
            XCTAssertEqual(model.browseFailure?.target, path)
            XCTAssertEqual(model.browseFailure?.message, L10n.text(messageKey), messageKey)
        }
    }

    func testOpenWorkspaceSheetRetriesTheChildDirectoryThatFailed() async {
        let parent = DirectoryListResponse(path: "/tmp/workspaces", parentPath: nil, entries: [], truncated: false)
        let child = DirectoryListResponse(path: "/tmp/workspaces/child", parentPath: parent.path, entries: [], truncated: false)
        let timedOut = MockSessionStoreClient(projects: [], sessions: [], directoryListResults: [
            "": .success(parent),
            child.path: .failure(URLError(.timedOut)),
        ])
        let ready = MockSessionStoreClient(projects: [], sessions: [], directoryListResults: [
            parent.path: .success(parent),
            child.path: .success(child),
        ])
        var client = timedOut
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        let model = OpenWorkspaceSheetModel()
        model.attach(sessionStore: store)
        model.updateManualPath("/tmp/draft")

        await model.startInitialBrowseIfNeeded()
        await model.browse(to: child.path)
        XCTAssertEqual(timedOut.requestedDirectoryPaths, ["", child.path])
        XCTAssertEqual(model.browsePath, parent.path)
        XCTAssertNotNil(model.browseFailure)

        client = ready
        await model.retryBrowse()
        await model.retryBrowse()
        XCTAssertEqual(ready.requestedDirectoryPaths, [child.path])
        XCTAssertEqual(model.browsePath, child.path)
        XCTAssertEqual(model.path, "/tmp/draft")
        XCTAssertNil(model.browseFailure)
    }

    func testOpenWorkspaceSheetRetriesFailedInitialBrowseAtDefaultRoot() async {
        let response = DirectoryListResponse(path: "/tmp/workspaces", parentPath: nil, entries: [], truncated: false)
        let timedOut = MockSessionStoreClient(projects: [], sessions: [], directoryListResults: [
            "": .failure(URLError(.timedOut)),
        ])
        let ready = MockSessionStoreClient(projects: [], sessions: [], directoryListResults: ["": .success(response)])
        var client = timedOut
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        let model = OpenWorkspaceSheetModel()
        model.attach(sessionStore: store)

        await model.startInitialBrowseIfNeeded()
        XCTAssertNil(model.browsePath)
        XCTAssertNotNil(model.browseFailure)

        client = ready
        await model.retryBrowse()
        XCTAssertEqual(ready.requestedDirectoryPaths, [""])
        XCTAssertEqual(model.browsePath, response.path)
        XCTAssertNil(model.browseFailure)
    }

    private let root = AgentProject(id: "root", name: "Root", path: "/tmp/root")

    func testCommittedConnectionCatalogCancellationDoesNotRetryOrPublishFailure() async throws {
        let appStore = makeIsolatedAppStore()
        try await switchHost(appStore)
        let committedScope = appStore.activeHostScope
        let committedStatus = appStore.connectionStatus
        let host = WorkspaceHostProbe(projects: [])
        host.projectHandler = { [weak host] in
            XCTAssertFalse(Task.isCancelled)
            if host?.projectRequests == 1 { throw URLError(.cancelled) }
            return []
        }
        var retryDelays: [UInt64] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            workspaceHostClientFactory: { host },
            sessionListSleep: { delay in
                if delay < 3_000_000_000 { retryDelays.append(delay) }
            }
        )
        var errors: [String] = []
        let observation = store.$errorMessage.compactMap { $0 }.sink { errors.append($0) }
        defer { observation.cancel() }

        let didLoad = await store.refreshAfterConnectionCommit(maxWait: 10)

        XCTAssertFalse(didLoad)
        XCTAssertEqual(host.projectRequests, 1)
        XCTAssertTrue(retryDelays.isEmpty)
        XCTAssertTrue(errors.isEmpty)
        XCTAssertNil(appStore.lastError)
        XCTAssertEqual(appStore.activeHostScope, committedScope)
        XCTAssertEqual(appStore.connectionStatus, committedStatus)
        XCTAssertTrue(appStore.isConfigured)
    }

    func testCommittedConnectionFirstSessionPageCancellationDoesNotReportLoaded() async throws {
        let appStore = makeIsolatedAppStore()
        try await switchHost(appStore)
        let committedScope = appStore.activeHostScope
        let committedStatus = appStore.connectionStatus
        let libraryRequest = expectation(description: "取消首屏后不会启动全局会话库遍历")
        libraryRequest.isInverted = true
        libraryRequest.assertForOverFulfill = false
        let client = MockSessionStoreClient(
            projects: [root],
            sessions: [],
            workspaceSessionsError: [root.id: URLError(.cancelled)],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in
                libraryRequest.fulfill()
                return SessionsPage(sessions: [])
            }
        )
        let host = WorkspaceHostProbe(projects: [root])
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            workspaceHostClientFactory: { host },
            sessionListSleep: { _ in }
        )
        _ = store.rememberWorkspace(AgentWorkspace(project: root))

        let didLoad = await store.refreshAfterConnectionCommit(maxWait: 10)

        XCTAssertFalse(didLoad)
        XCTAssertEqual(host.projectRequests, 1)
        XCTAssertTrue(client.requestedWorkspaceIDs.contains(root.id))
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(appStore.lastError)
        XCTAssertEqual(appStore.activeHostScope, committedScope)
        XCTAssertEqual(appStore.connectionStatus, committedStatus)
        XCTAssertTrue(appStore.isConfigured)
        await fulfillment(of: [libraryRequest], timeout: 0.75)
        XCTAssertEqual(client.requestedWorkspaceIDs, [root.id])
    }

    func testCommittedConnectionRefreshDoesNotReportLoadedAfterHostReplacement() async throws {
        let appStore = makeIsolatedAppStore()
        let oldScope = appStore.activeHostScope
        let oldHost = WorkspaceHostProbe(projects: [])
        let newHost = WorkspaceHostProbe(projects: [])
        let oldCatalog = PreparedConnectionGate()
        let newCatalog = PreparedConnectionGate()
        oldHost.projectHandler = {
            await oldCatalog.wait()
            throw URLError(.timedOut)
        }
        newHost.projectHandler = {
            await newCatalog.wait()
            return []
        }
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            workspaceHostClientFactory: { appStore.activeHostScope == oldScope ? oldHost : newHost },
            sessionListSleep: { _ in }
        )
        defer {
            Task {
                await oldCatalog.release()
                await newCatalog.release()
            }
        }

        let oldRefresh = Task { await store.refreshAfterConnectionCommitOutcome(maxWait: 0) }
        await oldCatalog.waitUntilStarted()
        try await switchHost(appStore)
        store.clearConnectionData()

        let newRefresh = Task { await store.refreshAfterConnectionCommitOutcome(maxWait: 0) }
        await newCatalog.waitUntilStarted()
        XCTAssertTrue(store.isLoading)
        await oldCatalog.release()
        let oldOutcome = await oldRefresh.value

        XCTAssertEqual(oldOutcome, .cancelled)
        XCTAssertTrue(store.isLoading, "迟到的旧刷新不能隐藏新电脑的加载状态")
        XCTAssertEqual(oldHost.projectRequests, 1)
        XCTAssertNotEqual(appStore.activeHostScope, oldScope)
        XCTAssertTrue(appStore.connectionStatus.isConnected)
        XCTAssertNil(appStore.lastError)
        XCTAssertNil(store.errorMessage)

        await newCatalog.release()
        let newOutcome = await newRefresh.value
        XCTAssertEqual(newOutcome, .loaded)
        XCTAssertEqual(newHost.projectRequests, 1)
        XCTAssertFalse(store.isLoading)
    }

    func testCommittedConnectionRefreshReportsCurrentCredentialRejection() async throws {
        let appStore = makeIsolatedAppStore()
        try await switchHost(appStore)
        let scope = ConnectionProbeScope(appStore)
        let host = WorkspaceHostProbe(projects: [])
        host.projectHandler = { throw AgentAPIError.credentialsInvalid(status: 401) }
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            workspaceHostClientFactory: { host },
            sessionListSleep: { _ in XCTFail("当前凭据被拒时不应重试") }
        )

        let outcome = await store.refreshAfterConnectionCommitOutcome(maxWait: 10)

        let message = ConnectionTerminationStatus.credentialsInvalid.message
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(ConnectionProbeScope(appStore), scope)
        XCTAssertEqual(host.projectRequests, 1)
        XCTAssertEqual(store.connectionTermination, .credentialsInvalid)
        XCTAssertEqual(appStore.lastError, message)
        XCTAssertEqual(store.errorMessage, message)
    }

    func testCommittedConnectionRefreshDropsOldFailureAfterAvailabilityRecheck() async throws {
        let appStore = makeIsolatedAppStore()
        let oldScope = appStore.activeHostScope
        let workspace = AgentWorkspace(project: root)
        var availabilityChecks = 0
        let client = MockSessionStoreClient(
            projects: [root],
            sessions: [],
            workspaceSessionsError: [root.id: URLError(.timedOut)],
            resolveWorkspaceHandler: { _ in
                availabilityChecks += 1
                try await self.switchHost(appStore)
                return workspace
            }
        )
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            sessionListSleep: { _ in }
        )
        _ = store.rememberWorkspace(workspace)

        let outcome = await store.refreshAfterConnectionCommitOutcome(maxWait: 0)

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(availabilityChecks, 1)
        XCTAssertNotEqual(appStore.activeHostScope, oldScope)
        XCTAssertTrue(appStore.connectionStatus.isConnected)
        XCTAssertNil(appStore.lastError)
        XCTAssertNil(store.errorMessage)
    }

    func testCommittedConnectionCancellationDuringAvailabilityRecheckDoesNotPublishFailure() async throws {
        let appStore = makeIsolatedAppStore()
        try await switchHost(appStore)
        let status = appStore.connectionStatus
        let workspace = AgentWorkspace(project: root)
        let availability = PreparedConnectionGate()
        let client = MockSessionStoreClient(
            projects: [root],
            sessions: [],
            workspaceSessionsError: [root.id: URLError(.timedOut)],
            resolveWorkspaceHandler: { _ in
                await availability.wait()
                return workspace
            }
        )
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            sessionListSleep: { _ in }
        )
        _ = store.rememberWorkspace(workspace)
        let refresh = Task { await store.refreshAfterConnectionCommitOutcome(maxWait: 0) }
        await availability.waitUntilStarted()
        refresh.cancel()
        await availability.release()
        let outcome = await refresh.value

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(appStore.lastError)
        XCTAssertEqual(appStore.connectionStatus, status)
    }

    func testCompletedFirstLoadKeepsLibraryRefreshAfterSuccessOrNetworkFailure() async throws {
        for pageError in [nil, URLError(.timedOut)] {
            let appStore = makeIsolatedAppStore()
            try await switchHost(appStore)
            let workspace = AgentWorkspace(project: root)
            let libraryRequest = expectation(description: "目录已加载时仍会启动全局会话库遍历")
            libraryRequest.assertForOverFulfill = false
            let client = MockSessionStoreClient(
                projects: [root],
                sessions: [],
                workspaceSessionsError: pageError.map { [root.id: $0] } ?? [:],
                resolveWorkspaceHandler: { _ in workspace },
                controlledGlobalSessionsByRuntimeHandler: { _, _, _ in
                    libraryRequest.fulfill()
                    return SessionsPage(sessions: [])
                }
            )
            let store = SessionStore(
                appStore: appStore,
                conversationStore: ConversationStore(),
                logStore: LogStore(),
                clientFactory: { client },
                sessionListSleep: { _ in }
            )
            _ = store.rememberWorkspace(workspace)

            let outcome = await store.refreshAfterConnectionCommitOutcome(maxWait: 0)

            XCTAssertEqual(outcome, pageError == nil ? .loaded : .failed)
            await fulfillment(of: [libraryRequest], timeout: 3)
        }
    }

    func testHostBoundaryClearsUnmountedComposerDeliveryOverride() {
        let (store, session, _) = paginationFixture()
        let scope = ComposerDraftScopeKey.session(session.id)
        let context = RunningTurnDeliveryContext(turnID: "active-turn", canGuide: true)
        store.composerDeliverySelectionCache.save(.queued, for: scope, context: context, default: .guided)
        let oldRevision = store.composerDeliverySelectionCache.revision

        store.clearConnectionData()

        XCTAssertNil(store.composerDeliverySelectionCache.selection(for: scope, context: context, default: .guided))
        XCTAssertGreaterThan(store.composerDeliverySelectionCache.revision, oldRevision)
    }

    func testHistoryLoadingFeedbackIgnoresRepeatedShowAndHide() {
        let (store, session, _) = paginationFixture()
        var changes: [Set<SessionID>] = []
        let observation = store.$visibleHistoryLoadingSessionIDs.dropFirst().sink { changes.append($0) }
        defer { observation.cancel() }

        XCTAssertFalse(store.isShowingHistoryLoading(sessionID: nil))
        store.showHistoryLoading(sessionID: session.id)
        store.showHistoryLoading(sessionID: session.id)
        store.hideHistoryLoading(sessionID: "unrelated-session")
        XCTAssertTrue(store.isShowingHistoryLoading(sessionID: session.id))
        store.hideHistoryLoading(sessionID: session.id)
        store.hideHistoryLoading(sessionID: session.id)

        XCTAssertEqual(changes, [Set([session.id]), Set<SessionID>()], "重复 waiter 只发布一次开始和一次结束")
    }

    func testImageCopiesRevalidatePermissionVariantAndMissingFiles() async throws {
        let host = WorkspaceHostProbe(projects: [])
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            workspaceHostClientFactory: { host }
        )
        let path = "/fixture/\(UUID().uuidString).png"
        let bytes = Data("preview".utf8)
        let payload = FileReadResponse(path: path, name: URL(fileURLWithPath: path).lastPathComponent,
                                       contentType: "image/png", size: Int64(bytes.count), contentBase64: bytes.base64EncodedString())
        var versions: [String?] = []
        host.imageHandler = { requestedPath, variant, version in
            XCTAssertEqual(requestedPath, path)
            versions.append(version)
            var response = payload
            response.originalByteCount = variant == .preview ? 100 : nil
            return version.map { .unchanged(version: $0) } ?? .content(response, version: "v1")
        }
        let first = try await store.previewImageFile(path: path, variant: .preview)
        let again = try await store.previewImageFile(path: path, variant: .preview)
        XCTAssertEqual(first, again)
        XCTAssertFalse(first.isOriginal)
        XCTAssertEqual(versions, [nil, "v1"])

        let original = try await store.previewImageFile(path: path, variant: .original)
        XCTAssertTrue(original.isOriginal)
        XCTAssertEqual(versions, [nil, "v1", nil])
        try FileManager.default.removeItem(at: first.url)
        let recovered = try await store.previewImageFile(path: path, variant: .preview)
        XCTAssertEqual(try Data(contentsOf: recovered.url), bytes)
        XCTAssertEqual(versions, [nil, "v1", nil, "v1", nil])
        host.imageHandler = { _, _, version in
            XCTAssertEqual(version, "v1")
            throw AgentAPIError.server(status: 403, message: "denied")
        }
        do {
            _ = try await store.previewImageFile(path: path, variant: .preview)
            XCTFail("A cached copy cannot replace fresh authorization")
        } catch AgentAPIError.server(let status, _) {
            XCTAssertEqual(status, 403)
        }
    }

    func testOriginalReturnedForPreviewCanBeAuthorizedForSharingWithoutAnotherBody() async throws {
        let host = WorkspaceHostProbe(projects: [])
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            workspaceHostClientFactory: { host }
        )
        let path = "/fixture/unchanged.png"
        let payload = FileReadResponse(path: path, name: "unchanged.png", contentType: "image/png", size: 1, contentBase64: "YQ==")
        var requests: [FileImageVariant] = []
        host.imageHandler = { _, variant, version in
            requests.append(variant)
            switch variant {
            case .preview:
                XCTAssertNil(version)
                return .content(payload, version: "identical")
            case .original:
                XCTAssertEqual(version, "identical")
                return .unchanged(version: "identical")
            }
        }
        let preview = try await store.previewImageFile(path: path, variant: .preview)
        let original = try await store.previewImageFile(path: path, variant: .original)
        XCTAssertEqual(requests, [.preview, .original])
        XCTAssertTrue(preview.isOriginal)
        XCTAssertEqual(original, preview)
    }

    func testOverlappingImageReadsWaitForBodyThenRevalidateTheirOwnAccess() async throws {
        let host = WorkspaceHostProbe(projects: [])
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            workspaceHostClientFactory: { host }
        )
        let path = "/fixture/overlap.png"
        let firstEntered = expectation(description: "File body is in flight")
        let secondEntered = expectation(description: "Another consumer asks for the same image")
        var releaseFirst: CheckedContinuation<Void, Never>?
        var versions: [String?] = []
        host.imageHandler = { _, _, version in
            versions.append(version)
            if versions.count == 1 {
                await withCheckedContinuation {
                    releaseFirst = $0
                    firstEntered.fulfill()
                }
                return .content(FileReadResponse(path: path, name: "overlap.png", contentType: "image/png",
                                                 size: 1, contentBase64: "YQ=="), version: "v1")
            }
            throw AgentAPIError.server(status: 403, message: "access changed")
        }
        let first = Task { try await store.previewImageFile(path: path, variant: .preview) }
        await fulfillment(of: [firstEntered], timeout: 3)
        let release = try XCTUnwrap(releaseFirst)
        let second = Task {
            secondEntered.fulfill()
            return try await store.previewImageFile(path: path, variant: .preview)
        }
        await fulfillment(of: [secondEntered], timeout: 3)
        release.resume()
        let copy = try await first.value
        XCTAssertTrue(copy.isOriginal)
        do {
            _ = try await second.value
            XCTFail("The second request must revalidate its own access")
        } catch AgentAPIError.server(let status, _) {
            XCTAssertEqual(status, 403)
        }
        XCTAssertEqual(versions, [nil, "v1"])
    }

    func testWorkspaceBootstrapCatalogAndWorktreeListDoNotCreateSessionRuntime() async throws {
        let host = WorkspaceHostProbe(projects: [root])
        var sessionClientCreations = 0
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: {
                sessionClientCreations += 1
                throw AgentAPIError.invalidResponse
            },
            workspaceHostClientFactory: { host }
        )

        try await store.refreshWorkspaceCatalog()
        await store.refreshManagedWorktrees()
        await store.refreshAll()

        XCTAssertEqual(sessionClientCreations, 0)
        XCTAssertEqual(host.projectRequests, 2)
        XCTAssertEqual(host.worktreeListRequests, 1)
        XCTAssertEqual(store.projects, [root])
    }

    func testOldHostWorktreeCreateCannotWriteNewHostWorkspaceState() async throws {
        let appStore = makeIsolatedAppStore()
        let gate = WorkspaceCreateResponseGate()
        let host = WorkspaceHostProbe(projects: [root])
        host.createHandler = { await gate.waitForResponse() }
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { throw AgentAPIError.invalidResponse },
            workspaceHostClientFactory: { host }
        )

        let task = Task { await store.createWorktreeAndOpen(project: root) }
        await gate.waitForRequest()
        let oldScope = appStore.activeHostScope
        try await switchHost(appStore)
        XCTAssertNotEqual(appStore.activeHostScope, oldScope)
        store.clearConnectionData()
        gate.finish(worktreeResponse())

        let result = await task.value
        XCTAssertFalse(result)
        XCTAssertNil(store.workspacesByID["old-worktree"])
        XCTAssertTrue(store.managedWorktrees.isEmpty)
    }

    func testOldHostWorktreeListCannotReplaceCurrentDataOrLoading() async throws {
        let appStore = makeIsolatedAppStore()
        let host = WorkspaceHostProbe(projects: [root])
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { throw AgentAPIError.invalidResponse },
            workspaceHostClientFactory: { host }
        )
        host.listHandler = {
            try await self.switchHost(appStore)
            store.clearConnectionData()
            store.worktreeErrorMessage = "new-host-error"
            store.isRefreshingWorktrees = true
            let response = self.worktreeResponse()
            return [WorktreeListItem(workspace: response.workspace, worktree: response.worktree)]
        }

        await store.refreshManagedWorktrees()

        XCTAssertTrue(store.managedWorktrees.isEmpty)
        XCTAssertEqual(store.worktreeErrorMessage, "new-host-error")
        XCTAssertTrue(store.isRefreshingWorktrees)
    }

    func testOldHostCatalogFailureBecomesCancellation() async throws {
        let appStore = makeIsolatedAppStore()
        let host = WorkspaceHostProbe(projects: [root])
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { throw AgentAPIError.invalidResponse },
            workspaceHostClientFactory: { host }
        )
        host.projectHandler = {
            try await self.switchHost(appStore)
            throw URLError(.timedOut)
        }

        do {
            try await store.refreshWorkspaceCatalog()
            XCTFail("旧主机请求必须取消")
        } catch is CancellationError {
            XCTAssertTrue(store.projects.isEmpty)
        }
    }

    func testHandoffHistorySuccessAfterHostSwitchCannotWriteNewHostConversation() async throws {
        try await assertOldHostHandoffCannotWriteNewHost(historyError: nil)
    }

    func testHandoffHistoryCancellationAfterHostSwitchCannotWriteNewHostConversation() async throws {
        try await assertOldHostHandoffCannotWriteNewHost(historyError: CancellationError())
    }

    func testCancelledHandoffCannotAppendCompletionAfterHistoryReturns() async {
        let fixture = handoffFixture()
        let task = Task { await fixture.store.handoffSessionToWorktree(fixture.source) }
        await fixture.history.waitForHistoryRequestCount(1)

        task.cancel()
        fixture.history.resolveHistoryRequest(at: 0, with: HistoryMessagesPage(messages: []))

        let result = await task.value
        XCTAssertFalse(result)
        XCTAssertTrue(fixture.store.conversationStore.messages(for: fixture.forked.id).isEmpty)
    }

    func testHandoffHistoryCompletionAppendsToForkedConversation() async {
        await assertHandoffAppendsCompletion(navigateAway: false)
    }

    func testHandoffHistoryCompletionAfterSameHostNavigationKeepsForkedConversation() async {
        await assertHandoffAppendsCompletion(navigateAway: true)
    }

    func testOldHostEarlierHistorySuccessCannotChangeNewHostPageOrLoading() async throws {
        try await assertOldHostEarlierHistoryCannotChangeNewHost(error: nil)
    }

    func testOldHostEarlierHistoryFailureCannotChangeNewHostPageOrLoading() async throws {
        try await assertOldHostEarlierHistoryCannotChangeNewHost(error: AgentAPIError.invalidResponse)
    }

    func testEarlierHistoryCompletionCannotOverwritePendingFirstPageRefresh() async {
        let (store, session, history) = paginationFixture()
        let older = Task { await store.loadEarlierHistory(sessionID: session.id) }
        await history.waitForHistoryRequestCount(1)
        let refresh = Task { await store.loadHistory(for: session, force: true) }
        await history.waitForHistoryRequestCount(2)
        let refreshIsLoading = store.isShowingHistoryLoading(sessionID: session.id)

        // 新首屏等待时不允许使用旧 cursor 再发分页；旧 defer 也不能清除首屏进度。
        await store.loadEarlierHistory(sessionID: session.id)
        XCTAssertEqual(history.requestedMessageCursors.count, 2)
        history.resolveHistoryRequest(at: 0, with: paginationPage("obsolete", cursor: "obsolete-cursor"))
        await older.value

        XCTAssertFalse(store.conversationStore.messages(for: session.id).contains { $0.content == "obsolete" })
        XCTAssertEqual(store.isShowingHistoryLoading(sessionID: session.id), refreshIsLoading)
        XCTAssertFalse(store.loadingEarlierHistorySessionIDs.contains(session.id))
        history.resolveHistoryRequest(at: 1, with: paginationPage("refreshed", cursor: "refreshed-cursor"))
        let loaded = await refresh.value
        XCTAssertTrue(loaded)
        XCTAssertEqual(store.historyPreviousCursorBySessionID[session.id], "refreshed-cursor")
        XCTAssertFalse(store.isShowingHistoryLoading(sessionID: session.id))
    }

    func testEarlierHistoryFailureAfterRefreshCannotCloseNewPaginationOrClearItsLoading() async {
        let (store, session, history) = paginationFixture()
        let older = Task { await store.loadEarlierHistory(sessionID: session.id) }
        await history.waitForHistoryRequestCount(1)
        let refresh = Task { await store.loadHistory(for: session, force: true) }
        await history.waitForHistoryRequestCount(2)
        history.resolveHistoryRequest(at: 1, with: paginationPage("refreshed", cursor: "refreshed-cursor"))
        _ = await refresh.value
        let currentOlder = Task { await store.loadEarlierHistory(sessionID: session.id) }
        await history.waitForHistoryRequestCount(3)
        let currentIsLoading = store.isShowingHistoryLoading(sessionID: session.id)
        store.setErrorMessage("current-error")

        history.failHistoryRequest(at: 0, with: AgentAPIError.invalidResponse)
        await older.value

        XCTAssertEqual(store.historyPreviousCursorBySessionID[session.id], "refreshed-cursor")
        XCTAssertTrue(store.canLoadEarlierHistory(sessionID: session.id))
        XCTAssertTrue(store.loadingEarlierHistorySessionIDs.contains(session.id))
        XCTAssertEqual(store.isShowingHistoryLoading(sessionID: session.id), currentIsLoading)
        XCTAssertEqual(store.errorMessage, "current-error")
        history.resolveHistoryRequest(at: 2, with: paginationPage("current-older"))
        await currentOlder.value
        XCTAssertTrue(store.conversationStore.messages(for: session.id).contains { $0.content == "current-older" })
        XCTAssertFalse(store.loadingEarlierHistorySessionIDs.contains(session.id))
    }

    func testCancelledEarlierHistoryCannotApplyLateSuccessAndReleasesItsLoading() async {
        let (store, session, history) = paginationFixture()
        let older = Task { await store.loadEarlierHistory(sessionID: session.id) }
        await history.waitForHistoryRequestCount(1)
        store.setErrorMessage("existing-error")
        older.cancel()
        history.resolveHistoryRequest(at: 0, with: paginationPage("cancelled"))
        await older.value

        XCTAssertEqual(store.conversationStore.messages(for: session.id).map(\.content), ["initial"])
        XCTAssertEqual(store.historyPreviousCursorBySessionID[session.id], "initial-cursor")
        XCTAssertEqual(store.errorMessage, "existing-error")
        XCTAssertFalse(store.loadingEarlierHistorySessionIDs.contains(session.id))
        XCTAssertFalse(store.isShowingHistoryLoading(sessionID: session.id))
    }

    func testEarlierHistoryAfterSameHostNavigationStillUpdatesOriginalConversation() async {
        let (store, session, history) = paginationFixture()
        let older = Task { await store.loadEarlierHistory(sessionID: session.id) }
        await history.waitForHistoryRequestCount(1)
        _ = store.commitSelection(projectID: root.id, sessionID: nil, reason: .userOpen)
        store.setErrorMessage("other-selection-error")
        history.resolveHistoryRequest(at: 0, with: paginationPage("older"))
        await older.value

        XCTAssertTrue(store.conversationStore.messages(for: session.id).contains { $0.content == "older" })
        XCTAssertFalse(store.canLoadEarlierHistory(sessionID: session.id))
        XCTAssertEqual(store.errorMessage, "other-selection-error")
        XCTAssertFalse(store.isShowingHistoryLoading(sessionID: session.id))
    }

    func testEarlierHistoryContinuityRecoveryFailureDoesNotRetryIndefinitely() async {
        let (store, session, history) = paginationFixture()
        let older = Task { await store.loadEarlierHistory(sessionID: session.id) }
        await history.waitForHistoryRequestCount(1)
        history.failHistoryRequest(at: 0, with: HarnessTransportError.continuityLost("obsolete cursor"))
        await history.waitForHistoryRequestCount(2)
        history.failHistoryRequest(at: 1, with: HarnessTransportError.continuityLost("snapshot unavailable"))
        await older.value

        XCTAssertEqual(history.requestedMessageCursors, ["initial-cursor", nil])
        XCTAssertEqual(store.conversationStore.messages(for: session.id).map(\.content), ["initial"])
        XCTAssertFalse(store.loadingEarlierHistorySessionIDs.contains(session.id))
        XCTAssertFalse(store.isShowingHistoryLoading(sessionID: session.id))
        // full 首屏失败统一显示历史失败提示与状态；summary 才使用全局 errorMessage。
        XCTAssertEqual(store.historySavingsNoticesBySessionID[session.id]?.kind, .fullFailed)
        XCTAssertNotNil(store.statusMessage)
        XCTAssertNil(store.errorMessage)
    }

    func testOldHostContinuityRecoverySuccessCannotCommitOrClearNewHostFirstPage() async throws {
        try await assertOldHostContinuityRecoveryCannotChangeNewHost(error: nil)
    }

    func testOldHostContinuityRecoveryFailureCannotCommitOrClearNewHostFirstPage() async throws {
        try await assertOldHostContinuityRecoveryCannotChangeNewHost(error: AgentAPIError.invalidResponse, reuseProfile: true)
    }

    func testCachedFirstPageDoesNotResetAlreadyAdvancedPagination() async throws {
        let (store, session, history) = paginationFixture()
        let first = Task {
            try await store.historyFirstPage(sessionID: session.id, limit: 20, loadMode: .full, cachePolicy: .bypass)
        }
        await history.waitForHistoryRequestCount(1)
        history.resolveHistoryRequest(
            at: 0, with: paginationPage("first", cursor: "first-cursor", resetsPaginationContext: true)
        )
        let firstResult = try await first.value
        store.updateHistoryPageState(sessionID: session.id, page: firstResult.page, preserveExistingCursorOnEmptyPage: false)
        store.updateHistoryPageState(
            sessionID: session.id, page: paginationPage("older", cursor: "deep-cursor"),
            requestedCursor: "first-cursor", preserveExistingCursorOnEmptyPage: false
        )
        store.historySessionsWithAdditionalPages.insert(session.id)

        let cached = try await store.historyFirstPage(
            sessionID: session.id, limit: 20, loadMode: .full, cachePolicy: .reuseRecent
        )
        store.updateHistoryPageState(sessionID: session.id, page: cached.page, preserveExistingCursorOnEmptyPage: true)

        XCTAssertFalse(cached.page.resetsPaginationContext)
        XCTAssertEqual(history.requestedMessageCursors.count, 1)
        XCTAssertEqual(store.historyPreviousCursorBySessionID[session.id], "deep-cursor")
    }

    func testNewPaginationContextReopensExhaustedHistoryToFillOfflineGrowthGap() async {
        let (store, session, history) = paginationFixture()
        store.historySessionsWithAdditionalPages.insert(session.id)
        store.closeHistoryPagination(sessionID: session.id)
        let refresh = Task { await store.loadHistory(for: session, force: true) }
        await history.waitForHistoryRequestCount(1)
        history.resolveHistoryRequest(
            at: 0, with: paginationPage("offline-newest", cursor: "gap-page-1", resetsPaginationContext: true)
        )
        let refreshed = await refresh.value
        XCTAssertTrue(refreshed)
        guard store.canLoadEarlierHistory(sessionID: session.id) else {
            return XCTFail("新快照有更多消息，必须重新开放分页来填补离线增长的间隙")
        }
        XCTAssertEqual(Set(store.conversationStore.messages(for: session.id).map(\.content)), ["initial", "offline-newest"])

        let gap = Task { await store.loadEarlierHistory(sessionID: session.id) }
        await history.waitForHistoryRequestCount(2)
        history.resolveHistoryRequest(at: 1, with: paginationPage("offline-middle", cursor: "gap-page-2"))
        await gap.value
        let overlap = Task { await store.loadEarlierHistory(sessionID: session.id) }
        await history.waitForHistoryRequestCount(3)
        history.resolveHistoryRequest(at: 2, with: paginationPage("initial"))
        await overlap.value

        XCTAssertEqual(history.requestedMessageCursors, [nil, "gap-page-1", "gap-page-2"])
        XCTAssertEqual(Set(store.conversationStore.messages(for: session.id).map(\.content)),
                       ["initial", "offline-newest", "offline-middle"])
        XCTAssertEqual(store.conversationStore.messages(for: session.id).filter { $0.content == "initial" }.count, 1)
        XCTAssertFalse(store.canLoadEarlierHistory(sessionID: session.id))
        XCTAssertNil(store.historyPreviousCursorBySessionID[session.id])
    }

    func testEmptyNewPaginationContextCannotPreserveObsoleteCursor() {
        let (store, session, _) = paginationFixture()
        store.historySessionsWithAdditionalPages.insert(session.id)
        store.updateHistoryPageState(
            sessionID: session.id,
            page: HistoryMessagesPage(messages: [], resetsPaginationContext: true),
            preserveExistingCursorOnEmptyPage: true
        )

        XCTAssertFalse(store.canLoadEarlierHistory(sessionID: session.id))
        XCTAssertNil(store.historyPreviousCursorBySessionID[session.id])
        XCTAssertEqual(store.conversationStore.messages(for: session.id).map(\.content), ["initial"])
    }

    func testAcceptedResumeIsSentWhileHistoryWaitsThenSubscribesWithoutContentReplay() async {
        await assertResumeAcknowledgementPrecedesHistory(historyFails: false, queuesInitialInput: false)
    }

    func testAcceptedResumeStaysSentWhenHistoryFailsThenSubscribesWithContentReplay() async {
        await assertResumeAcknowledgementPrecedesHistory(historyFails: true, queuesInitialInput: false)
    }

    func testNativeResumePreparationDoesNotMarkQueuedInputSentWhileHistoryWaits() async {
        await assertResumeAcknowledgementPrecedesHistory(historyFails: false, queuesInitialInput: true)
    }

    private func assertResumeAcknowledgementPrecedesHistory(historyFails: Bool, queuesInitialInput: Bool) async {
        let provider = queuesInitialInput ? "deepseek" : "codex"
        let session = AgentSession(
            id: "resume-thread", projectID: root.id, project: root.name, dir: root.path,
            title: "Resume", status: "history", source: provider, resumeID: "resume-thread",
            createdAt: nil, updatedAt: nil
        )
        var resumed = session
        resumed.status = "running"
        let history = OrderedHistoryPageClient(projects: [root], page: SessionsPage(sessions: [session]))
        let client = ResumeAcknowledgementClient(
            response: CreateSessionResponse(
                session: resumed, wsURL: "/ws", requiresQueuedInitialInput: queuesInitialInput
            ),
            history: history
        )
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { socket }
        )
        store.projects = [root]
        store.sessions = [session]
        _ = store.commitSelection(projectID: root.id, sessionID: session.id, reason: .userOpen)
        var payload = CodexAppServerTurnPayload(prompt: "continue history")
        payload.options.runtimeProvider = provider
        payload.options.model = "fixture-model"
        payload.options.modelSelectionPolicy = .allowUnlisted
        payload.options.sandboxMode = .dangerFullAccess
        let send = Task {
            await store.createSession(projectID: root.id, payload: payload, resume: session, clientMessageID: "resume-input")
        }
        await history.waitForHistoryRequestCount(1)

        let pendingMessages = store.conversationStore.messages(for: session.id)
        XCTAssertEqual(pendingMessages.filter { $0.role == .user }.count, 1)
        XCTAssertEqual(pendingMessages.first { $0.clientMessageID == "resume-input" }?.sendStatus,
                       queuesInitialInput ? .sending : .sent)
        XCTAssertTrue(store.isLoading, "上下文仍未准备完成，不提前解除发送中的页面占用")
        XCTAssertTrue(socket.connectedSessionIDs.isEmpty, "历史首屏仍先于 live 订阅")
        if historyFails {
            history.failHistoryRequest(at: 0, with: URLError(.timedOut))
        } else {
            history.resolveHistoryRequest(at: 0, with: paginationPage("existing history"))
        }
        let accepted = await send.value

        XCTAssertTrue(accepted)
        XCTAssertFalse(store.isLoading)
        XCTAssertEqual(socket.replayBufferedEventsByConnect, [historyFails])
        let messages = store.conversationStore.messages(for: session.id)
        XCTAssertEqual(messages.filter { $0.role == .user }.count, 1)
        XCTAssertEqual(messages.first { $0.clientMessageID == "resume-input" }?.sendStatus,
                       queuesInitialInput ? .sending : .sent)
        if !historyFails {
            XCTAssertTrue(messages.contains { $0.content == "existing history" })
        }
        store.clearConnectionData()
    }

    private func assertOldHostEarlierHistoryCannotChangeNewHost(error: Error?) async throws {
        let (store, session, history) = paginationFixture()
        let oldScope = store.appStore.activeHostScope
        let older = Task { await store.loadEarlierHistory(sessionID: session.id) }
        await history.waitForHistoryRequestCount(1)
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787",
            token: "token-b",
            profileTarget: .newProfile(id: "host-b", displayName: "Host B"),
            installationID: "installation-b"
        ))
        XCTAssertNotEqual(store.appStore.activeHostScope, oldScope)
        preparePagination(store: store, session: session, content: "new-host", cursor: "new-host-cursor")
        let currentOlder = Task { await store.loadEarlierHistory(sessionID: session.id) }
        await history.waitForHistoryRequestCount(2)
        let currentIsLoading = store.isShowingHistoryLoading(sessionID: session.id)
        store.setErrorMessage("new-host-error")

        if let error {
            history.failHistoryRequest(at: 0, with: error)
        } else {
            history.resolveHistoryRequest(at: 0, with: paginationPage("old-host", cursor: "old-host-cursor"))
        }
        await older.value

        XCTAssertEqual(store.conversationStore.messages(for: session.id).map(\.content), ["new-host"])
        XCTAssertEqual(store.historyPreviousCursorBySessionID[session.id], "new-host-cursor")
        XCTAssertTrue(store.canLoadEarlierHistory(sessionID: session.id))
        XCTAssertTrue(store.loadingEarlierHistorySessionIDs.contains(session.id))
        XCTAssertEqual(store.isShowingHistoryLoading(sessionID: session.id), currentIsLoading)
        XCTAssertEqual(store.errorMessage, "new-host-error")
        history.resolveHistoryRequest(at: 1, with: paginationPage("new-host-older"))
        await currentOlder.value
        XCTAssertTrue(store.conversationStore.messages(for: session.id).contains { $0.content == "new-host-older" })
        XCTAssertFalse(store.loadingEarlierHistorySessionIDs.contains(session.id))
        XCTAssertFalse(store.isShowingHistoryLoading(sessionID: session.id))
    }

    private func assertOldHostContinuityRecoveryCannotChangeNewHost(error: Error?, reuseProfile: Bool = false) async throws {
        let (store, session, history) = paginationFixture()
        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://100.64.0.10:8787", token: "token-a",
            profileTarget: .newProfile(id: "host-a", displayName: "Host A")
        ))
        preparePagination(store: store, session: session, content: "initial", cursor: "initial-cursor")
        let oldScope = store.appStore.activeHostScope
        let older = Task { await store.loadEarlierHistory(sessionID: session.id) }
        await history.waitForHistoryRequestCount(1)
        history.failHistoryRequest(at: 0, with: HarnessTransportError.continuityLost("obsolete cursor"))
        await history.waitForHistoryRequestCount(2)
        let oldJobToken = store.historyLoadJobsBySessionID[session.id]?.token
        let oldPageToken = store.historyPageRequestTokenBySessionID[session.id]

        _ = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787", token: "token-b",
            profileTarget: reuseProfile ? .existingProfile(id: "host-a") : .newProfile(id: "host-b", displayName: "Host B")
        ))
        XCTAssertNotEqual(store.appStore.activeHostScope, oldScope)
        if reuseProfile {
            XCTAssertEqual(store.appStore.activeHostScope.profileID, oldScope.profileID)
            store.conversationStore.reset(sessionID: session.id)
        }
        preparePagination(store: store, session: session, content: "new-host", cursor: "new-host-cursor")
        let current = Task { await store.loadHistory(for: session, force: true) }
        await history.waitForHistoryRequestCount(3)
        // clearConnectionData 后两个整数代次都重新从 1 开始，明确制造 token 相同的 ABA。
        XCTAssertEqual(store.historyLoadJobsBySessionID[session.id]?.token, oldJobToken)
        XCTAssertEqual(store.historyPageRequestTokenBySessionID[session.id], oldPageToken)
        let currentPageKey = store.historyFirstPageInFlightByKey.keys.first
        let currentIsLoading = store.isShowingHistoryLoading(sessionID: session.id)
        store.setErrorMessage("new-host-error")
        store.setStatusMessage("new-host-status")

        if let error {
            history.failHistoryRequest(at: 1, with: error)
        } else {
            history.resolveHistoryRequest(at: 1, with: paginationPage("old-host-recovery", cursor: "old-host-cursor"))
        }
        await older.value

        XCTAssertEqual(store.conversationStore.messages(for: session.id).map(\.content), ["new-host"])
        XCTAssertEqual(store.historyPreviousCursorBySessionID[session.id], "new-host-cursor")
        XCTAssertEqual(store.historyLoadJobsBySessionID[session.id]?.token, oldJobToken)
        XCTAssertEqual(currentPageKey.flatMap { store.historyFirstPageInFlightByKey[$0]?.token }, oldPageToken)
        XCTAssertEqual(store.isShowingHistoryLoading(sessionID: session.id), currentIsLoading)
        XCTAssertNil(store.historySavingsNoticesBySessionID[session.id])
        XCTAssertEqual(store.errorMessage, "new-host-error")
        XCTAssertEqual(store.statusMessage, "new-host-status")
        history.resolveHistoryRequest(at: 2, with: paginationPage("new-host-refreshed", cursor: "new-host-next"))
        let loaded = await current.value
        XCTAssertTrue(loaded)
        XCTAssertTrue(store.conversationStore.messages(for: session.id).contains { $0.content == "new-host-refreshed" })
        XCTAssertEqual(store.historyPreviousCursorBySessionID[session.id], "new-host-next")
        XCTAssertFalse(store.isShowingHistoryLoading(sessionID: session.id))
        XCTAssertNil(store.historyLoadJobsBySessionID[session.id])
    }

    private func paginationFixture() -> (SessionStore, AgentSession, OrderedHistoryPageClient) {
        let session = AgentSession(
            id: "history-thread", projectID: root.id, project: root.name, dir: root.path,
            title: "History", status: "history", source: "codex", resumeID: "history-thread",
            createdAt: nil, updatedAt: nil
        )
        let history = OrderedHistoryPageClient(projects: [root], page: SessionsPage(sessions: [session]))
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
            logStore: LogStore(), clientFactory: { history }
        )
        preparePagination(store: store, session: session, content: "initial", cursor: "initial-cursor")
        return (store, session, history)
    }

    private func preparePagination(store: SessionStore, session: AgentSession, content: String, cursor: String) {
        store.projects = [root]
        store.sessions = [session]
        _ = store.commitSelection(projectID: root.id, sessionID: session.id, reason: .userOpen)
        _ = store.beginHistoryLoadJob(sessionID: session.id)
        _ = store.beginHistoryPageRequest(sessionID: session.id)
        let page = paginationPage(content, cursor: cursor)
        store.conversationStore.setHistory(page.messages, sessionID: session.id)
        store.updateHistoryPageState(sessionID: session.id, page: page, preserveExistingCursorOnEmptyPage: false)
        store.historyLoadedQualityBySessionID[session.id] = .full
    }

    private func paginationPage(
        _ content: String, cursor: String? = nil, resetsPaginationContext: Bool = false
    ) -> HistoryMessagesPage {
        HistoryMessagesPage(
            messages: [CodexHistoryMessage(id: content, role: "assistant", content: content, createdAt: nil)],
            previousCursor: cursor, hasMoreBefore: cursor != nil,
            resetsPaginationContext: resetsPaginationContext
        )
    }

    private func assertOldHostHandoffCannotWriteNewHost(historyError: Error?) async throws {
        let fixture = handoffFixture()
        let task = Task { await fixture.store.handoffSessionToWorktree(fixture.source) }
        await fixture.history.waitForHistoryRequestCount(1)
        let oldScope = fixture.store.appStore.activeHostScope

        // 使用真实提交入口切换 ConversationStore namespace，并取消旧历史 job。
        _ = try await fixture.store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787",
            token: "token-b",
            profileTarget: .newProfile(id: "host-b", displayName: "Host B"),
            installationID: "installation-b"
        ))
        XCTAssertNotEqual(fixture.store.appStore.activeHostScope, oldScope)
        fixture.store.conversationStore.appendSystem("new-host-message", sessionID: fixture.forked.id)

        if let historyError {
            fixture.history.failHistoryRequest(at: 0, with: historyError)
        } else {
            fixture.history.resolveHistoryRequest(at: 0, with: HistoryMessagesPage(messages: []))
        }

        let result = await task.value
        XCTAssertFalse(result)
        XCTAssertEqual(
            fixture.store.conversationStore.messages(for: fixture.forked.id).map(\.content),
            ["new-host-message"]
        )
    }

    private func assertHandoffAppendsCompletion(navigateAway: Bool) async {
        let fixture = handoffFixture()
        let task = Task { await fixture.store.handoffSessionToWorktree(fixture.source) }
        await fixture.history.waitForHistoryRequestCount(1)

        if navigateAway {
            _ = fixture.store.commitSelection(
                projectID: root.id,
                sessionID: fixture.source.id,
                reason: .userOpen
            )
        }
        fixture.history.resolveHistoryRequest(at: 0, with: HistoryMessagesPage(messages: []))

        let result = await task.value
        XCTAssertTrue(result)
        XCTAssertEqual(
            fixture.store.selectedSessionID,
            navigateAway ? fixture.source.id : fixture.forked.id
        )
        XCTAssertEqual(
            fixture.store.conversationStore.messages(for: fixture.forked.id).map(\.content),
            [L10n.text("ui.this_worktree_has_been_forked_from_the_source")]
        )
        XCTAssertTrue(fixture.store.conversationStore.messages(for: fixture.source.id).isEmpty)
    }

    private func handoffFixture() -> (
        store: SessionStore, source: AgentSession, forked: AgentSession, history: OrderedHistoryPageClient
    ) {
        let response = worktreeResponse()
        let source = AgentSession(
            id: "source-thread", projectID: root.id, project: root.name, dir: root.path,
            title: "Source", status: "history", source: "codex", resumeID: "source-thread",
            createdAt: nil, updatedAt: nil
        )
        let forked = AgentSession(
            id: "forked-thread", projectID: response.workspace.id,
            project: response.workspace.name, dir: response.workspace.path,
            title: "Forked", status: "history", source: "codex", resumeID: "forked-thread",
            createdAt: nil, updatedAt: nil
        )
        let history = OrderedHistoryPageClient(projects: [root], page: SessionsPage(sessions: []))
        let client = HandoffHistoryClient(forked: forked, history: history)
        let host = WorkspaceHostProbe(projects: [root])
        host.createHandler = { response }
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            workspaceHostClientFactory: { host }
        )
        store.projects = [root]
        store.sessions = [source]
        return (store, source, forked, history)
    }

    private func switchHost(_ appStore: AppStore) async throws {
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787",
            token: "token-b",
            profileTarget: .newProfile(id: "host-b", displayName: "Host B"),
            installationID: "installation-b"
        ))
    }

    private func worktreeResponse() -> WorktreeCreateResponse {
        let workspace = AgentWorkspace(id: "old-worktree", name: "Old", path: "/tmp/root/old")
        let descriptor = WorktreeDescriptor(
            path: workspace.path, repositoryPath: root.path, base: "main", branch: "old",
            gitState: "clean", dirty: false, ahead: 0, behind: 0, upstream: nil,
            rootProjectID: root.id, rootProjectName: root.name, rootProjectPath: root.path
        )
        return WorktreeCreateResponse(workspace: workspace, worktree: descriptor)
    }
}

private final class ResumeAcknowledgementClient: SessionStoreAPIClient {
    let response: CreateSessionResponse
    let history: OrderedHistoryPageClient

    init(response: CreateSessionResponse, history: OrderedHistoryPageClient) {
        self.response = response
        self.history = history
    }

    func projects() async throws -> [AgentProject] { try await history.projects() }
    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        try await history.sessions(projectID: projectID, cursor: cursor, limit: limit)
    }
    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw AgentAPIError.invalidResponse
    }
    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse { response }
    func stopSession(id: String) async throws { throw AgentAPIError.invalidResponse }
    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        try await history.messages(sessionID: sessionID, before: before, limit: limit)
    }
    func messagesPage(sessionID: String, before: String?, limit: Int?) async throws -> HistoryMessagesPage {
        try await history.messagesPage(sessionID: sessionID, before: before, limit: limit)
    }
}

/// 复用可控历史响应，只为 handoff 提供列表和 fork；其他写操作仍明确失败。
private final class HandoffHistoryClient: SessionStoreAPIClient {
    let forked: AgentSession
    let history: OrderedHistoryPageClient

    init(forked: AgentSession, history: OrderedHistoryPageClient) {
        self.forked = forked
        self.history = history
    }

    func projects() async throws -> [AgentProject] { try await history.projects() }
    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        try await history.sessions(projectID: projectID, cursor: cursor, limit: limit)
    }
    func forkSession(
        threadID: String,
        workspace: AgentWorkspace,
        reason: AgentSessionForkReason,
        lastTurnID: TurnID?
    ) async throws -> AgentSession {
        forked
    }
    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw AgentAPIError.invalidResponse
    }
    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        throw AgentAPIError.invalidResponse
    }
    func stopSession(id: String) async throws { throw AgentAPIError.invalidResponse }
    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        try await history.messages(sessionID: sessionID, before: before, limit: limit)
    }
    func messagesPage(sessionID: String, before: String?, limit: Int?) async throws -> HistoryMessagesPage {
        try await history.messagesPage(sessionID: sessionID, before: before, limit: limit)
    }
}

@MainActor
private final class WorkspaceCreateResponseGate {
    private var request: CheckedContinuation<Void, Never>?
    private var response: CheckedContinuation<WorktreeCreateResponse, Never>?

    func waitForRequest() async {
        if response != nil { return }
        await withCheckedContinuation { request = $0 }
    }

    func waitForResponse() async -> WorktreeCreateResponse {
        await withCheckedContinuation { continuation in
            response = continuation
            request?.resume()
            request = nil
        }
    }

    func finish(_ value: WorktreeCreateResponse) {
        response?.resume(returning: value)
        response = nil
    }
}

/// 未使用的主机能力显式失败，确保测试不会误把会话请求当作成功。
@MainActor
final class WorkspaceHostProbe: WorkspaceHostAPIClient {
    let catalog: [AgentProject]
    var projectRequests = 0
    var projectHandler: (@MainActor () async throws -> [AgentProject])?
    var worktreeListRequests = 0
    var imageHandler: (@MainActor (String, FileImageVariant, String?) async throws -> FileImageReadResponse)?
    var listHandler: (@MainActor () async throws -> [WorktreeListItem])?
    var createHandler: (@MainActor () async -> WorktreeCreateResponse)?

    init(projects: [AgentProject]) { catalog = projects }

    func projects() async throws -> [AgentProject] {
        projectRequests += 1
        if let projectHandler { return try await projectHandler() }
        return catalog
    }
    func listWorktrees() async throws -> [WorktreeListItem] {
        worktreeListRequests += 1
        if let listHandler { return try await listHandler() }
        return []
    }
    func createWorktree(path: String, name: String?, base: String?, branch: String?) async throws -> WorktreeCreateResponse {
        guard let createHandler else { throw AgentAPIError.invalidResponse }
        return await createHandler()
    }
    func resolveWorkspace(path: String) async throws -> AgentWorkspace { throw AgentAPIError.invalidResponse }
    func worktreeBranches(path: String) async throws -> WorktreeBranchListResponse { throw AgentAPIError.invalidResponse }
    func deleteWorktree(path: String, force: Bool) async throws -> WorktreeDeleteResponse { throw AgentAPIError.invalidResponse }
    func pruneMissingWorktrees() async throws -> WorktreePruneResponse { throw AgentAPIError.invalidResponse }
    func previewWorktreeCleanup() async throws -> WorktreeCleanupResponse { throw AgentAPIError.invalidResponse }
    func executeWorktreeCleanup(paths: [String], planID: String) async throws -> WorktreeCleanupResponse { throw AgentAPIError.invalidResponse }
    func listDirectories(path: String) async throws -> DirectoryListResponse { throw AgentAPIError.invalidResponse }
    func readFile(path: String) async throws -> FileReadResponse { throw AgentAPIError.invalidResponse }
    func readImageFile(path: String, variant: FileImageVariant, ifVersion: String?) async throws -> FileImageReadResponse {
        guard let imageHandler else { throw AgentAPIError.invalidResponse }
        return try await imageHandler(path, variant, ifVersion)
    }
    func readHistoryMedia(id: String) async throws -> FileReadResponse { throw AgentAPIError.invalidResponse }
    func readHistoryOutput(id: String) async throws -> FileReadResponse { throw AgentAPIError.invalidResponse }
    func commandActions(path: String) async throws -> [AgentCommandAction] { throw AgentAPIError.invalidResponse }
    func runCommandAction(path: String, id: String, confirmed: Bool) async throws -> CommandActionRunResponse { throw AgentAPIError.invalidResponse }
}
