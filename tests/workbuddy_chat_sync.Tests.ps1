# SPDX-License-Identifier: Apache-2.0
# Pester tests for the WorkBuddy AI chat sync suite:
#   tools/workbuddy_chat_sync_lib.ps1   - pure helpers (dot-sourced)
#   tools/sync_workbuddy_chats.ps1      - preview / apply / revert orchestrator
#   tools/watch_workbuddy_chat_sync.ps1 - resident watcher
#   src/windows/launch_workbuddy_clone.ps1 - pre-launch hook + env strip
# The store-level behaviour (plan/apply/merge/revert) is covered by
# tests/python/test_ghost_workbuddy.py; this file pins the launcher wiring
# and exercises the PS orchestration against %TEMP% fixtures.

BeforeAll {
    $script:Repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:SyncPath = Join-Path $Repo 'tools\sync_workbuddy_chats.ps1'
    $script:WatchPath = Join-Path $Repo 'tools\watch_workbuddy_chat_sync.ps1'
    $script:LibPath = Join-Path $Repo 'tools\workbuddy_chat_sync_lib.ps1'
    $script:SyncRaw = Get-Content -LiteralPath $SyncPath -Raw
    $script:WatchRaw = Get-Content -LiteralPath $WatchPath -Raw
    $script:LauncherRaw = Get-Content -LiteralPath (Join-Path $Repo 'src\windows\launch_workbuddy_clone.ps1') -Raw
    $script:BatRaw = Get-Content -LiteralPath (Join-Path $Repo 'GHOST.bat') -Raw
    $script:Menu = Get-Content -LiteralPath (Join-Path $Repo 'src\desktop\menu.json') -Raw | ConvertFrom-Json
    . $script:LibPath
}

Describe 'WorkBuddy chat sync - wiring (static)' {

    It 'all three scripts parse and follow the repo hygiene rule (BOM + CRLF + #Requires 5.1)' {
        foreach ($path in @($SyncPath, $WatchPath, $LibPath)) {
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
            $errors.Count | Should -Be 0 -Because "$path parse errors"
            $bytes = [System.IO.File]::ReadAllBytes($path)
            ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeTrue -Because "$path BOM"
            $text = [System.Text.Encoding]::UTF8.GetString($bytes)
            ($text -match "(?<!`r)`n") | Should -BeFalse -Because "$path CRLF-only"
            ($text -match '\A\uFEFF(#Requires -Version 5\.1|#requires -Version 5\.1)') | Should -BeTrue -Because "$path #Requires first"
        }
    }

    It 'GHOST.bat wires WorkBuddy [19]-[21] to gids 157-159' {
        foreach ($gid in 157..161) {
            ($BatRaw -match ('"' + $gid + '"')) | Should -BeTrue -Because "gid $gid dispatched"
        }
        ($BatRaw -match 'call :Opt 19 "Preview chat sync"') | Should -BeTrue
        ($BatRaw -match 'call :Opt 20 "Sync chats now"') | Should -BeTrue
        ($BatRaw -match 'call :Opt 21 "Chat sync watcher"') | Should -BeTrue
        ($BatRaw -match 'if "%~1"=="19" set "RESOLVED=157"') | Should -BeTrue
        ($BatRaw -match 'if "%~1"=="20" set "RESOLVED=158"') | Should -BeTrue
        ($BatRaw -match 'if "%~1"=="21" set "RESOLVED=159"') | Should -BeTrue
        ($BatRaw -match 'call :Run "tools\\sync_workbuddy_chats\.ps1" -Apply') | Should -BeTrue
        ($BatRaw -match 'call :Detached "WorkBuddy Chat Sync Watcher"') | Should -BeTrue
        ($BatRaw -match 'call :Run "tools\\watch_workbuddy_chat_sync\.ps1" -InstallAutostart') | Should -BeTrue
        ($BatRaw -match 'call :Run "tools\\watch_workbuddy_chat_sync\.ps1" -RemoveAutostart') | Should -BeTrue
    }

    It 'menu.json carries the three chat-sync rows in the WorkBuddy section' {
        $sec = @($Menu.sections | Where-Object { $_.name -eq 'WorkBuddy' })[0]
        $rows = @($sec.rows | Where-Object { $_.gid -in 157, 158, 159, 160, 161 })
        $rows.Count | Should -Be 5
        ($rows | Where-Object { $_.gid -eq 157 }).script | Should -Be 'tools/sync_workbuddy_chats.ps1'
        ($rows | Where-Object { $_.gid -eq 157 }).mode | Should -Be 'inline'
        ($rows | Where-Object { $_.gid -eq 158 }).args | Should -Be @('-Apply')
        ($rows | Where-Object { $_.gid -eq 159 }).script | Should -Be 'tools/watch_workbuddy_chat_sync.ps1'
        ($rows | Where-Object { $_.gid -eq 159 }).mode | Should -Be 'detached'
        ($rows | Where-Object { $_.gid -eq 160 }).args | Should -Be @('-InstallAutostart')
        ($rows | Where-Object { $_.gid -eq 161 }).args | Should -Be @('-RemoveAutostart')
    }

    It 'the launcher runs a pre-launch chat sync pass and strips Electron-as-Node env vars' {
        ($LauncherRaw -match '\[2c/4\] Chat sync') | Should -BeTrue
        ($LauncherRaw -match 'sync_workbuddy_chats\.ps1') | Should -BeTrue
        ($LauncherRaw -match '-Instance \$Instance -Apply -Quiet') | Should -BeTrue
        ($LauncherRaw -match "ELECTRON_RUN_AS_NODE") | Should -BeTrue
        ($LauncherRaw -match "NODE_OPTIONS") | Should -BeTrue
    }

    It 'the watcher is single-instance (mutex), logs under watch-workbuddy-chat-sync and has opt-in autostart' {
        ($WatchRaw -match 'GhostWorkBuddyChatSyncWatcher') | Should -BeTrue
        ($WatchRaw -match 'watch-workbuddy-chat-sync') | Should -BeTrue
        ($WatchRaw -match 'WorkBuddy chat sync watcher\.lnk') | Should -BeTrue
        ($WatchRaw -match '-InstallAutostart') | Should -BeTrue
        ($WatchRaw -match '-RequireAutostart') | Should -BeTrue
        ($WatchRaw -match "wb-chat-signature") | Should -BeTrue
    }

    It 'the sync tool gates running targets and never writes into them without -AllowRunning' {
        ($SyncRaw -match 'if \(\$t\.running -and -not \$AllowRunning\)') | Should -BeTrue
        ($SyncRaw -match 'Write-Warning') | Should -BeTrue
        ($SyncRaw -match '\.ghost-chat-sync-manifest\.json') | Should -BeTrue
        ($SyncRaw -match '\.ghost-chat-sync-backups') | Should -BeTrue
        ($SyncRaw -match '\.ghost-chat-sync-audit\.jsonl') | Should -BeTrue
        ($SyncRaw -match '-ReclaimOwners') | Should -BeTrue
        ($SyncRaw -match 'wb-chat-reclaim') | Should -BeTrue
    }
}

