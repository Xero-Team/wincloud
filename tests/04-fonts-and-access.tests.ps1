# Local harness for the font staging rules and access/font preset sections.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force

$preset = Read-Preset -Path (Join-Path $repo 'presets/pro.yaml')
$provision = $preset['provision']

# ---- fonts --------------------------------------------------------------------------
$fontRules = @($provision['fonts'])
Write-Host "font entries: $($fontRules.Count)"
foreach ($rule in $fontRules) {
    $name = [string]$rule['name']
    $face = [string]$rule['face']
    $sha = [string]$rule['sha256']
    $weights = @($rule['weights'])
    Write-Host ("  {0} | face='{1}' | pinned={2} | weights={3}" -f $name, $face, [bool]$sha, ($weights -join ','))
    if (-not $name -or -not $face) { throw 'font entry missing name or face' }
    if (-not $sha) { throw "font entry '$name' is not pinned; a release zip is immutable so pin it" }
    if ($weights.Count -eq 0) { throw "font entry '$name' has no weights" }
}

# Weight matching must select exactly the intended files out of the real archive listing.
$archiveFiles = @(
    'MapleMono-NF-SemiBold.ttf', 'MapleMono-NF-SemiBoldItalic.ttf', 'MapleMono-NF-Italic.ttf',
    'MapleMono-NF-Medium.ttf', 'MapleMono-NF-ThinItalic.ttf', 'MapleMono-NF-ExtraBoldItalic.ttf',
    'MapleMono-NF-LightItalic.ttf', 'MapleMono-NF-Regular.ttf', 'MapleMono-NF-ExtraLight.ttf',
    'MapleMono-NF-ExtraBold.ttf', 'MapleMono-NF-Bold.ttf', 'MapleMono-NF-Thin.ttf',
    'MapleMono-NF-MediumItalic.ttf', 'MapleMono-NF-Light.ttf', 'MapleMono-NF-BoldItalic.ttf'
)
$selected = @()
foreach ($weight in @($fontRules[0]['weights'])) {
    $pattern = '-' + [regex]::Escape([string]$weight) + '$'
    $matched = @($archiveFiles | Where-Object { ($_ -replace '\.ttf$', '') -match $pattern })
    if ($matched.Count -ne 1) { throw "weight '$weight' matched $($matched.Count) files, expected exactly 1" }
    $selected += $matched[0]
}
Write-Host "selected: $($selected -join ', ')"
if ($selected -contains 'MapleMono-NF-Thin.ttf') { throw 'Thin was selected but not requested' }
if ($selected -notcontains 'MapleMono-NF-Regular.ttf') { throw 'Regular must be selected' }

# The pinned hash must be the one Microsoft-adjacent upstream published, and it must match the
# archive this repository was built against.
$cacheDir = if ($env:WINCLOUD_TEST_CACHE) { $env:WINCLOUD_TEST_CACHE } else { [System.IO.Path]::GetTempPath() }
$mapleZip = Join-Path $cacheDir 'maple-nf.zip'
if (Test-Path -LiteralPath $mapleZip) {
    $actual = Get-Sha256 -Path $mapleZip
    Write-Host "archive sha256: $actual"
    if ($actual -ne ([string]$fontRules[0]['sha256']).ToLowerInvariant()) {
        throw 'font sha256 in preset does not match the downloaded archive'
    }
    Write-Host 'font pin matches the downloaded archive'
} else {
    Write-Host 'archive not present locally, pin not cross-checked'
}

# ---- access -------------------------------------------------------------------------
# provision.json is deserialised into PSCustomObjects and the script runs under StrictMode, so a
# field that a features entry does not carry has to be probed, not indexed.
function Get-Field {
    param($Item, [string]$Name)
    if (-not $Item) { return $null }
    # The preset is parsed into nested hashtables, not PSCustomObjects, so key lookup and property
    # lookup both have to be handled; dot access on a hashtable throws under StrictMode when the key
    # is absent, which is exactly what an entry without `services` does.
    if ($Item -is [System.Collections.IDictionary]) {
        if ($Item.Contains($Name)) { return $Item[$Name] }
        return $null
    }
    if ($Item.PSObject.Properties.Name -contains $Name) { return $Item.$Name }
    return $null
}

