#Requires -Version 5.1
<#
.SYNOPSIS
  WorkBuddy AI cross-instance chat sync (Primary + clones c1..c5).

.DESCRIPTION
  All-to-all chat mesh for the WorkBuddy AI desktop profiles: every profile
  (Primary = ~\.workbuddy-ai, clones = WorkBuddyClonesHome\cN\.workbuddy-ai)
  exports its local chats and every other profile receives the ones it lacks
  or holds a stale copy of. Store contract mined 2026-12-30 from the
  installed 5.13.4 app.asar and live-probed on this host
  (docs\WORKBUDDY_CHAT_SYNC_SPEC.md):

    - chat index  = `sessions` rows in <config>\workbuddy.db
    - transcript  = <config>\projects\<cwd-key>\<session-id>.jsonl
                    (+ .acp-session.json, .file-rollback.ndjson,
                       <session-id>\tool-results\)
    - visibility  = the sidebar query requires transport='local', an alive
                    deleted_at, user_id = the target's current account uid
                    (or '') and a live space_id (or NULL) - so imported rows
                    are written with user_id = target uid and space_id NULL.

  A RUNNING instance keeps its chat list in memory: an external row lands in
  its DB but the sidebar only shows it after the instance restarts (live-
  probed 2026-12-30 on the running Blue clone: 60 s, no refresh). Running
  targets are therefore SKIPPED + WARN unless -AllowRunning is passed; the
  write itself is still safe (sqlite WAL + busy_timeout + backup).

  Modes:
    default            - read-only all-to-all preview (what each profile
                         would receive).
    -Apply             - execute the plan, one target at a time (each target
                         gets a WAL-safe DB backup, one transaction, file
                         copy/merge, verify-after, manifest + audit line).
    -DryRun            - with -Apply: plan only, never write.
    -From <label>      - restrict the SOURCE side to one profile (one-way
                         push from Primary or a clone); default = all.
    -Instance <cN>     - restrict DESTINATIONS to one clone.
    -Target All        - all existing profiles as destinations (default).
    -SessionIds <ids>  - restrict to those session ids.
    -Revert -ImportId  - delete exactly what one import inserted (rows whose
                         updated_at is unchanged since the import; rows the
                         user continued in the target are kept and reported).
    -AllowRunning      - also write into running profiles (the app shows the
                         new chats after its next restart).
    -ReclaimOwners     - one-shot: adopt the profile's other-account local
                         sessions into its current account (visibleRows hides
                         them as "other-account"). Backup + verify-after;
                         undo with -Revert -ImportId <reclaim-id>.
    -Quiet             - one-line results (launcher pre-launch hook).

  Never silent success: every write is re-read and compared before the
  verdict; refusals (no account uid / missing db / missing source
  transcript) exit 2 per target and the pass exits 1. Session ids are
  preserved, so repeated passes are idempotent and the mesh converges.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\sync_workbuddy_chats.ps1
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\sync_workbuddy_chats.ps1 -Apply
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\sync_workbuddy_chats.ps1 -Instance c2 -Apply -AllowRunning
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\sync_workbuddy_chats.ps1 -From Primary -Instance c1 -Apply
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\sync_workbuddy_chats.ps1 -Revert -ImportId wb-chat-sync-20261230_020000 -Instance c1
#>
param(
    [ValidateSet('c1', 'c2', 'c3', 'c4', 'c5')]
    [string]$Instance,

    [ValidateSet('All')]
    [string]$Target,

    [ValidatePattern('^(?i:Primary|c[1-5])$')]
    [string]$From,

    [string[]]$SessionIds,

    [switch]$Apply,
    [switch]$DryRun,
    [switch]$AllowRunning,

    [switch]$ReclaimOwners,

    [switch]$Revert,
    [string]$ImportId,

    [switch]$Quiet,

    # Fixture-testing overrides (the probe suite points these at %TEMP%).
    [string]$PrimaryConfigDir,
    [string]$ClonesRoot
)
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$script:Failed = $false

try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { [void]$_ }

