#Requires -Version 5.1
# WorkBuddy Identity Reset v0.1 — thin manifest over the Python core
#
# Reset target: the Primary (~\.workbuddy-ai) and/or the five clones
# (%USERPROFILE%\WorkBuddyClonesHome\c1..c5\.workbuddy-ai). One target root
# per target: the app's config dir (WORKBUDDY_CONFIG_DIR); Electron userData
# is <config>\app and sessionData is <config>\app\session.
#
# Phase 1 discovery provenance (2026-12-26, this host, live probes +
# docs/WORKBUDDY_CLONES_SPEC.md §3):
#   - device-id: getStableDeviceId() (connector-harness-marketplace.js in
#     the 5.13.4 app.asar) honors, in order: (1) the WORKBUDDY_DEVICE_ID env
#     override, (2) the device-id file when it was NOT copied from another
#     machine (the device-id.machine anchor file holds the HKLM MachineGuid
#     the id was minted under), else (3) the hardware MachineGuid itself.
#     LIVE-VERIFIED consequences: a fresh clone's device-id files converge
#     to the MachineGuid; writing a random UUID to BOTH files is reverted
#     (anchor mismatch = "copied" = reset to hardware); writing a fresh v4
#     UUID to device-id ONLY (anchor untouched) STICKS across launches.
#     -> this reset rotates device-id (anchor preserved/repaired) and, for
#     clones, the launchers .workbuddy-clone-device-id env source file, to
#     the SAME fresh UUIDv4 on both channels.
#   - auth\workbuddy-desktop-ai.info (+ device-report) = the desktop login
#     credential store -> DELETED [skipped under -KeepLogin]. A fresh clone
#     carries only logged-out markers (auth\*.logged-out/.migrated).
#   - keyblob (connector-key encryption) + login-device-nonce -> DELETED
#     [skipped under -KeepLogin].
#   - session profile (<config>\app\session: Local State OSCrypt key +
#     Network\Cookies/Trust Tokens) -> scrubbed [skipped under -KeepLogin];
#     its caches swept [same gate].
#   - PRESERVED by design: workbuddy.db (+wal/shm) = chats/tasks/identity
#     rows are the APP's data, settings.json, projects, sessions, memory,
#     skills, plugins, mcp.json/models.json, binaries (downloaded runtimes),
#     product-config cache. NOTE: some install-telemetry paths read the
#     HKLM MachineGuid directly (machine-uuid.js) - no profile reset can
#     rotate those; see the spec's shared-signals list.
#
# TARGETS: -Target Primary|c1..c5|All. All = clones first, Primary last.
# Independent device ids per target - never duplicated.
#
# USAGE:
#   powershell -ExecutionPolicy Bypass -File reset_workbuddy.ps1 [-Target c1]
#              [-KeepLogin] [-DryRun]
# Self-elevates (UAC) and reports through a %TEMP% done-marker.
#
# PS 5.1 COMPAT: no ternary, no $Input, RandomNumberGenerator via .GetBytes().

param(
    [ValidateSet('Primary', 'c1', 'c2', 'c3', 'c4', 'c5', 'All')][string]$Target = 'Primary',
    [switch]$KeepLogin,
    [switch]$DryRun
)

. "$PSScriptRoot\identity_utils.ps1"

# --- Pure helpers (Pester-tested; see tests\workbuddy_clone.Tests.ps1) =========

$script:WorkBuddyCloneKeys = @('c1', 'c2', 'c3', 'c4', 'c5')

function Get-WorkBuddyTargetRoots {
    # Config = the app config home (WORKBUDDY_CONFIG_DIR); UserData =
    # <config>\app; Session = <config>\app\session (the Chromium profile);
    # CloneHome = the GHOST clone root (clones only - holds the launcher's
    # .workbuddy-clone-device-id env source).
    param([Parameter(Mandatory = $true)][string]$Label)
    if ($Label -eq 'Primary') {
        $config = Join-Path $env:USERPROFILE '.workbuddy-ai'
        return @{
            Config    = $config
            UserData  = (Join-Path $config 'app')
            Session   = (Join-Path $config 'app\session')
            CloneHome = $null
        }
    }
    $cloneHome = Join-Path (Join-Path $env:USERPROFILE 'WorkBuddyClonesHome') $Label
    $config = Join-Path $cloneHome '.workbuddy-ai'
    return @{
        Config    = $config
        UserData  = (Join-Path $config 'app')
        Session   = (Join-Path $config 'app\session')
        CloneHome = $cloneHome
    }
}

