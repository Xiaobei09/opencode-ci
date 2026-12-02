#!/usr/bin/env bash
# R2763（运营者：「继续」后确认执行）— pin native snapshot objects.
#
# 背景：~/.local/share/opencode/snapshot/<project>/<worktree>/ 是 native
# snapshot 的 gitdir。会话消息里的 snapshot.start/end 记录的是 **tree** 哈希
# （git write-tree 的结果，不是 commit），而 gitdir 的 refs/ 通常是空的（跨
# run 还原后只剩 objects）。没有 ref 指向的 tree 不可达，一旦 opencode/宿主对
# 该 gitdir 跑 `git gc`，文件历史就会被剪掉（实测：当前仓库 518 个引用对象中
# 21 个已缺失）。
#
# 本脚本只做一件事：把 DB 里仍然被引用的 tree（以及历史版本可能出现的 commit）
# 挂到 refs/opencode/<hash>，让它们及其子对象可达。git 允许 ref 直接指向 tree，
# gc 会按普通可达性保留。只增 ref，不删对象、不改工作区、不碰 opencode 自己
# 的 ref。重复运行是幂等的；对象已缺失的 hash 直接跳过。任何失败都只告警，
# 不影响启动。
#
# R2764（启动时序）：restore-env 与 restore-targets 是**并行**的，探测时快照
# gitdir 的 objects/info/alternates 可能指向还没还原出来的工作区 .git/objects。
# git 遇到 broken alternate 会直接 fatal，整库一个对象都 probe 不到。因此：
#   · 探测用临时拼的 gitdir，只软链快照自己的 objects（跳过 info/ ⇒ 不读
#     alternates），快照对象本来就在自己的 pack/loose 里；
#   · ref 直接原子写入 refs/opencode/<hash>（update-ref 同样会加载 alternates，
#     启动时序下会失败），这是本脚本独占的命名空间，格式与 git 完全一致。
#
# R3220（D9）：每个 gitdir 记录「已处理到哪个 rowid」（opencode-pins.json，随
# env 快照一起还原）。存量已 pin 时只做一次 count/max(rowid) 查询（~0.01s），
# 不再每轮对 1.2GB 的 session_message 做 LIKE 全表扫描（实测 5.4s），也不再
# 把 1000+ 个历史 tree 重新 cat-file 一遍。gitdir 新增、refs 数量倒退、DB 行数
# 减少（回滚/压缩）时自动回退到全量扫描，正确性不依赖标记文件。
set -uo pipefail
SNAP_ROOT="${SNAP_ROOT:-$HOME/.local/share/opencode/snapshot}"
DB="${DB:-$HOME/.local/share/opencode/opencode.db}"
[ -d "$SNAP_ROOT" ] || exit 0
[ -s "$DB" ] || exit 0
command -v git >/dev/null 2>&1 || exit 0
command -v python3 >/dev/null 2>&1 || exit 0
SNAP_ROOT="$SNAP_ROOT" DB="$DB" python3 - <<'PY'
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile

root = os.environ["SNAP_ROOT"]
db = os.environ["DB"]
MARKER = "opencode-pins.json"


def snapshot_hashes(data):
    try:
        msg = json.loads(data)
    except Exception:  # noqa: BLE001 - malformed historical row
        return set()
    snap = msg.get("snapshot") or {}
    values = set()
    for key in ("start", "end"):
        value = snap.get(key)
        if isinstance(value, str):
            low = value.lower()
            if len(low) == 40 and all(ch in "0123456789abcdef" for ch in low):
                values.add(low)
    return values


try:
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=10)
    # count/max(rowid) is index-only; unlike the LIKE scan below it does not
    # read the 1.2GB message bodies.  rowid grows with insertion, so it is a
    # safer cursor than wall-clock time under clock skew.
    total_count, total_max = con.execute(
        "select count(*), coalesce(max(rowid), 0) from session_message"
    ).fetchone()
    total_count = int(total_count or 0)
    total_max = int(total_max or 0)
