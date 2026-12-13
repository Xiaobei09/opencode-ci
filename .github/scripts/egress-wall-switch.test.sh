#!/usr/bin/env bash
# R3801: dynamic regression for the provider-wall exit switch.
#
# Operator (2026-12-13): "应该要换出口，在这个出口上连续（10分钟）两次出现就
# 换了，注意网关." A wall is a retryable provider.transport failure. R3796 cuts
# one stalled attempt from ~400s to 120s, but the host retries on the SAME exit
# after 2-3s, so one bad egress can burn several windows. Two walls in a row
# inside the window are exit-level evidence; one transient stall is not.
#
# The gateway half is just as important: lane 0 uses the canonical 8089 proxy
# (rotate + stop the host so the epoch bump closes live tunnels), while
# opencode-xN uses its own gateway port and reads slots/<N>/upstream per
# request. A lane wall must rotate that slot, never the canonical round.
#
# The real handler is eval'd with a recording log/stop_run and a temp state
# dir; no network, no host, no watcher.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WATCH="$HERE/egress-watch.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  if [ "$2" -eq 0 ]; then
    echo "PASS  $1"
  else
    echo "FAIL  $1"
    fail=1
  fi
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/wall-switch.XXXXXX")"
trap 'rm -rf "$TD"' EXIT

handler=$(sed -n '/^handle_provider_wall()/,/^}/p' "$WATCH")
ck "egress-watch defines handle_provider_wall" "$([ -n "$handler" ] && echo 0 || echo 1)"
if [ -z "$handler" ]; then
  echo "egress-wall-switch: FAIL (handler missing)"
  exit 1
fi

LOG="$TD/watch.log"
EGRESS_STATE_DIR="$TD/egress"
HOME="$TD/home"
export HOME
mkdir -p "$EGRESS_STATE_DIR" "$HOME/.config/opencode"

# Globals the extracted function reads (production defines them at startup).
STOPPED=""
CUR_UP="relay:198.51.100.7:443"
selected_at=0
WALL_WINDOW_SECONDS=600
WALL_SWITCH=1
wall_last_at=0
wall_last_up=""
wall_seen_count=0
declare -A wall_seen=()
declare -A wall_lane_last_at=()
declare -A wall_lane_last_up=()

log() { printf '%s\n' "$*" >> "$LOG"; }
stop_run() { STOPPED="$*"; printf 'STOP: %s\n' "$*" >> "$LOG"; }
egress_now() { printf '%s' "${NOW:-1000}"; }

eval "$handler"

reset_case() {
  rm -rf "$EGRESS_STATE_DIR" "$HOME"
  mkdir -p "$EGRESS_STATE_DIR" "$HOME/.config/opencode"
  : > "$LOG"
  STOPPED=""
  CUR_UP="relay:198.51.100.7:443"
  selected_at=0
  WALL_WINDOW_SECONDS=600
  WALL_SWITCH=1
  wall_last_at=0
  wall_last_up=""
  wall_seen_count=0
  wall_seen=()
  wall_lane_last_at=()
  wall_lane_last_up=()
}

# mkline <ts> <error.type> <provider> <sid> <attempt>
mkline() {
  printf '2026-12-13T09:00:00.000Z [retry-probe] info: {"ts":"%s","event":"session.retry.hook","bot":"auto-continue","sid":"%s","attempt":%s,"decision.retry":true,"model.providerID":"%s","model.id":"deepseek","error.type":"%s","error.message":"socket hang up"}\n' \
    "$1" "$4" "$5" "$3" "$2"
}
wall() { # <ts> [etype] [provider] [sid] [attempt]
  handle_provider_wall "$(mkline "$1" "${2:-provider.transport}" "${3:-opencode}" "${4:-ses_dwall0000000000000000001}" "${5:-2}")"
}
ts() { date -u -d "$1" +%s; }

