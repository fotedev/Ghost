# sync_mcp_registry.ps1 — contract analysis (READ-ONLY, code-derived)

Date: 2026-12-04 · Scope: `tools/sync_mcp_registry.ps1` (783 lines), `tools/mcp/codex_toml.ps1` (179 lines), `tools/zcode_mcp_merge.ps1` (dot-sourced merge core), corroborated against `docs/MCP_CENTRAL_REGISTRY_PLAN.md` and `AGENTS.md`.
Note: the requested destination `.zwork/notes/composio/` is runtime-reserved (write-denied by the workspace guard); this file lives at the nearest available path instead.

**Constraint compliance:** `tools/mcp/master-mcp.local.json` was NEVER opened; nothing under `~\.config\opencode\` was read; `tools/mcp/master-mcp.json` itself was also not opened (every answer below is derivable from code — avoids touching any value). No secret values appear anywhere in this document; key NAMES only. The one value-shaped string quoted (`x-consumer-api-key`) is the header key NAME from the task's own example.

**Evidence tiers used:** [A] primary code (file:line citations) > [B] `docs/MCP_CENTRAL_REGISTRY_PLAN.md` (official intent + live-run corroboration) > [C] OS/.NET semantics (marked, not repo-verifiable). No inference is presented as a finding.

---

## Q1. ${VAR} env-guard resolution

### 1.1 Accepted placeholder forms — [A]
`tools/sync_mcp_registry.ps1:209` — regex `\$\{(?:env:)?([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}`:
`${VAR}`, `${env:VAR}` and `${VAR:-default}` are all accepted (header also states this, `:24`). Capture 1 = var name, capture 2 = the `:-default` fallback.

### 1.2 Which environment scopes are read — [A] + [C]
`tools/sync_mcp_registry.ps1:212`:
```powershell
$envVal = [Environment]::GetEnvironmentVariable($name)
```
Single-arg .NET call → reads the **current process environment ONLY**. There is **no** `EnvironmentVariableTarget.Machine` / `.User` enumeration anywhere in the script (grep = 0 hits). So there is no explicit Process/Machine/User precedence ladder in code — one flat lookup.
[C] OS semantics (not repo-verifiable): a PowerShell process inherits Machine+User variables merged into its process block at start (User overrides Machine); a variable set machine-wide *after* this process started is invisible to the running process. Practical rule: after `setx`, run the sync from a **fresh** console. [B] The plan documents exactly this operational model — the 20 `${VAR}` names were defined User-scope via `setx` on 2026-11-04 before the live run (plan §4.5b update + §10 item 2).

### 1.3 Resolution precedence (env/headers maps) — [A], corroborated [B]
`Merge-SecretMap` (`:224-251`) per key:
1. Concrete env value → wins, written (`:213-219`).
2. Unresolved + the app's local entry already has that key → **local value kept** (`:237-238`: `if ($null -ne $lp) { $val = $lp.Value }`).
3. `${VAR:-default}` used (var unset) + local key exists → **local wins over the mere default** (`:245-247`, comment: "A concrete env var ALWAYS wins; a mere default never overwrites a live local value").
4. Unresolved + no local value → **key OMITTED, loudly** (`:239-241`):
```
[env-guard] WARN: {target}/{server} {env|headers}.{key} unresolved ({names}) and no local value - key OMITTED; fill it once in the app (or set the env var machine-wide).
```
A placeholder or empty value is **never written** (comment `:239` "Never write a placeholder/empty value: OMIT the key and say so loudly."). WARN is non-fatal (yellow, run continues).
[B] plan §3 states the same ladder: env value > local current value > `${VAR:-default}` > omit; plan §4.5a live-verified "zero `${...}` texts in written files".

Edge case: if the registry map exists but **every** key resolves to omission, the merged map is empty → `Merge-SecretMap` returns `$null` → the whole `env`/`headers` property is **removed** from the written entry (`:551-552` for headers, same shape for env at `:537-543`). Local-only keys survive — the result map is seeded from the app's existing map first (`:227-231`).

### 1.4 Unresolved behavior for scalars is DIFFERENT — [A]
`command` / `url` / `args` placeholders are expanded **to an empty string** (not omitted) with a `[scalar] WARN ... expanded to empty` (`:556-562` for command/url, `:563-581` for args / args[i]).

### 1.5 The `master-mcp.local.json` overlay — [A], corroborated [B]
- Default path `tools\mcp\master-mcp.local.json` (`:110`), overridable via `-LocalOverridesPath` (`:90`). Loaded **only if the file exists**; an existing-but-empty file is silently skipped (`:281-287`). Missing file → silent skip (no WARN).
- Applied as a **deep merge over the registry ROOT** before `mcpServers` extraction (`:284-289`), via `Merge-RegistryOverlay` (`:254-268`):
  - both sides PSCustomObject → recurse per property (overlay property wins);
  - base missing key → overlay key **added** (`:266`);
  - any scalar or array on either side → **whole-value replace** by the overlay (`:265,268` — arrays are NOT merged element-wise).
- **Key shape (from code only):** the overlay must mirror the registry's own document shape — root → `mcpServers` → per-server entry objects. Server-level properties (e.g. `command`, `url`, `timeoutMs`) are overridden wholesale; nested objects such as `env`/`headers` deep-merge **per key** (overlay keys add/override, base-only keys survive). It is **not** a separate env-var value map — no special env handling exists; any `${VAR}` strings inside the overlay are expanded later by the same env-guard, because `Build-TargetView` operates on the post-overlay registry.
- Overlay applied → `[registry] overlay applied: <path>` printed (`:286`).
- [B] plan §5: "same format; merged over the base", gitignored. Note (plan §9): device-specific fields like `timeoutMs` and the Windows-path `command` live in the overlay partly because of a repo write-guard, not by design necessity.

### 1.6 Per-app override `apps:` (related scoping key) — [A]
`Build-TargetView` also honors a per-entry `"apps": { "<target>": {...} }` object: the target's override object is deep-merged onto the entry (`:509-515`), then `apps` is stripped (`:516`). A per-app override that introduces `url` on a stdio entry wins — `command`/`args` are dropped (`:517-519`).

---

## Q2. `headers` on an http/streamable-http entry, per target

Generic pipeline (all targets): the registry `headers` object is merged per key through the same env-guard as `env` (`:544-552`) → written values are **resolved literals** (env value, kept local value, or `:-default`); an unresolved-and-absent-locally key is **omitted**, never a `${VAR}` placeholder. If the registry entry has NO `headers` but the app entry does, the app's headers map is preserved verbatim (`:544-548`).

Then `ConvertTo-AppEntry` (`:317-392`) per mode:

| Target | headers land? | What is written | Lines |
|---|---|---|---|
| **zcode** | YES (pass-through) | entry verbatim (incl. `type: http` + `url` + `headers`) into `~\.zcode\cli\config.json` under `mcp.servers.<name>` | `:320`, `:462-463` |
| **claude-code** | YES (pass-through) | verbatim into top-level `mcpServers` of `~\.claude.json` only (projects/app-state untouched) | `:320`, `:466-467`, doc block `:47-51` |
| **windsurf** | YES (untouched) | `type` removed; `url` renamed → `serverUrl`; headers copied as-is into `~\.codeium\windsurf\mcp_config.json` | `:329-338`, `:458-459` |
| **minimax** | YES (untouched) | remote `type` normalized `http`→`streamable-http`; headers as-is into `~\.minimax\mcp\mcp.json` | `:340-353`, `:464-465` |
| **cursor** | YES (untouched) | `type: http` added; headers as-is into `~\.cursor\mcp.json` (only if `~\.cursor` exists) | `:354-358`, `:455-457` |
| **vscode** | YES (untouched) | `type: http` added; headers as-is into `%APPDATA%\Code\User\mcp.json` container `servers` | `:354-358`, `:460-461` |
| **opencode** | YES, **remote branch only** | view rebuilt: `type: remote`, `url`, **`headers` explicitly copied** (`:365-366`), `timeoutMs`→`timeout`, `enabled` (`:367-370`) into `<CloneHome>\config\opencode\opencode.json(c)`. The LOCAL (stdio) branch does **not** copy headers (only `command` array + `environment`, `:372-389`). Clones only — Primary `~\.config\opencode\` deliberately excluded (`:470-471`, doc `:41-44`) | `:360-391` |
| **codex** | **NO** | any `url`-bearing entry is DROPPED before the TOML writer (see Q5); the TOML writer has **no headers sub-table writer** at all (only `env`) | `codex_toml.ps1:124`, `:88-117` |

Degenerate codex edge (noted, not a supported path): an **stdio** entry carrying a stray `headers` key survives `Select-CodexView` (only `type`/`enabled`/`disabled` are stripped, `codex_toml.ps1:152-155`) and would be stringified by `ConvertTo-TomlValue` into a TOML literal like `headers = '@{...}'` (`codex_toml.ps1:82-99` — only `env` is special-cased as a sub-table).

[B] plan §8.3 flags VS Code remote-headers support as undocumented-by-vendor — the script passes them through as-is; whether each app *honors* headers is outside this code-only analysis (see open items).

---

## Q3. CLI invocation contract

### Parameters (`:86-91`) — [A]
- `-Target <cursor,windsurf,vscode,zcode,minimax,claude-code,codex,opencode,all>` — `[string[]]`, default `@('all')`; comma list accepted; case-insensitive (`:751`); `all` expands to every target (`:752`); unknown value → `throw "unknown target ..."` (`:753`) → non-zero exit. Duplicates deduped (`:755`). No `-Only` parameter exists ([B] plan §4.5د).
- `-DryRun` — report-only planner.
- `-RegistryPath` — override registry (default `<repo>\tools\mcp\master-mcp.json`, `:109`).
- `-LocalOverridesPath` — override overlay (default `tools\mcp\master-mcp.local.json`, `:110`).

### Per-target config paths + creation gates (`:452-472`) — [A]
| Target | File | Create if missing |
|---|---|---|
| cursor | `~\.cursor\mcp.json` | only if `~\.cursor` dir exists (`:457`) |
| windsurf | `~\.codeium\windsurf\mcp_config.json` | yes |
| vscode | `%APPDATA%\Code\User\mcp.json` (container `servers`) | yes |
| zcode | `~\.zcode\cli\config.json` (container `mcp.servers`, **Primary only**) | no → SKIP (`:599-604`) |
| minimax | `~\.minimax\mcp\mcp.json` | no → SKIP |
| claude-code | `~\.claude.json` (top-level `mcpServers` surgical merge) | no → SKIP |
| codex | `~\.codex\config.toml` | no → SKIP |
| opencode | glob `%USERPROFILE%\OpenCodeClonesHome\*\config\opencode\opencode.json(c)` — clones only | no (no clone configs → `[OK:opencode] no clone configs found`, `:489-491`) |

Missing-config targets are audited as `skip` ok:true (`:601-603`); an unparseable existing config is `FAILED` with NO write (`:607-614`).

### Elevation — [A]
**Not required and not checked.** `#Requires -Version 5.1` only (`:1`); no `Assert-Administrator`, no `#Requires -RunAsAdministrator` anywhere (grep = 0 hits). All writes are per-user (`USERPROFILE` / `APPDATA` / `LOCALAPPDATA`).

### DryRun — [A]
Per-file plan print `[DRYRUN:{target}] would update N server(s) in <file>` + per-server `add`/`update` + kept app-only list (`:684-693`). Zero writes **by construction**: `Add-AuditLine` returns early (`:185`), the backup block (`:694-700`) and write block (`:702`) sit after the dry-run `return`. [B] plan acceptance: "no file, no backup, no audit line".

### Backup — [A]
Before each real write of an EXISTING file: `<config parent dir>\MCP_Backups\<yyyyMMdd-HHmmss>\<filename>` (`:696-700`). No backup for a first-time file creation (nothing existed to back up). [B] plan §3 same location.

### JSONL audit — [A]
`%LOCALAPPDATA%\mcp-registry-sync\mcp-sync-audit.jsonl` (`:113,115-116`). Each record `{ts, target, file, server, action, ok, note}` (`:184-198`); actions seen: `validate`, `skip`, `parse`, `noop`, `add`, `update`, `write`, `verify`. Paths and server/key NAMES only — never values ([B] plan §3; the code writes only names/paths/exception messages).

### Verify-after & exit codes — [A]
Every real write is re-read and deep-compared against the written tree (`:711-727`); mismatch → `[FAILED] verify-after mismatch` + audit `verify` ok:false + result `failed` (`:721-727`).
- **exit 0** — registry empty / nothing to do (`:763`); all target files ok/noop/skip/dryrun (`:783`).
- **exit 1** — any target file `failed` (parse `:610-614`, write `:703-708`, verify mismatch `:721-727`; summed at `:778-780`).
- Unknown `-Target` → throw → non-zero (effectively 1).
- Registry validation: entry with neither `command` nor `url` → WARN + skipped + audit `validate` ok:false (`:293-299`); both present → url (remote) wins, `command`/`args` dropped (`:300-303`).

---

## Q4. `enabled` and `only` for a NEW entry with no `only` field

### `only` — [A]
`Build-TargetView` `:502-506`: if the entry has `only`, it is lowercased into a list, **stripped from the entry before writing**, and the entry is skipped for any target not in the list (`continue`, `:506`). **No `only` field → no filter: the entry syncs to EVERY target in the run**, subject only to per-target existence gates (cursor needs `~\.cursor`; zcode/minimax/claude-code/codex need their config file to exist; opencode needs a clone config). [B] plan §3 rule 5 documents `only` as the per-app whitelist (MiniMax-internal tools use it).

### `enabled` — [A]
`enabled` is in `$script:LocalStateFields` (`:112`): for an **existing** app entry it is treated as app-local on/off state — captured (`Get-LocalStateMap :633`), stripped before merge (`:634`), restored after (`:658`), so app-local toggles survive syncs. The merge core decides who wins (`tools/zcode_mcp_merge.ps1`, `Invoke-McpMerge`, lines 54-77):
- **Existing server:** the app's LOCAL `enabled` wins; the registry's `enabled` value is dropped (captured, removed from the incoming definition, never re-applied to an existing entry).
- **NEW server (absent from app config):** the registry's `enabled` value **carries onto the new entry** (`:73-75`, "New server: carry the Primary's enabled value (if it had one)").
- Registry entry with **no** `enabled` + new app entry → written without any `enabled` key; the app's own on-add default applies. Nothing fabricates a value.

Per-target shape:
- codex: `presence == enabled` — registry `enabled:false` → entry dropped ENTIRELY (never written, never removed; an existing TOML section for it survives untouched); `enabled:true`/absent → written with `enabled` stripped (`codex_toml.ps1:126-128,140-146,152-155`; call-site comment `:640-643`).
- opencode: `enabled` explicitly copied into the app view for BOTH remote (`:369-370`) and local (`:385-386`) branches.
- cursor/vscode/windsurf/minimax/zcode/claude-code: `enabled` rides the canonical entry as-is for new servers.

[B] corroboration: plan §4.5a live sandbox — "the new `omniroute` inherited `enabled: false` from the registry".

**Summary for the asked case (NEW entry, no `only`):** lands on all targets; registry `enabled` (if present) is written on the new entries (JSON targets; opencode both branches), except codex where `enabled:false` means the entry is never written; absent `enabled` → no such key written; later toggles made in any app UI survive all future syncs.

---

## Q5. Codex remote (url) skip — CONFIRMED — [A]

`Select-CodexView` (`tools/mcp/codex_toml.ps1:122-146`): any view entry possessing `url` → `Skipped` with reason `'remote entry (codex syncs stdio servers only)'` (`:133-138`). The caller prints `    [codex] SKIP '<name>': <reason> - left untouched.` and audits `skip` ok:true (`:644-651`). Call-site comment block (`:636-643`): "remote (url) entries are SKIPPED loudly - left untouched". So an http/streamable-http registry entry — headers or not — **never reaches `~\.codex\config.toml`**; existing TOML sections remain byte-verbatim (the writer strips only the `[mcp_servers.*]` blocks it rewrites and re-appends merged ones, `codex_toml.ps1:159-171`; the rest of the file incl. comments is preserved). [B] plan §5 codex note matches.

---

## Cross-checks, conflicts, open items

- **Doc vs code:** no conflicts found. Plan §3's secret precedence (env > local > default > omit) matches the code exactly (`:212`, `:237-241`, `:245-247`). Plan §5 usage/exit-code claims match `:750-783`.
- **Minor prose drift (no contract impact):** plan §3 says the registry holds 29 servers; `AGENTS.md` (2026-11-07/11-18 updates) says 31. Not re-counted — the registry file was deliberately not opened.
- **Open items (not verifiable from the allowed file set):**
  1. Whether each target app *honors* a `headers` object in its config (vendor-doc/live question; plan §8.3 already flags VS Code as vendor-undocumented). Suggested check: per-app vendor docs + one guarded `-DryRun` diff.
  2. The .NET Process-scope freshness claim (vars set after process start invisible) is OS semantics, not repo-provable. Suggested check: set a test var via `setx`, run the script in the SAME console vs a fresh one with `-DryRun` and compare the env-guard warnings.
  3. Codex behavior for a stray `headers` key on an stdio entry (stringified-blob edge, §Q2) — needs a fixture run of `ConvertTo-CodexTomlSection` to confirm the written shape.

## Suggested next steps (if investing further)
1. Fixture-test the codex stdio+stray-`headers` edge (a small pure test against `ConvertTo-CodexTomlSection` alongside `tests/mcp_registry_sync.Tests.ps1`).
2. Verify windsurf/minimax vendor support for per-request `headers` if any new remote server with headers is planned for those targets.
