import Foundation
import XCTest
@testable import MimiRemote

@MainActor
final class WorktreeHandoffCancellationTests: XCTestCase {
    func testWorktreeHandoffTransportCancellationStopsBeforeReplacementSession() async throws {
        let fixture = try makeWorktreeHandoffCancellationFixture(
            forkError: CodexAppServerConnectionError.transport(URLError(.cancelled))
        )
        let previousFeedback = fixture.store.operationFeedback

        let finished = await fixture.store.handoffSessionToWorktree(fixture.source)

        XCTAssertFalse(finished)
        XCTAssertEqual(
            fixture.client.requestedSessionForks.map(\.workspaceID),
            [fixture.workspace.id],
            fixture.store.errorMessage ?? "No native fork request"
        )
        XCTAssertTrue(fixture.client.createPayloads.isEmpty)
        XCTAssertEqual(fixture.store.managedWorktrees.map(\.workspace.id), [fixture.workspace.id])
        XCTAssertEqual(fixture.store.selectedProjectID, fixture.workspace.id)
        XCTAssertNil(fixture.store.selectedSessionID)
        XCTAssertEqual(fixture.store.operationFeedback, previousFeedback)
    }

    func testWorktreeHandoffReportsRealForkFailureAfterTaskCancellation() async throws {
        let failure = AgentAPIError.server(status: 403, message: "Fork rejected")
        let fixture = try makeWorktreeHandoffCancellationFixture(forkError: failure)
        let gate = PreparedConnectionGate()
        let forkStarted = expectation(description: "Native Worktree fork reached")
        fixture.client.sessionForkHandler = {
            forkStarted.fulfill()
            await gate.wait()
            throw failure
        }
        let handoff = Task { await fixture.store.handoffSessionToWorktree(fixture.source) }
        await fulfillment(of: [forkStarted], timeout: 3)
        guard !fixture.client.requestedSessionForks.isEmpty else {
            handoff.cancel()
            return
        }
        await gate.waitUntilStarted()

        handoff.cancel()
        await gate.release()
        let finished = await handoff.value

        XCTAssertFalse(finished)
        XCTAssertTrue(fixture.client.createPayloads.isEmpty)
        XCTAssertEqual(fixture.store.operationFeedback?.kind, .failure)
        XCTAssertEqual(fixture.store.operationFeedback?.message, UserFacingError(failure).message)
        XCTAssertEqual(fixture.store.managedWorktrees.map(\.workspace.id), [fixture.workspace.id])
        XCTAssertEqual(fixture.store.selectedProjectID, fixture.workspace.id)
        XCTAssertNil(fixture.store.selectedSessionID)
    }

    func testWorktreeHandoffReportsUnknownForkOutcomeWithoutCreatingReplacement() async throws {
        let failure = CodexAppServerConnectionError.outcomeUnknown(
            method: "thread/fork",
            id: .int(1),
            cause: URLError(.cancelled).localizedDescription
        )
        let fixture = try makeWorktreeHandoffCancellationFixture(forkError: failure)
        let finished = await fixture.store.handoffSessionToWorktree(fixture.source)

        XCTAssertFalse(finished)
        XCTAssertTrue(fixture.client.createPayloads.isEmpty)
        XCTAssertEqual(fixture.store.operationFeedback?.kind, .failure)
        XCTAssertEqual(fixture.store.operationFeedback?.message, L10n.text("ui.error_outcome_unknown"))
        XCTAssertEqual(fixture.store.managedWorktrees.map(\.workspace.id), [fixture.workspace.id])
        XCTAssertNil(fixture.store.selectedSessionID)
    }

    func testWorktreeHandoffKeepsReplacementFallbackForLiveForkRejection() async throws {
        let fixture = try makeWorktreeHandoffCancellationFixture(
            forkError: AgentAPIError.server(status: 403, message: "Fork rejected")
        )

        let finished = await fixture.store.handoffSessionToWorktree(fixture.source)

        XCTAssertTrue(finished)
        XCTAssertEqual(fixture.client.requestedSessionForks.count, 1)
        XCTAssertEqual(fixture.client.createPayloads.map(\.projectID), [fixture.workspace.id])
        XCTAssertEqual(fixture.store.selectedSessionID, "replacement")
    }

    func testDuplicateKeepsActualForkTitleSilentlyWhenOptionalRenameIsCancelled() async {
        let fixture = makeDuplicateRenameFixture(error: CodexAppServerConnectionError.transport(URLError(.cancelled)))
        await fixture.store.refreshAll(autoAttach: false)
        let previousFeedback = fixture.store.operationFeedback

        let duplicated = await fixture.store.duplicateSessionInCurrentWorkspace(fixture.source)

        XCTAssertTrue(duplicated)
        XCTAssertEqual(fixture.client.requestedThreadNames.map(\.threadID), [fixture.forked.id])
        XCTAssertEqual(fixture.store.selectedSessionID, fixture.forked.id)
        XCTAssertEqual(fixture.store.sessions.first { $0.id == fixture.forked.id }?.title, fixture.forked.title)
        XCTAssertEqual(fixture.store.operationFeedback, previousFeedback)
    }

