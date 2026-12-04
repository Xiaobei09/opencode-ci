"""Offline tests for the env-sync source adapter.

These cover the paths that used to be inline shell in restore-env.sh: applying
a payload, protecting local credentials, clearing stale SQLite sidecars, token
rescue and the hardlinked seed cache.
"""

from __future__ import annotations

import json
import os
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot import envsync  # noqa: E402
from snapshot.config import Config  # noqa: E402
from snapshot.envsync import BranchInfo, apply, probe, seed_after_apply, seed_branch_tip, token_overlay  # noqa: E402
from snapshot.util import SnapshotError  # noqa: E402


def _run(cmd, *, cwd=None, check=True):
    return subprocess.run(
        [str(x) for x in cmd],
        cwd=str(cwd) if cwd else None,
        capture_output=True,
        text=True,
        timeout=120,
        check=check,
    )


def _git(repo: Path, *args: str, check: bool = True):
    return _run(["git", "-C", repo, *args], check=check)


class EnvSyncTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-envsync-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = self.tmp / "home"
        self.sessions = self.tmp / "sessions"
        self.targets = self.tmp / "targets"
        self.state = self.tmp / "state"
        for path in (self.home, self.sessions, self.targets, self.state):
            path.mkdir(parents=True, exist_ok=True)
        self.env = {
            "HOME": str(self.home),
            "SESSIONS_DIR": str(self.sessions),
            "TARGETS_DIR": str(self.targets),
            "SNAPSHOT_STATE_DIR": str(self.state),
            "ENV_SNAPSHOT_ALLOW_PUBLIC": "1",
            "SESSIONS_REPO": "fake/repo",
            "SNAPSHOT_DISABLE_ENV_SYNC": "1",
        }
        with mock.patch.dict(os.environ, self.env, clear=False):
            self.cfg = Config.from_env()

    # ---------------------------------------------------------------- fixtures
    def _db(self, path: Path, table: str, value: str) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        conn = sqlite3.connect(str(path))
        try:
            conn.execute(f"CREATE TABLE {table} (x TEXT)")
            conn.execute(f"INSERT INTO {table} VALUES (?)", (value,))
            conn.commit()
        finally:
            conn.close()

    def _branch(self, *, epoch: int | None = None, db_format: str = "raw") -> Path:
        branch = self.tmp / "branch"
        payload = branch / "payload"
        (payload / ".config/opencode/v2lib").mkdir(parents=True)
        (payload / ".config/opencode/v2lib/version.ts").write_text(
            'export const BRIDGE_VERSION = "r100";\n'
        )
        (payload / ".config/opencode/notes.json").write_text('{"fresh": true}\n')
        db = payload / ".local/share/opencode/opencode.db"
        self._db(db, "fresh_messages", "from-branch")
        manifest = {
            "schema": 1,
            "epoch": int(epoch if epoch is not None else time.time()),
            "db_format": db_format,
            "db_bytes": db.stat().st_size,
        }
        (branch / "env-sync.json").write_text(json.dumps(manifest) + "\n")
        return branch

    # ------------------------------------------------------------------ tests
    def test_apply_restores_state_and_protects_local_credentials(self) -> None:
        branch = self._branch()
        live_db = self.home / ".local/share/opencode/opencode.db"
        self._db(live_db, "old_messages", "from-live")
        (live_db.parent / "opencode.db-wal").write_bytes(b"stale wal")
        (live_db.parent / "opencode.db-shm").write_bytes(b"stale shm")
        protected = {
            ".ssh/id_ed25519": "live ssh key\n",
            ".config/gh/hosts.yml": "live gh auth\n",
            ".gitconfig": "live gitconfig\n",
            ".git-credentials": "live credentials\n",
            "work/live.txt": "live worktree\n",
        }
        for rel, text in protected.items():
            path = self.home / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        # The branch tries to replace each protected path; none may win.
        for rel in protected:
            path = branch / "payload" / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("branch value that must not be applied\n")

        info = apply(self.cfg, branch, BranchInfo(available=True, commit="a" * 40))
        self.assertTrue(info.available)
        self.assertEqual(
            (self.home / ".config/opencode/v2lib/version.ts").read_text(),
            'export const BRIDGE_VERSION = "r100";\n',
        )
        conn = sqlite3.connect(str(live_db))
        try:
            self.assertEqual(
                conn.execute("SELECT x FROM fresh_messages").fetchone()[0], "from-branch"
            )
        finally:
            conn.close()
        self.assertFalse(Path(str(live_db) + "-wal").exists())
        self.assertFalse(Path(str(live_db) + "-shm").exists())
        for rel, text in protected.items():
            self.assertEqual((self.home / rel).read_text(), text, rel)

    def test_apply_refuses_a_stale_manifest_epoch(self) -> None:
        branch = self._branch(epoch=int(time.time()) - 3 * 86400)
        with self.assertRaises(SnapshotError):
            apply(self.cfg, branch, BranchInfo(available=True, commit="b" * 40))

    def test_chunked_db_is_reconstructed_and_verified(self) -> None:
        branch = self._branch()
        payload_db = branch / "payload/.local/share/opencode/opencode.db"
        raw = payload_db.read_bytes()
        payload_db.unlink()
        chunks = []
        for index in range(3):
            chunk = payload_db.with_name(f"opencode.db.{index:02d}.part")
            chunk.write_bytes(raw[index::3])
            chunks.append(chunk)
        data = b"".join(chunk.read_bytes() for chunk in chunks)
        # The test split above is interleaved, not contiguous.  Rewrite with
        # real consecutive chunks so concatenation reproduces the database.
        for chunk in chunks:
            chunk.unlink()
        size = max(1, len(raw) // 3)
        slices = [raw[:size], raw[size : 2 * size], raw[2 * size :]]
        for index, block in enumerate(slices):
            (payload_db.with_name(f"opencode.db.{index:02d}.part")).write_bytes(block)
        manifest = json.loads((branch / "env-sync.json").read_text())
        manifest["db_format"] = "chunks"
        manifest["db_bytes"] = len(raw)
        (branch / "env-sync.json").write_text(json.dumps(manifest) + "\n")

        apply(self.cfg, branch, BranchInfo(available=True, commit="c" * 40))
        live = self.home / ".local/share/opencode/opencode.db"
        conn = sqlite3.connect(str(live))
        try:
            self.assertEqual(conn.execute("SELECT x FROM fresh_messages").fetchone()[0], "from-branch")
        finally:
            conn.close()
        self.assertFalse(list(live.parent.glob("opencode.db.[0-9]*.part")))

    def test_zstd_chunked_db_is_reconstructed_and_verified(self) -> None:
        """R3202: per-chunk zstd frames concatenate back to the exact DB."""
        if shutil.which("zstd") is None:
            self.skipTest("zstd not installed")
        branch = self._branch()
        payload_db = branch / "payload/.local/share/opencode/opencode.db"
        raw = payload_db.read_bytes()
        payload_db.unlink()
        size = max(1, len(raw) // 3)
        slices = [raw[:size], raw[size : 2 * size], raw[2 * size :]]
        for index, block in enumerate(slices):
            chunk = payload_db.with_name(f"opencode.db.{index:02d}.part.zst")
            proc = subprocess.run(
                ["zstd", "-3", "-q", "-c"],
                input=block,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            chunk.write_bytes(proc.stdout)
        manifest = json.loads((branch / "env-sync.json").read_text())
        manifest["db_format"] = "chunks-zstd"
        manifest["db_bytes"] = len(raw)
        (branch / "env-sync.json").write_text(json.dumps(manifest) + "\n")

        apply(self.cfg, branch, BranchInfo(available=True, commit="d" * 40))
        live = self.home / ".local/share/opencode/opencode.db"
        self.assertEqual(live.read_bytes(), raw)
        conn = sqlite3.connect(str(live))
        try:
            self.assertEqual(conn.execute("SELECT x FROM fresh_messages").fetchone()[0], "from-branch")
        finally:
            conn.close()
        self.assertFalse(list(live.parent.glob("opencode.db.[0-9]*.part*")))

    def test_multidigit_zstd_chunks_are_reconstructed_and_removed(self) -> None:
        """R3206: 5-digit/1MiB chunk names restore and never leak into $HOME."""
        if shutil.which("zstd") is None:
            self.skipTest("zstd not installed")
        branch = self._branch()
        payload_db = branch / "payload/.local/share/opencode/opencode.db"
        raw = payload_db.read_bytes()
        payload_db.unlink()
        count = 12
        size = max(1, (len(raw) + count - 1) // count)
        written = 0
        for index in range(count):
            block = raw[index * size : (index + 1) * size]
            if not block:
                break
            chunk = payload_db.with_name(f"opencode.db.{index:05d}.part.zst")
            proc = subprocess.run(
                ["zstd", "-3", "-q", "-c"],
                input=block,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            chunk.write_bytes(proc.stdout)
            written += 1
        self.assertGreater(written, 1)
        manifest = json.loads((branch / "env-sync.json").read_text())
        manifest["db_format"] = "chunks-zstd"
        manifest["db_bytes"] = len(raw)
        (branch / "env-sync.json").write_text(json.dumps(manifest) + "\n")

        apply(self.cfg, branch, BranchInfo(available=True, commit="f" * 40))
        live = self.home / ".local/share/opencode/opencode.db"
        self.assertEqual(live.read_bytes(), raw)
        # The representation must not survive into the restored $HOME.
        self.assertFalse(list(live.parent.glob("opencode.db.[0-9]*.part*")))

    def test_chunks_zstd_without_chunks_fails_closed(self) -> None:
        branch = self._branch()
        payload_db = branch / "payload/.local/share/opencode/opencode.db"
        payload_db.unlink()
        manifest = json.loads((branch / "env-sync.json").read_text())
        manifest["db_format"] = "chunks-zstd"
        manifest["db_bytes"] = 123
        (branch / "env-sync.json").write_text(json.dumps(manifest) + "\n")
        with self.assertRaises(SnapshotError):
            apply(self.cfg, branch, BranchInfo(available=True, commit="e" * 40))

    def test_token_overlay_fills_gaps_without_overwriting(self) -> None:
        branch = self._branch()
        payload = branch / "payload"
        (payload / ".opencode").mkdir(parents=True)
        (payload / ".opencode/tg.env").write_text("TG_BOT_TOKEN=branch-primary\n")
        (payload / ".config/opencode/tg-bot3.env").write_text("TG_BOT_TOKEN=branch-bot3\n")
        (payload / ".config/opencode/tg-random.env").write_text("TG_BOT_TOKEN=ignored\n")
        primary = self.home / ".opencode/tg.env"
        primary.parent.mkdir(parents=True, exist_ok=True)
        primary.write_text("TG_BOT_TOKEN=live-primary\n")
        added = token_overlay(self.cfg, branch)
        self.assertEqual(added, 1)
        self.assertEqual(primary.read_text(), "TG_BOT_TOKEN=live-primary\n")
        bot3 = self.home / ".config/opencode/tg-bot3.env"
        self.assertEqual(bot3.read_text(), "TG_BOT_TOKEN=branch-bot3\n")
        self.assertEqual(stat.S_IMODE(bot3.stat().st_mode), 0o600)
        self.assertFalse((self.home / ".config/opencode/tg-random.env").exists())

    def test_seed_after_apply_moves_git_and_manifest(self) -> None:
        branch = self._branch()
        (branch / ".git/objects").mkdir(parents=True)
        (branch / ".git/HEAD").write_text("ref: refs/heads/env-sync\n")
        with mock.patch.dict(os.environ, dict(self.env, ENV_SYNC_SEED_DIR=str(self.tmp / "seed")), clear=False):
            cfg = Config.from_env()
        seed_after_apply(cfg, branch)
        self.assertFalse((branch / ".git").exists())
        self.assertTrue((self.tmp / "seed/.git/HEAD").is_file())
        self.assertTrue((self.tmp / "seed/env-sync.json").is_file())

    def _seed_origin(self) -> tuple[Path, Path, str]:
        origin = self.tmp / "origin.git"
        _run(["git", "init", "-q", "--bare", "-b", "env-sync", origin])
        _git(origin, "config", "uploadpack.allowFilter", "true")
        _git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
        src = self.tmp / "src"
        _run(["git", "init", "-q", "-b", "env-sync", src])
        _git(src, "config", "user.email", "t@example.invalid")
        _git(src, "config", "user.name", "t")
        (src / "payload").mkdir()
        (src / "payload/keep.txt").write_text("keep\n")
        (src / "payload/big.bin").write_bytes(b"x" * 200_000)
        _git(src, "add", "-A")
        _git(src, "commit", "-qm", "root")
        _git(src, "remote", "add", "origin", str(origin))
        _git(src, "push", "-q", "origin", "env-sync")
        return origin, src, _git(src, "rev-parse", "HEAD").stdout.strip()

    def test_seed_branch_tip_enables_a_fast_forward_push(self) -> None:
        origin, src, tip = self._seed_origin()
        seed = self.tmp / "seed"
        with mock.patch.dict(
            os.environ,
            dict(self.env, ENV_SYNC_SEED_DIR=str(seed), ENV_SYNC_ORIGIN=str(origin)),
            clear=False,
        ):
            cfg = Config.from_env()
        self.assertTrue(seed_branch_tip(cfg, BranchInfo(available=True, commit=tip), timeout=30))
        self.assertTrue((seed / ".git").is_dir())
        self.assertEqual(_git(seed, "rev-parse", "refs/heads/env-sync").stdout.strip(), tip)
        # No checkout: the bridge rsyncs the payload from $HOME afterwards.
        self.assertFalse((seed / "payload").exists())

        shutil.copytree(src / "payload", seed / "payload")
        (seed / "payload/keep.txt").write_text("keep changed\n")
        _git(seed, "config", "user.email", "t@example.invalid")
        _git(seed, "config", "user.name", "t")
        _git(seed, "add", "-A", "-f", "--", "payload")
        tree = _git(seed, "write-tree").stdout.strip()
        commit = _git(seed, "commit-tree", tree, "-p", tip, "-m", "delta").stdout.strip()
        _git(seed, "update-ref", "refs/heads/env-sync", commit)
        _git(seed, "push", "-q", "-f", "origin", "refs/heads/env-sync:refs/heads/env-sync")

        self.assertEqual(_git(origin, "rev-parse", "env-sync").stdout.strip(), commit)
        self.assertEqual(_git(origin, "rev-parse", "env-sync^").stdout.strip(), tip)
        # Only the changed blob/tree/commit may be pushed; the unchanged
        # 200KB blob must not appear in the delta.
        big_blob = _git(src, "rev-parse", "HEAD:payload/big.bin").stdout.strip()
        delta = _git(origin, "rev-list", "--objects", f"{tip}..{commit}").stdout
        self.assertNotIn(big_blob, delta)
        self.assertIn("payload/keep.txt", delta)

    def test_seed_branch_tip_is_fail_open(self) -> None:
        seed = self.tmp / "seed"
        with mock.patch.dict(
            os.environ,
            dict(
                self.env,
                ENV_SYNC_SEED_DIR=str(seed),
                ENV_SYNC_ORIGIN=str(self.tmp / "does-not-exist.git"),
            ),
            clear=False,
        ):
            cfg = Config.from_env()
        self.assertFalse(seed_branch_tip(cfg, BranchInfo(available=True, commit="a" * 40), timeout=5))
        self.assertFalse((seed / ".git").exists())
        with mock.patch.object(envsync, "_seed_branch_tip", side_effect=RuntimeError("boom")):
            self.assertFalse(
                seed_branch_tip(cfg, BranchInfo(available=True, commit="a" * 40), timeout=5)
            )

    def test_seed_branch_tip_leaves_an_existing_parent(self) -> None:
        origin, src, tip = self._seed_origin()
        seed = self.tmp / "seed"
        _run(["git", "clone", "-q", "-b", "env-sync", origin, seed])
        before = _git(seed, "rev-parse", "refs/heads/env-sync").stdout.strip()
        with mock.patch.dict(
            os.environ,
            dict(self.env, ENV_SYNC_SEED_DIR=str(seed), ENV_SYNC_ORIGIN=str(origin)),
            clear=False,
        ):
            cfg = Config.from_env()
        self.assertFalse(seed_branch_tip(cfg, BranchInfo(available=True, commit=tip), timeout=5))
        self.assertEqual(_git(seed, "rev-parse", "refs/heads/env-sync").stdout.strip(), before)

    def test_seed_branch_tip_skips_when_no_branch_exists(self) -> None:
        seed = self.tmp / "seed"
        with mock.patch.dict(
            os.environ,
            dict(self.env, ENV_SYNC_SEED_DIR=str(seed)),
            clear=False,
        ):
            cfg = Config.from_env()
        self.assertFalse(seed_branch_tip(cfg, BranchInfo(available=False, commit=""), timeout=5))
        self.assertFalse((seed / ".git").exists())

    def test_prepare_uses_a_hardlinked_seed(self) -> None:
        origin = self.tmp / "origin.git"
        _run(["git", "init", "-q", "--bare", "-b", "env-sync", origin])
        work = self.tmp / "work"
        _run(["git", "init", "-q", "-b", "env-sync", work])
        _git(work, "config", "user.email", "t@example.invalid")
        _git(work, "config", "user.name", "t")
        (work / "payload/.config/opencode").mkdir(parents=True)
        (work / "payload/.config/opencode/app.json").write_text("{}\n")
        (work / "env-sync.json").write_text('{"epoch": 1}\n')
        _git(work, "add", "-A")
        _git(work, "commit", "-qm", "seed")
        _git(work, "remote", "add", "origin", str(origin))
        _git(work, "push", "-q", "-u", "origin", "env-sync")
        seed = self.tmp / "seed"
        _run(["git", "clone", "-q", "-b", "env-sync", origin, seed])
        # Simulate the historical quarantine that the bridge used to commit.
        (seed / ".git.invalid-old").mkdir()
        (seed / ".git.invalid-old/junk").write_bytes(b"x")

        with mock.patch.dict(
            os.environ,
            dict(
                self.env,
                ENV_SYNC_SEED_DIR=str(seed),
                ENV_SYNC_ORIGIN=str(origin),
            ),
            clear=False,
        ):
            cfg = Config.from_env()
        info = BranchInfo(available=True, epoch=int(time.time()), commit="d" * 40)
        with mock.patch.object(envsync, "probe", return_value=info):
            dest, got = envsync.prepare(cfg)
        self.assertEqual(got.commit, info.commit)
        payload = dest / "payload/.config/opencode/app.json"
        self.assertTrue(payload.is_file())
        self.assertEqual(payload.stat().st_ino, (seed / "payload/.config/opencode/app.json").stat().st_ino)
        # The stale quarantine inside the worktree must be gone.
        self.assertFalse((seed / ".git.invalid-old").exists())
        # Cleanup must not touch the seed itself.
        shutil.rmtree(dest, ignore_errors=True)
        self.assertTrue((seed / "payload/.config/opencode/app.json").is_file())

    def test_corrupt_seed_is_quarantined_outside_the_worktree(self) -> None:
        seed = self.tmp / "seed"
        (seed / ".git").mkdir(parents=True)
        (seed / ".git/HEAD").write_text("garbage\n")
        with mock.patch.dict(os.environ, dict(self.env, ENV_SYNC_SEED_DIR=str(seed)), clear=False):
            cfg = Config.from_env()
        envsync._quarantine_seed(cfg)
        self.assertFalse((seed / ".git").exists())
        # The bridge stages top-level worktree files with `git add -A`; a
        # quarantine inside the seed would be committed to env-sync.
        self.assertEqual(list(seed.glob(".git.invalid-*")), [])
        self.assertEqual(len(list(self.tmp.glob("seed.git.invalid-*"))), 1)

    def test_clone_timeout_defaults_leave_headroom(self) -> None:
        with mock.patch.dict(
            os.environ,
            dict(
                self.env,
                ENV_SYNC_CLONE_TIMEOUT="",
                ENV_SYNC_SEED_CLONE_TIMEOUT="",
                ENV_SYNC_SEED_FETCH_TIMEOUT="",
            ),
            clear=False,
        ):
            cfg = Config.from_env()
        # 180s was the old default; a healthy clone already took 166s, so a
        # slightly larger branch failed the whole restore.
        self.assertEqual(cfg.clone_timeout, 300.0)
        self.assertEqual(cfg.seed_fetch_timeout, 60.0)
        self.assertEqual(cfg.restore_env_deadline, 720.0)


class ProbeContractTest(unittest.TestCase):
    """R2969（D2）：probe 对非典型 gh 错误形状的分类必须固定。

    未知/网络错误仍尝试 branch 且允许 release 回退；明确的 404 / 非对象响应
    才禁用 branch。日期不可解析同样只降级为 freshness unknown，不能把 branch
    当成不存在而用旧 release 覆盖新环境。
    """

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-probe-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        env = {
            "HOME": str(self.tmp),
            "SNAPSHOT_STATE_DIR": str(self.tmp / "state"),
            "SESSIONS_REPO": "fake/repo",
            "SNAPSHOT_DISABLE_ENV_SYNC": "0",
        }
        with mock.patch.dict(os.environ, env, clear=False):
            self.cfg = Config.from_env()
        self.assertTrue(self.cfg.env_sync_enabled)

    def test_404_disables_branch(self) -> None:
        with mock.patch.object(envsync, "gh_json", side_effect=RuntimeError("404 Not Found")):
            info = probe(self.cfg)
        self.assertFalse(info.available)
        self.assertIn("branch missing", info.reason)

    def test_network_unknown_keeps_branch_available(self) -> None:
        with mock.patch.object(envsync, "gh_json", side_effect=RuntimeError("network timeout")):
            info = probe(self.cfg)
        self.assertTrue(info.available)
        self.assertEqual(info.epoch, 0)
        self.assertIn("probe unknown", info.reason)

    def test_command_not_found_keeps_branch_available(self) -> None:
        # R3087（D2）：gh 未安装时 git clone 仍可能成功，不能把探测失败
        # 当成 branch 不存在；否则会用旧 release 覆盖更新的 env-sync。
        with mock.patch.object(
            envsync, "gh_json", side_effect=SnapshotError("command not found: gh")
        ):
            info = probe(self.cfg)
        self.assertTrue(info.available)
        self.assertEqual(info.epoch, 0)
        self.assertIn("probe unknown", info.reason)

    def test_lowercase_not_found_is_unknown_not_missing(self) -> None:
        # 小写 "not found" 不是 GitHub 的 404 形状；只有 "404"/"Not Found"
        # 才禁用 branch。helper 缺失等错误仍按 unknown 尝试 branch。
        with mock.patch.object(
            envsync, "gh_json", side_effect=SnapshotError("helper not found")
        ):
            info = probe(self.cfg)
        self.assertTrue(info.available)
        self.assertEqual(info.epoch, 0)
        self.assertIn("probe unknown", info.reason)

    def test_unparsable_date_keeps_branch_available(self) -> None:
        with mock.patch.object(
            envsync, "gh_json", return_value={"sha": "a" * 40, "date": "not-a-date"}
        ):
            info = probe(self.cfg)
        self.assertTrue(info.available)
        self.assertEqual(info.commit, "a" * 40)
        self.assertIn("freshness unknown", info.reason)

    def test_empty_object_disables_branch(self) -> None:
        with mock.patch.object(envsync, "gh_json", return_value={"date": "2026-01-01T00:00:00Z"}):
            info = probe(self.cfg)
        self.assertFalse(info.available)
        self.assertIn("branch missing", info.reason)


if __name__ == "__main__":
    unittest.main(verbosity=2)
