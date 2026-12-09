#!/usr/bin/env bash
# R3588: dynamic regression for the watcher's failure/quota streak gates.
#
# `record_failure` is what ends a round after three consecutive transport
# failures; `record_quota` deduplicates repeated 429 lines for the same message
# and decides (with `quota_probe_keeps_round`) whether the first quota 429 ends
# the round. Both were at zero coverage: no test mentioned FAIL_DEDUPE,
# FAIL_LIMIT, QUOTA_LIMIT or the streaks, even though a wrong dedupe window
# either stops a healthy round (three repaints of one error) or never stops a
# broken one.
#
# The real functions are eval'd with a controllable clock, a recording `log`
# and a recording `stop_run`; no network, no watcher.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WATCH="$HERE/egress-watch.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/streak-gate.XXXXXX")"
trap 'rm -rf "$TD"' EXIT

rf=$(sed -n '/^record_failure()/,/^}/p' "$WATCH")
rq=$(sed -n '/^record_quota()/,/^}/p' "$WATCH")
ck "egress-watch defines record_failure" "$([ -n "$rf" ] && echo 0 || echo 1)"
ck "egress-watch defines record_quota" "$([ -n "$rq" ] && echo 0 || echo 1)"
if [ -z "$rf" ] || [ -z "$rq" ]; then
  echo "streak-gate: FAIL (functions missing)"
  exit 1
fi

LOG="$TD/log"
egress_now() { printf '%s' "${NOW:-1000}"; }
log() { printf '%s\n' "$*" >> "$LOG"; }
STOPPED=""
stop_run() { STOPPED="$*"; printf 'STOP: %s\n' "$*" >> "$LOG"; }
PROBE_KEEP=0
PROBE_ARGS=""
quota_probe_keeps_round() { PROBE_ARGS="$1|$2"; return "$PROBE_KEEP"; }
eval "$rf"
eval "$rq"

reset_state() {
  : > "$LOG"
  NOW=1000
  last_fail_at=0
  fail_streak=0
  FAIL_LIMIT=3
  FAIL_DEDUPE_SECONDS=20
  quota_last_msg=""
  quota_last_at=0
  quota_streak=0
  QUOTA_LIMIT=1
  CUR_UP=direct
  TG_TZ=UTC
  STOPPED=""
  PROBE_KEEP=0
  PROBE_ARGS=""
}

# ---------------------------------------------------------- transport streak
reset_state
record_failure transport "tunnel reset by peer"
ck "one transport failure does not stop the round" "$([ -z "$STOPPED" ] && echo 0 || echo 1)"
ck "the first failure starts the streak at 1" "$([ "$fail_streak" -eq 1 ] && echo 0 || echo 1)"
ck "the failure is logged with its kind and upstream" \
  "$(grep -q 'egress failure kind=transport (streak=1/3, upstream=direct)' "$LOG" && echo 0 || echo 1)"

NOW=1005
record_failure transport "tunnel reset by peer"
ck "a repaint of the same failure is deduped" "$([ "$fail_streak" -eq 1 ] && echo 0 || echo 1)"
ck "the dedupe explains the window and streak" \
  "$(grep -q 'duplicate transport failure within 20s ignored (streak=1/3' "$LOG" && echo 0 || echo 1)"

NOW=1025
record_failure transport "tunnel reset by peer"
ck "a failure after the dedupe window counts again" "$([ "$fail_streak" -eq 2 ] && echo 0 || echo 1)"

NOW=1045
record_failure connect "dial tcp: i/o timeout"
ck "reaching the limit stops the round" "$([ -n "$STOPPED" ] && echo 0 || echo 1)"
ck "the stop names the last failure kind" \
  "$(printf '%s' "$STOPPED" | grep -q 'last=connect' && echo 0 || echo 1)"
ck "the stop is worded as three consecutive transport failures" \
  "$(printf '%s' "$STOPPED" | grep -q 'three consecutive egress transport failures' && echo 0 || echo 1)"
ck "the stop asks the next run to select a fresh egress" \
  "$(printf '%s' "$STOPPED" | grep -q 'next run selects a fresh egress' && echo 0 || echo 1)"
ck "the stop reason carries the upstream" \
  "$(printf '%s' "$STOPPED" | grep -q 'upstream=direct' && echo 0 || echo 1)"

# A custom limit must be honoured too (no hard-coded 3).
reset_state
FAIL_LIMIT=1
record_failure transport "first and only"
ck "FAIL_LIMIT=1 stops on the first failure" "$([ -n "$STOPPED" ] && echo 0 || echo 1)"

