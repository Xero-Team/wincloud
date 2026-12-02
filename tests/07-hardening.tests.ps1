# Local harness for the "we know the trade" section: Defender off, Windows Update off, TCP tuning.
# Every assertion here exists to keep a deliberate, documented decision from decaying silently
# into an accidental one (or back).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force

$preset = Read-Preset -Path (Join-Path $repo 'presets/pro.yaml')
$registry = @($preset['registry'])

function Find-Reg {
    param([string]$Hive, [string]$Key, [string]$Name)
    return $registry | Where-Object {
        [string]$_['hive'] -eq $Hive -and [string]$_['key'] -eq $Key -and [string]$_['name'] -eq $Name
    } | Select-Object -First 1
}

function Assert-Reg {
    param([string]$Hive, [string]$Key, [string]$Name, [string]$Expected)
    $entry = Find-Reg -Hive $Hive -Key $Key -Name $Name
    if (-not $entry) { throw "registry entry missing: $Hive\$Key\$Name" }
    if ([string]$entry['value'] -ne $Expected) {
        throw "$Name should be $Expected, got '$($entry['value'])'"
    }
}

# ---- Defender -----------------------------------------------------------------------
$defenderPolicies = [ordered]@{
    'DisableAntiSpyware'             = 'Policies\Microsoft\Windows Defender'
    'DisableAntiVirus'               = 'Policies\Microsoft\Windows Defender'
    'DisableRealtimeMonitoring'      = 'Policies\Microsoft\Windows Defender\Real-Time Protection'
    'DisableBehaviorMonitoring'      = 'Policies\Microsoft\Windows Defender\Real-Time Protection'
    'DisableIOAVProtection'          = 'Policies\Microsoft\Windows Defender\Real-Time Protection'
    'DisableScriptScanning'          = 'Policies\Microsoft\Windows Defender\Real-Time Protection'
    'DisableScanningNetworkFiles'    = 'Policies\Microsoft\Windows Defender\Real-Time Protection'
    'DisableArchiveScanning'         = 'Policies\Microsoft\Windows Defender\Real-Time Protection'
}
foreach ($name in $defenderPolicies.Keys) {
    Assert-Reg -Hive 'software' -Key $defenderPolicies[$name] -Name $name -Expected '1'
}
Write-Host "defender policies off: $($defenderPolicies.Count)"

# Services are disabled offline, before they ever start, so the tamper protection that normally
# reverts these changes has nothing to protect yet.
# MDCoreSvc is the Defender Core Service (own process, Automatic since 24H2) and the webthreatdef*
# pair is SmartScreen's server side: leaving them out keeps two resident processes alive after WinDefend
# is gone, which is the exact failure privacy.sexy issue #385 reports.
foreach ($service in @('WinDefend', 'WdBoot', 'WdFilter', 'WdNisSvc', 'WdNisDrv', 'SecurityHealthService', 'MDCoreSvc', 'webthreatdefsvc', 'webthreatdefusersvc', 'Sense')) {
    Assert-Reg -Hive 'system' -Key "ControlSet001\Services\$service" -Name 'Start' -Expected '4'
}
Write-Host 'defender services: Start=4'

# ---- Windows Update -----------------------------------------------------------------
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\WindowsUpdate\AU' -Name 'NoAutoUpdate' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\WindowsUpdate\AU' -Name 'AUOptions' -Expected '2'
foreach ($service in @('wuauserv', 'UsoSvc', 'WaaSMedicSvc')) {
    Assert-Reg -Hive 'system' -Key "ControlSet001\Services\$service" -Name 'Start' -Expected '4'
}
Write-Host 'windows update: policy + services off'

# The firewall is not part of Defender. Disabling Mpssvc by accident would be a real regression.
$mpssvc = Find-Reg -Hive 'system' -Key 'ControlSet001\Services\Mpssvc' -Name 'Start'
if ($mpssvc) { throw 'Mpssvc (Windows Firewall) must not be disabled alongside Defender' }

# ---- svchost merging -----------------------------------------------------------------
# SCM reads this value before it starts any service; 0 keeps g_fSplitSvcHost off, so services
# share hosts per group instead of getting three dozen separate svchost.exe processes.
Assert-Reg -Hive 'system' -Key 'ControlSet001\Control' -Name 'SvcHostSplitThresholdInKB' -Expected '0'
Write-Host 'svchost: split threshold disabled (0)'

