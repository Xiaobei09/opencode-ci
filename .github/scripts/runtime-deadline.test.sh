#!/usr/bin/env bash
# R2940：CI job 的 6h 硬上限不得触发；显式时长限制仍允许热切换。
# 旧实现把 BUDGET 当每次 attempt 的 timeout，热切换 exec 后重新计时，长轮次会
# 一路顶到 workflow 的 timeout-minutes: 360。这里锁死整轮唯一绝对截止时间、
# 剩余时间 timeout、热切换时间闸，以及预算不再硬关热切换。纯离线，不联网。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/run-opencode.sh"
WF="$HERE/../workflows/iterate.yml"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

grep -qF 'timeout-minutes: 360' "$WF"
ck "workflow 仍有 6h job 硬上限（不允许被触发）" $?
grep -qF 'CI_JOB_HARD_CAP_SECONDS=21600' "$SCRIPT"
ck "脚本用与 workflow 对齐的内部硬上限" $?
grep -qF 'RUN_OPENCODE_EXIT_MARGIN="${RUN_OPENCODE_EXIT_MARGIN:-600}"' "$SCRIPT"
ck "内部截止时间给收尾阶段留 10 分钟" $?
grep -qF 'RUN_OPENCODE_DEADLINE=$(( _deadline_now + _deadline_window ))' "$SCRIPT"
ck "首次进入只计算一次绝对截止时间" $?
grep -qF 'case "${PRE_OPENCODE_T0:-}" in' "$SCRIPT"
grep -qF '_job_deadline=$(( PRE_OPENCODE_T0 + CI_JOB_HARD_CAP_SECONDS - RUN_OPENCODE_EXIT_MARGIN ))' "$SCRIPT"
grep -qF 'if [ "$_job_deadline" -lt "$RUN_OPENCODE_DEADLINE" ]; then' "$SCRIPT"
ck "R2945: 6h 硬上限按 job 起点 PRE_OPENCODE_T0 锚定并取更早值" $?
grep -qF '_deadline_now=$(date +%s)' "$SCRIPT"
ck "R2945: 前置阶段耗时不吞掉脚本起点口径（先取 now 再比较）" $?

# R2950（D9）：三段计时边界必须有静态门禁，避免重构把 PRE/START/POST
# 边界漂移后仍只靠 R2945 的 deadline 断言兜底。
grep -qF 'echo "PRE_OPENCODE_T0=$(date +%s)" >> "$GITHUB_ENV"' "$WF"
ck "R2950: setup 写 job 起点 PRE_OPENCODE_T0" $?
grep -qF 'echo "OPENCODE_START_T0=$(date +%s)" >> "$GITHUB_ENV"' "$SCRIPT"
ck "R2950: run-opencode 写引擎起点 OPENCODE_START_T0" $?
grep -qF 'echo "POST_OPENCODE_T0=$post_t0" >> "$GITHUB_ENV"' "$WF"
ck "R2950: 收尾段开头写 POST_OPENCODE_T0" $?
python3 - "$WF" <<'PY'
import sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
def idx(token):
    for i, line in enumerate(lines):
        if token in line:
            return i
    raise SystemExit(f"missing: {token}")
post = idx('echo "POST_OPENCODE_T0=$post_t0" >> "$GITHUB_ENV"')
rec = idx('recover-rollover-claims.sh')
snap = idx('start_snapshot()')
if not post < rec < snap:
    raise SystemExit(f"bad order: post={post} rec={rec} snap={snap}")
PY
ck "R2950: POST 写入早于 rollover 恢复与快照决策" $?
grep -qF 'export RUN_OPENCODE_DEADLINE' "$SCRIPT"
ck "绝对截止时间跨热切换 exec 延续" $?
grep -qF 'remaining_seconds()' "$SCRIPT"
ck "剩余时间只有一处口径" $?
grep -qF 'RUN_REMAIN=$(remaining_seconds)' "$SCRIPT"
ck "每次 opencode 前重算剩余时间" $?
grep -qF 'timeout --signal=TERM --kill-after=30s "$RUN_REMAIN"' "$SCRIPT"
ck "opencode timeout 用剩余时间而不是整段预算" $?
if grep -qF -- '--kill-after=30s "$BUDGET"' "$SCRIPT"; then
  ck "不再按 attempt 重置预算 timeout" 1
else
  ck "不再按 attempt 重置预算 timeout" 0
