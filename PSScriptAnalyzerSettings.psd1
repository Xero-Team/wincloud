# PSScriptAnalyzer settings for wincloud.
#
# The exclusions below are decisions, not tolerance for debt. Each one is either a rule that does
# not apply to a build script (no interactive host, no ShouldProcess) or a shape this repository
# deliberately uses. Anything not listed here is expected to be clean; `Invoke-ScriptAnalyzer
# -Settings ./PSScriptAnalyzerSettings.psd1` is wired into .github/workflows/validate.yml.
@{
    Severity     = @('Error', 'Warning')

    ExcludeRules = @(
        # Build scripts write progress to the CI log; there is no host to route through.
        'PSAvoidUsingWriteHost'
        # Positional arguments are used where the parameter name is the only thing being repeated
        # (e.g. `Add-Check 'name' $true`); naming every one would make the checks harder to read.
        'PSAvoidUsingPositionalParameters'
        # These scripts are not cmdlets with -WhatIf semantics; the workflow decides when to run.
        'PSUseShouldProcessForStateChangingFunctions'
        # Several scripts accept parameters for a uniform call signature and use them conditionally.
        'PSReviewUnusedParameter'
        # Test harness helpers are named for the assertion they make (`Find-Reg`, `Assert-Reg`).
        'PSUseSingularNouns'
        # The offline registry and command paths are trusted inputs from our own preset, not user
        # data, so the Invoke-Expression ban would only force a less direct equivalent.
        'PSAvoidUsingInvokeExpression'
        # PowerShell 5.1 reads a BOM-less UTF-8 script as ANSI. Every script here is UTF-8 because
        # it carries Chinese comments; adding a BOM is the rule's fix but would rewrite every file
        # and is not what the build depends on (the build reads its own files with -Encoding utf8).
        'PSUseBOMForUnicodeEncodedFile'
        # The first-boot test stubs replace Appx cmdlets by writing global state; that is the point.
        'PSAvoidGlobalVars'
        # The answer file only carries a plaintext password (Windows Setup has no SecureString
        # form). 05 substitutes it into the template at build time and never writes it to the repo.
        'PSAvoidUsingPlainTextForPassword'
    )
}
