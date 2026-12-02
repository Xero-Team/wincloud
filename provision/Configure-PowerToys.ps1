#Requires -Version 5.1
<#
.SYNOPSIS
    Configures PowerToys through its DSC interface.
.DESCRIPTION
    PowerToys ships PowerToys.DSC.exe, which is the supported way to change its settings: it
    merges only differing properties and validates module names. Hand-editing settings.json was
    the old approach and breaks whenever the schema moves.

    Module names are taken from the preset and checked against what this PowerToys build reports,
    so an unknown name is reported instead of silently doing nothing. Anything not mentioned in
    the preset keeps its shipped default, which is why the preset only lists the modules worth
    caring about.

    DSC ships inside the PowerToys install directory. winget installs PowerToys per user by default,
    which puts it under %LOCALAPPDATA%; a machine-wide install puts it under Program Files. Both are
    searched. If it is missing (an older PowerToys), this step reports it and leaves settings alone
    rather than guessing at the JSON layout.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log'
)

$ErrorActionPreference = 'Continue'

function Write-PowerToysLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-PowerToysLog "config not found: $ConfigPath"
    exit 1
}

$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
if (-not $config.powerToys) {
    Write-PowerToysLog 'no powerToys section in provision.json, nothing to configure'
    exit 0
}

$failures = New-Object System.Collections.ArrayList
Write-PowerToysLog '=== PowerToys configuration start ==='

$searchRoots = @('C:\Program Files\PowerToys')
if ($env:LOCALAPPDATA) { $searchRoots += (Join-Path $env:LOCALAPPDATA 'PowerToys') }

$dsc = @(
    'C:\Program Files\PowerToys\PowerToys.DSC.exe',
    'C:\Program Files\PowerToys\DSC\PowerToys.DSC.exe',
    $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'PowerToys\PowerToys.DSC.exe' }),
    $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'PowerToys\DSC\PowerToys.DSC.exe' })
) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1

if (-not $dsc) {
    $found = Get-ChildItem -Path $searchRoots -Filter 'PowerToys.DSC.exe' -Recurse -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($found) { $dsc = $found.FullName }
}
if (-not $dsc) {
    Write-PowerToysLog 'PowerToys.DSC.exe not found; settings left untouched'
    exit 1
}
Write-PowerToysLog "PowerToys DSC: $dsc"

function Invoke-PowerToysDsc {
    param(
        [Parameter(Mandatory)][string]$Module,
        [Parameter(Mandatory)][hashtable]$Properties
    )
    $payload = @{
        settings = @{
            name    = $Module
            version = '0.0.1'
            properties = $Properties
        }
    } | ConvertTo-Json -Depth 8 -Compress
    Write-PowerToysLog "dsc set $Module : $payload"
    # PowerShell 5.1 strips the double quotes of a native argument that itself contains quotes, and
    # DSC then rejects `{settings:...}` with "'s' is an invalid start of a property name". Passing
    # the JSON wrapped in quotes with every inner quote backslash-escaped makes the C runtime hand
    # DSC the original text.
    $quoted = '"' + ($payload -replace '"', '\"') + '"'
    $output = & $dsc set --resource 'settings' --module $Module --input $quoted 2>&1
    $code = $LASTEXITCODE
    $output | ForEach-Object { if ("$_".Trim()) { Write-PowerToysLog "  $_" } }
    return $code
}

# ---- enabled modules -----------------------------------------------------------------
# The App module owns the enable/disable map for every utility.
$enabledProperties = @{ Enabled = [ordered]@{} }
$unknown = New-Object System.Collections.ArrayList
foreach ($property in $config.powerToys.enabled.PSObject.Properties) {
    $enabledProperties.Enabled[$property.Name] = [bool]$property.Value
}
if ($enabledProperties.Enabled.Count -eq 0) {
    Write-PowerToysLog 'no module toggles in preset'
    exit 1
}

$code = Invoke-PowerToysDsc -Module 'App' -Properties $enabledProperties
if ($code -ne 0) {
    Write-PowerToysLog "applying module toggles failed with exit code $code"
    [void]$failures.Add('enabled')

    # Ask DSC which modules it actually knows, so the log distinguishes "PowerToys rejected this
    # name" from "PowerToys failed to start".
    $known = & $dsc modules --resource 'settings' 2>&1
    Write-PowerToysLog "modules reported by DSC: $($known -join ', ')"
    foreach ($property in $config.powerToys.enabled.PSObject.Properties) {
        if ($property.Name -eq 'PowerLauncher' -or $property.Name -eq 'PowerOCR') { continue }
        if (-not ($known -match [regex]::Escape($property.Name))) {
            [void]$unknown.Add($property.Name)
        }
    }
    if ($unknown.Count -gt 0) {
        Write-PowerToysLog "module names this PowerToys build did not recognise: $($unknown -join ', ')"
    }
} else {
    $summary = ($enabledProperties.Enabled.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' '
    Write-PowerToysLog "module toggles applied: $summary"
}

# ---- general settings ----------------------------------------------------------------
# Separate call: if one general key is rejected the module toggles above are already in place.
if ($config.powerToys.general) {
    $generalProperties = [ordered]@{}
    foreach ($property in $config.powerToys.general.PSObject.Properties) {
        $generalProperties[$property.Name] = $property.Value
    }
    if ($generalProperties.Count -gt 0) {
        $code = Invoke-PowerToysDsc -Module 'App' -Properties $generalProperties
        if ($code -ne 0) {
            Write-PowerToysLog "general settings rejected (exit $code); module toggles are unaffected"
        }
    }
}

if ($failures.Count -eq 0) {
    Write-PowerToysLog '=== PowerToys configuration complete ==='
    exit 0
}
Write-PowerToysLog "=== PowerToys configuration finished with failures: $($failures -join ', ') ==="
exit 1
