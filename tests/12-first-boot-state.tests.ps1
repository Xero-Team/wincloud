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

# ---- survives a restart ---------------------------------------------------------------
# FirstLogonCommands fire once and the answer file's autologon used to be spent by them. Windows
# Update stays reachable until the last step and restarts the machine when it has updates ready;
# 2026.12.03.33 was restarted twice mid-run and provisioning never finished. The run now registers a
# logon task for itself, and the answer file keeps autologon available for more than one logon.
foreach ($needle in @('wincloud-firstboot-resume', 'New-ScheduledTaskTrigger -AtLogOn', 'Unregister-ScheduledTask')) {
    if (-not $firstBoot.Contains($needle)) {
        throw "FirstBoot.ps1 does not carry an interrupted run across a restart: missing $needle"
    }
}
# Two runs writing provision-state.json at once would lose a section; the task can fire while the
# original run is still working.
if (-not $firstBoot.Contains('Global\wincloud-firstboot')) {
    throw 'FirstBoot.ps1 has no single-instance guard, so a resumed logon can run beside the original'
}
# A task registered without a principal runs with a limited token, and almost every section needs
# administrator rights: the resumed run would log in and accomplish nothing.
$principalIndex = $firstBoot.IndexOf('New-ScheduledTaskPrincipal')
$registerIndex = $firstBoot.IndexOf('Register-ScheduledTask -TaskName $ResumeTaskName')
if ($principalIndex -lt 0 -or $registerIndex -lt 0 -or $principalIndex -gt $registerIndex) {
    throw 'the resume task is registered without an explicit principal, so it inherits a limited token'
}
if ($firstBoot.Substring($principalIndex, $registerIndex - $principalIndex) -notmatch '-RunLevel Highest') {
    throw 'the resume task has no elevated principal, so the resumed run cannot change anything'
}
# The policy has to be written before the first section, not with the final disable.
$policyIndex = $firstBoot.IndexOf('NoAutoRebootWithLoggedOnUsers')
$firstSectionIndex = $firstBoot.IndexOf("Invoke-ProvisionSection -Name 'rollback'")
if ($policyIndex -lt 0 -or $firstSectionIndex -lt 0 -or $policyIndex -gt $firstSectionIndex) {
    throw 'the automatic restart is only suppressed after provisioning has already started changing things'
}
# New-Item -Force on an existing registry key wipes its values in Windows PowerShell 5.1, so an
# unguarded recreate of the AU key deletes the NoAutoUpdate and AUOptions that the final Windows
# Update step writes - measured on 2026.12.04.34, where a resumed run lost both.
if ($firstBoot -notmatch 'if \(-not \(Test-Path -LiteralPath \$auKey\)\)') {
    throw 'the AU key is recreated without checking whether it exists, which deletes the policies written later'
}
$guardIndex = $firstBoot.IndexOf('Test-Path -LiteralPath $auKey')
$recreateIndex = $firstBoot.IndexOf('New-Item -Path $auKey -Force')
if ($guardIndex -lt 0 -or $recreateIndex -lt 0 -or $guardIndex -gt $recreateIndex) {
    throw 'the AU key guard does not come before the key is created'
}
$answer = Get-Content -LiteralPath (Join-Path $repo 'assets/autounattend.xml') -Raw
if ($answer -notmatch '<LogonCount>(\d+)</LogonCount>') {
    throw 'the answer file has no LogonCount'
}
if ([int]$Matches[1] -le 1) {
    throw "the answer file allows $($Matches[1]) autologon, so a restart lands on the logon screen and nothing resumes"
}
Write-Host 'first boot: an interrupted run resumes at the next logon'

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