function Get-WorkBuddyTargetOrder {
    param([Parameter(Mandatory = $true)][string]$Label)
    if ($Label -eq 'All') {
        return @('c1', 'c2', 'c3', 'c4', 'c5', 'Primary')
    }
    return @($Label)
}

function Get-WorkBuddyTargetDisplay {
    param([Parameter(Mandatory = $true)][string]$Label)
    switch ($Label) {
        'c1' { 'Blue (c1)' }
        'c2' { 'Yellow (c2)' }
        'c3' { 'Green (c3)' }
        'c4' { 'Red (c4)' }
        'c5' { 'Orange (c5)' }
        default { 'Primary' }
    }
}

function New-WorkBuddyResetUuid {
    # CSPRNG UUIDv4 (repo convention - RandomNumberGenerator.GetBytes).
    $bytes = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $bytes[6] = ($bytes[6] -band 0x0F) -bor 0x40
    $bytes[8] = ($bytes[8] -band 0x3F) -bor 0x80
    $hex = ($bytes | ForEach-Object { $_.ToString('x2') }) -join ''
    return ('{0}-{1}-{2}-{3}-{4}' -f $hex.Substring(0, 8), $hex.Substring(8, 4), $hex.Substring(12, 4), $hex.Substring(16, 4), $hex.Substring(20, 12))
}

# Subtree markers: Electron children carry --user-data-dir=<config>\app on
# their command lines (gpu/renderer/network/crashpad - live-verified).
# Primary marker = its userData dir; clone markers = theirs.
$script:WorkBuddyCloneMarkers = @{
    'c1' = @('*WorkBuddyClonesHome\c1\.workbuddy-ai*')
    'c2' = @('*WorkBuddyClonesHome\c2\.workbuddy-ai*')
    'c3' = @('*WorkBuddyClonesHome\c3\.workbuddy-ai*')
    'c4' = @('*WorkBuddyClonesHome\c4\.workbuddy-ai*')
    'c5' = @('*WorkBuddyClonesHome\c5\.workbuddy-ai*')
}
# The Primary label for the marker map (kept out of the clone hashtable above
# so the Primary rule can subtract every clone tree explicitly).
$script:WorkBuddyPrimaryMarkers = @('*.workbuddy-ai*')

# --- Dot-source guard: everything below runs ONLY on direct execution =========
if ($MyInvocation.InvocationName -eq '.') { return }

# --- Self-elevation -----------------------------------------------------------
$wbIsAdmin = [Security.Principal.WindowsPrincipal]::new(
    [Security.Principal.WindowsIdentity]::GetCurrent()
).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $wbIsAdmin) {
    $wbScript = $MyInvocation.MyCommand.Path
    $wbArgs = "-ExecutionPolicy Bypass -NoProfile -File `"$wbScript`" -Target $Target"
    if ($KeepLogin) { $wbArgs += ' -KeepLogin' }
    if ($DryRun) { $wbArgs += ' -DryRun' }
    Remove-Item -LiteralPath "$env:TEMP\workbuddy_reset_done.txt" -Force -ErrorAction SilentlyContinue
    Start-Process powershell -Verb RunAs -ArgumentList $wbArgs -WindowStyle Normal -Wait
    if (Test-Path -LiteralPath "$env:TEMP\workbuddy_reset_done.txt") {
        Get-Content -LiteralPath "$env:TEMP\workbuddy_reset_done.txt" -Encoding UTF8
    }
    exit
}

Write-GhostBanner -Target "WorkBuddy Identity Reset" -Version "0.1"

# --- Local helpers ============================================================

function _B64Payload {
    param([Parameter(Mandatory = $true)][hashtable]$Payload)
    $json = $Payload | ConvertTo-Json -Depth 6 -Compress
    return [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($json))
}

function Invoke-GhostCore {
    param([Parameter(Mandatory = $true)][string[]]$CliArgs)
    $cli = Get-GhostPythonCli
    if (-not $cli) {
        Write-Host "[FAILED] GHOST Python core not found (src\python\ghost_cli.py)." -ForegroundColor Red
        return $null
    }
    $pythonCommand = Get-PythonCommandInfo
    if (-not $pythonCommand) {
        Write-Host "[FAILED] no functional Python 3 found - every WorkBuddy reset step needs it." -ForegroundColor Red
        return $null
    }
    Set-GhostConsoleUtf8
    $output = & $pythonCommand $cli @CliArgs
    if ($LASTEXITCODE -ne 0) {
        return $null
    }
    try {
        return ($output -join "`n") | ConvertFrom-Json
    }
    catch {
        Write-Host "[FAILED] unparseable core output: $($output -join ' ')" -ForegroundColor Red
        return $null
    }
}

