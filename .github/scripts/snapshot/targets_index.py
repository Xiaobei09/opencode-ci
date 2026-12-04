"""Target-workspace indexing and fingerprints.

The index is a small JSON file and is captured with the records section.  A
target entry records exactly what the archive contains, so restore can verify
the extracted tree before it is allowed to replace a live workspace.

Fingerprint
-----------
The formula is deliberately the one the previous implementation used:

    sha256("head=<commit>\\nbranch=<branch>\\nworktree=<manifest>\\n")

where <manifest> is sha256 over the sorted `sha256sum` lines of every file in
the worktree (all `.git` paths pruned).  Keeping the formula byte-compatible
means an index written by the old save step remains verifiable by the new
restore and vice versa during a rolling deployment.

The manifest is computed in Python with a bounded thread pool instead of one
`sha256sum` process per batch; the output is assembled in sorted order so the
result never depends on scheduling.
"""

from __future__ import annotations

import errno
import hashlib
import os
import re
import shutil
import stat
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

from .config import Config
from .target_refs import (
    BUNDLE_DIRNAME,
    bundle_label,
    commit_on_remote as _commit_on_remote,
    plan_refs,
    ref_state,
    state_digest,
)
from .util import (
    SnapshotError,
    atomic_write_json,
    ensure_dir,
    env_flag,
    git,
    git_text,
    log,
    read_json,
    remove_tree,
    sha256_file,
    warn,
)

_HASH_CHUNK = 1 << 20
_HASH_WORKERS = max(2, min(16, (os.cpu_count() or 4)))

INDEX_VERSION = 3
SAFE_DIR_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,180}$")


def _iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def _read_text(path: Path, default: str = "") -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return default


def _hash_one(repo_dir: Path, rel: str) -> tuple[str, str] | None:
    path = repo_dir / rel
    h = hashlib.sha256()
    try:
        with open(path, "rb") as fh:
            while True:
                block = fh.read(_HASH_CHUNK)
                if not block:
                    break
                h.update(block)
    except OSError:
        # The old pipeline (`find -type f | sha256sum`) silently omitted
        # unreadable files.  Omit them here too so save and restore agree.
        return None
    return h.hexdigest(), rel


def _sha_line(digest: str, rel: str) -> str:
    """Format one line exactly like GNU coreutils ``sha256sum``.

    sha256sum escapes backslash, newline and carriage return in file names and
    prefixes the whole line with a backslash when it did so.  The fingerprint
    must stay byte-identical to the old `find | sha256sum` pipeline, otherwise
    a single oddly named file would invalidate every old index entry.
    """
    if "\\" in rel or "\n" in rel or "\r" in rel:
        escaped = rel.replace("\\", "\\\\").replace("\n", "\\n").replace("\r", "\\r")
        return f"\\{digest}  ./{escaped}\n"
    return f"{digest}  ./{rel}\n"


def _worktree_manifest(repo_dir: Path) -> str:
    paths: list[str] = []
    for dirpath, dirnames, filenames in os.walk(repo_dir):
        # `find -name .git -prune` never descends into a .git directory, and
        # os.walk must not follow symlinked directories either (it doesn't by
        # default, but they are listed in dirnames).
        dirnames[:] = sorted(d for d in dirnames if d != ".git")
        for name in filenames:
            if name == ".git":
                continue
            path = Path(dirpath) / name
            try:
                st = path.lstat()
            except OSError:
                continue
            # Match `find -type f`: regular files only.  Symlinks, FIFOs,
            # sockets and device nodes are not hashed (opening a FIFO would
            # otherwise block the snapshot forever).
            if not stat.S_ISREG(st.st_mode):
                continue
            paths.append(path.relative_to(repo_dir).as_posix())
    # `sort -z` is a byte-wise sort in the runner's C locale.  Sorting the
    # filesystem-encoded bytes keeps the manifest identical even for names
    # that are not valid UTF-8.
    paths.sort(key=os.fsencode)
    if not paths:
        return hashlib.sha256(b"").hexdigest()
    with ThreadPoolExecutor(max_workers=_HASH_WORKERS) as pool:
        rows = [row for row in pool.map(lambda rel: _hash_one(repo_dir, rel), paths) if row]
    # Reproduce the previous `find | sort | xargs sha256sum` byte stream:
    # "<hex>  ./<path>\n" (two spaces, leading './').
    payload = "".join(_sha_line(digest, rel) for digest, rel in rows)
    return hashlib.sha256(payload.encode("utf-8", "surrogateescape")).hexdigest()


def fingerprint(repo_dir: Path) -> str:
    head = git_text(repo_dir, "rev-parse", "HEAD", timeout=30)
    branch = git_text(repo_dir, "symbolic-ref", "--short", "HEAD", timeout=15)
    worktree = _worktree_manifest(repo_dir)
    return hashlib.sha256(
        f"head={head}\nbranch={branch}\nworktree={worktree}\n".encode()
    ).hexdigest()


