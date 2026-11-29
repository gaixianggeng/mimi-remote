using CommunityToolkit.Mvvm.Input;
using MimiRemote.Core;

namespace MimiRemote.App.ViewModels;

public abstract class ClientPageViewModel : PageState, IDisposable
{
    private int maintenanceDepth;
    private int maintenanceFocusLossObserved;
    private long activationSequence;
    private long suppressedThroughActivation;

    protected ClientContext Context { get; }
    protected CancellationTokenSource Lifetime { get; } = new();
    public IAsyncRelayCommand RefreshCommand { get; }
    public bool Active { get; private set; }

    protected ClientPageViewModel(ClientContext context)
    {
        Context = context;
        RefreshCommand = new AsyncRelayCommand(() => RunAsync(() =>
        {
            if (Context.IsMaintenanceIdentityRejected)
            {
                Report(MaintenanceRunResult.DescribeFailure(Context.MaintenanceRejectionLatch.FailureKind).Message, error: true);
                return Task.CompletedTask;
            }
            return Context.IsMaintenanceRunning ? Task.CompletedTask : RefreshAsync(true);
        }));
        context.StatusChanged += ContextChanged;
    }

    protected async Task<MaintenanceRunResult> RunPageMaintenanceAsync(
        MaintenancePurpose purpose,
        CancellationToken cancellationToken)
    {
        Interlocked.Increment(ref maintenanceDepth);
        Interlocked.Exchange(ref maintenanceFocusLossObserved, Active ? 0 : 1);
        try
        {
            return await Context.RunMaintenanceAsync(purpose, cancellationToken);
        }
        finally
        {
            var focusLost = Interlocked.Exchange(ref maintenanceFocusLossObserved, 0) != 0 || !Active;
            Interlocked.Decrement(ref maintenanceDepth);
            // 保留向导回读的配对票据，避免页面在焦点恢复时重新生成票据。
            if (focusLost)
            {
                SuppressWizardReturnActivationRefresh(suppressUpcoming: !Active);
            }
        }
    }

    private void SuppressWizardReturnActivationRefresh(bool suppressUpcoming)
    {
        var target = Volatile.Read(ref activationSequence) + (suppressUpcoming ? 1 : 0);
        while (true)
        {
            var current = Volatile.Read(ref suppressedThroughActivation);
            if (current >= target)
            {
                return;
            }
            if (Interlocked.CompareExchange(ref suppressedThroughActivation, target, current) == current)
            {
                return;
            }
        }
    }

    public async Task SetActiveAsync(bool active)
    {
        if (active == Active)
        {
            return;
        }
        Active = active;
        if (!active && Volatile.Read(ref maintenanceDepth) > 0)
        {
            Interlocked.Exchange(ref maintenanceFocusLossObserved, 1);
            SuppressWizardReturnActivationRefresh(suppressUpcoming: true);
        }
        OnActiveChanged();
        if (active)
        {
            var activation = Interlocked.Increment(ref activationSequence);
            await WhenIdle;
            if (!Active || Lifetime.IsCancellationRequested)
            {
                return;
            }
            if (activation != Volatile.Read(ref activationSequence)
                || activation <= Volatile.Read(ref suppressedThroughActivation)
                || !Context.CanRefreshAutomatically)
            {
                return;
            }
            await RunAsync(() => RefreshAsync(false));
        }
    }

    protected virtual void OnActiveChanged() { }

    public virtual void OnNavigatedFrom()
    {
        Interlocked.Exchange(ref suppressedThroughActivation, 0);
    }

    private async void ContextChanged(object? sender, EventArgs args)
    {
        await WhenIdle;
        if (Active && !Lifetime.IsCancellationRequested && Context.CanRefreshAutomatically)
        {
            await RunAsync(() => RefreshAsync(true));
        }
    }

    protected abstract Task RefreshAsync(bool force);

    public virtual void Dispose()
    {
        Active = false;
        Context.StatusChanged -= ContextChanged;
        Lifetime.Cancel();
        Lifetime.Dispose();
        GC.SuppressFinalize(this);
    }
}

// 生产上下文和页面测试夹具共用预检判断及结果发布，避免在夹具中复刻维护时序。
internal sealed class ClientGateRefresh
{
    private readonly object sync = new();
    private long gateRequest;
    private int activeMaintenanceRuns;
    private bool awaitingExplicitRefresh;

    internal bool IsMaintenanceRunning => Volatile.Read(ref activeMaintenanceRuns) > 0;

    internal bool CanRefreshAutomatically(MaintenanceRejectionLatch latch)
    {
        lock (sync)
        {
            return !IsMaintenanceRunning && !awaitingExplicitRefresh && !latch.IsRejected;
        }
    }

    internal void BeginMaintenance()
    {
        lock (sync)
        {
            activeMaintenanceRuns++;
            gateRequest++;
        }
    }

    internal void EndMaintenance(bool acceptedPreflight)
    {
        lock (sync)
        {
            awaitingExplicitRefresh = !acceptedPreflight;
            activeMaintenanceRuns--;
        }
    }

    internal async Task<string> ResolveActivationRouteAsync(bool pairRequested, MaintenanceRejectionLatch latch,
        Func<OnboardingGateState> currentState, Func<Task<OnboardingGateState>> refresh)
    {
        var state = CanRefreshAutomatically(latch) ? await refresh() : currentState();
        return OnboardingNavigationGate.ResolveActivationRoute(state, pairRequested);
    }

    internal async Task<OnboardingPreflightReport> ReadAsync(Func<Task<OnboardingPreflightReport>> read,
        Action<OnboardingPreflightReport?, OnboardingResolvedDiagnostic?> publish,
        MaintenanceRejectionLatch latch, CancellationToken token)
    {
        long request;
        lock (sync)
        {
            latch.ThrowIfRejected();
            if (IsMaintenanceRunning)
            {
                throw new OperationCanceledException("安装维护正在运行。", token);
            }
            request = ++gateRequest;
        }
        OnboardingPreflightReport report;
        try
        {
            report = await read();
        }
        catch (MaintenanceFailureException)
        {
            throw;
        }
        catch (Exception error) when (error is InvalidOperationException or InvalidDataException or IOException
            or TimeoutException or UnauthorizedAccessException or System.ComponentModel.Win32Exception)
        {
            Publish(null, error);
            throw;
        }
        Publish(report, null);
        return report;

        void Publish(OnboardingPreflightReport? current, Exception? error)
        {
            lock (sync)
            {
                token.ThrowIfCancellationRequested();
                if (request != gateRequest)
                {
                    throw new OperationCanceledException("已有更新的预检结果。", error, token);
                }
                latch.ThrowIfRejected();
                if (current is not null)
                {
                    awaitingExplicitRefresh = false;
                }
                publish(current, (error as OnboardingCliException)?.Diagnostic);
            }
        }
    }
}
