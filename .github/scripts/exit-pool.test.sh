#!/usr/bin/env bash
# R3780: offline regression for the egress pool publisher/manager.
#
# Locks down the contract the bridge relies on:
#   * write-exit-slots.sh publishes every lane with a machine-readable reason;
#   * a bridge request provisions exactly one lane, serially, and disappears
#     once the lane is ready;
#   * an already-provisioned lane never spends another ~9s selection;
#   * a failed selection keeps the request but respects the cooldown, then
#     retries once the marker expires;
#   * stale/invalid request files are dropped, not acted on.
#
# No network: the selector is a stub that writes the slot files directly.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WRITER="$HERE/write-exit-slots.sh"
MANAGER="$HERE/exit-pool-manager.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/exit-pool.XXXXXX")"
trap 'rm -rf "$TD"' EXIT

STUB="$TD/select-stub.sh"
cat > "$STUB" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
lane="${EGRESS_EXTRA_LANE:?}"
printf 'call lane=%s port=%s provider=%s\n' "$lane" "${EGRESS_EXTRA_PORT:-}" "${EGRESS_EXTRA_PROVIDER:-}" \
  >> "$STUB_CALLS"
if [ "${STUB_SELECT_MODE:-ok}" = "fail" ]; then
  echo "stub selection failure" >&2
  exit 2
fi
mkdir -p "$EGRESS_STATE_DIR/slots/$lane"
printf 'relay:10.0.%s.1:443\n' "$lane" > "$EGRESS_STATE_DIR/slots/$lane/upstream"
printf '{"kind":"relay","upstream":"relay:10.0.%s.1:443","egress_ip":"10.0.%s.1","direct_ip":"5.6.7.8"}\n' \
  "$lane" "$lane" > "$EGRESS_STATE_DIR/slots/$lane/exit-proxy.json"
exit 0
STUB
chmod +x "$STUB"

export RUNNER_TEMP="$TD/rt"
export HOME="$TD/home"
export EGRESS_STATE_DIR="$RUNNER_TEMP/egress"
export EGRESS_GATEWAY_HEALTHCHECK=0
export EGRESS_EXTRA_LANES=16
export EGRESS_EXTRA_BASE_PORT=8101
export EGRESS_EXTRA_SELECT_SCRIPT="$STUB"
export STUB_CALLS="$TD/calls.txt"
export EGRESS_EXTRA_FAIL_COOLDOWN=300
export EGRESS_EXTRA_REQUEST_MAX_AGE=1800
REQ="$HOME/.config/opencode/exit-lane-requests"
SLOTS="$HOME/.config/opencode/exit-slots.json"

fresh() {
  rm -rf "$HOME" "$RUNNER_TEMP" "$STUB_CALLS"
  mkdir -p "$REQ" "$EGRESS_STATE_DIR" "$HOME/.config/opencode"
  printf '{"kind":"relay","upstream":"relay:1.2.3.4:443","egress_ip":"1.2.3.4","direct_ip":"5.6.7.8"}\n' \
    > "$HOME/.config/opencode/exit-proxy.json"
}
calls() { [ -f "$STUB_CALLS" ] && wc -l < "$STUB_CALLS" | tr -d ' ' || echo 0; }
slot() { jq -c --argjson n "$1" '.slots[] | select(.lane==$n)' "$SLOTS" 2>/dev/null; }
slotready() { slot "$1" | jq -r '.available' 2>/dev/null; }
slotreason() { slot "$1" | jq -r '.reason // ""' 2>/dev/null; }
mkreq() { printf '%s\n' '{"v":1}' > "$REQ/lane-$1.json"; }

# ── publisher ────────────────────────────────────────────────────────────
fresh
bash "$WRITER" >/dev/null 2>&1
ck "R3780: publisher writes canonical + all 16 lanes" \
  "$([ "$(jq '.slots|length' "$SLOTS")" = 17 ] && echo 0 || echo 1)"
ck "R3780: unprovisioned lane is unavailable with a reason" \
  "$([ "$(slotready 2)" = false ] && [ "$(slotreason 2)" = not_provisioned ] && echo 0 || echo 1)"
