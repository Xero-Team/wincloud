# Runs provision/Remove-ReinstalledApps.ps1 against stubbed Appx cmdlets. The real cmdlets only
# exist on Windows, and the parts worth guarding are the ones CI cannot reach: the retry on a busy
# deployment, the unprovisioning, and the second check that the package is actually gone.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$appsScript = Join-Path $repo 'provision/Remove-ReinstalledApps.ps1'
if (-not (Test-Path -LiteralPath $appsScript)) { throw 'provision/Remove-ReinstalledApps.ps1 is missing' }

$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('wincloud-apps-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp -Force | Out-Null
$configPath = Join-Path $temp 'provision.json'
$logPath = Join-Path $temp 'Provision.log'

# The stubs are invoked from the child script's scope, where $script: resolves to that script
# (measured), so the state lives in globals.
$global:appsRegistered = @()
$global:appsProvisioned = @()
$global:appsRemoveCalls = 0
$global:appsRefuseUntil = @{}

function Get-AppxPackage {
    [CmdletBinding()]
    param([switch]$AllUsers)
    return @($global:appsRegistered)
}

function Get-AppxProvisionedPackage {
    [CmdletBinding()]
    param([switch]$Online)
    return @($global:appsProvisioned)
}

function Remove-AppxPackage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Package, [switch]$AllUsers)
    $global:appsRemoveCalls += 1
    $found = @($global:appsRegistered | Where-Object { $_.PackageFullName -eq $Package })
    if ($found.Count -eq 0) { throw "no such registered package: $Package" }
    $name = [string]$found[0].Name
    if ($global:appsRefuseUntil.ContainsKey($name) -and $global:appsRemoveCalls -le $global:appsRefuseUntil[$name]) {
        throw 'package is in use by another deployment'
    }
    $global:appsRegistered = @($global:appsRegistered | Where-Object { $_.PackageFullName -ne $Package })
}

function Remove-AppxProvisionedPackage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$PackageName, [switch]$Online)
    $global:appsProvisioned = @($global:appsProvisioned | Where-Object { $_.PackageName -ne $PackageName })
}

function Reset-State {
    param(
        [object[]]$Registered = @(),
        [object[]]$Provisioned = @(),
        [hashtable]$RefuseUntil = @{}
    )
    $global:appsRegistered = @($Registered)
    $global:appsProvisioned = @($Provisioned)
    $global:appsRemoveCalls = 0
    $global:appsRefuseUntil = $RefuseUntil
    if (Test-Path -LiteralPath $logPath) { Remove-Item -LiteralPath $logPath -Force }
}

function New-TestConfig {
    param([object[]]$Rules)
    [pscustomobject]@{ firstBootApps = @($Rules) } | ConvertTo-Json -Depth 4 |
        Set-Content -LiteralPath $configPath -Encoding utf8
}

# The two rules the preset marks firstBoot, with the versions measured on the 2026-12-01 image.
$devHomeRule = [pscustomobject]@{ match = 'Microsoft.Windows.DevHome'; reason = '开发首页面板' }
$crossDeviceRule = [pscustomobject]@{ match = 'MicrosoftWindows.CrossDevice*'; reason = '手机连接的后端' }

