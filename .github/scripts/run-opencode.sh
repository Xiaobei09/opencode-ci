#!/usr/bin/env bash
# R2631 (operator: "ci日志的格式很混乱"): moved out of iterate.yml.
# GitHub Actions echoes every inline `run:` block into the job log; these six
# blocks alone were most of a round's log. Keeping the logic in a file makes the
# log show only real output. Behavior is unchanged: the step invokes
# `bash -e <file>`, matching the previous default shell.
set +e
# R2792（run 44247706098：`run-opencode.sh: line 388: syntax error`）：本轮启动后
# 仓库里的本脚本被后续提交改写，bash 仍按旧字节偏移继续读 → 把新文件读到一半就
# 语法错误。这里在启动时把整个 scripts 目录复制到 runner 临时目录，并 exec 副本；
# 之后无论仓库文件怎么改，本 run 都只读自己启动时的那份快照。
# 用脚本专属变量，避免子进程误跳过自己的快照（egress-watch 有独立的守卫）。
if [ -z "${RUN_OPENCODE_SNAPSHOT:-}" ]; then
  _ro_src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  _ro_root="${RUNNER_TEMP:-/tmp/opencode}"
  mkdir -p "$_ro_root"
  _ro_snap="$(mktemp -d "$_ro_root/ci-script-snapshot.XXXXXX")" || exit 125
  cp -a "$_ro_src/." "$_ro_snap/" || exit 125
  export RUN_OPENCODE_SNAPSHOT="$_ro_snap"
  exec bash "$_ro_snap/run-opencode.sh" "$@"
fi
# R2631 (operator: "ci日志的格式很混乱"): shared formatting helpers for
# the post-run diagnostics. Sections keep the evidence scannable;
# clip bounds TUI/stack-trace lines that would otherwise wrap.
section() { printf '\n== %s ==\n' "$*"; }
clip() { cut -c1-240; }
# R2661/R2668（运营者：「检查 CI 有没有泄露消息内容/敏感信息」）：这个仓库是
# **public**，Actions 日志人人可见。插件 error/warn 行可能带
# text=/excerpt=/prompt=（消息正文），这里在打印前统一打码；同时兜住
# Telegram token / Bearer 凭据形状的意外拼接，并把完整 ses_/msg_ id 截成
# 前 8 位（保留关联性，不能用于回查私有会话）。
redact() {
  sed -E \
    -e 's/(^|[[:space:]])(text|excerpt|content|prompt|userText|message)=("[^"]*"|[^[:space:]]+)/\1\2=<redacted>/g' \
    -e 's#(/bot)[0-9]{8,10}:[A-Za-z0-9_-]{30,}#\1<telegram-token>#g' \
    -e 's/(^|[^0-9A-Za-z_])[0-9]{8,10}:[A-Za-z0-9_-]{30,}/\1<telegram-token>/g' \
    -e 's/(^|[^0-9A-Za-z_])bot[0-9]{8,10}:[A-Za-z0-9_-]{30,}/\1bot<telegram-token>/g' \
    -e 's/(Bearer[[:space:]]+)[A-Za-z0-9._-]+/\1<redacted>/g' \
    -e 's/(ses_[A-Za-z0-9_-]{4})[A-Za-z0-9_-]+/\1…/g' \
    -e 's/(msg_[A-Za-z0-9_-]{4})[A-Za-z0-9_-]+/\1…/g' \
    -e 's#/bot[0-9]{5,}:[A-Za-z0-9_-]{8,}#/bot<redacted>#g' \
    -e 's/\bbot[0-9]{5,}:[A-Za-z0-9_-]{8,}\b/bot<redacted>/g' \
    -e 's/[0-9]{6,12}:[A-Za-z0-9_-]{30,}/<telegram-token>/g' \
    -e 's/sk-[A-Za-z0-9_-]{12,}/<api-token>/g' \
    -e 's/\b(Bearer)[[:space:]]+[A-Za-z0-9._~+/-]{12,}=*/\1 <bearer-token>/g' \
    -e 's/([?&](api_key|apikey|access_token|token|key)=)[^&[:space:]"\x27<>]{6,}/\1<token>/gI'
# R3032（D3）：与 tg-notify 的 redact_notify_text 六条规则逐字同源，
# 覆盖 sk-/短 Bearer/apiKey 查询参数/短 bot token，避免旁支出口回显第三方凭据。
}
# R2668: public Actions logs are world-readable. Every diagnostic line goes
# through redact() before it reaches stdout; keep the helper for plain echoes
# that are not already piped through a grep/tail chain.
say() { printf '%s\n' "$*" | redact; }
# R2576 (D9): stamp the OpenCode phase so the snapshot step can report
# the real non-opencode wall time (setup + post-run) instead of only
# the setup half. OPENCODE_START_T0 is the boundary between the two.
# R2884: a hot egress switch re-execs this script inside the same CI run;
# the stamp must describe the CI run, not the last process restart.
if [ "${RUN_OPENCODE_HOT_ATTEMPT:-0}" = "0" ]; then
  echo "OPENCODE_START_T0=$(date +%s)" >> "$GITHUB_ENV"
fi
RUN_LOG="$RUNNER_TEMP/opencode-run.log"
# R3864: 插件日志路径与桥同源（桥读 AC_TAP_PATH）。这里只解析一次，
# 诊断/发布/空档采样都引用 $PLUGIN_LOG，避免三处各写默认值后漂移。
PLUGIN_LOG="${AC_TAP_PATH:-/tmp/opencode/v2plugin.log}"
export AC_TAP_PATH="$PLUGIN_LOG"
EGRESS_DIR="${EGRESS_STATE_DIR:-$RUNNER_TEMP/egress}"
export EGRESS_STATE_DIR="$EGRESS_DIR"
export EGRESS_LOCAL_PORT="${EGRESS_LOCAL_PORT:-8089}"
mkdir -p "$EGRESS_DIR"
# R3780: lane requests are per-round intent written by a live bridge. A new
# round must not spend ~9s per lane provisioning exits for a bridge that is
# already gone; hot reload (same round) keeps them, because the host may
# restart while a request is still in flight.
if [ "${RUN_OPENCODE_HOT_ATTEMPT:-0}" = "0" ]; then
  rm -f "$HOME/.config/opencode/exit-lane-requests"/lane-*.json 2>/dev/null || true
fi
# R3569: mark this round as "records its own host" BEFORE any host exists. The
# watcher treats a present (even placeholder) record file as authoritative: if
# no recorded pid is alive, nothing of this round is running, so it must not
# fall back to the machine-wide pattern match. Only a legacy watcher started by
# a pre-R3569 run-opencode.sh sees no file at all.
printf '0 0 0 0\n' > "$EGRESS_DIR/host.pid"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=hot-switch-reason.sh
. "$SCRIPT_DIR/hot-switch-reason.sh"
# R3330：运营者要求默认工作区统一放到 targets 根（不再区分桥自修/多项目）。
# 新会话、恢复会话、rollover/CI 恢复创建的新会话都跟随宿主的 location。
# 只把目录作为 opencode 的位置参数传入，**不要 cd**：本脚本大量依赖
# $GITHUB_WORKSPACE/.github/scripts/...，进程 cwd 必须留在 CI 仓。
# 桥代码仍走 $SESSIONS_DIR/opencode/config 绝对路径，不受启动目录影响。
# >>> default workspace (test: default-workspace.test.sh) >>>
WORK_DIR="${DEFAULT_WORKSPACE:-${TARGETS_DIR:-/home/runner/work/targets}}"
if [ ! -d "$WORK_DIR" ]; then
  # fail closed：宁可本轮不启动，也不能悄悄回落到公开的 CI 仓（默认 cwd 决定
  # 模型删除/改写文件时的爆炸半径）。正常的 Prepare target workspace 已先建目录。
  echo "::error::default workspace missing: $WORK_DIR (refusing to fall back to the public CI checkout)"
  exit 1
fi
# <<< default workspace (test: default-workspace.test.sh) <<<
PROXY_PID=""
WATCH_PID=""
HOT_RELOAD_PID=""
STEP_GAP_PID=""
STEP_GAP_DIR="$RUNNER_TEMP/step-gap"
STEP_GAP_PIDFILE="$EGRESS_DIR/step-gap.pid"
# R2884: the repo->live hot-reload watcher is independent of the OpenCode
# process; adopt it across a hot restart instead of starting a second one.
if [ -n "${EGRESS_HOT_RELOAD_PID:-}" ] && kill -0 "$EGRESS_HOT_RELOAD_PID" 2>/dev/null; then
  HOT_RELOAD_PID="$EGRESS_HOT_RELOAD_PID"
fi
PROXY_READY=0
cleanup_egress() {
  # R2824: stop the repo->live hot-reload watcher before the egress helpers;
  # no more code edits can arrive after OpenCode exits.
  if [ -n "${HOT_RELOAD_PID:-}" ]; then
    kill "$HOT_RELOAD_PID" 2>/dev/null
    wait "$HOT_RELOAD_PID" 2>/dev/null
  fi
  # R3520: the gap sampler only observes the host; stop it with the round.
  if [ -n "${STEP_GAP_PID:-}" ]; then
    kill "$STEP_GAP_PID" 2>/dev/null
    wait "$STEP_GAP_PID" 2>/dev/null
    rm -f "$STEP_GAP_PIDFILE" 2>/dev/null
  fi
  if [ -n "$WATCH_PID" ]; then
    # R3324: the watcher's watchdog subshells (no-progress/no-output/path
    # recheck) are its children. Killing only the parent would orphan them; an
    # orphan can later write a stop marker against a *different* attempt. Reap
    # the tree exactly like the hot-switch path above.
    pkill -TERM -P "$WATCH_PID" 2>/dev/null || true
    kill "$WATCH_PID" 2>/dev/null
    wait "$WATCH_PID" 2>/dev/null
  fi
  if [ -n "${GATEWAY_PID:-}" ]; then
    kill "$GATEWAY_PID" 2>/dev/null
    wait "$GATEWAY_PID" 2>/dev/null
  fi
  rm -f "$EGRESS_DIR/gateway.pid" 2>/dev/null
  if [ -n "$PROXY_PID" ]; then
    kill "$PROXY_PID" 2>/dev/null
    wait "$PROXY_PID" 2>/dev/null
  fi
}
trap cleanup_egress EXIT

# R3830（运营者：「ci不能正常取消」）：runner 取消时只把 SIGINT 发给**步骤入口
# 进程**。步骤原来是 `bash -e run-opencode.sh`，入口 bash 在前台等本脚本；本
# 脚本又在前台等后台 `timeout`/OpenCode。入口 bash 死了，host 进程树却还活着，
# 步骤的 stdout 管道不关闭，runner 只能等服务器 5 分钟强杀（2026-12-13 两次
# 菜单重启实测：新 run 创建后 4 分 55 秒旧 run 才结束）。步骤侧用 `exec` 让本
# 脚本成为入口进程（见 iterate.yml），这里收到 INT/TERM 就主动杀 host/egress
# 进程树并立即退出，不再把取消拖到 5 分钟后。
cancel_round() { # <sig>
  local sig="${1:-TERM}" p
  say "cancellation requested (${sig}); stopping OpenCode and egress helpers"
  # 取消路径不再等 cleanup_egress 的 wait：任何一环卡住都会把步骤重新拖回
  # 5 分钟强杀窗。已知 pid 全部先 TERM 再 KILL，其余交给 runner 清理。
  trap - INT TERM EXIT
  for p in "${HOST_PID:-}" "${HOST_WRAPPER_PID:-}" "${WATCH_PID:-}" \
           "${GATEWAY_PID:-}" "${PROXY_PID:-}" "${HOT_RELOAD_PID:-}" \
           "${STEP_GAP_PID:-}" "${POOL_PID:-}" "${SUPERVISE_PID:-}"; do
    [ -n "$p" ] && kill -TERM "$p" 2>/dev/null || true
  done
  [ -n "${WATCH_PID:-}" ] && pkill -TERM -P "$WATCH_PID" 2>/dev/null || true
  # host 是 `&` 起的后台作业（SIGINT 被忽略）且在 `timeout` 后面；给 1 秒
  # 收尾，然后 SIGKILL，确保步骤不会因为 host 未退而挂住。
  sleep 1
  for p in "${HOST_PID:-}" "${HOST_WRAPPER_PID:-}" "${WATCH_PID:-}" \
           "${GATEWAY_PID:-}" "${PROXY_PID:-}" "${HOT_RELOAD_PID:-}" \
           "${STEP_GAP_PID:-}" "${POOL_PID:-}" "${SUPERVISE_PID:-}"; do
    [ -n "$p" ] && kill -KILL "$p" 2>/dev/null || true
  done
  exit 130
}
trap 'cancel_round INT' INT
trap 'cancel_round TERM' TERM

# R3572: a lost watcher ends the round in the failure class, and a failure does
# not relay -- so the loop stops until a human acts. Say it out loud on Telegram
# instead of leaving the only trace in the Actions log. tg-notify.sh owns the
# per-Bot switches, retries and redaction; a missing/failing sender is cosmetic
# and must never change the round's outcome.
notify_monitor_loss() { # <watch-pid>
  local bin="${TG_NOTIFY_BIN:-$SCRIPT_DIR/tg-notify.sh}" wpid="${1:-?}"
  [ -x "$bin" ] || return 0
  printf '%s\n' "⚠️ 监控丢失：egress watcher 在轮次中途退出（pid=$wpid），已停止 OpenCode 并以失败收尾（不接力）。需要手动派新 run。" \
    | timeout 20 bash "$bin" monitoring-loss >/dev/null 2>&1 || true
}

# R3787: a host stuck in uninterruptible IO (D state) survives SIGKILL. The
# watcher leaves $EGRESS_DIR/stop-stuck when its KILL escalation did not land;
# the round must end in the failure class right away (no relay) instead of
# occupying a runner until the 6h job cap.
notify_stuck_host() { # <host-pid> <marker>
  local bin="${TG_NOTIFY_BIN:-$SCRIPT_DIR/tg-notify.sh}" hpid="${1:-?}" marker="${2:-}"
  local why=""
  [ -n "$marker" ] && [ -f "$marker" ] && why=$(tr '\n' ' ' < "$marker" 2>/dev/null | cut -c1-200)
  [ -x "$bin" ] || return 0
  printf '%s\n' "🧊 宿主卡死：OpenCode 在不可中断 IO（D 状态）中未响应 SIGKILL（pid=$hpid），已按失败收尾（不接力）。${why:+标记：$why }需要手动派新 run 并检查宿主资源。" \
    | timeout 20 bash "$bin" host-stuck >/dev/null 2>&1 || true
}

# R3848: the in-process bridge watchdog dies with the event loop, and the
# watcher's no-output probe lives in another shell that can also stall. This is
# the last independent line of defence: run-opencode's supervisor checks the
# same log mtimes itself and ends the round in the failure class. Alert the
# operator with the same honesty as the other two failure paths (no relay).
notify_host_stalled() { # <host-pid> <threshold-seconds>
  local bin="${TG_NOTIFY_BIN:-$SCRIPT_DIR/tg-notify.sh}" hpid="${1:-?}" secs="${2:-900}"
  [ -x "$bin" ] || return 0
  printf '%s\n' "🥶 宿主零输出：OpenCode/代理/插件日志已连续 ${secs}s 没有增长（pid=$hpid），桥与外部看门狗都没能恢复。已按失败收尾（不接力），并尝试在强杀前写 Node 诊断报告。需要手动派新 run。" \
    | timeout 20 bash "$bin" host-stalled >/dev/null 2>&1 || true
}

