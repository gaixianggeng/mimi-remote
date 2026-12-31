$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:GITHUB_REPOSITORY -ne 'gaixianggeng/mimi-remote' -or $env:GITHUB_REF -notmatch '^refs/heads/codex/gh-979-windows-validation-[a-f0-9]{7}-[a-z0-9]+$' -or
    $env:GITHUB_EVENT_NAME -ne 'workflow_dispatch' -or -not [Environment]::UserInteractive) { throw 'Dedicated disposable Windows runner required' }
$messages = Join-Path $env:RUNNER_TEMP 'offline/lifecycle-observations.txt'
function Report([string]$line) {
    if ($line -notmatch '^[A-Za-z0-9_ ,;:()./-]{1,164}$') { throw 'Unsafe observation' }
    Add-Content -LiteralPath $messages -Value $line -Encoding ascii
}
try {
Report 'Checking desktop'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$desktopPrincipal = [Security.Principal.WindowsPrincipal]::new($identity)
if ($desktopPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or
    $env:MIMI_QA_EXPECTED_USER -ne $identity.User.Value -or
    $env:MIMI_QA_EXPECTED_SESSION -ne [Diagnostics.Process]::GetCurrentProcess().SessionId) {
    Report 'Failed: an unelevated user session is required'
    return
}
$taskName = 'Mimi Remote agentd'
$install = Join-Path $env:LOCALAPPDATA 'Programs/Mimi Remote'
$configDir = Join-Path $env:APPDATA 'mimi-remote'
$out = Join-Path $env:RUNNER_TEMP 'offline'
$oldName = 'Mimi-Remote-Setup-1.3.0-unsigned.exe'
$old = Join-Path $out $oldName
$new = Join-Path $out 'Mimi-Remote-Setup-1.3.1-acceptance-unsigned.exe'
$exe = Join-Path $install 'agentd.exe'
$native = Join-Path $install 'app/MimiRemote.exe'
$legacy = Join-Path $install 'mimi-remote-tray.exe'
$startupLink = Join-Path ([Environment]::GetFolderPath('Startup')) 'Mimi Remote.lnk'
$menuLink = Join-Path ([Environment]::GetFolderPath('Programs')) 'Mimi Remote/Mimi Remote.lnk'
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$desktopKey = 'HKCU:\Software\Mimi Remote'
$trayMutexName = 'Local\MimiRemoteTray-7D413E71-19C5-4F02-8AFC-437E1B8019FD'
$pidPath = Join-Path $env:LOCALAPPDATA 'Mimi Remote/agentd.pid'
if (Test-Path -LiteralPath $install) { throw 'Existing installed app found' }
if (Test-Path -LiteralPath $configDir) { throw 'Existing user configuration found' }
if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) { throw 'Existing app task found' }
if (Get-NetTCPConnection -LocalPort 8787 -State Listen -ErrorAction SilentlyContinue) { throw 'Test port is occupied' }
if (Test-Path -LiteralPath $startupLink) { throw 'Existing startup entry found' }
$session = [Diagnostics.Process]::GetCurrentProcess().SessionId
if ($session -eq 0) { throw 'Tray acceptance requires an interactive desktop session.' }

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class DesktopProbe {
    private delegate bool Visit(IntPtr hwnd, IntPtr state);
    [DllImport("user32.dll")] private static extern bool EnumWindows(Visit callback, IntPtr state);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint process);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int size);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string className, string title);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hwnd, uint message, UIntPtr wParam, IntPtr lParam);
    public static IntPtr MainWindow(uint expectedProcess) {
        IntPtr result = IntPtr.Zero;
        EnumWindows((hwnd, _) => {
            GetWindowThreadProcessId(hwnd, out uint process);
            if (process != expectedProcess) return true;
            var title = new StringBuilder(256);
            GetWindowText(hwnd, title, title.Capacity);
            if (title.ToString() != "Mimi Remote") return true;
            result = hwnd;
            return false;
        }, IntPtr.Zero);
        return result;
    }
}
'@

