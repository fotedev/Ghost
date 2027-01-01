#Requires -Version 5.1
<#
.SYNOPSIS
  WorkBuddy AI clone launcher -Instance c1..c5 (Primary untouched).

.DESCRIPTION
  Launches the installed WorkBuddy AI desktop app (Electron) on a per-clone
  config home using the app's OWN native env levers - mined from the
  installed 5.13.4 app.asar (docs/WORKBUDDY_CLONES_SPEC.md, Phase 1):

    WORKBUDDY_CONFIG_DIR    -> the config home (default ~/.workbuddy-ai);
                               the app propagates it to CODEBUDDY_CONFIG_DIR
                               and every child (daemon, sandbox-center,
                               editor_sdk) inherits it.
    WORKBUDDY_USER_DATA_DIR -> Electron userData (default <config>\app);
                               sessionData derives as <userData>\session.
    WORKBUDDY_INSTANCE_NUMBER -> window title "WorkBuddy AI [N]" + the
                               deep-link scheme suffix (c1=2 .. c5=6).
    WORKBUDDY_DEVICE_ID     -> THE telemetry device-id override
                               (getStableDeviceId() checks it FIRST, before
                               the device-id files and the HKLM MachineGuid).
                               Without env or a file, a clone's device-id
                               converges to the MachineGuid - the
                               device-id.machine anchor file is the app's
                               anti-copy check: a device-id whose anchor does
                               not match this machine's MachineGuid is treated
                               as copied-from-another-machine and RESET to the
                               hardware id (live-verified 2026-12-26; rotating
                               device-id alone, anchor preserved, sticks).
                               The launcher persists one CSPRNG UUID per clone
                               in <CloneHome>\.workbuddy-clone-device-id and
                               sets the env var on every launch - the env
                               channel needs no anchor and the app never
                               rewrites the files when it is set. The reset
                               script rotates BOTH channels to one fresh UUID.

  Isolation needs NO asar patch: Electron's requestSingleInstanceLock keys
  off the userData dir, so distinct env = coexisting instances (live-probed
  2026-12-26: clone + Primary simultaneously, separate lockfiles, separate
  sandbox named pipes, Primary files byte-identical).

  The app is launched from its versioned -app.exe DIRECTLY (never the root
  stub WorkBuddyAI.exe - the stub would drop the env and open the Primary
  profile; never elevated - UIPI drag-drop lesson). Version resolution:
  -AppDir override -> newest versions\<ver> dir holding WorkBuddyAI-app.exe
  -> the probed 5.13.4 dir. A resolved version other than the probed one is
  LOUD (env-lever semantics were verified on 5.13.4; re-probe after updates).

.PARAMETER Instance
  Clone key c1..c5 (Blue/Yellow/Green/Red/Orange).

.PARAMETER Status
  Show this clone's status (home tree, lockfile, device id, sign-in hint,
  process match) WITHOUT launching.

.PARAMETER AppDir
  Pin the exact install version dir (the folder holding WorkBuddyAI-app.exe).
  Default: auto-probe the newest versions\<ver> under
  %LOCALAPPDATA%\Programs\WorkBuddyAI.

.PARAMETER MaxConcurrent
  Soft RAM guard threshold (shared ghost_launch_guard.ps1): at or above this
  many running WorkBuddy mains, launching another asks for confirmation.
  Each instance spawns Electron + sandbox-center + editor_sdk + node
  children - several concurrent instances risk the commit-limit renderer-OOM
  freeze documented for ZCode (2026-09-25).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File launch_workbuddy_clone.ps1 -Instance c1
  powershell -ExecutionPolicy Bypass -File launch_workbuddy_clone.ps1 -Instance c3 -Status
#>
param(
    [ValidateSet('c1', 'c2', 'c3', 'c4', 'c5')]
    [string]$Instance = 'c1',
    [switch]$Status,
    [string]$AppDir = '',
    [ValidateRange(1, 10)]
    [int]$MaxConcurrent = 3,
    [switch]$NonInteractive
)
$ErrorActionPreference = 'Stop'

