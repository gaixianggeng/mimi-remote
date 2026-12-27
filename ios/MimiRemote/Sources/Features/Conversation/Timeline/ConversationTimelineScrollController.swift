import Observation
import SwiftUI
import UIKit

enum ConversationTimelineScrollMode: Equatable {
    case initialPositioning
    case followingTail
    case readingHistory
}

enum ConversationTimelineScrollReason: String {
    case initial, snapshot, layout, media, user, expansion, historyAnchor
}

enum ConversationTimelineScrollTarget: Hashable {
    case tail
    case offset(CGFloat)
    case item(String)
    case anchorItem(String)
}

struct ConversationTimelineScrollCommand {
    let target: ConversationTimelineScrollTarget
    let animated: Bool
}

struct ConversationTimelineScrollCommandRecord {
    let scope: ScopedSessionID
    let revision: Int
    let inputGeneration: Int
    let reason: ConversationTimelineScrollReason
    let target: ConversationTimelineScrollTarget
    let contentOffsetY: CGFloat
    let contentHeight: CGFloat
}

/// 控制器仅有的两类异步：合并到下一轮执行的滚动意图，以及阅读锚点的取消上限。
/// 生产走 MainActor Task；测试注入手动调度按确定顺序推进，不依赖 yield 次数或真实时钟。
/// work 必须在调用返回之后才执行，不能在 nextTurn/after 内同步回调。
struct ConversationTimelineScrollScheduler {
    struct Cancellation {
        let cancel: @MainActor () -> Void
    }

    let nextTurn: @MainActor (_ work: @escaping @MainActor () -> Void) -> Cancellation
    let after: @MainActor (_ delay: Duration, _ work: @escaping @MainActor () -> Void) -> Cancellation

    static var live: ConversationTimelineScrollScheduler {
        ConversationTimelineScrollScheduler(
            nextTurn: { work in
                // 等本轮 SwiftUI 更新结束后再执行，同一轮内的多次请求只合并成一次。
                let task = Task { @MainActor in
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    work()
                }
                return Cancellation { task.cancel() }
            },
            after: { delay, work in
                let task = Task { @MainActor in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled else { return }
                    work()
                }
                return Cancellation { task.cancel() }
            }
        )
    }
}

/// 会话内唯一的程序滚动 owner。数据、布局和用户输入都在此决定，视图只执行命令。
@MainActor
@Observable
final class ConversationTimelineScrollController {
#if DEBUG
    static var testingCommandObserver: ((ConversationTimelineScrollCommandRecord) -> Void)?
#endif

    private(set) var mode: ConversationTimelineScrollMode = .initialPositioning
    private(set) var isInteracting = false
    private(set) var isReadable = false
    private(set) var isNearBottom = true
    private(set) var hasUnseenTail = false
    private(set) var epoch = 0

    var canReturnToTail: Bool {
        isReadable && (mode == .readingHistory || hasUnseenTail || !isNearBottom)
    }

    var hasActiveReadingLineAnchor: Bool {
        mode == .readingHistory && !isInteracting && anchor?.hasReadingLine == true
    }

    @ObservationIgnored let viewport = ConversationTimelineViewport()
    @ObservationIgnored private let scheduler: ConversationTimelineScrollScheduler
    @ObservationIgnored private(set) var scope: ScopedSessionID?
    @ObservationIgnored private(set) var revision = 0
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var onReadingListBound: (() -> Void)?
    @ObservationIgnored private var readingBeforeResize: ConversationTimelineViewport.Anchor?
    @ObservationIgnored private var restoredReadingY: CGFloat?
    @ObservationIgnored private var hasContent = false
    @ObservationIgnored private var tail: ConversationTimelineTailDescriptor?
    @ObservationIgnored private var rowIDs: [String] = []
    @ObservationIgnored private var metrics: ConversationTimelineScrollMetrics?
    @ObservationIgnored private var interactionStartOffset: CGFloat?
    @ObservationIgnored private var ownsAnimation = false
    @ObservationIgnored private(set) var isTailVisible = false
    private(set) var visibleTailRows: Set<String> = []
    @ObservationIgnored private var attemptedInitialPosition = false
    @ObservationIgnored private var awaitingNativeTailHandoff = false
    @ObservationIgnored private var inputGeneration = 0
    @ObservationIgnored private var anchor: ConversationTimelineViewport.Anchor?
    @ObservationIgnored private var anchorFallbackItemID: String?
    @ObservationIgnored private var hasDeferredMedia = false
    @ObservationIgnored private var isMediaAnchor = false
    @ObservationIgnored private var isHistoryAnchor = false
    @ObservationIgnored private var historyRebindCheck: ConversationTimelineScrollScheduler.Cancellation?
    @ObservationIgnored private var pending: Pending?
    @ObservationIgnored private var pendingWork: ConversationTimelineScrollScheduler.Cancellation?
    @ObservationIgnored private var anchorExpiration: ConversationTimelineScrollScheduler.Cancellation?
    @ObservationIgnored private var expansion: (input: Int, targetID: String?)?
    @ObservationIgnored private var execute: ((ConversationTimelineScrollCommand) -> Void)?
    @ObservationIgnored private var appliedCommands: Set<CommandKey> = []

