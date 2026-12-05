"""Restore v3: verify a complete generation, stage it, then apply it.

No snapshot bytes touch a live path until the archive checksum, the SQLite
database and (for workspaces) the target fingerprints have all passed.  Target
directories are swapped with rename(2) and rolled back if verification fails.
"""

from __future__ import annotations

import errno
import os
import re
import shutil
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Sequence

from .config import Config
from .envsync import BranchInfo, apply as apply_branch, prepare as prepare_branch, probe as probe_branch
from .envsync import seed_after_apply, seed_branch_tip, token_overlay, token_overlay_api
from .manifest import Manifest, Section
from .pack import (
    Codec,
    decompress_file,
    detect_codec_from_file,
    extract_tar,
    install_sqlite_file,
    rsync_apply,
    sqlite_quick_check,
)
from .store import LegacyMeta, ReleaseStore, _parse_iso
from .target_refs import restore_refs
from .targets_index import (
    SAFE_DIR_RE,
    fingerprint,
    load_index,
    save_index,
)
from .util import (
    IntegrityError,
    SnapshotError,
    defer_remove_tree,
    ensure_dir,
    env_flag,
    fetch_blobless,
    git,
    log,
    read_json,
    remove_tree,
    require_space,
    sha256_file,
    warn,
)


@dataclass
class EnvCandidate:
    kind: str  # "new" | "legacy"
    label: str
    epoch: int
    manifest: Manifest | None = None
    meta: LegacyMeta | None = None
    store: ReleaseStore | None = None

    @property
    def when(self) -> str:
        return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(self.epoch)) if self.epoch else "unknown"


@dataclass
class TargetCandidate:
    kind: str
    label: str
    epoch: int
    manifest: Manifest | None = None
    meta: LegacyMeta | None = None
    store: ReleaseStore | None = None


def _new_store(cfg: Config, tag: str | None = None) -> ReleaseStore:
    return ReleaseStore(cfg, tag)


def _legacy_epoch(meta: LegacyMeta) -> int:
    return meta.epoch


def collect_env_candidates(cfg: Config) -> list[EnvCandidate]:
    started = time.monotonic()
    # R3261: the primary and fallback tags were probed sequentially, and the
    # legacy probe downloads a meta.json per tag even when a v3 manifest is
    # present.  Each tag owns an independent store, so probe both in parallel;
    # the merge below keeps the old ordering (all v3 candidates in tag order,
    # then legacy candidates) and the exact same candidate set.  Expected gain
    # is ~1s on both restore legs without dropping any fallback.
    tags = (cfg.tag, cfg.fallback_tag)
    stores: dict[str, ReleaseStore] = {}

    def store_for(tag: str) -> ReleaseStore:
        if tag not in stores:
            stores[tag] = _new_store(cfg, tag)
        return stores[tag]

    def probe_tag(tag: str) -> tuple[list[EnvCandidate], EnvCandidate | None]:
        store = store_for(tag)
        new: list[EnvCandidate] = []
        legacy: EnvCandidate | None = None
        try:
            for manifest in store.valid_manifests(limit=6):
                if not manifest.env or not manifest.env_db:
                    continue
                if manifest.env.state == "branch" or manifest.env_db.state == "branch":
                    continue
                epoch = _parse_iso(manifest.env_packed_at())
                new.append(
                    EnvCandidate(
                        kind="new",
                        label=f"{tag}/{manifest.generation}",
                        epoch=epoch,
                        manifest=manifest,
                        store=store,
                    )
                )
        except Exception as exc:  # noqa: BLE001 - legacy fallback still matters
            warn(f"could not list v3 env manifests on {tag}: {exc}")
        try:
            meta = store.legacy_meta()
            if meta and (
                store.legacy_asset_names(
                    "stage-env.tar.gz" if meta.asset.startswith("stage-") else "env.tar.gz"
                )
                or store.legacy_asset_names("home.tar.gz")
            ):
                legacy = EnvCandidate(
                    kind="legacy",
                    label=f"{tag}/{meta.asset}",
                    epoch=_legacy_epoch(meta),
                    meta=meta,
                    store=store,
                )
        except Exception as exc:  # noqa: BLE001
            warn(f"could not inspect legacy env tag {tag}: {exc}")
        return new, legacy

    with ThreadPoolExecutor(max_workers=len(tags), thread_name_prefix="env-candidates") as pool:
        probed = list(pool.map(probe_tag, tags))
    out: list[EnvCandidate] = []
    seen: set[tuple[str, str]] = set()
    for new, _legacy in probed:
        for candidate in new:
            key = ("new", candidate.label)
            if key not in seen:
                seen.add(key)
                out.append(candidate)
    for _new, legacy in probed:
        if legacy is None:
            continue
        key = ("legacy", legacy.label)
        if key not in seen:
            seen.add(key)
            out.append(legacy)
    # Sort by content age; on a tie the primary tag stays first because it was
    # appended first and Python's sort is stable.
    out.sort(key=lambda c: c.epoch, reverse=True)
    log(f"env candidates: {len(out)} in {time.monotonic() - started:.1f}s")
    return out


def collect_target_candidates(cfg: Config) -> list[TargetCandidate]:
    started = time.monotonic()
    # R3261: same per-tag parallelism as collect_env_candidates; candidates and
    # ordering are unchanged.
    tags = (cfg.tag, cfg.fallback_tag)
    stores: dict[str, ReleaseStore] = {}

    def store_for(tag: str) -> ReleaseStore:
        if tag not in stores:
            stores[tag] = _new_store(cfg, tag)
        return stores[tag]

    def probe_tag(tag: str) -> tuple[list[TargetCandidate], TargetCandidate | None]:
        store = store_for(tag)
        new: list[TargetCandidate] = []
        legacy: TargetCandidate | None = None
        try:
            for manifest in store.valid_manifests(limit=6):
                if not (manifest.targets or manifest.records):
                    continue
                epoch = _parse_iso(manifest.created_at)
                new.append(
                    TargetCandidate(
                        kind="new",
                        label=f"{tag}/{manifest.generation}",
                        epoch=epoch,
                        manifest=manifest,
                        store=store,
                    )
                )
        except Exception as exc:  # noqa: BLE001
            warn(f"could not list v3 target manifests on {tag}: {exc}")
        try:
            meta = store.legacy_meta()
            if meta:
                prefix = "stage-targets.tar.gz" if meta.asset.startswith("stage-") else "targets.tar.gz"
                if store.legacy_asset_names(prefix):
                    legacy = TargetCandidate(
                        kind="legacy",
                        label=f"{tag}/{meta.asset}",
                        epoch=_legacy_epoch(meta),
                        meta=meta,
                        store=store,
                    )
        except Exception as exc:  # noqa: BLE001
            warn(f"could not inspect legacy target tag {tag}: {exc}")
        return new, legacy

    with ThreadPoolExecutor(max_workers=len(tags), thread_name_prefix="target-candidates") as pool:
        probed = list(pool.map(probe_tag, tags))
    out: list[TargetCandidate] = []
    seen: set[tuple[str, str]] = set()
    for new, _legacy in probed:
        for candidate in new:
            key = ("new", candidate.label)
            if key not in seen:
                seen.add(key)
                out.append(candidate)
    for _new, legacy in probed:
        if legacy is None:
            continue
        key = ("legacy", legacy.label)
        if key not in seen:
            seen.add(key)
            out.append(legacy)
    out.sort(key=lambda c: c.epoch, reverse=True)
    log(f"target candidates: {len(out)} in {time.monotonic() - started:.1f}s")
    return out


