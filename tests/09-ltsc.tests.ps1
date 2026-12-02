# Local harness for the LTSC preset and the pipeline that builds it.
# Nothing here needs Windows except the one block that renders the answer file for real; that block
# says so and skips instead of faking a pass.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force
Import-Module (Join-Path $repo 'scripts/lib/Toggles.psm1') -Force

$pro = Read-Preset -Path (Join-Path $repo 'presets/pro.yaml')
$ltsc = Read-Preset -Path (Join-Path $repo 'presets/ltsc.yaml')

# ---- the LTSC preset is the pro preset minus what LTSC does not ship -------------------
if ([string]$ltsc['name'] -ne 'ltsc') { throw "ltsc preset name is '$($ltsc['name'])'" }
foreach ($section in @('name', 'description', 'image', 'toggles', 'appx', 'features', 'capabilities', 'languages', 'registry', 'provision')) {
    if (-not (Test-Key -Object $ltsc -Key $section)) { throw "ltsc preset is missing section '$section'" }
}

# Registry and provisioning are the image's purpose (graphical office/software-test box), not its
# edition. Both presets inherit them from presets/base.yaml; this asserts the merged result is
# still identical, which is what a reader of either preset would assume.
foreach ($section in @('image', 'toggles', 'capabilities', 'languages', 'registry', 'provision')) {
    $proJson = $pro[$section] | ConvertTo-Json -Depth 12 -Compress
    $ltscJson = $ltsc[$section] | ConvertTo-Json -Depth 12 -Compress
    if ($proJson -ne $ltscJson) { throw "ltsc preset's '$section' section has drifted from pro.yaml" }
}
Write-Host 'registry, provisioning, image, toggles and languages are identical to pro.yaml'

# ---- appx rules only name packages LTSC actually carries -------------------------------
# LTSC does not distribute the consumer set, so a rule for it can only ever be a no-match. The
# report's no-match column is the alarm for "the media layout changed"; filling it with rules that
# can never match would hide the one that matters.
$appxRules = @($ltsc['appx'])
Write-Host "appx rules: $($appxRules.Count)"
foreach ($rule in $appxRules) {
    $hasId = Test-Key -Object $rule -Key 'id'
    $hasMatch = Test-Key -Object $rule -Key 'match'
    if (-not $hasId -and -not $hasMatch) { throw "ltsc appx rule has neither id nor match: $($rule | ConvertTo-Json -Compress)" }
    if (-not (Test-Key -Object $rule -Key 'reason')) { throw "ltsc appx rule has no reason: $($rule | ConvertTo-Json -Compress)" }
}
$selectors = @($appxRules | ForEach-Object { if (Test-Key -Object $_ -Key 'id') { [string]$_['id'] } else { [string]$_['match'] } })
foreach ($expected in @('Microsoft.OutlookForWindows', 'Microsoft.MicrosoftEdge.Stable')) {
    if ($selectors -notcontains $expected) { throw "ltsc preset lost its '$expected' rule" }
}
# SecHealthUI is policy-locked: DISM refuses it with 0x80073CFA offline and online, so a rule for
# it is a build failure in waiting (2026-11-30 run 46495888092), not a size win.
if ($selectors -contains 'Microsoft.SecHealthUI') {
    throw 'ltsc preset lists Microsoft.SecHealthUI, which DISM refuses to remove (0x80073CFA)'
}
$notShipped = @(
    'Microsoft.WindowsStore', 'Microsoft.StorePurchaseApp', 'MicrosoftWindows.Client.WebExperience',
    'Microsoft.Bing*', 'Microsoft.GamingApp', 'Microsoft.XboxIdentityProvider', 'Clipchamp.Clipchamp',
    'Microsoft.MicrosoftSolitaireCollection', 'Microsoft.GetHelp', 'Microsoft.MicrosoftOfficeHub'
)
foreach ($stale in $notShipped) {
    if ($selectors -contains $stale) { throw "ltsc preset lists '$stale', which LTSC media does not ship: that rule is a permanent no-match" }
}
Write-Host 'appx rules: 2, all carried by LTSC, none of the consumer set, none policy-locked'

# Edge stays in the image (the switch is off) because EdgeRemover runs at first logon.
$edgeRule = @($appxRules | Where-Object { [string]$_['id'] -eq 'Microsoft.MicrosoftEdge.Stable' })[0]
if ($edgeRule['enabled'] -ne $false) { throw 'the Edge appx rule must stay switched off: first boot removes Edge, not the image' }

