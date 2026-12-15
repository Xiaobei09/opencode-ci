#!/usr/bin/env bash
# R3849/R3911: dynamic regression for the idle-session stop timer.
#
# Every CI round used to live until the absolute timeout even when no bot
# session had output for hours. `idle-session-check.sh` turns the existing
# "is any bot outputting?" probe into a continuous-idle timer; after the
# threshold (default 5 minutes), egress-watch stops the host and failure_guard
# pauses the loop.
#
# The expensive failure mode is the false stop: ending a live turn because the
# registry/DB was unreadable or the probe crashed. This test drives the real
# script with fake probes (active/idle/crash), a fake clock and a real state
# file; it also locks the egress-watch wiring and the workflow pause branch.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/idle-session-check.sh"
EW="$HERE/egress-watch.sh"
YML="$HERE/../workflows/iterate.yml"
fail=0
ck() {
  local msg="$1" rc="$2"
  if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}
eq() {
  local msg="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then
    echo "PASS  $msg"
  else
    echo "FAIL  $msg (got='$got' want='$want')"
    fail=1
  fi
}

[ -x "$S" ] || { echo "FAIL  script is executable"; echo "idle-session-check: FAIL"; exit 1; }
[ -x "$HERE/bot-sessions-active.sh" ] || { echo "FAIL  bot-sessions-active.sh is executable"; exit 1; }

TD="$(mktemp -d "${TMPDIR:-/tmp}/idle-session.XXXXXX")"
trap 'rm -rf "$TD"' EXIT
STATE="$TD/idle-since"

printf '#!/usr/bin/env bash\nexit 0\n' > "$TD/active.sh"
printf '#!/usr/bin/env bash\nexit 1\n' > "$TD/idle.sh"
printf '#!/usr/bin/env bash\nexit 2\n' > "$TD/unknown.sh"
chmod +x "$TD/active.sh" "$TD/idle.sh" "$TD/unknown.sh"

run() { # <probe> <threshold> <now>
  IDLE_ACTIVE_CHECK="$1" bash "$S" "$STATE" "$2" "$3"
}

rm -f "$STATE"
eq "first idle observation starts the timer at zero" \
  "$(run "$TD/idle.sh" 1800 1000)" "idle 0"
eq "the state file records the first idle epoch" "$(cat "$STATE" 2>/dev/null)" "1000"

eq "idle time is measured from the first observation" \
  "$(run "$TD/idle.sh" 1801 2800)" "idle 1800"
eq "exactly at the threshold emits stop" \
  "$(run "$TD/idle.sh" 1800 2800)" "stop 1800"
eq "the threshold emits stop with elapsed time" \
  "$(run "$TD/idle.sh" 1800 2800)" "stop 1800"

printf '999\n' > "$STATE"
eq "an active observation resets the timer" \
  "$(run "$TD/active.sh" 1800 5000)" "active"
ck "an active observation removes the state file" "$([ ! -e "$STATE" ] && echo 0 || echo 1)"

printf '999\n' > "$STATE"
eq "a crashed probe fails open as active" \
  "$(run "$TD/unknown.sh" 1800 5000)" "active probe-error"
ck "a crashed probe also clears a stale idle state" "$([ ! -e "$STATE" ] && echo 0 || echo 1)"

eq "threshold 0 disables the timer" "$(run "$TD/idle.sh" 0 5000)" "disabled"
ck "disabled mode does not create state" "$([ ! -e "$STATE" ] && echo 0 || echo 1)"

printf 'not-a-number\n' > "$STATE"
eq "a malformed state restarts the timer at zero" \
  "$(run "$TD/idle.sh" 1800 7000)" "idle 0"
eq "malformed state is replaced with the current epoch" "$(cat "$STATE" 2>/dev/null)" "7000"

printf '9000\n' > "$STATE"
eq "a future state is clamped to zero instead of stopping" \
  "$(run "$TD/idle.sh" 1800 7000)" "idle 0"

