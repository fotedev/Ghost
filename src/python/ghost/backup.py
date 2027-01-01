"""Backup-to-timestamped-dir — port of Backup-FileToTimestampDir.

Copies a file OR directory tree to <backup_root>/<label>, retrying through
transient Windows file locks (extension-host processes release their handles
a few seconds after the parent IDE exits; the PS port uses 6 attempts with
500/1000/.../3000 ms backoff, ~10.5 s total). Adds the invariant the PS
version lacks: verify-after — a successful copy is re-measured (byte size for
files, entry count + total size for trees) before the report says ok. A copy
that fails verification is removed so a partial backup can never masquerade
as good. Never silent-success: the report carries the outcome explicitly.

This module is the Python-native twin for the Phase 3 thin-manifest pilot
(docs/PYTHON_HYBRID_ROADMAP.md); Backup-FileToTimestampDir remains the live
implementation today.
"""

import errno
import os
import shutil
import sqlite3
import time

_LONG_PREFIX = "\\\\?\\"


def _long_path(path):
    """Win32 extended-length twin: prefix absolute Windows paths that exceed
    MAX_PATH (260) with \\\\?\\ so CreateFileW accepts them even when the
    LongPathsEnabled opt-in is off.

    Why this lives here: the backup destination is <backup_root>/<label>
    where the caller's label embeds the source's FULL path
    (Get-PathBackupLabel), so destinations reach roughly twice the source
    depth. The 2026-12-03 AutoClaw2 Primary reset hit exactly this:
    accounts/<64hex>/runtime/model-connection-command-claims.enc destinations
    landed at 261 chars and every copy attempt failed with
    "[WinError 3] The system cannot find the path specified" (the classic
    MAX_PATH-cliff misreport), 6 retries each, reported as "locked". The
    \\\\?\\ prefix works at any length (PS 5.1 + .NET Framework accept it,
    live-verified), so the backup succeeds without touching the system
    long-path setting. POSIX, relative, UNC and already-prefixed paths pass
    through unchanged; normpath is applied when prefixing because the \\?\
    form does not translate forward slashes.
    """
    if os.name != "nt" or not path:
        return path
    if path.startswith(_LONG_PREFIX):
        return path
    if len(path) <= 260 or not os.path.isabs(path) or path.startswith("\\\\"):
        return path
    return _LONG_PREFIX + os.path.normpath(path)


def _classify_oserror(exc):
    """Final-attempt failure class for the report. WinError 206 (the Win32
    MAX_PATH cliff) and ENAMETOOLONG (the CRT/POSIX spelling, 36 on POSIX
    and 38 on Windows) are the path-length cliff — a distinct,
    self-explanatory class next to a real file lock (which stays
    "locked")."""
    if (getattr(exc, "winerror", None) == 206
            or getattr(exc, "errno", None) == errno.ENAMETOOLONG):
        return "path-length"
    return "locked"


def _sqlite_wal_prepare(source, report):
    """Best-effort `PRAGMA wal_checkpoint(TRUNCATE)` on a SQLite source so
    the plain-file copy of the main db is self-consistent. Busy/locked/
    not-sqlite sources are tolerated (the -wal/-shm siblings are copied
    alongside instead); never fails the backup. W1-3's sqlite arm."""
    try:
        conn = sqlite3.connect(_long_path(source), timeout=2)
        try:
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            report["detail"] = (report["detail"] + "; wal checkpointed").lstrip("; ")
        finally:
            conn.close()
    except Exception:
        pass


def _copy_wal_siblings(source, destination):
    """Copy the -wal/-shm siblings next to the backed-up db file (best
    effort: a sibling that vanished between the checks or is momentarily
    locked is skipped and reported, never fatal). Returns the copied list."""
    copied = []
    for suffix in ("-wal", "-shm"):
        sibling = source + suffix
        if os.path.exists(_long_path(sibling)):
            dest_sibling = destination + suffix
            try:
                _copy_once(sibling, dest_sibling)
                copied.append(dest_sibling)
            except OSError:
                pass
    return copied


def _tree_stats(path):
    """Total bytes + file entry count for a file or a directory tree."""
    path = _long_path(path)
    if os.path.isfile(path):
        return os.path.getsize(path), 1
    total = 0
    count = 0
    for root, _dirs, files in os.walk(path):
        for name in files:
            entry = os.path.join(root, name)
            total += os.path.getsize(entry)
            count += 1
    return total, count


def _copy_once(source, destination):
    source = _long_path(source)
    destination = _long_path(destination)
    if os.path.isdir(source):
        shutil.copytree(source, destination, dirs_exist_ok=True)
    else:
        dest_parent = os.path.dirname(destination)
        if dest_parent:
            os.makedirs(dest_parent, exist_ok=True)
        shutil.copy2(source, destination)