# ---------------------------------------------------------- canonical lane 0
reset_case
wall 2026-12-13T09:00:00Z
ck "one canonical wall does not stop the round" "$([ -z "$STOPPED" ] && echo 0 || echo 1)"
ck "one canonical wall writes no hot-switch request" \
  "$([ ! -e "$EGRESS_STATE_DIR/hot-switch.request" ] && echo 0 || echo 1)"
ck "one canonical wall arms the same-egress window" \
  "$([ "$wall_last_at" -eq "$(ts 2026-12-13T09:00:00Z)" ] && [ "$wall_last_up" = "$CUR_UP" ] && echo 0 || echo 1)"
ck "the first wall logs the wait" \
  "$(grep -q 'provider wall #1 within the switch window' "$LOG" && echo 0 || echo 1)"

wall 2026-12-13T09:01:00Z
ck "a second canonical wall within 600s stops the round" "$([ -n "$STOPPED" ] && echo 0 || echo 1)"
ck "the stop names the selected upstream" \
  "$(printf '%s' "$STOPPED" | grep -q 'upstream=relay:198.51.100.7:443' && echo 0 || echo 1)"
ck "the stop names the 10-minute window" \
  "$(printf '%s' "$STOPPED" | grep -q 'within 600s' && echo 0 || echo 1)"
ck "the stop is worded as a provider.transport wall" \
  "$(printf '%s' "$STOPPED" | grep -q 'provider.transport wall twice' && echo 0 || echo 1)"
ck "the request reason is provider-transport" \
  "$([ "$(jq -r '.reason // empty' "$EGRESS_STATE_DIR/hot-switch.request" 2>/dev/null)" = "provider-transport" ] && echo 0 || echo 1)"
ck "the switch log names the gateway epoch" \
  "$(grep -q 'gateway epoch' "$LOG" && echo 0 || echo 1)"

# ------------------------------------------------------- window and egress key
reset_case
wall 2026-12-13T09:00:00Z
wall 2026-12-13T09:11:00Z
ck "a wall after the window does not stop the round" "$([ -z "$STOPPED" ] && echo 0 || echo 1)"
ck "the late wall re-arms the window" \
  "$([ "$wall_last_at" -eq "$(ts 2026-12-13T09:11:00Z)" ] && echo 0 || echo 1)"
wall 2026-12-13T09:21:00Z
ck "two walls inside the next window stop the round" "$([ -n "$STOPPED" ] && echo 0 || echo 1)"

reset_case
wall 2026-12-13T09:00:00Z
CUR_UP="relay:198.51.100.8:443"
wall 2026-12-13T09:01:00Z
ck "a wall on a different egress does not reuse the old window" \
  "$([ -z "$STOPPED" ] && echo 0 || echo 1)"
ck "the new egress becomes the window" \
  "$([ "$wall_last_up" = "relay:198.51.100.8:443" ] && echo 0 || echo 1)"
wall 2026-12-13T09:02:00Z
ck "two walls on the new egress stop the round" "$([ -n "$STOPPED" ] && echo 0 || echo 1)"

# --------------------------------------------------------- signal selectivity
reset_case
wall 2026-12-13T09:00:00Z provider.free-limit opencode ses_dfree00000000000000000001 2
free_rc=$?
wall 2026-12-13T09:01:00Z provider.free-limit opencode ses_dfree00000000000000000001 3
ck "quota retries never arm the wall window" \
  "$([ "$wall_last_at" -eq 0 ] && [ -z "$STOPPED" ] && echo 0 || echo 1)"
ck "quota retry hook is not consumed (still reaches handle_quota)" \
  "$([ "$free_rc" -eq 1 ] && echo 0 || echo 1)"
wall 2026-12-13T09:02:00Z aborted opencode ses_dabort0000000000000000001 2
aborted_rc=$?
ck "aborted retries never arm the wall window" \
  "$([ "$wall_last_at" -eq 0 ] && [ -z "$STOPPED" ] && echo 0 || echo 1)"
ck "aborted retry hook is not consumed" \
  "$([ "$aborted_rc" -eq 1 ] && echo 0 || echo 1)"
