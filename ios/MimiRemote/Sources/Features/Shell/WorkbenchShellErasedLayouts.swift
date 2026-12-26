import SwiftUI

// 工作台壳层的类型擦除边界集中在这里。与 ComposerErasedControls.swift 一样，
// 这是对真机主线程栈溢出的边界修复，不用于普通组件的类型兼容。
//
// 真机主线程栈只有约 1 MB（模拟器 8 MB）。iPad mini 实测（#865）：
// - 构建 `some View` 的函数，栈帧大致是「中间值个数 × 值大小」，Release 也几乎不缩小；
// - 壳层 GeometryReader 的内容把三种布局放在同一个 `_ConditionalContent` 里，
//   存储按最大分支分配（浮动侧栏约 11 KB），竖屏紧凑布局也要为它付栈；
// - 宽屏打开会话时，GeometryReader 闭包 → 布局分支 → detail → sessionDetail → toolbar
//   都嵌套在同一条调用链上，擦除前峰值 754 KB，擦除后 229 KB。
// 每个布局分支和会话详情各自进入一个不可内联的栈帧，父层只保留 AnyView。
// 新增布局或给这些分支加大块内容时，`WorkbenchShellMetadataBudgetTests` 会在类型变大或变深时失败。
extension UnifiedWorkbenchShell {
    // MARK: 布局分支

    @inline(never)
    func compactLayoutBox(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        bottomSafeAreaInset: CGFloat
    ) -> AnyView {
        AnyView(compactLayout(layout: layout, tokens: tokens, bottomSafeAreaInset: bottomSafeAreaInset))
    }

    @inline(never)
    func floatingLayoutBox(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        top: CGFloat,
        bottomSafeAreaInset: CGFloat
    ) -> AnyView {
        AnyView(floatingLayout(layout: layout, tokens: tokens, top: top, bottomSafeAreaInset: bottomSafeAreaInset))
    }

    @inline(never)
    func splitLayoutBox(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        bottomSafeAreaInset: CGFloat
    ) -> AnyView {
        AnyView(splitLayout(layout: layout, tokens: tokens, bottomSafeAreaInset: bottomSafeAreaInset))
    }

    // MARK: 会话详情
    // 宽屏 detail 列与紧凑导航的 push 目标共用这一个边界；会话详情自带整套顶栏 toolbar，
    // 不擦除时 detail 和 compactDestination 的值都约 8 KB。

    @inline(never)
    func sessionDetailBox(
        destinationSessionID: SessionID? = nil,
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        shouldHideTabBar: Bool = false
    ) -> AnyView {
        AnyView(
            sessionDetail(
                destinationSessionID: destinationSessionID,
                layout: layout,
                tokens: tokens,
                shouldHideTabBar: shouldHideTabBar
            )
        )
    }

    /// 只复用详情的展示组件，不让未提交的通知冒充当前选择。上一台电脑的侧栏也要等核验后才可见。
    @inline(never)
    func notificationDetailBox(
        _ detail: NotificationDetailPresentation,
        layout: WorkbenchLayout,
        tokens: ThemeTokens
    ) -> AnyView {
        let session = detail.reading.flatMap { sessionStore.localSessionForNotification(threadID: $0.threadID) }
        let goBack = {
            guard sessionStore.notificationNavigation.isCurrent(detail.intent) else { return }
            let committed = sessionStore.notificationNavigation.hasCommitted(detail.intent)
            detail.close()
            guard committed else { return }
            if layout.usesCompactNavigation {
                returnFromCompactSession(layout: layout)
            } else {
                let project = sessionStore.sidebarProjects.first { $0.id == session?.projectID }
                selectWideWorkspace(id: project?.id ?? "all", layout: layout)
            }
        }
        let content = NotificationSessionReadingView(detail: detail, isPhone: layout.isPhone)
            .accessibilityAction(.escape, goBack)
        if PhoneSessionFloatingCapsuleMetrics.isEnabled(layout: layout) {
            return AnyView(content.safeAreaInset(edge: .top, spacing: 0) {
                phoneSessionDetailFloatingCapsuleHeader(
                    session: session, canPresentSessionDetail: false, layout: layout, tokens: tokens,
                    onBack: goBack, moreMenuContent: { EmptyView() }
                )
                .keyboardShortcut(.cancelAction)
            })
        }
        let sidebarWidth = layout.usesFloatingSidebarSurface
            ? FloatingSidebarProjection.clampedLayoutProgress(floatingSidebarProgress) * WorkbenchSidebarSurfaceMetrics.overlayWidth
            : 0
        let back = wideSessionDetailBackBreadcrumb(session: session, tokens: tokens, layout: layout, onBack: goBack)
            .keyboardShortcut(.cancelAction)
        return AnyView(
            NavigationStack {
                content
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if #available(iOS 26.0, *) {
                            ToolbarItem(placement: .navigation) { back }.sharedBackgroundVisibility(.hidden)
                        } else {
                            ToolbarItem(placement: .navigation) { back }
                        }
                        ToolbarItem(placement: .principal) {
                            if let session {
                                sessionDetailNavigationTitle(session: session, usesSelectedSessionState: false,
                                                             layout: layout, tokens: tokens, now: Date())
                            } else {
                                Text(L10n.text("ui.session")).font(.headline)
                            }
                        }
                    }
                    .modifier(SessionNavigationMaterialModifier(
                        usesCompactNavigation: false, tokens: tokens,
                        colorScheme: themeStore.resolvedColorScheme(for: colorScheme), reduceTransparency: reduceTransparency
                    ))
            }
            .padding(.leading, sidebarWidth)
            .background(alignment: .leading) {
                if detail.reading == nil || !sessionStore.notificationNavigation.hasCommitted(detail.intent) {
                    tokens.workbenchCanvasBackground.ignoresSafeArea()
                    if sidebarWidth > 0 {
                        RoundedRectangle(cornerRadius: WorkbenchSidebarSurfaceMetrics.cornerRadius, style: .continuous)
                            .fill(tokens.sidebarSurfaceBackground)
                            .padding(WorkbenchSidebarSurfaceMetrics.outerInset)
                            .frame(width: sidebarWidth)
                            .accessibilityHidden(true)
                    }
                }
            }
        )
    }

    // MARK: 工作台 Sheet
    // Sheet 宿主挂在 GeometryReader 内；擦除类型避免新增「我的 / 设备」Sheet 撑大壳层元数据预算。

    @inline(never)
    func workbenchSheetBox(
        presentation: WorkbenchSheetPresentation,
        layout: WorkbenchLayout
    ) -> AnyView {
        AnyView(
            workbenchSheetContent(
                presentation: presentation,
                layout: layout
            )
        )
    }
}

// 转屏时系统可能只避开快捷栏，也可能把可用高度压到零。
// 仅约束侧栏。详情列需要独立测量导航栈底边，以免时间线重复扣除键盘高度。
struct FloatingSidebarKeyboardHeight: ViewModifier {
    @Environment(\.padComposerKeyboard) private var keyboard
    let top: CGFloat

    func body(content: Content) -> some View {
        content
            .frame(height: keyboard?.visibleHeight(from: top))
            .frame(maxHeight: .infinity, alignment: .top)
    }
}
