# SPDX-License-Identifier: Apache-2.0
# Tests for tools/ghost_patch_registry.json + tools/ghost_patch_registry.ps1
# (Phase 2, Issue 1 of docs/GHOST_ENHANCEMENTS_PLAN.md). The registry is the
# single source of truth for the asar patch engines; the validator tool is
# read-only. These tests run the REAL tool against the REAL registry plus
# tampered temp copies - never the live app installs.

Describe 'ghost_patch_registry.json schema + policy' {
    BeforeAll {
        $script:registryPath = Join-Path $PSScriptRoot "..\tools\ghost_patch_registry.json"
    }

    It 'exists and parses as JSON' {
        (Test-Path -LiteralPath $script:registryPath) | Should -BeTrue
        { Get-Content -LiteralPath $script:registryPath -Raw | ConvertFrom-Json | Out-Null } | Should -Not -Throw
    }

    It 'carries the frozen asar policy: legacy zcode/opencode, forbidden autoclaw2/cline/workbuddy' {
        $reg = Get-Content -LiteralPath $script:registryPath -Raw | ConvertFrom-Json
        $reg.schemaVersion | Should -Be 1
        @($reg.policy.legacyApps) | Should -Contain "zcode"
        @($reg.policy.legacyApps) | Should -Contain "opencode"
        @($reg.policy.forbiddenApps) | Should -Contain "autoclaw2"
        @($reg.policy.forbiddenApps) | Should -Contain "cline"
        @($reg.policy.forbiddenApps) | Should -Contain "workbuddy"
        $overlap = @(@($reg.policy.legacyApps) | Where-Object { @($reg.policy.forbiddenApps) -contains $_ })
        $overlap | Should -BeNullOrEmpty
        @($reg.policy.rules).Count | Should -BeGreaterThan 0
    }

    It 'registers every asar engine with complete, unique, policy-conformant metadata' {
        $reg = Get-Content -LiteralPath $script:registryPath -Raw | ConvertFrom-Json
        $engines = @($reg.engines)
        $engines.Count | Should -BeGreaterThan 0
        $required = @("id", "app", "policyTier", "script", "mjs", "engineVersion", "markerName", "probeType", "probeTiers")
        $seenMarkers = @{}
        foreach ($e in $engines) {
            foreach ($f in $required) { $e.$f | Should -Not -BeNullOrEmpty -Because "engine '$($e.id)' must carry '$f'" }
            @($reg.policy.legacyApps) | Should -Contain $e.app -Because "engine '$($e.id)' app must be legacy"
            @($reg.policy.forbiddenApps) | Should -Not -Contain $e.app -Because "engine '$($e.id)' app must not be forbidden"
            $e.policyTier | Should -Be "legacy"
            $seenMarkers.ContainsKey($e.markerName) | Should -BeFalse -Because "markerName '$($e.markerName)' must be unique"
            $seenMarkers[$e.markerName] = $true
            $e.probeType | Should -BeIn @("signatures", "sha-status")
            $tiers = @($e.probeTiers.PSObject.Properties | ForEach-Object { @($_.Value) } | ForEach-Object { $_ })
            $tiers.Count | Should -BeGreaterThan 0
        }
        # the known engines are all registered (unify engine versions on the registry)
        $ids = @($engines | ForEach-Object { $_.id })
        $ids | Should -Contain "zcode-icon-override"
        $ids | Should -Contain "zcode-business-exchange"
        $ids | Should -Contain "opencode-clone-home"
        $ids | Should -Contain "rtl-universal-injector-zcode"
    }

    It 'keeps engine versions in sync with the actual ps1/mjs constants' {
        $reg = Get-Content -LiteralPath $script:registryPath -Raw | ConvertFrom-Json
        $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
        foreach ($e in @($reg.engines)) {
            $scriptPath = Join-Path $repoRoot ($e.script -replace "/", "\")
            $mjsPath = Join-Path $repoRoot ($e.mjs -replace "/", "\")
            (Test-Path -LiteralPath $scriptPath) | Should -BeTrue -Because "engine '$($e.id)' script must exist"
            (Test-Path -LiteralPath $mjsPath) | Should -BeTrue -Because "engine '$($e.id)' mjs must exist"
            if ($e.ps1HasEngineVersionConstant) {
                $ps1 = Get-Content -LiteralPath $scriptPath -Raw
                $m = [regex]::Match($ps1, '\$script:EngineVersion\s*=\s*(\d+)')
                $m.Success | Should -BeTrue -Because "engine '$($e.id)' ps1 must declare `$script:EngineVersion"
                [int]$m.Groups[1].Value | Should -Be ([int]$e.engineVersion) -Because "engine '$($e.id)' ps1 version must match the registry"
            }
            if ($e.mjsHasEngineVersionConstant) {
                $mjs = Get-Content -LiteralPath $mjsPath -Raw
                $m = [regex]::Match($mjs, 'const\s+ENGINE_VERSION\s*=\s*(\d+)')
                $m.Success | Should -BeTrue -Because "engine '$($e.id)' mjs must declare ENGINE_VERSION"
                [int]$m.Groups[1].Value | Should -Be ([int]$e.engineVersion) -Because "engine '$($e.id)' mjs version must match the registry"
            }
        }
    }
}

Describe 'ghost_patch_registry.ps1 dry-run (read-only validator)' {
    BeforeAll {
        $script:tool = Join-Path $PSScriptRoot "..\tools\ghost_patch_registry.ps1"
        $script:registryPath = Join-Path $PSScriptRoot "..\tools\ghost_patch_registry.json"
    }

    It 'validates the real registry and writes nothing' {
        # Get-FileHash is not visible inside the Pester 6 runspace - use the
        # .NET API directly.
        $hash = { param($p) [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.IO.File]::ReadAllBytes($p))) }
        $before = & $hash $script:registryPath
        $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $script:tool 2>&1
        $LASTEXITCODE | Should -Be 0 -Because "the shipped registry must be consistent: $($out -join ' | ')"
        ($out -join "`n") | Should -Match 'RESULT: \d+ pass, 0 fail'
        ($out -join "`n") | Should -Not -Match '  FAIL'
        $after = & $hash $script:registryPath
        $after | Should -Be $before -Because "the dry-run must never write"
    }

    It 'exposes the raw registry via -Json' {
        $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $script:tool -Json 2>&1
        $LASTEXITCODE | Should -Be 0
        $reg = ($out -join "`n") | ConvertFrom-Json
        $reg.schemaVersion | Should -Be 1
    }

    It 'catches a tampered engine version' {
        $reg = Get-Content -LiteralPath $script:registryPath -Raw | ConvertFrom-Json
        $reg.engines | Where-Object { $_.id -eq "zcode-icon-override" } | ForEach-Object { $_.engineVersion = 99 }
        $tmp = Join-Path $TestDrive "tampered-version.json"
        $reg | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tmp -Encoding UTF8
        $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $script:tool -RegistryPath $tmp 2>&1
        $LASTEXITCODE | Should -Be 1
        ($out -join "`n") | Should -Match 'FAIL.*zcode-icon-override.*matches registry'
    }

    It 'catches a policy violation (forbidden app gets an asar engine)' {
        $reg = Get-Content -LiteralPath $script:registryPath -Raw | ConvertFrom-Json
        # clone a legacy engine and re-target it at a forbidden app
        $clone = $reg.engines[0].PSObject.Copy()
        $clone.id = "smuggled-cline-engine"
        $clone.app = "cline"
        $clone.markerName = "smuggled.marker.json"
        $reg.engines += $clone
        $tmp = Join-Path $TestDrive "tampered-policy.json"
        $reg | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tmp -Encoding UTF8
        $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $script:tool -RegistryPath $tmp 2>&1
        $LASTEXITCODE | Should -Be 1
        ($out -join "`n") | Should -Match 'FAIL.*smuggled-cline-engine.*forbidden'
    }
}
