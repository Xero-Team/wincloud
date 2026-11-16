#Requires -Version 5.1
<#
.SYNOPSIS
    Enables remote access (SSH, RDP) and native sudo on the running machine.
.DESCRIPTION
    Runs at first logon, before the shell step, because OpenSSH Server creates the
    HKLM\SOFTWARE\OpenSSH key that Configure-Shell writes DefaultShell into.

    OpenSSH ships inside the Windows image as a capability, so Add-WindowsCapability resolves it
    without downloading Features on Demand. Firewall rules are created by port rather than by
    network rule group name, because the built-in group names are localised: on a Chinese image
    the DSL query for "remote desktop" simply matches nothing.

    Sudo is configured through its documented interface (sudo config --enable <mode>) instead of
    writing the Enabled DWORD by hand, so the value mapping stays Microsoft's business. Machines
    older than Windows 11 24H2 do not ship sudo.exe and are reported, not failed.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log'
)

$ErrorActionPreference = 'Continue'

function Write-AccessLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-AccessLog "config not found: $ConfigPath"
    exit 1
}

$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$failures = New-Object System.Collections.ArrayList

Write-AccessLog '=== access configuration start ==='

# ---- capabilities and services ------------------------------------------------------
foreach ($feature in @($config.features)) {
    if (-not $feature) { continue }

    $capabilityName = if ($feature.capability) { [string]$feature.capability } else { '' }
    if ($capabilityName) {
        try {
            $capability = Get-WindowsCapability -Online -Name $capabilityName -ErrorAction Stop
            if ($capability.State -eq 'Installed') {
                Write-AccessLog "capability already installed: $capabilityName"
            } else {
                Write-AccessLog "installing capability: $capabilityName (current state: $($capability.State))"
                $result = Add-WindowsCapability -Online -Name $capabilityName -ErrorAction Stop
                if ($result.RestartNeeded) { Write-AccessLog '  capability install wants a restart' }
            }
            $verify = Get-WindowsCapability -Online -Name $capabilityName
            if ($verify.State -ne 'Installed') {
                throw "capability still reports $($verify.State) after install"
            }
        } catch {
            Write-AccessLog "capability failed: $capabilityName - $($_.Exception.Message)"
            [void]$failures.Add("capability:$capabilityName")
        }
    }

    $optionalName = if ($feature.optionalFeature) { [string]$feature.optionalFeature } else { '' }
    if ($optionalName) {
        try {
            $state = (Get-WindowsOptionalFeature -Online -FeatureName $optionalName -ErrorAction Stop).State
            if ($state -eq 'Enabled') {
                Write-AccessLog "optional feature already enabled: $optionalName"
            } else {
                Write-AccessLog "enabling optional feature: $optionalName"
                $result = Enable-WindowsOptionalFeature -Online -FeatureName $optionalName -All -NoRestart -ErrorAction Stop
                if ($result.RestartNeeded) { Write-AccessLog '  feature enable wants a restart' }
            }
        } catch {
            Write-AccessLog "optional feature failed: $optionalName - $($_.Exception.Message)"
            [void]$failures.Add("feature:$optionalName")
        }
    }

    foreach ($service in @($feature.services)) {
        if (-not $service -or -not $service.name) { continue }
        $serviceName = [string]$service.name
        $startupType = if ($service.start) { [string]$service.start } else { 'Automatic' }
        try {
            $existing = Get-Service -Name $serviceName -ErrorAction Stop
            Set-Service -Name $serviceName -StartupType $startupType -ErrorAction Stop
            if ($existing.Status -ne 'Running') { Start-Service -Name $serviceName -ErrorAction Stop }
            $now = Get-Service -Name $serviceName
            Write-AccessLog "service $serviceName : $($now.StartType) / $($now.Status)"
        } catch {
            Write-AccessLog "service failed: $serviceName - $($_.Exception.Message)"
            [void]$failures.Add("service:$serviceName")
        }
    }
}

# ---- firewall ------------------------------------------------------------------------
foreach ($rule in @($config.firewall)) {
    if (-not $rule -or -not $rule.name) { continue }
    $ruleName = [string]$rule.name
    $port = [string]$rule.port
    try {
        $existing = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
        if ($existing) {
            Write-AccessLog "firewall rule exists: $ruleName"
            continue
        }
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow `
            -Protocol TCP -LocalPort $port -Profile Any -Enabled True -ErrorAction Stop | Out-Null
        Write-AccessLog "firewall rule created: $ruleName (TCP $port inbound)"
    } catch {
        Write-AccessLog "firewall rule failed: $ruleName - $($_.Exception.Message)"
        [void]$failures.Add("firewall:$ruleName")
    }
}

# ---- sudo ----------------------------------------------------------------------------
if ($config.sudo -and $config.sudo.enabled) {
    $sudoPath = Join-Path $env:SystemRoot 'System32\sudo.exe'
    $mode = if ($config.sudo.mode) { [string]$config.sudo.mode } else { 'forceNewWindow' }
    $validModes = @('forceNewWindow', 'disableInput', 'normal')
    if ($validModes -notcontains $mode) {
        Write-AccessLog "sudo mode '$mode' is not one of: $($validModes -join ', ')"
        [void]$failures.Add('sudo:mode')
    } elseif (-not (Test-Path -LiteralPath $sudoPath)) {
        # Sudo for Windows only exists from Windows 11 24H2 onward; older media is not an error.
        Write-AccessLog 'sudo.exe not present (requires Windows 11 24H2 or later), skipped'
    } else {
        try {
            $output = & $sudoPath config --enable $mode 2>&1
            Write-AccessLog "sudo config --enable $mode : $($output -join ' ')"
            $registry = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Sudo' -ErrorAction SilentlyContinue
            if ($registry) {
                Write-AccessLog "sudo Enabled value: $($registry.Enabled)"
            } else {
                Write-AccessLog 'sudo registry key not found after configuration'
            }
            $check = & $sudoPath config --enable $mode 2>&1
            if ($LASTEXITCODE -ne 0) { throw "sudo config exited with $LASTEXITCODE" }
        } catch {
            Write-AccessLog "sudo configuration failed: $($_.Exception.Message)"
            [void]$failures.Add('sudo')
        }
    }
}

if ($failures.Count -eq 0) {
    Write-AccessLog '=== access configuration complete ==='
    exit 0
}
Write-AccessLog "=== access configuration finished with $($failures.Count) failure(s): $($failures -join ', ') ==="
exit 1
