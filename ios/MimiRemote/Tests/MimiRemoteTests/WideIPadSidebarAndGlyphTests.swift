import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class WideIPadSidebarAndGlyphTests: XCTestCase {
    func testGeometricGlyphResolverIsDeterministicAndDistributesAcrossKindsAndPalettes() {
        let first = SessionGeometricGlyphResolver.spec(for: "session-alpha-001")
        let repeatCall = SessionGeometricGlyphResolver.spec(for: "session-alpha-001")
        XCTAssertEqual(first, repeatCall)

        var seenKinds = Set<SessionGeometricGlyphKind>()
        var seenPalettes = Set<Int>()
        for index in 0..<64 {
            let spec = SessionGeometricGlyphResolver.spec(for: "session-\(index)-uuid")
            seenKinds.insert(spec.kind)
            seenPalettes.insert(spec.paletteIndex)
        }
        XCTAssertEqual(seenKinds.count, SessionGeometricGlyphKind.allCases.count)
        XCTAssertEqual(seenPalettes.count, SessionGeometricGlyphResolver.normalPaletteCount)
    }

    func testRunningGlyphsBreatheSmoothlyWithoutDisappearingOrPulsingInUnison() {
        let start: TimeInterval = 800_000_000
        let glyph = SessionGeometricGlyphResolver.spec(for: "session-alpha-001")
        let samples = (0...72).map { glyph.runningOpacity(at: start + Double($0) / 24) }

        XCTAssertTrue(samples.allSatisfy { (0.5...1).contains($0) })
        XCTAssertTrue(samples.contains { $0 < 0.6 })
        XCTAssertTrue(samples.contains { $0 > 0.95 })
        XCTAssertTrue(zip(samples, samples.dropFirst()).allSatisfy { abs($0 - $1) < 0.05 })

        let simultaneous = (0..<16).map {
            SessionGeometricGlyphResolver.spec(for: "session-\($0)").runningOpacity(at: start)
        }
        XCTAssertTrue(simultaneous.contains { abs($0 - samples[0]) > 0.15 })
    }

    func testGeometricGlyphVisualStatePrioritizesSidebarKindAndSessionStatus() {
        let activeSession = makeSession(id: "s-run", projectID: "p-1", status: "running", runtimeProvider: "codex")
        let failedSession = makeSession(id: "s-fail", projectID: "p-1", status: "failed", runtimeProvider: "agy")
        let idleSession = makeSession(id: "s-idle", projectID: "p-1", status: "history", runtimeProvider: "claude")

        XCTAssertEqual(SessionGeometricGlyphResolver.visualState(for: idleSession, kind: .needYou), .needsAttention)
        XCTAssertEqual(SessionGeometricGlyphResolver.visualState(for: idleSession, kind: .running), .running)
        XCTAssertEqual(SessionGeometricGlyphResolver.visualState(for: activeSession, kind: .recent), .normal)
        XCTAssertEqual(SessionGeometricGlyphResolver.visualState(for: activeSession), .running)
        XCTAssertEqual(SessionGeometricGlyphResolver.visualState(for: failedSession), .needsAttention)
        XCTAssertEqual(SessionGeometricGlyphResolver.visualState(for: idleSession), .normal)
    }

    func testWideSidebarPolicySignalPriorityAndCrossProjectAttention() {
        let attention = makeSession(id: "s-att", projectID: "p-a", status: "waiting_approval", runtimeProvider: "agy")
        let runningSame = makeSession(id: "s-run-a", projectID: "p-a", status: "running", runtimeProvider: "codex")
        let runningOther = makeSession(id: "s-run-b", projectID: "p-b", status: "running", runtimeProvider: "codex")
        let recent = makeSession(id: "s-rec", projectID: "p-c", status: "history", runtimeProvider: "claude")

        let sections: [SessionSidebarSection] = [
            SessionSidebarSection(kind: .needYou, sessions: [attention]),
            SessionSidebarSection(kind: .running, sessions: [runningSame, runningOther]),
            SessionSidebarSection(kind: .recent, sessions: [recent]),
        ]

        XCTAssertEqual(WideSidebarPolicy.workspaceSignal(for: "p-a", sections: sections), .needsAttention)
        XCTAssertEqual(WideSidebarPolicy.workspaceSignal(for: "p-b", sections: sections), .running)
        XCTAssertEqual(WideSidebarPolicy.workspaceSignal(for: "p-c", sections: sections), .none)

        XCTAssertTrue(WideSidebarPolicy.hasCrossProjectAttention(sections: sections))
        XCTAssertTrue(WideSidebarPolicy.hasCrossProjectAttention(sections: sections, excludingWorkspaceID: "p-b"))
        XCTAssertFalse(WideSidebarPolicy.hasCrossProjectAttention(sections: sections, excludingWorkspaceID: "p-a"))
    }

    func testWideSidebarPolicySeparatesSelectedListVsOpenSessionContextFocus() {
        XCTAssertEqual(
            WideSidebarPolicy.workspaceFocusStyle(
                workspaceID: "law",
                selectedWorkspaceID: "law",
                openSessionProjectID: nil,
                isViewingSession: false
            ),
            .selected
        )
        XCTAssertEqual(
            WideSidebarPolicy.workspaceFocusStyle(
                workspaceID: "law",
                selectedWorkspaceID: "all",
                openSessionProjectID: "law",
                isViewingSession: true
            ),
            .context
        )
        XCTAssertEqual(
            WideSidebarPolicy.workspaceFocusStyle(
                workspaceID: "all",
                selectedWorkspaceID: "all",
                openSessionProjectID: "law",
                isViewingSession: true
            ),
            .inactive
        )
    }

    func testWideSidebarPolicySplitsDutyAndRecentWithDeduplicationAndAutoCollapse() {
        let s1 = makeSession(id: "s-1", projectID: "p-1", status: "waiting_approval", runtimeProvider: "agy")
        let s2 = makeSession(id: "s-2", projectID: "p-2", status: "running", runtimeProvider: "codex")
        let s3 = makeSession(id: "s-3", projectID: "p-1", status: "history", runtimeProvider: "claude")

        let activeSections: [SessionSidebarSection] = [
            SessionSidebarSection(kind: .needYou, sessions: [s1]),
            SessionSidebarSection(kind: .running, sessions: [s2, s1]),
            SessionSidebarSection(kind: .recent, sessions: [s1, s2, s3]),
        ]
        let buckets = WideSidebarPolicy.splitDutyAndRecent(sections: activeSections, maxDutyRows: 1, maxRecentRows: 8)
        XCTAssertEqual(buckets.dutyRows.map(\.id), ["s-1"])
        XCTAssertEqual(buckets.dutyOverflowCount, 1)
        XCTAssertEqual(buckets.recentRows.map(\.id), ["s-3"])
        XCTAssertTrue(buckets.hasAnyAttention)

        let quietSections: [SessionSidebarSection] = [
            SessionSidebarSection(kind: .recent, sessions: [s3]),
        ]
        let quietBuckets = WideSidebarPolicy.splitDutyAndRecent(sections: quietSections)
        XCTAssertTrue(quietBuckets.dutyRows.isEmpty)
        XCTAssertFalse(quietBuckets.hasAnyAttention)
        XCTAssertEqual(quietBuckets.recentRows.map(\.id), ["s-3"])
    }

    func testRuntimeFilterMatchingAndProjectionCacheFiltering() {
        let codex = makeSession(id: "r-codex", projectID: "p-1", status: "history", runtimeProvider: "codex")
        let agy = makeSession(id: "r-agy", projectID: "p-1", status: "history", runtimeProvider: "agy")
        let claude = makeSession(id: "r-claude", projectID: "p-1", status: "history", runtimeProvider: "claude")

        XCTAssertTrue(WorkspaceSessionRuntimeChoice.codex.matches(codex))
        XCTAssertFalse(WorkspaceSessionRuntimeChoice.codex.matches(agy))
        XCTAssertTrue(WorkspaceSessionRuntimeChoice.agy.matches(agy))
        XCTAssertTrue(WorkspaceSessionRuntimeChoice.claude.matches(claude))

        let appStore = AppStore()
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore()
        )
        sessionStore.sessions = [codex, agy, claude]

        let cache = SessionListProjectionCache()
        let now = Date()
        let allSnap = cache.snapshot(
            sessionStore: sessionStore,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            runtimeFilter: .all,
            usesWideIPadRow: true,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: now,
            calendar: .current
        )
        XCTAssertEqual(Set(allSnap.visibleSessions.map { $0.id }), Set(["r-codex", "r-agy", "r-claude"]))

        let agySnap = cache.snapshot(
            sessionStore: sessionStore,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            runtimeFilter: .single(.agy),
            usesWideIPadRow: true,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: now,
            calendar: .current
        )
        XCTAssertEqual(agySnap.visibleSessions.map { $0.id }, ["r-agy"])
        XCTAssertEqual(cache.missCount, 2)

        // Repeat same runtimeFilter hits cache O(1)
        _ = cache.snapshot(
            sessionStore: sessionStore,
            selectedWorkspaceID: "all",
            selectedStatus: .all,
            runtimeFilter: .single(.agy),
            usesWideIPadRow: true,
            visibleSessionID: nil,
            coordinatorMembership: nil,
            now: now,
            calendar: .current
        )
        XCTAssertEqual(cache.hitCount, 1)
    }

    func testWideHeaderSearchPlaceholderUsesCleanScopeQueryWithoutCountArtifact() {
        let allPlaceholder = WideSessionListHeaderBar<EmptyView>.searchPlaceholder(
            isAllWorkspaces: true,
            scopeTitle: "全部"
        )
        XCTAssertFalse(allPlaceholder.isEmpty)
        XCTAssertFalse(allPlaceholder.contains("个 ·"))

        let scopedPlaceholder = WideSessionListHeaderBar<EmptyView>.searchPlaceholder(
            isAllWorkspaces: false,
            scopeTitle: "Code"
        )
        XCTAssertTrue(scopedPlaceholder.contains("Code"))
        XCTAssertFalse(scopedPlaceholder.contains("个 ·"))
        XCTAssertGreaterThan(AdaptiveRuntimeFilterControl.minimumScrollableWidth, 100)
    }

    func testGeometricGlyphStatusPipOnlyShowsForFailedStatus() {
        let idle = makeSession(id: "s-idle", projectID: "p-1", status: "history", runtimeProvider: "codex")
        let running = makeSession(id: "s-run", projectID: "p-1", status: "running", runtimeProvider: "codex")
        let waiting = makeSession(id: "s-wait", projectID: "p-1", status: "waiting_for_input", runtimeProvider: "codex")
        let failed = makeSession(id: "s-fail", projectID: "p-1", status: "failed", runtimeProvider: "codex")

        XCTAssertFalse(SessionIndexRow.showsGeometricStatusPip(for: idle.displayStatus(foregroundActivity: nil)))
        XCTAssertFalse(SessionIndexRow.showsGeometricStatusPip(for: running.displayStatus(foregroundActivity: nil)))
        XCTAssertFalse(SessionIndexRow.showsGeometricStatusPip(for: waiting.displayStatus(foregroundActivity: nil)))
        XCTAssertTrue(SessionIndexRow.showsGeometricStatusPip(for: failed.displayStatus(foregroundActivity: nil)))
    }

    func testCompactStatusPillSpecForComputerRunningWaitingAndLocalRunning() {
        var computerRunning = makeSession(
            id: "s-comp-run",
            projectID: "p-1",
            status: "history",
            runtimeProvider: "agy"
        )
        computerRunning.writerHeldElsewhere = true
        computerRunning.externalSyncState = ExternalSessionSyncState(activity: .busy)
        let computerRunningStatus = computerRunning.displayStatus(foregroundActivity: nil)
        let computerRunningPill = SessionIndexRow.compactStatusPillSpec(
            for: computerRunning,
            status: computerRunningStatus
        )
        XCTAssertEqual(computerRunningPill.leading, .systemImage("desktopcomputer"))
        XCTAssertTrue(computerRunningPill.title.isEmpty)
        XCTAssertEqual(computerRunningPill.accessibilityLabel, computerRunningStatus.title)
        XCTAssertEqual(computerRunningPill.tone, .computerRunningIcon)
        XCTAssertEqual(WorkspaceSessionGroup.of(computerRunning), .running)
        let partition = SessionListPartition(sessions: [computerRunning])
        XCTAssertEqual(partition.active.map(\.id), [computerRunning.id])

        var computerWaiting = makeSession(
            id: "s-comp-wait",
            projectID: "p-1",
            status: "running",
            runtimeProvider: "claude"
        )
        computerWaiting.canAcceptDirectInput = false
        computerWaiting.claudeOwner = ClaudeSessionOwner(
            entrypoint: "cli",
            kind: "interactive",
            status: "waiting",
            pid: 7,
            waitingKind: .permission
        )
        let computerWaitingStatus = computerWaiting.displayStatus(foregroundActivity: nil)
        let computerWaitingPill = SessionIndexRow.compactStatusPillSpec(
            for: computerWaiting,
            status: computerWaitingStatus
        )
        XCTAssertEqual(computerWaitingPill.tone, .awaitingReplyIcon)
        XCTAssertEqual(computerWaitingPill.accessibilityLabel, computerWaitingStatus.title)

        let localWaiting = makeSession(
            id: "s-local-wait",
            projectID: "p-1",
            status: "waiting_for_input",
            runtimeProvider: "codex"
        )
        let localWaitingStatus = localWaiting.displayStatus(foregroundActivity: nil)
        let localWaitingPill = SessionIndexRow.compactStatusPillSpec(
            for: localWaiting,
            status: localWaitingStatus
        )
        XCTAssertEqual(localWaitingPill.tone, .awaitingReplyIcon)
        XCTAssertEqual(localWaitingPill.accessibilityLabel, localWaitingStatus.title)

        var localRunning = makeSession(
            id: "s-local-run",
            projectID: "p-1",
            status: "running",
            runtimeProvider: "codex"
        )
        localRunning.activeTurnID = "turn-1"
        let localRunningStatus = localRunning.displayStatus(foregroundActivity: nil)
        let localRunningPill = SessionIndexRow.compactStatusPillSpec(
            for: localRunning,
            status: localRunningStatus
        )
        XCTAssertEqual(localRunningPill.leading, .activeDot)
        XCTAssertEqual(localRunningPill.title, localRunningStatus.title)
        XCTAssertEqual(localRunningPill.tone, .localRunning)
    }

    func testGeometricGlyphComputerRunningAndUnreadRowsStaySingleLineOnPhoneWidth() throws {
        let suite = "WideIPadSidebarAndGlyphTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let now = Date(timeIntervalSince1970: 1_780_000_000)

        var runningOnComputer = makeSession(
            id: "s-agy-comp",
            projectID: "p-1",
            status: "history",
            runtimeProvider: "agy"
        )
        runningOnComputer.title = "Ops 目录会话小红书文案"
        runningOnComputer.sessionOrigin = "other"
        runningOnComputer.writerHeldElsewhere = true
        runningOnComputer.externalSyncState = ExternalSessionSyncState(activity: .busy)

        let runningRow = SessionIndexRow(
            session: runningOnComputer,
            foregroundActivity: nil,
            isSelected: false,
            isPinned: false,
            isArchived: false,
            reminder: nil,
            isObserving: true,
            isUnread: false,
            density: .compact,
            leadingSlot: .geometricGlyph,
            showsRuntimeBadge: false,
            currentDate: { now }
        )
        .environmentObject(theme)
        .environment(\.dynamicTypeSize, .large)
        .frame(width: 350)

        let runningHeight = try XCTUnwrap(ImageRenderer(content: runningRow).uiImage).size.height
        XCTAssertEqual(runningHeight, SessionIndexRow.libraryRowMinimumHeight, accuracy: 0.5)

        var unreadHistory = makeSession(
            id: "s-agy-unread",
            projectID: "p-1",
            status: "history",
            runtimeProvider: "agy"
        )
        unreadHistory.title = "Grok 视频生成小红书文案"
        unreadHistory.sessionOrigin = "other"

        let unreadRow = SessionIndexRow(
            session: unreadHistory,
            foregroundActivity: nil,
            isSelected: false,
            isPinned: false,
            isArchived: false,
            reminder: nil,
            isObserving: false,
            isUnread: true,
            density: .compact,
            leadingSlot: .geometricGlyph,
            showsRuntimeBadge: false,
            currentDate: { now }
        )
        .environmentObject(theme)
        .environment(\.dynamicTypeSize, .large)
        .frame(width: 350)

        let unreadHeight = try XCTUnwrap(ImageRenderer(content: unreadRow).uiImage).size.height
        XCTAssertEqual(unreadHeight, SessionIndexRow.libraryRowMinimumHeight, accuracy: 0.5)
    }

    func testRuntimeBadgeIdentifiesTheAssistantRegardlessOfOrigin() {
        var agyCLI = makeSession(id: "agy-cli", projectID: "p-1", status: "history", runtimeProvider: "agy")
        agyCLI.sessionOrigin = "cli"
        var agyOther = makeSession(id: "agy-other", projectID: "p-1", status: "history", runtimeProvider: "agy")
        agyOther.sessionOrigin = "other"
        let agyUnknown = makeSession(id: "agy-unknown", projectID: "p-1", status: "history", runtimeProvider: "agy")
        var codex = makeSession(id: "codex", projectID: "p-1", status: "history", runtimeProvider: "codex")
        codex.sessionOrigin = "other"

        for showsRuntimeBadge in [true, false] {
            XCTAssertEqual(
                SessionIndexRow.badgeTitle(
                    for: agyCLI,
                    leadingSlot: .geometricGlyph,
                    showsRuntimeBadge: showsRuntimeBadge
                ),
                showsRuntimeBadge ? "Agy" : nil
            )
            XCTAssertEqual(
                SessionIndexRow.badgeTitle(
                    for: agyOther,
                    leadingSlot: .geometricGlyph,
                    showsRuntimeBadge: showsRuntimeBadge
                ),
                showsRuntimeBadge ? "Agy" : nil
            )
            XCTAssertEqual(
                SessionIndexRow.badgeTitle(
                    for: codex,
                    leadingSlot: .geometricGlyph,
                    showsRuntimeBadge: showsRuntimeBadge
                ),
                showsRuntimeBadge ? "Codex" : nil,
                "Non-Antigravity sessions must never pick up an origin badge"
            )
        }
        XCTAssertEqual(
            SessionIndexRow.badgeTitle(for: agyUnknown, leadingSlot: .geometricGlyph, showsRuntimeBadge: true),
            "Agy"
        )
        XCTAssertNil(
            SessionIndexRow.badgeTitle(for: agyUnknown, leadingSlot: .geometricGlyph, showsRuntimeBadge: false)
        )

        var alias = makeSession(id: "agy-alias", projectID: "p-1", status: "history", runtimeProvider: "antigravity")
        alias.sessionOrigin = "other"
        XCTAssertEqual(SessionRuntimePresentation.listPresentation(for: alias)?.kind, .antigravity)
        XCTAssertEqual(alias.antigravityOriginBadgeTitle, "Other")
        XCTAssertEqual(WorkspaceSessionRuntimeChoice.agy.matches(alias), true)
        XCTAssertEqual(WorkspaceSessionRuntimeChoice.codex.matches(alias), false)
    }

    private func makeSession(
        id: String,
        projectID: String,
        status: String,
        runtimeProvider: String
    ) -> AgentSession {
        let now = Date()
        return AgentSession(
            id: id,
            projectID: projectID,
            project: projectID,
            dir: "/tmp/\(projectID)",
            title: "Session \(id)",
            status: status,
            source: runtimeProvider,
            runtimeProvider: runtimeProvider,
            resumeID: nil,
            createdAt: now,
            updatedAt: now
        )
    }
}
