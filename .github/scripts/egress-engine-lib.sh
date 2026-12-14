#!/usr/bin/env bash
# R3847: select the local egress listener engine (curl gateway vs byte pump).
#
# The bridge owns the menu preference; this library is the CI-side reader and
# must fail safe:
#   · missing/corrupt preference           -> curl
#   · exit-pool switch not strictly true   -> curl (pump is never activated)
#   · node or pump.mjs unavailable         -> curl
#   · only `engine:"pump"` + pool on       -> pump
#
# Callers set HOME, SESSIONS_DIR, SCRIPT_DIR and POOL_ENABLED before sourcing;
# the test overrides EGRESS_ENGINE_PREF/EXIT_POOL_PREF with a temp HOME.
EGRESS_ENGINE_PREF="${EGRESS_ENGINE_PREF:-$HOME/.config/opencode/egress-engine.json}"
EXIT_POOL_PREF="${EXIT_POOL_PREF:-$HOME/.config/opencode/exit-pool.json}"

exit_pool_user_enabled() {
  command -v jq >/dev/null 2>&1 || return 1
  jq -e '.enabled == true' "$EXIT_POOL_PREF" >/dev/null 2>&1
}

egress_engine_pref() {
  local engine=""
  if command -v jq >/dev/null 2>&1; then
    engine=$(jq -r '.engine // empty' "$EGRESS_ENGINE_PREF" 2>/dev/null || true)
  fi
  case "$engine" in
    pump|curl) printf '%s' "$engine" ;;
    *) printf 'curl' ;;
  esac
}

pump_script() {
  local p
  for p in "${SESSIONS_DIR:-}/opencode/config/scripts/byte-pump/pump.mjs" \
           "$HOME/.config/opencode/scripts/byte-pump/pump.mjs" \
           "$SCRIPT_DIR/byte-pump/pump.mjs"; do
    [ -n "$p" ] && [ -s "$p" ] && { printf '%s' "$p"; return 0; }
  done
  return 1
}

egress_engine_effective() {
  if [ "${POOL_ENABLED:-0}" = "1" ] \
    && exit_pool_user_enabled \
    && [ "$(egress_engine_pref)" = "pump" ] \
    && command -v node >/dev/null 2>&1 \
    && pump_script >/dev/null; then
    printf 'pump'
  else
    printf 'curl'
  fi
}
