"""Tests for the WorkBuddy chat-sync core verbs (ghost/workbuddy.py).

Fixture profiles mirror the LIVE store contract mined 2026-12-30 from the
installed WorkBuddy AI 5.13.4 app.asar + a live probe: chat index rows in
`workbuddy.db` `sessions`, transcripts under
`projects/<cwd-key>/<session-id>.jsonl` plus `.acp-session.json`,
`.file-rollback.ndjson` and `<session-id>/tool-results/`, and the
`auth/workbuddy-desktop-ai.info` account uid the sidebar's visibility
filter compares `user_id` against.
"""

import json
import os
import shutil
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..",
                                "src", "python"))

from ghost import workbuddy  # noqa: E402
from ghost.workbuddy import Refusal  # noqa: E402

SCHEMA = """
CREATE TABLE sessions (
    id TEXT PRIMARY KEY,
    cwd TEXT NOT NULL,
    user_id TEXT NOT NULL,
    title TEXT,
    custom_title TEXT,
    status TEXT NOT NULL DEFAULT 'Pending',
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    last_activity_at INTEGER,
    deleted_at INTEGER,
    is_playground INTEGER NOT NULL DEFAULT 0,
    source_mode TEXT,
    is_background_automation INTEGER,
    mode TEXT,
    model TEXT,
    expert_id TEXT,
    expert_locale TEXT,
    expert_runtime_identity TEXT,
    expert_marketplace TEXT,
    permission_mode TEXT,
    use_sandbox_cli INTEGER,
    project_id TEXT,
    plugin_context_json TEXT,
    addon_selection TEXT,
    session_settings TEXT,
    last_user_prompt_expert_selection TEXT,
    context_window INTEGER,
    buddy_snapshot_id TEXT,
    buddy_binding_json TEXT,
    thought_level TEXT,
    transport TEXT NOT NULL DEFAULT 'local',
    conversation_origin TEXT,
    visibility TEXT,
    group_id TEXT,
    group_title TEXT,
    agent_dirty INTEGER,
    agent_dirty_at INTEGER,
    agent_last_synced INTEGER,
    verified_at INTEGER,
    unread INTEGER NOT NULL DEFAULT 0,
    space_id TEXT,
    released_from_automation_id TEXT,
    goal_json TEXT,
    pin_order INTEGER NOT NULL DEFAULT 0,
    artifact_storage TEXT
);
CREATE TABLE spaces (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    name TEXT NOT NULL,
    primary_folder_path TEXT,
    create_folder_path TEXT,
    pinned INTEGER NOT NULL DEFAULT 0,
    sort_order INTEGER,
    status TEXT NOT NULL DEFAULT 'active',
    transport TEXT NOT NULL DEFAULT 'local',
    conversation_origin TEXT,
    deleted_at INTEGER NOT NULL DEFAULT -1,
    created_at INTEGER,
    updated_at INTEGER,
    source_kind TEXT,
    last_activity_at INTEGER,
    primary_library_node_id TEXT
);
"""

SID_A = "11111111-1111-4111-8111-111111111111"
SID_B = "22222222-2222-4222-8222-222222222222"
SID_C = "33333333-3333-4333-8333-333333333333"
UID_PRIMARY = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
UID_C1 = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
UID_C2 = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
KEY = "C-programming-github-unban-machine-id"


def _jline(ts, text, mid="m"):
    return json.dumps({"id": "{0}-{1}".format(mid, ts), "timestamp": ts,
                       "type": "message", "role": "user",
                       "content": [{"type": "input_text", "text": text}]},
                      separators=(",", ":"))


