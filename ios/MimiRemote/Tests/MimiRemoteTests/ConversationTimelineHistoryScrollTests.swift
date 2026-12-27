import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
extension ConversationDataFlowTests {
    func testReopenedProseKeepsSentenceWhenHistoryArrivesDuringDrag() async throws {
        for change in ReopenChange.allCases {
            try await checkReopenPosition(change)
        }
    }

    private enum ReopenChange: CaseIterable {
        case same, previous, suffix, prefix, metadata, shortDrag, lateGeometry
    }

    private func checkReopenPosition(_ change: ReopenChange) async throws {
        let project = makeProject(id: "reopen-scroll-project")
        var session = makeSession(id: "reopen-scroll", projectID: project.id,
                                  title: "重开阅读", status: "history", source: "codex", runtimeProvider: "codex")
        let client = OrderedHistoryPageClient(projects: [project], page: SessionsPage(sessions: [session]))
        let appStore = makeIsolatedAppStore()
        let messages = ConversationStore()
        messages.activate(profileID: appStore.activeHostScope.profileID)
        let store = SessionStore(appStore: appStore, conversationStore: messages,
                                 logStore: LogStore(), clientFactory: { client })
        store.projects = [project]
        store.sessions = [session]
        let suite = "ReopenScrollTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = ConversationView()
            .environmentObject(store).environmentObject(messages)
            .environmentObject(ThemeStore(defaults: defaults))
        let host = UIHostingController(rootView: root)
        weak var observed: ConversationTimelineScrollController?
        ConversationTimelineView.testingRowObserver = { _, controller in observed = controller }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 420, height: 820)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        let trace = ConversationScrollDiagnostics.shared
        defer {
            trace.stop()
            ConversationTimelineView.testingRowObserver = nil
            window.isHidden = true
            store.returnToSessionList()
            defaults.removePersistentDomain(forName: suite)
        }
        func history(updated: Bool = false) -> [CodexHistoryMessage] {
            (0..<60).map { i in
                let question = i.isMultiple(of: 2)
                let prose = (0..<(i == 59 ? 100 : 1 + i % 8)).map {
                    "正文 \(i) 段落 \($0) 正在阅读这一句。"
                }.joined(separator: "\n\n")
                let affectedIndex = (change == .prefix || change == .suffix) ? 59 : 57
                let modifiesRow = updated && i == affectedIndex && change != .same
                let changesText = change == .previous || change == .prefix || change == .suffix
                let extra = modifiesRow && changesText ? String(repeating: "补齐的历史正文。\n\n", count: 5) : ""
                let body = change == .suffix && !extra.isEmpty ? prose + "\n\n" + extra : extra + prose
                return CodexHistoryMessage(
                    id: "message-\(i)", role: question ? "user" : "assistant",
                    content: question ? "问题 \(i)" : body,
                    createdAt: Date(timeIntervalSince1970: Double(i)),
                    turnID: "turn-\(i / 2)", itemID: "item-\(i)", revision: modifiesRow ? 2 : 1,
                    timelineOrdinal: Int64(i * 100), turnLifecycle: .completed
                )
            }
        }
        func settle(_ count: Int) async throws {
            for _ in 0..<count {
                try await Task.sleep(for: .milliseconds(16))
                host.view.layoutIfNeeded()
            }
        }
        let initial = Task { await store.selectSession(session) }
        await client.waitForHistoryRequestCount(1)
        client.resolveHistoryRequest(at: 0, with: HistoryMessagesPage(messages: history()))
        _ = await initial.value
        _ = try await waitForConversationTimelineAtBottom(in: host.view, timeout: 8)
        store.returnToSessionList()
        try await settle(4)
        session.updatedAt = try XCTUnwrap(session.updatedAt).addingTimeInterval(1)
        store.sessions = [session]
        store.historyFirstPageCacheByKey.removeAll()
        _ = await store.selectSession(session)
        await client.waitForHistoryRequestCount(2)
        let list = try await waitForConversationTimelineAtBottom(in: host.view, timeout: 8)
        let controller = try XCTUnwrap(observed)
        XCTAssertLessThanOrEqual(distanceFromBottom(list), 4)
        func locate(_ phrase: String) -> CGFloat? {
            var stack: [UIView] = [list]
            while let view = stack.popLast() {
                guard !view.isHidden, view.alpha > 0.01 else { continue }
                guard let text = view as? MessageTextView else {
                    stack.append(contentsOf: view.subviews)
                    continue
                }
                let range = (text.text as NSString).range(of: phrase)
                guard range.location != NSNotFound else { continue }
                let glyphs = text.layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let rect = text.layoutManager.boundingRect(forGlyphRange: glyphs, in: text.textContainer)
                return text.convert(rect, to: window).minY
            }
            return nil
        }
        // 用真实 List 排版，显式驱动拖动阶段，控制离线客户端返回与松手的先后顺序。
        trace.start()
        controller.phaseChanged(.tracking)
        controller.phaseChanged(.interacting)
        if change != .lateGeometry {
            let steps = change == .shortDrag ? 2 : 8
            for _ in 0..<steps {
                list.contentOffset.y -= change == .shortDrag ? 5 : 35
                try await settle(1)
            }
        }
        let updated = history(updated: true)
        client.resolveHistoryRequest(at: 1, with: HistoryMessagesPage(messages: updated))
        for _ in 0..<60 where store.historyLoadJobsBySessionID[session.id] != nil {
            try await settle(1)
        }
        try await settle(4)
        XCTAssertNil(store.historyLoadJobsBySessionID[session.id])
        let applied = messages.messages(for: session.id)
        XCTAssertTrue(applied.map(\.content) == updated.map(\.content))
        XCTAssertEqual(applied.map(\.revision), updated.map(\.revision))
        // 单独构造最后一次位移早于几何通知的顺序，不把它当作常规手势。
        if change == .lateGeometry { list.contentOffset.y -= 280 }
        let phrases = (0..<100).map { "正文 59 段落 \($0) 正在阅读这一句。" }
        let midY = list.convert(list.bounds, to: window).midY
        let sentence = try XCTUnwrap(phrases.compactMap { phrase in
            locate(phrase).map { (phrase, $0) }
        }.min { abs($0.1 - midY) < abs($1.1 - midY) })
        XCTAssertLessThan(abs(sentence.1 - midY), 55)
        let before = sentence.1
        func snapshot(_ label: String) {
            let top = list.convert(list.bounds, to: window)
            let renderer = UIGraphicsImageRenderer(bounds: top)
            let shot = renderer.image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
            }
            let attachment = XCTAttachment(image: shot)
            attachment.name = "Reading-\(change)-\(label)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        if change == .prefix { snapshot("before") }
        controller.phaseChanged(.idle)
        var lastVisibleY: CGFloat?
        var visiblePeak: CGFloat = 0
        for _ in 0..<45 {
            try await settle(1)
            if controller.viewport.isRestoringHistoryViewport { continue }
            let y = try XCTUnwrap(locate(sentence.0), "\(change) 刷新时原句不应丢失")
            lastVisibleY = y
            visiblePeak = max(visiblePeak, abs(y - before))
        }
        XCTAssertFalse(controller.viewport.isRestoringHistoryViewport)
        let after = try XCTUnwrap(lastVisibleY)
        if change == .prefix { snapshot("after") }
        print("Reading position \(change) before=\(before) after=\(after) peak=\(visiblePeak) mode=\(controller.mode)")
        XCTAssertLessThanOrEqual(visiblePeak, 2, "\(change) 可见帧中不能跳走再跳回来")
        XCTAssertEqual(after, before, accuracy: 2, "\(change) 刷新后应能接着读同一句话\n\(trace.export())")
    }

    func testLongHistoryFirstPresentationAndCachedReopenForBothProviders() async throws {
        for runtime in ["codex", "claude"] {
            try await assertLongHistoryFirstPresentationAndCachedReopen(runtime: runtime)
        }
    }

    func testLongProseHistoryFirstPresentationAndCachedReopenForBothProviders() async throws {
        for runtime in ["codex", "claude"] {
            try await assertLongHistoryFirstPresentationAndCachedReopen(runtime: runtime, includesCode: false)
        }
    }

    private func assertLongHistoryFirstPresentationAndCachedReopen(runtime: String, includesCode: Bool = true) async throws {
        let project = makeProject(id: "loading-\(runtime)")
        var session = makeSession(id: "loading-\(runtime)", projectID: project.id,
                                  title: "长历史", status: "history", source: runtime, runtimeProvider: runtime)
        let client = OrderedHistoryPageClient(projects: [project], page: SessionsPage(sessions: [session]))
        let appStore = makeIsolatedAppStore()
        let conversationStore = ConversationStore()
        conversationStore.activate(profileID: appStore.activeHostScope.profileID)
        let store = SessionStore(appStore: appStore, conversationStore: conversationStore,
                                 logStore: LogStore(), clientFactory: { client })
        store.projects = [project]
        store.sessions = [session]
        var unit = "## \(runtime) 的分析\n\n完整说明、**重点**与[链接](https://example.com)。\n\n- 核对数据\n- 保留结果\n\n```swift\nlet value = \"长回答 🌿\"\n```\n\n"
        if !includesCode {
            unit = "## \(runtime) 的分析\n\n完整说明、**重点**与[链接](https://example.com)。\n\n这里给出完整结论与后续步骤，保留长段落和列表的阅读排版。\n\n- 核对数据\n- 保留结果\n\n"
        }
        let messages: [CodexHistoryMessage] = (0..<20).map { index in
            let answer = String(repeating: unit, count: index == 19 ? 320 : 8) + "结束标记-\(index)"
            return CodexHistoryMessage(
                id: "\(runtime)-message-\(index)", role: index.isMultiple(of: 2) ? "user" : "assistant",
                content: index.isMultiple(of: 2) ? "问题 \(index)" : answer,
                createdAt: Date(timeIntervalSince1970: Double(index)),
                turnID: "turn-\(index / 2)", itemID: "item-\(index)", timelineOrdinal: Int64(index * 100),
                turnLifecycle: .completed
            )
        }
        let continuation = HistoryTurnItemsContinuation(
            turnID: "turn-9", turn: ["id": .string("turn-9"), "status": .string("completed")],
            turnIndex: 9, itemOffset: 0, cursor: nil, pageLimit: 50,
            threadIsActive: false, isLatestTurn: true, hasVisibleUserMessageBefore: true
        )
        let themeSuiteName = "LongHistoryLoadingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: themeSuiteName))
        let host = UIHostingController(rootView: ConversationView()
            .environmentObject(store).environmentObject(conversationStore)
            .environmentObject(ThemeStore(defaults: defaults)))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 420, height: 820)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        defer {
            window.isHidden = true
            store.returnToSessionList()
            defaults.removePersistentDomain(forName: themeSuiteName)
        }
        let select = Task { await store.selectSession(session) }
        await client.waitForHistoryRequestCount(1)
        host.view.layoutIfNeeded()
        let responseAt = ProcessInfo.processInfo.systemUptime
        client.resolveHistoryRequest(at: 0, with: HistoryMessagesPage(
            messages: messages, itemContinuations: [continuation]
        ))
        _ = await select.value
        let mergedAt = ProcessInfo.processInfo.systemUptime
        await client.waitForHistoryItemRequestCount(1)
        let initialScrollView = try await waitForConversationTimelineAtBottom(in: host.view, timeout: 12)
        let readableAt = ProcessInfo.processInfo.systemUptime
        XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view), "大回答不能一直被定位遮罩盖住")
        XCTAssertLessThanOrEqual(distanceFromBottom(initialScrollView), 4)
        XCTAssertEqual(conversationStore.messages(for: session.id).last?.content, messages.last?.content)
        XCTAssertNotNil(store.historyItemEnrichmentBySessionID[session.id], "首屏可读不依赖补齐请求结束")
        print("History screen fixture: provider=\(runtime), code=\(includesCode), bytes=\(messages.reduce(0) { $0 + $1.content.utf8.count }), response-to-merge=\(mergedAt - responseAt)s, merge-to-readable=\(readableAt - mergedAt)s")

        // 把补齐请求保持为未完成，直接检查已有正文是否会重新被遮住。
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(16))
            host.view.layoutIfNeeded()
            XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view))
        }
        client.resolveHistoryItemRequest(at: 0, with: HistoryTurnItemsPage(
            messages: Array(messages.suffix(2)), itemIDs: ["item-18", "item-19"], continuation: nil
        ))
        for _ in 0..<100 where store.historyItemEnrichmentBySessionID[session.id] != nil { await Task.yield() }
        store.returnToSessionList()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        // 元数据变更强制后台对账，验收重入是否仍能立即使用已有正文。
        session.updatedAt = try XCTUnwrap(session.updatedAt).addingTimeInterval(1)
        store.sessions = [session]
        store.historyFirstPageCacheByKey.removeAll()
        let reopenAt = ProcessInfo.processInfo.systemUptime
        _ = await store.selectSession(session)
        await client.waitForHistoryRequestCount(2)
        let reopenedScrollView = try await waitForConversationTimelineAtBottom(in: host.view, timeout: 12)
        let reopenedReadableAt = ProcessInfo.processInfo.systemUptime
        XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view))
        XCTAssertFalse(store.isShowingHistoryLoading(sessionID: session.id), "后台对账不能重新显示加载状态")
        XCTAssertLessThanOrEqual(distanceFromBottom(reopenedScrollView), 4)
        XCTAssertEqual(conversationStore.messages(for: session.id).last?.content, messages.last?.content)
        print("History cached reopen fixture: provider=\(runtime), code=\(includesCode), reopen-to-readable=\(reopenedReadableAt - reopenAt)s, network-still-pending=true")
        client.resolveHistoryRequest(at: 1, with: HistoryMessagesPage(messages: messages))
        for _ in 0..<16 {
            try await Task.sleep(for: .milliseconds(16))
            host.view.layoutIfNeeded()
            XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view), "同正文后台对账不能闪回遮罩")
            XCTAssertLessThanOrEqual(distanceFromBottom(reopenedScrollView), 4)
        }
    }

    func testInitialTimelineRemainsReadableWhileItemEnrichmentIsPending() async throws {
        ConversationScrollDiagnostics.shared.start()
        defer { ConversationScrollDiagnostics.shared.stop() }
        let sessionID = "initial-presentation"
        let appStore = makeIsolatedAppStore()
        let client = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: []))
        let conversationStore = ConversationStore()
        conversationStore.activate(profileID: appStore.activeHostScope.profileID)
        let sessionStore = SessionStore(
            appStore: appStore, conversationStore: conversationStore, logStore: LogStore(),
            clientFactory: { client }
        )
        sessionStore.selectedSessionID = sessionID
        func messages(_ range: Range<Int>) -> [CodexHistoryMessage] {
            range.map { index in
                CodexHistoryMessage(
                    id: "initial-\(index)", role: index.isMultiple(of: 2) ? "user" : "assistant",
                    content: String(repeating: "第 \(index) 条历史内容。\n", count: 1 + index % 8),
                    createdAt: Date(timeIntervalSince1970: Double(index)),
                    turnID: "initial-turn", itemID: "initial-item-\(index)", timelineOrdinal: Int64(index)
                )
            }
        }
        conversationStore.setHistory(messages(0..<14), sessionID: sessionID)
        sessionStore.historyLoadedQualityBySessionID[sessionID] = .enriching
        let continuation = HistoryTurnItemsContinuation(
            turnID: "initial-turn", turn: ["id": .string("initial-turn"), "status": .string("completed")],
            turnIndex: 0, itemOffset: 0, cursor: nil, pageLimit: 50,
            threadIsActive: false, isLatestTurn: true, hasVisibleUserMessageBefore: false
        )
        sessionStore.appendHistoryItemEnrichment(
            page: HistoryMessagesPage(messages: [], itemContinuations: [continuation]), sessionID: sessionID
        )
        let themeSuiteName = "InitialPresentationTests.\(UUID().uuidString)"
        let themeDefaults = try XCTUnwrap(UserDefaults(suiteName: themeSuiteName))
        let host = UIHostingController(rootView: ConversationView()
            .environmentObject(sessionStore)
            .environmentObject(conversationStore)
            .environmentObject(ThemeStore(defaults: themeDefaults)))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 420, height: 820)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            themeDefaults.removePersistentDomain(forName: themeSuiteName)
        }
        host.view.frame = window.bounds
        let initialScrollView = try await waitForConversationTimelineAtBottom(in: host.view, timeout: 8)
        XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view), "已有首屏不能被未完成的网络请求遮住")
        XCTAssertLessThanOrEqual(distanceFromBottom(initialScrollView), 4)
        var visibleTailDistances: [CGFloat] = []
        for _ in 0..<20 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
            XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view))
            visibleTailDistances.append(distanceFromBottom(initialScrollView))
        }
        assertNoRepeatedProgrammaticScrollWrite(
            ConversationScrollDiagnostics.shared.export(),
            context: "首屏布局不能反复写回同一结果"
        )
        let initialWritesAtQuietStart = programmaticScrollWrites(
            in: ConversationScrollDiagnostics.shared.export()
        ).count
        for _ in 0..<8 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
            visibleTailDistances.append(distanceFromBottom(initialScrollView))
        }
        XCTAssertEqual(
            programmaticScrollWrites(in: ConversationScrollDiagnostics.shared.export()).count,
            initialWritesAtQuietStart,
            "首屏外部输入停止后必须至少连续 100ms 零程序写"
        )

        for pageIndex in 0..<3 {
            await client.waitForHistoryItemRequestCount(pageIndex + 1)
            // 网络迟迟未返回时也必须能阅读已有正文，不要求返回列表再进入。
            for _ in 0..<8 {
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(16))
                XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view))
            }
            // 每批网络输入使用独立诊断代次，避免把两批合法的相同目标误判为反馈环。
            ConversationScrollDiagnostics.shared.start()
            let requested = client.requestedItemContinuations[pageIndex]
            let pageMessages = messages((pageIndex * 50)..<((pageIndex + 1) * 50))
            client.resolveHistoryItemRequest(at: pageIndex, with: HistoryTurnItemsPage(
                messages: pageMessages,
                itemIDs: Set(pageMessages.compactMap(\.itemID)),
                continuation: pageIndex < 2
                    ? requested.continuing(cursor: "page-\(pageIndex + 1)", loadedItemCount: 50, hasVisibleUserMessage: true)
                    : nil
            ))
            // 覆盖现有 250ms 原生布局事务，并要求外部输入停止后自行进入静默。
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(16))
                host.view.layoutIfNeeded()
                if let scrollView = conversationTimelineScrollView(in: host.view),
                   !conversationTimelineIsStabilizing(in: host.view) {
                    visibleTailDistances.append(distanceFromBottom(scrollView))
                }
            }
            assertNoRepeatedProgrammaticScrollWrite(
                ConversationScrollDiagnostics.shared.export(),
                context: "第 \(pageIndex + 1) 批补齐不能反复写回同一布局结果"
            )
            let writesAtQuietStart = programmaticScrollWrites(
                in: ConversationScrollDiagnostics.shared.export()
            ).count
            for _ in 0..<8 {
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(16))
                XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view))
                if let scrollView = conversationTimelineScrollView(in: host.view) {
                    visibleTailDistances.append(distanceFromBottom(scrollView))
                }
            }
            XCTAssertEqual(
                programmaticScrollWrites(in: ConversationScrollDiagnostics.shared.export()).count,
                writesAtQuietStart,
                "外部输入停止后必须至少连续 100ms 零程序写"
            )
        }
        for _ in 0..<100 where sessionStore.historyItemEnrichmentBySessionID[sessionID] != nil {
            await Task.yield()
        }
        let scrollView = try await waitForConversationTimelineAtBottom(in: host.view, timeout: 8)
        XCTAssertEqual(sessionStore.historyLoadedQualityBySessionID[sessionID], .full)
        XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view), "投影尾行改变后，首次定位任务必须自行重新开始")
        XCTAssertLessThanOrEqual(distanceFromBottom(scrollView), 4)
        XCTAssertLessThanOrEqual(
            visibleTailDistances.max() ?? .infinity, 4,
            "首轮分批补齐的可读画面必须持续贴底\n\(ConversationScrollDiagnostics.shared.export())"
        )
        // 已交接的画面不能因下一轮后台刷新再次被遮住。
        sessionStore.historyLoadedQualityBySessionID[sessionID] = .enriching
        for _ in 0..<8 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
            XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view))
        }

        // 切换到另一会话后，即使补齐未结束也要显示已有内容。
        let degradedSessionID = "initial-presentation-degraded"
        conversationStore.setHistory(messages(0..<20), sessionID: degradedSessionID)
        sessionStore.historyLoadedQualityBySessionID[degradedSessionID] = .enriching
        sessionStore.selectedSessionID = degradedSessionID
        _ = try await waitForConversationTimelineAtBottom(in: host.view, timeout: 8)
        for _ in 0..<8 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
            XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view))
        }
        sessionStore.historyLoadedQualityBySessionID[degradedSessionID] = .summary
        let degradedScrollView = try await waitForConversationTimelineAtBottom(in: host.view, timeout: 8)
        XCTAssertFalse(conversationTimelineIsStabilizing(in: host.view))
        XCTAssertLessThanOrEqual(distanceFromBottom(degradedScrollView), 4)

        // 打开仍在输出的会话时，不能因每个正文版本都取消定位而一直显示加载态。
        let streamingSessionID = "initial-presentation-streaming"
        sessionStore.selectedSessionID = streamingSessionID
        var becameReadableDuringStreaming = false
        for index in 0..<40 {
            conversationStore.setHistory([CodexHistoryMessage(
                id: "streaming-tail", role: "assistant", content: "持续输出 \(index)",
                createdAt: Date(timeIntervalSince1970: 1), turnID: "streaming-turn", itemID: "streaming-item"
            )], sessionID: streamingSessionID)
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
            if !conversationTimelineIsStabilizing(in: host.view) {
                becameReadableDuringStreaming = true
            }
        }
        XCTAssertTrue(becameReadableDuringStreaming, "不能等流式回复结束才显示首屏")
    }

    func testThumbnailFrameSurvivesDecodingDuringScrollAndCachedReentry() async throws {
        DataURLImageDecoder.removeAllCachedImagesForTesting()
        let appStore = makeIsolatedAppStore()
        let sessionStore = SessionStore(appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore())
        let image = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 400)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 200, height: 400))
        }
        let data = try XCTUnwrap(image.pngData())
        let source = ConversationImageSource.markdown("data:image/png;base64,\(data.base64EncodedString())")
        let diagnostics = ConversationScrollDiagnostics.shared
        diagnostics.start()
        defer { diagnostics.stop() }
        let state = ScrollMediaTestState()
        let host = UIHostingController(rootView: ScrollMediaTestView(state: state, source: source, sessionStore: sessionStore))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        let deadline = Date().addingTimeInterval(3)
        while DataURLImageDecoder.cachedImage(cacheKey: source.id, profileID: sessionStore.mediaProfileScope, maxPixelSize: ConversationImagePreview.thumbnailPixels) == nil,
              Date() < deadline {
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertNotNil(DataURLImageDecoder.cachedImage(cacheKey: source.id, profileID: sessionStore.mediaProfileScope, maxPixelSize: ConversationImagePreview.thumbnailPixels))
        for _ in 0..<4 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertEqual(state.height, 208, accuracy: 1, "解码结束不能改变手势中的行高")
        XCTAssertEqual(state.layoutChanges, 0)

        XCTAssertEqual(diagnostics.export().components(separatedBy: " media_present ").count - 1, 1,
                       "等高预览应在滚动中就绪即显示，不能等松手才集中换图")
        state.scrolling = false
        for _ in 0..<8 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertEqual(state.height, 208, accuracy: 1)
        XCTAssertEqual(state.layoutChanges, 0, "等高缩略图不触发滚动补偿")

        XCTAssertEqual(diagnostics.export().components(separatedBy: " media_present ").count - 1, 1,
                       "松手不应重复提交已显示的预览")
        let reentry = ScrollMediaTestState()
        let secondHost = UIHostingController(rootView: ScrollMediaTestView(state: reentry, source: source, sessionStore: sessionStore))
        window.rootViewController = secondHost
        for _ in 0..<4 {
            secondHost.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertEqual(reentry.height, 208, accuracy: 1, "缓存图片重新出现时不能退回加载占位")
        XCTAssertEqual(reentry.layoutChanges, 0)
    }

    func testScrollingFileThumbnailsReauthorizeAndDisplayBeforeIdle() async throws {
        let path = "/fixture/\(UUID().uuidString).png"
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
        let data = try XCTUnwrap(image.pngData())
        let payload = FileReadResponse(path: path, name: "fixture.png", contentType: "image/png",
                                       size: Int64(data.count), contentBase64: data.base64EncodedString())
        let client = MockSessionStoreClient(projects: [], sessions: [],
                                            fileReadResults: [path: .success(payload)],
                                            historyMediaResults: ["fixture": .success(payload)])
        let denied = MockSessionStoreClient(projects: [], sessions: [], fileReadResults: [
            path: .failure(AgentAPIError.server(status: 403, message: "denied"))
        ])
        var active = client
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
                                 logStore: LogStore(), clientFactory: { active })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let diagnostics = ConversationScrollDiagnostics.shared
        defer {
            diagnostics.stop()
            window.isHidden = true
        }
        func show(_ source: ConversationImageSource, denied: Bool = false) async throws {
            diagnostics.start()
            let state = ScrollMediaTestState()
            let host = UIHostingController(rootView: ScrollMediaTestView(state: state, source: source, sessionStore: store))
            window.rootViewController = host
            window.makeKeyAndVisible()
            let deadline = Date().addingTimeInterval(2)
            while !diagnostics.export().contains(" media_present "), Date() < deadline {
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(16))
            }
            let entries = diagnostics.export().split(whereSeparator: { $0.isNewline }).filter { $0.contains(" media_present ") }
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?.contains("width=0 height=0"), denied)
            XCTAssertEqual(state.height, 208, accuracy: 1)
            XCTAssertEqual(state.layoutChanges, 0)
            window.rootViewController = nil
        }
        try await show(.localPath(path))
        try await show(.localPath(path))
        try await show(.historyMedia(id: "fixture"))
        try await show(.historyMedia(id: "fixture"))
        XCTAssertEqual(client.requestedFileReadPaths, [path, path])
        XCTAssertEqual(client.requestedHistoryMediaIDs, ["fixture", "fixture"])
        active = denied
        try await show(.localPath(path), denied: true)
        XCTAssertEqual(denied.requestedFileReadPaths, [path])
    }

    func testScreenshotHistoryProjectionKeepsExactFallbackPath() throws {
        for path in ["/tmp/a (1)/同名 #.png", "/tmp/b/sample.png"] {
            let url = URL(fileURLWithPath: path).absoluteString
            for value in [path, url] {
                let content = try XCTUnwrap(ConversationImageItemProjection.markdownContent(from: [
                    "type": .string("imageView"), "path": .string(value),
                    "historyMediaUrl": .string("agentd-history-media://item_A-1")
                ]))
                let block = try XCTUnwrap(MarkdownParser.shared.parse(content).blocks.first)
                guard case .image(let reference) = block.kind else { return XCTFail("缺少历史截图") }
                XCTAssertEqual(ConversationImageSource.markdown(reference.source),
                               .historyMedia(id: "item_A-1", fallbackPath: path))
            }
        }
    }

    func testScreenshotHistoryPreviewAndCompactMissingState() async throws {
        let first = "/tmp/first/sample.png"
        let second = "/tmp/second/sample.png"
        let missing = "/tmp/missing/sample.png"
        let gone = AgentAPIError.server(status: 404, message: "expired")
        let noFile = FileAccessAPIError(status: 403, message: "missing", code: .fileNotFound, permissionDomain: nil, action: nil)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 180, height: 120)).image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 180, height: 120))
            UIColor.white.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 72, y: 42, width: 36, height: 36))
        }
        let data = try XCTUnwrap(image.pngData())
        let payload = FileReadResponse(path: first, name: "sample.png", contentType: "image/png",
                                       size: Int64(data.count), contentBase64: data.base64EncodedString())
        let client = MockSessionStoreClient(projects: [], sessions: [],
            fileReadResults: [second: .success(payload), missing: .failure(noFile)],
            historyMediaResults: ["available": .success(payload), "expired": .failure(gone),
                                  "gone": .failure(gone), "blocked": .failure(AgentAPIError.server(status: 403, message: "denied"))])
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
                                 logStore: LogStore(), clientFactory: { client })
        _ = try await store.previewHistoryMedia(id: "expired", fallbackPath: second)
        do {
            _ = try await store.previewHistoryMedia(id: "blocked", fallbackPath: first)
            XCTFail("拒绝读取不能回退到路径")
        } catch AgentAPIError.server(403, _) {}
        XCTAssertEqual(client.requestedFileReadPaths, [second])

        let sources: [ConversationImageSource] = [
            .historyMedia(id: "available", fallbackPath: first),
            .historyMedia(id: "gone", fallbackPath: missing),
            .localPath(missing)
        ]
        let states = sources.map { _ in ScrollMediaTestState() }
        let card = VStack(alignment: .leading, spacing: 12) {
            ForEach(sources.indices, id: \.self) { i in
                ConversationImagePreview(source: sources[i], title: L10n.text("ui.screenshot"),
                                         style: .make(role: .assistant, colorScheme: .light))
                    .environment(\.conversationMediaLayoutWillChange, { states[i].layoutChanges += 1 })
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { states[i].height = $0 }
            }
        }
        .frame(width: 302, alignment: .leading)
        .padding(16)
        .background(Color(.systemBackground))
        .environmentObject(store)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: card)
        let diagnostics = ConversationScrollDiagnostics.shared
        diagnostics.start()
        defer { diagnostics.stop() }
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // 等待全部三张预览完成首帧布局与缺失态收拢；高负载分片机上放宽上限，并同时要求 states[2].height > 0 避免首帧未就绪时提前跳出。
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            let exported = diagnostics.export()
            if exported.components(separatedBy: " media_present ").count >= 4,
               exported.contains("media_ready decoded=true"),
               states[0].height >= 208,
               states.map(\.layoutChanges) == [0, 1, 1],
               states[1].height > 0, states[1].height < 60,
               states[2].height > 0, states[2].height < 60 { break }
        }
        XCTAssertTrue(diagnostics.export().contains("media_ready decoded=true"))
        XCTAssertTrue(client.requestedHistoryMediaIDs.contains("available"))
        XCTAssertFalse(client.requestedFileReadPaths.contains(first))
        XCTAssertGreaterThanOrEqual(states[0].height, 208)
        XCTAssertEqual(states.map(\.layoutChanges), [0, 1, 1])
        for state in states.dropFirst() {
            XCTAssertGreaterThan(state.height, 0)
            XCTAssertLessThan(state.height, 60)
        }
        for appearance in [UIUserInterfaceStyle.light, .dark] {
            window.overrideUserInterfaceStyle = appearance
            try await Task.sleep(for: .milliseconds(60))
            host.view.layoutIfNeeded()
            let size = CGSize(width: 334, height: 336)
            let rendered = UIGraphicsImageRenderer(size: size).image { ctx in
                ctx.cgContext.translateBy(x: (size.width - host.view.bounds.width) / 2,
                                          y: (size.height - host.view.bounds.height) / 2)
                host.view.layer.render(in: ctx.cgContext)
            }
            let attachment = XCTAttachment(image: rendered)
            attachment.name = "ScreenshotHistory-\(appearance.rawValue)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testMissingImageWaitsUntilScrollingEndsBeforeCollapsing() async throws {
        let path = "/tmp/deleted/sample.png"
        let noFile = FileAccessAPIError(status: 403, message: "missing", code: .fileNotFound, permissionDomain: nil, action: nil)
        let client = MockSessionStoreClient(projects: [], sessions: [], fileReadResults: [path: .failure(noFile)])
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
                                 logStore: LogStore(), clientFactory: { client })
        let state = ScrollMediaTestState()
        let view = ScrollMediaTestView(state: state, source: .localPath(path), sessionStore: store)
            .environment(\.conversationDeferredMedia, { state.deferred = true })
        let host = UIHostingController(rootView: view)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let deadline = Date().addingTimeInterval(2)
        while !state.deferred, Date() < deadline {
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertTrue(state.deferred)
        XCTAssertEqual(state.height, 208, accuracy: 1)
        XCTAssertEqual(state.layoutChanges, 0)
        state.scrolling = false
        while state.height >= 60, Date() < deadline {
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertGreaterThan(state.height, 0)
        XCTAssertLessThan(state.height, 60)
        XCTAssertEqual(state.layoutChanges, 1)
    }

    func testThumbnailPlaceholderAndErrorHaveIdenticalBoundsAcrossLayouts() {
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
        for (width, height, grid) in [(CGFloat(302), CGFloat(208), false), (600, 208, false), (144, 148, true)] {
            for source in [ConversationImageSource.localPath("image.png"), .historyMedia(id: "image"),
                           .remoteURL(URL(string: "https://example.com/test.png")!), .unsupported("invalid")] {
                let card = ConversationImagePreview(
                    source: source, title: nil, style: .make(role: .assistant, colorScheme: .light),
                    maxHeight: height, showsCaption: false, fillsAvailableWidth: grid
                ).environmentObject(store)
                let size = UIHostingController(rootView: card).sizeThatFits(in: CGSize(width: width, height: 450))
                XCTAssertEqual(size.width, min(width, 360), accuracy: 1)
                XCTAssertEqual(size.height, height, accuracy: 1)
            }
        }
    }

    func testReadingLineSurvivesRebuiltTextAndRejectsAmbiguousMatches() throws {
        let viewport = ConversationTimelineViewport()
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        let window = try mountHistoryViewport(scroll)
        defer { window.isHidden = true }
        scroll.contentSize = CGSize(width: 390, height: 4_000)
        scroll.contentOffset.y = 900
        viewport.bind(scroll)
        let cell = UICollectionViewCell(frame: CGRect(x: 0, y: 300, width: 390, height: 1_600))
        scroll.addSubview(cell)
        let marker = UIView(frame: cell.bounds)
        cell.contentView.addSubview(marker)
        let id = UUID()
        viewport.bindAnchorView([id], marker)
        viewport.updateAnchorFrame([id], marker.convert(marker.bounds, to: nil))
        let style = MessageTextStyle(markdown: .make(role: .assistant, colorScheme: .light))
        let phrase = "阅读位置 🧑🏽‍💻 和 e\u{301} 的组合"
        func mount(_ content: String, y: CGFloat) -> MessageTextView {
            let view = MessageTextView()
            view.apply(content: .plain(content), style: style)
            let size = view.measuredSize(width: 350, fillsWidth: true)
            view.frame = CGRect(origin: CGPoint(x: 20, y: y), size: size)
            cell.contentView.addSubview(view)
            return view
        }
        let original = mount(phrase, y: 820)
        let anchor = try XCTUnwrap(viewport.captureVisibleAnchor(preferText: true))
        original.removeFromSuperview()
        let repeated = mount(phrase + "\n" + phrase, y: 640)
        let replacement = mount(phrase, y: 970)
        XCTAssertEqual(viewport.correctedOffset(for: anchor), 900, "同一条回复内有多处匹配时保留消息位置")
        let ambiguous = try XCTUnwrap(viewport.captureVisibleAnchor(preferText: true))
        repeated.isHidden = true
        XCTAssertEqual(viewport.correctedOffset(for: ambiguous), 900, "旧文不唯一，不能跳到唯一剩下的段落")
        XCTAssertEqual(viewport.correctedOffset(for: anchor), 1_050)
        scroll.contentOffset.y = 1_050
        XCTAssertEqual(viewport.correctedOffset(for: anchor), 1_050, "原生列表已保位，不再重复补偿")
        replacement.removeFromSuperview()
        _ = mount("段落已删除", y: 690)
        XCTAssertEqual(viewport.correctedOffset(for: anchor), 1_050, "原句消失后沿用校正过的消息坐标")
    }

    func testMediaAnchorTracksParagraphInsideLongRowAndHonorsNativeCorrection() throws {
        let viewport = ConversationTimelineViewport()
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        let window = try mountHistoryViewport(scroll)
        defer { window.isHidden = true }
        scroll.contentSize = CGSize(width: 390, height: 4000)
        scroll.contentOffset.y = 900
        viewport.bind(scroll)
        let cell = UICollectionViewCell(frame: CGRect(x: 0, y: 300, width: 390, height: 1600))
        scroll.addSubview(cell)
        let marker = UIView(frame: cell.bounds)
        let text = MessageTextView()
        text.frame = CGRect(x: 20, y: 810, width: 350, height: 110)
        let previous = UIView(frame: CGRect(x: 0, y: 500, width: 390, height: 420))
        scroll.addSubview(previous)
        let previousID = UUID()
        viewport.bindAnchorView([previousID], previous)
        viewport.updateAnchorFrame([previousID], previous.convert(previous.bounds, to: nil))
        let edge = MessageTextView()
        edge.frame = CGRect(x: 20, y: 600, width: 350, height: 105)
        cell.contentView.addSubview(edge)
        cell.contentView.addSubview(marker)
        cell.contentView.addSubview(text)
        let id = UUID()
        viewport.bindAnchorView([id], marker)
        viewport.updateAnchorFrame([id], marker.convert(marker.bounds, to: nil))
        let anchor = try XCTUnwrap(viewport.captureVisibleAnchor(preferText: true))
        XCTAssertEqual(anchor.candidates.first?.id, id)
        text.frame.origin.y += 168
        XCTAssertEqual(viewport.correctedOffset(for: anchor), 1068)
        scroll.contentOffset.y += 168
        XCTAssertEqual(viewport.correctedOffset(for: anchor), 1068, "List 已保位，不二次补偿")
        text.removeFromSuperview()
        XCTAssertEqual(viewport.correctedOffset(for: anchor), 1068, "原文已回收，回退到校正后的消息位置")
    }

    func testHistoryAnchorIgnoresDisappearedFrameStillInsideViewport() throws {
        let viewport = ConversationTimelineViewport()
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        viewport.bind(scrollView)
        let disappearedID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let visibleID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        viewport.updateAnchorFrame([disappearedID], CGRect(x: 0, y: 40, width: 300, height: 40))
        viewport.updateAnchorFrame([visibleID], CGRect(x: 0, y: 100, width: 300, height: 40))
        viewport.updateAnchorFrame([disappearedID], .null)

        let anchor = try XCTUnwrap(viewport.captureVisibleAnchor())
        XCTAssertEqual(anchor.candidates.first?.id, visibleID)
    }

    func testHistoryAnchorSelectionIsStableWhenCollapsedMessagesShareFrame() throws {
        let viewport = ConversationTimelineViewport()
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        viewport.bind(scrollView)
        let laterID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let earlierID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let sharedFrame = CGRect(x: 0, y: 80, width: 300, height: 60)
        // 故意让正文首项 UUID 较大；应按正文顺序，而不是 UUID 排序。
        viewport.updateAnchorFrame([laterID, earlierID], sharedFrame)

        let first = try XCTUnwrap(viewport.captureVisibleAnchor())
        XCTAssertEqual(first.candidates.first?.id, laterID)
        viewport.releaseAnchor()
        let second = try XCTUnwrap(viewport.captureVisibleAnchor())
        XCTAssertEqual(second.candidates.first?.id, laterID)
    }

    func testHistoryAnchorCanCaptureWithoutGeometryCallback() throws {
        let viewport = ConversationTimelineViewport()
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        viewport.bind(scrollView)
        let visibleID = UUID()
        viewport.updateAnchorFrame([visibleID], CGRect(x: 0, y: 80, width: 300, height: 40))

        let anchor = try XCTUnwrap(viewport.captureVisibleAnchor())
        XCTAssertEqual(anchor.candidates.first?.id, visibleID)
    }

    func testHistoryTransitionWaitsForPrependedRowsEvenWhenOldLayoutIsStable() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }

        let list = UICollectionView(frame: window.bounds, collectionViewLayout: UICollectionViewFlowLayout())
        window.rootViewController?.view.addSubview(list)
        list.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "message")
        let source = UICollectionViewDiffableDataSource<Int, Int>(collectionView: list) { list, path, _ in
            list.dequeueReusableCell(withReuseIdentifier: "message", for: path)
        }
        var page = NSDiffableDataSourceSnapshot<Int, Int>()
        page.appendSections([0])
        page.appendItems([0])
        await source.applySnapshotUsingReloadData(page)
        list.layoutIfNeeded()

        let viewport = ConversationTimelineViewport()
        viewport.bind(list)
        defer { viewport.reset() }
        let marker = UIView(frame: CGRect(x: 0, y: 100, width: 100, height: 40))
        list.addSubview(marker)
        let id = UUID()
        viewport.bindAnchorView([id], marker)
        viewport.updateAnchorFrame([id], marker.convert(marker.bounds, to: nil))
        // 过渡使用上一帧的真实快照，等窗口完成第一次显示后再发起前插。
        let renderDeadline = Date().addingTimeInterval(2)
        while list.snapshotView(afterScreenUpdates: false) == nil, Date() < renderDeadline {
            try await Task.sleep(for: .milliseconds(16))
        }
        let anchor = try XCTUnwrap(viewport.captureVisibleAnchor())
        viewport.beginHistoryTransition(for: anchor, messageRowCount: 3, canvas: .systemBackground)
        let transition = try XCTUnwrap(list.superview?.subviews.first { $0 is HistoryViewportTransition })
        XCTAssertFalse(transition.isUserInteractionEnabled)
        // 模拟旧布局稳定了多帧、SwiftUI 尚未提交新增行的窗口。
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(viewport.isRestoringHistoryViewport, "旧页零偏差不能提前撤掉过渡画面")

        page.insertItems([-2, -1], beforeItem: 0)
        await source.applySnapshotUsingReloadData(page)
        list.layoutIfNeeded()
        let deadline = Date().addingTimeInterval(0.6)
        while transition.superview != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertNil(transition.superview, "新页已保位后应及时清理过渡画面")
    }

    func testSlowHistoryLayoutKeepsTransitionUntilOriginalRowsSettle() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let transition = HistoryViewportTransition(frame: window.bounds)
        window.addSubview(transition)
        defer { transition.finish() }
        transition.waitForLayout { .waiting }
        // 大页前插的重挂可能晚于常规锚点的 250 ms 到期时间。
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertTrue(transition.isWaitingForLayout)
        XCTAssertNotNil(transition.superview)
        transition.waitForLayout { .settled }
        let deadline = Date().addingTimeInterval(0.8)
        while transition.superview != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertNil(transition.superview)
        XCTAssertFalse(transition.isWaitingForLayout)
    }

    func testHistoricalPrependKeepsCurrentViewportPosition() async throws {
        // List 的预取行数随布局时机变化。增加 100 条离屏历史后，构建量也应小于原来的一页。
        let pageSize = 48
        for count in [pageSize, pageSize + 100] {
            let evaluated = try await checkHistoricalPrepend(initialCount: count)
            XCTAssertLessThan(evaluated, pageSize, "工作区变化不应提前构建整页历史的行视图")
        }
    }

    private func checkHistoricalPrepend(initialCount: Int) async throws -> Int {
        let sessionID = "history-viewport-prepend"
        let appStore = makeIsolatedAppStore()
        let project = makeProject(id: "history-viewport-project")
        let session = makeSession(
            id: sessionID,
            projectID: project.id,
            title: "历史视口",
            status: "history",
            source: "codex",
            resumeID: sessionID
        )
        let client = OrderedHistoryPageClient(
            projects: [project],
            page: SessionsPage(sessions: [session])
        )
        let conversationStore = ConversationStore()
        conversationStore.activate(profileID: appStore.activeHostScope.profileID)
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore(),
            clientFactory: { client }
        )
        await sessionStore.refreshAll(autoAttach: false)
        let selectTask = Task { await sessionStore.selectSession(session) }
        await client.waitForHistoryRequestCount(1)
        client.resolveHistoryRequest(
            at: 0,
            with: HistoryMessagesPage(
                messages: historyViewportMessages(range: 20..<(20 + initialCount)),
                previousCursor: "history-viewport-older",
                hasMoreBefore: true
            )
        )
        let didSelect = await selectTask.value
        XCTAssertTrue(didSelect)

        let themeSuiteName = "HistoryViewportTests.\(UUID().uuidString)"
        let themeDefaults = try XCTUnwrap(UserDefaults(suiteName: themeSuiteName))
        let themeStore = ThemeStore(defaults: themeDefaults)
        let view = ConversationView()
            .environmentObject(sessionStore)
            .environmentObject(conversationStore)
            .environmentObject(themeStore)
            .environment(\.colorScheme, .light)
        let host = UIHostingController(rootView: view)
        var projectedRows = Set<String>()
        weak var observedController: ConversationTimelineScrollController?
        ConversationTimelineView.testingRowObserver = { id, controller in
            projectedRows.insert(id)
            observedController = controller
        }
        defer { ConversationTimelineView.testingRowObserver = nil }
        let markerViews = NSMapTable<NSUUID, UIView>.strongToWeakObjects()
        var selectedAnchor: (id: UUID, frame: CGRect)?
        ConversationTimelineViewport.testingViewObserver = { messageID, view in
            markerViews.setObject(view, forKey: messageID as NSUUID)
        }
        ConversationTimelineViewport.testingSelectionObserver = { messageID, frame in
            selectedAnchor = (messageID, frame)
        }
        let windowScene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: windowScene)
        window.frame = CGRect(x: 0, y: 0, width: 420, height: 820)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            ConversationTimelineViewport.testingViewObserver = nil
            ConversationTimelineViewport.testingSelectionObserver = nil
            window.isHidden = true
            themeDefaults.removePersistentDomain(forName: themeSuiteName)
        }

        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        let scrollView = try await waitForConversationTimelineAtBottom(in: host.view, timeout: 8)
        let minimumOffsetY = -scrollView.adjustedContentInset.top
        let maximumOffsetY = max(
            minimumOffsetY,
            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        )
        projectedRows.removeAll()
        sessionStore.objectWillChange.send()
        for _ in 0..<5 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
        let evaluatedCount = projectedRows.count
        print("history rows evaluated for unrelated store update: \(evaluatedCount) of \(initialCount)")
        let historicalOffsetY = minimumOffsetY + (maximumOffsetY - minimumOffsetY) * 0.45
        // 生产路径由拖动手势解除尾部跟随锁。测试直接操作 UIScrollView 时也要发送
        // 对应 delegate 生命周期，否则 SwiftUI 会把这次位移当成仍需贴尾的布局变化。
        scrollView.delegate?.scrollViewWillBeginDragging?(scrollView)
        await Task.yield()
        scrollView.setContentOffset(CGPoint(x: 0, y: historicalOffsetY), animated: false)
        scrollView.delegate?.scrollViewDidScroll?(scrollView)
        scrollView.delegate?.scrollViewDidEndDragging?(scrollView, willDecelerate: false)
        for _ in 0..<12 {
            host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 16_000_000)
        }

        let baselineContentHeight = scrollView.contentSize.height
        XCTAssertGreaterThan(distanceFromBottom(scrollView), 200)
        XCTAssertNil(selectedAnchor, "普通滚动结束不得创建持续修正的阅读锚点")

        let loadTask = Task {
            await sessionStore.loadEarlierHistoryForSelectedSession()
        }
        await client.waitForHistoryRequestCount(2)
        for _ in 0..<4 {
            host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 16_000_000)
        }
        XCTAssertNil(selectedAnchor, "网络等待期间不应提前持有可能过期的锚点")
        client.resolveHistoryRequest(
            at: 1,
            with: HistoryMessagesPage(
                messages: historyViewportMessages(range: 0..<20),
                hasMoreBefore: false
            )
        )
        await loadTask.value
        for _ in 0..<12 where selectedAnchor == nil {
            host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 16_000_000)
        }
        let anchor = try XCTUnwrap(selectedAnchor, "发布历史投影前必须选中一条真实可见消息")
        let anchorID = anchor.id
        let baselineAnchorMinY = anchor.frame.minY

        let deadline = Date().addingTimeInterval(3)
        var latestContentHeight = baselineContentHeight
        repeat {
            host.view.layoutIfNeeded()
            latestContentHeight = scrollView.contentSize.height
            if latestContentHeight > baselineContentHeight + 100 {
                break
            }
            try await Task.sleep(nanoseconds: 16_000_000)
        } while Date() < deadline
        XCTAssertGreaterThan(latestContentHeight, baselineContentHeight + 100)

        // 等 List 提交新快照和单次语义锚点校正，不主动改变滚动位置。
        for _ in 0..<12 {
            host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 16_000_000)
        }
        let currentAnchorView = try XCTUnwrap(
            markerViews.object(forKey: anchorID as NSUUID),
            "prepend 后原始消息 UUID 对应的锚点必须仍存在"
        )
        XCTAssertTrue(currentAnchorView.isDescendant(of: scrollView))
        let currentAnchorMinY = currentAnchorView.convert(currentAnchorView.bounds, to: nil).minY
        XCTAssertEqual(
            currentAnchorMinY,
            baselineAnchorMinY,
            accuracy: 6,
            "prepend 后同一条原始消息在屏幕上的 minY 必须保持不变"
        )

        // 使用真实的 ScrollViewProxy 定位前插的离屏行，防止移除重复 .id 后锚点失效。
        let target = try XCTUnwrap(conversationStore.messages(for: sessionID).dropFirst(2).first)
        let controller = try XCTUnwrap(observedController)
        controller.revealItem(ConversationTimelineItem.message(target).id)
        for _ in 0..<24 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
        let targetView = try XCTUnwrap(markerViews.object(forKey: target.id as NSUUID))
        XCTAssertTrue(targetView.isDescendant(of: scrollView))
        XCTAssertTrue(targetView.convert(targetView.bounds, to: window).intersects(window.bounds))

        projectedRows.removeAll()
        themeStore.setFontScale(1.25)
        let targetID = ConversationTimelineItem.message(target).id
        for _ in 0..<24 where !projectedRows.contains(targetID) {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertTrue(projectedRows.contains(targetID), "真实字号变化必须重新生成当前消息行")
        return evaluatedCount
    }

    private func historyViewportMessages(range: Range<Int>) -> [CodexHistoryMessage] {
        range.map { index in
            CodexHistoryMessage(
                id: "history-viewport-\(index)",
                role: index.isMultiple(of: 2) ? "user" : "assistant",
                content: "第 \(index) 条历史消息，用于验证分页插入后阅读位置保持不变。",
                createdAt: Date(timeIntervalSince1970: Double(index + 1)),
                turnID: "history-viewport-turn-\(index)",
                itemID: "history-viewport-item-\(index)",
                timelineOrdinal: Int64(index)
            )
        }
    }

    private func assertNoRepeatedProgrammaticScrollWrite(
        _ trace: String,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var occurrenceByWrite: [String: Int] = [:]
        for entry in programmaticScrollWrites(in: trace) {
            guard let eventRange = entry.range(of: " scroll_") else { continue }
            // 时间戳不是写入身份。保留事件及纯数值 detail，使现有诊断也能抓到
            // UIKit 把同一布局反复改回旧 offset 后，协调器重复写回同一目标的反馈环。
            let fingerprint = String(entry[eventRange.upperBound...])
            occurrenceByWrite[fingerprint, default: 0] += 1
        }
        let repeated = occurrenceByWrite.filter { $0.value > 1 }
        XCTAssertTrue(
            repeated.isEmpty,
            "\(context)：\(repeated)\n\(trace)",
            file: file,
            line: line
        )
    }

    private func programmaticScrollWrites(in trace: String) -> [String] {
        trace.split(separator: "\n").compactMap { entry in
            guard entry.contains(" scroll_"), entry.contains(" from="), entry.contains(" to=") else {
                return nil
            }
            return String(entry)
        }
    }

}

