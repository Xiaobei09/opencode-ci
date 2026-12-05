"""Guards for the environment capture exclude list.

The release fallback and the env-sync branch must describe the *same*
environment.  Two tests protect that contract:

  * a static drift test reads the bridge's env-sync.sh (when the sibling
    checkout is available) and proves every exclude there is covered by
    HOME_EXCLUDES;
  * a behavioural test packs a synthetic $HOME containing every excluded path
    and checks the resulting tar, so GNU tar wildcard semantics are verified,
    not assumed.
"""

from __future__ import annotations

import fnmatch
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

SCRIPTS = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SCRIPTS))

from snapshot import capture  # noqa: E402
from snapshot.capture import Build, HOME_EXCLUDES  # noqa: E402
from snapshot import pack as pack_mod  # noqa: E402
from snapshot.pack import Codec, tar_create, tar_list  # noqa: E402
from snapshot.util import SnapshotError  # noqa: E402
from snapshot.targets_index import fingerprint  # noqa: E402


def _env_sync_script() -> Path | None:
    candidates = []
    override = os.environ.get("ENV_SYNC_SH")
    if override:
        candidates.append(Path(override))
    repo_root = SCRIPTS.parents[1]
    candidates.extend(
        [
            repo_root.parent / "opencode-sessions/opencode/config/scripts/env-sync.sh",
            Path.home() / "work/sessions/opencode/config/scripts/env-sync.sh",
            Path.home() / "opencode-sessions/opencode/config/scripts/env-sync.sh",
        ]
    )
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    return None


def _samples(pattern: str) -> list[str]:
    """Turn one env-sync rsync exclude into representative tar member names."""
    anchored = pattern.startswith("/")
    body = pattern.strip()
    if body.startswith("./"):
        body = body[2:]
    elif body.startswith("/"):
        body = body[1:]
    body = body.rstrip("/")
    out = [("./" + body).replace("*", "X")]
    if not anchored:
        out.append(("./probe/" + body).replace("*", "X"))
    return out


