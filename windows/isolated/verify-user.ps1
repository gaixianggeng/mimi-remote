$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:GITHUB_REPOSITORY -ne 'gaixianggeng/mimi-remote' -or $env:GITHUB_REF -notmatch '^refs/heads/codex/gh-979-windows-validation-[a-f0-9]{7}-[a-z0-9]+$' -or
    $env:GITHUB_EVENT_NAME -ne 'workflow_dispatch' -or -not [Environment]::UserInteractive) { throw 'Dedicated disposable Windows runner required' }
$who = [Security.Principal.WindowsIdentity]::GetCurrent()
$me = [Security.Principal.WindowsPrincipal]::new($who)
$flags = [PSCustomObject]@{ Same = (($env:MIMI_QA_EXPECTED_USER -eq $who.User.Value) -and ($env:MIMI_QA_EXPECTED_SESSION -eq [Diagnostics.Process]::GetCurrentProcess().SessionId)); UI = [Environment]::UserInteractive; Admin = $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
$flags | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $env:RUNNER_TEMP 'desktop-probe/desktop-ready.txt') -Encoding ascii
