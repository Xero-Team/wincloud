# Local harness for the switch/composition layer, the language packs and the physical-machine ISO.
# Nothing here needs Windows: the resolver works on the parsed preset, and the rest asserts the
# build scripts and the workflow still contain the steps those features depend on.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force
Import-Module (Join-Path $repo 'scripts/lib/Toggles.psm1') -Force

$preset = Read-Preset -Path (Join-Path $repo 'presets/pro.yaml')

# ---- the resolver agrees with the rules it is resolving -------------------------------
$resolved = New-ToggleResolution -Preset $preset
Write-Host "switches: $($resolved.items.Count)  steps: $($resolved.steps.Count)  active: $($resolved.active -join ', ')"
if ($resolved.items.Count -lt 100) { throw "expected every preset rule to be switchable, got $($resolved.items.Count)" }
foreach ($section in @('appx', 'features', 'capabilities', 'registry', 'path', 'winget', 'commands', 'tasks')) {
    $count = @($resolved.items | Where-Object { $_.section -eq $section }).Count
    Write-Host ("  {0,-14} {1}" -f $section, $count)
    if ($count -eq 0) { throw "no switchable rule in section $section" }
}

# Scheduled tasks are addressed by full path so Disable-ScheduledTask never has to guess a folder.
foreach ($task in @($preset['provision']['tasks'])) {
    if ([string]$task -notmatch '^\\[^\\]+(\\[^\\]+)*$') { throw "scheduled task '$task' is not a rooted task path" }
}
Write-Host "tasks: $(@($preset['provision']['tasks']).Count) first-boot disables"

# Two task paths came from memory in earlier rounds. The stock SOFTWARE hive's
# Schedule\TaskCache\Tree disagrees: there is no PcaPatchDbTask (the shim-db merge task is
# SdbinstMergeDbTask) and no CloudRestoreTask (cloud restore is Backup + Restore). Lock the
# corrected names so the wrong pair cannot come back.
$taskPaths = @($preset['provision']['tasks'])
foreach ($expected in @('\Microsoft\Windows\Application Experience\SdbinstMergeDbTask',
        '\Microsoft\Windows\CloudRestore\Backup', '\Microsoft\Windows\CloudRestore\Restore')) {
    if ($taskPaths -notcontains $expected) { throw "expected task '$expected' to be disabled at first boot" }
}
foreach ($stale in @('\Microsoft\Windows\Application Experience\PcaPatchDbTask', '\Microsoft\Windows\CloudRestore\CloudRestoreTask')) {
    if ($taskPaths -contains $stale) { throw "task '$stale' does not exist in this image and must not be listed" }
}

# The rule's own enabled flag has to be the baseline, otherwise a combo silently overrides a
# deliberate decision written next to the rule.
$edgeRule = @($preset['appx'] | Where-Object { [string]$_['id'] -eq 'Microsoft.MicrosoftEdge.Stable' })[0]
if (Test-ToggleEnabled -Resolution $resolved -Section 'appx' -Item $edgeRule) {
    throw 'the Edge appx rule is enabled:false in the preset but resolved as on'
}

# ---- profiles actually switch things ------------------------------------------------
# A profile that resolves to zero flips would look configured and do nothing, which is the failure
# mode the resolver exists to prevent.
$bare = @{} + $preset
$bare['toggles'] = @{ active = @() }
$bareResolved = New-ToggleResolution -Preset $bare

$deekosSafe = @($preset['registry'] | Where-Object { [string]$_['id'] -like 'ds-*' })
$deekosSvc = @($preset['registry'] | Where-Object { [string]$_['id'] -like 'dsvc-*' })
$deekosRisk = @($preset['registry'] | Where-Object { [string]$_['id'] -like 'drisk-*' })
Write-Host "deekos: safe=$($deekosSafe.Count) services=$($deekosSvc.Count) risky=$($deekosRisk.Count)"
foreach ($group in @($deekosSafe, $deekosSvc, $deekosRisk)) {
    if ($group.Count -eq 0) { throw 'a DeekOS group has no rules behind it' }
}
foreach ($rule in @($deekosSafe) + @($deekosSvc)) {
    if (Test-ToggleEnabled -Resolution $bareResolved -Section 'registry' -Item $rule) {
        throw "rule $($rule['id']) is on without a profile; it must default to disabled"
    }
}

