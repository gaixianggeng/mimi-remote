param([int]$Installer)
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

$who = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($who)
if ($who.User.Value -ne $env:MIMI_QA_EXPECTED_USER -or $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Wrong context' }
$setup = Get-Process -Id $Installer
if ($setup.Path -ne (Join-Path $env:RUNNER_TEMP 'offline\Mimi-Remote-Setup-1.3.1-acceptance-unsigned.exe') -or $setup.SessionId -ne [Diagnostics.Process]::GetCurrentProcess().SessionId) { throw 'Unexpected installer' }
$end = [DateTime]::UtcNow.AddMinutes(4)
$clicks = 0
$progress = @{}
while (!$setup.HasExited -and [DateTime]::UtcNow -lt $end) {
    $children = @(Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $Installer" | Where-Object { $_.Name -like '*.tmp' -and $_.SessionId -eq $setup.SessionId } | Select-Object -ExpandProperty ProcessId)
    $pids = @($Installer) + $children
    $active = $null
    foreach ($proc in $pids) {
        $item = Get-Process -Id $proc -ErrorAction SilentlyContinue
        if (!$item -or $item.HasExited) { continue }
        foreach ($win in @(Get-AppWindows $item)) {
            if ($win.Current.ClassName -ne 'TWizardForm' -or $win.Current.Name -notmatch 'Mimi Remote') { continue }
            foreach ($e in $win.FindAll($descendants,$all)) {
                $properties = $e.Current
                if ($properties.IsOffscreen) { continue }
                $label = ($properties.Name -replace '&','').Trim()
                foreach ($word in @('Select Additional Tasks','Ready to Install','Select Destination Location','Installing','Preparing to Install','Completing the Mimi Remote Setup Wizard','Launch Mimi Remote','automatically close','restart the computer','confirm your workspace','restart is required','Mimi Remote is running')) {
                    if ($label -match [regex]::Escape($word) -and !$progress.ContainsKey($word)) { Write-Host "Observed setup $word"; $progress[$word]=$true }
                }
                if (!$properties.IsEnabled -or $properties.ControlType -ne [Windows.Automation.ControlType]::Button) { continue }
                if ($label -match '^(Next\s*>|Install|Finish)$') {
                    $active = [PSCustomObject]@{ Window=$win; Control=$e; Label=$label }
                    break
                }
            }
            if ($active) { break }
        }
        if ($active) { break }
    }
    if ($active) {
        $clicks++
        if ($clicks -gt 7 -or $progress['restart the computer'] -or $progress['restart is required'] -or $progress['confirm your workspace']) { throw 'Unexpected prompt' }
        if (($active.Label -eq 'Install') -and $progress['clicked-install']) { throw 'Repeated install confirmation' }
        if ($active.Label -eq 'Install') { $progress['clicked-install']=$true }
        $safe = $active.Label -replace '[^a-zA-Z]',''
        Write-Host "Observed setup action $safe"
        Invoke-AppControl $active
    }
    Start-Sleep -Milliseconds 750
}
if (!$setup.HasExited) { throw 'Setup did not finish' }
Write-Host 'Observed setup complete'
