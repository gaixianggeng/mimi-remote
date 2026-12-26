import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
extension ConversationDataFlowTests {
    func testComposerTurnSettingsPolicyFollowsWriterControl() {
        XCTAssertEqual(ComposerTurnSettingsPolicy.resolve(canControlSession: true), .editable)
        XCTAssertEqual(ComposerTurnSettingsPolicy.resolve(canControlSession: false), .unavailable)
        XCTAssertTrue(ComposerTurnSettingsPolicy.editable.allowsTurnSettingsEditing)
        XCTAssertFalse(ComposerTurnSettingsPolicy.unavailable.allowsTurnSettingsEditing)
        XCTAssertEqual(
            ComposerTurnSettingsPolicy.unavailableMenuNotice,
            "当前设备拥有会话控制权时，才能修改模型或计划模式"
        )
    }

    func testComposerTurnSettingsPolicyUsesSessionControlState() {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore()
        )
        let running = makeSession(
            id: "composer-control-running",
            projectID: "composer-control-project",
            title: "控制权测试",
            status: "running",
            source: "codex",
            activeTurnID: "composer-control-turn"
        )

        for state in [SessionControlState.ipadOwned, .takenOver] {
            store.sessionControlStateByID[running.id] = state
            XCTAssertEqual(
                ComposerTurnSettingsPolicy.resolve(canControlSession: store.canControlSession(running)),
                .editable
            )
        }

        store.sessionControlStateByID[running.id] = .observing
        XCTAssertEqual(
            ComposerTurnSettingsPolicy.resolve(canControlSession: store.canControlSession(running)),
            .unavailable
        )

        store.sessionControlStateByID[running.id] = .takenOver
        store.setActiveWriterConflict(true, sessionID: running.id)
        XCTAssertEqual(
            ComposerTurnSettingsPolicy.resolve(canControlSession: store.canControlSession(running)),
            .unavailable
        )

        store.setActiveWriterConflict(false, sessionID: running.id)
        var readOnly = running
        readOnly.canAcceptDirectInput = false
        XCTAssertEqual(
            ComposerTurnSettingsPolicy.resolve(canControlSession: store.canControlSession(readOnly)),
            .unavailable
        )

