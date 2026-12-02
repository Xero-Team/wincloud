#Requires -Version 5.1
<#
.SYNOPSIS
    Sizes the pagefile and registers the on-demand memory reclaim task.
.DESCRIPTION
    Pagefile
        Windows-managed sizing is safe but grows on demand, which on a thin-provisioned VM disk
        means unpredictable allocation and occasional stalls while the file extends. A fixed range
        keeps behaviour predictable. 'adaptive' derives the range from installed RAM so one ISO
        behaves sensibly on 8 GB and 32 GB machines alike.

        The pagefile must be at least RAM-sized for a complete memory dump; below that Windows
        cannot write one. This script does not touch the crash dump setting, so a smaller pagefile
        simply means complete dumps become unavailable - the log says so.

    Memory reclaim
        The standby list is a file cache. Emptying it on a timer is a well-known way to make a
        machine slower: the next read has to come from disk again. So the scheduled task does
        nothing unless available physical memory has fallen under a percentage threshold, and only
        then asks RAMMap to drop working sets and standby pages.

        This is a workaround for memory pressure on a host, not a tuning knob. It is opt-in through
        the preset and logs before/after numbers so its effect is visible.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$PayloadDir = 'C:\Windows\Setup\Provision\payload',
    [string]$ScriptDir = 'C:\ProgramData\wincloud',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log'
)

$ErrorActionPreference = 'Continue'

function Write-MemoryLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-MemoryLog "config not found: $ConfigPath"
    exit 1
}

$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
if (-not $config.memory) {
    Write-MemoryLog 'no memory section in provision.json, nothing to configure'
    exit 0
}

$failures = New-Object System.Collections.ArrayList
Write-MemoryLog '=== memory configuration start ==='

$totalMb = [int]([math]::Round((Get-CimInstance -ClassName Win32_ComputerSystem).TotalPhysicalMemory / 1MB))
Write-MemoryLog "installed RAM: $totalMb MB"

# ---- pagefile ------------------------------------------------------------------------
$pagefile = $config.memory.pagefile
if ($pagefile) {
    $mode = if ($pagefile.mode) { [string]$pagefile.mode } else { 'adaptive' }
    try {
        $computer = Get-CimInstance -ClassName Win32_ComputerSystem
        switch ($mode) {
            'auto' {
                Set-CimInstance -InputObject $computer -Property @{ AutomaticManagedPagefile = $true }
                Write-MemoryLog 'pagefile: handed back to Windows (AutomaticManagedPagefile=true)'
            }
            'fixed' {
                $initial = [int]$pagefile.initialMb
                $maximum = [int]$pagefile.maximumMb
                if ($initial -le 0 -or $maximum -lt $initial) { throw "invalid fixed sizes: $initial/$maximum" }
                Set-CimInstance -InputObject $computer -Property @{ AutomaticManagedPagefile = $false }
                $existing = Get-CimInstance -ClassName Win32_PageFileSetting -ErrorAction SilentlyContinue
                if ($existing) {
                    Set-CimInstance -InputObject $existing -Property @{ InitialSize = $initial; MaximumSize = $maximum }
                } else {
                    New-CimInstance -ClassName Win32_PageFileSetting -Property @{
                        Name = "$env:SystemDrive\pagefile.sys"; InitialSize = $initial; MaximumSize = $maximum
                    } | Out-Null
                }
                Write-MemoryLog "pagefile: fixed ${initial} MB / ${maximum} MB (takes effect after restart)"
                if ($maximum -lt $totalMb) {
                    Write-MemoryLog "note: maximum ($maximum MB) is below installed RAM ($totalMb MB), so complete memory dumps will not be written"
                }
            }
            'adaptive' {
                # Eighth of RAM for the initial size, RAM-sized maximum, clamped to sane bounds so a
                # 4 GB machine does not get a pagefile it cannot afford on disk.
                $initial = [int][math]::Min(8192, [math]::Max(2048, [math]::Round($totalMb / 8)))
                $maximum = [int][math]::Min(16384, [math]::Max(4096, $totalMb))
                Set-CimInstance -InputObject $computer -Property @{ AutomaticManagedPagefile = $false }
                $existing = Get-CimInstance -ClassName Win32_PageFileSetting -ErrorAction SilentlyContinue
                if ($existing) {
                    Set-CimInstance -InputObject $existing -Property @{ InitialSize = $initial; MaximumSize = $maximum }
                } else {
                    New-CimInstance -ClassName Win32_PageFileSetting -Property @{
                        Name = "$env:SystemDrive\pagefile.sys"; InitialSize = $initial; MaximumSize = $maximum
                    } | Out-Null
                }
                Write-MemoryLog "pagefile: adaptive ${initial} MB / ${maximum} MB for $totalMb MB RAM (takes effect after restart)"
            }
            default {
                throw "unknown pagefile mode '$mode' (expected auto, fixed or adaptive)"
            }
        }
    } catch {
        Write-MemoryLog "pagefile configuration failed: $($_.Exception.Message)"
        [void]$failures.Add('pagefile')
    }
}

