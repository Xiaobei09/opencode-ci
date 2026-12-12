#!/usr/bin/env bash
# R3576: dynamic regression for the zero-message gateway preflight classifier.
#
# `egress-preflight-gateway.sh` runs BEFORE OpenCode spends a real message.
# Its one dangerous output is `reason=quota`: run-opencode.sh then writes the
# `stop` marker and ends the round. A bare 429 from a relay is a transient
# rate limit, NOT quota, and must not stop a healthy round (R2625 live
# finding). Conversely, swallowing a real FreeUsageLimitError wastes a full
# round on a path that cannot answer.
#
# Every http-code/body/header combination below runs the real script; only
# `curl` is a stub that emits the programmed response.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
GW="$HERE/egress-preflight-gateway.sh"
RUN="$HERE/run-opencode.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -f "$GW" ] || { echo "FAIL  gateway preflight exists"; echo "egress-preflight-gateway: FAIL"; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
REC="$tmp/args"
export REC

# Fake curl: write the programmed headers/body to the -D/-o targets and print
# the programmed http code. It also records every argv line for shape checks.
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
URL="http://stub.invalid/inference/v1/chat/completions"
out=""; rc=0

# run <proxy> <direct-mode> [timeout]
run() {
  local proxy="$1" direct="$2"
  shift 2
  out=$(HTTPS_PROXY="$proxy" https_proxy= EGRESS_GATEWAY_DIRECT="$direct" \
    EGRESS_GATEWAY_URL="$URL" EGRESS_GATEWAY_META="$META" \
    PATH="$tmp/bin:$PATH" bash "$GW" "$@" 2>/dev/null)
  rc=$?
}
code_of() { printf '%s' "${out%%$'\t'*}"; }
reason_of() { printf '%s' "${out##*$'\t'}"; }
check() { # msg expected-code expected-reason expected-rc
  ck "$1" "$([ "$(code_of)" = "$2" ] && [ "$(reason_of)" = "$3" ] && [ "$rc" -eq "$4" ] && echo 0 || echo 1)"
}
args_has() { grep -qxF -- "$1" "$REC"; }

# --- expected gateway rejections are healthy --------------------------------
FAKE_CODE=400 FAKE_BODY='' run "" 1
check "400 (malformed body rejected before inference) is ok" 400 ok 0
FAKE_CODE=422 run "" 1
check "422 is ok" 422 ok 0

# --- 200 is only trusted when the gateway proves it answered ----------------
FAKE_CODE=200 FAKE_HDR=$'HTTP/1.1 200 OK\r\nx-opencode-log-id: abc123\r\n' run "" 1
check "200 with a gateway log id is ok" 200 ok 0
FAKE_CODE=200 FAKE_HDR='' run "" 1
check "bare 200 (captive portal/cache) is not verified" 200 http_200 1

# --- the only reason that may stop the round --------------------------------
FAKE_CODE=429 FAKE_BODY='{"error":{"type":"FreeUsageLimitError"}}' run "" 1
check "429 whose body is FreeUsageLimitError is quota" 429 quota 1
FAKE_CODE=429 FAKE_BODY='{"error":{"type":"FreeUsageLimitError"}}' \
  FAKE_HDR=$'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\n' run "" 1
check "free-limit body + short Retry-After is a transient rate_limit" 429 rate_limit 1
FAKE_CODE=429 FAKE_BODY='{"error":{"message":"too many requests"}}' run "" 1
check "bare 429 is a transient rate_limit, never quota" 429 rate_limit 1
FAKE_CODE=429 FAKE_BODY='provider.free-limit reached' run "" 1
ck "the free-limit body marker is also recognized" \
  "$([ "$(reason_of)" = quota ] && echo 0 || echo 1)"

# --- transport vs http ------------------------------------------------------
for c in 500 502 503; do
  FAKE_CODE=$c FAKE_BODY='' run "" 1
  check "$c is transport (retryable, not http_$c)" "$c" transport 1
done
FAKE_CODE=000 FAKE_BODY='' run "" 1
check "000 (no response) is transport" 000 transport 1
FAKE_CODE="" run "" 1
check "empty curl output falls back to 000/transport" 000 transport 1
FAKE_CODE=403 run "" 1
check "403 stays http_403 (not transport, not quota)" 403 http_403 1
FAKE_CODE=404 run "" 1
check "404 stays http_404" 404 http_404 1

