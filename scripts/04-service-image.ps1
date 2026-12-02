#Requires -Version 5.1
<#
.SYNOPSIS
    Services the offline image according to a declarative preset.
.DESCRIPTION
    Everything that changes the operating system happens in one mount session: provisioned
    Appx packages, optional features, capabilities, offline registry hives and the provisioning
    payload. Mounting costs minutes per pass, so splitting these into separate scripts would
    only add wall-clock time.

    Presets describe intent, not literal package names where that is fragile: each rule is
    matched against what the image actually contains, and every rule is recorded as removed,
    skipped or no-match. A rule that silently matches nothing would defeat the point of a
    declarative list, so writes it to the report instead.

    Registry edits target the offline hive files, which means system state is configured before
    the machine ever boots. Online-only settings (firewall rules, service start states that are
    written by their own components) belong in provision.FirstBoot instead.
#>
[CmdletBinding()]
param(
    [string]$BuildRoot = 'C:\winbuild',
    [string]$PresetPath,
    [string]$RepoRoot,
    # Directory holding the .cab files extracted from the "Languages and Optional Features" ISO.
    # Empty means no language packs are installed, which is only acceptable when the preset asks
    # for none (see the languages section and 02b-fetch-fod.ps1).
    [string]$FodSource = '',
    [switch]$SkipLanguages,
    [switch]$ComponentCleanup
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'lib\Toggles.psm1') -Force
Import-Module Dism -ErrorAction Stop

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }
if (-not $PresetPath) { $PresetPath = Join-Path $RepoRoot 'presets\pro.yaml' }

$preset = Read-Preset -Path $PresetPath
# Resolved once: the result is consulted for every rule below, and building it also validates the
# preset's switch names, so a typo fails here instead of silently doing nothing.
$toggles = New-ToggleResolution -Preset $preset
$imageConfig = if (Test-Key -Object $preset -Key 'image') { $preset['image'] } else { $null }
$wimPath = Join-Path $BuildRoot 'media\sources\install.wim'
$mountDir = Join-Path $BuildRoot 'mount'
$reportDir = Join-Path $BuildRoot 'report'
$stagingDir = Join-Path $BuildRoot 'provision-staging'
$cacheDir = Join-Path $BuildRoot 'cache'

Assert-Path -Path $wimPath -Label 'install.wim'
New-Directory -Path $reportDir
if (Test-Path -LiteralPath $mountDir) { Remove-Item -LiteralPath $mountDir -Recurse -Force }
New-Directory -Path $mountDir

$appxResults = New-Object System.Collections.ArrayList
$featureResults = New-Object System.Collections.ArrayList
$capabilityResults = New-Object System.Collections.ArrayList
$languageResults = New-Object System.Collections.ArrayList
$registryResults = New-Object System.Collections.ArrayList
$payloadResults = New-Object System.Collections.ArrayList
$pruneResults = New-Object System.Collections.ArrayList

# Assigned inside the mount session; initialised here so the report assembly can read it even if
# servicing fails before that point (strict mode rejects an unassigned read).
$bootOptimize = 'not-run'

# A 2x2 solid-black PNG (68 bytes). Windows fills the screen with it when WallpaperStyle is 10,
# so the desktop is black even before the shell ever draws a favourite colour. Shipping an asset
# is deliberate: with no WallPaper file, Windows 11 lets the Spotlight collection write its own
# rotating image into the user profile, which is exactly what the build is trying to prevent.
$solidBlackPng = 'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAC0lEQVR42mNgQAYAAA4AATo1BFYAAAAASUVORK5CYII='

function Add-Result {
    param($List, [string]$Rule, [string]$Status, [string]$Detail = '', [hashtable]$Metadata)
    # rule/status/detail are what every consumer reads. Anything else a rule declares about itself
    # (risk, gain, cost) rides along so report/service.json and the release manifest can state the
    # tradeoff next to the change instead of it living only in a preset comment.
    $record = [ordered]@{ rule = $Rule; status = $Status; detail = $Detail }
    if ($Metadata) {
        foreach ($key in $Metadata.Keys) { $record[$key] = $Metadata[$key] }
    }
    [void]$List.Add([pscustomobject]$record)
}

function Get-Section {
    param($Preset, [string]$Name)
    $result = @()
    if ((Test-Key -Object $Preset -Key $Name) -and $null -ne $Preset[$Name]) {
        $result = @($Preset[$Name])
    }
    # Leading comma keeps a missing section an empty array instead of $null, so callers can
    # rely on .Count without wrapping every call site.
    return ,$result
}

<#
    reg.exe reports success when the write was accepted, not when the value landed where the preset
    intended. The readback helpers live in Common.psm1 so 04 (write-time readback) and 07 (final
    image re-check) share one implementation.
#>

function Get-PathBytes {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [int64]0 }
    $measured = Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue |
        Measure-Object -Property Length -Sum
    # Measure-Object only carries .Sum when at least one object had the property. An empty
    # directory yields an object without it, and under StrictMode that read is a terminating
    # error - the same trap that broke the Fido call.
    if (-not $measured) { return [int64]0 }
    if (-not (@($measured.PSObject.Properties.Name) -contains 'Sum')) { return [int64]0 }
    if ($null -eq $measured.Sum) { return [int64]0 }
    return [int64]$measured.Sum
}

<#
    Files under Windows\Web keep the ACLs Microsoft shipped, which deny delete to everyone but
    TrustedInstaller. Remove-Item -Force clears the read-only attribute but not that ACE, so the
    third CI run died on Windows\Web\Wallpaper\Spotlight\img14.jpg after everything before it had
    succeeded. Taking ownership is the documented way past it; the caller decides whether a
    remaining path is fatal, because one stubborn wallpaper file should not discard a serviced WIM.
#>
function Remove-ImagePath {
    param([Parameter(Mandatory)][string]$Path)

    # A path that is already gone satisfies the postcondition. Falling through to the ownership
    # branch here would blame an ACL for a missing file.
    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ removed = $true; bytes = [int64]0; reset = $false }
    }

    $bytes = Get-PathBytes -Path $Path
    try {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
        return [pscustomobject]@{ removed = $true; bytes = $bytes; reset = $false }
    } catch {
        Write-Detail "delete denied, resetting ownership: $($_.Exception.Message)"
    }

    Invoke-Native -FilePath 'takeown.exe' -ArgumentList @('/f', $Path, '/r', '/d', 'Y') -AllowFailure | Out-Null
    # No /reset here, even though it is the textbook way to drop an explicit deny ACE: replacing the
    # ACL of a WIM-backed object leaves the mounted image in a state DISM refuses to commit. Runs
    # 46276919026 and 46282582744 both died one second into "Committing image" with "The request is
    # not supported", while run 46266937954 - identical except for this line - committed the same
    # image in six minutes. Windows\Web only denies by omission, which the grant below fixes.
    # SID instead of the group name: 'Administrators' is localized on non-English images.
    Invoke-Native -FilePath 'icacls.exe' -ArgumentList @($Path, '/grant', '*S-1-5-32-544:F', '/t', '/c', '/q') -AllowFailure | Out-Null

    # The ownership reset makes previously unreadable files countable, so measure again.
    $bytes = Get-PathBytes -Path $Path
    try {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
        return [pscustomobject]@{ removed = $true; bytes = $bytes; reset = $true }
    } catch {
        Write-Note "still cannot delete after ownership reset: $($_.Exception.Message)"
        # The effective ACL is the only way to tell a deny ACE apart from a file another process
        # holds open, and it costs one line to record while the failure is still reproducible.
        $acl = Invoke-Native -FilePath 'icacls.exe' -ArgumentList @($Path) -AllowFailure
        foreach ($line in @($acl.Output)) { if ($line) { Write-Note "  acl: $line" } }
        return [pscustomobject]@{ removed = $false; bytes = 0; reset = $true }
    }
}

