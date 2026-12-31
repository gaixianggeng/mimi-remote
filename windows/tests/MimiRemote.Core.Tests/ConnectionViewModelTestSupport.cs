using MimiRemote.App.ViewModels;
using MimiRemote.Core;

// Only platform/context boundaries are replaced. The view models themselves are linked unchanged.
namespace Microsoft.UI.Xaml
{
    public sealed class DispatcherTimer
    {
        public TimeSpan Interval { get; set; }
        public bool IsEnabled { get; private set; }
        public event EventHandler<object>? Tick;
        public void Start() => IsEnabled = true;
        public void Stop() => IsEnabled = false;
        public void RaiseTick()
        {
            if (IsEnabled)
            {
                Tick?.Invoke(this, EventArgs.Empty);
            }
        }
    }
}

namespace MimiRemote.App
{
    internal static class DesktopPreferences
    {
        internal static string ConfigPath { get; set; } = Path.Combine(
            Path.GetTempPath(),
            "mimi-test-missing-config-" + Guid.NewGuid().ToString("N"),
            "config.json");
    }

    public sealed class ClientContext
    {
        internal const string TestInstallDirectory = @"C:\Users\tester\AppData\Local\Programs\Mimi Remote";
        private readonly string? installDirectory;
        private readonly ClientGateRefresh gateRefresh = new();
        private OnboardingGateState gateState;

        private ViewModels.WorkspaceViewModel? workspace;
        public ViewModels.WorkspaceViewModel Workspace => workspace ??= new(this, CreateSource);
        public Func<int, IDesktopSessionSource>? CreateSource { get; set; }

        public ClientContext(string? installDirectory = TestInstallDirectory)
        {
            this.installDirectory = installDirectory;
            Agent = new PollingTestAgent(MaintenanceRejectionLatch);
        }

        public bool Preview { get; set; }
        public bool HasAgent { get; set; } = true;
        public MaintenanceRejectionLatch MaintenanceRejectionLatch { get; } = new();
        public bool IsMaintenanceIdentityRejected => MaintenanceRejectionLatch.IsRejected;
        public bool IsMaintenanceRunning => gateRefresh.IsMaintenanceRunning;
        internal bool CanRefreshAutomatically => gateRefresh.CanRefreshAutomatically(MaintenanceRejectionLatch);
        public PollingTestAgent Agent { get; }
        public HostStatus Status { get; set; } = new() { ServiceOk = false };
        public OnboardingPreflightReport? LastPreflight { get; private set; }
        public OnboardingResolvedDiagnostic? LastPreflightError { get; private set; }
        public string? VerifiedCapability { get; private set; }
        public OnboardingGateState GateState => gateState;

        public event EventHandler? StatusChanged;
        public event EventHandler<OnboardingGateState>? GateStateChanged;

        public Func<string, string, Task<bool>> Confirm { get; set; } = (_, _) => Task.FromResult(false);
        public Action<Type> Navigate { get; set; } = _ => { };
        public Action<string> NavigateRoute { get; set; } = _ => { };
        public Func<Task<string?>> PickFolder { get; set; } = () => Task.FromResult<string?>(null);
        public Func<Task<string?>> PickFile { get; set; } = () => Task.FromResult<string?>(null);
        public Action<string> OpenUrl { get; set; } = _ => { };
        public Action<string> OpenSettings { get; set; } = _ => { };
        public Func<string, bool> CopyToClipboard { get; set; } = _ => true;
        public Func<MaintenancePurpose, CancellationToken, Task<MaintenanceRunResult>>? RunInstallerMaintenance { get; set; }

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
                // 页面测试的可信夹具默认模拟当前安装目标，显式指定的目录仍参与校验。
                if (result.BrokerVerified && result.VerifiedInstallDirectory is null)
                {
                    result = result with { VerifiedInstallDirectory = installDirectory };
                }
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
            if (result.PostRunStatus is { } refreshed)
            {
                Status = refreshed;
            }
            if (result.PostRunPreflight is { } verifiedPreflight)
            {
                UpdateGateFromPreflight(verifiedPreflight);
            }
            return result;
        }

        public void SetVerifiedCapability(string? capability)
        {
            VerifiedCapability = capability == OnboardingSchema.DoctorFixCapability ? capability : null;
        }

        public void UpdateGateFromPreflight(OnboardingPreflightReport? report, OnboardingResolvedDiagnostic? error = null)
        {
            LastPreflight = report;
            LastPreflightError = error;
            var next = OnboardingNavigationGate.Evaluate(report, error, Preview);
            if (next != gateState)
            {
                gateState = next;
                GateStateChanged?.Invoke(this, gateState);
            }
        }

        public Task<OnboardingPreflightReport> ReadPreflightAsync(OnboardingPreflightOptions options,
            Action<OnboardingCheck>? onProgress, CancellationToken cancellationToken) =>
            gateRefresh.ReadAsync(() => Agent.PreflightAsync(options, onProgress, "windows", cancellationToken),
                UpdateGateFromPreflight, MaintenanceRejectionLatch, cancellationToken);

