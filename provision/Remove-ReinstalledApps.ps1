#Requires -Version 5.1
<#
.SYNOPSIS
    Removes the inbox appx packages Windows Update installs again after the offline removal.
.DESCRIPTION
    04-service-image strips the preset's appx rules from install.wim, and that removal does not bind
    Windows Update: during the first boot it delivers newer builds of some inbox apps, which
    register again. Measured on the 2026-12-01 image, Microsoft.Windows.DevHome came back as
    0.2100.858.0 (the image had been cut at 0.100.128.0) and MicrosoftWindows.CrossDevice as
    1.26102.73.0 (cut at 1.26062.105.0). Both were absent from install.wim and present in the
    registered package list after provisioning, which is a post-install delivery, not a missed
    removal.

    Only the appx rules the preset marks `firstBoot` reach this script, through provision.json's
    `firstBootApps`. Every entry is one text pattern applied with -like, so an `id:` rule (no
    wildcard) and a `match:` rule (wildcard) take the same path.

    A deployment that is still running refuses the removal instead of queueing it, so each pattern
    is retried a few times. The package lists are read again after the last attempt: reporting
    success while the package is still registered would defeat the point of the step.

    A failure here is logged and reported, never fatal: first boot has already applied everything
    else, and the completion marker belongs to FirstBoot.ps1.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log',
    [int]$Retries = 3,
    [int]$RetryWaitSeconds = 30
)

$ErrorActionPreference = 'Continue'
$failures = New-Object System.Collections.ArrayList

function Write-AppsLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

function Get-MatchingPackage {
    param([Parameter(Mandatory)][string]$Pattern)
    return [pscustomobject]@{
        registered  = @(Get-AppxPackage -AllUsers | Where-Object { $_.Name -like $Pattern })
        provisioned = @(Get-AppxProvisionedPackage -Online | Where-Object { $_.DisplayName -like $Pattern })
    }
}

function Get-PackageLabel {
    param($Package)
    # Registered and provisioned packages carry different names, and the first boot scripts may run
    # under StrictMode, where reading a property the object does not have is an error.
    if ($Package.PSObject.Properties.Name -contains 'PackageFullName') { return [string]$Package.PackageFullName }
    return [string]$Package.PackageName
}

$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
$rules = @($config.firstBootApps | Where-Object { $_ })
if ($rules.Count -eq 0) {
    Write-AppsLog 'no firstBoot appx rules in provision.json, nothing to do'
    exit 0
}

foreach ($rule in $rules) {
    $pattern = [string]$rule.match
    if (-not $pattern) { continue }
    Write-AppsLog "checking: $pattern"
    if (($rule.PSObject.Properties.Name -contains 'reason') -and $rule.reason) {
        Write-AppsLog "  reason: $($rule.reason)"
    }

    try {
        for ($attempt = 1; $attempt -le $Retries; $attempt++) {
            $found = Get-MatchingPackage -Pattern $pattern
            if ($found.registered.Count -eq 0 -and $found.provisioned.Count -eq 0) {
                Write-AppsLog '  not installed, nothing to do'
                break
            }
            if ($attempt -gt 1) {
                Write-AppsLog "  retrying in $RetryWaitSeconds seconds (attempt $attempt/$Retries)"
                Start-Sleep -Seconds $RetryWaitSeconds
            }

            # Unprovision first: the provisioned copy is what a new profile would install from, and
            # removing it can make the registered package unserviced while it is being taken away.
            foreach ($package in $found.provisioned) {
                try {
                    Remove-AppxProvisionedPackage -Online -PackageName $package.PackageName -ErrorAction Stop | Out-Null
                    Write-AppsLog "  unprovisioned: $($package.PackageName)"
                } catch {
                    Write-AppsLog "  unprovision failed: $($package.PackageName) - $($_.Exception.Message)"
                }
            }
            foreach ($package in $found.registered) {
                try {
                    Remove-AppxPackage -Package $package.PackageFullName -AllUsers -ErrorAction Stop
                    Write-AppsLog "  removed: $($package.PackageFullName)"
                } catch {
                    Write-AppsLog "  remove failed: $($package.PackageFullName) - $($_.Exception.Message)"
                }
            }
        }

        $found = Get-MatchingPackage -Pattern $pattern
        if ($found.registered.Count -gt 0 -or $found.provisioned.Count -gt 0) {
            $labels = @($found.registered + $found.provisioned | ForEach-Object { Get-PackageLabel $_ })
            Write-AppsLog "  still present after $Retries attempt(s): $($labels -join ', ')"
            [void]$failures.Add("appx:$pattern")
        }
    } catch {
        Write-AppsLog "  check failed: $pattern - $($_.Exception.Message)"
        [void]$failures.Add("appx:$pattern")
    }
}

if ($failures.Count -gt 0) {
    Write-AppsLog "re-installed appx removal finished with problems: $($failures -join ', ')"
    exit 1
}

Write-AppsLog "re-installed appx packages removed: $($rules.Count) rule(s) checked"
exit 0