@MainActor
private final class ScrollMediaTestState: ObservableObject {
    @Published var scrolling = true
    var deferred = false
    var height: CGFloat = 0
    var layoutChanges = 0
}

private struct ScrollMediaTestView: View {
    @ObservedObject var state: ScrollMediaTestState
    let source: ConversationImageSource
    let sessionStore: SessionStore

    var body: some View {
        VStack(spacing: 0) {
            ConversationImagePreview(
                source: source, title: nil,
                style: .make(role: .assistant, colorScheme: .light),
                showsCaption: false, contentSizedMaxWidth: 300
            )
            .environmentObject(sessionStore)
            .environment(\.conversationTimelineIsScrolling, state.scrolling)
            .environment(\.conversationMediaLayoutWillChange, { state.layoutChanges += 1 })
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { state.height = $0 }
            Spacer(minLength: 0)
        }
        .frame(width: 300)
    }
}

@MainActor
extension WorkbenchLayoutModeCommitTests: HostedAccessibilityQuerying {
    func testOnlyCurrentSelectionAndPreviouslyDeliveredSubmissionCanResume() throws {
        let scope = ScopedSessionID(profileID: "profile", sessionID: "conversation")
        let message = ConversationMessage(role: .assistant, content: "先前的回复")
        let row = ConversationTimelineItem.message(message)
        let snapshot = ConversationTimelineSnapshot(
            scope: scope, rows: [row], rowIDs: [row.id], tail: nil, changes: [.localSubmission], revision: 10
        )
        let controller = ConversationTimelineScrollController()
        let list = UIScrollView(frame: CGRect(x: 0, y: 0, width: 500, height: 600))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.addSubview(list)
        window.isHidden = false
        defer { window.isHidden = true }
        list.contentSize.height = 2_400
        list.contentOffset.y = 1_800
        controller.prepare(snapshot)
        controller.bind(scrollView: list, epoch: controller.epoch)
        controller.connect(epoch: controller.epoch) { _ in }
        controller.geometryChanged(try XCTUnwrap(controller.viewport.metrics), epoch: controller.epoch)
        controller.tailVisibilityChanged(true, epoch: controller.epoch)
        controller.phaseChanged(.interacting)
        list.contentOffset.y = 150
        controller.phaseChanged(.idle)
        controller.recordAnchorFrame([message.id], CGRect(x: 0, y: 100, width: 500, height: 200))
        XCTAssertEqual(controller.mode, .readingHistory)

        func lease(host: UInt64 = 1, selection: UInt64 = 1) -> SessionSelectionLease {
            SessionSelectionLease(
                hostScope: HostScope(profileID: scope.profileID, installationID: "desktop", generation: host),
                generation: selection, projectID: nil, sessionID: scope.sessionID
            )
        }

        let initial = lease()
        let version = ConversationTimelineSourceVersions(lifetime: 1, revision: 10, localSubmission: 7)
        let now = Date()
        enum Transition { case normal, hiddenCopy, oldTree, temporaryFirst, reused, alreadyBound, returnToTail }

        func canResume(
            _ transition: Transition = .normal,
            captured: SessionSelectionLease = initial, target: SessionSelectionLease = initial,
            next: ConversationTimelineSourceVersions = version, delay: TimeInterval = 0
        ) -> Bool {
            let handoff = TimelineLayoutHandoff()
            handoff.attach(controller, snapshot: snapshot, lease: initial, versions: version, compact: false)
            let extra = ConversationTimelineScrollController()
            extra.prepare(snapshot)
            let otherList = UIScrollView(frame: list.frame)
            defer { otherList.removeFromSuperview() }
            func registerExtra() {
                handoff.attach(
                    extra, snapshot: snapshot, lease: initial, versions: version, compact: transition != .oldTree
                )
            }
            if transition == .hiddenCopy || transition == .reused {
                registerExtra()
                if transition == .hiddenCopy {
                    window.addSubview(otherList)
                    otherList.isHidden = true
                    extra.bind(scrollView: otherList, epoch: extra.epoch)
                } else {
                    extra.invalidate()
                }
            }
            handoff.capture(lease: captured, now: now)
            if transition == .temporaryFirst || transition == .alreadyBound || transition == .oldTree {
                registerExtra()
                if transition == .alreadyBound || transition == .oldTree {
                    window.addSubview(otherList)
                    extra.bind(scrollView: otherList, epoch: extra.epoch)
                    extra.invalidate()
                }
            }
            if transition == .returnToTail { controller.returnToTail() }
            let replacement = transition == .reused ? extra : ConversationTimelineScrollController()
            replacement.prepare(snapshot)
            handoff.attach(
                replacement, snapshot: snapshot, lease: target, versions: next, compact: true,
                now: now.addingTimeInterval(delay)
            )
            return replacement.mode == .readingHistory
        }

        XCTAssertTrue(canResume())
        XCTAssertTrue(canResume(.hiddenCopy))
        XCTAssertTrue(canResume(.oldTree))
        XCTAssertTrue(canResume(.temporaryFirst))
        XCTAssertTrue(canResume(.reused))
        XCTAssertFalse(canResume(.alreadyBound))
        XCTAssertFalse(canResume(captured: lease(selection: 3), target: lease(selection: 3)))
        XCTAssertFalse(canResume(target: lease(host: 2)))
        XCTAssertFalse(canResume(target: lease(selection: 2)))
        XCTAssertFalse(canResume(next: .init(lifetime: 2, revision: 11, localSubmission: 7)))
        XCTAssertFalse(canResume(next: .init(lifetime: 1, revision: 11, localSubmission: 11)))
        XCTAssertFalse(canResume(delay: ComposerLayoutHandoff.restoreWindow + 1))
        XCTAssertFalse(canResume(.returnToTail))
    }