except Exception as exc:  # noqa: BLE001 - restore must never fail because of this helper
    print(f"::warning::snapshot pins: DB read failed: {exc}")
    sys.exit(0)


def _read_refs(gdir):
    """Return pinned ref hashes from loose files and packed-refs.

    ``git pack-refs`` (run by a host gc) moves refs/opencode/<hash> into
    packed-refs and deletes the loose file.  Counting only loose files would
    make the marker look pruned and trigger the full replay it is meant to
    avoid; the objects are equally reachable either way.
    """
    ref_dir = os.path.join(gdir, "refs", "opencode")
    try:
        existing = {
            name
            for name in os.listdir(ref_dir)
            if len(name) == 40 and all(ch in "0123456789abcdef" for ch in name.lower())
        }
    except OSError:
        existing = set()
    try:
        with open(os.path.join(gdir, "packed-refs"), "r", encoding="ascii", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if not line or line.startswith("#") or line.startswith("^"):
                    continue
                sha, _, ref = line.partition(" ")
                if not ref.startswith("refs/opencode/"):
                    continue
                name = ref.rsplit("/", 1)[-1]
                if len(name) == 40 and all(ch in "0123456789abcdef" for ch in name.lower()):
                    existing.add(name)
    except OSError:
        pass
    return existing


def read_marker(gdir):
    path = os.path.join(gdir, MARKER)
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict) or data.get("version") != 1:
        return None
    try:
        return {
            "max_rowid": int(data.get("max_rowid") or 0),
            "count": int(data.get("count") or 0),
            "refs": int(data.get("refs") or 0),
        }
    except (TypeError, ValueError):
        return None


def write_marker(gdir, ref_count):
    path = os.path.join(gdir, MARKER)
    tmp = f"{path}.tmp{os.getpid()}"
    try:
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(
                {
                    "version": 1,
                    "max_rowid": total_max,
                    "count": total_count,
                    "refs": ref_count,
                },
                fh,
                sort_keys=True,
            )
        os.replace(tmp, path)
    except OSError as exc:
        print(f"::warning::snapshot pins: {gdir}: marker write failed: {exc}")
        try:
            os.unlink(tmp)
        except OSError:
            pass


gitdirs = []
for project in sorted(os.listdir(root)):
    pdir = os.path.join(root, project)
    if not os.path.isdir(pdir):
        continue
    for worktree in sorted(os.listdir(pdir)):
        gdir = os.path.join(pdir, worktree)
        if os.path.isdir(os.path.join(gdir, "objects")) and os.path.isfile(os.path.join(gdir, "HEAD")):
            gitdirs.append(gdir)

pending = []
for gdir in gitdirs:
    existing = _read_refs(gdir)
    marker = read_marker(gdir)
    if (
        marker is not None
        and marker["max_rowid"] == total_max
        and marker["count"] == total_count
        and len(existing) >= marker["refs"]
    ):
        # No new rows and no refs disappeared since the last boot.
        continue
    pending.append((gdir, existing, marker))
if not pending:
    con.close()
    sys.exit(0)

# A gitdir without a usable marker needs the full history.  A marker whose
# refs/count moved backwards cannot prove the older rows are still covered
# either (refs pruned, DB rolled back, rows compacted away), so replay them.
needs_full = any(
    m is None
    or total_max < m["max_rowid"]
    or total_count < m["count"]
    or len(existing) < m["refs"]
    for _, existing, m in pending
)
start = -1 if needs_full else min((m["max_rowid"] if m else -1) for _, _, m in pending)
try:
    rows = con.execute(
        "select rowid, data from session_message "
        "where rowid > ? and data like '%\"snapshot\"%'",
        (start,),
    ).fetchall()
finally:
    try:
        con.close()
    except Exception:  # noqa: BLE001
        pass

parsed = []
for rowid, data in rows:
    values = snapshot_hashes(data)
    if values:
        parsed.append((int(rowid), values))

