#Requires -Version 5.1
<#
.SYNOPSIS
  Resident WorkBuddy AI chat sync watcher - keeps Primary + clones converged.

.DESCRIPTION
  Polls the cheap per-profile store signature (sessions rows + transcript
  size/mtime) every -IntervalSeconds and runs tools\sync_workbuddy_chats.ps1
  -Apply when anything changed. Running targets are skipped by the sync tool
  (a running WorkBuddy instance keeps its chat list in memory - synced chats
  show after it restarts), so the watcher converges profiles as they close
  and as new chats appear anywhere.

  Single instance: named mutex GhostWorkBuddyChatSyncWatcher (a second copy
  exits 0 with a note).

  Modes:
    default            - loop forever (detached window / Startup shortcut).
    -RunOnce           - one signature check + (if changed) one sync pass.
    -DryRun            - pass -DryRun to the sync tool (plan only).
    -InstallAutostart  - create the Startup shortcut
                         "WorkBuddy chat sync watcher.lnk" (opt-in).
    -RemoveAutostart   - remove it; a resident autostart watcher exits at
                         its next interval because -RequireAutostart sees
                         the shortcut gone.
    -RequireAutostart  - exit 0 immediately when the shortcut is missing.

  Log: %LOCALAPPDATA%\watch-workbuddy-chat-sync\chat-sync.log

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\watch_workbuddy_chat_sync.ps1 -RunOnce -DryRun
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\watch_workbuddy_chat_sync.ps1 -InstallAutostart
#>
[CmdletBinding()]
param(
    [switch]$RunOnce,
    [switch]$DryRun,
    [string]$Target = 'All',
    [ValidateRange(10, 900)]
    [int]$IntervalSeconds = 30,
    [switch]$InstallAutostart,
    [switch]$RemoveAutostart,
    [switch]$RequireAutostart,
    [switch]$Quiet,
    [string]$PrimaryConfigDir,
    [string]$ClonesRoot
)
$ErrorActionPreference = 'Stop'

if ($InstallAutostart -and $RemoveAutostart) { throw 'Choose -InstallAutostart or -RemoveAutostart, not both.' }
$targetLabels = @('All', 'Primary', 'c1', 'c2', 'c3', 'c4', 'c5')
$canonicalTarget = @($targetLabels | Where-Object { $_ -ieq $Target })
if (-not $canonicalTarget) { throw "Unknown WorkBuddy profile target: $Target" }
$Target = $canonicalTarget[0]

$repo = Split-Path -Parent $PSScriptRoot
$syncTool = Join-Path $PSScriptRoot 'sync_workbuddy_chats.ps1'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$startup = Join-Path ([Environment]::GetFolderPath('Startup')) 'WorkBuddy chat sync watcher.lnk'
$autostartArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -RequireAutostart' -f $PSCommandPath
$localAppData = $env:LOCALAPPDATA
if (-not $localAppData) { $localAppData = [Environment]::GetFolderPath('LocalApplicationData') }
$logDir = Join-Path $localAppData 'watch-workbuddy-chat-sync'
$logPath = Join-Path $logDir 'chat-sync.log'

function Write-WatcherLog {
    param([string]$Line)
    try {
        if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        [System.IO.File]::AppendAllText($logPath, ("[{0}] {1}{2}" -f $stamp, $Line, [Environment]::NewLine), (New-Object System.Text.UTF8Encoding($false)))
    } catch { [void]$_ }
}

# --- Autostart shortcut management (opt-in) ---------------------------------------
if ($InstallAutostart -or $RemoveAutostart) {
    $wsh = New-Object -ComObject WScript.Shell
    if (Test-Path -LiteralPath $startup) {
        $old = $wsh.CreateShortcut($startup)
        if ($old.TargetPath -ine $psExe -or -not $old.Arguments.Contains('watch_workbuddy_chat_sync.ps1')) {
            throw "Refusing to modify a foreign shortcut: $startup"
        }
    }
    if ($RemoveAutostart) {
        if (Test-Path -LiteralPath $startup) { Remove-Item -LiteralPath $startup -Force }
        if (Test-Path -LiteralPath $startup) { throw 'Autostart removal did not verify.' }
        Write-Host 'WorkBuddy chat sync autostart is off. Its startup-managed watcher exits at the next interval.'
    } else {
        $link = $wsh.CreateShortcut($startup)
        $link.TargetPath = $psExe
        $link.Arguments = $autostartArgs
        $link.WorkingDirectory = $repo
        $link.Description = 'GHOST WorkBuddy local chat sync (closed-target writes only)'
        $link.Save()
        $check = $wsh.CreateShortcut($startup)
        if ($check.TargetPath -ine $psExe -or $check.Arguments -cne $autostartArgs) {
            throw 'Autostart shortcut did not verify.'
        }
        Write-Host "WorkBuddy chat sync autostart verified: $startup"
    }
    exit 0
}