# ---- name resolution, proxy discovery and MMCSS throttling -------------------------
# All four are documented switches with a security or throughput reason:
# LLMNR off (CISA CM0053, CIS Win11 18.6.4.4, ADMX_DnsClient), WPAD off (Microsoft WinHTTP
# docs, Windows 10 1809+), solicited Remote Assistance off (unattend fAllowToGetHelp, default
# false), MMCSS network throttle off (documented 0xFFFFFFFF value).
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows NT\DNSClient' -Name 'EnableMulticast' -Expected '0'
Assert-Reg -Hive 'software' -Key 'Microsoft\Windows\CurrentVersion\Internet Settings\WinHttp' -Name 'DisableWpad' -Expected '1'
Assert-Reg -Hive 'system' -Key 'ControlSet001\Control\Remote Assistance' -Name 'fAllowToGetHelp' -Expected '0'
Assert-Reg -Hive 'software' -Key 'Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' -Name 'NetworkThrottlingIndex' -Expected '4294967295'
Write-Host 'network: LLMNR/WPAD/RemoteAssistance off, MMCSS throttle disabled'

# ---- print stack and media sharing ---------------------------------------------------
# Both are "the feature is gone" switches, not silent tweaks: Spooler carries the PrintNightmare
# attack surface and Microsoft Print to PDF, WMPNetworkSvc publishes the library over UPnP.
Assert-Reg -Hive 'system' -Key 'ControlSet001\Services\Spooler' -Name 'Start' -Expected '4'
Assert-Reg -Hive 'system' -Key 'ControlSet001\Services\WMPNetworkSvc' -Name 'Start' -Expected '4'
$spoolerRule = Find-Reg -Hive 'system' -Key 'ControlSet001\Services\Spooler' -Name 'Start'
if ([string]$spoolerRule['risk'] -ne 'balanced') { throw 'the Spooler rule must declare risk: balanced (PDF export stops working)' }
if ([bool]$spoolerRule['enabled'] -ne $false) { throw 'the Spooler rule must stay off by default: vm-dev prints' }
Write-Host 'print/media: spooler and WMP network sharing off in the balanced group'

# ---- AI surface ----------------------------------------------------------------------
# Both are documented policy CSP values, not folklore: WindowsAI/DisableClickToDo (1 = the
# component and its entry points are unavailable) and SmartScreen/EnableSmartScreenInShell
# (registry EnableSmartScreen, 0 = disabled, 1 = enabled by default).
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\WindowsAI' -Name 'DisableClickToDo' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\System' -Name 'EnableSmartScreen' -Expected '0'
# Windows settings backup: the ADMX value is enabled=1 / disabled=0, and the 26H2 default flips
# "not configured" to on, so this build needs the explicit 0 rather than the absence of a value.
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\SettingSync' -Name 'EnableWindowsBackup' -Expected '0'
# SettingSync.admx declares enabledValue=2 for this policy (not 1), which is what
# DisableSettingSync=2 encodes; 0 would put the policy back to "not configured".
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\SettingSync' -Name 'DisableSettingSync' -Expected '2'
Write-Host 'AI/backup: Click to Do, SmartScreen and Windows settings backup off'

# ---- shell tracking and animations ---------------------------------------------------
# Value names come from the image's own ADMX files (Windows\PolicyDefinitions\StartMenu.admx,
# DWM.admx, AppCompat.admx), not from a blog: NoInstrumentation (class User), NoRecentDocsHistory
# (class Both), DwmDisallowAnimations (User + Machine, enabled=1) and AppCompatTurnOffEngine.
Assert-Reg -Hive 'user' -Key 'Software\Microsoft\Windows\CurrentVersion\Policies\Explorer' -Name 'NoInstrumentation' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Microsoft\Windows\CurrentVersion\Policies\Explorer' -Name 'NoRecentDocsHistory' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\DWM' -Name 'DisallowAnimations' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\AppCompat' -Name 'DisableEngine' -Expected '1'
Write-Host 'shell: launch tracking, recent-doc history and window animations off'

