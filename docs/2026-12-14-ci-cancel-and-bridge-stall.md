# 2026-12-14 CI 取消滞后与 TG 桥静默：根因与修复（R3848）

本文对应两次运营者报告：

1. 「ci不能正常取消」：新 run 已经派发，旧 run 仍要等约 5 分钟才变成 `cancelled`。
2. 「上一轮 CI 结束前桥静默」：用户消息注入后，Bot 只回了一条 `📌 已收到`，随后
   43 分钟没有任何出站，直到新 run 的恢复卡。

调查阶段只读；修复落在 CI 仓库 `.github/scripts` 与桥仓库
`opencode/config/scripts`，没有改动 TG 桥的 `v2lib` 事件循环代码。

## 结论摘要

### 1. 取消慢：步骤入口卡在前台命令替换，trap 被 defer

`run-opencode.sh` 原来这样等待宿主：

```bash
HOST_SUPERVISE=$(supervise_host "$HOST_WRAPPER_PID" ...)
```

`supervise_host` 是一个「只要 host 还活着就每秒轮询」的循环。旧 host 的事件循环
冻结后不会自己退出，命令替换永远不返回。bash 在等待前台命令替换期间**不会执行
已捕获的 INT/TERM trap**；runner 又只给步骤入口发信号，所以 `cancel_round` 永远
不运行，只能等服务器端 5 分钟强杀。

- 旧 job `151428286407` 在 `07:41:19Z` 被新 run 取代，`07:46:26Z` 才
  `cancelled`，间隔 5 分 07 秒。
- runner 源码：`DefaultJobCancelTimeoutInMinutes = 5`；
  `WorkerCancelTimeoutKillTokenSource.CancelAfter(timeout - 15s)`。
- 现场进程树：入口 bash 在 `anon_pipe_read` 读命令替换管道，子进程在
  `do_wait` 等冻结的 `timeout ... opencode`。

### 2. 桥静默：事件循环整体停摆，不是 TG/门控/模型长思考

旧会话 `ses_d8cd29073ffeyY1Nwxh58L8OQn`：

| UTC | 事件 |
|---|---|
| 07:08:54.745 | bot9 最后一条 inbound |
| 07:08:55.143 | bot9 最后一条成功 push（mid 7225，`📌 已收到 · 空闲即注入`） |
| 07:08:55.934 | 用户消息注入 |
| 07:08:56.003 | assistant 行创建 |
| 07:09:01.564 | firstToken；随后只有一个空 reasoning part |
| **07:09:40.985** | **最后一条插件日志（primary io census）** |
| ~07:09:41.07 | bot6 3 秒 tick、egress path recheck 均缺失 |
| ~07:14:02 | 按 `turn-stall` 判据应到 5 分钟静默阈值，实际未发卡 |
| ~07:25:34 | 按 900s no-output 阈值最晚应结束本轮，实际未结束 |
| 07:41:19 | 新 run `49237340424` 创建 |
| 07:46:26 | 旧 job 才被标成 `cancelled` |
| 07:52:00.984 | 新宿主把旧 assistant 行补成 `finish:"error"` / `"Step interrupted"` |
| 07:52:01 | bot9 恢复卡 mid 7226 |

07:11:21 的 bot9 状态快照里 `paused=false`、`selfmute=false`、
`sessionMode=bound`、`front=pinned=ses_d8cd...`、不在 `retired`、
`proto` 无 stall 键。因此静默不是门控挡住；是桥的定时器、出站泵、心跳
全部没有机会运行。

按 `turn-stall` 判据，`completed=0`、无 running/pending 工具、
`lastActivity=07:09:01.564`，在 07:14:02 静默 300.4s ≥ 300s，必然判
`stall/no-output`。判据本身没有 bug；是事件循环停了。

### 3. 外部 no-output 看门狗也没有兜住

`egress-watch.sh` 的 900s no-output 子 shell 本应在 07:25 左右写 STOP 并杀 host，
但 `watch.log` 也停在 07:09:38，07:09:41 的 path recheck 缺失。旧 job 的
`Run OpenCode` step 日志是 `BlobNotFound`（step 从未 finalize），无法证明它是
没运行、还是卡在 `drain_before_stop` / `kill_host`。这暴露了一个真实缺口：
**止停链路依赖的东西（日志、jq、watch.log）可能和 host 一起坏掉。**

### 4. 冻结的精确成因仍未证明

高置信的是 `07:09:40.985–07:09:41.07` 之间整个事件循环停摆；中置信的是某个
同步 DB/FS/provider 回调阻塞；低置信/未证明的是具体哪一行。旧 host 在 07:46
被强杀，没有 core；旧 step 日志不可用。

07:11:21 的 env-sync 快照显示 `mem_available` 从 6.9GB 降到 3.0GB、
swap 2.8GB、load 4.97、DB 3.3GB，但它的 `prep_ms=54s` 表明快照约 07:10:27
才开始，**晚于冻结**；env-sync 是 detached 子进程，不能证明桥还活着。内存压力
是并行现象或后果，不是已证明的起因。

## 修复

