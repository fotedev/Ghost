# GHOST Enhancements Plan — the 7 issues

> **Status:** DRAFT. **Date:** 2026-12-27.
> **Reference:** technical analysis of the GHOST repo — 7 issues.
> **Path:** docs\GHOST_ENHANCEMENTS_PLAN.md
> **Phase 0 decision:** work on the current repo (C:\programming\github\unban-machine-id), not a fork; changes stay in the working tree (repo policy: no auto-commit).

---

## 1. Shared decisions

1. Work on the current repo; no fork.
2. Cover the 7 issues as sequential phases; each phase has written acceptance criteria.
3. Every modified .ps1 gets a parse-check (`[System.Management.Automation.Language.Parser]::ParseFile`); every modified .mjs gets `node --check`.
4. No auto-commit.

---

## 2. Current-state analysis

### 2.1 Summary table

| # | Issue | Current state | Gap |
|---|---|---|---|
| 1 | app.asar patching | ZCode: `tools\patch_zcode_icon_override.ps1` (engine v9) + `tools\patch_zcode_business_exchange.ps1`; OpenCode: `tools\patch_opencode_clone_home.ps1` (engine v5); AutoClaw2: `tools\patch_autoclaw2_identity.ps1` (splice into main.cjs); Cline (Tauri) has no asar; WorkBuddy (Electron) has env levers only | three separate asar patch pairs duplicate driver/backup/marker/byte-probe/swap logic; engine versions duplicated; no documented policy |
| 2 | Dashboard GUI | `GHOST.exe` = WinForms hub from `src\desktop\GhostHub.cs` (C# 5 only) driven by `src\desktop\menu.json`; parity with `GHOST.bat` enforced by `tests\ghost_hub_menu.Tests.ps1`; status tools are text only | no cards, no RAM/CPU polling, no quick action buttons; `GHOST.exe` requires UAC while `GHOST.bat` does not |
| 3 | Dynamic clone builder | `tools\new_clone_suite.ps1` exists (intake JSON: slug, displayName, instanceCount 2..6, colors, exePath, elevatesItself, isolation, preferredPort); existing suites are frozen maps (ZCode Primary + Second..Sixth; AutoClaw2/Cline/OpenCode/WorkBuddy Primary + c1..c5) | no single suite registry; custom names/colors only via intake for new suites |
| 4 | RTL for Arabic | only ZCode, via `preload-bidi` inside `tools\patch_zcode_icon_override.mjs` (v7 within engine v9); opt-out `ZCODE_BIDI_OFF=1` | the RTL logic is tied to the ZCode asar patch file; no standalone unit for other tools |
| 5 | Auto-Failover & Quota Rotation | "System is busy" is server-side (`tools\diagnose_zcode_throttle.ps1`); no proxy/failover; classification duplicated across `tools\watch_zcode_captcha.ps1` and `tools\refresh_zcode_second_chats.ps1` | no shared classification unit; failover not applicable to busy (server-side) but may apply to genuine upstream 429/403 |
| 6 | Non-Admin Mode | `Assert-Administrator` used by reset_cursor, reset_devin, reset_minimax_opencode, reset_qoder, reset_qoderwork, reset_trae, reset_zcode, spoof_wmi_serials; `change_device_id.ps1` (LegacyReset/RepairProfiles) has its own admin gate; `src\desktop\app.manifest` forces requireAdministrator on GHOST.exe | the whole GHOST.exe requires UAC though only specific operations need it (MachineGuid, WMI, change_device_id) |
| 7 | Real and tested Linux/macOS support | `src\linux` has resets + `launch_zcode_clone.sh` + `launch_zcode_cli_light.sh`; `src\macos` has only 7 resetters (cursor, devin, minimax_opencode, qoder, qoderwork, trae, zcode) and no launch/clone layer; Python core (`src\python\ghost`) is complete for reset leaf logic (Phase 3); platform.py rows are DERIVED/unverified | macOS lacks launch/clone layer; some macOS resets are incomplete; DERIVED paths not verified |

### 2.2 Issue 1: app.asar patching

**Current state (notes)**

- ZCode: `tools\patch_zcode_icon_override.ps1` + `tools\patch_zcode_icon_override.mjs` (engine v9) — edits `resources\app.asar` in place to add: `ZCODE_ICON_DIR`, `ZCODE_AUMID_SUFFIX`, argv `--zcode-blue` / `--zcode-accent` / `--zcode-title` (with preload `__ZCODE_ACCENT__` / `__ZCODE_TITLE__`), and `preload-bidi` (bidi auto-direction for Arabic/English, code blocks forced LTR).
- `tools\patch_zcode_business_exchange.ps1` + `tools\patch_zcode_business_exchange.mjs` — edits only the `out\host\index.js` entry: `zLe=1e4` → `zLe=6e4`, one retry after a 3s backoff.
- OpenCode: `tools\patch_opencode_clone_home.ps1` + `.mjs` (engine v5) — clone-home (re-point userData/sessionData/XDG_* homes from argv `--opencode-clone-home`), clone-identity (AUMID/title/icon from a local JSON), service-registry (guards `delete process.env.XDG_STATE_HOME`).
- Shared engine: `tools\asar_surgery.mjs` (asar reader/writer, header + payload byte compare, `-SkipUnpackedSwap`).
- AutoClaw2: `tools\patch_autoclaw2_identity.ps1` — splice of 5 anchors into the unpacked main.cjs (env `ZWORK_*`).
- exe identity copies: `tools\exe_identity_lib.ps1` + `tools\patch_*_exe_identity.ps1` (zcode, autoclaw2, cline, opencode, workbuddy).
- Cline is Tauri (Rust + wry/WebView2) — no asar, nothing patchable.
- WorkBuddy is Electron — env levers only (`WORKBUDDY_CONFIG_DIR`, `WORKBUDDY_USER_DATA_DIR`, `WORKBUDDY_INSTANCE_NUMBER`, `WORKBUDDY_DEVICE_ID`).
- Existing isolation channels already present: ZCode env `ZCODE_*` + argv `--zcode-*`; OpenCode argv `--opencode-clone-*`; AutoClaw2 env `ZWORK_*`; Cline env `CLINE_DIR` / `CLINE_HUB_PORT` / `CLINE_SIDECAR_PORT`.

**Gap**

- Three separate asar patch pairs (`patch_zcode_icon_override`, `patch_zcode_business_exchange`, `patch_opencode_clone_home`) duplicate the driver/backup/marker/byte-probe/swap logic; only `asar_surgery.mjs` is shared.
- Engine versions are duplicated (v9, v5) in each .ps1/.mjs without a registry.
- No documented policy: which patches are correct and which are wrong by design.

**Phase 2 tasks**

- [x] Create a patch-engine registry: `tools\ghost_patch_registry.json` with per engine: app, script, mjs, engine version, signature strings, marker path (+ `tools\ghost_patch_registry.ps1` read-only dry-run validator).
- [x] Unify engine versions on the registry (v9 ZCode icon, v5 OpenCode clone-home, v1 business-exchange via marker patchVersion, v1 RTL injector; enforced by the validator's version-sync checks).
- [x] Document the asar patching policy: legacy for ZCode (icon/bidi/business-exchange) and OpenCode (clone-home) only; new suites (AutoClaw2, Cline, WorkBuddy) must not use it.
- [x] Keep post-update recovery (byte-probe) unified through the registry (probeType signatures/sha-status + probeTiers per engine).

**Acceptance**

- parse-check, node --check, Pester (patch_surgery) pass for the registry tooling.
- registry dry-run prints without writing.

### 2.3 Issue 2: Dashboard GUI

**Current state (notes)**

- `GHOST.exe` = WinForms hub from `src\desktop\GhostHub.cs` (C# 5 only, no SDK/NuGet); data read from `src\desktop\menu.json` at runtime; parity with `GHOST.bat` dispatch enforced by `tests\ghost_hub_menu.Tests.ps1`.
- `src\desktop\app.manifest` forces `requireAdministrator`; `tools\build_ghost_exe.ps1` verifies that string in the exe bytes.
- Status tools (text only): `tools\status_all_instances.ps1`, `tools\status_zcode_instances.ps1`, `tools\suite_status_lib.ps1` (shared classifier).
- No RAM/CPU polling, no cards, no quick action buttons anywhere.

**Gap**

- The current UI is a list/details view (ListView + TextBox); it does not show per-instance connection status plus RAM/CPU.
- `GHOST.exe` requires UAC while `GHOST.bat` does not (inconsistent non-admin story).

**Phase 3 tasks**

- [ ] Choose the stack: **Electron** (recommended) — reasons: the repo already ships Electron-based apps (OpenCode desktop, WorkBuddy) and Node is already required by the asar patch tools; Tauri would introduce a Rust toolchain with no repo precedent.
- [ ] Create a new GUI project outside the repo (e.g., `tools\ghost-hub\` or `apps\ghost-hub\`) with Electron: cards for each instance (ZCode, AutoClaw2, Cline, OpenCode, WorkBuddy, Terminal agents) showing connection status and RAM/CPU per process (Get-Process / ps / sysinfo).
- [ ] Quick action buttons per card: launch, reset (scrub identity), MCP sync, kill process, re-apply patch.
- [ ] Read `src\desktop\menu.json` as the single source for actions, plus the suite registry.
- [ ] The GUI must not require admin privileges.

**Acceptance**

- the project builds (npm run build);
- the UI shows the cards (verify via DOM/screencast if possible);
- Pester suites are unaffected;
- no change to GHOST.bat.

### 2.4 Issue 3: Dynamic clone builder

**Current state (notes)**

- `tools\new_clone_suite.ps1` exists (scaffold a new app multi-instance clone suite) with intake JSON: slug, displayName, instanceCount (2..6), colors[], exePath, elevatesItself, isolation (homeMarker|env), preferredPort.
- Existing suites are hardcoded maps in each launcher: ZCode (Primary + Second..Sixth; colors Blue/Yellow/Green/Red/Orange), AutoClaw2/Cline/OpenCode/WorkBuddy (Primary + c1..c5; repeated colors).
- Custom names/colors are supported only for suites generated via intake.

**Gap**

- No single suite registry; each suite hardcodes its maps in several files (launchers, shortcuts, taskbar maps).

**Phase 4 tasks**

- [ ] Create a suite registry: `tools\suite-registry.json` (slug, displayName, instanceNames, colors, isolation method, env levers/argv flags, patch tools, status scripts).
- [ ] Migrate `tools\new_clone_suite.ps1` to read the registry (keep `-Intake` for fixtures).
- [ ] Unify the existing suites (ZCode, AutoClaw2, Cline, OpenCode, WorkBuddy) on the registry.
- [ ] Support custom names/colors (e.g., a custom name like "Client S" instead of a fixed color name).

**Acceptance**

- registry dry-run;
- Pester for the registry;
- a new suite generated from the registry passes the new_clone_suite tests.

### 2.5 Issue 4: RTL generalization

**Current state (notes)**

- Only ZCode: `preload-bidi` inside `tools\patch_zcode_icon_override.mjs` (v7 within engine v9) — injects `<style id="zcode-bidi-auto-style">` (`unicode-bidi:plaintext`; code blocks forced `direction:ltr`) and re-stamps `dir="auto"` via a MutationObserver; opt-out via `ZCODE_BIDI_OFF=1`.
- No RTL/BiDi handling in OpenCode, AutoClaw2, Cline, WorkBuddy.

**Gap**

- The RTL logic is tied to the ZCode asar patch file.

**Phase 1 tasks**

- [x] Extract the bidi snippet into a standalone unit: `tools\rtl_universal_injector.mjs` (snippet + anchor discovery) with the same guarantees (marker, signature probe, backup, `-Restore`, update-recovery).
- [x] Driver: `tools\rtl_universal_injector.ps1` (interface: `-App <app>` with `-Apply` / `-Restore` / `-Status`, plus `-DryRun`).
- [x] Rewire the ZCode engine to consume the shared unit (done at the `.mjs` level: `makeBidiPatch(zcodeBidiProfile)`, byte-identical, genericFallback=false; no behavior change).
- [x] Document consumption per app (preload injection for Electron in the `.ps1` header; Tauri init-script transport documented as not-yet-supported).

**Acceptance**

- parse-check / node --check;
- a probe confirms the snippet exists in the target app;
- `ZCODE_BIDI_OFF=1` still opts out.

### 2.6 Issue 5: Auto-Failover & Quota Rotation

**Current state (notes)**

- `tools\diagnose_zcode_throttle.ps1` — read-only JSONL log parsing; "System is busy" is server-side (Start Plan admission control); busy after all retries = "model concurrency limit exceeded" (providerCode 3009).
- `tools\watch_zcode_captcha.ps1` — captcha stall -> restart the instance then resume sessions; capacity overload -> never stop (resume after a delay).
- `tools\refresh_zcode_second_chats.ps1 -Watch` — flags quota/rate-limit/captcha; cooldown 300s.
- No proxy/failover; classification duplicated.

**Gap**

- Classification is duplicated across tools.
- Failover is not applicable to busy (server-side) but may apply to genuine upstream 429/403.

**Phase 5 tasks**

- [ ] Create a shared classification unit (e.g., `tools\ghost_quota_lib.ps1` or a module in `src\python\ghost`) unifying the quota/rate-limit, captcha, and busy classification used by the three tools.
- [ ] Document that busy does not qualify for failover (server-side) with the recommended action (wait/retry).
- [ ] Build a Local Proxy Router (e.g., `tools\ghost_proxy_router.ps1` / `.mjs`): receives local requests and reroutes a failed account (HTTP 429/403 with account identity) to a backup account without breaking the session.

**Acceptance**

- router dry-run;
- a fake-upstream unit test;
- the three tools use the shared classification.

### 2.7 Issue 6: Non-Admin Mode

**Current state (notes)**

- `Assert-Administrator` (in `src\windows\identity_utils.ps1`) is called from reset_cursor, reset_devin, reset_minimax_opencode, reset_qoder, reset_qoderwork, reset_trae, reset_zcode, spoof_wmi_serials; `change_device_id.ps1` (LegacyReset/RepairProfiles) has its own admin gate.
- `src\desktop\app.manifest` forces `requireAdministrator` on GHOST.exe.
- Partial non-elevated handling exists: `src\windows\launch_zcode_primary.ps1` uses explorer.exe (medium IL) to launch the Primary.

**Gap**

- The whole GHOST.exe requires UAC though only specific operations need it (MachineGuid, WMI, change_device_id).

**Phase 6 tasks**

- [ ] Create a background admin host ("ghost-admin"): a Windows service (or a host listening on a local named pipe) that accepts one-shot commands (change_device_id, spoof_wmi_serials, reset scripts that need HKLM/WMI) and runs them.
- [ ] Remove `requireAdministrator` from `src\desktop\app.manifest` and update `tools\build_ghost_exe.ps1` verification.
- [ ] Update menu.json / GHOST.bat with "run elevated via ghost-admin" entries.

**Acceptance**

- GHOST.exe runs with normal user rights;
- admin operations work through the host;
- drag & drop works again in apps launched by GHOST.

### 2.8 Issue 7: Real and tested Linux/macOS support

**Current state (notes)**

- `src\linux` has resets (cursor, devin, trae, qoder, qoderwork, minimax_opencode, zcode), `change_device_id.sh`, `launch_zcode_clone.sh`, `launch_zcode_cli_light.sh`, `sync_zcode_assets.sh`.
- `src\macos` has only 7 resetters (cursor, devin, minimax_opencode, qoder, qoderwork, trae, zcode) and no launch/clone layer.
- Python core in `src\python\ghost` (backup, filesweep, winstore, json_patch, json_merge, sqlite_keys, identity, audit, platform) is complete for reset leaf logic (Phase 3 done).
- platform.py rows are DERIVED/unverified.

**Gap**

- macOS lacks a launch/clone layer; some macOS resets are incomplete; DERIVED paths are not verified.

**Phase 7 tasks**

- [ ] Complete `src\macos`: launch/clone layer (mirroring `src\linux\launch_zcode_clone.sh`) plus resets for remaining tools (cline, opencode, workbuddy, autoclaw2) while staying bash 3.2-safe.
- [ ] Document and verify DERIVED paths via live hosts (user-supervised) and update platform.py flags.
- [ ] Move new leaf logic to the Python core where possible (Phase 3 done; Phase 4 COM-heavy launchers/watchers stay PowerShell).

**Acceptance**

- `bash -n` passes for every .sh;
- macOS resets reviewed with fixtures;
- platform.py flags updated.

---

## 3. Cross-cutting work

- 3.1 Patch engine registry (Phase 2) — `tools\ghost_patch_registry.json`.
- 3.2 Suite registry (Phase 4) — `tools\suite-registry.json`.
- 3.3 Universal RTL injector (Phase 1) — `tools\rtl_universal_injector.{ps1,mjs}`.

---

## 4. Global verification gates

- parse-check every modified .ps1.
- node --check every modified .mjs.
- Pester: ghost_hub_menu parity, patch_surgery, python core tests.
- bash -n for every .sh.
- Every new tool: DryRun prints and writes nothing; verify-after after each write.

---

## 5. Final phase table

| Phase | Issue | Priority |
|---|---|---|
| 1 | RTL generalization (Issue 4) | extract shared RTL unit; ZCode keeps working |
| 2 | app.asar patching policy (Issue 1) | registry + policy doc; keep legacy patches |
| 3 | Dashboard GUI (Issue 2) | Electron dashboard; non-admin |
| 4 | Dynamic clone builder (Issue 3) | suite registry; custom names/colors |
| 5 | Auto-Failover & Quota Rotation (Issue 5) | shared classification + proxy router for genuine upstream limits |
| 6 | Non-Admin Mode (Issue 6) | ghost-admin host; remove requireAdministrator from GHOST.exe manifest |
| 7 | Linux/macOS support (Issue 7) | complete macOS layer; verify DERIVED paths |
