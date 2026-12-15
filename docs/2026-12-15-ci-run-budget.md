# 每 12 小时最多运行 1 小时的 CI 预算

日期：2026-12-15（R3911）

## 问题

旧的时长限制只约束**单轮**：

- `BUDGET_SECONDS`（可选）只给本轮 OpenCode 一个一次性超时；
- workflow 的 `timeout-minutes: 360` 只给单个 job 6 小时硬上限；
- 正常轮结束后由 `Relay next run` 自动接力下一轮。

因此一个不停接力的循环可以连续运行数天，没有任何跨轮次的滚动上限。
本次新增两个硬约束：

1. **任意滚动 12 小时窗口内，CI 活跃时间最多 3600 秒（1 小时）**；
2. 连续 5 分钟没有活跃会话即结束本轮并暂停循环（R3849 的默认阈值由
   1800s 调整为 300s，详见 `2026-12-14-ci-idle-session-stop.md`）。

## 账本模型

预算状态存放在仓库变量 `CI_RUN_BUDGET_LEDGER` 中，格式为：

```
token:start_epoch:end_epoch;token:start_epoch:end_epoch;...
```

- 变量不存在（`gh variable get` 报 404/not found）等价于空账本。
- 其它读取错误、格式损坏、字段非法一律 **fail-closed**：命令非零退出，
  调用方跳过本轮/不接力，而不是把损坏状态当成“没有使用”。
- 每次计算使用区间 `[start, end]` 与滑动窗口
  `[now - window, now]` 的重叠长度之和作为 `used`；`end` 落在窗口之外的
  条目会被剪枝。
- 账本变量只在 `reserve` 成功发放预算或 `finalize` 结算时回写；`check`
  永远只读。回写前都会重新剪枝，账本大小受 12h 窗口约束。

核心脚本 `.github/scripts/run-budget.sh` 提供三个子命令，输出 `key=value`：

| 命令 | 作用 | 是否写账本 |
| --- | --- | --- |
| `check` | 只读判断当前是否还能启动一轮，给出 `available/used/remaining/next_at` | 否 |
| `reserve` | 申请一轮额度；成功时输出 `token/start/allowance/deadline` 并写入最坏情况预留 | 仅成功时 |
| `finalize` | 用实际区间替换预留（退还未用额度）；缺失预留时保守补记 | 是 |

### 预留（reserve）

- 传入的 `--now` 是本轮 job 起点 `PRE_OPENCODE_T0`，因此 checkout、self-test、
  restore 等前置阶段都计入本轮活跃时间。
- 可用条件：`remaining > tail_margin + min_start`。`min_start` 默认 600s，
  防止窗口只剩几十秒时仍启动 job：那会在 restore 尚未完成时撞上 deadline，
  甚至把前置耗时写成超支。极小的自定义上限会把 `min_start` 钳制到
  `limit - margin - 1`（最低 0），保证仍可启动第一轮。
- 成功时预留区间为 `start : start + allowance`（按剩余额度满额预留，最坏
  情况）。如果 runner 在 `finalize` 前被杀/取消，这条满额预留继续占用预算，
  直到滑出窗口，无法靠崩溃绕过上限。
- 绝对截止时间 `deadline = start + allowance - tail_margin`，通过
  `CI_RUN_BUDGET_DEADLINE` 传给 `run-opencode.sh`；脚本只取它和既有
  `RUN_OPENCODE_DEADLINE` 中更早的值，热切换 `exec` 继续沿用同一截止时间。
- `--current` 是调用时刻。若前置阶段异常缓慢、reserve 时已经越过 deadline，
  则返回 `available=false` 且不写账本，本轮走干净的预算 hold 分支（不执行
  restore/OpenCode，不记失败、不暂停循环）。

### 结算（finalize）

- 在 `failure_guard` 最开头、任何策略分支提前退出之前执行。
- 结算区间为 `budget_start → post_t0 + 60`：`post_t0` 是 failure_guard 起点，
  已覆盖 OpenCode 和它之前的日志上传/发布步骤；额外 60s 是给其后的
  cleanup/notify/relay/snapshot 收尾的保守尾部计入，避免大量短轮把收尾时间
  漏在账本外。
- 未用完的额度按实际结束时间退回；`end` 晚于原预留（例如收尾超时）时按实际
  记录，不隐藏超支，最多钳制到一个窗口长度以防恶意/损坏参数永久占满。
- 预留缺失时按传入的 `start/end` 保守补记；写账本或读账本失败则本轮标记为
  预算状态不可用并抑制接力（fail-closed），原最坏情况预留留在账本中。
- `finalize` 放在 relay 之前，避免后继 run 启动后并发改写同一个仓库变量造成
  丢失更新；尾部开销用上述固定 60s credit 与 `tail_margin` 覆盖。

### 自动恢复与停止卡

- 预算不足**不是** `CI_LOOP_PAUSED`。预算 hold 不修改 `CI_LOOP_PAUSED`，
  也不增加 `CI_FAIL_STREAK`。
- `watchdog.yml` 每 10 分钟照常检查；预算检查在 dispatch 之前。容量不足时
  打印 `next_at` 并跳过本次 dispatch，不产生新 run；窗口释放后下一次 tick
  自动 dispatch，恢复循环。
