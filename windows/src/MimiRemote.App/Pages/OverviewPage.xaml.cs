using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using MimiRemote.App.ViewModels;

namespace MimiRemote.App.Pages;

public sealed partial class OverviewPage : ClientPage
{
    public OverviewViewModel ViewModel { get; } = new(App.Services);
    public override ClientPageViewModel Model => ViewModel;
    public OverviewPage() { InitializeComponent(); }
    private void OpenPage(object sender, RoutedEventArgs args) => App.Services.NavigateRoute((string)((FrameworkElement)sender).Tag);
    private void OpenAssistant(object sender, RoutedEventArgs args) => App.Services.ShowDetails("assistants", (string)((Button)sender).Tag);
    private void OpenSession(object sender, RoutedEventArgs args) => App.Services.ShowDetails("sessions", (string)((Button)sender).Tag);
    private void TilesResized(object sender, SizeChangedEventArgs args)
    {
        var tiles = (Grid)sender;
        var narrow = args.NewSize.Width < 650;
        for (var i = 0; i < tiles.Children.Count; i++)
        {
            Grid.SetColumn((FrameworkElement)tiles.Children[i], narrow ? i % 2 * 2 : i);
            Grid.SetColumnSpan((FrameworkElement)tiles.Children[i], narrow ? 2 : 1);
            Grid.SetRow((FrameworkElement)tiles.Children[i], narrow ? i / 2 : 0);
        }
    }
}
