#!/usr/bin/env bash
# R3584: dynamic regression for `select-egress-step.sh`.
#
# This step is the gate between "select an egress" and "run a round". It is
# the only place that:
#   - turns a failed selection into a clean stop (and deletes the stale
#     exit-proxy/env handoff so the next run cannot silently reuse it);
#   - classifies the failure reason the operator sees (quota / path probe /
#     generic) -- a wrong bucket sends them debugging the wrong layer;
#   - verifies that selection wrote BOTH the state file and the proxy env
#     handoff (a green selection with no env used to mean a direct round);
#   - decides quota-tail recovery, which must only fire on a *changed* egress
#     and must not be suppressed by a merely waiting rollover request.
#
# Until now the file had only three static greps (in tg-notify.test.sh). The
# behaviour below is proven by running it against a fake `select-proxy.sh` in a
# throwaway workspace with a temp HOME -- no network, no real round.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SEL="$HERE/select-egress-step.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/sel-egress.XXXXXX")"
trap 'rm -rf "$TD"' EXIT

# A throwaway workspace whose select-proxy.sh is fully under test control.
WS="$TD/ws"
mkdir -p "$WS/.github/scripts"
cat > "$WS/.github/scripts/select-proxy.sh" <<'STUB'
#!/usr/bin/env bash
# Fake selector: behaviour is chosen by STUB_MODE, state by the caller's env.
set +e
printf 'stub select-proxy mode=%s\n' "${STUB_MODE:-ok-direct}"
if [ -s "$RUNNER_TEMP/exit-proxy.prev.json" ]; then
  printf 'prev-seen\n' > "$RUNNER_TEMP/stub-prev.txt"
else
  printf 'prev-missing\n' > "$RUNNER_TEMP/stub-prev.txt"
fi
j() { mkdir -p "$HOME/.config/opencode"; printf '%s\n' "$1" > "$HOME/.config/opencode/exit-proxy.json"; }
e() { printf '%s\n' "$1" > "$RUNNER_TEMP/exit-proxy.env"; }
case "${STUB_MODE:-ok-direct}" in
  fail-quota)
    echo "[egress-select] ERROR: direct free-quota exhausted; no relay answered" >&2
    exit 5 ;;
  fail-path)
    echo "[egress-select] ERROR: nc says: no candidate passed the path probe" >&2
    exit 4 ;;
  fail-generic)
    echo "boom: everything is down" >&2
    exit 3 ;;
  ok-direct)
    j '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}'
    e 'HTTPS_PROXY=http://127.0.0.1:18080'
    exit 0 ;;
  ok-direct2)
    j '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.8"}'
    e 'HTTPS_PROXY=http://127.0.0.1:18080'
    exit 0 ;;
  ok-unknown)
    j '{"kind":"direct","upstream":"direct","egress_ip":"unknown"}'
    e 'HTTPS_PROXY=http://127.0.0.1:18080'
    exit 0 ;;
  ok-proxy)
    j '{"kind":"relay","upstream":"http:10.0.0.9:8080","egress_ip":"198.51.100.9","direct_ip":"203.0.113.7"}'
    e 'HTTPS_PROXY=http://127.0.0.1:18080'
    exit 0 ;;
  ok-proxy2)
    j '{"kind":"relay","upstream":"http:10.0.0.9:8080","egress_ip":"198.51.100.10","direct_ip":"203.0.113.7"}'
    e 'HTTPS_PROXY=http://127.0.0.1:18080'
    exit 0 ;;
  ok-proxy-unknownip)
    j '{"kind":"relay","upstream":"http:10.0.0.9:8080","egress_ip":"unknown","direct_ip":"203.0.113.7"}'
    e 'HTTPS_PROXY=http://127.0.0.1:18080'
    exit 0 ;;
  ok-proxy-sameip-unknown)
    j '{"kind":"relay","upstream":"http:10.0.0.9:8080","egress_ip":"unknown","direct_ip":"203.0.113.7"}'
    e 'HTTPS_PROXY=http://127.0.0.1:18080'
    exit 0 ;;
  ok-nojson)
    e 'HTTPS_PROXY=http://127.0.0.1:18080'
    exit 0 ;;
  ok-noenv)
    j '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}'
    exit 0 ;;
  ok-badenv)
    j '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}'
    e 'HTTP_PROXY=http://127.0.0.1:18080'
    exit 0 ;;
