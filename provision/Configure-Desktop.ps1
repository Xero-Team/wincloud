#Requires -Version 5.1
<#
.SYNOPSIS
    Re-applies the preset's per-user settings to the account that actually exists, and repaints the
    desktop.
.DESCRIPTION
    04-service-image writes every `hive: user` rule into the new-user profile template
    (C:\Users\Default\NTUSER.DAT). That is necessary but not sufficient: the theme Windows applies
    on the first logon rewrites part of that hive. Measured on build 2026.11.29 -
    AppsUseLightTheme and SystemUsesLightTheme came back as 1, and WallPaper came back as the
    shipped C:\Windows\web\wallpaper\Windows\img0.jpg, while the neighbouring values
    (WallpaperStyle, TileWallpaper, Background, DisableSpotlightCollectionOnDesktop) survived.
    So the rules are applied again here, to HKCU, after the theme has been applied.

    Writing HKCU is not enough for a desktop that is already up: SPI_SETDESKWALLPAPER swaps the
    image, and a WM_SETTINGCHANGE broadcast with ImmersiveColorSet is what makes the shell re-read
    the theme colours. Without the broadcast the new values sit in the hive until the next sign-in.

    Machine-wide rules (hive software/system) are not repeated: nothing rewrites them at logon, and
    provision.json does not carry them.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log'
)

$ErrorActionPreference = 'Continue'

function Write-DesktopLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

function Set-DesktopWallpaper {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        Write-DesktopLog "wallpaper file missing, leaving the registry value as-is: $Path"
        return $false
    }
    if (-not ('WinCloud.Desktop' -as [type])) {
        Add-Type -Namespace WinCloud -Name Desktop -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool SystemParametersInfo(uint action, uint param, string value, uint flags);

[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint msg, IntPtr wParam, string lParam, uint flags, uint timeout, out IntPtr result);
'@
    }

    # SPI_SETDESKWALLPAPER = 0x0014, SPIF_UPDATEINIFILE | SPIF_SENDCHANGE = 0x3
    if (-not [WinCloud.Desktop]::SystemParametersInfo(0x0014, 0, $Path, 0x3)) {
        Write-DesktopLog "SystemParametersInfo failed for $Path (error $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error()))"
        return $false
    }
    Write-DesktopLog "wallpaper applied: $Path"
    return $true
}

function Send-SettingChange {
    param([string]$Area)

    # HWND_BROADCAST = 0xFFFF, WM_SETTINGCHANGE = 0x001A, SMTO_ABORTIFHUNG = 0x0002
    $result = [IntPtr]::Zero
    [void][WinCloud.Desktop]::SendMessageTimeout([IntPtr]0xFFFF, 0x001A, [IntPtr]::Zero, $Area, 0x0002, 5000, [ref]$result)
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-DesktopLog "config not found: $ConfigPath"
    exit 1
}

$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
$rules = @($config.registry | Where-Object { $_ })
if ($rules.Count -eq 0) {
    Write-DesktopLog 'no per-user registry rules in provision.json, nothing to do'
    exit 0
}

$failures = New-Object System.Collections.ArrayList
Write-DesktopLog '=== desktop configuration start ==='

foreach ($entry in $rules) {
    $key = [string]$entry.key
    # Absolute paths are honoured as written; bare rule keys are relative to HKCU. Keeping the
    # branch makes the script usable against a preset that names the root explicitly.
    $path = if ($key -like '*:\*') { $key } else { 'HKCU:\' + $key }
    $type = if ($entry.type) { [string]$entry.type } else { 'dword' }
    # First boot races with the shell: explorer writes the same Explorer\Advanced values as it
    # starts, and one write in the 2026.11.29 test came back UnauthorizedAccessException for that
    # reason (the identical write succeeded immediately afterwards). Retry before reporting.
    $applied = $false
    for ($attempt = 1; $attempt -le 3 -and -not $applied; $attempt++) {
        try {
            if ($entry.name) {
                New-ItemProperty -Path $path -Name ([string]$entry.name) -Value $entry.value -PropertyType $type -Force | Out-Null
            } else {
                Set-ItemProperty -Path $path -Name '(default)' -Value $entry.value -Force | Out-Null
            }
            $applied = $true
        } catch {
            if ($attempt -eq 3) {
                Write-DesktopLog "registry failed: $($entry.name) - $($_.Exception.Message)"
                [void]$failures.Add("registry:$($entry.name)")
            } else {
                Start-Sleep -Milliseconds 200
            }
        }
    }
    if ($applied) { Write-DesktopLog "registry set: $path\$($entry.name)" }
}

$desktop = Get-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue
if ($desktop -and $desktop.WallPaper) {
    if (-not (Set-DesktopWallpaper -Path ([string]$desktop.WallPaper))) {
        # Not fatal: the value is already in the hive, so the next sign-in picks the wallpaper up.
        # A non-interactive session cannot repaint a desktop it does not own (error 1459).
        Write-DesktopLog 'wallpaper not repainted in this session; the registry value takes effect at next sign-in'
    }
}
Send-SettingChange -Area 'ImmersiveColorSet'
Send-SettingChange -Area 'Desktop'

if ($failures.Count -gt 0) {
    Write-DesktopLog "=== desktop configuration finished with failures: $($failures -join ', ') ==="
    exit 1
}
Write-DesktopLog "=== desktop configuration complete ($($rules.Count) values) ==="
exit 0
