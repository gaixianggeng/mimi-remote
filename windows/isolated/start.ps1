$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:GITHUB_REPOSITORY -ne 'gaixianggeng/mimi-remote' -or $env:GITHUB_REF -notmatch '^refs/heads/codex/gh-979-windows-validation-[a-f0-9]{7}-[a-z0-9]+$' -or
    $env:GITHUB_EVENT_NAME -ne 'workflow_dispatch' -or -not [Environment]::UserInteractive) { throw 'Dedicated disposable Windows runner required' }
$output = Join-Path $env:RUNNER_TEMP 'offline'
$messages = Join-Path $output 'lifecycle-observations.txt'
if (Test-Path -LiteralPath $messages) { throw 'Expected a new acceptance run' }
$testing = Join-Path $PSScriptRoot 'lifecycle.ps1'
# Compare the current test desktop identity in memory, without printing it.
$env:MIMI_QA_EXPECTED_USER = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$env:MIMI_QA_EXPECTED_SESSION = [Diagnostics.Process]::GetCurrentProcess().SessionId
$desktop = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if ($desktop.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    # Inno Setup requires the current desktop user's standard context. No new accounts or policy changes.
    Write-Host 'Starting in Basic User mode for this run only'
    $runas = Join-Path $env:SystemRoot 'System32\runas.exe'
    if ($testing -match '[\s"]') { throw 'Unsupported script path' }
    # The trustlevel form of runas takes one complete command line and no user switch.
    $command = 'pwsh.exe -NoLogo -NoProfile -NonInteractive -File ' + $testing
    $notice = (& $runas '/trustlevel:0x20000' $command 2>&1 | Out-String)
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        $type = if ($notice -match 'USAGE|syntax|RUNAS \[') { 'usage' } elseif ($notice -match 'denied') { 'not authorized' } elseif ($notice -match 'cannot find') { 'unavailable' } else { 'launch failed' }
        $number = [regex]::Match($notice,'(?:^|\s)([0-9]{1,5}): ').Groups[1].Value
        throw "Standard desktop unavailable ($code, $type, $number)"
    }
} else {
    Write-Host 'Using existing non-elevated desktop'
    & $testing
}
$start = [DateTime]::UtcNow
$seen = 0
while (([DateTime]::UtcNow - $start).TotalMinutes -lt 19) {
    if (Test-Path -LiteralPath $messages -PathType Leaf) {
        $reports = @(Get-Content -LiteralPath $messages)
        for (; $seen -lt $reports.Count; $seen++) {
            $line = $reports[$seen]
            if ($line -notmatch '^[A-Za-z0-9_ ,;:()./-]{1,164}$') { throw 'Non-public observation excluded' }
            Write-Host "Lifecycle $line"
            if ($line -eq 'All acceptance stages complete' -or $line.StartsWith('Failed')) {
                $desktopFile = Join-Path $output 'desktop-visible.txt'
                if (Test-Path $desktopFile) {
                    foreach ($metric in (Get-Content -LiteralPath $desktopFile -Encoding utf8)) {
                        if ($metric -match '^(Observed focus |Visible controls |Send Enter to |Focus outside application)' -and $metric -match '^[\u4e00-\u9fffA-Za-z0-9_ ,;:()./=-]{1,810}$') { Write-Host $metric }
                    }
                }
                if ($line -eq 'All acceptance stages complete') { return }
            }
            if ($line.StartsWith('Failed')) { throw 'Incomplete lifecycle validation' }
        }
    } elseif (([DateTime]::UtcNow - $start).TotalSeconds -gt 55) { throw 'Non-elevated session unavailable on this runner' }
    Start-Sleep -Seconds 3
}
throw 'Installation acceptance did not finish in 19 minutes'