esac
echo "unknown STUB_MODE" >&2
exit 99
STUB
chmod +x "$WS/.github/scripts/select-proxy.sh"

# R3770: the optional extra lane selector is invoked only after the canonical
# handoff is proven; its failure must stay a warning, never fail the round.
cat > "$WS/.github/scripts/select-extra-egress.sh" <<'STUB'
#!/usr/bin/env bash
set +e
printf '%s\n' "${EXTRA_STUB_MODE:-ok}" > "$RUNNER_TEMP/extra-called.txt"
if [ "${EXTRA_STUB_MODE:-ok}" = "fail" ]; then
  echo "[egress-extra] stub failure"
  exit 2
fi
printf '%s\n' '{"slots":[]}' > "$HOME/.config/opencode/exit-slots.json"
exit 0
STUB
chmod +x "$WS/.github/scripts/select-extra-egress.sh"

export GITHUB_WORKSPACE="$WS"
export RUNNER_TEMP="$TD/rt"
export GITHUB_ENV="$TD/github-env"
export GITHUB_OUTPUT="$TD/github-out"
mkdir -p "$RUNNER_TEMP"
unset CI_QUOTA_TAIL_RECOVER PRE_OPENCODE_T0 ROLLOVER_ON_429 HALT_RELEASE_PATH
unset ROLLOVER_REQUEST_DIR LOOP_CTL_PATH ROLLOVER_SEED_DIR

fresh() { # fresh HOME + clean env/output + empty egress dir
  export HOME="$TD/home-$1"
  rm -rf "$HOME" "$RUNNER_TEMP/egress"
  mkdir -p "$HOME/.config/opencode" "$RUNNER_TEMP/egress"
  : > "$GITHUB_ENV"
  : > "$GITHUB_OUTPUT"
  rm -f "$RUNNER_TEMP/exit-proxy.env" "$RUNNER_TEMP/stub-prev.txt" "$RUNNER_TEMP/extra-called.txt"
}

stale() { # files a failed selection must delete
  printf '%s\n' '{"kind":"direct","upstream":"direct","egress_ip":"10.9.9.9"}' \
    > "$HOME/.config/opencode/exit-proxy.json"
  printf '%s\n' 'HTTPS_PROXY=http://127.0.0.1:1' > "$RUNNER_TEMP/exit-proxy.env"
  printf '%s\n' 'https://old' > "$RUNNER_TEMP/egress/upstream"
  printf '%s\n' 'old' > "$RUNNER_TEMP/egress/candidates.tsv"
}

envget() { grep -F "$1=" "$GITHUB_ENV" 2>/dev/null | tail -1 | cut -d= -f2-; }
outget() { grep -F "$1=" "$GITHUB_OUTPUT" 2>/dev/null | tail -1 | cut -d= -f2-; }
gone()  { [ ! -e "$1" ] && echo 0 || echo 1; }

run() {
  STUB_MODE="$1" bash "$SEL" > "$TD/stdout" 2>&1
  rc=$?
  printf '%s' "$TD/stdout" > "$TD/last-stdout"
}

# ---------------------------------------------------------------- failures
fresh fq
stale
run fail-quota
ck "quota failure exits 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "quota failure reason names the exhausted direct quota" \
  "$(printf '%s' "$(outget reason)" | grep -q 'direct free-quota exhausted' && echo 0 || echo 1)"
