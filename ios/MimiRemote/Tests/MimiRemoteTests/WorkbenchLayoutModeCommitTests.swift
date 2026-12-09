import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

/// #755：跨 860pt 换树不能落在系统尺寸过渡里，换树前要交接输入框的焦点与面板。
@MainActor
final class WorkbenchLayoutModeCommitTests: XCTestCase {
    private var scheduled: [@MainActor () -> Void] = []

    private func makeGate() -> WorkbenchLayoutModeCommitGate {
        WorkbenchLayoutModeCommitGate { [unowned self] action in
            scheduled.append(action)
        }
    }

    private func runScheduled() {
        let actions = scheduled
        scheduled.removeAll()
        actions.forEach { $0() }
    }

    func testCommitWaitsForNextTurnWithoutSizeTransition() {
        let gate = makeGate()
        var commits = 0

        gate.request { commits += 1 }
        XCTAssertEqual(commits, 0, "尺寸变化的那一轮只重排旧树，不能同步换树")

        runScheduled()
        XCTAssertEqual(commits, 1)
    }

    func testCommitWaitsUntilSizeTransitionEnds() {
        let gate = makeGate()
        var commits = 0

        let endTransition = gate.sizeTransitionWillBegin()
        gate.request { commits += 1 }
        runScheduled()
        XCTAssertEqual(commits, 0, "过渡仍在进行时换树，新会话页会被收尾布局再动画一次")

        endTransition()
        XCTAssertEqual(commits, 1)
    }

    func testOnlyLatestRequestCommitsWhenCrossingBackAndForth() {
        let gate = makeGate()
        var committed: [Bool] = []

        gate.request { committed.append(true) }
        gate.request { committed.append(false) }
        runScheduled()

        XCTAssertEqual(committed, [false])
    }

    func testOverlappingTransitionsCommitAfterTheLastOneEnds() {
        let gate = makeGate()
        var commits = 0

        let endFirst = gate.sizeTransitionWillBegin()
        let endSecond = gate.sizeTransitionWillBegin()
        gate.request { commits += 1 }
        runScheduled()

        endFirst()
        endFirst()
        XCTAssertEqual(commits, 0, "重复的结束回调不能提前放行")

        endSecond()
        XCTAssertEqual(commits, 1)
    }

    func testTransitionEndWithoutRequestDoesNothing() {
        let gate = makeGate()
        var commits = 0

        gate.sizeTransitionWillBegin()()
        gate.request { commits += 1 }
        runScheduled()

        XCTAssertEqual(commits, 1)
    }

    func testHandoffRestoresFocusAndPanelForSameScopeOnce() {
        let handoff = ComposerLayoutHandoff()
        let scope = ComposerDraftScopeKey.session("session-a")
        let snapshot = ComposerLayoutHandoff.Snapshot(scope: scope, isEditing: true, panel: .model)
        handoff.register(UUID()) { snapshot }

        handoff.capture()

        XCTAssertEqual(handoff.consume(scope: scope), snapshot)
        XCTAssertNil(handoff.consume(scope: scope), "同一次换树只恢复一次")
    }

    func testHandoffIgnoresOtherScopeAndClearsRecord() {
        let handoff = ComposerLayoutHandoff()
        handoff.register(UUID()) {
            ComposerLayoutHandoff.Snapshot(
                scope: .session("session-a"),
                isEditing: true,
                panel: nil
            )
        }

        handoff.capture()

        XCTAssertNil(handoff.consume(scope: .session("session-b")))
        XCTAssertNil(handoff.consume(scope: .session("session-a")), "之后切回原会话不能再弹出键盘")
    }

    func testHandoffSkipsIdleComposerAndExpiredRecord() {
        let handoff = ComposerLayoutHandoff()
        let scope = ComposerDraftScopeKey.session("session-a")
        var snapshot = ComposerLayoutHandoff.Snapshot(scope: scope, isEditing: false, panel: nil)
        handoff.register(UUID()) { snapshot }

        handoff.capture()
        XCTAssertNil(handoff.consume(scope: scope), "没有焦点也没有面板时无需交接")

        snapshot = ComposerLayoutHandoff.Snapshot(scope: scope, isEditing: false, panel: .addContent)
        let capturedAt = Date()
        handoff.capture(now: capturedAt)
        XCTAssertNil(
            handoff.consume(
                scope: scope,
                now: capturedAt.addingTimeInterval(ComposerLayoutHandoff.restoreWindow + 1)
            )
        )
    }

