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

function Confirm-WizardForeground($win) {
    $handle = [IntPtr]$win.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero -or $win.Current.ClassName -ne 'TWizardForm') { return $false }
    if ([TestDesktop]::GetForegroundWindow() -ne $handle) {
        [void][TestDesktop]::SetForegroundWindow($handle)
        Start-Sleep -Milliseconds 350
    }
    return [TestDesktop]::GetForegroundWindow() -eq $handle
}
function Trace-Buttons($win,[int]$number) {
    if (!(Confirm-WizardForeground $win)) { return }
    $r = $win.Current.BoundingRectangle
    $w = [Math]::Min([int]$r.Width-36,410)
    $x = [int]$r.Right-$w-15
    $y = [int]$r.Bottom-53
    if ($w -lt 150 -or $y -lt 0 -or $x -lt 0 -or [TestDesktop]::At($x,$y) -ne $win.Current.ProcessId -or
        [TestDesktop]::At(($x+$w-1),($y+37)) -ne $win.Current.ProcessId) { return }
    $views = Join-Path $env:RUNNER_TEMP 'installed-review'
    New-Item -ItemType Directory -Path $views -Force | Out-Null
    $bmp = New-Object Drawing.Bitmap($w,38)
    $g = [Drawing.Graphics]::FromImage($bmp)
    try {
        $g.CopyFromScreen((New-Object Drawing.Point($x,$y)), [Drawing.Point]::Empty, $bmp.Size)
        if ([TestDesktop]::GetForegroundWindow() -ne [IntPtr]$win.Current.NativeWindowHandle) { return }
        $bmp.Save((Join-Path $views "wizard-actions-$number.png"),[Drawing.Imaging.ImageFormat]::Png)
    } finally { $g.Dispose(); $bmp.Dispose() }
}
$end = [DateTime]::UtcNow.AddMinutes(4)
$clicks = 0
$progress = @{}
$lastStep = ''
while (!$setup.HasExited -and [DateTime]::UtcNow -lt $end) {
    $children = @(Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $Installer" | Where-Object { $_.Name -like '*.tmp' -and $_.SessionId -eq $setup.SessionId } | Select-Object -ExpandProperty ProcessId)
    $pids = @($Installer) + $children
    $pressed = $false
    foreach ($proc in $pids) {
        $item = Get-Process -Id $proc -ErrorAction SilentlyContinue
        if (!$item -or $item.HasExited) { continue }
        foreach ($win in @(Get-AppWindows $item)) {
            if ($win.Current.ClassName -ne 'TWizardForm' -or $win.Current.Name -notmatch 'Mimi Remote' -or !$win.Current.IsEnabled) { continue }
            if (!(Confirm-WizardForeground $win)) { continue }
            $active = $null
            $step = ''
            $heading = ''
            $forbidden = $false
            $busy = $false
            $available = @()
            $r = $win.Current.BoundingRectangle
            foreach ($e in $win.FindAll($descendants,$all)) {
                $properties = $e.Current
                if ($properties.IsOffscreen) { continue }
                $label = ($properties.Name -replace '&','').Trim()
                if ($label -match '^(Select Additional Tasks|Ready to Install|Welcome to the Mimi Remote Setup Wizard|Select Destination Location|Completing the Mimi Remote Setup Wizard|Installing|Preparing to Install|Select Start Menu Folder|Setup has finished installing Mimi Remote.*)$') {
                    $heading = $Matches[1] -replace 'Setup has finished installing Mimi Remote.*','Setup Complete'
                    if ($heading -in @('Installing','Preparing to Install')) { $busy = $true }
                }
                if ($label -match 'restart (?:the|your) computer|restart is required|^Confirm your workspace$|must be closed manually|^Yes, restart|^Yes, reboot') { $forbidden = $true }
                if ($label -match '^(Launch Mimi Remote|Automatically close the applications|Do not close the applications|Back|Cancel|Browse|Next|Install|Finish)') {
                    $known = $Matches[1] -replace '[^a-zA-Z ]',''
                    if ($known -ne 'Install' -or $label -eq 'Install') { $available += $known }
                }
                if (!$properties.IsEnabled -or $properties.BoundingRectangle.Width -lt 12) { continue }
                if ($label -match '^(Next|Install|Finish)(?:\s*[>\u00bb\u203a\u2192])?$') {
                    $name = $Matches[1]
                    if ($properties.BoundingRectangle.Top -gt $r.Bottom-95) {
                        $active = [PSCustomObject]@{ Window=$win; Control=$e; Label=$name }
                    }
                }
            }
            if ($forbidden) { Write-Host 'Observed setup unexpected confirmation'; throw 'Unexpected confirmation' }
            if ($busy -and !$active) { if (!$progress['busy']) { Write-Host 'Observed setup installation in progress'; $progress['busy']=$true }; continue }
            if ($active) { $step = $active.Label }
            elseif ($heading -in @('Select Additional Tasks','Select Destination Location','Select Start Menu Folder','Welcome to the Mimi Remote Setup Wizard')) { $step = 'Next' }
            elseif ($heading -eq 'Ready to Install') { $step = 'Install' }
            elseif ($heading -in @('Completing the Mimi Remote Setup Wizard','Setup Complete')) { $step = 'Finish' }
            $state = "$heading $step".Trim()
            if (!$progress.ContainsKey($state)) {
                $progress[$state]=$true
                $listed = (($available | Sort-Object -Unique) -join ',')
                Write-Host "Observed setup page $heading"
                Write-Host "Observed setup visible $listed"
                try { Trace-Buttons $win $clicks } catch { Write-Host 'Observed setup buttons not captured' }
            }
            if (!$step -or $state -eq $lastStep -or $lastStep -match 'Finish$') { continue }
            if ($step -eq 'Install' -and $progress['clicked-install']) { continue }
            if ($step -eq 'Finish' -and !$progress['clicked-install'] -and !$progress['busy']) { throw 'No installation step' }
            if ($clicks -ge 7) { throw 'Too many wizard steps' }
            Start-Sleep -Milliseconds 620
            if (!(Confirm-WizardForeground $win)) { continue }
            if ($active) {
                Write-Host "Observed setup click $step"
                Invoke-AppControl $active
            } else {
                if ([TestDesktop]::GetForegroundWindow() -ne [IntPtr]$win.Current.NativeWindowHandle) { throw 'Wrong window' }
                Write-Host "Observed setup Enter $step"
                [Windows.Forms.SendKeys]::SendWait('{ENTER}')
                Start-Sleep -Milliseconds 900
            }
            if ($step -eq 'Install') { $progress['clicked-install']=$true }
            $lastStep = $state
            $clicks++
            $pressed = $true
            break
        }
        if ($pressed) { break }
    }
    Start-Sleep -Milliseconds 660
}
if (!$setup.HasExited -or $clicks -lt 2 -or $lastStep -notmatch 'Finish$') { throw 'Setup did not finish' }
Write-Host 'Observed setup complete'
