#Requires -Version 5.1
<#
.SYNOPSIS
    Runs on the target machine at first logon and applies everything that needs a live system.
.DESCRIPTION
    The build pipeline never boots Windows, so this is the only place where network-dependent work
    happens: winget package installs and anything that must run against a running OS. Offline
    installers are already embedded in the image by the build, so they install without a network.

    winget is bootstrapped rather than assumed. On a freshly installed machine App Installer may
    still be registering itself, its source collection may be empty, and the packaged winget can be
    older than the manifests it is asked to resolve. All three are handled before any package
    install is attempted.

    Failures are logged and the run continues: aborting on the first hiccup would leave the machine
    in an unknown state with a partial log. The completion marker only appears when every step
    succeeded.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$PayloadDir = 'C:\Windows\Setup\Provision\payload',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log',
    [string]$DoneMarker = 'C:\Windows\Setup\Provision\provision.done',
    [int]$WingetRetries = 3,
    [int]$WingetWaitSeconds = 600
)

$ErrorActionPreference = 'Continue'
$failures = New-Object System.Collections.ArrayList

# Exit codes that mean "installed, reboot pending" rather than failure.
$successExitCodes = @(0, 1641, 3010)

function Write-ProvisionLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

# A winget entry is either the manifest id or an object carrying install options.
function Get-WingetId {
    param($Entry)
    if ($Entry -is [string]) { return $Entry }
    return [string]$Entry.id
}

# A command entry is either the command text or an object that adds retry options. Retrying exists
# because some commands are refused while another component is busy rather than broken, and a short
# backoff covers that. Refusals that last as long as a servicing queue does not belong here: the
# reserved-storage step polls for its own window in Disable-ReservedStorage.ps1 instead.
function Get-CommandText {
    param($Entry)
    if ($Entry -is [string]) { return $Entry }
    return [string]$Entry.run
}

function Get-CommandOption {
    param($Entry, [string]$Name, [int]$Default)
    if ($Entry -is [string]) { return $Default }
    $value = $Entry.$Name
    if ($null -eq $value) { return $Default }
    return [int]$value
}

function Resolve-Winget {
    $command = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    foreach ($candidate in @(
            (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'),
            'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\winget.exe'
        )) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

function Invoke-Winget {
    param(
        [Parameter(Mandatory)][string]$Winget,
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$IgnoreFailure
    )
    Write-ProvisionLog "winget $($Arguments -join ' ')"
    $output = & $Winget @Arguments 2>&1
    $code = $LASTEXITCODE
    $output | ForEach-Object { Write-ProvisionLog "  $_" }
    if ($code -ne 0 -and -not $IgnoreFailure) {
        throw "winget exited with code $code"
    }
    return $code
}

<#
    The guest can finish OOBE with a DHCP lease but no working resolver: the NAT in front of it
    answers late, and the first logon can land inside that window. Every winget call then fails with
    80072EE7 ("The server name or address could not be resolved") - which surfaces not as a DNS
    error but as "Failed when opening source(s)" on all eleven installs, three attempts each.

    Build 2026.12.03.31 lost its whole winget section that way, and with it the SSH server, so the
    image could not be reached at all. A plain name lookup costs nothing and needs no session, so it
    is the gate rather than the exit code of a command that returns 0 either way.
#>
function Wait-ForDnsReady {
    param([int]$WaitSeconds = 300)

    $name = 'cdn.winget.microsoft.com'
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            $null = [System.Net.Dns]::GetHostAddresses($name)
            Write-ProvisionLog "dns: $name resolved on attempt $attempt"
            return $true
        } catch {
            if ((Get-Date) -ge $deadline) {
                Write-ProvisionLog "dns: $name still does not resolve after $WaitSeconds seconds"
                return $false
            }
            Write-ProvisionLog "dns: $name does not resolve yet (attempt $attempt): $($_.Exception.Message)"
            Start-Sleep -Seconds 15
        }
    }
}

<#
    A source can be listed and still fail to open; `source update` prints "Failed to update source"
    and exits 0, and `source list` only proves a row exists. A search is the cheapest command that
    actually opens the index, so it doubles as the readiness probe.
