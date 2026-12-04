#!/usr/bin/env bash
# Offline regression for the restore safety net and the network bounds.
#
# The restore implementation moved from inline bash in restore-env.sh to
# snapshot/*.py.  The behavioural matrix therefore runs as Python unit tests
# (no network, no gh): freshness decisions, stale-release refusal, bridge
# version guard, SQLite install/recovery and corrupt-archive diagnostics.
# The remaining static checks below pin the shell/network contracts that did
# not move: bounded downloads, restore heartbeats, immutable long-lived
# scripts, and the workflow-level ceiling.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

checks=0
fail=0
ck() {
  local name="$1" cond="$2"
  checks=$((checks + 1))
  if [ "$cond" = 1 ]; then
    echo "PASS  $name"
  else
    echo "FAIL  $name"
    fail=1
  fi
}

run_py() {
  local name="$1"; shift
  checks=$((checks + 1))
  if ( cd "$HERE" && PYTHONPATH="$HERE" python3 -m unittest -v "$@" ); then
    echo "PASS  $name"
  else
    echo "FAIL  $name"
    fail=1
  fi
}

# Behavioural guards (offline).
run_py "python: freshness/absence/bridge guards" snapshot.tests.test_guards
run_py "python: R2969/R3087 env-sync probe/apply contract" snapshot.tests.test_envsync
run_py "python: SQLite install/recovery + archive diagnostics" snapshot.tests.test_pack
run_py "python: R2959 tar rc=1 白名单门禁" snapshot.tests.test_capture
run_py "python: R2960 pre-pack 目标索引漂移门禁" snapshot.tests.test_targets_index
run_py "python: R3183 工作区别名符号链接恢复" snapshot.tests.test_target_aliases
run_py "python: R3184 工作根新仓库自动收养" snapshot.tests.test_workdir_adoption
run_py "python: R3220 snapshot ref pin marker 增量/自愈" snapshot.tests.test_pin_refs
run_py "python: R3223 候选清单批量拉取/store 复用" snapshot.tests.test_manifest_bulk
# R3223（D6）：恢复候选曾按代逐个 `gh release download`，且 v3/legacy 各建一个
# store 重复 release/assets 列表。批量 glob + 失败逐件回退 + 每 tag 单 store 必须
# 与行为夹具一起锁住，否则候选阶段会随代数线性变慢。
ck "R3223 候选清单批量拉取与 store 复用仍在" \
  "$(grep -Fq 'def _download_manifests_bulk(self, dest_dir: Path) -> None:' "$HERE/snapshot/store.py" \
     && grep -Fq '"snapshot.*.json"' "$HERE/snapshot/store.py" \
     && grep -Fq 'bulk_ok and path.is_file()' "$HERE/snapshot/store.py" \
     && grep -Fq 'def store_for(tag: str) -> ReleaseStore:' "$HERE/snapshot/restore.py" \
     && grep -Fq 'class ManifestBulkTest(unittest.TestCase):' "$HERE/snapshot/tests/test_manifest_bulk.py" \
     && grep -Fq 'def test_bulk_failure_falls_back_to_per_manifest_download' "$HERE/snapshot/tests/test_manifest_bulk.py" \
     && echo 1 || echo 0)"
# R3206（D6）：32MiB 块把 4KiB 页变化放大成整块重推。1MiB/5 位块名要求读侧
# 按数字解析（旧 2 位兼容），缺口 fail-closed，且块表示不得漏进恢复后的 $HOME。
ck "R3206 多位数 env-sync 块恢复本体/夹具仍在" \
  "$(grep -Fq 'env-sync-chunks-multidigit' "$HERE/snapshot/pack.py" \
     && grep -Fq 'def _numbered_db_chunks(db: Path, *, compressed: bool) -> list[Path]:' "$HERE/snapshot/pack.py" \
     && grep -Fq 'env-sync db chunk sequence has a gap' "$HERE/snapshot/pack.py" \
     && grep -Fq 'opencode.db.[0-9]*.part*' "$HERE/snapshot/envsync.py" \
     && grep -Fq 'class ReconstructDbChunksTest(unittest.TestCase):' "$HERE/snapshot/tests/test_pack.py" \
     && grep -Fq 'def test_chunk_index_gap_fails_closed' "$HERE/snapshot/tests/test_pack.py" \
     && grep -Fq 'def test_multidigit_zstd_chunks_are_reconstructed_and_removed' "$HERE/snapshot/tests/test_envsync.py" \
     && echo 1 || echo 0)"
# R3184（D6）：`$HOME/work` 被 env 快照排除，新建仓库不自动迁入 TARGETS_DIR 就会
# 在下一轮恢复后消失。收养、别名合并、索引/refresh 接线、回滚与文档必须一起钉住。
ck "R3184 工作根新仓库自动收养/别名/索引接线仍在" \
  "$(grep -Fq 'def adopt_work_targets(cfg: Config) -> list[str]:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'SNAPSHOT_ADOPT_WORK_TARGETS' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'if adopt_work_targets(cfg):' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'return index_targets(cfg)' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'cfg.sessions_dir.resolve()' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def test_adopts_new_repo_and_records_alias' "$HERE/snapshot/tests/test_workdir_adoption.py" \
     && grep -Fq 'def test_adopted_alias_survives_capture_and_restore' "$HERE/snapshot/tests/test_workdir_adoption.py" \
     && grep -Fq 'def test_skips_configured_sessions_and_workspace_paths' "$HERE/snapshot/tests/test_workdir_adoption.py" \
     && grep -Fq 'def test_symlink_failure_rolls_the_move_back' "$HERE/snapshot/tests/test_workdir_adoption.py" \
     && grep -Fq 'SNAPSHOT_ADOPT_WORK_TARGETS' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R2985（D6）：run_py 只跑模块；删空测试类后 `Ran 0 tests` 仍返回 0。行为测试
# 本体必须和生产字面量一起钉住，否则「门禁自保护」只锁了一半。
ck "R2985 R2959/R2960 行为测试类与方法仍在（门禁自保护）" \
  "$(grep -Fq 'class TarCreateExitCodeTest(unittest.TestCase):' "$HERE/snapshot/tests/test_capture.py" \
     && grep -Fq 'class RefreshFingerprintsTest(unittest.TestCase):' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_branch_remote_nested_drift_reindexes' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_existing_non_git_target_is_dropped_from_index' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_slim_target_losing_git_is_dropped_before_pack' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_entries_for_capture_skips_non_git_target' "$HERE/snapshot/tests/test_targets_index.py" \
     && echo 1 || echo 0)"