# ---- autoplay, cross-device clipboard, ink, lock screen, first logon -----------------
# Every value name below is read out of the image's own ADMX (AutoPlay.admx, OSPolicy.admx,
# WindowsInkWorkspace.admx, ControlPanelDisplay.admx, CloudContent.admx, Logon.admx,
# WindowsUpdate.admx); the enum values (255 = disable autoplay on all drives, 0 = ink off)
# are the ones those files declare, not guesses.
Assert-Reg -Hive 'software' -Key 'Microsoft\Windows\CurrentVersion\Policies\Explorer' -Name 'NoDriveTypeAutoRun' -Expected '255'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\System' -Name 'AllowCrossDeviceClipboard' -Expected '0'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\WindowsInkWorkspace' -Name 'AllowWindowsInkWorkspace' -Expected '0'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\Personalization' -Name 'NoLockScreenCamera' -Expected '1'
Assert-Reg -Hive 'user' -Key 'Software\Policies\Microsoft\Windows\CloudContent' -Name 'DisableWindowsSpotlightOnSettings' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Microsoft\Windows\CurrentVersion\Policies\System' -Name 'EnableFirstLogonAnimation' -Expected '0'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\WindowsUpdate' -Name 'ExcludeWUDriversInQualityUpdate' -Expected '1'
$excludeDrivers = Find-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\WindowsUpdate' -Name 'ExcludeWUDriversInQualityUpdate'
if ([string]$excludeDrivers['risk'] -ne 'balanced') { throw 'excluding driver updates must declare risk: balanced' }
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\Personalization' -Name 'NoLockScreenSlideshow' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Microsoft\Windows\CurrentVersion\Policies\System' -Name 'DisableAutomaticRestartSignOn' -Expected '1'
Assert-Reg -Hive 'user' -Key 'Software\Policies\Microsoft\Windows\CloudContent' -Name 'DisableWindowsSpotlightOnActionCenter' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\WindowsAI' -Name 'AllowRecallEnablement' -Expected '0'
Assert-Reg -Hive 'software' -Key 'Microsoft\Windows\CurrentVersion\Policies\Explorer' -Name 'AllowOnlineTips' -Expected '0'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\Messaging' -Name 'AllowMessageSync' -Expected '0'
Assert-Reg -Hive 'user' -Key 'Software\Policies\Microsoft\Windows\Explorer' -Name 'DisableThumbsDBOnNetworkFolders' -Expected '1'
# ---- shell surface trimming -----------------------------------------------------------
# CloudContent.admx / Explorer.admx / Taskbar.admx / DeviceSetup.admx in the image declare
# enabledValue=1 for each of these; the class column decides which hive they land in.
Assert-Reg -Hive 'user' -Key 'Software\Policies\Microsoft\Windows\CloudContent' -Name 'DisableWindowsSpotlightWindowsWelcomeExperience' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\CloudContent' -Name 'DisableGetStarted' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\CloudContent' -Name 'DisableCopilotPinScreen' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\Explorer' -Name 'DisableFileExplorerPrelaunch' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\Explorer' -Name 'DisableGraphRecentItems' -Expected '1'
Assert-Reg -Hive 'user' -Key 'Software\Policies\Microsoft\Windows\Explorer' -Name 'NoSystraySystemPromotion' -Expected '1'
Assert-Reg -Hive 'user' -Key 'Software\Policies\Microsoft\Windows\Explorer' -Name 'NoBalloonFeatureAdvertisements' -Expected '1'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\Device Metadata' -Name 'PreventDeviceMetadataFromNetwork' -Expected '1'
# StartMenu.admx / Taskbar.admx / CloudContent.admx in the image declare these as well:
# HideRecommendedPersonalizedSites is class Both (machine key), the other two are class User.
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\Explorer' -Name 'HideRecommendedPersonalizedSites' -Expected '1'
Assert-Reg -Hive 'user' -Key 'Software\Policies\Microsoft\Windows\Explorer' -Name 'NoPinningStoreToTaskbar' -Expected '1'
Assert-Reg -Hive 'user' -Key 'Software\Policies\Microsoft\Windows\CloudContent' -Name 'EnableOrganizationalMessages' -Expected '0'
Write-Host 'shell: autoplay, cloud clipboard, ink, lock-screen camera, first-logon animation off'

