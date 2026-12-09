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

# --- no watcher pid recorded: nothing to supervise ---------------------------
sleep 0.3 & host4=$!
verdict=$(supervise_host "$host4" "" "$stopfile")
ck "empty watcher pid is not treated as a loss" \
  "$([ "$verdict" = "ok" ] && echo 0 || echo 1)"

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

# --- wiring locks ------------------------------------------------------------
ck "run-opencode supervises the host against the watcher pid" \
  "$(grep -qF 'supervise_host "$HOST_WRAPPER_PID" "${WATCH_PID:-}"' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "lost monitoring stops the host instead of continuing" \
  "$(grep -qF 'stopping OpenCode rather than running unmonitored' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "the lost branch alerts the operator" \
  "$(grep -qF 'notify_monitor_loss "${WATCH_PID:-}"' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "lost monitoring stays in the failure class (no relay)" \
  "$(grep -qF '[ "$HOST_SUPERVISE" = "lost" ] && RC=1' "$RUN_OPENCODE" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "egress-supervise: FAIL"
  exit 1
fi
echo "egress-supervise: PASS"
