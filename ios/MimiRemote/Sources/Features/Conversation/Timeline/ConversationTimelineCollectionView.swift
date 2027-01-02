import SwiftUI
import UIKit

/// 单个时间线行在 `UICollectionView` 中的描述：内容视图延迟构造，离屏行不评估 SwiftUI body。
struct ConversationTimelineCollectionRow {
    let descriptor: ConversationTimelineLayoutItem
    let insets: EdgeInsets
    let makeContent: () -> AnyView
}

/// SwiftUI 传给时间线的 `safeAreaInsets.bottom` 仍包含键盘高度；键盘避让已经让视图底边停在
/// 键盘上沿时，这段高度相对视图边界不可见，直接作为 `contentInset.bottom` 会把贴底内容顶出视口。
enum ConversationTimelineCollectionInsets {
    static func resolvedBottom(
        requested: CGFloat,
        viewFrameInWindow: CGRect,
        windowBounds: CGRect,
        visibleBottomInWindow: CGFloat? = nil
    ) -> CGFloat {
        // iPad 编辑时回底按钮所在的视口已经止于输入区上沿。导航栈旋转后可能越出窗口，
        // 直接从列表底边量到该视口，避免再次扣掉系统残留的底部安全区。
        if let visibleBottomInWindow {
            return max(0, viewFrameInWindow.maxY - visibleBottomInWindow)
        }
        guard requested > 0 else { return 0 }
        let gapBelowView = max(0, windowBounds.maxY - viewFrameInWindow.maxY)
        return max(0, requested - min(requested, gapBelowView))
    }
}

/// 将外层 SwiftUI 环境显式桥接到 `UIHostingConfiguration` cell 中，保证所有环境对象与自定义键一致生效。
struct ConversationTimelineEnvironmentBridge {
    let sessionStore: SessionStore
    let conversationStore: ConversationStore
    let themeStore: ThemeStore
    let colorScheme: ColorScheme
    let dynamicTypeSize: DynamicTypeSize
    let locale: Locale
    let calendar: Calendar
    let layoutDirection: LayoutDirection
    let scenePhase: ScenePhase
    let openURL: OpenURLAction
    let defaultMinListRowHeight: CGFloat
    let conversationDetailedTranscript: Binding<Bool>
    let phoneConversationDetailIsActive: Bool
    let phoneConversationKeyboardVisible: Bool?
    let openSubagentSession: OpenSubagentSessionAction
    let presentConversationImageGallery: ((ConversationImageGalleryPresentation) -> Void)?
    let conversationHTMLContext: ConversationHTMLContext?
    let conversationA2UIContext: ConversationA2UIContext?
    let automaticPreviewMessageID: String?
    let conversationOpenDevices: ConversationDeviceSettingsOpener?
    let horizontalSizeClass: UserInterfaceSizeClass?
    let verticalSizeClass: UserInterfaceSizeClass?
    let workbenchHeaderEmbedsDraftTargetMenu: Bool
    let copyTechnicalDetail: @MainActor (String) -> Void
    let themeInterfaceStyle: ThemeInterfaceStyle
    let themePreset: ThemePreset
    let themeSystemColorScheme: ColorScheme?
    let mediaLayoutWillChange: @MainActor () -> Void
    let deferredMedia: @MainActor () -> Void
    let bindAnchorView: @MainActor ([UUID], UIView) -> Void

    @ViewBuilder
    func wrap<Content: View>(_ content: Content) -> some View {
        content
            .environmentObject(sessionStore)
            .environmentObject(conversationStore)
            .environmentObject(themeStore)
            .environment(\.colorScheme, colorScheme)
            .environment(\.dynamicTypeSize, dynamicTypeSize)
            .environment(\.locale, locale)
            .environment(\.calendar, calendar)
            .environment(\.layoutDirection, layoutDirection)
            .environment(\.scenePhase, scenePhase)
            .environment(\.openURL, openURL)
            .environment(\.defaultMinListRowHeight, defaultMinListRowHeight)
            .environment(\.conversationDetailedTranscript, conversationDetailedTranscript)
            .environment(\.phoneConversationDetailIsActive, phoneConversationDetailIsActive)
            .environment(\.phoneConversationKeyboardVisible, phoneConversationKeyboardVisible)
            .environment(\.openSubagentSession, openSubagentSession)
            .environment(\.presentConversationImageGallery, presentConversationImageGallery)
            .environment(\.conversationHTMLContext, conversationHTMLContext)
            .environment(\.conversationA2UIContext, conversationA2UIContext)
            .environment(\.automaticPreviewMessageID, automaticPreviewMessageID)
            .environment(\.conversationOpenDevices, conversationOpenDevices)
            .environment(\.horizontalSizeClass, horizontalSizeClass)
            .environment(\.verticalSizeClass, verticalSizeClass)
            .environment(\.workbenchHeaderEmbedsDraftTargetMenu, workbenchHeaderEmbedsDraftTargetMenu)
            .environment(\.copyTechnicalDetail, copyTechnicalDetail)
            .environment(\.themeInterfaceStyle, themeInterfaceStyle)
            .environment(\.themePreset, themePreset)
            .environment(\.themeSystemColorScheme, themeSystemColorScheme)
            .environment(\.conversationMediaLayoutWillChange, mediaLayoutWillChange)
            .environment(\.conversationDeferredMedia, deferredMedia)
            .environment(\.conversationBindAnchorView, bindAnchorView)
    }
}

/// 顶栏滚过加深层的量化采样值，仅在档位变化时通知 SwiftUI overlay。
struct ConversationTimelineTopEdgeSample: Equatable {
    var intensity: Double = 0
    var topInset: CGFloat = 0
}