# R3570: wait for the host while proving the watcher is still alive. R2575 only
# checks that the watcher survived its first second; a watcher that dies later
# (crash, OOM, a masked `set -u` error) silently disables quota/403/no-progress
# stops, and the round keeps burning budget on a failing egress while every log
# line looks normal. Every legitimate watcher exit writes the stop marker first,
# so "dead watcher + no marker" is unambiguous evidence of lost monitoring.
# Prints `lost` in that case, `ok` otherwise (also for an empty/unknown pid).
supervise_host() { # <host-pid> <watch-pid> <stop-file> [stuck-file] [stall-seconds] [stall-files]
  local host="${1:-}" watch="${2:-}" stop="${3:-/dev/null}" stuck="${4:-}"
  local stall_secs="${5:-0}" stall_files="${6:-}"
  local poll="${EGRESS_SUPERVISE_POLL:-1}" settle="${EGRESS_STUCK_SETTLE:-6}" waited=0
  local stall_every="${EGRESS_SUPERVISE_STALL_EVERY:-60}" since_stall=0 stall_verdict=""
  case "$stall_secs" in ''|*[!0-9]*) stall_secs=0 ;; esac
  case "$stall_every" in ''|*[!0-9]*|0) stall_every=60 ;; esac
  stuck_pending() { [ -n "$stuck" ] && [ "$stuck" != "0" ] && [ -f "$stuck" ]; }
  while kill -0 "$host" 2>/dev/null; do
    # R3787: the watcher proved its KILL escalation did not land. Report it
    # before the watcher-liveness check: the watcher legitimately exits right
    # after writing the marker, and waiting here is exactly the 6h-cap hang.
    if stuck_pending; then
      printf 'stuck'
      return 0
    fi
    if [ -n "$watch" ] && [ "$watch" != "0" ] \
       && ! kill -0 "$watch" 2>/dev/null && [ ! -f "$stop" ]; then
      printf 'lost'
      return 0
    fi
    # R3848: the watcher's own no-output probe is a sibling shell that can stall
    # with the host (2026-12-14: both the plugin event loop and watch.log stopped
    # at 07:09:40Z; the round then sat until a human cancelled the run). This
    # supervisor is a separate bash process, so it re-checks the same mtimes and
    # reports `stalled` even when the watcher never fires. Fail-open: a missing
    # probe or unreadable files returns `ok`.
    if [ "$stall_secs" -gt 0 ]; then
      since_stall=$((since_stall + 1))
      if [ "$since_stall" -ge "$stall_every" ]; then
        since_stall=0
        # shellcheck disable=SC2086
        stall_verdict=$(timeout 15 bash "$SCRIPT_DIR/no-output-check.sh" \
          "$stall_secs" "$(date +%s)" $stall_files 2>/dev/null || true)
        case "$stall_verdict" in
          stop\ *) printf 'stalled'; return 0 ;;
        esac
      fi
    fi
    sleep "$poll"
  done
  # R3787: after a stop, the watcher waits a grace period before deciding that
  # its SIGKILL landed. If killing the `timeout` wrapper makes this loop exit
  # first, the verdict can arrive a couple of seconds later. Without this
  # bounded settle window that race would classify the round as an external
  # kill and relay it while the D-state child is still alive.
  if [ -f "$stop" ]; then
    while [ "$waited" -lt "$settle" ]; do
      if stuck_pending; then
        printf 'stuck'
        return 0
      fi
      sleep 1
      waited=$((waited + 1))
    done
  fi
  printf 'ok'
}
# R2575 (D8): the old `else` branch treated a missing handoff as
# "direct connection" and started OpenCode with no proxy at all. Since
# selection always writes the handoff before this step, absence means
# selection/handoff failed: end the round instead of silently burning
# the runner IP's quota.
if [ ! -s "$RUNNER_TEMP/exit-proxy.env" ]; then
  echo "::error::egress handoff $RUNNER_TEMP/exit-proxy.env is missing; refusing to start OpenCode without a verified egress (no direct fallback)"
  exit 1
fi
# R2575 (D8): the watcher proves provider=selected using this state
# file; if it is missing the startup path check is skipped entirely.
if [ ! -s "$HOME/.config/opencode/exit-proxy.json" ]; then
  echo "::error::egress state $HOME/.config/opencode/exit-proxy.json is missing; refusing to start OpenCode without a verifiable egress (no direct fallback)"
  exit 1
fi
set -a
# shellcheck disable=SC1091
. "$RUNNER_TEMP/exit-proxy.env"
set +a
if [ -z "${HTTPS_PROXY:-}" ] || [ -z "${HTTP_PROXY:-}" ]; then
  echo "::error::egress handoff $RUNNER_TEMP/exit-proxy.env is incomplete (HTTP(S)_PROXY unset); refusing to start OpenCode without a verified egress (no direct fallback)"
  exit 1
fi
if [ ! -s "$EGRESS_DIR/upstream" ]; then
  echo "::error::egress upstream $EGRESS_DIR/upstream is missing; refusing to start OpenCode without a verified egress (no direct fallback)"
  exit 1
fi
proxy_healthy() {
  curl -sS -m 4 -x "http://127.0.0.1:${EGRESS_LOCAL_PORT}" \
    -o /dev/null https://opencode.ai/cdn-cgi/trace 2>/dev/null
}
start_proxy() {
  python3 "$SCRIPT_DIR/egress-proxy.py" \
    > "$EGRESS_DIR/proxy.log" 2>&1 &
  PROXY_PID=$!
  for _ in $(seq 1 12); do
    if ! kill -0 "$PROXY_PID" 2>/dev/null; then break; fi
    if proxy_healthy; then
      PROXY_READY=1
      return 0
    fi
    sleep 0.25
  done
  return 1
}
# R3770: one optional gateway process serving the extra egress lane(s). A
# session bound to provider `opencode-x1` talks plain HTTP to 127.0.0.1:8101;
# the gateway opens its own TLS connection through the slot's upstream, so it
# is independent of the canonical 8089 CONNECT proxy. A failure here is
# non-fatal: the canonical lane is the remote-repair channel.
GATEWAY_LANE="${EGRESS_EXTRA_LANE:-1}"
GATEWAY_PORT="${EGRESS_EXTRA_PORT:-8101}"
GATEWAY_PROVIDER="${EGRESS_EXTRA_PROVIDER:-opencode-x1}"
# R3780: the alias pool. All lane ports are declared/listened from boot (the
# host cannot add providers at runtime); upstream selection stays demand-driven
# via exit-pool-manager.sh. EGRESS_EXTRA_LANES=0 keeps the old canonical-only /
# two-lane behavior (EGRESS_EXTRA_SLOTS=0 disables the pool entirely).
EXTRA_LANES="${EGRESS_EXTRA_LANES:-16}"
case "$EXTRA_LANES" in ''|*[!0-9]*) EXTRA_LANES=16 ;; esac
[ "$EXTRA_LANES" -gt 32 ] && EXTRA_LANES=32
GATEWAY_BASE_PORT="${EGRESS_EXTRA_BASE_PORT:-8101}"
case "$GATEWAY_BASE_PORT" in ''|*[!0-9]*) GATEWAY_BASE_PORT=8101 ;; esac
SLOTS_ENABLED=1
[ "${EGRESS_EXTRA_SLOTS:-1}" = "0" ] && SLOTS_ENABLED=0
POOL_ENABLED=0
[ "$SLOTS_ENABLED" = 1 ] && [ "$EXTRA_LANES" -ge 3 ] && POOL_ENABLED=1
POOL_LANES="$EXTRA_LANES"
[ "$SLOTS_ENABLED" = 1 ] || POOL_LANES=0
# Lane 1 is always the first port of the pool. If the legacy single-lane env
# disagrees, the pool wins so the alias pin and the listener stay identical.
[ "$POOL_ENABLED" = 1 ] && GATEWAY_PORT="$GATEWAY_BASE_PORT"
gateway_slots_spec() {
  local i port spec=""
  # EGRESS_EXTRA_LANES=0 disables the pool; a legacy lane-1 listener may still
  # exist (restored session on opencode-x1), so keep its single-port spec.
  if [ "$EXTRA_LANES" -lt 1 ]; then
    printf '%s:%s' "$GATEWAY_PORT" "$GATEWAY_LANE"
    return 0
  fi
  i=1
  while [ "$i" -le "$EXTRA_LANES" ]; do
    port=$((GATEWAY_BASE_PORT + i - 1))
    spec="${spec:+$spec,}${port}:${i}"
    i=$((i + 1))
  done
  printf '%s' "$spec"
}
GATEWAY_DIR="$EGRESS_DIR/slots/$GATEWAY_LANE"
GATEWAY_PIDFILE="$EGRESS_DIR/gateway.pid"
GATEWAY_PID="${EGRESS_GATEWAY_PID:-}"
GATEWAY_READY=0
# R3847: the bridge writes the menu preference; CI applies it at listener start.
# Byte pump is honored only when the exit-pool switch is explicitly on; a missing
# or corrupt preference always means curl (the proven remote-repair path).
# shellcheck source=egress-engine-lib.sh
. "$SCRIPT_DIR/egress-engine-lib.sh"
EGRESS_ENGINE="$(egress_engine_effective)"
POOL_PIDFILE="$EGRESS_DIR/exit-pool-manager.pid"
POOL_PID=""
# R3770: the live config is restored state; the committed CI `opencode.json` is
# the only source for alias providers. Merge before the host starts, otherwise
# `/exit` can never resolve `opencode-xN`. Run even when the lane is unavailable:
# a session already switched to an alias must still resolve it to switch back.
REPO_CFG="${GITHUB_WORKSPACE:-}/opencode.json"
if [ -s "$REPO_CFG" ]; then
  python3 "$SCRIPT_DIR/merge-provider-aliases.py" \
    "$REPO_CFG" "$HOME/.config/opencode/opencode.json" "$GATEWAY_PROVIDER" "$GATEWAY_PORT" \
    || echo "::warning::could not merge provider aliases; extra exit will not be selectable"
fi
gateway_healthy() {
  curl -fsS -m 2 "http://127.0.0.1:${GATEWAY_PORT}/__egress_health" 2>/dev/null \
    | jq -e --argjson lane "$GATEWAY_LANE" '.ok == true and .lane == $lane' >/dev/null 2>&1
}
listener_pid_owned() { # <pid>
  local p="${1:-}"
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null \
    && grep -qaE 'egress-gateway\.py|byte-pump/pump\.mjs' "/proc/$p/cmdline" 2>/dev/null
}
set_active_engine() { # <curl|pump>
  printf '%s\n' "$1" > "$EGRESS_DIR/engine.active" 2>/dev/null || true
}
start_gateway() {
  EGRESS_GATEWAY_SLOTS="$(gateway_slots_spec)" \
  EGRESS_STATE_DIR="$EGRESS_DIR" \
    python3 "$SCRIPT_DIR/egress-gateway.py" \
    > "$EGRESS_DIR/gateway.log" 2>&1 &
  GATEWAY_PID=$!
  printf '%s\n' "$GATEWAY_PID" > "$GATEWAY_PIDFILE" 2>/dev/null || true
  set_active_engine curl
  for _ in $(seq 1 20); do
    if ! kill -0 "$GATEWAY_PID" 2>/dev/null; then break; fi
    if gateway_healthy; then
      GATEWAY_READY=1
      return 0
    fi
    sleep 0.25
  done
  return 1
}
# R3847: same lane contract as egress-gateway.py, but a byte-faithful forwarder.
# One process serves every lane (PUMP_LANES); each request re-reads the lane's
# upstream file, so manager rotations need no restart.
start_pump() {
  local ps node_bin
  ps=$(pump_script) || return 1
  node_bin=$(command -v node) || return 1
  PUMP_LANES="$(gateway_slots_spec)" \
  PUMP_STATE_DIR="$EGRESS_DIR" \
  PUMP_DEBUG="${PUMP_DEBUG:-0}" \
    "$node_bin" "$ps" > "$EGRESS_DIR/gateway.log" 2>&1 &
  GATEWAY_PID=$!
  printf '%s\n' "$GATEWAY_PID" > "$GATEWAY_PIDFILE" 2>/dev/null || true
  set_active_engine pump
  for _ in $(seq 1 20); do
    if ! kill -0 "$GATEWAY_PID" 2>/dev/null; then break; fi
    if gateway_healthy; then
      GATEWAY_READY=1
      return 0
    fi
    sleep 0.25
  done
  return 1
}
start_listener() {
  if [ "$EGRESS_ENGINE" = "pump" ]; then start_pump; else start_gateway; fi
}
# R3780: publish the full lane table the bridge reads. The dedicated script
# derives every lane from the slot state, the bridge's request files and the
# manager markers; keeping it out of this file also lets the manager refresh
# the table without re-running the supervisor.
write_exit_slots() { # [reason ignored; kept for existing call sites]
  EGRESS_EXTRA_LANES="$POOL_LANES" \
  EGRESS_EXTRA_BASE_PORT="$GATEWAY_BASE_PORT" \
    bash "$SCRIPT_DIR/write-exit-slots.sh"
}
# R3520（运营者：「以后宿主总是开 debug，进一步抓出根本原因」）：步间空档的
# 活体探针。空档里没有 socket、没有 assistant 行，INFO 日志什么都看不见，所以
# 探针在空档发生时抓现场（线程 wchan / 连接 / DB 时序）。它只读 DB，不碰宿主。
# 热切换 exec 会保留同一个 bash pid，探针跨热切换存活；新实例按 pidfile 认领，
# 避免起第二个采集器。
start_step_gap_probe() {
  if [ "${STEP_GAP_PROBE:-1}" = "0" ]; then
    echo "step gap probe disabled (STEP_GAP_PROBE=0)"
    return 0
  fi
  mkdir -p "$STEP_GAP_DIR" 2>/dev/null
  if [ -s "$STEP_GAP_PIDFILE" ]; then
    _sg=$(tr -cd '0-9' < "$STEP_GAP_PIDFILE" 2>/dev/null | head -c 9)
    if [ -n "$_sg" ] && kill -0 "$_sg" 2>/dev/null \
       && grep -qa 'step-gap-probe' "/proc/$_sg/cmdline" 2>/dev/null; then
      STEP_GAP_PID="$_sg"
      echo "step gap probe adopted: pid=$STEP_GAP_PID out=$STEP_GAP_DIR"
      return 0
    fi
  fi
  STEP_GAP_DB="${STEP_GAP_DB:-$HOME/.local/share/opencode/opencode.db}" \
  STEP_GAP_OUT="$STEP_GAP_DIR" \
  STEP_GAP_RUN_LOG="$RUN_LOG" \
  STEP_GAP_THRESHOLD="${STEP_GAP_THRESHOLD:-90}" \
  STEP_GAP_NO_START_THRESHOLD="${STEP_GAP_NO_START_THRESHOLD:-180}" \
    bash "$SCRIPT_DIR/step-gap-probe.sh" >> "$STEP_GAP_DIR/probe.log" 2>&1 &
  STEP_GAP_PID=$!
  printf '%s\n' "$STEP_GAP_PID" > "$STEP_GAP_PIDFILE" 2>/dev/null
  echo "step gap probe started: pid=$STEP_GAP_PID out=$STEP_GAP_DIR threshold=${STEP_GAP_THRESHOLD:-90}s"
}
# R2884: on a hot restart the proxy (and its hot-swappable upstream) must
# survive. Adopt the pid passed by the previous instance instead of starting a
# second listener on the same port; the upstream file, not the proxy address,
# is what changes.
PROXY_PID="${EGRESS_PROXY_PID:-}"
if [ -n "$PROXY_PID" ] && kill -0 "$PROXY_PID" 2>/dev/null; then
  echo "egress proxy: adopting pid=$PROXY_PID across hot restart"
  for _ in $(seq 1 12); do
    if proxy_healthy; then PROXY_READY=1; break; fi
    sleep 0.25
  done
  if [ "$PROXY_READY" != 1 ]; then
    echo "::warning::adopted egress proxy pid=$PROXY_PID is not healthy; restarting it"
    kill "$PROXY_PID" 2>/dev/null || true
    wait "$PROXY_PID" 2>/dev/null || true
    PROXY_PID=""
  fi
