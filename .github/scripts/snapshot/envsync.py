"""The live env-sync branch as the freshest environment source.

The branch remains a Git fast-forward chain maintained by the running bridge.
We do not rewrite its format here; instead we treat it as one more *source
adapter* with strict verification.  The release v3 store is the fallback.
"""

from __future__ import annotations

import json
import os
import shutil
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .config import Config
from .pack import reconstruct_db, rsync_apply, sqlite_quick_check
from .util import (
    IntegrityError,
    SnapshotError,
    atomic_write,
    ensure_dir,
    git,
    gh_json,
    log,
    remove_tree,
    run,
    warn,
)


@dataclass
class BranchInfo:
    available: bool = False
    epoch: int = 0
    commit: str = ""
    age_min: int = 0
    reason: str = ""

    @property
    def fresh(self) -> bool:
        return self.available


def parse_iso(value: str) -> int:
    import calendar

    try:
        return int(calendar.timegm(time.strptime(value, "%Y-%m-%dT%H:%M:%SZ")))
    except (TypeError, ValueError, OverflowError):
        return 0


def probe(cfg: Config) -> BranchInfo:
    """Cheap freshness probe; a failure to probe never skips the branch.

    The GitHub API can be down while `git clone` still works.  Treating that
    as "branch unavailable" would silently restore an older release over a
    newer branch, which is exactly the data loss R2904 guarded against.  Only a
    definite missing/stale branch disables the branch path; an unknown probe
    result is marked available with ``epoch=0`` so the clone is attempted and
    a release fallback stays allowed if it fails.
    """
    if not cfg.env_sync_enabled:
        return BranchInfo(reason="disabled")
    try:
        data = gh_json(
            "api",
            f"repos/{cfg.repo}/commits/env-sync",
            "--jq",
            "{sha: .sha, date: .commit.committer.date}",
            timeout=30,
        )
    except Exception as exc:  # noqa: BLE001 - a missing branch is normal
        detail = str(exc)
        # R3087（D2）：只把明确的 404 / "Not Found" 当作 branch 缺失。
        # 旧判据还匹配小写 "not found"，`gh` 未安装时的
        # "command not found: gh" 会被误判为 branch 不存在，直接跳过
        # 可能更新的 env-sync 并用旧 release 覆盖（R2904 数据丢失类）。
        missing = "404" in detail or "Not Found" in detail
        return BranchInfo(
            available=not missing,
            reason=f"branch missing ({detail})" if missing else f"probe unknown ({detail})",
        )
    if not isinstance(data, dict) or not data.get("sha"):
        return BranchInfo(reason="branch missing")
    epoch = parse_iso(str(data.get("date") or ""))
    if not epoch:
        # The branch exists but its timestamp is unparsable.  Try it anyway;
        # env-sync.json carries an epoch that apply() verifies strictly.
        return BranchInfo(
            available=True,
            commit=str(data["sha"]),
            reason="freshness unknown (commit date unparsable)",
        )
    age = int((time.time() - epoch) / 60)
    if age > cfg.env_sync_max_age_min:
        return BranchInfo(
            available=False,
            epoch=epoch,
            commit=str(data["sha"]),
            age_min=age,
            reason=f"too old ({age}min > {cfg.env_sync_max_age_min}min)",
        )
    return BranchInfo(
        available=True,
        epoch=epoch,
        commit=str(data["sha"]),
        age_min=age,
        reason="ok",
    )


def _valid_git(path: Path) -> bool:
    if not (path / ".git").exists():
        return False
    proc = git(path, "rev-parse", "--is-inside-work-tree", timeout=15)
    return proc.returncode == 0 and (proc.stdout or b"").strip() == b"true"


