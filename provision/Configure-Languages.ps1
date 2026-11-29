#Requires -Version 5.1
<#
.SYNOPSIS
    Installs any missing language packs from Windows Update and puts the languages on the user's list.
.DESCRIPTION
    Language packs, input methods and handwriting recognition are Features on Demand. When the build
    had the Languages ISO they are already inside the image (04-service-image installs them offline);
    when it did not - the common case, since that ISO is not publicly downloadable - the only
    supported source is the Windows Update client, and DISM will not reach it while servicing an
    offline image. So this first-boot step is where they are fetched.

    That is also why the preset keeps Windows Update switched on (toggles group windows-update-on):
    with wuauserv disabled this step has nowhere to download from and records a failure instead of
    leaving a language half-installed. Setting languages.installOnline to false turns the install off
    and makes the step verify only.

    Two settings matter for the profile itself:

      Set-WinUserLanguageList   the list of display/input languages a user can switch between. The
                                preset's default goes first, so the system still comes up in English
                                even though six languages are installed.
      Set-WinUILanguageOverride pins the display language to that default. Without it Windows picks
                                the language from the region of the first sign-in, which on this
                                image can be anything.

    Input methods need no extra step: the IME ships inside the language's Basic capability, so it is
    available as soon as the language is on the list. Handwriting recognition is the Handwriting
    capability and needs no configuration of its own.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log'
)

$ErrorActionPreference = 'Continue'

function Write-LanguageLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-LanguageLog "config not found: $ConfigPath"
    exit 1
}

$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
if (-not $config.languages) {
    Write-LanguageLog 'no languages section in provision.json, nothing to do'
    exit 0
}

$default = if ($config.languages.default) { [string]$config.languages.default } else { 'en-US' }
$locales = New-Object System.Collections.ArrayList
foreach ($entry in @($config.languages.install)) {
    if (-not $entry -or -not $entry.locale) { continue }
    if ($null -ne $entry.enabled -and -not [bool]$entry.enabled) { continue }
    [void]$locales.Add([string]$entry.locale)
}

$failures = New-Object System.Collections.ArrayList
Write-LanguageLog '=== language configuration start ==='

# Default on: the image does not carry Features on Demand unless the build had the Languages ISO, and
# the only supported way to fetch them afterwards is the Windows Update client. That is also why the
# preset keeps Windows Update enabled (toggles group windows-update-on) - with wuauserv disabled this
# step cannot download anything and would fail rather than silently leave a half-installed language.
$installOnline = $true
if ($config.languages.PSObject.Properties.Name -contains 'installOnline' -and $null -ne $config.languages.installOnline) {
    $installOnline = [bool]$config.languages.installOnline
}
$patterns = @('Language.Basic*', 'Language.Fonts*', 'Language.Handwriting*')
if ($config.languages.PSObject.Properties.Name -contains 'capabilities' -and @($config.languages.capabilities).Count -gt 0) {
    $patterns = @($config.languages.capabilities | Where-Object { $_ })
}
Write-LanguageLog "mode: $(if ($installOnline) { 'install missing packs from Windows Update' } else { 'verify only' })"

# The list comes from the running system rather than from the build report: what matters here is what
# this machine has now, and the capability names include a version suffix that the build does not
# necessarily know.
$capabilities = @(Get-WindowsCapability -Online -ErrorAction SilentlyContinue)
Write-LanguageLog "capabilities on this system: $($capabilities.Count)"

foreach ($locale in $locales) {
    $selected = New-Object System.Collections.ArrayList
    foreach ($capability in @($capabilities | Where-Object { $_.Name -like "*~~~$locale~" })) {
        foreach ($pattern in $patterns) {
            if ($capability.Name -like $pattern) { [void]$selected.Add($capability); break }
        }
    }
    if ($selected.Count -eq 0) {
        Write-LanguageLog "no capability for $locale on this system"
        [void]$failures.Add("language:$locale")
        continue
    }

    foreach ($capability in $selected) {
        $name = [string]$capability.Name
        if ($capability.State -eq 'Installed') {
            Write-LanguageLog "already installed: $name"
            continue
        }
        if (-not $installOnline) {
            Write-LanguageLog "missing (install skipped): $name"
            [void]$failures.Add("language:$name")
            continue
        }
        try {
            Write-LanguageLog "installing from Windows Update: $name"
            $result = Add-WindowsCapability -Online -Name $name -ErrorAction Stop
            $stateNow = [string]$result.RestartNeeded
            Write-LanguageLog "install returned: $name restartNeeded=$stateNow"
        } catch {
            Write-LanguageLog "install failed: $name - $($_.Exception.Message)"
            [void]$failures.Add("language:$name")
            continue
        }
        # Read back: Add-WindowsCapability reports success per package, and a pack that landed in
        # "Install Pending" is not usable until the pending operations are processed.
        $after = Get-WindowsCapability -Online -Name $name -ErrorAction SilentlyContinue
        $stateAfter = if ($after) { [string]$after.State } else { 'absent' }
        Write-LanguageLog "state after install: $name -> $stateAfter"
        if ($stateAfter -ne 'Installed') { [void]$failures.Add("language:$name") }
    }
}

try {
    $list = New-WinUserLanguageList -Language $default
    foreach ($locale in $locales) {
        if (@($list | Where-Object { $_.LanguageTag -eq $locale }).Count -gt 0) { continue }
        $list.Add($locale)
    }
    Set-WinUserLanguageList -LanguageList $list -Force
    Write-LanguageLog "user language list: $((@($list | ForEach-Object { $_.LanguageTag })) -join ', ')"
} catch {
    Write-LanguageLog "could not set the user language list: $($_.Exception.Message)"
    [void]$failures.Add('language-list')
}

try {
    Set-WinUILanguageOverride -Language $default
    Write-LanguageLog "display language override: $default"
} catch {
    # Documented as returning an error when the requested language is not installed; the list
    # above already recorded that, so this is a symptom rather than a separate failure.
    Write-LanguageLog "could not pin the display language: $($_.Exception.Message)"
    [void]$failures.Add('language-override')
}

if ($failures.Count -gt 0) {
    Write-LanguageLog "=== language configuration finished with failures: $($failures -join ', ') ==="
    exit 1
}
Write-LanguageLog "=== language configuration complete ($($locales.Count) extra language(s)) ==="
exit 0