else
  PROXY_PID=""
fi
if [ "$PROXY_READY" != 1 ]; then
  start_proxy || true
fi
if [ "$PROXY_READY" = 1 ]; then
  export EGRESS_PROXY_PID="$PROXY_PID"
  # R2884: a previous attempt's watcher was stopped before rotation. The new
  # watcher must not replay the old attempt's quota lines.
  if [ "${RUN_OPENCODE_HOT_ATTEMPT:-0}" -gt 0 ] 2>/dev/null; then
    export EGRESS_WATCH_TAIL_FROM_END=1
    export EGRESS_WATCH_APPEND=1
  fi
  echo "egress proxy: ${HTTPS_PROXY:-none} kind=$(jq -r '.kind // "?"' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null) upstream=$(cat "$EGRESS_DIR/upstream" 2>/dev/null || echo '?') egress=$(jq -r '.egress_ip // "?"' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null)"
  bash "$SCRIPT_DIR/egress-watch.sh" "$RUN_LOG" \
    >> "$EGRESS_DIR/watch.log" 2>&1 &
  WATCH_PID=$!
  # R2575 (D8): a watcher that dies at startup leaves the round with
  # no quota/failure monitoring. Its own pre-start rejection is
  # handled by the stop marker below; any other early exit is fatal.
  sleep 1
  if ! kill -0 "$WATCH_PID" 2>/dev/null && [ ! -f "$EGRESS_DIR/stop" ]; then
    echo "::error::egress watcher exited during startup without a stop marker; refusing to run OpenCode unmonitored"
    tail -20 "$EGRESS_DIR/watch.log" 2>/dev/null | redact || true
    exit 1
  fi
else
  # R2567 (operator): a failed local proxy must not silently fall
  # back to direct; otherwise the run burns the runner IP's quota
  # while the logs still claim a relay was selected.
  echo "::error::local egress proxy is not ready (no provider trace through it); refusing direct fallback and ending this run"
  tail -20 "$EGRESS_DIR/proxy.log" 2>/dev/null || true
  exit 1
fi
# R3770/R3780: one gateway process serves every extra lane. In pool mode it is
# started even before any lane has an upstream: the host's provider aliases are
# fixed at boot, and the manager adds upstreams on demand. With a legacy
# 1-2 lane config keep the old "only start when lane 1 was selected" behavior.
pool_pid_owned() { # <pid>
  local p="${1:-}"
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null \
    && grep -qa 'exit-pool-manager\.sh' "/proc/$p/cmdline" 2>/dev/null
}
start_pool_manager() {
  local _pm="" _sup=""
  if [ -s "$POOL_PIDFILE" ]; then
    read -r _pm _sup < "$POOL_PIDFILE" 2>/dev/null || true
    case "${_pm:-}" in ''|*[!0-9]*) _pm="" ;; esac
    # The supervisor pid ties a manager to this round. Hot reload keeps the
    # same bash pid, so adoption is safe; a manager left by an older round is
    # not adopted (it exits on its own next tick).
    if [ -n "$_pm" ] && [ "${_sup:-}" = "$$" ] && pool_pid_owned "$_pm"; then
      POOL_PID="$_pm"
      say "exit pool manager adopted: pid=$POOL_PID lanes=$EXTRA_LANES"
      return 0
    fi
  fi
  EXIT_POOL_SUPERVISOR_PID=$$ \
  EGRESS_EXTRA_LANES="$EXTRA_LANES" \
  EGRESS_EXTRA_BASE_PORT="$GATEWAY_BASE_PORT" \
    nohup bash "$SCRIPT_DIR/exit-pool-manager.sh" \
    >> "$EGRESS_DIR/exit-pool-manager.log" 2>&1 &
  POOL_PID=$!
  printf '%s %s\n' "$POOL_PID" "$$" > "$POOL_PIDFILE" 2>/dev/null || true
  say "exit pool manager started: pid=$POOL_PID lanes=$EXTRA_LANES log=$EGRESS_DIR/exit-pool-manager.log"
}
if [ "$SLOTS_ENABLED" = 1 ] && { [ "$POOL_ENABLED" = 1 ] || [ -s "$GATEWAY_DIR/upstream" ]; }; then
  ACTIVE_ENGINE="$(head -n 1 "$EGRESS_DIR/engine.active" 2>/dev/null | tr -cd 'a-z' || true)"
  case "$ACTIVE_ENGINE" in curl|pump) ;; *) ACTIVE_ENGINE="" ;; esac
  echo "egress engine: selected=$(egress_engine_pref) effective=$EGRESS_ENGINE active=${ACTIVE_ENGINE:-unknown} pool=$(exit_pool_user_enabled && echo on || echo off)"
  if [ -n "$GATEWAY_PID" ] && ! listener_pid_owned "$GATEWAY_PID"; then GATEWAY_PID=""; fi
  if [ -z "$GATEWAY_PID" ] && [ -s "$GATEWAY_PIDFILE" ]; then
    _gp=$(tr -cd '0-9' < "$GATEWAY_PIDFILE" 2>/dev/null | head -c 9)
    listener_pid_owned "$_gp" && GATEWAY_PID="$_gp"
  fi
  # A listener of the other engine must not be adopted: stop it before binding
  # the same ports with the desired engine.
  if [ -n "$GATEWAY_PID" ] && [ "$ACTIVE_ENGINE" != "$EGRESS_ENGINE" ]; then
    kill "$GATEWAY_PID" 2>/dev/null
    wait "$GATEWAY_PID" 2>/dev/null
    GATEWAY_PID=""
    rm -f "$GATEWAY_PIDFILE" 2>/dev/null
    echo "egress gateway: stopped pid for engine change ${ACTIVE_ENGINE:-unknown} -> $EGRESS_ENGINE"
    ACTIVE_ENGINE=""
  fi
  if [ -n "$GATEWAY_PID" ] && gateway_healthy; then
    GATEWAY_READY=1
    echo "egress gateway: adopting pid=$GATEWAY_PID engine=$EGRESS_ENGINE lane=$GATEWAY_LANE port=$GATEWAY_PORT lanes=$EXTRA_LANES"
  elif [ -z "$GATEWAY_PID" ] && gateway_healthy && [ "$ACTIVE_ENGINE" = "$EGRESS_ENGINE" ]; then
    # The listener belongs to us (its health shape is lane-specific) but the
    # pid was lost across a restart; use it without claiming ownership.
    GATEWAY_READY=1
    echo "egress gateway: adopting unowned listener engine=$EGRESS_ENGINE lane=$GATEWAY_LANE port=$GATEWAY_PORT lanes=$EXTRA_LANES"
  else
    GATEWAY_PID=""
    if start_listener; then
      echo "egress gateway: started engine=$EGRESS_ENGINE pid=$GATEWAY_PID lane=$GATEWAY_LANE port=$GATEWAY_PORT lanes=$EXTRA_LANES"
    elif [ "$EGRESS_ENGINE" = "pump" ]; then
      if [ -n "$GATEWAY_PID" ]; then
        kill "$GATEWAY_PID" 2>/dev/null
        wait "$GATEWAY_PID" 2>/dev/null
      fi
      GATEWAY_PID=""
      echo "::warning::byte pump failed to start; falling back to curl gateway (canonical egress continues)"
      tail -20 "$EGRESS_DIR/gateway.log" 2>/dev/null | redact || true
      if start_gateway; then
        EGRESS_ENGINE="curl"
        echo "egress gateway: fallback started engine=curl pid=$GATEWAY_PID lane=$GATEWAY_LANE port=$GATEWAY_PORT"
      else
        echo "::warning::extra egress gateway failed to start; extra lanes stay unavailable (canonical egress continues)"
        tail -20 "$EGRESS_DIR/gateway.log" 2>/dev/null | redact || true
      fi
    else
      echo "::warning::extra egress gateway failed to start; extra lanes stay unavailable (canonical egress continues)"
      tail -20 "$EGRESS_DIR/gateway.log" 2>/dev/null | redact || true
    fi
  fi
  if [ "$GATEWAY_READY" = 1 ]; then
    export EGRESS_GATEWAY_PID="$GATEWAY_PID"
    echo "egress lane $GATEWAY_LANE: engine=$EGRESS_ENGINE provider=$GATEWAY_PROVIDER port=$GATEWAY_PORT upstream=$(cat "$GATEWAY_DIR/upstream" 2>/dev/null || echo '?') egress=$(jq -r '.egress_ip // "?"' "$GATEWAY_DIR/exit-proxy.json" 2>/dev/null || echo '?')"
  fi
  write_exit_slots "" || echo "::warning::could not write exit-slots.json (lanes=$POOL_LANES)"
  if [ "$POOL_ENABLED" = 1 ]; then start_pool_manager; fi
else
  write_exit_slots "" || true
  if [ "$SLOTS_ENABLED" = 0 ]; then
    echo "egress pool: disabled (EGRESS_EXTRA_SLOTS=0; canonical egress only)"
  else
    echo "egress lane $GATEWAY_LANE: not selected (canonical egress only)"
  fi
fi
# R2755 (operator: "增加一个恢复模式：要求使用干净环境，自动新增一个会话并且临时将
# 一个bot的会话切换到这个会话，并且注入提示词，要求其修复ci，同时其他会话都不
# 运行，完成之后也不保存会话").
# The clean recovery preparation must run before we probe/choose the bound session,
# because it deliberately clears every front/pinned target and the session DB.
# It also disables resume-once and the rolling env-sync: recovery is a one-shot
# clean room and the workflow must not save this session.
if [ "${CI_RECOVERY:-0}" = "1" ]; then
  # R2884: clean recovery is a one-shot room; hot switch is disabled for it.
  # Guard the destructive prep anyway in case a future re-exec slips through.
  if [ "${RUN_OPENCODE_HOT_ATTEMPT:-0}" = "0" ]; then
    section "clean recovery prep"
    bash "$SCRIPT_DIR/prepare-recovery.sh"
  fi
  export CI_RESUME_ONCE=0
  export RESUME_ONCE_SIDS=""
  export ENV_SYNC_SCRIPT=/nonexistent
else
  # R2755: a normal run must never inherit a stale recovery marker (it is not
  # snapshotted, but a cancelled recovery could leave one in a reused HOME).
  rm -f "$HOME/.config/opencode/ci-recovery-active.json" \
        "$HOME/.config/opencode/ci-recovery.json" 2>/dev/null || true
fi
# R2618: no default per-round timeout. The old 600s budget killed a
# healthy, still-working turn every 10 minutes and relayed a new run.
# 0 = run until OpenCode exits or the egress watcher sees a verified
# quota 429 (R2620: the first one ends the round).
BUDGET="${BUDGET_SECONDS:-0}"
case "$BUDGET" in ''|*[!0-9]*) BUDGET=0 ;; esac
# R2940（运营者：CI job 6h 硬上限不得触发；显式时长限制时仍允许热切换）：
# 旧实现把 BUDGET 当成**每次 attempt** 的 timeout，热切换 exec 后重新计时，长轮次
# 会一路顶到 workflow 的 timeout-minutes: 360。这里改成整轮唯一的绝对截止时间：
# 首次进入计算一次并 export，exec 重启沿用同一时间戳；每次 opencode 只用剩余时间。
# 内部上限比 job 硬上限少留一段收尾窗口，避免快照/接力正在写时被 SIGKILL。
CI_JOB_HARD_CAP_SECONDS=21600
RUN_OPENCODE_EXIT_MARGIN="${RUN_OPENCODE_EXIT_MARGIN:-600}"
case "$RUN_OPENCODE_EXIT_MARGIN" in ''|*[!0-9]*) RUN_OPENCODE_EXIT_MARGIN=600 ;; esac
if [ "$RUN_OPENCODE_EXIT_MARGIN" -ge "$CI_JOB_HARD_CAP_SECONDS" ]; then
  RUN_OPENCODE_EXIT_MARGIN=600
fi
if [ -n "${RUN_OPENCODE_DEADLINE:-}" ] 2>/dev/null \
   && case "$RUN_OPENCODE_DEADLINE" in ''|*[!0-9]*) false ;; *) true ;; esac; then
  : # 热切换后的 exec：沿用首次进入时算出的绝对截止时间
else
  _deadline_now=$(date +%s)
  _deadline_window=$((CI_JOB_HARD_CAP_SECONDS - RUN_OPENCODE_EXIT_MARGIN))
  [ "$_deadline_window" -lt 60 ] && _deadline_window=60
  if [ "$BUDGET" -gt 0 ] && [ "$BUDGET" -lt "$_deadline_window" ]; then
    _deadline_window=$BUDGET
  fi
  RUN_OPENCODE_DEADLINE=$(( _deadline_now + _deadline_window ))
  # R2945：job 的 timeout-minutes: 360 从 **job 启动** 计，而本脚本从 checkout/
  # restore/选出口之后才开始。workflow 已记录 PRE_OPENCODE_T0，必须拿它锚定
  # 硬上限，否则前置阶段耗时 > exit_margin 时我们的“正常收尾”会晚于 GitHub SIGKILL。
  # 只在 T0 合法且落在本轮 6h 窗口内时采信，防止陈旧/未来时间戳把 deadline 拉到过去。
  case "${PRE_OPENCODE_T0:-}" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$PRE_OPENCODE_T0" -le "$_deadline_now" ] \
         && [ $(( _deadline_now - PRE_OPENCODE_T0 )) -lt "$CI_JOB_HARD_CAP_SECONDS" ]; then
        _job_deadline=$(( PRE_OPENCODE_T0 + CI_JOB_HARD_CAP_SECONDS - RUN_OPENCODE_EXIT_MARGIN ))
        if [ "$_job_deadline" -lt "$RUN_OPENCODE_DEADLINE" ]; then
          RUN_OPENCODE_DEADLINE=$_job_deadline
        fi
      fi
      ;;
  esac
  # R3911: the rolling 12h run budget hands down an absolute deadline computed
  # before restore/select; it can only shorten (never extend) this round's
  # deadline, and hot-switch exec keeps the already-shortened value.
  RUN_BUDGET_DEADLINE="${CI_RUN_BUDGET_DEADLINE:-}"
  case "$RUN_BUDGET_DEADLINE" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$RUN_BUDGET_DEADLINE" -gt 0 ] && [ "$RUN_BUDGET_DEADLINE" -lt "$RUN_OPENCODE_DEADLINE" ]; then
        RUN_OPENCODE_DEADLINE=$RUN_BUDGET_DEADLINE
      fi
      ;;
  esac
fi
export RUN_OPENCODE_DEADLINE
if [ "${RUN_OPENCODE_HOT_ATTEMPT:-0}" = "0" ] && [ -n "${GITHUB_ENV:-}" ]; then
  echo "RUN_OPENCODE_DEADLINE=$RUN_OPENCODE_DEADLINE" >> "$GITHUB_ENV"