        var idle = running
        idle.status = SessionStatus.completed.rawValue
        idle.activeTurnID = nil
        XCTAssertEqual(
            ComposerTurnSettingsPolicy.resolve(canControlSession: store.canControlSession(idle)),
            .editable
        )
    }

    /// #835：档位只看输入卡宽度，iPhone 与 iPad 同宽同样；典型场景落在规则文档写明的档位。
    func testComposerLayoutTierDependsOnlyOnComposerWidth() {
        XCTAssertEqual(ComposerLayoutTier.tier(forWidth: 359), .narrow, "iPhone SE 竖屏")
        XCTAssertEqual(ComposerLayoutTier.tier(forWidth: 386), .narrow, "iPhone 17 竖屏")
        XCTAssertEqual(ComposerLayoutTier.tier(forWidth: 479), .narrow)
        XCTAssertEqual(ComposerLayoutTier.tier(forWidth: 480), .medium)
        XCTAssertEqual(ComposerLayoutTier.tier(forWidth: 680), .medium, "iPhone 横屏输入卡上限")
        XCTAssertEqual(ComposerLayoutTier.tier(forWidth: 699), .medium)
        XCTAssertEqual(ComposerLayoutTier.tier(forWidth: 700), .wide)
        XCTAssertEqual(ComposerLayoutTier.tier(forWidth: 712), .wide, "iPad mini 竖屏")
        XCTAssertEqual(ComposerLayoutTier.tier(forWidth: 940), .wide, "大 iPad 全屏上限")
        XCTAssertTrue(ConversationLayout.usesCompactComposerMetrics(availableWidth: 520, horizontalSizeClass: .regular))
        XCTAssertFalse(
            ConversationLayout.usesCompactComposerMetrics(availableWidth: 712, horizontalSizeClass: .compact),
            "size class 不再参与判断，只看宽度"
        )
    }

    /// 跨档要越过阈值 16pt：拖动分屏线或台前调度窗口时不会在 480 / 700 附近来回跳。
    func testComposerLayoutTierAppliesHysteresisAroundBreakpoints() {
        XCTAssertEqual(ComposerLayoutTier.baseTier(width: 490, previous: .narrow), .narrow)
        XCTAssertEqual(ComposerLayoutTier.baseTier(width: 496, previous: .narrow), .medium)
        XCTAssertEqual(ComposerLayoutTier.baseTier(width: 470, previous: .medium), .medium)
        XCTAssertEqual(ComposerLayoutTier.baseTier(width: 463, previous: .medium), .narrow)
        XCTAssertEqual(ComposerLayoutTier.baseTier(width: 710, previous: .medium), .medium)
        XCTAssertEqual(ComposerLayoutTier.baseTier(width: 716, previous: .medium), .wide)
        XCTAssertEqual(ComposerLayoutTier.baseTier(width: 690, previous: .wide), .wide)
        XCTAssertEqual(ComposerLayoutTier.baseTier(width: 683, previous: .wide), .medium)
        XCTAssertEqual(ComposerLayoutTier.baseTier(width: 300, previous: .wide), .narrow, "跨两档时直接落到目标档")
        XCTAssertEqual(ComposerLayoutTier.baseTier(width: 490, previous: nil), .medium, "首次没有迟滞")
    }

    func testComposerLayoutTierDropsOneLevelForAccessibilityTextSizes() {
        XCTAssertEqual(
            ComposerLayoutTier.resolve(width: 940, previousBase: nil, dynamicTypeSize: .accessibility1, fallsBackToNarrow: false),
            .medium
        )
        XCTAssertEqual(
            ComposerLayoutTier.resolve(width: 600, previousBase: nil, dynamicTypeSize: .accessibility3, fallsBackToNarrow: false),
            .narrow
        )
        XCTAssertEqual(
            ComposerLayoutTier.resolve(width: 386, previousBase: nil, dynamicTypeSize: .accessibility5, fallsBackToNarrow: false),
            .narrow
        )
        XCTAssertEqual(
            ComposerLayoutTier.resolve(width: 940, previousBase: nil, dynamicTypeSize: .xxxLarge, fallsBackToNarrow: false),
            .wide,
            "非辅助功能字号不降档"
        )
        XCTAssertEqual(
            ComposerLayoutTier.resolve(width: nil, previousBase: nil, dynamicTypeSize: .large, fallsBackToNarrow: true),
            .narrow
        )
    }

    func testCompactComposerModelTitleUsesDeterministicWidthPolicy() {
        // #835：模型名只看档位与宽度。窄档不足 340 只留图标，中、宽档始终显示名称。
        XCTAssertFalse(ConversationLayout.composerShowsModelTitle(tier: .narrow, availableWidth: nil))
        XCTAssertFalse(ConversationLayout.composerShowsModelTitle(tier: .narrow, availableWidth: 308))
        XCTAssertFalse(ConversationLayout.composerShowsModelTitle(tier: .narrow, availableWidth: 339))
        XCTAssertTrue(ConversationLayout.composerShowsModelTitle(tier: .narrow, availableWidth: 340))
        XCTAssertTrue(ConversationLayout.composerShowsModelTitle(tier: .medium, availableWidth: nil))
        XCTAssertTrue(ConversationLayout.composerShowsModelTitle(tier: .wide, availableWidth: 940))
        XCTAssertEqual(ConversationLayout.composerModelTitleMaxWidth(tier: .narrow, availableWidth: 350), 64)
        XCTAssertEqual(ConversationLayout.composerModelTitleMaxWidth(tier: .narrow, availableWidth: 386), 88)
        XCTAssertEqual(ConversationLayout.composerModelTitleMaxWidth(tier: .medium, availableWidth: 600), 160)
        // 中档靠近 480 时按剩余宽度收窄，运行中平铺投递方式再让出 50pt，工具栏不会撑出卡片（#841 评审）。
        XCTAssertEqual(
            ConversationLayout.composerModelTitleMaxWidth(tier: .medium, availableWidth: 696, fontScale: 1.1), 176
        )
        let fixed = ConversationLayout.mediumComposerFixedToolbarWidth
        XCTAssertEqual(
            ConversationLayout.composerModelTitleMaxWidth(
                tier: .medium, availableWidth: 480, showsInlineDelivery: true, fontScale: 1.35
            ),
            480 - fixed - ConversationLayout.mediumComposerInlineDeliveryWidth
        )
        XCTAssertEqual(ConversationLayout.composerModelTitleMaxWidth(tier: .medium, availableWidth: 480), min(160, 480 - fixed))
        XCTAssertEqual(
            ConversationLayout.composerModelTitleMaxWidth(tier: .medium, availableWidth: 480, showsInlineDelivery: true),
            480 - fixed - ConversationLayout.mediumComposerInlineDeliveryWidth
        )
        XCTAssertLessThanOrEqual(
            fixed + ConversationLayout.mediumComposerInlineDeliveryWidth
                + ConversationLayout.composerModelTitleMaxWidth(tier: .medium, availableWidth: 480, showsInlineDelivery: true),
            480,
            "中档最窄处带投递方式时，固定控件加模型名上限不超过输入卡宽度"
        )
        XCTAssertEqual(ConversationLayout.composerModelTitleMaxWidth(tier: .wide, availableWidth: 940), 220)
        // 运行中的投递方式：窄档收进「选项」，中、宽档平铺；不能选择时任何档位都不出现。
        XCTAssertFalse(ConversationLayout.composerShowsInlineDeliveryControl(tier: .narrow, canChooseDelivery: true))
        XCTAssertTrue(ConversationLayout.composerShowsInlineDeliveryControl(tier: .medium, canChooseDelivery: true))
        XCTAssertTrue(ConversationLayout.composerShowsInlineDeliveryControl(tier: .wide, canChooseDelivery: true))
        XCTAssertFalse(ConversationLayout.composerShowsInlineDeliveryControl(tier: .wide, canChooseDelivery: false))
        // 上下文圆环：窄档不足 350 收进「选项」。
        XCTAssertFalse(ConversationLayout.composerShowsContextRing(tier: .narrow, availableWidth: 349))
        XCTAssertTrue(ConversationLayout.composerShowsContextRing(tier: .narrow, availableWidth: 359), "iPhone SE 竖屏")
        XCTAssertTrue(ConversationLayout.composerShowsContextRing(tier: .medium, availableWidth: nil))
        // iPhone 集成展开栏外露纯图标权限入口：标准宽度外露，极窄屏、iPad 窄分屏与只读态收进「选项」或隐藏。
        XCTAssertTrue(ConversationLayout.composerShowsInlineNarrowPermissionControl(
            tier: .narrow, usesIntegratedPhoneComposer: true, availableWidth: 374, allowsTurnSettingsEditing: true
        ))
        XCTAssertFalse(ConversationLayout.composerShowsInlineNarrowPermissionControl(
            tier: .narrow, usesIntegratedPhoneComposer: true, availableWidth: 349, allowsTurnSettingsEditing: true
        ))
        XCTAssertFalse(ConversationLayout.composerShowsInlineNarrowPermissionControl(
            tier: .narrow, usesIntegratedPhoneComposer: false, availableWidth: 375, allowsTurnSettingsEditing: true
        ))
        XCTAssertFalse(ConversationLayout.composerShowsInlineNarrowPermissionControl(
            tier: .medium, usesIntegratedPhoneComposer: false, availableWidth: 550, allowsTurnSettingsEditing: true
        ))
        XCTAssertFalse(ConversationLayout.composerShowsInlineNarrowPermissionControl(
            tier: .narrow, usesIntegratedPhoneComposer: true, availableWidth: 374, allowsTurnSettingsEditing: false
        ))
        XCTAssertFalse(
            ConversationLayout.compactComposerShowsFastModeIndicator(
                usesCompactMetrics: true,
                isFastModeSelected: true
            )
        )
        XCTAssertTrue(
            ConversationLayout.compactComposerShowsFastModeIndicator(
                usesCompactMetrics: false,
                isFastModeSelected: true
            )
        )

        // 320pt 小屏：Fast 状态不另占图标，运行态投递方式收进设置；+、受控模型名、
        // 设置、语音和发送都保留 44pt 命中区，
        // 组间/组内 6pt 后仍不能超过卡片 8pt 内边距以内的可用宽度。
        let narrowLayout = ConversationLayout(containerWidth: 320, horizontalSizeClass: .compact)
        let modelControlWidth: CGFloat = max(44, 48 + 24)
        let leadingControlsWidth = 44 + 6 + modelControlWidth
        let toolControlsWidth: CGFloat = 44 + 6 + 44
        let requiredToolbarWidth = leadingControlsWidth + toolControlsWidth + 44 + 18
        XCTAssertLessThanOrEqual(requiredToolbarWidth, narrowLayout.composerAvailableWidth - 16)
    }

    func testPhoneComposerTextStartsAtOneLineAndGrowsToBoundedHeight() {
        let minimum = ComposerTextLayoutPolicy.minimumHeight(isPhone: true, fontLineHeight: 20)
        let maximum = ComposerTextLayoutPolicy.maximumHeight(
            isPhone: true,
            usesCompactMetrics: true,
            fontLineHeight: 20
        )

        XCTAssertEqual(minimum, 36)
        XCTAssertGreaterThan(maximum, minimum)
        XCTAssertLessThanOrEqual(maximum, 180)
    }

    func testIPadComposerStartsAtDisclosureHeightAndKeepsRoomForLargerText() {
        for lineHeight: CGFloat in [20, 22] {
            XCTAssertEqual(
                ComposerTextLayoutPolicy.minimumHeight(isPhone: false, fontLineHeight: lineHeight),
                ConversationMetrics.hitTarget
            )
        }
        XCTAssertEqual(ComposerTextLayoutPolicy.minimumHeight(isPhone: false, fontLineHeight: 70.5), 79)
        for compact in [true, false] {
            let limit = ComposerTextLayoutPolicy.maximumHeight(
                isPhone: false, usesCompactMetrics: compact, fontLineHeight: 22
            )
            XCTAssertEqual(limit, compact ? 220 : 300)
        }
    }

    func testPhoneComposerKeepsMinimumHeightAndExpandsForWarnings() {
        XCTAssertEqual(PhoneComposerPresentation.collapsedHeight(lineHeight: 22), 48)
        XCTAssertGreaterThan(PhoneComposerPresentation.collapsedHeight(lineHeight: 48), 48)
        XCTAssertEqual(
            PhoneComposerPresentation.standaloneAddButtonLeadingOffset(collapsedHeight: 48),
            48 + CompactBottomDockMetrics.interItemSpacing
        )
        XCTAssertFalse(PhoneComposerPresentation.showsSingleLine(
            keyboardVisible: false, isEditing: false, isComposing: false,
            draft: ComposerState(), requiresAttention: true
        ))
        // 非阻断额度接近上限提示不触发 requiresAttention，空闲会话保持单行收起；
        // 仅观察、需要用户处理的电脑持有提示、目标告警或目标错误仍撑开输入卡。
        XCTAssertFalse(PhoneComposerPresentation.needsAttention(
            hasSessionControlNotice: false,
            hasOwnershipNotice: false,
            hasWarningGoal: false,
            hasGoalError: false
        ))
        XCTAssertTrue(PhoneComposerPresentation.needsAttention(
            hasSessionControlNotice: true,
            hasOwnershipNotice: false,
            hasWarningGoal: false,
            hasGoalError: false
        ))
        XCTAssertTrue(PhoneComposerPresentation.needsAttention(
            hasSessionControlNotice: false,
            hasOwnershipNotice: true,
            hasWarningGoal: false,
            hasGoalError: false
        ))
        XCTAssertTrue(PhoneComposerPresentation.needsAttention(
            hasSessionControlNotice: false,
            hasOwnershipNotice: false,
            hasWarningGoal: true,
            hasGoalError: false
        ))
        XCTAssertTrue(PhoneComposerPresentation.needsAttention(
            hasSessionControlNotice: false,
            hasOwnershipNotice: false,
            hasWarningGoal: false,
            hasGoalError: true
        ))

        // 电脑端运行中（如 AGY / Claude 桌面端执行中且无接管/等待/报错）不强制撑开单行输入卡。
        let busyDesktopNotice = SessionOwnershipNotice(
            sessionID: "s-agy-busy",
            owner: ClaudeSessionOwner(entrypoint: "agy", kind: "desktop", status: "busy", pid: 42),
            canTakeOver: false
        )
        XCTAssertFalse(PhoneComposerPresentation.ownershipNoticeRequiresAttention(nil))
        XCTAssertFalse(PhoneComposerPresentation.ownershipNoticeRequiresAttention(busyDesktopNotice))
        XCTAssertFalse(PhoneComposerPresentation.ownershipNoticeRequiresAttention(
            SessionOwnershipNotice(
                sessionID: "s-desktop-idle",
                owner: ClaudeSessionOwner(entrypoint: "agy", kind: "desktop", status: "idle", pid: 42),
                canTakeOver: false
            )
        ))
        XCTAssertTrue(PhoneComposerPresentation.ownershipNoticeRequiresAttention(
            SessionOwnershipNotice(
                sessionID: "s-claude-takeover",
                owner: ClaudeSessionOwner(entrypoint: "cli", kind: "terminal", status: "idle", pid: 42),
                canTakeOver: true
            )
        ))
        XCTAssertTrue(PhoneComposerPresentation.ownershipNoticeRequiresAttention(
            SessionOwnershipNotice(
                sessionID: "s-desktop-waiting",
                owner: ClaudeSessionOwner(
                    entrypoint: "agy", kind: "desktop", status: "waiting", pid: 42, waitingKind: .permission
                ),
                canTakeOver: false
            )
        ))
        XCTAssertTrue(PhoneComposerPresentation.ownershipNoticeRequiresAttention(
            SessionOwnershipNotice(
                sessionID: "s-takeover-failed",
                owner: ClaudeSessionOwner(entrypoint: "cli", kind: "terminal", status: "idle", pid: 42),
                canTakeOver: false,
                failureMessage: "takeover failed"
            )
        ))
    }

    func testPhoneComposerAlignsWithSearchBarUntilKeyboardAppears() {
        XCTAssertEqual(PhoneComposerPresentation.collapsedHeight(lineHeight: 22), CompactBottomDockMetrics.controlSize)
        for (inset, margin): (CGFloat, CGFloat) in [(0, 8), (20, 28), (34, 38), (44, 44), (65, 73)] {
            let padding = PhoneComposerPresentation.dockBottomPadding(
                bottomSafeAreaInset: inset, isKeyboardVisible: false
            )
            XCTAssertGreaterThanOrEqual(padding, 0)
            XCTAssertEqual(inset + padding, margin)
        }
        // 会话详情输入栏与列表悬浮底栏底边距解耦：34pt 安全区下输入栏保持 38pt，列表底栏回落至 28pt。
        XCTAssertEqual(
            34 + CompactBottomDockMetrics.resolvedBottomPadding(bottomSafeAreaInset: 34, isSearchFocused: false),
            28
        )
        XCTAssertEqual(
            PhoneComposerPresentation.dockBottomPadding(bottomSafeAreaInset: 320, isKeyboardVisible: true),
            6
        )
    }

    func testPhoneConversationComposerBottomMarginAndBackdropCoverSafeArea() async throws {
        let suite = "PhoneComposerBottomMargin.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("dark", forKey: "appearance.theme.mode")
        let theme = ThemeStore(defaults: defaults)
        let appStore = makeIsolatedAppStore()
        let conversationStore = ConversationStore()
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore()
        )
        let project = AgentProject(id: "p-margin", name: "MarginProject", path: "/tmp/margin")
        let session = AgentSession(
            id: "s-margin",
            projectID: project.id,
            project: project.name,
            dir: project.path,
            title: "Margin Check",
            status: "history",
            source: "codex",
            runtimeProvider: "codex",
            resumeID: "s-margin",
            createdAt: Date(timeIntervalSince1970: 1_785_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_785_000_000),
            canAcceptDirectInput: true
        )
        sessionStore.projects = [project]
        sessionStore.sidebarProjects = [project]
        sessionStore.sessions = [session]
        sessionStore.selectedProjectID = project.id
        sessionStore.selectedSessionID = session.id

        for idx in 1...10 {
            conversationStore.appendUser("用户消息 \(idx)：检查底部安全区留白与底衬遮盖效果。", sessionID: session.id)
            conversationStore.applyAssistantDelta(
                AgentDelta(
                    text: "回复 \(idx)：这是一段较长的正文内容，用来确保列表充满屏幕并滚到输入栏后方，验证输入栏下方安全区不会透出未淡出的亮色文字。",
                    role: .assistant,
                    kind: .message
                ),
                metadata: AgentEventMetadata(
                    seq: Int64(idx),
                    sessionID: session.id,
                    turnID: "turn-\(idx)",
                    itemID: "reply-\(idx)",
                    messageID: nil,
                    clientMessageID: nil,
                    revision: 1,
                    createdAt: Date(timeIntervalSince1970: 1_785_000_000 + Double(idx * 60))
                ),
                fallbackSessionID: session.id
            )
        }

        let root = ConversationView()
            .environmentObject(sessionStore)
            .environmentObject(conversationStore)
            .environmentObject(theme)
            .environment(\.phoneConversationKeyboardVisible, false)
            .environment(\.phoneConversationDetailIsActive, true)
            .environment(\.horizontalSizeClass, .compact)
            .environment(\.colorScheme, .dark)
            .defaultAppStorage(defaults)

        let host = UIHostingController(rootView: root)
        host.additionalSafeAreaInsets = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        func findEditor(in view: UIView) -> CommandSubmitTextView? {
            if let input = view as? CommandSubmitTextView { return input }
            for child in view.subviews {
                if let found = findEditor(in: child) { return found }
            }
            return nil
        }

        let input = try XCTUnwrap(findEditor(in: host.view))
        let inputFrameInWindow = input.convert(input.bounds, to: window)
        // 单行输入胶囊垂直内边距 2pt：底边距屏底应落在 38pt（34pt 安全区 + 4pt 留白），而非旧的 21pt。
        let composerBottomEdge = inputFrameInWindow.maxY + PhoneComposerPresentation.verticalInset
        let distanceFromScreenBottom = window.bounds.maxY - composerBottomEdge
        XCTAssertEqual(distanceFromScreenBottom, 38, accuracy: 2.5)
        // 单行输入态下「+」作为独立 48pt 圆形按钮悬浮在输入胶囊左侧，输入框左沿为独立圆钮 + 间距 + 胶囊左内距让位。
        XCTAssertGreaterThan(
            inputFrameInWindow.minX,
            8 + PhoneComposerPresentation.standaloneAddButtonLeadingOffset(collapsedHeight: 48) + 8
        )

        // 把列表略微向上滚一点，让正文滑入输入栏与底部安全区后方，验证底部安全区采用轻透衰减而不是纯色遮挡。
        func findScrollView(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, !(scroll is UITextView), scroll.contentSize.height > scroll.bounds.height {
                return scroll
            }
            for child in view.subviews {
                if let found = findScrollView(in: child) { return found }
            }
            return nil
        }
        let scrollView = try XCTUnwrap(findScrollView(in: host.view))
        let maxOffsetY = max(0, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        scrollView.contentOffset.y = max(0, maxOffsetY - 120)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        // 轻透渐变底衬最底部不透明度低于 1.0，输入栏中段保持通透，下方安全区空隙不再用纯色完全挡住正文。
        let maxBackdropOpacity = try XCTUnwrap(ConversationView.translucentComposerBackdropStops.last?.opacity)
        XCTAssertLessThan(maxBackdropOpacity, 0.90)
        XCTAssertGreaterThan(maxBackdropOpacity, 0.50)

        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        let scale = image.scale
        let width = cgImage.width
        let height = cgImage.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // 采样底部安全区（距离底边 4pt..30pt）内所有像素：正文应经过柔和衰减但仍保持可见（高于纯深底色 19、低于刺眼原亮度）。
        let yStart = Int((window.bounds.maxY - 30) * scale)
        let yEnd = Int((window.bounds.maxY - 4) * scale)
        var maxLuminance = 0
        for y in max(0, yStart)..<min(height, yEnd) {
            for x in Int(24 * scale)..<Int((window.bounds.width - 24) * scale) {
                let offset = (y * width + x) * 4
                let lum = (Int(rgba[offset]) + Int(rgba[offset + 1]) + Int(rgba[offset + 2])) / 3
                if lum > maxLuminance { maxLuminance = lum }
            }
        }
        guard ConversationView.systemProvidesSoftScrollEdge, !UIAccessibility.isReduceTransparencyEnabled else {
            XCTAssertLessThan(maxLuminance, 45, "旧系统或降低透明度时安全区应为实色")
            return
        }
        XCTAssertGreaterThan(
            maxLuminance,
            40,
            "底部安全区空隙应保持轻透渐变并柔和透出滚动正文（实测最大亮度 \(maxLuminance)）"
        )
        XCTAssertLessThan(
            maxLuminance,
            145,
            "底部安全区空隙应经过柔和衰减，避免原始全亮正文在底边突兀露出（实测最大亮度 \(maxLuminance)）"
        )
    }

    func testPhoneComposerShowsSingleLineOnlyWhenIdleAndKeyboardIsHidden() {
        let draft = ComposerState()
        XCTAssertTrue(PhoneComposerPresentation.showsSingleLine(
            keyboardVisible: false, isEditing: false, isComposing: false, draft: draft
        ))
        XCTAssertFalse(PhoneComposerPresentation.showsSingleLine(
            keyboardVisible: nil, isEditing: false, isComposing: false, draft: draft
        ))
        XCTAssertFalse(PhoneComposerPresentation.showsSingleLine(
            keyboardVisible: false, isEditing: true, isComposing: false, draft: draft
        ))
        XCTAssertFalse(PhoneComposerPresentation.showsSingleLine(
            keyboardVisible: true, isEditing: false, isComposing: false, draft: draft
        ))
        XCTAssertFalse(PhoneComposerPresentation.showsSingleLine(
            keyboardVisible: false, isEditing: false, isComposing: true, draft: draft
        ))
    }

    func testPhoneComposerKeepsDraftAndAttachmentsExpandedAfterEditing() {
        var draft = ComposerState()
        draft.draft = "请先检查输入区。"
        XCTAssertFalse(PhoneComposerPresentation.showsSingleLine(
            keyboardVisible: false, isEditing: false, isComposing: false, draft: draft
        ))

        draft.draft = ""
        draft.addAttachment(.image(url: "data:image/jpeg;base64,AA==", detail: .auto))
        XCTAssertFalse(PhoneComposerPresentation.showsSingleLine(
            keyboardVisible: false, isEditing: false, isComposing: false, draft: draft
        ))

        draft.attachments.removeAll()
        draft.applyRealtimeVoiceTranscript("语音草稿")
        XCTAssertTrue(draft.voiceDraftNeedsReview)
        XCTAssertFalse(PhoneComposerPresentation.showsSingleLine(
            keyboardVisible: false, isEditing: false, isComposing: false, draft: draft
        ))

        draft.draft = ""
        XCTAssertTrue(PhoneComposerPresentation.showsSingleLine(
            keyboardVisible: false, isEditing: false, isComposing: false, draft: draft
        ))
    }

    func testPhoneComposerTrailingActionSwitchesBetweenVoiceSendAndStop() {
        XCTAssertEqual(
            PhoneComposerPresentation.trailingAction(canSubmitDraft: false, isStopPrimaryAction: false),
            .voice
        )
        XCTAssertEqual(
            PhoneComposerPresentation.trailingAction(canSubmitDraft: true, isStopPrimaryAction: false),
            .send
        )
        XCTAssertEqual(
            PhoneComposerPresentation.trailingAction(canSubmitDraft: false, isStopPrimaryAction: true),
            .stop
        )
        XCTAssertEqual(
            PhoneComposerPresentation.trailingAction(canSubmitDraft: true, isStopPrimaryAction: true),
            .stop
        )
    }

    func testPhoneComposerContextualPlaceholderIncludesWorkspaceNameOnlyInDefaultPhoneMode() {
        let fallback = L10n.text("ui.enter_tasks_or_follow_up_instructions")
        XCTAssertEqual(
            PhoneComposerPresentation.contextualPlaceholder(
                defaultPlaceholder: fallback,
                targetName: "mimi-remote",
                usesContextualPrompt: true
            ),
            L10n.format("ui.ask_context_value", "mimi-remote")
        )
        XCTAssertEqual(
            PhoneComposerPresentation.contextualPlaceholder(
                defaultPlaceholder: fallback,
                targetName: "   ",
                usesContextualPrompt: true
            ),
            fallback
        )
        XCTAssertEqual(
            PhoneComposerPresentation.contextualPlaceholder(
                defaultPlaceholder: fallback,
                targetName: "mimi-remote",
                usesContextualPrompt: false
            ),
            fallback,
            "iPad 或计划/目标/运行引导态应继续沿用对应模式占位提示"
        )
    }

    func testPhoneKeyboardVisibilityFiltersHardwareBarAndOffscreenFrames() {
        let portraitScreen = CGRect(x: 0, y: 0, width: 393, height: 852)
        // 正常软键盘（高 336pt）占用屏幕底部。
        XCTAssertTrue(PhoneKeyboardVisibility.isSoftKeyboardOccupyingBottom(
            screenBounds: portraitScreen,
            keyboardEndFrame: CGRect(x: 0, y: 516, width: 393, height: 336)
        ))
        // 外接硬件键盘细长快捷栏（<= 64pt）不视为软键盘遮挡。
        XCTAssertFalse(PhoneKeyboardVisibility.isSoftKeyboardOccupyingBottom(
            screenBounds: portraitScreen,
            keyboardEndFrame: CGRect(x: 0, y: 797, width: 393, height: 55)
        ))
        // 键盘完全收起到屏幕外。
        XCTAssertFalse(PhoneKeyboardVisibility.isSoftKeyboardOccupyingBottom(
            screenBounds: portraitScreen,
            keyboardEndFrame: CGRect(x: 0, y: 852, width: 393, height: 336)
        ))
        // 横屏软键盘。
        let landscapeScreen = CGRect(x: 0, y: 0, width: 852, height: 393)
        XCTAssertTrue(PhoneKeyboardVisibility.isSoftKeyboardOccupyingBottom(
            screenBounds: landscapeScreen,
            keyboardEndFrame: CGRect(x: 0, y: 173, width: 852, height: 220)
        ))
    }

    func testPhoneApprovalCardUsesMeasuredHeightsAndCollapsesWhenTight() {
        // 标准竖屏 + 单行输入框（~52pt）：正常展开并限高在 240pt 以内。
        let portraitSingleLine = PhoneApprovalCardLayout.maximumCardHeight(
            availableDetailHeight: 652,
            measuredComposerHeight: 52,
            keyboardVisible: false
        )
        XCTAssertGreaterThanOrEqual(portraitSingleLine, PhoneApprovalCardLayout.minimumExpandedHeight)
        XCTAssertLessThanOrEqual(portraitSingleLine, PhoneApprovalCardLayout.maximumExpandedHeight)
        XCTAssertEqual(
            PhoneApprovalCardLayout.displayMode(
                maximumHeight: portraitSingleLine,
                isManuallyCollapsed: false,
                keyboardVisible: false,
                isAccessibilitySize: false
            ),
            .expanded(maxHeight: portraitSingleLine)
        )

        // 小屏 + 多行展开输入框（220pt）：剩余空间不足 156pt，直接折叠成摘要条进审批面板，不硬保留最小高度。
        let tightSmallPhone = PhoneApprovalCardLayout.maximumCardHeight(
            availableDetailHeight: 540,
            measuredComposerHeight: 220,
            keyboardVisible: false
        )
        XCTAssertLessThan(tightSmallPhone, PhoneApprovalCardLayout.minimumExpandedHeight)
        XCTAssertEqual(
            PhoneApprovalCardLayout.displayMode(
                maximumHeight: tightSmallPhone,
                isManuallyCollapsed: false,
                keyboardVisible: false,
                isAccessibilitySize: false
            ),
            .collapsedToSheetSummary
        )

        // 键盘弹起时临时折叠，键盘收起后不覆盖用户手动折叠状态。
        let keyboardMaxHeight = PhoneApprovalCardLayout.maximumCardHeight(
            availableDetailHeight: 652,
            measuredComposerHeight: 110,
            keyboardVisible: true
        )
        XCTAssertEqual(keyboardMaxHeight, 0)
        XCTAssertEqual(
            PhoneApprovalCardLayout.displayMode(
                maximumHeight: keyboardMaxHeight,
                isManuallyCollapsed: false,
                keyboardVisible: true,
                isAccessibilitySize: false
            ),
            .collapsedToInlineSummary
        )
        XCTAssertEqual(
            PhoneApprovalCardLayout.displayMode(
                maximumHeight: portraitSingleLine,
                isManuallyCollapsed: true,
                keyboardVisible: false,
                isAccessibilitySize: false
            ),
            .collapsedToInlineSummary
        )

        // 辅助功能大字号直接走摘要条并由审批面板承载完整交互。
        XCTAssertEqual(
            PhoneApprovalCardLayout.displayMode(
                maximumHeight: portraitSingleLine,
                isManuallyCollapsed: false,
                keyboardVisible: false,
                isAccessibilitySize: true
            ),
            .collapsedToSheetSummary
        )
    }

    func testPhoneComposerKeepsEditorDraftAndSelectionWhileChangingScaleAndKeyboard() throws {
        let suite = "PhoneComposerScale.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let session = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore()
        )

        func root(keyboard: Bool) -> some View {
            ComposerView(availableWidth: 374)
                .environmentObject(session)
                .environmentObject(theme)
                .environment(\.phoneConversationKeyboardVisible, keyboard)
                .environment(\.horizontalSizeClass, .compact)
                .defaultAppStorage(defaults)
                .frame(width: 374, height: 360)
        }
        func editor(in view: UIView) -> CommandSubmitTextView? {
            if let input = view as? CommandSubmitTextView { return input }
            for child in view.subviews {
                if let input = editor(in: child) { return input }
            }
            return nil
        }

        theme.setFontScale(1)
        let host = UIHostingController(rootView: root(keyboard: false))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 374, height: 360)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        let input = try XCTUnwrap(editor(in: host.view))
        XCTAssertEqual(try XCTUnwrap(input.font).pointSize, 16, accuracy: 0.01)
        host.rootView = root(keyboard: true)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        XCTAssertTrue(editor(in: host.view) === input)

        let draft = "继续🧩修复中文草稿"
        let selection = (draft as NSString).range(of: "修复中文")
        input.text = draft
        input.delegate?.textViewDidChange?(input)
        input.selectedRange = selection
        for (scale, keyboard) in [(1.35, true), (1.0, false)] {
            theme.setFontScale(scale)
            host.rootView = root(keyboard: keyboard)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            let current = try XCTUnwrap(editor(in: host.view))
            XCTAssertTrue(current === input)
            XCTAssertEqual(try XCTUnwrap(current.font).pointSize, 16 * CGFloat(scale), accuracy: 0.01)
            XCTAssertEqual(current.text, draft)
            XCTAssertEqual(current.selectedRange, selection)
        }
    }

    func testComposerKeepsVisibleCaretAfterSidebarReflow() async throws {
        try await withResizingComposer { input in
            let draft = input.text ?? ""
            let length = (draft as NSString).length
            for location in [length, length * 2 / 3] {
                input.frame.size = CGSize(width: 844, height: 271)
                input.selectedRange = NSRange(location: location, length: 0)
                input.layoutIfNeeded()
                let position = try XCTUnwrap(input.selectedTextRange?.end)
                let initial = input.caretRect(for: position)
                let bottom = max(0, input.contentSize.height - input.bounds.height)
                input.setContentOffset(CGPoint(x: 0, y: min(bottom, max(0, initial.maxY - 255))), animated: false)
                input.layoutIfNeeded()
                XCTAssertTrue(input.bounds.contains(input.caretRect(for: position)))

                input.frame.size = CGSize(width: 594, height: 300)
                input.layoutIfNeeded()
                await Task.yield()
                input.layoutIfNeeded()
                let caret = input.caretRect(for: try XCTUnwrap(input.selectedTextRange?.end))
                XCTAssertGreaterThanOrEqual(caret.minY, input.bounds.minY - 1)
                XCTAssertLessThanOrEqual(caret.maxY, input.bounds.maxY + 1)
                XCTAssertEqual(input.selectedRange, NSRange(location: location, length: 0))
                XCTAssertEqual(input.text, draft)
                XCTAssertTrue(input.isFirstResponder)
            }
        }
    }

    func testComposerSidebarReflowRespectsReadingPositionAndSelection() async throws {
        try await withResizingComposer { input in
            let length = (input.text as NSString).length
            for selection in [
                NSRange(location: length, length: 0),
                NSRange(location: length - 15, length: 12)
            ] {
                input.frame.size = CGSize(width: 844, height: 271)
                input.selectedRange = selection
                input.layoutIfNeeded()
                input.setContentOffset(.zero, animated: false)
                input.layoutIfNeeded()
                let position = try XCTUnwrap(input.selectedTextRange?.end)
                XCTAssertGreaterThan(input.caretRect(for: position).minY, input.bounds.maxY)
                input.frame.size = CGSize(width: 594, height: 300)
                input.layoutIfNeeded()
                await Task.yield()
                input.layoutIfNeeded()
                XCTAssertEqual(input.selectedRange, selection)
                XCTAssertLessThanOrEqual(abs(input.contentOffset.y + input.adjustedContentInset.top), 1)
            }
        }
    }

    func testComposerReflowPreservesMarkedTextAndRepeatedCaretChanges() async throws {
        try await withResizingComposer { input in
            let draft = input.text ?? ""
            input.selectedRange = NSRange(location: (draft as NSString).length, length: 0)
            input.layoutIfNeeded()
            let end = try XCTUnwrap(input.selectedTextRange?.end)
            input.contentOffset.y = max(0, input.caretRect(for: end).maxY - 255)
            input.layoutIfNeeded()
            XCTAssertTrue(input.bounds.contains(input.caretRect(for: end)))
            for width in [594, 844, 594, 844] {
                input.bounds.size.width = CGFloat(width)
                input.layoutIfNeeded()
                await Task.yield()
                input.layoutIfNeeded()
                let caret = input.caretRect(for: try XCTUnwrap(input.selectedTextRange?.end))
                XCTAssertTrue(input.bounds.insetBy(dx: -1, dy: -1).contains(caret), "caret \(caret) outside \(input.bounds)")
                XCTAssertEqual(input.text, draft)
            }

            input.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0))
            let marked = try XCTUnwrap(input.markedTextRange)
            XCTAssertEqual(input.text(in: marked), "pin")
            let selection = input.selectedRange
            input.frame.size.width = 594
            input.layoutIfNeeded()
            await Task.yield()
            XCTAssertEqual(input.text(in: try XCTUnwrap(input.markedTextRange)), "pin")
            XCTAssertEqual(input.selectedRange, selection)
            XCTAssertEqual(input.text, draft + "pin")
            XCTAssertTrue(input.isFirstResponder)
            input.unmarkText()
        }
    }

    private func withResizingComposer(
        _ check: (CommandSubmitTextView) async throws -> Void
    ) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        let input = CommandSubmitTextView(frame: CGRect(x: 0, y: 100, width: 844, height: 271))
        input.font = .systemFont(ofSize: 18)
        input.textContainer.lineFragmentPadding = 0
        input.text = String(repeating: "输入到这里继续编辑长草稿", count: 100)
        controller.view.addSubview(input)
        window.makeKeyAndVisible()
        defer {
            input.resignFirstResponder()
            window.isHidden = true
        }
        XCTAssertTrue(input.becomeFirstResponder())
        input.layoutIfNeeded()
        try await check(input)
    }

    func testTabletComposerRetainsEditorAcrossSplitAndContentSizeChanges() throws {
        let suite = "TabletComposerSplit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore()
        )
        var session = makeSession(
            id: "split", projectID: "draft", title: "中文草稿", status: "completed", source: "codex"
        )
        store.sessionsByID[session.id] = session
        store.selectedSessionID = session.id
        store.sessionControlStateByID[session.id] = .takenOver

        func root(width: CGFloat, type: DynamicTypeSize) -> some View {
            ComposerView(availableWidth: width)
                .environmentObject(store)
                .environmentObject(theme)
                .environment(\.dynamicTypeSize, type)
                .environment(\.horizontalSizeClass, width < 600 ? .compact : .regular)
                .defaultAppStorage(defaults)
                .frame(width: width, height: 400)
        }

        func editor(in view: UIView) -> CommandSubmitTextView? {
            if let input = view as? CommandSubmitTextView { return input }
            for child in view.subviews {
                if let input = editor(in: child) { return input }
            }
            return nil
        }

        let host = UIHostingController(rootView: root(width: 712, type: .large))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 712, height: 400)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        let input = try XCTUnwrap(editor(in: host.view))
        XCTAssertTrue(input.becomeFirstResponder())
        let draft = "继续🧩修复中文草稿"
        let selection = (draft as NSString).range(of: "修复中文")
        input.text = draft
        input.delegate?.textViewDidChange?(input)
        input.selectedRange = selection

        let cases: [(CGFloat, DynamicTypeSize)] = [
            (534, .large), (534, .accessibility2), (359, .large), (712, .large)
        ]
        for (width, type) in cases {
            session.status = width < 600 ? "running" : "completed"
            session.activeTurnID = width < 600 ? "turn" : nil
            store.sessionsByID[session.id] = session
            theme.setFontScale(width < 600 ? 1.35 : 1)
            window.frame.size.width = width
            host.rootView = root(width: width, type: type)
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            let current = try XCTUnwrap(editor(in: host.view))
            XCTAssertTrue(current === input)
            XCTAssertTrue(current.isFirstResponder)
            let size = try XCTUnwrap(current.font).pointSize
            let appSize = CGFloat(theme.fontScale) * ConversationMetrics.bodySize
            if type.isAccessibilitySize {
                XCTAssertGreaterThan(size, appSize)
            } else {
                XCTAssertEqual(size, appSize, accuracy: 0.01)
            }
            XCTAssertEqual(current.text, draft)
            XCTAssertEqual(current.selectedRange, selection)
        }

        input.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0))
        XCTAssertNotNil(input.markedTextRange)
        host.rootView = root(width: 359, type: .large)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        XCTAssertTrue(editor(in: host.view) === input)
        XCTAssertNotNil(input.markedTextRange)
        input.unmarkText()
        input.resignFirstResponder()
    }

    func testComposerCancelsStaleHeightAfterImmediateResize() async {
        var heights: [CGFloat] = []
        let parent = makeComposerTextView(
            text: .constant("中文"), focusRequestID: .constant(nil),
            onContentHeightChange: { heights.append($0) }
        )
        let coordinator = parent.makeCoordinator()
        let input = CommandSubmitTextView()
        func report(_ height: CGFloat) {
            input.contentSize = CGSize(width: 360, height: height)
            coordinator.reportContentHeight(for: input)
        }
        func flushMainQueue() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        report(85)
        await flushMainQueue()
        XCTAssertEqual(heights, [85])
        report(140)
        report(85)
        await flushMainQueue()
        XCTAssertEqual(heights, [85], "窗口迅速恢复原宽度时不应回写临时高度")
        report(112)
        await flushMainQueue()
        XCTAssertEqual(heights, [85, 112])
    }

    func testCompactComposerToolbarRendersWithoutGenericMetadataStackOverflow() throws {
        let defaultsSuite = "CompactComposerToolbarTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defaults.removePersistentDomain(forName: defaultsSuite)
        defer {
            defaults.removePersistentDomain(forName: defaultsSuite)
        }

        let conversationStore = ConversationStore()
        let sessionStore = SessionStore(
            appStore: AppStore(
                defaults: defaults,
                tokenStore: TokenStore(keychain: TestKeychainOperations())
            ),
            conversationStore: conversationStore,
            logStore: LogStore()
        )
        let runningSession = makeSession(
            id: "compact-toolbar-running",
            projectID: "compact-toolbar-project",
            title: "紧凑工具栏回归",
            status: "running",
            source: "codex",
            activeTurnID: "compact-toolbar-turn"
        )
        sessionStore.sessionsByID[runningSession.id] = runningSession
        sessionStore.selectedSessionID = runningSession.id
        sessionStore.sessionControlStateByID[runningSession.id] = .takenOver
        let themeStore = ThemeStore(defaults: defaults)
        let rootView: (CGFloat, CGFloat) -> AnyView = { width, height in
            AnyView(
                ComposerView(availableWidth: width)
                    .environmentObject(sessionStore)
                    .environmentObject(themeStore)
                    .environment(\.horizontalSizeClass, .compact)
                    .defaultAppStorage(defaults)
                    .frame(width: width, height: height)
            )
        }
        let host = UIHostingController(rootView: rootView(320, 520))

        // 同一个 Host 反复切换窄/宽与横竖尺寸，覆盖模型标题显隐和旋转后的重建。
        let layoutScenarios: [(width: CGFloat, height: CGFloat)] = [
            (320, 520),
            (390, 360),
            (667, 300),
            (390, 360)
        ]
        for (width, height) in layoutScenarios {
            host.rootView = rootView(width, height)
            host.view.frame = CGRect(x: 0, y: 0, width: width, height: height)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            XCTAssertGreaterThan(host.sizeThatFits(in: CGSize(width: width, height: height)).height, 0)
        }

        // 运行态会增加“排队/引导”菜单；完成态移除它。来回切换验证两个泛型分支
        // 都只通过浅层 shell 构建，不会再次把巨大 Menu 类型聚合进同一栈帧。
        var completedSession = runningSession
        completedSession.status = SessionStatus.completed.rawValue
        completedSession.activeTurnID = nil
        for session in [completedSession, runningSession, completedSession, runningSession] {
            sessionStore.sessionsByID[session.id] = session
            host.rootView = rootView(390, 360)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            XCTAssertGreaterThan(host.sizeThatFits(in: CGSize(width: 390, height: 360)).height, 0)
        }

        XCTAssertGreaterThan(host.view.bounds.width, 0)
    }

    /// gh-408：iPad 上权限菜单与 Skill 放得下时不能套在 UIScrollView 里。
    /// UIScrollView 默认 delaysContentTouches，会把系统菜单的触摸按下推迟约 150ms，
    /// 让权限入口每次点击都比同排的模型、选项按钮慢一拍；只有溢出时才允许回退到横向滚动。
    /// #835：中、宽档的 Skill / 权限平铺在上下文行，放得下时不能套进 UIScrollView（gh-408 触摸延迟）；
    /// 窄档整行不出现，权限收进「选项」，也就不会有菜单被横向滚动包住。
    func testIPadContextControlsStayFlatWhenWideAndLeaveTheRowWhenNarrow() throws {
        guard UIDevice.current.userInterfaceIdiom != .phone else {
            throw XCTSkip("只在 iPad 目标上托管验证")
        }
        let defaultsSuite = "ComposerContextControlsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defaults.removePersistentDomain(forName: defaultsSuite)
        defer {
            defaults.removePersistentDomain(forName: defaultsSuite)
        }

        let sessionStore = SessionStore(
            appStore: AppStore(
                defaults: defaults,
                tokenStore: TokenStore(keychain: TestKeychainOperations())
            ),
            conversationStore: ConversationStore(),
            logStore: LogStore()
        )
        let session = makeSession(
            id: "context-controls-session",
            projectID: "context-controls-project",
            title: "上下文控件回归",
            status: "completed",
            source: "codex"
        )
        sessionStore.sessionsByID[session.id] = session
        sessionStore.selectedSessionID = session.id
        sessionStore.sessionControlStateByID[session.id] = .takenOver
        let themeStore = ThemeStore(defaults: defaults)
        let windowScene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )

        func menuButtonsInsideScrollViews(hostedAt width: CGFloat) -> (menuButtons: Int, insideScrollView: Int) {
            let host = UIHostingController(
                rootView: ComposerView(availableWidth: width)
                    .environmentObject(sessionStore)
                    .environmentObject(themeStore)
                    .environment(\.horizontalSizeClass, .regular)
                    .defaultAppStorage(defaults)
                    .frame(width: width, height: 360)
            )
            let window = UIWindow(windowScene: windowScene)
            window.frame = CGRect(x: 0, y: 0, width: width, height: 360)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            host.view.frame = window.bounds
            host.view.layoutIfNeeded()

            // SwiftUI Menu 由 UIKit 按钮承载；只有它会吃到 UIScrollView 的触摸延迟。
            var menuButtons = 0
            var insideScrollView = 0
            func walk(_ view: UIView) {
                if view is UIButton {
                    menuButtons += 1
                    var ancestor = view.superview
                    while let current = ancestor, current !== host.view {
                        if current is UIScrollView {
                            insideScrollView += 1
                            break
                        }
                        ancestor = current.superview
                    }
                }
                view.subviews.forEach(walk)
            }
            walk(host.view)
            return (menuButtons, insideScrollView)
        }

        let wide = menuButtonsInsideScrollViews(hostedAt: 744)
        XCTAssertGreaterThan(wide.menuButtons, 0, "iPad Composer 应至少承载一个系统菜单按钮")
        XCTAssertEqual(wide.insideScrollView, 0, "放得下时权限菜单不能套在 UIScrollView 里")

        let narrow = menuButtonsInsideScrollViews(hostedAt: 200)
        XCTAssertGreaterThan(narrow.menuButtons, 0, "窄档工具栏仍有「选项」等系统菜单按钮")
        XCTAssertEqual(narrow.insideScrollView, 0, "窄档没有上下文行，权限进「选项」，不应再出现被横向滚动包住的菜单")
    }

    func testIPadComposerDefaultsExpandedAndExplicitCollapseUsesSingleRow() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("该布局回归仅在 iPad 目标上验证")
        }

        let defaultsSuite = "IPadComposerCollapseTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defaults.removePersistentDomain(forName: defaultsSuite)
        defer {
            defaults.removePersistentDomain(forName: defaultsSuite)
        }

        let conversationStore = ConversationStore()
        let sessionStore = SessionStore(
            appStore: AppStore(
                defaults: defaults,
                tokenStore: TokenStore(keychain: TestKeychainOperations())
            ),
            conversationStore: conversationStore,
            logStore: LogStore()
        )
        let session = makeSession(
            id: "ipad-composer-collapse",
            projectID: "ipad-composer-project",
            title: "iPad Composer 收起回归",
            status: SessionStatus.completed.rawValue,
            source: "local"
        )
        sessionStore.sessionsByID[session.id] = session
        sessionStore.selectedSessionID = session.id
        let themeStore = ThemeStore(defaults: defaults)

        let measuredHeight: (Bool?) -> CGFloat = { initiallyCollapsed in
            let host = UIHostingController(
                rootView: AnyView(
                    ComposerView(
                        availableWidth: 900,
                        initialComposerCollapsed: initiallyCollapsed
                    )
                    .environmentObject(sessionStore)
                    .environmentObject(themeStore)
                    .environment(\.horizontalSizeClass, .regular)
                    .defaultAppStorage(defaults)
                    .frame(width: 900)
                )
            )
            host.view.frame = CGRect(x: 0, y: 0, width: 900, height: 1_000)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            return host.sizeThatFits(in: CGSize(width: 900, height: 1_000)).height
        }

        // 两个独立 Host 避免 SwiftUI 在替换同类型根视图时复用上一棵树的 @State，
        // 同时用 nil 覆盖生产默认值，确认 iPad 首次进入仍然保持展开。
        let expandedHeight = measuredHeight(nil)
        let collapsedHeight = measuredHeight(true)

        XCTAssertGreaterThan(expandedHeight, collapsedHeight)
        XCTAssertGreaterThanOrEqual(collapsedHeight, 60, "收起态必须保留 44pt 触控行和卡片内边距")
        XCTAssertLessThanOrEqual(collapsedHeight, 72, "收起态加上 Composer 既有固定间距后仍只能占一行")
    }

    func testComposerRetiredTextViewDropsLateInputMethodCallbacks() {
        var boundText = ""
        var focusRequestID: UUID?
        let bridge = ComposerTextSubmitBridge()
        let representable = ComposerTextView(
            text: Binding(
                get: { boundText },
                set: { boundText = $0 }
            ),
            submitBridge: bridge,
            font: .preferredFont(forTextStyle: .body),
            textColor: .label,
            tintColor: .systemBlue,
            externalTextRevision: 0,
            focusRequestID: Binding(
                get: { focusRequestID },
                set: { focusRequestID = $0 }
            ),
            minHeight: 72,
            maxHeight: 220,
            onSubmit: { true },
            onContentHeightChange: { _ in },
            onCompositionStateChange: { _ in },
            onVoiceShortcutPressChanged: { _ in },
            skillAutocompleteActive: false,
            onSkillQueryChange: { _ in },
            onSkillAutocompleteMove: { _ in },
            onSkillAutocompleteCommit: {},
            onSkillAutocompleteDismiss: {}
        )
        let coordinator = representable.makeCoordinator()
        let textView = CommandSubmitTextView()
        textView.delegate = coordinator
        textView.onRetireFromComposer = { coordinator.retireFromComposer() }
        textView.text = String(repeating: "很长的中文正文", count: 80)
        bridge.attach(textView)

        // 模拟 iPhone 发送后清空附件并折叠输入卡，再由输入法补发旧文本回调。
        boundText = ""
        bridge.prepareForRemoval(text: "")
        XCTAssertTrue(textView.isRetiredFromComposer)
        XCTAssertNil(bridge.snapshotForSubmit(), "折叠态重试不能再读取已退休编辑器")
        textView.text = "迟到的输入法旧文本"
        coordinator.textViewDidChange(textView)
        coordinator.textViewDidChangeSelection(textView)
        coordinator.textViewDidEndEditing(textView)

        XCTAssertEqual(boundText, "", "已退休编辑器的迟到回调不能复活已发送正文")
    }

    func testComposerCoordinatorDropsDelegateWritesDuringSwiftUISynchronization() {
        var boundText = "SwiftUI 草稿"
        var focusRequestID: UUID?
        let representable = makeComposerTextView(
            text: Binding(
                get: { boundText },
                set: { boundText = $0 }
            ),
            focusRequestID: Binding(
                get: { focusRequestID },
                set: { focusRequestID = $0 }
            )
        )
        let coordinator = representable.makeCoordinator()
        let textView = CommandSubmitTextView()
        textView.text = "UIKit 系统同步"

        coordinator.performSwiftUISynchronization {
            coordinator.textViewDidChange(textView)
            coordinator.textViewDidChangeSelection(textView)
            coordinator.textViewDidEndEditing(textView)
        }

        XCTAssertFalse(coordinator.isSynchronizingFromSwiftUI)
        XCTAssertEqual(boundText, "SwiftUI 草稿", "SwiftUI 更新事务中的 delegate 回调不能反向写 Binding")
    }

    func testComposerCoordinatorPublishesRealUserInputOutsideSwiftUISynchronization() {
        var boundText = ""
        var focusRequestID: UUID?
        let representable = makeComposerTextView(
            text: Binding(
                get: { boundText },
                set: { boundText = $0 }
            ),
            focusRequestID: Binding(
                get: { focusRequestID },
                set: { focusRequestID = $0 }
            )
        )
        let coordinator = representable.makeCoordinator()
        let textView = CommandSubmitTextView()
        textView.text = "真实用户输入"

        coordinator.textViewDidChange(textView)

        XCTAssertEqual(boundText, "真实用户输入", "保护期外的真实输入仍需立即写回草稿")
    }

    func testComposerCoordinatorCoalescesSkillQueryToLatestInput() async {
        var boundText = ""
        var focusRequestID: UUID?
        var reportedQueries: [String?] = []
        let reported = expectation(description: "只发布最新 Skill 查询")
        let representable = makeComposerTextView(
            text: Binding(
                get: { boundText },
                set: { boundText = $0 }
            ),
            focusRequestID: Binding(
                get: { focusRequestID },
                set: { focusRequestID = $0 }
            ),
            onSkillQueryChange: { query in
                reportedQueries.append(query?.query)
                reported.fulfill()
            }
        )
        let coordinator = representable.makeCoordinator()
        let textView = CommandSubmitTextView()

        textView.text = "$a"
        textView.selectedRange = NSRange(location: 2, length: 0)
        coordinator.textViewDidChange(textView)
        textView.text = "$apple"
        textView.selectedRange = NSRange(location: 6, length: 0)
        coordinator.textViewDidChange(textView)

        XCTAssertTrue(reportedQueries.isEmpty, "Skill 查询不能在 UIKit delegate 调用栈里同步发布")
        await fulfillment(of: [reported], timeout: 1)
        XCTAssertEqual(reportedQueries, ["apple"])
    }

    func testComposerSubmissionRevisionProtectsNextDraftWithImage() throws {
        var composerState = ComposerState()
        composerState.draft = String(repeating: "长文本", count: 120)
        composerState.addAttachment(.image(url: "data:image/jpeg;base64,AA==", detail: .auto))

        let submitted = try XCTUnwrap(composerState.takeDraftForSubmit(isLoading: false))

        XCTAssertTrue(composerState.canRestore(submitted), "用户尚未继续编辑时允许恢复明确失败的发送")
        composerState.draft = "发送期间输入的下一条消息"
        XCTAssertFalse(composerState.canRestore(submitted), "迟到失败回调不能覆盖下一条草稿")
        XCTAssertEqual(composerState.draft, "发送期间输入的下一条消息")
        XCTAssertTrue(composerState.attachments.isEmpty)
    }

    func testPendingUserInputDraftBuildsStableSingleMultiAndFreeformPayload() {
        let single = AgentUserInputQuestion(
            id: "strategy",
            header: "策略",
            question: "选择一种策略",
            isOther: false,
            isSecret: false,
            options: [
                AgentUserInputOption(label: "快速", description: nil),
                AgentUserInputOption(label: "稳妥", description: nil)
            ]
        )
        let multiple = AgentUserInputQuestion(
            id: "checks",
            header: "检查项",
            question: "选择需要执行的检查",
            isOther: true,
            isSecret: false,
            options: [
                AgentUserInputOption(label: "单测", description: nil),
                AgentUserInputOption(label: "快照", description: nil),
                AgentUserInputOption(label: "真机", description: nil)
            ],
            multiSelect: true
        )
        let request = AgentUserInputRequest(
            id: "request-1",
            threadID: "thread-1",
            turnID: "turn-1",
            itemID: "item-1",
            questions: [single, multiple]
        )
        var draft = PendingUserInputDraft()

        XCTAssertFalse(draft.canSubmit(request))
        draft.toggleOption("快速", for: single)
        draft.toggleOption("稳妥", for: single)
        draft.toggleOption("快照", for: multiple)
        draft.toggleOption("单测", for: multiple)
        draft.setFreeformAnswer("  弱网  ", for: multiple.id)

        XCTAssertTrue(draft.canSubmit(request))
        XCTAssertEqual(draft.answerPayload(for: request)[single.id], ["稳妥"])
        XCTAssertEqual(draft.answerPayload(for: request)[multiple.id], ["单测", "快照", "弱网"])

        draft.toggleOption("快照", for: multiple)
        XCTAssertEqual(draft.answerPayload(for: request)[multiple.id], ["单测", "弱网"])
    }

    func testPendingUserInputFormStatePreservesSameRequestAndResetsDifferentThreadRequest() {
        var state = PendingUserInputFormState()
        let question = AgentUserInputQuestion(
            id: "scope",
            header: "范围",
            question: "选择范围",
            isOther: false,
            isSecret: false,
            options: [AgentUserInputOption(label: "当前会话", description: nil)]
        )

        state.activate("thread-a:request-1")
        state.draft.toggleOption("当前会话", for: question)
        let savedDraft = state.draft
        state.activate("thread-a:request-1")
        XCTAssertEqual(state.draft, savedDraft, "关闭并重新打开同一请求时必须保留答案")

        var recreatedState = state
        XCTAssertFalse(
            recreatedState.resetIfSessionChanged(from: nil, to: "thread-a"),
            "横竖屏重建时没有 previous session，不能把它误判成会话切换"
        )
        XCTAssertEqual(recreatedState.draft, savedDraft, "View 重建后应从 SessionStore 内存缓存恢复答案")

        XCTAssertTrue(recreatedState.resetIfSessionChanged(from: "thread-a", to: "thread-b"))
        XCTAssertEqual(recreatedState.draft, PendingUserInputDraft(), "真正切换会话时必须清理旧答案")

        state.activate("thread-b:request-1")
        XCTAssertEqual(state.draft, PendingUserInputDraft(), "相同 request ID 出现在另一 thread 时不能继承旧答案")
        XCTAssertEqual(state.activePresentationID, "thread-b:request-1")

        state.resetForSessionChange()
        XCTAssertNil(state.activePresentationID)
        XCTAssertEqual(state.draft, PendingUserInputDraft())
    }

    func testTerminalTurnClearsMcpFormAndReattachDoesNotReplayIt() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        // 生产路径在 connectForEvents 成功后才回放，此时必有权威快照；没有快照时 stateOnly
        // 不从旧事件推断生命周期，也就不会补终态。
        await runtime.handle(CodexAppServerNotification(
            method: "thread/started",
            params: .object(["thread": .object([
                "id": .string("thr_terminal_form"),
                "cwd": .string("/tmp/terminal-form"),
                "name": .string("Terminal form"),
                "status": .object(["type": .string("idle")]),
                "source": .string("appServer")
            ])])
        ))
        let request = CodexAppServerServerRequest(
            id: .string("mcp-terminal-form"),
            method: "mcpServer/elicitation/request",
            params: .object([
                "threadId": .string("thr_terminal_form"),
                "turnId": .string("turn_terminal_form"),
                "serverName": .string("linear"),
                "mode": .string("form"),
                "message": .string("请选择目标状态"),
                "requestedSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "state": .object([
                            "type": .string("string"),
                            "enum": .array([.string("Todo"), .string("Done")])
                        ])
                    ])
                ])
            ])
        )

        await runtime.handle(request)
        let livePending = await runtime.pendingInteractionEvents(sessionID: "thr_terminal_form")
        XCTAssertTrue(livePending.contains {
            if case .userInputRequest(let input, _) = $0 {
                return input.id == "mcp-terminal-form"
            }
            return false
        })

        await runtime.handle(CodexAppServerNotification(
            method: "turn/completed",
            params: .object([
                "threadId": .string("thr_terminal_form"),
                "turnId": .string("turn_terminal_form")
            ])
        ))
        // terminal 之后迟到的 resolved 也不能再投影“恢复为 running”。
        await runtime.handle(CodexAppServerNotification(
            method: "serverRequest/resolved",
            params: .object([
                "threadId": .string("thr_terminal_form"),
                "turnId": .string("turn_terminal_form"),
                "requestId": .string("mcp-terminal-form")
            ])
        ))

        let pendingAfterTerminal = await runtime.pendingInteractionEvents(sessionID: "thr_terminal_form")
        XCTAssertTrue(pendingAfterTerminal.isEmpty)

        // 模拟切页后重新订阅：backlog 只应包含终态，不得重新投递旧 MCP form。
        let reattached = await runtime.attachEvents(
            sessionID: "thr_terminal_form",
            replayPolicy: .stateOnly
        )
        // 结束测试生产端后排空已入队事件，不依赖 Runtime 是否需要额外的 session 快照。
        await runtime.finishAttachedEventStreams()
        var replayed: [AgentEvent] = []
        for await event in reattached {
            replayed.append(event)
        }
        reattached.cancel()
        XCTAssertFalse(replayed.contains {
            if case .userInputRequest = $0 {
                return true
            }
            return false
        })
        XCTAssertTrue(replayed.contains {
            if case .turnCompleted(let metadata) = $0 {
                return metadata.sessionID == "thr_terminal_form"
            }
            return false
        })
    }

    func testRetryableErrorKeepsPendingMcpFormsUntilTerminalError() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        func request(_ id: String) -> CodexAppServerServerRequest {
            CodexAppServerServerRequest(
                id: .string(id),
                method: "mcpServer/elicitation/request",
                params: .object([
                    "threadId": .string("thr_retryable_error"),
                    "turnId": .string("turn_retryable_error"),
                    "serverName": .string("linear"),
                    "mode": .string("form"),
                    "message": .string("请选择重试后的操作"),
                    "requestedSchema": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "choice": .object([
                                "type": .string("string"),
                                "enum": .array([.string("one"), .string("two")])
                            ])
                        ])
                    ])
                ])
            )
        }

        await runtime.handle(request("mcp-before-retry"))
        await runtime.handle(CodexAppServerNotification(
            method: "error",
            params: .object([
                "threadId": .string("thr_retryable_error"),
                "turnId": .string("turn_retryable_error"),
                "willRetry": .bool(true),
                "error": .object(["message": .string("temporary failure")])
            ])
        ))
        await runtime.handle(request("mcp-after-retry"))

        let pendingAfterRetry = await runtime.pendingInteractionEvents(sessionID: "thr_retryable_error")
        let retryIDs = Set(pendingAfterRetry.compactMap { event -> String? in
            guard case .userInputRequest(let input, _) = event else {
                return nil
            }
            return input.id
        })
        XCTAssertEqual(retryIDs, ["mcp-before-retry", "mcp-after-retry"])

        await runtime.handle(CodexAppServerNotification(
            method: "error",
            params: .object([
                "threadId": .string("thr_retryable_error"),
                "turnId": .string("turn_retryable_error"),
                "willRetry": .bool(false),
                "error": .object(["message": .string("terminal failure")])
            ])
        ))
        let pendingAfterTerminalError = await runtime.pendingInteractionEvents(sessionID: "thr_retryable_error")
        XCTAssertTrue(pendingAfterTerminalError.isEmpty)
    }

    func testTerminalBarrierKeepsTurnIndependentMcpURLRequests() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        func request(_ id: String) -> CodexAppServerServerRequest {
            CodexAppServerServerRequest(
                id: .string(id),
                method: "mcpServer/elicitation/request",
                params: .object([
                    "threadId": .string("thr_independent_url"),
                    "serverName": .string("calendar"),
                    "mode": .string("url"),
                    "message": .string("请完成授权"),
                    "url": .string("https://example.test/oauth")
                ])
            )
        }

        await runtime.handle(request("mcp-url-before-terminal"))
        await runtime.handle(CodexAppServerNotification(
            method: "turn/completed",
            params: .object([
                "threadId": .string("thr_independent_url"),
                "turnId": .string("turn_completed")
            ])
        ))
        await runtime.handle(request("mcp-url-after-terminal"))

        let pending = await runtime.pendingInteractionEvents(sessionID: "thr_independent_url")
        let approvalIDs = Set(pending.compactMap { event -> String? in
            guard case .approvalRequest(let approval, _) = event else {
                return nil
            }
            return approval.id
        })
        XCTAssertEqual(approvalIDs, ["mcp-url-before-terminal", "mcp-url-after-terminal"])
    }

    func testResolvedBeforeServerRequestDoesNotCreateOrphanUserInput() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        await runtime.handle(CodexAppServerNotification(
            method: "serverRequest/resolved",
            params: .object([
                "threadId": .string("thr_resolved_first"),
                "requestId": .string("mcp-resolved-first")
            ])
        ))
        await runtime.handle(CodexAppServerServerRequest(
            id: .string("mcp-resolved-first"),
            method: "mcpServer/elicitation/request",
            params: .object([
                "threadId": .string("thr_resolved_first"),
                "turnId": .string("turn_resolved_first"),
                "serverName": .string("linear"),
                "mode": .string("form"),
                "message": .string("请选择操作"),
                "requestedSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "choice": .object([
                            "type": .string("string"),
                            "enum": .array([.string("one"), .string("two")])
                        ])
                    ])
                ])
            ])
        ))

        let pending = await runtime.pendingInteractionEvents(sessionID: "thr_resolved_first")
        XCTAssertTrue(pending.isEmpty)
        let buffered = await runtime.bufferedEvents(
            sessionID: "thr_resolved_first",
            replayPolicy: .stateOnly
        )
        XCTAssertFalse(buffered.contains {
            if case .userInputRequest = $0 {
                return true
            }
            return false
        })
    }

    func testTerminalBeforeNoTurnMcpConfirmationDoesNotCreateOrphanApproval() async {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        await runtime.handle(CodexAppServerNotification(
            method: "turn/completed",
            params: .object([
                "threadId": .string("thr_terminal_first"),
                "turnId": .string("turn_terminal_first")
            ])
        ))
        await runtime.handle(CodexAppServerServerRequest(
            id: .string("mcp-terminal-first"),
            method: "mcpServer/elicitation/request",
            params: .object([
                "threadId": .string("thr_terminal_first"),
                "serverName": .string("linear"),
                "mode": .string("form"),
                "message": .string("Allow the linear MCP server to run tool \"save_issue\"?"),
                "requestedSchema": .object([
                    "type": .string("object"),
                    "properties": .object([:])
                ])
            ])
        ))

        let pending = await runtime.pendingInteractionEvents(sessionID: "thr_terminal_first")
        XCTAssertTrue(pending.isEmpty)
    }

    private func makeComposerTextView(
        text: Binding<String>,
        focusRequestID: Binding<UUID?>,
        onContentHeightChange: @escaping (CGFloat) -> Void = { _ in },
        onSkillQueryChange: @escaping (ComposerSkillQuery?) -> Void = { _ in }
    ) -> ComposerTextView {
        ComposerTextView(
            text: text,
            submitBridge: ComposerTextSubmitBridge(),
            font: .preferredFont(forTextStyle: .body),
            textColor: .label,
            tintColor: .systemBlue,
            externalTextRevision: 0,
            focusRequestID: focusRequestID,
            minHeight: 72,
            maxHeight: 220,
            onSubmit: { true },
            onContentHeightChange: onContentHeightChange,
            onCompositionStateChange: { _ in },
            onVoiceShortcutPressChanged: { _ in },
            skillAutocompleteActive: false,
            onSkillQueryChange: onSkillQueryChange,
            onSkillAutocompleteMove: { _ in },
            onSkillAutocompleteCommit: {},
            onSkillAutocompleteDismiss: {}
        )
    }
}

