#!/usr/bin/env bash
# R3324: external "no output at all" probe.
#
# R3088's no-progress-check.sh only catches a frozen host when the session DB
# still shows an *active* turn and sqlite3 can read it. Two gaps remained:
#   - the DB is missing/unreadable/locked (frozen host holds the write lock);
#   - the host froze before/after a turn, so no session is marked busy.
# In both cases the old probe says `ok` forever and only the absolute `timeout`
# (hours) ends the round.
#
# The bridge writes an event-loop heartbeat (`state save heartbeat`, one line
# per bot per minute) into the plugin log, and OpenCode/proxy append to their
# logs. If none of those files has grown for the threshold, the process is
# either gone or its single event loop is stuck. This probe answers exactly
# that question; it is deliberately fail-open:
#   - no readable file            -> ok (never stop on diagnostics failure)
#   - newest mtime within window  -> ok
#   - newest mtime older          -> stop
#
# Usage: no-output-check.sh <threshold-seconds> <now-epoch> <file>...
# Output: one line, either `ok <reason>` or `stop <reason>`.
set -uo pipefail

THRESHOLD="${1:-${NO_OUTPUT_STOP_SECONDS:-900}}"
NOW="${2:-$(date +%s)}"
shift 2 2>/dev/null || true

case "$THRESHOLD" in ''|*[!0-9]*) THRESHOLD=900 ;; esac
case "$NOW" in ''|*[!0-9]*) NOW=$(date +%s) ;; esac

newest=""
newest_name=""
for f in "$@"; do
  [ -n "$f" ] || continue
  [ -e "$f" ] || continue
  # `stat` failure is a diagnostics failure: skip this file, keep fail-open.
  m=$(stat -c %Y -- "$f" 2>/dev/null || true)
  case "$m" in ''|*[!0-9]*) continue ;; esac
  if [ -z "$newest" ] || [ "$m" -gt "$newest" ]; then
    newest="$m"
    newest_name="$f"
  fi
done

if [ -z "$newest" ]; then
  echo "ok no-files"
  exit 0
fi

age=$((NOW - newest))
if [ "$age" -lt 0 ]; then age=0; fi
if [ "$age" -ge "$THRESHOLD" ]; then
  echo "stop no-output ${age}s (newest=$(basename -- "$newest_name"), threshold=${THRESHOLD}s)"
else
  echo "ok fresh ${age}s (newest=$(basename -- "$newest_name"), threshold=${THRESHOLD}s)"
fi
