#!/usr/bin/env bash
# R3576: dynamic regression for the round-end quota re-probe exit contract.
#
# `egress-watch.sh` gates the quota stop on this script's exit code:
#   rc 0 -> keep the round alive (the current egress answered 200)
#   rc 1 -> current path still quota-limited, stop
#   rc 2 -> inconclusive, stop (never "assume ok")
#   rc 3 -> disabled by EGRESS_QUOTA_PROBE=0, stop
# A bug here either kills a healthy round on a diagnostic blip (too broad a
# 200 check) or spends a whole round on a dead path (too narrow). The real
# script runs here; only its sibling helpers and the network endpoints are
# stubs, so the argument handoff, meta contract and exit mapping are locked.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PROBE="$HERE/egress-quota-probe.sh"
WATCH="$HERE/egress-watch.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -f "$PROBE" ] || { echo "FAIL  quota probe exists"; echo "egress-quota-probe: FAIL"; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/bin" "$tmp/state"
SCRIPTS="$tmp/scripts"
SD="$tmp/state"
META="$SD/q.meta"
ZG_ARGS="$tmp/zg-args"
SERVER_ENV="$tmp/server-env"
STOPPED="$tmp/stopped"
REC="$tmp/curl-args"
export ZG_ARGS SERVER_ENV STOPPED REC

cp "$PROBE" "$SCRIPTS/egress-quota-probe.sh"
: > "$SCRIPTS/egress-lib.sh"          # the probe uses no lib function
: > "$tmp/bin/zengate"                # presence is all `command -v` needs
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/python3"
chmod +x "$tmp/bin/zengate" "$tmp/bin/python3"

cat > "$SCRIPTS/egress-probe-server.sh" <<'FAKE'
#!/usr/bin/env bash
case "${1:-}" in
  start)
    printf 'req_timeout_ms=%s\n' "${EGRESS_PROBE_REQUEST_TIMEOUT_MS:-}" > "$SERVER_ENV"
    exit "${FAKE_START_RC:-0}"
    ;;
  stop) printf 'stop\n' >> "$STOPPED" ;;
esac
exit 0
FAKE
chmod +x "$SCRIPTS/egress-probe-server.sh"

cat > "$SCRIPTS/egress-preflight-zengate.sh" <<'FAKE'
#!/usr/bin/env bash
: > "$ZG_ARGS"
for a in "$@"; do printf '%s\n' "$a" >> "$ZG_ARGS"; done
[ -n "${EGRESS_PREFLIGHT_META:-}" ] && printf 'retry_after=%s\n' "${FAKE_RA:-}" > "$EGRESS_PREFLIGHT_META"
printf '%s\t%s\n' "${FAKE_CODE-200}" "${FAKE_REASON-ok}"
FAKE
chmod +x "$SCRIPTS/egress-preflight-zengate.sh"

out=""
rc=0
run() {
  out=$(EGRESS_STATE_DIR="$SD" EGRESS_QUOTA_PROBE_META="$META" \
    PATH="$tmp/bin:$PATH" bash "$SCRIPTS/egress-quota-probe.sh" 2>/dev/null)
  rc=$?
}
meta_has() { grep -qxF -- "$1" "$META"; }
zg_arg() { sed -n "${1}p" "$ZG_ARGS"; }
reset() { rm -f "$SD/upstream" "$META" "$ZG_ARGS" "$STOPPED" "$SERVER_ENV"; }

# --- disabled ---------------------------------------------------------------
reset
EGRESS_QUOTA_PROBE=0 run
ck "EGRESS_QUOTA_PROBE=0 exits 3 (watcher stops)" "$([ "$rc" -eq 3 ] && echo 0 || echo 1)"
ck "disabled run leaves no stale meta behind" "$([ ! -s "$META" ] && echo 0 || echo 1)"
ck "disabled run never starts the probe server" "$([ ! -e "$SERVER_ENV" ] && echo 0 || echo 1)"

# --- environment guards -----------------------------------------------------
reset
PATH=/usr/bin:/bin EGRESS_STATE_DIR="$SD" EGRESS_QUOTA_PROBE_META="$META" \
  bash "$SCRIPTS/egress-quota-probe.sh" >/dev/null 2>&1
rc=$?
ck "missing zengate is inconclusive (rc 2), never ok" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
ck "missing zengate records result=inconclusive" "$(meta_has result=inconclusive && echo 0 || echo 1)"

# --- target parsing ---------------------------------------------------------
reset; run
ck "missing upstream file defaults to direct" "$(meta_has round_up=direct && echo 0 || echo 1)"
ck "the probe always targets the current egress" "$(meta_has probe_target=current && echo 0 || echo 1)"
ck "direct passes kind=direct and an empty target" \
  "$([ "$(zg_arg 1)" = direct ] && [ "$(zg_arg 2)" = "" ] && echo 0 || echo 1)"

