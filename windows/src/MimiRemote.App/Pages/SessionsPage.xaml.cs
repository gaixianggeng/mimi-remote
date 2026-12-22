using Microsoft.UI.Xaml;
using MimiRemote.App.ViewModels;

namespace MimiRemote.App.Pages;

public sealed partial class SessionsPage : ClientPage
{
    public SessionsViewModel ViewModel { get; } = new(App.Services);
    public SessionHandoffViewModel Handoff { get; } = new(App.Services, new WindowsSessionLauncher(App.Services));
    public override ClientPageViewModel Model => ViewModel;
    private string? selected;
    public SessionsPage()
    {
        InitializeComponent();
        InitializeBrowser(Browser, Inspector, CloseInspector);
        InspectorTitle.Text = "会话信息";
        App.Services.Workspace.DirectoryChanged += (_, _) => UpdateInspector();
        Loaded += async (_, _) => await Handoff.DetectDesktopAsync();
        ActualThemeChanged += (_, _) => ViewModel.ApplyRows();
    }
    private void SessionClicked(object sender, Microsoft.UI.Xaml.Controls.ItemClickEventArgs args)
    {
        if (args.ClickedItem is SessionRow row) { ShowDetails(row.Session.Key); }
    }

    public override void ShowDetails(string key)
    {
        selected = key;
        if (UpdateInspector()) { RevealDetails(key); }
    }

    private bool UpdateInspector()
    {
        if (selected is null) { return false; }
        var session = App.Services.Workspace.Store?.Sessions.FirstOrDefault(row => row.Key == selected);
        var runtime = App.Services.Workspace.Scope.Selected;
        if (session is null || runtime != "all" && session.Runtime != runtime)
        {
            DismissDetails();
            return false;
        }
        Handoff.Select(session);
        var row = new SessionRow(session, DateTimeOffset.Now);
        SessionTitle.Text = row.Title;
        SessionStatus.Text = $"{session.RuntimeTitle}  ·  {row.Status}" + (session.Holder is null ? "" : $"\n{session.Holder}");
        SessionPath.Text = row.Project;
        SessionUpdated.Text = row.Updated;
        return true;
    }

    public override bool DismissDetails()
    {
        selected = null;
        Handoff.Select(null);
        SessionTitle.Text = SessionStatus.Text = SessionPath.Text = SessionUpdated.Text = "";
        return base.DismissDetails();
    }

    private async void OpenPrimary(object sender, RoutedEventArgs args) => await Handoff.OpenAsync(Handoff.Preferred);
    private async void OpenAlternate(object sender, RoutedEventArgs args) => await Handoff.OpenAsync(Handoff.Alternate);

    private async void OpenFromRow(object sender, RoutedEventArgs args)
    {
        if (Handoff.IsBusy || sender is not FrameworkElement { Tag: string key }) { return; }
        ShowDetails(key);
        if (selected == key && Handoff.CanOpen) { await Handoff.OpenAsync(Handoff.Preferred); }
    }

    private void FiltersResized(object sender, SizeChangedEventArgs args)
    {
        var narrow = args.NewSize.Width < 540;
        Microsoft.UI.Xaml.Controls.Grid.SetColumnSpan(RuntimeFilter, narrow ? 2 : 1);
        Microsoft.UI.Xaml.Controls.Grid.SetRow(ProjectFilter, narrow ? 1 : 0);
        Microsoft.UI.Xaml.Controls.Grid.SetColumn(ProjectFilter, narrow ? 0 : 1);
        Microsoft.UI.Xaml.Controls.Grid.SetColumnSpan(ProjectFilter, narrow ? 2 : 1);
    }
}
