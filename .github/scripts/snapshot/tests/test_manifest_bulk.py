"""Offline regressions for R3223: manifest listing must not grow with generations.

Restore used to spawn one `gh release download` per generation just to read a
few KB of JSON, and it built two ReleaseStore instances per tag (v3 + legacy),
repeating the release/assets listing.  Both costs sat on the parallel restore
critical path.  These tests keep the transport at one bulk download and one
store per tag while preserving the old per-file fallback.
"""

from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot import restore, store  # noqa: E402

FAKE_GH = Path(__file__).resolve().parent / "fake_gh.py"

GEN_OLD = "20261202T121726Z-r46856453114-a1-305768"
GEN_NEW = "20261202T141542Z-r46879512411-a1-074855"


class ManifestBulkTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-manifest-bulk-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.state = self.tmp / "gh"
        self.state.mkdir()
        self.log = self.tmp / "calls.log"
        self.log.write_text("", encoding="utf-8")
        gh = self.bin / "gh"
        gh.write_text(
            "#!/usr/bin/env bash\n"
            'printf \'%s\\n\' "$*" >> "$GH_CALL_LOG"\n'
            f'exec {sys.executable} {FAKE_GH} "$@"\n',
            encoding="utf-8",
        )
        gh.chmod(0o755)
        patcher = mock.patch.dict(
            os.environ,
            {
                "PATH": f"{self.bin}:{os.environ.get('PATH', '')}",
                "FAKE_GH_STATE": str(self.state),
                "FAKE_GH_PRIVATE": "1",
                "GH_CALL_LOG": str(self.log),
            },
        )
        patcher.start()
        self.addCleanup(patcher.stop)
        self.cfg = SimpleNamespace(repo="owner/repo", tag="env", state_dir=self.tmp / "state")

    def _asset_dir(self) -> Path:
        folder = self.state / "assets" / "owner__repo" / "env"
        folder.mkdir(parents=True, exist_ok=True)
        return folder

    def _write_manifest(self, generation: str, created_at: str, body: str | None = None) -> None:
        path = self._asset_dir() / f"snapshot.{generation}.json"
        if body is None:
            body = json.dumps(
                {
                    "schema": 3,
                    "generation": generation,
                    "created_at": created_at,
                    "run": {},
                    "sources": {},
                    "notes": {},
                }
            )
        path.write_text(body, encoding="utf-8")

    def _calls(self) -> list[str]:
        return [line for line in self.log.read_text(encoding="utf-8").splitlines() if line]

    def test_newest_manifest_is_fetched_in_one_bulk_call(self) -> None:
        self._write_manifest(GEN_OLD, "2026-12-02T12:17:26Z")
        self._write_manifest(GEN_NEW, "2026-12-02T14:15:42Z")
        manifests = store.ReleaseStore(self.cfg).valid_manifests(limit=1)
        self.assertEqual([m.generation for m in manifests], [GEN_NEW])
        downloads = [c for c in self._calls() if c.startswith("release download")]
        self.assertEqual(len(downloads), 1, downloads)
        self.assertIn("snapshot.*.json", downloads[0])

    def test_broken_manifest_is_still_skipped(self) -> None:
        self._write_manifest(GEN_OLD, "2026-12-02T12:17:26Z")
        self._write_manifest(GEN_NEW, "2026-12-02T14:15:42Z", body="{not json")
        manifests = store.ReleaseStore(self.cfg).valid_manifests(limit=2)
        self.assertEqual([m.generation for m in manifests], [GEN_OLD])

    def test_bulk_failure_falls_back_to_per_manifest_download(self) -> None:
        self._write_manifest(GEN_OLD, "2026-12-02T12:17:26Z")
        self._write_manifest(GEN_NEW, "2026-12-02T14:15:42Z")
        os.environ["FAKE_GH_FAIL_BULK"] = "1"
        self.addCleanup(os.environ.pop, "FAKE_GH_FAIL_BULK", None)
        with mock.patch.object(store.time, "sleep", return_value=None):
            manifests = store.ReleaseStore(self.cfg).valid_manifests(limit=2)
        self.assertEqual({m.generation for m in manifests}, {GEN_OLD, GEN_NEW})
        downloads = [c for c in self._calls() if c.startswith("release download")]
        self.assertEqual(sum("snapshot.*.json" in c for c in downloads), 3, downloads)
        self.assertEqual(sum(GEN_NEW in c for c in downloads), 1, downloads)
        self.assertEqual(sum(GEN_OLD in c for c in downloads), 1, downloads)

    def test_collectors_build_one_store_per_tag(self) -> None:
        class FakeStore:
            def __init__(self, tag: str):
                self.tag = tag
                self.v3 = 0
                self.legacy = 0

            def valid_manifests(self, limit: int = 4):
                self.v3 += 1
                return []

            def legacy_meta(self):
                self.legacy += 1
                return None

            def legacy_asset_names(self, prefix: str):
                return []

        cfg = mock.Mock(tag="env", fallback_tag="env-safe", repo="owner/repo")
        for collect in (restore.collect_env_candidates, restore.collect_target_candidates):
            created: list[FakeStore] = []

            def new_store(_cfg, tag=None, *, _created=created):
                fake = FakeStore(tag)
                _created.append(fake)
                return fake

            with mock.patch.object(restore, "_new_store", side_effect=new_store):
                collect(cfg)
            self.assertEqual(sorted(s.tag for s in created), ["env", "env-safe"])
            self.assertEqual([s.v3 for s in created], [1, 1])
            self.assertEqual([s.legacy for s in created], [1, 1])


class CandidateTagParallelismTest(unittest.TestCase):
    def test_collectors_probe_both_tags_concurrently(self) -> None:
        # R3261: primary and fallback tag probes are independent stores; both
        # must be in flight together instead of paying two sequential gh
        # listing+download rounds on each restore leg.
        tags = ("env", "env-safe")
        events = {tag: threading.Event() for tag in tags}

        class FakeStore:
            def __init__(self, tag: str) -> None:
                self.tag = tag
                self.other_ok = False

            def valid_manifests(self, limit: int = 4):
                events[self.tag].set()
                other = "env-safe" if self.tag == "env" else "env"
                self.other_ok = events[other].wait(3)
                return []

            def legacy_meta(self):
                return None

            def legacy_asset_names(self, prefix: str):
                return []

        cfg = mock.Mock(tag="env", fallback_tag="env-safe")
        for collect in (
            restore.collect_env_candidates,
            restore.collect_target_candidates,
        ):
            created: list[FakeStore] = []
            for event in events.values():
                event.clear()

            def new_store(_cfg, tag=None, *, _created=created):
                fake = FakeStore(tag)
                _created.append(fake)
                return fake

            with mock.patch.object(restore, "_new_store", side_effect=new_store):
                self.assertEqual(collect(cfg), [])

            self.assertEqual(sorted(s.tag for s in created), ["env", "env-safe"])
            self.assertTrue(
                all(s.other_ok for s in created),
                "tag probes ran sequentially; each store saw the other only "
                "after its own listing finished",
            )


if __name__ == "__main__":
    unittest.main(verbosity=2)
