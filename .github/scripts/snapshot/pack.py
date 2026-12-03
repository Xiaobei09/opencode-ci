"""Archive creation, checksum/splitting and extraction primitives."""

from __future__ import annotations

import contextlib
import errno
import os
import re
import shutil
import sqlite3
import subprocess
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any, BinaryIO, Callable, Sequence

from .manifest import Part, Section, object_name
from .util import (
    IntegrityError,
    SnapshotError,
    atomic_write_json,
    ensure_dir,
    human_bytes,
    log,
    read_json,
    remove_tree,
    run,
    sha256_file,
    warn,
    which,
)

# The runner image does not guarantee zstd, and local development machines often
# lack it.  Use zstd when present, otherwise pigz/gzip, otherwise a plain tar.
TAR_ZSTD_LEVEL = 3
# R3231: `tar --zstd` uses zstd's small default window, so identical files that
# are far apart in a multi-GB stream (worktrees, copied repos) are missed.  A
# 128 MiB window is still a plain zstd frame and took the 2026-12-02 release
# tars from 376.9 MB to 250.0 MB in ~3 s extra CPU.
TAR_ZSTD_LONG_WINDOW = 27


@dataclass(frozen=True)
class Codec:
    name: str
    tar_flag: str
    suffix: str
    tar_program: str = ""

    @property
    def is_tar(self) -> bool:
        return self.name.startswith("tar.")


def best_tar_codec() -> Codec:
    if which("zstd"):
        return Codec(
            "tar.zst",
            "",
            "zst",
            f"zstd -q -{TAR_ZSTD_LEVEL} -T0 --long={TAR_ZSTD_LONG_WINDOW}",
        )
    if which("pigz"):
        return Codec("tar.gz", "-I", "gz")
    if which("gzip"):
        return Codec("tar.gz", "-z", "gz")
    return Codec("tar", "", "tar")


def best_stream_codec() -> Codec:
    if which("zstd"):
        return Codec("zstd", "", "zst")
    if which("gzip"):
        return Codec("gzip", "", "gz")
    return Codec("raw", "", "raw")


def _tar_cmd(codec: Codec, extra: Sequence[str] = ()) -> list[str]:
    cmd = ["tar"]
    if codec.tar_program:
        cmd.extend(["-I", codec.tar_program])
    elif codec.name == "tar.zst":
        cmd.append("--zstd")
    elif codec.name == "tar.gz":
        if codec.tar_flag == "-I":
            cmd.extend(["-I", "pigz -1 -p4"])
        else:
            cmd.append("-z")
    cmd.extend(extra)
    return cmd


def tar_create(
    root: Path,
    entries: Sequence[str],
    out: Path,
    codec: Codec,
    *,
    excludes: Sequence[str] = (),
    timeout: float = 600,
    label: str = "tar",
) -> None:
    ensure_dir(out.parent)
    cmd = _tar_cmd(codec, ["-cf", str(out), "-C", str(root)])
    # R2959（D6）：live $HOME/records 在打包时仍在被写（心跳、锁、state）。
    # GNU tar 对 "file changed as we read it" 返回 rc=1；不能靠
    # --warning=no-file-changed 悄悄吞掉诊断（tar 仍 rc=1，run(check=True) 会抛），
    # 也不该用 --ignore-failed-read 掩盖真实读失败。保留 stderr，下面只白名单
    # 这一类诊断，其余 rc 一律 fail closed。
    # GNU tar accepts --exclude anywhere before the file operands.
    for pattern in excludes:
        cmd.append(f"--exclude={pattern}")
    cmd.extend(entries)
    log(f"{label}: packing {len(entries)} entr(y/ies) with {codec.name}")
    proc = run(cmd, timeout=timeout, label=label, check=False)
    if proc.returncode == 0:
        return
    err = (proc.stderr or b"").decode("utf-8", "replace").strip()
    lines = [line.strip() for line in err.splitlines() if line.strip()]
    changed = any("file changed as we read it" in line for line in lines)
    benign = changed and all(
        "file changed as we read it" in line
        or "Exiting with failure status due to previous errors" in line
        for line in lines
    )
    if proc.returncode == 1 and benign:
        warn(f"{label}: accepted {len(lines)} benign file-changed tar warning(s) (rc=1)")
        return
    raise SnapshotError(f"{label} failed rc={proc.returncode}: {err[-1200:]}")


