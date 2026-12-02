"""R3220: snapshot ref pinning must be incremental, not a full DB scan per boot.

``pin-snapshot-refs.sh`` used to LIKE-scan the whole (1.2GB) message table and
``cat-file`` every historical tree on every restore.  The pin marker makes the
steady state O(1) while still self-healing: a missing ref, a shrunken DB or a
new gitdir falls back to the full history.  These tests run the real script
against a throwaway SNAP_ROOT/DB and assert the observable refs/marker.
"""

from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[2]
SCRIPT = SCRIPTS / "pin-snapshot-refs.sh"
sys.path.insert(0, str(SCRIPTS))


def _git(gitdir: Path, *args: str, stdin: str | None = None) -> str:
    proc = subprocess.run(
        ["git", "--git-dir", str(gitdir), *args],
        input=stdin,
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout.strip()


def _tree(gitdir: Path, body: str) -> str:
    blob = _git(gitdir, "hash-object", "-w", "--stdin", stdin=body)
    return _git(gitdir, "mktree", stdin=f"100644 blob {blob}\tfile.txt\n")


class PinSnapshotRefsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-pins-"))
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, True))
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.root = self.tmp / "snapshot"
        self.gitdir = self.root / "project" / "worktree"
        self.gitdir.mkdir(parents=True)
        subprocess.run(["git", "init", "-q", "--bare", str(self.gitdir)], check=True)
        self.db = self.tmp / "opencode.db"
        con = sqlite3.connect(self.db)
        con.execute("create table session_message (time_created integer, data text)")
        con.commit()
        con.close()
        self.rowid = 0

    def add_message(self, tree: str) -> int:
        self.rowid += 1
        con = sqlite3.connect(self.db)
        con.execute(
            "insert into session_message(rowid, time_created, data) values (?, ?, ?)",
            (
                self.rowid,
                1_700_000_000_000 + self.rowid,
                json.dumps({"snapshot": {"start": tree}}),
            ),
        )
        con.commit()
        con.close()
        return self.rowid

    def run_script(self) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env.update(
            HOME=str(self.home),
            SNAP_ROOT=str(self.root),
            DB=str(self.db),
        )
        return subprocess.run(
            ["bash", str(SCRIPT)],
            capture_output=True,
            text=True,
            env=env,
            timeout=120,
        )

    def refs(self) -> set[str]:
        ref_dir = self.gitdir / "refs" / "opencode"
        try:
            return set(os.listdir(ref_dir))
        except OSError:
            return set()

    def marker(self) -> dict:
        return json.loads((self.gitdir / "opencode-pins.json").read_text())

    def test_incremental_pin_only_reads_new_rows(self) -> None:
        first = _tree(self.gitdir, "one")
        self.add_message(first)

        proc = self.run_script()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("+= 1 new ref(s)", proc.stdout)
        self.assertEqual(self.refs(), {first})
        self.assertEqual(
            self.marker(),
            {"version": 1, "max_rowid": 1, "count": 1, "refs": 1},
        )

        second = _tree(self.gitdir, "two")
        self.add_message(second)
        proc = self.run_script()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("+= 1 new ref(s)", proc.stdout)
        self.assertEqual(self.refs(), {first, second})
        self.assertEqual(
            self.marker(),
            {"version": 1, "max_rowid": 2, "count": 2, "refs": 2},
        )

        # No new rows: the marker must short-circuit before the LIKE scan.
        proc = self.run_script()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertNotIn("+= ", proc.stdout)
        self.assertEqual(self.refs(), {first, second})

    def test_pruned_ref_replays_history_and_repins(self) -> None:
        first = _tree(self.gitdir, "one")
        second = _tree(self.gitdir, "two")
        self.add_message(first)
        self.add_message(second)
        self.assertEqual(self.run_script().returncode, 0)
        (self.gitdir / "refs" / "opencode" / first).unlink()

        proc = self.run_script()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("+= 1 new ref(s)", proc.stdout)
        self.assertEqual(self.refs(), {first, second})
        self.assertEqual(self.marker()["refs"], 2)

    def test_packed_refs_are_counted_as_existing(self) -> None:
        # `git pack-refs` moves refs/opencode/<hash> into packed-refs.  Those
        # objects are still reachable; the marker must not mistake the missing
        # loose file for a pruned ref and replay the whole history.
        first = _tree(self.gitdir, "one")
        second = _tree(self.gitdir, "two")
        self.add_message(first)
        self.add_message(second)
        self.assertEqual(self.run_script().returncode, 0)
        subprocess.run(
            ["git", "--git-dir", str(self.gitdir), "pack-refs", "--all"], check=True
        )
        self.assertEqual(self.refs(), set())
        packed = (self.gitdir / "packed-refs").read_text()
        self.assertIn(f"refs/opencode/{first}", packed)
        self.assertIn(f"refs/opencode/{second}", packed)

        proc = self.run_script()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertNotIn("+= ", proc.stdout)
        self.assertEqual(self.marker()["refs"], 2)

        third = _tree(self.gitdir, "three")
        self.add_message(third)
        proc = self.run_script()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("+= 1 new ref(s)", proc.stdout)
        self.assertEqual(self.refs(), {third})
        self.assertEqual(self.marker()["refs"], 3)

    def test_db_shrink_replays_without_deleting_refs(self) -> None:
        first = _tree(self.gitdir, "one")
        second = _tree(self.gitdir, "two")
        self.add_message(first)
        self.add_message(second)
        self.assertEqual(self.run_script().returncode, 0)

        con = sqlite3.connect(self.db)
        con.execute("delete from session_message where rowid = 2")
        con.commit()
        con.close()

        proc = self.run_script()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        # Pins are append-only; a rolled-back DB must not drop object refs.
        self.assertEqual(self.refs(), {first, second})
        marker = self.marker()
        self.assertEqual((marker["count"], marker["max_rowid"]), (1, 1))

    def test_unreadable_db_fails_open(self) -> None:
        self.db.write_bytes(b"not a sqlite database")
        proc = self.run_script()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("DB read failed", proc.stdout)
        self.assertEqual(self.refs(), set())


if __name__ == "__main__":
    unittest.main()
