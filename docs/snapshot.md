# Snapshot v3: environment and workspace persistence

This document describes the snapshot system used by `.github/workflows/iterate.yml`
to carry `$HOME`, the OpenCode session database, CI records and target worktrees
between GitHub Actions runs.

The implementation lives in:

```
.github/scripts/snapshotctl.py          CLI / orchestration
.github/scripts/snapshot/config.py      environment variables and paths
.github/scripts/snapshot/capture.py     build a generation from the live filesystem
.github/scripts/snapshot/manifest.py    schema validation and invariants
.github/scripts/snapshot/pack.py        tar/split/SQLite/rsync primitives
.github/scripts/snapshot/store.py       GitHub Release transport (immutable objects)
.github/scripts/snapshot/restore.py     source selection, verification, atomic apply
.github/scripts/snapshot/envsync.py     live env-sync branch adapter + seed cache
.github/scripts/snapshot/retention.py   per-run archive retention (repo bundles)
.github/scripts/snapshot/targets_index.py  target indexing and fingerprints
.github/scripts/snapshot/target_refs.py local Git refs/stash bundle plan + restore
.github/scripts/snapshot/util.py        process, filesystem and GitHub helpers
```

The historical shell entry points are thin wrappers:

| Entry point | Purpose |
| --- | --- |
| `snapshot-environment.sh` | create and publish one generation (run end) |
| `restore-env.sh` | restore `$HOME`, then run `restore-env-bootstrap.sh` |
| `restore-targets.sh` | restore records and target workspaces |
| `save-workspace-snapshots.sh` | index target worktrees / refresh fingerprints |
| `restore-env-bootstrap.sh` | repository code + registry post-restore bootstrap |

No third-party Python packages are required. The only runtime tools are `python3`
(3.11+; CI uses 3.14), `git`, `gh`, `tar`, `split`, `rsync` and a compressor
(`zstd`, `pigz` or `gzip`; plain tar is the final fallback).

---

## 1. Guarantees

1. **A reader never sees a half-written generation.** Every object name is
   generation-scoped and the manifest (`snapshot.<generation>.json`) is uploaded
   last. A cancelled upload leaves only unreferenced objects.
2. **Nothing is applied before it is verified.** Every downloaded object is
   checked for exact size and SHA-256. The SQLite database is checked with
   `PRAGMA quick_check` before it can replace a live database.
3. **A live database is never copied by `rsync`.** It is installed by a dedicated
   atomic helper that moves stale `-wal`/`-shm`/`-journal` aside and journals
   the operation so a crash is recoverable.
4. **Target workspaces change atomically.** Each workspace is moved to a backup,
   replaced by rename(2), verified, and rolled back on failure. Records are
   applied before workspaces and rolled back if the workspace swap fails.
5. **A stale release cannot silently overwrite a fresh env-sync branch.** The
   freshness guard fails closed unless the operator sets
   `ENV_ALLOW_STALE_RELEASE=1`.
6. **The live env-sync branch remains the freshest source.** A release is a
   fallback, not the primary source, and the branch push is best effort.

---

## 2. Object model

A generation id looks like:

```
20261124T102402Z-r4242-a1-24018e
```

It contains the UTC timestamp, GitHub run id, run attempt and a random token.
Objects are named:

```
g<generation>.<section>.<NNN>.<suffix>
snapshot.<generation>.json          # manifest, uploaded last
```

Sections:

| Section | Contents |
| --- | --- |
| `env` | `$HOME` tar (excluding caches, secrets, `work/` and the DB) |
| `env_db` | compressed SQLite backup of `opencode.db` |
| `targets` | target worktrees (slim or full) |
| `records` | `workspace-snapshots/`, `state/`, `tasks/`, `sessions/`, `loop-state.md` |

A section is one of:

* `packed` — objects were built in this generation.
* `carried` — the generation reuses objects from `carried_from` (the original
  packing generation, not necessarily the immediately previous one).
* `branch` — provenance only; the env-sync branch is the source and there are no
  objects.

Object names are immutable. Two runs can never overwrite each other's bytes, so
the old "new page + old `meta.json`" torn-package failure is structurally
impossible.

### Manifest validation

`Manifest.from_dict` rejects:

* an unknown schema, generation or timestamp;
* a section with an unknown state, empty parts, or a byte total that does not
  equal the sum of its parts;
* unsafe part names, bad SHA-256 values, mixed suffixes or out-of-order indices;
* parts whose embedded generation/section does not match the manifest;
* `env` without `env_db` (unless the env is branch-sourced);
* non-object `run`, `sources` or `notes` metadata.

Readers treat an unreadable manifest as "skip this generation"; they do not
abort the whole restore. The next valid generation is tried.

---

## 3. Creating a generation

`snapshot-environment.sh` invokes `snapshotctl.py snapshot`.

### 3.1 Preflight

1. Verify the release repository is private (unless
   `ENV_SNAPSHOT_ALLOW_PUBLIC=1`). Publishing `$HOME`/chat data to a public repo
   is refused.
2. Check required tools (`gh`, `git`, `tar`, `split`).
3. Check free space for the build directory.
4. Checkpoint the live SQLite WAL when possible (`wal_checkpoint(TRUNCATE)`).
5. Stop leftover `opencode` / `opencode-pty` processes (R3226). The run-end
   snapshot assumes the bridge has exited. A finished step can leave the
   daemon running; its interval env-sync would add a branch commit after the
   run-end push (making the freshly packed release look stale to the next
   restore) and its writes during capture would mix two moments of `$HOME`.
   The post-OpenCode phase calls this first, before rollover-claim recovery and
   request writing, so nothing can consume a request written for the successor;
   the snapshot preflight repeats it as a no-op. A push already in flight is
   allowed to finish and release the env-sync lock; if its child died with the
   daemon, the orphaned lock is removed so the run-end push is not rejected with
   `rc=75`. A normal round has nothing to stop.

A missing tool or insufficient disk space fails immediately, before a large
upload or restore begins.

### 3.2 Env-sync branch push

The bridge's own `opencode/config/scripts/env-sync.sh` is run with
`ENV_SYNC_WHY=run-end`, `ENV_SYNC_WAIT_LOCK=1` and a bounded timeout. Two
attempts are made. Exit code 75 means the bridge holds the lock; it is retried.

On success, `$RUNNER_TEMP/snapshot-env.durable` is written. The rollover relay
waits for this marker. On failure, the run continues: it carries a fresh
previous env when possible and refreshes `env_db` from `$HOME`, so the release
fallback still has the current session database.

The push is best effort: a missing script, a timeout or a non-zero exit is logged
and does not abort the release capture.

### 3.3 Environment section

The decision is made by `SNAPSHOT_ENV_FULL_CAPTURE`:

| Value | Behaviour |
| --- | --- |
| `auto` (default) | carry the previous env while it is younger than `SNAPSHOT_ENV_PACK_INTERVAL_HOURS` (default 12h); a failed branch push still refreshes `env_db` from `$HOME`, and a stale or missing package is fully repacked |
| `always` | always pack a fresh env |
| `never` | carry when a complete previous env exists; pack only when there is no usable previous env |

When the run-end env-sync cannot take the bridge lock, the branch push is only
delayed: under `auto`, a previous env package inside the carry window is reused,
while `env_db` is still repacked from `$HOME` so the release fallback has the
current session database.  A full re-tar of unchanged `$HOME` (and its upload)
is avoided; the previous package is only repacked when it is older than the
carry window or its objects are missing remotely.

Production CI sets `SNAPSHOT_ENV_FULL_CAPTURE=always` for the run-end snapshot.
The branch push runs first, so the release env is packed afterwards and is at
least as fresh as the branch tip; restore's existing freshness comparison then
uses the release package instead of cloning the multi-GB branch.  The extra
pack/upload costs roughly 40s in the snapshot tail, but the release restore path
is measured at ~60-90s versus ~226s for the branch clone.

`env` is a tar of `$HOME` with `HOME_EXCLUDES`. The list is kept in sync with
`opencode/config/scripts/env-sync.sh`; a drift test fails the offline suite if
they diverge. It excludes caches, toolchains, secrets (`~/.ssh`, `~/.config/gh`,
`~/.gitconfig`, `~/.git-credentials`), `work/`, the OpenCode binary, logs,
rotated log archives, per-call shell transcripts, service state/locks, the
database and the local repo-bundle archives.

