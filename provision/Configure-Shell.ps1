#Requires -Version 5.1
<#
.SYNOPSIS
    Makes PowerShell 7 the default shell and wires up coreutils, oh-my-posh and system git defaults.
.DESCRIPTION
    Runs at first logon, after winget and the offline installers have put the binaries on disk.
    Everything here is idempotent: the script is expected to be re-run after a failure, so each
    change either replaces its own previous state or is a no-op.

    "Default shell" is not a single setting on Windows, so all the places that decide it are set:

      * machine PATH and App Paths, so pwsh resolves from Run, cmd and other programs
      * OpenSSH Server DefaultShell, when the optional feature is present
      * Windows Terminal defaultProfile, when Terminal is installed

    PowerShell's alias table is deliberately left alone. coreutils ships as a multi-call binary and
    its own documentation warns that shadowing the aliases breaks byte-stream piping; the binaries
    are made reachable, not forced over the built-ins.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$PayloadDir = 'C:\Windows\Setup\Provision\payload',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log'
)

$ErrorActionPreference = 'Continue'

function Write-ConfigLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

function Resolve-Executable {
    param(
        [Parameter(Mandatory)][string]$Name,
        [string[]]$Candidates = @()
    )
    $command = Get-Command $Name -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    foreach ($candidate in $Candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    return $null
}

# Appends a directory to the machine PATH once. Prepending would let coreutils shadow
# System32 utilities such as sort.exe and whoami.exe for every process on the box.
function Add-MachinePathEntry {
    param([Parameter(Mandatory)][string]$Directory)
    $current = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $entries = @($current -split ';' | Where-Object { $_ })
    if ($entries -contains $Directory) {
        Write-ConfigLog "PATH already contains: $Directory"
        return
    }
    $updated = (@($entries) + $Directory) -join ';'
    [Environment]::SetEnvironmentVariable('Path', $updated, 'Machine')
    $env:Path = "$env:Path;$Directory"
    Write-ConfigLog "PATH appended: $Directory"
}

<#
    Windows Terminal stores settings.json as JSONC: the file Microsoft ships is full of // comments.
    ConvertFrom-Json rejects that, so comments and trailing commas are removed first, respecting
    string literals so that a URL inside a profile does not get truncated.
#>
function ConvertFrom-Jsonc {
    param([Parameter(Mandatory)][string]$Text)
    $builder = New-Object System.Text.StringBuilder
    $inString = $false
    $escaped = $false
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $char = $Text[$i]
        if ($inString) {
            [void]$builder.Append($char)
            if ($escaped) { $escaped = $false }
            elseif ($char -eq '\') { $escaped = $true }
            elseif ($char -eq '"') { $inString = $false }
            continue
        }
        if ($char -eq '"') {
            $inString = $true
            [void]$builder.Append($char)
            continue
        }
        if ($char -eq '/' -and $i + 1 -lt $Text.Length -and $Text[$i + 1] -eq '/') {
            while ($i -lt $Text.Length -and $Text[$i] -ne "`n") { $i++ }
            [void]$builder.Append("`n")
            continue
        }
        if ($char -eq '/' -and $i + 1 -lt $Text.Length -and $Text[$i + 1] -eq '*') {
            $i += 2
            while ($i + 1 -lt $Text.Length -and -not ($Text[$i] -eq '*' -and $Text[$i + 1] -eq '/')) { $i++ }
            $i++
            continue
        }
        [void]$builder.Append($char)
    }
    # Trailing commas are legal in JSONC and illegal in JSON.
    $withoutTrailingCommas = [regex]::Replace($builder.ToString(), ',(\s*[}\]])', '$1')
    return ($withoutTrailingCommas | ConvertFrom-Json)
}

function Update-TerminalSettings {
    param(
        [Parameter(Mandatory)][string]$PwshPath,
        [string]$FontFace = ''
    )

    $settingsPath = Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json'
    if (-not (Test-Path -LiteralPath $settingsPath)) {
        Write-ConfigLog 'Windows Terminal settings not found, default profile and font left alone'
        return
    }
    try {
        $settings = ConvertFrom-Jsonc -Text (Get-Content -LiteralPath $settingsPath -Raw -Encoding utf8)
    } catch {
        Write-ConfigLog "Windows Terminal settings could not be parsed, left alone: $($_.Exception.Message)"
        return
    }

    $existing = @($settings.profiles.list) | Where-Object { $_ -and $_.commandline -eq $PwshPath } | Select-Object -First 1
    if ($existing) {
        $guid = $existing.guid
        Write-ConfigLog "Windows Terminal already has a pwsh profile: $guid"
    } else {
        $guid = '{' + [guid]::NewGuid().ToString() + '}'
        $terminalProfile = [pscustomobject]@{
            guid        = $guid
            name        = 'PowerShell 7'
            commandline = $PwshPath
            hidden      = $false
        }
        if (-not $settings.profiles) {
            $settings | Add-Member -NotePropertyName profiles -NotePropertyValue ([pscustomobject]@{ list = @($terminalProfile) })
        } elseif (-not $settings.profiles.list) {
            $settings.profiles | Add-Member -NotePropertyName list -NotePropertyValue @($terminalProfile) -Force
        } else {
            $settings.profiles.list = @($settings.profiles.list) + @($terminalProfile)
        }
        Write-ConfigLog "Windows Terminal profile added: $guid"
    }

    $settings | Add-Member -NotePropertyName defaultProfile -NotePropertyValue $guid -Force

    if ($FontFace) {
        # profiles.defaults applies to every profile, which is as close to "system default
        # terminal font" as Terminal has without editing each profile individually.
        if (-not $settings.profiles) {
            $settings | Add-Member -NotePropertyName profiles -NotePropertyValue ([pscustomobject]@{}) 
        }
        if (-not $settings.profiles.defaults) {
            $settings.profiles | Add-Member -NotePropertyName defaults -NotePropertyValue ([pscustomobject]@{ font = [pscustomobject]@{ face = $FontFace } })
        } elseif (-not $settings.profiles.defaults.font) {
            $settings.profiles.defaults | Add-Member -NotePropertyName font -NotePropertyValue ([pscustomobject]@{ face = $FontFace }) -Force
        } else {
            $settings.profiles.defaults.font | Add-Member -NotePropertyName face -NotePropertyValue $FontFace -Force
        }
        Write-ConfigLog "Windows Terminal font face: $FontFace"
    }

    $settings | ConvertTo-Json -Depth 32 | Set-Content -LiteralPath $settingsPath -Encoding utf8
    Write-ConfigLog "Windows Terminal settings written, default profile $guid"
}

function Register-Coreutils {
    param($ShellConfig)

    $coreutils = Resolve-Executable -Name 'coreutils.exe' -Candidates @(
        'C:\Program Files\coreutils\coreutils.exe',
        'C:\Program Files\Coreutils\coreutils.exe'
    )
    # Inno installs land under Program Files\<AppName>; the folder name has changed between
    # preview builds, so fall back to a search rather than guessing.
    if (-not $coreutils) {
        $hit = Get-ChildItem -Path 'C:\Program Files' -Filter 'coreutils.exe' -Recurse -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($hit) { $coreutils = $hit.FullName }
    }
    if (-not $coreutils) {
        throw 'coreutils.exe not found after winget install'
    }
    Write-ConfigLog "coreutils: $coreutils"

    $directories = @((Split-Path -Parent $coreutils))
    $shimDir = Join-Path (Split-Path -Parent $coreutils) 'shims'
    if (Test-Path -LiteralPath $shimDir) { $directories += $shimDir }
    foreach ($directory in $directories) { Add-MachinePathEntry -Directory $directory }

    $probe = & $coreutils --version 2>&1 | Select-Object -First 1
    Write-ConfigLog "coreutils probe: $probe"

    # coreutils needs PowerShell 7.4+ for its PSReadLine integration; say so at first logon
    # rather than letting it fail silently later.
    if ($ShellConfig -and $ShellConfig.coreutils -and $ShellConfig.coreutils.requirePwsh) {
        $pwsh = Resolve-Executable -Name 'pwsh.exe' -Candidates @('C:\Program Files\PowerShell\7\pwsh.exe')
        if ($pwsh) {
            $version = & $pwsh -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>&1
            Write-ConfigLog "pwsh version for coreutils integration: $version"
        }
    }
    return $coreutils
}

function Register-WhichShim {
    param([string]$Directory = 'C:\Program Files\wincloud\bin')

    # `which` is not a coreutils utility (GNU coreutils never had one; Debian ships it in
    # debianutils), so installing uutils' coreutils does not make `which git` work. where.exe
    # is part of Windows and answers the same question, so the shim is one line. A .cmd file
    # resolves from cmd, PowerShell and any other process that searches PATH.
    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $shim = Join-Path $Directory 'which.cmd'
    $content = "@echo off`r`nwhere %*`r`n"
    $existing = if (Test-Path -LiteralPath $shim) { Get-Content -LiteralPath $shim -Raw } else { '' }
    if ($existing -ne $content) {
        Set-Content -LiteralPath $shim -Value $content -Encoding ascii -NoNewline
        Write-ConfigLog "which shim written: $shim"
    } else {
        Write-ConfigLog "which shim already present: $shim"
    }
    Add-MachinePathEntry -Directory $Directory
    return $shim
}

function Register-OhMyPosh {
    param($ShellConfig, [string]$PwshPath)

    $posh = Resolve-Executable -Name 'oh-my-posh.exe' -Candidates @(
        'C:\Program Files\oh-my-posh\bin\oh-my-posh.exe'
    )
    if (-not $posh) { throw 'oh-my-posh.exe not found after winget install' }
    Write-ConfigLog "oh-my-posh: $posh"

    # Theme locations differ by packaging: MSI/zip publish POSH_THEMES_PATH and keep themes next to
    # the binary, while the MSIX package (what winget installs now) publishes no variable at all and
    # ships themes inside C:\Program Files\WindowsApps\<package>\themes. The exe itself is reached
    # through the WindowsApps alias, so its own path says nothing about where the package lives.
    $themeCandidates = New-Object System.Collections.ArrayList
    if ($env:POSH_THEMES_PATH) { [void]$themeCandidates.Add($env:POSH_THEMES_PATH) }
    [void]$themeCandidates.Add((Join-Path (Split-Path -Parent $posh) 'themes'))
    [void]$themeCandidates.Add((Join-Path (Split-Path -Parent (Split-Path -Parent $posh)) 'themes'))
    [void]$themeCandidates.Add('C:\Program Files\oh-my-posh\themes')
    $appx = Get-AppxPackage -Name 'ohmyposh.cli' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($appx -and $appx.InstallLocation) {
        [void]$themeCandidates.Add((Join-Path $appx.InstallLocation 'themes'))
    }
    $themesPath = @($themeCandidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) | Select-Object -First 1
    if ($themesPath) {
        Write-ConfigLog "oh-my-posh themes: $themesPath"
    } else {
        Write-ConfigLog "oh-my-posh themes directory not found (looked in: $($themeCandidates -join '; '))"
    }

    $themeName = if ($ShellConfig.ohMyPosh -and $ShellConfig.ohMyPosh.theme) { [string]$ShellConfig.ohMyPosh.theme } else { 'jandedobbeleer.omp.json' }
    $themePath = ''
    if (Test-Path -LiteralPath $themeName) {
        $themePath = $themeName
    } elseif ($themesPath -and (Test-Path -LiteralPath (Join-Path $themesPath $themeName))) {
        $themePath = Join-Path $themesPath $themeName
    }

    # Without --config oh-my-posh loads its own default theme, which is the same
    # jandedobbeleer.omp.json the preset asks for. Failing the whole shell step because a packaging
    # change moved a JSON file would cost the prompt for no reason, so the fallback is used and
    # logged instead.
    $initArguments = if ($themePath) { "--config '$themePath'" } else { '' }
    if ($themePath) {
        Write-ConfigLog "oh-my-posh theme: $themePath"
    } else {
        Write-ConfigLog "oh-my-posh theme '$themeName' not found, falling back to the built-in default"
    }

    # The prompt goes into the provisioning user's pwsh profile. $PSHOME is the wrong place on both
    # hosts this script can run under: first boot runs in Windows PowerShell 5.1, whose all-users
    # profile is loaded under the Restricted policy and only produced "running scripts is disabled"
    # at every launch (measured on 2026.11.30.21), and pwsh 7 never reads that file. pwsh 7's own
    # AllUsersAllHosts lives inside the MSIX package directory and rejects writes ("Access to the
    # path ... is denied", measured), so the per-user profile is the only one that actually loads.
    # The block stays delimited so a re-run replaces it instead of stacking duplicates.
    $profilePath = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell\profile.ps1'
    $begin = '# >>> wincloud oh-my-posh >>>'
    $end = '# <<< wincloud oh-my-posh <<<'
    $profileDir = Split-Path -Parent $profilePath
    if (-not (Test-Path -LiteralPath $profileDir)) {
        New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
    }
    # utf8 matches how the block is written below; reading it as ANSI would turn the BOM into
    # stray characters and duplicate them on every re-run.
    $existing = if (Test-Path -LiteralPath $profilePath) { Get-Content -LiteralPath $profilePath -Raw -Encoding utf8 } else { '' }
    if ($existing -match [regex]::Escape($begin)) {
        $existing = [regex]::Replace($existing, "(?s)$([regex]::Escape($begin)).*?$([regex]::Escape($end))", '').TrimEnd() + "`r`n"
    }
    $block = @(
        $begin,
        '# Interactive shells only: a prompt must never slow down or break a script.',
        "if ([Environment]::UserInteractive -and `$Host.Name -eq 'ConsoleHost') {",
        "    if (Test-Path '$posh') {",
        "        (& '$posh' init pwsh $initArguments) | Invoke-Expression",
        '    }',
        '}',
        $end
    ) -join "`r`n"
    Set-Content -LiteralPath $profilePath -Value ($existing + $block + "`r`n") -Encoding utf8
    Write-ConfigLog "pwsh profile written: $profilePath"

    # Older builds wrote the same block into the Windows PowerShell all-users profile. Strip it so a
    # machine that already booted once stops printing the execution-policy error, and drop the file
    # when nothing else was in it.
    $legacyProfile = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\profile.ps1'
    if (Test-Path -LiteralPath $legacyProfile) {
        $legacy = Get-Content -LiteralPath $legacyProfile -Raw -Encoding utf8
        if ($legacy -match [regex]::Escape($begin)) {
            $stripped = [regex]::Replace($legacy, "(?s)$([regex]::Escape($begin)).*?$([regex]::Escape($end))", '').Trim()
            if ([string]::IsNullOrWhiteSpace($stripped)) {
                Remove-Item -LiteralPath $legacyProfile -Force
                Write-ConfigLog "removed the stale block from $legacyProfile (nothing else was in the file)"
            } else {
                Set-Content -LiteralPath $legacyProfile -Value ($stripped + "`r`n") -Encoding utf8
                Write-ConfigLog "removed the stale oh-my-posh block from $legacyProfile"
            }
        }
    }

    # A Nerd Font is required for the glyphs in most themes; the font itself is installed
    # separately because it is a machine-wide binary payload, not a setting.
    Write-ConfigLog 'note: themes using Nerd Font glyphs need a Nerd Font installed for correct rendering'

    return $posh
}

function Register-Fonts {
    param(
        $FontRecords,
        [Parameter(Mandatory)][string]$PayloadDir,
        [string]$Face = ''
    )

    $records = @($FontRecords | Where-Object { $_ })
    if ($records.Count -eq 0) {
        Write-ConfigLog 'no fonts configured, skipping'
        return
    }

    $fontSourceDir = Join-Path $PayloadDir 'fonts'
    if (-not (Test-Path -LiteralPath $fontSourceDir)) { throw "font payload directory missing: $fontSourceDir" }
    Write-ConfigLog "font payload: $fontSourceDir"

    $registryPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts'

    function Test-FontRegistered {
        param([string]$FileName)
        $properties = (Get-ItemProperty -Path $registryPath -ErrorAction SilentlyContinue).PSObject.Properties
        foreach ($property in $properties) {
            if ($property.Name -like 'PS*') { continue }
            if ([string]$property.Value -eq $FileName) { return $true }
        }
        return $false
    }

    # Shell.Application's CopyHere installs the font and registers it in one step. It runs
    # asynchronously, hence the wait; if it does not land, copying the file and writing the
    # registry value by hand is the documented fallback and takes effect on next boot.
    $shellApp = $null
    try { $shellApp = New-Object -ComObject Shell.Application } catch { Write-ConfigLog 'Shell.Application unavailable, will use direct copy' }

    foreach ($record in $records) {
        foreach ($fileName in @($record.files)) {
            $source = Join-Path $fontSourceDir $fileName
            if (-not (Test-Path -LiteralPath $source)) { throw "font file missing from payload: $fileName" }
            if (Test-FontRegistered -FileName $fileName) {
                Write-ConfigLog "font already registered: $fileName"
                continue
            }

            $copied = $false
            if ($shellApp) {
                try {
                    $fontsFolder = $shellApp.Namespace(0x14)
                    $fontsFolder.CopyHere($source, 0x14)
                    for ($wait = 0; $wait -lt 20 -and -not $copied; $wait++) {
                        Start-Sleep -Milliseconds 500
                        $copied = Test-FontRegistered -FileName $fileName
                    }
                } catch {
                    Write-ConfigLog "CopyHere failed for $fileName : $($_.Exception.Message)"
                }
            }

            if (-not $copied) {
                $destination = Join-Path $env:SystemRoot "Fonts\$fileName"
                Copy-Item -LiteralPath $source -Destination $destination -Force
                $valueName = ($fileName -replace '\.(ttf|otf)$', '') -replace '-', ' '
                New-ItemProperty -Path $registryPath -Name "$valueName (TrueType)" -Value $fileName -PropertyType String -Force | Out-Null
                Write-ConfigLog "font installed by direct copy (active after next boot): $fileName"
            } else {
                Write-ConfigLog "font installed: $fileName"
            }
        }
    }

    if ($Face) {
        # Classic conhost keeps its default font per user; Terminal picks its own up from settings.
        if (-not (Test-Path -LiteralPath 'HKCU:\Console')) { New-Item -Path 'HKCU:\Console' -Force | Out-Null }
        Set-ItemProperty -LiteralPath 'HKCU:\Console' -Name 'FaceName' -Value $Face -Force
        Write-ConfigLog "console default font face: $Face"
    }
}

function Set-GitSystemDefaults {
    param($ShellConfig)

    $git = Resolve-Executable -Name 'git.exe' -Candidates @('C:\Program Files\Git\cmd\git.exe')
    if (-not $git) { throw 'git.exe not found after winget install' }
    Write-ConfigLog "git: $git"

    $defaults = if ($ShellConfig -and $ShellConfig.git) { $ShellConfig.git } else { $null }
    if (-not $defaults) {
        Write-ConfigLog 'no git defaults in preset, nothing to set'
        return $git
    }

    foreach ($key in @($defaults.PSObject.Properties.Name)) {
        $value = [string]$defaults.$key
        if (-not $value) { continue }
        $output = & $git config --system $key $value 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-ConfigLog "git config failed: $key = $value ($($output -join ' '))"
        } else {
            Write-ConfigLog "git --system $key = $value"
        }
    }

    $systemConfig = & $git config --system --list 2>&1
    ($systemConfig | Select-Object -First 20) | ForEach-Object { Write-ConfigLog "  system: $_" }
    return $git
}

