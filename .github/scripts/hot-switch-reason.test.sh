#!/usr/bin/env bash
# R3488: dynamic matrix for the hot-switch reason decision.
#
# Operator: "不合理，热切换也可以解决这个问题，所以改吧" -- a provider.auth 403 /
# Cloudflare Edge IP Restricted must try an in-run egress hot switch before
# falling back to the ~8-minute CI relay. This test exercises the pure helper
# directly (no network, no OpenCode) and locks:
#   - a request wins over any stop marker
#   - request `reason` decides the label (manual / provider-cooldown /
#     provider-transport); missing/invalid reason falls back to manual
#   - quota/free-limit keeps the existing reason
#   - the three real 403 shapes map to provider-auth-403-edge-ip
#   - a bare "403" (git/Telegram) must NOT arm a hot switch
#   - round-end.json quota is the last fallback; an unrelated marker is relay
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=hot-switch-reason.sh
. "$HERE/hot-switch-reason.sh"

TD="$(mktemp -d)"
trap 'rm -rf "$TD"' EXIT
bad=0
total=0
ck() {
  total=$((total + 1))
  if [ "$2" = "$3" ]; then
    printf 'PASS  %s => %s\n' "$1" "$3"
  else
    printf 'FAIL  %s => got %s, want %s\n' "$1" "$2" "$3"
    bad=$((bad + 1))
  fi
}

# Fresh fixture for every case: $TD/<n>/{egress,runner}
newcase() {
  CASE="$TD/c$1"
  mkdir -p "$CASE/egress" "$CASE/runner"
}
run() { hot_switch_reason_for "$CASE/egress" "$CASE/runner"; }

newcase 1
ck "no markers -> relay" "$(run)" ""

newcase 2
printf '%s\n' '{"at":1}' > "$CASE/egress/hot-switch.request"
ck "manual request -> manual" "$(run)" "manual"

newcase 3
printf '%s\n' '{"at":1}' > "$CASE/egress/hot-switch.request"
printf '%s\n' 'quota 429 on 1.2.3.4' > "$CASE/egress/stop"
ck "manual beats quota stop" "$(run)" "manual"

newcase 4
printf '%s\n' 'quota 429 / free usage limit' > "$CASE/egress/stop"
ck "quota stop -> quota" "$(run)" "quota"

newcase 5
printf '%s\n' 'provider.free-limit 429' > "$CASE/egress/stop"
ck "provider.free-limit stop -> quota" "$(run)" "quota"

newcase 6
printf '%s\n' 'provider auth 403 / Cloudflare Edge IP Restricted on the selected egress (upstream=relay:1.2.3.4); stopping OpenCode' > "$CASE/egress/stop"
ck "watcher 403 stop -> provider-auth" "$(run)" "provider-auth-403-edge-ip"

newcase 7
printf '%s\n' 'Provider request failed with HTTP 403 (POST https://opencode.ai/inference/openai/v1/chat/completions)' > "$CASE/egress/stop"
ck "TUI HTTP 403 stop -> provider-auth" "$(run)" "provider-auth-403-edge-ip"

newcase 8
printf '%s\n' 'upstream answered error code: 1034 (Edge IP Restricted)' > "$CASE/egress/stop"
ck "1034 stop -> provider-auth" "$(run)" "provider-auth-403-edge-ip"

newcase 9
printf '%s\n' 'git push returned 403 Forbidden; not an egress block' > "$CASE/egress/stop"
ck "bare 403 text -> relay (no over-match)" "$(run)" ""

newcase 10
printf '%s\n' 'git push returned 403 Forbidden; not an egress block' > "$CASE/egress/stop"
printf '%s\n' '{"reason":"quota 429","success":false}' > "$CASE/runner/round-end.json"
ck "round-end quota is the last fallback" "$(run)" "quota"

newcase 11
printf '%s\n' 'provider.auth 403 on 1.2.3.4' > "$CASE/egress/stop"
printf '%s\n' '{"reason":"quota 429","success":false}' > "$CASE/runner/round-end.json"
ck "stop auth wins over round-end quota" "$(run)" "provider-auth-403-edge-ip"

newcase 12
printf '%s\n' '{"reason":"three consecutive egress failures","success":false}' > "$CASE/runner/round-end.json"
ck "unrelated round-end -> relay" "$(run)" ""

newcase 13
printf '%s\n' 'provider auth 403 on relay:1.2.3.4 (short watcher text)' > "$CASE/egress/stop"
ck "space form provider auth -> provider-auth" "$(run)" "provider-auth-403-edge-ip"

# R3685: the bridge request carries a reason; only missing/invalid reasons
# keep the old manual label (operator: "为什么显示为手动换出口").
newcase 14
printf '%s\n' '{"at":1,"reason":"provider-cooldown"}' > "$CASE/egress/hot-switch.request"
ck "cooldown request -> provider-cooldown" "$(run)" "provider-cooldown"

newcase 15
printf '%s\n' '{"at":1,"reason":"provider-transport"}' > "$CASE/egress/hot-switch.request"
ck "transport request -> provider-transport" "$(run)" "provider-transport"

newcase 16
printf '%s\n' '{"at":1,"reason":"manual"}' > "$CASE/egress/hot-switch.request"
ck "explicit manual reason stays manual" "$(run)" "manual"

newcase 17
printf '%s\n' 'not json' > "$CASE/egress/hot-switch.request"
ck "unreadable request -> manual fallback" "$(run)" "manual"

newcase 18
printf '%s\n' '{"reason":"Provider Cooldown!"}' > "$CASE/egress/hot-switch.request"
ck "invalid reason chars -> manual fallback" "$(run)" "manual"

newcase 19
printf '%s\n' '{"reason":"provider-coolDown"}' > "$CASE/egress/hot-switch.request"
ck "reason is lowercased" "$(run)" "provider-cooldown"

newcase 20
printf '%s\n' '{"at":1,"reason":"provider-cooldown"}' > "$CASE/egress/hot-switch.request"
printf '%s\n' 'quota 429 on 1.2.3.4' > "$CASE/egress/stop"
ck "cooldown request beats quota stop" "$(run)" "provider-cooldown"

# R3801: if the watcher could not write the request, the wall stop text alone
# must still arm the in-run switch. Only the literal provider.transport is a
# wall; the generic 3-transport-failure stop keeps its relay behavior.
newcase 21
printf '%s\n' 'provider.transport wall twice within 600s on the selected egress (upstream=relay:1.2.3.4); stopping OpenCode' > "$CASE/egress/stop"
ck "provider wall stop -> provider-transport" "$(run)" "provider-transport"

newcase 22
printf '%s\n' 'three consecutive egress transport failures (last=connect, upstream=relay:1.2.3.4)' > "$CASE/egress/stop"
ck "generic transport-failure stop still relays" "$(run)" ""

ck "missing dirs do not crash" "$(hot_switch_reason_for "$TD/nope" "$TD/nope2")" ""

echo
if [ "$bad" -ne 0 ]; then
  echo "hot-switch-reason: $((total - bad))/$total passed, $bad failed" >&2
  exit 1
fi
echo "hot-switch-reason: all $total cases passed"
