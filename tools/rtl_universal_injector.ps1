#requires -Version 5.1
<#
.SYNOPSIS
  Standalone RTL (bidi auto-direction) injector for the GHOST-supported Electron
  apps - the universal unit extracted from the ZCode bidi patch (Phase 1,
  Issue 4 of docs/GHOST_ENHANCEMENTS_PLAN.md).

.DESCRIPTION
  Applies ONLY the bidi patch: appends a preload snippet inside resources\app.asar
  (via tools\rtl_universal_injector.mjs + tools\asar_surgery.mjs - asar surgery,
  no extract/repack) that injects a <style id="..."> making chat text blocks run
  the Unicode bidi algorithm per paragraph (Arabic RTL, English LTR, code blocks
  forced LTR) and stamps dir="auto". The renderer reads the app's opt-out env var
  directly (ZCode: ZCODE_BIDI_OFF=1) - no launcher or main-process changes.

  Per-app consumption (extensible via the profile table + APP_PROFILES in the .mjs):
    - Electron apps  : snippet appended after contextBridge.exposeInMainWorld()
                       call sites in preload bundles (specific per-app anchor
                       first, generic fallback second).
    - Tauri apps     : NOT supported by this driver yet - their init script
                       injection needs a different transport (documented; Phase 1
                       scope is Electron preload injection).

  Modes:
    -Status  (default) read-only: marker + asar signature probe.
    -DryRun            read-only probe of WHAT WOULD be patched (sites per file);
                       writes nothing.
    -Apply             backup -> engine patch -> verified swap -> marker.
                       Idempotent: a pristine asar gets one patch; an asar that
                       already carries the style id exits without writing.
                       App-update recovery: the auto-updater replaces app.asar
                       wholesale, so the driver byte-probes the asar for the
                       signature strings instead of trusting the marker file.
    -Restore           roll back to the backup recorded in the marker (or the
                       newest backup folder when the marker is gone).

  The install is never left without an app.asar (rename-based swap with retry +
  rollback). Every write is verified. Engine and driver versions move together.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\rtl_universal_injector.ps1 -App zcode -Status
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\rtl_universal_injector.ps1 -App zcode -Apply -DryRun
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\rtl_universal_injector.ps1 -App zcode -Apply
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\rtl_universal_injector.ps1 -App zcode -Restore
#>
[CmdletBinding()]
param(
  [ValidateSet("zcode")]
  [string]$App = "zcode",
  [switch]$Apply,
  [switch]$Restore,
  [switch]$Status,
  [switch]$DryRun,
  [string]$InstallDir
)

$ErrorActionPreference = "Stop"

# Must match ENGINE_VERSION in rtl_universal_injector.mjs.
$script:EngineVersion = 1

# App registry - mirrors the profiles in rtl_universal_injector.mjs. To support
# a new Electron app: add a profile there, an entry here, and (when its DOM
# differs from ZCode's) its own selectors in the .mjs profile.
$script:Apps = @{
  zcode = @{
    ProcessNames   = @("ZCode")   # covers the per-color clone copies too
    ExeProbeName   = "ZCode.exe"
    InstallDirs    = @(
      (Join-Path $env:LOCALAPPDATA "Programs\ZCode"),
      "C:\Program Files\ZCode",
      "C:\Program Files (x86)\ZCode"
    )
    MarkerName     = "rtl-injector-zcode.marker.json"
  }
}

function Find-ToolCmd {
  param([string]$Name, [string]$MissingMessage)
  $cmd = Get-Command $Name -ErrorAction SilentlyContinue
  if (-not $cmd) { throw $MissingMessage }
  return $cmd.Source
}

function Resolve-InstallDir {
  param([string]$Override, [hashtable]$AppSpec)
  $candidates = @()
  if ($Override) { $candidates += $Override }
  $candidates += $AppSpec.InstallDirs
  foreach ($c in $candidates) {
    if ($c -and (Test-Path (Join-Path $c $AppSpec.ExeProbeName)) -and (Test-Path (Join-Path $c "resources\app.asar"))) {
      return $c
    }
  }
  throw "$($AppSpec.ExeProbeName) install not found. Pass -InstallDir <path> explicitly."
}

