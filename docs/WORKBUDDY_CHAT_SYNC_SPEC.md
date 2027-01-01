# WorkBuddy AI cross-instance chat sync — spec & findings

Date: 2026-12-30. Status: **IMPLEMENTED + live-verified on this host**
(closed-profile import rendered in the clone's sidebar after launch; mesh
preview/apply/revert exercised against the real Primary/c1/c2/c3 profiles;
probe artifacts reverted).

Every structural claim below cites the installed app on this host
(`%LOCALAPPDATA%\Programs\WorkBuddyAI\versions\5.13.4\resources\app.asar`,
`main/node.js` `LocalConversationsProjection` /
`LocalConversationHistorySource` + `main/workbuddy-paths.js`) and/or a live
probe — never upstream docs.

## 1. Problem

WorkBuddy AI clones (Primary + c1..c5, `docs/WORKBUDDY_CLONES_SPEC.md`) are
separate profiles **and separate accounts**. Each profile keeps its own chat
store, and the sidebar only shows rows owned by the profile's current account
uid — so a chat created in one instance is invisible in every other instance.
The user wants the same cross-instance chat sync the AutoClaw2 / ZCode suites
already have.

## 2. Store contract (verified)

| Fact | Evidence |
|---|---|
| Chat index = `sessions` rows in `<config>\workbuddy.db` (SQLite, WAL). One row per chat: `id` (UUID), `cwd`, `user_id` (authoring account), `title`/`custom_title`, `status`, `created_at`/`updated_at`/`last_activity_at`, `deleted_at`, `is_playground`, `source_mode`, `model`, `permission_mode`, `space_id`, `session_settings`, … | live DBs (Primary 21 rows / c1 4 / c2 2 / c3 1) |
| Sidebar visibility (`visibleRows` in `main/node.js`): `transport = 'local'` **AND** `(deleted_at IS NULL OR deleted_at < 0)` **AND** `(user_id = <current account uid> OR user_id = '')` **AND** `(space_id IS NULL OR space_id = '-1' OR EXISTS (SELECT 1 FROM spaces WHERE spaces.id = sessions.space_id AND spaces.deleted_at < 0 AND spaces.status = 'active'))`. A row whose `user_id` differs is classified `other-account` and hidden. Rows tagged `session_settings.conversationTags.wbHomeTaskPrewarm` are filtered out of the list (`isUnrevealedHomeTaskPrewarm`). | `main/node.js` `visibleRows` / `describeInvisibleRow` / `applyListParams` |
| Transcripts live **outside** the DB: `<config>\projects\<key>\<session-id>.jsonl`, where `<key>` = cwd with `[/\\:]` collapsed to `-` (`normalizeWorkspacePathBase`; >255-byte paths get a djb2 suffix and the app also probes a legacy raw-path key candidate). Append-only JSONL records `{"id","timestamp","type","role","content",…}`. Sidecars beside it: `<id>.acp-session.json` (`{"acpSessionId":"<id>"}`), `<id>.file-rollback.ndjson`, and the `<id>\tool-results\` directory. | live `projects\*` trees; `resolveHistoryPaths` / `resolveJsonlPath` / `compressWorkspacePathName` |
| The app's own fallback migration merges JSONL files by **line union sorted on `timestamp`** (`mergeJsonlFile`) and merges `workbuddy.db` `sessions` with `INSERT OR IGNORE` + update-if-newer. It does **not** rewrite `user_id`, so it cannot make another profile's rows visible. | `main/main-bootstrap.js` `mergeConfigFile` / `mergeSqliteDb` |
| Current account uid: `auth\workbuddy-desktop-ai.info` → `account.uid`. After a session expiry the file is replaced by `.logged-out`/`.observation.json`, yet the app still renders the last account's local list from `<config>\<uid>\sidebar-list-snapshot.json` — so the sync resolves the uid from auth-info, then the newest snapshot shard dir, then the newest local session owner. | live `auth\` files + `loadAccountSnapshotUidAsync` log lines |
| A **running** instance keeps its chat list in memory. Live probe 2026-12-30: a row inserted into the running Blue clone's DB did not appear in its sidebar snapshot within 60 s; the same row inserted into the closed Yellow clone rendered in the sidebar snapshot right after launch (alongside its own chat). | probe runs `wb_probe_insert*.py` (temp, removed); snapshots `d57f877a…\sidebar-list-snapshot.json` |
| Launch gotcha (2026-12-30): an inherited `ELECTRON_RUN_AS_NODE=1` (agent/CLI shells export it) makes the Electron exe run as plain Node and exit 0 in <1 s — the launcher's verify-after reports "no clone process tree". `launch_workbuddy_clone.ps1` now strips `ELECTRON_RUN_AS_NODE` + `NODE_OPTIONS` around `Start-Process`. | live launch failures + `bad option: --enable-logging=file` stderr; fixed + relaunched |

## 3. Design

**All-to-all session mesh, session id preserved** (AutoClaw2 Track C
discipline adapted to the WorkBuddy store):

- **Exportable session** = `transport='local'`, `deleted_at` NULL or `<0`, not
  `wbHomeTaskPrewarm`, not `is_background_automation`, and a transcript
  `<id>.jsonl` exists. Owner (`user_id`) does not matter on export: older
  accounts' chats stored in a profile are included (they become visible in
  targets under the target uid).
- **Insert** (target lacks the id): copy the `sessions` row with
  `user_id = target uid` (visibility), `space_id = NULL` (no dangling space;
  the session groups under its local workspace by `cwd`), `project_id = NULL`,
  `buddy_snapshot_id`/`buddy_binding_json` = NULL, `released_from_automation_id`
  = NULL, `deleted_at = NULL`, `unread = 0`, `pin_order = 0`, and an in-flight
  `status` (working/streaming/planning/pending/waiting_*/paused) normalized to
  `completed`. Transcript + all `<id>*` sidecars + `<id>\` tree copied.
- **Update** (source `updated_at` newer than target's, target not tombstoned):
  refresh metadata columns from the source (title/custom_title/status/
  updated_at/last_activity_at/model/…), keep the target's `user_id`,
  `space_id`, `pin_order`, `unread`, `deleted_at`, `project_id`, `created_at`;
  transcript = `union_jsonl_lines(target, source)` (the app's own merge rule),
  `.file-rollback.ndjson` = union append, other sidecars + tool-results copied
  when missing or source newer.
- **Tombstones respected**: a target row with `deleted_at > 0` is never
  resurrected or updated (re-checked at apply time).
- **Plan selection**: for each target, the best source per session id is the
  one with the highest `updated_at` (ties: earlier source order); equal
  timestamps with different content are reported as `diverged_same_time`
  and left alone.
- **Idempotent / converging**: re-running yields `unchanged`; continuing a
  synced chat anywhere bumps `updated_at` and the next pass converges every
  other profile.
- **Safety**: target must be closed (running = lockfile held or a
  `WorkBuddyAI*` process carrying the config dir) — skipped + WARN unless
  `-AllowRunning` (the write is WAL-safe + busy_timeout + backed up, but the
  app only shows it after restart). Every apply takes a WAL-safe DB backup
  (`sqlite3` backup API) + backs up transcripts it rewrites, writes the DB in
  ONE transaction, copies/merges files, then re-reads and compares everything
  (verify-after) before reporting `ok`. Manifest
  `<config>\.ghost-chat-sync-manifest.json` records each batch;
  `<config>\.ghost-chat-sync-audit.jsonl` gets one JSON line per apply/revert
  (ids + counts only, never bodies); backups live under
  `<config>\.ghost-chat-sync-backups\<stamp>\`.
- **Revert** (`-Revert -ImportId <id>`): deletes exactly the sessions the
  batch *inserted* whose `updated_at` is unchanged since the import (rows the
  user continued are kept + reported `kept_modified`; updates are never
  un-merged, reported `kept_updated`). The batch is marked `reverting` before
  the delete so an interrupted run is resumed, `reverted` after verify.

## 4. Components

```
src/python/ghost/workbuddy.py        # all SQL + file ops + planning (stdlib only)
src/python/ghost/__main__.py         # + wb-chat-inventory / wb-chat-plan /
                                     #   wb-chat-signature / wb-chat-apply / wb-chat-revert
