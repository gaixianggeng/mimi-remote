import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

final class CompactWorkspaceCanvasTests: XCTestCase {
    // MARK: - CompactSingleCanvasPolicy 纯规则

    func testCompactSingleCanvasPolicyGovernsStripAttentionScopeRowAndEmptyState() {
        XCTAssertTrue(
            CompactSingleCanvasPolicy.showsProjectStrip(
                isCompactSingleCanvas: true,
                hasNoConfiguredHost: false
            )
        )
        XCTAssertFalse(
            CompactSingleCanvasPolicy.showsProjectStrip(
                isCompactSingleCanvas: true,
                hasNoConfiguredHost: true
            )
        )

        XCTAssertTrue(
            CompactSingleCanvasPolicy.showsAllChipAttentionDot(
                mode: .workspace,
                hasCrossProjectAttention: true
            )
        )
        XCTAssertFalse(
            CompactSingleCanvasPolicy.showsAllChipAttentionDot(
                mode: .workspace,
                hasCrossProjectAttention: false
            )
        )
        XCTAssertFalse(
            CompactSingleCanvasPolicy.showsAllChipAttentionDot(
                mode: .all,
                hasCrossProjectAttention: true
            ),
            "已在「全部」画布时不再对「全部」胶囊重复显示跨项目提醒微点"
        )

        XCTAssertFalse(
            CompactSingleCanvasPolicy.showsDirectoryScopeRow(
                isCodexSingleRuntime: true,
                hasOpenAllSessionsAction: true,
                isCompactSingleCanvasEmbedded: true
            ),
            "紧凑单画布顶部已固定「全部」直达入口，单项目页隐藏两行目录作用域提示"
        )
        XCTAssertTrue(
            CompactSingleCanvasPolicy.showsDirectoryScopeRow(
                isCodexSingleRuntime: true,
                hasOpenAllSessionsAction: true,
                isCompactSingleCanvasEmbedded: false
            ),
            "宽屏 iPad 保持「仅显示当前目录 · 查看全部会话」入口"
        )
        XCTAssertFalse(
            CompactSingleCanvasPolicy.showsDirectoryScopeRow(
                isCodexSingleRuntime: false,
                hasOpenAllSessionsAction: true,
                isCompactSingleCanvasEmbedded: false
            )
        )

        XCTAssertEqual(
            CompactSingleCanvasPolicy.unpairedEmptyStateContext(compactCanvasMode: .all),
            .sessions
        )
        XCTAssertEqual(
            CompactSingleCanvasPolicy.unpairedEmptyStateContext(compactCanvasMode: .workspace),
            .workspaces
        )
        XCTAssertEqual(
            CompactSingleCanvasPolicy.unpairedEmptyStateContext(compactCanvasMode: nil),
            .workspaces
        )

        let allActive = CompactSingleCanvasPolicy.layerState(mode: .all, hasAllSessionsOverlay: true)
        XCTAssertEqual(
            allActive,
            .init(
                isAllLayerVisible: true,
                isAllLayerFrozen: false,
                isProjectLayerVisible: false,
                isProjectLayerFrozen: true
            )
        )
        let workspaceActive = CompactSingleCanvasPolicy.layerState(mode: .workspace, hasAllSessionsOverlay: true)
        XCTAssertEqual(
            workspaceActive,
            .init(
                isAllLayerVisible: false,
                isAllLayerFrozen: true,
                isProjectLayerVisible: true,
                isProjectLayerFrozen: false
            )
        )
        let missingOverlayFallback = CompactSingleCanvasPolicy.layerState(mode: .all, hasAllSessionsOverlay: false)
        XCTAssertTrue(missingOverlayFallback.isProjectLayerVisible)
        XCTAssertFalse(missingOverlayFallback.isAllLayerVisible)

        let globalSearchFromWorkspace = CompactSingleCanvasPolicy.layerState(
            mode: .workspace,
            hasAllSessionsOverlay: true,
            isSessionSearchActive: true
        )
        XCTAssertEqual(
            globalSearchFromWorkspace,
            .init(
                isAllLayerVisible: true,
                isAllLayerFrozen: false,
                isProjectLayerVisible: false,
                isProjectLayerFrozen: true,
                overridesAllOverlayFilters: true
            ),
            "在项目页激活极简全局搜索时应切显第 0 页全库层并临时忽略单库筛选"
        )

        let peekingAllFromProject = CompactSingleCanvasPolicy.layerState(
            mode: .workspace,
            hasAllSessionsOverlay: true,
            isSessionSearchActive: false,
            isAllPagePeeking: true
        )
        XCTAssertEqual(
            peekingAllFromProject,
            .init(
                isAllLayerVisible: false,
                isAllLayerFrozen: false,
                isProjectLayerVisible: true,
                isProjectLayerFrozen: false,
                overridesAllOverlayFilters: false
            ),
            "从项目 1 向右拖入第 0 页首帧应提前解冻全库层，避免拖出旧快照"
        )

        XCTAssertTrue(CompactSingleCanvasPolicy.isAllPageID(CompactSingleCanvasPolicy.allPageID))
        XCTAssertNil(CompactSingleCanvasPolicy.projectID(fromPagerSelection: CompactSingleCanvasPolicy.allPageID))
        XCTAssertNil(CompactSingleCanvasPolicy.projectID(fromPagerSelection: CompactSingleCanvasPolicy.emptyWorkspacePageID))
        XCTAssertEqual(CompactSingleCanvasPolicy.projectID(fromPagerSelection: "proj-0"), "proj-0")
        XCTAssertEqual(CompactSingleCanvasPolicy.pageIndex(forProjectIndex: 0, includesAllPage: true), 1)
        XCTAssertEqual(CompactSingleCanvasPolicy.pageIndex(forProjectIndex: 0, includesAllPage: false), 0)
        XCTAssertEqual(CompactSingleCanvasPolicy.totalPageCount(projectCount: 3, includesAllPage: true), 4)
        XCTAssertEqual(
            CompactSingleCanvasPolicy.totalPageCount(
                projectCount: 0,
                includesAllPage: true,
                includesEmptyWorkspaceFallbackPage: true
            ),
            2
        )
        XCTAssertFalse(
            CompactSingleCanvasPolicy.showsAllChipAttentionDot(
                mode: .workspace,
                hasCrossProjectAttention: true,
                isGlobalSearchOverrideActive: true
            ),
            "项目页激活全局搜索且已切显第 0 页时不再重复显示「全部」红点"
        )
    }

