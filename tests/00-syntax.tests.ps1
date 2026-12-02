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
        foreach ($parseError in $errors) {
            Write-Host ("  {0}:{1}: {2}" -f $file.FullName.Substring($repo.Length + 1), $parseError.Extent.StartLineNumber, $parseError.Message) -ForegroundColor Red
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
# base.yaml is a fragment, not a preset: it carries no name, no appx and no features, and a build
# that accepted it would produce an image with none of the media-specific rules. Every other file
# in presets/ is a preset and must resolve to a complete document after inheritance.
$basePath = Join-Path $repo 'presets/base.yaml'
if (-not (Test-Path -LiteralPath $basePath)) {
    Write-Host '  FAIL presets/base.yaml is missing' -ForegroundColor Red
    [void]$failures.Add('preset:base')
} else {
    $base = Read-Preset -Path $basePath
    if (Test-Key -Object $base -Key 'name') {
        Write-Host '  FAIL presets/base.yaml declares a name: it is a fragment, not a preset' -ForegroundColor Red
        [void]$failures.Add('preset:base-has-name')
    }
}
foreach ($presetFile in @(Get-ChildItem -LiteralPath (Join-Path $repo 'presets') -File -Filter '*.yaml' | Where-Object { $_.Name -ne 'base.yaml' })) {
    $document = Read-Preset -Path $presetFile.FullName
    foreach ($section in @('name', 'image', 'appx', 'registry', 'provision')) {
        if (-not (Test-Key -Object $document -Key $section)) {
            Write-Host "  FAIL $($presetFile.Name) is missing section '$section' after inheritance" -ForegroundColor Red
            [void]$failures.Add("preset:$($presetFile.Name):$section")
        }
    }
}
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
# Every script a workflow calls must exist; a renamed script otherwise fails only at runtime
# on a Windows runner, which is the most expensive place to find out. Both pipelines are checked:
# the LTSC one drives the same scripts and would break the same way.
$workflow = Get-Content -LiteralPath (Join-Path $repo '.github/workflows/build-image.yml') -Raw
$workflowFiles = @(Get-ChildItem -LiteralPath (Join-Path $repo '.github/workflows') -Filter '*.yml' | Sort-Object Name)
foreach ($file in $workflowFiles) {
    $text = Get-Content -LiteralPath $file.FullName -Raw
    $calls = [regex]::Matches($text, '\./scripts/([0-9A-Za-z\-]+\.ps1)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    foreach ($script in $calls) {
        if (-not (Test-Path -LiteralPath (Join-Path $repo "scripts/$script"))) {
            Write-Host "  FAIL $($file.Name) references missing script: scripts/$script" -ForegroundColor Red
            [void]$failures.Add("workflow:$($file.Name):$script")
        }
    }
    Write-Host "  $($file.Name) references: $($calls -join ', ')"
}

# ---- answer file template -------------------------------------------------------------
# Both of these were found by actually booting the ISO in a VM, not by the pipeline: Setup
# demands an install key (otherwise it stops on the "Product key" page and waits), and
# FirstLogonCommands must name the payload or the first boot silently does nothing.
$unattendTemplate = Join-Path $repo 'assets/autounattend.xml'
$templateText = Get-Content -LiteralPath $unattendTemplate -Raw
if ($templateText -notmatch '<ProductKey>') {
    Write-Host '  FAIL autounattend.xml has no ProductKey: Setup will stop and prompt' -ForegroundColor Red
    [void]$failures.Add('unattend:no-product-key')
}
if ($templateText -notmatch 'Windows\\Setup\\Provision\\FirstBoot\.ps1') {
    Write-Host '  FAIL autounattend.xml does not call FirstBoot.ps1' -ForegroundColor Red
    [void]$failures.Add('unattend:no-firstboot')
}
if ($failures.Count -eq 0) { Write-Host '  answer file template ok' }

# ---- disk space is reclaimed before the gate that checks it ---------------------------
# The runner's free space varies by a couple of GB between image revisions, so the 30 GB preflight
# sits right at the boundary. The cleanup step has to come first, or the build fails on a full disk
# at a point that only shows up after the ISO download.
$freeIndex = $workflow.IndexOf('name: Free disk space')
$preflightIndex = $workflow.IndexOf('name: Preflight')
if ($freeIndex -lt 0) {
    Write-Host '  FAIL workflow has no disk cleanup step before the space check' -ForegroundColor Red
    [void]$failures.Add('workflow:no-disk-cleanup')
} elseif ($preflightIndex -ge 0 -and $freeIndex -gt $preflightIndex) {
    Write-Host '  FAIL disk cleanup runs after preflight checked the space' -ForegroundColor Red
    [void]$failures.Add('workflow:cleanup-after-preflight')
} else {
    Write-Host '  disk cleanup precedes the space check'
}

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

# ---- Fido must run out of process ----------------------------------------------------
# Fido reads properties that may not exist on the API response ($response.Errors) and depends on
# PowerShell's lenient default to get $null back. Invoked in-process it inherits this repo's
# Set-StrictMode -Version Latest, which turns that probe into a terminating error - the first CI
# run failed exactly that way. The call has to stay a child process.
$fetch = Get-Content -LiteralPath (Join-Path $repo 'scripts/01-fetch-source.ps1') -Raw
if ($fetch -match '&\s*\$fidoPath') {
    Write-Host '  FAIL 01-fetch-source.ps1 invokes Fido in-process under strict mode' -ForegroundColor Red
    [void]$failures.Add('fido:in-process')
}
if ($fetch -notmatch '-File \$fidoPath') {
    Write-Host '  FAIL 01-fetch-source.ps1 does not launch Fido as a child process' -ForegroundColor Red
    [void]$failures.Add('fido:no-child-process')
}
if ($failures.Count -eq 0) { Write-Host '  Fido runs out of process' }

# ---- pipeline scripts own their exit status ------------------------------------------
# GitHub's pwsh wrapper ends every step with `exit $LASTEXITCODE`. Every script here deliberately
# tolerates some non-zero native exits (dism /AnalyzeComponentStore, dism /Optimize-Image, reg
# unload, curl with retries), so a script that does not end with `exit 0` reports a fully
# successful run as a failed step - which is exactly what happened to the fifth build.
$pipelineScripts = @(Get-ChildItem -LiteralPath (Join-Path $repo 'scripts') -File -Filter '*.ps1')
foreach ($script in $pipelineScripts) {
    $lines = @(Get-Content -LiteralPath $script.FullName | Where-Object { $_.Trim() })
    if ($lines.Count -eq 0 -or $lines[-1].Trim() -ne 'exit 0') {
        Write-Host "  FAIL $($script.Name) does not end with 'exit 0'" -ForegroundColor Red
        [void]$failures.Add("exit:$($script.Name)")
    }
}
if ($failures.Count -eq 0) { Write-Host "  $($pipelineScripts.Count) pipeline scripts end with exit 0" }

# ---- oscdimg argument list -----------------------------------------------------------
# Inside an array literal the comma binds tighter than '+', so `'-l' + $label,` yields two
# elements and shifts every positional argument after it. oscdimg then read the label as its
# source folder, treated the media tree as the output file to overwrite and failed with
# 'Could not delete existing file "C:\winbuild\media"'. Assert the builder's arity, not the text.
$packAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repo 'scripts/06-pack-iso.ps1'), [ref]$null, [ref]$null)
$packFn = $packAst.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Get-OscdimgArguments'
    }, $true) | Select-Object -First 1
