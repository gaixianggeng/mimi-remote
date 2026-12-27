import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

extension ConversationScrollStabilityTests {
    private func makeLayoutAndCollectionView(
        width: CGFloat = 402,
        height: CGFloat = 874,
        contentInset: UIEdgeInsets = .zero
    ) -> (ConversationTimelineCollectionLayout, UICollectionView) {
        let layout = ConversationTimelineCollectionLayout()
        let collectionView = UICollectionView(
            frame: CGRect(x: 0, y: 0, width: width, height: height),
            collectionViewLayout: layout
        )
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.contentInset = contentInset
        return (layout, collectionView)
    }

    private func makeItem(
        id: String,
        contentHash: Int = 1,
        estimatedHeight: CGFloat = 96,
        minimumHeight: CGFloat = 44
    ) -> ConversationTimelineLayoutItem {
        ConversationTimelineLayoutItem(
            id: id,
            contentHash: contentHash,
            estimatedHeight: estimatedHeight,
            minimumHeight: minimumHeight,
            anchorMessageIDs: []
        )
    }

    private func applySelfSizing(
        layout: ConversationTimelineCollectionLayout,
        index: Int,
        measuredHeight: CGFloat,
        width: CGFloat = 402
    ) -> UICollectionViewLayoutInvalidationContext? {
        let indexPath = IndexPath(item: index, section: 0)
        guard let original = layout.layoutAttributesForItem(at: indexPath) else { return nil }
        let preferred = (original.copy() as? UICollectionViewLayoutAttributes) ?? original
        preferred.size = CGSize(width: width, height: measuredHeight)
        guard layout.shouldInvalidateLayout(
            forPreferredLayoutAttributes: preferred,
            withOriginalAttributes: original
        ) else {
            return nil
        }
        return layout.invalidationContext(
            forPreferredLayoutAttributes: preferred,
            withOriginalAttributes: original
        )
    }

    func testNotificationSpaceTracksPrependAndDisappearsWhenReadingOlderMessages() {
        let (layout, list) = makeLayoutAndCollectionView(
            height: 800, contentInset: UIEdgeInsets(top: 60, left: 0, bottom: 140, right: 0)
        )
        let rows = [makeItem(id: "prior", estimatedHeight: 900), makeItem(id: "reply", estimatedHeight: 100)]
        layout.update(items: rows, tailSentinelHeight: 8, layoutToken: 1)
        layout.reserveNotificationPosition(rowID: "reply", offset: 0)
        XCTAssertEqual(layout.collectionViewContentSize.height, 1500)

        layout.update(items: [makeItem(id: "older", estimatedHeight: 200)] + rows, tailSentinelHeight: 8, layoutToken: 1)
        list.contentOffset.y = 1040
        layout.releaseNotificationPositionIfScrolledAway()
        XCTAssertEqual(layout.collectionViewContentSize.height, 1700, "轻触不能把短回复拉回列表底部")
        list.contentOffset.y = 400
        layout.releaseNotificationPositionIfScrolledAway()
        XCTAssertEqual(layout.collectionViewContentSize.height, 1208, "已上翻时不能在历史末尾留下额外空白")
    }

    func testPersistentHeightCacheRetainsMeasuredTallRowAfterPrependAndUpdates() {
        let (layout, collectionView) = makeLayoutAndCollectionView()
        let initialItems = (0..<10).map { makeItem(id: "row-\($0)", estimatedHeight: 96) }
        layout.update(items: initialItems, tailSentinelHeight: 44, layoutToken: 1)

        let context = applySelfSizing(layout: layout, index: 5, measuredHeight: 3062)
        XCTAssertNotNil(context)
        XCTAssertTrue(layout.hasExactHeight(forItemID: "row-5"))
        XCTAssertEqual(layout.frame(forItemID: "row-5")?.height ?? 0, 3062, accuracy: 0.1)

        // 前插 24 条历史行后，已测过的超长行必须继续保持 3062pt，绝不能退回 96pt 估高。
        let prepended = (0..<24).map { makeItem(id: "old-\($0)", estimatedHeight: 84) } + initialItems
        layout.update(items: prepended, tailSentinelHeight: 44, layoutToken: 1)

        XCTAssertTrue(layout.hasExactHeight(forItemID: "row-5"))
        XCTAssertEqual(layout.frame(forItemID: "row-5")?.height ?? 0, 3062, accuracy: 0.1)

        // 仅当内容哈希变化时才标记待重测，但仍保留上次实测高度作为平滑初值，避免高度瞬间塌陷。
        var mutated = prepended
        mutated[29] = makeItem(id: "row-5", contentHash: 2, estimatedHeight: 96)
        layout.update(items: mutated, tailSentinelHeight: 44, layoutToken: 1)
        XCTAssertFalse(layout.hasExactHeight(forItemID: "row-5"))
        XCTAssertEqual(layout.frame(forItemID: "row-5")?.height ?? 0, 3062, accuracy: 0.1)
        XCTAssertTrue(collectionView.collectionViewLayout === layout)
    }

