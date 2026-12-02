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

    def _capture_and_restore(self, index: dict) -> None:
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
        restore._apply_targets(self.cfg, stage, index)

    def _store_snapshot_stash(self) -> str:
        """Recreate the stash an older snapshot round left behind."""
        (self.repo / "f.txt").write_text("snapshot-wip\n", encoding="utf-8")
        sha = git_text(self.repo, "stash", "create", "snapshot-1700000000")
        self.assertTrue(sha, "dirty worktree should produce a stash commit")
        git(self.repo, "stash", "store", "-m", "snapshot", sha)
        return sha

    def test_internal_snapshot_stash_is_pruned_and_user_stash_survives(self) -> None:
        """R3227（D6）：只清理 snapshot 自己建的 stash，用户 stash 原样保留。"""
        (self.repo / "f.txt").write_text("user-wip\n", encoding="utf-8")
        git(self.repo, "stash", "push", "-q", "-m", "keep-stash")
        self._store_snapshot_stash()
        self.assertEqual(len(git_text(self.repo, "stash", "list").splitlines()), 2)

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar", "用户 stash 仍必须回退全量")
        listing = git_text(self.repo, "stash", "list")
        self.assertIn("keep-stash", listing)
        self.assertNotIn("snapshot-", listing, "内部快照 stash 不得继续堆积")
        self.assertEqual(
            git(self.repo, "show", "refs/stash:f.txt").stdout, "user-wip\n"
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
        self.assertEqual(entry["mode"], "dirtar")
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

    def test_local_branch_forces_full_mode_and_survives_restore(self) -> None:
        """R3150（D6）：slim 重建只取当前分支，本地分支/提交不得丢失。"""
        git(self.repo, "checkout", "-q", "-b", "keep-local")
        (self.repo / "local.txt").write_text("local\n", encoding="utf-8")
        git(self.repo, "add", "local.txt")
        git(self.repo, "commit", "-q", "-m", "local-only")
        local_commit = git_text(self.repo, "rev-parse", "HEAD")
        git(self.repo, "checkout", "-q", "main")

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(
            entry["mode"],
            "dirtar",
            "本地分支只存在于 .git，slim 包必须回退全量",
        )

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

    def test_local_tag_and_stash_force_full_mode_and_survive_restore(self) -> None:
        """R3150（D6）：tag/stash 与本地分支同属 slim 无法重建的 .git 状态。"""
        git(self.repo, "tag", "keep-tag")
        (self.repo / "f.txt").write_text("stashed\n", encoding="utf-8")
        git(self.repo, "stash", "push", "-q", "-m", "keep-stash")

        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar", "本地 tag/stash 必须回退全量")

        self._capture_and_restore(index_targets(self.cfg))
        restored = self.targets / "demo"
        self.assertEqual(git(restored, "tag", "--list", "keep-tag").stdout.strip(), "keep-tag")
        self.assertIn("keep-stash", git(restored, "stash", "list").stdout)
        self.assertEqual(git(restored, "show", "refs/stash:f.txt").stdout, "stashed\n")

    def test_refresh_rechecks_local_branch_before_pack(self) -> None:
        """R3150（D6）：index 到 pack 之间新增本地分支也必须回退全量。"""
        entry = index_targets(self.cfg)["snapshots"][0]
        self.assertEqual(entry["mode"], "dirtar-slim", "干净工作树应先走 slim")

        git(self.repo, "branch", "keep-local")
        refreshed = refresh_fingerprints(self.cfg)
        self.assertEqual(
            refreshed["snapshots"][0]["mode"],
            "dirtar",
            "pre-pack refresh 必须重新检查本地 refs，不能沿用旧 slim 模式",
        )

        self._capture_and_restore(refreshed)
        restored = self.targets / "demo"
        self.assertEqual(
            git(restored, "branch", "--list", "keep-local").stdout.strip(),
            "keep-local",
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
