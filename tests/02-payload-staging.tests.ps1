# Local harness for the payload-staging rules and the winget settings block.
# Windows-only cmdlets are out of scope; these are the pure parts that can be checked here.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force

$preset = Read-Preset -Path (Join-Path $repo 'presets/pro.yaml')
$provision = $preset['provision']
$offlineRules = @($provision['offline'])
Write-Host "offline entries: $($offlineRules.Count)"

foreach ($rule in $offlineRules) {
    if (-not (Test-Key -Object $rule -Key 'name')) { throw 'offline entry without name' }
    $name = [string]$rule['name']
    $url = if (Test-Key -Object $rule -Key 'url') { [string]$rule['url'] } else { '' }
    $fileName = if (Test-Key -Object $rule -Key 'file') { [string]$rule['file'] } else { Split-Path -Leaf ([System.Uri]$url).AbsolutePath }
    $args = @(if (Test-Key -Object $rule -Key 'args') { $rule['args'] } else { @() })
    $sha = if (Test-Key -Object $rule -Key 'sha256') { [string]$rule['sha256'] } else { '' }
    $isInstaller = -not ((Test-Key -Object $rule -Key 'run') -and $rule['run'] -eq $false)
    Write-Host ("  {0,-14} file={1,-28} pinned={2,-5} run={3,-5} args={4}" -f $name, $fileName, [bool]$sha, $isInstaller, ($args -join ' '))
    if (-not $fileName) { throw "entry $name produced no file name" }
    if ($url -notmatch '^https://') { throw "entry $name has a non-https url: $url" }
    # Only entries that get executed need silent-install arguments.
    if ($isInstaller -and $args.Count -eq 0) { throw "entry $name has no args" }
}

# The MSYS2 pin must match the release asset it claims to pin. The asset is immutable, so a
# mismatch here means the preset would fail the build rather than install something unexpected.
$msys = $offlineRules | Where-Object { [string]$_['name'] -eq 'msys2' }
# Optional cross-check: verify the pin against a local copy of the asset when one is available.
# Set WINCLOUD_TEST_CACHE to the directory holding the downloaded installers/zips.
$cacheDir = if ($env:WINCLOUD_TEST_CACHE) { $env:WINCLOUD_TEST_CACHE } else { [System.IO.Path]::GetTempPath() }
$localCopy = Join-Path $cacheDir 'msys2-installer.exe'
if (Test-Path -LiteralPath $localCopy) {
    $actual = Get-Sha256 -Path $localCopy
    Write-Host "msys2 asset sha256: $actual"
    if ($actual -ne ([string]$msys['sha256']).ToLowerInvariant()) {
        throw "preset pin does not match the downloaded asset (pinned $($msys['sha256']))"
    }
    Write-Host 'msys2 pin matches the downloaded release asset'
} else {
    Write-Host 'local msys2 asset not present, pin not cross-checked'
}

# A rolling alias must stay unpinned, otherwise every monthly build fails on a hash change.
$vc = $offlineRules | Where-Object { [string]$_['name'] -eq 'vcredist-x64' }
if ((Test-Key -Object $vc -Key 'sha256') -and $vc['sha256']) {
    throw 'vcredist entry is pinned, but aka.ms/vc14 is a rolling alias'
}

# File name derivation must survive a URL without an explicit 'file'.
foreach ($sample in @(
        @{ url = 'https://download.visualstudio.microsoft.com/download/pr/x/VC_redist.x64.exe'; expected = 'VC_redist.x64.exe' },
        @{ url = 'https://example.com/a/b/installer.msi'; expected = 'installer.msi' }
    )) {
    $derived = Split-Path -Leaf ([System.Uri]$sample.url).AbsolutePath
    if ($derived -ne $sample.expected) { throw "derived '$derived', expected '$($sample.expected)'" }
}
Write-Host 'file name derivation OK'

# winget settings block, verbatim from provision/FirstBoot.ps1, checked for schema-shaped output.
$settings = [ordered]@{
    '$schema'       = 'https://aka.ms/winget-settings.schema.json'
    source          = @{ autoUpdateIntervalInMinutes = 5 }
    installBehavior = @{ disableInstallNotes = $true }
    network         = @{ downloader = 'default' }
    telemetry       = @{ disable = $true }
    interactivity   = @{ disable = $true }
    logging         = @{ level = 'verbose' }
}
$json = $settings | ConvertTo-Json -Depth 5
$back = $json | ConvertFrom-Json
if (-not $back.'$schema') { throw 'settings.json lost $schema' }
if ($back.telemetry.disable -ne $true) { throw 'telemetry.disable not serialized' }
if ($back.source.autoUpdateIntervalInMinutes -ne 5) { throw 'source interval not serialized' }
Write-Host 'winget settings serialize OK'
Write-Host $json

Write-Host "`nALL PAYLOAD CHECKS PASSED"
