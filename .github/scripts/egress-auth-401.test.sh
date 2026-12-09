#!/usr/bin/env bash
# R3565: classify provider.auth 401 explicitly (credential problem, not an
# egress block).
#
# A 403 means the exit is blocked by Cloudflare and switching egress is correct.
# A 401 means the provider rejected the credential; switching exits cannot help
# and blacklisting a healthy exit would only burn candidates. Before this, the
# watcher's case arms only matched 403 shapes, so a 401 produced no log line at
# all and the operator had to ask why the exit never changed.
#
# Coverage:
#   - pure status classification for both line shapes;
#   - a REAL watcher run: a 401 line logs the credential explanation once,
#     writes no stop marker and blacklists nothing;
#   - a REAL watcher run: a 403 line still takes the block path (stop marker),
#     is never misclassified as a credential error, and asks the host to stop.
#
# The 403 run ends the round by design and calls
# `pkill -f 'opencode --standalone'`. Inside a developer shell that pattern can
# match the host agent itself, so each sandbox prepends a recording no-op
# `pkill`; the stop path is still proven by the stop marker and that log.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WATCH="$HERE/egress-watch.sh"
WF="$(cd "$HERE/../.." && pwd)/.github/workflows/iterate.yml"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export EGRESS_STATE_DIR="$tmp/lib-state"
export EGRESS_USAGE="$tmp/lib-usage.json"
export EGRESS_BLACKLIST="$tmp/lib-bl.json"
export EGRESS_DIRECT_BLOCK="$tmp/lib-direct.json"
export EGRESS_STATE_FILE="$tmp/lib-exit.json"
# shellcheck source=egress-lib.sh
. "$HERE/egress-lib.sh"

card401='Provider request failed with HTTP 401 (POST https://opencode.ai/inference/openai/v1/chat/completions)'
card403='Provider request failed with HTTP 403 (POST https://opencode.ai/inference/openai/v1/chat/completions)'
json401='{"error":{"type":"provider.auth","message":"invalid api key","status":401}}'
json403='{"error":{"type":"provider.auth","message":"Provider request failed with HTTP 403","status":403}}'

ck "card 401 line classifies as 401" \
  "$([ "$(egress_auth_status_from_line "$card401")" = "401" ] && echo 0 || echo 1)"
ck "card 403 line classifies as 403" \
  "$([ "$(egress_auth_status_from_line "$card403")" = "403" ] && echo 0 || echo 1)"
ck "structured 401 payload classifies as 401" \
  "$([ "$(egress_auth_status_from_line "$json401")" = "401" ] && echo 0 || echo 1)"
ck "structured 403 payload classifies as 403" \
  "$([ "$(egress_auth_status_from_line "$json403")" = "403" ] && echo 0 || echo 1)"
ck "unrelated line classifies as empty" \
  "$([ -z "$(egress_auth_status_from_line 'provider tunnel closed')" ] && echo 0 || echo 1)"

start_watcher() { # $1 = sandbox dir
  local sb="$1"
  mkdir -p "$sb/bin"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/pkill.log"\nexit 0\n' "$sb" > "$sb/bin/pkill"
  chmod +x "$sb/bin/pkill"
  : > "$sb/run.log"; : > "$sb/proxy.log"; : > "$sb/plugin.log"
  (
    export PATH="$sb/bin:$PATH"
    export EGRESS_STATE_DIR="$sb/state" EGRESS_STATE_FILE="$sb/exit.json"
    export EGRESS_USAGE="$sb/usage.json" EGRESS_BLACKLIST="$sb/bl.json"
    export EGRESS_DIRECT_BLOCK="$sb/direct.json"
    export EGRESS_WATCH_SNAPSHOT=1 EGRESS_WATCH_TAIL_FROM_END=1
    export EGRESS_STOP_DRAIN_SECONDS=0
    export EGRESS_WATCH_SKIP_EGRESS_PROBE="${WATCH_SKIP_PROBE:-0}"
    export NO_PROGRESS_STOP_SECONDS=999999 NO_OUTPUT_STOP_SECONDS=999999
    exec setsid bash "$WATCH" "$sb/run.log" "$sb/proxy.log" "$sb/plugin.log"
  ) >/dev/null 2>&1 &
  printf '%s' "$!"
}
stop_watcher() { # $1 = pid (leader of its own session/group)
  kill -TERM "-$1" 2>/dev/null || kill -TERM "$1" 2>/dev/null
  sleep 1
  kill -KILL "-$1" 2>/dev/null || kill -KILL "$1" 2>/dev/null
  wait "$1" 2>/dev/null
}

sb401="$tmp/401"
pid=$(start_watcher "$sb401")
sleep 2
printf '%s\n' "$card401" >> "$sb401/run.log"
sleep 1
printf '%s\n' "$card401" >> "$sb401/run.log"   # repaint: must not double-log
sleep 2
stop_watcher "$pid"
wl401="$sb401/state/watch.log"
ck "401 line logs the credential explanation" \
  "$(grep -qF 'provider credential rejected (HTTP 401' "$wl401" && echo 0 || echo 1)"
ck "401 log says switching exits cannot help" \
  "$(grep -qF 'not an egress block; switching exits cannot help' "$wl401" && echo 0 || echo 1)"
ck "401 is logged once even when the card repaints" \
  "$([ "$(grep -cF 'provider credential rejected' "$wl401")" = "1" ] && echo 0 || echo 1)"
ck "401 writes no stop marker (round continues)" \
  "$([ ! -f "$sb401/state/stop" ] && echo 0 || echo 1)"
ck "401 blacklists no exit" \
  "$([ ! -f "$sb401/bl.json" ] || [ "$(jq -r '(.entries // {}) | length' "$sb401/bl.json" 2>/dev/null || echo x)" = "0" ] && echo 0 || echo 1)"

# --- real watcher run: 403 still takes the block path ------------------------
WATCH_SKIP_PROBE=1
sb403="$tmp/403"
pid=$(start_watcher "$sb403")
sleep 2
printf '%s\n' "$card403" >> "$sb403/run.log"
for _ in $(seq 1 30); do [ -f "$sb403/state/stop" ] && break; sleep 0.5; done
stop_watcher "$pid"
wl403="$sb403/state/watch.log"
ck "403 still writes the provider-auth-403 stop marker" \
  "$(grep -qF 'provider auth 403' "$sb403/state/stop" 2>/dev/null && echo 0 || echo 1)"
ck "403 is not misclassified as a credential error" \
  "$(! grep -qF 'provider credential rejected' "$wl403" && echo 0 || echo 1)"
ck "403 block path asks the host to stop (sandbox pkill shim recorded it)" \
  "$(grep -qF 'opencode --standalone' "$sb403/pkill.log" 2>/dev/null && echo 0 || echo 1)"

# --- wiring locks ------------------------------------------------------------
ck "watcher routes 401 lines to the credential handler" \
  "$(grep -qF 'Provider request failed with HTTP 401' "$WATCH" && echo 0 || echo 1)"
ck "watcher marks the credential log as once-per-watcher" \
  "$(grep -qF 'provider_auth_credential_logged' "$WATCH" && echo 0 || echo 1)"
ck "credential handler never blacklists" \
  "$(! grep -A6 'handle_provider_auth_credential()' "$WATCH" | grep -qF 'blacklist_selected' && echo 0 || echo 1)"
ck "workflow registers egress-auth-401.test.sh" \
  "$(grep -qF 'egress-auth-401.test.sh' "$WF" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "egress-auth-401: FAIL"
  exit 1
fi
echo "egress-auth-401: PASS"
