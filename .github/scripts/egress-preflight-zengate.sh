#!/usr/bin/env bash
# Validate one egress candidate with zengate (real OpenCode, fresh session).
# The probe server must already be running; see egress-probe-server.sh.
#
# Usage: egress-preflight-zengate.sh <direct|relay|http> <target> [timeout]
# Stdout: "<http-code>\t<reason>"
#   ok | quota | rate_limit | transport | http_<code> | body_error
#
# R3794 (operator: a real turn 429s immediately while the probe seconds later is
# 200): a 429 is NOT automatically a spent daily bucket. Only a
# `FreeUsageLimitError` body with a long reset window is `quota`. A bare 429, or
# a free-limit body with a short Retry-After, is a transient `rate_limit` and
# must not blacklist a healthy egress as quota-exhausted.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=egress-lib.sh
. "$SCRIPT_DIR/egress-lib.sh"
PROBE_DIR="${EGRESS_PROBE_DIR:-$EGRESS_STATE_DIR/probe}"
ZG_PORT="${EGRESS_ZENGATE_PORT:-18083}"
KIND="${1:?usage: egress-preflight-zengate.sh <direct|relay|http> <target> [timeout]}"
TARGET="${2:-}"
TMO="${3:-20}"
# R3794: a free-limit body with a Retry-After at or below this many seconds is
# a transient throttle, not the daily bucket. Live daily windows are ~10.5h
# (36000-39000s); relay/edge short 429s carry 30s.
SHORT_RA_MAX="${EGRESS_SHORT_RETRY_MAX:-300}"
case "$SHORT_RA_MAX" in ''|*[!0-9]*) SHORT_RA_MAX=300 ;; esac
# R2511: probe the model the agent really uses, not a fixed big-pickle. The
# free quota is per model; a mismatched probe can return 200 while the real
# session immediately fails with provider.free-limit.
MODEL="${EGRESS_PROBE_MODEL:-$(egress_probe_model)}"
echo "zengate preflight model=$MODEL messages=1 (this consumes one free message; a 200 only proves >=1 remained before the probe)" >&2
META="${EGRESS_PREFLIGHT_META:-}"
# R2565: a cache/proxy that replays a canned "OK" must not pass as a real
# provider completion. Ask for a fresh nonce and verify it appears in the
# content; this also proves the request traversed the candidate tunnel.
NONCE="$(date +%s%N)-${RANDOM}"
WANT="OK-${NONCE}"

case "$KIND" in
  direct) UP="direct" ;;
  relay)  [ -n "$TARGET" ] || { printf '000\ttransport\n'; exit 1; }; UP="relay:$TARGET" ;;
  http)   [ -n "$TARGET" ] || { printf '000\ttransport\n'; exit 1; }; UP="http:$TARGET" ;;
  *) printf '000\tbad_kind\n'; exit 64 ;;
esac

printf '%s\n' "$UP" > "$PROBE_DIR/upstream"
epoch=$(($(cat "$PROBE_DIR/epoch" 2>/dev/null || echo 0) + 1))
printf '%s\n' "$epoch" > "$PROBE_DIR/epoch"
# The probe proxy polls epoch every 0.4s. Wait for the tunnel close before the
# next request so it cannot reuse the previous candidate's provider connection.
sleep 0.8

HDR=$(mktemp)
BODY_FILE=$(mktemp)
trap 'rm -f "$HDR" "$BODY_FILE"' EXIT
REQ_TMO="$TMO"
if [ "${EGRESS_PROBE_BIG:-0}" = "1" ]; then
  # R2598 (D8): a 4k probe cannot prove that a shared relay has enough of its
  # per-IP bucket left for one resumed turn (~100k prompt tokens). Live tests
  # showed relays that answer the 4k probe with 200 but 429 the next real turn,
  # while other relays served two consecutive ~86k-token requests. Send the
  # same context size as a real turn so "200" means "can serve a turn".
  #
  # This costs one real provider request (~86k tokens in live measurement), so
  # it is opt-in (EGRESS_BIG_PROBE=1) and runs only after direct failed. By
  # default the selector uses the zero-message path preflight; the first real
  # turn is the quota test.
  FILLER="$PROBE_DIR/filler.txt"
  WANT_BYTES="${EGRESS_BIG_PROBE_BYTES:-400000}"
  if [ ! -s "$FILLER" ] || [ "$(wc -c < "$FILLER" 2>/dev/null || echo 0)" -lt "$WANT_BYTES" ]; then
    python3 - "$FILLER" "$WANT_BYTES" <<'PY' 2>/dev/null || true
import sys
path, want = sys.argv[1], int(sys.argv[2])
unit = "The quick brown fox jumps over the lazy dog while the CI runner waits for the provider. "
with open(path, "w", encoding="utf-8") as f:
    while f.tell() < want:
        f.write(unit)
