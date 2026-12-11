"""Capture $HOME, records and target worktrees into a local generation."""

from __future__ import annotations

import os
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable

from .config import Config
from .manifest import Manifest, Part, Section
from .pack import (
    best_stream_codec,
    best_tar_codec,
    compress_file,
    section_from_parts,
    split_and_hash,
    sqlite_backup,
    tar_create,
)
from .targets_index import entries_for_capture
from .util import (
    SnapshotError,
    ensure_dir,
    file_size,
    remove_tree,
    require_space,
    sha256_file,
    warn,
)

# Keep this list in sync with opencode/config/scripts/env-sync.sh.  The contract
# is checked by snapshot/tests/test_snapshot.py (a drift test), so a change in
# one place fails the offline test suite instead of silently producing a
# different environment from the release fallback.
# R3230: env_db is the largest release object (~268 MB at zstd -3 on
# 2026-12-02).  The database is highly repetitive JSON, but level 3 only sees
# the last few MiB; the 128 MiB window is what captures repeats across the file.
# R3235 re-measured the level curve on the 1.36 GB live DB (2026-12-03,
# `-T0 --long=27`, compression only):
#   -12 18.2s / 183,611,572 B    -9 14.1s / 195,237,142 B
#    -8  7.8s / 200,743,733 B    -7  6.3s / 204,573,355 B
# Level 8 saved ~10.4s of capture CPU for 17.1 MB more upload (about 0.3s with
# four upload workers) and ~0.5s of restore download.
# R3241 re-measured on the grown live DB (2026-12-03, warm backup file):
#   -8 8.5-9.2s / 192.7MiB    -7 6.8s / 196.4MiB    -6 6.2s / 203.9MiB
#   -5 5.1s / 209.8MiB        -4 4.0s / 217.7MiB    -3 3.3s / 220.3MiB
#   -2 3.0s / 233.7MiB
# Level 3 cuts 5.2-5.9s of capture CPU for 27.6MiB more upload (~0.4s with
# four workers) and restore download (~0.4s); the 128MiB window still captures
# the cross-file repetition, so level 3 is the better wall-time point.
DB_ZSTD_LEVEL = 3
DB_ZSTD_LONG_WINDOW = 27

HOME_EXCLUDES: tuple[str, ...] = (
    "./work",
    "./.cache",
    # R3771: regenerable build workspaces/caches.  ~/.gradle is the Gradle
    # cache (measured up to ~12 GB on 2026-12-11); ~/tools is the target build
    # workspace (Flutter SDK + artifacts, ~3.8 GB, including a full
    # flutter/flutter git clone).  env-sync.sh/env-backup.sh already exclude
    # both; the drift test enforces this list stays aligned.
    "./.gradle",
    "./tools",
    # R3240: the R2194 shard-verification workspace (425 MB / 8,027 files,
    # last touched 2026-12-02) is a finished round product, not live state.
    # Packaging it cost 1.8s of tar time and 23 MiB of upload every round and
    # forced the restore to write the same 425 MB back.  The operator approved
    # dropping this one directory; opencode-verify is still live and stays.
    "./pcb-r2194",
    "./.opencode/bin",
    "./.ssh",
    "./.config/gh",
    "./.gitconfig",
    "./.git-credentials",
    "./.local/share/opencode/log",
    # R3198: per-call shell transcripts (244 MB / ~21k files on 2026-12-02) are
    # runtime output, not environment state; tool output is stored in the DB and
    # the directory is recreated by the host after a restore.
    "./.local/share/opencode/shell",
    "./.local/share/opencode/opencode.db*",
    # R3201: pre-R3200 restores stranded `.opencode.db.incoming-<pid>-<ts>`
    # scratch files (plus -wal/-shm) in the live dir.  `opencode.db*` does not
    # match the leading dot; they are never read back, so exclude them too.
    "./.local/share/opencode/.opencode.db.incoming-*",
    "./.npm/_cacache",
    "./.npm/_npx",
    "./.bun",
    "./actions-runner",
    "./.rustup",
    "./.dotnet",
    "./.opencode/.v2lib-live",
    # R3199: rotated v2plugin logs (~25 MB on 2026-12-02); diagnostics only,
    # the host recreates the archive after a restore.
    "./.opencode/log-archive",
    # R3196: per-run repo notification archives (~460 MB on 2026-12-02) are
    # derived from git; nothing reads them after a restore, and the card only
    # shows the status JSON.  Exclude them from the release env so a full
    # capture does not tar/upload an incompressible copy every round.  Keep this
    # in sync with env-sync.sh/env-backup.sh (the drift test enforces it).
    "./.config/opencode/repo-bundles",
    "./go/pkg/mod",
    "./go/pkg/sumdb",
    "*/cleanip_probe/profiles/*/Default/Cache",
    "*/cleanip_probe/profiles/*/Default/Code Cache",
    "*/cleanip_probe/profiles/*/Default/GPUCache",
    "*/cleanip_probe/profiles/*/Default/DawnGraphiteCache",
    "*/cleanip_probe/profiles/*/Default/DawnWebGPUCache",
    "*/cleanip_probe/profiles/*/Default/ShaderCache",
    "*/cleanip_probe/profiles/*/Default/GrShaderCache",
    "*/optimization_guide_model_store",
    "*/optimization_guide_model_store/*",
    "*/__pycache__",
    "*/__pycache__/*",
    "./.local/state/opencode/service.json",
    "./.local/state/opencode/locks",
    "./.local/state/opencode/pty",
    "./.config/opencode/service.json",
    "./cnwatch/china_after_*.json",
    "./r72/mihomo",
)


