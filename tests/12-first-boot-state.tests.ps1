#Requires -Version 5.1
<#
.SYNOPSIS
    Local harness for first-boot resumability, the rollback snapshot and the post-install health check.
.DESCRIPTION
    These are the parts of first boot that only matter after something went wrong: a rerun should
    skip the steps that already landed, the pre-change state should be recoverable, and a person
    should be able to ask the installed machine whether the provisioning actually stuck. Nothing here
    needs Windows; the scripts run on the target and this asserts their wiring.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$firstBoot = Get-Content -LiteralPath (Join-Path $repo 'provision/FirstBoot.ps1') -Raw

# ---- resumable state -----------------------------------------------------------------
foreach ($needle in @('provision-state.json', 'Save-ProvisionState', 'Test-StepComplete', 'Invoke-ProvisionSection')) {
    if (-not $firstBoot.Contains($needle)) {
        throw "FirstBoot.ps1 does not implement the resumable state layer: missing $needle"
    }
}
# Every expensive or irreversible section has to go through the wrapper, or a rerun repeats it.
foreach ($section in @('rollback', 'desktop', 'languages', 'winget', 'offline', 'edge', 'onedrive',
        'access', 'shell', 'powertoys', 'memory', 'network', 'tasks', 'commands', 'reinstalledApps', 'windowsUpdate')) {
    if ($firstBoot -notmatch "Invoke-ProvisionSection -Name '$section'") {
        throw "FirstBoot.ps1 does not record the '$section' section in the state file"
    }
}
Write-Host 'first boot: every section is resumable through provision-state.json'

# ---- winget readiness gate -----------------------------------------------------------
# Build 2026.12.03.31 lost its whole winget section to 80072EE7: the first logon landed before the
# NAT answered, every install failed with "Failed when opening source(s)", and the DNS error appeared
# nowhere in the summary. Waiting for a real name lookup is what turns that into a delay.
foreach ($needle in @('Wait-ForDnsReady', '[System.Net.Dns]::GetHostAddresses', 'Test-WingetSourceUsable')) {
    if (-not $firstBoot.Contains($needle)) {
        throw "FirstBoot.ps1 does not gate the winget section on DNS readiness: missing $needle"
    }
}
# The gate has to run before any winget call, not after the installs have already failed.
$dnsIndex = $firstBoot.IndexOf('Wait-ForDnsReady -WaitSeconds')
$sourceIndex = $firstBoot.IndexOf("'source', 'update'")
if ($dnsIndex -lt 0 -or $sourceIndex -lt 0 -or $dnsIndex -gt $sourceIndex) {
    throw 'the DNS readiness gate does not run before the first winget command'
}
# `source update` exits 0 while printing "Failed to update source", so the exit code cannot be the
# recovery trigger; the source is opened with a search instead.
if ($firstBoot -notmatch "source', 'reset', '--force'") {
    throw 'FirstBoot.ps1 never runs the documented source reset recovery'
}
Write-Host 'first boot: winget waits for DNS and proves the source opens before installing'

# ---- rollback snapshot ---------------------------------------------------------------
$rollbackPath = Join-Path $repo 'provision/Save-RollbackState.ps1'
if (-not (Test-Path -LiteralPath $rollbackPath)) { throw 'provision/Save-RollbackState.ps1 is missing' }
$rollback = Get-Content -LiteralPath $rollbackPath -Raw
foreach ($needle in @('services.json', 'tasks.json', 'registry.json', 'README.txt', 'Enable-ScheduledTask')) {
    if (-not $rollback.Contains($needle)) {
        throw "Save-RollbackState.ps1 does not capture the $needle state"
    }
}
# The snapshot must run before the first change, not after it.
$rollbackIndex = $firstBoot.IndexOf("Invoke-ProvisionSection -Name 'rollback'")
$desktopIndex = $firstBoot.IndexOf("Invoke-ProvisionSection -Name 'desktop'")
if ($rollbackIndex -lt 0 -or $desktopIndex -lt 0 -or $rollbackIndex -gt $desktopIndex) {
    throw 'the rollback snapshot does not run before the desktop configuration'
}
Write-Host 'first boot: rollback snapshot runs before the first change'

# ---- health check --------------------------------------------------------------------
$healthPath = Join-Path $repo 'provision/Test-Provision.ps1'
if (-not (Test-Path -LiteralPath $healthPath)) { throw 'provision/Test-Provision.ps1 is missing' }
$health = Get-Content -LiteralPath $healthPath -Raw
foreach ($needle in @('wuauserv', 'Get-ScheduledTask', 'Get-ItemProperty', 'winget list', 'Get-WinUserLanguageList')) {
    if (-not $health.Contains($needle)) {
        throw "Test-Provision.ps1 does not verify $needle"
    }
}
if ($health -notmatch 'exit 1' -or $health -notmatch 'exit 0') {
    throw 'Test-Provision.ps1 does not report drift through its exit code'
}
Write-Host 'health check: services, tasks, registry, winget and languages are read back'

# ---- health check does not report a healthy machine as drifted ------------------------
# Both of these fired on 2026.12.03.32, a machine whose provisioning was complete: Windows stores
# zh-CN as zh-Hans-CN and ja-JP as ja, so an exact tag comparison called six languages missing; and
# winget skips SystemComponent uninstall entries, so an installed WebView2 runtime read as absent.
if ($health -match '\$tags -contains \$locale') {
    throw 'Test-Provision.ps1 compares language tags as strings, which Windows canonicalises'
}
if (-not $health.Contains('Test-LocaleOnList')) {
    throw 'Test-Provision.ps1 has no canonicalisation-aware language check'
}
if (-not $health.Contains('$arpNames') -or -not $health.Contains('Microsoft.EdgeWebView2Runtime')) {
    throw 'Test-Provision.ps1 has no uninstall-entry fallback for packages winget cannot list'
}
# Get-WinUserLanguageList returns the list object, so `[string]$_.LanguageTag` joins every tag into
# one space-separated element and every language reads as missing. The inner @() is what unrolls it.
if ($health -notmatch '@\(\$_\s*\.LanguageTag\)') {
    throw 'Test-Provision.ps1 does not unroll Get-WinUserLanguageList into one tag per language'
}
Write-Host 'health check: canonicalised language tags and component packages are not false failures'

# ---- the build ships both -------------------------------------------------------------
$verify = Get-Content -LiteralPath (Join-Path $repo 'scripts/07-verify.ps1') -Raw
foreach ($script in @('Save-RollbackState.ps1', 'Test-Provision.ps1')) {
    if ($verify -notmatch [regex]::Escape("$script embedded")) {
        throw "07-verify.ps1 does not assert that $script shipped"
    }
}
Write-Host 'build: both scripts are embedded and checked'

Write-Host "`nALL FIRST-BOOT STATE CHECKS PASSED"
