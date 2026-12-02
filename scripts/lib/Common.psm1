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
    # Same reason as Read-Preset: Windows PowerShell 5.1 decodes Get-Content as ANSI by default and
    # the build reports carry UTF-8 Chinese reasons.
    return Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json
}

# powershell-yaml is the only YAML reader that works on both Windows PowerShell 5.1 and pwsh 7.
# Pinned in the workflow so presets parse identically across runs.
#
# A preset may inherit shared sections from another file with `extends`. The base file holds the
# parts that describe the machine rather than the media - registry, provisioning, image servicing,
# the switch layer, the language list - so two editions whose differences are only appx and
# features stop carrying 2,800 identical lines each. The merged document is what every caller
# receives; `extends` never reaches a build, so a rule can be addressed by the same selector it
# always was.
function Read-Preset {
    param([Parameter(Mandatory)][string]$Path)
    Assert-Path -Path $Path -Label 'preset'
    if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
        throw 'powershell-yaml is required to read presets: Install-Module powershell-yaml -RequiredVersion 0.4.7'
    }
    Import-Module powershell-yaml
    # -Encoding utf8 is not cosmetic: descriptions and rule reasons are UTF-8 Chinese, and Windows
    # PowerShell 5.1 decodes Get-Content as ANSI by default.
    $document = Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Yaml
    return (Merge-PresetDocument -Document $document -Path ([System.IO.Path]::GetFullPath($Path)) -Stack @())
}

# Recursive half of Read-Preset. The stack carries the path of every file already merged so a
# cycle reports the chain instead of recursing until the call stack dies.
function Merge-PresetDocument {
    param(
        [AllowNull()]$Document,
        [Parameter(Mandatory)][string]$Path,
        [string[]]$Stack = @()
    )
    if ($null -eq $Document -or $Document -isnot [System.Collections.IDictionary]) {
        throw "preset '$Path' did not parse to a YAML mapping"
    }
    if (-not (Test-Key -Object $Document -Key 'extends')) { return $Document }

    $parents = @($Document['extends'] | Where-Object { $_ })
    [void]$Document.Remove('extends')
    if ($parents.Count -eq 0) { throw "preset '$Path' has an empty extends list" }

    $merged = $null
    foreach ($parent in $parents) {
        $parentPath = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $Path) ([string]$parent)))
        if (-not (Test-Path -LiteralPath $parentPath)) {
            throw "preset '$Path' extends '$parent', which does not exist (looked for $parentPath)"
        }
        if (@($Stack) -contains $parentPath -or $parentPath -eq $Path) {
            throw "preset inheritance cycle: $((@($Stack) + @($Path, $parentPath)) -join ' -> ')"
        }
        $parentDocument = Get-Content -LiteralPath $parentPath -Raw -Encoding utf8 | ConvertFrom-Yaml
        $layer = Merge-PresetDocument -Document $parentDocument -Path $parentPath -Stack (@($Stack) + $Path)
        $merged = if ($null -eq $merged) { $layer } else { Merge-PresetLayer -Base $merged -Overlay $layer }
    }
    return (Merge-PresetLayer -Base $merged -Overlay $Document)
}

<#
.SYNOPSIS
    Overlays one preset layer on another.
.DESCRIPTION
    Maps merge key by key so a child can add a registry value without restating its parent's 2,000
    lines; a list or a scalar replaces the parent's value outright, because appending to an ordered
    rule list would silently reorder it and half of these lists are order-sensitive.
