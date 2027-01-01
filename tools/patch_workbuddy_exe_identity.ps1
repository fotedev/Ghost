#requires -Version 5.1
<#
.SYNOPSIS
  Builds per-clone WorkBuddyAI-app.exe copies ("WorkBuddyAI-Blue.exe" ...
  "WorkBuddyAI-Orange.exe") in the install version dir and patches their
  embedded icon + FileDescription, so exe-image readers (Windows Task
  Manager groups, the RustyFiles dock's icon chain, WinRust's topbar /
  rtaskmgr) render one colored, named entry per clone instead of the stock
  green icon for every instance.

.DESCRIPTION
  The generic Task-Manager exe identity core (tools\exe_identity_lib.ps1,
  live-verified on the ZCode suite 2026-11-11) applied to WorkBuddy AI.
  Why it exists for this suite (2026-12-26): the RustyFiles dock takes a
  running app's icon from its exe file first (IconSource::File via
  IShellItemImageFactory - crates/rf-win/src/dock/icons.rs), and WinRust's
  topbar/rtaskmgr group by exe image the same way - neither reads the
  window-store AUMID stamp the taskbar watcher writes, so clones showed
  the stock icon everywhere except Explorer's own taskbar. Per-clone exe
  copies are the only lever those surfaces honor (the ZCode lesson).

  Same contract as the other suites' patchers: freshness marker
  "<exe>.ghost-id.json", running gate (skip-running), copy + one Win32
  update transaction + full re-read verify-after + JSONL audit at
  %LOCALAPPDATA%\ghost-workbuddy-exe-identity. The launcher's step [2b/4]
  is the primary path (fresh-check per launch, rebuild on drift); this
  menu row (WorkBuddy [18], gid 156) rebuilds all five on demand.

  Install-dir resolution mirrors the launcher's ladder: -InstallDir pin ->
  newest versions\<ver> holding WorkBuddyAI-app.exe -> throw. Copies lose
  Authenticode validity (SmartScreen caveat, same as the other suites);
  the Primary keeps the stock -app.exe untouched.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\patch_workbuddy_exe_identity.ps1 -Target All -DryRun
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\patch_workbuddy_exe_identity.ps1 -Target c3
#>
[CmdletBinding()]
param(
  [ValidateSet('c1', 'c2', 'c3', 'c4', 'c5', 'All')]
  [string]$Target = 'All',
  [string]$InstallDir,
  [switch]$DryRun,
  [switch]$Force
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'exe_identity_lib.ps1')

$script:EngineVersion = 1
$script:WbAuditDir = Join-Path $env:LOCALAPPDATA 'ghost-workbuddy-exe-identity'

function Get-WorkBuddyInstanceIdentityMap {
  # Per-clone exe-identity alias map (frozen cN keys; Blue..Orange display).
  return @{
    'c1' = @{ ExeName = 'WorkBuddyAI-Blue.exe';   DisplayName = 'Blue';   BrandingRepo = 'workbuddy-blue-branding' }
    'c2' = @{ ExeName = 'WorkBuddyAI-Yellow.exe'; DisplayName = 'Yellow'; BrandingRepo = 'workbuddy-yellow-branding' }
    'c3' = @{ ExeName = 'WorkBuddyAI-Green.exe';  DisplayName = 'Green';  BrandingRepo = 'workbuddy-green-branding' }
    'c4' = @{ ExeName = 'WorkBuddyAI-Red.exe';    DisplayName = 'Red';    BrandingRepo = 'workbuddy-red-branding' }
    'c5' = @{ ExeName = 'WorkBuddyAI-Orange.exe'; DisplayName = 'Orange'; BrandingRepo = 'workbuddy-orange-branding' }
  }
}

