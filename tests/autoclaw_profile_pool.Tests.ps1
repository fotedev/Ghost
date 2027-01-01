Describe 'launch_autoclaw_profile.ps1 (static contract)' {
    BeforeAll {
        $script:ScriptPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'src\windows\launch_autoclaw_profile.ps1'
        $script:Raw = [System.IO.File]::ReadAllText($script:ScriptPath)
        $tokens = $null
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$tokens, [ref]$errors)
        $script:ParseErrors = @($errors)
    }

    It 'parses cleanly under the PS 5.1 parser' {
        $script:ParseErrors.Count | Should -Be 0
    }

    It 'keeps the tracked-.ps1 encoding: UTF-8 BOM + CRLF (repo eol=crlf rule, tests/cline_window_stamp shape)' {
        $bytes = [System.IO.File]::ReadAllBytes($script:ScriptPath)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeTrue
        ($script:Raw -match "(?<!`r)`n") | Should -BeFalse
    }

    It 'carries the frozen slot set primary + c1..c5 in all three ValidateSet parameters' {
        $set = "'primary','c1','c2','c3','c4','c5'"
        ($script:Raw.Contains($set)) | Should -BeTrue
        ([regex]::Matches($script:Raw, [regex]::Escape($set))).Count | Should -Be 3
    }

    It 'names pool parameters outside AutoClaw flag prefixes so -n/-y/-m/-P never prefix-match (binding contract)' {
        foreach ($p in @('[string]$Slot', '[switch]$Rotate', '[string]$Cooldown', '[string]$Release', '[string]$Binary')) {
            ($script:Raw.Contains($p)) | Should -BeTrue
        }
        foreach ($retired in @('$Profile', '$PoolNext', '$MarkCooldown')) {
            ($script:Raw.Contains($retired)) | Should -BeFalse
        }
    }

    It 'makes the passthrough the only positional (Position 0 + ValueFromRemainingArguments)' {
        ($script:Raw.Contains('[Parameter(Position = 0, ValueFromRemainingArguments = $true)]')) | Should -BeTrue
    }

    It 'isolates cN via the USERPROFILE/HOME override (the only upstream lever) and never invents AUTOCLAW_HOME' {
        ($script:Raw.Contains('$env:USERPROFILE = $slotDir')) | Should -BeTrue
        ($script:Raw.Contains('$env:HOME = $slotDir')) | Should -BeTrue
        ($script:Raw.Contains('AUTOCLAW_HOME')) | Should -BeFalse
    }

    It 'keeps primary on the real home (no env override)' {
        ($script:Raw.Contains("if (`$n -ne 'primary')")) | Should -BeTrue
    }

    It 'probes the primary config at its real location (setting.json in $dir, not $dir\.autoclaw\.autoclaw)' {
        ($script:Raw.Contains("`$base = if (`$n -eq 'primary') { `$dir } else { Join-Path `$dir '.autoclaw' }")) | Should -BeTrue
        ($script:Raw.Contains("Join-Path `$base 'setting.json'")) | Should -BeTrue
        ($script:Raw.Contains("Join-Path `$base '.env'")) | Should -BeTrue
    }

    It 'uses the pool state dir with cursor, pid locks, cooldowns and audit log' {
        foreach ($s in @('.autoclaw-pool', 'cursor.txt', '.lock', '.cooldown', 'pool.log')) {
            ($script:Raw.Contains($s)) | Should -BeTrue
        }
    }

    It 'acquires slot locks exclusively (CreateNew, never a clobbering Set-Content)' {
        ($script:Raw.Contains('[System.IO.FileMode]::CreateNew')) | Should -BeTrue
        ($script:Raw.Contains('Set-Content -LiteralPath $lock')) | Should -BeFalse
    }

    It 'verifies lock, cursor and cooldown writes after writing (never silent-success)' {
        ($script:Raw.Contains("throw 'Cursor write verification failed'")) | Should -BeTrue
        ($script:Raw.Contains("throw 'Lock write verification failed'")) | Should -BeTrue
        ($script:Raw.Contains("throw 'Cooldown write verification failed'")) | Should -BeTrue
    }

    It 'relays the child exit code without pipeline capture (stdout streams; exit = $LASTEXITCODE; no capture assignment)' {
        ($script:Raw.Contains('exit $LASTEXITCODE')) | Should -BeTrue
        ($script:Raw.Contains('= Invoke-Slot')) | Should -BeFalse
        ($script:Raw.Contains('$script:LastSlotSkipped')) | Should -BeTrue
        ($script:Raw.Contains('exit 429')) | Should -BeTrue
        ($script:Raw.Contains('Write-Error')) | Should -BeFalse
    }

    It 'resolves the binary through the documented ladder' {
        foreach ($s in @('$Binary', '$env:AUTOCLAW_BINARY', 'Downloads\autoclaw-win32-x64\autoclaw.exe', 'npm\node_modules\autoclaw-windows-x64')) {
            ($script:Raw.Contains($s)) | Should -BeTrue
        }
    }

    It 'documents the Orca openclaw override, the upstream one-shot contract and the no-ban-evasion framing' {
        ($script:Raw.Contains('openclaw')) | Should -BeTrue
        ($script:Raw.Contains('-n -y --json')) | Should -BeTrue
        ($script:Raw.Contains('not ban evasion')) | Should -BeTrue
    }

    It 'carries no PS7-only ternary and no reserved $Input variable' {
        ($script:Raw -match '\$\w+\s*=\s*\(.+\)\s*\?\s*.+\s*:\s*') | Should -BeFalse
        ($script:Raw -match '(?<![\w])\$Input\b') | Should -BeFalse
    }
}
