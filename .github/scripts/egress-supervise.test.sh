#!/usr/bin/env bash
# R3570: a watcher that dies mid-round must not leave the host running
# unmonitored.
#
# R2575 only proved the watcher survived its first second. After that, a crash
# (OOM, a masked `set -u` error, a killed subtree) silently disables every
# quota/403/no-progress stop while the logs still look normal, and the round
# burns its budget on a failing egress.
#
# Every legitimate watcher exit writes the stop marker BEFORE exiting, so
# "dead watcher + no marker" is unambiguous. `supervise_host` polls the host and
# reports `lost` exactly in that case; run-opencode then stops the host and
# keeps the round in the `failure` class (never "deadline", never "external
# kill"), so a successor run is not started as if the round ended healthily.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
RUN_OPENCODE="$HERE/run-opencode.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

tmp="$(mktemp -d)"
pids=""
cleanup() { [ -n "$pids" ] && kill -KILL $pids 2>/dev/null; rm -rf "$tmp"; }
trap cleanup EXIT

fn=$(sed -n '/^supervise_host()/,/^}/p' "$RUN_OPENCODE")
if [ -z "$fn" ]; then
  ck "run-opencode defines supervise_host" 1
  echo "egress-supervise: FAIL"; exit 1
fi
ck "run-opencode defines supervise_host" 0
eval "$fn"
export EGRESS_SUPERVISE_POLL=0.1

stopfile="$tmp/stop"

# --- dead watcher while the host is alive: lost monitoring -------------------
sleep 5 & host1=$!; pids="$host1"
sleep 0.1 & gone=$!; wait "$gone" 2>/dev/null
verdict=$(supervise_host "$host1" "$gone" "$stopfile")
ck "dead watcher with a running host is reported lost" \
  "$([ "$verdict" = "lost" ] && echo 0 || echo 1)"
kill -KILL "$host1" 2>/dev/null || true
wait "$host1" 2>/dev/null || true

# --- live watcher: a normal host exit is not a loss --------------------------
sleep 0.4 & host2=$!
sleep 5 & alive_watch=$!; pids="$pids $alive_watch"
verdict=$(supervise_host "$host2" "$alive_watch" "$stopfile")
ck "live watcher returns ok when the host ends" \
  "$([ "$verdict" = "ok" ] && echo 0 || echo 1)"
kill -KILL "$alive_watch" 2>/dev/null || true
wait "$alive_watch" 2>/dev/null || true

# --- dead watcher but a stop marker exists: an ordinary stop -----------------
: > "$stopfile"
sleep 5 & host3=$!
verdict=$(supervise_host "$host3" "$gone" "$stopfile")
ck "dead watcher after a stop marker is an ordinary stop" \
  "$([ "$verdict" = "ok" ] && echo 0 || echo 1)"
kill -KILL "$host3" 2>/dev/null || true
wait "$host3" 2>/dev/null || true
rm -f "$stopfile"

# --- R3848: stale logs with a live watcher are reported stalled ------------
# The watcher's no-output probe is a sibling shell. On 2026-12-14 it stopped at
# the same moment as the host, so the supervisor must not trust it blindly.
SCRIPT_DIR="$HERE"
stale="$tmp/stale.log"
printf 'x\n' > "$stale"
touch -d "@$(( $(date +%s) - 120 ))" -- "$stale"
sleep 10 & host_stall=$!; pids="$pids $host_stall"
sleep 10 & watch_stall=$!; pids="$pids $watch_stall"
verdict=$(EGRESS_SUPERVISE_STALL_EVERY=1 \
  supervise_host "$host_stall" "$watch_stall" "$stopfile" "" 60 "$stale")
ck "stale logs with a live watcher are reported stalled" \
  "$([ "$verdict" = "stalled" ] && echo 0 || echo 1)"
kill -KILL "$host_stall" "$watch_stall" 2>/dev/null || true
wait "$host_stall" 2>/dev/null || true
wait "$watch_stall" 2>/dev/null || true

# --- R3848: a fresh log is not a stall --------------------------------------
fresh="$tmp/fresh.log"
printf 'x\n' > "$fresh"
sleep 0.4 & host_fresh=$!
sleep 5 & watch_fresh=$!; pids="$pids $watch_fresh"
verdict=$(EGRESS_SUPERVISE_STALL_EVERY=1 \
  supervise_host "$host_fresh" "$watch_fresh" "$stopfile" "" 60 "$fresh")
ck "fresh logs are not reported stalled" \
  "$([ "$verdict" = "ok" ] && echo 0 || echo 1)"
