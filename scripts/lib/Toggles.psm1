#Requires -Version 5.1
<#
.SYNOPSIS
    Turns a preset's per-item switches and named combinations into one final enabled state.
.DESCRIPTION
    Every rule in a preset is individually switchable, and presets compose those switches from named
    groups. The alternative - editing the rule in place - loses the fact that a build temporarily
    needed something off, and makes two presets diverge by hand instead of by a one-line selection.

    Selectors name a rule without requiring an `id:` on every one of them:

      appx:<DisplayName or wildcard>          appx:Microsoft.Bing*
      feature:<name>                          feature:WorkFolders-Client
      capability:<name or wildcard>           capability:Language.Basic~~~zh-CN~
      registry:<hive>/<key>[\<value name>]     registry:system/ControlSet001\Services\SysMain\Start
      path:<pruned path>                      path:Windows\Web\Wallpaper
      winget:<id>                             winget:Microsoft.PowerToys
      offline:<entry name>                    offline:rammap
      command:<text>                          command:*reagentc*

    A rule that also declares `id: xyz` can be named as `id:xyz`, which survives a rename of the
    underlying registry value or package.

    `risk:<safe|balanced|risky>` is the one selector family that is not derived from a rule's
    identity: it names every rule that declares that risk, so a group can be written as "everything
    with a real cost" instead of a hand-maintained id list that drifts away from the rules it
    describes. The risk a rule declares is validated, because a typo would otherwise leave the rule
    outside every risk-based group with no error at all.

    Precedence, lowest first: the rule's own `enabled`, then each active profile's groups in the
    order they are listed, then `toggles.enable`, then `toggles.disable`. Within one profile the
    later group wins, so a profile can enable a range and then carve an exception out of it.

    A selector that matches nothing is an error. A typo in a switch that silently does nothing is
    the same failure mode this repository rejects for preset rules: it looks configured and is not.
#>
Set-StrictMode -Version Latest

# The levels mean what they say about the target machine, not about how scary the name looks:
# `safe` is "no user-visible loss", `balanced` is "a feature stops working", `risky` is "something
# a person depends on stops working". A rule with no `risk:` is simply unclassified, and is
# deliberately not matched by any `risk:` selector.
$script:ToggleRiskLevels = @('safe', 'balanced', 'risky')

# Every switchable rule is a map whose keys are read by 04, FirstBoot or this module. A misspelled
# key is silent otherwise: `enalbed: false` leaves the rule enabled and the build passes, which is
# the same "looks configured but is not" failure this repository rejects for selector typos. The
# allowed set is per section because a registry rule and an appx rule share almost nothing.
$script:ToggleAllowedKeys = @{
    appx          = @('id', 'match', 'enabled', 'reason', 'risk', 'gain', 'cost', 'firstBoot')
    features      = @('name', 'enabled', 'reason', 'risk', 'gain', 'cost')
    capabilities  = @('name', 'enabled', 'reason', 'risk', 'gain', 'cost')
    registry      = @('id', 'hive', 'key', 'name', 'type', 'value', 'enabled', 'reason', 'risk', 'gain', 'cost')
    path          = @()
    winget        = @('id', 'scope', 'enabled', 'reason', 'risk', 'gain', 'cost')
    offline       = @('name', 'url', 'file', 'path', 'sha256', 'args', 'run', 'extract', 'enabled', 'reason', 'risk', 'gain', 'cost')
    commands      = @('run', 'retries', 'retryDelaySeconds', 'enabled', 'reason', 'risk', 'gain', 'cost')
    tasks         = @()
    windowsUpdate = @('name', 'enabled', 'reason', 'risk', 'gain', 'cost')
}

function Assert-ToggleRuleKeys {
    param(
        [Parameter(Mandatory)][string]$Section,
        [AllowNull()]$Rule,
        [Parameter(Mandatory)][string]$Selector
    )
    # Scalar sections (a task path, a pruned path) and scalar winget entries have no keys to check.
    if ($null -eq $Rule -or $Rule -is [string] -or $Rule -isnot [System.Collections.IDictionary]) { return }
    if (-not $script:ToggleAllowedKeys.ContainsKey($Section)) { return }
    $allowed = @($script:ToggleAllowedKeys[$Section])
    foreach ($key in @($Rule.Keys)) {
        if ($allowed -notcontains [string]$key) {
            throw "rule '$Selector' has unknown key '$key' in section '$Section'; allowed: $($allowed -join ', ')"
        }
    }
}