    init(scheduler: ConversationTimelineScrollScheduler = .live) {
        self.scheduler = scheduler
    }

    private enum Pending {
        case tail(animated: Bool, reason: ConversationTimelineScrollReason)
        case anchor
        case item(String)
        case revealItem(String)
    }

    private struct LayoutKey: Hashable {
        let height: CGFloat
        let minimum: CGFloat
        let maximum: CGFloat

        init(_ metrics: ConversationTimelineScrollMetrics) {
            height = metrics.contentHeight
            minimum = metrics.minimumOffsetY
            maximum = metrics.maximumOffsetY
        }
    }

    private struct CommandKey: Hashable {
        let target: ConversationTimelineScrollTarget
        let layout: LayoutKey
        let usesNativeTailViewport: Bool
    }

    /// 必须在新 rows 交给 List 之前调用，旧可见消息仍可用于建立本次更新的阅读锚点。
    @discardableResult
    func prepare(_ snapshot: ConversationTimelineSnapshot, canvas: @autoclosure () -> UIColor = .systemBackground) -> Bool {
        guard let nextScope = snapshot.scope else { return false }
        if !isActive || scope != nextScope {
            reset(for: nextScope)
        } else if revision == snapshot.revision {
            return false
        }
        // idle 解冻可能先发布一份仅 revision 变化的快照，不能抹掉尚未执行的用户请求。
        let requestedTail: Bool
        if case .tail(_, .user) = pending { requestedTail = true } else { requestedTail = false }
        let firstContent = !hasContent && !snapshot.rows.isEmpty
        let structureChanged = rowIDs != snapshot.rowIDs
        let assistantTextChanged = snapshot.tail?.role == .assistant
            && tail?.renderFingerprint != snapshot.tail?.renderFingerprint
        let visibleTailChanged = structureChanged || assistantTextChanged
        let liveTailChanged = snapshot.changes.contains(.live) && visibleTailChanged
        // 普通的尾部刷新并不代表用户改变了阅读位置。
        let updatingWhileReading = mode == .readingHistory && !isInteracting && !snapshot.rows.isEmpty
            && !snapshot.changes.contains(.localSubmission) && !snapshot.changes.contains(.presentation)
        let keepsReadingAnchor = updatingWhileReading && (isMediaAnchor || isHistoryAnchor) && anchor != nil
        if !keepsReadingAnchor { beginInput(preservingResize: updatingWhileReading) }
        revision = snapshot.revision
        hasContent = !snapshot.rows.isEmpty
        tail = snapshot.tail
        rowIDs = snapshot.rowIDs
        if firstContent {
            // 空占位与正文是不同 List；即使 scope 相同，旧 List 的布局回调也必须失效。
            epoch += 1
            isInteracting = false
            interactionStartOffset = nil
            ownsAnimation = false
            viewport.reset()
            execute = nil
            mode = .initialPositioning
            isReadable = false
            attemptedInitialPosition = false
            isTailVisible = false
            visibleTailRows = []
            metrics = nil
        } else if snapshot.changes.contains(.localSubmission) {
            // 来源层保留明确发送意图，即使同一批次的尾消息已经变成 assistant 也不能丢失。
            // 首屏尚未交接时仍须完成初始定位，不能跳过解除正文遮罩的唯一入口。
            mode = isReadable ? .followingTail : .initialPositioning
        }
        if snapshot.changes.contains(.presentation), isReadable {
            // 用户改变展开层级时固定阅读位置，即使之前贴底也不跳到新增内容末尾。
            mode = .readingHistory
        }
        if liveTailChanged, !snapshot.changes.contains(.presentation), mode == .readingHistory {
            hasUnseenTail = true
        }
        guard hasContent, !isInteracting else { return true }
        switch mode {
        case .initialPositioning:
            pending = .tail(animated: false, reason: .initial)
        case .followingTail:
            // 折叠命令的 stdout/status 更新不一定改变布局；真实行高变化由 geometry 接口报告。
            if requestedTail {
                pending = .tail(animated: true, reason: .user)
            } else if visibleTailChanged || snapshot.changes.containsHistoryChange || snapshot.changes.contains(.localSubmission) {
                pending = .tail(animated: snapshot.changes.contains(.localSubmission), reason: .snapshot)
                if snapshot.changes.containsHistoryChange, structureChanged, !snapshot.changes.contains(.localSubmission) {
                    viewport.beginTailTransition(messageRowCount: snapshot.renderedRowCount, canvas: canvas())
                }
            }
        case .readingHistory:
            isHistoryAnchor = isHistoryAnchor || snapshot.changes.containsHistoryChange
            if keepsReadingAnchor {
                // 连续补页可能在首批行重新挂载之前到达。保留原文坐标，只更新新快照里的回退行。
                if structureChanged {
                    updateAnchorFallback(in: snapshot.rows)
                    appliedCommands.removeAll(keepingCapacity: true)
                }
                scheduleAnchorExpiration()
                pending = .anchor
            } else {
                captureAnchor(restoringRows: isHistoryAnchor ? snapshot.rows : nil)
            }
            // 摘要先插入，后续历史条目还会多次补齐，甚至只替换原来的占位行。
            // 忽略用户主动展开和普通实时进度刷新，避免把过渡带进流式输出。
            if snapshot.changes.containsHistoryChange,
               !snapshot.changes.contains(.presentation),
               structureChanged || !snapshot.changes.contains(.live),
               let anchor, anchorFallbackItemID != nil {
                // 原行短暂离屏时，定位命令不能排在媒体的延时任务之后。
                pendingWork?.cancel()
                pendingWork = nil
                viewport.beginHistoryTransition(for: anchor, messageRowCount: snapshot.renderedRowCount, canvas: canvas())
            }
        }
        return true
    }