function Test-YaziRequested {
    param($Config)

    # The yazi step only makes sense when the build actually installs yazi; the winget list is the
    # switch for that, so it is read here instead of duplicating a second toggle.
    foreach ($entry in @($Config.winget | Where-Object { $_ })) {
        $id = if ($entry -is [string]) { [string]$entry } else { [string]$entry.id }
        if ($id -eq 'sxyazi.yazi') { return $true }
    }
    return $false
}

function Set-YaziFileOne {
    # yazi detects MIME types by running file(1). Its Windows documentation accepts exactly one
    # source: the file.exe that ships with Git for Windows, because it handles Unicode file names
    # and supports the arguments yazi passes. YAZI_FILE_ONE names that executable.
    #
    # It is a variable rather than a PATH entry on purpose: Git's usr\bin carries a full MSYS
    # toolchain, and appending it to the machine PATH would change which executable an unqualified
    # command resolves to for every process on the box.
    $fileOne = Resolve-Executable -Name 'file.exe' -Candidates @('C:\Program Files\Git\usr\bin\file.exe')
    if (-not $fileOne) {
        throw 'file.exe not found; yazi needs the copy that ships with Git for Windows'
    }

    $current = [Environment]::GetEnvironmentVariable('YAZI_FILE_ONE', 'Machine')
    if ($current -ne $fileOne) {
        [Environment]::SetEnvironmentVariable('YAZI_FILE_ONE', $fileOne, 'Machine')
        Write-ConfigLog "YAZI_FILE_ONE set: $fileOne"
    } else {
        Write-ConfigLog "YAZI_FILE_ONE already set: $current"
    }
    $env:YAZI_FILE_ONE = $fileOne

    # Write and readback are two different facts; the variable is only useful if it is the second.
    $readBack = [Environment]::GetEnvironmentVariable('YAZI_FILE_ONE', 'Machine')
    if ($readBack -ne $fileOne) { throw "YAZI_FILE_ONE read back as '$readBack'" }

    # file.exe loads libmagic next to itself, so a wrong (or half-moved) copy can exist and still
    # refuse to run. One probe settles it, the same way the coreutils step probes --version.
    $probe = & $fileOne --version 2>&1 | Select-Object -First 1
    Write-ConfigLog "file(1) probe: $probe"
    return $fileOne
}

