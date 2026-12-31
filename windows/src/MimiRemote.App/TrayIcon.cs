using CommunityToolkit.Mvvm.Input;
using H.NotifyIcon;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.Win32;

namespace MimiRemote.App;

/// <summary>Explorer recovery and a themed WinUI menu, including while the main window is hidden.</summary>
internal sealed class TrayIcon : IDisposable
{
    private readonly TaskbarIcon icon;
    private readonly DispatcherTimer themeTimer = new() { Interval = TimeSpan.FromSeconds(2) };
    private bool lightTaskbar;
    private bool disposed;

    internal TrayIcon(Action show, Action pair, Action quit)
    {
        lightTaskbar = TaskbarUsesLightTheme();
        var menu = new MenuFlyout();
        menu.Items.Add(new MenuFlyoutItem { Text = "打开 Mimi Remote", Command = new RelayCommand(show) });
        menu.Items.Add(new MenuFlyoutItem { Text = "配对设备…", Command = new RelayCommand(pair) });
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(new MenuFlyoutItem { Text = "退出客户端（服务继续运行）", Command = new RelayCommand(quit) });
        icon = new TaskbarIcon
        {
            ToolTipText = "Mimi Remote",
            IconSource = LoadIconSource(lightTaskbar),
            LeftClickCommand = new RelayCommand(show),
            ContextFlyout = menu,
            ContextMenuMode = ContextMenuMode.SecondWindow,
        };
        icon.ForceCreate(enablesEfficiencyMode: false);
        if (!icon.IsCreated) { icon.Dispose(); throw new InvalidOperationException("无法创建托盘图标，请保持窗口打开。"); }
        // Windows 10 WinUI 3 does not reliably raise UISettings.ColorValuesChanged; poll the taskbar mode cheaply.
        themeTimer.Tick += (_, _) => RefreshIcon();
        themeTimer.Start();
    }

    /// <summary>Windows has no system template tint for notification icons, so select the monochrome variant.</summary>
    private static bool TaskbarUsesLightTheme()
    {
        using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
        return key?.GetValue("SystemUsesLightTheme") is int value && value != 0;
    }

    private static BitmapImage LoadIconSource(bool lightTaskbar)
    {
        var fileName = lightTaskbar ? "mimi-remote-tray-black.ico" : "mimi-remote-tray-white.ico";
        return new BitmapImage(new Uri(Path.Combine(AppContext.BaseDirectory, fileName)));
    }

    private void RefreshIcon()
    {
        if (disposed)
        {
            return;
        }
        var light = TaskbarUsesLightTheme();
        if (light == lightTaskbar)
        {
            return;
        }
        lightTaskbar = light;
        icon.IconSource = LoadIconSource(light);
    }

    public void Dispose()
    {
        if (disposed)
        {
            return;
        }
        disposed = true;
        themeTimer.Stop();
        icon.Dispose();
    }
}