`snapshotctl snapshot` also prunes `~/.config/opencode/repo-bundles` to the
newest archive per repository label (`SNAPSHOT_REPO_BUNDLE_KEEP`, default 1; 0
disables). These files are per-run notification archives, not environment
state: on 2026-12-02 one round left 57 files / 1.06 GiB, which inflated the
env-sync branch tip to 2.93 GiB and made a fallback restore clone for ~4-5
minutes. R3196 additionally excludes the whole directory from both save paths
(`env-sync.sh` rsync and the release `env` tar): the archives are regenerated
from git on demand, the bridge card reads only `repo-bundle-status.json` (the
`archive` field is informational and written only for bundles built in the same
invocation), and a live directory of ~460 MB was otherwise re-tarred and
re-uploaded in every `always` capture. Because rsync `--delete` protects
excluded destinations, `env-sync.sh` also removes any pre-exclude copy from the
payload explicitly, so the archive cannot stay on the branch forever. The newest
archive is still kept in the live home directory so a running round can inspect
it; older ones are deleted to bound disk use, and a restore regenerates one from
git if needed.

R3198 excludes `~/.local/share/opencode/shell` from the same two paths. It holds
one `.out` file per tool call (244 MB / 20,787 files on 2026-12-02); the tool
output itself is stored in `opencode.db`, so restore does not need the
transcripts and the host recreates the directory on demand. `prepare-recovery`
already deleted it explicitly. As with `repo-bundles`, `env-sync.sh` prunes any
pre-exclude copy from the payload, because rsync `--delete` does not remove
excluded destinations.

R3199 excludes `~/.opencode/log-archive` for the same reason: it is a set of
rotated, gzipped plugin logs (25 MB on 2026-12-02) kept for manual diagnostics.
The live log directory is already excluded, and the host recreates the archive
when logs rotate. `env-sync.sh` also prunes any pre-exclude copy from the
payload.

R3231 把 `env`/`records`/`targets` 的 tar 过滤器从 `tar --zstd`（zstd -3，
默认小窗口）换成 `tar -I 'zstd -q -3 -T0 --long=27'`。tar 流里同一仓库/工作树
的多份拷贝经常相隔几百 MB，默认窗口看不到；128 MiB 长窗口仍是标准 zstd 帧，
恢复端原有的 `tar --zstd` 无需改参数。2026-12-02 对上一代三个发布 tar 实测：
合计 376,861,420 B → 250,010,576 B（省 33.7%），压缩耗时只多约 3.4s；其中
`targets` 194,757,198 → 108,760,664 B，`env` 124,587,547 → 88,760,538 B，
`records` 57,516,675 → 52,489,374 B。level 12 能再降到约 219 MB，但要多 ~13s，
不抵上传节省，故保留 -3。`snapshot/tests/test_pack.py` 锁定 tar 命令带长窗口，
并用 `tar --zstd` 做真实解包往返。

`env_db` is produced with the SQLite backup API (not a live file copy), then
compressed with zstd/gzip/raw. The section records `db_bytes` and `db_sha256`
so restore can verify the decompressed file independently of the archive
checksum.

R3230 把 `env_db` 的 zstd 从通用流的 `-3` 提到 `-12 --long=27`。数据库是高度
重复的 JSON，但 -3 的窗口只有几 MiB，1.2GB 文件里相距很远的重复记录匹配不到。
2026-12-02 对 1,248,862,208 B 的 live DB 实测：旧 `-3` 压缩为 267,829,257 B
（2.0s，仅压缩）；新代码走完整 `capture_db_from_home` 为 168,848,262 B
（22.4s，含 SQLite backup/压缩/分片，省 36.9%），恢复端解压 0.8s 且
SHA-256/`quick_check` 通过。首个生产快照 `20261202T204227Z-r46959816217`
的 env_db 落到 168,875,989 B（上一代 267,691,296 B，省 36.9%），下载发布
资产后 part/db 两道 SHA-256、`db_bytes` 与 `quick_check` 全部通过；下一代
run `46966283508` 的 restore 步骤已用该包成功恢复。
`-19 --long=27` 只有 141,746,176 B 但约 3.5 分钟——继续压的收益不抵快照
时间，故不采用。长窗口帧
仍是标准 zstd 帧，恢复端原有的 `zstd -d` 无需加参数；gzip 回退路径不变。
`snapshot/tests/test_pack.py` 做长窗口帧往返，`test_capture.py` 锁定 env_db
必须把 level/window 传给压缩器。

R3235 在 2026-12-03 的 1,358,155,776 B live DB 上重新测了 level 曲线
（`zstd -T0 --long=27`，仅压缩）：

| level | 耗时 | 体积 |
| --- | --- | --- |
| -12 | 18.2s | 183,611,572 B |
| -9 | 14.1s | 195,237,142 B |
| -8 | 7.8s | 200,743,733 B |
| -7 | 6.3s | 204,573,355 B |

level 8 比 level 12 少约 10.4s 捕获 CPU，只多 17.1MB 上传（4 并发约
0.3s）与恢复下载（约 0.5s），因此生产从 -12 改为 -8；level 7 再省 1.5s
但只多 3.9MB，收益接近，保留 8 作为余量。长窗口仍是标准 zstd 帧，恢复端
无需改参数。

R3241 在 2026-12-03 数据库长到约 1.4GB 后重测同一曲线（warm backup，
`-T0 --long=27`）：

| level | 耗时 | 体积 |
| --- | --- | --- |
| -8 | 8.5–9.2s | 192.7MiB |
| -7 | 6.8s | 196.4MiB |
| -6 | 6.2s | 203.9MiB |
| -5 | 5.1s | 209.8MiB |
| -4 | 4.0s | 217.7MiB |
| -3 | 3.3s | 220.3MiB |
| -2 | 3.0s | 233.7MiB |

level 3 比 8 省 5.2–5.9s 捕获 CPU，只多 27.6MiB 上传（4 并发约 0.4s）与
恢复下载（约 0.4s）；长窗口仍保留跨文件重复的收益，因此生产改为 -3。
level 2 再省 0.3s 但多 13.4MiB，不划算。

R3242 把成功恢复后的 stage 清理移出关键路径。2026-12-03 的 run
`47074350291` 里，`bridge code freshness ok` 到 `environment source` 之间
有 2.9s，正是 `_stage_new_env` 留下的 ~1.5GB home/download 在 `finally`
里同步 `rm -rf`。现在成功应用后先 `os.replace` 到同目录 `.trash-*`
（同文件系统 O(1)），再由 detached `rm` 在 bootstrap 的 v2lib/凭据检查
期间释放空间；失败候选仍同步删除，避免下一个候选缺磁盘。
`test_perf_contract.DeferredStageCleanupTest` 同时覆盖 rename+detached
命令、跨设备回退、真实删除和危险根路径拒绝。

R3243/R3244 把 env_db 的下载与校验移进 home 解压的时间窗。恢复阶段从
`env 下载 + env_db 下载 + max(home 解压, db 解压) + db 校验` 变为
`env 下载 + max(home 解压, env_db 下载 + db 解压 + db 校验)`；
`max(a,b+c) <= b+max(a,c)`、`max(a,b+v) <= max(a,b)+v`，所以两项都只会
持平或变快。2026-12-03 用最新 generation（env 246.0MiB、env_db 173.9MiB）
在 /tmp 空 HOME 实测：env 下载 1.63s、env_db 下载 1.57s、home 解压 9.04s、
db 解压 9.35s、sha256 0.91s、quick_check 0.46s；从进入 `_stage_new_env`
到返回合计 13.92s（含 env 下载 1.63s）；该轮
DB 腿（12.29s）长于 home 解压，所以两项收益为 0。生产上 home 与 targets/
toolchain 并行时更容易成为长腿，此时 env_db 下载最多省 2.5s、校验最多省
1.4s。`test_perf_contract.StageConcurrencyTest` 锁定下载与校验都必须在
home 解压仍未结束时进行。

R3245 让 apply 不再复制 home 树。stage 与 `$HOME` 同文件系统，
`rsync -a --link-dest=<stage>/home` 对文件直接建立硬链接；R3242 的延迟
删除只 unlink stage 侧的目录项，`$HOME` 里的 inode 保留。2026-12-03 用
10:29 generation 的 2.76GiB / 19,477 个文件实测：copy apply 11.81s，
link-dest apply 0.24s（目标已存在时 0.16s），约 50x；跨文件系统时 rsync
自动回退为复制。`test_pack.RsyncApplyLinkDestTest` 与
`test_perf_contract.StagedApplyLinkTest` 覆盖硬链接、stage 删除后数据仍在，
以及复制路径不共享 inode。

R3236 把上传从 publish 阶段前移到捕获阶段：env 的 home tar 一落盘（此时
DB 还没开始压缩）就提交后台上传，env_db 与 records 同样在后续段还在打包
时上传；manifest 仍然最后写。publish() 只跳过 `preuploaded` 集合里、且
远端 listing 尺寸完全一致的对象，缺失或短包一律回退正常上传（后台失败只
记 warn，不影响发布）。2026-12-03 run-end 实测 env 246MiB + env_db 约
200MB，4 并发上传约 56MiB/s，约 8s 传输可与 DB 压缩（7.8s）及
records/targets 捕获重叠；捕获中途失败只留下 generation 命名孤儿对象，
由下一轮 prune 清理。`test_capture.EnvPreuploadHookTest` 锁定 home 钩子
早于 DB 压缩，`test_snapshot.PreuploadSkipTest` 锁定“尺寸一致才跳过、
缺失/短包重传”的三条分支。

