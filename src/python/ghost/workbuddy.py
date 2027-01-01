"""WorkBuddy AI cross-instance CHAT sync core (Primary + clones c1..c5).

Store contract mined 2026-12-30 from the installed WorkBuddy AI 5.13.4
app.asar (`main/node.js`: `LocalConversationsProjection` +
`LocalConversationHistorySource`, `main/workbuddy-paths.js`) and live-probed
on this host (a session row + transcript copied into a closed clone profile
rendered in the clone's sidebar after launch; an external insert into a
RUNNING instance did not refresh its in-memory list - the running-target
gate lives in the PowerShell orchestrator, exactly like the OpenCode /
AutoClaw2 chat tools):

  - The chat index is the `sessions` table in `<config>\\workbuddy.db`
    (SQLite, WAL). One row per chat: id (UUID), cwd, user_id (the account
    that authored it), title/custom_title, status, created_at/updated_at/
    last_activity_at, deleted_at, is_playground, source_mode, model, ...
    The sidebar query (`visibleRows`) is:

        WHERE transport = 'local'
          AND (deleted_at IS NULL OR deleted_at < 0)
          AND (user_id = <current account uid> OR user_id = '')
          AND (space_id IS NULL OR space_id = '-1'
               OR EXISTS (SELECT 1 FROM spaces
                          WHERE spaces.id = sessions.space_id
                            AND spaces.deleted_at < 0
                            AND spaces.status = 'active'))

    so a row copied into another profile is INVISIBLE unless its user_id is
    rewritten to the target's current account uid and its space_id points
    at a live target space (or is NULL). Prewarm rows tagged
    `conversationTags.wbHomeTaskPrewarm` are filtered out of the list too.

  - The transcript lives OUTSIDE the DB: `<config>\\projects\\<key>\\<id>.jsonl`
    where `<key>` is the cwd with `[/\\:]` collapsed to `-`
    (`normalizeWorkspacePathBase`; paths > 255 bytes get a djb2 suffix, and
    the app also accepts a legacy raw-path key candidate). Append-only JSONL
    records: `{"id","timestamp","type","role","content",...}`. Sidecars
    beside it: `<id>.acp-session.json` (`{"acpSessionId":"<id>"}`),
    `<id>.file-rollback.ndjson`, and the `<id>\\tool-results\\` directory.
    The app's own fallback migration merges JSONL files by line union
    sorted on `timestamp` (`mergeJsonlFile`) - this module reuses that rule
    for updates.

  - The target's "current account uid" comes from
    `<config>\\auth\\workbuddy-desktop-ai.info` (`account.uid`), falling
    back to the newest `<config>\\<uid>\\sidebar-list-snapshot.json` shard
    directory (the app keeps rendering the last account's local list even
    after a session expiry), then to the newest local session owner.

Sync model (all-to-all mesh, session id preserved):
  - A session's id IS its identity in every profile. Insert when the target
    lacks the id; converge when a source copy is newer (`updated_at`);
    tombstoned target rows (user deleted the chat there) are respected and
    never resurrected; prewarm / background-automation / cloud sessions and
    rows without a transcript are not exported.
  - New rows get `user_id = target uid`, `space_id = NULL` (the session
    then groups under its local workspace by cwd), `project_id = NULL`,
    `deleted_at = NULL`, `unread = 0`, `pin_order = 0`, automation/buddy
    references cleared, and an in-flight status (working/streaming/...) is
    normalized to `completed` so a copied row never looks stuck.
  - Updates refresh metadata from the newer source but keep the target's
    user_id/space_id/pin_order/unread/deleted_at; transcripts are merged
    with the app's own line-union rule.
  - Every apply backs up the target DB (sqlite3 backup API, WAL-safe) and
    every transcript/sidecar it may rewrite, journals `applying` before the
    DB transaction, then re-reads and compares everything (verify-after).
    Exceptions, verification failures, or a later run discovering an
    interrupted batch restore the DB and files. A terminal batch is recorded
    in `<config>\\.ghost-chat-sync-manifest.json` so `-Revert -ImportId`
    can delete what an import inserted.

Counts and ids are reported; message bodies are never logged or returned.
"""

import hashlib
import json
import os
import re
import shutil
import sqlite3
from datetime import datetime, timezone

from ghost import sqlite_ro_uri

MANIFEST_NAME = ".ghost-chat-sync-manifest.json"

# In-flight states that must never travel verbatim (a copied row would look
# stuck "working" in the target until the app's stale-working healer ran).
_IN_FLIGHT = {"working", "streaming", "planning", "pending",
              "waiting_permission", "waiting_question", "paused"}
_ID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-"
                    r"[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
_UID_RE = re.compile(r"^[0-9a-fA-F-]{8,64}$")

# Metadata columns refreshed from a newer source on update (never identity /
# ownership / local-state columns: user_id, space_id, pin_order, unread,
# deleted_at, project_id, created_at).
_UPDATE_COLUMNS = (
    "title", "custom_title", "status", "updated_at", "last_activity_at",
    "is_playground", "source_mode", "is_background_automation", "mode",
    "model", "expert_id", "expert_locale", "expert_runtime_identity",
    "expert_marketplace", "permission_mode", "use_sandbox_cli",
    "plugin_context_json", "addon_selection", "session_settings",
    "last_user_prompt_expert_selection", "context_window", "thought_level",
    "visibility", "group_id", "group_title", "goal_json",
)

# Columns cleared on INSERT when they reference source-profile-only objects.
_CLEAR_ON_INSERT = (
    "space_id", "project_id", "buddy_snapshot_id", "buddy_binding_json",
    "released_from_automation_id",
)


class Refusal(Exception):
    """A precondition gate refused the run (exit 2, JSON on stdout)."""

    def __init__(self, code, message):
        super().__init__(message)
        self.code = code
        self.message = message

    def as_dict(self):
        return {"refused": self.code, "message": self.message}


# ---------------------------------------------------------------------------
# small helpers

def _now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def _ro_uri(path):
    return sqlite_ro_uri(path)


def _connect_ro(path):
    if not os.path.isfile(path):
        raise Refusal("db-missing", "database not found: {0}".format(path))
    con = sqlite3.connect(_ro_uri(path), uri=True)
    con.row_factory = sqlite3.Row
    return con


def _connect_rw(path):
    if not os.path.isfile(path):
        raise Refusal("db-missing", "database not found: {0}".format(path))
    con = sqlite3.connect(path, timeout=15.0)
    con.row_factory = sqlite3.Row
    con.execute("PRAGMA busy_timeout=15000")
    return con


def _db_path(config_dir):
    return os.path.join(config_dir, "workbuddy.db")


def _table_names(con):
    return {r[0] for r in con.execute(
        "SELECT name FROM sqlite_master WHERE type='table'")}


