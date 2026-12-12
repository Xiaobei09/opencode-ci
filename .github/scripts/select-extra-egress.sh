#!/usr/bin/env bash
# Select an optional second egress for the per-session gateway lane.
#
# The canonical egress (8089) is selected once by select-proxy.sh. This script
# picks one more relay from the same candidate list for lane 1 (gateway port
# 8101), excluding the canonical upstream so the two lanes do not share an
# exit. It is deliberately non-fatal: a missing second exit must never take the
# canonical remote-repair channel down.
#
# The heavy lifting (blacklist, path preflight, stable-exit check, state write)
# is egress-rotate.sh. We isolate it in the slot's own state dir and force the
# zero-message path preflight by default: selecting a second exit must not
# spend a free provider message before the user has even opted in.
#
# Outputs:
#   $EGRESS_STATE_DIR/slots/<lane>/upstream
#   $EGRESS_STATE_DIR/slots/<lane>/exit-proxy.json
#   $HOME/.config/opencode/exit-slots.json (provisional; run-opencode rewrites
#   it after the gateway health check)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_TEMP="${RUNNER_TEMP:-/tmp}"
EGRESS_STATE_DIR="${EGRESS_STATE_DIR:-$RUNNER_TEMP/egress}"
export EGRESS_STATE_DIR
# shellcheck source=egress-lib.sh
. "$SCRIPT_DIR/egress-lib.sh"

LANE="${EGRESS_EXTRA_LANE:-1}"
PORT="${EGRESS_EXTRA_PORT:-8101}"
PROVIDER="${EGRESS_EXTRA_PROVIDER:-opencode-x1}"
CANON_STATE="$EGRESS_STATE_FILE"
CANON_PORT="$EGRESS_LOCAL_PORT"
SLOT_DIR="$EGRESS_STATE_DIR/slots/$LANE"
SLOT_STATE="$SLOT_DIR/exit-proxy.json"
SLOT_UPSTREAM="$SLOT_DIR/upstream"
SLOT_CANDIDATES="$SLOT_DIR/candidates.tsv"
SLOTS_FILE="$HOME/.config/opencode/exit-slots.json"

log() { printf '[egress-extra] %s\n' "$*"; }

write_slots() { # <canon-state> <slot-state|empty> <slot-available>
  # R3780: in pool mode the manager owns exit-slots.json (it must keep all 16
  # lanes visible). A provisional two-lane table written here would briefly hide
  # the other lanes and make the bridge move sessions off them.
  [ "${EGRESS_EXTRA_WRITE_SLOTS:-1}" = "0" ] && return 0
  local canon="$1" slot="$2" available="${3:-false}" tmp dir
  dir="$(dirname "$SLOTS_FILE")"
  mkdir -p "$dir" || return 1
  tmp="$SLOTS_FILE.tmp.$$"
  jq -n \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg canon_kind "$(jq -r '.kind // "unknown"' "$canon" 2>/dev/null || echo unknown)" \
    --arg canon_up "$(jq -r '.upstream // "unknown"' "$canon" 2>/dev/null || echo unknown)" \
    --arg canon_egress "$(jq -r '.egress_ip // "unknown"' "$canon" 2>/dev/null || echo unknown)" \
    --arg canon_direct "$(jq -r '.direct_ip // "unknown"' "$canon" 2>/dev/null || echo unknown)" \
    --arg canon_port "$CANON_PORT" \
    --arg slot_kind "$(jq -r '.kind // ""' "$slot" 2>/dev/null || true)" \
    --arg slot_up "$(jq -r '.upstream // ""' "$slot" 2>/dev/null || true)" \
    --arg slot_egress "$(jq -r '.egress_ip // ""' "$slot" 2>/dev/null || true)" \
    --arg slot_direct "$(jq -r '.direct_ip // ""' "$slot" 2>/dev/null || true)" \
    --arg slot_port "$PORT" \
    --arg slot_provider "$PROVIDER" \
    --arg slot_lane "$LANE" \
    --argjson slot_available "$available" \
    '{updated_at:$at, slots:[
       {lane:0, provider:"opencode", port:($canon_port|tonumber),
        available:true, kind:$canon_kind, upstream:$canon_up,
        egress_ip:$canon_egress, direct_ip:$canon_direct},
       {lane:($slot_lane|tonumber), provider:$slot_provider, port:($slot_port|tonumber),
        available:$slot_available, kind:$slot_kind, upstream:$slot_up,
        egress_ip:$slot_egress, direct_ip:$slot_direct}
     ]}' > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$SLOTS_FILE" || { rm -f "$tmp"; return 1; }
  chmod 600 "$SLOTS_FILE" 2>/dev/null || true
}

if [ ! -s "$CANON_STATE" ]; then
  log "canonical state missing; skipping extra lane"
  exit 1