# R3093（D6）：目标目录丢失 .git 后旧 slim 元数据仍留在 index，下一次恢复
# 会把旧历史重新挂回；refresh 只刷 fp 掩盖漂移。生产清理/漂移判据与夹具一起锁。
ck "R3093 丢失 .git 的现有目标必须从索引移除/恢复不复活旧历史" \
  "$(grep -Fq 'drop non-git target' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'not (target / ".git").exists()' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'is not a git workspace' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def test_existing_non_git_target_is_dropped_from_index' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_slim_target_losing_git_is_dropped_before_pack' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_entries_for_capture_skips_non_git_target' "$HERE/snapshot/tests/test_targets_index.py" \
     && echo 1 || echo 0)"
# R3120（D6）：slim 包不带 .git；暂存 blob 与 linked worktree 的 worktrees
# 元数据只在 .git 里。生产回退判据与两条端到端恢复夹具必须一起钉住。
ck "R3120 slim 丢失暂存/linked worktree 状态必须回退全量" \
  "$(grep -Fq 'def _has_staged_changes(repo_dir: Path) -> bool:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def _has_linked_worktree(repo_dir: Path) -> bool:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def _slim_loses_git_state(repo_dir: Path) -> bool:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'and not _slim_loses_git_state(target)' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def test_staged_index_forces_full_mode_and_survives_restore' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_linked_worktree_forces_full_mode_and_survives_restore' "$HERE/snapshot/tests/test_targets_index.py" \
     && echo 1 || echo 0)"
# R3130（D6）：index_targets 到 pack 之间仍有一个窗口；此时才出现的暂存差异/
# 冲突/链接工作树不能被 refresh_fingerprints 忽略。pre-pack refresh 必须复用
# _slim_loses_git_state 重新判定，否则 slim 包排除 .git 后 staged blob 被 HEAD 覆盖。
ck "R3130 pre-pack refresh 必须重新检查暂存/linked worktree 状态" \
  "$(grep -Fq 'def refresh_fingerprints(cfg: Config) -> dict[str, Any]:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'and _slim_loses_git_state(target)' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'if _has_unmerged(repo_dir):' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def test_refresh_rechecks_staged_index_before_pack' "$HERE/snapshot/tests/test_targets_index.py" \
     && echo 1 || echo 0)"
# R3139（D6）：全量包带 .git/index；fingerprint 只看工作树，暂存 blob 与
# 工作树相同或已覆盖回 HEAD 时 fp 不变。carry key 若不含 index，旧包被复用，
# 恢复后暂存版本静默退回 HEAD。锁 index 摘要、carry key 字段与端到端夹具。
ck "R3139 全量目标暂存 index 变化必须重打包 targets" \
  "$(grep -Fq 'def index_digest(repo_dir: Path) -> str:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'return hashlib.sha256(proc.stdout or b"").hexdigest()' "$HERE/snapshot/targets_index.py" \
     && grep -Fq '"index": str(entry.get("index") or "")' "$HERE/snapshotctl.py" \
     && grep -Fq 'entry["index"] = index_digest(cfg.targets_dir / str(entry.get("dir") or ""))' "$HERE/snapshotctl.py" \
     && grep -Fq 'def test_full_target_staged_index_change_forces_targets_repack' "$HERE/snapshot/tests/test_snapshot.py" \
     && echo 1 || echo 0)"
# R3229（D6）：slim 不再因为本地分支/用户 stash 回退全量。origin 可达的 ref
# 按 SHA 取回，其余 ref 和 stash reflog 写入 target-bundles/；bundle 缺失/
# 校验失败必须 fail closed。tag/notes 仍无重建契约，继续保留整份 .git。
# 失效的 linked-worktree 指针（gitdir 已 prune）不携带元数据，不能钉死全量；
# 指针本身必须随工作树原样恢复。shallow 克隆的 stash 基座是 `.git/shallow`
# 边界，恢复必须先取回边界并写入 shallow 再解 bundle，否则 fetch 缺少父提交。
# 锁计划/恢复生产本体、嵌套 bundle、carry 摘要、重启漂移与端到端夹具。
ck "R3229/R3256 slim 本地 refs/stash 由 pack/bundle 重建且缺失即失败" \
  "$(grep -Fq 'def plan_refs(' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'def restore_refs(' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'def _live_gitfile_dir(path: Path) -> Path | None:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def _shallow_commits(repo_dir: Path, revs: list[str]) -> list[str] | None:' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'bundle_shallow' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'allow_bundled_current=True' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def _bundle_intact(cfg: Config, info: dict[str, Any]) -> bool:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def _refs_drifted(cfg: Config, repo_dir: Path, info: dict[str, Any]) -> bool:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def _cleanup_bundles(bundle_dir: Path, keep: set[str]) -> None:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def _create_local_ref_pack(' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'def _install_local_ref_pack(' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'pack_idx_sha256' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'raise SnapshotError(f"slim restore: local-ref bundle is missing: {bundle_rel}")' "$HERE/snapshot/target_refs.py" \
     && grep -Fq '"refs_digest": str(entry.get("refs_digest") or "")' "$HERE/snapshotctl.py" \
     && grep -Fq 'def test_local_branch_is_bundled_and_survives_restore' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_local_tag_still_forces_full_mode_and_survives_restore' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_nested_current_branch_is_bundled_and_survives_restore' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_nested_bundled_current_with_stash_survives_restore' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_missing_pack_fails_closed' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_tampered_pack_during_restore_fails_closed' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_restored_pack_uses_prebuilt_index' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_tampered_pack_index_during_restore_fails_closed' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_dangling_gitfile_does_not_force_full_mode' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_shallow_stash_bundle_marks_boundary_and_survives_restore' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_missing_target_keeps_its_pack' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_local_only_nested_repo_keeps_git_in_parent_tar' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_refresh_recreates_tampered_pack' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'R3229' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3159（D6）：`git branch -r --contains` 同时列出 upstream 等其它 remote；
