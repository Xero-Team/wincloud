#Requires -Version 5.1
<#
.SYNOPSIS
    Reads the installed machine back and reports where it drifted from provision.json.
.DESCRIPTION
    The build proves what is inside the image; this is the other half, after first boot. It checks
    the state the provision scripts were supposed to leave behind - service start types, scheduled
    task states, per-user registry values, installed winget packages and the language list - and
    prints one PASS/FAIL line per item.

    It is read-only and safe to run at any time. Exit code 1 means at least one item drifted; the
    output names it so the fix is visible without opening Provision.log.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json'
)

$ErrorActionPreference = 'Continue'

$failures = New-Object System.Collections.ArrayList
function Add-HealthCheck {
    param([string]$Name, [bool]$Passed, [string]$Detail = '')
    $status = if ($Passed) { 'PASS' } else { 'FAIL' }
    $line = '[{0}] {1}{2}' -f $status, $Name, $(if ($Detail) { " - $Detail" } else { '' })
    Write-Host $line
    if (-not $Passed) { [void]$failures.Add($Name) }
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-Host "[FAIL] provision.json not found: $ConfigPath"
    exit 1
}
$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json

# ---- Windows Update ------------------------------------------------------------------
if ($config.windowsUpdate -and $config.windowsUpdate.disableAtEnd) {
    foreach ($name in @('wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'DoSvc')) {
        $service = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (-not $service) {
            Add-HealthCheck "service $name absent" -Passed $true -Detail 'not present on this build'
            continue
        }
        Add-HealthCheck "service $name disabled" -Passed ($service.StartType -eq 'Disabled') -Detail "startType=$($service.StartType)"
    }
    $policies = @(
        @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'; Name = 'NoAutoUpdate' },
        @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'; Name = 'AUOptions' },
        @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'; Name = 'DisableWindowsUpdateAccess' },
        @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'; Name = 'SetDisableUXWUAccess' }
    )
    foreach ($policy in $policies) {
        $actual = (Get-ItemProperty -LiteralPath $policy.Path -Name $policy.Name -ErrorAction SilentlyContinue).($policy.Name)
        Add-HealthCheck "policy $($policy.Name)" -Passed ($null -ne $actual) -Detail "value=$actual"
    }
}

# ---- scheduled tasks -----------------------------------------------------------------
$disabledTasks = 0
$presentTasks = 0
foreach ($taskName in @($config.tasks)) {
    if (-not $taskName) { continue }
    $taskPath = Split-Path -Parent $taskName
    $taskLeaf = Split-Path -Leaf $taskName
    $task = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskLeaf -ErrorAction SilentlyContinue
    if (-not $task) { continue }
    $presentTasks++
    if ($task.State -eq 'Disabled') { $disabledTasks++ }
    Add-HealthCheck "task disabled: $taskName" -Passed ($task.State -eq 'Disabled') -Detail "state=$($task.State)"
}
Write-Host "tasks: $disabledTasks disabled, $presentTasks present"

# ---- feature services ----------------------------------------------------------------
foreach ($feature in @($config.features)) {
    if (-not $feature -or -not $feature.services) { continue }
    foreach ($entry in @($feature.services)) {
        if (-not $entry.name) { continue }
        $service = Get-Service -Name ([string]$entry.name) -ErrorAction SilentlyContinue
        if (-not $service) {
            Add-HealthCheck "feature service $($entry.name)" -Passed $false -Detail 'not installed'
            continue
        }
        $expected = if ($entry.start) { [string]$entry.start } else { 'Automatic' }
        Add-HealthCheck "feature service $($entry.name) is $expected" -Passed ($service.StartType -eq $expected) -Detail "startType=$($service.StartType)"
    }
}

# ---- per-user registry ---------------------------------------------------------------
foreach ($rule in @($config.registry)) {
    if (-not $rule) { continue }
    $keyPath = 'HKCU:\' + [string]$rule.key
    $valueName = if ($rule.PSObject.Properties['name']) { [string]$rule.name } else { '' }
    $actual = $null
    if (Test-Path -LiteralPath $keyPath) {
        $actual = if ($valueName) {
            (Get-ItemProperty -LiteralPath $keyPath -Name $valueName -ErrorAction SilentlyContinue).$valueName
        } else {
            (Get-ItemProperty -LiteralPath $keyPath -ErrorAction SilentlyContinue).'(default)'
        }
    }
    $expected = [string]$rule.value
    $passed = ($null -ne $actual) -and ([string]$actual -eq $expected)
    Add-HealthCheck "registry $($rule.key)\$valueName" -Passed $passed -Detail "expected=$expected actual=$actual"
}

# ---- winget packages -----------------------------------------------------------------
# winget reads the uninstall keys and skips the entries that mark themselves SystemComponent, so a
# package Windows installs as a component is invisible to `winget list` while it is present and
# working. WebView2 is one: 2026.12.03.32 carried 158.0.4370.45 on disk and in the uninstall key,
# and `winget list --id Microsoft.EdgeWebView2Runtime` answered "No installed package found".
# Those are confirmed by the display name their own installer registers instead of being dropped.
$arpNames = @{
    'Microsoft.EdgeWebView2Runtime' = 'Microsoft Edge WebView2 Runtime'
}

$wingetPackages = @($config.winget | Where-Object { $_ })
if ($wingetPackages.Count -gt 0) {
    $winget = (Get-Command winget.exe -ErrorAction SilentlyContinue).Source
    if (-not $winget) {
        Add-HealthCheck 'winget available' -Passed $false -Detail 'winget.exe not found'
    } else {
        foreach ($package in $wingetPackages) {
            $id = if ($package -is [string]) { [string]$package } else { [string]$package.id }
            # One retry: winget occasionally answers "No installed package found" for a package that
            # is installed, and on 2026.12.04.34 the same run reported a different package missing
            # each time while every one of them answered three times in a row afterwards.
            $installed = $false
            for ($try = 1; $try -le 2 -and -not $installed; $try++) {
                $output = & $winget list --id $id --exact --accept-source-agreements --disable-interactivity 2>&1
                $text = ($output -join "`n")
                $installed = ($LASTEXITCODE -eq 0) -and ($text -notmatch 'No installed package found')
            }
            $detail = if ($installed) { '' } else { 'not found in winget list' }

            if (-not $installed -and $arpNames.ContainsKey($id)) {
                $entry = @(
                    Get-ItemProperty -ErrorAction SilentlyContinue -Path @(
                        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
                        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
                    ) | Where-Object { $_.DisplayName -eq $arpNames[$id] }
                ) | Select-Object -First 1
                if ($entry) {
                    $installed = $true
                    $detail = "uninstall entry: $($entry.DisplayVersion)"
                }
            }

            Add-HealthCheck "winget package $id installed" -Passed $installed -Detail $detail
        }
    }
}

# ---- languages -----------------------------------------------------------------------
# Windows stores the canonical form of a tag rather than the one it was given: zh-CN comes back as
# zh-Hans-CN and ja-JP as ja. Comparing the configured locale against the stored tag as a string
# reported six healthy languages as missing on 2026.12.03.32. The language subtag has to agree, and
# so does a region when both sides name one, which still keeps zh-TW from satisfying zh-CN.
function Test-LocaleOnList {
    param([Parameter(Mandatory)][string]$Locale, [Parameter(Mandatory)][string[]]$Tags)

    $want = $Locale -split '-'
    $wantRegion = @($want | Select-Object -Skip 1 | Where-Object { $_ -match '^[A-Z]{2}$' })
    foreach ($tag in $Tags) {
        $have = $tag -split '-'
        if ($have[0] -ne $want[0]) { continue }
        $haveRegion = @($have | Select-Object -Skip 1 | Where-Object { $_ -match '^[A-Z]{2}$' })
        if ($wantRegion.Count -gt 0 -and $haveRegion.Count -gt 0 -and $wantRegion[0] -ne $haveRegion[0]) { continue }
        return $true
    }
    return $false
}

if ($config.languages -and $config.languages.install) {
    # Get-WinUserLanguageList returns the list object itself, not one object per language. Inside the
    # ForEach-Object, `$_.LanguageTag` then member-enumerates into an array, and casting that array
    # to [string] joins it with spaces - so $tags held the single element
    # "en-US zh-Hans-CN ja ko fr-FR de-DE ru" and no comparison could ever match. Unrolling twice is
    # what makes it one element per language.
    $tags = @(Get-WinUserLanguageList | ForEach-Object { @($_.LanguageTag) } | ForEach-Object { [string]$_ })
    foreach ($entry in @($config.languages.install)) {
        if (-not $entry -or -not $entry.locale) { continue }
        $locale = [string]$entry.locale
        Add-HealthCheck "language $locale on the user list" -Passed (Test-LocaleOnList -Locale $locale -Tags $tags) `
            -Detail ($tags -join ', ')
    }
}

# ---- result --------------------------------------------------------------------------
Write-Host ''
if ($failures.Count -gt 0) {
    Write-Host "$($failures.Count) check(s) failed"
    exit 1
}
Write-Host 'all provision checks passed'
exit 0