def _has_unmerged(repo_dir: Path) -> bool:
    proc = git(repo_dir, "ls-files", "-u", timeout=30)
    return bool((proc.stdout or b"").strip())


def _has_staged_changes(repo_dir: Path) -> bool:
    """True when the index holds a blob that is not in HEAD.

    ``dirtar-slim`` drops ``.git``.  A staged version that is no longer in the
    worktree would therefore disappear on restore.  Full mode keeps ``.git``
    (including ``.git/index`` and its objects), so the index survives the
    round trip.
    """
    return git(repo_dir, "diff", "--cached", "--quiet", timeout=30).returncode != 0


# R3227（D6）：索引阶段过去用 `git stash create/store` 把脏工作树复制进
# refs/stash。tar 已经带工作树和 .git/index，恢复从不读 stash；这些内部
# stash 只会让 .git 每轮多存一份修改，并把目标永久钉在 dirtar 全量模式。
# 只清理本工具创建的条目：
# `stash create` 的提交标题是 "On <branch>: snapshot-<epoch>"，`stash store`
# 的 reflog 消息固定是 "snapshot"；用户自己 `git stash push -m snapshot-123`
# 的 reflog 是 "On <branch>: ..."，两条同时匹配才删除。
_SNAPSHOT_STASH_SUBJECT_RE = re.compile(r"^On .+: snapshot-[0-9]+$")


def _snapshot_stash_refs(repo_dir: Path) -> list[str]:
    """Return stash refs created by older snapshots, newest first."""
    proc = git(repo_dir, "stash", "list", "--format=%gd%x00%gs%x00%s", timeout=30)
    if proc.returncode != 0:
        return []
    refs: list[str] = []
    for raw in (proc.stdout or b"").decode("utf-8", "replace").splitlines():
        parts = raw.split("\0")
        if len(parts) != 3:
            continue
        ref, reflog, subject = parts
        if reflog == "snapshot" and _SNAPSHOT_STASH_SUBJECT_RE.fullmatch(subject):
            refs.append(ref)
    return refs


def _stash_index(ref: str) -> int:
    match = re.fullmatch(r"stash@\{(\d+)\}", ref)
    return int(match.group(1)) if match else -1


def _prune_snapshot_stashes(repo_dir: Path) -> int:
    """Drop snapshot-owned stashes; user stashes are never touched."""
    refs = _snapshot_stash_refs(repo_dir)
    dropped = 0
    # Drop from the highest index so the remaining refs keep their names.
    for ref in sorted(refs, key=_stash_index, reverse=True):
        if git(repo_dir, "stash", "drop", "--quiet", ref, timeout=60).returncode == 0:
            dropped += 1
        else:
            warn(f"failed to drop internal snapshot stash {ref} in {repo_dir.name}")
    return dropped


def _reclaim_stash_objects(repo_dir: Path) -> None:
    """Repack after dropping internal stashes so the archive actually shrinks.

    `gc --prune=now` is only safe when the index cannot be the sole owner of a
    blob: a staged file writes its blob to .git/objects but references it from
    .git/index, not from a commit.  The archived index is restored together
    with the pack, so pruning that blob would leave a dangling index.  Skip
    gc for staged or unmerged trees; a later clean round reclaims the objects.

    Branch reflogs are deliberately left alone: they may be the only remaining
    reference to a commit that a target reset away from, and that history is
    not ours to discard.
    """
    if not (repo_dir / ".git").is_dir():
        # Linked worktree: .git is a file; do not guess where objects live.
        return
    if not env_flag("SNAPSHOT_TARGET_STASH_GC", True):
        log(f"skip gc for {repo_dir.name}: SNAPSHOT_TARGET_STASH_GC=0")
        return
    if _has_staged_changes(repo_dir) or _has_unmerged(repo_dir):
        log(f"keep objects for {repo_dir.name}: staged/unmerged changes protect them")
        return
    try:
        proc = git(repo_dir, "gc", "--prune=now", "--quiet", timeout=300)
    except SnapshotError:
        # Reclaiming space must never fail the snapshot itself.
        warn(f"git gc after stash prune timed out in {repo_dir.name}; archive keeps old objects")
        return
    if proc.returncode != 0:
        warn(f"git gc after stash prune failed in {repo_dir.name}; archive keeps old objects")
        return
    log(f"reclaimed internal snapshot stash objects in {repo_dir.name}")


def index_digest(repo_dir: Path) -> str:
    """Digest the staged index (mode, blob id, stage, path).

    `fingerprint()` intentionally hashes only HEAD/branch/worktree, so a blob
    staged and then overwritten in the worktree leaves the fp unchanged.  A
    full (`dirtar`) package still carries `.git/index`; the carry decision must
    see that staged state or the previous package is reused and restore reverts
    the staged version to HEAD.
    """
    proc = git(repo_dir, "ls-files", "-s", timeout=30)
    if proc.returncode != 0:
        return ""
    return hashlib.sha256(proc.stdout or b"").hexdigest()


