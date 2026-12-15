#!/usr/bin/env bash
# Watch the structured plugin log and the local proxy log. NEVER parse the TUI
# run log: it contains the assistant's own prose (and our diagnostics), so words
# like `idle_timeout`/`quota` in a report would self-trigger false alarms.
#
# R2562 (operator): the egress is selected exactly once in the "Select egress
# proxy" step. This watcher no longer rotates or re-selects inside a run. It
# only:
#   - stops the round on the FIRST verified quota 429 (R2620; operator:
#     "改为出现一个429就重启吧") so the relay immediately starts a fresh run
#     and a fresh egress selection. R2629 (operator: "如果探测为200就不停止
#     本轮"): before that stop, re-probe the CURRENT egress; only a real 200
#     keeps the round alive. Transport failures still stop after 3;
#   - a quota 429 before any healthy turn is classified by the preflight mode
#     (path-only vs zengate 200), not by a fixed 120s wall-clock window; after
#     a healthy turn it is a long-window quota and the exit is still
#     blacklisted for the provider's Retry-After window before stopping. With
#     the default path-only preflight there was no quota 200 at all; the log
#     says so instead of reusing the old "200 then 429" wording;
#   - resets both consecutive counters on a real healthy turn;
#   - R3801: asks run-opencode.sh for an in-run egress switch when two
#     retryable provider.transport walls hit the SAME egress within 10 minutes
#     (operator: "在这个出口上连续（10分钟）两次出现就换了，注意网关"). The
#     watcher still never rotates itself: it writes hot-switch.request and stops
#     the host for lane 0, or a per-lane rotate request for opencode-xN.
# The workflow counts consecutive 429-only rounds in CI_429_STREAK and keeps
# the general "3 rounds without any healthy turn" safety valve.
#
# Usage: egress-watch.sh <run-log> [proxy-log] [plugin-log]
set -uo pipefail

# R2792：与 run-opencode.sh 同理。egress-watch 在整个 run 中常驻，运行期间被提交
# 改写会让 bash 按旧偏移读到新内容（语法错误/后半段丢逻辑）。启动时复制整个
# scripts 目录（egress-lib.sh / rollover-pending.sh / egress-quota-probe.sh 都在
# 副本里），SCRIPT_DIR 因此也指向快照，后续调用不会混用新旧版本。
if [ -z "${EGRESS_WATCH_SNAPSHOT:-}" ]; then
  _ew_src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  _ew_root="${RUNNER_TEMP:-/tmp/opencode}"
  mkdir -p "$_ew_root"
  _ew_snap="$(mktemp -d "$_ew_root/ci-script-snapshot-egress.XXXXXX")" || exit 125
  cp -a "$_ew_src/." "$_ew_snap/" || exit 125
  export EGRESS_WATCH_SNAPSHOT="$_ew_snap"
  exec bash "$_ew_snap/egress-watch.sh" "$@"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=egress-lib.sh
. "$SCRIPT_DIR/egress-lib.sh"
# R2785: the same per-Bot stop/halt gate the bridge and rollover consumer use.
# A quota 429 emitted by a Bot that the operator explicitly stopped must not
# end and relay the whole CI round (that was the 2-3 minute restart storm).
# shellcheck source=rollover-pending.sh
. "$SCRIPT_DIR/rollover-pending.sh"

LOG="${1:?usage: egress-watch.sh <run-log> [proxy-log] [plugin-log]}"
PROXY_LOG="${2:-$EGRESS_STATE_DIR/proxy.log}"
PLUGIN_LOG="${3:-${AC_TAP_PATH:-/tmp/opencode/v2plugin.log}}"
mkdir -p "$EGRESS_STATE_DIR"
WATCH_LOG="$EGRESS_STATE_DIR/watch.log"
STOP_FILE="$EGRESS_STATE_DIR/stop"
# R3787: a host stuck in uninterruptible IO (D state) survives SIGKILL. Before
# this marker, run-opencode.sh waited for that pid until the 6h job cap (the
# 2026-12-12 round sat "alive but frozen" for 37 minutes). The watcher records
# proof that the KILL escalation failed; the supervisor then fails the step
# instead of waiting forever.
STUCK_FILE="$EGRESS_STATE_DIR/stop-stuck"
# R3567: pid/pgid of the host THIS round started, written by run-opencode.sh.
HOST_PID_FILE="$EGRESS_STATE_DIR/host.pid"
# R2884: a hot egress switch restarts only the OpenCode process; keep the
# previous attempts' watch evidence instead of truncating it. The new watcher
# starts tailing at EOF (EGRESS_WATCH_TAIL_FROM_END=1) so old quota lines are
# not re-processed and cannot stop the fresh attempt.
if [ "${EGRESS_WATCH_APPEND:-0}" = "1" ]; then
  : >> "$WATCH_LOG"
else
  : > "$WATCH_LOG"
fi
rm -f "$STOP_FILE"
rm -f "$STUCK_FILE"

# The blacklist is persisted under $HOME/.config/opencode and restored across
# runs. Ensure it exists before a 200->quota event tries to write to it.
egress_bl_init
egress_bl_prune

FAIL_LIMIT=3
# R2620 (operator: "改为出现一个429就重启吧"): a single verified quota 429 ends
# the round. The relay then dispatches a fresh run instead of waiting for three
# consecutive 429s. Transport failures keep the 3-strike threshold.
# R2629: the stop is gated by a live re-probe of the current egress; a 200
# keeps the round alive (see quota_probe_keeps_round).
QUOTA_LIMIT=1
FAIL_DEDUPE_SECONDS=20
# R2684 (operator: "改成消息全部推送完本轮再结束"): the bot plugins live inside
# the OpenCode process. Killing it immediately can drop cards that are already
# queued or in flight (e.g. the provider.free-limit error card). Keep the
# process alive for a bounded drain window instead:
#   ① always wait STOP_DRAIN_MIN seconds so in-flight sends can finish;
#   ② then poll the persisted outbound queues (`queue` in tg-chats*.json) and
#      stop as soon as they are empty;
#   ③ never exceed STOP_DRAIN_MAX seconds (Telegram 429 can keep a queue busy
#      for a long time; the next round must still start).
# Set EGRESS_STOP_DRAIN_SECONDS=0 to disable the wait (tests / manual stops).
STOP_DRAIN_MAX="${EGRESS_STOP_DRAIN_SECONDS:-60}"
STOP_DRAIN_MIN="${EGRESS_STOP_DRAIN_MIN_SECONDS:-10}"
STOP_DRAIN_POLL="${EGRESS_STOP_DRAIN_POLL_SECONDS:-2}"
# R3088 (operator report 2026-11-29 18:55-19:41 local): the host froze after
# the 10:53 hot switch. The last DB write was 10:57:53 UTC and the workflow
# waited until the operator cancelled at 11:40. `timeout` only guards the
# absolute budget (hours) and this watcher used to react only to log lines.
# A separate probe now checks the session DB for an active turn with no
# message/part writes; see no-progress-check.sh for the conservative rules.
NO_PROGRESS_STOP_SECONDS="${NO_PROGRESS_STOP_SECONDS:-900}"
NO_PROGRESS_POLL_SECONDS="${NO_PROGRESS_POLL_SECONDS:-60}"
NO_PROGRESS_CHECK="${SCRIPT_DIR}/no-progress-check.sh"
OPENCODE_DB="${OPENCODE_DB:-$HOME/.local/share/opencode/opencode.db}"
NO_PROGRESS_PID=""
# R3324: the no-progress probe above is DB-only. It cannot fire when the DB is
# missing/locked or when the host froze outside an active turn — exactly the
# cases where only the absolute `timeout` (hours) ended the round. This second
# probe watches the files the host writes continuously (event-loop heartbeat
# + run/proxy logs) and stops when *none* of them has grown for the threshold.
# It is fail-open on missing/unreadable files and is first evaluated only after
# a full threshold has elapsed since this watcher started.
NO_OUTPUT_STOP_SECONDS="${NO_OUTPUT_STOP_SECONDS:-900}"
NO_OUTPUT_POLL_SECONDS="${NO_OUTPUT_POLL_SECONDS:-60}"
NO_OUTPUT_CHECK="${SCRIPT_DIR}/no-output-check.sh"
NO_OUTPUT_PID=""
# R3849: the probes above stop a *frozen* host. A healthy host with no bound
# bot session can still idle until the job cap. This third probe tracks the
# time since any bot last had an unfinished turn and ends the round after a
# continuous idle window; failure_guard then pauses the loop (no successor).
CI_IDLE_STOP_SECONDS="${CI_IDLE_STOP_SECONDS:-300}"
CI_IDLE_POLL_SECONDS="${CI_IDLE_POLL_SECONDS:-60}"
case "$CI_IDLE_STOP_SECONDS" in ''|*[!0-9]*) CI_IDLE_STOP_SECONDS=300 ;; esac
case "$CI_IDLE_POLL_SECONDS" in ''|*[!0-9]*|0) CI_IDLE_POLL_SECONDS=60 ;; esac
IDLE_CHECK="${SCRIPT_DIR}/idle-session-check.sh"
IDLE_STATE="${EGRESS_STATE_DIR}/idle-since"
IDLE_PID=""
WATCH_STARTED_AT=$(egress_now 2>/dev/null || date +%s)