# Used by the no-match budget long before the summary prints, so it has to be defined here:
# a function definition only takes effect once the script has executed it.
function Get-Count {
    param($List, [string]$Status)
    @($List | Where-Object { $_.status -eq $Status }).Count
}

Write-Step "Preset: $PresetPath"

# ---- payload staging ---------------------------------------------------------------
# Downloads and hash checks happen before the image is mounted: a failed download should not
# leave a serviced image half-applied behind a mount session that has to be discarded.
Write-Step 'Staging provisioning payload'
if (Test-Path -LiteralPath $stagingDir) { Remove-Item -LiteralPath $stagingDir -Recurse -Force }
New-Directory -Path $stagingDir
Copy-Item -Path (Join-Path $RepoRoot 'provision\*.ps1') -Destination $stagingDir -Force

$provision = if (Test-Key -Object $preset -Key 'provision') { $preset['provision'] } else { $null }
# Read here, not inside the mount session: provision.json is assembled before the image is mounted
# and carries the language list for the first-boot step.
$languageConfig = if (Test-Key -Object $preset -Key 'languages') { $preset['languages'] } else { $null }
$payloadFiles = New-Object System.Collections.ArrayList
$offlineEntries = New-Object System.Collections.ArrayList
$wallpaperRecord = $null

# ---- desktop wallpaper --------------------------------------------------------------
# Generated, not downloaded: a solid colour has no upstream to pin, and the bytes are this
# repository's intent. It lands in the payload so the in-image path is exactly the WallPaper
# value the preset declares.
$wallpaperSetting = if ($imageConfig -and (Test-Key -Object $imageConfig -Key 'wallpaper')) { [string]$imageConfig['wallpaper'] } else { '' }
if ($wallpaperSetting) {
    $wallpaperFile = Join-Path (Join-Path $stagingDir 'payload') $wallpaperSetting
    New-Directory -Path (Split-Path -Parent $wallpaperFile)
    [System.IO.File]::WriteAllBytes($wallpaperFile, [Convert]::FromBase64String($solidBlackPng))
    $wallpaperSha = Get-Sha256 -Path $wallpaperFile
    $wallpaperBytes = (Get-Item -LiteralPath $wallpaperFile).Length
    $wallpaperPath = "C:\Windows\Setup\Provision\payload\$wallpaperSetting"
    $wallpaperRecord = [pscustomobject]@{ file = $wallpaperSetting; path = $wallpaperPath; sha256 = $wallpaperSha; sizeBytes = $wallpaperBytes }
    [void]$payloadFiles.Add([pscustomobject]@{
        name = 'wallpaper'; file = $wallpaperSetting; path = $wallpaperPath
        sha256 = $wallpaperSha; sizeBytes = $wallpaperBytes
        origin = [pscustomobject]@{ kind = 'generated' }
    })
    Write-Detail "wallpaper generated: $wallpaperSetting ($wallpaperBytes bytes, sha256=$wallpaperSha)"
} else {
    Write-Detail 'no image.wallpaper in preset, desktop falls back to the background colour'
}

$offlineRules = @()
if ($provision -and (Test-Key -Object $provision -Key 'offline')) { $offlineRules = @($provision['offline']) }

foreach ($rule in $offlineRules) {
    if (-not $rule) { continue }
    if (-not (Test-Key -Object $rule -Key 'name')) {
        throw "offline entry without a name: $($rule | ConvertTo-Json -Compress)"
    }
    $name = [string]$rule['name']
    if (-not (Test-ToggleEnabled -Resolution $toggles -Section 'offline' -Item $rule)) {
        Add-Result $payloadResults $name 'skipped' "switched off by $(Get-ToggleDecision -Resolution $toggles -Section 'offline' -Item $rule)"
        Write-Detail "skipped (switch off): $name"
        continue
    }
    $pinnedSha = if (Test-Key -Object $rule -Key 'sha256') { [string]$rule['sha256'] } else { '' }
    $stagedDir = Join-Path $stagingDir 'payload'

    if (Test-Key -Object $rule -Key 'url') {
        $url = [string]$rule['url']
        $fileName = if (Test-Key -Object $rule -Key 'file') { [string]$rule['file'] } else { Split-Path -Leaf ([System.Uri]$url).AbsolutePath }
        if (-not $fileName) { throw "cannot derive a file name for '$name', set 'file' explicitly" }
        $staged = Join-Path $stagedDir $fileName
        $download = Get-VerifiedDownload -Url $url -Path $staged -Sha256 $pinnedSha
        $sha256 = $download.sha256
        $sizeBytes = $download.sizeBytes
        $origin = [pscustomobject]@{ kind = 'download'; url = $url; pinned = $download.pinned }
        if (-not $download.pinned) {
            Write-Note "payload '$name' comes from a rolling link, hash recorded at build time: $sha256"
        }
    } else {
        if (-not (Test-Key -Object $rule -Key 'path')) { throw "offline entry '$name' needs either 'url' or 'path'" }
        $relativePath = [string]$rule['path']
        $sourcePath = Join-Path $RepoRoot $relativePath
        Assert-Path -Path $sourcePath -Label "committed payload for $name"
        $fileName = Split-Path -Leaf $sourcePath
        $staged = Join-Path $stagedDir $fileName
        New-Directory -Path $stagedDir
        Copy-Item -LiteralPath $sourcePath -Destination $staged -Force
        $sha256 = Get-Sha256 -Path $staged
        if ($pinnedSha -and $sha256 -ne $pinnedSha.ToLowerInvariant()) {
            throw "hash mismatch for committed payload '$name': expected $($pinnedSha.ToLowerInvariant()), got $sha256"
        }
        $sizeBytes = (Get-Item -LiteralPath $staged).Length
        $origin = [pscustomobject]@{ kind = 'repo'; path = $relativePath }
    }

    # An entry can name a single member of the archive ('extract') instead of shipping the whole
    # archive. RAMMap is the reason: 719 KB zip in, one 400 KB exe out.
    $runEntry = $true
    if (Test-Key -Object $rule -Key 'run') { $runEntry = [bool]$rule['run'] }
    $payloadPath = "C:\Windows\Setup\Provision\payload\$fileName"

    if (Test-Key -Object $rule -Key 'extract') {
        $memberName = [string]$rule['extract']
        $expandDir = Join-Path $cacheDir ('extract-' + ($name -replace '[^A-Za-z0-9]', ''))
        if (Test-Path -LiteralPath $expandDir) { Remove-Item -LiteralPath $expandDir -Recurse -Force }
        New-Directory -Path $cacheDir
        Expand-Archive -LiteralPath $staged -DestinationPath $expandDir -Force
        $member = Get-ChildItem -LiteralPath $expandDir -Recurse -File |
            Where-Object { $_.Name -eq $memberName } | Select-Object -First 1
        if (-not $member) { throw "archive '$fileName' does not contain '$memberName'" }
        $toolsDir = Join-Path $stagedDir 'tools'
        New-Directory -Path $toolsDir
        $extracted = Join-Path $toolsDir $member.Name
        Copy-Item -LiteralPath $member.FullName -Destination $extracted -Force
        Remove-Item -LiteralPath $staged -Force
        Write-Detail "extracted $memberName from $fileName"
        $fileName = $member.Name
        $sha256 = Get-Sha256 -Path $extracted
        $sizeBytes = (Get-Item -LiteralPath $extracted).Length
        $origin = [pscustomobject]@{ kind = 'download'; url = $url; pinned = $pinnedSha; member = $memberName }
        $payloadPath = "C:\Windows\Setup\Provision\payload\tools\$fileName"
    }

    [void]$offlineEntries.Add([pscustomobject]@{
        name      = $name
        path      = $payloadPath
        args      = @(if (Test-Key -Object $rule -Key 'args') { $rule['args'] } else { @() })
        run       = $runEntry
        sha256    = $sha256
        sizeBytes = $sizeBytes
        origin    = $origin
    })
    [void]$payloadFiles.Add([pscustomobject]@{
        name = $name; file = $fileName; path = $payloadPath; sha256 = $sha256; sizeBytes = $sizeBytes; origin = $origin
    })
    Add-Result $payloadResults $fileName 'staged' "sha256=$sha256 run=$runEntry"
    Write-Detail "staged: $fileName ($([math]::Round($sizeBytes / 1MB, 1)) MB) run=$runEntry"
}

