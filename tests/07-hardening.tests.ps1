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
foreach ($service in @('WinDefend', 'WdBoot', 'WdFilter', 'WdNisSvc', 'WdNisDrv', 'SecurityHealthService')) {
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
Write-Host "ordering: network at $networkIndex, commands at $commandIndex"

# ---- service-image wiring -----------------------------------------------------------
$service = Get-Content -LiteralPath (Join-Path $repo 'scripts/04-service-image.ps1') -Raw
if ($service -notmatch '\bnetwork\s*=\s*if \(\$provision') { throw '04 does not export the network section into provision.json' }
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

# ---- readback logic, exercised for real ---------------------------------------------
# These two functions are the part of 04 that can be wrong without any build failing, so extract
# them from the script's AST (it cannot be dot-sourced on a non-Windows host) and run them.
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repo 'scripts/04-service-image.ps1'), [ref]$null, [ref]$null)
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
