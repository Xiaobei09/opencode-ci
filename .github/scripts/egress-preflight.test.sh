#!/usr/bin/env bash
# R3576: dynamic regression for the one-message egress preflight classifier.
#
# `egress-preflight.sh` is the selector's authoritative probe for a single
# candidate: its (code, reason) pair decides which relay is used, and
# `reason=quota` blacklists that candidate for the reset window. Two failure
# modes matter:
#   - calling a 429/transport failure `ok` selects a dead path;
#   - calling a 200 with a FreeUsageLimitError body `ok` spends a real message
#     on a path that cannot answer.
# The script is also the only place that builds the relay/http transport
# arguments, so the request shape is locked here too.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PRE="$HERE/egress-preflight.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -x "$PRE" ] || { echo "FAIL  preflight is executable"; echo "egress-preflight: FAIL"; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
REC="$tmp/args"
export REC

cat > "$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
: > "$REC"
prev=""
hdr=""
body=""
for a in "$@"; do
  printf '%s\n' "$a" >> "$REC"
  case "$prev" in
    -D) hdr="$a" ;;
    -o) body="$a" ;;
  esac
  prev="$a"
done
[ -n "$hdr" ] && printf '%s' "${FAKE_HDR:-}" > "$hdr"
[ -n "$body" ] && printf '%s' "${FAKE_BODY:-}" > "$body"
printf '%s' "${FAKE_CODE-000}"
FAKE
chmod +x "$tmp/bin/curl"

META="$tmp/meta"
out=""
rc=0
run() { # run <kind> <target> [timeout]
  out=$(EGRESS_PREFLIGHT_META="$META" PATH="$tmp/bin:$PATH" \
    http_proxy="http://stale.invalid:1" https_proxy="http://stale.invalid:1" \
    HTTP_PROXY="http://stale.invalid:1" ALL_PROXY="http://stale.invalid:1" \
    bash "$PRE" "$@" 2>/dev/null)
  rc=$?
}
code_of() { printf '%s' "${out%%$'\t'*}"; }
reason_of() { printf '%s' "${out##*$'\t'}"; }
check() { ck "$1" "$([ "$(code_of)" = "$2" ] && [ "$(reason_of)" = "$3" ] && [ "$rc" -eq "$4" ] && echo 0 || echo 1)"; }
rec_has() { grep -qxF -- "$1" "$REC"; }
next_after() { grep -A1 -xF -- "$1" "$REC" | sed -n 2p; }

# --- verdicts ---------------------------------------------------------------
FAKE_CODE=200 FAKE_BODY='{"choices":[{"message":{"content":"hi"}}]}' run direct ""
check "200 with choices is ok" 200 ok 0
FAKE_CODE=200 FAKE_BODY='data: {"delta":{"content":"hi"}}' run direct ""
check "200 streaming (SSE data:) is ok" 200 ok 0
FAKE_CODE=200 FAKE_BODY='{"error":{"type":"FreeUsageLimitError"}}' run direct ""
check "200 whose body is FreeUsageLimitError is body_error" 200 body_error 1
FAKE_CODE=200 FAKE_BODY='<html>captive portal</html>' run direct ""
check "200 without choices/SSE is body_error" 200 body_error 1
FAKE_CODE=200 FAKE_BODY='' run direct ""
check "200 with an empty body is body_error" 200 body_error 1
FAKE_CODE=429 FAKE_BODY='{}' run direct ""
check "bare 429 is rate_limit, never quota" 429 rate_limit 1
FAKE_CODE=429 FAKE_BODY='{"type":"error","error":{"type":"FreeUsageLimitError"}}' \
  FAKE_HDR=$'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 38000\r\n' run direct ""
check "free-limit body + daily Retry-After is quota" 429 quota 1
FAKE_CODE=429 FAKE_BODY='{"type":"error","error":{"type":"FreeUsageLimitError"}}' \
  FAKE_HDR=$'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\n' run direct ""
check "free-limit body + 30s Retry-After is rate_limit" 429 rate_limit 1
FAKE_CODE=429 FAKE_BODY='{"type":"error","error":{"type":"FreeUsageLimitError"}}' run direct ""
check "free-limit body without Retry-After is quota" 429 quota 1
FAKE_CODE=000 FAKE_BODY='' run direct ""
check "000 is transport" 000 transport 1
FAKE_CODE="" run direct ""
check "empty curl output falls back to 000/transport" 000 transport 1
FAKE_CODE=401 run direct ""
check "401 stays http_401" 401 http_401 1
FAKE_CODE=503 run direct ""
check "503 stays http_503 (selector decides, not this probe)" 503 http_503 1

