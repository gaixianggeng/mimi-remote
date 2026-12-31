[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$InstallerPath, [switch]$RequireSignature, [string]$ExpectedVersion)
$ErrorActionPreference = 'Stop'
$installer = (Resolve-Path -LiteralPath $InstallerPath).Path
if ([IO.Path]::GetExtension($installer) -ne '.exe') { throw 'Installer must be a .exe file.' }
$metadataPath = "$installer.metadata.json"
if (-not (Test-Path -LiteralPath $metadataPath)) { throw "Missing metadata: $metadataPath" }
$metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json
if ($metadata.installer -ne [IO.Path]::GetFileName($installer)) { throw 'Metadata installer name does not match artifact.' }
if ($ExpectedVersion -and $metadata.version -ne $ExpectedVersion.TrimStart('v')) { throw "Metadata version $($metadata.version) does not match the expected release $ExpectedVersion." }
$binaries = @('agentd.exe', 'Mimi-Remote-Maintenance.exe', 'mimi-agent-host.exe', 'mimi-claude-adapter.exe', 'alleycat-claude-bridge.exe', 'mimi-tailcat-experiment.exe', 'app/MimiRemote.exe')
foreach ($binary in $binaries) {
    if ($metadata.binaries -notcontains $binary) { throw "Metadata does not declare embedded binary: $binary" }
}
# 安装包只发布由同一提交构建、版本一致的 agentd 与 Tailcat 辅助程序。
if ($metadata.tailcat_version -ne $metadata.version) { throw "Embedded Tailcat helper version '$($metadata.tailcat_version)' does not match installer version $($metadata.version)." }
if ($metadata.client_version -ne $metadata.version) { throw "Embedded WinUI client version '$($metadata.client_version)' does not match installer version $($metadata.version)." }
foreach ($icon in @('mimi-remote.ico', 'mimi-remote-tray-white.ico', 'mimi-remote-tray-black.ico')) {
    if ($metadata.assets -notcontains $icon) { throw "Metadata does not declare the Windows icon: $icon" }
}
if ($metadata.assets -notcontains 'THIRD_PARTY_NOTICES.md') { throw 'Metadata does not declare the bundled third-party notices.' }
if ($metadata.payload_sha256.'app/agentd.exe') { throw 'The installed client must share the root CLI.' }
if ($metadata.binaries -contains 'mimi-remote-tray.exe' -or $metadata.payload_sha256.'mimi-remote-tray.exe') { throw 'Windows installer must not ship the legacy tray.' }
$required = $binaries + @(
    'mimi-remote.ico', 'mimi-remote-tray-white.ico', 'mimi-remote-tray-black.ico', 'THIRD_PARTY_NOTICES.md', 'stop-desktop.ps1', 'app/mimi-remote.ico', 'app/MimiRemote.dll', 'app/MimiRemote.Core.dll',
    'app/MimiRemote.runtimeconfig.json', 'app/coreclr.dll', 'app/Microsoft.UI.Xaml.dll', 'app/MimiRemote.pri',
    'app/LICENSE', 'app/NOTICE.md', 'app/THIRD_PARTY_NOTICES.md', 'app/licenses.json'
)
foreach ($payload in $required) {
    $payloadHash = $metadata.payload_sha256.$payload
    if ($payloadHash -notmatch '^[0-9a-f]{64}$') { throw "Metadata is missing a valid payload SHA-256: $payload" }
}
foreach ($entry in $metadata.payload_sha256.PSObject.Properties) {
    if ($entry.Value -notmatch '^[0-9a-f]{64}$') { throw "Malformed payload SHA-256: $($entry.Name)" }
}
if ($metadata.rust_crt -ne 'static') { throw 'Metadata must declare a static Rust CRT.' }
if ($metadata.bun_version -notmatch '^\d+\.\d+\.\d+$') { throw 'Metadata must declare the Bun version the Claude adapter was built with.' }
$actualHash = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash.ToLowerInvariant()
if ($metadata.sha256 -ne $actualHash) { throw 'Installer SHA-256 does not match metadata.' }
$checksumPath = "$installer.sha256"
if (-not (Test-Path -LiteralPath $checksumPath)) { throw "Missing SHA-256 file: $checksumPath" }
$checksumLine = (Get-Content -LiteralPath $checksumPath -Raw).Trim()
if ($checksumLine -ne "$actualHash  $([IO.Path]::GetFileName($installer))") { throw 'SHA-256 sidecar does not match installer.' }
$signature = Get-AuthenticodeSignature -LiteralPath $installer
if ($metadata.signing -in @('unsigned-snapshot', 'unsigned-release')) {
    if ($signature.Status -ne 'NotSigned') { throw "Unsigned installer must report NotSigned, got $($signature.Status)." }
} elseif ($metadata.signing -eq 'authenticode-pfx') {
    if ($metadata.assets -notcontains 'maintenance-identity.p7m' -or $metadata.payload_sha256.'maintenance-identity.p7m' -notmatch '^[0-9a-f]{64}$') {
        throw 'Signed installer must contain the authenticated maintenance receipt.'
    }
    if ($signature.Status -ne 'Valid') { throw "Signed installer signature is not valid: $($signature.Status)." }
} else { throw "Unknown signing mode: $($metadata.signing)" }
if ($RequireSignature -and $signature.Status -ne 'Valid') { throw 'A valid Authenticode signature is required.' }
Write-Host "Installer validation passed: $installer ($($metadata.signing))"