# Agent/CI shells can run with empty %LOCALAPPDATA% / %APPDATA% (G12).
if (-not $env:LOCALAPPDATA) { $env:LOCALAPPDATA = [Environment]::GetFolderPath('LocalApplicationData') }
if (-not $env:APPDATA) { $env:APPDATA = [Environment]::GetFolderPath('ApplicationData') }

# --- Pure helpers (shared lib; dot-source guard below) --------------------------
. (Join-Path $PSScriptRoot 'workbuddy_chat_sync_lib.ps1')

# --- Dot-source guard: everything below runs ONLY on direct execution =========
if ($MyInvocation.InvocationName -eq '.') { return }

# --- Python core bridge ----------------------------------------------------------
. (Join-Path $repoRoot 'src\windows\identity_utils.ps1')
$python = Get-PythonCommandInfo
if (-not $python) {
    Write-Host '[FAILED] Python 3 not found - the WorkBuddy chat core needs it.' -ForegroundColor Red
    exit 1
}
$cli = Get-GhostPythonCli
if (-not $cli) { $cli = Join-Path $repoRoot 'src\python\ghost_cli.py' }
if (-not (Test-Path -LiteralPath $cli)) {
    Write-Host "[FAILED] Python core bootstrap missing: $cli" -ForegroundColor Red
    exit 1
}
Set-GhostConsoleUtf8

function Invoke-Wb([string]$command, [hashtable]$payload) {
    $json = $payload | ConvertTo-Json -Depth 8 -Compress
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    $out = & $python $cli $command $b64
    if ($LASTEXITCODE -notin 0, 2) {
        throw "$command failed (exit $LASTEXITCODE): $($out -join ' ')"
    }
    $verdict = ($out | Select-Object -First 1) | ConvertFrom-Json
    return @{ exit = $LASTEXITCODE; verdict = $verdict }
}

function Add-WbAudit([string]$ConfigDir, [hashtable]$Record) {
    $path = Join-Path $ConfigDir '.ghost-chat-sync-audit.jsonl'
    $line = ($Record | ConvertTo-Json -Depth 6 -Compress) + [Environment]::NewLine
    [System.IO.File]::AppendAllText($path, $line, (New-Object System.Text.UTF8Encoding($false)))
}

function Format-WbKb([long]$Bytes) {
    if ($Bytes -ge 1048576) { return ('{0:N1} MB' -f ($Bytes / 1048576.0)) }
    return ('{0:N1} KB' -f ($Bytes / 1024.0))
}

function Get-WbCount($Value) {
    # PS 5.1: @($null).Count is 1 - ConvertFrom-Json turns an empty JSON
    # array into $null, so count through this helper, never @($x).Count.
    if ($null -eq $Value) { return 0 }
    return @($Value).Count
}

# --- Resolve profiles --------------------------------------------------------------
if (-not $PrimaryConfigDir) { $PrimaryConfigDir = Join-Path $env:USERPROFILE '.workbuddy-ai' }
if (-not $ClonesRoot) { $ClonesRoot = Join-Path $env:USERPROFILE 'WorkBuddyClonesHome' }

$profiles = @(Get-WbProfileDescriptors -PrimaryConfig $PrimaryConfigDir -ClonesRootPath $ClonesRoot)
if ($profiles.Count -eq 0) {
    Write-Host '[skip] no WorkBuddy profiles found (neither Primary nor a clone config dir exists).'
    exit 0
}
$byLabel = @{}
foreach ($p in $profiles) { $byLabel[$p.label] = $p }

if ($Instance -and -not $byLabel.ContainsKey($Instance)) {
    Write-Host "[skip] clone '$Instance' has no config dir yet (launch it once first)."
    exit 0
}
if ($From) {
    $From = Resolve-WbLabel $From
    if (-not $byLabel.ContainsKey($From)) {
        Write-Host "[skip] source profile '$From' has no config dir."
        exit 0
    }
}

$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'