# slim 恢复只从记录的 origin 取对象。commit 仅 upstream 可达时旧判据误选
# slim，恢复落合成提交、真实历史被替换。锁 origin 过滤与端到端夹具。
ck "R3159 slim 可达性必须只认 origin" \
  "$(grep -Fq 'line.strip().startswith("origin/")' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'def test_commit_only_on_other_remote_forces_full_mode_and_survives_restore' "$HERE/snapshot/tests/test_targets_index.py" \
     && echo 1 || echo 0)"
# R3227（D6）：内部快照 stash 只是工作树副本，tar/index 已覆盖；它们会让 .git
# 每轮膨胀并永久触发全量模式。清理只认 snapshot 自己的 reflog/标题，gc 必须
# 避开只有 index 引用的暂存 blob。生产判据、用户 stash 保护、gc 跳过与文档一起锁。
ck "R3227 内部 snapshot stash 清理不得误删用户 stash 或暂存 blob" \
  "$(grep -Fq 'def _snapshot_stash_refs(repo_dir: Path) -> list[str]:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'if reflog == "snapshot" and _SNAPSHOT_STASH_SUBJECT_RE.fullmatch(subject):' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def _prune_snapshot_stashes(repo_dir: Path) -> int:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'pruned_stashes = _prune_snapshot_stashes(target)' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def _reclaim_stash_objects(repo_dir: Path) -> None:' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'SNAPSHOT_TARGET_STASH_GC' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'if _has_staged_changes(repo_dir) or _has_unmerged(repo_dir):' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def test_internal_snapshot_stash_is_pruned_and_user_stash_survives' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_user_stash_whose_message_starts_with_snapshot_is_preserved' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_stash_cleanup_keeps_index_only_blobs' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_stash_gc_can_be_disabled' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'def test_dirty_worktree_survives_without_snapshot_stash' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'R3227' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3228（D6）：`gh release upload` 单次调用内部串行传文件；按批调用只是把
# 串行搬进一次 CLI。必须一对象一进程并发，manifest 仍然最后上传。
# 实测 1/2/4/8 进程每个 GiB 13.3/7.8/5.8/5.6s。
ck "R3228 对象上传必须一进程一对象并发，manifest 仍最后" \
  "$(grep -Fq 'R3228' "$HERE/snapshot/store.py" \
     && grep -Fq 'workers = min(jobs, len(to_upload))' "$HERE/snapshot/store.py" \
     && grep -Fq 'pool.submit(self._upload_batch, [path]): path for path in to_upload' "$HERE/snapshot/store.py" \
     && grep -Fq 'f"upload failed for {len(failures)} object(s)' "$HERE/snapshot/store.py" \
     && grep -Fq 'class UploadConcurrencyTest(unittest.TestCase):' "$HERE/snapshot/tests/test_snapshot.py" \
     && grep -Fq 'def test_objects_are_uploaded_one_per_process_in_parallel' "$HERE/snapshot/tests/test_snapshot.py" \
     && grep -Fq 'R3228' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3234（D6）：浅克隆的多棵 shallow 子图互不连通，本地 `branch -r
# --contains` 看不到 origin 已服务的提交。必须用 dry-run want 证明再判 slim，
# 否则 proxyip 的 400MB .git 会永远钉在目标包里。R3259 起探测在临时 bare
# 仓库里按 URL 执行，避免目标仓库被写入 promisor 配置 / shallow 标记。
ck "R3234 shallow 分叉边界按 origin 可服务判 slim，探测隔离在临时仓库" \
  "$(grep -Fq 'R3234' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'def _origin_can_serve(repo_dir: Path, commit: str) -> bool:' "$HERE/snapshot/target_refs.py" \
     && grep -Fq '"--dry-run",' "$HERE/snapshot/target_refs.py" \
     && grep -Fq '"--filter=tree:0",' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'tempfile.TemporaryDirectory(prefix="snapshot-origin-probe-")' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'return _origin_can_serve(repo_dir, commit)' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'url = git_text(repo_dir, "remote", "get-url", "origin", timeout=15)' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'if not url:' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'def test_shallow_head_behind_split_boundary_stays_slim' "$HERE/snapshot/tests/test_targets_index.py" \
     && grep -Fq 'R3234' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3241（D9）：DB 长到 1.4GB 后 -8 实测 8.5-9.2s，-3 只要 3.3s 且只多
# 27.6MiB（上传+下载约 0.8s）。压缩级别必须锁在实测点，长窗口不能丢。
ck "R3241 env_db 压缩级别按实测降到 3，长窗口仍保留" \
  "$(grep -Fq 'DB_ZSTD_LEVEL = 3' "$HERE/snapshot/capture.py" \
     && grep -Fq 'DB_ZSTD_LONG_WINDOW = 27' "$HERE/snapshot/capture.py" \
     && grep -Fq 'R3241' "$HERE/snapshot/capture.py" \
     && grep -Fq 'R3241' "$HERE/../../docs/snapshot.md" \
     && grep -Fq 'assertEqual(capture.DB_ZSTD_LEVEL, 3)' "$HERE/snapshot/tests/test_capture.py" \
     && echo 1 || echo 0)"
# R3236（D9）：上传必须与捕获重叠，否则 publish 阶段独占传输时间。后台
# 上传只是优化，publish 必须按远端尺寸复核，缺失/短包回退正常上传。
ck "R3236 打包中后台上传，publish 只跳过尺寸一致的已传对象" \
  "$(grep -Fq 'R3236' "$HERE/snapshotctl.py" \
     && grep -Fq 'on_home_packed=preupload' "$HERE/snapshotctl.py" \
     && grep -Fq 'preuploaded=preuploaded' "$HERE/snapshotctl.py" \
     && grep -Fq 'upload_pool.shutdown(wait=True, cancel_futures=True)' "$HERE/snapshotctl.py" \
     && grep -Fq 'on_home_packed: Callable[[Section], None] | None' "$HERE/snapshot/capture.py" \
     && grep -Fq 'preuploaded: set[str] | None' "$HERE/snapshot/store.py" \
     && grep -Fq 'preuploaded object is missing or short remotely' "$HERE/snapshot/store.py" \
     && grep -Fq 'def test_home_hook_fires_while_capture_is_running' "$HERE/snapshot/tests/test_capture.py" \
     && grep -Fq 'class PreuploadSkipTest' "$HERE/snapshot/tests/test_snapshot.py" \
     && grep -Fq 'R3236' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3237（D9）：SQLite backup 与 $HOME tar 必须并行；顺序执行白付约 6s。