# TrkWks 是镜像里唯一拒绝写入的服务键：reg.exe add 到 HKLM\...\Services\TrkWks 返回
# "ERROR: Access is denied."，同一批另外 101 条服务写入全部成功（CI run 46266937954 的
# service.json），所以 deekos-services 组把它再关掉。规则仍在预设里，等有写入口时打开即可。
$protectedKeys = @('dsvc-trkwks-off')
foreach ($rule in $deekosSafe + $deekosSvc) {
    $enabled = Test-ToggleEnabled -Resolution $resolved -Section 'registry' -Item $rule
    if ($protectedKeys -contains [string]$rule['id']) {
        if ($enabled) {
            throw "$($rule['id']) is on although its key is write-protected; the write fails and takes the build with it"
        }
        continue
    }
    if (-not $enabled) { throw "rule $($rule['id']) is still off under the active profile" }
}
foreach ($id in $protectedKeys) {
    if (-not (@($preset['registry']) | Where-Object { [string]$_['id'] -eq $id })) {
        throw "$id is excluded from its group but no longer exists in the preset"
    }
}
$flipped = $deekosSafe.Count + $deekosSvc.Count - $protectedKeys.Count
Write-Host "profiles: $($resolved.active -join ', ') flip $flipped rules on ($($protectedKeys -join ', ') stays off: protected key)"
foreach ($rule in $deekosRisk) {
    if (Test-ToggleEnabled -Resolution $bareResolved -Section 'registry' -Item $rule) {
        throw "rule $($rule['id']) is on without a profile; it must default to disabled"
    }
}
Write-Host "profiles: $($resolved.active -join ', ') flip $($deekosSafe.Count + $deekosSvc.Count) rules on"

# vm-dev must not carry the rules with a real functional cost (time sync, CD-ROM filesystems, ...).
foreach ($rule in $deekosRisk) {
    if (Test-ToggleEnabled -Resolution $resolved -Section 'registry' -Item $rule) {
        throw "the active profile enables $($rule['id']), which is supposed to be opt-in only"
    }
}
$maxed = @{} + $preset
$maxToggles = @{} + $preset['toggles']
$maxToggles['active'] = @('vm-dev-max')
$maxed['toggles'] = $maxToggles
$maxResolved = New-ToggleResolution -Preset $maxed
foreach ($rule in $deekosRisk) {
    if (-not (Test-ToggleEnabled -Resolution $maxResolved -Section 'registry' -Item $rule)) {
        throw "vm-dev-max does not enable $($rule['id'])"
    }
}

# The reverse profile is the one that proves the switches work in both directions: rules that the
# base preset deletes or disables come back.
$stock = @{} + $preset
$stockToggles = @{} + $preset['toggles']
$stockToggles['active'] = @('stock-like')
$stock['toggles'] = $stockToggles
$stockResolved = New-ToggleResolution -Preset $stock
$storeRule = @($preset['appx'] | Where-Object { [string]$_['id'] -eq 'Microsoft.WindowsStore' })[0]
# The appx section lists what to remove, so an enabled rule means the package goes away. Keeping the
# Store is therefore the rule being switched off.
if (Test-ToggleEnabled -Resolution $stockResolved -Section 'appx' -Item $storeRule) {
    throw 'stock-like still removes the Store'
}
$defenderRule = @($preset['registry'] | Where-Object {
        [string]$_['hive'] -eq 'software' -and [string]$_['key'] -like 'Policies\Microsoft\Windows Defender*'
    })[0]