fi
grep -qF 'HOT_SWITCH_GATE_MARGIN="${RUN_OPENCODE_HOT_SWITCH_MARGIN:-240}"' "$SCRIPT"
ck "热切换时间闸独立于预算且可配置" $?
grep -qF 'HOT_SWITCH_REMAIN=$(remaining_seconds)' "$SCRIPT"
ck "热切换决策现读剩余时间" $?
grep -qF '[ "$HOT_SWITCH_TIME_OK" = "1" ]' "$SCRIPT"
ck "剩余时间不足时热切换回落 relay" $?
if grep -qF 'BUDGET:-0}" -gt 0' "$SCRIPT"; then
  ck "显式预算不再硬关热切换" 1
else
  ck "显式预算不再硬关热切换" 0
fi
grep -qF 'if [ "${CI_RECOVERY:-0}" = "1" ]; then HOT_SWITCH_HARD_OFF=1; fi' "$SCRIPT"
ck "干净恢复仍硬关热切换" $?
grep -qF 'echo "budget_timeout=true" >> "$GITHUB_OUTPUT"' "$SCRIPT"
ck "绝对预算到期仍按正常轮次收尾（budget_timeout）" $?
grep -qF 'exec bash "${BASH_SOURCE[0]}" "$@"' "$SCRIPT"
ck "热切换仍是同 run 内进程重启" $?
grep -qF 'RUN_BUDGET_DEADLINE="${CI_RUN_BUDGET_DEADLINE:-}"' "$SCRIPT"
ck "R3911: run-opencode 读取滚动 12h 预算绝对截止时间" $?
grep -qF 'CI_RUN_BUDGET_DEADLINE: ${{ steps.run_budget.outputs.deadline }}' "$WF"
ck "R3911: workflow 把预算截止时间传给 Run OpenCode" $?
grep -qF 'run budget deadline: epoch=' "$SCRIPT"
ck "R3911: 启动日志显式记录滚动预算截止时间" $?

# 行为级：从现役脚本抽取同一份实现，验证截止时间计算与 HOT_SWITCH_GATE_MARGIN。
extract_deadline() { sed -n '/^CI_JOB_HARD_CAP_SECONDS=21600/,/^say "run deadline/p' "$SCRIPT" | sed '$d'; }
extract_remaining() { sed -n '/^remaining_seconds()/,/^}/p' "$SCRIPT"; }
extract_gate() { sed -n '/^HOT_SWITCH_TIMEOUT=/,/^export HOT_SWITCH_GATE_MARGIN/p' "$SCRIPT"; }

BUDGET_DEADLINE=$(
  unset RUN_OPENCODE_DEADLINE RUN_OPENCODE_EXIT_MARGIN RUN_OPENCODE_HOT_ATTEMPT GITHUB_ENV PRE_OPENCODE_T0
  BUDGET=1800
  eval "$(extract_deadline)"
  printf '%s' "$RUN_OPENCODE_DEADLINE"
)
NOW=$(date +%s)
[ "$BUDGET_DEADLINE" -ge "$((NOW + 1798))" ] && [ "$BUDGET_DEADLINE" -le "$((NOW + 1801))" ]
ck "显式预算 1800s → 绝对截止时间 now+1800（不是 per-attempt）" $?

DEFAULT_DEADLINE=$(
  unset RUN_OPENCODE_DEADLINE RUN_OPENCODE_EXIT_MARGIN RUN_OPENCODE_HOT_ATTEMPT GITHUB_ENV PRE_OPENCODE_T0
  BUDGET=0
  eval "$(extract_deadline)"
  printf '%s' "$RUN_OPENCODE_DEADLINE"
)
[ "$DEFAULT_DEADLINE" -ge "$((NOW + 20998))" ] && [ "$DEFAULT_DEADLINE" -le "$((NOW + 21001))" ]
ck "无显式预算 → now+21000s，早于 6h 硬上限 600s" $?

