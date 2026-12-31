import UIKit

/// 单行布局描述：只包含高度缓存、估算与增量 diff 所需的轻量元数据。
struct ConversationTimelineLayoutItem: Equatable {
    let id: String
    let contentHash: Int
    let estimatedHeight: CGFloat
    let minimumHeight: CGFloat
    let anchorMessageIDs: [UUID]
}

/// 确定性 1D 纵向时间线布局，彻底消除 `SwiftUI.List` 离屏行高遗忘、全局均值污染和异步 offset/size 失步。
///
/// 核心不变量：
/// 1. 每行实测高度按 `rowID` 持久化缓存，滚出屏幕后永不回退到估算值。
/// 2. 未测行使用静态单行估算，不会被某一条 3000pt 跨屏回复拉高其余 100+ 行的估高。
/// 3. 向上滚动触发上方未测行首次自测量时，在同一布局事务里通过 `contentOffsetAdjustment` 原子补偿，
///    保证用户视线里的行在屏幕上 0pt 抖动。
/// 4. 历史前插 / `historyItemEnrichment` 在同一布局事务里按锚点行或贴底目标原子定位。
@MainActor
final class ConversationTimelineCollectionLayout: UICollectionViewLayout {
    struct CachedHeight {
        var height: CGFloat
        var contentHash: Int
        var isExact: Bool
    }

    private(set) var items: [ConversationTimelineLayoutItem] = []
    private(set) var tailSentinelHeight = ConversationMetrics.timelineTailSentinelHeight

    /// 供外层在 `performBatchUpdates` / 布局刷新时传入的精确目标 offset；消费后清空。
    var pendingTargetOffsetY: CGFloat?

    /// 是否处于非手势态的贴底模式（`.initialPositioning` 或 `.followingTail`）。
    var isTailPinned = true

    /// 当前是否由用户手势或惯性驱动滚动。
    var isUserScrolling = false

    /// 最近一次滚动位移方向（`< 0` 表示向上翻历史，新行从视口顶部进入）。
    var lastScrollDeltaY: CGFloat = 0

    /// 外部锚点修复进行中（例如同条长回复内发生段落文本变更，交由 ReadingLine 精校）。
    var hasActiveReadingLineAnchor = false

    private var heightCache: [String: CachedHeight] = [:]
    private var cachedWidth: CGFloat = 0
    private var cachedLayoutToken: Int = 0
    private var itemFrames: [CGRect] = []
    private var sentinelFrame: CGRect = .zero
    private var indexByID: [String: Int] = [:]

    // 历史补齐时，短回复下方可能没有足够内容让它保持在页首。只为这一条回复留出缺少的空间，
    // 上翻到自然滚动范围或出现下一条消息后恢复原来的列表末尾。
    private var notificationAnchor: (rowID: String, offset: CGFloat)?

    private var totalContentHeight: CGFloat {
        guard let notificationAnchor, let collectionView,
              let frame = frame(forItemID: notificationAnchor.rowID) else { return sentinelFrame.maxY }
        let visibleHeight = collectionView.bounds.inset(by: collectionView.adjustedContentInset).height
        return max(sentinelFrame.maxY, frame.minY + notificationAnchor.offset + visibleHeight)
    }

    func reserveNotificationPosition(rowID: String, offset: CGFloat) {
        notificationAnchor = (rowID, offset)
        if totalContentHeight <= sentinelFrame.maxY { notificationAnchor = nil }
        invalidateLayout()
    }

    func releaseNotificationPositionIfScrolledAway() {
        guard notificationAnchor != nil, let collectionView else { return }
        let visible = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        guard visible.minY <= 0 || visible.maxY <= sentinelFrame.maxY else { return }
        notificationAnchor = nil
        invalidateLayout()
    }

    override var collectionViewContentSize: CGSize {
        let width = collectionView?.bounds.width ?? cachedWidth
        return CGSize(width: max(0, width), height: totalContentHeight)
    }

    func resetCache() {
        heightCache.removeAll(keepingCapacity: true)
        items.removeAll(keepingCapacity: true)
        itemFrames.removeAll(keepingCapacity: true)
        indexByID.removeAll(keepingCapacity: true)
        sentinelFrame = .zero
        notificationAnchor = nil
        pendingTargetOffsetY = nil
    }