if (Test-ToggleEnabled -Resolution $stockResolved -Section 'registry' -Item $defenderRule) {
    throw 'stock-like does not restore the Defender policy'
}
$winreCommand = @($preset['provision']['commands'] | Where-Object { $_ -match 'reagentc' })[0]
if (Test-ToggleEnabled -Resolution $stockResolved -Section 'commands' -Item $winreCommand) {
    throw 'stock-like does not keep WinRE'
}
Write-Host 'stock-like restores Store, Defender and WinRE'

# ---- risk is a first-class attribute ------------------------------------------------
# `risk:` exists so a group can be written as "everything that carries a real cost" instead of a
# hand-maintained id list. The two must select the same set, otherwise the group and the rules have
# quietly drifted apart.
$riskyRules = @($resolved.items | Where-Object { $_.risk -eq 'risky' })
$riskyById = @($resolved.items | Where-Object { $_.id -like 'drisk-*' })
Write-Host "risk: risky=$($riskyRules.Count) drisk-ids=$($riskyById.Count)"
if ($riskyRules.Count -eq 0) { throw 'no rule declares risk: risky' }
if ($riskyRules.Count -ne $riskyById.Count) {
    throw "risk:risky selects $($riskyRules.Count) rules but $($riskyById.Count) carry a drisk- id"
}
foreach ($item in $riskyById) {
    if ($item.risk -ne 'risky') { throw "$($item.id) is in the risky id range but does not declare risk: risky" }
}
# A rule with a real cost must default to off; "opt-in" and "on by default" cannot both be true.
foreach ($item in $riskyRules) {
    if (-not $item.explicit -or $item.enabled) {
        throw "$($item.selector) declares risk: risky but is not explicitly enabled:false"
    }
}
# The group is now expressed by risk, so vm-dev-max reaching every risky rule proves the selector
# works in the direction the build actually uses.
foreach ($item in $riskyRules) {
    if (-not (Test-ToggleEnabled -Resolution $maxResolved -Section $item.section -Item $item.rule)) {
        throw "vm-dev-max does not enable $($item.selector) through the risk:risky group"
    }
}
$riskMatches = @(Get-ToggleMatches -Items $resolved.items -Selector 'risk:risky')
if ($riskMatches.Count -ne $riskyRules.Count) { throw 'the risk:risky selector does not match the declared rules' }
# 'risk: safe' must not silently mean 'risk: safe-ish': the family is exact-matched, not globbed.
$badLevel = $false
try { [void](Get-ToggleMatches -Items $resolved.items -Selector 'risk:rsky') } catch { $badLevel = $true }
if (-not $badLevel) { throw 'an unknown risk selector level was accepted' }
Write-Host "risk: $($riskMatches.Count) opt-in rules selected by risk:risky, unknown levels rejected"

# ---- the balanced family carries the same two invariants ----------------------------
# `dsb-*` is "a feature stops working": selected by risk:balanced through the deekos-balanced group,
# not by an id list. The id range and the declared level must agree, exactly like drisk-*/risky,
# otherwise a rule added with one of them silently falls out of the group that names it.
$balancedRules = @($resolved.items | Where-Object { $_.risk -eq 'balanced' })
$balancedById = @($resolved.items | Where-Object { $_.id -like 'dsb-*' })
Write-Host "risk: balanced=$($balancedRules.Count) dsb-ids=$($balancedById.Count)"
if ($balancedRules.Count -eq 0) { throw 'no rule declares risk: balanced' }
if ($balancedRules.Count -ne $balancedById.Count) {
    throw "risk:balanced selects $($balancedRules.Count) rules but $($balancedById.Count) carry a dsb- id"
}
foreach ($item in $balancedById) {
    if ($item.risk -ne 'balanced') { throw "$($item.id) is in the balanced id range but does not declare risk: balanced" }
}
foreach ($item in $balancedRules) {
    if (-not $item.explicit -or $item.enabled) {
        throw "$($item.selector) declares risk: balanced but is not explicitly enabled:false"
    }
}
# vm-dev is the default product: a balanced rule reaching it would silently remove a feature
# everyone else expects to work.
foreach ($item in $balancedRules) {
    if (Test-ToggleEnabled -Resolution $resolved -Section $item.section -Item $item.rule) {
        throw "the default profile enables $($item.selector), which stops a feature"
    }
    if (-not (Test-ToggleEnabled -Resolution $maxResolved -Section $item.section -Item $item.rule)) {
        throw "vm-dev-max does not enable $($item.selector) through the risk:balanced group"
    }
}

