#Requires -Version 5.1
<#
.SYNOPSIS
    Removes OneDrive from the installed system at first logon.
.DESCRIPTION
    OneDrive in the retail image is not an Appx package: it is a Win32 program that
    C:\Windows\System32\OneDriveSetup.exe installs per user during OOBE. So there is no
    provisioned package for 04-service-image to drop, and Remove-AppxPackage has nothing to act on.

    The installers stay in the image on purpose: on the mounted image their ACL is
    TrustedInstaller-owned and changing it makes DISM refuse to commit, so the binaries are only
    deleted here, at first boot. OOBE therefore still runs the per-user installer once, which
    leaves the program directory and an empty OneDrive folder in the profile. This script removes
    all of it, and also covers images that already had OneDrive installed (in-place upgrade, a
    Store-delivered update, a hand-built image):

      1. Run the vendor's own uninstaller (OneDriveSetup.exe /uninstall) while it still exists.
         That is the only step that also cleans HKCR/HKLM registrations other components query.
      2. Delete what the uninstaller leaves behind: the per-profile program and settings directories,
         and ProgramData caches. Files an OOBE broker still has mapped are queued for deletion at
         next boot instead of being reported as a failure.
      3. Delete the setup binaries from System32 and SysWOW64, if they are still there.

    The machine policy DisableFileSyncNGSC=1 is written at build time (preset registry section) and
    keeps the sync engine from starting even if some component restores the binaries.

    A failure here is logged and reported, never fatal: the image stays usable without OneDrive even
    if one directory refuses to delete.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log'
)

$ErrorActionPreference = 'Continue'

function Write-OneDriveLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

# Files under System32 are owned by TrustedInstaller; takeown/icacls are what the WinRE removal in
# first-boot commands already uses for the same reason.
function Remove-SystemFile {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    & takeown.exe /f $Path /a | Out-Null
    & icacls.exe $Path /grant '*S-1-5-32-544:F' | Out-Null
    try {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        Write-OneDriveLog "removed: $Path"
        return $true
    } catch {
        Write-OneDriveLog "could not remove ${Path}: $($_.Exception.Message)"
        return $false
    }
}

# The per-user OneDrive directory keeps an ACL for the installing user, so an administrator (let
# alone SYSTEM, for other profiles) gets "access to the path 'adal.dll' is denied" even after the
# process is gone. Take the tree over before deleting it.
#
# A file can still be locked: measured on build 2026.11.29 OOBE's UserOOBEBroker had
# FileCoAuthLib64.dll mapped, so the delete failed with access denied. Locked files are scheduled
# through PendingFileRenameOperations instead, which the session manager acts on before the next
# boot - the tree is empty by the time anyone can look at it.
function Remove-Tree {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    & takeown.exe /f $Path /r /d y 2>&1 | Out-Null
    & icacls.exe $Path /grant '*S-1-5-32-544:F' /t /c 2>&1 | Out-Null
    try {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
        Write-OneDriveLog "removed: $Path"
        return $true
    } catch {
        Write-OneDriveLog "could not remove ${Path}: $($_.Exception.Message)"
        return (Register-PendingDelete -Root $Path)
    }
}