tools/workbuddy_chat_sync_lib.ps1    # pure helpers: lockfile probe, profile descriptors
tools/sync_workbuddy_chats.ps1       # preview / apply / revert orchestrator + audit
tools/watch_workbuddy_chat_sync.ps1  # resident watcher (signature poll, mutex, autostart)
src/windows/launch_workbuddy_clone.ps1  # step [2c/4] pre-launch pull + Electron env strip
GHOST.bat                            # WorkBuddy [19] preview (gid 157), [20] sync now
                                     #   (gid 158), [21] watcher (gid 159)
tests/python/test_ghost_workbuddy.py # 18 core unit tests
tests/workbuddy_chat_sync.Tests.ps1  # 12 Pester wiring/helper/orchestration tests
```

### Usage

```
tools\sync_workbuddy_chats.ps1                       # read-only preview (mesh)
tools\sync_workbuddy_chats.ps1 -Apply                # sync every closed target
tools\sync_workbuddy_chats.ps1 -Instance c2 -Apply -AllowRunning
tools\sync_workbuddy_chats.ps1 -From Primary -Instance c1 -Apply   # one-way
tools\sync_workbuddy_chats.ps1 -SessionIds <id,...> -Apply
tools\sync_workbuddy_chats.ps1 -Revert -ImportId <id> -Instance c1
tools\watch_workbuddy_chat_sync.ps1 -RunOnce -DryRun
tools\watch_workbuddy_chat_sync.ps1 -InstallAutostart   # Startup shortcut, opt-in
```

- **Preview** prints, per target: account uid (source), running flag, counts
  (insert / update / up-to-date / deleted-here / diverged) and each planned
  action (`+` insert / `~` update, title, source, transcript size).
- **Apply** prints a per-target verdict (`[ok] … verified N row(s)/M file(s);
  backup …`) and exits 1 on any failure/refusal (2 per target from the core).
- **Watcher** polls `wb-chat-signature` every 30 s (cheap: `id|updated_at|
  status|title|size|mtime`), runs the apply pass only when something changed;
  log `%LOCALAPPDATA%\watch-workbuddy-chat-sync\chat-sync.log`; single
  instance via mutex `GhostWorkBuddyChatSyncWatcher`; `-RequireAutostart`
  makes a startup-managed watcher exit when the shortcut is removed.
- **Launcher** step [2c/4] runs `-Target <clone> -Apply -Quiet` before every
  clone launch (the clone is closed at that point), so a launched clone
  already holds every chat the other profiles had. Best-effort, non-fatal.

## 5. Limitations / open items

- **No live push into a running instance.** The app's list is in-memory; a
  synced chat appears after the instance is restarted. The watcher therefore
  converges closed targets as they close, and the launcher pulls before boot.
- **Named-space grouping is not carried over**: imported rows get
  `space_id = NULL` and group under their local workspace (`cwd`). The origin
  profile's own row keeps its space (no update when timestamps are equal).
- **Transcript-only**: `artifact-index`, `changes-*`, `file-history`,
  `blobs`, `session-artifacts.json` and `memory\` are not synced; tool
  results under `<id>\tool-results\` are.
- **Old-account chats travel**: a profile's local sessions from a previous
  account are exported too (they show under the target's account).
- **Large transcripts**: Primary holds ~45 MB of JSONL; a full mesh pass
  copies that per target (backup + copy + verify ≈ a few seconds per target
  on the dev host).
- **Schema drift**: the core refuses when `sessions` is missing; a future app
  version that renames columns degrades to copying the intersection of
  columns (target-only columns keep defaults) — re-probe after app updates
  like the clone suite's version note.
- **Revert is manifest-scoped**: only sessions recorded in the batch's
  manifest can be reverted; modified rows are kept and reported.

## 6. Tests

- `python -m unittest tests.python.test_ghost_workbuddy` — 18 tests: inventory
  filters + uid fallbacks, mesh plan diff, newest-source choice, blocked
  targets, session filter, insert ownership rewrite/space clear/status
  normalization/file copy/backup/manifest, idempotence, update merge +
  local-state preservation, tombstone respect, dry-run writes nothing,
  refusals (no uid / missing source / missing transcript), revert semantics
  (kept_modified, clean delete, already-reverted, unknown import), merge
  helpers, signature change.
- `Invoke-Pester tests\workbuddy_chat_sync.Tests.ps1` — 12 tests: hygiene +
  parse, GHOST.bat/menu.json wiring, launcher hook + env strip, watcher
  mutex/log/autostart, running-target gate strings, lockfile helper, label
  canonicalisation, profile descriptor mapping, fixture orchestration
  (revert without id, blocked db-missing profile, no profiles).

## 7. Live verification log (2026-12-30)

1. Inserted Primary session `afb07f3c…` (row with `user_id` rewritten to c2's
   uid, `space_id` NULL + transcript/sidecars/tool-results) into the closed
   Yellow clone (c2) → launched → c2's `sidebar-list-snapshot.json` listed
   `Fix autoclaw user login error` next to its own chat. (The app logged c2
   out on that launch: `session_expired`, natural from 2026-12-27 — the list
   still rendered from the cached uid shard.)
2. Inserted c1's `7b9de439…` and c2's `e21afd37…` into the *running* Blue
   clone (c1) → snapshot unchanged for 60 s → running targets are gated.
3. `tools\sync_workbuddy_chats.ps1` preview on the real profiles: Primary
   3 to insert (from c1/c2), c1 16, c2 17, c3 18; running flags detected for
   Primary + c1 via lockfile/process markers.
4. `-Instance c3 -Apply`: 18 inserted, 18 rows + 18 files verified, backup +
   manifest + audit written; independent SQLite check: 19 rows all owned by
   c3's uid, `space_id` NULL, alive; 18 JSONL files. Preview afterwards: 0 to
   insert, 17 up-to-date, 1 diverged-same-time (pre-existing c3 row).
5. `-Revert -ImportId … -Instance c3`: rows/files removed, manifest batch
   `reverted`; c3 restored to its original single session; test artifacts
   cleaned.
6. Probe inserts in c1/c2 were reverted manually (rows + files); backups of
   c1/c2/c3 DBs kept under `%TEMP%\wb-chat-sync-probe\` and
   `.ghost-chat-sync-backups\` (c3 cleaned).

### §7.1 Incident follow-up (2026-12-30 04:15, user report)

"Closed all instances (also from the tray) - chats did not sync; taskbar
buttons still merged." Three causes, all fixed the same hour:

1. **The chat-sync watcher was not running.** The session-started watcher
   died with its session and the Startup shortcut only fires at sign-in, so
   closing the instances triggered nothing. The watcher is now (re)launchable
   through its Startup shortcut at any time (`explorer.exe <lnk>` survives
   the launcher) and `-AllowRunning` exists for immediate pushes.
2. **The launcher's pre-launch pull was dead since it shipped**: step [2c/4]
   passed `-Target <cN>` but the sync tool's `-Target` only accepts `All` →
   parameter-binding failure hidden by the hook's catch. Every clone launch
   (e.g. c1 relaunch at 04:24) skipped the pull. Fixed to `-Instance <cN>`.
3. **Taskbar merging**: the resident taskbar watcher (started 01:04) still
   ran the pre-`'exe copy'` code in memory — the on-disk fix from the dock
   icons session never took effect. Watcher restarted via its Startup
   shortcut; within one pass it stamped the relaunched c1
   (`WorkBuddy.WorkBuddyAI.c1`) and Primary. Additionally the classifier
   gained the Primary-title guard (Primary from a colored exe copy was being
   stamped as that clone) — see `suite_status_lib.ps1` `PrimaryTitle`.

### §7.2 Ownership follow-up (2026-12-30 05:26, user screenshot)

Left (c1) showed the full mesh; right (Primary) still showed only ~5 chats.
Cause: **not a sync failure** — Primary's own 14 older sessions are owned by
its PREVIOUS account (`78c5b905`), while it is signed in as `936ff44e`.
`visibleRows` hides other-account rows, and the mesh deliberately never
re-owns a profile's own rows. New explicit mode
`tools\sync_workbuddy_chats.ps1 -ReclaimOwners` (+ `wb-chat-reclaim` core
verb, backup + verify-after + `kind: 'reclaim'` manifest batch, revertable
via `-Revert -ImportId <reclaim-id>`) adopts those rows into the current
account. Run 05:32: Primary adopted 14 rows (backup kept); c1/c2/c3 had
nothing to reclaim. All profiles now hold 19-20 active sessions, each owned
by its own current account; Primary's list matches after an app restart.
Tests: `tests/python/test_ghost_workbuddy.py` (21 incl. reclaim/revert),
`tests/workbuddy_chat_sync.Tests.ps1`.

End state after the fixes: `-Apply -AllowRunning` inserted 3 chats into
Primary and 17 into c1 while both were running (verified rows+files); the
fresh taskbar watcher stamped both windows; both watchers run from the fixed
scripts and survive the session (explorer-owned).