# --- Retry-After parsing ----------------------------------------------------
FAKE_CODE=429 FAKE_BODY='FreeUsageLimitError' FAKE_HDR=$'Retry-After: 42\r\n' run "" 1
ck "numeric Retry-After is preserved verbatim" "$(grep -qx 'retry_after=42' "$META" && echo 0 || echo 1)"
FAKE_CODE=429 FAKE_BODY='FreeUsageLimitError' FAKE_HDR=$'Retry-After: soon\r\n' run "" 1
ck "non-numeric, non-date Retry-After is dropped" "$(grep -qx 'retry_after=$' "$META" && echo 0 || echo 1)"
FAKE_CODE=429 FAKE_BODY='FreeUsageLimitError' run "" 1
ck "missing Retry-After leaves the meta value empty" "$(grep -qx 'retry_after=$' "$META" && echo 0 || echo 1)"

future=$(date -u -d "@$(( $(date +%s) + 120 ))" '+%a, %d %b %Y %H:%M:%S GMT')
FAKE_CODE=429 FAKE_BODY='FreeUsageLimitError' FAKE_HDR="Retry-After: $future"$'\r\n' run "" 1
ra=$(sed -n 's/^retry_after=//p' "$META" | head -1)
ck "HTTP-date Retry-After is converted to seconds (~120)" \
  "$([ -n "$ra" ] && [ "$ra" -ge 60 ] && [ "$ra" -le 600 ] && echo 0 || echo 1)"

# --- metadata ---------------------------------------------------------------
FAKE_CODE=429 FAKE_BODY='FreeUsageLimitError' FAKE_HDR=$'x-opencode-log-id: zz\r\n' run "" 1
ck "meta records mode=gateway and messages=0" \
  "$(grep -qx 'mode=gateway' "$META" && grep -qx 'messages=0' "$META" && echo 0 || echo 1)"
ck "meta records the parsed code/reason" \
  "$(grep -qx 'code=429' "$META" && grep -qx 'reason=quota' "$META" && echo 0 || echo 1)"
ck "meta records gateway_log_id and free_body flags" \
  "$(grep -qx 'gateway_log_id=1' "$META" && grep -qx 'free_body=1' "$META" && echo 0 || echo 1)"
FAKE_CODE=403 FAKE_BODY='denied' run "" 1
ck "meta body_bytes counts the response body" "$(grep -qx 'body_bytes=6' "$META" && echo 0 || echo 1)"

# --- request shape: malformed body, zero messages, selected proxy -----------
FAKE_CODE=400 FAKE_BODY='' run "" 1
ck "request is a POST to the configured completion URL" \
  "$(args_has POST && args_has "$URL" && echo 0 || echo 1)"
ck "request body is the single malformed byte (no message can be spent)" \
  "$(args_has --data-binary && args_has '{' && echo 0 || echo 1)"
ck "request uses the anonymous free-tier session headers" \
  "$(grep -qx 'Authorization: Bearer public' "$REC" && echo 0 || echo 1)"
ck "direct mode never reuses a stale environment proxy" \
  "$(args_has --noproxy && args_has '*' && ! grep -qx -- '-x' "$REC" && echo 0 || echo 1)"

FAKE_CODE=400 FAKE_BODY='' run "http://127.0.0.1:3128" 0
ck "proxy mode forces the selected local proxy with -x" \
  "$(grep -qx -- '-x' "$REC" && grep -qx 'http://127.0.0.1:3128' "$REC" && echo 0 || echo 1)"
ck "proxy mode clears NO_PROXY (--noproxy '')" \
  "$(grep -A1 -x -- '--noproxy' "$REC" | grep -qx '' && echo 0 || echo 1)"

FAKE_CODE=400 FAKE_BODY='' run "" 1
ck "default timeout is 8s" "$(grep -A1 -x -- '-m' "$REC" | grep -qx '8' && echo 0 || echo 1)"
FAKE_CODE=400 FAKE_BODY='' run "" 1 3
ck "explicit timeout argument wins" "$(grep -A1 -x -- '-m' "$REC" | grep -qx '3' && echo 0 || echo 1)"

# --- wiring: quota is the only stop trigger; everything else is advisory ----
ck "run-opencode stops the round only on reason=quota" \
  "$(grep -q 'if \[ "\$GWWHY" = "quota" \]' "$RUN" && echo 0 || echo 1)"
ck "run-opencode never classifies rate_limit itself (bare 429 keeps the round)" \
  "$(! grep -q 'rate_limit' "$RUN" && echo 0 || echo 1)"
ck "the gateway probe is advisory: its failure cannot abort the step" \
  "$(grep -q 'egress-preflight-gateway.sh" 8 .*|| true)' "$RUN" && echo 0 || echo 1)"
ck "a quota verdict writes the stop marker the host honors" \
  "$(grep -q '> "\$EGRESS_DIR/stop"' "$RUN" && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "egress-preflight-gateway: PASS"; else echo "egress-preflight-gateway: FAIL"; fi
exit "$fail"