    func testStaticEstimatesOfUnmeasuredRowsAreUnaffectedByTallSibling() {
        let (layout, collectionView) = makeLayoutAndCollectionView()
        let items = (0..<30).map { makeItem(id: "row-\($0)", estimatedHeight: 88) }
        layout.update(items: items, tailSentinelHeight: 44, layoutToken: 1)

        let context = applySelfSizing(layout: layout, index: 20, measuredHeight: 3062)
        XCTAssertNotNil(context)
        XCTAssertEqual(layout.frame(forItemAt: 20)?.height ?? 0, 3062, accuracy: 0.1)

        for index in 0..<30 where index != 20 {
            XCTAssertFalse(layout.hasExactHeight(forItemID: "row-\(index)"))
            XCTAssertEqual(layout.frame(forItemAt: index)?.height ?? 0, 88, accuracy: 0.1)
        }
        XCTAssertTrue(collectionView.collectionViewLayout === layout)
    }

    private func timelineEstimate(_ item: ConversationTimelineItem) -> CGFloat {
        ConversationTimelineView.estimatedRowHeight(
            for: item, hasTimestamp: false, insets: EdgeInsets(), minimumHeight: 0
        )
    }

    func testTimelineEstimateTracksUnicodeAndSplitMarkersAcrossCopies() {
        let prefix = String(repeating: "👩🏽‍💻", count: 23)
        let original = ConversationMessage(role: .assistant, content: prefix + "e")
        var reply = original
        XCTAssertEqual(timelineEstimate(.message(original)), 54)
        reply.appendContent("\u{301}")
        XCTAssertEqual(timelineEstimate(.message(reply)), 54)
        let decomposed = reply
        reply.content = prefix + "é"
        XCTAssertEqual(reply.content, decomposed.content)
        XCTAssertNotEqual(reply.contentByteCount, decomposed.contentByteCount)
#if DEBUG
        XCTAssertTrue(decomposed.hasCachedTimelineTextMetricsForTesting)
        XCTAssertFalse(reply.hasCachedTimelineTextMetricsForTesting)
#endif
        XCTAssertEqual(timelineEstimate(.processMessage(reply)), 54)

        reply.appendContent("!")
        XCTAssertEqual(timelineEstimate(.message(reply)), 76)
        reply.appendContent("[")
        XCTAssertEqual(timelineEstimate(.message(reply)), 296)
        XCTAssertEqual(timelineEstimate(.message(original)), 54)
        XCTAssertEqual(timelineEstimate(.message(decomposed)), 54)
        reply.content = "agentd-history-media:/"
        XCTAssertEqual(timelineEstimate(.message(reply)), 54)
        reply.appendContent("/")
        XCTAssertEqual(timelineEstimate(.message(reply)), 274)
        reply.content = "AGENTD-HISTORY-MEDIA://"
        XCTAssertEqual(timelineEstimate(.message(reply)), 54)
    }

    func testTimelineEstimateSurvivesSameIDReplacementAndReselection() throws {
        let plain = ConversationMessage(role: .assistant, content: "xx")
        let image = ConversationMessage(id: plain.id, role: .assistant, content: "![", createdAt: plain.createdAt)
        XCTAssertEqual(plain.contentRevision, image.contentRevision)
        XCTAssertEqual(plain.contentByteCount, image.contentByteCount)
        let cache = ConversationTimelineItemCache()
        let a = ScopedSessionID(profileID: "test", sessionID: "a")
        let b = ScopedSessionID(profileID: "test", sessionID: "b")
        func estimate(_ message: ConversationMessage, in scope: ScopedSessionID) throws -> CGFloat {
            let snapshot = cache.snapshot(from: [message], scope: scope)
            return timelineEstimate(try XCTUnwrap(snapshot.rows.first))
        }
        XCTAssertEqual(try estimate(plain, in: a), 54)
        XCTAssertEqual(try estimate(image, in: a), 274)
        XCTAssertEqual(try estimate(plain, in: b), 54)
        XCTAssertEqual(try estimate(image, in: a), 274)
    }

