# Features — GHOST (Guided Hardware & OS Scrubbing Toolkit)
> Last updated: 2027-01-01
> Status: `[X]` Complete · `[-]` In Progress · `[!]` Blocked · `[ ]` Planned

## Multi-instance isolation
- `[X]` ZCode clone suite (Primary + Second..Sixth, colors Blue/Yellow/Green/Red/Orange)
- `[X]` AutoClaw2 clone suite (Primary + c1..c5)
- `[X]` Cline clone suite (Primary + c1..c5, Tauri-based, no asar patching)
- `[X]` OpenCode desktop clone suite (Primary + c1..c5, asar patch for clone-home)
- `[X]` WorkBuddy clone suite (Primary + c1..c5, env levers)
- `[X]` WorkBuddy cross-instance chat sync (all-to-all mesh: `sync_workbuddy_chats.ps1` preview/apply/revert + `watch_workbuddy_chat_sync.ps1` watcher + launcher pre-launch pull)
- `[X]` CodeBuddy CLI profile pool (`CODEBUDDY_CONFIG_DIR` isolation across primary + c1..c5, shared locks + 429 cooldowns, Orca `-PoolNext` Command override; no identity spoofing)
- `[X]` AutoClaw CLI profile pool (tsingliuwin/autoclaw v2 Rust CLI; `USERPROFILE`→`AutoClawCliHome\cN` isolation across primary + c1..c5, shared locks + 429 cooldowns, Orca `openclaw` Command override; no identity spoofing)
- `[X]` Terminal agents light workers (claude-code, codex)
- `[X]` new_clone_suite (dynamic scaffold from intake)
- `[X]` Patch-engine registry (tools\ghost_patch_registry) + asar patch policy (legacy zcode/opencode only)
- `[ ]` Suite registry unification (tools\suite-registry.json)

## Identity resets
- `[-]` Linux reset scripts (some paths DERIVED; live Linux acceptance pending)
- `[-]` macOS reset scripts (subset; paths DERIVED, unverified until live Mac)
- `[X]` Reset scripts for Cursor, Windsurf/Devin, Trae, Qoder, QoderWork, MiniMax/OpenCode, ZCode, AutoClaw2, Cline, OpenCode desktop, WorkBuddy AI
- `[X]` Python core (backup, filesweep, winstore, json_patch, json_merge, sqlite_keys) for reset leaf logic
- `[X]` machine-id / device-id reset (change_device_id.ps1/.sh)

## Interface
- `[ ]` Unified Dashboard GUI (cards, connection status, RAM/CPU, quick actions)
- `[X]` GHOST.bat CLI menus
- `[X]` GHOST.exe WinForms hub (menu.json-driven, C# 5)
- `[X]` text status tools (status_all_instances, status_zcode_instances)

## RTL / Arabic support
- `[-]` Universal RTL Injector (tools\rtl_universal_injector; engine + driver landed, zcode profile; more apps pending)
- `[X]` ZCode bidi auto-direction (asar patch preload; opt-out ZCODE_BIDI_OFF=1)

## Quota / rate limits
- `[ ]` Shared quota classification unit (ghost_quota_lib)
- `[ ]` Local Proxy Router failover for genuine upstream 429/403
- `[X]` diagnose_zcode_throttle (read-only)
- `[X]` watch_zcode_captcha / refresh_zcode_second_chats -Watch (quota/captcha classification, cooldown)

## Non-admin mode
- `[ ]` ghost-admin host for admin-only operations (change_device_id, spoof_wmi_serials)
- `[X]` Non-elevated Primary launch (explorer.exe trick)
- `[X]` Clone launchers (never elevated)

## Testing / quality
- `[X]` parse-check (ps1) / node --check (mjs) gates in CI
- `[X]` Pester suites (menu parity, patch_surgery, python core)
- `[X]` repo-integrity tests
