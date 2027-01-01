#requires -Version 5.1
<#
.SYNOPSIS
  Read-only validator + dry-run printer for the GHOST patch-engine registry
  (tools\ghost_patch_registry.json) - Phase 2, Issue 1 of
  docs/GHOST_ENHANCEMENTS_PLAN.md.

.DESCRIPTION
  THE REGISTRY IS THE SINGLE SOURCE OF TRUTH for the asar patch engines. This
  tool NEVER writes anything: it loads the registry, validates it against the
  live repo (schema, file existence, engine-version sync, marker uniqueness,
  the asar patching policy), and prints a PASS/FAIL report plus an engine
  table. Exit 0 = all checks pass, exit 1 = at least one FAIL.

  Checks per engine:
    - required fields present (id, app, policyTier, script, mjs, engineVersion,
      markerName, probeType, probeTiers);
    - script + mjs exist relative to the repo root;
    - version sync: $script:EngineVersion in the .ps1 and ENGINE_VERSION in
      the .mjs match the registry's engineVersion (skipped for engines that
      declare ps1/mjsHasEngineVersionConstant = $false - their version lives
      in the marker's patchVersion);
    - markerName is unique across engines;
    - probeType is "signatures" (byte-probe for update recovery) or
      "sha-status", with a non-empty probeTiers list either way;
    - policy: app must be in policy.legacyApps, must NOT be in
      policy.forbiddenApps, and policyTier must be "legacy" (the asar patch
      engine set is frozen: zcode + opencode only).

  Modes:
    (default)   dry-run: validate + print, writes nothing.
    -Json       print the raw registry JSON (no validation), for tooling.
    -RegistryPath / -RepoRoot   overrides for the Pester tamper tests.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\ghost_patch_registry.ps1
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\ghost_patch_registry.ps1 -Json
#>
[CmdletBinding()]
param(
  [string]$RegistryPath,
  [string]$RepoRoot,
  [switch]$Json,
  # Accepted for CLI parity with the global verification gates; the tool is
  # ALWAYS read-only (dry-run semantics), so the switch changes nothing.
  [switch]$DryRun
)

$ErrorActionPreference = "Stop"

$RepoRootResolved = if ($RepoRoot) { (Resolve-Path -LiteralPath $RepoRoot).Path } else { (Resolve-Path (Join-Path $PSScriptRoot "..")).Path }
$RegistryPathResolved = if ($RegistryPath) { $RegistryPath } else { Join-Path $PSScriptRoot "ghost_patch_registry.json" }

$pass = 0
$fail = 0
function Write-Check {
  param([bool]$Ok, [string]$Message)
  if ($Ok) {
    $script:pass++
    Write-Host ("  PASS  {0}" -f $Message)
  } else {
    $script:fail++
    Write-Host ("  FAIL  {0}" -f $Message)
  }
}

# ── load ──────────────────────────────────────────────────────────────────────
if (-not (Test-Path -LiteralPath $RegistryPathResolved)) {
  Write-Host ("FAIL  registry file not found: {0}" -f $RegistryPathResolved)
  exit 1
}
if ($Json) {
  # raw dump for tooling - no validation, no writes
  Get-Content -LiteralPath $RegistryPathResolved -Raw | Write-Output
  exit 0
}
try {
  $reg = Get-Content -LiteralPath $RegistryPathResolved -Raw | ConvertFrom-Json
  $registryParses = $true
} catch {
  $registryParses = $false
  Write-Host ("FAIL  registry JSON does not parse: {0}" -f $_.Exception.Message)
  exit 1
}

Write-Host ("GHOST patch-engine registry dry-run (read-only) - {0}" -f $RegistryPathResolved)
Write-Host ""

# ── schema + policy ───────────────────────────────────────────────────────────
Write-Check ($reg.schemaVersion -eq 1) "schemaVersion is 1"
$legacyApps = @($reg.policy.legacyApps)
$forbiddenApps = @($reg.policy.forbiddenApps)
Write-Check ($legacyApps.Count -gt 0) "policy.legacyApps is non-empty"
Write-Check ($forbiddenApps.Count -gt 0) "policy.forbiddenApps is non-empty"
$overlap = @($legacyApps | Where-Object { $forbiddenApps -contains $_ })
Write-Check ($overlap.Count -eq 0) ("legacy/forbidden app sets are disjoint" + $(if ($overlap.Count) { " (overlap: $($overlap -join ', '))" } else { "" }))
Write-Check ($null -ne $reg.policy.rules -and @($reg.policy.rules).Count -gt 0) "policy.rules documents the asar patching policy"

$engines = @($reg.engines)
Write-Check ($engines.Count -gt 0) ("engines array is non-empty ({0} engines)" -f $engines.Count)

