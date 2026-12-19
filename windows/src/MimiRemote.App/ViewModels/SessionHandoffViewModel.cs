using System.Diagnostics;
using MimiRemote.Core;

namespace MimiRemote.App.ViewModels;

public interface ISessionLauncher
{
    bool PreferTerminal { get; }
    Task<bool> DetectDesktopAsync();
    Task<bool> OpenDesktopAsync(Uri uri);
    Task<TerminalHandoffCommand> PrepareAsync(string[] arguments, CancellationToken token);
    void StartTerminal(ProcessStartInfo start);
    void Remember(SessionTarget target);
}

public sealed class SessionHandoffViewModel : PageState
{
    private readonly ClientContext context;
    private readonly ISessionLauncher launcher;
    private DesktopSession? selected;
    private bool desktop;
    private int revision;
    private CancellationTokenSource? operation;
    private WorkspaceViewModel Workspace => context.Workspace;
    public bool IsCodex => selected?.Runtime == "codex";
    public bool Supported => selected is not null && SessionHandoff.Supported(selected.Runtime);
    public SessionTarget Preferred => selected is null ? SessionTarget.Terminal : SessionHandoff.Preferred(selected, desktop, launcher.PreferTerminal);
    public SessionTarget Alternate => Preferred == SessionTarget.Terminal ? SessionTarget.CodexDesktop : SessionTarget.Terminal;
    public string PrimaryTitle => Title(Preferred);
    public string AlternateTitle => Title(Alternate);
    public bool CanOpen => IsIdle && !context.Preview && Reason(Preferred) is null;
    public bool CanAlternate => IsIdle && IsCodex && !context.Preview && Reason(Alternate) is null;
    public string Hint
    {
        get
        {
            if (!Supported) { return "请在原助手中继续这条会话。"; }
            if (context.Preview) { return "样例预览不会启动桌面版或终端。"; }
            var terminal = Reason(SessionTarget.Terminal);
            if (!IsCodex) { return terminal ?? "将在项目目录中打开 Claude Code，手机端会让出这条会话。"; }
            var message = terminal is null ? "终端将从本机历史记录继续。请避免在手机和电脑上同时发送。" : "终端暂不可用。" + terminal;
            return desktop ? message : "未检测到 Codex 桌面版。" + message;
        }
    }

    public SessionHandoffViewModel(ClientContext context, ISessionLauncher launcher)
    {
        this.context = context;
        this.launcher = launcher;
        PropertyChanged += (_, args) =>
        {
            if (args.PropertyName == nameof(IsBusy)) { UpdateControls(); }
        };
    }

    public async Task DetectDesktopAsync()
    {
        desktop = context.Preview || await launcher.DetectDesktopAsync();
        UpdateControls();
    }

    public void Select(DesktopSession? row)
    {
        if (selected?.Key != row?.Key || selected?.Cwd != row?.Cwd)
        {
            revision++;
            operation?.Cancel();
            NoticeOpen = false;
        }
        selected = row;
        UpdateControls();
    }

    private static string Title(SessionTarget target) => target == SessionTarget.CodexDesktop ? "在 Codex 桌面版打开" : "在终端继续";
    private string? Reason(SessionTarget target) => selected is null ? SessionHandoff.Unavailable :
        SessionHandoff.DisabledReason(selected, target, desktop);

    private void UpdateControls()
    {
        foreach (var name in new[] { nameof(IsCodex), nameof(Supported), nameof(PrimaryTitle), nameof(AlternateTitle),
            nameof(CanOpen), nameof(CanAlternate), nameof(Hint) }) { OnPropertyChanged(name); }
    }

    private bool Current(DesktopSession row, SessionsStore store, int expected) =>
        expected == revision && context.GateState == OnboardingGateState.Confirmed && Workspace.Ready &&
        ReferenceEquals(store, Workspace.Store) && selected?.Key == row.Key && selected.Cwd == row.Cwd &&
        (Workspace.Scope.Selected == "all" || Workspace.Scope.Selected == row.Runtime);

    public Task OpenAsync(SessionTarget target) => RunAsync(async () =>
    {
        NoticeOpen = false;
        if (context.Preview || selected is not { } row || Workspace.Store is not { } store) { return; }
        var expected = revision;
        if (!Current(row, store, expected)) { return; }
        if (Reason(target) is { } reason) { Report(reason, true); return; }
        using var attempt = CancellationTokenSource.CreateLinkedTokenSource(Workspace.ActivityToken);
        operation = attempt;
        var token = attempt.Token;
        try
        {
            var explanation = target == SessionTarget.CodexDesktop
                ? "桌面版与手机可能使用不同的 Codex 服务。如果会话被占用，请在原设备上结束当前回合。"
                : IsCodex ? "将在本机终端恢复历史记录。请勿在手机和终端同时发送消息。"
                : "Claude Code 将在原项目目录中继续，手机端会让出此会话。";
            if (!await context.Confirm(Title(target) + "？", explanation) || token.IsCancellationRequested) { return; }
            if (!Current(row, store, expected)) { return; }
            // 准备命令可能耗时。准备完成后重新读取在线偏好、授权、占用和当前回合，再交给系统。
            ProcessStartInfo? start = null;
            if (target == SessionTarget.Terminal)
            {
                var command = await launcher.PrepareAsync(SessionHandoff.Arguments(row), token);
                start = SessionHandoff.TerminalStart(row, command);
            }
            token.ThrowIfCancellationRequested();
            await Workspace.RefreshAsync(true, refreshDirectory: false);
            token.ThrowIfCancellationRequested();
            if (!Current(row, store, expected) || Workspace.Host?.WorkspaceConfirmed != true)
            {
                Report("无法确认当前工作目录或助手范围，请刷新后重试。", true);
                return;
            }
            var fresh = await store.RecheckAsync(row, token);
            token.ThrowIfCancellationRequested();
            if (!Current(row, store, expected)) { return; }
            if (Reason(target) is { } changed) { Report(changed, true); return; }
            if (SessionHandoff.DisabledReason(fresh, target, desktop) is { } blocked) { Report(blocked, true); return; }
            if (start is not null)
            {
                launcher.StartTerminal(start);
            }
            else if (!await launcher.OpenDesktopAsync(SessionHandoff.DesktopUri(fresh)))
            {
                Report("无法打开 Codex 桌面版，请检查安装或改用终端。", true);
                return;
            }
            if (row.Runtime == "codex") { launcher.Remember(target); }
            if (expected == revision) { Report(start is null ? "已请求 Codex 桌面版打开会话。" : "已启动终端，请在终端中确认接续结果。"); }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error) when (error is IOException or InvalidOperationException or InvalidDataException or ArgumentException
            or TimeoutException or OperationCanceledException or System.Text.Json.JsonException or System.ComponentModel.Win32Exception
            or UnauthorizedAccessException or System.Net.Http.HttpRequestException or System.Net.WebSockets.WebSocketException
            or System.Runtime.InteropServices.COMException)
        {
            if (expected != revision || token.IsCancellationRequested) { return; }
            Report(error.Message == SessionHandoff.Unavailable ? SessionHandoff.Unavailable
                : target == SessionTarget.CodexDesktop ? "无法打开会话，请刷新列表并检查 Codex 桌面版。"
                : $"无法启动 {row.RuntimeTitle} 会话。请检查电脑服务版本、工作目录和本机 {row.Runtime}.exe，再刷新重试。", true);
        }
        finally { operation = null; }
    });
}