@MainActor
final class ComposerStatusTrayBehaviorTests: XCTestCase {
    func testTakeoverCapableObservationOffersDisclosure() {
        let notice = "Takeover is available."

        XCTAssertTrue(
            makeTray(
                sessionControlNotice: notice,
                allowsTakeOver: true
            ).hasExpandableDetail,
            "A takeover-capable observation must reveal the existing takeover action"
        )
        XCTAssertFalse(
            makeTray(
                sessionControlNotice: notice,
                allowsTakeOver: false
            ).hasExpandableDetail,
            "A read-only observation must not reveal an empty disclosure"
        )
        XCTAssertFalse(
            makeTray(allowsTakeOver: true).hasExpandableDetail,
            "Takeover capability alone must not create an empty disclosure"
        )
    }

    /// Claude 被 Mac 持有时和 Codex 的「仅观察」同处输入框托盘：接管按钮收在展开态里。
    /// 主机不支持接管时展开仍有下文（谁持有、对方退出后可继续），所以 disclosure 恒在。
    func testClaudeOwnershipLivesInTrayAndAlwaysOffersDisclosure() {
        let owner = ClaudeSessionOwner(entrypoint: "claude-desktop", kind: "interactive", status: "idle", pid: 4242)
        XCTAssertTrue(
            makeTray(ownershipNotice: SessionOwnershipNotice(sessionID: "held", owner: owner, canTakeOver: true))
                .hasExpandableDetail
        )
        XCTAssertTrue(
            makeTray(ownershipNotice: SessionOwnershipNotice(sessionID: "held", owner: owner, canTakeOver: false))
                .hasExpandableDetail,
            "不支持接管的主机也要能展开看到持有方说明"
        )
    }