# ---------------------------------------------------------------- env apply
def _decompress_parts(parts: Sequence[Path], out: Path, codec: str) -> None:
    ensure_dir(out.parent)
    if len(parts) == 1:
        src = parts[0]
        if codec == "zstd":
            decompress_file(src, out, Codec("zstd", "", "zst"))
        elif codec == "gzip":
            decompress_file(src, out, Codec("gzip", "", "gz"))
        elif codec == "raw":
            shutil.copyfile(src, out)
        else:
            raise SnapshotError(f"unsupported db codec {codec}")
        return
    combined = out.with_name(out.name + ".combined")
    with open(combined, "wb") as fh:
        for part in parts:
            with open(part, "rb") as src:
                shutil.copyfileobj(src, fh, 8 << 20)
    try:
        _decompress_parts([combined], out, codec)
    finally:
        try:
            combined.unlink()
        except FileNotFoundError:
            pass


def _decompress_verify_db(
    parts: Sequence[Path],
    db_file: Path,
    codec: str,
    *,
    expected_bytes: int,
    expected_sha: str,
) -> str:
    """R3244: decompress and verify the DB inside the stage worker.

    The hash and ``quick_check`` read the whole (~1.3GB) database.  Running
    them in the worker lets that read overlap the much longer home tar
    extraction; doing them after both futures join added their serial tail to
    every restore.  The integrity verdict is unchanged: size, SHA-256 and
    ``quick_check`` still gate the staged DB before anything reaches $HOME.
    """
    _decompress_parts(parts, db_file, codec)
    if expected_bytes and db_file.stat().st_size != expected_bytes:
        raise IntegrityError(
            f"restored database size mismatch ({db_file.stat().st_size} != {expected_bytes})"
        )
    # R3220: hash once here and hand the digest to install_sqlite_file so a
    # same-filesystem install can move the verified inode instead of copying
    # and hashing the (growing) database a second time.
    db_sha = sha256_file(db_file)
    if expected_sha and db_sha != expected_sha:
        raise IntegrityError("restored database checksum mismatch")
    ok, message = sqlite_quick_check(db_file)
    if not ok:
        raise IntegrityError(f"restored database failed quick_check: {message}")
    return db_sha


def _install_db(cfg: Config, db_file: Path) -> None:
    """Install a verified SQLite file atomically (shared transport helper)."""
    target = cfg.home / ".local/share/opencode/opencode.db"
    # R3220: _stage_new_env verified this staging file (size, manifest hash and
    # quick_check) and records its sha256 next to it.  Same-filesystem installs
    # can then rename the inode instead of copying+quick_check+sha256 again.
    known = ""
    try:
        known = (db_file.parent / (db_file.name + ".sha256")).read_text(encoding="ascii")
    except OSError:
        pass
    if known.strip():
        install_sqlite_file(
            db_file, target, verify=False, move=True, known_sha256=known
        )
    else:
        install_sqlite_file(db_file, target)


def _stage_new_env(cfg: Config, candidate: EnvCandidate) -> Path:
    assert candidate.manifest and candidate.store
    manifest = candidate.manifest
    if not manifest.env or not manifest.env_db:
        raise SnapshotError("manifest has no complete env section")
    stage = cfg.path(f"stage-env-{manifest.generation}")
    remove_tree(stage)
    try:
        total = sum(p.bytes for p in manifest.env.parts) + sum(
            p.bytes for p in manifest.env_db.parts
        )
        ensure_dir(cfg.state_dir)
        require_space(cfg.state_dir, total * 2 + (256 << 20), "env restore staging")
        home = ensure_dir(stage / "home")
        db_file = stage / "opencode.db"
        expected_bytes = int(manifest.env_db.extra.get("db_bytes") or 0)
        expected_sha = str(manifest.env_db.extra.get("db_sha256") or "")
        t0 = time.monotonic()

        # R3261: the home archive used to be fully downloaded (and verified)
        # before extraction started.  The 34.2s production "env staged" line
        # did not even include that download because its timer started after
        # ``download_section`` returned.  Stream it through the same
        # start_fetch/part_ready path as targets and records (R3225): the
        # first 64MiB page is checked and fed to tar while later pages are
        # still on the wire.  The DB is independent, so its download starts
        # at t=0 too and its decompress/quick_check runs beside the tar.
        #
        # A streaming failure keeps the old fail-closed retry: _stage_section
        # kills the fetcher, discards the partial tree, downloads the section
        # plainly and extracts it again.  Nothing reaches $HOME until both
        # legs (and the existing structural check below) pass.
        def stage_db() -> str:
            db_parts = candidate.store.download_section(
                manifest.env_db, stage / "download-db"
            )
            return _decompress_verify_db(
                db_parts,
                db_file,
                manifest.env_db.format,
                expected_bytes=expected_bytes,
                expected_sha=expected_sha,
            )

        with ThreadPoolExecutor(max_workers=2) as pool:
            home_future = pool.submit(
                _stage_section,
                candidate.store,
                manifest.env,
                stage / "download",
                home,
                "env home",
            )
            db_future = pool.submit(stage_db)
            home_future.result()
            db_sha = db_future.result()
        (stage / "opencode.db.sha256").write_text(db_sha + "\n", encoding="ascii")
        if not (home / ".config/opencode").is_dir() and not (home / ".local/share/opencode").is_dir():
            raise SnapshotError("env archive does not look like an OpenCode home directory")
        log(f"env staged from {candidate.label} in {time.monotonic() - t0:.1f}s")
        return stage
    except BaseException:
        remove_tree(stage)
        raise