fail_streak=0
last_fail_at=0
quota_streak=0
quota_last_at=0
quota_last_msg=""
# R2622: the 200->quota distinction is "did any healthy turn happen this run?",
# not "was the 429 within 120s of selection?". A slow first turn (session
# restore, large context) used to be mislabelled as quota-after-healthy-window.
healthy_turn_seen=0
# R3801 (operator: "应该要换出口，在这个出口上连续（10分钟）两次出现就换了，
# 注意网关"): two retryable provider.transport walls on the SAME egress inside
# this window rotate that egress. One wall can be a transient upstream stall;
# the host retry (2-3s) lands on the same exit, so a real wall produces the
# second one ~120s later (R3796 header/chunk timeout). EGRESS_WALL_SWITCH=0
# disables the trigger without touching the rest of the watcher.
WALL_WINDOW_SECONDS="${EGRESS_WALL_WINDOW_SECONDS:-600}"
case "$WALL_WINDOW_SECONDS" in ''|*[!0-9]*) WALL_WINDOW_SECONDS=600 ;; esac
WALL_SWITCH="${EGRESS_WALL_SWITCH:-1}"
case "$WALL_SWITCH" in 0|1) ;; *) WALL_SWITCH=1 ;; esac
wall_last_at=0
wall_last_up=""
wall_seen_count=0
declare -A wall_seen=()
declare -A wall_lane_last_at=()
declare -A wall_lane_last_up=()
selected_at=0
selected_kind=""
selected_egress=""
selected_direct_ip=""
selected_preflight="unknown"

# R2668: watch.log is printed into the world-readable public CI log by
# run-opencode.sh. Shorten session/message ids and mask token-shaped values at
# the source too, so any future reader of watch.log is safe by default.
redact_watch() {
  sed -E \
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
# R3032（D3）：上面六条与 tg-notify.sh 的 redact_notify_text 逐字同源。
# watch.log 会被公开 CI 日志整段搬运，第三方 token 不能再走旧窄口径。
}
log() { printf '%s %s\n' "$(egress_iso)" "$*" | redact_watch >> "$WATCH_LOG"; }

# Plugin log lines carry an ISO timestamp. Quota lines without `upstream=`
# can still be stale after a previous run's state was restored; drop anything
# older than the selection this run.
line_epoch() {
  local ts
  ts=$(printf '%s' "$1" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z' | head -1)
  [ -n "$ts" ] || return 1
  date -u -d "$ts" +%s 2>/dev/null || return 1
}

if [ -f "$EGRESS_STATE_FILE" ]; then
  selected_kind=$(jq -r '.kind // ""' "$EGRESS_STATE_FILE" 2>/dev/null || true)
  selected_egress=$(jq -r '.egress_ip // ""' "$EGRESS_STATE_FILE" 2>/dev/null || true)
  selected_direct_ip=$(jq -r '.direct_ip // ""' "$EGRESS_STATE_FILE" 2>/dev/null || true)
  selected_preflight=$(jq -r '.preflight_mode // "unknown"' "$EGRESS_STATE_FILE" 2>/dev/null || echo unknown)
  _picked=$(jq -r '.picked_at // ""' "$EGRESS_STATE_FILE" 2>/dev/null || true)
  if [ -n "$_picked" ]; then
    selected_at=$(date -u -d "$_picked" +%s 2>/dev/null || echo 0)
  fi
fi

CUR_UP=$(cat "$EGRESS_UPSTREAM_FILE" 2>/dev/null || echo '?')
if [ "$CUR_UP" = "?" ] && [ -n "$selected_kind" ]; then
  case "$selected_kind" in
    direct) CUR_UP="direct" ;;
    relay|http)
      _up=$(jq -r '.upstream // ""' "$EGRESS_STATE_FILE" 2>/dev/null || true)
      [ -n "$_up" ] && CUR_UP="$_up"
      ;;
  esac
fi
log "watch start run_log=$LOG proxy_log=$PROXY_LOG plugin_log=$PLUGIN_LOG upstream=$CUR_UP selected_at=$selected_at preflight=$selected_preflight mode=select-once hot=${EGRESS_HOT_SWITCH:-0} wall_switch=$WALL_SWITCH wall_window=${WALL_WINDOW_SECONDS}s tail_from_end=${EGRESS_WATCH_TAIL_FROM_END:-0}"

while [ ! -f "$LOG" ]; do sleep 1; done
# The proxy is started immediately before this watcher, but make tail tolerant
# of a missing file during the first second.
[ -f "$PROXY_LOG" ] || : > "$PROXY_LOG"

# R2684: total outbound items still persisted by the Telegram bridges.
# `queue` is the bridge's outQueue (failed/deferred sends); thinking/tool cards
# that were delivered immediately are not queued and need no wait. A malformed
# or missing state file counts as zero so an old/broken bot cannot pin the
# watcher until the timeout.
bridge_outbound_pending() {
  local f n total=0
  for f in "$HOME"/.config/opencode/tg-chats*.json; do
    [ -f "$f" ] || continue
    # A queue that is not an array (foreign/partial state) must count as zero:
    # `length` on a string is its character count, which would pin every stop
    # for the full STOP_DRAIN_MAX window.
    # R3848: a wedged/huge state read must not pin the stop either; the drain
    # already has its own deadline, but this call happens inside it.
    n=$(timeout 5 jq -r '(.queue // []) | if type == "array" then length else 0 end' "$f" 2>/dev/null || echo 0)
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    total=$((total + n))
  done
  printf '%s' "$total"
}

# R2684: wait for the bridges to push what is already queued before killing
# the process. The stop marker is written first so a stop-aware bridge can
# flush immediately; older bridges still flush on their normal poll/timer.
drain_before_stop() {
  [ "${STOP_DRAIN_MAX:-0}" -gt 0 ] 2>/dev/null || return 0
  local start now elapsed pending
  start=$(egress_now)
  log "stop drain: waiting up to ${STOP_DRAIN_MAX}s (min ${STOP_DRAIN_MIN}s) for outbound messages"
  while :; do
    now=$(egress_now)
    elapsed=$((now - start))
    pending=$(bridge_outbound_pending)
    if [ "$elapsed" -ge "$STOP_DRAIN_MIN" ] && [ "$pending" -eq 0 ]; then
      log "stop drain: outbound queues empty after ${elapsed}s; stopping round"
      return 0
    fi
    if [ "$elapsed" -ge "$STOP_DRAIN_MAX" ]; then
      log "stop drain: timeout after ${elapsed}s (pending outbound=${pending}); stopping round"
      return 0
    fi
    sleep "${STOP_DRAIN_POLL:-2}"
  done
}

# R3567/R3569: stop the host this round started, not "any host on the machine".
# `pkill -f 'opencode --standalone'` matched an unrelated host and killed it
# (2026-12-09: a sibling test's watcher killed the live round, which then ended
# with rc=143 and a misleading deadline message). run-opencode.sh creates
# host.pid before it spawns anything, so the file's presence means "this round
# records its host": when the recorded pids are dead, nothing of this round is
# running and the machine-wide pattern must NOT be used. Only a legacy run (no
# file), where an old host could still be alive, keeps the fallback.
kill_host() {
  local sig="${1:-TERM}" pid="" child="" pid_st="" child_st="" now="" acted=0
  if [ -f "$HOST_PID_FILE" ]; then
    read -r pid child pid_st child_st < "$HOST_PID_FILE" 2>/dev/null || true
    case "$pid" in ''|0|*[!0-9]*) pid="" ;; esac
    case "$child" in ''|0|*[!0-9]*) child="" ;; esac
    case "$pid_st" in ''|0|*[!0-9]*) pid_st="" ;; esac
    case "$child_st" in ''|0|*[!0-9]*) child_st="" ;; esac
    # R3571: a recorded pid can be recycled by an unrelated process before the
    # stop is delivered. Whoever owns the pid now must not be signalled. The
    # kernel start time identifies one specific incarnation; with no recorded
    # time (legacy two-field record) fall back to the old, time-blind behaviour.
    if [ -n "$child" ] && kill -0 "$child" 2>/dev/null; then
      now=$(egress_pid_start_time "$child")
      if [ -n "$child_st" ] && [ -n "$now" ] && [ "$now" != "$child_st" ]; then
        log "recorded child pid $child was reused (start $now != $child_st); not signalling it"
      else
        kill "-$sig" "$child" 2>/dev/null || true
        acted=1
      fi
    fi
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      now=$(egress_pid_start_time "$pid")
      if [ -n "$pid_st" ] && [ -n "$now" ] && [ "$now" != "$pid_st" ]; then
        log "recorded wrapper pid $pid was reused (start $now != $pid_st); not signalling it"
      else
        kill "-$sig" "$pid" 2>/dev/null || true
        acted=1
      fi
    fi
    [ "$acted" = 1 ] || log "host record $HOST_PID_FILE has no live pid; skipping pattern kill"
    return 0
  fi
  log "host record missing; legacy fallback to pattern kill"
  pkill "-$sig" -f 'opencode --standalone' 2>/dev/null || true
}

