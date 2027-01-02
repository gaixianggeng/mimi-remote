import AppKit
import CoreFoundation

enum ClaudeDesktopLink {
    private static let policyKey = "disableDeepLinkRegistration"

    static func supportsVersion(_ version: String?) -> Bool {
        guard let version else { return false }
        let parts = version.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) } && Int(part) != nil
        }) else { return false }
        return !parts.prefix(3).compactMap { Int($0) }.lexicographicallyPrecedes([1, 1, 9669])
    }

    static func resumeURL(threadID: String) -> URL? {
        guard ClaudeHandoffEligibility.isValidSessionID(threadID) else { return nil }
        var components = URLComponents()
        components.scheme = "claude"
        components.host = "resume"
        components.queryItems = [URLQueryItem(name: "session", value: threadID)]
        return components.url
    }

    static func evaluate(
        installed: Bool,
        version: String?,
        handlerBundleID: String?,
        policyDisabled: Bool
    ) -> ClaudeDesktopAvailability {
        guard installed else { return .notInstalled }
        guard !policyDisabled else { return .disabledByPolicy }
        guard handlerBundleID == SessionOpenTarget.claudeDesktopBundleID else { return .invalidHandler }
        guard supportsVersion(version) else { return .unsupportedVersion }
        return .available
    }

    /// 只读系统合并后的受管键，不接触 Claude 账户、凭据或私有会话数据库。
    private static func deepLinksDisabled() -> Bool {
        let key = policyKey as CFString
        let domain = SessionOpenTarget.claudeDesktopBundleID as CFString
        if CFPreferencesAppValueIsForced(key, domain) {
            return (CFPreferencesCopyAppValue(key, domain) as? Bool) ?? true
        }
        // Desktop 也会直接读取设备和用户的受管 plist。普通用户偏好不作为管理策略。
        guard let library = FileManager.default.urls(for: .libraryDirectory, in: .localDomainMask).first else { return true }
        let managed = library.appendingPathComponent("Managed Preferences", isDirectory: true)
        for folder in [managed, managed.appendingPathComponent(NSUserName(), isDirectory: true)] {
            let file = folder.appendingPathComponent(SessionOpenTarget.claudeDesktopBundleID + ".plist")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            guard let data = try? Data(contentsOf: file),
                  let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                return true
            }
            if managedDeepLinksDisabled(values) { return true }
        }
        return false
    }

    static func managedDeepLinksDisabled(_ values: [String: Any]) -> Bool {
        guard let value = values[policyKey] else { return false }
        return (value as? Bool) ?? true
    }

    @MainActor
    private static func resolve(link: URL) -> (ClaudeDesktopAvailability, URL?) {
        let workspace = NSWorkspace.shared
        let application = workspace.urlForApplication(withBundleIdentifier: SessionOpenTarget.claudeDesktopBundleID)
        let handler = workspace.urlForApplication(toOpen: link)
        let bundle = handler.flatMap { Bundle(url: $0) }
        let status = evaluate(
            installed: application != nil,
            version: bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            handlerBundleID: bundle?.bundleIdentifier,
            policyDisabled: deepLinksDisabled()
        )
        return (status, handler)
    }

    @MainActor
    static func availability() -> ClaudeDesktopAvailability {
        guard let link = URL(string: "claude://resume") else { return .invalidHandler }
        return resolve(link: link).0
    }

    @MainActor
    static func openForLogin() async throws {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: SessionOpenTarget.claudeDesktopBundleID),
              Bundle(url: app)?.bundleIdentifier == SessionOpenTarget.claudeDesktopBundleID else {
            throw AgentClientError.commandFailed("没有找到 Claude 桌面版。")
        }
        do {
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        } catch {
            throw AgentClientError.commandFailed("没能启动 Claude 桌面版，请手动打开并检查登录。")
        }
    }

    /// 系统接受打开请求后，调用方还需观察该会话的 Desktop 持有方。
    @MainActor
    static func open(threadID: String) async throws {
        guard let link = resumeURL(threadID: threadID) else {
            throw AgentClientError.commandFailed("Claude 会话 ID 无效，请刷新后重试。")
        }
        let (status, application) = resolve(link: link)
        guard status == .available, let application else {
            throw AgentClientError.commandFailed(status.reason ?? "无法确认 Claude 桌面版是否可用。")
        }
        do {
            _ = try await NSWorkspace.shared.open([link], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration())
        } catch {
            throw AgentClientError.commandFailed("没能向 Claude 桌面版发送打开请求，请检查应用或在终端继续。")
        }
    }
}