    func testTimelineEstimateCapsUnicodeLinesButFindsImagesBeyondTheCap() {
        var reply = ConversationMessage(role: .assistant, content: String(repeating: "👩🏽‍💻", count: 840))
        XCTAssertEqual(timelineEstimate(.message(reply)), 802)
        reply.appendContent("字")
        XCTAssertEqual(timelineEstimate(.message(reply)), 824)
        reply.appendContent(String(repeating: "x", count: 5000) + "![alt](image)")
        XCTAssertEqual(timelineEstimate(.message(reply)), 1044)
    }

    func testTimelineEstimateUsesCurrentAttachmentsAndLayout() {
        var message = ConversationMessage(role: .user, content: "", turnPayload: .init(input: [.text("x")]))
        XCTAssertEqual(timelineEstimate(.message(message)), 54)
        message.turnPayload?.input = [.localImage(path: "sample.png")]
        XCTAssertEqual(timelineEstimate(.message(message)), 214)
        message.turnPayload?.input += Array(repeating: .image(url: "sample"), count: 4)
        XCTAssertEqual(timelineEstimate(.message(message)), 694)
        message.turnPayload = nil
        let insets = EdgeInsets(top: 3, leading: 8, bottom: 5, trailing: 8)
        XCTAssertEqual(ConversationTimelineView.estimatedRowHeight(
            for: .message(message), hasTimestamp: true, insets: insets, minimumHeight: 44
        ), 90)
        XCTAssertEqual(ConversationTimelineView.estimatedRowHeight(
            for: .processMessage(message), hasTimestamp: false, insets: insets, minimumHeight: 100
        ), 100)
    }

    func testTimelineBatchDifferenceSkipsStableIDsAndRejectsDuplicates() throws {
        func difference(_ old: [String], _ new: [String], ready: Bool = true) -> CollectionDifference<String>? {
            ConversationTimelineCollectionViewController.batchDifference(from: old, to: new, idsChanged: old != new) {
                XCTAssertNotEqual(old, new, "仅正文改变时不应检查批更新条件")
                return ready
            }
        }
        let before = ["a", "b"]
        let after = ["c", "a"]
        XCTAssertNil(difference(before, before))
        XCTAssertNil(difference(before, after, ready: false))
        XCTAssertNil(difference(["a", "a"], after))
        XCTAssertNil(difference(before, ["c", "c"]))
        let diff = try XCTUnwrap(difference(before, after))
        XCTAssertEqual(before.applying(diff), after)
    }

