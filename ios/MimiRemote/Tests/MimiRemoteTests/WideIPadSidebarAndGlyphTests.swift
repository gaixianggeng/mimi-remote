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