ck "quota failure deletes the stale exit-proxy state" "$(gone "$HOME/.config/opencode/exit-proxy.json")"
ck "quota failure deletes the stale proxy handoff env" "$(gone "$RUNNER_TEMP/exit-proxy.env")"
ck "quota failure deletes the stale egress upstream" "$(gone "$RUNNER_TEMP/egress/upstream")"
ck "quota failure deletes the stale candidates table" "$(gone "$RUNNER_TEMP/egress/candidates.tsv")"
ck "failed selection never advertises an egress tail" "$([ -z "$(envget CI_EGRESS_TAIL)" ] && echo 0 || echo 1)"
ck "quota failure still reports a stop reason via ::error::" \
  "$(grep -q '::error::egress selection failed' "$TD/stdout" && echo 0 || echo 1)"

fresh fp
stale
run fail-path
ck "path-probe failure exits 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "path-probe failure reason names the path probe" \
  "$(printf '%s' "$(outget reason)" | grep -q 'path probe' && echo 0 || echo 1)"
ck "path-probe failure deletes the stale selection" "$(gone "$HOME/.config/opencode/exit-proxy.json")"

fresh fg
stale
run fail-generic
ck "generic failure exits 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "generic failure reason says no candidate answered 200" \
  "$(printf '%s' "$(outget reason)" | grep -q 'no egress candidate answered 200' && echo 0 || echo 1)"
ck "generic failure deletes the stale selection" "$(gone "$HOME/.config/opencode/exit-proxy.json")"

# ------------------------------------------------------- success with holes
fresh njson
run ok-nojson
ck "success without exit-proxy state exits 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "missing state is named in the reason" \
  "$(printf '%s' "$(outget reason)" | grep -q 'exit-proxy state is missing' && echo 0 || echo 1)"
ck "missing state does not advertise an egress tail" "$([ -z "$(envget CI_EGRESS_TAIL)" ] && echo 0 || echo 1)"

fresh nenv
# a real selector would have written the state file; the egress dir may still
# hold the previous run's upstream marker.
printf '%s\n' 'https://old' > "$RUNNER_TEMP/egress/upstream"
printf '%s\n' 'old' > "$RUNNER_TEMP/egress/candidates.tsv"
run ok-noenv
ck "success without proxy handoff env exits 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "missing handoff env is named in the reason" \
  "$(printf '%s' "$(outget reason)" | grep -q 'handoff env is missing/incomplete' && echo 0 || echo 1)"
ck "missing handoff env deletes the state file too" "$(gone "$HOME/.config/opencode/exit-proxy.json")"
ck "missing handoff env deletes the stale egress upstream" "$(gone "$RUNNER_TEMP/egress/upstream")"

fresh benv
run ok-badenv
ck "handoff env without the HTTPS_PROXY loopback line exits 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "wrong handoff env deletes the state file" "$(gone "$HOME/.config/opencode/exit-proxy.json")"

# ------------------------------------------------------------ happy paths
fresh direct
run ok-direct
ck "clean direct selection exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "no previous egress leaves quota-tail recovery off" "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 0 ] && echo 0 || echo 1)"
ck "direct tail line shows the single egress IP" \
  "$([ "$(envget CI_EGRESS_TAIL)" = "🌐 direct · 出口 203.0.113.7" ] && echo 0 || echo 1)"
ck "selector output is echoed into the step log" \
  "$(grep -q 'stub select-proxy mode=ok-direct' "$TD/stdout" && echo 0 || echo 1)"
ck "quota-tail decision is logged once with prev/new" \
  "$(grep -q 'quota-tail recover: prev=none' "$TD/stdout" && echo 0 || echo 1)"
ck "success writes exactly one quota-recover line" \
  "$([ "$(grep -c '^RESUME_ONCE_QUOTA_RECOVER=' "$GITHUB_ENV")" -eq 1 ] && echo 0 || echo 1)"
ck "R3770: extra lane selector runs after a proven canonical handoff" \
  "$([ "$(cat "$RUNNER_TEMP/extra-called.txt" 2>/dev/null)" = "ok" ] && echo 0 || echo 1)"

fresh extrafail
EXTRA_STUB_MODE=fail run ok-direct
ck "R3770: a failed extra lane stays non-fatal (canonical round exits 0)" \
  "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "R3770: the extra-lane failure is a visible warning" \
  "$(grep -q 'extra egress unavailable' "$TD/stdout" && echo 0 || echo 1)"