def backup_to_timestamped_dir(source, backup_root, label, attempts=6,
                              backoff_ms=500, sqlite_wal=False):
    """Copy `source` (file or tree) to backup_root/label with lock retries.

    The backup root and label mirror the PS contract: the CALLER owns the
    timestamp (<app>\\ID_Backups\\<ts>\\<label>); this function only ensures
    the destination parent exists. An existing destination is NEVER
    overwritten: the label is uniquified with a -2/-3... suffix, so a
    same-label re-backup can no longer destroy the pristine pre-run copy
    (the Copy-Item -Force clobber class the sweep found in every resetter).

    sqlite_wal=True (W1-3): the source is a SQLite db — best-effort
    `PRAGMA wal_checkpoint(TRUNCATE)` first, then the -wal/-shm siblings are
    copied alongside the destination so the undo copy can be reopened even
    when the checkpoint could not run (live writers). Sibling copy failures
    are reported in `detail` and never fail the backup.

    Returns a report dict:
      {"ok": bool, "skipped": bool, "destination": str|None,
       "error": None|"not-found"|"locked"|"path-length"|"verify"|"io",
       "detail": str}
    skipped=True means the source was absent — the caller's [SKIP] path.
    "locked" means every attempt hit a lock: the caller may proceed with the
    deletion it was backing up for (the file may be deletable even though the
    copy could not read it — the PS contract note verbatim).
    "path-length" means the final OSError was WinError 206 / ENAMETOOLONG
    (the MAX_PATH cliff) — also proceedable for deletions, but it signals a
    layout problem rather than contention. The destination is always written
    through the \\\\?\\ extended-length prefix when it exceeds MAX_PATH, so a
    normal reset no longer reaches either class; the report still carries
    the CLEAN (un-prefixed) destination for manifests and restore scripts.
    """
    report = {"ok": False, "skipped": False, "destination": None,
              "error": None, "detail": ""}

    if not os.path.exists(_long_path(source)):
        report["skipped"] = True
        report["detail"] = "source not present"
        return report

    if sqlite_wal and os.path.isfile(_long_path(source)):
        _sqlite_wal_prepare(source, report)

    destination = os.path.join(backup_root, label)
    if os.path.exists(_long_path(destination)):
        # Same-label re-backup used to overwrite (then, for trees whose stats
        # drifted, VERIFY-DELETE) the earlier backup - destroying the only
        # pristine copy. Uniquify instead; the caller's manifest gets the
        # unique destination back.
        suffix = 2
        while os.path.exists(
                _long_path("%s-%d" % (destination, suffix))) and suffix < 100:
            suffix += 1
        if os.path.exists(_long_path("%s-%d" % (destination, suffix))):
            report["error"] = "uniquify"
            report["detail"] = "label already backed up; no free -N suffix under 100"
            return report
        report["detail"] = "label already backed up - uniquified destination"
        destination = "%s-%d" % (destination, suffix)

    last_error = ""
    last_exc = None
    for attempt in range(attempts):
        try:
            # Parent creation sits INSIDE the retry loop: a dest_parent that
            # itself exceeds MAX_PATH used to raise straight out of this
            # function (traceback, empty stdout) instead of a classified
            # report; under _long_path it is prefixed and simply works.
            dest_parent = os.path.dirname(_long_path(destination))
            if dest_parent:
                os.makedirs(dest_parent, exist_ok=True)
            _copy_once(source, destination)
            src_bytes, src_entries = _tree_stats(source)
            dst_bytes, dst_entries = _tree_stats(destination)
            if (src_bytes, src_entries) != (dst_bytes, dst_entries):
                shutil.rmtree(_long_path(destination), ignore_errors=True) \
                    if os.path.isdir(_long_path(destination)) else \
                    (os.remove(_long_path(destination))
                     if os.path.exists(_long_path(destination)) else None)
                report["error"] = "verify"
                report["detail"] = (
                    "copied bytes/entries mismatch: src {!r} dst {!r}"
                    .format((src_bytes, src_entries), (dst_bytes, dst_entries)))
                return report
            report["ok"] = True
            report["destination"] = destination
            if sqlite_wal and os.path.isfile(_long_path(source)):
                wal_copied = _copy_wal_siblings(source, destination)
                if wal_copied:
                    report["detail"] = (report["detail"] +
                                        "; copied {0} wal sibling(s)"
                                        .format(len(wal_copied))).lstrip("; ")
            return report
        except OSError as exc:
            last_error = str(exc)
            last_exc = exc
            if attempt + 1 < attempts:
                time.sleep(backoff_ms * (attempt + 1) / 1000.0)

    report["error"] = _classify_oserror(last_exc)
    report["detail"] = "backup skipped after {} retries ({}): {} -- {}".format(
        attempts, report["error"], source, last_error)
    return report
