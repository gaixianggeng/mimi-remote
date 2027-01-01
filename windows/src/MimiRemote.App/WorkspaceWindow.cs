using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using MimiRemote.App.Pages;
using MimiRemote.Core;
using Windows.System;

namespace MimiRemote.App;

public sealed partial class MainWindow
{
    private PairingPage? pairing;
    private string? returnTransport;
    private Control? previousFocus;
    private bool PairOpen => PairLayer.Visibility == Visibility.Visible;
    private IEnumerable<NavigationViewItem> NavigationItems =>
        Navigation.MenuItems.Concat(Navigation.FooterMenuItems).OfType<NavigationViewItem>();

    private void InitializeWorkspace()
    {
        context.ShowDetails = (route, key) =>
        {
            ShowPage(route, show: false);
            if (ContentFrame.Content is ClientPage page && RouteByPageType[page.GetType()] == route)
            {
                page.ShowDetails(key);
            }
        };
        context.Workspace.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName != nameof(context.Workspace.Host)) { return; }
            ServiceLabel.Text = context.Workspace.Ready ? "服务运行中" : context.Workspace.Heading;
            ServiceIcon.Foreground = (Brush)Application.Current.Resources[context.Workspace.Ready
                ? "SystemFillColorSuccessBrush" : "TextFillColorSecondaryBrush"];
        };
        var shortcuts = new[] { "overview", "sessions", "connection", "assistants", "diagnostics" };
        for (var index = 0; index < shortcuts.Length; index++)
        {
            var route = shortcuts[index];
            AddShortcut(VirtualKey.Number1 + index, () =>
            {
                if (!OnboardingNavigationGate.IsRouteAllowed(context.GateState, route)) { return; }
                ShowPage(route, show: false);
            });
        }
        AddShortcut(VirtualKey.I, () =>
        {
            if (ContentFrame.Content is ClientPage page && !page.DismissDetails()) { page.ReopenDetails(); }
        });
        AddShortcut(VirtualKey.R, () =>
        {
            if (ContentFrame.Content is ClientPage page) { page.Model.RefreshCommand.Execute(null); }
        });
        Root.KeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.Escape) { args.Handled = DismissPanel(); }
        };
    }

    private void AddShortcut(VirtualKey key, Action action)
    {
        var shortcut = new KeyboardAccelerator { Key = key, Modifiers = VirtualKeyModifiers.Control };
        shortcut.Invoked += (_, args) =>
        {
            if (PairOpen) { return; }
            args.Handled = true;
            action();
        };
        Root.KeyboardAccelerators.Add(shortcut);
    }

    private void NavigationInvoked(NavigationView sender, NavigationViewItemInvokedEventArgs args)
    {
        if (args.InvokedItemContainer == ServiceItem) { ShowPage("overview", show: false); }
    }

    private void OpenPair()
    {
        if (PairOpen || context.GateState != OnboardingGateState.Confirmed) { return; }
        pairing ??= new PairingPage();
        PairHost.Content = pairing;
        previousFocus = Root.XamlRoot is null ? null : FocusManager.GetFocusedElement(Root.XamlRoot) as Control;
        PairReturn.IsOpen = false;
        Navigation.IsEnabled = false;
        PairLayer.Visibility = Visibility.Visible;
        ClosePairButton.Focus(FocusState.Programmatic);
        UpdateActivity();
    }

    private void ClosePair()
    {
        if (!PairOpen) { return; }
        // The overlay never navigates through a Frame. Retire its pending maintenance
        // result just as ClientPage.OnNavigatedFrom does when leaving a full page.
        pairing?.Model.OnNavigatedFrom();
        PairLayer.Visibility = Visibility.Collapsed;
        Navigation.IsEnabled = true;
        UpdateActivity();
        if (previousFocus?.IsLoaded == true) { previousFocus.Focus(FocusState.Programmatic); }
        previousFocus = null;
    }

    private void ClosePairClicked(object sender, RoutedEventArgs args) => ClosePair();
    private void ReturnDismissed(InfoBar sender, InfoBarClosedEventArgs args) => returnTransport = null;
    private void ReturnToPair(object sender, RoutedEventArgs args)
    {
        // 仅保留通道选择，重新打开时由配对控制器重新预检，绝不复用二维码。
        if (returnTransport is not null) { pairing?.ViewModel.Session.SelectTransport(returnTransport); }
        ShowPage("pair", show: false);
    }

    private bool DismissPanel()
    {
        if (PairOpen) { ClosePair(); return true; }
        return ContentFrame.Content is ClientPage page && page.DismissDetails();
    }
}
