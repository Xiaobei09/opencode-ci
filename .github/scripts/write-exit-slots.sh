#!/usr/bin/env bash
# R3780: publish the **whole** egress pool to the bridge.
#
# R3770 published only canonical + lane 1. The bridge now assigns one lane per
# session (canonical included), so it needs a table with every declared lane:
# ready lanes are `available:true`; lanes the pool manager has not provisioned
# yet stay `available:false` with a machine-readable reason. The bridge uses
# those reasons to decide between "request a new lane", "wait", and "pool
# exhausted" (`v2lib/exit-pool.ts`).
#
# Sources of truth (no network here):
#   $EGRESS_STATE_FILE                     canonical 8089 selection
#   $EGRESS_STATE_DIR/slots/<lane>/upstream, exit-proxy.json
#   $EGRESS_STATE_DIR/quota-blocked.txt    run's quota-limited exits (R3789)
#   $HOME/.config/opencode/exit-lane-requests/lane-<lane>.json  (bridge requests)
#   $EGRESS_STATE_DIR/slots/<lane>/{provisioning,select-failed} (manager markers)
#
# This script is called by run-opencode.sh at startup and by
# exit-pool-manager.sh after every pool change. It is safe to run at any time:
# the write is atomic and readers (the bridge) see either the old or new table.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_TEMP="${RUNNER_TEMP:-/tmp}"
STATE_DIR="${HOME}/.config/opencode"
SLOTS_FILE="$STATE_DIR/exit-slots.json"
EGRESS_STATE_DIR="${EGRESS_STATE_DIR:-$RUNNER_TEMP/egress}"
EGRESS_STATE_FILE="${EGRESS_STATE_FILE:-$STATE_DIR/exit-proxy.json}"
REQUEST_DIR="$STATE_DIR/exit-lane-requests"

EXTRA_LANES="${EGRESS_EXTRA_LANES:-16}"
case "$EXTRA_LANES" in ''|*[!0-9]*) EXTRA_LANES=16 ;; esac
[ "$EXTRA_LANES" -gt 32 ] && EXTRA_LANES=32
BASE_PORT="${EGRESS_EXTRA_BASE_PORT:-8101}"
case "$BASE_PORT" in ''|*[!0-9]*) BASE_PORT=8101 ;; esac

# R3789: a lane whose upstream/egress was already marked quota-limited by this
# run must not stay `available:true`. The allocator would otherwise keep
# handing new sessions to an exit that can only answer 429 again.
QUOTA_BLOCKED_FILE="$EGRESS_STATE_DIR/quota-blocked.txt"
# shellcheck source=egress-lib.sh
. "$SCRIPT_DIR/egress-lib.sh"
quota_blocked() { grep -Fxq "$1" "$QUOTA_BLOCKED_FILE" 2>/dev/null; }
quota_blocked_slot() { # <upstream> <egress>
  local up="${1:-}" eg="${2:-}" key
  [ -n "$up" ] && quota_blocked "$up" && return 0
  [ -n "$eg" ] || return 1
  quota_blocked "$eg" && return 0
  # IPv6 exits are aggregated to the same prefix as the blacklist (R3154).
  key=$(egress_bl_egress_key "$eg" 2>/dev/null || true)
  [ -n "$key" ] && quota_blocked "$key"
}

# The one gateway process listens on every lane port. Its lane-1 health probe
# proves the process is alive; per-lane upstream files then decide readiness.
# Tests set EGRESS_GATEWAY_HEALTHCHECK=0 to avoid needing a listener.
gateway_live() {
  [ "${EGRESS_GATEWAY_HEALTHCHECK:-1}" = "0" ] && return 0
  curl -fsS -m 2 "http://127.0.0.1:${BASE_PORT}/__egress_health" 2>/dev/null \
    | jq -e '.ok == true and .lane == 1' >/dev/null 2>&1
}

