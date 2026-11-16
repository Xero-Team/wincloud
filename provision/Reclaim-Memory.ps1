#Requires -Version 5.1
<#
.SYNOPSIS
    Runs from the scheduled task: reclaims memory only when the machine is actually short of it.
.DESCRIPTION
    Called every few minutes by the wincloud-memory-reclaim task. If available physical memory is
    above the threshold this does nothing and exits, which is the common case: the standby list is
    a file cache and dropping it on a healthy machine throws away useful pages.

    When the machine is below the threshold, RAMMap is asked to empty working sets, the system
    working set, the modified page list and the standby list. RAMMap needs elevation, hence SYSTEM.

    Note the switches are not documented on the RAMMap page (which only covers the GUI); they are
    the long-standing CLI options of the tool. The exit code and the before/after numbers are
    logged so a silent no-op is visible in the log rather than invisible.
#>
[CmdletBinding()]
param(
    [string]$RamMapPath = 'C:\Program Files\Sysinternals\RAMMap64.exe',
    [int]$MinFreePercent = 10,
    [string]$LogPath = 'C:\Windows\Logs\MemoryReclaim.log'
)

$ErrorActionPreference = 'Continue'

function Write-ReclaimLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

function Get-MemorySnapshot {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $totalMb = [int]($os.TotalVisibleMemorySize / 1KB)
    $freeMb = [int]($os.FreePhysicalMemory / 1KB)
    $percent = if ($totalMb -gt 0) { [math]::Round(($freeMb / $totalMb) * 100, 1) } else { 0 }
    return [pscustomobject]@{ totalMb = $totalMb; freeMb = $freeMb; freePercent = $percent }
}

New-Item -ItemType Directory -Path (Split-Path -Parent $LogPath) -Force | Out-Null

$before = Get-MemorySnapshot
if ($before.freePercent -ge $MinFreePercent) {
    exit 0
}

if (-not (Test-Path -LiteralPath $RamMapPath)) {
    Write-ReclaimLog "RAMMap missing: $RamMapPath (free $($before.freePercent)% - $($before.freeMb)/$($before.totalMb) MB)"
    exit 1
}

Write-ReclaimLog "pressure: free $($before.freePercent)% ($($before.freeMb)/$($before.totalMb) MB), threshold $MinFreePercent% - reclaiming"

$arguments = @('-accepteula', '-Ew', '-Es', '-Em', '-Et')
$output = & $RamMapPath @arguments 2>&1
$code = $LASTEXITCODE
if ($output) { $output | ForEach-Object { Write-ReclaimLog "  $_" } }

Start-Sleep -Seconds 2
$after = Get-MemorySnapshot
Write-ReclaimLog "result: exit $code, free $($after.freePercent)% ($($after.freeMb)/$($after.totalMb) MB), recovered $($after.freeMb - $before.freeMb) MB"

if ($code -ne 0) { exit $code }
exit 0