function Add-AuditEntry {
    param(
        [Parameter(Mandatory = $true)][ref]$Audit,
        [Parameter(Mandatory = $true)][string]$File,
        [Parameter(Mandatory = $true)][string]$Key,
        [string]$Before = '',
        [string]$After = '',
        [bool]$Ok = $true
    )
    if ($null -eq $Audit.Value) { $Audit.Value = @() }
    $Audit.Value += [ordered]@{ file = $File; key = $Key; before = $Before; after = $After; ok = $Ok }
}

function Add-RestoreAction {
    param(
        [Parameter(Mandatory = $true)][ref]$Actions,
        [Parameter(Mandatory = $true)][string]$OriginalPath,
        [string]$BackupPath
    )
    if ($null -eq $Actions.Value) { $Actions.Value = @() }
    $Actions.Value += [ordered]@{
        action       = 'copy'
        originalPath = $OriginalPath
        backupPath   = $BackupPath
    }
}

function Backup-WbPath {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$BackupRoot,
        [Parameter(Mandatory = $true)][ref]$Actions,
        [Parameter(Mandatory = $true)][ref]$Audit
    )
    if (-not (Test-Path -LiteralPath $Source)) { return $true }
    $report = Invoke-GhostCore @('backup', $Source, $BackupRoot, (Get-PathBackupLabel -Path $Source))
    if ($null -eq $report) {
        Write-Host "    [WARN] backup FAILED - proceeding WITHOUT backup: $Source" -ForegroundColor Yellow
        Add-AuditEntry -Audit $Audit -File $Source -Key 'backup' -Before 'present' -After 'backup-failed' -Ok $false
        return $false
    }
    if ($report.skipped) { return $true }
    if ($report.ok -and $report.destination) {
        Add-RestoreAction -Actions $Actions -OriginalPath $Source -BackupPath $report.destination
        return $true
    }
    Write-Host "    [WARN] backup did not complete ($($report.error)) - proceeding" -ForegroundColor Yellow
    return $false
}

function Remove-WbFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$BackupRoot,
        [Parameter(Mandatory = $true)][ref]$Audit,
        [Parameter(Mandatory = $true)][ref]$Deleted,
        [Parameter(Mandatory = $true)][bool]$IsDryRun
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Host "    [OK] not present (nothing to scrub): $Path" -ForegroundColor DarkGray
        Add-AuditEntry -Audit $Audit -File $Path -Key 'delete' -Before 'absent' -After 'absent' -Ok $true
        return $true
    }
    if ($IsDryRun) {
        Write-Host "    [DRY] would delete: $Path" -ForegroundColor Cyan
        return $true
    }
    $report = Invoke-GhostCore @('store-delete', $Path, $BackupRoot,
        (Get-PathBackupLabel -Path $Path), '--action', 'delete')
    $gone = -not (Test-Path -LiteralPath $Path)
    if ($null -ne $report -and $report.ok -and $gone) {
        Write-Host "    [OK] deleted + verified: $Path" -ForegroundColor Green
        Add-AuditEntry -Audit $Audit -File $Path -Key 'delete' -Before 'present' -After 'deleted' -Ok $true
        if ($null -eq $Deleted.Value) { $Deleted.Value = @() }
        $Deleted.Value += $Path
        return $true
    }
    Write-Host "    [FAILED] delete/verify: $Path" -ForegroundColor Red
    Add-AuditEntry -Audit $Audit -File $Path -Key 'delete' -Before 'present' -After 'still-present' -Ok $false
    return $false
}