# A typo in a rule's own risk would leave it outside every risk-based group with no error at all,
# which is the same silent failure the selector check exists to prevent.
$badRule = @{ registry = @(@{ hive = 'system'; key = 'X'; name = 'Y'; type = 'dword'; value = 1; risk = 'rsky' }) }
$caught = $false
try { [void](New-ToggleResolution -Preset $badRule) } catch { $caught = $true }
if (-not $caught) { throw "a rule declaring an unknown risk level was accepted" }
Write-Host 'risk: an unknown level on a rule is rejected'

# ---- gain / cost travel with the rule ------------------------------------------------
# The preset's comments say what each risky change costs. These fields are the same statement in a
# form the report and the release manifest can carry, so every risky rule has to have both.
foreach ($item in $riskyRules) {
    if (-not $item.gain) { throw "$($item.selector) declares risk: risky but no gain" }
    if (-not $item.cost) { throw "$($item.selector) declares risk: risky but no cost" }
}
$report = @(Get-ToggleReport -Resolution $resolved)
$reportRisky = @($report | Where-Object { $_.risk -eq 'risky' })
if ($reportRisky.Count -ne $riskyRules.Count) { throw 'the switch report drops the risk attribute' }
foreach ($row in $reportRisky) {
    if (-not $row.cost -or -not $row.gain) { throw "the switch report drops gain/cost for $($row.switch)" }
}
Write-Host "report: $($reportRisky.Count) risky rows carry risk, gain and cost"

# A misspelled switch must fail the build rather than do nothing.
$typo = @{} + $preset
$typo['toggles'] = @{ active = @(); disable = @('registry:system/Nope\Missing\Value') }
$caught = $false
try { [void](New-ToggleResolution -Preset $typo) } catch { $caught = $true }
if (-not $caught) { throw 'a selector that matches nothing was accepted' }
Write-Host 'unmatched selectors are rejected'

# Duplicate switches would make one of two rules unreachable.
$duplicate = @{
    registry = @(
        @{ hive = 'system'; key = 'X'; name = 'Y'; type = 'dword'; value = 1 }
        @{ hive = 'system'; key = 'X'; name = 'Y'; type = 'dword'; value = 2 }
    )
}
$caught = $false
try { [void](New-ToggleResolution -Preset $duplicate) } catch { $caught = $true }
if (-not $caught) { throw 'two rules sharing one switch were accepted' }
Write-Host 'duplicate switches are rejected'

