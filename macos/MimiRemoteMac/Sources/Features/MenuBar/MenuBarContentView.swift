import AppKit
import SwiftUI

enum MenuBarLayout {
    static let contentInset: CGFloat = 12
    // 底部操作已经使用统一行高；收紧窗口底边留白，避免最后一行显得虚高。
    static let bottomInset: CGFloat = 6
    // 状态信息、运行时和操作区共用同一列网格，避免不同区块的图标与文字左右漂移。
    static let sectionInset: CGFloat = 3
    static let symbolColumnWidth: CGFloat = 16
    static let symbolTextSpacing: CGFloat = 8
    // 品牌标记是实心图形，比同列的 SF Symbol 线条更重；略收一点才和它们一样压秤。
    static let brandMarkSize: CGFloat = 15
    static let textColumnLeading = sectionInset + symbolColumnWidth + symbolTextSpacing
    // 模块、导航和底部操作共用固定高度，形成稳定节奏并保留完整点击区域。
    static let rowHeight: CGFloat = 42
    static let actionDividerOpacity: Double = 0.28
}

enum MenuBarPresentation {
    static func showsUnconfiguredGuideCard(
        lifecycle: HostLifecycleState,
        isOnboardingInProgress: Bool,
        hasConfiguration: Bool
    ) -> Bool {
        lifecycle == .notConfigured || isOnboardingInProgress || (lifecycle == .loading && !hasConfiguration)
    }

    static func unconfiguredGuideTitle(isOnboardingInProgress: Bool) -> String {
        isOnboardingInProgress ? "继续完成首次设置" : "完成首次设置"
    }

    static func unconfiguredGuideMessage(isOnboardingInProgress: Bool) -> String {
        if isOnboardingInProgress {
            return "首次设置尚未完成。回到设置向导选择代码目录并检查代理与连接方式，完成后即可在此管理全部开关。"
        }
        return "完成首次设置后，即可在这里管理 AI 编程代理、手机连接方式并生成配对二维码。"
    }

    static func unconfiguredGuideButtonTitle(isOnboardingInProgress: Bool) -> String {
        isOnboardingInProgress ? "继续首次设置…" : "完成首次设置…"
    }

    static func visibleErrorMessage(lifecycle: HostLifecycleState, lastError: String?) -> String? {
        guard let trimmed = lastError?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        if let detail = lifecycle.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
           detail == trimmed
        {
            return nil
        }
        return DiagnosticLogSanitizer.serviceMessage(trimmed)
    }
}

struct MenuBarContentView: View {
    let store: HostStore
    let updates: AppUpdateStore
    let delegate: WorkspaceDelegate
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let height = min(332, (NSScreen.main?.visibleFrame.height ?? 600) - 32)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                MenuStatusHeader(
                    lifecycle: store.lifecycle, startingDetail: store.startingDetail,
                    isRefreshing: store.isRefreshingStatus || store.isBusy,
                    refresh: { Task { await store.refreshWorkspaceStatus() } }
                )
                .padding(.horizontal, 4)
                .padding(.vertical, 8)
                Divider().padding(.vertical, 6)
                MenuActionRow(title: store.requiresSetup ? "回到设置向导" : "打开主窗口",
                              systemImage: "macwindow", showsDisclosure: false, trailingText: "⌘0") {
                    show(.dashboard)
                }
                MenuActionRow(title: "查看会话", systemImage: WorkspacePage.sessions.symbol,
                              isEnabled: !store.requiresSetup, showsDisclosure: false, trailingText: "⌘2") {
                    show(.sessions)
                }
                MenuActionRow(title: "配对设备…", systemImage: "qrcode",
                              isEnabled: !store.requiresSetup, showsDisclosure: false, trailingText: "⇧⌘P") {
                    show(.pairing)
                }
                Divider().padding(.vertical, 6)
                MenuActionRow(title: "设置…", systemImage: "gearshape", showsDisclosure: false,
                              trailingText: updates.showsUpdateNotice ? "有新版本" : "⌘,") {
                    dismiss()
                    if updates.showsUpdateNotice { store.workspace.settings = .updates }
                    DispatchQueue.main.async {
                        openSettings()
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
                MenuActionRow(title: "退出并停止服务…", systemImage: "power", isEnabled: !store.isBusy,
                              role: .destructive, showsDisclosure: false,
                              isWorking: store.isStoppingForQuit, trailingText: "⌘Q") {
                    dismiss()
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                }
            }
            .padding(.horizontal, MenuBarLayout.contentInset)
            .padding(.vertical, 8)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 314, height: height)
        .background(MenuBarWindowPositionGuard())
    }

    private func show(_ window: AppWindow) {
        dismiss()
        DispatchQueue.main.async { delegate.show(window) }
    }
}

private struct MenuStatusHeader: View {
    let lifecycle: HostLifecycleState
    var startingDetail: String? = nil
    let isRefreshing: Bool
    let refresh: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(statusColor.opacity(0.14))

