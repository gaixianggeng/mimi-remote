import Observation
import SwiftUI
import XCTest
@testable import MimiRemote

final class WorkspacePagerTransitionAndRefreshTests: XCTestCase {
    @MainActor
    func testWorkspacePagerTransitionStateIsolatesDistantChipSlotsFromObservationInvalidation() {
        final class CounterBox: @unchecked Sendable {
            var counts: [Int: Int] = [:]
            var armedIndices: Set<Int> = []
            var parentSlotLookupInvalidations = 0
        }

        let state = WorkspacePagerTransitionState()
        let counters = CounterBox()
        let slots: [WorkspaceChipTransitionSlot] = withObservationTracking {
            (0..<10).map { state.slot(for: $0) }
        } onChange: {
            counters.parentSlotLookupInvalidations += 1
        }

        // 先落到第 0 页，所有槽位完成首帧初始化；远端槽位（index >= 4）已钳制在衰减底值。
        state.update(pagePosition: 0.0)
        XCTAssertEqual(counters.parentSlotLookupInvalidations, 0, "读取 slot(for:) 不应让父视图订阅 pagePosition 变更")
        XCTAssertEqual(slots[0].selectionProgress, 1.0)
        XCTAssertEqual(slots[1].selectionProgress, 0.0)
        XCTAssertEqual(slots[5].selectionProgress, 0.0)
        XCTAssertEqual(
            slots[5].clampedVisualDistance,
            WorkspacePagerTransition.maxEffectiveVisualDistance(restingNameDisclosure: 0)
        )

        func ensureTrackingSlot(_ index: Int) {
            guard counters.armedIndices.insert(index).inserted else { return }
            withObservationTracking {
                _ = slots[index].selectionProgress
                _ = slots[index].clampedVisualDistance
            } onChange: {
                counters.armedIndices.remove(index)
                counters.counts[index, default: 0] += 1
            }
        }

        // 拖动 0.0 -> 0.3：index 0/1/2 处于波形衰减范围内应收到通知，index 5/8 应保持零失效。
        for step in [CGFloat(0.1), 0.2, 0.3] {
            for idx in [0, 1, 2, 5, 8] {
                ensureTrackingSlot(idx)
            }
            state.update(pagePosition: step)
        }
        XCTAssertEqual(counters.counts[0], 3, "当前页胶囊应逐帧更新")
        XCTAssertEqual(counters.counts[1], 3, "目标相邻胶囊应逐帧更新")
        XCTAssertEqual(counters.counts[2], 3, "波形衰减区胶囊应随距离平滑更新")
        XCTAssertEqual(counters.counts[5, default: 0], 0, "超出衰减截止距离的远端胶囊不应被无效失效")
        XCTAssertEqual(counters.counts[8, default: 0], 0, "更远端胶囊不应被无效失效")

        // 宽屏 restingNameDisclosure = 1.0 时衰减截止距离收敛到 2.0，拖动 0.3 -> 0.8 期间 index 3 也保持零失效。
        state.update(restingNameDisclosure: 1.0)
        counters.counts.removeAll()
        for step in [CGFloat(0.45), 0.65, 0.8] {
            for idx in [0, 1, 3, 5] {
                ensureTrackingSlot(idx)
            }
            state.update(pagePosition: step)
        }
        XCTAssertEqual(counters.counts[0], 3)
        XCTAssertEqual(counters.counts[1], 3)
        XCTAssertEqual(counters.counts[3, default: 0], 0, "宽屏截止距离 2.0 之外的胶囊不应失效")
        XCTAssertEqual(counters.counts[5, default: 0], 0)

        // 当滑动进入 index 5 邻域（4.4），此前唯一挂载的观察者应准确唤醒 1 次并同步进度。
        counters.counts.removeAll()
        ensureTrackingSlot(5)
        state.update(pagePosition: 4.4)
        XCTAssertEqual(counters.counts[5], 1)
        XCTAssertEqual(slots[5].selectionProgress ?? -1, 0.4, accuracy: 0.0001)
        XCTAssertEqual(slots[5].clampedVisualDistance ?? -1, 0.6, accuracy: 0.0001)

        // 置空 pagePosition 复位全部槽位，且裁剪后旧索引不再保留。
        state.update(pagePosition: nil)
        XCTAssertNil(slots[5].selectionProgress)
        XCTAssertNil(slots[5].clampedVisualDistance)
        state.pruneSlots(keepingCount: 3)
        XCTAssertFalse(state.slot(for: 5) === slots[5], "pruneSlots 后越界索引应释放旧槽位实例")
    }