PY
  fi
  if [ ! -s "$FILLER" ]; then
    printf '000\tprobe_setup\n'
    exit 1
  fi
  jq -nc --rawfile ctx "$FILLER" --arg m "$MODEL" --arg want "$WANT" \
    '{model:$m,stream:false,max_tokens:32,messages:[{role:"user",content:("Long context (the repetition is intentional; it makes this request the same size as a real resumed turn):\n" + $ctx + "\nEnd of context. Reply with exactly: " + $want)}]}' > "$BODY_FILE"
  REQ_TMO="${EGRESS_BIG_PROBE_REQUEST_TIMEOUT:-50}"
  echo "zengate big preflight body=$(wc -c < "$BODY_FILE" 2>/dev/null || echo ?) bytes model=$MODEL" >&2
else
  jq -nc --arg m "$MODEL" --arg want "$WANT" \
    '{model:$m,stream:false,max_tokens:32,messages:[{role:"user",content:("Reply with exactly: " + $want)}]}' > "$BODY_FILE"
fi
raw=$(curl -sS -m "$REQ_TMO" --noproxy '*' -D "$HDR" -w '\n%{http_code}' \
  -H 'Content-Type: application/json' --data-binary @"$BODY_FILE" \
  "http://127.0.0.1:${ZG_PORT}/v1/chat/completions" 2>/dev/null || true)
code=${raw##*$'\n'}
js=${raw%$'\n'*}
[ -n "$code" ] || code=000
content=$(printf '%s' "$js" | jq -r '.choices[0].message.content // empty' 2>/dev/null || true)
err=$(printf '%s' "$js" | jq -r '.error.message // empty' 2>/dev/null || true)
errtype=$(printf '%s' "$js" | jq -r '.error.type // empty' 2>/dev/null || true)
all="$js $err"
# Only the provider's own error fields prove the daily bucket is gone. Do not
# grep the completion content: a model explaining this bug can echo the phrase.
free_body=0
printf '%s %s' "$err" "$errtype" | grep -qiE 'FreeUsageLimit|free usage limit|provider\.free-limit' && free_body=1

# R2565: preserve the provider's Retry-After so the selector can blacklist an
# exhausted egress for the real reset window instead of a fixed 6h.
ra=""
if [ -s "$HDR" ]; then
  # R3084: keep the whole value. An HTTP-date contains spaces
  # ("Wed, 21 Oct 2026 07:28:00 GMT"); splitting on whitespace leaves only
  # "Wed," and the date conversion below silently drops the reset window.
  raw_ra=$(awk 'tolower($1)=="retry-after:" {sub(/^[^:]*:[ \t]*/, ""); gsub("\r", ""); print}' "$HDR" | tail -1)
  if [ -n "$raw_ra" ]; then
    case "$raw_ra" in
      *[!0-9]*)
        _e=$(date -u -d "$raw_ra" +%s 2>/dev/null || true)
        if [ -n "$_e" ]; then
          ra=$((_e - $(egress_now)))
          [ "$ra" -lt 0 ] && ra=0
        fi
        ;;
      *) ra="$raw_ra" ;;
    esac
  fi
fi
reason=ok
if [ "$code" = "200" ] && printf '%s' "$content" | grep -qF "$NONCE"; then
  reason=ok
elif [ "$free_body" = "1" ] && { [ -z "$ra" ] || [ "$ra" -gt "$SHORT_RA_MAX" ] 2>/dev/null; }; then
  # The provider's own free-limit body with a long (or absent) reset window:
  # this egress really is out of the daily bucket.
  reason=quota
elif [ "$code" = "429" ]; then
  # Bare 429, or a free-limit body with a short Retry-After: transient throttle.
  # Never blacklist it for the daily window.
  reason=rate_limit
elif [ "$code" = "000" ] || [ "$code" = "502" ] || [ "$code" = "503" ] || [ "$code" = "504" ] \
     || printf '%s' "$all" | grep -qiE 'ECONN|ETIMEDOUT|timed out|socket|connect|network'; then
  reason=transport
elif [ "$code" != "200" ]; then
  reason="http_${code}"
else
  reason=body_error
fi

if [ -n "$META" ]; then
  {
    printf 'mode=zengate\n'
    printf 'messages=1\n'
    printf 'retry_after=%s\n' "${ra:-}"
    printf 'nonce=%s\n' "$NONCE"
    printf 'code=%s\n' "$code"
    printf 'reason=%s\n' "$reason"
    printf 'big=%s\n' "${EGRESS_PROBE_BIG:-0}"
    printf 'body_bytes=%s\n' "$(wc -c < "$BODY_FILE" 2>/dev/null || echo 0)"
    # R2619: the probe is NOT free, and the free tier meters messages, not
    # prompt tokens. zengate injects the OpenCode system prompt, so even
    # max_tokens=32 consumes one message (~4k prompt tokens in a live
    # measurement). A 200 only proves ">=1 message remained *at probe time*";
    # if the real turn precedes the probe, the probe cannot have caused the
    # real turn's 429. Record the token usage for diagnostics.
    printf 'tokens=%s\n' "$(printf '%s' "$js" | jq -r '.usage.total_tokens // empty' 2>/dev/null)"
  } > "$META" 2>/dev/null || true
fi

printf '%s\t%s\n' "$code" "$reason"
[ "$reason" = "ok" ] && exit 0
exit 1