def compress_file(
    src: Path,
    dst: Path,
    codec: Codec,
    *,
    level: int = 3,
    long_window: int = 0,
    timeout: float = 600,
) -> None:
    ensure_dir(dst.parent)
    if codec.name == "zstd":
        cmd = ["zstd", "-q", "-T0", f"-{level}"]
        if long_window:
            # R3230: the default level-3 window is a few MiB, so repeated chat
            # records that are far apart in a >1 GiB SQLite file are missed.
            # A long window is still a plain zstd frame: `zstd -d` reads it
            # without extra flags.
            cmd.append(f"--long={long_window}")
        cmd.extend(["-c", str(src)])
    elif codec.name == "gzip":
        cmd = ["gzip", "-n", "-6", "-c", str(src)]
    elif codec.name == "raw":
        shutil.copyfile(src, dst)
        return
    else:
        raise SnapshotError(f"unsupported compression codec {codec.name}")
    with open(dst, "wb") as fh:
        proc = subprocess.run(cmd, stdout=fh, stderr=subprocess.PIPE, timeout=timeout)
    if proc.returncode != 0:
        err = (proc.stderr or b"").decode("utf-8", "replace").strip()
        raise SnapshotError(f"{codec.name} compression failed: {err[-800:]}")


def decompress_file(src: Path, dst: Path, codec: Codec, *, timeout: float = 600) -> None:
    ensure_dir(dst.parent)
    if codec.name == "zstd":
        cmd = ["zstd", "-dq", "-c", str(src)]
    elif codec.name == "gzip":
        cmd = ["gzip", "-dc", str(src)]
    elif codec.name == "raw":
        shutil.copyfile(src, dst)
        return
    else:
        raise SnapshotError(f"unsupported compression codec {codec.name}")
    with open(dst, "wb") as fh:
        proc = subprocess.run(cmd, stdout=fh, stderr=subprocess.PIPE, timeout=timeout)
    if proc.returncode != 0:
        err = (proc.stderr or b"").decode("utf-8", "replace").strip()
        raise SnapshotError(f"{codec.name} decompression failed: {err[-800:]}")


def decompress_append(src: Path, out: BinaryIO, *, timeout: float = 600) -> None:
    """Decompress one zstd stream onto the end of an already-open file."""
    proc = subprocess.run(
        ["zstd", "-dq", "-c", str(src)],
        stdout=out,
        stderr=subprocess.PIPE,
        timeout=timeout,
    )
    if proc.returncode != 0:
        err = (proc.stderr or b"").decode("utf-8", "replace").strip()
        raise SnapshotError(f"zstd decompression failed for {src.name}: {err[-800:]}")


def read_head(path: Path, size: int = 8) -> bytes:
    with open(path, "rb") as fh:
        return fh.read(size)


def detect_codec_from_file(path: Path) -> Codec:
    head = read_head(path, 6)
    if head.startswith(b"\x28\xb5\x2f\xfd"):
        return Codec("zstd", "", "zst")
    if head.startswith(b"\x1f\x8b"):
        return Codec("gzip", "", "gz")
    if head.startswith(b"\xfd7zXZ\x00"):
        return Codec("xz", "", "xz")
    if head.startswith(b"BZh"):
        return Codec("bzip2", "", "bz2")
    return Codec("raw", "", "raw")