    func testWorkspacePagerTransitionClampedOpacityMatchesUnclampedFormula() {
        for disclosure in [CGFloat(0), 0.25, 0.5, 0.75, 1.0] {
            let maxDistance = WorkspacePagerTransition.maxEffectiveVisualDistance(
                restingNameDisclosure: disclosure
            )
            let floor = 0.42 + 0.26 * Double(disclosure)
            for rawDistanceStep in 0...100 {
                let rawDistance = CGFloat(rawDistanceStep) * 0.1
                let expected = max(floor, 1 - Double(rawDistance) * 0.16)
                let clamped = WorkspacePagerTransition.clampedVisualDistance(
                    projectIndex: 0,
                    pagePosition: rawDistance,
                    maxVisualDistance: maxDistance
                )
                let actual = WorkspacePagerTransition.chipOpacity(
                    visualDistance: clamped,
                    restingNameDisclosure: disclosure
                )
                XCTAssertEqual(
                    actual,
                    expected,
                    accuracy: 1e-12,
                    "钳制距离后的透明度必须与原公式逐点一致（disclosure=\(disclosure), d=\(rawDistance)）"
                )
            }
        }
    }

    @MainActor
    func testWorkspaceProjectChipIconExclusionsMatchesOtherProjectAssignmentsAndClearsWhenPoolExhausted() {
        let suite = "WorkspaceChipIconExclusions.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let appearanceStore = WorkspaceAppearanceStore(defaults: defaults)
        let profileID = "profile-a"
        let projectIDs = ["p-0", "p-1", "p-2"]

        appearanceStore.setCustomCharacterID("sun-wukong", style: .journey, profileID: profileID, projectID: "p-0")
        appearanceStore.setCustomCharacterID("zhu-bajie", style: .journey, profileID: profileID, projectID: "p-1")
        appearanceStore.setCustomCharacterID("white-bone-demon", style: .journey, profileID: profileID, projectID: "p-2")

        let excludedCharsForP0 = WorkspaceProjectChipIconExclusions.unavailableCharacterIDs(
            for: "p-0",
            allProjectIDs: projectIDs,
            style: .journey,
            profileID: profileID,
            appearanceStore: appearanceStore
        )
        XCTAssertEqual(excludedCharsForP0, ["zhu-bajie", "white-bone-demon"])
        XCTAssertFalse(excludedCharsForP0.contains("sun-wukong"))

        appearanceStore.setCustomEmoji("🚀", profileID: profileID, projectID: "p-0")
        appearanceStore.setCustomEmoji("🔥", profileID: profileID, projectID: "p-1")
        appearanceStore.setCustomEmoji("🌟", profileID: profileID, projectID: "p-2")

        let excludedEmojiForP0 = WorkspaceProjectChipIconExclusions.unavailableEmoji(
            for: "p-0",
            allProjectIDs: projectIDs,
            profileID: profileID,
            appearanceStore: appearanceStore
        )
        XCTAssertEqual(excludedEmojiForP0, ["🔥", "🌟"])
        XCTAssertFalse(excludedEmojiForP0.contains("🚀"))

        // 项目数量超过内置池容量时不再禁用任何选项，与原有语义一致。
        let overflowCharacterProjects = (0...(WorkspaceAppearanceStore.characters(for: .journey).count + 1))
            .map { "char-overflow-\($0)" }
        XCTAssertTrue(
            WorkspaceProjectChipIconExclusions.unavailableCharacterIDs(
                for: overflowCharacterProjects[0],
                allProjectIDs: overflowCharacterProjects,
                style: .journey,
                profileID: profileID,
                appearanceStore: appearanceStore
            ).isEmpty
        )
        let overflowEmojiProjects = (0...(WorkspaceAppearanceStore.builtInEmoji.count + 1))
            .map { "emoji-overflow-\($0)" }
        XCTAssertTrue(
            WorkspaceProjectChipIconExclusions.unavailableEmoji(
                for: overflowEmojiProjects[0],
                allProjectIDs: overflowEmojiProjects,
                profileID: profileID,
                appearanceStore: appearanceStore
            ).isEmpty
        )
    }

