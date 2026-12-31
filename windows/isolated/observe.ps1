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
            if ($meta.Name -match [regex]::Escape([Environment]::MachineName) -or
                $meta.Name -match [regex]::Escape([Environment]::UserName) -or $meta.Name -match '([A-Z]:\\|\\\\|@|\b\d{1,3}(\.\d{1,3}){3}\b|[a-z0-9_-]{24,}|[a-z0-9_-]+://(?!github.com/gaixianggeng/mimi-remote)|[A-Z]:/|runneradmin|RUNNER-|[a-z]{2}\d+win|二维码)' -or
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
    if ($key -notin @('{ESC}','{TAB}','{PGDN}','{PGUP}','{HOME}','{END}','{DOWN}','{UP}','^1','^2','^3','^4','^5','^r','^i')) { throw 'Unsupported key' }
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

$client = Join-Path $env:RUNNER_TEMP 'test-app'
$exe = Join-Path $client 'MimiRemote.exe'
$cli = Join-Path $client 'agentd.exe'
$profileRoot = Join-Path $env:APPDATA 'mimi-remote'
$cfg = Join-Path $profileRoot 'config.json'
if (Test-Path $profileRoot) { throw 'Nonempty application state' }
if (Test-Path (Join-Path $env:LOCALAPPDATA 'Programs\Mimi Remote')) { throw 'Existing installation' }
if (Get-ScheduledTask -TaskName 'Mimi Remote agentd' -ErrorAction SilentlyContinue) { throw 'Existing task' }
if (Get-NetTCPConnection -State Listen -LocalPort 8787 -ErrorAction SilentlyContinue) { throw 'Existing service' }
function Start-Workspace {
    $app = Start-Process -FilePath $exe -PassThru
    $null = Get-ReviewWindow $app
    Start-Sleep -Seconds 10
    return $app
}
function Click-Workspace($app,[string]$name,[string]$tag) {
    $found = Wait-AppControl $app $name 20
    $pos = $found.Control.Current.BoundingRectangle
    Start-Sleep -Milliseconds 900
    if (!$pos.Equals($found.Control.Current.BoundingRectangle)) { $found = Wait-AppControl $app $name 6 }
    Invoke-AppControl $found
    Write-Host "Action $tag"
}
function Invoke-Navigation($app,[string]$key,[string]$label) {
    Send-ReviewKey $app $key
    Start-Sleep -Seconds 2
    Show-ReviewState $app $label
}
function New-ExampleProfile {
    if (Test-Path $cfg) { throw 'Nonempty profile' }
    $sample = Join-Path $env:RUNNER_TEMP 'example-code'
    New-Item -ItemType Directory -Path $sample -Force | Out-Null
    $null = & $cli setup --scan-root $sample --browse-root $sample --no-pair --json 2>$null
    if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $cfg)) { throw 'Local CLI setup failed' }
    $settings = @{
        onboarding = @{ workspace_confirmed = $true }
        auth = @{ token = 'synthetic-acceptance-only' }
        scan_roots = @($sample)
        browse_roots = @($sample)
        projects = @(@{ id = 'example'; name = 'Example'; path = $sample })
        codex = @{ enabled = $false }
        claude = @{ enabled = $false }
        deepseek = @{ enabled = $false }
        agy = @{ enabled = $false }
        tailcat = @{ enabled = $false }
        network = @{ allow_lan = $false }
    }
    [IO.File]::WriteAllText($cfg, ($settings | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
    $p = Start-Process -FilePath $cli -ArgumentList 'installer-maintenance workspace-confirmed' -Wait -PassThru -WindowStyle Hidden
    if ($p.ExitCode -ne 0) { throw 'Confirmed example not recognized' }
    Write-Host 'Confirmed example accepted by installed CLI contract'
}

Invoke-ReviewStep background {
    $app = Start-Process -FilePath $exe -ArgumentList '--background' -PassThru
    try {
        if (!$app.WaitForExit(15000)) { throw 'Standalone ZIP should not own the login tray' }
        Write-Host 'Background launch declined without installation'
    } finally { Close-DisposableApp $app }
}
Invoke-ReviewStep fresh {
    $app = Start-Workspace
    try {
        $null = Wait-AppControl $app '^重新检查$'
        Show-ReviewState $app 'new-profile'
        Invoke-Navigation $app '^2' 'locked-shortcut'
    } finally { Close-DisposableApp $app }
    if (Test-Path $cfg) { throw 'New profile should not write settings' }
}
New-ExampleProfile
$before = (Get-FileHash -LiteralPath $cfg).Hash
Invoke-ReviewStep home {
    $app = Start-Workspace
    try {
        Show-ReviewState $app 'overview'
        Click-Workspace $app '^配对设备$' pair
        Start-Sleep -Seconds 10
        Show-ReviewState $app 'pairing'
        Invoke-Navigation $app '{ESC}' 'pairing-exit'
        Click-Workspace $app '^配对设备$' reopen
        Start-Sleep -Seconds 8
        Show-ReviewState $app 'pairing-reopened'
        Click-Workspace $app '^打开连接详情$' connection
        Start-Sleep -Seconds 3
        Show-ReviewState $app 'connection-return'
        Click-Workspace $app '^返回配对$' return
        Start-Sleep -Seconds 6
        Show-ReviewState $app 'pairing-return'
        Click-Workspace $app '^关闭配对$' close
        Show-ReviewState $app 'pairing-closed'
    } finally { Close-DisposableApp $app }
}
Invoke-ReviewStep navigation {
    $app = Start-Workspace
    try {
        $null = Wait-AppControl $app '^配对设备$'
        Invoke-Navigation $app '^2' sessions
        Invoke-Navigation $app '^r' 'sessions-refresh'
        Invoke-Navigation $app '^3' connections
        Set-ReviewSize $app 760 570
        Show-ReviewState $app 'connection-compact'
        Try-ReviewButton $app lan '^同一局域网$'
        Show-ReviewState $app 'connection-inspector'
        Invoke-Navigation $app '{ESC}' 'inspector-exit'
        Invoke-Navigation $app '^4' assistants
        Try-ReviewButton $app codex '^Codex$'
        Show-ReviewState $app 'assistant-inspector'
        Invoke-Navigation $app '{ESC}' 'assistant-exit'
        Invoke-Navigation $app '^5' diagnostics
        Invoke-Navigation $app '^1' 'overview-again'
        Set-ReviewSize $app 980 665
        Try-ReviewButton $app settings '^设置$'
        Start-Sleep -Seconds 3
        Show-ReviewState $app settings
    } finally { Close-DisposableApp $app }
}

Invoke-ReviewStep offlinecli {
    $scratch = Join-Path $env:RUNNER_TEMP 'example handoff'
    New-Item -ItemType Directory -Path $scratch | Out-Null
    $tool = Join-Path $scratch 'codex.exe'
    $other = Join-Path $scratch 'claude.exe'
    # Only report version and help, never run a real AI command.
    Add-Type -OutputAssembly $tool -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
public class ExampleRuntime {
    public static int Main(string[] args) {
        string name = Path.GetFileNameWithoutExtension(Environment.GetCommandLineArgs()[0]);
        if (args.Length == 1 && args[0] == "--version") {
            Console.WriteLine(name == "codex" ? "codex-cli 0.162.0" : "2.1.109 (Claude Code)");
            return 0;
        }
        if (args.Length == 2 && args[0] == "app-server" && args[1] == "--help") {
            Console.WriteLine("--listen --ws-auth --ws-token-file");
            return 0;
        }
        return 2;
    }
}
'@
    Copy-Item -LiteralPath $tool -Destination $other
    $configuration = Join-Path $scratch 'handoff.json'
    $example = @{
        onboarding = @{ workspace_confirmed = $true }
        app_server = @{ transport = 'ws'; managed = $true }
        network = @{ allow_lan = $false }
        auth = @{ token = 'synthetic-acceptance-only' }
        scan_roots = @($scratch)
        browse_roots = @($scratch)
        codex = @{ enabled = $true; bin = $tool; env = @{ CODEX_HOME = $scratch; OTHER = 'example' } }
        claude = @{ enabled = $true; env = @{ CLAUDE_BRIDGE_CLAUDE_BIN = $other; CLAUDE_CONFIG_DIR = $scratch; OTHER = 'example' } }
    }
    Copy-Item -LiteralPath $cfg -Destination $configuration
    [IO.File]::WriteAllText($configuration, ($example | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
    foreach ($runtime in @('codex','claude')) {
        $parameters = @('handoff-command','--config',$configuration,'--runtime',$runtime,'--thread','example-id1','--cwd',$scratch)
        $expectedVerb = if ($runtime -eq 'codex') { 'resume' } else { '--resume' }
        $expectedKey = if ($runtime -eq 'codex') { 'CODEX_HOME' } else { 'CLAUDE_CONFIG_DIR' }
        $expectedExe = Join-Path $scratch ($runtime + '.exe')
        if ($runtime -eq 'codex') { $parameters += '--windows-local' }
        Write-Host "Testing CLI $runtime preparation"
        $reply = & $cli @parameters 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'Preparation failed' }
        $spec = $reply | ConvertFrom-Json
        if ($spec.argv.Count -ne 3 -or $spec.argv[0] -ne $expectedExe -or $spec.argv[1] -ne $expectedVerb -or
            $spec.argv[2] -ne 'example-id1' -or $spec.cwd -ne $scratch -or $spec.env.$expectedKey -ne $scratch -or
            @($spec.env.PSObject.Properties).Count -ne 1) { throw 'Incorrect preparation' }
        Write-Host "Confirmed Windows $runtime resume arguments and environment"
    }
    $example.onboarding.workspace_confirmed = $false
    [IO.File]::WriteAllText($configuration, ($example | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
    $p = Start-Process -FilePath $cli -ArgumentList ('handoff-command --config "' + $configuration + '" --runtime codex --thread example-id1 --cwd "' + $scratch + '" --windows-local') -Wait -PassThru -WindowStyle Hidden
    if (!$p.ExitCode) { throw 'Pending local workspace accepted' }
    Write-Host 'Unconfirmed local Codex workspace rejected'
}

if ($before -ne (Get-FileHash -LiteralPath $cfg).Hash) { throw 'Unexpected change to local profile' }
Write-Host 'Configuration is unchanged after navigation'
if ($failed -ne 0) { throw 'Incomplete review' }
