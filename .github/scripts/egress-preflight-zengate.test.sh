#!/usr/bin/env bash
# R3794: dynamic regression for the one-message zengate preflight classifier.
#
# CI evidence: a real turn 429'd 0.5s after it started, then the zengate probe
# on the SAME egress returned 200 seconds later. A probe cannot cause an earlier
# 429, so `429 => quota` was mislabeling transient throttles as an exhausted
# daily bucket. Only the provider's own FreeUsageLimitError with a long reset
# window is quota; a bare 429, or a short Retry-After, is `rate_limit` and must
# not blacklist the egress for the daily window.
#
# The real script runs; only `curl` is a stub that emits the programmed reply.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ZG="$HERE/egress-preflight-zengate.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -x "$ZG" ] || { echo "FAIL  zengate preflight is executable"; echo "egress-preflight-zengate: FAIL"; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/probe"

# Fake curl: honour -D/--data-binary, optionally echo the request nonce as the
# completion content, and finish with `\n<code>` like `-w '\n%{http_code}'`.
cat > "$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
prev=""
hdr=""
data=""
for a in "$@"; do
  case "$prev" in
    -D) hdr="$a" ;;
    --data-binary) data="${a#@}" ;;
  esac
  prev="$a"
done
[ -n "$hdr" ] && printf '%s' "${FAKE_HDR:-}" > "$hdr"
body="${FAKE_BODY:-}"
if [ "${FAKE_ECHO_NONCE:-0}" = "1" ] && [ -n "$data" ] && [ -s "$data" ]; then
  nonce=$(sed -nE 's/.*OK-([0-9]+-[0-9]+).*/\1/p' "$data" | head -1)
  body=$(jq -cn --arg n "OK-$nonce" '{choices:[{message:{content:$n}}]}')
fi
printf '%s\n%s' "$body" "${FAKE_CODE-000}"
FAKE
chmod +x "$tmp/bin/curl"

META="$tmp/meta"
out=""
rc=0
run() {
  out=$(EGRESS_STATE_DIR="$tmp/state" EGRESS_PROBE_DIR="$tmp/probe" \
    EGRESS_PROBE_MODEL=test-model EGRESS_ZENGATE_PORT=1 \
    EGRESS_PREFLIGHT_META="$META" PATH="$tmp/bin:$PATH" \
    bash "$ZG" direct "" 5 2>/dev/null)
  rc=$?
}
code_of() { printf '%s' "${out%%$'\t'*}"; }
reason_of() { printf '%s' "${out##*$'\t'}"; }
check() { ck "$1" "$([ "$(code_of)" = "$2" ] && [ "$(reason_of)" = "$3" ] && [ "$rc" -eq "$4" ] && echo 0 || echo 1)"; }
free429='{"type":"error","error":{"type":"FreeUsageLimitError","message":"Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going."}}'
long_hdr=$'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 38000\r\n'
short_hdr=$'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\n'
bare429='{"type":"error","error":{"type":"RateLimitError","message":"Too many requests"}}'

# --- verdicts ---------------------------------------------------------------
FAKE_CODE=200 FAKE_ECHO_NONCE=1 run
check "200 with the fresh nonce is ok" 200 ok 0
FAKE_CODE=200 FAKE_BODY='{"choices":[{"message":{"content":"cached OK"}}]}' run
check "200 without the nonce is body_error" 200 body_error 1
FAKE_CODE=429 FAKE_BODY="$free429" FAKE_HDR="$long_hdr" run
check "free-limit body + 10.6h Retry-After is quota" 429 quota 1
FAKE_CODE=429 FAKE_BODY="$free429" FAKE_HDR="$short_hdr" run
check "free-limit body + 30s Retry-After is rate_limit" 429 rate_limit 1
FAKE_CODE=429 FAKE_BODY="$free429" run
check "free-limit body without Retry-After is quota" 429 quota 1
FAKE_CODE=429 FAKE_BODY="$bare429" run
check "bare 429 is rate_limit, never quota" 429 rate_limit 1
FAKE_CODE=429 FAKE_BODY='{}' run
check "429 with an empty body is rate_limit" 429 rate_limit 1
FAKE_CODE=502 FAKE_BODY='' run
check "502 is transport" 502 transport 1
FAKE_CODE=000 FAKE_BODY='' run
check "000 is transport" 000 transport 1

# --- short-window override --------------------------------------------------
EGRESS_SHORT_RETRY_MAX=20 FAKE_CODE=429 FAKE_BODY="$free429" FAKE_HDR="$short_hdr" run
check "EGRESS_SHORT_RETRY_MAX=20: a 30s hint is quota" 429 quota 1
FAKE_HDR=$'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 10\r\n' \
  EGRESS_SHORT_RETRY_MAX=20 FAKE_CODE=429 FAKE_BODY="$free429" run
check "EGRESS_SHORT_RETRY_MAX=20: a 10s hint is rate_limit" 429 rate_limit 1
EGRESS_SHORT_RETRY_MAX=20 FAKE_CODE=429 FAKE_BODY="$free429" FAKE_HDR="$long_hdr" run
check "EGRESS_SHORT_RETRY_MAX=20: a 38000s hint is still quota" 429 quota 1

# --- metadata ---------------------------------------------------------------
FAKE_CODE=429 FAKE_BODY="$free429" FAKE_HDR="$long_hdr" run
ck "meta records the classified reason" "$(grep -qx 'reason=quota' "$META" 2>/dev/null && echo 0 || echo 1)"
ck "meta records the provider reset window" "$(grep -qx 'retry_after=38000' "$META" 2>/dev/null && echo 0 || echo 1)"

# --- the old blanket rule is gone ------------------------------------------
ck "the classifier separates free-limit bodies from bare 429s" \
  "$(grep -q 'free_body=1' "$ZG" && grep -q 'reason=rate_limit' "$ZG" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "egress-preflight-zengate: FAIL"
  exit 1
fi
echo "egress-preflight-zengate: PASS"
