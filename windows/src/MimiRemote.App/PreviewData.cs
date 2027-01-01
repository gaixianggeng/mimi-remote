#if DEBUG
using MimiRemote.Core;

namespace MimiRemote.App;

internal static class PreviewData
{
    public static HostStatus Host => new()
    {
        Version = "0.0.0-preview",
        Projects = 4,
        ServiceOk = true,
        ProcessOk = true,
        ModuleStatus = new ModuleStatus { CodexEnabled = true, ClaudeEnabled = true, AgyEnabled = true, TailscaleEnabled = true, LanEnabled = true, TailscaleAvailable = true, LanAvailable = true },
        RuntimeStatus = new RuntimeStatus
        {
            Runtimes = [
            new RuntimeEntry { Id = "codex", Title = "Codex", Enabled = true, State = "ready" },
            new RuntimeEntry { Id = "claude", Title = "Claude", Enabled = true, State = "ready" },
            new RuntimeEntry { Id = "agy", Title = "Antigravity", Enabled = true, State = "ready" },
            new RuntimeEntry { Id = "deepseek", Title = "DeepSeek", Enabled = false }]
        }
    };
}
internal sealed class PreviewSessionSource : IDesktopSessionSource
{
    private readonly DateTimeOffset now = DateTimeOffset.Now;
    public Task<SessionCatalog> CatalogAsync(CancellationToken token) => Task.FromResult(new SessionCatalog(
        ["codex", "claude", "agy"], [new("mimi-remote", @"C:\Preview\mimi-remote"), new("desktop-client", @"C:\Preview\desktop-client")]));
    public Task<DesktopSessionPage> ListAsync(string runtime, string? cwd, int pageBudget, CancellationToken token)
    {
        var title = runtime switch { "codex" => "优化工作区会话加载", "claude" => "检查 Windows 安装流程", "agy" => "整理接口错误提示", _ => "更新项目文档" };
        var project = runtime == "claude" ? "desktop-client" : "mimi-remote";
        var directory = @"C:\Preview\" + project;
        var entries = new[] {
            new DesktopSession(runtime, "preview-1", title, project, directory, now.AddMinutes(runtime == "codex" ? -2 : runtime == "claude" ? -14 : -45),
                runtime == "codex" ? SessionActivity.Running : runtime == "claude" ? SessionActivity.WaitingForApproval : SessionActivity.Idle),
            new DesktopSession(runtime, "preview-2", "补充服务诊断说明", project, directory, now.AddDays(-1),
                runtime == "claude" ? SessionActivity.Failed : SessionActivity.Idle),
        };
        return Task.FromResult(new DesktopSessionPage(entries.Where(row => cwd is null || row.Cwd == cwd).ToArray(), false));
    }
}
#endif