# R3787: true when a recorded pid is still alive in the SAME incarnation.
# Reuses the kernel start time so a recycled pid is never mistaken for the host.
recorded_pid_alive() { # <pid> <start-time>
  local p="${1:-}" st="${2:-}" now stat state
  case "$p" in ''|0|*[!0-9]*) return 1 ;; esac
  kill -0 "$p" 2>/dev/null || return 1
  # A zombie has already exited; `kill -0` keeps succeeding until its parent
  # reaps it. Counting it as alive would turn every ordinary KILL stop (where
  # `timeout` has died but bash has not reaped it yet) into a false "stuck
  # host". A genuinely stuck host is D/S/R, never Z.
  stat=$(cat "/proc/$p/stat" 2>/dev/null) || true
  if [ -n "$stat" ]; then
    state=$(printf '%s' "${stat##*\)}" | awk '{print $1}')
    [ "$state" = Z ] && return 1
  fi
  case "$st" in ''|0|*[!0-9]*) return 0 ;; esac
  now=$(egress_pid_start_time "$p")
  [ -n "$now" ] && [ "$now" != "$st" ] && return 1
  return 0
}

host_record_alive() {
  [ -f "$HOST_PID_FILE" ] || return 1
  local pid child pid_st child_st
  read -r pid child pid_st child_st < "$HOST_PID_FILE" 2>/dev/null || true
  recorded_pid_alive "$pid" "$pid_st" || recorded_pid_alive "$child" "$child_st"
}

# R3787: called after the KILL escalation. A process in uninterruptible IO
# ignores SIGKILL; this marker is the watcher's proof that waiting longer is
# pointless. run-opencode.sh then fails the step instead of hanging until the
# job cap (the 2026-12-12 round stayed in_progress for 37 minutes).
note_stuck_host() {
  local why="${1:-stop}" pid child pid_st child_st
  host_record_alive || return 0
  read -r pid child pid_st child_st < "$HOST_PID_FILE" 2>/dev/null || true
  printf 'at=%s why=%s pid=%s child=%s pid_st=%s child_st=%s\n' \
    "$(egress_now)" "$why" "${pid:-}" "${child:-}" "${pid_st:-}" "${child_st:-}" > "$STUCK_FILE"
  log "STOP-STUCK: host survived SIGKILL (pid=${pid:-?} child=${child:-?}); supervisor will fail this step instead of waiting for the job cap"
  return 0
}

stop_run() {
  local why="${1:-three consecutive egress failures}"
  log "STOP: $why"
  printf '%s\n' "$why" > "$STOP_FILE"
  drain_before_stop
  # Kill the long-lived interactive OpenCode process, not zengate's private
  # `opencode serve` backend (which has no --standalone flag).
  kill_host TERM
  sleep 2
  kill_host KILL
  # R3787: a host in uninterruptible IO ignores SIGKILL. Give normal death a
  # moment, then leave proof for run-opencode.sh. Without it the supervisor
  # waits on the wrapper until the 6h job cap (2026-12-12: 37 minutes frozen).
  sleep "${STUCK_GRACE_SECONDS:-2}"
  note_stuck_host "stop_run"
  exit 0
}

# R3088/R3324: same stop sequence, but called from a watchdog subshell
# (no-progress, no-output, path-recheck). It must not `exit 0` (that would only
# end the subshell); the main tail loop stays alive until run-opencode.sh reaps
# this watcher after OpenCode exits. The stop marker is written first so the
# host can drain its outbound queue; a second watcher that already stopped the
# round is a no-op.
stop_run_no_progress() {
  local why="$1"
  [ -f "$STOP_FILE" ] && return 0
  # R3848: the marker must exist before any log/drain work. The 2026-12-14
  # incident had a frozen host and a stop path that never completed; if `log`
  # or `jq` wedges, the supervisor still sees STOP_FILE and can end the round.
  printf '%s\n' "$why" > "$STOP_FILE"
  log "STOP: $why"
  drain_before_stop
  kill_host TERM
  sleep 2
  kill_host KILL
  # R3787: same proof as stop_run; this watchdog runs in a subshell, so the
  # marker is the only way the supervisor learns the KILL did not land.
  sleep "${STUCK_GRACE_SECONDS:-2}"
  note_stuck_host "stop_run_no_progress"
}

cleanup_no_progress() {
  local pid
  for pid in "${NO_PROGRESS_PID:-}" "${NO_OUTPUT_PID:-}" "${IDLE_PID:-}" "${PATH_RECHECK_PID:-}"; do
    [ -n "$pid" ] || continue
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  NO_PROGRESS_PID=""
  NO_OUTPUT_PID=""
  IDLE_PID=""
  PATH_RECHECK_PID=""
}
trap cleanup_no_progress EXIT

# record_failure <quota|transport> <log-line>
# Count one distinct failure per 20s window. A single provider failure often
# produces several log lines; counting each would stop the round prematurely.
record_failure() {
  local kind="$1" line="$2" now
  now=$(egress_now)
  if [ "$last_fail_at" -gt 0 ] && [ $((now - last_fail_at)) -lt "$FAIL_DEDUPE_SECONDS" ]; then
    log "duplicate $kind failure within ${FAIL_DEDUPE_SECONDS}s ignored (streak=$fail_streak/$FAIL_LIMIT, upstream=$CUR_UP): ${line:0:200}"
    return 0
  fi
  fail_streak=$((fail_streak + 1))
  last_fail_at=$now
  log "egress failure kind=$kind (streak=$fail_streak/$FAIL_LIMIT, upstream=$CUR_UP): ${line:0:240}"
  if [ "$fail_streak" -ge "$FAIL_LIMIT" ]; then
    stop_run "three consecutive egress transport failures (last=$kind, upstream=$CUR_UP); ending this round so the next run selects a fresh egress"
  fi
}