@dataclass
class Build:
    generation: str
    root: Path
    assets: Path
    tmp: Path
    sections: list[Section] = field(default_factory=list)
    env: Section | None = None
    env_db: Section | None = None
    targets: Section | None = None
    records: Section | None = None

    @classmethod
    def create(cls, cfg: Config, generation: str) -> "Build":
        root = cfg.path(f"build-{generation}")
        remove_tree(root)
        assets = ensure_dir(root / "assets")
        tmp = ensure_dir(root / "tmp")
        require_space(root, 512 << 20, "snapshot build")
        return cls(generation=generation, root=root, assets=assets, tmp=tmp)

    def cleanup(self) -> None:
        remove_tree(self.root)

    def add(self, section: Section) -> Section:
        self.sections.append(section)
        return section

    def all_assets(self) -> list[Path]:
        return [self.assets / part.name for part in self.all_parts()]

    def assets_for(self, manifest: Manifest) -> list[Path]:
        """Only the packed objects the manifest actually references.

        A failed capture can leave a finished archive in the build directory
        (for example the $HOME tar when the SQLite backup failed).  Uploading
        it would waste bandwidth and leave permanent unreferenced objects.  The
        manifest is the authority for what belongs to the generation.
        """
        expected = {
            part.name
            for section in manifest.all_sections
            if section.state == "packed"
            for part in section.parts
        }
        all_paths = self.all_assets()
        paths = [path for path in all_paths if path.name in expected]
        present = {path.name for path in paths}
        missing = sorted(expected - present)
        if missing:
            raise SnapshotError(
                "manifest references objects that were never written: " + ", ".join(missing[:8])
            )
        skipped = [path.name for path in all_paths if path.name not in expected]
        if skipped:
            log(f"not uploading {len(skipped)} unreferenced build object(s)")
        return paths

    def all_parts(self) -> list[Part]:
        out: list[Part] = []
        for section in self.sections:
            out.extend(section.parts)
        return out


def make_generation(cfg: Config) -> str:
    run = os.environ.get("GITHUB_RUN_ID") or f"local{os.getpid()}"
    attempt = os.environ.get("GITHUB_RUN_ATTEMPT") or "1"
    stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
    # R2995（D2）：token 曾是 random.getrandbits(24)。同一秒发布两代时
    # created_at/generation 的秒级 stamp 相同，ReleaseStore.valid_manifests()
    # 只能靠这个随机 token 排序，于是「最新一代」可能是旧的 packed 包，
    # previous 也可能选错，env/targets carry 判定随之漂移。改用纳秒时钟的
    # 微秒段（0..999999，合法 hex）作为 token：同一秒内严格递增，排序确定。
    token = f"{(time.time_ns() % 1_000_000_000) // 1_000:06d}"
    return f"{stamp}-r{run}-a{attempt}-{token}"


