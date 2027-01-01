using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Navigation;
using MimiRemote.App.ViewModels;

namespace MimiRemote.App;

public abstract class ClientPage : Page
{
    public static InfoBarSeverity NoticeSeverity(bool failed) => failed ? InfoBarSeverity.Error : InfoBarSeverity.Informational;
    public abstract ClientPageViewModel Model { get; }
    private Grid? browser;
    private Border? inspector;
    private Button? close;
    private Control? previous;
    private string? lastKey;
    private Button[] modules = [];
    public void ReopenDetails()
    {
        if (lastKey is not null) { ShowDetails(lastKey); }
    }
    protected void InitializeBrowser(Grid layout, Border panel, Button closeButton, params Button[] buttons)
    {
        modules = buttons;
        browser = layout;
        inspector = panel;
        close = closeButton;
        close.Click += (_, _) => DismissDetails();
        browser.SizeChanged += (_, _) => LayoutBrowser();
    }

    // 宽窗口保留列表，窄窗口原位切换，返回时保留滚动位置和筛选条件。
    private void LayoutBrowser()
    {
        if (browser is null || inspector is null) { return; }
        var compact = browser.ActualWidth < 680;
        var open = inspector.Visibility == Visibility.Visible;
        browser.Children[0].Visibility = compact && open ? Visibility.Collapsed : Visibility.Visible;
        Grid.SetColumn(inspector, compact ? 0 : 1);
        inspector.Width = compact ? double.NaN : Math.Clamp(browser.ActualWidth * 0.42, 298, 390);
        inspector.Margin = new Thickness(compact ? 0 : 14, 0, 0, 0);
    }

    protected void RevealDetails(string key)
    {
        if (inspector is null) { return; }
        lastKey = key;
        foreach (var button in modules)
        {
            if (button.Tag is string id && id == key)
            {
                button.BorderBrush = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["AccentFillColorDefaultBrush"];
            }
            else { button.ClearValue(Control.BorderBrushProperty); }
        }
        if (XamlRoot is not null && FocusManager.GetFocusedElement(XamlRoot) is Control focused && focused != close) { previous = focused; }
        inspector.Visibility = Visibility.Visible;
        LayoutBrowser();
        close?.Focus(FocusState.Programmatic);
    }

    public virtual bool DismissDetails()
    {
        if (inspector is null || inspector.Visibility != Visibility.Visible) { return false; }
        foreach (var button in modules) { button.ClearValue(Control.BorderBrushProperty); }
        inspector.Visibility = Visibility.Collapsed;
        LayoutBrowser();
        if (previous?.IsLoaded == true && IsLoaded) { previous.Focus(FocusState.Programmatic); }
        previous = null;
        return true;
    }
    public virtual void ShowDetails(string key) { }
    protected ClientPage() { NavigationCacheMode = NavigationCacheMode.Required; }
    protected override void OnNavigatedFrom(NavigationEventArgs e)
    {
        Model.OnNavigatedFrom();
        _ = Model.SetActiveAsync(false);
        base.OnNavigatedFrom(e);
    }
}