def _live_gitfile_dir(path: Path) -> Path | None:
    """Return the gitdir a ``.git`` file points at, or ``None`` when dangling.

    Only a resolvable pointer proves repository metadata exists elsewhere.
    A stale pointer (its ``.git/worktrees/<name>`` was pruned) has no state
    left to lose: the worktree content and the pointer file itself still
    travel inside the slim archive.
    """
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return None
    first = lines[0] if lines else ""
    if not first.startswith("gitdir:"):
        return None
    raw = first[len("gitdir:") :].strip()
    if not raw:
        return None
    target = Path(raw)
    if not target.is_absolute():
        target = path.parent / target
    return target if target.exists() else None


def _has_linked_worktree(repo_dir: Path) -> bool:
    """True when a live linked worktree or submodule checkout lives below root.

    A linked worktree's ``.git`` is a file pointing at the parent repository's
    ``.git/worktrees/<name>``.  ``dirtar-slim`` drops that metadata and leaves
    the worktree unusable after restore.  Nested submodule checkouts have the
    same ``.git`` file shape; the root ``.gitmodules`` check already forces
    those to full mode, while a nested repo's own ``.gitmodules`` may not.

    R3229（D6）：只有 gitdir 仍然存在的指针才算。proxyip 里残留七个指向
    已 prune 的 ``.git/worktrees/<name>`` 的旧指针；它们不携带任何可恢复
    状态，却曾把整个 800MB ``.git`` 钉进全量包。失效指针按普通文件随
    工作树归档，恢复后保持原样。
    """
    for dirpath, dirnames, filenames in os.walk(repo_dir):
        rel = Path(dirpath).relative_to(repo_dir)
        dirnames[:] = [d for d in dirnames if d != ".git"]
        if rel.parts and ".git" in filenames:
            if _live_gitfile_dir(Path(dirpath) / ".git") is not None:
                return True
    return False


# R3150（D6）/ R3229（D6）：slim 包不带 .git。暂存 blob、未合并索引和链接
# 工作树的 worktrees 元数据只存在于 .git 里，无法用 refs/bundle 重建，这类
# 仓库必须回退全量。本地分支/stash 已改由 target_refs 计划并写入小 bundle。
def _slim_loses_git_state(repo_dir: Path) -> bool:
    """True when the slim archive would drop state no bundle can carry."""
    if _has_linked_worktree(repo_dir):
        return True
    if _has_unmerged(repo_dir):
        return True
    if _has_staged_changes(repo_dir):
        return True
    return False


def _nested_repos(repo_dir: Path) -> list[dict[str, str]]:
    out: list[dict[str, str]] = []
    for dirpath, dirnames, filenames in os.walk(repo_dir):
        rel_dir = Path(dirpath).relative_to(repo_dir)
        depth = len(rel_dir.parts)
        if depth == 0:
            # Never treat the top-level repository as nested.
            dirnames[:] = [d for d in dirnames if d != ".git"]
            continue
        if depth > 2:
            # `find -mindepth 2 -maxdepth 3 -name .git` only sees nested
            # repositories directly below the root or one directory deeper.
            dirnames[:] = []
            continue
        if ".git" not in dirnames:
            continue
        dirnames[:] = [d for d in dirnames if d != ".git"]
        nested = Path(dirpath)
        remote = git_text(nested, "remote", "get-url", "origin", timeout=15)
        branch = git_text(nested, "symbolic-ref", "--short", "HEAD", timeout=15)
        commit = git_text(nested, "rev-parse", "HEAD", timeout=15)
        if not (remote and branch and commit):
            # A detached or purely local nested repository has no fetch base
            # and may hold reflog-only history.  Keep its .git inside the
            # parent tar instead of trusting a bundle to be complete.
            continue
        out.append(
            {
                "dir": nested.relative_to(repo_dir).as_posix(),
                "repo": remote,
                "branch": branch,
                "commit": commit,
            }
        )
    return out


def _nested_keys(items: list[dict[str, Any]]) -> list[dict[str, str]]:
    """Normalize nested-repo identity for index/carry/drift comparisons."""
    keys: list[dict[str, str]] = []
    for item in items:
        if not isinstance(item, dict):
            continue
        keys.append(
            {
                "dir": str(item.get("dir") or ""),
                "repo": str(item.get("repo") or ""),
                "branch": str(item.get("branch") or ""),
                "commit": str(item.get("commit") or ""),
            }
        )
    return sorted(keys, key=lambda item: item["dir"])


def _bundle_path(cfg: Config, info: dict[str, Any]) -> Path | None:
    rel = str(info.get("bundle") or "")
    if not rel:
        return None
    return _artifact_path(cfg, rel)


def _artifact_path(cfg: Config, rel: str) -> Path | None:
    parts = Path(rel).parts
    if not parts or parts[0] != BUNDLE_DIRNAME:
        return None
    return cfg.sessions_dir / "workspace-snapshots" / rel