function Resolve-WorkBuddyInstallDir {
  # Same ladder as the launcher: -InstallDir pin -> newest versions\<ver>
  # holding WorkBuddyAI-app.exe (by [version] desc) under the install root.
  param([string]$Override)
  if ($Override) {
    if (Test-Path -LiteralPath (Join-Path $Override 'WorkBuddyAI-app.exe')) { return $Override }
    throw "no WorkBuddyAI-app.exe in -InstallDir '$Override'"
  }
  $versionsRoot = Join-Path $env:LOCALAPPDATA 'Programs\WorkBuddyAI\versions'
  if (Test-Path -LiteralPath $versionsRoot) {
    $dirs = @(Get-ChildItem -LiteralPath $versionsRoot -Directory -ErrorAction SilentlyContinue |
      Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'WorkBuddyAI-app.exe') })
    if ($dirs.Count -gt 0) {
      $sorted = @($dirs | Sort-Object { try { [version]$_.Name } catch { [version]'0.0' } } -Descending)
      return $sorted[0].FullName
    }
  }
  throw 'WorkBuddy install not found (no versions\<ver>\WorkBuddyAI-app.exe). Pass -InstallDir <version dir> explicitly.'
}

function Invoke-ExeIdentityPatch {
  param([string]$InstallPath, [hashtable]$Cfg, [switch]$DryRun, [switch]$Force)
  return Invoke-GhostExeIdentityPatch `
    -SourceExe (Join-Path $InstallPath 'WorkBuddyAI-app.exe') `
    -TargetExe (Join-Path $InstallPath $Cfg.ExeName) `
    -IcoPath (Join-Path (Join-Path $PSScriptRoot $Cfg.BrandingRepo) 'tray_icon.ico') `
    -FileDescription ("WorkBuddy AI " + $Cfg.DisplayName) `
    -ExeLabel $Cfg.ExeName `
    -TargetName $Target `
    -EngineVersion $script:EngineVersion `
    -SuiteProcessFamily 'WorkBuddyAI*' `
    -AuditDir $script:WbAuditDir `
    -DryRun:$DryRun -Force:$Force
}

# Dot-source guard (canonical repo pattern): direct runs continue into main;
# dot-sourcing (the Pester harness) defines the functions + map and returns
# WITHOUT resolving an install.
if ($MyInvocation.InvocationName -eq '.') { return }

# ---- main ----------------------------------------------------------------

try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }

$installPath = Resolve-WorkBuddyInstallDir -Override $InstallDir
$sourceExe = Join-Path $installPath 'WorkBuddyAI-app.exe'
$srcItem = Get-Item -LiteralPath $sourceExe
Write-Host "install = $installPath"
Write-Host "source  = $sourceExe ($([Math]::Round($srcItem.Length / 1MB, 1)) MB, engine $script:EngineVersion)"
if ($DryRun) { Write-Host 'mode    = DRY RUN (no writes)' -ForegroundColor Cyan }

$targets = @($Target)
if ($Target -eq 'All') { $targets = @('c1', 'c2', 'c3', 'c4', 'c5') }
$map = Get-WorkBuddyInstanceIdentityMap

$summary = @{ built = 0; fresh = 0; skipped = 0; dryrun = 0; failed = 0 }
foreach ($t in $targets) {
  $cfg = $map[$t]
  try {
    $result = Invoke-ExeIdentityPatch -InstallPath $installPath -Cfg $cfg -DryRun:$DryRun -Force:$Force
    if ($result -eq 'built') { $summary.built++ }
    elseif ($result -eq 'fresh') { $summary.fresh++ }
    elseif ($result -eq 'skip-running') { $summary.skipped++ }
    elseif ($result -eq 'dryrun') { $summary.dryrun++ }
  } catch {
    $summary.failed++
    Write-Host "[FAIL] $t ($($cfg.ExeName)): $($_.Exception.Message)" -ForegroundColor Red
    if ($_.ScriptStackTrace) { Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray }
    Write-GhostExeAuditLine -AuditDir $script:WbAuditDir -Entry @{ target = $Target; exe = $Cfg.ExeName; action = 'patch'; ok = 0; detail = $_.Exception.Message }
  }
}

Write-Host ''
if ($DryRun) {
  Write-Host "dry run: $($summary.dryrun) target(s) would be rebuilt. Re-run without -DryRun to apply."
} else {
  Write-Host "summary: $($summary.built) built, $($summary.fresh) already fresh, $($summary.skipped) skipped (running), $($summary.failed) failed"
}
if ($summary.failed -gt 0) { exit 1 }
exit 0
