import SwiftUI

/// 输入卡已有一层玻璃。内部控件只加色面，避免每个按钮再叠一层玻璃或边框。
private struct ConversationControlFill: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let alpha = (dark ? 0.11 : 0.055) * (contrast == .increased ? 1.6 : 1)
        content.background(Color.primary.opacity(alpha), in: Capsule())
    }
}

extension View {
    /// 36 点为可见高度，调用方在按钮标签外层保留 44 点触摸区域。
    func composerCapsule(horizontalPadding: CGFloat = 10) -> some View {
        padding(.horizontal, horizontalPadding)
            .frame(minHeight: 36)
            .modifier(ConversationControlFill())
    }

    func composerCircle() -> some View {
        frame(width: 36, height: 36)
            .modifier(ConversationControlFill())
    }

    /// 保留文件胶囊的高度、分隔和触区。外沿和输入区一样只用浅填充。
    func conversationActionCapsule() -> some View {
        padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: 34)
            .modifier(ConversationControlFill())
            .frame(minHeight: ConversationMetrics.hitTarget)
            .contentShape(Rectangle())
    }
}

/// 继承缩略图的预留尺寸，文件网格的窄格只显示进度，读屏始终朗读完整状态。
struct ConversationImagePlaceholder: View {
    let font: Font
    let foreground: Color
    let background: Color

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .tint(foreground)
            ViewThatFits(in: .horizontal) {
                Text(L10n.text("ui.picture_loading"))
                    .font(font)
                    .fixedSize()
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .foregroundStyle(foreground)
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("ui.picture_loading"))
    }
}