def _local_ref_artifacts(info: dict[str, Any]) -> list[tuple[str, str]]:
    """Recorded (path, sha256) pairs that rebuild local refs.

    R3256 pack generations carry a self-indexed ``.pack`` + ``.idx``; older
    generations still carry one ``.bundle``.  Both must be checked as a pair:
    a pack without its index cannot be installed without paying the 30s
    re-index cost, and a tampered index must force a full reindex before the
    next snapshot.
    """
    pack = str(info.get("pack") or "")
    idx = str(info.get("pack_idx") or "")
    bundle = str(info.get("bundle") or "")
    if pack or idx:
        return [
            (pack, str(info.get("pack_sha256") or "")),
            (idx, str(info.get("pack_idx_sha256") or "")),
        ]
    if bundle:
        return [(bundle, str(info.get("bundle_sha256") or ""))]
    return []


def _bundle_intact(cfg: Config, info: dict[str, Any]) -> bool:
    """True when the recorded local-ref artifacts exist and match digests."""
    artifacts = _local_ref_artifacts(info)
    if not artifacts:
        # A bundled current branch, stash or ref without an artifact is broken.
        needs_artifact = bool(
            info.get("stashes")
            or info.get("bundle_shallow")
            or str(info.get("current_source") or "") == "bundle"
            or any(
                isinstance(item, dict) and str(item.get("source") or "") == "bundle"
                for item in info.get("refs") or []
            )
        )
        return not needs_artifact
    for rel, want in artifacts:
        path = _artifact_path(cfg, rel)
        if path is None or not want or not path.is_file():
            return False
        try:
            if sha256_file(path) != want:
                return False
        except OSError:
            return False
    return True


def _plan_nested_repos(
    repo_dir: Path,
    candidates: list[dict[str, str]],
    bundle_dir: Path,
    label: str,
    prior_nested: dict[str, dict[str, Any]] | None = None,
) -> list[dict[str, Any]]:
    """Plan nested repos; ones that cannot be rebuilt keep their .git in the tar."""
    prior_nested = prior_nested or {}
    planned: list[dict[str, Any]] = []
    for candidate in candidates:
        nd = str(candidate.get("dir") or "")
        if not nd:
            continue
        sub = repo_dir / nd
        if _slim_loses_git_state(sub):
            log(f"keep {label}/{nd}/.git in archive: staged/unmerged/linked state")
            continue
        plan = plan_refs(
            sub,
            bundle_dir,
            bundle_label(label, nd),
            # `.probe/pcb-data` is one commit ahead of origin; its current
            # branch is carried by the bundle instead of forcing full mode.
            allow_bundled_current=True,
            # R3259: reuse the restored nested pack when its ref plan matches.
            prior=prior_nested.get(nd),
        )
        if plan is None:
            log(f"keep {label}/{nd}/.git in archive: refs cannot be rebuilt")
            continue
        item = dict(candidate)
        item.update(plan)
        planned.append(item)
    return planned


def _refs_drifted(cfg: Config, repo_dir: Path, info: dict[str, Any]) -> bool:
    """True when a slim entry's refs/bundle no longer match the live repo."""
    if not _bundle_intact(cfg, info):
        return True
    want = str(info.get("refs_digest") or "")
    if not want:
        # Legacy slim entry (pre-R3229): force one reindex so local refs get
        # a bundle instead of being silently omitted by the old contract.
        return True
    try:
        return state_digest(ref_state(repo_dir)) != want
    except (OSError, SnapshotError):
        return True


def _nested_drifted(cfg: Config, target: Path, entry: dict[str, Any]) -> bool:
    """True when nested repositories appeared, vanished or changed refs."""
    seen = entry.get("nested_seen")
    if not isinstance(seen, list):
        return True
    candidates = _nested_repos(target)
    if _nested_keys(candidates) != _nested_keys(seen):
        return True
    for item in entry.get("nested") or []:
        if not isinstance(item, dict):
            return True
        sub = target / str(item.get("dir") or "")
        if not sub.is_dir() or not (sub / ".git").exists():
            return True
        if _refs_drifted(cfg, sub, item):
            return True
    return False


def _cleanup_bundles(bundle_dir: Path, keep: set[str]) -> None:
    """Drop bundles that no index entry references any more.

    save-workspace clears the whole directory before a normal index, but
    refresh_fingerprints() can call index_targets() mid-run after a ref moved.
    Without this pass the old bundle would either linger or, worse, be picked
    up by a later generation whose index no longer describes it.
    """
    if not bundle_dir.is_dir():
        return
    for child in bundle_dir.iterdir():
        if child.name in keep:
            continue
        try:
            if child.is_dir() and not child.is_symlink():
                remove_tree(child)
            else:
                child.unlink()
        except OSError as exc:
            warn(f"cannot remove stale local-ref bundle {child}: {exc}")


def _entry_map(index: dict[str, Any]) -> dict[str, dict[str, Any]]:
    out: dict[str, dict[str, Any]] = {}
    for entry in index.get("snapshots") or []:
        if not isinstance(entry, dict):
            continue
        name = entry.get("dir")
        if isinstance(name, str) and SAFE_DIR_RE.fullmatch(name) and name not in (".", ".."):
            out[name] = entry
    return out


