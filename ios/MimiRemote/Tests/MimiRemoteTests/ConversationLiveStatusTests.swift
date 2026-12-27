import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

final class ConversationLiveStatusTests: XCTestCase {
    // MARK: - 本轮输出 token 计数

    /// Codex 的 total 按整个会话累计：本轮只累加每次响应的 last，
    /// 限额刷新重发的同一份用量（total 不变）不能重复计入。
    func testCodexThreadCumulativeUsageCountsOnlyThisTurn() {
        var counter = TurnOutputTokenCounter.applying(sample(total: 900, last: 300), turnID: "turn-1", to: nil)
        counter = TurnOutputTokenCounter.started(turnID: "turn-2", previous: counter)
        counter = TurnOutputTokenCounter.applying(sample(total: 900, last: 300), turnID: "turn-2", to: counter)
        XCTAssertNil(counter.displayOutputTokens(activeTurnID: "turn-2"), "新一轮开头重发的上一轮用量不算本轮产出")

        counter = TurnOutputTokenCounter.applying(sample(total: 1_300, last: 400), turnID: "turn-2", to: counter)
        counter = TurnOutputTokenCounter.applying(sample(total: 1_300, last: 400), turnID: "turn-2", to: counter)
        counter = TurnOutputTokenCounter.applying(sample(total: 2_000, last: 700), turnID: "turn-2", to: counter)
        XCTAssertEqual(counter.displayOutputTokens(activeTurnID: "turn-2"), 1_100)
    }

    /// Claude bridge 的 total 每轮从零累计，turn 完成时再发一次同样的 total。
    func testClaudeTurnCumulativeUsageResetsEachTurn() {
        var counter = TurnOutputTokenCounter.started(turnID: "turn-1", previous: nil)
        counter = TurnOutputTokenCounter.applying(sample(total: 1_200, last: 1_200), turnID: "turn-1", to: counter)
        counter = TurnOutputTokenCounter.applying(sample(total: 1_200, last: 1_200), turnID: "turn-1", to: counter)
        XCTAssertEqual(counter.displayOutputTokens(activeTurnID: "turn-1"), 1_200)

        counter = TurnOutputTokenCounter.started(turnID: "turn-2", previous: counter)
        counter = TurnOutputTokenCounter.applying(sample(total: 500, last: 500), turnID: "turn-2", to: counter)
        counter = TurnOutputTokenCounter.applying(sample(total: 800, last: 300), turnID: "turn-2", to: counter)
        XCTAssertEqual(counter.displayOutputTokens(activeTurnID: "turn-2"), 800)
    }

    func testReplayedTurnStartAndLateSamplesDoNotCorruptCount() {
        var counter = TurnOutputTokenCounter.started(turnID: "turn-2", previous: nil)
        counter = TurnOutputTokenCounter.applying(sample(total: 400, last: 400), turnID: "turn-2", to: counter)
        counter = TurnOutputTokenCounter.started(turnID: "turn-2", previous: counter)
        XCTAssertEqual(counter.displayOutputTokens(activeTurnID: "turn-2"), 400, "重放同一 turn 的 started 不能清零")

        counter = TurnOutputTokenCounter.applying(sample(total: 99, last: 99), turnID: "turn-1", to: counter)
        XCTAssertEqual(counter.displayOutputTokens(activeTurnID: "turn-2"), 400, "迟到的上一轮用量不计入本轮")
        counter = TurnOutputTokenCounter.applying(sample(total: 400, last: 400), turnID: "turn-2", to: counter)
        XCTAssertEqual(counter.displayOutputTokens(activeTurnID: "turn-2"), 400, "旧轮事件之后重放当前用量不能再次计数")
        counter = TurnOutputTokenCounter.applying(sample(total: 700, last: 300), turnID: "turn-2", to: counter)
        XCTAssertEqual(counter.displayOutputTokens(activeTurnID: "turn-2"), 700)
    }