# --- Instance definitions (MUST stay in sync with ------------------------------
# tools/install_workbuddy_clone_shortcuts.ps1 $InstanceDefs, the
# suite_status_lib.ps1 'workbuddy' entry, and reset_workbuddy.ps1) -------------
$InstanceDefs = @{
    'c1' = @{ Color = 'Blue';   Accent = '#066BCB'; InstanceNumber = 2; AumidSuffix = 'c1' }
    'c2' = @{ Color = 'Yellow'; Accent = '#D4AA10'; InstanceNumber = 3; AumidSuffix = 'c2' }
    'c3' = @{ Color = 'Green';  Accent = '#13826A'; InstanceNumber = 4; AumidSuffix = 'c3' }
    'c4' = @{ Color = 'Red';    Accent = '#CA0607'; InstanceNumber = 5; AumidSuffix = 'c4' }
    'c5' = @{ Color = 'Orange'; Accent = '#CB5D06'; InstanceNumber = 6; AumidSuffix = 'c5' }
}

# --- Pure helpers (Pester-tested; see tests\workbuddy_clone.Tests.ps1) =========

function New-WorkBuddyDeviceUuid {
    # CSPRNG UUIDv4 (RandomNumberGenerator.GetBytes - the repo convention for
    # generated ids; Guid.NewGuid is CoCreateGuid-backed but the explicit RNG
    # path keeps the shape obvious and testable).
    $bytes = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $bytes[6] = ($bytes[6] -band 0x0F) -bor 0x40   # version 4
    $bytes[8] = ($bytes[8] -band 0x3F) -bor 0x80   # variant 10xx
    $hex = ($bytes | ForEach-Object { $_.ToString('x2') }) -join ''
    return ('{0}-{1}-{2}-{3}-{4}' -f $hex.Substring(0, 8), $hex.Substring(8, 4), $hex.Substring(12, 4), $hex.Substring(16, 4), $hex.Substring(20, 12))
}

function Test-WorkBuddyDeviceIdShape {
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    # The app's own WORKBUDDY_DEVICE_ID validator: ^[a-z0-9-]{8,64}$ lowercased.
    return ($Value.Trim().ToLowerInvariant() -match '^[a-z0-9-]{8,64}$')
}

function Resolve-WorkBuddyAppExe {
    # Version ladder: -AppDir pin -> newest versions\<ver> -> $null.
    # The versioned layout (resolveWindowsInstallLayout in the app.asar) is:
    #   <installRoot>\versions\<ver>\WorkBuddyAI-app.exe + resources\app.asar
    # Sorting is by [version] descending so 5.13.4 < 5.14.0 < 5.9.0 correctly
    # (a lexical sort would rank 5.9.0 above 5.14.0).
    param([string]$InstallRoot, [string]$PinDir = '')
    if (-not [string]::IsNullOrWhiteSpace($PinDir)) {
        $exe = Join-Path $PinDir 'WorkBuddyAI-app.exe'
        if (Test-Path -LiteralPath $exe) { return $exe }
        return $null
    }
    $versionsRoot = Join-Path $InstallRoot 'versions'
    if (-not (Test-Path -LiteralPath $versionsRoot)) { return $null }
    $dirs = @(Get-ChildItem -LiteralPath $versionsRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'WorkBuddyAI-app.exe') })
    if ($dirs.Count -eq 0) { return $null }
    $sorted = @($dirs | Sort-Object { try { [version]$_.Name } catch { [version]'0.0' } } -Descending)
    return (Join-Path $sorted[0].FullName 'WorkBuddyAI-app.exe')
}

# --- Dot-source guard: everything below runs ONLY on direct execution =========
if ($MyInvocation.InvocationName -eq '.') { return }