# R3801: turn two retryable provider.transport walls on one egress into an exit
# switch. The retry hook record (`session.retry.hook`) is the only wall signal
# that carries `model.providerID`, i.e. which gateway served the request:
#   · `opencode` (lane 0)  -> the 8089 CONNECT proxy. Write hot-switch.request
#     and stop the host; run-opencode.sh rotates the upstream, bumps the epoch
#     and the proxy closes live tunnels. Without the epoch bump the wedged
#     tunnel would survive the "switch".
#   · `opencode-xN` (N>0) -> the lane's own gateway port; egress-gateway.py
#     reads slots/<N>/upstream on every request. Rotate that slot through
#     exit-lane-requests; rotating 8089 would not touch the alias gateway.
# Ignoring the provider/lane here is the "注意网关" trap: a lane wall would
# otherwise stop the canonical round and leave the bad lane untouched.
#
# Count only hook records: `session.retry.scheduled` has no model/provider and
# would misattribute a lane wall to lane 0. The hook is registered by the v2
# compat entry and is the same signal R3794 keeps for postmortems.
#
# Returns 0 once the line is confirmed as a provider.transport wall (handled or
# deliberately ignored), 1 for every other line. The caller uses that status to
# let non-wall retry-probe lines (free-limit, aborted, the hook banner) fall
# through to the existing quota/auth matchers instead of swallowing them.
# handle_provider_wall <plugin-log-line>
handle_provider_wall() {
  local line="$1" json event etype provider sid attempt at key lane up dir req tmp mode from now_ms delta
  [ "$WALL_SWITCH" = "1" ] || return 1
  case "$line" in
    *'[retry-probe]'*) : ;;
    *) return 1 ;;
  esac
  json="${line#*\[retry-probe\] info: }"
  [ "$json" != "$line" ] || return 1
  # One jq call per candidate line; the log mixes three files, so keep the
  # unparseable/banner lines cheap. The event name is parsed too: the raw line
  # spacing is not stable, and `session.retry.scheduled` carries no provider.
  IFS=$'\t' read -r event etype provider sid attempt at < <(
    printf '%s' "$json" | jq -r '
      [ .event // "", ."error.type" // "", ."model.providerID" // "",
        .sid // "", (.attempt // "" | tostring), .ts // "" ] | @tsv' 2>/dev/null
  ) || return 1
  [ "$event" = "session.retry.hook" ] || return 1
  # Same normalization as the bridge: case, space, hyphen and underscore all
  # spell provider.transport; provider.free-limit / aborted never match.
  etype=$(printf '%s' "$etype" | tr '[:upper:]' '[:lower:]' | sed 's/[[:space:]_-]/./g')
  [ "$etype" = "provider.transport" ] || return 1
  [ -n "$sid" ] || return 1
  at=$(date -u -d "$at" +%s 2>/dev/null || true)
  [ -n "$at" ] || at=$(egress_now)
  # `tail -F` starts at line 1 on a fresh run; retries from before this egress
  # was selected are history, not evidence (the quota path has the same rule).
  if [ "$selected_at" -gt 0 ] && [ "$at" -lt "$selected_at" ]; then
    log "provider wall line predates selection (at=$at selected=$selected_at); ignoring"
    return 0
  fi
  # A repaint/rotation can replay the same hook line; the event ts plus the
  # session/attempt identifies the attempt, so it can never arm the window twice.
  key="${sid}|${attempt}|${at}"
  [ -z "${wall_seen[$key]:-}" ] || return 0
  wall_seen[$key]=1
  wall_seen_count=$((wall_seen_count + 1))
  if [ "$wall_seen_count" -gt 256 ]; then
    wall_seen=()
    wall_seen[$key]=1
    wall_seen_count=1
  fi

  if [ "$provider" = "opencode" ]; then
    if [ "$wall_last_at" -gt 0 ] && [ "$wall_last_up" = "$CUR_UP" ] \
       && [ "$at" -lt "$wall_last_at" ]; then
      log "provider wall out of order (at=$at last=$wall_last_at upstream=$CUR_UP); ignoring"
      return 0
    fi
    if [ "$wall_last_at" -gt 0 ] && [ "$wall_last_up" = "$CUR_UP" ]; then
      delta=$((at - wall_last_at))
      if [ "$delta" -ge 0 ] && [ "$delta" -le "$WALL_WINDOW_SECONDS" ]; then
        req="$EGRESS_STATE_DIR/hot-switch.request"
        tmp="$req.tmp.$$"
        now_ms=$(date +%s%3N)
        if ! { printf '{"at":%s,"reason":"provider-transport"}\n' "$now_ms" > "$tmp" 2>/dev/null \
               && mv -f "$tmp" "$req" 2>/dev/null; }; then
          rm -f "$tmp" 2>/dev/null || true
          log "provider wall switch: failed to write $req"
        fi
        log "provider wall twice within ${WALL_WINDOW_SECONDS}s on the selected egress (upstream=$CUR_UP, sid=$sid, attempt=${attempt:-?}, delta=${delta}s); requesting an in-run egress switch (the supervisor's rotation bumps the gateway epoch, closing live tunnels)"
        stop_run "provider.transport wall twice within ${WALL_WINDOW_SECONDS}s on the selected egress (upstream=$CUR_UP); stopping OpenCode so the supervisor can hot-switch the egress"
        return 0
      fi
    fi
    wall_last_at=$at
    wall_last_up="$CUR_UP"
    log "provider wall #1 within the switch window (upstream=$CUR_UP, sid=$sid, attempt=${attempt:-?}); waiting for a second within ${WALL_WINDOW_SECONDS}s"
    return 0
  fi

  case "$provider" in
    opencode-x*)
      lane="${provider#opencode-x}"
      case "$lane" in ''|*[!0-9]*) return 0 ;; esac
      up=$(head -n 1 "$EGRESS_STATE_DIR/slots/$lane/upstream" 2>/dev/null || true)
      if [ -z "$up" ]; then
        log "provider wall on lane=$lane has no slot upstream; cannot rotate that gateway (sid=$sid)"
        return 0
      fi
      if [ -n "${wall_lane_last_at[$lane]:-}" ] && [ "${wall_lane_last_up[$lane]:-}" = "$up" ] \
         && [ "$at" -lt "${wall_lane_last_at[$lane]}" ]; then
        log "provider wall on lane=$lane out of order (at=$at last=${wall_lane_last_at[$lane]} upstream=$up); ignoring"
        return 0
      fi
      if [ -n "${wall_lane_last_at[$lane]:-}" ] && [ "${wall_lane_last_up[$lane]:-}" = "$up" ]; then
        delta=$((at - ${wall_lane_last_at[$lane]}))
        if [ "$delta" -ge 0 ] && [ "$delta" -le "$WALL_WINDOW_SECONDS" ]; then
          dir="$HOME/.config/opencode/exit-lane-requests"
          mkdir -p "$dir" 2>/dev/null || true
          req="$dir/lane-$lane.json"
          if [ -f "$req" ]; then
            mode=$(jq -r '.mode // ""' "$req" 2>/dev/null || true)
            from=$(jq -r '.from // ""' "$req" 2>/dev/null || true)
            if [ "$mode" = "rotate" ] && [ "$from" = "$up" ]; then
              log "provider wall switch: lane=$lane already has a rotate request for upstream=$up"
              return 0
            fi
          fi
          now_ms=$(date +%s%3N)
          tmp="$req.tmp.$$"
          if jq -n --argjson v 1 --arg mode rotate --argjson lane "$lane" \
                --arg provider "$provider" --arg from "$up" --arg sid "$sid" \
                --argjson at "$now_ms" \
                '{v:$v,mode:$mode,lane:$lane,provider:$provider,from:$from,sid:$sid,at:$at}' \
                > "$tmp" 2>/dev/null && mv -f "$tmp" "$req" 2>/dev/null; then
            log "provider wall twice within ${WALL_WINDOW_SECONDS}s on lane=$lane (upstream=$up, sid=$sid, attempt=${attempt:-?}, delta=${delta}s); requested a lane-gateway rotation (slots/$lane/upstream is read per request)"
          else
            rm -f "$tmp" 2>/dev/null || true
            log "provider wall switch: failed to write lane rotation request for lane=$lane"
          fi
          return 0
        fi
      fi
      wall_lane_last_at[$lane]=$at
      wall_lane_last_up[$lane]=$up
      log "provider wall #1 on lane=$lane within the switch window (upstream=$up, sid=$sid, attempt=${attempt:-?}); waiting for a second within ${WALL_WINDOW_SECONDS}s"
      ;;
    *)
      log "provider wall on unattributed provider='${provider:-?}' (sid=$sid); no gateway to rotate"
      ;;
  esac
  return 0
}

# R2634 (operator: "在429后重新检测为200后使用fork修改当前机器人会话ID"):
# the watcher cannot fork by itself (the host API belongs to the plugin process).
# It writes one request file per kept-round probe; the bridge instance that owns
# the session claims it with an atomic rename and performs the fork. Default on;
# FORK_ON_QUOTA_200=0 disables both writing and handling.
write_quota_fork_request() {
  local sid="$1" msg_at="$2" dir ts file tmp
  if [ "${FORK_ON_QUOTA_200:-1}" = "0" ]; then
    log "quota fork disabled (FORK_ON_QUOTA_200=0)"
    return 0
  fi
  if ! printf '%s' "$sid" | grep -Eq '^ses_[A-Za-z0-9_-]+$'; then
    log "quota fork skipped: quota line has no valid session= (cannot identify the bot session)"
    return 0
  fi
  dir="${QUOTA_FORK_DIR:-/tmp/opencode/quota-fork-requests}"
  if ! mkdir -p "$dir" 2>/dev/null; then
    log "quota fork request dir unavailable: $dir"
    return 0
  fi
  ts=$(date +%s%3N)
  file="$dir/${ts}-${sid}-$$.json"
  tmp="$file.tmp"
  if jq -n \
      --argjson ts "$ts" \
      --arg sid "$sid" \
      --arg msg_at "${msg_at:-?}" \
      --arg upstream "$CUR_UP" \
      --arg egress "${selected_egress:-}" \
      --arg run "${GITHUB_RUN_ID:-}" \
      --arg reason "quota-probe-200" \
      '{ts:$ts,sid:$sid,msg_at:$msg_at,upstream:$upstream,egress:$egress,run:$run,reason:$reason}' > "$tmp" 2>/dev/null; then
    if mv -f "$tmp" "$file" 2>/dev/null; then
      log "quota fork request written (sid=$sid, file=$(basename "$file"), dir=$dir)"
      return 0
    fi
    rm -f "$tmp" 2>/dev/null || true
    log "quota fork request rename FAILED (sid=$sid, dir=$dir)"
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  log "quota fork request write FAILED (sid=$sid, dir=$dir)"
  return 0
}

# R2629 (operator: "如果探测为200就不停止本轮"): before ending the round on the
# first verified quota 429, re-probe the CURRENT egress with one real zengate
# request. Only a 200 keeps the round alive; quota/transport/disabled/timeout
# keep the old stop behavior. A 200 spends one free message, and the next real
# turn may still 429 (R2619); that is the operator's accepted trade-off.
quota_probe_keeps_round() {
  local msg_at="$1" sid="${2:-}" meta rc
  if [ "${EGRESS_QUOTA_PROBE:-1}" = "0" ]; then
    log "quota probe disabled (EGRESS_QUOTA_PROBE=0); stopping this round"
    return 1
  fi
  meta="$EGRESS_STATE_DIR/quota-probe.meta"
  log "quota 429: re-probing current egress before stop (upstream=$CUR_UP, msg_at=${msg_at:-?}, session=${sid:-?})"
  EGRESS_STATE_DIR="$EGRESS_STATE_DIR" \
    EGRESS_QUOTA_PROBE_META="$meta" \
    timeout 90 bash "$SCRIPT_DIR/egress-quota-probe.sh" >> "$WATCH_LOG" 2>&1
  rc=$?
  case "$rc" in
    0)
      printf 'action=kept-round\n' >> "$meta" 2>/dev/null || true
      log "quota probe: current egress returned 200; keeping this round alive (upstream=$CUR_UP, msg_at=${msg_at:-?}, session=${sid:-?})"
      write_quota_fork_request "$sid" "$msg_at"
      return 0
      ;;
    1)
      log "quota probe: current egress still returns quota 429; stopping this round"
      ;;
    *)
      log "quota probe: inconclusive or disabled (rc=$rc); stopping this round"
      ;;
  esac
  return 1
}

