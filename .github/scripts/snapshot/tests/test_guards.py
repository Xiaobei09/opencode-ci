"""Offline guards for env-sync freshness, R2925 and the restore safety net."""

from __future__ import annotations

import calendar
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot.config import Config  # noqa: E402
from snapshot.envsync import BranchInfo  # noqa: E402
from snapshot.restore import (  # noqa: E402
    EnvCandidate,
    _apply_staged_env,
    assert_absence_not_stale,
    branch_is_preferred,
    guard_bridge_version,
    release_epoch,
    release_fallback_allowed,
    restore_env,
)
from snapshot.targets_index import entries_for_capture  # noqa: E402
from snapshot.util import IntegrityError, SnapshotError  # noqa: E402


def _iso(epoch: int) -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(epoch))


class FreshnessGuardTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-guard-"))
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, True))
        self.home = self.tmp / "home"
        self.sessions = self.tmp / "sessions"
        self.home.mkdir()
        self.sessions.mkdir()
        with mock.patch.dict(
            "os.environ",
            {
                "HOME": str(self.home),
                "SESSIONS_DIR": str(self.sessions),
                "TARGETS_DIR": str(self.tmp / "targets"),
                "SESSIONS_REPO": "fake/repo",
                "ENV_SNAPSHOT_ALLOW_PUBLIC": "1",
                "SNAPSHOT_DISABLE_ENV_SYNC": "1",
            },
            clear=False,
        ):
            self.cfg = Config.from_env()

    @staticmethod
    def _candidate(epoch: int) -> EnvCandidate:
        return EnvCandidate(kind="new", label="test", epoch=epoch)

    def test_branch_is_preferred_only_outside_the_release_window(self) -> None:
        rel = [self._candidate(2000)]
        self.assertTrue(branch_is_preferred(BranchInfo(available=True, epoch=2000), []))
        self.assertFalse(branch_is_preferred(BranchInfo(available=True, epoch=2000), rel))
        # Direct callers keep the historical strict comparison unless they opt
        # into a window.
        self.assertTrue(branch_is_preferred(BranchInfo(available=True, epoch=2001), rel))
        self.assertFalse(branch_is_preferred(BranchInfo(available=True, epoch=1999), rel))
        # R3255: five seconds is run-end ordering noise, not freshness.  Only
        # a branch beyond the window justifies the multi-GB clone.
        self.assertFalse(branch_is_preferred(BranchInfo(available=True, epoch=2005), rel, 120))
        self.assertFalse(branch_is_preferred(BranchInfo(available=True, epoch=2120), rel, 120))
        self.assertTrue(branch_is_preferred(BranchInfo(available=True, epoch=2121), rel, 120))
        self.assertFalse(branch_is_preferred(BranchInfo(available=False, epoch=9999), []))

    def test_release_is_chosen_inside_the_window(self) -> None:
        now = int(time.time())
        stage = self.tmp / "stage-env"
        stage.mkdir()
        with mock.patch(
            "snapshot.restore.probe_branch",
            return_value=BranchInfo(available=True, epoch=now - 5),
        ), mock.patch(
            "snapshot.restore.collect_env_candidates",
            return_value=[self._candidate(now - 10)],
        ), mock.patch(
            "snapshot.restore._stage_new_env", return_value=stage
        ), mock.patch(
            "snapshot.restore._apply_staged_env"
        ), mock.patch(
            "snapshot.restore.token_overlay_api"
        ), mock.patch(
            "snapshot.restore.guard_bridge_version"
        ), mock.patch(
            "snapshot.restore.defer_remove_tree"
        ), mock.patch(
            "snapshot.restore.seed_branch_tip"
        ) as seed_tip, mock.patch(
            "snapshot.restore._apply_branch_source"
        ) as branch_source:
            source = restore_env(self.cfg)
        self.assertIn("test", source)
        branch_source.assert_not_called()
        seed_tip.assert_called_once()

    def test_release_failure_falls_back_to_branch_inside_window(self) -> None:
        now = int(time.time())
        with mock.patch(
            "snapshot.restore.probe_branch",
            return_value=BranchInfo(available=True, epoch=now - 5),
        ), mock.patch(
            "snapshot.restore.collect_env_candidates",
            return_value=[self._candidate(now - 10)],
        ), mock.patch(
            "snapshot.restore._stage_new_env",
            side_effect=SnapshotError("network unavailable"),
        ), mock.patch(
            "snapshot.restore._apply_branch_source",
            return_value="env-sync (abc, age 1min)",
        ) as branch_source, mock.patch(
            "snapshot.restore.guard_bridge_version"
        ):
            self.assertEqual(restore_env(self.cfg), "env-sync (abc, age 1min)")
        branch_source.assert_called_once()

    def test_release_failure_does_not_fall_back_to_an_older_branch(self) -> None:
        now = int(time.time())
        with mock.patch(
            "snapshot.restore.probe_branch",
            return_value=BranchInfo(available=True, epoch=now - 20),
        ), mock.patch(
            "snapshot.restore.collect_env_candidates",
            return_value=[self._candidate(now - 10)],
        ), mock.patch(
            "snapshot.restore._stage_new_env",
            side_effect=SnapshotError("network unavailable"),
        ), mock.patch(
            "snapshot.restore._apply_branch_source"
        ) as branch_source:
            self.assertEqual(restore_env(self.cfg), "bootstrap")
        branch_source.assert_not_called()

    def test_release_integrity_failure_stays_fail_closed(self) -> None:
        now = int(time.time())
        with mock.patch(
            "snapshot.restore.probe_branch",
            return_value=BranchInfo(available=True, epoch=now - 5),
        ), mock.patch(
            "snapshot.restore.collect_env_candidates",
            return_value=[self._candidate(now - 10)],
        ), mock.patch(
            "snapshot.restore._stage_new_env",
            side_effect=IntegrityError("database is corrupt"),
        ), mock.patch(
            "snapshot.restore._apply_branch_source"
        ) as branch_source:
            with self.assertRaises(SnapshotError):
                restore_env(self.cfg)
        branch_source.assert_not_called()

    def test_unknown_branch_freshness_still_attempts_the_branch(self) -> None:
        unknown = BranchInfo(available=True, epoch=0, reason="probe unknown")
        now = int(time.time())
        # The old R2904 preflight only skipped a clone when the release was
        # provably not older.  An unknown probe must therefore try the branch
        # and allow the release as a fallback if that attempt fails.
        self.assertTrue(branch_is_preferred(unknown, [self._candidate(now)]))
        self.assertTrue(release_fallback_allowed(self.cfg, unknown, now))

    def test_release_fallback_refuses_a_newer_branch_unless_break_glass(self) -> None:
        branch = BranchInfo(available=True, epoch=2000)
        self.assertFalse(release_fallback_allowed(self.cfg, branch, 1999))
        self.assertTrue(release_fallback_allowed(self.cfg, branch, 2000))
        self.assertTrue(release_fallback_allowed(self.cfg, branch, 2001))
        with mock.patch.dict("os.environ", {"ENV_ALLOW_STALE_RELEASE": "1"}, clear=False):
            allowed = Config.from_env()
        self.assertTrue(release_fallback_allowed(allowed, branch, 1000))
        # No release at all: the fallback is the repository baseline, not an
        # older release, so it must not be blocked by the R2904 guard.
        self.assertTrue(release_fallback_allowed(self.cfg, branch, 0))
        self.assertTrue(release_fallback_allowed(self.cfg, BranchInfo(available=False), 0))

    def test_missing_branch_with_stale_release_fails_closed(self) -> None:
        now = int(time.time())
        self.assertEqual(release_epoch([self._candidate(now)]), now)
        assert_absence_not_stale(self.cfg, BranchInfo(available=False, reason="probe"), now)
        with self.assertRaises(Exception):
            assert_absence_not_stale(
                self.cfg, BranchInfo(available=False, reason="probe"), now - 3 * 86400
            )
        with mock.patch.dict("os.environ", {"ENV_ALLOW_STALE_RELEASE": "1"}, clear=False):
            allowed = Config.from_env()
        assert_absence_not_stale(
            allowed, BranchInfo(available=False, reason="probe"), now - 3 * 86400
        )

    def test_bridge_version_guard_blocks_a_newer_live_copy(self) -> None:
        code = self.sessions / "opencode/config/v2lib"
        code.mkdir(parents=True)
        (code / "version.ts").write_text('export const BRIDGE_VERSION = "r100";\n')
        live = self.home / ".config/opencode/v2lib"
        live.mkdir(parents=True)
        (live / "version.ts").write_text('export const BRIDGE_VERSION = "r101";\n')
        with self.assertRaises(Exception):
            guard_bridge_version(self.cfg)
        (live / "version.ts").write_text('export const BRIDGE_VERSION = "r100";\n')
        guard_bridge_version(self.cfg)

    def test_apply_staged_env_never_installs_host_runtime_state(self) -> None:
        # R3135: legacy env releases can contain service.json/locks/pty (they
        # predate the env-sync exclusions).  Applying them over a fresh host
        # makes the host fail its 5s self-check and shut down (R2739 incident).
        stage = self.tmp / "stage-env"
        home = stage / "home"
        volatile = {
            ".local/state/opencode/service.json": '{"pid":111}',
            ".local/state/opencode/locks/l": "stale-lock",
            ".local/state/opencode/pty/p1/sock": "stale-pty",
            ".config/opencode/service.json": '{"pid":222}',
        }
        for rel, text in volatile.items():
            path = home / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        keep = {
            ".config/opencode/tg-bots.json": '{"bots":[]}',
            ".opencode/keep.txt": "keep",
        }
        for rel, text in keep.items():
            path = home / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)

        _apply_staged_env(self.cfg, stage)

        for rel in volatile:
            self.assertFalse((self.home / rel).exists(), f"restored volatile {rel}")
        for rel, text in keep.items():
            self.assertEqual((self.home / rel).read_text(), text, rel)

    def test_malformed_target_index_entries_are_ignored(self) -> None:
        # R3093（D6）：entries_for_capture 现在只接受真正的 git 目标；
        # 这个夹具只关心畸形索引条目，给 alpha 一个 .git 以满足新前提。
        (self.cfg.targets_dir / "alpha" / ".git").mkdir(parents=True)
        index = {
            "snapshots": [
                None,
                "not-an-entry",
                {"dir": "alpha"},
                {"dir": "../escape"},
                {},
            ]
        }
        entries = entries_for_capture(self.cfg, index)
        self.assertEqual([entry["dir"] for entry in entries], ["alpha"])

    def test_corrupt_branch_without_release_fails_closed(self) -> None:
        now = int(time.time())
        with mock.patch(
            "snapshot.restore.probe_branch",
            return_value=BranchInfo(available=True, epoch=now),
        ), mock.patch(
            "snapshot.restore.collect_env_candidates", return_value=[]
        ), mock.patch(
            "snapshot.restore._apply_branch_source",
            side_effect=IntegrityError("database is corrupt"),
        ):
            with self.assertRaises(SnapshotError):
                restore_env(self.cfg)

    def test_unavailable_branch_without_release_bootstraps(self) -> None:
        now = int(time.time())
        with mock.patch(
            "snapshot.restore.probe_branch",
            return_value=BranchInfo(available=True, epoch=now),
        ), mock.patch(
            "snapshot.restore.collect_env_candidates", return_value=[]
        ), mock.patch(
            "snapshot.restore._apply_branch_source",
            side_effect=SnapshotError("network unavailable"),
        ):
            self.assertEqual(restore_env(self.cfg), "bootstrap")


