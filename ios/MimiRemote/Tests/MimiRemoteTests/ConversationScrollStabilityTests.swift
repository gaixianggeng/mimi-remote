import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class ConversationScrollStabilityTests: XCTestCase {
    func testAutomaticProcessCollapseKeepsFollowingFinalAnswer() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.messages = [ConversationMessage(
            turnID: "turn", role: .system, kind: .commandSummary, content: "检查中",
            activityPayload: ConversationActivityPayload(category: .runCommand, displayTitle: "检查中", status: "inProgress"),
            turnLifecycle: .inProgress
        )]
        rig.publish(changes: .live, activeTurn: .init(id: "turn"))
        rig.report(offset: 1_200)
        rig.drain()
        rig.commands.removeAll()
        rig.publish(changes: [.live, .historyReplacement])
        rig.report(offset: 1_200, height: 1_600)
        rig.drain()
        XCTAssertEqual(rig.controller.mode, .followingTail)
        XCTAssertEqual(rig.scrollView.contentOffset.y, 800, accuracy: 0.5)
        XCTAssertTrue(rig.commands.contains { $0.target == .tail })
    }

    func testAutomaticProcessCollapseMapsReadingAnchorToSummary() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        let process = ConversationMessage(
            turnID: "turn", role: .system, kind: .commandSummary, content: "检查中",
            activityPayload: ConversationActivityPayload(category: .runCommand, displayTitle: "检查中", status: "inProgress"),
            turnLifecycle: .inProgress
        )
        rig.messages = [process]
        rig.publish(changes: .live, expandedProcessMessageIDs: [process.id], activeTurn: .init(id: "turn"))
        rig.report(offset: 1_200)
        rig.drain()
        rig.controller.beginLoadingEarlierHistory()
        let marker = rig.addMarker(id: process.id)
        rig.commands.removeAll()
        rig.publish(changes: [.live, .historyReplacement])
        marker.removeFromSuperview()
        rig.report(offset: 1_200, height: 1_800)
        rig.drain()
        XCTAssertEqual(rig.controller.mode, .readingHistory)
        XCTAssertTrue(rig.commands.contains { $0.target == .anchorItem("process:\(process.id.uuidString)") })
        XCTAssertTrue(rig.commands.allSatisfy { $0.target != .tail })
    }

    func testPresentationChangePreservesReadingPositionEvenWhenPreviouslyFollowingTail() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        let marker = rig.addMarker(id: rig.messages[0].id)
        XCTAssertEqual(rig.controller.mode, .followingTail)
        rig.publish(changes: [.presentation, .historyReplacement])
        marker.frame.origin.y += 240
        rig.report(offset: 1_200, height: 2_600)
        rig.drain()
        XCTAssertEqual(rig.controller.mode, .readingHistory)
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_440, accuracy: 0.5)
        XCTAssertTrue(rig.commands.allSatisfy { $0.target != .tail })
    }

    func testFileRevealTargetsActivityAndStopsTailFollowing() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.revealItem("activity:file-change")
        rig.drain()
        XCTAssertEqual(rig.commands.map(\.target), [.anchorItem("activity:file-change")])
        XCTAssertEqual(rig.controller.mode, .readingHistory)
        rig.publish(changes: .live)
        rig.report(offset: 900, height: 2_400)
        rig.drain()
        XCTAssertTrue(rig.commands.allSatisfy { $0.target != .tail })
    }

    func testProjectionCapturesOldViewportOnlyWhenPublishingAChangedSnapshot() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.beginLoadingEarlierHistory()
        rig.addMarker()
        var captures = 0
        ConversationTimelineViewport.testingSelectionObserver = { _, _ in captures += 1 }
        defer { ConversationTimelineViewport.testingSelectionObserver = nil }
        XCTAssertFalse(rig.controller.prepare(rig.snapshot))
        XCTAssertEqual(captures, 0)
        let cache = ConversationTimelineItemCache()
        let first = cache.snapshot(from: rig.messages, scope: rig.scope)
        let frozen = cache.snapshot(
            from: rig.messages + [ConversationMessage(role: .assistant, content: "next")],
            suspendingUpdates: true, scope: rig.scope
        )
        XCTAssertEqual(frozen.revision, first.revision)
        XCTAssertEqual(captures, 0, "冻结列表不能捕获下一版布局")
        rig.publish(changes: .historyEnrichment)
        XCTAssertEqual(captures, 1)
    }

    func testFrozenProjectionCannotLeakAcrossSessionOrProfile() {
        let cache = ConversationTimelineItemCache()
        let old = ConversationMessage(role: .user, content: "old")
        let next = ConversationMessage(role: .assistant, content: "next")
        _ = cache.snapshot(from: [old], scope: ScopedSessionID(profileID: "a", sessionID: "one"))
        let changed = cache.snapshot(
            from: [next], suspendingUpdates: true,
            scope: ScopedSessionID(profileID: "b", sessionID: "two")
        )
        XCTAssertEqual(changed.rows.count, 1)
        XCTAssertEqual(changed.tail?.messageID, next.id)
        XCTAssertEqual(changed.scope?.profileID, "b")
    }

    func testPrunedSummaryFallsBackToSurvivingVisibleMessage() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        let summary = rig.addMarker(y: 1_280)
        let surviving = rig.addMarker(y: 1_360)
        let anchor = try XCTUnwrap(rig.controller.viewport.captureVisibleAnchor())
        XCTAssertEqual(anchor.candidates.count, 2)
        summary.removeFromSuperview()
        surviving.frame.origin.y += 60
        rig.scrollView.contentSize.height += 60
        XCTAssertEqual(try XCTUnwrap(rig.controller.viewport.correctedOffset(for: anchor)), 1_260)
    }

    func testCorrectionSamplesLiveOffsetAndFrameTogether() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.scrollView.contentOffset.y = 400
        let marker = rig.addMarker(y: 500)
        let anchor = try XCTUnwrap(rig.controller.viewport.captureVisibleAnchor())
        // List 已自行补偿 60pt，SwiftUI 尚未报告新 offset/frame。只读同一 UIKit 时刻。
        marker.frame.origin.y += 60
        rig.scrollView.contentOffset.y += 60
        XCTAssertEqual(try XCTUnwrap(rig.controller.viewport.correctedOffset(for: anchor)), 460)
    }

    func testPrependingHistoryKeepsPositionWhenVisibleCellsAreRecycled() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.beginLoadingEarlierHistory()
        rig.report(offset: 0)
        let marker = rig.addMarker(y: 100, id: rig.messages[0].id)
        rig.publish(changes: .historyPrepend)
        // 顶部插入整页后，List 可能先回收所有旧可见 cell，再按新 offset 实例化它们。
        marker.removeFromSuperview()
        rig.report(offset: 0, height: 5_000)
        rig.drain()
        XCTAssertEqual(rig.commands.map(\.target), [.anchorItem(rig.snapshot.rowIDs[0])])
        // 模拟 scrollTo 重新实例化旧消息。之后只按它的实际 frame 纠正位置。
        _ = rig.addMarker(y: 3_100, id: rig.messages[0].id)
        rig.drain()
        XCTAssertEqual(rig.commands.map(\.target), [.anchorItem(rig.snapshot.rowIDs[0]), .offset(3_000)])
        XCTAssertEqual(rig.scrollView.contentOffset.y, 3_000, accuracy: 0.5)
        XCTAssertTrue(rig.commands.allSatisfy { $0.target != .tail })

        // 同一布局的 offset 回写不能把用户下一次上滑拉回去。
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 2_800, height: 5_000)
        rig.controller.phaseChanged(.idle)
        let commandCount = rig.commands.count
        rig.report(offset: 2_800, height: 5_000)
        rig.drain()
        XCTAssertEqual(rig.scrollView.contentOffset.y, 2_800)
        XCTAssertEqual(rig.commands.count, commandCount)
    }

    func testSubsequentHistoryEnrichmentProtectsSameCountRowsWithoutBlockingLiveUpdates() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.beginLoadingEarlierHistory()
        let marker = rig.addMarker(id: rig.messages[0].id)
        rig.publish(changes: .historyPrepend)
        rig.advance(by: .milliseconds(300))
        rig.publish(changes: .historyEnrichment)
        XCTAssertEqual(rig.historyTransitions, 2, "摘要后的条目补齐需要独立保护")
        marker.frame.origin.y += 60
        rig.report(offset: 1_200, height: 2_060)
        rig.drain()
        XCTAssertEqual(marker.convert(marker.bounds, to: nil).minY, 100, accuracy: 1)
        rig.publish(changes: [.live, .historyEnrichment])
        rig.publish(changes: [.presentation, .historyReplacement])
        XCTAssertEqual(rig.historyTransitions, 2)
        rig.controller.phaseChanged(.tracking)
        rig.publish(changes: .historyEnrichment)
        XCTAssertEqual(rig.historyTransitions, 2)
    }

    func testPendingMediaCapturesTextBeforeIdleReestimatesRows() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 500)
        let marker = rig.addMarker(y: 966)
        rig.controller.mediaReadyDuringScroll()
        rig.controller.phaseChanged(.decelerating)
        XCTAssertTrue(rig.commands.isEmpty)
        rig.controller.phaseChanged(.idle)
        // 失败卡和占位卡同高，但 List 解冻时先回写了一个临时 offset。
        rig.report(offset: 184)
        rig.controller.mediaLayoutWillChange()
        rig.advance(by: .milliseconds(100))
        XCTAssertEqual(rig.commands.map(\.target), [.offset(500)])
        XCTAssertEqual(marker.convert(marker.bounds, to: nil).minY, 466, accuracy: 1)
    }

    func testMediaUsesSettledLayoutAndCancelsOnNewGesture() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.beginLoadingEarlierHistory()
        let marker = rig.addMarker()
        rig.controller.mediaLayoutWillChange()
        for (index, delta) in [214, -281, 168].enumerated() {
            marker.frame.origin.y = 1_300 + CGFloat(delta)
            rig.report(offset: 1_200, height: 2_500 + CGFloat(index))
            rig.advance(by: .milliseconds(16))
        }
        XCTAssertTrue(rig.commands.isEmpty)
        rig.advance(by: .milliseconds(50))
        XCTAssertEqual(rig.commands.map(\.target), [.offset(1_368)])
        rig.controller.mediaLayoutWillChange()
        marker.frame.origin.y += 150
        rig.controller.phaseChanged(.tracking)
        rig.advance(by: .milliseconds(300))
        XCTAssertEqual(rig.commands.count, 1)
    }

    func testHistoryBurstAndMediaRetainPositionAcrossCellRecycling() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.beginLoadingEarlierHistory()
        rig.report(offset: 0)
        let original = rig.messages[0].id
        let marker = rig.addMarker(y: 178, id: original)
        rig.publish(changes: .historyPrepend)
        marker.removeFromSuperview()
        _ = rig.addMarker(y: 126)
        rig.controller.mediaLayoutWillChange()
        rig.publish(changes: .historyEnrichment)
        rig.report(offset: 0, height: 6_000)
        rig.drain()
        XCTAssertEqual(rig.commands.map(\.target), [.anchorItem(rig.snapshot.rowIDs[0])])
        _ = rig.addMarker(y: 3_178, id: original)
        rig.drain()
        XCTAssertEqual(rig.scrollView.contentOffset.y, 3_000, accuracy: 0.5)
    }

    func testReusedNativeMarkerCannotStandInForAnOldMessage() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        let marker = rig.addMarker()
        let anchor = try XCTUnwrap(rig.controller.viewport.captureVisibleAnchor())
        rig.controller.viewport.bindAnchorView([UUID()], marker)
        XCTAssertNil(rig.controller.viewport.correctedOffset(for: anchor))
    }

    func testHiddenNativeCellCannotStandInForAnOldMessage() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        let marker = rig.addMarker()
        let anchor = try XCTUnwrap(rig.controller.viewport.captureVisibleAnchor())
        let hiddenCell = UIView(frame: marker.frame)
        rig.scrollView.addSubview(hiddenCell)
        hiddenCell.addSubview(marker)
        hiddenCell.isHidden = true
        XCTAssertTrue(marker.isDescendant(of: rig.scrollView))
        XCTAssertNil(rig.controller.viewport.correctedOffset(for: anchor))
    }

    func testRebindingSharedMarkerKeepsMessagesAlreadyMovedToAnotherView() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        let shared = rig.addMarker()
        let retainedID = UUID()
        rig.controller.viewport.bindAnchorView([rig.markerID, retainedID], shared)
        rig.controller.recordAnchorFrame([rig.markerID, retainedID], shared.convert(shared.bounds, to: nil))
        let anchor = try XCTUnwrap(rig.controller.viewport.captureVisibleAnchor())
        let inner = rig.addMarker(y: 1_360)
        rig.scrollView.contentSize.height += 60
        rig.controller.viewport.bindAnchorView([rig.markerID], inner)
        // 旧外层随后复用，只能撤销仍归它所有的 UUID，不能抹掉已迁入内层的绑定。
        rig.controller.viewport.bindAnchorView([retainedID], shared)
        XCTAssertEqual(try XCTUnwrap(rig.controller.viewport.correctedOffset(for: anchor)), 1_260)
    }

    func testPreservationExpiresWithoutFurtherScrollWrites() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.beginLoadingEarlierHistory()
        let marker = rig.addMarker()
        rig.publish(changes: .historyEnrichment)
        rig.drain()
        rig.commands.removeAll()
        rig.advance(by: .milliseconds(350))
        marker.frame.origin.y += 60
        rig.controller.recordAnchorFrame([rig.markerID], marker.convert(marker.bounds, to: nil))
        rig.drain()
        XCTAssertTrue(rig.commands.isEmpty, "过期事务不得因随后布局再次写入")
    }

    func testInteractionDiscardsOldAnchorEvenAfterReturningToIdle() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.beginLoadingEarlierHistory()
        let marker = rig.addMarker()
        rig.publish(changes: .historyEnrichment)
        marker.frame.origin.y += 60
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 600)
        rig.controller.phaseChanged(.decelerating)
        rig.drain()
        XCTAssertTrue(rig.commands.isEmpty)
        rig.controller.phaseChanged(.idle)
        rig.controller.recordAnchorFrame([rig.markerID], marker.convert(marker.bounds, to: nil))
        rig.drain()
        XCTAssertTrue(rig.commands.isEmpty, "手势后的阅读位置不能被旧事务拉回")
        XCTAssertEqual(rig.controller.mode, .readingHistory)
    }

    func testInitialPresentationRequiresActualTailButNotCompletedHistoryLoading() {
        let rig = ScrollRig(connect: false)
        XCTAssertFalse(rig.controller.isReadable)
        rig.controller.tailVisibilityChanged(true, epoch: rig.controller.epoch)
        XCTAssertFalse(rig.controller.isReadable, "尚未执行首次定位不能揭开正文")
        rig.connect()
        rig.report(offset: 1_100)
        // writer 模拟 scrollTo 到实际尾部，并反馈执行结果。
        XCTAssertTrue(rig.controller.isReadable)
        XCTAssertEqual(rig.controller.mode, .followingTail)
        rig.publish(changes: .historyEnrichment)
        XCTAssertTrue(rig.controller.isReadable, "后续历史补齐不重新遮罩")
    }

    func testInitialPresentationUncoversNativeTailWithoutSentinelVisibilityCallback() throws {
        let rig = ScrollRig(connect: false)
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.report(offset: 0)
        XCTAssertFalse(rig.controller.isReadable, "滚动命令执行前不能揭开遮罩")
        rig.connect()
        rig.drain()

        XCTAssertEqual(rig.commands.map(\.target), [.tail])
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_200, accuracy: 4)
        // 长 List 的尾行可能尚未实例化，不能让白色遮罩永久等待它的可见回调。
        XCTAssertTrue(rig.controller.isReadable)
        XCTAssertEqual(rig.controller.mode, .followingTail)
    }

    func testTailLayoutCorrectionUsesCurrentSizeAndDoesNotWriteDuringInteraction() {
        let rig = ScrollRig()
        rig.report(offset: 1_200, height: 2_400)
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_600)
        XCTAssertEqual(rig.commands.count, 1)
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 1_100, height: 2_800)
        XCTAssertEqual(rig.commands.count, 1)
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_100, "不能修正用户手势中的位置")
    }

    func testMeasuredReplyCaptionDoesNotRepeatAnAlreadyAppliedTailAdjustment() throws {
        let rig = ScrollRig()
        XCTAssertEqual(rig.controller.mode, .followingTail)
        // 进入窗口前，最后一行已经完成自测量并贴底。稍后视口缩短仍须纠偏。
        XCTAssertNil(rig.scrollView.window)
        rig.report(offset: 1_220, height: 2_020)
        XCTAssertTrue(rig.commands.isEmpty)
        rig.scrollView.bounds.size.height = 760
        rig.report(offset: 1_220, height: 2_020)
        XCTAssertEqual(rig.commands.map(\.target), [.tail])
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_260, accuracy: 0.5)

        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.commands.removeAll()
        rig.scrollView.contentInset.top = 12
        rig.report(offset: 1_260, height: 2_020)
        rig.drain()
        XCTAssertTrue(rig.commands.isEmpty, "原生列表已经贴底时不再执行一次定位")
    }

    func testRepeatedNativeOffsetFeedbackDoesNotCreateNewTailCommands() {
        let rig = ScrollRig()
        let marker = rig.addMarker()
        rig.report(offset: 1_200, height: 2_600)
        XCTAssertEqual(rig.commands.count, 1)
        // 复现日志中的系统回写：同一尺寸下反复把偏移减去 40pt。
        for _ in 0..<200 {
            rig.report(offset: 1_760, height: 2_600)
            rig.controller.anchorViewDidLayout([rig.markerID], view: marker, epoch: rig.controller.epoch)
            rig.report(offset: 1_800, height: 2_600)
        }
        XCTAssertEqual(rig.commands.count, 1, "offset 是执行结果，不得变成新滚动输入")
    }

    func testOldScopeCallbacksCannotWriteIntoReplacementList() {
        let rig = ScrollRig()
        let oldEpoch = rig.controller.epoch
        rig.publish(changes: .live)
        rig.scope = ScopedSessionID(profileID: "profile", sessionID: "replacement")
        rig.publish(changes: .historyReplacement)
        rig.commands.removeAll()
        rig.controller.geometryChanged(rig.metrics(offset: 300, height: 3_000), epoch: oldEpoch)
        rig.controller.tailVisibilityChanged(true, epoch: oldEpoch)
        rig.controller.phaseChanged(.tracking, epoch: oldEpoch)
        rig.controller.connect(epoch: oldEpoch) { _ in XCTFail("旧 executor 不得重新接线") }
        rig.drain()
        XCTAssertTrue(rig.commands.isEmpty)
        XCTAssertFalse(rig.controller.isInteracting)
        XCTAssertFalse(rig.controller.isReadable)
        XCTAssertEqual(rig.controller.scope, rig.scope)
    }

    func testInitialCommandDoesNotRequireNativeTailCellToExist() {
        let scheduler = ManualScrollScheduler()
        let controller = ConversationTimelineScrollController(scheduler: scheduler.scheduler)
        let snapshot = ConversationTimelineItemCache().snapshot(
            from: [ConversationMessage(role: .assistant, content: "first")],
            scope: ScopedSessionID(profileID: "profile", sessionID: "first")
        )
        controller.prepare(snapshot)
        var commands: [ConversationTimelineScrollCommand] = []
        controller.connect(epoch: controller.epoch) { commands.append($0) }
        controller.geometryChanged(
            ConversationTimelineScrollMetrics(
                isNearBottom: false, contentOffsetY: 0, contentHeight: 2_000,
                minimumOffsetY: 0, maximumOffsetY: 1_200
            ), epoch: controller.epoch
        )
        scheduler.drain()
        XCTAssertNil(controller.viewport.scrollView)
        XCTAssertEqual(commands.map(\.target), [.tail])
    }

    func testLateNativeViewportRecoversInitialTailAfterProxyMiss() throws {
        let rig = ScrollRig(connect: false)
        rig.scope = ScopedSessionID(profileID: "profile", sessionID: "replacement")
        rig.publish(changes: .historyReplacement)
        let epoch = rig.controller.epoch
        var proxyAttempts = 0
        var nativeAttempts = 0
        rig.controller.connect(epoch: epoch) { command in
            XCTAssertEqual(command.target, .tail)
            if rig.controller.viewport.scrollToTail(animated: command.animated) {
                nativeAttempts += 1
            } else {
                // SwiftUI has reported geometry, but the new List snapshot cannot resolve the sentinel yet.
                proxyAttempts += 1
            }
        }
        rig.report(offset: 0)
        rig.drain()
        XCTAssertEqual(proxyAttempts, 1)
        XCTAssertFalse(rig.controller.isReadable)

        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.bind(scrollView: rig.scrollView, epoch: epoch)
        rig.report(offset: 0)
        rig.drain()

        XCTAssertEqual(nativeAttempts, 1, "Binding a usable native view must recover the missed tail command")
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_200, accuracy: 4)
        XCTAssertTrue(rig.controller.isReadable)
        rig.controller.bind(scrollView: rig.scrollView, epoch: epoch)
        rig.drain()
        XCTAssertEqual(nativeAttempts, 1, "Repeated binding is not a new scroll intent")
    }

    func testMountedZeroHeightViewportDefersNativeTailUntilSameLayoutIsReady() throws {
        let rig = ScrollRig(connect: false)
        rig.scope = ScopedSessionID(profileID: "profile", sessionID: "replacement")
        rig.publish(changes: .historyReplacement)
        let epoch = rig.controller.epoch
        rig.report(offset: 0)

        rig.scrollView.contentSize.height = 0
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.bind(scrollView: rig.scrollView, epoch: epoch)
        var proxyAttempts = 0
        var nativeAttempts = 0
        rig.controller.connect(epoch: epoch) { command in
            XCTAssertEqual(command.target, .tail)
            if rig.controller.viewport.scrollToTail(animated: command.animated) {
                nativeAttempts += 1
            } else {
                proxyAttempts += 1
            }
        }
        rig.drain()
        XCTAssertEqual(proxyAttempts, 1, "An empty native layout must leave the proxy fallback available")
        XCTAssertEqual(nativeAttempts, 0)
        XCTAssertFalse(rig.controller.isReadable, "A zero-height view at offset zero cannot confirm the tail")

        rig.report(offset: 0)
        rig.drain()
        XCTAssertEqual(nativeAttempts, 1, "The now-usable viewport must recover at the original layout size")
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_200, accuracy: 4)
        XCTAssertTrue(rig.controller.isReadable)
    }

    func testLateNativeViewportDoesNotReplayProxyTailAfterReadingGesture() throws {
        let rig = ScrollRig(connect: false)
        rig.scope = ScopedSessionID(profileID: "profile", sessionID: "replacement")
        rig.publish(changes: .historyReplacement)
        let epoch = rig.controller.epoch
        rig.controller.connect(epoch: epoch) { rig.commands.append($0) }
        rig.report(offset: 0)
        rig.drain()
        XCTAssertEqual(rig.commands.map(\.target), [.tail])

        rig.controller.phaseChanged(.tracking, epoch: epoch)
        rig.report(offset: 0)
        rig.controller.phaseChanged(.idle, epoch: epoch)
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        let row = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 40))
        rig.scrollView.addSubview(row)
        rig.controller.anchorViewDidLayout([rig.markerID], view: row, epoch: epoch)
        rig.drain()
        XCTAssertEqual(rig.controller.mode, .readingHistory)
        XCTAssertEqual(rig.commands.map(\.target), [.tail])
        XCTAssertEqual(rig.scrollView.contentOffset.y, 0)
    }

    func testCurrentListGeometryConnectsMissingExecutorAfterRapidReplacement() throws {
        let rig = ScrollRig(connect: false)
        let oldEpoch = rig.controller.epoch
        rig.scope = ScopedSessionID(profileID: "profile", sessionID: "replacement")
        rig.publish(changes: .historyReplacement)
        let epoch = rig.controller.epoch
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.controller.bind(scrollView: rig.scrollView, epoch: epoch)
        rig.report(offset: 0)
        rig.drain()
        XCTAssertTrue(rig.commands.isEmpty)
        XCTAssertFalse(rig.controller.isReadable)

        var connections = 0
        let connect = {
            connections += 1
            rig.connect()
        }
        rig.controller.geometryChanged(rig.metrics(offset: 0, height: 2_000), epoch: oldEpoch, connectIfMissing: connect)
        XCTAssertEqual(connections, 0, "Stale geometry cannot install a new executor")
        rig.controller.geometryChanged(rig.metrics(offset: 0, height: 2_000), epoch: epoch, connectIfMissing: connect)
        rig.drain()
        XCTAssertEqual(rig.commands.map(\.target), [.tail])
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_200, accuracy: 4)
        XCTAssertTrue(rig.controller.isReadable)
        rig.controller.geometryChanged(rig.metrics(offset: 1_200, height: 2_000), epoch: epoch, connectIfMissing: connect)
        XCTAssertEqual(connections, 1)
    }

    func testEmptyListCallbacksCannotAffectFirstContentList() {
        let controller = ConversationTimelineScrollController()
        let cache = ConversationTimelineItemCache()
        let scope = ScopedSessionID(profileID: "", sessionID: "cold-session")
        controller.prepare(cache.snapshot(from: [], scope: scope))
        let emptyEpoch = controller.epoch
        controller.prepare(cache.snapshot(from: [ConversationMessage(role: .assistant, content: "first")], scope: scope))
        XCTAssertGreaterThan(controller.epoch, emptyEpoch)
        controller.phaseChanged(.tracking, epoch: emptyEpoch)
        controller.connect(epoch: emptyEpoch) { _ in XCTFail("空 List 不能为正文执行滚动") }
        controller.tailVisibilityChanged(true, epoch: emptyEpoch)
        XCTAssertFalse(controller.isInteracting)
        XCTAssertFalse(controller.isReadable)
    }

    func testFirstContentEndsInteractionOwnedByEmptyListAndBecomesReadable() {
        let rig = ScrollRig(connect: false, startsEmpty: true)
        let emptyEpoch = rig.controller.epoch
        rig.controller.phaseChanged(.tracking, epoch: emptyEpoch)
        XCTAssertTrue(rig.controller.isInteracting)

        rig.messages = [ConversationMessage(role: .assistant, content: "首批历史")]
        rig.publish(changes: .historyReplacement)
        XCTAssertGreaterThan(rig.controller.epoch, emptyEpoch)
        XCTAssertFalse(rig.controller.isInteracting, "新 List 不得继承已经失效的手势")
        rig.controller.phaseChanged(.idle, epoch: emptyEpoch)
        rig.controller.bind(scrollView: rig.scrollView, epoch: rig.controller.epoch)
        rig.connect()
        rig.report(offset: 0)
        rig.controller.tailVisibilityChanged(true, epoch: rig.controller.epoch)
        rig.drain()

        XCTAssertTrue(rig.controller.isReadable)
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_200, accuracy: 4)
        let cache = ConversationTimelineItemCache()
        _ = cache.snapshot(from: rig.messages, scope: rig.scope)
        let next = cache.snapshot(
            from: rig.messages + [ConversationMessage(role: .assistant, content: "后续补齐")],
            suspendingUpdates: rig.controller.isInteracting, scope: rig.scope
        )
        XCTAssertEqual(next.rows.count, 2, "首屏之后的投影不能继续冻结")
    }

    func testSubmissionBeforeInitialHandoffStillRequiresAndCompletesReadableTail() {
        for includesAssistantUpdate in [false, true] {
            let rig = ScrollRig(connect: false)
            rig.messages.append(ConversationMessage(clientMessageID: "submission", role: .user, content: "继续"))
            if includesAssistantUpdate {
                rig.messages.append(ConversationMessage(role: .assistant, content: "已开始回复"))
            }
            rig.publish(changes: [.localSubmission, .live])
            XCTAssertFalse(rig.controller.isReadable, "发送意图不能提前揭开未定位的正文")
            rig.connect()
            rig.report(offset: 0)
            XCTAssertFalse(rig.controller.isReadable, "还需要尾部哨兵确认")
            rig.controller.tailVisibilityChanged(true, epoch: rig.controller.epoch)
            rig.drain()
            XCTAssertTrue(rig.controller.isReadable, "本地发送不能跳过可读性交接入口")
            XCTAssertEqual(rig.controller.mode, .followingTail)
            XCTAssertEqual(rig.scrollView.contentOffset.y, 1_200, accuracy: 4)
        }
    }

    func testReturnToTailBeforeInitialHandoffDoesNotStrandTheCover() {
        let rig = ScrollRig(connect: false)
        rig.controller.returnToTail()
        XCTAssertFalse(rig.controller.isReadable)
        rig.connect()
        rig.report(offset: 0)
        rig.controller.tailVisibilityChanged(true, epoch: rig.controller.epoch)
        rig.drain()
        XCTAssertTrue(rig.controller.isReadable)
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_200, accuracy: 4)
    }

    func testReturnToTailDuringDecelerationRunsImmediatelyAndOnlyOnce() {
        let rig = ScrollRig()
        XCTAssertTrue(rig.controller.isReadable)
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 600)
        rig.controller.phaseChanged(.decelerating)
        rig.controller.returnToTail()
        XCTAssertEqual(rig.commands.map(\.target), [.tail])
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_200, accuracy: 4)
        XCTAssertEqual(rig.controller.mode, .followingTail)
        rig.controller.phaseChanged(.idle)
        rig.drain()
        XCTAssertEqual(rig.commands.count, 1)
    }

    func testNewGestureAfterReturnToTailCanResumeReadingHistory() {
        let rig = ScrollRig()
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 600)
        rig.controller.phaseChanged(.decelerating)
        rig.controller.returnToTail()
        XCTAssertEqual(rig.commands.map(\.target), [.tail])
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 450)
        rig.controller.phaseChanged(.idle)
        rig.drain()
        XCTAssertEqual(rig.commands.count, 1)
        XCTAssertEqual(rig.controller.mode, .readingHistory)
        XCTAssertEqual(rig.scrollView.contentOffset.y, 450, accuracy: 0.5)
    }

    func testReleasingBeforeFinalGeometryDoesNotResumeFollowingOnHistoryUpdate() {
        let rig = ScrollRig()
        rig.controller.phaseChanged(.tracking)
        // UIKit 已移动，SwiftUI 的几何回调到停稳后才送达。
        rig.scrollView.contentOffset.y = 800
        rig.controller.phaseChanged(.idle)
        rig.report(offset: 800)
        XCTAssertEqual(rig.scrollView.contentOffset.y, 800)
        rig.publish(changes: .historyReplacement)
        rig.drain()
        XCTAssertEqual(rig.controller.mode, .readingHistory)
        XCTAssertFalse(rig.commands.contains { $0.target == .tail })
        XCTAssertEqual(rig.scrollView.contentOffset.y, 800, accuracy: 0.5)
    }

    func testSmallDragStaysAtReadingPositionOnHistoryUpdate() {
        for distance: CGFloat in [5, 8, 10, 12, 14, 18] {
            let rig = ScrollRig()
            rig.controller.phaseChanged(.interacting)
            let offset = 1_200 - distance
            rig.report(offset: offset)
            rig.controller.phaseChanged(.idle)
            rig.publish(changes: .historyEnrichment)
            rig.drain()
            XCTAssertEqual(rig.controller.mode, .readingHistory)
            XCTAssertFalse(rig.commands.contains { $0.target == .tail })
            XCTAssertEqual(rig.scrollView.contentOffset.y, offset, accuracy: 0.5)
        }
    }

    func testTailToleranceAndPassiveGrowthDoNotDetachOnTouch() {
        for (offset, height): (CGFloat, CGFloat) in [(1_196, 2_000), (1_203, 2_000), (1_200, 2_065)] {
            let rig = ScrollRig()
            rig.controller.phaseChanged(.tracking)
            rig.report(offset: offset, height: height)
            rig.controller.phaseChanged(.idle)
            rig.publish(changes: .historyEnrichment)
            rig.drain()
            XCTAssertEqual(rig.controller.mode, .followingTail)
            XCTAssertEqual(rig.scrollView.contentOffset.y, height - 800, accuracy: 0.5)
        }
    }

    func testDecelerationEndsAboveTailBeforeMediaOrHistoryIsPublished() {
        let rig = ScrollRig()
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 1_198)
        rig.controller.phaseChanged(.decelerating)
        rig.scrollView.contentOffset.y = 1_190
        rig.controller.mediaReadyDuringScroll()
        rig.controller.phaseChanged(.idle)
        rig.publish(changes: .historyEnrichment)
        rig.drain()
        XCTAssertEqual(rig.controller.mode, .readingHistory)
        XCTAssertFalse(rig.commands.contains { $0.target == .tail })
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_190, accuracy: 0.5)
        rig.controller.returnToTail()
        rig.controller.phaseChanged(.animating)
        rig.controller.phaseChanged(.idle)
        XCTAssertEqual(rig.controller.mode, .followingTail)
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_200, accuracy: 0.5)
    }

    func testLeavingBottomShowsReturnButtonFromMeasuredDistance() {
        let rig = ScrollRig()
        XCTAssertFalse(rig.controller.canReturnToTail)
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 1_175)
        XCTAssertTrue(rig.controller.canReturnToTail, "小幅上滑也应出现入口")
        rig.controller.phaseChanged(.idle)
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 1_200)
        rig.controller.phaseChanged(.idle)
        XCTAssertFalse(rig.controller.canReturnToTail)
        // 即使滚动模式仍是 followingTail，真实视口离底也应显示入口。
        rig.report(offset: 900)
        XCTAssertEqual(rig.controller.mode, .followingTail)
        XCTAssertTrue(rig.controller.canReturnToTail)
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 800)
        XCTAssertEqual(rig.controller.mode, .readingHistory)
        XCTAssertTrue(rig.controller.canReturnToTail)
    }

    func testNativeViewportScrollsToActualBottomWithContentInset() throws {
        let rig = ScrollRig()
        rig.scrollView.contentInset.bottom = 40
        rig.scrollView.contentOffset.y = 400
        XCTAssertFalse(rig.controller.viewport.scrollToTail(animated: false))
        XCTAssertEqual(rig.scrollView.contentOffset.y, 400)
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        XCTAssertTrue(rig.controller.viewport.scrollToTail(animated: false))
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_240, accuracy: 0.5)
    }

    func testThawedMetadataSnapshotDoesNotDiscardExplicitReturnToTail() {
        let rig = ScrollRig()
        rig.controller.phaseChanged(.tracking)
        rig.report(offset: 600)
        rig.controller.phaseChanged(.decelerating)
        rig.controller.returnToTail()
        rig.controller.phaseChanged(.idle)
        // 隐藏输出等来源更新只提高 revision，不改变 rows 或总高度。
        rig.publish(changes: .live)
        rig.drain()
        XCTAssertEqual(rig.commands.map(\.target), [.tail])
        XCTAssertEqual(rig.scrollView.contentOffset.y, 1_200, accuracy: 4)
    }

    func testInitialPresentationCompletesWhenCommandDoesNotChangeGeometry() throws {
        let rig = ScrollRig(connect: false)
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.report(offset: 1_200)
        rig.controller.tailVisibilityChanged(true, epoch: rig.controller.epoch)
        XCTAssertFalse(rig.controller.isReadable)
        rig.controller.connect(epoch: rig.controller.epoch) { _ in }
        rig.drain()
        XCTAssertTrue(rig.controller.isReadable, "无变化的 scrollTo 不会再报告 geometry，仍须交接首屏")
    }

    func testExpansionKeepsItsItemTargetThroughoutLayoutAnimation() {
        let rig = ScrollRig()
        let input = rig.controller.expansionChanged("activity-batch", isExpanded: true)
        rig.drain()
        for height in stride(from: 2_100, through: 2_500, by: 100) {
            rig.report(offset: 1_200, height: CGFloat(height))
        }
        XCTAssertFalse(rig.commands.isEmpty)
        XCTAssertTrue(rig.commands.allSatisfy { $0.target == .item("activity-batch") })
        rig.controller.expansionCompleted(input)
        let count = rig.commands.count
        rig.drain()
        XCTAssertEqual(rig.commands.count, count)
    }

    func testHistoryExpansionAnchorSurvivesUntilAnimationCompletion() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.scrollView.contentOffset.y = 600
        rig.controller.beginLoadingEarlierHistory()
        let marker = rig.addMarker(y: 700)
        let input = rig.controller.expansionChanged("activity-batch", isExpanded: true)
        rig.drain()
        // 越过单次布局的取消上限：动画展开的锚点只由完成回调结束。
        rig.advance(by: .milliseconds(350))
        marker.frame.origin.y += 60
        rig.controller.recordAnchorFrame([UUID()], CGRect(x: 0, y: 500, width: 10, height: 10))
        rig.drain()
        XCTAssertEqual(rig.scrollView.contentOffset.y, 660)
        rig.controller.expansionCompleted(input)
        let count = rig.commands.count
        marker.frame.origin.y += 60
        rig.controller.recordAnchorFrame([UUID()], CGRect(x: 0, y: 500, width: 10, height: 10))
        rig.drain()
        XCTAssertEqual(rig.commands.count, count, "动画完成后结束锚点，不持续持有旧阅读位置")
    }

    func testNonAnimatedExpansionPreservesNextLayoutAndThenExpires() throws {
        let rig = ScrollRig()
        let window = try mount(rig.scrollView)
        defer { window.isHidden = true }
        rig.scrollView.contentOffset.y = 600
        rig.controller.beginLoadingEarlierHistory()
        let marker = rig.addMarker(y: 700)
        rig.controller.expansionChanged("activity-batch", isExpanded: true, isAnimated: false)
        marker.frame.origin.y += 60
        rig.drain()
        XCTAssertEqual(rig.commands.map(\.target), [.offset(660)])
        XCTAssertEqual(rig.scrollView.contentOffset.y, 660)
        rig.advance(by: .milliseconds(350))
        let count = rig.commands.count
        marker.frame.origin.y += 60
        rig.controller.recordAnchorFrame([UUID()], CGRect(x: 0, y: 500, width: 10, height: 10))
        rig.drain()
        XCTAssertEqual(rig.commands.count, count)
    }

    func testDiagnosticsAreOptInBoundedAndLazy() {
        let trace = ConversationScrollDiagnostics()
        var evaluated = false
        func detail() -> String { evaluated = true; return "count=1" }
        trace.record("disabled", detail())
        XCTAssertFalse(evaluated)
        trace.start()
        for _ in 0..<(ConversationScrollDiagnostics.capacity + 10) { trace.record("test", "count=1") }
        trace.stop()
        let exported = trace.export()
        XCTAssertEqual(exported.split(separator: "\n").count, ConversationScrollDiagnostics.capacity + 1)
        XCTAssertTrue(exported.contains("stop"))
        trace.record("after_stop")
        XCTAssertEqual(trace.export(), exported)
    }

    private func mount(_ scrollView: UIScrollView) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view.addSubview(scrollView)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return window
    }
}

