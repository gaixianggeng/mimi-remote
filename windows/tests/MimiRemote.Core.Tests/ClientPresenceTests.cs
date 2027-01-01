using System.Text.Json;
using MimiRemote.Core;
using Xunit;

namespace MimiRemote.Core.Tests;

public sealed class ClientPresenceTests
{
    [Fact]
    public void 解析匿名快照并按设备合并在线偏好()
    {
        var clients = JsonSerializer.Deserialize<ClientSnapshot>("""
            {"clients":[
             {"id":1,"platform":"iphone","runtimes":["codex","claude"],"session_scope":{"enabled":["codex","claude"],"selection":"claude"}},
             {"id":2,"platform":"ipad","runtimes":["agy"],"session_scope":{"enabled":["agy","claude"],"selection":"claude"}},
             {"id":3,"platform":"legacy","runtimes":["codex"]}],"unidentified_connections":2}
            """, AgentClient.JsonOptions)!;
        Assert.True(clients.IsValid);
        Assert.Equal(3, clients.Clients.Count);
        Assert.Equal(2, clients.UnidentifiedConnections);
        Assert.Equal("iPhone", clients.Clients[0].Name);
        Assert.Equal("Codex、Claude", clients.Clients[0].Channels);
        var scope = new SessionScope();
        scope.Update(clients);
        Assert.True(scope.Allowed!.SetEquals(["codex", "claude", "agy"]));
        scope.Resolve(["codex", "claude"]);
        Assert.Equal("claude", scope.Selected);
        scope.Resolve(["codex"]);
        Assert.Equal("all", scope.Selected);
        Assert.False(new ClientSnapshot([clients.Clients[0], clients.Clients[0]]).IsValid);
    }

    [Fact]
    public void 多端冲突显示全部且手动选择失效后恢复跟随()
    {
        var scope = new SessionScope();
        var first = new OnlineClient(1, "iphone", ["claude"], new(["codex", "claude"], "claude"));
        var second = new OnlineClient(2, "mac", ["agy"], new(["agy"], "agy"));
        string[] available = ["codex", "claude", "agy"];
        scope.Update(new([first, second]));
        scope.Resolve(available);
        Assert.Equal("all", scope.Selected);
        scope.Select("codex", available);
        scope.Update(new([first]));
        scope.Resolve(["codex", "claude"]);
        Assert.False(scope.Following);
        Assert.Equal("codex", scope.Selected);
        scope.Select(null, available);
        Assert.Equal("claude", scope.Selected);
        scope.Select("codex", available);
        scope.Update(new([second]));
        scope.Resolve(["agy"]);
        Assert.True(scope.Following);
        Assert.Equal("agy", scope.Selected);
        scope.Update(new([]));
        scope.Resolve(available);
        Assert.Null(scope.Allowed);
        Assert.Equal("all", scope.Selected);
    }
}