R3237 把 `$HOME` tar 与 SQLite backup 并行：backup 主要是顺序磁盘 I/O
（1.36GB 读 + 写，约 6.2s），tar 主要是压缩 CPU（约 8.0–8.3s），且
`opencode.db*` 本来就在 `HOME_EXCLUDES` 里，两者不碰同一批文件。
2026-12-03 在 live `$HOME` 上测得顺序 24.8s、重叠 18.5s，backup 基本被
tar 完全遮住；DB 压缩仍在 backup 完成后串行（约 9.3–9.8s，含 raw SHA-256）。
`test_capture.EnvBackupOverlapTest` 用事件握手锁定“tar 已在跑时 backup 仍
未返回”，退回顺序实现会超时失败。backup 失败现在会在 tar 结束后抛出，
失败轮多花一次 tar 时间，但正常轮稳定省约 6s。

R3238 让 run-end 的 env-sync push 与本地捕获并行。`SNAPSHOT_ENV_FULL_CAPTURE=always`
时 pack 方案与 push 结果无关，所以 push 放进后台 worker，$HOME tar/DB、
records、targets 同时进行，直到写 manifest 前才 join；push 失败仍用本地
捕获的 release env 兜底并记 `live-home`，成功则标成 `live-home-after-sync`。
`auto` 轮保持串行，因为是否 carry 取决于 push 结果。2026-12-03 的 run-end
顺序是 env-sync 20.6s + capture 49.6s（优化前），并行后 push 基本完全被
capture 遮住，预计快照尾段再省约 19–20s。
`test_snapshot.test_always_mode_overlaps_env_sync_with_capture` 让假 bridge
脚本只在 build 目录已出现时才成功，退回串行会超时并把 env_source 留在
`live-home`。

R3239 补上 pre-pack 索引缺失时的自愈：`refresh_fingerprints` 只对已经是
slim 的条目重判 slim 条件，`dirtar → dirtar-slim` 的翻转只发生在
`index_targets`。若 workflow 的 `save-workspace-snapshots.sh` 没跑或失败
（索引超过 10 分钟），快照内必须整表重建，否则 R3234 修好的浅克隆分叉
仍会按旧 `dirtar` 模式打进 400MB `.git`。正常路径索引只有几秒，仍走
refresh，不增加开销。`test_snapshot.test_stale_prepack_index_forces_full_rebuild`
把索引 mtime 拨旧一小时，断言出现 `index target ...` 且没有 `refresh fp ...`。

R3240 经运营者批准，把已结束的 R2194 分片验证目录 `~/pcb-r2194`
（425 MB / 8,027 文件，2026-12-02 后未再更新）移出 release env。
2026-12-03 在 live `$HOME` 上用同一套 exclude 实测：完整 env tar
9.0s / 248 MiB，排除后 7.2s / 225 MiB；恢复端也少写回 425 MB。
`opencode-verify`（838 MB，10:32 仍在更新）属于并行链的 live 工作产物，
继续保留。`test_capture` 的归档测试同时放入 `pcb-r2194/...`（必须消失）
和 `pcb-r2195/...`（必须保留），防止排除规则写成前缀误伤邻居。

A DB too large for one object is stored as fixed-size chunks. Since R3202 the
env-sync branch may use `chunks-zstd`: each chunk is an independent zstd frame.
R3206 shrinks the chunk from 32 MiB to 1 MiB because a tick changes only a few
hundred SQLite pages, but each touched 32 MiB chunk was re-uploaded whole
(measured 82–120 MB/tick). The same page set in 1 MiB chunks compresses to
6–9 MB; the branch tree grows from ~247 MB to ~279 MB. A 1.1 GB DB needs 1101
chunks, so indices are zero-padded to five digits (`opencode.db.NNNNN.part.zst`).
`pack.reconstruct_db` parses indices numerically (the legacy two-digit/32 MiB
branches still restore) and fails closed on a gap. The writer only emits either
multi-digit form when the run's checked-out `pack.py` carries the
`env-sync-chunks-multidigit` marker, so a run dispatched before the reader
change keeps writing two-digit/32 MiB or raw `chunks`.

If the live DB is missing or the backup fails, the env section is not published
as a restart source. The build keeps targets/records usable and the previous env
is carried when possible.

### 3.4 Records section

`workspace-snapshots/`, `state/`, `tasks/`, `sessions/` and `loop-state.md` are
tarred from `SESSIONS_DIR`. The target index is refreshed immediately before
packing so a file appended during env-sync is represented by the archive.

### 3.5 Targets section

`save-workspace-snapshots.sh` indexes every target workspace with a `.git`:

* `dirtar-slim` — the current branch is reachable from `origin` (top level) or
  can be reconstructed from a bundle (nested), there is no staged/unmerged/
  live-linked-worktree state, and every other local ref is either fetchable by
  SHA (`refs/heads/*` reachable from `origin`) or packable into a bundle.
  `.git` is omitted; restore fetches the current commit and rebuilds the extra
  refs and stashes from the records-carried bundle. Nested repositories are
  planned one by one: one that cannot be rebuilt keeps its `.git` inside the
  target tar while the parent still stays slim.
* `dirtar` — the current branch is not reachable, the repository has a tag,
  note, detached HEAD or other unknown ref namespace, or it holds staged/
  unmerged state or a live linked worktree; the full `.git` is archived so
  history that cannot be fetched again is preserved.

R3229 之前，任何本地分支/tag/stash 都会把目标钉在全量模式，proxyip 与 PCB
的 `.git` 各约 844MB/860MB（其中 `.probe/pcb-data` 的嵌套 `.git` 约 542MB），
压缩后仍占目标包的大头。现在索引为每个 slim 仓库增加
`current_source`、`refs`、`stashes`、`refs_digest` 与 `bundle`/
`bundle_sha256`/`bundle_prereqs`：origin 可达的分支按 SHA 取回，其余分支
和用户 stash（按 reflog 从旧到新）写入
`workspace-snapshots/target-bundles/<target>.bundle`（嵌套仓使用
`<target>__nested-<hash>.bundle` 避免重名）。bundle 属于 records
段，恢复时先应用 records 再应用 targets，因此解包目标时一定已经就位。
`refs_digest` 是 `branch`/`commit`/refs/stash reflog 的摘要；`refresh_fingerprints`
发现 ref 漂移、bundle 丢失或校验不符时会整表重建。旧 bundle 在重建后由
索引清理，避免上一代的 bundle 被下一代误用。

2026-12-02 用线上四个目标完成真实发布（`20261202T200800Z-r46900502248`）：
上一代 targets 段为 2,290,244,681 B（9 个分片），新 targets 为
194,695,862 B（185.7 MiB，1 个分片），records 从 227,728 B 增至
40,030,355 B（38.2 MiB，承载全部 bundle）。targets+records 合计
234,726,217 B（223.9 MiB），低于 300MB 目标；生产日志 capture 19.8s、
publish 14.3s，总快照 57s。Car 因 tag 保持 `dirtar`，
PCB/proxyip/mihomo-js 均为 `dirtar-slim`，bundle 合计 39,901,706 B。
未清理内部 stash 时对应值为 targets 206,649,515 B、bundle 上界
49,474,134 B。同一批 bundle 在全新空仓库里用真实 origin 恢复通过：
proxyip 的本地分支、PCB 的 2 个本地分支（当时 6 个 stash 中 5 个是内部
快照 stash，清理后只剩 1 个用户 stash，由回归测试覆盖），以及
`.probe/pcb-data`（519MB `.git`，25MB bundle）和 `pcb`（8.8MB `.git`，
6.8MB bundle）的当前分支都逐 SHA 一致。发布后用同一批 records+targets
原包从零恢复：索引与 live 逐字节一致，三个 bundle 的 sha256 全部匹配，
targets 47.0s 恢复 4/4 且指纹校验通过；PCB stash SHA、proxyip 本地分支、
嵌套 `pcb`/`.probe/pcb-data` 的 HEAD 与 7 个失效指针也全部保持原样。

tag、note 和未知 ref 命名空间没有重建契约，仍回退全量；不认识的 ref
静默丢弃比多打一份 `.git` 更危险。staged blob、未合并索引和 linked
worktree 的 `worktrees` 元数据也无法由 ref/bundle 重建，同样回退全量。
只有 gitdir 仍然存在的 `.git` 指针才算 linked worktree；proxyip 里残留
七个指向已 prune 的 `.git/worktrees/<name>` 的旧指针，没有可恢复的仓库
元数据，按普通文件随工作树归档，不再把整份 `.git` 钉进全量包。

