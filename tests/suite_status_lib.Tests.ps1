#Requires -Version 5.1
# Tests for tools/suite_status_lib.ps1 - the shared cross-suite instance
# classifier (2026-11-21). Static contract pins + FUNCTIONAL classifier
# tests driven by injectable fake process snapshots (no live processes
# needed) and a temp-dir light-worker marker.

Describe 'Suite status lib - script hygiene + surface' {
    BeforeAll {
        $script:Path = (Resolve-Path (Join-Path $PSScriptRoot "..\tools\suite_status_lib.ps1")).Path
        $tokens = $null; $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($script:Path, [ref]$tokens, [ref]$errors)
        if ($errors.Count -gt 0) { throw "suite_status_lib.ps1 does not parse: $($errors[0].Message)" }
        $script:Raw = [System.IO.File]::ReadAllText($script:Path)
        . $script:Path
    }

    It 'is CRLF + UTF-8 BOM (repo eol=crlf rule for tracked .ps1)' {
        $bytes = [System.IO.File]::ReadAllBytes($script:Path)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeTrue
        ($script:Raw -match "(?<!`r)`n") | Should -BeFalse
    }

    It 'covers all six suites (zcode, autoclaw2, cline, opencode, claudecode, codex)' {
        $names = Get-GhostSuiteNames
        foreach ($s in @('zcode', 'autoclaw2', 'cline', 'opencode', 'claudecode', 'codex')) {
            $names | Should -Contain $s
        }
    }

    It 'keeps the honest-labeling vocabulary (never guessed)' {
        ($script:Raw -match "'exe copy'") | Should -BeTrue
        ($script:Raw -match "'markers'") | Should -BeTrue
        ($script:Raw -match "'lockfile'") | Should -BeTrue
        ($script:Raw -match "'light worker'") | Should -BeTrue
        ($script:Raw -match 'UNCLASSIFIABLE externally') | Should -BeTrue
    }

    It 'carries the EC-K01 bare-exe main rule and the queue-based marker walk (the 2026-11-14 slice-pop fix)' {
        ($script:Raw -match "--type=") | Should -BeTrue
        ($script:Raw -match 'System\.Collections\.Queue') | Should -BeTrue
    }

    It 'claudecode is markers-only attribution (CLAUDE_CONFIG_DIR is env-only, never in argv)' {
        $script:GhostSuites['claudecode'].Attribution | Should -Be 'markers-only'
        foreach ($inst in $script:GhostSuites['claudecode'].Instances) {
            $inst.Markers.Count | Should -Be 0 -Because "claude-code has no command-line clone markers ($($inst.Key))"
            $inst.LightWorker | Should -BeTrue
        }
        $script:GhostSuites['claudecode'].WmiFamily | Should -Match 'node'
    }

    It 'codex is markers-only attribution (CODEX_HOME is env-only, never in argv)' {
        $script:GhostSuites['codex'].Attribution | Should -Be 'markers-only'
        foreach ($inst in $script:GhostSuites['codex'].Instances) {
            $inst.Markers.Count | Should -Be 0 -Because "codex has no command-line clone markers ($($inst.Key))"
            $inst.LightWorker | Should -BeTrue
            $inst.CloneHomeRel | Should -Match '^CodexClonesHome\\c[1-5]$'
        }
        $script:GhostSuites['codex'].WmiFamily | Should -Match 'codex'
        # the family filter must narrow the wide node% family to codex-shaped
        # processes only: the npm-shim cmdline path or the native exe NAME
        # (the classifier matches Name OR CommandLine)
        ('node "C:\U\AppData\Roaming\npm\node_modules\@openai\codex\bin\codex.js" exec "hi"' -match $script:GhostSuites['codex'].CmdlineFamilyFilter) | Should -BeTrue
        ('codex.exe' -match $script:GhostSuites['codex'].CmdlineFamilyFilter) | Should -BeTrue
        ('codex' -match $script:GhostSuites['codex'].CmdlineFamilyFilter) | Should -BeTrue
        ('node "C:\U\AppData\Roaming\npm\node_modules\@anthropic-ai\claude-code\cli.js"' -match $script:GhostSuites['codex'].CmdlineFamilyFilter) | Should -BeFalse
    }

    It 'zcode defs match the frozen instance table (colors + copy exe names)' {
        $map = $script:GhostSuites['zcode'].Instances
        $map.Count | Should -Be 5
        ($map | Where-Object { $_.Key -eq 'Second' }).CopyExe | Should -Be 'ZCode-Blue.exe'
        ($map | Where-Object { $_.Key -eq 'Sixth' }).CopyExe | Should -Be 'ZCode-Orange.exe'
    }
}

