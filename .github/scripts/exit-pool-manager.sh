#!/usr/bin/env bash
# R3780: egress-pool manager — turn the bridge's lane requests into real exits.
#
# The host cannot add providers at runtime (the alias list is fixed before the
# process starts), so all 16 lane ports are declared/listened from boot. What
# *is* demand-driven is the upstream: selecting a relay costs ~9s, and most
# rounds never need 16 exits. The bridge writes
#   $HOME/.config/opencode/exit-lane-requests/lane-<N>.json
# when a new session needs an exit (`v2lib/exit-pool.ts`), and this manager
# provisions those lanes one at a time (the selector excludes already-used
# upstreams via a shared file, so parallel runs would race to the same relay).
#
# R3789: a request with `"mode":"rotate"` + `"from": <upstream>` asks to change
# an already-provisioned lane's upstream (429 evidence path). The manager only
# rotates while the lane still uses `from`; a stale request is dropped, so two
# actors cannot rotate the same lane twice. Provisioning requests keep the old
# "already has an upstream => satisfied" behavior.
#
# Lifecycle:
#   * started by run-opencode.sh with a pidfile containing "<pid> <supervisor>";
#   * hot reload keeps the same bash pid, so the new instance adopts it;
#   * when the round's supervisor pid dies, the manager exits on its next tick
#     (a new round must not inherit an old manager pointing at old scripts).
#
# `--once` processes the current requests and exits: used by the offline test.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_TEMP="${RUNNER_TEMP:-/tmp}"
STATE_DIR="${HOME}/.config/opencode"
EGRESS_STATE_DIR="${EGRESS_STATE_DIR:-$RUNNER_TEMP/egress}"
REQUEST_DIR="$STATE_DIR/exit-lane-requests"
PIDFILE="$EGRESS_STATE_DIR/exit-pool-manager.pid"
LOG_PREFIX="exit-pool"

EXTRA_LANES="${EGRESS_EXTRA_LANES:-16}"
case "$EXTRA_LANES" in ''|*[!0-9]*) EXTRA_LANES=16 ;; esac
[ "$EXTRA_LANES" -gt 32 ] && EXTRA_LANES=32
BASE_PORT="${EGRESS_EXTRA_BASE_PORT:-8101}"
case "$BASE_PORT" in ''|*[!0-9]*) BASE_PORT=8101 ;; esac
SUPERVISOR_PID="${EXIT_POOL_SUPERVISOR_PID:-0}"
MODE="${1:-loop}"
MODE="${MODE#--}"
[ "$MODE" = "once" ] || MODE="loop"
FAIL_COOLDOWN="${EGRESS_EXTRA_FAIL_COOLDOWN:-300}"
REQUEST_MAX_AGE="${EGRESS_EXTRA_REQUEST_MAX_AGE:-1800}"
# Test seam: the offline regression points this at a stub selector.
SELECT_EXTRA="${EGRESS_EXTRA_SELECT_SCRIPT:-$SCRIPT_DIR/select-extra-egress.sh}"

log() { printf '%s [%s] %s\n' "$(date -u +%H:%M:%S)" "$LOG_PREFIX" "$*"; }

# R3789: a `mode:"rotate"` request asks for a *different* upstream on a lane
# that already has one (the 429 evidence path in the bridge). Older requests
# have no mode and are satisfied once the lane is provisioned.
request_field() { # <file> <key>
  jq -r --arg k "$2" '.[$k] // ""' "$1" 2>/dev/null || true
}

write_slots() {
  EGRESS_EXTRA_LANES="$EXTRA_LANES" \
  EGRESS_EXTRA_BASE_PORT="$BASE_PORT" \
    bash "$SCRIPT_DIR/write-exit-slots.sh"
}

fresh_marker() { # <path> <max-age-seconds>
  local f="$1" max="$2" mt now
  [ -e "$f" ] || return 1
  mt=$(stat -c %Y "$f" 2>/dev/null) || return 1
  now=$(date +%s)
  [ $((now - mt)) -lt "$max" ]
}

lane_has_upstream() { [ -s "$EGRESS_STATE_DIR/slots/$1/upstream" ]; }

request_lane() { # <request-path> -> prints lane or nothing
  local name l
  name=$(basename "$1")
  l=${name#lane-}
  l=${l%.json}
  case "$l" in ''|*[!0-9]*) return 1 ;; esac
  [ "$l" -ge 1 ] && [ "$l" -le "$EXTRA_LANES" ] || return 1
  printf '%s' "$l"
}