shallow 克隆（PCB）的 stash 基座可能正好是 `.git/shallow` 边界。bundle
会记录基座的父指针却不含该对象，普通仓库 `git fetch <bundle>` 会在遍历
父提交时报 “did not send all necessary objects”，但 `git bundle verify`
仍显示 complete。索引因此额外记录 `bundle_shallow`；恢复在解 bundle 前
把这些边界写入目标仓库的 `.git/shallow`。边界提交本身就在 bundle 的 pack
里（缺的是它的父提交），而写 shallow 标记不要求对象已存在；git 见到标记
后不再遍历缺失的父提交。R3233 之前这里还会先按 SHA 从 origin 取回每个
边界，等于把 bundle 已带的同一批对象再下载一遍；proxyip 的
`.probe/pcb-data` 每轮为此多花约 20s。现在只有 bundle 确实缺边界时（旧
计划器产物）才回退到 origin 取回并重试一次；仍然缺对象就报错，不会静默
丢 stash。

同一轮 R3233 还让 `current_source=bundle` 的 slim 目标直接解 bundle，不再
先向 origin 试取当前提交（该提交可能不在任何 origin ref 上，或者要等
GitHub 解析未广告对象）。2026-12-02 用上一代发布包
（`20261202T204227Z-r46959816217`）的 records+targets 全量解包实测：
proxyip 的 slim 重建从 34.1s 降到 11.4s——原先取当前提交 3.3s、再按 SHA
取 cc94401 边界 9.9s、嵌套 `.probe/pcb-data` 先取当前提交 20.4s，现在只
剩主分支 origin 取回 3.3–4.4s 加两个 bundle 解包约 3s；四个目标（Car
全量，PCB/mihomo-js/proxyip slim）重建合计 11.4s，顶层/嵌套 HEAD、
本地 ref 和浅边界逐项一致。下一次生产 run 恢复 R3231 快照时会顺带验证这
条路径。

R3234 修复了浅克隆的另一种误判：一个仓库可以有多棵互不连通的 shallow
根——工作树停在旧提交（它是边界 A），`origin/main` 的浅历史停在另一个边界
B，两者之间的提交从未取回，`git branch -r --contains <旧提交>` 在本地看
不到任何 `origin/*`，旧判据因此认为「origin 没有」，把整个 `.git` 钉进
目标包。2026-12-03 的 proxyip 就是这种状态：`main` 停在 `41c512a`，
`origin/main` 已到 `70c40400`，本地浅历史止于 `ce7522d`，于是 400MB
`.git` 让上一代 targets 达到 503.7MiB。现在本地看不到 `origin/*` 的提交会
追加一次 `git fetch --dry-run --depth=1 --filter=tree:0 <origin-url> <sha>`：
GitHub 对不可达对象回 `not our ref`，可服务时 rc=0。探测在临时 bare 仓库里
执行（R3259），因为对具名 remote 跑带 `--depth`/`--filter` 的 fetch 即使加
`--dry-run` 也会把 promisor 配置写进目标 `.git/config`、把探测 commit 写进
目标 `.git/shallow`；换到临时仓库后目标仓库一个字节都不会被改动。恢复端
本来就是按 SHA `fetch --depth=1` 取当前提交，所以探测证明的正是恢复所需
能力；普通 force-push 掉的对象仍然回退全量。测试
`test_shallow_head_behind_split_boundary_stays_slim` 构造两棵不连通子图，
断言索引为 `dirtar-slim` 且恢复出的 HEAD/工作树与源一致。2026-12-03 用线上
工作树做只读打包对照：同一批四个目标，proxyip 判 slim 后 targets 从
503.7MiB 降到 133.1MiB（单分片，打包 6.5s），`.git` 不再是发布/下载的
大头。

R3247 把 slim 恢复的取数缩到 commit/tree：slim tar 已带完整工作树，重建
`.git` 只需要 commit 和 tree 来写 HEAD/index，历史 blob 不必再下载。
2026-12-03 13:55 的生产恢复步骤耗时 73s，targets 比 env 晚 39s 完成；
其中 proxyip 重建 47.9s：顶层两个 origin 本地分支的 `restore_refs`
22.8s（每个 SHA 约 7s），嵌套 `.probe/pcb-data` 按 SHA 取 19.5s。
`git fetch --depth=1 --filter=blob:none` 后同一批对象只要 0.2-0.4s；缺的
blob 由 promisor remote 在 `git show`/`git diff` 首次访问时懒加载（实测
0.1s），工作树、HEAD/index 和指纹与完整取回逐字节一致。服务器忽略 filter
时照常返回全量；fetch 仍失败则 helper 退回旧的完整 fetch。测试
`test_restore_blobless` 用真实 git 锁定 tree-only 包、懒加载、无 filter
服务器和失败回退四条路径。

R3246 给 targets 单独设了 64MiB 的分片上限（`SNAPSHOT_SPLIT_SIZE` 更小时
仍以操作者的值为准）：targets 是最后打包的一段，上传无法藏进更早的捕获阶段，
104–133MiB 的单对象在 publish 里串行占了约 6s。拆成 2–3 页后由
`SNAPSHOT_UPLOAD_JOBS` 并行上传，且捕获结束就立刻交给后台上传，与 manifest
写入/远端尺寸校验重叠。env/env_db 仍用原来的大分片：它们的上传发生在捕获
过程中，单页还能让恢复端按资产顺序的下载少几次往返。

R3248 让 targets 的索引刷新和打包提前到 env 捕获期间：两者互不依赖，capture
开始时先在后台 worker 里刷新索引并打 targets 包，主线程同时打 `$HOME`。
旧顺序 env→records→targets 把 4–6s 的 targets tar 固定在捕获末尾；同一批线上
目录实测串行 20.26s/15.67s，重叠后 15.11s/13.31s（env 因 CPU 争用慢约 1.5s，
净省 2.4–5.1s，targets 完全藏在 env 里）。carry 判定也放在 worker 内，它的
远端资产列表不再挡 env 开始；join 在 manifest 构建前完成，捕获失败仍按旧规则
回退到 carry 或省略 targets。`test_perf_contract.CaptureOverlapTest` 用事件
rendezvous 锁定重叠，旧顺序会在 5s 等待后失败。

R3249 把 env_db 压缩并进 DB 备份 worker。线上实测备份 10.56s，基本被 13.65s
的 `$HOME` tar 遮住；但旧代码要等 tar join 后才压缩 DB，串行多出 4.20s
（env 捕获合计 18.04s）。备份一结束就在同一 worker 里压缩，两条腿写不同文件、
`Build.add` 只是 append，可安全重叠；按分量投影 14.76s，真实
`capture_env_from_home` 实测 **18.04s → 13.35s（省 4.69s）**。
`test_capture.EnvDbCompressOverlapTest` 让 tar 等待压缩已开始，旧顺序会在 5s
后失败。

R3250 把 targets 的索引刷新也移进 R3248 的 worker。旧 R3248 顺序在提交
worker 之前同步执行 `refresh_fingerprints`（实测 3.6s），这段时间 env tar
只能等着。现在索引刷新、carry 判定和 targets 打包都在同一 worker 内，主线程
立刻开始 `$HOME` 捕获；join 仍发生在 records tar 之前，因此 worker 写
`workspace-snapshots/index.json` 时 records 不会读到半成品。同一批线上目录
实测：串行（refresh→env→records→targets）**22.79s**，R3250 重叠
**15.77s / 14.77s**（targets 在争用下 4.6s→8.1s，但完全藏在 14.6–15.8s 的
env 捕获里；env 自身因 CPU 争用慢约 1s）。相对 R3248/R3249 线上路径再省
**2.4–3.4s**。`CaptureOverlapTest` 增加了索引 fake 的 rendezvous 断言，
旧顺序会在 5s 等待后失败。

R3251 把 slim 目标的 `.git` 重建并行化。恢复时 `_apply_targets` 先搬入
工作树，再逐个 `_rebuild_slim`（每个目标要 fetch origin、恢复本地分支和
嵌套仓库）；13:51 生成上重建段实测 8.1s，四个目标互不依赖。改用
`min(4, N)` worker 的线程池后，`_apply_targets` 9.5s → 7.3s，targets
总耗时 **26.7s → 22.8s**，与并行的 env（~21.8s）基本打平；隔离恢复的
body 仍是同一份 `git init`/fetch/refs 逻辑，任一 worker 失败都会在指纹
循环前抛出，原有整体回滚不变。`TargetRebuildOverlapTest` 用 barrier 让
两个目标互相等待，旧的串行循环 5s 后超时失败。