ck "R3237 DB 备份与 home tar 并行，失败仍等 worker 收尾" \
  "$(grep -Fq 'R3237' "$HERE/snapshot/capture.py" \
     && grep -Fq 'thread_name_prefix="db-backup"' "$HERE/snapshot/capture.py" \
     && grep -Fq 'db_pool.submit(pack_db)' "$HERE/snapshot/capture.py" \
     && grep -Fq 'db = db_future.result()' "$HERE/snapshot/capture.py" \
     && grep -Fq 'db_pool.shutdown(wait=True, cancel_futures=True)' "$HERE/snapshot/capture.py" \
     && grep -Fq 'def test_tar_runs_while_the_db_backup_waits' "$HERE/snapshot/tests/test_capture.py" \
     && grep -Fq 'R3237' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3238（D9）：always 轮的 env-sync push 不能串在捕获前面；auto 轮必须保持
# 串行，因为 carry 方案依赖 push 结果。join 必须晚于 records/targets。
ck "R3238 always 轮 env-sync 与捕获并行，auto 轮仍串行" \
  "$(grep -Fq 'R3238' "$HERE/snapshotctl.py" \
     && grep -Fq 'thread_name_prefix="env-sync"' "$HERE/snapshotctl.py" \
     && grep -Fq 'sync_future = sync_pool.submit(_run_env_sync, cfg)' "$HERE/snapshotctl.py" \
     && grep -Fq 'if sync_future is None and not skip_env_sync:' "$HERE/snapshotctl.py" \
     && grep -Fq 'if sync_ok and env_source == "live-home":' "$HERE/snapshotctl.py" \
     && grep -Fq 'def test_always_mode_overlaps_env_sync_with_capture' "$HERE/snapshot/tests/test_snapshot.py" \
     && grep -Fq 'R3238' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3257（D9）：没有 rollover 请求时跳过 run-end push；有请求时保留 R3238
# 的并行路径，publish 失败且跳过时再用 push 兜底。
ck "R3257 无 rollover 请求跳过 env-sync，失败时兜底" \
  "$(grep -Fq 'R3257' "$HERE/snapshotctl.py" \
     && grep -Fq 'def _rollover_requests_pending' "$HERE/snapshotctl.py" \
     && grep -Fq 'run-end env-sync skipped: no pending rollover request' "$HERE/snapshotctl.py" \
     && grep -Fq 'publish failed after skipping env-sync' "$HERE/snapshotctl.py" \
     && grep -Fq 'def test_always_mode_skips_env_sync_without_rollover_request' "$HERE/snapshot/tests/test_snapshot.py" \
     && grep -Fq 'def test_publish_failure_after_skip_pushes_env_sync' "$HERE/snapshot/tests/test_snapshot.py" \
     && grep -Fq 'R3257' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3258（D9）：records 的 tar/上传必须在 targets join 后就启动，不能等 env
# 捕获结束；worker 必须先等 targets future 再读 index.json。退回 join 后
# 串行捕获或删掉失败路径的 pool 收尾都要 FAIL。
ck "R3258 records 捕获/上传与 env 捕获重叠（门禁自保护）" \
  "$(grep -Fq 'def capture_records_after_targets()' "$HERE/snapshotctl.py" \
     && grep -Fq 'records_future = records_pool.submit(capture_records_after_targets)' "$HERE/snapshotctl.py" \
     && grep -Fq 'records_section = records_future.result()' "$HERE/snapshotctl.py" \
     && grep -Fq 'if records_pool is not None:' "$HERE/snapshotctl.py" \
     && ! grep -Fq 'records_section = capture_records(cfg, build)' "$HERE/snapshotctl.py" \
     && grep -Fq 'class RecordsOverlapTest(unittest.TestCase):' "$HERE/snapshot/tests/test_perf_contract.py" \
     && grep -Fq 'def test_records_capture_and_upload_start_during_env_capture' "$HERE/snapshot/tests/test_perf_contract.py" \
     && grep -Fq 'class RecordsFailureTest(unittest.TestCase):' "$HERE/snapshot/tests/test_perf_contract.py" \
     && grep -Fq 'def test_records_failure_still_publishes_env_and_targets' "$HERE/snapshot/tests/test_perf_contract.py" \
     && grep -Fq 'R3258' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3239（D9）：refresh_fingerprints 不会重判 dirtar→slim；pre-pack 索引
# 缺失/过旧时必须整表重建，否则 R3234 的 slim 结果会被旧模式覆盖。
ck "R3239 pre-pack 索引过旧时整表重建，正常路径仍只 refresh" \
  "$(grep -Fq 'R3239' "$HERE/snapshotctl.py" \
     && grep -Fq 'index_age > 600' "$HERE/snapshotctl.py" \
     && grep -Fq 'def test_stale_prepack_index_forces_full_rebuild' "$HERE/snapshot/tests/test_snapshot.py" \
     && grep -Fq 'R3239' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3240（D9）：已结束的 R2194 验证目录排除后，归档必须同时证明
# pcb-r2194 消失、pcb-r2195 这类邻居仍保留，防止排除规则退化成前缀误伤。
ck "R3240 release env 排除 pcb-r2194，保留同名前缀邻居" \
  "$(grep -Fq 'R3240' "$HERE/snapshot/capture.py" \
     && grep -Fq '"./pcb-r2194"' "$HERE/snapshot/capture.py" \
     && grep -Fq 'pcb-r2194/shards-r2194/part.json' "$HERE/snapshot/tests/test_capture.py" \
     && grep -Fq 'pcb-r2195/keep.json' "$HERE/snapshot/tests/test_capture.py" \
     && grep -Fq 'R3240' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3242（D9）：成功恢复后的 1.5GB stage 删除不能挡在 bootstrap 前面；
