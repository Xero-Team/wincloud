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
    [string]$OutputName = 'windows-debloated.iso'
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

$label = 'WINDOWS_CUSTOM'
Write-Step "Packing ISO to $isoPath"
Invoke-Native -FilePath $oscdimg -ArgumentList @(
    '-m', '-o', '-u2', '-udfver102',
    '-l' + $label,
    "-bootdata:2#p0,e,b$biosBoot#pEF,e,b$efiBoot",
    $mediaDir,
    $isoPath
) | Out-Null

Assert-Path -Path $isoPath -Label 'output ISO'
Write-Detail "ISO size: $(Get-SizeMb -Path $isoPath) MB"

Write-JsonFile -Path (Join-Path $reportDir 'pack.json') -InputObject ([pscustomobject]@{
    iso       = [pscustomobject]@{
        file      = $OutputName
        sizeBytes = (Get-Item -LiteralPath $isoPath).Length
        sha256    = Get-Sha256 -Path $isoPath
        label     = $label
    }
    oscdimg   = [pscustomobject]@{ path = $oscdimg; sha256 = Get-Sha256 -Path $oscdimg }
    packedAt  = (Get-Date).ToUniversalTime().ToString('o')
})

Write-Step 'ISO packed'

# oscdimg's exit code is checked where it runs; the wrapper must not reuse a tolerated non-zero
# code from an earlier command as this step's status.
exit 0
