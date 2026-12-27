import UIKit

/// 只读取 List 的实际布局并保存可见消息标记，不持有滚动策略、监听或异步任务。
@MainActor
final class ConversationTimelineViewport {
#if DEBUG
    static var testingFrameObserver: ((UUID, CGRect) -> Void)?
    static var testingSelectionObserver: ((UUID, CGRect) -> Void)?
    static var testingViewObserver: ((UUID, UIView) -> Void)?
#endif

    struct Anchor {
        fileprivate(set) var candidates: [(id: UUID, frame: CGRect)]
        fileprivate var paragraph: Paragraph?

        var hasReadingLine: Bool { paragraph?.line != nil }
        @MainActor var readingLineY: CGFloat? { paragraph?.line?.screenY }
    }

    fileprivate struct Paragraph {
        let messageID: UUID
        weak var view: MessageTextView?
        let revision: UInt
        let minY: CGFloat
        var line: ReadingLine?
    }

    /// 多个 Markdown 段落可能共用同一文本框。用可见行附近的一小段原文在换版后找回这一行。
    @MainActor
    fileprivate final class ReadingLine {
        private let context: String
        private let characterOffset: Int
        let screenY: CGFloat
        private weak var resolvedView: MessageTextView?

        // 同一轮布局会多次问询偏移。每个文本视图只在正文或排版宽度改变后重新匹配。
        private enum Location {
            case missing, ambiguous, line(CGFloat)
        }

        private struct Match {
            weak var view: MessageTextView?
            let revision: UInt
            let width: CGFloat
            let location: Location
        }
        private var matches: [ObjectIdentifier: Match] = [:]

        init?(in text: MessageTextView, near point: CGPoint, siblings: [MessageTextView]) {
            let source = text.textStorage.mutableString
            guard source.length > 0, text.textContainer.size.width > 0 else { return nil }
            let local = text.convert(point, from: nil)
            let location = CGPoint(x: local.x - text.textContainerInset.left, y: local.y - text.textContainerInset.top)
            let index = text.layoutManager.characterIndex(
                for: location, in: text.textContainer, fractionOfDistanceBetweenInsertionPoints: nil
            )
            // 不跨段取样，也不把段尾换行作为区分同句的依据。若命中空白段落行，则就近在同文本框内寻找最近非空段落。
            let hit = min(index, source.length - 1)
            guard let (paragraphStart, contentsEnd, character) = Self.nearestNonEmptyParagraph(
                in: source, near: hit
            ) else { return nil }
            guard let y = Self.lineY(in: text, character: character) else { return nil }
            let start = max(paragraphStart, character - 48)
            let range = source.rangeOfComposedCharacterSequences(
                for: NSRange(location: start, length: min(contentsEnd, character + 48) - start)
            )
            let excerpt = source.substring(with: range)
            // 旧文也必须唯一。删掉重复段落中的一段后，剩下的那段不能冒充原句。
            guard !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  source.range(of: excerpt, options: .literal) == range,
                  source.range(of: excerpt, options: [.literal, .backwards]) == range,
                  !siblings.contains(where: {
                      $0 !== text && $0.textStorage.mutableString.range(of: excerpt, options: .literal).location != NSNotFound
                  }) else { return nil }
            context = excerpt
            characterOffset = character - range.location
            screenY = text.convert(CGPoint(x: 0, y: y), to: nil).y
            resolvedView = text
            cache(.line(y), in: text)
        }

        private static func nearestNonEmptyParagraph(
            in source: NSString,
            near hit: Int
        ) -> (start: Int, contentsEnd: Int, character: Int)? {
            let length = source.length
            guard length > 0 else { return nil }
            func paragraph(at pos: Int) -> (start: Int, end: Int, contentsEnd: Int) {
                var start = 0
                var end = 0
                var contentsEnd = 0
                source.getParagraphStart(
                    &start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: pos, length: 1)
                )
                return (start, end, contentsEnd)
            }
            let current = paragraph(at: hit)
            if current.contentsEnd > current.start {
                return (current.start, current.contentsEnd, min(hit, current.contentsEnd - 1))
            }
            var forwardPos = current.end
            var backwardPos = current.start - 1
            for _ in 0..<12 {
                if forwardPos < length {
                    let next = paragraph(at: forwardPos)
                    if next.contentsEnd > next.start {
                        return (next.start, next.contentsEnd, next.start)
                    }
                    forwardPos = next.end > forwardPos ? next.end : length
                }
                if backwardPos >= 0 {
                    let prev = paragraph(at: backwardPos)
                    if prev.contentsEnd > prev.start {
                        return (prev.start, prev.contentsEnd, prev.contentsEnd - 1)
                    }
                    backwardPos = prev.start - 1
                }
                if forwardPos >= length && backwardPos < 0 { break }
            }
            return nil
        }