# record_quota <line> [retry_after] [msg_at]
# R2620 (operator: "改为出现一个429就重启吧"): the first verified quota 429 ends
# the round. Dedupe by the error message timestamp, not wall-clock: retries of
# the same failed message share msg_at, so one provider failure cannot produce
# several stops. A healthy turn resets the streak.
# R2629: before the stop, re-probe the current egress; a 200 keeps the round.
# R2806: auto-continue no longer retries a this-run quota 429 in-run, so this
# watcher is the normal end-of-round path. The plugin has a bounded fallback
# (AC_QUOTA_RESTART_GRACE_MS, default 180s) if the watcher misses the line; it
# still goes through the same workflow relay.
record_quota() {
  local line="$1" retry_after="${2:-?}" msg_at="${3:-}" now reset_at="" sid=""
  now=$(egress_now)
  # R2634: the structured auto-continue line carries `session=ses_...`; keep it so
  # the 200 branch can ask the owning bot to fork exactly that conversation.
  sid=$(printf '%s' "$line" | sed -nE 's/.*session=(ses_[A-Za-z0-9_-]+).*/\1/p' | head -1)
  if [ -n "$msg_at" ] && [ "$msg_at" = "$quota_last_msg" ]; then
    log "duplicate quota 429 for the same message msg_at=$msg_at ignored (streak=$quota_streak/$QUOTA_LIMIT, upstream=$CUR_UP): ${line:0:200}"
    return 0
  fi
  quota_last_msg="$msg_at"
  quota_last_at=$now
  quota_streak=$((quota_streak + 1))
  # R2622: make the provider reset window explicit in the stop reason and TG
  # notice. The actual reset is relative to the 429, so now+retry_after is a
  # close lower bound (the line may be processed a few seconds later).
  if [ -n "$retry_after" ] && [ "$retry_after" != "?" ] \
     && [ "$retry_after" -gt 0 ] 2>/dev/null; then
    # R2685 (operator: "统一时间地区"): the reset hint is shown in the TG
    # round-end notice, so use the same Asia/Shanghai region as the bridge
    # cards instead of a bare UTC `Z` timestamp.
    reset_at=$(TZ="${TG_TZ:-Asia/Shanghai}" date -d "@$((now + retry_after))" '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || true)
  fi
  log "quota 429 detected (streak=$quota_streak/$QUOTA_LIMIT, upstream=$CUR_UP, retry_after=${retry_after}s${reset_at:+, reset_at=$reset_at})"
  if [ "$quota_streak" -ge "$QUOTA_LIMIT" ]; then
    # R2629: only a real 200 from the live current-egress probe keeps this
    # round alive. A healthy turn later resets the counters; if the retry keeps
    # failing, the plugin's bounded quota-restart fallback still ends the round.
    # R2634: the 200 branch also writes the fork request for this session.
    if quota_probe_keeps_round "$msg_at" "$sid"; then
      return 0
    fi
    # Keep `quota` in the reason: iterate.yml uses it to mark an egress-only
    # retry and relay a fresh run. Do NOT word it as three consecutive 429s;
    # that is the old pause-the-loop trigger.
    stop_run "quota 429 on the selected egress (upstream=$CUR_UP, retry_after=${retry_after}s${reset_at:+, reset_at=$reset_at}); ending this round on the first quota 429 so the next run restarts with a fresh egress"
  fi
}

# blacklist_selected <reason> [ttl-seconds]
# Persist the selected candidate for at least 6h (or the provider's Retry-After,
# whichever is longer). Direct keys include the runner egress
# IP so they never match a future runner, which is intended: the direct path is
# still allowed, but this exact exhausted IP must not be reused in this run.
blacklist_selected() {
  local reason="$1" ttl="${2:-21600}" key=""
  case "$CUR_UP" in
    relay:*) key="$CUR_UP" ;;
    http:*)  key="$CUR_UP" ;;
    direct)  key="direct:${selected_direct_ip:-unknown}" ;;
  esac
  if [ -z "$key" ]; then
    log "cannot blacklist selected egress: upstream=$CUR_UP has no candidate key"
    return 1
  fi
  if egress_bl_add "$key" "${selected_egress:-}" "$reason" "$ttl"; then
    log "blacklisted $key for ${ttl}s reason=$reason egress=${selected_egress:-?}"
  else
    log "warning: failed to persist blacklist entry for $key reason=$reason"
    return 1
  fi
}

# R3074: the run log is the OpenCode TUI. On resume it repaints the session's
# last screen, including an older `Provider request failed with HTTP 403` error
# card. The watcher tailed that repaint as if it were a fresh provider failure,
# blacklisted a healthy relay, and stopped the round in ~10s. Every run then
# resumed the same poisoned session and repeated the false positive, so the
# queued user message never reached the 120s hard-error recovery window.
# Confirm a 403 through the same local proxy before blacklisting.
# R3562: probe the inference endpoint itself (zero-message POST -> 400 when the
# exit is healthy). The old `/zen/v1/models` probe is path-scoped differently by
# Cloudflare: 2026-12-09 02:36 it stayed 200 while the inference path was
# edge-blocked, so real 403s were ignored as stale and no egress switch ran.
provider_auth_probe() {
  egress_auth_probe_code
}

# R3564: last-resort confirmation. R3074's stale-screen guard must not turn into
# a forever-blind spot: if the live probe is inconclusive (400/200/empty) while
# the session DB holds a REAL provider.auth 403 created after this watcher
# started, that row is fresh evidence and switching is still correct. DB rows
# keep the original event time, so a repaint of an older 403 cannot match.
# The query is index-bounded by time_created (~2ms on the 2.3GB live DB), so it
# runs per inconclusive line; a positive result stops the round immediately.
provider_auth_db_confirmed() {
  local now
  now=$(egress_now)
  egress_auth_db_confirmed \
    "${EGRESS_SESSION_DB:-$HOME/.local/share/opencode/opencode.db}" \
    "$WATCH_STARTED_AT" "$now" \
    "${EGRESS_AUTH_DB_WINDOW_SECONDS:-300}" \
    "${EGRESS_AUTH_DB_MIN:-1}"
}

# R3565: a 401 is a credential/key problem, not an exit block. Switching egress
# cannot fix it and blacklisting a healthy exit would only burn candidates, so
# say so explicitly (once per watcher) instead of leaving the operator with an
# unexplained silent 401 (operator question after R3562/R3563: "why did 401 not
# switch the exit?"). The round keeps running; if the host never recovers, the
# no-output watchdog ends it through the normal "no output" path.
provider_auth_credential_logged=0
handle_provider_auth_credential() {
  local line="$1" status=""
  [ "$provider_auth_credential_logged" = "1" ] && return 0
  provider_auth_credential_logged=1
  status=$(egress_auth_status_from_line "$line")
  log "provider credential rejected (HTTP ${status:-401}, upstream=$CUR_UP): not an egress block; switching exits cannot help, so the selected exit is NOT blacklisted and the round continues (check the provider credential): ${line:0:240}"
}

# R3072: Cloudflare `Edge IP Restricted` (HTTP 403, error 1034) is an
# egress-scoped hard block. Waiting cannot heal it, and the bridge's user-first
# rule otherwise deadlocks the queued user message (2026-11-29 04:33: the
# continuation session got 403 immediately; bot4 pinqueue stayed at 1 for 20m).
# Blacklist the selected candidate and end the round so the next run selects a
# fresh egress instead of spending the budget on a blocked exit.
provider_auth_stopped=0
handle_provider_auth_block() {
  local line="$1" probe_code=""
  [ "$provider_auth_stopped" = "1" ] && return 0
  if [ "${EGRESS_AUTH_CONFIRM:-1}" = "1" ] \
     && [ "${EGRESS_WATCH_SKIP_EGRESS_PROBE:-0}" != "1" ]; then
    probe_code=$(provider_auth_probe)
    if [ "$(egress_auth_probe_verdict "$probe_code")" != "blocked" ]; then
      if [ "${EGRESS_AUTH_DB_CONFIRM:-1}" = "1" ] && provider_auth_db_confirmed; then
        log "probe inconclusive (probe=${probe_code:-none}, upstream=$CUR_UP) but the session DB has a fresh provider.auth 403 created after this watcher started; treating it as a real edge block"
        probe_code="db-403"
      else
        log "ignoring 403 text without a live 403 probe (probe=${probe_code:-none}, upstream=$CUR_UP); stale TUI history or path-scoped healthy exit"
        return 0
      fi
    fi
  fi
  provider_auth_stopped=1
  log "provider auth/edge block detected (probe=${probe_code:-skipped}, upstream=$CUR_UP, selected_egress=${selected_egress:-?}): ${line:0:240}"
  blacklist_selected "provider-auth-403-edge-ip" 21600 || true
  # R3073: a direct 403 is evidence the whole runner ASN is blocked. Persist a
  # bounded marker so the next selector skips direct immediately instead of
  # spending a full round on another fresh (equally blocked) runner IP.
  case "$CUR_UP" in
    direct)
      if egress_mark_direct_edge_block 21600 "provider-auth-403-edge-ip"; then
        log "marked direct egress blocked for 21600s (provider auth 403)"
      else
        log "warning: failed to persist direct edge-block marker"
      fi
      ;;
  esac
  # R3488: this is now a hot-switch reason too (run-opencode.sh rotates the
  # upstream and restarts only OpenCode). The stop text keeps the recognizable
  # "provider auth 403" shape; relay remains the fallback when the switch is
  # disabled, has no usable candidate, or exhausts its budget.
  stop_run "provider auth 403 / Cloudflare Edge IP Restricted on the selected egress (upstream=$CUR_UP); stopping OpenCode so the supervisor can hot-switch the egress (relay fallback if unavailable)"
}