ck "R3780: canonical lane stays available" \
  "$([ "$(slotready 0)" = true ] && echo 0 || echo 1)"
ck "R3780: a bridge request shows as provisioning" \
  "$(mkreq 3; bash "$WRITER" >/dev/null 2>&1; [ "$(slotreason 3)" = provisioning ] && echo 0 || echo 1)"
EGRESS_EXTRA_LANES=0 bash "$WRITER" >/dev/null 2>&1
ck "R3780: EGRESS_EXTRA_LANES=0 publishes canonical only" \
  "$([ "$(jq '.slots|length' "$SLOTS")" = 1 ] && echo 0 || echo 1)"

# ── manager: success ─────────────────────────────────────────────────────
fresh
mkreq 2
bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: manager provisions a requested lane" \
  "$([ "$(slotready 2)" = true ] && [ "$(calls)" = 1 ] && echo 0 || echo 1)"
ck "R3780: ready lane records provider/port/upstream" \
  "$([ "$(slot 2 | jq -r '.provider')" = opencode-x2 ] \
     && [ "$(slot 2 | jq -r '.port')" = 8102 ] \
     && [ "$(slot 2 | jq -r '.upstream')" = 'relay:10.0.2.1:443' ] && echo 0 || echo 1)"
ck "R3780: satisfied request is removed" \
  "$([ ! -e "$REQ/lane-2.json" ] && echo 0 || echo 1)"
mkreq 2
bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: already-provisioned lane never selects again" \
  "$([ "$(calls)" = 1 ] && [ ! -e "$REQ/lane-2.json" ] && echo 0 || echo 1)"

# ── manager: failure + cooldown + retry ──────────────────────────────────
fresh
mkreq 3
STUB_SELECT_MODE=fail bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: failed selection records a failure marker" \
  "$([ -e "$EGRESS_STATE_DIR/slots/3/select-failed" ] && echo 0 || echo 1)"
ck "R3780: failed lane stays unavailable with provision_failed" \
  "$([ "$(slotready 3)" = false ] && [ "$(slotreason 3)" = provision_failed ] && echo 0 || echo 1)"
ck "R3780: failed request is kept for a later retry" \
  "$([ -e "$REQ/lane-3.json" ] && echo 0 || echo 1)"
STUB_SELECT_MODE=fail bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: cooldown suppresses an immediate retry" \
  "$([ "$(calls)" = 1 ] && echo 0 || echo 1)"
# Simulate the cooldown expiring: remove the marker, next pass retries.
rm -f "$EGRESS_STATE_DIR/slots/3/select-failed"
bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: retry succeeds after the cooldown expires" \
  "$([ "$(calls)" = 2 ] && [ "$(slotready 3)" = true ] && [ ! -e "$REQ/lane-3.json" ] && echo 0 || echo 1)"

# ── manager: hygiene ─────────────────────────────────────────────────────
fresh
mkreq 4
touch -d '2 hours ago' "$REQ/lane-4.json"
bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: stale request is dropped without spending a selection" \
  "$([ "$(calls)" = 0 ] && [ ! -e "$REQ/lane-4.json" ] && echo 0 || echo 1)"
mkreq 0
mkreq bad
mkreq 99
bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: out-of-range/garbage request files are dropped" \
  "$([ "$(calls)" = 0 ] && [ -z "$(ls -A "$REQ")" ] && echo 0 || echo 1)"
mkdir -p "$EGRESS_STATE_DIR/slots/1"
printf 'relay:9.9.9.9:443\n' > "$EGRESS_STATE_DIR/slots/1/upstream"
bash "$WRITER" >/dev/null 2>&1
ck "R3780: existing lane 1 upstream survives a refresh" \
  "$([ "$(slotready 1)" = true ] && [ "$(slot 1 | jq -r '.upstream')" = 'relay:9.9.9.9:443' ] && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "exit-pool: FAIL"
  exit 1
fi
echo "exit-pool: PASS ($total checks)"