function Test-ToggleProperty {
    param(
        [AllowNull()]$Object,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $Object) { return $false }
    if ($Object -is [System.Collections.IDictionary]) { return (@($Object.Keys) -contains $Name) }
    return (@($Object.PSObject.Properties.Name) -contains $Name)
}

function Get-ToggleProperty {
    param(
        [AllowNull()]$Object,
        [Parameter(Mandatory)][string]$Name
    )
    if (-not (Test-ToggleProperty -Object $Object -Name $Name)) { return $null }
    return $Object[$Name]
}

function Get-ToggleSection {
    param($Preset, [string]$Name)
    $value = Get-ToggleProperty -Object $Preset -Name $Name
    # Leading comma keeps an absent section an empty array instead of $null.
    if ($null -eq $value) { return , @() }
    return , @($value)
}

<#
    Canonical selector for one rule. Callers pass the same section name the preset uses, so the
    selector a build report prints is the selector a reader can paste into `toggles.disable`.
#>
function Get-ToggleSelector {
    param(
        [Parameter(Mandatory)][string]$Section,
        [Parameter(Mandatory)]$Item
    )
    switch ($Section) {
        'appx' {
            $name = if (Test-ToggleProperty $Item 'id') { [string]$Item['id'] } else { [string]$Item['match'] }
            return "appx:$name"
        }
        'features' { return "feature:$([string]$Item['name'])" }
        'capabilities' { return "capability:$([string]$Item['name'])" }
        'registry' {
            $hive = ([string]$Item['hive']).ToLowerInvariant()
            $path = "$hive/$([string]$Item['key'])"
            if (Test-ToggleProperty $Item 'name') { $path = "$path\$([string]$Item['name'])" }
            return "registry:$path"
        }
        'path' { return "path:$([string]$Item)" }
        'winget' {
            $id = if ($Item -is [string]) { [string]$Item } else { [string]($Item['id']) }
            return "winget:$id"
        }
        'offline' { return "offline:$([string]$Item['name'])" }
        'commands' {
            # A command is either the text itself or an object carrying retry options; the selector
            # stays the text so `command:*reagentc*` keeps matching either form.
            $text = if ($Item -is [string]) { [string]$Item } else { [string]$Item['run'] }
            return "command:$text"
        }
        'tasks' { return "task:$([string]$Item)" }
        # provision.windowsUpdate is one map rather than a list; its `name` is the switch, so a
        # profile can turn the final first-boot disable off without editing the map's values.
        'windowsUpdate' { return "windowsUpdate:$([string]$Item['name'])" }
        default { throw "Get-ToggleSelector does not know section '$Section'" }
    }
}

<#
    Flattens every switchable rule into one list. The order is the order the sections appear in the
    preset, which is also the order the report lists them in.
#>
function Get-ToggleItems {
    param([Parameter(Mandatory)]$Preset)

    $items = New-Object System.Collections.ArrayList
    $add = {
        param([string]$Section, $Rule)
        $selector = Get-ToggleSelector -Section $Section -Item $Rule
        Assert-ToggleRuleKeys -Section $Section -Rule $Rule -Selector $selector
        $id = if (Test-ToggleProperty $Rule 'id') { [string]$Rule['id'] } else { '' }
        $enabled = $true
        if (Test-ToggleProperty $Rule 'enabled') { $enabled = [bool]$Rule['enabled'] }
        $risk = ''
        if (Test-ToggleProperty $Rule 'risk') { $risk = ([string]$Rule['risk']).ToLowerInvariant() }
        if ($risk -and ($script:ToggleRiskLevels -notcontains $risk)) {
            throw "rule '$selector' declares risk '$risk'; expected one of: $($script:ToggleRiskLevels -join ', ')"
        }
        [void]$items.Add([pscustomobject]@{
            section  = $Section
            selector = $selector
            id       = $id
            enabled  = $enabled
            explicit = (Test-ToggleProperty $Rule 'enabled')
            risk     = $risk
            # gain/cost are the structured form of what the preset otherwise only says in a comment.
            # They travel into report/service.json and manifest.json so the shipped artefact carries
            # the tradeoff next to the change instead of leaving it in the repository.
            gain     = if (Test-ToggleProperty $Rule 'gain') { [string]$Rule['gain'] } else { '' }
            cost     = if (Test-ToggleProperty $Rule 'cost') { [string]$Rule['cost'] } else { '' }
            reason   = if (Test-ToggleProperty $Rule 'reason') { [string]$Rule['reason'] } else { '' }
            rule     = $Rule
        })
    }

    foreach ($section in @('appx', 'features', 'capabilities', 'registry')) {
        foreach ($rule in (Get-ToggleSection $Preset $section)) {
            if ($null -eq $rule) { continue }
            & $add $section $rule
        }
    }

    $image = Get-ToggleProperty -Object $Preset -Name 'image'
    foreach ($rule in (Get-ToggleSection $image 'removePaths')) {
        if ($null -eq $rule) { continue }
        & $add 'path' $rule
    }

    $provision = Get-ToggleProperty -Object $Preset -Name 'provision'
    foreach ($section in @('winget', 'offline', 'commands', 'tasks')) {
        foreach ($rule in (Get-ToggleSection $provision $section)) {
            if ($null -eq $rule) { continue }
            & $add $section $rule
        }
    }
    # The final Windows Update disable is a map, not a rule list. It still travels through the same
    # switch machinery so `stock-like` can keep the update client reachable with one line.
    $windowsUpdate = Get-ToggleProperty -Object $provision -Name 'windowsUpdate'
    if ($null -ne $windowsUpdate) { & $add 'windowsUpdate' $windowsUpdate }

    $seen = @{}
    foreach ($item in $items) {
        if ($seen.ContainsKey($item.selector)) {
            throw "two rules share the switch '$($item.selector)'; rename one or give the other an id"
        }
        $seen[$item.selector] = $true
    }
    return , $items.ToArray()
}