    /// 仅在列表数据或字号/主题版本变化时更新行表；保留既有行的实测高度。
    func update(
        items nextItems: [ConversationTimelineLayoutItem],
        tailSentinelHeight nextSentinelHeight: CGFloat,
        layoutToken: Int
    ) {
        if cachedLayoutToken != layoutToken {
            cachedLayoutToken = layoutToken
            // 字号或主题变化后原实测值不再精确，但保留作过渡初值，避免高度瞬间塌陷。
            for key in heightCache.keys {
                heightCache[key]?.isExact = false
            }
        }
        if items.last?.id != nextItems.last?.id { notificationAnchor = nil }
        items = nextItems
        tailSentinelHeight = max(1, nextSentinelHeight)
        indexByID.removeAll(keepingCapacity: true)
        indexByID.reserveCapacity(nextItems.count)
        for (index, item) in nextItems.enumerated() {
            indexByID[item.id] = index
            if var cached = heightCache[item.id], cached.contentHash != item.contentHash {
                cached.contentHash = item.contentHash
                cached.isExact = false
                heightCache[item.id] = cached
            }
        }
        rebuildFrames(width: collectionView?.bounds.width ?? cachedWidth)
    }

    func index(forItemID id: String) -> Int? {
        indexByID[id]
    }

    func frame(forItemID id: String) -> CGRect? {
        guard let index = indexByID[id], itemFrames.indices.contains(index) else { return nil }
        return itemFrames[index]
    }

    func frame(forItemAt index: Int) -> CGRect? {
        guard itemFrames.indices.contains(index) else { return nil }
        return itemFrames[index]
    }

    func hasExactHeight(forItemID id: String) -> Bool {
        heightCache[id]?.isExact == true
    }

