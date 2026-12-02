#Requires -Version 5.1
<#
.SYNOPSIS
    Records the live settings FirstBoot is about to change, so they can be put back by hand.
.DESCRIPTION
    Build-time registry edits are baked into install.wim and cannot be undone from here: the original
    hives are not in the image. What this script captures is the part first boot changes on a running
    machine - service start types, scheduled task states and the per-user registry values that
    Configure-Desktop re-applies. The files are plain JSON plus a README that says which changes are
    restorable and which need a rebuild.

    It runs before any other first-boot step and is idempotent: a rerun overwrites the snapshot with
    the current state, which is what a person retrying after a partial run wants.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$RollbackDir = 'C:\Windows\Setup\Provision\rollback',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log'
)

$ErrorActionPreference = 'Continue'

function Write-RollbackLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-RollbackLog "rollback: config not found: $ConfigPath"
    exit 1
}
$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
New-Item -ItemType Directory -Path $RollbackDir -Force | Out-Null

# ---- services ------------------------------------------------------------------------
# The update services are the ones this repository disables at first boot; feature services are
# configured by Configure-Access. Both are captured before either script touches them.
$serviceNames = New-Object System.Collections.ArrayList
foreach ($name in @('wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'DoSvc')) { [void]$serviceNames.Add($name) }
foreach ($feature in @($config.features)) {
    if (-not $feature -or -not $feature.services) { continue }
    foreach ($entry in @($feature.services)) {
        if ($entry.name) { [void]$serviceNames.Add([string]$entry.name) }
    }
}

$services = New-Object System.Collections.ArrayList
foreach ($name in ($serviceNames | Sort-Object -Unique)) {
    $service = Get-Service -Name $name -ErrorAction SilentlyContinue
    if (-not $service) { continue }
    [void]$services.Add([pscustomobject]@{
            name      = $service.Name
            status    = [string]$service.Status
            startType = [string]$service.StartType
        })
}
$services | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $RollbackDir 'services.json') -Encoding utf8
Write-RollbackLog "rollback: captured $($services.Count) service(s)"

# ---- scheduled tasks -----------------------------------------------------------------
$tasks = New-Object System.Collections.ArrayList
foreach ($taskName in @($config.tasks)) {
    if (-not $taskName) { continue }
    $taskPath = Split-Path -Parent $taskName
    $taskLeaf = Split-Path -Leaf $taskName
    $task = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskLeaf -ErrorAction SilentlyContinue
    [void]$tasks.Add([pscustomobject]@{
            name  = $taskName
            found = [bool]$task
            state = if ($task) { [string]$task.State } else { 'absent' }
        })
}
$tasks | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $RollbackDir 'tasks.json') -Encoding utf8
Write-RollbackLog "rollback: captured $($tasks.Count) task(s)"

# ---- per-user registry ---------------------------------------------------------------
# provision.json's registry section is the `user` hive only; the key is relative to HKCU.
$values = New-Object System.Collections.ArrayList
foreach ($rule in @($config.registry)) {
    if (-not $rule) { continue }
    $keyPath = 'HKCU:\' + [string]$rule.key
    $valueName = if ($rule.PSObject.Properties['name']) { [string]$rule.name } else { '' }
    $current = $null
    if (Test-Path -LiteralPath $keyPath) {
        $current = if ($valueName) {
            (Get-ItemProperty -LiteralPath $keyPath -Name $valueName -ErrorAction SilentlyContinue).$valueName
        } else {
            (Get-ItemProperty -LiteralPath $keyPath -ErrorAction SilentlyContinue).'(default)'
        }
    }
    [void]$values.Add([pscustomobject]@{
            key       = [string]$rule.key
            name      = $valueName
            configured = [string]$rule.value
            previous  = if ($null -ne $current) { [string]$current } else { $null }
        })
}
$values | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $RollbackDir 'registry.json') -Encoding utf8
Write-RollbackLog "rollback: captured $($values.Count) per-user value(s)"

# ---- what can be restored ------------------------------------------------------------
$notes = @'
wincloud first-boot rollback record

What is here
  services.json   service status and start type before first boot
  tasks.json      scheduled-task state before first boot
  registry.json   per-user values before Configure-Desktop re-applied them

How to restore a service
  sc.exe config <name> start= <auto|demand|disabled>
  sc.exe start <name>

How to restore a task
  Enable-ScheduledTask -TaskPath <path> -TaskName <leaf>

How to restore a per-user value
  Set-ItemProperty -Path "HKCU:\<key>" -Name "<name>" -Value <previous>

What is NOT restorable from here
  The build-time changes in the image - Defender policies and services, removed appx packages,
  WinRE, reserved storage and the pruned media paths. Their original values live in the source
  media, not in the installed system. Rebuild the image (or restore it from the source ISO) to undo
  those. docs/first-boot.md lists the cost and the rollback path for each one.
'@
Set-Content -LiteralPath (Join-Path $RollbackDir 'README.txt') -Value $notes -Encoding utf8
Write-RollbackLog "rollback: snapshot written to $RollbackDir"
exit 0