def _apply_staged_env(cfg: Config, stage: Path) -> None:
    home = stage / "home"
    db_file = stage / "opencode.db"
    excludes = [
        "/.ssh",
        "/.config/gh",
        "/.gitconfig",
        "/.git-credentials",
        "/work",
        # R3135: a legacy env package can predate the env-sync exclusions.
        # service.json is host-managed (stale pid/version makes the new host
        # fail its 5s self-check and shut down); locks/pty are process-local
        # runtime state.  Never install them from any package generation.
        "/.local/state/opencode/service.json",
        "/.local/state/opencode/locks",
        "/.local/state/opencode/pty",
        "/.config/opencode/service.json",
    ]
    # The v3 env archive never contains the DB (it is a separate section) and
    # the legacy stage moved it out.  Keep rsync's DB handling off so the
    # dedicated verified install below is the only writer.
    rsync_apply(
        home,
        cfg.home,
        excludes=excludes,
        timeout=cfg.restore_env_deadline,
        install_db=False,
        # R3245: the stage and $HOME share a filesystem.  Hardlink the staged
        # tree into place instead of copying it; the deferred stage delete
        # (R3242) then only unlinks the stage's names, the $HOME inodes stay.
        link_dest=home,
    )
    if db_file.is_file():
        _install_db(cfg, db_file)
    log("environment applied to $HOME")


def _legacy_codec(parts: Sequence[Path]) -> str:
    if not parts:
        raise SnapshotError("empty legacy archive")
    codec = detect_codec_from_file(parts[0])
    return {
        "gzip": "tar.gz",
        "zstd": "tar.zst",
        "xz": "tar.xz",
        "bzip2": "tar.bz2",
        "raw": "tar",
    }[codec.name]


def _legacy_env_assets(store: ReleaseStore, meta: LegacyMeta) -> tuple[list[str], int, str]:
    section = meta.data.get("env") or {}
    prefixes = (
        ["stage-env.tar.gz", "env.tar.gz", "home.tar.gz"]
        if meta.asset.startswith("stage-")
        else ["env.tar.gz", "home.tar.gz"]
    )
    names = store.legacy_section_names(section, prefixes)
    if names:
        return names, int(section.get("bytes") or 0), str(section.get("sha256") or "")
    return [], 0, ""


def _stage_legacy_env(cfg: Config, candidate: EnvCandidate) -> Path:
    assert candidate.meta and candidate.store
    names, expected_bytes, expected_sha = _legacy_env_assets(candidate.store, candidate.meta)
    if not names:
        raise SnapshotError(f"{candidate.label}: no env assets")
    stage = cfg.path("stage-env-legacy")
    remove_tree(stage)
    download = ensure_dir(stage / "download")
    ensure_dir(cfg.state_dir)
    require_space(cfg.state_dir, expected_bytes * 2 + (256 << 20), "legacy env staging")
    parts = candidate.store.fetch_legacy_parts(names, expected_bytes, expected_sha, download)
    home = ensure_dir(stage / "home")
    extract_tar(parts, home, _legacy_codec(parts), label="legacy env extract")
    db = home / ".local/share/opencode/opencode.db"
    for suffix in ("-wal", "-shm"):
        try:
            Path(str(db) + suffix).unlink()
        except FileNotFoundError:
            pass
    if db.is_file():
        ok, message = sqlite_quick_check(db)
        if not ok:
            raise IntegrityError(f"legacy database failed quick_check: {message}")
        os.replace(db, stage / "opencode.db")
    else:
        warn("legacy env package has no opencode.db; restoring files only")
    if not (home / ".config/opencode").is_dir() and not (home / ".local/share/opencode").is_dir():
        raise SnapshotError("legacy env archive does not look like a home directory")
    log(f"legacy env staged from {candidate.label}")
    return stage


def release_epoch(candidates: Sequence[EnvCandidate]) -> int:
    return max((candidate.epoch for candidate in candidates), default=0)


def branch_is_preferred(
    branch: BranchInfo,
    candidates: Sequence[EnvCandidate],
    window_s: int = 0,
) -> bool:
    if not branch.available:
        return False
    # A failed/partial freshness probe (epoch 0) must not silently prefer an
    # older release.  Attempt the branch; apply() still verifies its payload
    # epoch and ``release_fallback_allowed`` permits the release if the clone
    # fails.
    if not branch.epoch:
        return True
    rel = release_epoch(candidates)
    if not rel:
        return True
    # R2904: when the release was packed at least as recently as the branch
    # tip, it is the cheaper and equally fresh source.
    # R3255: at a normal run end the release is packed *before* the env-sync
    # branch commit (e.g. 18:18:03 vs 18:18:08), so a strict `>` picked the
    # branch by five seconds and paid a 2.85GB clone instead of the 230MiB
    # release.  Only a branch that is newer by more than the window is a
    # meaningful freshness advantage; a branch from an old/crashed run still
    # wins because the release is then minutes or hours older.
    return branch.epoch > rel + max(0, window_s)


def release_fallback_allowed(cfg: Config, branch: BranchInfo, rel_epoch: int) -> bool:
    if not branch.available:
        return True
    if not branch.epoch:
        # Freshness is unknown: the branch was attempted first, so falling back
        # is safer than refusing to boot anything.
        return True
    if not rel_epoch:
        # There is no release candidate at all.  Falling back here means the
        # repository baseline (bootstrap), not an older release, so the R2904
        # stale-overwrite guard does not apply.
        return True
    if rel_epoch >= branch.epoch:
        return True
    return cfg.allow_stale_release


def assert_absence_not_stale(cfg: Config, branch: BranchInfo, rel_epoch: int) -> None:
    if branch.available or not rel_epoch:
        return
    age_hours = (time.time() - rel_epoch) / 3600
    if age_hours > cfg.env_max_age_hours and not cfg.allow_stale_release:
        raise SnapshotError(
            f"env-sync is unavailable ({branch.reason}) and the newest release env is "
            f"{age_hours:.1f}h old (> {cfg.env_max_age_hours:.0f}h); refusing to boot a stale "
            "environment that the bridge would push back over the branch"
        )


_VERSION_RE = re.compile(r'BRIDGE_VERSION\s*=\s*"(r?[0-9]+)"')


def _bridge_version(path: Path) -> int:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return 0
    match = _VERSION_RE.search(text)
    if not match:
        return 0
    digits = re.sub(r"\D", "", match.group(1))
    return int(digits) if digits else 0


def guard_bridge_version(cfg: Config) -> None:
    """R2925: never boot an environment whose bridge code is newer than git."""
    repo = cfg.sessions_dir / "opencode/config/v2lib/version.ts"
    live = cfg.home / ".config/opencode/v2lib/version.ts"
    repo_num, live_num = _bridge_version(repo), _bridge_version(live)
    if repo_num and live_num and live_num > repo_num:
        raise SnapshotError(
            f"bridge code regression: restored env (r{live_num}) is newer than git "
            f"main (r{repo_num}); commit the code to main before restoring (R2925 loss guard)"
        )
    if repo_num and live_num:
        log(f"bridge code freshness ok: live=r{live_num} repo=r{repo_num}")


