using System.Diagnostics;
using MimiRemote.App.ViewModels;
using MimiRemote.Core;
using Windows.System;

namespace MimiRemote.App;

internal sealed class WindowsSessionLauncher(ClientContext context) : ISessionLauncher
{
    public bool PreferTerminal => context.Preferences.PreferCodexTerminal;

    public async Task<bool> DetectDesktopAsync()
    {
        if (context.Preview) { return false; }
        try
        {
            return await Launcher.QueryUriSupportAsync(new Uri("codex://threads/"), LaunchQuerySupportType.Uri,
                SessionHandoff.DesktopPackage) == LaunchQuerySupportStatus.Available;
        }
        catch (Exception error) when (error is InvalidOperationException or System.Runtime.InteropServices.COMException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    public async Task<bool> OpenDesktopAsync(Uri uri)
    {
        if (context.Preview) { return false; }
        return await Launcher.LaunchUriAsync(uri, new LauncherOptions
        {
            TargetApplicationPackageFamilyName = SessionHandoff.DesktopPackage,
        });
    }

    public Task<TerminalHandoffCommand> PrepareAsync(string[] arguments, CancellationToken token) =>
        context.Agent.ReadAsync<TerminalHandoffCommand>(arguments, token);

    public void StartTerminal(ProcessStartInfo start)
    {
        if (context.Preview || !Directory.Exists(start.WorkingDirectory) || !File.Exists(start.FileName))
        {
            throw new InvalidOperationException("无法找到本机助手或工作目录。");
        }
        // WinUI 没有父控制台，由 Windows 为控制台程序分配用户的默认终端。
        using var process = Process.Start(start) ?? throw new InvalidOperationException("无法启动终端。");
    }

    public void Remember(SessionTarget target)
    {
        context.Preferences.PreferCodexTerminal = target == SessionTarget.Terminal;
        try { context.Preferences.Save(); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }
}
