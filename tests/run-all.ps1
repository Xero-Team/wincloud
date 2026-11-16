#Requires -Version 5.1
<#
.SYNOPSIS
    Runs every *.tests.ps1 in this directory and reports a single exit code.
.DESCRIPTION
    Each test runs in its own pwsh process: they set strict mode and install things into the
    session, and one failing test should not leave the next one in a strange state.

    Set WINCLOUD_TEST_CACHE to a directory containing msys2-installer.exe and maple-nf.zip to have
    the pinned hashes cross-checked against the real release assets. Without it those two
    assertions report that they were skipped instead of failing.
#>
[CmdletBinding()]
param(
    [switch]$FailFast,
    [string[]]$Only = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$shell = if ($PSVersionTable.PSEdition -eq 'Core') { (Get-Process -Id $PID).Path } else { 'powershell.exe' }

$tests = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.tests.ps1' | Sort-Object Name)
if ($Only.Count -gt 0) {
    $tests = @($tests | Where-Object { $name = $_.Name; $Only | Where-Object { $name -like "*$_*" } })
}
if ($tests.Count -eq 0) { throw "no tests found in $PSScriptRoot" }

Write-Host "repo:  $repo"
Write-Host "shell: $shell"
Write-Host "tests: $($tests.Count)"
if ($env:WINCLOUD_TEST_CACHE) { Write-Host "cache: $env:WINCLOUD_TEST_CACHE" }

$results = New-Object System.Collections.ArrayList
foreach ($test in $tests) {
    Write-Host ''
    Write-Host "=== $($test.Name) " -ForegroundColor Cyan -NoNewline
    Write-Host ('=' * [math]::Max(0, 60 - $test.Name.Length)) -ForegroundColor Cyan
    $started = Get-Date
    & $shell -NoProfile -ExecutionPolicy Bypass -File $test.FullName
    $code = $LASTEXITCODE
    $elapsed = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
    [void]$results.Add([pscustomobject]@{ name = $test.Name; exitCode = $code; seconds = $elapsed })
    if ($code -ne 0 -and $FailFast) { break }
}

Write-Host ''
Write-Host '=== summary ' -ForegroundColor Cyan -NoNewline
Write-Host ('=' * 50) -ForegroundColor Cyan
$failed = @($results | Where-Object { $_.exitCode -ne 0 })
foreach ($result in $results) {
    $status = if ($result.exitCode -eq 0) { 'PASS' } else { 'FAIL' }
    $colour = if ($result.exitCode -eq 0) { 'Green' } else { 'Red' }
    Write-Host ("  {0}  {1,-34} {2,6}s" -f $status, $result.name, $result.seconds) -ForegroundColor $colour
}

if ($failed.Count -gt 0) {
    Write-Host "`n$($failed.Count) test file(s) failed" -ForegroundColor Red
    exit 1
}
Write-Host "`nall $($results.Count) test files passed" -ForegroundColor Green
exit 0
