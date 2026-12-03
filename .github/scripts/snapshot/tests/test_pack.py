"""Transport-level tests: SQLite replacement and archive error reporting.

These are the failure modes that are hard to reproduce in CI once a generation
is live, so they are pinned here against the real filesystem:

  * a same-size/same-second database must still be replaced (the rsync quick
    check used to skip it and silently keep the old session store);
  * stale ``-wal``/``-shm``/``-journal`` sidecars must never be replayed
    against a new DB;
  * an install interrupted before or after rename(2) must be recoverable;
  * a corrupt archive must report tar's own diagnostic.
"""

from __future__ import annotations

import errno
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot.pack import (  # noqa: E402
    TAR_ZSTD_LONG_WINDOW,
    Codec,
    _install_journal,
    _tar_cmd,
    best_tar_codec,
    compress_file,
    decompress_file,
    extract_tar,
    install_sqlite_file,
    reconstruct_db,
    recover_sqlite_install,
    rsync_apply,
    tar_create,
)
from snapshot.util import SnapshotError, remove_tree, sha256_file  # noqa: E402


def _db(path: Path, table: str, value: str, *, padding: int = 0) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(path))
    try:
        conn.execute(f"CREATE TABLE {table} (x TEXT)")
        conn.execute(f"INSERT INTO {table} VALUES (?)", (value + "x" * padding,))
        conn.commit()
    finally:
        conn.close()


def _wal_db(path: Path, table: str, value: str) -> None:
    """Create a database whose header keeps ``journal_mode=WAL``.

    The live session store is WAL-mode, and env-sync copies its main file (the
    WAL sidecars are excluded).  A read-only ``quick_check`` of such a copy is
    what creates transient ``-wal``/``-shm`` files, so tests for the install
    path must use a WAL-mode *source* rather than sqlite's default DELETE mode.
    """
    path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(path))
    try:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute(f"CREATE TABLE {table} (x TEXT)")
        conn.execute(f"INSERT INTO {table} VALUES (?)", (value,))
        conn.commit()
    finally:
        conn.close()


def _value(path: Path, table: str) -> str:
    conn = sqlite3.connect(str(path))
    try:
        return str(conn.execute(f"SELECT x FROM {table}").fetchone()[0])
    finally:
        conn.close()


class SqliteInstallTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-pack-"))
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, True))
        self.dest = self.tmp / "live/opencode.db"
        self.dest.parent.mkdir(parents=True)

    def test_same_size_and_mtime_is_replaced_and_sidecars_removed(self) -> None:
        _db(self.dest, "old_messages", "old")
        for suffix in ("-wal", "-shm", "-journal"):
            Path(str(self.dest) + suffix).write_bytes(b"stale")
        src = self.tmp / "new.db"
        _db(src, "new_messages", "new")
        # Make the two files indistinguishable to rsync's quick check.
        stat = self.dest.stat()
        os.utime(src, ns=(stat.st_atime_ns, stat.st_mtime_ns))
        self.assertEqual(src.stat().st_size, self.dest.stat().st_size)

        install_sqlite_file(src, self.dest)

        self.assertEqual(_value(self.dest, "new_messages"), "new")
        for suffix in ("-wal", "-shm", "-journal"):
            self.assertFalse(Path(str(self.dest) + suffix).exists(), suffix)
        leftovers = [p.name for p in self.dest.parent.iterdir() if p.name != self.dest.name]
        self.assertFalse(leftovers, leftovers)

    def test_stale_journal_is_moved_aside_not_replayed_against_new_db(self) -> None:
        # A hot rollback journal belongs to the *old* database.  Leaving it next
        # to the newly renamed DB would make SQLite replay old pages into the
        # new one on the next open.
        _db(self.dest, "old_messages", "old")
        rollback = Path(str(self.dest) + "-journal")
        rollback.write_bytes(b"stale rollback journal")
        src = self.tmp / "new.db"
        _db(src, "new_messages", "new")

        install_sqlite_file(src, self.dest)

        self.assertFalse(rollback.exists())
        self.assertEqual(_value(self.dest, "new_messages"), "new")
        leftovers = [p.name for p in self.dest.parent.iterdir() if p.name != self.dest.name]
        self.assertFalse(leftovers, leftovers)

    def test_wal_source_install_leaves_no_incoming_sidecars(self) -> None:
        # R3200: the live DB is WAL mode, so the verified incoming copy is too.
        # A read-only quick_check creates `.incoming-*-wal/-shm`; renaming only
        # the main file used to strand those sidecars for every round.  They
        # accumulated under ~/.local/share/opencode and were carried by the
        # next env snapshot.
        _db(self.dest, "old_messages", "old")
        src = self.tmp / "new.db"
        _wal_db(src, "new_messages", "new")

        install_sqlite_file(src, self.dest)

        self.assertEqual(_value(self.dest, "new_messages"), "new")
        leftovers = [p.name for p in self.dest.parent.iterdir() if p.name != self.dest.name]
        self.assertFalse(leftovers, leftovers)

    def test_interrupt_after_rename_keeps_new_database_without_old_sidecars(self) -> None:
        # The window between rename(2) and `installed = True` is tiny but real:
        # a SIGINT/SIGTERM there must not restore the old WAL/SHM over the new
        # database.  The live hash proves the new generation committed.
        _db(self.dest, "old_messages", "old")
        for suffix in ("-wal", "-shm", "-journal"):
            Path(str(self.dest) + suffix).write_bytes(b"stale")
        src = self.tmp / "new.db"
        _db(src, "new_messages", "new")
        real_replace = os.replace

        def flaky_replace(source, target):
            real_replace(source, target)
            if Path(target) == self.dest and ".incoming-" in Path(source).name:
                raise KeyboardInterrupt()

        with mock.patch("snapshot.pack.os.replace", side_effect=flaky_replace):
            with self.assertRaises(KeyboardInterrupt):
                install_sqlite_file(src, self.dest)

        self.assertEqual(_value(self.dest, "new_messages"), "new")
        for suffix in ("-wal", "-shm", "-journal"):
            self.assertFalse(Path(str(self.dest) + suffix).exists(), suffix)
        leftovers = [p.name for p in self.dest.parent.iterdir() if p.name != self.dest.name]
        self.assertFalse(leftovers, leftovers)

    def test_corrupt_source_never_replaces_the_live_database(self) -> None:
        _db(self.dest, "old_messages", "old")
        src = self.tmp / "corrupt.db"
        src.write_bytes(b"not a sqlite database")
        with self.assertRaises(SnapshotError):
            install_sqlite_file(src, self.dest)
        self.assertEqual(_value(self.dest, "old_messages"), "old")

    def test_verified_source_moves_without_a_second_copy_or_check(self) -> None:
        # R3220: restore has already verified the staged DB.  A same-filesystem
        # install renames that inode instead of copying/hashing the growing DB
        # again; neither quick_check nor sha256_file may run a second time.
        _db(self.dest, "old_messages", "old")
        src = self.tmp / "verified.db"
        _db(src, "new_messages", "new")
        digest = sha256_file(src)
        with mock.patch(
            "snapshot.pack.sqlite_quick_check",
            side_effect=AssertionError("quick_check ran twice"),
        ), mock.patch(
            "snapshot.pack.sha256_file",
            side_effect=AssertionError("sha256 ran twice"),
        ):
            install_sqlite_file(
                src, self.dest, verify=False, move=True, known_sha256=digest
            )
        self.assertFalse(src.exists())
        self.assertEqual(_value(self.dest, "new_messages"), "new")
        leftovers = [p.name for p in self.dest.parent.iterdir() if p.name != self.dest.name]
        self.assertFalse(leftovers, leftovers)

    def test_verified_move_cross_device_falls_back_to_a_verified_copy(self) -> None:
        # The staged DB normally lives under /tmp and $HOME on the runner share
        # a filesystem, but a split mount must still work: copy, then prove the
        # copied bytes match the caller's digest before the journal commit.
        _db(self.dest, "old_messages", "old")
        src = self.tmp / "verified.db"
        _db(src, "new_messages", "new")
        digest = sha256_file(src)
        real_replace = os.replace

        def flaky_replace(source, target):
            if Path(source) == src and ".incoming-" in Path(target).name:
                raise OSError(errno.EXDEV, "cross-device link")
            return real_replace(source, target)

        with mock.patch("snapshot.pack.os.replace", side_effect=flaky_replace):
            install_sqlite_file(
                src, self.dest, verify=False, move=True, known_sha256=digest
            )
        self.assertTrue(src.exists())
        self.assertEqual(_value(self.dest, "new_messages"), "new")
        leftovers = [p.name for p in self.dest.parent.iterdir() if p.name != self.dest.name]
        self.assertFalse(leftovers, leftovers)

    def test_recovery_before_rename_restores_old_database_and_sidecars(self) -> None:
        _db(self.dest, "old_messages", "old")
        wal = Path(str(self.dest) + "-wal")
        shm = Path(str(self.dest) + "-shm")
        rollback = Path(str(self.dest) + "-journal")
        wal.write_bytes(b"old wal")
        shm.write_bytes(b"old shm")
        # Empty is a valid "not hot" journal: recovery must still move it back
        # as part of the old generation.
        rollback.write_bytes(b"")
        token = "crash-before"
        backup = self.dest.parent / f"{self.dest.name}.snapshot-backup-{token}"
        os.link(self.dest, backup)
        sidecars = []
        for original in (wal, shm, rollback):
            saved = original.with_name(original.name + f".snapshot-backup-{token}")
            os.replace(original, saved)
            sidecars.append((original, saved))
        journal = _install_journal(self.dest)
        journal.write_text(
            json.dumps(
                {
                    "version": 1,
                    "dest": str(self.dest),
                    "incoming": str(self.dest.parent / f".{self.dest.name}.incoming-missing"),
                    "incoming_sha256": "0" * 64,
                    "main_backup": str(backup),
                    "sidecars": [
                        {"original": str(o), "backup": str(b)} for o, b in sidecars
                    ],
                    "installed": False,
                }
            )
        )

        recover_sqlite_install(self.dest)

        # Check the sidecars *before* opening the database: SQLite itself may
        # checkpoint and remove a recovered -wal on the first connection.
        self.assertEqual(wal.read_bytes(), b"old wal")
        self.assertEqual(shm.read_bytes(), b"old shm")
        self.assertEqual(rollback.read_bytes(), b"")
        self.assertEqual(_value(self.dest, "old_messages"), "old")
        self.assertFalse(journal.exists())
        self.assertFalse(backup.exists())

    def test_recovery_after_rename_keeps_new_database_without_old_sidecars(self) -> None:
        old = self.tmp / "old.db"
        _db(old, "old_messages", "old")
        new = self.tmp / "new.db"
        _db(new, "new_messages", "new")
        os.replace(new, self.dest)
        wal = Path(str(self.dest) + "-wal")
        shm = Path(str(self.dest) + "-shm")
        rollback = Path(str(self.dest) + "-journal")
        token = "crash-after"
        backup = self.dest.parent / f"{self.dest.name}.snapshot-backup-{token}"
        os.link(old, backup)
        sidecars = []
        for original, data in (
            (wal, b"old wal"),
            (shm, b"old shm"),
            (rollback, b"old rollback journal"),
        ):
            saved = original.with_name(original.name + f".snapshot-backup-{token}")
            saved.write_bytes(data)
            sidecars.append((original, saved))
        journal = _install_journal(self.dest)
        journal.write_text(
            json.dumps(
                {
                    "version": 1,
                    "dest": str(self.dest),
                    "incoming": str(self.dest.parent / f".{self.dest.name}.incoming-missing"),
                    "incoming_sha256": sha256_file(self.dest),
                    "main_backup": str(backup),
                    "sidecars": [
                        {"original": str(o), "backup": str(b)} for o, b in sidecars
                    ],
                    "installed": False,
                }
            )
        )

        recover_sqlite_install(self.dest)

        self.assertEqual(_value(self.dest, "new_messages"), "new")
        # Restoring the old WAL or rollback journal would corrupt the new one.
        self.assertFalse(wal.exists())
        self.assertFalse(shm.exists())
        self.assertFalse(rollback.exists())
        self.assertFalse(journal.exists())
        self.assertFalse(backup.exists())

    def test_invalid_journal_never_touches_paths_outside_the_destination(self) -> None:
        _db(self.dest, "old_messages", "old")
        victim = self.tmp / "victim"
        victim.mkdir()
        (victim / "keep.txt").write_text("keep me\n")
        journal = _install_journal(self.dest)
        journal.write_text(
            json.dumps(
                {
                    "version": 1,
                    "dest": str(self.dest),
                    "incoming": str(victim),
                    "incoming_sha256": "0" * 64,
                    "main_backup": str(victim),
                    "sidecars": [
                        {
                            "original": str(victim / "keep.txt"),
                            "backup": str(victim / "keep.txt"),
                        }
                    ],
                    "installed": False,
                }
            )
        )

        recover_sqlite_install(self.dest)

        self.assertTrue((victim / "keep.txt").is_file())
        self.assertEqual(_value(self.dest, "old_messages"), "old")
        # The invalid journal is left for an operator to inspect rather than
        # being used to delete arbitrary files.
        self.assertTrue(journal.exists())

    def test_remove_tree_refuses_dot_and_parent(self) -> None:
        with self.assertRaises(SnapshotError):
            remove_tree(".")
        with self.assertRaises(SnapshotError):
            remove_tree("..")
        with self.assertRaises(SnapshotError):
            remove_tree("")