    func testWorkspaceRuntimePopoverPickerDisambiguatesAllAssistantsInCompactSingleCanvas() {
        XCTAssertEqual(
            WorkspaceRuntimePopoverPicker.triggerTitle(for: .all, isCompactSingleCanvasEmbedded: true),
            L10n.text("ui.workspace_runtime_all_assistants")
        )
        XCTAssertEqual(
            WorkspaceRuntimePopoverPicker.triggerTitle(for: .all, isCompactSingleCanvasEmbedded: false),
            L10n.text("ui.workspace_runtime_all")
        )
        XCTAssertEqual(
            WorkspaceRuntimePopoverPicker.triggerTitle(for: .single(.codex), isCompactSingleCanvasEmbedded: true),
            WorkspaceSessionRuntimeChoice.codex.listTitle
        )
        XCTAssertNotEqual(
            WorkspaceRuntimePopoverPicker.allOptionTitle(isCompactSingleCanvasEmbedded: true),
            L10n.text("ui.workspace_runtime_all"),
            "紧凑单画布内「全部助手」必须与顶部固定「全部」区分文案，消除上下重名"
        )
    }

    @MainActor
    func testCompactPageZeroTransitionSlotsAndDockAttentionPolicy() {
        XCTAssertTrue(
            CompactDockMeAttentionPolicy.showsWarningDot(
                hasNoConfiguredHost: false,
                connectionStatus: .connected("mac"),
                isEstablishingConnection: false,
                isNetworkUnavailable: false,
                hasConnectionTermination: false,
                requiresRePairing: false,
                isMissingTailcatEndpoint: true
            ),
            "Tailcat 缺少 endpoint 且非连接建立中时，我的圆钮应与发送断线判定一致亮警告微点"
        )
        XCTAssertFalse(
            CompactDockMeAttentionPolicy.showsWarningDot(
                hasNoConfiguredHost: false,
                connectionStatus: .connected("mac"),
                isEstablishingConnection: true,
                isNetworkUnavailable: false,
                hasConnectionTermination: false,
                requiresRePairing: false,
                isMissingTailcatEndpoint: true
            ),
            "连接建立预热窗口内不因暂缺 Tailcat endpoint 提前误报警告微点"
        )

        // 第 0 页「全部」与项目 1..N 共享同一套 1:1 槽位空间，且项目间横滑不翻转 isPeeking。
        let transition = WorkspacePagerTransitionState()
        let allSlot = transition.slot(for: 0)
        let proj0Slot = transition.slot(for: 1)
        let proj1Slot = transition.slot(for: 2)

        transition.update(pagePosition: 0.0)
        XCTAssertEqual(allSlot.selectionProgress ?? -1, 1.0, accuracy: 0.001)
        XCTAssertEqual(proj0Slot.selectionProgress ?? -1, 0.0, accuracy: 0.001)
        XCTAssertTrue(transition.allPageVisibilitySlot.isPeeking)

        transition.update(pagePosition: 0.5)
        XCTAssertEqual(allSlot.selectionProgress ?? -1, 0.5, accuracy: 0.001)
        XCTAssertEqual(proj0Slot.selectionProgress ?? -1, 0.5, accuracy: 0.001)
        XCTAssertEqual(proj1Slot.selectionProgress ?? -1, 0.0, accuracy: 0.001)
        XCTAssertTrue(transition.allPageVisibilitySlot.isPeeking)

        transition.update(pagePosition: 1.0)
        XCTAssertEqual(allSlot.selectionProgress ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(proj0Slot.selectionProgress ?? -1, 1.0, accuracy: 0.001)
        XCTAssertFalse(transition.allPageVisibilitySlot.isPeeking)

        transition.update(pagePosition: 1.5)
        XCTAssertEqual(allSlot.selectionProgress ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(proj0Slot.selectionProgress ?? -1, 0.5, accuracy: 0.001)
        XCTAssertEqual(proj1Slot.selectionProgress ?? -1, 0.5, accuracy: 0.001)
        XCTAssertFalse(transition.allPageVisibilitySlot.isPeeking)

        // 哨兵页 ID 绝不污染浏览选择盒。
        var browseState = WorkspaceBrowseSelectionState()
        browseState.record("proj-0")
        browseState.record(CompactSingleCanvasPolicy.allPageID)
        browseState.record(CompactSingleCanvasPolicy.emptyWorkspacePageID)
        XCTAssertEqual(browseState.workspaceID, "proj-0")
    }

    // MARK: - 少项目露短名 & 1:1 跟手过渡不跳宽

    func testCompactFewProjectRestingNameDisclosureBalancesFewAndManyProjects() {
        // 1 个项目在 iPhone 紧凑条（有效视口 230pt）：「全部」态未选中时仍露出短名，不退化成无名圆点。
        XCTAssertEqual(
            WorkspaceStripLayout.restingNameDisclosure(
                viewportWidth: 230,
                projectCount: 1,
                allowsCompactFewProjectDisclosure: true
            ),
            1,
            accuracy: 0.0001
        )

        // 2 个项目在 iPhone 393pt（有效视口 230pt）：宽度富余，允许非选中相邻项目露出短名。
        let twoProjectPhone = WorkspaceStripLayout.restingNameDisclosure(
            viewportWidth: 230,
            projectCount: 2,
            allowsCompactFewProjectDisclosure: true
        )
        XCTAssertGreaterThan(twoProjectPhone, 0.7)
        XCTAssertLessThan(twoProjectPhone, 1.0)

        // 结合 compactNameWidthLimit 后，选中胶囊 + 间距 + 露出短名的相邻胶囊总宽不超过视口，零挤出。
        let limit = WorkspaceStripLayout.compactNameWidthLimit(
            projectCount: 2,
            viewportWidth: 230,
            contentWidth: 361,
            restingNameDisclosure: twoProjectPhone
        )
        XCTAssertNotNil(limit)
        if let limit {
            let selectedChipWidth = WorkspaceStripLayout.chipHeight + 8 + limit
            let restingNeighborWidth = WorkspaceStripLayout.chipHeight + WorkspaceStripLayout.restingNameWidth * twoProjectPhone
            let totalWidth = selectedChipWidth + WorkspaceStripLayout.chipSpacing + restingNeighborWidth
            XCTAssertLessThanOrEqual(totalWidth, 230.01)
        }

        // 极窄分屏（170pt）：宽度不足时退回头像圆，避免 1 字残截断。
        XCTAssertEqual(
            WorkspaceStripLayout.restingNameDisclosure(
                viewportWidth: 170,
                projectCount: 2,
                allowsCompactFewProjectDisclosure: true
            ),
            0
        )

        // 3 个项目在 iPhone 393pt（230pt）空间不足自动收成头像圆，在 iPad 紧凑分屏（340pt）则露出短名。
        XCTAssertEqual(
            WorkspaceStripLayout.restingNameDisclosure(
                viewportWidth: 230,
                projectCount: 3,
                allowsCompactFewProjectDisclosure: true
            ),
            0
        )
        XCTAssertGreaterThan(
            WorkspaceStripLayout.restingNameDisclosure(
                viewportWidth: 340,
                projectCount: 3,
                allowsCompactFewProjectDisclosure: true
            ),
            0.75
        )

        // 超过 3 个项目（4 / 8 个）在紧凑宽度下按现版自动收成头像圆。
        XCTAssertEqual(
            WorkspaceStripLayout.restingNameDisclosure(
                viewportWidth: 580,
                projectCount: 4,
                allowsCompactFewProjectDisclosure: true
            ),
            0
        )
        XCTAssertEqual(
            WorkspaceStripLayout.restingNameDisclosure(
                viewportWidth: 580,
                projectCount: 8,
                allowsCompactFewProjectDisclosure: true
            ),
            0
        )

        // 紧凑单画布即使在 744pt iPad 竖屏宽度下也不把单项目 Runtime 筛选器挤进顶部项目条。
        XCTAssertFalse(
            WorkspaceStripLayout.usesInlineRuntimePicker(
                viewportWidth: 744,
                hasBottomTabBar: false,
                isCompactSingleCanvas: true
            )
        )
        XCTAssertTrue(
            WorkspaceStripLayout.usesInlineRuntimePicker(
                viewportWidth: 744,
                hasBottomTabBar: false,
                isCompactSingleCanvas: false
            )
        )
    }

    func testResolvedNameWidthAvoidsShortNameTruncationAndInterpolatesSmoothly() {
        let disclosure: CGFloat = 0.78
        // 预算约 49.9pt 时，本身仅 32pt 的短项目名不再被二次按比例截断。
        let shortResting = WorkspaceProjectChipPresentation.resolvedNameWidth(
            measuredNameWidth: 32,
            restingNameDisclosure: disclosure,
            selectionProgress: 0
        )
        XCTAssertEqual(shortResting ?? -1, 32, accuracy: 0.001)

        // 长项目名在横滑期间单调平滑展开，无跳宽。
        let start = WorkspaceProjectChipPresentation.resolvedNameWidth(
            measuredNameWidth: 100,
            restingNameDisclosure: disclosure,
            selectionProgress: 0
        ) ?? -1
        let mid = WorkspaceProjectChipPresentation.resolvedNameWidth(
            measuredNameWidth: 100,
            restingNameDisclosure: disclosure,
            selectionProgress: 0.5
        ) ?? -1
        let end = WorkspaceProjectChipPresentation.resolvedNameWidth(
            measuredNameWidth: 100,
            restingNameDisclosure: disclosure,
            selectionProgress: 1
        ) ?? -1
        XCTAssertEqual(start, WorkspaceStripLayout.restingNameWidth * disclosure, accuracy: 0.001)
        XCTAssertGreaterThan(mid, start)
        XCTAssertLessThan(mid, end)
        XCTAssertEqual(end, 100, accuracy: 0.001)
    }

    // MARK: - 紧凑单画布真实视图：固定「全部」+ 保活全库层 + 隐藏目录作用域行

    @MainActor
    func testCompactSingleCanvasAllChipAndProjectSwitchKeepOverlayAlive() async throws {
        let enabledRuntimesKey = WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey
        let previousEnabledRuntimes = UserDefaults.standard.string(forKey: enabledRuntimesKey)
        UserDefaults.standard.set(WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue, forKey: enabledRuntimesKey)
        defer {
            if let previousEnabledRuntimes {
                UserDefaults.standard.set(previousEnabledRuntimes, forKey: enabledRuntimesKey)
            } else {
                UserDefaults.standard.removeObject(forKey: enabledRuntimesKey)
            }
        }

        let (appStore, sessionStore, _) = makePairedStores(projectCount: 2, openedWorkspaces: true)
        try await sessionStore.refreshWorkspaceCatalog()
        await sessionStore.refreshAppServerModelOptions()

        final class KeepAliveProbe: ObservableObject {
            @Published var mode: CompactCanvasMode = .all
            @Published var hasCrossProjectAttention = false
            @Published var visibleSessionID: SessionID? = nil
            var overlayMountCount = 0
            var overlayTapCount = 0
            var latestOverlayCovered: Bool?
            var latestOverlayEmbedded: Bool?
            var overlayTokenHistory: [UUID] = []
        }

        struct KeepAliveOverlayStub: View {
            @Environment(\.sessionListRenderCovered) private var covered
            @Environment(\.compactSingleCanvasEmbedded) private var embedded
            @State private var instanceToken = UUID()
            let probe: KeepAliveProbe

            var body: some View {
                VStack {
                    Button("All Sessions Overlay") {
                        probe.overlayTapCount += 1
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("test.compactAllOverlay")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear {
                    probe.overlayMountCount += 1
                    probe.overlayTokenHistory.append(instanceToken)
                    probe.latestOverlayCovered = covered
                    probe.latestOverlayEmbedded = embedded
                }
                .onChange(of: covered) { _, nextCovered in
                    probe.latestOverlayCovered = nextCovered
                }
            }
        }

        struct CompactCanvasHost: View {
            @ObservedObject var probe: KeepAliveProbe
            let bridge: CompactSingleCanvasBridge
            @State private var browseScope: WorkspaceSessionBrowseScope = .all
            @State private var browseSelection = WorkspaceBrowseSelectionBox()

            var body: some View {
                WorkspaceWorkbenchRootView(
                    usesCompactNavigation: true,
                    bottomContentMargin: 24,
                    onConnectComputer: {},
                    onOpenSession: { _ in },
                    browseScope: $browseScope,
                    preferredRuntime: .codex,
                    browseSelection: browseSelection,
                    compactCanvasMode: $probe.mode,
                    hasCrossProjectAttention: probe.hasCrossProjectAttention,
                    compactAllSessionsOverlay: {
                        AnyView(KeepAliveOverlayStub(probe: probe))
                    }
                )
                .environment(
                    \.workspaceSessionRowsCovered,
                    CompactSingleCanvasPolicy.isOuterCanvasCovered(
                        usesCompactNavigation: true,
                        visibleSessionID: probe.visibleSessionID
                    )
                )
                .environment(\.compactSingleCanvasBridge, bridge)
                .environment(\.workbenchHasCompactTabBar, true)
                .environment(\.workbenchHasBottomTabBar, false)
                .environment(\.compactWorkspaceWidth, 390)
                .environment(\.workspaceOpenAllSessions, {})
            }
        }

        let probe = KeepAliveProbe()
        let bridge = CompactSingleCanvasBridge()
        let themeStore = ThemeStore(defaults: UserDefaults(suiteName: "CompactCanvasHost.\(UUID().uuidString)")!)
        let appearanceStore = WorkspaceAppearanceStore(defaults: UserDefaults(suiteName: "CompactCanvasAppearance.\(UUID().uuidString)")!)
        let rootView = CompactCanvasHost(probe: probe, bridge: bridge)
            .environmentObject(appStore)
            .environmentObject(sessionStore)
            .environmentObject(themeStore)
            .environmentObject(appearanceStore)

        let testWindow = makePhoneWindow(rootView: rootView)
        defer { testWindow.tearDown() }

        // 1. 初始处于「全部」态：固定「全部」胶囊选中，全库层可见且未冻结，项目胶囊未选中。
        let initialReady = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            guard let allChip = self.findAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window),
                  let proj0 = self.findAccessibilityElement(identifier: "workspace.card.proj-0", in: testWindow.window),
                  self.findAccessibilityElement(identifier: "test.compactAllOverlay", in: testWindow.window) != nil else {
                return false
            }
            return allChip.accessibilityTraits.contains(.selected)
                && !proj0.accessibilityTraits.contains(.selected)
                && probe.latestOverlayCovered == false
                && probe.latestOverlayEmbedded == true
        }
        XCTAssertTrue(initialReady, "紧凑单画布在「全部」态应展示固定全部胶囊并挂载全库保活层")
        XCTAssertEqual(probe.overlayMountCount, 1)
        XCTAssertTrue(activateAccessibilityElement(identifier: "test.compactAllOverlay", in: testWindow.window))
        XCTAssertEqual(probe.overlayTapCount, 1, "「全部」态下全库层按钮应可正常响应交互")

        // 2. 点击项目 0（即便 selectedWorkspaceID 已默认落到 proj-0）：必须切入 `.workspace` 并冻结全库层。
        XCTAssertTrue(activateAccessibilityElement(identifier: "workspace.card.proj-0", in: testWindow.window))
        let switchedToWorkspace = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            guard probe.mode == .workspace,
                  let allChip = self.findAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window),
                  let proj0 = self.findAccessibilityElement(identifier: "workspace.card.proj-0", in: testWindow.window) else {
                return false
            }
            return !allChip.accessibilityTraits.contains(.selected)
                && proj0.accessibilityTraits.contains(.selected)
                && probe.latestOverlayCovered == true
                && self.findAccessibilityElement(identifier: "test.compactAllOverlay", in: testWindow.window) == nil
        }
        XCTAssertTrue(switchedToWorkspace, "点击项目胶囊应同步切入 .workspace 并隐藏/冻结全库层")
        XCTAssertEqual(bridge.activeWorkspaceID, "proj-0", "切到项目画布应同步 activeWorkspaceID 到桥接盒供底部搜索占位符使用")
        XCTAssertNil(
            findAccessibilityElement(identifier: "workspace.viewAllSessions", in: testWindow.window),
            "紧凑单画布单项目页应隐藏旧版「查看全部会话」作用域行"
        )
        XCTAssertNil(
            findAccessibilityElement(identifier: "workspace.currentDirectorySessions", in: testWindow.window),
            "紧凑单画布单项目页应隐藏旧版「仅显示当前目录」提示行"
        )
        XCTAssertNil(
            findAccessibilityElement(identifier: "workspace.sessions.newSession", in: testWindow.window),
            "方案 B 紧凑单画布单项目页应隐藏旧右下角浮起新建按钮，避免与底部三段浮栏重复"
        )

        // 2b. 实机截图 Bug #1 & #2 防回归：顶部项目条不得遮挡下方助手筛选行，且 `.all` 显示为「全部助手」。
        let runtimePickerReady = await waitUntil(timeout: .seconds(3)) {
            testWindow.layout()
            guard let picker = self.findAccessibilityElement(identifier: "workspace.sessions.runtimePicker", in: testWindow.window),
                  !picker.accessibilityFrame.isEmpty else {
                return false
            }
            return picker.accessibilityValue == L10n.text("ui.workspace_runtime_all_assistants")
        }
        XCTAssertTrue(runtimePickerReady, "紧凑单画布单项目页的助手筛选行应显示「全部助手」避免与顶条「全部」重名")
        if let allChip = findAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window),
           let picker = findAccessibilityElement(identifier: "workspace.sessions.runtimePicker", in: testWindow.window) {
            let stripFrame = testWindow.window.convert(allChip.accessibilityFrame, from: testWindow.window.screen.coordinateSpace)
            let pickerFrame = testWindow.window.convert(picker.accessibilityFrame, from: testWindow.window.screen.coordinateSpace)
            XCTAssertGreaterThanOrEqual(
                pickerFrame.minY,
                stripFrame.maxY - 1,
                "助手筛选行顶部（\(pickerFrame.minY)）不得被顶部项目条（\(stripFrame.maxY)）遮挡裁切"
            )
            XCTAssertGreaterThanOrEqual(pickerFrame.height, 44, "助手筛选行命中区高度应完整可见")
        }

