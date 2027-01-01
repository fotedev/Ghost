#Requires -Version 5.1
<#
.SYNOPSIS
  CodeBuddy CLI multi-account profile pool (CODEBUDDY_CONFIG_DIR isolation).

.DESCRIPTION
  Orca has no built-in multi-account manager for CodeBuddy: its launch spec pins
  one CODEBUDDY_CONFIG_DIR (default %USERPROFILE%\.codebuddy). CodeBuddy CLI
  itself honours that variable, so each profile directory is an independent
  login/account. This launcher reuses the existing WorkBuddy clone config homes
  (C:\Users\FOTE\WorkBuddyClonesHome\cN\.workbuddy-ai), which already carry the
  same settings/auth/sessions/layout and are propagated as CODEBUDDY_CONFIG_DIR
  by the WorkBuddy app.

  No machine-id, device-id, or telemetry identity is modified. This is account
  separation for accounts you own, not ban evasion.

  Use as Orca's `codebuddy` Command override:
    Command  : powershell
    Arguments: -NoProfile -ExecutionPolicy Bypass -File "C:\programming\github\unban-machine-id\src\windows\launch_codebuddy_profile.ps1" -PoolNext

  Or for a single explicit account:
    ... -Profile c1 --acp

  Every worker launched by Orca then picks the next free account automatically;
  locks and 429 cooldowns live in %USERPROFILE%\.codebuddy-pool\ and are shared
  across all processes.

.PARAMETER Status
  Show profiles, config dirs, active locks and cooldowns. Does not launch.

.PARAMETER Profile
  Launch on one named profile: primary | c1..c5.

.PARAMETER PoolNext
  Pick the next free (unlocked, not cooling down) profile round-robin, acquire
  its lock, set CODEBUDDY_CONFIG_DIR, and exec CodeBuddy with all remaining args.

.PARAMETER MarkCooldown
  Put one profile in cooldown (used after a 429 / quota error).

.PARAMETER Release
  Clear the lock and cooldown for one profile.

.PARAMETER Seconds
  Cooldown duration for -MarkCooldown (default 60).

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File launch_codebuddy_profile.ps1 -Status
  powershell -NoProfile -ExecutionPolicy Bypass -File launch_codebuddy_profile.ps1 -Profile c1 --acp
  powershell -NoProfile -ExecutionPolicy Bypass -File launch_codebuddy_profile.ps1 -PoolNext --acp
#>
param(
  [switch]$Status,
  [ValidateSet('primary','c1','c2','c3','c4','c5')]
  [string]$Profile,
  [switch]$PoolNext,
  [ValidateSet('primary','c1','c2','c3','c4','c5')]
  [string]$MarkCooldown,
  [ValidateSet('primary','c1','c2','c3','c4','c5')]
  [string]$Release,
  [int]$Seconds = 60,
  [Parameter(ValueFromRemainingArguments = $true)]
  [string[]]$Passthrough
)

$ErrorActionPreference = 'Stop'

$PoolRoot = Join-Path $env:USERPROFILE '.codebuddy-pool'
$Cli = Join-Path $env:APPDATA 'npm\codebuddy.ps1'
if (-not (Test-Path -LiteralPath $Cli)) {
  $Cli = Join-Path $env:APPDATA 'npm\codebuddy.cmd'
}
if (-not (Test-Path -LiteralPath $Cli)) {
  throw "CodeBuddy CLI not found at %APPDATA%\npm\codebuddy.ps1 / .cmd"
}

$Profiles = [ordered]@{
  primary = Join-Path $env:USERPROFILE '.codebuddy'
  c1 = Join-Path (Join-Path $env:USERPROFILE 'WorkBuddyClonesHome\c1') '.workbuddy-ai'
  c2 = Join-Path (Join-Path $env:USERPROFILE 'WorkBuddyClonesHome\c2') '.workbuddy-ai'
  c3 = Join-Path (Join-Path $env:USERPROFILE 'WorkBuddyClonesHome\c3') '.workbuddy-ai'
  c4 = Join-Path (Join-Path $env:USERPROFILE 'WorkBuddyClonesHome\c4') '.workbuddy-ai'
  c5 = Join-Path (Join-Path $env:USERPROFILE 'WorkBuddyClonesHome\c5') '.workbuddy-ai'
}
$Names = @($Profiles.Keys)
$CursorFile = Join-Path $PoolRoot 'cursor.txt'

