using CommunityToolkit.Mvvm.Input;
using MimiRemote.Core;

namespace MimiRemote.App.ViewModels;

public sealed class OverviewViewModel : ClientPageViewModel
{
    public WorkspaceViewModel Workspace => Context.Workspace;
    private HostStatus? host => Workspace.Host;
    public bool CanStart => !IsBusy && host is { ProcessOk: false };
    public bool CanStop => !IsBusy && host is { ProcessOk: true };
    public IAsyncRelayCommand StartCommand { get; }
    public IAsyncRelayCommand RestartCommand { get; }
    public IAsyncRelayCommand StopCommand { get; }
    public IRelayCommand PairCommand { get; }
    public OverviewViewModel(ClientContext context) : base(context)
    {
        Workspace.PropertyChanged += WorkspaceChanged;
        StartCommand = new AsyncRelayCommand(() => ServiceAsync("start"), () => CanStart);
        RestartCommand = new AsyncRelayCommand(() => ServiceAsync("restart"), () => CanStop);
        StopCommand = new AsyncRelayCommand(() => ServiceAsync("stop"), () => CanStop);
        PairCommand = new RelayCommand(() => Context.Navigate(typeof(Pages.PairingPage)));
        PropertyChanged += (_, args) => { if (args.PropertyName == nameof(IsBusy)) { UpdateCommands(); } };
    }
    private void WorkspaceChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
    {
        if (args.PropertyName == nameof(Workspace.Host)) { UpdateCommands(); }
    }
    public override void Dispose() { Workspace.PropertyChanged -= WorkspaceChanged; base.Dispose(); }
    protected override Task RefreshAsync(bool force) => Workspace.RefreshAsync(force);
    private Task ServiceAsync(string action) => RunAsync(async () =>
    {
        if (action != "start" && !await Context.Confirm(action == "stop" ? "停止电脑服务？" : "重新启动电脑服务？", "手机连接会暂时断开，正在进行的会话可能受到影响。")) { return; }
        await Context.ChangeAsync(async () => await Context.Agent.RunAsync(action == "stop" ? [action] : [action, "--wait", "60s", "--no-pair"], Lifetime.Token));
    });
    private void UpdateCommands()
    {
        OnPropertyChanged(nameof(CanStart)); OnPropertyChanged(nameof(CanStop));
        StartCommand.NotifyCanExecuteChanged(); RestartCommand.NotifyCanExecuteChanged(); StopCommand.NotifyCanExecuteChanged();
    }
}
