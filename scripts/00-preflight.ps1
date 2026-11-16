#Requires -Version 5.1
<#
.SYNOPSIS
    Verifies the runner can host the build before any gigabyte gets downloaded.
.DESCRIPTION
    Disk space is the failure mode that costs the most time: a build needs the source ISO,
    the extracted media tree, the serviced WIM and the repacked ISO resident at once.
    The build root deliberately lives on C: so the tree never lands on the runner's D: volume,
    which the runner-images project is migrating to ReFS.
#>
[CmdletBinding()]
param(
    [string]$BuildRoot = 'C:\winbuild',
    [int]$MinimumFreeGb = 30
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\Common.psm1') -Force

Write-Step 'Preflight'

$drive = (Split-Path -Qualifier $BuildRoot).TrimEnd(':')
$volume = Get-Volume -DriveLetter $drive
$freeGb = [math]::Round($volume.SizeRemaining / 1GB, 1)
Write-Detail "drive ${drive}: $freeGb GB free (need $MinimumFreeGb GB)"
if ($freeGb -lt $MinimumFreeGb) {
    throw "Not enough free space on ${drive}: ($freeGb GB < $MinimumFreeGb GB)"
}

$sevenZip = 'C:\Program Files\7-Zip\7z.exe'
Assert-Path -Path $sevenZip -Label '7-Zip'
Write-Detail "7-Zip: $sevenZip"

# Windows Setup media is x64-only here; refusing early beats discovering it after servicing.
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    throw "This pipeline builds x64 media and needs an AMD64 runner, got $env:PROCESSOR_ARCHITECTURE"
}

Write-Detail "PowerShell: $($PSVersionTable.PSVersion)"

New-Directory -Path $BuildRoot
Write-Detail "build root: $BuildRoot"

Write-Step 'Preflight passed'

# The step's status must reflect this script, not the last native command it happened to run:
# GitHub's pwsh wrapper ends with `exit $LASTEXITCODE`, so a tolerated non-zero exit anywhere in
# the script would mark a successful step as failed.
exit 0