    func snapshotWasPublished() {
        schedulePending()
    }

    func connect(
        epoch expectedEpoch: Int,
        execute: @escaping (ConversationTimelineScrollCommand) -> Void
    ) {
        guard isActive, epoch == expectedEpoch else {
            ConversationScrollDiagnostics.shared.record("scroll_executor_ignored", "expected=\(expectedEpoch) epoch=\(epoch)")
            return
        }
        self.execute = execute
        ConversationScrollDiagnostics.shared.record("scroll_executor_connected", "epoch=\(epoch)")
        schedulePending()
    }

    func bind(scrollView: UIScrollView, epoch expectedEpoch: Int) {
        guard isActive, epoch == expectedEpoch else { return }
        viewport.bind(scrollView)
        onReadingListBound?()
        onReadingListBound = nil
        scheduleNativeTailHandoffIfReady()
        schedulePending()
    }

    private static let tailTolerance: CGFloat = 4

    private func movedIntoHistory(_ position: ConversationTimelineScrollMetrics) -> Bool {
        guard position.maximumOffsetY - position.contentOffsetY > Self.tailTolerance else { return false }
        // 轻触时可能恰好有布局更新。靠近底部时只将向历史方向的实际位移视为上翻。
        return !position.isNearBottom || interactionStartOffset.map {
            $0 - position.contentOffsetY > Self.tailTolerance
        } == true
    }

    func geometryChanged(
        _ reported: ConversationTimelineScrollMetrics,
        epoch expectedEpoch: Int,
        connectIfMissing: () -> Void = {}
    ) {
        guard isActive, epoch == expectedEpoch else { return }
        if execute == nil { connectIfMissing() }
        let next = viewport.metrics ?? reported
        let previous = metrics
        ConversationScrollDiagnostics.shared.geometry(previous ?? next, next, interacting: isInteracting)
        metrics = next
        isNearBottom = next.isNearBottom
        if isInteracting {
            // 小幅上滑也应显示入口；缺失起点回调时仍以真实离底距离兜住。
            if movedIntoHistory(next) {
                mode = .readingHistory
            }
            return
        }
        // offset 是执行结果，不是新的滚动意图。只有实际布局尺寸变化才重新决策，
        // 因此 UIKit 回写同一 offset 不会触发“修改→观察→再修改”的反馈环。
        let layoutChanged = previous.map { LayoutKey($0) != LayoutKey(next) } ?? true
        if hasContent, layoutChanged {
            respondToLayoutChange()
        }
        scheduleNativeTailHandoffIfReady()
        confirmInitialPosition()
    }