fi
say "run deadline: epoch=$RUN_OPENCODE_DEADLINE budget=${BUDGET}s job_cap=${CI_JOB_HARD_CAP_SECONDS}s exit_margin=${RUN_OPENCODE_EXIT_MARGIN}s"
[ -n "${CI_RUN_BUDGET_DEADLINE:-}" ] && say "run budget deadline: epoch=${CI_RUN_BUDGET_DEADLINE} (rolling 12h cap)"
# 给所有 timeout / 热切换闸共用同一个剩余时间口径，避免各处自行 date +%s 漂移。
remaining_seconds() {
  local now rem
  now=$(date +%s)
  rem=$(( ${RUN_OPENCODE_DEADLINE:-0} - now ))
  [ "$rem" -lt 0 ] && rem=0
  printf '%s' "$rem"
}
# ── R2884/R2894: opt-in hot egress switch ────────────────────────────────
# Hot mode replaces "end this CI round -> relay -> select a new egress" with
# "rotate the local proxy's upstream -> restart only the OpenCode process in
# this same CI job". The proxy address, restored workspace and session DB stay
# alive, so the switch costs seconds instead of the 2-3 minute CI relay.
#
# R2894: the operator can toggle it from the Telegram menu. The bridge writes
# $HOME/.config/opencode/egress-hot-switch.json (snapshotted with HOME across
# runs). Precedence: menu preference (when the file exists) > repo variable
# EGRESS_HOT_SWITCH=1 as the initial default > off. This supervisor re-reads
# the preference at every decision, so a toggle applies to the next 429 or
# manual /proxy next in the same run. EGRESS_HOT_SWITCH_RAW preserves the repo
# variable across `exec` restarts so a menu "off" is not undone by re-exec.
# Ownership: only this supervisor rotates. egress-watch.sh writes the stop
# marker (and, R3801, the provider-transport hot-switch.request after a doubled
# wall); the bridge writes the manual request.
HOT_SWITCH_ENV_RAW="${EGRESS_HOT_SWITCH_RAW:-${EGRESS_HOT_SWITCH:-}}"
export EGRESS_HOT_SWITCH_RAW="$HOT_SWITCH_ENV_RAW"
HOT_SWITCH_ENV_ON=0
case "$HOT_SWITCH_ENV_RAW" in
  1|true|TRUE|yes|YES|on|ON) HOT_SWITCH_ENV_ON=1 ;;
esac
HOT_SWITCH_PREF="$HOME/.config/opencode/egress-hot-switch.json"
# A present preference file is authoritative even when it says "off": the menu
# must be able to override EGRESS_HOT_SWITCH=1. Missing/corrupt = no preference.
hot_switch_pref_mode() {
  [ -s "$HOT_SWITCH_PREF" ] || { echo "none"; return 0; }
  # R3013（D8）：旧实现用 grep 在整文件任意位置找 "mode":"on|off"，
  # 重复键（手工编辑/损坏）时会取到第一个，而桥用 JSON.parse 取最后一个：
  # {"mode":"on","mode":"off"} 让 supervisor 认为开、菜单认为关，出口决策分叉。
  # 改为 jq 按 JSON 解析（重复键同样最后值胜出）；解析失败或 mode 非 on/off
  # 一律 none（fail closed），jq 缺失时也 none。
  local mode=""
  if command -v jq >/dev/null 2>&1; then
    # R3026（D8）：head -n 1 会把 "on\nfoo" 截成 on，而桥 trim 后反认 none；
    # 桥现只认严格 on/off，这里也必须整串判定，不能截断多行值。
    mode=$(jq -r '.mode // empty' "$HOT_SWITCH_PREF" 2>/dev/null)
  fi
  case "$mode" in
    on|off) echo "$mode" ;;
    *) echo "none" ;;
  esac
}
# Clean recovery is a one-shot boundary; it must not be extended with in-run
# restarts. R2940: an explicit budget is no longer a hard-off — it shrinks the
# absolute deadline above, and hot switching stays available while REMAIN is
# larger than the rotation gate (the budget cannot be reset by exec).
HOT_SWITCH_HARD_OFF=0
if [ "${CI_RECOVERY:-0}" = "1" ]; then HOT_SWITCH_HARD_OFF=1; fi
hot_switch_enabled() {
  [ "$HOT_SWITCH_HARD_OFF" = "1" ] && return 1
  case "$(hot_switch_pref_mode)" in
    on) return 0 ;;
    off) return 1 ;;
  esac
  [ "$HOT_SWITCH_ENV_ON" = "1" ]
}
hot_switch_source() {
  if [ "$HOT_SWITCH_HARD_OFF" = "1" ]; then echo "hard-off"; return 0; fi
  case "$(hot_switch_pref_mode)" in
    on|off) echo "menu"; return 0 ;;
  esac
  [ "$HOT_SWITCH_ENV_ON" = "1" ] && { echo "repo-var"; return 0; }
  echo "default"
}
HOT_SWITCH_MODE=0
if hot_switch_enabled; then HOT_SWITCH_MODE=1; fi
export EGRESS_HOT_SWITCH="$HOT_SWITCH_MODE"
HOT_SWITCH_MAX="${EGRESS_HOT_SWITCH_MAX:-3}"
case "$HOT_SWITCH_MAX" in ''|*[!0-9]*) HOT_SWITCH_MAX=3 ;; esac
HOT_SWITCH_TIMEOUT="${EGRESS_HOT_SWITCH_TIMEOUT:-180}"
case "$HOT_SWITCH_TIMEOUT" in ''|*[!0-9]*) HOT_SWITCH_TIMEOUT=180 ;; esac
# R2940：轮换本身 + 新 attempt 启动都要留在绝对截止时间内。闸值至少比轮换超时多 60s。
HOT_SWITCH_GATE_MARGIN="${RUN_OPENCODE_HOT_SWITCH_MARGIN:-240}"
case "$HOT_SWITCH_GATE_MARGIN" in ''|*[!0-9]*) HOT_SWITCH_GATE_MARGIN=240 ;; esac
if [ "$HOT_SWITCH_GATE_MARGIN" -lt "$((HOT_SWITCH_TIMEOUT + 60))" ]; then
  HOT_SWITCH_GATE_MARGIN=$((HOT_SWITCH_TIMEOUT + 60))
fi
export HOT_SWITCH_GATE_MARGIN
HOT_COUNT_FILE="$EGRESS_DIR/hot-switch.count"
HOT_COUNT=$(cat "$HOT_COUNT_FILE" 2>/dev/null || echo 0)
case "$HOT_COUNT" in ''|*[!0-9]*) HOT_COUNT=0 ;; esac
HOT_ATTEMPT="${RUN_OPENCODE_HOT_ATTEMPT:-0}"
case "$HOT_ATTEMPT" in ''|*[!0-9]*) HOT_ATTEMPT=0 ;; esac
if [ "$HOT_SWITCH_MODE" = "1" ]; then
  echo "hot egress switch: enabled (source=$(hot_switch_source), attempt=$HOT_ATTEMPT/$HOT_SWITCH_MAX, timeout=${HOT_SWITCH_TIMEOUT}s)"
else
  echo "hot egress switch: disabled (source=$(hot_switch_source), EGRESS_HOT_SWITCH_RAW=${HOT_SWITCH_ENV_RAW:-0}, remain=$(remaining_seconds)s, deadline=$RUN_OPENCODE_DEADLINE, recovery=${CI_RECOVERY:-0})"
fi
SID=""
# R2955（D8）：unbound 标记必须在文件缺失时也保持空值；下面的恢复探测与
# ARGS 决策链都要先看它，不能只靠 SID="" 间接推断。
UNBOUND=""
# Option C receives the exact session this run opens, so it never
# guesses a different front/pinned target from restored state.
RESUME_SID=""
if [ -f "$HOME/.config/opencode/tg-chats.json" ]; then
  # R2939: unbound Bot 不指定会话——历史 front 不能变成宿主 --session，
  # 也不能被 Option C 当作 resume-once 目标（桥侧同样有 sessionMode 闸门）。
  UNBOUND=$(jq -r '.sessionMode // empty' "$HOME/.config/opencode/tg-chats.json" 2>/dev/null || true)
  if [ "$UNBOUND" = "unbound" ]; then
    SID=""
    say "bot sessionMode=unbound: no --session derived from front"
  else
    SID=$(jq -r '.front // empty' "$HOME/.config/opencode/tg-chats.json" 2>/dev/null || true)
  fi
fi
# R2513: session presence probe. Uses the sqlite3 CLI (present on
# ubuntu-latest) instead of an inline Python heredoc — a heredoc whose
# contents are column-0 inside `run: |` breaks YAML parsing.
SID_PRESENT="n/a"
DB="$HOME/.local/share/opencode/opencode.db"
if [ -n "$SID" ] && [ -f "$DB" ] && command -v sqlite3 >/dev/null 2>&1; then
  TABLES=$(sqlite3 "$DB" ".tables" 2>/dev/null || echo "")
  if echo " $TABLES " | grep -qw session_v2; then
    HIT=$(sqlite3 "$DB" "SELECT 1 FROM session_v2 WHERE id = '$SID' LIMIT 1" 2>/dev/null || true)
    [ "$HIT" = "1" ] && SID_PRESENT="yes" || SID_PRESENT="no"
  elif echo " $TABLES " | grep -qw session; then
    HIT=$(sqlite3 "$DB" "SELECT 1 FROM session WHERE id = '$SID' LIMIT 1" 2>/dev/null || true)
    [ "$HIT" = "1" ] && SID_PRESENT="yes" || SID_PRESENT="no"
  else
    SID_PRESENT="no-table"
  fi
fi
echo "bound session probe: present=$SID_PRESENT"
RECOVER_LINE=""
# R2955：unbound Bot 不得从 DB 的历史消息里挑「最丰富会话」再绑回去。
if [ "$UNBOUND" != "unbound" ] \
   && { [ "$SID_PRESENT" = "no" ] || [ "$SID_PRESENT" = "no-table" ] || [ -z "$SID" ]; } \
   && [ -f "$DB" ] && command -v sqlite3 >/dev/null 2>&1; then
  TABLES=$(sqlite3 "$DB" ".tables" 2>/dev/null || echo "")
  for tbl in session_message message_v2 message; do
    if echo " $TABLES " | grep -qw "$tbl"; then
      RECOVER_LINE=$(sqlite3 "$DB" "SELECT session_id || ' ' || COUNT(*) FROM $tbl GROUP BY session_id ORDER BY COUNT(*) DESC LIMIT 1" 2>/dev/null || true)
      [ -n "$RECOVER_LINE" ] && break
    fi
  done
fi
RECOVER="${RECOVER_LINE%% *}"
RECOVER_MSGS="${RECOVER_LINE##* }"
[ -z "$RECOVER_MSGS" ] && RECOVER_MSGS="0"
echo "recovery probe: recover=$([ -n "$RECOVER" ] && echo yes || echo no) msgs=$RECOVER_MSGS"
if [ "$UNBOUND" = "unbound" ]; then
  # R2955（D8）：「不指定会话」是硬语义。必须在 RECOVER/--continue 之前短路，
  # 否则 R2939 只清了 SID，宿主仍会打开历史会话并 arm Option C resume-once。
  ARGS=(--standalone)
  RESUME_SID=""
  echo "bot sessionMode=unbound: launching bare standalone (no recovered session, no resume-once)"
elif [ "${CI_RECOVERY:-0}" = "1" ]; then
  # R2755: a clean recovery intentionally starts with NO bound session (the
  # preparation cleared every front and deleted the DB). `--continue` would
  # create/resume a stray session before the bridge consumes the recovery
  # request, so boot bare and let processCiRecovery create + switch the single
  # repair session.
  ARGS=(--standalone)
  RESUME_SID=""
  echo "clean recovery: launching without a bound session; the bridge creates the repair session"
elif [ -n "$SID" ] && [ "$SID_PRESENT" = "yes" ]; then
  ARGS=(--standalone --session "$SID")
  RESUME_SID="$SID"
  echo "resuming bound session present_in_db=$SID_PRESENT"
elif [ -n "$SID" ] && [ "$SID_PRESENT" != "no" ] && [ "$SID_PRESENT" != "no-table" ]; then
  ARGS=(--standalone --session "$SID")
  RESUME_SID="$SID"
  echo "resuming pinned session (db unreadable, present_in_db=$SID_PRESENT)"
elif [ -n "$RECOVER" ]; then
  ARGS=(--standalone --session "$RECOVER")
  RESUME_SID="$RECOVER"
  echo "recovery: bound absent (present_in_db=$SID_PRESENT); pinned the richest restored session (msgs=$RECOVER_MSGS)"
else
  ARGS=(--standalone --continue)
  RESUME_SID=""
  if [ -n "$SID" ]; then
    echo "bound session absent (present_in_db=$SID_PRESENT); no richer session to recover; falling back to --continue"
  else
    echo "no bound session found; continuing the last session"
  fi
fi
# Option C (resume-once-v2 plugin): arm one post-restart continuation
# per interrupted session. R2624 (operator: "ses_<redacted>怎么没有跨ci接力"):
# the old block armed only RESUME_SID (the single session this run
# opens), so another bot's interrupted turn was never even evaluated.
# Arm every registered bot's persisted front/pinned target; the plugin
# still applies its per-session gates (halted / loop-off / active loop /
# quota tail) independently, so this widens coverage without forcing a
# resume. Default on.
RESUME_ONCE_ENABLED=1
if printf '%s' "${CI_RESUME_ONCE:-1}" | grep -qiE '^(0|false|no|off)$'; then
  RESUME_ONCE_ENABLED=0
fi
resume_front_of() {
  local st="$1" sid="" mode=""
  # R2939: unbound Bot 的 front/pinned 只是历史记录，不进入 RESUME_ONCE_SIDS。
  mode=$(jq -r '.sessionMode // empty' "$st" 2>/dev/null || true)
  [ "$mode" = "unbound" ] && return 0
  sid=$(jq -r '.front // empty' "$st" 2>/dev/null || true)
  case "$sid" in ses_*) printf '%s' "$sid"; return 0 ;; esac
  sid=$(jq -r '.pinned // empty' "$st" 2>/dev/null || true)
  case "$sid" in ses_*) printf '%s' "$sid" ;; esac
}
# R2649/R2665: a session with an **actionable** 429 rollover request must NOT
# also receive an Option C resume prompt. The bridge is about to create a fresh
# session and continue the task there; resuming the old one first would spend a
# turn (and a free-quota message) right before the switch.
# A request that is merely waiting (loop stopped / session halted / Bot offline)
# is not actionable: the bridge keeps it, so suppressing Option C would deadlock
# both mechanisms. rollover-pending.sh implements the same gate as the bridge.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/rollover-pending.sh"
RESUME_ONCE_LIST=""
if [ "$RESUME_ONCE_ENABLED" = "1" ] && [ -n "$RESUME_SID" ] && ! rollover_pending_for "$RESUME_SID"; then
  # R2805 (operator: "stopping is only the loop; tail recovery is to finish the
  # output"): a stopped Bot still needs its interrupted turn finished, so the
  # explicit --session is armed unless the session is ⏹ halted. The bot loop
  # below also arms stopped fronts (dedup preserves this first position).
  if sid_owner_halted "$RESUME_SID"; then
    say "option C resume-once skipped for $RESUME_SID (halted)"
  else
    RESUME_ONCE_LIST="$RESUME_SID"
  fi
