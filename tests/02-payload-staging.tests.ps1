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
    $argList = @(if (Test-Key -Object $rule -Key 'args') { $rule['args'] } else { @() })
    $sha = if (Test-Key -Object $rule -Key 'sha256') { [string]$rule['sha256'] } else { '' }
    $isInstaller = -not ((Test-Key -Object $rule -Key 'run') -and $rule['run'] -eq $false)
    Write-Host ("  {0,-14} file={1,-28} pinned={2,-5} run={3,-5} args={4}" -f $name, $fileName, [bool]$sha, $isInstaller, ($argList -join ' '))
    if (-not $fileName) { throw "entry $name produced no file name" }
    if ($url -notmatch '^https://') { throw "entry $name has a non-https url: $url" }
    # Only entries that get executed need silent-install arguments.
    if ($isInstaller -and $args.Count -eq 0) { throw "entry $name has no args" }
}

# Every software install goes through a package manager, so the preset must not smuggle a manual
# installer back in through the offline section. Fonts are assets, not installs, and stay in
# provision.fonts.
if ($offlineRules.Count -gt 0) {
    $names = @($offlineRules | ForEach-Object { [string]$_['name'] }) -join ', '
    throw "provision.offline should stay empty while installs go through winget, found: $names"
}

# The packages that used to be downloaded installers must be present in the winget list instead.
# RAMMap additionally needs machine scope: the reclaim task runs as SYSTEM, and a per-user portable
# package is invisible there (verified: machine scope lands at C:\Program Files\Sysinternals\RAMMap64.exe).
$wingetEntries = @($provision['winget'] | Where-Object { $_ })
$wingetIds = @($wingetEntries | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_['id'] } })
foreach ($required in @('Microsoft.VCRedist.2015+.x64', 'MSYS2.MSYS2', 'Microsoft.Sysinternals.RAMMap')) {
    if ($wingetIds -notcontains $required) { throw "missing winget package: $required" }
}
$rammap = $wingetEntries | Where-Object { $_ -isnot [string] -and [string]$_['id'] -eq 'Microsoft.Sysinternals.RAMMap' } |
    Select-Object -First 1
if (-not $rammap) { throw 'RAMMap entry must be an object carrying its install scope' }
if ([string]$rammap['scope'] -ne 'machine') {
    throw "RAMMap needs scope: machine so SYSTEM can run it, got '$($rammap['scope'])'"
}

# DeskBox is a desktop app for every account on the machine, so it installs machine-wide: a user
# scope install only appears in the account that ran first boot. Its data stays per user either way
# (%LOCALAPPDATA%\DeskBox\data), so the scope is purely about who can see the program.
$deskbox = $wingetEntries | Where-Object { $_ -isnot [string] -and [string]$_['id'] -eq 'Tianyu199509.DeskBox' } |
    Select-Object -First 1
if (-not $deskbox) { throw 'DeskBox entry must be an object carrying its install scope' }
if ([string]$deskbox['scope'] -ne 'machine') {
    throw "DeskBox needs scope: machine so every account sees it, got '$($deskbox['scope'])'"
}
Write-Host "winget installs: $($wingetIds -join ', ')"

# The EdgeRemover script comes from a tagged (immutable) release, so it has to be pinned: a rolling
# link there would let the first-boot uninstall run different bytes than the build report records.
$edge = $provision['edge']
if (-not $edge) { throw 'provision.edge section missing' }
if ($edge['remove'] -ne $true) { throw 'provision.edge.remove should be true' }
if (-not (Test-Key -Object $edge -Key 'sha256') -or -not $edge['sha256']) {
    throw 'provision.edge is not pinned; the release tag is immutable so it must be'
}
if ([string]$edge['sha256'] -notmatch '^[0-9a-f]{64}$') { throw 'provision.edge pinned hash is not a sha256' }
if ([string]$edge['url'] -notmatch '/releases/download/v\d') {
    throw "provision.edge url is not a tagged release: $($edge['url'])"
}
Write-Host "edge: $($edge['file']) pinned to $($edge['sha256'])"

# The record 04 writes into provision.json must keep `remove`, because first boot gates the step on
# it. Build 2026.11.29 shipped with Edge still installed for exactly this reason: the record looked
# configured but had no `remove`, so FirstBoot skipped the removal without logging anything.
$serviceScript = Get-Content -LiteralPath (Join-Path $repo 'scripts/04-service-image.ps1') -Raw
if ($serviceScript -notmatch 'remove\s*=\s*\$true') {
    throw '04 does not carry remove=true into the edge record written to provision.json'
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
