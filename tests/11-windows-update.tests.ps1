#Requires -Version 5.1
<#
.SYNOPSIS
    Local harness for the permanent Windows Update disable at the end of first boot.
.DESCRIPTION
    Windows Update has to stay reachable while the language packs and the re-registered appx
    packages arrive, and has to be gone afterwards. These checks pin both halves: the switch that
    decides it, the order FirstBoot runs it in, and the entry points the script closes. Nothing
    here needs Windows; the script's behaviour on a live machine is exercised by the first boot.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force
Import-Module (Join-Path $repo 'scripts/lib/Toggles.psm1') -Force

$preset = Read-Preset -Path (Join-Path $repo 'presets/pro.yaml')
$resolved = New-ToggleResolution -Preset $preset

# ---- the switch ----------------------------------------------------------------------
# A missing map would make FirstBoot skip the step without saying so, which is the same "looks
# configured but is not" failure the toggle layer rejects everywhere else.
if (-not $preset['provision'] -or -not ($preset['provision'].Keys -contains 'windowsUpdate')) {
    throw 'the preset has no provision.windowsUpdate section'
}
$windowsUpdate = $preset['provision']['windowsUpdate']
if ([string]$windowsUpdate['name'] -ne 'disableAtEnd') {
    throw "provision.windowsUpdate.name is '$($windowsUpdate['name'])', expected disableAtEnd"
}
if (-not (Test-ToggleEnabled -Resolution $resolved -Section 'windowsUpdate' -Item $windowsUpdate)) {
    throw 'the default profile switches the permanent disable off'
}
# stock-like is the "compare against the original" profile: it has to keep the client reachable.
$stock = @{} + $preset
$stockToggles = @{} + $preset['toggles']
$stockToggles['active'] = @('stock-like')
$stock['toggles'] = $stockToggles
$stockResolved = New-ToggleResolution -Preset $stock
if (Test-ToggleEnabled -Resolution $stockResolved -Section 'windowsUpdate' -Item $windowsUpdate) {
    throw 'stock-like does not keep Windows Update reachable'
}
$keep = $preset['toggles']['groups']['keep-windows-update']
if (-not (@($keep['disable']) -contains 'windowsUpdate:disableAtEnd')) {
    throw 'keep-windows-update does not switch the first-boot disable off'
}
Write-Host 'windows update: on by default, off in stock-like'

# ---- FirstBoot order -----------------------------------------------------------------
# The disable must come after the re-installed appx pass: that pass needs Windows Update to have
# finished delivering its newer builds. Anything earlier leaves the machine half-configured.
$firstBoot = Get-Content -LiteralPath (Join-Path $repo 'provision/FirstBoot.ps1') -Raw
$reinstalledIndex = $firstBoot.IndexOf('Remove-ReinstalledApps.ps1')
$updateIndex = $firstBoot.IndexOf('Disable-WindowsUpdate.ps1')
if ($reinstalledIndex -lt 0) { throw 'FirstBoot no longer runs Remove-ReinstalledApps.ps1' }
if ($updateIndex -lt 0) { throw 'FirstBoot does not run Disable-WindowsUpdate.ps1' }
if ($updateIndex -lt $reinstalledIndex) {
    throw 'Disable-WindowsUpdate.ps1 runs before the re-installed appx pass'
}
if ($firstBoot -notmatch 'config\.windowsUpdate\.disableAtEnd') {
    throw 'FirstBoot does not gate the disable on the resolved switch'
}
Write-Host 'first boot: re-installed appx pass, then the permanent disable'

# ---- the script closes every entry point --------------------------------------------
$scriptPath = Join-Path $repo 'provision/Disable-WindowsUpdate.ps1'
if (-not (Test-Path -LiteralPath $scriptPath)) {
    throw 'provision/Disable-WindowsUpdate.ps1 is missing: nothing turns the update client off'
}
$disableScript = Get-Content -LiteralPath $scriptPath -Raw
foreach ($service in @('wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'DoSvc')) {
    if ($disableScript -notmatch [regex]::Escape($service)) {
        throw "Disable-WindowsUpdate.ps1 does not disable $service"
    }
}
foreach ($policy in @('NoAutoUpdate', 'AUOptions', 'DisableWindowsUpdateAccess', 'SetDisableUXWUAccess')) {
    if ($disableScript -notmatch [regex]::Escape($policy)) {
        throw "Disable-WindowsUpdate.ps1 does not write the $policy policy"
    }
}
foreach ($folder in @('WindowsUpdate', 'UpdateOrchestrator', 'WaaSMedic', 'InstallService')) {
    if ($disableScript -notmatch [regex]::Escape($folder)) {
        throw "Disable-WindowsUpdate.ps1 does not cover the $folder scheduled tasks"
    }
}
# A zero exit code from sc.exe or Set-ItemProperty is not evidence; both are read back.
foreach ($needle in @('Get-ItemProperty', "Name 'Start'", 'Disable-ScheduledTask', 'Get-ScheduledTask')) {
    if (-not $disableScript.Contains($needle)) {
        throw "Disable-WindowsUpdate.ps1 lost the readback step: missing $needle"
    }
}
if ($disableScript -notmatch 'exit 1' -or $disableScript -notmatch 'exit 0') {
    throw 'Disable-WindowsUpdate.ps1 does not report failure through its exit code'
}
Write-Host 'windows update: services, policies and tasks are closed and read back'

# ---- protected tasks -----------------------------------------------------------------
# Ten of the WindowsUpdate/UpdateOrchestrator tasks deny write access to Administrators, so the
# elevated pass reports "Access is denied" and leaves them enabled - and an enabled task starts a
# stopped service again. Build 2026.12.03.31 hit exactly that: 11 disabled, 10 refused. Running the
# same script once as SYSTEM closed all 14 in those two folders, so the script escalates for itself.
foreach ($needle in @('$isSystem', "UserId 'SYSTEM'", 'ServiceAccount', 'NoEscalation', 'Register-ScheduledTask')) {
    if (-not $disableScript.Contains($needle)) {
        throw "Disable-WindowsUpdate.ps1 does not retry protected tasks as SYSTEM: missing $needle"
    }
}
# The escalation may only fire after the elevated pass already failed, or every run pays for a task.
$failureCheck = $disableScript.IndexOf('$taskFailures.Count -gt 0 -and -not $isSystem')
if ($failureCheck -lt 0) {
    throw 'Disable-WindowsUpdate.ps1 escalates to SYSTEM even when no task was refused'
}
Write-Host 'windows update: protected tasks are retried once as SYSTEM'

# ---- the build carries the decision into the image ---------------------------------
$service = Get-Content -LiteralPath (Join-Path $repo 'scripts/04-service-image.ps1') -Raw
foreach ($needle in @('windowsUpdate', 'disableAtEnd')) {
    if (-not $service.Contains($needle)) {
        throw "04-service-image.ps1 does not export provision.windowsUpdate into provision.json: missing $needle"
    }
}
$verify = Get-Content -LiteralPath (Join-Path $repo 'scripts/07-verify.ps1') -Raw
if ($verify -notmatch 'Disable-WindowsUpdate\.ps1 embedded') {
    throw '07-verify.ps1 does not assert that Disable-WindowsUpdate.ps1 shipped'
}
Write-Host 'build: provision.json carries the switch and 07-verify checks the script'

Write-Host "`nALL WINDOWS UPDATE CHECKS PASSED"
