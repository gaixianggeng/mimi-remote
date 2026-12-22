using Microsoft.UI.Xaml;
using MimiRemote.App.ViewModels;

namespace MimiRemote.App.Pages;

public sealed partial class ConnectionPage : ClientPage
{
    public ConnectionViewModel ViewModel { get; } = new(App.Services);
    public override ClientPageViewModel Model => ViewModel;
    public WorkspaceViewModel Workspace { get; } = App.Services.Workspace;
    public ConnectionPage()
    {
        InitializeComponent();
        InitializeBrowser(Browser, Inspector, CloseInspector, tailcatButton, tailscaleButton, lanButton);
    }
    private void Pair(object sender, RoutedEventArgs args) => App.Services.NavigateRoute("pair");
    private void Refresh(object sender, RoutedEventArgs args)
    {
        _ = Workspace.RefreshAsync(true);
        ViewModel.RefreshCommand.Execute(null);
    }
    private void SelectModule(object sender, RoutedEventArgs args) => ShowDetails((string)((FrameworkElement)sender).Tag);
    public override void ShowDetails(string key)
    {
        InspectorTitle.Text = key switch { "tailscale" => "Tailscale", "lan" => "同一局域网", _ => "内置连接" };
        var network = key is "tailscale" or "lan";
        Builtin.Visibility = network ? Visibility.Collapsed : Visibility.Visible;
        Network.Visibility = network ? Visibility.Visible : Visibility.Collapsed;
        NetworkHint.Text = key == "tailscale" ? "请在电脑和手机上安装并登录 Tailscale。" : "仅在信任的专用网络中允许局域网连接。";
        RevealDetails(key);
    }
}