    func testTimelineEstimateStreamingTimingComparison() {
        // 对照旧版无附件行的完整正文扫描。预热历史行，每轮只追加最后一条消息。
        func uncached(_ message: ConversationMessage) -> CGFloat {
            let lines = max(1, min(36, (message.content.count + 23) / 24))
            let image = message.content.contains("![") || message.content.contains("agentd-history-media://")
            return CGFloat(lines) * 22 + 32 + (image ? 220 : 0)
        }
        let text = String(repeating: "长会话 e\u{301} 👨‍👩‍👧‍👦\r\n", count: 128)
        let history = (0..<96).map { index in
            let marker = ["", "![", "agentd-history-media://"][index % 3]
            return ConversationMessage(role: .assistant, content: "\(index) \(text)\(marker)")
        }
        XCTAssertEqual(history.map(uncached), history.map { timelineEstimate(.message($0)) })
#if DEBUG
        XCTAssertTrue(history.allSatisfy { $0.hasCachedTimelineTextMetricsForTesting })
#endif
        var reply = ConversationMessage(role: .assistant, content: String(repeating: "a", count: 23))
        var samples = ["iteration,uncached_ns,cached_ns"]
        for (index, delta) in ["e", "\u{301}", "!", "[", "图", "]", "(", ")"].enumerated() {
            reply.appendContent(delta)
            let messages = history + [reply]
            let start = DispatchTime.now().uptimeNanoseconds
            let expected = messages.map(uncached)
            let middle = DispatchTime.now().uptimeNanoseconds
            let actual = messages.map { timelineEstimate(.message($0)) }
            let end = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(actual, expected)
            samples.append("\(index),\(middle - start),\(end - middle)")
        }
        let attachment = XCTAttachment(string: samples.joined(separator: "\n"))
        attachment.name = "timeline-row-estimates"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testUpwardSelfSizingAboveViewportAtomicallyCompensatesContentOffset() {
        let (layout, collectionView) = makeLayoutAndCollectionView(height: 800)
        let items = (0..<30).map { makeItem(id: "row-\($0)", estimatedHeight: 100) }
        layout.update(items: items, tailSentinelHeight: 44, layoutToken: 1)
        layout.isTailPinned = false
        layout.isUserScrolling = false
        collectionView.contentOffset = CGPoint(x: 0, y: 1500)

        // 第 5 行完全在视口上方（500..600 < 1500），从 100 涨到 3062 必须原子补偿 +2962pt。
        let context = applySelfSizing(layout: layout, index: 5, measuredHeight: 3062)
        XCTAssertEqual(context?.contentSizeAdjustment.height ?? 0, 2962, accuracy: 0.1)
        XCTAssertEqual(context?.contentOffsetAdjustment.y ?? 0, 2962, accuracy: 0.1)
        XCTAssertEqual(layout.frame(forItemAt: 15)?.minY ?? 0, 1500 + 2962, accuracy: 0.1)
    }

    func testStraddlingTopRowDefersToReadingLineWhenActive() {
        let (layout, collectionView) = makeLayoutAndCollectionView(height: 800)
        let items = (0..<20).map { makeItem(id: "row-\($0)", estimatedHeight: 200) }
        layout.update(items: items, tailSentinelHeight: 44, layoutToken: 1)
        layout.isTailPinned = false
        layout.isUserScrolling = false
        // 第 5 行位于 1000..1200，跨过视口上沿 1100。
        collectionView.contentOffset = CGPoint(x: 0, y: 1100)

        layout.hasActiveReadingLineAnchor = true
        let deferred = applySelfSizing(layout: layout, index: 5, measuredHeight: 500)
        XCTAssertEqual(deferred?.contentOffsetAdjustment.y ?? 0, 0, accuracy: 0.1)

        // 第 4 行位于 800..1000，重测为跨顶行且无 ReadingLine 时，首次实测应自动补偿偏移。
        layout.hasActiveReadingLineAnchor = false
        collectionView.contentOffset = CGPoint(x: 0, y: 900)
        let compensated = applySelfSizing(layout: layout, index: 4, measuredHeight: 450)
        XCTAssertEqual(compensated?.contentOffsetAdjustment.y ?? 0, 250, accuracy: 0.1)
    }

    func testTailPinnedSelfSizingKeepsViewportAnchoredAtBottom() throws {
        let (layout, collectionView) = makeLayoutAndCollectionView(
            height: 800,
            contentInset: UIEdgeInsets(top: 100, left: 0, bottom: 120, right: 0)
        )
        let items = (0..<20).map { makeItem(id: "row-\($0)", estimatedHeight: 100) }
        layout.update(items: items, tailSentinelHeight: ConversationMetrics.timelineTailSentinelHeight, layoutToken: 1)
        let last = try XCTUnwrap(layout.frame(forItemID: "row-19"))
        let tail = try XCTUnwrap(layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 1)))
        XCTAssertEqual(tail.frame.minY, last.maxY, accuracy: 0.1)
        XCTAssertEqual(tail.frame.height, 8, accuracy: 0.1)
        XCTAssertEqual(layout.collectionViewContentSize.height, tail.frame.maxY, accuracy: 0.1)
        layout.isTailPinned = true
        layout.isUserScrolling = false
        let initialMax = layout.collectionViewContentSize.height - 800 + 120
        collectionView.contentOffset = CGPoint(x: 0, y: initialMax)