# ---- LTSC 2024 has no IE11 optional feature -------------------------------------------
$featureNames = @($ltsc['features'] | ForEach-Object { [string]$_['name'] })
if ($featureNames -contains 'Internet-Explorer-Optional-amd64') {
    throw 'LTSC 2024 ships no IE11 optional feature: that rule is a permanent no-match'
}
foreach ($expected in @('Printing-XPSServices-Features', 'WorkFolders-Client')) {
    if ($featureNames -notcontains $expected) { throw "ltsc preset lost its '$expected' feature rule" }
}
Write-Host "features: $($featureNames -join ', ')"

# ---- the switch layer resolves the LTSC preset ----------------------------------------
# A preset the resolver cannot read fails only on the Windows runner, after the ISO download.
$resolved = New-ToggleResolution -Preset $ltsc
Write-Host "switches: $($resolved.items.Count)  active profile steps: $($resolved.steps.Count)"
if ($resolved.items.Count -lt 100) { throw "expected every LTSC rule to be switchable, got $($resolved.items.Count)" }
foreach ($section in @('appx', 'features', 'capabilities', 'registry', 'path', 'winget', 'commands', 'tasks')) {
    $count = @($resolved.items | Where-Object { $_.section -eq $section }).Count
    if ($count -eq 0) { throw "no switchable LTSC rule in section $section" }
}
if (Test-ToggleEnabled -Resolution $resolved -Section 'appx' -Item $edgeRule) {
    throw 'the Edge appx rule is enabled:false in the LTSC preset but resolved as on'
}
Write-Host 'every LTSC rule is addressable by a switch'

# ---- the LSCT workflow mirrors the pro pipeline ---------------------------------------
$workflowPath = Join-Path $repo '.github/workflows/build-image-ltsc.yml'
if (-not (Test-Path -LiteralPath $workflowPath)) { throw 'build-image-ltsc.yml is missing' }
$workflow = Get-Content -LiteralPath $workflowPath -Raw

