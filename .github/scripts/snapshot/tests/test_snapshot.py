"""Offline end-to-end tests for snapshot v3.

Everything runs against a fake `gh` and local temporary directories.  The tests
exercise the real CLI, archives, checksums, SQLite handling, staging and atomic
swaps, so a regression in the transport fails here instead of in CI.
"""

from __future__ import annotations

import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot import store  # noqa: E402
from snapshot.manifest import Manifest, manifest_asset_name  # noqa: E402
from snapshot.retention import prune_repo_bundles  # noqa: E402
from snapshot.target_refs import plan_refs  # noqa: E402

CLI = SCRIPTS / "snapshotctl.py"
FAKE_GH = Path(__file__).resolve().parent / "fake_gh.py"


def _run(cmd, *, cwd=None, env=None, check=True):
    proc = subprocess.run(
        [str(x) for x in cmd],
        cwd=str(cwd) if cwd else None,
        env=env,
        capture_output=True,
        text=True,
        timeout=180,
    )
    if check and proc.returncode != 0:
        raise AssertionError(
            f"command failed rc={proc.returncode}: {cmd}\n"
            f"stdout:\n{proc.stdout[-4000:]}\nstderr:\n{proc.stderr[-4000:]}"
        )
    return proc


def _git(repo: Path, *args: str, check: bool = True):
    return _run(["git", "-C", repo, *args], check=check)