fi
RESUME_ONCE_SIDS=""
if [ "$RESUME_ONCE_ENABLED" = "1" ]; then
  # Keep the bot registry's order (first entry = tg-chats.json, the
  # rest = tg-chats-<id>.json), matching auto-continue's discovery.
  _bots_json="$HOME/.config/opencode/tg-bots.json"
  if [ -f "$_bots_json" ] && command -v jq >/dev/null 2>&1; then
    _first_bot=1
    while IFS= read -r _botid; do
      [ -n "$_botid" ] || continue
      # R2665: an offline Bot (token rejected / duplicate of another Bot) has
      # no process to answer a resume prompt. Arming it only spends quota.
      if bot_is_offline "$_botid"; then
        say "option C resume-once skipped for $_botid (offline: invalid/duplicate token)"
        continue
      fi
      # Same convention as auto-continue.resolveExtraTargetPaths:
      # the first registry entry owns tg-chats.json, the rest own
      # tg-chats-<id>.json.
      if [ "$_first_bot" = "1" ]; then
        _state="$HOME/.config/opencode/tg-chats.json"
        _first_bot=0
      else
        _state="$HOME/.config/opencode/tg-chats-${_botid}.json"
      fi
      [ -f "$_state" ] || continue
      _sid=$(resume_front_of "$_state")
      # R2805: `/loop stop` only stops the auto-loop. Tail recovery exists to
      # finish an interrupted output, so a stopped Bot is still armed; the
      # plugin decides from the actual tail (clean turns stay skipped).
      # ⏹ halted remains the hard gate — skip arming entirely.
      if [ -n "$_sid" ] && bot_sid_halted "$_botid" "$_state" "$_sid"; then
        say "option C resume-once skipped for $_sid (halted)"
        continue
      fi
      if [ -n "$_sid" ] && bot_sid_stopped "$_botid" "$_state" "$_sid"; then
        say "option C resume-once armed for $_sid (tail recovery; loop stopped)"
      fi
      if [ -n "$_sid" ] && ! rollover_pending_for "$_sid"; then
        RESUME_ONCE_LIST="${RESUME_ONCE_LIST:+$RESUME_ONCE_LIST,}$_sid"
      elif [ -n "$_sid" ]; then
        say "option C resume-once skipped for $_sid (actionable 429 rollover)"
      fi
    done < <(jq -r '.bots[]?.id // empty' "$_bots_json" 2>/dev/null || true)
  else
    # Registry missing/unreadable: fall back to every persisted bot
    # state file. Globbing tg-chats*.json also covers the primary.
    for _state in "$HOME"/.config/opencode/tg-chats.json "$HOME"/.config/opencode/tg-chats-*.json; do
      [ -f "$_state" ] || continue
      _bid=$(basename "$_state" .json)
      if [ "$_bid" = "tg-chats" ]; then _bid=primary; else _bid=${_bid#tg-chats-}; fi
      bot_is_offline "$_bid" && continue
      _sid=$(resume_front_of "$_state")
      if [ -n "$_sid" ] && bot_sid_halted "$_bid" "$_state" "$_sid"; then
        say "option C resume-once skipped for $_sid (halted)"
        continue
      fi
      if [ -n "$_sid" ] && bot_sid_stopped "$_bid" "$_state" "$_sid"; then
        say "option C resume-once armed for $_sid (tail recovery; loop stopped)"
      fi
      if [ -n "$_sid" ] && ! rollover_pending_for "$_sid"; then
        RESUME_ONCE_LIST="${RESUME_ONCE_LIST:+$RESUME_ONCE_LIST,}$_sid"
      fi
    done
  fi
  # Deduplicate (bots may share a front), preserving first-seen order.
  RESUME_ONCE_SIDS=$(printf '%s\n' "$RESUME_ONCE_LIST" | tr ',' '\n' | awk 'NF && !seen[$0]++' | paste -sd, -)
fi
# R2649/R2665: make the pending rollover visible in the boot log. Only
# actionable requests are consumed this run; waiting ones are kept by the bridge
# for a later /loop start and must not suppress quota-tail recovery.
if [ -d "$HOME/.config/opencode/rollover-requests" ]; then
  _ro_n=$(find "$HOME/.config/opencode/rollover-requests" -maxdepth 1 -name 'ses_*.json' 2>/dev/null | wc -l)
  _ro_a=0
  while IFS= read -r _rf; do
    rollover_request_actionable "$_rf" && _ro_a=$((_ro_a + 1))
  done < <(find "$HOME/.config/opencode/rollover-requests" -maxdepth 1 -name 'ses_*.json' 2>/dev/null)
  [ "${_ro_n:-0}" -gt 0 ] && echo "429 rollover requests pending: $_ro_n ($_ro_a actionable; waiting/orphan requests do not block quota-tail recovery)"
fi
if [ "$RESUME_ONCE_ENABLED" = "1" ] && [ -n "$RESUME_ONCE_SIDS" ]; then
  export RESUME_ONCE_SIDS
  say "option C resume-once armed: $RESUME_ONCE_SIDS"
else
  export RESUME_ONCE_SIDS=""
  if [ "$RESUME_ONCE_ENABLED" = "1" ]; then
    echo "option C resume-once skipped: no explicit session (--continue path)"
  else
    echo "option C resume-once disabled by CI_RESUME_ONCE=${CI_RESUME_ONCE:-}"
  fi
fi
# R2622 (operator: "200-429测试有没有进一步优化"): zero-message gateway
# preflight. The local proxy is already pointed at the selected
# upstream. Send a deliberately malformed JSON body to the exact
# completion endpoint: the gateway rejects it with 400 before any
# model call, so this spends NO free message. It proves the selected
# path reaches the real inference gateway. R2625 live finding: the
# gateway validates the body BEFORE quota, so this probe returned 400
# at 05:54:44 while the real turn 429'd at 05:55:08 (24s later). The
# 429 branch below is a safety net, not a quota oracle. The first real
# turn remains the authoritative quota test; a round-end R2625
# zengate probe answers whether the quota is path-specific.
if [ ! -f "$EGRESS_DIR/stop" ] && [ "${EGRESS_GATEWAY_PREFLIGHT:-1}" != "0" ]; then
  GWMETA="$EGRESS_DIR/gateway-preflight.meta"
  GWERR="$EGRESS_DIR/gateway-preflight.err"
  rm -f "$GWMETA" "$GWERR"
  GWOUT=$(EGRESS_GATEWAY_META="$GWMETA" \
    bash "$GITHUB_WORKSPACE/.github/scripts/egress-preflight-gateway.sh" 8 2>"$GWERR" || true)
  GWCODE=${GWOUT%%$'\t'*}
  GWWHY=${GWOUT##*$'\t'}
  [ -n "$GWCODE" ] || GWCODE=000
  [ -n "$GWWHY" ] || GWWHY=transport
  GWRA=$(sed -n 's/^retry_after=//p' "$GWMETA" 2>/dev/null | head -1)
  echo "gateway preflight (0 messages): code=$GWCODE reason=$GWWHY${GWRA:+ retry_after=${GWRA}s}"
  if [ "$GWWHY" = "quota" ]; then
    GWUP=$(cat "$EGRESS_DIR/upstream" 2>/dev/null || echo '?')
    printf '%s\n' "quota 429 on the selected egress during zero-message gateway preflight (upstream=$GWUP, retry_after=${GWRA:-?}s); ending this round before OpenCode spends a real message" > "$EGRESS_DIR/stop"
    # Keep the candidate out of the next selection for the provider's
    # reset window. This mirrors egress-watch.sh blacklist_selected;
    # direct keys are runner-IP scoped, relay/http keys are the
    # upstream entry.
    if [ -s "$HOME/.config/opencode/exit-proxy.json" ]; then
      # egress-lib.sh sets -u; keep that from leaking into the rest
      # of this step (which relies on set +e and optional vars).
      (
        set -uo pipefail
        # shellcheck source=egress-lib.sh
        . "$GITHUB_WORKSPACE/.github/scripts/egress-lib.sh"
        egress_bl_init
        _kind=$(jq -r '.kind // ""' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null || true)
        _dip=$(jq -r '.direct_ip // ""' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null || true)
        _eg=$(jq -r '.egress_ip // ""' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null || true)
        case "$_kind" in
          direct) _key="direct:${_dip:-unknown}" ;;
          relay|http) _key="$GWUP" ;;
          *) _key="" ;;
        esac
        if [ -n "$_key" ]; then
          _ttl=21600
          if [ -n "$GWRA" ] && [ "$GWRA" -gt "$_ttl" ] 2>/dev/null; then _ttl="$GWRA"; fi
          egress_bl_add "$_key" "$_eg" "quota-after-gateway-preflight" "$_ttl" || true
          echo "gateway preflight blacklisted $_key for ${_ttl}s (retry_after=${GWRA:-?}s)"
        fi
      )
    fi
  elif [ "$GWWHY" != "ok" ]; then
    echo "::warning::zero-message gateway preflight code=$GWCODE reason=$GWWHY; continuing to the real turn (the watcher handles transport/quota)"
  fi
fi
if [ -f "$EGRESS_DIR/stop" ]; then
  # R2567: the watcher can reject the selected path before OpenCode is
  # even started (provider traffic bypassed the relay / relay rotated).
  # pkill cannot catch a not-yet-started process, so honor the marker
  # here and never start an unmonitored round.
  echo "::error::egress watcher rejected the selected path before the round started: $(tr '\n' ' ' < "$EGRESS_DIR/stop" 2>/dev/null | cut -c1-300)"
  RC=0
else
  # R2824（运营者：「每一次更新都热重载」）：仓库里的 plugins/v2lib/scripts 一变更，
  # 就同步到运行态并给运行态入口追加 reload trigger；不再等下一次 CI run。
  # 独立 daemon 而不是插件：即使某次坏代码让插件装载失败，watcher 仍活着，
  # 下一次修正会再次同步并自愈。只监听仓库，hotreload.sh 写运行态，不会回环。
  if [ "${HOT_RELOAD_WATCH:-1}" != "0" ] && command -v node >/dev/null 2>&1; then
    _hr_repo="${SESSIONS_DIR:-/home/runner/work/sessions}/opencode/config"
    if [ -n "${HOT_RELOAD_PID:-}" ] && kill -0 "$HOT_RELOAD_PID" 2>/dev/null; then
      # R2884: keep the repo->live watcher alive across a hot restart.
      echo "hot reload watcher adopted: pid=$HOT_RELOAD_PID repo=$_hr_repo"
    elif [ -f "$_hr_repo/scripts/hot-reload-watch.mjs" ]; then
      HOT_RELOAD_LOG="$RUNNER_TEMP/hot-reload-watch.log" \
      HOT_RELOAD_ECHO=0 \
      HOT_RELOAD_SYNC_ON_START="${HOT_RELOAD_SYNC_ON_START:-0}" \
        node "$_hr_repo/scripts/hot-reload-watch.mjs" \
        >> "$RUNNER_TEMP/hot-reload-watch.stderr" 2>&1 &
      HOT_RELOAD_PID=$!
      echo "hot reload watcher started: pid=$HOT_RELOAD_PID repo=$_hr_repo log=$RUNNER_TEMP/hot-reload-watch.log"
    else
      echo "hot reload watcher skipped: missing $_hr_repo/scripts/hot-reload-watch.mjs"
    fi
  else
    echo "hot reload watcher disabled (HOT_RELOAD_WATCH=${HOT_RELOAD_WATCH:-1}, node=$(command -v node >/dev/null 2>&1 && echo yes || echo no))"
  fi
  # R2938/R3792：运营者明确要求把出站文件能力开给模型。插件侧默认关闭，
  # 这里只给宿主启动时的 env 默认值；运行期是否暴露由菜单「环境 › 运行」
  # （/filetool）写入的 $HOME/.config/opencode/tg-file-tool.json 决定，文件
  # 优先于本默认值，所以 CI 里点「关」也生效。回退：显式设
  # TG_FILE_TOOL_ENABLED=0（部署级硬闸，菜单不能覆盖）。
  export TG_FILE_TOOL_ENABLED="${TG_FILE_TOOL_ENABLED:-1}"
  # R3520（运营者：「以后宿主总是开 debug」）：debug 是默认级别，不再只在人工
  # 复现时临时打开。宿主自己的日志文件在 50MB 处就地裁剪（logging.ts），
  # --print-logs 只进 RUN_LOG，公开 CI 日志只打印过滤后的诊断行。
  # 回退：显式设 OPENCODE_LOG_LEVEL=info。
  OPENCODE_LOG_LEVEL="${OPENCODE_LOG_LEVEL:-debug}"
  export OPENCODE_LOG_LEVEL
  say "log level: $OPENCODE_LOG_LEVEL (override with OPENCODE_LOG_LEVEL)"
  start_step_gap_probe
  export EGRESS_HOT_RELOAD_PID="${HOT_RELOAD_PID:-}"
  # R2940：无论是否显式 BUDGET，都只跑绝对截止时间内剩下的秒数。热切换 exec
  # 后不会重置；剩余时间用尽时按预算到期的正常轮次收尾，不硬杀 job。
  RUN_REMAIN=$(remaining_seconds)
  # R3567: how long the host actually ran. `timeout` reports 124 both for its
  # own deadline and for a child that died from the signal it manages, so the
  # exit code alone cannot tell "deadline" from "killed early".
  OPENCODE_ELAPSED=0
  if [ "$RUN_REMAIN" -le 0 ]; then
    say "absolute run deadline already reached before opencode start; ending this round normally"
    RC=124
  else
    say "opencode attempt: remaining=${RUN_REMAIN}s (deadline=$RUN_OPENCODE_DEADLINE)"
    # R3567: run the host in the background only to record its pid. Watchers
    # used to stop it with `pkill -f 'opencode --standalone'`, which matches any
    # such host on the machine (2026-12-09: a sibling test killed the live round
    # that way). The wrapper pid races the child for a moment; record both, and
    # the watcher reaps by pid with the pattern as a last-resort fallback.
    # R3848: a blocked JS event loop cannot handle JS timers, but Node's signal
    # handler can still write a diagnostic report. The supervisor sends SIGUSR2
    # before it kills a frozen host, so the next incident leaves a JS stack.
    NODE_REPORT_DIR="$EGRESS_DIR/node-report"
    mkdir -p "$NODE_REPORT_DIR"
    HOST_NODE_OPTIONS="${NODE_OPTIONS:-} --report-on-signal --report-signal=SIGUSR2 --report-directory=$NODE_REPORT_DIR --report-compact --report-filename=host-report"
    TERM=xterm-256color NODE_OPTIONS="$HOST_NODE_OPTIONS" \
      timeout --signal=TERM --kill-after=30s "$RUN_REMAIN" \
      opencode "${ARGS[@]}" "$WORK_DIR" --print-logs --log-level "$OPENCODE_LOG_LEVEL" </dev/null >>"$RUN_LOG" 2>&1 &
    HOST_WRAPPER_PID=$!
    HOST_PID=""
    for _ in $(seq 1 10); do
      HOST_PID=$(pgrep -P "$HOST_WRAPPER_PID" 2>/dev/null | head -1 || true)
      [ -n "$HOST_PID" ] && break
      sleep 0.2
    done
    printf '%s %s\n' "$HOST_WRAPPER_PID" "${HOST_PID:-}" > "$EGRESS_DIR/host.pid"
    # R3571: also record each pid's kernel start time so a recycled pid is never
    # signalled. Sourced in a subshell because egress-lib.sh sets `-u` and this
    # step intentionally runs under set +e with optional variables.
    host_start_time() {
      ( . "$SCRIPT_DIR/egress-lib.sh" >/dev/null 2>&1; egress_pid_start_time "$1" )
    }
    # 0 is the "none" placeholder: `read` collapses blank fields, so an empty
    # child would shift the start times into the wrong columns.
    host_st=$(host_start_time "$HOST_WRAPPER_PID")
    child_st=0
    [ -n "${HOST_PID:-}" ] && child_st=$(host_start_time "$HOST_PID")
    printf '%s %s %s %s\n' "$HOST_WRAPPER_PID" "${HOST_PID:-0}" \
      "${host_st:-0}" "${child_st:-0}" > "$EGRESS_DIR/host.pid"
    OPENCODE_STARTED_AT=$(date +%s)
    # R3570: supervise the watcher for the whole host lifetime, not just startup.
    # R3787: pass the stuck marker so a KILL-proof host ends the step instead of
    # parking the runner until the job cap.
    # R3848（运营者：「ci不能正常取消」再复盘）：不能在命令替换里前台等待
    # supervise_host。bash 在等前台命令替换期间不执行 INT/TERM trap；上一轮
    # host 事件循环冻结后 supervise_host 永不返回，cancel_round 也永不运行，
    # runner 又只能等服务器端 5 分钟强杀。改成后台任务 + wait：wait 是内建，
    # 信号到达会中断它并立刻执行 trap。
    # >>> cancel-safe supervise (test: cancel-supervise.test.sh) >>>
    SUPERVISE_OUT="$EGRESS_DIR/supervise.out"
    : > "$SUPERVISE_OUT"
    supervise_host "$HOST_WRAPPER_PID" "${WATCH_PID:-}" \
      "$EGRESS_DIR/stop" "$EGRESS_DIR/stop-stuck" \
      "${NO_OUTPUT_STOP_SECONDS:-900}" \
      "$PLUGIN_LOG $EGRESS_DIR/proxy.log $RUN_LOG" \
      >"$SUPERVISE_OUT" &
    SUPERVISE_PID=$!
    wait "$SUPERVISE_PID"
    HOST_SUPERVISE=$(cat "$SUPERVISE_OUT" 2>/dev/null || true)
    SUPERVISE_PID=""
    # <<< cancel-safe supervise (test: cancel-supervise.test.sh) <<<
    HOST_WAITED=1
    if [ "$HOST_SUPERVISE" = "stalled" ]; then
      echo "::error::no host output for ${NO_OUTPUT_STOP_SECONDS:-900}s (plugin/proxy/host logs all stale); ending the round instead of waiting for the job cap"
      tail -20 "$EGRESS_DIR/watch.log" 2>/dev/null | redact || true
      notify_host_stalled "${HOST_PID:-?}" "${NO_OUTPUT_STOP_SECONDS:-900}"
      # R3848: ask Node for a diagnostic report before killing. --report-on-signal
      # runs in the signal handler, so it still has a chance to write a stack even
      # when the JS event loop is blocked (the freeze this fallback exists for).
      if [ -n "${HOST_PID:-}" ]; then
        kill -USR2 "$HOST_PID" 2>/dev/null || true
        sleep 3
      fi
      kill -TERM "$HOST_WRAPPER_PID" 2>/dev/null || true
      [ -n "${HOST_PID:-}" ] && kill -TERM "$HOST_PID" 2>/dev/null || true
      sleep 2
      kill -KILL "$HOST_WRAPPER_PID" 2>/dev/null || true
      [ -n "${HOST_PID:-}" ] && kill -KILL "$HOST_PID" 2>/dev/null || true
      HOST_WAITED=0
    elif [ "$HOST_SUPERVISE" = "lost" ]; then
      echo "::error::egress watcher died mid-round (pid=${WATCH_PID:-?}) without a stop marker; stopping OpenCode rather than running unmonitored"
      tail -20 "$EGRESS_DIR/watch.log" 2>/dev/null | redact || true
      notify_monitor_loss "${WATCH_PID:-}"
      if [ -n "${HOST_PID:-}" ]; then kill -TERM "$HOST_PID" 2>/dev/null || true; fi
      kill -TERM "$HOST_WRAPPER_PID" 2>/dev/null || true
      sleep 2
      if [ -n "${HOST_PID:-}" ]; then kill -KILL "$HOST_PID" 2>/dev/null || true; fi
      kill -KILL "$HOST_WRAPPER_PID" 2>/dev/null || true
    elif [ "$HOST_SUPERVISE" = "stuck" ]; then
      echo "::error::OpenCode host survived SIGKILL (uninterruptible IO / D state); failing this step now instead of waiting for the job cap"
      tail -20 "$EGRESS_DIR/watch.log" 2>/dev/null | redact || true
      notify_stuck_host "${HOST_PID:-?}" "$EGRESS_DIR/stop-stuck"
      # The wrapper (timeout) is killable even when its child is not; the child
      # cannot be reaped, so `wait` would block forever. Release the wrapper and
      # end the step in the failure class (no relay: do not start another round
      # on a host that just froze).
      kill -KILL "$HOST_WRAPPER_PID" 2>/dev/null || true
      HOST_WAITED=0
    fi
    if [ "$HOST_WAITED" = 1 ]; then
      wait "$HOST_WRAPPER_PID"
      RC=$?
    else
      RC=1
    fi
    # Lost monitoring and a stuck host are neither a deadline nor an external
    # kill: keep both in the `failure` class (no relay) so the next run is not
    # started as if the round ended healthily.
    [ "$HOST_SUPERVISE" = "lost" ] && RC=1
    [ "$HOST_SUPERVISE" = "stuck" ] && RC=1
    [ "$HOST_SUPERVISE" = "stalled" ] && RC=1
    OPENCODE_ELAPSED=$(( $(date +%s) - OPENCODE_STARTED_AT ))
  fi
