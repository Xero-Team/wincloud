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
$edgeExeCandidates = @(
    (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
    (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\Application\msedge.exe')
)

Write-EdgeLog '=== Edge removal start ==='

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-EdgeLog "config not found: $ConfigPath"
    exit 1
}

$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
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

Write-EdgeLog 'Edge removed'
Write-EdgeLog '=== Edge removal complete ==='
exit 0
