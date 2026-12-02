#Requires -Version 5.1
<#
.SYNOPSIS
    Re-opens the serviced image and proves the preset was applied, then writes the build report.
.DESCRIPTION
    A serviced WIM that was never read back is not evidence. This step mounts the image read-only and
    re-runs the same matching rules the servicing step used, so a rule that was recorded as removed
    but is still present fails the build.

    Output is manifest.json (machine readable, meant to travel with the release) and report.md
    (human readable, used as the release notes body).
#>
[CmdletBinding()]
param(
    [string]$BuildRoot = 'C:\winbuild'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\Common.psm1') -Force
Import-Module Dism -ErrorAction Stop

$wimPath = Join-Path $BuildRoot 'media\sources\install.wim'
$mediaDir = Join-Path $BuildRoot 'media'
$reportDir = Join-Path $BuildRoot 'report'
$verifyDir = Join-Path $BuildRoot 'verify'

Assert-Path -Path $wimPath -Label 'install.wim'
New-Directory -Path $reportDir
if (Test-Path -LiteralPath $verifyDir) { Remove-Item -LiteralPath $verifyDir -Recurse -Force }
New-Directory -Path $verifyDir

$source = Read-JsonFile -Path (Join-Path $BuildRoot 'source\source.json')
$baseline = Read-JsonFile -Path (Join-Path $BuildRoot 'report\baseline.json')
$service = Read-JsonFile -Path (Join-Path $BuildRoot 'report\service.json')
$unattend = Read-JsonFile -Path (Join-Path $BuildRoot 'report\unattend.json')
$pack = Read-JsonFile -Path (Join-Path $BuildRoot 'report\pack.json')

$failures = New-Object System.Collections.ArrayList
$checks = New-Object System.Collections.ArrayList

function Add-Check {
    param([string]$Name, [bool]$Passed, [string]$Detail = '')
    [void]$checks.Add([pscustomobject]@{ name = $Name; passed = $Passed; detail = $Detail })
    if ($Passed) {
        Write-Detail "pass: $Name"
    } else {
        Write-Note "FAIL: $Name $Detail"
        [void]$failures.Add("$Name $Detail")
    }
}

# Fido returns a signed, time-limited download URL. The query string is the credential, and the
# report and manifest both end up as release assets, so only the part that identifies the media
# (scheme, host, path) is published.
function Get-UrlWithoutQuery {
    param([string]$Url)
    if (-not $Url) { return '' }
    $parsed = $null
    if (-not [System.Uri]::TryCreate($Url, [System.UriKind]::Absolute, [ref]$parsed)) { return $Url }
    return $parsed.GetLeftPart([System.UriPartial]::Path)
}

Write-Step 'Answer file'
$unattendPath = Join-Path $mediaDir 'autounattend.xml'
Add-Check -Name 'autounattend.xml present in media root' -Passed (Test-Path -LiteralPath $unattendPath)
if (Test-Path -LiteralPath $unattendPath) {
    $raw = Get-Content -LiteralPath $unattendPath -Raw
    Add-Check -Name 'no unresolved tokens in answer file' -Passed (-not ($raw -match '\{\{[A-Z_]+\}\}'))
    Add-Check -Name 'FirstLogonCommands points at the payload' -Passed ($raw -match 'Windows\\Setup\\Provision\\FirstBoot\.ps1')
    # Without a product key Setup stops on the "Product key" page and waits for input, which is
    # exactly what the dockurr boot test hit. The key only selects the edition here; it does not
    # activate anything.
    # 05 records which of the three modes it used. 'none' is the LTSC evaluation media path: the
    # template key is a retail one and Setup rejects it against an LTSC image, so the whole element
    # is dropped and Setup installs the edition the media carries. Probed before it is read, because
    # a report from a build before this field existed has no such property under strict mode.
    $productKeyMode = if (@($unattend.PSObject.Properties.Name) -contains 'productKey') { [string]$unattend.productKey } else { 'template' }
    if ($productKeyMode -eq 'none') {
        Add-Check -Name 'answer file carries no product key (evaluation media)' -Passed (-not ($raw -match '<ProductKey>'))
    } else {
        Add-Check -Name 'product key present (Setup would otherwise prompt)' -Passed ($raw -match '<ProductKey>')
    }
}

Write-Step 'Mounted image assertions'
$mounted = $false
try {
    Mount-WindowsImage -ImagePath $wimPath -Index 1 -Path $verifyDir -ReadOnly | Out-Null
    $mounted = $true

    $provisioned = @(Get-AppxProvisionedPackage -Path $verifyDir)
    $removedSelectors = @($service.appx | Where-Object { $_.status -eq 'removed' } | ForEach-Object { $_.rule } | Sort-Object -Unique)
    foreach ($selector in $removedSelectors) {
        $still = @($provisioned | Where-Object { $_.DisplayName -like $selector })
        Add-Check -Name "appx removed: $selector" -Passed ($still.Count -eq 0) -Detail (($still | ForEach-Object DisplayName) -join ', ')
    }
    # A removal DISM refused is a deviation from the preset, not a warning: the package is still
    # in the image. 04 records it (instead of discarding the mounted image) so this check can name
    # every one of them in a single build.
    $appxFailed = @($service.appx | Where-Object { $_.status -eq 'failed' })
    Add-Check -Name 'no appx removal failed' -Passed ($appxFailed.Count -eq 0) `
        -Detail (($appxFailed | ForEach-Object { "$($_.rule): $($_.detail)" }) -join '; ')

    $payloadDir = Join-Path $verifyDir 'Windows\Setup\Provision'
    Add-Check -Name 'FirstBoot.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'FirstBoot.ps1'))
    Add-Check -Name 'Configure-Shell.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Configure-Shell.ps1'))
    Add-Check -Name 'Configure-Access.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Configure-Access.ps1'))
    Add-Check -Name 'Configure-PowerToys.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Configure-PowerToys.ps1'))
    Add-Check -Name 'Configure-Memory.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Configure-Memory.ps1'))
    Add-Check -Name 'Configure-Network.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Configure-Network.ps1'))
    Add-Check -Name 'Reclaim-Memory.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Reclaim-Memory.ps1'))
    Add-Check -Name 'Remove-Edge.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Remove-Edge.ps1'))
    Add-Check -Name 'Remove-OneDrive.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Remove-OneDrive.ps1'))
    Add-Check -Name 'Configure-Desktop.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Configure-Desktop.ps1'))
    Add-Check -Name 'Configure-Languages.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Configure-Languages.ps1'))
    Add-Check -Name 'Disable-ReservedStorage.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Disable-ReservedStorage.ps1'))
    Add-Check -Name 'Disable-WindowsUpdate.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Disable-WindowsUpdate.ps1'))
    Add-Check -Name 'Save-RollbackState.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Save-RollbackState.ps1'))
    Add-Check -Name 'Test-Provision.ps1 embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'Test-Provision.ps1'))
    Add-Check -Name 'provision.json embedded' -Passed (Test-Path -LiteralPath (Join-Path $payloadDir 'provision.json'))

    # The desktop asset is referenced by the WallPaper registry value, so a build that wrote the
    # value but not the file ships a profile pointing at nothing (Windows then falls back to the
    # Spotlight collection it was meant to replace).
    if ($service.wallpaper) {
        $wallpaperRelative = ([string]$service.wallpaper.path) -replace '^[A-Za-z]:\\', ''
        $wallpaperEmbedded = Join-Path $verifyDir $wallpaperRelative
        Add-Check -Name 'desktop wallpaper embedded' -Passed (Test-Path -LiteralPath $wallpaperEmbedded) -Detail $wallpaperRelative
        if (Test-Path -LiteralPath $wallpaperEmbedded) {
            $wallpaperSha = Get-Sha256 -Path $wallpaperEmbedded
            Add-Check -Name 'desktop wallpaper unchanged' -Passed ($wallpaperSha -eq $service.wallpaper.sha256) -Detail "sha256=$wallpaperSha"
        }
    }

    # Fonts are shipped as files; a face name in Terminal settings is useless without them.
    foreach ($font in @($service.fonts)) {
        if (-not $font) { continue }
        foreach ($fileName in @($font.files)) {
            # Fonts live under payload\fonts: 04 stages them into <staging>\payload\fonts and
            # Configure-Shell reads them from $PayloadDir\fonts. Checking <provision>\fonts
            # instead asserted a path nothing ever writes to.
            Add-Check -Name "font embedded: $fileName" -Passed (Test-Path -LiteralPath (Join-Path $payloadDir "payload\fonts\$fileName"))
        }
    }

    # Anything the preset asked to prune must actually be gone from the serviced image.
    foreach ($record in @($service.pruned)) {
        if (-not $record -or $record.status -ne 'removed') { continue }
        $relative = [string]$record.rule
        Add-Check -Name "pruned from image: $relative" -Passed (-not (Test-Path -LiteralPath (Join-Path $verifyDir $relative))) -Detail $record.detail
    }

    # A prune the servicing step could not complete is a deviation from the preset, not a warning:
    # the report already names the path, so the build should not ship a larger image silently.
    $pruneFailed = @($service.pruned | Where-Object { $_.status -eq 'failed' })
    Add-Check -Name 'every declared prune completed' -Passed ($pruneFailed.Count -eq 0) `
        -Detail (($pruneFailed | ForEach-Object { "$($_.rule): $($_.detail)" }) -join '; ')

    # The ninth build shipped an ISO that could not install: winre.wim had been pruned, and Setup's
    # Downlevel phase extracts it from install.wim to build SafeOS (0x80070003). The file is a hard
    # prerequisite of Setup, so its presence is now a build gate rather than a size optimization.
    $winrePath = Join-Path $verifyDir 'Windows\System32\Recovery\Winre.wim'
    $winrePresent = Test-Path -LiteralPath $winrePath
    $winreMb = if ($winrePresent) { [math]::Round((Get-Item -LiteralPath $winrePath).Length / 1MB, 1) } else { 0 }
    Add-Check -Name 'WinRE payload kept for Setup' -Passed $winrePresent -Detail "$winreMb MB (disabled at first boot instead)"

    # Offline installers are only useful if the bytes that land in the image are the bytes the
    # build downloaded, so each payload is rehashed from the serviced image.
    foreach ($record in @($service.payloadFiles)) {
        if (-not $record) { continue }
        # Records carry their in-image path, which is not always payload\<file> (extracted tools
        # live under payload\tools).
        $relative = if ($record.path) { $record.path -replace '^[A-Za-z]:\\', '' } else { "Windows\Setup\Provision\payload\$($record.file)" }
        $embedded = Join-Path $verifyDir $relative
        if (-not (Test-Path -LiteralPath $embedded)) {
            Add-Check -Name "payload embedded: $($record.file)" -Passed $false -Detail "missing at $relative"
            continue
        }
        $embeddedSha = Get-Sha256 -Path $embedded
        Add-Check -Name "payload embedded: $($record.file)" -Passed ($embeddedSha -eq $record.sha256) -Detail "sha256=$embeddedSha"
    }

    if (Test-Path -LiteralPath (Join-Path $payloadDir 'provision.json')) {
        $embedded = Get-Content -LiteralPath (Join-Path $payloadDir 'provision.json') -Raw | ConvertFrom-Json
        $counts = "winget=$(@($embedded.winget).Count) offline=$(@($embedded.offline).Count) commands=$(@($embedded.commands).Count)"
        Add-Check -Name 'provision.json parses' -Passed $true -Detail $counts

        # The toolset is the part of provisioning a person notices missing first: a first boot that
        # installed nothing still leaves a working desktop. Name the command-line tools explicitly,
        # so the report says which one is absent instead of only counting entries.
        $wingetIds = @($embedded.winget | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_.id } })
        $toolset = @('sxyazi.yazi', 'sharkdp.bat', 'eza-community.eza', 'jqlang.jq', 'dbrgn.tealdeer')
        $missingTools = @($toolset | Where-Object { $wingetIds -notcontains $_ })
        $toolsetDetail = if ($missingTools.Count -eq 0) { "$($toolset.Count) tools queued" } else { "missing: $($missingTools -join ', ')" }
        Add-Check -Name 'toolset queued for first boot' -Passed ($missingTools.Count -eq 0) -Detail $toolsetDetail

        if ($embedded.shell) {
            $shellBits = @()
            if ($embedded.shell.ohMyPosh) { $shellBits += 'oh-my-posh' }
            if ($embedded.shell.coreutils) { $shellBits += 'coreutils' }
            if ($embedded.shell.git) { $shellBits += "git($(@($embedded.shell.git.PSObject.Properties).Count) keys)" }
            Add-Check -Name 'shell configuration embedded' -Passed ($shellBits.Count -gt 0) -Detail ($shellBits -join ' ')
        }

        $accessBits = @()
        $accessBits += "features=$(@($embedded.features).Count)"
        $accessBits += "firewall=$(@($embedded.firewall).Count)"
        $accessBits += "fonts=$(@($embedded.fonts).Count)"
        if ($embedded.sudo) { $accessBits += "sudo=$($embedded.sudo.mode)" }
        if ($embedded.powerToys) { $accessBits += "powertoys=$(@($embedded.powerToys.enabled.PSObject.Properties).Count)" }
        if ($embedded.memory) { $accessBits += "pagefile=$($embedded.memory.pagefile.mode)" }
        if ($embedded.network) { $accessBits += "network=$(@($embedded.network.PSObject.Properties).Count) groups" }
        if ($embedded.edge) { $accessBits += "edge=$($embedded.edge.file)" }
        if ($embedded.windowsUpdate) { $accessBits += "windowsUpdate=$($embedded.windowsUpdate.disableAtEnd)" }
        Add-Check -Name 'access configuration embedded' -Passed ($accessBits.Count -gt 0) -Detail ($accessBits -join ' ')

        # A configured removal whose payload did not ship would fail at first logon, after the
        # image is already installed. Catch it here instead.
        if ($embedded.edge) {
            $edgeRelative = ([string]$embedded.edge.script) -replace '^[A-Za-z]:\\', ''
            Add-Check -Name 'Edge removal payload embedded' -Passed (Test-Path -LiteralPath (Join-Path $verifyDir $edgeRelative)) -Detail $edgeRelative
        }

        # Every declared offline installer must resolve to a file that actually shipped.
        foreach ($item in @($embedded.offline)) {
            if (-not $item) { continue }
            Add-Check -Name "offline installer present: $($item.path)" -Passed (Test-Path -LiteralPath (Join-Path $verifyDir ($item.path -replace '^[A-Za-z]:\\', '')))
        }
    }

    # 04 disables with `Disable-WindowsOptionalFeature -Remove`. The offline image then reports
    # State=Disabled, or DisabledWithPayloadRemoved once the payload is gone, or no record at all.
    # All of those mean "not enabled", so match the prefix instead of enumerating the values - the
    # eighth run failed on the second one. The observed state goes into the detail either way.
    $featureResults = @($service.features | Where-Object { $_.status -eq 'disabled' })
    foreach ($entry in $featureResults) {
        $feature = Get-WindowsOptionalFeature -Path $verifyDir -FeatureName $entry.rule -ErrorAction SilentlyContinue
        $stateNow = if ($feature) { [string]$feature.State } else { 'absent' }
        $isDisabled = ($stateNow -eq 'absent') -or ($stateNow -like 'Disabled*')
        Add-Check -Name "feature disabled: $($entry.rule)" -Passed $isDisabled -Detail "state=$stateNow"
    }

    $imageInfo = Get-WindowsImage -ImagePath $wimPath -Index 1

    # Release gate: the preset declares which media this rule set was reviewed against. Fido's
    # `-Rel Latest` will otherwise deliver a new build and every rule can silently stop matching.
    # The outer @() is not cosmetic: service.json written by an earlier 04 carried a bare string
    # here, and a scalar has no .Count under strict mode, which killed run 46924866002 inside the
    # check itself. Accept either shape.
    $supportedBuilds = @(if (@($service.PSObject.Properties.Name) -contains 'supportedBuilds' -and $null -ne $service.supportedBuilds) { $service.supportedBuilds } else { @() })
    if ($supportedBuilds.Count -gt 0) {
        $actualVersion = [string]$imageInfo.Version
        $buildKey = (($actualVersion -split '\.') | Select-Object -First 3) -join '.'
        $supported = ($supportedBuilds -contains $actualVersion) -or ($supportedBuilds -contains $buildKey)
        Add-Check -Name "image build is supported ($($supportedBuilds -join ', '))" -Passed $supported -Detail "version=$actualVersion"
    } else {
        Write-Note 'no supportedBuilds in service.json: the media version was not gated'
    }

    # Language packs are installed offline from the FoD ISO, so a missing cab or a booted servicing
    # stack is recorded rather than thrown: the report names the capability, and the check below
    # turns any recorded failure into a build failure.
    # The property is probed first: service.json from a preset without a languages section has no
    # such field, and strict mode makes reading it a terminating error.
    $languageRecords = @(if (@($service.PSObject.Properties.Name) -contains 'languages' -and $null -ne $service.languages) { $service.languages } else { @() })
    $languageInstalled = @($languageRecords | Where-Object { $_.status -eq 'installed' })
    $languageFailed = @($languageRecords | Where-Object { $_.status -eq 'failed' })
    foreach ($entry in $languageInstalled) {
        $capability = Get-WindowsCapability -Path $verifyDir -Name $entry.rule -ErrorAction SilentlyContinue
        $stateNow = if ($capability) { [string]$capability.State } else { 'absent' }
        Add-Check -Name "language installed: $($entry.rule)" -Passed ($stateNow -eq 'Installed') -Detail "state=$stateNow"
    }
    Add-Check -Name 'no language pack failed to install' -Passed ($languageFailed.Count -eq 0) `
        -Detail (($languageFailed | ForEach-Object { "$($_.rule): $($_.detail)" }) -join '; ')

    # ---- final registry re-check ------------------------------------------------------
    # 04 reads every value back in the same mount session it wrote it in. That catches a coerced
    # value, not a value that was later overwritten or lost on commit. Re-load the committed hives
    # from the serviced image and re-assert the recorded rules. The mount is read-only, so the
    # hive files are copied out first: reg load needs a writable file.
    $regRules = @($service.registry | Where-Object { $_.status -eq 'set' })
    if ($regRules.Count -gt 0) {
        $hiveFiles = @{
            software = 'Windows\System32\config\SOFTWARE'
            system   = 'Windows\System32\config\SYSTEM'
            default  = 'Windows\System32\config\DEFAULT'
            user     = 'Users\Default\NTUSER.DAT'
        }
        $hiveScratch = Join-Path $BuildRoot 'verify-hives'
        if (Test-Path -LiteralPath $hiveScratch) { Remove-Item -LiteralPath $hiveScratch -Recurse -Force }
        New-Directory -Path $hiveScratch
        try {
            foreach ($group in ($regRules | Group-Object { ([string]$_.hive).ToLowerInvariant() })) {
                $hiveName = $group.Name
                if (-not $hiveFiles.ContainsKey($hiveName)) {
                    Add-Check -Name "registry re-check: hive $hiveName" -Passed $false -Detail 'unknown hive in service.json'
                    continue
                }
                $hiveCopy = Join-Path $hiveScratch "$hiveName.dat"
                Copy-Item -LiteralPath (Join-Path $verifyDir $hiveFiles[$hiveName]) -Destination $hiveCopy -Force
                $hiveKey = 'WCV_' + $hiveName.ToUpperInvariant()
                Invoke-Native -FilePath 'reg.exe' -ArgumentList @('load', "HKLM\$hiveKey", $hiveCopy) | Out-Null
                try {
                    foreach ($rule in $group.Group) {
                        $regType = Convert-RegType -Type ([string]$rule.type)
                        $valueName = if (@($rule.PSObject.Properties.Name) -contains 'name') { [string]$rule.name } else { '' }
                        $keyPath = "HKLM\$hiveKey\$([string]$rule.key)"
                        $readback = Get-RegistryReadback -KeyPath $keyPath -ValueName $valueName
                        $label = "$hiveName\$([string]$rule.key)" + $(if ($valueName) { "\$valueName" } else { '' })
                        if (-not $readback) {
                            Add-Check -Name "registry survives: $label" -Passed $false -Detail 'value absent from the committed hive'
                            continue
                        }
                        if ($readback.type -ne $regType) {
                            Add-Check -Name "registry survives: $label" -Passed $false -Detail "type is $($readback.type), expected $regType"
                            continue
                        }
                        $verdict = Compare-RegistryData -RegType $regType -Expected ([string]$rule.value) -Actual $readback.data
                        Add-Check -Name "registry survives: $label" -Passed $verdict.ok -Detail $verdict.detail
                    }
                } finally {
                    Invoke-Native -FilePath 'reg.exe' -ArgumentList @('unload', "HKLM\$hiveKey") -AllowFailure | Out-Null
                }
            }
        } finally {
            if (Test-Path -LiteralPath $hiveScratch) { Remove-Item -LiteralPath $hiveScratch -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
} finally {
    if ($mounted) {
        Dismount-WindowsImage -Path $verifyDir -Discard | Out-Null
    }
    if (Test-Path -LiteralPath $verifyDir) { Remove-Item -LiteralPath $verifyDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Step 'Artifacts'
$finalWimBytes = (Get-Item -LiteralPath $wimPath).Length
$baselineBytes = [int64]$baseline.wim.sizeBytes
$deltaMb = [math]::Round(($baselineBytes - $finalWimBytes) / 1MB, 1)
Add-Check -Name 'output ISO exists' -Passed (Test-Path -LiteralPath (Join-Path $BuildRoot "out\$($pack.iso.file)"))

# The physical-machine image is the same media without the answer file. Two things can go wrong
# silently there: the file is missing from the release, or the answer file was not put back into
# the media tree and the unattended build would ship without it next time.
$hasPhysical = @($pack.PSObject.Properties.Name) -contains 'physical'
if ($hasPhysical) {
    Add-Check -Name 'physical ISO exists' -Passed (Test-Path -LiteralPath (Join-Path $BuildRoot "out\$($pack.physical.file)")) -Detail $pack.physical.file
    Add-Check -Name 'physical ISO packs no answer file' -Passed ($pack.physical.hasAnswerFile -eq $false)
    Add-Check -Name 'answer file restored in the media tree' -Passed (Test-Path -LiteralPath (Join-Path $mediaDir 'autounattend.xml'))
    Add-Check -Name 'install notes removed from the unattended media' -Passed (-not (Test-Path -LiteralPath (Join-Path $mediaDir 'install-notes.txt')))
} else {
    Add-Check -Name 'physical ISO built' -Passed $false -Detail 'pack.json has no physical entry; the workflow step is missing'
}

if ($failures.Count -gt 0) {
    Write-Note "$($failures.Count) verification check(s) failed"
}

$appxRemoved = @($service.appx | Where-Object { $_.status -eq 'removed' })
$appxSkipped = @($service.appx | Where-Object { $_.status -eq 'skipped' })
$appxNoMatch = @($service.appx | Where-Object { $_.status -eq 'no-match' })
$featureNoMatch = @($service.features | Where-Object { $_.status -eq 'no-match' })
$capRemoved = @($service.capabilities | Where-Object { $_.status -eq 'removed' })
$capNoMatch = @($service.capabilities | Where-Object { $_.status -eq 'no-match' })
$regSet = @($service.registry | Where-Object { $_.status -eq 'set' })
$regFailed = @($service.registry | Where-Object { $_.status -eq 'failed' })
$regUnverified = @($service.registry | Where-Object { $_.status -eq 'unverified' })

# A value the build wrote but could not read back is not applied by any standard this pipeline
# accepts: the whole point of the readback pass is to make silent drift a build failure.
Add-Check -Name 'every registry value verified by readback' -Passed ($regUnverified.Count -eq 0) `
    -Detail (($regUnverified | ForEach-Object { "$($_.rule): $($_.detail)" }) -join '; ')
