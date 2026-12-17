import SwiftUI
import UIKit

/// 第 0 页「全部」手势协同纯规则（方案 2）：
/// - 当外层水平分页 `UIScrollView` 位于最左第 0 页（`contentOffsetX + leadingInset <= 1`）
///   且用户水平向内容前导方向拖动（LTR 为左→右 `dx > 0`，RTL 为右→左 `dx < 0`）时，
///   让外层分页退让，把该手势完整交给内层 `UICollectionView` 呼出行的置顶/已读 leading swipeActions；
/// - 反向拖动（LTR 右→左 `dx < 0`）或停留在项目页（`offset > 1`）时绝不退让，保持原生 1:1 物理分页。
enum CompactPagerLeadingSwipePolicy {
    static let leadingEdgeTolerance: CGFloat = 1.0

    static func shouldDeferOuterPager(
        contentOffsetX: CGFloat,
        leadingInset: CGFloat,
        translation: CGPoint,
        velocity: CGPoint,
        isRTL: Bool = false,
        isEnabled: Bool = true
    ) -> Bool {
        guard isEnabled else { return false }
        let normalizedOffset = contentOffsetX + leadingInset
        guard normalizedOffset <= leadingEdgeTolerance else { return false }

        let primaryX = abs(translation.x) > 0.001 ? translation.x : velocity.x
        let primaryY = abs(translation.x) > 0.001 ? translation.y : velocity.y
        guard abs(primaryX) > abs(primaryY) else { return false }

        return isRTL ? (primaryX < 0) : (primaryX > 0)
    }
}

/// 挂载在紧凑单画布第 0 页（「全部」）内部的轻量 UIKit 手势协同桥：
/// 1. 仅使用公开 UIKit API，绝不篡改 `pagerScrollView.panGestureRecognizer.delegate`；
/// 2. 在外层水平分页 `UIScrollView` 上挂一枚无副作用的 `UIPanGestureRecognizer`（`cancelsTouchesInView = false`），
///    通过 `shouldBeRequiredToFailBy` 仅在「第 0 页 + 前导方向水平拖」时让外层分页退让，同时与内层 `List` 并发识别；
/// 3. 同步让外层 `pagerScrollView.panGestureRecognizer` `require(toFail:)` 内层 `UICollectionView` 的非滚动行滑动手势，
///    确保在「全部」页左→右滑 100% 呼出置顶/已读、右→左滑 100% 切入项目 1，项目 1..N 间横滑零额外开销。
struct CompactPagerLeadingSwipeBridge: UIViewRepresentable {
    let isEnabled: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(isEnabled: isEnabled)
    }

    func makeUIView(context: Context) -> BridgeAnchorView {
        let view = BridgeAnchorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onHierarchyChanged = { [weak coordinator = context.coordinator] anchor in
            coordinator?.attachIfNeeded(from: anchor)
        }
        return view
    }

    func updateUIView(_ uiView: BridgeAnchorView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: BridgeAnchorView, coordinator: Coordinator) {
        uiView.onHierarchyChanged = nil
        coordinator.detach()
    }

    final class BridgeAnchorView: UIView {
        var onHierarchyChanged: ((BridgeAnchorView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onHierarchyChanged?(self)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            onHierarchyChanged?(self)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled: Bool
        private weak var pagerScrollView: UIScrollView?
        private var edgeDeferRecognizer: UIPanGestureRecognizer?
        private let linkedSwipeRecognizers = NSHashTable<UIGestureRecognizer>.weakObjects()

        init(isEnabled: Bool) {
            self.isEnabled = isEnabled
            super.init()
        }

        deinit {
            if let pagerScrollView, let edgeDeferRecognizer {
                pagerScrollView.removeGestureRecognizer(edgeDeferRecognizer)
            }
        }

        func attachIfNeeded(from anchor: UIView) {
            guard anchor.window != nil else { return }

            if pagerScrollView == nil, let foundPager = Self.enclosingPagerScrollView(from: anchor) {
                installEdgeDeferRecognizer(on: foundPager)
            }

            if let pagerScrollView,
               let pageContainer = Self.pageRootContainer(from: anchor, below: pagerScrollView) {
                linkCollectionSwipeRecognizers(in: pageContainer, outerPager: pagerScrollView)
            }
        }

        func detach() {
            if let pagerScrollView, let edgeDeferRecognizer {
                pagerScrollView.removeGestureRecognizer(edgeDeferRecognizer)
            }
            edgeDeferRecognizer = nil
            pagerScrollView = nil
            linkedSwipeRecognizers.removeAllObjects()
        }

        private func installEdgeDeferRecognizer(on scrollView: UIScrollView) {
            detach()
            let recognizer = UIPanGestureRecognizer(target: nil, action: nil)
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            scrollView.addGestureRecognizer(recognizer)
            pagerScrollView = scrollView
            edgeDeferRecognizer = recognizer
        }

        private func linkCollectionSwipeRecognizers(in root: UIView, outerPager: UIScrollView) {
            guard let collectionView = Self.firstCollectionView(in: root) else { return }
            for recognizer in collectionView.gestureRecognizers ?? [] {
                guard let pan = recognizer as? UIPanGestureRecognizer,
                      pan !== collectionView.panGestureRecognizer,
                      !linkedSwipeRecognizers.contains(pan) else {
                    continue
                }
                outerPager.panGestureRecognizer.require(toFail: pan)
                linkedSwipeRecognizers.add(pan)
            }
        }

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === edgeDeferRecognizer,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let scrollView = pagerScrollView else {
                return false
            }
            return CompactPagerLeadingSwipePolicy.shouldDeferOuterPager(
                contentOffsetX: scrollView.contentOffset.x,
                leadingInset: scrollView.adjustedContentInset.left,
                translation: pan.translation(in: scrollView),
                velocity: pan.velocity(in: scrollView),
                isRTL: scrollView.effectiveUserInterfaceLayoutDirection == .rightToLeft,
                isEnabled: isEnabled
            )
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === edgeDeferRecognizer,
                  let scrollView = pagerScrollView else {
                return false
            }
            return otherGestureRecognizer === scrollView.panGestureRecognizer
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === edgeDeferRecognizer,
                  let scrollView = pagerScrollView else {
                return false
            }
            // 与内层 List 的 leading swipe / 垂直滚动并发共存，只对本外层水平分页互斥。
            return otherGestureRecognizer !== scrollView.panGestureRecognizer
        }

        // MARK: - View Hierarchy Helpers

        private static func enclosingPagerScrollView(from view: UIView) -> UIScrollView? {
            var current = view.superview
            while let candidate = current {
                if let scrollView = candidate as? UIScrollView,
                   !(scrollView is UICollectionView),
                   !(scrollView is UITableView) {
                    return scrollView
                }
                current = candidate.superview
            }
            return nil
        }

        private static func pageRootContainer(from view: UIView, below pager: UIScrollView) -> UIView? {
            var current: UIView? = view
            while let parent = current?.superview {
                if parent === pager {
                    return current
                }
                current = parent
            }
            return view.superview
        }

        private static func firstCollectionView(in root: UIView) -> UICollectionView? {
            if let collectionView = root as? UICollectionView {
                return collectionView
            }
            for subview in root.subviews {
                if let match = firstCollectionView(in: subview) {
                    return match
                }
            }
            return nil
        }
    }
}
