#Requires -Version 5.1
# Pure helpers shared by tools\sync_workbuddy_chats.ps1 and
# tools\watch_workbuddy_chat_sync.ps1 (dot-sourced; no side effects, no
# Python calls, safe to load from Pester tests).
#
# WorkBuddy profile layout (docs\WORKBUDDY_CLONES_SPEC.md §3):
#   Primary  %USERPROFILE%\.workbuddy-ai
#   clones   %USERPROFILE%\WorkBuddyClonesHome\c1..c5\.workbuddy-ai
# Running probe: Electron's single-instance lockfile (<config>\app\lockfile)
# held exclusively, OR a WorkBuddyAI* process whose command line carries the
# config dir (gpu/renderer/utility children always carry
# --user-data-dir=<config>\app; the bare main process line does not).

function Test-WbLockfileHeld {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'None')
        $fs.Close()
        return $false
    } catch { return $true }
}

function Resolve-WbLabel {
    # Canonical label spelling (Primary / c1..c5) or $null.
    param([string]$Name)
    foreach ($k in @('Primary', 'c1', 'c2', 'c3', 'c4', 'c5')) {
        if ($k -ieq $Name) { return $k }
    }
    return $null
}

function Get-WbProfileDescriptors {
    # Ordered profile descriptors: Primary first, then existing clones c1..c5.
    param([string]$PrimaryConfig, [string]$ClonesRootPath, [switch]$NoProcessProbe)
    $out = @()
    $candidates = @(@{ label = 'Primary'; clone_home = $null; config_dir = $PrimaryConfig })
    foreach ($k in @('c1', 'c2', 'c3', 'c4', 'c5')) {
        $cloneHome = Join-Path $ClonesRootPath $k
        $candidates += @{ label = $k; clone_home = $cloneHome; config_dir = (Join-Path $cloneHome '.workbuddy-ai') }
    }
    $procs = @()
    if (-not $NoProcessProbe) {
        try {
            $procs = @(Get-CimInstance Win32_Process -Filter "Name LIKE 'WorkBuddyAI%'" -ErrorAction SilentlyContinue)
        } catch { $procs = @() }
    }
    foreach ($c in $candidates) {
        if (-not (Test-Path -LiteralPath $c.config_dir)) { continue }
        $running = Test-WbLockfileHeld (Join-Path $c.config_dir 'app\lockfile')
        if (-not $running -and $procs.Count -gt 0) {
            $needle = $c.config_dir.ToLowerInvariant()
            foreach ($p in $procs) {
                if ($p.CommandLine -and $p.CommandLine.ToLowerInvariant().Contains($needle)) { $running = $true; break }
            }
        }
        $out += [pscustomobject]@{
            label      = $c.label
            clone_home = $c.clone_home
            config_dir = $c.config_dir
            running    = [bool]$running
        }
    }
    return $out
}