R3253 把 targets 的预上传提前到打包 worker 内。R3246 在 env 捕获 join
之后才提交 targets 页面，104MiB 的上传只能与 records/manifest 重叠；而
targets 包通常比 env 早约 7s 完成。现在 worker 的 `done()` 在返回前立即
`preupload(section)`，上传与 env 捕获尾部重叠，`settle_uploads()` 与
`publish()` 仍负责等待和失败重试；提交失败只告警，不会把已打包好的
targets 丢掉。`TargetPreuploadOverlapTest` 让 env 捕获等待 fake store 的
第一次上传，旧的 join 后上传会 5s 超时。

R3255 给 env-sync 的新鲜度判据加窗口。正常 run-end 的顺序是 release env
先打包、env-sync 分支后提交：18:17:53 代实测 release `env_at=18:18:03`，
分支 commit `18:18:08`，只新 5s。旧判据要求“严格更新”，于是每轮都选
2.85GB 的 env-sync 分支，恢复要全量 clone（本段约 40s）再 apply 16.1s；
而 230MiB 的 release 包同样来自这次 run-end。新判据只有分支比 release
新超过 `ENV_SYNC_PREFER_RELEASE_WINDOW_S`（默认 120s）才值得 clone；窗口
内优先 release。分支来自崩溃/旧轮、release 落后几分钟时仍会赢。若所有
release 候选都因网络等非完整性原因失败，且分支不比 release 旧，则回退到
分支，避免在分支可用时退回空 baseline；完整性失败仍 fail-closed。
`test_branch_is_preferred_only_outside_the_release_window` 锁定窗口边界
（+120s 不选、+121s 才选），`test_release_failure_falls_back_to_branch_inside_window`
和 `..._does_not_fall_back_to_an_older_branch` 锁定回退方向。

R3256 把本地 ref 的恢复产物从 bundle 换成已建索引的 pack+idx。R3254 的
分段计时把 proxyip 的 38.1s 重建段单独暴露出来；用真实恢复起点
（blobless depth=1 + 边界提交）复测 `git fetch <bundle>` 稳定 **30.89s**，
同一 bundle 在 4 线程 `index.threads=4/8/0` 下分别是 **73.36 / 70.24 /
71.05s**（对照组 70.96s），说明瓶颈不是解包线程，而是 bundle 丢掉了 pack
索引，每次恢复都要重新解析 85,979 个 delta。保存端本来就要跑
`pack-objects` 生成这 240.9MB 的 pack；改成直接写 pack+idx 实测
**14.86s**（与 bundle 创建同量级），产物 245.8MB + 2.4MB idx。恢复端只做
三件事：校验两个产物的 sha256、确认 pack trailer 与 idx 里的 pack 校验和
一致、把 `pack-<hash>.pack/.idx` 硬链接进 `.git/objects/pack`（实测
**0.01s**）。`git index-pack --verify` / `git verify-pack` 都要 **11.3s**，
所以不放进恢复关键路径；sha256 覆盖传输完整性，双重校验和覆盖错配。
旧代仍走 bundle 读取路径；新索引条目增加 `pack`/`pack_idx` 字段，清理和
carry key 同时认识两种产物。测试覆盖预建索引直装
（`test_restored_pack_uses_prebuilt_index`）、pack/idx 被篡改、缺失以及
refresh 重建。预期线上 targets 重建段 38.1s → ~9s。

R3257 在没有 429 rollover 请求时跳过 run-end 的 env-sync push。分支 push
的唯一不可替代作用是把 `$HOME/.config/opencode/rollover-requests/ses_*.json`
变成跨轮持久状态；正常恢复已经从 `always` 轮的 `$HOME` 打包了新的 release
env，R3255 又让 restore 在 120s 窗口内优先 release，所以无请求时再推一次
2.87GB 分支既慢又和 DB 备份/压缩抢 I/O。新逻辑只在 24h 内存在请求文件时
保留 R3238 的并行 push；捕获期间新出现的请求会在写 manifest 前补跑 push。
若 release publish 失败且 push 被跳过，则把 push 作为最后兜底再跑一次，
保证请求仍有持久载体。`test_snapshot.test_always_mode_skips_env_sync_without_rollover_request`
锁定无请求跳过，`test_publish_failure_after_skip_pushes_env_sync` 锁定
publish 失败兜底；原有的 overlap 测试改为先放一个请求文件，继续锁定有请求
时的并行路径。

R3258 把 records 的打包和预上传挂到 targets future 之后。records 只依赖
targets 刷新后的 `index.json`，不依赖 env；targets 通常比 env 早约 7s 完成，
而 records 包约 244MiB，旧顺序要等 env join 后才开始打包/上传，正好压在
upload-settle 的关键路径上。新 worker 先等 `targets_future.result()`（保证
`index.json` 稳定），再 `capture_records` + `preupload`；主线程在 env join
后直接取 future 结果，失败仍只丢 records。`RecordsOverlapTest` 让 fake env
阻塞等待 records 上传事件来锁定重叠，`RecordsFailureTest` 锁定失败降级；
外层 finally 也会先收 records worker 再关上传池，避免失败路径在
`build.cleanup()` 时仍有线程读 staging 树。

R3259 去掉 run-end 快照前的串行 `save-workspace-snapshots.sh` 预索引。该步骤
每轮都要重建 targets 索引：正常约 5s，proxyip 的本地 ref pack 需要重建时实测
16.8s（R3256 轮 pre-save 合计 19.3s），而且完全在 `cmd_snapshot` 计时之外。
现在快照的 targets worker 直接跑 `index_targets`（恢复出的 index 是上一代的，
mtime 通常超过 600s 的 fast-path 窗口，因此保留 R3239 的 dirtar→slim 整表
重判），并在 `current_source`、完整 ref/stash 计划、bundled 当前 commit 和
pack/idx 的 sha256 都没变时复用上一代 `target-bundles/` 里的 pack，不再重新
`pack-objects`；ref 变化、pack 损坏或远端 ref 漂移时仍整表重建。

复用判据刻意不比较包含 remote-tracking refs 的 `refs_digest`：slim 恢复只
重建当前分支的 `refs/remotes/origin/*`，额外分支的 remote ref 不会回来，
digest 在恢复后必然不同，旧实现会因此每轮重建 pack。远端可达性改由
`commit_on_remote` 负责——本地 `branch -r --contains` 失败时直接用
`git fetch --dry-run --depth=1 --filter=tree:0 <origin-url> <sha>` 向
upload-pack 探测；探测在一次性 bare 仓库里执行，不会在目标仓库写入
promisor 配置或 shallow 标记。可服务就按 origin 处理，不再把可重新取回的
历史打进 pack（proxyip 245MB / 16.8s 的真正根因），探测失败或无远端仍
保守地留在 bundle/全量路径。当前分支本身是 bundle 时额外要求 commit
不变，因为该 commit 必须已在 pack 里。

索引、targets tar 和 records tar 都藏在 $HOME 捕获下面，records 仍排在
targets future 之后。workflow 里原来的 “Save workspace snapshots” 步骤和
`start_snapshot` 里的预保存分支一并删除。
`test_unchanged_local_refs_reuse_restored_pack` 锁定复用（index mtime 拨旧、
工作树变更、剪掉额外 remote-tracking ref 模拟真实恢复），
`test_origin_probe_keeps_pruned_remote_branch_out_of_pack` 锁定 origin 探测
及“探测不修改目标仓库 config/shallow”；
`test_origin_probe_without_remote_does_not_create_one` 锁定无 origin 时不得
创建空 remote，
`test_bundled_current_commit_change_forces_new_pack` 锁定 bundled 当前分支
的新 commit 不得复用旧包，`test_damaged_restored_pack_forces_rebuild`
锁定坏包重建，`test_local_ref_change_forces_targets_repack` 补上“ref 变化
不得复用”的 pack 名断言。

索引阶段不再用 `git stash create/store` 把脏工作树复制进 `refs/stash`
（R3227）。tar 已经带工作树和 `.git/index`，恢复从不读取 stash；这些内部
条目只会让 `.git` 每轮多存一份修改（R3229 之后也会被误当成用户 stash 打进
bundle）。索引会清理旧版本留下的内部条目，判据必须同时满足 reflog 消息为
`snapshot` 且提交标题匹配 `On <branch>: snapshot-<epoch>`；用户自己的 stash
（包括消息里带 `snapshot-数字` 的）保持不动。清理后如果仓库没有暂存/未合并
内容，会对全量目标执行一次 `git gc --prune=now` 回收对象（`SNAPSHOT_TARGET_STASH_GC=0`
可关闭）；有暂存内容时跳过，因为暂存 blob 可能只被 `.git/index` 引用，提前 gc
会让恢复出的 index 悬空。
分支 reflog 不清理：它可能是目标 reset 掉的提交仅剩的引用。