# current_egress_ip: ask the same proxy the OpenCode process uses. The probe
# host must be a provider host: the local proxy only routes provider traffic
# through the selected upstream, so www.cloudflare.com would always report the
# runner's direct IP even when a relay is in use (R2567).
current_egress_ip() {
  if [ "${EGRESS_WATCH_SKIP_EGRESS_PROBE:-0}" = "1" ]; then
    echo "skipped"
    return 0
  fi
  curl -sS -m "${EGRESS_WATCH_TRACE_TIMEOUT:-8}" \
    -x "http://127.0.0.1:${EGRESS_LOCAL_PORT}" \
    "$EGRESS_TRACE_URL" 2>/dev/null \
    | sed -n 's/^ip=//p' | head -1
}

# R3324: the during-run drift check used to live inside `while IFS= read -r line`.
# With no new log lines (frozen host, silent provider, hot restart gap) that
# body never executes, so a rotated/silent-direct egress was never re-verified —
# the check could only prove itself while the same event loop that feeds the tail
# was alive. It now runs on its own timer in a background subshell. The decision
# logic is unchanged; only the trigger moved.
recheck_egress_path() {
  local cur
  cur=$(current_egress_ip 2>/dev/null || true)
  # R3591: `current_egress_ip` returns the sentinel "skipped" when the probe is
  # disabled (EGRESS_WATCH_SKIP_EGRESS_PROBE=1). That is not an address; treating
  # it as one blacklisted the candidate for 6h and ended the round. The probe
  # being unavailable is not evidence about the egress.
  [ "$cur" = "skipped" ] && cur=""
  if [ -n "$cur" ] && [ -n "$selected_direct_ip" ] && [ "$cur" = "$selected_direct_ip" ]; then
    log "CRITICAL: provider egress during run equals the runner direct IP ($cur); the selected $selected_kind upstream was bypassed"
    stop_run_no_progress "provider traffic bypassed the selected $selected_kind upstream during the run (provider_egress=$cur equals direct_ip); refusing silent direct"
  elif [ -n "$cur" ] && [ -n "$selected_egress" ] && [ "$cur" != "$selected_egress" ]; then
    log "CRITICAL: provider egress changed during run (selected=$selected_egress current=$cur); stopping and blacklisting the candidate"
    blacklist_selected "egress-rotation-during-run" 21600 || true
    stop_run_no_progress "selected $selected_kind upstream egress rotated during the run (selected=$selected_egress current=$cur); ending this round so the next run selects a fresh egress"
  else
    log "egress path recheck ok (kind=$selected_kind egress=${cur:-unreachable})"
  fi
}

# R2582 (operator rollback): direct is a supported production egress again.
# Do NOT stop the run just because upstream=direct. R2620: fresh runner IPs
# still hit the same free-quota wall, so do not assume a new IP means a new
# bucket; a quota 429 is handled uniformly for direct and relay.

# R2567 (operator priority): verify before the first turn that provider traffic
# really leaves through the selected upstream. A relay selection that reports
# the runner's own direct IP means the proxy bypassed the relay (silent direct);
# a different non-direct IP means the relay rotated its exit after selection —
# the known "preflight 200 but immediate 429" failure mode. Both cases end the
# round instead of spending the remaining budget on an unverified path.
provider_egress=""
if [ "${EGRESS_WATCH_SKIP_EGRESS_PROBE:-0}" != "1" ]; then
  provider_egress=$(current_egress_ip 2>/dev/null || true)
fi
log "egress path check kind=${selected_kind:-?} upstream=$CUR_UP selected_egress=${selected_egress:-?} provider_egress=${provider_egress:-unreachable} direct_ip=${selected_direct_ip:-?}"
case "$selected_kind" in
  relay|http)
    if [ -n "$provider_egress" ] && [ -n "$selected_direct_ip" ] \
       && [ "$provider_egress" = "$selected_direct_ip" ]; then
      log "CRITICAL: provider egress equals the runner direct IP ($provider_egress); the selected $selected_kind upstream was bypassed — no silent direct allowed"
      stop_run "provider traffic bypassed the selected $selected_kind upstream (provider_egress=$provider_egress equals direct_ip); refusing silent direct"
    elif [ -n "$provider_egress" ] && [ -n "$selected_egress" ] \
         && [ "$provider_egress" != "$selected_egress" ]; then
      log "CRITICAL: provider egress rotated after selection (selected=$selected_egress provider=$provider_egress); blacklisting candidate for 21600s"
      blacklist_selected "egress-rotation-before-run" 21600 || true
      stop_run "selected $selected_kind upstream egress rotated before the first turn (selected=$selected_egress provider=$provider_egress); ending this round so the next run selects a fresh egress"
    fi
    ;;
  direct)
    if [ -n "$provider_egress" ] && [ -n "$selected_direct_ip" ] \
       && [ "$provider_egress" != "$selected_direct_ip" ]; then
      log "warning: direct egress changed after selection (selected=$selected_direct_ip provider=$provider_egress); keeping the run"
    fi
    ;;
esac