wall 2026-12-13T09:03:00Z Provider-Transport opencode ses_dnorm00000000000000000001 2
wall_rc=$?
ck "a wall hook is consumed by the wall handler" "$([ "$wall_rc" -eq 0 ] && echo 0 || echo 1)"
wall 2026-12-13T09:04:00Z provider_transport opencode ses_dnorm00000000000000000001 3
ck "type spelling variants still count (same normalization as the bridge)" \
  "$([ -n "$STOPPED" ] && echo 0 || echo 1)"

# -------------------------------------------------------------- replay/stale
reset_case
replay=$(mkline 2026-12-13T09:00:00Z provider.transport opencode ses_dreplay000000000000000001 2)
handle_provider_wall "$replay"
handle_provider_wall "$replay"
ck "a replayed hook line is counted once" \
  "$([ "$wall_seen_count" -eq 1 ] && [ -z "$STOPPED" ] && echo 0 || echo 1)"
wall 2026-12-13T09:01:00Z
ck "a distinct second wall after a replay still switches" "$([ -n "$STOPPED" ] && echo 0 || echo 1)"

reset_case
wall 2026-12-13T09:00:00Z
wall 2026-12-13T08:59:00Z provider.transport opencode ses_dolder0000000000000000001 2
ck "an out-of-order older wall does not stop the round" "$([ -z "$STOPPED" ] && echo 0 || echo 1)"
ck "an out-of-order older wall does not rewind the window" \
  "$([ "$wall_last_at" -eq "$(ts 2026-12-13T09:00:00Z)" ] && echo 0 || echo 1)"
ck "the out-of-order line is explained in the log" \
  "$(grep -q 'out of order' "$LOG" && echo 0 || echo 1)"
wall 2026-12-13T09:01:00Z provider.transport opencode ses_dnewer0000000000000000001 2
ck "a fresh wall after an out-of-order line still switches" \
  "$([ -n "$STOPPED" ] && echo 0 || echo 1)"

reset_case
spaced='2026-12-13T09:00:00.000Z [retry-probe] info: {"ts":"2026-12-13T09:00:00Z", "event": "session.retry.hook", "sid": "ses_dspaced0000000000000000001", "attempt": 2, "model.providerID": "opencode", "error.type": "Provider Transport"}'
handle_provider_wall "$spaced"
ck "spaced JSON and a type variant still arm the window" \
  "$([ "$wall_last_at" -eq "$(ts 2026-12-13T09:00:00Z)" ] && echo 0 || echo 1)"
scheduled='[retry-probe] info: {"ts":"2026-12-13T09:00:30Z","event":"session.retry.scheduled","sid":"ses_dsched00000000000000000001","attempt":2,"error.type":"provider.transport"}'
handle_provider_wall "$scheduled"
ck "session.retry.scheduled never counts (no provider attribution)" \
  "$([ "$wall_seen_count" -eq 1 ] && echo 0 || echo 1)"
wall 2026-12-13T09:01:00Z provider.transport opencode ses_dspaced0000000000000000001 3
ck "the spaced wall joins the same window" "$([ -n "$STOPPED" ] && echo 0 || echo 1)"

reset_case
selected_at=$(ts 2026-12-13T09:05:00Z)
wall 2026-12-13T09:00:00Z
ck "a wall before the egress selection is ignored" \
  "$([ "$wall_last_at" -eq 0 ] && [ -z "$STOPPED" ] && echo 0 || echo 1)"
ck "the stale wall is explained in the log" \
  "$(grep -q 'predates selection' "$LOG" && echo 0 || echo 1)"

reset_case
WALL_SWITCH=0
wall 2026-12-13T09:00:00Z
disabled_rc=$?
wall 2026-12-13T09:01:00Z
ck "EGRESS_WALL_SWITCH=0 disables the trigger" \
  "$([ -z "$STOPPED" ] && [ ! -e "$EGRESS_STATE_DIR/hot-switch.request" ] && echo 0 || echo 1)"