select_lane() { # <lane> [rotate]
  local lane="$1" port provider slot_dir rotate="${2:-0}"
  port=$((BASE_PORT + lane - 1))
  provider="opencode-x${lane}"
  slot_dir="$EGRESS_STATE_DIR/slots/$lane"
  mkdir -p "$slot_dir" 2>/dev/null || return 1
  rm -f "$slot_dir/select-failed"
  : > "$slot_dir/provisioning"
  write_slots
  if [ "$rotate" = "1" ]; then
    log "rotating lane=$lane port=$port provider=$provider old=$(head -n 1 "$slot_dir/upstream" 2>/dev/null)"
  else
    log "provisioning lane=$lane port=$port provider=$provider"
  fi
  EGRESS_EXTRA_ROTATE="$rotate" \
  EGRESS_EXTRA_LANE="$lane" \
  EGRESS_EXTRA_PORT="$port" \
  EGRESS_EXTRA_PROVIDER="$provider" \
  EGRESS_EXTRA_WRITE_SLOTS=0 \
  EGRESS_STATE_DIR="$EGRESS_STATE_DIR" \
    bash "$SELECT_EXTRA" >> "$slot_dir/select.log" 2>&1
  local rc=$?
  rm -f "$slot_dir/provisioning"
  if [ "$rc" -eq 0 ] && lane_has_upstream "$lane"; then
    rm -f "$slot_dir/select-failed" "$REQUEST_DIR/lane-${lane}.json"
    log "lane=$lane ready upstream=$(head -n 1 "$slot_dir/upstream" 2>/dev/null) egress=$(jq -r '.egress_ip // "unknown"' "$slot_dir/exit-proxy.json" 2>/dev/null || echo unknown)"
    return 0
  fi
  : > "$slot_dir/select-failed"
  log "lane=$lane selection failed rc=$rc (cooldown ${FAIL_COOLDOWN}s; see slots/$lane/select.log)"
  return 1
}

process_requests() {
  local changed=0 f lane slot_dir mode from cur
  [ -d "$REQUEST_DIR" ] || return 0
  # Stable order: lane 1..N, so the operator sees a predictable provisioning
  # queue even when several bots request at once.
  for f in $(ls -1 "$REQUEST_DIR"/lane-*.json 2>/dev/null | sort -V); do
    [ -e "$f" ] || continue
    lane=$(request_lane "$f") || { rm -f "$f"; continue; }
    slot_dir="$EGRESS_STATE_DIR/slots/$lane"
    mode=$(request_field "$f" mode)
    from=$(request_field "$f" from)
    if lane_has_upstream "$lane"; then
      if [ "$mode" = "rotate" ]; then
        # R3789: rotate only if the lane is still on the upstream that
        # requested the rotation. Another actor (or an earlier pass) may have
        # already moved it; deleting then avoids rotating twice.
        cur=$(head -n 1 "$slot_dir/upstream" 2>/dev/null || true)
        if [ -n "$from" ] && [ "$cur" != "$from" ]; then
          rm -f "$f"
          changed=1
          continue
        fi
      else
        # Already provisioned (another bot asked first): satisfied.
        rm -f "$f"
        changed=1
        continue
      fi
    fi
    if ! fresh_marker "$f" "$REQUEST_MAX_AGE"; then
      log "dropping stale request lane=$lane"
      rm -f "$f"
      changed=1
      continue
    fi
    if fresh_marker "$slot_dir/select-failed" "$FAIL_COOLDOWN"; then
      continue
    fi
    if [ "$mode" = "rotate" ] && lane_has_upstream "$lane"; then
      select_lane "$lane" 1 || true
    else
      select_lane "$lane" || true
    fi
    changed=1
  done
  [ "$changed" = 1 ] && write_slots
  return 0
}

cleanup() {
  if [ "$MODE" != "once" ] && [ -s "$PIDFILE" ]; then
    read -r pid _ < "$PIDFILE" 2>/dev/null || true
    [ "${pid:-}" = "$$" ] && rm -f "$PIDFILE"
  fi
}
trap cleanup EXIT

if [ "$MODE" = "once" ]; then
  process_requests
  write_slots
  exit 0
fi

mkdir -p "$EGRESS_STATE_DIR" 2>/dev/null || exit 1
printf '%s %s\n' "$$" "$SUPERVISOR_PID" > "$PIDFILE" 2>/dev/null || true
# A previous manager killed mid-selection leaves a `provisioning` marker that
# would otherwise keep the lane "pending" for five minutes.
find "$EGRESS_STATE_DIR/slots" -name provisioning -mmin +10 -delete 2>/dev/null || true
write_slots
log "started pid=$$ supervisor=$SUPERVISOR_PID lanes=$EXTRA_LANES base_port=$BASE_PORT"

ticks=0
while :; do
  if [ "$SUPERVISOR_PID" != "0" ] && ! kill -0 "$SUPERVISOR_PID" 2>/dev/null; then
    log "supervisor pid=$SUPERVISOR_PID is gone; exiting"
    exit 0
  fi
  process_requests
  # Refresh the published table periodically so gateway health / marker
  # changes reach the bridge even when no request is pending.
  ticks=$((ticks + 1))
  [ $((ticks % 6)) -eq 0 ] && write_slots
  sleep 5
done