#>
function Test-WingetSourceUsable {
    param([Parameter(Mandatory)][string]$Winget)

    $code = Invoke-Winget -Winget $Winget -Arguments @(
        'search', '--id', 'Microsoft.PowerShell', '--exact', '--source', 'winget',
        '--accept-source-agreements', '--disable-interactivity'
    ) -IgnoreFailure
    return ($code -eq 0)
}

<#
    App Installer registers its package the first time a user logs on, so winget can be missing for
    a few minutes after OOBE. Polling is cheaper than a failed build assumption.
#>
function Initialize-Winget {
    param([int]$WaitSeconds)

    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    $winget = $null
    while (-not $winget -and (Get-Date) -lt $deadline) {
        $winget = Resolve-Winget
        if (-not $winget) {
            Write-ProvisionLog 'winget not available yet, waiting'
            Start-Sleep -Seconds 15
        }
    }
    if (-not $winget) {
        Write-ProvisionLog "winget still unavailable after $WaitSeconds seconds"
        return $null
    }

    Write-ProvisionLog "winget: $winget"
    Write-ProvisionLog "winget version: $((& $winget --version 2>&1) -join ' ')"

    # Nothing below can work without a resolver, and the failure it produces names the source
    # rather than the network, so it is checked once here instead of eleven times later.
    if (-not (Wait-ForDnsReady -WaitSeconds $WaitSeconds)) {
        Write-ProvisionLog 'winget: no DNS, refusing to start the winget section'
        return $null
    }

    # Source metadata is refreshed on a schedule; a fresh image has never done it.
    Invoke-Winget -Winget $winget -Arguments @('source', 'update', '--disable-interactivity') -IgnoreFailure | Out-Null

    $sources = & $winget source list --disable-interactivity 2>&1
    if ($LASTEXITCODE -ne 0 -or -not ($sources -match 'winget')) {
        # A reset is the documented recovery for a corrupt or empty source collection.
        Write-ProvisionLog 'winget sources look broken, resetting'
        Invoke-Winget -Winget $winget -Arguments @('source', 'reset', '--force', '--disable-interactivity') -IgnoreFailure | Out-Null
        Invoke-Winget -Winget $winget -Arguments @('source', 'update', '--disable-interactivity') -IgnoreFailure | Out-Null
    }

    # The update above reports failure on stdout and still exits 0, so the source is opened for
    # real before the install loop starts. One reset covers a genuinely corrupt index; if it is
    # still unusable afterwards the section stops here rather than failing eleven packages three
    # times each and burying the reason.
    if (-not (Test-WingetSourceUsable -Winget $winget)) {
        Write-ProvisionLog 'winget: the winget source cannot be opened, resetting'
        Invoke-Winget -Winget $winget -Arguments @('source', 'reset', '--force', '--disable-interactivity') -IgnoreFailure | Out-Null
        Invoke-Winget -Winget $winget -Arguments @('source', 'update', '--disable-interactivity') -IgnoreFailure | Out-Null
        if (-not (Test-WingetSourceUsable -Winget $winget)) {
            Write-ProvisionLog 'winget: the winget source is still unusable after a reset; skipping the winget section'
            return $null
        }
    }

    # The winget shipped in the image is whatever Microsoft bundled at RTM; package manifests move on.
    Invoke-Winget -Winget $winget -Arguments @(
        'upgrade', '--id', 'Microsoft.AppInstaller', '--exact', '--silent', '--include-unknown',
        '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity'
    ) -IgnoreFailure | Out-Null

    # Settings are read from LocalState on every invocation, so writing the file is enough.
    $settingsPath = Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\LocalState\settings.json'
    if (Test-Path -LiteralPath (Split-Path -Parent $settingsPath)) {
        $settings = [ordered]@{
            '$schema'        = 'https://aka.ms/winget-settings.schema.json'
            source           = @{ autoUpdateIntervalInMinutes = 5 }
            installBehavior  = @{ disableInstallNotes = $true }
            network          = @{ downloader = 'default' }
            telemetry        = @{ disable = $true }
            interactivity    = @{ disable = $true }
            logging          = @{ level = 'verbose' }
        }
        ($settings | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $settingsPath -Encoding utf8
        Write-ProvisionLog "winget settings written: $settingsPath"
    } else {
        Write-ProvisionLog 'App Installer LocalState missing, settings not written'
    }

    return $winget
}

New-Item -ItemType Directory -Path (Split-Path -Parent $LogPath) -Force | Out-Null
New-Item -ItemType Directory -Path (Split-Path -Parent $DoneMarker) -Force | Out-Null

Write-ProvisionLog '=== wincloud provisioning start ==='
Write-ProvisionLog "config: $ConfigPath"

if (Test-Path -LiteralPath $DoneMarker) {
    Write-ProvisionLog 'completion marker exists, nothing to do'
    exit 0
}
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-ProvisionLog "config not found, nothing to do: $ConfigPath"
    exit 1
}

