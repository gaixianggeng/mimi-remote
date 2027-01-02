import Foundation

/// 能接手「在终端继续」的终端（#991）。只列实测过能运行启动脚本的。
enum TerminalApp: String, CaseIterable, Sendable {
    case ghostty
    case herdr
    case terminal

    var bundleID: String {
        switch self {
        case .ghostty: "com.mitchellh.ghostty"
        case .herdr: "dev.herdr.app"
        case .terminal: "com.apple.Terminal"
        }
    }

    var title: String {
        switch self {
        case .ghostty: "Ghostty"
        case .herdr: "Herdr"
        case .terminal: "终端"
        }
    }
}

/// 会话行「打开」按钮可选的去处：对应桌面版，或电脑上装着的终端。
enum SessionOpenTarget: Hashable, Sendable {
    case codexDesktop
    case claudeDesktop
    case antigravityDesktop
    case terminal(TerminalApp)

    static let claudeDesktopBundleID = "com.anthropic.claudefordesktop"
    static let codexDesktopBundleID = "com.openai.codex"
    static let antigravityDesktopBundleID = "com.google.antigravity"

    /// 写进偏好设置的值。
    var storageValue: String {
        switch self {
        case .claudeDesktop: "desktop.claude"
        case .codexDesktop: "desktop.codex"
        case .antigravityDesktop: "desktop.antigravity"
        case .terminal(let app): "terminal." + app.rawValue
        }
    }

    init?(storageValue: String) {
        switch storageValue {
        case "desktop.claude": self = .claudeDesktop
        case "desktop.codex": self = .codexDesktop
        case "desktop.antigravity": self = .antigravityDesktop
        default:
            guard storageValue.hasPrefix("terminal."),
                  let app = TerminalApp(rawValue: String(storageValue.dropFirst("terminal.".count)))
            else { return nil }
            self = .terminal(app)
        }
    }

    var title: String {
        switch self {
        case .claudeDesktop: "Claude 桌面版"
        case .codexDesktop: "Codex 桌面版"
        case .antigravityDesktop: "Antigravity"
        case .terminal(let app): app.title
        }
    }

    var bundleID: String {
        switch self {
        case .claudeDesktop: Self.claudeDesktopBundleID
        case .codexDesktop: Self.codexDesktopBundleID
        case .antigravityDesktop: Self.antigravityDesktopBundleID
        case .terminal(let app): app.bundleID
        }
    }

    var isDesktopApp: Bool {
        switch self {
        case .codexDesktop, .claudeDesktop, .antigravityDesktop: true
        case .terminal: false
        }
    }

    var systemImage: String {
        isDesktopApp ? "macwindow" : "terminal"
    }

    /// 桌面打开与终端续接独立判定（#1787）：即使运行时不支持终端续接，也可以列出对应的桌面目标。
    static func candidates(for runtime: SessionRuntime, installedBundleIDs: Set<String>) -> [SessionOpenTarget] {
        buildCandidates(
            desktopTarget: runtime.desktopOpenTarget,
            supportsTerminal: runtime.supportsTerminalHandoff,
            installedBundleIDs: installedBundleIDs
        )
    }

    /// 按具体会话判断是否提供打开目标：桌面目标与终端目标分别判定，
    /// Antigravity 桌面版（other）与未知来源会话仍提供 Antigravity 桌面续接，但不暴露误导性的终端入口。
    static func candidates(for session: DesktopSession, installedBundleIDs: Set<String>) -> [SessionOpenTarget] {
        buildCandidates(
            desktopTarget: session.desktopOpenTarget,
            supportsTerminal: session.supportsTerminalHandoff,
            installedBundleIDs: installedBundleIDs
        )
    }

    private static func buildCandidates(
        desktopTarget: SessionOpenTarget?,
        supportsTerminal: Bool,
        installedBundleIDs: Set<String>
    ) -> [SessionOpenTarget] {
        var result: [SessionOpenTarget] = []
        if let desktopTarget {
            result.append(desktopTarget)
        }
        if supportsTerminal {
            let desktopInstalled = desktopTarget.map { installedBundleIDs.contains($0.bundleID) } ?? false
            let terminals = TerminalApp.allCases
                .filter { installedBundleIDs.contains($0.bundleID) }
                .map(SessionOpenTarget.terminal)
            if !terminals.isEmpty {
                result.append(contentsOf: terminals)
            } else if desktopTarget == .claudeDesktop || !desktopInstalled {
                // Claude 即使安装了桌面版，也可能因登录或第三方网关而需要终端。
                result.append(.terminal(.terminal))
            }
        }
        return result
    }

    /// Claude 首选终端。只有保存过桌面版偏好且本次资格检查通过，才将其设为主按钮。
    static func preferred(
        stored: String?,
        candidates: [SessionOpenTarget],
        installedBundleIDs: Set<String>,
        claudeDesktopAllowed: Bool = false
    ) -> SessionOpenTarget? {
        if candidates.contains(.claudeDesktop) {
            if let stored, let target = Self(storageValue: stored), candidates.contains(target),
               installedBundleIDs.contains(target.bundleID), target != .claudeDesktop || claudeDesktopAllowed {
                return target
            }
            return candidates.first { !$0.isDesktopApp }
        }
        if let stored, let target = SessionOpenTarget(storageValue: stored), candidates.contains(target) {
            return target
        }
        return candidates.first { installedBundleIDs.contains($0.bundleID) } ?? candidates.first
    }

    /// 现在不能用这个去处打开的原因；nil 表示可以。
    func unavailableReason(
        for session: DesktopSession,
        installedBundleIDs: Set<String>,
        claudeDesktop: ClaudeDesktopAvailability = .notInstalled
    ) -> String? {
        switch self {
        case .claudeDesktop:
            return ClaudeHandoffEligibility.unavailableReason(
                for: session,
                target: self,
                desktop: installedBundleIDs.contains(bundleID) ? claudeDesktop : .notInstalled
            )
        case .codexDesktop:
            guard session.runtime == .codex else { return "只有 Codex 会话能在 Codex 桌面版打开。" }
            return installedBundleIDs.contains(bundleID) ? nil : "没有找到 Codex 桌面版。"
        case .antigravityDesktop:
            return DesktopSessionActions.antigravityDesktopUnavailableReason(
                for: session,
                installedBundleIDs: installedBundleIDs
            )
        case .terminal:
            return DesktopSessionActions.terminalUnavailableReason(for: session)
        }
    }

    func menuTitle(for session: DesktopSession, reason: String?) -> String {
        if let reason {
            return "\(title)（\(reason.trimmingCharacters(in: CharacterSet(charactersIn: "。")))）"
        }
        if self == .claudeDesktop { return "Claude 桌面版（需确认登录）…" }
        if session.runtime == .claude, case .terminal(let app) = self {
            return app == .terminal ? "在终端继续" : "在 \(app.title) 继续"
        }
        return title
    }

    func buttonTitle(for session: DesktopSession) -> String {
        "打开"
    }
}