# ---- search: two policies that remove location and remote-query surfaces --------------
# Search.admx (UTF-16) declares both as class Machine under the Windows Search policy key.
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\Windows Search' -Name 'AllowSearchToUseLocation' -Expected '0'
Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\Windows Search' -Name 'PreventRemoteQueries' -Expected '1'
Write-Host 'search: location use and remote index queries off'

# ---- application background / AI / diagnostics gates ---------------------------------
# AppPrivacy.admx declares one enum for all three: 0 = user in control, 1 = force allow,
# 2 = force deny. Denying removes a feature, so each rule must carry risk: balanced and
# therefore only reach vm-dev-max.
foreach ($valueName in @('LetAppsAccessSystemAIModels', 'LetAppsGetDiagnosticInfo')) {
    Assert-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\AppPrivacy' -Name $valueName -Expected '2'
    $gate = Find-Reg -Hive 'software' -Key 'Policies\Microsoft\Windows\AppPrivacy' -Name $valueName
    if ([string]$gate['risk'] -ne 'balanced') { throw "AppPrivacy gate $valueName must declare risk: balanced" }
}
Write-Host 'appprivacy: background, system AI models and app diagnostics force-denied'

# ---- services the IoT document says are fine to disable ------------------------------
# The list is the Microsoft "Guidance on configuring system services" page; each entry below is
# marked "OK to disable" there and was checked against the 26300 stock SYSTEM hive (present,
# Start=3). They are trigger-start, so the saving is one less launch per device event, not RAM.
foreach ($service in @('SharedAccess', 'ALG', 'DeviceAssociationService', 'WPDBusEnum', 'WbioSrvc',
        'FrameServer', 'wcncsvc', 'NcaSvc', 'lltdsvc', 'MSiSCSI', 'QWAVE', 'lmhosts', 'SDRSVC',
        'autotimesvc', 'EntAppSvc', 'AxInstSV', 'AppMgmt', 'PeerDistSvc', 'WiaRpc', 'smphost',
        'WEPHOSTSVC', 'perceptionsimulation', 'FDResPub', 'fdPHost', 'NcdAutoSetup')) {
    Assert-Reg -Hive 'system' -Key "ControlSet001\Services\$service" -Name 'Start' -Expected '4'
}
# The same document's other "OK to disable" entries whose loss is visible to someone using the
# machine (NFC, dynamic lock, offline files, MSIX deployment). They live in the balanced group,
# which only vm-dev-max selects; AppXSVC is Automatic rather than trigger-start.
foreach ($service in @('SEMgrSvc', 'NaturalAuthentication', 'wlpasvc', 'SensorService', 'CscService',
        'RpcLocator', 'IpxlatCfgSvc', 'WFDSConMgrSvc', 'AppXSVC', 'InstallService')) {
    Assert-Reg -Hive 'system' -Key "ControlSet001\Services\$service" -Name 'Start' -Expected '4'
    $entry = Find-Reg -Hive 'system' -Key "ControlSet001\Services\$service" -Name 'Start'
    if ([string]$entry['risk'] -ne 'balanced') { throw "service $service must declare risk: balanced" }
}
# The other half of that document: services it marks "⛔ Don't disable". A debloat list that takes
# from this column breaks updates, driver setup, network selection or logon, so the preset must
# not contain them at all - a future edit has to delete a test, not just add a rule.
foreach ($service in @('DsmSvc', 'AppReadiness', 'DoSvc', 'WinRM', 'TrustedInstaller', 'msiserver',
        'BFE', 'Dhcp', 'Dnscache', 'Schedule', 'EventLog', 'ProfSvc', 'UserManager', 'power')) {
    $hit = $registry | Where-Object { [string]$_['hive'] -eq 'system' -and [string]$_['key'] -eq "ControlSet001\Services\$service" } | Select-Object -First 1
    if ($hit) { throw "service $service is marked Don't disable by Microsoft but the preset touches it" }
}
# These are marked "🟢 OK to disable" in that document but kept anyway, because the machine's
# stated jobs depend on them: BITS moves Windows Update payloads, Wcmsvc draws the connection UI,
# wlidsvc/TokenBroker carry MSA and AAD sign-in, ClipSVC/NcbService/LicenseManager are what Store
# and UWP push rely on, VSS backs shadow copies, Netlogon the domain logon, RasMan VPN profiles and
# PlugPlay device bring-up. The assertion is the same shape: touching one has to be a deliberate
# edit that also removes it from this list.
foreach ($service in @('Wcmsvc', 'BITS', 'VSS', 'Netlogon', 'RasMan', 'TokenBroker', 'wlidsvc',
        'LicenseManager', 'ClipSVC', 'NcbService', 'PlugPlay')) {
    $hit = $registry | Where-Object { [string]$_['hive'] -eq 'system' -and [string]$_['key'] -eq "ControlSet001\Services\$service" } | Select-Object -First 1
    if ($hit) { throw "service $service is needed by this machine's jobs but the preset touches it" }
}
Write-Host "services: 25 default + 10 balanced OK-to-disable entries off, $($registry.Count) registry rules total"