/// 系统边缘与紧凑导航的加深层共用列表实际采用的顶部留白。
@MainActor
final class ConversationTimelineScrollEdges {
    private let scrollView: UIScrollView
    private var deepensTopEdge = false
    private var updateScheduled = false
    private var topEdgeSample: Binding<ConversationTimelineTopEdgeSample>?

    var appliedSample: ConversationTimelineTopEdgeSample? { topEdgeSample?.wrappedValue }

    init(scrollView: UIScrollView) {
        self.scrollView = scrollView
    }

    func configure(
        allowsTopUnderlap: Bool,
        deepensTopScrollEdge: Bool,
        hidesBottomScrollEdge: Bool,
        topEdgeSample: Binding<ConversationTimelineTopEdgeSample>
    ) {
        guard #available(iOS 26.0, *) else { return }
        let hidesTopEdge = !allowsTopUnderlap || scrollView.adjustedContentInset.top <= 0.5
        self.topEdgeSample = topEdgeSample
        deepensTopEdge = !hidesTopEdge && deepensTopScrollEdge

        // 松手后重放暂缓的行更新时，避免反复设置同一组系统效果。
        let top = scrollView.topEdgeEffect
        let bottom = scrollView.bottomEdgeEffect
        if top.style != .soft { top.style = .soft }
        if top.isHidden != hidesTopEdge { top.isHidden = hidesTopEdge }
        if bottom.style != .soft { bottom.style = .soft }
        if bottom.isHidden != hidesBottomScrollEdge { bottom.isHidden = hidesBottomScrollEdge }
    }

    func detach() {
        topEdgeSample = nil
    }

    private var currentSample: ConversationTimelineTopEdgeSample {
        guard deepensTopEdge else { return ConversationTimelineTopEdgeSample() }
        let topInset = scrollView.adjustedContentInset.top
        let underlap = scrollView.contentOffset.y + topInset
        return ConversationTimelineTopEdgeSample(
            intensity: WorkbenchTopScrollEdgeBoostRamp.intensity(forUnderlap: underlap),
            topInset: topInset.rounded()
        )
    }

    func updateBoostIfNeeded() {
        guard !updateScheduled, let appliedSample, appliedSample != currentSample else { return }
        // 设置 inset、重载和自动贴底都可能在 updateUIViewController 内同步触发 didScroll。
        // 等本轮更新结束再读最终位置和最新绑定，只与 SwiftUI 的实际值去重。
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateScheduled = false
            guard let binding = self.topEdgeSample else { return }
            let sample = self.currentSample
            if binding.wrappedValue != sample {
                binding.wrappedValue = sample
            }
        }
    }
}

struct ConversationTimelineCollectionView: UIViewControllerRepresentable {
    let listResetKey: Int
    let epoch: Int
    let rows: [ConversationTimelineCollectionRow]
    let tailSentinelHeight: CGFloat
    let contentInsets: UIEdgeInsets
    let visibleBottomInWindow: CGFloat?
    let environment: ConversationTimelineEnvironmentBridge
    let environmentToken: Int
    let canvasColor: UIColor
    let allowsTopUnderlap: Bool
    let deepensTopScrollEdge: Bool
    let hidesBottomScrollEdge: Bool
    let keyboardDismissMode: UIScrollView.KeyboardDismissMode
    let accessibilityReduceMotion: Bool
    let isDetailActive: Bool
    let scrollController: ConversationTimelineScrollController
    let onReachedHistoryStart: () -> Void
    let topEdgeSample: Binding<ConversationTimelineTopEdgeSample>

    func makeUIViewController(context: Context) -> ConversationTimelineCollectionViewController {
        ConversationTimelineCollectionViewController()
    }

    func updateUIViewController(_ controller: ConversationTimelineCollectionViewController, context: Context) {
        controller.apply(
            listResetKey: listResetKey,
            epoch: epoch,
            rows: rows,
            tailSentinelHeight: tailSentinelHeight,
            contentInsets: contentInsets,
            visibleBottomInWindow: visibleBottomInWindow,
            environment: environment,
            environmentToken: environmentToken,
            canvasColor: canvasColor,
            allowsTopUnderlap: allowsTopUnderlap,
            deepensTopScrollEdge: deepensTopScrollEdge,
            hidesBottomScrollEdge: hidesBottomScrollEdge,
            keyboardDismissMode: keyboardDismissMode,
            accessibilityReduceMotion: accessibilityReduceMotion,
            isDetailActive: isDetailActive,
            scrollController: scrollController,
            onReachedHistoryStart: onReachedHistoryStart,
            topEdgeSample: topEdgeSample
        )
    }

    static func dismantleUIViewController(_ controller: ConversationTimelineCollectionViewController, coordinator: ()) {
        controller.scrollEdges.detach()
        controller.detachChildHostingControllers()
    }
}