# --- Revert mode ----------------------------------------------------------------------
if ($Revert) {
    if (-not $ImportId) {
        Write-Host '[FAILED] -Revert needs -ImportId (printed by the import run).' -ForegroundColor Red
        exit 1
    }
    $targets = @()
    if ($Instance) { $targets = @($byLabel[$Instance]) }
    else { $targets = @($profiles) }
    $exitCode = 0
    foreach ($t in $targets) {
        if ($t.running -and -not $AllowRunning) {
            Write-Warning "$($t.label) appears RUNNING - revert skipped (close it and re-run, or pass -AllowRunning)."
            continue
        }
        $r = Invoke-Wb 'wb-chat-revert' @{
            target        = @{ label = $t.label; config_dir = $t.config_dir }
            manifest_path = (Join-Path $t.config_dir '.ghost-chat-sync-manifest.json')
            backup_root   = (Join-Path $t.config_dir '.ghost-chat-sync-backups')
            import_id     = $ImportId
            dry_run       = [bool]$DryRun
            label         = "wb-chat-revert-$stamp"
        }
        if ($r.exit -eq 2) {
            if (-not $Quiet) { Write-Host ("  [refused] {0}: {1}" -f $t.label, $r.verdict.message) -ForegroundColor Yellow }
            continue
        }
        if ($DryRun) {
            Write-Host ("  [dry-run] {0}: would delete {1} session(s): {2}" -f $t.label, (Get-WbCount $r.verdict.delete), (@($r.verdict.delete) -join ', '))
            continue
        }
        if ($r.verdict.status -eq 'ok') {
            Write-Host ("  [ok] {0}: reverted {1} - deleted {2} session(s), kept {3} modified, backup {4}" -f `
                $t.label, $ImportId, (Get-WbCount $r.verdict.deleted), (Get-WbCount $r.verdict.kept_modified), $r.verdict.backup)
            Add-WbAudit $t.config_dir ([ordered]@{
                ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
                script = 'sync_workbuddy_chats'; mode = 'revert'; target = $t.label
                import_id = $ImportId; deleted = @($r.verdict.deleted)
                kept_modified = @($r.verdict.kept_modified); kept_updated = @($r.verdict.kept_updated)
                backup = $r.verdict.backup
            })
        } else {
            Write-Host ("  [FAILED] {0}: revert left problems: {1} - restore from {2}" -f $t.label, (@($r.verdict.problems) -join '; '), $r.verdict.backup) -ForegroundColor Red
            $exitCode = 1
        }
    }
    if ($exitCode -eq 0) { Write-Host '[done] WorkBuddy chat revert pass complete.' }
    exit $exitCode
}

# --- Reclaim-owners mode (adopt other-account rows into the current account) ------
# visibleRows hides sessions authored by a previous account in the SAME
# profile ("other-account"). The mesh copies them into every other profile
# under that profile's uid, but the origin still hides its own history. This
# is the explicit, backup-protected, revertable one-shot that reassigns the
# origin's own rows to its current account.
if ($ReclaimOwners) {
    $targets = @()
    if ($Instance) { $targets = @($byLabel[$Instance]) }
    else { $targets = @($profiles) }
    $exitCode = 0
    foreach ($t in $targets) {
        if ($t.running -and -not $AllowRunning) {
            Write-Warning "$($t.label) appears RUNNING - reclaim skipped (close it and re-run, or pass -AllowRunning)."
            continue
        }
        $r = Invoke-Wb 'wb-chat-reclaim' @{
            target        = @{ label = $t.label; config_dir = $t.config_dir }
            dry_run       = [bool]$DryRun
            manifest_path = (Join-Path $t.config_dir '.ghost-chat-sync-manifest.json')
            backup_root   = (Join-Path $t.config_dir '.ghost-chat-sync-backups')
            label         = "wb-chat-reclaim-$stamp"
        }
        if ($r.exit -eq 2) {
            Write-Host ("  [refused] {0}: {1}" -f $t.label, $r.verdict.message) -ForegroundColor Yellow
            continue
        }
        if ($DryRun) {
            Write-Host ("  [dry-run] {0}: would adopt {1} session(s) into the current account: {2}" -f $t.label, (Get-WbCount $r.verdict.reclaimed), (@($r.verdict.reclaimed) -join ', '))
            continue
        }
        if ($r.verdict.status -eq 'unchanged') {
            if (-not $Quiet) { Write-Host "  [ok] $($t.label): nothing to reclaim (all active rows already belong to the current account)." }
            continue
        }
        if ($r.verdict.status -ne 'ok') {
            Write-Host ("  [FAILED] {0}: reclaim left problems: {1} - restore from {2}" -f $t.label, (@($r.verdict.verify.problems) -join '; '), $r.verdict.backup) -ForegroundColor Red
            $exitCode = 1
            continue
        }
        Write-Host ("  [ok] {0}: adopted {1} session(s) into the current account (reclaim {2}); backup {3}. Restart the instance to see them." -f `
            $t.label, (Get-WbCount $r.verdict.reclaimed), "wb-chat-reclaim-$stamp", $r.verdict.backup)
        Add-WbAudit $t.config_dir ([ordered]@{
            ts = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
            script = 'sync_workbuddy_chats'; mode = 'reclaim'; target = $t.label
            import_id = "wb-chat-reclaim-$stamp"
            reclaimed = @($r.verdict.reclaimed)
            backup = $r.verdict.backup
        })
    }
    if ($exitCode -eq 0) { Write-Host '[done] WorkBuddy chat reclaim pass complete.' }
    exit $exitCode
}

# --- Plan (read-only all-to-all diff) ---------------------------------------------------
$planProfiles = @($profiles | ForEach-Object { @{ label = $_.label; config_dir = $_.config_dir; running = $_.running } })
$planPayload = @{ profiles = $planProfiles }
if ($From) { $planPayload.sources = @($From) }
if ($Instance) { $planPayload.targets = @($Instance) }
elseif ($Target -eq 'All') { $planPayload.targets = @($profiles | ForEach-Object { $_.label }) }
if ($SessionIds) { $planPayload.session_ids = @($SessionIds) }

$plan = Invoke-Wb 'wb-chat-plan' $planPayload
if ($plan.exit -ne 0) {
    $msg = $plan.verdict.message
    if (-not $msg) { $msg = 'plan refused' }
    Write-Host ("[FAILED] {0}" -f $msg) -ForegroundColor Red
    exit 1
}
$planVerdict = $plan.verdict

$sourceDesc = 'all profiles (mesh)'
if ($From) { $sourceDesc = "only $From" }
if (-not $Quiet) {
    Write-Host ("WorkBuddy chat sync - source: {0}" -f $sourceDesc)
    Write-Host ("  {0} profile(s): {1}" -f @($profiles).Count, ((@($profiles) | ForEach-Object { if ($_.running) { "$($_.label)(running)" } else { $_.label } }) -join ', '))
}

$exitCode = 0
foreach ($t in $planVerdict.targets) {
    $tProfile = $byLabel[$t.label]
    if (-not $Quiet) { Write-Host '' }
    if ($t.blocked) {
        if (-not $Quiet) { Write-Host ("[{0}] BLOCKED: {1}" -f $t.label, $t.blocked) -ForegroundColor Yellow }
        continue
    }
    $actions = @($t.actions)
    if (-not $Quiet) {
        $runTag = ''
        if ($t.running) { $runTag = '  running' }
        $uidTag = $t.uid
        if ($uidTag -and $uidTag.Length -gt 8) { $uidTag = $uidTag.Substring(0, 8) + '...' }
        Write-Host ("[{0}] account {1} ({2}){3}" -f $t.label, $uidTag, $t.uid_source, $runTag)
        Write-Host ("    {0} to insert, {1} to update, {2} up-to-date, {3} deleted-here, {4} diverged" -f `
            $t.counts.insert, $t.counts.update, $t.counts.up_to_date, $t.counts.tombstone, $t.counts.diverged_same_time)
        foreach ($a in $actions) {
            $mark = '+'
            if ($a.action -eq 'update') { $mark = '~' }
            Write-Host ("    {0} {1}  [{2}]  {3}  (from {4}, {5})" -f $mark, $a.session_id.Substring(0, 8), $a.action, $a.title, $a.source, (Format-WbKb ([long]$a.bytes)))
        }
        if ($actions.Count -eq 0) { Write-Host '    (already in sync)' }
    }

    if (-not $Apply) { continue }
    if ($actions.Count -eq 0) {
        if (-not $Quiet) { Write-Host "  [ok] $($t.label): nothing to do." }
        continue
    }
    if ($t.running -and -not $AllowRunning) {
        Write-Warning ("{0} appears RUNNING - skipped (close it and re-run, or pass -AllowRunning; synced chats appear after the instance restarts)." -f $t.label)
        continue
    }

    $applyActions = @($actions | ForEach-Object { @{ session_id = $_.session_id; source = $_.source } })
    $r = Invoke-Wb 'wb-chat-apply' @{
        target        = @{ label = $t.label; config_dir = $tProfile.config_dir }
        sources       = @($profiles | ForEach-Object { @{ label = $_.label; config_dir = $_.config_dir } })
        actions       = $applyActions
        dry_run       = [bool]$DryRun
        manifest_path = (Join-Path $tProfile.config_dir '.ghost-chat-sync-manifest.json')
        backup_root   = (Join-Path $tProfile.config_dir '.ghost-chat-sync-backups')
        label         = "wb-chat-sync-$stamp"
    }
    if ($r.exit -eq 2) {
        Write-Host ("  [refused] {0}: {1}" -f $t.label, $r.verdict.message) -ForegroundColor Yellow
        $exitCode = 1
        continue
    }
    $v = $r.verdict
    if ($DryRun) {
        if (-not $Quiet) {
            Write-Host ("  [dry-run] {0}: would write {1} insert(s) + {2} update(s): {3}" -f `
                $t.label, $v.counts.inserted, $v.counts.updated, (@($v.actions | ForEach-Object { $_.session_id }) -join ', '))
        }
        continue
    }
    if ($v.status -eq 'unchanged') {
        if (-not $Quiet) { Write-Host "  [ok] $($t.label): nothing changed (already current)." }
        continue
    }
    if ($v.status -ne 'ok') {
        $recovery = if ($v.rolled_back) {
            "database/files rolled back automatically; backup retained at $($v.backup)"
        } else {
            "automatic rollback FAILED ($(@($v.rollback_problems) -join '; ')); restore the backup at $($v.backup)"
        }
        Write-Host ("  [FAILED] {0}: verdict '{1}' - problems: {2}; {3}" -f $t.label, $v.status, (@($v.verify.problems) -join '; '), $recovery) -ForegroundColor Red
        $exitCode = 1
        continue
    }
    Write-Host ("  [ok] {0}: inserted {1}, updated {2} (import {3}); verified {4} row(s)/{5} file(s); backup {6}" -f `
        $t.label, (Get-WbCount $v.inserted), (Get-WbCount $v.updated), $v.import_id, $v.verify.rows_ok, $v.verify.files_ok, $v.backup)
    Add-WbAudit $tProfile.config_dir ([ordered]@{
        ts        = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        script    = 'sync_workbuddy_chats'
        mode      = 'apply'
        target    = $t.label
        source    = $sourceDesc
        import_id = $v.import_id
        inserted  = @($v.inserted)
        updated   = @($v.updated)
        skipped   = @($v.skipped | ForEach-Object { @{ id = $_.session_id; reason = $_.reason } })
        counts    = $v.counts
        verify    = $v.verify
        backup    = $v.backup
        dry_run   = $false
    })
}

if (-not $Apply) {
    if (-not $Quiet) {
        Write-Host ''
        Write-Host '(preview only - pass -Apply to sync; running targets are skipped unless -AllowRunning)'
    }
    exit 0
}
if ($exitCode -eq 0) { Write-Host '[done] WorkBuddy chat sync pass complete.' }
exit $exitCode