- 一轮正常结束但结算后预算不足时，`failure_guard` 通过统一的
  `emit_allow_relay` 抑制接力，输出 `budget_limit=true` 与
  `budget_resume_at/next_at`；停止卡标题为「⏳ CI 运行预算已用尽」，正文给出
  预计恢复时间（若账本状态不可用则标题为「⚠ CI 运行预算暂不可用」）。
- 因空闲超时/连续 3 次失败等真实策略原因暂停时，真实暂停原因与
  `CI_LOOP_PAUSED=true` 保持优先，不会被预算卡覆盖。

## Workflow 接线

`iterate.yml`：

1. `preflight`（`Stale commit check`）在 stale-code 守卫之前先跑
   `run-budget.sh check`；`SMOKE != true` 时预算不足或检查失败直接
   `verdict=run=false`，整个 iterate job 不启动。`smoke` 一次性测试绕过预算。
2. `Reserve rolling 12h run budget` 在 `Acquire lock` 之后、`Prepare target
   workspace` 之前执行；成功才继续 restore/select/OpenCode，并在
   `failure_guard` 之前所有相关步骤门控 `steps.run_budget.outputs.available != 'false'`。
3. `Run OpenCode` 接收 `CI_RUN_BUDGET_DEADLINE`；`run-opencode.sh` 以更早者
   为准，启动日志显式打印 `run budget deadline: epoch=...`。
4. `failure_guard` 接收 `available/token/start/next_at/error`，先结算再进入
   原有策略；预算不足时在策略前走干净的 hold 分支，仍然通过
   `emit_allow_relay` 输出结果。
5. `maybe_dispatch_recovery` 在预算耗尽时不再派发 clean recovery。
6. 其余步骤（对账/上传/发布）在预算不可用轮次跳过，避免拿未 restore 的环境
   做无意义操作。

`watchdog.yml`：

- 显式 checkout `ref: main` 获取预算脚本，并使用与 iterate 相同的默认参数；
- 先检查 `CI_LOOP_PAUSED`、活跃 run、最近取消、workflow 状态，再检查预算；
  预算不可用或检查失败时退出 0 而不 dispatch，也不写 `CI_LOOP_PAUSED`。

## 配置

| 仓库变量 | 默认 | 说明 |
| --- | --- | --- |
| `CI_RUN_BUDGET_LIMIT_SECONDS` | `3600` | 任意滚动窗口内允许的活跃秒数（1 小时） |
| `CI_RUN_BUDGET_WINDOW_SECONDS` | `43200` | 滚动窗口长度（12 小时） |
| `CI_RUN_BUDGET_TAIL_MARGIN_SECONDS` | `120` | 截止时间前留给收尾/上传波动的余量；`>= limit` 时钳制为 `limit-1` |
| `CI_RUN_BUDGET_MIN_START_SECONDS` | `600` | 启动新轮所需的最小剩余额度（覆盖前置阶段，避免零时间空轮）；过大时钳制为 `limit-margin-1` |

脚本读取的 `CI_RUN_BUDGET_LEDGER_VAR`（默认 `CI_RUN_BUDGET_LEDGER`）只是
账本变量名，一般无需修改。非数字配置回退默认值；`check/reserve` 输出中会
打印实际生效的 `limit/window/margin/min_start`。

## 已知口径

- 账本记录的是“本轮从 job 起点到 failure_guard 起点 + 60s”的活跃区间；
  relay 之后的 snapshot 后台等待等收尾与实际 job 结束的差值由 tail margin 和
  60s credit 保守覆盖，不追求秒级精确。所有预留按最坏情况计入，宁可少跑也
  不超过 1 小时上限。
- `smoke` 是操作者一次性探针，绕过预算且不接力、不写生产变量。
- 手动 `workflow_dispatch` 仍受非 smoke 的预算门控；若处于预算 hold，请等待
  watchdog 自动恢复（或窗口释放后手动 dispatch）。

## 测试

- `.github/scripts/run-budget.test.sh`：用假 `gh` 和临时账本驱动真实脚本，
  覆盖空账本只读 `check`、预留按满额计入、精确滑动窗口 `next_at`、min-start
  门槛、`--current` 零时间拒绝、finalize 退款与超支记录、缺失预留补记、
  多区间求和与剪枝、自定义 limit/window/margin/min-start、损坏账本与 API
  读写失败 fail-closed、参数校验，以及 iterate/watchdog/run-opencode 的接线
  断言（预算门控、finalize 先于所有策略分支、无暂停/无失败计数、停止卡标题、
  watchdog 不设 `CI_LOOP_PAUSED` 等）。该测试已注册到 `iterate.yml` 的
  self-test 列表，`test-registry.test.sh` 会检查注册与超时上限。
- `.github/scripts/runtime-deadline.test.sh`：新增 `CI_RUN_BUDGET_DEADLINE`
  只能缩短不能延长绝对截止时间、热切换 exec 沿用同一截止时间等断言。
- `.github/scripts/idle-session-check.test.sh`：锁定 300s（5 分钟）默认阈值与
  旧默认值已移除的断言。