class SnapshotFlowTest(unittest.TestCase):
    maxDiff = None

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = self.tmp / "home"
        self.sessions = self.tmp / "sessions"
        self.targets = self.tmp / "targets"
        self.state = self.tmp / "state"
        self.fake_state = self.tmp / "fake-gh"
        self.workspace = self.tmp / "workspace"
        self.runner_temp = self.tmp / "runner"
        self.bin = self.tmp / "bin"
        for path in (
            self.home,
            self.sessions,
            self.targets,
            self.state,
            self.fake_state,
            self.workspace,
            self.runner_temp,
            self.bin,
        ):
            path.mkdir(parents=True, exist_ok=True)
        shutil.copy2(FAKE_GH, self.bin / "gh")
        (self.bin / "gh").chmod(0o755)
        self._make_home(self.home)
        self._make_sessions()
        self._make_targets()
        self.env = os.environ.copy()
        self.env.update(
            {
                "PATH": f"{self.bin}:{os.environ.get('PATH', '')}",
                "HOME": str(self.home),
                "SESSIONS_DIR": str(self.sessions),
                "TARGETS_DIR": str(self.targets),
                "SESSIONS_REPO": "fake/repo",
                "FAKE_GH_STATE": str(self.fake_state),
                "FAKE_GH_PRIVATE": "1",
                "ENV_SNAPSHOT_ALLOW_PUBLIC": "1",
                "SNAPSHOT_DISABLE_ENV_SYNC": "1",
                "SNAPSHOT_STATE_DIR": str(self.state),
                "RUNNER_TEMP": str(self.runner_temp),
                "GITHUB_WORKSPACE": str(self.workspace),
                "SPLIT_SIZE": "2k",
                # The workflow exports SNAPSHOT_ENV_FULL_CAPTURE=always for the
                # production tail.  Tests must not inherit it: the carry/repack
                # cases below assert the `auto` policy, and inheriting `always`
                # silently turns every second publish into a full pack.
                "SNAPSHOT_ENV_FULL_CAPTURE": "auto",
                "SNAPSHOT_ENV_PACK_INTERVAL_HOURS": "12",
                "SNAPSHOT_KEEP_GENERATIONS": "2",
                "SNAPSHOT_PRUNE_GRACE_HOURS": "0",
                "GITHUB_RUN_ID": "4242",
                "GITHUB_RUN_ATTEMPT": "1",
                "GITHUB_SHA": "deadbeef",
                "GITHUB_REF_NAME": "main",
            }
        )

    # ---------------------------------------------------------------- fixtures
    def _make_home(self, home: Path) -> None:
        (home / ".config/opencode/v2lib").mkdir(parents=True)
        (home / ".config/opencode/v2lib/version.ts").write_text(
            'export const BRIDGE_VERSION = "r100";\n'
        )
        (home / ".config/opencode/tg-bots.json").write_text('{"bots": []}\n')
        (home / "notes.txt").write_text("state from the previous run\n")
        db_dir = home / ".local/share/opencode"
        db_dir.mkdir(parents=True)
        conn = sqlite3.connect(str(db_dir / "opencode.db"))
        conn.execute("CREATE TABLE messages (id INTEGER PRIMARY KEY, body BLOB)")
        # Random bytes keep the archive above SPLIT_SIZE even after zstd.
        conn.execute("INSERT INTO messages(body) VALUES (?)", (os.urandom(20000),))
        conn.commit()
        conn.close()

    def _make_sessions(self) -> None:
        for name in ("state", "tasks", "sessions"):
            folder = self.sessions / name
            folder.mkdir(parents=True)
            (folder / "item.json").write_text(json.dumps({"name": name}) + "\n")
        (self.sessions / "loop-state.md").write_text("loop state\n")
        code = self.sessions / "opencode/config/v2lib"
        code.mkdir(parents=True)
        (code / "version.ts").write_text('export const BRIDGE_VERSION = "r100";\n')

    def _git_repo(self, path: Path, *, remote: Path | None = None) -> str:
        if remote is None:
            _run(["git", "init", "-q", "-b", "main", path])
        else:
            _run(["git", "init", "-q", "--bare", remote])
            _run(["git", "clone", "-q", str(remote), str(path)])
        _git(path, "config", "user.email", "test@example.invalid")
        _git(path, "config", "user.name", "snapshot test")
        (path / "tracked.txt").write_text("hello\n")
        (path / "big.txt").write_text("y" * 30000)
        _git(path, "add", "-A")
        _git(path, "commit", "-qm", "initial")
        if remote is not None:
            _git(path, "push", "-q", "-u", "origin", "HEAD")
        return _git(path, "rev-parse", "HEAD").stdout.strip()

    def _make_targets(self) -> None:
        alpha = self.targets / "alpha"
        self.alpha_commit = self._git_repo(alpha)
        (alpha / "untracked.txt").write_text("alpha untracked\n")
        beta_remote = self.tmp / "beta-origin.git"
        beta = self.targets / "beta"
        self.beta_commit = self._git_repo(beta, remote=beta_remote)
        (beta / "untracked.txt").write_text("beta untracked\n")

    # --------------------------------------------------------------- utilities
    def run_cli(self, *args: str, extra_env: dict[str, str] | None = None):
        env = dict(self.env)
        if extra_env:
            env.update(extra_env)
        return _run([sys.executable, CLI, *args], cwd=self.tmp, env=env, check=False)

    def _add_local_branch(self, repo: Path, name: str = "keep-local") -> str:
        branch = _git(repo, "symbolic-ref", "--short", "HEAD").stdout.strip()
        _git(repo, "checkout", "-q", "-b", name)
        (repo / f"{name}.txt").write_text("local\n", encoding="utf-8")
        _git(repo, "add", f"{name}.txt")
        _git(repo, "commit", "-qm", "local only")
        sha = _git(repo, "rev-parse", "HEAD").stdout.strip()
        _git(repo, "checkout", "-q", branch)
        return sha

    def assets(self) -> list[Path]:
        return [
            p
            for p in (self.fake_state / "assets/fake__repo/env").glob("*")
            if p.is_file()
        ]

    def manifests(self) -> list[dict]:
        out = []
        for path in self.assets():
            if path.name.startswith("snapshot.") and path.name.endswith(".json"):
                out.append(json.loads(path.read_text(encoding="utf-8")))
        out.sort(key=lambda m: (m["created_at"], m["generation"]), reverse=True)
        return out

    def publish(self, *extra: str, extra_env: dict[str, str] | None = None):
        proc = self.run_cli("save-workspace", extra_env=extra_env)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        proc = self.run_cli("snapshot", *extra, extra_env=extra_env)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        return proc

    # ------------------------------------------------------------------- tests
    def test_publish_and_restore(self) -> None:
        proc = self.publish()
        text = proc.stdout + proc.stderr
        self.assertIn("published generation", text)
        # R3236: the home/db/records objects are uploaded while the remaining
        # sections are still being packed, and publish() must not send them a
        # second time.
        self.assertIn("preuploaded", text)
        self.assertIn("object already preuploaded", text)
        # R3246: targets are packed last, so their pages must also go through
        # the background upload instead of publish()'s synchronous tail.
        preuploaded = [
            line for line in text.splitlines() if "object already preuploaded:" in line
        ]
        self.assertTrue(
            any(".targets." in line for line in preuploaded),
            "targets were not preuploaded:\n" + "\n".join(preuploaded),
        )
        manifests = self.manifests()
        self.assertEqual(len(manifests), 1, manifests)
        manifest = manifests[0]
        self.assertEqual(manifest["schema"], 3)
        for section in ("env", "env_db", "targets", "records"):
            self.assertIn(section, manifest)
            self.assertGreaterEqual(len(manifest[section]["parts"]), 1, section)
        # SPLIT_SIZE=2k must have produced multiple objects for the database,
        # home, targets and records.
        self.assertGreater(len(manifest["env_db"]["parts"]), 1)
        self.assertGreater(len(manifest["targets"]["parts"]), 1)

        # Restore into a pristine HOME and a pristine TARGETS_DIR.
        restored_home = self.tmp / "restored-home"
        restored_targets = self.tmp / "restored-targets"
        restored_home.mkdir()
        restored_targets.mkdir()
        restore_env = dict(self.env)
        restore_env["HOME"] = str(restored_home)
        restore_env["TARGETS_DIR"] = str(restored_targets)
        proc = _run([sys.executable, CLI, "restore-env"], cwd=self.tmp, env=restore_env, check=False)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(
            (restored_home / "notes.txt").read_text(), "state from the previous run\n"
        )
        self.assertTrue((restored_home / ".config/opencode/v2lib/version.ts").is_file())
        db = restored_home / ".local/share/opencode/opencode.db"
        self.assertTrue(db.is_file())
        conn = sqlite3.connect(str(db))
        try:
            self.assertEqual(conn.execute("SELECT length(body) FROM messages").fetchone()[0], 20000)
            self.assertEqual(conn.execute("PRAGMA quick_check").fetchone()[0], "ok")
        finally:
            conn.close()
        self.assertFalse(Path(str(db) + "-wal").exists())

        # R3225: exercise the real fetch-asset handshake for the records and
        # targets restore.  Without the script the restorer silently uses the
        # exact-download fallback and the streaming path stays untested.
        scripts = self.workspace / ".github/scripts"
        scripts.mkdir(parents=True, exist_ok=True)
        shutil.copy2(SCRIPTS / "fetch-asset.sh", scripts / "fetch-asset.sh")
        proc = _run([sys.executable, CLI, "restore-targets"], cwd=self.tmp, env=restore_env, check=False)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        restore_out = proc.stdout + proc.stderr
        self.assertIn("streaming extract", restore_out)
        self.assertNotIn("retrying download then extract", restore_out)
        alpha = restored_targets / "alpha"
        beta = restored_targets / "beta"
        self.assertEqual((alpha / "untracked.txt").read_text(), "alpha untracked\n")
        self.assertEqual(_git(alpha, "rev-parse", "HEAD").stdout.strip(), self.alpha_commit)
        self.assertTrue((alpha / ".git").is_dir())
        self.assertEqual((beta / "untracked.txt").read_text(), "beta untracked\n")
        self.assertTrue((beta / ".git").is_dir())
        self.assertEqual(_git(beta, "rev-parse", "HEAD").stdout.strip(), self.beta_commit)
        restored_index = json.loads(
            (self.sessions / "workspace-snapshots/index.json").read_text(encoding="utf-8")
        )
        self.assertEqual({e["dir"] for e in restored_index["snapshots"]}, {"alpha", "beta"})

    def _make_rollover_request(self, sid: str = "ses_testrollover") -> Path:
        folder = self.home / ".config/opencode/rollover-requests"
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / f"{sid}.json"
        path.write_text(
            json.dumps({"sid": sid, "ts": int(time.time() * 1000)}),
            encoding="utf-8",
        )
        return path

    def test_always_mode_overlaps_env_sync_with_capture(self) -> None:
        # R3238: the run-end push must not serialise in front of the local
        # pack.  The fake bridge script only succeeds if the build directory
        # appears while it is still running; a sequential sync would time out
        # and leave env_source at "live-home".
        self._make_rollover_request()
        script = self.sessions / "opencode/config/scripts/env-sync.sh"
        script.parent.mkdir(parents=True)
        marker = self.state / "sync-saw-build"
        script.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            "for _ in $(seq 1 100); do\n"
            f"  if compgen -G '{self.state}/build-*' >/dev/null; then\n"
            f"    touch '{marker}'\n"
            "    exit 0\n"
            "  fi\n"
            "  sleep 0.1\n"
            "done\n"
            "echo 'capture never started' >&2\n"
            "exit 1\n",
            encoding="utf-8",
        )

        proc = self.publish(
            extra_env={
                "SNAPSHOT_ENV_FULL_CAPTURE": "always",
                "SNAPSHOT_DISABLE_ENV_SYNC": "0",
            }
        )
        text = proc.stdout + proc.stderr
        self.assertIn("run-end env-sync ok", text)
        self.assertTrue(marker.is_file(), text)
        newest = self.manifests()[0]
        self.assertEqual(newest["sources"]["env"], "live-home-after-sync")

    def test_always_mode_skips_env_sync_without_rollover_request(self) -> None:
        # R3257: the release env is packed from $HOME on every `always`
        # round, so the branch push is redundant unless a rollover request
        # is waiting for its only durable carrier.
        script = self.sessions / "opencode/config/scripts/env-sync.sh"
        script.parent.mkdir(parents=True)
        called = self.state / "env-sync-called"
        script.write_text(
            "#!/usr/bin/env bash\n"
            f"touch '{called}'\n"
            "exit 0\n",
            encoding="utf-8",
        )

        proc = self.publish(
            extra_env={
                "SNAPSHOT_ENV_FULL_CAPTURE": "always",
                "SNAPSHOT_DISABLE_ENV_SYNC": "0",
            }
        )
        text = proc.stdout + proc.stderr
        self.assertIn("run-end env-sync skipped", text)
        self.assertFalse(called.exists(), text)
        newest = self.manifests()[0]
        self.assertEqual(newest["sources"]["env"], "live-home")
        self.assertEqual(newest["sources"]["env_sync"], "unavailable")

    def test_publish_failure_after_skip_pushes_env_sync(self) -> None:
        # R3257: when the branch push was skipped and the release publish
        # fails, the branch is the only durable copy left; the snapshot must
        # run env-sync before reporting failure.
        script = self.sessions / "opencode/config/scripts/env-sync.sh"
        script.parent.mkdir(parents=True)
        called = self.state / "env-sync-fallback"
        script.write_text(
            "#!/usr/bin/env bash\n"
            f"touch '{called}'\n"
            "exit 0\n",
            encoding="utf-8",
        )

        proc = self.publish(
            extra_env={
                "SNAPSHOT_ENV_FULL_CAPTURE": "always",
                "SNAPSHOT_DISABLE_ENV_SYNC": "0",
                "FAKE_GH_FAIL_UPLOAD": "snapshot.*.json",
            }
        )
        text = proc.stdout + proc.stderr
        self.assertIn("publish failed after skipping env-sync", text)
        self.assertTrue(called.exists(), text)
        # The branch push succeeded, so the wrapper reports rc=0 even though
        # the release manifest was not published.
        self.assertEqual(proc.returncode, 0, text)

    def test_stale_prepack_index_forces_full_rebuild(self) -> None:
        # R3239: refresh_fingerprints never re-plans a dirtar entry, so a
        # skipped pre-pack save would keep the 400MB .git classification.  An
        # index older than the fast-path window must rebuild from scratch.
        proc = self.run_cli("save-workspace")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        index_path = self.sessions / "workspace-snapshots/index.json"
        old = time.time() - 3600
        os.utime(index_path, (old, old))

        proc = self.run_cli(
            "snapshot", extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "always"}
        )
        text = proc.stdout + proc.stderr
        self.assertEqual(proc.returncode, 0, text)
        self.assertIn("index target alpha", text)
        self.assertNotIn("refresh fp alpha", text)

    def test_snapshot_prunes_stale_repo_bundles_before_capture(self) -> None:
        # R3192: repo-bundle archives are per-run notifications.  Keeping every
        # historical archive inflated the branch tip and the release env by
        # ~1 GiB per round.  The snapshot must keep the newest per label.
        bundle_dir = self.home / ".config/opencode/repo-bundles"
        bundle_dir.mkdir(parents=True)
        old_sessions = bundle_dir / "20261201-010101-sessions-branches.tar.gz"
        new_sessions = bundle_dir / "20261202-010101-sessions-branches.tar.gz"
        old_car = bundle_dir / "20261201-020202-targets-Car-branches.tar.gz"
        new_car = bundle_dir / "20261202-020202-targets-Car-branches.tar.gz"
        unrelated = bundle_dir / "notes.txt"
        for path, payload in (
            (old_sessions, b"old-sessions" * 512),
            (new_sessions, b"new-sessions" * 512),
            (old_car, b"old-car" * 512),
            (new_car, b"new-car" * 512),
            (unrelated, b"keep me\n"),
        ):
            path.write_bytes(payload)

        proc = self.publish()
        text = proc.stdout + proc.stderr
        self.assertIn("repo bundles: pruned 2 stale archive(s)", text)
        self.assertFalse(old_sessions.exists())
        self.assertFalse(old_car.exists())
        self.assertTrue(new_sessions.exists())
        self.assertTrue(new_car.exists())
        self.assertTrue(unrelated.exists())

    def test_second_generation_carries_env_and_unchanged_targets(self) -> None:
        self.publish()
        first = self.manifests()[0]
        before = {p.name for p in self.assets()}
        self.publish(extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "never"})
        manifests = self.manifests()
        self.assertEqual(len(manifests), 2, manifests)
        newest = manifests[0]
        self.assertEqual(newest["env"]["state"], "carried")
        self.assertEqual(newest["env_db"]["state"], "carried")
        self.assertEqual(newest["targets"]["state"], "carried")
        self.assertEqual(newest["records"]["state"], "packed")
        self.assertEqual(
            [p["name"] for p in newest["env"]["parts"]],
            [p["name"] for p in first["env"]["parts"]],
        )
        added = {p.name for p in self.assets()} - before
        # Only the new records object(s) and the new manifest are uploaded.
        self.assertTrue(all(name.startswith("g") and ".records." in name for name in added if not name.startswith("snapshot.")), added)
        self.assertTrue(any(name.startswith("snapshot.") for name in added), added)
        self.assertFalse(any(".env." in name or ".targets." in name for name in added), added)

    def test_sync_failure_carries_env_but_refreshes_db(self) -> None:
        # Run-end env-sync often loses the bridge lock race.  The previous
        # $HOME package is still fresh, so re-tarring 2 GB is waste; the DB is
        # the section that changes every round and must be repacked.
        self.publish()
        first = self.manifests()[0]
        self.assertEqual(first["env"]["state"], "packed")
        self.assertEqual(first["env_db"]["state"], "packed")
        self.publish()
        newest = self.manifests()[0]
        self.assertNotEqual(newest["generation"], first["generation"])
        self.assertEqual(newest["env"]["state"], "carried")
        self.assertEqual(newest["env"]["carried_from"], first["generation"])
        self.assertEqual(newest["env_db"]["state"], "packed")
        self.assertEqual(newest["sources"]["env"], f"carried:{first['generation']}")
        self.assertEqual(newest["sources"]["env_db"], "live-home")
        self.assertEqual(newest["sources"]["env_sync"], "unavailable")
        self.assertEqual(
            [p["name"] for p in newest["env"]["parts"]],
            [p["name"] for p in first["env"]["parts"]],
        )
        self.assertNotEqual(
            [p["name"] for p in newest["env_db"]["parts"]],
            [p["name"] for p in first["env_db"]["parts"]],
        )

    def test_slim_target_losing_remote_reachability_forces_targets_repack(self) -> None:
        # R3009（D6）：beta 第一代是 dirtar-slim（commit 可从 remote 到达）。
        # 若 save→pack 窗口内远端分支与本地 remote-tracking 都被删除，索引会把
        # beta 重判成 dirtar，但工作树 fp 不变；旧 carry 只比 targets_fp，
        # 于是把不含 .git 的 slim 包配到新的 dirtar 索引，恢复时 commit 不可达
        # 只能落本地 fallback，错误历史还会被写回索引下一代。
        self.publish()
        first = self.manifests()[0]
        index_path = self.sessions / "workspace-snapshots/index.json"
        first_index = json.loads(index_path.read_text(encoding="utf-8"))
        self.assertEqual(
            next(e["mode"] for e in first_index["snapshots"] if e["dir"] == "beta"),
            "dirtar-slim",
        )
        # 远端分支 + 本地 remote-tracking 都删掉，commit 才真正不可达。
        # 本地 bare origin 删除 ref 后对象仍在，`fetch <sha>` 依然能取到；
        # 必须 gc 掉才能模拟 GitHub 的 "not our ref"（R3259 的 origin 探测）。
        _git(self.tmp / "beta-origin.git", "update-ref", "-d", "refs/heads/master")
        _git(self.tmp / "beta-origin.git", "reflog", "expire", "--expire=now", "--all")
        _git(self.tmp / "beta-origin.git", "gc", "--prune=now", "-q")
        _git(self.targets / "beta", "update-ref", "-d", "refs/remotes/origin/master")
        self.publish(extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "never"})
        manifests = self.manifests()
        newest = manifests[0]
        self.assertNotEqual(newest["generation"], first["generation"])
        self.assertEqual(newest["targets"]["state"], "packed")
        self.assertEqual(newest["sources"]["targets_mode"], "dirtar")
        second_index = json.loads(index_path.read_text(encoding="utf-8"))
        self.assertEqual(
            next(e["mode"] for e in second_index["snapshots"] if e["dir"] == "beta"),
            "dirtar",
        )

    def test_local_ref_change_forces_targets_repack(self) -> None:
        # R3229（D6）：本地分支只影响 .git，工作树 fp 不变。carry key 若不含
        # refs_digest/bundle，旧 slim 包会被复用，新分支在恢复后静默丢失。
        self.publish()
        first = self.manifests()[0]
        index_path = self.sessions / "workspace-snapshots/index.json"
        first_beta = next(
            e
            for e in json.loads(index_path.read_text(encoding="utf-8"))["snapshots"]
            if e["dir"] == "beta"
        )
        beta = self.targets / "beta"
        branch = _git(beta, "symbolic-ref", "--short", "HEAD").stdout.strip()
        _git(beta, "checkout", "-q", "-b", "keep-local")
        (beta / "local.txt").write_text("local\n", encoding="utf-8")
        _git(beta, "add", "local.txt")
        _git(beta, "commit", "-qm", "local only")
        local_sha = _git(beta, "rev-parse", "HEAD").stdout.strip()
        _git(beta, "checkout", "-q", branch)

        self.publish(extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "never"})
        newest = self.manifests()[0]
        self.assertNotEqual(newest["generation"], first["generation"])
        self.assertEqual(newest["targets"]["state"], "packed")
        self.assertEqual(
            newest["sources"]["targets_mode"], "mixed",
            "alpha 无 remote 仍是全量，beta 的 slim 变化必须触发 targets 重打包",
        )

        index = json.loads(
            (self.sessions / "workspace-snapshots/index.json").read_text(encoding="utf-8")
        )
        beta_entry = next(e for e in index["snapshots"] if e["dir"] == "beta")
        self.assertEqual(
            beta_entry["fp"], first_beta["fp"],
            "工作树 fp 未变，repack 只能由本地 ref 元数据触发",
        )
        self.assertEqual(beta_entry["mode"], "dirtar-slim")
        self.assertTrue(beta_entry["pack"])
        self.assertTrue(beta_entry["pack_idx"])
        self.assertNotEqual(
            beta_entry["pack"], first_beta["pack"],
            "R3259: ref 变了就不能复用上一代 pack",
        )
        self.assertEqual(
            beta_entry["refs"],
            [
                {
                    "name": "refs/heads/keep-local",
                    "commit": local_sha,
                    "source": "bundle",
                }
            ],
        )
        self.assertTrue(
            (self.sessions / "workspace-snapshots" / beta_entry["pack"]).is_file()
        )
        self.assertTrue(
            (self.sessions / "workspace-snapshots" / beta_entry["pack_idx"]).is_file()
        )

    def test_origin_probe_keeps_pruned_remote_branch_out_of_pack(self) -> None:
        # R3259: a slim restore does not recreate extra branches'
        # refs/remotes/origin/*.  Local containment then misses a commit that
        # origin can still serve; without the probe the branch is packed again
        # (the 245MB proxyip rebuild).  The probe must classify it as origin.
        beta = self.targets / "beta"
        sha = self._add_local_branch(beta, "feature")
        _git(beta, "push", "-q", "origin", "feature")
        _git(beta, "fetch", "-q", "origin")
        self.assertEqual(
            _git(
                beta, "show-ref", "--verify", "refs/remotes/origin/feature",
                check=False,
            ).returncode,
            0,
            "the remote-tracking ref must exist before it is pruned",
        )
        _git(beta, "update-ref", "-d", "refs/remotes/origin/feature")
        bundle_dir = self.sessions / "workspace-snapshots/target-bundles"
        bundle_dir.mkdir(parents=True, exist_ok=True)
        before_config = _git(beta, "config", "--local", "--list").stdout
        before_shallow = (
            (beta / ".git/shallow").read_text(encoding="utf-8")
            if (beta / ".git/shallow").exists()
            else None
        )
        plan = plan_refs(beta, bundle_dir, "beta")
        self.assertIsNotNone(plan)
        # R3259: probing on a named remote writes promisor config and a shallow
        # marker into the target even with --dry-run.  The probe runs in a
        # throw-away bare repo, so the user's target stays byte-identical.
        self.assertEqual(
            _git(beta, "config", "--local", "--list").stdout, before_config,
            "origin probe must not write remote config into the target",
        )
        after_shallow = (
            (beta / ".git/shallow").read_text(encoding="utf-8")
            if (beta / ".git/shallow").exists()
            else None
        )
        self.assertEqual(
            after_shallow, before_shallow,
            "origin probe must not leave a shallow marker in the target",
        )
        feature = next(
            item for item in plan["refs"] if item["name"] == "refs/heads/feature"
        )
        self.assertEqual(feature["commit"], sha)
        self.assertEqual(
            feature["source"], "origin",
            "origin can still serve the commit; it must not be packed again",
        )
        self.assertEqual(plan["pack"], "")
        self.assertEqual(plan["bundle"], "")

    def test_origin_probe_without_remote_does_not_create_one(self) -> None:
        # R3259: `git fetch origin <sha>` with no origin creates a remote with
        # an empty URL.  The guard must return False before touching the repo.
        alpha = self.targets / "alpha"
        bundle_dir = self.sessions / "workspace-snapshots/target-bundles"
        bundle_dir.mkdir(parents=True, exist_ok=True)
        before = _git(alpha, "config", "--local", "--list").stdout
        self.assertIsNone(
            plan_refs(alpha, bundle_dir, "alpha"),
            "a repo without origin cannot prove slim restore",
        )
        self.assertEqual(_git(alpha, "config", "--local", "--list").stdout, before)
        self.assertNotIn(
            "remote.origin",
            _git(alpha, "config", "--local", "--list").stdout,
            "probing must not create an empty origin remote",
        )

    def test_bundled_current_commit_change_forces_new_pack(self) -> None:
        # R3259: when the current branch itself is bundled, the pack must
        # contain its commit; a new local-only commit cannot reuse the old
        # pack (the current branch is not in the refs/stashes plan).
        repo = self.targets / "alpha"
        bundle_dir = self.sessions / "workspace-snapshots/target-bundles"
        bundle_dir.mkdir(parents=True, exist_ok=True)
        first = plan_refs(repo, bundle_dir, "alpha", allow_bundled_current=True)
        self.assertIsNotNone(first)
        self.assertEqual(first["current_source"], "bundle")
        self.assertTrue(first["pack"])
        (repo / "next.txt").write_text("next\n", encoding="utf-8")
        _git(repo, "add", "next.txt")
        _git(repo, "commit", "-qm", "next local")
        head = _git(repo, "rev-parse", "HEAD").stdout.strip()
        second = plan_refs(
            repo, bundle_dir, "alpha", allow_bundled_current=True, prior=first
        )
        self.assertIsNotNone(second)
        self.assertEqual(second["commit"], head)
        self.assertNotEqual(
            second["pack"], first["pack"],
            "the new bundled commit must be packed, not served by the old pack",
        )

    def test_snapshot_without_preindex_captures_targets(self) -> None:
        # R3259: the workflow no longer runs save-workspace before the
        # snapshot.  A missing index must be built by the targets worker.
        proc = self.run_cli(
            "snapshot", extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "always"}
        )
        text = proc.stdout + proc.stderr
        self.assertEqual(proc.returncode, 0, text)
        self.assertIn("index target alpha", text)
        self.assertIn("index target beta", text)
        manifest = self.manifests()[0]
        self.assertEqual(manifest["targets"]["state"], "packed")
        index = json.loads(
            (self.sessions / "workspace-snapshots/index.json").read_text(encoding="utf-8")
        )
        self.assertEqual(
            sorted(e["dir"] for e in index["snapshots"]), ["alpha", "beta"]
        )

    def test_unchanged_local_refs_reuse_restored_pack(self) -> None:
        # R3259: the workflow no longer pre-indexes before the snapshot.  The
        # restored index is always older than the 600s fast-path window, so the
        # targets worker runs index_targets; an unchanged ref plan must reuse
        # the restored pack instead of rebuilding 245MB under the env capture.
        beta = self.targets / "beta"
        # An extra remote-tracking ref that a real restore does not recreate
        # (only the current branch is fetched).  Its disappearance must not
        # break reuse: the full refs_digest changes, the local-ref plan does
        # not.
        _git(beta, "push", "-q", "origin", "HEAD:refs/heads/extra")
        _git(beta, "fetch", "-q", "origin")
        self._add_local_branch(beta)
        proc = self.publish()
        text = proc.stdout + proc.stderr
        self.assertEqual(proc.returncode, 0, text)
        first = self.manifests()[0]
        index_path = self.sessions / "workspace-snapshots/index.json"
        first_beta = next(
            e
            for e in json.loads(index_path.read_text(encoding="utf-8"))["snapshots"]
            if e["dir"] == "beta"
        )
        self.assertTrue(first_beta["pack"], first_beta)
        pack_path = self.sessions / "workspace-snapshots" / first_beta["pack"]
        self.assertTrue(pack_path.is_file())
        before = pack_path.stat()
        before_names = {p.name for p in pack_path.parent.iterdir()}

        # Simulate a restored index: old mtime and no save-workspace pre-pass.
        # A real restore only fetches the current branch, so prune the extra
        # remote-tracking ref; reuse must key on the plan, not refs_digest.
        _git(beta, "update-ref", "-d", "refs/remotes/origin/extra")
        # Touch the worktree so the targets section cannot simply be carried.
        old = time.time() - 3600
        os.utime(index_path, (old, old))
        (self.targets / "beta" / "untracked.txt").write_text(
            "beta changed\n", encoding="utf-8"
        )

        proc = self.run_cli(
            "snapshot", extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "never"}
        )
        text = proc.stdout + proc.stderr
        self.assertEqual(proc.returncode, 0, text)
        self.assertIn("index target beta", text)
        self.assertIn("reuse local-ref pack beta", text)
        self.assertNotIn("refresh fp beta", text)
        after = pack_path.stat()
        self.assertEqual(
            (after.st_ino, after.st_mtime_ns, after.st_size),
            (before.st_ino, before.st_mtime_ns, before.st_size),
            "unchanged refs must keep the restored pack bytes",
        )
        self.assertEqual(
            {p.name for p in pack_path.parent.iterdir()},
            before_names,
            "reuse must not leave a second pack behind",
        )
        newest = self.manifests()[0]
        self.assertNotEqual(newest["generation"], first["generation"])
        self.assertEqual(newest["targets"]["state"], "packed")
        second_beta = next(
            e
            for e in json.loads(index_path.read_text(encoding="utf-8"))["snapshots"]
            if e["dir"] == "beta"
        )
        self.assertEqual(second_beta["pack"], first_beta["pack"])
        self.assertEqual(second_beta["pack_sha256"], first_beta["pack_sha256"])

    def test_nested_local_refs_reuse_restored_pack(self) -> None:
        # R3259: nested packs take the same reuse path as top-level ones.
        beta = self.targets / "beta"
        nested = beta / "nested"
        self._git_repo(nested, remote=self.tmp / "nested-origin.git")
        self._add_local_branch(nested)
        self.publish()
        index_path = self.sessions / "workspace-snapshots/index.json"
        first_beta = next(
            e
            for e in json.loads(index_path.read_text(encoding="utf-8"))["snapshots"]
            if e["dir"] == "beta"
        )
        nested_entry = next(
            (n for n in first_beta["nested"] if n["dir"] == "nested"), None
        )
        self.assertIsNotNone(nested_entry, first_beta)
        self.assertTrue(nested_entry["pack"], nested_entry)
        pack_path = self.sessions / "workspace-snapshots" / nested_entry["pack"]
        self.assertTrue(pack_path.is_file())
        before = pack_path.stat()

        old = time.time() - 3600
        os.utime(index_path, (old, old))
        (beta / "untracked.txt").write_text("beta changed\n", encoding="utf-8")

        proc = self.run_cli(
            "snapshot", extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "never"}
        )
        text = proc.stdout + proc.stderr
        self.assertEqual(proc.returncode, 0, text)
        self.assertIn("reuse local-ref pack beta__nested-", text)
        after = pack_path.stat()
        self.assertEqual(
            (after.st_ino, after.st_mtime_ns, after.st_size),
            (before.st_ino, before.st_mtime_ns, before.st_size),
        )
        second_beta = next(
            e
            for e in json.loads(index_path.read_text(encoding="utf-8"))["snapshots"]
            if e["dir"] == "beta"
        )
        second_nested = next(n for n in second_beta["nested"] if n["dir"] == "nested")
        self.assertEqual(second_nested["pack"], nested_entry["pack"])
        self.assertEqual(
            second_nested["pack_sha256"], nested_entry["pack_sha256"]
        )

    def test_damaged_restored_pack_forces_rebuild(self) -> None:
        # R3259: reuse is gated on the recorded sha256, so a damaged pack must
        # be rebuilt instead of being carried into the next generation.
        self._add_local_branch(self.targets / "beta")
        self.publish()
        index_path = self.sessions / "workspace-snapshots/index.json"
        first_beta = next(
            e
            for e in json.loads(index_path.read_text(encoding="utf-8"))["snapshots"]
            if e["dir"] == "beta"
        )
        pack_path = self.sessions / "workspace-snapshots" / first_beta["pack"]
        self.assertTrue(pack_path.is_file())
        # git pack-objects writes packs read-only.
        os.chmod(pack_path, 0o644)
        pack_path.write_bytes(b"truncated\n")
        old = time.time() - 3600
        os.utime(index_path, (old, old))
        (self.targets / "beta" / "untracked.txt").write_text(
            "beta changed again\n", encoding="utf-8"
        )

        proc = self.run_cli(
            "snapshot", extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "never"}
        )
        text = proc.stdout + proc.stderr
        self.assertEqual(proc.returncode, 0, text)
        self.assertIn("index target beta", text)
        self.assertNotIn("reuse local-ref pack beta", text)
        repaired = next(
            e
            for e in json.loads(index_path.read_text(encoding="utf-8"))["snapshots"]
            if e["dir"] == "beta"
        )
        self.assertEqual(repaired["pack"], first_beta["pack"])
        self.assertEqual(repaired["pack_sha256"], first_beta["pack_sha256"])
        self.assertEqual(pack_path.stat().st_size, first_beta["pack_bytes"])

    def test_full_target_staged_index_change_forces_targets_repack(self) -> None:
        # R3139（D6）：alpha 没有 remote，第一代是 dirtar 全量。暂存内容与工作树
        # 相同的 blob 只存在 .git/index；fingerprint 只看 HEAD/branch/工作树，
        # carry key 若不含 index，会把旧包带过来，恢复后暂存版本退回 HEAD。
        self.publish()
        first = self.manifests()[0]
        index_path = self.sessions / "workspace-snapshots/index.json"
        first_index = json.loads(index_path.read_text(encoding="utf-8"))
        alpha = next(e for e in first_index["snapshots"] if e["dir"] == "alpha")
        self.assertEqual(alpha["mode"], "dirtar")
        self.assertEqual(first["targets"]["state"], "packed")

        tracked = self.targets / "alpha" / "tracked.txt"
        tracked.write_text("staged\n", encoding="utf-8")
        _git(self.targets / "alpha", "add", "tracked.txt")
        tracked.write_text("hello\n", encoding="utf-8")
        self.assertEqual(
            _git(self.targets / "alpha", "show", ":tracked.txt").stdout,
            "staged\n",
        )
        self.assertNotEqual(
            _git(self.targets / "alpha", "diff", "--cached", "--quiet", check=False).returncode,
            0,
            "index 必须与 HEAD 分叉",
        )

        self.publish(extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "never"})
        newest = self.manifests()[0]
        self.assertNotEqual(newest["generation"], first["generation"])
        self.assertEqual(
            newest["targets"]["state"],
            "packed",
            "全量目标的 .git/index 变了，不能沿用旧 targets 包",
        )

        restored_targets = self.tmp / "restored-targets-staged"
        restored_targets.mkdir()
        env = dict(self.env)
        env["TARGETS_DIR"] = str(restored_targets)
        proc = _run([sys.executable, CLI, "restore-targets"], cwd=self.tmp, env=env, check=False)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        restored = restored_targets / "alpha"
        self.assertEqual(
            _git(restored, "show", ":tracked.txt").stdout,
            "staged\n",
            "恢复后 index 里的暂存版本不得退回 HEAD",
        )
        self.assertEqual((restored / "tracked.txt").read_text(), "hello\n")

    def test_same_second_publishes_order_by_generation_not_random_token(self) -> None:
        # R2995（D2）：两代在同一秒发布时 created_at 相同，旧随机 token 会让
        # manifests()[0] 有时指向旧的 packed 包；generation 必须按发布顺序递增。
        self.publish()
        self.publish(extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "never"})
        manifests = self.manifests()
        self.assertEqual(len(manifests), 2, manifests)
        self.assertEqual(
            [m["generation"] for m in manifests],
            sorted((m["generation"] for m in manifests), reverse=True),
        )
        self.assertEqual(manifests[0]["env"]["state"], "carried")
        self.assertEqual(manifests[-1]["env"]["state"], "packed")

    def test_third_generation_carries_the_original_generation(self) -> None:
        self.publish()
        first = self.manifests()[0]
        self.publish(extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "never"})
        self.publish(extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "never"})
        newest = self.manifests()[0]
        # Carried-of-carried must keep pointing at the generation that actually
        # owns the objects, not the immediately preceding manifest.
        self.assertEqual(newest["env"]["carried_from"], first["generation"])
        self.assertEqual(newest["env_db"]["carried_from"], first["generation"])
        for part in newest["env"]["parts"]:
            self.assertTrue(part["name"].startswith(f"g{first['generation']}.env."), part)

    def test_manifest_last_upload_keeps_previous_generation_authoritative(self) -> None:
        self.publish()
        self.publish(extra_env={"SNAPSHOT_ENV_FULL_CAPTURE": "never"})
        committed = {m["generation"] for m in self.manifests()}
        # Fail every manifest upload but let all object uploads succeed.  The
        # generation must stay undiscoverable and the probe must fail.
        proc = self.run_cli(
            "snapshot",
            extra_env={
                "SNAPSHOT_ENV_FULL_CAPTURE": "never",
                "FAKE_GH_FAIL_UPLOAD": "snapshot.*.json",
            },
        )
        self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("previous generation remains authoritative", proc.stdout + proc.stderr)
        self.assertEqual({m["generation"] for m in self.manifests()}, committed)
        # The previous committed generation still restores end to end.
        restored_home = self.tmp / "after-torn-upload"
        restored_home.mkdir()
        env = dict(self.env)
        env["HOME"] = str(restored_home)
        proc = _run([sys.executable, CLI, "restore-env"], cwd=self.tmp, env=env, check=False)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(
            (restored_home / "notes.txt").read_text(), "state from the previous run\n"
        )

    def test_manifest_validator_accepts_branch_status_and_rejects_mixed_parts(self) -> None:
        base = {
            "schema": 3,
            "generation": "20260101T000000Z-r1-a1-abcdef",
            "created_at": "2026-01-01T00:00:00Z",
        }
        branch = dict(base, env={"state": "branch"})
        manifest = Manifest.from_dict(branch)
        self.assertEqual(manifest.env.state, "branch")
        self.assertEqual(manifest.env.format, "")
        self.assertFalse(manifest.have_complete_env())

        mixed = json.loads(json.dumps(base))
        mixed["targets"] = {
            "state": "packed",
            "format": "tar.zst",
            "bytes": 1,
            "parts": [
                {
                    "name": "g20260101T000000Z-r9-a1-ffffff.targets.000.zst",
                    "bytes": 1,
                    "sha256": "0" * 64,
                }
            ],
        }
        with self.assertRaises(Exception):
            Manifest.from_dict(mixed)

        mixed = json.loads(json.dumps(base))
        mixed["records"] = {
            "state": "packed",
            "format": "tar.zst",
            "bytes": 1,
            "parts": [
                {
                    "name": "g20260101T000000Z-r1-a1-abcdef.targets.000.zst",
                    "bytes": 1,
                    "sha256": "0" * 64,
                }
            ],
        }
        with self.assertRaises(Exception):
            Manifest.from_dict(mixed)

        bad_meta = json.loads(json.dumps(base))
        bad_meta["sources"] = ["not", "an", "object"]
        with self.assertRaises(Exception):
            Manifest.from_dict(bad_meta)

    def test_tampered_object_is_rejected_and_restore_fails_closed(self) -> None:
        self.publish()
        manifest = self.manifests()[0]
        name = manifest["env"]["parts"][0]["name"]
        target = self.fake_state / "assets/fake__repo/env" / name
        with open(target, "ab") as fh:
            fh.write(b"tamper")
        proc = self.run_cli("verify", manifest["generation"])
        self.assertNotEqual(proc.returncode, 0)
        restored_home = self.tmp / "tampered-restore"
        restored_home.mkdir()
        env = dict(self.env)
        env["HOME"] = str(restored_home)
        proc = _run([sys.executable, CLI, "restore-env"], cwd=self.tmp, env=env, check=False)
        self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("failed", (proc.stdout + proc.stderr).lower())

    def test_manifest_validator_rejects_unsafe_or_inconsistent_data(self) -> None:
        good = {
            "schema": 3,
            "generation": "20260101T000000Z-r1-a1-abcdef",
            "created_at": "2026-01-01T00:00:00Z",
            "env": {
                "state": "packed",
                "format": "tar.zst",
                "bytes": 3,
                "parts": [
                    {
                        "name": "g20260101T000000Z-r1-a1-abcdef.env.000.zst",
                        "bytes": 3,
                        "sha256": "0" * 64,
                    }
                ],
            },
            "env_db": {
                "state": "packed",
                "format": "zstd",
                "bytes": 3,
                "parts": [
                    {
                        "name": "g20260101T000000Z-r1-a1-abcdef.env_db.000.zst",
                        "bytes": 3,
                        "sha256": "0" * 64,
                    }
                ],
            },
        }
        self.assertEqual(Manifest.from_dict(good).generation, good["generation"])
        bad = json.loads(json.dumps(good))
        bad["schema"] = 2
        with self.assertRaises(Exception):
            Manifest.from_dict(bad)
        bad = json.loads(json.dumps(good))
        bad["env"]["parts"][0]["name"] = "../escape"
        with self.assertRaises(Exception):
            Manifest.from_dict(bad)
        bad = json.loads(json.dumps(good))
        bad["env"]["bytes"] = 4
        with self.assertRaises(Exception):
            Manifest.from_dict(bad)
        bad = json.loads(json.dumps(good))
        del bad["env_db"]
        with self.assertRaises(Exception):
            Manifest.from_dict(bad)


class LegacyCompatibilityTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="snap-legacy-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = self.tmp / "home"
        self.sessions = self.tmp / "sessions"
        self.targets = self.tmp / "targets"
        self.state = self.tmp / "state"
        self.fake_state = self.tmp / "fake-gh"
        self.workspace = self.tmp / "workspace"
        self.bin = self.tmp / "bin"
        for path in (self.home, self.sessions, self.targets, self.state, self.workspace, self.bin):
            path.mkdir(parents=True, exist_ok=True)
        self.fake_state.mkdir()
        shutil.copy2(FAKE_GH, self.bin / "gh")
        (self.bin / "gh").chmod(0o755)
        self.env = os.environ.copy()
        self.env.update(
            {
                "PATH": f"{self.bin}:{os.environ.get('PATH', '')}",
                "HOME": str(self.home),
                "SESSIONS_DIR": str(self.sessions),
                "TARGETS_DIR": str(self.targets),
                "SESSIONS_REPO": "fake/repo",
                "FAKE_GH_STATE": str(self.fake_state),
                "FAKE_GH_PRIVATE": "1",
                "ENV_SNAPSHOT_ALLOW_PUBLIC": "1",
                "SNAPSHOT_DISABLE_ENV_SYNC": "1",
                "SNAPSHOT_STATE_DIR": str(self.state),
                "RUNNER_TEMP": str(self.tmp / "runner"),
                "GITHUB_WORKSPACE": str(self.workspace),
            }
        )
        (self.sessions / "opencode/config/v2lib").mkdir(parents=True)
        (self.sessions / "opencode/config/v2lib/version.ts").write_text(
            'export const BRIDGE_VERSION = "r100";\n'
        )

    def _release_dir(self) -> Path:
        path = self.fake_state / "assets/fake__repo/env"
        path.mkdir(parents=True, exist_ok=True)
        (self.fake_state / "registry.json").write_text(
            json.dumps({"next_id": 2, "releases": {"fake/repo/env": 1}}) + "\n"
        )
        return path

    def _add_section(self, release: Path, name: str, payload: Path, volumes: int) -> dict:
        parts = []
        for index in range(volumes):
            part = release / f"{name}.{index:02d}"
            start = payload.stat().st_size * index // volumes
            end = payload.stat().st_size * (index + 1) // volumes
            with open(payload, "rb") as src, open(part, "wb") as dst:
                src.seek(start)
                dst.write(src.read(end - start))
            parts.append(part)
        import hashlib

        digest = hashlib.sha256(b"".join(p.read_bytes() for p in parts)).hexdigest()
        return {
            "volumes": volumes,
            "bytes": sum(p.stat().st_size for p in parts),
            "sha256": digest,
        }

    def test_legacy_env_and_targets_restore(self) -> None:
        # Build a legacy whole-$HOME archive (gzip, multiple volumes).
        home_src = self.tmp / "legacy-home"
        (home_src / ".config/opencode").mkdir(parents=True)
        (home_src / ".config/opencode/legacy.txt").write_text("legacy env\n")
        (home_src / ".config/opencode/v2lib").mkdir()
        (home_src / ".config/opencode/v2lib/version.ts").write_text(
            'export const BRIDGE_VERSION = "r100";\n'
        )
        (home_src / ".local/share/opencode").mkdir(parents=True)
        conn = sqlite3.connect(str(home_src / ".local/share/opencode/opencode.db"))
        conn.execute("CREATE TABLE t (x TEXT)")
        conn.execute("INSERT INTO t VALUES ('legacy')")
        conn.commit()
        conn.close()
        env_tar = self.tmp / "env.tar.gz"
        _run(["tar", "-czf", env_tar, "-C", home_src, "."])

        # Legacy target package: index + one real git workspace.
        target_src = self.tmp / "legacy-target-root"
        target = target_src / "legacy-alpha"
        target.mkdir(parents=True)
        _run(["git", "init", "-q", "-b", "main", target])
        _git(target, "config", "user.email", "t@t")
        _git(target, "config", "user.name", "t")
        (target / "file.txt").write_text("legacy target\n")
        _git(target, "add", "-A")
        _git(target, "commit", "-qm", "legacy")
        # Compute the old index fingerprint with the historical shell formula.
        old_fp = _run(
            [
                "bash",
                "-c",
                'printf "head=%s\\nbranch=%s\\nworktree=%s\\n" '
                '"$(git rev-parse HEAD)" "$(git symbolic-ref --short HEAD)" '
                '"$(cd "$1" && find . -name .git -prune -o -type f -print0 2>/dev/null | '
                'sort -z | xargs -0 -r sha256sum 2>/dev/null | sha256sum | cut -d" " -f1)" '
                "| sha256sum | cut -d' ' -f1",
                "_",
                str(target),
            ],
            check=True,
        ).stdout.strip()
        index_dir = target_src / "workspace-snapshots"
        index_dir.mkdir()
        (index_dir / "index.json").write_text(
            json.dumps(
                {
                    "version": 2,
                    "snapshots": [
                        {
                            "dir": "legacy-alpha",
                            "mode": "dirtar",
                            "fp": old_fp,
                            "branch": "main",
                            "commit": _git(target, "rev-parse", "HEAD").stdout.strip(),
                            "repo": "",
                            "bundle": "",
                            "nested": [],
                        }
                    ],
                }
            )
            + "\n"
        )
        targets_tar = self.tmp / "targets.tar.gz"
        _run(["tar", "-czf", targets_tar, "-C", target_src, "."])

        release = self._release_dir()
        meta = {
            "version": 2,
            "created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "env": self._add_section(release, "env.tar.gz", env_tar, 2),
            "targets": self._add_section(release, "targets.tar.gz", targets_tar, 2),
        }
        (release / "meta.json").write_text(json.dumps(meta) + "\n")

        proc = _run([sys.executable, CLI, "restore-env"], cwd=self.tmp, env=self.env, check=False)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(
            (self.home / ".config/opencode/legacy.txt").read_text(), "legacy env\n"
        )
        conn = sqlite3.connect(str(self.home / ".local/share/opencode/opencode.db"))
        try:
            self.assertEqual(conn.execute("SELECT x FROM t").fetchone()[0], "legacy")
        finally:
            conn.close()

        proc = _run([sys.executable, CLI, "restore-targets"], cwd=self.tmp, env=self.env, check=False)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        restored = self.targets / "legacy-alpha"
        self.assertEqual((restored / "file.txt").read_text(), "legacy target\n")
        self.assertTrue((restored / ".git").is_dir())


