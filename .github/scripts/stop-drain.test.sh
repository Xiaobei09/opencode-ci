#!/usr/bin/env bash
# R3586: dynamic regression for the stop-drain gate in `egress-watch.sh`.
#
# R2684: when a round is stopped, the watcher first gives the Telegram bridges a
# bounded window to push whatever is already queued, then kills the host. Two
# failure modes are expensive and silent:
#   - drain never ends (or ends early) -> the operator's last queued message is
#     lost, or the round hangs past its deadline waiting for a dead bot;
#   - a malformed/missing bridge state pins the wait until the timeout on every
#     stop, adding STOP_DRAIN_MAX seconds to every round that stops.
#
# The function has never been executed by a test: egress-auth-401 disables it
# (EGRESS_STOP_DRAIN_SECONDS=0) to keep its own runtime short. This test evals
# the real functions out of the script and drives them with fake bridge state,
# inside `timeout` so a regression cannot hang the suite.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WATCH="$HERE/egress-watch.sh"
. "$HERE/fixtures/tg.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/stop-drain.XXXXXX")"
trap 'rm -rf "$TD"' EXIT

# --- extract the real functions, fail loudly if the names move ---------------
pending_fn=$(sed -n '/^bridge_outbound_pending()/,/^}/p' "$WATCH")
drain_fn=$(sed -n '/^drain_before_stop()/,/^}/p' "$WATCH")
stop_fn=$(sed -n '/^stop_run_no_progress()/,/^}/p' "$WATCH")
ck "egress-watch defines bridge_outbound_pending" "$([ -n "$pending_fn" ] && echo 0 || echo 1)"
ck "egress-watch defines drain_before_stop" "$([ -n "$drain_fn" ] && echo 0 || echo 1)"
ck "egress-watch defines stop_run_no_progress" "$([ -n "$stop_fn" ] && echo 0 || echo 1)"
if [ -z "$pending_fn" ] || [ -z "$drain_fn" ] || [ -z "$stop_fn" ]; then
  echo "stop-drain: FAIL (functions missing)"
  exit 1
fi

LIB="$TD/lib.sh"
{
  printf 'egress_now() { date +%%s; }\n'
  printf 'log() { printf "%%s\\n" "$*" >> "$WATCH_LOG"; }\n'
  printf '%s\n' "$pending_fn"
  printf '%s\n' "$drain_fn"
} > "$LIB"

export HOME="$TD/home"
mkdir -p "$HOME/.config/opencode"
export WATCH_LOG="$TD/watch.log"

# A fresh bridge-state area + log for every case.
fixture() {
  rm -rf "$HOME/.config/opencode"; mkdir -p "$HOME/.config/opencode"
  : > "$WATCH_LOG"
}
pending() { timeout 10 bash -c '. "$1"; bridge_outbound_pending' _ "$LIB" 2>/dev/null; }

Q2='{"queue":[{"a":1},{"a":2}]}'
Q1='{"queue":[{"a":1}]}'
Q0='{"queue":[]}'

# --------------------------------------------------- pending count semantics
fixture
ck "no bridge state means nothing pending" "$([ "$(pending)" = 0 ] && echo 0 || echo 1)"

fixture
fx_tg_chat "$HOME/.config/opencode" - "$Q2"
ck "a single bridge queue is counted" "$([ "$(pending)" = 2 ] && echo 0 || echo 1)"

fixture
fx_tg_chat "$HOME/.config/opencode" - "$Q2"
fx_tg_chat "$HOME/.config/opencode" bot5 "$Q1"
fx_tg_chat "$HOME/.config/opencode" bot6 "$Q0"
ck "every bot state file contributes to the total" "$([ "$(pending)" = 3 ] && echo 0 || echo 1)"

fixture
fx_tg_chat "$HOME/.config/opencode" - 'not json at all'
ck "a malformed bridge state counts as zero" "$([ "$(pending)" = 0 ] && echo 0 || echo 1)"