# 失败候选必须继续同步删除，且危险根路径不能被 defer 绕过。
ck "R3242 成功恢复后 stage 异步删除，失败候选仍同步" \
  "$(grep -Fq 'def defer_remove_tree' "$HERE/snapshot/util.py" \
     && grep -Fq 'defer_remove_tree(stage)' "$HERE/snapshot/restore.py" \
     && grep -Fq 'applied = True' "$HERE/snapshot/restore.py" \
     && grep -Fq 'def test_defer_real_rm_eventually_removes_trash' "$HERE/snapshot/tests/test_perf_contract.py" \
     && grep -Fq 'def test_defer_refuses_unsafe_root' "$HERE/snapshot/tests/test_perf_contract.py" \
     && grep -Fq 'R3242' "$HERE/../../docs/snapshot.md" \
     && echo 1 || echo 0)"
# R3009（D6）：旧 slim 包 carry 判据此前只比工作树 fp，commit 变不可达时
# 恢复落本地 fallback。行为测试 + 两处生产本体必须一起钉住。
ck "R3009 slim 包可达性行为/生产本体仍在（门禁自保护）" \
  "$(grep -Fq 'def test_slim_target_losing_remote_reachability_forces_targets_repack' "$HERE/snapshot/tests/test_snapshot.py" \
     && grep -Fq 'and _commit_on_remote(target, commit)' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'def _entry_carry_key(entry: dict) -> str:' "$HERE/snapshotctl.py" \
     && grep -Fq 'pairs = sorted(_entry_carry_key(entry) for entry in entries)' "$HERE/snapshotctl.py" \
     && echo 1 || echo 0)"
# R2995（D2）：同秒发布的 generation 排序此前依赖随机 token，偶发把旧包当
# 最新包。行为测试类 + 生产单调时钟字面量必须一起钉住，删任一侧都 FAIL。
ck "R2995 generation 单调 token 行为/生产本体仍在（门禁自保护）" \
  "$(grep -Fq 'class GenerationOrderTest(unittest.TestCase):' "$HERE/snapshot/tests/test_capture.py" \
     && grep -Fq 'def test_same_second_generations_sort_in_publish_order' "$HERE/snapshot/tests/test_capture.py" \
     && grep -Fq 'def test_same_second_publishes_order_by_generation_not_random_token' "$HERE/snapshot/tests/test_snapshot.py" \
     && grep -Fq 'time.time_ns() % 1_000_000_000' "$HERE/snapshot/capture.py" \
     && echo 1 || echo 0)"
run_py "python: immutable generation publish/restore" snapshot.tests.test_snapshot
run_py "python: R2943 save/restore perf contract" snapshot.tests.test_perf_contract
# R3023（D6）：nested slim 重建循环此前只有顶层 fetch 的静态锁，嵌套分支无
# 行为测试。直接调用生产 _rebuild_slim() 覆盖 nested .git/HEAD/depth-1/工作树。
run_py "python: R3023 nested slim 重建生产行为" snapshot.tests.test_restore_nested
# R3247（D9）：slim 恢复只取 commit/tree，blob 由 promisor 懒加载；真实 git
# 覆盖 tree-only 包、懒加载、无 filter 服务器和失败回退。
run_py "python: R3247 blobless slim fetch" snapshot.tests.test_restore_blobless

# R3023（D6）：行为测试类 + 生产 nested fetch/update-ref 循环必须一起钉住；
# 删任一处后 run_py 仍能 Ran 1 test OK 或静态锁漏掉嵌套分支。
ck "R3023 nested slim 重建行为/生产本体仍在（门禁自保护）" \
  "$(grep -Fq 'def test_nested_slim_rebuild_uses_production_fetch_and_update_ref' "$HERE/snapshot/tests/test_restore_nested.py" \
     && grep -Fq 'restore._rebuild_slim(' "$HERE/snapshot/tests/test_restore_nested.py" \
     && grep -Fq 'fetch_blobless(sub, "-q", "--depth=1", "origin", commit, timeout=60)' "$HERE/snapshot/restore.py" \
     && grep -Fq '_slim_attach(sub, commit, branch, origin_tracking=True)' "$HERE/snapshot/restore.py" \
     && echo 1 || echo 0)"
# R3247（D6）：行为和实现必须一起钉住；删测试或把 filter/回退删掉都要 FAIL。
ck "R3247 blobless slim fetch 生产本体仍在（门禁自保护）" \
  "$(grep -Fq 'class BloblessSlimRebuildTest(unittest.TestCase):' "$HERE/snapshot/tests/test_restore_blobless.py" \
     && grep -Fq 'def test_rebuild_fetches_trees_only_and_lazily_reads_blob' "$HERE/snapshot/tests/test_restore_blobless.py" \
     && grep -Fq 'fetch_blobless(' "$HERE/snapshot/restore.py" \
     && grep -Fq 'fetch_blobless(' "$HERE/snapshot/target_refs.py" \
     && grep -Fq 'fetch", "--filter=blob:none"' "$HERE/snapshot/util.py" \
     && grep -Fq 'return git(repo, "fetch", *args, timeout=timeout)' "$HERE/snapshot/util.py" \
     && echo 1 || echo 0)"
# R3248/R3250（D6）：targets 打包与索引刷新都在 worker 内、和 env 捕获并行；
# 删掉重叠测试或把任一步移回 env 之前/之后都要 FAIL。
ck "R3248/R3250 targets+索引/env 并行捕获生产本体仍在（门禁自保护）" \
  "$(grep -Fq 'class CaptureOverlapTest(unittest.TestCase):' "$HERE/snapshot/tests/test_perf_contract.py" \
     && grep -Fq 'def test_targets_pack_overlaps_env_capture' "$HERE/snapshot/tests/test_perf_contract.py" \
     && grep -Fq 'targets_future = targets_pool.submit(capture_targets_beside_env)' "$HERE/snapshotctl.py" \
     && grep -Fq 'targets_future.result()' "$HERE/snapshotctl.py" \
     && grep -Fq 'refresh_fingerprints(cfg)' "$HERE/snapshotctl.py" \
     && echo 1 || echo 0)"
# R3251（D6）：slim 目标重建并行；删掉重叠测试或退回顺序循环都要 FAIL。
ck "R3251 slim 目标并行重建生产本体仍在（门禁自保护）" \
  "$(grep -Fq 'class TargetRebuildOverlapTest(unittest.TestCase):' "$HERE/snapshot/tests/test_restore_blobless.py" \
     && grep -Fq 'def test_slim_rebuilds_run_concurrently' "$HERE/snapshot/tests/test_restore_blobless.py" \
     && grep -Fq 'thread_name_prefix="target-rebuild"' "$HERE/snapshot/restore.py" \
     && grep -Fq 'pool.submit(_rebuild_slim, cfg, entry)' "$HERE/snapshot/restore.py" \
     && echo 1 || echo 0)"