# --- Paths ---------------------------------------------------------------------
$InstallRoot = Join-Path $env:LOCALAPPDATA 'Programs\WorkBuddyAI'
$ExePath = Resolve-WorkBuddyAppExe -InstallRoot $InstallRoot -PinDir $AppDir
$VersionDir = if ($ExePath) { Split-Path -Parent $ExePath } else { $null }
$AppVersion = if ($VersionDir) { Split-Path -Leaf $VersionDir } else { '' }
$ClonesRoot = Join-Path $env:USERPROFILE 'WorkBuddyClonesHome'
$CloneHome = Join-Path $ClonesRoot $Instance
$ConfigDir = Join-Path $CloneHome '.workbuddy-ai'          # WORKBUDDY_CONFIG_DIR
$UserDataDir = Join-Path $ConfigDir 'app'                  # WORKBUDDY_USER_DATA_DIR
$Lockfile = Join-Path $UserDataDir 'lockfile'
$DeviceIdFile = Join-Path $CloneHome '.workbuddy-clone-device-id'
$IdentityJson = Join-Path $UserDataDir '.workbuddy-clone-identity.json'
$PrimaryConfigDir = Join-Path $env:USERPROFILE '.workbuddy-ai'
$PrimaryDeviceIdFile = Join-Path $PrimaryConfigDir 'device-id'
$RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)   # src\windows -> repo root
$Def = $InstanceDefs[$Instance]
$BrandingDir = Join-Path $RepoRoot ("tools\workbuddy-" + $Def.Color.ToLowerInvariant() + "-branding")
$ExpectedTitle = "WorkBuddy AI [$($Def.InstanceNumber)]"

function Test-LockfileHeld {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return $false }
    try {
        $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'None')
        $fs.Close()
        return $false
    } catch { return $true }
}

function Get-CloneMarkerProcesses {
    # Electron children carry --user-data-dir=<clone userData> on their
    # command lines (gpu/renderer/network/crashpad) - that string only exists
    # under THIS clone's config dir, so any match proves the clone's tree.
    $procs = @(Get-CimInstance Win32_Process -Filter "Name LIKE 'WorkBuddyAI%'" -ErrorAction SilentlyContinue)
    $matched = @($procs | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($UserDataDir) })
    $readable = @($procs | Where-Object { $_.CommandLine }).Count -gt 0
    return @{ All = $procs; Matched = $matched; CommandLineReadable = $readable }
}

# --- Status mode --------------------------------------------------------------
if ($Status) {
    Write-Host "=== WorkBuddy $($Def.Color) clone status ($Instance) ==="
    Write-Host "clone home  : $CloneHome"
    Write-Host "config dir  : $ConfigDir"
    Write-Host "exists      : $(Test-Path $ConfigDir)"
    if (Test-LockfileHeld $Lockfile) {
        Write-Host 'lockfile    : HELD (instance running)'
    } elseif (Test-Path $Lockfile) {
        Write-Host 'lockfile    : free (cleanly stopped)'
    } else {
        Write-Host 'lockfile    : absent (never started)'
    }
    $procInfo = Get-CloneMarkerProcesses
    if ($procInfo.Matched.Count -gt 0) {
        Write-Host ("process     : {0} process(es) carry this clone's user-data-dir" -f $procInfo.Matched.Count)
    } elseif (-not $procInfo.CommandLineReadable) {
        Write-Host 'process     : WorkBuddy processes exist but command lines unreadable (WMI) - trust the lockfile probe'
    } else {
        Write-Host 'process     : no process carries this clone flag'
    }
    if (Test-Path $DeviceIdFile) {
        $devId = (Get-Content -LiteralPath $DeviceIdFile -Raw -ErrorAction SilentlyContinue).Trim()
        Write-Host ("device id   : {0}... (WORKBUDDY_DEVICE_ID override - effective telemetry id)" -f $devId.Substring(0, [Math]::Min(8, $devId.Length)))
    } else {
        Write-Host 'device id   : not minted yet (first launch generates the per-clone UUID)'
    }
    if (Test-Path $IdentityJson) {
        try {
            $id = Get-Content -LiteralPath $IdentityJson -Raw | ConvertFrom-Json
            Write-Host "identity    : instance=$($id.instance) number=$($id.instanceNumber) appVersion=$($id.appVersion)"
        } catch { Write-Host 'identity    : marker unreadable (will be rewritten on next launch)' }
    } else {
        Write-Host 'identity    : not written yet (first launch pending)'
    }
    if (Test-Path (Join-Path $ConfigDir 'auth\workbuddy-desktop-ai.info')) {
        Write-Host 'sign-in     : auth\workbuddy-desktop-ai.info present (verify in-app)'
    } else {
        Write-Host 'sign-in     : no auth info yet (anonymous - ONE manual sign-in pending)'
    }
    if ($ExePath) {
        Write-Host "app exe     : $ExePath (version $AppVersion)"
    } else {
        Write-Host 'app exe     : NOT FOUND (no versions\<ver>\WorkBuddyAI-app.exe under the install root)'
    }
    return
}