    /// 「仅观察」展开前后没有更多内容时，不应该展示无效的 disclosure。
    func testStatusTrayOnlyOffersDisclosureWhenExpandingRevealsSomething() {
        XCTAssertFalse(
            makeTray(sessionControlNotice: "当前由 Mac 端控制，仅观察。").hasExpandableDetail,
            "只有观察状态时不应该提供展开入口"
        )

        let messageDate = Date(timeIntervalSince1970: 1_782_879_660)
        let goal = ThreadGoal(
            threadID: "thread-disclosure",
            objective: "继续推进海报编辑体验。",
            status: .active,
            tokenBudget: 2_000_000,
            tokensUsed: 120_000,
            timeUsedSeconds: 240,
            createdAt: messageDate,
            updatedAt: messageDate
        )
        XCTAssertTrue(makeTray(goal: goal).hasExpandableDetail)
        XCTAssertTrue(
            makeTray(sessionControlNotice: "当前由 Mac 端控制，仅观察。", goal: goal).hasExpandableDetail,
            "观察态叠加目标时仍要能展开目标详情"
        )
    }

    func testEmbeddedGoalTrayUsesComposerSurfaceAndAlignedPadding() {
        XCTAssertFalse(ComposerStatusTrayPlacement.embedded.usesIndependentSurface)
        XCTAssertTrue(ComposerStatusTrayPlacement.embedded.usesEmbeddedStatusChip)
        XCTAssertEqual(ComposerStatusTrayPlacement.embedded.expandedContentPadding, 2)
        XCTAssertEqual(ComposerStatusTrayPlacement.embedded.collapsedLeadingPadding, 10)
        XCTAssertEqual(ComposerStatusTrayPlacement.embedded.visualHeight, 36)

        XCTAssertTrue(ComposerStatusTrayPlacement.standalone.usesIndependentSurface)
        XCTAssertFalse(ComposerStatusTrayPlacement.standalone.usesEmbeddedStatusChip)
        XCTAssertEqual(ComposerStatusTrayPlacement.standalone.expandedContentPadding, 10)
        XCTAssertEqual(ComposerStatusTrayPlacement.standalone.collapsedLeadingPadding, 16)
        XCTAssertEqual(ComposerStatusTrayPlacement.standalone.visualHeight, 44)
    }