    func testHandoffPicksEditingComposerAmongRegistered() {
        let handoff = ComposerLayoutHandoff()
        let editing = ComposerLayoutHandoff.Snapshot(
            scope: .session("session-a"),
            isEditing: true,
            panel: nil
        )
        let sheetComposer = UUID()
        handoff.register(UUID()) { editing }
        handoff.register(sheetComposer) {
            ComposerLayoutHandoff.Snapshot(scope: .newSession(projectID: "p"), isEditing: false, panel: nil)
        }

        handoff.capture()
        XCTAssertEqual(handoff.consume(scope: editing.scope), editing)

        // sheet 里的输入框离开后，会话输入框的登记仍在。
        handoff.unregister(sheetComposer)
        handoff.capture()
        XCTAssertEqual(handoff.consume(scope: editing.scope), editing)
    }

    func testWorkspaceBrowseSelectionBoxRecordDoesNotInvalidateOwningShellView() {
        let controller = BrowseSelectionShellHarnessController()
        let host = makeHostedView(BrowseSelectionShellHarnessView(controller: controller))
        defer { host.teardown() }

        let initialBodyCount = controller.bodyEvaluationCount
        XCTAssertGreaterThan(initialBodyCount, 0)

        controller.selectWorkspace("workspace-second")
        controller.selectWorkspace("workspace-third")
        controller.selectWorkspace(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertEqual(
            controller.bodyEvaluationCount,
            initialBodyCount,
            "切页写入非发布引用盒子不得触发 Shell body 失效"
        )
        XCTAssertEqual(controller.currentBoxWorkspaceID, "workspace-third")
    }

    func testWorkspaceBrowseSelectionBoxRestoresAcrossCompactPhoneNavigationAndSessionReturn() {
        let controller = BrowseSelectionShellHarnessController(
            usesCompactNavigation: true,
            isShowingSessionDetail: false
        )
        let host = makeHostedView(BrowseSelectionShellHarnessView(controller: controller))
        defer { host.teardown() }

        let projectIDs = ["workspace-first", "workspace-second", "workspace-third"]
        controller.selectWorkspace("workspace-second")
        // 模拟目录短暂为空时子视图回调 nil：盒子必须保留原选择。
        controller.selectWorkspace(nil)

        // 手机端进入会话详情（或离开工作区根视图），再返回重建工作区根视图。
        controller.isShowingSessionDetail = true
        host.pump()
        controller.isShowingSessionDetail = false
        host.pump()

        XCTAssertEqual(controller.lastRestoredInitialWorkspaceID, "workspace-second")
        XCTAssertEqual(
            WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: nil,
                retainedCurrent: nil,
                remembered: controller.lastRestoredInitialWorkspaceID,
                activeProjectID: "workspace-third",
                projectIDs: projectIDs
            ),
            "workspace-second"
        )
    }

