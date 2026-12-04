# Local harness for the DISM/image section and the theme registry entries.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force

$preset = Read-Preset -Path (Join-Path $repo 'presets/pro.yaml')

# ---- image section ------------------------------------------------------------------
$image = $preset['image']
if (-not $image) { throw 'image section missing from preset' }
foreach ($flag in @('resetBase', 'recompress')) {
    if ($image[$flag] -ne $true) { throw "image.$flag should be true" }
}
# /Optimize-Image /Boot has never succeeded on this image - seven attempts, all exit 0xD000003A -
# and it writes into the mount right before the commit, where the disk then ran out
# (dism.exe exit 112, run 46299037655). It stays off until either of those changes.
if ($image['optimizeBoot'] -ne $false) {
    throw 'image.optimizeBoot should be false: it fails every time and eats commit headroom'
}
$removePaths = @($image['removePaths'])
Write-Host "removePaths: $($removePaths -join ', ')"
foreach ($required in @('Windows\Web\Wallpaper', 'Windows\Web\4K', 'Windows\Web\Screen')) {
    if ($removePaths -notcontains $required) { throw "removePaths missing $required" }
}
# Defender's platform cache lives under ProgramData and is independent data, not a WinSxS projection:
# measured 211.9 MB across 41 files in the 26300 media. Its binary directories are hard links into
# WinSxS and stay, so keep-defender can still restore the feature.
if ($removePaths -notcontains 'ProgramData\Microsoft\Windows Defender') {
    throw 'removePaths missing the Defender data directory'
}
foreach ($hardLinked in @('Program Files\Windows Defender', 'Program Files\Windows Defender Advanced Threat Protection')) {
    if ($removePaths -contains $hardLinked) {
        throw "$hardLinked is a WinSxS projection: pruning it frees no WIM bytes and breaks keep-defender"
    }
}
# WinRE must NOT be pruned from install.wim: Setup's Downlevel phase extracts winre.wim to build
# SafeOS, and the ninth build died with exactly that failure (0x80070003). Removal moved to the
# first-boot commands (reagentc /disable), so the image section must no longer carry the flag.
if (Test-Key -Object $image -Key 'removeWinRE') { throw 'image.removeWinRE must not be set: pruning winre.wim breaks Setup (0x80070003)' }
$provisionCommands = @($preset['provision']['commands'])
# A command entry is either the text or an object carrying retry options; the assertions below are
# about what runs, so they look at the text either way.
function Get-ProvisionCommandText {
    param($Entry)
    if ($Entry -is [string]) { return $Entry }
    return [string]$Entry['run']
}
$provisionCommandText = @($provisionCommands | ForEach-Object { Get-ProvisionCommandText $_ })
if (-not ($provisionCommandText | Where-Object { $_ -match '^reagentc\s+/disable' })) { throw 'provision.commands should disable WinRE at first boot' }
# Reserved storage can only be switched off online: DISM documents /Set-ReservedStorageState as
# "Only supported for online Windows images", so a mounted-image call would be rejected (Error 87).
# It is also refused with 0x800F0978 while a servicing operation holds the reserve ("This operation
# is not supported when reserved storage is in use. Please wait for any servicing operations to
# complete"), and the whole first logon is one long servicing window - measured 2026-12-02 on
# 2026.12.02.28: eight attempts 45 seconds apart were all refused at 04:10, ReserveManager\
# ActiveScenario read 0 throughout that window (clearing it first changed nothing), and the same
# call succeeded on the same machine once it went idle. A fixed retry count therefore cannot work;
# the step polls until DISM accepts the call. It also runs last: the wait can be hours, and the
# commands before it are seconds of work.
$reservedStorage = @($provisionCommandText | Where-Object { $_ -match 'Disable-ReservedStorage\.ps1' })
if ($reservedStorage.Count -ne 1) {
    throw 'provision.commands should disable reserved storage exactly once; it cannot be done offline'
}
if ($provisionCommandText[-1] -ne $reservedStorage[0]) {
    throw 'the reserved storage step must run last: it waits for the servicing stack to go idle'
}
if ($provisionCommandText -match 'ActiveScenario') {
    throw 'the ActiveScenario write is a measured no-op: DISM refused for the whole window while it read 0'
}
if ($provisionCommandText -match 'Set-ReservedStorageState') {
    throw 'the DISM call belongs in Disable-ReservedStorage.ps1, which waits for an idle window first'
}
$reservedScriptPath = Join-Path $repo 'provision/Disable-ReservedStorage.ps1'
if (-not (Test-Path -LiteralPath $reservedScriptPath)) {
    throw 'provision/Disable-ReservedStorage.ps1 is missing: nothing turns reserved storage off'
}
$reservedScript = Get-Content -LiteralPath $reservedScriptPath -Raw
foreach ($needle in @('/Set-ReservedStorageState', '/State:Disabled', '/English', 'Start-Sleep', 'TimeoutMinutes')) {
    if (-not $reservedScript.Contains($needle)) {
        throw "Disable-ReservedStorage.ps1 lost $needle, so a busy servicing stack fails the run"
    }
}
# Idempotent and verified: two queries on a machine that already has it off, and the state is read
# back after the write instead of trusting DISM's exit code.
if ($reservedScript -notmatch 'Test-ReservedStorageDisabled') {
    throw 'Disable-ReservedStorage.ps1 does not read the state back'
}
if ($reservedScript -notmatch 'Reserved storage is disabled') {
    throw 'Disable-ReservedStorage.ps1 cannot tell a disabled reserve apart from an enabled one'
}
if ($reservedScript.IndexOf('Test-ReservedStorageDisabled') -gt $reservedScript.IndexOf('/State:Disabled')) {
    throw 'Disable-ReservedStorage.ps1 should check for an already disabled reserve before calling DISM'
}
# The refusal lasts as long as Windows Update keeps servicing, which on 2026.12.04.34 was still the
# case 53 minutes in. Waiting is the right answer, but a fixed budget would fail that run, so the
# script has to tell "busy" from "never going to clear" instead of counting raw minutes.
foreach ($needle in @('Test-ServicingActive', 'MoUsoCoreWorker', 'CBS.log', 'idle minutes')) {
    if (-not $reservedScript.Contains($needle)) {
        throw "Disable-ReservedStorage.ps1 cannot tell a busy stack from a stuck one: missing $needle"
    }
}
$activeIndex = $reservedScript.IndexOf('Test-ServicingActive')
$deadlineIndex = $reservedScript.IndexOf('if ((Get-Date) -ge $deadline)')
if ($activeIndex -lt 0 -or $deadlineIndex -lt 0 -or $activeIndex -gt $deadlineIndex) {
    throw 'the deadline is checked without first extending it while servicing is active'
}
if ($reservedScript -notmatch '\$deadline = \(Get-Date\)\.AddMinutes\(\$TimeoutMinutes\)') {
    throw 'the deadline is never re-armed, so a long install still fails the step'
}
# A scenario an interrupted update left behind claims the reserve for good: 2026.12.04.34 kept
# ActiveScenario 4 through 247 refusals and a restart, and clearing it made the next call succeed.
foreach ($needle in @('Reset-StaleReserveScenario', 'ReserveManager', 'ActiveScenario', 'scenarioCleared')) {
    if (-not $reservedScript.Contains($needle)) {
        throw "Disable-ReservedStorage.ps1 cannot release a stale servicing scenario: missing $needle"
    }
}
if ($reservedScript -notmatch '\$scenarioCleared -and \$attempt -ge \d+') {
    throw 'the stale scenario is cleared repeatedly or immediately, instead of once after the refusal has settled'
}