        internal Task<string> ResolveActivationRouteAsync(bool pairRequested) =>
            gateRefresh.ResolveActivationRouteAsync(pairRequested, MaintenanceRejectionLatch, () => GateState, async () =>
            {
                await ReadPreflightAsync(new OnboardingPreflightOptions { Stage = "setup" }, null, CancellationToken.None);
                return GateState;
            });

        public Task<HostStatus> ReadStatusAsync(bool runtime = false, bool force = false, CancellationToken token = default)
        {
            MaintenanceRejectionLatch.ThrowIfRejected();
            return Task.FromResult(Status);
        }

        public async Task ChangeAsync(Func<Task> action)
        {
            await action();
            StatusChanged?.Invoke(this, EventArgs.Empty);
        }

        public void RaiseStatusChanged() => StatusChanged?.Invoke(this, EventArgs.Empty);
    }

    public sealed class PollingTestAgent(MaintenanceRejectionLatch? rejectionLatch = null) : IAgentCommand
    {
        public List<string[]> Calls { get; } = [];
        public Func<CancellationToken, Task<TailcatStatus>> ReadTailcat { get; set; } = _ => Task.FromResult(new TailcatStatus());
        public Func<string[], CancellationToken, Task<string>>? RunHandler { get; set; }
        public Func<OnboardingPreflightOptions, Action<OnboardingCheck>?, CancellationToken, Task<OnboardingPreflightReport>>? PreflightHandler { get; set; }

        public Func<CancellationToken, Task<ClientSnapshot>> ReadClients { get; set; } = _ => Task.FromResult(new ClientSnapshot([]));
        public async Task<T> ReadAsync<T>(string[] arguments, CancellationToken token = default)
        {
            rejectionLatch?.ThrowIfRejected();
            if (arguments is ["diagnostics", "clients", "--json"]) { return (T)(object)await ReadClients(token); }
            return (T)(object)await ReadTailcat(token);
        }

        public async Task<OnboardingPreflightReport> PreflightAsync(
            OnboardingPreflightOptions options,
            Action<OnboardingCheck>? onProgress = null,
            string platform = "windows",
            CancellationToken cancellationToken = default)
        {
            rejectionLatch?.ThrowIfRejected();
            Calls.Add(AgentClient.PreflightArguments(options));
            if (PreflightHandler is not null)
            {
                return await PreflightHandler(options, onProgress, cancellationToken).ConfigureAwait(false);
            }
            var stdout = RunHandler is not null
                ? await RunHandler(AgentClient.PreflightArguments(options), cancellationToken).ConfigureAwait(false)
                : "";
            if (!OnboardingCopyCatalog.TryDecodeAndValidateReport(
                stdout,
                platform,
                expectedStage: options.Stage,
                nativeOverlay: false,
                verifiedCapability: options.VerifiedCapability,
                out var report,
                out var error))
            {
                throw new InvalidDataException($"无法解析预检报告：{error}");
            }
            return report;
        }

        public async Task<SetupReceipt> SetupAsync(string scanRoot, OnboardingSetupOptions? options = null, CancellationToken cancellationToken = default)
        {
            var stdout = await RunAsync(AgentClient.SetupArguments(scanRoot, options), cancellationToken).ConfigureAwait(false);
            if (!OnboardingCopyCatalog.TryDecodeSetupReceipt(stdout, out var receipt, out var error))
            {
                throw new InvalidDataException($"无法解析首次设置结果：{error}");
            }
            return receipt;
        }

        public async Task<UpReadinessReceipt> UpAsync(int waitSeconds = 60, CancellationToken cancellationToken = default)
        {
            var stdout = await RunAsync(AgentClient.UpArguments(waitSeconds), cancellationToken).ConfigureAwait(false);
            if (!OnboardingCopyCatalog.TryDecodeUpReadinessReceipt(stdout, out var receipt, out var error))
            {
                throw new InvalidDataException($"后台服务尚未确认就绪：{error}");
            }
            return receipt;
        }

        public async Task<PairingTicketReceipt> PairAsync(string network, CancellationToken cancellationToken = default)
        {
            var stdout = await RunAsync(AgentClient.PairArguments(network), cancellationToken).ConfigureAwait(false);
            if (!OnboardingCopyCatalog.TryDecodePairingTicketReceipt(stdout, requireNetwork: false, out var receipt, out var error))
            {
                throw new InvalidDataException($"无法解析配对票据：{error}");
            }
            return receipt;
        }

        public Task<string> RunAsync(string[] arguments, CancellationToken cancellationToken = default) =>
            RunAsync(arguments, allowFailure: false, cancellationToken);

        public Task<string> RunAsync(string[] arguments, bool allowFailure, CancellationToken cancellationToken = default)
        {
            rejectionLatch?.ThrowIfRejected();
            Calls.Add(arguments);
            return RunHandler is not null ? RunHandler(arguments, cancellationToken) : Task.FromResult("{}");
        }

        public Task<string> RunWithInputAsync(string[] arguments, string input, CancellationToken cancellationToken = default)
        {
            rejectionLatch?.ThrowIfRejected();
            Calls.Add(arguments);
            return RunHandler is not null ? RunHandler(arguments, cancellationToken) : Task.FromResult("{}");
        }
    }
}

namespace MimiRemote.App.Pages
{
    public sealed class PairingPage
    {
    }
}