    /// disclosure 两种放置都必须给满 44×44，并且命中框中心要压在首行视觉高度的中点上。
    /// 内嵌状态条只有 36pt 高，命中框靠 -4pt 偏移上下各溢出 4pt；overlay 不参与布局，
    /// 溢出落在输入卡的 8pt 内距和 VStack 的 4pt spacing 里，不会撑高状态条。
    func testStatusTrayDisclosureKeepsFullTouchTargetInBothPlacements() {
        for placement in [ComposerStatusTrayPlacement.standalone, .embedded] {
            XCTAssertEqual(
                placement.disclosureHitSize,
                CGSize(width: 44, height: 44),
                "disclosure 必须始终满足 44×44 触控目标，不能为了迁就状态条高度缩水"
            )

            // 命中框中心 = 偏移 + 半个命中框，必须落在首行视觉高度的中点。
            let hitCenter = placement.disclosureVerticalOffset + placement.disclosureHitSize.height / 2
            XCTAssertEqual(
                hitCenter,
                placement.visualHeight / 2,
                "箭头中心必须压在首行中点，否则收起态和展开态会错位"
            )
        }

        XCTAssertEqual(ComposerStatusTrayPlacement.standalone.disclosureVerticalOffset, 0)
        XCTAssertEqual(
            ComposerStatusTrayPlacement.embedded.disclosureVerticalOffset,
            -4,
            "36pt 状态条上 44pt 命中框要上下各溢出 4pt"
        )
    }

