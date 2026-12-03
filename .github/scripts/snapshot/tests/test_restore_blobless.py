"""R3247：slim 恢复只取 commit/tree，不再重复下载工作树里的 blob。

生产证据：13:55 的恢复总耗时 73s，其中 proxyip 重建 47.9s —— 顶层两个
origin 本地分支 `restore_refs` 22.8s（每个 SHA ~7s），嵌套
`.probe/pcb-data` 按 SHA 取 19.5s；而 `--filter=blob:none` 两者都只要
0.2-0.4s。slim tar 已带完整工作树，重建 `.git` 只需要 commit/tree 写
HEAD/index；缺的 blob 由 promisor remote 按需取回。

这里用真实 git 行为锁定：
* filter fetch 后 HEAD/index 正确、工作树不被改动、blob 确实没下载；
* 首次 `git show` 能通过 promisor 懒加载拿到原内容；
* 服务器不支持 filter 时仍能正常恢复（完整 fetch）；
* filter fetch 失败时 helper 退回完整 fetch。
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot import restore, target_refs, util  # noqa: E402
from snapshot.config import Config  # noqa: E402


def _git(
    repo: Path | None, *args: str, check: bool = True
) -> subprocess.CompletedProcess[bytes]:
    cmd = ["git"] + (["-C", str(repo)] if repo is not None else []) + list(args)
    proc = subprocess.run(cmd, capture_output=True, timeout=120)
    if check and proc.returncode != 0:
        raise AssertionError(
            f"git {args} failed in {repo}: {proc.stderr[-2000:].decode('utf-8', 'replace')}"
        )
    return proc


def _text(proc: subprocess.CompletedProcess[bytes]) -> str:
    return (proc.stdout or b"").decode("utf-8", "replace").strip()


def _seed_origin(tmp: Path, name: str, *, allow_filter: bool) -> tuple[Path, str, bytes]:
    """Create a bare origin whose main has one text file and one 5MiB blob."""
    origin = tmp / f"{name}-origin.git"
    seed = tmp / f"{name}-seed"
    _git(None, "init", "-q", "--bare", str(origin))
    if allow_filter:
        _git(origin, "config", "uploadpack.allowFilter", "true")
    _git(origin, "symbolic-ref", "HEAD", "refs/heads/main")
    _git(None, "clone", "-q", f"file://{origin}", str(seed))
    big = os.urandom(5 << 20)
    (seed / "big.bin").write_bytes(big)
    (seed / "a.txt").write_text("hello\n", encoding="utf-8")
    ident = ("-c", "user.name=opencode-ci", "-c", "user.email=ci@example.com")
    _git(seed, *ident, "add", ".")
    _git(seed, *ident, "commit", "-qm", "init")
    _git(seed, "branch", "-M", "main")
    _git(seed, "push", "-qu", "origin", "main")
    commit = _text(_git(seed, "rev-parse", "HEAD"))
    return origin, commit, big


def _extracted_worktree(tmp: Path, seed: Path) -> Path:
    """Simulate the tar: complete files, no .git."""
    target = tmp / "targets" / "top"
    target.mkdir(parents=True)
    shutil.copy2(seed / "big.bin", target / "big.bin")
    shutil.copy2(seed / "a.txt", target / "a.txt")
    return target


def _git_kb(repo: Path) -> int:
    out = subprocess.run(
        ["du", "-sk", str(repo / ".git")], capture_output=True, text=True, timeout=60
    ).stdout.split()
    return int(out[0])


class FilteredFetchFallbackTest(unittest.TestCase):
    def test_filter_failure_retries_full_fetch(self) -> None:
        calls: list[tuple[str, ...]] = []

        def fake_git(
            repo: object, *args: str, timeout: float = 60, check: bool = False
        ) -> subprocess.CompletedProcess[bytes]:
            calls.append(tuple(args))
            rc = 128 if "--filter=blob:none" in args else 0
            return subprocess.CompletedProcess(list(args), rc, b"", b"no filter")

        with mock.patch.object(util, "git", new=fake_git):
            proc = util.fetch_blobless(
                "/repo", "-q", "--depth=1", "origin", "deadbeef", timeout=9
            )

        self.assertEqual(proc.returncode, 0)
        self.assertEqual(len(calls), 2, calls)
        self.assertIn("--filter=blob:none", calls[0])
        self.assertNotIn("--filter=blob:none", calls[1])
        self.assertEqual(
            calls[1], ("fetch", "-q", "--depth=1", "origin", "deadbeef")
        )


class BloblessSlimRebuildTest(unittest.TestCase):
    maxDiff = None

    def _rebuild(self, tmp: Path, origin: Path, commit: str) -> Path:
        target = tmp / "targets" / "top"
        cfg = Config.from_env(targets_dir=str(tmp / "targets"))
        restore._rebuild_slim(
            cfg,
            {
                "dir": "top",
                "repo": f"file://{origin}",
                "branch": "main",
                "commit": commit,
                "current_source": "origin",
            },
        )
        return target

    def test_rebuild_fetches_trees_only_and_lazily_reads_blob(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="blobless-rebuild-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        origin, commit, big = _seed_origin(tmp, "rebuild", allow_filter=True)
        target = _extracted_worktree(tmp, tmp / "rebuild-seed")

        restored = self._rebuild(tmp, origin, commit)

        self.assertEqual(_text(_git(restored, "rev-parse", "HEAD")), commit)
        self.assertEqual(
            _text(_git(restored, "config", "--get", "remote.origin.promisor")), "true"
        )
        self.assertEqual(_text(_git(restored, "status", "--porcelain")), "")
        self.assertLess(
            _git_kb(restored),
            1024,
            "5MiB blob must not be downloaded by the tree-only fetch",
        )
        blob = _text(_git(restored, "rev-parse", "HEAD:big.bin"))
        env = dict(os.environ, GIT_NO_LAZY_FETCH="1")
        missing = subprocess.run(
            ["git", "-C", str(restored), "cat-file", "-e", blob],
            capture_output=True,
            env=env,
            timeout=60,
        )
        self.assertNotEqual(
            missing.returncode, 0, "the blob must be absent before lazy fetch"
        )
        self.assertEqual(
            _git(restored, "show", "HEAD:big.bin").stdout,
            big,
            "promisor remote must supply the missing blob on first read",
        )
        self.assertEqual((target / "big.bin").read_bytes(), big)

    def test_server_without_filter_still_restores_full_objects(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="blobless-legacy-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        origin, commit, big = _seed_origin(tmp, "legacy", allow_filter=False)
        target = _extracted_worktree(tmp, tmp / "legacy-seed")

        restored = self._rebuild(tmp, origin, commit)

        self.assertEqual(_text(_git(restored, "rev-parse", "HEAD")), commit)
        blob = _text(_git(restored, "rev-parse", "HEAD:big.bin"))
        env = dict(os.environ, GIT_NO_LAZY_FETCH="1")
        present = subprocess.run(
            ["git", "-C", str(restored), "cat-file", "-e", blob],
            capture_output=True,
            env=env,
            timeout=60,
        )
        self.assertEqual(
            present.returncode, 0, "no-filter server must deliver the full object set"
        )
        self.assertEqual((target / "big.bin").read_bytes(), big)


class BloblessRefFetchTest(unittest.TestCase):
    maxDiff = None

    def test_fetch_shas_skips_blobs(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="blobless-refs-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        origin, commit, big = _seed_origin(tmp, "refs", allow_filter=True)
        seed = tmp / "refs-seed"
        (seed / "a.txt").write_text("branch\n", encoding="utf-8")
        ident = ("-c", "user.name=opencode-ci", "-c", "user.email=ci@example.com")
        _git(seed, *ident, "commit", "-qam", "branch")
        _git(seed, "push", "-q", "origin", "HEAD:refs/heads/side")
        side = _text(_git(seed, "rev-parse", "HEAD"))

        repo = tmp / "restored"
        _git(None, "init", "-q", str(repo))
        _git(repo, "remote", "add", "origin", f"file://{origin}")
        target_refs._fetch_shas(repo, [side])

        self.assertEqual(
            _git(repo, "cat-file", "-e", f"{side}^{{commit}}").returncode, 0
        )
        self.assertEqual(
            _text(_git(repo, "config", "--get", "remote.origin.promisor")), "true"
        )
        self.assertLess(_git_kb(repo), 1024)
        blob = _text(_git(repo, "rev-parse", f"{side}:big.bin"))
        env = dict(os.environ, GIT_NO_LAZY_FETCH="1")
        missing = subprocess.run(
            ["git", "-C", str(repo), "cat-file", "-e", blob],
            capture_output=True,
            env=env,
            timeout=60,
        )
        self.assertNotEqual(missing.returncode, 0)
        self.assertEqual(
            _git(repo, "show", f"{side}:big.bin").stdout,
            big,
        )


class TargetRebuildOverlapTest(unittest.TestCase):
    def test_slim_rebuilds_run_concurrently(self) -> None:
        """R3251: independent slim targets rebuild in parallel.

        Four serial origin fetches dominated the post-extract tail (8.1s on
        the real 13:51 generation).  The fakes rendezvous on a barrier: with
        the sequential loop the first call times out after 5s and fails.
        """
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            targets = root / "targets"
            targets.mkdir()
            cfg = Config.from_env(
                home=root / "home",
                sessions_dir=root / "sessions",
                targets_dir=targets,
                workspace=root / "ws",
            )
            stage = root / "stage"
            names = ["alpha", "beta"]
            index = {
                "version": 1,
                "snapshots": [
                    {"dir": name, "mode": "dirtar-slim", "fp": ""} for name in names
                ],
            }
            for name in names:
                (stage / name).mkdir(parents=True)
                (stage / name / "f.txt").write_text("x\n", encoding="utf-8")
            barrier = threading.Barrier(len(names))
            started: list[str] = []

            def fake_rebuild(cfg, entry):
                started.append(str(entry.get("dir") or ""))
                barrier.wait(timeout=5)

            with mock.patch.object(restore, "_rebuild_slim", side_effect=fake_rebuild), \
                 mock.patch.object(restore, "_apply_target_aliases"), \
                 mock.patch.object(restore, "fingerprint", return_value=""):
                restore._apply_targets(cfg, stage, index)

            self.assertEqual(sorted(started), names)


if __name__ == "__main__":
    unittest.main()