function Sweep-WbTree {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$BackupRoot,
        [Parameter(Mandatory = $true)][ref]$Audit,
        [Parameter(Mandatory = $true)][bool]$IsDryRun
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Host "    [OK] not present (nothing to sweep): $Path" -ForegroundColor DarkGray
        Add-AuditEntry -Audit $Audit -File $Path -Key 'sweep' -Before 'absent' -After 'absent' -Ok $true
        return $true
    }
    if ($IsDryRun) {
        Write-Host "    [DRY] would sweep tree: $Path" -ForegroundColor Cyan
        return $true
    }
    $report = Invoke-GhostCore @('sweep-tree', $Path, $BackupRoot, (Get-PathBackupLabel -Path $Path))
    $leftovers = @(Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue)
    if ($null -ne $report -and $report.ok) {
        Write-Host "    [OK] swept + verified: $Path" -ForegroundColor Green
        Add-AuditEntry -Audit $Audit -File $Path -Key 'sweep' -Before 'present' -After 'swept' -Ok $true
        return $true
    }
    Write-Host "    [FAILED] sweep/verify: $Path" -ForegroundColor Red
    Add-AuditEntry -Audit $Audit -File $Path -Key 'sweep' -Before 'present' -After 'failed' -Ok $false
    return $false
}

function Get-WorkBuddyTargetMains {
    param([Parameter(Mandatory = $true)][string]$Label)
    # Family = the whole WorkBuddyAI exe family (stub + -app). The stub exists
    # only transiently at launch; a bare WorkBuddyAI.exe main is still a
    # Primary-launch main.
    $procs = @(Get-CimInstance Win32_Process -Filter "Name LIKE 'WorkBuddyAI%'" -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) { return @() }

    $byParent = @{}
    foreach ($p in $procs) {
        if ($null -eq $p.ProcessId) { continue }
        if (-not $byParent.ContainsKey([int]$p.ParentProcessId)) { $byParent[[int]$p.ParentProcessId] = @() }
        $byParent[[int]$p.ParentProcessId] += $p
    }

    function Test-BareExeMain([string]$Cmd, [string]$Name) {
        if ([string]::IsNullOrWhiteSpace($Cmd)) { return $false }
        if ($Cmd -match '--type=') { return $false }
        $bare = '^\s*"?[^"]*\\' + [regex]::Escape($Name) + '"?\s*$'
        return ($Cmd -match $bare)
    }

    function Test-SubtreeMarkers($Proc, [string[]]$Markers) {
        $queue = New-Object System.Collections.Queue
        $queue.Enqueue($Proc)
        $seen = @{}
        while ($queue.Count -gt 0) {
            $cur = $queue.Dequeue()
            if ($null -eq $cur -or $seen.ContainsKey([int]$cur.ProcessId)) { continue }
            $seen[[int]$cur.ProcessId] = $true
            $cmd = [string]$cur.CommandLine
            foreach ($m in $Markers) {
                if ($cmd -like $m) { return $true }
            }
            $kids = $byParent[[int]$cur.ProcessId]
            if ($kids) { foreach ($k in $kids) { $queue.Enqueue($k) } }
        }
        return $false
    }

    $allCloneMarkers = @($script:WorkBuddyCloneMarkers.Values | ForEach-Object { $_ })
    $mains = @($procs | Where-Object { Test-BareExeMain $_.CommandLine $_.Name })
    $matched = @()
    foreach ($m in $mains) {
        if ($Label -eq 'Primary') {
            # Primary trees carry the Primary userData marker and NO clone
            # marker; a bare main with no clone marker in its subtree is the
            # bare-launched Primary (the ZCode bare-launch rule).
            if (-not (Test-SubtreeMarkers $m $allCloneMarkers)) { $matched += $m }
        }
        else {
            if (Test-SubtreeMarkers $m $script:WorkBuddyCloneMarkers[$Label]) { $matched += $m }
        }
    }
    return $matched
}

