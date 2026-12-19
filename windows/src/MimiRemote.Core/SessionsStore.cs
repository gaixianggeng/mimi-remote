namespace MimiRemote.Core;

public interface IDesktopSessionSource
{
    Task<SessionCatalog> CatalogAsync(CancellationToken token);
    Task<DesktopSessionPage> ListAsync(string runtime, string? cwd, int pageBudget, CancellationToken token);
}

/// <summary>One in-memory directory per scope; failures never masquerade as an empty successful page.</summary>
public sealed class SessionsStore(IDesktopSessionSource source) : IDisposable
{
    private readonly Dictionary<string, DesktopSession> rows = new(StringComparer.Ordinal);
    private readonly Dictionary<string, bool> moreByRuntime = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> runtimeFailures = new(StringComparer.Ordinal);
    private CancellationTokenSource? request;
    private Task? inflight;
    private int generation;
    private int pageBudget = 4;
    private bool disposed;
    public event EventHandler? Changed;
    public string? Cwd { get; private set; }
    public SessionCatalog? Catalog { get; private set; }
    public IReadOnlyList<DesktopSession> Sessions => rows.Values.OrderByDescending(row => row.UpdatedAt).ThenBy(row => row.Key, StringComparer.Ordinal).ToArray();
    public string? CatalogFailure { get; private set; }
    public IReadOnlyDictionary<string, string> RuntimeFailures => runtimeFailures;
    public bool Loading { get; private set; }
    public bool Loaded { get; private set; }
    public bool HasMore => moreByRuntime.ContainsValue(true);
    public DateTimeOffset? LastUpdated { get; private set; }

    public bool HasMoreFor(string? runtime) => runtime is null ? HasMore : moreByRuntime.GetValueOrDefault(runtime);

    private HashSet<string>? allowed;
    public void SetAllowed(IReadOnlySet<string>? next)
    {
        if (allowed is null ? next is null : next is not null && allowed.SetEquals(next)) { return; }
        // 范围收窄时立即撤下不再可见的会话。迟到的旧请求不能回填。
        Suspend();
        allowed = next?.ToHashSet(StringComparer.Ordinal);
        LastUpdated = null;
        if (Catalog is not null) { ApplyCatalog(Catalog); }
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private void ApplyCatalog(SessionCatalog catalog)
    {
        Catalog = allowed is null ? catalog : catalog with { Runtimes = catalog.Runtimes.Where(allowed.Contains).ToArray() };
        var enabled = Catalog.Runtimes;
        foreach (var key in rows.Where(pair => !enabled.Contains(pair.Value.Runtime)).Select(pair => pair.Key).ToArray()) { rows.Remove(key); }
        foreach (var runtime in moreByRuntime.Keys.Where(runtime => !enabled.Contains(runtime)).ToArray()) { moreByRuntime.Remove(runtime); }
        foreach (var runtime in runtimeFailures.Keys.Where(runtime => !enabled.Contains(runtime)).ToArray()) { runtimeFailures.Remove(runtime); }
    }

    public Task SetScopeAsync(string? cwd, CancellationToken token = default)
    {
        if (Cwd == cwd) { return RefreshAsync(token: token); }
        Suspend();
        Cwd = cwd;
        pageBudget = 4;
        rows.Clear();
        moreByRuntime.Clear();
        runtimeFailures.Clear();
        CatalogFailure = null;
        Loaded = false;
        LastUpdated = null;
        return RefreshAsync(token: token);
    }

    public Task RefreshAsync(bool more = false, bool firstPage = false, CancellationToken token = default)
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        if (inflight is { IsCompleted: false }) { return inflight; }
        if (more && HasMore) { pageBudget += 4; }
        request?.Dispose();
        request = CancellationTokenSource.CreateLinkedTokenSource(token);
        var current = ++generation;
        inflight = LoadAsync(current, Cwd, firstPage ? 1 : pageBudget, firstPage, request.Token);
        return inflight;
    }

