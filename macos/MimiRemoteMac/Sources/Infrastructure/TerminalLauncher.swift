import AppKit
import Foundation

/// 在本机终端继续一条会话所需的命令，由 agentd 按配置生成（#991）。
struct TerminalHandoffCommand: Decodable, Equatable, Sendable {
    let cwd: String
    let argv: [String]
    /// 决定会话存放位置的环境变量（如 CLAUDE_CONFIG_DIR）；旧版 agentd 不给。
    var env: [String: String]? = nil
    /// 启动前需要剥离的宿主环境变量名或前缀通配（如 __CFBundleIdentifier、ANTIGRAVITY_*）；旧版 agentd 不给。
    var unsetEnv: [String]? = nil
}

enum TerminalLaunchError: LocalizedError, Equatable {
    case invalidCommand
    case appNotInstalled(String)
    case scriptPreparationFailed
    case appUnavailable(String)
    case appNotReady(String)
    case commandRejected(String)

    var errorDescription: String? {
        switch self {
        case .invalidCommand:
            "没有可以在终端运行的命令。"
        case .appNotInstalled(let appTitle):
            "没有找到 \(appTitle)。"
        case .scriptPreparationFailed:
            "没能准备继续会话的终端命令。请重试。"
        case .appUnavailable(let appTitle):
            "没能在\(appTitle)里打开。请确认\(appTitle)可以正常启动后重试。"
        case .appNotReady(let appTitle):
            "\(appTitle) 的窗口没有就绪。请打开 \(appTitle) 后重试。"
        case .commandRejected(let appTitle):
            "\(appTitle) 没有接受继续会话的命令。请重试。"
        }
    }
}

/// 把命令写成一次性的 .command 脚本，交给用户选的终端打开。
/// 不用 AppleScript 控制终端，免去「自动化」授权。
enum TerminalLauncher {
    static func script(for command: TerminalHandoffCommand) -> String {
        let invocation = command.argv.map(shellQuoted).joined(separator: " ")
        let unsets = unsetStatements(for: command.unsetEnv ?? [])
        // 变量名只接受常规形式，值一律单引号转义，不能借此注入命令。
        let exports = (command.env ?? [:])
            .filter { $0.key.range(of: "^[A-Z_][A-Z0-9_]*$", options: .regularExpression) != nil }
            .sorted { $0.key < $1.key }
            .map { "export \($0.key)=\(shellQuoted($0.value))\n" }
            .joined()
        return """
        #!/bin/zsh -l
        # Mimi Remote：在终端继续会话。脚本只用一次，打开后即删除。
        rm -f -- "$0"
        \(unsets)\(exports)cd -- \(shellQuoted(command.cwd)) || exit 1
        exec \(invocation)

        """
    }

    /// 剥离可能污染 CLI 数据目录的宿主环境变量；只接受常规变量名或 `PREFIX_*` 通配，防止命令注入。
    private static func unsetStatements(for patterns: [String]) -> String {
        var seen = Set<String>()
        var lines: [String] = []
        var usedPrefixLoop = false
        for pattern in patterns where seen.insert(pattern).inserted {
            if pattern.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil {
                lines.append("unset \(pattern) 2>/dev/null || true")
            } else if pattern.range(of: "^[A-Za-z_][A-Za-z0-9_]*\\*$", options: .regularExpression) != nil {
                usedPrefixLoop = true
                lines.append("for _mimi_env in ${(k)parameters[(I)\(pattern)]}; do unset \"$_mimi_env\" 2>/dev/null || true; done")
            }
        }
        if usedPrefixLoop {
            lines.append("unset _mimi_env 2>/dev/null || true")
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// POSIX 单引号转义：单引号内一切按字面量处理，只有单引号本身要拆开拼接。
    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Herdr 的窗口命令：在当前空间开一个新标签运行脚本。用单个 JSON 参数，标题里的任何字符都不会被当成选项。
    static func herdrArguments(scriptPath: String, cwd: String, title: String) -> [String] {
        let payload: [String: Any] = [
            "name": String(title.prefix(40)),
            "folder": cwd,
            "argv": ["/bin/zsh", "-l", scriptPath],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
        return ["do", "tab.new", String(decoding: data, as: UTF8.self)]
    }

    static func userFacingError(_ error: Error, appTitle: String) -> TerminalLaunchError {
        if let terminalError = error as? TerminalLaunchError {
            return terminalError
        }
        return .appUnavailable(appTitle)
    }

    @MainActor
    static func launch(_ command: TerminalHandoffCommand, in app: TerminalApp, title: String) async throws {
        guard !command.argv.isEmpty else { throw TerminalLaunchError.invalidCommand }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleID) else {
            throw TerminalLaunchError.appNotInstalled(app.title)
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: "mimi-handoff", directoryHint: .isDirectory)
        let url = directory.appending(path: "continue-\(UUID().uuidString.prefix(8)).command")
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            try Data(script(for: command).utf8).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch {
            throw TerminalLaunchError.scriptPreparationFailed
        }
        do {
            switch app {
            case .herdr:
                try await openInHerdr(appURL: appURL, scriptPath: url.path, cwd: command.cwd, title: title)
            case .ghostty, .terminal:
                _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw userFacingError(error, appTitle: app.title)
        }
    }

    /// Herdr 不接收脚本文件，要经它自带的窗口命令开标签；窗口没开时先打开并等它就绪。
    @MainActor
    private static func openInHerdr(appURL: URL, scriptPath: String, cwd: String, title: String) async throws {
        let executable = appURL.appending(path: "Contents/MacOS/Herdr")
        _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        var ready = false
        for _ in 0..<20 {
            let status = try? await ProcessExecutor.shared.run(executable: executable, arguments: ["status"], timeout: .seconds(5))
            if status?.status == 0 { ready = true; break }
            try await Task.sleep(for: .milliseconds(500))
        }
        guard ready else { throw TerminalLaunchError.appNotReady(TerminalApp.herdr.title) }
        let result = try await ProcessExecutor.shared.run(
            executable: executable,
            arguments: herdrArguments(scriptPath: scriptPath, cwd: cwd, title: title),
            timeout: .seconds(10)
        )
        guard result.status == 0 else {
            throw TerminalLaunchError.commandRejected(TerminalApp.herdr.title)
        }
    }
}