# R2945：用固定时钟跑现役脚本的抽取块，验证 job 起点锚定而非脚本启动锚定。
# date 函数只替换 +%s 调用，eval 的抽取块本身仍是唯一实现。
deadline_at() {
  (
    local fake_now="$1" fake_t0="$2" fake_budget="$3" fake_budget_deadline="${4:-}"
    date() { printf '%s\n' "$fake_now"; }
    unset RUN_OPENCODE_DEADLINE RUN_OPENCODE_EXIT_MARGIN RUN_OPENCODE_HOT_ATTEMPT GITHUB_ENV PRE_OPENCODE_T0 CI_RUN_BUDGET_DEADLINE
    BUDGET="$fake_budget"
    [ "$fake_t0" = "-" ] || PRE_OPENCODE_T0="$fake_t0"
    [ -z "$fake_budget_deadline" ] || CI_RUN_BUDGET_DEADLINE="$fake_budget_deadline"
    eval "$(extract_deadline)"
    printf '%s' "$RUN_OPENCODE_DEADLINE"
  )
}
FAKE_NOW=1800000000
ANCHORED=$(deadline_at "$FAKE_NOW" "$((FAKE_NOW - 600))" 0)
[ "$ANCHORED" -eq "$((FAKE_NOW - 600 + 21600 - 600))" ]
ck "R2945: PRE_OPENCODE_T0=now-600 → deadline 锚到 job 起点+21000（提前 600s）" $?
BUDGET_SMALL=$(deadline_at "$FAKE_NOW" "$((FAKE_NOW - 600))" 1800)
[ "$BUDGET_SMALL" -eq "$((FAKE_NOW + 1800))" ]
ck "R2945: 显式预算更短时取更早值，不让 job 锚点延长本轮" $?
STALE_T0=$(deadline_at "$FAKE_NOW" "$((FAKE_NOW - 21600))" 0)
[ "$STALE_T0" -eq "$((FAKE_NOW + 21000))" ]
ck "R2945: 陈旧 T0（已到 6h）被忽略，不把 deadline 拉到过去" $?
FUTURE_T0=$(deadline_at "$FAKE_NOW" "$((FAKE_NOW + 60))" 0)
INVALID_T0=$(deadline_at "$FAKE_NOW" "not-a-epoch" 0)
[ "$FUTURE_T0" -eq "$((FAKE_NOW + 21000))" ] && [ "$INVALID_T0" -eq "$((FAKE_NOW + 21000))" ]
ck "R2945: 未来/非法 T0 被忽略，回落到脚本起点口径" $?

# R3911：滚动 12h 预算的截止时间只能缩短本轮 deadline，永远不能延长。
BUDGET_ONLY=$(deadline_at "$FAKE_NOW" - 0 "$((FAKE_NOW + 1200))")
[ "$BUDGET_ONLY" -eq "$((FAKE_NOW + 1200))" ]
ck "R3911: 预算截止时间短于 6h/显式预算时生效" $?
BUDGET_AND_EXPLICIT=$(deadline_at "$FAKE_NOW" - 1800 "$((FAKE_NOW + 1200))")
[ "$BUDGET_AND_EXPLICIT" -eq "$((FAKE_NOW + 1200))" ]
ck "R3911: 预算截止时间比显式 1800s 更短时取预算值" $?
EXPLICIT_WINS=$(deadline_at "$FAKE_NOW" - 1800 "$((FAKE_NOW + 5000))")
[ "$EXPLICIT_WINS" -eq "$((FAKE_NOW + 1800))" ]
ck "R3911: 预算截止时间不能把显式 1800s 延长到 5000s" $?
JOB_ANCHORED=$(deadline_at "$FAKE_NOW" "$((FAKE_NOW - 600))" 0 "$((FAKE_NOW + 1200))")
[ "$JOB_ANCHORED" -eq "$((FAKE_NOW + 1200))" ]
ck "R3911: job 起点锚定与滚动预算取更早值" $?
INVALID_BUDGET=$(deadline_at "$FAKE_NOW" - 0 "not-an-epoch")
ZERO_BUDGET=$(deadline_at "$FAKE_NOW" - 0 0)
[ "$INVALID_BUDGET" -eq "$((FAKE_NOW + 21000))" ] && [ "$ZERO_BUDGET" -eq "$((FAKE_NOW + 21000))" ]
ck "R3911: 非法/零预算截止时间被忽略，不延长也不把 deadline 拉到过去" $?
PAST_BUDGET=$(deadline_at "$FAKE_NOW" - 0 "$((FAKE_NOW - 60))")
[ "$PAST_BUDGET" -eq "$((FAKE_NOW - 60))" ]
ck "R3911: 已过期的预算截止时间原样保留，启动前按 0 剩余收尾" $?
HOT_BUDGET=$( (
  fake_now="$FAKE_NOW"
  date() { printf '%s\n' "$fake_now"; }
  unset RUN_OPENCODE_EXIT_MARGIN RUN_OPENCODE_HOT_ATTEMPT GITHUB_ENV PRE_OPENCODE_T0 CI_RUN_BUDGET_DEADLINE
  RUN_OPENCODE_DEADLINE=$((fake_now + 900))
  BUDGET=0
  eval "$(extract_deadline)"
  printf '%s' "$RUN_OPENCODE_DEADLINE"
) )
[ "$HOT_BUDGET" -eq "$((FAKE_NOW + 900))" ]
ck "R3911: 热切换 exec 沿用已缩短的绝对截止时间" $?