    func testSingleReplyKeepsReadingAcrossCompactPadRoundTrip() async throws {
        try await exercisePadRoundTrip(reading: true)
    }

    func testReadingSurvivesResizingOldNavigationBeforeCompactPadCommit() async throws {
        try await exercisePadRoundTrip(reading: true, wrapping: true, delayedNavigation: true)
    }

    func testReadingRunningReplyWithLongDraftThroughSecondCompactPadRoundTrip() async throws {
        try await exercisePadRoundTrip(reading: true, running: true, priorRotation: true)
    }

    func testRepeatedRotationThenReadingPriorReplyAcrossCompactNavigation() async throws {
        try await exercisePadRoundTrip(reading: true, priorRotation: true)
    }

    func testRunningReplyReadingOnFirstCompactRotation() async throws {
        try await exercisePadRoundTrip(reading: true, running: true)
    }

    func testSingleReplyFollowsTailAcrossCompactPadRoundTrip() async throws {
        try await exercisePadRoundTrip(reading: false)
    }

    func testReadingAfterPriorSubmissionSurvivesCompactPadNavigation() async throws {
        try await exercisePadRoundTrip(reading: true, priorSubmission: true)
    }

    func testReflowKeepsReadingParagraphAcrossCompactPadRoundTrip() async throws {
        try await exercisePadRoundTrip(reading: true, wrapping: true)
    }

