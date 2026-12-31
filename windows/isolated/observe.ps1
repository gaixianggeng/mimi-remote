$ErrorActionPreference = 'Stop'
if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or -not [Environment]::UserInteractive) { throw 'Disposable desktop only' }
Add-Type -AssemblyName System.Drawing, UIAutomationClient, UIAutomationTypes, WindowsBase, System.Windows.Forms
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TestDesktop {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr wnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr wnd,int x,int y,int w,int h,bool redraw);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags,uint x,uint y,uint data,UIntPtr extra);
    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(System.Drawing.Point target);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr win,out uint pid);
    public static int At(int x,int y) {
        uint id;
        GetWindowThreadProcessId(WindowFromPoint(new System.Drawing.Point(x,y)),out id);
        return (int)id;
    }
}
'@
[void][TestDesktop]::SetProcessDPIAware()
$views = Join-Path $env:RUNNER_TEMP 'qa-views'
New-Item -Path $views -ItemType Directory -Force | Out-Null
$desktop = [Windows.Automation.AutomationElement]::RootElement
$all = [Windows.Automation.Condition]::TrueCondition
$descendants = [Windows.Automation.TreeScope]::Descendants

function Get-AppWindows($app) {
    if ($app.HasExited) { throw "Application exited (code $($app.ExitCode))" }
    $top = [TestDesktop]::GetForegroundWindow()
    if ($top -ne [IntPtr]::Zero) {
        $focused = [Windows.Automation.AutomationElement]::FromHandle($top)
        if ($focused.Current.ProcessId -eq $app.Id -and !$focused.Current.IsOffscreen) { $focused }
    }
    $match = New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::ProcessIdProperty, [int]$app.Id)
    foreach ($item in $desktop.FindAll([Windows.Automation.TreeScope]::Children, $match)) {
        if ($item.Current.BoundingRectangle.Width -gt 150 -and !$item.Current.IsOffscreen) { $item }
    }
}

function Wait-AppControl($app, [string]$text, [int]$seconds = 45) {
    $limit = [datetime]::UtcNow.AddSeconds($seconds)
    do {
        foreach ($window in @(Get-AppWindows $app)) {
            try {
                $set = $window.FindAll($descendants, $all)
                foreach ($control in $set) {
                    if ($control.Current.Name -match $text -and !$control.Current.IsOffscreen -and $control.Current.IsEnabled) {
                        return [PSCustomObject]@{ Window=$window; Control=$control }
                    }
                }
            } catch [Windows.Automation.ElementNotAvailableException] {}
        }
        Start-Sleep -Milliseconds 400
    } while ([datetime]::UtcNow -lt $limit)
    $windows = @(Get-AppWindows $app)
    foreach ($window in $windows) {
        $set = $window.FindAll($descendants, $all)
        $known = @($set | ForEach-Object { $_.Current.Name } | Where-Object { $_ -match '^(重新检查|下载正式安装包|完成首次设置…|返回上一步|通过安装维护向导确认目录…|首次设置|设置|诊断|配对|Mimi Remote|下一步|确定|取消|No|Yes|OK)$' })
        Write-Host "Application controls: $($set.Count), safe labels: $($known -join ',')"
    }
    throw "The requested visible control did not appear in $seconds seconds ($($windows.Count) windows)"
}

