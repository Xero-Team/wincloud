#Requires -Version 5.1
<#
.SYNOPSIS
    Applies the network stack tuning from the preset.
.DESCRIPTION
    Deliberately small. The internet is full of TCP "tuning" that disables window auto-tuning or
    changes congestion providers with no measurement behind it; this script only touches settings
    with a stated mechanism:

      * timestamps=disabled   - saves 12 bytes per segment, and nothing here relies on RTTM
      * heuristics=disabled   - documented in Microsoft's server tuning guidance for stable
                                throughput on high-latency links
      * Nagle off per adapter - TcpAckFrequency=1 / TCPNoDelay=1 makes interactive traffic
                                (RDP input, office app clicks) leave immediately, at the cost of
                                more, smaller packets
      * NetBIOS off per adapter - NetbiosOptions=2 stops the legacy name-resolution broadcaster.
                                The global EnableLMHOSTS half of that story is a machine-hive value
                                and is written into the image by the preset instead.

    Nagle and NetBIOS are both per-interface, so they are written for every adapter at first logon
    rather than baked into the image: interface GUIDs do not exist until the machine has booted.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log'
)

$ErrorActionPreference = 'Continue'

function Write-NetworkLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-NetworkLog "config not found: $ConfigPath"
    exit 1
}

$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
if (-not $config.network) {
    Write-NetworkLog 'no network section in provision.json, nothing to configure'
    exit 0
}

$failures = New-Object System.Collections.ArrayList
Write-NetworkLog '=== network configuration start ==='

# ---- global TCP settings -------------------------------------------------------------
$tcp = $config.network.tcp
if ($tcp) {
    if ($tcp.timestamps) {
        $value = [string]$tcp.timestamps
        $output = & netsh.exe int tcp set global timestamps=$value 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-NetworkLog "timestamps=$value failed: $($output -join ' ')"
            [void]$failures.Add('tcp:timestamps')
        } else {
            Write-NetworkLog "tcp timestamps=$value"
        }
    }
    if ($tcp.heuristics) {
        $value = [string]$tcp.heuristics
        $output = & netsh.exe int tcp set heuristics $value 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-NetworkLog "heuristics=$value failed: $($output -join ' ')"
            [void]$failures.Add('tcp:heuristics')
        } else {
            Write-NetworkLog "tcp heuristics=$value"
        }
    }
}

# Read back what the stack actually reports, so a silently ignored setting is visible.
$global = & netsh.exe int tcp show global 2>&1
foreach ($line in $global) {
    if ($line -match 'Timestamp|Heuristics|Auto-Tuning|Congestion') { Write-NetworkLog "  $line" }
}

# ---- Nagle per adapter ---------------------------------------------------------------
if ($config.network.nagle -and $config.network.nagle.enabled) {
    $interfacesKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
    $adapters = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
    if ($adapters.Count -eq 0) {
        # A test VM may have no adapter up yet at first logon; the values still apply per GUID.
        $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue)
    }
    Write-NetworkLog "adapters considered: $($adapters.Count)"

    foreach ($adapter in $adapters) {
        $guid = $adapter.InterfaceGuid
        if (-not $guid) { continue }
        $key = Join-Path $interfacesKey $guid
        if (-not (Test-Path -LiteralPath $key)) {
            Write-NetworkLog "  no Tcpip interface key for $($adapter.Name) ($guid), skipped"
            continue
        }
        try {
            New-ItemProperty -LiteralPath $key -Name 'TcpAckFrequency' -Value 1 -PropertyType DWord -Force | Out-Null
            New-ItemProperty -LiteralPath $key -Name 'TCPNoDelay' -Value 1 -PropertyType DWord -Force | Out-Null
            $ackValue = (Get-ItemProperty -LiteralPath $key -Name 'TcpAckFrequency').TcpAckFrequency
            $delayValue = (Get-ItemProperty -LiteralPath $key -Name 'TCPNoDelay').TCPNoDelay
            Write-NetworkLog "  $($adapter.Name): TcpAckFrequency=$ackValue TCPNoDelay=$delayValue"
            if ($ackValue -ne 1 -or $delayValue -ne 1) {
                [void]$failures.Add("nagle:$($adapter.Name)")
            }
        } catch {
            Write-NetworkLog "  $($adapter.Name) failed: $($_.Exception.Message)"
            [void]$failures.Add("nagle:$($adapter.Name)")
        }
    }
    Write-NetworkLog 'note: Nagle settings apply to new connections; existing sessions keep the old behaviour until they reconnect'
}

# ---- NetBIOS over TCP/IP per adapter ------------------------------------------------
# The interface key under NetBT is `Tcpip_<GUID>`, not the bare GUID the Tcpip stack uses, so this
# block cannot reuse the key it computed above. Both are discovered from live adapters: the keys do
# not exist until the interface has been enumerated by the driver.
if ($config.network.netbios -and $config.network.netbios.enabled) {
    $netbtKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\NetBT\Parameters\Interfaces'
    $adapters = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
    if ($adapters.Count -eq 0) {
        $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue)
    }
    Write-NetworkLog "netbios: adapters considered: $($adapters.Count)"

    if (-not (Test-Path -LiteralPath $netbtKey)) {
        Write-NetworkLog 'netbios: NetBT\Parameters\Interfaces is absent (NetBIOS may already be unbound)'
    }

    foreach ($adapter in $adapters) {
        $guid = $adapter.InterfaceGuid
        if (-not $guid) { continue }
        $key = Join-Path $netbtKey "Tcpip_$guid"
        if (-not (Test-Path -LiteralPath $key)) {
            Write-NetworkLog "  no NetBT interface key for $($adapter.Name) ($guid), skipped"
            continue
        }
        try {
            New-ItemProperty -LiteralPath $key -Name 'NetbiosOptions' -Value 2 -PropertyType DWord -Force | Out-Null
            $value = (Get-ItemProperty -LiteralPath $key -Name 'NetbiosOptions').NetbiosOptions
            Write-NetworkLog "  $($adapter.Name): NetbiosOptions=$value"
            if ($value -ne 2) { [void]$failures.Add("netbios:$($adapter.Name)") }
        } catch {
            Write-NetworkLog "  $($adapter.Name) failed: $($_.Exception.Message)"
            [void]$failures.Add("netbios:$($adapter.Name)")
        }
    }
}

if ($failures.Count -eq 0) {
    Write-NetworkLog '=== network configuration complete ==='
    exit 0
}
Write-NetworkLog "=== network configuration finished with failures: $($failures -join ', ') ==="
exit 1