        // 3. 在单项目态开启跨项目待处理提醒：「全部」胶囊外显待处理语义。
        probe.hasCrossProjectAttention = true
        let attentionVisible = await waitUntil(timeout: .seconds(3)) {
            testWindow.layout()
            let allChip = self.findAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window)
            return allChip?.accessibilityValue == L10n.text("ui.needs_you")
        }
        XCTAssertTrue(attentionVisible, "停留在项目态且存在跨项目待处理会话时，「全部」胶囊应展示待处理语义")

        // 4. 点回「全部」胶囊：全库层恢复可见且未重建（mountCount 与 instanceToken 均保持唯一）。
        XCTAssertTrue(activateAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window))
        let returnedToAll = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            guard probe.mode == .all,
                  let allChip = self.findAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window) else {
                return false
            }
            return allChip.accessibilityTraits.contains(.selected)
                && probe.latestOverlayCovered == false
                && self.findAccessibilityElement(identifier: "test.compactAllOverlay", in: testWindow.window) != nil
        }
        XCTAssertTrue(returnedToAll, "点回「全部」应恢复独立保活全库层")
        XCTAssertEqual(probe.overlayMountCount, 1, "切回「全部」不得销毁重建全库层")
        XCTAssertEqual(probe.overlayTokenHistory.count, 1)

        // 5. 详情页压盖整块画布时，第 0 页「全部」列表才应进入冻结态；退回后恢复活跃。
        probe.visibleSessionID = "session-detail-1"
        let frozenByDetail = await waitUntil(timeout: .seconds(3)) {
            testWindow.layout()
            return probe.latestOverlayCovered == true
        }
        XCTAssertTrue(frozenByDetail, "压入会话详情时应冻结第 0 页全库层")

        probe.visibleSessionID = nil
        let unfrozenAfterDetailPop = await waitUntil(timeout: .seconds(3)) {
            testWindow.layout()
            return probe.latestOverlayCovered == false
        }
        XCTAssertTrue(unfrozenAfterDetailPop, "返回「全部」根画布时应立即解除全库层冻结")
    }

    @MainActor
    func testCompactSingleCanvasLiveCrossProjectAttentionDotUpdatesOnWorkspaceSwitch() async throws {
        let (appStore, sessionStore, _) = makePairedStores(
            projectCount: 2,
            openedWorkspaces: true,
            firstProjectStatus: .failed
        )
        try await sessionStore.refreshWorkspaceCatalog()
        await sessionStore.refreshSessions(forProjectID: "proj-0", showLoading: false)

        final class ModeBox: ObservableObject {
            @Published var mode: CompactCanvasMode = .workspace
        }

        struct LiveAttentionHost: View {
            @ObservedObject var modeBox: ModeBox
            let bridge: CompactSingleCanvasBridge
            @State private var browseScope: WorkspaceSessionBrowseScope = .all
            @State private var browseSelection = WorkspaceBrowseSelectionBox()

            var body: some View {
                WorkspaceWorkbenchRootView(
                    usesCompactNavigation: true,
                    bottomContentMargin: 24,
                    onConnectComputer: {},
                    onOpenSession: { _ in },
                    browseScope: $browseScope,
                    preferredRuntime: .codex,
                    browseSelection: browseSelection,
                    compactCanvasMode: $modeBox.mode,
                    compactAllSessionsOverlay: { AnyView(Color.clear) }
                )
                .environment(\.compactSingleCanvasBridge, bridge)
                .environment(\.workbenchHasCompactTabBar, true)
                .environment(\.workbenchHasBottomTabBar, false)
                .environment(\.compactWorkspaceWidth, 390)
                .environment(\.workspaceOpenAllSessions, {})
            }
        }

        let modeBox = ModeBox()
        let bridge = CompactSingleCanvasBridge()
        let themeStore = ThemeStore(defaults: UserDefaults(suiteName: "LiveAttention.\(UUID().uuidString)")!)
        let appearanceStore = WorkspaceAppearanceStore(defaults: UserDefaults(suiteName: "LiveAttentionAppear.\(UUID().uuidString)")!)
        let rootView = LiveAttentionHost(modeBox: modeBox, bridge: bridge)
            .environmentObject(appStore)
            .environmentObject(sessionStore)
            .environmentObject(themeStore)
            .environmentObject(appearanceStore)

        let testWindow = makePhoneWindow(rootView: rootView)
        defer { testWindow.tearDown() }

        // 停在 proj-0（待处理会话就在当前项目）：「全部」胶囊不亮红点。
        let onProj0WithoutDot = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            guard let allChip = self.findAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window),
                  let proj0 = self.findAccessibilityElement(identifier: "workspace.card.proj-0", in: testWindow.window) else {
                return false
            }
            return proj0.accessibilityTraits.contains(.selected)
                && (allChip.accessibilityValue ?? "").isEmpty
        }
        XCTAssertTrue(onProj0WithoutDot, "待处理会话在当前项目 proj-0 时，「全部」胶囊不应亮跨项目红点")

        // 切到 proj-1（外层父状态未变更）：「全部」胶囊应实时亮起跨项目待处理红点。
        XCTAssertTrue(activateAccessibilityElement(identifier: "workspace.card.proj-1", in: testWindow.window))
        let onProj1WithDot = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            guard let allChip = self.findAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window),
                  let proj1 = self.findAccessibilityElement(identifier: "workspace.card.proj-1", in: testWindow.window) else {
                return false
            }
            return proj1.accessibilityTraits.contains(.selected)
                && allChip.accessibilityValue == L10n.text("ui.needs_you")
        }
        XCTAssertTrue(onProj1WithDot, "切到 proj-1 后，「全部」胶囊应立即感知 proj-0 的待处理会话并亮起红点")

        // 切回 proj-0：红点立即熄灭。
        XCTAssertTrue(activateAccessibilityElement(identifier: "workspace.card.proj-0", in: testWindow.window))
        let backOnProj0NoDot = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            guard let allChip = self.findAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window),
                  let proj0 = self.findAccessibilityElement(identifier: "workspace.card.proj-0", in: testWindow.window) else {
                return false
            }
            return proj0.accessibilityTraits.contains(.selected)
                && (allChip.accessibilityValue ?? "").isEmpty
        }
        XCTAssertTrue(backOnProj0NoDot, "切回 proj-0 后跨项目待处理红点应立即熄灭")
    }

    // MARK: - 无电脑 / 忘记最后一台电脑兜底空态

    @MainActor
    func testCompactSingleCanvasUnpairedHostHidesStripAndShowsEmptyStateWithoutNetworkCalls() async throws {
        let suite = "CompactCanvasUnpaired.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false
        )
        XCTAssertTrue(appStore.hasNoConfiguredHost)

        var projectsRequestCount = 0
        let client = MockSessionStoreClient(
            projects: [],
            sessions: [],
            projectsHandler: {
                projectsRequestCount += 1
                return []
            }
        )
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
            clientFactory: { client }
        )
        let themeStore = ThemeStore(defaults: defaults)
        let appearanceStore = WorkspaceAppearanceStore(defaults: defaults)

        var connectTapCount = 0
        let rootView = WorkspaceRootView(
            browseScope: .constant(.single(.codex)),
            onStartSession: { _, _ in },
            onConnectComputer: { connectTapCount += 1 },
            embedsNavigationStack: false,
            appearanceStore: appearanceStore,
            bottomContentMargin: 24,
            compactCanvasMode: .constant(.all),
            compactAllSessionsOverlay: { AnyView(Text("Should Not Render While Unpaired")) }
        )
        .environmentObject(appStore)
        .environmentObject(sessionStore)
        .environmentObject(themeStore)
        .environment(\.workbenchHasCompactTabBar, true)
        .environment(\.workbenchHasBottomTabBar, false)

        let testWindow = makePhoneWindow(rootView: rootView)
        defer { testWindow.tearDown() }

        let connectID = UnpairedHostEmptyStateContext.sessions.connectActionAccessibilityIdentifier
        let emptyStateReady = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            return self.findAccessibilityElement(identifier: connectID, in: testWindow.window) != nil
        }
        XCTAssertTrue(emptyStateReady, "无已配对电脑时紧凑单画布必须展示 UnpairedHostEmptyStateView")
        XCTAssertNil(
            findAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window),
            "无已配对电脑时必须隐藏项目条"
        )
        XCTAssertNil(
            findAccessibilityElement(identifier: "workspace.toolbar.openDirectory", in: testWindow.window),
            "无已配对电脑时必须隐藏打开目录按钮"
        )
        XCTAssertTrue(activateAccessibilityElement(identifier: connectID, in: testWindow.window))
        XCTAssertEqual(connectTapCount, 1)
        XCTAssertEqual(projectsRequestCount, 0)
        XCTAssertTrue(client.requestedWorkspaceIDs.isEmpty)
    }

    // MARK: - 已配对但无已打开目录时的空态链保留

    @MainActor
    func testCompactSingleCanvasPreservesEmptyWorkspaceChainWhenPairedWithoutOpenedProjects() async throws {
        let (appStore, sessionStore, _) = makePairedStores(projectCount: 0, openedWorkspaces: false)
        let themeStore = ThemeStore(defaults: UserDefaults(suiteName: "CompactCanvasEmptyChain.\(UUID().uuidString)")!)
        let appearanceStore = WorkspaceAppearanceStore(defaults: UserDefaults(suiteName: "CompactCanvasEmptyChainApp.\(UUID().uuidString)")!)

        let rootView = WorkspaceRootView(
            browseScope: .constant(.single(.codex)),
            onStartSession: { _, _ in },
            onConnectComputer: {},
            embedsNavigationStack: false,
            appearanceStore: appearanceStore,
            bottomContentMargin: 24,
            compactCanvasMode: .constant(.workspace),
            compactAllSessionsOverlay: { AnyView(Color.clear) }
        )
        .environmentObject(appStore)
        .environmentObject(sessionStore)
        .environmentObject(themeStore)
        .environment(\.workbenchHasCompactTabBar, true)
        .environment(\.workbenchHasBottomTabBar, false)

        let testWindow = makePhoneWindow(rootView: rootView)
        defer { testWindow.tearDown() }

        let emptyReady = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            return self.findAccessibilityElement(identifier: "workspace.suggestions.browse", in: testWindow.window) != nil
                && self.findAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window) != nil
        }
        XCTAssertTrue(emptyReady, "已配对但无已打开目录时应保留顶部项目条与打开目录空态链")
    }

    // MARK: - 方案 B 统一搜索通道与旧顶部搜索/FAB 移除

    @MainActor
    func testCompactSingleCanvasPlanBHidesLegacySessionChromeAndSupportsUnifiedWorkspaceSearch() async throws {
        let (appStore, sessionStore, _) = makePairedStores(
            projectCount: 2,
            openedWorkspaces: true,
            includeCrossProjectSession: true
        )
        appStore.connectionStatus = .connected("Connected")
        try await sessionStore.refreshWorkspaceCatalog()
        await sessionStore.refreshAppServerModelOptions()
        // 先完成全库首屏请求，让下面的断言只等待画布渲染和搜索状态切换。
        await sessionStore.refreshSessionLibraryIndexIfStale()
        XCTAssertTrue(sessionStore.settledInitialSessionLibraryProfileIDs.contains(appStore.activeHostScope.profileID))

        final class SearchHostModel: ObservableObject {
            @Published var mode: CompactCanvasMode = .all
        }

        struct SearchHost: View {
            @ObservedObject var model: SearchHostModel
            let bridge: CompactSingleCanvasBridge
            @State private var browseScope: WorkspaceSessionBrowseScope = .all
            @State private var browseSelection = WorkspaceBrowseSelectionBox()

            var body: some View {
                WorkspaceWorkbenchRootView(
                    usesCompactNavigation: true,
                    bottomContentMargin: 24,
                    onConnectComputer: {},
                    onOpenSession: { _ in },
                    browseScope: $browseScope,
                    preferredRuntime: .codex,
                    browseSelection: browseSelection,
                    compactCanvasMode: $model.mode,
                    hasCrossProjectAttention: false,
                    compactAllSessionsOverlay: {
                        AnyView(
                            SessionListView(
                                isPhone: true,
                                usesCompactNavigation: true,
                                bottomContentMargin: 24
                            )
                        )
                    }
                )
                .environment(\.compactSingleCanvasBridge, bridge)
                .environment(\.workbenchHasCompactTabBar, true)
                .environment(\.workbenchHasBottomTabBar, false)
                .environment(\.compactWorkspaceWidth, 390)
            }
        }

        let model = SearchHostModel()
        let bridge = CompactSingleCanvasBridge()
        let themeStore = ThemeStore(defaults: UserDefaults(suiteName: "CompactPlanBSearch.\(UUID().uuidString)")!)
        let appearanceStore = WorkspaceAppearanceStore(defaults: UserDefaults(suiteName: "CompactPlanBSearchApp.\(UUID().uuidString)")!)
        let rootView = SearchHost(model: model, bridge: bridge)
            .environmentObject(appStore)
            .environmentObject(sessionStore)
            .environmentObject(themeStore)
            .environmentObject(appearanceStore)

        let testWindow = makePhoneWindow(rootView: rootView)
        defer { testWindow.tearDown() }

        // 1. 「全部」态下旧顶部搜索栏、筛选按钮与旧右下角 FAB 必须彻底隐藏，会话行正常展示。
        let allModeReady = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            return self.findAccessibilityElement(identifier: "sessions.row.sess-0", in: testWindow.window) != nil
        }
        XCTAssertTrue(allModeReady)
        XCTAssertNil(findAccessibilityElement(identifier: "sessions.search", in: testWindow.window), "方案 B 全库页不应再渲染旧顶部搜索框")
        XCTAssertNil(findAccessibilityElement(identifier: "sessions.filter", in: testWindow.window), "方案 B 全库页不应再渲染旧顶部筛选按钮")
        XCTAssertNil(findAccessibilityElement(identifier: "sessions.newSession", in: testWindow.window), "方案 B 全库页不应再渲染旧右下角浮起新建按钮")

        // 1b. 桥接盒写入状态筛选后，全库层同步生效、展示无匹配空态与清除 chip，点清除回写桥接盒。
        bridge.statusFilterRawValue = SessionLibraryStatusFilter.active.rawValue
        let filterApplied = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            return self.findAccessibilityElement(identifier: "sessions.filter.clear", in: testWindow.window) != nil
                && self.findAccessibilityElement(identifier: "sessions.empty.noMatches", in: testWindow.window) != nil
                && self.findAccessibilityElement(identifier: "sessions.row.sess-0", in: testWindow.window) == nil
        }
        XCTAssertTrue(filterApplied, "CompactSingleCanvasBridge 状态筛选应实时同步到保活全库层并切到无匹配空态")
        XCTAssertTrue(activateAccessibilityElement(identifier: "sessions.filter.clear", in: testWindow.window))
        let filterCleared = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            return bridge.statusFilterRawValue == SessionLibraryStatusFilter.all.rawValue
                && self.findAccessibilityElement(identifier: "sessions.row.sess-0", in: testWindow.window) != nil
        }
        XCTAssertTrue(filterCleared, "点击列表清除筛选 chip 应同步重置桥接盒筛选态")

        // 2. 切到 proj-0 后直接输入跨项目搜索词：极简全局搜索无缝切显第 0 页全局搜索结果并临时忽略已保存的全库筛选，
        // 且不篡改原桥接筛选条件；清空搜索词后无损平滑还原回 proj-0。
        bridge.statusFilterRawValue = SessionLibraryStatusFilter.active.rawValue
        XCTAssertTrue(activateAccessibilityElement(identifier: "workspace.card.proj-0", in: testWindow.window))
        let enteredProject = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            return model.mode == .workspace
                && self.findAccessibilityElement(identifier: "workspace.session.sess-0", in: testWindow.window) != nil
        }
        XCTAssertTrue(enteredProject)

        sessionStore.sessionSearchQuery = "Cross Project Needle"
        let globalSearchMatch = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            guard let allChip = self.findAccessibilityElement(identifier: "workspace.strip.all", in: testWindow.window) else {
                return false
            }
            return allChip.accessibilityTraits.contains(.selected)
                && self.findAccessibilityElement(identifier: "sessions.row.sess-cross", in: testWindow.window) != nil
        }
        XCTAssertTrue(globalSearchMatch, "在项目页输入搜索词时应无缝切显第 0 页全局搜索结果")
        XCTAssertEqual(bridge.statusFilterRawValue, SessionLibraryStatusFilter.active.rawValue, "全局搜索临时忽略全库筛选不得篡改原保存的桥接筛选条件")

        // 3. 清空搜索词后立即无损还原回原项目页。
        sessionStore.sessionSearchQuery = ""
        let restoredWorkspace = await waitUntil(timeout: .seconds(4)) {
            testWindow.layout()
            return model.mode == .workspace
                && self.findAccessibilityElement(identifier: "workspace.session.sess-0", in: testWindow.window) != nil
        }
        XCTAssertTrue(restoredWorkspace, "清空搜索词后应立即无损恢复原项目页会话列表")
    }

    @MainActor
    func testCompactAllBuildsOnlyVisibleRowsWhenEnteringLargeDateGroup() async throws {
        let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)
        var clockReads = 0
        let (app, store, _) = makePairedStores(projectCount: 1, openedWorkspaces: true) {
            clockReads += 1
            return now
        }
        app.connectionStatus = .connected("Connected")
        store.lastSessionLibraryIndexRefreshAt = now
        store.settleInitialSessionLibrary(profileID: app.activeHostScope.profileID)
        let projectID = try XCTUnwrap(store.recentWorkspaces.first?.id)
        let historyCount = 240
        store.sessions = (0..<(historyCount + 6)).map { index in
            let date = now.addingTimeInterval(-Double(index * 60) - (index < 6 ? 0 : 86400))
            return makeSession(
                id: "sample-\(index)", projectID: projectID, title: "整理**项目**计划 \(index + 1)",
                status: "history", source: "codex", resumeID: "sample-\(index)", updatedAt: date
            )
        }
        let theme = ThemeStore(defaults: UserDefaults(suiteName: "CompactAllRows.\(UUID().uuidString)")!)
        let root = SessionListView(isPhone: true, usesCompactNavigation: true)
            .environment(\.compactSingleCanvasEmbedded, true)
            .environmentObject(app)
            .environmentObject(store)
            .environmentObject(theme)
        // 会话行取时间时才读取注入的时钟。容忍预取及多轮布局，不依赖精确的预取行数。
        clockReads = 0
        let phone = makePhoneWindow(rootView: root)
        defer { phone.tearDown() }
        let ready = await waitUntil(timeout: .seconds(4)) {
            phone.layout()
            return conversationTimelineScrollView(in: phone.host.view) != nil && clockReads > 6
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(conversationTimelineScrollView(in: phone.host.view))
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height * 5)
        XCTAssertLessThan(clockReads, historyCount, "首屏露出昨天的前几行时不应构建整组")
        let image = UIGraphicsImageRenderer(bounds: phone.host.view.bounds).image { _ in
            phone.host.view.drawHierarchy(in: phone.host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "compact-all-date-groups"
        attachment.lifetime = .keepAlways
        add(attachment)

        let beforeScroll = clockReads
        scroll.setContentOffset(CGPoint(x: 0, y: scroll.bounds.height * 2), animated: false)
        let loadedMore = await waitUntil(timeout: .seconds(3)) {
            phone.layout()
            return clockReads > beforeScroll
        }
        XCTAssertTrue(loadedMore, "滑出首屏时必须继续按需生成后续行")
        XCTAssertLessThan(clockReads - beforeScroll, historyCount)
    }

    // MARK: - Helpers

    @MainActor
    private func makePairedStores(
        projectCount: Int,
        openedWorkspaces: Bool,
        includeCrossProjectSession: Bool = false,
        firstProjectStatus: SessionStatus = .completed,
        sessionListNow: @escaping () -> Date = Date.init
    ) -> (AppStore, SessionStore, MockSessionStoreClient) {
        let suite = "CompactWorkspaceCanvasTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        let appStore = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()))
        appStore.endpoint = "http://demo-mac.local:8787"
        appStore.token = "test-token"

        let projects = (0..<projectCount).map { index in
            AgentProject(id: "proj-\(index)", name: "project-\(index)", path: "/Users/me/code/project-\(index)")
        }
        let now = Date()
        let firstProjectSessions: [AgentSession] = projects.first.map { project in
            [
                AgentSession(
                    id: "sess-0",
                    projectID: project.id,
                    project: project.name,
                    dir: project.path,
                    title: "Session 0",
                    status: firstProjectStatus.rawValue,
                    source: "codex",
                    runtimeProvider: "codex",
                    resumeID: "sess-0",
                    createdAt: now.addingTimeInterval(-120),
                    updatedAt: now.addingTimeInterval(-60)
                )
            ]
        } ?? []
        let secondProjectSessions: [AgentSession] = (includeCrossProjectSession && projects.count > 1)
            ? [
                AgentSession(
                    id: "sess-cross",
                    projectID: projects[1].id,
                    project: projects[1].name,
                    dir: projects[1].path,
                    title: "Cross Project Needle",
                    status: SessionStatus.completed.rawValue,
                    source: "codex",
                    runtimeProvider: "codex",
                    resumeID: "sess-cross",
                    createdAt: now.addingTimeInterval(-300),
                    updatedAt: now.addingTimeInterval(-30)
                )
            ]
            : []
        let sessions = firstProjectSessions + secondProjectSessions
        var projectSessions: [String: [AgentSession]] = [:]
        var workspaceSessions: [String: [AgentSession]] = [:]
        for (index, project) in projects.enumerated() {
            let list: [AgentSession]
            if index == 0 {
                list = firstProjectSessions
            } else if index == 1 {
                list = secondProjectSessions
            } else {
                list = []
            }
            projectSessions[project.id] = list
            workspaceSessions[project.id] = list
        }
        let workspaces = openedWorkspaces
            ? projects.enumerated().map { index, project in
                AgentWorkspace(project: project, lastOpenedAt: now.addingTimeInterval(TimeInterval(-(index + 1) * 60)))
            }
            : []
        let recentStore = makeRecentWorkspaceStore(workspaces: workspaces, endpoint: appStore.endpoint)
        let client = MockSessionStoreClient(
            projects: projects,
            sessions: sessions,
            projectSessions: projectSessions,
            workspaceSessions: workspaceSessions,
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            clientFactory: { client },
            sessionListNow: sessionListNow
        )
        sessionStore.reloadRecentWorkspaces()
        sessionStore.projects = projects
        sessionStore.sessions = sessions
        sessionStore.availableRuntimeProviders = ["codex", "claude"]
        return (appStore, sessionStore, client)
    }

    private struct PhoneWindowHandle {
        static let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window: UIWindow
        let host: UIViewController
        weak var previousKeyWindow: UIWindow?

        @MainActor
        func layout() {
            if window.frame != Self.bounds { window.frame = Self.bounds }
            if host.view.frame != Self.bounds { host.view.frame = Self.bounds }
            window.setNeedsLayout()
            window.layoutIfNeeded()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
        }

        @MainActor
        func tearDown() {
            window.endEditing(true)
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
    }

    @MainActor
    private func makePhoneWindow<Content: View>(rootView: Content) -> PhoneWindowHandle {
        let host = UIHostingController(rootView: rootView.environment(\.accessibilityEnabled, true))
        host.traitOverrides.userInterfaceIdiom = .phone
        host.traitOverrides.horizontalSizeClass = .compact
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let previousKeyWindow = scene?.windows.first(where: \.isKeyWindow)
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: PhoneWindowHandle.bounds)
        window.frame = PhoneWindowHandle.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        let handle = PhoneWindowHandle(window: window, host: host, previousKeyWindow: previousKeyWindow)
        handle.layout()
        return handle
    }

    @MainActor
    private func waitUntil(
        timeout: Duration,
        pollInterval: Duration = .milliseconds(25),
        condition: () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: pollInterval)
        }
        return condition()
    }

    @MainActor
    private func activateAccessibilityElement(identifier: String, in root: UIView?) -> Bool {
        findAccessibilityElement(identifier: identifier, in: root)?.accessibilityActivate() ?? false
    }

    @MainActor
    private func findAccessibilityElement(identifier: String, in root: UIView?) -> NSObject? {
        guard let root else { return nil }
        var visited = Set<ObjectIdentifier>()

        func enclosingCollectionView(for cell: UICollectionViewCell) -> UICollectionView? {
            var current = cell.superview
            while let view = current {
                if let collectionView = view as? UICollectionView {
                    return collectionView
                }
                current = view.superview
            }
            return nil
        }

        func search(_ object: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
            if let view = object as? UIView {
                // 跳过不可见视图以及 UICollectionView 复用池里保留在 subviews 中的离屏旧 cell。
                if view.isHidden || view.alpha <= 0.01 || view.accessibilityElementsHidden {
                    return nil
                }
                if let cell = view as? UICollectionViewCell,
                   let collectionView = enclosingCollectionView(for: cell),
                   !collectionView.visibleCells.contains(cell) {
                    return nil
                }
            }
            if accessibilityIdentifier(of: object) == identifier {
                return object
            }
            if let elements = object.accessibilityElements {
                for element in elements {
                    if let child = element as? NSObject, let match = search(child) {
                        return match
                    }
                }
            }
            let count = object.accessibilityElementCount()
            if count != NSNotFound && count > 0 {
                for index in 0..<count {
                    if let child = object.accessibilityElement(at: index) as? NSObject,
                       let match = search(child) {
                        return match
                    }
                }
            }
            if object is UIScrollView {
                let selector = NSSelectorFromString("accessibilityNodeForPlatformElement")
                if object.responds(to: selector),
                   let node = object.perform(selector)?.takeUnretainedValue() as? NSObject,
                   let match = search(node) {
                    return match
                }
            }
            if let view = object as? UIView {
                for subview in view.subviews {
                    if let match = search(subview) {
                        return match
                    }
                }
            }
            return nil
        }

        return search(root)
    }

    @MainActor
    private func accessibilityIdentifier(of object: NSObject) -> String? {
        if let identifiable = object as? UIAccessibilityIdentification,
           let identifier = identifiable.accessibilityIdentifier,
           !identifier.isEmpty {
            return identifier
        }
        let selector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        guard object.responds(to: selector),
              let rawValue = object.perform(selector)?.takeUnretainedValue() as? String,
              !rawValue.isEmpty else {
            return nil
        }
        return rawValue
    }
}
