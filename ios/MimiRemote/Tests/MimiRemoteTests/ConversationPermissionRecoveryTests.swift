import XCTest
@testable import MimiRemote

@MainActor
extension ConversationDataFlowTests {
    func testExplicitSessionPermissionsSurviveStoreRestartAndNewDefault() {
        let appStore = makeIsolatedAppStore()
        let persistence = makeSessionControlStateStore()
        func makeStore() -> SessionStore {
            SessionStore(
                appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
                sessionControlStateStore: persistence
            )
        }
        var store = makeStore()
        var composer = ComposerState()
        composer.applyPermissionMode(.readOnly, sessionIsRunning: true)
        store.saveComposerPermissionSelection(composer.permissionSelectionSnapshot(), for: .session("session-a"))
        composer.applyPermissionMode(.fullAccess)
        store.saveComposerPermissionSelection(composer.permissionSelectionSnapshot(), for: .session("session-b"))
        store = makeStore()

        for provider in ["claude", "codex"] {
            let restored = store.restoredComposerPermissionSelection(
                for: .session("session-a"), runtimeProvider: provider, defaultMode: .fullAccess
            )
            XCTAssertEqual(restored.mode, .readOnly)
            XCTAssertFalse(restored.preservesThreadSettings)
            XCTAssertFalse(restored.requiresNewTurn, "完成的边界不能在重启后复活")
        }
        XCTAssertEqual(store.restoredComposerPermissionSelection(
            for: .session("session-b"), runtimeProvider: "claude", defaultMode: .requestApproval
        ).mode, .fullAccess)
    }