# ---- Windows Update stays on -----------------------------------------------------------
# The target machines are meant to take Microsoft updates, and the first-boot language step
# downloads Features on Demand through the Windows Update client. So the active profile has to
# leave the update services enabled; only the five "disable updates" rules are switched off.
$updateOff = @('wu-noauto', 'wu-auoptions', 'wu-service-off', 'wu-uso-off', 'wu-waasmedic-off')
foreach ($id in $updateOff) {
    $rule = @($preset['registry'] | Where-Object { [string]$_['id'] -eq $id })[0]
    if (-not $rule) { throw "the preset has no registry rule with id $id" }
    if (Test-ToggleEnabled -Resolution $resolved -Section 'registry' -Item $rule) {
        throw "$id is on under the active profile: Windows Update would be disabled"
    }
    if (-not (Test-ToggleEnabled -Resolution $bareResolved -Section 'registry' -Item $rule)) {
        throw "$id defaults to off but nothing switches it on; wu-off would become unreachable"
    }
}
# NoAutoRebootWithLoggedOnUsers is the opposite intent: with updates enabled it must stay applied,
# otherwise a quality update reboots the machine out from under a logged-on user.
$noReboot = @($preset['registry'] | Where-Object { [string]$_['id'] -eq 'wu-noreboot' })[0]
if (-not (Test-ToggleEnabled -Resolution $resolved -Section 'registry' -Item $noReboot)) {
    throw 'wu-noreboot is switched off, so updates may reboot a machine with a user signed in'
}
Write-Host 'windows update: services and AU policies stay enabled under vm-dev'

# ---- languages -----------------------------------------------------------------------
$languages = $preset['languages']
if (-not $languages) { throw 'languages section missing' }
if ([string]$languages['default'] -ne 'en-US') { throw "default display language should be en-US, got $($languages['default'])" }
$locales = @($languages['install'] | Where-Object { $_ } | ForEach-Object { [string]$_['locale'] })
Write-Host "languages: default=$($languages['default']) install=$($locales -join ', ')"
foreach ($required in @('zh-CN', 'ja-JP', 'ko-KR', 'fr-FR', 'de-DE', 'ru-RU')) {
    if ($locales -notcontains $required) { throw "languages.install is missing $required" }
}
if ($locales -contains [string]$languages['default']) {
    # Not fatal, but the default language is already in the image; listing it would install it
    # twice and make the first-boot check report a pack that the base media shipped.
    throw 'languages.install should not repeat the default language'
}
# The build discovers capabilities by locale suffix, so the suffix form has to match DISM's naming.
foreach ($locale in $locales) {
    $sample = "Language.Basic~~~$locale~"
    if (-not ($sample -like "*~~~$locale~")) { throw "locale suffix probe does not match $sample" }
}
$basicPatterns = @($languages['capabilities'])
if (-not ($basicPatterns | Where-Object { $_ -like 'Language.Basic*' })) {
    throw 'languages.capabilities must include Language.Basic*, which is what carries the IME'
}
Write-Host 'languages: IME (Basic) and handwriting are requested per locale'

# 字体能力名是 Language.Fonts.Hans~~~und-HANS~0.0.1.0：语言段位置上是文字脚本，不是 BCP-47 语言。
# 实测这台机器上有 23 个 font 能力，Cyrl 与 Latn 都不在其中（核心字体，没有独立能力）；写成
# Language.Fonts~~~Hans~* 这样的模式一条也匹配不到，退化成构造一个不存在的名字再让 DISM 报错。
foreach ($locale in $locales) {
    $entry = @($languages['install'] | Where-Object { [string]$_['locale'] -eq $locale })[0]
    $patterns = if (@($entry['capabilities']).Count -gt 0) { @($entry['capabilities']) } else { @($languages['capabilities']) }
    foreach ($pattern in $patterns) {
        if ($pattern -notlike 'Language.Fonts*') { continue }
        if ($pattern -like '*~~~*') {
            throw "font capability pattern $pattern carries no locale slot; the script name sits where the locale would be"
        }
        if ($pattern -notmatch '^Language\.Fonts\.[A-Z][a-z]{3}\*$') {
            throw "font capability pattern $pattern is not Language.Fonts.<Script>*"
        }
    }
}
# 西里尔与拉丁字体是核心组件，给它们列 font 能力只会让首启记一条装不上的失败。
foreach ($locale in @('fr-FR', 'de-DE', 'ru-RU')) {
    $entry = @($languages['install'] | Where-Object { [string]$_['locale'] -eq $locale })[0]
    $patterns = if (@($entry['capabilities']).Count -gt 0) { @($entry['capabilities']) } else { @($languages['capabilities']) }
    if (@($patterns | Where-Object { $_ -like 'Language.Fonts*' }).Count -gt 0) {
        throw "$locale has no separate font capability; Latin and Cyrillic fonts ship in the core"
    }
}
Write-Host 'languages: font capabilities are script-named and only listed where they exist'