function Assert-AppClosed {
  # Scoped to the install dir being patched: replacing app.asar under a running
  # exe from THAT dir is what corrupts things. Same-user processes expose .Path;
  # a process whose .Path is unreadable cannot be classified - warn, never skip
  # silently (mirrors the ZCode icon driver's guard).
  param([string]$InstallPath, [hashtable]$AppSpec)
  $procs = @()
  $unclassified = @()
  foreach ($name in $AppSpec.ProcessNames) {
    $all = @(Get-Process -Name "$name*" -ErrorAction SilentlyContinue)
    $procs += @($all | Where-Object { $_.Path -and ($_.Path -like "$InstallPath*") })
    $unclassified += @($all | Where-Object { -not $_.Path })
  }
  if ($unclassified.Count -gt 0) {
    Write-Warning ("{0} process(es) exposed no readable path and were NOT checked (PID(s): {1}). If the asar swap fails with the file in use, close every instance and re-run." -f
      $unclassified.Count, (($unclassified | Select-Object -First 5 -ExpandProperty Id) -join ", "))
  }
  if ($procs.Count -gt 0) {
    throw ("{0} from this install dir is running (PID(s): {1}). Close all its windows and try again." -f
      $AppSpec.ExeProbeName, (($procs | Select-Object -First 5 -ExpandProperty Id) -join ", "))
  }
}

function Test-SwapRetryableException {
  # Plain IO errors AND access-denied: antivirus commonly throws either while
  # scanning a just-written file. Cmdlets can wrap the real exception, so the
  # InnerException chain is walked too.
  param($ErrorRecord)
  $ex = $ErrorRecord.Exception
  while ($ex) {
    if ($ex -is [System.IO.IOException] -or $ex -is [System.UnauthorizedAccessException]) { return $true }
    $ex = $ex.InnerException
  }
  return $false
}

function Invoke-AsarSwap {
  # Rename-based swap of the candidate asar into the install resources dir:
  #   1. rename the live asar aside to app.asar.old (same-volume rename),
  #   2. move the candidate in (up to 6 tries, 300 ms apart - AV scan holds),
  #   3. delete .old only after the move succeeded; on final failure rename
  #      .old back so the install is NEVER left without an app.asar.
  # Asar-only by design: asar surgery never touches app.asar.unpacked.
  param(
    [string]$ResourcesDir,
    [string]$CandidateAsar,
    [long]$MinAsarBytes,
    [string]$BackupAsar
  )
  $asar = Join-Path $ResourcesDir "app.asar"
  $oldAsar = Join-Path $ResourcesDir "app.asar.old"

  if (-not (Test-Path $CandidateAsar)) { throw "candidate asar missing before swap: $CandidateAsar" }
  $candLen = (Get-Item $CandidateAsar).Length
  if ($candLen -lt $MinAsarBytes) {
    throw ("candidate asar sanity floor FAILED: {0} bytes < floor {1} - refusing to swap (recover with -Restore)." -f $candLen, $MinAsarBytes)
  }

  if (Test-Path $oldAsar) {
    # Leftover from a crashed earlier run; a locked one blocks the rename.
    try { Remove-Item $oldAsar -Force -ErrorAction Stop } catch {
      throw ("app.asar.old from an earlier run is locked and cannot be cleaned - close the locking process and re-run. ({0})" -f $_.Exception.Message)
    }
  }
  if (Test-Path $asar) { Rename-Item -LiteralPath $asar -NewName "app.asar.old" -ErrorAction Stop }
  try {
    $swapDone = $false
    for ($try = 1; $try -le 6; $try++) {
      try {
        Move-Item -Force $CandidateAsar $asar -ErrorAction Stop
        $swapDone = $true
        break
      } catch {
        if (-not (Test-SwapRetryableException $_)) { throw }
        if ($try -lt 6) {
          Write-Host ("      app.asar swap blocked (likely AV scanning the fresh candidate) - retry {0}/6 in 300 ms..." -f $try)
          Start-Sleep -Milliseconds 300
        }
      }
    }
    if (-not $swapDone) { throw "app.asar swap still blocked after 6 retries" }
    if (-not (Test-Path $asar)) { throw "swap verify FAILED: app.asar missing after move-in" }
    if ((Get-Item $asar).Length -lt $MinAsarBytes) { throw "swap verify FAILED: swapped asar below sanity floor" }
    Remove-Item $oldAsar -Force
  } catch {
    # rollback: the install is never left without a working app.asar
    if ((Test-Path $oldAsar) -and -not (Test-Path $asar)) {
      Rename-Item -LiteralPath $oldAsar -NewName "app.asar" -ErrorAction SilentlyContinue
    } elseif ((Test-Path $asar) -and (Test-Path $BackupAsar)) {
      # move-in succeeded but the floor verify rejected the candidate
      Copy-Item $BackupAsar $asar -Force
    }
    throw
  }
}

