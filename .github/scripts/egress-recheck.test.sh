#!/usr/bin/env bash
# R3591: dynamic regression for the in-run egress recheck (R2578).
#
# The startup check only proves the first minute. A relay can rotate its exit or
# silently bypass to the runner's own IP after that, so the watcher re-reads the
# provider-visible IP on a timer:
#   * equal to the runner's direct IP  -> the selected upstream was bypassed;
#     every request now comes from the CI IP. Stop, but do NOT blacklist the
#     candidate (it is not exhausted, it is bypassed).
#   * different from the selected IP   -> the exit rotated; blacklist the
#     candidate for 6h and stop.
#   * unreadable                       -> a transient probe failure is not
#     evidence; keep the round.
#
# Neither function had any test. The probe is exercised with a fake `curl` on
# PATH, the decision with stubbed side effects.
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

TD="$(mktemp -d "${TMPDIR:-/tmp}/egress-recheck.XXXXXX")"
trap 'rm -rf "$TD"' EXIT

cip=$(sed -n '/^current_egress_ip()/,/^}/p' "$WATCH")
rep=$(sed -n '/^recheck_egress_path()/,/^}/p' "$WATCH")
ck "egress-watch defines current_egress_ip" "$([ -n "$cip" ] && echo 0 || echo 1)"
ck "egress-watch defines recheck_egress_path" "$([ -n "$rep" ] && echo 0 || echo 1)"
if [ -z "$cip" ] || [ -z "$rep" ]; then
  echo "egress-recheck: FAIL (functions missing)"
  exit 1
fi

LOG="$TD/log"
log() { printf '%s\n' "$*" >> "$LOG"; }
BL=""
blacklist_selected() { BL="$1|${2:-}"; }
STOP=""
stop_run_no_progress() { STOP="$*"; }
eval "$cip"
eval "$rep"

# ---------------------------------------------------------------- the probe
# A fake curl keeps this offline and lets us assert the exact invocation.
BIN="$TD/bin"
mkdir -p "$BIN"
CURL_ARGS="$TD/curl.args"
CURL_BODY="$TD/curl.body"
CURL_RC=0
cat > "$BIN/curl" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$CURL_ARGS_FILE"
cat "$CURL_BODY_FILE" 2>/dev/null
exit "${CURL_RC_FILE:-0}"
EOS
chmod +x "$BIN/curl"
export CURL_ARGS_FILE="$CURL_ARGS" CURL_BODY_FILE="$CURL_BODY" CURL_RC_FILE=0
export PATH="$BIN:$PATH"
export EGRESS_LOCAL_PORT=18080
export EGRESS_TRACE_URL='https://trace.example/ip'
export EGRESS_WATCH_TRACE_TIMEOUT=8

: > "$CURL_ARGS"; : > "$CURL_BODY"
export EGRESS_WATCH_SKIP_EGRESS_PROBE=0
printf 'ip=203.0.113.44\n' > "$CURL_BODY"
out=$(current_egress_ip)
ck "the probe returns the ip= line" "$([ "$out" = '203.0.113.44' ] && echo 0 || echo 1)"
ck "the probe goes through the local proxy" \
  "$(grep -q -- '-x http://127.0.0.1:18080' "$CURL_ARGS" && echo 0 || echo 1)"
ck "the probe requests the trace URL" \
  "$(grep -q 'https://trace.example/ip' "$CURL_ARGS" && echo 0 || echo 1)"
ck "the probe honours EGRESS_WATCH_TRACE_TIMEOUT" \
  "$(grep -q -- '-m 8' "$CURL_ARGS" && echo 0 || echo 1)"

printf 'noise\nip=198.51.100.2\nip=198.51.100.3\n' > "$CURL_BODY"
ck "the first ip= line wins" "$(current_egress_ip | grep -qx '198.51.100.2' && echo 0 || echo 1)"

printf '{"ip":"1.2.3.4"}\n' > "$CURL_BODY"
ck "a body without an ip= line yields empty" "$([ -z "$(current_egress_ip)" ] && echo 0 || echo 1)"

: > "$CURL_BODY"
export CURL_RC_FILE=7
ck "a failing curl yields empty instead of aborting" "$([ -z "$(current_egress_ip)" ] && echo 0 || echo 1)"
export CURL_RC_FILE=0

export EGRESS_WATCH_SKIP_EGRESS_PROBE=1
: > "$CURL_ARGS"
ck "the skip switch returns the literal skipped" "$([ "$(current_egress_ip)" = 'skipped' ] && echo 0 || echo 1)"
ck "the skip switch does not call curl" "$([ ! -s "$CURL_ARGS" ] && echo 0 || echo 1)"
unset EGRESS_WATCH_SKIP_EGRESS_PROBE