    /// 若当前可见内容宽改变（旋转 / 分栏拖拽），先标记已缓存高度待重测，再重算纵向布局。
    private func rebuildFrames(width: CGFloat) {
        let effectiveWidth = max(0, width)
        if abs(cachedWidth - effectiveWidth) > 0.5 {
            if cachedWidth > 0 {
                for key in heightCache.keys {
                    heightCache[key]?.isExact = false
                }
            }
            cachedWidth = effectiveWidth
        }

        itemFrames.removeAll(keepingCapacity: true)
        itemFrames.reserveCapacity(items.count)
        var cursorY: CGFloat = 0
        for item in items {
            let resolvedHeight: CGFloat
            if let cached = heightCache[item.id] {
                resolvedHeight = max(item.minimumHeight, cached.height)
            } else {
                resolvedHeight = max(item.minimumHeight, item.estimatedHeight)
            }
            itemFrames.append(CGRect(x: 0, y: cursorY, width: effectiveWidth, height: resolvedHeight))
            cursorY += resolvedHeight
        }
        sentinelFrame = CGRect(x: 0, y: cursorY, width: effectiveWidth, height: tailSentinelHeight)
    }

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        let width = collectionView.bounds.width
        if itemFrames.count != items.count || abs(cachedWidth - width) > 0.5 {
            rebuildFrames(width: width)
        }
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        abs(newBounds.width - cachedWidth) > 0.5
            || (notificationAnchor != nil && newBounds.height != collectionView?.bounds.height)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        var result: [UICollectionViewLayoutAttributes] = []
        if !itemFrames.isEmpty {
            let first = firstIntersectingIndex(minY: rect.minY)
            if first < itemFrames.count {
                var index = first
                while index < itemFrames.count {
                    let frame = itemFrames[index]
                    if frame.minY > rect.maxY { break }
                    if frame.intersects(rect) {
                        let attr = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: 0))
                        attr.frame = frame
                        result.append(attr)
                    }
                    index += 1
                }
            }
        }
        if sentinelFrame.intersects(rect) {
            let attr = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 1))
            attr.frame = sentinelFrame
            result.append(attr)
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attr = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        if indexPath.section == 0 {
            guard itemFrames.indices.contains(indexPath.item) else { return nil }
            attr.frame = itemFrames[indexPath.item]
            return attr
        }
        guard indexPath.section == 1, indexPath.item == 0 else { return nil }
        attr.frame = sentinelFrame
        return attr
    }

    override func shouldInvalidateLayout(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> Bool {
        guard preferredAttributes.indexPath.section == 0,
              items.indices.contains(preferredAttributes.indexPath.item) else {
            return false
        }
        let item = items[preferredAttributes.indexPath.item]
        let clampedHeight = max(item.minimumHeight, preferredAttributes.size.height)
        if abs(clampedHeight - originalAttributes.size.height) > 0.5 {
            return true
        }
        // 即使高度与估算刚好一致，也要标记为已实测，防止后续被当成未测行。
        heightCache[item.id] = CachedHeight(height: clampedHeight, contentHash: item.contentHash, isExact: true)
        return false
    }

    override func invalidationContext(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(
            forPreferredLayoutAttributes: preferredAttributes,
            withOriginalAttributes: originalAttributes
        )
        guard preferredAttributes.indexPath.section == 0,
              items.indices.contains(preferredAttributes.indexPath.item),
              let collectionView else {
            return context
        }

        let index = preferredAttributes.indexPath.item
        let item = items[index]
        let wasExact = heightCache[item.id]?.isExact == true
        let newHeight = max(item.minimumHeight, preferredAttributes.size.height)
        let oldHeight = itemFrames[index].height
        let delta = newHeight - oldHeight
        heightCache[item.id] = CachedHeight(height: newHeight, contentHash: item.contentHash, isExact: true)

        guard abs(delta) > 0.5 else { return context }

        let oldContentHeight = totalContentHeight
        let oldFrame = itemFrames[index]
        itemFrames[index].size.height = newHeight
        if index + 1 < itemFrames.count {
            for next in (index + 1)..<itemFrames.count {
                itemFrames[next].origin.y += delta
            }
        }
        sentinelFrame.origin.y += delta
        context.contentSizeAdjustment = CGSize(width: 0, height: totalContentHeight - oldContentHeight)

        let minOffsetY = -collectionView.adjustedContentInset.top
        let currentOffsetY = collectionView.contentOffset.y
        let viewportHeight = collectionView.bounds.height
        let visibleTop = currentOffsetY + collectionView.adjustedContentInset.top
        let visibleHeight = max(0, viewportHeight - collectionView.adjustedContentInset.top - collectionView.adjustedContentInset.bottom)
        let visibleMid = visibleTop + visibleHeight * 0.5

        if isTailPinned && !isUserScrolling {
            let newMax = max(minOffsetY, totalContentHeight - viewportHeight + collectionView.adjustedContentInset.bottom)
            let adjustment = newMax - currentOffsetY
            if abs(adjustment) > 0.01 {
                context.contentOffsetAdjustment = CGPoint(x: 0, y: adjustment)
            }
        } else {
            // 1. 整行位于视口上沿之上：任何高度变化都必须原样补偿 contentOffset，保证屏幕正文不动。
            // 2. 向上滚动/惯性期间首次实测刚进入上半屏的未测行：以该行下沿（下方已读行）为锚补偿。
            // 3. 已实测的跨屏长行自身更新文本时（如前缀/后缀补齐），不臆测补偿方向，留给 ReadingLine 精确按句保位。
            let completelyAboveViewport = oldFrame.maxY <= visibleTop + 1
            let straddlingTopFirstMeasure = !wasExact && oldFrame.minY < visibleTop
            let enteringUpperHalfUpward = !wasExact && isUserScrolling && lastScrollDeltaY < -0.1
                && oldFrame.maxY <= visibleMid && index + 1 < itemFrames.count
            if completelyAboveViewport || (straddlingTopFirstMeasure && !hasActiveReadingLineAnchor) || enteringUpperHalfUpward {
                let targetOffsetY = max(minOffsetY, currentOffsetY + delta)
                let adjustment = targetOffsetY - currentOffsetY
                if abs(adjustment) > 0.01 {
                    context.contentOffsetAdjustment = CGPoint(x: 0, y: adjustment)
                }
            }
        }

        // 只失效当前行及之后行的布局属性，避免重算上方未变行。
        var invalidated: [IndexPath] = []
        invalidated.reserveCapacity(itemFrames.count - index + 1)
        for affected in index..<itemFrames.count {
            invalidated.append(IndexPath(item: affected, section: 0))
        }
        invalidated.append(IndexPath(item: 0, section: 1))
        context.invalidateItems(at: invalidated)
        return context
    }

    override func targetContentOffset(forProposedContentOffset proposedContentOffset: CGPoint) -> CGPoint {
        if let pending = pendingTargetOffsetY, let collectionView {
            let minY = -collectionView.adjustedContentInset.top
            let maxY = max(minY, totalContentHeight - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
            let clamped = min(maxY, max(minY, pending))
            return CGPoint(x: proposedContentOffset.x, y: clamped)
        }
        return proposedContentOffset
    }

    private func firstIntersectingIndex(minY: CGFloat) -> Int {
        var low = 0
        var high = itemFrames.count
        while low < high {
            let mid = (low + high) / 2
            if itemFrames[mid].maxY < minY {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }
}