    func testCountIsHiddenWithoutObservedTurnStartOrForAnotherTurn() {
        let joinedMidTurn = TurnOutputTokenCounter.applying(sample(total: 5_000, last: 200), turnID: "turn-9", to: nil)
        XCTAssertNil(joinedMidTurn.displayOutputTokens(activeTurnID: "turn-9"), "中途进入时累加值偏小，不展示")

        var counter = TurnOutputTokenCounter.started(turnID: "turn-1", previous: nil)
        counter = TurnOutputTokenCounter.applying(sample(total: 100, last: 100), turnID: "turn-1", to: counter)
        XCTAssertNil(counter.displayOutputTokens(activeTurnID: "turn-2"))
    }

    func testLegacyUsageWithoutLastFallsBackToTotalDelta() {
        var counter = TurnOutputTokenCounter.started(turnID: "turn-1", previous: nil)
        counter = TurnOutputTokenCounter.applying(sample(total: 100, last: nil), turnID: "turn-1", to: counter)
        counter = TurnOutputTokenCounter.applying(sample(total: 50, last: nil), turnID: "turn-old", to: counter)
        counter = TurnOutputTokenCounter.applying(sample(total: 350, last: nil), turnID: "turn-1", to: counter)
        XCTAssertEqual(counter.displayOutputTokens(activeTurnID: "turn-1"), 250)
    }

    func testProjectorCarriesNumericTokenUsage() {
        var projector = CodexAppServerEventProjector()
        let usage = CodexAppServerNotification(method: "thread/tokenUsage/updated", params: .object([
            "threadId": .string("thread-1"), "turnId": .string("turn-1"),
            "tokenUsage": .object([
                "total": .object(["inputTokens": .int(100), "outputTokens": .int(50), "totalTokens": .int(150)]),
                "last": .object(["inputTokens": .int(60), "outputTokens": .int(20), "totalTokens": .int(80)])
            ])
        ]))
        guard case .sessionContext(let context, let metadata) = projector.project(usage) else {
            return XCTFail("expected token context")
        }
        XCTAssertEqual(metadata.turnID, "turn-1")
        XCTAssertEqual(context.tokenUsage?.total.outputTokens, 50)
        XCTAssertEqual(context.tokenUsage?.last?.outputTokens, 20)
    }

    // MARK: - 阶段与文案

    func testNoStatusWhenSessionIsNotRunning() {
        XCTAssertNil(makeStatus(session: session(status: "idle"), messages: []))
    }

    func testPhaseFollowsLatestInProgressActivityOfCurrentTurn() {
        let messages = [
            message(role: .user, content: "修一下"),
            activity(.runCommand, status: "completed"),
            activity(.editFile, status: "inProgress"),
            activity(.runCommand, status: "completed")
        ]
        XCTAssertEqual(makeStatus(messages: messages)?.phase, .editingFiles)

        let exploring = [
            message(role: .user, content: "看看"),
            activity(.runCommand, status: "inProgress", commandKind: .exploration)
        ]
        XCTAssertEqual(makeStatus(messages: exploring)?.phase, .exploring)
    }

    func testPhaseIgnoresPreviousTurnsAndDefaultsToThinking() {
        let messages = [
            activity(.toolCall, status: "inProgress"),
            message(role: .user, content: "下一轮")
        ]
        XCTAssertEqual(makeStatus(messages: messages)?.phase, .thinking)

        var command = activity(.runCommand, status: "inProgress")
        XCTAssertEqual(makeStatus(session: session(activeTurnID: "next"), messages: [command])?.phase, .thinking)
        command.turnLifecycle = .completed
        XCTAssertEqual(makeStatus(messages: [command])?.phase, .thinking)
    }

    func testUserWaitingStatesAndReplyingTakePriority() {
        let busy = [message(role: .user, content: "x"), activity(.runCommand, status: "inProgress")]
        XCTAssertEqual(makeStatus(session: session(status: "waiting_for_approval"), messages: busy)?.phase, .waitingForApproval)
        XCTAssertEqual(makeStatus(session: session(status: "waiting_for_input"), messages: busy)?.phase, .waitingForInput)
        XCTAssertEqual(makeStatus(messages: busy, foregroundActivity: .receivingAssistant)?.phase, .replying)
    }

