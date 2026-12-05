"""R3023（D6）：nested slim 重建循环的生产行为测试。

restore._rebuild_slim() 的 nested 分支此前没有行为测试：restore-guard 的静态
锁只命中顶层 `git(target, "fetch", ...)`，shell nested-git 测试自己复刻了重建
循环而不调用生产函数。删掉 nested fetch/update-ref 循环后全量仍绿，但恢复出的
嵌套仓库会缺 .git / HEAD 错，随后非 strict fp 刷新把错误状态写回索引。
这里直接调用生产 _rebuild_slim()，断言嵌套 .git、HEAD、depth-1 与工作树保留。
"""

from __future__ import annotations

import hashlib
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot import restore  # noqa: E402
from snapshot.config import Config  # noqa: E402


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


class NestedSlimRebuildTest(unittest.TestCase):
    maxDiff = None

    def test_nested_slim_rebuild_uses_production_fetch_and_update_ref(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="nested-slim-"))
        self.addCleanup(shutil.rmtree, tmp, True)

        origin = tmp / "nested-origin.git"
        work = tmp / "seed"
        _git(tmp, "init", "-q", "--bare", str(origin))
        _git(origin, "symbolic-ref", "HEAD", "refs/heads/main")
        _git(tmp, "clone", "-q", str(origin), str(work))
        (work / "base.txt").write_text("base\n", encoding="utf-8")
        ident = ("-c", "user.name=opencode-ci", "-c", "user.email=ci@example.com")
        _git(work, *ident, "add", ".")
        _git(work, *ident, "commit", "-qm", "init")
        _git(work, "branch", "-M", "main")
        _git(work, "push", "-qu", "origin", "main")
        commit = _git(work, "rev-parse", "HEAD").stdout.strip()

        sub = tmp / "targets" / "top" / "nested"
        sub.mkdir(parents=True)
        (sub / "base.txt").write_text("changed\n", encoding="utf-8")
        (sub / ".probe").write_text("probe\n", encoding="utf-8")

        cfg = Config.from_env(targets_dir=str(tmp / "targets"))
        restore._rebuild_slim(
            cfg,
            {
                "dir": "top",
                "nested": [
                    {
                        "dir": "nested",
                        "repo": str(origin),
                        "branch": "main",
                        "commit": commit,
                    }
                ],
            },
        )

        self.assertTrue((sub / ".git").exists(), "nested .git must be rebuilt")
        self.assertEqual(_git(sub, "rev-parse", "HEAD").stdout.strip(), commit)
        self.assertEqual(_git(sub, "rev-list", "--count", "HEAD").stdout.strip(), "1")
        status = _git(sub, "status", "--short").stdout
        self.assertIn(" M base.txt", status)
        self.assertIn("?? .probe", status)


