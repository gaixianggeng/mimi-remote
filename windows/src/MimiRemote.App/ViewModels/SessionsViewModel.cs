using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.Input;
using MimiRemote.Core;

namespace MimiRemote.App.ViewModels;

public sealed class SessionsViewModel : ClientPageViewModel
{
    private WorkspaceViewModel Workspace => Context.Workspace;
    private SessionsStore? store => Workspace.Store;
    public bool CanFollow => !Workspace.Scope.Following;
    public string FilterStatus => !Workspace.Scope.Following ? "已手动筛选"
        : Workspace.Scope.Allowed is null ? "本机已启用的助手" : "跟随 App 选择";
    public IRelayCommand FollowCommand { get; }
    private string query = "";
    private SessionRuntimeFilter? runtime;
    private SessionProject? project;
    private bool updating;
    public ObservableCollection<SessionGroup> Groups { get; } = [];
    public ObservableCollection<SessionRuntimeFilter> Runtimes { get; } = [new("all", "全部渠道")];
    public ObservableCollection<SessionProject> Projects { get; } = [new("所有项目", "")];
    public string Query { get => query; set { if (SetProperty(ref query, value)) { ApplyRows(); } } }
    public SessionRuntimeFilter? Runtime { get => runtime; set { if (SetProperty(ref runtime, value) && !updating && value is not null) { Workspace.SelectRuntime(value.Id); } } }
    public SessionProject? Project
    {
        get => project;
        set
        {
            if (SetProperty(ref project, value) && !updating && Active && store is not null)
            { _ = store.SetScopeAsync(string.IsNullOrEmpty(value?.Cwd) ? null : value.Cwd, Lifetime.Token); }
        }
    }
    private string summary = "";
    private string empty = "正在连接电脑服务…";
    private string directoryNotice = "";
    private bool hasMore;
    private bool loading;
    public string Summary { get => summary; private set => SetProperty(ref summary, value); }
    public string Empty { get => empty; private set => SetProperty(ref empty, value); }
    public string DirectoryNotice
    {
        get => directoryNotice;
        private set
        {
            if (SetProperty(ref directoryNotice, value)) { OnPropertyChanged(nameof(HasDirectoryNotice)); }
        }
    }
    public bool HasDirectoryNotice => DirectoryNotice.Length > 0;
    public bool HasMore { get => hasMore; private set => SetProperty(ref hasMore, value); }
    public bool Loading
    {
        get => loading;
        private set { if (SetProperty(ref loading, value)) { MoreCommand.NotifyCanExecuteChanged(); } }
    }
    public IAsyncRelayCommand MoreCommand { get; }
    public SessionsViewModel(ClientContext context) : base(context)
    {
        runtime = Runtimes[0];
        project = Projects[0];
        MoreCommand = new AsyncRelayCommand(() => RunAsync(async () =>
        { if (store is not null) { await store.RefreshAsync(more: true, token: Lifetime.Token); } }), () => !Loading);
        FollowCommand = new RelayCommand(() => Workspace.SelectRuntime(null));
        Workspace.DirectoryChanged += ApplyState;
        ApplyState(null, EventArgs.Empty);
    }
    protected override Task RefreshAsync(bool force) => Workspace.RefreshAsync(force);