def load_index(cfg: Config) -> dict[str, Any]:
    path = cfg.sessions_dir / "workspace-snapshots" / "index.json"
    data = read_json(path)
    if not isinstance(data, dict) or not isinstance(data.get("snapshots"), list):
        if path.exists():
            warn(f"workspace index is invalid; starting a fresh index ({path})")
        data = {"version": INDEX_VERSION, "snapshots": []}
    data.setdefault("version", INDEX_VERSION)
    data.setdefault("snapshots", [])
    return data


def save_index(cfg: Config, index: dict[str, Any]) -> None:
    path = cfg.sessions_dir / "workspace-snapshots" / "index.json"
    ensure_dir(path.parent)
    index["version"] = INDEX_VERSION
    index["saved_at"] = _iso()
    atomic_write_json(path, index)


# R3184（D6）：`$HOME/work` 是运营者新建项目的默认位置，但环境快照明确排除
# `./work`，只有 `TARGETS_DIR` 里的工作区会被记录。新一轮若在 `$HOME/work/<name>`
# 建了 git 仓库，下一轮恢复就会整目录消失。保存时把这类直接子目录自动迁入
# `TARGETS_DIR`，原路径改成相对符号链接并写入同一份别名表（restore 会重建）。
ALIASES_NAME = "aliases.json"
_ALIAS_INFRA_NAMES = frozenset({"targets", "sessions", "opencode-ci"})


def _aliases_path(cfg: Config) -> Path:
    return cfg.sessions_dir / "workspace-snapshots" / ALIASES_NAME


def _load_alias_links(cfg: Config) -> list[dict[str, str]] | None:
    """Return the durable alias table, or None when it exists but is unusable.

    R3184：自动收养要追加别名，但绝不能把运营者手写的坏表覆盖成只剩新条目。
    文件不存在 → 空表；存在但结构不对 → 警告并返回 None，调用方跳过写入
    （目标仍会留在 TARGETS_DIR，数据不丢，只是本轮不新增别名）。
    """
    path = _aliases_path(cfg)
    if not path.exists():
        return []
    data = read_json(path)
    links = data.get("links") if isinstance(data, dict) else None
    if not isinstance(links, list):
        warn(f"workspace alias table is invalid; not modifying it ({path})")
        return None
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


def _record_alias(cfg: Config, target: str, link: str) -> None:
    links = _load_alias_links(cfg)
    if links is None:
        return
    if any(item["target"] == target and item["link"] == link for item in links):
        return
    links.append({"target": target, "link": link})
    atomic_write_json(_aliases_path(cfg), {"version": 1, "links": links})


def _move_work_tree(src: Path, dst: Path) -> None:
    """Move a workspace, falling back to copy+remove across filesystems."""
    try:
        os.rename(src, dst)
        return
    except OSError as exc:
        if exc.errno != errno.EXDEV:
            raise
    try:
        shutil.move(str(src), str(dst))
    except BaseException:
        # A failed cross-device copy can leave half a tree at dst; remove it so
        # the original stays the only complete copy and a later retry can run.
        if dst.exists() and not dst.is_symlink():
            remove_tree(dst)
        raise