Describe 'WorkBuddy chat sync - pure helpers' {

    It 'Test-WbLockfileHeld detects missing, free and exclusively held lockfiles' {
        $tmp = Join-Path $env:TEMP ("wb-lock-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        try {
            Test-WbLockfileHeld (Join-Path $tmp 'nope') | Should -BeFalse
            $lock = Join-Path $tmp 'lockfile'
            [System.IO.File]::WriteAllText($lock, '')
            Test-WbLockfileHeld $lock | Should -BeFalse
            $fs = [System.IO.File]::Open($lock, 'Open', 'ReadWrite', 'None')
            try {
                Test-WbLockfileHeld $lock | Should -BeTrue
            } finally {
                $fs.Close()
            }
            Test-WbLockfileHeld $lock | Should -BeFalse
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Resolve-WbLabel canonicalises case-insensitively and rejects unknown labels' {
        Resolve-WbLabel 'primary' | Should -Be 'Primary'
        Resolve-WbLabel 'C3' | Should -Be 'c3'
        Resolve-WbLabel 'c9' | Should -BeNullOrEmpty
        Resolve-WbLabel '' | Should -BeNullOrEmpty
    }

    It 'Get-WbProfileDescriptors maps Primary + existing clones with clone_home/config_dir' {
        $root = Join-Path $env:TEMP ("wb-desc-" + [guid]::NewGuid().ToString('N'))
        $primary = Join-Path $root 'primary\.workbuddy-ai'
        $clones = Join-Path $root 'clones'
        New-Item -ItemType Directory -Path $primary -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $clones 'c1\.workbuddy-ai') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $clones 'c3\.workbuddy-ai') -Force | Out-Null
        try {
            $list = @(Get-WbProfileDescriptors -PrimaryConfig $primary -ClonesRootPath $clones -NoProcessProbe)
            @($list | ForEach-Object { $_.label }) | Should -Be @('Primary', 'c1', 'c3')
            $c1 = $list | Where-Object { $_.label -eq 'c1' }
            $c1.config_dir | Should -Be (Join-Path $clones 'c1\.workbuddy-ai')
            $c1.clone_home | Should -Be (Join-Path $clones 'c1')
            $list | Where-Object { $_.label -eq 'Primary' } | ForEach-Object { $_.clone_home | Should -BeNullOrEmpty }
            foreach ($p in $list) { $p.running | Should -BeFalse }
        } finally {
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'WorkBuddy chat sync - orchestration (fixture profiles, no real data)' {

    It 'revert without -ImportId fails loudly (exit 1)' {
        $root = Join-Path $env:TEMP ("wb-orch-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $root 'primary\.workbuddy-ai') -Force | Out-Null
        try {
            $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $SyncPath `
                -PrimaryConfigDir (Join-Path $root 'primary\.workbuddy-ai') -ClonesRoot (Join-Path $root 'clones') -Revert 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 1
            ($out -match 'Revert needs -ImportId') | Should -BeTrue
        } finally {
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'a profile dir without workbuddy.db is reported BLOCKED db-missing and writes nothing' {
        $root = Join-Path $env:TEMP ("wb-orch-" + [guid]::NewGuid().ToString('N'))
        $primary = Join-Path $root 'primary\.workbuddy-ai'
        New-Item -ItemType Directory -Path $primary -Force | Out-Null
        try {
            $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $SyncPath `
                -PrimaryConfigDir $primary -ClonesRoot (Join-Path $root 'clones') 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0
            ($out -match '\[Primary\] BLOCKED: db-missing') | Should -BeTrue
            ($out -match 'preview only') | Should -BeTrue
            @(Get-ChildItem -LiteralPath $primary -Force).Count | Should -Be 0
        } finally {
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'no profiles at all exits 0 with a skip note' {
        $root = Join-Path $env:TEMP ("wb-orch-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        try {
            $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $SyncPath `
                -PrimaryConfigDir (Join-Path $root 'nope\.workbuddy-ai') -ClonesRoot (Join-Path $root 'clones') 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0
            ($out -match 'no WorkBuddy profiles found') | Should -BeTrue
        } finally {
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