    /// disclosure 现在锚在托盘右上角，收起态和展开态共用同一个内距，箭头不再平移。
    /// 让位宽度必须真的能容下命中框：收起态内容从托盘边缘算起，展开态内容已经被
    /// `expandedContentPadding` 内缩过一次，两边算完都不能压到按钮下面。
    func testStatusTrayDisclosureReservesEnoughRoomInBothStates() {
        let trayWidth: CGFloat = 400

        for placement in [ComposerStatusTrayPlacement.standalone, .embedded] {
            XCTAssertEqual(
                placement.disclosureTrailingInset,
                placement.expandedContentPadding,
                "disclosure 内距必须与展开态内容内距同源，否则两态之间箭头会横向平移"
            )

            let buttonLeadingEdge = trayWidth
                - placement.disclosureTrailingInset
                - placement.disclosureHitSize.width

            let collapsedContentTrailingEdge = trayWidth
                - placement.disclosureTrailingInset
                - placement.disclosureClearance
            let expandedContentTrailingEdge = trayWidth
                - placement.expandedContentPadding
                - placement.disclosureClearance

            XCTAssertLessThanOrEqual(
                collapsedContentTrailingEdge,
                buttonLeadingEdge,
                "收起态的 chip 不能压到 disclosure 命中框下面"
            )
            XCTAssertLessThanOrEqual(
                expandedContentTrailingEdge,
                buttonLeadingEdge,
                "展开态的状态模块不能压到 disclosure 命中框下面"
            )
            XCTAssertEqual(
                collapsedContentTrailingEdge,
                expandedContentTrailingEdge,
                "两态的内容右边界必须落在同一处，否则展开时状态模块会横向跳一下"
            )
        }
    }

    func testGoalTrayLightSurfaceKeepsExplicitBorderForAccessibility() {
        let reducedTransparency = ComposerStatusTraySurfaceStyle.resolve(
            scheme: .light,
            reduceTransparency: true
        )
        let increasedContrast = ComposerStatusTraySurfaceStyle.resolve(
            scheme: .light,
            reduceTransparency: false,
            increasedContrast: true
        )

        XCTAssertEqual(reducedTransparency.materialStrength, .opaque)
        XCTAssertEqual(reducedTransparency.borderOpacity, 0.08)
        XCTAssertEqual(increasedContrast.materialStrength, .opaque)
        XCTAssertEqual(increasedContrast.borderOpacity, 0.5)
    }

