#Requires -Version 5.1
<#
.SYNOPSIS
    Parses every PowerShell and YAML file in the repository.
.DESCRIPTION
    This is the cheap gate that runs first. It has already earned its place: a routine edit once
    collapsed two YAML lines into one, which no amount of asserting on parsed values would have
    caught, because the file stopped parsing at all.

    YAML is parsed with powershell-yaml, the same reader the build uses, so a file that passes
    here parses there too.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force

$failures = New-Object System.Collections.ArrayList

# ---- PowerShell syntax ---------------------------------------------------------------
$psFiles = Get-ChildItem -LiteralPath $repo -Recurse -File -Include '*.ps1', '*.psm1' |
    Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' }
Write-Host "parsing $($psFiles.Count) PowerShell files"
foreach ($file in $psFiles) {
    $errors = $null
    $tokens = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        foreach ($error in $errors) {
            Write-Host ("  {0}:{1}: {2}" -f $file.FullName.Substring($repo.Length + 1), $error.Extent.StartLineNumber, $error.Message) -ForegroundColor Red
        }
        [void]$failures.Add($file.Name)
    }
}
if ($failures.Count -eq 0) { Write-Host '  all PowerShell files parse' }

# ---- YAML ----------------------------------------------------------------------------
if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
    throw 'powershell-yaml is required: Install-Module powershell-yaml -RequiredVersion 0.4.7'
}
Import-Module powershell-yaml

$yamlFiles = @(Get-ChildItem -LiteralPath (Join-Path $repo 'presets') -File -Filter '*.yaml')
$workflowDir = Join-Path $repo '.github/workflows'
if (Test-Path -LiteralPath $workflowDir) {
    $yamlFiles += @(Get-ChildItem -LiteralPath $workflowDir -File -Include '*.yml', '*.yaml')
}
Write-Host "parsing $($yamlFiles.Count) YAML files"
foreach ($file in $yamlFiles) {
    try {
        $parsed = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Yaml
        if ($null -eq $parsed) { throw 'parsed to null' }
        Write-Host "  ok: $($file.Name)"
    } catch {
        Write-Host "  FAIL $($file.Name): $($_.Exception.Message)" -ForegroundColor Red
        [void]$failures.Add($file.Name)
    }
}

# ---- preset shape --------------------------------------------------------------------
$presetPath = Join-Path $repo 'presets/pro.yaml'
$preset = Read-Preset -Path $presetPath
foreach ($section in @('name', 'image', 'registry', 'provision')) {
    if (-not (Test-Key -Object $preset -Key $section)) {
        Write-Host "  FAIL preset is missing section '$section'" -ForegroundColor Red
        [void]$failures.Add("preset:$section")
    }
}
foreach ($section in @('winget', 'offline', 'features', 'firewall', 'fonts', 'powertoys', 'memory', 'network', 'shell', 'commands')) {
    if (-not (Test-Key -Object $preset['provision'] -Key $section)) {
        Write-Host "  FAIL provision section is missing '$section'" -ForegroundColor Red
        [void]$failures.Add("provision:$section")
    }
}
if ($failures.Count -eq 0) { Write-Host '  preset shape ok' }

# ---- workflow wiring -----------------------------------------------------------------
# Every script the workflow calls must exist; a renamed script otherwise fails only at runtime
# on a Windows runner, which is the most expensive place to find out.
$workflow = Get-Content -LiteralPath (Join-Path $repo '.github/workflows/build-image.yml') -Raw
$referenced = [regex]::Matches($workflow, '\./scripts/([0-9A-Za-z\-]+\.ps1)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
foreach ($script in $referenced) {
    if (-not (Test-Path -LiteralPath (Join-Path $repo "scripts/$script"))) {
        Write-Host "  FAIL workflow references missing script: scripts/$script" -ForegroundColor Red
        [void]$failures.Add("workflow:$script")
    }
}
Write-Host "workflow references: $($referenced -join ', ')"

# ---- provision scripts the first logon depends on ------------------------------------
$firstBoot = Get-Content -LiteralPath (Join-Path $repo 'provision/FirstBoot.ps1') -Raw
$called = [regex]::Matches($firstBoot, "'([A-Za-z\-]+\.ps1)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
foreach ($script in $called) {
    if (-not (Test-Path -LiteralPath (Join-Path $repo "provision/$script"))) {
        Write-Host "  FAIL FirstBoot references missing script: provision/$script" -ForegroundColor Red
        [void]$failures.Add("firstboot:$script")
    }
}
Write-Host "FirstBoot calls: $($called -join ', ')"

if ($failures.Count -gt 0) {
    throw "syntax/shape validation failed: $($failures -join ', ')"
}
Write-Host "`nALL SYNTAX/SHAPE CHECKS PASSED"
