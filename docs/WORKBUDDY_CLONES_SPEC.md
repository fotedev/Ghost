# WorkBuddy AI clones spec — Primary + c1..c5

Date: 2026-12-26. Status: **IMPLEMENTED + LIVE-VERIFIED on this host**
(launcher coexistence, watcher stamping, shortcuts and fleet status probed
live; reset live acceptance = user-supervised, per repo precedent).

Every claim below cites the installed app on this host (app.asar mining +
live probes) — the playbook rule: never inferred from upstream docs.

## 1. App facts

| Fact | Evidence |
|---|---|
| Install: `%LOCALAPPDATA%\Programs\WorkBuddyAI\`, versioned layout `versions\<ver>\WorkBuddyAI-app.exe` (root `WorkBuddyAI.exe` = stable stub launcher; `WorkBuddyUpdateService.exe` swaps version dirs) | directory listing; `resolveWindowsInstallLayout` in `main/workbuddy-paths.js` |
| App: `@genie/workbuddy-desktop` 5.13.4, Electron 37.10.3 (`version` file), `main: main/index.js`, `resources/app.asar` (197 MB) | app.asar `package.json` |
| Installed/running version at build time: **5.13.4** (`versions\5.13.4`, exe FileVersion 5.13.4, Tencent) | version info |
| No `autoUpdater`/`quitAndInstall` strings in `main/` — updates are stub/service-driven, in-app self-update does not wipe anything | asar grep |
| `resources/install-manifest.json` carries SHA256 per file (integrity manifest; whether the app self-verifies at launch is unprobed — the patchless design never touches it) | install-manifest.json |

## 2. Isolation levers (native, no patch)

Mined from `main/workbuddy-paths.js`, `main/workbuddy-product-config.js`,
`main/app-instance.js` (`configureElectronApp`) in the 5.13.4 app.asar:

| Lever | Semantics |
|---|---|
| `WORKBUDDY_CONFIG_DIR` (fallback `CODEBUDDY_CONFIG_DIR`) | The config home. Default `homedir + dataFolderName` (remote product config: `.workbuddy-ai`). `configureElectronApp` re-exports it as both env vars for every child (daemon-app-server, sandbox-center `--config appHome`, editor_sdk all derive from it). Relative values are rejected loudly by the app (`scheduleConfigDirErrorDialogAndExit`). |
| `WORKBUDDY_USER_DATA_DIR` | Electron userData. Default `<config>\app`. sessionData = `<userData>\session` (derived, not a separate lever). |
| `WORKBUDDY_INSTANCE_NUMBER` | Window/app name suffix: `WorkBuddy AI [N]`; also the deep-link scheme suffix (`workbuddy-ai-2` etc.). Fallback derivation: install-root basename `-(\d+)$` (side-by-side copies) — the launcher always sets the env explicitly. |
| `WORKBUDDY_DEVICE_ID` | **Telemetry device-id override** — see §4. Validated `^[a-z0-9-]{8,64}$` (lowercased) by `readDeviceIdOverride()`. |
| `WORKBUDDY_DEEPLINK_SCHEMES` / `WORKBUDDY_DEEPLINK_SCHEME` | Deep-link scheme override (not used by the launcher — see §6). |
| `WORKBUDDY_FORCE_NO_INSTANCE_NUMBER`, `WORKBUDDY_APP_NAME`, `WORKBUDDY_MACHINE_ID_PATH` (OHOS persisted-id fallback; win32 reads the registry) | Not used. |

**Single instance:** `electron.app.requestSingleInstanceLock()` in
`main/index.js` (`acquireSingletonLock`) — keyed off the userData dir
(Chromium), so distinct env = coexisting instances natively. The product
config's `win32MutexName: workbuddy-ai` field is **not referenced anywhere
in `main/`** (grep-verified; likely consumed by the stub launcher).

**Live probe (2026-12-26):** clone c1 launched with the full env block while
Primary ran — separate main tree, own `<config>\app\lockfile`, own sandbox
named pipe (`WorkBuddy_SandboxCenter_dc64a06fc61d7900_<pid>` vs Primary's
`…_1bb382eda0e2fb7e_8412`), own downloaded node runtime under
`<config>\binaries\node\versions\22.23.4-6`, Primary `device-id` file
byte-identical after. Window title: `WorkBuddy AI [2]` (c1).

## 3. Layout (FROZEN plumbing — never rename)

| | Path |
|---|---|
| Primary config | `%USERPROFILE%\.workbuddy-ai\` |
| Clone homes | `%USERPROFILE%\WorkBuddyClonesHome\c1..c5\` |
| Clone config (`WORKBUDDY_CONFIG_DIR`) | `<cN>\.workbuddy-ai\` |
| Clone userData (`WORKBUDDY_USER_DATA_DIR`) | `<cN>\.workbuddy-ai\app\` |
| Clone sessionData (derived) | `<cN>\.workbuddy-ai\app\session\` |
| Per-clone device UUID (launcher env source) | `<cN>\.workbuddy-clone-device-id` |
| Branding copy (launcher) | `<cN>\branding\tray_icon.ico` |

Display layer: shortcuts `WorkBuddy <Color>.lnk`; technical keys `c1..c5`;
instance numbers 2..6 (c1=2 … c5=6, Primary unnumbered); AUMID suffixes
`.c1`..`.c5`; accents = the shared ZCode palette
(`#066BCB/#D4AA10/#13826A/#CA0607/#CB5D06`, branding placeholders only —
no in-app recolor hook exists, see §7).