# R3253（D6）：targets 预上传在打包 worker 内启动；退回 join 之后再上传要 FAIL。
ck "R3253 targets 预上传在 worker 内启动（门禁自保护）" \
  "$(grep -Fq 'target preupload submission failed' "$HERE/snapshotctl.py" \
     && grep -Fq 'preupload(section)' "$HERE/snapshotctl.py" \
     && ! grep -Fq 'preupload(targets_section)' "$HERE/snapshotctl.py" \
     && grep -Fq 'class TargetPreuploadOverlapTest(unittest.TestCase):' "$HERE/snapshot/tests/test_perf_contract.py" \
     && grep -Fq 'def test_targets_preupload_starts_during_env_capture' "$HERE/snapshot/tests/test_perf_contract.py" \
     && echo 1 || echo 0)"
# R3249（D6）：DB 备份+压缩同 worker 且与 $HOME tar 重叠；删测试或退回
# tar 结束后再压缩都要 FAIL。
ck "R3249 env_db 压缩与 \$HOME tar 并行（门禁自保护）" \
  "$(grep -Fq 'class EnvDbCompressOverlapTest(unittest.TestCase):' "$HERE/snapshot/tests/test_capture.py" \
     && grep -Fq 'def test_db_compress_starts_while_tar_is_still_running' "$HERE/snapshot/tests/test_capture.py" \
     && grep -Fq 'def pack_db() -> Section:' "$HERE/snapshot/capture.py" \
     && grep -Fq 'db_future = db_pool.submit(pack_db)' "$HERE/snapshot/capture.py" \
     && grep -Fq 'return _compress_db(build, db_path, cfg)' "$HERE/snapshot/capture.py" \
     && echo 1 || echo 0)"

# R2972/R2973（D6）：行为测试模块必须和生产字面量一起被钉住，删测试类或
# 回退白名单/重索引分支后仍全绿属门禁自保护缺口。
ck "R2959 tar rc=1 白名单生产分支仍在" \
  "$(grep -Fq 'changed = any("file changed as we read it" in line for line in lines)' "$HERE/snapshot/pack.py" \
     && grep -Fq 'if proc.returncode == 1 and benign:' "$HERE/snapshot/pack.py" \
     && grep -Fq 'raise SnapshotError(f"{label} failed rc={proc.returncode}' "$HERE/snapshot/pack.py" \
     && echo 1 || echo 0)"
ck "R2960 pre-pack 漂移回退生产分支仍在" \
  "$(grep -Fq 'return index_targets(cfg)' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 'drifted: list[str] = []' "$HERE/snapshot/targets_index.py" \
     && grep -Fq 're-indexing before pack' "$HERE/snapshot/targets_index.py" \
     && echo 1 || echo 0)"
ck "R2973 编排级 rc_t/rc_e/rc_i 汇总与总失败分支仍在" \
  "$(grep -Fq 'rc_t=0; finish_task targets || rc_t=$?' "$HERE/restore-workspace.sh" \
     && grep -Fq 'rc_e=0; finish_task env || rc_e=$?' "$HERE/restore-workspace.sh" \
     && grep -Fq 'rc_i=0; finish_task toolchain || rc_i=$?' "$HERE/restore-workspace.sh" \
     && grep -Fq 'if [ "$rc_t" != 0 ] || [ "$rc_e" != 0 ] || [ "$rc_i" != 0 ]; then' "$HERE/restore-workspace.sh" \
     && echo 1 || echo 0)"

# Static safety checks: every network leg must stay bounded.
ck "restore-workspace streams live task output" \
  "$(grep -Fq 'stream_filter' "$HERE/restore-workspace.sh" && echo 1 || echo 0)"
ck "restore-workspace has a hard ceiling per restore" \
  "$(grep -Fq 'RESTORE_ENV_DEADLINE' "$HERE/restore-workspace.sh" && grep -Fq 'RESTORE_TARGETS_DEADLINE' "$HERE/restore-workspace.sh" && echo 1 || echo 0)"
ck "env-sync clone has a timeout and a retry" \
  "$(grep -Fq 'ENV_SYNC_CLONE_TIMEOUT' "$HERE/snapshot/config.py" && grep -Fq 'ENV_SYNC_CLONE_ATTEMPTS' "$HERE/snapshot/config.py" && echo 1 || echo 0)"
ck "fetch-asset bounds each range request" \
  "$(grep -Fq 'FETCH_ASSET_MAX_TIME' "$HERE/fetch-asset.sh" && grep -Fq 'timeout --signal=TERM --kill-after=5' "$HERE/fetch-asset.sh" && echo 1 || echo 0)"
ck "fetch-asset has an overall deadline" \
  "$(grep -Fq 'FETCH_ASSET_DEADLINE' "$HERE/fetch-asset.sh" && echo 1 || echo 0)"
ck "target slim rebuild bounds every git fetch" \
  "$(grep -Fq 'fetch_blobless(target, "-q", "--depth=1", "origin", commit, timeout=60)' "$HERE/snapshot/restore.py" \
     && grep -Fq 'fetch_blobless(sub, "-q", "--depth=1", "origin", commit, timeout=60)' "$HERE/snapshot/restore.py" \
     && grep -Fq 'fetch", "--filter=blob:none"' "$HERE/snapshot/util.py" \
     && echo 1 || echo 0)"
ck "restore step has a workflow-level timeout" \
  "$(grep -Fq 'timeout-minutes: 15' "$HERE/../workflows/iterate.yml" && echo 1 || echo 0)"
ck "fetch-asset reports interval/range progress" \
  "$(grep -Fq 'progress $((got / 1048576))' "$HERE/fetch-asset.sh" && grep -Fq 'range $((i + 1))/$NCHUNKS done' "$HERE/fetch-asset.sh" && echo 1 || echo 0)"