def _section_from_archive(
    build: Build,
    label: str,
    archive: Path,
    codec_name: str,
    suffix: str,
    *,
    extra: dict[str, Any] | None = None,
    cfg: Config | None = None,
    split_size: int | None = None,
) -> Section:
    cfg = cfg or Config.from_env()
    parts = split_and_hash(
        archive,
        generation=build.generation,
        section=label,
        suffix=suffix,
        split_size=split_size or cfg.split_size,
        assets_dir=build.assets,
    )
    section = section_from_parts(
        label,
        codec_name,
        parts,
        packed_at=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        extra=extra or {},
    )
    build.add(section)
    return section


def _compress_db(build: Build, db_path: Path, cfg: Config) -> Section:
    codec = best_stream_codec()
    raw_sha = sha256_file(db_path)
    raw_bytes = file_size(db_path)
    out = build.tmp / f"env_db.{codec.suffix}"
    compress_file(
        db_path,
        out,
        codec,
        level=DB_ZSTD_LEVEL,
        long_window=DB_ZSTD_LONG_WINDOW,
    )
    section = _section_from_archive(
        build,
        "env_db",
        out,
        codec.name,
        codec.suffix,
        extra={"db_bytes": raw_bytes, "db_sha256": raw_sha},
        cfg=cfg,
    )
    return section


def _backup_live_db(cfg: Config, build: Build) -> Path | None:
    """Copy the live DB with the SQLite backup API, never as a live file copy."""
    live_db = cfg.home / ".local/share/opencode/opencode.db"
    if not live_db.is_file():
        warn("no live opencode.db found; env fallback will not contain a session database")
        return None
    db_path = build.tmp / "opencode.db"
    try:
        sqlite_backup(live_db, db_path)
    except Exception as exc:  # noqa: BLE001 - a corrupt live DB is a real failure
        raise SnapshotError(f"sqlite backup failed for {live_db}: {exc}") from exc
    return db_path


def capture_db_from_home(cfg: Config, build: Build) -> Section:
    """Pack only the fresh session DB (the $HOME tar is carried).

    Run-end env-sync can fail on the bridge's lock even though the previous
    $HOME package is minutes old.  Re-tarring 2 GB of unchanged home just to
    refresh the DB is pure cost; the DB, however, changes every round and must
    stay fresh in the release fallback.
    """
    db_path = _backup_live_db(cfg, build)
    if db_path is None:
        raise SnapshotError("refusing to publish env_db without a consistent opencode.db")
    return _compress_db(build, db_path, cfg)


def capture_env_from_home(
    cfg: Config,
    build: Build,
    *,
    on_home_packed: Callable[[Section], None] | None = None,
) -> tuple[Section, Section]:
    """Build the fallback env package directly from $HOME.

    Only used when env-sync failed or the previous fallback is too old.  The
    SQLite DB is still copied with the backup API, never tarred live.

    R3236: ``on_home_packed`` fires as soon as the (larger) home archive is
    split and hashed, before the DB is compressed.  The caller uses it to start
    uploading while the remaining seconds of capture CPU are still running.

    R3237: the SQLite backup is mostly sequential disk I/O, while the $HOME tar
    is mostly compression CPU.  The live DB is excluded from the archive, so
    run the backup in a worker while tar walks $HOME instead of paying both
    costs back to back.

    R3249: chain the DB compression into the same worker.  The backup finishes
    ~3s before the tar, but the old code only compressed after the tar joined,
    adding a 4.2s serial zstd tail (measured 18.04s total).  Starting the
    compression as soon as the backup ends lets most of it run under the tar;
    both legs write distinct files and ``Build.add`` is an append, so the
    worker and the home split can safely overlap.
    """
    def pack_db() -> Section:
        db_path = _backup_live_db(cfg, build)
        if db_path is None:
            # A manifest with env but no env_db is rejected by the validator.
            # Keep the home archive but make the whole env unavailable as a
            # restart source; env-sync remains the primary path.
            raise SnapshotError(
                "refusing to publish env home without a consistent opencode.db"
            )
        return _compress_db(build, db_path, cfg)

    db_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="db-backup")
    db_future = db_pool.submit(pack_db)
    try:
        codec = best_tar_codec()
        archive = build.tmp / f"env.{codec.suffix}"
        tar_create(
            cfg.home,
            ["."],
            archive,
            codec,
            excludes=HOME_EXCLUDES,
            timeout=max(120, cfg.restore_env_deadline),
            label="env home ($HOME)",
        )
        # R3261: restore streams the home archive into tar while later pages
        # are still downloading.  A 256MiB first page kept the extractor idle
        # for the whole download; 64MiB pages let it start after the first
        # range set and hide the remaining transfer under the ~3GB extraction.
        # Only the page layout changes, never the archive bytes.
        home = _section_from_archive(
            build,
            "env",
            archive,
            codec.name,
            codec.suffix,
            cfg=cfg,
            split_size=min(cfg.split_size, ENV_SPLIT_SIZE),
        )
        if on_home_packed is not None:
            on_home_packed(home)
        db = db_future.result()
        return home, db
    finally:
        # On the success path the DB worker has already finished.  On failure
        # this waits so the worker can never outlive the build tree it writes
        # into.
        db_pool.shutdown(wait=True, cancel_futures=True)


