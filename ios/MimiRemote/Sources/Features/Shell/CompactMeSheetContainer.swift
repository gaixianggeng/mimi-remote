import SwiftUI

/// 紧凑单画布「我的」半高玻璃抽屉的尺寸与 detent 规则。
enum CompactMeSheetMetrics {
    /// 默认半高比例：在 iPhone 标准/mini/Pro 视口下完整露出
    /// ① 连接的电脑 + ② 剩余额度（样式 A 三列进度条）+ ③ 完整「会话偏好」三行卡片，
    /// 同时上方保留约三分之一被模糊的主画布。
    static let defaultDetentFraction: CGFloat = 0.68
    static let fallbackCornerRadius: CGFloat = 34

    static var defaultDetent: PresentationDetent {
        .fraction(defaultDetentFraction)
    }

    /// 始终以默认半高打开，用户可自行上拉到全高；推入或返回二级页全程保持当前高度不动，
    /// 避免与导航横推动画叠加造成顿挫。
    static func initialDetent(mePathCount _: Int = 0) -> PresentationDetent {
        defaultDetent
    }

    static func detentAfterNavigationChange(
        current: PresentationDetent,
        mePathCount _: Int
    ) -> PresentationDetent {
        current
    }
}

/// 紧凑单画布「我的」半高毛玻璃弹窗容器：
/// - iOS 26+：交还系统原生半高悬浮圆角 Liquid Glass 弹窗底（拉高自动贴边）；
/// - iOS 18–25：回退 `.ultraThinMaterial` + 34pt 圆角；
/// - 减少透明度/增强对比度：回退主题不透明背景。
/// 独立封装在壳层外，避免撑大 `UnifiedWorkbenchShell.swift` 行数与壳层元数据栈预算。
struct CompactMeSheetContainer: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.themeSystemColorScheme) private var themeSystemColorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @EnvironmentObject private var themeStore: ThemeStore

    @ObservedObject var navigation: SettingsNavigationState
    @ObservedObject var qrScannerPresentation: ConnectionQRCodeScannerPresentation
    let showsHostSwitchNotice: Binding<Bool>
    let presentedHostSwitchNoticeID: Binding<UUID?>

    @State private var selectedDetent: PresentationDetent = CompactMeSheetMetrics.defaultDetent

    var body: some View {
        let systemColorScheme = themeSystemColorScheme ?? colorScheme
        let tokens = themeStore.tokens(for: systemColorScheme)

        SettingsView(
            isInitialSetup: false,
            showsDoneButton: true,
            showsDeviceEntry: true,
            usesTranslucentSheetPresentation: true,
            navigation: navigation,
            qrScannerPresentation: qrScannerPresentation
        )
        .hostSwitchToastsInSettingsSheet(
            showsHostSwitchNotice: showsHostSwitchNotice,
            presentedHostSwitchNoticeID: presentedHostSwitchNoticeID
        )
        .presentationDetents(
            [CompactMeSheetMetrics.defaultDetent, .large],
            selection: $selectedDetent
        )
        .presentationDragIndicator(.visible)
        .modifier(
            CompactMeSheetPresentationStyleModifier(
                tokens: tokens,
                reduceTransparency: reduceTransparency,
                increasedContrast: colorSchemeContrast == .increased
            )
        )
    }
}

private struct CompactMeSheetPresentationStyleModifier: ViewModifier {
    let tokens: ThemeTokens
    let reduceTransparency: Bool
    let increasedContrast: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency || increasedContrast {
            content
                .presentationBackground(tokens.background)
                .presentationCornerRadius(CompactMeSheetMetrics.fallbackCornerRadius)
        } else if #available(iOS 26.0, *) {
            // 交还 iOS 26 半高弹窗原生悬浮圆角 Liquid Glass，上拉至全高时由系统自然贴边。
            content
        } else {
            content
                .presentationBackground(.ultraThinMaterial)
                .presentationCornerRadius(CompactMeSheetMetrics.fallbackCornerRadius)
        }
    }
}