def _clean_seed_junk(seed: Path) -> None:
    """Drop quarantine directories left inside the bridge worktree.

    Older versions renamed ``.git`` to ``.git.invalid-*`` *inside* the seed.
    The bridge stages the worktree with ``git add -A``, so such a directory was
    committed to the env-sync branch (566 MB observed) and made every later
    clone slower.  Quarantines now live beside the seed; this removes the
    historical leftovers before the worktree is reused.
    """
    for bad in seed.glob(".git.invalid-*"):
        warn(f"removing stale env-sync quarantine inside the worktree: {bad.name}")
        remove_tree(bad)


def _quarantine_seed(cfg: Config) -> None:
    seed = cfg.seed_dir
    if seed is None or not (seed / ".git").exists():
        return
    # Keep the quarantine *outside* the seed: the bridge uses this directory
    # as its worktree and commits top-level files.  A sibling rename stays on
    # the same filesystem (cheap) without polluting the branch.
    bad = seed.parent / f"{seed.name}.git.invalid-{int(time.time())}-{os.getpid()}"
    try:
        ensure_dir(seed.parent)
        remove_tree(bad)
        os.replace(seed / ".git", bad)
        warn(f"quarantined stale env-sync seed at {bad}")
    except OSError:
        remove_tree(seed / ".git")
        warn("could not quarantine env-sync seed; removed the temporary git cache")


def _origin(cfg: Config) -> str:
    return cfg.env_sync_origin


def _seed_fetch(cfg: Config, dest: Path) -> bool:
    seed = cfg.seed_dir
    if seed is None:
        return False
    _clean_seed_junk(seed)
    if not _valid_git(seed):
        if (seed / ".git").exists():
            _quarantine_seed(cfg)
        return False
    origin = _origin(cfg)
    proc = git(seed, "remote", "get-url", "origin", timeout=15)
    if proc.returncode != 0:
        git(seed, "remote", "add", "origin", origin, timeout=15)
    else:
        git(seed, "remote", "set-url", "origin", origin, timeout=15)
    log(f"env-sync: advancing cached seed (fetch timeout {cfg.seed_fetch_timeout:.0f}s)")
    t0 = time.monotonic()
    proc = git(
        seed,
        "fetch",
        "--depth",
        "1",
        "origin",
        "env-sync",
        timeout=cfg.seed_fetch_timeout,
    )
    if proc.returncode != 0:
        warn(f"env-sync seed fetch failed after {time.monotonic() - t0:.1f}s; full clone follows")
        _quarantine_seed(cfg)
        return False
    tip = (proc.stdout or b"").decode("utf-8", "replace").strip()
    tip = tip.splitlines()[-1] if tip else ""
    if not tip:
        # `git fetch` does not print the fetched sha on all versions.
        tip = git(seed, "rev-parse", "FETCH_HEAD", timeout=15).stdout.decode().strip()
    if not tip:
        warn("env-sync seed fetch produced no tip; full clone follows")
        _quarantine_seed(cfg)
        return False
    proc = git(seed, "checkout", "-f", "-B", "env-sync", tip, timeout=cfg.clone_timeout)
    if proc.returncode != 0:
        warn("env-sync seed could not check out the fetched tip; full clone follows")
        _quarantine_seed(cfg)
        return False
    remove_tree(dest)
    ensure_dir(dest)
    # Hardlink copy: payload files are read-only here, and DB reconstruction
    # writes a temp file then renames, so the seed worktree is never modified.
    try:
        run(["cp", "-al", str(seed) + "/.", str(dest) + "/"], timeout=cfg.clone_timeout)
        if (dest / "payload/.config/opencode").is_dir():
            log(f"env-sync: seed ready at {tip[:12]}")
            return True
    except Exception as exc:  # noqa: BLE001
        warn(f"env-sync seed hardlink copy failed: {exc}")
    remove_tree(dest)
    _quarantine_seed(cfg)
    return False