def capture_records(cfg: Config, build: Build) -> Section | None:
    sessions = cfg.sessions_dir
    candidates = ["workspace-snapshots", "state", "tasks", "sessions", "loop-state.md"]
    entries = [name for name in candidates if (sessions / name).exists()]
    if not entries:
        warn("no records directories exist; records section omitted")
        return None
    codec = best_tar_codec()
    archive = build.tmp / f"records.{codec.suffix}"
    tar_create(
        sessions,
        entries,
        archive,
        codec,
        timeout=300,
        label="records",
    )
    return _section_from_archive(build, "records", archive, codec.name, codec.suffix, cfg=cfg)


# R3246: targets are the last section packed, so their upload is the only one
# that cannot hide under an earlier capture phase; a single 104-133MiB object
# took 6s of the 32s run-end snapshot.  Page the target archive more finely so
# `publish()` can upload the pages on several connections in parallel.  The
# operator's SPLIT_SIZE still wins when it is smaller than this cap.
TARGET_SPLIT_SIZE = 64 << 20

# R3261: restore only starts extracting the home archive after the first page
# is complete.  64MiB pages (still >= fetch-asset's 32MiB parallel threshold)
# cut that head-of-line wait from ~10s to ~2-3s; env_db keeps the configured
# split because it is downloaded and decompressed as a whole.  This changes
# page layout only, not the archive contents.
ENV_SPLIT_SIZE = 64 << 20


def capture_targets(cfg: Config, index: dict[str, Any], build: Build) -> Section | None:
    entries = entries_for_capture(cfg, index)
    if not entries:
        warn("no target workspaces exist; targets section omitted")
        return None
    names = [entry["dir"] for entry in entries]
    excludes: list[str] = ["*/.git/*.lock"]
    for entry in entries:
        # Only the slim representation omits `.git`.  A full (`dirtar`)
        # workspace must keep its repository: it is used precisely when the
        # commit is not reachable from a remote, and dropping `.git` would
        # lose branches/history that cannot be fetched again.
        if str(entry.get("mode") or "") == "dirtar-slim":
            excludes.extend([f"{entry['dir']}/.git", f"{entry['dir']}/.git/*"])
            for nested in entry.get("nested") or []:
                nd = str(nested.get("dir") or "")
                if nd:
                    excludes.extend([f"{entry['dir']}/{nd}/.git", f"{entry['dir']}/{nd}/.git/*"])
    codec = best_tar_codec()
    archive = build.tmp / f"targets.{codec.suffix}"
    tar_create(
        cfg.targets_dir,
        names,
        archive,
        codec,
        excludes=excludes,
        timeout=max(180, cfg.restore_targets_deadline),
        label="targets",
    )
    return _section_from_archive(
        build,
        "targets",
        archive,
        codec.name,
        codec.suffix,
        cfg=cfg,
        split_size=min(cfg.split_size, TARGET_SPLIT_SIZE),
    )
