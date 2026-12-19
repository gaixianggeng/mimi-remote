using Microsoft.UI.Xaml;
using MimiRemote.App.ViewModels;

namespace MimiRemote.App.Pages;

public sealed partial class AssistantsPage : ClientPage
{
    public AssistantsViewModel ViewModel { get; } = new(App.Services);
    public override ClientPageViewModel Model => ViewModel;
    public AssistantsPage()
    {
        InitializeComponent();
        InitializeBrowser(Browser, Inspector, CloseInspector, codexButton, claudeButton, agyButton, deepseekButton);
        Unloaded += (_, _) => HarnessLink.Password = "";
    }

    private void SelectModule(object sender, RoutedEventArgs args) => ShowDetails((string)((FrameworkElement)sender).Tag);

    public override void ShowDetails(string key)
    {
        var card = key switch { "codex" => ViewModel.Codex, "claude" => ViewModel.Claude, "agy" => ViewModel.Agy, _ => null };
        if (card is null && key != "deepseek") { return; }
        if (card is not null) { HarnessLink.Password = ""; }
        AssistantSettings.Visibility = card is null ? Visibility.Collapsed : Visibility.Visible;
        AssistantSettings.Content = card;
        HarnessSettings.Visibility = card is null ? Visibility.Visible : Visibility.Collapsed;
        InspectorTitle.Text = card?.Title ?? "DeepSeek Harness";
        RevealDetails(key);
    }

    public override bool DismissDetails()
    {
        HarnessLink.Password = "";
        return base.DismissDetails();
    }

    private void ConnectHarness(object sender, Microsoft.UI.Xaml.RoutedEventArgs args)
    {
        var input = HarnessLink.Password;
        HarnessLink.Password = "";
        ViewModel.ConnectCommand.Execute(input);
    }
}