fi
# ── R2895/R3470/R3477: hot-switch start/completion cards ─────────────────
# A hot switch rotates the upstream in place, so the round-end card never runs.
# The completion card still carries the same 🌐 egress line the relay path
# shows, followed by the compact completion title. Best-effort: the switch must
# proceed even when Telegram is unavailable or every Bot switch is off
# (tg-notify exits 0 for intentional skips). The old→new upstream is kept
# because the new 🌐 line only shows the selected one.
#
# R3477 (operator: "这个应该是编辑上一个为下一个"): the quota start card is
# edited in place into the completion card instead of sending a second global
# notice. The start send returns the Bot/message id; if the edit is impossible
# (message deleted / Bot switched off) we fall back to a fresh completion card.
# A transient edit failure must NOT send a duplicate.
# >>> hot switch cards (test: hot-switch-cards.test.sh) >>>
hot_switch_why() {
  case "$1" in
    quota) printf '%s' "配额 429" ;;
    manual) printf '%s' "手动换出口" ;;
    provider-cooldown) printf '%s' "冷却看门狗" ;;
    provider-transport) printf '%s' "传输错误" ;;
    provider-auth-403-edge-ip) printf '%s' "出口 403 封锁" ;;
    *) printf '%s' "${1:-热切换}" ;;
  esac
}

# R3491 (operator: "增加耗时显示"): the completion card reports how long the
# start card stayed pending, i.e. trigger -> new egress ready. For a manual
# switch the start card is sent by the bridge when it writes hot-switch.request,
# so its `at` (ms) is the anchor; a quota start card is sent right here and uses
# `now`. Format matches mark-previous-round-gap: <60s, XmYYs, XhYYm.
HS_STARTED_AT=""
hot_switch_elapsed_text() {
  local start="${1:-}" now="${2:-${HS_ELAPSED_NOW:-$(date +%s)}}" elapsed
  case "$start" in ''|*[!0-9]*) return 0 ;; esac
  case "$now" in ''|*[!0-9]*) return 0 ;; esac
  elapsed=$((now - start))
  [ "$elapsed" -ge 0 ] || return 0
  if [ "$elapsed" -lt 60 ]; then
    printf '%ss' "$elapsed"
  elif [ "$elapsed" -lt 3600 ]; then
    printf '%dm%02ds' $((elapsed / 60)) $((elapsed % 60))
  else
    printf '%dh%02dm' $((elapsed / 3600)) $(((elapsed % 3600) / 60))
  fi
}

hot_switch_elapsed_suffix() {
  local text
  text=$(hot_switch_elapsed_text "$HS_STARTED_AT")
  [ -n "$text" ] && printf ' · 耗时 %s' "$text"
  return 0
}

# The bridge writes `{"at": Date.now(), "reason": "..."}` when it requests a
# switch; `at` anchors the elapsed time for manual cards sent by the bridge.
hot_switch_request_at() {
  local request="$1" at
  [ -f "$request" ] || return 0
  at=$(jq -r '.at // empty' "$request" 2>/dev/null | tr -cd '0-9')
  if [ -n "$at" ]; then
    at=$((at / 1000))
    case "$at" in ''|*[!0-9]*) ;; *) printf '%s' "$at"; return 0 ;; esac
  fi
  at=$(stat -c %Y "$request" 2>/dev/null | tr -cd '0-9')
  [ -n "$at" ] && printf '%s' "$at"
  return 0
}

hot_switch_card_bin() {
  local bin
  bin="$SCRIPT_DIR/tg-notify.sh"
  [ -f "$bin" ] || bin="$GITHUB_WORKSPACE/.github/scripts/tg-notify.sh"
  [ -f "$bin" ] || return 1
  printf '%s' "$bin"
}

HS_LAST_OUT=""
hot_switch_card_send() {
  local text="$1" bin out rc
  bin=$(hot_switch_card_bin) || {
    say "hot switch: tg-notify.sh not found; card skipped"
    HS_LAST_OUT=""
    return 0
  }
  out=$(printf '%s' "$text" | TG_NOTIFY_CLASS=egress bash "$bin" egress 2>&1)
  rc=$?
  printf '%s\n' "$out" | sed 's/^/  /'
  HS_LAST_OUT="$out"
  return "$rc"
}

hot_switch_card_edit() {
  local text="$1" bot="$2" msg="$3" bin out rc
  bin=$(hot_switch_card_bin) || {
    say "hot switch: tg-notify.sh not found; start card not edited"
    return 1
  }
  out=$(printf '%s' "$text" \
    | TG_NOTIFY_MODE=edit TG_NOTIFY_EDIT_BOT="$bot" TG_NOTIFY_EDIT_MSG="$msg" \
      TG_NOTIFY_CLASS=egress bash "$bin" egress 2>&1)
  rc=$?
  printf '%s\n' "$out" | sed 's/^/  /'
  return "$rc"
}

HS_START_BOT=""
HS_START_MSG=""

# R3470: the operator asked to replace the old ♻️ summary card with one compact
# line. A manual switch is announced by the bridge the moment /proxy next is
# accepted; a quota switch is announced here, immediately before rotation.
notify_hot_switch_start() {
  local old_up="$1" reason="$2"
  HS_START_BOT=""
  HS_START_MSG=""
  # R3491: seed the switch start when the caller has no trigger time (quota
  # path). A manual switch seeds it from the bridge's request timestamp.
  [ -n "$HS_STARTED_AT" ] || HS_STARTED_AT=$(date +%s)
  # Only a successful send yields a durable (Bot, message_id) pair. A failed
  # send prints warnings that must never be mistaken for an edit target.
  if hot_switch_card_send "🔄 热切换开始 · $(hot_switch_why "$reason") · ${old_up:-?}"; then
    HS_START_BOT=$(printf '%s\n' "$HS_LAST_OUT" | sed -nE 's/.*via=([A-Za-z0-9_-]+).*/\1/p' | tail -1)
    HS_START_MSG=$(printf '%s\n' "$HS_LAST_OUT" | sed -nE 's/.*message_id=([0-9]+).*/\1/p' | tail -1)
    [ -n "$HS_START_BOT" ] && [ -n "$HS_START_MSG" ] \
      && say "hot switch: start card target msg=$HS_START_MSG via=$HS_START_BOT"
  fi
  # Cosmetic only: a failed or unavailable card must not fail the round.
  return 0
}

notify_hot_switch_egress() {
  local old_up="$1" new_up="$2" reason="$3" rc
  local kind eip direct line text elapsed
  kind=$(jq -r '.kind // "direct"' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null)
  eip=$(jq -r '.egress_ip // "?"' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null)
  direct=$(jq -r '.direct_ip // "?"' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null)
  # R3474（运营者：「注意顺序」）：完成卡在前、出口卡在后；出口卡去掉 `relay (…)`
  # 前缀——新旧出口已经在完成卡里，重复一遍反而让第一行更长。
  line="🌐 出口 ${eip}"
  [ "$kind" != "direct" ] && line="$line · 直连 ${direct}"
  # R3491：把触发到新出口就绪的耗时追加在完成标题末尾。
  elapsed=$(hot_switch_elapsed_suffix)
  text=$(printf '%s\n%s' \
    "🔄 热切换完成 · $(hot_switch_why "$reason") · ${old_up:-?} → ${new_up:-?}${elapsed}" \
    "$line")
  if [ -n "$HS_START_BOT" ] && [ -n "$HS_START_MSG" ]; then
    hot_switch_card_edit "$text" "$HS_START_BOT" "$HS_START_MSG"
    rc=$?
    if [ "$rc" = 0 ]; then
      say "hot switch: start card edited into completion (msg=$HS_START_MSG via=$HS_START_BOT)"
      return 0
    fi
    if [ "$rc" != 2 ]; then
      say "hot switch: start card edit failed transiently (rc=$rc); no duplicate completion card sent"
      return 0
    fi
    say "hot switch: start card is gone/uneditable; sending a fresh completion card"
  fi
  hot_switch_card_send "$text" || true
}
# <<< hot switch cards (test: hot-switch-cards.test.sh) <<<

# ── R2884: hot egress switch ─────────────────────────────────────────────
# Triggered by (a) a verified quota stop from egress-watch.sh / the zero-message
# gateway preflight, (b) a manual /proxy next request written by the bridge, or
# (c) R3488 provider.auth 403 / Cloudflare Edge IP Restricted (same switch, no
# session rollover). Rotate the local proxy's upstream, then re-exec this step.
# The proxy, workspace and session DB survive; only the OpenCode process
# restarts. Any failure or budget exhaustion falls through to the existing
# round-end/relay path, so the mode can only replace restarts, never remove the
# fallback.
# R3488: the decision itself is a pure helper (hot-switch-reason.sh) so the
# 403 case is dynamically tested instead of being a grep buried in this script.
hot_switch_reason=$(hot_switch_reason_for "$EGRESS_DIR" "$RUNNER_TEMP")
# R2902（运营者：「选择热重载时仍然会出现重启ci」）：预算只限制**连续没有健康
# 回合**的热切换。旧实现把整轮 CI 的所有切换都累加：即使每次新出口都正常跑了
# 很久，第 4 次额度 429 仍会回落 CI 重启。这里必须放在 OpenCode 退出之后、
# 预算判断之前 —— 此时 round-200-count 才是当前出口自上次切换以来产出的健康
# 回合数（每次成功切换都会把它清零）。
if [ "$HOT_SWITCH_MODE" = "1" ] && [ -n "$hot_switch_reason" ] && [ "$HOT_COUNT" -gt 0 ] \
   && [ -f "$RUNNER_TEMP/round-200-count" ]; then
  _hot_healthy=$(tr -cd '0-9' < "$RUNNER_TEMP/round-200-count" 2>/dev/null | head -c 9)
  case "$_hot_healthy" in ''|*[!0-9]*) _hot_healthy=0 ;; esac
  if [ "$_hot_healthy" -gt 0 ]; then
    say "hot switch: healthy turn since last switch; resetting budget (was $HOT_COUNT/$HOT_SWITCH_MAX)"
    HOT_COUNT=0
    printf '0\n' > "$HOT_COUNT_FILE"
  fi
