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
# WinRE must NOT be pruned from install.wim: Setup's Downlevel phase extracts winre.wim to build
# SafeOS, and the ninth build died with exactly that failure (0x80070003). Removal moved to the
# first-boot commands (reagentc /disable), so the image section must no longer carry the flag.
if (Test-Key -Object $image -Key 'removeWinRE') { throw 'image.removeWinRE must not be set: pruning winre.wim breaks Setup (0x80070003)' }
$provisionCommands = @($preset['provision']['commands'])
if (-not ($provisionCommands | Where-Object { $_ -match '^reagentc\s+/disable' })) { throw 'provision.commands should disable WinRE at first boot' }
Write-Host "WinRE: not pruned at build time, disabled at first boot ($($provisionCommands.Count) commands)"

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

# The boot optimization is an optimization: a DISM refusal must be recorded, not fatal. Observed
# as 0xd000003a right after /ResetBase, which reports "No operation was performed" and leaves the
# image intact - discarding a fully serviced image there would cost the whole build.
if ($service -notmatch "Optimize-Image', '/Boot'\) -AllowFailure") {
    throw 'boot optimization must not be fatal'
}
if ($service -notmatch 'optimizeBoot = \$bootOptimize') {
    throw 'boot optimization outcome must be recorded in service.json'
}

# ---- pruning survives locked-down ACLs ----------------------------------------------
# Files under Windows\Web carry ACLs that deny delete to everyone but TrustedInstaller, and the
# third CI run died there on Windows\Web\Wallpaper\Spotlight\img14.jpg. The delete therefore has
# to take ownership first and report a surviving path instead of throwing mid-servicing.
foreach ($needle in @('takeown.exe', 'icacls.exe', '*S-1-5-32-544:F', 'Remove-ImagePath')) {
    if ($service -notmatch [regex]::Escape($needle)) { throw "04 does not handle ACL-protected files: missing $needle" }
}
if ($service -match 'Remove-Item -LiteralPath \$target -Recurse -Force\r?\n') {
    throw 'pruning still deletes without an ownership reset'
}

# Exercise the helper itself. Only the happy path runs here; the ownership branch needs Windows.
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repo 'scripts/04-service-image.ps1'), [ref]$null, [ref]$null)
$wanted = @('Get-PathBytes', 'Remove-ImagePath')
$extracted = 0
foreach ($function in $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name
        }, $true)) {
    . ([scriptblock]::Create($function.Extent.Text))
    $extracted++
}
if ($extracted -ne $wanted.Count) { throw "expected to extract $($wanted.Count) functions, got $extracted" }

$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('wincloud-prune-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $temp 'sub') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $temp 'sub\a.bin') -Value ('x' * 4096) -NoNewline
$pruned = Remove-ImagePath -Path $temp
if (-not $pruned.removed) { throw 'Remove-ImagePath failed on a writable path' }
if (Test-Path -LiteralPath $temp) { throw 'Remove-ImagePath reported success but the path survived' }
if ($pruned.bytes -lt 4096) { throw "expected at least 4096 bytes removed, got $($pruned.bytes)" }
if ($pruned.reset) { throw 'a plain delete should not report an ownership reset' }
Write-Host "prune helper: removed $($pruned.bytes) bytes, no ownership reset needed"

# A path that does not exist must not be reported as removed bytes.
$ghost = Join-Path ([System.IO.Path]::GetTempPath()) ('wincloud-ghost-' + [guid]::NewGuid().ToString('N'))
$onGhost = Remove-ImagePath -Path $ghost
if (-not $onGhost.removed) { throw 'an absent path already satisfies the postcondition' }
if ($onGhost.bytes -ne 0) { throw 'a missing path must measure as zero bytes' }
if ($onGhost.reset) { throw 'an absent path must not trigger an ownership reset' }

Write-Host "order: prune=$pruneIndex optimize=$optimizeIndex commit=$commitIndex"
Write-Host "`nALL DISM/THEME CHECKS PASSED"