def _apply_branch_source(cfg: Config, branch: BranchInfo | None = None) -> str:
    # R2943：复用 restore_env 已经拿到的 freshness probe，避免重复 gh api 往返。
    checkout, info = prepare_branch(cfg, branch)
    applied = False
    try:
        started = time.monotonic()
        info = apply_branch(cfg, checkout, info)
        token_overlay(cfg, checkout)
        seed_after_apply(cfg, checkout)
        log(f"restore timing: env-sync applied in {time.monotonic() - started:.1f}s")
        applied = True
        return f"env-sync ({info.commit[:12] or '?'}, age {info.age_min}min)"
    finally:
        # R3242: a successful branch seed may be large; delete it while the
        # bootstrap steps run instead of blocking the restore tail.
        if applied:
            defer_remove_tree(cfg.path("envsync"))
        else:
            remove_tree(cfg.path("envsync"))


def restore_env(cfg: Config) -> str:
    branch = probe_branch(cfg)
    candidates = collect_env_candidates(cfg)
    rel_epoch = release_epoch(candidates)
    branch_error: Exception | None = None

    window_s = int(getattr(cfg, "env_sync_prefer_release_window_s", 0) or 0)
    if branch_is_preferred(branch, candidates, window_s):
        try:
            source = _apply_branch_source(cfg, branch)
            guard_bridge_version(cfg)
            return source
        except Exception as exc:  # noqa: BLE001
            branch_error = exc
            msg = f"env-sync restore failed: {exc}"
            if release_fallback_allowed(cfg, branch, rel_epoch):
                warn(f"{msg}; release fallback is safe (release is not older)")
            else:
                raise SnapshotError(
                    f"{msg}; refusing an older release env over the fresh env-sync branch "
                    f"(branch {branch.commit[:12] or '?'}, "
                    f"release {time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(rel_epoch)) if rel_epoch else 'none'}). "
                    "Set ENV_ALLOW_STALE_RELEASE=1 only for a deliberate "
                    "availability-over-freshness trade-off."
                ) from exc
    elif branch.available and candidates:
        newer = branch.epoch - rel_epoch
        log(
            f"env-sync branch is not newer enough than the release "
            f"(branch commit {branch.commit[:12] or '?'}, delta={newer}s, "
            f"window={window_s}s); using release packages"
        )

    if not candidates:
        if isinstance(branch_error, IntegrityError):
            # A corrupt branch DB must not be replaced by an empty baseline:
            # the bridge would push that empty state back over the branch.
            raise SnapshotError(
                "env-sync branch failed integrity verification and no release fallback exists: "
                f"{branch_error}"
            ) from branch_error
        warn("no usable environment snapshot; bootstrapping from the repository baseline")
        return "bootstrap"

    assert_absence_not_stale(cfg, branch, rel_epoch)

    errors: list[str] = []
    integrity_failure = isinstance(branch_error, IntegrityError)
    for candidate in candidates:
        stage = None
        applied = False
        try:
            if candidate.kind == "new":
                stage = _stage_new_env(cfg, candidate)
            else:
                stage = _stage_legacy_env(cfg, candidate)
            apply_t0 = time.monotonic()
            _apply_staged_env(cfg, stage)
            log(f"env applied in {time.monotonic() - apply_t0:.1f}s")
            if branch.available:
                # Never clone the branch just for a missing token; the contents
                # API is enough and keeps the fallback fast.
                token_overlay_api(cfg)
            guard_bridge_version(cfg)
            if branch_error is None and (branch.available or branch.commit):
                # R3260: the release path never clones env-sync, so seed just
                # the branch tip (commit+trees) for the next bridge push.
                seed_branch_tip(cfg, branch)
            applied = True
            return f"{candidate.label} ({candidate.when})"
        except Exception as exc:  # noqa: BLE001
            integrity_failure = integrity_failure or isinstance(exc, IntegrityError)
            errors.append(f"{candidate.label}: {exc}")
            warn(f"env candidate {candidate.label} rejected: {exc}")
        finally:
            if stage is not None:
                # R3242: the staged home/downloads are ~1.5GB.  A successful
                # apply no longer needs them; rename now and let a detached rm
                # delete them while the bootstrap checks run.  Failed
                # candidates stay synchronous: the next candidate may want the
                # disk space first.
                if applied:
                    defer_remove_tree(stage)
                else:
                    remove_tree(stage)
    # R3255: the release is now preferred inside the freshness window, so a
    # transient release failure must not silently boot the baseline while a
    # verified branch from the same run end is available.  Only retry a branch
    # that is not older than the release; an older branch would overwrite
    # newer state.  Integrity failures stay fail-closed as before.
    if (
        branch_error is None
        and branch.available
        and branch.epoch >= rel_epoch
        and not integrity_failure
    ):
        warn("all release env candidates failed; falling back to the env-sync branch")
        try:
            source = _apply_branch_source(cfg, branch)
            guard_bridge_version(cfg)
            return source
        except Exception as exc:  # noqa: BLE001
            warn(f"env-sync fallback after release failure failed: {exc}")
    if integrity_failure:
        # A checksum/size/quick_check failure is not an availability problem.
        # Booting the baseline would hide tampering or a truncated object, so
        # fail the step and leave the previous environment authoritative.
        raise SnapshotError(
            "environment snapshots failed integrity verification: " + " | ".join(errors[-3:])
        )
    # Preserve the historical availability contract: a transient network
    # failure must not prevent the job from booting the repository baseline.
    warn(
        "all environment snapshots failed; bootstrapping from the repository baseline "
        f"({len(errors)} candidate(s): {' | '.join(errors[-3:])})"
    )
    return "bootstrap"


# ------------------------------------------------------------- targets apply
def _records_entries() -> list[str]:
    return ["workspace-snapshots", "state", "tasks", "sessions", "loop-state.md"]


def _safe_index(index: dict[str, Any]) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    for entry in index.get("snapshots") or []:
        if not isinstance(entry, dict):
            continue
        name = entry.get("dir")
        if not isinstance(name, str) or not SAFE_DIR_RE.fullmatch(name) or name in (".", ".."):
            warn(f"ignoring unsafe index entry {name!r}")
            continue
        out.append(entry)
    return out


def _move_with_backup(src: Path, dst: Path, backup_root: Path) -> Path | None:
    """Move src to dst, preserving the old dst under backup_root.

    `backup_root` is inside the destination directory, so the old -> backup
    rename is always same-filesystem.  The staged source may live on another
    filesystem (GitHub's /tmp); in that case copy next to `dst` first and then
    rename, so the live path still changes atomically.

    On any failure the previous dst is put back before raising.  Callers only
    append to their rollback list after this returns, so this function must be
    self-healing: otherwise a failed copy would leave the workspace deleted.
    """
    ensure_dir(dst.parent)
    ensure_dir(backup_root)
    saved: Path | None = None
    if dst.exists() or dst.is_symlink():
        saved = backup_root / dst.name
        if saved.exists() or saved.is_symlink():
            remove_tree(saved)
        os.replace(dst, saved)
    incoming: Path | None = None
    try:
        try:
            os.replace(src, dst)
        except OSError as exc:
            if exc.errno != errno.EXDEV:
                raise
            incoming = dst.parent / f".snapshot-incoming-{dst.name}-{os.getpid()}"
            remove_tree(incoming)
            shutil.copytree(src, incoming, symlinks=True)
            os.replace(incoming, dst)
            remove_tree(src)
    except BaseException:
        # Drop a half-written incoming tree, then restore the old dst.
        if incoming is not None:
            remove_tree(incoming)
        try:
            if dst.exists() or dst.is_symlink():
                remove_tree(dst)
            if saved is not None and (saved.exists() or saved.is_symlink()):
                os.replace(saved, dst)
        except OSError as restore_exc:
            warn(f"failed to restore {dst} after an apply error: {restore_exc}")
        raise
    return saved