class RepoBundleRetentionTest(unittest.TestCase):
    """R3192: stale per-run archives must not grow the saved environment."""

    def setUp(self) -> None:
        self.dir = Path(tempfile.mkdtemp(prefix="repo-bundles-"))
        self.addCleanup(shutil.rmtree, self.dir, True)

    def _write(self, name: str, size: int) -> Path:
        path = self.dir / name
        path.write_bytes(b"x" * size)
        return path

    def test_keeps_newest_archive_per_label(self) -> None:
        old_a = self._write("20261201-010101-sessions-branches.tar.gz", 11)
        new_a = self._write("20261202-010101-sessions-branches.tar.gz", 13)
        old_b = self._write("20261201-020202-targets-proxyip-branches.tar.gz", 17)
        new_b = self._write("20261202-020202-targets-proxyip-branches.tar.gz", 19)
        unrelated = self._write("notes.txt", 23)
        wrong_suffix = self._write("20261202-030303-sessions-branches.tar", 29)
        malformed_stamp = self._write("2026120-040404-sessions-branches.tar.gz", 31)

        self.assertEqual(prune_repo_bundles(self.dir), (2, 28))
        self.assertFalse(old_a.exists())
        self.assertFalse(old_b.exists())
        for path in (new_a, new_b, unrelated, wrong_suffix, malformed_stamp):
            self.assertTrue(path.exists(), path)
        # Idempotent: a second snapshot in the same round deletes nothing.
        self.assertEqual(prune_repo_bundles(self.dir), (0, 0))

    def test_keep_two_retains_one_previous_generation(self) -> None:
        first = self._write("20261201-000000-sessions-branches.tar.gz", 5)
        second = self._write("20261202-000000-sessions-branches.tar.gz", 7)
        third = self._write("20261202-010000-sessions-branches.tar.gz", 9)
        self.assertEqual(prune_repo_bundles(self.dir, keep=2), (1, 5))
        self.assertFalse(first.exists())
        self.assertTrue(second.exists())
        self.assertTrue(third.exists())

    def test_zero_disables_pruning(self) -> None:
        old = self._write("20261201-000000-sessions-branches.tar.gz", 5)
        new = self._write("20261202-000000-sessions-branches.tar.gz", 7)
        self.assertEqual(prune_repo_bundles(self.dir, keep=0), (0, 0))
        self.assertTrue(old.exists())
        self.assertTrue(new.exists())

    def test_missing_directory_is_a_noop(self) -> None:
        self.assertEqual(prune_repo_bundles(self.dir / "missing"), (0, 0))

    def test_symlink_is_not_treated_as_an_archive(self) -> None:
        target = self._write("real.tar.gz", 5)
        link = self.dir / "20261201-000000-sessions-branches.tar.gz"
        link.symlink_to(target)
        newer = self._write("20261202-000000-sessions-branches.tar.gz", 7)
        self.assertEqual(prune_repo_bundles(self.dir), (0, 0))
        self.assertTrue(link.exists())
        self.assertTrue(newer.exists())