    func testReadingParagraphThatWrapsOnlyInPortraitAfterEarlierRotation() async throws {
        try await exercisePadRoundTrip(
            reading: true, running: true, delayedNavigation: true, priorRotation: true, mini: true
        )
    }

    func testReadingSurvivesLiveReplyBetweenPadResizeAndNavigationCommit() async throws {
        try await exercisePadRoundTrip(
            reading: true, running: true, delayedNavigation: true, priorRotation: true, mini: true, liveDuringResize: true
        )
    }

    func testOffscreenReplyKeepsReadingAcrossCompactPadRoundTrip() async throws {
        try await exercisePadRoundTrip(reading: true, separateRows: true)
    }

    func testLandscapeReadingReturnsWhenPortraitFitEntireConversation() async throws {
        try await exercisePadRoundTrip(reading: true, fitsPortrait: true)
    }

    func testLandscapeReadingInSeparateRowsSurvivesRepeatedPortraitFit() async throws {
        try await exercisePadRoundTrip(reading: true, separateRows: true, fitsPortrait: true)
    }

    func testLateKeyboardInsetsRestoreReadingWithoutAnotherLayoutPass() async throws {
        try await exercisePadRoundTrip(reading: true, fitsPortrait: true, delayedKeyboard: true)
    }

    func testExplicitReturnToTailCancelsReadingAfterPortraitFit() async throws {
        try await exercisePadRoundTrip(reading: true, fitsPortrait: true, returnInPortrait: true)
    }