    func anchorViewDidLayout(_ ids: [UUID], view: UIView, epoch expectedEpoch: Int) {
        guard isActive, epoch == expectedEpoch else { return }
        viewport.bindAnchorView(ids, view)
        if viewport.scrollView == nil, view.window != nil {
            var ancestor = view.superview
            while let candidate = ancestor {
                if let scrollView = candidate as? UIScrollView {
                    bind(scrollView: scrollView, epoch: expectedEpoch)
                    break
                }
                ancestor = candidate.superview
            }
        }
        guard isReadable, !isInteracting, let current = viewport.metrics else { return }
        if isMediaAnchor, !isHistoryAnchor, anchor != nil {
            // 多个 cell 的 layout 回调可能处于同一轮中间态，等 List 完成原生保位再读正文。
            metrics = current
            pending = .anchor
            schedulePending()
            return
        }
        if mode == .readingHistory, let anchor,
           let targetOffset = viewport.correctedOffset(for: anchor),
           abs(targetOffset - current.contentOffsetY) >= 0.5 {
            // 按行 ID 找回消息后，重新绑定可能只改变可见 cell、不改变总高度。
            // 仅在偏差达到半点以上时才在原生布局内精校，避免零偏差时反复重入。
            metrics = current
            pending = .anchor
            applyPending()
            return
        }
        // 首屏仍由 SwiftUI 完成交接；普通布局只消费尺寸变化，不观察 offset 回写。
        guard metrics.map({ LayoutKey($0) != LayoutKey(current) }) ?? true else { return }
        metrics = current
        respondToLayoutChange()
    }

    private func respondToLayoutChange() {
        switch mode {
        case .initialPositioning, .followingTail:
            if let targetID = expansion?.targetID {
                pending = .item(targetID)
            } else {
                pending = .tail(animated: false, reason: .layout)
            }
            applyPending()
        case .readingHistory:
            if anchor != nil {
                pending = .anchor
                if isMediaAnchor, !isHistoryAnchor {
                    schedulePending()
                } else {
                    applyPending()
                }
            }
        }
    }

    func tailVisibilityChanged(_ visible: Bool, epoch expectedEpoch: Int, rows: Set<String> = []) {
        guard isActive, epoch == expectedEpoch else { return }
        isTailVisible = visible
        let visibleRows = visible ? rows : []
        if visibleTailRows != visibleRows { visibleTailRows = visibleRows }
        confirmInitialPosition()
    }

    func phaseChanged(_ phase: ScrollPhase, epoch expectedEpoch: Int? = nil) {
        guard isActive, expectedEpoch == nil || expectedEpoch == epoch else { return }
        ConversationScrollDiagnostics.shared.record("phase", "\(phase)")
        let userDriven = Self.isUserDriven(phase) || (phase == .animating && !ownsAnimation)
        if userDriven, !isInteracting || phase == .tracking {
            forgetReadingBeforeResize()
            isInteracting = true
            let startPosition = viewport.metrics ?? metrics
            interactionStartOffset = startPosition?.contentOffsetY
            if phase == .animating { mode = .readingHistory }
            cancelPending()
            releaseAnchor()
            expansion = nil
        } else if phase == .idle {
            let wasInteracting = isInteracting
            let position = viewport.metrics ?? metrics
            let reachedTail = position.map { abs($0.maximumOffsetY - $0.contentOffsetY) <= Self.tailTolerance } ?? false
            // 最后一次 SwiftUI 几何通知可能晚于 idle。先确认原生列表的落点，再放行暂缓的更新。
            if wasInteracting, isReadable, mode == .followingTail, let position, movedIntoHistory(position) {
                mode = .readingHistory
            }
            if wasInteracting, hasDeferredMedia, !reachedTail, mode == .readingHistory, pending == nil {
                // 改写 isInteracting 就会触发 List 重估。有待展开的进度卡时，趁原文还在屏幕上先记录它。
                beginInput()
                isMediaAnchor = true
                captureAnchor()
            }
            hasDeferredMedia = false
            isInteracting = false
            ownsAnimation = false
            interactionStartOffset = nil
            if wasInteracting, let list = viewport.scrollView as? UICollectionView {
                (list.collectionViewLayout as? ConversationTimelineCollectionLayout)?.releaseNotificationPositionIfScrolledAway()
            }
            if wasInteracting, reachedTail {
                if isReadable { mode = .followingTail }
                hasUnseenTail = false
            }
            // 惯性中的显式点击等手势结束后执行；新 tracking 会在上方取消旧请求。
            if case .tail(_, .user) = pending {
                mode = isReadable ? .followingTail : .initialPositioning
                hasUnseenTail = false
                schedulePending()
            }
        }
    }

    static func isUserDriven(_ phase: ScrollPhase) -> Bool {
        switch phase {
        case .tracking, .interacting, .decelerating: true
        case .idle, .animating: false
        }
    }

    func mediaReadyDuringScroll() {
        if isInteracting { hasDeferredMedia = true }
    }

