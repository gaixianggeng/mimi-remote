import Foundation
import UserNotifications

/// 在设备上补全提醒正文。终态的标题只写结果，名称受通知预览设置保护。
///
/// 隐私边界：Provider 与 APNs 只见枚举与摘要；标题、项目、主机名来自 App 写进
/// App Group 的本地缓存。只记无内容的枚举计数，不发起任何网络请求。
final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNNotificationContent?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        lock.withLock {
            self.contentHandler = contentHandler
            self.bestAttemptContent = request.content
        }
        let content = Self.rewrittenContent(for: request.content) ?? request.content
        deliver(content)
    }

    /// 系统即将回收扩展：把手上最好的版本交出去，绝不让 contentHandler 落空。
    override func serviceExtensionTimeWillExpire() {
        let content = lock.withLock { bestAttemptContent }
        if let content {
            deliver(content)
            NotificationTitleCache.Statistics.record(.timeout)
        }
    }

    /// 缺少标题时仍可使用独立来源索引，缺少可信来源时不显示孤立标题。
    static func rewrittenContent(for content: UNNotificationContent) -> UNNotificationContent? {
        guard let notification = LockScreenApprovalNotification(userInfo: content.userInfo),
              let mutable = content.mutableCopy() as? UNMutableNotificationContent else {
            return nil
        }
        let lookup = NotificationTitleCache.lookup(
            profileTag: notification.profileID,
            runtime: notification.runtime.rawValue,
            sessionTag: notification.sessionTag
        )
        NotificationTitleCache.Statistics.record(lookup.outcome)
        guard NotificationContentRewriter.rewrite(
            mutable,
            notification: notification,
            entry: lookup.entry,
            showsHostName: lookup.showsHostName,
            sourceName: lookup.hostName,
            localize: localize
        ) else {
            return nil
        }
        return mutable
    }

    /// 扩展包自带 Localizable.xcstrings，语言跟随系统设置，与 APNs 系统渲染路径一致。
    private static func localize(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: key, table: "Localizable")
    }

    /// contentHandler 只能调用一次；didReceive 与 timeWillExpire 谁先到谁交付。
    private func deliver(_ content: UNNotificationContent) {
        let handler: ((UNNotificationContent) -> Void)? = lock.withLock {
            let handler = contentHandler
            contentHandler = nil
            return handler
        }
        handler?(content)
    }
}