/// 替代控制器的 MainActor Task：drain 执行所有已到期工作（含执行中新排入的下一轮工作），
/// advance 推进虚拟时钟。yield 要经全局执行器绕回主线程，CI 负载下固定次数不是完成屏障。
@MainActor
private final class ManualScrollScheduler {
    private struct Entry {
        let id: Int
        let due: Duration
        let work: @MainActor () -> Void
    }

    private var now = Duration.zero
    private var nextID = 0
    private var entries: [Entry] = []

    var scheduler: ConversationTimelineScrollScheduler {
        ConversationTimelineScrollScheduler(
            nextTurn: { [weak self] work in self?.enqueue(after: .zero, work) ?? .init {} },
            after: { [weak self] delay, work in self?.enqueue(after: delay, work) ?? .init {} }
        )
    }

    func drain() {
        advance(by: .zero)
    }

    func advance(by delta: Duration) {
        let target = now + delta
        while let next = entries.filter({ $0.due <= target }).min(by: { ($0.due, $0.id) < ($1.due, $1.id) }) {
            entries.removeAll { $0.id == next.id }
            now = max(now, next.due)
            next.work()
        }
        now = target
    }

    private func enqueue(
        after delay: Duration,
        _ work: @escaping @MainActor () -> Void
    ) -> ConversationTimelineScrollScheduler.Cancellation {
        nextID += 1
        let id = nextID
        entries.append(Entry(id: id, due: now + delay, work: work))
        return .init { [weak self] in self?.entries.removeAll { $0.id == id } }
    }
}

