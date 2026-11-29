# Local harness for the PowerToys / memory sections and the reclaim worker.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force

$preset = Read-Preset -Path (Join-Path $repo 'presets/pro.yaml')
$provision = $preset['provision']

# ---- PowerToys toggles --------------------------------------------------------------
$pt = $provision['powertoys']
if (-not $pt) { throw 'powertoys section missing' }
$enabled = $pt['enabled']
$on = @($enabled.Keys | Where-Object { $enabled[$_] -eq $true })
$off = @($enabled.Keys | Where-Object { $enabled[$_] -eq $false })
Write-Host "powertoys on : $($on -join ', ')"
Write-Host "powertoys off: $($off -join ', ')"
foreach ($must in @('AlwaysOnTop', 'FancyZones', 'PowerRename', 'PowerLauncher', 'PowerOCR')) {
    if ($on -notcontains $must) { throw "expected module enabled: $must" }
}
foreach ($must in @('Awake', 'MouseWithoutBorders', 'ZoomIt', 'VideoConferenceMute')) {
    if ($off -notcontains $must) { throw "expected module disabled: $must" }
}
$general = $pt['general']
Write-Host "general: startup=$($general['startup']) elevated=$($general['run_elevated']) autoupdate=$($general['autoDownloadUpdates'])"
if ($general['run_elevated'] -ne $false) { throw 'PowerToys should not run elevated by default' }
if ($general['startup'] -ne $true) { throw 'PowerToys should start with the session' }

# The DSC payload shape must match doc/dsc/settings-resource.md.
$dscInput = @{
    settings = @{
        name       = 'App'
        version    = '0.0.1'
        properties = @{ Enabled = [ordered]@{ FancyZones = $true } }
    }
} | ConvertTo-Json -Depth 8 -Compress
$back = $dscInput | ConvertFrom-Json
if ($back.settings.name -ne 'App') { throw 'DSC payload lost module name' }
if ($back.settings.properties.Enabled.FancyZones -ne $true) { throw 'DSC payload lost enabled map' }
Write-Host "dsc payload: $dscInput"

# ---- memory -------------------------------------------------------------------------
$memory = $provision['memory']
$mode = [string]$memory['pagefile']['mode']
Write-Host "pagefile mode: $mode"
if (@('auto', 'fixed', 'adaptive') -notcontains $mode) { throw "unknown pagefile mode: $mode" }

# Reproduce the adaptive formula from Configure-Memory.ps1 and check it across RAM sizes.
function Get-AdaptivePagefile {
    param([int]$TotalMb)
    return [pscustomobject]@{
        initial = [int][math]::Min(8192, [math]::Max(2048, [math]::Round($TotalMb / 8)))
        maximum = [int][math]::Min(16384, [math]::Max(4096, $TotalMb))
    }
}
foreach ($ram in @(4096, 8192, 16384, 32768, 65536)) {
    $sized = Get-AdaptivePagefile -TotalMb $ram
    Write-Host ("  {0,6} MB RAM -> pagefile {1} / {2} MB" -f $ram, $sized.initial, $sized.maximum)
    if ($sized.initial -lt 2048) { throw "initial size too small for $ram MB" }
    if ($sized.maximum -lt $sized.initial) { throw "max below initial for $ram MB" }
    if ($sized.maximum -gt 16384) { throw "max above cap for $ram MB" }
}

$reclaim = $memory['reclaim']
Write-Host "reclaim: enabled=$($reclaim['enabled']) interval=$($reclaim['intervalMinutes'])min threshold=$($reclaim['minFreePercent'])% target=$($reclaim['target'])"
if ($reclaim['enabled'] -ne $true) { throw 'reclaim should be enabled' }
if ([int]$reclaim['minFreePercent'] -ge 40) { throw 'threshold that high would clear the cache constantly' }

# ---- RAMMap install ----------------------------------------------------------------
# RAMMap is no longer shipped as an offline zip: it comes from winget with machine scope, which is
# what makes it visible to the SYSTEM scheduled task and lands it at the target path below.
$wingetEntries = @($provision['winget'] | Where-Object { $_ })
$rammap = $wingetEntries | Where-Object {
    $_ -isnot [string] -and [string]$_['id'] -eq 'Microsoft.Sysinternals.RAMMap'
} | Select-Object -First 1
if (-not $rammap) { throw 'RAMMap winget entry missing' }
Write-Host "rammap entry: id=$($rammap['id']) scope=$($rammap['scope'])"
if ([string]$rammap['scope'] -ne 'machine') {
    throw 'RAMMap must be installed with machine scope or SYSTEM cannot run it'
}
# The target is resolved at first boot, not pinned in the preset: winget extracts the portable
# package under C:\Program Files\WinGet\Packages\Microsoft.Sysinternals.RAMMap_<source tag>\, and
# the tag is generated per source (measured on build 2026.11.29: the hard-coded
# C:\Program Files\Sysinternals\ path was never created and the reclaim task failed).
if ((Test-Key -Object $reclaim -Key 'target') -and [string]$reclaim['target']) {
    Write-Host "reclaim target pinned: $($reclaim['target'])"
}
$memoryScript = Get-Content -LiteralPath (Join-Path $repo 'provision/Configure-Memory.ps1') -Raw
foreach ($needle in @('WinGet\Packages\Microsoft.Sysinternals.RAMMap_*', 'WinGet\Links\rammap.exe')) {
    if (-not $memoryScript.Contains($needle)) {
        throw "Configure-Memory.ps1 does not resolve RAMMap via $needle"
    }
}
Write-Host 'rammap: resolved at first boot from the winget package directory'

# ---- reclaim worker -----------------------------------------------------------------
$worker = Get-Content -LiteralPath (Join-Path $repo 'provision/Reclaim-Memory.ps1') -Raw
foreach ($switch in @('-accepteula', '-Ew', '-Es', '-Em', '-Et')) {
    if ($worker -notmatch [regex]::Escape($switch)) { throw "reclaim worker is missing $switch" }
}
if ($worker -notmatch 'freePercent -ge \$MinFreePercent') { throw 'threshold guard missing from reclaim worker' }

# ---- system tweaks present in the offline registry list ------------------------------
$registry = @($preset['registry'])
$names = @($registry | ForEach-Object { [string]$_['name'] })
Write-Host "registry tweaks: $($names -join ', ')"
foreach ($must in @('LongPathsEnabled', 'HiberbootEnabled', 'DODownloadMode', 'PowerThrottlingOff', 'AllowGameDVR')) {
    if ($names -notcontains $must) { throw "system tweak missing: $must" }
}
# Guard against the cargo-cult entries this repo deliberately refuses to apply.
foreach ($forbidden in @('DisablePagingExecutive', 'LargeSystemCache', 'ClearPageFileAtShutdown')) {
    if ($names -contains $forbidden) { throw "cargo-cult tweak must not be applied: $forbidden" }
}

Write-Host "`nALL POWERTOYS/MEMORY CHECKS PASSED"