# ---- network tuning -----------------------------------------------------------------
$network = $preset['provision']['network']
if (-not $network) { throw 'provision.network section missing' }
$tcp = $network['tcp']
Write-Host "network: tcp timestamps=$($tcp['timestamps']) heuristics=$($tcp['heuristics']) nagle=$($network['nagle']['enabled'])"
if ([string]$tcp['timestamps'] -ne 'disabled') { throw 'tcp.timestamps should be disabled' }
if ([string]$tcp['heuristics'] -ne 'disabled') { throw 'tcp.heuristics should be disabled' }
if ($network['nagle']['enabled'] -ne $true) { throw 'nagle should be disabled per adapter' }
# The setting this repo refuses: it turns off receive-window auto-tuning for everything, including
# the high-latency links the tuning is supposed to help. The preset mentions it in a comment as a
# rejected option, so assert on the structure (no such key) rather than on the raw text.
$networkKeys = @($network.Keys)
if ($networkKeys -contains 'autotuninglevel') { throw 'autotuninglevel must not be touched' }
foreach ($group in $networkKeys) {
    if (@($network[$group].Keys) -contains 'autotuninglevel') {
        throw "autotuninglevel must not be touched (found under network.$group)"
    }
}
$networkScriptText = Get-Content -LiteralPath (Join-Path $repo 'provision/Configure-Network.ps1') -Raw
if ($networkScriptText -match 'set global autotuninglevel') { throw 'Configure-Network.ps1 must not disable auto-tuning' }

# ---- Configure-Network.ps1 ----------------------------------------------------------
$script = Get-Content -LiteralPath (Join-Path $repo 'provision/Configure-Network.ps1') -Raw
foreach ($needle in @('netsh.exe int tcp set global timestamps=', 'netsh.exe int tcp set heuristics',
        'TcpAckFrequency', 'TCPNoDelay', 'netsh.exe int tcp show global')) {
    if ($script -notmatch [regex]::Escape($needle)) { throw "Configure-Network.ps1 is missing $needle" }
}
# Nagle is per-interface, so it must be discovered from live adapters rather than hardcoded.
if ($script -notmatch 'Get-NetAdapter') { throw 'Configure-Network.ps1 must enumerate live adapters' }
if ($script -match 'Interfaces\\\{[0-9a-fA-F-]+\}') { throw 'Configure-Network.ps1 must not hardcode an interface GUID' }

# NetBIOS is per-interface too, and the NetBT key is named Tcpip_<GUID> rather than the bare GUID
# the Tcpip stack uses. Getting that wrong writes to a key nothing reads, so assert on the shape.
if ($network['netbios']['enabled'] -ne $true) { throw 'netbios should be disabled per adapter' }
foreach ($needle in @('NetbiosOptions', 'Tcpip_')) {
    if ($script -notmatch [regex]::Escape($needle)) { throw "Configure-Network.ps1 is missing $needle" }
}
if ($script -notmatch 'NetbiosOptions.*-Value 2') { throw 'NetbiosOptions must be set to 2 (disabled)' }
# The value has to be read back like Nagle is: a write that the stack ignores must not report success.
if ($script -notmatch '(?s)NetbiosOptions\b.*failures\.Add') {
    throw 'Configure-Network.ps1 does not record a NetBIOS readback failure'
}
$lmhosts = Find-Reg -Hive 'system' -Key 'ControlSet001\Services\NetBT\Parameters' -Name 'EnableLMHOSTS'
if (-not $lmhosts) { throw 'the preset does not disable the global LMHOSTS lookup' }
if ([int]$lmhosts['value'] -ne 0) { throw "EnableLMHOSTS should be 0, got $($lmhosts['value'])" }
Write-Host 'network: NetBIOS off per adapter, LMHOSTS off in the image'