class Fixture(object):
    def __init__(self, root):
        self.root = root

    def profile(self, label, uid, snapshot=False):
        cdir = os.path.join(self.root, label)
        os.makedirs(os.path.join(cdir, "auth"), exist_ok=True)
        os.makedirs(os.path.join(cdir, "projects"), exist_ok=True)
        if uid:
            with open(os.path.join(cdir, "auth", "workbuddy-desktop-ai.info"),
                      "w", encoding="utf-8") as fh:
                json.dump({"account": {"uid": uid}}, fh)
        if snapshot and uid:
            os.makedirs(os.path.join(cdir, uid), exist_ok=True)
            with open(os.path.join(cdir, uid, "sidebar-list-snapshot.json"),
                      "w", encoding="utf-8") as fh:
                json.dump({"version": 3, "savedAt": 1000, "items": []}, fh)
        con = sqlite3.connect(os.path.join(cdir, "workbuddy.db"))
        con.executescript(SCHEMA)
        con.commit()
        con.close()
        return cdir

    def session(self, cdir, sid, *, title="Chat", uid=UID_PRIMARY, cwd="C:/repo",
                status="completed", updated_at=1000, created_at=900,
                deleted_at=None, transport="local", is_playground=0,
                space_id=None, unread=0, pin_order=0, session_settings=None,
                is_background_automation=None, project_id=None,
                buddy_snapshot_id=None):
        con = sqlite3.connect(os.path.join(cdir, "workbuddy.db"))
        con.execute(
            "INSERT OR REPLACE INTO sessions (id, cwd, user_id, title, status, "
            "created_at, updated_at, last_activity_at, deleted_at, is_playground, "
            "source_mode, mode, model, transport, unread, space_id, pin_order, "
            "session_settings, is_background_automation, project_id, "
            "buddy_snapshot_id) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (sid, cwd, uid, title, status, created_at, updated_at,
             updated_at, deleted_at, is_playground, "craft", "craft",
             "test-model", transport, unread, space_id, pin_order,
             session_settings, is_background_automation, project_id,
             buddy_snapshot_id))
        con.commit()
        con.close()

    def transcript(self, cdir, sid, lines, key=KEY, sidecars=True):
        pdir = os.path.join(cdir, "projects", key)
        os.makedirs(pdir, exist_ok=True)
        with open(os.path.join(pdir, sid + ".jsonl"), "w", encoding="utf-8",
                  newline="\n") as fh:
            fh.write("\n".join(lines) + "\n")
        if sidecars:
            with open(os.path.join(pdir, sid + ".acp-session.json"), "w",
                      encoding="utf-8") as fh:
                fh.write(json.dumps({"acpSessionId": sid}))
            with open(os.path.join(pdir, sid + ".file-rollback.ndjson"), "w",
                      encoding="utf-8", newline="\n") as fh:
                fh.write(json.dumps({"v": 1, "requestId": "r1", "commitSeq": 0}) + "\n")
            tr = os.path.join(pdir, sid, "tool-results")
            os.makedirs(tr, exist_ok=True)
            with open(os.path.join(tr, "out.txt"), "w", encoding="utf-8") as fh:
                fh.write("tool output")

    def rows(self, cdir):
        con = sqlite3.connect(os.path.join(cdir, "workbuddy.db"))
        con.row_factory = sqlite3.Row
        out = {r["id"]: dict(r) for r in con.execute("SELECT * FROM sessions")}
        con.close()
        return out

    def text(self, cdir, sid, key=KEY):
        with open(os.path.join(cdir, "projects", key, sid + ".jsonl"),
                  "r", encoding="utf-8") as fh:
            return fh.read()


class WorkBuddyCoreTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="wb-core-test-")
        self.fx = Fixture(self.tmp)
        self.p = self.fx.profile("primary", UID_PRIMARY)
        self.c1 = self.fx.profile("c1", UID_C1)
        self.c2 = self.fx.profile("c2", UID_C2)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def profiles(self):
        return [
            {"label": "Primary", "config_dir": self.p, "running": False},
            {"label": "c1", "config_dir": self.c1, "running": False},
            {"label": "c2", "config_dir": self.c2, "running": False},
        ]

    # ---- inventory -----------------------------------------------------
    def test_inventory_filters_and_uid(self):
        self.fx.session(self.p, SID_A, title="Real chat", updated_at=2000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "hello")])
        self.fx.session(self.p, SID_B, title="Deleted", updated_at=1900,
                        deleted_at=1950)
        self.fx.session(self.p, "44444444-4444-4444-8444-444444444444",
                        title="Prewarm", updated_at=1800,
                        session_settings=json.dumps(
                            {"conversationTags": {"wbHomeTaskPrewarm": "1"}}))
        self.fx.session(self.p, "55555555-5555-4555-8555-555555555555",
                        title="Auto", updated_at=1700,
                        is_background_automation=1)
        self.fx.session(self.p, "66666666-6666-4666-8666-666666666666",
                        title="Cloud", updated_at=1600, transport="cloud")
        self.fx.session(self.p, "77777777-7777-4777-8777-777777777777",
                        title="No transcript", updated_at=1500)
        inv = workbuddy.chat_inventory(
            {"profile": {"label": "Primary", "config_dir": self.p}})
        self.assertTrue(inv["ok"])
        self.assertEqual(inv["uid"], UID_PRIMARY)
        self.assertEqual(inv["uid_source"], "auth-info")
        self.assertEqual([s["id"] for s in inv["sessions"]], [SID_A])
        self.assertEqual(inv["sessions"][0]["project_key"], KEY)
        self.assertEqual(inv["excluded"]["deleted"], 1)
        self.assertEqual(inv["excluded"]["prewarm"], 1)
        self.assertEqual(inv["excluded"]["automation"], 1)
        self.assertEqual(inv["excluded"]["cloud"], 1)
        self.assertEqual(inv["excluded"]["no_transcript"], 1)

    def test_uid_fallbacks(self):
        cdir = self.fx.profile("nosnap", None)
        self.assertEqual(workbuddy.resolve_uid(cdir), (None, "none"))
        self.fx.session(cdir, SID_A, uid=UID_C1, updated_at=100)
        self.assertEqual(workbuddy.resolve_uid(cdir), (UID_C1, "newest-local-session"))
        os.remove(os.path.join(cdir, "auth", "workbuddy-desktop-ai.info")) if os.path.exists(
            os.path.join(cdir, "auth", "workbuddy-desktop-ai.info")) else None
        snapdir = os.path.join(cdir, UID_C2)
        os.makedirs(snapdir)
        with open(os.path.join(snapdir, "sidebar-list-snapshot.json"), "w",
                  encoding="utf-8") as fh:
            json.dump({"version": 3, "savedAt": 5, "items": []}, fh)
        self.assertEqual(workbuddy.resolve_uid(cdir), (UID_C2, "sidebar-snapshot"))

    def test_inventory_includes_other_account_sessions(self):
        self.fx.session(self.p, SID_A, uid="99999999-9999-4999-8999-999999999999",
                        updated_at=1000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "old account chat")])
        inv = workbuddy.chat_inventory(
            {"profile": {"label": "Primary", "config_dir": self.p}})
        self.assertEqual(len(inv["sessions"]), 1)
        self.assertEqual(inv["sessions"][0]["owner"], "other")

    # ---- plan ------------------------------------------------------------
    def test_plan_mesh_diff(self):
        self.fx.session(self.p, SID_A, title="From primary", updated_at=2000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        self.fx.session(self.c1, SID_B, title="From c1", updated_at=2500)
        self.fx.transcript(self.c1, SID_B, [_jline(2, "b")])
        # c1 already has a stale copy of SID_A -> update; c2 has a tombstone
        self.fx.session(self.c1, SID_A, title="Old copy", updated_at=1000)
        self.fx.transcript(self.c1, SID_A, [_jline(1, "a")])
        self.fx.session(self.c2, SID_B, title="Deleted here", updated_at=2400,
                        deleted_at=2600)
        self.fx.transcript(self.c2, SID_B, [_jline(2, "b")])

        plan = workbuddy.chat_plan({"profiles": self.profiles()})
        by = {t["label"]: t for t in plan["targets"]}
        c1 = {a["session_id"]: a for a in by["c1"]["actions"]}
        # c1 already owns SID_B natively (it is a source, not an action)
        self.assertNotIn(SID_B, c1)
        self.assertEqual(c1[SID_A]["action"], "update")
        self.assertEqual(c1[SID_A]["source"], "Primary")
        # Primary gets SID_B from c1
        p_actions = {a["session_id"]: a for a in by["Primary"]["actions"]}
        self.assertEqual(p_actions[SID_B]["action"], "insert")
        self.assertEqual(p_actions[SID_B]["source"], "c1")
        # c2 has a tombstone for SID_B -> skipped, gets SID_A instead
        c2 = {a["session_id"]: a for a in by["c2"]["actions"]}
        self.assertNotIn(SID_B, c2)
        self.assertEqual(c2[SID_A]["action"], "insert")
        self.assertEqual(by["c2"]["counts"]["tombstone"], 1)

    def test_plan_chooses_newest_source(self):
        self.fx.session(self.p, SID_A, title="p", updated_at=1000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "p")])
        self.fx.session(self.c1, SID_A, title="c1 newer", updated_at=3000)
        self.fx.transcript(self.c1, SID_A, [_jline(1, "p"), _jline(2, "c1")])
        plan = workbuddy.chat_plan({"profiles": self.profiles(),
                                    "targets": ["c2"]})
        actions = {a["session_id"]: a for a in plan["targets"][0]["actions"]}
        self.assertEqual(actions[SID_A]["source"], "c1")

    def test_plan_blocked_targets(self):
        self.fx.session(self.p, SID_A, updated_at=1000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        nouser = self.fx.profile("nouser", None)
        missing = os.path.join(self.tmp, "never-started")
        profs = self.profiles() + [
            {"label": "c4", "config_dir": nouser, "running": False},
            {"label": "c5", "config_dir": missing, "running": False},
        ]
        plan = workbuddy.chat_plan({"profiles": profs,
                                    "targets": ["c4", "c5"]})
        by = {t["label"]: t for t in plan["targets"]}
        self.assertIn("no-account-uid", by["c4"]["blocked"])
        self.assertIn("db-missing", by["c5"]["blocked"])
        self.assertEqual(by["c4"]["actions"], [])

    def test_plan_session_filter(self):
        self.fx.session(self.p, SID_A, updated_at=1000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        self.fx.session(self.p, SID_B, updated_at=1100)
        self.fx.transcript(self.p, SID_B, [_jline(1, "b")])
        plan = workbuddy.chat_plan({"profiles": self.profiles(),
                                    "targets": ["c1"],
                                    "session_ids": [SID_B]})
        self.assertEqual([a["session_id"] for a in plan["targets"][0]["actions"]],
                         [SID_B])

    # ---- apply -----------------------------------------------------------
    def _apply(self, target_label, target_dir, actions, label="batch1",
               dry_run=False, manifest=None):
        return workbuddy.chat_apply({
            "target": {"label": target_label, "config_dir": target_dir},
            "sources": self.profiles(),
            "actions": actions,
            "dry_run": dry_run,
            "manifest_path": manifest or os.path.join(target_dir, ".ghost-chat-sync-manifest.json"),
            "backup_root": os.path.join(target_dir, ".ghost-chat-sync-backups"),
            "label": label,
        })

    def test_apply_insert_rewrites_ownership_and_copies_files(self):
        self.fx.session(self.p, SID_A, title="Primary chat", uid=UID_PRIMARY,
                        updated_at=5000, status="working", unread=1,
                        pin_order=3, space_id="space-1", project_id="proj-1",
                        buddy_snapshot_id="snap-1")
        self.fx.transcript(self.p, SID_A, [_jline(1, "hello"), _jline(2, "world")])

        res = self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}])
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["status"], "ok")
        self.assertEqual(res["inserted"], [SID_A])
        self.assertEqual(res["verify"]["rows_ok"], 1)
        self.assertEqual(res["verify"]["files_ok"], 1)
        self.assertTrue(os.path.isfile(os.path.join(res["backup"], "workbuddy.db")))

        row = self.fx.rows(self.c1)[SID_A]
        self.assertEqual(row["user_id"], UID_C1)          # rewritten -> visible
        self.assertIsNone(row["space_id"])                # no dangling space
        self.assertIsNone(row["project_id"])
        self.assertIsNone(row["buddy_snapshot_id"])
        self.assertEqual(row["status"], "completed")      # in-flight normalized
        self.assertEqual(row["unread"], 0)
        self.assertEqual(row["pin_order"], 0)
        self.assertEqual(row["title"], "Primary chat")
        self.assertEqual(row["updated_at"], 5000)

        tdir = os.path.join(self.c1, "projects", KEY)
        self.assertTrue(os.path.isfile(os.path.join(tdir, SID_A + ".jsonl")))
        self.assertTrue(os.path.isfile(os.path.join(tdir, SID_A + ".acp-session.json")))
        self.assertTrue(os.path.isfile(os.path.join(tdir, SID_A + ".file-rollback.ndjson")))
        self.assertTrue(os.path.isfile(os.path.join(tdir, SID_A, "tool-results", "out.txt")))
        self.assertEqual(self.fx.text(self.c1, SID_A).count("\n"), 2)

        manifest = json.load(open(os.path.join(
            self.c1, ".ghost-chat-sync-manifest.json"), encoding="utf-8"))
        self.assertEqual(manifest["batches"]["batch1"]["status"], "ok")
        self.assertEqual(manifest["batches"]["batch1"]["sessions"][0]["id"], SID_A)

    def test_apply_is_idempotent(self):
        self.fx.session(self.p, SID_A, updated_at=5000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}], label="b1")
        again = self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}], label="b2")
        self.assertTrue(again["ok"])
        self.assertEqual(again["status"], "unchanged")
        self.assertEqual(again["skipped"][0]["reason"], "up-to-date")
        self.assertEqual(again["counts"]["inserted"], 0)

    def test_apply_update_merges_transcript_and_keeps_local_state(self):
        self.fx.session(self.p, SID_A, title="v1", updated_at=1000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "first"), _jline(3, "third")])
        self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}], label="b1")
        # local state on the target that must survive the update
        con = sqlite3.connect(os.path.join(self.c1, "workbuddy.db"))
        con.execute("UPDATE sessions SET pin_order=7, unread=1, space_id='local-space' WHERE id=?", (SID_A,))
        con.commit()
        con.close()

        # source continues the chat (newer line + newer metadata)
        self.fx.session(self.p, SID_A, title="v2", updated_at=2000, status="completed")
        self.fx.transcript(self.p, SID_A, [_jline(1, "first"), _jline(2, "second"),
                                          _jline(3, "third"), _jline(4, "fourth")])
        res = self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}], label="b2")
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["updated"], [SID_A])
        row = self.fx.rows(self.c1)[SID_A]
        self.assertEqual(row["title"], "v2")
        self.assertEqual(row["updated_at"], 2000)
        self.assertEqual(row["user_id"], UID_C1)          # ownership kept
        self.assertEqual(row["pin_order"], 7)             # local state kept
        self.assertEqual(row["unread"], 1)
        self.assertEqual(row["space_id"], "local-space")
        lines = self.fx.text(self.c1, SID_A).strip().split("\n")
        self.assertEqual(len(lines), 4)
        self.assertEqual([json.loads(l)["timestamp"] for l in lines], [1, 2, 3, 4])
        # the pre-update transcript was backed up
        bak = os.path.join(res["backup"], "files", KEY, SID_A + ".jsonl")
        self.assertTrue(os.path.isfile(bak))
        with open(bak, encoding="utf-8") as fh:
            self.assertEqual(len(fh.read().strip().split("\n")), 2)

    def test_apply_respects_tombstone_at_apply_time(self):
        self.fx.session(self.p, SID_A, updated_at=5000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        self.fx.session(self.c1, SID_A, title="deleted in c1", updated_at=100,
                        deleted_at=9999)
        res = self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}])
        self.assertEqual(res["status"], "unchanged")
        self.assertEqual(res["skipped"][0]["reason"], "tombstone")
        self.assertEqual(self.fx.rows(self.c1)[SID_A]["title"], "deleted in c1")

    def test_apply_dry_run_writes_nothing(self):
        self.fx.session(self.p, SID_A, updated_at=5000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        res = self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}],
                          dry_run=True)
        self.assertEqual(res["status"], "planned")
        self.assertNotIn(SID_A, self.fx.rows(self.c1))
        self.assertFalse(os.path.exists(os.path.join(self.c1, "projects", KEY)))
        self.assertFalse(os.path.exists(os.path.join(self.c1, ".ghost-chat-sync-backups")))

    def test_apply_unreadable_source_refuses_instead_of_writing_empty_chat(self):
        self.fx.session(self.p, SID_A, updated_at=5000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a"), _jline(2, "b")])
        src_jsonl = os.path.join(self.p, "projects", KEY, SID_A + ".jsonl")
        real_open = open

        def failing_open(file, *args, **kwargs):
            mode = args[0] if args else kwargs.get("mode", "r")
            if os.path.abspath(os.fspath(file)) == os.path.abspath(src_jsonl) and "r" in mode:
                raise OSError("injected transcript read failure")
            return real_open(file, *args, **kwargs)

        with mock.patch("builtins.open", new=failing_open):
            with self.assertRaises(Refusal) as ctx:
                self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}])
        self.assertEqual(ctx.exception.code, "file-read-failed")
        self.assertNotIn(SID_A, self.fx.rows(self.c1))
        self.assertFalse(os.path.exists(os.path.join(self.c1, "projects", KEY)))

    def test_apply_copy_failure_rolls_back_and_retry_succeeds(self):
        self.fx.session(self.p, SID_A, updated_at=5000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a"), _jline(2, "b")])
        real_copy = workbuddy._copy_file_atomic

        def failing_copy(src, dst):
            if dst.endswith(".acp-session.json"):
                raise OSError("injected sidecar copy failure")
            return real_copy(src, dst)

        with mock.patch.object(workbuddy, "_copy_file_atomic", new=failing_copy):
            failed = self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}],
                                 label="copy-failure")
        self.assertFalse(failed["ok"])
        self.assertTrue(failed["rolled_back"], failed)
        self.assertNotIn(SID_A, self.fx.rows(self.c1))
        self.assertFalse(os.path.exists(os.path.join(
            self.c1, "projects", KEY, SID_A + ".jsonl")))

        retry = self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}],
                            label="copy-retry")
        self.assertTrue(retry["ok"], retry)
        self.assertEqual(self.fx.text(self.c1, SID_A).count("\n"), 2)
        self.assertTrue(os.path.isfile(os.path.join(
            self.c1, "projects", KEY, SID_A + ".acp-session.json")))

    def test_apply_update_backs_up_every_overwritten_sidecar(self):
        self.fx.session(self.p, SID_A, updated_at=5000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}], label="b1")
        self.fx.session(self.p, SID_A, title="v2", updated_at=6000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a"), _jline(2, "b")])
        acp_rel = SID_A + ".acp-session.json"
        tool_rel = os.path.join(SID_A, "tool-results", "out.txt")
        for rel in (acp_rel, tool_rel):
            path = os.path.join(self.p, "projects", KEY, rel)
            with open(path, "w", encoding="utf-8") as fh:
                fh.write("replacement-sidecar-content-that-is-longer")

        res = self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}], label="b2")
        self.assertTrue(res["ok"], res)
        for rel in (acp_rel, tool_rel):
            backup = os.path.join(res["backup"], "files", KEY, rel)
            self.assertTrue(os.path.isfile(backup), backup)
            target = os.path.join(self.c1, "projects", KEY, rel)
            with open(target, encoding="utf-8") as fh:
                self.assertEqual(fh.read(), "replacement-sidecar-content-that-is-longer")

    def test_interrupted_apply_is_rolled_back_before_retry(self):
        self.fx.session(self.p, SID_A, updated_at=5000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        with mock.patch.object(workbuddy, "_merge_session_files",
                               side_effect=KeyboardInterrupt("simulated process stop")):
            with self.assertRaises(KeyboardInterrupt):
                self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}],
                            label="interrupted")
        self.assertIn(SID_A, self.fx.rows(self.c1))

        retry = self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}],
                            label="after-interruption")
        self.assertTrue(retry["ok"], retry)
        with open(os.path.join(self.c1, ".ghost-chat-sync-manifest.json"),
                  encoding="utf-8") as fh:
            manifest = json.load(fh)
        self.assertEqual(manifest["batches"]["interrupted"]["status"], "failed")
        self.assertTrue(manifest["batches"]["interrupted"]["rolled_back"])
        self.assertEqual(self.fx.text(self.c1, SID_A).count("\n"), 1)

    def test_invalid_manifest_refuses_before_mutation(self):
        self.fx.session(self.p, SID_A, updated_at=5000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        with open(os.path.join(self.c1, ".ghost-chat-sync-manifest.json"),
                  "w", encoding="utf-8") as fh:
            fh.write("{not-json")
        with self.assertRaises(Refusal) as ctx:
            self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}])
        self.assertEqual(ctx.exception.code, "manifest-invalid")
        self.assertNotIn(SID_A, self.fx.rows(self.c1))
        self.assertFalse(os.path.exists(os.path.join(self.c1, "projects", KEY)))

    def test_apply_refusals(self):
        self.fx.session(self.p, SID_A, updated_at=5000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        nouser = self.fx.profile("nouser", None)
        with self.assertRaises(Refusal) as ctx:
            self._apply("c4", nouser, [{"session_id": SID_A, "source": "Primary"}])
        self.assertEqual(ctx.exception.code, "no-account-uid")
        with self.assertRaises(Refusal) as ctx:
            self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"},
                                        {"session_id": SID_B, "source": "Primary"}])
        self.assertEqual(ctx.exception.code, "source-session-missing")
        # a row without transcript in the source is refused loudly too
        self.fx.session(self.p, SID_B, updated_at=4000)
        with self.assertRaises(Refusal) as ctx:
            self._apply("c1", self.c1, [{"session_id": SID_B, "source": "Primary"}])
        self.assertEqual(ctx.exception.code, "source-transcript-missing")
        self.assertNotIn(SID_A, self.fx.rows(self.c1))   # earlier action not written

    # ---- revert ----------------------------------------------------------
    def test_revert_deletes_inserted_only(self):
        self.fx.session(self.p, SID_A, updated_at=5000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}], label="b1")
        self.fx.session(self.p, SID_A, title="v2", updated_at=6000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a"), _jline(2, "b")])
        self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}], label="b2")

        payload = {
            "target": {"label": "c1", "config_dir": self.c1},
            "manifest_path": os.path.join(self.c1, ".ghost-chat-sync-manifest.json"),
            "backup_root": os.path.join(self.c1, ".ghost-chat-sync-backups"),
            "import_id": "b1", "label": "rev1",
        }
        dry = workbuddy.chat_revert(dict(payload, dry_run=True))
        self.assertEqual(dry["status"], "planned")
        self.assertEqual(dry["delete"], [])
        self.assertEqual(dry["kept_modified"], [SID_A])
        self.assertIn(SID_A, self.fx.rows(self.c1))

        # b1 inserted SID_A then b2 updated it -> modified since import -> kept
        res = workbuddy.chat_revert(payload)
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["kept_modified"], [SID_A])
        self.assertEqual(res["deleted"], [])
        self.assertIn(SID_A, self.fx.rows(self.c1))

    def test_revert_clean_insert(self):
        self.fx.session(self.p, SID_A, updated_at=5000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}], label="b1")
        payload = {
            "target": {"label": "c1", "config_dir": self.c1},
            "manifest_path": os.path.join(self.c1, ".ghost-chat-sync-manifest.json"),
            "backup_root": os.path.join(self.c1, ".ghost-chat-sync-backups"),
            "import_id": "b1", "label": "rev1",
        }
        res = workbuddy.chat_revert(payload)
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["deleted"], [SID_A])
        self.assertNotIn(SID_A, self.fx.rows(self.c1))
        self.assertFalse(os.path.exists(os.path.join(self.c1, "projects", KEY, SID_A + ".jsonl")))
        self.assertFalse(os.path.exists(os.path.join(self.c1, "projects", KEY, SID_A)))
        with self.assertRaises(Refusal) as ctx:
            workbuddy.chat_revert(payload)
        self.assertEqual(ctx.exception.code, "already-reverted")
        with self.assertRaises(Refusal) as ctx:
            workbuddy.chat_revert(dict(payload, import_id="nope"))
        self.assertEqual(ctx.exception.code, "unknown-import")

    # ---- merge helpers -----------------------------------------------------
    def test_merge_helpers(self):
        merged = workbuddy.union_jsonl_lines(
            [_jline(5, "t5"), _jline(1, "t1")],
            [_jline(1, "t1"), _jline(3, "s3")])
        self.assertEqual([json.loads(l)["timestamp"] for l in merged], [1, 3, 5])
        self.assertEqual(len(merged), 3)
        self.assertEqual(workbuddy.union_append_lines(["a", "b"], ["b", "c"]),
                         ["a", "b", "c"])

    def test_signature_changes_with_store(self):
        self.fx.session(self.p, SID_A, updated_at=1000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "a")])
        sig1 = workbuddy.chat_signature({"profiles": self.profiles()})["signature"]
        self.fx.session(self.p, SID_A, updated_at=2000)
        sig2 = workbuddy.chat_signature({"profiles": self.profiles()})["signature"]
        self.assertNotEqual(sig1, sig2)

    def test_update_metadata_refresh_keeps_target_owner(self):
        # target already has a native row with same id (e.g. old account row)
        self.fx.session(self.c1, SID_A, title="old", uid=UID_C1, updated_at=1000)
        self.fx.transcript(self.c1, SID_A, [_jline(1, "old")])
        self.fx.session(self.p, SID_A, title="new", updated_at=2000)
        self.fx.transcript(self.p, SID_A, [_jline(1, "old"), _jline(2, "new")])
        res = self._apply("c1", self.c1, [{"session_id": SID_A, "source": "Primary"}])
        self.assertTrue(res["ok"], res)
        row = self.fx.rows(self.c1)[SID_A]
        self.assertEqual(row["title"], "new")
        self.assertEqual(row["user_id"], UID_C1)

    def test_rollback_with_missing_backup_preserves_current_state(self):
        self.fx.session(self.c1, SID_A, title="keep", uid=UID_C1, updated_at=1000)
        self.fx.transcript(self.c1, SID_A, [_jline(1, "keep")])
        before = self.fx.text(self.c1, SID_A)
        problems = workbuddy._rollback_apply(
            os.path.join(self.c1, "workbuddy.db"), self.c1,
            os.path.join(self.tmp, "missing-backup"),
            [{"id": SID_A, "project_key": KEY, "file_roots": [KEY]}])
        self.assertTrue(problems)
        self.assertIn("rollback backup missing", problems[0])
        self.assertEqual(self.fx.rows(self.c1)[SID_A]["title"], "keep")
        self.assertEqual(self.fx.text(self.c1, SID_A), before)


class ReclaimTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="wb-reclaim-test-")
        self.fx = Fixture(self.tmp)
        self.c1 = self.fx.profile("c1", UID_C1)
        # two rows from a previous account, one from the current, one deleted
        self.fx.session(self.c1, SID_A, title="Old account A", uid=UID_PRIMARY, updated_at=1000)
        self.fx.session(self.c1, SID_B, title="Old account B", uid=UID_PRIMARY, updated_at=1100)
        self.fx.session(self.c1, SID_C, title="Current", uid=UID_C1, updated_at=1200)
        self.fx.session(self.c1, "44444444-4444-4444-8444-444444444444",
                        title="Deleted", uid=UID_PRIMARY, updated_at=900,
                        deleted_at=1500)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def payload(self, **kw):
        base = {
            "target": {"label": "c1", "config_dir": self.c1},
            "manifest_path": os.path.join(self.c1, ".ghost-chat-sync-manifest.json"),
            "backup_root": os.path.join(self.c1, ".ghost-chat-sync-backups"),
            "label": "rec1",
        }
        base.update(kw)
        return base

    def test_reclaim_adopts_other_account_rows(self):
        res = workbuddy.chat_reclaim(self.payload())
        self.assertTrue(res["ok"], res)
        self.assertEqual(sorted(res["reclaimed"]), sorted([SID_A, SID_B]))
        rows = self.fx.rows(self.c1)
        self.assertEqual(rows[SID_A]["user_id"], UID_C1)
        self.assertEqual(rows[SID_B]["user_id"], UID_C1)
        self.assertEqual(rows[SID_C]["user_id"], UID_C1)
        deleted = rows["44444444-4444-4444-8444-444444444444"]
        self.assertEqual(deleted["user_id"], UID_PRIMARY)  # tombstones untouched
        self.assertTrue(os.path.isfile(os.path.join(res["backup"], "workbuddy.db")))
        manifest = json.load(open(os.path.join(self.c1, ".ghost-chat-sync-manifest.json"),
                                  encoding="utf-8"))
        self.assertEqual(manifest["batches"]["rec1"]["kind"], "reclaim")
        again = workbuddy.chat_reclaim(self.payload(label="rec2"))
        self.assertEqual(again["status"], "unchanged")

    def test_reclaim_dry_run_and_refusal(self):
        res = workbuddy.chat_reclaim(self.payload(dry_run=True))
        self.assertEqual(res["status"], "planned")
        self.assertEqual(self.fx.rows(self.c1)[SID_A]["user_id"], UID_PRIMARY)
        nouser = self.fx.profile("nouser", None)
        with self.assertRaises(Refusal) as ctx:
            workbuddy.chat_reclaim({
                "target": {"label": "nouser", "config_dir": nouser},
                "manifest_path": os.path.join(nouser, ".ghost-chat-sync-manifest.json"),
                "backup_root": os.path.join(nouser, ".ghost-chat-sync-backups"),
                "label": "rec1",
            })
        self.assertEqual(ctx.exception.code, "no-account-uid")

    def test_reclaim_revert_restores_previous_owners(self):
        workbuddy.chat_reclaim(self.payload())
        revert = workbuddy.chat_revert({
            "target": {"label": "c1", "config_dir": self.c1},
            "manifest_path": os.path.join(self.c1, ".ghost-chat-sync-manifest.json"),
            "backup_root": os.path.join(self.c1, ".ghost-chat-sync-backups"),
            "import_id": "rec1", "label": "rev1",
        })
        self.assertTrue(revert["ok"], revert)
        self.assertEqual(revert["kind"], "reclaim")
        self.assertEqual(sorted(revert["restored"]), sorted([SID_A, SID_B]))
        rows = self.fx.rows(self.c1)
        self.assertEqual(rows[SID_A]["user_id"], UID_PRIMARY)
        self.assertEqual(rows[SID_B]["user_id"], UID_PRIMARY)
        self.assertEqual(rows[SID_C]["user_id"], UID_C1)
        with self.assertRaises(Refusal) as ctx:
            workbuddy.chat_revert({
                "target": {"label": "c1", "config_dir": self.c1},
                "manifest_path": os.path.join(self.c1, ".ghost-chat-sync-manifest.json"),
                "backup_root": os.path.join(self.c1, ".ghost-chat-sync-backups"),
                "import_id": "rec1", "label": "rev2",
            })
        self.assertEqual(ctx.exception.code, "already-reverted")


if __name__ == "__main__":
    unittest.main()
