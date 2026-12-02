# Local harness for provision/Configure-Shell.ps1 pure logic and the shell preset section.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'scripts/lib/Common.psm1') -Force

# Pull the real function out of the script instead of re-implementing it.
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $repo 'provision/Configure-Shell.ps1'), [ref]$null, [ref]$null)
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    if ($fn.Name -eq 'ConvertFrom-Jsonc') { . ([scriptblock]::Create($fn.Extent.Text)) }
}

# ---- JSONC sanitizer ---------------------------------------------------------------
$jsonc = @'
{
    // This is the shape Windows Terminal ships.
    "$help": "https://aka.ms/terminal-documentation",
    "defaultProfile": "{11111111-1111-1111-1111-111111111111}",
    /* block comment
       spanning lines */
    "profiles": {
        "list": [
            {
                "guid": "{11111111-1111-1111-1111-111111111111}",
                "name": "Windows PowerShell", // inline comment
                "commandline": "powershell.exe",
            },
            {
                "guid": "{22222222-2222-2222-2222-222222222222}",
                "name": "PowerShell 7",
                "commandline": "C:\\Program Files\\PowerShell\\7\\pwsh.exe",
            },
        ]
    },
    "schemes": [],
}
'@

$parsed = ConvertFrom-Jsonc -Text $jsonc
Write-Host "defaultProfile: $($parsed.defaultProfile)"
Write-Host "profiles: $(@($parsed.profiles.list).Count)"
Write-Host "help url survived: $($parsed.'$help')"

if ($parsed.'$help' -ne 'https://aka.ms/terminal-documentation') { throw 'comment stripper damaged a URL literal' }
if (@($parsed.profiles.list).Count -ne 2) { throw 'trailing-comma removal broke the profiles array' }
if ($parsed.profiles.list[1].commandline -ne 'C:\Program Files\PowerShell\7\pwsh.exe') {
    throw 'backslash escaping in the path was altered'
}
if ($parsed.defaultProfile -ne '{11111111-1111-1111-1111-111111111111}') { throw 'defaultProfile lost' }

# A string containing "//" must not be treated as a comment start.
$edge = @'
{ "path": "C://temp//x", "n": 1 }
'@
$edgeParsed = ConvertFrom-Jsonc -Text $edge
if ($edgeParsed.path -ne 'C://temp//x') { throw 'double slash inside a string was stripped' }
Write-Host 'JSONC sanitizer OK'

# ---- git defaults iteration ---------------------------------------------------------
# Configure-Shell reads provision.json, so the git section arrives as a PSCustomObject whose
# property names contain dots. This is how the loop resolves them.
$json = @'
{"git":{"init.defaultBranch":"main","core.autocrlf":"false","credential.helper":"manager"}}
'@
$gitSection = ($json | ConvertFrom-Json).git
$pairs = @()
foreach ($key in @($gitSection.PSObject.Properties.Name)) {
    $pairs += ('{0}={1}' -f $key, [string]$gitSection.$key)
}
Write-Host "git keys: $($pairs -join ' ')"
if ($pairs -notcontains 'init.defaultBranch=main') { throw 'dot-named key not resolved' }
if ($pairs -notcontains 'core.autocrlf=false') { throw 'boolean-ish value not stringified' }

# ---- preset shell section -----------------------------------------------------------
$preset = Read-Preset -Path (Join-Path $repo 'presets/pro.yaml')
$shell = $preset['provision']['shell']
Write-Host "defaultShell: $($shell['defaultShell'])"
Write-Host "omp theme:    $($shell['ohMyPosh']['theme'])"
$gitKeys = @($shell['git'].Keys)
Write-Host "git defaults: $($gitKeys -join ', ')"
if ($shell['defaultShell'] -ne 'pwsh') { throw 'defaultShell is not pwsh' }
if ($gitKeys.Count -eq 0) { throw 'git defaults missing from preset' }
if ($gitKeys -notcontains 'core.autocrlf') { throw 'expected git default missing' }
foreach ($key in $gitKeys) {
    if ($shell['git'][$key] -isnot [string]) { throw "git default '$key' is not a string: $($shell['git'][$key].GetType())" }
}

