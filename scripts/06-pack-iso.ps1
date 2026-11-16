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

$label = 'WINDOWS_CUSTOM'
Write-Step "Packing ISO to $isoPath"
$oscdimgArgs = Get-OscdimgArguments -BiosBoot $biosBoot -EfiBoot $efiBoot -MediaDir $mediaDir -IsoPath $isoPath -Label $label
Write-Detail "argument count: $($oscdimgArgs.Count)"
Invoke-Native -FilePath $oscdimg -ArgumentList $oscdimgArgs | Out-Null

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