**No seeding.** Fresh profile per clone (Cline/OpenCode precedent): the app
creates the whole tree and downloads its runtimes on first launch. A
verbatim seed would copy `device-id`/`auth` (correlation) and trip the
app's own anti-copy anchor (§4). First launch is slower (runtime download)
— accepted.

## 4. Identity stores

`getStableDeviceId()` (`main/connector-harness-marketplace.js`), in order:

1. `WORKBUDDY_DEVICE_ID` env (shape-validated) — **returned immediately;
   the device-id files are not read or rewritten on this path.**
2. The `device-id` file, **unless** `copiedFromAnotherMachine()` is true:
   the `device-id.machine` anchor must equal this machine's hardware id
   (win32: `reg query HKLM\SOFTWARE\Microsoft\Cryptography /v MachineGuid`,
   wmic fallback). A profile copied from another machine (anchor ≠ hardware)
   has its device-id **reset to the hardware id** on first launch.
3. The hardware MachineGuid itself (written to both files).

Live-verified consequences (2026-12-26, throwaway clone probes):

- Fresh clone (no env): `device-id` = `device-id.machine` = HKLM MachineGuid
  (`255420d4-…` on the dev host) — **identical to Primary**.
- Writing a random UUID to **both** files → reverted to MachineGuid next
  launch (anchor mismatch = "copied").
- Writing a fresh v4 UUID to `device-id` **only** (anchor = MachineGuid
  untouched) → **sticks** across launches.

Suite consequences: the launcher always sets `WORKBUDDY_DEVICE_ID` from the
per-clone stored UUID (channel 1 — no anchor dependency). The reset script
rotates `device-id` (channel 2, anchor preserved/repaired to the hardware
MachineGuid) **and** the clone env-source file to the same fresh UUID.

Other stores (all inside the config dir unless noted):

