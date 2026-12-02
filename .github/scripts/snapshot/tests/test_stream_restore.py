"""Dynamic regressions for streaming download+extract (R3225).

Restore used to download a whole section, verify every page, and only then
start tar.  Targets are large enough that this paid network and disk time back
to back.  The new contract is:

  * ``fetch-asset.sh`` publishes a page with rename(2), so the final name only
    exists once the page is complete;
  * ``extract_tar(part_ready=...)`` waits for that page and verifies size and
    SHA-256 before feeding it to tar;
  * a missing page, a digest mismatch or a dead downloader aborts extraction
    with its own diagnosis, and ``_stage_section`` retries once through the
    plain download-then-extract path.

These tests use the real tar and real subprocesses; nothing here needs the
network.
"""

from __future__ import annotations

import hashlib
import io
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot.manifest import Part, Section  # noqa: E402
from snapshot.pack import extract_tar  # noqa: E402
from snapshot.restore import _stage_section  # noqa: E402
from snapshot.store import PendingFetch  # noqa: E402
from snapshot.util import IntegrityError, SnapshotError  # noqa: E402


def _tar_bytes(files: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as archive:
        for name in sorted(files):
            data = files[name]
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = 0o644
            info.mtime = 0
            archive.addfile(info, io.BytesIO(data))
    return buf.getvalue()


def _split(blob: bytes, count: int) -> list[bytes]:
    size = max(1, (len(blob) + count - 1) // count)
    return [blob[index * size : (index + 1) * size] for index in range(count)]


def _part(name: str, blob: bytes) -> Part:
    return Part(name=name, bytes=len(blob), sha256=hashlib.sha256(blob).hexdigest())


def _section(parts: list[Part]) -> Section:
    return Section(label="targets", state="packed", format="tar", parts=parts)


def _pending(
    section: Section,
    dest: Path,
    proc: subprocess.Popen,
    *,
    deadline: float = 30.0,
) -> PendingFetch:
    reader = threading.Thread(target=lambda: None)
    reader.start()
    return PendingFetch(section, dest, proc, reader, [], time.monotonic() + deadline)


class PendingFetchTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-stream-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def test_complete_page_is_verified(self) -> None:
        blob = b"verified page\n" * 100
        part = _part("g1.targets.000.zst", blob)
        (self.tmp / part.name).write_bytes(blob)
        proc = subprocess.Popen(["true"])
        pending = _pending(_section([part]), self.tmp, proc)
        pending.wait_part(part)
        pending.wait(5)
        self.assertEqual(proc.returncode, 0)

    def test_size_and_digest_mismatch_fail_closed(self) -> None:
        blob = b"payload" * 50
        part = _part("g1.targets.000.zst", blob)
        path = self.tmp / part.name
        path.write_bytes(blob[:-1])
        proc = subprocess.Popen(["true"])
        pending = _pending(_section([part]), self.tmp, proc)
        with self.assertRaises(IntegrityError) as caught:
            pending.wait_part(part)
        self.assertIn("size", str(caught.exception))
        proc.wait(5)

        path.write_bytes(blob)
        part.sha256 = "0" * 64
        proc = subprocess.Popen(["true"])
        pending = _pending(_section([part]), self.tmp, proc)
        with self.assertRaises(IntegrityError) as caught:
            pending.wait_part(part)
        self.assertIn("sha256", str(caught.exception))
        proc.wait(5)

    def test_dead_fetch_reports_its_exit_code(self) -> None:
        part = _part("g1.targets.000.zst", b"never arrives")
        proc = subprocess.Popen(["bash", "-c", "exit 7"])
        pending = _pending(_section([part]), self.tmp, proc)
        with self.assertRaises(SnapshotError) as caught:
            pending.wait_part(part)
        self.assertIn("rc=7", str(caught.exception))

    def test_missing_page_after_success_fails_closed(self) -> None:
        part = _part("g1.targets.000.zst", b"never arrives")
        proc = subprocess.Popen(["true"])
        pending = _pending(_section([part]), self.tmp, proc)
        with self.assertRaises(SnapshotError) as caught:
            pending.wait_part(part)
        self.assertIn("missing", str(caught.exception))


class StreamingExtractTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-stream-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def test_feeder_waits_for_late_pages_in_order(self) -> None:
        files = {"a.txt": b"alpha\n", "b.txt": b"beta\n" * 500, "c.txt": b"gamma\n"}
        blocks = _split(_tar_bytes(files), 4)
        parts = [_part(f"g1.targets.{i:03d}.zst", b) for i, b in enumerate(blocks)]
        downloads = self.tmp / "downloads"
        downloads.mkdir()
        (downloads / parts[0].name).write_bytes(blocks[0])
        proc = subprocess.Popen(["sleep", "30"], start_new_session=True)
        self.addCleanup(proc.kill)
        pending = _pending(_section(parts), downloads, proc)

        def publish_rest() -> None:
            for part, blob in zip(parts[1:], blocks[1:]):
                time.sleep(0.1)
                (downloads / part.name).write_bytes(blob)

        writer = threading.Thread(target=publish_rest)
        writer.start()
        dest = self.tmp / "out"
        by_name = {part.name: part for part in parts}
        extract_tar(
            [downloads / part.name for part in parts],
            dest,
            "tar",
            part_ready=lambda path: pending.wait_part(by_name[path.name]),
        )
        writer.join(10)
        pending.kill()
        for name, data in files.items():
            self.assertEqual((dest / name).read_bytes(), data)

    def test_part_ready_error_is_raised_instead_of_tar_stderr(self) -> None:
        first = _tar_bytes({"a.txt": b"alpha\n"})
        second = _tar_bytes({"b.txt": b"beta\n"})
        parts = [
            _part("g1.targets.000.zst", first),
            _part("g1.targets.001.zst", second),
        ]
        downloads = self.tmp / "downloads"
        downloads.mkdir()
        (downloads / parts[0].name).write_bytes(first)
        proc = subprocess.Popen(["bash", "-c", "exit 3"])
        pending = _pending(_section(parts), downloads, proc)
        by_name = {part.name: part for part in parts}
        with self.assertRaises(SnapshotError) as caught:
            extract_tar(
                [downloads / part.name for part in parts],
                self.tmp / "out",
                "tar",
                part_ready=lambda path: pending.wait_part(by_name[path.name]),
            )
        self.assertIn("rc=3", str(caught.exception))


class _StubStore:
    """Just enough ReleaseStore surface for ``_stage_section``."""

    def __init__(self, pages: list[bytes], *, corrupt_first: bool = False) -> None:
        self.pages = pages
        self.corrupt_first = corrupt_first
        self.download_calls = 0

    def start_fetch(self, section: Section, dest_dir: Path) -> PendingFetch:
        dest_dir.mkdir(parents=True, exist_ok=True)
        for index, (part, blob) in enumerate(zip(section.parts, self.pages)):
            data = b"corrupt page" if index == 0 and self.corrupt_first else blob
            (dest_dir / part.name).write_bytes(data)
        proc = subprocess.Popen(["true"], start_new_session=True)
        return _pending(section, dest_dir, proc)

    def download_section(self, section: Section, dest_dir: Path) -> list[Path]:
        self.download_calls += 1
        dest_dir.mkdir(parents=True, exist_ok=True)
        out: list[Path] = []
        for part, blob in zip(section.parts, self.pages):
            path = dest_dir / part.name
            path.write_bytes(blob)
            out.append(path)
        return out


class StageSectionTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-stream-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.files = {"a.txt": b"alpha\n", "b.txt": b"beta\n" * 300}
        self.blocks = _split(_tar_bytes(self.files), 3)
        self.parts = [
            _part(f"g1.targets.{index:03d}.zst", blob)
            for index, blob in enumerate(self.blocks)
        ]

    def _run(self, store: _StubStore) -> Path:
        downloads = self.tmp / "downloads"
        dest = self.tmp / "out"
        _stage_section(store, _section(self.parts), downloads, dest, "targets")
        return dest

    def test_streamed_pages_are_extracted_without_a_second_download(self) -> None:
        store = _StubStore(self.blocks)
        dest = self._run(store)
        self.assertEqual(store.download_calls, 0)
        for name, data in self.files.items():
            self.assertEqual((dest / name).read_bytes(), data)

    def test_corrupt_page_retries_through_the_plain_path(self) -> None:
        store = _StubStore(self.blocks, corrupt_first=True)
        dest = self._run(store)
        self.assertEqual(store.download_calls, 1)
        for name, data in self.files.items():
            self.assertEqual((dest / name).read_bytes(), data)


if __name__ == "__main__":
    unittest.main(verbosity=2)