def adopt_work_targets(cfg: Config) -> list[str]:
    """R3184：把工作根下新建的 git 仓库自动纳入目标快照。

    Scans direct children of ``TARGETS_DIR.parent`` (normally ``$HOME/work``).
    A real directory whose ``.git`` is a real directory is moved into
    ``TARGETS_DIR`` atomically, the original path is replaced with a relative
    symlink, and ``{target, link}`` is appended to ``aliases.json`` so the
    restore pass recreates the link after the next round.

    Deliberately skipped: symlinks (an existing alias), linked worktrees and
    submodules (``.git`` file), plain directories, infrastructure names and
    name collisions with an existing target.  ``SNAPSHOT_ADOPT_WORK_TARGETS=0``
    is the kill switch.
    """
    if not env_flag("SNAPSHOT_ADOPT_WORK_TARGETS", True):
        return []
    root = cfg.targets_dir.parent
    # Never scan the filesystem root: a misconfigured TARGETS_DIR=/targets
    # would otherwise make every top-level directory a candidate.
    if not root.is_dir() or root.anchor == str(root):
        return []
    try:
        children = sorted(root.iterdir(), key=lambda p: p.name)
    except OSError as exc:
        warn(f"cannot scan {root} for new target workspaces: {exc}")
        return []

    # Names alone are not enough: SESSIONS_DIR and GITHUB_WORKSPACE are
    # configurable and may live directly under the work root under another
    # name.  Never move the live session repository, the CI checkout (or its
    # parent) into TARGETS_DIR.
    try:
        infra_paths = [
            cfg.targets_dir.resolve(),
            cfg.sessions_dir.resolve(),
            cfg.workspace.resolve(),
        ]
    except OSError as exc:
        warn(f"cannot resolve snapshot infrastructure paths: {exc}")
        return []

    def _is_infra(path: Path) -> bool:
        try:
            real = path.resolve()
        except OSError:
            return True
        return any(real == infra or real in infra.parents for infra in infra_paths)

    ensure_dir(cfg.targets_dir)
    adopted: list[str] = []
    for child in children:
        name = child.name
        if name in _ALIAS_INFRA_NAMES or name.startswith(("_", ".")):
            continue
        if not SAFE_DIR_RE.fullmatch(name):
            continue
        try:
            if child.is_symlink() or not child.is_dir():
                continue
        except OSError:
            continue
        if _is_infra(child):
            continue
        try:
            git_dir = child / ".git"
            # A `.git` file belongs to a linked worktree or submodule; moving
            # the checkout would break the parent repository's worktrees
            # metadata and cannot be represented by a simple symlink.  Bare
            # repositories and plain directories have no `.git` directory.
            if git_dir.is_symlink() or not git_dir.is_dir():
                continue
        except OSError:
            continue

        dst = cfg.targets_dir / name
        if dst.exists() or dst.is_symlink():
            warn(f"cannot adopt {child}: target path {dst} already exists")
            continue
        try:
            _move_work_tree(child, dst)
        except OSError as exc:
            warn(f"cannot adopt {child}: {exc}")
            continue

        try:
            child.symlink_to(os.path.relpath(dst, root), target_is_directory=True)
        except OSError as exc:
            # Do not leave the user's original path missing.  Put the repo back
            # before giving up; if even that fails, say where the data is.
            try:
                _move_work_tree(dst, child)
            except OSError as rollback_exc:
                warn(
                    f"adopted {child} but could not create the alias symlink "
                    f"({exc}); workspace is preserved at {dst} "
                    f"(rollback failed: {rollback_exc})"
                )
            else:
                warn(f"cannot adopt {child}: cannot create alias symlink: {exc}")
            continue

        _record_alias(cfg, name, name)
        adopted.append(name)
        log(f"adopted {child} -> {dst} (alias {name})")
    return adopted