    func testWorkspaceStripChipChromePolicySelectsGlassContainerAndMaterialModes() {
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(isSelected: true), .fullGlass)
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(isSelected: false), .lightweightBackdrop)
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(selectionProgress: 0), .lightweightBackdrop)
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(selectionProgress: 0.0005), .lightweightBackdrop)
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(selectionProgress: 0.25), .fullGlass)
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(selectionProgress: 1.0), .fullGlass)

        XCTAssertTrue(
            WorkspaceStripChipChromePolicy.usesGlassEffectContainer(
                interfaceStyle: .glass,
                reduceTransparency: false,
                increasedContrast: false,
                supportsLiquidGlass: true
            ),
            "iOS 26+ 玻璃模式应使用 GlassEffectContainer 包裹顶栏胶囊"
        )
        XCTAssertFalse(
            WorkspaceStripChipChromePolicy.usesGlassEffectContainer(
                interfaceStyle: .classic,
                reduceTransparency: false,
                increasedContrast: false,
                supportsLiquidGlass: true
            )
        )
        XCTAssertFalse(
            WorkspaceStripChipChromePolicy.usesGlassEffectContainer(
                interfaceStyle: .glass,
                reduceTransparency: true,
                increasedContrast: false,
                supportsLiquidGlass: true
            )
        )
        XCTAssertFalse(
            WorkspaceStripChipChromePolicy.usesGlassEffectContainer(
                interfaceStyle: .glass,
                reduceTransparency: false,
                increasedContrast: true,
                supportsLiquidGlass: true
            )
        )
        XCTAssertFalse(
            WorkspaceStripChipChromePolicy.usesGlassEffectContainer(
                interfaceStyle: .glass,
                reduceTransparency: false,
                increasedContrast: false,
                supportsLiquidGlass: false
            )
        )
    }

    @MainActor
    func testRefreshOwnerCancelsPreviousSelectedPageEvenWhenAdjacentWhileRetainingInWindowPrefetch() async {
        let owner = WorkspaceSessionRefreshOwner()
        let hostScope = HostScope(profileID: "host-a", installationID: "inst-a", generation: 1)
        func makeKey(_ id: String, runtime: String = "codex") -> WorkspaceSessionPresentationKey {
            WorkspaceSessionPresentationKey(
                hostScope: hostScope,
                workspaceID: id,
                workspacePath: "/code/\(id)",
                runtimeProvider: runtime
            )
        }

        let keyPrev = makeKey("ws-1")      // 上一选中页（切到 ws-2 后仍位于 index - 1）
        let keyNext = makeKey("ws-2")      // 独立邻页预取（切到 ws-2 后成为新选中页，应保留并复用）
        let keyOut = makeKey("ws-0")       // 离开 [index-1, index+1] 窗口的旧邻页预取（应取消）
        let keyOtherRuntime = makeKey("ws-2", runtime: "claude") // 不同 runtime 的预取（应取消）

        var cancelledByID: [String: Bool] = [:]
        var executionCounts: [WorkspaceSessionPresentationKey: Int] = [:]
        let allStarted = expectation(description: "all four tasks started")
        allStarted.expectedFulfillmentCount = 4

        final class GateBox: @unchecked Sendable {
            var release = false
        }
        let gate = GateBox()

        func launch(
            key: WorkspaceSessionPresentationKey,
            kind: WorkspaceSessionRefreshOwner.RefreshKind,
            label: String
        ) -> Task<Void, Never> {
            Task { @MainActor in
                await owner.refresh(key: key, kind: kind, reuseInFlight: true) {
                    executionCounts[key, default: 0] += 1
                    allStarted.fulfill()
                    while !gate.release && !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    cancelledByID[label] = Task.isCancelled
                }
            }
        }

        let tPrev = launch(key: keyPrev, kind: .selectedPage, label: "prev-selected")
        let tNext = launch(key: keyNext, kind: .neighborPrefetch, label: "next-prefetch")
        let tOut = launch(key: keyOut, kind: .neighborPrefetch, label: "out-prefetch")
        let tOtherRuntime = launch(key: keyOtherRuntime, kind: .neighborPrefetch, label: "other-runtime-prefetch")
        await fulfillment(of: [allStarted], timeout: 2.0)

        // 从 ws-1 切到 ws-2：即使 ws-1 处于新选中页邻域 [index-1, index+1] 内，上一选中页刷新也必须被取消。
        let cancelledKeys = owner.cancelForSelectionChange(
            previousWorkspaceID: "ws-1",
            retainingPrefetchKeys: [keyNext, makeKey("ws-3")]
        )
        let cancelledSet = Set(cancelledKeys)
        XCTAssertTrue(cancelledSet.contains(keyPrev), "上一选中页刷新绝不可按邻域距离保留")
        XCTAssertTrue(cancelledSet.contains(keyOut), "离开窗口的旧邻页预取必须取消")
        XCTAssertTrue(cancelledSet.contains(keyOtherRuntime), "不同 runtime 的预取必须取消")
        XCTAssertFalse(cancelledSet.contains(keyNext), "新选中页命中的独立邻页预取应保留在途")

        await tPrev.value
        await tOut.value
        await tOtherRuntime.value
        XCTAssertEqual(cancelledByID["prev-selected"], true)
        XCTAssertEqual(cancelledByID["out-prefetch"], true)
        XCTAssertEqual(cancelledByID["other-runtime-prefetch"], true)

        // 新选中页 ws-2 发起非强刷同 key 请求：应复用在途预取而不重复启动，并升级为 .selectedPage。
        let reusedWaiter = Task { @MainActor in
            await owner.refresh(key: keyNext, kind: .selectedPage, reuseInFlight: true) {
                executionCounts[keyNext, default: 0] += 1
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(executionCounts[keyNext], 1, "同 key 非强刷必须复用在途任务，不得重复启动")

        // 随后用户再次从 ws-2 切走至 ws-3：已升级为 .selectedPage 的 ws-2 必须被取消（即使 ws-2 在 ws-3 邻域内）。
        let secondCancelled = owner.cancelForSelectionChange(
            previousWorkspaceID: "ws-2",
            retainingPrefetchKeys: [keyNext, makeKey("ws-3")]
        )
        XCTAssertEqual(secondCancelled, [keyNext], "升级为选中页后的任务在再次切页时必须被取消")
        gate.release = true
        await tNext.value
        await reusedWaiter.value
        XCTAssertEqual(cancelledByID["next-prefetch"], true)
    }

    @MainActor
    func testRefreshOwnerManualForceRestartReplacesInFlightAndDeactivateCancelsAll() async {
        let owner = WorkspaceSessionRefreshOwner()
        let hostScope = HostScope(profileID: "host-a", installationID: "inst-a", generation: 1)
        let key = WorkspaceSessionPresentationKey(
            hostScope: hostScope,
            workspaceID: "ws-1",
            workspacePath: "/code/ws-1",
            runtimeProvider: "codex"
        )
        let prefetchKey = WorkspaceSessionPresentationKey(
            hostScope: hostScope,
            workspaceID: "ws-2",
            workspacePath: "/code/ws-2",
            runtimeProvider: "codex"
        )

        let firstStarted = expectation(description: "first refresh started")
        var firstWasCancelled = false
        let firstTask = Task { @MainActor in
            await owner.refresh(key: key, kind: .selectedPage, reuseInFlight: true) {
                firstStarted.fulfill()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                firstWasCancelled = true
            }
        }
        await fulfillment(of: [firstStarted], timeout: 2.0)

        // 手动强刷（reuseInFlight: false, allowsCancelledWaiter: true）必须取消并替换在途任务。
        var secondExecuted = false
        await owner.refresh(
            key: key,
            kind: .selectedPage,
            reuseInFlight: false,
            allowsCancelledWaiter: true
        ) {
            secondExecuted = true
        }
        await firstTask.value
        XCTAssertTrue(firstWasCancelled, "手动强刷应取消同 key 旧任务")
        XCTAssertTrue(secondExecuted, "手动强刷应执行新请求")

        // 离开页面 deactivate() 必须彻底取消独立邻页预取。
        let prefetchStarted = expectation(description: "prefetch started")
        var prefetchCancelled = false
        let prefetchTask = Task { @MainActor in
            await owner.refresh(key: prefetchKey, kind: .neighborPrefetch, reuseInFlight: true) {
                prefetchStarted.fulfill()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                prefetchCancelled = true
            }
        }
        await fulfillment(of: [prefetchStarted], timeout: 2.0)
        owner.deactivate()
        await prefetchTask.value
        XCTAssertTrue(prefetchCancelled, "页面离开时邻页预取也必须彻底取消")
    }
}
