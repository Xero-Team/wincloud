#Requires -Version 5.1
<#
.SYNOPSIS
    Places the unattended answer file at the root of the media tree, with build inputs substituted.
.DESCRIPTION
    The answer file is a template: account name, password and locale come from the workflow so the
    same template serves every build. Anything secret is injected here and never stored raw in git.

    The answer file itself is expected to create a local administrator and to point FirstLogonCommands
    at C:\Windows\Setup\Provision\FirstBoot.ps1, which 04-service-image embeds into the WIM. The ISO
    root copy is the only file Setup reads; the payload inside the image is what actually runs.
#>
[CmdletBinding()]
param(
    [string]$BuildRoot = 'C:\winbuild',
    [string]$RepoRoot,
    [string]$AdminUser = 'admin',
    [Parameter(Mandatory)][string]$AdminPassword,
    [string]$InputLocale = 'en-US',
    [string]$UiLanguage = 'en-US',
    [string]$ComputerName = '*',
    # 安装密钥。不传 = 用模板里的那把（零售多版本介质的通用密钥）；传空串 = 把 ProductKey
    # 整段去掉；传值 = 替换成它。模板里那把只用来选中版本，它绑定零售版的版本集合——
    # 拿它去装 LTSC 介质，Setup 会报"这个密钥不匹配任何可用映像"，所以 LTSC 的流水线
    # 显式传值（批量许可介质用 KMS 客户端密钥）或传空（评估版介质自带授权）。
    [AllowEmptyString()][string]$ProductKey
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\Common.psm1') -Force

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }

$templatePath = Join-Path $RepoRoot 'assets\autounattend.xml'
$mediaDir = Join-Path $BuildRoot 'media'
$reportDir = Join-Path $BuildRoot 'report'

Assert-Path -Path $templatePath -Label 'autounattend template'
Assert-Path -Path $mediaDir -Label 'media tree'
New-Directory -Path $reportDir

# The payload is embedded by 04-service-image; warn early instead of producing an ISO that
# boots fine and then does nothing at first logon.
$payloadMarker = Join-Path $BuildRoot 'provision-staging\FirstBoot.ps1'
if (-not (Test-Path -LiteralPath $payloadMarker)) {
    throw 'provision-staging\FirstBoot.ps1 is missing, run 04-service-image.ps1 before this step'
}

Write-Step 'Rendering autounattend.xml'

$content = Get-Content -LiteralPath $templatePath -Raw
$tokens = [ordered]@{
    '{{ADMIN_USER}}'     = $AdminUser
    '{{ADMIN_PASSWORD}}' = $AdminPassword
    '{{INPUT_LOCALE}}'   = $InputLocale
    '{{UI_LANGUAGE}}'    = $UiLanguage
    '{{COMPUTER_NAME}}'  = $ComputerName
}
foreach ($token in $tokens.Keys) {
    if ($content -notlike "*$token*") { throw "template is missing token $token" }
    # A password containing & or < would otherwise produce an answer file Setup rejects.
    $escaped = [System.Security.SecurityElement]::Escape([string]$tokens[$token])
    $content = $content.Replace($token, $escaped)
}
if ($content -match '\{\{[A-Z_]+\}\}') {
    throw "unresolved token left in answer file: $($Matches[0])"
}

# $PSBoundParameters distinguishes "the caller said nothing" (keep the template key) from
# "the caller passed an empty string" (this media takes no key at all).
$productKeyMode = 'template'
if ($PSBoundParameters.ContainsKey('ProductKey')) {
    if ([string]::IsNullOrWhiteSpace($ProductKey)) {
        if ($content -notmatch '<ProductKey>') { throw 'template has no ProductKey element to remove' }
        $content = [regex]::Replace($content, '(?s)\s*<ProductKey>.*?</ProductKey>', '')
        $productKeyMode = 'none'
    } else {
        if ($content -notmatch '<ProductKey>') { throw 'template has no ProductKey element to replace' }
        $content = [regex]::Replace(
            $content,
            '(?s)(<ProductKey>\s*<Key>)[^<]*(</Key>)',
            { param($m) $m.Groups[1].Value + [System.Security.SecurityElement]::Escape($ProductKey) + $m.Groups[2].Value })
        $productKeyMode = 'custom'
    }
}

$destination = Join-Path $mediaDir 'autounattend.xml'
Set-Content -LiteralPath $destination -Value $content -Encoding UTF8
Write-Detail "written: $destination"

Write-JsonFile -Path (Join-Path $reportDir 'unattend.json') -InputObject ([pscustomobject]@{
    adminUser    = $AdminUser
    computerName = $ComputerName
    inputLocale  = $InputLocale
    uiLanguage   = $UiLanguage
    # template / none / custom 只记录"有没有写、哪种来源"，密钥本身不进报告。
    productKey   = $productKeyMode
    # The rendered file contains a password, so the manifest records its hash instead.
    sha256       = Get-Sha256 -Path $destination
    renderedAt   = (Get-Date).ToUniversalTime().ToString('o')
})

Write-Step 'Answer file staged'

# The step status must come from this script, not from a leftover native exit code.
exit 0