A workspace is carried when its index fingerprint matches the previous
generation and the previous targets objects still exist remotely. The fingerprint
formula is byte-compatible with the previous shell implementation:

```
sha256("head=<commit>\nbranch=<branch>\nworktree=<sha256 of sorted sha256sum lines>\n")
```

Only regular files are hashed; all `.git` paths are pruned. The Python
implementation reproduces GNU `sha256sum` escaping for names containing
backslash, newline or carriage return.

Env, records and targets are captured independently. A records or targets
failure is logged and the other sections are still published; the command only
aborts when no env and no targets were captured at all.

### 3.6 Publish

1. Upload every packed object with up to `SNAPSHOT_UPLOAD_JOBS` concurrent
   `gh release upload` processes (default 4). `gh` transfers the files of one
   invocation sequentially, so each process carries exactly one object;
   measured 1/2/4/8 workers = 13.3/7.8/5.8/5.6s per GiB (R3228). Each section
   starts uploading as soon as it is packed (R3236); targets too (R3246), so
   only a failed/short preupload is left for the synchronous publish tail.
2. Verify remote sizes for the uploaded objects and for every carried object
   named by the manifest.
3. Upload the manifest last.
4. Re-download and parse the manifest to prove a reader can discover the
   generation.
5. Prune older generations (`SNAPSHOT_KEEP_GENERATIONS`, default 2, grace
   `SNAPSHOT_PRUNE_GRACE_HOURS`, default 1h).

If publish fails:
* with a durable branch push, the command returns 0 (the branch already holds
  the state; a transient release failure must not skip relay/notify);
* without a durable branch push, it returns 1 and the previous generation
  remains authoritative.

Only objects referenced by the new manifest are uploaded. A failed capture can
leave a finished tar in the build directory; it is logged and skipped rather
than uploaded forever.

---

## 4. Restoring

`restore-env.sh` runs `snapshotctl.py restore-env`, then
`restore-env-bootstrap.sh`.

### 4.1 Source order

1. **env-sync branch** — freshest source, unless the release is provably at
   least as new and cheaper to restore.
2. **v3 release generation** — primary tag (`SNAPSHOT_TAG`/`ENV_TAG`, default
   `env`), then insurance tag (`SESSIONS_FALLBACK_TAG`, default `env-safe`).
3. **Legacy release packages** — `env.tar.gz` / `stage-env.tar.gz` /
   `home.tar.gz` with optional `meta.json`.
4. **Repository baseline bootstrap** — no usable snapshot.

Candidates are sorted by content age. Within a tie the primary tag stays first.

### 4.2 Freshness rules

`probe()` asks the GitHub API for the `env-sync` branch commit date.

* **Branch is newer than every release** → restore the branch. If the branch
  restore fails, an older release is refused unless
  `ENV_ALLOW_STALE_RELEASE=1`; restoring it would let the bridge push stale
  `$HOME` back over the fresh branch. If there is no release at all, the
  repository baseline is used instead, except that a branch integrity failure
  (corrupt DB/checksum) still fails closed.
* **Release is at least as new as the branch** → skip the expensive branch
  clone and restore the release. The R3226 preflight stops leftover OpenCode
  processes before the run-end push, so the packed release is normally the last
  word and this path is not left to chance.
* **Branch missing** → release fallback is allowed. If the newest release env is
  older than `SNAPSHOT_ENV_MAX_AGE_HOURS` (default 24h), the restore fails
  closed instead of booting an environment the bridge would overwrite.
* **Freshness unknown** (API failure or unparsable date) → still attempt the
  branch first (the old R2904 contract); if that attempt fails, the release is
  allowed as a fallback.
* **`ENV_ALLOW_STALE_RELEASE=1`** → break-glass; permits an older release.

### 4.3 Staging and applying env

A v3 env candidate is downloaded to `SNAPSHOT_STATE_DIR` and:

1. every object is checked for size and SHA-256;
2. the tar is streamed into a staging directory (never concatenated on disk);
3. the DB is decompressed, checked for `db_bytes`/`db_sha256`, and
   `quick_check`ed;
4. the staged tree must look like an OpenCode home;
5. `rsync -a --delay-updates --link-dest=<stage>/home` applies everything
   **except** the DB and its representations/sidecars; the stage and `$HOME`
   share a filesystem, so unchanged files are hardlinked (R3245) instead of
   copied;
6. `install_sqlite_file` installs the verified DB atomically (R3220: a staged,
   already-verified DB on the same filesystem is renamed into place instead of
   copied and re-checked).
 
The live `$HOME` is never the extraction target. A failure before step 5 leaves
it untouched; a failure in step 5/6 leaves the DB and sidecars recoverable via
the install journal.

Downloads use `fetch-asset.sh` (parallel bounded range requests, one progress
line per 10s). The progress monitor wakes in short ticks and redirects its own
`sleep`, so terminating it can never leave an orphan that holds the caller's
stdout/stderr pipe (R3220: four fetches per restore used to add ~9s of EOF wait
each even though the transfer itself took ~1s). Every completed page is
published with rename(2), and the asset listing is sorted by object name, so a
streaming reader never sees a partial page under its final name and the page
tar needs first is the first one downloaded (R3225).

Candidate discovery is also kept off the per-generation path (R3223): the asset
listing already names every manifest, so `valid_manifests` fetches them with one
globbed `gh release download --pattern 'snapshot.*.json'` instead of spawning one
`gh` per generation. If that bulk call fails, the old per-manifest download is
used as a fallback. Env and target discovery each build one `ReleaseStore` per
tag and reuse it for the v3 and legacy probes, so the release/assets API round
trips happen once per tag rather than twice.

Staging overlaps the two independent legs (R3224): the home tar is extracted
while the database is decompressed in a second thread. The 1.2GB database
writeback then happens during extraction instead of surfacing as a multi-second
block in the later install rename. Either leg's failure is still raised before
anything is applied to `$HOME`.

Legacy packages are extracted into a staging directory, their DB (if present)
is verified and moved aside, then applied through the same rsync/install path.

If the branch and every release candidate fail:
* an integrity failure (size/SHA/`quick_check`) fails the step closed;
* an availability failure (network/timeout) warns and bootstraps from the
  repository baseline, preserving the historical availability contract.

### 4.4 Records and targets

Records and targets stream download and extraction together (R3225). Each
page is verified (size and SHA-256) inside the tar feeder right after
`fetch-asset.sh` publishes it, so large targets are extracted while the later
pages are still on the wire instead of paying the transfer and the unpack back
to back. If a page never arrives, fails verification, or the downloader dies,
the stream is aborted with that diagnosis, the staging directory is reset, and
the section is retried once through the plain download-then-extract path.

Records are applied first: each of `workspace-snapshots`, `state`, `tasks`,
`sessions`, `loop-state.md` is moved into place with a backup, then the target
workspaces are swapped. If any target swap fails, both the target moves and the
records moves are rolled back.

For each slim target, restore rebuilds `.git` by fetching the recorded commit
(falling back to the branch). R3247 uses `--filter=blob:none` for these fetches
and for the extra refs restored by SHA: the extracted tar already contains every
file, so only commits and trees are needed to recreate HEAD and the index.
Missing blobs are served lazily by the promisor remote; servers without partial
clone support return the full object set, and a failed filtered fetch is retried
without the filter. Legacy entries without the R3229 ref metadata keep
the old behaviour: if the remote is unavailable, the extracted worktree is
committed locally so the next save does not drop the workspace. R3229 entries
restore extra branches by SHA and re-create stashes from the records bundle
(`git stash store` oldest first); a bundled current branch is fetched after
detaching HEAD so Git will update it. A missing bundle, bad checksum, missing
prerequisite or failed unbundle raises `SnapshotError` and rolls the target
swap back instead of silently dropping local history.

Fingerprints are checked after the swap. A mismatch means a writer touched the
worktree while it was packed; the package itself was checksum-verified, so the
default policy warns, keeps the restored tree and refreshes the index. Set
`SNAPSHOT_STRICT_TARGET_FP=1` to make this a hard failure.

Targets live under `TARGETS_DIR`. Projects opened from another work path (for
example `$HOME/work/Car`) are not covered by `$HOME/work` and would disappear
with the rest of the work directory. At run end the save step therefore adopts
direct child git repositories of `TARGETS_DIR.parent`: a real directory whose
`.git` is a real directory is moved into `TARGETS_DIR`, the original path is
replaced with a relative symlink, and the pair is appended to
`workspace-snapshots/aliases.json`
(`{"version":1,"links":[{"target":"Car","link":"Car"}]}`). Records carry that
file, and after target restore the alias pass recreates the relative symlink
`$HOME/work/Car -> targets/Car`. Symlinks, linked worktrees/submodules (`.git`
file), plain directories, infrastructure paths (`targets`, `sessions`,
`opencode-ci`, `_*`) and name collisions with an existing target are left
untouched; an existing real directory is never replaced. Set
`SNAPSHOT_ADOPT_WORK_TARGETS=0` to disable adoption and keep the alias table
manual. Missing targets, absolute/escaping links and infrastructure paths are
ignored by restore.

