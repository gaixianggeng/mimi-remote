using System.Net;
using System.Text;
using System.Text.Json;
using MimiRemote.Core;
using Xunit;

namespace MimiRemote.Core.Tests;

public sealed class LocalSessionSourceTests
{
    [Fact]
    public async Task 仅本机获取凭据随后使用受控列表且不建立具名连接()
    {
        var claims = 0;
        var calls = new List<(string Method, JsonElement Parameters)>();
        var channels = new List<Channel>();
        using var http = new HttpClient(new Handler(async request =>
        {
            Assert.Equal("127.0.0.1", request.RequestUri!.Host);
            Assert.Equal(9999, request.RequestUri.Port);
            if (request.RequestUri.AbsolutePath == "/api/pair/local")
            {
                Assert.Equal(HttpMethod.Post, request.Method);
                Assert.Equal("1", Assert.Single(request.Headers.GetValues("X-Mimi-Local-Pairing")));
                Assert.False(request.Headers.Contains("Origin"));
                Assert.Null(request.Headers.Authorization);
                claims++;
                return Response("""{"token":"fixture-only"}""");
            }
            Assert.Equal("Bearer fixture-only", request.Headers.Authorization!.ToString());
            if (request.RequestUri.AbsolutePath == "/api/app-server/config")
            {
                return Response("""{"channels":[{"runtime_id":"codex","enabled":true},{"runtime_id":"claude","enabled":true},{"runtime_id":"agy","enabled":true},{"runtime_id":"deepseek","enabled":true,"protocol":"harness_native_v1"}]}""");
            }
            if (request.RequestUri.AbsolutePath == "/api/projects") { return Response("""{"projects":[{"name":"repo","path":"C:\\repo"}]}"""); }
            Assert.Equal("/api/harness/rpc", request.RequestUri.AbsolutePath);
            using var body = JsonDocument.Parse(await request.Content!.ReadAsStringAsync());
            Assert.Equal("session/list", body.RootElement.GetProperty("method").GetString());
            Assert.True(body.RootElement.GetProperty("args").TryGetProperty("_request", out _));
            Assert.Equal(@"C:\repo", body.RootElement.GetProperty("cwd").GetString());
            Assert.False(body.RootElement.GetProperty("args").TryGetProperty("cwd", out _));
            return Response("""{"result":{"ok":true,"value":{"items":[{"sessionId":"native","cwd":"C:\\repo","running":false,"projections":{"values":{"title":"原生标题"}}}]}}}""");
        }));
        using var source = new LocalSessionSource(9999, http, (uri, credential, _) =>
        {
            Assert.Equal("ws", uri.Scheme);
            Assert.Equal("127.0.0.1", uri.Host);
            Assert.Equal("/api/app-server/ws", uri.AbsolutePath);
            Assert.Equal("?runtime=codex", uri.Query);
            Assert.Equal("fixture-only", credential);
            var channel = new Channel(calls);
            channels.Add(channel);
            return Task.FromResult<IDesktopRpcChannel>(channel);
        });
        var catalog = await source.CatalogAsync(CancellationToken.None);
        Assert.Equal(["codex", "claude", "agy", "deepseek"], catalog.Runtimes);
        Assert.Equal(@"C:\repo", Assert.Single(catalog.Projects).Cwd);
        var first = await source.ListAsync("codex", null, 1, CancellationToken.None);
        Assert.True(first.HasMore);
        Assert.Single(first.Sessions);
        Assert.All(channels, channel => Assert.True(channel.Disposed));
        var parameters = calls.First(call => call.Method == "thread/list").Parameters;
        Assert.Equal(["cli", "vscode", "appServer"], parameters.GetProperty("sourceKinds").EnumerateArray().Select(item => item.GetString()));
        Assert.False(parameters.TryGetProperty("cwd", out _));
        Assert.Equal(50, parameters.GetProperty("limit").GetInt32());
        Assert.Equal(["initialize", "initialized", "thread/list"], calls.Select(call => call.Method));
        calls.Clear();
        _ = await source.ListAsync("codex", @"C:\repo", 2, CancellationToken.None);
        var lists = calls.Where(call => call.Method == "thread/list").ToArray();
        Assert.False(lists[0].Parameters.TryGetProperty("cursor", out _));
        Assert.Equal(parameters.GetProperty("sourceKinds").GetRawText(), lists[0].Parameters.GetProperty("sourceKinds").GetRawText());
        Assert.Equal(@"C:\repo", lists[0].Parameters.GetProperty("cwd").GetString());
        Assert.Equal("cursor-one", lists[1].Parameters.GetProperty("cursor").GetString());
        var native = await source.ListAsync("deepseek", @"C:\repo", 4, CancellationToken.None);
        Assert.Equal("原生标题", Assert.Single(native.Sessions).Title);
        Assert.False(native.HasMore);
        Assert.Equal(1, claims);
    }

    [Fact]
    public async Task HTTP成功但原生业务失败不能显示为空列表()
    {
        using var http = new HttpClient(new Handler(request => Task.FromResult(Response(
            request.RequestUri!.AbsolutePath == "/api/pair/local" ? """{"token":"fixture-only"}""" : """{"result":{"ok":false,"error":{"message":"not ready"}}}"""))));
        using var source = new LocalSessionSource(8787, http);
        await Assert.ThrowsAsync<InvalidDataException>(() => source.ListAsync("deepseek", null, 4, CancellationToken.None));
    }