$features = @($provision['features'])
Write-Host "features: $(($features | ForEach-Object { [string](Get-Field $_ 'capability') } | Where-Object { $_ }) -join ', ')"
# The server must not come from a Feature on Demand: build 26100.9457 has no OpenSSH.Server
# payload on Windows Update (CBS.log: 0x800f0950 / CBS_E_NO_OPTIONAL_CONTENT_FOUND_FOR_BUILD), so
# the preset installs Win32-OpenSSH through winget and Configure-Access registers the service.
$capabilities = @($features | ForEach-Object { [string](Get-Field $_ 'capability') } | Where-Object { $_ })
if (@($capabilities | Where-Object { $_ -like 'OpenSSH.Server*' }).Count -gt 0) {
    throw 'OpenSSH.Server is still installed as an on-demand capability, which this build cannot service'
}
$serverFeature = $features | Where-Object { @(Get-Field $_ 'services' | ForEach-Object { [string](Get-Field $_ 'name') }) -contains 'sshd' }
if (-not $serverFeature) { throw 'no features entry declares the sshd service' }
$serviceNames = @((Get-Field $serverFeature 'services') | ForEach-Object { [string](Get-Field $_ 'name') })
Write-Host "services: $($serviceNames -join ', ')"
foreach ($expected in @('sshd', 'ssh-agent')) {
    if ($serviceNames -notcontains $expected) { throw "service $expected missing from OpenSSH feature" }
}
foreach ($service in @(Get-Field $serverFeature 'services')) {
    if (-not (Get-Field $service 'start')) { throw "service $($service['name']) has no start mode" }
}

# The SSH server package has to be in the winget list, machine-wide: Configure-Access expects
# %ProgramFiles%\OpenSSH\sshd.exe, and a per-user MSI would land somewhere else.
$wingetIds = @($provision['winget'] | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_['id'] } })
Write-Host "winget ssh package: $(@($wingetIds | Where-Object { $_ -like '*OpenSSH*' }) -join ', ')"
if (@($wingetIds | Where-Object { $_ -like 'Microsoft.OpenSSH*' }).Count -eq 0) {
    throw 'preset does not install an OpenSSH package through winget'
}
$sshPackage = @($provision['winget'] | Where-Object { $_ -isnot [string] -and [string]$_['id'] -like 'Microsoft.OpenSSH*' }) | Select-Object -First 1
if (-not $sshPackage -or [string]$sshPackage['scope'] -ne 'machine') {
    throw 'the OpenSSH package must be installed with scope: machine'
}

# Configure-Access owns service registration now that no capability does it.
$configureAccess = Get-Content -LiteralPath (Join-Path $repo 'provision/Configure-Access.ps1') -Raw
foreach ($needle in @('Initialize-OpenSshServer', 'install-sshd.ps1', 'New-Service -Name sshd', 'ssh-keygen.exe', 'sshd_config')) {
    if (-not $configureAccess.Contains($needle)) { throw "Configure-Access.ps1 does not handle $needle" }
}
# sshd refuses to start without host keys, and the MSI does not ship any.
if ($configureAccess -notmatch 'ssh-keygen\.exe[\s\S]{0,200}-A') {
    throw 'Configure-Access.ps1 does not generate sshd host keys'
}

$firewall = @($provision['firewall'])
Write-Host "firewall: $(($firewall | ForEach-Object { "$($_.name):$($_.port)" }) -join ', ')"
$ports = @($firewall | ForEach-Object { [string]$_['port'] })
foreach ($port in @('22', '3389')) {
    if ($ports -notcontains $port) { throw "firewall rule for port $port missing" }
}

$sudo = $provision['sudo']
Write-Host "sudo: enabled=$($sudo['enabled']) mode=$($sudo['mode'])"
if ($sudo['enabled'] -ne $true) { throw 'sudo should be enabled' }
if (@('forceNewWindow', 'disableInput', 'normal') -notcontains [string]$sudo['mode']) {
    throw "sudo mode '$($sudo['mode'])' is not one documented by Microsoft"
}

# ---- capability -> service -> shell ordering ---------------------------------------
# Configure-Shell only sets DefaultShell when HKLM\SOFTWARE\OpenSSH exists, which requires the
# SSH feature step to run first. That ordering is asserted here so a refactor cannot silently
# reverse it.
$firstBoot = Get-Content -LiteralPath (Join-Path $repo 'provision/FirstBoot.ps1') -Raw
$accessIndex = $firstBoot.IndexOf("Configure-Access.ps1'")
$shellIndex = $firstBoot.IndexOf("Configure-Shell.ps1'")
Write-Host "ordering: access at $accessIndex, shell at $shellIndex"
if ($accessIndex -lt 0 -or $shellIndex -lt 0) { throw 'FirstBoot does not call both configuration scripts' }
if ($accessIndex -gt $shellIndex) { throw 'access configuration must run before shell configuration' }

