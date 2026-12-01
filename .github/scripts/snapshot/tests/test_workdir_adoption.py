"""R3184：`$HOME/work` 下新建的 git 仓库在保存时自动迁入 TARGETS_DIR。

`$HOME/work` 被环境快照排除，只有 `TARGETS_DIR` 里的工作区会进 targets 段。
运营者在 `$HOME/work/<name>` 新建项目后，如果保存时没人把它搬进 TARGETS_DIR，
下一轮恢复就会整目录消失。这里覆盖自动收养、别名持久化、幂等、冲突和回滚。
"""

from __future__ import annotations

import json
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

from snapshot import restore  # noqa: E402
from snapshot.capture import Build, capture_targets  # noqa: E402
from snapshot.config import Config  # noqa: E402
from snapshot.pack import extract_tar  # noqa: E402
from snapshot.targets_index import (  # noqa: E402
    ALIASES_NAME,
    adopt_work_targets,
    index_targets,
    load_index,
    refresh_fingerprints,
)


def git(repo: Path, *args: str) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env.update(
        {
            "GIT_AUTHOR_NAME": "t",
            "GIT_AUTHOR_EMAIL": "t@t",
            "GIT_COMMITTER_NAME": "t",
            "GIT_COMMITTER_EMAIL": "t@t",
        }
    )
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
        env=env,
    )