# ---- privacy consent -----------------------------------------------------------------
# Capability-level deny rather than per-app: on a test image any app reading these should get Deny.
# Both hives are required - the machine default covers new installs, the user template covers the
# layer that OOBE and per-user consent writes to.
$consentCapabilities = @('webcam', 'microphone', 'location', 'contacts', 'chat', 'email',
    'appointments', 'phoneCall', 'radios')
$consentRules = @($preset['registry'] | Where-Object {
        [string]$_['key'] -like '*CapabilityAccessManager\ConsentStore\*'
    })
Write-Host "consent: $($consentRules.Count) rules over $($consentCapabilities.Count) capabilities"
if ($consentRules.Count -ne ($consentCapabilities.Count * 2)) {
    throw "expected two ConsentStore rules per capability, got $($consentRules.Count)"
}
foreach ($capability in $consentCapabilities) {
    foreach ($hive in @('software', 'user')) {
        $match = @($consentRules | Where-Object {
                [string]$_['hive'] -eq $hive -and [string]$_['key'] -like "*\ConsentStore\$capability"
            })
        if ($match.Count -ne 1) {
            throw "ConsentStore\$capability has $($match.Count) rules in hive '$hive', expected exactly 1"
        }
        if ([string]$match[0]['name'] -ne 'Value') { throw "ConsentStore\$capability must write the 'Value' value" }
        if ([string]$match[0]['type'] -ne 'string') { throw "ConsentStore\$capability must be REG_SZ" }
        if ([string]$match[0]['value'] -ne 'Deny') { throw "ConsentStore\$capability must be Deny" }
    }
}
# These are opt-in: they default off and are switched on by a profile group, so a future preset that
# does not want camera denial is one group away rather than an edit to nine rule pairs.
if (@($consentRules | Where-Object { $_['enabled'] -ne $false }).Count -gt 0) {
    throw 'ConsentStore rules must default to disabled'
}
Write-Host 'privacy: camera/mic/location/contacts/chat/mail/calendar/calls/radios denied in both hives'

# ---- FirstBoot ordering -------------------------------------------------------------
$firstBoot = Get-Content -LiteralPath (Join-Path $repo 'provision/FirstBoot.ps1') -Raw
$networkIndex = $firstBoot.IndexOf("Configure-Network.ps1'")
$commandIndex = $firstBoot.IndexOf('# ---- commands')
if ($networkIndex -lt 0) { throw 'FirstBoot does not call Configure-Network.ps1' }
if ($commandIndex -lt 0) { throw 'FirstBoot has no commands block' }
if ($networkIndex -gt $commandIndex) { throw 'network configuration must run before the free-form commands' }
$taskIndex = $firstBoot.IndexOf('# ---- scheduled tasks')
if ($taskIndex -lt 0) { throw 'FirstBoot has no scheduled-task block' }
if ($taskIndex -gt $commandIndex) { throw 'scheduled tasks must be disabled before the free-form commands' }
if ($firstBoot -notmatch 'Get-ScheduledTask' -or $firstBoot -notmatch 'Disable-ScheduledTask') {
    throw 'FirstBoot does not use the supported scheduling cmdlets'
}
Write-Host "ordering: network at $networkIndex, tasks at $taskIndex, commands at $commandIndex"