kill -KILL "$watch_fresh" 2>/dev/null || true
wait "$watch_fresh" 2>/dev/null || true

# --- no watcher pid recorded: nothing to supervise ---------------------------
sleep 0.3 & host4=$!
verdict=$(supervise_host "$host4" "" "$stopfile")
ck "empty watcher pid is not treated as a loss" \
  "$([ "$verdict" = "ok" ] && echo 0 || echo 1)"

# --- R3787: a host that survived KILL is reported stuck ----------------------
stuckfile="$tmp/stop-stuck"
sleep 5 & host5=$!; pids="$pids $host5"
: > "$stuckfile"
verdict=$(supervise_host "$host5" "" "$stopfile" "$stuckfile")
ck "stuck marker while the host lives is reported stuck" \
  "$([ "$verdict" = "stuck" ] && echo 0 || echo 1)"
rm -f "$stuckfile"
kill -KILL "$host5" 2>/dev/null || true
wait "$host5" 2>/dev/null || true

# --- R3787: marker lands after the wrapper dies ------------------------------
# The watcher spends a grace period proving KILL did not land. Killing the
# `timeout` wrapper makes the wait return first; the supervisor must still wait
# for the verdict instead of calling this an external kill and relaying.
: > "$stopfile"
sleep 0.3 & host6=$!
( sleep 1; : > "$stuckfile" ) &
writer=$!
verdict=$(EGRESS_STUCK_SETTLE=4 supervise_host "$host6" "" "$stopfile" "$stuckfile")
ck "a marker written after the host exits is still reported stuck" \
  "$([ "$verdict" = "stuck" ] && echo 0 || echo 1)"
wait "$writer" 2>/dev/null || true
rm -f "$stuckfile" "$stopfile"

# --- R3787: a normal stop with no marker is not a stuck host ----------------
: > "$stopfile"
sleep 0.3 & host7=$!
verdict=$(EGRESS_STUCK_SETTLE=1 supervise_host "$host7" "" "$stopfile")
ck "a normal stop without a marker stays ok" \
  "$([ "$verdict" = "ok" ] && echo 0 || echo 1)"
rm -f "$stopfile"

# --- R3787: the watcher only writes proof when the host survived KILL -------
WATCH_SH="$HERE/egress-watch.sh"
for fnname in recorded_pid_alive host_record_alive note_stuck_host; do
  fn=$(sed -n "/^$fnname()/,/^}/p" "$WATCH_SH")
  if [ -z "$fn" ]; then
    ck "egress-watch defines $fnname" 1
  else
    eval "$fn"
  fi
done
log() { printf '%s\n' "$*" >> "$tmp/watch-test.log"; }
egress_now() { date +%s; }
egress_pid_start_time() { printf ''; }
HOST_PID_FILE="$tmp/host.pid"
STUCK_FILE="$tmp/stop-stuck-2"
sleep 30 & livehost=$!; pids="$pids $livehost"
printf '%s 0 %s 0\n' "$livehost" "$(date +%s)" > "$HOST_PID_FILE"
note_stuck_host "unit-test"
ck "note_stuck_host records a live host" \
  "$([ -s "$STUCK_FILE" ] && grep -qF 'why=unit-test' "$STUCK_FILE" && echo 0 || echo 1)"
ck "the stuck marker names the recorded pid" \
  "$(grep -qF "pid=$livehost" "$STUCK_FILE" 2>/dev/null && echo 0 || echo 1)"
kill -KILL "$livehost" 2>/dev/null || true
wait "$livehost" 2>/dev/null || true
rm -f "$STUCK_FILE"
note_stuck_host "unit-test-dead"
ck "note_stuck_host stays silent when the host is gone" \
  "$([ ! -e "$STUCK_FILE" ] && echo 0 || echo 1)"

# A zombie has exited; counting it as alive would flag every ordinary KILL stop.
python3 - "$tmp/zpid" <<'PY' &
import os, sys, time
pid = os.fork()
if pid == 0:
    os._exit(0)
open(sys.argv[1], "w").write(str(pid))
time.sleep(5)
PY
zparent=$!; pids="$pids $zparent"
for _ in $(seq 1 20); do [ -s "$tmp/zpid" ] && break; sleep 0.1; done
sleep 0.2
if recorded_pid_alive "$(cat "$tmp/zpid" 2>/dev/null)" 0; then
  ck "a zombie wrapper is not treated as a stuck host" 1
else
  ck "a zombie wrapper is not treated as a stuck host" 0