    /// iPhone 恒定使用 `.embedded`，这条路径不绘制独立的 `traySurface`。
    func testEmbeddedGoalTrayNeverDrawsIndependentTraySurface() {
        XCTAssertFalse(ComposerStatusTrayPlacement.embedded.usesIndependentSurface)

        for reduceTransparency in [false, true] {
            for increasedContrast in [false, true] {
                let style = ComposerStatusTraySurfaceStyle.resolve(
                    scheme: .light,
                    reduceTransparency: reduceTransparency,
                    increasedContrast: increasedContrast
                )
                XCTAssertEqual(style.materialStrength, .opaque)
                XCTAssertEqual(style.surfaceTintOpacity, 1)
            }
        }
    }

    func testComposerSendModeLabelsUseConsistentModeSuffix() {
        XCTAssertEqual(L10n.text("ui.planning_mode"), "计划模式")
        XCTAssertEqual(L10n.text("ui.target_task"), "目标模式")
        XCTAssertEqual(L10n.text("ui.turn_off_planning_mode"), "关闭计划模式")
        XCTAssertEqual(L10n.text("ui.close_target_task"), "关闭目标模式")
    }

    /// 展开与收起必须是同一种质感：托盘曾按展开状态在 thin / regular 之间切换，
    /// 展开时比旁边的输入卡还浓，一屏出现两种模糊浓度。
    func testGoalTraySurfaceStyleUsesOneMaterialAcrossExpansion() {
        let style = ComposerStatusTraySurfaceStyle.resolve(
            scheme: .dark,
            reduceTransparency: false
        )

        XCTAssertEqual(style.materialStrength, .frosted)
        XCTAssertEqual(style.surfaceTintOpacity, 0.46)
        XCTAssertEqual(style.borderOpacity, 0.58)
    }

    func testGoalTrayLightSurfaceUsesOpaqueSharedComposerColor() {
        let style = ComposerStatusTraySurfaceStyle.resolve(
            scheme: .light,
            reduceTransparency: false
        )

        XCTAssertEqual(style.materialStrength, .opaque)
        XCTAssertEqual(style.surfaceTintOpacity, 1)
        XCTAssertEqual(style.borderOpacity, 0.05)
    }

    func testGoalTraySurfaceStyleBecomesOpaqueWhenReduceTransparencyIsEnabled() {
        let style = ComposerStatusTraySurfaceStyle.resolve(
            scheme: .dark,
            reduceTransparency: true
        )

        XCTAssertEqual(style.materialStrength, .opaque)
        XCTAssertEqual(style.surfaceTintOpacity, 1)
        XCTAssertEqual(style.borderOpacity, 0.58)
    }

    /// 底部玻璃输入框与顶部悬浮玻璃栏共用同一玻璃表面决策，辅助功能下必须退回实色。
    func testFloatingGlassChromeStyleResolvesAcrossSystemAndAccessibilityModes() {
        XCTAssertEqual(
            FloatingGlassChromeStyle.resolve(
                reduceTransparency: false,
                increasedContrast: false,
                supportsLiquidGlass: true
            ),
            .liquidGlass
        )
        XCTAssertEqual(
            FloatingGlassChromeStyle.resolve(
                reduceTransparency: false,
                increasedContrast: false,
                supportsLiquidGlass: false
            ),
            .ultraThinMaterial
        )
        XCTAssertEqual(
            FloatingGlassChromeStyle.resolve(
                reduceTransparency: true,
                increasedContrast: false,
                supportsLiquidGlass: true
            ),
            .opaqueFallback
        )
        XCTAssertEqual(
            FloatingGlassChromeStyle.resolve(
                interfaceStyle: .classic,
                reduceTransparency: false,
                increasedContrast: false,
                supportsLiquidGlass: true
            ),
            .classicFrosted
        )
        XCTAssertEqual(
            FloatingGlassChromeStyle.resolve(
                interfaceStyle: .classic,
                reduceTransparency: true,
                increasedContrast: false,
                supportsLiquidGlass: true
            ),
            .opaqueFallback
        )
        XCTAssertEqual(
            FloatingGlassChromeStyle.resolve(
                reduceTransparency: false,
                increasedContrast: true,
                supportsLiquidGlass: true
            ),
            .opaqueFallback
        )
    }

    func testPhoneStatusSummaryKeepsReadOnlyQuotaAndBlockedGoalVisible() {
        let usage = CodexUsageDisplaySummary(
            title: "Daily", primaryText: "90%", secondaryText: "Soon",
            progress: 0.9, resetDate: nil, isNearLimit: true, isExhausted: false
        )
        let goal = ThreadGoal(threadID: "summary", objective: "Check input", status: .blocked)
        for expanded in [false, true] {
            let tray = makeTray(
                sessionControlNotice: L10n.text("ui.read_only"),
                usage: usage,
                goal: goal,
                usesPhoneLayout: true,
                isGoalExpanded: expanded
            )
            XCTAssertEqual(
                tray.phoneSummaryTitle,
                [L10n.text("ui.read_only"), L10n.text("ui.quota"), L10n.text("ui.blocked")].joined(separator: " · ")
            )
            XCTAssertTrue(tray.hasExpandableDetail)
        }
    }

    func testPhoneStatusMissingDirectoryKeepsItsOwnBannerBesideOtherNotices() {
        let notice = "原工作目录已移动或删除，当前会话仅可查看历史记录。"
        let directory = makeTray(missingDirectoryNotice: notice, usesPhoneLayout: true)
        XCTAssertTrue(directory.phoneSummaryTitle.isEmpty)
        XCTAssertFalse(directory.hasExpandableDetail)

        let owner = ClaudeSessionOwner(entrypoint: "claude-desktop", kind: "interactive", status: "running", pid: 4242)
        let ownership = SessionOwnershipNotice(sessionID: "held", owner: owner, canTakeOver: true)
        let combined = makeTray(missingDirectoryNotice: notice, ownershipNotice: ownership, usesPhoneLayout: true)
        XCTAssertEqual(combined.phoneSummaryTitle, ownership.title)
        XCTAssertTrue(combined.hasExpandableDetail)
        let size = UIHostingController(rootView: combined.environmentObject(ThemeStore()))
            .sizeThatFits(in: CGSize(width: 320, height: 240))
        XCTAssertGreaterThanOrEqual(size.height, ConversationMetrics.hitTarget + ConversationMetrics.pillHeight)
        XCTAssertLessThanOrEqual(size.width, 320)
    }

    func testNarrowPhoneSummaryFitsOneRowWithUsageAndGoal() {
        let tray = makeTray(
            sessionControlNotice: L10n.text("ui.read_only"),
            usage: CodexUsageDisplaySummary(
                title: "Daily", primaryText: "Used 85%", secondaryText: "Soon",
                progress: 0.85, resetDate: nil, isNearLimit: true, isExhausted: false
            ),
            goal: ThreadGoal(threadID: "summary", objective: "Check input", status: .active),
            usesPhoneLayout: true,
            allowsTakeOver: true
        )
        .environmentObject(ThemeStore())
        .environment(\.locale, Locale(identifier: "en"))
        let size = UIHostingController(rootView: tray).sizeThatFits(in: CGSize(width: 292, height: 200))
        XCTAssertLessThanOrEqual(size.width, 292)
        XCTAssertEqual(size.height, ConversationMetrics.hitTarget, accuracy: 0.5)
    }

    func testExpandedPhoneStatusFitsItsContentUntilSpaceRunsOut() throws {
        let owner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: nil)
        let suite = "PhoneStatusHeight.\(UUID().uuidString)"
        let theme = ThemeStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        func height(limit: CGFloat) -> CGFloat {
            var tray = makeTray(
                ownershipNotice: SessionOwnershipNotice(sessionID: "held", owner: owner),
                usage: CodexUsageDisplaySummary.make(
                    rateLimit: RateLimitSummary(limitName: "Gemini", primaryUsedPercent: 90)
                ),
                usesPhoneLayout: true,
                isGoalExpanded: true
            )
            tray.phoneDetailHeightLimit = limit
            return UIHostingController(rootView: tray.environmentObject(theme))
                .sizeThatFits(in: CGSize(width: 358, height: 700)).height
        }

        let short = height(limit: 220)
        XCTAssertGreaterThanOrEqual(short, 2 * ConversationMetrics.hitTarget)
        XCTAssertLessThan(short, 220)
        XCTAssertEqual(height(limit: 300), short, accuracy: 0.5, "屏幕变高不应给短详情增加留白")
        XCTAssertEqual(height(limit: 72), 72, accuracy: 0.5, "展开后不再叠简述行，键盘上方空间紧张时直接按限高收敛")
    }

    func testExpandedPhoneUsageReplacesSummaryRowWithoutDuplicatingUsageLine() throws {
        let suite = "PhoneExpandedUsage.\(UUID().uuidString)"
        let theme = ThemeStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let usage = CodexUsageDisplaySummary.make(
            rateLimit: RateLimitSummary(limitName: "Gemini", primaryUsedPercent: 88)
        )
        let collapsed = makeTray(
            usage: usage,
            usesPhoneLayout: true,
            isGoalExpanded: false
        )
        .environmentObject(theme)
        .environment(\.locale, Locale(identifier: "zh-Hans"))

        let expanded = makeTray(
            usage: usage,
            usesPhoneLayout: true,
            isGoalExpanded: true
        )
        .environmentObject(theme)
        .environment(\.locale, Locale(identifier: "zh-Hans"))

        let collapsedHeight = UIHostingController(rootView: collapsed)
            .sizeThatFits(in: CGSize(width: 358, height: 300)).height
        let expandedHeight = UIHostingController(rootView: expanded)
            .sizeThatFits(in: CGSize(width: 358, height: 300)).height

        XCTAssertEqual(collapsedHeight, ConversationMetrics.hitTarget, accuracy: 0.5)
        // 若仍叠放简述行，展开总高度会超过 96pt；隐藏简述后仅保留单块详情（约 48~76pt）。
        XCTAssertLessThan(expandedHeight, collapsedHeight + 44, "展开态应隐藏简述行，不再重复展示额度摘要")
    }

    func testPhoneStatusRowLeavesTheModelInTheToolbar() {
        let themeStore = ThemeStore()
        let owner = ClaudeSessionOwner(entrypoint: "claude-desktop", kind: "interactive", status: "running", pid: 4242)
        let ownershipNotice = SessionOwnershipNotice(sessionID: "held", owner: owner, canTakeOver: true)
        let collapsedTray = makeTray(
            ownershipNotice: ownershipNotice,
            usesPhoneLayout: true,
            isGoalExpanded: false
        )
        .environmentObject(themeStore)
        .environment(\.colorScheme, .dark)
        .environment(\.locale, Locale(identifier: "zh-Hans"))

        let collapsedSize = UIHostingController(rootView: collapsedTray)
            .sizeThatFits(in: CGSize(width: 355, height: 200))

        XCTAssertEqual(
            collapsedSize.height,
            ConversationMetrics.hitTarget,
            accuracy: 0.5,
            "收起态应保持单排高度"
        )

        let expandedTray = makeTray(
            ownershipNotice: ownershipNotice,
            usesPhoneLayout: true,
            isGoalExpanded: true
        )
        .environmentObject(themeStore)
        .environment(\.colorScheme, .dark)
        .environment(\.locale, Locale(identifier: "zh-Hans"))

        let expandedSize = UIHostingController(rootView: expandedTray)
            .sizeThatFits(in: CGSize(width: 355, height: 300))

        XCTAssertGreaterThan(
            expandedSize.height,
            collapsedSize.height + 12,
            "展开态应以完整持有说明取代单行简述并自然增高"
        )
        XCTAssertLessThan(
            expandedSize.height,
            collapsedSize.height + 44,
            "展开态不应在完整持有说明上方重复叠放简述行"
        )
    }

    private func makeTray(
        sessionControlNotice: String? = nil,
        missingDirectoryNotice: String? = nil,
        ownershipNotice: SessionOwnershipNotice? = nil,
        quotaNotice: CodexQuotaNotice? = nil,
        usage: CodexUsageDisplaySummary? = nil,
        goal: ThreadGoal? = nil,
        usesPhoneLayout: Bool = false,
        isGoalExpanded: Bool = false,
        allowsTakeOver: Bool = false
    ) -> ComposerStatusTray {
        ComposerStatusTray(
            sessionControlNotice: sessionControlNotice,
            missingDirectoryNotice: missingDirectoryNotice,
            ownershipNotice: ownershipNotice,
            quotaNotice: quotaNotice,
            usage: usage,
            goal: goal,
            placement: .embedded,
            usesPhoneLayout: usesPhoneLayout,
            isGoalExpanded: isGoalExpanded,
            isGoalUpdating: false,
            goalErrorMessage: nil,
            isRefreshDisabled: false,
            allowsTakeOver: allowsTakeOver,
            onTakeOver: {},
            onRefreshUsage: {},
            onEditGoal: {},
            onTogglePauseGoal: {},
            onCompleteGoal: {},
            onClearGoal: {},
            onToggleGoalExpanded: {}
        )
    }
}