class ConfigCompatibilityTest(unittest.TestCase):
    """Historical environment knobs must keep their documented meaning."""

    def _config(self, **extra: str) -> Config:
        base = {
            "HOME": "/tmp/snap-config-home",
            "SESSIONS_DIR": "/tmp/snap-config-sessions",
            "TARGETS_DIR": "/tmp/snap-config-targets",
            "SESSIONS_REPO": "fake/repo",
        }
        base.update(extra)
        with mock.patch.dict(os.environ, base, clear=True):
            return Config.from_env()

    def test_seed_can_be_disabled_with_the_old_switch(self) -> None:
        self.assertIsNone(self._config(ENV_SYNC_SEED="0").seed_dir)
        self.assertEqual(
            self._config(ENV_SYNC_SEED="1", ENV_SYNC_SEED_DIR="/tmp/my-seed").seed_dir,
            Path("/tmp/my-seed"),
        )

    def test_seed_origin_and_timeouts_keep_their_old_names(self) -> None:
        cfg = self._config(
            ENV_SYNC_SEED_ORIGIN="file:///tmp/seed-origin.git",
            ENV_SYNC_SEED_FETCH_TIMEOUT="17",
            ENV_SYNC_SEED_CLONE_TIMEOUT="23",
        )
        self.assertEqual(cfg.env_sync_origin, "file:///tmp/seed-origin.git")
        self.assertEqual(cfg.seed_fetch_timeout, 17.0)
        self.assertEqual(cfg.clone_timeout, 23.0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
