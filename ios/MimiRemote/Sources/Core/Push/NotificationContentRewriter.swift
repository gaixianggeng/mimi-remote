import Foundation
import UserNotifications

/// 终态标题只说结果。名称保留在受系统预览设置保护的正文，不会发给通知服务。
/// 这个文件同时编译进通知扩展，只允许依赖 Foundation 与 UserNotifications。
enum NotificationContentRewriter {
    static func runtimeDisplayName(_ runtime: LockScreenApprovalNotification.Runtime) -> String {
        switch runtime {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .agy: return "Antigravity"
        case .deepseek: return "DeepSeek"
        }
    }

    /// 有标题后正文不再带「· 会话 7D92」后缀，因此用独立的 `.titled` key；
    /// 旧 key 继续服务缓存未命中与旧版 Provider 的系统渲染路径。
    static func bodyLocalizationKey(for notification: LockScreenApprovalNotification) -> String? {
        switch notification.event {
        case .completed: return "push.message.body.completed.titled"
        case .failed: return "push.message.body.failed.titled"
        case .interrupted: return "push.message.body.interrupted.titled"
        case .holderWaiting: return "ui.notification_holder_waiting_body"
        case .pending:
            guard notification.kind != .message else { return nil }
            return "push.approval.body.\(notification.kind.rawValue).titled"
        case .resolved:
            // 静默通知，没有可见内容可改。
            return nil
        }
    }

    /// 副标题保持一行：运行时 · 项目（· 主机，仅多档案时）。
    static func subtitle(
        entry: NotificationTitleCache.Entry,
        runtime: LockScreenApprovalNotification.Runtime,
        showsHostName: Bool
    ) -> String {
        var components = [runtimeDisplayName(runtime)]
        if !entry.project.isEmpty {
            components.append(entry.project)
        }
        if showsHostName, !entry.hostName.isEmpty {
            components.append(entry.hostName)
        }
        return components.joined(separator: " · ")
    }

    /// 即使没有本机缓存，也要按事件显示结果并消除旧服务下发的普通提示音。
    @discardableResult
    static func rewrite(
        _ content: UNMutableNotificationContent,
        notification: LockScreenApprovalNotification,
        entry: NotificationTitleCache.Entry?,
        showsHostName: Bool = false,
        sourceName: String? = nil,
        localize: (String) -> String
    ) -> Bool {
        switch notification.event {
        case .completed, .interrupted, .failed:
            guard let key = bodyLocalizationKey(for: notification) else { return false }
            // 旧 Provider 只用 session_tag 分组。扩展可用现有匿名字段补齐来源，
            // 让同名、同线程号的两台电脑在通知中心保持独立。
            content.threadIdentifier = [notification.profileID, notification.runtime.rawValue,
                                        notification.sessionTag].joined(separator: ".")
            let result = localize(key)
            if notification.event != .failed { content.sound = nil }
            content.interruptionLevel = .active
            guard result != key, !result.isEmpty else { return true }
            let runtime = runtimeDisplayName(notification.runtime)
            let host = sourceName ?? entry?.hostName ?? ""
            let title = entry?.title ?? ""
            content.title = result
            content.subtitle = ""
            if title.isEmpty, host.isEmpty {
                let fallbackKey = "push.message.body.no_title_or_source"
                let format = localize(fallbackKey)
                if format != fallbackKey, !format.isEmpty {
                    content.body = String(format: format, runtime)
                }
                return true
            }
            let details = [title, runtime, showsHostName || title.isEmpty ? host : ""]
            content.body = details.filter { !$0.isEmpty }.joined(separator: " · ")
            return true
        case .pending, .holderWaiting, .resolved:
            break
        }
        // 兼容升级前已经在途的旧消息。
        guard let entry, !entry.title.isEmpty,
              let bodyKey = bodyLocalizationKey(for: notification) else {
            return false
        }
        content.title = entry.title
        content.subtitle = subtitle(entry: entry, runtime: notification.runtime, showsHostName: showsHostName)
        let body = localize(bodyKey)
        // 缓存命中但扩展包里缺这条文案时保留系统已渲染的正文，不能显示裸 key。
        if body != bodyKey, !body.isEmpty {
            content.body = body
        }
        return true
    }
}