fi
CANON_UP=$(jq -r '.upstream // ""' "$CANON_STATE" 2>/dev/null || true)
if [ -z "$CANON_UP" ]; then
  log "canonical upstream missing; skipping extra lane"
  exit 1
fi
if [ ! -s "$EGRESS_CANDIDATES_FILE" ]; then
  log "candidate list missing; skipping extra lane"
  write_slots "$CANON_STATE" "" false || true
  exit 1
fi

mkdir -p "$SLOT_DIR" || exit 1
# Exclude the canonical entry and every upstream already used by another slot.
# direct is always skipped: it shares the runner's IP bucket with canonical
# direct and therefore is not a genuinely different exit.
# R3789: a rotation request must also exclude the lane's *own* current upstream;
# a plain provisioning request has none yet, so the old filter is unchanged.
USED_FILE="$SLOT_DIR/used-upstreams.txt"
: > "$USED_FILE"
printf '%s\n' "$CANON_UP" >> "$USED_FILE"
for f in "$EGRESS_STATE_DIR"/slots/*/upstream; do
  [ -s "$f" ] || continue
  [ "$f" = "$SLOT_UPSTREAM" ] && [ "${EGRESS_EXTRA_ROTATE:-0}" != "1" ] && continue
  cat "$f" >> "$USED_FILE" 2>/dev/null || true
done
awk -F'\t' -v used_file="$USED_FILE" '
  BEGIN { while ((getline line < used_file) > 0) used[line]=1 }
  $1 == "relay" { up = "relay:" $2 }
  $1 == "http"  { up = "http:" $2 }
  $1 == "direct" { next }
  { if (up == "" || used[up]) next; print }
' "$EGRESS_CANDIDATES_FILE" > "$SLOT_CANDIDATES" || exit 1
# R3789: when rotating, do not immediately pick another relay that the run has
# already marked quota-blocked. Provisioning keeps the old behavior (the run's
# list is about the canonical egress; the slot may still get a fresh chance).
if [ "${EGRESS_EXTRA_ROTATE:-0}" = "1" ] && [ -s "$EGRESS_STATE_DIR/quota-blocked.txt" ]; then
  awk -F'\t' -v qf="$EGRESS_STATE_DIR/quota-blocked.txt" '
    BEGIN { while ((getline line < qf) > 0) q[line]=1 }
    $1 == "relay" { key = "relay:" $2 }
    $1 == "http"  { key = "http:" $2 }
    $1 == "direct" { next }
    { if (key != "" && (key in q)) next; print }
  ' "$SLOT_CANDIDATES" > "$SLOT_CANDIDATES.q" && mv -f "$SLOT_CANDIDATES.q" "$SLOT_CANDIDATES"
fi
if [ ! -s "$SLOT_CANDIDATES" ]; then
  log "no non-canonical relay candidates; extra lane unavailable"
  rm -f "$SLOT_STATE" "$SLOT_UPSTREAM"
  write_slots "$CANON_STATE" "" false || true
  exit 2
fi
log "candidates=$(wc -l < "$SLOT_CANDIDATES") excluded=$(awk 'END{print NR}' "$USED_FILE") lane=$LANE port=$PORT"

EXTRA_MODE="${EGRESS_EXTRA_PREFLIGHT_MODE:-path}"
case "$EXTRA_MODE" in
  path|zengate|curl) ;;
  *) EXTRA_MODE=path ;;
esac
ROTATE_RC=1
(
  export EGRESS_STATE_DIR="$SLOT_DIR"
  export EGRESS_STATE_FILE="$SLOT_STATE"
  export EGRESS_LOCAL_PORT="$PORT"
  export EGRESS_HOT_SWITCH_PREFLIGHT_MODE="$EXTRA_MODE"
  # A slot selection is an initial assignment, not a reaction to a failed
  # canonical exit: do not blacklist anything as quota on this path.
  bash "$SCRIPT_DIR/egress-rotate.sh" --reason manual
) >> "$EGRESS_STATE_DIR/extra-egress.log" 2>&1
ROTATE_RC=$?
if [ "$ROTATE_RC" -ne 0 ] || [ ! -s "$SLOT_STATE" ] || [ ! -s "$SLOT_UPSTREAM" ]; then
  log "extra lane selection failed (rc=$ROTATE_RC); canonical egress stays unchanged"
  rm -f "$SLOT_STATE" "$SLOT_UPSTREAM"
  write_slots "$CANON_STATE" "" false || true
  exit 2
fi
write_slots "$CANON_STATE" "$SLOT_STATE" true || {
  log "warning: could not write $SLOTS_FILE"
}
SLOT_UP=$(cat "$SLOT_UPSTREAM" 2>/dev/null || true)
SLOT_EG=$(jq -r '.egress_ip // "unknown"' "$SLOT_STATE" 2>/dev/null || echo unknown)
log "lane=$LANE provider=$PROVIDER port=$PORT upstream=$SLOT_UP egress=$SLOT_EG"
exit 0
