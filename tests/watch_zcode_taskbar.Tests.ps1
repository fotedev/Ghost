#Requires -Version 5.1
# Static contract pins for tools/watch_zcode_taskbar.ps1 (the first dedicated
# test file for the ZCode taskbar watcher - TA-2 remainder 2026-11-28, when its
# per-window classification moved onto tools/suite_status_lib.ps1). The
# classifier's FUNCTIONAL coverage lives in tests/suite_status_lib.Tests.ps1;
# live stamp behavior is user-supervised acceptance.

Describe 'ZCode taskbar watcher - script hygiene + contract' {
    BeforeAll {
        $script:Path = (Resolve-Path (Join-Path $PSScriptRoot "..\tools\watch_zcode_taskbar.ps1")).Path
        $tokens = $null; $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($script:Path, [ref]$tokens, [ref]$errors)
        if ($errors.Count -gt 0) { throw "watch_zcode_taskbar.ps1 does not parse: $($errors[0].Message)" }
        $script:Raw = [System.IO.File]::ReadAllText($script:Path)
    }

    It 'is CRLF (repo eol=crlf rule; the subject ships BOM-less, so no BOM pin here)' {
        ($script:Raw -match "(?<!`r)`n") | Should -BeFalse
    }

    It 'classifies windows through the shared suite-status lib (TA-2 remainder)' {
        ($script:Raw -match 'suite_status_lib\.ps1') | Should -BeTrue
        ($script:Raw -match 'Get-GhostSuiteWindowClassification -Suite zcode') | Should -BeTrue
        ($script:Raw -match 'function Get-WindowInstance') | Should -BeFalse -Because 'the inline classifier copy is retired'
    }

    It 'enumerates the whole copy family via WMI (the 2026-11-11 rule - a bare exe name drops copy-running clones)' {
        ($script:Raw -match "Name LIKE 'ZCode%'") | Should -BeTrue
    }

    It 'keeps the v6-title race guard and the bare-title never-guess rules' {
        ($script:Raw -match "markers said Primary but title is") | Should -BeTrue
        ($script:Raw -match 'could be a splash-phase clone') | Should -BeTrue
        ($script:Raw -match 'app\.asar patch missing') | Should -BeTrue
    }

    It 'stamps via the .kick toggle with read-back verify and the ole32 PropVariantClear import' {
        ($script:Raw -match '\.kick') | Should -BeTrue
        ($script:Raw -match 'FAILED - read-back') | Should -BeTrue
        ($script:Raw -match [regex]::Escape('[DllImport("ole32.dll")] public static extern int PropVariantClear(ref PROPVARIANT pv);')) | Should -BeTrue
        ($script:Raw -match [regex]::Escape('oleaut32.dll")] public static extern int PropVariantClear')) | Should -BeFalse
    }

    It 'keeps the Primary-lnk hijack guard on the shared zcode lnk lib (installer + watcher consume the shared lib)' {
        ($script:Raw -match 'zcode_primary_lnk_lib\.ps1') | Should -BeTrue
        ($script:Raw -match 'Test-PrimaryLnkHijackState') | Should -BeTrue
        ($script:Raw -match "if \(`$id -match '\\\.\\d+`\$'\)") | Should -BeFalse -Because 'the old inline AUMID-suffix predicate was replaced by the shared lib'
    }
}