    private func exercisePadRoundTrip(
        reading: Bool, priorSubmission: Bool = false, wrapping: Bool = false, separateRows: Bool = false,
        fitsPortrait: Bool = false, returnInPortrait: Bool = false, delayedKeyboard: Bool = false,
        running: Bool = false, delayedNavigation: Bool = false, priorRotation: Bool = false,
        mini: Bool = false, liveDuringResize: Bool = false
    ) async throws {
        let suite = "WorkbenchReading.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false, nativeHarnessFactory: { _, _ in nil }
        )
        if mini {
            let scale = ThemeStore.defaultFontScale(isPad: true, screenSize: CGSize(width: 744, height: 1_133))
            defaults.set(scale, forKey: ThemeStore.fontScaleStorageKey)
        }
        let project = makeProject(id: "rotation")
        let provider = running ? "claude" : "codex"
        var session = makeSession(
            id: "reading", projectID: project.id, title: "阅读位置", status: running ? "running" : "completed",
            source: provider, runtimeProvider: provider, resumeID: "reading", activeTurnID: running ? "turn-0" : nil
        )
        if running {
            session.rateLimit = RateLimitSummary(limitName: "Codex", primaryUsedPercent: 85, primaryResetsAt: 1_799_999_999)
        }
        let suffix = wrapping ? String(repeating: "隔着窗看街上的人行道，雨点敲着玻璃。", count: 4) : ""
        let shortCount = delayedKeyboard ? 10 : (separateRows ? 12 : 16)
        let paragraphCount = fitsPortrait ? shortCount : (wrapping ? 42 : 100)
        let paragraphs = (1...(mini ? 90 : paragraphCount)).map { index in
            if mini {
                let number = String(format: "%02d", index)
                return "第\(number)段　离线阅读样例。观察本段的位置，再留意下一段开头与输入框之间的距离。"
            }
            return "第 \(index) 段，在此阅读一条跨屏回复。" + suffix
        }
        let markerIndex = fitsPortrait ? shortCount / 2 + 1 : 23
        let marker = String(paragraphs[markerIndex].prefix(14))
        let start = Date()
        let replies = separateRows ? paragraphs : [paragraphs.joined(separator: "\n\n")]
        let history = replies.enumerated().map { index, content in
            CodexHistoryMessage(
                id: "reply-\(index)", role: "assistant", content: content,
                createdAt: start.addingTimeInterval(Double(index)),
                turnID: "turn-\(index)", itemID: "reply-\(index)", sendStatus: running ? .sending : .confirmed,
                turnLifecycle: running ? .inProgress : .completed
            )
        }
        let client = MockSessionStoreClient(projects: [project], sessions: [session], messagesResult: history)
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        store.projects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver
        store.conversationStore.setHistory(history, sessionID: session.id)
        if running {
            store.availableRuntimeProviders = ["codex", "claude"]
            store.turnSteerRuntimeProviders = ["codex", "claude"]
            store.webSocketStatus = .connected
            var draft = ComposerState()
            draft.draft = String(repeating: "olive river garden ", count: 38)
            store.saveObservedComposerDraft(draft.draftSnapshot(), for: .session(session.id))
        }
        if priorSubmission {
            store.conversationStore.appendLocalUser("继续", sessionID: session.id, clientMessageID: "earlier")
            XCTAssertGreaterThan(store.conversationStore.timelineSource(for: session.id).versions.localSubmission, 0)
        }