# handle_quota <line>
handle_quota() {
  local line="$1" now err_up err_at msg_at msg_at_epoch retry_after ttl cur_egress sid user_initiated continuation
  now=$(egress_now)
  # R2795: a real user turn's 429 is not a stale synthetic prompt. The plugin
  # emits this flag; only `true` bypasses the stopped-Bot ignore gate below.
  user_initiated=$(printf '%s' "$line" | sed -nE 's/.*user_initiated=(true|false).*/\1/p' | head -1)
  # R2886: a rollover continuation / CI recovery prompt is synthetic, but it is
  # the work currently in flight. Ignoring its 429 leaves the whole round stuck
  # until the operator sends a real message (2026-11-21 10:44→10:56, bot5+bot6).
  continuation=$(printf '%s' "$line" | sed -nE 's/.*continuation=(true|false).*/\1/p' | head -1)

  # R2566 (operator priority: still widespread 429 after a 200 preflight):
  # only the structured quota line emitted by auto-continue is evidence. Other
  # plugin lines also contain the error name (`eval ... error=provider.free-limit
  # -> RECOVER`, tg-bridge error cards), and treating them as quota made three
  # fresh relays look exhausted at ~63s in R2565. Require the explicit source
  # marker plus positive this_run=true; unverifiable lines are ignored.
  if ! printf '%s' "$line" | grep -q 'src=auto-continue'; then
    log "quota-like line without src=auto-continue; ignoring for stop/blacklist: ${line:0:220}"
    return 0
  fi
  if ! printf '%s' "$line" | grep -q 'this_run=true'; then
    log "stale/unattributed quota line (this_run!=true); ignoring"
    return 0
  fi
  # R3770: a 429 on an extra provider lane (`opencode-xN`) proves only that
  # lane's upstream is exhausted. The canonical 8089 egress (provider
  # `opencode`) may still be healthy; treating this as canonical quota would
  # blacklist a good exit and kill the remote-repair channel. The operator can
  # switch a session back with `/exit 0`; alias lanes are excluded here.
  # R3872: the plugin log line is comma-separated, so `provider_id=opencode-x12,`
  # is the real shape. Excluding the comma keeps the alias-lane guard matching
  # instead of treating the lane 429 as canonical egress evidence.
  err_provider=$(printf '%s' "$line" | sed -nE 's/.*provider_id=([^ ,)]+).*/\1/p' | head -1)
  if printf '%s' "$err_provider" | grep -qE '^opencode-x[0-9]+$'; then
    log "quota 429 on extra exit provider=$err_provider; not canonical egress evidence; ignoring for stop/blacklist"
    return 0
  fi
  msg_at=$(printf '%s' "$line" | sed -nE 's/.*msg_at=([^ ,)]+).*/\1/p' | head -1)
  if [ -z "$msg_at" ] || [ "$msg_at" = "?" ]; then
    # No timestamp means we cannot prove the error belongs to this run. The
    # plugin's bounded quota-restart fallback still ends a genuinely bad round.
    log "quota line has no parseable msg_at; ignoring for stop/blacklist"
    return 0
  fi
  msg_at_epoch=$(date -u -d "$msg_at" +%s 2>/dev/null || true)
  if [ -z "$msg_at_epoch" ] || [ "$selected_at" -le 0 ]; then
    log "quota line unverifiable (msg_at=$msg_at epoch=${msg_at_epoch:-?} selected_at=$selected_at); ignoring for stop/blacklist"
    return 0
  fi
  if [ "$msg_at_epoch" -lt "$selected_at" ]; then
    log "stale quota line msg_at=$msg_at predates selection (selected=$selected_at); ignoring"
    return 0
  fi

  # Delayed lines from an upstream other than the one this run selected are
  # not evidence about the current egress.
  err_up=$(printf '%s' "$line" | sed -nE 's/.*upstream=([^ )]+).*/\1/p' | head -1)
  if [ -n "$err_up" ] && [ "$CUR_UP" != "?" ] && [ "$err_up" != "$CUR_UP" ]; then
    log "stale quota line from upstream=$err_up (current=$CUR_UP); ignoring"
    return 0
  fi
  if [ "$selected_at" -gt 0 ]; then
    err_at=$(line_epoch "$line" || true)
    if [ -n "$err_at" ] && [ "$err_at" -lt "$selected_at" ]; then
      log "stale quota line predates selection (line_ts=$err_at, selected=$selected_at); ignoring"
      return 0
    fi
  fi

  # R2785/R2795: an explicitly stopped/halted Bot can still have a stale
  # synthetic prompt in flight (e.g. quota-tail recovery from an older build).
  # Its 429 is not evidence that the selected egress is exhausted for the active
  # Bots, so ignore it before blacklisting/stopping. But a **real user message**
  # that hit 429 while the loop was stopped is different: the operator is
  # waiting for that answer, and silently ignoring it forces a manual /rollover
  # plus a manual CI cancel (2026-11-18 bot6 incident). The plugin marks those
  # turns `user_initiated=true`; only synthetic/restored turns keep R2785.
  # R2886: the same applies to an **active continuation** turn (rollover seed
  # `阅读（…）对话历史` or CI recovery `CI 在上一回合…`). It is synthetic, but it
  # is the work currently in flight; ignoring it made both bots idle for 10+ min.
  sid=$(printf '%s' "$line" | sed -nE 's/.*session=(ses_[A-Za-z0-9_-]+).*/\1/p' | head -1)
  if [ "$user_initiated" != "true" ] && [ "$continuation" != "true" ] && [ -n "$sid" ] && sid_owner_stopped "$sid"; then
    # R2800: the one exception is a rollover-created successor whose seed prompt
    # is the turn that just 429'd. R2785 would ignore it because the Bot is
    # stopped, so this round would never end, no successor run would start, and
    # Option C would never get to perform the one-shot retry (2026-11-18
    # 09:16→09:44 dead successor). attempts>=1 / stale seeds / ⏹ halted are
    # still ignored by sid_owner_seed_pending, so this cannot loop.
    if sid_owner_seed_pending "$sid" "$((msg_at_epoch * 1000))"; then
      log "quota 429 from stopped Bot session $sid but its rollover seed successor is unrecovered; ending this round so the next run retries once"
    else
      log "quota 429 from stopped/halted Bot session $sid (user_initiated=${user_initiated:-unknown}, continuation=${continuation:-unknown}); ignoring for stop/blacklist (synthetic/restored turn, active Bots keep running)"
      return 0
    fi
  fi
  if [ "$user_initiated" = "true" ] && [ -n "$sid" ]; then
    log "quota 429 from a real user turn on stopped/halted Bot session $sid; not ignoring (operator is waiting; end this round and switch)"
  elif [ "$continuation" = "true" ] && [ -n "$sid" ]; then
    log "quota 429 from an active continuation turn on stopped/halted Bot session $sid; not ignoring (rollover/recovery in flight; end this round and switch)"
  fi

  # R2620 (operator: "改为出现一个429就重启吧"): a candidate that passed the
  # preflight but hits free quota is exhausted. Blacklist it for at least 6h (or
  # the provider's Retry-After, whichever is longer), then record the 429; the
  # first verified 429 ends the round and the relay starts a fresh run. R2565:
  # the observed Retry-After was ~12.9-23h; honoring it avoids retrying the same
  # exit before its bucket resets.
  retry_after=$(printf '%s' "$line" | sed -nE 's/.*retry_after_s=([0-9]+).*/\1/p' | head -1)
  ttl=21600
  if [ -n "$retry_after" ] && [ "$retry_after" -gt "$ttl" ] 2>/dev/null; then ttl="$retry_after"; fi
  if [ "$selected_at" -gt 0 ]; then
    if [ "$healthy_turn_seen" = "1" ]; then
      log "quota 429 after a healthy turn (upstream=$CUR_UP, selected_egress=${selected_egress:-?}, retry_after=${retry_after:-?}s, msg_at=$msg_at); blacklisting for ${ttl}s; probing current egress before stop"
      blacklist_selected "quota-after-healthy-window" "$ttl" || true
    else
      cur_egress=$(current_egress_ip || true)
      [ -n "$cur_egress" ] || cur_egress="?"
      if [ "$selected_preflight" = "path" ]; then
        # R2619/R2622: path mode sends no inference message, so there was no
        # quota 200 to contradict. The first real turn is the quota test; this
        # 429 is the expected result on an already-exhausted exit. Judge by
        # "no healthy turn yet", not by a 120s wall-clock window: a slow first
        # turn is still the pre-healthy-turn case.
        log "path-only preflight made no quota claim; quota 429 arrived before any healthy turn after $((now - selected_at))s (upstream=$CUR_UP, selected_egress=${selected_egress:-?}, current_egress=$cur_egress, retry_after=${retry_after:-?}s, msg_at=$msg_at); blacklisting for ${ttl}s; probing current egress before stop"
      else
        log "selected egress answered 200 in preflight but quota 429 arrived before any healthy turn after $((now - selected_at))s (upstream=$CUR_UP, selected_egress=${selected_egress:-?}, current_egress=$cur_egress, retry_after=${retry_after:-?}s, msg_at=$msg_at); blacklisting for ${ttl}s; probing current egress before stop"
      fi
      if [ "$cur_egress" != "?" ] && [ "$cur_egress" != "skipped" ] \
         && [ -n "$selected_egress" ] && [ "$cur_egress" != "$selected_egress" ]; then
        log "warning: relay egress rotated after selection (selected=$selected_egress current=$cur_egress); quota was hit on the current exit but the candidate entry stayed the same"
      fi
      if [ "$selected_preflight" = "path" ]; then
        blacklist_selected "quota-after-path-check" "$ttl" || true
      else
        blacklist_selected "quota-after-preflight-200" "$ttl" || true
      fi
    fi
  else
    log "quota 429 detected (upstream=$CUR_UP, retry_after=${retry_after:-?}s)"
    # No selection timestamp (legacy state): still stop, but do not guess which
    # candidate to blacklist.
  fi
  record_quota "$line" "${retry_after:-?}" "$msg_at"
}

# R2578 (operator: "200 后仍 429"): the startup check only proves the first
# minute. A relay can rotate its exit (or silently bypass to the runner IP)
# after the first provider turn. Re-check through the same local proxy every
# EGRESS_WATCH_RECHECK_SECONDS (default 300s); a changed/leaked egress stops the
# round and blacklists the candidate, so the next run selects a fresh relay.
# R3324: this is driven by its own timer, not by incoming log lines (see the
# background loop below), so a silent host cannot hide a rotated egress.
RECHECK_SECONDS="${EGRESS_WATCH_RECHECK_SECONDS:-300}"

# R2884: a hot restart must not replay the previous attempt's quota lines.
# The default keeps the historical from-start behavior; the hot supervisor sets
# EGRESS_WATCH_TAIL_FROM_END=1 so the new watcher starts at EOF.
TAIL_ARGS=(-q -n +1 -F)
if [ "${EGRESS_WATCH_TAIL_FROM_END:-0}" = "1" ]; then
  TAIL_ARGS=(-q -n 0 -F)
fi

# R3088: the no-progress probe runs beside the tail loop. It cannot live inside
# `while read` because a frozen host produces no lines at all, so the loop would
# block forever. The probe writes the same stop marker as quota/egress stops;
# run-opencode.sh then ends the round through the normal relay path.
if [ "${NO_PROGRESS_STOP_SECONDS:-0}" -gt 0 ] 2>/dev/null && [ -x "$NO_PROGRESS_CHECK" ]; then
  (
    while :; do
      sleep "$NO_PROGRESS_POLL_SECONDS"
      [ -f "$STOP_FILE" ] && exit 0
      verdict=$(timeout 15 bash "$NO_PROGRESS_CHECK" "$OPENCODE_DB" "$NO_PROGRESS_STOP_SECONDS" 2>/dev/null || true)
      case "$verdict" in
        stop\ *)
          log "no-progress watchdog: $verdict"
          stop_run_no_progress "no host progress for ${NO_PROGRESS_STOP_SECONDS}s while a turn is active (${verdict#stop }); ending this round so the next run restarts"
          exit 0
          ;;
        ok\ *) : ;;
        *) log "no-progress watchdog: check failed (${verdict:-empty}); keeping the round" ;;
      esac
    done
  ) &
  NO_PROGRESS_PID=$!
  log "no-progress watchdog: enabled (threshold=${NO_PROGRESS_STOP_SECONDS}s, poll=${NO_PROGRESS_POLL_SECONDS}s, db=$OPENCODE_DB)"
