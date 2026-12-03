"""Small, dependency-free helpers shared by the snapshot tool."""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from typing import Iterator, Sequence


class SnapshotError(RuntimeError):
    """A user-facing snapshot failure (never a bare traceback)."""


class IntegrityError(SnapshotError):
    """A downloaded/restored object failed size, checksum or SQLite validation.

    Restore treats this differently from a transient network failure: falling
    back to the git baseline would hide tampering/corruption, so the run fails
    closed instead of silently booting without the verified state.
    """


def log(message: str) -> None:
    print(f"[snapshot] {message}", flush=True)


def warn(message: str) -> None:
    print(f"::warning::[snapshot] {message}", flush=True)


def error(message: str) -> None:
    print(f"::error::[snapshot] {message}", flush=True)


def die(message: str, code: int = 1) -> "NoReturn":  # noqa: F821
    error(message)
    raise SnapshotError(message) from None


def which(name: str) -> str | None:
    return shutil.which(name)


def require_tools(names: Sequence[str], *, label: str = "snapshot") -> None:
    """Fail before doing work when an external dependency is absent.

    Without this a missing `rsync` or `split` only surfaces halfway through a
    restore (after a multi-hundred-MB download), which is exactly the kind of
    late, hard-to-diagnose failure this rewrite tries to eliminate.
    """
    missing = [name for name in names if not which(name)]
    if missing:
        raise SnapshotError(
            f"{label} requires missing tool(s): {', '.join(missing)}; "
            "install them or fix PATH"
        )


def run(
    cmd: Sequence[str | os.PathLike[str]],
    *,
    cwd: str | os.PathLike[str] | None = None,
    env: dict[str, str] | None = None,
    timeout: float | None = None,
    check: bool = True,
    capture: bool = True,
    input_bytes: bytes | None = None,
    label: str | None = None,
) -> subprocess.CompletedProcess[bytes]:
    """Run a command with a hard timeout and useful failure text."""
    argv = [str(x) for x in cmd]
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    started = time.monotonic()
    try:
        proc = subprocess.Popen(
            argv,
            cwd=str(cwd) if cwd is not None else None,
            env=merged_env,
            stdin=subprocess.PIPE if input_bytes is not None else None,
            stdout=subprocess.PIPE if capture else None,
            stderr=subprocess.PIPE if capture else None,
            start_new_session=True,
        )
    except FileNotFoundError as exc:
        raise SnapshotError(f"command not found: {argv[0]}") from exc
    try:
        stdout, stderr = proc.communicate(input=input_bytes, timeout=timeout)
    except subprocess.TimeoutExpired:
        # Kill the whole process group: `git clone`/`gh` spawn helpers that
        # inherit the pipes, and killing only the parent would leave
        # communicate() blocked on those descriptors.
        with contextlib.suppress(OSError):
            os.killpg(proc.pid, signal.SIGKILL)
        with contextlib.suppress(OSError):
            proc.kill()
        try:
            proc.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            pass
        shown = label or " ".join(argv[:4])
        raise SnapshotError(f"{shown} timed out after {timeout:.0f}s") from None
    elapsed = time.monotonic() - started
    completed = subprocess.CompletedProcess(argv, proc.returncode, stdout, stderr)
    if check and completed.returncode != 0:
        out = (completed.stdout or b"").decode("utf-8", "replace").strip()
        err = (completed.stderr or b"").decode("utf-8", "replace").strip()
        detail = err or out
        if len(detail) > 1200:
            detail = detail[-1200:]
        shown = label or " ".join(argv[:4])
        raise SnapshotError(
            f"{shown} failed rc={completed.returncode} after {elapsed:.1f}s"
            + (f": {detail}" if detail else "")
        )
    return completed


def run_text(*args, **kwargs) -> str:
    proc = run(*args, **kwargs)
    return (proc.stdout or b"").decode("utf-8", "replace").strip()


def gh(*args: str, timeout: float | None = 120, check: bool = True) -> str:
    return run_text(["gh", *args], timeout=timeout, check=check)


def gh_json(*args: str, timeout: float | None = 120, check: bool = True):
    raw = gh(*args, timeout=timeout, check=check)
    if not raw:
        return None
    try:
        return json.loads(raw)
    except json.JSONDecodeError as exc:
        raise SnapshotError(f"gh returned invalid JSON: {raw[:300]}") from exc


def sha256_file(path: str | os.PathLike[str], chunk: int = 8 << 20) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        while True:
            block = fh.read(chunk)
            if not block:
                break
            h.update(block)
    return h.hexdigest()


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def file_size(path: str | os.PathLike[str]) -> int:
    return os.path.getsize(path)


def human_bytes(value: int) -> str:
    size = float(value)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if size < 1024 or unit == "TiB":
            return f"{size:.1f}{unit}" if unit != "B" else f"{int(size)}B"
        size /= 1024
    return f"{value}B"


_SIZE_RE = re.compile(r"^\s*(\d+(?:\.\d+)?)\s*([kmgt]?)i?b?\s*$", re.I)


def parse_size(value: str | int) -> int:
    if isinstance(value, int):
        return value
    match = _SIZE_RE.match(value)
    if not match:
        raise SnapshotError(f"invalid size: {value!r}")
    number = float(match.group(1))
    suffix = match.group(2).lower()
    scale = {"": 1, "k": 1024, "m": 1024**2, "g": 1024**3, "t": 1024**4}[suffix]
    # GitHub's UI uses 1000-based sizes for the 2GiB asset limit, but split
    # sizes are opaque here; use binary units and keep a safety margin.
    return int(number * scale)


def ensure_dir(path: str | os.PathLike[str]) -> Path:
    p = Path(path)
    p.mkdir(parents=True, exist_ok=True)
    return p