reset; printf 'relay:203.0.113.9:8443\n' > "$SD/upstream"; run
ck "relay:<ip:port> is split into kind=relay target=<ip:port>" \
  "$([ "$(zg_arg 1)" = relay ] && [ "$(zg_arg 2)" = "203.0.113.9:8443" ] && echo 0 || echo 1)"
ck "relay meta records current_up verbatim" "$(meta_has current_up=relay:203.0.113.9:8443 && echo 0 || echo 1)"

reset; printf 'http:10.0.0.7:3128\n' > "$SD/upstream"; run
ck "http:<host:port> is split into kind=http target=<host:port>" \
  "$([ "$(zg_arg 1)" = http ] && [ "$(zg_arg 2)" = "10.0.0.7:3128" ] && echo 0 || echo 1)"

reset; printf 'relay:\n' > "$SD/upstream"; run
ck "a relay with no target is inconclusive (rc 2)" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
ck "a relay with no target says so in meta" \
  "$(grep -q 'note=current egress has no target' "$META" && echo 0 || echo 1)"
ck "a relay with no target never probes" "$([ ! -e "$ZG_ARGS" ] && echo 0 || echo 1)"

# --- verdict mapping (the stop gate) ---------------------------------------
reset; FAKE_CODE=200 FAKE_REASON=ok run
ck "reason=ok exits 0 (the only way to keep the round)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "reason=ok records result=current-ok" "$(meta_has result=current-ok && echo 0 || echo 1)"
ck "a 200 probe stops the server afterwards" "$(grep -qx stop "$STOPPED" && echo 0 || echo 1)"

reset; FAKE_CODE=429 FAKE_REASON=quota FAKE_RA=42 run
ck "reason=quota exits 1 (stop the round)" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "reason=quota records result=current-exhausted" "$(meta_has result=current-exhausted && echo 0 || echo 1)"
ck "reason=quota propagates retry_after" "$(meta_has retry_after=42 && echo 0 || echo 1)"
ck "reason=quota logs the code and reason" "$(grep -q 'code=429 reason=quota' <<< "$out" && echo 0 || echo 1)"

for r in transport http_500 body_error bad_kind; do
  reset; FAKE_CODE=000 FAKE_REASON="$r" run
  ck "reason=$r is inconclusive (rc 2), never ok" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
  ck "reason=$r records result=inconclusive" "$(meta_has result=inconclusive && echo 0 || echo 1)"
done

reset; FAKE_CODE="" FAKE_REASON="" run
ck "an empty probe response is inconclusive" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
ck "an empty probe response records code=000" "$(meta_has code=000 && echo 0 || echo 1)"

# --- probe server failure ---------------------------------------------------
reset; FAKE_START_RC=1 run
ck "probe server startup failure exits 2" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
ck "probe server startup failure is recorded" \
  "$(grep -q 'note=probe server unavailable' "$META" && echo 0 || echo 1)"
ck "probe server startup failure still stops the server" "$(grep -qx stop "$STOPPED" && echo 0 || echo 1)"

# --- timeout hygiene --------------------------------------------------------
reset; FAKE_CODE=200 FAKE_REASON=ok EGRESS_QUOTA_PROBE_TIMEOUT=abc run
ck "non-numeric timeout falls back to 15s" "$([ "$(zg_arg 3)" = 15 ] && echo 0 || echo 1)"
reset; FAKE_CODE=200 FAKE_REASON=ok EGRESS_QUOTA_PROBE_TIMEOUT=3 run
ck "a sub-10s timeout is clamped to 10s (zengate minimum)" "$([ "$(zg_arg 3)" = 10 ] && echo 0 || echo 1)"
ck "the probe server receives the clamped timeout in ms" \
  "$(grep -qx 'req_timeout_ms=10000' "$SERVER_ENV" && echo 0 || echo 1)"

# --- compatibility aliases --------------------------------------------------
reset; FAKE_CODE=429 FAKE_REASON=quota run
ck "R2625 alias keys (alt_up/alt_code/alt_reason/scope) remain" \
  "$(meta_has alt_up=direct && meta_has alt_code=429 && meta_has alt_reason=quota && meta_has scope=current-exhausted && echo 0 || echo 1)"

# --- wiring: only rc 0 keeps the round -------------------------------------
ck "the watcher keeps the round only on rc=0" \
  "$(grep -q 'if quota_probe_keeps_round "\$msg_at" "\$sid"; then' "$WATCH" && echo 0 || echo 1)"
ck "rc 1 and rc 2 both fall through to the quota stop" \
  "$(grep -q 'inconclusive or disabled (rc=\$rc); stopping this round' "$WATCH" && echo 0 || echo 1)"
ck "the watcher bounds the probe with a hard timeout" \
  "$(grep -q 'timeout 90 bash "\$SCRIPT_DIR/egress-quota-probe.sh"' "$WATCH" && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "egress-quota-probe: PASS"; else echo "egress-quota-probe: FAIL"; fi
exit "$fail"