def split_and_hash(
    src: Path,
    *,
    generation: str,
    section: str,
    suffix: str,
    split_size: int,
    assets_dir: Path,
) -> list[Part]:
    """Split a finished archive into generation-scoped assets and hash them."""
    ensure_dir(assets_dir)
    size = src.stat().st_size
    if size == 0:
        raise SnapshotError(f"{section}: refusing to publish an empty archive")
    if size <= split_size:
        target = assets_dir / object_name(generation, section, 0, suffix)
        os.replace(src, target)
        name, part_size = target.name, target.stat().st_size
        log(f"{section}: one object {name} ({human_bytes(part_size)})")
        return [Part(name=name, bytes=part_size, sha256=sha256_file(target))]

    tmp_dir = assets_dir / f".split-{section}-{os.getpid()}"
    shutil.rmtree(tmp_dir, ignore_errors=True)
    ensure_dir(tmp_dir)
    run(
        [
            "split",
            "-b",
            str(split_size),
            "-d",
            "-a",
            "3",
            "--additional-suffix=.part",
            str(src),
            str(tmp_dir / "vol."),
        ],
        timeout=300,
        label=f"split {section}",
    )
    pieces = sorted(tmp_dir.glob("vol.*.part"))
    if not pieces:
        raise SnapshotError(f"{section}: split produced no parts")
    parts: list[Part] = []
    for index, piece in enumerate(pieces):
        target = assets_dir / object_name(generation, section, index, suffix)
        if target.exists():
            target.unlink()
        os.replace(piece, target)
        parts.append(Part(name=target.name, bytes=target.stat().st_size, sha256=""))
    shutil.rmtree(tmp_dir, ignore_errors=True)
    with ThreadPoolExecutor(max_workers=min(8, len(parts))) as pool:
        digests = list(pool.map(lambda p: sha256_file(assets_dir / p.name), parts))
    for part, digest in zip(parts, digests):
        part.sha256 = digest
    log(
        f"{section}: {len(parts)} object(s), {human_bytes(sum(p.bytes for p in parts))} "
        f"(parts <= {human_bytes(split_size)})"
    )
    os.unlink(src)
    return parts


def section_from_parts(
    label: str,
    fmt: str,
    parts: list[Part],
    *,
    packed_at: str,
    extra: dict | None = None,
) -> Section:
    return Section(
        label=label,
        state="packed",
        format=fmt,
        parts=parts,
        packed_at=packed_at,
        extra=extra or {},
    )


def sqlite_backup(src: Path, dst: Path) -> None:
    ensure_dir(dst.parent)
    if dst.exists():
        dst.unlink()
    tmp = dst.with_name(dst.name + ".tmp")
    if tmp.exists():
        tmp.unlink()
    try:
        source = sqlite3.connect(f"file:{src}?mode=ro", uri=True, timeout=30)
        target = sqlite3.connect(str(tmp), timeout=30)
        try:
            source.backup(target)
        finally:
            target.close()
            source.close()
        os.chmod(tmp, 0o600)
        os.replace(tmp, dst)
    except Exception:
        try:
            tmp.unlink()
        except FileNotFoundError:
            pass
        raise


def sqlite_quick_check(path: Path) -> tuple[bool, str]:
    if not path.is_file() or path.stat().st_size == 0:
        return False, "database is missing or empty"
    try:
        conn = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
        try:
            row = conn.execute("PRAGMA quick_check").fetchone()
            message = str(row[0]) if row else "no result"
        finally:
            conn.close()
    except Exception as exc:  # noqa: BLE001 - corrupt DB raises many types
        return False, f"{type(exc).__name__}: {exc}"
    return message == "ok", message


def _sqlite_sidecars(dest: Path) -> tuple[Path, Path, Path]:
    return (
        Path(str(dest) + "-wal"),
        Path(str(dest) + "-shm"),
        Path(str(dest) + "-journal"),
    )


def _remove_sqlite_family(path: Path) -> None:
    """Remove a SQLite main file plus any ``-wal``/``-shm``/``-journal`` sidecars.

    ``sqlite_quick_check`` opens copies read-only; on a WAL-mode database that
    creates sidecars next to the *verified incoming* file.  Renaming only the
    main file into place leaves the sidecars behind, so every install used to
    strand one ``.opencode.db.incoming-*-{wal,shm}`` pair (unbounded growth).

    A rollback journal is moved aside with the other sidecars too: replaying a
    hot journal left over from the old database against the newly installed one
    would corrupt it.
    """
    remove_tree(path)
    for sidecar in _sqlite_sidecars(path):
        remove_tree(sidecar)