def prepare(cfg: Config, known: BranchInfo | None = None) -> tuple[Path, BranchInfo]:
    """Return a local checkout containing payload/ and env-sync.json.

    R2943: restore already probed freshness to decide whether the branch is
    preferred.  Probing again here costs another `gh api` round trip (up to
    30s).  Pass that result in; callers without a probe keep the old behavior.
    """
    info = known if known is not None else probe(cfg)
    if not info.available:
        raise SnapshotError(f"env-sync branch unavailable: {info.reason}")
    dest = cfg.path("envsync")
    remove_tree(dest)
    if cfg.seed_dir and (cfg.seed_dir / ".git").exists():
        if _seed_fetch(cfg, dest):
            return dest, info
    last: Exception | None = None
    for attempt in range(1, cfg.clone_attempts + 1):
        remove_tree(dest)
        log(
            f"env-sync: clone attempt {attempt}/{cfg.clone_attempts} "
            f"(timeout {cfg.clone_timeout:.0f}s)"
        )
        try:
            run(
                [
                    "git",
                    "clone",
                    "--depth",
                    "1",
                    "--single-branch",
                    "--branch",
                    "env-sync",
                    _origin(cfg),
                    str(dest),
                ],
                timeout=cfg.clone_timeout,
                label="env-sync clone",
            )
            if (dest / "payload/.config/opencode").is_dir():
                return dest, info
            raise SnapshotError("clone has no payload")
        except Exception as exc:  # noqa: BLE001
            last = exc
            warn(f"env-sync clone attempt {attempt} failed: {exc}")
            if attempt < cfg.clone_attempts:
                time.sleep(3 * attempt)
    remove_tree(dest)
    raise SnapshotError(f"env-sync clone failed: {last}")


def _read_manifest(branch: Path) -> dict[str, Any]:
    path = branch / "env-sync.json"
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise SnapshotError(f"env-sync manifest missing/invalid: {exc}") from exc
    if not isinstance(data, dict):
        raise SnapshotError("env-sync manifest is not an object")
    return data


def apply(cfg: Config, branch: Path, info: BranchInfo) -> BranchInfo:
    if not (branch / "payload/.config/opencode").is_dir():
        raise SnapshotError("env-sync payload is incomplete")
    data = _read_manifest(branch)
    epoch = int(data.get("epoch") or info.epoch or 0)
    if not epoch:
        raise SnapshotError("env-sync manifest has no valid epoch")
    age = int((time.time() - epoch) / 60)
    if age > cfg.env_sync_max_age_min:
        raise SnapshotError(f"env-sync branch too old ({age}min)")
    db_fmt = str(data.get("db_format") or "raw")
    db_bytes = int(data.get("db_bytes") or 0)
    db_path = branch / "payload/.local/share/opencode/opencode.db"
    t0 = time.monotonic()
    reconstruct_db(
        branch / "payload",
        fmt=db_fmt,
        expected_bytes=db_bytes,
        expected_sha=str(data.get("db_sha256") or ""),
        dest=db_path,
    )
    # Never let the compressed/chunked representation leak into $HOME on the
    # subsequent rsync.
    for suffix in (".zst", ".gz"):
        try:
            (db_path.with_name(db_path.name + suffix)).unlink()
        except FileNotFoundError:
            pass
    # `.part*` covers raw chunks (chunks) and per-chunk zstd (chunks-zstd).
    # R3206: indices are not fixed at two digits (5-digit/1MiB chunks).
    for chunk in db_path.parent.glob("opencode.db.[0-9]*.part*"):
        try:
            chunk.unlink()
        except OSError:
            pass
    ok, message = sqlite_quick_check(db_path)
    if not ok:
        raise IntegrityError(f"env-sync db quick_check failed: {message}")
    log(
        f"env-sync: applying payload (commit={info.commit[:12] or '?'} age={age}min "
        f"db={db_fmt} {db_path.stat().st_size} bytes)"
    )
    rsync_apply(
        branch / "payload",
        cfg.home,
        excludes=[
            "/.ssh",
            "/.config/gh",
            "/.gitconfig",
            "/.git-credentials",
            "/work",
        ],
        timeout=cfg.restore_env_deadline,
    )
    info.epoch = epoch
    info.age_min = age
    info.available = True
    log(f"env-sync: applied in {time.monotonic() - t0:.1f}s")
    return info


