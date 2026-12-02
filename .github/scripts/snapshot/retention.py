"""Bounded retention for per-run archives that are not environment state.

`repo-bundle.mjs` writes one shallow archive per changed repository label and
keeps the path in `repo-bundle-status.json`.  Nothing ever deleted the previous
archives, so a long round accumulated ~1 GiB (57 files observed) under
`~/.config/opencode/repo-bundles`.  Both save paths copied that directory back
into the environment:

* the env-sync branch tip grew to 2.93 GiB, so the fallback restore cloned
  multi-GB before the first byte of `$HOME` was applied (~4-5 min);
* `SNAPSHOT_ENV_FULL_CAPTURE=always` packed the same archives into the release
  env, inflating the upload and the next release restore.

Only the newest archive of a label can still be referenced by the status file;
older ones are historical notifications.  This module keeps the newest ``keep``
archives per label and deletes the rest.  It is deliberately independent of the
bridge: the files are plain archives, the status file is untouched, and a
missing/raced file is ignored.
"""

from __future__ import annotations

import os
import re
from pathlib import Path

# 20261202-070627-targets-Car-branches.tar.gz
_BUNDLE_RE = re.compile(
    r"^(?P<stamp>[0-9]{8}-[0-9]{6})-(?P<label>.+)-branches\.tar\.gz$"
)


def bundle_label(name: str) -> str | None:
    """Return the repository label encoded in an archive name, if any."""
    match = _BUNDLE_RE.match(name)
    return match.group("label") if match else None


def prune_repo_bundles(archive_dir: Path, keep: int = 1) -> tuple[int, int]:
    """Keep the newest ``keep`` archives per label.

    Returns ``(removed_files, freed_bytes)``.  ``keep <= 0`` disables pruning
    (break-glass for debugging).  A missing directory, a non-file entry or a
    file that disappears between the scan and the unlink is ignored: snapshot
    saving must never fail because of this best-effort cleanup.
    """
    if keep <= 0:
        return 0, 0
    try:
        with os.scandir(archive_dir) as entries:
            scan = list(entries)
    except OSError:
        return 0, 0

    groups: dict[str, list[tuple[str, os.DirEntry]]] = {}
    for entry in scan:
        try:
            if not entry.is_file(follow_symlinks=False):
                continue
        except OSError:
            continue
        match = _BUNDLE_RE.match(entry.name)
        if not match:
            continue
        groups.setdefault(match.group("label"), []).append(
            (match.group("stamp"), entry)
        )

    removed = 0
    freed = 0
    for items in groups.values():
        # The stamp is fixed-width UTC, so lexicographic order is chronological.
        items.sort(key=lambda item: (item[0], item[1].name))
        for _, entry in items[:-keep]:
            try:
                size = entry.stat(follow_symlinks=False).st_size
                os.unlink(entry.path)
            except OSError:
                continue
            removed += 1
            freed += int(size)
    return removed, freed