# ---- one instance at a time ----------------------------------------------------------
# A resumed logon can start this script while the original run is still working, and two runs would
# interleave their writes to provision-state.json. The mutex is what makes the resume task safe to
# leave registered for the whole run.
$mutex = New-Object System.Threading.Mutex($false, 'Global\wincloud-firstboot')
$ownsMutex = $false
try {
    $ownsMutex = $mutex.WaitOne(0)
} catch [System.Threading.AbandonedMutexException] {
    $ownsMutex = $true
}
if (-not $ownsMutex) {
    Write-ProvisionLog 'another instance is already running, nothing to do'
    exit 0
}

# -Encoding utf8 is required, not cosmetic: 04 writes provision.json as UTF-8 and Windows PowerShell
# 5.1 decodes Get-Content as ANSI by default, which turned the preset's Chinese reasons into
# mojibake in Provision.log. Every script that reads the config does the same.
$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json

# ---- survive a restart ---------------------------------------------------------------
# First boot is triggered once: the answer file's FirstLogonCommands fire on the first logon and the
# autologon it uses is spent by them. Windows Update is deliberately left reachable until the last
# step, and it restarts the machine when it has updates ready - on 2026.12.03.33 it did that twice,
# at 02:28 and 02:31, while the reserved storage step was still polling for an idle servicing stack.
# The machine came back to the logon screen with no session, so the rest of the run never happened
# and provision.done was never written.
#
# Two things make that recoverable. The answer file keeps autologon available for more than one
# logon, and this task is what the resulting session runs. It is registered for the whole run and
# removed at the end, so an ordinary logon later does not start provisioning again.
$ResumeTaskName = 'wincloud-firstboot-resume'
try {
    $resumeAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
    $resumeTrigger = New-ScheduledTaskTrigger -AtLogOn
    $resumeSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 6)
    # RunLevel Highest is not a detail: without an explicit principal the task inherits a limited
    # token, and the resumed run cannot write C:\Windows\Setup, disable a task or touch HKLM - the
    # first attempt at this fix did exactly that and the resumed run was useless.
    $resumePrincipal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" `
        -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $ResumeTaskName -Action $resumeAction -Trigger $resumeTrigger `
        -Principal $resumePrincipal -Settings $resumeSettings -Force | Out-Null
    Write-ProvisionLog "resume task registered: $ResumeTaskName runs this script at logon until it completes"
} catch {
    Write-ProvisionLog "could not register the resume task: $($_.Exception.Message)"
}

# Windows Update's own restart is the one that has to be stopped where it can be: with a user
# logged on, this policy makes the client postpone it. It does not cover a restart that
# TrustedInstaller initiates, which is why the resume task above exists as well.
if ($config.windowsUpdate -and $config.windowsUpdate.disableAtEnd) {
    try {
        $auKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
        # New-Item -Force on an existing registry key wipes its values in Windows PowerShell 5.1:
        # measured on 2026.12.04.34, a resumed run recreated this key and deleted the NoAutoUpdate
        # and AUOptions the final Windows Update step had written, so the image lost two policies.
        if (-not (Test-Path -LiteralPath $auKey)) {
            New-Item -Path $auKey -Force | Out-Null
        }
        Set-ItemProperty -LiteralPath $auKey -Name 'NoAutoRebootWithLoggedOnUsers' -Value 1 -Type DWord
        Write-ProvisionLog 'windows update: automatic restart with a logged-on user suppressed for this run'
    } catch {
        Write-ProvisionLog "windows update: could not suppress the automatic restart: $($_.Exception.Message)"
    }
}

# ---- resumable state ----------------------------------------------------------------
# The completion marker only says "everything succeeded". When one step fails the marker stays
# absent and the next run used to redo every earlier step, including Edge removal and the winget
# installs. This file records each major step so a rerun skips what already landed. It is written
# after every section; a successful run writes the marker, which makes the file irrelevant.
$statePath = Join-Path (Split-Path -Parent $DoneMarker) 'provision-state.json'
$stepState = @{}
if (Test-Path -LiteralPath $statePath) {
    try {
        $loadedState = Get-Content -LiteralPath $statePath -Raw -Encoding utf8 | ConvertFrom-Json
        foreach ($property in $loadedState.PSObject.Properties) {
            if ($property.Name -ne 'schema' -and $property.Name -ne 'updatedAt') {
                $stepState[$property.Name] = [string]$property.Value
            }
        }
    } catch {
        Write-ProvisionLog "state file unreadable, starting from scratch: $($_.Exception.Message)"
    }
}

function Save-ProvisionState {
    $payload = [ordered]@{ schema = 1; updatedAt = (Get-Date).ToString('o') }
    foreach ($key in $stepState.Keys) { $payload[$key] = $stepState[$key] }
    $payload | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $statePath -Encoding utf8
}

function Test-StepComplete {
    param([string]$Name)
    return ($stepState.ContainsKey($Name) -and $stepState[$Name] -eq 'ok')
}

# A section is marked ok only when it added no failure. The existing try/catch blocks stay inside
# the body unchanged, so the failure names in the log are still the ones they always were.
function Invoke-ProvisionSection {
    param([string]$Name, [scriptblock]$Body)
    if (Test-StepComplete $Name) {
        Write-ProvisionLog "step already complete, skipping: $Name"
        return
    }
    $before = $failures.Count
    & $Body
    $status = if ($failures.Count -eq $before) { 'ok' } else { 'failed' }
    $stepState[$Name] = $status
    Save-ProvisionState
    Write-ProvisionLog "step ${Name}: $status"
}

# ---- rollback snapshot --------------------------------------------------------------
# Capture what the first boot is about to change before it changes it. Build-time registry edits
# are already baked into the image and cannot be undone here; the snapshot covers the live steps
# (services, tasks, per-user values), which is the part a rerun or a person can restore.
$rollbackScript = Join-Path (Split-Path -Parent $ConfigPath) 'Save-RollbackState.ps1'
Invoke-ProvisionSection -Name 'rollback' -Body {
    if (-not (Test-Path -LiteralPath $rollbackScript)) {
        Write-ProvisionLog 'rollback snapshot script is missing, continuing without one'
        return
    }
    try {
        & $rollbackScript -ConfigPath $ConfigPath -LogPath $LogPath
        if (-not $?) {
            Write-ProvisionLog 'rollback snapshot reported failures, see log above'
            [void]$failures.Add('rollback')
        }
    } catch {
        Write-ProvisionLog "rollback snapshot threw: $($_.Exception.Message)"
        [void]$failures.Add('rollback')
    }
}

# ---- per-user settings and desktop ---------------------------------------------------
# provision.json carries only the preset's `user`-hive rules. 04-service-image already wrote them
# into the new-user profile template, but the theme applied on the first logon overwrites several
# of them, so they are re-applied to the account that exists - and the desktop is repainted, which
# the script also handles. See provision/Configure-Desktop.ps1.
$desktopScript = Join-Path (Split-Path -Parent $ConfigPath) 'Configure-Desktop.ps1'
Invoke-ProvisionSection -Name 'desktop' -Body {
if ((Test-Path -LiteralPath $desktopScript) -and @($config.registry).Count -gt 0) {
    Write-ProvisionLog '--- desktop configuration ---'
    try {
        & $desktopScript -ConfigPath $ConfigPath -LogPath $LogPath
        if (-not $?) {
            Write-ProvisionLog 'desktop configuration reported failures, see log above'
            [void]$failures.Add('desktop')
        }
    } catch {
        Write-ProvisionLog "desktop configuration threw: $($_.Exception.Message)"
        [void]$failures.Add('desktop')
    }
}
}

# ---- languages ----------------------------------------------------------------------
# The packs are installed into the image at build time; this step proves they are there and puts
# them on the user's language list with the preset's default first. See Configure-Languages.ps1.
$languageScript = Join-Path (Split-Path -Parent $ConfigPath) 'Configure-Languages.ps1'
Invoke-ProvisionSection -Name 'languages' -Body {
if ((Test-Path -LiteralPath $languageScript) -and $config.languages) {
    Write-ProvisionLog '--- language configuration ---'
    try {
        & $languageScript -ConfigPath $ConfigPath -LogPath $LogPath
        if (-not $?) {
            Write-ProvisionLog 'language configuration reported failures, see log above'
            [void]$failures.Add('languages')
        }
    } catch {
        Write-ProvisionLog "language configuration threw: $($_.Exception.Message)"
        [void]$failures.Add('languages')
    }
}
}

# ---- winget ------------------------------------------------------------------------
Invoke-ProvisionSection -Name 'winget' -Body {
$wingetPackages = @($config.winget | Where-Object { $_ })
$winget = $null
if ($wingetPackages.Count -gt 0) {
    $winget = Initialize-Winget -WaitSeconds $WingetWaitSeconds
    if (-not $winget) {
        foreach ($package in $wingetPackages) { [void]$failures.Add("winget:$(Get-WingetId $package)") }
    }
}

foreach ($package in $wingetPackages) {
    if (-not $winget) { break }
    # An entry is either the manifest id or an object that adds install options. scope matters:
    # a per-user portable package is invisible to a SYSTEM scheduled task, so RAMMap has to be
    # installed machine-wide to land under Program Files.
    $id = Get-WingetId $package
    $scope = if ($package -isnot [string] -and $package.scope) { [string]$package.scope } else { '' }
    $arguments = @('install', '--id', $id, '--exact', '--silent', '--disable-interactivity',
        '--accept-package-agreements', '--accept-source-agreements')
    if ($scope) { $arguments += @('--scope', $scope) }

    $installed = $false
    for ($attempt = 1; $attempt -le $WingetRetries -and -not $installed; $attempt++) {
        Write-ProvisionLog "winget install $id$(if ($scope) { " --scope $scope" }) (attempt $attempt/$WingetRetries)"
        $output = & $winget @arguments 2>&1
        $code = $LASTEXITCODE
        $output | ForEach-Object { Write-ProvisionLog "  $_" }
        if ($code -eq 0) {
            $installed = $true
        } elseif (@($output) -match 'already installed|No applicable update found|No available upgrade found') {
            Write-ProvisionLog '  already present'
            $installed = $true
        } else {
            Start-Sleep -Seconds (10 * $attempt)
        }
    }
    if (-not $installed) {
        Write-ProvisionLog "winget failed: $id"
        [void]$failures.Add("winget:$id")
    }
}
}

# ---- offline installers ------------------------------------------------------------
# These are embedded in the image, so they install with no network access.
Invoke-ProvisionSection -Name 'offline' -Body {
foreach ($item in @($config.offline)) {
    if (-not $item) { continue }
    # run:false entries are shipped for later use (RAMMap is driven by a scheduled task), not
    # executed at first logon.
    if ($item.run -eq $false) {
        Write-ProvisionLog "payload staged for later use, not executed: $($item.name)"
        continue
    }
    $label = if ($item.name) { [string]$item.name } else { [string]$item.path }
    try {
        $file = [string]$item.path
        if (-not (Test-Path -LiteralPath $file)) { throw "installer missing: $file" }

        if ($item.sha256) {
            $actual = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actual -ne ([string]$item.sha256).ToLowerInvariant()) {
                throw "hash mismatch (expected $($item.sha256), got $actual)"
            }
            Write-ProvisionLog "hash verified: $file"
        }

        $arguments = @($item.args)
        Write-ProvisionLog "install $label : $file $($arguments -join ' ')"
        $process = Start-Process -FilePath $file -ArgumentList $arguments -Wait -PassThru -NoNewWindow
        if ($successExitCodes -notcontains $process.ExitCode) {
            throw "exit code $($process.ExitCode)"
        }
        if ($process.ExitCode -ne 0) {
            Write-ProvisionLog "  exit $($process.ExitCode) means reboot pending, treated as success"
        }
        Write-ProvisionLog "installed: $label"
    } catch {
        Write-ProvisionLog "offline install failed: $label - $($_.Exception.Message)"
        [void]$failures.Add("offline:$label")
    }
}
}

# ---- Edge removal ---------------------------------------------------------------------
# Before the access and shell steps: removal drives Edge's own setup.exe, which restarts shell
# processes, and nothing after this point should race with that.
$edgeScript = Join-Path (Split-Path -Parent $ConfigPath) 'Remove-Edge.ps1'
Invoke-ProvisionSection -Name 'edge' -Body {
if ((Test-Path -LiteralPath $edgeScript) -and $config.edge -and $config.edge.remove) {
    Write-ProvisionLog '--- Edge removal ---'
    try {
        & $edgeScript -ConfigPath $ConfigPath -LogPath $LogPath
        if (-not $?) {
            Write-ProvisionLog 'Edge removal reported failures, see log above'
            [void]$failures.Add('edge')
        }
    } catch {
        Write-ProvisionLog "Edge removal threw: $($_.Exception.Message)"
        [void]$failures.Add('edge')
    }
}
}

# ---- OneDrive removal -----------------------------------------------------------------
# Right after Edge: both are vendor uninstallers that a user could otherwise be prompted to run,
# and both are quick. Nothing later depends on either being present.
$oneDriveScript = Join-Path (Split-Path -Parent $ConfigPath) 'Remove-OneDrive.ps1'
Invoke-ProvisionSection -Name 'onedrive' -Body {
if ((Test-Path -LiteralPath $oneDriveScript) -and $config.onedrive -and $config.onedrive.remove) {
    Write-ProvisionLog '--- OneDrive removal ---'
    try {
        & $oneDriveScript -ConfigPath $ConfigPath -LogPath $LogPath
        if (-not $?) {
            Write-ProvisionLog 'OneDrive removal reported failures, see log above'
            [void]$failures.Add('onedrive')
        }
    } catch {
        Write-ProvisionLog "OneDrive removal threw: $($_.Exception.Message)"
        [void]$failures.Add('onedrive')
    }
}
}

# ---- remote access and privilege escalation -----------------------------------------
# Before the shell step: OpenSSH Server creates HKLM\SOFTWARE\OpenSSH, which Configure-Shell
# writes DefaultShell into.
$accessScript = Join-Path (Split-Path -Parent $ConfigPath) 'Configure-Access.ps1'
Invoke-ProvisionSection -Name 'access' -Body {
if ((Test-Path -LiteralPath $accessScript) -and ($config.features -or $config.sudo)) {
    Write-ProvisionLog '--- access configuration ---'
    try {
        & $accessScript -ConfigPath $ConfigPath -LogPath $LogPath
        if (-not $?) {
            Write-ProvisionLog 'access configuration reported failures, see log above'
            [void]$failures.Add('access')
        }
    } catch {
        Write-ProvisionLog "access configuration threw: $($_.Exception.Message)"
        [void]$failures.Add('access')
    }
}
}

# ---- shell, prompt and git defaults -------------------------------------------------
# Runs after the packages above so pwsh, coreutils, oh-my-posh and git exist on disk.
$configureScript = Join-Path (Split-Path -Parent $ConfigPath) 'Configure-Shell.ps1'
Invoke-ProvisionSection -Name 'shell' -Body {
if ((Test-Path -LiteralPath $configureScript) -and $config.shell) {
    Write-ProvisionLog '--- shell configuration ---'
    try {
        & $configureScript -ConfigPath $ConfigPath -PayloadDir $PayloadDir -LogPath $LogPath
        if (-not $?) {
            Write-ProvisionLog 'shell configuration reported failures, see log above'
            [void]$failures.Add('shell')
        }
    } catch {
        Write-ProvisionLog "shell configuration threw: $($_.Exception.Message)"
        [void]$failures.Add('shell')
    }
} elseif (-not $config.shell) {
    Write-ProvisionLog 'no shell section configured, skipping'
}
}

# ---- PowerToys ----------------------------------------------------------------------
# After the winget step: the DSC binary lives in the installed package.
$powerToysScript = Join-Path (Split-Path -Parent $ConfigPath) 'Configure-PowerToys.ps1'
Invoke-ProvisionSection -Name 'powertoys' -Body {
if ((Test-Path -LiteralPath $powerToysScript) -and $config.powerToys) {
    Write-ProvisionLog '--- PowerToys configuration ---'
    try {
        & $powerToysScript -ConfigPath $ConfigPath -LogPath $LogPath
        if (-not $?) {
            Write-ProvisionLog 'PowerToys configuration reported failures, see log above'
            [void]$failures.Add('powertoys')
        }
    } catch {
        Write-ProvisionLog "PowerToys configuration threw: $($_.Exception.Message)"
        [void]$failures.Add('powertoys')
    }
}
}

# ---- memory -------------------------------------------------------------------------
$memoryScript = Join-Path (Split-Path -Parent $ConfigPath) 'Configure-Memory.ps1'
Invoke-ProvisionSection -Name 'memory' -Body {
if ((Test-Path -LiteralPath $memoryScript) -and $config.memory) {
    Write-ProvisionLog '--- memory configuration ---'
    try {
        & $memoryScript -ConfigPath $ConfigPath -PayloadDir $PayloadDir -LogPath $LogPath
        if (-not $?) {
            Write-ProvisionLog 'memory configuration reported failures, see log above'
            [void]$failures.Add('memory')
        }
    } catch {
        Write-ProvisionLog "memory configuration threw: $($_.Exception.Message)"
        [void]$failures.Add('memory')
    }
}
}

# ---- network stack tuning -----------------------------------------------------------
# Last before the free-form commands: the per-adapter Nagle flags need live interfaces, which
# only exist once the machine has booted.
$networkScript = Join-Path (Split-Path -Parent $ConfigPath) 'Configure-Network.ps1'
Invoke-ProvisionSection -Name 'network' -Body {
if ((Test-Path -LiteralPath $networkScript) -and $config.network) {
    Write-ProvisionLog '--- network configuration ---'
    try {
        & $networkScript -ConfigPath $ConfigPath -LogPath $LogPath
        if (-not $?) {
            Write-ProvisionLog 'network configuration reported failures, see log above'
            [void]$failures.Add('network')
        }
    } catch {
        Write-ProvisionLog "network configuration threw: $($_.Exception.Message)"
        [void]$failures.Add('network')
    }
}
}

# ---- scheduled tasks ------------------------------------------------------------------
# Offline edits of Windows\System32\Tasks would mean writing an undocumented binary format, and
# deleting a task file makes Task Scheduler log an error every time anything enumerates the
# folder. The supported path is the live cmdlet, and disabling is reversible with
# Enable-ScheduledTask, so this stays a first-boot step rather than a build-time prune.
# A name that this build does not ship is logged and skipped: task names move between releases,
# and a hard failure here would mark an otherwise good machine as failed.
Invoke-ProvisionSection -Name 'tasks' -Body {
foreach ($taskName in @($config.tasks)) {
    if (-not $taskName) { continue }
    $taskPath = Split-Path -Parent $taskName
    $taskLeaf = Split-Path -Leaf $taskName
    Write-ProvisionLog "disable task: $taskName"
    $existing = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskLeaf -ErrorAction SilentlyContinue
    if (-not $existing) {
        Write-ProvisionLog '  not present on this build, skipped'
        continue
    }
    try {
        Disable-ScheduledTask -InputObject $existing -ErrorAction Stop | Out-Null
        Write-ProvisionLog '  disabled'
    } catch {
        Write-ProvisionLog "  disable failed: $($_.Exception.Message)"
        [void]$failures.Add("task:$taskName")
    }
}
}

# ---- commands ----------------------------------------------------------------------
Invoke-ProvisionSection -Name 'commands' -Body {
foreach ($entry in @($config.commands)) {
    if (-not $entry) { continue }
    $command = Get-CommandText $entry
    $attempts = [math]::Max(1, (Get-CommandOption -Entry $entry -Name 'retries' -Default 1))
    $delay = [math]::Max(0, (Get-CommandOption -Entry $entry -Name 'retryDelaySeconds' -Default 0))

    $succeeded = $false
    for ($attempt = 1; $attempt -le $attempts -and -not $succeeded; $attempt++) {
        if ($attempt -eq 1) {
            Write-ProvisionLog "command: $command"
        } else {
            Write-ProvisionLog "retrying in $delay seconds (attempt $attempt/$attempts): $command"
            Start-Sleep -Seconds $delay
        }
        try {
            & cmd.exe /c $command 2>&1 | ForEach-Object { Write-ProvisionLog "  $_" }
            $code = $LASTEXITCODE
            if ($code -eq 0) {
                $succeeded = $true
            } else {
                Write-ProvisionLog "  non-zero exit: $code"
            }
        } catch {
            Write-ProvisionLog "command failed: $command - $($_.Exception.Message)"
        }
    }
    if (-not $succeeded) { [void]$failures.Add("command:$command") }
}
}

# ---- packages Windows Update re-installs --------------------------------------------
# Last, and only for the appx rules the preset marks firstBoot. Removing a provisioned package does
# not bind Windows Update: during the first boot it delivered newer builds of DevHome and the
# CrossDevice backend (0.100 -> 0.2100 and 1.26062 -> 1.26102 on the 2026-12-01 image), and both
# registered again. Running after the commands also gives those deployments time to land, because
# a removal that races one is refused rather than queued.
$reinstalledScript = Join-Path (Split-Path -Parent $ConfigPath) 'Remove-ReinstalledApps.ps1'
Invoke-ProvisionSection -Name 'reinstalledApps' -Body {
if ((Test-Path -LiteralPath $reinstalledScript) -and @($config.firstBootApps).Count -gt 0) {
    Write-ProvisionLog '--- re-installed appx packages ---'
    try {
        & $reinstalledScript -ConfigPath $ConfigPath -LogPath $LogPath
        if (-not $?) {
            Write-ProvisionLog 're-installed appx removal reported failures, see log above'
            [void]$failures.Add('reinstalledApps')
        }
    } catch {
        Write-ProvisionLog "re-installed appx removal threw: $($_.Exception.Message)"
        [void]$failures.Add('reinstalledApps')
    }
}
}

# ---- Windows Update off for good ---------------------------------------------------
# This is deliberately the last step. The language packs are Features on Demand with no payload in
# the image, and the re-installed appx pass above only works after Windows Update has delivered its
# newer packages. Turning the client off before either of those leaves the machine half-configured.
# The script closes the services, the AU/UX policies and the UpdateOrchestrator tasks, then reads
# each one back; a single reachable entry point makes it exit 1 and this step is recorded as failed.
if ($config.windowsUpdate -and $config.windowsUpdate.disableAtEnd) {
Invoke-ProvisionSection -Name 'windowsUpdate' -Body {
    $updateScript = Join-Path (Split-Path -Parent $ConfigPath) 'Disable-WindowsUpdate.ps1'
    Write-ProvisionLog '--- Windows Update off ---'
    if (-not (Test-Path -LiteralPath $updateScript)) {
        Write-ProvisionLog "Windows Update disable script is missing: $updateScript"
        [void]$failures.Add('windowsUpdate')
    } else {
        $updateOutput = & $updateScript 2>&1
        $updateCode = $LASTEXITCODE
        $updateOutput | ForEach-Object { Write-ProvisionLog "  $_" }
        if ($updateCode -ne 0) {
            Write-ProvisionLog "Windows Update disable exited with code $updateCode"
            [void]$failures.Add('windowsUpdate')
        }
    }
}
}

# ---- completion --------------------------------------------------------------------
# The resume task and the extra autologon are only there to carry an interrupted run across a
# restart. Once everything landed they are removed, so the next logon is an ordinary one.
Unregister-ScheduledTask -TaskName $ResumeTaskName -Confirm:$false -ErrorAction SilentlyContinue
try {
    $winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    Set-ItemProperty -LiteralPath $winlogon -Name 'AutoAdminLogon' -Value '0' -ErrorAction SilentlyContinue
    Remove-ItemProperty -LiteralPath $winlogon -Name 'DefaultPassword' -ErrorAction SilentlyContinue
} catch {
    Write-ProvisionLog "could not clear the autologon settings: $($_.Exception.Message)"
}

if ($failures.Count -eq 0) {
    Set-Content -LiteralPath $DoneMarker -Value ((Get-Date).ToString('o')) -Encoding utf8
    Write-ProvisionLog '=== provisioning complete ==='
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    exit 0
}

Write-ProvisionLog "=== provisioning finished with $($failures.Count) failure(s) ==="
foreach ($failure in $failures) { Write-ProvisionLog "  failed: $failure" }
Write-ProvisionLog 'marker not written; rerun this script to retry'
if ($ownsMutex) { $mutex.ReleaseMutex() }
exit 1