function Get-ToggleMatches {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()]$Items,
        [Parameter(Mandatory)][string]$Selector
    )
    # `risk:` names a set rather than one rule, so it is exact-matched against the declared level
    # instead of being globbed: `risk:risky` must never quietly also mean `risk:risky-ish`.
    if ($Selector.StartsWith('risk:', [System.StringComparison]::OrdinalIgnoreCase)) {
        $wanted = $Selector.Substring(5).ToLowerInvariant()
        if ($script:ToggleRiskLevels -notcontains $wanted) {
            throw "risk selector '$Selector' names an unknown level; expected one of: $($script:ToggleRiskLevels -join ', ')"
        }
        return @($Items | Where-Object { $_.risk -eq $wanted })
    }
    return @($Items | Where-Object {
            ($_.selector -like $Selector) -or ($_.id -and (('id:' + $_.id) -like $Selector))
        })
}

<#
    Expands a group into enable/disable steps. A group may be a plain list (everything listed is
    turned on) or a map with `enable` and `disable` lists, which is what lets a profile enable a
    whole range and carve an exception back out of it.
#>
function Get-ToggleGroupSteps {
    param([Parameter(Mandatory)]$Group, [Parameter(Mandatory)][string]$Label)

    $enable = @()
    $disable = @()
    if ($Group -is [System.Collections.IDictionary] -and -not ($Group.Keys | Where-Object { $_ -isnot [string] })) {
        $hasLists = (Test-ToggleProperty $Group 'enable') -or (Test-ToggleProperty $Group 'disable')
        if ($hasLists) {
            $enable = @(Get-ToggleProperty $Group 'enable' | Where-Object { $_ })
            $disable = @(Get-ToggleProperty $Group 'disable' | Where-Object { $_ })
        }
    }
    if ($enable.Count -eq 0 -and $disable.Count -eq 0) { $enable = @($Group | Where-Object { $_ }) }

    $steps = New-Object System.Collections.ArrayList
    foreach ($selector in $enable) {
        [void]$steps.Add([pscustomobject]@{ label = $Label; selector = [string]$selector; target = $true })
    }
    foreach ($selector in $disable) {
        [void]$steps.Add([pscustomobject]@{ label = $Label; selector = [string]$selector; target = $false })
    }
    return , $steps.ToArray()
}

<#
    Builds the resolution object. Callers keep the object and ask Test-ToggleEnabled per rule, so
    the expensive part happens once even though a build consults it hundreds of times.