# Exercise the helpers that carry the retry options into the first-boot command loop. They are
# extracted from FirstBoot.ps1 instead of re-implemented here, so the test binds to the shipped code.
$firstBootAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repo 'provision/FirstBoot.ps1'), [ref]$null, [ref]$null)
$wantedHelpers = @('Get-CommandText', 'Get-CommandOption')
$extractedHelpers = 0
foreach ($fn in $firstBootAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wantedHelpers -contains $node.Name
        }, $true)) {
    . ([scriptblock]::Create($fn.Extent.Text))
    $extractedHelpers++
}
if ($extractedHelpers -ne $wantedHelpers.Count) {
    throw "expected $($wantedHelpers.Count) command helpers in FirstBoot.ps1, got $extractedHelpers"
}
if ((Get-CommandText 'powercfg /hibernate off') -ne 'powercfg /hibernate off') {
    throw 'a plain command entry must still run as its own text'
}
$retryEntry = [pscustomobject]@{
    run               = 'example.exe /retry-me'
    retries           = 3
    retryDelaySeconds = 15
}
if ((Get-CommandText $retryEntry) -ne $retryEntry.run) { throw 'object command text is not read from run' }
if ((Get-CommandOption -Entry $retryEntry -Name 'retries' -Default 1) -ne 3) { throw 'retries is not read from the command entry' }
if ((Get-CommandOption -Entry $retryEntry -Name 'retryDelaySeconds' -Default 0) -ne 15) { throw 'retryDelaySeconds is not read from the command entry' }
if ((Get-CommandOption -Entry 'powercfg /hibernate off' -Name 'retries' -Default 1) -ne 1) {
    throw 'a plain command must default to a single attempt'
}
# Compact OS is the documented runtime switch (compact.exe /CompactOS:always) and is what actually
# shrinks the guest footprint here; without it the size work stays at a few hundred MB.
if (-not ($provisionCommandText | Where-Object { $_ -match 'compact\.exe\s+/CompactOS:always' })) {
    throw 'provision.commands should enable Compact OS; it is the only whole-image size lever left'
}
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
    $entry = Find-Reg -Hive 'user' -Key $personalize -Name $name
    if (-not $entry) { throw "dark mode entry missing: $name" }
    if ([string]$entry['value'] -ne '0') { throw "$name should be 0, got $($entry['value'])" }
}
$background = Find-Reg -Hive 'user' -Key 'Control Panel\Colors' -Name 'Background'
if (-not $background) { throw 'black background entry missing' }
if ([string]$background['value'] -ne '0 0 0') { throw "background should be '0 0 0', got '$($background['value'])'" }

