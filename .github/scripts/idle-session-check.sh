#!/usr/bin/env bash
# R3849: turn "no bot session is outputting" into a bounded idle timer.
#
# The host has no built-in idle exit: `timeout` only guards the absolute run
# budget (hours), and the no-output watchdog only fires when every log file is
# silent (a healthy but unused host keeps writing heartbeats). An unused CI run
# therefore sits until the job cap. This probe answers two questions for
# egress-watch.sh:
#   1) is any bound bot session active right now?  (bot-sessions-active.sh)
#   2) if not, how long has that been continuously true?
#
# The first inactive observation starts the timer in <state-file>; every later
# inactive observation adds elapsed time; an active observation removes the
# state. `stop` is emitted only after a full threshold of continuous idleness.
#
# Fail-open: a missing/non-executable/crashing probe is treated as active, so
# an unreadable registry/DB can never end a live round. The probe itself
# (bot-sessions-active.sh) already applies the same rule to corrupt state.
#
# Usage: idle-session-check.sh <state-file> <threshold-seconds> [now-epoch]
# Output: disabled | active [reason] | idle <elapsed> | stop <elapsed>
set -uo pipefail

STATE="${1:-}"
THRESHOLD="${2:-${CI_IDLE_STOP_SECONDS:-1800}}"
NOW="${3:-$(date +%s)}"
HERE="$(cd "$(dirname "$0")" && pwd)"
PROBE="${IDLE_ACTIVE_CHECK:-$HERE/bot-sessions-active.sh}"

case "$THRESHOLD" in ''|*[!0-9]*) THRESHOLD=1800 ;; esac
case "$NOW" in ''|*[!0-9]*) NOW=$(date +%s) ;; esac

if [ "$THRESHOLD" -le 0 ] 2>/dev/null; then
  printf 'disabled'
  exit 0
fi
if [ -z "$STATE" ]; then
  printf 'active no-state'
  exit 0
fi
if [ ! -x "$PROBE" ]; then
  rm -f "$STATE" 2>/dev/null || true
  printf 'active probe-missing'
  exit 0
fi

probe_rc=0
timeout 30 bash "$PROBE" >/dev/null 2>&1 || probe_rc=$?
case "$probe_rc" in
  0)
    rm -f "$STATE" 2>/dev/null || true
    printf 'active'
    exit 0
    ;;
  1)
    : # every bot is idle/ended/stopped/errored; start or continue the timer
    ;;
  *)
    # Unknown (probe crashed/timed out): never stop on a diagnostics failure.
    rm -f "$STATE" 2>/dev/null || true
    printf 'active probe-error'
    exit 0
    ;;
esac

idle_since=""
if [ -s "$STATE" ]; then
  idle_since=$(tr -cd '0-9' < "$STATE" 2>/dev/null | head -c 12)
fi
case "$idle_since" in
  ''|*[!0-9]*)
    idle_since="$NOW"
    printf '%s\n' "$NOW" > "$STATE" 2>/dev/null || true
    ;;
esac

elapsed=$((NOW - idle_since))
[ "$elapsed" -lt 0 ] && elapsed=0

if [ "$elapsed" -ge "$THRESHOLD" ]; then
  printf 'stop %s' "$elapsed"
else
  printf 'idle %s' "$elapsed"
fi
