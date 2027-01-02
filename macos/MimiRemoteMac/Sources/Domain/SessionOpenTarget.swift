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
    case antigravityDesktop
    case terminal(TerminalApp)

    static let codexDesktopBundleID = "com.openai.codex"
    static let antigravityDesktopBundleID = "com.google.antigravity"

    /// 写进偏好设置的值。
    var storageValue: String {
        switch self {
        case .codexDesktop: "desktop.codex"
        case .antigravityDesktop: "desktop.antigravity"
        case .terminal(let app): "terminal." + app.rawValue
        }
    }

    init?(storageValue: String) {
        switch storageValue {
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
        case .codexDesktop: "Codex 桌面版"
        case .antigravityDesktop: "Antigravity"
        case .terminal(let app): app.title
        }
    }

    var bundleID: String {
        switch self {
        case .codexDesktop: Self.codexDesktopBundleID
        case .antigravityDesktop: Self.antigravityDesktopBundleID
        case .terminal(let app): app.bundleID
        }
    }

    var isDesktopApp: Bool {
        switch self {
        case .codexDesktop, .antigravityDesktop: true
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
            let terminals = TerminalApp.allCases
                .filter { installedBundleIDs.contains($0.bundleID) }
                .map(SessionOpenTarget.terminal)
            if !terminals.isEmpty {
                result.append(contentsOf: terminals)
            } else if desktopTarget == nil || !installedBundleIDs.contains(desktopTarget!.bundleID) {
                // 没有检测到其他终端且桌面版未安装（或无桌面版）时，保留系统终端兜底。
                result.append(.terminal(.terminal))
            }
        }
        return result
    }

    /// 「打开」左半边用的去处：上次选的还在就用它，否则用第一个装着的。
    static func preferred(stored: String?, candidates: [SessionOpenTarget], installedBundleIDs: Set<String>) -> SessionOpenTarget? {
        if let stored, let target = SessionOpenTarget(storageValue: stored), candidates.contains(target) {
            return target
        }
        return candidates.first { installedBundleIDs.contains($0.bundleID) } ?? candidates.first
    }

    /// 现在不能用这个去处打开的原因；nil 表示可以。
    func unavailableReason(for session: DesktopSession, installedBundleIDs: Set<String>) -> String? {
        switch self {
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

    func buttonTitle(for session: DesktopSession) -> String {
        "打开"
    }
}