# R3911: the default (no argument / no env override) is 5 minutes, not the old
# 30-minute window. Exercise the real default branch with the fake probe.
unset CI_IDLE_STOP_SECONDS
printf '5000\n' > "$STATE"
eq "default threshold keeps idle at 299s" \
  "$(IDLE_ACTIVE_CHECK="$TD/idle.sh" bash "$S" "$STATE" "" 5299)" "idle 299"
eq "default threshold stops at exactly 300s (5 minutes)" \
  "$(IDLE_ACTIVE_CHECK="$TD/idle.sh" bash "$S" "$STATE" "" 5300)" "stop 300"
eq "default threshold stops past 5 minutes with elapsed" \
  "$(IDLE_ACTIVE_CHECK="$TD/idle.sh" bash "$S" "$STATE" "" 5360)" "stop 360"
printf '5000\n' > "$STATE"
eq "non-numeric threshold falls back to 300s" \
  "$(IDLE_ACTIVE_CHECK="$TD/idle.sh" bash "$S" "$STATE" "oops" 5300)" "stop 300"

# --- wiring: the timer is actually consulted and the loop is paused --------
ck "egress-watch starts the idle watchdog" \
  "$(grep -qF 'idle-session-check.sh' "$EW" && grep -qF 'idle watchdog: enabled' "$EW" && echo 0 || echo 1)"
ck "egress-watch enables the watchdog from CI_IDLE_STOP_SECONDS" \
  "$(grep -qF 'CI_IDLE_STOP_SECONDS' "$EW" && echo 0 || echo 1)"
ck "egress-watch uses the existing stop path with an idle reason" \
  "$(grep -qF 'stop_run_no_progress "idle timeout: no active bot session' "$EW" && echo 0 || echo 1)"
ck "egress-watch cleans up the idle watcher" \
  "$(grep -qF '"${IDLE_PID:-}"' "$EW" && echo 0 || echo 1)"
ck "workflow passes the idle threshold to run-opencode" \
  "$(grep -qF 'CI_IDLE_STOP_SECONDS' "$YML" && echo 0 || echo 1)"
ck "failure_guard receives the watcher reason" \
  "$(grep -qF 'R2651_WATCHER_REASON' "$YML" && echo 0 || echo 1)"
ck "idle timeout pauses the loop instead of relaying" \
  "$(grep -qF "grep -qF 'idle timeout: no active bot session for'" "$YML" \
    && grep -qF 'idle_round_limit=true' "$YML" \
    && grep -qF 'CI_LOOP_PAUSED --body true' "$YML" && echo 0 || echo 1)"
ck "the stop card reports the idle pause with the real threshold" \
  "$(grep -qF 'R2651_IDLE_ROUND_LIMIT' "$YML" \
    && grep -qF '没有活跃会话超时' "$YML" \
    && grep -qF 'idle timeout' "$YML" && echo 0 || echo 1)"
ck "egress-watch defaults the idle threshold to 300s" \
  "$(grep -qF 'CI_IDLE_STOP_SECONDS="${CI_IDLE_STOP_SECONDS:-300}"' "$EW" \
    && grep -qF 'CI_IDLE_STOP_SECONDS=300' "$EW" && echo 0 || echo 1)"
ck "idle-session-check defaults the invalid/missing threshold to 300s" \
  "$(grep -qF 'CI_IDLE_STOP_SECONDS:-300' "$S" \
    && grep -qF 'THRESHOLD=300' "$S" && echo 0 || echo 1)"
ck "workflow defaults CI_IDLE_STOP_SECONDS to 300s (5 minutes)" \
  "$(grep -qF "CI_IDLE_STOP_SECONDS: \${{ vars.CI_IDLE_STOP_SECONDS || '300' }}" "$YML" && echo 0 || echo 1)"
ck "the old 1800s default is gone from egress-watch" \
  "$(! grep -qF 'CI_IDLE_STOP_SECONDS:-1800' "$EW" && ! grep -qF 'CI_IDLE_STOP_SECONDS=1800' "$EW" && echo 0 || echo 1)"

echo
if [ "$fail" -ne 0 ]; then echo "idle-session-check: FAIL"; exit 1; fi
echo "idle-session-check: PASS"