def _install_journal(dest: Path) -> Path:
    return dest.parent / f".{dest.name}.install.json"


def recover_sqlite_install(dest: Path) -> None:
    """Finish or roll back an install interrupted by SIGKILL/power loss.

    A SQLite replacement is not a single rename: the old sidecars
    (``-wal``/``-shm``/``-journal``) must be moved aside or they would be
    replayed against the *new* database.  The journal records enough state to
    put the old generation back when the process died before the main file was
    replaced.  It is intentionally small and written with ``atomic_write`` so
    it can never be half-parsed.
    """
    journal = _install_journal(dest)
    data = read_json(journal)
    if not isinstance(data, dict):
        # A corrupt journal cannot prove which generation is live.  Leave the
        # files alone (fail closed); the next successful install recreates it.
        return
    parent = dest.parent
    incoming = Path(str(data.get("incoming") or ""))
    main_backup = Path(str(data.get("main_backup") or ""))
    sidecars = [
        (Path(str(item.get("original"))), Path(str(item.get("backup"))))
        for item in data.get("sidecars") or []
        if isinstance(item, dict) and item.get("original") and item.get("backup")
    ]
    # The journal is small but it drives delete/rename operations.  Validate
    # every path before touching the filesystem so a truncated or tampered
    # journal can never make recovery delete an unrelated tree.
    incoming_ok = (
        incoming.parent == parent and incoming.name.startswith(f".{dest.name}.incoming-")
    )
    backup_ok = not str(data.get("main_backup") or "") or (
        main_backup.parent == parent
        and main_backup.name.startswith(f"{dest.name}.snapshot-backup-")
    )
    expected_sidecars = set(_sqlite_sidecars(dest))
    sidecars_ok = all(
        original in expected_sidecars
        and backup.parent == parent
        and backup.name.startswith(original.name + ".snapshot-backup-")
        for original, backup in sidecars
    )
    if not (incoming_ok and backup_ok and sidecars_ok):
        warn(f"ignoring invalid SQLite install journal at {journal}; leaving files untouched")
        return
    installed = bool(data.get("installed"))
    expected = str(data.get("incoming_sha256") or "")
    try:
        if not installed:
            # A crash can happen between rename(2) and the journal update.  The
            # checksum of the verified incoming file removes that ambiguity:
            # if the live file already matches it, the new DB is in place and
            # the old sidecars must *not* be restored.
            live_is_new = False
            if dest.is_file() and expected:
                try:
                    live_is_new = sha256_file(dest) == expected
                except OSError:
                    live_is_new = False
            if not live_is_new:
                if main_backup.is_file() and not dest.is_file():
                    os.replace(main_backup, dest)
                for original, backup in sidecars:
                    if backup.exists() and not original.exists():
                        os.replace(backup, original)
        # Either phase is safe to clean up now: a committed new DB needs no
        # sidecars, and a rolled-back old DB has them restored above.
        _remove_sqlite_family(incoming)
        if str(data.get("main_backup") or ""):
            remove_tree(main_backup)
        for _, backup in sidecars:
            remove_tree(backup)
        remove_tree(journal)
    except OSError as exc:
        warn(f"could not recover interrupted SQLite install at {dest}: {exc}")


_SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def install_sqlite_file(
    src: Path,
    dest: Path,
    *,
    verify: bool = True,
    move: bool = False,
    known_sha256: str = "",
) -> None:
    """Replace ``dest`` with ``src`` atomically and sidecar-safely.

    rsync cannot be trusted for this file: when a freshly built payload DB and
    the live DB have the same size and mtime second, rsync's quick check skips
    it and the old session store survives silently.  This helper copies to a
    verified sibling, moves the old ``-wal``/``-shm``/``-journal`` aside, and only
    then calls rename(2).  A journal makes an interrupted install recoverable.

    R3220: restore already verified the staged database (size, manifest
    ``db_sha256`` and ``quick_check``).  Copying the 1.2GB file and hashing it
    again on the target filesystem doubled that work every round.  Callers that
    own a disposable, already-verified source can pass ``move=True`` plus its
    ``known_sha256``: the source inode is renamed into the incoming slot after
    the journal is durable (same filesystem), and no second hash/quick_check is
    performed.  Cross-device falls back to a copy and re-verifies the hash.
    """
    ensure_dir(dest.parent)
    recover_sqlite_install(dest)
    token = f"{os.getpid()}-{time.time_ns()}"
    incoming = dest.parent / f".{dest.name}.incoming-{token}"
    main_backup = dest.parent / f"{dest.name}.snapshot-backup-{token}"
    sidecar_moves: list[tuple[Path, Path]] = []
    journal = _install_journal(dest)
    installed = False
    incoming_sha = ""
    known_sha = known_sha256.strip().lower()
    move_verified = bool(move and _SHA256_RE.fullmatch(known_sha))
    try:
        if move_verified:
            # Defer the rename until the journal exists: recovery can then
            # always tell whether the incoming generation was committed.
            incoming_sha = known_sha
        else:
            shutil.copyfile(src, incoming)
            os.chmod(incoming, 0o600)
            if verify:
                ok, message = sqlite_quick_check(incoming)
                if not ok:
                    raise SnapshotError(f"database failed quick_check before install: {message}")
            incoming_sha = sha256_file(incoming)
        if dest.exists():
            try:
                os.link(dest, main_backup)
            except OSError:
                # Cross-device or filesystem without hardlinks: a copy is still
                # cheaper than losing the old database.
                shutil.copy2(dest, main_backup)
        for original in _sqlite_sidecars(dest):
            if not original.exists():
                continue
            backup = original.with_name(original.name + f".snapshot-backup-{token}")
            remove_tree(backup)
            sidecar_moves.append((original, backup))
        # The journal is written *before* any sidecar is moved.  If the process
        # dies at any point after this, recovery can either restore the old generation
        # or, when the live DB already matches incoming_sha256, finish the new
        # generation.  There is deliberately no second journal write: a crash
        # between rename(2) and cleanup is resolved by the checksum.
        atomic_write_json(
            journal,
            {
                "version": 1,
                "dest": str(dest),
                "incoming": str(incoming),
                "incoming_sha256": incoming_sha,
                "main_backup": str(main_backup) if main_backup.exists() else "",
                "sidecars": [
                    {"original": str(original), "backup": str(backup)}
                    for original, backup in sidecar_moves
                ],
                "installed": False,
            },
            mode=0o600,
        )
        if move_verified:
            try:
                os.replace(src, incoming)
            except OSError as exc:
                if exc.errno != errno.EXDEV:
                    raise
                shutil.copyfile(src, incoming)
                os.chmod(incoming, 0o600)
                if verify:
                    ok, message = sqlite_quick_check(incoming)
                    if not ok:
                        raise SnapshotError(
                            f"database failed quick_check before install: {message}"
                        )
                if sha256_file(incoming) != incoming_sha:
                    raise IntegrityError(
                        "staged database changed while installing (sha256 mismatch)"
                    )
        for original, backup in sidecar_moves:
            os.replace(original, backup)
        os.replace(incoming, dest)
        installed = True
    except BaseException:
        if not installed:
            # A KeyboardInterrupt can arrive after rename(2) but before the
            # `installed = True` assignment.  Compare the live hash before
            # restoring the old WAL/SHM: replaying them against the new
            # database would corrupt it.
            committed = False
            if incoming_sha and dest.is_file():
                try:
                    committed = sha256_file(dest) == incoming_sha
                except OSError:
                    committed = False
            if committed:
                installed = True
            else:
                # The old main file is still at dest (rename is atomic), but its
                # sidecars were moved aside.  Put the whole old generation back.
                for original, backup in reversed(sidecar_moves):
                    if backup.exists() and not original.exists():
                        with contextlib.suppress(OSError):
                            os.replace(backup, original)
                # No rename happened, so the hardlink/copy backup is redundant.
                # (A crash leaves the journal in place for recover_sqlite_install.)
                if main_backup.exists():
                    remove_tree(main_backup)
        raise
    finally:
        if installed:
            remove_tree(main_backup)
            for _, backup in sidecar_moves:
                remove_tree(backup)
            remove_tree(journal)
        # Also drop the WAL/SHM that a read-only quick_check of a WAL-mode
        # incoming copy leaves behind; only the main file was renamed.
        _remove_sqlite_family(incoming)


