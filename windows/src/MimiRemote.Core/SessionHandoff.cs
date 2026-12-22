using System.Diagnostics;

namespace MimiRemote.Core;

public enum SessionTarget { CodexDesktop, Terminal }

public sealed record TerminalHandoffCommand(string Cwd, string[] Argv, Dictionary<string, string>? Env = null);

public static class SessionHandoff
{
    public const string DesktopPackage = "OpenAI.Codex_2p2nqsd0c76g0";
    public const string Unavailable = "会话信息已变化，请刷新列表后重新选择。";
    public const string InvalidCommand = "无法识别电脑服务返回的接续命令，请更新电脑端后重试。";

    public static bool Supported(string runtime) => runtime is "codex" or "claude";

    public static SessionTarget Preferred(DesktopSession row, bool desktopInstalled, bool preferTerminal) =>
        row.Runtime == "codex" && desktopInstalled && (!preferTerminal || DisabledReason(row, SessionTarget.Terminal, true) is not null)
            ? SessionTarget.CodexDesktop : SessionTarget.Terminal;

    public static string? DisabledReason(DesktopSession row, SessionTarget target, bool desktopInstalled)
    {
        if (!Supported(row.Runtime)) { return "请在原助手中继续这条会话。"; }
        if (!ValidId(row.ThreadId)) { return "无法识别会话编号，请刷新后重试。"; }
        if (target == SessionTarget.CodexDesktop)
        {
            if (row.Runtime != "codex") { return "只有 Codex 会话能在 Codex 桌面版打开。"; }
            return desktopInstalled ? null : "未检测到 Codex 桌面版。";
        }
        if (target != SessionTarget.Terminal) { return Unavailable; }
        if (!LocalPath(row.Cwd)) { return "这条会话没有可用的 Windows 本机工作目录。"; }
        if (!string.IsNullOrWhiteSpace(row.Holder)) { return row.Holder + "，请先在原窗口结束使用。"; }
        return row.Activity switch
        {
            SessionActivity.Idle or SessionActivity.Failed => null,
            SessionActivity.Unknown => "暂时无法确认会话状态，请刷新后重试。",
            _ => "请等当前回合结束后再在终端继续。",
        };
    }

    public static Uri DesktopUri(DesktopSession row)
    {
        if (DisabledReason(row, SessionTarget.CodexDesktop, true) is { } reason) { throw new InvalidOperationException(reason); }
        return new Uri("codex://threads/" + row.ThreadId);
    }

    public static string[] Arguments(DesktopSession row)
    {
        if (DisabledReason(row, SessionTarget.Terminal, false) is { } reason) { throw new InvalidOperationException(reason); }
        string[] args = ["handoff-command", "--runtime", row.Runtime, "--thread", row.ThreadId, "--cwd", row.Cwd];
        return row.Runtime == "codex" ? [.. args, "--windows-local"] : args;
    }

    // 只接受当前会话的原生命令。工作目录和环境均经进程 API 传递，不拼接脚本或调用命令解释器。
    public static ProcessStartInfo TerminalStart(DesktopSession row, TerminalHandoffCommand command)
    {
        if (DisabledReason(row, SessionTarget.Terminal, false) is { } reason) { throw new InvalidOperationException(reason); }
        var verb = row.Runtime == "codex" ? "resume" : "--resume";
        var environmentKey = row.Runtime == "codex" ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR";
        if (command.Argv is not [var exe, var action, var id] || action != verb || id != row.ThreadId
            || !LocalPath(exe) || !string.Equals(Path.GetFileName(exe), row.Runtime + ".exe", StringComparison.OrdinalIgnoreCase)
            || !LocalPath(command.Cwd) || !string.Equals(Normalize(row.Cwd), Normalize(command.Cwd), StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidDataException(InvalidCommand);
        }
        var start = new ProcessStartInfo(exe)
        {
            UseShellExecute = false,
            CreateNoWindow = false,
            WorkingDirectory = command.Cwd,
        };
        start.ArgumentList.Add(verb);
        start.ArgumentList.Add(row.ThreadId);
        if (command.Env is not null)
        {
            foreach (var (key, value) in command.Env)
            {
                if (key != environmentKey || !LocalPath(value)) { throw new InvalidDataException(InvalidCommand); }
                start.Environment[key] = value;
            }
        }
        return start;
    }

    private static string Normalize(string path) => Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));
    private static bool ValidId(string? id) => id is { Length: >= 8 and <= 64 } && char.IsAsciiLetterOrDigit(id[0])
        && id.All(ch => char.IsAsciiLetterOrDigit(ch) || ch == '-');

    private static readonly System.Buffers.SearchValues<char> InvalidPath = System.Buffers.SearchValues.Create(":\"<>|?*");
    private static bool LocalPath(string? value) => value is { Length: >= 3 }
        && char.IsAsciiLetter(value[0]) && value[1] == ':' && value[2] is '\\' or '/'
        && !value.Any(char.IsControl) && value.AsSpan(2).IndexOfAny(InvalidPath) < 0;
}