# R3220（D9）：进度监视原来一次 sleep 10。下载结束后只 kill 监视子 shell，
# 正在 sleep 的孙进程被 reparent 后仍持有调用者的 stdout/stderr 管道，Python
# run()/`| tail` 要等它退出（~9s）。每次 restore 有 4 次 fetch ⇒ ~36s 死等。
# 监视必须短 tick，并且先杀子进程再杀监视 shell。
ck "R3220 fetch-asset 进度监视不持有调用者管道" \
  "$(grep -Fq 'sleep 0.2' "$HERE/fetch-asset.sh" \
     && grep -Fq 'pkill -TERM -P "$prog_pid"' "$HERE/fetch-asset.sh" \
     && grep -Fq 'stop_progress' "$HERE/fetch-asset.sh" \
     && echo 1 || echo 0)"
ck "fetch-asset aborts a stalled range quickly" \
  "$(grep -Fq -- '--speed-limit 10240 --speed-time 20' "$HERE/fetch-asset.sh" && echo 1 || echo 0)"
ck "restore heartbeat includes the task's last progress line" \
  "$(grep -Fq '${last:+ · last: $last}' "$HERE/restore-workspace.sh" && echo 1 || echo 0)"
# R3222（D9）：watcher 的 sleep 必须自己重定向 fd，且 finish_task 先杀它。
ck "R3222 heartbeat watcher 的 sleep 不继承 step 管道" \
  "$(grep -Fq 'sleep "${RESTORE_HEARTBEAT_SECS:-15}" </dev/null >/dev/null 2>&1' "$HERE/restore-workspace.sh" \
     && grep -Fq 'pkill -TERM -P "${TASK_WATCH[$name]}"' "$HERE/restore-workspace.sh" \
     && echo 1 || echo 0)"
# R3225（D9）：targets 2.1GiB 的下载与解包必须重叠。fetch-asset 用 rename(2)
# 发布每一页，tar feeder 读取前等待该页并校验 SHA-256；缺页/校验失败/下载器
# 死亡要带自己的诊断失败，而不是只报 tar 的 stderr。
ck "R3225 流式恢复：页 rename 落盘、校验后才喂给 tar" \
  "$(grep -Fq 'mv -f "$tmp" "$OUT/$name"' "$HERE/fetch-asset.sh" \
     && grep -Fq 'def wait_part' "$HERE/snapshot/store.py" \
     && grep -Fq 'sha256_file(path) != part.sha256' "$HERE/snapshot/store.py" \
     && grep -Fq 'part_ready(part)' "$HERE/snapshot/pack.py" \
     && grep -Fq '_stage_section(' "$HERE/snapshot/restore.py" \
     && echo 1 || echo 0)"
# R3226（D9）：run-end snapshot 假定 bridge 已退出，但 Run OpenCode 结束（或取消/
# 超时）后 opencode/opencode-pty 仍可能存活。它的 interval env-sync 可能在
# run-end push 之后再推一版，导致 release 相对分支变旧，下一轮被迫 clone；打包
# 期间继续写 $HOME 还会让快照不自洽。
ck "R3226 快照前停止残留 OpenCode，run-end push 后不再有 interval push" \
  "$(grep -Fq 'stop-stale-bridges.sh' "$HERE/snapshot-environment.sh" \
     && grep -Fq 'GITHUB_ACTIONS' "$HERE/snapshot-environment.sh" \
     && grep -Fq 'names=(opencode opencode-pty)' "$HERE/stop-stale-bridges.sh" \
     && grep -Fq 'pgrep -x' "$HERE/stop-stale-bridges.sh" \
     && echo 1 || echo 0)"
ck "restore failure annotation names task/rc/elapsed/last line" \
  "$(grep -Fq 'failed rc=$rc after ${elapsed}s${last:+ · last: $last}' "$HERE/restore-workspace.sh" && echo 1 || echo 0)"

# R2952（D2）：上面的字面量断言抓不到变量作用域错误。start_task 的 local log
# 在函数返回后不可见，finish_task 过去据此取 tail，失败注解里的 last 永远为空。
# 静态锁定按任务名存路径，再用真实函数定义跑一个失败任务做行为断言。
ck "restore task log path is keyed by task name" \
  "$(grep -Fq 'declare -A TASK_LOG=()' "$HERE/restore-workspace.sh" \
     && grep -Fq 'TASK_LOG["$name"]="$log"' "$HERE/restore-workspace.sh" \
     && grep -Fq 'local log="${TASK_LOG[$name]:-}"' "$HERE/restore-workspace.sh" \
     && echo 1 || echo 0)"

TD=$(mktemp -d)
(
  set -u
  declare -A TASK_PID=() TASK_T0=() TASK_WATCH=() TASK_LOG=()
  extract_fn() { sed -n "/^$1()/,/^}/p" "$HERE/restore-workspace.sh"; }
  eval "$(extract_fn stream_filter; extract_fn start_task; extract_fn finish_task)"
  start_task probe "$TD/task.log" bash -c 'printf "worker line\n"; exit 7'
  # finish_task 必须和 start_task 在同一个 shell 里跑：命令替换会另开子 shell，
  # 那里 wait 不到后台任务（会得到 rc=127 的假失败）。
  finish_task probe > "$TD/out.log" 2>&1
  rc=$?
  [ "$rc" -eq 7 ] \
    && grep -Fq 'failed rc=7' "$TD/out.log" \
    && grep -Fq '· last: [probe] worker line' "$TD/out.log"
)
harness_rc=$?
ck "R2952 动态: finish_task 取真实日志尾行进失败注解" \
  "$([ "$harness_rc" -eq 0 ] && echo 1 || echo 0)"
if [ "$harness_rc" -ne 0 ]; then
  echo "  harness output: $(cat "$TD/out.log" 2>/dev/null)"
fi
rm -rf "$TD"