def seed_after_apply(cfg: Config, branch: Path) -> None:
    """Give the next bridge push a parent chain (avoids orphan-root reuploads)."""
    if cfg.seed_dir and not (cfg.seed_dir / ".git").exists() and (branch / ".git").exists():
        try:
            _clean_seed_junk(cfg.seed_dir)
            ensure_dir(cfg.seed_dir)
            os.replace(branch / ".git", cfg.seed_dir / ".git")
            if (branch / "env-sync.json").is_file():
                os.replace(branch / "env-sync.json", cfg.seed_dir / "env-sync.json")
            log("env-sync: seeded the next run's worktree from the restored tip")
        except OSError as exc:
            warn(f"env-sync seed move failed (next push may be an orphan root): {exc}")


def _seed_tip(seed: Path) -> str:
    proc = git(seed, "rev-parse", "--verify", "-q", "refs/heads/env-sync", timeout=15)
    return (proc.stdout or b"").decode("utf-8", "replace").strip() if proc.returncode == 0 else ""


def seed_branch_tip(cfg: Config, info: BranchInfo, timeout: float | None = None) -> bool:
    """R3260: give the next push a parent even when restore used the release.

    R3255 prefers the release inside the 120s freshness window.  That path
    never clones env-sync, so the bridge worktree starts without ``.git`` and
    its first sync creates an orphan root and re-uploads the whole ~2.9GB tree
    (2026-12-04 21:41Z: 652MB pack, 108s).  Fetch only the branch commit and
    trees (blobless, depth 1) into the seed worktree: the bridge re-rsyncs the
    payload from $HOME, so no checkout is needed, and ``git add``/``push`` can
    fast-forward from the old tip and send only the delta.

    Fail-open: a missing seed only costs the previous orphan-root upload.  A
    timeout or an unsupported server must never fail the restore.
    """
    try:
        return _seed_branch_tip(cfg, info, timeout)
    except Exception as exc:  # noqa: BLE001 - seeding must never reject a release
        warn(f"env-sync: next-run seed failed ({exc}); push may be an orphan root")
        return False


def _seed_branch_tip(cfg: Config, info: BranchInfo, timeout: float | None = None) -> bool:
    seed = cfg.seed_dir
    if seed is None or not (info.available or info.commit):
        return False
    if _valid_git(seed) and _seed_tip(seed):
        log("env-sync: next-run seed already has a parent; leaving it untouched")
        return False
    _clean_seed_junk(seed)
    if (seed / ".git").exists():
        _quarantine_seed(cfg)
    ensure_dir(seed)
    if git(seed, "init", "-q", timeout=15).returncode != 0:
        warn("env-sync: could not init the next-run seed; push may be an orphan root")
        return False
    git(seed, "remote", "add", "origin", _origin(cfg), timeout=15)
    t0 = time.monotonic()
    try:
        proc = git(
            seed,
            "fetch",
            "--depth",
            "1",
            "--filter=blob:none",
            "--no-tags",
            "origin",
            "env-sync",
            timeout=timeout if timeout is not None else min(cfg.seed_fetch_timeout, 20.0),
        )
    except SnapshotError as exc:
        warn(f"env-sync: next-run seed fetch failed ({exc}); push may be an orphan root")
        remove_tree(seed / ".git")
        return False
    tip = ""
    if proc.returncode == 0:
        try:
            tip = git(seed, "rev-parse", "FETCH_HEAD", timeout=15).stdout.decode().strip()
        except SnapshotError:
            tip = ""
    if not tip:
        remove_tree(seed / ".git")
        warn(
            "env-sync: could not fetch the next-run parent "
            f"after {time.monotonic() - t0:.1f}s; push may be an orphan root"
        )
        return False
    try:
        ok = git(seed, "update-ref", "refs/heads/env-sync", tip, timeout=15).returncode == 0
    except SnapshotError:
        ok = False
    if not ok:
        remove_tree(seed / ".git")
        warn("env-sync: could not record the next-run parent; push may be an orphan root")
        return False
    git(seed, "symbolic-ref", "HEAD", "refs/heads/env-sync", timeout=15)
    log(
        "env-sync: seeded the next run's worktree from branch "
        f"{tip[:12]} (blobless, {time.monotonic() - t0:.1f}s)"
    )
    return True