# ---- reclaim task --------------------------------------------------------------------
$reclaim = $config.memory.reclaim
if ($reclaim -and $reclaim.enabled) {
    $taskName = 'wincloud-memory-reclaim'
    try {
        New-Item -ItemType Directory -Path $ScriptDir -Force | Out-Null
        $workerSource = Join-Path (Split-Path -Parent $ConfigPath) 'Reclaim-Memory.ps1'
        $workerTarget = Join-Path $ScriptDir 'Reclaim-Memory.ps1'
        if (-not (Test-Path -LiteralPath $workerSource)) { throw "worker script missing: $workerSource" }
        Copy-Item -LiteralPath $workerSource -Destination $workerTarget -Force

        $payloadRamMap = Join-Path (Join-Path $PayloadDir 'tools') 'RAMMap64.exe'
        $target = [string]$reclaim.target
        if (Test-Path -LiteralPath $payloadRamMap) {
            # Preset ships the binary itself: one known path, nothing to resolve.
            if (-not $target) { $target = 'C:\Program Files\Sysinternals\RAMMap64.exe' }
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            Copy-Item -LiteralPath $payloadRamMap -Destination $target -Force
            Write-MemoryLog "RAMMap staged to $target"
            $rammap = $target
        } else {
            # winget installs RAMMap as a portable package: machine scope extracts it into
            # C:\Program Files\WinGet\Packages\Microsoft.Sysinternals.RAMMap_<source tag>\ and links
            # rammap.exe into WinGet\Links. The source tag is generated per source, so the
            # directory is globbed instead of hard-coded; the link is accepted as a fallback.
            $candidates = @()
            if ($target) { $candidates += $target }
            $candidates += @(
                'C:\Program Files\Sysinternals\RAMMap64.exe'
                Get-ChildItem -Path 'C:\Program Files\WinGet\Packages\Microsoft.Sysinternals.RAMMap_*\RAMMap64.exe' -ErrorAction SilentlyContinue |
                    ForEach-Object { $_.FullName }
                'C:\Program Files\WinGet\Links\rammap.exe'
            )
            $rammap = $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
            if (-not $rammap) {
                throw "RAMMap not found; looked in: $($candidates -join '; ')"
            }
            Write-MemoryLog "RAMMap: $rammap"
        }

        $interval = if ($reclaim.intervalMinutes) { [int]$reclaim.intervalMinutes } else { 15 }
        $threshold = if ($null -ne $reclaim.minFreePercent) { [int]$reclaim.minFreePercent } else { 10 }

        $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -RamMapPath "{1}" -MinFreePercent {2} -LogPath "C:\Windows\Logs\MemoryReclaim.log"' -f $workerTarget, $rammap, $threshold
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
        $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Minutes $interval)
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

        if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        }
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal `
            -Settings $settings -Description 'Reclaims standby/working set memory when available RAM drops below threshold (wincloud)' | Out-Null
        Write-MemoryLog "scheduled task '$taskName' registered: every $interval min, threshold ${threshold}%"
    } catch {
        Write-MemoryLog "reclaim task failed: $($_.Exception.Message)"
        [void]$failures.Add('reclaim')
    }
}

if ($failures.Count -eq 0) {
    Write-MemoryLog '=== memory configuration complete ==='
    exit 0
}
Write-MemoryLog "=== memory configuration finished with failures: $($failures -join ', ') ==="
exit 1
