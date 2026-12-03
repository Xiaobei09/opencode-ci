"""R2960（D6）：pre-pack 索引必须与 tar 里的目标工作树同源。"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot.capture import Build, capture_targets  # noqa: E402
from snapshot.config import Config  # noqa: E402
from snapshot.pack import extract_tar  # noqa: E402
from snapshot import restore  # noqa: E402
from snapshot.util import SnapshotError, sha256_file  # noqa: E402
from snapshot.targets_index import (  # noqa: E402
    entries_for_capture,
    fingerprint,
    git_text,
    index_targets,
    load_index,
    refresh_fingerprints,
    save_index,
)


def git(repo: Path, *args: str) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env.update({"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"})
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
        env=env,
    )


class RefreshFingerprintsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.td = tempfile.TemporaryDirectory()
        self.addCleanup(self.td.cleanup)
        root = Path(self.td.name)
        sessions, targets = root / "sessions", root / "targets"
        sessions.mkdir()
        targets.mkdir()
        self.cfg = Config.from_env(
            home=root, sessions_dir=sessions, targets_dir=targets, workspace=root / "ws"
        )
        self.repo = targets / "demo"
        self.repo.mkdir()
        git(self.repo, "init", "-q")
        git(self.repo, "checkout", "-q", "-b", "main")
        (self.repo / "f.txt").write_text("one\n", encoding="utf-8")
        git(self.repo, "add", "f.txt")
        git(self.repo, "commit", "-q", "-m", "one")
        self.commit_a = git_text(self.repo, "rev-parse", "HEAD")
        index_targets(self.cfg)
        self.assertEqual(load_index(self.cfg)["snapshots"][0]["commit"], self.commit_a)

    def test_head_drift_before_pack_reindexes(self) -> None:
        (self.repo / "f.txt").write_text("two\n", encoding="utf-8")
        git(self.repo, "add", "f.txt")
        git(self.repo, "commit", "-q", "-m", "two")
        commit_b = git_text(self.repo, "rev-parse", "HEAD")
        self.assertNotEqual(commit_b, self.commit_a)

        idx = refresh_fingerprints(self.cfg)
        entry = idx["snapshots"][0]
        self.assertEqual(entry["commit"], commit_b, "pre-pack 必须以当前 HEAD 重建，不能用旧 commit")
        self.assertEqual(entry["fp"], fingerprint(self.repo))
        self.assertEqual(load_index(self.cfg)["snapshots"][0]["commit"], commit_b)

    def test_branch_remote_nested_drift_reindexes(self) -> None:
        """R2972（D6）：HEAD 之外的重建元数据漂移也必须触发整表重建。"""
        # branch / remote 漂移：index 必须刷新到当前值，不能写回旧值。
        for field, mutate, probe in (
            ("branch", lambda r: git(r, "checkout", "-q", "-b", "drift"),
             lambda r: git_text(r, "symbolic-ref", "--short", "HEAD")),
            ("repo", lambda r: git(r, "remote", "add", "origin", "https://example.invalid/drift.git"),
             lambda r: git_text(r, "remote", "get-url", "origin")),
        ):
            with self.subTest(field=field):
                save_index(self.cfg, {"version": 3, "snapshots": []})
                index_targets(self.cfg)
                before = dict(load_index(self.cfg)["snapshots"][0])
                mutate(self.repo)
                expected = probe(self.repo)
                self.assertNotEqual(before[field], expected)
                got = refresh_fingerprints(self.cfg)
                self.assertEqual(got["snapshots"][0][field], expected)
                self.assertEqual(load_index(self.cfg)["snapshots"][0][field], expected,
                                 f"{field} 旧元数据不得写回磁盘")

        # nested 漂移：索引声称 slim 且携带一个不存在的嵌套仓，refresh 必须
        # 重新发现并把 nested 归正（不得保留哨兵值）。
        save_index(self.cfg, {"version": 3, "snapshots": []})
        index_targets(self.cfg)
        before = dict(load_index(self.cfg)["snapshots"][0])
        sentinel = [{"path": "ghost", "commit": "0" * 40}]
        after = dict(before, mode="dirtar-slim", nested=sentinel)
        save_index(self.cfg, {"version": 3, "snapshots": [after]})
        got = refresh_fingerprints(self.cfg)
        self.assertNotEqual(got["snapshots"][0].get("nested"), sentinel)
        self.assertNotEqual(load_index(self.cfg)["snapshots"][0].get("nested"), sentinel,
                            "nested 哨兵值不得写回磁盘")

    def test_existing_non_git_target_is_dropped_from_index(self) -> None:
        """R3093（D6）：目录还在但 .git 被删，旧 slim 元数据必须丢弃。"""
        entry = dict(load_index(self.cfg)["snapshots"][0])
        shutil.rmtree(self.repo / ".git")

        # refresh 必须把「.git 消失」当漂移并回退 index_targets，而不是把
        # fp 刷成 head="" 后继续保留旧 commit/mode。
        idx = refresh_fingerprints(self.cfg)
        self.assertEqual(idx["snapshots"], [], "refresh 不得保留丢失 .git 的旧条目")
        self.assertEqual(load_index(self.cfg)["snapshots"], [])

        # 直接 index_targets 同样要丢弃；缺失目录仍按旧约定保留。
        save_index(self.cfg, {"version": 3, "snapshots": [entry]})
        idx = index_targets(self.cfg)
        self.assertEqual(idx["snapshots"], [], "index_targets 不得保留现有非 git 目录")

        shutil.rmtree(self.repo)
        save_index(self.cfg, {"version": 3, "snapshots": [entry]})
        idx = index_targets(self.cfg)
        self.assertEqual(
            [e["dir"] for e in idx["snapshots"]], ["demo"],
            "缺失目录仍保留以便后续恢复",
        )

    def test_slim_target_losing_git_is_dropped_before_pack(self) -> None:
        """R3093（D6）：slim 条目丢失 .git 后不得在恢复时复活旧 commit。"""
        remote = Path(self.td.name) / "demo-origin.git"
        subprocess.run(
            ["git", "clone", "-q", "--bare", str(self.repo), str(remote)],
            check=True,
            capture_output=True,
        )
        git(self.repo, "remote", "add", "origin", str(remote))
        index_targets(self.cfg)
        entry = load_index(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar-slim", entry)
        shutil.rmtree(self.repo / ".git")

        idx = refresh_fingerprints(self.cfg)
        self.assertEqual(idx["snapshots"], [], "slim 条目丢失 .git 后必须被移除")

    def test_entries_for_capture_skips_non_git_target(self) -> None:
        """R3093（D6）：即使索引陈旧，capture 也不能打包无法重建的目录。"""
        entry = dict(load_index(self.cfg)["snapshots"][0])
        shutil.rmtree(self.repo / ".git")
        idx = {"version": 3, "snapshots": [entry]}
        self.assertEqual(entries_for_capture(self.cfg, idx), [])

    def test_empty_index_is_not_treated_as_indexed(self) -> None:
        save_index(self.cfg, {"version": 3, "snapshots": []})
        idx = refresh_fingerprints(self.cfg)
        self.assertTrue(idx["snapshots"], "空 index 必须触发重新发现目标，不能静默丢 targets 段")
        self.assertEqual(idx["snapshots"][0]["dir"], "demo")


class SlimModeGitStateTest(unittest.TestCase):
    """R3120（D6）：slim 模式丢 .git 时，暂存/链接工作树必须回退全量。"""

    def setUp(self) -> None:
        self.td = tempfile.TemporaryDirectory()
        self.addCleanup(self.td.cleanup)
        root = Path(self.td.name)
        self.root = root
        sessions, targets = root / "sessions", root / "targets"
        sessions.mkdir()
        targets.mkdir()
        self.cfg = Config.from_env(
            home=root / "home",
            sessions_dir=sessions,
            targets_dir=targets,
            workspace=root / "ws",
        )
        self.targets = targets
        self.origin = root / "origin.git"
        subprocess.run(["git", "init", "-q", "--bare", str(self.origin)], check=True)
        subprocess.run(
            ["git", "-C", str(self.origin), "symbolic-ref", "HEAD", "refs/heads/main"],
            check=True,
        )
        self.repo = targets / "demo"
        self.repo.mkdir()
        git(self.repo, "init", "-q")
        git(self.repo, "checkout", "-q", "-b", "main")
        (self.repo / "f.txt").write_text("one\n", encoding="utf-8")
        git(self.repo, "add", "f.txt")
        git(self.repo, "commit", "-q", "-m", "one")
        git(self.repo, "remote", "add", "origin", str(self.origin))
        git(self.repo, "push", "-q", "-u", "origin", "main")

    def _capture_and_restore(self, index: dict, *, expect_error: bool = False) -> None:
        build = Build.create(self.cfg, "r3120")
        self.addCleanup(build.cleanup)
        section = capture_targets(self.cfg, index, build)
        self.assertIsNotNone(section)
        assert section is not None
        archive = build.assets / section.parts[0].name
        backup = self.root / "backup"
        backup.mkdir(exist_ok=True)
        shutil.move(str(self.targets / "demo"), str(backup / "demo"))
        stage = self.root / "stage"
        stage.mkdir(exist_ok=True)
        extract_tar([archive], stage, section.format, label="R3120 extract")
        if expect_error:
            with self.assertRaises(SnapshotError):
                restore._apply_targets(self.cfg, stage, index)
        else:
            restore._apply_targets(self.cfg, stage, index)

    def _store_snapshot_stash(self) -> str:
        """Recreate the stash an older snapshot round left behind."""
        (self.repo / "f.txt").write_text("snapshot-wip\n", encoding="utf-8")
        sha = git_text(self.repo, "stash", "create", "snapshot-1700000000")
        self.assertTrue(sha, "dirty worktree should produce a stash commit")
        git(self.repo, "stash", "store", "-m", "snapshot", sha)
        return sha

    def _local_branch_with_commit(self, branch: str = "keep-local") -> str:
        """Create a local branch whose tip is not on origin (needs a bundle)."""
        git(self.repo, "checkout", "-q", "-b", branch)
        (self.repo / f"{branch}.txt").write_text("local\n", encoding="utf-8")
        git(self.repo, "add", f"{branch}.txt")
        git(self.repo, "commit", "-q", "-m", f"{branch} commit")
        sha = git_text(self.repo, "rev-parse", "HEAD")
        git(self.repo, "checkout", "-q", "main")
        return sha

    def test_internal_snapshot_stash_is_pruned_and_user_stash_survives(self) -> None:
        """R3227（D6）：只清理 snapshot 自己建的 stash，用户 stash 原样保留。"""
        (self.repo / "f.txt").write_text("user-wip\n", encoding="utf-8")
        git(self.repo, "stash", "push", "-q", "-m", "keep-stash")
        self._store_snapshot_stash()
        self.assertEqual(len(git_text(self.repo, "stash", "list").splitlines()), 2)

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar-slim", "用户 stash 应由本地 ref pack 携带")
        self.assertTrue(entry["pack"], "用户 stash 必须写入本地 ref pack")
        self.assertTrue(entry["pack_idx"], "本地 ref pack 必须带索引")
        self.assertEqual(
            [s["message"] for s in entry["stashes"]], ["On main: keep-stash"]
        )
        listing = git_text(self.repo, "stash", "list")
        self.assertIn("keep-stash", listing)
        self.assertNotIn("snapshot-", listing, "内部快照 stash 不得继续堆积")
        self.assertEqual(
            git(self.repo, "show", "refs/stash:f.txt").stdout, "user-wip\n"
        )

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        self.assertIn("keep-stash", git_text(restored, "stash", "list"))
        self.assertEqual(
            git(restored, "show", "refs/stash:f.txt").stdout, "user-wip\n",
            "恢复后的 stash 内容必须原样保留",
        )

    def test_user_stash_whose_message_starts_with_snapshot_is_preserved(self) -> None:
        """R3227（D6）：消息里带 snapshot-数字 的用户 stash 不是内部标记。"""
        (self.repo / "f.txt").write_text("user-wip\n", encoding="utf-8")
        git(self.repo, "stash", "push", "-q", "-m", "snapshot-123")

        index_targets(self.cfg)
        listing = git_text(self.repo, "stash", "list")
        self.assertIn("snapshot-123", listing)
        self.assertEqual(
            git(self.repo, "show", "refs/stash:f.txt").stdout, "user-wip\n"
        )

    def test_internal_stash_no_longer_forces_full_mode(self) -> None:
        """R3227（D6）：清掉内部 stash 后，可达 commit 可回到 slim 包。"""
        self._store_snapshot_stash()

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(
            entry["mode"],
            "dirtar-slim",
            "内部 snapshot stash 不应再被当作需要保留的本地 ref",
        )
        self.assertEqual(git_text(self.repo, "stash", "list"), "")

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        self.assertEqual(
            (restored / "f.txt").read_text(encoding="utf-8").strip(), "snapshot-wip"
        )
        self.assertEqual(git_text(restored, "stash", "list"), "")

    def test_dirty_worktree_survives_without_snapshot_stash(self) -> None:
        """R3227（D6）：tar 已带工作树，索引不得再复制一份到 .git。"""
        git(self.repo, "branch", "keep-local")
        (self.repo / "f.txt").write_text("worktree-wip\n", encoding="utf-8")
        (self.repo / "new.txt").write_text("untracked\n", encoding="utf-8")

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar-slim")
        self.assertEqual(
            [ref["name"] for ref in entry["refs"]],
            ["refs/heads/keep-local"],
            "本地分支必须写进索引（此分支 tip 已在 origin，无需 bundle）",
        )
        self.assertEqual(
            git_text(self.repo, "stash", "list"), "", "索引阶段不得创建内部 stash"
        )

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        self.assertEqual(
            (restored / "f.txt").read_text(encoding="utf-8").strip(), "worktree-wip"
        )
        self.assertEqual(
            (restored / "new.txt").read_text(encoding="utf-8").strip(), "untracked"
        )
        self.assertEqual(
            git(restored, "branch", "--list", "keep-local").stdout.strip(),
            "keep-local",
            "脏工作树不能成为丢本地分支的理由",
        )

    def test_stash_cleanup_keeps_index_only_blobs(self) -> None:
        """R3227（D6）：有暂存 blob 时不得 gc，否则 index 会悬空。"""
        self._store_snapshot_stash()
        (self.repo / "f.txt").write_text("staged-only\n", encoding="utf-8")
        git(self.repo, "add", "f.txt")
        (self.repo / "f.txt").write_text("worktree\n", encoding="utf-8")
        blob = git_text(self.repo, "rev-parse", ":f.txt")

        index_targets(self.cfg)
        self.assertEqual(git_text(self.repo, "stash", "list"), "")
        proc = subprocess.run(
            ["git", "-C", str(self.repo), "cat-file", "-e", blob],
            capture_output=True,
            text=True,
        )
        self.assertEqual(
            proc.returncode,
            0,
            "暂存 blob 只被 .git/index 引用，清理 stash 后不得被 gc 删除",
        )

    def test_stash_gc_can_be_disabled(self) -> None:
        """R3227（D6）：gc 只回收空间，必须能用一个开关整体关掉。"""
        sha = self._store_snapshot_stash()

        with mock.patch.dict(os.environ, {"SNAPSHOT_TARGET_STASH_GC": "0"}):
            index_targets(self.cfg)
        self.assertEqual(git_text(self.repo, "stash", "list"), "")
        proc = subprocess.run(
            ["git", "-C", str(self.repo), "cat-file", "-e", sha],
            capture_output=True,
            text=True,
        )
        self.assertEqual(
            proc.returncode, 0, "禁用 gc 时旧 stash 对象应原样保留"
        )

    def test_staged_index_forces_full_mode_and_survives_restore(self) -> None:
        (self.repo / "f.txt").write_text("staged\n", encoding="utf-8")
        git(self.repo, "add", "f.txt")
        (self.repo / "f.txt").write_text("worktree\n", encoding="utf-8")
        self.assertEqual(git(self.repo, "show", ":f.txt").stdout.strip(), "staged")

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(
            entry["mode"],
            "dirtar",
            "暂存 blob 只存在 .git/index，必须走全量模式",
        )

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        self.assertEqual(
            (restored / "f.txt").read_text(encoding="utf-8").strip(),
            "worktree",
        )
        self.assertEqual(
            git(restored, "show", ":f.txt").stdout.strip(),
            "staged",
            "恢复后 index 里的暂存版本不得被 HEAD 覆盖",
        )

    def test_refresh_rechecks_staged_index_before_pack(self) -> None:
        """R3130（D6）：index 之后的暂存差异必须让 pre-pack refresh 回退全量。"""
        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar-slim", "干净工作树应先走 slim")

        # index_targets 与 pack 之间的窗口：先暂存，再改工作树，使 index 与
        # 工作树分叉。refresh_fingerprints 只重算 fp 时，slim 包会丢掉 staged blob。
        (self.repo / "f.txt").write_text("staged\n", encoding="utf-8")
        git(self.repo, "add", "f.txt")
        (self.repo / "f.txt").write_text("worktree\n", encoding="utf-8")

        refreshed = refresh_fingerprints(self.cfg)
        self.assertEqual(
            refreshed["snapshots"][0]["mode"],
            "dirtar",
            "pre-pack refresh 必须重新检查暂存差异，不能沿用旧 slim 模式",
        )

        self._capture_and_restore(refreshed)
        restored = self.targets / "demo"
        self.assertEqual(
            (restored / "f.txt").read_text(encoding="utf-8").strip(),
            "worktree",
        )
        self.assertEqual(
            git(restored, "show", ":f.txt").stdout.strip(),
            "staged",
            "refresh 回退全量后，恢复出的暂存版本不得被 HEAD 覆盖",
        )

    def test_local_branch_is_bundled_and_survives_restore(self) -> None:
        """R3229（D6）：本地分支不再强制全量，改由 refs bundle 重建。"""
        git(self.repo, "checkout", "-q", "-b", "keep-local")
        (self.repo / "local.txt").write_text("local\n", encoding="utf-8")
        git(self.repo, "add", "local.txt")
        git(self.repo, "commit", "-q", "-m", "local-only")
        local_commit = git_text(self.repo, "rev-parse", "HEAD")
        git(self.repo, "checkout", "-q", "main")

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(
            entry["mode"],
            "dirtar-slim",
            "本地分支可写入 bundle，不再需要整份 .git",
        )
        self.assertTrue(entry["pack"], "本地分支必须写入本地 ref pack")
        self.assertTrue(entry["pack_idx"], "本地 ref pack 必须带索引")
        self.assertEqual(
            entry["refs"],
            [
                {
                    "name": "refs/heads/keep-local",
                    "commit": local_commit,
                    "source": "bundle",
                }
            ],
        )
        self.assertEqual(entry["current_source"], "origin")

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        self.assertEqual(
            git(restored, "rev-parse", "keep-local").stdout.strip(),
            local_commit,
            "恢复后本地分支的提交不得丢失",
        )
        self.assertEqual(
            git(restored, "show", "keep-local:local.txt").stdout,
            "local\n",
        )

    def test_local_tag_still_forces_full_mode_and_survives_restore(self) -> None:
        """R3229（D6）：tag/notes 尚无重建契约，仍必须保留整份 .git。"""
        git(self.repo, "tag", "keep-tag")

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar", "本地 tag 必须回退全量")
        self.assertTrue(entry["nested"] == [])

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        self.assertEqual(git(restored, "tag", "--list", "keep-tag").stdout.strip(), "keep-tag")

    def test_refresh_reindexes_when_local_branch_appears(self) -> None:
        """R3229（D6）：index 到 pack 之间新增本地分支必须重建 refs/bundle。"""
        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar-slim", "干净工作树应先走 slim")
        self.assertEqual(entry["refs"], [])

        git(self.repo, "branch", "keep-local")
        refreshed = refresh_fingerprints(self.cfg)
        slim = refreshed["snapshots"][0]
        self.assertEqual(slim["mode"], "dirtar-slim")
        self.assertEqual(
            [ref["name"] for ref in slim["refs"]],
            ["refs/heads/keep-local"],
            "pre-pack refresh 必须把新本地分支写进索引",
        )
        self.assertEqual(
            slim["refs"][0]["source"], "origin",
            "分支 tip 在 origin 上时按 SHA 取回即可，不必生成 bundle",
        )
        self.assertEqual(slim["bundle"], "")

        self._capture_and_restore(refreshed)
        restored = self.targets / "demo"
        self.assertEqual(
            git(restored, "branch", "--list", "keep-local").stdout.strip(),
            "keep-local",
        )

    def test_refresh_recreates_tampered_pack(self) -> None:
        """R3256：pack 在索引前损坏/被替换时必须重建。"""
        self._local_branch_with_commit()
        index = index_targets(self.cfg)
        entry = index["snapshots"][0]
        pack = self.cfg.sessions_dir / "workspace-snapshots" / entry["pack"]
        self.assertTrue(pack.is_file())
        pack.chmod(0o644)
        pack.write_bytes(pack.read_bytes() + b"tamper")
        self.assertNotEqual(sha256_file(pack), entry["pack_sha256"])

        refreshed = refresh_fingerprints(self.cfg)
        new_entry = refreshed["snapshots"][0]
        self.assertEqual(new_entry["mode"], "dirtar-slim")
        rebuilt = self.cfg.sessions_dir / "workspace-snapshots" / new_entry["pack"]
        self.assertEqual(sha256_file(rebuilt), new_entry["pack_sha256"])
        self.assertTrue(rebuilt.is_file())
        self.assertEqual(
            git_text(self.repo, "branch", "--list", "keep-local").strip(),
            "keep-local",
            "重建索引不能改动目标仓库",
        )

    def test_nested_current_branch_is_bundled_and_survives_restore(self) -> None:
        """R3229（D6）：嵌套仓当前分支不在 origin 时由 bundle 重建。"""
        nested_origin = self.root / "nested-origin.git"
        subprocess.run(["git", "init", "-q", "--bare", str(nested_origin)], check=True)
        subprocess.run(
            ["git", "-C", str(nested_origin), "symbolic-ref", "HEAD", "refs/heads/main"],
            check=True,
        )
        nested = self.repo / "nested"
        nested.mkdir()
        git(nested, "init", "-q")
        git(nested, "checkout", "-q", "-b", "main")
        (nested / "base.txt").write_text("base\n", encoding="utf-8")
        git(nested, "add", "base.txt")
        git(nested, "commit", "-q", "-m", "base")
        git(nested, "remote", "add", "origin", str(nested_origin))
        git(nested, "push", "-q", "-u", "origin", "main")
        git(nested, "checkout", "-q", "-b", "nested-local")
        (nested / "nested-local.txt").write_text("branch\n", encoding="utf-8")
        git(nested, "add", "nested-local.txt")
        git(nested, "commit", "-q", "-m", "nested local branch")
        nested_branch_commit = git_text(nested, "rev-parse", "HEAD")
        git(nested, "checkout", "-q", "main")
        (nested / "data.txt").write_text("unpublished\n", encoding="utf-8")
        git(nested, "add", "data.txt")
        git(nested, "commit", "-q", "-m", "data")
        nested_commit = git_text(nested, "rev-parse", "HEAD")

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar-slim")
        self.assertEqual(len(entry["nested"]), 1)
        nested_entry = entry["nested"][0]
        self.assertEqual(nested_entry["dir"], "nested")
        self.assertEqual(nested_entry["current_source"], "bundle")
        self.assertTrue(nested_entry["pack"])
        self.assertTrue(nested_entry["pack_idx"])
        self.assertEqual(
            nested_entry["refs"],
            [
                {
                    "name": "refs/heads/nested-local",
                    "commit": nested_branch_commit,
                    "source": "bundle",
                }
            ],
            "当前分支由 current_source 携带，额外本地分支单独记录",
        )

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo" / "nested"
        self.assertEqual(git_text(restored, "rev-parse", "HEAD"), nested_commit)
        self.assertEqual(
            git_text(restored, "rev-parse", "nested-local"), nested_branch_commit
        )
        self.assertEqual(
            (restored / "data.txt").read_text(encoding="utf-8").strip(),
            "unpublished",
        )
        self.assertEqual(git_text(restored, "status", "--short"), "")

    def test_nested_bundled_current_with_stash_survives_restore(self) -> None:
        """R3229（D6）：嵌套仓当前分支和用户 stash 同时由 bundle 重建。"""
        nested_origin = self.root / "nested-stash-origin.git"
        subprocess.run(["git", "init", "-q", "--bare", str(nested_origin)], check=True)
        subprocess.run(
            ["git", "-C", str(nested_origin), "symbolic-ref", "HEAD", "refs/heads/main"],
            check=True,
        )
        nested = self.repo / "nested-stash"
        nested.mkdir()
        git(nested, "init", "-q")
        git(nested, "checkout", "-q", "-b", "main")
        (nested / "base.txt").write_text("base\n", encoding="utf-8")
        git(nested, "add", "base.txt")
        git(nested, "commit", "-q", "-m", "base")
        git(nested, "remote", "add", "origin", str(nested_origin))
        git(nested, "push", "-q", "-u", "origin", "main")
        (nested / "ahead.txt").write_text("ahead\n", encoding="utf-8")
        git(nested, "add", "ahead.txt")
        git(nested, "commit", "-q", "-m", "local ahead")
        nested_commit = git_text(nested, "rev-parse", "HEAD")
        (nested / "stashed.txt").write_text("stashed\n", encoding="utf-8")
        git(nested, "add", "stashed.txt")
        git(nested, "stash", "push", "-q", "-m", "keep-nested")
        stash_sha = git_text(nested, "rev-parse", "refs/stash")

        entry = index_targets(self.cfg)["snapshots"][0]
        nested_entry = entry["nested"][0]
        self.assertEqual(nested_entry["current_source"], "bundle")
        self.assertEqual(len(nested_entry["stashes"]), 1)
        self.assertEqual(nested_entry["stashes"][0]["commit"], stash_sha)

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo" / "nested-stash"
        self.assertEqual(git_text(restored, "rev-parse", "HEAD"), nested_commit)
        self.assertEqual(git_text(restored, "rev-parse", "refs/stash"), stash_sha)
        self.assertEqual(git_text(restored, "status", "--short"), "")
        self.assertEqual(
            git_text(restored, "stash", "list", "--format=%gs"),
            "On main: keep-nested",
        )

    def test_tampered_pack_index_during_restore_fails_closed(self) -> None:
        """R3256：idx 与 pack 的校验和错配时必须报错，不能装入坏索引。"""
        self._local_branch_with_commit()
        index = index_targets(self.cfg)
        entry = index["snapshots"][0]
        idx = self.cfg.sessions_dir / "workspace-snapshots" / entry["pack_idx"]
        self.assertTrue(idx.is_file())
        idx.chmod(0o644)
        data = bytearray(idx.read_bytes())
        raw = len(entry["pack"].rsplit("-", 1)[-1].split(".")[0]) // 2
        data[-2 * raw : -raw] = bytes([0x11]) * raw
        idx.write_bytes(data)
        # 同步篡改记录里的 sha256，逼恢复走到 pack/idx 校验和一致性检查。
        entry["pack_idx_sha256"] = sha256_file(idx)

        self._capture_and_restore(index, expect_error=True)

    def test_missing_pack_index_fails_closed(self) -> None:
        """R3256：pack 存在但 idx 缺失时必须报错，不能退回 30s 现场解包。"""
        self._local_branch_with_commit()
        index = index_targets(self.cfg)
        entry = index["snapshots"][0]
        idx = self.cfg.sessions_dir / "workspace-snapshots" / entry["pack_idx"]
        self.assertTrue(idx.is_file())
        idx.unlink()

        self._capture_and_restore(index, expect_error=True)

    def test_restored_pack_uses_prebuilt_index(self) -> None:
        """R3256：恢复直接装入保存端产出的 pack+idx。"""
        local = self._local_branch_with_commit()
        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        entry = index_targets(self.cfg)["snapshots"][0]
        digest = entry["pack"].rsplit("-", 1)[-1].split(".")[0]
        pack = restored / ".git" / "objects" / "pack" / f"pack-{digest}.pack"
        idx = restored / ".git" / "objects" / "pack" / f"pack-{digest}.idx"
        self.assertTrue(pack.is_file(), "恢复必须装入保存端的 pack")
        self.assertTrue(idx.is_file(), "恢复必须装入保存端的 idx")
        verify = subprocess.run(
            ["git", "-C", str(restored), "verify-pack", "-s", str(idx)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(verify.returncode, 0, verify.stderr)
        self.assertEqual(git_text(restored, "rev-parse", "keep-local"), local)

    def test_missing_pack_fails_closed(self) -> None:
        """R3256：pack 缺失时必须报错，不能静默丢本地分支。"""
        self._local_branch_with_commit()
        index = index_targets(self.cfg)
        entry = index["snapshots"][0]
        self.assertTrue(entry["pack"])
        pack = self.cfg.sessions_dir / "workspace-snapshots" / entry["pack"]
        self.assertTrue(pack.is_file())
        pack.unlink()

        self._capture_and_restore(index, expect_error=True)

    def test_tampered_pack_during_restore_fails_closed(self) -> None:
        """R3256：恢复时 pack 校验不符必须报错，不能静默丢本地分支。"""
        self._local_branch_with_commit()
        index = index_targets(self.cfg)
        entry = index["snapshots"][0]
        pack = self.cfg.sessions_dir / "workspace-snapshots" / entry["pack"]
        self.assertTrue(pack.is_file())
        pack.chmod(0o644)
        pack.write_bytes(pack.read_bytes() + b"tamper")

        self._capture_and_restore(index, expect_error=True)

    def test_missing_target_keeps_its_pack(self) -> None:
        """R3256：目标临时缺失时索引保留旧条目，pack/idx 不能被清理。"""
        self._local_branch_with_commit()
        index = index_targets(self.cfg)
        entry = index["snapshots"][0]
        pack = self.cfg.sessions_dir / "workspace-snapshots" / entry["pack"]
        idx = self.cfg.sessions_dir / "workspace-snapshots" / entry["pack_idx"]
        self.assertTrue(pack.is_file())
        self.assertTrue(idx.is_file())

        with tempfile.TemporaryDirectory() as outside:
            backup = Path(outside) / "demo"
            shutil.move(str(self.repo), str(backup))
            kept = index_targets(self.cfg)["snapshots"]
            shutil.move(str(backup), str(self.repo))
        self.assertEqual([item["dir"] for item in kept], ["demo"])
        self.assertEqual(kept[0]["pack"], entry["pack"])
        self.assertEqual(kept[0]["pack_idx"], entry["pack_idx"])
        self.assertTrue(
            pack.is_file() and idx.is_file(),
            "缺失目标的旧条目仍会被恢复使用，pack/idx 必须保留",
        )

    def test_local_only_nested_repo_keeps_git_in_parent_tar(self) -> None:
        """R3229（D6）：无 origin 的嵌套仓无法取回 prereq，必须保留 .git。"""
        nested = self.repo / "localnested"
        nested.mkdir()
        git(nested, "init", "-q")
        git(nested, "checkout", "-q", "-b", "main")
        (nested / "n.txt").write_text("nested\n", encoding="utf-8")
        git(nested, "add", "n.txt")
        git(nested, "commit", "-q", "-m", "nested")
        nested_commit = git_text(nested, "rev-parse", "HEAD")

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar-slim", "顶层仍可从 origin 重建")
        self.assertEqual(
            entry["nested"],
            [],
            "纯本地嵌套仓没有 owner 可作 prereq 来源，不能计划成 bundle",
        )
        self.assertEqual(
            [item["dir"] for item in entry["nested_seen"]], [],
            "未计划的嵌套仓不应出现在 seen 里",
        )

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo" / "localnested"
        self.assertEqual(git_text(restored, "rev-parse", "HEAD"), nested_commit)
        self.assertEqual(
            (restored / "n.txt").read_text(encoding="utf-8").strip(), "nested"
        )

    def test_linked_worktree_forces_full_mode_and_survives_restore(self) -> None:
        nested_origin = self.root / "nested.git"
        subprocess.run(["git", "init", "-q", "--bare", str(nested_origin)], check=True)
        subprocess.run(
            ["git", "-C", str(nested_origin), "symbolic-ref", "HEAD", "refs/heads/main"],
            check=True,
        )
        nested = self.repo / "nested"
        nested.mkdir()
        git(nested, "init", "-q")
        git(nested, "checkout", "-q", "-b", "main")
        (nested / "base.txt").write_text("base\n", encoding="utf-8")
        git(nested, "add", "base.txt")
        git(nested, "commit", "-q", "-m", "base")
        git(nested, "remote", "add", "origin", str(nested_origin))
        git(nested, "push", "-q", "-u", "origin", "main")

        worktree = self.repo / "nested-wt"
        git(nested, "worktree", "add", "-q", "-b", "wt", str(worktree))
        (worktree / "wt.txt").write_text("worktree\n", encoding="utf-8")
        git(worktree, "add", "wt.txt")
        git(worktree, "commit", "-q", "-m", "wt")
        git(worktree, "push", "-q", "-u", "origin", "wt")
        wt_commit = git(worktree, "rev-parse", "HEAD").stdout.strip()

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(
            entry["mode"],
            "dirtar",
            "链接工作树的 .git 元数据必须随全量包保留",
        )
        self.assertEqual(entry["nested"], [])

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo" / "nested-wt"
        status = subprocess.run(
            ["git", "-C", str(restored), "status", "--short"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(status.returncode, 0, status.stderr)
        self.assertEqual(git(restored, "symbolic-ref", "--short", "HEAD").stdout.strip(), "wt")
        self.assertEqual(git(restored, "rev-parse", "HEAD").stdout.strip(), wt_commit)
        self.assertEqual(
            (restored / "wt.txt").read_text(encoding="utf-8").strip(),
            "worktree",
        )

    def test_dangling_gitfile_does_not_force_full_mode(self) -> None:
        """R3229（D6）：指向已消失 gitdir 的 .git 文件没有可丢的元数据。

        proxyip 里残留七个 worktree 指针，其父仓 ``.git/worktrees`` 已被
        prune。它们不能把整份 ``.git`` 钉进全量包；指针本身按普通文件随
        工作树归档，恢复后保持原样。
        """
        stale = self.repo / "pcb-r9999"
        stale.mkdir()
        (stale / "keep.txt").write_text("keep\n", encoding="utf-8")
        pointer = "gitdir: /nonexistent/worktrees/pcb-r9999\n"
        (stale / ".git").write_text(pointer, encoding="utf-8")

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(
            entry["mode"],
            "dirtar-slim",
            "失效 worktree 指针不携带 .git 元数据，不应强制全量",
        )
        self.assertEqual(entry["nested"], [])

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        self.assertTrue((restored / ".git").is_dir(), "顶层 .git 应重建为目录")
        self.assertEqual(
            (restored / "pcb-r9999" / ".git").read_text(encoding="utf-8"),
            pointer,
            "失效指针必须原样保留，不能静默删除",
        )
        self.assertEqual(
            (restored / "pcb-r9999" / "keep.txt").read_text(encoding="utf-8"),
            "keep\n",
        )
        self.assertEqual(git_text(restored, "status", "--short"), "?? pcb-r9999/")

    def test_shallow_stash_bundle_marks_boundary_and_survives_restore(self) -> None:
        """R3229（D6）：浅克隆的 stash 基座是 shallow 边界。

        bundle 会带着基座的父指针却不含该对象；普通仓库 fetch 时会因缺少
        父提交失败。恢复必须先以 depth=1 取回边界并写入 .git/shallow，再解
        bundle，否则 stash 无法恢复。
        """
        # Keep the seed outside TARGETS_DIR.parent; otherwise adopt_work_targets
        # would move it into the target set and change the fixture.
        ext = tempfile.TemporaryDirectory()
        self.addCleanup(ext.cleanup)
        ext_root = Path(ext.name)
        origin = ext_root / "shallow.git"
        subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
        subprocess.run(
            ["git", "-C", str(origin), "symbolic-ref", "HEAD", "refs/heads/main"],
            check=True,
        )
        seed = ext_root / "shallow-seed"
        seed.mkdir()
        git(seed, "init", "-q")
        git(seed, "checkout", "-q", "-b", "main")
        (seed / "a.txt").write_text("one\n", encoding="utf-8")
        git(seed, "add", "a.txt")
        git(seed, "commit", "-q", "-m", "one")
        (seed / "a.txt").write_text("two\n", encoding="utf-8")
        git(seed, "add", "a.txt")
        git(seed, "commit", "-q", "-m", "two")
        tip = git_text(seed, "rev-parse", "HEAD")
        git(seed, "remote", "add", "origin", str(origin))
        git(seed, "push", "-q", "-u", "origin", "main")

        shallow_repo = ext_root / "shallow-work"
        subprocess.run(
            ["git", "clone", "-q", "--depth=1", f"file://{origin}", str(shallow_repo)],
            check=True,
        )
        shutil.rmtree(self.repo)
        shutil.move(str(shallow_repo), str(self.repo))
        self.assertEqual(
            git_text(self.repo, "rev-parse", "--is-shallow-repository"), "true"
        )
        (self.repo / "a.txt").write_text("wip\n", encoding="utf-8")
        git(self.repo, "stash", "push", "-q", "-m", "keep-shallow")
        stash_sha = git_text(self.repo, "rev-parse", "refs/stash")

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar-slim")
        self.assertEqual(
            entry["bundle_shallow"],
            [tip],
            "stash 基座是 shallow 边界，必须随索引记录",
        )

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        self.assertEqual(git_text(restored, "rev-parse", "refs/stash"), stash_sha)
        self.assertEqual(
            git_text(restored, "stash", "list", "--format=%gs"),
            "On main: keep-shallow",
        )
        self.assertIn("a.txt", git_text(restored, "stash", "show", "--stat"))
        git(restored, "stash", "pop", "-q")
        self.assertEqual(
            (restored / "a.txt").read_text(encoding="utf-8").strip(), "wip"
        )

    def test_shallow_head_behind_split_boundary_stays_slim(self) -> None:
        """R3234（D6）：浅克隆的两棵子图不连通时，origin 仍能服务当前提交。

        proxyip 的工作树停在旧 main（41c512a），它的父提交没取；origin/main
        的浅历史停在另一个边界（ce7522d）。`git branch -r --contains` 看不到
        两者之间的提交，旧判据把「本地不可见」当成「origin 没有」，把 400MB
        `.git` 钉进每一代目标包。直接向 upload-pack 发 dry-run want 才是恢复
        端真正需要的证据。
        """
        git(self.repo, "remote", "remove", "origin")
        shutil.rmtree(self.origin)
        subprocess.run(["git", "init", "-q", "--bare", str(self.origin)], check=True)
        subprocess.run(
            ["git", "-C", str(self.origin), "symbolic-ref", "HEAD", "refs/heads/main"],
            check=True,
        )
        # Build c1..c4 on origin; c1 becomes the worktree HEAD, c4 the tip.
        for n in range(2, 5):
            (self.repo / "f.txt").write_text(f"{n}\n", encoding="utf-8")
            git(self.repo, "add", "f.txt")
            git(self.repo, "commit", "-q", "-m", f"c{n}")
        git(self.repo, "remote", "add", "origin", str(self.origin))
        git(self.repo, "push", "-q", "-u", "origin", "main")
        tip = git_text(self.repo, "rev-parse", "HEAD")
        head = git_text(self.repo, "rev-parse", "HEAD~3")

        shallow = self.root / "shallow-demo"
        subprocess.run(
            ["git", "clone", "-q", "--depth=1", f"file://{self.origin}", str(shallow)],
            check=True,
        )
        # Fetch c1 at depth=1: a second, disconnected shallow root.  This is
        # the state left by a round that checked out an older commit.
        subprocess.run(
            ["git", "-C", str(shallow), "fetch", "-q", "--depth=1", "origin", head],
            check=True,
        )
        subprocess.run(
            ["git", "-C", str(shallow), "checkout", "-q", "-B", "main", head],
            check=True,
        )
        shutil.rmtree(self.repo)
        shutil.move(str(shallow), str(self.repo))
        self.assertEqual(
            git_text(self.repo, "rev-parse", "--is-shallow-repository"), "true"
        )
        self.assertEqual(
            git(self.repo, "branch", "-r", "--contains", head).stdout.strip(),
            "",
            "前置条件：两棵 shallow 子图不连通，本地看不到 origin/main 包含 c1",
        )

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(
            entry["mode"],
            "dirtar-slim",
            "origin 可服务当前提交时必须 slim，不能因为浅边界误判全量",
        )
        self.assertEqual(entry["current_source"], "origin")
        self.assertEqual(entry["commit"], head)
        self.assertEqual(entry["bundle"], "", "origin 可达的分支不需要 bundle")

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        self.assertEqual(git_text(restored, "rev-parse", "HEAD"), head)
        self.assertEqual(
            (restored / "f.txt").read_text(encoding="utf-8").strip(), "one"
        )
        self.assertNotEqual(git_text(restored, "rev-parse", "origin/main"), tip)

    def test_commit_only_on_other_remote_forces_full_mode_and_survives_restore(self) -> None:
        """R3159（D6）：slim 只从记录的 origin 取对象，upstream 可达不算数。"""
        upstream = self.root / "upstream.git"
        subprocess.run(["git", "init", "-q", "--bare", str(upstream)], check=True)
        subprocess.run(
            ["git", "-C", str(upstream), "symbolic-ref", "HEAD", "refs/heads/main"],
            check=True,
        )
        seed = self.root / "upstream-seed"
        seed.mkdir()
        git(seed, "init", "-q")
        git(seed, "checkout", "-q", "-b", "main")
        (seed / "upstream.txt").write_text("upstream\n", encoding="utf-8")
        git(seed, "add", "upstream.txt")
        git(seed, "commit", "-q", "-m", "upstream-only")
        upstream_commit = git_text(seed, "rev-parse", "HEAD")
        git(seed, "remote", "add", "origin", str(upstream))
        git(seed, "push", "-q", "-u", "origin", "main")

        git(self.repo, "remote", "add", "upstream", str(upstream))
        git(self.repo, "fetch", "-q", "upstream")
        git(self.repo, "checkout", "-q", "-B", "main", "upstream/main")
        self.assertEqual(git_text(self.repo, "rev-parse", "HEAD"), upstream_commit)

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(
            entry["mode"],
            "dirtar",
            "upstream 可达不等于 origin 可达；slim 恢复会取不到该 commit",
        )

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        self.assertEqual(git_text(restored, "rev-parse", "HEAD"), upstream_commit)
        self.assertEqual(
            git(restored, "show", "-s", "--format=%s", "HEAD").stdout.strip(),
            "upstream-only",
            "恢复后必须保留 upstream-only 的真实提交，不能落合成 fallback",
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