def token_overlay(cfg: Config, branch: Path) -> int:
    """Copy only missing bot credential files from the branch.

    A newer release may be missing a token that the operator added with
    `/addbots`; never overwrite files that the chosen source already restored.
    """
    payload = branch / "payload"
    if not payload.is_dir():
        return 0
    destinations = [
        (payload / ".opencode", cfg.home / ".opencode"),
        (payload / ".config/opencode", cfg.home / ".config/opencode"),
    ]
    added = 0
    ensure_dir(cfg.home / ".opencode")
    ensure_dir(cfg.home / ".config/opencode")
    for src_dir, dst_dir in destinations:
        if not src_dir.is_dir():
            continue
        for src in sorted(src_dir.glob("tg*.env")):
            if not (src.name == "tg.env" or (src.name.startswith("tg-bot") and src.name.endswith(".env"))):
                continue
            dst = dst_dir / src.name
            if dst.exists() and dst.stat().st_size > 0:
                continue
            try:
                shutil.copy2(src, dst)
                os.chmod(dst, 0o600)
                added += 1
            except OSError as exc:
                warn(f"could not rescue {src.name} from env-sync: {exc}")
    if added:
        log(f"rescued {added} bot credential file(s) from env-sync")
    return added


def token_overlay_api(cfg: Config) -> int:
    """Cheap token rescue without cloning the multi-hundred-MB branch.

    The GitHub contents API is enough for the few small credential files; this
    keeps a release fallback fast while preserving the `/addbots` credentials
    that only exist on the env-sync branch.
    """
    if not cfg.env_sync_enabled:
        return 0
    import base64

    added = 0
    ensure_dir(cfg.home / ".opencode")
    ensure_dir(cfg.home / ".config/opencode")
    for remote_dir, local_dir in ((".opencode", cfg.home / ".opencode"), (".config/opencode", cfg.home / ".config/opencode")):
        try:
            raw = gh_json(
                "api",
                f"repos/{cfg.repo}/contents/{remote_dir}?ref=env-sync",
                timeout=30,
                check=False,
            )
        except Exception:
            continue
        if not isinstance(raw, list):
            continue
        for item in raw:
            if not isinstance(item, dict) or item.get("type") != "file":
                continue
            name = str(item.get("name") or "")
            if not (name == "tg.env" or (name.startswith("tg-bot") and name.endswith(".env"))):
                continue
            dest = local_dir / name
            if dest.exists() and dest.stat().st_size > 0:
                continue
            try:
                payload = gh_json(
                    "api",
                    f"repos/{cfg.repo}/contents/{remote_dir}/{name}?ref=env-sync",
                    timeout=30,
                )
                content = str(payload.get("content") or "").replace("\n", "")
                if not content:
                    continue
                data = base64.b64decode(content)
                if b"TG_BOT_TOKEN=" not in data:
                    continue
                atomic_write(dest, data, mode=0o600)
                added += 1
            except Exception as exc:  # noqa: BLE001
                warn(f"could not rescue {remote_dir}/{name} via API: {exc}")
    if added:
        log(f"rescued {added} bot credential file(s) from env-sync via API")
    return added
