$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:GITHUB_REPOSITORY -ne 'gaixianggeng/mimi-remote' -or $env:GITHUB_REF -notmatch '^refs/heads/codex/gh-979-windows-validation-[a-f0-9]{7}-[a-z0-9]+$' -or
    $env:GITHUB_EVENT_NAME -ne 'workflow_dispatch' -or -not [Environment]::UserInteractive) { throw 'Dedicated disposable Windows runner required' }
$path = Join-Path $env:RUNNER_TEMP 'offline'
New-Item -Path $path -ItemType Directory -Force | Out-Null
$stamp = Join-Path $path 'desktop-ready.txt'
if (Test-Path $stamp) { throw 'Existing file' }
$machine = Join-Path $env:SystemRoot 'System32\runas.exe'
$help = (& $machine '/?' 2>&1 | Out-String)
$levels = (& $machine '/showtrustlevels' 2>&1 | Out-String)
Write-Host "Basic User available: $($levels -match '(?i)0x0*20000\b')"
Write-Host "Basic User usage line: $(($help -split '\r?\n' | Where-Object { $_ -match '^ *RUNAS .*trustlevel' } | ForEach-Object { $_ -replace '[^A-Za-z/\[\] <>:|]','' }) -join ' ')"
$inspection = Join-Path $PSScriptRoot 'verify-user.ps1'
if ($inspection -match '[\s"]') { throw 'Unsupported script path' }
$cmd = 'pwsh.exe -NoLogo -NoProfile -NonInteractive -File ' + $inspection
$response = (& $machine '/trustlevel:0x20000' $cmd 2>&1 | Out-String)
$result = $LASTEXITCODE
if ($result -ne 0) {
    $type = if ($response -match 'USAGE|syntax|RUNAS \[') { 'usage' } elseif ($response -match 'denied') { 'not authorized' } elseif ($response -match 'cannot find') { 'unavailable' } else { 'launch failed' }
    $num = [regex]::Match($response,'(?:^|\s)([0-9]{1,5}): ').Groups[1].Value
    throw "Standard desktop unavailable ($result, $type, $num)"
}
for ($i=0;$i -lt 45 -and !(Test-Path $stamp);$i++) { Start-Sleep -Seconds 1 }
if (!(Test-Path $stamp -PathType Leaf)) { throw 'Standard desktop not observed' }
$ready = Get-Content -LiteralPath $stamp -Raw | ConvertFrom-Json
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
Write-Host "Desktop checks: same user=$($me -eq $ready.Account), interactive=$([bool]$ready.UI), elevated=$([bool]$ready.Admin)"
if ($ready.Admin -or !$ready.UI -or $me -ne $ready.Account) { throw 'Standard desktop unavailable' }
Write-Host 'Standard user confirmed'
