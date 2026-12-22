using MimiRemote.App;
using MimiRemote.App.ViewModels;
using MimiRemote.Core;
using Xunit;

namespace MimiRemote.Core.Tests;

public sealed class WorkspaceViewModelTests
{
    private static ClientContext CreateContext() => new()
    {
        Status = new() { Endpoint = "http://127.0.0.1:9999", ServiceOk = true, WorkspaceConfirmed = true },
        CreateSource = _ => new DirectorySource(),
    };

    private static ClientSnapshot Online => new([new(1, "iphone", ["claude"], new(["codex", "claude"], "claude"))]);

    [Fact]
    public async Task 概览跟随会话助手而忽略搜索且轮询不替换未变化的行()
    {
        var context = CreateContext();
        context.Agent.ReadClients = _ => Task.FromResult(Online);
        using var workspace = context.Workspace;
        using var sessions = new SessionsViewModel(context);
        workspace.SetActivity("overview");
        await workspace.RefreshAsync(false);
        var previous = workspace.Recent;
        Assert.Equal("claude", Assert.Single(previous).Session.Runtime);
        Assert.Equal("claude", sessions.Runtime?.Id);
        await workspace.RefreshAsync(true);
        Assert.Same(previous, workspace.Recent);
        workspace.SetActivity("sessions");
        await sessions.SetActiveAsync(true);
        sessions.Runtime = sessions.Runtimes.First(filter => filter.Id == "codex");
        sessions.Query = "unmatched";
        Assert.Empty(sessions.Groups);
        Assert.Equal("codex", Assert.Single(workspace.Recent).Session.Runtime);
        sessions.FollowCommand.Execute(null);
        Assert.Equal("claude", Assert.Single(workspace.Recent).Session.Runtime);
        Assert.Empty(sessions.Groups);
        workspace.Reset();
        Assert.Empty(workspace.Recent);
        Assert.Empty(workspace.Clients);
        Assert.Empty(sessions.Query);
    }

    [Fact]
    public async Task 暂时失败保留范围明确离线恢复本机助手()
    {
        var context = CreateContext();
        context.Agent.ReadClients = _ => Task.FromResult(Online);
        using var workspace = context.Workspace;
        workspace.SetActivity("sessions");
        await workspace.RefreshAsync(false);
        context.Agent.ReadClients = _ => throw new IOException();
        await workspace.RefreshAsync(true);
        Assert.NotEmpty(workspace.PresenceWarning);
        Assert.Equal("claude", Assert.Single(workspace.Recent).Session.Runtime);
        context.Agent.ReadClients = _ => Task.FromResult(new ClientSnapshot([]));
        await workspace.RefreshAsync(true);
        Assert.Empty(workspace.PresenceWarning);
        Assert.Equal(3, workspace.Recent.Count);
        context.Status = context.Status with { ServiceOk = false };
        await workspace.RefreshAsync(true);
        Assert.Empty(workspace.Recent);
        Assert.Null(workspace.Store);
    }

    [Fact]
    public async Task 暂停后丢弃旧快照且连接页不请求会话()
    {
        var context = CreateContext();
        var pending = new TaskCompletionSource<ClientSnapshot>();
        context.Agent.ReadClients = _ => pending.Task;
        using var workspace = context.Workspace;
        workspace.SetActivity("overview");
        var first = workspace.RefreshAsync(false);
        workspace.SetActivity(null);
        pending.SetResult(Online);
        await first;
        Assert.Empty(workspace.Clients);
        Assert.Empty(workspace.Recent);
        workspace.SetActivity("connection");
        await workspace.RefreshAsync(false);
        Assert.Single(workspace.Clients);
        Assert.Null(workspace.Store?.Catalog);
    }

    private sealed class DirectorySource : IDesktopSessionSource
    {
        public Task<SessionCatalog> CatalogAsync(CancellationToken token) => Task.FromResult(new SessionCatalog(["codex", "claude", "agy"], []));
        public Task<DesktopSessionPage> ListAsync(string runtime, string? cwd, int pageBudget, CancellationToken token) =>
            Task.FromResult(new DesktopSessionPage([new(runtime, "row", runtime, "Project", "path", DateTimeOffset.UnixEpoch, SessionActivity.Idle)], false));
    }
}