def _columns(con, table="sessions"):
    return [r[1] for r in con.execute("PRAGMA table_info({0})".format(table))]


def _require_sessions(con, label):
    if "sessions" not in _table_names(con):
        raise Refusal(
            "schema-mismatch",
            "{0}: no `sessions` table - not a WorkBuddy profile db (or the "
            "app schema drifted); refusing before any write".format(label))
    return _columns(con)


def _parse_json(text):
    if not text or not isinstance(text, str):
        return None
    try:
        return json.loads(text)
    except (ValueError, TypeError):
        return None


def _is_prewarm(row):
    """The app hides `wbHomeTaskPrewarm`-tagged rows from the list."""
    settings = _parse_json(row["session_settings"] if "session_settings" in row.keys() else None)
    if not isinstance(settings, dict):
        return False
    tags = settings.get("conversationTags")
    if not isinstance(tags, dict):
        return False
    val = tags.get("wbHomeTaskPrewarm")
    return val not in (None, "", 0, False, "0")


def _normalize_status(status):
    if status is None:
        return "completed"
    return "completed" if str(status).strip().lower() in _IN_FLIGHT else status


def _valid_sid(sid):
    return isinstance(sid, str) and bool(_ID_RE.match(sid))


def _valid_uid(uid):
    return isinstance(uid, str) and bool(_UID_RE.match(uid))