extension ConversationSnapshotTests {
    func testExpandedPhoneComposerWithOwnershipAndUsageWithoutKeyboard() async throws {
        // 固定英文以覆盖换行，并避免依赖模拟器是否已安装中文字体。
        UserDefaults.standard.set(AppLanguage.english.rawValue, forKey: AppLanguage.preferenceKey)
        let suite = "PhoneStatus.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        theme.mode = .dark
        // 只比较内容布局，避免不同系统的玻璃折射改变整张卡片的底色。
        theme.interfaceStyle = .classic
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore()
        )
        var session = makeSession(
            id: "held", projectID: "demo", title: "Demo", status: "running", source: "claude"
        )
        session.canAcceptDirectInput = false
        session.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: nil)
        session.rateLimit = RateLimitSummary(limitName: "Gemini", primaryUsedPercent: 90)
        store.sessions = [session]
        store.selectedSessionID = session.id

        // 电脑运行和用量提示本身不再撑开输入框。用未发送草稿覆盖收起键盘后的展开态。
        store.saveComposerDraft(
            ComposerDraftSnapshot(text: "Check the layout", attachments: [], voiceDraftNeedsReview: false),
            for: .session(session.id)
        )
        let size = CGSize(width: 390, height: 500)
        let view = ComposerView(availableWidth: 374, initialGoalStatusExpanded: true)
            // 草稿在 onAppear 恢复，快照只比较展开完成的布局。
            .transaction { $0.disablesAnimations = true }
            .environmentObject(store)
            .environmentObject(theme)
            .environment(\.themeInterfaceStyle, theme.interfaceStyle)
            .environment(\.colorScheme, .dark)
            .environment(\.horizontalSizeClass, .compact)
            .environment(\.phoneConversationKeyboardVisible, false)
            .environment(\.phoneConversationAvailableHeight, 700)
            .defaultAppStorage(defaults)
            .padding(8)
            .frame(width: size.width, height: size.height, alignment: .bottom)
            .background(theme.tokens(for: .dark).background)
        // 草稿使托盘保持展开。单独检查编辑行，不能让旧的空草稿占位符被上方留白抵消。
        try await assertStabilizedConversationSnapshot(
            of: view, size: size, precision: 0.995, scheme: .dark,
            checking: { _ in [CGRect(x: 20, y: 391, width: 220, height: 42)] }, warmUpRenderer: true
        )
    }
}

extension ConversationDataFlowTests {
    /// MIM-247：Claude 的 item/tool/requestUserInput 从投影到提交必须走通同一套 key。
    /// 卡片能出现却提交报「请求已失效」，说明注册与查找在某一层错位。
    func testClaudeToolRequestUserInputRegistersLookupKeysForSubmit() async throws {
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "test",
            runtimeProvider: "claude"
        )
        let request = CodexAppServerServerRequest(
            id: .string("claude-req-1"),
            method: "item/tool/requestUserInput",
            params: .object([
                "threadId": .string("thr_claude_input"),
                "turnId": .string("turn_claude_input"),
                "itemId": .string("toolu_014MPNAn1XapgUZpDWR5odD6"),
                "questions": .array([
                    .object([
                        "id": .string("question-0"),
                        "header": .string("目标平台"),
                        "question": .string("先做哪个平台？"),
                        "options": .array([
                            .object(["label": .string("iOS")]),
                            .object(["label": .string("Server")])
                        ])
                    ])
                ])
            ])
        )

        await runtime.handle(request)

        // 1) 卡片确实产出，且 UI 侧 id 用的是 itemId（截图里的报错就是这个 id）
        let pending = await runtime.pendingInteractionEvents(sessionID: "thr_claude_input")
        let card = pending.compactMap { event -> AgentUserInputRequest? in
            if case .userInputRequest(let input, _) = event { return input }
            return nil
        }.first
        let unwrapped = try XCTUnwrap(card, "补充信息卡片必须产出")
        XCTAssertEqual(unwrapped.id, "toolu_014MPNAn1XapgUZpDWR5odD6")

        // 2) 用卡片上的 id 提交，必须能查到请求，不能抛 userInputRequestNotFound
        do {
            try await runtime.respondToUserInput(
                sessionID: "thr_claude_input",
                requestID: unwrapped.id,
                answers: ["question-0": ["iOS"]]
            )
            XCTFail("未连接时应该因连接不可用失败，而不是静默成功")
        } catch let error as CodexAppServerSessionRuntimeError {
            if case .userInputRequestNotFound(let id) = error {
                XCTFail("请求应已注册，却报已失效：\(id)")
            }
            // 其它错误（如连接不可用）是预期的：本用例只验证查找不失败。
        } catch {
            // 同上：非 runtime 错误说明已经越过查找这一步。
        }
    }
}

extension ConversationDataFlowTests {
    /// MIM-247：请求确实已经失效时，卡片不能再被放回去。
    ///
    /// 用户截图里的死循环就是这么来的：提交失败 → 卡片恢复 → 再点还是失败。
    /// 失效是终态，卡片收起、会话解除「待输入」，用户才能继续用这个会话。
    func testExpiredUserInputFailureRetiresCardInsteadOfRestoringIt() async throws {
        // 旧历史没有 itemID，提交时必须补齐，否则失效回调无法定位这条记录。
        let (store, socket, request) = try await makeExpiredUserInputFailureFixture(includesItemMetadata: false)
        XCTAssertEqual(store.conversationStore.messages(for: request.threadID).last?.itemID, request.itemID)

        socket.onUserInputResponseFailure?(request.id, "补充信息请求已失效：\(request.id)", true)
        // 失败回调是异步派发的，而会话在乐观提交时就已经是 running；
        // 必须等它真正落地，否则断言只是在看提交那一刻的状态。
        for _ in 0..<80 where store.isUserInputResponsePending(request) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(store.selectedSession?.status, "running", "卡片撤掉后会话不能再卡在待输入")
        XCTAssertNil(store.selectedSession?.pendingUserInput, "失效的卡片不能再放回去")
        XCTAssertFalse(store.isUserInputResponsePending(request))
        XCTAssertEqual(store.conversationStore.messages(for: request.threadID).last?.content, "补充信息请求已失效，答案没有送达")
    }

    func testLateMemberFailureCannotReplaceOrExpireSameItemFromAnotherMember() async throws {
        for expired in [false, true] {
            let (store, socket, request) = try await makeExpiredUserInputFailureFixture()
            let current = AgentUserInputRequest(id: "next", threadID: request.threadID, turnID: request.turnID,
                itemID: request.itemID, questions: request.questions, sourceMemberID: "subagent-b")
            socket.emitEvent(.userInputRequest(current, userInputFailureMetadata(current)))
            try await waitForSelectedSessionStatus("waiting_for_input", store: store)
            let before = store.conversationStore.messages(for: request.threadID)
            socket.onUserInputResponseFailure?(request.id, "failed", expired)
            for _ in 0..<80 where store.isUserInputResponsePending(request) {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertFalse(store.isUserInputResponsePending(request))
            XCTAssertEqual(store.selectedSession?.pendingUserInput, current)
            XCTAssertEqual(store.conversationStore.messages(for: request.threadID), before)
            var stale = current
            stale.sourceMemberID = "subagent-a"
            XCTAssertFalse(store.respondToUserInput(stale, answers: ["scope": ["旧答案"]]))
            XCTAssertEqual(socket.sentUserInputResponses.count, 1)
        }
    }

    func testExpiredUserInputFailurePreservesNewerRequest() async throws {
        let (store, socket, request) = try await makeExpiredUserInputFailureFixture()
        let newer = userInputFailureRequest(id: "input-newer")
        socket.emitEvent(.userInputRequest(newer, userInputFailureMetadata(newer)))
        try await waitForSelectedSessionStatus("waiting_for_input", store: store)
        let context = store.contextStore.context(for: request.threadID)

        socket.onUserInputResponseFailure?(request.id, "expired", true)
        for _ in 0..<80 where store.isUserInputResponsePending(request) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertFalse(store.isUserInputResponsePending(request))
        XCTAssertEqual(store.selectedSession?.pendingUserInput, newer)
        XCTAssertEqual(store.selectedSession?.status, "waiting_for_input")
        XCTAssertEqual(store.contextStore.context(for: request.threadID), context)
        let messages = store.conversationStore.messages(for: request.threadID)
        XCTAssertEqual(messages.first(where: { $0.itemID == request.itemID })?.content, "补充信息请求已失效，答案没有送达")
        XCTAssertEqual(messages.first(where: { $0.itemID == newer.itemID })?.content, "等待补充信息：范围")
    }

    func testResolvedUserInputIgnoresLateExpiredFailure() async throws {
        let (store, socket, request) = try await makeExpiredUserInputFailureFixture()
        socket.emitEvent(.userInputResolved(userInputFailureMetadata(request), skipped: false))
        for _ in 0..<80 where store.isUserInputResponsePending(request) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(store.isUserInputResponsePending(request))
        let newer = userInputFailureRequest(id: "input-newer")
        socket.emitEvent(.userInputRequest(newer, userInputFailureMetadata(newer)))
        try await waitForSelectedSessionStatus("waiting_for_input", store: store)
        let messages = store.conversationStore.messages(for: request.threadID)
        let context = store.contextStore.context(for: request.threadID)
        let error = store.errorMessage

        socket.onUserInputResponseFailure?(request.id, "expired", true)
        // 回调异步切到 MainActor；留出执行窗口后检查“无变化”，避免提交后立即断言。
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(store.selectedSession?.pendingUserInput, newer)
        XCTAssertEqual(store.selectedSession?.status, "waiting_for_input")
        XCTAssertEqual(store.contextStore.context(for: request.threadID), context)
        XCTAssertEqual(store.conversationStore.messages(for: request.threadID), messages)
        XCTAssertEqual(store.errorMessage, error)
    }

    func testCompletedTurnIgnoresLateExpiredUserInputFailure() async throws {
        let (store, socket, request) = try await makeExpiredUserInputFailureFixture()
        socket.emitEvent(.turnCompleted(userInputFailureMetadata(request)))
        try await waitForSelectedSessionStatus("completed", store: store)
        XCTAssertFalse(store.isUserInputResponsePending(request))
        let messages = store.conversationStore.messages(for: request.threadID)
        let context = store.contextStore.context(for: request.threadID)
        let error = store.errorMessage

        socket.onUserInputResponseFailure?(request.id, "expired", true)
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(store.selectedSession?.status, "completed")
        XCTAssertNil(store.selectedSession?.pendingUserInput)
        XCTAssertEqual(store.contextStore.context(for: request.threadID), context)
        XCTAssertEqual(store.conversationStore.messages(for: request.threadID), messages)
        XCTAssertEqual(store.errorMessage, error)
    }

    private func makeExpiredUserInputFailureFixture(
        includesItemMetadata: Bool = true
    ) async throws -> (SessionStore, MockWebSocketClient, AgentUserInputRequest) {
        let project = makeProject(id: "proj_input_failure")
        let request = userInputFailureRequest(id: "input-expired")
        var session = makeSession(id: request.threadID, projectID: project.id, title: "等待补充信息", status: "waiting_for_input", source: "claude")
        session.pendingUserInput = request
        let client = MockSessionStoreClient(
            projects: [project], sessions: [session], runtimeChannelAvailability: ["claude": true]
        )
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let conversationStore = ConversationStore()
        conversationStore.activate(profileID: appStore.activeHostScope.profileID)
        conversationStore.appendSystem(
            "等待补充信息：\(request.title)", sessionID: session.id, kind: .userInput,
            metadata: includesItemMetadata ? userInputFailureMetadata(request) : nil
        )
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { socket }
        )
        // refreshAll 会后台回填固定的待输入列表，可能在失效回调后重新挂上旧卡片。
        try await store.refreshWorkspaceCatalog()
        store.takeOverSession(session)
        let selected = await store.selectSession(session)
        XCTAssertTrue(selected)
        for _ in 0..<50 where socket.connectedSessionIDs.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(socket.connectedSessionIDs, [request.threadID])
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        XCTAssertEqual(store.selectedSession?.pendingUserInput, request)
        XCTAssertTrue(store.respondToUserInput(request, answers: ["scope": ["后端"]]))
        XCTAssertEqual(socket.sentUserInputResponses.map(\.requestID), [request.id])
        XCTAssertEqual(socket.sentUserInputResponses.first?.answers, ["scope": ["后端"]])
        XCTAssertTrue(store.isUserInputResponsePending(request))
        return (store, socket, request)
    }

    private func userInputFailureRequest(id: String) -> AgentUserInputRequest {
        AgentUserInputRequest(
            id: id, threadID: "sess_input_failure", turnID: "turn-1", itemID: id,
            questions: [AgentUserInputQuestion(
                id: "scope", header: "范围", question: "先做哪一部分？", isOther: true, isSecret: false,
                options: [AgentUserInputOption(label: "后端", description: "先落 API")]
            )]
        )
    }

    private func userInputFailureMetadata(_ request: AgentUserInputRequest) -> AgentEventMetadata {
        AgentEventMetadata(
            seq: nil, sessionID: request.threadID, turnID: request.turnID, itemID: request.itemID,
            messageID: nil, clientMessageID: nil, revision: nil, createdAt: Date()
        )
    }
}
