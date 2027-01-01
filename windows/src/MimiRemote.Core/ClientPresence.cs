namespace MimiRemote.Core;

// 后台已按在线客户端归并通道。只展示已知平台和助手，不持久化客户端标识。
public sealed record ClientSnapshot(IReadOnlyList<OnlineClient> Clients, int UnidentifiedConnections = 0)
{
    public bool IsValid => Clients is not null && UnidentifiedConnections >= 0
        && Clients.All(client => client is { Id: > 0, Runtimes: not null })
        && Clients.DistinctBy(client => client.Id).Count() == Clients.Count;
}
public sealed record OnlineClient(long Id, string? Platform, IReadOnlyList<string>? Runtimes, ClientSelection? SessionScope)
{
    public string Name => Platform switch { "iphone" => "iPhone", "ipad" => "iPad", "mac" => "Mac", "legacy" => "旧版 App", _ => "其他设备" };
    public string Channels => Titles(Runtimes);
    public string Scope => SessionScope is { Enabled.Count: > 0 } scope
        ? $"已勾选 {Titles(scope.Enabled)}  ·  当前浏览 {SessionsStore.Title(scope.Selection ?? "all")}" : "未上报浏览偏好";
    private static string Titles(IReadOnlyList<string>? ids) => string.Join("、", (ids ?? []).Distinct().Select(SessionsStore.Title));
}
public sealed record ClientSelection(IReadOnlyList<string>? Enabled, string? Selection);

public sealed class SessionScope
{
    private string? manual;
    private string preferred = "all";
    public IReadOnlySet<string>? Allowed { get; private set; }
    public bool Following => manual is null;
    public string Selected { get; private set; } = "all";

    public void Update(ClientSnapshot? snapshot)
    {
        var scopes = (snapshot?.Clients ?? []).Select(client => client.SessionScope)
            .OfType<ClientSelection>().Where(scope => scope.Enabled is { Count: > 0 }).ToArray();
        Allowed = scopes.Length == 0 ? null : scopes.SelectMany(scope => scope.Enabled!).ToHashSet(StringComparer.Ordinal);
        // 多端有分歧时显示并集，只有一致选中同一助手才自动切换。
        preferred = scopes.FirstOrDefault()?.Selection is string first
            && scopes.All(scope => scope.Selection == first && scope.Enabled!.Contains(first)) ? first : "all";
    }

    public void Select(string? runtime, IReadOnlyList<string> available)
    {
        manual = runtime;
        Resolve(available);
    }

    public void Resolve(IReadOnlyList<string> available)
    {
        if (manual is not null and not "all" && !available.Contains(manual)) { manual = null; }
        Selected = manual ?? (available.Contains(preferred) ? preferred : "all");
    }
}