try {
    # ---- both packages go, provisioned copy first -------------------------------------
    Reset-State -Registered @(
        [pscustomobject]@{ Name = 'Microsoft.Windows.DevHome'; PackageFullName = 'Microsoft.Windows.DevHome_0.2100.858.0_x64__8wekyb3d8bbwe' },
        [pscustomobject]@{ Name = 'MicrosoftWindows.CrossDevice'; PackageFullName = 'MicrosoftWindows.CrossDevice_1.26102.73.0_x64__cw5n1h2txyewy' }
    ) -Provisioned @(
        [pscustomobject]@{ DisplayName = 'Microsoft.Windows.DevHome'; PackageName = 'Microsoft.Windows.DevHome_0.2100.858.0_neutral_~_8wekyb3d8bbwe' }
    )
    New-TestConfig -Rules @($devHomeRule, $crossDeviceRule)
    & $appsScript -ConfigPath $configPath -LogPath $logPath
    if ($LASTEXITCODE -ne 0) { throw "removal exited with $LASTEXITCODE" }
    if (@($global:appsRegistered).Count -ne 0) { throw 'registered packages survived the first-boot removal' }
    if (@($global:appsProvisioned).Count -ne 0) { throw 'provisioned packages survived the first-boot removal' }
    $logText = Get-Content -LiteralPath $logPath -Raw
    foreach ($needle in @(
            'unprovisioned: Microsoft.Windows.DevHome_0.2100.858.0_neutral_~_8wekyb3d8bbwe',
            'removed: Microsoft.Windows.DevHome_0.2100.858.0_x64__8wekyb3d8bbwe',
            'removed: MicrosoftWindows.CrossDevice_1.26102.73.0_x64__cw5n1h2txyewy',
            '开发首页面板')) {
        if (-not $logText.Contains($needle)) { throw "log does not carry '$needle'" }
    }
    Write-Host 'removal: registered and provisioned packages removed, reason logged'

    # ---- a second run is a no-op -------------------------------------------------------
    Reset-State
    New-TestConfig -Rules @($devHomeRule)
    & $appsScript -ConfigPath $configPath -LogPath $logPath
    if ($LASTEXITCODE -ne 0) { throw "an absent package should not fail the run, exit $LASTEXITCODE" }
    if (-not (Get-Content -LiteralPath $logPath -Raw).Contains('not installed, nothing to do')) {
        throw 'an absent package must be logged as absent'
    }
    Write-Host 'removal: absent packages are a no-op, not a failure'

    # ---- a busy deployment is retried --------------------------------------------------
    Reset-State -Registered @(
        [pscustomobject]@{ Name = 'Microsoft.Windows.DevHome'; PackageFullName = 'Microsoft.Windows.DevHome_0.2100.858.0_x64__8wekyb3d8bbwe' }
    ) -RefuseUntil @{ 'Microsoft.Windows.DevHome' = 1 }
    New-TestConfig -Rules @($devHomeRule)
    & $appsScript -ConfigPath $configPath -LogPath $logPath -Retries 3 -RetryWaitSeconds 0
    if ($LASTEXITCODE -ne 0) { throw "a transiently refused removal must be retried, exit $LASTEXITCODE" }
    if (@($global:appsRegistered).Count -ne 0) { throw 'the retry did not remove the package' }
    $logText = Get-Content -LiteralPath $logPath -Raw
    foreach ($needle in @('remove failed', 'retrying in 0 seconds (attempt 2/3)')) {
        if (-not $logText.Contains($needle)) { throw "the retry path is not logged: missing '$needle'" }
    }
    Write-Host 'removal: a refused deployment is retried and then removed'

    # ---- a package that never goes is a failure ----------------------------------------
    Reset-State -Registered @(
        [pscustomobject]@{ Name = 'Microsoft.Windows.DevHome'; PackageFullName = 'Microsoft.Windows.DevHome_0.2100.858.0_x64__8wekyb3d8bbwe' }
    ) -Provisioned @(
        [pscustomobject]@{ DisplayName = 'Microsoft.Windows.DevHome'; PackageName = 'Microsoft.Windows.DevHome_0.2100.858.0_neutral_~_8wekyb3d8bbwe' }
    ) -RefuseUntil @{ 'Microsoft.Windows.DevHome' = 99 }
    New-TestConfig -Rules @($devHomeRule)
    & $appsScript -ConfigPath $configPath -LogPath $logPath -Retries 2 -RetryWaitSeconds 0
    if ($LASTEXITCODE -ne 1) { throw "a package that survives every attempt must fail the step, exit $LASTEXITCODE" }
    $logText = Get-Content -LiteralPath $logPath -Raw
    foreach ($needle in @('still present after 2 attempt(s)', 're-installed appx removal finished with problems')) {
        if (-not $logText.Contains($needle)) { throw "the failure path is not logged: missing '$needle'" }
    }
    Write-Host 'removal: a package that never goes is reported, not silently dropped'
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Variable -Name appsRegistered, appsProvisioned, appsRemoveCalls, appsRefuseUntil -Scope Global -ErrorAction SilentlyContinue
}

Write-Host "`nALL RE-INSTALLED APPX CHECKS PASSED"
exit 0