    func mediaLayoutWillChange() {
        guard isActive, hasContent, !isInteracting, !viewport.isUserScrolling else { return }
        // 解锁后多图可能同时完成。沿用第一次的阅读位置，不使用分批展开中的临时位置。
        if (isMediaAnchor || isHistoryAnchor), anchor != nil {
            isMediaAnchor = true
            scheduleAnchorExpiration()
            pending = .anchor
            schedulePending()
            return
        }
        beginInput()
        if mode == .readingHistory {
            isMediaAnchor = true
            captureAnchor()
        } else {
            pending = .tail(animated: false, reason: .media)
        }
        schedulePending()
    }

    func recordAnchorFrame(_ messageIDs: [UUID], _ frame: CGRect, epoch expectedEpoch: Int? = nil) {
        guard isActive, expectedEpoch == nil || expectedEpoch == epoch else { return }
        viewport.updateAnchorFrame(messageIDs, frame)
        guard anchor != nil, !isInteracting else { return }
        pending = .anchor
        schedulePending()
    }

    func returnToTail() {
        guard isActive, hasContent else { return }
        ConversationScrollDiagnostics.shared.record("return_tail")
        beginInput()
        // 按钮点击是明确的新滚动意图，直接打断当前惯性，不等待可能迟到的 idle 回调。
        isInteracting = false
        interactionStartOffset = nil
        pending = .tail(animated: true, reason: .user)
        mode = isReadable ? .followingTail : .initialPositioning
        hasUnseenTail = false
        applyPending(allowProxyScroll: true)
        schedulePending()
    }

    @discardableResult
    func expansionChanged(_ id: String, isExpanded: Bool, isAnimated: Bool = true) -> Int? {
        guard isActive, !isInteracting else { return nil }
        beginInput()
        let targetID = mode != .readingHistory && isExpanded && isNearBottom ? id : nil
        expansion = (inputGeneration, targetID)
        if mode == .readingHistory {
            // 展开由 SwiftUI 的动画完成回调结束，不能在 spring 结束前按网络更新超时撤销。
            captureAnchor(expires: false)
        } else if targetID != nil {
            pending = .item(id)
        } else {
            pending = .tail(animated: false, reason: .expansion)
        }
        // 无动画时 SwiftUI completion 会立即调用，早于新行布局；沿用单次布局的取消上限。
        if !isAnimated { scheduleAnchorExpiration() }
        schedulePending()
        return inputGeneration
    }

    func expansionCompleted(_ input: Int?) {
        guard let input, expansion?.input == input, inputGeneration == input else { return }
        if anchor != nil { pending = .anchor }
        applyPending()
        cancelPending()
        releaseAnchor()
        expansion = nil
    }

    func revealItem(_ id: String) {
        guard isActive, hasContent else { return }
        beginInput()
        mode = .readingHistory
        pending = .revealItem(id)
        schedulePending()
    }

    /// 在只读正文仍盖住列表时完成交接。先让离屏行实测，再恢复回复内偏移，避免首屏贴底抢回位置。
    func resumeNotificationReading(rowID: String, offset: CGFloat) -> Bool {
        guard isActive, isReadable, !isInteracting, !viewport.isUserScrolling, let execute,
              let list = viewport.scrollView as? UICollectionView, list.window != nil,
              let layout = list.collectionViewLayout as? ConversationTimelineCollectionLayout,
              layout.frame(forItemID: rowID) != nil else { return false }
        beginInput()
        mode = .readingHistory
        execute(.init(target: .anchorItem(rowID), animated: false))
        guard let row = layout.frame(forItemID: rowID), let metrics = viewport.metrics else { return false }
        let withinRow = min(offset, max(0, row.height - ConversationMetrics.hitTarget))
        layout.reserveNotificationPosition(rowID: rowID, offset: withinRow)
        list.layoutIfNeeded()
        let target = row.minY + metrics.minimumOffsetY + withinRow
        execute(.init(target: .offset(target), animated: false))
        list.layoutIfNeeded()
        guard let frame = layout.frame(forItemID: rowID),
              frame.intersects(list.bounds.inset(by: list.adjustedContentInset)) else { return false }
        if let current = viewport.metrics, current.maximumOffsetY - current.contentOffsetY <= Self.tailTolerance {
            mode = .followingTail
        }
        return true
    }

    struct ReadingPosition {
        let scope: ScopedSessionID
        let anchor: ConversationTimelineViewport.Anchor
        let hasUnseenTail: Bool
    }

