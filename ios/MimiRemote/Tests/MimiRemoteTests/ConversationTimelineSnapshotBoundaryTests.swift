import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class ConversationTimelineSnapshotBoundaryTests: XCTestCase {
    func testSourceSnapshotKeepsScopeMetadataAndMessagesTogether() throws {
        let store = ConversationStore()
        store.activate(profileID: "profile-a")
        store.appendUser("A", sessionID: "thread")

        let scopeA = ScopedSessionID(profileID: "profile-a", sessionID: "thread")
        let scopeB = ScopedSessionID(profileID: "profile-b", sessionID: "thread")
        let sourceA = store.timelineSource(for: scopeA.sessionID)
        store.activate(profileID: scopeB.profileID)
        let sourceB = store.timelineSource(for: scopeB.sessionID)

        XCTAssertEqual(sourceA.scope, scopeA)
        XCTAssertEqual(try XCTUnwrap(sourceA.messages.first).content, "A")
        XCTAssertGreaterThan(sourceA.revision, 0)
        XCTAssertEqual(sourceA.versions.live, sourceA.revision)
        XCTAssertEqual(sourceB.scope, scopeB)
        XCTAssertTrue(sourceB.messages.isEmpty)
        XCTAssertEqual(sourceB.revision, 0)
    }

    func testInitialHistorySnapshotIsReplacementInsteadOfLive() {
        let store = ConversationStore()
        store.activate(profileID: "profile")
        let scope = ScopedSessionID(profileID: "profile", sessionID: "thread")
        store.replaceHistorySnapshot(
            [Self.history(id: "latest", content: "历史", clientMessageID: "history-client")],
            sessionID: scope.sessionID
        )

        let snapshot = ConversationTimelineItemCache().snapshot(from: store.timelineSource(for: scope.sessionID))

        XCTAssertTrue(snapshot.changes.contains(.historyReplacement))
        XCTAssertFalse(snapshot.changes.contains(.live))
        XCTAssertFalse(snapshot.changes.contains(.localSubmission))
        XCTAssertEqual(snapshot.rows.count, 1)
    }

    func testStreamingTailReuseMatchesFreshProjectionAcrossScopeRevisionGap() throws {
        let store = ConversationStore()
        store.activate(profileID: "profile")
        let sessionID = "thread"
        store.replaceHistorySnapshot([Self.history(id: "older", content: "Previous", createdAt: -7200)], sessionID: sessionID)
        store.applyAssistantDelta(
            AgentDelta(text: "First", role: .assistant, kind: .message),
            metadata: Self.metadata(sequence: 1, revision: 1),
            fallbackSessionID: sessionID
        )
        let cache = ConversationTimelineItemCache()
        let initial = cache.snapshot(from: store.timelineSource(for: sessionID))
        XCTAssertFalse(initial.timestampSeparators.isEmpty)

        store.appendUser("Other thread", sessionID: "other")
        store.applyAssistantDelta(
            AgentDelta(text: " and second", role: .assistant, kind: .message),
            metadata: Self.metadata(sequence: 2, revision: 2),
            fallbackSessionID: sessionID
        )
        store.resetLiveTranscript(sessionID: sessionID)

        let source = store.timelineSource(for: sessionID)
        let updated = cache.snapshot(from: source)
        let fresh = ConversationTimelineItemCache().snapshot(from: source)
        XCTAssertEqual(updated.projectedMessageCount, 1)
        XCTAssertEqual(updated.projectionMode, .tail)
        XCTAssertEqual(updated.changes, .live)
        XCTAssertEqual(updated.rows, fresh.rows)
        XCTAssertEqual(updated.rowIDs, initial.rowIDs)
        XCTAssertEqual(updated.timestampSeparators, initial.timestampSeparators)
        XCTAssertEqual(updated.tail, fresh.tail)
        guard case .message(let reply) = try XCTUnwrap(updated.rows.last) else {
            return XCTFail("Expected a reply at the tail")
        }
        XCTAssertEqual(reply.content, "First and second")
        XCTAssertEqual(reply.revision, 2)
    }

    func testFrozenProjectionFallsBackWhenAnEarlierRevisionWasNotDelivered() {
        let store = ConversationStore()
        store.activate(profileID: "profile")
        let sessionID = "thread"
        let cache = ConversationTimelineItemCache()
        store.appendUser("Start", sessionID: sessionID)
        let initial = cache.snapshot(from: store.timelineSource(for: sessionID))

        for (index, text) in ["First", " and second"].enumerated() {
            store.applyAssistantDelta(
                AgentDelta(text: text, role: .assistant, kind: .message),
                metadata: Self.metadata(sequence: Int64(index + 1), revision: index + 1),
                fallbackSessionID: sessionID
            )
            store.resetLiveTranscript(sessionID: sessionID)
            let frozen = cache.snapshot(from: store.timelineSource(for: sessionID), suspendingUpdates: true)
            XCTAssertEqual(frozen.revision, initial.revision)
        }

        let source = store.timelineSource(for: sessionID)
        let updated = cache.snapshot(from: source)
        let fresh = ConversationTimelineItemCache().snapshot(from: source)
        XCTAssertGreaterThan(updated.projectedMessageCount, 1)
        XCTAssertEqual(updated.rows, fresh.rows)
        XCTAssertEqual(updated.rowIDs, fresh.rowIDs)
        XCTAssertEqual(updated.tail, fresh.tail)
    }

    func testFrozenSnapshotAccumulatesHistoryThenLiveReasons() {
        let store = ConversationStore()
        store.activate(profileID: "profile")
        let scope = ScopedSessionID(profileID: "profile", sessionID: "thread")
        store.replaceHistorySnapshot([Self.history(id: "latest", content: "最新")], sessionID: scope.sessionID)
        let cache = ConversationTimelineItemCache()
        let initial = cache.snapshot(from: store.timelineSource(for: scope.sessionID))

        store.setHistory(
            [
                Self.history(id: "older", content: "更早", createdAt: 1),
                Self.history(id: "latest", content: "最新", createdAt: 2)
            ],
            sessionID: scope.sessionID,
            timelineMutationKind: .prepend
        )
        let frozenAfterHistory = cache.snapshot(
            from: store.timelineSource(for: scope.sessionID),
            suspendingUpdates: true
        )
        store.appendLocalUser(
            "继续",
            sessionID: scope.sessionID,
            clientMessageID: "client-local"
        )
        let frozenAfterLive = cache.snapshot(
            from: store.timelineSource(for: scope.sessionID),
            suspendingUpdates: true
        )
        let thawed = cache.snapshot(from: store.timelineSource(for: scope.sessionID))

        XCTAssertEqual(frozenAfterHistory.revision, initial.revision)
        XCTAssertEqual(frozenAfterLive.revision, initial.revision)
        XCTAssertTrue(thawed.changes.contains(.historyPrepend))
        XCTAssertTrue(thawed.changes.contains(.live))
        XCTAssertTrue(thawed.changes.contains(.localSubmission))
        XCTAssertEqual(thawed.rows.count, 3)
        XCTAssertEqual(thawed.tail?.clientMessageID, "client-local")
        XCTAssertEqual(thawed.tail?.role, .user)
        XCTAssertEqual(thawed.tail?.kind, .message)
    }

    func testHistoryFlushAndMutationRemainCombinedUntilDelivered() {
        let store = ConversationStore()
        store.activate(profileID: "profile")
        let sessionID = "thread"
        let scope = ScopedSessionID(profileID: "profile", sessionID: sessionID)
        store.replaceHistorySnapshot([Self.history(id: "latest", content: "最新")], sessionID: sessionID)
        let cache = ConversationTimelineItemCache()
        _ = cache.snapshot(from: store.timelineSource(for: scope.sessionID))

        store.applyAssistantDelta(
            AgentDelta(text: "实时", role: .assistant, kind: .message),
            metadata: Self.metadata(sequence: 1, revision: 1),
            fallbackSessionID: sessionID
        )
        store.applyAssistantDelta(
            AgentDelta(text: "增量", role: .assistant, kind: .message),
            metadata: Self.metadata(sequence: 2, revision: 2),
            fallbackSessionID: sessionID
        )
        store.setHistory(
            [
                Self.history(id: "older", content: "更早", createdAt: 1),
                Self.history(id: "latest", content: "最新", createdAt: 2)
            ],
            sessionID: sessionID,
            timelineMutationKind: .prepend
        )

        let snapshot = cache.snapshot(from: store.timelineSource(for: scope.sessionID))
        XCTAssertTrue(snapshot.changes.contains(.live))
        XCTAssertTrue(snapshot.changes.contains(.historyPrepend))
        XCTAssertTrue(store.messages(for: sessionID).contains { $0.content == "实时增量" })
    }

    func testLocalSubmissionIntentSurvivesLaterAssistantTail() {
        let store = ConversationStore()
        store.activate(profileID: "profile")
        let sessionID = "thread"
        let scope = ScopedSessionID(profileID: "profile", sessionID: sessionID)
        let cache = ConversationTimelineItemCache()
        _ = cache.snapshot(from: store.timelineSource(for: scope.sessionID))

        store.appendLocalUser("开始", sessionID: sessionID, clientMessageID: "client-local")
        store.applyAssistantDelta(
            AgentDelta(text: "收到", role: .assistant, kind: .message),
            metadata: Self.metadata(sequence: 1, revision: 1),
            fallbackSessionID: sessionID
        )
        let snapshot = cache.snapshot(from: store.timelineSource(for: scope.sessionID))

        XCTAssertTrue(snapshot.changes.contains(.localSubmission))
        XCTAssertEqual(snapshot.tail?.role, .assistant)
        XCTAssertNil(snapshot.tail?.clientMessageID)
    }

    func testResetPublishesEmptyReplacementForSameScope() {
        let store = ConversationStore()
        store.activate(profileID: "profile")
        let sessionID = "thread"
        let scope = ScopedSessionID(profileID: "profile", sessionID: sessionID)
        store.appendLocalUser("开始", sessionID: sessionID, clientMessageID: "client-local")
        let cache = ConversationTimelineItemCache()
        let initial = cache.snapshot(from: store.timelineSource(for: scope.sessionID))

        store.reset(sessionID: sessionID)
        let resetSource = store.timelineSource(for: scope.sessionID)
        let reset = cache.snapshot(from: resetSource)

        XCTAssertEqual(resetSource.revision, 0)
        XCTAssertGreaterThan(reset.revision, initial.revision)
        XCTAssertTrue(reset.rows.isEmpty)
        XCTAssertTrue(reset.changes.contains(.historyReplacement))
    }

    func testFrozenClearThenRewriteCombinesReplacementAndLiveReasons() {
        let store = ConversationStore()
        store.activate(profileID: "profile")
        let sessionID = "thread"
        let scope = ScopedSessionID(profileID: "profile", sessionID: sessionID)
        store.appendLocalUser("旧消息", sessionID: sessionID, clientMessageID: "client-old")
        let cache = ConversationTimelineItemCache()
        let initial = cache.snapshot(from: store.timelineSource(for: scope.sessionID))

        store.reset(sessionID: sessionID)
        let frozenEmpty = cache.snapshot(
            from: store.timelineSource(for: scope.sessionID),
            suspendingUpdates: true
        )
        store.appendLocalUser("新消息", sessionID: sessionID, clientMessageID: "client-new")
        let thawed = cache.snapshot(from: store.timelineSource(for: scope.sessionID))

        XCTAssertEqual(frozenEmpty.revision, initial.revision)
        XCTAssertTrue(thawed.changes.contains(.historyReplacement))
        XCTAssertTrue(thawed.changes.contains(.live))
        XCTAssertTrue(thawed.changes.contains(.localSubmission))
        XCTAssertEqual(thawed.rows.count, 1)
        XCTAssertNotEqual(thawed.tail?.messageID, initial.tail?.messageID)
    }

    func testReasonOnlySourceRevisionPublishesWithoutChangingRows() {
        let scope = ScopedSessionID(profileID: "profile", sessionID: "thread")
        let message = ConversationMessage(role: .assistant, content: "保持不变")
        var initialVersions = ConversationTimelineSourceVersions()
        initialVersions.record(.live, revision: 1)
        let cache = ConversationTimelineItemCache()
        let initial = cache.snapshot(from: ConversationTimelineSourceSnapshot(
            scope: scope,
            messages: [message],
            versions: initialVersions
        ))
        var reasonOnlyVersions = initialVersions
        reasonOnlyVersions.record(.historyPrepend, revision: 2)

        let updated = cache.snapshot(from: ConversationTimelineSourceSnapshot(
            scope: scope,
            messages: [message],
            versions: reasonOnlyVersions
        ))

        XCTAssertGreaterThan(updated.revision, initial.revision)
        XCTAssertEqual(updated.rowIDs, initial.rowIDs)
        XCTAssertEqual(updated.tail, initial.tail)
        XCTAssertEqual(updated.changes, .historyPrepend)
    }

    func testScopeChangeBypassesFreezeWithoutLeakingRows() {
        let store = ConversationStore()
        let scopeA = ScopedSessionID(profileID: "profile-a", sessionID: "thread")
        let scopeB = ScopedSessionID(profileID: "profile-b", sessionID: "thread")
        store.activate(profileID: scopeA.profileID)
        store.appendUser("A", sessionID: scopeA.sessionID)
        let cache = ConversationTimelineItemCache()
        _ = cache.snapshot(from: store.timelineSource(for: scopeA.sessionID))
        store.activate(profileID: scopeB.profileID)
        store.appendUser("B", sessionID: scopeB.sessionID)

        let switched = cache.snapshot(
            from: store.timelineSource(for: scopeB.sessionID),
            suspendingUpdates: true
        )
        let unchanged = cache.snapshot(from: store.timelineSource(for: scopeB.sessionID))

        XCTAssertEqual(switched.scope, scopeB)
        XCTAssertEqual(switched.rows.count, 1)
        XCTAssertEqual(switched.tail?.messageID, store.timelineSource(for: scopeB.sessionID).messages.last?.id)
        XCTAssertEqual(unchanged.revision, switched.revision)
    }

    func testAdjacentMessageTimestampsUseOneCaptionPerMinute() {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let messages: [ConversationTimelineItem] = [
            .message(ConversationMessage(role: .user, content: "提问", createdAt: time)),
            .message(ConversationMessage(role: .assistant, content: "回复", createdAt: time.addingTimeInterval(2))),
            .message(ConversationMessage(role: .user, content: "追问", createdAt: time.addingTimeInterval(3))),
            .message(ConversationMessage(role: .assistant, content: "第二条", createdAt: time.addingTimeInterval(60)))
        ]
        func repeats(_ index: Int, hasSeparator: Bool = false) -> Bool {
            ConversationTimestampSeparatorPolicy.repeatsCaption(
                at: index, in: messages, hasSeparator: hasSeparator, calendar: Calendar(identifier: .gregorian)
            )
        }
        XCTAssertFalse(repeats(0))
        XCTAssertTrue(repeats(1))
        XCTAssertTrue(repeats(2))
        XCTAssertFalse(repeats(3))
        XCTAssertTrue(repeats(3, hasSeparator: true))
    }

    func testLatestReplyKeepsTimeWhenOtherCaptionsRepeat() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let user = ConversationMessage(role: .user, content: "提问", createdAt: date)
        var reply = ConversationMessage(role: .assistant, content: "回复", createdAt: date, sendStatus: .sending)
        let next = ConversationMessage(role: .assistant, content: "补充", createdAt: date)
        let rows: [ConversationTimelineItem] = [.message(user), .message(reply)]
        XCTAssertEqual(placements(rows), [.inline, .inline])
        reply.sendStatus = .confirmed
        XCTAssertEqual(placements([.message(user), .message(reply)], separator: 1), [.inline, .inline])
        XCTAssertEqual(placements([.message(user), .message(reply), .message(next)]), [.inline, .repeated, .inline])
        XCTAssertTrue(ConversationTimestampPlacement.repeated.showsInline(voiceOver: true))
    }

    func testLastReplyTimeMovesToAdjacentFilesButNeverUsesToolTime() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let user = ConversationMessage(turnID: "t", role: .user, content: "提问", createdAt: date)
        let edit = ConversationMessage(
            turnID: "t", role: .system, kind: .fileChangeSummary, content: "修改", createdAt: date
        )
        var reply = ConversationMessage(
            turnID: "t", role: .assistant, content: "完成", createdAt: date, updatedAt: date.addingTimeInterval(3)
        )
        func checkReply(_ answer: ConversationMessage) {
            let rows = ConversationTimelineItemBuilder.items(from: [user, edit, answer]) + [.progress("t")]
            XCTAssertEqual(placements(rows), [
                .inline, .inline, .movedToFiles,
                .fileCaption(text: answer.displayTimestampText, isFallback: answer.isTimestampFallback,
                             details: answer.timestampCaptionText),
                .inline
            ])
        }
        checkReply(reply)
        reply.updatedAt = date.addingTimeInterval(122)
        reply.isTimestampFallback = true
        checkReply(reply)
        XCTAssertFalse(ConversationTimestampPlacement.movedToFiles.showsInline(voiceOver: true))
        let interrupted = ConversationTimelineItemBuilder.items(from: [user, edit])
        XCTAssertEqual(placements(interrupted), [.inline, .inline, .inline])
        XCTAssertEqual(placements([.message(reply)] + interrupted).last, .inline)
    }

    private func placements(
        _ rows: [ConversationTimelineItem], separator: Int? = nil
    ) -> [ConversationTimestampPlacement] {
        let latest = ConversationTimestampSeparatorPolicy.lastReplyIndex(in: rows)
        return rows.indices.map { index in
            ConversationTimestampSeparatorPolicy.placement(
                at: index, in: rows, lastReplyIndex: latest, hasSeparator: index == separator, calendar: .current
            )
        }
    }

    func testShortStreamingReplyKeepsTheSameTimestampLayoutAtCompletion() {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let user = ConversationMessage(role: .user, content: "问题", createdAt: time)
        var reply = ConversationMessage(
            role: .assistant, content: "回答", createdAt: time.addingTimeInterval(1), sendStatus: .sending
        )
        func repeats(_ message: ConversationMessage) -> Bool {
            ConversationTimestampSeparatorPolicy.repeatsCaption(
                at: 1, in: [.message(user), .message(message)], hasSeparator: false, calendar: .current
            )
        }
        XCTAssertTrue(repeats(reply))
        reply.sendStatus = .confirmed
        XCTAssertTrue(repeats(reply))
        reply.sendStatus = .sending
        reply.updatedAt = time.addingTimeInterval(61)
        XCTAssertFalse(repeats(reply))
        reply.updatedAt = nil
        reply.isTimestampFallback = true
        XCTAssertFalse(repeats(reply))
        XCTAssertFalse(repeats(ConversationMessage(role: .user, content: "追加", createdAt: time, sendStatus: .sending)))
    }

    func testTimestampSeparatorAppearsAcrossDayAndLongGapOnly() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let locale24 = Locale(identifier: "zh_Hans_CN@hours=h23")
        let locale12EN = Locale(identifier: "en_US@hours=h12")
        let locale12ZH = Locale(identifier: "zh_Hans_CN@hours=h12")
        let twoDaysAgo = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 9, minute: 30))!
        let yesterdayEvening = calendar.date(from: DateComponents(year: 2026, month: 11, day: 21, hour: 23, minute: 50))!
        let day2Morning = calendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 10, minute: 55))!
        let day2CloseFollowUp = day2Morning.addingTimeInterval(3 * 60)
        let day2LaterGap = day2CloseFollowUp.addingTimeInterval(12 * 60)
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 16, minute: 0))!

        let m0 = ConversationMessage(role: .user, content: "前天", createdAt: twoDaysAgo)
        let m1 = ConversationMessage(role: .user, content: "昨晚", createdAt: yesterdayEvening)
        let m2 = ConversationMessage(role: .assistant, content: "今早日报", createdAt: day2Morning)
        let m3 = ConversationMessage(role: .user, content: "紧接着追问", createdAt: day2CloseFollowUp)
        let m4 = ConversationMessage(role: .user, content: "隔了十二分钟", createdAt: day2LaterGap)

        let items: [ConversationTimelineItem] = [.message(m0), .message(m1), .message(m2), .message(m3), .message(m4)]
        let labels24 = ConversationTimestampSeparatorPolicy.separatorLabels(
            for: items,
            now: now,
            calendar: calendar,
            locale: locale24
        )

        XCTAssertNil(labels24[items[0].id], "首条消息前不额外插时间分隔")
        XCTAssertEqual(labels24[items[1].id], "\(L10n.text("ui.yesterday")) 23:50", "24 小时制跨日到昨天应显示 23:50")
        XCTAssertEqual(labels24[items[2].id], "\(L10n.text("ui.today")) 10:55", "24 小时制跨自然日到今天应显示 10:55")
        XCTAssertNil(labels24[items[3].id], "三分钟内的连续对话不应重复插分隔")
        XCTAssertEqual(labels24[items[4].id], "\(L10n.text("ui.today")) 11:10", "超过 10 分钟的新段落应展示时间分隔")

        // 12 小时制必须尊重系统/Locale 偏好，不再硬编码 24 小时 HH:mm。
        let labels12EN = ConversationTimestampSeparatorPolicy.separatorLabels(
            for: items,
            now: now,
            calendar: calendar,
            locale: locale12EN
        )
        let yesterdayEN = labels12EN[items[1].id] ?? ""
        let todayEN = labels12EN[items[2].id] ?? ""
        XCTAssertTrue(yesterdayEN.contains("11:50") && yesterdayEN.contains("PM"), "英文 12 小时制应显示 11:50 PM，实际：\(yesterdayEN)")
        XCTAssertFalse(yesterdayEN.contains("23:50"), "12 小时制不应回退成 23:50")
        XCTAssertTrue(todayEN.contains("10:55") && todayEN.contains("AM"), "英文 12 小时制应显示 10:55 AM，实际：\(todayEN)")

        let labels12ZH = ConversationTimestampSeparatorPolicy.separatorLabels(
            for: items,
            now: now,
            calendar: calendar,
            locale: locale12ZH
        )
        let yesterdayZH = labels12ZH[items[1].id] ?? ""
        XCTAssertTrue(yesterdayZH.contains("11:50"), "中文 12 小时制应显示 11:50，实际：\(yesterdayZH)")
        XCTAssertFalse(yesterdayZH.contains("23:50"), "中文 12 小时制不应回退成 23:50")

        // 格式化器按上下文缓存复用：重复调用相同参数不增加缓存项。
        let countAfterFirstPass = ConversationTimestampSeparatorPolicy.cachedFormatterCountForTesting
        _ = ConversationTimestampSeparatorPolicy.separatorLabels(
            for: items,
            now: now,
            calendar: calendar,
            locale: locale12EN
        )
        XCTAssertEqual(
            ConversationTimestampSeparatorPolicy.cachedFormatterCountForTesting,
            countAfterFirstPass,
            "相同日历/时区/Locale 重复格式化应复用缓存中的 DateFormatter"
        )
    }

    func testTimelineSnapshotPrecomputesAndMemoizesTimestampSeparators() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let locale24 = Locale(identifier: "zh_Hans_CN@hours=h23")
        let locale12 = Locale(identifier: "en_US@hours=h12")
        let t0 = calendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 10, minute: 0))!
        let t1 = calendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 15, minute: 30))!
        let nowDay1 = calendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 16, minute: 0))!
        let nowDay2 = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 9, minute: 0))!

        let m0 = ConversationMessage(role: .user, content: "早安", createdAt: t0)
        let m1 = ConversationMessage(role: .assistant, content: "下午汇报", createdAt: t1)
        let cache = ConversationTimelineItemCache()

        let first = cache.snapshot(from: [m0, m1], now: nowDay1, calendar: calendar, locale: locale24)
        let secondRowID = first.rows[1].id
        XCTAssertEqual(first.timestampSeparators[secondRowID], "\(L10n.text("ui.today")) 15:30")

        // 同一自然日与格式上下文再次投影：直接复用快照，不递增 revision。
        let reused = cache.snapshot(
            from: [m0, m1],
            now: nowDay1.addingTimeInterval(60),
            calendar: calendar,
            locale: locale24
        )
        XCTAssertEqual(reused.revision, first.revision)
        XCTAssertEqual(reused.timestampSeparators, first.timestampSeparators)

        // 切换为 12 小时制 Locale 时，快照重新计算时间分隔文案。
        let switched12 = cache.snapshot(from: [m0, m1], now: nowDay1, calendar: calendar, locale: locale12)
        XCTAssertGreaterThan(switched12.revision, first.revision)
        let label12 = switched12.timestampSeparators[secondRowID] ?? ""
        XCTAssertTrue(label12.contains("3:30") && label12.contains("PM"), "12 小时制应更新为 3:30 PM，实际：\(label12)")

        // 跨自然日后「今天」自动刷新为「昨天」。
        let nextDay = cache.snapshot(from: [m0, m1], now: nowDay2, calendar: calendar, locale: locale24)
        XCTAssertEqual(nextDay.timestampSeparators[secondRowID], "\(L10n.text("ui.yesterday")) 15:30")

        // 应用内固定语言（如 zh-Hans）时，仍需继承系统 12/24 小时制偏好。
        let zhWithSystem12 = ConversationTimestampSeparatorPolicy.effectiveLocale(
            appLocale: Locale(identifier: "zh-Hans"),
            systemLocale: Locale(identifier: "en_US@hours=h12")
        )
        let formattedZh12 = ConversationTimestampSeparatorPolicy.format(
            t1,
            now: nowDay1,
            calendar: calendar,
            locale: zhWithSystem12
        )
        XCTAssertTrue(formattedZh12.contains("3:30"), "固定中文语言遇系统 12 小时制应显示 3:30，实际：\(formattedZh12)")
        XCTAssertFalse(formattedZh12.contains("15:30"), "固定中文语言遇系统 12 小时制不应回退 15:30")
    }

    func testReturnToTailButtonUsesCompactVisualDiscWithFullTouchTargetOnPhone() {
        let phone = ConversationReturnToTailButtonMetrics.resolve(isCompactPhone: true)
        XCTAssertEqual(phone.visualDiameter, 36)
        XCTAssertGreaterThanOrEqual(phone.hitDiameter, 44)
        XCTAssertEqual(phone.symbolName, "chevron.down")

        let pad = ConversationReturnToTailButtonMetrics.resolve(isCompactPhone: false)
        XCTAssertEqual(pad.visualDiameter, 48)
        XCTAssertEqual(pad.hitDiameter, 48)
        XCTAssertEqual(pad.symbolName, "arrow.down")
    }

    private func activeInput(_ source: ConversationTimelineSourceSnapshot) -> ConversationTimelinePresentationInput {
        ConversationTimelinePresentationInput(
            scope: source.scope,
            revision: source.revision,
            provider: .codex,
            showsDetailedTranscript: false,
            expandedProcessMessageIDs: [],
            collapsedProcessMessageIDs: [],
            activeTurn: nil,
            timestampFormattingGeneration: 0,
            localeIdentifier: "zh_Hans_CN",
            hourCycle: .zeroToTwentyThree,
            calendarIdentifier: .gregorian,
            timeZoneIdentifier: "Asia/Shanghai"
        )
    }

    func testPhoneGestureOnlyReplaysDeferredInputAndReleasesLibraryOnExit() async throws {
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
        let source = ConversationStore()
        source.activate(profileID: "profile")
        source.appendUser("原文", sessionID: "thread")
        let controller = ConversationTimelineScrollController()
        let cache = ConversationTimelineItemCache()
        let first = source.timelineSource(for: "thread")
        XCTAssertTrue(controller.prepare(cache.snapshot(from: first)))
        var rendered: [UInt64] = []
        func content(_ input: ConversationTimelineSourceSnapshot, active: Bool = true) -> some View {
            let identity: ConversationTimelineSnapshotIdentity = active ? .active(activeInput(input)) : .suspended
            return Color.clear.background {
                ConversationTimelineInteraction(
                    controller: controller, store: store, input: identity, isPhone: true
                ) {
                    if !controller.isInteracting { rendered.append(input.revision) }
                }
            }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: content(first))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func settle() async throws {
            for _ in 0..<3 {
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(16))
            }
        }
        try await settle()
        controller.phaseChanged(.tracking)
        try await settle()
        XCTAssertEqual(store.scrollingConversationOwners.count, 1)
        controller.phaseChanged(.idle)
        try await settle()
        XCTAssertTrue(store.scrollingConversationOwners.isEmpty)
        XCTAssertEqual(rendered, [first.revision], "空手势不应重放相同快照")

        controller.phaseChanged(.tracking)
        try await settle()
        source.appendUser("新内容", sessionID: "thread")
        let next = source.timelineSource(for: "thread")
        host.rootView = content(next)
        controller.phaseChanged(.decelerating)
        try await settle()
        XCTAssertEqual(rendered, [first.revision])
        XCTAssertEqual(store.scrollingConversationOwners.count, 1)
        controller.phaseChanged(.idle)
        try await settle()
        XCTAssertEqual(rendered, [first.revision, next.revision])

        controller.phaseChanged(.tracking)
        try await settle()
        XCTAssertEqual(store.scrollingConversationOwners.count, 1)
        host.rootView = content(next, active: false)
        try await settle()
        XCTAssertFalse(controller.isInteracting)
        XCTAssertTrue(store.scrollingConversationOwners.isEmpty)
        host.rootView = content(next)
        try await settle()
        XCTAssertEqual(rendered, [first.revision, next.revision, next.revision])
        XCTAssertTrue(store.scrollingConversationOwners.isEmpty)
        controller.phaseChanged(.tracking)
        try await settle()
        XCTAssertEqual(store.scrollingConversationOwners.count, 1)
        window.rootViewController = nil
        try await settle()
        XCTAssertTrue(store.scrollingConversationOwners.isEmpty)
    }

    func testBackgroundTabGateFreezesProjectionAndFlushesLatestSnapshotOnForegroundReturn() throws {
        let store = ConversationStore()
        store.activate(profileID: "profile")
        let sessionID = "thread"
        let otherScope = ScopedSessionID(profileID: "profile", sessionID: "thread-other")
        let cache = ConversationTimelineItemCache()
        let scrollController = ConversationTimelineScrollController()

        store.appendUser("帮我写一段长分析", sessionID: sessionID)
        store.applyAssistantDelta(
            AgentDelta(text: "开头内容", role: .assistant, kind: .message),
            metadata: Self.metadata(sequence: 1, revision: 1),
            fallbackSessionID: sessionID
        )

        let initialSource = store.timelineSource(for: sessionID)
        XCTAssertTrue(ConversationTimelineForegroundGate.shouldPublishSnapshot(isActive: true))
        let initialIdentity = ConversationTimelineForegroundGate.snapshotIdentity(
            isActive: true,
            input: activeInput(initialSource)
        )
        XCTAssertEqual(initialIdentity, .active(activeInput(initialSource)))
        let presented = cache.snapshot(from: initialSource)
        XCTAssertTrue(scrollController.prepare(presented))
        scrollController.snapshotWasPublished()

        // 切到后台非活跃 Tab：identity 固定为 .suspended，不评估输入闭包，不触发投影，且忽略后台切 scope。
        let chunks = ["，第一段", "，第二段", "，第三段", "\n\n```swift\nlet ok = true\n```"]
        for (idx, chunk) in chunks.enumerated() {
            store.applyAssistantDelta(
                AgentDelta(text: chunk, role: .assistant, kind: .message),
                metadata: Self.metadata(sequence: Int64(idx + 2), revision: idx + 2),
                fallbackSessionID: sessionID
            )
            XCTAssertFalse(ConversationTimelineForegroundGate.shouldPublishSnapshot(isActive: false))
            var evaluatedInput = false
            let suspendedIdentity = ConversationTimelineForegroundGate.snapshotIdentity(
                isActive: false,
                input: {
                    evaluatedInput = true
                    return activeInput(store.timelineSource(for: sessionID))
                }()
            )
            XCTAssertEqual(suspendedIdentity, .suspended)
            XCTAssertFalse(evaluatedInput, "后台非活跃态不应构造前景快照输入")
            let frozen = ConversationTimelineForegroundGate.displayedSnapshot(
                presented: presented,
                currentScope: otherScope,
                isActive: false
            )
            XCTAssertEqual(frozen.revision, presented.revision)
            XCTAssertEqual(frozen.rows, presented.rows)
            XCTAssertEqual(
                ConversationTimelineForegroundGate.renderedScope(
                    presented: presented,
                    currentScope: otherScope,
                    isActive: false
                ),
                presented.scope
            )
        }

        // Store 层在后台流式期间仍持续完整接收最新消息，不受视图暂停影响。
        store.appendUser("后台队列追加消息", sessionID: sessionID)
        let latestSource = store.timelineSource(for: sessionID)
        XCTAssertEqual(latestSource.messages.count, 3)

        // 切回前台活跃 Tab：identity 立即从 .suspended 切到 .active，同步 flush 最新完整快照。
        let resumedIdentity = ConversationTimelineForegroundGate.snapshotIdentity(
            isActive: true,
            input: activeInput(latestSource)
        )
        XCTAssertNotEqual(resumedIdentity, .suspended)
        XCTAssertTrue(ConversationTimelineForegroundGate.shouldPublishSnapshot(isActive: true))

        let flushed = cache.snapshot(from: latestSource)
        let fresh = ConversationTimelineItemCache().snapshot(from: latestSource)
        XCTAssertTrue(scrollController.prepare(flushed))
        scrollController.snapshotWasPublished()
        XCTAssertEqual(flushed.rows, fresh.rows)
        XCTAssertEqual(flushed.rowIDs, fresh.rowIDs)
        XCTAssertEqual(flushed.tail, fresh.tail)

        guard case .message(let assistantMessage) = flushed.rows[1] else {
            return XCTFail("expected assistant streaming message at row 1")
        }
        XCTAssertEqual(
            assistantMessage.content,
            "开头内容，第一段，第二段，第三段\n\n```swift\nlet ok = true\n```"
        )
        guard case .message(let queuedUserMessage) = try XCTUnwrap(flushed.rows.last) else {
            return XCTFail("expected follow-up user message at tail")
        }
        XCTAssertEqual(queuedUserMessage.content, "后台队列追加消息")
    }

    func testSessionBottomTabBarModifierPropagatesDetailActiveEnvironment() {
        struct ActiveProbeView: View {
            @Environment(\.phoneConversationDetailIsActive) private var isActive
            let onRead: (Bool) -> Void

            var body: some View {
                Color.clear.onAppear { onRead(isActive) }
            }
        }

        let cases: [(integrated: Bool, active: Bool)] = [
            (true, false),
            (true, true),
            (false, false),
            (false, true),
        ]

        for testCase in cases {
            var observed: Bool?
            let root = ActiveProbeView { observed = $0 }
                .modifier(SessionBottomTabBarModifier(
                    usesPhoneIntegratedBottomChrome: testCase.integrated,
                    shouldHideTabBar: false,
                    isActiveDetail: testCase.active
                ))
            let host = UIHostingController(rootView: root)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            XCTAssertEqual(
                observed,
                testCase.active,
                "integrated=\(testCase.integrated) active=\(testCase.active) 应透传 phoneConversationDetailIsActive"
            )
            window.isHidden = true
        }
    }

    func testUserMessageFooterPresentationUnifiesDeliveryStatusAndTimestamp() {
        let time = Date(timeIntervalSince1970: 1_800_000_000)

        func makeMessage(
            sendStatus: MessageSendStatus,
            userDelivery: UserMessageDelivery? = nil,
            isFallback: Bool = false
        ) -> ConversationMessage {
            ConversationMessage(
                role: .user,
                content: "测试消息",
                createdAt: time,
                sendStatus: sendStatus,
                userDelivery: userDelivery,
                isTimestampFallback: isFallback
            )
        }

        // 无投递标识的历史只保留时间；估算时间仍保留无障碍估算语义。
        let confirmedFallback = UserMessageFooterPresentation.make(
            for: makeMessage(sendStatus: .confirmed, isFallback: true),
            showsActiveDeliveryStatus: false,
            showsTimestamp: true
        )
        XCTAssertNil(confirmedFallback.statusText)
        XCTAssertFalse(confirmedFallback.isFailure)
        XCTAssertNotNil(confirmedFallback.timestampText)
        XCTAssertTrue(confirmedFallback.isTimestampFallback)
        XCTAssertEqual(
            confirmedFallback.timestampAccessibilityLabel,
            L10n.format("ui.message_time_full_estimate_value", confirmedFallback.timestampText ?? "")
        )

        // 同分钟折叠且无状态时不渲染空脚标。
        let hidden = UserMessageFooterPresentation.make(
            for: makeMessage(sendStatus: .confirmed),
            showsActiveDeliveryStatus: false,
            showsTimestamp: false
        )
        XCTAssertTrue(hidden.isEmpty)

        // 送达图标仍保留完整的无障碍状态词，电脑排队继续显示明确的提示。
        let activeSent = UserMessageFooterPresentation.make(
            for: makeMessage(sendStatus: .sent),
            showsActiveDeliveryStatus: true,
            showsTimestamp: true
        )
        XCTAssertEqual(activeSent.statusText, L10n.text("ui.message_status_sent"))
        XCTAssertEqual(activeSent.status, .delivered)
        XCTAssertNotNil(activeSent.timestampText)

        let inactiveSent = UserMessageFooterPresentation.make(
            for: makeMessage(sendStatus: .sent),
            showsActiveDeliveryStatus: false,
            showsTimestamp: true
        )
        XCTAssertNil(inactiveSent.statusText)

        let desktopQueued = UserMessageFooterPresentation.make(
            for: makeMessage(sendStatus: .sent, userDelivery: .desktopQueued),
            showsActiveDeliveryStatus: true,
            showsTimestamp: false
        )
        XCTAssertEqual(desktopQueued.statusText, L10n.text("ui.message_status_desktop_queued"))
        XCTAssertNotEqual(desktopQueued.status, .delivered)
        XCTAssertNil(desktopQueued.timestampText)

        // 发送中和排队的状态文案也用于 VoiceOver。
        XCTAssertEqual(
            UserMessageFooterPresentation.make(
                for: makeMessage(sendStatus: .sending),
                showsActiveDeliveryStatus: true,
                showsTimestamp: true
            ).statusText,
            L10n.text("ui.sending")
        )
        XCTAssertEqual(
            UserMessageFooterPresentation.make(
                for: makeMessage(sendStatus: .sending, userDelivery: .desktopQueued),
                showsActiveDeliveryStatus: true,
                showsTimestamp: true
            ).statusText,
            L10n.text("ui.sending")
        )
        XCTAssertEqual(
            UserMessageFooterPresentation.make(
                for: makeMessage(sendStatus: .sending, userDelivery: .guided),
                showsActiveDeliveryStatus: true,
                showsTimestamp: true
            ).statusText,
            L10n.text("ui.message_status_steering")
        )
        XCTAssertEqual(
            UserMessageFooterPresentation.make(
                for: makeMessage(sendStatus: .local, userDelivery: .queued),
                showsActiveDeliveryStatus: false,
                showsTimestamp: true
            ).statusText,
            L10n.text("ui.message_status_queued")
        )
        XCTAssertEqual(
            UserMessageFooterPresentation.make(
                for: makeMessage(sendStatus: .local),
                showsActiveDeliveryStatus: false,
                showsTimestamp: true
            ).statusText,
            L10n.text("ui.to_be_sent")
        )
        XCTAssertEqual(
            UserMessageFooterPresentation.make(
                for: makeMessage(sendStatus: .confirmed, userDelivery: .injected),
                showsActiveDeliveryStatus: false,
                showsTimestamp: true
            ).statusText,
            L10n.text("ui.message_status_steered")
        )

        // 待确认在普通模式显示简短状态，在桌面排队模式交由输入区处理；失败态标红。
        XCTAssertEqual(
            UserMessageFooterPresentation.make(
                for: makeMessage(sendStatus: .uncertain),
                showsActiveDeliveryStatus: false,
                showsTimestamp: true
            ).statusText,
            L10n.text("ui.message_status_unconfirmed")
        )
        XCTAssertNil(
            UserMessageFooterPresentation.make(
                for: makeMessage(sendStatus: .uncertain, userDelivery: .desktopQueued),
                showsActiveDeliveryStatus: false,
                showsTimestamp: true
            ).statusText
        )
        let failed = UserMessageFooterPresentation.make(
            for: makeMessage(sendStatus: .failed),
            showsActiveDeliveryStatus: true,
            showsTimestamp: true
        )
        XCTAssertEqual(failed.statusText, L10n.text("ui.sending_failed"))
        XCTAssertTrue(failed.isFailure)
    }

    func testDeliveryMarkSurvivesReplyAndEchoInEitherAcknowledgementOrder() throws {
        for echoFirst in [false, true] {
            let store = ConversationStore()
            let session = "thread"
            let client = "local-input"
            store.appendLocalUser("继续", sessionID: session, clientMessageID: client)
            func footer() throws -> UserMessageFooterPresentation {
                let inputs = store.messages(for: session).filter { $0.role == .user }
                XCTAssertEqual(inputs.count, 1)
                return .make(
                    for: try XCTUnwrap(inputs.first),
                    showsActiveDeliveryStatus: false, showsTimestamp: false
                )
            }
            XCTAssertEqual(try footer().status, .sending)
            XCTAssertEqual(try footer().accessibilityLabel, L10n.text("ui.sending"))
            let echo = AgentMessage(
                id: "echo", sessionID: session, clientMessageID: client, turnID: "turn",
                itemID: "prompt", role: .user, content: "继续"
            )
            if echoFirst {
                store.completeMessage(echo, metadata: .empty, fallbackSessionID: session)
                XCTAssertEqual(try footer().status, .delivered)
            }
            store.updateSendStatus(clientMessageID: client, sessionID: session, status: .sent)
            XCTAssertEqual(try footer().status, .delivered)
            store.completeMessage(
                AgentMessage(id: "answer", sessionID: session, turnID: "turn", role: .assistant, content: "好的"),
                metadata: .empty, fallbackSessionID: session
            )
            XCTAssertEqual(try footer().status, .delivered)
            if !echoFirst {
                store.completeMessage(echo, metadata: .empty, fallbackSessionID: session)
            }
            let confirmed = try footer()
            XCTAssertEqual(confirmed.status, .delivered)
            XCTAssertEqual(confirmed.accessibilityLabel, L10n.text("ui.message_status_sent"))
            XCTAssertFalse(confirmed.isEmpty, "同分钟隐藏时间时，单勾仍需可见")
        }
    }

    func testDeliveryMarkExcludesNonDeliveryAndSpecialMessages() {
        func status(_ send: MessageSendStatus, _ delivery: UserMessageDelivery? = nil,
                    kind: MessageKind = .message) -> UserMessageFooterPresentation.Status? {
            UserMessageFooterPresentation.make(
                for: ConversationMessage(
                    clientMessageID: "input", role: .user, kind: kind, content: "测试",
                    sendStatus: send, userDelivery: delivery
                ),
                showsActiveDeliveryStatus: true, showsTimestamp: true
            ).status
        }
        XCTAssertEqual(status(.sending, .queued), .sending)
        XCTAssertEqual(status(.sent, .queued), .delivered)
        XCTAssertEqual(status(.local, .queued), .queued)
        XCTAssertEqual(status(.uncertain), .unconfirmed)
        XCTAssertEqual(status(.failed), .failed)
        XCTAssertNil(status(.uncertain, .desktopQueued))
        for state in [MessageSendStatus.sent, .confirmed] {
            XCTAssertNotEqual(status(state, .desktopQueued), .delivered)
            XCTAssertNotEqual(status(state, .guided), .delivered)
            XCTAssertNotEqual(status(state, .injected), .delivered)
            XCTAssertNotEqual(status(state, kind: .questionReply), .delivered)
        }
    }

    private static func history(
        id: String,
        content: String,
        createdAt: TimeInterval = 2,
        clientMessageID: ClientMessageID? = nil
    ) -> CodexHistoryMessage {
        CodexHistoryMessage(
            id: id,
            role: "assistant",
            content: content,
            createdAt: Date(timeIntervalSince1970: createdAt),
            clientMessageID: clientMessageID,
            turnID: "turn-\(id)",
            itemID: "item-\(id)"
        )
    }

    private static func metadata(sequence: Int64, revision: Int) -> AgentEventMetadata {
        AgentEventMetadata(
            seq: sequence,
            sessionID: "thread",
            turnID: "turn-live",
            itemID: "item-live",
            messageID: "assistant-live",
            clientMessageID: nil,
            revision: revision,
            createdAt: Date(timeIntervalSince1970: 3)
        )
    }
}
