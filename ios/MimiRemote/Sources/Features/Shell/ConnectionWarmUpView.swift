import SwiftUI

/// 首次连接一台电脑时的过渡界面。
///
/// 冷启动和切换电脑共用这一页。字标在会话页、工作区页上保持同一个中心。
struct ConnectionWarmUpView: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore

    /// 说明文案。默认解释"通道正在建立"，调用方可替换成本页面更贴切的说明。
    var message: String?

    var body: some View {
        LoadingStateView(title: resolvedHeadline, message: resolvedMessage, indicator: .connection)
            .accessibilityIdentifier("connection.warmUp")
    }

    /// 连接目标写在标题里。用户同时配对多台电脑时，"正在连接" 本身并不足以说明发生了什么。
    private var resolvedHeadline: String {
        let names = ConnectionProfileDisplayNames(appStore.connectionProfiles)
        guard let displayName = names.standaloneName(for: sessionStore.connectionSwitchTargetProfileID)
                ?? names.standaloneName(for: appStore.activeConnectionProfileID),
              !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return L10n.text("ui.connecting_to_your_mac")
        }
        return L10n.format("ui.connecting_to_value", displayName)
    }

    private var resolvedMessage: String {
        message ?? L10n.text("ui.a_secure_channel_is_being_established_content_appears")
    }
}