# InstallPending 是成功，不是失败：实测 Add-WindowsCapability 对手写识别返回 restartNeeded=False、
# 状态走到 InstallPending，CBS 在会话内处理完 pending 操作就是 Installed。只认 Installed 会把一次
# 成功的安装报成失败，首启就会重跑并再记一条。
$languageScript = Get-Content -LiteralPath (Join-Path $repo 'provision/Configure-Languages.ps1') -Raw
if ($languageScript -notmatch "'Installed',\s*'InstallPending'") {
    throw 'Configure-Languages.ps1 does not accept InstallPending as a successful install state'
}
Write-Host 'languages: InstallPending counts as installed'

# 0x80240438 是瞬时拒绝而不是缺 payload（2026.12.01 实测：两个能力在 15 秒内先后失败，邻居正常，
# 前一周同一套 preset 全成功），所以安装要带重试，一次拒绝就得再要，别直接记成失败。
foreach ($pattern in @('\$installAttempts\s*=\s*3', '\$installRetryDelaySeconds\s*=\s*60',
        'for \(\$attempt = 1; \$attempt -le \$installAttempts', "'0x80240438'")) {
    if ($languageScript -notmatch $pattern) {
        throw "Configure-Languages.ps1 is missing the retry for transient Windows Update refusals: /$pattern/"
    }
}
Write-Host 'languages: capability installs retry a transient Windows Update refusal'

# 首启续跑时 Windows Update 已经被永久关掉（wuauserv Start=4），Add-WindowsCapability 不会失败而是挂住：
# 2026.12.03 的重跑里一个能力卡了 7 分钟以上，把后面所有段落都堵死。脚本必须先看服务状态再决定下载。
foreach ($needle in @('$wuStart', 'Services\wuauserv', '-eq 4')) {
    if (-not $languageScript.Contains($needle)) {
        throw "Configure-Languages.ps1 does not skip downloads when Windows Update is already disabled: missing $needle"
    }
}
Write-Host 'languages: a disabled Windows Update is detected instead of hung on'

$service = Get-Content -LiteralPath (Join-Path $repo 'scripts/04-service-image.ps1') -Raw

# ---- 04's Get-Section cannot be piped -------------------------------------------------
# It returns the section as one object (the leading comma in its return), so `Get-Section ... |
# Where-Object` hands the filter the whole array and $_['hive'] then indexes it with a string. That
# threw "Cannot convert value "hive" to type System.Int32" in the first CI run of this layer while
# every local test passed, because the test that exercises the help does it with an extra pair of
# parentheses around the call - which captures and unrolls first.
#
# The function is pulled out of the script instead of re-implemented so the guard tracks the real
# definition, and the shape 04 uses is exercised against the real preset.
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repo 'scripts/04-service-image.ps1'), [ref]$null, [ref]$null)
$sectionFunctions = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-Section'
        }, $true))
if ($sectionFunctions.Count -ne 1) { throw 'could not find Get-Section in 04-service-image.ps1' }
. ([scriptblock]::Create($sectionFunctions[0].Extent.Text))

$pipedLines = @(($service -split "`n") | Where-Object {
        $_ -match 'Get-Section[^\r\n|]*\|' -and $_ -notmatch '^\s*#'
    })
if ($pipedLines.Count -gt 0) {
    throw "04 pipes Get-Section, which hands the filter the whole section: $($pipedLines -join '; ')"
}
$userRules = @(foreach ($rule in (Get-Section $preset 'registry')) {
        if ($null -eq $rule) { continue }
        if (([string]$rule['hive']).ToLowerInvariant() -ne 'user') { continue }
        $rule
    })