function Invoke-AppControl($match) {
    if (!$match.Control.Current.IsEnabled -or $match.Control.Current.IsOffscreen) { throw 'Control not actionable' }
    $handle = [IntPtr]$match.Window.Current.NativeWindowHandle
    [void][TestDesktop]::SetForegroundWindow($handle)
    Start-Sleep -Milliseconds 350
    $r = $match.Control.Current.BoundingRectangle
    $x = [int]($r.X + $r.Width / 2)
    $y = [int]($r.Y + $r.Height / 2)
    if ($r.Width -le 0 -or $r.Height -le 0 -or [TestDesktop]::GetForegroundWindow() -ne $handle -or
        [TestDesktop]::At($x,$y) -ne $match.Window.Current.ProcessId) { throw 'Unexpected foreground window' }
    [Windows.Forms.Cursor]::Position = New-Object Drawing.Point($x,$y)
    Start-Sleep -Milliseconds 180
    if ([TestDesktop]::At($x,$y) -ne $match.Window.Current.ProcessId) { throw 'Window changed' }
    [TestDesktop]::mouse_event(2,0,0,0,[UIntPtr]::Zero)
    [TestDesktop]::mouse_event(4,0,0,0,[UIntPtr]::Zero)
    Write-Host "Clicked visible control ($x,$y)"
    Start-Sleep -Milliseconds 850
}
function Wait-ClientStable($app) {
    $end = [datetime]::UtcNow.AddSeconds(60)
    $ready = 0
    do {
        Start-Sleep -Seconds 1
        $bars = 0
        foreach ($view in @(Get-AppWindows $app)) {
            foreach ($entry in $view.FindAll($descendants,$all)) {
                if (!$entry.Current.IsOffscreen -and $entry.Current.ControlType -eq [Windows.Automation.ControlType]::ProgressBar) { $bars++ }
            }
        }
        if ($bars -eq 0) { $ready++ } else { $ready = 0 }
        if ($ready -ge 4) { Write-Host 'No visible progress indicators'; return }
    } while ([datetime]::UtcNow -lt $end)
    throw 'Progress did not settle'
}

function Save-WindowView($match, [string]$label) {
    $window = $match.Window
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    [void][TestDesktop]::SetForegroundWindow($handle)
    Start-Sleep -Milliseconds 600
    $area = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $rect = $window.Current.BoundingRectangle
    if ($rect.X -lt $area.Left -or $rect.Y -lt $area.Top -or $rect.Right -gt $area.Right -or $rect.Bottom -gt $area.Bottom) {
        [void][TestDesktop]::MoveWindow($handle,4,4,[Math]::Min([int]$rect.Width,$area.Width-8),[Math]::Min([int]$rect.Height,$area.Height-8),$true)
        Start-Sleep -Milliseconds 600
        $rect = $window.Current.BoundingRectangle
    }
    if ([TestDesktop]::GetForegroundWindow() -ne $handle) { throw 'Unexpected foreground window' }
    $bounds = [Drawing.Rectangle]::Intersect($area, (New-Object Drawing.Rectangle([int]$rect.X,[int]$rect.Y,[int]$rect.Width,[int]$rect.Height)))
    if ($bounds.Width -lt 100 -or $bounds.Height -lt 50) { throw 'Invalid view' }
    # UIA includes an invisible Win32 resize border. Omit non-application pixels.
    $bounds = New-Object Drawing.Rectangle(($bounds.X+8),$bounds.Y,($bounds.Width-16),($bounds.Height-9))
    $bmp = New-Object Drawing.Bitmap($bounds.Width,$bounds.Height)
    $g = [Drawing.Graphics]::FromImage($bmp)
    try {
        $g.CopyFromScreen($bounds.Location, [Drawing.Point]::Empty, $bounds.Size)
        if ([TestDesktop]::GetForegroundWindow() -ne $handle) { throw 'Window changed' }
        foreach ($entry in $window.FindAll($descendants,$all)) {
            $meta = $entry.Current
            $r = $meta.BoundingRectangle
            if ($meta.IsOffscreen -or $r.Width -le 0 -or $r.Height -le 0) { continue }
            if ($meta.Name -match '([A-Z]:\\|\\\\|@|\b\d{1,3}(\.\d{1,3}){3}\b|[a-z0-9_-]{24,}|[a-z0-9_-]+://(?!github.com/gaixianggeng/mimi-remote)|runneradmin|RUNNER-|[a-z]{2}\d+win|二维码)' -or
                $meta.ControlType -in @([Windows.Automation.ControlType]::Edit, [Windows.Automation.ControlType]::Document)) {
                $g.FillRectangle([Drawing.Brushes]::DimGray,[int]($r.Left-$bounds.Left-3),[int]($r.Top-$bounds.Top-3),[int]($r.Width+6),[int]($r.Height+6))
            }
        }
        $bmp.Save((Join-Path $views "$label.png"),[Drawing.Imaging.ImageFormat]::Png)
        Write-Host "Window captured: $label ($($bounds.Width) x $($bounds.Height))"
    } finally { $g.Dispose(); $bmp.Dispose() }
}

