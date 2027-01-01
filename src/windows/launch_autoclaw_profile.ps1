#Requires -Version 5.1
<#
.SYNOPSIS
  AutoClaw CLI profile pool (tsingliuwin/autoclaw v2 Rust binary) for Orca.

.DESCRIPTION
  Orca has no built-in `autoclaw` agent id: stable Orca (1.4.326) ships a closed
  TuiAgent catalog plus per-agent Command overrides (Settings -> Agents), and
  true custom CLI agent ids land only in a future release (upstream PR #90052,
  `customCliAgents`). The natural slot on stable is the built-in `openclaw`
  agent: AutoClaw (tsingliuwin) is the headless command-driven cousin of
  OpenClaw; on this host the 2026-12-30 `orca agent installed` probe lists
  claude/codebuddy/opencode/antigravity/freebuff/hermes/grok/pi/zcode/opencode2
  and NOT openclaw, so overriding it changes nothing else.

  Use as Orca's `openclaw` Command override:
    Command  : powershell
    Arguments: -NoProfile -ExecutionPolicy Bypass -File "<repo>\src\windows\launch_autoclaw_profile.ps1" -Rotate

  Or for a single explicit slot:
    ... -Slot c1

  Every worker launched by Orca then picks the next free configured slot
  automatically; locks and 429/quota cooldowns live in
  %USERPROFILE%\.autoclaw-pool\ and are shared across all processes.

  Upstream ground truth (github.com/tsingliuwin/autoclaw v2.0.0, src/config.rs,
  MIT; NOT Z.ai's desktop AutoClaw app):
  - The config/state dir is `<home>\.autoclaw` and home_dir() reads USERPROFILE
    (Windows) then HOME. There is NO dedicated dir-override env var, so profile
    isolation = a per-profile USERPROFILE+HOME override for the child process.
  - Auth is OpenAI-compatible API keys only: env OPENAI_API_KEY /
    OPENAI_BASE_URL / OPENAI_MODEL (provider env like DEEPSEEK_API_KEY also
    works), or ~/.autoclaw/setting.json, or ~/.autoclaw/.env (the only .env the
    CLI reads). AUTOCLOW_* vars tune behaviour (provider, max steps, timeouts).
  - Orchestrator contract: `autoclaw "<task>" -n -y --json` emits NDJSON events
    on stdout; exit 0 completed / 1 hard failure / 2 unfinished (step cap or
    timeout). No server/gateway/ACP/MCP mode exists in v2.0.0.

  Slots:
    primary -> the real %USERPROFILE%\.autoclaw (no env override)
    c1..c5  -> %USERPROFILE%\AutoClawCliHome\<cN>; the child process runs with
               USERPROFILE and HOME pointed at that dir. The override is
               whole-process: tools autoclaw spawns (git etc.) also see the
               slot's home - that IS the isolation boundary.

  A slot counts as CONFIGURED when its setting.json or .env exists (inside
  .autoclaw for c1..c5, directly in ~\.autoclaw for primary), or OPENAI_API_KEY
  is set in the environment. -Rotate skips unconfigured slots loudly (they
  would only fail at the first API call); -Slot runs one regardless (the
  onboarding path).

  First run per slot (interactive wizard; run it in a console or Orca
  terminal):
    powershell -NoProfile -ExecutionPolicy Bypass -File <this> -Slot c1 setup

  ARGUMENT BINDING CONTRACT (deliberate naming): every token the script cannot
  claim is passed through to autoclaw.exe verbatim - bare tokens (the task
  text, `setup`, `chat`) and unknown flags (`-n -y --json
  --allow-dangerous`) all land in the passthrough. To make that airtight, the
  pool's own parameters are named so AutoClaw's real flags (-n, -y, -m, -P)
  can never prefix-match them; do not use a bare `--` sentinel (it is passed
  through as a literal argument).

  No machine-id, device-id, or telemetry identity is modified. This is account
  separation for accounts you own, not ban evasion.

  Honest limits: Orca chat-mode stdin injection into autoclaw's interactive TUI
  is UNVERIFIED - drive it from an Orca terminal (TUI) or use the one-shot
  `-n -y --json` contract. Status hooks (the claude/codebuddy-hook.cmd family)
  are not built for this pool. Live autoclaw launches are user-supervised
  acceptance; only -Status, -Rotate (exhaustion path) and a stub-exe exit-code
  relay have been exercised on this host.

.PARAMETER Status
  Show the resolved binary, slots, config/auth markers, locks, cooldowns.
  Does not launch.

.PARAMETER Slot
  Launch on one named slot: primary | c1..c5. Extra args pass through
  (e.g. `setup`, or `"do the task" -n -y --json`).

.PARAMETER Rotate
  Pick the next free configured slot round-robin, acquire its lock, set the
  env overrides, and exec autoclaw.exe with all remaining args.

.PARAMETER Cooldown
  Put one slot in cooldown (used after a 429 / quota error).

.PARAMETER Release
  Clear the lock and cooldown for one slot.

.PARAMETER Seconds
  Cooldown duration for -Cooldown (default 60).

.PARAMETER Binary
  Explicit path to autoclaw.exe (also honoured via the AUTOCLAW_BINARY env var,
  the upstream npm launcher's variable).

.PARAMETER Passthrough
  Everything else, passed to autoclaw.exe verbatim.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File launch_autoclaw_profile.ps1 -Status
  powershell -NoProfile -ExecutionPolicy Bypass -File launch_autoclaw_profile.ps1 -Slot c1 setup
  powershell -NoProfile -ExecutionPolicy Bypass -File launch_autoclaw_profile.ps1 -Rotate -m glm-5.3 -n -y --json
#>
param(
  [switch]$Status,
  [ValidateSet('primary','c1','c2','c3','c4','c5')]
  [string]$Slot,
  [switch]$Rotate,
  [ValidateSet('primary','c1','c2','c3','c4','c5')]
  [string]$Cooldown,
  [ValidateSet('primary','c1','c2','c3','c4','c5')]
  [string]$Release,
  [int]$Seconds = 60,
  [string]$Binary,
  [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
  [string[]]$Passthrough
)

$ErrorActionPreference = 'Stop'

$PoolRoot = Join-Path $env:USERPROFILE '.autoclaw-pool'
$SlotRoot = Join-Path $env:USERPROFILE 'AutoClawCliHome'
$Slots = [ordered]@{
  primary = Join-Path $env:USERPROFILE '.autoclaw'
  c1 = Join-Path $SlotRoot 'c1'
  c2 = Join-Path $SlotRoot 'c2'
  c3 = Join-Path $SlotRoot 'c3'
  c4 = Join-Path $SlotRoot 'c4'
  c5 = Join-Path $SlotRoot 'c5'
}
$Names = @($Slots.Keys)
$CursorFile = Join-Path $PoolRoot 'cursor.txt'

if (-not (Test-Path -LiteralPath $PoolRoot)) {
  New-Item -ItemType Directory -Path $PoolRoot -Force | Out-Null
}
if ((Test-Path -LiteralPath $PoolRoot) -eq $false) {
  throw "Could not create pool state directory: $PoolRoot"
}

function Resolve-AutoclawBinary {
  $candidates = New-Object System.Collections.Generic.List[string]
  if ($Binary) { $candidates.Add($Binary) }
  if ($env:AUTOCLAW_BINARY) { $candidates.Add($env:AUTOCLAW_BINARY) }
  $candidates.Add((Join-Path $env:USERPROFILE 'Downloads\autoclaw-win32-x64\autoclaw.exe'))
  $npmRoot = $env:APPDATA
  if (-not $npmRoot) { $npmRoot = Join-Path $env:USERPROFILE 'AppData\Roaming' }
  $candidates.Add((Join-Path $npmRoot 'npm\node_modules\autoclaw-windows-x64\autoclaw.exe'))
  foreach ($c in $candidates) {
    if ($c -and (Test-Path -LiteralPath $c)) { return $c }
  }
  throw 'autoclaw.exe not found. Searched: ' + ($candidates -join '; ') +
        ' - pass -Binary <path>, set AUTOCLAW_BINARY, or run: npm install -g autoclaw'
}

function LockPath([string]$n) { Join-Path $PoolRoot "$n.lock" }
function CooldownPath([string]$n) { Join-Path $PoolRoot "$n.cooldown" }

function Read-Cursor {
  if (Test-Path -LiteralPath $CursorFile) {
    $v = (Get-Content -LiteralPath $CursorFile -Raw).Trim()
    $i = [array]::IndexOf($Names, $v)
    if ($i -ge 0) { return $i }
  }
  return -1
}
function Write-Cursor([int]$i) {
  $v = $Names[$i % $Names.Count]
  Set-Content -LiteralPath $CursorFile -Value $v -Encoding ascii -NoNewline
  if ((Get-Content -LiteralPath $CursorFile -Raw).Trim() -ne $v) {
    throw 'Cursor write verification failed'
  }
}
function Write-Audit([string]$line) {
  $stamp = (Get-Date).ToString('s')
  Add-Content -LiteralPath (Join-Path $PoolRoot 'pool.log') -Value "$stamp $line" -Encoding utf8
}
function Test-PidAlive([int]$pidValue) {
  if ($pidValue -le 0) { return $false }
  try { $null = Get-Process -Id $pidValue -ErrorAction Stop; return $true } catch { return $false }
}
function Is-Locked([string]$n) {
  $p = LockPath $n
  if (-not (Test-Path -LiteralPath $p)) { return $false }
  try {
    $obj = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
    if (Test-PidAlive ([int]$obj.pid)) { return $true }
  } catch { }
  Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
  return $false
}
function Cooldown-Remaining([string]$n) {
  $p = CooldownPath $n
  if (-not (Test-Path -LiteralPath $p)) { return 0 }
  try {
    $until = [datetimeoffset]::Parse((Get-Content -LiteralPath $p -Raw).Trim())
    $left = [int](($until - [datetimeoffset]::Now).TotalSeconds)
    if ($left -gt 0) { return $left }
  } catch { }
  Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
  return 0
}
function Test-SlotConfigured([string]$n) {
  $dir = $Slots[$n]
  $base = if ($n -eq 'primary') { $dir } else { Join-Path $dir '.autoclaw' }
  if (Test-Path -LiteralPath (Join-Path $base 'setting.json')) { return $true }
  if (Test-Path -LiteralPath (Join-Path $base '.env')) { return $true }
  if ($env:OPENAI_API_KEY) { return $true }
  return $false
}

function Invoke-Slot([string]$n, [string[]]$extra, [switch]$SkipIfBusy) {
  $script:LastSlotSkipped = $false
  $exe = Resolve-AutoclawBinary
  $slotDir = $Slots[$n]
  if ($n -ne 'primary') {
    New-Item -ItemType Directory -Path (Join-Path $slotDir '.autoclaw') -Force | Out-Null
    if ((Test-Path -LiteralPath (Join-Path $slotDir '.autoclaw')) -eq $false) {
      throw "Could not create slot directory: $slotDir"
    }
  }
  $lock = LockPath $n
  $state = @{ pid = $PID; slot = $n; startedAt = (Get-Date).ToString('o') } | ConvertTo-Json -Compress
  $fs = $null
  try {
    $fs = [System.IO.File]::Open($lock, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
  } catch {
    if ($SkipIfBusy) {
      $script:LastSlotSkipped = $true
      Write-Audit "skip $n busy"
      Write-Host "[pool] slot $n is locked by another process - skipped" -ForegroundColor Yellow
      return
    }
    $owner = 'unknown pid'
    try { $owner = 'pid ' + ((Get-Content -LiteralPath $lock -Raw | ConvertFrom-Json).pid) } catch { }
    throw "Slot '$n' is already locked by another pool process ($owner). Clear it with -Release $n if that process is gone."
  }
  $oldProfile = $env:USERPROFILE
  $oldHome = $env:HOME
  $code = 1
  try {
    $stream = New-Object System.IO.StreamWriter($fs)
    $stream.Write($state)
    $stream.Flush()
    $stream.Dispose()
    if ((Get-Content -LiteralPath $lock -Raw) -ne $state) { throw 'Lock write verification failed' }
    Write-Audit "acquire $n pid=$PID args=$($extra -join ' ')"
    if ($n -ne 'primary') {
      $env:USERPROFILE = $slotDir
      $env:HOME = $slotDir
      Write-Host "[pool] slot $n home: $slotDir" -ForegroundColor DarkGray
    } else {
      Write-Host "[pool] slot primary home: $oldProfile" -ForegroundColor DarkGray
    }
    if ($extra.Count -eq 0) {
      Write-Host '[pool] no task args given; starting interactive chat (Ctrl+C to exit). First run: pass "setup".' -ForegroundColor Yellow
    }
    & $exe @extra
    $code = $LASTEXITCODE
  } finally {
    $env:USERPROFILE = $oldProfile
    $env:HOME = $oldHome
    if ($fs) { $fs.Dispose() }
    Remove-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue
    Write-Audit "release $n pid=$PID exit=$code"
  }
}

if ($Status) {
  $exe = $null
  try { $exe = Resolve-AutoclawBinary } catch { $exe = $null }
  Write-Host "Pool root : $PoolRoot"
  Write-Host "Binary    : $(if ($exe) { $exe } else { 'NOT FOUND (see header for setup)' })"
  Write-Host ""
  Write-Host "Slot     | Dir exists | Configured | Lock | Cooldown | Dir"
  foreach ($n in $Names) {
    $dir = $Slots[$n]
    $exists = Test-Path -LiteralPath $dir
    $cfg = Test-SlotConfigured $n
    $locked = if (Is-Locked $n) { 'YES' } else { '-' }
    $cd = Cooldown-Remaining $n
    $cool = if ($cd -gt 0) { "${cd}s" } else { '-' }
    Write-Host ("{0,-8} | {1,-10} | {2,-10} | {3,-4} | {4,-8} | {5}" -f $n, $(if ($exists) {'yes'} else {'no'}), $(if ($cfg) {'yes'} else {'NO'}), $locked, $cool, $dir)
  }
  Write-Host ""
  Write-Host 'Onboard a slot: ... -Slot c1 setup   (then fill AutoClawCliHome\cN\.autoclaw\setting.json or .env)'
  exit 0
}

if ($Cooldown) {
  $until = [datetimeoffset]::Now.AddSeconds([Math]::Max(1, $Seconds)).ToString('o')
  $cdPath = CooldownPath $Cooldown
  Set-Content -LiteralPath $cdPath -Value $until -Encoding ascii -NoNewline
  if ((Get-Content -LiteralPath $cdPath -Raw).Trim() -ne $until) { throw 'Cooldown write verification failed' }
  Write-Audit "cooldown $Cooldown seconds=$Seconds"
  Write-Host "$Cooldown cooling down for ${Seconds}s"
  exit 0
}

if ($Release) {
  Remove-Item -LiteralPath (LockPath $Release) -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath (CooldownPath $Release) -Force -ErrorAction SilentlyContinue
  Write-Audit "release-manual $Release"
  Write-Host "Cleared lock and cooldown for $Release"
  exit 0
}

if ($Slot) {
  Invoke-Slot $Slot $Passthrough
  exit $LASTEXITCODE
}

if ($Rotate) {
  $start = (Read-Cursor) + 1
  if ($start -lt 0) { $start = 0 }
  $skipped = @()
  for ($k = 0; $k -lt $Names.Count; $k++) {
    $i = ($start + $k) % $Names.Count
    $n = $Names[$i]
    if ((Cooldown-Remaining $n) -gt 0) { $skipped += "$n(cooldown)"; continue }
    if (-not (Test-SlotConfigured $n)) { $skipped += "$n(unconfigured)"; continue }
    Write-Cursor $i
    Invoke-Slot $n $Passthrough -SkipIfBusy
    if (-not $script:LastSlotSkipped) { exit $LASTEXITCODE }
    $skipped += "$n(busy)"
  }
  if ($skipped.Count -gt 0) {
    Write-Audit ("rotate-exhausted skipped=" + ($skipped -join ','))
  }
  Write-Host ('All AutoClaw slots are locked, cooling down, or unconfigured. Skipped: ' + ($skipped -join ', ') + '. Onboard one: ... -Slot c1 setup') -ForegroundColor Red
  exit 429
}

Write-Host 'Use -Status, -Slot <name>, -Rotate, -Cooldown <name>, -Release <name>, or -Binary <path>.'