# ---- service-image wiring -----------------------------------------------------------
$service = Get-Content -LiteralPath (Join-Path $repo 'scripts/04-service-image.ps1') -Raw
if ($service -notmatch '\bnetwork\s*=\s*if \(\$provision') { throw '04 does not export the network section into provision.json' }
if ($service -notmatch '\btasks\s*=\s*@\(if \(\$provision') { throw '04 does not export the tasks section into provision.json' }
foreach ($needle in @('Get-RegistryReadback', 'Compare-RegistryData', "'unverified'")) {
    if ($service -notmatch [regex]::Escape($needle)) { throw "04 does not implement registry readback: missing $needle" }
}
# A readback has to happen after the write, inside the same mounted hive.
$writeIndex = $service.IndexOf("'add', `"HKLM\`$hiveKey\`$key`"")
$readIndex = $service.IndexOf('Get-RegistryReadback -KeyPath')
if ($writeIndex -lt 0 -or $readIndex -lt 0) { throw 'could not locate the registry write/readback calls' }
if ($writeIndex -gt $readIndex) { throw 'registry readback must follow the write' }
Write-Host "registry: write at $writeIndex, readback at $readIndex"

# ---- verify gate --------------------------------------------------------------------
$verify = Get-Content -LiteralPath (Join-Path $repo 'scripts/07-verify.ps1') -Raw
if ($verify -notmatch "status -eq 'unverified'") { throw '07-verify does not fail on unverified registry values' }
if ($verify -notmatch 'every registry value verified by readback') { throw '07-verify is missing the readback check' }
# 04 records the raw hive/key/name/type/value, and 07 re-loads the committed hives and re-asserts
# them: a value overwritten after the write session, or lost on commit, fails the build here.
foreach ($needle in @('registry survives:', "status -eq 'set'", 'verify-hives', 'reg.exe')) {
    if ($verify -notmatch [regex]::Escape($needle)) { throw "07-verify does not re-check the committed registry: missing $needle" }
}

# The no-match budget is only as good as the report that explains it. Until run 46914404252 the
# "matched nothing" section listed appx and capabilities but not features, which is exactly how a
# dead IE11 rule stayed invisible while the budget was tuned against that same section.
if ($verify -notmatch [regex]::Escape('$featureNoMatch')) {
    throw '07-verify never collects feature no-matches, so the report cannot show them'
}
if ($verify -notmatch [regex]::Escape('@($appxNoMatch) + @($featureNoMatch)')) {
    throw 'the matched-nothing section must combine appx, feature and capability rules'
}

# ---- a one-element array does not survive an if-branch -------------------------------
# Run 46924866002 died inside verification with "The property 'Count' cannot be found on this
# object": both scripts computed `$x = if (...) { @('a') } else { @() }`, and a branch that emits a
# one-element array has it unwrapped by the pipeline, so service.json carried a bare string and a
# scalar has no .Count under strict mode. Assert the wrap, then run the shipped guard against every
# shape service.json can carry instead of trusting the pattern to stay correct.
$serviceText = Get-Content -LiteralPath (Join-Path $repo 'scripts/04-service-image.ps1') -Raw
foreach ($pair in @(
        @{ file = '04-service-image.ps1'; text = $serviceText },
        @{ file = '07-verify.ps1'; text = $verify }
    )) {
    if ($pair.text -notmatch 'supportedBuilds = @\(if \(') {
        throw "$($pair.file) does not wrap supportedBuilds in @( if (...)): a one-element array unwraps to a scalar"
    }
}

$guard = ($verify -split "`r?`n") | Where-Object { $_ -match '^\s*\$supportedBuilds = @\(if \(' } | Select-Object -First 1
if (-not $guard) { throw 'could not locate the supportedBuilds guard in 07-verify.ps1' }
$runner = [scriptblock]::Create("param(`$service)`n$($guard.Trim())`n`$supportedBuilds.Count")
foreach ($case in @(
        @{ name = 'array'; value = @('10.0.26300'); expected = 1 },
        @{ name = 'scalar'; value = '10.0.26300'; expected = 1 },
        @{ name = 'missing'; value = $null; expected = 0 }
    )) {
    $fake = [pscustomobject]@{ preset = 'pro' }
    if ($case.name -ne 'missing') {
        $fake | Add-Member -NotePropertyName supportedBuilds -NotePropertyValue $case.value
    }
    $count = & $runner $fake
    if ($count -ne $case.expected) {
        throw "supportedBuilds guard returned $count for the $($case.name) shape, expected $($case.expected)"
    }
}
Write-Host 'verify: the supportedBuilds guard survives the array, scalar and missing shapes'
$serviceMeta = @('hive', 'key', 'type', 'value')
foreach ($field in $serviceMeta) {
    if ($service -notmatch "\`$metadata\['$field'\]") { throw "04 does not record '$field' on registry results for the 07 re-check" }
}
Write-Host 'verify: the committed hives are re-loaded and every recorded rule re-asserted'