function Close-DisposableApp($app) {
    if (!$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(8000) }
}
$client = Join-Path $env:RUNNER_TEMP 'test-app'
$exe = Join-Path $client 'MimiRemote.exe'
$cli = Join-Path $client 'agentd.exe'
$trayExe = Join-Path $client 'mimi-remote-tray.exe'
$profileRoot = Join-Path $env:APPDATA 'mimi-remote'
$cfg = Join-Path $profileRoot 'config.json'
if ((Test-Path $profileRoot) -or (Test-Path (Join-Path $env:LOCALAPPDATA 'Programs\Mimi Remote'))) { throw 'Nonempty application state' }
function Initialize-PendingTest {
    if (Test-Path $cfg) { throw 'Existing application config' }
    $sample = Join-Path $env:RUNNER_TEMP 'example-code'
    New-Item -ItemType Directory -Path $sample -Force | Out-Null
    # The CLI creates a private config. Exercise its confirmed state before seeding pending setup.
    $receipt = & $cli setup --scan-root $sample --browse-root $sample --no-pair --json
    if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $cfg -PathType Leaf)) { throw 'Private setup failed' }
    $confirmed = Start-Process -FilePath $cli -ArgumentList 'installer-maintenance workspace-confirmed' -Wait -PassThru -WindowStyle Hidden
    if ($confirmed.ExitCode -ne 0) { throw 'Confirmed state was not detected' }
    Write-Host 'Confirmed workspace read back'
    # Keep that file and its access rules; only the sample document is changed.
    $settings = @{
        onboarding = @{ workspace_confirmed = $false }
        network = @{ allow_lan = $false }
        auth = @{ token = 'synthetic-test-value' }
        scan_roots = @($sample)
        browse_roots = @($sample)
    }
    [IO.File]::WriteAllText($cfg, ($settings | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($false)))
    $choice = & $cli installer-maintenance read-lan-choice
    if ($LASTEXITCODE -ne 0 -or $choice -ne 'false') { throw 'Private LAN preference readback failed' }
    $out = Start-Process -FilePath $cli -ArgumentList 'installer-maintenance workspace-confirmed' -Wait -PassThru -WindowStyle Hidden
    if ($out.ExitCode -eq 0) { throw 'Pending folder reported as ready' }
    Write-Host 'Configuration is pending and LAN remains off'
    $bad = Start-Process -FilePath $cli -ArgumentList 'installer-maintenance unexpected-mode' -Wait -PassThru -WindowStyle Hidden
    if ($bad.ExitCode -eq 0) { throw 'Unexpected mode accepted' }
    $modify = Start-Process -FilePath $cli -ArgumentList 'installer-maintenance modify' -Wait -PassThru -WindowStyle Hidden
    if ($modify.ExitCode -eq 0) { throw 'Unsigned maintenance was not declined' }
    Write-Host 'Unknown and untrusted requests declined'
}
$errors = 0
function Observe-MissingComponent {
    $moved = Join-Path $env:RUNNER_TEMP 'disabled-cli'
    Move-Item -LiteralPath $cli -Destination $moved
    try {
        $app = Start-Process -FilePath $exe -PassThru
        try {
            $missing = Wait-AppControl $app '^下载正式安装包$'
            Save-WindowView $missing 'missing-component'
            Invoke-AppControl (Wait-AppControl $app '^重新检查$')
            Start-Sleep -Seconds 2
            $null = Wait-AppControl $app '^下载正式安装包$'
            Write-Host 'Missing component recovery visible after recheck'
        } finally { Close-DisposableApp $app }
    } finally { Move-Item -LiteralPath $moved -Destination $cli }
}
function Observe-WinUI {
    $app = Start-Process -FilePath $exe -PassThru
    try {
        $null = Wait-AppControl $app '^通过安装维护向导确认目录'
        Wait-ClientStable $app
        $button = Wait-AppControl $app '^通过安装维护向导确认目录'
        Save-WindowView $button 'winui-pending'
        Invoke-AppControl $button
        Start-Sleep -Seconds 2
        $visible = @(Get-AppWindows $app)
        if ($visible.Count) { Save-WindowView ([PSCustomObject]@{Window=$visible[0]}) 'winui-response' }
        $download = Wait-AppControl $app '^下载正式安装包$' 12
        Save-WindowView $download 'winui-unsigned'
        Invoke-AppControl (Wait-AppControl $app '^重新检查$')
        Wait-ClientStable $app
        Invoke-AppControl (Wait-AppControl $app '^通过安装维护向导确认目录')
        $null = Wait-AppControl $app '^下载正式安装包$'
        Write-Host 'Unsigned WinUI recovery repeated'
    } finally { Close-DisposableApp $app }
}
function Observe-Tray {
    $app = Start-Process -FilePath $trayExe -ArgumentList '--show' -PassThru
    try {
        $button = Wait-AppControl $app '^完成首次设置'
        Save-WindowView $button 'tray-pending'
        Invoke-AppControl $button
        Start-Sleep -Seconds 1
        $visible = @(Get-AppWindows $app)
        if ($visible.Count) { Save-WindowView ([PSCustomObject]@{Window=$visible[0]}) 'tray-response' }
        $notice = Wait-AppControl $app '(官方下载页面|未签名|普通桌面用户|普通用户身份|开发构建|管理员身份)'
        Save-WindowView $notice 'tray-unsigned'
        $decline = Wait-AppControl $app '^(No|否|OK|确定)($|\()'
        Invoke-AppControl $decline
        $recovery = Wait-AppControl $app '^下载正式安装包'
        Save-WindowView $recovery 'tray-after-cancel'
        $blocked = @($recovery.Window.FindAll($descendants,$all) | Where-Object { $_.Current.Name -match '^(启动服务|重新启动|运行诊断|诊断并修复|刷新状态)$' -and !$_.Current.IsOffscreen })
        if ($blocked.Count -eq 0 -or @($blocked | Where-Object { $_.Current.IsEnabled }).Count -ne 0) { throw 'Runtime actions still enabled after rejection' }
        Write-Host "Returned to recovery with $($blocked.Count) disabled actions"
    } finally { Close-DisposableApp $app }
}
function Invoke-Inspection($title, [scriptblock]$body) {
    Write-Host "Exploring $title"
    try { & $body }
    catch {
        $script:errors++
        $message = $_.Exception.Message
        if ($message -notmatch '^(Application exited|The requested visible control|Window changed|Unexpected foreground|Invalid view)') { $message = $_.Exception.GetType().Name }
        Write-Host "Inspection failed at line $($_.InvocationInfo.ScriptLineNumber): $message"
    }
}
Invoke-Inspection missing { Observe-MissingComponent }
Initialize-PendingTest
$before = (Get-FileHash -LiteralPath $cfg).Hash
Invoke-Inspection pending { Observe-WinUI }
Invoke-Inspection tray { Observe-Tray }
if ($before -ne (Get-FileHash -LiteralPath $cfg).Hash) { throw 'Recovery changed pending configuration' }
if ($errors -ne 0) { throw 'Incomplete desktop inspection' }
Write-Host 'All observed paths preserved configuration'
