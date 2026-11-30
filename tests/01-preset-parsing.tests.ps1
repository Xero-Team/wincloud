# Local harness for the parts of 04-service-image.ps1 that do not need Windows/DISM.
# It pulls the real function definitions out of the script's AST instead of re-implementing them.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force

$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repo 'scripts/04-service-image.ps1'), [ref]$null, [ref]$null)
$wanted = @('Get-Section', 'Convert-RegType')
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    if ($wanted -contains $fn.Name) { . ([scriptblock]::Create($fn.Extent.Text)) }
}

$preset = Read-Preset -Path (Join-Path $repo 'presets/pro.yaml')
Write-Host "preset name: $($preset['name'])"

# ---- section extraction -------------------------------------------------------------
foreach ($section in @('appx', 'features', 'capabilities', 'registry', 'provision', 'does-not-exist')) {
    $items = Get-Section $preset $section
    Write-Host ("section {0,-16} count={1}" -f $section, $items.Count)
}

# ---- appx rule validation -----------------------------------------------------------
$provisioned = @(
    [pscustomobject]@{ DisplayName = 'Microsoft.BingNews'; PackageName = 'Microsoft.BingNews_4.55.0.0_x64__8wekyb3d8bbwe' },
    [pscustomobject]@{ DisplayName = 'Microsoft.BingWeather'; PackageName = 'Microsoft.BingWeather_4.55.0.0_x64__8wekyb3d8bbwe' },
    [pscustomobject]@{ DisplayName = 'Microsoft.WindowsStore'; PackageName = 'Microsoft.WindowsStore_22210.1401.2.0_x64__8wekyb3d8bbwe' },
    [pscustomobject]@{ DisplayName = 'Microsoft.MicrosoftEdge.Stable'; PackageName = 'Microsoft.MicrosoftEdge.Stable_120.0.0.0_neutral__8wekyb3d8bbwe' },
    [pscustomobject]@{ DisplayName = 'Microsoft.Paint'; PackageName = 'Microsoft.Paint_11.0.0.0_x64__8wekyb3d8bbwe' },
    [pscustomobject]@{ DisplayName = 'MicrosoftWindows.CrossDevice'; PackageName = 'MicrosoftWindows.CrossDevice_1.0.0.0_neutral__8wekyb3d8bbwe' },
    [pscustomobject]@{ DisplayName = 'Microsoft.WindowsCamera'; PackageName = 'Microsoft.WindowsCamera_2025.2510.2.0_neutral_~_8wekyb3d8bbwe' },
    [pscustomobject]@{ DisplayName = 'Microsoft.HEIFImageExtension'; PackageName = 'Microsoft.HEIFImageExtension_1.0.0.0_x64__8wekyb3d8bbwe' },
    [pscustomobject]@{ DisplayName = 'Microsoft.HEVCVideoExtension'; PackageName = 'Microsoft.HEVCVideoExtension_2.0.0.0_x64__8wekyb3d8bbwe' },
    [pscustomobject]@{ DisplayName = 'Microsoft.WebMediaExtensions'; PackageName = 'Microsoft.WebMediaExtensions_1.0.0.0_neutral__8wekyb3d8bbwe' },
    [pscustomobject]@{ DisplayName = 'Microsoft.WindowsAppRuntime.1.8'; PackageName = 'Microsoft.WindowsAppRuntime.1.8_8000.1.0.0_x64__8wekyb3d8bbwe' },
    [pscustomobject]@{ DisplayName = 'Microsoft.WindowsAppRuntime.2'; PackageName = 'Microsoft.WindowsAppRuntime.2_2000.1.0.0_x64__8wekyb3d8bbwe' }
)

$removed = @(); $skipped = @(); $noMatch = @()
foreach ($rule in (Get-Section $preset 'appx')) {
    $byId = Test-Key -Object $rule -Key 'id'
    if (-not $byId -and -not (Test-Key -Object $rule -Key 'match')) { throw "rule without id/match: $($rule | ConvertTo-Json -Compress)" }
    $selector = if ($byId) { [string]$rule['id'] } else { [string]$rule['match'] }
    $enabled = $true
    if (Test-Key -Object $rule -Key 'enabled') { $enabled = [bool]$rule['enabled'] }
    if (-not $enabled) { $skipped += $selector; continue }
    $hits = @($provisioned | Where-Object { if ($byId) { $_.DisplayName -eq $selector } else { $_.DisplayName -like $selector } })
    if ($hits.Count -eq 0) { $noMatch += $selector } else { foreach ($h in $hits) { $removed += $h.DisplayName } }
}

