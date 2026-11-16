#Requires -Version 5.1
<#
.SYNOPSIS
    Extracts the source ISO into a writable media tree.
.DESCRIPTION
    Uses 7-Zip instead of Mount-DiskImage. Mounting is the documented path but it goes through
    WMI and the virtual disk service; on ephemeral CI hosts a failed mount leaves no drive
    letter and no useful error, which is a documented problem across installer scripts.
    7-Zip reads the UDF/ISO 9660 layout directly and fails loudly.
#>
[CmdletBinding()]
param(
    [string]$BuildRoot = 'C:\winbuild'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\Common.psm1') -Force

$isoPath = Join-Path $BuildRoot 'source\windows.iso'
$mediaDir = Join-Path $BuildRoot 'media'
$sevenZip = 'C:\Program Files\7-Zip\7z.exe'

Assert-Path -Path $isoPath -Label 'source ISO'
Assert-Path -Path $sevenZip -Label '7-Zip'

Write-Step "Expanding $isoPath into $mediaDir"
if (Test-Path -LiteralPath $mediaDir) { Remove-Item -LiteralPath $mediaDir -Recurse -Force }
New-Directory -Path $mediaDir

$result = Invoke-Native -FilePath $sevenZip -ArgumentList @('x', $isoPath, "-o$mediaDir", '-y') -AllowFailure
if ($result.ExitCode -ne 0) {
    $result.Output | Select-Object -Last 20 | ForEach-Object { Write-Detail $_ }
    throw "7-Zip failed to extract the ISO (exit $($result.ExitCode))"
}

$required = @(
    @{ Path = 'boot\etfsboot.com'; Label = 'BIOS boot sector' },
    @{ Path = 'efi\microsoft\boot\efisys.bin'; Label = 'UEFI boot image' },
    @{ Path = 'sources'; Label = 'sources directory' }
)
foreach ($item in $required) {
    $full = Join-Path $mediaDir $item.Path
    if (-not (Test-Path -LiteralPath $full)) { throw "$($item.Label) missing from media tree: $($item.Path)" }
    Write-Detail "$($item.Label): $($item.Path)"
}

$installImage = @('install.esd', 'install.wim') | ForEach-Object { Join-Path $mediaDir "sources\$_" } |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $installImage) { throw 'Neither sources\install.esd nor sources\install.wim exists in the media tree' }

Write-Detail "image file: $(Split-Path -Leaf $installImage) ($(Get-SizeMb -Path $installImage) MB)"
Write-Step 'Media tree expanded'

# See 00-preflight: the step status comes from this script, not from 7-Zip's last exit code.
exit 0