_CHUNK_RE = re.compile(r"^opencode\.db\.(\d+)\.part$")
_ZCHUNK_RE = re.compile(r"^opencode\.db\.(\d+)\.part\.zst$")


def _numbered_db_chunks(db: Path, *, compressed: bool) -> list[Path]:
    """Return env-sync DB chunks in index order.

    Capability marker for opencode/config/scripts/env-sync.sh:
    env-sync-chunks-multidigit

    R3206: the writer pads the index to five digits so a 1.1GB DB can use
    ~1MiB chunks (1101 files) without hitting the old two-digit ceiling.  The
    legacy two-digit/32MiB representation must keep restoring, so the index is
    parsed numerically instead of assuming a fixed-width glob.  A gap means a
    torn representation; fail closed rather than silently truncating the DB.
    """
    pattern = _ZCHUNK_RE if compressed else _CHUNK_RE
    found: list[tuple[int, Path]] = []
    seen: set[int] = set()
    for path in db.parent.iterdir():
        match = pattern.match(path.name)
        if not match or not path.is_file():
            continue
        index = int(match.group(1))
        if index in seen:
            raise SnapshotError(
                f"duplicate env-sync db chunk index {index}: {path.name}"
            )
        seen.add(index)
        found.append((index, path))
    found.sort(key=lambda item: item[0])
    for expected, (index, path) in enumerate(found):
        if index != expected:
            raise SnapshotError(
                "env-sync db chunk sequence has a gap: "
                f"expected {expected}, found {index} ({path.name})"
            )
    return [path for _, path in found]


def reconstruct_db(
    payload_root: Path,
    *,
    fmt: str,
    expected_bytes: int = 0,
    expected_sha: str = "",
    dest: Path,
) -> None:
    """Materialize the env-sync DB representation into a single SQLite file."""
    db = payload_root / ".local/share/opencode/opencode.db"
    zst = db.with_name(db.name + ".zst")
    gz = db.with_name(db.name + ".gz")
    ensure_dir(dest.parent)
    tmp = dest.with_name(dest.name + ".tmp")
    try:
        if fmt == "zstd":
            if not zst.is_file():
                raise SnapshotError("env-sync db_format=zstd but opencode.db.zst is missing")
            decompress_file(zst, tmp, Codec("zstd", "", "zst"))
        elif fmt == "gzip":
            if not gz.is_file():
                raise SnapshotError("env-sync db_format=gzip but opencode.db.gz is missing")
            decompress_file(gz, tmp, Codec("gzip", "", "gz"))
        elif fmt == "chunks-zstd":
            # R3202: 32MiB raw chunks re-upload ~450MB per tick on a 1.1GB DB
            # because every touched chunk is a whole new blob. Per-chunk zstd
            # keeps git's file-level delta boundary while cutting the same
            # changed set to ~98MB; concatenating the frames reproduces the
            # exact database bytes.
            zchunks = _numbered_db_chunks(db, compressed=True)
            if not zchunks:
                raise SnapshotError(
                    "env-sync db_format=chunks-zstd but no compressed chunks exist"
                )
            with open(tmp, "wb") as out:
                for chunk in zchunks:
                    decompress_append(chunk, out)
        elif fmt == "chunks":
            chunks = _numbered_db_chunks(db, compressed=False)
            if not chunks:
                raise SnapshotError("env-sync db_format=chunks but no chunks exist")
            with open(tmp, "wb") as out:
                for chunk in chunks:
                    with open(chunk, "rb") as fh:
                        shutil.copyfileobj(fh, out, 8 << 20)
        else:
            if not db.is_file():
                raise SnapshotError("env-sync db_format=raw but opencode.db is missing")
            shutil.copyfile(db, tmp)
        if expected_bytes > 0 and tmp.stat().st_size != expected_bytes:
            raise IntegrityError(
                f"env-sync db size mismatch ({tmp.stat().st_size} != {expected_bytes})"
            )
        if expected_sha:
            got = sha256_file(tmp)
            if got != expected_sha:
                raise IntegrityError(
                    f"env-sync db sha256 mismatch ({got[:12]} != {expected_sha[:12]})"
                )
        ok, message = sqlite_quick_check(tmp)
        if not ok:
            raise IntegrityError(f"env-sync db quick_check failed: {message}")
        os.replace(tmp, dest)
        _remove_sqlite_family(tmp)
    except BaseException:
        _remove_sqlite_family(tmp)
        raise