    // 旋转结束时，旧列表可能已按新宽度折行并补偿整行高度。
    // 在转场开始前记下原文，等实际换树时再用最新的会话、未读和手势状态确认是否交接。
    func rememberReadingBeforeResize() {
        guard isActive, isReadable, mode == .readingHistory, !isInteracting, !viewport.isUserScrolling else { return }
        readingBeforeResize = viewport.captureVisibleAnchor(
            preferText: true, preferredLineY: restoredReadingY, retaining: false
        )
    }

    func finishResize() {
        readingBeforeResize = nil
    }

    func forgetReadingBeforeResize() {
        finishResize()
        restoredReadingY = nil
    }

    func readingPositionForLayoutChange() -> ReadingPosition? {
        guard isActive, isReadable, mode == .readingHistory, !isInteracting, let scope,
              let position = readingBeforeResize ?? viewport.captureVisibleAnchor(
                  preferText: true, preferredLineY: restoredReadingY, retaining: false
              ) else { return nil }
        return ReadingPosition(scope: scope, anchor: position, hasUnseenTail: hasUnseenTail)
    }

    /// 新列表尚未挂载。先取消首屏贴尾，再用历史补页的原文定位与行 ID 回退完成交接。
    func resumeLayoutReading(
        _ position: ReadingPosition, in snapshot: ConversationTimelineSnapshot, onBound: @escaping () -> Void
    ) {
        guard mode == .initialPositioning, isActive, scope == position.scope,
              snapshot.scope == position.scope,
              snapshot.rows.contains(where: { row in
                  position.anchor.candidates.contains { row.anchorMessageIDs.contains($0.id) }
              }) else { return }
        beginInput()
        mode = .readingHistory
        isReadable = true
        isNearBottom = false
        hasUnseenTail = position.hasUnseenTail
        anchor = position.anchor
        restoredReadingY = position.anchor.readingLineY
        isHistoryAnchor = true
        updateAnchorFallback(in: snapshot.rows)
        pending = .anchor
        if viewport.scrollView != nil {
            onBound()
        } else {
            onReadingListBound = onBound
        }
    }

    func beginLoadingEarlierHistory() {
        mode = .readingHistory
        beginInput()
    }

    // 切换标签页或离开时原生列表未必再发 idle。只清手势状态，不为隐藏页发送滚动命令。
    func endInteractionForHiddenTimeline() {
        isInteracting = false
        interactionStartOffset = nil
        hasDeferredMedia = false
        ownsAnimation = false
    }

    func invalidate() {
        forgetReadingBeforeResize()
        endInteractionForHiddenTimeline()
        cancelPending()
        releaseAnchor()
        execute = nil
        onReadingListBound = nil
        viewport.reset()
        expansion = nil
        isActive = false
    }

    private func reset(for scope: ScopedSessionID) {
        invalidate()
        self.scope = scope
        epoch += 1
        revision = 0
        mode = .initialPositioning
        isInteracting = false
        isReadable = false
        isNearBottom = true
        hasUnseenTail = false
        hasContent = false
        tail = nil
        rowIDs = []
        metrics = nil
        isTailVisible = false
        visibleTailRows = []
        attemptedInitialPosition = false
        ownsAnimation = false
        isActive = true
        ConversationScrollDiagnostics.shared.record("session_switch")
    }

    private func beginInput(preservingResize: Bool = false) {
        if !preservingResize { forgetReadingBeforeResize() }
        cancelPending()
        releaseAnchor()
        expansion = nil
        inputGeneration += 1
        appliedCommands.removeAll(keepingCapacity: true)
    }

    private func captureAnchor(expires: Bool = true, restoringRows: [ConversationTimelineItem]? = nil) {
        anchor = viewport.captureVisibleAnchor(preferText: isMediaAnchor || isHistoryAnchor)
        guard anchor != nil else { return }
        if let restoringRows { updateAnchorFallback(in: restoringRows) }
        pending = .anchor
        ConversationScrollDiagnostics.shared.record("anchor_begin", "generation=\(inputGeneration)")
        guard expires else { return }
        scheduleAnchorExpiration()
    }

    private func updateAnchorFallback(in rows: [ConversationTimelineItem]) {
        historyRebindCheck?.cancel()
        historyRebindCheck = nil
        anchorFallbackItemID = nil
        guard let anchor else { return }
        // 以旧视口的候选顺序寻找新快照中的行，不让新页顺序或总高度决定阅读位置。
        for candidate in anchor.candidates {
            if let row = rows.first(where: { $0.anchorMessageIDs.contains(candidate.id) }) {
                anchorFallbackItemID = row.id
                break
            }
        }
    }

