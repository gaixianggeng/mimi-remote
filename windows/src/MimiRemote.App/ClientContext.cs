using System.Reflection;
using MimiRemote.App.ViewModels;
using MimiRemote.Core;

namespace MimiRemote.App;

/// <summary>Shared services and short-lived read cache; pages own their presentation state.</summary>
public sealed class ClientContext : IDisposable
{
    private readonly AgentClient? agent;
    private readonly string? installDirectory;
    private Task<HostStatus>? statusRequest;
    private int requestRevision;
    private HostStatus? cached;
    private DateTimeOffset statusAt;
    private bool hasRuntime;
    private int revision;
    private readonly SemaphoreSlim changes = new(1, 1);
    private OnboardingGateState gateState;
    private bool gateInitialized;
    private readonly ClientGateRefresh gateRefresh = new();

    public ViewModels.WorkspaceViewModel Workspace { get; }
    public bool Preview { get; }
    internal DesktopInstallation? Installation { get; init; }
    public bool IsMaintenanceRunning => gateRefresh.IsMaintenanceRunning;
    internal bool CanRefreshAutomatically => gateRefresh.CanRefreshAutomatically(MaintenanceRejectionLatch);
    public MaintenanceRejectionLatch MaintenanceRejectionLatch { get; } = new();
    public bool IsMaintenanceIdentityRejected => MaintenanceRejectionLatch.IsRejected;
    internal DesktopPreferences Preferences { get; } = DesktopPreferences.Load();
    public Action Quit { get; set; } = () => { };
    public ClientBuild Build { get; } = ClientBuild.Parse(typeof(App).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion);
    public Func<string, string, Task<bool>> Confirm { get; set; } = (_, _) => Task.FromResult(false);
    public Action<string, string> ShowDetails { get; set; } = (_, _) => { };
    public Action<Type> Navigate { get; set; } = _ => { };
    public Action<string> NavigateRoute { get; set; } = _ => { };
    public Func<Task<string?>> PickFolder { get; set; } = () => Task.FromResult<string?>(null);
    public Func<Task<string?>> PickFile { get; set; } = () => Task.FromResult<string?>(null);
    public Action<string> OpenUrl { get; set; } = _ => { };
    public Action<string> OpenSettings { get; set; } = _ => { };
    public Func<string, bool> CopyToClipboard { get; set; } = _ => false;
    public Func<MaintenancePurpose, CancellationToken, Task<MaintenanceRunResult>>? RunInstallerMaintenance { get; init; }
    public Action<string, string> Notify { get; set; } = (_, _) => { };
    public HostStatus? LastStatus => cached;
    public OnboardingPreflightReport? LastPreflight { get; private set; }
    public OnboardingResolvedDiagnostic? LastPreflightError { get; private set; }
    public string? VerifiedCapability { get; private set; }
    public OnboardingGateState GateState => gateState;
    public bool GateInitialized => gateInitialized;

    public event EventHandler? StatusChanged;
    public event EventHandler<OnboardingGateState>? GateStateChanged;

    public ClientContext(bool preview)
    {
        Preview = preview;
        Workspace = new(this);
        gateState = preview ? OnboardingGateState.Confirmed : OnboardingGateState.Unconfigured;
        gateInitialized = preview;
        if (!preview)
        {
            RunInstallerMaintenance = RunTrustedInstallerMaintenanceAsync;
            // 普通命令和可信维护共用启动时选定的安装目标，避免后续安装位置变化切换代理。
            installDirectory = WindowsMaintenanceNative.ResolveCandidateInstallDirectory();
            if (installDirectory is not null)
            {
                var executable = Path.Combine(installDirectory, WindowsMaintenanceClient.BrokerRole);
                if (File.Exists(executable))
                {
                    agent = new AgentClient(executable, MaintenanceRejectionLatch);
                }
            }
        }
    }

    public async Task<MaintenanceRunResult> RunMaintenanceAsync(MaintenancePurpose purpose, CancellationToken token = default)
    {
        gateRefresh.BeginMaintenance();
        MaintenanceRunResult? accepted = null;
        try
        {
            var startedAt = MaintenanceRejectionLatch.RejectionVersion;
            var result = RunInstallerMaintenance is { } run
                ? await run(purpose, token)
                : MaintenanceRunResult.Failure(MaintenanceFailureKind.UnsignedBuild);
            accepted = RecordMaintenanceResult(result, startedAt, purpose);
            return accepted;
        }
        finally
        {
            gateRefresh.EndMaintenance(accepted?.PostRunPreflight is not null);
        }
    }

    private MaintenanceRunResult RecordMaintenanceResult(MaintenanceRunResult result, long startedAt, MaintenancePurpose purpose)
    {
        if (!MaintenanceRejectionLatch.ApplyResult(result, startedAt, installDirectory, purpose))
        {
            return result.DiscardReadback();
        }
        if (result.PostRunStatus is null && result.PostRunPreflight is null)
        {
            return result;
        }
        Invalidate();
        if (result.PostRunStatus is { } refreshed)
        {
            cached = refreshed;
            hasRuntime = true;
            statusAt = DateTimeOffset.UtcNow;
        }
        if (result.PostRunPreflight is { } verifiedPreflight)
        {
            UpdateGateFromPreflight(verifiedPreflight);
        }
        return result;
    }

