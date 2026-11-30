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

# ---- OpenSSH server bootstrap -------------------------------------------------------
# 原来靠按需功能 Add-WindowsCapability OpenSSH.Server 装服务端。build 2026.11.29 上这一步报
# 0x800f0950 (CBS_E_NO_OPTIONAL_CONTENT_FOUND_FOR_BUILD)：CBS 日志里是 "DLWD: Expecting search
# returns 1 update, actual:0"，即 Windows Update 对 OpenSSH.Server~~1.0 找不到任何载荷，见
# C:\Windows\Logs\CBS\CBS.log。所以服务端改走 winget 的 Win32-OpenSSH（preset 里的
# Microsoft.OpenSSH.Preview）——一个 machine scope 的 MSI，装完把二进制铺到 Program Files\OpenSSH，
# 不依赖任何按需功能。
#
# 这个 MSI 用 ServiceInstall 表自己注册了 sshd 与 ssh-agent（StartType=2，自动启动）并带了一份
# sshd_config_default 模板，但不生成主机密钥、也不建 HKLM\SOFTWARE\OpenSSH（Configure-Shell 只在
# 这个键存在时才写 DefaultShell）。所以这里补的是三件事而不是"注册服务"：确认服务在、生成主机密钥、
# 建那个键。已经在别的途径装过的机器上这些分支都是 no-op。
function Initialize-OpenSshServer {
    $root = Join-Path ${env:ProgramFiles} 'OpenSSH'
    $sshd = Join-Path $root 'sshd.exe'
    if (-not (Test-Path -LiteralPath $sshd)) {
        Write-AccessLog "OpenSSH server binaries not present ($sshd), nothing to register"
        return
    }

    $existing = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if (-not $existing) {
        $installer = Join-Path $root 'install-sshd.ps1'
        if (Test-Path -LiteralPath $installer) {
            Write-AccessLog "registering sshd with the package script: $installer"
            try {
                & $installer 2>&1 | ForEach-Object { Write-AccessLog "  $_" }
            } catch {
                Write-AccessLog "install-sshd.ps1 failed: $($_.Exception.Message)"
            }
            $existing = Get-Service -Name sshd -ErrorAction SilentlyContinue
        }
        if (-not $existing) {
            try {
                New-Service -Name sshd -BinaryPathName ('"{0}"' -f $sshd) -DisplayName 'OpenSSH SSH Server' `
                    -StartupType Automatic -ErrorAction Stop | Out-Null
                Write-AccessLog "service created: sshd -> $sshd"
            } catch {
                Write-AccessLog "could not create the sshd service: $($_.Exception.Message)"
                [void]$script:failures.Add('openssh:service')
                return
            }
        }
    } else {
        Write-AccessLog 'sshd service already registered'
    }

    # sshd 起来前必须有主机密钥；空密钥目录会让服务启动后立刻退出，日志里只留一句 "sshd: no hostkeys"。
    # sshd_config 优先用 MSI 自带的模板（sshd_config_default，含 sftp 子系统与
    # administrators_authorized_keys 的 Match 块），没有模板才写最小配置。
    $keyDir = Join-Path $env:ProgramData 'ssh'
    New-Item -ItemType Directory -Path $keyDir -Force | Out-Null
    $configPath = Join-Path $keyDir 'sshd_config'
    if (-not (Test-Path -LiteralPath $configPath)) {
        $template = Join-Path $root 'sshd_config_default'
        if (Test-Path -LiteralPath $template) {
            Copy-Item -LiteralPath $template -Destination $configPath -Force
            Write-AccessLog "seeded sshd_config from the package template: $configPath"
        } else {
            Set-Content -LiteralPath $configPath -Encoding ascii -Value @(
                'Port 22'
                'PasswordAuthentication yes'
                "Subsystem`tsftp`tsftp-server.exe"
            )
            Write-AccessLog "wrote default sshd_config: $configPath"
        }
    }
    if (@(Get-ChildItem -LiteralPath $keyDir -Filter 'ssh_host_*_key' -File -ErrorAction SilentlyContinue).Count -eq 0) {
        $keygen = Join-Path $root 'ssh-keygen.exe'
        if (Test-Path -LiteralPath $keygen) {
            & $keygen -A 2>&1 | ForEach-Object { Write-AccessLog "  $_" }
            Write-AccessLog 'sshd host keys generated'
        } else {
            Write-AccessLog "ssh-keygen.exe missing next to sshd, host keys not generated"
            [void]$script:failures.Add('openssh:hostkeys')
        }
    }

    # Configure-Shell 只在 HKLM\SOFTWARE\OpenSSH 存在时才写 DefaultShell；MSI 不建这个键。
    if (-not (Test-Path -LiteralPath 'HKLM:\SOFTWARE\OpenSSH')) {
        New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
        Write-AccessLog 'created HKLM\SOFTWARE\OpenSSH'
    }
}

Initialize-OpenSshServer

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
