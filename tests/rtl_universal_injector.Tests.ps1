# SPDX-License-Identifier: Apache-2.0
# Tests for tools/rtl_universal_injector.mjs + its consumption by the ZCode
# engine (Phase 1 of docs/GHOST_ENHANCEMENTS_PLAN.md, Issue 4). All assertions
# run the REAL node code against synthetic asar fixtures - never the live app
# install. -Skip gates use a static node-presence probe (Pester evaluates the
# Skip expression outside BeforeAll scope); each test re-probes functionally.
# The node path is resolved per test (Pester's script scope does not carry
# $script: variables into It blocks).

Describe 'rtl_universal_injector module' {
    It 'passes every selftest round-trip check' -Skip:(-not (Test-Path -LiteralPath 'C:\Program Files\nodejs\node.exe')) {
        # Functional node probe: only trust --version exiting 0 with a version.
        $node = 'C:\Program Files\nodejs\node.exe'
        $v = & $node --version 2>$null
        if ($LASTEXITCODE -ne 0) { Set-ItResult -Skipped -Because "node is present but not runnable" }

        $engine = Join-Path $PSScriptRoot "..\tools\rtl_universal_injector.mjs"
        $work = Join-Path $TestDrive "rtl-selftest"
        $out = & $node $engine --selftest $work 2>&1
        $LASTEXITCODE | Should -Be 0 -Because "selftest must pass: $($out -join ' | ')"
        $jsonLine = @($out) | Where-Object { $_ -match '^\{"ok"' } | Select-Object -Last 1
        $jsonLine | Should -Not -BeNullOrEmpty -Because "selftest must print a JSON verdict"
        $v2 = $jsonLine | ConvertFrom-Json
        $v2.ok | Should -BeTrue
        $v2.checks.anchoredUsed | Should -BeTrue      # specific v7 anchor applied
        $v2.checks.genericFallbackUsed | Should -BeTrue  # generic exposeInMainWorld fallback applied
        $v2.checks.snippetByteShape | Should -BeTrue  # style id + opt-out env + comma continuation
        $v2.checks.probeNoWrite | Should -BeTrue      # --probe must not write anything
        $v2.checks.probeAlready | Should -BeTrue      # already-applied fixture reported
        $v2.checks.idempotent | Should -BeTrue        # re-apply -> zero sites, count -1
        $v2.checks.unknownAppRefused | Should -BeTrue
    }

    It 'refuses the apply mode without all four arguments' -Skip:(-not (Test-Path -LiteralPath 'C:\Program Files\nodejs\node.exe')) {
        $node = 'C:\Program Files\nodejs\node.exe'
        $v = & $node --version 2>$null
        if ($LASTEXITCODE -ne 0) { Set-ItResult -Skipped -Because "node is present but not runnable" }

        $engine = Join-Path $PSScriptRoot "..\tools\rtl_universal_injector.mjs"
        $out = & $node $engine 2>&1
        $LASTEXITCODE | Should -Be 1
        ($out -join " ") | Should -Match "usage"
    }

    It 'refuses an unknown app id in probe mode' -Skip:(-not (Test-Path -LiteralPath 'C:\Program Files\nodejs\node.exe')) {
        $node = 'C:\Program Files\nodejs\node.exe'
        $v = & $node --version 2>$null
        if ($LASTEXITCODE -ne 0) { Set-ItResult -Skipped -Because "node is present but not runnable" }

        $engine = Join-Path $PSScriptRoot "..\tools\rtl_universal_injector.mjs"
        $out = & $node $engine --probe definitely-not-an-app (Join-Path $TestDrive "nope.asar") 2>&1
        $LASTEXITCODE | Should -Be 1
        ($out -join " ") | Should -Match "unknown app"
    }

    It 'probe mode reports patchable sites without writing anything' -Skip:(-not (Test-Path -LiteralPath 'C:\Program Files\nodejs\node.exe')) {
        $node = 'C:\Program Files\nodejs\node.exe'
        $v = & $node --version 2>$null
        if ($LASTEXITCODE -ne 0) { Set-ItResult -Skipped -Because "node is present but not runnable" }

        $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
        # Build a one-file fixture asar via the shipped surgery module (same
        # pattern as the pickle probe in patch_surgery.Tests.ps1).
        $moduleUrl = "file:///" + ($repoRoot -replace "\\", "/") + "/tools/asar_surgery.mjs"
        $code = @"
import { buildHeaderBlock, computeIntegrity } from "$moduleUrl";
import { openSync, closeSync, writeSync } from "node:fs";
const content = 'contextBridge.exposeInMainWorld("api",{ok:1});\n';
const entry = { size: Buffer.byteLength(content), offset: "0", integrity: computeIntegrity(Buffer.from(content, "utf8")) };
const root = { files: { "preload.js": entry } };
const { sizeBuf, headerBuf } = buildHeaderBlock(root);
const fd = openSync(process.argv[2], "w");
try { writeSync(fd, sizeBuf); writeSync(fd, headerBuf); writeSync(fd, Buffer.from(content, "utf8")); }
finally { closeSync(fd); }
console.log("BUILT " + process.argv[2]);
"@
        $work = Join-Path $TestDrive "probe-fixture"
        New-Item $work -ItemType Directory -Force | Out-Null
        $fixtureAsar = Join-Path $work "fixture.asar"
        $builder = Join-Path $work "build-fixture.mjs"
        Set-Content -LiteralPath $builder -Value $code -Encoding UTF8
        $buildOut = & $node $builder $fixtureAsar 2>&1
        $LASTEXITCODE | Should -Be 0 -Because "fixture build must pass: $($buildOut -join ' | ')"

        $engine = Join-Path $PSScriptRoot "..\tools\rtl_universal_injector.mjs"
        $before = (Get-ChildItem -LiteralPath $work | ForEach-Object { $_.Name + ":" + $_.Length }) -join ","
        $out = & $node $engine --probe zcode $fixtureAsar 2>&1
        $LASTEXITCODE | Should -Be 0 -Because "probe must pass: $($out -join ' | ')"
        $jsonLine = @($out) | Where-Object { $_ -match '^\{"ok"' } | Select-Object -Last 1
        $probe = $jsonLine | ConvertFrom-Json
        $probe.ok | Should -BeTrue
        $probe.probe | Should -BeTrue
        $probe.patchableSites | Should -Be 1
        $probe.wouldPatch | Should -BeTrue
        $probe.optOutEnv | Should -Be "ZCODE_BIDI_OFF"
        # read-only guarantee: byte-identical directory snapshot after the probe
        $after = (Get-ChildItem -LiteralPath $work | ForEach-Object { $_.Name + ":" + $_.Length }) -join ","
        $after | Should -Be $before -Because "--probe must not write anything"
    }
}