        let context = applySelfSizing(layout: layout, index: 19, measuredHeight: 360)
        XCTAssertEqual(context?.contentOffsetAdjustment.y ?? 0, 260, accuracy: 0.1)
    }

    func testTargetContentOffsetAppliesAndClampsPendingPrependOffset() {
        let (layout, collectionView) = makeLayoutAndCollectionView(
            height: 800,
            contentInset: UIEdgeInsets(top: 118, left: 0, bottom: 143, right: 0)
        )
        let items = (0..<30).map { makeItem(id: "row-\($0)", estimatedHeight: 100) }
        layout.update(items: items, tailSentinelHeight: 44, layoutToken: 1)

        layout.pendingTargetOffsetY = 1420
        let exact = layout.targetContentOffset(forProposedContentOffset: CGPoint(x: 0, y: 200))
        XCTAssertEqual(exact.y, 1420, accuracy: 0.1)

        layout.pendingTargetOffsetY = -500
        let clampedMin = layout.targetContentOffset(forProposedContentOffset: .zero)
        XCTAssertEqual(clampedMin.y, -118, accuracy: 0.1)

        layout.pendingTargetOffsetY = 99_999
        let clampedMax = layout.targetContentOffset(forProposedContentOffset: .zero)
        let expectedMax = layout.collectionViewContentSize.height - 800 + 143
        XCTAssertEqual(clampedMax.y, expectedMax, accuracy: 0.1)
    }

    func testFramesApproximatelyEqualToleratesLargeOffsetFloatULPAndRejectsRealResize() {
        let base = CGRect(x: 0, y: 0, width: 402, height: 874)
        let largeOffset: CGFloat = 20_480.333333333332
        let ulpDriftedHeight = (largeOffset + base.height) - largeOffset
        let drifted = CGRect(x: 0, y: 0, width: 402, height: ulpDriftedHeight)
        XCTAssertTrue(ConversationTimelineViewport.framesApproximatelyEqual(base, drifted))

        let subPixel = CGRect(x: 0, y: 0.25, width: 402, height: 874.25)
        XCTAssertTrue(ConversationTimelineViewport.framesApproximatelyEqual(base, subPixel))

        let resized = CGRect(x: 0, y: 0, width: 402, height: 876)
        XCTAssertFalse(ConversationTimelineViewport.framesApproximatelyEqual(base, resized))
    }

    func testReadingLineRecoversNearestNonEmptyParagraphWhenReadingPointHitsBlankLine() throws {
        let windowScene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: windowScene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 420)

        let container = UIView(frame: window.bounds)
        let scrollView = UIScrollView(frame: window.bounds)
        scrollView.contentSize = CGSize(width: 390, height: 2400)
        container.addSubview(scrollView)
        let rootVC = UIViewController()
        rootVC.view = container
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let messageID = UUID()
        let cell = UICollectionViewCell(frame: CGRect(x: 0, y: 0, width: 390, height: 1200))
        let marker = ConversationHistoryAnchorView.MarkerView(frame: cell.contentView.bounds)
        marker.messageIDs = [messageID]
        cell.contentView.addSubview(marker)

        let suiteName = "ConversationTimelineCollectionLayoutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tokens = ThemeStore(defaults: defaults).tokens(for: .light)
        let textView = MessageTextView()
        let style = MessageTextStyle(
            markdown: MarkdownStyle.make(
                role: .assistant,
                colorScheme: .light,
                fontScale: 1,
                tokens: tokens
            ),
            fontPreset: .system,
            codeFontPreset: .systemMono
        )
        let initialBody = "第一段引导内容。\n\n\n\n\n\n\n\n\n\n\n\n\n第二段唯一锚点句子，用于验证空行回退。"
        textView.apply(content: .plain(initialBody), style: style)
        let measured = textView.measuredSize(width: 350, fillsWidth: true)
        textView.frame = CGRect(x: 20, y: 20, width: 350, height: measured.height)
        cell.contentView.addSubview(textView)
        scrollView.addSubview(cell)
        container.layoutIfNeeded()

        let viewport = ConversationTimelineViewport()
        viewport.bind(scrollView)
        viewport.bindAnchorView([messageID], marker)
        viewport.updateAnchorFrame([messageID], cell.convert(cell.bounds, to: nil))

        let anchor = try XCTUnwrap(viewport.captureVisibleAnchor(preferText: true))
        XCTAssertTrue(anchor.hasReadingLine, "阅读线落入多空行间距时应自动回退到就近非空段落")

        // 在同一消息开头前插多段正文，模拟历史补齐；ReadingLine 必须准确计算出位移。
        let enrichedBody = "新增前缀一。\n\n新增前缀二。\n\n新增前缀三。\n\n" + initialBody
        textView.apply(content: .plain(enrichedBody), style: style)
        let enrichedSize = textView.measuredSize(width: 350, fillsWidth: true)
        textView.frame = CGRect(x: 20, y: 20, width: 350, height: enrichedSize.height)
        container.layoutIfNeeded()

        let corrected = try XCTUnwrap(viewport.correctedOffset(for: anchor))
        XCTAssertGreaterThan(corrected, 40, "前插正文后应按原阅读句给出正向位移补偿")
    }

    func testDockedPadTimelineEndsAtComposerAcrossNavigationFrameChanges() {
        let window = CGRect(x: 0, y: 0, width: 1158, height: 756)
        func inset(_ frame: CGRect, requested: CGFloat, bottom: CGFloat) -> CGFloat {
            ConversationTimelineCollectionInsets.resolvedBottom(
                requested: requested, viewFrameInWindow: frame, windowBounds: window, visibleBottomInWindow: bottom
            )
        }
        // 首次聚焦、导航已经在键盘处截止、回横导航越界时，时间线都要停在输入卡上方 12pt。
        let initial = CGRect(x: 300, y: 0, width: 858, height: 736)
        let shortened = CGRect(x: 300, y: 0, width: 858, height: 386)
        let rotated = CGRect(x: 300, y: 96, width: 858, height: 800)
        XCTAssertEqual(inset(initial, requested: 546, bottom: 210), 526)
        XCTAssertEqual(inset(shortened, requested: 176, bottom: 210), 176)
        XCTAssertEqual(inset(rotated, requested: 706, bottom: 210), 686)
        XCTAssertEqual(inset(rotated, requested: 767, bottom: 149), 747, "长草稿也不重复扣底部安全区")
        XCTAssertEqual(inset(shortened, requested: 0, bottom: 400), 0)
    }

    func testBottomContentInsetDropsKeyboardAreaAlreadyRemovedFromViewFrame() {
        let window = CGRect(x: 0, y: 0, width: 402, height: 874)

        // 键盘 308pt + 输入区 114pt：键盘避让已把时间线视图压到 y=566，应只保留输入区的 114pt。
        XCTAssertEqual(
            ConversationTimelineCollectionInsets.resolvedBottom(
                requested: 422,
                viewFrameInWindow: CGRect(x: 0, y: 0, width: 402, height: 566),
                windowBounds: window
            ),
            114,
            accuracy: 0.1
        )
        // 键盘收起时视图铺到窗口底边，输入区/底边安全区完整保留。
        XCTAssertEqual(
            ConversationTimelineCollectionInsets.resolvedBottom(
                requested: 148,
                viewFrameInWindow: window,
                windowBounds: window
            ),
            148,
            accuracy: 0.1
        )
        // 主动 ignoresSafeArea(.keyboard) 的路径中视图延伸进键盘区域，不能再扣除键盘高度。
        XCTAssertEqual(
            ConversationTimelineCollectionInsets.resolvedBottom(
                requested: 422,
                viewFrameInWindow: window,
                windowBounds: window
            ),
            422,
            accuracy: 0.1
        )
        // 视图底边高于窗口底边的距离超过请求的 inset 时不会得到负值。
        XCTAssertEqual(
            ConversationTimelineCollectionInsets.resolvedBottom(
                requested: 114,
                viewFrameInWindow: CGRect(x: 0, y: 0, width: 402, height: 566),
                windowBounds: window
            ),
            0,
            accuracy: 0.1
        )
        XCTAssertEqual(
            ConversationTimelineCollectionInsets.resolvedBottom(
                requested: 0,
                viewFrameInWindow: CGRect(x: 0, y: 0, width: 402, height: 400),
                windowBounds: window
            ),
            0,
            accuracy: 0.1
        )
        // 视图超出窗口底边（如 overscroll 外延）时不能放大原有 inset。
        XCTAssertEqual(
            ConversationTimelineCollectionInsets.resolvedBottom(
                requested: 148,
                viewFrameInWindow: CGRect(x: 0, y: 0, width: 402, height: 900),
                windowBounds: window
            ),
            148,
            accuracy: 0.1
        )
    }
}