eval "$(extract_remaining)"
RUN_OPENCODE_DEADLINE=$(( $(date +%s) - 1 ))
[ "$(remaining_seconds)" = "0" ]
ck "截止时间已过 → 剩余 0，不再启动 opencode" $?
RUN_OPENCODE_DEADLINE=$(( $(date +%s) + 300 ))
REM=$(remaining_seconds)
[ "$REM" -le 300 ] && [ "$REM" -gt 290 ]
ck "剩余时间按当前时刻计算（不缓存、不重置）" $?

(
  unset EGRESS_HOT_SWITCH_TIMEOUT RUN_OPENCODE_HOT_SWITCH_MARGIN
  eval "$(extract_gate)"
  [ "$HOT_SWITCH_GATE_MARGIN" -gt "$HOT_SWITCH_TIMEOUT" ] || exit 1
)
ck "热切换闸值大于轮换超时（换完还有时间跑）" $?

# 固定剩余时间跑现役闸值块：时间不足必须关热切换并回落 relay。
extract_gate_decision() { sed -n '/^HOT_SWITCH_TIME_OK=0/,/^if \[ "$HOT_SWITCH_EFFECTIVE"/p' "$SCRIPT" | sed '$d'; }
gate_ok_at() {
  (
    local remain="$1"
    HOT_SWITCH_GATE_MARGIN=240
    HOT_SWITCH_REMAIN="$remain"
    eval "$(extract_gate_decision)"
    printf '%s' "$HOT_SWITCH_TIME_OK"
  )
}
[ "$(gate_ok_at 239)" = "0" ] && [ "$(gate_ok_at 241)" = "1" ]
ck "R2945: 剩余时间不足闸值 → 热切换关闭（回落 relay）" $?
grep -qF 'if [ "$HOT_SWITCH_TIME_OK" != "1" ]; then' "$SCRIPT"
grep -qF 'HOT_SWITCH_GATE_MARGIN}s, deadline=$RUN_OPENCODE_DEADLINE); falling back' "$SCRIPT"
grep -qF 'rm -f "$EGRESS_DIR/hot-switch.request"' "$SCRIPT"
ck "R2945: 时间不足分支记录回落原因并清理未消费请求" $?

# R3566/R3567: 124（内部截止）与外部终止必须分开判定，日志不能混为一谈。
# uutils timeout 0.10.0 对「自己的截止」和「子进程被它管理的 TERM 杀掉」都返回
# 124，所以判据需要 elapsed/remaining 一起看：只有真的跑满了剩余时间才算到期。
extract_rc_class() { sed -n '/^exit_rc_class()/,/^}/p' "$SCRIPT"; }
RC_CLASS=$(extract_rc_class)
if [ -z "$RC_CLASS" ]; then
  ck "R3566: run-opencode 提供 exit_rc_class 判据" 1
else
  eval "$RC_CLASS"
  [ "$(exit_rc_class 124 600 600)" = "deadline" ];      ck "R3567: 跑满剩余时间的 124 归为内部截止" $?
  [ "$(exit_rc_class 124 60 20851)" = "external" ];     ck "R3567: 60 秒就结束的 124 不再误报到期" $?
  [ "$(exit_rc_class 143 60 20851)" = "external" ];     ck "R3566: rc=143 归为外部信号" $?
  [ "$(exit_rc_class 137 60 20851)" = "external" ];     ck "R3566: rc=137 归为外部信号" $?
  [ "$(exit_rc_class 124 0 0)" = "deadline" ];          ck "R3567: 启动前已到期仍记到期" $?
  [ "$(exit_rc_class 0 10 600)" = "failure" ];          ck "R3566: rc=0 不归为边界" $?
fi
grep -qF 'opencode ended before its deadline' "$SCRIPT"
ck "R3566: 提前终止单独记日志" $?
grep -qF 'signal_stop=true' "$SCRIPT"
ck "R3566: 提前终止暴露 signal_stop 输出" $?
grep -qF '::warning::opencode ended before its deadline' "$SCRIPT"
ck "R3566: 提前终止在 Actions 摘要里显式告警" $?
grep -qF 'case "$(exit_rc_class "$RC" "${OPENCODE_ELAPSED:-0}" "${RUN_REMAIN:-0}")" in' "$SCRIPT"
ck "R3567: 收尾分支按 exit_rc_class + 实际运行时长分流" $?
grep -qF 'OPENCODE_ELAPSED=$(( $(date +%s) - OPENCODE_STARTED_AT ))' "$SCRIPT"
ck "R3567: 记录 opencode 实际运行秒数" $?

if [ "$fail" -eq 0 ]; then
  echo "runtime-deadline: PASS ($total checks)"
else
  echo "runtime-deadline: FAIL"
fi
exit "$fail"