if (-not (Test-Path -LiteralPath $PoolRoot)) {
  New-Item -ItemType Directory -Path $PoolRoot -Force | Out-Null
}
if ((Test-Path -LiteralPath $PoolRoot) -eq $false) {
  throw "Could not create pool state directory: $PoolRoot"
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

function Invoke-Profile([string]$n, [string[]]$extra, [switch]$SkipIfBusy) {
  $script:LastProfileSkipped = $false
  $profileDir = $Profiles[$n]
  if (-not (Test-Path -LiteralPath $profileDir)) {
    throw "Profile '$n' config dir does not exist yet: $profileDir (sign in once with -Profile $n)"
  }
  $lock = LockPath $n
  $owner = [guid]::NewGuid().ToString('N')
  $state = @{ pid = $PID; profile = $n; owner = $owner; startedAt = (Get-Date).ToString('o') } | ConvertTo-Json -Compress

  # The named mutex is the ownership primitive: Windows releases it on process
  # death, and no other pool worker can acquire the profile during cleanup.
  # The CreateNew file is the inspectable status/audit record, not a lock
  # acquired by a racy Test-Path + Set-Content sequence.
  $mutex = [System.Threading.Mutex]::new($false, "Local\GHOST-CodeBuddy-$n")
  $owned = $false
  try { $owned = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
  if (-not $owned) {
    $mutex.Dispose()
    if ($SkipIfBusy) {
      $script:LastProfileSkipped = $true
      Write-Audit "skip $n busy"
      return
    }
    throw "Profile '$n' is already locked by another pool process. Clear stale state with -Release $n after that process exits."
  }

  $old = $env:CODEBUDDY_CONFIG_DIR
  $code = 1
  try {
    if (Is-Locked $n) {
      if ($SkipIfBusy) { $script:LastProfileSkipped = $true; return }
      throw "Profile '$n' is already locked by another process."
    }
    $fs = $null
    try {
      $fs = [System.IO.File]::Open($lock, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
    } catch [System.IO.IOException] {
      if ($SkipIfBusy) { $script:LastProfileSkipped = $true; return }
      throw
    }
    try {
      $stream = New-Object System.IO.StreamWriter($fs)
      $stream.Write($state)
      $stream.Flush()
      $stream.Dispose()
      if ((Get-Content -LiteralPath $lock -Raw) -ne $state) { throw 'Lock write verification failed' }
      Write-Audit "acquire $n pid=$PID owner=$owner args=$($extra -join ' ')"
      $env:CODEBUDDY_CONFIG_DIR = $profileDir
      & $Cli @extra
      $code = $LASTEXITCODE
    } finally {
      if ($fs) { $fs.Dispose() }
    }
  } finally {
    $env:CODEBUDDY_CONFIG_DIR = $old
    if (Test-Path -LiteralPath $lock) {
      try {
        $current = Get-Content -LiteralPath $lock -Raw | ConvertFrom-Json
        if ($current.owner -eq $owner) {
          Remove-Item -LiteralPath $lock -Force -ErrorAction Stop
        }
      } catch {
        Write-Warning "Could not verify/remove owned lock $lock - leaving it for stale-lock recovery."
      }
    }
    Write-Audit "release $n pid=$PID owner=$owner exit=$code"
    $mutex.ReleaseMutex()
    $mutex.Dispose()
  }
  exit $code
}

if ($Status) {
  Write-Host "Pool root: $PoolRoot"
  Write-Host "CLI      : $Cli"
  Write-Host ""
  Write-Host "Profile | Auth | Lock | Cooldown | Config dir"
  foreach ($n in $Names) {
    $profileDir = $Profiles[$n]
    $exists = Test-Path -LiteralPath $profileDir
    $auth = ($exists -and ((Test-Path -LiteralPath (Join-Path $profileDir 'auth')) -or (Test-Path -LiteralPath (Join-Path $profileDir 'local_storage'))))
    $locked = if (Is-Locked $n) { 'YES' } else { '-' }
    $cd = Cooldown-Remaining $n
    $cool = if ($cd -gt 0) { "${cd}s" } else { '-' }
    Write-Host ("{0,-7} | {1,-4} | {2,-4} | {3,-8} | {4}" -f $n, $(if ($auth) {'yes'} else {'no'}), $locked, $cool, $profileDir)
  }
  exit 0
}

if ($MarkCooldown) {
  $until = [datetimeoffset]::Now.AddSeconds([Math]::Max(1, $Seconds)).ToString('o')
  Set-Content -LiteralPath (CooldownPath $MarkCooldown) -Value $until -Encoding ascii -NoNewline
  Write-Audit "cooldown $MarkCooldown seconds=$Seconds"
  Write-Host "$MarkCooldown cooling down for ${Seconds}s"
  exit 0
}

if ($Release) {
  Remove-Item -LiteralPath (LockPath $Release) -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath (CooldownPath $Release) -Force -ErrorAction SilentlyContinue
  Write-Audit "release-manual $Release"
  Write-Host "Cleared lock and cooldown for $Release"
  exit 0
}

if ($Profile) {
  Invoke-Profile $Profile $Passthrough
}

if ($PoolNext) {
  $start = (Read-Cursor) + 1
  if ($start -lt 0) { $start = 0 }
  for ($k = 0; $k -lt $Names.Count; $k++) {
    $i = ($start + $k) % $Names.Count
    $n = $Names[$i]
    $profileDir = $Profiles[$n]
    if (-not (Test-Path -LiteralPath $profileDir)) { continue }
    if ((Cooldown-Remaining $n) -gt 0) { continue }
    if (Is-Locked $n) { continue }
    Write-Cursor $i
    Invoke-Profile $n $Passthrough -SkipIfBusy
    if ($script:LastProfileSkipped) { continue }
  }
  Write-Error 'All CodeBuddy profiles are locked or in cooldown. Wait for the earliest cooldown to expire, then retry.'
  exit 429
}

Write-Host 'Use -Status, -Profile <name>, -PoolNext, -MarkCooldown <name>, or -Release <name>.'