# --- Preflight ------------------------------------------------------------------
# The Primary snapshot (read-only) taken BEFORE anything launches: the
# verify-after compares it, so a clone-isolation breach is FAILED, never
# silent (playbook Phase 4).
$primaryDeviceBefore = $null
if (Test-Path -LiteralPath $PrimaryDeviceIdFile) {
    $primaryDeviceBefore = (Get-Content -LiteralPath $PrimaryDeviceIdFile -Raw -ErrorAction SilentlyContinue)
}
if (-not $ExePath) {
    Write-Error "WorkBuddyAI-app.exe not found. Looked for an -AppDir pin, then the newest versions\<ver> dir under $InstallRoot."
    exit 1
}
Write-Host "install     : $ExePath"
if ($AppVersion -ne '5.13.4') {
    Write-Warning "Resolved app version '$AppVersion' differs from the probed 5.13.4 - env-lever semantics (WORKBUDDY_*) were verified on 5.13.4; re-probe after the update if isolation misbehaves (see docs\WORKBUDDY_CLONES_SPEC.md)."
}

# --- Running guard --------------------------------------------------------------
# The single-instance lock keys off THIS clone's userData, so launching a
# RUNNING clone just focuses it - inform, not block.
$preInfo = Get-CloneMarkerProcesses
if ((Test-LockfileHeld $Lockfile) -or $preInfo.Matched.Count -gt 0) {
    Write-Warning "'$Instance' appears to be RUNNING (lockfile/marker) - this launch will focus it instead of starting a new copy."
    exit 0
}