        private static func lineY(in text: MessageTextView, character: Int) -> CGFloat? {
            let layout = text.layoutManager
            guard character < text.textStorage.length else { return nil }
            layout.ensureLayout(for: text.textContainer)
            let glyph = layout.glyphIndexForCharacter(at: character)
            guard glyph < layout.numberOfGlyphs else { return nil }
            let rect = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            return rect.minY + text.textContainerInset.top
        }

        private func cache(_ location: Location, in text: MessageTextView) {
            matches[ObjectIdentifier(text)] = Match(
                view: text, revision: text.contentRevision, width: text.textContainer.size.width, location: location
            )
        }

        private func cachedLocation(in text: MessageTextView) -> Location? {
            guard let match = matches[ObjectIdentifier(text)], match.view === text,
                  match.revision == text.contentRevision, match.width == text.textContainer.size.width else { return nil }
            return match.location
        }

        private func locate(in text: MessageTextView) -> Location {
            if let existing = cachedLocation(in: text) { return existing }
            let source = text.textStorage.mutableString
            let first = source.range(of: context, options: .literal)
            let result: Location
            if first.location == NSNotFound {
                result = .missing
            } else if first != source.range(of: context, options: [.literal, .backwards]) {
                result = .ambiguous
            } else {
                result = Self.lineY(in: text, character: first.location + characterOffset).map(Location.line) ?? .missing
            }
            cache(result, in: text)
            return result
        }