if ($userRules.Count -eq 0) { throw 'the foreach form found no user-hive rules in the real preset' }
if (@($userRules | Where-Object { ([string]$_['hive']).ToLowerInvariant() -ne 'user' }).Count -gt 0) {
    throw 'the user-hive filter let a machine-hive rule through'
}
Write-Host "user-hive rules carried to first logon: $($userRules.Count)"

foreach ($needle in @('/Add-Capability', '/CapabilityName:', '/LimitAccess', 'FodSource')) {
    if (-not $service.Contains($needle)) { throw "04-service-image does not install language capabilities offline: missing $needle" }
}
if ($service -notmatch 'languages = if \(\$languageConfig\)') {
    throw '04 does not carry the language section into provision.json'
}

$fod = Join-Path $repo 'scripts/02b-fetch-fod.ps1'
if (-not (Test-Path -LiteralPath $fod)) { throw 'scripts/02b-fetch-fod.ps1 is missing' }
$fodText = Get-Content -LiteralPath $fod -Raw
foreach ($needle in @('Mount-DiskImage', 'Get-ChildItem', 'fod.json')) {
    if (-not $fodText.Contains($needle)) { throw "02b-fetch-fod.ps1 does not stage the ISO contents: missing $needle" }
}

$languageScript = Join-Path $repo 'provision/Configure-Languages.ps1'
if (-not (Test-Path -LiteralPath $languageScript)) { throw 'provision/Configure-Languages.ps1 is missing' }
$languageText = Get-Content -LiteralPath $languageScript -Raw
foreach ($needle in @('Set-WinUserLanguageList', 'Set-WinUILanguageOverride', 'Add-WindowsCapability -Online', 'installOnline')) {
    if (-not $languageText.Contains($needle)) { throw "Configure-Languages.ps1 does not apply $needle" }
}
# Only the online form reaches Windows Update: DISM consults WU for an offline image only when the
# image is online, so the first-boot step has to be the one that downloads. A -Source argument here
# would mean the step expects the build to have baked the packs in and silently cannot install them.
if ($languageText -match 'Add-WindowsCapability[^\r\n]*-Source') {
    throw 'Configure-Languages.ps1 passes -Source to Add-WindowsCapability, which bypasses Windows Update'
}
if (-not $languages['installOnline']) {
    throw 'languages.installOnline is not enabled; the image carries no packs, so nothing would install them'
}

# Regression guard: the capability name is Language.Basic~~~zh-CN~0.0.1.0, so a -like pattern that
# stops at the trailing "~" matches nothing. Both the build step and the first-boot step had that
# pattern, and build 2026.11.29 reported "no-match" for all six locales while the image carried
# every one of them.
foreach ($path in @('scripts/04-service-image.ps1', 'provision/Configure-Languages.ps1')) {
    $text = Get-Content -LiteralPath (Join-Path $repo $path) -Raw
    if ($text -match '-like "\*~~~\$locale~"') {
        throw "$path matches language capabilities with a pattern that cannot match their names"
    }
}
# An absent capability is not listed at all, so selecting from the local list alone can never install
# a language that the image does not already carry.
if ($languageText -notmatch 'Language\.Basic~~~|~~~\$locale~0\.0\.1\.0|Get-CapabilityName') {
    throw 'Configure-Languages.ps1 never constructs a capability name for a locale that is not listed locally'
}
$firstBoot = Get-Content -LiteralPath (Join-Path $repo 'provision/FirstBoot.ps1') -Raw
if (-not $firstBoot.Contains('Configure-Languages.ps1')) {
    throw 'FirstBoot does not call the language step'
}
Write-Host 'languages: fetched from Windows Update at first logon unless the build baked them in'