function Await([string]$Description, [scriptblock]$Condition) {
    $deadline = [DateTime]::UtcNow.AddSeconds(52)
    do {
        $result = & $Condition
        if ($result) { return $result }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Timed out waiting for $Description."
}
if ([DesktopProbe]::FindWindow('Shell_TrayWnd', $null) -eq [IntPtr]::Zero) {
    Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -WindowStyle Hidden
}
Await 'Explorer notification area in the runner session' { [DesktopProbe]::FindWindow('Shell_TrayWnd', $null) -ne [IntPtr]::Zero } | Out-Null


Report 'Standard desktop ready, same user and logon session'
Report "Windows version $([Environment]::OSVersion.Version.ToString())"
if ((Test-Path $menuLink) -or (Test-Path $desktopKey) -or (Test-Path (Join-Path $env:APPDATA 'codex-ipad-agent'))) {
    throw 'Nonempty profile'
}
$release = 'https://github.com/gaixianggeng/mimi-remote/releases/download/v1.3.0'
$digest = '09223d9b69504c313a11919f23a81fd4108d65075b6fb0a74ae3315e0b8e0b5c'
$sidecar = 'cbddc2ce33dacab4babea8509e51975072c17c6c2c565bf6cc865edebc569e2b'
Invoke-WebRequest -Uri "$release/$oldName" -OutFile $old -TimeoutSec 90 -MaximumRetryCount 2
Invoke-WebRequest -Uri "$release/$oldName.sha256" -OutFile "$old.sha256" -TimeoutSec 45 -MaximumRetryCount 2
if ((Get-FileHash -LiteralPath $old).Hash -ne $digest -or (Get-FileHash -LiteralPath "$old.sha256").Hash -ne $sidecar -or
    (Get-Content -LiteralPath "$old.sha256" -Raw).Trim() -ne "$digest  $oldName") { throw 'Unverified release' }
Report 'Official 1.3.0 installer checksum verified'
$BaselineOnly = $true
$wizard = Join-Path $PSScriptRoot 'wizard.ps1'
$reader = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$prms = @('-NoLogo','-NoProfile','-NonInteractive','-File',$wizard)
if ($BaselineOnly) { $prms += '-BaselineOnly' }
$points = & $reader @prms 2>$null
$completed = $LASTEXITCODE -eq 0
foreach ($item in $points) {
    if ($item -match '^(Observed setup |Clicked visible control )' -and $item -match '^[A-Za-z0-9_ ,;:()./-]{1,130}$') { Report "Wizard $item" }
}
if (!$completed -or $points -notcontains 'Observed setup baseline ready before Install') { throw 'Concluded visual observation without reaching Install' }
Report 'All acceptance stages complete'
} catch {
    $category = $_.Exception.GetType().Name
    $message = $_.Exception.Message
    foreach ($kind in @('denied','not found','access','unavailable','not recognized','missing','Invalid','Verify','Task','Service','cannot find','timeout','timed out','network','request','HRESULT','supplied','Mismatch','not running','configuration','forbidden','Unverified release','Existing','workspace','listener','profile','executable','Identity','Shortcut','hash','Confirm','user session','working directory','assertion','PID','refused')) {
        if ($message -match [regex]::Escape($kind)) { Report "Observed category $kind" }
    }
    Report "Error class $($_.CategoryInfo.Category)"
    $statusCode = $_.Exception.Response.StatusCode
    if ($statusCode -and [int]$statusCode -ge 400) { Report "HTTP status $([int]$statusCode)" }
    $where = $_.InvocationInfo.ScriptLineNumber
    $stack = [regex]::Matches($_.ScriptStackTrace, 'line ([0-9]+)') | ForEach-Object { $_.Groups[1].Value }
    Report "Failed at line $where ($category) calls $($stack -join ',')"
}
