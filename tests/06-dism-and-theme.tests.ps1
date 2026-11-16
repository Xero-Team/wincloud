# Local harness for the DISM/image section and the theme registry entries.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force

$preset = Read-Preset -Path (Join-Path $repo 'presets/pro.yaml')

# ---- image section ------------------------------------------------------------------
$image = $preset['image']
if (-not $image) { throw 'image section missing from preset' }
foreach ($flag in @('resetBase', 'recompress', 'optimizeBoot')) {
    if ($image[$flag] -ne $true) { throw "image.$flag should be true" }
}
$removePaths = @($image['removePaths'])
Write-Host "removePaths: $($removePaths -join ', ')"
foreach ($required in @('Windows\Web\Wallpaper', 'Windows\Web\4K', 'Windows\Web\Screen')) {
    if ($removePaths -notcontains $required) { throw "removePaths missing $required" }
}
# The image is disposable (graphical office/software testing inside a VM), so the recovery
# environment is dropped along with reset/repair. Rolling this back is a one-word edit.
if ($image['removeWinRE'] -ne $true) { throw 'removeWinRE should be true for a disposable VM image' }
Write-Host "removeWinRE: $($image['removeWinRE'])"

# ---- theme registry -----------------------------------------------------------------
$registry = @($preset['registry'])
function Find-Reg {
    param([string]$Hive, [string]$Key, [string]$Name)
    return $registry | Where-Object {
        [string]$_['hive'] -eq $Hive -and [string]$_['key'] -eq $Key -and [string]$_['name'] -eq $Name
    } | Select-Object -First 1
}

$personalize = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize'
foreach ($name in @('AppsUseLightTheme', 'SystemUsesLightTheme')) {
    $entry = Find-Reg -Hive 'default' -Key $personalize -Name $name
    if (-not $entry) { throw "dark mode entry missing: $name" }
    if ([string]$entry['value'] -ne '0') { throw "$name should be 0, got $($entry['value'])" }
}
$background = Find-Reg -Hive 'default' -Key 'Control Panel\Colors' -Name 'Background'
if (-not $background) { throw 'black background entry missing' }
if ([string]$background['value'] -ne '0 0 0') { throw "background should be '0 0 0', got '$($background['value'])'" }
$lock = Find-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\Personalization' -Name 'NoLockScreen'
if (-not $lock) { throw 'NoLockScreen policy missing' }

# An empty REG_SZ value would be passed to reg.exe as an empty /d argument, which fails.
foreach ($entry in $registry) {
    $type = [string]$entry['type']
    if (@('string', 'dword', 'expandstring', 'qword', 'multistring', 'binary') -notcontains $type) {
        throw "unsupported registry type '$type' in entry $($entry['name'])"
    }
    if ($type -eq 'string' -and -not [string]$entry['value']) {
        throw "empty REG_SZ value for $($entry['name']) would break reg.exe invocation"
    }
}

$names = @($registry | ForEach-Object { [string]$_['name'] })
Write-Host "registry entries: $($names.Count)"
foreach ($required in @('AppsUseLightTheme', 'SystemUsesLightTheme', 'Background', 'NoLockScreen',
        'TaskbarDa', 'LaunchTo', 'MouseSpeed', 'DisableWebSearch', 'DontShowUI',
        'LongPathsEnabled', 'HiberbootEnabled', 'PowerThrottlingOff')) {
    if ($names -notcontains $required) { throw "registry entry missing: $required" }
}

# ---- the 04 script must honour the section ------------------------------------------
$service = Get-Content -LiteralPath (Join-Path $repo 'scripts/04-service-image.ps1') -Raw
foreach ($needle in @('/AnalyzeComponentStore', '/StartComponentCleanup', '/ResetBase',
        '/Optimize-Image', 'install.optimized.wim', 'pruneResults')) {
    if ($service -notmatch [regex]::Escape($needle)) { throw "04-service-image.ps1 does not implement $needle" }
}
# Order matters: the boot optimization is documented as the last action before applying.
$optimizeIndex = $service.IndexOf("'/Optimize-Image'")
$commitIndex = $service.IndexOf("Dismount-WindowsImage -Path `$mountDir -Save")
if ($optimizeIndex -lt 0 -or $commitIndex -lt 0) { throw 'could not locate optimize/commit calls' }
if ($optimizeIndex -gt $commitIndex) { throw 'Optimize-Image must run before the image is committed' }

# Pruning has to happen while the image is mounted, i.e. before the commit as well.
$pruneIndex = $service.IndexOf('Pruning media and optional payloads')
if ($pruneIndex -lt 0 -or $pruneIndex -gt $commitIndex) { throw 'pruning must run inside the mount session' }

Write-Host "order: prune=$pruneIndex optimize=$optimizeIndex commit=$commitIndex"
Write-Host "`nALL DISM/THEME CHECKS PASSED"
