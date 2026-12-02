#Requires -Version 5.1
<#
.SYNOPSIS
    Repacks the serviced media tree into a bootable ISO with dual BIOS/UEFI boot data.
.DESCRIPTION
    oscdimg ships with the Windows ADK Deployment Tools, not with the base runner image, and the
    Windows SDK does not include it. The workflow installs the ADK; this script resolves the tool
    from the known locations and fails with instructions rather than downloading an executable from
    a symbol server the way some builder scripts do.

    UEFI boot image is passed explicitly because -bootdata:2 without it produces an ISO that
    installs in a VM but is not UEFI-bootable on real hardware.
#>
[CmdletBinding()]
param(
    [string]$BuildRoot = 'C:\winbuild',
    [string]$OutputName = 'windows-debloated.iso',
    # Physical-machine variant: no answer file, so Setup asks for the disk itself. See the
    # documentation block at the top of the physical section below.
    [switch]$Physical
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\Common.psm1') -Force

$mediaDir = Join-Path $BuildRoot 'media'
$outDir = Join-Path $BuildRoot 'out'
$reportDir = Join-Path $BuildRoot 'report'

Assert-Path -Path $mediaDir -Label 'media tree'
New-Directory -Path $outDir
New-Directory -Path $reportDir

function Resolve-Oscdimg {
    $candidates = New-Object System.Collections.ArrayList
    if ($env:WCB_OSCDIMG) { [void]$candidates.Add($env:WCB_OSCDIMG) }
    [void]$candidates.Add('C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe')
    [void]$candidates.Add('C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\Oscdimg\oscdimg.exe')
    $binRoot = 'C:\Program Files (x86)\Windows Kits\10\bin'
    if (Test-Path -LiteralPath $binRoot) {
        Get-ChildItem -LiteralPath $binRoot -Directory |
            Sort-Object Name -Descending |
            ForEach-Object { [void]$candidates.Add((Join-Path $_.FullName 'x64\oscdimg.exe')) }
    }
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    return $null
}

<#
    PowerShell's array literal binds the comma tighter than '+', so `'-l' + $label,` produces two
    elements (-l and the label) rather than one. oscdimg then read the label as its source folder
    and the media tree as the output file to overwrite, and failed with
    'Could not delete existing file "C:\winbuild\media"'. Building the list here keeps the arity
    and the attached -l<label> form testable instead of relying on review to spot the parse.
#>
function Get-OscdimgArguments {
    param(
        [Parameter(Mandatory)][string]$BiosBoot,
        [Parameter(Mandatory)][string]$EfiBoot,
        [Parameter(Mandatory)][string]$MediaDir,
        [Parameter(Mandatory)][string]$IsoPath,
        [string]$Label = 'WINDOWS_CUSTOM'
    )
    return @(
        '-m'
        '-o'
        '-u2'
        '-udfver102'
        "-l$Label"
        "-bootdata:2#p0,e,b$BiosBoot#pEF,e,b$EfiBoot"
        $MediaDir
        $IsoPath
    )
}

$oscdimg = Resolve-Oscdimg
if (-not $oscdimg) {
    throw 'oscdimg.exe not found. Install the ADK deployment tools (choco install windows-adk-deploy) or set WCB_OSCDIMG.'
}
Write-Detail "oscdimg: $oscdimg"

$biosBoot = Join-Path $mediaDir 'boot\etfsboot.com'
$efiBoot = @(
    (Join-Path $mediaDir 'efi\microsoft\boot\efisys.bin'),
    (Join-Path $mediaDir 'efi\microsoft\boot\efisys_noprompt.bin')
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

Assert-Path -Path $biosBoot -Label 'BIOS boot sector'
if (-not $efiBoot) { throw 'No UEFI boot image found under efi\microsoft\boot' }
Write-Detail "UEFI boot image: $(Split-Path -Leaf $efiBoot)"

$isoPath = Join-Path $outDir $OutputName
if (Test-Path -LiteralPath $isoPath) { Remove-Item -LiteralPath $isoPath -Force }

$label = if ($Physical) { 'WINDOWS_INSTALL' } else { 'WINDOWS_CUSTOM' }
$notesPath = Join-Path $mediaDir 'install-notes.txt'
$answerPath = Join-Path $mediaDir 'autounattend.xml'
$answerHold = Join-Path (Join-Path $BuildRoot 'cache') 'autounattend.xml.physical-hold'

if ($Physical) {
    <#
        The unattended image partitions disk 0 and creates a known local administrator. That is
        right for a VM and wrong for a physical machine: it would wipe whatever is on the first
        disk, and it ships a password nobody chose. So the physical image carries no answer file at
        all and Setup asks for the disk itself - its own partition page already proposes the layout
        that matches the firmware it booted in (GPT for UEFI, MBR for legacy).

        The answer file is moved aside for the duration of the pack and restored afterwards, so
        07-verify still finds the media tree exactly as the unattended build left it.

        The notes file explains the partition choice and how to apply the same optimization to the
        installed machine: the payload is already inside install.wim, so it is one command.
    #>
    if (Test-Path -LiteralPath $answerPath) {
        New-Directory -Path (Split-Path -Parent $answerHold)
        Move-Item -LiteralPath $answerPath -Destination $answerHold -Force
        Write-Detail 'answer file held back: Setup will ask for the disk and the account'
    }
    # Written in English: this file travels on a disc that may be handed to a machine that has no
    # Chinese fonts installed yet, and Setup's own text is ASCII in every locale.
    $notes = @'
wincloud - Windows installation media (physical machine variant)

This disc carries the same serviced install.wim as the unattended build, but no answer file, so
Setup asks where to install. Nothing is partitioned or erased automatically.

Partitioning
  Booted in UEFI mode (recommended): choose the disk, then New. Setup creates
    EFI system partition  100 MB
    MSR                    16 MB
    Windows               rest of the disk
  Booted in legacy/BIOS mode: Setup creates a 500 MB "System Reserved" partition plus Windows.
  Use at least 64 GB. Delete nothing you did not create: with no answer file, Setup will not
  touch an existing partition unless you select it.

After the first sign-in
  The optimization payload ships inside the image. To apply it to this machine, open an
  elevated PowerShell (Win+R, type powershell, Ctrl+Shift+Enter) and run:

      C:\Windows\Setup\Provision\FirstBoot.ps1

  It installs the package set through winget, removes Edge, blocks OneDrive, applies the registry
  and desktop settings, and writes C:\Windows\Logs\Provision.log while it works. It needs network
  access; run it once, after the machine is on the network.

Notes
  Windows Update stays reachable during the first-boot pass: the language packs and the package
  re-registrations are delivered through it. FirstBoot.ps1 disables it permanently as its last
  step, so security updates come from rebuilding the image, not from the update service.
'@
    Set-Content -LiteralPath $notesPath -Value $notes -Encoding utf8
    Write-Detail "install notes written: $notesPath"
}

Write-Step "Packing ISO to $isoPath"
try {
    $oscdimgArgs = Get-OscdimgArguments -BiosBoot $biosBoot -EfiBoot $efiBoot -MediaDir $mediaDir -IsoPath $isoPath -Label $label
    Write-Detail "argument count: $($oscdimgArgs.Count)"
    Invoke-Native -FilePath $oscdimg -ArgumentList $oscdimgArgs | Out-Null
    Assert-Path -Path $isoPath -Label 'output ISO'
    Write-Detail "ISO size: $(Get-SizeMb -Path $isoPath) MB"
} finally {
    if ($Physical) {
        if (Test-Path -LiteralPath $notesPath) { Remove-Item -LiteralPath $notesPath -Force }
        if (Test-Path -LiteralPath $answerHold) {
            Move-Item -LiteralPath $answerHold -Destination $answerPath -Force
            Write-Detail 'answer file restored in the media tree'
        }
    }
}

$packed = [pscustomobject]@{
    file          = $OutputName
    sizeBytes     = (Get-Item -LiteralPath $isoPath).Length
    sha256        = Get-Sha256 -Path $isoPath
    label         = $label
    variant       = if ($Physical) { 'physical' } else { 'unattended' }
    hasAnswerFile = -not $Physical
}

# The physical pack runs second, after the unattended one, so its record is merged into the existing
# report instead of replacing it: 07-verify and the release step read both entries.
$recordPath = Join-Path $reportDir 'pack.json'
$record = [ordered]@{
    oscdimg  = [pscustomobject]@{ path = $oscdimg; sha256 = Get-Sha256 -Path $oscdimg }
    packedAt = (Get-Date).ToUniversalTime().ToString('o')
}
if ($Physical) {
    if (Test-Path -LiteralPath $recordPath) {
        $existing = Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json
        if (@($existing.PSObject.Properties.Name) -contains 'iso') { $record['iso'] = $existing.iso }
    }
    if (-not $record.Contains('iso')) {
        throw 'the unattended ISO must be packed before the physical one: pack.json has no iso entry'
    }
    $record['physical'] = $packed
} else {
    $record['iso'] = $packed
}
Write-JsonFile -Path $recordPath -InputObject ([pscustomobject]$record)

Write-Step 'ISO packed'

# oscdimg's exit code is checked where it runs; the wrapper must not reuse a tolerated non-zero
# code from an earlier command as this step's status.
exit 0