def _check_removable(path: str | os.PathLike[str]) -> Path:
    p = Path(path)
    # Never let a missing/garbled path variable turn into `rm -rf .`, `..` or
    # `/`.  Snapshot paths are always explicit children of a configured root.
    if p.name in ("", ".", "..") or any(part == ".." for part in p.parts) or p.anchor == str(p):
        raise SnapshotError(f"refusing to remove unsafe path {path!r}")
    return p


def remove_tree(path: str | os.PathLike[str]) -> None:
    p = _check_removable(path)
    if p.is_symlink() or p.is_file():
        with contextlib.suppress(FileNotFoundError):
            p.unlink()
    elif p.exists():
        shutil.rmtree(p, ignore_errors=True)


def defer_remove_tree(path: str | os.PathLike[str]) -> None:
    """R3242: move a finished stage aside and delete it outside this process.

    Removing the ~1.5GB staged home synchronously took ~2.9s on the release
    restore critical path, immediately before bootstrap steps that only need
    $HOME.  Renaming to a sibling is O(1) on the same filesystem; a detached
    ``rm`` then frees the space while the bridge/token checks run.  If the
    rename fails we fall back to the historical synchronous delete.
    """
    p = _check_removable(path)
    if not p.exists() and not p.is_symlink():
        return
    trash = p.with_name(f".{p.name}.trash-{os.getpid()}-{time.time_ns()}")
    try:
        os.replace(p, trash)
    except OSError:
        remove_tree(p)
        return
    try:
        proc = subprocess.Popen(
            ["rm", "-rf", "--", str(trash)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            close_fds=True,
        )
    except OSError:
        # No rm: leave the trash for the runner's /tmp cleanup.  Blocking the
        # restore on a best-effort cleanup would defeat the optimization.
        return
    # Hold the Popen until rm exits so Python does not warn about a running
    # child; the thread is daemonised and never delays interpreter shutdown.
    threading.Thread(target=proc.wait, name="snapshot-trash-reaper", daemon=True).start()


def atomic_write(path: str | os.PathLike[str], data: bytes, mode: int = 0o644) -> None:
    p = Path(path)
    ensure_dir(p.parent)
    fd, tmp = tempfile.mkstemp(prefix=f".{p.name}.", dir=str(p.parent))
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, p)
    except BaseException:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(tmp)
        raise


def atomic_write_json(path: str | os.PathLike[str], value, mode: int = 0o644) -> None:
    data = (json.dumps(value, ensure_ascii=False, indent=2, sort_keys=False) + "\n").encode()
    atomic_write(path, data, mode=mode)


def read_json(path: str | os.PathLike[str], default=None):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return json.load(fh)
    except FileNotFoundError:
        return default
    except (OSError, json.JSONDecodeError):
        return default


def safe_name(value: str) -> bool:
    return bool(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,180}", value)) and ".." not in value


def assert_safe_relpath(value: str) -> None:
    if not value or value.startswith("/") or "\x00" in value:
        raise SnapshotError(f"unsafe path in snapshot: {value!r}")
    parts = Path(value).parts
    if any(part in ("..", "") for part in parts):
        raise SnapshotError(f"unsafe path in snapshot: {value!r}")


def free_bytes(path: str | os.PathLike[str]) -> int:
    st = os.statvfs(path)
    return st.f_bavail * st.f_frsize


def require_space(path: str | os.PathLike[str], needed: int, label: str = "snapshot") -> None:
    have = free_bytes(path)
    if have < needed:
        raise SnapshotError(
            f"{label} needs about {human_bytes(needed)} free under {path}, only {human_bytes(have)} available"
        )


def iter_files(root: str | os.PathLike[str]) -> Iterator[Path]:
    base = Path(root)
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames.sort()
        filenames.sort()
        for name in filenames:
            yield Path(dirpath) / name


def env_flag(name: str, default: bool = False) -> bool:
    raw = os.environ.get(name, "")
    if not raw:
        return default
    return raw.strip().lower() in ("1", "true", "yes", "on")


def timeout_value(name: str, default: float) -> float:
    raw = os.environ.get(name, "")
    try:
        value = float(raw)
    except (TypeError, ValueError):
        return default
    return value if value > 0 else default


def git(repo: str | os.PathLike[str], *args: str, timeout: float = 60, check: bool = False) -> subprocess.CompletedProcess[bytes]:
    return run(["git", "-C", str(repo), *args], timeout=timeout, check=check)


def fetch_blobless(
    repo: str | os.PathLike[str], *args: str, timeout: float = 60
) -> subprocess.CompletedProcess[bytes]:
    """Fetch commits and trees without blobs, falling back to a full fetch.

    R3247：slim 目标包已经带了完整工作树，恢复时重建 `.git` 只需要 commit
    和 tree 对象来写 HEAD/index，不需要再下载历史 blob。实测
    proxyip/.probe/pcb-data 按 SHA 全量取 19.5s，每个额外本地分支 ~7s；
    `--filter=blob:none` 只要 0.2-0.4s。缺的 blob 由 promisor remote 按需
    取回（`git show`/`git diff` 首次访问约 0.1s），不改变工作树内容。
    不支持 partial clone 的服务器会忽略 filter 并正常返回；若 fetch 仍
    失败则退回旧的完整 fetch，保证兼容性。
    """
    proc = git(repo, "fetch", "--filter=blob:none", *args, timeout=timeout)
    if proc.returncode == 0:
        return proc
    return git(repo, "fetch", *args, timeout=timeout)


def git_text(repo: str | os.PathLike[str], *args: str, timeout: float = 60) -> str:
    proc = git(repo, *args, timeout=timeout)
    return (proc.stdout or b"").decode("utf-8", "replace").strip()
