"""R3233：shallow bundle 边界由 bundle 自带，不再先向 origin 空取。

`bundle_shallow` 记录的是“父提交不在包里”的边界提交本身，边界对象仍在
bundle 的 pack 中；只要在 fetch 前写入 `.git/shallow`，git 就不会去遍历缺失
的父提交。此前恢复流程先把每个边界从 origin depth=1 取回，proxyip 的
`.probe/pcb-data` 因此每轮多花约 20s。这里用真实 git 行为锁定：

* 边界在 bundle 内时，`restore_refs` 不得调用 `_fetch_shas`；
* 边界确实缺失时，仍然失败关闭，不能静默留下坏仓库。
"""

from __future__ import annotations

import hashlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot import target_refs  # noqa: E402


def _git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        timeout=60,
    )
    if check and proc.returncode != 0:
        raise AssertionError(f"git {args} failed in {repo}: {proc.stderr[-2000:]}")
    return proc


class ShallowBundleBoundaryTest(unittest.TestCase):
    maxDiff = None

    def _seed(self, tmp: Path, *, exclude_boundary: bool) -> tuple[Path, str, str]:
        """Create a repo with ``base <- boundary <- tip`` and a shallow marker."""
        work = tmp / "work"
        _git(tmp, "init", "-q", str(work))
        ident = ("-c", "user.name=opencode-ci", "-c", "user.email=ci@example.com")
        (work / "a.txt").write_text("base\n", encoding="utf-8")
        _git(work, *ident, "add", ".")
        _git(work, *ident, "commit", "-qm", "base")
        (work / "a.txt").write_text("boundary\n", encoding="utf-8")
        _git(work, *ident, "commit", "-qam", "boundary")
        boundary = _git(work, "rev-parse", "HEAD").stdout.strip()
        (work / "a.txt").write_text("tip\n", encoding="utf-8")
        _git(work, *ident, "commit", "-qam", "tip")
        tip = _git(work, "rev-parse", "HEAD").stdout.strip()
        _git(work, "branch", "-M", "main")
        # The source really is shallow at the boundary commit.
        (work / ".git" / "shallow").write_text(boundary + "\n", encoding="utf-8")
        bundle = tmp / "bundle" / "demo.bundle"
        bundle.parent.mkdir(parents=True)
        if exclude_boundary:
            _git(work, "bundle", "create", "-q", str(bundle), "main", "--not", boundary)
            assert (
                _git(work, "cat-file", "-e", f"{boundary}^{{commit}}", check=False).returncode
                == 0
            )
        else:
            _git(work, "bundle", "create", "-q", str(bundle), "main")
        return bundle, boundary, tip

    def _entry(self, bundle: Path, boundary: str, tip: str) -> dict[str, object]:
        digest = hashlib.sha256(bundle.read_bytes()).hexdigest()
        return {
            "commit": tip,
            "current_source": "bundle",
            "refs": [],
            "stashes": [],
            "bundle": "target-bundles/demo.bundle",
            "bundle_sha256": digest,
            "bundle_prereqs": [],
            "bundle_shallow": [boundary],
        }

    def test_boundary_in_bundle_skips_origin_fetch(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="shallow-bundle-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        bundle, boundary, tip = self._seed(tmp, exclude_boundary=False)
        bundle_root = tmp / "sessions" / "workspace-snapshots"
        dest = bundle_root / "target-bundles"
        dest.mkdir(parents=True)
        shutil.copy2(bundle, dest / "demo.bundle")
        repo = tmp / "restored"
        _git(tmp, "init", "-q", str(repo))

        seen: list[list[str]] = []
        real_fetch = target_refs._fetch_shas

        def guarded(repo_dir: Path, shas: list[str]) -> None:
            seen.append(list(shas))
            if boundary in shas:
                raise AssertionError("shallow boundary must come from the bundle")
            real_fetch(repo_dir, shas)

        with mock.patch.object(target_refs, "_fetch_shas", new=guarded):
            target_refs.restore_refs(
                repo,
                self._entry(bundle, boundary, tip),
                bundle_root,
                current_branch="main",
                current_source="bundle",
            )

        self.assertEqual(seen, [], "bundle carried the boundary; no origin fetch expected")
        self.assertEqual(_git(repo, "rev-parse", "refs/heads/main").stdout.strip(), tip)
        self.assertIn(
            boundary,
            (repo / ".git" / "shallow").read_text(encoding="utf-8").splitlines(),
        )

    def test_missing_boundary_still_fails_closed(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="shallow-missing-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        bundle, boundary, tip = self._seed(tmp, exclude_boundary=True)
        bundle_root = tmp / "sessions" / "workspace-snapshots"
        dest = bundle_root / "target-bundles"
        dest.mkdir(parents=True)
        shutil.copy2(bundle, dest / "demo.bundle")
        repo = tmp / "restored"
        _git(tmp, "init", "-q", str(repo))

        with mock.patch.object(target_refs, "_fetch_shas", new=lambda *_: None):
            with self.assertRaisesRegex(
                target_refs.SnapshotError,
                "cannot unbundle|shallow boundary is missing",
            ):
                target_refs.restore_refs(
                    repo,
                    self._entry(bundle, boundary, tip),
                    bundle_root,
                    current_branch="main",
                    current_source="bundle",
                )

    def test_legacy_bundle_without_boundary_recovers_from_origin(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="shallow-legacy-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        bundle, boundary, tip = self._seed(tmp, exclude_boundary=True)
        bundle_root = tmp / "sessions" / "workspace-snapshots"
        dest = bundle_root / "target-bundles"
        dest.mkdir(parents=True)
        shutil.copy2(bundle, dest / "demo.bundle")

        origin = tmp / "origin.git"
        _git(tmp, "init", "-q", "--bare", str(origin))
        shallow_file = tmp / "work" / ".git" / "shallow"
        marker = shallow_file.read_text(encoding="utf-8")
        # The seed only *marks* itself shallow; all objects (including base)
        # are present, so it can seed origin after temporarily dropping the
        # marker (git refuses to push a shallow commit).
        shallow_file.unlink()
        try:
            _git(
                tmp / "work",
                "push",
                "-q",
                f"file://{origin}",
                f"{boundary}:refs/heads/main",
            )
        finally:
            shallow_file.write_text(marker, encoding="utf-8")

        repo = tmp / "restored"
        _git(tmp, "init", "-q", str(repo))
        _git(repo, "remote", "add", "origin", f"file://{origin}")

        target_refs.restore_refs(
            repo,
            self._entry(bundle, boundary, tip),
            bundle_root,
            current_branch="main",
            current_source="bundle",
        )

        self.assertEqual(_git(repo, "rev-parse", "refs/heads/main").stdout.strip(), tip)
        self.assertIn(
            boundary,
            (repo / ".git" / "shallow").read_text(encoding="utf-8").splitlines(),
        )


if __name__ == "__main__":
    unittest.main()