class ReconstructDbChunksTest(unittest.TestCase):
    """R3206: chunk indices are numeric, not a fixed two-digit width.

    A 1.1GB DB split into ~1MiB chunks needs four-digit indices (and the writer
    uses five).  The legacy 32MiB/two-digit representation must keep restoring,
    and a gap must fail closed instead of silently assembling a short DB.
    """

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-chunks-"))
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, True))
        self.payload = self.tmp / "payload"
        self.db = self.payload / ".local/share/opencode/opencode.db"
        _db(self.db, "messages", "from-chunks", padding=20000)
        self.raw = self.db.read_bytes()
        self.db.unlink()

    def _write(self, name: str, data: bytes, *, zstd: bool) -> None:
        if zstd:
            proc = subprocess.run(
                ["zstd", "-3", "-q", "-c"],
                input=data,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            data = proc.stdout
        (self.db.parent / name).write_bytes(data)

    def _split(self, count: int) -> list[bytes]:
        size = max(1, (len(self.raw) + count - 1) // count)
        return [
            self.raw[index * size : (index + 1) * size]
            for index in range(count)
            if self.raw[index * size : (index + 1) * size]
        ]

    def test_five_digit_chunk_names_reconstruct(self) -> None:
        if shutil.which("zstd") is None:
            self.skipTest("zstd not installed")
        blocks = self._split(12)
        for index, block in enumerate(blocks):
            self._write(f"opencode.db.{index:05d}.part.zst", block, zstd=True)
        dest = self.tmp / "out.db"
        reconstruct_db(
            self.payload,
            fmt="chunks-zstd",
            expected_bytes=len(self.raw),
            dest=dest,
        )
        self.assertEqual(dest.read_bytes(), self.raw)
        self.assertEqual(_value(dest, "messages"), "from-chunks" + "x" * 20000)

    def test_unpadded_indices_are_sorted_numerically(self) -> None:
        blocks = self._split(12)
        for index, block in enumerate(blocks):
            self._write(f"opencode.db.{index}.part", block, zstd=False)
        dest = self.tmp / "out.db"
        reconstruct_db(self.payload, fmt="chunks", expected_bytes=len(self.raw), dest=dest)
        self.assertEqual(dest.read_bytes(), self.raw)

    def test_chunk_index_gap_fails_closed(self) -> None:
        blocks = self._split(4)
        self._write("opencode.db.00000.part", blocks[0], zstd=False)
        self._write("opencode.db.00002.part", blocks[2], zstd=False)
        with self.assertRaises(SnapshotError) as caught:
            reconstruct_db(self.payload, fmt="chunks", dest=self.tmp / "out.db")
        self.assertIn("gap", str(caught.exception))


class StreamCompressionTest(unittest.TestCase):
    def test_long_window_zstd_frame_round_trips(self) -> None:
        # R3230: env_db uses a 128 MiB zstd window. The frame must stay readable
        # by the plain `zstd -d` command used on restore (and by older runs).
        if shutil.which("zstd") is None:
            self.skipTest("zstd not installed")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / "opencode.db"
            src.write_bytes(b'{"type":"tool","text":"repeated"}\n' * 200_000)
            dst = root / "opencode.db.zst"
            out = root / "restored.db"
            compress_file(
                src,
                dst,
                Codec("zstd", "", "zst"),
                level=12,
                long_window=27,
            )
            decompress_file(dst, out, Codec("zstd", "", "zst"))
            self.assertEqual(src.read_bytes(), out.read_bytes())


class TarLongWindowTest(unittest.TestCase):
    def test_tar_command_uses_long_window(self) -> None:
        if shutil.which("zstd") is None:
            self.skipTest("zstd not installed")
        cmd = _tar_cmd(best_tar_codec())
        self.assertIn("-I", cmd)
        program = cmd[cmd.index("-I") + 1]
        self.assertIn(f"--long={TAR_ZSTD_LONG_WINDOW}", program)

    def test_long_window_tar_round_trips_through_restore(self) -> None:
        # R3231: the writer uses `tar -I zstd ... --long=27`; the reader still
        # invokes `tar --zstd`, which must decode the long-window frame.
        if shutil.which("zstd") is None:
            self.skipTest("zstd not installed")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / "src"
            (src / "a").mkdir(parents=True)
            (src / "b").mkdir()
            payload = b"repeated tar payload\n" * 50_000
            (src / "a" / "same.txt").write_bytes(payload)
            (src / "b" / "same.txt").write_bytes(payload)
            (src / "small.txt").write_text("small\n")
            archive = root / "out.tar.zst"
            dest = root / "dest"
            tar_create(src, ["."], archive, best_tar_codec())
            extract_tar([archive], dest, "tar.zst")
            self.assertEqual(
                (dest / "a" / "same.txt").read_bytes(),
                (dest / "b" / "same.txt").read_bytes(),
            )
            self.assertEqual((dest / "small.txt").read_text(), "small\n")


class RsyncApplyLinkDestTest(unittest.TestCase):
    """R3245: applying the staged env must not copy the home tree again."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="rsync-link-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def test_link_dest_hardlinks_stage_and_survives_stage_delete(self) -> None:
        src = self.tmp / "stage" / "home"
        dest = self.tmp / "home"
        (src / "nested").mkdir(parents=True)
        (src / "a.txt").write_text("new", encoding="utf-8")
        (src / "nested" / "b.txt").write_text("b", encoding="utf-8")
        dest.mkdir()
        (dest / "a.txt").write_text("old", encoding="utf-8")

        rsync_apply(src, dest, install_db=False, link_dest=src)

        self.assertEqual((dest / "a.txt").read_text(encoding="utf-8"), "new")
        self.assertEqual((dest / "nested" / "b.txt").read_text(encoding="utf-8"), "b")
        self.assertEqual(
            os.stat(dest / "a.txt").st_ino, os.stat(src / "a.txt").st_ino
        )
        self.assertEqual(
            os.stat(dest / "nested" / "b.txt").st_ino,
            os.stat(src / "nested" / "b.txt").st_ino,
        )

        # R3242 deletes the stage after the bootstrap checks; hardlinks keep
        # the $HOME bytes alive.
        shutil.rmtree(src.parent)
        self.assertEqual((dest / "a.txt").read_text(encoding="utf-8"), "new")
        self.assertEqual((dest / "nested" / "b.txt").read_text(encoding="utf-8"), "b")

    def test_copy_apply_keeps_a_separate_inode(self) -> None:
        src = self.tmp / "stage" / "home"
        dest = self.tmp / "home"
        src.mkdir(parents=True)
        (src / "a.txt").write_text("new", encoding="utf-8")

        rsync_apply(src, dest, install_db=False)

        self.assertEqual((dest / "a.txt").read_text(encoding="utf-8"), "new")
        self.assertNotEqual(
            os.stat(dest / "a.txt").st_ino, os.stat(src / "a.txt").st_ino
        )


class ArchiveErrorTest(unittest.TestCase):
    def test_corrupt_archive_reports_tar_stderr(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="snap-tar-"))
        self.addCleanup(lambda: __import__("shutil").rmtree(tmp, True))
        archive = tmp / "bad.tar"
        archive.write_bytes(b"this is definitely not a tar archive\n" * 64)
        out = tmp / "out"
        with self.assertRaises(SnapshotError) as caught:
            extract_tar([archive], out, "tar")
        message = str(caught.exception)
        self.assertRegex(message, r"failed rc=[1-9][0-9]*")
        # GNU tar's own diagnostic must survive, not just "failed to extract".
        self.assertIn("tar archive", message.lower())


if __name__ == "__main__":
    unittest.main(verbosity=2)