def index_targets(cfg: Config) -> dict[str, Any]:
    """Refresh every existing target's entry and write the index atomically."""
    # R3184：先收养 `$HOME/work` 下新建的仓库，再扫描 TARGETS_DIR；否则本轮
    # save-workspace 看不到它们，下一轮恢复后原路径和项目一起消失。
    adopt_work_targets(cfg)
    snap_root = ensure_dir(cfg.sessions_dir / "workspace-snapshots")
    bundle_dir = ensure_dir(snap_root / BUNDLE_DIRNAME)
    ensure_dir(cfg.targets_dir)
    index = load_index(cfg)
    old = _entry_map(index)
    by_dir: dict[str, dict[str, Any]] = dict(old)
    seen: set[str] = set()

    for target in sorted(cfg.targets_dir.iterdir(), key=lambda p: p.name):
        if target.is_symlink() or not target.is_dir():
            continue
        if not (target / ".git").exists():
            continue
        name = target.name
        if not SAFE_DIR_RE.fullmatch(name) or name in (".", ".."):
            warn(f"ignoring target with unsafe directory name: {name!r}")
            continue
        seen.add(name)
        branch = git_text(target, "symbolic-ref", "--short", "HEAD", timeout=15)
        commit = git_text(target, "rev-parse", "HEAD", timeout=15)
        remote = git_text(target, "remote", "get-url", "origin", timeout=15)
        prior = old.get(name) or {}
        prior_mode = str(prior.get("mode") or "")
        prior_commit = str(prior.get("commit") or "")

        # R3227（D6）：先清理旧的内部 stash，再判断 slim。它们只是旧快照
        # 复制进 .git 的工作树副本（tar 已带工作树和 index），却会让目标
        # 永远留在全量模式。
        pruned_stashes = _prune_snapshot_stashes(target)

        # R3120（D6）：slim 包不带 .git。暂存 blob、未合并索引和链接工作树的
        # worktrees 元数据都只存在于 .git 里；这类目标必须回退全量模式，
        # 否则恢复后 staged 版本消失、linked worktree 的 .git 悬空。
        slim_base = bool(
            commit
            and branch
            and not (target / ".gitmodules").exists()
            and not _slim_loses_git_state(target)
        )
        nested_candidate = _nested_repos(target) if slim_base else []

        top_plan: dict[str, Any] | None = None
        if slim_base:
            if not (
                commit == prior_commit
                and prior_mode == "dirtar-slim"
                # R3009（D6）：沿用旧 slim 捷径也必须重新确认 commit 仍可从
                # remote 到达。远端分支被删/force-push 后 .git 不在包里，
                # 恢复时 commit 不可达只能落本地 fallback，错误历史被静默采纳。
                and _commit_on_remote(target, commit)
            ) and remote:
                # Fetch once so a commit already on the remote can use the slim
                # (worktree-only) representation.  Failure just means full mode.
                git(
                    target,
                    "fetch",
                    "--quiet",
                    "--no-tags",
                    "origin",
                    f"+refs/heads/{branch}:refs/remotes/origin/{branch}",
                    timeout=20,
                )
            # R3229（D6）：本地分支/用户 stash 不再强制全量，而是记录到索引
            # 并写入 target-bundles/ 下的小 bundle；标签/注释等尚无重建契约
            # 的 ref 仍由 plan_refs 返回 None，保留完整 .git。
            # R3259: pass the previous entry so an unchanged ref plan can reuse
            # the restored pack instead of rebuilding it under the env capture.
            top_plan = plan_refs(target, bundle_dir, name, prior=prior)
        prior_nested = {
            str(item.get("dir") or ""): item
            for item in (prior.get("nested") or [])
            if isinstance(item, dict) and str(item.get("dir") or "")
        }

        slim = top_plan is not None
        mode = "dirtar-slim" if slim else "dirtar"
        if pruned_stashes and mode == "dirtar":
            # Only full archives carry .git; repacking a slim target buys
            # nothing (restore rebuilds .git) and would cost a full gc.
            _reclaim_stash_objects(target)
        nested = (
            _plan_nested_repos(
                target, nested_candidate, bundle_dir, name, prior_nested
            )
            if slim
            else []
        )
        fp = fingerprint(target)
        entry: dict[str, Any] = {
            "repo": remote,
            "dir": name,
            "mode": mode,
            "fp": fp,
            "pack": "",
            "pack_sha256": "",
            "pack_bytes": 0,
            "pack_idx": "",
            "pack_idx_sha256": "",
            "pack_idx_bytes": 0,
            "bundle": "",
            "bundle_sha256": "",
            "bundle_bytes": 0,
            "bundle_prereqs": [],
            "bundle_shallow": [],
            "current_source": "",
            "refs": [],
            "stashes": [],
            "refs_digest": "",
            "nested_seen": [],
            "worktree": "",
            "branch": branch,
            "commit": commit,
            "saved_at": _iso(),
            "nested": nested,
        }
        if top_plan:
            for key in (
                "current_source",
                "refs",
                "stashes",
                "refs_digest",
                "pack",
                "pack_sha256",
                "pack_bytes",
                "pack_idx",
                "pack_idx_sha256",
                "pack_idx_bytes",
                "bundle",
                "bundle_sha256",
                "bundle_bytes",
                "bundle_prereqs",
                "bundle_shallow",
            ):
                entry[key] = top_plan[key]
            entry["nested_seen"] = _nested_keys(nested_candidate)
        by_dir[name] = entry
        bundle_note = ""
        if top_plan and top_plan.get("pack_bytes"):
            bundle_note = f" pack={top_plan['pack_bytes']}B"
        elif top_plan and top_plan.get("bundle_bytes"):
            bundle_note = f" bundle={top_plan['bundle_bytes']}B"
        log(
            f"index target {name}: commit={commit[:12] or '-'} mode={mode} "
            f"fp={fp[:12]}{bundle_note}"
        )

    # Keep entries for directories that are currently missing: restore will
    # revive them from the next archive.  Existing paths that were not indexed
    # this pass are not git targets any more (e.g. `.git` was removed): their
    # old commit/mode must not survive, otherwise the next slim archive would
    # make restore re-attach the old history (R3093, D6).
    for name in list(by_dir):
        target = cfg.targets_dir / name
        if target.is_symlink():
            log(f"drop symlink target {name!r} from index")
            by_dir.pop(name, None)
            continue
        if name in seen:
            continue
        if target.exists():
            log(f"drop non-git target {name!r} from index")
            by_dir.pop(name, None)
            continue
        # Missing target: keep the old entry so a later restore can
        # resurrect it (the previous behaviour was deliberately
        # conservative here).
    # Bundles are owned by the final index, not by this pass: an entry kept
    # for a temporarily missing target must keep its bundle, or restore would
    # fail closed on data the index still promises.  Build the keep set after
    # dropping non-git/symlink entries so their bundles are collected.
    keep_bundles = set()
    for entry in by_dir.values():
        infos = [entry, *(entry.get("nested") or [])]
        for info in infos:
            if not isinstance(info, dict):
                continue
            for rel in (
                str(info.get("pack") or ""),
                str(info.get("pack_idx") or ""),
                str(info.get("bundle") or ""),
            ):
                if rel:
                    keep_bundles.add(Path(rel).name)
    _cleanup_bundles(bundle_dir, keep_bundles)
    index["snapshots"] = [by_dir[name] for name in sorted(by_dir)]
    save_index(cfg, index)
    log(f"target index: {len(index['snapshots'])} entr(y/ies)")
    return index