If every target candidate fails, the fresh git baseline is kept and a warning is
emitted. `CI_RECOVERY=1` deliberately skips target restore and clears
`TARGETS_DIR` for a clean repair run.

The three setup tasks (targets, env, toolchain) run in parallel and stream live
output with a 15s heartbeat. The heartbeat's own `sleep` is fd-redirected and
killed before its watcher (R3222), so a finished step cannot be held open by an
orphaned sleep that inherited the job-log pipe.

### 4.5 Bootstrap

After a successful (or baseline) restore, `restore-env-bootstrap.sh` makes git
main authoritative for live bridge code, seeds runtime JSON only when missing,
merges the bot registry, repairs snapshot gitdirs and pins snapshot refs. The
bridge-version guard rejects an environment whose live `v2lib/version.ts` is
newer than git main (R2925 loss guard).

`config/scripts` is mirrored rather than merged (R3802): after the `cp -a`
loop, top-level runtime scripts that no longer exist in git main are removed
from the live scripts directory, so a renamed or deleted script cannot survive
the restore and be spawned under its stale name (R3798 fixed only the hot
reload path). `tests/`, nested directories and non-script files are left alone;
a missing repo scripts directory keeps live untouched, while an existing but
empty one fails the bootstrap closed instead of wiping the live scripts.

Ref pinning is incremental (R3220): each snapshot gitdir keeps
`opencode-pins.json` with the highest processed `session_message.rowid`, the row
count and the number of pinned refs. A warm boot only runs the index-only
`count(*)`/`max(rowid)` query; only new rows are parsed and `cat-file`d. A new
gitdir, a pruned ref, or a shrunken/rolled-back DB automatically falls back to
the full history. The marker is restored with the env snapshot; a missing or
corrupt marker is safe because it only skips work, never refs. Pinned refs that
a host `git pack-refs` moved into `packed-refs` still count as present, so a
packed ref store does not trigger the full replay.

---

## 5. SQLite safety

`install_sqlite_file(src, dest)`:

1. Recovers any interrupted previous install (journal).
2. Copies `src` to a sibling `.incoming-<token>` file and `quick_check`s it.
   Restore-owned staging files that were already verified pass `move=True` with
   their `known_sha256` (R3220): on the same filesystem the source inode is
   renamed into the incoming slot after the journal is durable, so the growing
   database is not copied, `quick_check`ed and hashed a second time. A
   cross-device mount falls back to a copy and verifies the copied hash.
3. Hardlinks (or copies) the old DB to `.<name>.snapshot-backup-<token>`.
4. Writes `.<name>.install.json` before moving anything.
5. Moves `-wal`/`-shm`/`-journal` aside, then `rename(2)`s the incoming file
   over `dest`.

A crash after the journal write but before the rename is recovered by restoring
the old main file and sidecars. A crash after the rename is detected by
`incoming_sha256`: if the live DB already matches the verified incoming hash,
the new generation is considered committed and the old sidecars are discarded
(restoring them would corrupt the new DB).

The verified `.incoming-<token>` copy inherits the source's WAL header, so the
read-only `quick_check` creates `.incoming-<token>-wal` / `-shm` beside it.
Only the main file is renamed over `dest`; those sidecars used to be stranded
after every install and accumulated under `~/.local/share/opencode` (one pair
per round, carried into the next env snapshot). `install_sqlite_file`,
`recover_sqlite_install` and `reconstruct_db` now remove the incoming/temporary
file's `-wal`/`-shm` family after use. `test_pack.py` installs a WAL-mode source
and asserts the destination directory has no leftovers, so a DELETE-mode-only
fixture can no longer hide the leak.

The old main file's rollback journal is moved aside with `-wal`/`-shm` for the
same reason: a hot `-journal` belongs to the old database, and replaying it
against the newly renamed one would roll old pages into the new DB. A stale
`-journal` is therefore never left in place after an install, and crash
recovery restores or discards it together with the other sidecars.

The journal is path-validated before recovery touches anything. A malformed
journal is ignored and left for inspection; it can never delete a path outside
the destination directory.

`rsync_apply` always excludes the DB and every representation/sidecar
(`opencode.db`, `-wal`, `-shm`, `-journal`, `.zst`, `.gz`, `*.part`). The only
writer of the live DB is `install_sqlite_file`.

---

## 6. env-sync branch and seed cache

The branch is a Git fast-forward chain maintained by the running bridge. It is
read as a source adapter, not rewritten:

* `probe()` is a cheap GitHub API call before any transfer.
* `prepare()` uses the cached seed (`ENV_SYNC_SEED_DIR`, default
  `/tmp/opencode/env-sync-repo`) to fetch only the delta, then hardlink-copies
  the worktree; otherwise it does a depth-1 single-branch clone with bounded
  attempts.
* `apply()` verifies `env-sync.json`, reconstructs the DB representation
  (`raw`, `zstd`, `gzip`, `chunks` or `chunks-zstd`), `quick_check`s it, and rsyncs the payload
  with local credentials protected.
* `seed_after_apply()` moves the clone's `.git` into the seed directory when the
  seed was missing, so the next bridge push is incremental rather than an orphan
  root.
* A corrupt seed is quarantined by moving only its `.git` to a *sibling*
  `<seed>.git.invalid-<time>-<pid>`, never inside the worktree. The bridge
  stages top-level worktree files with `git add -A`, so an in-tree quarantine
  used to be committed to env-sync (566 MB observed) and made every clone
  slower. Stale in-tree quarantines from older versions are removed before the
  seed is reused; fetch/checkout/copy failures fall back to a full clone.

`ENV_SYNC_SEED=0` disables the seed cache (documented rollback switch).
`ENV_SYNC_SEED_ORIGIN` and `ENV_SYNC_SEED_FETCH_TIMEOUT` /
`ENV_SYNC_SEED_CLONE_TIMEOUT` keep their historical names.

Token rescue (`token_overlay` / `token_overlay_api`) copies only missing
`tg*.env` files from the branch; it never overwrites credentials restored by the
chosen source. This preserves `/addbots` tokens when a release fallback is used.

---

## 7. Environment variables

### Core paths

| Variable | Default | Meaning |
| --- | --- | --- |
| `HOME` | process home | environment root |
| `SESSIONS_DIR` | `$HOME/work/sessions` | records and `opencode` checkout |
| `TARGETS_DIR` | `$HOME/work/targets` | target workspaces |
| `SESSIONS_REPO` | `Hi0721yep/ocs` | release repository |
| `SNAPSHOT_STATE_DIR` | `/tmp/opencode/snapshot` | build/download staging |
| `SNAPSHOT_TAG` / `ENV_TAG` | `env` | primary release tag |
| `SESSIONS_FALLBACK_TAG` | `env-safe` | insurance release tag |
| `RUNNER_TEMP` | `/tmp` | durable marker directory |
| `CI_RECOVERY` | `0` | `1` skips target restore and clears targets |

### Capture / retention

| Variable | Default | Meaning |
| --- | --- | --- |
| `SPLIT_SIZE` / `SNAPSHOT_SPLIT_SIZE` | `256m` | object split size (capped at 1536 MiB) |
| `SNAPSHOT_KEEP_GENERATIONS` | `2` | generations retained (1–6) |
| `SNAPSHOT_PRUNE_GRACE_HOURS` | `1` | do not delete newer objects |
| `SNAPSHOT_ENV_MAX_AGE_HOURS` | `24` | fail-closed age for release-only boot |
| `SNAPSHOT_ENV_FULL_CAPTURE` | `auto` | `auto` / `always` / `never` |
| `SNAPSHOT_ENV_PACK_INTERVAL_HOURS` | `12` | carry window for `auto` |
| `SNAPSHOT_REPO_BUNDLE_KEEP` | `1` | newest `repo-bundles` archive(s) to keep per label; `0` disables pruning |
| `SNAPSHOT_UPLOAD_JOBS` | `4` | concurrent single-object `gh release upload` processes |
| `SNAPSHOT_PRUNE_JOBS` | `4` | parallel delete batch size |
| `SNAPSHOT_STRICT_TARGET_FP` | `0` | `1` makes a fingerprint mismatch fatal |
| `SNAPSHOT_TARGET_STASH_GC` | `1` | `0` keeps reclaimed stash objects (no one-time `git gc`) |
| `SNAPSHOT_DISABLE_ENV_SYNC` | `0` | `1` skips the branch push (debug) |

