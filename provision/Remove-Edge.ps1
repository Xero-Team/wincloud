#Requires -Version 5.1
<#
.SYNOPSIS
    Removes Microsoft Edge at first logon using the EdgeRemover release script.
.DESCRIPTION
    Edge is not something DISM can drop from the offline image: it is installed by its own
    setup.exe, and the supported way to remove it is to drive that same setup.exe. EdgeRemover
    (he3als/EdgeRemover) does exactly that and falls back through the other install methods; the
    image carries a pinned copy of its release script rather than reimplementing the uninstall.

    Switches used, all documented in the tool's own help:

      -UninstallEdge    run Edge's uninstaller, no leftovers
      -RemoveEdgeData   drop the Edge user data directory as well; this image has no profile to keep
      -NonInteractive   no TUI, no Read-Host, exit code only

    The tool is invoked in a child PowerShell process on purpose: -NonInteractive makes it call
    `exit` when it finishes, which would end this script before it could log or verify anything.

    The WebView2 Runtime is a separate product with its own lifecycle; it is installed by the
    winget step and must not be removed here.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = 'C:\Windows\Setup\Provision\provision.json',
    [string]$LogPath = 'C:\Windows\Logs\Provision.log'
)

$ErrorActionPreference = 'Continue'

function Write-EdgeLog {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogPath -Value $line -Encoding utf8
}

# The path Edge's own installer uses for a machine-wide install. A per-user install lands under
# %LOCALAPPDATA%; both are checked, because "not found in one place" is not "removed".
#
# Removal is judged by the product's registration, not by a single executable path. On build
# 2026.11.29 Edge had already migrated to the shared-core layout: the app directory was gone, yet
# C:\Program Files (x86)\Microsoft\EdgeCore\<version>\msedge.exe still sat on disk. That copy is the
# payload the WebView2 runtime hard-links to (same file IDs as
# EdgeWebView\Application\<version>\msedge.dll), so it must stay - it belongs to the runtime, not to
# the browser - and a path check alone cannot tell the two apart.
$edgeExeCandidates = @(
    (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
    (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\Application\msedge.exe')
)

# Every place Edge registers itself as an installed product.
$edgeRegistrations = @{
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}' = 'Edge Stable update client'
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Edge\BLBeacon' = 'Edge beacon (version reporting)'
    'HKLM:\SOFTWARE\Classes\microsoft-edge' = 'microsoft-edge protocol handler'
}

Write-EdgeLog '=== Edge removal start ==='

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-EdgeLog "config not found: $ConfigPath"
    exit 1
}

$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json
if (-not $config.edge -or $config.edge.remove -ne $true) {
    Write-EdgeLog 'edge removal not configured, nothing to do'
    exit 0
}

$script = [string]$config.edge.script
if (-not $script -or -not (Test-Path -LiteralPath $script)) {
    Write-EdgeLog "EdgeRemover script missing from payload: $script"
    exit 1
}

# The payload was hash-checked at build time; re-checking here proves the bytes on disk are the
# ones the report claims, not something that changed between servicing and first logon.
$pinned = [string]$config.edge.sha256
if ($pinned) {
    $actual = (Get-FileHash -LiteralPath $script -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $pinned.ToLowerInvariant()) {
        Write-EdgeLog "hash mismatch for ${script}: expected $pinned, got $actual"
        exit 1
    }
    Write-EdgeLog "hash verified: $script"
}

$powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$arguments = @(
    '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script,
    '-UninstallEdge', '-RemoveEdgeData', '-NonInteractive'
)
Write-EdgeLog "run: $script -UninstallEdge -RemoveEdgeData -NonInteractive"

$output = & $powershell @arguments 2>&1
$code = $LASTEXITCODE
$output | ForEach-Object { Write-EdgeLog "  $_" }

if ($code -ne 0) {
    Write-EdgeLog "EdgeRemover exited with code $code"
    exit 1
}

$remaining = @($edgeExeCandidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
if ($remaining.Count -gt 0) {
    Write-EdgeLog "Edge still present after removal: $($remaining -join ', ')"
    exit 1
}

# The registration check is the authoritative one: an Edge install that renamed its directories or
# moved to the shared core keeps these keys, and their absence is what "not installed" means.
$registeredApplications = Get-ItemProperty -Path 'HKLM:\SOFTWARE\RegisteredApplications' -ErrorAction SilentlyContinue
$stillRegistered = New-Object System.Collections.ArrayList
foreach ($key in $edgeRegistrations.Keys) {
    if (Test-Path -LiteralPath $key) { [void]$stillRegistered.Add("$($edgeRegistrations[$key]) ($key)") }
}
if ($registeredApplications -and @($registeredApplications.PSObject.Properties.Name) -contains 'Microsoft Edge') {
    [void]$stillRegistered.Add('RegisteredApplications\Microsoft Edge')
}
if ($stillRegistered.Count -gt 0) {
    Write-EdgeLog "Edge is still registered: $($stillRegistered -join ', ')"
    exit 1
}

# The shared core belongs to WebView2 once the browser is gone; say so instead of leaving a 1.5 GB
# directory that looks like a failed removal.
foreach ($shared in @(
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\EdgeCore'),
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\EdgeWebView'))) {
    if (Test-Path -LiteralPath $shared) {
        Write-EdgeLog "kept (WebView2 runtime payload): $shared"
    }
}
$shortcuts = @(
    (Join-Path $env:Public 'Desktop\Microsoft Edge.lnk'),
    (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Microsoft Edge.lnk')
)
foreach ($shortcut in $shortcuts) {
    if (Test-Path -LiteralPath $shortcut) {
        Remove-Item -LiteralPath $shortcut -Force -ErrorAction SilentlyContinue
        Write-EdgeLog "removed leftover shortcut: $shortcut"
    }
}

Write-EdgeLog 'Edge removed'
Write-EdgeLog '=== Edge removal complete ==='
exit 0