if ($RequireAutostart -and -not (Test-Path -LiteralPath $startup)) { exit 0 }

# --- Single-instance mutex (RunOnce is exempt) -------------------------------------
$mutex = $null
if (-not $RunOnce) {
    $created = $false
    $mutex = New-Object System.Threading.Mutex($false, 'GhostWorkBuddyChatSyncWatcher', [ref]$created)
    if (-not $created) {
        Write-Host 'WorkBuddy chat sync watcher is already running - this copy exits.'
        $mutex.Dispose()
        exit 0
    }
}

try {
    # Pure helpers (lockfile/process running probe, profile descriptors).
    . (Join-Path $PSScriptRoot 'workbuddy_chat_sync_lib.ps1')

    . (Join-Path $repo 'src\windows\identity_utils.ps1')
    $python = Get-PythonCommandInfo
    if (-not $python) { Write-Host '[FAILED] Python 3 not found.' -ForegroundColor Red; exit 1 }
    $cli = Get-GhostPythonCli
    if (-not $cli) { $cli = Join-Path $repo 'src\python\ghost_cli.py' }
    Set-GhostConsoleUtf8

    function Invoke-WbSig([hashtable]$payload) {
        $json = $payload | ConvertTo-Json -Depth 8 -Compress
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
        $out = & $python $cli 'wb-chat-signature' $b64
        if ($LASTEXITCODE -ne 0) { throw "wb-chat-signature failed (exit $LASTEXITCODE): $($out -join ' ')" }
        return (($out | Select-Object -First 1) | ConvertFrom-Json).signature
    }

    if (-not $PrimaryConfigDir) { $PrimaryConfigDir = Join-Path $env:USERPROFILE '.workbuddy-ai' }
    if (-not $ClonesRoot) { $ClonesRoot = Join-Path $env:USERPROFILE 'WorkBuddyClonesHome' }

    $lastSig = ''
    $exitCode = 0
    while ($true) {
        $profiles = @(Get-WbProfileDescriptors -PrimaryConfig $PrimaryConfigDir -ClonesRootPath $ClonesRoot)
        $sig = ''
        if ($profiles.Count -gt 0) {
            $desc = @($profiles | ForEach-Object { @{ label = $_.label; config_dir = $_.config_dir; running = $_.running } })
            $sig = Invoke-WbSig @{ profiles = $desc }
            # Running-state changes are trigger events too: a target that just
            # CLOSED is now syncable, and the store signature alone would not
            # change when the user simply quits the app.
            $runState = (@($profiles | ForEach-Object { if ($_.running) { "$($_.label)=running" } else { "$($_.label)=closed" } }) -join ',')
            $sig = $sig + '|' + $runState
        }
        if ($sig -ne $lastSig) {
            $lastSig = $sig
            $syncArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $syncTool, '-Apply', '-Target', $Target)
            if ($DryRun) { $syncArgs += '-DryRun' }
            if ($Quiet) { $syncArgs += '-Quiet' }
            $out = & $psExe @syncArgs 2>&1
            $code = $LASTEXITCODE
            $tail = (@($out | ForEach-Object { "$_" }) -join ' | ')
            if ($tail.Length -gt 600) { $tail = $tail.Substring(0, 600) + '...' }
            Write-WatcherLog ("sync pass sig={0} exit={1} {2}" -f $sig.Substring(0, [Math]::Min(12, $sig.Length)), $code, $tail)
            if (-not $Quiet) { Write-Host ("[{0}] sync pass exit={1}" -f (Get-Date).ToString('HH:mm:ss'), $code) }
            $exitCode = $code
            if ($RunOnce) { break }
        } elseif ($RunOnce) {
            Write-WatcherLog 'no change'
            break
        }
        Start-Sleep -Seconds $IntervalSeconds
    }
    exit $exitCode
} finally {
    if ($mutex) {
        try { $mutex.ReleaseMutex() } catch { [void]$_ }
        $mutex.Dispose()
    }
}