def _rollback_moves(moves: list[tuple[Path, Path | None]]) -> None:
    for original, saved in reversed(moves):
        try:
            if original.exists() or original.is_symlink():
                remove_tree(original)
            if saved is not None and (saved.exists() or saved.is_symlink()):
                os.replace(saved, original)
        except OSError as exc:
            warn(f"rollback failed for {original}: {exc}")


def _apply_records(cfg: Config, stage: Path) -> tuple[list[tuple[Path, Path | None]], Path]:
    backup = cfg.sessions_dir / f".snapshot-backup-{int(time.time())}-{os.getpid()}"
    moves: list[tuple[Path, Path | None]] = []
    try:
        for name in _records_entries():
            src = stage / name
            if not src.exists():
                continue
            dst = cfg.sessions_dir / name
            saved = _move_with_backup(src, dst, backup)
            moves.append((dst, saved))
    except BaseException:
        # A later record file failed after earlier ones were swapped.  Undo
        # the partial application so the live sessions dir never holds a
        # mixed-generation record set (index from gen N, tasks from gen N-1).
        _rollback_moves(moves)
        remove_tree(backup)
        raise
    return moves, backup


def _slim_has_refs(info: dict[str, Any]) -> bool:
    """True when the entry carries the R3229/R3256 local-ref contract."""
    return bool(
        info.get("current_source")
        or info.get("refs")
        or info.get("stashes")
        or info.get("pack")
        or info.get("bundle")
        or info.get("refs_digest")
    )


def _slim_attach(
    repo: Path, commit: str, branch: str, *, origin_tracking: bool
) -> None:
    """Point HEAD at the reconstructed commit and reset the extracted index."""
    if branch:
        git(repo, "update-ref", f"refs/heads/{branch}", commit, timeout=15)
        git(repo, "symbolic-ref", "HEAD", f"refs/heads/{branch}", timeout=15)
        if origin_tracking:
            git(repo, "update-ref", f"refs/remotes/origin/{branch}", commit, timeout=15)
    else:
        git(repo, "update-ref", "--no-deref", "HEAD", commit, timeout=15)
    git(repo, "reset", "-q", "--mixed", timeout=30)


def _slim_fallback_commit(repo: Path, message: str) -> None:
    """Keep the worktree usable when a legacy slim entry cannot fetch."""
    git(repo, "add", "-A", timeout=120)
    git(
        repo,
        "-c",
        "user.name=opencode-ci",
        "-c",
        "user.email=opencode-ci@users.noreply.github.com",
        "commit",
        "-q",
        "--allow-empty",
        "-m",
        message,
        timeout=120,
    )


def _rebuild_nested_slim(
    cfg: Config,
    target: Path,
    name: str,
    nested: dict[str, Any],
    bundle_root: Path,
) -> None:
    """Rebuild one nested slim repository (the loop body of R3023)."""
    nd = str(nested.get("dir") or "")
    sub = target / nd
    nested_t0 = time.monotonic()
    remote = str(nested.get("repo") or "")
    branch = str(nested.get("branch") or "")
    commit = str(nested.get("commit") or "")
    nested_source = str(nested.get("current_source") or "")
    extended = _slim_has_refs(nested)
    git(sub, "init", "-q", timeout=30)
    if remote:
        git(sub, "remote", "add", "origin", remote, timeout=15)
    if nested_source == "bundle":
        # R3233: same as the top-level bundle path.  `.probe/pcb-data` is
        # one commit ahead of origin; the origin fetch can only fail, and a
        # shallow clone rebuild never needed its objects.  The bundle fetch
        # in restore_refs() provides the branch tip and prereqs.
        if not (nested.get("pack") or nested.get("bundle")):
            raise SnapshotError(
                f"nested slim target {name}/{nd}: bundled current branch has no local-ref artifact"
            )
    else:
        ok = False
        if commit:
            proc = fetch_blobless(sub, "-q", "--depth=1", "origin", commit, timeout=60)
            ok = proc.returncode == 0
        if not ok and branch:
            proc = fetch_blobless(sub, "-q", "--depth=1", "origin", branch, timeout=60)
            if proc.returncode == 0 and commit:
                ok = git(sub, "cat-file", "-e", f"{commit}^{{commit}}", timeout=15).returncode == 0
        if ok and commit:
            _slim_attach(sub, commit, branch, origin_tracking=True)
        elif extended:
            raise SnapshotError(
                f"nested slim target {name}/{nd}: cannot fetch current commit "
                "from origin and the entry has no local-ref bundle for it"
            )
        else:
            _slim_fallback_commit(sub, "slim restore fallback: nested remote fetch failed")
            warn(f"nested slim target {name}/{nd}: remote fetch failed; kept a local commit")
    if extended:
        restore_refs(
            sub,
            nested,
            bundle_root,
            current_branch=branch,
            current_source=nested_source,
        )
        if nested_source == "bundle":
            if not commit or not (
                git(sub, "cat-file", "-e", f"{commit}^{{commit}}", timeout=15).returncode == 0
            ):
                raise SnapshotError(
                    f"nested slim target {name}/{nd}: bundled current commit is missing: {commit[:12]}"
                )
            _slim_attach(sub, commit, branch, origin_tracking=False)
    log(f"target rebuild {name}/{nd}: {time.monotonic() - nested_t0:.1f}s")