# ---- winget ordering ----------------------------------------------------------------
# An entry is either the manifest id or an object carrying install options, so compare ids.
$wingetEntries = @($preset['provision']['winget'] | Where-Object { $_ })
$winget = @($wingetEntries | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_['id'] } })
Write-Host "winget order: $($winget -join ' -> ')"
if ($winget[0] -ne 'Microsoft.PowerShell') { throw 'PowerShell must be installed first: coreutils needs pwsh 7.4+' }
foreach ($required in @('Microsoft.Coreutils', 'Git.Git', 'JanDeDobbeleer.OhMyPosh')) {
    if ($winget -notcontains $required) { throw "missing winget package: $required" }
}
foreach ($id in $winget) {
    if (-not $id) { throw 'winget entry without an id' }
}

# ---- browser packages ----------------------------------------------------------------
# Edge is removed at first logon, so the WebView2 runtime and the replacement browser both have to
# come from winget; neither is part of the Windows image.
foreach ($required in @('Microsoft.EdgeWebView2Runtime', 'Alex313031.Thorium')) {
    if ($winget -notcontains $required) { throw "missing browser package: $required" }
}
$edgeIndex = [array]::IndexOf([object[]]$winget, 'Microsoft.EdgeWebView2Runtime')
$thoriumIndex = [array]::IndexOf([object[]]$winget, 'Alex313031.Thorium')
if ($edgeIndex -gt $thoriumIndex) { throw 'WebView2 runtime should be installed before the browser' }
Write-Host "browser: webview2 at $edgeIndex, thorium at $thoriumIndex"

# ---- .NET runtimes -------------------------------------------------------------------
# Microsoft's support policy (updated 2026-11-10) lists only .NET 10 (LTS) and .NET 11 (STS) as
# supported; 8 and 9 ended support that day. Desktop Runtime covers WinForms/WPF, ASP.NET Core
# Runtime covers web apps, and both carry the base runtime, so the bare Runtime packages are not
# listed separately.
foreach ($required in @(
        'Microsoft.DotNet.DesktopRuntime.10', 'Microsoft.DotNet.AspNetCore.10',
        'Microsoft.DotNet.DesktopRuntime.11', 'Microsoft.DotNet.AspNetCore.11')) {
    if ($winget -notcontains $required) { throw "missing .NET runtime: $required" }
}
$outOfSupport = @($winget | Where-Object { $_ -match '^Microsoft\.DotNet\.(DesktopRuntime|AspNetCore|Runtime)\.[89]$' })
if ($outOfSupport.Count -gt 0) {
    throw "preset installs out-of-support .NET runtimes: $($outOfSupport -join ', ')"
}
Write-Host "dotnet runtimes: $(($winget | Where-Object { $_ -like 'Microsoft.DotNet.*' }) -join ', ')"

# ---- CLI tools -----------------------------------------------------------------------
# yazi plus the tools its Windows documentation lists for the features it shells out to. The set
# is deliberately the "complete dependency" one: a yazi without fd/rg/fzf/zoxide still opens, but
# the search, jump and preview actions it advertises do nothing. 7zip.7zip is already above and
# covers archive preview, and file(1) comes from Git rather than from a package.
$cliTools = @(
    'sxyazi.yazi', 'sharkdp.fd', 'BurntSushi.ripgrep.MSVC', 'junegunn.fzf',
    'ajeetdsouza.zoxide', 'JesseDuffield.lazygit', 'Gyan.FFmpeg', 'shinchiro.mpv')
foreach ($required in $cliTools) {
    if ($winget -notcontains $required) { throw "missing CLI tool: $required" }
}

# ---- toolset -------------------------------------------------------------------------
# The everyday command-line set, selected from Omarchy's baseline the way that list selects it:
# the tools a person reaches for before opening a GUI. Only entries with a winget manifest that do
# not shadow a Windows built-in belong here.
$toolset = @(
    'sharkdp.bat', 'eza-community.eza', 'aristocratos.btop4win', 'jqlang.jq', 'MikeFarah.yq',
    'dbrgn.tealdeer', 'charmbracelet.glow', 'dandavison.delta', 'Fastfetch-cli.Fastfetch',
    'yt-dlp.yt-dlp')