# --------------------------------------------------------------- the decision
reset_state() {
  : > "$LOG"
  BL=""
  STOP=""
  selected_kind="relay"
  selected_egress="203.0.113.7"
  selected_direct_ip="198.51.100.77"
}
CUR=""
current_egress_ip() { printf '%s' "$CUR"; }

reset_state
CUR="198.51.100.77"
recheck_egress_path
ck "egress equal to the runner IP stops the round" "$([ -n "$STOP" ] && echo 0 || echo 1)"
ck "the bypass is logged as CRITICAL" \
  "$(grep -q 'CRITICAL: provider egress during run equals the runner direct IP (198.51.100.77)' "$LOG" && echo 0 || echo 1)"
ck "the bypass stop names the selected kind" \
  "$(printf '%s' "$STOP" | grep -q 'bypassed the selected relay upstream' && echo 0 || echo 1)"
ck "the bypass stop refuses silent direct" \
  "$(printf '%s' "$STOP" | grep -q 'refusing silent direct' && echo 0 || echo 1)"
ck "the bypass does not blacklist the candidate" "$([ -z "$BL" ] && echo 0 || echo 1)"

reset_state
CUR="198.51.100.77"
selected_egress="198.51.100.77"
recheck_egress_path
ck "the direct-IP match beats the rotation branch" \
  "$(printf '%s' "$STOP" | grep -q 'refusing silent direct' && echo 0 || echo 1)"

reset_state
CUR="203.0.113.9"
recheck_egress_path
ck "a changed exit stops the round" "$([ -n "$STOP" ] && echo 0 || echo 1)"
ck "the rotation is logged with both IPs" \
  "$(grep -q 'CRITICAL: provider egress changed during run (selected=203.0.113.7 current=203.0.113.9)' "$LOG" && echo 0 || echo 1)"
ck "the rotated candidate is blacklisted for 6h" \
  "$([ "$BL" = 'egress-rotation-during-run|21600' ] && echo 0 || echo 1)"
ck "the rotation stop asks for a fresh egress next round" \
  "$(printf '%s' "$STOP" | grep -q 'ending this round so the next run selects a fresh egress' && echo 0 || echo 1)"

reset_state
CUR="203.0.113.7"
recheck_egress_path
ck "an unchanged exit keeps the round" "$([ -z "$STOP" ] && [ -z "$BL" ] && echo 0 || echo 1)"
ck "the healthy recheck names the kind and IP" \
  "$(grep -q 'egress path recheck ok (kind=relay egress=203.0.113.7)' "$LOG" && echo 0 || echo 1)"

# An unreadable probe is not evidence of anything: no stop, no blacklist.
reset_state
CUR=""
recheck_egress_path
ck "an unreadable exit keeps the round" "$([ -z "$STOP" ] && [ -z "$BL" ] && echo 0 || echo 1)"
ck "the unreadable probe is logged as unreachable" \
  "$(grep -q 'egress path recheck ok (kind=relay egress=unreachable)' "$LOG" && echo 0 || echo 1)"

reset_state
CUR="skipped"
recheck_egress_path
ck "a skipped probe is not an address and keeps the round" \
  "$([ -z "$STOP" ] && [ -z "$BL" ] && grep -q 'egress path recheck ok (kind=relay egress=unreachable)' "$LOG" && echo 0 || echo 1)"

# No selection data means no verdict can be drawn either.
reset_state
selected_egress=""
CUR="203.0.113.9"
recheck_egress_path
ck "without a selected egress nothing is blacklisted" "$([ -z "$STOP" ] && [ -z "$BL" ] && echo 0 || echo 1)"

reset_state
selected_direct_ip=""
CUR="203.0.113.9"
recheck_egress_path
ck "without a direct IP the bypass branch cannot fire" "$([ -n "$STOP" ] && grep -q 'changed during run' "$LOG" && echo 0 || echo 1)"

# The watchdog only starts this function for relay|http selections (the direct
# case is handled once at startup), so the rotation verdict must work for an
# http upstream too and name it.
reset_state
selected_kind="http"
selected_egress="203.0.113.7"
CUR="203.0.113.8"
recheck_egress_path
ck "an http upstream rotates like a relay" \
  "$([ "$BL" = 'egress-rotation-during-run|21600' ] && printf '%s' "$STOP" | grep -q 'selected http upstream egress rotated' && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "egress-recheck: PASS ($total checks)"; else echo "egress-recheck: FAIL ($total checks)"; fi
exit "$fail"