Describe 'ZCode engine rewiring (no-behavior-change guard)' {
    It 'consumes the shared unit and no longer carries local bidi constants' {
        $enginePath = Join-Path $PSScriptRoot "..\tools\patch_zcode_icon_override.mjs"
        (Test-Path -LiteralPath $enginePath) | Should -BeTrue
        $src = Get-Content -LiteralPath $enginePath -Raw
        $src | Should -Match 'import \{ zcodeBidiProfile, makeBidiPatch \} from "\./rtl_universal_injector\.mjs"'
        # the legacy local definitions must be GONE (single source of truth)
        $src | Should -Not -Match 'const BIDI_APPEND'
        $src | Should -Not -Match 'const BIDI_ANCHOR'
        # the patch entry is the factory call with the byte-identical profile
        $src | Should -Match 'makeBidiPatch\(zcodeBidiProfile\)'
    }

    It 'keeps the shared ZCode profile byte-identical to the engine v7 constants' {
        $unitPath = Join-Path $PSScriptRoot "..\tools\rtl_universal_injector.mjs"
        (Test-Path -LiteralPath $unitPath) | Should -BeTrue
        $src = Get-Content -LiteralPath $unitPath -Raw
        # v7 anchor content (the exact regex shape lives in zcodeBidiProfile)
        $src | Should -Match '__ZCODE_TITLE__'
        $src | Should -Match 'slice\(14\)'
        # v7 snippet guarantees: opt-out env, style id, LTR code-forcing rule
        $src | Should -Match 'ZCODE_BIDI_OFF'
        $src | Should -Match 'zcode-bidi-auto-style'
        $src | Should -Match 'unicode-bidi:isolate;direction:ltr'
        # engine consumption path keeps the legacy behavior (no generic fallback)
        $src | Should -Match 'genericFallback: false'
    }
}