# ---- edge removal payload ------------------------------------------------------------
# The removal itself is a first-boot action: it drives Edge's own setup.exe, which only exists on
# a running system. The script it drives is downloaded and hash-checked here so a release cannot
# change the bytes between build time and first logon.
$edgeConfig = if ($provision -and (Test-Key -Object $provision -Key 'edge')) { $provision['edge'] } else { $null }
$edgeRecord = $null
if ($edgeConfig -and (Test-Key -Object $edgeConfig -Key 'remove') -and [bool]$edgeConfig['remove']) {
    $edgeUrl = [string]$edgeConfig['url']
    if (-not $edgeUrl) { throw 'edge section has remove=true but no url for the removal script' }
    $edgeFile = if (Test-Key -Object $edgeConfig -Key 'file') { [string]$edgeConfig['file'] } else { Split-Path -Leaf ([System.Uri]$edgeUrl).AbsolutePath }
    $edgePinned = if (Test-Key -Object $edgeConfig -Key 'sha256') { [string]$edgeConfig['sha256'] } else { '' }
    $edgeStaged = Join-Path (Join-Path $stagingDir 'payload') $edgeFile
    $edgeDownload = Get-VerifiedDownload -Url $edgeUrl -Path $edgeStaged -Sha256 $edgePinned
    $edgePath = "C:\Windows\Setup\Provision\payload\$edgeFile"
    # `remove` is carried into provision.json because first boot gates on it. Leaving it out here
    # made the record look configured while first boot skipped the step: the image shipped with
    # Edge installed and nothing in the log said why.
    $edgeRecord = [pscustomobject]@{
        remove = $true
        script = $edgePath
        file   = $edgeFile
        sha256 = $edgeDownload.sha256
        origin = [pscustomobject]@{ kind = 'download'; url = $edgeUrl; pinned = $edgeDownload.pinned }
    }
    [void]$payloadFiles.Add([pscustomobject]@{
        name = 'edgeremover'; file = $edgeFile; path = $edgePath
        sha256 = $edgeDownload.sha256; sizeBytes = $edgeDownload.sizeBytes
        origin = $edgeRecord.origin
    })
    Add-Result $payloadResults $edgeFile 'staged' "sha256=$($edgeDownload.sha256) run=false"
    Write-Detail "staged: $edgeFile ($([math]::Round($edgeDownload.sizeBytes / 1KB, 1)) KB) for first-boot Edge removal"
}

# ---- fonts ---------------------------------------------------------------------------
# Fonts ship as individual TTF files, not as the release archive: the archive is 21 MB for a
# handful of usable weights, and shipping it would only be unpacked again at first logon.
New-Directory -Path $cacheDir
$fontRecords = New-Object System.Collections.ArrayList
$fontRules = @()
if ($provision -and (Test-Key -Object $provision -Key 'fonts')) { $fontRules = @($provision['fonts']) }

foreach ($rule in $fontRules) {
    if (-not $rule) { continue }
    if (-not (Test-Key -Object $rule -Key 'name') -or -not (Test-Key -Object $rule -Key 'face')) {
        throw "font entry needs both name and face: $($rule | ConvertTo-Json -Compress)"
    }
    $fontName = [string]$rule['name']
    $face = [string]$rule['face']
    $url = if (Test-Key -Object $rule -Key 'url') { [string]$rule['url'] } else { '' }
    if (-not $url) { throw "font '$fontName' needs a url to fetch the archive" }
    $pinnedSha = if (Test-Key -Object $rule -Key 'sha256') { [string]$rule['sha256'] } else { '' }
    $weights = @(if (Test-Key -Object $rule -Key 'weights') { $rule['weights'] } else { @('Regular', 'Bold') })

    $archiveName = Split-Path -Leaf ([System.Uri]$url).AbsolutePath
    $archive = Get-VerifiedDownload -Url $url -Path (Join-Path $cacheDir $archiveName) -Sha256 $pinnedSha

    $expanded = Join-Path $cacheDir ('extract-' + ($fontName -replace '[^A-Za-z0-9]', ''))
    if (Test-Path -LiteralPath $expanded) { Remove-Item -LiteralPath $expanded -Recurse -Force }
    Expand-Archive -LiteralPath $archive.path -DestinationPath $expanded -Force

    $fontDir = Join-Path (Join-Path $stagingDir 'payload') 'fonts'
    New-Directory -Path $fontDir
    $copied = New-Object System.Collections.ArrayList

    foreach ($weight in $weights) {
        $pattern = '-' + [regex]::Escape([string]$weight) + '$'
        $matched = @(Get-ChildItem -LiteralPath $expanded -Recurse -File -Filter '*.ttf' |
            Where-Object { $_.BaseName -match $pattern })
        if ($matched.Count -eq 0) {
            Add-Result $payloadResults "$fontName/$weight" 'no-match' 'no ttf with that weight in the archive'
            Write-Note "no-match (font weight): $fontName / $weight"
            continue
        }
        foreach ($font in $matched) {
            Copy-Item -LiteralPath $font.FullName -Destination $fontDir -Force
            [void]$copied.Add($font.Name)
            Add-Result $payloadResults $font.Name 'staged' "sha256=$(Get-Sha256 -Path $font.FullName)"
            Write-Detail "staged font: $($font.Name) ($([math]::Round($font.Length / 1MB, 1)) MB)"
        }
    }

    if ($copied.Count -eq 0) { throw "font '$fontName': none of the requested weights matched" }

    # The archive carries an OFL licence; ship it next to the fonts rather than dropping it.
    $licence = @(Get-ChildItem -LiteralPath $expanded -Recurse -File -Filter 'LICENSE*' | Select-Object -First 1)
    if ($licence.Count -gt 0) {
        Copy-Item -LiteralPath $licence[0].FullName -Destination (Join-Path $fontDir ('LICENSE-' + ($fontName -replace '[^A-Za-z0-9]', '') + '.txt')) -Force
    }

    [void]$fontRecords.Add([pscustomobject]@{
        name   = $fontName
        face   = $face
        files  = @($copied)
        origin = [pscustomobject]@{ kind = 'download'; url = $url; pinned = $archive.pinned }
    })
    Write-Detail "font ready: $fontName ($($copied.Count) files, face '$face')"
}