@MainActor
private final class ScrollRig {
    let scheduler = ManualScrollScheduler()
    let controller: ConversationTimelineScrollController
    let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
    var scope = ScopedSessionID(profileID: "profile", sessionID: "session")
    var messages = [ConversationMessage(role: .assistant, content: "first")]
    let markerID = UUID()
    var commands: [ConversationTimelineScrollCommand] = []
    private var revision = 0
    private(set) var historyTransitions = 0
    private(set) var snapshot = ConversationTimelineSnapshot.empty

    init(connect shouldConnect: Bool = true, startsEmpty: Bool = false) {
        controller = ConversationTimelineScrollController(scheduler: scheduler.scheduler)
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.contentSize = CGSize(width: 400, height: 2_000)
        scrollView.contentOffset.y = 1_200
        if startsEmpty { messages = [] }
        publish(changes: .historyReplacement)
        controller.bind(scrollView: scrollView, epoch: controller.epoch)
        if shouldConnect {
            connect()
            report(offset: 1_200)
            controller.tailVisibilityChanged(true, epoch: controller.epoch)
            commands.removeAll()
        }
    }

    /// 执行已排入的合并任务；断言前的唯一同步点。
    func drain() {
        scheduler.drain()
    }

    /// 推进虚拟时钟，触发到期的锚点取消上限。
    func advance(by delta: Duration) {
        scheduler.advance(by: delta)
    }