    private func scheduleAnchorExpiration() {
        anchorExpiration?.cancel()
        let expectedInput = inputGeneration
        // 这是本次数据提交的取消上限，不是滚动重试。没有新输入时不能永久保留旧阅读锚点。
        anchorExpiration = scheduler.after(.milliseconds(250)) { [weak self] in
            guard let self, self.inputGeneration == expectedInput else { return }
            // List 还在重挂原文时，保位坐标必须和过渡画面一起存活。过渡本身有独立截止时间。
            if self.isHistoryAnchor, self.viewport.isRestoringHistoryViewport {
                self.scheduleAnchorExpiration()
                return
            }
            self.releaseAnchor()
            self.expansion = nil
        }
    }

    private func releaseAnchor() {
        hasDeferredMedia = false
        if anchor != nil { ConversationScrollDiagnostics.shared.record("anchor_end") }
        anchor = nil
        isMediaAnchor = false
        isHistoryAnchor = false
        historyRebindCheck?.cancel()
        historyRebindCheck = nil
        anchorFallbackItemID = nil
        viewport.releaseAnchor()
        anchorExpiration?.cancel()
        anchorExpiration = nil
    }

    private func cancelPending() {
        pending = nil
        pendingWork?.cancel()
        pendingWork = nil
        awaitingNativeTailHandoff = false
    }

    private func scheduleNativeTailHandoffIfReady() {
        guard awaitingNativeTailHandoff, let native = viewport.mountedTailMetrics else { return }
        awaitingNativeTailHandoff = false
        guard mode != .readingHistory, !isInteracting, !viewport.isUserScrolling else { return }
        metrics = native
        if isReadable, abs(native.maximumOffsetY - native.contentOffsetY) <= Self.tailTolerance { return }
        // The proxy can miss a tail that has not entered the List snapshot yet. A mounted native
        // viewport can finish that scroll even when it reports the exact same layout.
        if pending == nil {
            pending = .tail(animated: false, reason: .layout)
            ConversationScrollDiagnostics.shared.record("native_tail_handoff")
        }
        schedulePending()
    }

    private func schedulePending() {
        guard pending != nil, pendingWork == nil, !isInteracting else { return }
        let expectedEpoch = epoch
        let expectedInput = inputGeneration
        let apply: @MainActor () -> Void = { [weak self] in
            guard let self, self.epoch == expectedEpoch, self.inputGeneration == expectedInput else { return }
            self.pendingWork = nil
            self.applyPending(allowProxyScroll: true)
        }
        if isMediaAnchor, case .anchor = pending, !isHistoryAnchor {
            // List 先按估高临时调整 offset，再结算可见行。合并这几帧，避免追着中间值反向写入。
            pendingWork = scheduler.after(.milliseconds(64), apply)
        } else {
            pendingWork = scheduler.nextTurn(apply)
        }
    }