    private void ApplyState(object? sender, EventArgs args)
    {
        OnPropertyChanged(nameof(FilterStatus));
        OnPropertyChanged(nameof(CanFollow));
        if (store is null)
        {
            Groups.Clear();
            Query = "";
            Loading = HasMore = false;
            Summary = DirectoryNotice = "";
            Empty = Workspace.Problem;
            updating = true;
            Runtime = Runtimes[0];
            Project = Projects[0];
            while (Projects.Count > 1) { Projects.RemoveAt(Projects.Count - 1); }
            while (Runtimes.Count > 1) { Runtimes.RemoveAt(Runtimes.Count - 1); }
            updating = false;
            return;
        }
        Loading = store.Loading;
        var selectedRuntime = Workspace.Scope.Selected;
        var selectedProject = store.Cwd ?? "";
        updating = true;
        var filters = new[] { new SessionRuntimeFilter("all", "全部渠道") }
            .Concat((store.Catalog?.Runtimes ?? []).Select(id => new SessionRuntimeFilter(id, SessionsStore.Title(id)))).ToArray();
        Reconcile(Runtimes, filters, item => item.Id);
        Runtime = Runtimes.FirstOrDefault(item => item.Id == selectedRuntime) ?? Runtimes[0];
        var sessions = store.Sessions;
        var projects = new[] { new SessionProject("所有项目", "") }.Concat(store.Catalog?.Projects ?? [])
            .Concat(sessions.Where(row => row.Cwd.Length > 0).Select(row => new SessionProject(row.ProjectName, row.Cwd)))
            .Concat(Project is { Cwd.Length: > 0 } chosen ? [chosen] : []).DistinctBy(item => item.Cwd).ToArray();
        Reconcile(Projects, projects, item => item.Cwd);
        Project = Projects.FirstOrDefault(item => item.Cwd == selectedProject) ?? Projects[0];
        updating = false;
        ApplyRows(sessions);
    }
    public void ApplyRows() => ApplyRows(store?.Sessions ?? []);
    private void ApplyRows(IReadOnlyList<DesktopSession> sessions)
    {
        if (store is null) { return; }
        var now = DateTimeOffset.Now;
        var selectedRuntime = Runtime?.Id is null or "all" ? null : Runtime.Id;
        var availableRows = sessions.Where(row => selectedRuntime is null || row.Runtime == selectedRuntime).ToArray();
        var rows = availableRows.Where(row => row.Matches(Query)).ToArray();
        var sections = DesktopSessionParsing.Sections(rows, now).ToArray();
        foreach (var group in Groups.Where(group => !sections.Any(section => section.Title == group.Title)).ToArray()) { Groups.Remove(group); }
        for (var index = 0; index < sections.Length; index++)
        {
            var section = sections[index];
            var group = Groups.FirstOrDefault(item => item.Title == section.Title);
            if (group is null) { group = new SessionGroup(section.Title); Groups.Insert(index, group); }
            else if (Groups.IndexOf(group) != index) { Groups.Move(Groups.IndexOf(group), index); }
            Reconcile(group, section.Sessions.Select(row => new SessionRow(row, now)), row => row.Session.Key);
        }
        HasMore = store.HasMoreFor(selectedRuntime);
        var searching = !string.IsNullOrWhiteSpace(Query);
        var failedRuntimes = store.RuntimeFailures.Where(pair => selectedRuntime is null || pair.Key == selectedRuntime).ToArray();
        var hasStaleRows = store.CatalogFailure is not null ? availableRows.Length > 0
            : availableRows.Any(row => store.RuntimeFailures.ContainsKey(row.Runtime));
        DirectoryNotice = string.Join("\n", new[] { Workspace.PresenceWarning, DirectoryMessage(store.CatalogFailure, failedRuntimes, hasStaleRows) }.Where(text => text.Length > 0));
        Empty = rows.Length > 0 ? "" : EmptyMessage(store, selectedRuntime, searching, failedRuntimes.Length > 0);
        Summary = $"{rows.Length} 条已加载会话" + (HasMore ? " · 还有更早记录" : "")
            + (searching ? " · 搜索仅限已加载记录" : "")
            + (store.LastUpdated is { } updated ? $" · 更新于 {updated:HH:mm:ss}" : "");
    }

    private static string DirectoryMessage(string? catalogFailure, KeyValuePair<string, string>[] failures, bool hasRows)
    {
        var message = catalogFailure is not null
            ? $"无法更新会话目录：{catalogFailure}"
            : string.Join("\n", failures.Select(pair => $"{SessionsStore.Title(pair.Key)} 会话目录：{pair.Value}"));
        return message.Length > 0 && hasRows ? message + " 已保留上次读取的会话。" : message;
    }