    func testWorkspaceBrowseSelectionBoxRestoresAcrossWideScreenRotationAndSessionReturn() {
        let controller = BrowseSelectionShellHarnessController(
            usesCompactNavigation: false,
            isShowingSessionDetail: false
        )
        let host = makeHostedView(BrowseSelectionShellHarnessView(controller: controller))
        defer { host.teardown() }

        let projectIDs = ["workspace-first", "workspace-second", "workspace-third"]
        controller.selectWorkspace("workspace-third")

        // 宽屏进入会话详情替换工作区根视图，返回后应恢复原工作区。
        controller.isShowingSessionDetail = true
        host.pump()
        controller.isShowingSessionDetail = false
        host.pump()
        XCTAssertEqual(controller.lastRestoredInitialWorkspaceID, "workspace-third")

        // 旋转/分屏跨 860pt 在宽屏与紧凑树之间来回重建，Shell 的引用盒子继续保留选择。
        controller.usesCompactNavigation = true
        host.pump()
        XCTAssertEqual(controller.lastRestoredInitialWorkspaceID, "workspace-third")

        controller.selectWorkspace("workspace-second")
        controller.usesCompactNavigation = false
        host.pump()
        XCTAssertEqual(controller.lastRestoredInitialWorkspaceID, "workspace-second")
        XCTAssertEqual(
            WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: nil,
                retainedCurrent: nil,
                remembered: controller.lastRestoredInitialWorkspaceID,
                activeProjectID: "workspace-first",
                projectIDs: projectIDs
            ),
            "workspace-second"
        )
    }

    func testWorkspaceBrowseSelectionBoxResetsOnHostSwitch() {
        let controller = BrowseSelectionShellHarnessController(
            usesCompactNavigation: false,
            isShowingSessionDetail: false
        )
        let host = makeHostedView(BrowseSelectionShellHarnessView(controller: controller))
        defer { host.teardown() }

        controller.selectWorkspace("workspace-second")
        XCTAssertEqual(controller.currentBoxWorkspaceID, "workspace-second")

        // 切换 Host：重置引用盒子并触发 Shell 刷新，新工作区树不再沿用旧 Host 的工作区 ID。
        controller.switchHost()
        host.pump()

        XCTAssertNil(controller.currentBoxWorkspaceID)
        XCTAssertNil(controller.lastRestoredInitialWorkspaceID)
        XCTAssertEqual(
            WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: nil,
                retainedCurrent: nil,
                remembered: controller.lastRestoredInitialWorkspaceID,
                activeProjectID: nil,
                projectIDs: ["host-b-first", "workspace-second"]
            ),
            "host-b-first"
        )
    }

    private func makeHostedView<Content: View>(
        _ view: Content
    ) -> (window: UIWindow, host: UIHostingController<Content>, pump: () -> Void, teardown: () -> Void) {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 800)
        let host = UIHostingController(rootView: view)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = bounds
        } else {
            window = UIWindow(frame: bounds)
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = bounds
        let pump: () -> Void = {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }
        pump()
        let teardown: () -> Void = {
            window.rootViewController = nil
            window.isHidden = true
        }
        return (window, host, pump, teardown)
    }
}

@MainActor
private final class BrowseSelectionShellHarnessController: ObservableObject {
    @Published var usesCompactNavigation: Bool
    @Published var isShowingSessionDetail: Bool
    @Published var hostSwitchGeneration = 0

    var bodyEvaluationCount = 0
    var lastRestoredInitialWorkspaceID: String?
    private weak var observedBox: WorkspaceBrowseSelectionBox?

    init(usesCompactNavigation: Bool = true, isShowingSessionDetail: Bool = false) {
        self.usesCompactNavigation = usesCompactNavigation
        self.isShowingSessionDetail = isShowingSessionDetail
    }

    var currentBoxWorkspaceID: String? {
        observedBox?.workspaceID
    }

    func recordBodyEvaluation(box: WorkspaceBrowseSelectionBox) {
        bodyEvaluationCount += 1
        observedBox = box
    }

    func selectWorkspace(_ id: String?) {
        observedBox?.record(id)
    }

    func switchHost() {
        observedBox?.reset()
        hostSwitchGeneration += 1
    }
}

private struct BrowseSelectionShellHarnessView: View {
    @ObservedObject var controller: BrowseSelectionShellHarnessController
    @State private var workspaceBrowseSelection = WorkspaceBrowseSelectionBox()

    var body: some View {
        let _ = controller.recordBodyEvaluation(box: workspaceBrowseSelection)

        Group {
            if controller.isShowingSessionDetail {
                Color.clear
            } else if controller.usesCompactNavigation {
                BrowseSelectionRestoringLeafView(
                    initialWorkspaceID: workspaceBrowseSelection.workspaceID,
                    onRestore: { controller.lastRestoredInitialWorkspaceID = $0 }
                )
                .id("compact-\(controller.hostSwitchGeneration)")
            } else {
                BrowseSelectionRestoringLeafView(
                    initialWorkspaceID: workspaceBrowseSelection.workspaceID,
                    onRestore: { controller.lastRestoredInitialWorkspaceID = $0 }
                )
                .id("regular-\(controller.hostSwitchGeneration)")
            }
        }
    }
}

private struct BrowseSelectionRestoringLeafView: View {
    let initialWorkspaceID: String?
    let onRestore: (String?) -> Void

    var body: some View {
        let _ = onRestore(initialWorkspaceID)
        Color.clear
    }
}