ck "EGRESS_WALL_SWITCH=0 leaves the line to the legacy matchers" \
  "$([ "$disabled_rc" -eq 1 ] && echo 0 || echo 1)"

# ------------------------------------------------------- alias lane gateway
reset_case
mkdir -p "$EGRESS_STATE_DIR/slots/3"
printf 'relay:203.0.113.9:8443\n' > "$EGRESS_STATE_DIR/slots/3/upstream"
wall 2026-12-13T09:00:00Z provider.transport opencode-x3 ses_dlane00000000000000000001 2
ck "one lane wall does not stop the canonical round" "$([ -z "$STOPPED" ] && echo 0 || echo 1)"
ck "one lane wall does not arm the canonical window" "$([ "$wall_last_at" -eq 0 ] && echo 0 || echo 1)"
ck "one lane wall writes no request yet" \
  "$([ ! -e "$HOME/.config/opencode/exit-lane-requests/lane-3.json" ] && echo 0 || echo 1)"

wall 2026-12-13T09:01:00Z provider.transport opencode-x3 ses_dlane00000000000000000001 3
LANE_REQ="$HOME/.config/opencode/exit-lane-requests/lane-3.json"
ck "a second lane wall rotates the lane gateway, not the round" \
  "$([ -z "$STOPPED" ] && [ -e "$LANE_REQ" ] && echo 0 || echo 1)"
ck "the lane request mode is rotate" \
  "$([ "$(jq -r '.mode // empty' "$LANE_REQ" 2>/dev/null)" = "rotate" ] && echo 0 || echo 1)"
ck "the lane request carries the lane number" \
  "$([ "$(jq -r '.lane // empty' "$LANE_REQ" 2>/dev/null)" = "3" ] && echo 0 || echo 1)"
ck "the lane request carries provider and current upstream" \
  "$([ "$(jq -r '.provider // empty' "$LANE_REQ" 2>/dev/null)" = "opencode-x3" ] \
     && [ "$(jq -r '.from // empty' "$LANE_REQ" 2>/dev/null)" = "relay:203.0.113.9:8443" ] \
     && echo 0 || echo 1)"
ck "the lane request names the walled session" \
  "$([ "$(jq -r '.sid // empty' "$LANE_REQ" 2>/dev/null)" = "ses_dlane00000000000000000001" ] && echo 0 || echo 1)"
ck "a lane wall never writes the canonical request" \
  "$([ ! -e "$EGRESS_STATE_DIR/hot-switch.request" ] && echo 0 || echo 1)"
ck "the lane switch log names the per-request gateway read" \
  "$(grep -q 'read per request' "$LOG" && echo 0 || echo 1)"

lane_sid=$(jq -r '.sid // empty' "$LANE_REQ")
wall 2026-12-13T09:02:00Z provider.transport opencode-x3 ses_dlane00000000000000000002 2
ck "a pending lane rotate request is not overwritten" \
  "$([ "$(jq -r '.sid // empty' "$LANE_REQ" 2>/dev/null)" = "$lane_sid" ] && echo 0 || echo 1)"

reset_case
wall 2026-12-13T09:00:00Z provider.transport opencode-x9 ses_dlane00000000000000000009 2
wall 2026-12-13T09:01:00Z provider.transport opencode-x9 ses_dlane00000000000000000009 3
ck "a lane with no upstream is not switched" \
  "$([ -z "$STOPPED" ] && [ ! -e "$HOME/.config/opencode/exit-lane-requests/lane-9.json" ] && echo 0 || echo 1)"
ck "the missing lane upstream is explicit in the log" \
  "$(grep -q 'has no slot upstream' "$LOG" && echo 0 || echo 1)"

echo
if [ "$fail" -ne 0 ]; then
  echo "egress-wall-switch: FAIL" >&2
  exit 1
fi
echo "egress-wall-switch: all $total checks passed"