    private func applyPending(allowProxyScroll: Bool = false) {
        let explicitReturn: Bool
        let nativeTailMetrics: ConversationTimelineScrollMetrics?
        if case let .tail(_, source) = pending {
            explicitReturn = source == .user
            nativeTailMetrics = viewport.mountedTailMetrics
        } else {
            explicitReturn = false
            nativeTailMetrics = nil
        }
        guard isActive, (explicitReturn || (!isInteracting && !viewport.isUserScrolling)),
              let pending, let execute, let scope,
              let current = nativeTailMetrics ?? metrics ?? viewport.metrics, current.contentHeight > 0 else {
            if self.pending != nil {
                ConversationScrollDiagnostics.shared.record(
                    "scroll_pending",
                    "epoch=\(epoch) executor=\(self.execute != nil) interacting=\(isInteracting) nativeTouch=\(viewport.isUserScrolling)"
                )
            }
            return
        }
        let target: ConversationTimelineScrollTarget
        let animated: Bool
        let reason: ConversationTimelineScrollReason
        switch pending {
        case let .tail(shouldAnimate, source):
            guard mode != .readingHistory else { self.pending = nil; return }
            // 列表挂到窗口前也会自测量并补偿偏移。若已贴底，跳过这次布局回写，
            // 不消费首屏交接、主动定位或之后由视口尺寸变化触发的必要修正。
            if source == .layout, mode == .followingTail, let position = nativeTailMetrics ?? viewport.metrics,
               position.contentHeight > 0, abs(position.maximumOffsetY - position.contentOffsetY) < 0.5 {
                self.pending = nil
                return
            }
            target = .tail
            animated = shouldAnimate
            reason = mode == .initialPositioning ? .initial : source
        case .anchor:
            guard mode == .readingHistory, let anchor else { self.pending = nil; return }
            // 换树时首个执行器可能迟于旧表的保位时限才可用，从新表能实际定位时开始计时。
            if isHistoryAnchor, anchorExpiration == nil { scheduleAnchorExpiration() }
            if let offset = viewport.correctedOffset(for: anchor), let native = viewport.metrics {
                guard abs(offset - native.contentOffsetY) >= 0.5 else { self.pending = nil; return }
                target = .offset((offset * 2).rounded() / 2)
            } else if let itemID = anchorFallbackItemID {
                // ScrollViewProxy 不能在 UIViewRepresentable 的更新/布局回调内使用。
                // 仍复用本控制器的合并任务，等本轮 SwiftUI 更新结束后再找回行。
                guard allowProxyScroll else { schedulePending(); return }
                // 整页前插可能回收所有旧候选。先按消息 ID 找回原行，再按实际坐标精校。
                anchorFallbackItemID = nil
                target = .anchorItem(itemID)
            } else {
                self.pending = nil
                return
            }
            animated = false
            reason = .historyAnchor
        case let .revealItem(id):
            guard allowProxyScroll else { schedulePending(); return }
            target = .anchorItem(id)
            animated = false
            reason = .user
        case let .item(id):
            guard allowProxyScroll else { schedulePending(); return }
            target = .item(id)
            animated = false
            reason = .expansion
        }
        self.pending = nil
        let usesNativeTailViewport = nativeTailMetrics != nil
        let key = CommandKey(
            target: target,
            layout: LayoutKey(current),
            usesNativeTailViewport: usesNativeTailViewport
        )
        guard appliedCommands.insert(key).inserted else { return }
        if target == .tail { awaitingNativeTailHandoff = !usesNativeTailViewport }
        if mode == .initialPositioning { attemptedInitialPosition = true }
        if animated { ownsAnimation = true }
#if DEBUG
        Self.testingCommandObserver?(ConversationTimelineScrollCommandRecord(
            scope: scope, revision: revision, inputGeneration: inputGeneration,
            reason: reason, target: target,
            contentOffsetY: current.contentOffsetY, contentHeight: current.contentHeight
        ))
#endif
        switch target {
        case .tail:
            ConversationScrollDiagnostics.shared.record("scroll_tail", "animated=\(animated) offset=\(Int(current.contentOffsetY)) generation=\(inputGeneration)")
        case let .offset(offset):
            ConversationScrollDiagnostics.shared.record("scroll_anchor", "from=\(Int(viewport.metrics?.contentOffsetY ?? current.contentOffsetY)) to=\(Int(offset)) generation=\(inputGeneration)")
        case .item:
            ConversationScrollDiagnostics.shared.record("scroll_expansion")
        case let .anchorItem(itemID):
            if reason == .historyAnchor { confirmHistoryRebind(itemID, key: key) }
            ConversationScrollDiagnostics.shared.record("scroll_anchor_item")
        }
        execute(ConversationTimelineScrollCommand(target: target, animated: animated))
        // List 本来已在尾部时 scrollTo 不一定产生新回调；已有几何也必须能完成交接。
        confirmInitialPosition()
    }

    private func confirmHistoryRebind(_ id: String, key: CommandKey) {
        guard historyRebindCheck == nil, viewport.scrollView is UICollectionView else { return }
        // 大页更新中 proxy 可能在旧列表上消费命令，未实例化任何旧行。只在整批候选都
        // 未挂载时补一次；同次前插不得再次安排检查，用户输入和会话换代均会取消。
        scheduleAnchorExpiration()
        historyRebindCheck = scheduler.after(.milliseconds(80)) { [weak self] in
            guard let self, let anchor = self.anchor, self.mode == .readingHistory,
                  !self.isInteracting, !self.viewport.isUserScrolling else { return }
            if self.viewport.correctedOffset(for: anchor) == nil {
                self.appliedCommands.remove(key)
                self.anchorFallbackItemID = id
                self.pending = .anchor
                self.applyPending(allowProxyScroll: true)
            }
        }
    }

    private func confirmInitialPosition() {
        // 长 List 的尾部哨兵可能尚未实例化，不应让遮罩永久等待可见回调。
        // 已挂载的原生视口实际到达底部时，也足以完成首次可读交接。
        guard mode == .initialPositioning, attemptedInitialPosition else { return }
        let native = viewport.mountedTailMetrics
        guard isTailVisible || native != nil,
              let current = native ?? metrics, current.contentHeight > 0,
              abs(current.maximumOffsetY - current.contentOffsetY) <= Self.tailTolerance else { return }
        mode = .followingTail
        isReadable = true
        hasUnseenTail = false
        ConversationScrollDiagnostics.shared.record("initial_present", "height=\(Int(current.contentHeight))")
    }
}