pinned = 0
for gdir, existing, marker in pending:
    limit = -1 if (marker is None or needs_full) else marker["max_rowid"]
    hashes = set()
    for rowid, values in parsed:
        if rowid > limit:
            hashes.update(values)
    if not hashes:
        write_marker(gdir, len(existing))
        continue
    ordered = sorted(hashes - existing)
    if not ordered:
        write_marker(gdir, len(existing))
        continue
    # R2764（启动时序）：restore-env 与 restore-targets 并行，探测时工作区的
    # .git/objects 可能还不存在，而快照 gitdir 的 objects/info/alternates 正
    # 指向它。broken alternate 会让 `git --git-dir=<gdir> cat-file` 整库报错
    # （fatal: Invalid path），一个对象都 pin 不上。这里临时拼一个**只含
    # 自身 objects** 的 gitdir（info/ 跳过 ⇒ 不读 alternates）来探测；快照
    # 对象本来就在自己的 pack/loose 里。
    probe_dir = tempfile.mkdtemp(prefix="snapshot-pin-")
    try:
        obj_dir = os.path.join(probe_dir, "objects")
        os.makedirs(obj_dir)
        os.makedirs(os.path.join(probe_dir, "refs"))
        # Git requires HEAD/refs/objects to treat --git-dir as a repository;
        # refs themselves are not needed for cat-file.
        with open(os.path.join(probe_dir, "HEAD"), "w", encoding="ascii") as fh:
            fh.write("ref: refs/heads/master\n")
        own = os.path.join(gdir, "objects")
        for entry in os.listdir(own):
            if entry == "info":
                continue
            os.symlink(os.path.join(own, entry), os.path.join(obj_dir, entry))
        probe = subprocess.run(
            ["git", "--git-dir", probe_dir, "cat-file", "--batch-check=%(objectname) %(objecttype)"],
            input="\n".join(ordered) + "\n",
            capture_output=True,
            text=True,
            timeout=120,
        )
    except Exception as exc:  # noqa: BLE001
        print(f"::warning::snapshot pins: {gdir}: cat-file failed: {exc}")
        continue
    finally:
        shutil.rmtree(probe_dir, ignore_errors=True)
    if probe.returncode != 0:
        print(f"::warning::snapshot pins: {gdir}: cat-file rc={probe.returncode}: {probe.stderr.strip()[:200]}")
        continue
    present = []
    for line in probe.stdout.splitlines():
        parts = line.split()
        # native snapshot 的值是 tree；兼容早期/未来可能写入的 commit。
        if len(parts) == 2 and parts[1] in ("tree", "commit"):
            present.append(parts[0])
    if not present:
        write_marker(gdir, len(existing))
        continue
    # 直接原子写 refs/opencode/<hash>：update-ref 也会加载 alternates，同样会
    # 在启动时序下失败。refs/opencode 是本脚本独占的命名空间，写 loose ref
    # 与 git 自身格式一致；gc/pack-refs 之后仍按普通可达性保留。
    ref_dir = os.path.join(gdir, "refs", "opencode")
    try:
        os.makedirs(ref_dir, exist_ok=True)
        for h in present:
            ref = os.path.join(ref_dir, h)
            content = h + "\n"
            try:
                with open(ref, "r", encoding="ascii") as fh:
                    if fh.read() == content:
                        continue
            except OSError:
                pass
            tmp_ref = ref + f".tmp{os.getpid()}"
            with open(tmp_ref, "w", encoding="ascii") as fh:
                fh.write(content)
            os.replace(tmp_ref, ref)
    except Exception as exc:  # noqa: BLE001
        print(f"::warning::snapshot pins: {gdir}: write refs failed: {exc}")
        continue
    pinned += len(present)
    label = os.path.relpath(gdir, root)
    print(f"snapshot pins: {label} += {len(present)} new ref(s)")
    write_marker(gdir, len(existing) + len(present))
print(f"snapshot pins: {pinned} new ref(s) across {len(pending)} gitdir(s), {total_count} message(s) in DB")
PY