### CI：取消不再依赖 5 分钟强杀

`.github/scripts/run-opencode.sh`

- `supervise_host` 改为后台任务 + `wait "$SUPERVISE_PID"`。bash 的 `wait` 是
  内建，收到 INT/TERM 会中断并立即执行 `cancel_round`。
- `cancel_round` 的 TERM/KILL 列表加入 `SUPERVISE_PID`，取消时连 supervisor
  子 shell 一起收掉。
- 回归：`.github/scripts/cancel-supervise.test.sh` 直接提取真实
  `supervise_host` / `cancel_round` / 后台等待块，冻结 decoy host 后向入口发
  TERM，断言 8 秒内退出 130 且 decoy 被清掉。`cancel-signal.test.sh` 继续覆盖
  handler 本体。

### CI：supervisor 自己检查零输出，不再只信任 watcher

`.github/scripts/run-opencode.sh`

- `supervise_host` 新增可选参数 `[stall-seconds] [stall-files]`；它本身就是
  独立 bash 进程，按 `no-output-check.sh` 的同一 mtime 逻辑复查
  `v2plugin.log`、`proxy.log`、`opencode-run.log`，结果 `stalled` 直接返回。
- `stalled` 与 `lost` / `stuck` 一样保持 **failure** 类（不接力），发
  Telegram 告警，并在 KILL 前给 Node 发 `SIGUSR2`。
- host 启动时加
  `--report-on-signal --report-signal=SIGUSR2 --report-directory=<egress>/node-report`，
  即使 JS 事件循环阻塞，Node 的信号处理器仍能写出一份 JS stack。
- `publish-logs.sh` 把 `host-report*` 一并发布到私有 `logs` release，下一位
  调查者不用再面对「没有现场」。
- 回归：`egress-supervise.test.sh` 覆盖 stale→`stalled`、fresh→`ok`，以及
  stalled 的失败类、告警、SIGUSR2 接线。

### CI：止停链路先落 STOP，再把可能卡住的活做完

`.github/scripts/egress-watch.sh`

- `stop_run_no_progress` 先写 `STOP_FILE`，再 `log` / drain / kill。这样即使
  `log` 或 jq 卡住，supervisor 仍能看到停止标记并结束本轮。
- `bridge_outbound_pending` 的 jq 加 `timeout 5`；排空窗口的 deadline 不再被
  一个卡住的 jq 绕过。
- no-output 子 shell 不再先 `log` 再 stop；直接调用停止函数。
- 回归：`stop-drain.test.sh` 新增「wedged jq 在 8 秒内返回」与
  「STOP 先于卡住的 log 落盘」两项。

### 桥：低内存时不再启动 3.3GB DB 快照

`opencode/config/scripts/env-sync.sh`

- 新增 `ENV_SYNC_DB_DEFER_MEM_MB`（默认 3500，0 关闭）。除「构建活跃」外，
  拍开始时的 `MemAvailable` 低于阈值也复用上一拍 payload DB。
- 仍受原有 `ENV_SYNC_BUILD_DB_DEFER_MAX`（默认 2）限制，避免无限拖旧；
  manifest 的 `db_format/bytes/chunks/hash` 必须与 payload 实体一致。
- 回归：`env-sync-build-defer.test.sh` 新增低内存拍：`build_active=false`、
  `db_deferred=true`、日志含 `low memory`、DB 形态与上一拍一致、计数=1。

### 没有改的东西

- 没有改 `v2lib` 的事件循环代码；冻结根因未证明，贸然改主循环风险高于收益。
- 没有给 `Run OpenCode` 加更短的 `timeout-minutes`：job cap 是 6h，step
  timeout 只会把同一条取消路径再走一遍；真正的问题是 trap 被 defer，已修复。
- 没有让桥在自己的事件循环里「自杀」：循环冻结时它无法可靠执行；独立
  supervisor + SIGUSR2 报告是更可靠的层次。

## 验证

CI 仓库：

```bash
bash .github/scripts/cancel-supervise.test.sh
bash .github/scripts/cancel-signal.test.sh
bash .github/scripts/egress-supervise.test.sh
bash .github/scripts/no-output-check.test.sh
bash .github/scripts/stop-drain.test.sh
bash .github/scripts/publish-logs.test.sh
bash .github/scripts/test-registry.test.sh
```

桥仓库：

```bash
bash opencode/config/scripts/tests/env-sync-build-defer.test.sh
bash opencode/config/scripts/tests/run.sh
bash opencode/config/scripts/ci-check.sh
```

## 遗留风险

- 若 host 处于不可中断 IO（D 状态），SIGKILL 也无法回收；`stuck` 路径只能
  让 step 以失败收尾，仍要人工换 runner。
- `stalled` 复用 900s 阈值；若未来把 `NO_OUTPUT_STOP_SECONDS` 调得很大，
  零输出回合的兜底时间会同步变长。
- 事件循环到底卡在哪一行仍未知；下一次冻结会留下 Node report（JS stack），
  但同步 syscall 的 C 栈仍需 `perf` / `gdb` 或 core dump 才能定位。
