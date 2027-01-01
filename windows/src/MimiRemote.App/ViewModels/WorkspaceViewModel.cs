using CommunityToolkit.Mvvm.ComponentModel;
using Microsoft.UI.Xaml;
using MimiRemote.Core;

namespace MimiRemote.App.ViewModels;

// 属于窗口的只读快照。概览、会话和连接共用一次在线查询，搜索词仅属于会话页。
public sealed class WorkspaceViewModel : ObservableObject, IDisposable
{
    private readonly ClientContext context;
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromSeconds(5) };
    private CancellationTokenSource? lifetime;
    private Task? refresh;
    private readonly Func<int, IDesktopSessionSource> createSource;
    private IDisposable? source;
    private string? route;
    private int port;
    private ClientSnapshot? snapshot;
    private bool unavailable;
    private DateTimeOffset nextRead;
    private HostStatus? host;
    private string problem = "";
    public SessionsStore? Store { get; private set; }
    public SessionScope Scope { get; } = new();
    public event EventHandler? DirectoryChanged;
    public HostStatus? Host => host;
    public string Heading => host?.Title ?? (problem.Length > 0 ? "无法读取电脑状态" : "正在读取电脑状态");
    public string Detail => host is null ? problem : $"已发现 {host.Projects} 个项目  ·  agentd {host.Version}" +
        (string.IsNullOrWhiteSpace(host.ServiceError) ? "" : $"\n{host.ServiceError}");
    public bool Ready => host?.ServiceOk == true;
    public string Problem => problem;
    public string PresenceWarning => unavailable ? (Scope.Allowed is null ? "暂时无法读取在线设备，显示本机已启用的助手。" : "暂时无法读取在线设备，沿用上次的浏览范围。") : "";
    public IReadOnlyList<OnlineClient> Clients => snapshot?.Clients ?? [];
    public string DeviceSummary => unavailable ? "在线状态暂不可用" : snapshot is null ? (Ready ? "正在读取在线设备…" : "等待电脑服务")
        : (Clients.Count == 0 ? "暂无设备在线" : $"{Clients.Count} 台设备在线")
            + (snapshot.UnidentifiedConnections > 0 ? $"  ·  {snapshot.UnidentifiedConnections} 条未识别连接" : "");
    public string DeviceDetail => unavailable ? PresenceWarning : Clients.Count == 0 ? "在手机上扫码配对，连接这台电脑" :
        string.Join("    ", Clients.Take(3).Select(client => $"{client.Name}  ·  {client.Channels}"));
    public IReadOnlyList<SessionRow> Recent { get; private set; } = [];
    public string RecentTitle { get; private set; } = "最近会话";
    public string RecentNotice { get; private set; } = "正在读取会话…";
    public bool ShowRecentNotice => RecentNotice.Length > 0;
    public string Codex => Badge("codex", host?.ModuleStatus?.CodexEnabled);
    public string Claude => Badge("claude", host?.ModuleStatus?.ClaudeEnabled);
    public string Agy => Badge("agy", host?.ModuleStatus?.AgyEnabled);
    public string Harness => Badge("deepseek", null);

    public WorkspaceViewModel(ClientContext context, Func<int, IDesktopSessionSource>? createSource = null)
    {
        this.context = context;
        this.createSource = createSource ?? (port => new LocalSessionSource(port));
        timer.Tick += async (_, _) => await RefreshAsync(false, poll: true);
    }

    private string Badge(string id, bool? enabled)
    {
        var entry = host?.RuntimeStatus?.Runtimes.FirstOrDefault(item => item.Id == id);
        var check = context.LastPreflight?.Checks.FirstOrDefault(item => item.Id == "assistant_" + id);
        if (host is null || (entry is null && enabled is null && check is null)) { return "待检查"; }
        return AssistantRuntimePresentation.Describe(id, SessionsStore.Title(id), enabled ?? entry?.Enabled ?? check?.Enabled == true, entry, check).BadgeText;
    }

    public void SetActivity(string? page)
    {
        if (page == route) { return; }
        route = page;
        timer.Stop();
        lifetime?.Cancel();
        lifetime?.Dispose();
        lifetime = null;
        refresh = null;
        Store?.Suspend();
        if (page is not ("overview" or "sessions" or "connection")) { return; }
        lifetime = new CancellationTokenSource();
        timer.Start();
        if (page == "connection") { _ = RefreshAsync(false); }
    }

    internal CancellationToken ActivityToken => lifetime?.Token ?? new CancellationToken(true);
    public async Task RefreshAsync(bool force, bool poll = false, bool refreshDirectory = true)
    {
        if (lifetime is null) { return; }
        var token = lifetime.Token;
        if (refresh is { IsCompleted: false } pending)
        {
            await pending;
            if (!force || token.IsCancellationRequested) { return; }
        }
        refresh = ReadAsync(force, poll, token);
        await refresh;
        // 不阻塞下一轮在线查询，范围收窄时可立即取消较慢的目录请求。
        if (!refreshDirectory || token.IsCancellationRequested || route == "connection" || Store is not { } directory || problem.Length > 0) { return; }
        if (force || directory.LastUpdated is not { } time || DateTimeOffset.Now - time >= TimeSpan.FromSeconds(15))
        {
            await directory.RefreshAsync(firstPage: !force && directory.Loaded, token: token);
        }
    }

    private async Task ReadAsync(bool force, bool poll, CancellationToken token)
    {
        try
        {
            var status = await context.ReadStatusAsync(runtime: true, force: force, token: token);
            if (token.IsCancellationRequested) { return; }
            host = status;
            problem = "";
            if (!status.ServiceOk || status.WorkspaceConfirmed == false)
            {
                problem = status.WorkspaceConfirmed == false ? "请先确认工作目录。" : "电脑服务未就绪，请在概览中检查服务。";
                Clear();
                return;
            }
            var current = context.Preview ? -1 : LocalSessionSource.Port(status.Endpoint);
            if (current != port)
            {
                Clear();
                port = current;
#if DEBUG
                if (context.Preview) { Store = new(new PreviewSessionSource()); }
                else
#endif
                {
                    var directory = createSource(port);
                    source = directory as IDisposable;
                    Store = new(directory);
                }
                Store.Changed += DirectoryUpdated;
            }
            if (force || (poll && !unavailable) || DateTimeOffset.UtcNow >= nextRead)
            {
                await ReadClientsAsync(token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error) when (ReadFailed(error))
        {
            if (token.IsCancellationRequested) { return; }
            problem = "无法更新电脑服务状态，请刷新重试。";
            host = null;
            Clear();
        }
        finally
        {
            if (!token.IsCancellationRequested)
            {
                OnPropertyChanged(nameof(Host));
                foreach (var name in new[] { nameof(Heading), nameof(Detail), nameof(Ready), nameof(DeviceSummary), nameof(DeviceDetail),
                    nameof(Codex), nameof(Claude), nameof(Agy), nameof(Harness) }) { OnPropertyChanged(name); }
                DirectoryUpdated(this, EventArgs.Empty);
            }
        }
    }

    private static bool ReadFailed(Exception error) => error is InvalidDataException or InvalidOperationException or IOException
        or TimeoutException or System.Security.SecurityException or UnauthorizedAccessException or System.Text.Json.JsonException or System.ComponentModel.Win32Exception or OperationCanceledException;

    private async Task ReadClientsAsync(CancellationToken token)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromSeconds(4));
        try
        {
#if DEBUG
            var current = context.Preview ? new ClientSnapshot([new(1, "iphone", ["codex", "claude"], new(["codex", "claude", "agy"], "all"))]) :
#else
            var current =
#endif
                await context.Agent.ReadAsync<ClientSnapshot>(["diagnostics", "clients", "--json"], timeout.Token);
            if (token.IsCancellationRequested) { return; }
            if (!current.IsValid) { throw new InvalidDataException(); }
            if (snapshot is null || snapshot.UnidentifiedConnections != current.UnidentifiedConnections ||
                !snapshot.Clients.Select(Display).SequenceEqual(current.Clients.Select(Display)))
            {
                snapshot = current;
                OnPropertyChanged(nameof(Clients));
            }
            unavailable = false;
            Scope.Update(current);
            Store?.SetAllowed(Scope.Allowed);
        }
        catch (Exception error) when (ReadFailed(error))
        {
            if (token.IsCancellationRequested) { return; }
            snapshot = null;
            OnPropertyChanged(nameof(Clients));
            unavailable = true;
        }
        nextRead = DateTimeOffset.UtcNow.AddSeconds(unavailable ? 15 : 5);
    }

    private static (string, string, string) Display(OnlineClient client) => (client.Name, client.Channels, client.Scope);

    public void SelectRuntime(string? runtime)
    {
        Scope.Select(runtime, Store?.Catalog?.Runtimes ?? []);
        DirectoryUpdated(this, EventArgs.Empty);
    }

    private void DirectoryUpdated(object? sender, EventArgs args)
    {
        if (Store?.Catalog is { } catalog) { Scope.Resolve(catalog.Runtimes); }
        var project = Store?.Cwd;
        var selection = Scope.Selected == "all" ? "" : $"  ·  {SessionsStore.Title(Scope.Selected)}";
        var projectName = project is null ? "" : "  ·  " + (Store?.Catalog?.Projects.FirstOrDefault(item => item.Cwd == project)?.Name ?? Path.GetFileName(project));
        RecentTitle = "最近会话" + selection + projectName;
        OnPropertyChanged(nameof(RecentTitle));
        var now = DateTimeOffset.Now;
        var rows = Store?.Sessions.Where(row => Scope.Selected == "all" || row.Runtime == Scope.Selected)
            .Take(3).Select(row => new SessionRow(row, now)).ToArray() ?? [];
        if (!Recent.SequenceEqual(rows)) { Recent = rows; OnPropertyChanged(nameof(Recent)); }
        RecentNotice = problem.Length > 0 ? problem : Store?.CatalogFailure is not null ||
            Store?.RuntimeFailures.Keys.Any(id => Scope.Selected == "all" || id == Scope.Selected) == true ? "部分会话未能更新，请在会话页查看详情。"
            : PresenceWarning.Length > 0 ? PresenceWarning : rows.Length > 0 ? ""
            : Store?.Loaded != true ? "正在读取会话…" : Store.Catalog?.Runtimes.Count == 0 && Scope.Allowed is not null
                ? "App 勾选的助手在本机均未启用。" : "暂无会话";
        OnPropertyChanged(nameof(RecentNotice));
        OnPropertyChanged(nameof(ShowRecentNotice));
        DirectoryChanged?.Invoke(this, EventArgs.Empty);
    }

    public void Reset()
    {
        SetActivity(null);
        host = null;
        problem = "";
        Clear();
        OnPropertyChanged(nameof(Host));
    }

    private void Clear()
    {
        if (Store is not null) { Store.Changed -= DirectoryUpdated; Store.Dispose(); Store = null; }
        source?.Dispose();
        source = null;
        port = 0;
        nextRead = default;
        snapshot = null;
        OnPropertyChanged(nameof(Clients));
        unavailable = false;
        Scope.Update(null);
        Scope.Select(null, []);
        DirectoryUpdated(this, EventArgs.Empty);
    }

    public void Dispose()
    {
        SetActivity(null);
        DirectoryChanged = null;
        Clear();
    }
}