    [Fact]
    public async Task 认证失败清除内存凭据下次刷新重新取得()
    {
        var claims = 0;
        using var http = new HttpClient(new Handler(request =>
        {
            if (request.RequestUri!.AbsolutePath == "/api/pair/local")
            {
                claims++;
                return Task.FromResult(Response("""{"token":"fixture-only"}"""));
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.Unauthorized));
        }));
        using var source = new LocalSessionSource(8787, http);
        await Assert.ThrowsAsync<HttpRequestException>(() => source.CatalogAsync(CancellationToken.None));
        await Assert.ThrowsAsync<HttpRequestException>(() => source.CatalogAsync(CancellationToken.None));
        Assert.Equal(2, claims);
    }

    [Fact]
    public async Task 迟到的认证失败保留后来取得的本机凭据()
    {
        var claims = 0;
        var oldRequests = 0;
        var firstReply = new TaskCompletionSource<HttpResponseMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        var secondReply = new TaskCompletionSource<HttpResponseMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        var bothStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var http = new HttpClient(new Handler(request =>
        {
            if (request.RequestUri!.AbsolutePath == "/api/pair/local")
            {
                var number = Interlocked.Increment(ref claims);
                return Task.FromResult(Response($$"""{"token":"fixture-{{number}}"}"""));
            }
            if (request.Headers.Authorization?.Parameter == "fixture-1")
            {
                if (Interlocked.Increment(ref oldRequests) == 1) { return firstReply.Task; }
                bothStarted.SetResult();
                return secondReply.Task;
            }
            return Task.FromResult(Response("""{"result":{"ok":true,"value":{"items":[]}}}"""));
        }));
        using var source = new LocalSessionSource(8787, http);

        var first = source.ListAsync("deepseek", null, 4, CancellationToken.None);
        var second = source.ListAsync("deepseek", null, 4, CancellationToken.None);
        await bothStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
        firstReply.SetResult(new HttpResponseMessage(HttpStatusCode.Unauthorized));
        await Assert.ThrowsAsync<HttpRequestException>(() => first);
        await source.ListAsync("deepseek", null, 4, CancellationToken.None);
        secondReply.SetResult(new HttpResponseMessage(HttpStatusCode.Unauthorized));
        await Assert.ThrowsAsync<HttpRequestException>(() => second);
        await source.ListAsync("deepseek", null, 4, CancellationToken.None);

        Assert.Equal(2, claims);
    }

    [Theory]
    [InlineData("http://100.64.0.1:9876", 9876)]
    [InlineData("http://host.invalid:8787", 8787)]
    [InlineData("http://host.invalid", 80)]
    [InlineData("http://127.0.0.1:80", 80)]
    [InlineData("https://host.invalid", 443)]
    [InlineData("https://127.0.0.1:443", 443)]
    public void 服务地址只提取端口并且不会作为远程请求目标(string endpoint, int port) =>
        Assert.Equal(port, LocalSessionSource.Port(endpoint));

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Antigravity同一页仅在原连接重试一次(bool complete)
    {
        var calls = new List<(string Method, JsonElement Parameters)>();
        var retry = """{"data":[],"nextCursor":"again","listMeta":{"pageDisposition":"same_page_retry"}}""";
        var success = """{"data":[{"id":"1","cwd":"unused","cwdMissing":true,"claudeOwner":{"entrypoint":"desktop"}}],"listMeta":{"schemaVersion":1,"complete":true,"pageDisposition":"advance"}}""";
        var channel = new Channel(calls, new Queue<string>([retry, complete ? success : retry]));
        using var http = new HttpClient(new Handler(_ => Task.FromResult(Response("""{"token":"fixture-only"}"""))));
        using var source = new LocalSessionSource(9999, http, (uri, _, _) =>
        {
            Assert.Equal("?runtime=agy", uri.Query);
            return Task.FromResult<IDesktopRpcChannel>(channel);
        });
        var result = await source.ListAsync("agy", null, 1, CancellationToken.None);
        Assert.Equal(["initialize", "initialized", "thread/list", "thread/list"], calls.Select(call => call.Method));
        Assert.Equal("again", calls[^1].Parameters.GetProperty("cursor").GetString());
        Assert.False(result.HasMore);
        if (!complete) { Assert.NotNull(result.Warning); return; }
        Assert.Null(result.Warning);
        var row = Assert.Single(result.Sessions);
        Assert.Equal("Antigravity", row.RuntimeTitle);
        Assert.Equal("Antigravity 桌面版已打开", row.Holder);
        Assert.Empty(row.Cwd);
    }

    private static HttpResponseMessage Response(string text) => new(HttpStatusCode.OK)
    { Content = new StringContent(text, Encoding.UTF8, "application/json") };

    private sealed class Handler(Func<HttpRequestMessage, Task<HttpResponseMessage>> respond) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) => respond(request);
    }

    private sealed class Channel(List<(string Method, JsonElement Parameters)> calls, Queue<string>? responses = null) : IDesktopRpcChannel
    {
        private int pages;
        public bool Disposed { get; private set; }
        public Task<JsonElement> CallAsync(string method, object parameters, CancellationToken token)
        {
            calls.Add((method, JsonSerializer.SerializeToElement(parameters)));
            var result = method == "initialize" ? "{}" : responses is not null ? responses.Dequeue() : ++pages == 1
                ? """{"data":[{"id":"same","name":"one","status":"idle"}],"nextCursor":"cursor-one"}"""
                : """{"data":[{"id":"older","name":"two","status":"idle"}],"nextCursor":null}""";
            return Task.FromResult(JsonSerializer.Deserialize<JsonElement>(result));
        }
        public Task NotifyAsync(string method, object parameters, CancellationToken token)
        {
            calls.Add((method, JsonSerializer.SerializeToElement(parameters)));
            return Task.CompletedTask;
        }
        public ValueTask DisposeAsync() { Disposed = true; return ValueTask.CompletedTask; }
    }
}