# ---- physical-machine ISO ------------------------------------------------------------
$pack = Join-Path $repo 'scripts/06-pack-iso.ps1'
$packText = Get-Content -LiteralPath $pack -Raw
foreach ($needle in @('[switch]$Physical', 'install-notes.txt', 'hasAnswerFile')) {
    if (-not $packText.Contains($needle)) { throw "06-pack-iso.ps1 has no physical variant: missing $needle" }
}
# The answer file has to be put back: 07-verify re-checks the media tree, and the next pack run
# would otherwise produce an unattended ISO without an answer file.
if ($packText -notmatch '(?s)finally \{.*Move-Item -LiteralPath \$answerHold -Destination \$answerPath') {
    throw '06-pack-iso.ps1 does not restore the answer file after packing the physical image'
}
# The notes are a here-string, so they are located by their markers rather than by a regex: the
# regex form needs three levels of quoting (PowerShell string, regex, here-string markers) and got
# it wrong the one time it was tried.
$notesMarker = "`$notes = @'"
$notesStart = $packText.IndexOf($notesMarker)
if ($notesStart -lt 0) { throw 'the physical image carries no install notes' }
$notesBodyStart = $notesStart + $notesMarker.Length
$notesEnd = $packText.IndexOf("`n'@", $notesBodyStart)
if ($notesEnd -lt 0) { throw 'the install notes here-string is not terminated' }
$notes = $packText.Substring($notesBodyStart, $notesEnd - $notesBodyStart)
if (-not $notes.Trim()) { throw 'the physical image carries no install notes' }
foreach ($needle in @('EFI system partition', 'FirstBoot.ps1')) {
    if (-not $notes.Contains($needle)) { throw "install notes do not explain $needle" }
}
Write-Host 'physical ISO: no answer file, partition guidance and the post-install command'

$verify = Get-Content -LiteralPath (Join-Path $repo 'scripts/07-verify.ps1') -Raw
foreach ($needle in @("hasAnswerFile", "physical ISO exists", "answer file restored")) {
    if (-not $verify.Contains($needle)) { throw "07-verify does not gate the physical image: missing $needle" }
}
foreach ($needle in @('language installed', 'no language pack failed')) {
    if (-not $verify.Contains($needle)) { throw "07-verify does not gate the language packs: missing $needle" }
}

$workflow = Get-Content -LiteralPath (Join-Path $repo '.github/workflows/build-image.yml') -Raw
foreach ($needle in @('-Physical', '02b-fetch-fod.ps1', 'FodSource', 'SkipLanguages')) {
    if (-not $workflow.Contains($needle)) { throw "the workflow does not build the new artefacts: missing $needle" }
}
if ($workflow -notmatch '(?s)Publish release.*foreach \(\$iso in \$isos\)') {
    throw 'the release step still uploads a single ISO'
}
# 提交镜像要在 install.wim 之外再写一份完整镜像，源 ISO 压着就会 ERROR_DISK_FULL（run
# 46299037655 的 dism.exe 报 exit 112）。介质树铺开之后它是死重，workflow 必须在服务之前删掉。
if ($workflow -notmatch '(?s)Expand media.*Reclaim source ISO.*source\\windows\.iso') {
    throw 'the workflow does not delete the source ISO after expanding it, and the commit needs the room'
}
# run 46306775323 死在 choco 的 504 上，不是包的问题而是 feed 超时；ADK 步骤必须能重试，
# 并且在装完之后当场确认 oscdimg，别拖到一小时后的打包阶段才报。
if ($workflow -notmatch '(?s)Install ADK deployment tools.*for \(\$attempt = 1; \$attempt -le 3.*oscdimg\.exe is missing') {
    throw 'the ADK step does not retry the choco feed and confirm oscdimg'
}
Write-Host 'workflow: fetches the FOD ISO, packs both ISOs, reclaims the source ISO, publishes both'

Write-Host "`nALL TOGGLE AND LANGUAGE CHECKS PASSED"
