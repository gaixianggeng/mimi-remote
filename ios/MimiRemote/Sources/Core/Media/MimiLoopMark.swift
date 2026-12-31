import SwiftUI

/// 由 mi 母版导出的 5:3 透明模板。字标不承载状态，读屏由所在的卡片提供。
struct MimiLoopMark: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    let width: CGFloat
    var template = "LiveActivityAppIcon"

    static func ink(for scheme: ColorScheme) -> Color {
        switch scheme {
        case .dark: Color(red: 214 / 255, green: 143 / 255, blue: 143 / 255)
        default: Color(red: 72 / 255, green: 20 / 255, blue: 53 / 255)
        }
    }

    var body: some View {
        Image(template)
            .renderingMode(.template)
            .resizable()
            .frame(width: width, height: width * 3 / 5)
            .foregroundStyle(contrast == .increased ? Color.primary : Self.ink(for: colorScheme))
            .accessibilityHidden(true)
    }
}