class BundleOnlyRebuildTest(unittest.TestCase):
    """R3233: bundle-sourced current branches must not touch origin.

    The bundle is the only authority for a branch that is ahead of origin
    (proxyip/.probe/pcb-data).  Fetching that commit from origin can never
    succeed and cost 20.4s in production before GitHub answered "not our ref".
    These tests fail if ``_rebuild_slim`` issues any origin fetch.
    """

    maxDiff = None

    def _seed_unpushed_bundle(
        self, tmp: Path, name: str
    ) -> tuple[Path, str, str, str]:
        origin = tmp / f"{name}-origin.git"
        work = tmp / f"{name}-seed"
        _git(tmp, "init", "-q", "--bare", str(origin))
        _git(origin, "symbolic-ref", "HEAD", "refs/heads/main")
        _git(tmp, "clone", "-q", str(origin), str(work))
        (work / "base.txt").write_text("base\n", encoding="utf-8")
        ident = ("-c", "user.name=opencode-ci", "-c", "user.email=ci@example.com")
        _git(work, *ident, "add", ".")
        _git(work, *ident, "commit", "-qm", "init")
        _git(work, "branch", "-M", "main")
        commit = _git(work, "rev-parse", "HEAD").stdout.strip()
        bundle = (
            tmp
            / "sessions"
            / "workspace-snapshots"
            / "target-bundles"
            / f"{name}.bundle"
        )
        bundle.parent.mkdir(parents=True, exist_ok=True)
        _git(work, "bundle", "create", "-q", str(bundle), "--all")
        digest = hashlib.sha256(bundle.read_bytes()).hexdigest()
        return origin, commit, f"target-bundles/{name}.bundle", digest

    def _entry(
        self,
        origin: Path,
        commit: str,
        bundle: str,
        digest: str,
        *,
        nested: list[dict[str, object]] | None = None,
    ) -> dict[str, object]:
        entry: dict[str, object] = {
            "dir": "top",
            "repo": str(origin),
            "branch": "main",
            "commit": commit,
            "current_source": "bundle",
            "bundle": bundle,
            "bundle_sha256": digest,
            "refs": [],
            "stashes": [],
        }
        if nested is not None:
            entry["nested"] = nested
        return entry

    def test_bundle_current_skips_origin_fetch_top_and_nested(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="bundle-skip-"))
        self.addCleanup(shutil.rmtree, tmp, True)

        top_origin, top_commit, top_bundle, top_sha = self._seed_unpushed_bundle(
            tmp, "top"
        )
        nested_origin, nested_commit, nested_bundle, nested_sha = (
            self._seed_unpushed_bundle(tmp, "nested")
        )

        top = tmp / "targets" / "top"
        top.mkdir(parents=True)
        (top / "base.txt").write_text("base\n", encoding="utf-8")
        sub = top / "nested"
        sub.mkdir()
        (sub / "base.txt").write_text("base\n", encoding="utf-8")

        cfg = Config.from_env(
            targets_dir=str(tmp / "targets"), sessions_dir=str(tmp / "sessions")
        )
        calls: list[tuple[Path, tuple[str, ...]]] = []
        real_git = restore.git

        def guarded(repo: Path, *args: str, **kwargs: object):
            calls.append((Path(repo), args))
            if args[:1] == ("fetch",) and "origin" in args:
                raise AssertionError(f"unexpected origin fetch: {args}")
            return real_git(repo, *args, **kwargs)

        nested_entry = {
            "dir": "nested",
            "repo": str(nested_origin),
            "branch": "main",
            "commit": nested_commit,
            "current_source": "bundle",
            "bundle": nested_bundle,
            "bundle_sha256": nested_sha,
            "refs": [],
            "stashes": [],
        }
        with mock.patch.object(restore, "git", new=guarded):
            restore._rebuild_slim(
                cfg,
                self._entry(
                    top_origin, top_commit, top_bundle, top_sha, nested=[nested_entry]
                ),
            )

        self.assertFalse(
            [args for _, args in calls if args[:1] == ("fetch",)],
            "bundle-only rebuild must not fetch from origin",
        )
        self.assertEqual(_git(top, "rev-parse", "HEAD").stdout.strip(), top_commit)
        self.assertEqual(_git(sub, "rev-parse", "HEAD").stdout.strip(), nested_commit)
        self.assertEqual(
            _git(top, "status", "--short", "--", "base.txt").stdout, ""
        )
        self.assertEqual(_git(sub, "status", "--short").stdout, "")
        # The commits really are absent from origin; the bundle supplied them.
        for origin, commit in ((top_origin, top_commit), (nested_origin, nested_commit)):
            proc = _git(origin, "cat-file", "-e", f"{commit}^{{commit}}", check=False)
            self.assertNotEqual(proc.returncode, 0, "seed commit must be unpushed")

    def test_bundle_source_without_bundle_fails_closed(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="bundle-missing-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        top = tmp / "targets" / "top"
        top.mkdir(parents=True)
        (top / "base.txt").write_text("base\n", encoding="utf-8")
        cfg = Config.from_env(
            targets_dir=str(tmp / "targets"), sessions_dir=str(tmp / "sessions")
        )
        entry = {
            "dir": "top",
            "branch": "main",
            "commit": "a" * 40,
            "current_source": "bundle",
            "refs": [],
            "stashes": [],
        }
        real_git = restore.git

        def guarded(repo: Path, *args: str, **kwargs: object):
            if args[:1] == ("fetch",) and "origin" in args:
                raise AssertionError(f"unexpected origin fetch: {args}")
            return real_git(repo, *args, **kwargs)

        with mock.patch.object(restore, "git", new=guarded):
            with self.assertRaisesRegex(restore.SnapshotError, "no local-ref artifact"):
                restore._rebuild_slim(cfg, entry)

    def test_bundle_source_missing_bundle_file_fails_closed(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="bundle-gone-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        top = tmp / "targets" / "top"
        top.mkdir(parents=True)
        (top / "base.txt").write_text("base\n", encoding="utf-8")
        cfg = Config.from_env(
            targets_dir=str(tmp / "targets"), sessions_dir=str(tmp / "sessions")
        )
        entry = {
            "dir": "top",
            "branch": "main",
            "commit": "b" * 40,
            "current_source": "bundle",
            "bundle": "target-bundles/absent.bundle",
            "bundle_sha256": "c" * 64,
            "refs": [],
            "stashes": [],
        }
        real_git = restore.git

        def guarded(repo: Path, *args: str, **kwargs: object):
            if args[:1] == ("fetch",) and "origin" in args:
                raise AssertionError(f"unexpected origin fetch: {args}")
            return real_git(repo, *args, **kwargs)

        with mock.patch.object(restore, "git", new=guarded):
            with self.assertRaisesRegex(restore.SnapshotError, "bundle is missing"):
                restore._rebuild_slim(cfg, entry)


class NestedRebuildConcurrencyTest(unittest.TestCase):
    def test_nested_rebuilds_start_before_top_level_fetch_returns(self) -> None:
        # R3261: nested repos used to rebuild strictly after the top-level
        # fetch.  Their .git dirs are independent, so the nested workers must
        # already be running while the top-level fetch is still blocked.
        tmp = Path(tempfile.mkdtemp(prefix="nested-concurrent-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        targets = tmp / "targets"
        (targets / "top" / "n1").mkdir(parents=True)
        (targets / "top" / "n2").mkdir(parents=True)
        cfg = Config.from_env(targets_dir=str(targets), sessions_dir=str(tmp / "sessions"))

        started: list[str] = []
        lock = threading.Lock()
        both_started = threading.Event()
        top_waiting = threading.Event()

        def fake_nested(cfg, target, name, nested, bundle_root):
            with lock:
                started.append(str(nested["dir"]))
                if len(started) == 2:
                    both_started.set()
            self.assertTrue(top_waiting.wait(5), "top-level fetch never started")
            time.sleep(0.02)

        def fake_fetch(repo, *args, **kwargs):
            top_waiting.set()
            self.assertTrue(
                both_started.wait(5),
                "nested rebuilds must start before the top-level fetch returns",
            )
            return mock.Mock(returncode=0)

        entry = {
            "dir": "top",
            "repo": "https://example.invalid/top.git",
            "branch": "main",
            "commit": "a" * 40,
            "nested": [{"dir": "n1"}, {"dir": "n2"}],
        }
        with mock.patch.object(restore, "_rebuild_nested_slim", side_effect=fake_nested), \
             mock.patch.object(restore, "fetch_blobless", side_effect=fake_fetch), \
             mock.patch.object(restore, "git", return_value=mock.Mock(returncode=0)), \
             mock.patch.object(restore, "_slim_attach"):
            restore._rebuild_slim(cfg, entry)

        self.assertEqual(sorted(started), ["n1", "n2"])


if __name__ == "__main__":
    unittest.main()
