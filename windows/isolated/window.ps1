param([int]$ExpectedApp, [switch]$ReturnOnly, [switch]$AfterWizard)
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
$ErrorActionPreference = 'Stop'
if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or -not [Environment]::UserInteractive) { throw 'Disposable desktop only' }
Add-Type -AssemblyName System.Drawing, UIAutomationClient, UIAutomationTypes, WindowsBase, System.Windows.Forms
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TestDesktop {
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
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
$views = Join-Path $env:RUNNER_TEMP 'installed-review'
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
            if ($meta.Name -match [regex]::Escape([Environment]::MachineName) -or
                $meta.Name -match [regex]::Escape([Environment]::UserName) -or $meta.Name -match '([A-Z]:\\|\\\\|@|\b\d{1,3}(\.\d{1,3}){3}\b|[a-z0-9_-]{24,}|[a-z0-9_-]+://(?!github.com/gaixianggeng/mimi-remote)|[A-Z]:/|runneradmin|RUNNER-|[a-z]{2}\d+win|二维码|配对码|\b[0-9]{4,}\b|\b[0-9A-F]{8}-[0-9A-F]{4}-)' -or
                $meta.ControlType -in @([Windows.Automation.ControlType]::Image, [Windows.Automation.ControlType]::Edit, [Windows.Automation.ControlType]::Document)) {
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

function Get-ReviewWindow($app) {
    $deadline = [datetime]::UtcNow.AddSeconds(25)
    do {
        $windows = @(Get-AppWindows $app)
        $chosen = $null
        $best = 0
        foreach ($w in $windows) {
            try {
                $bounds = $w.Current.BoundingRectangle
                if ($bounds.Width -lt 150 -or $bounds.Height -lt 60 -or $w.Current.IsOffscreen) { continue }
                $items = $w.FindAll($descendants,$all)
                if (!$items.Count) { continue }
                $count = 0
                foreach ($el in $items) {
                    if ($el.Current.IsOffscreen) { continue }
                    if ($el.Current.Name -match '^(No|否|Cancel|取消)($|\()' -and $el.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and $w.Current.NativeWindowHandle -eq [TestDesktop]::GetForegroundWindow().ToInt32()) {
                        return $w
                    }
                    if ($el.Current.Name -match '^(设置|首次设置|连接|重新检查|连接手机|刷新状态|下载正式安装包…?|完成首次设置…|启动服务|配对设备…?)$') { $count++ }
                }
                if ($count -gt $best) { $chosen = $w; $best = $count }
            } catch [Windows.Automation.ElementNotAvailableException] {}
        }
        if ($chosen) { return $chosen }
        Start-Sleep -Milliseconds 500
    } while ([datetime]::UtcNow -lt $deadline)
    throw 'Application window unavailable'
}
function Save-ReviewView($app,[string]$label) {
    $current = Get-ReviewWindow $app
    Save-WindowView ([PSCustomObject]@{Window=$current}) $label
}
function Send-ReviewKey($app,[string]$key) {
    $window = Get-ReviewWindow $app
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    [void][TestDesktop]::SetForegroundWindow($handle)
    Start-Sleep -Milliseconds 300
    if ($window.Current.ProcessId -ne $app.Id -or [TestDesktop]::GetForegroundWindow() -ne $handle) {
        throw 'Unexpected foreground window'
    }
    if ($key -notin @('{ESC}','{TAB}','{ENTER}','{PGDN}','{PGUP}','{HOME}','{END}','{DOWN}','{UP}','^1','^2','^3','^4','^5','^r','^i')) { throw 'Unsupported key' }
    [Windows.Forms.SendKeys]::SendWait($key)
    Start-Sleep -Milliseconds 900
}
function Set-ReviewSize($app,[int]$width,[int]$height) {
    $current = Get-ReviewWindow $app
    $handle = [IntPtr]$current.Current.NativeWindowHandle
    if ($current.Current.ProcessId -ne $app.Id) { throw 'Unexpected window' }
    [void][TestDesktop]::MoveWindow($handle,12,12,$width,$height,$true)
    Start-Sleep -Milliseconds 1000
}
function Invoke-ReviewStep([string]$label,[scriptblock]$operation) {
    Write-Host "Review scenario $label"
    try { & $operation }
    catch {
        $script:failed++
        $reason = $_.Exception.Message
        if ($reason -notmatch '^(Application exited|The requested visible control|Window changed|Unexpected foreground|Invalid view|Progress did not settle)') { $reason = $_.Exception.GetType().Name }
        Write-Host "Review observation incomplete at line $($_.InvocationInfo.ScriptLineNumber): $reason"
    }
}
$failed = 0

function Find-ReviewControl($app,[string]$pattern,[switch]$InlineClose) {
    $window = Get-ReviewWindow $app
    $view = $window.Current.BoundingRectangle
    foreach ($element in $window.FindAll($descendants,$all)) {
        $info = $element.Current
        if ($info.Name -notmatch $pattern) { continue }
        $r = $info.BoundingRectangle
        if ($InlineClose -and ($r.Y -lt ($view.Y+132) -or $r.Width -gt 80 -or $info.ControlType -ne [Windows.Automation.ControlType]::Button)) { continue }
        if ($info.IsOffscreen -or $r.Width -le 0 -or $r.Height -le 0) { continue }
        return [PSCustomObject]@{Window=$window; Control=$element}
    }
}
function Show-ReviewState($app,[string]$label) {
    $window = Get-ReviewWindow $app
    $seen = @()
    foreach ($e in $window.FindAll($descendants,$all)) {
        $i = $e.Current
        if ($i.Name -match '^(概览|会话|刷新|AI 助手|同一局域网|配对设备|查看连接|打开连接详情|关闭配对|复制配对链接|返回配对|关闭详情|生成 / 刷新二维码|保存配置并启动服务|连接手机|同一局域网|连接|首次设置|完成首次设置…|下一步：选择代码目录|选择文件夹…|返回上一步|通过安装维护向导确认目录…|重新检查|下载正式安装包…?|配对设备…?|刷新状态|开启内置连接|允许局域网连接|应用连接方式|未找到核心代理（agentd.exe）|代码目录|已就绪|配对|启动服务|运行诊断|完成首次设置|取消|Cancel|打开首次设置|允许 Tailscale 连接|启用此连接方式|复制配对链接)$') {
            $seen += "$($i.Name)[enabled=$($i.IsEnabled),offscreen=$($i.IsOffscreen)]"
        }
    }
    Write-Host "View $label : $($seen -join ',')"
    Save-ReviewView $app $label
}
function Try-ReviewButton($app,[string]$tag,[string]$name,[switch]$InlineClose) {
    $m = Find-ReviewControl $app $name -InlineClose:$InlineClose
    if (!$m) { Write-Host "Action $tag unavailable"; return }
    if (!$m.Control.Current.IsEnabled) { Write-Host "Action $tag disabled"; return }
    Invoke-AppControl $m
    Write-Host "Action $tag clicked"
}
function Scroll-Review($app,[int]$percent) {
    $window = Get-ReviewWindow $app
    foreach ($e in $window.FindAll($descendants,$all)) {
        $control = $null
        if ($e.Current.IsOffscreen -or $e.Current.BoundingRectangle.Width -lt 350) { continue }
        if ($e.TryGetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern,[ref]$control) -and $control.Current.VerticallyScrollable) {
            $control.SetScrollPercent(-1,$percent)
            Start-Sleep -Milliseconds 800
            Write-Host "Scrolled to $percent percent"
            return
        }
    }
    Write-Host 'No scrollable panel'
}


function Write-DesktopObservation([string]$message) {
    if ($message -match '^(Observed focus |Visible controls |Send Enter to |Focus outside application)' -and $message -match '^[\u4e00-\u9fffA-Za-z0-9_ ,;:()./=-]{1,810}$') {
        $target = Join-Path $env:RUNNER_TEMP 'offline\desktop-visible.txt'
        [IO.File]::AppendAllText($target,($message + [Environment]::NewLine),(New-Object Text.UTF8Encoding($false)))
    }
}
function Read-Focus($app) {
    $info = [Windows.Automation.AutomationElement]::FocusedElement.Current
    if ($info.ProcessId -ne $app.Id) { Write-Host 'Focus outside application'; return }
    $name = 'other'
    if ($info.Name -match '^(概览|会话|连接|AI 助手|诊断|设置|刷新|查看会话|配对设备|关闭配对|返回配对|打开连接详情|刷新状态|查看连接|返回|Back|Navigation|Mimi Remote|最近会话|所有项目|全部渠道|取消|关闭|展开导航|管理助手)$') { $name = $info.Name }
    Write-DesktopObservation "Observed focus $name kind=$($info.ControlType.ProgrammaticName)"
}
function Check-Page($app,[string]$label,[switch]$ControlsOnly) {
    Start-Sleep -Milliseconds 1250
    $view = Get-ReviewWindow $app
    $box = $view.Current.BoundingRectangle
    $dpi = [TestDesktop]::GetDpiForWindow([IntPtr]$view.Current.NativeWindowHandle)
    Write-Host "Review stage $label, window $($box.Width) x $($box.Height), DPI $dpi"
    Read-Focus $app
    $data = @()
    $hits = 0
    foreach ($e in $view.FindAll($descendants,$all)) {
        $i = $e.Current
        if ($i.IsOffscreen -or $i.BoundingRectangle.Width -le 0) { continue }
        if ($i.ControlType -eq [Windows.Automation.ControlType]::Edit) { $hits++ }
        if ($i.Name -match '^(概览|会话|连接|查看会话|最近会话|连接方式|已就绪|同一局域网|Tailscale|内置连接|刷新|AI 助手|诊断|设置|刷新状态|新建|新建会话|创建会话|查看连接|已启用|等待电脑服务|打开连接详情|关闭配对|配对设备|返回配对|复制配对链接|选择|公共网络已阻止|暂不可用|后台服务|未启用|启动服务|全部渠道|所有项目|取消|Example|示例项目|工作区|项目|返回|设置工作区|选择项目|配置目录|代码目录|无法读取电脑状态|刷新诊断|连接手机|没有会话|暂无会话|未找到会话|尚无会话|管理助手|生成 / 刷新二维码|复制配对链接)$') {
            $data += ("{0}={1}" -f $i.Name,$i.IsEnabled)
        }
    }
    Write-DesktopObservation "Visible controls $label ($hits edit boxes) $($data -join ',')"
    if (!$ControlsOnly) {
        foreach ($e in $view.FindAll($descendants,$all)) {
            if (!$e.Current.IsOffscreen -and $e.Current.Name -match '(关闭配对|打开连接详情|复制配对链接|配对码|二维码|配对链接)') {
                Write-Host 'Pairing panel capture skipped'
                return
            }
        }
        Save-ReviewView $app $label
    }
}
function Try-Step($app,[string]$tag,[string]$expr) {
    $m = Find-ReviewControl $app $expr
    if (!$m) { Write-Host "Action $tag unavailable"; return $false }
    if (!$m.Control.Current.IsEnabled) { Write-Host "Action $tag disabled"; return $false }
    Invoke-AppControl $m
    Write-Host "Action $tag clicked"
    return $true
}
function Read-ExtraControls($app,[string]$tag) {
    $observed = @()
    foreach ($window in @(Get-AppWindows $app)) {
        foreach ($a in $window.FindAll($descendants,$all)) {
            $info = $a.Current
            if ($info.IsOffscreen -or $info.BoundingRectangle.Width -le 0) { continue }
            if ($info.Name -match '^(Example|所有项目|会话所属项目|全部渠道|会话渠道|工作目录|只读设置模式|打开首次设置|代码目录与浏览范围（可选）|管理助手|启动服务|停止服务|重新启动|电脑服务选项|刷新|同一局域网|检查更新|暂不可用|运行诊断|查看诊断与恢复|修复|重试|工作区|打开连接详情|返回配对|关闭配对|配对设备)$') {
                $observed += "$($info.Name)=$($info.IsEnabled)"
            }
        }
    }
    $unique = @($observed | Sort-Object -Unique)
    Write-DesktopObservation "Visible controls $tag $($unique -join ',')"
}
function Check-ExpandedReview($app,[string]$prefix) {
    Send-ReviewKey $app '^5'
    Start-Sleep -Seconds 5
    Check-Page $app "$prefix-diagnostics"
    Read-ExtraControls $app diagnostics
    Send-ReviewKey $app '^1'
    Start-Sleep -Seconds 3
    if (Try-Step $app options '^电脑服务选项$') {
        Read-ExtraControls $app service-menu
        Check-Page $app "$prefix-service-menu"
        Send-ReviewKey $app '{ESC}'
    }
    Send-ReviewKey $app '^2'
    Start-Sleep -Seconds 3
    $null = Try-Step $app refresh '^刷新$'
    Start-Sleep -Seconds 5
    Check-Page $app "$prefix-after-refresh"
    if (Try-Step $app projects '^(会话所属项目|所有项目)$') {
        Read-ExtraControls $app project-menu
        Check-Page $app "$prefix-projects"
        Send-ReviewKey $app '{ESC}'
    }
    if (Try-Step $app settings '^设置$') {
        Start-Sleep -Seconds 4
        Check-Page $app "$prefix-settings"
        Read-ExtraControls $app settings
    }
    Send-ReviewKey $app '^3'
    Start-Sleep -Seconds 3
    if (Try-Step $app pair '^配对设备$') {
        Start-Sleep -Seconds 6
        if (Try-Step $app details '^打开连接详情$') {
            Start-Sleep -Seconds 3
            Check-Page $app "$prefix-details" -ControlsOnly
            if (Try-Step $app return '^返回配对$') {
                Start-Sleep -Seconds 4
                Check-Page $app "$prefix-return" -ControlsOnly
            }
        }
        Send-ReviewKey $app '{ESC}'
        Check-Page $app "$prefix-close-pair" -ControlsOnly
    }
    Set-ReviewSize $app 800 600
    Send-ReviewKey $app '^3'
    Start-Sleep -Seconds 4
    if (Try-Step $app dismiss '^关闭详情$') { Start-Sleep -Seconds 2 }
    Scroll-Review $app 100
    Start-Sleep -Seconds 2
    if (Find-ReviewControl $app '^同一局域网$') { Write-Host 'Action LAN visible without enabling' }
    else { Write-Host 'Action LAN not visible' }
    Read-ExtraControls $app bottom
    Check-Page $app "$prefix-scroll"
    Send-ReviewKey $app '^2'
    Check-Page $app "$prefix-before-close"
}

function Do-Review($app,[string]$prefix) {
    Start-Sleep -Seconds 6
    Check-Page $app "$prefix-start"
    if (Try-Step $app workspace '^(工作区|Example|示例项目)$') {
        Check-Page $app "$prefix-workspace"
        Send-ReviewKey $app '{ESC}'
    }
    if (!(Try-Step $app list '^(查看会话|会话)$')) { Send-ReviewKey $app '^2' }
    Check-Page $app "$prefix-list"
    if (Try-Step $app new '^(新建会话|创建会话|新建)$') {
        Check-Page $app "$prefix-new"
        if (!(Try-Step $app cancel '^取消$')) { Send-ReviewKey $app '{ESC}' }
    }
    if (Try-Step $app projects '^所有项目$') {
        Check-Page $app "$prefix-projects"
        Send-ReviewKey $app '{ESC}'
    }
    if (!(Try-Step $app home '^概览$')) { Send-ReviewKey $app '^1' }
    Check-Page $app "$prefix-back"
    if (!(Try-Step $app network '^(连接|查看连接)$')) { Send-ReviewKey $app '^3' }
    Start-Sleep -Seconds 4
    Check-Page $app "$prefix-connection"
    if (Try-Step $app pair '^配对设备$') {
        Start-Sleep -Seconds 8
        Check-Page $app "$prefix-pair" -ControlsOnly
        Send-ReviewKey $app '{ESC}'
        Check-Page $app "$prefix-exit" -ControlsOnly
    }
    Set-ReviewSize $app 800 600
    foreach ($step in @(@('^1','home'),@('^2','list'),@('^3','network'),@('^1','back'))) {
        Send-ReviewKey $app $step[0]
        Check-Page $app "$prefix-narrow-$($step[1])"
    }
    for ($i = 0; $i -lt 12; $i++) {
        Send-ReviewKey $app '{TAB}'
        Read-Focus $app
        $at = [Windows.Automation.AutomationElement]::FocusedElement.Current
        if ($at.ProcessId -eq $app.Id -and $at.Name -match '^(查看连接|查看会话|会话|概览|连接|刷新|刷新状态|AI 助手|诊断|管理助手|设置)$' -and $at.IsEnabled) {
            Write-DesktopObservation "Send Enter to $($at.Name)"
            Send-ReviewKey $app '{ENTER}'
            Check-Page $app "$prefix-key"
            break
        }
    }
    Send-ReviewKey $app '^2'
    Check-Page $app "$prefix-before-close"
}

$who = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($who)
if ($who.User.Value -ne $env:MIMI_QA_EXPECTED_USER -or $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Wrong context'
}
$app = Get-Process -Id $ExpectedApp
if ($app.Path -ne (Join-Path $env:LOCALAPPDATA 'Programs\Mimi Remote\app\MimiRemote.exe') -or
    $app.SessionId -ne [Diagnostics.Process]::GetCurrentProcess().SessionId) { throw 'Wrong application' }
if ($AfterWizard) {
    $null = Wait-AppControl $app '^关闭配对$' 35
    Start-Sleep -Seconds 3
    Check-Page $app 'wizard-pair' -ControlsOnly
    Write-Host 'Action postinstall pairing opened'
    Send-ReviewKey $app '{ESC}'
    Check-Page $app 'wizard-return'
} elseif ($ReturnOnly) { Check-Page $app 'app-reopened' }
else {
    Invoke-ReviewStep standard { Do-Review $app 'app' }
    Invoke-ReviewStep navigation { Set-ReviewSize $app 976 672; Check-ExpandedReview $app 'review' }
    if ($failed -gt 0) { throw 'Incomplete independent observations' }
}
Write-Host 'Review scenario complete'
