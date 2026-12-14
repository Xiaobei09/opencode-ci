#!/usr/bin/env bash
# R3847: local egress engine selection must fail safe.
# Locks: default curl; pump only with engine=pump AND exit-pool enabled=true
# AND node + pump.mjs available; corrupt/duplicate JSON must not sneak pump in.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="$ROOT/.github/scripts/egress-engine-lib.sh"
say() { printf '%s\n' "$*"; }
ck() { # <name> <expected> <actual>
  if [ "$2" = "$3" ]; then
    say "PASS $1"
  else
    say "FAIL $1 (want=$2 got=$3)"
    FAIL=$((FAIL + 1))
  fi
}
FAIL=0

TD="$(mktemp -d)"
trap 'rm -rf "$TD"' EXIT
export HOME="$TD/home"
export SESSIONS_DIR="$TD/sessions"
export SCRIPT_DIR="$ROOT/.github/scripts"
mkdir -p "$HOME/.config/opencode" "$SESSIONS_DIR/opencode/config/scripts/byte-pump"
ENGINE="$HOME/.config/opencode/egress-engine.json"
POOL="$HOME/.config/opencode/exit-pool.json"
PREF="$SESSIONS_DIR/opencode/config/scripts/byte-pump/pump.mjs"

# shellcheck source=/dev/null
. "$LIB"

engine() {
  POOL_ENABLED="${1:-1}" egress_engine_effective
}

reset() {
  rm -f "$ENGINE" "$POOL"
  printf 'pump\n' > "$PREF"
}

reset
ck "missing prefs => curl" curl "$(engine)"

printf '{"engine":"pump"}\n' > "$ENGINE"
ck "pump selected but pool missing => curl" curl "$(engine)"
printf '{"enabled":false}\n' > "$POOL"
ck "pump selected but pool off => curl" curl "$(engine)"
printf '{"enabled":"true"}\n' > "$POOL"
ck "pool enabled must be strict true => curl" curl "$(engine)"
printf '{"enabled":true}\n' > "$POOL"
ck "pump + pool on + script => pump" pump "$(engine)"
ck "pool capability off => curl" curl "$(POOL_ENABLED=0 egress_engine_effective)"

rm -f "$PREF"
ck "pump selected but pump.mjs missing => curl" curl "$(engine)"
printf 'pump\n' > "$PREF"

printf '{"engine":"curl"}\n' > "$ENGINE"
ck "explicit curl => curl" curl "$(engine)"
printf '{"engine":"PUMP"}\n' > "$ENGINE"
ck "engine is case-sensitive => curl" curl "$(engine)"
printf '{"engine":"pump","engine":"curl"}\n' > "$ENGINE"
ck "duplicate key: last value wins => curl" curl "$(engine)"
printf '{half\n' > "$ENGINE"
ck "corrupt engine JSON => curl" curl "$(engine)"
printf '{"engine":"pump"}\n' > "$ENGINE"
printf '{half\n' > "$POOL"
ck "corrupt pool JSON => curl" curl "$(engine)"

# The script path is also required at start time, not just selection time.
printf '{"enabled":true}\n' > "$POOL"
ck "pump_script resolves sessions checkout" "$PREF" "$(pump_script)"

say ""
if [ "$FAIL" -eq 0 ]; then
  say "egress-engine: all checks passed"
else
  say "egress-engine: $FAIL failed"
  exit 1
fi