def refresh_fingerprints(cfg: Config) -> dict[str, Any]:
    """Recompute fingerprints before packing; re-index if rebuild metadata drifted.

    R2960（D6）：过去只刷 `fp`/`saved_at`。save-workspace 到 pack 之间有 env-sync
    的窗口，HEAD/branch/remote/nested 可能已变；tar 打的是新工作树，index 却让
    `_rebuild_slim()` 按旧 commit 重建 .git，恢复后 fp 被静默改回旧 HEAD。
    检测到任一重建元数据漂移就回退到 index_targets()，与 restore 同源。
    """
    # R3184：run-end 的第一次 save-workspace 可能被跳过（workflow 后台启动
    # 失败会改走 snapshot 内的同步路径），pre-pack refresh 必须自己收养新仓库，
    # 否则新目标只被移动、没有 index 条目，捕获时仍会漏掉。已收养则整表重建。
    if adopt_work_targets(cfg):
        return index_targets(cfg)
    index = load_index(cfg)
    snapshots = index.get("snapshots") or []
    if not snapshots:
        # workflow 会先创建空 index；空文件不等于「目标已索引」。
        return index_targets(cfg)
    drifted: list[str] = []
    for entry in snapshots:
        if not isinstance(entry, dict):
            continue
        name = entry.get("dir")
        if not isinstance(name, str) or not SAFE_DIR_RE.fullmatch(name):
            continue
        target = cfg.targets_dir / name
        if target.is_symlink():
            # index_targets drops symlinks; force it to run instead of keeping
            # the stale entry.
            drifted.append(name)
            continue
        if not target.is_dir():
            if target.exists():
                # A file replaced the workspace; index_targets drops it.
                drifted.append(name)
            continue
        if not (target / ".git").exists():
            # R3093（D6）：the directory still exists but lost .git.  The
            # git_text() probes below all return empty, so the old commit/mode
            # would look unchanged and the next slim archive would resurrect
            # the old history on restore.  Treat it as rebuild-metadata drift
            # and let index_targets() drop the entry.
            drifted.append(name)
            continue
        commit = git_text(target, "rev-parse", "HEAD", timeout=15)
        branch = git_text(target, "symbolic-ref", "--short", "HEAD", timeout=15)
        remote = git_text(target, "remote", "get-url", "origin", timeout=15)
        slim_entry = entry.get("mode") == "dirtar-slim"
        drift = (
            (bool(commit) and str(entry.get("commit") or "") != commit)
            or (bool(branch) and str(entry.get("branch") or "") != branch)
            or (bool(remote) and str(entry.get("repo") or "") != remote)
            or (slim_entry and bool(commit) and not _commit_on_remote(target, commit))
            # R3130（D6）：index_targets 到 pack 之间仍有一个窗口。此时才出现
            # 暂存差异/冲突/链接工作树时，旧代码只重算 fp，slim 模式原样保留；
            # capture 排除 .git 后，暂存 blob 在恢复时被 HEAD 覆盖。必须用与
            # index_targets 相同的 _slim_loses_git_state 判据重新判定。
            or (slim_entry and _slim_loses_git_state(target))
            # R3229（D6）：本地分支/stash 已由索引里的 refs_digest 与 bundle
            # 描述。窗口内新增/移动/删除本地 ref，或 bundle 丢失/损坏，都必须
            # 整表重建；否则旧 slim 包会把新 ref 静默丢掉，或恢复时读不到 bundle。
            or (slim_entry and _refs_drifted(cfg, target, entry))
            or (slim_entry and _nested_drifted(cfg, target, entry))
        )
        if drift:
            drifted.append(name)
            continue
        fp = fingerprint(target)
        entry["fp"] = fp
        entry["saved_at"] = _iso()
        log(f"refresh fp {name}: {fp[:12]}")
    if drifted:
        # 不把旧 rebuild 元数据写回磁盘；整表重建才能和 tar 里的内容同源。
        warn(f"target rebuild metadata drifted ({', '.join(drifted)}); re-indexing before pack")
        return index_targets(cfg)
    save_index(cfg, index)
    return index


def entries_for_capture(cfg: Config, index: dict[str, Any]) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    for entry in index.get("snapshots") or []:
        if not isinstance(entry, dict):
            warn(f"skipping malformed target index entry {entry!r}")
            continue
        name = entry.get("dir")
        if not isinstance(name, str) or not SAFE_DIR_RE.fullmatch(name):
            warn(f"skipping unsafe target index entry {name!r}")
            continue
        target = cfg.targets_dir / name
        if target.is_symlink() or not target.is_dir():
            warn(f"target {name} is missing; keeping its index entry for a later restore")
            continue
        if not (target / ".git").exists():
            # R3093（D6）：defense in depth for a race between refresh and pack:
            # never pack a workspace the restore path cannot rebuild.
            warn(f"target {name} is not a git workspace; skipping it in this capture")
            continue
        out.append(entry)
    return out


def target_fingerprint(cfg: Config, name: str) -> str:
    target = cfg.targets_dir / name
    if not target.is_dir() or target.is_symlink():
        raise SnapshotError(f"target {name} is missing after restore")
    return fingerprint(target)


def set_entry_fp(cfg: Config, name: str, fp: str) -> None:
    index = load_index(cfg)
    changed = False
    for entry in index.get("snapshots") or []:
        if entry.get("dir") == name:
            entry["fp"] = fp
            entry["saved_at"] = _iso()
            changed = True
    if changed:
        save_index(cfg, index)