fresh_marker() { # <path> <max-age-seconds>
  local f="$1" max="$2" mt now
  [ -e "$f" ] || return 1
  mt=$(stat -c %Y "$f" 2>/dev/null) || return 1
  now=$(date +%s)
  [ $((now - mt)) -lt "$max" ]
}

GATEWAY_OK=0
gateway_live && GATEWAY_OK=1

mkdir -p "$STATE_DIR" 2>/dev/null || exit 1
tmp="$SLOTS_FILE.tmp.$$"
trap 'rm -f "$tmp"' EXIT

{
  jq -n \
    --arg canon_kind "$(jq -r '.kind // "unknown"' "$EGRESS_STATE_FILE" 2>/dev/null || echo unknown)" \
    --arg canon_up "$(jq -r '.upstream // "unknown"' "$EGRESS_STATE_FILE" 2>/dev/null || echo unknown)" \
    --arg canon_egress "$(jq -r '.egress_ip // "unknown"' "$EGRESS_STATE_FILE" 2>/dev/null || echo unknown)" \
    --arg canon_direct "$(jq -r '.direct_ip // "unknown"' "$EGRESS_STATE_FILE" 2>/dev/null || echo unknown)" \
    '{
       lane: 0, provider: "opencode", port: 8089,
       available: true, kind: $canon_kind, upstream: $canon_up,
       egress_ip: $canon_egress, direct_ip: $canon_direct
     }'

  lane=1
  while [ "$lane" -le "$EXTRA_LANES" ]; do
    port=$((BASE_PORT + lane - 1))
    provider="opencode-x${lane}"
    slot_dir="$EGRESS_STATE_DIR/slots/$lane"
    slot_state="$slot_dir/exit-proxy.json"
    slot_up=""
    [ -s "$slot_dir/upstream" ] && slot_up=$(head -n 1 "$slot_dir/upstream" 2>/dev/null || true)
    slot_egress="$(jq -r '.egress_ip // ""' "$slot_state" 2>/dev/null || true)"
    reason=""
    available=false
    if [ -n "$slot_up" ]; then
      if quota_blocked_slot "$slot_up" "$slot_egress"; then
        # R3789: keep the lane published (the bridge needs to know it exists
        # to rotate it / move sessions off) but stop calling it available.
        reason="quota_blocked"
      elif [ "$GATEWAY_OK" = 1 ]; then
        available=true
      else
        reason="gateway_unhealthy"
      fi
    elif fresh_marker "$slot_dir/provisioning" 300; then
      reason="provisioning"
    elif fresh_marker "$slot_dir/select-failed" 300; then
      # A kept request must not mask the failure: during the cooldown the
      # truthful state is "provision failed", not "in progress".
      reason="provision_failed"
    elif [ -e "$REQUEST_DIR/lane-${lane}.json" ]; then
      # A request is enough: the manager may not have touched the marker yet.
      reason="provisioning"
    else
      reason="not_provisioned"
    fi
    jq -n \
      --arg kind "$(jq -r '.kind // ""' "$slot_state" 2>/dev/null || true)" \
      --arg up "$slot_up" \
      --arg egress "$slot_egress" \
      --arg direct "$(jq -r '.direct_ip // ""' "$slot_state" 2>/dev/null || true)" \
      --arg provider "$provider" \
      --arg reason "$reason" \
      --argjson lane "$lane" \
      --argjson port "$port" \
      --argjson available "$available" \
      '{
         lane: $lane, provider: $provider, port: $port,
         available: $available, kind: $kind, upstream: $up,
         egress_ip: $egress, direct_ip: $direct
       }
       + (if $reason == "" then {} else {reason: $reason} end)'
    lane=$((lane + 1))
  done
} | jq -s --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{updated_at: $at, slots: (sort_by(.lane))}' > "$tmp" || exit 1

mv -f "$tmp" "$SLOTS_FILE" || exit 1
chmod 600 "$SLOTS_FILE" 2>/dev/null || true
trap - EXIT
exit 0