fi
HOT_SWITCH_EFFECTIVE=0
if hot_switch_enabled; then HOT_SWITCH_EFFECTIVE=1; fi
# R2940：热切换只能用绝对截止时间里的剩余额度。闸值大于轮换超时，防止换完出口
# 立刻撞上 job 硬上限（这正是「显式预算下仍可热切换，但不能无限延长」的边界）。
HOT_SWITCH_REMAIN=$(remaining_seconds)
HOT_SWITCH_TIME_OK=0
if [ "$HOT_SWITCH_REMAIN" -gt "$HOT_SWITCH_GATE_MARGIN" ]; then HOT_SWITCH_TIME_OK=1; fi
if [ "$HOT_SWITCH_EFFECTIVE" = "1" ] && [ -n "$hot_switch_reason" ] \
   && [ "$HOT_COUNT" -lt "$HOT_SWITCH_MAX" ] && [ "$HOT_SWITCH_TIME_OK" = "1" ]; then
  say "hot switch: reason=$hot_switch_reason attempt=$((HOT_COUNT + 1))/$HOT_SWITCH_MAX remain=${HOT_SWITCH_REMAIN}s gate=${HOT_SWITCH_GATE_MARGIN}s; rotating egress without ending the CI round"
  # The watcher is the only other stop/blacklist writer. It already exited on a
  # quota stop; for a manual request it is still tailing, so stop it first.
  # Kill its `tail -F` child too, otherwise it lingers until the next log line.
  if [ -n "${WATCH_PID:-}" ]; then
    pkill -TERM -P "$WATCH_PID" 2>/dev/null || true
    kill "$WATCH_PID" 2>/dev/null || true
    wait "$WATCH_PID" 2>/dev/null || true
    WATCH_PID=""
  fi
  # R2915（运营者：多活跃会话谁先 429 就换谁会话并且换 IP；单会话第二次 429
  # 换 IP+会话）：hot switch 只重启 OpenCode，不等 workflow 的 round-end 写入器。
  # 这里在轮换 IP 之前先按证据写一次 rollover 请求；restarted 桥在新出口上
  # 认领它并换会话，因此「换 IP + 换会话」在同一个 CI run 内完成。
  # 写入器按「同一出口的活跃会话数」判定（R3784）：≥2 个活跃会话共用一个
  # 出口时第一个 429 即写请求；某出口上唯一的会话第一次 429（streak=1）不写
  # 请求，仍然只换 IP。
  if [ "$hot_switch_reason" = "quota" ]; then
    _RO_SH="$SCRIPT_DIR/write-rollover-requests.sh"
    [ -f "$_RO_SH" ] || _RO_SH="$GITHUB_WORKSPACE/.github/scripts/write-rollover-requests.sh"
    if [ -f "$_RO_SH" ]; then
      say "hot switch: evaluating 429 session rollover before the IP rotation"
      _RO_OUT=$(ROLLOVER_429_COUNTER=0 bash "$_RO_SH" "quota-hot-switch" 2>&1 || true)
      [ -n "$_RO_OUT" ] && printf '%s\n' "$_RO_OUT" | sed 's/^/  /'
    fi
  fi
  OLD_UP=$(cat "$EGRESS_DIR/upstream" 2>/dev/null || echo '?')
  # R3491: a manual switch's start card was sent by the bridge when it wrote
  # this request; use that timestamp so the completion shows the card's age.
  # The quota start card is sent below, so notify_hot_switch_start seeds now.
  if [ -z "$HS_STARTED_AT" ] && [ "$hot_switch_reason" = "manual" ]; then
    HS_STARTED_AT=$(hot_switch_request_at "$EGRESS_DIR/hot-switch.request")
  fi
  # R3470: manual start is sent by the bridge when /proxy next is accepted; for
  # a quota switch this is the last moment before the egress actually changes.
  # R3488: provider-auth 403 has no bridge-side start card (it is not a quota
  # rollover), so the supervisor sends its own start/complete pair.
  case "$hot_switch_reason" in
    quota|provider-auth-403-edge-ip) notify_hot_switch_start "$OLD_UP" "$hot_switch_reason" ;;
  esac
  ROTATE_SH="$SCRIPT_DIR/egress-rotate.sh"
  [ -f "$ROTATE_SH" ] || ROTATE_SH="$GITHUB_WORKSPACE/.github/scripts/egress-rotate.sh"
  ROTATE_RC=1
  if [ -f "$ROTATE_SH" ]; then
    timeout "${HOT_SWITCH_TIMEOUT}s" bash "$ROTATE_SH" --reason "$hot_switch_reason" \
      >> "$EGRESS_DIR/hot-switch.log" 2>&1
    ROTATE_RC=$?
  else
    echo "::warning::hot switch: rotation script not found ($ROTATE_SH)"
  fi
  NEW_UP=$(cat "$EGRESS_DIR/upstream" 2>/dev/null || echo '?')
  if [ "$ROTATE_RC" -eq 0 ] && [ "$NEW_UP" != "?" ] && [ "$NEW_UP" != "$OLD_UP" ]; then
    HOT_COUNT=$((HOT_COUNT + 1))
    printf '%s\n' "$HOT_COUNT" > "$HOT_COUNT_FILE"
    # Preserve this CI run's healthy-turn count across process restarts. The
    # plugin overwrites round-200-count per process; sum the attempts here.
    if [ -f "$RUNNER_TEMP/round-200-count" ]; then
      _hot_n=$(tr -cd '0-9' < "$RUNNER_TEMP/round-200-count" 2>/dev/null | head -c 9)
      case "$_hot_n" in ''|*[!0-9]*) _hot_n=0 ;; esac
      HOT_200_BASE=$(( ${HOT_200_BASE:-0} + _hot_n ))
      export HOT_200_BASE
      # Reset the per-process file so a second switch before the restarted
      # plugin writes it cannot count the same healthy turns twice.
      printf '0\n' > "$RUNNER_TEMP/round-200-count" 2>/dev/null || true
    fi
    rm -f "$EGRESS_DIR/stop" "$EGRESS_DIR/hot-switch.request" \
          "$EGRESS_DIR/quota-probe.meta" "$RUNNER_TEMP/round-end.json" 2>/dev/null || true
    export EGRESS_PROXY_PID="$PROXY_PID"
    export EGRESS_GATEWAY_PID="${GATEWAY_PID:-}"
    export EGRESS_HOT_RELOAD_PID="${HOT_RELOAD_PID:-}"
    export RUN_OPENCODE_HOT_ATTEMPT="$HOT_COUNT"
    export EGRESS_WATCH_TAIL_FROM_END=1
    export EGRESS_WATCH_APPEND=1
    # The restarted process sees a pre-boot quota tail on a NEW egress. This is
    # exactly what resume-once's quota-recover gate needs to finish the turn.
    export RESUME_ONCE_QUOTA_RECOVER=1
    say "hot switch: $OLD_UP -> $NEW_UP (kind=$(jq -r '.kind // "?"' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null) egress=$(jq -r '.egress_ip // "?"' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null)); restarting OpenCode in this CI run (no relay)"
    # R2895: the relay path's 🌐 line never runs for an in-run switch; send it
    # here so the operator sees the new exit even though the CI round continues.
    notify_hot_switch_egress "$OLD_UP" "$NEW_UP" "$hot_switch_reason"
    exec bash "${BASH_SOURCE[0]}" "$@"
  fi
  say "hot switch: rotation did not produce a new egress (rc=$ROTATE_RC, old=$OLD_UP, new=$NEW_UP); falling back to the normal round-end/relay path"
  rm -f "$EGRESS_DIR/hot-switch.request" 2>/dev/null || true
  if [ "$hot_switch_reason" = "manual" ]; then
    # A manual switch has no quota stop marker to relay; write one so the
    # workflow starts a fresh run (and selects a new egress) instead of
    # treating a killed OpenCode process as a successful round.
    printf '%s\n' "manual egress hot switch failed (rc=$ROTATE_RC); ending this round so the next run re-selects an egress" > "$EGRESS_DIR/stop"
  fi
elif [ "$HOT_SWITCH_EFFECTIVE" = "1" ] && [ -n "$hot_switch_reason" ]; then
  # 次数用尽或绝对截止时间只剩收尾窗口：下一次 CI run 通过 relay 重新选出口。
  # A quota stop already carries its marker; a manual request has none, so
  # drop it and let the round end normally.
  if [ "$HOT_SWITCH_TIME_OK" != "1" ]; then
    say "hot switch: skipped (remain=${HOT_SWITCH_REMAIN}s <= gate=${HOT_SWITCH_GATE_MARGIN}s, deadline=$RUN_OPENCODE_DEADLINE); falling back to the normal round-end/relay path"
  else
    say "hot switch: attempt limit reached (count=$HOT_COUNT/$HOT_SWITCH_MAX, reason=$hot_switch_reason); falling back to the normal round-end/relay path"
  fi
  rm -f "$EGRESS_DIR/hot-switch.request" 2>/dev/null || true
elif [ "$HOT_SWITCH_EFFECTIVE" != "1" ] && [ -f "$EGRESS_DIR/hot-switch.request" ]; then
  # R2894: the menu was toggled off after a manual request was written. Drop
  # the stale request so the round ends through the normal path instead of
  # silently rotating later.
  say "hot switch: request ignored (mode disabled); ending this round normally"
  rm -f "$EGRESS_DIR/hot-switch.request" 2>/dev/null || true
fi
if [ -f "$EGRESS_DIR/stop" ]; then
  STOP_REASON=$(tr '\n' ' ' < "$EGRESS_DIR/stop" 2>/dev/null | cut -c1-300)
  echo "watcher_stop=true" >> "$GITHUB_OUTPUT"
  echo "watcher_reason=${STOP_REASON:-unknown}" >> "$GITHUB_OUTPUT"
  # R2596/R2620: an egress quota stop is external (free-tier usage
  # limit), not a content/code failure. It must not count toward the
  # content-failure pause: failure_guard treats it as an egress-only
  # round and relays immediately. The general no-healthy-turn guard
  # still pauses after 3 such rounds.
  if printf '%s' "$STOP_REASON" | grep -qiE 'quota|free[- ]limit|FreeUsageLimitError|provider\.free-limit'; then
    echo "egress_quota_stop=true" >> "$GITHUB_OUTPUT"
  fi
  # R2620 (operator: "改为出现一个429就重启吧"): a single verified
  # quota 429 is an egress-only round and must relay immediately. Do
  # not pause the loop here; the general 3-rounds-without-a-healthy-turn
  # guard still applies. Do not match the watcher's old 3-429 wording.
  # R2535：watcher 是进程外停止，不能一律按失败计。auto-continue 在首个
  # 正常 assistant 回合写该标记；有 200 的轮次必须清零 streak（运营者规则：
  # 只有连续 3 轮没有任何 200 才停循环）。
  if [ -f "$RUNNER_TEMP/round-had-success" ]; then
    echo "round_success=true" >> "$GITHUB_OUTPUT"
    echo "::notice::egress watcher ended this round after a healthy turn; CI_FAIL_STREAK will reset"
  else
    echo "round_success=false" >> "$GITHUB_OUTPUT"
  fi
  echo "::warning::egress watcher ended this round: ${STOP_REASON:-unknown}; relay policy decides whether to pause"
  RC=0
elif [ -f "$RUNNER_TEMP/round-end.json" ]; then
  # R2521: auto-continue END-ROUND-CI writes this marker. It used to exit 0
  # silently, so failure_guard treated the round as a success and reset
  # CI_FAIL_STREAK forever. The marker carries whether any healthy turn ran.
  STOP_REASON=$(jq -r '.reason // "auto-continue ended the round"' "$RUNNER_TEMP/round-end.json" 2>/dev/null || echo "auto-continue ended the round")
  ROUND_SUCCESS=$(jq -r '.success // false' "$RUNNER_TEMP/round-end.json" 2>/dev/null || echo false)
  echo "watcher_stop=true" >> "$GITHUB_OUTPUT"
  echo "watcher_reason=auto-continue: ${STOP_REASON}" >> "$GITHUB_OUTPUT"
  echo "round_success=${ROUND_SUCCESS}" >> "$GITHUB_OUTPUT"
  if printf '%s' "$STOP_REASON" | grep -qiE 'quota|free[- ]limit|FreeUsageLimitError|provider\.free-limit'; then
    echo "egress_quota_stop=true" >> "$GITHUB_OUTPUT"
  fi
  # R2620 (operator: "改为出现一个429就重启吧"): a single verified
  # quota 429 is an egress-only round and must relay immediately. Do
  # not pause the loop here; the general 3-rounds-without-a-healthy-turn
  # guard still applies. Do not match the watcher's old 3-429 wording.
  echo "::warning::auto-continue ended this round: ${STOP_REASON} (round_success=${ROUND_SUCCESS}); relay policy decides whether to pause"
  RC=0
fi
# R2628 (operator: "改为探测当前出口，因为探测新出口没有意义"): a
# fresh alternate always has quota, so R2625's direct->relay probe
# returned 200 on every round and carried no signal. Re-probe the
# SAME egress the round used (direct -> the same runner IP, relay ->
# the same relay entry). Diagnostic only: it never changes selection,
# the stop reason, or the relay policy.
# R2629 (operator: "如果探测为200就不停止本轮"): egress-watch.sh runs
# this probe BEFORE stopping and keeps the round on 200. Skip this
# post-stop fallback when the live probe already wrote its meta.
if [ "${EGRESS_QUOTA_PROBE:-1}" != "0" ] \
   && ! grep -qx 'probe_target=current' "$EGRESS_DIR/quota-probe.meta" 2>/dev/null \
   && printf '%s' "${STOP_REASON:-}" | grep -qiE 'quota 429|FreeUsageLimit|provider\.free-limit'; then
  section "quota probe"
  echo "post-stop fallback (live probe did not run)"
  EGRESS_QUOTA_PROBE=1 bash "$GITHUB_WORKSPACE/.github/scripts/egress-quota-probe.sh" \
    2>&1 | tee "$EGRESS_DIR/quota-probe.log" || true
fi
# R2884: add healthy turns from attempts that were hot-restarted. Without this
# the egress-only valve would see only the final attempt's count and could
# pause a loop that actually produced plenty of healthy turns this CI run.
if [ "${HOT_200_BASE:-0}" -gt 0 ] 2>/dev/null; then
  _hot_n=0
  if [ -f "$RUNNER_TEMP/round-200-count" ]; then
    _hot_n=$(tr -cd '0-9' < "$RUNNER_TEMP/round-200-count" 2>/dev/null | head -c 9)
    case "$_hot_n" in ''|*[!0-9]*) _hot_n=0 ;; esac
  fi
  printf '%s\n' $((_hot_n + HOT_200_BASE)) > "$RUNNER_TEMP/round-200-count"
fi
section "opencode result"
echo "exit=$RC lines=$(wc -l < "$RUN_LOG" 2>/dev/null || echo 0)"
# R3520（运营者：「进一步抓出根本原因」）：401.5–402.4s 的步间空档只有现场证据
# 能区分「等定时器 / 等锁 / 等工具」。探针命中时把索引和第一份采集打出来。
section "step gap probes"
if [ -s "$STEP_GAP_DIR/index.log" ]; then
  echo "captures=$(grep -c . "$STEP_GAP_DIR/index.log" 2>/dev/null || echo 0) log_level=${OPENCODE_LOG_LEVEL:-?}"
  echo "index (last 12):"
  tail -12 "$STEP_GAP_DIR/index.log" | redact | clip | sed 's/^/  /'
  first=$(ls "$STEP_GAP_DIR"/gap-*.txt 2>/dev/null | head -1)
  if [ -n "$first" ]; then
    echo "first capture ($(basename "$first"), last 90 lines):"
    tail -90 "$first" | redact | clip | sed 's/^/  /'
  fi