ck "R3770: canonical handoff env survives the extra-lane failure" \
  "$(grep -q '^HTTPS_PROXY=http://127\.0\.0\.1:' "$RUNNER_TEMP/exit-proxy.env" && echo 0 || echo 1)"

fresh extradisabled
EGRESS_EXTRA_SLOTS=0 run ok-direct
ck "R3770: EGRESS_EXTRA_SLOTS=0 skips the extra selector" \
  "$([ ! -e "$RUNNER_TEMP/extra-called.txt" ] && echo 0 || echo 1)"

fresh prox
run ok-proxy
ck "proxied tail line adds upstream and the direct IP" \
  "$([ "$(envget CI_EGRESS_TAIL)" = "🌐 relay (http:10.0.0.9:8080) · 出口 198.51.100.9 · 直连 203.0.113.7" ] && echo 0 || echo 1)"
ck "proxied selection with no previous state keeps recovery off" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 0 ] && echo 0 || echo 1)"

fresh unk
run ok-unknown
ck "unknown egress IP stays a visible placeholder" \
  "$([ "$(envget CI_EGRESS_TAIL)" = "🌐 direct · 出口 unknown" ] && echo 0 || echo 1)"
ck "unknown egress IP on a fresh run proves no change" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 0 ] && echo 0 || echo 1)"

# --------------------------------------------------------- change detection
fresh same
printf '%s\n' '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
run ok-direct
ck "previous egress is captured before selection overwrites it" \
  "$([ "$(cat "$RUNNER_TEMP/stub-prev.txt" 2>/dev/null)" = prev-seen ] && echo 0 || echo 1)"
ck "same upstream and same IP is not an egress change" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 0 ] && echo 0 || echo 1)"
ck "same egress does not advertise quota-tail recovery" \
  "$(! printf '%s' "$(envget CI_EGRESS_TAIL)" | grep -q '额度尾恢复' && echo 0 || echo 1)"

fresh difip
printf '%s\n' '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
run ok-direct2
ck "same upstream but a different known IP is an egress change" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 1 ] && echo 0 || echo 1)"
ck "changed egress marks the tail line as recoverable" \
  "$(printf '%s' "$(envget CI_EGRESS_TAIL)" | grep -q '额度尾恢复' && echo 0 || echo 1)"

fresh uppr
printf '%s\n' '{"kind":"relay","upstream":"http:10.0.0.9:8080","egress_ip":"198.51.100.9","direct_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
run ok-proxy2
ck "same upstream with a new known IP is an egress change" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 1 ] && echo 0 || echo 1)"

fresh unkprev
printf '%s\n' '{"kind":"relay","upstream":"http:10.0.0.9:8080","egress_ip":"unknown","direct_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
run ok-proxy-sameip-unknown
ck "unknown IP on either side cannot prove a change" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 0 ] && echo 0 || echo 1)"

# R3153: unknown is a placeholder, not an identity. A *known* previous IP vs an
# unknown new IP (same upstream) must NOT count as a change, and vice versa.
fresh unknew
printf '%s\n' '{"kind":"relay","upstream":"http:10.0.0.9:8080","egress_ip":"198.51.100.9","direct_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
run ok-proxy-unknownip
ck "known -> unknown IP (same upstream) is not a provable change" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 0 ] && echo 0 || echo 1)"

fresh unkold
printf '%s\n' '{"kind":"relay","upstream":"http:10.0.0.9:8080","egress_ip":"unknown","direct_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
run ok-proxy
ck "unknown -> known IP (same upstream) is not a provable change" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 0 ] && echo 0 || echo 1)"

# R3153 regression in the other direction: a *changed upstream* still counts.
fresh upchg
printf '%s\n' '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
run ok-proxy
ck "a different upstream alone is an egress change" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 1 ] && echo 0 || echo 1)"

# ------------------------------------------------------------- QR switches
fresh modeoff
printf '%s\n' '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
printf '%s\n' '{"mode":"off"}' > "$HOME/.config/opencode/quota-recover.json"
run ok-proxy
ck "menu mode=off disables recovery even on a changed egress" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 0 ] && echo 0 || echo 1)"

