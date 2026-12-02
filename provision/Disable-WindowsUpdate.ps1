#Requires -Version 5.1
<#
.SYNOPSIS
    Permanently turns Windows Update off once the first-boot steps no longer need it.
.DESCRIPTION
    Windows Update has to stay reachable while first boot runs: the language packs are Features on
    Demand with no payload in the image, and the appx packages that Windows Update re-registers are
    removed only after it has finished delivering them. Disabling the service at build time made
    those steps fail, so the switch is flipped here instead - after winget, after the re-installed
    appx pass, as the last thing FirstBoot does.

    "Permanently" means every documented entry point is closed, not just the service:

      * wuauserv, UsoSvc, WaaSMedicSvc and DoSvc are stopped and set to Start=4. WaaSMedicSvc is
        the remediation service that otherwise turns the other three back on.
      * The AU policies that the build-time `wu-*` rules use are written online, plus the UX access
        policies that hide the update page.
      * Every Windows Update and Update Orchestrator scheduled task is disabled, because a task can
        start a stopped service.

    The script reads every value back instead of trusting the exit code, the same standard the build
    applies to its offline writes. A machine that is already in this state costs a few queries.

    Every message goes to stdout in English: FirstBoot captures it into
    C:\Windows\Logs\Provision.log. Exit code 1 means at least one entry point is still reachable.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'

function Write-UpdateLog {
    param([string]$Message)
    Write-Output $Message
}

# ---- services -----------------------------------------------------------------------
$services = @('wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'DoSvc')
$serviceFailures = New-Object System.Collections.ArrayList

foreach ($name in $services) {
    $service = Get-Service -Name $name -ErrorAction SilentlyContinue
    if (-not $service) {
        Write-UpdateLog "windows update: service $name is not present, skipped"
        continue
    }

    if ($service.Status -ne 'Stopped') {
        # sc.exe is used rather than Stop-Service because WaaSMedicSvc is a protected service and
        # Stop-Service reports a friendlier but less useful error. A stop that is refused is not a
        # failure on its own: Start=4 keeps it from coming back on the next boot.
        & sc.exe stop $name 2>&1 | ForEach-Object { Write-UpdateLog "windows update: $name stop: $_" } | Out-Null
    }

    & sc.exe config $name start= disabled 2>&1 |
        ForEach-Object { Write-UpdateLog "windows update: $name config: $_" } | Out-Null

    # Read the value the SCM actually holds. A protected service can refuse sc.exe and still be
    # turned off by writing the key directly, so try that before recording a failure.
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$name"
    $start = (Get-ItemProperty -LiteralPath $key -Name 'Start' -ErrorAction SilentlyContinue).Start
    if ($start -ne 4) {
        # New-ItemProperty carries the type; Set-ItemProperty has no -Type on 5.1.
        New-ItemProperty -LiteralPath $key -Name 'Start' -Value 4 -PropertyType DWord -Force -ErrorAction SilentlyContinue | Out-Null
        $start = (Get-ItemProperty -LiteralPath $key -Name 'Start' -ErrorAction SilentlyContinue).Start
    }

    if ($start -eq 4) {
        Write-UpdateLog "windows update: service $name disabled (Start=4)"
    } else {
        Write-UpdateLog "windows update: service $name could not be disabled (Start=$start)"
        [void]$serviceFailures.Add($name)
    }
}

# ---- policies -----------------------------------------------------------------------
# The same values the build-time `wu-*` rules carry, written online because those rules are
# switched off by the windows-update-on group while first boot still needs the client.
$policies = @(
    @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'; Name = 'NoAutoUpdate'; Value = 1 },
    @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'; Name = 'AUOptions'; Value = 2 },
    @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'; Name = 'NoAutoRebootWithLoggedOnUsers'; Value = 1 },
    @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'; Name = 'DisableWindowsUpdateAccess'; Value = 1 },
    @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'; Name = 'SetDisableUXWUAccess'; Value = 1 },
    @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'; Name = 'DoNotConnectToWindowsUpdateInternetLocations'; Value = 1 }
)
$policyFailures = New-Object System.Collections.ArrayList

foreach ($policy in $policies) {
    if (-not (Test-Path -LiteralPath $policy.Path)) {
        New-Item -Path $policy.Path -Force | Out-Null
    }
    New-ItemProperty -LiteralPath $policy.Path -Name $policy.Name -Value $policy.Value -PropertyType DWord -Force -ErrorAction SilentlyContinue | Out-Null
    $actual = (Get-ItemProperty -LiteralPath $policy.Path -Name $policy.Name -ErrorAction SilentlyContinue).($policy.Name)
    if ($null -ne $actual -and [int]$actual -eq [int]$policy.Value) {
        Write-UpdateLog "windows update: policy $($policy.Name)=$($policy.Value)"
    } else {
        Write-UpdateLog "windows update: policy $($policy.Name) reads '$actual', expected $($policy.Value)"
        [void]$policyFailures.Add($policy.Name)
    }
}

# ---- scheduled tasks ----------------------------------------------------------------
# A disabled service does not stop a task from starting it again. Both the WindowsUpdate folder
# and UpdateOrchestrator drive scans and reboots; the wildcard also covers the tasks Microsoft adds
# between releases, so a new one does not silently reopen the path.
$taskPatterns = @(
    '\Microsoft\Windows\WindowsUpdate\*',
    '\Microsoft\Windows\UpdateOrchestrator\*',
    '\Microsoft\Windows\WaaSMedic\*',
    '\Microsoft\Windows\InstallService\*'
)
$taskFailures = New-Object System.Collections.ArrayList
$disabledTasks = 0
$seen = @{}

foreach ($pattern in $taskPatterns) {
    $patternTasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskPath -like $pattern })
    foreach ($task in $patternTasks) {
        $fullName = "$($task.TaskPath)$($task.TaskName)"
        if ($seen.ContainsKey($fullName)) { continue }
        $seen[$fullName] = $true

        if ($task.State -eq 'Disabled') {
            Write-UpdateLog "windows update: task already disabled: $fullName"
            $disabledTasks++
            continue
        }
        try {
            Disable-ScheduledTask -InputObject $task -ErrorAction Stop | Out-Null
            $state = (Get-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName -ErrorAction SilentlyContinue).State
            if ($state -eq 'Disabled') {
                Write-UpdateLog "windows update: task disabled: $fullName"
                $disabledTasks++
            } else {
                Write-UpdateLog "windows update: task $fullName still reads '$state'"
                [void]$taskFailures.Add($fullName)
            }
        } catch {
            Write-UpdateLog "windows update: task $fullName could not be disabled: $($_.Exception.Message)"
            [void]$taskFailures.Add($fullName)
        }
    }
}
Write-UpdateLog "windows update: $disabledTasks task(s) disabled, $($taskFailures.Count) could not be"

# ---- result -------------------------------------------------------------------------
$failureCount = $serviceFailures.Count + $policyFailures.Count + $taskFailures.Count
if ($failureCount -gt 0) {
    Write-UpdateLog "windows update: $failureCount entry point(s) still open; see the lines above"
    exit 1
}

$version = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue).DisplayVersion
Write-UpdateLog "windows update: permanently disabled on Windows $version"
exit 0
