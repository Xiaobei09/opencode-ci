# 5 分钟无活跃会话自动结束 CI

日期：2026-12-14（R3849；R3911 将默认阈值由 1800s 调整为 300s）

## 问题

原有的两个外部看门狗都只处理“宿主冻结”：

- `no-output-check.sh`：所有日志文件都停止增长超过 900s；
- `no-progress-check.sh`：有回合在跑，但宿主 900s 没有进度。

一个**健康但没人用**的宿主仍然在写心跳、tokio 指标和桥接日志，所以上面两个探针都不会触发。
这样的 run 会一直占着 runner，直到绝对预算或 6h job cap。2026-12-14 的事故里，
取消路径本身也被冻结宿主拖住，进一步放大了占用时间。

## 行为

`egress-watch.sh` 新增第三个看门狗（`idle-session-check.sh`）：

1. 每 `CI_IDLE_POLL_SECONDS`（默认 60s）调用一次已有的
   `bot-sessions-active.sh`，语义与该脚本完全一致：
   - 活跃 = 当前回合尚未结束（`time_busy > time_idle` 或最后一条 assistant
     消息没有 `time.completed`）；
   - 自然结束、报错、归档、token 失效、没有可恢复会话都算不活跃；
   - 注册表/DB 缺失、损坏、被锁、探针崩溃或超时一律按**活跃**处理（fail-open）。
2. 第一次观察到“全部不活跃”时，把 epoch 写进
   `$RUNNER_TEMP/egress/idle-since`，之后累计连续空闲时间。
3. 任意一次观察到活跃会话都会删除该文件，计时归零。
4. 连续空闲达到 `CI_IDLE_STOP_SECONDS`（默认 300s，即 5 分钟）后，走与
   no-progress 相同的停止序列：先写 `stop` 标记（含实际阈值和已空闲秒数），
   给桥接一个有时限的 drain 窗口，再 TERM/KILL 宿主。
5. `failure_guard` 识别 reason 中的 `idle timeout`：
   - 本轮有健康回合则把 `CI_FAIL_STREAK` 清零；
   - 设置 `CI_LOOP_PAUSED=true`，**不接力**下一个空转 run；
   - 停止卡显示实际的阈值/空闲秒数。
   手动 `workflow_dispatch` 会按既有逻辑清除暂停并恢复循环。

## 配置

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `CI_IDLE_STOP_SECONDS` | `300` | 连续无活跃会话的停止阈值（5 分钟）；`0` 关闭该看门狗 |
| `CI_IDLE_POLL_SECONDS` | `60` | 探测间隔（最小 1s；非法值回退 60） |

两者都可以用仓库变量覆盖；非数字会被 `egress-watch.sh` 归一化，不会阻断启动。

## 为什么暂停而不是接力

如果只是结束本轮并接力，后继 run 在没有新消息时也会在阈值（默认 5 分钟）后结束，
形成周期性自动空转循环。这与“主动结束 CI”的目的相反。
暂停循环把恢复动作交还给操作者：停止卡会说明原因，手动 dispatch 即可恢复。

## 测试

`idle-session-check.test.sh` 用假探针和假时钟驱动真实脚本，覆盖：

- 首次空闲从 0 开始、状态文件落盘；
- 未到阈值保持 `idle`，正好到阈值输出 `stop`；
- 活跃会话重置并删除计时；
- 探针崩溃/超时 fail-open；
- 阈值为 0 时禁用；
- 非法/未来时间戳不会误停；
- 与 `egress-watch.sh`、`iterate.yml` 的接线（看门狗启动、停止原因、
  清理、暂停分支、停止卡）都有断言。

已注册到 `.github/workflows/iterate.yml` 的 self-test 列表，
`test-registry.test.sh` 会强制检查注册。