else
  echo "no step gap captured this attempt (log_level=${OPENCODE_LOG_LEVEL:-?}; probe=${STEP_GAP_PROBE:-1})"
fi
# R3687（运营者：「判定是完全自动化的吗」）：采集只落原始事实，这里补两步：
#   1) 判定器把每份采集压成一行 verdict，并写进 job summary（不用翻文件）；
#   2) 生成脱敏副本放 step-gap/artifacts，由工作流上传 artifact。2026-12-09
#      的 36 份现场就是随 runner 清空丢掉的，不能再丢。
section "step gap verdicts"
if [ -s "$STEP_GAP_DIR/index.log" ]; then
  bash "$SCRIPT_DIR/step-gap-classify.sh" "$STEP_GAP_DIR" > "$STEP_GAP_DIR/summary.log" 2>/dev/null || true
  if [ -s "$STEP_GAP_DIR/summary.log" ]; then
    redact < "$STEP_GAP_DIR/summary.log" | sed -n '1,60p' | sed 's/^/  /'
    {
      echo '## Step-gap verdicts'
      echo '```'
      redact < "$STEP_GAP_DIR/summary.log" | sed -n '1,60p'
      echo '```'
    } >> "${GITHUB_STEP_SUMMARY:-/dev/null}" 2>/dev/null || true
    _sg_art="$STEP_GAP_DIR/artifacts"
    mkdir -p "$_sg_art"
    redact < "$STEP_GAP_DIR/index.log" > "$_sg_art/index.log" 2>/dev/null || true
    redact < "$STEP_GAP_DIR/summary.log" > "$_sg_art/summary.log" 2>/dev/null || true
    for _sg_f in "$STEP_GAP_DIR"/gap-*.txt; do
      [ -s "$_sg_f" ] || continue
      redact < "$_sg_f" > "$_sg_art/$(basename "$_sg_f")" 2>/dev/null || true
    done
    echo "artifacts=$(ls "$_sg_art" 2>/dev/null | wc -l) redacted files -> step-gap/artifacts"
  fi
fi
# R2655（运营者："放宽egress_only条件到本轮200数量小于10"）：auto-continue 把
# 本轮真实健康 assistant 消息数（≈ 成功上游调用/200，上限 10）写到
# round-200-count。文件不存在时**不要**输出 round_200_count：旧插件/未安装
# 本版本的轮次必须保持旧的"有成功即清零"行为，不能因为缺省 0 被误判成 <10。
if [ -f "$RUNNER_TEMP/round-200-count" ]; then
  ROUND_200_COUNT=$(tr -cd '0-9' < "$RUNNER_TEMP/round-200-count" 2>/dev/null | head -c 9)
  case "$ROUND_200_COUNT" in
    ''|*[!0-9]*) ;;
    *) echo "round_200_count=$ROUND_200_COUNT" >> "$GITHUB_OUTPUT" ;;
  esac
fi
# R2587（D7）：插件错误只写插件日志（默认 /tmp/opencode/v2plugin.log），run 结束随
# runner 一起消失；旧诊断只 grep OpenCode 主日志，插件注入/桥失败在
# Actions 日志里看不到。这里把插件 error/warn 尾部打印出来。
section "plugin errors/warnings"
if [ -s "$PLUGIN_LOG" ]; then
  PLUGIN_ERR=$(grep -aE '\] (error|warn): ' "$PLUGIN_LOG" 2>/dev/null | tail -10)
  PLUGIN_N=$(printf '%s\n' "$PLUGIN_ERR" | grep -c . 2>/dev/null || true)
  echo "count=${PLUGIN_N:-0} (last 10)"
  [ -n "$PLUGIN_ERR" ] && printf '%s\n' "$PLUGIN_ERR" | redact | clip | sed 's/^/  /'
else
  echo "no plugin log"
fi
# R2824: prove whether repo edits hot-reloaded during this run, and whether the
# watcher died before it could (stderr is empty in the normal path).
section "hot reload watcher"
if [ -s "$RUNNER_TEMP/hot-reload-watch.log" ]; then
  echo "events (last 12):"
  tail -12 "$RUNNER_TEMP/hot-reload-watch.log" | redact | clip | sed 's/^/  /'
else
  echo "no hot reload events"
fi
if [ -s "$RUNNER_TEMP/hot-reload-watch.stderr" ]; then
  echo "stderr (last 5):"
  tail -5 "$RUNNER_TEMP/hot-reload-watch.stderr" | redact | clip | sed 's/^/  /'
fi
ERR_TXT="$RUNNER_TEMP/opencode-errors.txt"
section "opencode errors"
if [ -s "$RUN_LOG" ]; then
  # R2630 (operator: "最后错误显示不对"): the old filter took the first
  # match from a CR-split TUI line. A spinner frame ("测试机器人连通性…")
  # can contain a stray keyword later in the same physical line, so the
  # card showed a truncated progress animation instead of the provider
  # error. It also kept tg-bridge Telegram API 429s and this_run=false
  # entries from old sessions. Keep only lines that describe THIS run's
  # OpenCode/provider failure; tg-bridge errors are printed separately.
  tr '\r' '\n' < "$RUN_LOG" 2>/dev/null \
    | sed -E 's/\x1b\[[0-9;?]*[a-zA-Z]//g' \
    | grep -aE 'FreeUsageLimit|free usage limit|provider\.free-limit|provider\.transport|level=ERROR|error target=|idle_timeout|"type":"error"|HTTP 429|rate.?limit' \
    | grep -avE 'grep -aE|grep -aoE|grep -aP|ERR_TXT=|opencode-errors\.txt|=== |^[[:space:]]*diag |quota-like' \
    | grep -avP '[\x{2800}-\x{28FF}]' \
    | grep -avE '\[tg-bridge/|\[primary\]|\[bot[0-9]+\]' \
    | grep -av 'this_run=false' \
    > "$ERR_TXT" 2>/dev/null || true
  # R2631: one bounded view instead of printing every line twice.
  echo "total=$(wc -l < "$ERR_TXT" 2>/dev/null || echo 0)"
  if [ -s "$ERR_TXT" ]; then
    echo "top repeated:"
    sed -E 's/\\n.*$//' "$ERR_TXT" | sort | uniq -c | sort -rn | head -10 | redact | clip | sed 's/^/  /'
    echo "last 5:"
    tail -5 "$ERR_TXT" | sed -E 's/\\n.*$//; s/^.*cause="//' | redact | clip | sed 's/^/  /'
  fi
else
  echo "no run log"
fi
section "egress connections"
if [ -s "$EGRESS_DIR/proxy.log" ]; then
  grep -aE 'target=opencode\.ai|epoch [0-9]+:' "$EGRESS_DIR/proxy.log" 2>/dev/null | tail -6 | redact | clip | sed 's/^/  /'
else
  echo "no proxy log"
fi
section "egress watch"
_hot_done=$(cat "$HOT_COUNT_FILE" 2>/dev/null || echo 0)
case "$_hot_done" in ''|*[!0-9]*) _hot_done=0 ;; esac
_hot_effective=0
if hot_switch_enabled; then _hot_effective=1; fi
echo "hot switch: mode=$_hot_effective source=$(hot_switch_source) count=$_hot_done/$HOT_SWITCH_MAX"
if [ -s "$EGRESS_DIR/hot-switch.log" ]; then
  echo "hot switch log (last 8):"
  tail -8 "$EGRESS_DIR/hot-switch.log" | redact | clip | sed 's/^/  /'
fi
if [ -s "$EGRESS_DIR/watch.log" ]; then
  # R2562：watcher 不再轮换；诊断单轮内的连续失败与停止原因。
  # R2588（D8）：last-40 里常混着“quota-like line ignoring”噪声，先给
  # 一行计数汇总，让 200→429 / 轮换 / 停轮一眼可判。
  # R2631: collapse the repetitive tunnel-open/close lines; keep the
  # failure/stop evidence and a short tunnel tail with byte counts.
  cnt() { local n; n=$(grep -acE "$1" "$EGRESS_DIR/watch.log" 2>/dev/null || true); echo "${n:-0}"; }
  echo "summary: upstream=$(cat "$EGRESS_DIR/upstream" 2>/dev/null || echo '?') path_checks=$(cnt 'egress path check') rechecks=$(cnt 'egress path recheck ok') quota=$(cnt 'quota error detected') failures=$(cnt 'egress failure') blacklisted=$(cnt 'blacklisted') stops=$(cnt 'STOP:') ignored_quota=$(cnt 'ignoring')"
  echo "failures/stops (last 10):"
  grep -aE 'egress failure|STOP:|blacklisted|selected egress answered 200' "$EGRESS_DIR/watch.log" 2>/dev/null | tail -10 | redact | clip | sed 's/^/  /'
  echo "recent signals (last 12, tunnel lines collapsed):"
  grep -avE 'provider connection established \(diagnostic|provider tunnel closed \(close' "$EGRESS_DIR/watch.log" 2>/dev/null | tail -12 | redact | clip | sed 's/^/  /'
  echo "recent tunnels (last 4):"
  grep -aE 'provider (connection established|tunnel (closed|idle))' "$EGRESS_DIR/watch.log" 2>/dev/null | tail -4 | redact | clip | sed 's/^/  /'
else
  echo "no watch log"
fi
section "telegram bridge state"
if [ -s "$HOME/.config/opencode/tg-chats.json" ]; then
  jq -c '{iocount, paused, selfmute, halted:(.halted|length), qlen:((.queue//[])|length), pqlen:((.pinqueue//[])|length)}' "$HOME/.config/opencode/tg-chats.json" 2>/dev/null || echo "unreadable"
else
  echo "no tg-chats.json"
fi
# R2631: `grep -c` prints 0 and exits 1, so the old
# `$(grep -c ... || echo 0)` emitted "0\n0" and every count was
# followed by a bare 0 line. Print one aligned row per pattern.
# R2904: the bridge taps every plugin line to $PLUGIN_LOG (AC_TAP_PATH, default
# /tmp/opencode/v2plugin.log); the host's stdout does not reliably carry it (the
# plugin-error section already reads that file). Counting only $RUN_LOG made
# pinject/selfcheck always look like 0, so a live injection regression could not
# be told apart from an idle round. Count both, and print a bounded trace tail below.
# A run that never started the bridge has no tap file; point the counters at
# /dev/null so the 13 greps stay quiet instead of printing "No such file".
[ -f "$PLUGIN_LOG" ] || PLUGIN_LOG=/dev/null
section "plugin diag counts"
for pat in "pinject delivered" "pinject failed" "inject failed" "getUpdates failed" "loop stopped" "sendMessage chunked ok" "free tier" "FreeUsageLimitError" "provider.free-limit" "instance registered" "turnActuallyIdle" "loop skip" "loopskip"; do
  n=$(grep -ac -- "$pat" "$RUN_LOG" 2>/dev/null || true)
  p=$(grep -ac -- "$pat" "$PLUGIN_LOG" 2>/dev/null || true)
  printf '  %-24s run=%-4s plugin=%s\n' "$pat" "${n:-0}" "${p:-0}"
done
section "injection trace"
if [ -s "$PLUGIN_LOG" ]; then
  trace_n=$(grep -ac 'pinject trace' "$PLUGIN_LOG" 2>/dev/null || true)
  pass_n=$(grep -ac 'inject selfcheck PASS' "$PLUGIN_LOG" 2>/dev/null || true)
  warn_n=$(grep -ac 'inject selfcheck WARN' "$PLUGIN_LOG" 2>/dev/null || true)
  err_n=$(grep -ac 'inject selfcheck ERROR' "$PLUGIN_LOG" 2>/dev/null || true)
  echo "trace=${trace_n:-0} selfcheck: pass=${pass_n:-0} warn=${warn_n:-0} error=${err_n:-0}"
  echo "recent decisions (last 12):"
  grep -a 'pinject trace' "$PLUGIN_LOG" 2>/dev/null | tail -12 | redact | clip | sed 's/^/  /'
  if [ "${warn_n:-0}" -gt 0 ] 2>/dev/null || [ "${err_n:-0}" -gt 0 ] 2>/dev/null; then
    echo "selfcheck warnings/errors (last 6):"
    grep -aE 'inject selfcheck (WARN|ERROR)' "$PLUGIN_LOG" 2>/dev/null | tail -6 | redact | clip | sed 's/^/  /'
  fi
else
  echo "no plugin log"
fi
echo "exit_code=$RC" >> "$GITHUB_OUTPUT"
# R3566/R3567: separate the internal `timeout` deadline from an EXTERNAL kill.
# uutils `timeout` 0.10.0 returns 124 in BOTH cases: its own deadline expired,
# or the child died from the TERM it manages (verified 2026-12-09: killing the
# child alone still yields 124). So the exit code needs the elapsed/remaining
# pair; only a host that actually consumed its remaining seconds hit the
# deadline. 137=SIGKILL / 143=SIGTERM wrapper (job cancel, OOM, sibling pkill).
exit_rc_class() {
  local rc="${1:-}" elapsed="${2:-0}" remain="${3:-0}"
  case "$rc" in
    124)
      if [ "$remain" -le 0 ] 2>/dev/null || [ "$elapsed" -ge $((remain - 5)) ] 2>/dev/null; then
        printf 'deadline'
      else
        printf 'external'
      fi
      ;;
    137|143) printf 'external' ;;
    *) printf 'failure' ;;
  esac
}
case "$(exit_rc_class "$RC" "${OPENCODE_ELAPSED:-0}" "${RUN_REMAIN:-0}")" in
  deadline)
    # R2618/R2940: an explicit budget or the internal safety deadline is a
    # deliberate round boundary, not a failed 429 round: end normally and
    # let the relay policy start the next round. It must never reach the job
    # timeout-minutes: 360 hard cap.
    echo "opencode hit the absolute run deadline (budget=$BUDGET, deadline=$RUN_OPENCODE_DEADLINE, ran=${OPENCODE_ELAPSED:-0}s of ${RUN_REMAIN:-0}s); ending this round normally."
    echo "budget_timeout=true" >> "$GITHUB_OUTPUT"
    exit 0
    ;;
  external)
    # Not our deadline: something outside the round killed the host (a stop
    # marker drain, `kill_host`, a sibling pkill, job cancel, the OOM killer).
    # Keep the same normal-boundary relay policy, but say what really happened
    # so a 60-second round is never again reported as "hit the deadline".
    echo "::warning::opencode ended before its deadline (rc=$RC, ran=${OPENCODE_ELAPSED:-0}s of ${RUN_REMAIN:-0}s, deadline=$RUN_OPENCODE_DEADLINE); the internal deadline was NOT reached"
    echo "opencode ended before its deadline (rc=$RC, budget=$BUDGET, ran=${OPENCODE_ELAPSED:-0}s of ${RUN_REMAIN:-0}s); ending this round normally."
    echo "budget_timeout=true" >> "$GITHUB_OUTPUT"
    echo "signal_stop=true" >> "$GITHUB_OUTPUT"
    exit 0
    ;;
esac
if [ "$RC" -ne 0 ]; then
  echo "opencode exited with $RC; this run will not relay."
fi
exit "$RC"