# PendingFileRenameOperations is a REG_MULTI_SZ read once by Session Manager at boot. It is a flat
# list of pairs: "\??\<path>" followed by an empty string means "delete this entry". Directories can
# be deleted the same way, so they come after the files they hold, deepest first, and each one is
# empty by the time its own entry is reached.
function Register-PendingDelete {
    param([Parameter(Mandatory)][string]$Root)

    $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
    $files = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction SilentlyContinue |
            Sort-Object -Property { $_.FullName.Length } -Descending)
    $directories = @(Get-ChildItem -LiteralPath $Root -Recurse -Directory -Force -ErrorAction SilentlyContinue |
            Sort-Object -Property { $_.FullName.Length } -Descending)
    # -Recurse never returns the root itself, and the root is the entry that removes the OneDrive
    # directory. Its parent (AppData\Local\Microsoft) is shared and has to stay.
    $rootItem = @(Get-Item -LiteralPath $Root -Force -ErrorAction SilentlyContinue)
    $items = @($files) + @($directories) + @($rootItem)
    if ($items.Count -eq 0) { return $false }

    $entries = New-Object System.Collections.ArrayList
    # Existing entries are copied as pairs before anything is appended. Filtering out the empty
    # strings - a plain truthiness test - drops the second half of every delete pair queued by
    # another component and shifts the whole list by one, so the pairs after it no longer mean what
    # they say.
    $existing = @((Get-ItemProperty -Path $key -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue).PendingFileRenameOperations)
    for ($i = 0; $i + 1 -lt $existing.Count; $i += 2) {
        [void]$entries.Add([string]$existing[$i])
        [void]$entries.Add([string]$existing[$i + 1])
    }
    foreach ($item in $items) {
        [void]$entries.Add('\??\' + $item.FullName)
        [void]$entries.Add('')
    }
    New-ItemProperty -Path $key -Name 'PendingFileRenameOperations' -PropertyType MultiString `
        -Value ([string[]]$entries.ToArray()) -Force | Out-Null
    Write-OneDriveLog "scheduled for deletion at next boot: $($files.Count) file(s) and $($directories.Count + $rootItem.Count) directory(ies) under $Root"
    return $true
}

Write-OneDriveLog '=== OneDrive removal start ==='

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-OneDriveLog "config not found: $ConfigPath"
    exit 1
}

$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
if (-not $config.onedrive -or $config.onedrive.remove -ne $true) {
    Write-OneDriveLog 'OneDrive removal not configured, nothing to do'
    exit 0
}

$failures = New-Object System.Collections.ArrayList
$setupCandidates = @(
    (Join-Path $env:SystemRoot 'System32\OneDriveSetup.exe'),
    (Join-Path $env:SystemRoot 'SysWOW64\OneDriveSetup.exe')
)

# ---- 1. vendor uninstaller -----------------------------------------------------------
$setup = @($setupCandidates | Where-Object { Test-Path -LiteralPath $_ }) | Select-Object -First 1
if ($setup) {
    Write-OneDriveLog "running uninstaller: $setup /uninstall"
    try {
        $process = Start-Process -FilePath $setup -ArgumentList '/uninstall' -Wait -PassThru -NoNewWindow
        Write-OneDriveLog "  exit code $($process.ExitCode)"
    } catch {
        Write-OneDriveLog "  uninstaller failed: $($_.Exception.Message)"
        [void]$failures.Add('uninstall')
    }
} else {
    Write-OneDriveLog 'OneDriveSetup.exe not present; cleaning leftovers only'
}

# ---- 2. per-profile and machine leftovers --------------------------------------------
# OneDrive 26.x runs several binaries out of the per-user directory: OneDrive.exe,
# OneDrive.Sync.Service.exe, OneDriveWidgetHost.exe. Their names change between versions, so stop
# whatever currently runs from inside the OneDrive directory instead of matching names. A process
# still running would keep its own directory locked and the delete below would fail.
function Stop-OneDriveProcesses {
    $running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
            $_.Path -and $_.Path -like '*\Microsoft\OneDrive\*'
        })
    if ($running.Count -eq 0) { return }
    Write-OneDriveLog "stopping $($running.Count) OneDrive process(es): $(($running | ForEach-Object { $_.Name }) -join ', ')"
    $running | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
}

Stop-OneDriveProcesses

$leftovers = New-Object System.Collections.ArrayList
[void]$leftovers.Add((Join-Path $env:ProgramData 'Microsoft OneDrive'))
foreach ($userDir in @(Get-ChildItem -Path (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue)) {
    [void]$leftovers.Add((Join-Path $userDir.FullName 'AppData\Local\Microsoft\OneDrive'))
    [void]$leftovers.Add((Join-Path $userDir.FullName 'AppData\Roaming\Microsoft\OneDrive'))
    # The visible folder in the profile is created by the per-user installer and the uninstaller
    # leaves it behind: empty and ReadOnly (measured on 2026.11.30.22, C:\Users\admin\OneDrive,
    # 0 items). Only an empty one is removed - on an in-place upgrade it can still hold files the
    # user synced, and those are not ours to delete.
    $profileFolder = Join-Path $userDir.FullName 'OneDrive'
    if (Test-Path -LiteralPath $profileFolder) {
        if (@(Get-ChildItem -LiteralPath $profileFolder -Force -ErrorAction SilentlyContinue).Count -eq 0) {
            [void]$leftovers.Add($profileFolder)
        } else {
            Write-OneDriveLog "kept (not empty): $profileFolder"
        }
    }
}

foreach ($path in $leftovers) {
    if (-not (Remove-Tree -Path $path)) {
        # A locked directory is reported, not fatal: the image is still usable without OneDrive.
        [void]$failures.Add("leftover:$path")
    }
}

# ---- 3. setup binaries ---------------------------------------------------------------
# Without these there is nothing to reinstall from at the next sign-in.
$removedBinaries = 0
foreach ($candidate in $setupCandidates) {
    if (Remove-SystemFile -Path $candidate) { $removedBinaries++ }
}
Write-OneDriveLog "setup binaries removed: $removedBinaries"

# ---- verification --------------------------------------------------------------------
# Check by path, not by process name: the 26.x build splits into OneDrive.exe,
# OneDrive.Sync.Service.exe and OneDriveWidgetHost.exe, and the next version may add another.
$remainingProcess = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Path -and $_.Path -like '*\Microsoft\OneDrive\*'
    })
if ($remainingProcess.Count -gt 0) {
    Write-OneDriveLog "OneDrive still running: $(($remainingProcess | ForEach-Object { "$($_.Name) ($($_.Id))" }) -join ', ')"
    [void]$failures.Add('process')
}

$remainingPrograms = @(
    Get-ChildItem -Path (Join-Path $env:SystemDrive 'Users') -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -like '*\Microsoft\OneDrive\*' } | Select-Object -First 3
)
# Files that were locked and queued for deletion at next boot are still on disk; that is the
# expected state, not a failure.
$pendingDeletes = @(
    (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' `
            -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue).PendingFileRenameOperations |
        Where-Object { $_ -like '*\Microsoft\OneDrive\*' }
)
if ($remainingPrograms.Count -gt 0 -and $pendingDeletes.Count -eq 0) {
    Write-OneDriveLog "OneDrive files still on disk: $($remainingPrograms[0].FullName)"
    [void]$failures.Add('binary')
} elseif ($remainingPrograms.Count -gt 0) {
    Write-OneDriveLog "leftovers queued for deletion at next boot: $($pendingDeletes.Count) file(s)"
}

$remainingSetup = @($setupCandidates | Where-Object { Test-Path -LiteralPath $_ })
if ($remainingSetup.Count -gt 0) {
    Write-OneDriveLog "OneDriveSetup.exe still present: $($remainingSetup -join ', ')"
    [void]$failures.Add('setup')
}

if ($failures.Count -gt 0) {
    Write-OneDriveLog "OneDrive removal finished with problems: $($failures -join ', ')"
    Write-OneDriveLog '=== OneDrive removal incomplete ==='
    exit 1
}

Write-OneDriveLog 'OneDrive removed: no process, no OneDrive.exe, no OneDriveSetup.exe'
Write-OneDriveLog '=== OneDrive removal complete ==='
exit 0