### Restore / network

| Variable | Default | Meaning |
| --- | --- | --- |
| `SNAPSHOT_NETWORK_DEADLINE` | `600` | overall `fetch-asset.sh` budget |
| `RESTORE_ENV_DEADLINE` | `720` | env clone/rsync/tar budget |
| `RESTORE_TARGETS_DEADLINE` | `480` | targets tar budget |
| `ENV_SYNC_MAX_AGE_MIN` | `1440` | branch older than this is not preferred |
| `ENV_SYNC_CLONE_TIMEOUT` | `300` | branch clone/checkout timeout (two attempts stay inside the 720s restore budget) |
| `ENV_SYNC_CLONE_ATTEMPTS` | `2` | clone attempts |
| `ENV_SYNC_SEED_FETCH_TIMEOUT` | `60` | seed incremental `git fetch` timeout |
| `ENV_SYNC_SEED_CLONE_TIMEOUT` | `300` | historical fallback for clone timeout |
| `ENV_SYNC_SEED` | `1` | `0` disables the seed cache |
| `ENV_SYNC_SEED_DIR` | `/tmp/opencode/env-sync-repo` | seed worktree |
| `ENV_SYNC_ORIGIN` / `ENV_SYNC_SEED_ORIGIN` | `https://github.com/<repo>.git` | branch remote |
| `ENV_ALLOW_STALE_RELEASE` | `0` | break-glass for an older release |
| `ENV_SNAPSHOT_ALLOW_PUBLIC` / `ENV_SYNC_ALLOW_PUBLIC` | `0` | allow publishing to a public repo (tests only) |

`ENV_SYNC_WAIT_SECONDS` (default `8`) and `ENV_SYNC_TIMEOUT` (default `180`)
are passed through to the bridge's own `env-sync.sh` during the run-end push.

---

## 8. Failure modes and recovery

| Symptom | Cause | Behaviour / recovery |
| --- | --- | --- |
| Manifest present but objects missing | cancelled upload before manifest, or manual deletion | `valid_manifests` skips the generation; next one is tried. `snapshotctl verify <gen>` reports it. |
| SHA/size mismatch | truncated range, stale page, tampering | exact object is re-downloaded once; a second failure is an integrity error. Env restore fails closed; targets keep the baseline. |
| `quick_check` fails | corrupt/truncated DB | candidate rejected before apply; env fails closed if no clean candidate. |
| Same-size/same-mtime DB not updated | rsync quick check | impossible: DB is excluded from rsync and installed by hash/rename. |
| Stale `-wal`/`-journal` replayed against a new DB | interrupted old sidecar copy | sidecars are moved aside before rename; crash recovery discards them when the new hash is live. |
| Crash during DB install | SIGKILL/power loss | `.<name>.install.json` restores the old generation or completes the new one. |
| Torn target/records apply | failure mid-swap | rename-based backups are rolled back in reverse order. |
| Stale release would overwrite fresh branch | branch newer than release | restore fails closed; set `ENV_ALLOW_STALE_RELEASE=1` only deliberately. |
| Branch probe fails | GitHub API outage | branch is attempted first; release fallback allowed if the attempt fails. |
| env-sync clone times out | branch tree contains a large `.git.invalid-*` or the network is slow | 300s timeout with one retry; stale in-worktree quarantines are removed before seeding and the next bridge push drops them from the branch. If the branch is fresher than every release, the step fails closed. |
| Release-only boot too old | branch missing and release > 24h | fail closed; refresh the branch/release. |
| Missing `gh`/`git`/`tar`/`split`/`rsync` | broken runner image | preflight fails with the exact missing tool. |
| Insufficient disk | large archive/staging | preflight reports required vs available bytes before downloading. |
| Bridge code newer than git main | R2925 regression | restore fails; commit the code to main before restoring. |
| Publish fails after branch push | transient GitHub error | command returns 0 (branch durable); previous generation remains authoritative. |
| Publish fails without branch push | packaging/upload failure | command returns 1; previous generation remains authoritative. |

### Manual operations

```bash
cd .github/scripts

# List generations (newest first)
python3 snapshotctl.py list --limit 10

# Download and verify every object in one generation
python3 snapshotctl.py verify 20261124T102402Z-r4242-a1-24018e

# Prune to the newest two generations
python3 snapshotctl.py prune --keep 2

# Restore locally (does not run the repository bootstrap)
python3 snapshotctl.py restore-env
python3 snapshotctl.py restore-targets
```

`verify` uses the same download/verification path as restore, so it is the
fastest way to confirm whether a release is intact before blaming restore.

To recover a torn upload: do not delete the manifest manually. Re-run the
snapshot; the new generation has fresh object names. Old unreferenced objects
are removed by the next prune after the grace period.

---

## 9. Testing

All tests are offline. They use a fake `gh` or a local bare git remote; no
network, no `sqlite3` CLI, no Node/Bun.

```bash
cd .github/scripts
python3 -m unittest discover -s snapshot/tests -p 'test_*.py'
bash restore-guard.test.sh
bash env-sync-seed.test.sh
```

The shell suites are shims: they run the Python matrices and keep the remaining
shell/network static checks (bounded `fetch-asset.sh`, restore heartbeat,
workflow timeout, immutable long-lived scripts, manifest-last publish order,
`bash -n`). Both are invoked by `iterate.yml` before `gh` is installed.

Test coverage highlights:

* `test_snapshot.py` — publish/restore end to end, carried sections, legacy
  packages, tampered objects, manifest validation, generation immutability,
  repo-bundle archive retention.
* `test_capture.py` — `HOME_EXCLUDES` drift against `env-sync.sh`, real tar
  omission, historical fingerprint formula, env_db long-window compression.
* `test_pack.py` — SQLite same-size replacement, WAL-source incoming-sidecar
  cleanup, stale rollback-journal removal, crash recovery before/after rename,
  invalid journal safety, verified-source move/EXDEV fallback, corrupt tar
  stderr, long-window zstd round trip, tar long-window create/extract.
* `test_pin_refs.py` — real `pin-snapshot-refs.sh` runs against a fake
  `SNAP_ROOT`/DB: first-boot pin, incremental second boot, pruned-ref replay,
  rolled-back DB replay without deleting refs, unreadable DB fails open.
* `test_guards.py` — freshness preference, unknown-probe behaviour,
  stale-release break-glass, absence age guard, bridge version guard, env var
  compatibility.
* `test_envsync.py` — branch apply, credential protection, seed fetch/hardlink/
  quarantine, DB formats, token overlay.
* `test_stream_restore.py` — streaming handshake: a page is only fed to tar
  after rename(2) publish, size/SHA-256 verification, a dead downloader or
  missing page aborts with its own error, and a corrupt page retries once
  through download-then-extract.

---

## 10. Security and privacy

The release contains the whole `$HOME` and every chat message. Publishing it to
a public repository is an unrecoverable leak. `snapshot` verifies
`gh repo view --json isPrivate` and refuses to publish unless
`ENV_SNAPSHOT_ALLOW_PUBLIC=1` is set for a deliberate test.

`HOME_EXCLUDES` keeps local credentials out of the archive. The apply path also
excludes `~/.ssh`, `~/.config/gh`, `~/.gitconfig`, `~/.git-credentials` and
`work/`, so a package can never overwrite the live copies. Token rescue only
adds files that are missing.

The install journal and generated credentials are written with mode `0600`.
Downloaded objects live under `SNAPSHOT_STATE_DIR` and are removed after use.

---

## 11. Design notes for maintainers

* **Do not make object names mutable.** Generation-scoped names are the entire
  atomicity argument. Reusing `meta.json` or a mutable pointer reintroduces torn
  packages.
* **Do not upload the manifest early.** It is the commit marker. A manifest must
  never exist before every referenced object is verified remotely.
* **Do not let `rsync` write the DB.** Same-size/same-second files and stale WAL
  sidecars are silent data-loss bugs. Use `install_sqlite_file`.
* **Keep `HOME_EXCLUDES` aligned with `env-sync.sh`.** The drift test is the
  guard; update both files together.
* **Carried sections keep the original `carried_from` generation.** Rewriting it
  to the previous generation makes the manifest reference names that do not
  exist.
* **Preserve the fingerprint formula.** A rolling deployment must be able to
  verify indexes written by the old shell implementation. The test pins GNU
  `sha256sum` escaping and the exact `find | sort -z | sha256sum` byte stream.
* **Prefer fail-closed for integrity, fail-open for availability.** A checksum
  or `quick_check` failure is corruption/tampering and must fail the step. A
  network timeout may fall back to the baseline rather than blocking the run.
* **Every network leg needs a deadline.** The restore runs in parallel with the
  workspace restore under a 15-minute workflow ceiling; a wedged clone must not
  consume the job budget.