    func testPermissionRecoveryKeepsPendingBoundaryAheadOfPersistedChoice() {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            sessionControlStateStore: makeSessionControlStateStore()
        )
        var composer = ComposerState()
        composer.applyPermissionMode(.fullAccess)
        store.saveComposerPermissionSelection(composer.permissionSelectionSnapshot(), for: .session("session-a"))
        store.composerPermissionSelectionCache.removeAll()
        composer.applyPermissionMode(.readOnly, sessionIsRunning: true)
        let pending = composer.permissionSelectionSnapshot()
        store.pendingPermissionTurnBoundariesBySessionID["session-a"] = [PendingPermissionTurnBoundary(
            sessionID: "session-a", clientMessageID: "pending-client", permissionSelection: pending
        )]
        XCTAssertEqual(store.restoredComposerPermissionSelection(
            for: .session("session-a"), runtimeProvider: "claude", defaultMode: .fullAccess
        ), pending)
    }

    func testPermissionRecoveryDefaultsOnlyNewSessionsToFullAccess() {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            sessionControlStateStore: makeSessionControlStateStore()
        )
        for provider in ["claude", "codex"] {
            for scope in [ComposerDraftScopeKey.newSession(projectID: "project"), .session("local:draft")] {
                let selection = store.restoredComposerPermissionSelection(
                    for: scope, runtimeProvider: provider, defaultMode: .fullAccess
                )
                XCTAssertEqual(selection.mode, .fullAccess)
                XCTAssertFalse(selection.preservesThreadSettings)
            }
        }
        XCTAssertEqual(store.restoredComposerPermissionSelection(
            for: .session("unknown-history"), runtimeProvider: "claude", defaultMode: .fullAccess
        ).mode, .requestApproval)
        XCTAssertTrue(store.restoredComposerPermissionSelection(
            for: .session("unknown-history"), runtimeProvider: "codex", defaultMode: .fullAccess
        ).preservesThreadSettings)
    }

    func testPermissionPersistenceIsolatesHostsAndRemovesDeletedProfile() {
        let persistence = makeSessionControlStateStore()
        var composer = ComposerState()
        composer.applyPermissionMode(.readOnly)
        persistence.savePermissionSelection(composer.permissionSelectionSnapshot(), sessionID: "same-id", profileID: "host-a")
        composer.applyPermissionMode(.fullAccess)
        persistence.savePermissionSelection(composer.permissionSelectionSnapshot(), sessionID: "same-id", profileID: "host-b")
        XCTAssertEqual(persistence.permissionSelection(sessionID: "same-id", profileID: "host-a")?.mode, .readOnly)
        XCTAssertEqual(persistence.permissionSelection(sessionID: "same-id", profileID: "host-b")?.mode, .fullAccess)
        persistence.remove(profileID: "host-a")
        XCTAssertNil(persistence.permissionSelection(sessionID: "same-id", profileID: "host-a"))
        XCTAssertEqual(persistence.permissionSelection(sessionID: "same-id", profileID: "host-b")?.mode, .fullAccess)
    }

    func testActivePermissionProfileInfersEffectiveModeFromServerSandboxAndApprovalFields() {
        let explicit = CodexAppServerActivePermissionProfile.resolved(from: [
            "activePermissionProfile": .object(["id": .string("team-profile")]),
            "sandbox": .object(["type": .string("workspaceWrite")]),
            "approvalPolicy": .string("on-request"),
            "approvalsReviewer": .string("user")
        ])
        XCTAssertEqual(explicit?.id, "team-profile")

        let agyWorkspace = CodexAppServerActivePermissionProfile.resolved(from: [
            "activePermissionProfile": .null,
            "sandbox": .object(["type": .string("workspaceWrite"), "networkAccess": .bool(false)]),
            "approvalPolicy": .string("on-request"),
            "approvalsReviewer": .string("user")
        ])
        XCTAssertEqual(agyWorkspace?.id, ":workspace")
        XCTAssertEqual(agyWorkspace.flatMap { ComposerPermissionMode(builtInPermissionProfileID: $0.id) }, .requestApproval)

        let agyFullAccess = CodexAppServerActivePermissionProfile.resolved(from: [
            "activePermissionProfile": .null,
            "sandbox": .object(["type": .string("dangerFullAccess")]),
            "approvalPolicy": .string("never"),
            "approvalsReviewer": .string("user")
        ])
        XCTAssertEqual(agyFullAccess?.id, ":danger-full-access")
        XCTAssertEqual(agyFullAccess.flatMap { ComposerPermissionMode(builtInPermissionProfileID: $0.id) }, .fullAccess)

        let readOnly = CodexAppServerActivePermissionProfile.resolved(from: [
            "sandbox": .string("read-only"),
            "approvalPolicy": .string("on-request")
        ])
        XCTAssertEqual(readOnly?.id, ":read-only")
        XCTAssertEqual(readOnly.flatMap { ComposerPermissionMode(builtInPermissionProfileID: $0.id) }, .readOnly)

        let acceptEdits = CodexAppServerActivePermissionProfile.resolved(from: [
            "sandbox": .object(["type": .string("workspaceWrite")]),
            "approvalPolicy": .string("on-request"),
            "approvalsReviewer": .string("accept_edits")
        ])
        XCTAssertEqual(acceptEdits?.id, ":accept-edits")
        XCTAssertEqual(acceptEdits.flatMap { ComposerPermissionMode(builtInPermissionProfileID: $0.id) }, .acceptEdits)

        let autoApprove = CodexAppServerActivePermissionProfile.resolved(from: [
            "sandbox": .object(["type": .string("workspaceWrite")]),
            "approvalPolicy": .string("on-request"),
            "approvalsReviewer": .string("auto_review")
        ])
        XCTAssertEqual(autoApprove?.id, ":auto-approve")
        XCTAssertEqual(autoApprove.flatMap { ComposerPermissionMode(builtInPermissionProfileID: $0.id) }, .autoApprove)

        XCTAssertNil(CodexAppServerActivePermissionProfile.resolved(from: [
            "activePermissionProfile": .null
        ]))
    }

    func testActivePermissionProfileResolvesFromExplicitTurnOptionsOnly() {
        var preserved = CodexAppServerTurnOptions.default
        preserved.preservesThreadPermissionSettings = true
        XCTAssertNil(CodexAppServerActivePermissionProfile.resolved(from: preserved))

        var fullAccess = CodexAppServerTurnOptions.default
        ComposerPermissionMode.fullAccess.apply(to: &fullAccess)
        XCTAssertEqual(CodexAppServerActivePermissionProfile.resolved(from: fullAccess)?.id, ":danger-full-access")

        var workspace = CodexAppServerTurnOptions.default
        ComposerPermissionMode.requestApproval.apply(to: &workspace)
        XCTAssertEqual(CodexAppServerActivePermissionProfile.resolved(from: workspace)?.id, ":workspace")
    }

    func testActivePermissionProfileAccountsForAdapterPlanModeOverride() {
        for mode in [ComposerPermissionMode.requestApproval, .autoApprove, .fullAccess] {
            var claudePlan = CodexAppServerTurnOptions.default
            claudePlan.runtimeProvider = "claude"
            mode.apply(to: &claudePlan)
            claudePlan.collaborationMode = .plan
            XCTAssertEqual(
                CodexAppServerActivePermissionProfile.resolved(
                    from: claudePlan.sanitizedForRuntimePolicy(),
                    runtimeProvider: "claude"
                )?.id,
                ":read-only",
                "Claude Plan 模式应统一回显只读，与 claude-sdk 运行时及重连结果一致"
            )

            claudePlan.collaborationMode = .default
            XCTAssertEqual(
                CodexAppServerActivePermissionProfile.resolved(
                    from: claudePlan.sanitizedForRuntimePolicy(),
                    runtimeProvider: "claude"
                ).flatMap { ComposerPermissionMode(builtInPermissionProfileID: $0.id) },
                mode
            )
        }

        var agyPlanAuto = CodexAppServerTurnOptions.default
        agyPlanAuto.runtimeProvider = "agy"
        ComposerPermissionMode.autoApprove.apply(to: &agyPlanAuto)
        agyPlanAuto.collaborationMode = .plan
        XCTAssertEqual(
            CodexAppServerActivePermissionProfile.resolved(
                from: agyPlanAuto.sanitizedForRuntimePolicy(),
                runtimeProvider: "agy"
            )?.id,
            ":read-only"
        )

        var agyPlanFullAccess = CodexAppServerTurnOptions.default
        agyPlanFullAccess.runtimeProvider = "agy"
        ComposerPermissionMode.fullAccess.apply(to: &agyPlanFullAccess)
        agyPlanFullAccess.collaborationMode = .plan
        XCTAssertEqual(
            CodexAppServerActivePermissionProfile.resolved(
                from: agyPlanFullAccess.sanitizedForRuntimePolicy(),
                runtimeProvider: "agy"
            )?.id,
            ":danger-full-access"
        )
    }

    func testPermissionMenuDetectsDivergentServerAndNextTurnPermissions() {
        XCTAssertTrue(ComposerPermissionMenuLabel.hasDivergentActiveSessionPermission(
            preservesThreadSettings: false,
            selectedMode: .fullAccess,
            selectedProfileID: nil,
            activeProfileID: ":workspace"
        ))
        XCTAssertFalse(ComposerPermissionMenuLabel.hasDivergentActiveSessionPermission(
            preservesThreadSettings: false,
            selectedMode: .fullAccess,
            selectedProfileID: nil,
            activeProfileID: ":danger-full-access"
        ))
        XCTAssertFalse(ComposerPermissionMenuLabel.hasDivergentActiveSessionPermission(
            preservesThreadSettings: true,
            selectedMode: .fullAccess,
            selectedProfileID: nil,
            activeProfileID: ":workspace"
        ))
        XCTAssertFalse(ComposerPermissionMenuLabel.hasDivergentActiveSessionPermission(
            preservesThreadSettings: false,
            selectedMode: .fullAccess,
            selectedProfileID: nil,
            activeProfileID: nil
        ))
    }
}