@MainActor
final class ConversationTimelineCollectionViewController: UIViewController,
    UICollectionViewDataSource,
    UICollectionViewDelegate,
    UIGestureRecognizerDelegate
{
    private static let rowCellReuseID = "conversation.timeline.row"
    private static let sentinelCellReuseID = "conversation.timeline.sentinel"

    private let layout = ConversationTimelineCollectionLayout()
    private lazy var collectionView: UICollectionView = {
        let view = UICollectionView(frame: .zero, collectionViewLayout: layout)
        view.backgroundColor = .clear
        view.alwaysBounceVertical = true
        view.showsHorizontalScrollIndicator = false
        // 由外层 SwiftUI safeAreaInsets 精确驱动 contentInset，既支持真机顶栏/底栏滑过，
        // 又严格遵循快照和宿主容器的 safeAreaRegions 配置，不窃取底层窗口状态栏高度。
        view.contentInsetAdjustmentBehavior = .never
        view.selfSizingInvalidation = .enabledIncludingConstraints
        view.isPrefetchingEnabled = false
        view.dataSource = self
        view.delegate = self
        view.register(ConversationTimelineHostingCell.self, forCellWithReuseIdentifier: Self.rowCellReuseID)
        view.register(UICollectionViewCell.self, forCellWithReuseIdentifier: Self.sentinelCellReuseID)
        return view
    }()

    private var displayedRows: [ConversationTimelineCollectionRow] = []
    private var displayedRowIDs: [String] = []
    private var environmentBridge: ConversationTimelineEnvironmentBridge?
    private var currentListResetKey: Int?
    private var currentEpoch: Int = -1
    private var boundEpoch: Int = -1
    private weak var boundController: ConversationTimelineScrollController?
    private var currentEnvironmentToken: Int = 0
    private var currentTailSentinelHeight = ConversationMetrics.timelineTailSentinelHeight
    private var hasLoadedInitialData = false
    private struct ReadingBeforeResize {
        let anchor: CapturedLayoutAnchor
        let width: CGFloat
        let topInset: CGFloat
        var fitEntireConversation = false
    }

    private var readingBeforeResize: ReadingBeforeResize?
    private var lastObservedOffsetY: CGFloat = 0
    private var lastObservedBoundsSize: CGSize = .zero
    private var lastObservedSafeAreaInsets: UIEdgeInsets = .zero
    private var isDetailActive = true
    private var reducesMotion = false
    private(set) lazy var scrollEdges = ConversationTimelineScrollEdges(scrollView: collectionView)
    private var onReachedHistoryStart: (() -> Void)?
    private var isApplyingProgrammaticBatch = false
    private var panTrackingActive = false
    private weak var scrollController: ConversationTimelineScrollController?
    private var requestedContentInsets: UIEdgeInsets = .zero
    private var visibleBottomInWindow: CGFloat?

    private struct DeferredRowUpdate {
        let rows: [ConversationTimelineCollectionRow]
        let tailSentinelHeight: CGFloat
        let environment: ConversationTimelineEnvironmentBridge
        let environmentToken: Int
    }
    private var deferredRowUpdate: DeferredRowUpdate?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        collectionView.frame = view.bounds
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(collectionView)

        collectionView.panGestureRecognizer.addTarget(self, action: #selector(handlePanGesture(_:)))

        let dismissTap = UITapGestureRecognizer(target: self, action: #selector(handleBackgroundTap))
        dismissTap.cancelsTouchesInView = false
        dismissTap.delaysTouchesBegan = false
        dismissTap.delaysTouchesEnded = false
        dismissTap.delegate = self
        collectionView.addGestureRecognizer(dismissTap)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        bindControllerIfNeeded()
        reportGeometryAndTailVisibility()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let controller = scrollController {
            applyContentInsetsIfNeeded(resolvedContentInsets(), scrollController: controller)
        }
        let boundsSize = collectionView.bounds.size
        let insets = collectionView.adjustedContentInset
        let sizeChanged = abs(boundsSize.width - lastObservedBoundsSize.width) > 0.5
            || abs(boundsSize.height - lastObservedBoundsSize.height) > 0.5
        let insetsChanged = abs(insets.top - lastObservedSafeAreaInsets.top) > 0.5
            || abs(insets.bottom - lastObservedSafeAreaInsets.bottom) > 0.5

        if sizeChanged || insetsChanged {
            let widthChanged = abs(boundsSize.width - lastObservedBoundsSize.width) > 0.5
            lastObservedBoundsSize = boundsSize
            lastObservedSafeAreaInsets = insets
            if widthChanged {
                layout.invalidateLayout()
            }
            if let controller = scrollController,
               (controller.mode == .initialPositioning || controller.mode == .followingTail),
               !controller.isInteracting,
               !isUserScrollingNow,
               boundsSize.height > 0 {
                snapToBottomIfNeeded(animated: false)
            }
            reportGeometryAndTailVisibility()
            scrollEdges.updateBoostIfNeeded()
        }
    }

    func apply(
        listResetKey: Int,
        epoch: Int,
        rows: [ConversationTimelineCollectionRow],
        tailSentinelHeight: CGFloat,
        contentInsets: UIEdgeInsets,
        visibleBottomInWindow: CGFloat?,
        environment: ConversationTimelineEnvironmentBridge,
        environmentToken: Int,
        canvasColor: UIColor,
        allowsTopUnderlap: Bool,
        deepensTopScrollEdge: Bool,
        hidesBottomScrollEdge: Bool,
        keyboardDismissMode: UIScrollView.KeyboardDismissMode,
        accessibilityReduceMotion: Bool,
        isDetailActive: Bool,
        scrollController: ConversationTimelineScrollController,
        onReachedHistoryStart: @escaping () -> Void = {},
        topEdgeSample: Binding<ConversationTimelineTopEdgeSample>
    ) {
        if !isDetailActive || currentEpoch != epoch || currentListResetKey != listResetKey
            || self.scrollController !== scrollController || scrollController.mode != .readingHistory {
            readingBeforeResize = nil
        }
        self.scrollController = scrollController
        self.isDetailActive = isDetailActive
        self.reducesMotion = accessibilityReduceMotion
        self.onReachedHistoryStart = onReachedHistoryStart
        self.environmentBridge = environment

        view.backgroundColor = canvasColor
        collectionView.keyboardDismissMode = keyboardDismissMode
        requestedContentInsets = contentInsets
        self.visibleBottomInWindow = visibleBottomInWindow
        applyContentInsetsIfNeeded(resolvedContentInsets(), scrollController: scrollController)
        scrollEdges.configure(
            allowsTopUnderlap: allowsTopUnderlap,
            deepensTopScrollEdge: deepensTopScrollEdge,
            hidesBottomScrollEdge: hidesBottomScrollEdge,
            topEdgeSample: topEdgeSample
        )
        syncLayoutInteractionState(with: scrollController)

        let pixelSnappedSentinel = pixelAlignedUp(tailSentinelHeight)
        let listResetChanged = currentListResetKey != listResetKey || currentEpoch != epoch
        if listResetChanged {
            deferredRowUpdate = nil
            currentListResetKey = listResetKey
            currentEpoch = epoch
            currentEnvironmentToken = environmentToken
            currentTailSentinelHeight = pixelSnappedSentinel
            layout.resetCache()
            displayedRows = rows
            displayedRowIDs = rows.map(\.descriptor.id)
            layout.update(
                items: rows.map(\.descriptor),
                tailSentinelHeight: pixelSnappedSentinel,
                layoutToken: environmentToken
            )
            isApplyingProgrammaticBatch = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            UIView.performWithoutAnimation {
                collectionView.reloadData()
                hasLoadedInitialData = true
                if collectionView.bounds.height > 0, !rows.isEmpty {
                    collectionView.layoutIfNeeded()
                    if scrollController.mode == .initialPositioning || scrollController.mode == .followingTail {
                        snapToBottomIfNeeded(animated: false)
                        collectionView.layoutIfNeeded()
                        snapToBottomIfNeeded(animated: false)
                    }
                }
            }
            CATransaction.commit()
            isApplyingProgrammaticBatch = false

            bindControllerIfNeeded()
            reportGeometryAndTailVisibility()
            scrollEdges.updateBoostIfNeeded()
            return
        }

        bindControllerIfNeeded()
        let userScrolling = scrollController.isInteracting || isUserScrollingNow
        if userScrolling, hasLoadedInitialData {
            // 手势或惯性滚动期间禁止插入/删除尾部状态行或加载入口行，等停稳后一次性重放。
            deferredRowUpdate = DeferredRowUpdate(
                rows: rows,
                tailSentinelHeight: pixelSnappedSentinel,
                environment: environment,
                environmentToken: environmentToken
            )
            scrollEdges.updateBoostIfNeeded()
            return
        }
        deferredRowUpdate = nil
        applyIncrementalRowUpdate(
            rows: rows,
            tailSentinelHeight: pixelSnappedSentinel,
            environment: environment,
            environmentToken: environmentToken,
            scrollController: scrollController
        )
    }

    private func pixelAlignedUp(_ value: CGFloat) -> CGFloat {
        let scale = view.window?.screen.scale ?? traitCollection.displayScale
        let resolvedScale = scale > 0 ? scale : 2
        return max(1, (value * resolvedScale).rounded(.up) / resolvedScale)
    }

    private func flushDeferredRowUpdateIfNeeded() {
        guard let deferred = deferredRowUpdate,
              let controller = scrollController,
              !controller.isInteracting,
              !isUserScrollingNow else { return }
        deferredRowUpdate = nil
        applyIncrementalRowUpdate(
            rows: deferred.rows,
            tailSentinelHeight: deferred.tailSentinelHeight,
            environment: deferred.environment,
            environmentToken: deferred.environmentToken,
            scrollController: controller
        )
    }

    static func batchDifference(
        from oldIDs: [String], to newIDs: [String], idsChanged: Bool, canBatchUpdate: () -> Bool
    ) -> CollectionDifference<String>? {
        // 纯内容更新不需要检查列表结构，也不需要为新旧行分别建集合判重。
        guard idsChanged, canBatchUpdate(),
              Set(newIDs).count == newIDs.count,
              Set(oldIDs).count == oldIDs.count else { return nil }
        return newIDs.difference(from: oldIDs)
    }

    private func applyIncrementalRowUpdate(
        rows: [ConversationTimelineCollectionRow],
        tailSentinelHeight: CGFloat,
        environment: ConversationTimelineEnvironmentBridge,
        environmentToken: Int,
        scrollController: ConversationTimelineScrollController
    ) {
        self.environmentBridge = environment
        let newIDs = rows.map(\.descriptor.id)
        let idsChanged = newIDs != displayedRowIDs
        let environmentChanged = currentEnvironmentToken != environmentToken
        let sentinelChanged = abs(currentTailSentinelHeight - tailSentinelHeight) > 0.5
        let contentChanged = idsChanged || environmentChanged || sentinelChanged || hasContentHashDifference(newRows: rows)
        guard contentChanged else {
            scrollEdges.updateBoostIfNeeded()
            return
        }

        let userScrolling = scrollController.isInteracting || isUserScrollingNow
        if !userScrolling, collectionView.window != nil, hasLoadedInitialData {
            collectionView.layoutIfNeeded()
        }

        let pinToBottom = (scrollController.mode == .initialPositioning || scrollController.mode == .followingTail)
            && !userScrolling
        let capturedAnchor: CapturedLayoutAnchor? = (!pinToBottom && !userScrolling && hasLoadedInitialData)
            ? captureVisibleLayoutAnchor()
            : nil

        let oldIDs = displayedRowIDs
        let diff = Self.batchDifference(from: oldIDs, to: newIDs, idsChanged: idsChanged) {
            hasLoadedInitialData
                && collectionView.window != nil
                && collectionView.numberOfSections == 2
                && collectionView.numberOfItems(inSection: 0) == oldIDs.count
        }

        let oldContentHeight = layout.collectionViewContentSize.height
        currentEnvironmentToken = environmentToken
        currentTailSentinelHeight = tailSentinelHeight
        displayedRows = rows
        displayedRowIDs = newIDs
        layout.update(
            items: rows.map(\.descriptor),
            tailSentinelHeight: tailSentinelHeight,
            layoutToken: environmentToken
        )
        let estimatedHeightChanged = abs(layout.collectionViewContentSize.height - oldContentHeight) > 0.5

        let targetOffsetY = resolvedTargetOffsetY(
            pinToBottom: pinToBottom,
            capturedAnchor: capturedAnchor,
            newRows: rows
        )

        isApplyingProgrammaticBatch = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation {
            layout.pendingTargetOffsetY = targetOffsetY
            if idsChanged {
                if let diff {
                    var removals: [IndexPath] = []
                    var insertions: [IndexPath] = []
                    for change in diff {
                        switch change {
                        case let .remove(offset, _, _):
                            removals.append(IndexPath(item: offset, section: 0))
                        case let .insert(offset, _, _):
                            insertions.append(IndexPath(item: offset, section: 0))
                        }
                    }
                    collectionView.performBatchUpdates {
                        if !removals.isEmpty { collectionView.deleteItems(at: removals) }
                        if !insertions.isEmpty { collectionView.insertItems(at: insertions) }
                    }
                } else {
                    collectionView.reloadData()
                    hasLoadedInitialData = true
                }
            } else if environmentChanged || sentinelChanged || estimatedHeightChanged {
                layout.invalidateLayout()
            }

            let reconfiguredVisible = reconfigureVisibleCellsIfNeeded(force: environmentChanged)

            // 必须在 layoutIfNeeded 之前写入初始目标 offset；layoutIfNeeded 内可能触发
            // 上方未测行自测量和 ReadingLine 精校，不能在之后用布局前的估算 offset 覆盖结果。
            if let targetOffsetY {
                let clamped = clampedOffsetY(targetOffsetY)
                if abs(collectionView.contentOffset.y - clamped) >= 0.5 {
                    collectionView.contentOffset = CGPoint(x: collectionView.contentOffset.x, y: clamped)
                }
            }
            if idsChanged || estimatedHeightChanged || reconfiguredVisible || targetOffsetY != nil {
                collectionView.layoutIfNeeded()
            }
            if pinToBottom, collectionView.bounds.height > 0 {
                snapToBottomIfNeeded(animated: false)
            }
            layout.pendingTargetOffsetY = nil
        }
        CATransaction.commit()
        isApplyingProgrammaticBatch = false

        reportGeometryAndTailVisibility()
        scrollEdges.updateBoostIfNeeded()
    }

    // MARK: - UICollectionViewDataSource

    func numberOfSections(in collectionView: UICollectionView) -> Int {
        2
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        section == 0 ? displayedRows.count : 1
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        if indexPath.section == 1 {
            let cell = collectionView.dequeueReusableCell(
                withReuseIdentifier: Self.sentinelCellReuseID,
                for: indexPath
            )
            cell.backgroundColor = .clear
            cell.backgroundConfiguration = .clear()
            cell.isUserInteractionEnabled = false
            cell.accessibilityElementsHidden = true
            return cell
        }

        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: Self.rowCellReuseID,
            for: indexPath
        ) as! ConversationTimelineHostingCell
        if displayedRows.indices.contains(indexPath.item) {
            configure(cell: cell, with: displayedRows[indexPath.item], force: false)
        }
        return cell
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard isDetailActive else { return }
        readingBeforeResize = nil
        layout.isUserScrolling = true
        layout.isTailPinned = false
        scrollController?.phaseChanged(.interacting, epoch: currentEpoch)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard isDetailActive else { return }
        if decelerate {
            layout.isUserScrolling = true
            scrollController?.phaseChanged(.decelerating, epoch: currentEpoch)
        } else {
            finishUserScroll(scrollView)
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard isDetailActive else { return }
        finishUserScroll(scrollView)
    }

    private func finishUserScroll(_ scrollView: UIScrollView) {
        panTrackingActive = false
        layout.isUserScrolling = false
        scrollController?.phaseChanged(.idle, epoch: currentEpoch)
        if let controller = scrollController {
            syncLayoutInteractionState(with: controller)
        }
        flushDeferredRowUpdateIfNeeded()
        // 同一双栏列表转到竖屏可能恰好放下全文。UIKit 会把 offset 夹到顶部，
        // 因此在手势结束时记住实际阅读的行，避免把临时的顶部当成新落点。
        if traitCollection.userInterfaceIdiom == .pad, scrollController?.mode == .readingHistory,
           let anchor = captureVisibleLayoutAnchor() {
            readingBeforeResize = ReadingBeforeResize(
                anchor: anchor, width: collectionView.bounds.width, topInset: collectionView.adjustedContentInset.top
            )
        }
        if scrollController?.isTailVisible == true {
            // 快速划到底时，最后一次 didScroll 可能早于最新回复的 cell 挂载。
            scrollView.layoutIfNeeded()
            reportGeometryAndTailVisibility()
        }
        // 只在一次用户拖动结束时触发一次。首屏挂载、程序定位、前插后的布局回调不能连拉整段历史。
        guard !isApplyingProgrammaticBatch,
              scrollView.contentOffset.y + scrollView.adjustedContentInset.top <= 60 else { return }
        onReachedHistoryStart?()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard isDetailActive else { return }
        layout.isUserScrolling = false
        scrollController?.phaseChanged(.idle, epoch: currentEpoch)
        if let controller = scrollController {
            syncLayoutInteractionState(with: controller)
        }
        flushDeferredRowUpdateIfNeeded()
        reportGeometryAndTailVisibility()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let currentY = scrollView.contentOffset.y
        let delta = currentY - lastObservedOffsetY
        lastObservedOffsetY = currentY
        if !isApplyingProgrammaticBatch {
            layout.lastScrollDeltaY = delta
            if let controller = scrollController {
                syncLayoutInteractionState(with: controller)
            }
            reportGeometryAndTailVisibility()
        }
        scrollEdges.updateBoostIfNeeded()
    }

    // MARK: - Gestures

    @objc private func handlePanGesture(_ gesture: UIPanGestureRecognizer) {
        guard isDetailActive else { return }
        switch gesture.state {
        case .began:
            panTrackingActive = true
            layout.isUserScrolling = true
            layout.isTailPinned = false
            if !collectionView.isDragging, scrollController?.isInteracting != true {
                scrollController?.phaseChanged(.tracking, epoch: currentEpoch)
            }
        case .ended, .cancelled, .failed:
            guard panTrackingActive else { return }
            panTrackingActive = false
            if !collectionView.isDragging && !collectionView.isDecelerating {
                layout.isUserScrolling = false
                scrollController?.phaseChanged(.idle, epoch: currentEpoch)
                if let controller = scrollController {
                    syncLayoutInteractionState(with: controller)
                }
                flushDeferredRowUpdateIfNeeded()
            }
        default:
            break
        }
    }

    @objc private func handleBackgroundTap() {
        KeyboardDismissal.dismiss()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var current: UIView? = touch.view
        while let view = current, view !== collectionView {
            if let textField = view as? UITextField, textField.isEnabled { return false }
            if let textView = view as? UITextView, textView.isEditable { return false }
            if let control = view as? UIControl, control.isEnabled { return false }
            current = view.superview
        }
        return true
    }

    // MARK: - Private Helpers

    private var isUserScrollingNow: Bool {
        collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating
    }

    private func syncLayoutInteractionState(with controller: ConversationTimelineScrollController) {
        layout.isUserScrolling = controller.isInteracting || isUserScrollingNow
        layout.isTailPinned = (controller.mode == .initialPositioning || controller.mode == .followingTail)
            && !layout.isUserScrolling
        layout.hasActiveReadingLineAnchor = controller.hasActiveReadingLineAnchor
    }

    private func bindControllerIfNeeded(force: Bool = false) {
        guard let controller = scrollController, currentEpoch >= 0 else { return }
        let epoch = currentEpoch
        if !force, boundEpoch == epoch, boundController === controller {
            return
        }
        boundEpoch = epoch
        boundController = controller
        controller.bind(scrollView: collectionView, epoch: epoch)
        controller.connect(epoch: epoch) { [weak self] command in
            self?.executeScrollCommand(command)
        }
    }

    private func executeScrollCommand(_ command: ConversationTimelineScrollCommand) {
        let shouldAnimate = command.animated && !reducesMotion
        switch command.target {
        case .tail:
            if let controller = scrollController {
                syncLayoutInteractionState(with: controller)
            }
            snapToBottomIfNeeded(animated: shouldAnimate)
            if !shouldAnimate {
                collectionView.layoutIfNeeded()
                snapToBottomIfNeeded(animated: false)
            }
        case let .offset(offset):
            let clamped = clampedOffsetY(offset)
            collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: clamped), animated: false)
        case let .item(id):
            scrollToItem(id: id, alignTop: false, animated: shouldAnimate)
        case let .anchorItem(id):
            scrollToItem(id: id, alignTop: true, animated: false)
            collectionView.layoutIfNeeded()
        }
        reportGeometryAndTailVisibility()
    }

    private func scrollToItem(id: String, alignTop: Bool, animated: Bool) {
        guard let frame = layout.frame(forItemID: id) else { return }
        let targetY: CGFloat
        if alignTop {
            targetY = frame.minY - collectionView.adjustedContentInset.top
        } else {
            targetY = frame.maxY - collectionView.bounds.height + collectionView.adjustedContentInset.bottom
        }
        let clamped = clampedOffsetY(targetY)
        collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: clamped), animated: animated)
    }

    private var scrollRange: ClosedRange<CGFloat> {
        let insets = collectionView.adjustedContentInset
        let minY = -insets.top
        let bottom = layout.collectionViewContentSize.height - collectionView.bounds.height + insets.bottom
        return minY...max(minY, bottom)
    }

    private func snapToBottomIfNeeded(animated: Bool) {
        guard collectionView.bounds.height > 0, layout.collectionViewContentSize.height > 0 else { return }
        let maxY = scrollRange.upperBound
        if abs(collectionView.contentOffset.y - maxY) >= 0.5 {
            collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: maxY), animated: animated)
        }
    }

    private func clampedOffsetY(_ proposed: CGFloat) -> CGFloat {
        let range = scrollRange
        return min(range.upperBound, max(range.lowerBound, proposed))
    }

    private func resolvedContentInsets() -> UIEdgeInsets {
        var insets = requestedContentInsets
        guard insets.bottom > 0 || visibleBottomInWindow != nil, let window = view.window else { return insets }
        insets.bottom = ConversationTimelineCollectionInsets.resolvedBottom(
            requested: insets.bottom,
            viewFrameInWindow: view.convert(view.bounds, to: window),
            windowBounds: window.bounds,
            visibleBottomInWindow: visibleBottomInWindow
        )
        return insets
    }

    func applyContentInsetsIfNeeded(
        _ nextInsets: UIEdgeInsets,
        scrollController: ConversationTimelineScrollController
    ) {
        let old = collectionView.contentInset
        guard abs(old.top - nextInsets.top) > 0.5
            || abs(old.bottom - nextInsets.bottom) > 0.5
            || abs(old.left - nextInsets.left) > 0.5
            || abs(old.right - nextInsets.right) > 0.5 else { return }
        let wasAtTop = abs(collectionView.contentOffset.y - (-old.top)) <= 1
        collectionView.contentInset = nextInsets
        collectionView.verticalScrollIndicatorInsets = nextInsets
        if !scrollController.isInteracting, !isUserScrollingNow, collectionView.bounds.height > 0 {
            if scrollController.mode == .initialPositioning || scrollController.mode == .followingTail {
                snapToBottomIfNeeded(animated: false)
            } else {
                if wasAtTop {
                    collectionView.contentOffset = CGPoint(x: collectionView.contentOffset.x, y: -nextInsets.top)
                }
                // 宽度先到、键盘和长草稿的最终遮挡后到时，消息行和列表大小都不再变化。
                // 直接使用本次 inset 结算后的范围，不能等下一次 layout 或滚动事件。
                if readingBeforeResize != nil {
                    restoreReadingAfterFit(controller: scrollController, range: scrollRange)
                }
            }
        }
    }

    private func restoreReadingAfterFit(
        controller: ConversationTimelineScrollController, range: ClosedRange<CGFloat>
    ) {
        guard let reading = readingBeforeResize else { return }
        let minY = range.lowerBound
        let maxY = range.upperBound
        guard controller.mode == .readingHistory, !controller.isInteracting else {
            readingBeforeResize = nil
            return
        }
        guard !isApplyingProgrammaticBatch, !isUserScrollingNow, collectionView.window != nil else { return }
        let widthChanged = abs(collectionView.bounds.width - reading.width) > 0.5
        if widthChanged, maxY - minY < 0.5 {
            readingBeforeResize?.fitEntireConversation = true
            return
        }
        guard reading.fitEntireConversation, !widthChanged,
              let proposed = resolvedTargetOffsetY(
                  pinToBottom: false, capturedAnchor: reading.anchor, newRows: displayedRows
              ) else { return }
        // 键盘、草稿和视口分帧结算。等原行真正能落在可读位置，再消费本次往返。
        let target = proposed + reading.topInset + minY
        guard target <= maxY + 0.5, target >= minY - 0.5 else { return }
        readingBeforeResize?.fitEntireConversation = false
        if abs(collectionView.contentOffset.y - target) > 0.5 {
            collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: target), animated: false)
        }
    }

    private func reportGeometryAndTailVisibility() {
        guard let controller = scrollController, currentEpoch >= 0 else { return }
        let contentHeight = layout.collectionViewContentSize.height
        let range = scrollRange
        let minY = range.lowerBound
        let maxY = range.upperBound
        restoreReadingAfterFit(controller: controller, range: range)
        let offsetY = collectionView.contentOffset.y
        let metrics = ConversationTimelineScrollMetrics(
            isNearBottom: maxY - offsetY <= 120,
            contentOffsetY: offsetY,
            contentHeight: contentHeight,
            minimumOffsetY: minY,
            maximumOffsetY: maxY
        )
        controller.geometryChanged(metrics, epoch: currentEpoch) { [weak self] in
            self?.bindControllerIfNeeded(force: true)
        }
        let sentinelRect = layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 1))?.frame ?? .zero
        let visibleRect = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        let intersection = sentinelRect.intersection(visibleRect)
        let tailVisible = !sentinelRect.isEmpty && !intersection.isNull && intersection.height >= sentinelRect.height * 0.5
        // The bottom sentinel can be visible with a long tool summary covering
        // the reply. Only acknowledge messages actually mounted in the viewport.
        var visibleRows = Set<String>()
        if tailVisible, environmentBridge?.automaticPreviewMessageID != nil, collectionView.window != nil {
            for case let cell as ConversationTimelineHostingCell in collectionView.visibleCells {
                guard let id = cell.renderedItemID, cell.frame.intersection(visibleRect).height >= 12 else { continue }
                visibleRows.insert(id)
            }
        }
        controller.tailVisibilityChanged(tailVisible, epoch: currentEpoch, rows: visibleRows)
    }

    private func hasContentHashDifference(newRows: [ConversationTimelineCollectionRow]) -> Bool {
        guard newRows.count == displayedRows.count else { return true }
        for index in newRows.indices where newRows[index].descriptor.contentHash != displayedRows[index].descriptor.contentHash {
            return true
        }
        return false
    }

    private struct CapturedLayoutAnchor {
        let rowID: String
        let anchorMessageIDs: Set<UUID>
        let oldContentMinY: CGFloat
        let oldOffsetY: CGFloat
    }

    private func captureVisibleLayoutAnchor() -> CapturedLayoutAnchor? {
        guard !displayedRows.isEmpty, collectionView.bounds.height > 0 else { return nil }
        let visibleBounds = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        let readingY = visibleBounds.minY + visibleBounds.height / 3

        var bestItem: (index: Int, frame: CGRect, distance: CGFloat)?
        for indexPath in collectionView.indexPathsForVisibleItems where indexPath.section == 0 {
            guard displayedRows.indices.contains(indexPath.item),
                  let frame = layout.frame(forItemAt: indexPath.item),
                  frame.intersects(visibleBounds) else { continue }
            let distance = max(frame.minY - readingY, readingY - frame.maxY, 0)
            if bestItem == nil || distance < bestItem!.distance || (distance == bestItem!.distance && frame.minY < bestItem!.frame.minY) {
                bestItem = (indexPath.item, frame, distance)
            }
        }
        guard let best = bestItem else { return nil }
        let descriptor = displayedRows[best.index].descriptor
        return CapturedLayoutAnchor(
            rowID: descriptor.id,
            anchorMessageIDs: Set(descriptor.anchorMessageIDs),
            oldContentMinY: best.frame.minY,
            oldOffsetY: collectionView.contentOffset.y
        )
    }

    private func resolvedTargetOffsetY(
        pinToBottom: Bool,
        capturedAnchor: CapturedLayoutAnchor?,
        newRows: [ConversationTimelineCollectionRow]
    ) -> CGFloat? {
        guard collectionView.bounds.height > 0 else { return nil }
        if pinToBottom {
            let minY = -collectionView.adjustedContentInset.top
            return max(
                minY,
                layout.collectionViewContentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom
            )
        }
        guard let anchor = capturedAnchor else { return nil }
        let targetIndex: Int?
        if let directIndex = layout.index(forItemID: anchor.rowID) {
            targetIndex = directIndex
        } else if !anchor.anchorMessageIDs.isEmpty {
            targetIndex = newRows.firstIndex { row in
                row.descriptor.anchorMessageIDs.contains { anchor.anchorMessageIDs.contains($0) }
            }
        } else {
            targetIndex = nil
        }
        guard let targetIndex, let newFrame = layout.frame(forItemAt: targetIndex) else { return nil }
        return anchor.oldOffsetY + (newFrame.minY - anchor.oldContentMinY)
    }

    @discardableResult
    private func reconfigureVisibleCellsIfNeeded(force: Bool) -> Bool {
        var didReconfigure = false
        for indexPath in collectionView.indexPathsForVisibleItems where indexPath.section == 0 {
            guard displayedRows.indices.contains(indexPath.item),
                  let cell = collectionView.cellForItem(at: indexPath) as? ConversationTimelineHostingCell else {
                continue
            }
            if configure(cell: cell, with: displayedRows[indexPath.item], force: force) {
                cell.invalidateIntrinsicContentSize()
                didReconfigure = true
            }
        }
        return didReconfigure
    }

    func detachChildHostingControllers() {
        for child in children {
            child.willMove(toParent: nil)
            child.viewIfLoaded?.removeFromSuperview()
            child.removeFromParent()
        }
    }

    @discardableResult
    private func configure(cell: ConversationTimelineHostingCell, with row: ConversationTimelineCollectionRow, force: Bool) -> Bool {
        guard let bridge = environmentBridge else { return false }
        if !force,
           cell.renderedItemID == row.descriptor.id,
           cell.renderedContentHash == row.descriptor.contentHash,
           cell.renderedEnvironmentToken == currentEnvironmentToken {
            return false
        }
        cell.renderedItemID = row.descriptor.id
        cell.renderedContentHash = row.descriptor.contentHash
        cell.renderedEnvironmentToken = currentEnvironmentToken
        cell.minimumRowHeight = row.descriptor.minimumHeight
        cell.backgroundColor = .clear
        cell.backgroundConfiguration = .clear()

        let insets = row.insets
        let content = row.makeContent()
        let rootView = AnyView(
            bridge.wrap(
                content
                    .padding(.top, insets.top)
                    .padding(.leading, insets.leading)
                    .padding(.bottom, insets.bottom)
                    .padding(.trailing, insets.trailing)
                    .frame(maxWidth: .infinity, alignment: .leading)
            )
            // 按稳定行 ID 锚定托管子树身份：同行更新保留 @State，复用给不同行时干净重置状态。
            .id(row.descriptor.id)
        )
        cell.configure(rootView: rootView, parent: self)
        return true
    }
}

