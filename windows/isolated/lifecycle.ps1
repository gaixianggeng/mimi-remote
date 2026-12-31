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
if ((Get-FileHash -LiteralPath $new).Hash -ne (Get-Content -LiteralPath "$new.sha256" -Raw).Trim().Split(' ')[0]) { throw 'Candidate mismatch' }
Report 'Official 1.3.0 and candidate checksums verified'
$project = Join-Path $out 'example project'
New-Item -ItemType Directory -Path $project | Out-Null
$fixtureExe = Join-Path $out 'fixture-agentd.exe'
$cfg = Join-Path $configDir 'config.json'
$identityPath = Join-Path $configDir 'installation-id'
$null = & $fixtureExe setup --scan-root $project --browse-root $project --no-pair --json 2>$null
if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $cfg -PathType Leaf)) { throw 'Synthetic setup failed' }
$example = @{
    listen = '127.0.0.1:8787'
    onboarding = @{ workspace_confirmed = $true }
    network = @{ allow_lan = $false }
    auth = @{ token = 'synthetic-acceptance-only' }
    runtime = @{ type = 'codex_app_server' }
    codex = @{ enabled = $false }
    claude = @{ enabled = $false }
    agy = @{ enabled = $false }
    deepseek = @{ enabled = $false }
    tailcat = @{ enabled = $false; mode = 'managed' }
    scan_roots = @($project)
    browse_roots = @($project)
    projects = @(@{ id = 'example'; name = 'Example'; path = $project })
}
[IO.File]::WriteAllText($cfg, ($example | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
$tailcat = Join-Path $configDir 'tailcat'
$seed = Join-Path $env:RUNNER_TEMP 'synthetic-profile.exe'
$checkpoint = Start-Process -FilePath $seed -WindowStyle Hidden -Wait -PassThru
if ($checkpoint.ExitCode -notin @(0,17)) { Report "Test fixture exit $($checkpoint.ExitCode)"; throw 'Fixture validation failed' }
if ($checkpoint.ExitCode -eq 17) { Report 'Rejected plain control file, product-created test files accepted' }
else { Report 'Plain control file and product-created test files accepted' }
$saved = @{}
foreach ($leaf in @('host.address','host.private.json','managed-policy.json','clients.json')) {
    $sentinel = Join-Path $tailcat $leaf
    if (!(Test-Path $sentinel -PathType Leaf)) { throw 'Missing test file' }
    $saved[$leaf] = (Get-FileHash -LiteralPath $sentinel).Hash
}
Report 'Synthetic profile created, one example project, LAN off, offline peers'
function Report-ErrorCodes([string]$line) {
    foreach ($item in @('config_missing','config_invalid','config_recovery_required','config_permissions_unsafe','config_concurrent_change','service_not_registered','service_port_in_use','workspace_not_found','workspace_unreadable','service_start_timeout','service_start_failed','service_version_mismatch','approval_required','service_unavailable','service_not_running','service_unreachable','invalid_request','missing_dependency','launcher','lan_firewall_blocked','workspace_unconfirmed','agentd_not_found','config_requires_newer_version','service_daemon')) {
        if ($line -match [regex]::Escape($item)) { Report "Observed status category $item" }
    }
}
function Invoke-Installer([string]$Path, [string]$Stage, [switch]$Uninstall) {
    Report "Begin $Stage"
    $logPath = Join-Path $out (($Stage -replace ' ', '-') + '.log')
    $arguments = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG="' + $logPath + '"'
    if (-not $Uninstall) { $arguments += ' /SP- /MERGETASKS=!lanfirewall' }
    $process = Start-Process -FilePath $Path -ArgumentList $arguments -WindowStyle Hidden -PassThru
    try {
        if (!$process.WaitForExit(150000)) { throw 'Setup timed out' }
        if ($process.ExitCode -ne 0) {
            $value = $process.ExitCode
            Report "Installer exit $value"
            if (Test-Path -LiteralPath $logPath) {
                $parts = Get-Content -LiteralPath $logPath -Raw
                foreach ($marker in @('access denied','access is denied','Operation canceled','cannot find','script error','exception','Unable to stop','failed','Installer bootstrap','scheduled task','LAN disabled','service_not_registered','config_invalid','config_insecure','config_recovery_required','config_missing','config_permissions_unsafe','config_concurrent_change','service_port_in_use','service_start_timeout','service_start_failed','workspace_not_found','lan_firewall_blocked','service_not_ready','workspace_unreadable','launcher','requires elevation','core service','Unable to register','setup initialization','not supported','restart required')) {
                    if ($parts -match [regex]::Escape($marker)) { Report "Diagnostic category $marker" }
                }
            }
            $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            if ($task) { Report "Current-user task state $($task.State) level $($task.Principal.RunLevel)" }
            if ((Test-Path $exe -PathType Leaf) -and !$Uninstall) {
                $diagnosis = & $exe status --json --runtime 2>$null
                $answer = $LASTEXITCODE
                Report "Status CLI exit $answer"
                Report-ErrorCodes ($diagnosis -join ' ')
            }
            throw 'Setup failed'
        }
        Report "$Stage installer returned success"
    } finally { $process.Dispose() }
}
function Assert-Profile {
    $cfgNow = Get-Content -LiteralPath $cfg -Raw | ConvertFrom-Json
    if ($cfgNow.auth.token -cne $example.auth.token -or $cfgNow.network.allow_lan -or $cfgNow.listen -ne $example.listen -or
        $cfgNow.scan_roots -notcontains $project -or $cfgNow.browse_roots -notcontains $project -or $cfgNow.projects.id -notcontains 'example') {
        throw 'Test configuration changed unexpectedly'
    }
    foreach ($entry in $saved.GetEnumerator()) {
        if ((Get-FileHash -LiteralPath (Join-Path $tailcat $entry.Key)).Hash -ne $entry.Value) { throw 'Fixture changed' }
    }
    if ((Get-FileHash -LiteralPath $identityPath).Hash -ne $identityHash) { throw 'Identity changed' }
    Report 'Access settings, project, installation ID and Tailcat sentinels intact'
}
function Assert-Install([string]$Stage,[string]$Version) {
    $task = Get-ScheduledTask -TaskName $taskName
    $expected = Join-Path $install 'mimi-agent-host.exe'
    $account = [string]$task.Principal.UserId
    $registered = if ($account -match '^S-1-') { $account } else {
        ([Security.Principal.NTAccount]$account).Translate([Security.Principal.SecurityIdentifier]).Value
    }
    if ($registered -ne $identity.User.Value -or @($task.Actions).Count -ne 1 -or $task.Actions[0].Execute -ne $expected -or
        $task.Principal.RunLevel -ne 'Limited' -or $task.Principal.LogonType -ne 'Interactive') { throw 'Unexpected task' }
    Report "$Stage user-level login task verified"
    $state = & $exe status --json 2>$null | ConvertFrom-Json
    $statusExit = $LASTEXITCODE
    Report "Probe exit $statusExit, service $([bool]$state.service_ok), process $([bool]$state.process_ok), confirmed $([bool]$state.workspace_confirmed), version $($state.version -eq $Version), server $($state.server_version -eq $Version)"
    if ($statusExit -ne 0 -or -not $state.service_ok -or -not $state.process_ok -or !$state.workspace_confirmed -or
        $state.version -ne $Version -or $state.server_version -ne $Version) { throw 'Health did not match' }
    $agentPid = [int](Get-Content -LiteralPath $pidPath -Raw).Trim()
    $agent = Get-CimInstance Win32_Process -Filter "ProcessId = $agentPid"
    $parent = Get-CimInstance Win32_Process -Filter "ProcessId = $($agent.ParentProcessId)"
    if ($agent.ExecutablePath -ne $exe -or $parent.ExecutablePath -ne $expected) { throw 'Unexpected installed service tree' }
    $listen = @(Get-NetTCPConnection -LocalPort 8787 -State Listen)
    if ($listen.Count -ne 1 -or $listen[0].LocalAddress -ne '127.0.0.1') { throw 'Unexpected listener' }
    Report "$Stage health passed, current-user task, host process and loopback only"
    Assert-Profile
}
function Assert-Shortcut([string]$Link, [string]$Image, [string]$Arguments) {
    if (-not (Test-Path -LiteralPath $Link -PathType Leaf)) { throw 'The expected shell shortcut does not exist.' }
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($Link)
    if ($shortcut.TargetPath -ne $Image -or $shortcut.Arguments.Trim() -ne $Arguments -or
        $shortcut.WorkingDirectory.TrimEnd('\') -ne (Split-Path -Parent $Image)) {
        throw "Wrong target, arguments or working directory for $([IO.Path]::GetFileName($Link))."
    }
}

function Get-DesktopIds([string]$Image) {
    $name = [IO.Path]::GetFileName($Image)
    Get-CimInstance Win32_Process -Filter "Name = '$name'" |
        Where-Object { $_.ExecutablePath -eq $Image -and $_.SessionId -eq $session } |
        Select-Object -ExpandProperty ProcessId
}

function Assert-DesktopIdle([string]$Image) {
    Await "installed desktop process $([IO.Path]::GetFileName($Image)) to exit" { @(Get-DesktopIds $Image).Count -eq 0 } | Out-Null
}

function Start-LegacyTray {
    Assert-Shortcut $startupLink $legacy ''
    Assert-Shortcut $menuLink $legacy '--show'
    Start-Process -FilePath $menuLink
    $legacyId = Await 'legacy tray to start from the login shortcut' { Get-DesktopIds $legacy }
    Start-Sleep -Seconds 1
    if (@(Get-DesktopIds $legacy).Count -ne 1 -or -not (Get-Process -Id $legacyId -ErrorAction SilentlyContinue)) {
        throw 'Exactly one initialized legacy tray must remain running.'
    }
    Start-Process -FilePath $startupLink
    Start-Sleep -Seconds 3
    if (@(Get-DesktopIds $legacy).Count -ne 1 -or -not (Get-Process -Id $legacyId -ErrorAction SilentlyContinue)) {
        throw 'A second legacy tray started.'
    }
    Assert-DesktopIdle $native
    Report 'Legacy login and Start menu shortcuts restored. Legacy tray initialized.'
}

function Assert-NativePayload {
    if ((Test-Path -LiteralPath $legacy) -or (Get-ItemProperty -LiteralPath $runKey -Name MimiRemoteNative -ErrorAction SilentlyContinue)) {
        throw 'The upgrade retained a legacy tray image or obsolete preview Run entry.'
    }
    $metadata = Get-Content -LiteralPath "$new.metadata.json" -Raw | ConvertFrom-Json -AsHashtable
    if ($metadata.signing -ne 'unsigned-release' -or (Get-Item -LiteralPath $native).VersionInfo.ProductVersion -ne $metadata.version) {
        throw 'The installed desktop version is inconsistent with the release metadata.'
    }
    if ((Test-Path (Join-Path $install 'app/agentd.exe')) -or !($metadata.payload_sha256.Count -gt 100)) { throw 'Unexpected client payload' }
    foreach ($entry in $metadata.payload_sha256.GetEnumerator()) {
        if ($entry.Key -match '(^[\\/]|:|(^|[\\/])\.\.([\\/]|$))') { throw 'Unexpected manifest path' }
        $file = Join-Path $install $entry.Key
        if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $entry.Value) { throw "Installed payload differs: $($entry.Key)" }
    }
    Report "Installed payload matches all $($metadata.payload_sha256.Count) manifest hashes."
}

function Await-NativeWindow([uint32]$ProcessId, [bool]$Visible) {
    Await "WinUI window visibility $Visible" {
        $handle = [DesktopProbe]::MainWindow($ProcessId)
        if ($handle -ne [IntPtr]::Zero -and [DesktopProbe]::IsWindowVisible($handle) -eq $Visible) { $handle }
    }
}

function Invoke-ObservedDesktop([int]$AppNumber,[switch]$ReturnOnly,[switch]$AfterWizard) {
    $read = Join-Path $PSScriptRoot 'window.ps1'
    $reader = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $options = @('-NoLogo','-NoProfile','-NonInteractive','-File',$read,'-ExpectedApp',$AppNumber)
    if ($ReturnOnly) { $options += '-ReturnOnly' }
    if ($AfterWizard) { $options += '-AfterWizard' }
    $notes = & $reader @options 2>$null
    $ok = $LASTEXITCODE -eq 0
    $done = $false
    foreach ($item in $notes) {
        if ($item -eq 'Review scenario complete') { $done = $true }
        if ($item -match '^(Review stage |Clicked visible control |Window captured: |Action |Review scenario complete|Pairing panel capture skipped|Scrolled to |Review observation incomplete)' -and $item -match '^[A-Za-z0-9_ ,;:()./-]{1,135}$') { Report "UI $item" }
        if ($item -match '^(Observed focus |Visible controls |Send Enter to |Focus outside application)' -and $item -match '^[\u4e00-\u9fffA-Za-z0-9_ ,;:()./=-]{1,810}$') { Add-Content (Join-Path $out 'desktop-visible.txt') -Value $item -Encoding utf8 }
    }
    if (!$ok -or !$done) { Report 'Independent UI observation incomplete'; throw 'Desktop incomplete' }
}

function Assert-NativeTray([switch]$Walk) {
    Assert-Shortcut $startupLink $native '--background'
    Assert-Shortcut $menuLink $native ''
    Start-Process -FilePath $startupLink
    $processId = Await 'WinUI to start from its login shortcut' { Get-DesktopIds $native }
    $null = Await-NativeWindow $processId $false
    Start-Sleep -Seconds 1
    $null = Await-NativeWindow $processId $false
    $trayMutex = [Threading.Mutex]::OpenExisting($trayMutexName)
    $trayMutex.Dispose()
    Assert-DesktopIdle $legacy
    Report 'WinUI login shortcut initialized the tray with a hidden main window.'

    Start-Process -FilePath $menuLink
    $window = Await-NativeWindow $processId $true
    Await 'only the original WinUI instance after Start menu activation' { @(Get-DesktopIds $native).Count -eq 1 } | Out-Null
    Start-Process -FilePath $startupLink
    Start-Sleep -Seconds 2
    $null = Await-NativeWindow $processId $true
    Await 'only the original WinUI instance after repeated login activation' { @(Get-DesktopIds $native).Count -eq 1 } | Out-Null
    if ($Walk) {
        $json = & $exe status --json --runtime 2>$null
        $observedExit = $LASTEXITCODE
        if ($observedExit -eq 0) {
            $obs = $json | ConvertFrom-Json
            Report "Desktop runtime status exit 0 service $([bool]$obs.service_ok) process $([bool]$obs.process_ok) workspace $([bool]$obs.workspace_confirmed)"
        } else {
            Report "Desktop runtime status exit $observedExit"
            Report-ErrorCodes ($json -join ' ')
        }
        Invoke-ObservedDesktop $processId
    }
    if (-not [DesktopProbe]::PostMessage($window, 0x0010, [UIntPtr]::Zero, [IntPtr]::Zero)) { throw 'Could not close the WinUI window.' }
    $null = Await-NativeWindow $processId $false
    Start-Process -FilePath $menuLink
    $null = Await-NativeWindow $processId $true
    if ($Walk) { Invoke-ObservedDesktop $processId -ReturnOnly }
    Report 'Start menu reactivated the same WinUI instance. Closing hid it to the tray, and repeated login activation kept one instance.'
}

Invoke-Installer $old 'Install baseline'
$identityHash = (Get-FileHash -LiteralPath $identityPath).Hash
Assert-Install 'Install baseline' '1.3.0'
Start-LegacyTray
Invoke-Installer $new 'Upgrade to WinUI'
Assert-Install 'Upgrade to WinUI' '1.3.1-acceptance'
Assert-DesktopIdle $legacy
Assert-NativePayload
Assert-NativeTray -Walk
Assert-Install 'Before rollback' '1.3.1-acceptance'
Invoke-Installer $old 'Roll back with client running'
Assert-Install 'Rolled back' '1.3.0'
Assert-DesktopIdle $native
Start-LegacyTray
if (Test-Path -LiteralPath $native) {
    $stale = Start-Process -FilePath $native -PassThru
    try { if (-not $stale.WaitForExit(10000)) { throw 'Residual WinUI can still start after rollback.' } }
    finally { $stale.Dispose() }
    Report 'Old version active, residual WinUI declined activation'
}
Invoke-Installer $new 'Upgrade again'
Assert-Install 'Upgrade again' '1.3.1-acceptance'
Assert-DesktopIdle $legacy
Assert-NativePayload
Assert-NativeTray
# Model an existing opt-out only in this newly created, synthetic user profile.
if (!(Test-Path -LiteralPath $desktopKey)) { New-Item -Path $desktopKey | Out-Null }
New-ItemProperty -LiteralPath $desktopKey -Name DesktopStartupDisabled -Value 1 -PropertyType DWord -Force | Out-Null
Invoke-Installer $new 'Repair with startup disabled'
Assert-Install 'Repair with startup disabled' '1.3.1-acceptance'
Assert-DesktopIdle $native
Assert-Shortcut $menuLink $native ''
if (Test-Path -LiteralPath $startupLink) { throw 'Repair re-enabled the opted-out login shortcut.' }
Start-Process -FilePath $menuLink
$processId = Await 'WinUI to start manually with login disabled' { Get-DesktopIds $native }
$null = Await-NativeWindow $processId $true
Report 'Repair kept login disabled and the Start menu entry works'
$uninstaller = @(Get-ChildItem -LiteralPath $install -Filter 'unins*.exe')
if ($uninstaller.Count -ne 1) { throw 'Unexpected uninstaller count' }
Invoke-Installer $uninstaller[0].FullName 'Uninstall candidate' -Uninstall
$null = Await 'uninstall to finish' { !(Test-Path -LiteralPath $exe) }
if ((Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) -or
    (Test-Path -LiteralPath (Join-Path $install 'mimi-agent-host.exe')) -or
    (Test-Path -LiteralPath $native) -or (Test-Path -LiteralPath $legacy) -or
    (Test-Path -LiteralPath $menuLink) -or (Test-Path -LiteralPath $startupLink) -or
    (Get-NetTCPConnection -LocalPort 8787 -State Listen -ErrorAction SilentlyContinue)) {
    throw 'Uninstall left a task, binary, shortcut or listener'
}
Assert-Profile
foreach ($program in @($native,$legacy,$exe,(Join-Path $install 'mimi-agent-host.exe'),(Join-Path $install 'mimi-tailcat-experiment.exe'))) {
    Assert-DesktopIdle $program
}
Report 'Uninstall removed binaries, tasks, shortcuts, processes and listener'
Report 'Begin independent wizard check'
Invoke-Installer $old 'Prepare wizard baseline'
Assert-Install 'Prepare wizard baseline' '1.3.0'
Start-LegacyTray
$wizard = Join-Path $PSScriptRoot 'wizard.ps1'
$reader = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$gui = Start-Process -FilePath $new -ArgumentList '/SP- /NORESTART /MERGETASKS=!lanfirewall,!confirmworkspace' -PassThru
$points = & $reader -NoLogo -NoProfile -NonInteractive -File $wizard -Installer $gui.Id 2>$null
$completed = $LASTEXITCODE -eq 0
foreach ($item in $points) {
    if ($item -match '^(Observed setup |Clicked visible control )' -and $item -match '^[A-Za-z0-9_ ,;:()./-]{1,130}$') { Report "Wizard $item" }
}
if (!$completed -or !$gui.HasExited -or $gui.ExitCode -ne 0 -or $points -notcontains 'Observed setup complete') { throw 'Wizard incomplete' }
Assert-Install 'After wizard' '1.3.1-acceptance'
Assert-DesktopIdle $legacy
Assert-NativePayload
$launched = Await 'post-install app visible' { Get-DesktopIds $native }
$null = Await-NativeWindow $launched $true
if (@(Get-DesktopIds $native).Count -ne 1) { throw 'Extra desktop processes' }
Report 'Post-install app opened and stayed unique'
Invoke-ObservedDesktop $launched -AfterWizard
Assert-Shortcut $menuLink $native ''
$unins = @(Get-ChildItem -LiteralPath $install -Filter 'unins*.exe')
if ($unins.Count -ne 1) { throw 'Unexpected removal count' }
Invoke-Installer $unins[0].FullName 'Remove wizard install' -Uninstall
Assert-DesktopIdle $native
Assert-Profile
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
