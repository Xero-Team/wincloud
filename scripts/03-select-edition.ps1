#Requires -Version 5.1
<#
.SYNOPSIS
    Picks the requested edition out of the multi-edition image and reduces it to a single WIM.
.DESCRIPTION
    Retail media carries every edition in one install.esd. Exporting only the requested index
    drops three to four gigabytes and, more importantly, shrinks every later mount, export and
    packaging step proportionally.

    The baseline written here is what 07-verify compares against, so the report can state what
    was removed rather than only what the final image contains.
#>
[CmdletBinding()]
param(
    [string]$BuildRoot = 'C:\winbuild',
    [string]$Edition = 'Pro',
    [int]$ImageIndex = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\Common.psm1') -Force
Import-Module Dism -ErrorAction Stop

$sourcesDir = Join-Path $BuildRoot 'media\sources'
$reportDir = Join-Path $BuildRoot 'report'
New-Directory -Path $reportDir

$esdPath = Join-Path $sourcesDir 'install.esd'
$wimPath = Join-Path $sourcesDir 'install.wim'
$sourceImage = if (Test-Path -LiteralPath $esdPath) { $esdPath } elseif (Test-Path -LiteralPath $wimPath) { $wimPath } else { throw "No install.esd or install.wim in $sourcesDir" }

Write-Step "Inspecting $(Split-Path -Leaf $sourceImage)"
$images = @(Get-WindowsImage -ImagePath $sourceImage)
foreach ($image in $images) {
    Write-Detail ("[{0}] {1} ({2} MB)" -f $image.ImageIndex, $image.ImageName, [math]::Round($image.ImageSize / 1MB))
}

$selected = $null
if ($ImageIndex -gt 0) {
    $selected = $images | Where-Object { $_.ImageIndex -eq $ImageIndex } | Select-Object -First 1
    if (-not $selected) { throw "No image with index $ImageIndex" }
} else {
    # Anchored on purpose: "Pro" must not also select "Pro N" or "Pro Education".
    $pattern = '(?:^|\s)' + [regex]::Escape($Edition) + '$'
    $candidates = @($images | Where-Object { $_.ImageName -match $pattern })
    if ($candidates.Count -eq 0) {
        $available = ($images | ForEach-Object { $_.ImageName }) -join '; '
        throw "No image matching edition '$Edition'. Available: $available"
    }
    if ($candidates.Count -gt 1) {
        # "Education" also matches "Pro Education"; prefer the shortest name, which is the
        # unqualified edition the caller asked for, and say so rather than picking silently.
        Write-Note "edition '$Edition' matched $($candidates.Count) images: $(($candidates | ForEach-Object { $_.ImageName }) -join '; ')"
        $candidates = @($candidates | Sort-Object { $_.ImageName.Length })
        Write-Note "taking the least qualified: $($candidates[0].ImageName)"
    }
    $selected = $candidates[0]
}

Write-Step "Exporting index $($selected.ImageIndex) ($($selected.ImageName)) to install.wim"

$tempWim = Join-Path $sourcesDir 'install.selected.wim'
if (Test-Path -LiteralPath $tempWim) { Remove-Item -LiteralPath $tempWim -Force }

Export-WindowsImage -SourceImagePath $sourceImage `
    -SourceIndex $selected.ImageIndex `
    -DestinationImagePath $tempWim `
    -CompressionType Max `
    -CheckIntegrity

if (Test-Path -LiteralPath $sourceImage) { Remove-Item -LiteralPath $sourceImage -Force }
Move-Item -LiteralPath $tempWim -Destination $wimPath -Force
Write-Detail "install.wim: $(Get-SizeMb -Path $wimPath) MB"

$version = (Get-WindowsImage -ImagePath $wimPath -Index 1).Version

Write-JsonFile -Path (Join-Path $reportDir 'baseline.json') -InputObject ([pscustomobject]@{
    sourceImage = [pscustomobject]@{
        file      = Split-Path -Leaf $sourceImage
        editions  = @($images | ForEach-Object { [pscustomobject]@{ index = $_.ImageIndex; name = $_.ImageName; sizeBytes = $_.ImageSize } })
    }
    selected    = [pscustomobject]@{
        index   = $selected.ImageIndex
        name    = $selected.ImageName
        version = $version
    }
    wim         = [pscustomobject]@{
        file      = 'install.wim'
        sizeBytes = (Get-Item -LiteralPath $wimPath).Length
        sha256    = Get-Sha256 -Path $wimPath
    }
    capturedAt  = (Get-Date).ToUniversalTime().ToString('o')
})

Write-Step "Edition selected: $($selected.ImageName) ($version)"

# DISM queries leave $LASTEXITCODE behind; the wrapper would otherwise reuse it as the step status.
exit 0
