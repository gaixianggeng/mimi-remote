import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

final class WorkbenchTopScrollEdgeTests: XCTestCase {
    func testBoostStaysOffUntilContentUnderlapsNavigationLayer() {
        // 静止时（贴顶、或列表不足一屏而停在负 inset 上）加深层必须完全不画。
        XCTAssertEqual(WorkbenchTopScrollEdgeBoostRamp.intensity(forUnderlap: 0), 0)
        XCTAssertEqual(WorkbenchTopScrollEdgeBoostRamp.intensity(forUnderlap: -120), 0)
        XCTAssertEqual(WorkbenchTopScrollEdgeBoostRamp.intensity(forUnderlap: 1), 0)

        let ramp = WorkbenchTopScrollEdgeBoostRamp.rampDistance
        let midway = WorkbenchTopScrollEdgeBoostRamp.intensity(forUnderlap: ramp / 2)
        XCTAssertGreaterThan(midway, 0)
        XCTAssertLessThan(midway, 1)
        XCTAssertEqual(WorkbenchTopScrollEdgeBoostRamp.intensity(forUnderlap: ramp), 1)
        XCTAssertEqual(WorkbenchTopScrollEdgeBoostRamp.intensity(forUnderlap: ramp * 40), 1)

        // 量化保证整条 ramp 的状态更新次数有上界，滚动时不会每帧重绘顶部材质。
        let distinctValues = Set(
            stride(from: CGFloat(0), through: ramp, by: 0.5)
                .map { WorkbenchTopScrollEdgeBoostRamp.intensity(forUnderlap: $0) }
        )
        XCTAssertLessThanOrEqual(
            distinctValues.count,
            Int(WorkbenchTopScrollEdgeBoostRamp.intensitySteps) + 1
        )
    }

    @MainActor
    func testAutomaticPositioningCoalescesInsetAndOffsetAndRepairsMissingBoost() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("需要系统滚动边缘效果") }
        let list = makeList()
        let edges = ConversationTimelineScrollEdges(scrollView: list)
        var rendered = ConversationTimelineTopEdgeSample()
        var writes: [ConversationTimelineTopEdgeSample] = []
        let binding = Binding(get: { rendered }, set: { sample in
            rendered = sample
            writes.append(sample)
        })
        func layout(top: CGFloat, offset: CGFloat) {
            list.contentInset.top = top
            list.contentOffset.y = offset
            edges.configure(
                allowsTopUnderlap: true, deepensTopScrollEdge: true,
                hidesBottomScrollEdge: false, topEdgeSample: binding
            )
            edges.updateBoostIfNeeded()
        }

        // 先挂载标题，再贴底，最后状态栏高度到齐。不能在 SwiftUI 的更新栈里回写。
        layout(top: 56, offset: -56)
        layout(top: 56, offset: 2_400)
        layout(top: 118, offset: 2_400)
        XCTAssertTrue(writes.isEmpty)
        await flushMainQueue()
        let full = ConversationTimelineTopEdgeSample(intensity: 1, topInset: 118)
        XCTAssertEqual(writes, [full])

        // 重载过程中临时贴顶，再回到原先满档，不能让排队的零档覆盖最终结果。
        layout(top: 118, offset: -118)
        layout(top: 118, offset: 2_400)
        await flushMainQueue()
        XCTAssertEqual(writes, [full])

        rendered = .init()
        layout(top: 118, offset: 2_400)
        await flushMainQueue()
        XCTAssertEqual(writes, [full, full], "几何没变，但视图已丢失满档，应重新投递")
        layout(top: 118, offset: 2_200)
        await flushMainQueue()
        XCTAssertEqual(writes.count, 2, "满档区间内滚动不应重复更新视图")
    }

    @MainActor
    func testSystemEdgeAndBoostFollowUnderlapAndLayoutChanges() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("需要系统滚动边缘效果") }
        let list = makeList()
        let edges = ConversationTimelineScrollEdges(scrollView: list)
        var rendered = ConversationTimelineTopEdgeSample()
        func configure(underlap: Bool = true, compact: Bool = true) {
            edges.configure(
                allowsTopUnderlap: underlap, deepensTopScrollEdge: compact,
                hidesBottomScrollEdge: !compact,
                topEdgeSample: Binding(get: { rendered }, set: { rendered = $0 })
            )
            edges.updateBoostIfNeeded()
        }

        list.contentInset.top = 118
        configure()
        for (distance, expected) in [(0.0, 0.0), (12, 0.5), (24, 1), (400, 1), (0, 0)] {
            list.contentOffset.y = distance - 118
            edges.updateBoostIfNeeded()
            await flushMainQueue()
            XCTAssertEqual(rendered, .init(intensity: expected, topInset: 118))
            XCTAssertFalse(list.topEdgeEffect.isHidden)
            XCTAssertEqual(list.topEdgeEffect.style, .soft)
        }

        list.contentOffset.y = 800
        configure(compact: false)
        await flushMainQueue()
        XCTAssertFalse(list.topEdgeEffect.isHidden, "宽屏保留系统虚化")
        XCTAssertTrue(list.bottomEdgeEffect.isHidden)
        XCTAssertEqual(rendered, .init())
        configure()
        await flushMainQueue()
        XCTAssertEqual(rendered.intensity, 1)
        configure(underlap: false)
        await flushMainQueue()
        XCTAssertTrue(list.topEdgeEffect.isHidden)
        XCTAssertEqual(rendered, .init())

        list.contentInset.top = 0
        configure()
        await flushMainQueue()
        XCTAssertTrue(list.topEdgeEffect.isHidden)
        XCTAssertEqual(rendered, .init())
        list.contentInset.top = 118
        configure()
        edges.detach()
        await flushMainQueue()
        XCTAssertEqual(rendered, .init(), "拆卸后不能用旧列表的满档覆盖新视图")
    }

    @MainActor
    private func makeList() -> UIScrollView {
        let list = UIScrollView(frame: CGRect(x: 0, y: 0, width: 402, height: 800))
        list.contentInsetAdjustmentBehavior = .never
        list.contentSize = CGSize(width: 402, height: 3_200)
        return list
    }

    private func flushMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