    // 接续前只向对应助手重新取得当前范围，不信任跨页合并保留的旧行。
    public async Task<DesktopSession> RecheckAsync(DesktopSession selected, CancellationToken token)
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        // 带上所选会话的目录，让网关按当前项目和浏览目录授权重新核对。
        var cwd = string.IsNullOrWhiteSpace(selected.Cwd) ? Cwd : selected.Cwd;
        var revision = scopeRevision;
        bool StillVisible() => revision == scopeRevision && !disposed && rows.ContainsKey(selected.Key)
            && Catalog?.Runtimes.Contains(selected.Runtime) == true && (allowed?.Contains(selected.Runtime) ?? true);
        if (!StillVisible()) { throw new InvalidOperationException(SessionHandoff.Unavailable); }
        var current = await source.CatalogAsync(token);
        token.ThrowIfCancellationRequested();
        if (!StillVisible() || !current.Runtimes.Contains(selected.Runtime)) { throw new InvalidOperationException(SessionHandoff.Unavailable); }
        var result = await source.ListAsync(selected.Runtime, cwd, pageBudget, token);
        token.ThrowIfCancellationRequested();
        var row = result.Sessions.FirstOrDefault(item => item.Key == selected.Key);
        if (!StillVisible() || row is null || result.Warning is not null || row.Cwd != selected.Cwd)
        {
            throw new InvalidOperationException(SessionHandoff.Unavailable);
        }
        return row;
    }

    private int scopeRevision;
    public void Suspend()
    {
        scopeRevision++;
        generation++;
        request?.Cancel();
        inflight = null;
        Loading = false;
    }

    public void Dispose()
    {
        if (disposed) { return; }
        disposed = true;
        Suspend();
        request?.Dispose();
    }

    private async Task LoadAsync(int current, string? cwd, int budget, bool firstPage, CancellationToken token)
    {
        Loading = true;
        Changed?.Invoke(this, EventArgs.Empty);
        try
        {
            var catalog = await source.CatalogAsync(token);
            if (current != generation) { return; }
            var changed = Catalog is null || !Catalog.Runtimes.SequenceEqual(catalog.Runtimes.Where(id => allowed is null || allowed.Contains(id)));
            ApplyCatalog(catalog);
            CatalogFailure = null;
            if (changed) { Changed?.Invoke(this, EventArgs.Empty); }
            if (current != generation) { return; }
            var pending = Catalog!.Runtimes.Select(async runtime =>
            {
                try { return (Runtime: runtime, Page: await source.ListAsync(runtime, cwd, budget, token), Error: (string?)null); }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
                catch (Exception error) when (error is IOException or InvalidDataException or InvalidOperationException or TimeoutException
                    or System.Net.Http.HttpRequestException or System.Text.Json.JsonException or System.Net.WebSockets.WebSocketException)
                { return (Runtime: runtime, Page: (DesktopSessionPage?)null, Error: error.Message); }
            }).ToList();
            var succeeded = pending.Count == 0;
            // 分渠道展示首批结果，慢请求不会阻塞已返回的助手。
            while (pending.Count > 0)
            {
                var finished = await Task.WhenAny(pending);
                pending.Remove(finished);
                var outcome = await finished;
                if (current != generation) { return; }
                runtimeFailures.Remove(outcome.Runtime);
                if (outcome.Page is not { } page)
                {
                    runtimeFailures[outcome.Runtime] = outcome.Error ?? "没有收到结果。";
                    continue;
                }
                if (page.Warning is { } warning) { runtimeFailures[outcome.Runtime] = warning; }
                succeeded = true;
                // A prior row at the same sort position bridges the new prefix to the cached rows.
                // A recently updated row may have moved ahead of unseen rows, so it cannot bridge the gap.
                if (!firstPage || !page.HasMore || !moreByRuntime.ContainsKey(outcome.Runtime)
                    || !page.Sessions.Any(row => row.UpdatedAt is not null && rows.TryGetValue(row.Key, out var prior)
                        && prior.UpdatedAt == row.UpdatedAt))
                {
                    moreByRuntime[outcome.Runtime] = page.HasMore;
                }
                // A bounded discovery prefix is not evidence that older rows have been revoked.
                if (!page.HasMore && page.Warning is null)
                {
                    foreach (var key in rows.Where(pair => pair.Value.Runtime == outcome.Runtime).Select(pair => pair.Key).ToArray()) { rows.Remove(key); }
                }
                foreach (var row in page.Sessions) { rows[row.Key] = row; }
                if (pending.Count > 0) { Changed?.Invoke(this, EventArgs.Empty); }
            }
            Loaded = true;
            if (succeeded) { LastUpdated = DateTimeOffset.Now; }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception error) when (error is IOException or InvalidDataException or InvalidOperationException or TimeoutException
            or System.Net.Http.HttpRequestException or System.Text.Json.JsonException or System.Net.WebSockets.WebSocketException)
        {
            if (current == generation) { CatalogFailure = error.Message; }
        }
        finally
        {
            if (current == generation)
            {
                Loading = false;
                Changed?.Invoke(this, EventArgs.Empty);
            }
        }
    }

    public static string Title(string runtime) => runtime switch
    {
        "codex" => "Codex",
        "claude" => "Claude",
        "agy" => "Antigravity",
        "deepseek" => "DeepSeek",
        "all" => "全部",
        _ => "其他助手",
    };
}