# ---- readback logic, exercised for real ---------------------------------------------
# These two functions are the part of the readback that can be wrong without any build failing,
# so extract them from the module AST and run them (the module is imported above, and its copy is
# the one both 04 and 07 use).
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repo 'scripts/lib/Common.psm1'), [ref]$null, [ref]$null)
$wanted = @('ConvertFrom-RegQueryOutput', 'Compare-RegistryData')
$extracted = 0
foreach ($function in $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -contains $node.Name
        }, $true)) {
    . ([scriptblock]::Create($function.Extent.Text))
    $extracted++
}
if ($extracted -ne $wanted.Count) { throw "expected to extract $($wanted.Count) functions, got $extracted" }

# Real reg query output: a key line, then 4-space separated columns.
$dwordLines = @(
    '',
    'HKEY_LOCAL_MACHINE\WCB_SOFTWARE\Policies\Microsoft\Windows Defender',
    '    DisableAntiSpyware    REG_DWORD    0x1',
    ''
)
$parsed = ConvertFrom-RegQueryOutput -Lines $dwordLines
if (-not $parsed) { throw 'dword readback did not parse' }
if ($parsed.type -ne 'REG_DWORD') { throw "expected REG_DWORD, got $($parsed.type)" }
if ($parsed.data -ne '0x1') { throw "expected data 0x1, got '$($parsed.data)'" }
if ($parsed.name -ne 'DisableAntiSpyware') { throw "expected the value name, got '$($parsed.name)'" }

$szLines = @(
    '',
    'HKEY_LOCAL_MACHINE\WCB_USER\Control Panel\Colors',
    '    Background    REG_SZ    0 0 0',
    ''
)
$parsed = ConvertFrom-RegQueryOutput -Lines $szLines
if ($parsed.type -ne 'REG_SZ' -or $parsed.data -ne '0 0 0') {
    throw "multi-word REG_SZ data did not survive parsing: '$($parsed.data)'"
}

$defaultLines = @(
    '    (Default)    REG_SZ    hello',
    ''
)
$parsed = ConvertFrom-RegQueryOutput -Lines $defaultLines
if (-not $parsed -or $parsed.name -ne '(Default)') { throw 'default-value row did not parse' }

# Nothing parseable means "not found", not "value is empty".
if (ConvertFrom-RegQueryOutput -Lines @('ERROR: The system was unable to find the specified registry key or value.')) {
    throw 'error output must not parse as a value'
}

$cases = @(
    @{ type = 'REG_DWORD'; expected = '4'; actual = '0x4'; ok = $true },
    @{ type = 'REG_DWORD'; expected = '0'; actual = '0x1'; ok = $false },
    @{ type = 'REG_DWORD'; expected = '4294967295'; actual = '0xffffffff'; ok = $true },
    @{ type = 'REG_QWORD'; expected = '9223372036854775807'; actual = '0x7fffffffffffffff'; ok = $true },
    @{ type = 'REG_SZ'; expected = '0 0 0'; actual = '0 0 0'; ok = $true },
    @{ type = 'REG_SZ'; expected = '0 0 0'; actual = '1 1 1'; ok = $false },
    @{ type = 'REG_EXPAND_SZ'; expected = '%SystemRoot%\x'; actual = '%SystemRoot%\x'; ok = $true }
)
foreach ($case in $cases) {
    $verdict = Compare-RegistryData -RegType $case.type -Expected $case.expected -Actual $case.actual
    if ($verdict.ok -ne $case.ok) {
        throw "$($case.type) $($case.expected) vs $($case.actual): expected ok=$($case.ok), got ok=$($verdict.ok)"
    }
}
# An unparseable numeric readback must be reported, not silently treated as equal.
$bad = Compare-RegistryData -RegType 'REG_DWORD' -Expected '1' -Actual 'not-a-number'
if ($bad.ok) { throw 'unparseable numeric readback must not pass' }
Write-Host "readback: $($cases.Count) comparisons, parsing verified"

Write-Host "`nALL HARDENING CHECKS PASSED"