Describe 'Suite status lib - functional classifier (fake snapshots)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot "..\tools\suite_status_lib.ps1")
        # Fake WMI-shaped process factory
        function New-FakeProc {
            param([int]$Id, [int]$Parent, [string]$Name, [string]$Cmd)
            [pscustomobject]@{ ProcessId = $Id; ParentProcessId = $Parent; Name = $Name; CommandLine = $Cmd }
        }
    }

    It 'attributes a copy-exe main to its clone (definitive exe-copy signal)' {
        $procs = @(
            (New-FakeProc -Id 100 -Parent 1 -Name 'ZCode-Blue.exe' -Cmd '"C:\install\ZCode-Blue.exe"'),
            (New-FakeProc -Id 101 -Parent 100 -Name 'ZCode-Blue.exe' -Cmd '"C:\install\ZCode-Blue.exe" --type=renderer')
        )
        $state = Get-GhostSuiteInstanceState -Suite zcode -Procs $procs -Windows @() -UserProfileOverride "$env:TEMP"
        $second = @($state.Rows | Where-Object { $_.Instance -eq 'Second' })[0]
        $second.State | Should -Be 'RUNNING'
        $second.Signal | Should -Be 'exe copy'
        $second.Pids | Should -Contain 100
    }

    It 'attributes a stock-exe main via the subtree marker walk (BFS, not guessing)' {
        $procs = @(
            (New-FakeProc -Id 200 -Parent 1 -Name 'ZCode.exe' -Cmd '"C:\install\ZCode.exe"'),
            (New-FakeProc -Id 201 -Parent 200 -Name 'ZCode.exe' -Cmd '"C:\install\ZCode.exe" --type=utility --user-data-dir=C:\Users\X\AppData\Roaming\ZCode-Third'),
            (New-FakeProc -Id 300 -Parent 1 -Name 'ZCode.exe' -Cmd '"C:\install\ZCode.exe"')
        )
        $state = Get-GhostSuiteInstanceState -Suite zcode -Procs $procs -Windows @() -UserProfileOverride "$env:TEMP"
        $third = @($state.Rows | Where-Object { $_.Instance -eq 'Third' })[0]
        $third.State | Should -Be 'RUNNING'
        $third.Signal | Should -Be 'markers'
        $third.Pids | Should -Contain 200
        # the second bare main (no markers anywhere) is the Primary
        $primary = @($state.Rows | Where-Object { $_.Instance -eq 'Primary' })[0]
        $primary.Signal | Should -Be 'bare main'
        $primary.Pids | Should -Contain 300
    }

    It 'a deep leaf marker (grandchild) still claims the tree (queue walk works past depth 1)' {
        $procs = @(
            (New-FakeProc -Id 400 -Parent 1 -Name 'OpenCode.exe' -Cmd '"C:\install\OpenCode.exe"'),
            (New-FakeProc -Id 401 -Parent 400 -Name 'OpenCode.exe' -Cmd '"C:\install\OpenCode.exe" --type=renderer'),
            (New-FakeProc -Id 402 -Parent 401 -Name 'OpenCode.exe' -Cmd '"C:\install\OpenCode.exe" --type=utility --opencode-clone-home=C:\Users\X\OpenCodeClonesHome\c2')
        )
        $state = Get-GhostSuiteInstanceState -Suite opencode -Procs $procs -Windows @() -UserProfileOverride "$env:TEMP"
        $c2 = @($state.Rows | Where-Object { $_.Instance -eq 'c2' })[0]
        $c2.State | Should -Be 'RUNNING'
        $c2.Signal | Should -Be 'markers'
        $c2.Pids | Should -Contain 400
    }

    It 'an autoclaw2 stock-exe main with no signals is stopped via the lock probe (TA-2: the profile lockfile is LIVE-VERIFIED - it exists exactly while the app runs and is gone after stop)' {
        $procs = @(New-FakeProc -Id 500 -Parent 1 -Name 'AutoClaw2.exe' -Cmd '"C:\install\AutoClaw2.exe"')
        $state = Get-GhostSuiteInstanceState -Suite autoclaw2 -Procs $procs -Windows @() -UserProfileOverride "$env:TEMP"
        $primary = @($state.Rows | Where-Object { $_.Instance -eq 'Primary' })[0]
        $primary.Signal | Should -Be 'bare main'
        $primary.Note | Should -Match 'stock-exe clones'
        $c1 = @($state.Rows | Where-Object { $_.Instance -eq 'c1' })[0]
        $c1.State | Should -Be 'stopped'
        $c1.Lock | Should -Match 'absent' -Because 'no clone home under the override - the probe reports it honestly'
    }

    It 'a HELD autoclaw2 profile lockfile claims the stock-exe clone (the env-only suite is no longer blind - CS-11-era live probe)' {
        $tmpDir = Join-Path $env:TEMP ("ghost-ac2lock-" + [guid]::NewGuid().ToString('N'))
        $lockDir = Join-Path $tmpDir 'AutoClaw2ClonesHome\c1'
        New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
        $lockPath = Join-Path $lockDir 'lockfile'
        Set-Content -Path $lockPath -Value 'x' -Encoding Ascii
        $fs = [System.IO.File]::Open($lockPath, 'Open', 'Read', 'None')
        try {
            $procs = @(New-FakeProc -Id 510 -Parent 1 -Name 'AutoClaw2.exe' -Cmd '"C:\install\AutoClaw2.exe"')
            $state = Get-GhostSuiteInstanceState -Suite autoclaw2 -Procs $procs -Windows @() -UserProfileOverride $tmpDir
            $c1 = @($state.Rows | Where-Object { $_.Instance -eq 'c1' })[0]
            $c1.State | Should -Be 'RUNNING'
            $c1.Signal | Should -Be 'lockfile'
            $c1.Note | Should -Not -Match 'UNCLASSIFIABLE' -Because 'the held lockfile is a verified positive signal'
        } finally {
            $fs.Close()
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'a held lockfile reports HELD and claims the instance' {
        $tmpDir = Join-Path $env:TEMP ("ghost-lock-test-" + [guid]::NewGuid().ToString('N'))
        $lockDir = Join-Path $tmpDir 'OpenCodeClonesHome\c1\desktop'
        New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
        $lockPath = Join-Path $lockDir 'lockfile'
        Set-Content -Path $lockPath -Value 'x' -Encoding Ascii
        $fs = [System.IO.File]::Open($lockPath, 'Open', 'Read', 'None')   # hold it exclusively
        try {
            $procs = @()
            $state = Get-GhostSuiteInstanceState -Suite opencode -Procs $procs -Windows @() -UserProfileOverride $tmpDir
            $c1 = @($state.Rows | Where-Object { $_.Instance -eq 'c1' })[0]
            $c1.Lock | Should -Be 'HELD'
            $c1.Signal | Should -Be 'lockfile'
            $c1.State | Should -Be 'RUNNING'
        }
        finally {
            $fs.Close()
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'claude-code: an alive light-worker marker claims its launcher child processes (markers-only attribution)' {
        $tmpDir = Join-Path $env:TEMP ("ghost-cc-test-" + [guid]::NewGuid().ToString('N'))
        $cloneHome = Join-Path $tmpDir 'ClaudeCodeClonesHome\c1'
        New-Item -ItemType Directory -Path $cloneHome -Force | Out-Null
        # the Pester run itself is a powershell/pwsh process - its $PID passes
        # the marker liveness check; a fake node child hangs under it
        . (Join-Path $PSScriptRoot "..\src\windows\ghost_light_marker.ps1")
        $markerPath = Join-Path $cloneHome '.ghost-light-worker.json'
        Write-GhostLightMarker -Path $markerPath -Suite 'claudecode' -Instance 'c1' -Mode 'repl'
        $procs = @(
            (New-FakeProc -Id 600 -Parent $PID -Name 'node.exe' -Cmd 'node "C:\Users\X\AppData\Roaming\npm\node_modules\@anthropic-ai\claude-code\cli.js"'),
            (New-FakeProc -Id 601 -Parent $PID -Name 'node.exe' -Cmd 'node "C:\Users\X\AppData\Roaming\npm\node_modules\@anthropic-ai\claude-code\cli.js" -p "task"')
        )
        try {
            $state = Get-GhostSuiteInstanceState -Suite claudecode -Procs $procs -Windows @() -UserProfileOverride $tmpDir
            $c1 = @($state.Rows | Where-Object { $_.Instance -eq 'c1' })[0]
            $c1.State | Should -Be 'RUNNING'
            $c1.Signal | Should -Be 'light worker'
            $c1.Pids | Should -Contain 600
            $c1.LightWorker | Should -Match 'YES \(pid'
            # unclaimed family procs are the user's own usage
            $primary = @($state.Rows | Where-Object { $_.Instance -eq 'Primary' })[0]
            $primary.State | Should -Be 'stopped'
        }
        finally {
            Remove-GhostLightMarker -Path $markerPath
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'codex: an alive light-worker marker claims its launcher child processes (markers-only attribution)' {
        $tmpDir = Join-Path $env:TEMP ("ghost-cx-test-" + [guid]::NewGuid().ToString('N'))
        $cloneHome = Join-Path $tmpDir 'CodexClonesHome\c1'
        New-Item -ItemType Directory -Path $cloneHome -Force | Out-Null
        . (Join-Path $PSScriptRoot "..\src\windows\ghost_light_marker.ps1")
        $markerPath = Join-Path $cloneHome '.ghost-light-worker.json'
        Write-GhostLightMarker -Path $markerPath -Suite 'codex' -Instance 'c1' -Mode 'prompt'
        $procs = @(
            (New-FakeProc -Id 610 -Parent $PID -Name 'codex.exe' -Cmd '"C:\...\@openai\codex-win32-x64\vendor\bin\codex.exe" exec "task"'),
            (New-FakeProc -Id 611 -Parent $PID -Name 'node.exe' -Cmd 'node "C:\Users\X\AppData\Roaming\npm\node_modules\@openai\codex\bin\codex.js"')
        )
        try {
            $state = Get-GhostSuiteInstanceState -Suite codex -Procs $procs -Windows @() -UserProfileOverride $tmpDir
            $c1 = @($state.Rows | Where-Object { $_.Instance -eq 'c1' })[0]
            $c1.State | Should -Be 'RUNNING'
            $c1.Signal | Should -Be 'light worker'
            $c1.Pids | Should -Contain 610
            $c1.Pids | Should -Contain 611
            $c1.LightWorker | Should -Match 'YES \(pid'
            $primary = @($state.Rows | Where-Object { $_.Instance -eq 'Primary' })[0]
            $primary.State | Should -Be 'stopped'
            $primary.Note | Should -Match 'default-profile codex usage'
        }
        finally {
            Remove-GhostLightMarker -Path $markerPath
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'claude-code: unclaimed family processes are the Primary (honest, not GHOST-managed)' {
        $procs = @(New-FakeProc -Id 700 -Parent 1 -Name 'node.exe' -Cmd 'node "C:\Users\X\AppData\Roaming\npm\node_modules\@anthropic-ai\claude-code\cli.js"')
        $tmpDir = Join-Path $env:TEMP ("ghost-cc-empty-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
        try {
            $state = Get-GhostSuiteInstanceState -Suite claudecode -Procs $procs -Windows @() -UserProfileOverride $tmpDir
            $primary = @($state.Rows | Where-Object { $_.Instance -eq 'Primary' })[0]
            $primary.Signal | Should -Be 'bare main'
            $primary.Note | Should -Match 'not GHOST-managed'
            $c1 = @($state.Rows | Where-Object { $_.Instance -eq 'c1' })[0]
            $c1.State | Should -Be 'stopped'
        }
        finally {
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'a stale light-worker marker (pid dead or non-PowerShell) never reads as running' {
        $tmpDir = Join-Path $env:TEMP ("ghost-cc-stale-" + [guid]::NewGuid().ToString('N'))
        $cloneHome = Join-Path $tmpDir 'ClaudeCodeClonesHome\c3'
        New-Item -ItemType Directory -Path $cloneHome -Force | Out-Null
        Set-Content -Path (Join-Path $cloneHome '.ghost-light-worker.json') `
            -Value '{"suite":"claudecode","instance":"c3","pid":4,"mode":"repl","startedAt":"stale"}' -Encoding Ascii
        try {
            $procs = @(New-FakeProc -Id 800 -Parent 4 -Name 'node.exe' -Cmd 'node "C:\Users\X\AppData\Roaming\npm\node_modules\@anthropic-ai\claude-code\cli.js"')
            $state = Get-GhostSuiteInstanceState -Suite claudecode -Procs $procs -Windows @() -UserProfileOverride $tmpDir
            $c3 = @($state.Rows | Where-Object { $_.Instance -eq 'c3' })[0]
            $c3.State | Should -Be 'stopped'
            $c3.LightWorker | Should -Be 'stale marker'
        }
        finally {
            Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Suite status lib - window classifier (fake snapshots, TA-2 remainder 2026-11-28)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot "..\tools\suite_status_lib.ps1")
        function New-FakeProc {
            param([int]$Id, [int]$Parent, [string]$Name, [string]$Cmd)
            [pscustomobject]@{ ProcessId = $Id; ParentProcessId = $Parent; Name = $Name; CommandLine = $Cmd }
        }
        # Fake Get-Process-shaped window factory (Id = the pid the climb starts from)
        function New-FakeWin {
            param([int]$Id, [long]$Handle, [string]$Title)
            [pscustomobject]@{ Id = $Id; MainWindowHandle = $Handle; MainWindowTitle = $Title }
        }
    }

    It 'window classifier vocabulary is in the lib raw text (never guessed)' {
        $libPath = (Resolve-Path (Join-Path $PSScriptRoot "..\tools\suite_status_lib.ps1")).Path
        $raw = [System.IO.File]::ReadAllText($libPath)
        ($raw -match "'bare main'") | Should -BeTrue
        ($raw -match "'ambiguous title'") | Should -BeTrue
        ($raw -match "'unclassifiable'") | Should -BeTrue
        ($raw -match "Copy-exe identity FIRST") | Should -BeTrue
    }

    It 'attributes a window by its copy-exe root (definitive exe-copy signal)' {
        $procs = @(
            (New-FakeProc -Id 100 -Parent 1 -Name 'ZCode-Blue.exe' -Cmd '"C:\install\ZCode-Blue.exe"'),
            (New-FakeProc -Id 101 -Parent 100 -Name 'ZCode-Blue.exe' -Cmd '"C:\install\ZCode-Blue.exe" --type=renderer')
        )
        $wins = @((New-FakeWin -Id 100 -Handle 0x210001 -Title 'ZCode'))
        $rows = @(Get-GhostSuiteWindowClassification -Suite zcode -Procs $procs -Windows $wins)
        $rows.Count | Should -Be 1
        $rows[0].Instance | Should -Be 'Second'
        $rows[0].Color | Should -Be 'Blue'
        $rows[0].Signal | Should -Be 'exe copy'
    }

    It 'climbs from a renderer window pid to the root and claims via the subtree markers' {
        $procs = @(
            (New-FakeProc -Id 200 -Parent 1 -Name 'ZCode.exe' -Cmd '"C:\install\ZCode.exe"'),
            (New-FakeProc -Id 201 -Parent 200 -Name 'ZCode.exe' -Cmd '"C:\install\ZCode.exe" --type=utility --user-data-dir=C:\Users\X\AppData\Roaming\ZCode-Third')
        )
        $wins = @((New-FakeWin -Id 200 -Handle 0x210002 -Title 'ZCode Green'))
        $rows = @(Get-GhostSuiteWindowClassification -Suite zcode -Procs $procs -Windows $wins)
        $rows[0].Instance | Should -Be 'Third'
        $rows[0].Signal | Should -Be 'markers'
    }

    It 'copy-exe identity wins even mid-splash (root cmdline before any child exists)' {
        $procs = @(New-FakeProc -Id 300 -Parent 1 -Name 'ZCode-Red.exe' -Cmd '"C:\install\ZCode-Red.exe"')
        $wins = @((New-FakeWin -Id 300 -Handle 0x210003 -Title 'ZCode'))
        $rows = @(Get-GhostSuiteWindowClassification -Suite zcode -Procs $procs -Windows $wins)
        $rows[0].Instance | Should -Be 'Fifth'
        $rows[0].Signal | Should -Be 'exe copy' -Because 'the root IS the clone copy even before children carry markers'
    }

    It 'an unmarked tree is the suite Primary (bare-launch rule)' {
        $procs = @(
            (New-FakeProc -Id 400 -Parent 1 -Name 'ZCode.exe' -Cmd '"C:\install\ZCode.exe"'),
            (New-FakeProc -Id 401 -Parent 400 -Name 'ZCode.exe' -Cmd '"C:\install\ZCode.exe" --type=renderer')
        )
        $wins = @((New-FakeWin -Id 400 -Handle 0x210004 -Title 'ZCode'))
        $rows = @(Get-GhostSuiteWindowClassification -Suite zcode -Procs $procs -Windows $wins)
        $rows[0].Instance | Should -Be 'Primary'
        $rows[0].Signal | Should -Be 'bare main'
    }

    It 'an autoclaw2 stock-exe main carries the honest stock-exe note on the bare-main row' {
        $procs = @(New-FakeProc -Id 500 -Parent 1 -Name 'AutoClaw2.exe' -Cmd '"C:\install\AutoClaw2.exe"')
        $wins = @((New-FakeWin -Id 500 -Handle 0x210005 -Title 'AutoClaw'))
        $rows = @(Get-GhostSuiteWindowClassification -Suite autoclaw2 -Procs $procs -Windows $wins)
        $rows[0].Instance | Should -Be 'Primary'
        $rows[0].Note | Should -Match 'stock-exe clones \(env-only markers\)'
    }

    It 'a WMI-miss window falls back to the title map (single match = title signal)' {
        $wins = @((New-FakeWin -Id 900 -Handle 0x210006 -Title 'OpenCode Yellow'))
        $rows = @(Get-GhostSuiteWindowClassification -Suite opencode -Procs @() -Windows $wins)
        $rows[0].Instance | Should -Be 'c2'
        $rows[0].Color | Should -Be 'Yellow'
        $rows[0].Signal | Should -Be 'title'
    }

    It '>1 WMI-miss windows sharing one mapped title all report ambiguous (stamping skipped upstream)' {
        $wins = @(
            (New-FakeWin -Id 910 -Handle 0x210007 -Title 'OpenCode Green'),
            (New-FakeWin -Id 911 -Handle 0x210008 -Title 'OpenCode Green')
        )
        $rows = @(Get-GhostSuiteWindowClassification -Suite opencode -Procs @() -Windows $wins)
        $rows.Count | Should -Be 2
        foreach ($row in $rows) {
            $row.Instance | Should -Be '' -Because 'an ambiguous title never claims an instance'
            $row.Signal | Should -Be 'ambiguous title'
            $row.Note | Should -Match 'ambiguous'
        }
    }

    It 'a WMI-miss zcode window titled bare "ZCode" is unclassifiable (Primary never guesses from the bare title)' {
        $wins = @((New-FakeWin -Id 920 -Handle 0x210009 -Title 'ZCode'))
        $rows = @(Get-GhostSuiteWindowClassification -Suite zcode -Procs @() -Windows $wins)
        $rows[0].Instance | Should -Be ''
        $rows[0].Signal | Should -Be 'unclassifiable'
        $rows[0].Note | Should -Match 'never guessed'
    }

    It 'an autoclaw2 WMI-miss window is unclassifiable (env-only suite, empty title map)' {
        $wins = @((New-FakeWin -Id 930 -Handle 0x21000A -Title 'AutoClaw'))
        $rows = @(Get-GhostSuiteWindowClassification -Suite autoclaw2 -Procs @() -Windows $wins)
        $rows[0].Signal | Should -Be 'unclassifiable'
        $rows[0].Note | Should -Match 'no title-map match'
    }

    It 'the terminal-agent suites have no window surface (ValidateSet rejects them)' {
        { Get-GhostSuiteWindowClassification -Suite claudecode -Procs @() -Windows @() } | Should -Throw
        { Get-GhostSuiteWindowClassification -Suite codex -Procs @() -Windows @() } | Should -Throw
    }
}