# Per-user settings must target the profile template (Users\Default\NTUSER.DAT). Writing them to
# System32\config\DEFAULT succeeds and reads back clean, but no interactive user loads that hive -
# the observed install shipped a light theme, widgets and a Spotlight wallpaper because of it.
$service = Get-Content -LiteralPath (Join-Path $repo 'scripts/04-service-image.ps1') -Raw
if ($service -notmatch "user\s*=\s*'Users\\Default\\NTUSER\.DAT'") {
    throw '04 does not map hive user to Users\Default\NTUSER.DAT'
}
# The map holds paths under the mounted volume and the join must use them verbatim. Prefixing
# System32\config to everything produced ...\mount\Windows\System32\config\Users\Default\NTUSER.DAT,
# which is where the tenth build failed: the profile template is not below config\.
if ($service -notmatch 'Join-Path \$mountDir \$hiveFiles\[') {
    throw '04 builds the hive path from something other than the mount-relative map'
}
if ($service -match 'Join-Path \$mountDir "Windows\\System32\\config') {
    throw '04 still prefixes System32\config, which breaks the user hive path'
}
foreach ($entry in $registry) {
    $hive = [string]$entry['hive']
    if (@('software', 'system', 'default', 'user') -notcontains $hive) { throw "unknown hive '$hive'" }
}

# ---- desktop wallpaper --------------------------------------------------------------
# The wallpaper is pinned to a file, not left to the Background colour: with no WallPaper value
# Windows 11 lets the Spotlight collection write its own rotating image into the profile.
$wallpaper = Find-Reg -Hive 'user' -Key 'Control Panel\Desktop' -Name 'WallPaper'
if (-not $wallpaper) { throw 'WallPaper value missing; desktop would fall back to Spotlight' }
$wallpaperName = [string]$image['wallpaper']
if (-not $wallpaperName) { throw 'image.wallpaper missing from preset' }
$expectedPath = "C:\Windows\Setup\Provision\payload\$wallpaperName"
if ([string]$wallpaper['value'] -ne $expectedPath) {
    throw "WallPaper should point at the shipped asset '$expectedPath', got '$($wallpaper['value'])'"
}
foreach ($pair in @(@('WallpaperStyle', '10'), @('TileWallpaper', '0'))) {
    $entry = Find-Reg -Hive 'user' -Key 'Control Panel\Desktop' -Name $pair[0]
    if (-not $entry) { throw "desktop entry missing: $($pair[0])" }
    if ([string]$entry['value'] -ne $pair[1]) { throw "$($pair[0]) should be $($pair[1]), got '$($entry['value'])'" }
}
$spotlight = Find-Reg -Hive 'user' -Key 'SOFTWARE\Policies\Microsoft\Windows\CloudContent' -Name 'DisableSpotlightCollectionOnDesktop'
if (-not $spotlight -or [string]$spotlight['value'] -ne '1') {
    throw 'DisableSpotlightCollectionOnDesktop should be 1: Spotlight would overwrite the wallpaper'
}