# --- RAM/concurrency guard (shared lib) ----------------------------------------
. "$PSScriptRoot\ghost_launch_guard.ps1"
$wbMains = @(Get-GhostSuiteMainIds -WmiFamilyFilter "Name LIKE 'WorkBuddyAI%'")
if ($wbMains.Count -ge $MaxConcurrent) {
    $guardProceed = Invoke-GhostLaunchGuard -RunningMains $wbMains.Count -MaxConcurrent $MaxConcurrent `
        -SuiteName 'WorkBuddy' -WmiFamilyFilter "Name LIKE 'WorkBuddyAI%'" -ProcessFamily 'WorkBuddyAI*' `
        -RiskLine '[ram-guard] Each WorkBuddy instance also spawns sandbox-center, editor_sdk and node children - several concurrent instances risk the Windows commit-limit renderer-OOM freeze documented for ZCode (verified 2026-09-25). Launch sequentially.' `
        -NonInteractive:$NonInteractive
    if (-not $guardProceed) { exit 0 }
}

# --- Clone home + per-clone device UUID -----------------------------------------
Write-Host '[1/4] Preparing clone home + device identity...'
foreach ($d in @($CloneHome, $ConfigDir, $UserDataDir)) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}
$deviceId = $null
if (Test-Path -LiteralPath $DeviceIdFile) {
    $deviceId = (Get-Content -LiteralPath $DeviceIdFile -Raw -ErrorAction SilentlyContinue).Trim().ToLowerInvariant()
    if (-not (Test-WorkBuddyDeviceIdShape $deviceId)) {
        Write-Warning "Stored clone device id failed the app's shape check - minting a fresh UUID (old value: '$deviceId')."
        $deviceId = $null
    }
}
if (-not $deviceId) {
    $deviceId = New-WorkBuddyDeviceUuid
    [System.IO.File]::WriteAllText($DeviceIdFile, $deviceId, (New-Object System.Text.UTF8Encoding $false))
    $reread = (Get-Content -LiteralPath $DeviceIdFile -Raw).Trim()
    if ($reread -ne $deviceId) {
        Write-Host "[FAILED] clone device-id verify-after: wrote '$deviceId', re-read '$reread'." -ForegroundColor Red
        exit 1
    }
    Write-Host "      minted per-clone WORKBUDDY_DEVICE_ID $($deviceId.Substring(0, 8))... (stored at $DeviceIdFile)"
} else {
    Write-Host "      WORKBUDDY_DEVICE_ID $($deviceId.Substring(0, 8))... (persisted clone UUID)"
}

# --- [2b/4] Task Manager / dock identity - per-color exe copy -------------------
# Exe-image readers (Windows Task Manager groups, the RustyFiles dock icon
# chain - IconSource::File(exe) first, WinRust topbar/rtaskmgr) key off the
# EXECUTABLE's embedded icon + FileDescription, never the window AUMID
# stamp. So the clone launches from its per-color copy
# (WorkBuddyAI-<Color>.exe, icon + description patched by the generic
# exe-identity core; live-verified on ZCode/OpenCode). Best-effort by
# contract: any failure falls back to the stock -app.exe with a loud
# warning - never blocks the launch. The copy lives in the version dir, so
# Electron finds resources\app.asar exactly as from the stock exe.
$ExeIdentityTool = Join-Path $RepoRoot 'tools\patch_workbuddy_exe_identity.ps1'
$LaunchExe = $ExePath
$CloneExe = Join-Path $VersionDir ("WorkBuddyAI-" + $Def.Color + ".exe")
Write-Host '[2b/4] Task Manager identity - per-color exe copy'
if (Test-Path -LiteralPath $ExeIdentityTool) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ExeIdentityTool -Target $Instance -InstallDir $VersionDir
    if (($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $CloneExe)) {
        $LaunchExe = $CloneExe
        Write-Host "[launch] starting from WorkBuddyAI-$($Def.Color).exe (colored Task Manager / dock identity)." -ForegroundColor Green
    } else {
        Write-Host "[launch] exe copy unavailable (tool exit $LASTEXITCODE) - starting from the stock WorkBuddyAI-app.exe; Task Manager/dock keep the stock row." -ForegroundColor Yellow
    }
} else {
    Write-Host "[launch] tools\patch_workbuddy_exe_identity.ps1 not found - starting from the stock WorkBuddyAI-app.exe." -ForegroundColor Yellow
}

# Branding copy (self-contained record inside the clone home; the in-app
# window icon has NO hook in the patchless design - icons apply to the
# shortcut/taskbar identity via the shortcuts installer + watcher).
$brandingDest = Join-Path $CloneHome 'branding'
if (Test-Path -LiteralPath (Join-Path $BrandingDir 'tray_icon.ico')) {
    if (-not (Test-Path -LiteralPath $brandingDest)) { New-Item -ItemType Directory -Path $brandingDest -Force | Out-Null }
    Copy-Item -LiteralPath (Join-Path $BrandingDir 'tray_icon.ico') -Destination (Join-Path $brandingDest 'tray_icon.ico') -Force
    if (-not (Test-Path -LiteralPath (Join-Path $brandingDest 'tray_icon.ico'))) {
        Write-Warning "branding copy FAILED (non-fatal; shortcut icons still resolve from the repo branding dir)."
    }
} else {
    Write-Warning "Branding not found at $BrandingDir - shortcut/taskbar icon degraded to stock."
}

# Identity marker (diagnostics only - the app never reads it; rewritten fresh
# every launch and re-read verified).
$identity = [ordered]@{
    instance       = $Instance
    color          = $Def.Color
    instanceNumber = $Def.InstanceNumber
    configDir      = $ConfigDir
    userDataDir    = $UserDataDir
    aumidSuffix    = $Def.AumidSuffix
    expectedTitle  = $ExpectedTitle
    deviceIdPrefix = $deviceId.Substring(0, 8)
    appVersion     = $AppVersion
    exePath        = $ExePath
    launchedAt     = (Get-Date).ToUniversalTime().ToString('o')
}
$identityJsonText = $identity | ConvertTo-Json -Depth 3
[System.IO.File]::WriteAllText($IdentityJson, $identityJsonText, (New-Object System.Text.UTF8Encoding $false))
$verifyId = Get-Content -LiteralPath $IdentityJson -Raw | ConvertFrom-Json
if ($verifyId.instance -ne $Instance -or $verifyId.instanceNumber -ne $Def.InstanceNumber) {
    Write-Host '[FAILED] identity marker verify-after: re-read mismatch.' -ForegroundColor Red
    exit 1
}
Write-Host "      identity marker written (instance=$Instance, number=$($Def.InstanceNumber), title='$ExpectedTitle')"

# --- Ensure the taskbar watcher (ZCode 2e pattern) -------------------------------
function Test-WatcherRunning([string]$MutexName) {
    $created = $false
    $probe = New-Object System.Threading.Mutex($false, $MutexName, [ref]$created)
    $probe.Close()
    return (-not $created)
}
$WatcherScript = Join-Path $RepoRoot 'tools\watch_workbuddy_taskbar.ps1'
$WatcherMutex = 'GhostWorkBuddyTaskbarWatcher'
$WatcherLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'WorkBuddy taskbar watcher.lnk'
Write-Host '[2/4] Ensure taskbar watcher'
try {
    if (Test-WatcherRunning $WatcherMutex) {
        Write-Host '      watcher already running.'
    } else {
        if (-not (Test-Path -LiteralPath $WatcherLnk)) {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $WatcherScript -InstallAutostart | Out-Null
            if (-not (Test-Path -LiteralPath $WatcherLnk)) {
                Write-Host '      watcher autostart install failed (non-fatal - the watcher still starts now).' -ForegroundColor Yellow
            }
        }
        $fileArg = '"{0}"' -f $WatcherScript
        Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', $fileArg)
        Write-Host '      watcher started (hidden, autostart ensured).' -ForegroundColor Green
    }
} catch {
    Write-Host "      watcher could not be ensured ($($_.Exception.Message)) - continuing (taskbar buttons stay merged until the watcher runs)." -ForegroundColor Yellow
}

# --- [2c/4] Chat sync - pull chats from the other WorkBuddy profiles -------------
# The clone is closed here (running guard above), so it is a valid sync target:
# tools\sync_workbuddy_chats.ps1 -Target <cN> -Apply copies every chat the
# other profiles hold (Primary + sibling clones, read-only) into this clone's
# workbuddy.db + projects\ (docs\WORKBUDDY_CHAT_SYNC_SPEC.md). Best-effort and
# non-fatal: a failure warns and the launch continues.
$ChatSyncTool = Join-Path $RepoRoot 'tools\sync_workbuddy_chats.ps1'
if (Test-Path -LiteralPath $ChatSyncTool) {
    Write-Host '[2c/4] Chat sync - pull chats from the other profiles'
    try {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ChatSyncTool -Instance $Instance -Apply -Quiet
        if ($LASTEXITCODE -ne 0) {
            Write-Host "      chat sync reported issues (exit $LASTEXITCODE) - continuing (non-fatal)." -ForegroundColor Yellow
        }
    } catch {
        Write-Host "      chat sync skipped ($($_.Exception.Message)) - continuing." -ForegroundColor Yellow
    }
}

# --- Launch ----------------------------------------------------------------------
# Process-env level (saved + restored): Start-Process inherits the launcher's
# environment, and every app child (daemon-app-server, sandbox-center,
# editor_sdk, node workers) inherits from the app main. WORKBUDDY_CONFIG_DIR
# is also re-exported by the app itself to CODEBUDDY_CONFIG_DIR for its
# children (configureElectronApp) - setting both here keeps even pre-ready
# reads clone-local.
#
# 2026-12-30 (live-found): agent/CLI shells export ELECTRON_RUN_AS_NODE=1 (and
# a NODE_OPTIONS shim) - an inherited ELECTRON_RUN_AS_NODE makes the Electron
# exe behave as plain Node and exit 0 within a second ("no clone process tree"
# in verify-after). Strip both for the spawned app, restore afterwards.
Write-Host "[3/4] Launching WorkBuddy $($Def.Color) clone ($Instance)..."
$EnvMap = [ordered]@{
    'WORKBUDDY_CONFIG_DIR'    = $ConfigDir
    'CODEBUDDY_CONFIG_DIR'    = $ConfigDir
    'WORKBUDDY_USER_DATA_DIR' = $UserDataDir
    'WORKBUDDY_INSTANCE_NUMBER' = [string]$Def.InstanceNumber
    'WORKBUDDY_DEVICE_ID'     = $deviceId
}
$StripEnv = @('ELECTRON_RUN_AS_NODE', 'NODE_OPTIONS')
$savedEnv = @{}
foreach ($k in @($EnvMap.Keys) + $StripEnv) {
    $savedEnv[$k] = [Environment]::GetEnvironmentVariable($k)
}
foreach ($k in $StripEnv) { [Environment]::SetEnvironmentVariable($k, $null) }
foreach ($k in $EnvMap.Keys) {
    [Environment]::SetEnvironmentVariable($k, $EnvMap[$k])
}
try {
    $proc = Start-Process -FilePath $LaunchExe -WorkingDirectory $VersionDir -PassThru
} finally {
    foreach ($k in @($EnvMap.Keys) + $StripEnv) {
        [Environment]::SetEnvironmentVariable($k, $savedEnv[$k])
    }
}
Write-Host "      started pid $($proc.Id) (env restored in the launcher; the clone keeps its own block)"

# --- Verify-after-launch -----------------------------------------------------------
Write-Host '[4/4] Verify-after-launch (up to 45s)...'
$deadline = (Get-Date).AddSeconds(45)
$lockSeen = $false
$procSeen = $false
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 2
    if (-not $lockSeen -and (Test-LockfileHeld $Lockfile)) { $lockSeen = $true }
    $pi = Get-CloneMarkerProcesses
    if ($pi.Matched.Count -gt 0) { $procSeen = $true; break }
    if ($lockSeen -and -not $pi.CommandLineReadable) { break }
}
$ok = $false
if ($procSeen) {
    Write-Host '      [OK] clone process tree present (own --user-data-dir markers).' -ForegroundColor Green
    $ok = $true
} elseif ($lockSeen) {
    Write-Host '      [OK] clone lockfile held (command lines unreadable - WMI race; lockfile is the proof).' -ForegroundColor Green
    $ok = $true
} else {
    Write-Host '      [FAILED] no clone process tree and no held lockfile within 45s - the launch did not take. Check the clone log under <config>\logs.' -ForegroundColor Red
}
# Window title probe (best-effort WARN): the app titles the window from its
# name ("WorkBuddy AI [N]") once the main window exists - a mismatch here is
# the first symptom on an app update that changes naming.
$cloneWin = Get-Process -Name 'WorkBuddyAI*' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } |
    Where-Object { $_.MainWindowTitle -eq $ExpectedTitle } | Select-Object -First 1
if ($cloneWin) {
    Write-Host "      [OK] window title '$ExpectedTitle' (pid $($cloneWin.Id))." -ForegroundColor Green
} else {
    Write-Host "      [WARN] no window titled '$ExpectedTitle' yet (it may still be starting, or the app changed its naming - watcher classification falls back to markers/lockfile)." -ForegroundColor Yellow
}
# Primary isolation proof: the Primary device-id file must be byte-identical.
if ($null -ne $primaryDeviceBefore) {
    $primaryDeviceAfter = $null
    if (Test-Path -LiteralPath $PrimaryDeviceIdFile) {
        $primaryDeviceAfter = Get-Content -LiteralPath $PrimaryDeviceIdFile -Raw -ErrorAction SilentlyContinue
    }
    if ($primaryDeviceAfter -ne $primaryDeviceBefore) {
        Write-Host '      [FAILED] Primary device-id CHANGED across the clone launch - isolation breach, do not trust this clone.' -ForegroundColor Red
        $ok = $false
    } else {
        Write-Host '      [OK] Primary device-id unchanged (isolation proof).' -ForegroundColor Green
    }
}
if (-not $ok) { exit 1 }
Write-Host "WorkBuddy $($Def.Color) clone launched. Sign in ONCE inside this window (one credential = one instance); a bare WorkBuddyAI.exe launch always opens the Primary profile."
