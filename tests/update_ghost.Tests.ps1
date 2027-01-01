#requires -Version 5.1

Describe 'update_ghost.ps1 direct ZIP rollback' {
    BeforeAll {
        $script:UpdateScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\update_ghost.ps1'
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:UpdateScript, [ref]$tokens, [ref]$errors)
        $script:UpdateParseErrors = @($errors)
        foreach ($name in @('Test-GhostShape', 'Remove-GhostPathRobust', 'Show-GitInstallTip', 'Restore-GhostZipUpdate', 'Update-GhostZipCopy')) {
            $fn = $ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq $name }, $true)
            $fn.Count | Should -Be 1
            Invoke-Expression $fn[0].Extent.Text
        }
    }

    It 'parses and contains a verified rollback path' {
        $script:UpdateParseErrors.Count | Should -Be 0
        $raw = [System.IO.File]::ReadAllText($script:UpdateScript)
        $raw.Contains('Restore-GhostZipUpdate -Root $RepoRoot') | Should -BeTrue
        $raw.Contains('$addedFiles += $rel') | Should -BeTrue
        $raw.Contains('$replacedFiles += $rel') | Should -BeTrue
    }

    It 'restores replacements and removes additions when a later copy fails' {
        $root = Join-Path $env:TEMP ("ghost-update-test-" + [guid]::NewGuid().ToString('N'))
        $oldTemp = $env:TEMP
        try {
            $script:RepoRoot = Join-Path $root 'repo'
            $package = Join-Path $root 'package\GHOST-main'
            foreach ($dir in @($script:RepoRoot, $package)) {
                New-Item -ItemType Directory -Path (Join-Path $dir 'src'),(Join-Path $dir 'tools') -Force | Out-Null
            }
            [System.IO.File]::WriteAllText((Join-Path $script:RepoRoot 'GHOST.bat'), 'old-bat')
            [System.IO.File]::WriteAllText((Join-Path $script:RepoRoot 'src\a.txt'), 'old-a')
            [System.IO.File]::WriteAllText((Join-Path $script:RepoRoot 'tools\update_ghost.ps1'), 'old-updater')
            [System.IO.File]::WriteAllText((Join-Path $package 'GHOST.bat'), 'new-bat')
            [System.IO.File]::WriteAllText((Join-Path $package 'src\a.txt'), 'new-a')
            [System.IO.File]::WriteAllText((Join-Path $package 'src\new.txt'), 'added-file')
            [System.IO.File]::WriteAllText((Join-Path $package 'tools\update_ghost.ps1'), 'new-updater')
            [System.IO.File]::WriteAllText((Join-Path $package 'tools\zz-last.txt'), 'must-fail')
            $zip = Join-Path $root 'update.zip'
            Compress-Archive -Path (Join-Path $root 'package\GHOST-main') -DestinationPath $zip -Force

            $script:CheckOnly = $false
            $script:Convert = $true
            $script:ZipUrl = $zip
            $script:FailDest = Join-Path $script:RepoRoot 'tools\zz-last.txt'
            $env:TEMP = Join-Path $root 'temp'
            New-Item -ItemType Directory -Path $env:TEMP -Force | Out-Null
            Mock Copy-Item {
                param($LiteralPath, $Destination, $Force)
                if ($Destination -eq $script:FailDest) { throw 'injected late copy failure' }
                [System.IO.File]::Copy($LiteralPath, $Destination, $true)
            }

            $result = Update-GhostZipCopy
            $result | Should -Be 'failed'
            Get-Content -LiteralPath (Join-Path $script:RepoRoot 'GHOST.bat') -Raw | Should -Be 'old-bat'
            Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src\a.txt') -Raw | Should -Be 'old-a'
            Get-Content -LiteralPath (Join-Path $script:RepoRoot 'tools\update_ghost.ps1') -Raw | Should -Be 'old-updater'
            Test-Path -LiteralPath (Join-Path $script:RepoRoot 'src\new.txt') | Should -BeFalse
            Test-Path -LiteralPath $script:FailDest | Should -BeFalse
            @(Get-ChildItem -LiteralPath $env:TEMP -Directory -Filter 'ghost-backup-*').Count | Should -Be 1
        } finally {
            $env:TEMP = $oldTemp
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
