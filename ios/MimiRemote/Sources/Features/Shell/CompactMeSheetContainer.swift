import SwiftUI

/// 紧凑单画布「我的」半高毛玻璃抽屉的尺寸与自适应 detent 规则。
enum CompactMeSheetMetrics {
    /// 默认半高比例：在 iPhone 标准/mini/Pro 视口下完整露出
    /// ① 连接的电脑 + ② 剩余额度（样式 A 三列进度条）+ ③ 完整「会话偏好」三行卡片，
    /// 同时上方保留约三分之一被模糊的主画布。
    static let defaultDetentFraction: CGFloat = 0.68
    static let cornerRadius: CGFloat = 34

    static var defaultDetent: PresentationDetent {
        .fraction(defaultDetentFraction)
    }

    static func initialDetent(mePathCount: Int) -> PresentationDetent {
        mePathCount > 0 ? .large : defaultDetent
    }

    /// 推入任意二级页（设备/模型/权限/诊断等）时自动平滑展开到全高；
    /// 返回根页时保持当前 detent，由用户自由拖拽半高或全高。
    static func nextDetent(
        current: PresentationDetent,
        mePathCount: Int
    ) -> PresentationDetent {
        mePathCount > 0 ? .large : current
    }
}

/// 紧凑单画布「我的」半高毛玻璃弹窗容器：
/// 独立封装 `.presentationDetents`、`.presentationBackground(.ultraThinMaterial)` 与二级页自动全高逻辑，
/// 避免撑大 `UnifiedWorkbenchShell.swift` 行数与壳层元数据栈预算。
struct CompactMeSheetContainer: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.themeSystemColorScheme) private var themeSystemColorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @EnvironmentObject private var themeStore: ThemeStore

    @ObservedObject var navigation: SettingsNavigationState
    @ObservedObject var qrScannerPresentation: ConnectionQRCodeScannerPresentation
    let showsHostSwitchNotice: Binding<Bool>
    let presentedHostSwitchNoticeID: Binding<UUID?>

    @State private var selectedDetent: PresentationDetent

    init(
        navigation: SettingsNavigationState,
        qrScannerPresentation: ConnectionQRCodeScannerPresentation,
        showsHostSwitchNotice: Binding<Bool>,
        presentedHostSwitchNoticeID: Binding<UUID?>
    ) {
        self.navigation = navigation
        self.qrScannerPresentation = qrScannerPresentation
        self.showsHostSwitchNotice = showsHostSwitchNotice
        self.presentedHostSwitchNoticeID = presentedHostSwitchNoticeID
        _selectedDetent = State(
            initialValue: CompactMeSheetMetrics.initialDetent(mePathCount: navigation.mePath.count)
        )
    }

    var body: some View {
        let systemColorScheme = themeSystemColorScheme ?? colorScheme
        let tokens = themeStore.tokens(for: systemColorScheme)
        let sheetBackground: AnyShapeStyle = (reduceTransparency || colorSchemeContrast == .increased)
            ? AnyShapeStyle(tokens.background)
            : AnyShapeStyle(.ultraThinMaterial)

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
        .presentationCornerRadius(CompactMeSheetMetrics.cornerRadius)
        .presentationBackground(sheetBackground)
        .onChange(of: navigation.mePath.count) { _, nextCount in
            let target = CompactMeSheetMetrics.nextDetent(
                current: selectedDetent,
                mePathCount: nextCount
            )
            guard target != selectedDetent else { return }
            if reduceMotion {
                selectedDetent = target
            } else {
                withAnimation(.snappy(duration: 0.28)) {
                    selectedDetent = target
                }
            }
        }
    }
}
