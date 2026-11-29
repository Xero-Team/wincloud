#Requires -Version 5.1
<#
.SYNOPSIS
    Verifies the offline-installed language packs and puts them on the user's language list.
.DESCRIPTION
    The packs themselves are installed into the image at build time (04-service-image, from the
    Languages and Optional Features ISO). Nothing here downloads anything: this step only makes the
    installed languages visible to the profile that just signed in, and proves they are there.

    Two settings matter:

      Set-WinUserLanguageList   the list of display/input languages a user can switch between. The
                                preset's default goes first, so the system still comes up in English
                                even though six languages are installed.
      Set-WinUILanguageOverride pins the display language to that default. Without it Windows picks
                                the language from the region of the first sign-in, which on this
                                image can be anything.

    Input methods need no extra step: the IME ships inside the language's Basic capability, so it is
    available as soon as the language is on the list.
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

# Installed state is read from the running system, not from the build report: a pack that failed to
# install offline is invisible to the user, and this is the only place that can still say so.
$installed = @(Get-WindowsCapability -Online -ErrorAction SilentlyContinue | Where-Object { $_.State -eq 'Installed' })
foreach ($locale in @($default) + @($locales)) {
    if ($locale -eq $default) { continue }
    $hits = @($installed | Where-Object { $_.Name -like "*~~~$locale~" })
    if ($hits.Count -eq 0) {
        Write-LanguageLog "language pack missing: $locale"
        [void]$failures.Add("language:$locale")
    } else {
        Write-LanguageLog "language pack present: $locale ($($hits.Count) capabilities)"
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