if (-not $packFn) {
    Write-Host '  FAIL 06-pack-iso.ps1 has no Get-OscdimgArguments builder' -ForegroundColor Red
    [void]$failures.Add('oscdimg:no-builder')
} else {
    . ([scriptblock]::Create($packFn.Extent.Text))
    $built = @(Get-OscdimgArguments -BiosBoot 'C:\m\boot\etfsboot.com' -EfiBoot 'C:\m\efi\efisys.bin' `
            -MediaDir 'C:\m' -IsoPath 'C:\out\a.iso')
    if ($built.Count -ne 8) {
        Write-Host "  FAIL oscdimg argument list has $($built.Count) entries, expected 8" -ForegroundColor Red
        [void]$failures.Add('oscdimg:arity')
    }
    if ($built[4] -ne '-lWINDOWS_CUSTOM') {
        Write-Host "  FAIL oscdimg label must be attached to -l, got '$($built[4])'" -ForegroundColor Red
        [void]$failures.Add('oscdimg:label')
    }
    if ($built[6] -ne 'C:\m' -or $built[7] -ne 'C:\out\a.iso') {
        Write-Host "  FAIL oscdimg source/output are not the last two positionals: '$($built[6])' '$($built[7])'" -ForegroundColor Red
        [void]$failures.Add('oscdimg:positionals')
    }
    if ($failures.Count -eq 0) { Write-Host '  oscdimg arguments: 8 entries, label attached, source then output' }
}

# ---- lint is wired, not just documented ----------------------------------------------
# The settings file is only useful if CI actually runs it. A file that nobody invokes is the
# "looks configured but is not" failure this repo rejects everywhere else.
$lintSettings = Join-Path $repo 'PSScriptAnalyzerSettings.psd1'
if (-not (Test-Path -LiteralPath $lintSettings)) {
    Write-Host '  FAIL PSScriptAnalyzerSettings.psd1 is missing' -ForegroundColor Red
    [void]$failures.Add('lint:no-settings')
} else {
    $lintConfig = Get-Content -LiteralPath $lintSettings -Raw
    foreach ($rule in @('PSAvoidAssignmentToAutomaticVariable', 'PSUseDeclaredVarsMoreThanAssignments')) {
        # These two are not excluded on purpose: they caught real bugs here (an assignment to
        # $matches in Disable-WindowsUpdate.ps1 and dead variables in two tests).
        if ($lintConfig -match [regex]::Escape($rule)) {
            Write-Host "  FAIL the lint settings silently exclude $rule" -ForegroundColor Red
            [void]$failures.Add("lint:excludes:$rule")
        }
    }
    $validateWorkflow = Get-Content -LiteralPath (Join-Path $repo '.github/workflows/validate.yml') -Raw
    if ($validateWorkflow -notmatch 'Invoke-ScriptAnalyzer' -or $validateWorkflow -notmatch 'PSScriptAnalyzerSettings\.psd1') {
        Write-Host '  FAIL validate.yml does not run PSScriptAnalyzer with the repository settings' -ForegroundColor Red
        [void]$failures.Add('lint:not-wired')
    } else {
        Write-Host '  lint: settings present and wired into validate.yml'
    }
}

# ---- every release carries per-part checksums -----------------------------------------
# The ISO is published as .7z volumes; a downloaded part cannot be verified against the ISO hash.
# Both pipelines must write SHA256SUMS and attach it, or a buyer has no way to check the parts.
foreach ($pipeline in @('build-image.yml', 'build-image-ltsc.yml')) {
    $text = Get-Content -LiteralPath (Join-Path $workflowDir $pipeline) -Raw
    if ($text -notmatch 'SHA256SUMS') {
        Write-Host "  FAIL $pipeline does not publish a SHA256SUMS file" -ForegroundColor Red
        [void]$failures.Add("release:no-sums:$pipeline")
    }
    if ($text -notmatch 'Get-FileHash' -or $text -notmatch '\$assets \+= \$sumsPath') {
        Write-Host "  FAIL $pipeline does not hash the parts and attach the file" -ForegroundColor Red
        [void]$failures.Add("release:sums-not-attached:$pipeline")
    }
}
if ($failures.Count -eq 0) { Write-Host '  release: SHA256SUMS is written and attached in both pipelines' }

if ($failures.Count -gt 0) {
    throw "syntax/shape validation failed: $($failures -join ', ')"
}
Write-Host "`nALL SYNTAX/SHAPE CHECKS PASSED"