def extract_tar(
    parts: Sequence[Path],
    dest: Path,
    fmt: str,
    *,
    timeout: float = 900,
    label: str = "extract",
    part_ready: Callable[[Path], None] | None = None,
) -> None:
    """Stream verified archive parts into tar without concatenating them on disk.

    stdin is fed by a helper thread while the main thread waits with a hard
    deadline.  stderr goes to a temporary file: a pipe would deadlock as soon as
    tar emits more diagnostics than the pipe buffer (corrupt archive, thousands
    of permission errors), which used to hang the whole restore.

    ``part_ready`` is called in the feeder thread before each part is opened.
    Restore uses it to wait for the next downloaded page and to verify its
    digest, so extraction overlaps the still-running download while every byte
    that reaches tar has already been checked against the manifest.
    """
    ensure_dir(dest)
    if fmt not in ("tar", "tar.gz", "tar.zst", "tar.xz", "tar.bz2"):
        raise SnapshotError(f"unsupported archive format {fmt}")
    cmd = ["tar"]
    if fmt == "tar.zst":
        cmd.append("--zstd")
    elif fmt == "tar.gz":
        cmd.append("-z")
    elif fmt == "tar.xz":
        cmd.append("-J")
    elif fmt == "tar.bz2":
        cmd.append("-j")
    cmd.extend(["-xf", "-", "-C", str(dest)])
    with tempfile.TemporaryFile() as errfh:
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stderr=errfh)
        rc = _feed_and_wait(
            proc, parts, errfh, timeout=timeout, label=label, part_ready=part_ready
        )
        errfh.seek(0)
        stderr = errfh.read()
    if rc != 0:
        err = stderr.decode("utf-8", "replace").strip()
        raise SnapshotError(f"{label} failed rc={rc}: {err[-1200:]}")


def _feed_and_wait(
    proc: subprocess.Popen,
    parts: Sequence[Path],
    errfh: Any,
    *,
    timeout: float,
    label: str,
    part_ready: Callable[[Path], None] | None = None,
) -> int:
    """Feed archive parts to ``proc.stdin`` without pipe deadlocks or hangs."""
    import threading

    feed_error: list[BaseException] = []

    def feed() -> None:
        try:
            assert proc.stdin is not None
            for part in parts:
                if part_ready is not None:
                    # Raises when the page never arrives, fails verification,
                    # or the fetch process died.  Closing stdin below makes tar
                    # exit promptly; the exception is re-raised after the wait.
                    part_ready(part)
                with open(part, "rb") as fh:
                    shutil.copyfileobj(fh, proc.stdin, 8 << 20)
        except (BrokenPipeError, OSError) as exc:
            # tar exited early (corrupt input) and closed the pipe; its rc and
            # stderr are the useful diagnostic, not this secondary error.
            feed_error.append(exc)
        except BaseException as exc:  # noqa: BLE001 - re-raised below
            feed_error.append(exc)
        finally:
            try:
                proc.stdin.close()  # type: ignore[union-attr]
            except OSError:
                pass

    writer = threading.Thread(target=feed, daemon=True)
    writer.start()
    try:
        rc = proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            pass
        writer.join(timeout=5)
        raise SnapshotError(f"{label} timed out after {timeout:.0f}s")
    writer.join(timeout=30)
    if writer.is_alive():
        # Should be impossible after the child exits, but never leave a thread
        # blocked on a pipe while the caller proceeds.
        proc.kill()
        raise SnapshotError(f"{label}: input feeder did not finish after tar exited")
    if feed_error and not isinstance(feed_error[0], (BrokenPipeError, OSError)):
        # part_ready's own diagnosis (missing page, digest mismatch, dead
        # fetch) is more actionable than the tar rc it caused.  A broken pipe
        # is still secondary: keep tar's stderr-based error in that case.
        raise feed_error[0]
    return rc