class WorkdirAdoptionTest(unittest.TestCase):
    def setUp(self) -> None:
        self.td = tempfile.TemporaryDirectory()
        self.addCleanup(self.td.cleanup)
        self.root = Path(self.td.name)
        self.sessions = self.root / "sessions"
        self.targets = self.root / "targets"
        self.sessions.mkdir()
        self.targets.mkdir()
        self.cfg = Config.from_env(
            home=self.root,
            sessions_dir=self.sessions,
            targets_dir=self.targets,
            workspace=self.root / "ws",
        )
        env = mock.patch.dict(os.environ, {"SNAPSHOT_ADOPT_WORK_TARGETS": "1"})
        env.start()
        self.addCleanup(env.stop)

    def _make_repo(self, repo: Path, marker: str = "new\n") -> Path:
        repo.mkdir()
        git(repo, "init", "-q")
        git(repo, "checkout", "-q", "-b", "main")
        (repo / "README.md").write_text(marker, encoding="utf-8")
        git(repo, "add", "README.md")
        git(repo, "commit", "-q", "-m", "init")
        return repo

    def _repo(self, name: str, marker: str = "new\n") -> Path:
        return self._make_repo(self.root / name, marker)

    def _aliases(self) -> dict:
        return json.loads(
            (self.sessions / "workspace-snapshots" / ALIASES_NAME).read_text(
                encoding="utf-8"
            )
        )

    def test_adopts_new_repo_and_records_alias(self) -> None:
        repo = self._repo("NewRepo")

        adopted = adopt_work_targets(self.cfg)

        self.assertEqual(adopted, ["NewRepo"])
        self.assertTrue(repo.is_symlink(), "原路径必须变成符号链接")
        self.assertEqual(os.readlink(repo), "targets/NewRepo")
        moved = self.targets / "NewRepo"
        self.assertTrue((moved / ".git").is_dir())
        self.assertEqual(
            (moved / "README.md").read_text(encoding="utf-8"), "new\n"
        )
        self.assertEqual(
            self._aliases(),
            {"version": 1, "links": [{"target": "NewRepo", "link": "NewRepo"}]},
        )

        self.assertEqual(adopt_work_targets(self.cfg), [], "第二次必须幂等")
        self.assertEqual(len(self._aliases()["links"]), 1, "别名不得重复追加")

    def test_index_targets_adopts_before_scanning(self) -> None:
        self._repo("NewRepo")

        index = index_targets(self.cfg)

        self.assertEqual([entry["dir"] for entry in index["snapshots"]], ["NewRepo"])
        self.assertTrue((self.root / "NewRepo").is_symlink())
        self.assertEqual(
            [entry["dir"] for entry in load_index(self.cfg)["snapshots"]],
            ["NewRepo"],
        )

    def test_refresh_fingerprints_adopts_and_reindexes(self) -> None:
        existing = self.targets / "Existing"
        existing.mkdir()
        git(existing, "init", "-q")
        git(existing, "checkout", "-q", "-b", "main")
        (existing / "f.txt").write_text("old\n", encoding="utf-8")
        git(existing, "add", "f.txt")
        git(existing, "commit", "-q", "-m", "old")
        index_targets(self.cfg)

        self._repo("NewRepo")
        refreshed = refresh_fingerprints(self.cfg)

        self.assertEqual(
            [entry["dir"] for entry in refreshed["snapshots"]],
            ["Existing", "NewRepo"],
            "pre-pack refresh 收养新仓库后必须整表重建，不能只刷旧条目",
        )
        self.assertTrue((self.root / "NewRepo").is_symlink())

    def test_adopted_alias_survives_capture_and_restore(self) -> None:
        repo = self._repo("NewRepo", marker="kept\n")
        index = index_targets(self.cfg)
        build = Build.create(self.cfg, "r3184")
        self.addCleanup(build.cleanup)
        section = capture_targets(self.cfg, index, build)
        self.assertIsNotNone(section)
        assert section is not None
        archive = build.assets / section.parts[0].name
        stage = self.root / "stage"
        stage.mkdir()
        extract_tar([archive], stage, section.format, label="R3184 extract")

        # 模拟下一轮：TARGETS_DIR 清空，上一轮的工作路径也随 $HOME/work 消失。
        repo.unlink()
        shutil.rmtree(self.targets / "NewRepo")
        restore._apply_targets(self.cfg, stage, index)

        restored = self.root / "NewRepo"
        self.assertTrue(restored.is_symlink(), "恢复后必须重建原工作路径")
        self.assertEqual(
            (restored / "README.md").read_text(encoding="utf-8"), "kept\n"
        )

    def test_skips_non_repo_symlink_gitfile_and_infra(self) -> None:
        plain = self.root / "plain"
        plain.mkdir()
        (plain / "note.txt").write_text("keep\n", encoding="utf-8")
        somewhere = self.root / "elsewhere"
        somewhere.mkdir()
        linked = self.root / "linked"
        linked.symlink_to(somewhere, target_is_directory=True)
        worktree_like = self.root / "WorktreeLike"
        worktree_like.mkdir()
        (worktree_like / ".git").write_text("gitdir: /somewhere\n", encoding="utf-8")
        unsafe = self.root / "bad name"
        unsafe.mkdir()
        (unsafe / ".git").mkdir()

        adopted = adopt_work_targets(self.cfg)

        self.assertEqual(adopted, [])
        self.assertFalse((self.targets / "plain").exists())
        self.assertTrue(plain.is_dir() and not plain.is_symlink())
        self.assertTrue(linked.is_symlink())
        self.assertFalse((self.targets / "linked").exists())
        self.assertTrue(worktree_like.is_dir() and not worktree_like.is_symlink())
        self.assertFalse((self.targets / "WorktreeLike").exists())
        self.assertFalse((self.targets / "bad name").exists())

    def test_skips_configured_sessions_and_workspace_paths(self) -> None:
        work = self.root / "work"
        work.mkdir()
        sessions = self._make_repo(work / "ocs")
        workspace_parent = self._make_repo(work / "checkout")
        targets = work / "targets"
        targets.mkdir()
        cfg = Config.from_env(
            home=self.root,
            sessions_dir=sessions,
            targets_dir=targets,
            workspace=workspace_parent / "repo",
        )

        self.assertEqual(adopt_work_targets(cfg), [])
        self.assertTrue(sessions.is_dir() and not sessions.is_symlink())
        self.assertTrue(
            workspace_parent.is_dir() and not workspace_parent.is_symlink()
        )
        self.assertEqual(list(targets.iterdir()), [])

    def test_collision_leaves_both_copies_intact(self) -> None:
        repo = self._repo("Dup", marker="new\n")
        existing = self.targets / "Dup"
        existing.mkdir()
        (existing / "README.md").write_text("old\n", encoding="utf-8")

        adopted = adopt_work_targets(self.cfg)

        self.assertEqual(adopted, [])
        self.assertFalse(repo.is_symlink())
        self.assertEqual((repo / "README.md").read_text(encoding="utf-8"), "new\n")
        self.assertEqual(
            (existing / "README.md").read_text(encoding="utf-8"), "old\n"
        )

    def test_symlink_failure_rolls_the_move_back(self) -> None:
        repo = self._repo("Rollback")

        with mock.patch.object(Path, "symlink_to", side_effect=OSError("denied")):
            adopted = adopt_work_targets(self.cfg)

        self.assertEqual(adopted, [])
        self.assertTrue(repo.is_dir() and not repo.is_symlink())
        self.assertFalse((self.targets / "Rollback").exists())
        self.assertFalse(
            (self.sessions / "workspace-snapshots" / ALIASES_NAME).exists()
        )

    def test_invalid_alias_table_is_not_clobbered(self) -> None:
        path = self.sessions / "workspace-snapshots" / ALIASES_NAME
        path.parent.mkdir(parents=True)
        path.write_text("{not json", encoding="utf-8")
        repo = self._repo("Keep")

        adopted = adopt_work_targets(self.cfg)

        self.assertEqual(adopted, ["Keep"])
        self.assertTrue(repo.is_symlink())
        self.assertEqual(path.read_text(encoding="utf-8"), "{not json")

    def test_existing_alias_entries_are_preserved(self) -> None:
        path = self.sessions / "workspace-snapshots" / ALIASES_NAME
        path.parent.mkdir(parents=True)
        path.write_text(
            json.dumps(
                {"version": 1, "links": [{"target": "Old", "link": "Old"}]}
            ),
            encoding="utf-8",
        )
        self._repo("NewRepo")

        adopt_work_targets(self.cfg)

        self.assertEqual(
            self._aliases()["links"],
            [
                {"target": "Old", "link": "Old"},
                {"target": "NewRepo", "link": "NewRepo"},
            ],
        )


if __name__ == "__main__":
    unittest.main()
