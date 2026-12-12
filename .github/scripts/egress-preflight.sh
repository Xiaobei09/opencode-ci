#!/usr/bin/env bash
# Preflight the exact OpenCode free-tier inference endpoint through one
# candidate egress. Exit 0 only when the endpoint answers 200 with a real
# completion (not a FreeUsageLimitError body).
#
# Usage: egress-preflight.sh <direct|relay|http> <target> [timeout-seconds]
#   relay <ip:port>  --connect-to opencode.ai:443:<ip>:<port> (TLS SNI kept)
#   http  <host:port> -x http://<host:port> (CONNECT proxy)
#   direct            no proxy
#
# Stdout: "<http-code>\t<reason>"
#   ok | quota | rate_limit | transport | http_<code> | body_error
#
# R3794: a 429 is only `quota` when the body itself is the provider's
# FreeUsageLimitError with a long reset window. A bare 429 (relay/edge throttle)
# or one carrying a short Retry-After is `rate_limit`; the selector must cool
# that candidate down briefly, not blacklist it for the daily window.
set -uo pipefail

KIND="${1:?usage: egress-preflight.sh <direct|relay|http> <target> [timeout]}"
TARGET="${2:-}"
TMO="${3:-15}"

BODY=$(mktemp)
HDR=$(mktemp)
trap 'rm -f "$BODY" "$HDR"' EXIT
META="${EGRESS_PREFLIGHT_META:-}"

unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy NO_PROXY no_proxy

make_sid() {
  local hex rnd
  hex=$(openssl rand -hex 6 2>/dev/null || od -An -N6 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  rnd=$(LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom 2>/dev/null | head -c 14 || true)
  printf 'ses_%s%s' "$hex" "$rnd"
}

PAYLOAD='{"model":"big-pickle","stream":true,"messages":[{"role":"user","content":"Say hello"}],"tools":[{"type":"function","function":{"name":"read","description":"Read a file","parameters":{"type":"object","properties":{"filePath":{"type":"string","description":"Path to the file to read"}},"required":["filePath"]}}}]}'

ARGS=(--noproxy '*')
case "$KIND" in
  direct) ;;
  relay)
    ip=${TARGET%:*}; port=${TARGET##*:}
    [ -n "$ip" ] && [ -n "$port" ] || { echo -e "000\ttransport"; exit 1; }
    ARGS+=(--connect-to "opencode.ai:443:$ip:$port")
    ;;
  http)
    [ -n "$TARGET" ] || { echo -e "000\ttransport"; exit 1; }
    ARGS=(-x "http://$TARGET")
    ;;
  *) echo -e "000\tbad_kind"; exit 64 ;;
esac

code=$(curl -sS -o "$BODY" -D "$HDR" -w '%{http_code}' -m "$TMO" "${ARGS[@]}" \
  -X POST "https://opencode.ai/inference/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -H "User-Agent: opencode/1.18.32" \
  -H "Authorization: Bearer public" \
  -H "x-opencode-session: $(make_sid)" \
  -d "$PAYLOAD" 2>/dev/null)
[ -n "$code" ] || code=000

# R2565: keep the provider's Retry-After for the selector's blacklist TTL.
ra=""
raw_ra=$(awk 'tolower($1)=="retry-after:" {gsub("\r",""); print $2}' "$HDR" 2>/dev/null | tail -1)
case "$raw_ra" in
  ''|*[!0-9]*) ;;
  *) ra="$raw_ra" ;;
esac
if [ -n "$META" ]; then
  printf 'retry_after=%s\n' "$ra" > "$META" 2>/dev/null || true
fi

free_body=0
grep -qiE 'FreeUsageLimit|free usage limit|provider\.free-limit' "$BODY" 2>/dev/null && free_body=1
SHORT_RA_MAX="${EGRESS_SHORT_RETRY_MAX:-300}"
case "$SHORT_RA_MAX" in ''|*[!0-9]*) SHORT_RA_MAX=300 ;; esac

reason="ok"
if [ "$code" = "429" ]; then
  if [ "$free_body" = "1" ] && { [ -z "$ra" ] || [ "$ra" -gt "$SHORT_RA_MAX" ] 2>/dev/null; }; then
    reason="quota"
  else
    reason="rate_limit"
  fi
elif [ "$code" = "000" ]; then
  reason="transport"
elif [ "$code" != "200" ]; then
  reason="http_$code"
elif grep -q 'FreeUsageLimitError' "$BODY" 2>/dev/null; then
  reason="body_error"
elif ! grep -q '"choices"\|data:' "$BODY" 2>/dev/null; then
  reason="body_error"
fi

printf '%s\t%s\n' "$code" "$reason"
[ "$reason" = "ok" ] && exit 0
exit 1