    func testDuplicateKeepsActualForkTitleAndReportsRealRenameFailure() async {
        let failure = AgentAPIError.server(status: 403, message: "Rename rejected")
        let fixture = makeDuplicateRenameFixture(error: failure)
        await fixture.store.refreshAll(autoAttach: false)

        let duplicated = await fixture.store.duplicateSessionInCurrentWorkspace(fixture.source)

        XCTAssertTrue(duplicated)
        XCTAssertEqual(fixture.store.selectedSessionID, fixture.forked.id)
        XCTAssertEqual(fixture.store.sessions.first { $0.id == fixture.forked.id }?.title, fixture.forked.title)
        XCTAssertEqual(
            fixture.store.statusMessage,
            L10n.format("ui.session_duplicated_but_rename_failed_value", UserFacingError(failure).message)
        )
    }

    func testDuplicateKeepsActualForkTitleAndReportsUnconfirmedRename() async {
        let failure = CodexAppServerConnectionError.outcomeUnknown(
            method: "thread/name/set",
            id: .int(2),
            cause: URLError(.cancelled).localizedDescription
        )
        let fixture = makeDuplicateRenameFixture(error: failure)
        await fixture.store.refreshAll(autoAttach: false)

        let duplicated = await fixture.store.duplicateSessionInCurrentWorkspace(fixture.source)

        XCTAssertTrue(duplicated)
        XCTAssertEqual(fixture.store.selectedSessionID, fixture.forked.id)
        XCTAssertEqual(fixture.store.sessions.first { $0.id == fixture.forked.id }?.title, fixture.forked.title)
        XCTAssertEqual(fixture.store.operationFeedback?.message, L10n.text("ui.error_outcome_unknown"))
    }

    func testDuplicatePreservesAcceptedForkWithoutOverwritingFeedbackAfterNavigation() async {
        let failure = AgentAPIError.server(status: 403, message: "Rename rejected")
        let fixture = makeDuplicateRenameFixture(error: failure)
        let forkedSessionID = fixture.forked.id
        let gate = PreparedConnectionGate()
        let historyStarted = expectation(description: "History of the copied session is loading")
        fixture.client.messagesPageHandler = { sessionID in
            if sessionID == forkedSessionID {
                historyStarted.fulfill()
                await gate.wait()
            }
            return HistoryMessagesPage(messages: [])
        }
        await fixture.store.refreshAll(autoAttach: false)
        let duplication = Task { await fixture.store.duplicateSessionInCurrentWorkspace(fixture.source) }
        await fulfillment(of: [historyStarted], timeout: 3)
        guard fixture.client.requestedMessageSessionIDs.contains(fixture.forked.id) else {
            duplication.cancel()
            return
        }
        await gate.waitUntilStarted()

        _ = fixture.store.commitSelection(
            projectID: fixture.source.projectID,
            sessionID: fixture.source.id,
            reason: .userOpen
        )
        fixture.store.setStatusMessage("Current session")
        let currentFeedback = fixture.store.operationFeedback
        await gate.release()
        let duplicated = await duplication.value

        XCTAssertTrue(duplicated)
        XCTAssertEqual(fixture.store.selectedSessionID, fixture.source.id)
        XCTAssertTrue(fixture.store.sessions.contains { $0.id == fixture.forked.id })
        XCTAssertEqual(fixture.store.operationFeedback, currentFeedback)
    }

    private func makeWorktreeHandoffCancellationFixture(forkError: Error) throws -> (
        store: SessionStore, client: MockSessionStoreClient, source: AgentSession, workspace: AgentWorkspace
    ) {
        let project = AgentProject(id: "worktree-handoff-source", name: "Source", path: "/tmp/worktree-handoff-source")
        let source = makeSession(
            id: "source", projectID: project.id, title: "Source", status: "history", source: "codex", resumeID: "source"
        )
        let workspace = AgentWorkspace(
            id: "worktree-target",
            name: "Target",
            path: "/tmp/worktree-handoff-source/target",
            rootProjectID: project.id,
            rootProjectName: project.name,
            rootProjectPath: project.path
        )
        let descriptor = WorktreeDescriptor(
            path: workspace.path,
            repositoryPath: project.path,
            base: "main",
            branch: "mimi/target",
            rootProjectID: project.id,
            rootProjectName: project.name,
            rootProjectPath: project.path
        )
        let replacement = makeSession(
            id: "replacement", projectID: workspace.id, title: "Replacement", status: "running", source: "codex"
        )
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [source],
            workspaceSessions: [workspace.id: []],
            createSessionResponse: try makeCreateSessionResponse(session: replacement),
            sessionForkResults: [source.id: .failure(forkError)]
        )
        let host = WorkspaceHostProbe(projects: [project])
        host.createHandler = { WorktreeCreateResponse(workspace: workspace, worktree: descriptor) }
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            workspaceHostClientFactory: { host }
        )
        store.projects = [project]
        store.sessions = [source]
        return (store, client, source, workspace)
    }

    private func makeDuplicateRenameFixture(error: Error) -> (
        store: SessionStore, client: MockSessionStoreClient, source: AgentSession, forked: AgentSession
    ) {
        let project = makeProject(id: "duplicate-rename")
        let workspace = AgentWorkspace(project: project)
        let source = makeSession(
            id: "original", projectID: project.id, title: "Original", status: "history", source: "codex", resumeID: "original"
        )
        let forked = makeSession(
            id: "copy", projectID: project.id, title: "Server fork title", status: "history", source: "codex", resumeID: "copy"
        )
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [source],
            sessionForkResults: [source.id: .success(forked)],
            resolveResults: [project.path: .success(workspace)]
        )
        client.setThreadNameError = error
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        return (store, client, source, forked)
    }
}