# --- transport argument construction ---------------------------------------
FAKE_CODE=200 FAKE_BODY='data:' run relay "203.0.113.9:8443"
check "relay target keeps SNI: 200 is ok" 200 ok 0
ck "relay uses --connect-to opencode.ai:443:<ip>:<port>" \
  "$([ "$(next_after --connect-to)" = "opencode.ai:443:203.0.113.9:8443" ] && echo 0 || echo 1)"
ck "relay does not use an http proxy" "$(! rec_has -x && echo 0 || echo 1)"

FAKE_CODE=200 FAKE_BODY='data:' run http "127.0.0.1:8080"
ck "http uses -x http://<host:port>" \
  "$([ "$(next_after -x)" = "http://127.0.0.1:8080" ] && echo 0 || echo 1)"

FAKE_CODE=200 FAKE_BODY='data:' run direct ""
ck "direct disables any environment proxy with --noproxy '*'" \
  "$([ "$(next_after --noproxy)" = "*" ] && echo 0 || echo 1)"
ck "stale *_proxy env values are unset, never forwarded" \
  "$(! grep -q 'stale.invalid' "$REC" && echo 0 || echo 1)"

FAKE_CODE=200 FAKE_BODY='data:' run relay ""
check "relay with no target is 000/transport" 000 transport 1
fail_kind_out=$(PATH="$tmp/bin:$PATH" bash "$PRE" bogus "" 2>/dev/null); fail_kind_rc=$?
ck "unknown kind is 000/bad_kind and exit 64" \
  "$([ "$fail_kind_out" = $'000\tbad_kind' ] && [ "$fail_kind_rc" -eq 64 ] && echo 0 || echo 1)"

# --- request shape ----------------------------------------------------------
FAKE_CODE=200 FAKE_BODY='data:' run direct ""
ck "the request is a POST to the exact inference endpoint" \
  "$(rec_has POST && rec_has 'https://opencode.ai/inference/v1/chat/completions' && echo 0 || echo 1)"
ck "the payload asks big-pickle and streams" \
  "$(grep -q '"model":"big-pickle"' "$REC" && grep -q '"stream":true' "$REC" && echo 0 || echo 1)"
sid=$(sed -n 's/^x-opencode-session: //p' "$REC" | head -1)
ck "each probe carries a unique ses_ session id" \
  "$(printf '%s' "$sid" | grep -qE '^ses_[0-9a-f]{12}[a-z0-9]{14}$' && echo 0 || echo 1)"
FAKE_CODE=200 FAKE_BODY='data:' run direct ""
sid2=$(sed -n 's/^x-opencode-session: //p' "$REC" | head -1)
ck "two probes never reuse the same session id" \
  "$([ -n "$sid" ] && [ -n "$sid2" ] && [ "$sid" != "$sid2" ] && echo 0 || echo 1)"
ck "default timeout is 15s" "$([ "$(next_after -m)" = "15" ] && echo 0 || echo 1)"
FAKE_CODE=200 FAKE_BODY='data:' run direct "" 4
ck "explicit timeout argument wins" "$([ "$(next_after -m)" = "4" ] && echo 0 || echo 1)"

# --- Retry-After (digits only here; the selector needs a clean TTL) ---------
FAKE_CODE=429 FAKE_HDR=$'Retry-After: 90\r\n' run direct ""
ck "numeric Retry-After is written to the meta file" \
  "$([ "$(sed -n 's/^retry_after=//p' "$META" | head -1)" = "90" ] && echo 0 || echo 1)"
FAKE_CODE=429 FAKE_HDR=$'Retry-After: Wed, 21 Oct 2026 07:28:00 GMT\r\n' run direct ""
ck "HTTP-date Retry-After is not mistaken for seconds" \
  "$([ "$(sed -n 's/^retry_after=//p' "$META" | head -1)" = "" ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "egress-preflight: PASS"; else echo "egress-preflight: FAIL"; fi
exit "$fail"