Add-Check -Name 'no registry write failed' -Passed ($regFailed.Count -eq 0) `
    -Detail (($regFailed | ForEach-Object { $_.rule }) -join ', ')

Write-JsonFile -Path (Join-Path $BuildRoot 'out\manifest.json') -InputObject ([pscustomobject]@{
    schema      = 1
    generatedAt = (Get-Date).ToUniversalTime().ToString('o')
    # Fido hands out a time-limited signed URL; its query string is a download token, and the
    # manifest is published as a release asset. Host and path identify the exact media, so the
    # provenance survives without shipping the credential.
    source      = [pscustomobject]@{
        requested   = $source.requested
        resolver    = $source.resolver
        downloadUrl = Get-UrlWithoutQuery -Url $source.downloadUrl
        file        = $source.file
        fetchedAt   = $source.fetchedAt
    }
    selection   = $baseline.selected
    preset      = $service.preset
    image       = [pscustomobject]@{
        file        = $pack.iso.file
        sha256      = $pack.iso.sha256
        sizeBytes   = $pack.iso.sizeBytes
        volumeLabel = $pack.iso.label
        wim         = [pscustomobject]@{
            version   = $imageInfo.Version
            sizeBytes = $finalWimBytes
            sha256    = Get-Sha256 -Path $wimPath
        }
    }
    unattend    = $unattend
    tools       = [pscustomobject]@{ oscdimg = $pack.oscdimg }
    # The physical-machine media is the same image without the answer file. It is recorded here so
    # the published hash covers both discs, not just the one the unattended path produces.
    physicalIso = if ($hasPhysical) {
        [pscustomobject]@{
            file        = $pack.physical.file
            sha256      = $pack.physical.sha256
            sizeBytes   = $pack.physical.sizeBytes
            volumeLabel = $pack.physical.label
        }
    } else { $null }
    results     = [pscustomobject]@{
        appx         = $service.appx
        features     = $service.features
        capabilities = $service.capabilities
        registry     = $service.registry
        payload      = $service.payload
        payloadFiles = $service.payloadFiles
        fonts        = $service.fonts
    }
    verification = [pscustomobject]@{
        passed = ($failures.Count -eq 0)
        checks = @($checks)
    }
})

$report = New-Object System.Collections.ArrayList
[void]$report.Add("# $($pack.iso.file)")
[void]$report.Add('')
[void]$report.Add("Automated build of $($baseline.selected.name) ($($imageInfo.Version)).")
[void]$report.Add('')
[void]$report.Add('## Source')
[void]$report.Add('')
[void]$report.Add('| field | value |')
[void]$report.Add('| --- | --- |')
[void]$report.Add("| resolver | $($source.resolver.name) |")
[void]$report.Add("| download URL | ``$(Get-UrlWithoutQuery -Url $source.downloadUrl)`` |")
[void]$report.Add("| ISO sha256 | ``$($source.file.sha256)`` |")
[void]$report.Add("| edition | $($baseline.selected.name) |")
[void]$report.Add("| preset | ``$($service.preset.file)`` |")
[void]$report.Add("| preset sha256 | ``$($service.preset.sha256)`` |")
[void]$report.Add('')
[void]$report.Add('## Result')
[void]$report.Add('')
[void]$report.Add('| field | value |')
[void]$report.Add('| --- | --- |')
[void]$report.Add("| ISO sha256 | ``$($pack.iso.sha256)`` |")
[void]$report.Add("| ISO size | $([math]::Round($pack.iso.sizeBytes / 1GB, 2)) GiB |")
if ($hasPhysical) {
    [void]$report.Add("| physical ISO | ``$($pack.physical.file)`` |")
    [void]$report.Add("| physical ISO sha256 | ``$($pack.physical.sha256)`` |")
}
[void]$report.Add("| install.wim before | $([math]::Round($baselineBytes / 1MB, 1)) MB |")
[void]$report.Add("| install.wim after | $([math]::Round($finalWimBytes / 1MB, 1)) MB ($deltaMb MB removed) |")
[void]$report.Add("| pruned from media | $(@($service.pruned | Where-Object { $_.status -eq 'removed' }).Count) path(s) |")
[void]$report.Add("| appx removed | $($appxRemoved.Count) |")
if ($appxFailed.Count -gt 0) {
    [void]$report.Add("| appx removal failed | $($appxFailed.Count) |")
}
[void]$report.Add("| capabilities removed | $($capRemoved.Count) |")
[void]$report.Add("| language packs installed | $(@($languageRecords | Where-Object { $_.status -eq 'installed' }).Count) |")
[void]$report.Add("| registry values set | $($regSet.Count) |")
[void]$report.Add("| boot optimization | $($service.optimizeBoot) |")
if ($regUnverified.Count -gt 0) {
    [void]$report.Add("| registry values unverified | $($regUnverified.Count) |")
}
[void]$report.Add("| verification | $(if ($failures.Count -eq 0) { 'passed' } else { "FAILED ($($failures.Count))" }) |")
[void]$report.Add('')
[void]$report.Add('## Appx packages removed')
[void]$report.Add('')
foreach ($entry in ($appxRemoved | Sort-Object detail -Unique)) {
    [void]$report.Add("- ``$($entry.detail)``")
}
[void]$report.Add('')
[void]$report.Add('## Rules that matched nothing')
[void]$report.Add('')
[void]$report.Add('Declared in the preset but absent from this image. Kept so one preset covers several releases;')
[void]$report.Add('anything unexpected here is a signal that the image layout changed.')
[void]$report.Add('')
foreach ($entry in @($appxNoMatch) + @($featureNoMatch) + @($capNoMatch)) {
    [void]$report.Add("- $($entry.rule) ($($entry.detail))")
}
[void]$report.Add('')
[void]$report.Add('## Rules skipped by the preset')
[void]$report.Add('')
foreach ($entry in $appxSkipped) {
    [void]$report.Add("- $($entry.rule) — $($entry.detail)")
}
if ($appxFailed.Count -gt 0) {
    [void]$report.Add('')
    [void]$report.Add('## Removals DISM refused')
    [void]$report.Add('')
    [void]$report.Add('The preset asked for these and the image still carries them:')
    [void]$report.Add('')
    foreach ($entry in $appxFailed) {
        [void]$report.Add("- $($entry.rule) — $($entry.detail)")
    }
}
[void]$report.Add('')
[void]$report.Add('## Registry values')
[void]$report.Add('')
foreach ($entry in $regSet) {
    [void]$report.Add("- ``$($entry.rule)`` = $($entry.detail)")
}
if ($regFailed.Count -gt 0) {
    [void]$report.Add('')
    [void]$report.Add('Failed:')
    foreach ($entry in $regFailed) { [void]$report.Add("- ``$($entry.rule)``") }
}
if ($regUnverified.Count -gt 0) {
    [void]$report.Add('')
    [void]$report.Add('Unverified (written, but the readback did not match):')
    foreach ($entry in $regUnverified) { [void]$report.Add("- ``$($entry.rule)`` — $($entry.detail)") }
}

# The structured half of the preset's comments. A rule only appears here when it declares a cost,
# so the table is exactly the list of changes a reader should be able to justify afterwards.
$statedCost = @($service.registry | Where-Object { $_.PSObject.Properties['cost'] -and $_.cost })
if ($statedCost.Count -gt 0) {
    [void]$report.Add('')
    [void]$report.Add('## Changes with a stated cost')
    [void]$report.Add('')
    [void]$report.Add('| rule | status | gained | lost |')
    [void]$report.Add('| --- | --- | --- | --- |')
    foreach ($entry in $statedCost) {
        $gain = if ($entry.PSObject.Properties['gain'] -and $entry.gain) { $entry.gain } else { '' }
        [void]$report.Add("| ``$($entry.rule)`` | $($entry.status) | $gain | $($entry.cost) |")
    }
}

[void]$report.Add('')
[void]$report.Add('## Verification')
[void]$report.Add('')
foreach ($check in $checks) {
    [void]$report.Add("- $(if ($check.passed) { 'PASS' } else { 'FAIL' }) $($check.name) $($check.detail)")
}
$report | Set-Content -LiteralPath (Join-Path $reportDir 'report.md') -Encoding utf8

Write-Step "Report written to $reportDir\report.md"
Write-Detail "ISO: $($pack.iso.file) ($([math]::Round($pack.iso.sizeBytes / 1GB, 2)) GiB)"
Write-Detail "sha256: $($pack.iso.sha256)"

if ($failures.Count -gt 0) {
    throw "verification failed: $($failures -join '; ')"
}

Write-Step 'Verification passed'

# Failures above throw, so reaching this point means everything checked out; exit explicitly so
# the wrapper cannot report a tolerated DISM query exit code as the step status.
exit 0
