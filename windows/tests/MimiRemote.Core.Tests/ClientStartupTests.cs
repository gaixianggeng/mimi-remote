using MimiRemote.Core;
using Xunit;

namespace MimiRemote.Core.Tests;

public sealed class ClientStartupTests
{
    [Theory]
    [InlineData("", true, false)]
    [InlineData("--background", false, false)]
    [InlineData("--pair", true, true)]
    [InlineData("--background --pair", true, true)]
    [InlineData("--pair --background", true, true)]
    [InlineData("--pairing --background-task", true, false)]
    public void 首次启动和重定向使用相同的窗口与配对策略(string flags, bool show, bool pair)
    {
        var startup = ClientStartup.FromArguments(flags.Split(' ', StringSplitOptions.RemoveEmptyEntries));
        Assert.True(startup.ShouldLaunch(installed: true, legacyTrayExists: false));
        Assert.False(startup.ShouldLaunch(installed: true, legacyTrayExists: true));
        Assert.Equal(show, startup.ShowWindow);
        Assert.Equal(pair, startup.PairRequested);
        if (OperatingSystem.IsWindows())
        {
            Assert.Equal(startup, ClientStartup.FromRedirectedArguments(flags));
        }
    }

    [Fact]
    public void 重定向只识别完整参数并保留工作区确认限制()
    {
        if (!OperatingSystem.IsWindows()) { return; }
        const string path = """
            "C:\Mimi --pair --background Test\app\MimiRemote.exe"
            """;
        Assert.Equal(default, ClientStartup.FromRedirectedArguments(path));
        var startup = ClientStartup.FromRedirectedArguments(path + " \"--pair\" --background");
        Assert.True(startup.ShowWindow);
        Assert.True(startup.PairRequested);
        Assert.Equal(OnboardingNavigationGate.RouteSetup,
            OnboardingNavigationGate.ResolveActivationRoute(OnboardingGateState.PendingConfirmation, startup.PairRequested));
        Assert.Equal(OnboardingNavigationGate.RoutePair,
            OnboardingNavigationGate.ResolveActivationRoute(OnboardingGateState.Confirmed, startup.PairRequested));
    }
}