class ReleaseStoreProbeTest(unittest.TestCase):
    """R3073: a missing release must be created, not crash with KeyError('id').

    `gh api --check=false` prints the 404 body on stdout; the old code treated
    that error dict as a release and `int(data["id"])` raised. The operator saw
    `could not list previous generations: 'id'` / `publish failed ('id')` and
    the immutable generation was never written.
    """

    class _Cfg:
        repo = "owner/repo"
        tag = "env"

    def test_not_found_body_is_not_a_release(self) -> None:
        body = {"message": "Not Found", "documentation_url": "https://x", "status": "404"}
        with mock.patch.object(store, "gh_json", return_value=body):
            self.assertIsNone(store.ReleaseStore(self._Cfg()).release_id())

    def test_release_with_id_is_used(self) -> None:
        with mock.patch.object(store, "gh_json", return_value={"id": 123, "tag_name": "env"}):
            self.assertEqual(store.ReleaseStore(self._Cfg()).release_id(), 123)


class UploadConcurrencyTest(unittest.TestCase):
    """R3228: `gh release upload` serialises files inside one invocation."""

    class _Cfg:
        repo = "owner/repo"
        tag = "env"

    def test_objects_are_uploaded_one_per_process_in_parallel(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="upload-test-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        assets = []
        for i in range(4):
            path = tmp / f"g1.targets.{i:03d}.zst"
            path.write_bytes(b"x" * 16)
            assets.append(path)
        manifest_path = tmp / "snapshot.1.json"
        manifest_path.write_text("{}", encoding="utf-8")

        release = store.ReleaseStore(self._Cfg())
        barrier = threading.Barrier(len(assets))
        started: list[str] = []
        lock = threading.Lock()

        def upload(paths) -> None:
            self.assertEqual(len(paths), 1, "each gh invocation must carry one object")
            if paths[0] == manifest_path:
                return
            with lock:
                started.append(paths[0].name)
            # Four object uploads must be in flight at once.  A sequential
            # batch loop never reaches four callers and fails on the timeout.
            barrier.wait(timeout=5)

        with (
            mock.patch.dict(os.environ, {"SNAPSHOT_UPLOAD_JOBS": "4"}),
            mock.patch.object(release, "ensure_release"),
            mock.patch.object(release, "refresh"),
            mock.patch.object(release, "assets", return_value={}),
            mock.patch.object(release, "_verify_remote_sizes"),
            mock.patch.object(release, "_verify_manifest_objects"),
            mock.patch.object(release, "fetch_manifest"),
            mock.patch.object(release, "_upload_batch", side_effect=upload),
        ):
            release.publish(mock.MagicMock(), manifest_path, assets)

        self.assertEqual(len(started), len(assets), started)


class PreuploadSkipTest(unittest.TestCase):
    """R3236: objects uploaded during capture must not be sent twice.

    The background upload is an optimisation only; publish() still verifies the
    remote size and falls back to a normal upload when the object is missing or
    short (for example because the preupload failed and was swallowed).
    """

    class _Cfg:
        repo = "owner/repo"
        tag = "env"

    def _publish(self, remote_sizes, preuploaded):
        tmp = Path(tempfile.mkdtemp(prefix="preupload-test-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        env = tmp / "g1.env.000.zst"
        env.write_bytes(b"e" * 10)
        db = tmp / "g1.env_db.000.zst"
        db.write_bytes(b"d" * 20)
        manifest_path = tmp / "snapshot.g1.json"
        manifest_path.write_text("{}", encoding="utf-8")
        remote = {
            name: store.Asset(name=name, id=1, size=size, created_at="")
            for name, size in remote_sizes.items()
        }
        release = store.ReleaseStore(self._Cfg())
        calls: list[str] = []

        def upload(paths) -> None:
            calls.extend(path.name for path in paths)

        with (
            mock.patch.object(release, "ensure_release"),
            mock.patch.object(release, "refresh"),
            mock.patch.object(release, "assets", return_value=remote),
            mock.patch.object(release, "_verify_remote_sizes"),
            mock.patch.object(release, "_verify_manifest_objects"),
            mock.patch.object(release, "fetch_manifest"),
            mock.patch.object(release, "_upload_batch", side_effect=upload),
        ):
            release.publish(
                mock.MagicMock(),
                manifest_path,
                [env, db],
                preuploaded=set(preuploaded),
            )
        return calls

    def test_verified_preuploads_are_skipped(self) -> None:
        calls = self._publish(
            {"g1.env.000.zst": 10, "g1.env_db.000.zst": 20},
            {"g1.env.000.zst", "g1.env_db.000.zst"},
        )
        # Only the manifest commit marker is left for publish().
        self.assertEqual(calls, ["snapshot.g1.json"])

    def test_missing_preupload_and_unlisted_object_are_uploaded(self) -> None:
        calls = self._publish(
            # env is absent remotely, db exists at the exact size but was not
            # preuploaded: both must go through the authoritative upload path.
            {"g1.env_db.000.zst": 20},
            {"g1.env.000.zst"},
        )
        self.assertCountEqual(calls, ["g1.env.000.zst", "g1.env_db.000.zst", "snapshot.g1.json"])

    def test_short_preupload_is_uploaded_again(self) -> None:
        calls = self._publish(
            {"g1.env.000.zst": 9, "g1.env_db.000.zst": 20},
            {"g1.env.000.zst", "g1.env_db.000.zst"},
        )
        self.assertCountEqual(calls, ["g1.env.000.zst", "snapshot.g1.json"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
