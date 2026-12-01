"""R3183：目标工作区别名（$HOME/work/<name> -> TARGETS_DIR/<name>）恢复。

运营者把项目放在 `$HOME/work/Car`；这份工作区不在 TARGETS_DIR，环境快照又
明确排除 `./work`，所以每轮 CI 都会整目录消失。项目搬进 TARGETS_DIR 后，
恢复必须把原路径的符号链接一并重建，否则会话里的 `cd $HOME/work/Car` 仍然
失败，看起来还是“新文件丢了”。
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot import restore  # noqa: E402
from snapshot.config import Config  # noqa: E402


class TargetAliasTest(unittest.TestCase):
    def setUp(self) -> None:
        self.td = tempfile.TemporaryDirectory()
        self.addCleanup(self.td.cleanup)
        self.root = Path(self.td.name)
        self.sessions = self.root / "sessions"
        self.targets = self.root / "targets"
        (self.sessions / "workspace-snapshots").mkdir(parents=True)
        self.targets.mkdir()
        self.cfg = Config.from_env(
            home=self.root,
            sessions_dir=self.sessions,
            targets_dir=self.targets,
            workspace=self.root / "ws",
        )

    def _aliases(self, links: object) -> None:
        (self.sessions / "workspace-snapshots/aliases.json").write_text(
            json.dumps({"version": 1, "links": links}), encoding="utf-8"
        )

    def _target(self, name: str = "Car") -> Path:
        target = self.targets / name
        target.mkdir()
        (target / "README.md").write_text("car\n", encoding="utf-8")
        return target

    def test_restores_symlink_to_original_work_path(self) -> None:
        target = self._target()
        self._aliases([{"target": "Car", "link": "Car"}])

        restore._apply_target_aliases(self.cfg)

        link = self.root / "Car"
        self.assertTrue(link.is_symlink(), "恢复后原工作路径必须是符号链接")
        self.assertEqual(link.resolve(), target.resolve())
        # 通过别名访问，内容和目标工作区一致。
        self.assertEqual((link / "README.md").read_text(encoding="utf-8"), "car\n")

    def test_keeps_existing_correct_symlink(self) -> None:
        target = self._target()
        link = self.root / "Car"
        link.symlink_to(os.path.relpath(target, self.root), target_is_directory=True)
        self._aliases([{"target": "Car", "link": "Car"}])

        restore._apply_target_aliases(self.cfg)

        self.assertTrue(link.is_symlink())
        self.assertEqual(link.resolve(), target.resolve())

    def test_refuses_to_replace_real_directory(self) -> None:
        self._target()
        real = self.root / "Car"
        real.mkdir()
        (real / "keep.txt").write_text("do not delete\n", encoding="utf-8")
        self._aliases([{"target": "Car", "link": "Car"}])

        restore._apply_target_aliases(self.cfg)

        self.assertFalse(real.is_symlink(), "已有真实目录绝不能被别名替换")
        self.assertEqual((real / "keep.txt").read_text(encoding="utf-8"), "do not delete\n")

    def test_rejects_unsafe_or_missing_links(self) -> None:
        self._target()
        self._target("Other")
        self._aliases(
            [
                {"target": "Car", "link": "../escape"},
                {"target": "Car", "link": "/abs/Car"},
                {"target": "Car", "link": "targets/Car"},
                {"target": "Car", "link": "_temp/Car"},
                {"target": "Car", "link": "sessions/Car"},
                {"target": "Missing", "link": "Missing"},
            ]
        )

        restore._apply_target_aliases(self.cfg)

        self.assertFalse((self.root / "escape").exists())
        self.assertFalse((self.root / "abs").exists())
        self.assertFalse((self.root / "targets" / "Car").is_symlink())
        self.assertFalse((self.root / "_temp").exists())
        self.assertFalse((self.root / "sessions" / "Car").exists())
        self.assertFalse((self.root / "Missing").exists())

    def test_malformed_alias_file_is_ignored(self) -> None:
        self._target()
        (self.sessions / "workspace-snapshots/aliases.json").write_text("[]", encoding="utf-8")
        restore._apply_target_aliases(self.cfg)
        self.assertFalse((self.root / "Car").exists())

        (self.sessions / "workspace-snapshots/aliases.json").write_text("{", encoding="utf-8")
        restore._apply_target_aliases(self.cfg)
        self.assertFalse((self.root / "Car").exists())


if __name__ == "__main__":
    unittest.main()