def _rebuild_slim(cfg: Config, entry: dict[str, Any]) -> None:
    name = str(entry["dir"])
    target = cfg.targets_dir / name
    started = time.monotonic()
    if not target.is_dir():
        raise SnapshotError(f"slim target {name} missing after extraction")
    bundle_root = cfg.sessions_dir / "workspace-snapshots"

    # R3261: each nested repository used to be rebuilt serially after the
    # top-level fetch, even though their .git directories are independent.
    # proxyip spent 1.6s + 2.4s there while its top-level fetch ran alone.
    # Start the nested workers first so their origin/bundle fetches overlap the
    # top-level one; the per-target worker pool above still bounds total
    # concurrency.  Failures are joined below and re-raised unchanged.
    nested_jobs = [
        nested
        for nested in entry.get("nested") or []
        if isinstance(nested, dict)
        and str(nested.get("dir") or "")
        and (target / str(nested["dir"])).is_dir()
        and not (target / str(nested["dir"]) / ".git").exists()
    ]
    nested_pool: ThreadPoolExecutor | None = None
    nested_futures = []
    if nested_jobs:
        nested_pool = ThreadPoolExecutor(
            max_workers=min(2, len(nested_jobs)),
            thread_name_prefix="target-nested",
        )
        nested_futures = [
            nested_pool.submit(_rebuild_nested_slim, cfg, target, name, nested, bundle_root)
            for nested in nested_jobs
        ]

    try:
        if not (target / ".git").exists():
            remote = str(entry.get("repo") or "")
            branch = str(entry.get("branch") or "")
            commit = str(entry.get("commit") or "")
            current_source = str(entry.get("current_source") or "")
            extended = _slim_has_refs(entry)
            git(target, "init", "-q", timeout=30)
            if remote:
                git(target, "remote", "add", "origin", remote, timeout=15)
            if current_source == "bundle":
                # R3233: the recorded bundle is the only authority for this branch
                # (it may not exist on origin at all).  Fetching the commit from
                # origin first wasted 20.4s for proxyip/.probe/pcb-data on
                # 2026-12-02 before GitHub answered "not our ref"; restore_refs()
                # below fetches the bundle and verifies the commit fail-closed.
                if not (entry.get("pack") or entry.get("bundle")):
                    raise SnapshotError(
                        f"slim target {name}: bundled current branch has no local-ref artifact"
                    )
            else:
                ok = False
                if commit:
                    proc = fetch_blobless(target, "-q", "--depth=1", "origin", commit, timeout=60)
                    ok = proc.returncode == 0
                if not ok and branch:
                    proc = fetch_blobless(target, "-q", "--depth=1", "origin", branch, timeout=60)
                    if proc.returncode == 0 and commit:
                        proc2 = git(target, "cat-file", "-e", f"{commit}^{{commit}}", timeout=15)
                        ok = proc2.returncode == 0
                if ok and commit:
                    _slim_attach(target, commit, branch, origin_tracking=True)
                elif extended:
                    raise SnapshotError(
                        f"slim target {name}: cannot fetch current commit from origin "
                        "and the entry has no local-ref bundle for it"
                    )
                else:
                    # Never leave a workspace without .git (the next save would drop
                    # it from the index).  Keep the worktree as a local commit.
                    _slim_fallback_commit(target, "snapshot restore fallback: remote fetch failed")
                    warn(f"slim target {name}: remote fetch failed; kept a local commit")
            if extended:
                restore_refs(
                    target,
                    entry,
                    bundle_root,
                    current_branch=branch,
                    current_source=current_source,
                )
                if current_source == "bundle":
                    if not commit or not (
                        git(target, "cat-file", "-e", f"{commit}^{{commit}}", timeout=15).returncode == 0
                    ):
                        raise SnapshotError(
                            f"slim target {name}: bundled current commit is missing: {commit[:12]}"
                        )
                    _slim_attach(target, commit, branch, origin_tracking=False)
        for future in nested_futures:
            future.result()
    finally:
        if nested_pool is not None:
            nested_pool.shutdown(wait=True)
    log(f"target rebuild {name}: {time.monotonic() - started:.1f}s")


ALIASES_NAME = "aliases.json"


def _target_alias_links(cfg: Config) -> list[dict[str, str]]:
    """R3183：读取工作区别名表（随 records 快照保存）。

    历史目标目录是 `TARGETS_DIR/<name>`；运营者/会话习惯把新项目放在
    `$HOME/work/<name>`（例如 Car）。只把项目搬进 TARGETS_DIR 还不够——恢复后
    原路径会消失，下一次 `cd $HOME/work/Car` 直接失败。别名表把「目标名 →
    工作根下的相对链接」持久化，restore 在目标工作区落盘后重建符号链接。
    """
    data = read_json(cfg.sessions_dir / "workspace-snapshots" / ALIASES_NAME)
    if not isinstance(data, dict):
        return []
    links = data.get("links")
    if not isinstance(links, list):
        return []
    out: list[dict[str, str]] = []
    for item in links:
        if not isinstance(item, dict):
            warn(f"ignoring malformed target alias entry {item!r}")
            continue
        target = item.get("target")
        link = item.get("link")
        if not isinstance(target, str) or not isinstance(link, str):
            warn(f"ignoring malformed target alias entry {item!r}")
            continue
        out.append({"target": target, "link": link})
    return out


def _apply_target_aliases(cfg: Config) -> None:
    """R3183：为已恢复的目标工作区重建 `$HOME/work/<alias>` 符号链接。"""
    links = _target_alias_links(cfg)
    if not links:
        return
    root = cfg.targets_dir.parent
    created = 0
    for item in links:
        target = item["target"]
        rel = item["link"]
        if not SAFE_DIR_RE.fullmatch(target):
            warn(f"target alias {rel!r}: unsafe target name {target!r}")
            continue
        link_path = Path(rel)
        if link_path.is_absolute() or any(part in ("", ".", "..") for part in link_path.parts):
            warn(f"target alias {rel!r}: link must be a relative path below {root}")
            continue
        # Refuse to touch the snapshot infrastructure itself.  A typo in the
        # alias table must never turn `targets`, `sessions` or the CI checkout
        # into a symlink.
        first = link_path.parts[0]
        if first in ("targets", "sessions", "opencode-ci") or first.startswith("_"):
            warn(f"target alias {rel!r}: refusing to replace infrastructure path")
            continue
        target_dir = cfg.targets_dir / target
        if target_dir.is_symlink() or not target_dir.is_dir():
            warn(f"target alias {rel!r}: target {target!r} is not a restored workspace")
            continue
        dst = root / link_path
        if dst.is_symlink():
            try:
                current = Path(os.readlink(dst))
            except OSError:
                current = Path("")
            if not current.is_absolute():
                current = (dst.parent / current).resolve()
            want = target_dir.resolve()
            if current == want:
                continue
            warn(f"target alias {rel!r}: points elsewhere ({current}); leaving it unchanged")
            continue
        if dst.exists():
            warn(f"target alias {rel!r}: path already exists and is not a symlink; leaving it unchanged")
            continue
        try:
            ensure_dir(dst.parent)
            dst.symlink_to(os.path.relpath(target_dir, dst.parent), target_is_directory=True)
            created += 1
        except OSError as exc:
            warn(f"target alias {rel!r}: could not create symlink: {exc}")
    if created:
        log(f"target aliases: restored {created} symlink(s)")