# Only the user-hive rules are repeated at first logon. The offline pass writes them into the
# new-user profile template, but the theme Windows applies on the first logon overwrites several of
# them (AppsUseLightTheme, SystemUsesLightTheme, WallPaper), so first boot re-applies the same rules
# to the live HKCU. Machine hives need no second pass: nothing rewrites them while the machine boots
# into the desktop.
#
# Collected with foreach rather than a pipeline: Get-Section returns the whole section as one object
# (the leading comma in its return), so `Get-Section ... | Where-Object` hands the filter the array
# itself and $_['hive'] indexes it with a string. That threw "Cannot convert value "hive" to type
# System.Int32" the first time this ran in CI.
$userRegistryRules = New-Object System.Collections.ArrayList
foreach ($rule in (Get-Section $preset 'registry')) {
    if ($null -eq $rule) { continue }
    if (([string]$rule['hive']).ToLowerInvariant() -ne 'user') { continue }
    if (-not (Test-ToggleEnabled -Resolution $toggles -Section 'registry' -Item $rule)) { continue }
    [void]$userRegistryRules.Add($rule)
}

# Appx rules flagged `firstBoot` are stripped from the image and checked again at first logon.
# Removing a provisioned package does not stop Windows Update from delivering a newer build of it
# during the first boot: DevHome and the CrossDevice backend came back as 0.2100/1.26102 on the
# 2026-12-01 image. Only the rules that actually came back carry the flag, so the first-boot pass
# stays short. The entry is one text pattern (id has no wildcard, match does), which is what
# provision/Remove-ReinstalledApps.ps1 applies with -like.
$firstBootApps = New-Object System.Collections.ArrayList
foreach ($rule in (Get-Section $preset 'appx')) {
    if ($null -eq $rule) { continue }
    if (-not (Test-Key -Object $rule -Key 'firstBoot')) { continue }
    if (-not [bool]$rule['firstBoot']) { continue }
    if (-not (Test-ToggleEnabled -Resolution $toggles -Section 'appx' -Item $rule)) { continue }
    $pattern = if (Test-Key -Object $rule -Key 'id') { [string]$rule['id'] } else { [string]$rule['match'] }
    [void]$firstBootApps.Add([pscustomobject]@{
        match  = $pattern
        reason = if (Test-Key -Object $rule -Key 'reason') { [string]$rule['reason'] } else { '' }
    })
}

$provisionConfig = [pscustomobject]@{
    # Everything below is filtered through the resolved switches, so provision.json describes what
    # this build actually intends to do rather than what the preset text happens to contain.
    winget   = @(if ($provision -and (Test-Key -Object $provision -Key 'winget')) {
            @($provision['winget'] | Where-Object { Test-ToggleEnabled -Resolution $toggles -Section 'winget' -Item $_ })
        } else { @() })
    offline  = @($offlineEntries)
    registry = @($userRegistryRules)
    languages = if ($languageConfig) { $languageConfig } else { $null }
    shell    = if ($provision -and (Test-Key -Object $provision -Key 'shell')) { $provision['shell'] } else { $null }
    features = @(if ($provision -and (Test-Key -Object $provision -Key 'features')) { $provision['features'] } else { @() })
    firewall = @(if ($provision -and (Test-Key -Object $provision -Key 'firewall')) { $provision['firewall'] } else { @() })
    sudo     = if ($provision -and (Test-Key -Object $provision -Key 'sudo')) { $provision['sudo'] } else { $null }
    fonts    = @($fontRecords)
    powerToys = if ($provision -and (Test-Key -Object $provision -Key 'powertoys')) { $provision['powertoys'] } else { $null }
    memory   = if ($provision -and (Test-Key -Object $provision -Key 'memory')) { $provision['memory'] } else { $null }
    network  = if ($provision -and (Test-Key -Object $provision -Key 'network')) { $provision['network'] } else { $null }
    edge     = $edgeRecord
    onedrive = if ($provision -and (Test-Key -Object $provision -Key 'onedrive')) { $provision['onedrive'] } else { $null }
    commands = @(if ($provision -and (Test-Key -Object $provision -Key 'commands')) {
            @($provision['commands'] | Where-Object { Test-ToggleEnabled -Resolution $toggles -Section 'commands' -Item $_ })
        } else { @() })
    tasks    = @(if ($provision -and (Test-Key -Object $provision -Key 'tasks')) {
            @($provision['tasks'] | Where-Object { Test-ToggleEnabled -Resolution $toggles -Section 'tasks' -Item $_ })
        } else { @() })
    # FirstBoot runs this after the appx pass: Windows Update has to stay reachable until the
    # language packs and the re-registered packages are done. The switch is resolved here, so a
    # profile that turns it off (stock-like) produces a provision.json with no entry at all.
    windowsUpdate = if ($provision -and (Test-Key -Object $provision -Key 'windowsUpdate')) {
        $windowsUpdateRule = $provision['windowsUpdate']
        if (Test-ToggleEnabled -Resolution $toggles -Section 'windowsUpdate' -Item $windowsUpdateRule) {
            [pscustomobject]@{
                disableAtEnd = $true
                reason       = if (Test-Key -Object $windowsUpdateRule -Key 'reason') { [string]$windowsUpdateRule['reason'] } else { '' }
            }
        } else { $null }
    } else { $null }
    firstBootApps = @($firstBootApps)
}
Write-JsonFile -Path (Join-Path $stagingDir 'provision.json') -InputObject $provisionConfig
Write-Detail "provision.json: winget=$($provisionConfig.winget.Count) offline=$($offlineEntries.Count) fonts=$($fontRecords.Count) features=$($provisionConfig.features.Count) commands=$($provisionConfig.commands.Count) tasks=$($provisionConfig.tasks.Count) firstBootApps=$($firstBootApps.Count)"