# R3222（D9）：heartbeat watcher 的 `sleep 15` 被 kill 后会被 reparent，但仍
# 持有 step 的 stdout/stderr；CI 的日志管道要等它退出，step 结束最多被拖 15s。
# 用 2s 心跳跑一次 fast task，finish_task 后管道必须在 1.5s 内 EOF。
TD=$(mktemp -d)
T0=$(date +%s%N)
(
  set -u
  export RESTORE_HEARTBEAT_SECS=2
  declare -A TASK_PID=() TASK_T0=() TASK_WATCH=() TASK_LOG=()
  extract_fn() { sed -n "/^$1()/,/^}/p" "$HERE/restore-workspace.sh"; }
  eval "$(extract_fn stream_filter; extract_fn start_task; extract_fn finish_task)"
  start_task probe "$TD/task.log" bash -c 'exit 0'
  # Let the watcher enter its first sleep so the orphan would really exist.
  sleep 0.4
  finish_task probe
) | cat >/dev/null
PIPE_MS=$(( ($(date +%s%N) - T0) / 1000000 ))
ck "R3222 动态: finish_task 不把心跳 sleep 留成管道写者" \
  "$([ "$PIPE_MS" -lt 1500 ] && echo 1 || echo 0)"
[ "$PIPE_MS" -lt 1500 ] || echo "  pipeline held for ${PIPE_MS}ms after finish_task"
rm -rf "$TD"

# R2968（D2）：函数级行为正确不保证主编排接线。按 restore-workspace.sh:126-144
# 同样的方式并行启动三任务（成功 / exit 7 / timeout 124），再汇总 rc，断言
# 任一失败都会让整体非 0 且每条错误注解都带 task/rc/elapsed/last。
TD=$(mktemp -d)
(
  set -u
  declare -A TASK_PID=() TASK_T0=() TASK_WATCH=() TASK_LOG=()
  extract_fn() { sed -n "/^$1()/,/^}/p" "$HERE/restore-workspace.sh"; }
  eval "$(extract_fn stream_filter; extract_fn start_task; extract_fn finish_task)"
  start_task ok "$TD/ok.log" bash -c 'printf "ok line\n"'
  start_task bad "$TD/bad.log" bash -c 'printf "bad line\n"; exit 7'
  start_task slow "$TD/slow.log" timeout --signal=TERM --kill-after=1 1 bash -c 'printf "slow line\n"; sleep 5'
  rc_o=0; finish_task ok || rc_o=$?
  rc_b=0; finish_task bad || rc_b=$?
  rc_s=0; finish_task slow || rc_s=$?
  [ "$rc_o" -eq 0 ] && [ "$rc_b" -eq 7 ] && [ "$rc_s" -eq 124 ] || exit 1
  # R2986（D6）：旧 harness 自己 `exit 1` 再只检查 harness_rc!=0，是恒真的
  # 自证循环；删掉生产 rc 汇总仍绿。这里直接 eval 生产汇总块，用它自己的
  # exit 1 阻断启动，并断言 warning 带真实 rc。
  # 用 stub 替代真实 finish_task：三个任务已经各自 wait 过，生产汇总块里的
  # finish_task targets/env/toolchain 只需回放已测得的 rc。
  finish_task() { case "$1" in targets) return "$rc_o";; env) return "$rc_b";; toolchain) return "$rc_s";; esac; }
  rc_t=$rc_o; rc_e=$rc_b; rc_i=$rc_s
  eval "$(sed -n '/^rc_t=0; finish_task targets/,/^fi$/p' "$HERE/restore-workspace.sh")"
  echo "ORCH_REACHED_POST_SUMMARY"
) > "$TD/orch.out" 2>&1
harness_rc=$?
grep -Fq '::error::[bad] failed rc=7' "$TD/orch.out" \
  && grep -Eq '· last: \[bad\] bad line' "$TD/orch.out" \
  && grep -Fq '::error::[slow] exceeded its hard timeout' "$TD/orch.out" \
  && grep -Eq '· last: \[slow\] slow line' "$TD/orch.out"
annotation_rc=$?
grep -Fq 'parallel setup failed (targets rc=0 env rc=7 toolchain rc=124)' "$TD/orch.out" \
  && ! grep -Fq 'ORCH_REACHED_POST_SUMMARY' "$TD/orch.out"
summary_rc=$?
ck "R2968/R2986 编排级: 生产 rc 汇总阻断启动 + 失败注解含 task/rc/elapsed/last" \
  "$([ "$harness_rc" -ne 0 ] && [ "$annotation_rc" -eq 0 ] && [ "$summary_rc" -eq 0 ] && echo 1 || echo 0)"
if [ "$harness_rc" -eq 0 ] || [ "$annotation_rc" -ne 0 ] || [ "$summary_rc" -ne 0 ]; then
  echo "  orchestration harness output: $(cat "$TD/orch.out" 2>/dev/null)"
fi
rm -rf "$TD"

ck "long-lived scripts still execute from immutable snapshots" \
  "$(grep -Fq 'RUN_OPENCODE_SNAPSHOT' "$HERE/run-opencode.sh" && grep -Fq 'EGRESS_WATCH_SNAPSHOT' "$HERE/egress-watch.sh" && echo 1 || echo 0)"

# The new publication order is what makes a torn generation unreadable.
ck "manifest is uploaded last" \
  "$(grep -Fq '# Manifest last.' "$HERE/snapshot/store.py" && grep -Fq 'self._upload_batch([manifest_path])' "$HERE/snapshot/store.py" && echo 1 || echo 0)"
ck "readers ignore manifests without every referenced object" \
  "$(grep -Fq 'def valid_manifests' "$HERE/snapshot/store.py" && echo 1 || echo 0)"
# R3259: targets are indexed inside the snapshot's targets worker and the
# restored pack is reused there; a serial pre-pass must not return.
ck "R3259: workflow has no serial save-workspace pre-pass" \
  "$(if grep -Fq 'save-workspace-snapshots.sh' "$HERE/../workflows/iterate.yml"; then echo 0; else echo 1; fi)"

for s in restore-workspace.sh restore-env.sh restore-targets.sh save-workspace-snapshots.sh \
         snapshot-environment.sh restore-env-bootstrap.sh fetch-asset.sh stop-stale-bridges.sh \
         restore-guard.test.sh; do
  ck "bash -n $s" "$(bash -n "$HERE/$s" >/dev/null 2>&1 && echo 1 || echo 0)"
done

ck "python modules compile" \
  "$(cd "$HERE" && python3 -m py_compile snapshot/*.py snapshotctl.py >/dev/null 2>&1 && echo 1 || echo 0)"

echo "restore-guard: ${checks} checks, $([ "$fail" = 0 ] && echo PASS || echo FAIL)"
exit "$fail"