# ── per-engine checks ─────────────────────────────────────────────────────────
$seenMarkers = @{}
foreach ($e in $engines) {
  $label = "{0}" -f $e.id
  if (-not $e.id) { $label = "<missing-id>" }

  $required = @("id", "app", "policyTier", "script", "mjs", "engineVersion", "markerName", "probeType", "probeTiers")
  $missingFields = @($required | Where-Object { $null -eq $e.$_ })
  Write-Check ($missingFields.Count -eq 0) ("[{0}] required fields present" -f $label) | Out-Null
  if ($missingFields.Count -gt 0) { continue }

  Write-Check ($legacyApps -contains $e.app) ("[{0}] app '{1}' is a legacy asar-patch app" -f $e.id, $e.app)
  Write-Check ($forbiddenApps -notcontains $e.app) ("[{0}] app '{1}' is NOT a forbidden app" -f $e.id, $e.app)
  Write-Check ($e.policyTier -eq "legacy") ("[{0}] policyTier is 'legacy'" -f $e.id)

  $scriptPath = Join-Path $RepoRootResolved ($e.script -replace "/", "\")
  $mjsPath = Join-Path $RepoRootResolved ($e.mjs -replace "/", "\")
  Write-Check (Test-Path -LiteralPath $scriptPath) ("[{0}] script exists: {1}" -f $e.id, $e.script)
  Write-Check (Test-Path -LiteralPath $mjsPath) ("[{0}] mjs exists: {1}" -f $e.id, $e.mjs)

  # version sync (unify engine versions on the registry)
  if ($e.ps1HasEngineVersionConstant) {
    $ps1 = Get-Content -LiteralPath $scriptPath -Raw
    $m = [regex]::Match($ps1, '\$script:EngineVersion\s*=\s*(\d+)')
    Write-Check ($m.Success -and ([int]$m.Groups[1].Value) -eq [int]$e.engineVersion) ("[{0}] ps1 `$script:EngineVersion matches registry v{1}" -f $e.id, $e.engineVersion)
  } else {
    Write-Check $true ("[{0}] ps1 carries no version constant (marker patchVersion is the source) - skipped" -f $e.id)
  }
  if ($e.mjsHasEngineVersionConstant) {
    $mjs = Get-Content -LiteralPath $mjsPath -Raw
    $m = [regex]::Match($mjs, 'const\s+ENGINE_VERSION\s*=\s*(\d+)')
    Write-Check ($m.Success -and ([int]$m.Groups[1].Value) -eq [int]$e.engineVersion) ("[{0}] mjs ENGINE_VERSION matches registry v{1}" -f $e.id, $e.engineVersion)
  } else {
    Write-Check $true ("[{0}] mjs carries no ENGINE_VERSION constant - skipped" -f $e.id)
  }

  Write-Check (-not $seenMarkers.ContainsKey($e.markerName)) ("[{0}] markerName '{1}' is unique" -f $e.id, $e.markerName)
  $seenMarkers[$e.markerName] = $true

  Write-Check ($e.probeType -in @("signatures", "sha-status")) ("[{0}] probeType is a known update-recovery probe ({1})" -f $e.id, $e.probeType)
  $tierNames = @($e.probeTiers.PSObject.Properties.Name)
  $tierStrings = @($tierNames | ForEach-Object { @($e.probeTiers.$_) } | ForEach-Object { $_ })
  Write-Check ($tierNames.Count -gt 0 -and $tierStrings.Count -gt 0) ("[{0}] probeTiers carries at least one non-empty signature tier" -f $e.id)
}

# ── non-asar patches (policy completeness) ────────────────────────────────────
foreach ($p in @($reg.nonAsarPatches)) {
  $scriptPath = Join-Path $RepoRootResolved ($p.script -replace "/", "\")
  Write-Check (Test-Path -LiteralPath $scriptPath) ("[non-asar:{0}] script exists: {1}" -f $p.id, $p.script)
  Write-Check ($p.policyTier -eq "frozen-splice") ("[non-asar:{0}] stays a frozen splice (never an asar engine)" -f $p.id)
}

# ── engine table ──────────────────────────────────────────────────────────────
Write-Host ""
Write-Host "Engines:"
foreach ($e in $engines) {
  Write-Host ("  {0,-32} app={1,-9} v{2,-3} marker={3,-38} probe={4}" -f $e.id, $e.app, $e.engineVersion, $e.markerName, $e.probeType)
}
Write-Host ""
Write-Host ("RESULT: {0} pass, {1} fail{2}" -f $pass, $fail, $(if ($fail -eq 0) { " - registry consistent" } else { " - FIX THE FAILS ABOVE" }))
if ($fail -gt 0) { exit 1 }
exit 0