    private Task<MaintenanceRunResult> RunTrustedInstallerMaintenanceAsync(MaintenancePurpose purpose, CancellationToken token)
    {
        var native = new WindowsMaintenanceNative();
        var client = new WindowsMaintenanceClient(
            () => installDirectory,
            () => WindowsMaintenanceNative.ResolveExpectedVersion(Build),
            () => WindowsMaintenanceNative.ResolvePreTrustedPublisherSha256(Build, typeof(App).Assembly),
            native);
        var preflightStage = purpose == MaintenancePurpose.ConfirmWorkspace ? "setup" : "pair";
        return Task.Run(
            () => client.RunModifyAsync(purpose, preflightStage, VerifiedCapability, token),
            token);
    }

    public AgentClient Agent => agent ?? throw new InvalidOperationException(Preview
        ? "界面预览不会更改电脑服务。" : "未找到电脑服务，请先安装 Mimi Remote。");

    public bool HasAgent => agent is not null;

    public void UpdateGateFromPreflight(OnboardingPreflightReport? report, OnboardingResolvedDiagnostic? error = null)
    {
        LastPreflight = report;
        LastPreflightError = error;
        gateInitialized = true;
        var next = OnboardingNavigationGate.Evaluate(report, error, Preview);
        if (next != gateState)
        {
            gateState = next;
            GateStateChanged?.Invoke(this, gateState);
        }
    }

    public void SetVerifiedCapability(string? capability)
    {
        VerifiedCapability = capability == OnboardingSchema.DoctorFixCapability ? capability : null;
    }

    public Task<OnboardingPreflightReport> ReadPreflightAsync(OnboardingPreflightOptions options,
        Action<OnboardingCheck>? onProgress, CancellationToken cancellationToken) =>
        gateRefresh.ReadAsync(() => Agent.PreflightAsync(options, onProgress, "windows", cancellationToken),
            UpdateGateFromPreflight, MaintenanceRejectionLatch, cancellationToken);

    internal Task<string> ResolveActivationRouteAsync(bool pairRequested, CancellationToken token) =>
        gateRefresh.ResolveActivationRouteAsync(pairRequested, MaintenanceRejectionLatch,
            () => GateState, () => RefreshGateAsync(token));

    public async Task<OnboardingGateState> RefreshGateAsync(CancellationToken token = default)
    {
        if (IsMaintenanceRunning || IsMaintenanceIdentityRejected)
        {
            return gateState;
        }
        if (Preview)
        {
            UpdateGateFromPreflight(null, null);
            return gateState;
        }
        if (agent is null)
        {
            UpdateGateFromPreflight(null, OnboardingCopyCatalog.SynthesizeLocal("embedded_binary_missing", "service_daemon"));
            return gateState;
        }
        try
        {
            await ReadPreflightAsync(new OnboardingPreflightOptions
            {
                Stage = "setup",
                ProgressJson = false,
                VerifiedCapability = VerifiedCapability,
            }, null, token);
        }
        catch (Exception error) when (error is InvalidOperationException or InvalidDataException or IOException
            or TimeoutException or UnauthorizedAccessException or System.ComponentModel.Win32Exception or OperationCanceledException)
        {
            // ReadPreflightAsync publishes the current failure and ignores superseded reads.
        }
        return gateState;
    }

    public async Task<HostStatus> ReadStatusAsync(bool runtime = false, bool force = false, CancellationToken token = default)
    {
        MaintenanceRejectionLatch.ThrowIfRejected();
        if (cached is not null && !force && (!runtime || hasRuntime) && DateTimeOffset.UtcNow - statusAt < TimeSpan.FromSeconds(15))
        {
            return cached;
        }
        while (true)
        {
            MaintenanceRejectionLatch.ThrowIfRejected();
            if (statusRequest is null || statusRequest.IsCompleted || requestRevision != revision)
            {
                requestRevision = revision;
                statusRequest = ReadCoreAsync(runtime, requestRevision);
            }
            var expected = requestRevision;
            var pending = await statusRequest.WaitAsync(token);
            MaintenanceRejectionLatch.ThrowIfRejected();
            if (expected != revision)
            {
                continue;
            }
            if (!runtime || hasRuntime)
            {
                return pending;
            }
        }
    }

    private async Task<HostStatus> ReadCoreAsync(bool runtime, int expected)
    {
#if DEBUG
        if (Preview)
        {
            cached = PreviewData.Host;
            hasRuntime = true;
            statusAt = DateTimeOffset.UtcNow;
            return cached;
        }
#endif
        MaintenanceRejectionLatch.ThrowIfRejected();
        var status = await Agent.ReadAsync<HostStatus>(runtime ? ["status", "--json", "--runtime"] : ["status", "--json"]);
        MaintenanceRejectionLatch.ThrowIfRejected();
        if (expected == revision)
        {
            cached = status;
            hasRuntime = runtime;
            statusAt = DateTimeOffset.UtcNow;
        }
        return status;
    }

    public void Invalidate()
    {
        revision++;
        statusAt = DateTimeOffset.MinValue;
    }

    public async Task ChangeAsync(Func<Task> action)
    {
        await changes.WaitAsync();
        try
        {
            await action();
        }
        finally
        {
            Invalidate();
            changes.Release();
            StatusChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    // An operation can still unwind after the window closes. Its finally must be able to release the gate.
    public void Dispose()
    {
        Workspace.Dispose();
        StatusChanged = null;
        GateStateChanged = null;
    }
}