fixture
fx_tg_chat "$HOME/.config/opencode" - '{"queue":"nope"}'
ck "a non-array queue counts as zero" "$([ "$(pending)" = 0 ] && echo 0 || echo 1)"

fixture
fx_tg_chat "$HOME/.config/opencode" other '{"queue":[{"a":1}]}'
fx_write "$HOME/.config/opencode/unrelated.json" 'junk'
ck "only tg-chats* files are read" "$([ "$(pending)" = 1 ] && echo 0 || echo 1)"

# R3848: a jq that wedges must not pin the stop path. The drain deadline is
# checked around this call, so an unbounded jq could keep the frozen host
# alive forever. The probe itself must return in < 8s (timeout 5 + slack).
mkdir -p "$TD/bin"
printf '#!/bin/sh\nsleep 60\n' > "$TD/bin/jq"
chmod +x "$TD/bin/jq"
fixture
fx_tg_chat "$HOME/.config/opencode" - "$Q2"
start=$(date +%s)
hung=$(PATH="$TD/bin:$PATH" timeout 10 bash -c '. "$1"; bridge_outbound_pending' _ "$LIB" 2>/dev/null)
elapsed=$(( $(date +%s) - start ))
ck "a wedged jq is bounded (got=${hung:-empty}, ${elapsed}s)" \
  "$([ "${hung:-x}" = 0 ] && [ "$elapsed" -lt 8 ] && echo 0 || echo 1)"

# R3848: the stop marker is written before log/drain. If `log` wedges, the
# supervisor still sees STOP_FILE and can end the frozen round.
STOP_FILE="$TD/stop-marker"
rm -f "$STOP_FILE"
mkfifo "$TD/hang.fifo"
(
  eval "$stop_fn"
  log() { read -r _ < "$TD/hang.fifo"; }
  drain_before_stop() { :; }
  kill_host() { :; }
  note_stuck_host() { :; }
  stop_run_no_progress "unit-test"
) >/dev/null 2>&1 &
stopper=$!
sleep 0.5
ck "the STOP marker lands before a wedged log" \
  "$([ -s "$STOP_FILE" ] && echo 0 || echo 1)"
kill -KILL "$stopper" 2>/dev/null || true
wait "$stopper" 2>/dev/null || true
rm -f "$STOP_FILE" "$TD/hang.fifo"

# ----------------------------------------------------------- drain behaviour
drain() { # env STOP_DRAIN_MAX/MIN/POLL prepared by caller; sets RC, ELAPSED, ELAPSED_MS
  local start end start_ns end_ns
  start=$(date +%s)
  start_ns=$(date +%s%N)
  timeout 20 bash -c '. "$1"; drain_before_stop' _ "$LIB" >/dev/null 2>&1
  RC=$?
  end=$(date +%s)
  end_ns=$(date +%s%N)
  ELAPSED=$(( end - start ))
  # R3686：MAX=0/非数字 MAX 在任何 sleep 之前返回；秒级 ELAPSED 仍可能因为
  # 起止跨秒而变成 1。即时性用毫秒判定，避免整点边界上的假红。
  ELAPSED_MS=$(( (end_ns - start_ns) / 1000000 ))
}

fixture
STOP_DRAIN_MAX=0
export STOP_DRAIN_MAX
drain
unset STOP_DRAIN_MAX
ck "MAX=0 disables the drain (returns immediately)" "$([ "$RC" -eq 0 ] && [ "$ELAPSED_MS" -lt 1000 ] && echo 0 || echo 1)"
ck "a disabled drain writes no log lines" "$([ ! -s "$WATCH_LOG" ] && echo 0 || echo 1)"

fixture
STOP_DRAIN_MAX=bogus
export STOP_DRAIN_MAX
drain
unset STOP_DRAIN_MAX
ck "a non-numeric MAX disables the drain instead of erroring" "$([ "$RC" -eq 0 ] && [ "$ELAPSED_MS" -lt 1000 ] && echo 0 || echo 1)"