        func displacement(in cell: UIView, row: CGRect) -> CGFloat? {
            if let text = resolvedView, case let .line(y) = cachedLocation(in: text),
               ConversationTimelineViewport.isVisible(text, in: cell, row: row) {
                return text.convert(CGPoint(x: 0, y: y), to: nil).y - screenY
            }
            // 换版或 cell 重建后只在原消息查找，有歧义就退回已有的消息坐标。
            var found: (MessageTextView, CGFloat)?
            for text in ConversationTimelineViewport.textViews(in: cell, row: row) {
                switch locate(in: text) {
                case .missing: continue
                case .ambiguous: return nil
                case let .line(y):
                    guard found == nil else { return nil }
                    found = (text, y)
                }
            }
            guard let (text, y) = found else { return nil }
            resolvedView = text
            return text.convert(CGPoint(x: 0, y: y), to: nil).y - screenY
        }
    }

    private weak var historyTransition: HistoryViewportTransition?
    var isRestoringHistoryViewport: Bool { historyTransition?.isWaitingForLayout == true }

    // 段落已保位后，若原生文本被回收，不能再用展开前的行顶把整段拉回。
    private var compensatedRow: (id: UUID, minY: CGFloat)?

    private struct WeakView {
        weak var value: UIView?
    }

    private(set) weak var scrollView: UIScrollView?
    private var frames: [UUID: CGRect] = [:]
    private var sharedFrameOrder: [UUID: Int] = [:]
    private var visibleIDs: Set<UUID> = []
    private var views: [UUID: WeakView] = [:]
    private var retainedIDs: Set<UUID> = []

    var metrics: ConversationTimelineScrollMetrics? {
        guard let scrollView else { return nil }
        let minimum = -scrollView.adjustedContentInset.top
        let maximum = max(minimum, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        return ConversationTimelineScrollMetrics(
            isNearBottom: maximum - scrollView.contentOffset.y <= 120,
            contentOffsetY: scrollView.contentOffset.y,
            contentHeight: scrollView.contentSize.height,
            minimumOffsetY: minimum,
            maximumOffsetY: maximum
        )
    }

    var mountedTailMetrics: ConversationTimelineScrollMetrics? {
        guard scrollView?.window != nil, let metrics, metrics.contentHeight > 0 else { return nil }
        return metrics
    }

    var isUserScrolling: Bool {
        guard let scrollView else { return false }
        return scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
    }

    func bind(_ scrollView: UIScrollView) {
        if let previous = self.scrollView, previous !== scrollView {
            reset()
        }
        self.scrollView = scrollView
    }

    @discardableResult
    func scrollToTail(animated: Bool) -> Bool {
        guard let scrollView, let metrics = mountedTailMetrics else { return false }
        // 显式回底直接使用 List 的原生视口；尾部哨兵暂未布局也能到达实际最底部。
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: metrics.maximumOffsetY), animated: animated
        )
        return true
    }

    func bindAnchorView(_ messageIDs: [UUID], _ view: UIView) {
        // List 会复用同一个原生标记展示另一条消息。旧 UUID 不能继续读取这块
        // UIView 的新 frame；保留空注册，避免退回异步缓存的旧几何。
        // 折叠过程可能共享数百个消息 ID，逐项 Array.contains 会把一次绑定放大为平方级扫描。
        (view as? ConversationHistoryAnchorView.MarkerView)?.messageIDs = messageIDs
        let currentIDs = Set(messageIDs)
        for (id, registered) in views where registered.value === view && !currentIDs.contains(id) {
            views[id] = WeakView(value: nil)
        }
        for id in messageIDs {
            views[id] = WeakView(value: view)
#if DEBUG
            Self.testingViewObserver?(id, view)
#endif
        }
    }

    func updateAnchorFrame(_ messageIDs: [UUID], _ frame: CGRect) {
        for (index, id) in messageIDs.enumerated() {
            if frame.isNull {
                visibleIDs.remove(id)
                if !retainedIDs.contains(id) {
                    frames.removeValue(forKey: id)
                    sharedFrameOrder.removeValue(forKey: id)
                    views.removeValue(forKey: id)
                }
            } else {
                frames[id] = frame
                sharedFrameOrder[id] = index
                visibleIDs.insert(id)
#if DEBUG
                Self.testingFrameObserver?(id, frame)
#endif
            }
        }
    }

    func captureVisibleAnchor(
        preferText: Bool = false, preferredLineY: CGFloat? = nil, retaining: Bool = true
    ) -> Anchor? {
        // 旋转前的预读只取一个快照，不结束原列表尚在进行的历史补页。
        if retaining { releaseAnchor() }
        guard let scrollView else { return nil }
        // 避免读取到 contentOffset 已变但 cell frame 尚未同步更新的中间态坐标。
        if !isUserScrolling, scrollView.window != nil {
            scrollView.layoutIfNeeded()
        }
        let visibleFrame = scrollView.convert(scrollView.bounds.inset(by: scrollView.adjustedContentInset), to: nil)
        // 刚停下时 SwiftUI 的可见性回调可能仍对应上一个屏幕。只从当前原生可见行补齐注册。
        var ids = visibleIDs
        if let list = scrollView as? UICollectionView {
            var pending: [UIView] = list.visibleCells
            while let view = pending.popLast() {
                guard !view.isHidden, view.alpha > 0.01 else { continue }
                if let marker = view as? ConversationHistoryAnchorView.MarkerView {
                    for (index, id) in marker.messageIDs.enumerated() {
                        views[id] = WeakView(value: marker)
                        sharedFrameOrder[id] = index
                        ids.insert(id)
                    }
                } else if !(view is UITextView) {
                    pending.append(contentsOf: view.subviews)
                }
            }
        }
        let candidates = ids.compactMap { id -> (id: UUID, frame: CGRect)? in
            guard let frame = currentFrame(for: id), frame.intersects(visibleFrame) else { return nil }
            return (id, frame)
        }.sorted { lhs, rhs in
            if lhs.frame.minY != rhs.frame.minY { return lhs.frame.minY < rhs.frame.minY }
            if lhs.frame.minX != rhs.frame.minX { return lhs.frame.minX < rhs.frame.minX }
            // 折叠组共享 frame 时按正文顺序选择首项，不能让随机 UUID 决定展开后的阅读位置。
            if sharedFrameOrder[lhs.id] != sharedFrameOrder[rhs.id] {
                return (sharedFrameOrder[lhs.id] ?? 0) < (sharedFrameOrder[rhs.id] ?? 0)
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        guard !candidates.isEmpty else { return nil }
        var anchor = Anchor(candidates: candidates)
        if preferText, let paragraph = visibleParagraph(
            in: visibleFrame, candidates: candidates, preferredLineY: preferredLineY
        ) {
            anchor.paragraph = paragraph
            // 行被回收时按正文所属的消息定位，不能用屏幕上方仅剩一点的超长上一行。
            if let index = anchor.candidates.firstIndex(where: { $0.id == paragraph.messageID }), index > 0 {
                anchor.candidates.insert(anchor.candidates.remove(at: index), at: 0)
            }
        }
        // 补齐可能删除摘要或暂时把首个候选移出屏幕，保留其他可见消息作为退路。
        if retaining { retainedIDs = Set(candidates.map(\.id)) }
#if DEBUG
        let first = anchor.candidates[0]
        Self.testingSelectionObserver?(first.id, first.frame)
#endif
        return anchor
    }

    // 图片可能在一条跨屏回复的中间展开。只在建锚时检查屏内的原生行，不扫描历史。
    private func visibleParagraph(
        in area: CGRect,
        candidates: [(id: UUID, frame: CGRect)],
        preferredLineY: CGFloat?
    ) -> Paragraph? {
        // 转回时从交接过来的那一行内取样，不沿用上一份文本视图或缓存。
        // 若这行已经移出视口，就按当前可见区域重新选择正文。
        let readingY: CGFloat
        if let preferredLineY, (area.minY..<area.maxY).contains(preferredLineY + 1) {
            readingY = preferredLineY + 1
        } else {
            readingY = area.minY + area.height / 3
        }
        var closest = CGFloat.infinity
        var best: Paragraph?
        var siblings: [MessageTextView] = []
        var visited = Set<ObjectIdentifier>()
        for candidate in candidates where candidate.frame.intersects(area) {
            guard let marker = views[candidate.id]?.value,
                  let cell = containingCell(of: marker),
                  visited.insert(ObjectIdentifier(cell)).inserted else { continue }
            let texts = Self.textViews(in: cell, row: candidate.frame)
            for text in texts {
                let frame = text.convert(text.bounds, to: nil)
                let visible = frame.intersection(area)
                guard !visible.isEmpty else { continue }
                let distance = max(visible.minY - readingY, readingY - visible.maxY, 0)
                guard distance < closest else { continue }
                closest = distance
                siblings = texts
                best = Paragraph(messageID: candidate.id, view: text, revision: text.contentRevision, minY: frame.minY)
            }
            if closest == 0 { break }
        }
        if let text = best?.view {
            let visible = text.convert(text.bounds, to: nil).intersection(area)
            let point = CGPoint(x: visible.midX, y: min(max(visible.minY, readingY), visible.maxY))
            best?.line = ReadingLine(in: text, near: point, siblings: siblings)
        }
        return best
    }

    private func containingCell(of view: UIView) -> UIView? {
        var node = view.superview
        while let current = node, current !== scrollView {
            if current is UICollectionViewCell || current is UITableViewCell { return current }
            node = current.superview
        }
        return nil
    }

    private static func isVisible(_ text: MessageTextView, in cell: UIView, row: CGRect) -> Bool {
        var node: UIView? = text
        while let view = node, view !== cell {
            guard !view.isHidden, view.alpha > 0.01 else { return false }
            node = view.superview
        }
        return node === cell && !text.bounds.isEmpty && row.intersects(text.convert(text.bounds, to: nil))
    }

    private static func textViews(in cell: UIView, row: CGRect) -> [MessageTextView] {
        var result: [MessageTextView] = []
        var pending = [cell]
        while let view = pending.popLast() {
            guard !view.isHidden, view.alpha > 0.01 else { continue }
            if let text = view as? MessageTextView {
                if !text.bounds.isEmpty, row.intersects(text.convert(text.bounds, to: nil)) {
                    result.append(text)
                }
            } else {
                pending.append(contentsOf: view.subviews)
            }
        }
        return result
    }

    private func displacement(of paragraph: Paragraph, in cell: UIView, row: CGRect) -> CGFloat? {
        if let line = paragraph.line { return line.displacement(in: cell, row: row) }
        guard let text = paragraph.view, text.contentRevision == paragraph.revision,
              Self.isVisible(text, in: cell, row: row) else { return nil }
        return text.convert(text.bounds, to: nil).minY - paragraph.minY
    }

    func correctedOffset(for anchor: Anchor) -> CGFloat? {
        guard let metrics else { return nil }
        if let paragraph = anchor.paragraph,
           let marker = views[paragraph.messageID]?.value,
           let cell = containingCell(of: marker), let row = currentFrame(for: paragraph.messageID),
           let delta = displacement(of: paragraph, in: cell, row: row) {
            compensatedRow = (paragraph.messageID, row.minY - delta)
            return min(metrics.maximumOffsetY, max(metrics.minimumOffsetY, metrics.contentOffsetY + delta))
        }
        let preferred = compensatedRow.flatMap { row in
            anchor.candidates.first { $0.id == row.id && currentFrame(for: row.id) != nil }
        }
        guard let candidate = preferred ?? anchor.candidates.first(where: { currentFrame(for: $0.id) != nil }),
              let frame = currentFrame(for: candidate.id) else { return nil }
        // frame 与 offset 在同一 UIKit 时刻读取，不能再次补偿 List 已完成的自动保位。
        return Self.preservedOffset(
            currentOffsetY: metrics.contentOffsetY,
            currentAnchorMinY: frame.minY,
            baselineAnchorMinY: compensatedRow.flatMap { $0.id == candidate.id ? $0.minY : nil } ?? candidate.frame.minY,
            minimumOffsetY: metrics.minimumOffsetY,
            maximumOffsetY: metrics.maximumOffsetY
        )
    }

    static func preservedOffset(
        currentOffsetY: CGFloat,
        currentAnchorMinY: CGFloat,
        baselineAnchorMinY: CGFloat,
        minimumOffsetY: CGFloat,
        maximumOffsetY: CGFloat
    ) -> CGFloat {
        let corrected = currentOffsetY + currentAnchorMinY - baselineAnchorMinY
        return min(max(minimumOffsetY, maximumOffsetY), max(minimumOffsetY, corrected))
    }

    static func framesApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 0.5) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= tolerance
            && abs(lhs.origin.y - rhs.origin.y) <= tolerance
            && abs(lhs.size.width - rhs.size.width) <= tolerance
            && abs(lhs.size.height - rhs.size.height) <= tolerance
    }

    /// 仅在历史插入或补齐时短暂保留原正文的合成画面。List 继续布局、挂载和响应触摸，
    /// 不依赖估算高度，也不让“旧行已回收、代理还未找回”的中间页出现在屏幕上。
    func beginHistoryTransition(for anchor: Anchor, messageRowCount: Int, canvas: UIColor) {
        guard let list = scrollView as? UICollectionView, list.window != nil, !isUserScrolling,
              let parent = list.superview, !list.bounds.isEmpty, list.numberOfSections > 0 else { return }
        let oldCount = list.numberOfItems(inSection: 0)
        let oldHeight = list.contentSize.height
        let started = CACurrentMediaTime()
        let transition: HistoryViewportTransition
        if let historyTransition {
            transition = historyTransition
        } else {
            guard let content = list.snapshotView(afterScreenUpdates: false) else { return }
            // 直接使用 list.frame，避免 list.convert(list.bounds, to: parent) 在大 contentOffset 下
            // 因 Float64 (offset + height) - offset 产生 1 ULP 误差导致过渡被误取消。
            transition = HistoryViewportTransition(frame: list.frame)
            transition.backgroundColor = canvas
            transition.isUserInteractionEnabled = false
            transition.accessibilityElementsHidden = true
            content.frame = transition.bounds
            transition.addSubview(content)
            parent.insertSubview(transition, aboveSubview: list)
            historyTransition = transition
        }
        transition.waitForLayout { [weak self, weak list, weak transition] in
            guard let self, let list, let transition, let parent = transition.superview,
                  list === self.scrollView, list.superview === parent, list.window != nil,
                  Self.framesApproximatelyEqual(transition.frame, list.frame),
                  !self.isUserScrolling else {
                return .cancel
            }
            // 首节还包含加载入口和状态行，消息行数只是下界。新消息没挂齐时，
            // 即使旧布局已连续多帧零偏差，也不能走同行数替换的时间兜底。
            guard list.numberOfSections > 0 else { return .waiting }
            let count = list.numberOfItems(inSection: 0)
            guard count >= messageRowCount,
                  count != oldCount || list.contentSize.height != oldHeight
                    || CACurrentMediaTime() - started >= 0.06,
                  let target = self.correctedOffset(for: anchor),
                  abs(target - list.contentOffset.y) < 1 else { return .waiting }
            return .settled
        }
    }

    /// 贴底模式下遇到后台历史前插/补齐时，同样短时覆住中间跳动帧，直到新内容稳定贴底。
    func beginTailTransition(messageRowCount: Int, canvas: UIColor) {
        guard let list = scrollView as? UICollectionView, list.window != nil, !isUserScrolling,
              let parent = list.superview, !list.bounds.isEmpty, list.numberOfSections > 0 else { return }
        let oldCount = list.numberOfItems(inSection: 0)
        let oldHeight = list.contentSize.height
        let started = CACurrentMediaTime()
        let transition: HistoryViewportTransition
        if let historyTransition {
            transition = historyTransition
        } else {
            guard let content = list.snapshotView(afterScreenUpdates: false) else { return }
            transition = HistoryViewportTransition(frame: list.frame)
            transition.backgroundColor = canvas
            transition.isUserInteractionEnabled = false
            transition.accessibilityElementsHidden = true
            content.frame = transition.bounds
            transition.addSubview(content)
            parent.insertSubview(transition, aboveSubview: list)
            historyTransition = transition
        }
        transition.waitForLayout { [weak self, weak list, weak transition] in
            guard let self, let list, let transition, let parent = transition.superview,
                  list === self.scrollView, list.superview === parent, list.window != nil,
                  Self.framesApproximatelyEqual(transition.frame, list.frame),
                  !self.isUserScrolling else {
                return .cancel
            }
            guard list.numberOfSections > 0 else { return .waiting }
            let count = list.numberOfItems(inSection: 0)
            guard count >= messageRowCount,
                  count != oldCount || list.contentSize.height != oldHeight
                    || CACurrentMediaTime() - started >= 0.06,
                  let current = self.metrics,
                  abs(current.maximumOffsetY - current.contentOffsetY) <= 4 else { return .waiting }
            return .settled
        }
    }

    func releaseAnchor() {
        historyTransition?.finish()
        historyTransition = nil
        compensatedRow = nil
        for id in retainedIDs where !visibleIDs.contains(id) {
            frames.removeValue(forKey: id)
            sharedFrameOrder.removeValue(forKey: id)
            views.removeValue(forKey: id)
        }
        retainedIDs.removeAll()
    }

    func reset() {
        historyTransition?.finish()
        historyTransition = nil
        compensatedRow = nil
        scrollView = nil
        frames.removeAll()
        sharedFrameOrder.removeAll()
        visibleIDs.removeAll()
        views.removeAll()
        retainedIDs.removeAll()
    }

    private func currentFrame(for id: UUID) -> CGRect? {
        if let registered = views[id] {
            guard let view = registered.value, let scrollView,
                  view.isDescendant(of: scrollView), !view.bounds.isEmpty else { return nil }
            // List 会把已回收的 cell 隐藏后继续留在层级里。它的 frame 已不代表
            // 对应消息，不能用来抵消前插，也不能回退到旧的异步几何。
            var ancestor: UIView? = view
            while let current = ancestor, current !== scrollView {
                guard !current.isHidden, current.alpha > 0.01 else { return nil }
                ancestor = current.superview
            }
            return view.convert(view.bounds, to: nil)
        }
        // List 回收行后不能用上一屏的异步 frame 冒充实际位置，否则不会按行 ID 找回原文。
        return scrollView is UICollectionView ? nil : frames[id]
    }
}