# ---- second pass at first logon -------------------------------------------------------
# The template hive is only the starting point: the theme Windows applies on the first logon
# rewrites AppsUseLightTheme/SystemUsesLightTheme to 1 and WallPaper to the shipped img0.jpg
# (measured on build 2026.11.29). provision.json therefore has to carry the user-hive rules into
# first boot, and first boot has to apply them to HKCU plus repaint the desktop - writing values
# alone leaves the running shell showing the old theme.
if (-not ($service.Contains('$userRegistryRules') -and $service.Contains("-ne 'user'") -and $service.Contains('registry = @($userRegistryRules)'))) {
    throw '04 does not pass the user-hive registry rules to provision.json'
}
$firstBoot = Get-Content -LiteralPath (Join-Path $repo 'provision/FirstBoot.ps1') -Raw
if (-not $firstBoot.Contains('Configure-Desktop.ps1')) {
    throw 'FirstBoot does not call the desktop step that re-applies the user-hive rules'
}
$desktopScript = Get-Content -LiteralPath (Join-Path $repo 'provision/Configure-Desktop.ps1') -Raw
if ($desktopScript -notmatch '''HKCU:\\'' \+ \$key') {
    throw 'Configure-Desktop.ps1 does not rewrite the rule key into an HKCU path'
}
foreach ($needle in @('SystemParametersInfo', 'ImmersiveColorSet', 'WallPaper')) {
    if (-not $desktopScript.Contains($needle)) { throw "Configure-Desktop.ps1 does not repaint the desktop: missing $needle" }
}
Write-Host 'theme: user-hive rules re-applied at first logon and pushed to the running shell'

# ---- OneDrive -------------------------------------------------------------------------
# OneDrive is not an appx in the retail image, so an appx rule for it silently no-matches while the
# program stays installed. The removal is a first-boot step driven by the preset's onedrive section,
# and the sync engine is blocked by policy at build time.
$oneDrivePolicy = Find-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\OneDrive' -Name 'DisableFileSyncNGSC'
if (-not $oneDrivePolicy -or [string]$oneDrivePolicy['value'] -ne '1') {
    throw 'DisableFileSyncNGSC should be 1 so the sync engine cannot start'
}
$oneDriveAppx = @(@($preset['appx']) | Where-Object {
    [string]$_['match'] -like '*OneDrive*' -or [string]$_['id'] -like '*OneDrive*'
})
if ($oneDriveAppx.Count -gt 0) {
    throw 'appx section still lists OneDrive, which never matches: removal happens at first boot'
}
# The installers are NOT pruned from the image. On the mounted image their ACL is
# TrustedInstaller:(F) + Administrators/SYSTEM:(RX); takeown + icacls /reset + /grant leave it at RX
# (measured: icacls printed the unchanged ACL right after the grant) and the security-descriptor
# change made DISM refuse to commit at all - "Committing image" died with "The request is not
# supported" in run 46276919026. Removal therefore lives at first boot, where takeown works online
# and the script can fall back to PendingFileRenameOperations.
foreach ($binary in @('Windows\System32\OneDriveSetup.exe', 'Windows\SysWOW64\OneDriveSetup.exe')) {
    if ($removePaths -contains $binary) {
        throw "$binary is pruned from the image, which leaves the mount uncommittable"
    }
}
$oneDriveScript = Get-Content -LiteralPath (Join-Path $repo 'provision/Remove-OneDrive.ps1') -Raw
foreach ($needle in @('OneDriveSetup.exe', 'takeown.exe', 'Register-PendingDelete')) {
    if (-not $oneDriveScript.Contains($needle)) {
        throw "first-boot removal lost $needle, so nothing deletes the installers"
    }
}
# Regression, measured on 2026.11.30.21: the existing list was copied with a truthiness filter
# (`if ($existing)`), which dropped the empty second half of every delete pair another component had
# queued. The whole list shifted by one, so the boot-time deletes ran as a rename and the OneDrive
# tree survived the restart. Pairs are copied by index now, and directories are scheduled too,
# otherwise the empty tree stays behind after the files are gone.
if ($oneDriveScript -match '(?m)^\s*if \(\$existing\)') {
    throw 'Register-PendingDelete still filters existing entries by truthiness, which breaks delete pairs'
}
if ($oneDriveScript -notmatch '\$i \+= 2') {
    throw 'Register-PendingDelete must copy existing entries as pairs, not one entry at a time'
}
if ($oneDriveScript -notmatch 'Recurse -Directory') {
    throw 'Register-PendingDelete schedules files only, so the empty OneDrive tree survives the boot'
}
# -Recurse does not return the root, and the root is the entry that removes the OneDrive directory
# itself: without it the boot leaves an empty folder behind (measured on 2026.11.30.21+fix).
if ($oneDriveScript -notmatch 'Get-Item -LiteralPath \$Root') {
    throw 'Register-PendingDelete never schedules the root directory, so an empty OneDrive folder survives'
}
# Measured on 2026.11.30.22: OOBE's per-user installer creates C:\Users\admin\OneDrive and the
# uninstaller leaves it behind, empty and ReadOnly. It is removed only when empty, because on an
# in-place upgrade that folder can still hold the user's synced files.
if ($oneDriveScript -notmatch "Join-Path \`$userDir\.FullName 'OneDrive'") {
    throw 'Remove-OneDrive.ps1 never removes the empty OneDrive folder left in the user profile'
}
if ($oneDriveScript -notmatch 'Get-ChildItem -LiteralPath \$profileFolder') {
    throw 'the profile OneDrive folder must be checked for contents before it is deleted'
}
Write-Host 'onedrive: pending deletes keep existing pairs and cover the residual directories'
Write-Host 'onedrive: installers deleted at first boot (the mounted image cannot persist the ACL change)'
Write-Host 'onedrive: policy pinned, removal at first boot'

# ---- packages Windows Update re-installs ---------------------------------------------
# Removing a provisioned package does not survive Windows Update: on the 2026-12-01 image DevHome
# and the CrossDevice backend were back as 0.2100.858.0 and 1.26102.73.0, registered again, after
# the build had removed 0.100.128.0 and 1.26062.105.0. Rules that returned get `firstBoot`, 04
# carries them into provision.json as firstBootApps, and first boot re-applies them.
$firstBootRules = @(@($preset['appx']) | Where-Object { (Test-Key -Object $_ -Key 'firstBoot') -and [bool]$_['firstBoot'] })
$firstBootSelectors = @($firstBootRules | ForEach-Object {
        if (Test-Key -Object $_ -Key 'id') { [string]$_['id'] } else { [string]$_['match'] }
    })
foreach ($expected in @('Microsoft.Windows.DevHome', 'MicrosoftWindows.CrossDevice*')) {
    if ($firstBootSelectors -notcontains $expected) {
        throw "appx rule '$expected' must carry firstBoot: Windows Update installs it again after the build"
    }
}
$appsScriptPath = Join-Path $repo 'provision/Remove-ReinstalledApps.ps1'
if (-not (Test-Path -LiteralPath $appsScriptPath)) {
    throw 'provision/Remove-ReinstalledApps.ps1 is missing: nothing removes the re-installed packages'
}
$appsScript = Get-Content -LiteralPath $appsScriptPath -Raw
foreach ($needle in @('Get-AppxPackage -AllUsers', 'Remove-AppxProvisionedPackage -Online', 'Remove-AppxPackage', 'firstBootApps')) {
    if (-not $appsScript.Contains($needle)) {
        throw "Remove-ReinstalledApps.ps1 lost $needle, so a re-installed package can survive"
    }
}
if ($service -notmatch 'firstBootApps\s*=\s*@\(\$firstBootApps\)') {
    throw '04 does not export the firstBoot appx rules into provision.json'
}
if ($firstBoot -notmatch 'Remove-ReinstalledApps\.ps1') {
    throw 'FirstBoot never runs the re-installed appx pass'
}
if ($firstBoot -notmatch '\$config\.firstBootApps') {
    throw 'FirstBoot does not gate the re-installed appx pass on provision.json firstBootApps'
}
Write-Host "re-installed appx: $($firstBootSelectors -join ', ') removed again at first boot"

# The shipped bytes have to be a real PNG, otherwise the desktop silently stays on the fallback.
$pngMatch = [regex]::Match($service, "\`$solidBlackPng\s*=\s*'([A-Za-z0-9+/=]+)'")
if (-not $pngMatch.Success) { throw '04 has no embedded wallpaper PNG' }
$pngBytes = [Convert]::FromBase64String($pngMatch.Groups[1].Value)
$signature = [byte[]](0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a)
for ($i = 0; $i -lt $signature.Count; $i++) {
    if ($pngBytes[$i] -ne $signature[$i]) { throw 'embedded wallpaper is not a PNG' }
}
if (-not $service.Contains("[Convert]::FromBase64String(`$solidBlackPng)")) {
    throw '04 does not write the embedded PNG into the payload'
}
Write-Host "wallpaper: $wallpaperName ($($pngBytes.Length) bytes PNG) -> $expectedPath"

# ---- search recommendations and Start recommendations -------------------------------
$searchPolicies = [ordered]@{
    'software|Policies\Microsoft\Windows\Windows Search|EnableDynamicContentInWSB'                 = '0'
    'user|SOFTWARE\Policies\Microsoft\Windows\Explorer|DisableSearchBoxSuggestions'                = '1'
    'user|SOFTWARE\Microsoft\Windows\CurrentVersion\Search|BingSearchEnabled'                      = '0'
    'user|SOFTWARE\Microsoft\Windows\CurrentVersion\SearchSettings|IsDynamicSearchBoxEnabled'      = '0'
    'user|SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced|Start_IrisRecommendations'   = '0'
}
foreach ($spec in $searchPolicies.Keys) {
    $parts = $spec -split '\|'
    $entry = Find-Reg -Hive $parts[0] -Key $parts[1] -Name $parts[2]
    if (-not $entry) { throw "search recommendation entry missing: $($parts[2])" }
    if ([string]$entry['value'] -ne $searchPolicies[$spec]) {
        throw "$($parts[2]) should be $($searchPolicies[$spec]), got '$($entry['value'])'"
    }
}
Write-Host "search recommendations: $($searchPolicies.Count) values pinned"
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

# The no-match budget is a gate, not a report. Run 46914404252 died on it after committing and
# recompressing the image - twelve minutes spent producing a WIM that was then thrown away - so
# the check has to sit before the commit, where the rule results already exist.
$budgetIndex = $service.IndexOf('no-match budget exceeded')
if ($budgetIndex -lt 0) { throw '04-service-image.ps1 has no no-match budget gate' }
if ($budgetIndex -gt $commitIndex) { throw 'the no-match budget must be checked before the image is committed' }

# The gate calls Get-Count, and a PowerShell function only exists once its definition has run.
# Defining it next to the summary, where it used to live, leaves every call above it undefined.
$countDefIndex = $service.IndexOf('function Get-Count')
if ($countDefIndex -lt 0 -or $countDefIndex -gt $budgetIndex) {
    throw 'Get-Count must be defined before the no-match budget calls it'
}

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
# icacls /reset is deliberately absent: replacing the ACL of a WIM-backed object leaves the mount
# in a state DISM will not commit. Runs 46276919026 and 46282582744 failed one second into
# "Committing image" with "The request is not supported"; the run without /reset committed the same
# image in six minutes. Guard the regression rather than the workaround.
if ($service -match "'/reset'") {
    throw 'the prune replaces ACLs with /reset, which makes the mounted image uncommittable'
}
if ($service -notmatch 'acl: \$line') {
    throw 'a surviving path must record its ACL, not just the exception message'
}
if ($service -notmatch 'commit failed: \$\(\$_\.Exception\.Message\)') {
    throw 'a failed commit must record its own exception instead of only the discard error'
}
if ($service -notmatch 'Get-WindowsImage -Mounted') {
    throw 'the commit step must log whether DISM still sees the mount'
}
if ($service -notmatch "dism-commit\.log") {
    throw 'a failed commit must keep the dism.log tail next to the report'
}
if ($service -notmatch "dism\.exe' -ArgumentList @\('/English', '/Unmount-Image'") {
    throw 'a failed commit must be retried through dism.exe'
}
if ($service -notmatch 'discard failed: \$\(\$_\.Exception\.Message\)') {
    throw 'a failed discard must not replace the commit error'
}
if ($service -notmatch 'free space on \$\{commitDrive\}') {
    throw 'the commit step must log free space: dism.exe says 112 where the cmdlet says not-supported'
}
if ($service -notmatch '112 = ERROR_DISK_FULL') {
    throw 'a 112 from the commit retry must be spelled out as a disk-space failure'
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

Write-Host "order: prune=$pruneIndex optimize=$optimizeIndex budget=$budgetIndex commit=$commitIndex"
Write-Host "`nALL DISM/THEME CHECKS PASSED"