# ---- main ---------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-ConfigLog "config not found: $ConfigPath"
    exit 1
}

$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
$shell = $config.shell
if (-not $shell) {
    Write-ConfigLog 'no shell section in provision.json, nothing to configure'
    exit 0
}

Write-ConfigLog '=== shell configuration start ==='

$failures = New-Object System.Collections.ArrayList

$pwshPath = Resolve-Executable -Name 'pwsh.exe' -Candidates @('C:\Program Files\PowerShell\7\pwsh.exe')
if (-not $pwshPath) {
    Write-ConfigLog 'pwsh.exe not found; PowerShell 7 must be installed before this step'
    [void]$failures.Add('pwsh:missing')
} else {
    Write-ConfigLog "pwsh: $pwshPath"
    Write-ConfigLog "pwsh version: $((& $pwshPath -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>&1) -join ' ')"

    try {
        Add-MachinePathEntry -Directory (Split-Path -Parent $pwshPath)

        $appPaths = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\pwsh.exe'
        if (-not (Test-Path -LiteralPath $appPaths)) { New-Item -Path $appPaths -Force | Out-Null }
        Set-ItemProperty -LiteralPath $appPaths -Name '(default)' -Value $pwshPath -Force
        Write-ConfigLog "App Paths registered: $appPaths"
    } catch {
        Write-ConfigLog "pwsh registration failed: $($_.Exception.Message)"
        [void]$failures.Add('pwsh:registration')
    }

    # OpenSSH Server reads DefaultShell from this key; absent when the feature is not enabled.
    try {
        if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\OpenSSH') {
            Set-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\OpenSSH' -Name 'DefaultShell' -Value $pwshPath -Force
            Write-ConfigLog "OpenSSH DefaultShell set to $pwshPath"
        } else {
            Write-ConfigLog 'OpenSSH Server not installed, DefaultShell skipped'
        }
    } catch {
        Write-ConfigLog "OpenSSH DefaultShell failed: $($_.Exception.Message)"
        [void]$failures.Add('openssh:defaultshell')
    }
}

