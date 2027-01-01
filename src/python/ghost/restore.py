"""Restore-script generator — port of New-RestoreScript in
identity_utils.ps1.

Generates a SELF-CONTAINED PowerShell rollback script at
<BackupRoot>/restore_<App>_<timestamp>.ps1 embedding the actions manifest
(action=copy|rename|delete, originalPath, backupPath, renamedPath). The
generated script is byte-compatible in behavior with the PowerShell
generator: rename-back takes precedence, copy fallback second, missing
backups are SKIPped with a warning -- never a silent failure.
"""

import datetime
import json
import os

_RESTORE_HEAD = r'''$ErrorActionPreference = "Stop"

function Resolve-GhostLongPath {
    # Win32 extended-length twin of the core's backup._long_path: a backup
    # destination can exceed MAX_PATH (the label embeds the full source
    # path), and with LongPathsEnabled=0 a raw Test-Path on a >260 path
    # returns $false - the entry would be reported [SKIP] even though the
    # backup EXISTS. The \\\\?\\ prefix makes Test-Path / Copy-Item /
    # Remove-Item / Rename-Item work at any length (PS 5.1, live-verified).
    param([string]$Path)
    if (-not $Path) { return $Path }
    if ($Path.StartsWith('\\?\')) { return $Path }
    if ($Path.Length -gt 260) { return ('\\?\' + $Path) }
    return $Path
}

function Ensure-ParentDirectory {
    param([string]$Path)
    # .NET, not the PS provider: GetDirectoryName + Directory.CreateDirectory
    # accept \\\\?\\-prefixed paths, which the provider layer does not reliably
    # do for Split-Path / New-Item on every PS 5.1 build.
    $parent = [System.IO.Path]::GetDirectoryName($Path)
    if (-not [string]::IsNullOrEmpty($parent)) {
        [void][System.IO.Directory]::CreateDirectory($parent)
    }
}

function Restore-Entry {
    param([pscustomobject]$Entry)

    $renamedPath = Resolve-GhostLongPath $Entry.renamedPath
    $originalPath = Resolve-GhostLongPath $Entry.originalPath
    $backupPath = Resolve-GhostLongPath $Entry.backupPath

    if ($renamedPath -and (Test-Path -LiteralPath $renamedPath)) {
        if (Test-Path -LiteralPath $originalPath) {
            Remove-Item -LiteralPath $originalPath -Recurse -Force
        }

        Ensure-ParentDirectory -Path $originalPath
        Rename-Item -LiteralPath $renamedPath -NewName ([System.IO.Path]::GetFileName($Entry.originalPath))
        Write-Host ("[RESTORED] " + $Entry.originalPath) -ForegroundColor Green
        return
    }

    if ($backupPath -and (Test-Path -LiteralPath $backupPath)) {
        if (Test-Path -LiteralPath $originalPath) {
            Remove-Item -LiteralPath $originalPath -Recurse -Force
        }

        Ensure-ParentDirectory -Path $originalPath
        Copy-Item -LiteralPath $backupPath -Destination $originalPath -Recurse -Force
        Write-Host ("[RESTORED] " + $Entry.originalPath) -ForegroundColor Green
        return
    }

    Write-Host ("[SKIP] backup missing for " + $Entry.originalPath) -ForegroundColor Yellow
}

$manifestJson = @'
'''

_RESTORE_TAIL = '''
'@

$manifest = $manifestJson | ConvertFrom-Json
foreach ($entry in $manifest) {
    Restore-Entry -Entry $entry
}
'''


def new_restore_script(backup_root, app, actions):
    """Write the rollback script and return its path.

    `actions` is a list of dicts with keys action/originalPath/backupPath/
    renamedPath (missing keys are written as JSON nulls, matching the
    PowerShell ordered-hashtable output)."""
    timestamp = os.path.basename(os.path.normpath(backup_root))
    if not timestamp.strip():
        timestamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")

    restore_path = os.path.join(
        backup_root, "restore_{0}_{1}.ps1".format(app, timestamp))

    manifest_json = json.dumps(list(actions), indent=2, ensure_ascii=False,
                               default=str)
    script = _RESTORE_HEAD + manifest_json + _RESTORE_TAIL

    # A manifest line could theoretically terminate the single-quoted
    # here-string ('@ at column 0); JSON-indent guarantees no line starts
    # with a quote, so this is structurally safe, but assert anyway.
    assert "\n'@" not in manifest_json

    # UTF-8 WITH BOM: PowerShell 5.1 decodes BOM-less files as ANSI, so a
    # BOM-less restore script mangles non-ASCII profile paths in rollback.
    with open(restore_path, "w", encoding="utf-8-sig", newline="\r\n") as f:
        f.write(script)
    return restore_path