fresh modejunk
printf '%s\n' '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
printf '%s\n' '{"mode":"garbage"}' > "$HOME/.config/opencode/quota-recover.json"
run ok-proxy
ck "an unknown menu mode falls back to auto" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 1 ] && echo 0 || echo 1)"

fresh envoff
printf '%s\n' '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
export CI_QUOTA_TAIL_RECOVER=0
run ok-proxy
unset CI_QUOTA_TAIL_RECOVER
ck "CI_QUOTA_TAIL_RECOVER=0 disables recovery on a changed egress" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 0 ] && echo 0 || echo 1)"

# ------------------------------------------------------- rollover requests
fresh roact
printf '%s\n' '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
mkdir -p "$HOME/.config/opencode/rollover-requests"
printf '%s\n' '{"bots":[{"id":"bot5"}]}' > "$HOME/.config/opencode/tg-bots.json"
printf '%s\n' '{"front":"ses_A"}' > "$HOME/.config/opencode/tg-chats.json"
now_ms=$(date +%s%3N)
printf '%s\n' "{\"ts\":$now_ms,\"sid\":\"ses_A\"}" \
  > "$HOME/.config/opencode/rollover-requests/ses_A.json"
run ok-proxy
ck "an actionable rollover is shown on the tail line" \
  "$(printf '%s' "$(envget CI_EGRESS_TAIL)" | grep -q '换会话待处理' && echo 0 || echo 1)"
ck "an actionable rollover does not block quota-tail recovery (R2665)" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 1 ] && echo 0 || echo 1)"

fresh rowait
printf '%s\n' '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
mkdir -p "$HOME/.config/opencode/rollover-requests"
printf '%s\n' '{"bots":[{"id":"bot5"}]}' > "$HOME/.config/opencode/tg-bots.json"
printf '%s\n' '{"front":"ses_A"}' > "$HOME/.config/opencode/tg-chats.json"
printf '%s\n' "{\"ts\":$now_ms,\"sid\":\"ses_ORPHAN\"}" \
  > "$HOME/.config/opencode/rollover-requests/ses_ORPHAN.json"
run ok-proxy
ck "an orphan (waiting) request is not advertised as actionable" \
  "$(! printf '%s' "$(envget CI_EGRESS_TAIL)" | grep -q '换会话待处理' && echo 0 || echo 1)"
ck "a waiting request does not suppress recovery" \
  "$([ "$(envget RESUME_ONCE_QUOTA_RECOVER)" = 1 ] && echo 0 || echo 1)"

fresh rostale
printf '%s\n' '{"kind":"direct","upstream":"direct","egress_ip":"203.0.113.7"}' \
  > "$HOME/.config/opencode/exit-proxy.json"
mkdir -p "$HOME/.config/opencode/rollover-requests"
printf '%s\n' '{"bots":[{"id":"bot5"}]}' > "$HOME/.config/opencode/tg-bots.json"
printf '%s\n' '{"front":"ses_A"}' > "$HOME/.config/opencode/tg-chats.json"
old_ms=$((now_ms - 90000000))
printf '%s\n' "{\"ts\":$old_ms,\"sid\":\"ses_A\"}" \
  > "$HOME/.config/opencode/rollover-requests/ses_A.json"
run ok-proxy
ck "an expired (>24h) request is not actionable" \
  "$(! printf '%s' "$(envget CI_EGRESS_TAIL)" | grep -q '换会话待处理' && echo 0 || echo 1)"

# ---------------------------------------------------------------- timing
fresh timing
export PRE_OPENCODE_T0=$(($(date +%s) - 42))
run ok-direct
unset PRE_OPENCODE_T0
ck "setup timing is reported when the round provides a start time" \
  "$(grep -q 'setup timing: pre-opencode .*s' "$TD/stdout" && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "select-egress-step: PASS ($total checks)"; else echo "select-egress-step: FAIL ($total checks)"; fi
exit "$fail"