foreach ($required in $toolset) {
    if ($winget -notcontains $required) { throw "missing toolset package: $required" }
}
# Two entries from Omarchy's list are deliberately absent, and each has a reason that would be lost
# if someone "completed" the set: starship duplicates oh-my-posh, and nvim is a personal editor
# choice that VSCode already covers. tmux has no upstream Windows build.
foreach ($excluded in @('starship.starship', 'Neovim.Neovim')) {
    if ($winget -contains $excluded) {
        throw "$excluded was added to the toolset, but it duplicates what the shell section already does"
    }
}
Write-Host "toolset: $($toolset -join ', ')"
foreach ($required in @('Git.Git', '7zip.7zip')) {
    if ($winget -notcontains $required) { throw "CLI tools need $required, which is not installed" }
}
Write-Host "cli tools: $($cliTools -join ', ')"

# ---- which shim ----------------------------------------------------------------------
# uutils coreutils does not implement `which`; the shell step has to provide it or the promised
# `which git` keeps failing. Assert the shim is generated, delegates to where.exe, and is called.
$shellScript = Get-Content -LiteralPath (Join-Path $repo 'provision/Configure-Shell.ps1') -Raw
if ($shellScript -notmatch 'function Register-WhichShim') { throw 'Configure-Shell has no which shim' }
if ($shellScript -notmatch 'which\.cmd') { throw 'which shim is not written as a .cmd file' }
if ($shellScript -notmatch 'where %\*') { throw 'which shim does not delegate to where.exe' }
$callMatch = [regex]::Match($shellScript, '(?m)^try \{ \$\S+ = Register-WhichShim \} catch')
if (-not $callMatch.Success) { throw 'which shim is never called from the shell step' }
Write-Host 'which shim: which.cmd -> where.exe, directory appended to machine PATH'

# ---- yazi file(1) wiring --------------------------------------------------------------
# yazi finds its MIME helper through YAZI_FILE_ONE, not PATH. Pointing it at Git's file.exe is what
# yazi's Windows documentation asks for; putting Git's usr\bin on PATH instead would hand every
# process an MSYS toolchain that shadows Windows utilities.
if ($shellScript -notmatch 'function Set-YaziFileOne') { throw 'Configure-Shell never wires YAZI_FILE_ONE' }
if ($shellScript -notmatch 'YAZI_FILE_ONE') { throw 'Set-YaziFileOne does not set YAZI_FILE_ONE' }
if ($shellScript -notmatch 'Git\\usr\\bin\\file\.exe') {
    throw 'YAZI_FILE_ONE does not point at Git for Windows file.exe'
}
if ($shellScript -match 'Add-MachinePathEntry[^\r\n]*usr\\bin') {
    throw "Git's usr\bin must not be appended to the machine PATH"
}
if ($shellScript -notmatch 'Set-YaziFileOne \} catch') { throw 'Set-YaziFileOne is never called from the shell step' }
if ($shellScript -notmatch 'Test-YaziRequested') { throw 'the yazi step is not gated on yazi being installed' }
Write-Host "yazi: YAZI_FILE_ONE -> Git usr\bin\file.exe, no PATH change"

# ---- oh-my-posh profile target ---------------------------------------------------------
# $PSHOME is the wrong file on both hosts this script can run under: first boot runs in Windows
# PowerShell 5.1, whose all-users profile loads under the Restricted policy and only printed
# "profile.ps1 cannot be loaded because running scripts is disabled" at every launch (measured on
# 2026.11.30.21), while pwsh 7 never reads it - and pwsh 7's own AllUsersAllHosts sits inside the
# MSIX package directory, where writes are denied. Assert the block goes to the per-user pwsh
# profile and that a stale copy left by an older build is removed.
# Comments may mention $PSHOME to explain why it is wrong; no code line may use it.
$shellCode = (@($shellScript -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
if ($shellCode -match '\$PSHOME') {
    throw 'Configure-Shell still targets $PSHOME, which errors out under 5.1 and is read-only for pwsh'
}
if ($shellScript -notmatch "GetFolderPath\('MyDocuments'\)") {
    throw 'the oh-my-posh block is not written to the per-user Documents profile'
}
if ($shellScript -notmatch 'WindowsPowerShell\\v1\.0') {
    throw 'the stale 5.1 all-users profile block is never cleaned up'
}
Write-Host 'oh-my-posh: per-user pwsh profile, stale 5.1 block removed'

Write-Host "`nALL SHELL CHECKS PASSED"