    func testTextJoinsDurationTokensAndPhase() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let now = start.addingTimeInterval(315)
        var counter = TurnOutputTokenCounter.started(turnID: "turn-1", previous: nil)
        counter = TurnOutputTokenCounter.applying(sample(total: 3_150, last: 3_150), turnID: "turn-1", to: counter)
        let status = try XCTUnwrap(makeStatus(
            messages: [message(role: .user, content: "x"), activity(.toolCall, status: "inProgress")],
            runtimeActivity: RuntimeActivitySnapshot(turnStartedAt: start, lastActivityAt: now),
            tokenCounter: counter
        ))
        XCTAssertEqual(
            status.text(at: now),
            ["5m 15s", L10n.format("ui.live_status_tokens_value", "3.1k"), L10n.text("ui.live_status_calling_tools")]
                .joined(separator: " · ")
        )
        XCTAssertFalse(status.isWarning(at: now))
    }

    func testStaleAndDisconnectedStatesWarn() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let snapshot = RuntimeActivitySnapshot(turnStartedAt: start, lastActivityAt: start)
        let stale = try XCTUnwrap(makeStatus(messages: [], runtimeActivity: snapshot))
        let later = start.addingTimeInterval(125)
        XCTAssertTrue(stale.isWarning(at: later))
        XCTAssertTrue(stale.text(at: later).hasSuffix(L10n.format("ui.live_status_no_new_events_value", "2m 5s")))
        XCTAssertTrue(stale.animates)

        let waiting = try XCTUnwrap(makeStatus(session: session(status: "waiting_for_approval"), messages: [], runtimeActivity: snapshot))
        XCTAssertFalse(waiting.isWarning(at: later), "等用户审批时长时间无事件是正常的")

        let offline = try XCTUnwrap(makeStatus(messages: [], runtimeActivity: snapshot, readiness: .reconnecting))
        XCTAssertTrue(offline.isWarning(at: start))
        XCTAssertFalse(offline.animates)
        XCTAssertTrue(offline.text(at: start).hasSuffix(L10n.text("ui.live_status_reconnecting")))
    }

    func testPreparationStagesDoNotReuseOldTurnStatisticsOrWarn() throws {
        let old = Date(timeIntervalSince1970: 1)
        let now = old.addingTimeInterval(600)
        for readiness in [ConversationReadiness.sending, .loadingHistory, .connecting] {
            let status = try XCTUnwrap(makeStatus(
                session: session(status: readiness == .sending ? "history" : "running"),
                messages: [],
                runtimeActivity: RuntimeActivitySnapshot(turnStartedAt: old, lastActivityAt: old),
                readiness: readiness
            ))
            XCTAssertEqual(status.text(at: now), readiness.title)
            XCTAssertFalse(status.isWarning(at: now))
            XCTAssertTrue(status.animates)
        }
        for readiness in [ConversationReadiness.disconnected, .failed, .unavailable(.credentialsInvalid)] {
            let status = try XCTUnwrap(makeStatus(messages: [], readiness: readiness))
            XCTAssertEqual(status.text(at: now), readiness.title)
            XCTAssertTrue(status.isWarning(at: now))
            XCTAssertFalse(status.animates)
        }
        let observing = try XCTUnwrap(makeStatus(messages: [], readiness: .observing))
        XCTAssertFalse(observing.isWarning(at: now))
        XCTAssertFalse(observing.animates)
    }

    /// 久置后台或长时间未打开后重开：绝不拿旧缓存时间戳累加出 `1h 14m · 思考中…`（#1687）。
    func testResumingTurnShowsHonestFeedbackWhenCacheIsStaleOrMissingActivity() throws {
        let turnStart = Date(timeIntervalSince1970: 1_000)
        let staleActivity = turnStart.addingTimeInterval(20)
        let reopenedAt = turnStart.addingTimeInterval(74 * 60)

        for (feedback, expectedTitle) in [
            (ConversationLiveStatus.ResumingFeedback.connecting, L10n.text("ui.connecting")),
            (.syncing, L10n.text("ui.live_status_syncing_progress")),
        ] {
            let status = try XCTUnwrap(ConversationLiveStatus.make(
                session: session(),
                messages: [message(role: .user, content: "继续", turnID: "turn-1", createdAt: turnStart)],
                foregroundActivity: nil,
                runtimeActivity: RuntimeActivitySnapshot(turnStartedAt: turnStart, lastActivityAt: staleActivity),
                tokenCounter: nil,
                readiness: .resumingTurn,
                resumingSince: reopenedAt,
                resumingFeedback: feedback
            ))
            XCTAssertEqual(status.text(at: reopenedAt), expectedTitle)
            XCTAssertFalse(status.text(at: reopenedAt).contains("1h 14m"))
            XCTAssertFalse(status.isWarning(at: reopenedAt))
            XCTAssertTrue(status.animates)
        }

        // 冷启动/无近期活动时间戳时同样首帧即提示同步，不冒充正在思考。
        let coldStatus = try XCTUnwrap(ConversationLiveStatus.make(
            session: session(),
            messages: [message(role: .user, content: "继续", turnID: "turn-1", createdAt: turnStart)],
            foregroundActivity: nil,
            runtimeActivity: nil,
            tokenCounter: nil,
            readiness: .resumingTurn,
            resumingSince: reopenedAt,
            resumingFeedback: .syncing
        ))
        XCTAssertEqual(coldStatus.text(at: reopenedAt), L10n.text("ui.live_status_syncing_progress"))
    }

    /// 短暂离开且缓存新鲜时在防闪宽限期内保留 #1423 平滑衔接，超出宽限期自动切为明确等待文案。
    func testResumingTurnKeepsProgressBrieflyForFreshCacheThenSwitchesAfterGrace() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let lastEvent = start.addingTimeInterval(10)
        let reopenedAt = start.addingTimeInterval(15)
        let status = try XCTUnwrap(ConversationLiveStatus.make(
            session: session(),
            messages: [message(role: .user, content: "开始", turnID: "turn-1", createdAt: start)],
            foregroundActivity: nil,
            runtimeActivity: RuntimeActivitySnapshot(turnStartedAt: start, lastActivityAt: lastEvent),
            tokenCounter: nil,
            readiness: .resumingTurn,
            resumingSince: reopenedAt,
            resumingFeedback: .syncing
        ))
        XCTAssertEqual(
            status.text(at: reopenedAt.addingTimeInterval(0.5)),
            "15s · \(L10n.text("ui.live_status_thinking"))"
        )
        XCTAssertEqual(
            status.text(at: reopenedAt.addingTimeInterval(ConversationLiveStatus.resumingGraceInterval)),
            L10n.text("ui.live_status_syncing_progress")
        )
    }

    /// 真实 SwiftUI 布局与双语文案测量：小屏 iPhone（320pt）深浅色下「正在同步最新进展…」与英文版均单行完整显示不截断。
    @MainActor
    func testResumingFeedbackRowFitsSingleLineInCompactLayout() throws {
        let layout = ConversationLayout(containerWidth: 320, horizontalSizeClass: .compact)
        let themeStore = ThemeStore()
        let font = UIFont.systemFont(ofSize: 14, weight: .medium)
        for sample in ["正在同步最新进展…", "Syncing latest progress…", "正在连接…", "Connecting…"] {
            let textWidth = ceil((sample as NSString).size(withAttributes: [.font: font]).width)
            // 16pt 圆点 + 8pt 间距 + 文字应远小于 320pt 紧凑画布的气泡最大宽度。
            XCTAssertLessThan(textWidth + 24, layout.assistantBubbleMaxWidth, "小屏下文案不应截断：\(sample)")
        }

        let start = Date(timeIntervalSince1970: 1_000)
        let reopenedAt = start.addingTimeInterval(74 * 60)
        for scheme in [ColorScheme.dark, .light] {
            for feedback in [ConversationLiveStatus.ResumingFeedback.connecting, .syncing] {
                let status = try XCTUnwrap(ConversationLiveStatus.make(
                    session: session(),
                    messages: [],
                    foregroundActivity: nil,
                    runtimeActivity: RuntimeActivitySnapshot(turnStartedAt: start, lastActivityAt: start),
                    tokenCounter: nil,
                    readiness: .resumingTurn,
                    resumingSince: reopenedAt,
                    resumingFeedback: feedback
                ))
                let view = ConversationLiveStatusRow(content: .live(status), layout: layout)
                    .environmentObject(themeStore)
                    .environment(\.colorScheme, scheme)
                    .environment(\.scenePhase, .inactive)
                let host = UIHostingController(rootView: view)
                let fitted = host.sizeThatFits(in: CGSize(width: 320, height: UIView.layoutFittingExpandedSize.height))
                XCTAssertGreaterThanOrEqual(fitted.height, 32)
                XCTAssertLessThanOrEqual(fitted.height, 44)
                XCTAssertLessThanOrEqual(fitted.width, 320)
            }
        }
    }

    func testColdOpenPrefersEarlierUserMessageOfCurrentTurn() throws {
        let userSentAt = Date(timeIntervalSince1970: 500)
        let fallbackSnapshot = RuntimeActivitySnapshot(
            turnStartedAt: Date(timeIntervalSince1970: 800),
            lastActivityAt: Date(timeIntervalSince1970: 800)
        )
        let status = try XCTUnwrap(makeStatus(
            messages: [message(role: .user, content: "x", createdAt: userSentAt)],
            runtimeActivity: fallbackSnapshot
        ))
        XCTAssertEqual(status.startedAt, userSentAt)

        let previousTurn = try XCTUnwrap(makeStatus(
            messages: [message(role: .user, content: "x", turnID: "turn-0", createdAt: userSentAt)],
            runtimeActivity: fallbackSnapshot
        ))
        XCTAssertEqual(previousTurn.startedAt, fallbackSnapshot.turnStartedAt, "上一轮的用户消息不能当作本轮开始")
    }

    func testCompactTokenCount() {
        XCTAssertEqual(ConversationLiveStatus.compactTokenCount(999), "999")
        XCTAssertEqual(ConversationLiveStatus.compactTokenCount(1_000), "1k")
        XCTAssertEqual(ConversationLiveStatus.compactTokenCount(3_150), "3.1k")
        XCTAssertEqual(ConversationLiveStatus.compactTokenCount(2_400_000), "2.4M")
    }

    func testGlyphHoldsStaticFrameWhenNotAnimating() {
        for index in 0..<ConversationLiveStatusGlyph.dotCount {
            let first = ConversationLiveStatusGlyph.dot(index: index, time: 10, animates: false)
            let later = ConversationLiveStatusGlyph.dot(index: index, time: 12.3, animates: false)
            XCTAssertEqual(first, later)
            XCTAssertGreaterThan(first.radius, 0, "暂停时保留完整四点图标")
        }
    }

    func testGlyphChangesFormationAndStaysInsideItsFixedBounds() {
        typealias Glyph = ConversationLiveStatusGlyph
        XCTAssertNotEqual(
            Glyph.dot(index: 0, time: 0, animates: true),
            Glyph.dot(index: 0, time: 1.2, animates: true)
        )
        XCTAssertEqual(Glyph.dot(index: 3, time: 9, animates: true).radius, 0, accuracy: 1e-10)
        for time in stride(from: 0.0, through: Glyph.loopDuration, by: 1.0 / 30) {
            for index in 0..<Glyph.dotCount {
                let dot = Glyph.dot(index: index, time: time, animates: true)
                XCTAssertTrue(dot.x.isFinite && dot.y.isFinite && dot.radius.isFinite)
                XCTAssertGreaterThanOrEqual(dot.radius, 0)
                XCTAssertLessThanOrEqual(abs(dot.x) + dot.radius, 0.5)
                XCTAssertLessThanOrEqual(abs(dot.y) + dot.radius, 0.5)
            }
        }
    }

    func testGlyphTransitionsAndLoopHaveNoPositionOrSizeJump() {
        typealias Glyph = ConversationLiveStatusGlyph
        let boundaries = [
            Glyph.formationDuration,
            Glyph.formationDuration + Glyph.transitionDuration,
            Glyph.loopDuration - Glyph.transitionDuration,
            Glyph.loopDuration
        ]
        for boundary in boundaries {
            for index in 0..<Glyph.dotCount {
                let before = Glyph.dot(index: index, time: boundary - 1e-6, animates: true)
                let after = Glyph.dot(index: index, time: boundary + 1e-6, animates: true)
                XCTAssertEqual(before.x, after.x, accuracy: 1e-5)
                XCTAssertEqual(before.y, after.y, accuracy: 1e-5)
                XCTAssertEqual(before.radius, after.radius, accuracy: 1e-5)
                let nextLoop = Glyph.dot(index: index, time: boundary + Glyph.loopDuration + 1e-6, animates: true)
                XCTAssertEqual(after.x, nextLoop.x, accuracy: 1e-5)
                XCTAssertEqual(after.y, nextLoop.y, accuracy: 1e-5)
                XCTAssertEqual(after.radius, nextLoop.radius, accuracy: 1e-5)
            }
        }
    }

    // MARK: - 时间线尾部只保留一个等待提示（#782）

    /// 实时状态行在任何连接阶段都已占据时间线尾部；后台补齐历史不再另起第二行。
    @MainActor
    func testLiveStatusRowAbsorbsHistoryLoadingInEveryReadiness() {
        let readinesses: [ConversationReadiness] = [
            .sending, .loadingHistory, .connecting, .live, .observing,
            .reconnecting, .disconnected, .failed, .unavailable(.credentialsInvalid)
        ]
        for readiness in readinesses {
            XCTAssertFalse(
                showsInlineHistoryLoading(liveStatusReadiness: readiness),
                "\(readiness) 时尾部只保留实时状态行"
            )
        }
        XCTAssertTrue(
            showsInlineHistoryLoading(liveStatusReadiness: nil),
            "没有实时状态行的已完成会话补齐历史时仍显示加载提示"
        )
    }

    // MARK: - Fixtures

    @MainActor
    private func showsInlineHistoryLoading(liveStatusReadiness: ConversationReadiness?) -> Bool {
        ConversationTimelineView.shouldShowInlineHistoryLoading(
            timelineItemsAreEmpty: false,
            isHistoryLoading: true,
            isLoadingEarlierHistory: false,
            hasHistorySavingsNotice: false,
            liveStatusReadiness: liveStatusReadiness
        )
    }

    private func sample(total: Int, last: Int?) -> AppServerTokenUsageSample {
        AppServerTokenUsageSample(
            total: .init(inputTokens: nil, outputTokens: total, totalTokens: nil),
            last: last.map { .init(inputTokens: nil, outputTokens: $0, totalTokens: nil) }
        )
    }

    private func session(status: String = "running", activeTurnID: TurnID? = "turn-1") -> AgentSession {
        AgentSession(
            id: "thread-1",
            projectID: "project-1",
            project: "Project",
            dir: "/workspace",
            title: "Live",
            status: status,
            source: "codex",
            resumeID: nil,
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 2),
            activeTurnID: activeTurnID
        )
    }

    private func message(
        role: ConversationMessage.Role,
        content: String,
        turnID: TurnID? = nil,
        createdAt: Date = Date(timeIntervalSince1970: 100)
    ) -> ConversationMessage {
        ConversationMessage(turnID: turnID, role: role, content: content, createdAt: createdAt)
    }

    private func activity(
        _ category: ConversationActivityCategory,
        status: String,
        commandKind: ConversationCommandPresentationKind? = nil
    ) -> ConversationMessage {
        ConversationMessage(
            turnID: "turn-1",
            role: .system,
            kind: category == .editFile ? .fileChangeSummary : .commandSummary,
            content: "",
            activityPayload: ConversationActivityPayload(
                category: category,
                displayTitle: "activity",
                status: status,
                commandPresentationKind: commandKind
            )
        )
    }

    private func makeStatus(
        session: AgentSession? = nil,
        messages: [ConversationMessage],
        foregroundActivity: SessionForegroundActivity? = nil,
        runtimeActivity: RuntimeActivitySnapshot? = nil,
        tokenCounter: TurnOutputTokenCounter? = nil,
        readiness: ConversationReadiness = .live
    ) -> ConversationLiveStatus? {
        ConversationLiveStatus.make(
            session: session ?? self.session(),
            messages: messages,
            foregroundActivity: foregroundActivity,
            runtimeActivity: runtimeActivity,
            tokenCounter: tokenCounter,
            readiness: readiness
        )
    }
}