# Fonts first: Terminal is configured to reference a face name, so the face has to exist.
$fontFace = ''
if ($config.fonts) {
    try {
        Register-Fonts -FontRecords @($config.fonts) -PayloadDir $PayloadDir -Face ([string](@($config.fonts)[0].face))
        $fontFace = [string](@($config.fonts)[0].face)
    } catch {
        Write-ConfigLog "font installation failed: $($_.Exception.Message)"
        [void]$failures.Add('fonts')
    }
}

if ($pwshPath) {
    try {
        Update-TerminalSettings -PwshPath $pwshPath -FontFace $fontFace
    } catch {
        Write-ConfigLog "Windows Terminal settings failed: $($_.Exception.Message)"
        [void]$failures.Add('terminal')
    }
}

if ($shell.coreutils) {
    try { $null = Register-Coreutils -ShellConfig $shell } catch {
        Write-ConfigLog "coreutils setup failed: $($_.Exception.Message)"
        [void]$failures.Add('coreutils')
    }
}

try { $null = Register-WhichShim } catch {
    Write-ConfigLog "which shim failed: $($_.Exception.Message)"
    [void]$failures.Add('which')
}

if ($shell.ohMyPosh) {
    try { $null = Register-OhMyPosh -ShellConfig $shell -PwshPath $pwshPath } catch {
        Write-ConfigLog "oh-my-posh setup failed: $($_.Exception.Message)"
        [void]$failures.Add('ohmyposh')
    }
}

if ($shell.git) {
    try { $null = Set-GitSystemDefaults -ShellConfig $shell } catch {
        Write-ConfigLog "git setup failed: $($_.Exception.Message)"
        [void]$failures.Add('git')
    }
}

# After git: the file(1) yazi is pointed at lives inside the Git install.
if (Test-YaziRequested -Config $config) {
    try { $null = Set-YaziFileOne } catch {
        Write-ConfigLog "yazi file(1) setup failed: $($_.Exception.Message)"
        [void]$failures.Add('yazi:file-one')
    }
}

if ($failures.Count -eq 0) {
    Write-ConfigLog '=== shell configuration complete ==='
    exit 0
}
Write-ConfigLog "=== shell configuration finished with $($failures.Count) failure(s): $($failures -join ', ') ==="
exit 1
