#Requires -Version 5.1
<#
.SYNOPSIS
    Turns reserved storage off once the servicing stack has stopped holding it.
.DESCRIPTION
    DISM documents /Set-ReservedStorageState as online-only, so the mounted image cannot carry this
    change at build time (an offline call is rejected with Error 87). It is also refused while a
    servicing operation is running, with 0x800F0978 - "This operation is not supported when reserved
    storage is in use. Please wait for any servicing operations to complete and then try again
    later." The first logon is one long servicing window: Windows Update installs its backlog and
    the language packs go in through CBS, so on 2026-12-02 eight attempts 45 seconds apart all hit
    that refusal at 04:10 while the very same call was accepted on that machine hours later, once it
    was idle.

    A fixed number of retries therefore cannot be right: the refusal lasts as long as the queue is
    busy, not a fixed span. This polls until DISM accepts the call and reads the state back instead
    of trusting the exit code. It is idempotent, so a machine that already has reserved storage off
    costs two DISM queries.

    Every message goes to stdout in English: FirstBoot captures it into C:\Windows\Logs\Provision.log.
    The timeout still bounds the wait so a permanently refused call is recorded as a failure rather
    than hanging the run forever, but it only counts minutes the servicing stack spends idle: while
    Windows Update is demonstrably installing, the wait is extended instead of giving up on work
    that is simply still in progress.
#>
[CmdletBinding()]
param(
    [int]$TimeoutMinutes = 240,
    [int]$PollSeconds = 60
)

$ErrorActionPreference = 'Continue'

# /English keeps the reply parseable: the same image ships six language packs, and DISM prints in
# the system language.
function Invoke-Dism {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $output = & dism.exe (@('/English') + $Arguments) 2>&1
    return [pscustomobject]@{ code = $LASTEXITCODE; output = @($output) }
}

# $true/$false when the state is known, $null when DISM could not be asked.
function Test-ReservedStorageDisabled {
    $run = Invoke-Dism -Arguments @('/Online', '/Get-ReservedStorageState')
    if ($run.code -ne 0) { return $null }
    return [bool](($run.output -join "`n") -match 'Reserved storage is disabled')
}

function Get-FreeGigabytes {
    $match = [regex]::Match((& fsutil.exe volume diskfree C: 2>&1) -join "`n", 'Total free bytes\s*:\s*([0-9,]+)')
    if (-not $match.Success) { return $null }
    return [math]::Round([double]($match.Groups[1].Value -replace ',', '') / 1GB, 1)
}

# The refusal lasts exactly as long as Windows Update keeps servicing, and first boot leaves the
# client enabled until the very last step: on 2026.12.04.34 the call was still refused 53 minutes in
# with MoUsoCoreWorker and TiWorker running and CBS.log being written. That is work in progress, not
# a refusal that will never clear, so the deadline only counts minutes the stack spends idle. A
# restart does not help here - the one 2026.12.04.34 took mid-install interrupted servicing and
# TrustedInstaller restarted the machine again four minutes later.
function Test-ServicingActive {
    foreach ($name in @('TiWorker', 'MoUsoCoreWorker', 'dism')) {
        if (Get-Process -Name $name -ErrorAction SilentlyContinue) { return $true }
    }
    $cbs = Get-Item 'C:\Windows\Logs\CBS\CBS.log' -ErrorAction SilentlyContinue
    if ($null -eq $cbs) { return $false }
    return ((Get-Date) - $cbs.LastWriteTime).TotalMinutes -lt 15
}

# A scenario an interrupted update left behind claims the reserve for good. On 2026.12.04.34
# ActiveScenario stayed 4 through 247 refusals and through a restart, and clearing it made the very
# next call succeed; nothing else was running by then. Only a non-zero value is touched - on
# 2026-12-02 the same refusals happened with ActiveScenario already 0, so clearing it there was a
# no-op and the wait was still the right answer.
function Reset-StaleReserveScenario {
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\ReserveManager'
    $current = (Get-ItemProperty -LiteralPath $key -Name 'ActiveScenario' -ErrorAction SilentlyContinue).ActiveScenario
    if ($null -eq $current -or [int]$current -eq 0) { return 0 }
    Set-ItemProperty -LiteralPath $key -Name 'ActiveScenario' -Value 0 -Type DWord
    return [int]$current
}

$state = Test-ReservedStorageDisabled
if ($null -eq $state) {
    Write-Output 'reserved storage: DISM could not report the state, leaving it alone'
    exit 1
}
if ($state) {
    Write-Output 'reserved storage: already disabled'
    exit 0
}

$freeBefore = Get-FreeGigabytes
Write-Output "reserved storage: enabled, waiting up to $TimeoutMinutes minutes for an idle servicing stack"

$started = Get-Date
$deadline = $started.AddMinutes($TimeoutMinutes)
$attempt = 0
$lastDetail = ''
$scenarioCleared = $false
while ($true) {
    $attempt++
    $run = Invoke-Dism -Arguments @('/Online', '/Set-ReservedStorageState', '/State:Disabled')

    if ($run.code -eq 0) {
        # A zero exit code only means DISM accepted the request; read the state back, the same way
        # the build verifies its registry writes.
        if (-not (Test-ReservedStorageDisabled)) {
            Write-Output 'reserved storage: DISM reported success but the state still reads enabled'
            exit 1
        }
        $elapsed = [int]((Get-Date) - $started).TotalMinutes
        Write-Output "reserved storage: disabled on attempt $attempt after $elapsed minute(s)"
        $freeAfter = Get-FreeGigabytes
        if ($null -ne $freeBefore -and $null -ne $freeAfter) {
            Write-Output "reserved storage: C: free space $freeBefore GB -> $freeAfter GB"
        }
        exit 0
    }

    # The refusal text is the only thing that says why. Print it once per distinct reply so a long
    # wait does not fill the log with the same DISM banner over and over.
    $detail = (@($run.output | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) -join ' | ')
    if ($detail -ne $lastDetail) {
        Write-Output "reserved storage: attempt $attempt refused (exit $($run.code)): $detail"
        $lastDetail = $detail
    } else {
        Write-Output "reserved storage: attempt $attempt refused (exit $($run.code)), still busy"
    }

    # One attempt at the stale-scenario case, and only after the refusal has outlived any plausible
    # in-flight install: DISM re-validates on the next attempt, so a wrongly cleared scenario costs
    # one more refusal rather than a wrong result.
    if (-not $scenarioCleared -and $attempt -ge 10) {
        $scenarioCleared = $true
        $stale = Reset-StaleReserveScenario
        if ($stale -ne 0) {
            Write-Output "reserved storage: servicing scenario $stale was still claiming the reserve; cleared it and retrying"
        }
    }

    # Windows Update keeps the stack busy for as long as it is installing, so minutes it spends
    # working do not count against the budget: the deadline is only there to end a refusal that
    # nothing is going to clear.
    if (Test-ServicingActive) {
        $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    }

    if ((Get-Date) -ge $deadline) {
        Write-Output "reserved storage: still enabled after $TimeoutMinutes idle minutes, giving up"
        exit 1
    }
    Start-Sleep -Seconds $PollSeconds
}
