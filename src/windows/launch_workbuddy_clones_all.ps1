#requires -Version 5.1
<#
.SYNOPSIS
  Launches ALL FIVE WorkBuddy clones sequentially (c1..c5).

.DESCRIPTION
  Thin sequential wrapper over launch_workbuddy_clone.ps1: one clone at a
  time (each launcher's verify-after acts as the stagger) plus a fixed 10s
  settle between clones - Electron mains + sandbox/editor children need a
  beat before the next boot, and the shared RAM guard (-MaxConcurrent 3)
  asks before exceeding the soft limit. Do NOT launch clones in parallel.

  Each fresh clone needs ONE manual sign-in afterwards (never automated).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File launch_workbuddy_clones_all.ps1
#>
param(
    [switch]$Status
)
$ErrorActionPreference = 'Stop'

$launcher = Join-Path $PSScriptRoot 'launch_workbuddy_clone.ps1'
if (-not (Test-Path $launcher)) { throw "launcher not found: $launcher" }

$clones = @('c1', 'c2', 'c3', 'c4', 'c5')

if ($Status) {
    foreach ($c in $clones) {
        & $launcher -Instance $c -Status
        Write-Host ''
    }
    return
}

for ($i = 0; $i -lt $clones.Count; $i++) {
    $c = $clones[$i]
    Write-Host ''
    Write-Host ("=== WorkBuddy clone {0} of 5: {1} ===" -f ($i + 1), $c) -ForegroundColor Cyan
    & $launcher -Instance $c
    if ($LASTEXITCODE -ne 0) {
        Write-Warning ("clone {0} launch reported failure (exit {1}) - continuing with the remaining clones." -f $c, $LASTEXITCODE)
    }
    if ($i -lt $clones.Count - 1) {
        Start-Sleep -Seconds 10
    }
}
Write-Host ''
Write-Host 'All five clones processed. Remember: ONE manual sign-in per fresh clone.' -ForegroundColor Green