function Copy-BackupToStaging {
  # -Restore consumes backups by COPY so the backup itself stays intact.
  param([string]$BackupDir)
  $stage = Join-Path $env:TEMP ("rtl-restore-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
  New-Item -ItemType Directory -Path $stage -Force | Out-Null
  Copy-Item (Join-Path $BackupDir "app.asar") (Join-Path $stage "app.asar")
  return $stage
}

function Assert-DiskFreeFor {
  # Abort cleanly BEFORE anything is written when the target volume is short.
  param([string]$TargetPath, [long]$RequiredBytes, [string]$Purpose)
  $free = $null
  try {
    $drive = New-Object System.IO.DriveInfo(((Split-Path -Qualifier $TargetPath) + "\"))
    if ($drive.IsReady) { $free = $drive.AvailableFreeSpace }
  } catch { $free = $null }
  if ($null -ne $free -and $free -lt $RequiredBytes) {
    throw ("Not enough free disk space for {0}: {1:N0} MB free, need ~{2:N0} MB. Nothing was written yet." -f
      $Purpose, ($free / 1MB), ($RequiredBytes / 1MB))
  }
}

function Invoke-SignatureProbe {
  # Byte-probe the asar for the engine's signature strings (cheap
  # Buffer.includes pass). Text must corroborate the exit code before either
  # branch is trusted: 0+'OK' -> present, 1+'MISSING' -> absent, else abort
  # (a probe crash must never masquerade as a pristine asar).
  param([string]$NodeExe, [string]$AsarPath, [string[]]$Signatures)
  # Plain comma-joined list, NOT JSON: PS 5.1 native-arg quoting strips the
  # double quotes from JSON arrays on the way to node (CRT parsing), which
  # corrupts JSON.parse. Signatures are plain identifiers (no commas).
  $needCsv = ($Signatures -join ",")
  $probeOut = & $NodeExe -e "const fs=require('fs');try{const b=fs.readFileSync(process.argv[1]);const need=String(process.argv[2]).split(',');const missing=need.filter(s=>!b.includes(s));if(missing.length){console.log('MISSING '+missing.join(','));process.exit(1)}console.log('OK all-present');process.exit(0)}catch(e){console.error('PROBE_ERROR '+String((e&&e.message)||e));process.exit(3)}" $AsarPath $needCsv
  $probeText = ($probeOut -join " ")
  if ($LASTEXITCODE -eq 0 -and $probeText -match 'OK all-present') { return $true }
  elseif ($LASTEXITCODE -eq 1 -and $probeText -match 'MISSING') { return $false }
  else { throw ("app.asar probe failed (node exit {0}): {1}" -f $LASTEXITCODE, $probeText) }
}

function Get-EngineProfile {
  # Pull the live profile (styleId, optOutEnv) from the .mjs so the driver and
  # the engine cannot drift apart.
  param([string]$NodeExe, [string]$EngineUrl, [string]$AppId)
  $out = & $NodeExe -e "import(process.argv[1]).then(m => { const p = m.getAppProfile(process.argv[2]); console.log(JSON.stringify({styleId: p.styleId, optOutEnv: p.optOutEnv})); })" $EngineUrl $AppId
  if ($LASTEXITCODE -ne 0) { throw ("engine profile probe failed (node exit {0}): {1}" -f $LASTEXITCODE, ($out -join " ")) }
  return (($out | Where-Object { $_ -match '^\{' } | Select-Object -First 1) | ConvertFrom-Json)
}

# ── entry ──────────────────────────────────────────────────────────────────────
$AppSpec = $script:Apps[$App]
if (-not $AppSpec) { throw "unknown app '$App'" }

$NodeExe = Find-ToolCmd "node" "node not found on PATH (needed to run the injector engine)."
$Install = Resolve-InstallDir -Override $InstallDir -AppSpec $AppSpec
$Resources = Join-Path $Install "resources"
$Asar = Join-Path $Resources "app.asar"
$MarkerPath = Join-Path $Resources $AppSpec.MarkerName
$BackupsRoot = Join-Path $Resources "ID_Backups\rtl-injector\$App"
$EngineMjs = Join-Path $PSScriptRoot "rtl_universal_injector.mjs"
$EngineUrl = "file:///" + ($EngineMjs -replace "\\", "/")
$Work = $null

Write-Host "Install dir : $Install"
Write-Host "App         : $App (rtl injector engine v$script:EngineVersion)"

$profile = Get-EngineProfile -NodeExe $NodeExe -EngineUrl $EngineUrl -AppId $App
$styleId = $profile.styleId
$optOutEnv = $profile.optOutEnv

# Mode dispatch. DryRun always wins (read-only, even next to -Apply).
if ($DryRun) {
  Write-Host "[DryRun] Probing what WOULD be patched (nothing is written)..."
  $sigPresent = Invoke-SignatureProbe -NodeExe $NodeExe -AsarPath $Asar -Signatures @($styleId)
  Write-Host ("  signature probe      : {0}" -f $(if ($sigPresent) { "snippet present in app.asar" } else { "snippet ABSENT (pristine or update-wiped asar)" }))
  $probeOut = & $NodeExe $EngineMjs --probe $App $Asar
  $probeJson = $null
  try { $probeJson = ($probeOut -join "`n") | ConvertFrom-Json } catch {
    throw ("engine probe returned invalid JSON: {0}" -f ($probeOut -join "`n"))
  }
  if (-not $probeJson.ok) { throw ("engine probe FAILED: {0}" -f $probeJson.error) }
  Write-Host ("  files scanned        : {0}" -f $probeJson.filesScanned)
  Write-Host ("  opt-out env          : {0}=1" -f $probeJson.optOutEnv)
  Write-Host ("  already-applied files: {0}" -f $probeJson.alreadyAppliedFiles)
  Write-Host ("  patchable sites      : {0}" -f $probeJson.patchableSites)
  foreach ($f in $probeJson.files) {
    $kind = if ($f.alreadyApplied) { "already-applied" } else { "{0} site(s)" -f ($f.anchorSites + $f.fallbackSites) }
    Write-Host ("    {0} -> {1}" -f $f.file, $kind)
  }
  if ($probeJson.wouldPatch) { Write-Host "  DRYRUN VERDICT: patchable - an -Apply run would write a new app.asar." }
  elseif ($probeJson.alreadyAppliedFiles -gt 0) { Write-Host "  DRYRUN VERDICT: nothing to do - snippet already present." }
  else { Write-Host "  DRYRUN VERDICT: nothing to do - no anchors found (profile may not match this app version)." }
  exit 0
}

if (-not $Apply -and -not $Restore) {
  # -Status is the default mode (read-only).
  $sigPresent = Invoke-SignatureProbe -NodeExe $NodeExe -AsarPath $Asar -Signatures @($styleId)
  Write-Host ("  signature probe      : {0}" -f $(if ($sigPresent) { "snippet present in app.asar" } else { "snippet ABSENT (pristine or update-wiped asar)" }))
  if (Test-Path $MarkerPath) {
    try {
      $m = Get-Content -LiteralPath $MarkerPath -Raw | ConvertFrom-Json
      Write-Host ("  marker               : engine v{0}, applied {1}, backup {2}" -f $m.engineVersion, $m.appliedAt, $m.backupDir)
    } catch {
      Write-Host "  marker               : present but UNREADABLE"
    }
  } else {
    Write-Host "  marker               : absent"
  }
  exit 0
}

if ($Restore) {
  Assert-AppClosed -InstallPath $Install -AppSpec $AppSpec
  # Prefer the marker's backupDir; fall back to the newest folder only when the
  # marker is absent, unreadable, or its backup no longer holds an app.asar
  # (same policy as the ZCode icon driver, bug sweep 15).
  $backup = $null
  if (Test-Path $MarkerPath) {
    try {
      $restoreMarker = Get-Content -LiteralPath $MarkerPath -Raw | ConvertFrom-Json
      if ($restoreMarker.backupDir -and (Test-Path (Join-Path $restoreMarker.backupDir "app.asar"))) {
        $backup = Get-Item -LiteralPath $restoreMarker.backupDir
      }
    } catch { Write-Host "Marker unreadable - falling back to the newest backup folder." }
  }
  if (-not $backup) {
    $backup = Get-ChildItem -LiteralPath $BackupsRoot -Directory -ErrorAction SilentlyContinue |
      Sort-Object Name -Descending | Where-Object { Test-Path (Join-Path $_.FullName "app.asar") } |
      Select-Object -First 1
  }
  if (-not $backup) { throw "No backup found under $BackupsRoot - nothing to restore." }
  $backupLen = (Get-Item (Join-Path $backup.FullName "app.asar")).Length
  $restoreFloor = [long]($backupLen / 2)
  Write-Host "[1/2] Restoring app.asar from $($backup.Name) (staged copy)"
  Assert-DiskFreeFor -TargetPath $env:TEMP -RequiredBytes ([long]($backupLen * 1.3)) -Purpose "the -Restore staged copy"
  $stage = Copy-BackupToStaging -BackupDir $backup.FullName
  try {
    Invoke-AsarSwap -ResourcesDir $Resources `
      -CandidateAsar (Join-Path $stage "app.asar") `
      -MinAsarBytes $restoreFloor `
      -BackupAsar (Join-Path $backup.FullName "app.asar")
  } finally {
    if (Test-Path $stage) { Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue }
  }
  if (Test-Path $MarkerPath) { Remove-Item $MarkerPath -Force }
  Write-Host "[2/2] Marker removed."
  Write-Host "SUCCESS - original app.asar restored from $($backup.FullName)"
  exit 0
}

# ── -Apply ─────────────────────────────────────────────────────────────────────
Assert-AppClosed -InstallPath $Install -AppSpec $AppSpec

# Signature probe (update-recovery): signatures present -> the snippet is
# already in the live asar (this injector, the ZCode icon patch, or a manual
# run) - a second injection would only duplicate guarded snippets, so do
# nothing. Signatures missing -> pristine/update-wiped asar, patch it.
Write-Host "[0/4] Probing app.asar for the bidi signature..."
$sigPresent = Invoke-SignatureProbe -NodeExe $NodeExe -AsarPath $Asar -Signatures @($styleId)
if ($sigPresent) {
  Write-Host "  bidi snippet already present in app.asar - nothing to apply."
  Write-Host "  (Marked trees: check -Status. Update-wiped trees keep their marker; rerun after the next app update wipes the asar.)"
  exit 0
}
Write-Host "  signatures MISSING - pristine/update-wiped asar, patching."

$AsarLen = (Get-Item $Asar).Length
$Stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$BackupDir = Join-Path $BackupsRoot $Stamp

Write-Host "[1/4] Backup to $BackupDir"
# Peak-disk preflight: backup (1.25x) + candidate (1.25x) coexist on the
# install volume when it equals the TEMP volume; otherwise split the terms.
$TempRoot = (Split-Path -Qualifier $env:TEMP) + "\"
$InstallRoot = (Split-Path -Qualifier $BackupDir) + "\"
if ($TempRoot -ieq $InstallRoot) {
  Assert-DiskFreeFor -TargetPath $BackupDir -RequiredBytes ([long]($AsarLen * 2.6)) -Purpose "backup + patched candidate (same volume as temp)"
} else {
  Assert-DiskFreeFor -TargetPath $BackupDir -RequiredBytes ([long]($AsarLen * 1.3)) -Purpose "backup"
  Assert-DiskFreeFor -TargetPath $env:TEMP -RequiredBytes ([long]($AsarLen * 1.3)) -Purpose "the patched candidate asar (temp)"
}
New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
Copy-Item $Asar (Join-Path $BackupDir "app.asar")
if (-not (Test-Path (Join-Path $BackupDir "app.asar"))) { throw "backup verify FAILED: app.asar not copied" }

$Work = Join-Path $env:TEMP ("rtl-injector-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$CandidateAsar = Join-Path $Work "app.asar.candidate"
$ChecksDir = Join-Path $Work "checks"

try {
  New-Item -ItemType Directory -Path $Work -Force | Out-Null

  Write-Host "[2/4] Patching asar in memory + rebuilding candidate (asar surgery)..."
  $engineOut = & $NodeExe $EngineMjs $Asar $CandidateAsar $ChecksDir $App
  $engineJson = $null
  try { $engineJson = ($engineOut -join "`n") | ConvertFrom-Json } catch {
    throw ("injector engine returned invalid JSON: {0}" -f ($engineOut -join "`n"))
  }
  if (-not $engineJson.ok) {
    throw ("injector engine FAILED: {0} | totals: {1}" -f $engineJson.error, ($engineJson.totals | ConvertTo-Json -Compress))
  }
  $positiveSites = 0
  foreach ($r in $engineJson.results) {
    $n = $r.counts."preload-bidi"
    if ($n -gt 0) { $positiveSites += $n }
    Write-Host ("      {0}: sites={1}" -f $r.file, $n)
  }
  if ($engineJson.timings) {
    Write-Host ("      engine: patch {0}ms, node --check {1}ms, rebuild {2}ms, verify {3}ms" -f `
      $engineJson.timings.readPatchMs, $engineJson.timings.syntaxMs, $engineJson.timings.rebuildMs, $engineJson.timings.verifyMs)
  }
  if ($positiveSites -eq 0) {
    Write-Host "  engine reports zero real sites (raced patch or already present) - nothing written."
    exit 0
  }

  Write-Host "[3/4] Swapping patched asar into install..."
  $patchFloor = [long]($AsarLen / 2)
  Invoke-AsarSwap -ResourcesDir $Resources -CandidateAsar $CandidateAsar -MinAsarBytes $patchFloor -BackupAsar (Join-Path $BackupDir "app.asar")

  Write-Host "[4/4] Writing marker..."
  $marker = [ordered]@{
    appliedAt    = (Get-Date -Format "o")
    engineVersion = [int]$engineJson.engineVersion
    app          = $App
    installDir   = $Install
    backupDir    = $BackupDir
    patchedFiles = @($engineJson.patchedFiles)
    totals       = $engineJson.totals
    timings      = $engineJson.timings
  }
  $marker | ConvertTo-Json -Depth 4 | Set-Content -Path $MarkerPath -Encoding UTF8
  if (-not (Test-Path $MarkerPath)) { throw "marker verify FAILED: not written" }
} finally {
  if ($Work -and (Test-Path $Work)) { Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ("SUCCESS - bidi auto-direction applied. Set {0}=1 per launch to disable." -f $optOutEnv)
