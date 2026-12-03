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

$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
if (-not $config.languages) {
    Write-LanguageLog 'no languages section in provision.json, nothing to do'
    exit 0
}

$default = if ($config.languages.default) { [string]$config.languages.default } else { 'en-US' }
$locales = New-Object System.Collections.ArrayList
# 单个 locale 可以覆盖全局能力列表（拉丁语系没有独立的 font 包，只装 Basic）。原来的实现只读
# 全局列表，per-locale 覆盖被静默忽略，于是 fr-FR/de-DE 也会去要 Language.Fonts~~~fr-FR~。
$localeOverrides = @{}
foreach ($entry in @($config.languages.install)) {
    if (-not $entry -or -not $entry.locale) { continue }
    if ($null -ne $entry.enabled -and -not [bool]$entry.enabled) { continue }
    $locale = [string]$entry.locale
    [void]$locales.Add($locale)
    $own = @($entry.capabilities | Where-Object { $_ })
    if ($own.Count -gt 0) { $localeOverrides[$locale] = $own }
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

# On a retry pass - the same machine, after Disable-WindowsUpdate has already run - there is nowhere
# to download from: wuauserv is Start=4 and the AU policies refuse the client. Add-WindowsCapability
# does not fail there, it hangs; one capability sat for over seven minutes on 2026.12.03 and blocked
# every later section of the retry. Detect the state and record the missing packs instead.
if ($installOnline) {
    $wuStart = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\wuauserv' -Name Start -ErrorAction SilentlyContinue).Start
    if ($null -ne $wuStart -and [int]$wuStart -eq 4) {
        Write-LanguageLog 'wuauserv is Start=4 (Windows Update already disabled); not attempting downloads'
        $installOnline = $false
    }
}
$patterns = @('Language.Basic*', 'Language.Handwriting*')
if ($config.languages.PSObject.Properties.Name -contains 'capabilities' -and @($config.languages.capabilities).Count -gt 0) {
    $patterns = @($config.languages.capabilities | Where-Object { $_ })
}
Write-LanguageLog "mode: $(if ($installOnline) { 'install missing packs from Windows Update' } else { 'verify only' })"

# The list comes from the running system rather than from the build report: what matters here is what
# this machine has now, and the capability names include a version suffix that the build does not
# necessarily know.
$capabilities = @(Get-WindowsCapability -Online -ErrorAction SilentlyContinue)
Write-LanguageLog "capabilities on this system: $($capabilities.Count)"

# 缺一个语言的包时，Get-WindowsCapability 里根本没有它的名字——按需功能只有装进镜像、或从源下到
# 本机之后才会被列出来。原实现"先枚举再过滤"，于是 build 2026.11.29 上六个 locale 全部落到
# "no capability for X on this system"，installOnline 一次都没被执行过。真正能触发下载的是用固定
# 名字调 Add-WindowsCapability：Language.Basic~~~<locale>~0.0.1.0 这一族名字在客户端版本上是稳定的。
#
# 只有单段族名走这个规则。字体能力是按文字脚本命名的（Language.Fonts.Hans~~~und-HANS~0.0.1.0），
# 名字里没有可以填 locale 的位置，拼出来的 Language.Fonts.Hans~~~zh-CN~0.0.1.0 根本不存在，
# 让 DISM 去报 0x800f080c 只是把错误推后。这类模式返回 $null，调用方记成明确失败。
function Get-CapabilityName {
    param([Parameter(Mandatory)][string]$Pattern, [Parameter(Mandatory)][string]$Locale)
    $family = $Pattern.TrimEnd('*')
    if ($family -notmatch '^Language\.[A-Za-z]+$') { return $null }
    return '{0}~~~{1}~0.0.1.0' -f $family, $Locale
}

# 同一个判断也决定"按 locale 过滤"还是"按名字匹配"：只有单段族名带 BCP-47 语言段。
function Test-LocaleScoped {
    param([Parameter(Mandatory)][string]$Pattern)
    return ($Pattern.TrimEnd('*') -match '^Language\.[A-Za-z]+$')
}

function Get-CapabilityState {
    param([Parameter(Mandatory)][string]$Name)
    $found = @($capabilities | Where-Object { $_.Name -eq $Name }) | Select-Object -First 1
    if ($found) { return [string]$found.State }
    return 'absent'
}

# 常见失败码的含义，直接写进日志：首启是无人的，事后只有一个日志文件可看。
$capabilityHints = @{
    '0x800f0950' = 'this build has no Features on Demand payload (CBS_E_NO_OPTIONAL_CONTENT_FOUND_FOR_BUILD); install from the FOD ISO at build time'
    '0x800f0954' = 'Windows Update is redirected to a WSUS server by policy'
    '0x800f081f' = 'no source available for this capability'
    '0x800f0906' = 'the payload needs the internet and it is unreachable'
    '0x80240438' = 'Windows Update refused the request; the same image installed this capability on other runs, so this is transient rather than a missing payload'
}

# Windows Update 会直接拒掉一个能力请求（0x80240438）。2026.12.01 那台实测：Jpan 字体与 ko-KR
# Basic 在 15 秒内先后失败，而相邻的 Handwriting 与 Fonts.Kore 各花 15-20 分钟装好了，前一周同一
# 套 preset 的 13 个能力全成功——拒得快、邻居没事，说明是 WU 侧的瞬时拒绝而不是缺 payload，
# 所以按 60 秒间隔再要两次，别让一次瞬时拒绝把首启标记挡掉。
$installAttempts = 3
$installRetryDelaySeconds = 60

foreach ($locale in $locales) {
    $localePatterns = if ($localeOverrides.ContainsKey($locale)) { $localeOverrides[$locale] } else { $patterns }
    $names = New-Object System.Collections.ArrayList
    foreach ($pattern in $localePatterns) {
        # 本机已经列出的名字带真实版本后缀，优先用；没有就按固定名字去要。
        # 注意末尾的 *：能力名是 Language.Basic~~~zh-CN~0.0.1.0，只写到 "~" 的 -like 模式永远
        # 匹配不上；2026.11.29 的首启正是因为这个少写的星号，把六个 locale 全判成"系统上没这个
        # 能力"，而镜像里六个语言的能力其实都在。
        $listed = if (Test-LocaleScoped -Pattern $pattern) {
            @($capabilities | Where-Object { $_.Name -like "*~~~$locale~*" -and $_.Name -like $pattern })
        } else {
            # 字体这类按文字脚本命名的能力不带 locale，按名字匹配即可（它们总能被列出来：
            # 不在本机的会以 NotPresent 出现，payload 在 Windows Update 上）。
            @($capabilities | Where-Object { $_.Name -like $pattern })
        }
        if ($listed.Count -gt 0) {
            foreach ($capability in $listed) { [void]$names.Add([string]$capability.Name) }
            continue
        }
        $constructed = Get-CapabilityName -Pattern $pattern -Locale $locale
        if (-not $constructed) {
            Write-LanguageLog "no capability on this system matches: $pattern ($locale)"
            [void]$failures.Add("language:$pattern/$locale")
            continue
        }
        [void]$names.Add($constructed)
    }

    foreach ($name in $names) {
        $state = Get-CapabilityState -Name $name
        if ($state -eq 'Installed') {
            Write-LanguageLog "already installed: $name"
            continue
        }
        if (-not $installOnline) {
            Write-LanguageLog "missing (install skipped): $name (state: $state)"
            [void]$failures.Add("language:$name")
            continue
        }
        $installed = $false
        for ($attempt = 1; $attempt -le $installAttempts -and -not $installed; $attempt++) {
            try {
                if ($attempt -eq 1) {
                    Write-LanguageLog "installing from Windows Update: $name (state: $state)"
                } else {
                    Write-LanguageLog "  retrying in $installRetryDelaySeconds seconds (attempt $attempt/$installAttempts): $name"
                    Start-Sleep -Seconds $installRetryDelaySeconds
                }
                $result = Add-WindowsCapability -Online -Name $name -ErrorAction Stop
                Write-LanguageLog "install returned: $name restartNeeded=$([string]$result.RestartNeeded)"
                $installed = $true
            } catch {
                $message = $_.Exception.Message
                Write-LanguageLog "install failed: $name - $message"
                $code = ([regex]::Match($message, '0x[0-9a-fA-F]{8}')).Value.ToLowerInvariant()
                if ($code -and $capabilityHints.ContainsKey($code)) {
                    Write-LanguageLog "  hint: $($capabilityHints[$code])"
                }
            }
        }
        if (-not $installed) {
            [void]$failures.Add("language:$name")
            continue
        }
        # 回读，而不是只看 cmdlet 没抛异常。注意 InstallPending 也是成功：实测 build 26100.9457 上
        # Add-WindowsCapability 对 Language.Handwriting~~~ja-JP~0.0.1.0 返回 restartNeeded=False、
        # 状态立刻变成 InstallPending（CBS 在会话内处理完 pending 操作即转为 Installed），这时
        # 判成失败等于把一次成功的安装报成错误。
        $after = Get-WindowsCapability -Online -Name $name -ErrorAction SilentlyContinue
        $stateAfter = if ($after) { [string]$after.State } else { 'absent' }
        Write-LanguageLog "state after install: $name -> $stateAfter"
        if ($stateAfter -notin @('Installed', 'InstallPending')) { [void]$failures.Add("language:$name") }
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