def _apply_targets(cfg: Config, stage: Path, index: dict[str, Any]) -> None:
    entries = _safe_index(index)
    backup = cfg.targets_dir / f".snapshot-backup-{int(time.time())}-{os.getpid()}"
    moves: list[tuple[Path, Path | None]] = []
    try:
        # A missing target in the archive is not corruption: index entries are
        # deliberately kept for workspaces that vanished so a later generation
        # can revive them.  The reverse (archive entry missing from the index)
        # is ignored too; records own the index.
        available = [e for e in entries if (stage / str(e["dir"])).is_dir()]
        missing = [str(e["dir"]) for e in entries if not (stage / str(e["dir"])).is_dir()]
        if missing:
            warn(
                "index lists workspaces absent from this generation (kept as-is): "
                + ", ".join(missing[:8])
            )
        if not available:
            raise SnapshotError("target archive contains none of the indexed workspaces")
        move_t0 = time.monotonic()
        for entry in available:
            src = stage / str(entry["dir"])
            dst = cfg.targets_dir / str(entry["dir"])
            saved = _move_with_backup(src, dst, backup)
            moves.append((dst, saved))
        log(f"targets moved in {time.monotonic() - move_t0:.1f}s")
        # R3251: rebuild the slim targets concurrently.  Each target is an
        # independent checkout and the slow part is per-repo origin fetches and
        # ref reconstruction; four workers overlap that network latency and git
        # CPU instead of paying for four serial round trips.  A failure in any
        # worker is re-raised here before the fingerprint loop, so the existing
        # except block still rolls every moved workspace back.
        rebuilds = [
            entry
            for entry in available
            if str(entry.get("mode") or "").startswith("dirtar")
        ]
        if rebuilds:
            rebuild_t0 = time.monotonic()
            with ThreadPoolExecutor(
                max_workers=min(4, len(rebuilds)),
                thread_name_prefix="target-rebuild",
            ) as pool:
                futures = [pool.submit(_rebuild_slim, cfg, entry) for entry in rebuilds]
                for future in futures:
                    future.result()
            log(f"target rebuilds finished in {time.monotonic() - rebuild_t0:.1f}s")
        bad: list[str] = []
        strict = env_flag("SNAPSHOT_STRICT_TARGET_FP", False)
        fp_t0 = time.monotonic()
        for entry in available:
            name = str(entry["dir"])
            want = str(entry.get("fp") or "")
            if not want:
                continue
            got = fingerprint(cfg.targets_dir / name)
            if got != want:
                bad.append(f"{name} index={want[:12]} packed={got[:12]}")
                entry["fp"] = got
                entry["saved_at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        log(f"target fingerprints checked in {time.monotonic() - fp_t0:.1f}s")
        if bad:
            message = "restored target fingerprint differs from the index: " + "; ".join(bad[:6])
            if strict:
                raise SnapshotError(message)
            # Same policy as the previous implementation: the package itself
            # was checksum-verified and tar completed, so a differing fp means
            # a writer touched the worktree while it was being packed.  Keep
            # the restored tree, correct the index so the next generation does
            # not treat it as unchanged, and make the event visible.
            warn(message + " (package verified; refreshing the index)")
            save_index(cfg, index)
        remove_tree(backup)
        log(
            f"targets applied: {len(available)}/{len(entries)} workspace(s), "
            f"{'strict ' if strict else ''}fingerprints checked"
        )
        _apply_target_aliases(cfg)
    except BaseException:
        _rollback_moves(moves)
        remove_tree(backup)
        raise


@dataclass
class TargetStage:
    records: Path
    targets: Path
    roots: list[Path]

    def cleanup(self) -> None:
        for root in self.roots:
            remove_tree(root)


def _stage_section(
    store: ReleaseStore,
    section: Section,
    downloads: Path,
    dest: Path,
    label: str,
) -> None:
    """Download one archive section and extract it while the transfer runs.

    ``fetch-asset.sh`` publishes each page with rename(2); ``extract_tar``'s
    feeder waits for that page and checks size/SHA-256 before handing it to
    tar.  The first page is therefore verified and extracted while the next
    pages are still on the wire, instead of paying the download and the
    extraction back to back (R3225).  Any failure resets the staging
    directory and re-runs the plain download-then-extract path once, so a
    torn page costs a retry instead of rejecting the generation.
    """
    pending = store.start_fetch(section, downloads)
    if pending is None:
        parts = store.download_section(section, downloads)
        extract_tar(parts, dest, section.format, label=f"{label} extract")
        return
    by_name = {part.name: part for part in section.parts}
    ordered = [downloads / part.name for part in section.parts]

    def ready(path: Path) -> None:
        pending.wait_part(by_name[path.name])

    try:
        extract_tar(
            ordered,
            dest,
            section.format,
            label=f"{label} extract",
            part_ready=ready,
        )
        pending.wait()
    except Exception as exc:  # noqa: BLE001 - one retry through the plain path
        pending.kill()
        warn(f"{label}: streaming fetch+extract failed ({exc}); retrying download then extract")
        remove_tree(dest)
        ensure_dir(dest)
        parts = store.download_section(section, downloads)
        extract_tar(parts, dest, section.format, label=f"{label} extract")


def _stage_new_targets(cfg: Config, candidate: TargetCandidate) -> TargetStage:
    assert candidate.manifest and candidate.store
    manifest = candidate.manifest
    gen = manifest.generation
    rec_root = cfg.sessions_dir / f".snapshot-stage-{gen}-records"
    tgt_root = cfg.targets_dir / f".snapshot-stage-{gen}-targets"
    remove_tree(rec_root)
    remove_tree(tgt_root)
    ensure_dir(rec_root)
    ensure_dir(tgt_root)
    downloads = cfg.path(f"download-targets-{gen}")
    remove_tree(downloads)
    try:
        ensure_dir(cfg.state_dir)
        total = sum(
            p.bytes for section in (manifest.records, manifest.targets) if section for p in section.parts
        )
        require_space(cfg.state_dir, total * 2 + (256 << 20), "target restore staging")
        require_space(
            cfg.targets_dir,
            (sum(p.bytes for p in manifest.targets.parts) if manifest.targets else 0) * 4
            + (256 << 20),
            "target workspace extraction",
        )
        require_space(
            cfg.sessions_dir,
            (sum(p.bytes for p in manifest.records.parts) if manifest.records else 0) * 4
            + (64 << 20),
            "records extraction",
        )
        if manifest.records:
            stage_t0 = time.monotonic()
            _stage_section(
                candidate.store,
                manifest.records,
                downloads / "records",
                rec_root,
                "records",
            )
            log(f"records staged in {time.monotonic() - stage_t0:.1f}s")
        elif (cfg.sessions_dir / "workspace-snapshots/index.json").is_file():
            # A targets-only generation is unusual (save step always writes
            # records).  The live index is still a safe manifest of what the
            # archive contains.
            ensure_dir(rec_root / "workspace-snapshots")
            shutil.copy2(
                cfg.sessions_dir / "workspace-snapshots/index.json",
                rec_root / "workspace-snapshots/index.json",
            )
        if manifest.targets:
            stage_t0 = time.monotonic()
            _stage_section(
                candidate.store,
                manifest.targets,
                downloads / "targets",
                tgt_root,
                "targets",
            )
            log(f"targets staged in {time.monotonic() - stage_t0:.1f}s")
    except BaseException:
        remove_tree(rec_root)
        remove_tree(tgt_root)
        remove_tree(downloads)
        raise
    remove_tree(downloads)
    if not (rec_root / "workspace-snapshots/index.json").is_file():
        raise SnapshotError("records section has no workspace-snapshots/index.json")
    return TargetStage(rec_root, tgt_root, [rec_root, tgt_root])


def _stage_legacy_targets(cfg: Config, candidate: TargetCandidate) -> TargetStage:
    assert candidate.meta and candidate.store
    prefix = "stage-targets.tar.gz" if candidate.meta.asset.startswith("stage-") else "targets.tar.gz"
    section = candidate.meta.data.get("targets") or {}
    names = candidate.store.legacy_section_names(section, [prefix])
    if not names:
        raise SnapshotError(f"{candidate.label}: no targets assets")
    expected_bytes = int(section.get("bytes") or 0)
    expected_sha = str(section.get("sha256") or "")
    token = f"{os.getpid()}-{int(time.time())}"
    base = cfg.sessions_dir / f".snapshot-stage-legacy-{token}"
    tgt_root = cfg.targets_dir / f".snapshot-stage-legacy-{token}"
    remove_tree(base)
    remove_tree(tgt_root)
    ensure_dir(base)
    ensure_dir(tgt_root)
    try:
        require_space(cfg.sessions_dir, expected_bytes * 3 + (256 << 20), "legacy target staging")
        require_space(cfg.targets_dir, expected_bytes * 3 + (256 << 20), "legacy target extraction")
        parts = candidate.store.fetch_legacy_parts(
            names, expected_bytes, expected_sha, ensure_dir(base / "download")
        )
        raw = ensure_dir(base / "raw")
        extract_tar(parts, raw, _legacy_codec(parts), label="legacy targets extract")
        # Optional standalone records asset is newer than the copy embedded in
        # the targets package (targets can be carried while records change).
        rsec = candidate.meta.data.get("records") or {}
        rnames = candidate.store.legacy_section_names(rsec, ["records.tar.gz"])
        if rnames:
            try:
                rparts = candidate.store.fetch_legacy_parts(
                    rnames,
                    int(rsec.get("bytes") or 0),
                    str(rsec.get("sha256") or ""),
                    ensure_dir(base / "download-records"),
                )
                rec = ensure_dir(base / "records-overlay")
                extract_tar(rparts, rec, _legacy_codec(rparts), label="legacy records extract")
                if (rec / "workspace-snapshots/index.json").is_file():
                    for name in _records_entries():
                        if (rec / name).exists():
                            if (raw / name).exists():
                                remove_tree(raw / name)
                            shutil.move(str(rec / name), str(raw / name))
                    log("legacy standalone records overlaid")
            except Exception as exc:  # noqa: BLE001
                warn(f"legacy records overlay failed; keeping the embedded copy: {exc}")
        # Split the legacy package into records and target directories.  The
        # records half stays on the sessions filesystem so applying it is a
        # pure rename; target children are moved to a sibling staging dir of
        # TARGETS_DIR (shutil.move handles a cross-device /tmp copy).
        records_stage = ensure_dir(base / "records")
        for name in _records_entries():
            src = raw / name
            if src.exists():
                shutil.move(str(src), str(records_stage / name))
        for child in list(raw.iterdir()):
            if not child.is_dir() or child.is_symlink():
                continue
            if not SAFE_DIR_RE.fullmatch(child.name):
                warn(f"ignoring unsafe legacy target name {child.name!r}")
                continue
            shutil.move(str(child), str(tgt_root / child.name))
        if not (records_stage / "workspace-snapshots/index.json").is_file():
            current = cfg.sessions_dir / "workspace-snapshots/index.json"
            if not current.is_file():
                raise SnapshotError("legacy target package has no workspace-snapshots/index.json")
            ensure_dir(records_stage / "workspace-snapshots")
            shutil.copy2(current, records_stage / "workspace-snapshots/index.json")
    except BaseException:
        remove_tree(base)
        remove_tree(tgt_root)
        raise
    remove_tree(base / "raw")
    return TargetStage(records_stage, tgt_root, [base, tgt_root])


def restore_targets(cfg: Config) -> bool:
    if os.environ.get("CI_RECOVERY", "0") == "1":
        log("clean recovery: skipping target workspace restore")
        ensure_dir(cfg.targets_dir)
        for child in cfg.targets_dir.iterdir():
            remove_tree(child)
        return True
    candidates = collect_target_candidates(cfg)
    errors: list[str] = []
    for candidate in candidates:
        stage: TargetStage | None = None
        try:
            if candidate.kind == "new":
                stage = _stage_new_targets(cfg, candidate)
            else:
                stage = _stage_legacy_targets(cfg, candidate)
            if not any(stage.targets.iterdir()):
                # A records-only generation is legitimate (no target
                # workspaces changed or none exist).  Apply the index and
                # finish without touching TARGETS_DIR.
                rec_moves, rec_backup = _apply_records(cfg, stage.records)
                remove_tree(rec_backup)
                _apply_target_aliases(cfg)
                log(f"records applied from {candidate.label} (no target workspaces)")
                return True
            # Apply records first (the index), then workspaces transactionally.
            rec_t0 = time.monotonic()
            rec_moves, rec_backup = _apply_records(cfg, stage.records)
            log(f"records applied in {time.monotonic() - rec_t0:.1f}s")
            try:
                index = load_index(cfg)
                _apply_targets(cfg, stage.targets, index)
            except BaseException:
                _rollback_moves(rec_moves)
                remove_tree(rec_backup)
                raise
            remove_tree(rec_backup)
            log(f"targets source: {candidate.label}")
            return True
        except Exception as exc:  # noqa: BLE001
            errors.append(f"{candidate.label}: {exc}")
            warn(f"target candidate {candidate.label} rejected: {exc}")
        finally:
            if stage is not None:
                stage.cleanup()
    if candidates:
        # Same availability contract as env restore: a corrupt target package
        # keeps the fresh git baseline instead of failing the whole run.  The
        # records were rolled back by the failed candidate, so the live tree is
        # still self-consistent.
        warn(
            "all target snapshots failed; keeping the fresh git baseline "
            f"({len(errors)} candidate(s): {' | '.join(errors[-3:])})"
        )
    else:
        warn("no target workspace snapshot found; keeping the fresh git baseline")
    return False