#>
function New-ToggleResolution {
    param([Parameter(Mandatory)]$Preset)

    $items = Get-ToggleItems -Preset $Preset
    $state = @{}
    $decidedBy = @{}
    foreach ($item in $items) {
        $state[$item.selector] = $item.enabled
        $decidedBy[$item.selector] = if ($item.explicit) { 'rule:enabled' } else { 'rule:default' }
    }

    $toggles = Get-ToggleProperty -Object $Preset -Name 'toggles'
    $groups = Get-ToggleProperty -Object $toggles -Name 'groups'
    $profiles = Get-ToggleProperty -Object $toggles -Name 'profiles'
    $active = @(Get-ToggleProperty -Object $toggles -Name 'active' | Where-Object { $_ })

    $steps = New-Object System.Collections.ArrayList
    foreach ($profileName in $active) {
        if (-not $profiles -or -not (Test-ToggleProperty $profiles $profileName)) {
            throw "toggles.active names '$profileName', which is not declared under toggles.profiles"
        }
        foreach ($entry in @($profiles[$profileName])) {
            if (-not $entry) { continue }
            if ($groups -and (Test-ToggleProperty $groups $entry)) {
                foreach ($step in (Get-ToggleGroupSteps -Group $groups[$entry] -Label "group:$entry")) {
                    [void]$steps.Add($step)
                }
                continue
            }
            # A profile entry that is not a group name is treated as a selector, which keeps a
            # one-off exception from needing a group of its own.
            [void]$steps.Add([pscustomobject]@{ label = "profile:$profileName"; selector = [string]$entry; target = $true })
        }
    }
    foreach ($selector in @(Get-ToggleProperty -Object $toggles -Name 'enable' | Where-Object { $_ })) {
        [void]$steps.Add([pscustomobject]@{ label = 'toggles.enable'; selector = [string]$selector; target = $true })
    }
    foreach ($selector in @(Get-ToggleProperty -Object $toggles -Name 'disable' | Where-Object { $_ })) {
        [void]$steps.Add([pscustomobject]@{ label = 'toggles.disable'; selector = [string]$selector; target = $false })
    }

    $matched = @{}
    foreach ($step in $steps) {
        # The @() is load-bearing: a function that returns an empty array yields $null, and
        # strict mode makes $null.Count a terminating error rather than 0.
        $hits = @(Get-ToggleMatches -Items $items -Selector $step.selector)
        if ($hits.Count -eq 0) {
            throw "toggle selector '$($step.selector)' ($($step.label)) matches no rule in this preset"
        }
        $matched[$step.selector] = $hits.Count
        foreach ($hit in $hits) {
            $state[$hit.selector] = [bool]$step.target
            $decidedBy[$hit.selector] = $step.label
        }
    }

    return [pscustomobject]@{
        items    = $items
        state    = $state
        decidedBy = $decidedBy
        steps    = @($steps.ToArray())
        active   = @($active)
        matched  = $matched
    }
}

function Test-ToggleEnabled {
    param(
        [Parameter(Mandatory)]$Resolution,
        [Parameter(Mandatory)][string]$Section,
        [Parameter(Mandatory)]$Item
    )
    $selector = Get-ToggleSelector -Section $Section -Item $Item
    if ($Resolution.state.ContainsKey($selector)) { return [bool]$Resolution.state[$selector] }
    return $true
}

function Get-ToggleDecision {
    param(
        [Parameter(Mandatory)]$Resolution,
        [Parameter(Mandatory)][string]$Section,
        [Parameter(Mandatory)]$Item
    )
    $selector = Get-ToggleSelector -Section $Section -Item $Item
    if ($Resolution.decidedBy.ContainsKey($selector)) { return [string]$Resolution.decidedBy[$selector] }
    return ''
}

<#
    One row per switch, for report/toggles.json. This is the list a reader needs to know what to put
    in toggles.disable; deriving it by hand from a 700-line preset is not reasonable.
#>
function Get-ToggleReport {
    param([Parameter(Mandatory)]$Resolution)
    return @($Resolution.items | ForEach-Object {
            [pscustomobject]@{
                switch   = $_.selector
                id       = if ($_.id) { $_.id } else { $null }
                section  = $_.section
                enabled  = [bool]$Resolution.state[$_.selector]
                decidedBy = [string]$Resolution.decidedBy[$_.selector]
                risk     = if ($_.risk) { $_.risk } else { $null }
                gain     = if ($_.gain) { $_.gain } else { $null }
                cost     = if ($_.cost) { $_.cost } else { $null }
                reason   = if ($_.reason) { $_.reason } else { $null }
            }
        })
}

Export-ModuleMember -Function Test-ToggleProperty, Get-ToggleProperty, Get-ToggleSection,
    Get-ToggleSelector, Get-ToggleItems, Get-ToggleMatches, Get-ToggleGroupSteps,
    New-ToggleResolution, Test-ToggleEnabled, Get-ToggleDecision, Get-ToggleReport