Write-Step "Mounting $wimPath"
$mounted = $false
try {
    Mount-WindowsImage -ImagePath $wimPath -Index 1 -Path $mountDir | Out-Null
    $mounted = $true

    # ---- provisioned Appx packages -------------------------------------------------
    Write-Step 'Provisioned Appx packages'
    $provisioned = @(Get-AppxProvisionedPackage -Path $mountDir)
    Write-Detail "packages present in image: $($provisioned.Count)"

    foreach ($rule in (Get-Section $preset 'appx')) {
        $byId = Test-Key -Object $rule -Key 'id'
        if (-not $byId -and -not (Test-Key -Object $rule -Key 'match')) {
            throw "Appx rule needs either 'id' or 'match': $($rule | ConvertTo-Json -Compress)"
        }
        $selector = if ($byId) { [string]$rule['id'] } else { [string]$rule['match'] }
        $reason = if (Test-Key -Object $rule -Key 'reason') { [string]$rule['reason'] } else { '' }

        if (-not (Test-ToggleEnabled -Resolution $toggles -Section 'appx' -Item $rule)) {
            $decidedBy = Get-ToggleDecision -Resolution $toggles -Section 'appx' -Item $rule
            $detail = if ($reason) { "$reason; switched off by $decidedBy" } else { "switched off by $decidedBy" }
            Add-Result $appxResults $selector 'skipped' $detail
            Write-Detail "skipped (switch off via $decidedBy): $selector"
            continue
        }

        $hits = @($provisioned | Where-Object {
            if ($byId) { $_.DisplayName -eq $selector } else { $_.DisplayName -like $selector }
        })
        if ($hits.Count -eq 0) {
            Add-Result $appxResults $selector 'no-match' 'no provisioned package matched'
            Write-Note "no-match: $selector"
            continue
        }
        foreach ($package in $hits) {
            # DISM's Appx provider refuses some packages by policy (0x80073CFA, "this app is part
            # of Windows" / "policy prevents the removal of this package"), offline and online
            # alike: Microsoft.SecHealthUI is the one this preset hit. Throwing here discards the
            # whole mounted image ten minutes of removals in, so record the refusal and keep
            # going - the report then names every package that refuses in one pass, and
            # 07-verify turns any 'failed' appx record into a build failure.
            try {
                Remove-AppxProvisionedPackage -Path $mountDir -PackageName $package.PackageName -ErrorAction Stop | Out-Null
                Add-Result $appxResults $selector 'removed' $package.PackageName
                Write-Detail "removed: $($package.PackageName)"
            } catch {
                Add-Result $appxResults $selector 'failed' "$($package.PackageName): $($_.Exception.Message)"
                Write-Note "failed: $($package.PackageName) - $($_.Exception.Message)"
            }
        }
    }

    # ---- optional features ---------------------------------------------------------
    Write-Step 'Optional features'
    foreach ($rule in (Get-Section $preset 'features')) {
        $name = [string]$rule['name']
        if (-not (Test-ToggleEnabled -Resolution $toggles -Section 'features' -Item $rule)) {
            Add-Result $featureResults $name 'skipped' "switched off by $(Get-ToggleDecision -Resolution $toggles -Section 'features' -Item $rule)"
            Write-Detail "skipped (switch off): $name"
            continue
        }
        $targetState = if (Test-Key -Object $rule -Key 'state') { [string]$rule['state'] } else { 'Disabled' }
        $feature = Get-WindowsOptionalFeature -Path $mountDir -FeatureName $name -ErrorAction SilentlyContinue
        if (-not $feature) {
            Add-Result $featureResults $name 'no-match' 'feature not present in image'
            Write-Note "no-match (feature): $name"
            continue
        }
        if ($feature.State -eq $targetState) {
            Add-Result $featureResults $name 'unchanged' "already $targetState"
            Write-Detail "unchanged: $name ($targetState)"
            continue
        }
        Disable-WindowsOptionalFeature -Path $mountDir -FeatureName $name -Remove -NoRestart | Out-Null
        Add-Result $featureResults $name 'disabled' "was $($feature.State)"
        Write-Detail "disabled: $name"
    }

    # ---- capabilities --------------------------------------------------------------
    Write-Step 'Capabilities'
    $capabilityRules = Get-Section $preset 'capabilities'
    if ($capabilityRules.Count -gt 0) {
        $capabilities = @(Get-WindowsCapability -Path $mountDir)
        foreach ($rule in $capabilityRules) {
            $pattern = [string]$rule['name']
            if (-not (Test-ToggleEnabled -Resolution $toggles -Section 'capabilities' -Item $rule)) {
                Add-Result $capabilityResults $pattern 'skipped' "switched off by $(Get-ToggleDecision -Resolution $toggles -Section 'capabilities' -Item $rule)"
                Write-Detail "skipped (switch off): $pattern"
                continue
            }
            $hits = @($capabilities | Where-Object { $_.Name -like "$pattern*" })
            if ($hits.Count -eq 0) {
                Add-Result $capabilityResults $pattern 'no-match' 'no capability matched'
                Write-Note "no-match (capability): $pattern"
                continue
            }
            foreach ($capability in $hits) {
                Remove-WindowsCapability -Path $mountDir -Name $capability.Name | Out-Null
                Add-Result $capabilityResults $pattern 'removed' $capability.Name
                Write-Detail "removed: $($capability.Name)"
            }
        }
    } else {
        Write-Detail 'no capability rules'
    }

    # ---- language packs ------------------------------------------------------------
    # Installed offline from the Languages and Optional Features ISO (02b-fetch-fod unpacks it).
    # This preset turns Windows Update off, so Add-WindowsCapability has nowhere to fetch from at
    # first logon; -LimitAccess makes DISM fail loudly instead of quietly reaching for WU, which is
    # also what keeps the build reproducible.
    #
    # Which capabilities a locale needs is discovered from the image plus the preset's patterns
    # rather than hard-coded per language: the font capabilities are named after the script
    # (Hans/Hant/Jpan/Kore/Cyrl), and a table of those names goes stale every release.
    Write-Step 'Languages'
    if ($languageConfig) {
        $defaultPatterns = @('Language.Basic*', 'Language.Handwriting*')
        if (Test-Key -Object $languageConfig -Key 'capabilities') {
            $defaultPatterns = @($languageConfig['capabilities'] | Where-Object { $_ })
        }
        $allCapabilities = @(Get-WindowsCapability -Path $mountDir)
        $capabilitySource = [string]$FodSource
        if ($capabilitySource -and -not (Test-Path -LiteralPath $capabilitySource)) {
            Write-Note "language source '$capabilitySource' does not exist, ignoring it"
            $capabilitySource = ''
        }
        if (-not $capabilitySource) {
            Write-Note 'no Features on Demand source: language packs cannot be installed into the image'
        }

        foreach ($entry in (Get-Section $languageConfig 'install')) {
            $locale = [string]$entry['locale']
            if (-not $locale) { throw 'languages.install entry without a locale' }

            if ((Test-Key -Object $entry -Key 'enabled') -and -not [bool]$entry['enabled']) {
                Add-Result $languageResults $locale 'skipped' 'switched off in preset'
                Write-Detail "skipped (switch off): $locale"
                continue
            }

            $patterns = if (Test-Key -Object $entry -Key 'capabilities') {
                @($entry['capabilities'] | Where-Object { $_ })
            } else { $defaultPatterns }

            $selected = New-Object System.Collections.ArrayList
            # 末尾必须有 *：能力名是 Language.Basic~~~zh-CN~0.0.1.0，只写到 "~" 的模式匹配不上，
            # 2026.11.29 的构建报告里六个 locale 全是 no-match 就是因为它。只有单段族名带 BCP-47
            # 语言段；字体能力是 Language.Fonts.Hans~~~und-HANS~0.0.1.0，名字里没有能填 locale 的
            # 位置，所以只按名字匹配，否则一个都选不到。
            foreach ($pattern in $patterns) {
                $scope = if ($pattern.TrimEnd('*') -match '^Language\.[A-Za-z]+$') { "*~~~$locale~*" } else { $pattern }
                foreach ($capability in @($allCapabilities | Where-Object { $_.Name -like $scope })) {
                    if ($capability.Name -like $pattern) { [void]$selected.Add($capability) }
                }
            }
            if ($selected.Count -eq 0) {
                Add-Result $languageResults $locale 'no-match' 'no capability for this locale in the image'
                Write-Note "no-match (language): $locale"
                continue
            }

            foreach ($capability in $selected) {
                $name = [string]$capability.Name
                if ($capability.State -eq 'Installed') {
                    Add-Result $languageResults $name 'unchanged' "$locale already installed"
                    Write-Detail "unchanged: $name"
                    continue
                }
                if ($SkipLanguages -or -not $capabilitySource) {
                    $why = if ($SkipLanguages) { 'language step skipped for this build' } else { 'no FoD source provided' }
                    Add-Result $languageResults $name 'skipped' $why
                    Write-Note "skipped (language): $name - $why"
                    continue
                }
                $run = Invoke-Native -FilePath 'dism.exe' -ArgumentList @(
                    '/English', "/Image:$mountDir", '/Add-Capability',
                    "/CapabilityName:$name", "/Source:$capabilitySource", '/LimitAccess'
                ) -AllowFailure
                # Read back rather than trusting the exit code: an Add-Capability that returns 0 but
                # leaves the capability absent has been seen with an incomplete cab set.
                $capabilityNow = Get-WindowsCapability -Path $mountDir -Name $name -ErrorAction SilentlyContinue
                $stateNow = if ($capabilityNow) { [string]$capabilityNow.State } else { 'absent' }
                if ($run.ExitCode -eq 0 -and $stateNow -eq 'Installed') {
                    Add-Result $languageResults $name 'installed' $locale
                    Write-Detail "installed: $name"
                } else {
                    Add-Result $languageResults $name 'failed' "exit $($run.ExitCode), state $stateNow"
                    Write-Note "failed (language): $name - exit $($run.ExitCode), state $stateNow"
                }
            }
        }
    } else {
        Write-Detail 'no languages section'
    }

    # ---- no-match budget -----------------------------------------------------------
    # Checked here, not with the summary: the summary needs the committed WIM for its size, but
    # the budget only needs the rule results. A preset that overruns it has to stop before the
    # 12-minute commit and recompress, or the build burns that time producing an image it then
    # throws away.
    #
    # The report's no-match column is the alarm for "the media layout changed", but the preset
    # keeps rules for other editions on purpose, so a raw non-zero count is noise. The budget is
    # per section: exceed it and the build stops here, where the reason is still in service.json.
    $noMatchBudget = if ($imageConfig -and (Test-Key -Object $imageConfig -Key 'noMatchBudget')) { $imageConfig['noMatchBudget'] } else { $null }
    if ($noMatchBudget) {
        $noMatchCounts = @{
            appx         = (Get-Count $appxResults 'no-match')
            features     = (Get-Count $featureResults 'no-match')
            capabilities = (Get-Count $capabilityResults 'no-match')
        }
        $overBudget = New-Object System.Collections.ArrayList
        foreach ($section in @('appx', 'features', 'capabilities')) {
            if (-not (Test-Key -Object $noMatchBudget -Key $section)) { continue }
            $limit = [int]$noMatchBudget[$section]
            if ($noMatchCounts[$section] -gt $limit) {
                [void]$overBudget.Add("$section=$($noMatchCounts[$section]) > $limit")
            }
        }
        if ($overBudget.Count -gt 0) {
            throw "no-match budget exceeded: $($overBudget -join ', '). The media layout changed; review report/service.json."
        }
        $budgetText = @($noMatchBudget.Keys | ForEach-Object { "$_<=$($noMatchBudget[$_])" }) -join ' '
        Write-Detail "no-match budget: $budgetText"
    }

    # ---- offline registry ----------------------------------------------------------
    Write-Step 'Offline registry'
    # `default` is System32\config\DEFAULT (HKEY_USERS\.DEFAULT, used by service accounts);
    # `user` is the new-user profile template. Per-user settings belong in `user`: writing them
    # to `default` succeeds and reads back clean, but no interactive user ever loads that hive.
    # Values are paths under the mounted volume, not under config\ - the profile template lives at
    # the root of the volume and reg.exe needs the full path to load it.
    $hiveFiles = @{
        software = 'Windows\System32\config\SOFTWARE'
        system   = 'Windows\System32\config\SYSTEM'
        default  = 'Windows\System32\config\DEFAULT'
        user     = 'Users\Default\NTUSER.DAT'
    }
    $registryRules = Get-Section $preset 'registry'
    if ($registryRules.Count -gt 0) {
        foreach ($group in ($registryRules | Group-Object { ([string]$_['hive']).ToLowerInvariant() })) {
            $hiveName = $group.Name
            if (-not $hiveFiles.ContainsKey($hiveName)) {
                throw "Unsupported hive '$hiveName' in preset, expected one of: $($hiveFiles.Keys -join ', ')"
            }
            $hiveKey = 'WCB_' + $hiveName.ToUpperInvariant()
            $hiveFile = Join-Path $mountDir $hiveFiles[$hiveName]
            Assert-Path -Path $hiveFile -Label "hive file ($hiveName)"

            Invoke-Native -FilePath 'reg.exe' -ArgumentList @('load', "HKLM\$hiveKey", $hiveFile) | Out-Null
            try {
                foreach ($entry in $group.Group) {
                    # Built before the switch check so a rule that is switched off still reports the
                    # cost it would have carried. A reader asking "why is this off" gets the answer
                    # from the same record either way. hive/key/name/type/value are carried so
                    # 07-verify can re-read the value from the final image without parsing the
                    # human-readable label back apart.
                    $metadata = @{}
                    foreach ($field in @('risk', 'gain', 'cost')) {
                        if (Test-Key -Object $entry -Key $field) { $metadata[$field] = [string]$entry[$field] }
                    }
                    $metadata['hive'] = $hiveName
                    $metadata['key'] = [string]$entry['key']
                    $metadata['type'] = [string]$entry['type']
                    $metadata['value'] = [string]$entry['value']
                    if (Test-Key -Object $entry -Key 'name') { $metadata['name'] = [string]$entry['name'] }
                    if (-not (Test-ToggleEnabled -Resolution $toggles -Section 'registry' -Item $entry)) {
                        $skippedLabel = "$hiveName\$([string]$entry['key'])" + $(if (Test-Key -Object $entry -Key 'name') { "\$($entry['name'])" } else { '' })
                        Add-Result $registryResults $skippedLabel 'skipped' "switched off by $(Get-ToggleDecision -Resolution $toggles -Section 'registry' -Item $entry)" -Metadata $metadata
                        Write-Detail "skipped (switch off): $skippedLabel"
                        continue
                    }
                    $key = [string]$entry['key']
                    $regType = Convert-RegType -Type ([string]$entry['type'])
                    $value = [string]$entry['value']
                    $arguments = @('add', "HKLM\$hiveKey\$key")
                    if (Test-Key -Object $entry -Key 'name') {
                        $arguments += @('/v', [string]$entry['name'])
                    } else {
                        $arguments += '/ve'
                    }
                    $arguments += @('/t', $regType, '/d', $value, '/f')
                    $run = Invoke-Native -FilePath 'reg.exe' -ArgumentList $arguments -AllowFailure
                    $label = "$hiveName\$key" + $(if (Test-Key -Object $entry -Key 'name') { "\$($entry['name'])" } else { '' })
                    if ($run.ExitCode -ne 0) {
                        Add-Result $registryResults $label 'failed' ($run.Output -join ' ') -Metadata $metadata
                        Write-Note "failed: $label"
                    } else {
                        # A zero exit code only means reg.exe accepted the write. Read the value
                        # back so a silently coerced or misplaced value cannot pass as applied.
                        $valueName = if (Test-Key -Object $entry -Key 'name') { [string]$entry['name'] } else { '' }
                        $readback = Get-RegistryReadback -KeyPath "HKLM\$hiveKey\$key" -ValueName $valueName
                        if (-not $readback) {
                            Add-Result $registryResults $label 'unverified' "written but not found on readback ($regType=$value)" -Metadata $metadata
                            Write-Note "unverified (missing on readback): $label"
                        } else {
                            $verdict = Compare-RegistryData -RegType $regType -Expected $value -Actual $readback.data
                            if ($readback.type -ne $regType) {
                                Add-Result $registryResults $label 'unverified' "type is $($readback.type), expected $regType" -Metadata $metadata
                                Write-Note "unverified (type mismatch): $label"
                            } elseif (-not $verdict.ok) {
                                Add-Result $registryResults $label 'unverified' $verdict.detail -Metadata $metadata
                                Write-Note "unverified (value mismatch): $label - $($verdict.detail)"
                            } else {
                                Add-Result $registryResults $label 'set' "$regType=$value" -Metadata $metadata
                                Write-Detail "set: $label = $value"
                            }
                        }
                    }
                }
            } finally {
                Invoke-Native -FilePath 'reg.exe' -ArgumentList @('unload', "HKLM\$hiveKey") -AllowFailure | Out-Null
            }
        }
    } else {
        Write-Detail 'no registry rules'
    }

    # ---- provisioning payload ------------------------------------------------------
    Write-Step 'Embedding provisioning payload'
    $payloadTarget = Join-Path $mountDir 'Windows\Setup\Provision'
    New-Directory -Path $payloadTarget
    Copy-Item -Path (Join-Path $stagingDir '*') -Destination $payloadTarget -Recurse -Force
    foreach ($file in (Get-ChildItem -LiteralPath $payloadTarget -Recurse -File)) {
        Add-Result $payloadResults $file.Name 'embedded' "sha256=$(Get-Sha256 -Path $file.FullName)"
        Write-Detail "embedded: $($file.Name) ($(Get-SizeMb -Path $file.FullName) MB)"
    }

    # ---- image pruning (wallpapers) ------------------------------------------------
    Write-Step 'Pruning media and optional payloads'
    $removePaths = @()
    if ($imageConfig -and (Test-Key -Object $imageConfig -Key 'removePaths')) { $removePaths = @($imageConfig['removePaths']) }
    $prunedBytes = 0
    foreach ($relative in $removePaths) {
        if (-not (Test-ToggleEnabled -Resolution $toggles -Section 'path' -Item $relative)) {
            Add-Result $pruneResults $relative 'skipped' "switched off by $(Get-ToggleDecision -Resolution $toggles -Section 'path' -Item $relative)"
            Write-Detail "skipped (switch off): $relative"
            continue
        }
        $target = Join-Path $mountDir $relative
        if (-not (Test-Path -LiteralPath $target)) {
            Add-Result $pruneResults $relative 'no-match' 'path not present in image'
            Write-Note "no-match (prune): $relative"
            continue
        }
        $outcome = Remove-ImagePath -Path $target
        if (-not $outcome.removed) {
            # Reported, not fatal: the mounted, serviced WIM is worth more than one wallpaper
            # directory, and 07-verify fails the build on this record anyway.
            Add-Result $pruneResults $relative 'failed' 'still present after ownership reset'
            continue
        }
        $prunedBytes += $outcome.bytes
        $sizeMb = [math]::Round($outcome.bytes / 1MB, 1)
        $note = if ($outcome.reset) { "$sizeMb MB, after ownership reset" } else { "$sizeMb MB" }
        Add-Result $pruneResults $relative 'removed' $note
        Write-Detail "removed: $relative ($note)"
    }
    Write-Detail "pruned total: $([math]::Round($prunedBytes / 1MB, 1)) MB"

    # WinRE is deliberately NOT pruned here. Setup's Downlevel phase extracts
    # \Windows\System32\Recovery\winre.wim from install.wim to build its SafeOS; with the file
    # gone that step fails with 0x80070003 and the whole install dies before the image is
    # applied. The preset disables WinRE at first boot instead (reagentc /disable).

    # ---- component cleanup ---------------------------------------------------------
    # ResetBase removes superseded components; the image is disposable, so the loss of
    # update-uninstall is an accepted trade.
    $resetBase = [bool]$ComponentCleanup
    if (-not $resetBase -and $imageConfig -and (Test-Key -Object $imageConfig -Key 'resetBase')) {
        $resetBase = [bool]$imageConfig['resetBase']
    }
    if ($resetBase) {
        Write-Step 'Component cleanup (/StartComponentCleanup /ResetBase)'
        $analysis = Invoke-Native -FilePath 'dism.exe' -ArgumentList @('/English', "/Image:$mountDir", '/Cleanup-Image', '/AnalyzeComponentStore') -AllowFailure
        $analysis.Output | Where-Object { $_ -match 'Reclaimable|Actual Size|Backups|Recommend' } | ForEach-Object { Write-Detail $_ }
        Invoke-Native -FilePath 'dism.exe' -ArgumentList @('/English', "/Image:$mountDir", '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase') | Out-Null
    } else {
        Write-Detail 'component cleanup skipped (resetBase disabled)'
    }

    # ---- boot optimization ---------------------------------------------------------
    # Documented as the last servicing action before the image is applied to a device; it
    # reduces the online configuration work the OS does on first boot. It is still an
    # optimization, so a refusal is recorded and the build continues: 0xd000003a ("an error
    # occurred closing a servicing component") has been observed directly after /ResetBase and
    # says "No operation was performed", which leaves the image intact. Throwing away a fully
    # serviced image over an optional step would cost more than running without it.
    if ($imageConfig -and (Test-Key -Object $imageConfig -Key 'optimizeBoot') -and [bool]$imageConfig['optimizeBoot']) {
        Write-Step 'Optimizing image for first boot (/Optimize-Image /Boot)'
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            $run = Invoke-Native -FilePath 'dism.exe' -ArgumentList @('/English', "/Image:$mountDir", '/Optimize-Image', '/Boot') -AllowFailure
            if ($run.ExitCode -eq 0) {
                $bootOptimize = 'applied'
                break
            }
            # DISM's own advice for this failure is to wait and try again.
            $bootOptimize = "failed: exit $($run.ExitCode)"
            Write-Note "boot optimization failed (attempt $attempt/2, exit $($run.ExitCode))"
            if ($attempt -lt 2) { Start-Sleep -Seconds 60 }
        }
        if ($bootOptimize -ne 'applied') {
            Write-Note "shipping without boot optimization: $bootOptimize"
        }
    } else {
        $bootOptimize = 'skipped'
    }

    Write-Step 'Committing image'
    # The commit writes a second copy of install.wim before the old one is replaced, so the free
    # space on the mount's volume is part of the postcondition. When it is short, dism.exe answers
    # 112 (ERROR_DISK_FULL) while the cmdlet reports "The request is not supported" - run
    # 46299037655 burned three builds on that difference, so the number is logged up front.
    $commitDrive = (Split-Path -Qualifier $mountDir).TrimEnd(':')
    $freeGb = $null
    try { $freeGb = [math]::Round((Get-Volume -DriveLetter $commitDrive).SizeRemaining / 1GB, 1) }
    catch { Write-Detail "could not read free space on ${commitDrive}: $($_.Exception.Message)" }
    if ($null -ne $freeGb) { Write-Detail "free space on ${commitDrive}: $freeGb GB before commit" }
    # "The request is not supported" arrives before DISM touches the WIM when the mount is already
    # gone, so record what DISM thinks is mounted. One line here separates a lost mount from a
    # refused commit the next time this fails.
    $mountedNow = @(Get-WindowsImage -Mounted -ErrorAction SilentlyContinue |
            Where-Object { $_.ImagePath -eq $wimPath })
    if ($mountedNow.Count -gt 0) {
        Write-Detail "mounted: $($mountedNow[0].ImagePath) at $($mountedNow[0].Path)"
    } else {
        Write-Note "no mounted image reports $wimPath; the mount was lost before the commit"
    }
    try {
        Dismount-WindowsImage -Path $mountDir -Save | Out-Null
    } catch {
        Write-Note "commit failed: $($_.Exception.Message)"
        # dism.log names the operation that was refused; the exit code and this message never do.
        # The tail goes into the report so it survives the runner.
        $dismLog = Join-Path $env:SystemRoot 'Logs\DISM\dism.log'
        if (Test-Path -LiteralPath $dismLog) {
            $tail = @(Get-Content -LiteralPath $dismLog -Tail 400 -ErrorAction SilentlyContinue)
            if ($tail.Count -gt 0) {
                $tail | Set-Content -LiteralPath (Join-Path $reportDir 'dism-commit.log') -ErrorAction SilentlyContinue
                foreach ($line in ($tail | Select-Object -Last 10)) { Write-Note "  dism: $line" }
            }
        }
        # Second entry point, same operation: the cmdlet and dism.exe do not fail identically.
        $retry = Invoke-Native -FilePath 'dism.exe' -ArgumentList @('/English', '/Unmount-Image', "/MountDir:$mountDir", '/Commit') -AllowFailure
        if ($retry.ExitCode -eq 0) {
            Write-Note 'commit succeeded through dism.exe after the cmdlet refused'
        } else {
            $hint = if ($retry.ExitCode -eq 112) { ' (112 = ERROR_DISK_FULL: the commit needs room for a second copy of install.wim)' } else { '' }
            Write-Note "commit retry failed: exit $($retry.ExitCode)$hint"
            throw
        }
    }
    $mounted = $false
} finally {
    if ($mounted) {
        Write-Note 'servicing failed, discarding mounted image'
        # Wrapped: the discard of a refused mount fails the same way, and letting it throw replaces
        # the commit error with its own (run 46276919026 reported only the discard's message).
        try { Dismount-WindowsImage -Path $mountDir -Discard -ErrorAction Stop | Out-Null }
        catch { Write-Note "discard failed: $($_.Exception.Message)" }
    }
    if (Test-Path -LiteralPath $mountDir) { Remove-Item -LiteralPath $mountDir -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---- recompress ---------------------------------------------------------------------
# Documented behaviour: servicing leaves resource files behind that only a fresh export drops.
# The cost is a full read/write of the image; the gain shows up in the ISO and every later clone.
if ($imageConfig -and (Test-Key -Object $imageConfig -Key 'recompress') -and [bool]$imageConfig['recompress']) {
    Write-Step 'Recompressing image to drop orphaned resources'
    $beforeBytes = (Get-Item -LiteralPath $wimPath).Length
    $optimized = Join-Path (Split-Path -Parent $wimPath) 'install.optimized.wim'
    if (Test-Path -LiteralPath $optimized) { Remove-Item -LiteralPath $optimized -Force }
    Export-WindowsImage -SourceImagePath $wimPath -SourceIndex 1 -DestinationImagePath $optimized -CompressionType Max -CheckIntegrity
    Remove-Item -LiteralPath $wimPath -Force
    Move-Item -LiteralPath $optimized -Destination $wimPath -Force
    $afterBytes = (Get-Item -LiteralPath $wimPath).Length
    $savedMb = [math]::Round(($beforeBytes - $afterBytes) / 1MB, 1)
    Write-Detail "recompressed: $([math]::Round($beforeBytes / 1MB, 1)) MB -> $([math]::Round($afterBytes / 1MB, 1)) MB (saved $savedMb MB)"
} else {
    Write-Detail 'recompression skipped (recompress disabled)'
}

# The full switch table is its own file: it is the list a reader needs in order to know which
# selector turns a given rule off, and at ~170 rows it would drown service.json.
$toggleReport = @(Get-ToggleReport -Resolution $toggles)
Write-JsonFile -Path (Join-Path $reportDir 'toggles.json') -InputObject ([pscustomobject]@{
    preset         = (Split-Path -Leaf $PresetPath)
    activeProfiles = @($toggles.active)
    steps          = @($toggles.steps)
    switches       = $toggleReport
    resolvedAt     = (Get-Date).ToUniversalTime().ToString('o')
})

Write-JsonFile -Path (Join-Path $reportDir 'service.json') -InputObject ([pscustomobject]@{
    preset       = [pscustomobject]@{ file = (Split-Path -Leaf $PresetPath); sha256 = Get-Sha256 -Path $PresetPath }
    appx         = @($appxResults)
    features     = @($featureResults)
    capabilities = @($capabilityResults)
    languages    = @($languageResults)
    registry     = @($registryResults)
    payload      = @($payloadResults)
    payloadFiles = @($payloadFiles)
    fonts        = @($fontRecords)
    pruned       = @($pruneResults)
    wallpaper    = $wallpaperRecord
    edge         = $edgeRecord
    toggles      = [pscustomobject]@{
        activeProfiles = @($toggles.active)
        enabled        = @($toggleReport | Where-Object { $_.enabled }).Count
        disabled       = @($toggleReport | Where-Object { -not $_.enabled }).Count
        reportedIn     = 'toggles.json'
    }
    image        = if ($imageConfig) { $imageConfig } else { $null }
    # The release gate: 07-verify refuses a WIM whose Version is not on this list. Empty means the
    # preset never declared a gate, which is recorded rather than guessed.
    # The outer @() is load-bearing: a branch that emits a one-element array has it unwrapped by
    # the pipeline, so `$x = if (...) { @('a') } else { @() }` yields the string 'a'. service.json
    # carried a bare string because of that, and 07-verify's .Count then threw under strict mode.
    supportedBuilds = @(if ($imageConfig -and (Test-Key -Object $imageConfig -Key 'supportedBuilds')) { $imageConfig['supportedBuilds'] } else { @() })
    optimizeBoot = $bootOptimize
    wim          = [pscustomobject]@{ sizeBytes = (Get-Item -LiteralPath $wimPath).Length; sha256 = Get-Sha256 -Path $wimPath }
    servicedAt   = (Get-Date).ToUniversalTime().ToString('o')
})

Write-Step 'Servicing summary'
Write-Detail "appx:       removed=$(Get-Count $appxResults 'removed') skipped=$(Get-Count $appxResults 'skipped') no-match=$(Get-Count $appxResults 'no-match') failed=$(Get-Count $appxResults 'failed')"
Write-Detail "features:   changed=$(Get-Count $featureResults 'disabled') skipped=$(Get-Count $featureResults 'skipped') no-match=$(Get-Count $featureResults 'no-match')"
Write-Detail "capability: removed=$(Get-Count $capabilityResults 'removed') no-match=$(Get-Count $capabilityResults 'no-match')"
Write-Detail "languages:  installed=$(Get-Count $languageResults 'installed') unchanged=$(Get-Count $languageResults 'unchanged') skipped=$(Get-Count $languageResults 'skipped') failed=$(Get-Count $languageResults 'failed')"
Write-Detail "registry:   set=$(Get-Count $registryResults 'set') skipped=$(Get-Count $registryResults 'skipped') unverified=$(Get-Count $registryResults 'unverified') failed=$(Get-Count $registryResults 'failed')"
Write-Detail "switches:   enabled=$(@($toggleReport | Where-Object { $_.enabled }).Count) disabled=$(@($toggleReport | Where-Object { -not $_.enabled }).Count) profiles=$($toggles.active -join ',')"
Write-Detail "boot opt:   $bootOptimize"
Write-Detail "wim size:   $(Get-SizeMb -Path $wimPath) MB"

$noMatch = (Get-Count $appxResults 'no-match') + (Get-Count $featureResults 'no-match') + (Get-Count $capabilityResults 'no-match')
if ($noMatch -gt 0) {
    Write-Note "$noMatch rule(s) matched nothing. That is expected for rules kept for other editions; review report/service.json before shipping."
}

# Every tolerated failure above (dism /AnalyzeComponentStore, dism /Optimize-Image, reg add,
# reg unload) leaves $LASTEXITCODE non-zero. GitHub's pwsh wrapper closes every step with
# `exit $LASTEXITCODE`, so without this line a fully serviced image was reported as a failed step:
# servicing finished at "wim size: 6366.7 MB" and the step still exited 1.
exit 0