| Store | Holds | Reset |
|---|---|---|
| `auth\workbuddy-desktop-ai.info` (+ `.device-report`) | desktop login credential | delete (skip `-KeepLogin`) |
| `keyblob` | connector-key encryption blob | delete (skip `-KeepLogin`) |
| `login-device-nonce` | login nonce | delete (skip `-KeepLogin`) |
| `app\session\Local State`, `app\session\Network\*` | OSCrypt key + web session cookies | scrub (skip `-KeepLogin`) |
| `app\session\{Cache,Code Cache,GPUCache,Dawn*,DIPS,SharedStorage,Shared Dictionary,Local Storage,WebStorage,blob_storage}` | Chromium caches | sweep (skip `-KeepLogin`) |
| `logs\`, `app\Crashpad\` | diagnostics | sweep |
| `workbuddy.db`, `settings.json`, `projects\`, `sessions\`, `memory\`, `skills\`, `plugins\`, `mcp.json`, `models.json`, `binaries\` | chats/tasks/settings/runtimes | **PRESERVED** — cross-instance chat sharing is a separate tool, `tools\sync_workbuddy_chats.ps1` (`docs/WORKBUDDY_CHAT_SYNC_SPEC.md`) |

**Shared signals no profile reset can rotate** (documented, ground-truth
class #1): the `machine-uuid.js` readers that hash the HKLM MachineGuid
directly (install-funnel telemetry), QIMEI (`resources/qimei.dll`,
`qm\qm-helper.exe` — Tencent device fingerprint), and the sibling dirs
`~\.workbuddy-key-fallback\` (connector-key fallback) and `~\.workbuddy\`
(legacy logs/local-models) which are homedir-relative, not config-relative.

## 5. Ports / IPC

No fixed ports. `editor_sdk.exe` binds an ephemeral port (recorded in
`<config>\.editor-sdk-recent-port.json`, per-config). Sandbox-center uses a
named pipe `\\.\pipe\WorkBuddy_SandboxCenter_<hash>_<pid>` — hash differs
per config dir (live-probed distinct for Primary vs clone). No port plan
needed (unlike Cline/AutoClaw2).

## 6. Deep links (degraded)

Schemes from product config: `workbuddy-ai` (+ always `buddy-app`), with the
instance suffix appended to non-`buddy-app` schemes (`workbuddy-ai-2`…).
`registerProtocolSchemes()` registers them against the **root stub**
`WorkBuddyAI.exe` on versioned installs — the stub spawns the app WITHOUT
the clone env, so a `buddy-app://` (or even `workbuddy-ai-2://`) callback
always boots the **Primary** profile. This is the ZCode clone-OAuth class:
in-app sign-in flows that avoid the browser callback work; flows that need
one will land on Primary. Mitigation candidate (v2): a deep-link forwarder
watcher modeled on `tools/watch_zcode_deeplink_forward.ps1`. Not in v1.

Because every clone launch re-registers its suffixed scheme (and the shared
`buddy-app`), the launcher ALWAYS sets `WORKBUDDY_INSTANCE_NUMBER` — the
Primary's `workbuddy-ai://` registration is never touched by a clone launch.

## 7. Visual identity

| Feature | v1 state |
|---|---|
| Window title | **Full (native):** `WorkBuddy AI [N]` from `WORKBUDDY_INSTANCE_NUMBER` (live-verified) |
| Taskbar button | **Full via watcher:** process AUMID is unconditionally `WorkBuddy.WorkBuddyAI` (`applyElectronAppConfiguration` → `resolveWin32AppUserModelId()`); `tools/watch_workbuddy_taskbar.ps1` stamps the window store `WorkBuddy.WorkBuddyAI.cN` + kick (live-verified read-back on Primary + c1). Shortcut AUMIDs match so pins group with windows. |
| Tray/window icon (in-app) | **Absent (patchless design):** no in-app tray hook without an asar patch. Shortcut/taskbar icons come from the stamped AUMID → shortcut icon. |
| Task Manager / dock identity (exe image) | **Full via per-color exe copies (2026-12-26):** `WorkBuddyAI-<Color>.exe` in the version dir (icon group + `FileDescription "WorkBuddy AI <Color>"` patched by the generic `exe_identity_lib` core; launcher step [2b/4] launches from the copy, rebuilds on drift). Required because the RustyFiles dock (`icons.rs`: `IconSource::File(exe)` first) and WinRust's topbar/rtaskmgr read the **exe image**, never the window AUMID — live-verified: c1 runs from `WorkBuddyAI-Blue.exe`, status signal `exe copy`. Copies lose Authenticode; ~204 MB per clone. |
| Accent recolor (in-app) | **Absent:** accents exist only as branding-icon tints (placeholder generation). |

V2 candidate if window stamping ever proves unstable: a one-site asar patch
of `resolveWin32AppUserModelId()` to append the env instance suffix
(re-apply per app version; install-manifest hashes may need attention).

## 8. Launching rules

- **Via the launcher/shortcuts ONLY.** A bare `WorkBuddyAI.exe` (stub) or
  bare `WorkBuddyAI-app.exe` opens the Primary profile with the Primary
  device identity. The launcher always spawns the resolved
  `versions\<ver>\WorkBuddyAI-app.exe` directly, detached, never elevated
  (UIPI drag-drop), with the five `WORKBUDDY_*`/`CODEBUDDY_*` env vars set
  at process level (saved/restored around `Start-Process`).