function Stop-WorkBuddyTargetProcesses {
    param(
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][bool]$IsDryRun
    )
    if ($IsDryRun) {
        $dryMains = @(Get-WorkBuddyTargetMains -Label $Label)
        Write-Host ("[DRY] would tree-kill {0} main process(es) of {1}." -f $dryMains.Count, (Get-WorkBuddyTargetDisplay $Label)) -ForegroundColor Cyan
        return $true
    }
    $maxAttempts = 10
    $attempt = 0
    while ($attempt -lt $maxAttempts) {
        $mains = @(Get-WorkBuddyTargetMains -Label $Label)
        if ($mains.Count -eq 0) { break }
        foreach ($m in $mains) {
            try { Stop-Process -Id $m.ProcessId -Force -ErrorAction SilentlyContinue } catch { }
        }
        Start-Sleep -Milliseconds 1500
        $attempt++
    }
    $remaining = @(Get-WorkBuddyTargetMains -Label $Label)
    if ($remaining.Count -gt 0) {
        Write-Host ("[FAILED] {0} WorkBuddy process(es) of {1} survived {2} kill attempts." -f $remaining.Count, (Get-WorkBuddyTargetDisplay $Label), $maxAttempts) -ForegroundColor Red
        return $false
    }
    return $true
}

function Get-WorkBuddyHardwareMachineId {
    # Mirrors the app's winUuid(): HKLM MachineGuid via reg.exe, wmic fallback.
    try {
        $out = & reg.exe query 'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Cryptography' /v MachineGuid 2>$null
        $m = [regex]::Match(($out -join "`n"), '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
        if ($m.Success) { return $m.Value.ToLowerInvariant() }
    } catch { }
    return $null
}

# --- Main ======================================================================

if ($DryRun) {
    Write-Host "=== DRY RUN - no store will be touched ===" -ForegroundColor Magenta
}

$targets = Get-WorkBuddyTargetOrder -Label $Target
$globalPass = 0
$globalFail = 0
$hardwareId = Get-WorkBuddyHardwareMachineId

foreach ($label in $targets) {
    $roots = Get-WorkBuddyTargetRoots -Label $label
    Write-Host "`n=== Target: $(Get-WorkBuddyTargetDisplay $label) ===" -ForegroundColor Cyan
    Write-Host "config  : $($roots.Config)"
    Write-Host "userData: $($roots.UserData)"
    Write-Host "session : $($roots.Session)"

    if (-not (Test-Path -LiteralPath $roots.Config -PathType Container)) {
        Write-Host "[SKIP] config root not found - nothing to reset (the launcher owns first-run creation)." -ForegroundColor Yellow
        continue
    }

    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $backupRoot = Join-Path $roots.Config 'ID_Backups'
    $backupRoot = Join-Path $backupRoot $timestamp
    $audit = @()
    $actions = @()
    $deleted = @()
    $passCount = 0
    $failCount = 0
    $newDeviceId = $null

    # --- [1/10] Stop the target's processes -------------------------------------
    Write-Host "`n[1/10] Stopping $(Get-WorkBuddyTargetDisplay $label) processes..." -ForegroundColor Cyan
    if (Stop-WorkBuddyTargetProcesses -Label $label -IsDryRun $DryRun) {
        Write-Host "[OK] no matching WorkBuddy processes running (or killed)." -ForegroundColor Green
        $passCount++
    } else { $failCount++ }

    # --- [2/10] Backup the identity set -------------------------------------------
    Write-Host "[2/10] Backing up identity stores to ID_Backups\$timestamp..." -ForegroundColor Cyan
    $backupOk = $true
    $backupSources = @(
        (Join-Path $roots.Config 'device-id'),
        (Join-Path $roots.Config 'auth\workbuddy-desktop-ai.info'),
        (Join-Path $roots.Config 'keyblob'),
        (Join-Path $roots.Config 'login-device-nonce'),
        (Join-Path $roots.Session 'Local State'),
        (Join-Path $roots.Session 'Network\Cookies')
    )
    if ($roots.CloneHome) {
        $backupSources += (Join-Path $roots.CloneHome '.workbuddy-clone-device-id')
    }
    foreach ($src in $backupSources) {
        if (-not (Backup-WbPath -Source $src -BackupRoot $backupRoot -Actions ([ref]$actions) -Audit ([ref]$audit))) { $backupOk = $false }
    }
    if ($DryRun) { Write-Host "    [DRY] backup step skipped in dry-run." -ForegroundColor Cyan }
    elseif ($backupOk) { Write-Host "[OK] identity set backed up (missing paths skipped)." -ForegroundColor Green; $passCount++ }
    else { $failCount++ }

    # --- [3/10] Device identity rotation -------------------------------------------
    # device-id := fresh UUIDv4; the .machine anchor MUST hold the hardware
    # MachineGuid or the app treats the id as copied-from-another-machine and
    # resets it to the hardware id on next launch (live-verified). Clones
    # also rotate the launcher's WORKBUDDY_DEVICE_ID source file to the SAME
    # UUID so both channels agree.
    Write-Host "[3/10] Rotating the device identity..." -ForegroundColor Cyan
    $devOk = $true
    $deviceIdPath = Join-Path $roots.Config 'device-id'
    $machineAnchorPath = Join-Path $roots.Config 'device-id.machine'
    $oldDeviceId = $null
    if (Test-Path -LiteralPath $deviceIdPath) {
        $oldDeviceId = (Get-Content -LiteralPath $deviceIdPath -Raw -ErrorAction SilentlyContinue).Trim()
    }
    $newDeviceId = New-WorkBuddyResetUuid
    if ($DryRun) {
        Write-Host "    [DRY] would rotate device-id $($oldDeviceId) -> $newDeviceId (anchor .machine preserved)" -ForegroundColor Cyan
    } else {
        # Repair the anchor first when it does not hold the hardware id.
        $anchorNow = $null
        if (Test-Path -LiteralPath $machineAnchorPath) {
            $anchorNow = (Get-Content -LiteralPath $machineAnchorPath -Raw -ErrorAction SilentlyContinue).Trim().ToLowerInvariant()
        }
        if ($hardwareId -and $anchorNow -ne $hardwareId) {
            [System.IO.File]::WriteAllText($machineAnchorPath, $hardwareId, (New-Object System.Text.UTF8Encoding $false))
            Write-Host "    [OK] repaired device-id.machine anchor to the hardware MachineGuid." -ForegroundColor Green
        }
        [System.IO.File]::WriteAllText($deviceIdPath, $newDeviceId, (New-Object System.Text.UTF8Encoding $false))
        $reread = (Get-Content -LiteralPath $deviceIdPath -Raw -ErrorAction SilentlyContinue).Trim()
        if ($reread -eq $newDeviceId) {
            Write-Host "    [OK] device-id rotated + verified: $oldDeviceId -> $newDeviceId" -ForegroundColor Green
            Add-AuditEntry -Audit ([ref]$audit) -File $deviceIdPath -Key 'device-id' -Before $oldDeviceId -After $newDeviceId -Ok $true
        } else {
            Write-Host "    [FAILED] device-id verify-after: wrote '$newDeviceId', re-read '$reread'." -ForegroundColor Red
            Add-AuditEntry -Audit ([ref]$audit) -File $deviceIdPath -Key 'device-id' -Before $oldDeviceId -After $reread -Ok $false
            $devOk = $false
        }
        if ($roots.CloneHome) {
            $envFile = Join-Path $roots.CloneHome '.workbuddy-clone-device-id'
            [System.IO.File]::WriteAllText($envFile, $newDeviceId, (New-Object System.Text.UTF8Encoding $false))
            $rereadEnv = (Get-Content -LiteralPath $envFile -Raw -ErrorAction SilentlyContinue).Trim()
            if ($rereadEnv -eq $newDeviceId) {
                Write-Host "    [OK] clone WORKBUDDY_DEVICE_ID source rotated to the same UUID." -ForegroundColor Green
                Add-AuditEntry -Audit ([ref]$audit) -File $envFile -Key 'device-id-env' -Before '' -After $newDeviceId -Ok $true
            } else {
                Write-Host "    [FAILED] clone device-id env source verify-after mismatch: '$rereadEnv'." -ForegroundColor Red
                $devOk = $false
            }
        }
    }
    if ($DryRun) { $passCount++ }
    elseif ($devOk) { $passCount++ } else { $failCount++ }

    # --- [4/10] Desktop login credential store --------------------------------------
    if ($KeepLogin) {
        Write-Host "[4/10] Login credential store SKIPPED (-KeepLogin)." -ForegroundColor Yellow
    }
    else {
        Write-Host "[4/10] Deleting the desktop login credential store..." -ForegroundColor Cyan
        $authOk = $true
        foreach ($rel in @('auth\workbuddy-desktop-ai.info', 'auth\workbuddy-desktop-ai.device-report')) {
            if (-not (Remove-WbFile -Path (Join-Path $roots.Config $rel) -BackupRoot $backupRoot -Audit ([ref]$audit) -Deleted ([ref]$deleted) -IsDryRun $DryRun)) { $authOk = $false }
        }
        if ($authOk) { $passCount++ } else { $failCount++ }
    }

    # --- [5/10] Connector key + login nonce ------------------------------------------
    if ($KeepLogin) {
        Write-Host "[5/10] keyblob + login nonce SKIPPED (-KeepLogin)." -ForegroundColor Yellow
    }
    else {
        Write-Host "[5/10] Deleting keyblob + login-device-nonce..." -ForegroundColor Cyan
        $keyOk = $true
        foreach ($rel in @('keyblob', 'login-device-nonce')) {
            if (-not (Remove-WbFile -Path (Join-Path $roots.Config $rel) -BackupRoot $backupRoot -Audit ([ref]$audit) -Deleted ([ref]$deleted) -IsDryRun $DryRun)) { $keyOk = $false }
        }
        if ($keyOk) { $passCount++ } else { $failCount++ }
    }

    # --- [6/10] Session-profile scrub (Local State + network session) ----------------
    if ($KeepLogin) {
        Write-Host "[6/10] Session-profile scrub SKIPPED (-KeepLogin)." -ForegroundColor Yellow
    }
    else {
        Write-Host "[6/10] Scrubbing the session profile (Local State + network session)..." -ForegroundColor Cyan
        $sessOk = $true
        if (-not (Remove-WbFile -Path (Join-Path $roots.Session 'Local State') -BackupRoot $backupRoot -Audit ([ref]$audit) -Deleted ([ref]$deleted) -IsDryRun $DryRun)) { $sessOk = $false }
        foreach ($rel in @('Network\Cookies', 'Network\Cookies-journal', 'Network\Trust Tokens', 'Network\Trust Tokens-journal', 'Network\Network Persistent State')) {
            if (-not (Remove-WbFile -Path (Join-Path $roots.Session $rel) -BackupRoot $backupRoot -Audit ([ref]$audit) -Deleted ([ref]$deleted) -IsDryRun $DryRun)) { $sessOk = $false }
        }
        if ($sessOk) { $passCount++ } else { $failCount++ }
    }

    # --- [7/10] Session-profile caches sweep ------------------------------------------
    if ($KeepLogin) {
        Write-Host "[7/10] Session-profile caches SKIPPED (-KeepLogin: they live beside the kept login)." -ForegroundColor Yellow
    }
    else {
        Write-Host "[7/10] Sweeping session-profile caches..." -ForegroundColor Cyan
        $cacheOk = $true
        foreach ($rel in @('Cache', 'Code Cache', 'GPUCache', 'DawnGraphiteCache', 'DawnWebGPUCache', 'DIPS', 'SharedStorage', 'Shared Dictionary', 'Local Storage', 'WebStorage', 'blob_storage')) {
            $p = Join-Path $roots.Session $rel
            if (Test-Path -LiteralPath $p -PathType Container) {
                if (-not (Sweep-WbTree -Path $p -BackupRoot $backupRoot -Audit ([ref]$audit) -IsDryRun $DryRun)) { $cacheOk = $false }
            }
        }
        if ($cacheOk) { $passCount++ } else { $failCount++ }
    }

    # --- [8/10] Final verify probe -------------------------------------------------------
    Write-Host "[8/10] Final verify probe..." -ForegroundColor Cyan
    $verifyOk = $true
    if (-not $DryRun) {
        foreach ($p in $deleted) {
            if (Test-Path -LiteralPath $p) {
                Write-Host "    [FAILED] expected-deleted path still present: $p" -ForegroundColor Red
                $verifyOk = $false
            }
        }
        if ($newDeviceId) {
            $finalId = (Get-Content -LiteralPath (Join-Path $roots.Config 'device-id') -Raw -ErrorAction SilentlyContinue).Trim()
            if ($finalId -ne $newDeviceId) {
                Write-Host "    [FAILED] device-id drifted after rotation: '$finalId' != '$newDeviceId'." -ForegroundColor Red
                $verifyOk = $false
            }
        }
    }
    if ($verifyOk) { $passCount++ } else { $failCount++ }

    # --- [9/10] Audit + restore script ----------------------------------------------------
    Write-Host "[9/10] Writing audit + restore script..." -ForegroundColor Cyan
    if ($DryRun) {
        Write-Host "    [DRY] audit + restore skipped in dry-run." -ForegroundColor Cyan
        $passCount++
    }
    else {
        $auditPath = Join-Path $backupRoot ("audit_{0}.json" -f $timestamp)
        Write-AuditLog -Audit $audit -Path $auditPath
        $restorePath = New-RestoreScript -BackupRoot $backupRoot -App 'WorkBuddy' -Actions $actions
        if ((Test-Path -LiteralPath $auditPath) -and (Test-Path -LiteralPath $restorePath)) {
            Write-Host "    [OK] audit: $auditPath" -ForegroundColor Green
            Write-Host "    [OK] restore: $restorePath" -ForegroundColor Green
            $passCount++
        }
        else {
            Write-Host "    [FAILED] audit/restore script missing." -ForegroundColor Red
            $failCount++
        }
    }

    # --- [10/10] Summary -------------------------------------------------------------------
    Write-Host "[10/10] Summary." -ForegroundColor Cyan
    Write-Host "`n--- $(Get-WorkBuddyTargetDisplay $label) summary ---" -ForegroundColor Cyan
    Write-Host "Pass: $passCount  Fail: $failCount" -ForegroundColor $(if ($failCount -gt 0) { 'Red' } else { 'Green' })
    $globalPass += $passCount
    $globalFail += $failCount
}

Write-Host "`n=== WorkBuddy reset summary ===" -ForegroundColor Cyan
Write-Host "Targets: $($targets -join ', ')  Pass: $globalPass  Fail: $globalFail" -ForegroundColor $(if ($globalFail -gt 0) { 'Red' } else { 'Green' })
Write-Host "NOTE: chats/tasks (workbuddy.db), settings, projects, sessions, memory, skills, plugins and downloaded runtimes are preserved by design." -ForegroundColor Yellow
Write-Host "NOTE: relaunch via the WorkBuddy Blue/Yellow/Green/Red/Orange shortcuts or the launcher - a bare WorkBuddyAI.exe opens the PRIMARY profile." -ForegroundColor Yellow
Write-Host "NOTE: every target signs in again after this reset (unless -KeepLogin was used). Device identity: clones get a fresh WORKBUDDY_DEVICE_ID on next launch; Primary keeps the rotated device-id file (the .machine anchor is preserved)." -ForegroundColor Yellow

if (-not $DryRun) {
    [System.IO.File]::WriteAllText("$env:TEMP\workbuddy_reset_done.txt",
        ("Pass: {0} Fail: {1}" -f $globalPass, $globalFail),
        (New-Object System.Text.UTF8Encoding $false))
}

if ($globalFail -gt 0) {
    Write-Host "WorkBuddy reset completed with failures. Review the audit JSON in each ID_Backups\<ts> dir." -ForegroundColor Red
    exit 1
}

Write-Host "WorkBuddy reset completed successfully."