# ---- Edge removal --------------------------------------------------------------------
# EdgeRemover is driven through the switches its own help documents, from a child process (it calls
# `exit` itself under -NonInteractive), and before the shell step so Explorer restarts do not
# interrupt later configuration.
$removeEdge = Get-Content -LiteralPath (Join-Path $repo 'provision/Remove-Edge.ps1') -Raw
foreach ($needle in @('-UninstallEdge', '-RemoveEdgeData', '-NonInteractive')) {
    if (-not $removeEdge.Contains($needle)) { throw "Remove-Edge.ps1 does not pass $needle" }
}
if ($removeEdge -notmatch '& \$powershell @arguments') {
    throw 'Remove-Edge.ps1 must run EdgeRemover in a child process'
}
if (-not ($removeEdge -match '-File')) { throw 'Remove-Edge.ps1 does not invoke the payload script by path' }
$edgeIndex = $firstBoot.IndexOf("Remove-Edge.ps1'")
Write-Host "ordering: edge at $edgeIndex, access at $accessIndex"
if ($edgeIndex -lt 0) { throw 'FirstBoot does not call Remove-Edge.ps1' }
if ($edgeIndex -gt $accessIndex) { throw 'Edge removal must run before access configuration' }
if ($firstBoot -notmatch '\$config\.edge\.remove') {
    throw 'FirstBoot does not gate Edge removal on provision.edge.remove'
}

# ---- OneDrive removal ----------------------------------------------------------------
# OneDrive is a Win32 per-user install, not an appx, so the only removal path is its own
# OneDriveSetup.exe. Assert the script drives that uninstaller and that the first-boot order keeps
# it next to the Edge removal, before anything that could re-prompt for sign-in.
$removeOneDrive = Join-Path $repo 'provision/Remove-OneDrive.ps1'
if (-not (Test-Path -LiteralPath $removeOneDrive)) { throw 'provision/Remove-OneDrive.ps1 is missing' }
$oneDriveText = Get-Content -LiteralPath $removeOneDrive -Raw
foreach ($needle in @('OneDriveSetup.exe', '/uninstall', 'takeown.exe', 'DisableFileSync')) {
    if (-not $oneDriveText.Contains($needle)) { throw "Remove-OneDrive.ps1 does not handle $needle" }
}
if (-not ($preset['provision']['onedrive']['remove'] -eq $true)) {
    throw 'provision.onedrive.remove should be true'
}
$oneDriveIndex = $firstBoot.IndexOf("Remove-OneDrive.ps1'")
if ($oneDriveIndex -lt 0) { throw 'FirstBoot does not call Remove-OneDrive.ps1' }
if ($oneDriveIndex -gt $accessIndex) { throw 'OneDrive removal must run before access configuration' }
Write-Host "ordering: onedrive at $oneDriveIndex, edge at $edgeIndex"

# ---- the checker must look where the build writes ------------------------------------
# The seventh run failed verification on six fonts and one feature, neither because the image was
# wrong: fonts are staged under payload\fonts (04 stages them there and Configure-Shell reads them
# from $PayloadDir\fonts), and Disable-WindowsOptionalFeature -Remove can leave no feature record
# at all, which the old check read as "not disabled".
$verify = Get-Content -LiteralPath (Join-Path $repo 'scripts/07-verify.ps1') -Raw
$shellScript = Get-Content -LiteralPath (Join-Path $repo 'provision/Configure-Shell.ps1') -Raw
if (-not $verify.Contains('payload\fonts')) {
    throw '07-verify does not look for fonts under payload\fonts'
}
if ($verify.Contains('Join-Path $payloadDir "fonts\')) {
    throw '07-verify still checks a font path that no build step writes'
}
if (-not $verify.Contains("'Disabled*'")) {
    throw '07-verify does not accept a payload-removed feature as disabled'
}
if (-not $verify.Contains('-Detail "state=$stateNow"')) {
    throw '07-verify does not record the observed feature state'
}
if (-not $shellScript.Contains("Join-Path `$PayloadDir 'fonts'")) {
    throw 'Configure-Shell does not read fonts from $PayloadDir\fonts'
}
# Fido's URL carries a signed download token and both artifacts are published as release assets.
if (-not $verify.Contains('Get-UrlWithoutQuery')) {
    throw '07-verify publishes the signed download URL without stripping its query string'
}
$verifyAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repo 'scripts/07-verify.ps1'), [ref]$null, [ref]$null)
$urlFn = $verifyAst.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Get-UrlWithoutQuery'
    }, $true) | Select-Object -First 1
if (-not $urlFn) { throw 'Get-UrlWithoutQuery is not defined in 07-verify.ps1' }
. ([scriptblock]::Create($urlFn.Extent.Text))
$redacted = Get-UrlWithoutQuery -Url 'https://host.example/a/b.iso?t=secret&P1=1'
if ($redacted -ne 'https://host.example/a/b.iso') { throw "url redaction kept the query string: $redacted" }
if ((Get-UrlWithoutQuery -Url '') -ne '') { throw 'url redaction must tolerate an empty url' }
if ((Get-UrlWithoutQuery -Url 'not a url') -ne 'not a url') { throw 'url redaction must pass non-urls through' }
Write-Host 'verify paths: fonts under payload\fonts, removed features accepted, signed URL redacted'

Write-Host "`nALL FONT/ACCESS CHECKS PASSED"