class HomeExcludesTest(unittest.TestCase):
    def test_env_sync_excludes_are_covered_by_home_excludes(self) -> None:
        script = _env_sync_script()
        if script is None:
            self.skipTest("sibling opencode-sessions env-sync.sh is unavailable")
        text = script.read_text(encoding="utf-8")
        patterns = re.findall(r"--exclude='([^']+)'", text)
        self.assertGreater(len(patterns), 20, "env-sync exclude parser found too few entries")
        uncovered = []
        for pattern in patterns:
            for sample in _samples(pattern):
                if not any(fnmatch.fnmatch(sample, home) for home in HOME_EXCLUDES):
                    uncovered.append((pattern, sample))
        self.assertFalse(uncovered, f"env-sync excludes missing from HOME_EXCLUDES: {uncovered}")

    def test_tar_really_omits_every_excluded_path(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="snap-excludes-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        home = tmp / "home"
        excluded = [
            "work/file.txt",
            ".cache/file",
            ".opencode/bin/opencode",
            ".ssh/id_ed25519",
            ".config/gh/hosts.yml",
            ".gitconfig",
            ".git-credentials",
            ".local/share/opencode/log/log.txt",
            ".local/share/opencode/opencode.db",
            ".local/share/opencode/opencode.db-wal",
            ".local/share/opencode/opencode.db-shm",
            ".local/share/opencode/opencode.db.zst",
            ".local/share/opencode/opencode.db.00.part",
            ".local/share/opencode/.opencode.db.incoming-10149-1796-wal",
            ".local/share/opencode/.opencode.db.incoming-10149-1796-shm",
            ".npm/_cacache/x",
            ".npm/_npx/x",
            ".bun/bin/bun",
            "actions-runner/run.sh",
            ".rustup/toolchains/x",
            ".dotnet/x",
            ".opencode/.v2lib-live/live.ts",
            "go/pkg/mod/m",
            "go/pkg/sumdb/s",
            "cleanip_probe/profiles/p/Default/Cache/c",
            "cleanip_probe/profiles/p/Default/Code Cache/c",
            "cleanip_probe/profiles/p/Default/GPUCache/g",
            "cleanip_probe/profiles/p/Default/DawnGraphiteCache/d",
            "cleanip_probe/profiles/p/Default/DawnWebGPUCache/d",
            "cleanip_probe/profiles/p/Default/ShaderCache/s",
            "cleanip_probe/profiles/p/Default/GrShaderCache/g",
            "nested/cleanip_probe/profiles/q/Default/Cache/c",
            "nested/optimization_guide_model_store/model",
            "nested/__pycache__/mod.pyc",
            ".local/state/opencode/service.json",
            ".local/state/opencode/locks/lock",
            ".local/state/opencode/pty/sock",
            ".config/opencode/service.json",
            ".local/share/opencode/shell/sh_1.out",
            ".opencode/log-archive/v2plugin-old.log.gz",
            ".config/opencode/repo-bundles/20261202-073240-targets-PCB-branches.tar.gz",
            "cnwatch/china_after_1.json",
            "r72/mihomo",
            "pcb-r2194/shards-r2194/part.json",
        ]
        kept = [
            ".config/opencode/keep.json",
            ".config/opencode/repo-bundle-status.json",
            ".local/share/opencode/tool-output/keep",
            ".local/share/opencode/other.db.incoming-1-wal",
            ".opencode/repos/keep",
            "cnwatch/china_latest.json",
            "r72/notes.txt",
            "pcb-r2195/keep.json",
            "notes.txt",
        ]
        for rel in excluded + kept:
            path = home / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("x\n")
        archive = tmp / "home.tar"
        tar_create(home, ["."], archive, Codec("tar", "", "tar"), excludes=HOME_EXCLUDES)
        names = set(tar_list([archive], "tar"))
        def norm(name: str) -> str:
            return name[2:] if name.startswith("./") else name

        leaked = [rel for rel in excluded if any(norm(n) == rel for n in names)]
        self.assertFalse(leaked, f"excluded files leaked into the env archive: {leaked}")
        for rel in kept:
            self.assertIn("./" + rel, names, f"needed file missing from the env archive: {rel}")


class EnvDbCompressionTest(unittest.TestCase):
    """R3230：env_db 必须用高压缩率的长窗口，而不是通用流的 -3。"""

    def test_env_db_passes_long_window_to_compressor(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build = Build(
                generation="g-r3230",
                root=root,
                assets=root / "assets",
                tmp=root / "tmp",
            )
            build.assets.mkdir()
            build.tmp.mkdir()
            db = root / "opencode.db"
            db.write_bytes(b"sqlite-ish payload")
            calls: dict[str, object] = {}

            def fake_compress(src: Path, dst: Path, codec: Codec, **kwargs: object) -> None:
                calls.update(kwargs)
                calls["codec"] = codec.name
                dst.write_bytes(b"fake-zstd-frame")

            cfg = Mock(split_size=1 << 20)
            with patch.object(capture, "compress_file", side_effect=fake_compress):
                section = capture._compress_db(build, db, cfg)

            self.assertEqual(calls["level"], capture.DB_ZSTD_LEVEL)
            self.assertEqual(calls["long_window"], capture.DB_ZSTD_LONG_WINDOW)
            # R3241 pins the re-measured wall-time point; the long window is
            # what carries the repetition win, not the numeric level.
            self.assertEqual(capture.DB_ZSTD_LEVEL, 3)
            self.assertGreaterEqual(capture.DB_ZSTD_LONG_WINDOW, 27)
            self.assertEqual(section.label, "env_db")
            self.assertEqual(section.extra["db_bytes"], len(b"sqlite-ish payload"))


class TargetSplitTest(unittest.TestCase):
    """R3246：targets 单独用小页，publish 才能并行上传最后一节。"""

    def _capture(self, *, global_split: int, target_split: int, payload: bytes):
        tmp = Path(tempfile.mkdtemp(prefix="target-split-test-"))
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        targets = tmp / "targets"
        targets.mkdir()
        build = Build(
            generation="r3246",
            root=tmp / "build",
            assets=tmp / "build/assets",
            tmp=tmp / "build/tmp",
        )
        build.assets.mkdir(parents=True)
        build.tmp.mkdir(parents=True)
        cfg = Mock(
            split_size=global_split,
            targets_dir=targets,
            restore_targets_deadline=120,
        )

        def fake_tar(*_args: object, **_kwargs: object) -> None:
            archive = _args[2]
            archive.write_bytes(payload)

        with (
            patch.object(capture, "entries_for_capture", return_value=[{"dir": "demo", "mode": "dirtar-slim"}]),
            patch.object(capture, "best_tar_codec", return_value=Codec("tar.zst", "", "zst")),
            patch.object(capture, "tar_create", side_effect=fake_tar),
            patch.object(capture, "TARGET_SPLIT_SIZE", target_split),
        ):
            section = capture.capture_targets(cfg, {}, build)
        self.assertIsNotNone(section)
        assert section is not None
        return section

    def test_target_pages_use_the_smaller_cap(self) -> None:
        section = self._capture(
            global_split=1 << 20,
            target_split=2 << 10,
            payload=b"x" * (5 << 10),
        )
        self.assertGreaterEqual(len(section.parts), 3)
        self.assertTrue(all(".targets." in part.name for part in section.parts))
        self.assertTrue(all(part.bytes <= (2 << 10) for part in section.parts))

    def test_operator_smaller_global_split_still_wins(self) -> None:
        section = self._capture(
            global_split=1 << 10,
            target_split=2 << 10,
            payload=b"x" * (5 << 10),
        )
        self.assertGreaterEqual(len(section.parts), 5)
        self.assertTrue(all(part.bytes <= (1 << 10) for part in section.parts))

    def test_default_target_cap_is_smaller_than_default_split(self) -> None:
        # 默认 256MiB 的 targets 单对象会串行上传约 6s；64MiB 页可并行。
        self.assertEqual(capture.TARGET_SPLIT_SIZE, 64 << 20)
        self.assertLess(capture.TARGET_SPLIT_SIZE, 256 << 20)


class EnvHomeSplitTest(unittest.TestCase):
    """R3261：env home 用小页，让恢复端首块落盘后就开始解包。"""

    def _capture(self, *, global_split: int) -> int:
        tmp = Path(tempfile.mkdtemp(prefix="env-split-test-"))
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        build = Build(
            generation="r3261",
            root=tmp / "build",
            assets=tmp / "build/assets",
            tmp=tmp / "build/tmp",
        )
        build.assets.mkdir(parents=True)
        build.tmp.mkdir(parents=True)
        cfg = Mock(
            split_size=global_split,
            home=tmp / "home",
            restore_env_deadline=120,
        )
        from snapshot.manifest import Section

        home = Section(label="env", state="packed", format="tar.zst")
        db = Section(label="env_db", state="packed", format="zstd")
        seen: dict[str, object] = {}

        def fake_section(_build, label, _archive, _codec, _suffix, *, cfg=None, split_size=None):
            seen["label"] = label
            seen["split_size"] = split_size
            return home

        with (
            patch.object(capture, "best_tar_codec", return_value=Codec("tar.zst", "", "zst")),
            patch.object(capture, "tar_create"),
            patch.object(capture, "_backup_live_db", return_value=tmp / "opencode.db"),
            patch.object(capture, "_compress_db", return_value=db),
            patch.object(capture, "_section_from_archive", side_effect=fake_section),
        ):
            got_home, got_db = capture.capture_env_from_home(cfg, build)

        self.assertIs(got_home, home)
        self.assertIs(got_db, db)
        self.assertEqual(seen["label"], "env")
        return int(seen["split_size"])

    def test_default_env_cap_is_smaller_than_default_split(self) -> None:
        self.assertEqual(capture.ENV_SPLIT_SIZE, 64 << 20)
        self.assertLess(capture.ENV_SPLIT_SIZE, 256 << 20)
        self.assertEqual(self._capture(global_split=256 << 20), capture.ENV_SPLIT_SIZE)

    def test_operator_smaller_global_split_still_wins_for_env(self) -> None:
        self.assertEqual(self._capture(global_split=1 << 20), 1 << 20)


class EnvPreuploadHookTest(unittest.TestCase):
    """R3236/R3249：home 包一落盘就触发后台上传；DB 压缩已与 tar 并行。"""

    def test_home_hook_fires_while_capture_is_running(self) -> None:
        import threading

        from snapshot.manifest import Section

        order: list[str] = []
        hook_called = threading.Event()
        home = Section(label="env", state="packed", format="tar.zst")
        db = Section(label="env_db", state="packed", format="zstd")
        cfg = Mock(home=Path("/nonexistent"), restore_env_deadline=120)
        cfg.split_size = 1 << 20
        build = Mock()
        build.tmp = Path("/tmp")

        def fake_db(*_args: object) -> Section:
            # R3249 moved the DB compression into this worker, so it may start
            # before the home hook.  The hook must still fire while the capture
            # is running; a removed hook blocks the worker until the timeout.
            self.assertTrue(hook_called.wait(5), "home preupload hook never fired")
            order.append("db")
            return db

        def hook(section: Section) -> None:
            order.append(f"hook:{section.label}")
            hook_called.set()

        with (
            patch.object(capture, "_backup_live_db", return_value=Path("/tmp/db")),
            patch.object(capture, "best_tar_codec", return_value=Codec("tar.zst", "", "tar.zst")),
            patch.object(capture, "tar_create"),
            patch.object(capture, "_section_from_archive", return_value=home),
            patch.object(capture, "_compress_db", side_effect=fake_db),
        ):
            result = capture.capture_env_from_home(cfg, build, on_home_packed=hook)

        self.assertEqual(result, (home, db))
        self.assertEqual(order, ["hook:env", "db"])


class EnvBackupOverlapTest(unittest.TestCase):
    """R3237：DB 备份必须与 $HOME tar 并行，而不是先备份再打包。"""

    def test_tar_runs_while_the_db_backup_waits(self) -> None:
        import threading

        from snapshot.manifest import Section

        backup_started = threading.Event()
        tar_running = threading.Event()

        def fake_backup(_cfg, _build):
            backup_started.set()
            # The tar leg must already be running; a sequential implementation
            # never reaches this point in parallel with the backup.
            assert tar_running.wait(5), "tar did not start while the DB backup ran"
            return Path("/tmp/db")

        def fake_tar(*_args, **_kwargs):
            self.assertTrue(backup_started.wait(5), "DB backup did not start first")
            tar_running.set()

        home = Section(label="env", state="packed", format="tar.zst")
        db = Section(label="env_db", state="packed", format="zstd")
        cfg = Mock(home=Path("/nonexistent"), restore_env_deadline=120)
        cfg.split_size = 1 << 20
        build = Mock()
        build.tmp = Path("/tmp")

        with (
            patch.object(capture, "_backup_live_db", side_effect=fake_backup),
            patch.object(capture, "best_tar_codec", return_value=Codec("tar.zst", "", "tar.zst")),
            patch.object(capture, "tar_create", side_effect=fake_tar),
            patch.object(capture, "_section_from_archive", return_value=home),
            patch.object(capture, "_compress_db", return_value=db),
        ):
            result = capture.capture_env_from_home(cfg, build)

        self.assertEqual(result, (home, db))


class EnvDbCompressOverlapTest(unittest.TestCase):
    """R3249：DB 压缩必须与 $HOME tar 并行，而不是等 tar 结束后串行。"""

    def test_db_compress_starts_while_tar_is_still_running(self) -> None:
        import threading

        from snapshot.manifest import Section

        compress_started = threading.Event()

        def fake_tar(*_args, **_kwargs):
            # Old code only reaches _compress_db after this returns.
            self.assertTrue(
                compress_started.wait(5),
                "DB compression did not start while the home tar was running",
            )

        def fake_compress(_build, _path, _cfg):
            compress_started.set()
            return db

        home = Section(label="env", state="packed", format="tar.zst")
        db = Section(label="env_db", state="packed", format="zstd")
        cfg = Mock(home=Path("/nonexistent"), restore_env_deadline=120)
        cfg.split_size = 1 << 20
        build = Mock()
        build.tmp = Path("/tmp")

        with (
            patch.object(capture, "_backup_live_db", return_value=Path("/tmp/db")),
            patch.object(capture, "best_tar_codec", return_value=Codec("tar.zst", "", "tar.zst")),
            patch.object(capture, "tar_create", side_effect=fake_tar),
            patch.object(capture, "_section_from_archive", return_value=home),
            patch.object(capture, "_compress_db", side_effect=fake_compress),
        ):
            result = capture.capture_env_from_home(cfg, build)

        self.assertEqual(result, (home, db))


class FingerprintCompatibilityTest(unittest.TestCase):
    def test_fingerprint_matches_the_historical_shell_formula(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="snap-fp-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        repo = tmp / "repo"
        subprocess.run(["git", "init", "-q", "-b", "main", str(repo)], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@t"], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.name", "t"], check=True)
        for name in ("plain.txt", "has space.txt", "back\\slash.txt", "line\nbreak.txt"):
            (repo / name).write_text("x\n")
        (repo / "sub").mkdir()
        (repo / "sub/item").write_text("y\n")
        subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-qm", "init"], check=True)

        formula = (
            'printf "head=%s\\nbranch=%s\\nworktree=%s\\n" '
            '"$(git rev-parse HEAD)" "$(git symbolic-ref --short HEAD)" '
            '"$(cd "$1" && find . -name .git -prune -o -type f -print0 2>/dev/null | '
            'sort -z | xargs -0 -r sha256sum 2>/dev/null | sha256sum | cut -d" " -f1)" '
            "| sha256sum | cut -d' ' -f1"
        )
        # The old implementation ran this formula with the target as cwd; the
        # git invocations in it are not -C qualified.  Run it the same way.
        old = subprocess.run(
            ["bash", "-c", formula, "_", str(repo)],
            cwd=repo,
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        self.assertEqual(fingerprint(repo), old)


class TarCreateExitCodeTest(unittest.TestCase):
    """R2959（D6）：tar rc=1 只接受「文件读取期间被改动」这一白名单诊断。"""

    def _pack_with(self, rc: int, stderr: str) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake = subprocess.CompletedProcess(["tar"], rc, b"", stderr.encode())
            with patch.object(pack_mod, "run", return_value=fake):
                tar_create(root, ["."], root / "out.tar", Codec("tar", "", "tar"))

    def test_benign_file_changed_rc1_is_accepted(self) -> None:
        self._pack_with(
            1,
            "tar: ./a: file changed as we read it\n"
            "tar: Exiting with failure status due to previous errors\n",
        )

    def test_read_error_rc1_fails_closed(self) -> None:
        with self.assertRaises(SnapshotError):
            self._pack_with(1, "tar: ./a: Cannot open: Permission denied\n")

    def test_mixed_diagnostics_rc1_fails_closed(self) -> None:
        with self.assertRaises(SnapshotError):
            self._pack_with(
                1,
                "tar: ./a: file changed as we read it\n"
                "tar: ./b: File shrank by 10 bytes\n",
            )

    def test_rc2_never_whitelisted(self) -> None:
        with self.assertRaises(SnapshotError):
            self._pack_with(2, "tar: ./a: file changed as we read it\n")


class GenerationOrderTest(unittest.TestCase):
    """R2995（D2）：同一秒的两代必须可按 generation 字符串确定先后。

    snapshotctl 把 created_at/generation 都压到秒级；旧 token 是随机数，
    ReleaseStore.valid_manifests() 在同秒时只能按随机 token 排序，可能把旧
    包当最新包。逐字锁定 token 来自单调时钟，并用固定时钟做行为测试。
    """

    def test_token_source_is_monotonic_clock(self) -> None:
        src = (SCRIPTS / "snapshot/capture.py").read_text(encoding="utf-8")
        self.assertIn("time.time_ns()", src)
        self.assertNotIn('token = f"{random.getrandbits', src)

    def test_same_second_generations_sort_in_publish_order(self) -> None:
        from snapshot.capture import make_generation

        ns_values = [
            1_760_000_000_000_000_000 + n * 1_000_000 for n in range(1, 5)
        ]
        with patch("snapshot.capture.time.strftime", return_value="20261128T000000Z"), \
             patch("snapshot.capture.time.time_ns", side_effect=ns_values):
            gens = [make_generation(None) for _ in ns_values]
        self.assertEqual(len(set(gens)), 4, gens)
        self.assertEqual(gens, sorted(gens), gens)
        expected_tokens = ["001000", "002000", "003000", "004000"]
        self.assertTrue(all(g.endswith(t) for g, t in zip(gens, expected_tokens)), gens)


if __name__ == "__main__":
    unittest.main(verbosity=2)