# The logged payload is truncated, but the streak bookkeeping still runs.
reset_state
long="START$(printf 'X%.0s' $(seq 1 400))"
record_failure transport "$long"
ck "the failure log truncates the payload to 240 chars" \
  "$([ "$(grep -o 'STARTX*' "$LOG" | tr -d '\n' | wc -c)" -eq 240 ] && echo 0 || echo 1)"

# --------------------------------------------------------------- quota gate
reset_state
PROBE_KEEP=1   # the probe could not produce a keeping 200
line='quota error session=ses_AbCdEf upstream=direct msg_at=2026-12-09T06:00:00Z'
record_quota "$line" 3600 "2026-12-09T06:00:00Z"
ck "one quota 429 with no keep verdict stops the round" "$([ -n "$STOPPED" ] && echo 0 || echo 1)"
ck "the quota stop keeps the single-429 wording" \
  "$(printf '%s' "$STOPPED" | grep -q 'quota 429 on the selected egress' && echo 0 || echo 1)"
ck "the quota stop is not worded as three consecutive 429s" \
  "$(! printf '%s' "$STOPPED" | grep -q 'three consecutive' && echo 0 || echo 1)"
ck "the quota stop names the reset window" \
  "$(printf '%s' "$STOPPED" | grep -q 'retry_after=3600s, reset_at=' && echo 0 || echo 1)"
ck "the reset hint uses the requested timezone" \
  "$(printf '%s' "$STOPPED" | grep -Eq 'reset_at=[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} UTC' && echo 0 || echo 1)"
ck "the session id is extracted for the probe" \
  "$([ "$PROBE_ARGS" = "2026-12-09T06:00:00Z|ses_AbCdEf" ] && echo 0 || echo 1)"

# The same message repainting must not count twice (a plugin repaint is normal).
reset_state
QUOTA_LIMIT=5
record_quota "$line" 3600 "2026-12-09T06:00:00Z"
NOW=1003
record_quota "$line" 3600 "2026-12-09T06:00:00Z"
ck "a repaint of the same 429 does not advance the streak" "$([ "$quota_streak" -eq 1 ] && echo 0 || echo 1)"
ck "a repaint is logged as a duplicate" \
  "$(grep -q 'duplicate quota 429 for the same message' "$LOG" && echo 0 || echo 1)"
ck "a repaint does not stop the round below the limit" "$([ -z "$STOPPED" ] && echo 0 || echo 1)"

# A different message is evidence of a continuing problem.
record_quota "$line" 3600 "2026-12-09T06:05:00Z"
ck "a new message advances the quota streak" "$([ "$quota_streak" -eq 2 ] && echo 0 || echo 1)"

# A 200 probe keeps the round alive even at the limit.
reset_state
PROBE_KEEP=0
record_quota "$line" "?" "2026-12-09T06:00:00Z"
ck "retry_after=? produces no reset hint" \
  "$(! grep -q 'reset_at=' "$LOG" && echo 0 || echo 1)"

# Probe rc 0 means "a real 200 proved the egress works": the round lives on.
reset_state
QUOTA_LIMIT=1
PROBE_KEEP=0
record_quota "$line" 60 "m1"
ck "a keep verdict suppresses the stop at the limit" "$([ -z "$STOPPED" ] && echo 0 || echo 1)"
ck "the keep verdict is asked about this message and session" \
  "$([ "$PROBE_ARGS" = "m1|ses_AbCdEf" ] && echo 0 || echo 1)"

# Probe rc 1 means the probe could not keep it: the round ends.
reset_state
QUOTA_LIMIT=1
PROBE_KEEP=1
record_quota "$line" 60 "m1"
ck "a non-keep verdict stops the round at the limit" "$([ -n "$STOPPED" ] && echo 0 || echo 1)"

# Below the limit even a non-keep verdict must not stop anything yet.
reset_state
QUOTA_LIMIT=2
PROBE_KEEP=1
record_quota "$line" 60 "m1"
ck "below the limit a non-keep verdict does not stop" "$([ -z "$STOPPED" ] && echo 0 || echo 1)"
ck "below the limit the probe is not even asked" "$([ -z "$PROBE_ARGS" ] && echo 0 || echo 1)"

# Both recorders must always return 0: the watcher keeps watching.
reset_state
record_failure transport "x" >/dev/null 2>&1; rc1=$?
record_quota "$line" "?" "m9" >/dev/null 2>&1; rc2=$?
ck "record_failure always returns 0" "$([ "$rc1" -eq 0 ] && echo 0 || echo 1)"
ck "record_quota always returns 0" "$([ "$rc2" -eq 0 ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "streak-gate: PASS ($total checks)"; else echo "streak-gate: FAIL ($total checks)"; fi
exit "$fail"
