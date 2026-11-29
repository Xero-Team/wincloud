#Requires -Version 5.1
<#
.SYNOPSIS
    Unpacks the language cab files a build needs out of the "Languages and Optional Features" ISO.
.DESCRIPTION
    The language packs, input methods and handwriting recognisers are Features on Demand: they are
    not in the retail media and not on Windows Update for a machine that has WU disabled. Microsoft
    ships them on a separate ISO, so the build needs that ISO as an input.

    The ISO is 4-5 GB and holds every language. Copying it whole into the build tree wastes most of
    that, so when a preset is given only the cab files whose name carries one of its locales are
    kept. DISM is pointed at the resulting flat directory with -Source and -LimitAccess, which is
    what makes the install offline instead of a silent Windows Update call.

    Inputs are optional so a build without the ISO still runs and says so in the report:
      02b-fetch-fod.ps1 -FodIsoUrl https://... -FodIsoSha256 <hash>
      02b-fetch-fod.ps1 -FodIsoPath D:\fod.iso
#>
[CmdletBinding()]
param(
    [string]$BuildRoot = 'C:\winbuild',
    [string]$PresetPath,
    [string]$FodIsoUrl,
    [string]$FodIsoSha256,
    [string]$FodIsoPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\Common.psm1') -Force

$fodDir = Join-Path $BuildRoot 'fod'
$reportDir = Join-Path $BuildRoot 'report'
$cacheDir = Join-Path $BuildRoot 'cache'
New-Directory -Path $reportDir

$workDir = Join-Path $cacheDir 'fod'
if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force }
New-Directory -Path $workDir

if (-not $FodIsoUrl -and -not $FodIsoPath) {
    Write-Step 'No Features on Demand ISO configured'
    Write-Note 'set the FOD_ISO_URL (or pass -FodIsoPath) to install language packs into the image'
    Write-JsonFile -Path (Join-Path $reportDir 'fod.json') -InputObject ([pscustomobject]@{
        available = $false
        reason    = 'no FOD_ISO_URL / FodIsoPath given'
        cabs      = @()
        checkedAt = (Get-Date).ToUniversalTime().ToString('o')
    })
    exit 0
}

# ---- obtain the ISO ------------------------------------------------------------------
$isoPath = $FodIsoPath
$origin = [pscustomobject]@{ kind = 'path'; path = $FodIsoPath }
if (-not $isoPath) {
    $isoPath = Join-Path $cacheDir 'fod.iso'
    Write-Step 'Downloading the Languages and Optional Features ISO'
    $download = Get-VerifiedDownload -Url $FodIsoUrl -Path $isoPath -Sha256 $FodIsoSha256
    $origin = [pscustomobject]@{ kind = 'download'; url = $FodIsoUrl; pinned = $download.pinned }
    Write-Detail "downloaded: $(Get-SizeMb -Path $isoPath) MB, sha256=$($download.sha256)"
} else {
    Assert-Path -Path $isoPath -Label 'Features on Demand ISO'
    Write-Step "Using the Features on Demand ISO at $isoPath"
    if ($FodIsoSha256) {
        $actual = Get-Sha256 -Path $isoPath
        if ($actual -ne $FodIsoSha256.ToLowerInvariant()) {
            throw "hash mismatch for $isoPath : expected $($FodIsoSha256.ToLowerInvariant()), got $actual"
        }
    }
}

$isoSha256 = Get-Sha256 -Path $isoPath

# ---- locales this build cares about --------------------------------------------------
# Filtering by locale keeps the staged directory small (a few hundred MB instead of 5 GB) and makes
# the report say, per language, which files the build would have installed.
$locales = @()
if ($PresetPath) {
    Assert-Path -Path $PresetPath -Label 'preset'
    $preset = Read-Preset -Path $PresetPath
    if (Test-Key -Object $preset -Key 'languages') {
        $languages = $preset['languages']
        if (Test-Key -Object $languages -Key 'install') {
            foreach ($entry in @($languages['install'])) {
                if (-not $entry -or -not $entry['locale']) { continue }
                if ((Test-Key -Object $entry -Key 'enabled') -and -not [bool]$entry['enabled']) { continue }
                $locales += [string]$entry['locale']
            }
        }
    }
}
if ($locales.Count -eq 0) {
    Write-Detail 'no locales requested by the preset, staging every cab in the ISO'
} else {
    Write-Detail "locales: $($locales -join ', ')"
}

# ---- read the ISO --------------------------------------------------------------------
Write-Step 'Reading the ISO'
$mounted = $false
try {
    $disk = Mount-DiskImage -ImagePath $isoPath -NoDriveLetter -PassThru -ErrorAction Stop
    $mounted = $true
    $volume = $disk | Get-Volume
    if (-not $volume -or -not $volume.DriveLetter) { throw "the ISO did not get a drive letter: $isoPath" }
    $root = "$($volume.DriveLetter):\"
    Write-Detail "mounted at $root"

    $cabs = @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.cab' -ErrorAction SilentlyContinue)
    if ($cabs.Count -eq 0) { throw "no .cab files found on $isoPath; is this the Languages and Optional Features ISO?" }
    Write-Detail ".cab files on the media: $($cabs.Count)"

    $wanted = New-Object System.Collections.ArrayList
    foreach ($cab in $cabs) {
        if ($locales.Count -eq 0) { [void]$wanted.Add($cab); continue }
        foreach ($locale in $locales) {
            if ($cab.Name -like "*$locale*") { [void]$wanted.Add($cab); break }
        }
    }
    if ($wanted.Count -eq 0) {
        throw "the ISO has no cab matching $($locales -join ', '); check the build number of the media"
    }

    New-Directory -Path $fodDir
    Get-ChildItem -LiteralPath $fodDir -File -ErrorAction SilentlyContinue | Remove-Item -Force
    $bytes = 0
    $staged = New-Object System.Collections.ArrayList
    foreach ($cab in $wanted) {
        Copy-Item -LiteralPath $cab.FullName -Destination (Join-Path $fodDir $cab.Name) -Force
        $bytes += $cab.Length
        [void]$staged.Add([pscustomobject]@{ file = $cab.Name; sizeBytes = $cab.Length })
    }
    Write-Detail "staged $($wanted.Count) cab(s), $([math]::Round($bytes / 1MB, 1)) MB"
} finally {
    if ($mounted) { Dismount-DiskImage -ImagePath $isoPath -ErrorAction SilentlyContinue | Out-Null }
}

Write-JsonFile -Path (Join-Path $reportDir 'fod.json') -InputObject ([pscustomobject]@{
    available = $true
    origin    = $origin
    iso       = [pscustomobject]@{ file = (Split-Path -Leaf $isoPath); sha256 = $isoSha256; sizeBytes = (Get-Item -LiteralPath $isoPath).Length }
    locales   = @($locales)
    cabs      = @($staged)
    stagedAt  = (Get-Date).ToUniversalTime().ToString('o')
})

Write-Step "Language files staged in $fodDir"
exit 0