    func publish(
        changes: ConversationTimelineChangeReasons,
        expandedProcessMessageIDs: Set<UUID> = [],
        activeTurn: ConversationTimelineActiveTurn? = nil
    ) {
        revision += 1
        let rows = ConversationTimelineItemBuilder.items(
            from: messages,
            expandedProcessMessageIDs: expandedProcessMessageIDs,
            activeTurn: activeTurn
        )
        snapshot = ConversationTimelineSnapshot(
            scope: scope, rows: rows, rowIDs: rows.map(\.id), tail: nil,
            changes: changes, revision: revision
        )
        controller.prepare(snapshot, canvas: transitionCanvas())
        controller.snapshotWasPublished()
    }

    private func transitionCanvas() -> UIColor {
        historyTransitions += 1
        return .systemBackground
    }

    func connect() {
        controller.connect(epoch: controller.epoch) { [weak self] command in
            guard let self else { return }
            commands.append(command)
            switch command.target {
            case .tail: scrollView.contentOffset.y = scrollView.contentSize.height - scrollView.bounds.height
            case let .offset(offset): scrollView.contentOffset.y = offset
            case .item, .anchorItem: break
            }
            controller.geometryChanged(
                metrics(offset: scrollView.contentOffset.y, height: scrollView.contentSize.height),
                epoch: controller.epoch
            )
        }
    }

    func report(offset: CGFloat, height: CGFloat = 2_000) {
        scrollView.contentSize.height = height
        scrollView.contentOffset.y = offset
        controller.geometryChanged(metrics(offset: offset, height: height), epoch: controller.epoch)
    }

    func metrics(offset: CGFloat, height: CGFloat) -> ConversationTimelineScrollMetrics {
        ConversationTimelineScrollMetrics(
            isNearBottom: height - 800 - offset <= 120,
            contentOffsetY: offset, contentHeight: height, minimumOffsetY: 0, maximumOffsetY: height - 800
        )
    }

    @discardableResult
    func addMarker(y: CGFloat = 1_300, id explicitID: UUID? = nil) -> UIView {
        let marker = UIView(frame: CGRect(x: 0, y: y, width: 300, height: 40))
        scrollView.addSubview(marker)
        let id = explicitID ?? (y == 1_300 ? markerID : UUID())
        controller.viewport.bindAnchorView([id], marker)
        controller.recordAnchorFrame([id], marker.convert(marker.bounds, to: nil))
        return marker
    }
}