# Empty queues: must wait at least MIN (bridges may still be flushing on poll)
# and then return without burning the full window.
fixture
STOP_DRAIN_MAX=5 STOP_DRAIN_MIN=1 STOP_DRAIN_POLL=0.1
export STOP_DRAIN_MAX STOP_DRAIN_MIN STOP_DRAIN_POLL
drain
unset STOP_DRAIN_MAX STOP_DRAIN_MIN STOP_DRAIN_POLL
ck "empty queues return rc 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "empty queues still honour the minimum wait" "$([ "$ELAPSED" -ge 1 ] && echo 0 || echo 1)"
ck "empty queues do not burn the full window" "$([ "$ELAPSED" -lt 5 ] && echo 0 || echo 1)"
ck "empty queues are logged as delivered" \
  "$(grep -q 'outbound queues empty after' "$WATCH_LOG" && echo 0 || echo 1)"
ck "the wait is announced with its bounds" \
  "$(grep -q 'waiting up to 5s (min 1s)' "$WATCH_LOG" && echo 0 || echo 1)"
ck "an empty drain is not reported as a timeout" \
  "$(! grep -q 'timeout after' "$WATCH_LOG" && echo 0 || echo 1)"

# Queue clears mid-wait: drain returns as soon as it is empty (after MIN).
fixture
fx_tg_chat "$HOME/.config/opencode" - '{"queue":[{"a":1},{"a":2}]}'
( sleep 0.5; fx_tg_chat "$HOME/.config/opencode" - '{"queue":[]}' ) &
flusher=$!
STOP_DRAIN_MAX=8 STOP_DRAIN_MIN=1 STOP_DRAIN_POLL=0.1
export STOP_DRAIN_MAX STOP_DRAIN_MIN STOP_DRAIN_POLL
drain
unset STOP_DRAIN_MAX STOP_DRAIN_MIN STOP_DRAIN_POLL
wait "$flusher" 2>/dev/null
ck "a queue that clears mid-wait returns rc 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "a queue that clears does not wait for the timeout" \
  "$([ "$ELAPSED" -lt 6 ] && echo 0 || echo 1)"
ck "the flushed queue is logged as delivered" \
  "$(grep -q 'outbound queues empty after' "$WATCH_LOG" && echo 0 || echo 1)"

# Queue never clears: drain must stop at MAX, name the pending count, and still
# let the stop proceed (rc 0) -- a stuck bridge can never block the stop.
fixture
fx_tg_chat "$HOME/.config/opencode" - '{"queue":[{"a":1},{"a":2},{"a":3}]}'
STOP_DRAIN_MAX=1 STOP_DRAIN_MIN=0 STOP_DRAIN_POLL=0.1
export STOP_DRAIN_MAX STOP_DRAIN_MIN STOP_DRAIN_POLL
drain
unset STOP_DRAIN_MAX STOP_DRAIN_MIN STOP_DRAIN_POLL
ck "an uncleared queue still returns rc 0 (never blocks the stop)" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "an uncleared queue stops at the maximum window" "$([ "$ELAPSED" -ge 1 ] && [ "$ELAPSED" -lt 15 ] && echo 0 || echo 1)"
ck "the timeout names how much is still queued" \
  "$(grep -q 'timeout after .*pending outbound=3' "$WATCH_LOG" && echo 0 || echo 1)"
ck "a timeout is not reported as delivered" \
  "$(! grep -q 'outbound queues empty' "$WATCH_LOG" && echo 0 || echo 1)"

# MAX below MIN: the window is a hard cap, so MAX wins.
fixture
STOP_DRAIN_MAX=1 STOP_DRAIN_MIN=30 STOP_DRAIN_POLL=0.1
export STOP_DRAIN_MAX STOP_DRAIN_MIN STOP_DRAIN_POLL
drain
unset STOP_DRAIN_MAX STOP_DRAIN_MIN STOP_DRAIN_POLL
ck "MAX caps the wait even when MIN is larger" "$([ "$RC" -eq 0 ] && [ "$ELAPSED" -lt 15 ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "stop-drain: PASS ($total checks)"; else echo "stop-drain: FAIL ($total checks)"; fi
exit "$fail"