$referenced = [regex]::Matches($workflow, '\./scripts/([0-9A-Za-z\-]+\.ps1)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
foreach ($script in $referenced) {
    if (-not (Test-Path -LiteralPath (Join-Path $repo "scripts/$script"))) {
        throw "LTSC workflow references missing script: scripts/$script"
    }
}
foreach ($script in @('01-fetch-source.ps1', '03-select-edition.ps1', '04-service-image.ps1', '05-inject-unattend.ps1', '06-pack-iso.ps1', '07-verify.ps1')) {
    if ($referenced -notcontains $script) { throw "LTSC workflow never runs scripts/$script" }
}

# LTSC media is not on the Fido connector: a build that falls back to Fido would silently produce
# a Pro ISO. The pinned URL has to be required, not merely preferred.
if ($workflow -notmatch 'SourceIsoUrl\s*=\s*\$env:LTSC_ISO_URL') { throw 'the LTSC workflow does not pin the source ISO URL' }
if ($workflow -notmatch 'if \(-not \$env:LTSC_ISO_URL\)') { throw 'the LTSC workflow does not fail when LTSC_ISO_URL is unset' }
if ($workflow -match 'SOURCE_ISO_URL') { throw 'the LTSC workflow must not read the retail SOURCE_ISO_URL variable' }
if ($workflow -match '(?m)^\s+schedule:') { throw 'the LTSC workflow should not run on a schedule: Microsoft does not reissue LTSC media monthly' }

# The lessons the pro pipeline learned the expensive way apply here too.
if ($workflow -notmatch '(?s)name: Free disk space.*name: Preflight') { throw 'the LTSC workflow checks disk space before reclaiming any' }
if ($workflow -notmatch '(?s)Expand media.*Reclaim source ISO.*source\\windows\.iso') { throw 'the LTSC workflow does not delete the source ISO after expanding it' }
if ($workflow -notmatch '(?s)Install ADK deployment tools.*oscdimg\.exe is missing') { throw 'the LTSC workflow does not retry the choco feed and confirm oscdimg' }
if ($workflow -notmatch '(?s)Publish release.*foreach \(\$iso in \$isos\)') { throw 'the LTSC release step still uploads a single ISO' }
if ($workflow -notmatch "win11-ltsc2024-") { throw 'the LTSC release tag does not mark itself as LTSC' }
if ($workflow -notmatch '06-pack-iso\.ps1 -BuildRoot \$env:BUILD_ROOT -OutputName \$name -Physical') {
    throw 'the LTSC workflow does not build the physical-machine image'
}
Write-Host "LTSC workflow: $($referenced.Count) scripts, pinned ISO, both ISOs, own release tag"

# ---- the answer file key is chosen per media ------------------------------------------
# The retail generic key in the template selects the retail edition set. Handing it to Setup on
# LTSC media fails with "this key doesn't match any available image", so the LTSC workflow passes
# a key of its own, and an empty one means "drop the element".
if ($workflow -notmatch '\$params\.ProductKey\s*=\s*\$env:LTSC_PRODUCT_KEY') {
    throw 'the LTSC workflow does not pass the product key decision to 05-inject-unattend'
}
$inject = Get-Content -LiteralPath (Join-Path $repo 'scripts/05-inject-unattend.ps1') -Raw
foreach ($needle in @('$PSBoundParameters.ContainsKey(''ProductKey'')', '(?s)\s*<ProductKey>.*?</ProductKey>', 'productKey   = $productKeyMode')) {
    if (-not $inject.Contains($needle)) { throw "05-inject-unattend lost '$needle': the three key modes would collapse into one" }
}
$verify = Get-Content -LiteralPath (Join-Path $repo 'scripts/07-verify.ps1') -Raw
foreach ($needle in @('productKey', 'answer file carries no product key')) {
    if (-not $verify.Contains($needle)) { throw "07-verify would fail a build that deliberately carries no key: missing $needle" }
}
Write-Host 'answer file: template key, replacement key and no-key are all reachable'

# ---- render the answer file for real (Windows only) ------------------------------------
# 05 builds its child paths with Windows separators, so it cannot run on a POSIX file system.
$onWindows = ($PSVersionTable.PSVersion.Major -lt 6) -or $IsWindows
if (-not $onWindows) {
    Write-Host 'answer file rendering: skipped (needs Windows)'
} else {
    $sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ('wcb-ltsc-' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path (Join-Path $sandbox 'media') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $sandbox 'provision-staging') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $sandbox 'provision-staging/FirstBoot.ps1') -Value '# marker' -Encoding UTF8

        $base = @{
            BuildRoot     = $sandbox
            AdminPassword = 'test-only'
            ComputerName  = 'ltsc-test'
        }
        $render = {
            param([hashtable]$Params)
            $injectScript = Join-Path $repo 'scripts/05-inject-unattend.ps1'
            & $injectScript @Params | Out-Null
            $text = Get-Content -LiteralPath (Join-Path $sandbox 'media/autounattend.xml') -Raw
            $report = Get-Content -LiteralPath (Join-Path $sandbox 'report/unattend.json') -Raw | ConvertFrom-Json
            return [pscustomobject]@{ text = $text; mode = [string]$report.productKey }
        }

        $template = & $render $base
        if ($template.mode -ne 'template') { throw "no -ProductKey should keep the template key, got '$($template.mode)'" }
        if ($template.text -notmatch '<Key>VK7JG-NPHTM-C97JM-9MPGT-3V66T</Key>') { throw 'the template key was not rendered as-is' }

        $none = & $render ($base + @{ ProductKey = '' })
        if ($none.mode -ne 'none') { throw "an empty -ProductKey should drop the element, got '$($none.mode)'" }
        if ($none.text -match '<ProductKey>') { throw 'an empty -ProductKey left the product key element in the answer file' }
        if ($none.text -match '\{\{[A-Z_]+\}\}') { throw 'dropping the key left an unresolved token' }

        $custom = & $render ($base + @{ ProductKey = 'M7XTQ-FN8P6-TTKYV-9D4CC-J462D' })
        if ($custom.mode -ne 'custom') { throw "a -ProductKey value should replace the key, got '$($custom.mode)'" }
        if ($custom.text -notmatch '<Key>M7XTQ-FN8P6-TTKYV-9D4CC-J462D</Key>') { throw 'the replacement key is not in the answer file' }
        if ($custom.text -match 'VK7JG') { throw 'the retail key is still in the answer file after the replacement' }
        Write-Host 'answer file rendering: template, none and custom all render as designed'
    } finally {
        if (Test-Path -LiteralPath $sandbox) { Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Write-Host "`nALL LTSC CHECKS PASSED"
exit 0
