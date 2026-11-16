#Requires -Version 5.1
<#
.SYNOPSIS
    Resolves the official Microsoft download link through Fido and downloads the source ISO.
.DESCRIPTION
    Fido (GPLv3) is fetched at build time and never committed, so this repository does not
    inherit its licence. Its hash is recorded in the manifest, which is the only way to know
    after the fact which resolver produced a given image.

    -SourceIsoUrl bypasses Fido entirely for pinned builds: pass a URL you control plus
    -SourceIsoSha256 when reproducibility matters more than tracking the latest release.
#>
[CmdletBinding()]
param(
    [string]$BuildRoot = 'C:\winbuild',
    [string]$Version = '11',
    [string]$Release = 'Latest',
    [string]$Edition = 'Pro',
    [string]$Language = 'English',
    [string]$Arch = 'x64',
    [string]$FidoUrl = 'https://raw.githubusercontent.com/pbatard/Fido/master/Fido.ps1',
    [string]$SourceIsoUrl = '',
    [string]$SourceIsoSha256 = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\Common.psm1') -Force

$sourceDir = Join-Path $BuildRoot 'source'
New-Directory -Path $sourceDir
$isoPath = Join-Path $sourceDir 'windows.iso'

Write-Step "Resolving source ISO for Windows $Version $Release $Edition/$Language ($Arch)"

$fidoSha256 = ''
$requestedUrl = $SourceIsoUrl

if ($requestedUrl) {
    Write-Detail 'source URL pinned via -SourceIsoUrl, Fido bypassed'
} else {
    $fidoPath = Join-Path $sourceDir 'Fido.ps1'
    Write-Detail "fetching Fido from $FidoUrl"
    Invoke-WebRequest -Uri $FidoUrl -OutFile $fidoPath -UseBasicParsing
    $fidoSha256 = Get-Sha256 -Path $fidoPath
    Write-Detail "Fido sha256: $fidoSha256"

    # Fido probes properties that may not exist on the API response ($response.Errors) and counts on
    # PowerShell's lenient default to read them as $null. This script runs under
    # Set-StrictMode -Version Latest, which makes that probe a terminating error, so Fido gets its
    # own process: no inherited strict mode, no $ErrorActionPreference, and no functions or session
    # state leaking in either direction. Downgrading our own strict mode instead would trade a
    # hard-to-see failure here for no checking anywhere else.
    $hostPath = if ($PSVersionTable.PSEdition -eq 'Core') { (Get-Process -Id $PID).Path } else { 'powershell.exe' }
    $fidoOutput = & $hostPath -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $fidoPath `
        -Win $Version -Rel $Release -Ed $Edition -Lang $Language -Arch $Arch -GetUrl 2>&1 |
        ForEach-Object { "$_" }
    $fidoExit = $LASTEXITCODE

    $resolved = @($fidoOutput | Where-Object { $_ -match '^https?://' } | Select-Object -Last 1)
    if (-not $resolved) {
        # Fido's own error text is the only diagnostic worth having at this point; surface it
        # rather than replacing it with a generic message.
        $fidoOutput | Select-Object -Last 20 | ForEach-Object { Write-Detail $_ }
        throw "Fido returned no download URL (exit $fidoExit) for -Win $Version -Rel $Release -Ed $Edition -Lang $Language -Arch $Arch"
    }
    $requestedUrl = "$resolved".Trim()
}

Write-Detail "download URL: $requestedUrl"

Write-Step "Downloading ISO to $isoPath"
if (Test-Path -LiteralPath $isoPath) { Remove-Item -LiteralPath $isoPath -Force }
$download = Invoke-Native -FilePath 'curl.exe' -ArgumentList @(
    '-fLsS', '--retry', '5', '--retry-all-errors', '--connect-timeout', '30',
    '-o', $isoPath, $requestedUrl
) -AllowFailure
if ([string]::IsNullOrWhiteSpace($requestedUrl)) { throw 'no download URL available' }
if ($download.ExitCode -ne 0) {
    $download.Output | Select-Object -Last 20 | ForEach-Object { Write-Detail $_ }
    throw "curl.exe failed with exit code $($download.ExitCode)"
}
Assert-Path -Path $isoPath -Label 'downloaded ISO'

$sizeBytes = (Get-Item -LiteralPath $isoPath).Length
$sizeGb = [math]::Round($sizeBytes / 1GB, 2)
Write-Detail "downloaded ${sizeGb} GB"
if ($sizeGb -lt 2) { throw "Downloaded file is only ${sizeGb} GB, expected several GB" }

# 5-byte ISO 9660 volume descriptor identifier at sector 16 offset 1.
$stream = [System.IO.File]::OpenRead($isoPath)
try {
    $buffer = New-Object byte[] 5
    $stream.Position = 32769
    [void]$stream.Read($buffer, 0, 5)
} finally {
    $stream.Dispose()
}
if ([System.Text.Encoding]::ASCII.GetString($buffer) -ne 'CD001') {
    throw "Downloaded file is not an ISO 9660 image (missing CD001 volume descriptor)"
}
Write-Detail 'ISO 9660 volume descriptor verified'

$sha256 = Get-Sha256 -Path $isoPath
Write-Detail "sha256: $sha256"

if ($SourceIsoSha256) {
    if ($sha256 -ne $SourceIsoSha256.ToLowerInvariant()) {
        throw "ISO hash mismatch: expected $($SourceIsoSha256.ToLowerInvariant()), got $sha256"
    }
    Write-Detail 'pinned hash confirmed'
}

Write-JsonFile -Path (Join-Path $sourceDir 'source.json') -InputObject ([pscustomobject]@{
    requested   = [pscustomobject]@{
        version  = $Version
        release  = $Release
        edition  = $Edition
        language = $Language
        arch     = $Arch
    }
    downloadUrl = $requestedUrl
    resolver    = if ($fidoSha256) { [pscustomobject]@{ name = 'fido'; url = $FidoUrl; sha256 = $fidoSha256 } } else { [pscustomobject]@{ name = 'pinned'; url = $requestedUrl } }
    file        = [pscustomobject]@{
        name      = 'windows.iso'
        sha256    = $sha256
        sizeBytes = $sizeBytes
    }
    fetchedAt   = (Get-Date).ToUniversalTime().ToString('o')
})

Write-Step 'Source ISO ready'

# curl and Fido both run with tolerated failures; without this the wrapper's `exit $LASTEXITCODE`
# would report the step as failed after a successful download.
exit 0