#>
function Merge-PresetLayer {
    param([AllowNull()]$Base, [AllowNull()]$Overlay)
    if ($Base -is [System.Collections.IDictionary] -and $Overlay -is [System.Collections.IDictionary]) {
        $merged = [ordered]@{}
        foreach ($key in @($Base.Keys)) { $merged[$key] = $Base[$key] }
        foreach ($key in @($Overlay.Keys)) {
            if ($merged.Contains($key)) {
                $merged[$key] = Merge-PresetLayer -Base $merged[$key] -Overlay $Overlay[$key]
            } else {
                $merged[$key] = $Overlay[$key]
            }
        }
        return $merged
    }
    return $Overlay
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

<#
    reg.exe reports success when the write was accepted, not when the value landed where the preset
    intended. Reading it back is the only way to catch a value that reg.exe silently coerced or a
    key path that was created but not populated.

    These three live here rather than in 04 because both 04 (write-time readback) and 07 (final
    image re-check) need them; a copy in each script is exactly the kind of drift that lets one of
    the two checks pass while the other is wrong.
#>
function ConvertFrom-RegQueryOutput {
    param([string[]]$Lines = @())
    # Columns are separated by exactly four spaces; the data column is last and may contain spaces.
    foreach ($line in $Lines) {
        $match = [regex]::Match($line, '^\s+(?<name>.+?)\s{4}(?<type>REG_[A-Z_]+)\s{4}(?<data>.*)$')
        if ($match.Success) {
            return [pscustomobject]@{
                name = $match.Groups['name'].Value
                type = $match.Groups['type'].Value
                data = $match.Groups['data'].Value.Trim()
            }
        }
    }
    return $null
}

function Get-RegistryReadback {
    param(
        [Parameter(Mandatory)][string]$KeyPath,
        [string]$ValueName = ''
    )
    $arguments = @('query', $KeyPath)
    if ($ValueName) { $arguments += @('/v', $ValueName) } else { $arguments += '/ve' }
    $run = Invoke-Native -FilePath 'reg.exe' -ArgumentList $arguments -AllowFailure
    if ($run.ExitCode -ne 0) { return $null }
    return ConvertFrom-RegQueryOutput -Lines $run.Output
}

function Compare-RegistryData {
    param(
        [Parameter(Mandatory)][string]$RegType,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Expected,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Actual
    )
    $parseNumber = {
        param([string]$Text)
        $trimmed = $Text.Trim()
        if ($trimmed -match '^0[xX]([0-9a-fA-F]+)$') { return [Convert]::ToInt64($matches[1], 16) }
        return [int64]$trimmed
    }
    switch ($RegType) {
        { $_ -in @('REG_DWORD', 'REG_QWORD') } {
            try {
                $left = & $parseNumber $Expected
                $right = & $parseNumber $Actual
            } catch {
                return [pscustomobject]@{ ok = $false; detail = "unparseable numeric value (actual '$Actual')" }
            }
            return [pscustomobject]@{ ok = ($left -eq $right); detail = "actual $Actual, expected $Expected" }
        }
        { $_ -in @('REG_SZ', 'REG_EXPAND_SZ') } {
            $ok = ($Actual -ceq $Expected)
            return [pscustomobject]@{ ok = $ok; detail = "actual '$Actual', expected '$Expected'" }
        }
        default {
            # MULTI_SZ and BINARY are not represented canonically by reg query; presence and type
            # match are what can be asserted, so say so rather than pretending otherwise.
            return [pscustomobject]@{ ok = $true; detail = "type verified only ($RegType)" }
        }
    }
}

function Convert-RegType {
    param([Parameter(Mandatory)][string]$Type)
    switch ($Type.ToLowerInvariant()) {
        'string' { return 'REG_SZ' }        'expandstring' { return 'REG_EXPAND_SZ' }
        'dword' { return 'REG_DWORD' }
        'qword' { return 'REG_QWORD' }
        'multistring' { return 'REG_MULTI_SZ' }
        'binary' { return 'REG_BINARY' }
        default { throw "Unsupported registry type in preset: $Type" }
    }
}

Export-ModuleMember -Function Write-Step, Write-Detail, Write-Note, Assert-Path, New-Directory,
    Get-Sha256, Get-SizeMb, Write-JsonFile, Read-JsonFile, Read-Preset, Test-Key, Invoke-Native,
    Get-VerifiedDownload, ConvertFrom-RegQueryOutput, Get-RegistryReadback, Compare-RegistryData,
    Convert-RegType
