import AppKit
import SwiftUI

/// 「打开」菜单用到的本机 App 信息：装没装、图标。
@MainActor
enum SessionOpenApps {
    private static var icons: [String: NSImage] = [:]

    static func installedBundleIDs() -> Set<String> {
        let all = [
            SessionOpenTarget.codexDesktopBundleID,
            SessionOpenTarget.claudeDesktopBundleID,
            SessionOpenTarget.antigravityDesktopBundleID,
        ] + TerminalApp.allCases.map(\.bundleID)
        return Set(all.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil })
    }

    static func icon(for target: SessionOpenTarget) -> NSImage? {
        if let cached = icons[target.bundleID] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target.bundleID) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        image.size = NSSize(width: 16, height: 16)
        icons[target.bundleID] = image
        return image
    }
}

/// Codex 桌面版没接本机 SSH 时的一次性说明：建议先配置，也允许直接打开。
@MainActor
enum CodexSharedHint {
    enum Choice: Equatable {
        case openAnyway(mute: Bool)
        case showGuide
        case cancel
    }

    static func present() -> Choice {
        let alert = NSAlert()
        alert.messageText = "Codex 桌面版还没有接入 Mimi 的共用服务"
        alert.informativeText = """
        在 Codex 桌面版里添加指向本机的 SSH 主机后，可以直接打开，手机和电脑能同时使用同一条会话。

        现在也可以直接打开。如果这条会话正被手机占用，Codex 桌面版会先报错；手机离开这条会话约 1 分钟后，点桌面版里的「重试」即可。
        """
        alert.addButton(withTitle: "仍然打开")
        alert.addButton(withTitle: "查看配置方法")
        alert.addButton(withTitle: "取消")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "不再提示"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .openAnyway(mute: alert.suppressionButton?.state == .on)
        case .alertSecondButtonReturn: return .showGuide
        default: return .cancel
        }
    }
}

/// 明确说明中断的目标与后果。回车默认取消，避免无意终止仍在运行的一轮。
@MainActor
enum SessionInterruptConfirmation {
    static func confirm(for session: DesktopSession, target: SessionOpenTarget) -> Bool {
        let alert = NSAlert()
        alert.messageText = "中断当前回合并在 \(target.title) 中继续？"
        let stateDescription: String = switch session.activity {
        case .waitingForApproval: "正在等待审批"
        case .waitingForInput: "正在等待回复"
        case .running, .idle, .failed: "正在运行"
        }
        let explanation = target == .antigravityDesktop
            ? "将先中断这一轮并等待其停稳，随后打开 Antigravity 新会话并预填续接提示词（不会自动发送）。"
            : "Mimi 会中断这一轮，等后台任务结束并释放会话后再打开。未完成的工作可能需要重新执行。"
        alert.informativeText = "「\(session.title)」当前\(stateDescription)。\n\n\(explanation)"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "中断并继续").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

@MainActor
enum ClaudeHandoffConfirmation {
    enum LoginChoice: Equatable, Sendable {
        case terminal, checkLogin, attemptImport, cancel
    }

    /// 桌面版没有公开的登录查询接口。仅本次尝试有效，不能从 CLI 的登录状态推断。
    static func loginChoice(for session: DesktopSession) -> LoginChoice {
        let alert = NSAlert()
        alert.messageText = "请先确认 Claude 桌面版已登录"
        let route = session.claudeProvider == .unknown ? "Mimi 无法确认当前模型服务。\n\n" : ""
        alert.informativeText = """
        \(route)请确认已在 Claude 桌面版登录并能使用 Code。桌面版可能使用不同的模型服务和计费方式。

        导入会话可能让 Claude 信任以下目录，请核对后再继续。
        \(session.cwd)
        """
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "在终端继续")
        alert.addButton(withTitle: "打开 Claude 检查登录")
        alert.addButton(withTitle: "已确认，尝试导入")
        return loginChoice(forResponse: alert.runModal())
    }

    static func loginChoice(forResponse answer: NSApplication.ModalResponse) -> LoginChoice {
        switch answer {
        case .alertSecondButtonReturn: return .terminal
        case .alertThirdButtonReturn: return .checkLogin
        case NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3):
            return .attemptImport
        default: return .cancel
        }
    }

    static func confirmInterrupt(for session: DesktopSession, target: SessionOpenTarget) -> Bool {
        SessionInterruptConfirmation.confirm(for: session, target: target)
    }

    static func confirmTerminalFallback(reason: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "无法在 Claude 桌面版导入原会话"
        alert.informativeText = reason
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "在终端继续")
        return alert.runModal() == .alertSecondButtonReturn
    }
}