else
  log "no-progress watchdog: disabled (threshold=${NO_PROGRESS_STOP_SECONDS}, check=$NO_PROGRESS_CHECK)"
fi

# R3324: the during-run path recheck must not depend on log lines. A frozen or
# silent host produces none, so the old in-loop check could never run; the probe
# below is the independent timer that closes that gap. It uses the same stop
# sequence as the no-progress watchdog (marker + drain + reap host) and exits on
# its own once the marker exists.
if [ "${EGRESS_WATCH_SKIP_EGRESS_PROBE:-0}" != "1" ] \
   && { [ "$selected_kind" = "relay" ] || [ "$selected_kind" = "http" ]; } \
   && [ "${RECHECK_SECONDS:-0}" -gt 0 ] 2>/dev/null; then
  (
    while :; do
      sleep "$RECHECK_SECONDS"
      [ -f "$STOP_FILE" ] && exit 0
      recheck_egress_path
      [ -f "$STOP_FILE" ] && exit 0
    done
  ) &
  PATH_RECHECK_PID=$!
  log "path recheck watchdog: enabled (every ${RECHECK_SECONDS}s, independent of log lines)"
else
  log "path recheck watchdog: disabled (skip_probe=${EGRESS_WATCH_SKIP_EGRESS_PROBE:-0}, kind=${selected_kind:-?}, every=${RECHECK_SECONDS:-0}s)"
fi

# R3324: second, DB-independent silence probe. no-progress-check.sh cannot fire
# without a readable DB or an active turn; this one stops only when every file
# the host writes has been silent for a full threshold. Fail-open by design.
if [ "${NO_OUTPUT_STOP_SECONDS:-0}" -gt 0 ] 2>/dev/null && [ -x "$NO_OUTPUT_CHECK" ]; then
  (
    while :; do
      sleep "$NO_OUTPUT_POLL_SECONDS"
      [ -f "$STOP_FILE" ] && exit 0
      now=$(egress_now)
      # Do not judge a file that was already stale before this watcher started:
      # a hot switch reuses the old tap file and must get a full fresh window.
      [ $((now - WATCH_STARTED_AT)) -ge "$NO_OUTPUT_STOP_SECONDS" ] || continue
      verdict=$(timeout 15 bash "$NO_OUTPUT_CHECK" "$NO_OUTPUT_STOP_SECONDS" "$now" "$PLUGIN_LOG" "$PROXY_LOG" "$LOG" 2>/dev/null || true)
      case "$verdict" in
        stop\ *)
          # R3848: write STOP_FILE before any log line. On 2026-12-14 the
          # plugin event loop and watch.log both stopped at 07:09:40Z; a log
          # that wedges before the marker would reproduce the silent hang.
          stop_run_no_progress "no host output for ${NO_OUTPUT_STOP_SECONDS}s (${verdict#stop }); ending this round so the next run restarts"
          exit 0
          ;;
        ok\ *) : ;;
        *) log "no-output watchdog: check failed (${verdict:-empty}); keeping the round" ;;
      esac
    done
  ) &
  NO_OUTPUT_PID=$!
  log "no-output watchdog: enabled (threshold=${NO_OUTPUT_STOP_SECONDS}s, poll=${NO_OUTPUT_POLL_SECONDS}s, files=$PLUGIN_LOG,$PROXY_LOG,$LOG)"
else
  log "no-output watchdog: disabled (threshold=${NO_OUTPUT_STOP_SECONDS}, check=$NO_OUTPUT_CHECK, plugin_log=$PLUGIN_LOG)"
fi

# R3849: idle-session watchdog. Unlike no-output, a healthy host still writes
# heartbeats while every bot session is finished, so the probes above never
# fire. This timer starts on the first observation with no active bot session
# and ends the round after CI_IDLE_STOP_SECONDS of continuous idleness; the
# failure_guard pauses the loop so a successor does not idle for another window.
# Fail-open: a missing probe or unreadable bot state is "active".
rm -f "$IDLE_STATE" 2>/dev/null || true
if [ "${CI_IDLE_STOP_SECONDS:-0}" -gt 0 ] 2>/dev/null \
   && [ -x "$IDLE_CHECK" ] && [ -x "${SCRIPT_DIR}/bot-sessions-active.sh" ]; then
  (
    while :; do
      sleep "$CI_IDLE_POLL_SECONDS"
      [ -f "$STOP_FILE" ] && exit 0
      verdict=$(timeout 45 bash "$IDLE_CHECK" "$IDLE_STATE" "$CI_IDLE_STOP_SECONDS" 2>/dev/null || true)
      case "$verdict" in
        stop\ *)
          log "idle watchdog: ${verdict} (no active bot session for ${CI_IDLE_STOP_SECONDS}s)"
          stop_run_no_progress "idle timeout: no active bot session for ${CI_IDLE_STOP_SECONDS}s (${verdict#stop }); ending this round and pausing the loop"
          exit 0
          ;;
        active*|idle*) : ;;
        *) log "idle watchdog: check failed (${verdict:-empty}); keeping the round" ;;
      esac
    done
  ) &
  IDLE_PID=$!
  log "idle watchdog: enabled (threshold=${CI_IDLE_STOP_SECONDS}s, poll=${CI_IDLE_POLL_SECONDS}s, check=$IDLE_CHECK)"
else
  log "idle watchdog: disabled (threshold=${CI_IDLE_STOP_SECONDS}, check=$IDLE_CHECK)"
fi

while IFS= read -r line; do
  # R3801: wall evidence before the generic quota/auth matchers, so an upstream
  # body that happens to contain "free usage limit" cannot turn a transport wall
  # into a quota stop. The check is a normal `if`, not a `case` arm: every
  # non-wall retry-probe line (free-limit, aborted, the hook banner) must still
  # reach the existing matchers below.
  if [ "${line#*\[retry-probe\]}" != "$line" ] && handle_provider_wall "$line"; then
    continue
  fi
  case "$line" in
    *"Provider request failed with HTTP 401"*|*"provider.auth"*'"status":401'*|*"provider.auth"*'"status": 401'*)
      handle_provider_auth_credential "$line"
      ;;
    *"Edge IP Restricted"*|*"error code: 1034"*|*"Provider request failed with HTTP 403"*)
      handle_provider_auth_block "$line"
      ;;
    *"Free usage limit reached"*|*"FreeUsageLimitError"*|*"free usage limit reached"*|*"provider.free-limit"*)
      handle_quota "$line"
      ;;
    *"auto-continue: healthy turn"*)
      # R2536: only a real healthy turn proves the selected egress works. The
      # injection action itself is not evidence. R2562: reset every consecutive
      # failure counter here; otherwise non-consecutive failures across healthy
      # turns accumulate to 3 and stop a healthy round (same class as R2559).
      # R2622: this flag drives the quota diagnostic wording, so a slow first
      # turn is never mislabelled as quota-after-healthy-window.
      if [ "$healthy_turn_seen" != "1" ]; then
        log "healthy turn observed; quota 429 from now on is after-healthy"
      fi
      healthy_turn_seen=1
      if [ "$fail_streak" -ne 0 ] || [ "$last_fail_at" -ne 0 ] \
         || [ "$quota_streak" -ne 0 ] || [ "$quota_last_at" -ne 0 ]; then
        log "healthy turn; reset consecutive counters (was transport=$fail_streak/$FAIL_LIMIT quota=$quota_streak/$QUOTA_LIMIT)"
        fail_streak=0
        last_fail_at=0
        quota_streak=0
        quota_last_at=0
        quota_last_msg=""
      fi
      ;;
    *idle_timeout*)
      log "provider tunnel idle timeout detected: ${line:0:240}"
      record_failure transport "$line"
      ;;
    *"error target="*opencode.ai*)
      log "provider transport error detected: ${line:0:240}"
      record_failure transport "$line"
      ;;
    *"connect "*"target="*opencode.ai*"upstream="*)
      # Diagnostic only. A TCP tunnel does not prove the inference request will
      # succeed (quota is evaluated at the provider), so do not reset the
      # failure streak here; only a healthy turn does that.
      log "provider connection established (diagnostic, upstream=$CUR_UP)"
      ;;
    *"close "*"target="*opencode.ai*"upstream="*)
      # R2594 (D8): byte accounting proves whether the tunnel carried a real
      # turn (100k+ prompt tokens, hundreds of KB) or only a small probe. This
      # is the direct answer to "did the endpoint really use the proxy exit?".
      log "provider tunnel closed (${line:0:220})"
      ;;
  esac
done < <(tail "${TAIL_ARGS[@]}" -- "$PROXY_LOG" "$PLUGIN_LOG" "$LOG" 2>/dev/null)

log "watch end"
