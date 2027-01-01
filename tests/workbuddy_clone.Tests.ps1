# Pester tests for the WorkBuddy clone suite's pure helpers + static wiring.
#
# Both scripts carry dot-source guards: dot-sourcing defines the helper
# functions and RETURNS before any mutation/elevation/launch path runs, so
# these tests exercise the safety-critical mapping logic (target roots,
# All-mode order, marker tables, device-UUID shape, version resolution)
# without touching any real profile.

Describe 'reset_workbuddy helpers' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\windows\reset_workbuddy.ps1')
    }

    Context 'Get-WorkBuddyTargetRoots' {

        It 'maps Primary to ~\.workbuddy-ai with app\session profile' {
            $r = Get-WorkBuddyTargetRoots -Label 'Primary'
            $config = Join-Path $env:USERPROFILE '.workbuddy-ai'
            $r.Config | Should -Be $config
            $r.UserData | Should -Be (Join-Path $config 'app')
            $r.Session | Should -Be (Join-Path $config 'app\session')
            $r.CloneHome | Should -BeNullOrEmpty
        }

        It 'maps clones to their WorkBuddyClonesHome config dirs' {
            foreach ($k in @('c1', 'c2', 'c3', 'c4', 'c5')) {
                $r = Get-WorkBuddyTargetRoots -Label $k
                $cloneHome = Join-Path (Join-Path $env:USERPROFILE 'WorkBuddyClonesHome') $k
                $config = Join-Path $cloneHome '.workbuddy-ai'
                $r.CloneHome | Should -Be $cloneHome
                $r.Config | Should -Be $config
                $r.UserData | Should -Be (Join-Path $config 'app')
                $r.Session | Should -Be (Join-Path $config 'app\session')
            }
        }
    }

    Context 'Get-WorkBuddyTargetOrder' {

        It 'orders All as clones first, Primary LAST' {
            $order = Get-WorkBuddyTargetOrder -Label 'All'
            $order | Should -Be @('c1', 'c2', 'c3', 'c4', 'c5', 'Primary')
            $order[-1] | Should -Be 'Primary'
        }

        It 'passes a single target through' {
            Get-WorkBuddyTargetOrder -Label 'c2' | Should -Be @('c2')
            Get-WorkBuddyTargetOrder -Label 'Primary' | Should -Be @('Primary')
        }
    }

    Context 'Get-WorkBuddyTargetDisplay' {

        It 'uses the color-led display vocabulary with the frozen key in parens' {
            Get-WorkBuddyTargetDisplay -Label 'c1' | Should -Be 'Blue (c1)'
            Get-WorkBuddyTargetDisplay -Label 'c2' | Should -Be 'Yellow (c2)'
            Get-WorkBuddyTargetDisplay -Label 'c3' | Should -Be 'Green (c3)'
            Get-WorkBuddyTargetDisplay -Label 'c4' | Should -Be 'Red (c4)'
            Get-WorkBuddyTargetDisplay -Label 'c5' | Should -Be 'Orange (c5)'
            Get-WorkBuddyTargetDisplay -Label 'Primary' | Should -Be 'Primary'
        }
    }

    Context 'clone markers' {

        It 'matches each clone marker against its own clone-home path only' {
            $cmdlineFor = {
                param($k)
                'WorkBuddyAI-app.exe --type=renderer --user-data-dir="C:\Users\X\WorkBuddyClonesHome\' + $k + '\.workbuddy-ai\app"'
            }
            foreach ($k in @('c1', 'c2', 'c3', 'c4', 'c5')) {
                $cmd = & $cmdlineFor $k
                $hit = $false
                foreach ($m in $script:WorkBuddyCloneMarkers[$k]) { if ($cmd -like $m) { $hit = $true } }
                $hit | Should -BeTrue
                foreach ($other in @('c1', 'c2', 'c3', 'c4', 'c5') | Where-Object { $_ -ne $k }) {
                    $otherHit = $false
                    foreach ($m in $script:WorkBuddyCloneMarkers[$other]) { if ($cmd -like $m) { $otherHit = $true } }
                    $otherHit | Should -BeFalse
                }
            }
        }

        It 'never deletes workbuddy.db (chats are preserved by design)' {
            $raw = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\src\windows\reset_workbuddy.ps1') -Raw
            ($raw -match "Join-Path .workbuddy\.db") | Should -BeFalse
            ($raw -match 'PRESERVED by design: workbuddy\.db') | Should -BeTrue
        }
    }

    Context 'New-WorkBuddyResetUuid' {

        It 'mints distinct RFC4122 v4 UUIDs' {
            $a = New-WorkBuddyResetUuid
            $b = New-WorkBuddyResetUuid
            $a | Should -Match '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
            $b | Should -Match '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
            $a | Should -Not -Be $b
        }
    }
}