        // 保持同一窗口和根视图，只由工作台根据宽度提交新的导航布局。
        let root = makeWorkbenchShell(
            appStore: app, sessionStore: store, defaults: defaults,
            route: .constant(.session(id: session.id, source: .sessions)),
            interfaceIdiom: UIDevice.current.userInterfaceIdiom == .pad ? nil : .pad, sizeClass: .regular
        )
        .environment(\.accessibilityEnabled, true)
        .environment(\._accessibilityReduceMotion, true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        // 长草稿加软键盘只给横向时间线留下小块可用高度。竖屏能一次展示整段时，
        // 列表会被系统夹到顶部。两边仍为双栏，保留原生列表实例。
        let smallPad = mini ? CGSize(width: 1_133, height: 744) : CGSize(width: 1_158, height: 756)
        let wide = fitsPortrait ? CGSize(width: 1_376, height: delayedKeyboard ? 1_032 : 436) : smallPad
        let narrow = fitsPortrait ? CGSize(width: 1_032, height: 1_376) : CGSize(width: wide.height, height: wide.width)
        window.frame = CGRect(origin: .zero, size: wide)
        let controllers = NSHashTable<ConversationTimelineScrollController>.weakObjects()
        var observed: ConversationTimelineScrollController? {
            controllers.allObjects.first { controller in
                guard let list = controller.viewport.scrollView, list.window === window else { return false }
                return isViewEffectivelyVisible(list, within: window)
            }
        }
        let savedObserver = ConversationTimelineView.testingRowObserver
        ConversationTimelineView.testingRowObserver = { _, controller in controllers.add(controller) }
        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            ConversationTimelineView.testingRowObserver = savedObserver
            store.disconnectWebSocket()
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        func markerY(in list: UICollectionView) -> CGFloat? {
            var stack: [UIView] = list.visibleCells
            while let view = stack.popLast() {
                guard !view.isHidden, view.alpha > 0.01 else { continue }
                guard let text = view as? MessageTextView else {
                    stack.append(contentsOf: view.subviews)
                    continue
                }
                let range = (text.text as NSString).range(of: marker)
                guard range.location != NSNotFound else { continue }
                let glyphs = text.layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let rect = text.layoutManager.boundingRect(forGlyphRange: glyphs, in: text.textContainer)
                if !rect.isEmpty { return text.convert(rect, to: list).midY }
            }
            return nil
        }

        func button() -> NSObject? {
            findAccessibilityElement(identifier: "conversation.returnToTail", in: window)
        }

        // 每次重新取当前控制器和真实列表，容器切换后旧列表的 offset 不再代表屏幕。
        // 等待几何稳定时不要求某个滚动模式，保证回底故障时仍能同时检验竖屏和回横。
        func settled(
            _ size: CGSize, _ stage: String, sidebar: Bool? = nil, initialPresentation: Bool = false
        ) async throws -> UICollectionView {
            // 首次挂载工作台可能占去大部分等待时间。首屏就绪和后续连续
            // 8 次几何稳定分别计时，换列表、布局抖动均不重置稳定期截止时间。
            let readyDeadline = ContinuousClock.now + .seconds(6)
            var stabilityDeadline: ContinuousClock.Instant?
            var samples = 0
            var last: [CGFloat] = []
            weak var lastList: UICollectionView?
            var lastFrame: CGRect = .zero
            var stable = 0
            while ContinuousClock.now < (stabilityDeadline ?? readyDeadline) {
                try await Task.sleep(for: .milliseconds(30))
                window.frame = CGRect(origin: .zero, size: size)
                host.view.frame = window.bounds
                window.layoutIfNeeded()
                guard let controller = observed, controller.isReadable, !controller.isInteracting,
                      let list = controller.viewport.scrollView as? UICollectionView,
                      list.window === window, isViewEffectivelyVisible(list, within: window),
                      !conversationTimelineIsStabilizing(in: window),
                      let layout = list.collectionViewLayout as? ConversationTimelineCollectionLayout else {
                    stable = 0
                    continue
                }
                let frame = list.convert(list.bounds, to: window)
                lastFrame = frame
                let viewport = list.bounds.inset(by: list.adjustedContentInset)
                let height = layout.collectionViewContentSize.height
                guard abs(window.bounds.width - size.width) < 1, abs(window.bounds.height - size.height) < 1,
                      (frame.minX >= WorkbenchSidebarSurfaceMetrics.overlayWidth - 2) == (sidebar ?? (size == wide || fitsPortrait)),
                      abs(frame.maxX - size.width) < 2, viewport.height > (fitsPortrait ? 100 : 200),
                      height > 400, fitsPortrait || height - viewport.height > 600,
                      abs(height - list.contentSize.height) < 1 else {
                    stable = 0
                    continue
                }
                if initialPresentation && stabilityDeadline == nil {
                    stabilityDeadline = ContinuousClock.now + .seconds(6)
                }
                samples += 1
                let values = [viewport.width, viewport.height, viewport.minY, height].map { ($0 * 2).rounded() / 2 }
                stable = lastList === list && last == values ? stable + 1 : 1
                lastList = list
                last = values
                if stable >= 8 { return list }
            }
            let reason = "\(stage) 时间线未稳定，合格采样 \(samples) 次，连续稳定 \(stable)/8，列表 \(lastFrame)，视口和内容 \(last)"
            XCTFail(reason)
            return try XCTUnwrap(observed?.viewport.scrollView as? UICollectionView, stage)
        }

        func checkTail(_ list: UICollectionView, _ stage: String) {
            XCTAssertEqual(observed?.mode, .followingTail, stage)
            XCTAssertLessThanOrEqual(distanceFromBottom(list), 4, stage)
            XCTAssertEqual(observed?.isTailVisible, true, stage)
            XCTAssertNil(button(), stage)
        }

        func checkReading(_ list: UICollectionView, _ stage: String) {
            let viewport = list.bounds.inset(by: list.adjustedContentInset)
            let delta = list.contentSize.height - viewport.maxY
            let detail = "\(stage) 范围 \(list.contentSize.height - viewport.height)，离顶 \(viewport.minY)，离底 \(delta)"
            XCTAssertEqual(observed?.mode, .readingHistory, detail)
            XCTAssertGreaterThan(delta, 120, detail)
            XCTAssertTrue(markerY(in: list).map { (viewport.minY...viewport.maxY).contains($0) } == true, detail)
            XCTAssertNotNil(button(), detail)
        }

        var list = try await settled(wide, "初次横屏", initialPresentation: true)
        checkTail(list, "初次横屏")
        if priorRotation {
            checkTail(try await settled(narrow, "先转竖屏"), "先转竖屏")
            list = try await settled(wide, "首次恢复横屏")
            checkTail(list, "首次恢复横屏")
        }
        if delayedKeyboard {
            // M5 全屏中，列表已经横置，底部的键盘与 858 字草稿才先后结算。
            // 内容未变，不会再有一轮消息更新替本轮恢复位置。
            let view = try XCTUnwrap(list.delegate as? ConversationTimelineCollectionViewController)
            let controller = try XCTUnwrap(observed)
            func coverBottom(_ points: CGFloat) {
                var next = list.contentInset
                next.bottom = points
                view.applyContentInsetsIfNeeded(next, scrollController: controller)
            }
            coverBottom(814)
            let readingOffset: CGFloat = 102
            view.scrollViewWillBeginDragging(list)
            list.setContentOffset(CGPoint(x: 0, y: readingOffset - list.adjustedContentInset.top), animated: false)
            view.scrollViewDidScroll(list)
            view.scrollViewDidEndDragging(list, willDecelerate: false)
            XCTAssertEqual(controller.mode, .readingHistory)
            for round in 1...2 {
                let portrait = try await settled(narrow, "竖屏")
                XCTAssertTrue(portrait === list)
                XCTAssertLessThanOrEqual(list.contentSize.height, list.bounds.inset(by: list.adjustedContentInset).height)
                let landscape = try await settled(wide, "转回横屏")
                XCTAssertTrue(landscape === list)
                coverBottom(427)
                XCTAssertEqual(list.bounds.inset(by: list.adjustedContentInset).minY, 0, accuracy: 1)
                coverBottom(814)
                let viewport = list.bounds.inset(by: list.adjustedContentInset)
                XCTAssertGreaterThan(list.contentSize.height - viewport.height, readingOffset)
                XCTAssertEqual(viewport.minY, readingOffset, accuracy: 1, "第 \(round) 次转回后，不能等下次转屏才恢复读点")
                XCTAssertEqual(controller.mode, .readingHistory)
            }
            return
        }
        var originalLineY: CGFloat?
        if reading {
            let viewport = list.bounds.inset(by: list.adjustedContentInset)
            let delegate = try XCTUnwrap(list.delegate)
            delegate.scrollViewWillBeginDragging?(list)
            await Task.yield()
            if separateRows {
                if !fitsPortrait { XCTAssertNil(markerY(in: list)) }
                let layout = try XCTUnwrap(list.collectionViewLayout as? ConversationTimelineCollectionLayout)
                let message = try XCTUnwrap(store.conversationStore.messages(for: session.id).first {
                    $0.content.contains(marker)
                })
                let id = ConversationTimelineItem.message(message).id
                let row = try XCTUnwrap(layout.frame(forItemID: id))
                list.setContentOffset(CGPoint(x: 0, y: row.minY - list.adjustedContentInset.top), animated: false)
                list.layoutIfNeeded()
                await Task.yield()
            }
            let y = try XCTUnwrap(markerY(in: list)) - viewport.height / 3
            XCTAssertGreaterThan(y, 120, "避开顶部加载历史入口")
            list.setContentOffset(CGPoint(x: list.contentOffset.x, y: y - list.adjustedContentInset.top), animated: false)
            delegate.scrollViewDidScroll?(list)
            delegate.scrollViewDidEndDragging?(list, willDecelerate: false)
            let before = try await settled(wide, "上翻后")
            checkReading(before, "上翻后")
            guard observed?.mode == .readingHistory, distanceFromBottom(before) > 120 else { return }
            if fitsPortrait || mini {
                originalLineY = try XCTUnwrap(markerY(in: before)) - before.bounds.inset(by: before.adjustedContentInset).minY
            }
        }

        let wideHeight = list.contentSize.height
        var turns = [(narrow, "竖屏"), (wide, "恢复横屏")]
        if fitsPortrait, !returnInPortrait {
            turns.append(contentsOf: [(narrow, "再次竖屏"), (wide, "再次横屏")])
        }
        func transitionGate(in controller: UIViewController) -> WorkbenchLayoutModeCommitGate? {
            if let observer = controller as? WorkbenchSizeTransitionObserver.Controller { return observer.gate }
            for child in controller.children {
                if let gate = transitionGate(in: child) { return gate }
            }
            return nil
        }

        for (size, stage) in turns {
            if delayedNavigation {
                // UIKit 先按新窗口尺寸布局旧导航，结束转场后才允许切换容器。
                let gate = try XCTUnwrap(transitionGate(in: host))
                XCTAssertTrue(gate.hostView?.window === window)
                let finish = gate.sizeTransitionWillBegin()
                let intermediate = try await settled(size, "切换前" + stage, sidebar: false)
                XCTAssertEqual(observed?.mode, .readingHistory)
                XCTAssertGreaterThan(distanceFromBottom(intermediate), 120)
                if liveDuringResize && size == narrow {
                    let appended = "转向期间到来的新回复"
                    let metadata = AgentEventMetadata(
                        seq: 1, sessionID: session.id, turnID: "turn-0", itemID: "live-suffix",
                        messageID: "stream-update", clientMessageID: nil, revision: 1, createdAt: Date()
                    )
                    store.conversationStore.applyAssistantDelta(
                        AgentDelta(text: appended, role: .assistant, kind: .message),
                        metadata: metadata, fallbackSessionID: session.id
                    )
                    let updated = try await settled(size, "转屏中追加消息", sidebar: false)
                    XCTAssertTrue(updated === intermediate)
                    XCTAssertEqual(store.conversationStore.messages(for: session.id).last?.content, appended)
                }
                finish()
            }
            let current = try await settled(size, stage)
            if mini, size == narrow {
                XCTAssertGreaterThan(current.contentSize.height, wideHeight * 1.3, "竖屏每段应由一行折为两行")
            }
            if fitsPortrait, size == narrow {
                let area = current.bounds.inset(by: current.adjustedContentInset)
                XCTAssertLessThanOrEqual(current.contentSize.height, area.height)
                XCTAssertEqual(observed?.mode, .readingHistory)
                XCTAssertTrue(current === list)
                XCTAssertNotNil(markerY(in: current))
                if returnInPortrait {
                    let action = try XCTUnwrap(button(), "整篇可见时也能明确回底")
                    XCTAssertTrue(action.accessibilityActivate())
                    let returned = try await settled(narrow, "竖屏主动回底")
                    checkTail(returned, "竖屏主动回底")
                }
            } else if reading, !returnInPortrait {
                checkReading(current, stage)
                if let originalLineY, !mini || size == wide {
                    let lineY = try XCTUnwrap(markerY(in: current)) - current.bounds.inset(by: current.adjustedContentInset).minY
                    XCTAssertEqual(lineY, originalLineY, accuracy: 3, stage)
                }
            } else {
                checkTail(current, stage)
            }
        }
        if reading, !returnInPortrait {
            let action = try XCTUnwrap(button(), "回横后应仍可主动返回末尾")
            XCTAssertTrue(action.accessibilityActivate())
            let returned = try await settled(wide, "主动回底")
            checkTail(returned, "主动回底")
        }
    }
}
