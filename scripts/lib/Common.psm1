#Requires -Version 5.1
Set-StrictMode -Version Latest

function Write-Step {
    param([Parameter(Mandatory)][string]$Message)
    Write-Host ''
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Detail {
    param([string]$Message)
    Write-Host "    $Message"
}

function Write-Note {
    param([string]$Message)
    Write-Host "    ! $Message" -ForegroundColor Yellow
}

function Assert-Path {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Label = 'path'
    )
    if (-not (Test-Path -LiteralPath $Path)) { throw "$Label not found: $Path" }
}

function New-Directory {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Get-Sha256 {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-SizeMb {
    param([Parameter(Mandatory)][string]$Path)
    return [math]::Round((Get-Item -LiteralPath $Path).Length / 1MB, 1)
}

function Write-JsonFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$InputObject
    )
    $parent = Split-Path -Parent $Path
    if ($parent) { New-Directory -Path $parent }
    $InputObject | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $Path -Encoding utf8
}

function Read-JsonFile {
    param([Parameter(Mandatory)][string]$Path)
    Assert-Path -Path $Path -Label 'json file'
    return Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
}

# powershell-yaml is the only YAML reader that works on both Windows PowerShell 5.1 and pwsh 7.
# Pinned in the workflow so presets parse identically across runs.
function Read-Preset {
    param([Parameter(Mandatory)][string]$Path)
    Assert-Path -Path $Path -Label 'preset'
    if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
        throw 'powershell-yaml is required to read presets: Install-Module powershell-yaml -RequiredVersion 0.4.7'
    }
    Import-Module powershell-yaml
    return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Yaml)
}

# ConvertFrom-Yaml returns Hashtable on some versions and OrderedDictionary on others;
# neither exposes the same key-existence method, so probe through Keys.
function Test-Key {
    param(
        [Parameter(Mandatory)][AllowNull()]$Object,
        [Parameter(Mandatory)][string]$Key
    )
    if ($null -eq $Object) { return $false }
    return (@($Object.Keys) -contains $Key)
}

function Invoke-Native {    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [switch]$AllowFailure
    )
    Write-Detail "& $FilePath $($ArgumentList -join ' ')"
    $lines = & $FilePath @ArgumentList 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFailure) {
        $lines | Select-Object -Last 40 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
        throw "$FilePath exited with code $code"
    }
    return [pscustomobject]@{ ExitCode = $code; Output = $lines }
}

<#
.SYNOPSIS
    Downloads a file with retries and (optionally) verifies a pinned hash.
.DESCRIPTION
    Some payloads are immutable (a dated installer release) and can be pinned. Others are rolling
    aliases such as aka.ms/vc14, where pinning would guarantee a monthly build failure; for those
    the hash is measured at build time and recorded in the manifest instead, which keeps the
    provenance auditable without pretending the content is stable.
#>
function Get-VerifiedDownload {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Path,
        [string]$Sha256 = '',
        [int]$Retries = 3
    )
    $parent = Split-Path -Parent $Path
    if ($parent) { New-Directory -Path $parent }
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }

    for ($attempt = 1; $attempt -le $Retries; $attempt++) {
        $attemptResult = Invoke-Native -FilePath 'curl.exe' -ArgumentList @(
            '-fLsS', '--retry', '2', '--connect-timeout', '30', '-o', $Path, $Url
        ) -AllowFailure
        if ($attemptResult.ExitCode -eq 0 -and (Test-Path -LiteralPath $Path)) { break }
        Write-Note "download attempt $attempt/$Retries failed: $Url"
        if ($attemptResult.Output) { $attemptResult.Output | Select-Object -Last 5 | ForEach-Object { Write-Detail $_ } }
        Start-Sleep -Seconds (5 * $attempt)
    }
    if (-not (Test-Path -LiteralPath $Path)) { throw "download failed: $Url" }

    $actual = Get-Sha256 -Path $Path
    if ($Sha256 -and $actual -ne $Sha256.ToLowerInvariant()) {
        Remove-Item -LiteralPath $Path -Force
        throw "hash mismatch for $Url : expected $($Sha256.ToLowerInvariant()), got $actual"
    }
    return [pscustomobject]@{
        path      = $Path
        sha256    = $actual
        sizeBytes = (Get-Item -LiteralPath $Path).Length
        pinned    = [bool]$Sha256
    }
}

Export-ModuleMember -Function Write-Step, Write-Detail, Write-Note, Assert-Path, New-Directory,
    Get-Sha256, Get-SizeMb, Write-JsonFile, Read-JsonFile, Read-Preset, Test-Key, Invoke-Native,
    Get-VerifiedDownload