Describe 'launch_workbuddy_clone helpers' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\src\windows\launch_workbuddy_clone.ps1')
    }

    Context 'New-WorkBuddyDeviceUuid + Test-WorkBuddyDeviceIdShape' {

        It 'mints v4 UUIDs the app validator accepts' {
            $id = New-WorkBuddyDeviceUuid
            $id | Should -Match '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
            (Test-WorkBuddyDeviceIdShape $id) | Should -BeTrue
        }

        It 'accepts the app validator shape (8-64 chars of [a-z0-9-]) and rejects junk' {
            (Test-WorkBuddyDeviceIdShape 'abc12345') | Should -BeTrue
            (Test-WorkBuddyDeviceIdShape 'ABCDEF12') | Should -BeTrue   # the app lowercases first
            (Test-WorkBuddyDeviceIdShape 'short') | Should -BeFalse
            (Test-WorkBuddyDeviceIdShape 'has space in it') | Should -BeFalse
            (Test-WorkBuddyDeviceIdShape '') | Should -BeFalse
            (Test-WorkBuddyDeviceIdShape $null) | Should -BeFalse
        }
    }

    Context 'Resolve-WorkBuddyAppExe' {

        It 'picks the newest versions\<ver> by [version] order, honors the pin, and misses cleanly' {
            $root = Join-Path $env:TEMP ('wb-resolve-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            try {
                foreach ($v in @('5.9.0', '5.14.0', '5.13.4')) {
                    $dir = Join-Path $root "versions\$v"
                    New-Item -ItemType Directory -Path $dir -Force | Out-Null
                    New-Item -ItemType File -Path (Join-Path $dir 'WorkBuddyAI-app.exe') -Force | Out-Null
                }
                # a version dir WITHOUT the exe must not win
                $emptyDir = Join-Path $root 'versions\9.9.9'
                New-Item -ItemType Directory -Path $emptyDir -Force | Out-Null

                $exe = Resolve-WorkBuddyAppExe -InstallRoot $root
                # Enumerate the expected child: CI exposes TEMP as an 8.3
                # path, while resolver enumeration returns the long form.
                $expected = Get-ChildItem -LiteralPath (Join-Path $root 'versions\5.14.0') -Filter 'WorkBuddyAI-app.exe' |
                    Select-Object -First 1 -ExpandProperty FullName
                $exe | Should -Be $expected

                $pinned = Resolve-WorkBuddyAppExe -InstallRoot $root -PinDir (Join-Path $root 'versions\5.13.4')
                $expectedPin = Get-ChildItem -LiteralPath (Join-Path $root 'versions\5.13.4') -Filter 'WorkBuddyAI-app.exe' |
                    Select-Object -First 1 -ExpandProperty FullName
                $pinned | Should -Be $expectedPin

                $missingPin = Resolve-WorkBuddyAppExe -InstallRoot $root -PinDir (Join-Path $root 'versions\0.0.1')
                $missingPin | Should -BeNullOrEmpty

                $noRoot = Resolve-WorkBuddyAppExe -InstallRoot (Join-Path $root 'does-not-exist')
                $noRoot | Should -BeNullOrEmpty
            } finally {
                Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Context 'instance definitions' {

        It 'maps c1..c5 to colors, instance numbers 2..6 and aumid suffixes' {
            $expected = @(
                @{ Key = 'c1'; Color = 'Blue';   Num = 2; Suffix = 'c1' },
                @{ Key = 'c2'; Color = 'Yellow'; Num = 3; Suffix = 'c2' },
                @{ Key = 'c3'; Color = 'Green';  Num = 4; Suffix = 'c3' },
                @{ Key = 'c4'; Color = 'Red';    Num = 5; Suffix = 'c4' },
                @{ Key = 'c5'; Color = 'Orange'; Num = 6; Suffix = 'c5' }
            )
            foreach ($e in $expected) {
                $InstanceDefs[$e.Key].Color | Should -Be $e.Color
                $InstanceDefs[$e.Key].InstanceNumber | Should -Be $e.Num
                $InstanceDefs[$e.Key].AumidSuffix | Should -Be $e.Suffix
            }
        }
    }
}

Describe 'workbuddy suite wiring (static)' {

    BeforeAll {
        $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
        $script:LauncherRaw = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src\windows\launch_workbuddy_clone.ps1') -Raw
        $script:WatcherRaw = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'tools\watch_workbuddy_taskbar.ps1') -Raw
        $script:LibRaw = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'tools\suite_status_lib.ps1') -Raw
        $script:BatRaw = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'GHOST.bat') -Raw
    }

    It 'launcher sets all five WORKBUDDY_* env levers' {
        foreach ($name in @('WORKBUDDY_CONFIG_DIR', 'CODEBUDDY_CONFIG_DIR', 'WORKBUDDY_USER_DATA_DIR', 'WORKBUDDY_INSTANCE_NUMBER', 'WORKBUDDY_DEVICE_ID')) {
            ($script:LauncherRaw -match [regex]::Escape($name)) | Should -BeTrue -Because $name
        }
    }

    It 'exe identity: the patch tool exists, the launcher wires step [2b/4], and the lib CopyExe names match the copies' {
        $patchPath = Join-Path $script:RepoRoot 'tools\patch_workbuddy_exe_identity.ps1'
        (Test-Path -LiteralPath $patchPath) | Should -BeTrue
        $patchRaw = Get-Content -LiteralPath $patchPath -Raw
        ($patchRaw -match 'Invoke-GhostExeIdentityPatch') | Should -BeTrue
        ($patchRaw -match 'WorkBuddyAI-Blue\.exe') | Should -BeTrue
        ($script:LauncherRaw -match 'patch_workbuddy_exe_identity\.ps1') | Should -BeTrue
        ($script:LauncherRaw -match '\[2b/4\]') | Should -BeTrue
        foreach ($c in @('Blue', 'Yellow', 'Green', 'Red', 'Orange')) {
            ($script:LibRaw -match [regex]::Escape("WorkBuddyAI-$c.exe")) | Should -BeTrue -Because "lib CopyExe for $c"
        }
    }

    It 'launcher and watcher share the one mutex name' {
        ($script:LauncherRaw -match 'GhostWorkBuddyTaskbarWatcher') | Should -BeTrue
        ($script:WatcherRaw -match 'GhostWorkBuddyTaskbarWatcher') | Should -BeTrue
    }

    It 'watcher accepts exe-copy classification so colored-exe clones get stamped' {
        ($script:WatcherRaw -match 'if \(\$row\.Signal -in @\(''exe copy'', ''markers'', ''bare main'', ''title''\)\)') | Should -BeTrue
    }

    It 'the suite lib carries the workbuddy entry with lock probe, markers and [N] titles' {
        ($script:LibRaw -match "'workbuddy' = @{") | Should -BeTrue
        ($script:LibRaw -match "WorkBuddyClonesHome\\c1") | Should -BeTrue
        ($script:LibRaw -match [regex]::Escape('WorkBuddy AI [2]')) | Should -BeTrue
        ($script:LibRaw -match [regex]::Escape('WorkBuddy AI [6]')) | Should -BeTrue
        ($script:LibRaw -match [regex]::Escape('.workbuddy-ai\app\lockfile')) | Should -BeTrue
    }

    It 'GHOST.bat wires the WorkBuddy submenu, resolver, gids 139-161 and [8] main-menu entry' {
        ($script:BatRaw -match ':WORKBUDDY\r?\n') | Should -BeTrue
        ($script:BatRaw -match ':WorkBuddyOne') | Should -BeTrue
        ($script:BatRaw -match ':RunWorkBuddyReset') | Should -BeTrue
        ($script:BatRaw -match ':ConfirmWorkBuddyReset') | Should -BeTrue
        foreach ($gid in 139..161) {
            ($script:BatRaw -match ('"' + $gid + '"')) | Should -BeTrue -Because "gid $gid dispatched"
        }
        ($script:BatRaw -match 'WorkBuddy Multi-Instance') | Should -BeTrue
    }

    It 'menu.json carries the WorkBuddy section with gids 139-161' {
        $menu = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src\desktop\menu.json') -Raw | ConvertFrom-Json
        $sec = @($menu.sections | Where-Object { $_.name -eq 'WorkBuddy' })
        $sec.Count | Should -Be 1
        $gids = @($sec[0].rows | ForEach-Object { $_.gid })
        $gids | Should -Be @(139..161)
    }

    It 'all five branding dirs carry tray_icon.ico + icon_windows.png' {
        foreach ($c in @('blue', 'yellow', 'green', 'red', 'orange')) {
            $dir = Join-Path $script:RepoRoot "tools\workbuddy-$c-branding"
            (Test-Path -LiteralPath (Join-Path $dir 'tray_icon.ico')) | Should -BeTrue -Because "workbuddy-$c-branding tray_icon.ico"
            (Test-Path -LiteralPath (Join-Path $dir 'icon_windows.png')) | Should -BeTrue -Because "workbuddy-$c-branding icon_windows.png"
        }
    }

    It 'new scripts follow the repo hygiene rule (CRLF + UTF-8 BOM, #Requires 5.1 first)' {
        foreach ($rel in @(
            'src\windows\launch_workbuddy_clone.ps1',
            'src\windows\launch_workbuddy_clones_all.ps1',
            'src\windows\reset_workbuddy.ps1',
            'tools\install_workbuddy_clone_shortcuts.ps1',
            'tools\watch_workbuddy_taskbar.ps1',
            'tools\sync_workbuddy_chats.ps1',
            'tools\watch_workbuddy_chat_sync.ps1',
            'tools\workbuddy_chat_sync_lib.ps1'
        )) {
            $path = Join-Path $script:RepoRoot $rel
            $bytes = [System.IO.File]::ReadAllBytes($path)
            ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeTrue -Because "$rel BOM"
            $text = [System.Text.Encoding]::UTF8.GetString($bytes)
            ($text -match "(?<!`r)`n") | Should -BeFalse -Because "$rel CRLF-only"
            ($text -match '\A﻿(#Requires -Version 5\.1|#requires -Version 5\.1)') | Should -BeTrue -Because "$rel #Requires first line"
        }
    }
}
Describe 'workbuddy window classification (Primary-title guard)' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..\tools\suite_status_lib.ps1')
    }

    It 'a bare "WorkBuddy AI" window wins over the exe-copy signal (Primary launched from a colored copy)' {
        $procs = @(
            [pscustomobject]@{ ProcessId = 100; ParentProcessId = 1; Name = 'WorkBuddyAI-Green.exe'; CommandLine = '"C://Users//FOTE//AppData//Local//Programs//WorkBuddyAI//versions//5.13.4//WorkBuddyAI-Green.exe"' },
            [pscustomobject]@{ ProcessId = 101; ParentProcessId = 100; Name = 'WorkBuddyAI-Green.exe'; CommandLine = '"C://x//WorkBuddyAI-Green.exe" --type=renderer --user-data-dir="C://Users//FOTE//.workbuddy-ai//app"' }
        )
        $windows = @([pscustomobject]@{ Id = 101; MainWindowHandle = 1; MainWindowTitle = 'WorkBuddy AI' })
        $rows = @(Get-GhostSuiteWindowClassification -Suite workbuddy -Procs $procs -Windows $windows)
        $rows.Count | Should -Be 1
        $rows[0].Instance | Should -Be 'Primary'
        $rows[0].Signal | Should -Be 'bare main'
        $rows[0].Note | Should -Match 'WorkBuddyAI-Green\.exe'
    }

    It 'a "[N]"-titled clone window still classifies from its exe copy' {
        $procs = @(
            [pscustomobject]@{ ProcessId = 200; ParentProcessId = 1; Name = 'WorkBuddyAI-Blue.exe'; CommandLine = '"C://x//WorkBuddyAI-Blue.exe"' },
            [pscustomobject]@{ ProcessId = 201; ParentProcessId = 200; Name = 'WorkBuddyAI-Blue.exe'; CommandLine = '"C://x//WorkBuddyAI-Blue.exe" --type=renderer --user-data-dir="C://Users//FOTE//WorkBuddyClonesHome//c1//.workbuddy-ai//app"' }
        )
        $windows = @([pscustomobject]@{ Id = 201; MainWindowHandle = 1; MainWindowTitle = 'WorkBuddy AI [2]' })
        $rows = @(Get-GhostSuiteWindowClassification -Suite workbuddy -Procs $procs -Windows $windows)
        $rows.Count | Should -Be 1
        $rows[0].Instance | Should -Be 'c1'
        $rows[0].Signal | Should -Be 'exe copy'
    }
}