private final class ConversationTimelineHostingCell: UICollectionViewCell {
    var renderedItemID: String?
    var renderedContentHash: Int?
    var renderedEnvironmentToken: Int?
    var minimumRowHeight: CGFloat = 0

    private var hostingController: UIHostingController<AnyView>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        insetsLayoutMarginsFromSafeArea = false
        contentView.insetsLayoutMarginsFromSafeArea = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(rootView: AnyView, parent: UIViewController) {
        if let hostingController {
            if hostingController.parent !== parent {
                hostingController.willMove(toParent: nil)
                hostingController.removeFromParent()
                parent.addChild(hostingController)
                hostingController.didMove(toParent: parent)
            }
            hostingController.rootView = rootView
            hostingController.view.invalidateIntrinsicContentSize()
            return
        }

        let controller = UIHostingController(rootView: rootView)
        // 整个时间线的安全区已由 collectionView.contentInset 统一承担；
        // 关闭 cell 内宿主控制器的 safeAreaRegions，彻底阻止窗口状态栏/灵动岛/Home 条
        // 在行滚入顶部或底部安全区时向行高叠加 32~62pt 幽灵高度。
        controller.safeAreaRegions = []
        controller.sizingOptions = [.intrinsicContentSize]
        controller.view.backgroundColor = .clear
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        controller.view.insetsLayoutMarginsFromSafeArea = false
        controller.view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        controller.view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        parent.addChild(controller)
        contentView.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            controller.view.topAnchor.constraint(equalTo: contentView.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
        controller.didMove(toParent: parent)
        hostingController = controller
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        renderedItemID = nil
        renderedContentHash = nil
        renderedEnvironmentToken = nil
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let targetWidth = layoutAttributes.size.width
        guard targetWidth > 0, let hostingController else { return layoutAttributes }
        let measured = hostingController.sizeThatFits(
            in: CGSize(width: targetWidth, height: CGFloat.greatestFiniteMagnitude)
        )
        let scale = window?.screen.scale ?? traitCollection.displayScale
        let resolvedScale = scale > 0 ? scale : 2
        let height = (max(minimumRowHeight, measured.height) * resolvedScale).rounded(.up) / resolvedScale
        let updated = (layoutAttributes.copy() as? UICollectionViewLayoutAttributes) ?? layoutAttributes
        updated.size = CGSize(width: targetWidth, height: height)
        return updated
    }
}
