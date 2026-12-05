#!/usr/bin/env python3
"""snapshotctl - the single entry point for CI environment snapshots.

Commands
--------
  save-workspace [--refresh-fp]   index target worktrees / fingerprints
  snapshot                        capture and publish a generation (env-sync
                                  branch push only when a rollover request waits)
  restore-env                     restore $HOME (branch, v3 release, legacy)
  restore-targets                 restore records + target workspaces
  list                            show published generations
  verify [generation]             download and checksum every object
  prune                           delete generations beyond the retention count

The bash scripts in .github/scripts are thin wrappers around these commands so
the workflow files do not need to change while the implementation is replaced.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
import traceback
from concurrent.futures import Future, ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from snapshot.capture import (  # noqa: E402
    Build,
    capture_db_from_home,
    capture_env_from_home,
    capture_records,
    capture_targets,
    make_generation,
)
from snapshot.config import Config, main_config  # noqa: E402
from snapshot.manifest import Manifest, Section, manifest_asset_name  # noqa: E402
from snapshot.restore import restore_env, restore_targets  # noqa: E402
from snapshot.retention import prune_repo_bundles  # noqa: E402
from snapshot.store import ReleaseStore  # noqa: E402
from snapshot.targets_index import (  # noqa: E402
    entries_for_capture,
    index_digest,
    index_targets,
    load_index,
    refresh_fingerprints,
)
from snapshot.util import (  # noqa: E402
    SnapshotError,
    atomic_write,
    atomic_write_json,
    ensure_dir,
    error,
    gh,
    human_bytes,
    log,
    remove_tree,
    require_tools,
    sha256_bytes,
    warn,
    which,
)


# --------------------------------------------------------------------- helpers
def _now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def _parse_iso(value: str) -> int:
    import calendar

    try:
        return int(calendar.timegm(time.strptime(value, "%Y-%m-%dT%H:%M:%SZ")))
    except (TypeError, ValueError, OverflowError):
        return 0


def _repo_bundle_keep() -> int:
    """R3192: number of archives per repository label to carry.

    ``0`` disables pruning; invalid values fall back to the default instead of
    failing the run-end snapshot.
    """
    raw = (os.environ.get("SNAPSHOT_REPO_BUNDLE_KEEP") or "1").strip()
    try:
        keep = int(raw)
    except ValueError:
        warn(f"SNAPSHOT_REPO_BUNDLE_KEEP={raw!r} is not an integer; using 1")
        return 1
    if keep < 0:
        warn(f"SNAPSHOT_REPO_BUNDLE_KEEP={keep} is negative; using 1")
        return 1
    return keep


def _tail(data: bytes, lines: int = 12) -> str:
    text = data.decode("utf-8", "replace").strip().splitlines()
    return "\n".join(text[-lines:])


def _privacy_check(cfg: Config) -> None:
    """The packages contain the whole $HOME and every chat message.

    Publishing them to a public repository would be an unrecoverable leak, so
    verify visibility unless the caller explicitly opted out for local tests.
    """
    if cfg.allow_public or not cfg.repo:
        return
    if not which("gh"):
        warn("gh is unavailable; skipping the private-repository check")
        return
    raw = gh(
        "repo",
        "view",
        cfg.repo,
        "--json",
        "isPrivate",
        "--jq",
        ".isPrivate",
        timeout=60,
        check=False,
    )
    if raw.strip() != "true":
        raise SnapshotError(
            f"SESSIONS_REPO={cfg.repo} is not verifiably private "
            f"(isPrivate={raw.strip() or 'unknown'}); refusing to publish chat/env snapshots"
        )


def _durable_marker() -> Path:
    root = Path(os.environ.get("RUNNER_TEMP") or "/tmp")
    return root / "snapshot-env.durable"


def _rollover_requests_pending(cfg: Config) -> bool:
    """R3257: only the branch push makes a 429 rollover request durable.

    The release env is packed from $HOME on every `always` round, so the
    run-end branch push is redundant for restore and for the relay unless a
    request is waiting in $HOME.  Any recent request file counts (not only an
    "actionable" one): a false positive merely runs the old path, while a
    false negative could drop the request.  The workflow's relay check uses
    the same 24h mtime window.
    """
    override = os.environ.get("ROLLOVER_REQUEST_DIR", "")
    root = (
        Path(override)
        if override
        else cfg.home / ".config/opencode/rollover-requests"
    )
    try:
        candidates = list(root.glob("ses_*.json"))
    except OSError:
        return True
    cutoff = time.time() - 24 * 3600
    for path in candidates:
        try:
            if path.stat().st_mtime >= cutoff:
                return True
        except OSError:
            # A request we cannot inspect must keep the old, safe path.
            return True
    return False


def _run_env_sync(cfg: Config) -> bool:
    """Ask the bridge's own incremental sync to push the branch first.

    The branch remains the freshest source; the release is the fallback.  A
    failed push does not abort the run: the caller packs a fresh release env
    from $HOME instead, which is exactly what the operator needs if the branch
    is broken.
    """
    if not cfg.env_sync_enabled:
        log("env-sync push disabled by SNAPSHOT_DISABLE_ENV_SYNC")
        return False
    script = cfg.sessions_dir / "opencode/config/scripts/env-sync.sh"
    if not script.is_file():
        log(f"env-sync push skipped: {script} is missing")
        return False
    wait = os.environ.get("ENV_SYNC_WAIT_SECONDS", "8")
    env = {
        "ENV_SYNC_WHY": "run-end",
        "ENV_SYNC_TIMEOUT": os.environ.get("ENV_SYNC_TIMEOUT", "180"),
        "ENV_SYNC_WAIT_LOCK": "1",
        "ENV_SYNC_WAIT_SECONDS": wait,
    }
    last: str = ""
    for attempt in (1, 2):
        started = time.monotonic()
        try:
            # `run()` already kills the whole process group on timeout.  Do not
            # depend on the coreutils `timeout` binary here: a missing helper
            # must degrade to "branch push unavailable", not abort the release
            # capture that follows.
            proc = safe_run(
                ["bash", str(script)],
                env=env,
                timeout=320,
                capture=True,
            )
            rc = proc.returncode
            output = (proc.stdout or b"") + (proc.stderr or b"")
        except Exception as exc:  # noqa: BLE001 - branch push is best effort
            rc = -1
            output = b""
            last = str(exc)
            warn(f"run-end env-sync attempt {attempt}/2 could not start: {exc}")
        took = time.monotonic() - started
        if rc == 0:
            marker = _durable_marker()
            ensure_dir(marker.parent)
            atomic_write(marker, b"")
            log(f"run-end env-sync ok in {took:.1f}s; branch state is durable")
            return True
        last = _tail(output) or last
        warn(
            f"run-end env-sync attempt {attempt}/2 failed rc={rc} "
            f"after {took:.1f}s (75 means the bridge holds the lock)"
        )
        if last:
            for line in last.splitlines()[-6:]:
                print(f"  env-sync: {line}", flush=True)
        if attempt == 1:
            time.sleep(2)
    return False


def safe_run(*args, **kwargs):
    """run() without raising on a nonzero rc (env-sync owns its retry policy)."""
    from snapshot import util

    kwargs["check"] = False
    return util.run(*args, **kwargs)


def _remote_has(store: ReleaseStore, section: Section | None) -> bool:
    if not section or not section.parts:
        return False
    try:
        remote = store.assets(refresh=True)
    except Exception as exc:  # noqa: BLE001 - carrying is an optimization
        # A transient API failure must not abort a snapshot whose branch push
        # already made the state durable.  Treat it as "not verified" and pack
        # a fresh section instead of trusting remote objects we cannot list.
        warn(f"could not verify remote objects for {section.label}: {exc}")
        return False
    return all(
        part.name in remote and remote[part.name].size == part.bytes
        for part in section.parts
    )


def _env_capture_plan(
    cfg: Config, previous: Manifest | None, sync_ok: bool
) -> tuple[bool, bool]:
    """Return ``(pack_home, pack_db)`` for this generation.

    ``auto`` carries the previous $HOME package while it is inside the carry
    window.  The old rule forced a full re-tar whenever the run-end env-sync
    could not take the bridge lock, even when the previous package was minutes
    old and the branch push was merely delayed.  That re-tarred and re-uploaded
    ~2 GB of unchanged home every round.

    The DB is different: it changes every round, so a failed branch push still
    refreshes it from $HOME (the release is the fallback when the branch is
    unavailable).  Only a complete previous env can be carried; the caller
    forces a full pack when the objects are missing remotely.
    """
    if cfg.env_full_capture == "always":
        return True, True
    if cfg.env_full_capture == "never":
        return False, False
    if previous is None or previous.env is None or previous.env_db is None:
        return True, True
    packed = _parse_iso(previous.env_packed_at())
    if not packed:
        return True, True
    interval = float(os.environ.get("SNAPSHOT_ENV_PACK_INTERVAL_HOURS", "12"))
    fresh = (time.time() - packed) < interval * 3600
    if sync_ok:
        return (False, False) if fresh else (True, True)
    # No fresh branch push: keep the release fallback useful without paying
    # for an unchanged $HOME tar.  Refresh the DB, which is the changing part.
    return (False, True) if fresh else (True, True)


def _entry_carry_key(entry: dict) -> str:
    """R3009（D6）：carry 判据必须包含重建元数据，不能只比工作树 fp。

    `fingerprint()` 只看 HEAD/branch/工作树；commit 变得不可达时
    `refresh_fingerprints()` 会把 dirtar-slim 重判成 dirtar，fp 却不变。
    若摘要只含 dir=fp，旧的不含 .git 的 slim 包会被 carry 到新索引，
    恢复时 commit 不可达只能落本地 fallback，错误历史还被写回下一代。
    nested 列表按 dir 排序，避免 os.walk 顺序造成假漂移。
    """
    nested = entry.get("nested") or []
    if not isinstance(nested, list):
        nested = []
    nested = sorted(
        (n for n in nested if isinstance(n, dict)),
        key=lambda n: str(n.get("dir") or ""),
    )
    nested_seen = entry.get("nested_seen") or []
    if not isinstance(nested_seen, list):
        nested_seen = []
    nested_seen = sorted(
        (n for n in nested_seen if isinstance(n, dict)),
        key=lambda n: str(n.get("dir") or ""),
    )
    return json.dumps(
        {
            "dir": str(entry.get("dir") or ""),
            "fp": str(entry.get("fp") or ""),
            # R3139（D6）：全量包带 .git/index；fp 只看工作树，暂存 blob 与
            # 工作树相同或已覆盖回 HEAD 时 fp 不变。carry key 必须带上 index
            # 摘要，否则旧包被复用，恢复后暂存版本静默退回 HEAD。
            "index": str(entry.get("index") or ""),
            "mode": str(entry.get("mode") or "dirtar"),
            "commit": str(entry.get("commit") or ""),
            "repo": str(entry.get("repo") or ""),
            "branch": str(entry.get("branch") or ""),
            # R3229（D6）：slim 包不再携带 .git，本地分支/stash 只由 refs_digest
            # 和 target-bundles/ 里的 bundle 描述。carry key 不含这些字段时，
            # 本地 ref 变化后旧 slim 包会被复用，新 ref 在恢复后静默丢失。
            "refs_digest": str(entry.get("refs_digest") or ""),
            # R3256：新代把本地 ref 历史写成已建索引的 pack+idx；carry key
            # 必须带上两者，否则旧 slim 包会被复用，恢复端读不到新产物。
            "pack": str(entry.get("pack") or ""),
            "pack_sha256": str(entry.get("pack_sha256") or ""),
            "pack_idx": str(entry.get("pack_idx") or ""),
            "pack_idx_sha256": str(entry.get("pack_idx_sha256") or ""),
            "bundle": str(entry.get("bundle") or ""),
            "bundle_sha256": str(entry.get("bundle_sha256") or ""),
            # R3229（D6）：shallow 边界决定 bundle 能否被正常 fetch；旧索引
            # 没有该字段，carry 时不能把修复前的包当成等价物。
            "bundle_shallow": [str(x) for x in entry.get("bundle_shallow") or []],
            "current_source": str(entry.get("current_source") or ""),
            "nested_seen": nested_seen,
            "nested": nested,
        },
        sort_keys=True,
        separators=(",", ":"),
    )


def _targets_fingerprint(cfg: Config, index: dict) -> tuple[str, list[dict], str]:
    entries = [dict(entry) for entry in entries_for_capture(cfg, index)]
    if not entries:
        return "", [], ""
    if any(not str(entry.get("fp") or "") for entry in entries):
        return "", entries, "mixed"
    for entry in entries:
        entry["index"] = index_digest(cfg.targets_dir / str(entry.get("dir") or ""))
    pairs = sorted(_entry_carry_key(entry) for entry in entries)
    digest = sha256_bytes(("\n".join(pairs) + "\n").encode())
    modes = {str(entry.get("mode") or "dirtar") for entry in entries}
    if modes == {"dirtar-slim"}:
        mode = "dirtar-slim"
    elif modes == {"dirtar"}:
        mode = "dirtar"
    else:
        mode = "mixed"
    return digest, entries, mode


def _env_sync_commit(cfg: Config) -> str:
    if not cfg.env_sync_enabled:
        return ""
    raw = gh(
        "api",
        f"repos/{cfg.repo}/commits/env-sync",
        "--jq",
        ".sha",
        timeout=20,
        check=False,
    )
    return raw.strip() if raw.strip() and " " not in raw.strip() else ""


def _non_opencode_timing(started: float) -> None:
    total = int(time.monotonic() - started)
    print(f"snapshot total: {total}s", flush=True)
    if total > 30:
        warn(
            f"snapshot total {total}s exceeds the 30s advisory "
            "(env-sync network latency is the usual cause)"
        )
    pre = os.environ.get("PRE_OPENCODE_T0", "")
    post = os.environ.get("POST_OPENCODE_T0", "")
    open_start = os.environ.get("OPENCODE_START_T0", "")
    try:
        pre_i, post_i, open_i = int(pre), int(post), int(open_start)
    except (TypeError, ValueError):
        warn("non-opencode timing unavailable (missing PRE_OPENCODE_T0/OPENCODE_START_T0/POST_OPENCODE_T0)")
        return
    if pre_i <= 0 or post_i <= 0 or open_i <= 0:
        warn("non-opencode timing unavailable (missing PRE_OPENCODE_T0/OPENCODE_START_T0/POST_OPENCODE_T0)")
        return
    setup = open_i - pre_i
    tail = int(time.time()) - post_i
    combined = setup + tail
    print(
        f"non-opencode timing: total {combined}s (setup {setup}s + post-run {tail}s; target <60s)",
        flush=True,
    )
    if combined > 60:
        warn(
            f"non-opencode CI time {combined}s exceeds the 60s target "
            f"(setup {setup}s + post-run {tail}s)"
        )


# -------------------------------------------------------------------- commands
def cmd_save_workspace(cfg: Config, args) -> int:
    require_tools(["git"], label="save-workspace")
    ensure_dir(cfg.sessions_dir / "state")
    ensure_dir(cfg.sessions_dir / "tasks")
    ensure_dir(cfg.sessions_dir / "sessions")
    snap = ensure_dir(cfg.sessions_dir / "workspace-snapshots")
    if not args.refresh_fp:
        # The previous implementation cleared the old per-target snapshot
        # directories on every save.  Keep doing that so stale bundles from an
        # older format cannot accumulate or be mistaken for the current index.
        for child in snap.iterdir():
            if child.name == "index.json":
                continue
            if child.is_dir() or child.is_symlink():
                remove_tree(child)
    index_path = snap / "index.json"
    if not index_path.is_file():
        atomic_write_json(index_path, {"version": 3, "snapshots": []})
    if args.refresh_fp:
        log("refreshing target fingerprints only (pre-pack pass)")
        index = refresh_fingerprints(cfg)
    else:
        index = index_targets(cfg)
    log(f"target snapshot index: {len(index.get('snapshots') or [])} entries")
    return 0


def _detach_prune(cfg: Config) -> bool:
    """R3261: run retention deletion after the snapshot process can exit.

    The run-end snapshot is on the round's critical path.  Prune used to cost
    ~2.4s after publish even though it only deletes generations that are no
    longer retained.  The successor run is dispatched while this step is still
    running, so a detached prune can finish during relay/notify/teardown; if
    the runner kills it first, the next round retries (prune is best effort).
    Only the GitHub runner detaches: local drills and unit tests keep the
    synchronous, observable path.
    """
    if os.environ.get("SNAPSHOT_PRUNE_DETACHED", "1") != "1":
        return False
    if os.environ.get("GITHUB_ACTIONS") != "true":
        return False
    log_path = Path(cfg.state_dir) / "prune.log"
    try:
        ensure_dir(cfg.state_dir)
        with open(log_path, "ab") as logfh:
            proc = subprocess.Popen(
                [
                    sys.executable,
                    str(Path(__file__).resolve()),
                    "prune",
                    "--keep",
                    str(cfg.keep_generations),
                ],
                stdout=logfh,
                stderr=subprocess.STDOUT,
                start_new_session=True,
                close_fds=True,
            )
    except OSError as exc:  # noqa: BLE001 - fall back to the synchronous prune
        warn(f"could not start detached prune: {exc}")
        return False
    log(f"prune started detached (pid {proc.pid}, log {log_path})")
    return True


def cmd_snapshot(cfg: Config, args) -> int:
    require_tools(["gh", "git", "tar", "split"], label="snapshot")
    started = time.monotonic()
    _privacy_check(cfg)

    live_db = cfg.home / ".local/share/opencode/opencode.db"
    # R2943：没有 WAL（或 WAL 为空）时 checkpoint 只是开一次 SQLite 连接，
    # 在冷 HOME 上纯属浪费；sqlite backup API 拍快照时本来就会把 WAL 一起读进去。
    wal = live_db.with_name(f"{live_db.name}-wal")
    if live_db.is_file() and wal.is_file() and wal.stat().st_size > 0:
        try:
            import sqlite3

            conn = sqlite3.connect(f"file:{live_db}?mode=ro", uri=True)
            try:
                conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            finally:
                conn.close()
            log("sqlite WAL checkpointed")
        except Exception as exc:  # noqa: BLE001 - a busy WAL is not fatal
            warn(f"sqlite WAL checkpoint skipped: {exc}")
    else:
        log("sqlite WAL checkpoint skipped (no WAL)")

    # R3192: repo-bundle.mjs keeps one archive per changed repository but never
    # deletes older ones.  A round generated 57 files / 1.06 GiB; both the
    # env-sync branch push and the release capture used to carry all of them.
    # Prune the live directory before either save path copies it.  The status
    # file still points at the newest archive, so keep one per label and leave
    # this best-effort (a failed prune must not lose the snapshot).
    keep = _repo_bundle_keep()
    if keep:
        try:
            removed, freed = prune_repo_bundles(
                cfg.home / ".config/opencode/repo-bundles", keep
            )
            if removed:
                log(
                    f"repo bundles: pruned {removed} stale archive(s), "
                    f"freed {human_bytes(freed)} (keep {keep}/label)"
                )
        except Exception as exc:  # noqa: BLE001 - retention is an optimization
            warn(f"repo bundle prune failed: {exc}")

    sync_ok = False
    branch_commit = ""
    sync_t0 = time.monotonic()
    # R3238: in `always` mode the release env is packed regardless of the
    # push outcome, so env-sync does not gate the capture plan.  Run the
    # 20s branch push in a worker and let $HOME capture, records and targets
    # proceed underneath it.  `auto` still waits: carry depends on sync_ok.
    # R3257: skip the run-end push entirely when no rollover request is
    # waiting.  The branch push exists to make those requests durable; the
    # release env is packed fresh from $HOME and is the restore source.  A
    # request that appears mid-capture is caught after the capture below.
    skip_env_sync = (
        cfg.env_full_capture == "always"
        and cfg.env_sync_enabled
        and not args.skip_env_sync
        and not _rollover_requests_pending(cfg)
    )
    sync_pool: ThreadPoolExecutor | None = None
    sync_future: Future | None = None
    env_sync_ran = False
    if skip_env_sync:
        log(
            "run-end env-sync skipped: no pending rollover request; "
            "the fresh release env is the durable source"
        )
    elif cfg.env_full_capture == "always" and cfg.env_sync_enabled and not args.skip_env_sync:
        sync_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="env-sync")
        sync_future = sync_pool.submit(_run_env_sync, cfg)
        env_sync_ran = True
    elif not args.skip_env_sync:
        sync_ok = _run_env_sync(cfg)
        env_sync_ran = True

    def finish_env_sync() -> bool:
        nonlocal sync_ok, branch_commit
        if sync_future is not None:
            try:
                sync_ok = sync_future.result()
            except Exception as exc:  # noqa: BLE001 - fallback capture still runs
                warn(f"env-sync worker failed: {exc}")
                sync_ok = False
        if sync_ok:
            try:
                branch_commit = _env_sync_commit(cfg)
            except Exception as exc:  # noqa: BLE001 - provenance only
                warn(f"could not record the env-sync branch commit: {exc}")
        elapsed = (
            time.monotonic() - sync_t0
            if sync_future is not None
            else time.monotonic() - started
        )
        print(
            f"snapshot timing: env-sync {'ok' if sync_ok else 'not durable'} "
            f"({elapsed:.1f}s)",
            flush=True,
        )
        return sync_ok

    if sync_future is None and not skip_env_sync:
        finish_env_sync()

    store = ReleaseStore(cfg)
    try:
        previous_manifests = store.valid_manifests(limit=max(3, cfg.keep_generations + 1))
    except Exception as exc:  # noqa: BLE001 - capture may still proceed
        warn(f"could not list previous generations: {exc}")
        previous_manifests = []
    previous = previous_manifests[0] if previous_manifests else None
    # Env completeness and target completeness are independent: a generation
    # published during a targets failure still has a perfectly usable env, and
    # vice versa.  Requiring both used to force a needless full env re-pack
    # whenever the previous generation was records/targets-only.
    previous_env_complete = bool(previous and previous.env and previous.env_db)
    previous_targets_complete = bool(previous and previous.targets)

    generation = make_generation(cfg)
    build = Build.create(cfg, generation)
    log(f"generation {generation} ({cfg.summary()})")

    # R3236: upload each packed section while the later sections are still
    # being captured.  Release object names are generation-unique, so an early
    # object can only become unreferenced garbage if this capture later fails;
    # the manifest still goes last and publish() retries any failed preupload.
    upload_jobs = max(1, min(8, int(os.environ.get("SNAPSHOT_UPLOAD_JOBS", "4"))))
    upload_pool = ThreadPoolExecutor(max_workers=upload_jobs)
    upload_futures: list[tuple[str, Future]] = []
    uploaded: set[str] = set()

    def preupload(section: Section | None) -> None:
        if section is None or section.state != "packed":
            return
        for part in section.parts:
            path = build.assets / part.name
            upload_futures.append(
                (part.name, upload_pool.submit(store._upload_batch, [path]))
            )

    def settle_uploads() -> set[str]:
        for name, future in upload_futures:
            try:
                future.result()
            except Exception as exc:  # noqa: BLE001 - publish() retries
                warn(f"preupload failed for {name}: {exc}")
            else:
                uploaded.add(name)
        if uploaded:
            log(f"preuploaded {len(uploaded)} object(s) while capturing later sections")
        return uploaded

    try:
        # A preupload needs the tag to exist.  publish() repeats this call; it
        # is idempotent and cached on the store.
        store.ensure_release()
    except Exception as exc:  # noqa: BLE001 - publish() owns the hard failure
        warn(f"could not ensure the release before preupload: {exc}")

    # R2943：只看总数无法定位保存耗时。各阶段打点，不改任何快照字节或门禁。
    def phase(label: str, t0: float) -> None:
        log(f"snapshot timing: {label} {time.monotonic() - t0:.1f}s")

    phase_t0 = time.monotonic()
    env_section: Section | None = None
    env_db_section: Section | None = None
    env_source = "none"
    env_db_source = "none"
    env_at = ""
    env_db_at = ""

    # R3248: targets are independent of the environment.  R3250: the index
    # refresh (4-5s of worktree hashing) moves into the same worker, so both it
    # and the 4-6s target tar hide under the much longer $HOME capture.  The
    # worker returns the index metadata; the main thread only reads it after
    # the join.  R3258 chains the records tar behind the same future, so the
    # worker can never write workspace-snapshots/index.json while the records
    # archive reads that directory.  R3259 removes the workflow's serial
    # save-workspace pre-pass: the full re-plan (which preserves dirtar→slim
    # flips) and the restored-pack reuse both happen in this worker.
    records_section: Section | None = None
    targets_section: Section | None = None
    carried_targets = False
    target_fp, target_entries, target_mode = "", [], ""

    def capture_targets_beside_env() -> tuple[
        Section | None, str, list[dict], str
    ]:
        nonlocal carried_targets, target_fp, target_entries, target_mode
        index: dict = {"snapshots": []}
        try:
            index_path = cfg.sessions_dir / "workspace-snapshots/index.json"
            try:
                index_age = time.time() - index_path.stat().st_mtime
            except OSError:
                index_age = float("inf")
            if index_age > 600 or not (load_index(cfg).get("snapshots") or []):
                # R3239：refresh_fingerprints 只对已经是 slim 的条目重判 slim
                # 条件，dirtar→slim 的翻转只发生在 index_targets。
                # R3259：workflow 不再预先 save-workspace，恢复出的 index mtime
                # 必然超过 600s，所以 run-end 正常走这里；index_targets 会按
                # refs_digest 复用上一代 target-bundles pack，不再每轮重建
                # 245MB 的 proxyip 本地 ref 包。
                index_targets(cfg)
            else:
                # Only a snapshot right after an explicit save-workspace lands
                # here.  Re-hash now so a file appended during env-sync is
                # represented by the tar.
                refresh_fingerprints(cfg)
            index = load_index(cfg)
            target_fp, target_entries, target_mode = _targets_fingerprint(cfg, index)
        except Exception as exc:  # noqa: BLE001 - env capture still matters
            warn(f"target index refresh failed ({exc}); targets will be omitted")

        def done(section: Section | None) -> tuple[
            Section | None, str, list[dict], str
        ]:
            # R3253: the target package is usually ready ~7s before the env
            # capture (targets pack 8s vs env 15s).  Submit its pages here so
            # the 104MiB upload hides under the rest of the env capture instead
            # of starting only after the join.  A submission failure is not a
            # capture failure: settle_uploads() warns and publish() retries.
            if section is not None:
                try:
                    preupload(section)
                except Exception as exc:  # noqa: BLE001 - publish owns the retry
                    warn(
                        f"target preupload submission failed ({exc}); "
                        "publish will retry"
                    )
            return section, target_fp, target_entries, target_mode

        if not target_entries:
            log("no target workspaces to capture")
            return done(None)
        prev_fp = str((previous.sources or {}).get("targets_fp") or "") if previous else ""
        if (
            previous_targets_complete
            and target_fp
            and prev_fp == target_fp
            and _remote_has(store, previous.targets)
        ):
            carried_targets = True
            log(
                f"targets carried from {previous.generation} "
                f"(fingerprint {target_fp[:12]}, {len(target_entries)} workspace(s))"
            )
            return done(previous.targets.carried(previous.generation))
        try:
            return done(capture_targets(cfg, index, build))
        except Exception as exc:  # noqa: BLE001
            if previous and previous.targets and _remote_has(store, previous.targets):
                warn(f"targets capture failed ({exc}); carrying the previous package")
                carried_targets = True
                return done(previous.targets.carried(previous.generation))
            warn(f"targets capture failed ({exc}); publishing without targets")
            return done(None)

    targets_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="targets")
    targets_future = targets_pool.submit(capture_targets_beside_env)

    # R3258: records depend on the target index, not on the env capture.  The
    # targets worker usually finishes well before the $HOME tar; chain the
    # records tar/upload behind it so the ~244MiB records upload hides under
    # the remaining env capture instead of starting only after the join.  The
    # worker waits for targets first, so index.json is stable while the
    # records tar reads it.
    def capture_records_after_targets() -> Section | None:
        try:
            targets_future.result()
        except Exception:  # noqa: BLE001 - the main join reports this failure
            pass
        try:
            section = capture_records(cfg, build)
        except Exception as exc:  # noqa: BLE001 - env capture still matters
            warn(f"records capture failed ({exc}); publishing without records")
            return None
        preupload(section)
        return section

    records_pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="records")
    records_future = records_pool.submit(capture_records_after_targets)

    try:
        # ---------------------------------------------------------- environment
        pack_env, pack_db = _env_capture_plan(
            cfg, previous if previous_env_complete else None, sync_ok
        )
        prev_env_available = bool(
            previous_env_complete
            and _remote_has(store, previous.env)
            and _remote_has(store, previous.env_db)
        )
        if not prev_env_available:
            # Carrying objects that are missing remotely would publish a
            # manifest that cannot be restored; pack both sections instead.
            pack_env, pack_db = True, True
        if not pack_env:
            env_section = previous.env.carried(previous.generation)
            env_source = f"carried:{previous.generation}"
            env_at = previous.env_packed_at()
            if not pack_db:
                env_db_section = previous.env_db.carried(previous.generation)
                env_db_source = f"carried:{previous.generation}"
                env_db_at = previous.env_db.packed_at or env_at
                log(
                    f"env carried from {previous.generation} "
                    f"(packed {env_at}); env-sync branch is the fresh source"
                )
            else:
                try:
                    env_db_section = capture_db_from_home(cfg, build)
                    env_db_source = "live-home"
                    env_db_at = env_db_section.packed_at
                    preupload(env_db_section)
                    log(
                        f"env carried from {previous.generation} (packed {env_at}); "
                        f"db refreshed from $HOME: {human_bytes(env_db_section.bytes)}"
                    )
                except Exception as exc:  # noqa: BLE001 - keep the previous DB
                    warn(f"db capture failed ({exc}); carrying the previous env_db")
                    env_db_section = previous.env_db.carried(previous.generation)
                    env_db_source = f"carried-after-error:{previous.generation}"
                    env_db_at = previous.env_db.packed_at or env_at
        else:
            try:
                env_section, env_db_section = capture_env_from_home(
                    cfg, build, on_home_packed=preupload
                )
                preupload(env_db_section)
                env_source = "live-home" if not sync_ok else "live-home-after-sync"
                env_db_source = "live-home"
                env_at = _now()
                env_db_at = env_db_section.packed_at
                log(
                    f"env captured from $HOME: {human_bytes(env_section.bytes)} packed, "
                    f"db {human_bytes(env_db_section.bytes)}"
                )
            except Exception as exc:  # noqa: BLE001 - keep targets/records usable
                if prev_env_available:
                    warn(f"env capture failed ({exc}); carrying the previous env")
                    env_section = previous.env.carried(previous.generation)
                    env_db_section = previous.env_db.carried(previous.generation)
                    env_source = f"carried-after-error:{previous.generation}"
                    env_db_source = f"carried-after-error:{previous.generation}"
                    env_at = previous.env_packed_at()
                    env_db_at = previous.env_db.packed_at or env_at
                else:
                    warn(f"env capture failed ({exc}); publishing without an env section")

        # -------------------------------------------------------------- targets
        # R3248/R3250: join the index refresh + pack that has been running
        # under the env capture.  Joining before records keeps index.json
        # stable while the records tar reads it.
        try:
            (
                targets_section,
                target_fp,
                target_entries,
                target_mode,
            ) = targets_future.result()
        except Exception as exc:  # noqa: BLE001 - the task handles known failures
            warn(f"targets capture failed ({exc}); publishing without targets")
        finally:
            targets_pool.shutdown(wait=True)
        # R3253: the target worker already submitted its pages via done().
        # preupload() is not idempotent (it would upload every part twice), so
        # do not call it again here.

        # -------------------------------------------------------------- records
        # R3258: the worker has been tarring/uploading records since the
        # targets join, so this join is usually free.  A records failure still
        # publishes the env/targets sections.
        try:
            records_section = records_future.result()
        except Exception as exc:  # noqa: BLE001 - env capture still matters
            warn(f"records capture failed ({exc}); publishing without records")
        finally:
            records_pool.shutdown(wait=True)

        if env_section is None and targets_section is None:
            raise SnapshotError("nothing was captured (no env and no targets)")
        phase("capture", phase_t0)

        # R3257: a rollover request can appear while the capture is running.
        # The branch push is the request's only durable carrier, so run it now
        # instead of relying on the relay's synchronous fallback.
        if skip_env_sync and not env_sync_ran and _rollover_requests_pending(cfg):
            warn(
                "a rollover request appeared during capture; "
                "running the env-sync branch push before publish"
            )
            deferred_t0 = time.monotonic()
            sync_ok = _run_env_sync(cfg)
            env_sync_ran = True
            if sync_ok:
                try:
                    branch_commit = _env_sync_commit(cfg)
                except Exception as exc:  # noqa: BLE001 - provenance only
                    warn(f"could not record the env-sync branch commit: {exc}")
                if env_source == "live-home":
                    env_source = "live-home-after-sync"
            print(
                f"snapshot timing: env-sync {'ok' if sync_ok else 'not durable'} "
                f"({time.monotonic() - deferred_t0:.1f}s)",
                flush=True,
            )

        # R3238: join the background push only now, after env/records/targets
        # have used its 20s window.  A failed push still leaves the fresh
        # release env usable, exactly like the sequential path.
        if sync_future is not None:
            finish_env_sync()
            if sync_ok and env_source == "live-home":
                env_source = "live-home-after-sync"
        elif skip_env_sync and not env_sync_ran:
            print("snapshot timing: env-sync skipped (0.0s)", flush=True)

        manifest = Manifest(
            generation=generation,
            created_at=_now(),
            env=env_section,
            env_db=env_db_section,
            targets=targets_section,
            records=records_section,
            run={
                "id": os.environ.get("GITHUB_RUN_ID", ""),
                "attempt": os.environ.get("GITHUB_RUN_ATTEMPT", ""),
                "commit": os.environ.get("GITHUB_SHA", ""),
                "ref": os.environ.get("GITHUB_REF_NAME", ""),
            },
            sources={
                "env": env_source,
                "env_packed_at": env_at,
                "env_db": env_db_source,
                "env_db_packed_at": env_db_at,
                "env_sync": "ok" if sync_ok else "unavailable",
                "env_sync_commit": branch_commit,
                "targets_fp": target_fp,
                "targets_mode": target_mode,
                "targets_carried_from": previous.generation if carried_targets else "",
            },
            notes={
                "split_size": cfg.split_size,
                "env_full_capture": cfg.env_full_capture,
            },
        )
        manifest_path = build.tmp / manifest_asset_name(generation)
        atomic_write_json(manifest_path, manifest.to_dict())
        log(
            f"manifest ready: env={env_source} targets={target_mode or 'none'} "
            f"records={'yes' if records_section else 'no'} "
            f"objects={len(build.all_parts())}"
        )

        # -------------------------------------------------------------- publish
        # Wait for the background uploads so publish() can verify their sizes
        # against one stable remote listing instead of racing each upload.
        preupload_t0 = time.monotonic()
        preuploaded = settle_uploads()
        if upload_futures:
            phase("upload-settle", preupload_t0)
        phase_t0 = time.monotonic()
        try:
            store.publish(
                manifest,
                manifest_path,
                build.assets_for(manifest),
                preuploaded=preuploaded,
            )
        except Exception as exc:  # noqa: BLE001
            # Never pretend a torn generation is usable: the manifest is last,
            # so readers keep using the previous complete generation.
            warn(f"publish failed ({exc}); the previous generation remains authoritative")
            if sync_ok:
                # The branch already holds the final state.  Failing the whole
                # step would skip relay/notify for a transient GitHub hiccup.
                return 0
            if skip_env_sync and not env_sync_ran and not args.skip_env_sync:
                # R3257: the branch push was skipped because no rollover
                # request was waiting.  If the release publish fails, the
                # branch is the only durable copy left, so pay for it now.
                warn(
                    "publish failed after skipping env-sync; "
                    "pushing the branch as the durability fallback"
                )
                if _run_env_sync(cfg):
                    return 0
            return 1

        phase("publish", phase_t0)
        keep = [manifest]
        for candidate in previous_manifests:
            if candidate.generation == manifest.generation:
                continue
            if len(keep) >= cfg.keep_generations:
                break
            keep.append(candidate)
        if not args.no_prune and not _detach_prune(cfg):
            phase_t0 = time.monotonic()
            try:
                store.prune(keep)
            except Exception as exc:  # noqa: BLE001 - pruning is best effort
                warn(f"prune failed: {exc}")
            phase("prune", phase_t0)

        log(
            f"published generation {generation}: "
            f"env={human_bytes(env_section.bytes) if env_section else '-'} "
            f"targets={human_bytes(targets_section.bytes) if targets_section else '-'} "
            f"records={human_bytes(records_section.bytes) if records_section else '-'}"
        )
        return 0
    finally:
        # R3238: a worker that never reached the join must not outlive the
        # process (or the branch marker it may still be writing).
        if sync_pool is not None:
            sync_pool.shutdown(wait=True, cancel_futures=True)
        # R3248: a failed capture must not leave the target worker reading the
        # staging tree that build.cleanup() is about to delete.
        if targets_pool is not None:
            targets_pool.shutdown(wait=True, cancel_futures=True)
        # R3258: the records worker waits on the targets future, so join it
        # after targets and before the upload pool it submits into.  A failed
        # env capture must not let it read build.tmp during cleanup().
        if records_pool is not None:
            records_pool.shutdown(wait=True, cancel_futures=True)
        # R3236: never delete the staging tree while a background upload is
        # still reading a part.  settle_uploads() has already drained the pool
        # on the success path, so this is only a real wait when capture failed.
        upload_pool.shutdown(wait=True, cancel_futures=True)
        build.cleanup()
        _non_opencode_timing(started)


def cmd_restore_env(cfg: Config, args) -> int:
    require_tools(["git", "rsync", "tar"], label="restore-env")
    if not which("gh"):
        warn("gh is unavailable; only the env-sync branch/bootstrap path can work")
    if not (cfg.home / ".config").is_dir():
        ensure_dir(cfg.home / ".config")
    ensure_dir(cfg.home / ".local/share")
    ensure_dir(cfg.home / ".opencode")
    source = restore_env(cfg)
    log(f"environment source: {source}")
    return 0


def cmd_restore_targets(cfg: Config, args) -> int:
    require_tools(["git", "tar"], label="restore-targets")
    restore_targets(cfg)
    return 0


def cmd_list(cfg: Config, args) -> int:
    store = ReleaseStore(cfg)
    manifests = store.valid_manifests(limit=max(1, args.limit))
    if not manifests:
        print("no v3 generations found", flush=True)
        return 0
    for manifest in manifests:
        sections = []
        for name in ("env", "env_db", "targets", "records"):
            section = getattr(manifest, name)
            if section is None:
                continue
            sections.append(
                f"{name}={section.state}:{human_bytes(section.bytes)}"
            )
        print(
            f"{manifest.generation}  created={manifest.created_at}  "
            f"env_at={manifest.env_packed_at()}  " + " ".join(sections),
            flush=True,
        )
    return 0


def cmd_verify(cfg: Config, args) -> int:
    store = ReleaseStore(cfg)
    manifests = store.valid_manifests(limit=1) if not args.generation else []
    if args.generation:
        name = manifest_asset_name(args.generation)
        manifest = store.fetch_manifest(name)
        manifests = [manifest]
    if not manifests:
        raise SnapshotError("no generation to verify")
    manifest = manifests[0]
    temp = Path(cfg.state_dir) / f"verify-{manifest.generation}"
    remove_tree(temp)
    ensure_dir(temp)
    try:
        for label, section in (
            ("env", manifest.env),
            ("env_db", manifest.env_db),
            ("targets", manifest.targets),
            ("records", manifest.records),
        ):
            if not section or not section.parts:
                continue
            store.download_section(section, temp / label)
            log(f"verified {label}: {len(section.parts)} object(s)")
        log(f"generation {manifest.generation} is complete")
    finally:
        remove_tree(temp)
    return 0


def cmd_prune(cfg: Config, args) -> int:
    store = ReleaseStore(cfg)
    keep = max(1, int(args.keep))
    manifests = store.valid_manifests(limit=keep)
    if not manifests:
        log("nothing to prune")
        return 0
    store.prune(manifests[:keep])
    return 0


# ------------------------------------------------------------------------ main
def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="snapshotctl", description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("save-workspace", help="index target worktrees")
    p.add_argument("--refresh-fp", action="store_true", help="only re-hash fingerprints")
    p.set_defaults(func=cmd_save_workspace)

    p = sub.add_parser("snapshot", help="capture and publish one generation")
    p.add_argument("--skip-env-sync", action="store_true", help="do not push the env-sync branch")
    p.add_argument("--no-prune", action="store_true", help="keep every old generation")
    p.set_defaults(func=cmd_snapshot)

    p = sub.add_parser("restore-env", help="restore $HOME")
    p.set_defaults(func=cmd_restore_env)

    p = sub.add_parser("restore-targets", help="restore records and workspace targets")
    p.set_defaults(func=cmd_restore_targets)

    p = sub.add_parser("list", help="list published generations")
    p.add_argument("--limit", type=int, default=10)
    p.set_defaults(func=cmd_list)

    p = sub.add_parser("verify", help="download and checksum a generation")
    p.add_argument("generation", nargs="?", default="")
    p.set_defaults(func=cmd_verify)

    p = sub.add_parser("prune", help="delete generations beyond retention")
    p.add_argument("--keep", type=int, default=2)
    p.set_defaults(func=cmd_prune)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    cfg = main_config()
    try:
        return int(args.func(cfg, args) or 0)
    except SnapshotError as exc:
        error(str(exc))
        return 1
    except KeyboardInterrupt:
        error("interrupted")
        return 130
    except Exception:  # noqa: BLE001 - show a real traceback, not a silent rc
        traceback.print_exc()
        error("unexpected snapshot failure (traceback above)")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
