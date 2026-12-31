import Foundation

enum DesktopForkTitle {
    static func suggested(_ original: String) -> String {
        var base = original.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let prefix = "mimi · "
        while base.lowercased().hasPrefix(prefix) {
            base.removeFirst(prefix.count)
        }
        // Old generated titles can outlive a language change.
        let suffixes = [
            L10n.text("ui.desktop_legacy_copy", language: .simplifiedChinese),
            L10n.text("ui.desktop_legacy_copy", language: .english),
            L10n.text("ui.desktop_legacy_continue", language: .simplifiedChinese)
        ].filter { !$0.isEmpty }
        while let suffix = suffixes.first(where: { base.hasSuffix($0) }) { base.removeLast(suffix.count) }
        if base.lowercased() == "mimi ·" { base = "" }
        return limited(prefix + (base.isEmpty ? L10n.text("ui.unnamed_session") : base))
    }

    static func limited(_ title: String) -> String {
        var result = ""
        for character in title.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard result.utf8.count + character.utf8.count <= 256 else { break }
            result.append(character)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension SessionStore {
    func desktopContinuationClient(for id: SessionID) throws -> any DesktopContinuationClient {
        guard let client = try clientFactory().desktopQueue(for: id) as? any DesktopContinuationClient
        else { throw DesktopContinuationError.unavailable }
        return client
    }

    var selectedDesktopOrigin: AgentSession? {
        guard let id = selectedSessionID,
              let origin = desktopOrigins[HostSessionLease(hostScope: appStore.activeHostScope, sessionID: id)],
              !archivedSessionIDs.contains(origin) else { return nil }
        return sessionsByID[origin]
    }

    func desktopSideChatExcerpt(for lease: HostSessionLease) -> String? {
        guard selectedWriterConflictLease == lease else { return nil }
        let messages = conversationStore.messages(for: lease.sessionID).reversed().lazy.filter {
            $0.kind == .message && $0.role != .system && $0.sendStatus == .confirmed
                && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.prefix(6).reversed()
        let excerpt = messages.map { message in
            let author = message.role == .user ? L10n.text("ui.desktop_excerpt_user") : L10n.text("ui.desktop_excerpt_agent")
            let body = message.content.count > 360 ? String(message.content.prefix(360)) + "…" : message.content
            return "\(author)\n\(body)"
        }.joined(separator: "\n\n")
        return excerpt.isEmpty ? nil : L10n.text("ui.desktop_excerpt_intro") + "\n\n" + excerpt
    }

    func canOpenDesktopSideChat(for lease: HostSessionLease) -> Bool {
        guard desktopQueueLease == lease, let source = selectedSession, source.allowsDirectInput,
              source.cwdMissing != true, !archivedSessionIDs.contains(source.id),
              desktopHandoffInFlight == nil, desktopQueues[lease]?.isSending != true,
              let project = sidebarProjectsByID[source.projectID] ?? projectsByID[source.projectID],
              !project.path.isEmpty,
              WorkspacePathIdentity.normalizedPath(project.path) == WorkspacePathIdentity.normalizedPath(source.dir),
              !sessions.contains(where: \.isLocalDraft) else { return false }
        return true
    }

    // 创建本地草稿，不发起服务器 fork，也不自动发送所选片段。
    func openDesktopSideChat(_ lease: HostSessionLease, excerpt: String) throws {
        guard canOpenDesktopSideChat(for: lease), let source = selectedSession,
              !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              createLocalDraftSession(
                  optionalProjectID: source.projectID, runtimeProvider: source.runtimeProvider ?? source.source,
                  ifCurrent: currentSelectionLease()
              ),
              let draft = selectedSession, draft.isLocalDraft else { throw DesktopContinuationError.stale }
        appendComposerDraftText(excerpt, to: .session(draft.id))
        desktopOrigins[HostSessionLease(hostScope: lease.hostScope, sessionID: draft.id)] = source.id
    }

    /// Desktop continuation has a stricter boundary than an ordinary duplicate.
    /// Do not loosen duplicateSessionInCurrentWorkspace's running-turn guard.
    func forkDesktopSession(
        _ lease: HostSessionLease, title: String, separateWorktree: Bool, includeDraft: Bool = true
    ) async throws {
        let cleanTitle = DesktopForkTitle.limited(title)
        guard desktopQueueLease == lease, let source = selectedSession, !cleanTitle.isEmpty,
              desktopHandoffInFlight == nil, !separateWorktree || !isCreatingWorktree,
              desktopQueues[lease]?.isSending != true,
              duplicatingSessionIDs.insert(lease.sessionID).inserted else { throw DesktopContinuationError.stale }
        let intent = reserveSelectionIntent()
        let id = lease.sessionID
        if separateWorktree { isCreatingWorktree = true }
        defer {
            if appStore.activeHostScope == lease.hostScope {
                duplicatingSessionIDs.remove(id)
                if separateWorktree { isCreatingWorktree = false }
            }
        }
        func ensureCurrent() throws {
            guard !Task.isCancelled, desktopHandoffIsCurrent(lease), isSelectionLeaseCurrent(intent),
                  selectedWriterConflictLease == lease, let selectedSession,
                  selectedSession.dir == source.dir, selectedSession.resumeID == source.resumeID,
                  supportsCodexThreadManagement(selectedSession), !selectedSession.isSubagentThread,
                  selectedSession.cwdMissing != true, !archivedSessionIDs.contains(id),
                  !awaitingDesktopRecovery(id) else {
                throw DesktopContinuationError.stale
            }
        }
        try ensureCurrent()
        let client = try clientFactory()
        let desktop = try desktopContinuationClient(for: id)
        let host = try workspaceHostClientFactory()
        let original = try await host.resolveWorkspace(path: source.dir)
        try ensureCurrent()
        let sourceID = normalizedOptional(source.resumeID) ?? id
        guard let boundary = try await desktop.latestCompletedTurn(sessionID: sourceID),
              !boundary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DesktopContinuationError.noCompleteTurn
        }
        try ensureCurrent()

        let workspace: AgentWorkspace
        if separateWorktree {
            guard let root = ensureWorkspaceForKnownProjectID(rootProjectID(forProjectID: source.projectID))
            else { throw DesktopContinuationError.unavailable }
            let created: WorktreeCreateResponse
            do {
                created = try await host.createWorktree(
                    path: root.path, name: defaultHandoffWorktreeName(for: source), base: nil, branch: nil
                )
            } catch {
                if UserFacingError(error).category == .outcomeUnknown { throw DesktopContinuationError.uncertain }
                throw error
            }
            guard appStore.activeHostScope == lease.hostScope else { throw DesktopContinuationError.stale }
            workspace = rememberWorkspace(created.workspace)
            upsertManagedWorktree(WorktreeListItem(workspace: workspace, worktree: created.worktree))
            do { try ensureCurrent() } catch { throw DesktopContinuationError.worktreeCreated }
        } else {
            workspace = original
        }

        let fork: AgentSession
        do {
            fork = try await client.forkSession(
                threadID: sourceID, workspace: workspace, reason: .desktopContinuation, lastTurnID: boundary
            )
        } catch {
            if case CodexAppServerSessionRuntimeError.forkResultUnconfirmed = error {
                throw DesktopContinuationError.uncertain
            }
            if UserFacingError(error).category == .outcomeUnknown { throw DesktopContinuationError.uncertain }
            if separateWorktree { throw DesktopContinuationError.worktreeCreated }
            throw error
        }
        // A failed rename must never result in a second fork or rename the source.
        guard appStore.activeHostScope == lease.hostScope, normalizedOptional(fork.id) == fork.id, fork.id != id,
              fork.id != sourceID, !fork.isSubagentThread,
              WorkspacePathIdentity.normalizedPath(fork.dir) == WorkspacePathIdentity.normalizedPath(workspace.path),
              fork.resumeID != sourceID, fork.resumeID != id else { throw DesktopContinuationError.uncertain }
        var created = session(fork, in: workspace)
        var renamed = false
        do {
            if isSessionActionHostCurrent(lease.hostScope) {
                try await client.setThreadName(threadID: created.id, name: cleanTitle)
                created.title = cleanTitle
                renamed = true
            }
        } catch { /* The user can rename the existing copy from its menu. */ }
        guard appStore.activeHostScope == lease.hostScope else { return }
        _ = rememberWorkspace(workspace)
        clearWorkspaceUnavailable(workspace.id)
        upsert(created)
        desktopOrigins[HostSessionLease(hostScope: lease.hostScope, sessionID: created.id)] = id
        insertExpandedProjectID(created.projectID)
        guard isSelectionLeaseCurrent(intent), selectedSessionID == id, !Task.isCancelled else { return }

        // A queue receipt is already committed. Only transfer an unsent draft.
        let originalDraft = composerDraft(for: .session(id))
        // Attachments and file mentions may refer to the original workspace.
        // Preserve that entire draft there when creating a separate worktree.
        let keepOriginalDraft = !includeDraft || (separateWorktree && !originalDraft.attachments.isEmpty)
        var draft = keepOriginalDraft ? ComposerDraftSnapshot.empty : originalDraft
        if includeDraft, let state = desktopQueues[lease], !state.text.isEmpty {
            draft.text = ComposerDraftTextAppend.appending(state.text, to: draft.text)
        }
        if !draft.isEmpty {
            saveComposerDraft(draft, for: .session(created.id))
            if !keepOriginalDraft && !originalDraft.isEmpty { removeComposerDraft(for: .session(id)) }
            desktopQueues[lease]?.text = ""
        }
        guard let selection = commitSelection(
            projectID: created.projectID, sessionID: created.id, reason: .userOpen, ifCurrent: intent
        ) else { return }
        setErrorMessage(nil)
        disconnectWebSocket()
        await loadHistoryIfNeeded(for: created)
        guard isSelectionLeaseCurrent(selection) else { return }
        if created.isRunning { connectWebSocket(created) }
        if !renamed { setStatusMessage(L10n.text("ui.desktop_fork_rename_failed")) }
    }
}