    private string EmptyMessage(SessionsStore directory, string? runtime, bool searching, bool hasFailure)
    {
        if (directory.Loading) { return "正在读取会话…"; }
        if (directory.CatalogFailure is not null || hasFailure) { return "请刷新重试。"; }
        if (!directory.Loaded) { return "正在连接电脑服务…"; }
        if (directory.Catalog?.Runtimes.Count == 0 && Workspace.Scope.Allowed is not null) { return "App 勾选的助手在本机均未启用。请在 AI 助手中检查设置。"; }
        if (directory.Catalog?.Runtimes.Count == 0) { return "尚未启用 AI 助手，请在“AI 助手”中设置。"; }
        if (searching) { return "没有匹配的已加载会话。"; }
        if (HasMore) { return "当前页没有可显示的会话，可以加载更多。"; }
        return runtime is null ? "开始对话后，会话会显示在这里。" : $"暂无 {SessionsStore.Title(runtime)} 会话。";
    }
    private static void Reconcile<T>(ObservableCollection<T> items, IEnumerable<T> target, Func<T, string> key)
    {
        var values = target.ToArray();
        for (var index = 0; index < values.Length; index++)
        {
            var value = values[index];
            var found = items.Select((item, position) => (item, position)).FirstOrDefault(pair => key(pair.item) == key(value), (default!, -1)).position;
            if (found < 0) { items.Insert(index, value); }
            else { if (found != index) { items.Move(found, index); } if (!Equals(items[index], value)) { items[index] = value; } }
        }
        while (items.Count > values.Length) { items.RemoveAt(items.Count - 1); }
    }
    public override void Dispose() { Workspace.DirectoryChanged -= ApplyState; base.Dispose(); }
}
public sealed record SessionRuntimeFilter(string Id, string Title);
public sealed class SessionGroup(string title) : ObservableCollection<SessionRow>
{
    public string Title { get; } = title;
    public override string ToString() => Title;
}
public sealed record SessionRow(DesktopSession Session, string TimeText)
{
    // 只在可见时间文案或会话本身改变时替换行，轮询不会反复销毁焦点。
    public SessionRow(DesktopSession session, DateTimeOffset now) : this(session, DesktopSessionParsing.TimeText(session.UpdatedAt, now)) { }
    public bool SupportsHandoff => SessionHandoff.Supported(Session.Runtime);
    public string OpenLabel => $"继续会话，{Session.Title}";
    public string Title => Session.Title;
    public string Project => Session.Cwd.Length == 0 ? "未提供目录" : Session.Cwd;
    public string Updated => Session.UpdatedAt?.ToLocalTime().ToString("yyyy-MM-dd HH:mm") ?? "时间未知";
    public string Subtitle => $"{Session.RuntimeTitle} · {Session.ProjectName} · {TimeText}";
    public string Status => Session.Status;
    public string Holder => Session.Holder ?? "";
    public string AccessibleName => $"{Title}，{Subtitle}，{Status}" + (Holder.Length > 0 ? $"，{Holder}" : "");
    public string RuntimeGlyph => Session.Runtime switch { "codex" => "\uE943", "claude" => "\uE734", "agy" => "\uE7C1", _ => "\uE774" };
    public string StatusGlyph => Session.Activity switch
    {
        SessionActivity.Running => "\uE916",
        SessionActivity.WaitingForApproval or SessionActivity.WaitingForInput => "\uE7BA",
        SessionActivity.Failed => "\uEA39",
        SessionActivity.Idle => "\uEA3A",
        _ => "\uE9CE"
    };
    public string StatusKind => Session.Activity switch
    {
        SessionActivity.Running => "Success",
        SessionActivity.WaitingForApproval or SessionActivity.WaitingForInput => "Caution",
        SessionActivity.Failed => "Critical",
        _ => "Neutral"
    };
    public override string ToString() => AccessibleName;
}