/// 下一次触摸或会话切换立即结束，连续两帧稳定即可交还显示。
@MainActor
final class HistoryViewportTransition: UIView {
    enum State { case waiting, settled, cancel }
    private var check: (() -> State)?
    private var link: CADisplayLink?
    private var stableFrames = 0
    private var deadline: CFTimeInterval = 0

    var isWaitingForLayout: Bool {
        window != nil && CACurrentMediaTime() < deadline
    }

    func waitForLayout(_ check: @escaping () -> State) {
        self.check = check
        stableFrames = 0
        // 大页前插可能跨过常规 250ms 布局事务。连续补页时从最新快照重新计时，
        // 仍由连续两帧稳定或用户触摸提前结束，硬上限只用于行永远无法重挂的情况。
        deadline = CACurrentMediaTime() + 1
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(checkFrame))
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func checkFrame() {
        guard isWaitingForLayout, let check else {
            finish()
            return
        }
        switch check() {
        case .waiting: stableFrames = 0
        case .cancel: finish()
        case .settled:
            stableFrames += 1
            if stableFrames == 2 { finish() }
        }
    }

    func finish() {
        link?.invalidate()
        link = nil
        check = nil
        removeFromSuperview()
    }
}

struct ConversationTimelineScrollMetrics: Equatable {
    let isNearBottom: Bool
    let contentOffsetY: CGFloat
    let contentHeight: CGFloat
    let minimumOffsetY: CGFloat
    let maximumOffsetY: CGFloat
}