def tar_list(parts: Sequence[Path], fmt: str, *, timeout: float = 300) -> list[str]:
    cmd = ["tar"]
    if fmt == "tar.zst":
        cmd.append("--zstd")
    elif fmt == "tar.gz":
        cmd.append("-z")
    elif fmt == "tar.xz":
        cmd.append("-J")
    elif fmt == "tar.bz2":
        cmd.append("-j")
    cmd.extend(["-tf", "-"])
    with tempfile.TemporaryFile() as outfh, tempfile.TemporaryFile() as errfh:
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=outfh, stderr=errfh)
        rc = _feed_and_wait(proc, parts, errfh, timeout=timeout, label="tar list")
        outfh.seek(0)
        out = outfh.read().decode("utf-8", "replace")
        errfh.seek(0)
        err = errfh.read()
    if rc != 0:
        raise SnapshotError(f"tar list failed rc={rc}: {err.decode('utf-8', 'replace')[-800:]}")
    return [line for line in out.splitlines() if line]


def now_iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


SQLITE_REL = Path(".local/share/opencode/opencode.db")


def rsync_apply(
    src: Path,
    dest: Path,
    *,
    excludes: Sequence[str] = (),
    timeout: float = 600,
    install_db: bool = True,
    link_dest: Path | None = None,
) -> None:
    """Apply a home tree, with SQLite handled outside rsync.

    rsync's quick check can skip a same-size/same-second database, and copying
    an uncheckpointed ``-wal`` onto a new main file is worse than skipping it.
    The DB (and every representation/sidecar around it) is therefore always
    excluded from the tree copy and installed through
    :func:`install_sqlite_file` after all other files are in place.

    R3245: when the caller already has the exact tree on the destination
    filesystem (the staged env), pass it as ``link_dest``.  rsync then
    hardlinks unchanged files instead of copying them, turning the apply into
    a metadata walk; deleting the stage afterwards cannot remove the data
    because the destination holds another link to each inode.  rsync falls
    back to a copy when the two paths are on different filesystems.
    """
    ensure_dir(dest)
    cmd = [
        "rsync",
        "-a",
        "--delay-updates",
        "--no-inc-recursive",
    ]
    if link_dest is not None:
        cmd.append(f"--link-dest={link_dest}")
    protected = [
        "/.local/share/opencode/opencode.db",
        "/.local/share/opencode/opencode.db-wal",
        "/.local/share/opencode/opencode.db-shm",
        "/.local/share/opencode/opencode.db-journal",
        "/.local/share/opencode/opencode.db.zst",
        "/.local/share/opencode/opencode.db.gz",
        "/.local/share/opencode/opencode.db.[0-9][0-9].part",
        "/.local/share/opencode/opencode.db.[0-9][0-9].part.zst",
        "/.local/share/opencode/opencode.db.*.part",
        "/.local/share/opencode/opencode.db.*.part.zst",
    ]
    for pattern in [*excludes, *protected]:
        cmd.append(f"--exclude={pattern}")
    cmd.extend([str(src) + "/", str(dest) + "/"])
    run(cmd, timeout=timeout, label="apply snapshot")
    db_src = src / SQLITE_REL
    if install_db and db_src.is_file():
        install_sqlite_file(db_src, dest / SQLITE_REL)