Write-Host "`nappx: removed=$(($removed | Sort-Object -Unique) -join ', ')"
Write-Host "appx: skipped=$(($skipped | Sort-Object -Unique) -join ', ')"
Write-Host "appx: no-match count=$($noMatch.Count)"
if ($removed -notcontains 'Microsoft.BingNews') { throw 'wildcard rule failed to match BingNews' }
# The Store is off by default now: all software installs go through winget at first logon.
if ($removed -notcontains 'Microsoft.WindowsStore') { throw 'preset keeps the Store, which it should remove' }
if ($removed -contains 'Microsoft.MicrosoftEdge.Stable') { throw 'disabled rule still removed Edge' }
if ($removed -contains 'Microsoft.Paint') { throw 'preset removes Paint, which it should not' }
# CrossDevice is dead weight now: Phone Link is gone and CDP* are off in the balanced group.
if ($removed -notcontains 'MicrosoftWindows.CrossDevice') { throw 'preset should remove the CrossDevice backend' }
# Camera, HEIF and the ACE shim source stay opt-in: flipping them off the list must not remove them.
if ($removed -contains 'Microsoft.WindowsCamera') { throw 'Camera should stay installed by default (opt-in removal)' }
if ($removed -contains 'Microsoft.HEIFImageExtension') { throw 'HEIF support should stay installed by default' }
if ($removed -contains 'Microsoft.HEVCVideoExtension') { throw 'video codecs should stay installed by default' }
# WebMediaExtensions does not contain "VideoExtension", so it has its own opt-in rule; and both
# Windows App SDK runtimes are declared dependencies of apps the preset keeps (Paint -> 1.8,
# Notepad/ScreenSketch -> 2), so they must never be removed by default.
if ($removed -contains 'Microsoft.WebMediaExtensions') { throw 'Web media extensions should stay installed by default' }
if ($removed -contains 'Microsoft.WindowsAppRuntime.1.8') { throw 'WindowsAppRuntime.1.8 backs Paint and must stay installed' }
if ($removed -contains 'Microsoft.WindowsAppRuntime.2') { throw 'WindowsAppRuntime.2 backs Notepad/ScreenSketch and must stay installed' }

# ---- registry grouping + type mapping ----------------------------------------------
$types = @{}
foreach ($group in ((Get-Section $preset 'registry') | Group-Object { ([string]$_['hive']).ToLowerInvariant() })) {
    $types[$group.Name] = $group.Count
    foreach ($entry in $group.Group) {
        if (-not (Test-Key -Object $entry -Key 'key')) { throw "registry entry in hive $($group.Name) has no key" }
        [void](Convert-RegType -Type ([string]$entry['type']))
    }
}
foreach ($hive in $types.Keys) { Write-Host "registry hive '$hive': $($types[$hive]) values" }
foreach ($hive in $types.Keys) {
    if (@('software', 'system', 'default', 'user') -notcontains $hive) {
        throw "hive '$hive' is not one of software/system/default/user"
    }
}
Write-Host "Convert-RegType dword -> $(Convert-RegType -Type 'dword')"

# ---- provision config assembly ------------------------------------------------------
$provision = if (Test-Key -Object $preset -Key 'provision') { $preset['provision'] } else { $null }
$config = [pscustomobject]@{
    winget   = @(if ($provision -and (Test-Key -Object $provision -Key 'winget')) { $provision['winget'] } else { @() })
    offline  = @(if ($provision -and (Test-Key -Object $provision -Key 'offline')) { $provision['offline'] } else { @() })
    registry = @(if ($provision -and (Test-Key -Object $provision -Key 'registry')) { $provision['registry'] } else { @() })
    commands = @(if ($provision -and (Test-Key -Object $provision -Key 'commands')) { $provision['commands'] } else { @() })
}
Write-Host "provision.json: winget=$($config.winget.Count) offline=$($config.offline.Count) registry=$($config.registry.Count) commands=$($config.commands.Count)"
if ($config.winget.Count -eq 0) { throw 'winget list did not survive assembly' }
$json = $config | ConvertTo-Json -Depth 8
$null = $json | ConvertFrom-Json

# ---- edition selector regex ---------------------------------------------------------
$names = @('Windows 11 Home', 'Windows 11 Home N', 'Windows 11 Pro', 'Windows 11 Pro N',
    'Windows 11 Pro Education', 'Windows 11 Education', 'Windows 11 Enterprise')
foreach ($edition in @('Pro', 'Education', 'Home', 'Enterprise')) {
    $pattern = '(?:^|\s)' + [regex]::Escape($edition) + '$'
    $hits = @($names | Where-Object { $_ -match $pattern } | Sort-Object { $_.Length })
    Write-Host ("edition {0,-11} -> {1}" -f $edition, $hits[0])
    if ($edition -eq 'Education' -and $hits[0] -ne 'Windows 11 Education') { throw 'Education resolved to a qualified edition' }
    if ($edition -eq 'Pro' -and $hits[0] -ne 'Windows 11 Pro') { throw 'Pro resolved to a qualified edition' }
}

Write-Host "`nALL LOCAL CHECKS PASSED"
