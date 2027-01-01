using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace MimiRemote.Core;

public readonly record struct ClientStartup(bool Background, bool PairRequested)
{
    // 旧安装器回退时会留下 app 目录。即使用户点击了旧的 WinUI 快捷方式也要让出托盘。
    public bool ShouldLaunch(bool installed, bool legacyTrayExists) =>
        !legacyTrayExists && (!Background || installed);

    public bool ShowWindow => !Background || PairRequested;

    public static ClientStartup FromArguments(string[] arguments) => new(
        arguments.Contains("--background", StringComparer.Ordinal),
        arguments.Contains("--pair", StringComparer.Ordinal));

    [SupportedOSPlatform("windows")]
    public static ClientStartup FromRedirectedArguments(string? arguments)
    {
        if (string.IsNullOrWhiteSpace(arguments)) { return default; }

        // WinUI 重定向给出的是命令行文本。补上程序名，让首个参数也按普通参数的引号规则解析，
        // 避免安装路径或其他参数里的 “--pair” 等片段触发操作。
        var argv = CommandLineToArgvW("MimiRemote.exe " + arguments, out var count);
        if (argv == 0) { return default; }
        try
        {
            var tokens = new string[count - 1];
            for (var i = 1; i < count; i++)
            {
                tokens[i - 1] = Marshal.PtrToStringUni(Marshal.ReadIntPtr(argv, i * IntPtr.Size)) ?? "";
            }
            return FromArguments(tokens);
        }
        finally { LocalFree(argv); }
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern nint CommandLineToArgvW(string commandLine, out int count);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern nint LocalFree(nint memory);
}
