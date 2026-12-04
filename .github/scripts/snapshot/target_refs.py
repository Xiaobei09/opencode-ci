"""Reconstruct target-local refs for ``dirtar-slim`` snapshots (R3229).

A slim target archive contains only the worktree; ``.git`` is rebuilt from
``origin`` on restore.  Before R3229 any local branch, tag, stash or note made
the target fall back to a full ``.git`` archive, which dominates the release
payload (proxyip/PCB alone were ~1.7 GiB compressed).

Local branches that are reachable from ``origin`` can be fetched again by SHA.
Everything else that only exists locally (usually a user stash or an
experiment branch) is packed into a pre-indexed ``.pack``/``.idx`` pair under
the records section; the origin-side boundary commits are recorded so restore
can make history traversable.  Tags, notes and unknown ref namespaces still
force the full representation: there is no compatibility contract for
reconstructing them yet, and silently dropping them is worse than a larger
archive.

R3256：旧版写 ``git bundle``，恢复时要 ``git fetch <bundle>`` 现场解包
（proxyip 实测 30.9s）。bundle 内嵌的 pack 本来就是自包含的，缺的只是
索引；保存时用 ``git pack-objects`` 一次产出 ``.pack`` + ``.idx``，恢复
直接硬链接进 ``.git/objects/pack`` 即可，省掉整段 delta 解析。旧代仍
保留 bundle 读取路径。

The artifacts are written next to the target index (``workspace-snapshots/
target-bundles``) because records are applied before targets on restore.  The
records archive already carries the index, so the artifacts and the metadata
that describe them travel in the same generation and are verified together.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import tempfile
from pathlib import Path
from typing import Any

from .util import (
    SnapshotError,
    assert_safe_relpath,
    ensure_dir,
    fetch_blobless,
    git,
    git_text,
    log,
    run,
    sha256_file,
    warn,
)

BUNDLE_DIRNAME = "target-bundles"
STASH_SOURCE_REF = "refs/snapshot-restore/stash"
UNBORN_HEAD_REF = "refs/snapshot-restore/unborn"

_SHA_RE = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")


def _text(proc) -> str:
    return (proc.stderr or proc.stdout or b"").decode("utf-8", "replace").strip()


def _is_sha(value: str) -> bool:
    return bool(_SHA_RE.fullmatch(value))


def _ref_kind(name: str) -> str:
    if name.startswith("refs/heads/"):
        return "head"
    if name.startswith("refs/tags/"):
        return "tag"
    if name.startswith("refs/notes/"):
        return "note"
    if name.startswith("refs/remotes/"):
        return "remote"
    return "other"


def _origin_can_serve(repo_dir: Path, commit: str) -> bool:
    """Ask ``origin`` whether it can serve ``commit`` without writing anything.

    R3234（D6）：shallow clone 可能有多棵互不连通的 shallow 根。工作树停在
    某条旧分支上时，它的 HEAD 是这棵子图的边界，而 origin/main 的浅历史在
    另一棵子图里，`git branch -r --contains` 看不到两者之间的提交，于是
    「commit 是否在 origin」被误判为否，整个 400MB `.git` 被钉进目标包。

    `git fetch --dry-run --depth=1` 只向 upload-pack 询问 want 是否存在：
    GitHub 对不可达对象回 "not our ref"（rc=128），可服务时 rc=0
    （`--filter=tree:0` 让支持 partial clone 的服务器只发 commit 对象；
    不支持的服务器会告警后忽略）。

    R3259：这个探测现在会频繁触发，所以必须彻底隔离副作用。对具名 remote
    跑 `fetch --depth=1 --filter=tree:0` 即使 `--dry-run` 也会把
    `remote.origin.promisor` / `partialclonefilter` 写进目标 `.git/config`，
    并在目标 `.git/shallow` 留下探测的 commit；直接按 URL 传参也仍会写
    target 的 shallow。因此在临时 bare 仓库里按 origin URL + SHA 探测，
    目标仓库的 config/shallow/refs/objects 一个字节都不动。探测失败、无
    remote 或任何异常都保守返回 False（留在 bundle/全量路径）。
    """
    url = git_text(repo_dir, "remote", "get-url", "origin", timeout=15)
    if not url:
        return False
    try:
        with tempfile.TemporaryDirectory(prefix="snapshot-origin-probe-") as tmp:
            probe_dir = Path(tmp)
            init = git(probe_dir, "init", "--bare", "--quiet", timeout=20)
            if init.returncode != 0:
                warn(f"cannot init origin probe repo: {_text(init)[-300:]}")
                return False
            proc = git(
                probe_dir,
                "fetch",
                "--dry-run",
                "--depth=1",
                "--filter=tree:0",
                "--no-tags",
                url,
                commit,
                timeout=20,
            )
    except (OSError, SnapshotError) as exc:
        # An unreachable origin must keep the conservative full archive, not
        # abort the whole pre-pack index.
        warn(f"cannot probe origin for {commit[:12]}: {exc}")
        return False
    return proc.returncode == 0


def commit_on_remote(repo_dir: Path, commit: str) -> bool:
    """True when ``origin`` (the only remote slim restore fetches) has the commit.

    R3159（D6）：`git branch -r --contains` also lists `upstream` and any other
    remote.  A commit reachable only from a non-origin remote made the target
    look slim-safe, but restore fetches from the recorded origin URL and fell
    back to a synthetic local commit, silently replacing the real history.
    Only origin's remote-tracking refs prove restore can fetch it (or, for a
    disconnected shallow root, a direct upload-pack probe; R3234).

    R3259：slim 恢复只重建当前分支的 remote-tracking ref，额外分支的
    ``refs/remotes/origin/*`` 不会回来，所以本地包含判断失败并不等于
    commit 不在 origin。此时直接向 upload-pack 探测（``--dry-run`` 不写
    refs/objects）；可服务就按 origin 处理，避免把可重新取回的历史每轮
    打进 pack（proxyip 245MB / 16.8s 的根因）。探测失败/无远端仍返回
    False，保守地留在 bundle/全量路径。
    """
    if not commit or not _is_sha(commit):
        return False
    proc = git(repo_dir, "branch", "-r", "--contains", commit, timeout=30)
    text = (proc.stdout or b"").decode("utf-8", "replace")
    if any(
        line.strip().startswith("origin/")
        for line in text.splitlines()
        if line.strip()
    ):
        return True
    return _origin_can_serve(repo_dir, commit)


def _stash_entries(repo_dir: Path) -> list[dict[str, str]]:
    """Return refs/stash reflog entries, oldest first.

    ``refs/stash`` only points at the newest entry; older stashes live in the
    reflog.  Persisting just the ref would silently drop them, so the reflog is
    the source of truth here.  Stash messages are stored so restore can rebuild
    ``git stash list`` with ``git stash store -m``.
    """
    proc = git(repo_dir, "stash", "list", "--format=%H%x00%gs", timeout=30)
    if proc.returncode != 0:
        # An unreadable stash list must not look like "no stashes": a slim
        # archive would then drop the user's work without a trace.
        raise SnapshotError(f"cannot list stashes in {repo_dir}")
    entries: list[dict[str, str]] = []
    for raw in (proc.stdout or b"").decode("utf-8", "replace").splitlines():
        commit, sep, message = raw.partition("\0")
        if not sep or not _is_sha(commit):
            continue
        entries.append({"commit": commit, "message": message})
    entries.reverse()
    return entries


def ref_state(repo_dir: Path) -> dict[str, Any]:
    """Describe the refs that a slim restore has to reconstruct.

    Remote-tracking refs are included in the digest (they decide whether an
    extra branch counts as fetchable) but never recreated except for the
    current branch.  ``refs/stash`` is represented by the reflog entries, not
    the ref itself.
    """
    branch = git_text(repo_dir, "symbolic-ref", "--short", "HEAD", timeout=15)
    commit = git_text(repo_dir, "rev-parse", "HEAD", timeout=15)
    refs: list[dict[str, str]] = []
    proc = git(
        repo_dir,
        "for-each-ref",
        "--format=%(refname)%00%(objectname)%00%(objecttype)",
        timeout=30,
    )
    if proc.returncode != 0:
        # Enumerating refs is how the slim plan proves nothing is dropped.
        # Treat a failure as "cannot prove", never as "no refs".
        raise SnapshotError(f"cannot enumerate refs in {repo_dir}")
    for raw in (proc.stdout or b"").decode("utf-8", "replace").splitlines():
        name, sep1, rest = raw.partition("\0")
        sha, sep2, object_type = rest.partition("\0")
        if not (sep1 and sep2) or not name or name == "refs/stash":
            continue
        refs.append(
            {
                "name": name,
                "commit": sha,
                "kind": _ref_kind(name),
                "type": object_type,
            }
        )
    refs.sort(key=lambda item: item["name"])
    return {
        "branch": branch,
        "commit": commit,
        "refs": refs,
        "stashes": _stash_entries(repo_dir),
    }


def state_digest(state: dict[str, Any]) -> str:
    payload = json.dumps(
        state, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    )
    return hashlib.sha256(payload.encode("utf-8", "surrogateescape")).hexdigest()


def _bundle_label(name: str, nested_dir: str = "") -> str:
    if not nested_dir:
        return name
    digest = hashlib.sha256(nested_dir.encode("utf-8", "surrogateescape")).hexdigest()[:12]
    return f"{name}__nested-{digest}"


def bundle_label(name: str, nested_dir: str = "") -> str:
    """Public wrapper used by the index for deterministic bundle names."""
    return _bundle_label(name, nested_dir)


def _boundary(repo_dir: Path, revs: list[str]) -> list[str] | None:
    proc = git(
        repo_dir,
        "rev-list",
        "--boundary",
        *revs,
        "--not",
        "--remotes=origin",
        timeout=120,
    )
    if proc.returncode != 0:
        return None
    out: list[str] = []
    for raw in (proc.stdout or b"").decode("utf-8", "replace").splitlines():
        line = raw.strip()
        if line.startswith("-") and _is_sha(line[1:]):
            out.append(line[1:])
    return sorted(set(out))


def _git_path(repo_dir: Path, name: str) -> Path | None:
    proc = git(repo_dir, "rev-parse", "--git-path", name, timeout=15)
    if proc.returncode != 0:
        return None
    rel = _text(proc).strip()
    if not rel:
        return None
    path = Path(rel)
    return path if path.is_absolute() else repo_dir / path


def _shallow_commits(repo_dir: Path, revs: list[str]) -> list[str] | None:
    """Shallow boundary commits reachable from ``revs`` (R3229).

    ``git bundle create`` in a shallow clone writes commits whose parent is
    absent from the pack.  A normal destination traverses that parent during
    ``git fetch`` and aborts with "did not send all necessary objects" even
    though ``git bundle verify`` calls the bundle complete.  Record the
    boundary commits so restore can fetch them (depth=1) and mark them in
    ``.git/shallow`` before unbundling, reproducing the source's shallow state.
    """
    shallow_path = _git_path(repo_dir, "shallow")
    if shallow_path is None:
        return None
    try:
        shallow = {
            line.strip()
            for line in shallow_path.read_text(encoding="utf-8").splitlines()
            if _is_sha(line.strip())
        }
    except FileNotFoundError:
        return []
    except OSError:
        return None
    if not shallow:
        return []
    proc = git(repo_dir, "rev-list", *revs, timeout=120)
    if proc.returncode != 0:
        return None
    reachable = {
        line.strip() for line in _text(proc).splitlines() if _is_sha(line.strip())
    }
    return sorted(reachable & shallow)


def _pack_digest(stdout: bytes) -> str:
    for line in reversed((stdout or b"").decode("utf-8", "replace").splitlines()):
        value = line.strip()
        if _is_sha(value):
            return value
    return ""


def _cleanup_pack_prefix(prefix: Path) -> None:
    for child in prefix.parent.glob(f"{prefix.name}-*"):
        try:
            child.unlink()
        except OSError:
            pass


def _create_local_ref_pack(
    repo_dir: Path,
    bundle_dir: Path,
    label: str,
    revs: list[str],
) -> dict[str, Any] | None:
    """Write a self-contained pack + idx for local-only refs (R3256).

    ``git bundle create`` writes the same pack but throws the index away, so
    every restore pays 30.9s to resolve 85k deltas again (proxyip measured).
    The producer already pays the pack cost; ``pack-objects`` also writes the
    ``.idx`` in the same pass.  Restore can then link both files into
    ``.git/objects/pack`` without re-indexing.
    """
    ensure_dir(bundle_dir)
    prefix = bundle_dir / f".{label}.pack.tmp-{os.getpid()}"
    _cleanup_pack_prefix(prefix)
    # pack-objects' --revs parser does not accept --remotes=<name>; expand
    # the same exclusion set that `git bundle create --not --remotes=origin`
    # would compute.
    excludes = [
        f"^{name}"
        for name in git_text(
            repo_dir,
            "for-each-ref",
            "--format=%(refname)",
            "refs/remotes/origin",
            timeout=30,
        ).splitlines()
        if name
    ]
    payload = "\n".join([*revs, *excludes]) + "\n"
    try:
        proc = run(
            [
                "git",
                "-C",
                str(repo_dir),
                "-c",
                "pack.writeReverseIndex=false",
                "pack-objects",
                "--revs",
                "--non-empty",
                "--delta-base-offset",
                str(prefix),
            ],
            input_bytes=payload.encode("utf-8", "surrogateescape"),
            timeout=300,
        )
    except SnapshotError as exc:
        warn(f"cannot pack local refs for {repo_dir.name}: {exc}")
        _cleanup_pack_prefix(prefix)
        return None
    if proc.returncode != 0:
        warn(f"cannot pack local refs for {repo_dir.name}: {_text(proc)[-500:]}")
        _cleanup_pack_prefix(prefix)
        return None
    digest = _pack_digest(proc.stdout)
    if not digest:
        warn(f"local-ref pack for {repo_dir.name} printed no pack hash")
        _cleanup_pack_prefix(prefix)
        return None
    tmp_pack = bundle_dir / f"{prefix.name}-{digest}.pack"
    tmp_idx = bundle_dir / f"{prefix.name}-{digest}.idx"
    if not tmp_pack.is_file() or not tmp_idx.is_file():
        warn(f"local-ref pack for {repo_dir.name} is incomplete")
        _cleanup_pack_prefix(prefix)
        return None
    dest_pack = bundle_dir / f"{label}-{digest}.pack"
    dest_idx = bundle_dir / f"{label}-{digest}.idx"
    os.replace(tmp_pack, dest_pack)
    os.replace(tmp_idx, dest_idx)
    _cleanup_pack_prefix(prefix)
    return {
        "pack": f"{BUNDLE_DIRNAME}/{dest_pack.name}",
        "pack_sha256": sha256_file(dest_pack),
        "pack_bytes": dest_pack.stat().st_size,
        "pack_idx": f"{BUNDLE_DIRNAME}/{dest_idx.name}",
        "pack_idx_sha256": sha256_file(dest_idx),
        "pack_idx_bytes": dest_idx.stat().st_size,
    }


def _artifact_matches(bundle_dir: Path, rel: Any, want: Any) -> bool:
    """True when ``rel`` names a target-bundles artifact with the recorded sha."""
    if not isinstance(rel, str) or not isinstance(want, str) or not want:
        return False
    parts = Path(rel).parts
    if not parts or parts[0] != BUNDLE_DIRNAME or Path(rel).name in ("", ".", ".."):
        return False
    path = bundle_dir / Path(rel).name
    if not path.is_file():
        return False
    try:
        return sha256_file(path) == want
    except OSError:
        return False


def _reuse_local_ref_plan(
    bundle_dir: Path,
    prior: dict[str, Any] | None,
    current_source: str,
    commit: str,
    refs: list[dict[str, str]],
    stashes: list[dict[str, str]],
) -> dict[str, Any] | None:
    """Reuse the previous local-ref pack when the plan and bytes are unchanged.

    R3259：workflow 不再在快照前串行跑 save-workspace。恢复出的 index 只有
    上一代那么旧，但 mtime 必然超过 600s 的 fast-path 窗口，所以每个 run-end
    都会走 index_targets。若 refs 没变，重建 245MB 的 proxyip pack 纯属浪费；
    这里按完整 ref/stash 计划 + 产物 sha256 判定可复用。

    恢复端不会重建额外分支的 ``refs/remotes/origin/*``，因此不能比较包含
    remote refs 的 ``refs_digest``（restore 后必然不同）。``refs`` 里的
    ``source`` 已由 ``commit_on_remote`` 的 origin 探测给出，等价覆盖远端
    漂移；当前分支为 bundle 时再显式要求 commit 不变，因为该 commit 必须
    已在 pack 里。
    """
    if not isinstance(prior, dict):
        return None
    if str(prior.get("current_source") or "") != current_source:
        return None
    if current_source == "bundle" and str(prior.get("commit") or "") != commit:
        return None
    if prior.get("refs") != refs or prior.get("stashes") != stashes:
        return None
    pack = str(prior.get("pack") or "")
    idx = str(prior.get("pack_idx") or "")
    bundle = str(prior.get("bundle") or "")
    try:
        pack_bytes = int(prior.get("pack_bytes") or 0)
        idx_bytes = int(prior.get("pack_idx_bytes") or 0)
        bundle_bytes = int(prior.get("bundle_bytes") or 0)
    except (TypeError, ValueError):
        return None
    prereqs = prior.get("bundle_prereqs")
    shallow = prior.get("bundle_shallow")
    if not isinstance(prereqs, list) or not isinstance(shallow, list):
        return None
    if pack or idx:
        if not (
            _artifact_matches(bundle_dir, pack, prior.get("pack_sha256"))
            and _artifact_matches(bundle_dir, idx, prior.get("pack_idx_sha256"))
        ):
            return None
        reused: dict[str, Any] = {
            "pack": pack,
            "pack_sha256": str(prior.get("pack_sha256") or ""),
            "pack_bytes": pack_bytes,
            "pack_idx": idx,
            "pack_idx_sha256": str(prior.get("pack_idx_sha256") or ""),
            "pack_idx_bytes": idx_bytes,
        }
    elif bundle:
        if not _artifact_matches(bundle_dir, bundle, prior.get("bundle_sha256")):
            return None
        reused = {
            "bundle": bundle,
            "bundle_sha256": str(prior.get("bundle_sha256") or ""),
            "bundle_bytes": bundle_bytes,
        }
    else:
        return None
    reused["bundle_prereqs"] = [str(item) for item in prereqs]
    reused["bundle_shallow"] = [str(item) for item in shallow]
    return reused


def plan_refs(
    repo_dir: Path,
    bundle_dir: Path,
    label: str,
    *,
    allow_bundled_current: bool = False,
    prior: dict[str, Any] | None = None,
) -> dict[str, Any] | None:
    """Plan how a slim restore can rebuild this repository's refs.

    Returns ``None`` when the repository must stay in full mode (detached
    HEAD, a tag/note/unknown ref namespace, a missing origin remote, or a
    bundle that cannot be created/verified).  A nested repository may bundle
    its *current* branch (``.probe/pcb-data`` is one ahead of ``origin``);
    the top-level current branch must remain origin-reachable because restore
    uses it for the working checkout.

    ``prior`` is the previous index entry for this repository.  When its ref
    plan and local-ref artifacts still match, the pack is reused instead of
    rebuilding it (R3259).
    """
    try:
        state = ref_state(repo_dir)
    except SnapshotError as exc:
        warn(f"cannot plan local refs for {repo_dir.name}: {exc}")
        return None
    branch = str(state.get("branch") or "")
    commit = str(state.get("commit") or "")
    if not branch or not commit:
        return None

    refs: list[dict[str, str]] = []
    bundle_revs: list[str] = []
    current_ref = f"refs/heads/{branch}"
    for item in state.get("refs") or []:
        name = str(item.get("name") or "")
        sha = str(item.get("commit") or "")
        kind = str(item.get("kind") or "")
        if name == "refs/stash" or name.startswith("refs/remotes/"):
            continue
        if kind != "head":
            # Tags, notes and unknown ref namespaces have no reconstruction
            # contract yet.  Fail closed instead of dropping them.
            return None
        if name == current_ref:
            continue
        if not _is_sha(sha):
            return None
        source = "origin" if commit_on_remote(repo_dir, sha) else "bundle"
        refs.append({"name": name, "commit": sha, "source": source})
        if source == "bundle":
            bundle_revs.append(name)

    current_source = "origin" if commit_on_remote(repo_dir, commit) else "bundle"
    if current_source == "bundle":
        if not allow_bundled_current:
            return None
        bundle_revs.append(current_ref)

    stashes = list(state.get("stashes") or [])
    if stashes:
        # `refs/stash` gives the bundle a named ref fetch can ask for; the
        # individual reflog commits keep every older stash in the pack.
        bundle_revs.append("refs/stash")
        bundle_revs.extend(str(item.get("commit") or "") for item in stashes)

    # Keep the first occurrence; duplicate revs are harmless but make the
    # bundle header noisy and the boundary scan slower.
    bundle_revs = list(dict.fromkeys(bundle_revs))
    digest = state_digest(state)
    bundle: dict[str, Any] = {
        "pack": "",
        "pack_sha256": "",
        "pack_bytes": 0,
        "pack_idx": "",
        "pack_idx_sha256": "",
        "pack_idx_bytes": 0,
        # Legacy bundle fields stay in every new entry: restore keeps the old
        # reader for generations written before R3256, and the carry key must
        # see both shapes.
        "bundle": "",
        "bundle_sha256": "",
        "bundle_bytes": 0,
        "bundle_prereqs": [],
        "bundle_shallow": [],
    }
    if bundle_revs:
        reused = _reuse_local_ref_plan(
            bundle_dir, prior, current_source, commit, refs, stashes
        )
        if reused is not None:
            log(
                f"reuse local-ref pack {label}: "
                f"{reused.get('pack') or reused.get('bundle')} "
                f"({reused.get('pack_bytes') or reused.get('bundle_bytes')}B)"
            )
            bundle.update(reused)
        else:
            created = _create_local_ref_pack(repo_dir, bundle_dir, label, bundle_revs)
            if created is None:
                return None
            prereqs = _boundary(repo_dir, bundle_revs)
            if prereqs is None:
                warn(f"cannot compute prerequisites for {repo_dir.name} local-ref pack")
                return None
            shallow = _shallow_commits(repo_dir, bundle_revs)
            if shallow is None:
                warn(f"cannot compute shallow boundaries for {repo_dir.name} local-ref pack")
                return None
            created["bundle_prereqs"] = prereqs
            created["bundle_shallow"] = shallow
            bundle.update(created)

    return {
        "commit": commit,
        "current_source": current_source,
        "refs": refs,
        "stashes": stashes,
        "refs_digest": digest,
        **bundle,
    }


def resolve_bundle(root: Path, rel: str) -> Path:
    """Resolve a bundle path recorded in the index and keep it under root."""
    assert_safe_relpath(rel)
    parts = Path(rel).parts
    if not parts or parts[0] != BUNDLE_DIRNAME:
        raise SnapshotError(f"unsafe local-ref bundle path: {rel!r}")
    return root / rel


def _has_commit(repo_dir: Path, commit: str) -> bool:
    if not _is_sha(commit):
        return False
    proc = git(repo_dir, "cat-file", "-e", f"{commit}^{{commit}}", timeout=15)
    return proc.returncode == 0


def _mark_shallow(repo_dir: Path, commits: list[str]) -> None:
    """Record shallow boundaries before unbundling (R3229).

    A depth=1 fetch already writes its commit to ``.git/shallow``, but a
    boundary that was present for another reason still needs the mark;
    otherwise ``git fetch <bundle>`` traverses its missing parents.
    """
    path = _git_path(repo_dir, "shallow")
    if path is None:
        raise SnapshotError("slim restore: cannot locate .git/shallow")
    try:
        existing = {
            line.strip()
            for line in path.read_text(encoding="utf-8").splitlines()
            if line.strip()
        }
    except FileNotFoundError:
        existing = set()
    except OSError as exc:
        raise SnapshotError(f"slim restore: cannot read .git/shallow: {exc}")
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(
            "\n".join(sorted(existing | set(commits))) + "\n", encoding="utf-8"
        )
    except OSError as exc:
        raise SnapshotError(f"slim restore: cannot write .git/shallow: {exc}")


def _fetch_shas(repo_dir: Path, shas: list[str]) -> None:
    if not shas:
        return
    # R3247：额外本地分支/前置提交同样只需要 commit/tree；完整 blob 已在
    # 工作树里。proxyip 的两个 origin 分支每个全量取要 ~7s，filter 后 <0.2s。
    proc = fetch_blobless(
        repo_dir,
        "-q",
        "--no-tags",
        "--depth=1",
        "origin",
        *shas,
        timeout=180,
    )
    if proc.returncode == 0:
        return
    failures: list[str] = []
    for sha in shas:
        if _has_commit(repo_dir, sha):
            continue
        one = fetch_blobless(
            repo_dir,
            "-q",
            "--no-tags",
            "--depth=1",
            "origin",
            sha,
            timeout=120,
        )
        if one.returncode != 0 and not _has_commit(repo_dir, sha):
            failures.append(sha)
    if failures:
        raise SnapshotError(
            "slim restore: cannot fetch local-ref prerequisites from origin: "
            + ", ".join(sha[:12] for sha in failures[:6])
        )


def _valid_refname(repo_dir: Path, name: str) -> bool:
    if not name.startswith(("refs/heads/", "refs/tags/", "refs/notes/")):
        return False
    if "\0" in name or ".." in name:
        return False
    proc = git(repo_dir, "check-ref-format", name, timeout=10)
    return proc.returncode == 0


def _resolve_local_ref_artifact(root: Path, rel: str, what: str) -> Path:
    assert_safe_relpath(rel)
    parts = Path(rel).parts
    if not parts or parts[0] != BUNDLE_DIRNAME:
        raise SnapshotError(f"unsafe local-ref {what} path: {rel!r}")
    return root / rel


def _artifact_hash(path: Path) -> str:
    match = re.search(r"-([0-9a-f]{40}|[0-9a-f]{64})\.(?:pack|idx)$", path.name)
    return match.group(1) if match else ""


def _trailer_hex(path: Path, size: int, offset: int = 0) -> str:
    with open(path, "rb") as fh:
        fh.seek(-size - offset, os.SEEK_END)
        return fh.read(size).hex()


def _install_local_ref_pack(
    repo_dir: Path, info: dict[str, Any], artifact_root: Path
) -> None:
    """Install a producer-built pack + idx into the restored repository.

    R3256：bundle 内嵌的 pack 本来就是自包含的，缺的只是索引。恢复不再
    `git fetch <bundle>` 现场解析 8.5 万个 delta（proxyip 30.9s），而是校验
    两个产物的 sha256、pack/idx 彼此的校验和，再硬链接进 objects/pack。
    传输完整性由保存端计算的 sha256 保证，这里额外确认文件名哈希、pack
    trailer 与 idx 里的 pack 校验和一致，防止错配的 idx 被静默使用。
    """
    pack_rel = str(info.get("pack") or "")
    idx_rel = str(info.get("pack_idx") or "")
    if not pack_rel or not idx_rel:
        raise SnapshotError("slim restore: local-ref pack is missing its index")
    pack = _resolve_local_ref_artifact(artifact_root, pack_rel, "pack")
    idx = _resolve_local_ref_artifact(artifact_root, idx_rel, "pack index")
    for path, rel, want in (
        (pack, pack_rel, str(info.get("pack_sha256") or "")),
        (idx, idx_rel, str(info.get("pack_idx_sha256") or "")),
    ):
        if not path.is_file():
            raise SnapshotError(f"slim restore: local-ref pack artifact is missing: {rel}")
        if not want:
            raise SnapshotError(f"slim restore: local-ref pack has no checksum: {rel}")
        if sha256_file(path) != want:
            raise SnapshotError(f"slim restore: local-ref pack checksum mismatch: {rel}")
    digest = _artifact_hash(pack)
    if not digest or _artifact_hash(idx) != digest or not _is_sha(digest):
        raise SnapshotError("slim restore: local-ref pack/index names disagree")
    raw = len(digest) // 2
    if _trailer_hex(pack, raw) != digest:
        raise SnapshotError("slim restore: local-ref pack trailer mismatch")
    if _trailer_hex(idx, raw, offset=raw) != digest:
        raise SnapshotError("slim restore: local-ref pack index points at another pack")
    dest_dir = _git_path(repo_dir, "objects/pack")
    if dest_dir is None:
        raise SnapshotError("slim restore: cannot locate .git/objects/pack")
    ensure_dir(dest_dir)
    for src, ext in ((pack, ".pack"), (idx, ".idx")):
        dest = dest_dir / f"pack-{digest}{ext}"
        if dest.exists():
            if dest.stat().st_size != src.stat().st_size:
                raise SnapshotError(f"slim restore: conflicting pack file: {dest.name}")
            continue
        try:
            os.link(src, dest)
        except OSError:
            try:
                shutil.copyfile(src, dest)
            except OSError as exc:
                raise SnapshotError(
                    f"slim restore: cannot install local-ref pack {dest.name}: {exc}"
                )


def _bundle_refspecs(
    info: dict[str, Any], current_branch: str, current_source: str
) -> list[str]:
    specs: list[str] = []
    for item in info.get("refs") or []:
        if not isinstance(item, dict):
            continue
        if str(item.get("source") or "") != "bundle":
            continue
        name = str(item.get("name") or "")
        specs.append(f"+{name}:{name}")
    if current_source == "bundle":
        specs.append(f"+refs/heads/{current_branch}:refs/heads/{current_branch}")
    if info.get("stashes"):
        specs.append(f"+refs/stash:{STASH_SOURCE_REF}")
    return specs


def restore_refs(
    repo_dir: Path,
    info: dict[str, Any],
    bundle_root: Path,
    *,
    current_branch: str = "",
    current_source: str = "",
) -> None:
    """Recreate extra refs and stashes recorded by :func:`plan_refs`.

    Legacy entries (before R3229) simply have no ``refs``/``stashes``/bundle
    fields; the call is then a no-op and the old rebuild path is unchanged.
    Missing or corrupt bundles fail closed: a slim archive has no ``.git`` to
    fall back to, and silently dropping a user stash would be data loss.
    """
    refs = [item for item in (info.get("refs") or []) if isinstance(item, dict)]
    stashes = [item for item in (info.get("stashes") or []) if isinstance(item, dict)]
    pack_rel = str(info.get("pack") or "")
    idx_rel = str(info.get("pack_idx") or "")
    bundle_rel = str(info.get("bundle") or "")
    artifact_rel = pack_rel or bundle_rel
    if not refs and not stashes and not artifact_rel:
        return

    if current_source not in ("", "origin", "bundle"):
        raise SnapshotError(f"slim restore: unknown current source {current_source!r}")
    if current_source == "bundle" and not current_branch:
        raise SnapshotError("slim restore: bundled current branch has no branch name")
    if bool(pack_rel) != bool(idx_rel):
        raise SnapshotError("slim restore: local-ref pack is missing its index")
    if pack_rel and bundle_rel:
        raise SnapshotError("slim restore: local refs record both a pack and a bundle")
    if (stashes or current_source == "bundle") and not artifact_rel:
        raise SnapshotError("slim restore: rebuilt refs reference a missing local-ref artifact")

    for item in refs:
        name = str(item.get("name") or "")
        sha = str(item.get("commit") or "")
        source = str(item.get("source") or "")
        if not _valid_refname(repo_dir, name):
            raise SnapshotError(f"slim restore: unsafe local ref {name!r}")
        if not _is_sha(sha):
            raise SnapshotError(f"slim restore: invalid commit for {name!r}")
        if source not in ("origin", "bundle"):
            raise SnapshotError(f"slim restore: unknown source for local ref {name!r}")
        if source == "bundle" and not artifact_rel:
            raise SnapshotError(f"slim restore: bundled ref {name!r} has no local-ref artifact")

    for item in stashes:
        sha = str(item.get("commit") or "")
        if not _is_sha(sha):
            raise SnapshotError(f"slim restore: invalid stash commit {sha!r}")
        if "\0" in str(item.get("message") or ""):
            raise SnapshotError("slim restore: invalid stash message")

    prereqs = [str(raw or "") for raw in info.get("bundle_prereqs") or []]
    for sha in prereqs:
        if not _is_sha(sha):
            raise SnapshotError(f"slim restore: invalid bundle prerequisite {sha!r}")

    shallow = [str(raw or "") for raw in info.get("bundle_shallow") or []]
    for sha in shallow:
        if not _is_sha(sha):
            raise SnapshotError(f"slim restore: invalid bundle shallow boundary {sha!r}")
    if shallow and not artifact_rel:
        raise SnapshotError("slim restore: shallow boundaries recorded without a local-ref artifact")

    missing: list[str] = []
    for item in refs:
        if str(item.get("source") or "") == "origin":
            sha = str(item.get("commit") or "")
            if not _has_commit(repo_dir, sha):
                missing.append(sha)
    # R3233: shallow boundaries are commits whose *parents* the bundle omits;
    # the boundary commit itself is in the bundle pack.  Marking them in
    # .git/shallow before unbundling is what stops git from traversing the
    # missing parent, and marking does not require the object to exist yet.
    # Fetching every boundary from origin first cost 20s per generation for
    # proxyip/.probe/pcb-data even though the bundle already carried it.
    for sha in prereqs:
        if not _has_commit(repo_dir, sha):
            missing.append(sha)
    missing = list(dict.fromkeys(missing))
    if missing:
        _fetch_shas(repo_dir, missing)

    if shallow:
        _mark_shallow(repo_dir, shallow)

    if pack_rel:
        _install_local_ref_pack(repo_dir, info, bundle_root)
        if current_source == "bundle":
            target_ref = f"refs/heads/{current_branch}"
            commit = str(info.get("commit") or "")
            if not _valid_refname(repo_dir, target_ref):
                raise SnapshotError(
                    f"slim restore: unsafe bundled current branch {current_branch!r}"
                )
            if not _is_sha(commit):
                raise SnapshotError("slim restore: bundled current commit is invalid")
            proc = git(repo_dir, "update-ref", target_ref, commit, timeout=15)
            if proc.returncode != 0:
                raise SnapshotError(
                    f"slim restore: cannot restore current branch {current_branch!r}: "
                    f"{_text(proc)[-300:]}"
                )
    elif bundle_rel:
        bundle = resolve_bundle(bundle_root, bundle_rel)
        if not bundle.is_file():
            raise SnapshotError(f"slim restore: local-ref bundle is missing: {bundle_rel}")
        want = str(info.get("bundle_sha256") or "")
        if not want:
            raise SnapshotError(f"slim restore: local-ref bundle has no checksum: {bundle_rel}")
        if sha256_file(bundle) != want:
            raise SnapshotError(f"slim restore: local-ref bundle checksum mismatch: {bundle_rel}")
        specs = _bundle_refspecs(info, current_branch, current_source)
        if not specs:
            raise SnapshotError(
                f"slim restore: local-ref bundle records no refs: {bundle_rel}"
            )
        # `git fetch` refuses to update the checked-out branch, and a fresh
        # `git init` points HEAD at the default branch even before it exists.
        if current_source == "bundle":
            git(repo_dir, "symbolic-ref", "HEAD", UNBORN_HEAD_REF, timeout=15)
        proc = git(
            repo_dir,
            "fetch",
            "--no-tags",
            str(bundle),
            *specs,
            timeout=300,
        )
        if proc.returncode != 0 and shallow:
            # A bundle produced by an older planner may omit the boundary
            # object.  Recover it from origin and retry once; the common path
            # never reaches this branch because the boundary is in the pack.
            gone = [sha for sha in shallow if not _has_commit(repo_dir, sha)]
            if gone:
                _fetch_shas(repo_dir, gone)
                _mark_shallow(repo_dir, shallow)
                proc = git(
                    repo_dir,
                    "fetch",
                    "--no-tags",
                    str(bundle),
                    *specs,
                    timeout=300,
                )
        if proc.returncode != 0:
            raise SnapshotError(
                f"slim restore: cannot unbundle local refs ({bundle_rel}): {_text(proc)[-500:]}"
            )

    if shallow:
        # The boundary objects normally arrive with the bundle.  If a bundle
        # really omitted one, fall back to an origin fetch; restore still fails
        # closed when the boundary cannot be materialised.
        gone = [sha for sha in shallow if not _has_commit(repo_dir, sha)]
        if gone:
            _fetch_shas(repo_dir, gone)
            _mark_shallow(repo_dir, shallow)
            gone = [sha for sha in shallow if not _has_commit(repo_dir, sha)]
        if gone:
            raise SnapshotError(
                f"slim restore: shallow boundary is missing: {gone[0][:12]}"
            )

    for item in refs:
        name = str(item.get("name") or "")
        sha = str(item.get("commit") or "")
        if not _has_commit(repo_dir, sha):
            raise SnapshotError(f"slim restore: local ref object is missing: {name}")
        proc = git(repo_dir, "update-ref", name, sha, timeout=15)
        if proc.returncode != 0:
            raise SnapshotError(
                f"slim restore: cannot restore ref {name!r}: {_text(proc)[-300:]}"
            )

    if current_source == "bundle" and not _has_commit(repo_dir, str(info.get("commit") or "")):
        raise SnapshotError(
            f"slim restore: bundled current commit is missing: {str(info.get('commit') or '')[:12]}"
        )

    for item in stashes:
        sha = str(item.get("commit") or "")
        message = str(item.get("message") or "")
        if not _has_commit(repo_dir, sha):
            raise SnapshotError(f"slim restore: local stash object is missing: {sha[:12]}")
        proc = git(repo_dir, "stash", "store", "-m", message, sha, timeout=30)
        if proc.returncode != 0:
            raise SnapshotError(
                f"slim restore: cannot restore stash {sha[:12]}: {_text(proc)[-300:]}"
            )

    if stashes:
        git(repo_dir, "update-ref", "-d", STASH_SOURCE_REF, timeout=15)