def resolve_uid(config_dir):
    """Resolve the profile's current account uid (what visibleRows compares
    user_id against). Returns (uid_or_None, source)."""
    info = os.path.join(config_dir, "auth", "workbuddy-desktop-ai.info")
    if os.path.isfile(info):
        try:
            with open(info, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            uid = (data.get("account") or {}).get("uid")
            if _valid_uid(uid):
                return uid, "auth-info"
        except (OSError, ValueError, AttributeError):
            pass
    # Session-expired profiles: the app still renders the last account's
    # local list from its per-uid shard + sidebar snapshot.
    best = None
    try:
        names = os.listdir(config_dir)
    except OSError:
        names = []
    for name in names:
        if not _valid_uid(name):
            continue
        snap = os.path.join(config_dir, name, "sidebar-list-snapshot.json")
        if os.path.isfile(snap):
            saved = 0
            try:
                with open(snap, "r", encoding="utf-8") as fh:
                    saved = json.load(fh).get("savedAt") or 0
            except (OSError, ValueError, AttributeError):
                pass
            if best is None or saved > best[1]:
                best = (name, saved)
    if best:
        return best[0], "sidebar-snapshot"
    db = _db_path(config_dir)
    if os.path.isfile(db):
        try:
            con = _connect_ro(db)
            row = con.execute(
                "SELECT user_id FROM sessions WHERE transport='local' "
                "AND (deleted_at IS NULL OR deleted_at < 0) "
                "AND user_id IS NOT NULL AND user_id <> '' "
                "GROUP BY user_id ORDER BY MAX(updated_at) DESC LIMIT 1"
            ).fetchone()
            con.close()
            if row and _valid_uid(row[0]):
                return row[0], "newest-local-session"
        except sqlite3.Error:
            pass
    return None, "none"


# ---------------------------------------------------------------------------
# transcript discovery / hashing / merging

def _project_dirs(config_dir):
    root = os.path.join(config_dir, "projects")
    try:
        names = sorted(os.listdir(root))
    except OSError:
        return []
    return [n for n in names if os.path.isdir(os.path.join(root, n))]


def find_transcript(config_dir, sid):
    """Return (project_key, jsonl_path) for a session id, or (None, None)."""
    if not _valid_sid(sid):
        return None, None
    for key in _project_dirs(config_dir):
        path = os.path.join(config_dir, "projects", key, sid + ".jsonl")
        if os.path.isfile(path):
            return key, path
    return None, None


def _session_entries(config_dir, sid):
    """All sidecar entries belonging to a session inside its project dir."""
    key, jsonl = find_transcript(config_dir, sid)
    if not key:
        return None, []
    pdir = os.path.join(config_dir, "projects", key)
    out = []
    try:
        names = sorted(os.listdir(pdir))
    except OSError:
        names = []
    for name in names:
        if name == sid or name.startswith(sid + "."):
            out.append(name)
    return key, out


def _read_lines(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            return [ln.rstrip("\r\n") for ln in fh if ln.strip()]
    except OSError as exc:
        raise Refusal(
            "file-read-failed",
            "cannot read session file {0}: {1}".format(path, exc)) from exc


def _line_ts(line):
    try:
        val = json.loads(line).get("timestamp")
        if isinstance(val, (int, float)):
            return float(val)
    except (ValueError, TypeError, AttributeError):
        pass
    return 0.0


def union_jsonl_lines(*line_lists):
    """App mergeJsonlFile rule: dedupe by exact line text (first occurrence
    wins, target list first), then stable-sort by parsed `timestamp`."""
    seen = set()
    tagged = []
    order = 0
    for lines in line_lists:
        for line in lines:
            if line in seen:
                continue
            seen.add(line)
            tagged.append((_line_ts(line), order, line))
            order += 1
    tagged.sort(key=lambda item: (item[0], item[1]))
    return [t[2] for t in tagged]


def union_append_lines(*line_lists):
    """Union for non-timestamped ndjson sidecars: target lines first, then
    source-only lines appended in source order."""
    seen = set()
    out = []
    for lines in line_lists:
        for line in lines:
            if line in seen:
                continue
            seen.add(line)
            out.append(line)
    return out


def _lines_hash(lines):
    h = hashlib.sha256()
    for line in sorted(set(lines)):
        h.update(line.encode("utf-8"))
        h.update(b"\n")
    return h.hexdigest()


def _write_lines_atomic(path, lines):
    tmp = path + ".ghost-tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
        if lines:
            fh.write("\n".join(lines) + "\n")
    os.replace(tmp, path)


def _dir_entries(root):
    out = []
    for base, dirs, files in os.walk(root):
        dirs.sort()
        for name in sorted(files):
            full = os.path.join(base, name)
            out.append(os.path.relpath(full, root))
    return out


def _file_hash(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _copy_file_atomic(src, dst):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    tmp = dst + ".ghost-tmp"
    shutil.copy2(src, tmp)
    os.replace(tmp, dst)
    if _file_hash(src) != _file_hash(dst):
        raise OSError("file verify mismatch after copy: {0}".format(dst))


# ---------------------------------------------------------------------------
# inventory

def _row_dict(row):
    return {k: row[k] for k in row.keys()}


def profile_inventory(profile):
    """Read-only inventory of one profile. `profile` = {label, config_dir}."""
    label = profile.get("label") or "?"
    config_dir = profile.get("config_dir") or ""
    db = _db_path(config_dir)
    uid, uid_source = resolve_uid(config_dir) if os.path.isdir(config_dir) else (None, "none")
    out = {
        "label": label,
        "config_dir": config_dir,
        "db": db,
        "exists": os.path.isfile(db),
        "uid": uid,
        "uid_source": uid_source,
        "sessions": [],
        "excluded": {"prewarm": 0, "automation": 0, "no_transcript": 0,
                     "cloud": 0, "deleted": 0},
        "signature": "",
    }
    if not out["exists"]:
        return out
    con = _connect_ro(db)
    try:
        cols = _require_sessions(con, label)
        rows = con.execute(
            "SELECT * FROM sessions ORDER BY updated_at DESC").fetchall()
    finally:
        con.close()
    sig_parts = []
    for row in rows:
        d = _row_dict(row)
        sid = d.get("id")
        deleted = d.get("deleted_at")
        alive = deleted is None or deleted < 0
        if d.get("transport") != "local":
            out["excluded"]["cloud"] += 1
            continue
        if not alive:
            out["excluded"]["deleted"] += 1
            continue
        if _is_prewarm(row):
            out["excluded"]["prewarm"] += 1
            continue
        if d.get("is_background_automation"):
            out["excluded"]["automation"] += 1
            continue
        key, jsonl = find_transcript(config_dir, sid)
        if not key:
            out["excluded"]["no_transcript"] += 1
            continue
        try:
            st = os.stat(jsonl)
            size, mtime_ns = st.st_size, st.st_mtime_ns
        except OSError:
            size, mtime_ns = 0, 0
        entry = {
            "id": sid,
            "title": d.get("custom_title") or d.get("title") or "",
            "cwd": d.get("cwd") or "",
            "status": d.get("status"),
            "created_at": d.get("created_at"),
            "updated_at": d.get("updated_at") or 0,
            "last_activity_at": d.get("last_activity_at"),
            "user_id": d.get("user_id") or "",
            "owner": ("current" if uid and d.get("user_id") == uid
                      else ("other" if d.get("user_id") else "empty")),
            "is_playground": 1 if d.get("is_playground") else 0,
            "project_key": key,
            "transcript_bytes": size,
            "transcript_mtime_ns": mtime_ns,
        }
        out["sessions"].append(entry)
        sig_parts.append("|".join(str(x) for x in (
            sid, entry["updated_at"], entry["status"], entry["title"],
            size, mtime_ns)))
    out["sessions"].sort(key=lambda e: (-(e["updated_at"] or 0), e["id"]))
    out["signature"] = hashlib.sha256(
        "\n".join(sorted(sig_parts)).encode("utf-8")).hexdigest()
    return out


def chat_inventory(payload):
    profile = payload.get("profile") or {}
    inv = profile_inventory(profile)
    inv["ok"] = True
    return inv


def _signature(profiles):
    parts = []
    for p in profiles:
        inv = profile_inventory(p)
        parts.append("{0}:{1}".format(inv["label"], inv["signature"]))
    return hashlib.sha256("\n".join(parts).encode("utf-8")).hexdigest(), parts


def chat_signature(payload):
    profiles = payload.get("profiles") or []
    sig, parts = _signature(profiles)
    return {"ok": True, "signature": sig, "profiles": parts}


# ---------------------------------------------------------------------------
# plan (read-only diff, all-to-all mesh or restricted)

def _session_content_hash(config_dir, sid):
    key, jsonl = find_transcript(config_dir, sid)
    if not key:
        return None
    return _lines_hash(_read_lines(jsonl))


def chat_plan(payload):
    profiles = payload.get("profiles") or []
    if not profiles:
        raise Refusal("no-profiles", "no profiles supplied to plan against")
    by_label = {p.get("label"): p for p in profiles}
    sources = payload.get("sources") or [p.get("label") for p in profiles]
    targets = payload.get("targets") or [p.get("label") for p in profiles]
    wanted = payload.get("session_ids")
    wanted = set(wanted) if wanted else None
    for name in list(sources) + list(targets):
        if name not in by_label:
            raise Refusal("unknown-profile", "unknown profile label: {0}".format(name))

    inventories = {p.get("label"): profile_inventory(p) for p in profiles}
    # Source catalogs: exportable sessions per source profile.
    catalogs = {}
    for name in sources:
        inv = inventories[name]
        catalogs[name] = {s["id"]: s for s in inv["sessions"]}

    plan_targets = []
    for tname in targets:
        tprofile = by_label[tname]
        tinv = inventories[tname]
        entry = {
            "label": tname,
            "config_dir": tprofile.get("config_dir"),
            "running": bool(tprofile.get("running")),
            "uid": tinv["uid"],
            "uid_source": tinv["uid_source"],
            "db_exists": tinv["exists"],
            "blocked": None,
            "actions": [],
            "counts": {"insert": 0, "update": 0, "up_to_date": 0,
                       "tombstone": 0, "diverged_same_time": 0},
        }
        plan_targets.append(entry)
        if not tinv["exists"]:
            entry["blocked"] = "db-missing (profile never started)"
            continue
        if not tinv["uid"]:
            entry["blocked"] = "no-account-uid (sign in once inside this instance)"
            continue

        # Target's existing rows (any state: tombstone detection needs them).
        con = _connect_ro(tinv["db"])
        try:
            _require_sessions(con, tname)
            trows = {r["id"]: _row_dict(r) for r in con.execute(
                "SELECT id, updated_at, deleted_at, user_id FROM sessions")}
        finally:
            con.close()

        # Best source per session id: newest updated_at wins; ties prefer
        # the earlier source in `sources` order.
        best = {}
        for sname in sources:
            if sname == tname:
                continue
            for sid, s in catalogs[sname].items():
                if wanted is not None and sid not in wanted:
                    continue
                cur = best.get(sid)
                if cur is None or (s["updated_at"] or 0) > (cur[1]["updated_at"] or 0):
                    best[sid] = (sname, s)

        actions = []
        for sid, (sname, s) in best.items():
            trow = trows.get(sid)
            if trow is not None:
                deleted = trow.get("deleted_at")
                if deleted is not None and deleted > 0:
                    entry["counts"]["tombstone"] += 1
                    continue
                tupd = trow.get("updated_at") or 0
                supd = s["updated_at"] or 0
                if supd > tupd:
                    actions.append({
                        "session_id": sid,
                        "title": s["title"],
                        "action": "update",
                        "source": sname,
                        "source_updated_at": supd,
                        "target_updated_at": tupd,
                        "bytes": s["transcript_bytes"],
                    })
                elif supd == tupd:
                    sh = _session_content_hash(by_label[sname].get("config_dir") or "", sid)
                    th = _session_content_hash(tinv["config_dir"], sid)
                    if sh is not None and th is not None and sh != th:
                        entry["counts"]["diverged_same_time"] += 1
                    else:
                        entry["counts"]["up_to_date"] += 1
                else:
                    entry["counts"]["up_to_date"] += 1
            else:
                actions.append({
                    "session_id": sid,
                    "title": s["title"],
                    "action": "insert",
                    "source": sname,
                    "source_updated_at": s["updated_at"] or 0,
                    "target_updated_at": None,
                    "bytes": s["transcript_bytes"],
                })
        actions.sort(key=lambda a: (-(a["source_updated_at"] or 0), a["session_id"]))
        entry["actions"] = actions
        entry["counts"]["insert"] = sum(1 for a in actions if a["action"] == "insert")
        entry["counts"]["update"] = sum(1 for a in actions if a["action"] == "update")

    sig, parts = _signature(profiles)
    return {
        "ok": True,
        "generated_at": _now_iso(),
        "signature": sig,
        "profile_signatures": parts,
        "targets": plan_targets,
    }


# ---------------------------------------------------------------------------
# apply (one target, explicit actions)

def _load_manifest(path):
    if os.path.isfile(path):
        try:
            with open(path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            if isinstance(data, dict) and isinstance(data.get("batches"), dict):
                return data
        except (OSError, ValueError) as exc:
            raise Refusal(
                "manifest-invalid",
                "cannot read chat-sync manifest {0}: {1}".format(path, exc)) from exc
        # A present but unusable manifest may hide an 'applying' recovery
        # journal or revert lineage; never replace it with an empty one.
        raise Refusal("manifest-invalid", "invalid chat-sync manifest: {0}".format(path))
    return {"version": 1, "batches": {}}


def _save_manifest(path, data):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    tmp = path + ".ghost-tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(data, fh, ensure_ascii=False, indent=2, sort_keys=True)
    os.replace(tmp, path)


def _backup_db(db, dest):
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    src = sqlite3.connect(_ro_uri(db), uri=True)
    dst = sqlite3.connect(dest)
    try:
        src.backup(dst)
    finally:
        dst.close()
        src.close()


def _backup_file(src, dest_root, rel):
    dest = os.path.join(dest_root, "files", rel)
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    if os.path.isfile(src):
        shutil.copy2(src, dest)
        if _file_hash(src) != _file_hash(dest):
            raise OSError("backup verify mismatch: {0}".format(dest))


def _backup_session_files(config_dir, sid, preferred_key, backup_dir):
    """Snapshot every existing transcript/sidecar for rollback, not just JSONL."""
    existing_key, _jsonl = find_transcript(config_dir, sid)
    keys = []
    for key in (existing_key, preferred_key):
        if key and key not in keys:
            keys.append(key)
    for key in keys:
        pdir = os.path.join(config_dir, "projects", key)
        try:
            names = sorted(os.listdir(pdir))
        except FileNotFoundError:
            continue
        except OSError as exc:
            raise Refusal(
                "file-backup-failed",
                "cannot list session files at {0}: {1}".format(pdir, exc)) from exc
        for name in names:
            if name != sid and not name.startswith(sid + "."):
                continue
            src = os.path.join(pdir, name)
            if os.path.isdir(src):
                for rel in _dir_entries(src):
                    _backup_file(os.path.join(src, rel), backup_dir,
                                 os.path.join(key, name, rel))
            elif os.path.isfile(src):
                _backup_file(src, backup_dir, os.path.join(key, name))
    return keys


def _restore_db(backup, db):
    src = sqlite3.connect(_ro_uri(backup), uri=True)
    dst = _connect_rw(db)
    try:
        src.backup(dst)
    finally:
        dst.close()
        src.close()
    con = _connect_ro(db)
    try:
        verdict = con.execute("PRAGMA quick_check").fetchone()[0]
    finally:
        con.close()
    if verdict != "ok":
        raise sqlite3.DatabaseError("restored DB quick_check failed: {0}".format(verdict))


def _restore_session_files(config_dir, sid, keys, backup_dir):
    for key in keys:
        pdir = os.path.join(config_dir, "projects", key)
        if os.path.isdir(pdir):
            for name in os.listdir(pdir):
                if name == sid or name.startswith(sid + "."):
                    path = os.path.join(pdir, name)
                    if os.path.isdir(path):
                        shutil.rmtree(path)
                    else:
                        os.remove(path)
        backup_project = os.path.join(backup_dir, "files", key)
        if not os.path.isdir(backup_project):
            continue
        for rel in _dir_entries(backup_project):
            top = rel.split(os.sep)[0]
            if top != sid and not top.startswith(sid + "."):
                continue
            src = os.path.join(backup_project, rel)
            dst = os.path.join(pdir, rel)
            _copy_file_atomic(src, dst)
            if _file_hash(src) != _file_hash(dst):
                raise OSError("restored file verify mismatch: {0}".format(dst))


def _rollback_apply(tdb, tconfig, backup_dir, sessions):
    backup_db = os.path.join(backup_dir, "workbuddy.db") if backup_dir else ""
    if not backup_db or not os.path.isfile(backup_db):
        # Never delete current files when there is no complete restore source.
        return ["rollback backup missing: {0}".format(backup_db or "<unset>")]
    problems = []
    try:
        _restore_db(backup_db, tdb)
    except (OSError, sqlite3.Error, Refusal) as exc:
        problems.append("database rollback: {0}".format(exc))
    for session in sessions:
        keys = session.get("file_roots") or [session.get("project_key")]
        try:
            _restore_session_files(tconfig, session["id"], keys, backup_dir)
        except (OSError, Refusal) as exc:
            problems.append("{0} file rollback: {1}".format(session["id"], exc))
    return problems


def _recover_interrupted(manifest_path, tdb, tconfig):
    """Roll back a batch left 'applying' by a process kill before replanning."""
    manifest = _load_manifest(manifest_path)
    changed = False
    failures = []
    for label, batch in manifest["batches"].items():
        if batch.get("status") != "applying":
            continue
        problems = _rollback_apply(
            tdb, tconfig, batch.get("backup") or "", batch.get("sessions") or [])
        batch["status"] = "rollback-failed" if problems else "failed"
        batch["error"] = "interrupted apply recovered before a new run"
        batch["rolled_back"] = not problems
        batch["rollback_problems"] = problems
        failures.extend(problems)
        changed = True
    if changed:
        _save_manifest(manifest_path, manifest)
    if failures:
        raise Refusal("rollback-failed", "; ".join(failures))
    return manifest


def _insert_row(con, src_row, target_cols, target_uid):
    cols = [c for c in target_cols if c in src_row]
    values = {c: src_row[c] for c in cols}
    values["user_id"] = target_uid
    values["deleted_at"] = None
    if "unread" in values:
        values["unread"] = 0
    if "pin_order" in values:
        values["pin_order"] = 0
    for col in _CLEAR_ON_INSERT:
        if col in values:
            values[col] = None
    if "status" in values:
        values["status"] = _normalize_status(values["status"])
    names = [c for c in cols]
    sql = "INSERT INTO sessions ({0}) VALUES ({1})".format(
        ",".join('"{0}"'.format(c) for c in names),
        ",".join("?" for _ in names))
    con.execute(sql, [values[c] for c in names])
    return values


def _update_row(con, src_row, target_cols, target_uid):
    """Update metadata from the newer source; keep ownership/local state."""
    src_cols = set(src_row.keys())
    names = [c for c in _UPDATE_COLUMNS if c in target_cols and c in src_cols]
    values = {c: src_row[c] for c in names}
    if "status" in values:
        values["status"] = _normalize_status(values["status"])
    if not names:
        return values
    sql = "UPDATE sessions SET {0} WHERE id = ?".format(
        ", ".join('"{0}" = ?'.format(c) for c in names))
    con.execute(sql, [values[c] for c in names] + [src_row["id"]])
    return values


def _merge_session_files(src_config, tgt_config, sid, project_key, action):
    """Copy (insert) or merge (update) the transcript + sidecars. Returns
    dict with expected line count + hash for verify-after. The caller has
    already snapshotted every affected target file for backup/rollback."""
    src_dir = os.path.join(src_config, "projects", project_key)
    tgt_dir = os.path.join(tgt_config, "projects", project_key)
    os.makedirs(tgt_dir, exist_ok=True)
    src_jsonl = os.path.join(src_dir, sid + ".jsonl")
    tgt_jsonl = os.path.join(tgt_dir, sid + ".jsonl")
    src_lines = _read_lines(src_jsonl)

    if action == "insert":
        merged = src_lines
        _write_lines_atomic(tgt_jsonl, merged)
        for name in sorted(os.listdir(src_dir)):
            if name == sid + ".jsonl":
                continue
            if name == sid or name.startswith(sid + "."):
                s = os.path.join(src_dir, name)
                t = os.path.join(tgt_dir, name)
                if os.path.isdir(s):
                    for rel in _dir_entries(s):
                        _copy_file_atomic(os.path.join(s, rel), os.path.join(t, rel))
                elif os.path.isfile(s):
                    _copy_file_atomic(s, t)
    else:
        tgt_lines = _read_lines(tgt_jsonl) if os.path.isfile(tgt_jsonl) else []
        merged = union_jsonl_lines(tgt_lines, src_lines)
        _write_lines_atomic(tgt_jsonl, merged)
        for name in sorted(os.listdir(src_dir)):
            if name == sid + ".jsonl" or not (name == sid or name.startswith(sid + ".")):
                continue
            s = os.path.join(src_dir, name)
            t = os.path.join(tgt_dir, name)
            if os.path.isdir(s):
                for rel in _dir_entries(s):
                    sf = os.path.join(s, rel)
                    tf = os.path.join(t, rel)
                    if (not os.path.isfile(tf) or os.path.getsize(tf) != os.path.getsize(sf)
                            or os.path.getmtime(sf) > os.path.getmtime(tf) + 1e-3):
                        _copy_file_atomic(sf, tf)
            elif os.path.isfile(s):
                if name.endswith(".ndjson") and name != sid + ".jsonl":
                    old = _read_lines(t) if os.path.isfile(t) else []
                    _write_lines_atomic(t, union_append_lines(old, _read_lines(s)))
                elif (not os.path.isfile(t) or os.path.getsize(t) != os.path.getsize(s)
                      or os.path.getmtime(s) > os.path.getmtime(t) + 1e-3):
                    _copy_file_atomic(s, t)
    return {"lines": len(merged), "hash": _lines_hash(merged)}


def _remove_session_files(config_dir, sid):
    key, _jsonl = find_transcript(config_dir, sid)
    if not key:
        # still sweep any stray sidecars under every project dir
        for k in _project_dirs(config_dir):
            pdir = os.path.join(config_dir, "projects", k)
            for name in os.listdir(pdir):
                if name == sid or name.startswith(sid + "."):
                    p = os.path.join(pdir, name)
                    if os.path.isdir(p):
                        shutil.rmtree(p)
                    else:
                        os.remove(p)
        return
    pdir = os.path.join(config_dir, "projects", key)
    for name in os.listdir(pdir):
        if name == sid or name.startswith(sid + "."):
            p = os.path.join(pdir, name)
            if os.path.isdir(p):
                shutil.rmtree(p)
            else:
                os.remove(p)


def chat_apply(payload):
    target = payload.get("target") or {}
    sources = payload.get("sources") or []
    actions_in = payload.get("actions") or []
    dry_run = bool(payload.get("dry_run"))
    label = payload.get("label") or datetime.now(timezone.utc).strftime("%Y%m%d_%H%M%S")
    tlabel = target.get("label") or "?"
    tconfig = target.get("config_dir") or ""
    tdb = _db_path(tconfig)
    manifest_path = payload.get("manifest_path") or os.path.join(tconfig, MANIFEST_NAME)
    backup_root = payload.get("backup_root") or os.path.join(tconfig, ".ghost-chat-sync-backups")

    if not os.path.isfile(tdb):
        raise Refusal("db-missing", "target {0}: no workbuddy.db at {1}".format(tlabel, tdb))
    tcon = _connect_ro(tdb)
    try:
        target_cols = _require_sessions(tcon, tlabel)
    finally:
        tcon.close()
    tuid, tuid_source = resolve_uid(tconfig)
    if not tuid:
        raise Refusal("no-account-uid",
                      "target {0}: no account uid (sign in once inside this "
                      "instance) - refusing to write invisible rows".format(tlabel))

    _recover_interrupted(manifest_path, tdb, tconfig)
    src_by_label = {s.get("label"): s for s in sources}

    # ---- plan each requested action against the CURRENT target state ------
    tcon = _connect_ro(tdb)
    try:
        existing = {r["id"]: _row_dict(r) for r in tcon.execute("SELECT * FROM sessions")}
    finally:
        tcon.close()

    work = []
    skipped = []
    for item in actions_in:
        sid = item.get("session_id")
        sname = item.get("source")
        if not _valid_sid(sid):
            raise Refusal("bad-session-id", "invalid session id: {0!r}".format(sid))
        if sname not in src_by_label:
            raise Refusal("unknown-source", "unknown source profile: {0}".format(sname))
        sconfig = src_by_label[sname].get("config_dir") or ""
        if not os.path.isdir(sconfig):
            raise Refusal("source-missing", "source {0}: config dir missing: {1}".format(sname, sconfig))
        scon = _connect_ro(_db_path(sconfig))
        try:
            _require_sessions(scon, sname)
            srow = scon.execute("SELECT * FROM sessions WHERE id = ?", (sid,)).fetchone()
        finally:
            scon.close()
        if srow is None:
            raise Refusal("source-session-missing",
                          "session {0} not found in source {1}".format(sid, sname))
        srow = _row_dict(srow)
        key, jsonl = find_transcript(sconfig, sid)
        if not key:
            raise Refusal("source-transcript-missing",
                          "session {0} has no transcript in source {1}".format(sid, sname))
        # Read-before-write: an unreadable source is not an empty transcript.
        _read_lines(jsonl)
        trow = existing.get(sid)
        if trow is not None:
            deleted = trow.get("deleted_at")
            if deleted is not None and deleted > 0:
                skipped.append({"session_id": sid, "reason": "tombstone"})
                continue
            if (srow.get("updated_at") or 0) <= (trow.get("updated_at") or 0):
                skipped.append({"session_id": sid, "reason": "up-to-date"})
                continue
            action = "update"
        else:
            action = "insert"
        work.append({"session_id": sid, "source": sname, "source_config": sconfig,
                     "row": srow, "project_key": key, "action": action})

    if not work:
        return {"ok": True, "status": "unchanged", "target": tlabel,
                "import_id": label, "inserted": [], "updated": [],
                "skipped": skipped, "backup": None, "verify": None,
                "counts": {"inserted": 0, "updated": 0, "skipped": len(skipped)}}

    if dry_run:
        return {"ok": True, "status": "planned", "target": tlabel,
                "import_id": label,
                "actions": [{"session_id": w["session_id"], "action": w["action"],
                             "source": w["source"], "title": w["row"].get("title")}
                            for w in work],
                "skipped": skipped, "backup": None, "verify": None,
                "counts": {"inserted": sum(1 for w in work if w["action"] == "insert"),
                           "updated": sum(1 for w in work if w["action"] == "update"),
                           "skipped": len(skipped)}}

    # ---- backup + crash-recovery journal ------------------------------------
    backup_dir = os.path.join(backup_root, label)
    n = 1
    while os.path.exists(backup_dir):
        n += 1
        backup_dir = os.path.join(backup_root, "{0}-{1}".format(label, n))
    os.makedirs(backup_dir, exist_ok=True)
    _backup_db(tdb, os.path.join(backup_dir, "workbuddy.db"))
    if os.path.isfile(manifest_path):
        shutil.copy2(manifest_path, os.path.join(backup_dir, os.path.basename(manifest_path)))

    manifest = _load_manifest(manifest_path)
    journal_sessions = []
    for w in work:
        roots = _backup_session_files(
            tconfig, w["session_id"], w["project_key"], backup_dir)
        w["file_roots"] = roots
        journal_sessions.append({
            "id": w["session_id"], "action": w["action"],
            "source": w["source"], "updated_at": w["row"].get("updated_at"),
            "project_key": w["project_key"], "file_roots": roots,
        })
    batch = {
        "created_at": _now_iso(), "status": "applying", "target": tlabel,
        "backup": backup_dir, "sessions": journal_sessions,
    }
    manifest["batches"][label] = batch
    _save_manifest(manifest_path, manifest)

    inserted, updated = [], []
    expected = []
    rows_ok, files_ok, problems = 0, 0, []
    try:
        # ---- DB transaction --------------------------------------------------
        tcon = _connect_rw(tdb)
        try:
            tcon.execute("BEGIN IMMEDIATE")
            tcols = _columns(tcon)
            for w in work:
                sid = w["session_id"]
                if w["action"] == "insert":
                    vals = _insert_row(tcon, w["row"], tcols, tuid)
                    inserted.append(sid)
                else:
                    vals = _update_row(tcon, w["row"], tcols, tuid)
                    updated.append(sid)
                expected.append({
                    "session_id": sid, "action": w["action"],
                    "title": vals.get("title"),
                    "updated_at": vals.get("updated_at"),
                    "status": vals.get("status"),
                    "user_id": tuid if w["action"] == "insert" else None,
                    "space_id_null": w["action"] == "insert",
                })
            tcon.commit()
        except Exception:
            try:
                tcon.rollback()
            except sqlite3.Error:
                pass
            raise
        finally:
            tcon.close()

        # ---- files -----------------------------------------------------------
        for w in work:
            finfo = _merge_session_files(
                w["source_config"], tconfig, w["session_id"],
                w["project_key"], w["action"])
            exp = next(e for e in expected if e["session_id"] == w["session_id"])
            exp["lines"] = finfo["lines"]
            exp["hash"] = finfo["hash"]

        # ---- verify-after ----------------------------------------------------
        vcon = _connect_ro(tdb)
        try:
            for exp in expected:
                sid = exp["session_id"]
                row = vcon.execute("SELECT * FROM sessions WHERE id = ?", (sid,)).fetchone()
                if row is None:
                    problems.append("{0}: row missing after write".format(sid))
                    continue
                d = _row_dict(row)
                bad = []
                if d.get("title") != exp["title"]:
                    bad.append("title")
                if (d.get("updated_at") or 0) != (exp["updated_at"] or 0):
                    bad.append("updated_at")
                if d.get("status") != exp["status"]:
                    bad.append("status")
                if exp["user_id"] is not None and d.get("user_id") != exp["user_id"]:
                    bad.append("user_id")
                if exp["space_id_null"] and d.get("space_id") is not None:
                    bad.append("space_id")
                if bad:
                    problems.append("{0}: column mismatch {1}".format(sid, ",".join(bad)))
                else:
                    rows_ok += 1
                key, jsonl = find_transcript(tconfig, sid)
                if not key:
                    problems.append("{0}: transcript missing after write".format(sid))
                    continue
                lines = _read_lines(jsonl)
                if len(lines) != exp["lines"] or _lines_hash(lines) != exp["hash"]:
                    problems.append("{0}: transcript verify mismatch".format(sid))
                else:
                    files_ok += 1
        finally:
            vcon.close()
        if problems:
            raise RuntimeError("verify-after: " + "; ".join(problems))

        # Terminal success is written only after DB + every file verifies.
        batch["status"] = "ok"
        for session in batch["sessions"]:
            exp = next(e for e in expected if e["session_id"] == session["id"])
            session["updated_at"] = exp["updated_at"]
            session["lines"] = exp["lines"]
            session["hash"] = exp["hash"]
        _save_manifest(manifest_path, manifest)
    except Exception as exc:
        rollback_problems = _rollback_apply(tdb, tconfig, backup_dir, journal_sessions)
        batch["status"] = "rollback-failed" if rollback_problems else "failed"
        batch["error"] = str(exc)
        batch["rolled_back"] = not rollback_problems
        batch["rollback_problems"] = rollback_problems
        try:
            _save_manifest(manifest_path, manifest)
        except OSError as save_exc:
            rollback_problems.append("manifest rollback record: {0}".format(save_exc))
            batch["rolled_back"] = False
        failure_problems = problems or [str(exc)]
        return {
            "ok": False, "status": "failed", "target": tlabel,
            "import_id": label, "inserted": [], "updated": [],
            "attempted": {"inserted": inserted, "updated": updated},
            "skipped": skipped, "backup": backup_dir,
            "rolled_back": not rollback_problems,
            "rollback_problems": rollback_problems,
            "verify": {"rows_checked": len(expected), "rows_ok": rows_ok,
                       "files_checked": len(expected), "files_ok": files_ok,
                       "problems": failure_problems},
            "counts": {"inserted": 0, "updated": 0, "skipped": len(skipped)},
        }

    return {
        "ok": True, "status": "ok", "target": tlabel, "import_id": label,
        "inserted": inserted, "updated": updated, "skipped": skipped,
        "backup": backup_dir, "rolled_back": False,
        "verify": {"rows_checked": len(expected), "rows_ok": rows_ok,
                   "files_checked": len(expected), "files_ok": files_ok,
                   "problems": []},
        "counts": {"inserted": len(inserted), "updated": len(updated),
                   "skipped": len(skipped)},
    }


# ---------------------------------------------------------------------------
# reclaim (adopt another account's rows into the current account)
#
# Why: a profile can hold local sessions authored by a PREVIOUS account
# (visibleRows hides them as "other-account"). The mesh copies those rows
# into every other profile under that profile's uid, but the origin keeps
# hiding its own history - so lists differ. Reclaim is the explicit opt-in
# one-shot that reassigns the origin's own rows to its current account.

def chat_reclaim(payload):
    target = payload.get("target") or {}
    tlabel = target.get("label") or "?"
    tconfig = target.get("config_dir") or ""
    tdb = _db_path(tconfig)
    dry_run = bool(payload.get("dry_run"))
    label = payload.get("label") or datetime.now(timezone.utc).strftime("%Y%m%d_%H%M%S")
    manifest_path = payload.get("manifest_path") or os.path.join(tconfig, MANIFEST_NAME)
    backup_root = payload.get("backup_root") or os.path.join(tconfig, ".ghost-chat-sync-backups")

    if not os.path.isfile(tdb):
        raise Refusal("db-missing", "target {0}: no workbuddy.db".format(tlabel))
    tcon = _connect_ro(tdb)
    try:
        _require_sessions(tcon, tlabel)
        trows = {r["id"]: _row_dict(r) for r in tcon.execute(
            "SELECT id, user_id, updated_at, deleted_at, transport FROM sessions")}
    finally:
        tcon.close()
    tuid, _ = resolve_uid(tconfig)
    if not tuid:
        raise Refusal("no-account-uid",
                      "target {0}: no account uid (sign in once inside this "
                      "instance) - refusing to adopt rows into an unknown owner".format(tlabel))

    candidates = []
    for sid, row in trows.items():
        if row.get("transport") != "local":
            continue
        deleted = row.get("deleted_at")
        if deleted is not None and deleted > 0:
            continue
        if (row.get("user_id") or "") == tuid:
            continue
        candidates.append({"id": sid, "old_user_id": row.get("user_id") or "",
                           "updated_at": row.get("updated_at") or 0})

    if not candidates:
        return {"ok": True, "status": "unchanged", "target": tlabel,
                "reclaimed": [], "backup": None, "counts": {"reclaimed": 0}}
    if dry_run:
        return {"ok": True, "status": "planned", "target": tlabel,
                "reclaimed": [c["id"] for c in candidates],
                "details": candidates, "backup": None,
                "counts": {"reclaimed": len(candidates)}}

    backup_dir = os.path.join(backup_root, label)
    n = 1
    while os.path.exists(backup_dir):
        n += 1
        backup_dir = os.path.join(backup_root, "{0}-{1}".format(label, n))
    os.makedirs(backup_dir, exist_ok=True)
    _backup_db(tdb, os.path.join(backup_dir, "workbuddy.db"))
    if os.path.isfile(manifest_path):
        shutil.copy2(manifest_path, os.path.join(backup_dir, os.path.basename(manifest_path)))

    tcon = _connect_rw(tdb)
    try:
        tcon.execute("BEGIN IMMEDIATE")
        for c in candidates:
            tcon.execute("UPDATE sessions SET user_id = ? WHERE id = ?", (tuid, c["id"]))
        tcon.commit()
    except Exception:
        try:
            tcon.rollback()
        except sqlite3.Error:
            pass
        raise
    finally:
        tcon.close()

    # verify-after: every candidate row must now be owned by the current uid
    vcon = _connect_ro(tdb)
    problems = []
    try:
        for c in candidates:
            row = vcon.execute("SELECT user_id FROM sessions WHERE id = ?", (c["id"],)).fetchone()
            if not row or row[0] != tuid:
                problems.append(c["id"])
    finally:
        vcon.close()
    if problems:
        return {"ok": False, "status": "failed", "target": tlabel,
                "reclaimed": [c["id"] for c in candidates], "backup": backup_dir,
                "verify": {"problems": problems}}

    manifest = _load_manifest(manifest_path)
    manifest["batches"][label] = {
        "created_at": _now_iso(),
        "status": "ok",
        "kind": "reclaim",
        "target": tlabel,
        "backup": backup_dir,
        "new_user_id": tuid,
        "sessions": candidates,
    }
    _save_manifest(manifest_path, manifest)
    return {"ok": True, "status": "ok", "target": tlabel,
            "reclaimed": [c["id"] for c in candidates], "backup": backup_dir,
            "verify": {"problems": []},
            "counts": {"reclaimed": len(candidates)}}


def _reclaim_revert(batch, tdb):
    """Restore a reclaim batch's previous owners (unchanged rows only)."""
    tuid = batch.get("new_user_id")
    tcon = _connect_ro(tdb)
    try:
        rows = {r["id"]: _row_dict(r) for r in tcon.execute(
            "SELECT id, user_id, updated_at FROM sessions")}
    finally:
        tcon.close()
    restored, kept_modified, kept_other = [], [], []
    for s in batch.get("sessions", []):
        sid = s["id"]
        row = rows.get(sid)
        if not row:
            continue
        if (row.get("updated_at") or 0) != (s.get("updated_at") or 0):
            kept_modified.append(sid)
            continue
        if (row.get("user_id") or "") != tuid:
            kept_other.append(sid)
            continue
        restored.append({"id": sid, "old_user_id": s.get("old_user_id") or ""})
    if restored:
        tcon = _connect_rw(tdb)
        try:
            tcon.execute("BEGIN IMMEDIATE")
            for r in restored:
                tcon.execute("UPDATE sessions SET user_id = ? WHERE id = ?",
                             (r["old_user_id"], r["id"]))
            tcon.commit()
        except Exception:
            try:
                tcon.rollback()
            except sqlite3.Error:
                pass
            raise
        finally:
            tcon.close()
    problems = []
    vcon = _connect_ro(tdb)
    try:
        for r in restored:
            row = vcon.execute("SELECT user_id FROM sessions WHERE id = ?", (r["id"],)).fetchone()
            if not row or (row[0] or "") != r["old_user_id"]:
                problems.append(r["id"])
    finally:
        vcon.close()
    return [r["id"] for r in restored], kept_modified, kept_other, problems


# ---------------------------------------------------------------------------
# revert (delete exactly what one import inserted)

def chat_revert(payload):
    target = payload.get("target") or {}
    tlabel = target.get("label") or "?"
    tconfig = target.get("config_dir") or ""
    tdb = _db_path(tconfig)
    manifest_path = payload.get("manifest_path") or os.path.join(tconfig, MANIFEST_NAME)
    backup_root = payload.get("backup_root") or os.path.join(tconfig, ".ghost-chat-sync-backups")
    import_id = payload.get("import_id")
    dry_run = bool(payload.get("dry_run"))
    label = payload.get("label") or datetime.now(timezone.utc).strftime("%Y%m%d_%H%M%S")
    if not import_id:
        raise Refusal("missing-import-id", "-Revert needs an import id")
    if not os.path.isfile(tdb):
        raise Refusal("db-missing", "target {0}: no workbuddy.db".format(tlabel))
    manifest = _load_manifest(manifest_path)
    batch = manifest["batches"].get(import_id)
    if not batch:
        raise Refusal("unknown-import", "import {0} not found in {1}".format(import_id, manifest_path))
    if batch.get("status") == "reverted":
        raise Refusal("already-reverted", "import {0} was already reverted".format(import_id))

    if batch.get("kind") == "reclaim":
        # Ownership-adoption revert: restore the previous owners, not deletes.
        if dry_run:
            return {"ok": True, "status": "planned", "target": tlabel,
                    "import_id": import_id, "kind": "reclaim",
                    "restore_owners": [s["id"] for s in batch.get("sessions", [])],
                    "backup": None}
        backup_dir = os.path.join(backup_root, label)
        n = 1
        while os.path.exists(backup_dir):
            n += 1
            backup_dir = os.path.join(backup_root, "{0}-{1}".format(label, n))
        os.makedirs(backup_dir, exist_ok=True)
        _backup_db(tdb, os.path.join(backup_dir, "workbuddy.db"))
        if os.path.isfile(manifest_path):
            shutil.copy2(manifest_path, os.path.join(backup_dir, os.path.basename(manifest_path)))
        restored, kept_modified, kept_other, problems = _reclaim_revert(batch, tdb)
        if problems:
            return {"ok": False, "status": "failed", "target": tlabel,
                    "import_id": import_id, "kind": "reclaim",
                    "restored": restored, "backup": backup_dir, "problems": problems}
        batch["status"] = "reverted"
        batch["reverted_at"] = _now_iso()
        _save_manifest(manifest_path, manifest)
        return {"ok": True, "status": "ok", "target": tlabel,
                "import_id": import_id, "kind": "reclaim",
                "restored": restored, "kept_modified": kept_modified,
                "kept_other": kept_other, "backup": backup_dir, "problems": []}
    inserted = [s for s in batch.get("sessions", []) if s.get("action") == "insert"]
    kept_updated = [s["id"] for s in batch.get("sessions", []) if s.get("action") != "insert"]

    tcon = _connect_ro(tdb)
    try:
        _require_sessions(tcon, tlabel)
        rows = {r["id"]: _row_dict(r) for r in tcon.execute("SELECT id, updated_at FROM sessions")}
    finally:
        tcon.close()

    to_delete, kept_modified, absent = [], [], []
    for s in inserted:
        sid = s["id"]
        row = rows.get(sid)
        if row is None:
            absent.append(sid)
        elif (row.get("updated_at") or 0) != (s.get("updated_at") or 0):
            kept_modified.append(sid)
        else:
            to_delete.append(sid)

    if dry_run:
        return {"ok": True, "status": "planned", "target": tlabel,
                "import_id": import_id, "delete": to_delete,
                "kept_modified": kept_modified, "kept_updated": kept_updated,
                "absent": absent, "backup": None}

    backup_dir = os.path.join(backup_root, label)
    n = 1
    while os.path.exists(backup_dir):
        n += 1
        backup_dir = os.path.join(backup_root, "{0}-{1}".format(label, n))
    os.makedirs(backup_dir, exist_ok=True)
    _backup_db(tdb, os.path.join(backup_dir, "workbuddy.db"))
    if os.path.isfile(manifest_path):
        shutil.copy2(manifest_path, os.path.join(backup_dir, os.path.basename(manifest_path)))

    # Mark the batch "reverting" BEFORE mutating, so an interrupted run
    # (killed mid-delete) is resumed by the next -Revert instead of being
    # reported as a clean "deleted 0" (a status of "reverting" is accepted
    # above; "reverted" is the only terminal state).
    batch["status"] = "reverting"
    batch["revert_backup"] = backup_dir
    _save_manifest(manifest_path, manifest)

    if to_delete:
        tcon = _connect_rw(tdb)
        try:
            tcon.execute("BEGIN IMMEDIATE")
            for sid in to_delete:
                tcon.execute("DELETE FROM sessions WHERE id = ?", (sid,))
            tcon.commit()
        except Exception:
            try:
                tcon.rollback()
            except sqlite3.Error:
                pass
            raise
        finally:
            tcon.close()
        for sid in to_delete:
            _remove_session_files(tconfig, sid)

    # verify-after
    vcon = _connect_ro(tdb)
    problems = []
    try:
        for sid in to_delete:
            if vcon.execute("SELECT 1 FROM sessions WHERE id = ?", (sid,)).fetchone():
                problems.append("{0}: row still present".format(sid))
    finally:
        vcon.close()
    for sid in to_delete:
        key, _ = find_transcript(tconfig, sid)
        if key:
            problems.append("{0}: transcript still present".format(sid))

    if problems:
        return {"ok": False, "status": "failed", "target": tlabel,
                "import_id": import_id, "deleted": to_delete,
                "kept_modified": kept_modified, "kept_updated": kept_updated,
                "absent": absent, "backup": backup_dir, "problems": problems}

    batch["status"] = "reverted"
    batch["reverted_at"] = _now_iso()
    _save_manifest(manifest_path, manifest)
    return {"ok": True, "status": "ok", "target": tlabel, "import_id": import_id,
            "deleted": to_delete, "kept_modified": kept_modified,
            "kept_updated": kept_updated, "absent": absent,
            "backup": backup_dir, "problems": []}
