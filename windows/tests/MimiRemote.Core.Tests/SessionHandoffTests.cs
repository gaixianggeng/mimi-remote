using System.Diagnostics;
using System.Text.Json;
using MimiRemote.App;
using MimiRemote.App.ViewModels;
using MimiRemote.Core;
using Xunit;

namespace MimiRemote.Core.Tests;

public sealed class SessionHandoffTests
{
    private const string Thread = "0190aaaa-bbbb-7ccc-8ddd-ffffffffffff";
    private static DesktopSession Session(string runtime) =>
        new(runtime, Thread, "一条会话", "仓库", @"C:\测试 目录 & 其他", null, SessionActivity.Idle);

    [Theory]
    [InlineData("codex", "resume", "CODEX_HOME")]
    [InlineData("claude", "--resume", "CLAUDE_CONFIG_DIR")]
    public void 仅传递目标助手和准确的会话参数(string runtime, string verb, string key)
    {
        var row = Session(runtime);
        var args = SessionHandoff.Arguments(row);
        Assert.Equal(["handoff-command", "--runtime", runtime, "--thread", Thread, "--cwd", row.Cwd], args.Take(7));
        Assert.Equal(runtime == "codex", args.Contains("--windows-local"));
        var plan = new TerminalHandoffCommand(row.Cwd, [@"C:\Program Files\" + runtime + ".exe", verb, Thread], new() { [key] = @"D:\助手 数据" });
        var json = JsonSerializer.Serialize(plan, AgentClient.JsonOptions);
        var start = SessionHandoff.TerminalStart(row, JsonSerializer.Deserialize<TerminalHandoffCommand>(json, AgentClient.JsonOptions)!);
        Assert.Equal(row.Cwd, start.WorkingDirectory);
        Assert.Equal([verb, Thread], start.ArgumentList);
        Assert.Equal(@"D:\助手 数据", start.Environment[key]);
        Assert.False(start.UseShellExecute);
        Assert.False(start.CreateNoWindow);
        Assert.False(start.RedirectStandardInput);
    }

    [Fact]
    public void 拒绝与所选会话不匹配的命令()
    {
        var row = Session("claude");
        var command = new TerminalHandoffCommand(row.Cwd, [@"C:\tools\claude.exe", "--resume", Thread]);
        TerminalHandoffCommand[] invalid = [
            command with { Cwd = @"C:\other" },
            command with { Argv = ["claude.exe", "--resume", Thread] },
            command with { Argv = [@"C:\tools\claude.cmd", "--resume", Thread] },
            command with { Argv = [@"C:\tools\codex.exe", "--resume", Thread] },
            command with { Argv = [@"C:\tools\claude.exe", "--resume", "another-session"] },
            command with { Argv = [.. command.Argv, "extra"] },
            command with { Argv = null! },
            command with { Env = new() { ["CODEX_HOME"] = @"C:\dir" } },
            command with { Env = new() { ["CLAUDE_CONFIG_DIR"] = "relative" } },
        ];
        foreach (var value in invalid)
        {
            Assert.Throws<InvalidDataException>(() => SessionHandoff.TerminalStart(row, value));
        }
    }

    [Fact]
    public void 桌面版只接受指定的Codex会话()
    {
        var row = Session("codex");
        Assert.Equal("codex://threads/" + Thread, SessionHandoff.DesktopUri(row).AbsoluteUri);
        Assert.Throws<InvalidOperationException>(() => SessionHandoff.DesktopUri(Session("claude")));
        foreach (var invalid in new[] { "", "abc", "-session", "session/path", "session?query", "abc12345\n", new string('a', 65) })
        {
            Assert.Throws<InvalidOperationException>(() => SessionHandoff.DesktopUri(row with { ThreadId = invalid }));
        }
        Assert.Equal(SessionTarget.Terminal, SessionHandoff.Preferred(row, false, false));
        Assert.Equal(SessionTarget.CodexDesktop, SessionHandoff.Preferred(row, true, false));
        Assert.Equal(SessionTarget.Terminal, SessionHandoff.Preferred(row, true, true));
        Assert.Equal(SessionTarget.CodexDesktop, SessionHandoff.Preferred(row with { Activity = SessionActivity.Running }, true, true));
        Assert.Equal(SessionTarget.Terminal, SessionHandoff.Preferred(Session("claude"), true, false));
    }

    [Theory]
    [InlineData("codex")]
    [InlineData("claude")]
    public void 终端仅允许本机空闲或失败且未占用的会话(string runtime)
    {
        var row = Session(runtime);
        foreach (var state in Enum.GetValues<SessionActivity>())
        {
            var reason = SessionHandoff.DisabledReason(row with { Activity = state }, SessionTarget.Terminal, true);
            Assert.Equal(state is SessionActivity.Idle or SessionActivity.Failed, reason is null);
        }
        Assert.NotNull(SessionHandoff.DisabledReason(row with { Holder = "已打开" }, SessionTarget.Terminal, true));
        Assert.NotNull(SessionHandoff.DisabledReason(row with { Cwd = "" }, SessionTarget.Terminal, true));
        foreach (var other in new[] { "agy", "deepseek", "other" })
        {
            Assert.Throws<InvalidOperationException>(() => SessionHandoff.Arguments(Session(other)));
        }
    }

    [Theory]
    [InlineData("codex", SessionTarget.CodexDesktop)]
    [InlineData("codex", SessionTarget.Terminal)]
    [InlineData("claude", SessionTarget.Terminal)]
    public async Task 用户确认后只向目标程序发送一次请求(string runtime, SessionTarget target)
    {
        var source = new Source(Session(runtime));
        var context = Context(source);
        using var workspace = context.Workspace;
        var launch = new Launcher(source.Row);
        var model = await SelectAsync(context, launch, source.Row);
        var confirmation = new TaskCompletionSource<bool>();
        context.Confirm = (_, _) => confirmation.Task;
        var first = model.OpenAsync(target);
        await model.OpenAsync(target);
        Assert.True(model.IsBusy);
        Assert.Equal(0, launch.Count);
        confirmation.SetResult(true);
        await first;
        Assert.Equal(1, launch.Count);
        Assert.Equal(target == SessionTarget.Terminal, launch.Terminal is not null);
        Assert.Equal(target == SessionTarget.CodexDesktop, launch.Desktop is not null);
        Assert.Equal(runtime == "codex" ? target : (SessionTarget?)null, launch.Remembered);
        Assert.False(model.Failed);
    }

    [Theory]
    [InlineData("cancel")]
    [InlineData("gate")]
    [InlineData("preview")]
    [InlineData("changed")]
    [InlineData("moved")]
    [InlineData("disabled")]
    [InlineData("busy")]
    [InlineData("held")]
    [InlineData("switch")]
    [InlineData("hidden")]
    [InlineData("scope")]
    [InlineData("failure")]
    public async Task 失效请求或预览不得启动程序(string reason)
    {
        var source = new Source(Session("claude"));
        var context = Context(source);
        using var workspace = context.Workspace;
        var launch = new Launcher(source.Row);
        var model = await SelectAsync(context, launch, source.Row);
        context.Preview = reason == "preview";
        context.Confirm = (_, _) => Task.FromResult(reason != "cancel");
        launch.Preparing = () =>
        {
            switch (reason)
            {
                case "gate": context.UpdateGateFromPreflight(null); break;
                case "changed": source.Row = source.Row with { ThreadId = "different" }; break;
                case "moved": source.Row = source.Row with { Cwd = @"D:\new" }; break;
                case "disabled": source.Enabled = false; break;
                case "busy": source.Row = source.Row with { Activity = SessionActivity.Running }; break;
                case "held": source.Row = source.Row with { Holder = "已占用" }; break;
                case "switch": model.Select(null); break;
                case "hidden": workspace.SetActivity(null); break;
                case "scope": context.Agent.ReadClients = _ => Task.FromResult(new ClientSnapshot([new(1, "ipad", ["codex"], new(["codex"], "codex"))])); break;
                case "failure": throw new IOException("untrusted backend output");
            }
        };
        await model.OpenAsync(SessionTarget.Terminal);
        Assert.Equal(0, launch.Count);
        Assert.Null(launch.Remembered);
        Assert.DoesNotContain("untrusted", model.Notice, StringComparison.Ordinal);
    }

    private static ClientContext Context(Source source)
    {
        var context = new ClientContext
        {
            Status = new() { ServiceOk = true, WorkspaceConfirmed = true, Endpoint = "http://127.0.0.1:9999" },
            CreateSource = _ => source,
        };
        context.UpdateGateFromPreflight(new()
        {
            Schema = "test",
            Stage = "pair",
            Configured = true,
            WorkspaceConfirmed = true,
            Ok = true,
            ConfigPath = "",
            ScanRoot = "",
            BrowseRoot = "",
            RecommendedNext = "",
            Checks = [],
        });
        return context;
    }

    private static async Task<SessionHandoffViewModel> SelectAsync(ClientContext context, Launcher launcher, DesktopSession row)
    {
        context.Workspace.SetActivity("sessions");
        await context.Workspace.RefreshAsync(false);
        var model = new SessionHandoffViewModel(context, launcher);
        await model.DetectDesktopAsync();
        model.Select(row);
        return model;
    }

    private sealed class Source(DesktopSession row) : IDesktopSessionSource
    {
        public DesktopSession Row { get; set; } = row;
        public bool Enabled { get; set; } = true;
        public Task<SessionCatalog> CatalogAsync(CancellationToken token) =>
            Task.FromResult(new SessionCatalog(Enabled ? [Row.Runtime] : [], []));
        public Task<DesktopSessionPage> ListAsync(string runtime, string? cwd, int pageBudget, CancellationToken token) =>
            Task.FromResult(new DesktopSessionPage([Row], false));
    }

    private sealed class Launcher(DesktopSession row) : ISessionLauncher
    {
        public bool PreferTerminal => false;
        public int Count { get; private set; }
        public ProcessStartInfo? Terminal { get; private set; }
        public Uri? Desktop { get; private set; }
        public SessionTarget? Remembered { get; private set; }
        public Action? Preparing { get; set; }
        public Task<bool> DetectDesktopAsync() => Task.FromResult(true);
        public Task<bool> OpenDesktopAsync(Uri uri)
        {
            Count++;
            Desktop = uri;
            return Task.FromResult(true);
        }
        public Task<TerminalHandoffCommand> PrepareAsync(string[] arguments, CancellationToken token)
        {
            Preparing?.Invoke();
            return Task.FromResult(new TerminalHandoffCommand(row.Cwd,
                [@"C:\tools\" + row.Runtime + ".exe", row.Runtime == "codex" ? "resume" : "--resume", row.ThreadId]));
        }
        public void StartTerminal(ProcessStartInfo start)
        {
            Count++;
            Terminal = start;
        }
        public void Remember(SessionTarget target) => Remembered = target;
    }
}