- **Version ladder:** `-AppDir` pin → newest `versions\<ver>` holding the
  exe (by `[version]` sort) → loud failure. A resolved version ≠ 5.13.4
  warns (lever semantics probed on 5.13.4).
- **Sequential only**, `MaxConcurrent 3` soft RAM guard (shared
  `ghost_launch_guard.ps1`) — each instance spawns Electron + sandbox-center
  + editor_sdk + node children (the dev host carried Primary + 1 clone at
  ~46% commit).
- Already-running clone → inform + exit 0 (focus semantics via the app's own
  single-instance lock).
- Verify-after-launch: own `--user-data-dir` marker processes + held
  lockfile + expected window title + **Primary `device-id` byte-identical**
  (isolation proof; mismatch = FAILED).

## 9. Classification (status/watcher)

- Mains: bare-exe `WorkBuddyAI-app.exe` (EC-K01 rule; the stub is a transient
  bare main too). Children carry `--user-data-dir=<config>\app` — subtree
  markers claim clones deterministically (`suite_status_lib` `workbuddy`
  entry); unmarked tree = Primary.
- Passive signal: Electron lockfile held-probe
  (`<config>\app\lockfile`, Primary `~\.workbuddy-ai\app\lockfile`).
- Titles: Primary `WorkBuddy AI`, clones `WorkBuddy AI [2..6]` (title-map
  fallback with the lib's ambiguity guard).

## 10. Menu wiring

GHOST.bat main menu **[8] WorkBuddy Multi-Instance & Clones**; submenu
locals 1–17 (Launch 1–7 / Maintenance 8–10 / Identity Resets 11–17), plus
[18] Task Manager icons (gid 156) and the 2026-12-30 Chat Sync section
[19] preview (gid 157) / [20] sync now (gid 158) / [21] watcher (gid 159) /
[22] autostart on (gid 160) / [23] autostart off (gid 161 — see
`docs/WORKBUDDY_CHAT_SYNC_SPEC.md`); gids **139–161**; `menu.json`
`WorkBuddy` section in parity. Fleet status:
`tools/status_all_instances.ps1 -Suites workbuddy` (also in the default
all-suites run).

## 11. Risks / open items

- App update swaps `versions\` dirs: the launcher auto-probes the newest;
  lever semantics must be re-probed per version (spec = 5.13.4 truth).
- Remote product config (`acc-product-config-v3-*.json` cache, per-pid)
  controls `dataFolderName`/`win32AppUserModelId`/schemes server-side —
  clones are immune (explicit env); the Primary probes in the watcher use
  the proven constants (`WorkBuddy.WorkBuddyAI`).
- Deep-link OAuth callbacks land on Primary (§6) — sign-in acceptance is a
  developer touchpoint; if a flow breaks, v2 = deeplink forwarder.
- Clone first-launch downloads runtimes (node ~22 MB + python + PortableGit)
  per clone; five clones ≈ several hundred MB + minutes of first-boot time.

## 12. Provenance

- asar mining: `main/workbuddy-paths.js`, `main/workbuddy-product-config.js`,
  `main/app-instance.js`, `main/index.js` (`acquireSingletonLock`,
  `registerProtocolSchemes`), `main/sandbox-artifact-download.js`
  (`resolveWin32AppUserModelId`), `main/connector-harness-marketplace.js`
  (`getStableDeviceId`, `readDeviceIdOverride`, `copiedFromAnotherMachine`,
  `winUuid`), `main/machine-uuid.js`, live product-config cache
  (`dataFolderName=.workbuddy-ai`, `win32AppUserModelId=WorkBuddy.WorkBuddyAI`,
  `deepLinkSchemes=["workbuddy-ai"]`).
- Live probes 2026-12-26: coexistence launch (marker processes, pipes,
  lockfiles), device-id stickiness matrix (both-files vs device-id-only),
  window title/number, watcher stamp read-back (Primary + c1), shortcuts
  install (10/10 verify-after), fleet status (incl. the empty-`CopyExe`
  false-positive catch + lib fix).
