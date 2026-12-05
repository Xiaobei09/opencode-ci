"""Offline regressions for R2943 save/restore speedups.

Optimizations must not move the integrity boundary: a reused freshness probe
must not be repeated, and parallel SHA-256 checks must report bad parts in
manifest order with exactly the same verdicts as the serial implementation.
"""

from __future__ import annotations

import hashlib
import os
import shutil
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

# Tests exercise the synchronous prune path on purpose; the runner-only
# detached prune is covered by DetachedPruneTest with an explicit env patch.
os.environ["SNAPSHOT_PRUNE_DETACHED"] = "0"

import snapshotctl  # noqa: E402
from snapshot import envsync, restore  # noqa: E402
from snapshot.envsync import BranchInfo  # noqa: E402
from snapshot.manifest import Part, Section  # noqa: E402
from snapshot.store import ReleaseStore  # noqa: E402
from snapshot.util import SnapshotError, defer_remove_tree  # noqa: E402


class PerfContractTest(unittest.TestCase):
    def test_prepare_reuses_known_probe(self) -> None:
        cfg = mock.Mock()
        known = BranchInfo(reason="definitely unavailable")
        with mock.patch.object(envsync, "probe", side_effect=AssertionError("probe called twice")) as probe:
            with self.assertRaises(SnapshotError):
                envsync.prepare(cfg, known)
        probe.assert_not_called()

    def test_prepare_without_known_still_probes(self) -> None:
        cfg = mock.Mock()
        known = BranchInfo(reason="definitely unavailable")
        with mock.patch.object(envsync, "probe", return_value=known) as probe:
            with self.assertRaises(SnapshotError):
                envsync.prepare(cfg)
        probe.assert_called_once_with(cfg)

    def test_parallel_check_reports_in_manifest_order(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            dest = Path(td)
            parts: list[Part] = []
            for i in range(4):
                body = f"part-{i}".encode()
                (dest / f"g1.env.{i:03d}.tar").write_bytes(body)
                parts.append(Part(name=f"g1.env.{i:03d}.tar", bytes=len(body), sha256=hashlib.sha256(body).hexdigest()))
            # Two independent failures: wrong size and wrong digest.
            (dest / parts[1].name).write_bytes(b"short")
            (dest / parts[2].name).write_bytes(b"part-X")
            section = Section(label="env", state="complete", format="tar", parts=parts)
            bad = ReleaseStore._check_section(object(), section, dest)
            self.assertEqual([name for name, _ in bad], [parts[1].name, parts[2].name])
            self.assertIn("size", bad[0][1])
            self.assertIn("sha256", bad[1][1])

    def test_parallel_check_passes_clean_section(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            dest = Path(td)
            body = b"clean"
            (dest / "g1.env.000.tar").write_bytes(body)
            section = Section(
                label="env",
                state="complete",
                format="tar",
                parts=[Part(name="g1.env.000.tar", bytes=len(body), sha256=hashlib.sha256(body).hexdigest())],
            )
            self.assertEqual(ReleaseStore._check_section(object(), section, dest), [])


class StageConcurrencyTest(unittest.TestCase):
    def test_home_uses_streaming_stage_section(self) -> None:
        # R3261: the home archive must go through _stage_section (streaming
        # fetch + part_ready extraction), not download_section followed by a
        # separate extract.  The DB still downloads on its own worker.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stage = root / "stage"
            order: list[str] = []

            def fake_stage_section(store, section, downloads, dest, label):
                order.append("home-stage")
                self.assertEqual(label, "env home")
                self.assertIs(section, manifest.env)
                (dest / ".config" / "opencode").mkdir(parents=True, exist_ok=True)

            def fake_download(section, dest_dir):
                self.assertIs(section, manifest.env_db)
                order.append("db-download")
                return []

            manifest = mock.Mock(generation="20261202T141542Z-r1-a1-abcdef")
            manifest.env = Section(label="env", state="complete", format="tar.zst", parts=[])
            manifest.env_db = Section(label="env_db", state="complete", format="zstd", parts=[])
            candidate = mock.Mock(manifest=manifest)
            candidate.store.download_section.side_effect = fake_download
            cfg = mock.Mock(state_dir=root / "state")
            cfg.path.return_value = stage

            with mock.patch.object(restore, "_stage_section", side_effect=fake_stage_section) as stage_call, \
                 mock.patch.object(restore, "_decompress_verify_db", return_value="0" * 64):
                result = restore._stage_new_env(cfg, candidate)

            self.assertEqual(result, stage)
            stage_call.assert_called_once()
            # The two legs start on separate workers; only their presence is
            # ordered by contract, not which thread reaches its mock first.
            self.assertEqual(sorted(order), ["db-download", "home-stage"])

    def test_home_extract_and_db_decompress_overlap(self) -> None:
        # R3224: the 1.2GB database writeback otherwise blocks the install
        # rename after the home tar has already been unpacked.  Both legs must
        # be in flight together so the writeback overlaps the tar extraction.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stage = root / "stage"
            barrier = threading.Barrier(2, timeout=5)
            seen: list[str] = []

            def fake_extract(parts, home, fmt, **kwargs):
                seen.append("extract")
                (home / ".config" / "opencode").mkdir(parents=True, exist_ok=True)
                barrier.wait()

            def fake_decompress(parts, out, codec):
                seen.append("decompress")
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_bytes(b"db")
                barrier.wait()

            manifest = mock.Mock(generation="20261202T141542Z-r1-a1-abcdef")
            manifest.env = Section(label="env", state="complete", format="tar.zst", parts=[])
            manifest.env_db = Section(label="env_db", state="complete", format="zstd", parts=[])
            candidate = mock.Mock(manifest=manifest)
            candidate.store.download_section.side_effect = [[], []]
            cfg = mock.Mock(state_dir=root / "state")
            cfg.path.return_value = stage

            with mock.patch.object(restore, "extract_tar", side_effect=fake_extract), \
                 mock.patch.object(restore, "_decompress_parts", side_effect=fake_decompress), \
                 mock.patch.object(restore, "sha256_file", return_value="0" * 64), \
                 mock.patch.object(
                     restore, "sqlite_quick_check", return_value=(True, "ok")
                 ):
                result = restore._stage_new_env(cfg, candidate)

            self.assertEqual(result, stage)
            self.assertEqual(sorted(seen), ["decompress", "extract"])
            self.assertTrue((stage / "opencode.db.sha256").is_file())

    def test_db_download_starts_without_waiting_for_home_stream(self) -> None:
        # R3261: the home archive is now streamed (fetch + tar overlap), and
        # the DB download must still start immediately instead of queueing
        # behind the whole home fetch.  Both legs share the network from t=0.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stage = root / "stage"
            extract_started = threading.Event()
            order: list[str] = []

            def fake_extract(parts, home, fmt, **kwargs):
                order.append("extract")
                (home / ".config" / "opencode").mkdir(parents=True, exist_ok=True)
                extract_started.set()
                time.sleep(0.05)

            def fake_decompress(parts, out, codec):
                order.append("decompress")
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_bytes(b"db")

            def fake_download(section, dest_dir):
                self.assertEqual(section.label, "env_db")
                self.assertTrue(
                    extract_started.wait(5),
                    "env_db download must start while home extraction is possible",
                )
                order.append("db-download")
                return []

            manifest = mock.Mock(generation="20261202T141542Z-r1-a1-abcdef")
            manifest.env = Section(label="env", state="complete", format="tar.zst", parts=[])
            manifest.env_db = Section(label="env_db", state="complete", format="zstd", parts=[])
            candidate = mock.Mock(manifest=manifest)
            candidate.store.download_section.side_effect = fake_download
            cfg = mock.Mock(state_dir=root / "state")
            cfg.path.return_value = stage

            with mock.patch.object(restore, "extract_tar", side_effect=fake_extract), \
                 mock.patch.object(restore, "_decompress_parts", side_effect=fake_decompress), \
                 mock.patch.object(restore, "sha256_file", return_value="0" * 64), \
                 mock.patch.object(
                     restore, "sqlite_quick_check", return_value=(True, "ok")
                 ):
                result = restore._stage_new_env(cfg, candidate)

            self.assertEqual(result, stage)
            self.assertNotIn("env-download", order)
            self.assertEqual(
                order,
                ["extract", "db-download", "decompress"],
            )

    def test_db_verify_overlaps_home_extract(self) -> None:
        # R3244: the size/SHA-256/quick_check tail reads the whole 1.3GB
        # database.  It must run in the DB worker while the home tar is still
        # extracting; joining both futures first added ~1.4s to every restore.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stage = root / "stage"
            verified = threading.Event()
            order: list[str] = []

            def fake_extract(parts, home, fmt, **kwargs):
                (home / ".config" / "opencode").mkdir(parents=True, exist_ok=True)
                order.append("extract-start")
                self.assertTrue(
                    verified.wait(5),
                    "DB verification must finish while the home tar extracts",
                )
                order.append("extract-done")

            def fake_decompress(parts, out, codec):
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_bytes(b"db")

            def fake_quick_check(path):
                order.append("verify")
                verified.set()
                return (True, "ok")

            manifest = mock.Mock(generation="20261202T141542Z-r1-a1-abcdef")
            manifest.env = Section(label="env", state="complete", format="tar.zst", parts=[])
            manifest.env_db = Section(
                label="env_db",
                state="complete",
                format="zstd",
                parts=[],
                extra={"db_bytes": 2, "db_sha256": "0" * 64},
            )
            candidate = mock.Mock(manifest=manifest)
            candidate.store.download_section.side_effect = [[], []]
            cfg = mock.Mock(state_dir=root / "state")
            cfg.path.return_value = stage

            with mock.patch.object(restore, "extract_tar", side_effect=fake_extract), \
                 mock.patch.object(restore, "_decompress_parts", side_effect=fake_decompress), \
                 mock.patch.object(restore, "sha256_file", return_value="0" * 64), \
                 mock.patch.object(
                     restore, "sqlite_quick_check", side_effect=fake_quick_check
                 ):
                result = restore._stage_new_env(cfg, candidate)

            self.assertEqual(result, stage)
            self.assertIn("verify", order)
            self.assertIn("extract-done", order)
            self.assertLess(
                order.index("verify"),
                order.index("extract-done"),
                "DB verification must overlap home extraction, not follow it",
            )


class DeferredStageCleanupTest(unittest.TestCase):
    """R3242: a successful restore must not wait for the 1.5GB stage delete."""

    def test_defer_renames_now_and_spawns_detached_rm(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stage = root / "stage-env-g1"
            (stage / "home/.config/opencode").mkdir(parents=True)
            (stage / "home/file").write_text("x\n", encoding="utf-8")
            with mock.patch("snapshot.util.subprocess.Popen") as popen:
                defer_remove_tree(stage)
            self.assertFalse(stage.exists())
            trash = list(root.glob(".stage-env-g1.trash-*"))
            self.assertEqual(len(trash), 1)
            self.assertTrue(trash[0].is_dir())
            popen.assert_called_once()
            argv = popen.call_args.args[0]
            self.assertEqual(argv[:3], ["rm", "-rf", "--"])
            self.assertEqual(argv[3], str(trash[0]))
            self.assertTrue(popen.call_args.kwargs["start_new_session"])
            # The patched Popen never ran; remove the renamed tree ourselves.
            for item in trash:
                shutil.rmtree(item)

    def test_defer_falls_back_to_synchronous_delete(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            stage = Path(td) / "stage-env-g2"
            stage.mkdir()
            (stage / "f").write_text("x\n", encoding="utf-8")
            with mock.patch("snapshot.util.os.replace", side_effect=OSError("cross-device")):
                defer_remove_tree(stage)
            self.assertFalse(stage.exists())

    def test_defer_real_rm_eventually_removes_trash(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stage = root / "stage-env-g3"
            (stage / "home").mkdir(parents=True)
            (stage / "home/file").write_text("x\n", encoding="utf-8")
            defer_remove_tree(stage)
            self.assertFalse(stage.exists())
            deadline = time.time() + 10
            while list(root.glob(".stage-env-g3.trash-*")) and time.time() < deadline:
                time.sleep(0.05)
            self.assertEqual(list(root.glob(".stage-env-g3.trash-*")), [])

    def test_defer_refuses_unsafe_root(self) -> None:
        with self.assertRaises(SnapshotError):
            defer_remove_tree(".")


class StagedApplyLinkTest(unittest.TestCase):
    def test_staged_apply_hardlinks_the_home_tree(self) -> None:
        # R3245: the stage and $HOME share a filesystem.  Applying must hardlink
        # the staged tree instead of copying it; deleting the stage afterwards
        # (R3242) only removes its names, the $HOME inodes stay.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stage = root / "stage-env-g1"
            home = stage / "home"
            (home / ".config" / "opencode").mkdir(parents=True)
            (home / ".config" / "opencode" / "opencode.json").write_text("{}", encoding="utf-8")
            (home / "large.bin").write_bytes(b"x" * 4096)
            dest = root / "home-live"
            cfg = mock.Mock(home=dest, restore_env_deadline=60)
            restore._apply_staged_env(cfg, stage)

            self.assertEqual((dest / "large.bin").read_bytes(), b"x" * 4096)
            self.assertEqual(
                (dest / "large.bin").stat().st_ino,
                (home / "large.bin").stat().st_ino,
            )
            shutil.rmtree(stage)
            self.assertEqual((dest / "large.bin").read_bytes(), b"x" * 4096)


class CaptureOverlapTest(unittest.TestCase):
    def test_targets_pack_overlaps_env_capture(self) -> None:
        # R3248/R3250: cmd_snapshot must start the target index refresh and
        # pack before/while the env capture runs, not after it.  The fakes
        # rendezvous on events: with the old sequential order the index fake
        # would wait for an env capture that cannot start until it returns, and
        # the 5s wait fails the test.
        import snapshotctl
        from snapshot.config import Config
        from snapshot.manifest import Section

        tmp = Path(tempfile.mkdtemp(prefix="capture-overlap-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        home, sessions, targets, state = (
            tmp / "home",
            tmp / "sessions",
            tmp / "targets",
            tmp / "state",
        )
        for path in (home, sessions, targets, state):
            path.mkdir(parents=True)

        env_started = threading.Event()
        index_started = threading.Event()
        targets_started = threading.Event()

        def section(label: str) -> Section:
            return Section(label=label, state="packed", format="tar.zst", parts=[])

        def fake_env(cfg, build, on_home_packed=None):
            env_started.set()
            self.assertTrue(
                targets_started.wait(5),
                "targets did not start while the env capture was running",
            )
            time.sleep(0.05)
            return section("env"), section("env_db")

        def fake_index(cfg):
            # R3250: the 4-5s fingerprint refresh must hide under the env
            # capture, not run before it.
            self.assertTrue(
                env_started.wait(5),
                "index refresh did not start after the env capture began",
            )
            index_started.set()

        def fake_targets(cfg, index, build):
            self.assertTrue(env_started.wait(5), "env capture never started")
            targets_started.set()
            time.sleep(0.05)
            return section("targets")

        class FakeStore:
            def __init__(self, cfg):
                self.published = None

            def valid_manifests(self, limit=4):
                return []

            def ensure_release(self):
                pass

            def _upload_batch(self, paths):
                return None

            def publish(self, manifest, manifest_path, assets, preuploaded=None):
                self.published = manifest

            def prune(self, keep):
                pass

        store = FakeStore(None)
        args = mock.Mock(no_prune=True, skip_env_sync=True)
        with mock.patch.dict(
            os.environ,
            {
                "SNAPSHOT_DISABLE_ENV_SYNC": "1",
                "SNAPSHOT_ENV_FULL_CAPTURE": "auto",
                "SNAPSHOT_STATE_DIR": str(state),
                "SESSIONS_REPO": "fake/repo",
            },
        ):
            cfg = Config.from_env(
                home=home,
                sessions_dir=sessions,
                targets_dir=targets,
                workspace=SCRIPTS.parent,
            )
            with (
                mock.patch.object(snapshotctl, "require_tools"),
                mock.patch.object(snapshotctl, "_privacy_check"),
                mock.patch.object(snapshotctl, "_repo_bundle_keep", return_value=0),
                mock.patch.object(snapshotctl, "ReleaseStore", return_value=store),
                mock.patch.object(snapshotctl, "capture_env_from_home", side_effect=fake_env),
                mock.patch.object(snapshotctl, "capture_targets", side_effect=fake_targets),
                mock.patch.object(
                    snapshotctl,
                    "capture_records",
                    side_effect=lambda cfg, build: section("records"),
                ),
                mock.patch.object(snapshotctl, "index_targets", side_effect=fake_index),
                mock.patch.object(snapshotctl, "refresh_fingerprints", side_effect=fake_index),
                mock.patch.object(
                    snapshotctl,
                    "load_index",
                    return_value={"snapshots": [{"dir": "alpha"}]},
                ),
                mock.patch.object(
                    snapshotctl,
                    "_targets_fingerprint",
                    return_value=("fp", [{"dir": "alpha"}], "dirtar-slim"),
                ),
                mock.patch.object(
                    snapshotctl, "make_generation", return_value="gen-overlap"
                ),
            ):
                rc = snapshotctl.cmd_snapshot(cfg, args)

        self.assertEqual(rc, 0)
        self.assertTrue(env_started.is_set())
        self.assertTrue(index_started.is_set())
        self.assertTrue(targets_started.is_set())
        self.assertIsNotNone(store.published)
        labels = {
            section.label
            for section in (
                store.published.env,
                store.published.env_db,
                store.published.targets,
                store.published.records,
            )
            if section is not None
        }
        self.assertEqual(labels, {"env", "env_db", "targets", "records"})


class TargetPreuploadOverlapTest(unittest.TestCase):
    def test_targets_preupload_starts_during_env_capture(self) -> None:
        """R3253: target pages upload while the env capture is still running.

        fake_env records whether the fake store's _upload_batch fired within
        5s.  With the R3246 post-join preupload it records False; with the
        worker-side preupload it records True.  The result is asserted after
        cmd_snapshot returns so an env-capture failure cannot mask it.
        """
        import snapshotctl
        from snapshot.config import Config
        from snapshot.manifest import Part, Section

        tmp = Path(tempfile.mkdtemp(prefix="preupload-overlap-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        home, sessions, targets, state = (
            tmp / "home",
            tmp / "sessions",
            tmp / "targets",
            tmp / "state",
        )
        for path in (home, sessions, targets, state):
            path.mkdir(parents=True)

        env_started = threading.Event()
        upload_started = threading.Event()
        env_observations: list[bool] = []

        def section(label: str, parts: list[Part] | None = None) -> Section:
            return Section(
                label=label,
                state="packed",
                format="tar.zst",
                parts=list(parts or []),
            )

        def fake_env(cfg, build, on_home_packed=None):
            env_started.set()
            env_observations.append(upload_started.wait(5))
            return section("env"), section("env_db")

        def fake_targets(cfg, index, build):
            self.assertTrue(env_started.wait(5), "env capture never started")
            (build.assets / "g.targets.000.zst").write_bytes(b"x")
            return build.add(
                section(
                    "targets",
                    [Part(name="g.targets.000.zst", bytes=1, sha256="0" * 64)],
                )
            )

        class FakeStore:
            def __init__(self, cfg):
                self.published = None
                self.uploads: list[str] = []

            def valid_manifests(self, limit=4):
                return []

            def ensure_release(self):
                pass

            def _upload_batch(self, paths):
                self.uploads.extend(str(path) for path in paths)
                upload_started.set()

            def publish(self, manifest, manifest_path, assets, preuploaded=None):
                self.published = manifest

            def prune(self, keep):
                pass

        store = FakeStore(None)
        args = mock.Mock(no_prune=True, skip_env_sync=True)
        with mock.patch.dict(
            os.environ,
            {
                "SNAPSHOT_DISABLE_ENV_SYNC": "1",
                "SNAPSHOT_ENV_FULL_CAPTURE": "auto",
                "SNAPSHOT_STATE_DIR": str(state),
                "SESSIONS_REPO": "fake/repo",
            },
        ):
            cfg = Config.from_env(
                home=home,
                sessions_dir=sessions,
                targets_dir=targets,
                workspace=SCRIPTS.parent,
            )
            with (
                mock.patch.object(snapshotctl, "require_tools"),
                mock.patch.object(snapshotctl, "_privacy_check"),
                mock.patch.object(snapshotctl, "_repo_bundle_keep", return_value=0),
                mock.patch.object(snapshotctl, "ReleaseStore", return_value=store),
                mock.patch.object(
                    snapshotctl, "capture_env_from_home", side_effect=fake_env
                ),
                mock.patch.object(
                    snapshotctl, "capture_targets", side_effect=fake_targets
                ),
                mock.patch.object(
                    snapshotctl,
                    "capture_records",
                    side_effect=lambda cfg, build: section("records"),
                ),
                mock.patch.object(snapshotctl, "index_targets"),
                mock.patch.object(snapshotctl, "refresh_fingerprints"),
                mock.patch.object(
                    snapshotctl,
                    "load_index",
                    return_value={"snapshots": [{"dir": "alpha"}]},
                ),
                mock.patch.object(
                    snapshotctl,
                    "_targets_fingerprint",
                    return_value=("fp", [{"dir": "alpha"}], "dirtar-slim"),
                ),
                mock.patch.object(
                    snapshotctl, "make_generation", return_value="gen-preupload"
                ),
            ):
                rc = snapshotctl.cmd_snapshot(cfg, args)

        self.assertEqual(rc, 0)
        self.assertEqual(env_observations, [True])
        self.assertTrue(upload_started.is_set())
        self.assertEqual(len(store.uploads), 1)
        self.assertIsNotNone(store.published)
        self.assertIsNotNone(store.published.env)
        self.assertIsNotNone(store.published.targets)


class RecordsOverlapTest(unittest.TestCase):
    def test_records_capture_and_upload_start_during_env_capture(self) -> None:
        """R3258: records wait for targets, not for the $HOME tar.

        fake_env blocks until the records preupload is observed.  With the old
        post-env ordering the 5s wait expires and the observation is False.
        """
        import snapshotctl
        from snapshot.config import Config

        tmp = Path(tempfile.mkdtemp(prefix="records-overlap-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        home, sessions, targets, state = (
            tmp / "home",
            tmp / "sessions",
            tmp / "targets",
            tmp / "state",
        )
        for path in (home, sessions, targets, state):
            path.mkdir(parents=True)

        records_upload_started = threading.Event()
        env_observations: list[bool] = []

        def section(label: str, parts: list[Part] | None = None) -> Section:
            return Section(
                label=label,
                state="packed",
                format="tar.zst",
                parts=list(parts or []),
            )

        def fake_env(cfg, build, on_home_packed=None):
            env_observations.append(records_upload_started.wait(5))
            return section("env"), section("env_db")

        def fake_targets(cfg, index, build):
            return section("targets")

        def fake_records(cfg, build):
            (build.assets / "g.records.000.zst").write_bytes(b"records")
            return build.add(
                section(
                    "records",
                    [Part(name="g.records.000.zst", bytes=7, sha256="0" * 64)],
                )
            )

        class FakeStore:
            def __init__(self, cfg):
                self.published = None

            def valid_manifests(self, limit=4):
                return []

            def ensure_release(self):
                pass

            def _upload_batch(self, paths):
                if any("records" in Path(p).name for p in paths):
                    records_upload_started.set()

            def publish(self, manifest, manifest_path, assets, preuploaded=None):
                self.published = manifest

            def prune(self, keep):
                pass

        store = FakeStore(None)
        args = mock.Mock(no_prune=True, skip_env_sync=True)
        with mock.patch.dict(
            os.environ,
            {
                "SNAPSHOT_DISABLE_ENV_SYNC": "1",
                "SNAPSHOT_ENV_FULL_CAPTURE": "auto",
                "SNAPSHOT_STATE_DIR": str(state),
                "SESSIONS_REPO": "fake/repo",
            },
        ):
            cfg = Config.from_env(
                home=home,
                sessions_dir=sessions,
                targets_dir=targets,
                workspace=SCRIPTS.parent,
            )
            with (
                mock.patch.object(snapshotctl, "require_tools"),
                mock.patch.object(snapshotctl, "_privacy_check"),
                mock.patch.object(snapshotctl, "_repo_bundle_keep", return_value=0),
                mock.patch.object(snapshotctl, "ReleaseStore", return_value=store),
                mock.patch.object(
                    snapshotctl, "capture_env_from_home", side_effect=fake_env
                ),
                mock.patch.object(
                    snapshotctl, "capture_targets", side_effect=fake_targets
                ),
                mock.patch.object(
                    snapshotctl, "capture_records", side_effect=fake_records
                ),
                mock.patch.object(snapshotctl, "index_targets"),
                mock.patch.object(snapshotctl, "refresh_fingerprints"),
                mock.patch.object(
                    snapshotctl,
                    "load_index",
                    return_value={"snapshots": [{"dir": "alpha"}]},
                ),
                mock.patch.object(
                    snapshotctl,
                    "_targets_fingerprint",
                    return_value=("fp", [{"dir": "alpha"}], "dirtar-slim"),
                ),
                mock.patch.object(
                    snapshotctl, "make_generation", return_value="gen-records"
                ),
            ):
                rc = snapshotctl.cmd_snapshot(cfg, args)

        self.assertEqual(rc, 0)
        self.assertEqual(env_observations, [True])
        self.assertIsNotNone(store.published)
        self.assertIsNotNone(store.published.records)


class RecordsFailureTest(unittest.TestCase):
    def test_records_failure_still_publishes_env_and_targets(self) -> None:
        """R3258: the worker swallows records errors; the join must not lose env."""
        import snapshotctl
        from snapshot.config import Config

        tmp = Path(tempfile.mkdtemp(prefix="records-failure-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        home, sessions, targets, state = (
            tmp / "home",
            tmp / "sessions",
            tmp / "targets",
            tmp / "state",
        )
        for path in (home, sessions, targets, state):
            path.mkdir(parents=True)

        def section(label: str) -> Section:
            return Section(label=label, state="packed", format="tar.zst", parts=[])

        def fake_env(cfg, build, on_home_packed=None):
            return section("env"), section("env_db")

        def fake_targets(cfg, index, build):
            return section("targets")

        def fake_records(cfg, build):
            raise RuntimeError("records tar exploded")

        class FakeStore:
            def __init__(self, cfg):
                self.published = None

            def valid_manifests(self, limit=4):
                return []

            def ensure_release(self):
                pass

            def publish(self, manifest, manifest_path, assets, preuploaded=None):
                self.published = manifest

            def prune(self, keep):
                pass

        store = FakeStore(None)
        args = mock.Mock(no_prune=True, skip_env_sync=True)
        with mock.patch.dict(
            os.environ,
            {
                "SNAPSHOT_DISABLE_ENV_SYNC": "1",
                "SNAPSHOT_ENV_FULL_CAPTURE": "auto",
                "SNAPSHOT_STATE_DIR": str(state),
                "SESSIONS_REPO": "fake/repo",
            },
        ):
            cfg = Config.from_env(
                home=home,
                sessions_dir=sessions,
                targets_dir=targets,
                workspace=SCRIPTS.parent,
            )
            with (
                mock.patch.object(snapshotctl, "require_tools"),
                mock.patch.object(snapshotctl, "_privacy_check"),
                mock.patch.object(snapshotctl, "_repo_bundle_keep", return_value=0),
                mock.patch.object(snapshotctl, "ReleaseStore", return_value=store),
                mock.patch.object(
                    snapshotctl, "capture_env_from_home", side_effect=fake_env
                ),
                mock.patch.object(
                    snapshotctl, "capture_targets", side_effect=fake_targets
                ),
                mock.patch.object(
                    snapshotctl, "capture_records", side_effect=fake_records
                ),
                mock.patch.object(snapshotctl, "index_targets"),
                mock.patch.object(snapshotctl, "refresh_fingerprints"),
                mock.patch.object(
                    snapshotctl,
                    "load_index",
                    return_value={"snapshots": [{"dir": "alpha"}]},
                ),
                mock.patch.object(
                    snapshotctl,
                    "_targets_fingerprint",
                    return_value=("fp", [{"dir": "alpha"}], "dirtar-slim"),
                ),
                mock.patch.object(
                    snapshotctl, "make_generation", return_value="gen-norecords"
                ),
            ):
                rc = snapshotctl.cmd_snapshot(cfg, args)

        self.assertEqual(rc, 0)
        self.assertIsNotNone(store.published)
        self.assertIsNotNone(store.published.env)
        self.assertIsNotNone(store.published.targets)
        self.assertIsNone(store.published.records)


class DetachedPruneTest(unittest.TestCase):
    def _cfg(self, root: Path) -> mock.Mock:
        return mock.Mock(state_dir=root / "state", keep_generations=2)

    def test_detaches_only_on_the_runner(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cfg = self._cfg(Path(td))
            with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "false"}), \
                 mock.patch.object(snapshotctl.subprocess, "Popen") as popen:
                self.assertFalse(snapshotctl._detach_prune(cfg))
            popen.assert_not_called()

    def test_detached_prune_recomputes_the_same_retention(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cfg = self._cfg(Path(td))
            with mock.patch.dict(
                os.environ,
                {"GITHUB_ACTIONS": "true", "SNAPSHOT_PRUNE_DETACHED": "1"},
            ), mock.patch.object(snapshotctl.subprocess, "Popen") as popen:
                popen.return_value = mock.Mock(pid=4321)
                self.assertTrue(snapshotctl._detach_prune(cfg))

            argv = popen.call_args.args[0]
            self.assertEqual(argv[1:3], [str(Path(snapshotctl.__file__).resolve()), "prune"])
            self.assertEqual(argv[3:5], ["--keep", "2"])
            self.assertTrue(popen.call_args.kwargs["start_new_session"])
            self.assertTrue(popen.call_args.kwargs["close_fds"])
            self.assertTrue((Path(td) / "state" / "prune.log").is_file())

    def test_spawn_failure_falls_back_to_synchronous_prune(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cfg = self._cfg(Path(td))
            with mock.patch.dict(
                os.environ,
                {"GITHUB_ACTIONS": "true", "SNAPSHOT_PRUNE_DETACHED": "1"},
            ), mock.patch.object(
                snapshotctl.subprocess, "Popen", side_effect=OSError("no fork")
            ):
                self.assertFalse(snapshotctl._detach_prune(cfg))


if __name__ == "__main__":
    unittest.main()