fi
kill -KILL "$zparent" 2>/dev/null || true
wait "$zparent" 2>/dev/null || true

# --- R3572: losing monitoring must be visible to the operator ----------------
notify_fn=$(sed -n '/^notify_monitor_loss()/,/^}/p' "$RUN_OPENCODE")
if [ -z "$notify_fn" ]; then
  ck "run-opencode defines notify_monitor_loss" 1
else
  ck "run-opencode defines notify_monitor_loss" 0
fi
eval "$notify_fn"
printf '#!/bin/sh\ncat > %s/notify.txt\n' "$tmp" > "$tmp/tg-notify.sh"
chmod +x "$tmp/tg-notify.sh"
SCRIPT_DIR="$tmp" TG_NOTIFY_BIN="$tmp/tg-notify.sh" notify_monitor_loss 4242
ck "monitor loss sends one Telegram notice" \
  "$(grep -qF '监控丢失' "$tmp/notify.txt" 2>/dev/null && echo 0 || echo 1)"
ck "the notice names the lost watcher pid" \
  "$(grep -qF 'pid=4242' "$tmp/notify.txt" 2>/dev/null && echo 0 || echo 1)"
( SCRIPT_DIR="$tmp" TG_NOTIFY_BIN="$tmp/missing.sh" notify_monitor_loss 1 ) >/dev/null 2>&1
ck "a missing tg-notify never changes the round outcome" \
  "$([ $? -eq 0 ] && echo 0 || echo 1)"

# --- R3787: a KILL-proof host is visible to the operator --------------------
stuck_notify=$(sed -n '/^notify_stuck_host()/,/^}/p' "$RUN_OPENCODE")
if [ -z "$stuck_notify" ]; then
  ck "run-opencode defines notify_stuck_host" 1
else
  ck "run-opencode defines notify_stuck_host" 0
  eval "$stuck_notify"
  marker="$tmp/stuck-marker"
  printf 'at=1 why=stop_run pid=4242\n' > "$marker"
  SCRIPT_DIR="$tmp" TG_NOTIFY_BIN="$tmp/tg-notify.sh" \
    notify_stuck_host 4242 "$marker"
  ck "a stuck host sends one Telegram notice" \
    "$(grep -qF '宿主卡死' "$tmp/notify.txt" 2>/dev/null && echo 0 || echo 1)"
  ck "the notice names the stuck pid" \
    "$(grep -qF 'pid=4242' "$tmp/notify.txt" 2>/dev/null && echo 0 || echo 1)"
  ck "the notice explains it will not relay" \
    "$(grep -qF '不接力' "$tmp/notify.txt" 2>/dev/null && echo 0 || echo 1)"
fi

# --- wiring locks ------------------------------------------------------------
ck "run-opencode supervises the host against the watcher pid" \
  "$(grep -qF 'supervise_host "$HOST_WRAPPER_PID" "${WATCH_PID:-}"' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "lost monitoring stops the host instead of continuing" \
  "$(grep -qF 'stopping OpenCode rather than running unmonitored' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "the lost branch alerts the operator" \
  "$(grep -qF 'notify_monitor_loss "${WATCH_PID:-}"' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "lost monitoring stays in the failure class (no relay)" \
  "$(grep -qF '[ "$HOST_SUPERVISE" = "lost" ] && RC=1' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "the supervisor receives the stuck marker" \
  "$(grep -qF '"$EGRESS_DIR/stop-stuck"' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "a stuck host ends the step without waiting on the unkillable child" \
  "$(grep -qF 'HOST_WAITED=0' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "stuck stays in the failure class (no relay)" \
  "$(grep -qF '[ "$HOST_SUPERVISE" = "stuck" ] && RC=1' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "the supervisor gets the no-output threshold and log files" \
  "$(grep -qF '"${NO_OUTPUT_STOP_SECONDS:-900}"' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "a stalled host is reported as its own failure class" \
  "$(grep -qF '[ "$HOST_SUPERVISE" = "stalled" ] && RC=1' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "a stalled host alerts the operator" \
  "$(grep -qF 'notify_host_stalled "${HOST_PID:-?}"' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "a stalled host asks Node for a diagnostic report before KILL" \
  "$(grep -qF -- '--report-on-signal' "$RUN_OPENCODE" && grep -qF 'kill -USR2 "$HOST_PID"' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "both stop paths prove whether KILL landed" \
  "$([ "$(grep -c 'note_stuck_host "stop_run' "$HERE/egress-watch.sh")" -ge 2 ] && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "egress-supervise: FAIL"
  exit 1
fi
echo "egress-supervise: PASS"
