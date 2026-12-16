import SwiftUI

/// 首次连接一台电脑时的过渡界面。
///
/// 冷启动和切换电脑期间，居中的圆环和标题一起说明正在连接哪台电脑。
/// 圆环中心对准屏幕纵向正中。调用方应把它铺在整页上（而不是塞进列表行），
/// 会话页与工作区页的落点才会一致，切换 Tab 时圆环不跳。
struct ConnectionWarmUpView: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore

    /// 标题。默认写成"正在连接 <电脑名>"，调用方可替换成本页面更贴切的说法。
    var headline: String?
    /// 说明文案。默认解释"通道正在建立"，调用方可替换成本页面更贴切的说明。
    var message: String?

    var body: some View {
        LoadingStateView(title: resolvedHeadline, message: resolvedMessage)
            .accessibilityIdentifier("connection.warmUp")
    }

    /// 连接目标写在标题里。用户同时配对多台电脑时，"正在连接" 本身并不足以说明发生了什么。
    private var resolvedHeadline: String {
        if let headline, !headline.isEmpty {
            return headline
        }
        let targetName = appStore.connectionProfiles.first {
            $0.id == sessionStore.connectionSwitchTargetProfileID
        }?.displayName
        guard let displayName = targetName ?? appStore.activeConnectionProfile?.displayName,
              !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return L10n.text("ui.connecting_to_your_mac")
        }
        return L10n.format("ui.connecting_to_value", displayName)
    }

    private var resolvedMessage: String {
        message ?? L10n.text("ui.a_secure_channel_is_being_established_content_appears")
    }
}