                if lifecycle == .loading || lifecycle == .starting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(statusColor)
                } else {
                    Image(systemName: lifecycle.symbolName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(statusColor)
                }
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            Button(action: refresh) {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 16, height: 16)
                }
            }
            .buttonStyle(MenuIconButtonStyle())
            .disabled(isRefreshing)
            .help("刷新服务状态")
            .accessibilityLabel("刷新服务状态")
        }
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        switch lifecycle {
        case .loading: "正在检查 Mac 服务"
        case .notConfigured: "完成 Mac 端设置"
        case .migrationRequired: "Homebrew 服务正在运行"
        case .starting: "正在启动 Mimi Remote"
        case .ready: "Mac 服务运行中"
        case .degraded: "服务需要处理"
        case .stopped: "服务已停止"
        case .failed: "服务启动失败"
        }
    }

    private var subtitle: String {
        switch lifecycle {
        case .loading: "正在读取服务和连接状态。"
        case .notConfigured: "选择代码目录后即可配对移动设备。"
        case .migrationRequired: "可安全迁移，现有配置和配对都会保留。"
        case .starting: startingDetail ?? "移动设备连接会在服务就绪后自动恢复。"
        case .ready: "关闭主窗口后，服务继续运行。"
        case .degraded, .failed: "打开概览查看原因与修复建议。"
        case .stopped: "前往概览重新启动服务。"
        }
    }

    private var statusColor: Color {
        switch lifecycle {
        case .ready: .mimiPrimary
        case .loading, .starting: .blue
        case .notConfigured, .migrationRequired, .degraded: .orange
        case .stopped: .secondary
        case .failed: .red
        }
    }
}

private struct MenuActionRow: View {
    let title: String
    let systemImage: String
    var isEnabled = true
    var role: ButtonRole?
    var showsDisclosure = true
    var isWorking = false
    var trailingText: String?
    var accessibilityLabel: String?
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        Button(role: role, action: action) {
            HStack(spacing: MenuBarLayout.symbolTextSpacing) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(symbolColor)
                    .frame(width: MenuBarLayout.symbolColumnWidth)
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(labelColor)
                Spacer(minLength: 0)
                if let trailingText {
                    Text(trailingText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                } else if showsDisclosure {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, MenuBarLayout.sectionInset)
            .frame(
                maxWidth: .infinity,
                minHeight: MenuBarLayout.rowHeight,
                maxHeight: MenuBarLayout.rowHeight,
                alignment: .leading
            )
            .background(
                hoverBackgroundColor,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(MenuPressButtonStyle())
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityLabel(accessibilityLabel ?? title)
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }

    private var labelColor: Color {
        // 危险语义由电源图标与确认弹窗承接，文字保持普通层级，避免整行高饱和。
        .primary
    }

    private var symbolColor: Color {
        // 保留危险操作语义，但减少高饱和红色在菜单底部形成“主按钮”的错觉。
        role == .destructive ? Color(nsColor: .systemRed).opacity(0.62) : .secondary
    }

    private var hoverBackgroundColor: Color {
        guard isHovered else { return .clear }
        if role == .destructive {
            return Color(nsColor: .systemRed).opacity(0.03)
        }
        return Color.primary.opacity(0.055)
    }
}

private struct MenuPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(
                reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 1),
                value: configuration.isPressed
            )
    }
}

private struct MenuIconButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(7)
            .background(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.055), in: Circle())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .animation(
                reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 1),
                value: configuration.isPressed
            )
    }
}

enum MenuBarWindowPlacement {
    static func correctedOriginY(
        windowFrame: CGRect,
        screenFrame: CGRect,
        menuBarHeight: CGFloat
    ) -> CGFloat {
        let highestAllowedOrigin = screenFrame.maxY - max(0, menuBarHeight) - windowFrame.height
        return min(windowFrame.minY, highestAllowedOrigin)
    }
}

private struct MenuBarWindowPositionGuard: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        MenuBarWindowProbeView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? MenuBarWindowProbeView)?.scheduleAdjustment()
    }
}

private final class MenuBarWindowProbeView: NSView {
    private var adjustmentScheduled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleAdjustment()
    }

    override func layout() {
        super.layout()
        scheduleAdjustment()
    }

    func scheduleAdjustment() {
        guard !adjustmentScheduled else { return }
        adjustmentScheduled = true

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.adjustmentScheduled = false
            self.keepWindowBelowMenuBar()
        }
    }

    private func keepWindowBelowMenuBar() {
        guard let window, let screen = window.screen else { return }

        let currentFrame = window.frame
        let correctedY = MenuBarWindowPlacement.correctedOriginY(
            windowFrame: currentFrame,
            screenFrame: screen.frame,
            menuBarHeight: inferredMenuBarHeight(for: screen)
        )
        guard correctedY < currentFrame.minY - 0.5 else { return }

        // 全屏空间会把隐藏状态栏的锚点放到屏幕顶端；只修正垂直越界，保留系统计算的水平锚点。
        var correctedFrame = currentFrame
        correctedFrame.origin.y = correctedY
        window.setFrame(correctedFrame, display: true, animate: false)
    }

    private func inferredMenuBarHeight(for screen: NSScreen) -> CGFloat {
        let targetInset = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let visibleMenuBarInset = NSScreen.screens
            .map { max(0, $0.frame.maxY - $0.visibleFrame.maxY) }
            .max() ?? 0

        return max(NSStatusBar.system.thickness, max(targetInset, visibleMenuBarInset))
    }
}

#if DEBUG
    #Preview("菜单栏 · 等待迁移") {
        MenuBarContentView(store: .preview(.migrationRequired), updates: AppUpdateStore(), delegate: WorkspaceDelegate())
    }

    #Preview("菜单栏 · 服务可用") {
        MenuBarContentView(store: .preview(.ready), updates: AppUpdateStore(), delegate: WorkspaceDelegate())
    }
#endif
