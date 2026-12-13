#!/usr/bin/env bash
# R3577: dynamic regression for the rollover/stop gate library.
#
# `rollover-pending.sh` answers one question for four different callers:
# "can this run actually consume the queued session switch?" A wrong `no`
# for a real request suppresses nothing but double-recovers (resume-once and
# Option C both fire); a wrong `yes` suppresses quota-tail recovery AND the
# loop-pause guard, which is how the loop deadlocks (R2665: "waiting requests
# suppressed recovery forever"). The functions are pure file readers, so every
# gate is exercised here with real JSON on a fake HOME.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
LIB="$HERE/rollover-pending.sh"
WATCH="$HERE/egress-watch.sh"
RUN="$HERE/run-opencode.sh"
YML="$HERE/../workflows/iterate.yml"
. "$HERE/fixtures/tg.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -f "$LIB" ] || { echo "FAIL  library exists"; echo "rollover-pending: FAIL"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP  jq is required"; echo "rollover-pending: SKIP"; exit 0; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
H="$tmp/home"
OC="$H/.config/opencode"

unset ROLLOVER_ON_429 LOOP_CTL_PATH HALT_RELEASE_PATH ROLLOVER_REQUEST_DIR ROLLOVER_SEED_DIR ROLLOVER_SEED_DOA_WINDOW_MS

reset() { rm -rf "$H"; mkdir -p "$OC/rollover-requests" "$OC/rollover-seeds"; }
json() {
  case "$1" in
    tg-bots.json) fx_tg_bots "$OC" "$2" ;;
    tg-token-invalid.json) fx_tg_token_invalid "$OC" "$2" ;;
    loop-ctl.json) fx_tg_loop_ctl "$OC" "$2" ;;
    *) fx_write "$OC/$1" "$2" ;;
  esac
}
# R3784: bridge-written per-session exit assignment (lane 0 = canonical).
assign() { # assign <file> <sid> <lane> [at]
  local file="$1" sid="$2" lane="$3" at="${4:-1000}"
  [ -s "$OC/$file" ] || printf '{"sessions":{}}\n' > "$OC/$file"
  jq --arg sid "$sid" --argjson lane "$lane" --argjson at "$at" \
    '.sessions[$sid] = {lane:$lane, provider:(if $lane == 0 then "opencode" else "opencode-x\($lane)" end), reason:"tick", at:$at}' \
    "$OC/$file" > "$OC/$file.tmp" && mv "$OC/$file.tmp" "$OC/$file"
}

# chat <target-file> <front> <pinned> <halted-json> [off|on] [mode]
chat_to() {
  local file="$1" front="$2" pinned="$3" halted="$4" sw="${5:-on}" mode="${6:-}"
  local bot="-" body
  case "$file" in
    tg-chats-bot6.json) bot="bot6" ;;
    tg-chats.json) bot="-" ;;
  esac
  body=$(jq -n --arg f "$front" --arg p "$pinned" --argjson h "$halted" \
        --arg sw "$sw" --arg m "$mode" '
    {front:$f, pinned:$p, halted:$h}
    + (if $sw == "off" then {rollover429:false} else {} end)
    + (if $m == "" then {} else {sessionMode:$m} end)')
  fx_tg_chat "$OC" "$bot" "$body"
}
chat() { chat_to tg-chats.json "$@"; }
chat6() { chat_to tg-chats-bot6.json "$@"; }
both_bots() { json tg-bots.json '{"bots":[{"id":"primary"},{"id":"bot6"}]}'; }

out=""; rc=0
call() {
  out=$(HOME="$H" bash -c '. "$0"; "$@"' "$LIB" "$@" 2>/dev/null)
  rc=$?
}

expect() { # expect <rc> <label> <fn> [args...]
  local want="$1" label="$2"; shift 2
  call "$@"
  if [ "$rc" -eq "$want" ]; then echo "PASS  $label"; else echo "FAIL  $label (rc=$rc, want $want; out=$out)"; fail=1; fi
}
expect_out() {
  local want="$1" label="$2"; shift 2
  call "$@"
  if [ "$out" = "$want" ]; then echo "PASS  $label"; else echo "FAIL  $label (out=$out, want $want)"; fail=1; fi
}

# --- registry -> state file mapping ----------------------------------------
reset; both_bots
chat ses_A "" '[]'
chat6 ses_B "" '[]'
expect 0 "registry: primary's front is actionable" rollover_sid_actionable ses_A
expect 0 "registry: the second bot's state file is consulted" rollover_sid_actionable ses_B
expect 1 "registry: a session nobody owns is not actionable" rollover_sid_actionable ses_ZZZZ
expect 1 "a non-session id is never actionable" rollover_sid_actionable not-a-session

# --- offline bots -----------------------------------------------------------
reset; both_bots; chat ses_A "" '[]'; chat6 ses_B "" '[]'
expect 1 "no token-invalid file: the bot is online" bot_is_offline primary
json tg-token-invalid.json '{"bots":[{"id":"bot6"}]}'
expect 0 "a bot in the token-invalid list is offline" bot_is_offline bot6
expect 1 "another bot stays online" bot_is_offline primary
expect 1 "an empty id is never offline" bot_is_offline ""
json tg-token-invalid.json '{"bots":'
call bot_is_offline bot6
ck "a corrupt token-invalid file is fail-open (any non-zero = online)" \
  "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"

# --- actionable: switches ------------------------------------------------
reset; both_bots; chat ses_A "" '[]'
expect 0 "healthy owner: actionable" rollover_sid_actionable ses_A
chat ses_A "" '[]' off
expect 1 "per-bot rollover429=false: waiting, not actionable" rollover_sid_actionable ses_A
expect 1 "manual=true does not override the per-bot switch" rollover_sid_actionable ses_A true false false
chat ses_A "" '[]'
json tg-token-invalid.json '{"bots":[{"id":"primary"}]}'
expect 1 "offline owner: not actionable" rollover_sid_actionable ses_A
expect 1 "manual=true does not override an offline bot" rollover_sid_actionable ses_A true false false

# --- actionable: loop stop and halts -------------------------------------
reset; both_bots; chat ses_A "" '[]'
json loop-ctl.json '{"stopped":true}'
expect 1 "global /loop stop: not actionable" rollover_sid_actionable ses_A
expect 0 "a real user turn bypasses the loop stop" rollover_sid_actionable ses_A false true false
expect 0 "an in-flight continuation bypasses the loop stop" rollover_sid_actionable ses_A false false true
expect 1 "a user turn with no bypass flags stays blocked" rollover_sid_actionable ses_A false false false

reset; both_bots; chat ses_A "" '["ses_A"]'
expect 1 "a halted session is never actionable" rollover_sid_actionable ses_A
expect 1 "a user turn does not bypass a session halt" rollover_sid_actionable ses_A false true false
expect 1 "a continuation does not bypass a session halt" rollover_sid_actionable ses_A false false true
expect 0 "manual=true bypasses the session halt" rollover_sid_actionable ses_A true false false
json halt-release.json '{"ses_A":{"at":1}}'
expect 0 "halt-release overrides the persisted halted list" rollover_sid_actionable ses_A

# --- actionable: per-bot stop --------------------------------------------
reset; both_bots; chat ses_A "" '[]'
json loop-ctl.json '{"bots":{"primary":{"stopped":true,"sids":["ses_A"]}}}'
expect 1 "bot stopped with its front in sids: not actionable" rollover_sid_actionable ses_A
json loop-ctl.json '{"bots":{"primary":{"stopped":true,"sids":["ses_OTHER"]}}}'
expect 0 "bot stopped but a different front: actionable" rollover_sid_actionable ses_A
json loop-ctl.json '{"bots":{"primary":{"stopped":true,"sids":[]}}}'
expect 1 "bot stopped with no sid scope: not actionable" rollover_sid_actionable ses_A

reset; both_bots; chat ses_A "" '[]' on unbound
expect 0 "unbound session mode does not change ownership" rollover_sid_actionable ses_A

# --- actionable: requests -------------------------------------------------
REQ="$OC/rollover-requests"
NOW_MS=$(date +%s%3N)
fresh() { jq -n --argjson ts "$NOW_MS" --arg sid "$1" '{ts:$ts, sid:$sid}' > "$REQ/$1.json"; }

reset; both_bots; chat ses_A "" '[]'
expect 1 "a missing request file is not actionable" rollover_request_actionable "$REQ/ses_A.json"
fresh ses_A
expect 0 "a fresh request for a healthy owner is actionable" rollover_request_actionable "$REQ/ses_A.json"
json rollover-requests/ses_A.json '{"ts":0,"sid":"ses_A"}'
expect 1 "ts=0 is treated as malformed" rollover_request_actionable "$REQ/ses_A.json"
json rollover-requests/ses_A.json '{"ts":"soon","sid":"ses_A"}'
expect 1 "a non-numeric ts is treated as malformed" rollover_request_actionable "$REQ/ses_A.json"
OLD_MS=$((NOW_MS - 90000000))
json rollover-requests/ses_A.json "{\"ts\":$OLD_MS,\"sid\":\"ses_A\"}"
expect 1 "a request older than 24h is expired" rollover_request_actionable "$REQ/ses_A.json"

reset; both_bots; chat ses_B "" '[]'
json rollover-requests/ses_B.json "{\"ts\":$NOW_MS}"
expect 0 "the sid falls back to the request filename" rollover_request_actionable "$REQ/ses_B.json"

reset; both_bots; chat ses_A "" '[]'
json rollover-requests/ses_A.json "{\"ts\":$NOW_MS,\"sid\":\"ses_A\",\"manual\":true}"
json loop-ctl.json '{"stopped":true}'
expect 0 "manual=true is honored from the request file" rollover_request_actionable "$REQ/ses_A.json"

reset; both_bots; chat ses_A "" '[]'
json rollover-requests/ses_A.json "{\"ts\":$NOW_MS,\"sid\":\"ses_A\"}"
ROLLOVER_ON_429=0 expect 1 "the global rollover switch disables requests" rollover_request_actionable "$REQ/ses_A.json"

reset; both_bots; chat ses_A "" '[]'
json tg-token-invalid.json '{"bots":[{"id":"primary"}]}'
json rollover-requests/ses_A.json "{\"ts\":$NOW_MS,\"sid\":\"ses_A\"}"
expect 1 "a request for an offline bot cannot block recovery" rollover_request_actionable "$REQ/ses_A.json"

reset; both_bots; chat ses_A "" '[]'
fresh ses_A
expect 0 "rollover_pending_for sees the request" rollover_pending_for ses_A
expect 1 "rollover_pending_for rejects an unrelated sid" rollover_pending_for ses_OTHER

# --- active session counting (multi-session rule) -------------------------
reset; both_bots; chat ses_A "" '[]'; chat6 ses_A "" '[]'
expect_out 1 "primary and bot6 sharing one session count as one" rollover_active_session_count
reset; both_bots; chat ses_A "" '[]'; chat6 ses_B "" '[]'
expect_out 2 "two distinct active sessions count as two" rollover_active_session_count
reset; both_bots; chat ses_A "" '[]'; chat6 ses_B "" '[]' on unbound
expect_out 1 "an unbound bot's historical front is not active" rollover_active_session_count
reset; both_bots; chat ses_A "" '["ses_A"]'; chat6 ses_B "" '[]'
expect_out 1 "a halted session is skipped" rollover_active_session_count
reset; both_bots; chat ses_A "" '[]'; chat6 ses_B "" '[]'
json loop-ctl.json '{"bots":{"primary":{"stopped":true,"sids":[]}}}'
expect_out 1 "a stopped bot is skipped" rollover_active_session_count
reset; both_bots; chat ses_A "" '[]'; chat6 ses_B "" '[]'
json tg-token-invalid.json '{"bots":[{"id":"primary"}]}'
expect_out 1 "an offline bot is skipped" rollover_active_session_count
reset; both_bots; chat "" ses_A '[]'
expect_out 1 "pinned is counted when front is empty" rollover_active_session_count
reset; both_bots
expect_out 0 "no bound sessions counts as zero" rollover_active_session_count

# --- per-exit active counting (R3784) -------------------------------------
# A 429 is session+exit scoped: only sessions sharing the candidate's lane make
# the multi-session rule apply. The bridge records each session's lane in
# exit-assign-<bot>.json; lane 0 (canonical) is the default.
reset; both_bots; chat ses_A "" '[]'; chat6 ses_B "" '[]'
assign exit-assign-bot6.json ses_B 5
expect_out 1 "another active session on a different exit does not count" rollover_active_exit_count ses_A
expect_out 1 "the other exit also sees only its own session" rollover_active_exit_count ses_B
expect_out 2 "the global count still reports both sessions (log only)" rollover_active_session_count

reset; both_bots; chat ses_A "" '[]'; chat6 ses_B "" '[]'
assign exit-assign-bot6.json ses_B 5
assign exit-assign-primary.json ses_A 5
expect_out 2 "two active sessions sharing one exit count as two" rollover_active_exit_count ses_A

reset; both_bots; chat ses_A "" '[]'; chat6 ses_B "" '[]'
assign exit-assign-primary.json ses_A 3 2000
assign exit-assign-bot6.json ses_A 7 1000
assign exit-assign-bot6.json ses_B 3 500
expect_out 2 "the newest assignment wins across Bot files" rollover_active_exit_count ses_A

reset; both_bots; chat ses_A "" '[]'; chat6 ses_B "" '[]'
expect_out 2 "a missing assignment defaults both sessions to canonical lane 0" rollover_active_exit_count ses_A

reset; both_bots; chat ses_A "" '[]'; chat6 ses_B "" '[]'
assign exit-assign-primary.json ses_A 1
json exit-assign-bot6.json '{broken'
expect_out 1 "a corrupt assignment file falls back to canonical" rollover_active_exit_count ses_B

reset; both_bots; chat ses_A "" '[]'; chat6 ses_B "" '["ses_B"]'
assign exit-assign-primary.json ses_A 6
assign exit-assign-bot6.json ses_B 6
expect_out 1 "a halted session on the same lane is not active" rollover_active_exit_count ses_A

reset; both_bots; chat ses_A "" '[]'; chat6 ses_A "" '[]'
assign exit-assign-primary.json ses_A 4
assign exit-assign-bot6.json ses_A 4
expect_out 1 "primary and bot6 sharing one session still count once per exit" rollover_active_exit_count ses_A

reset; both_bots; chat "" ses_A '[]'; chat6 ses_B "" '[]'
assign exit-assign-primary.json ses_A 8
assign exit-assign-bot6.json ses_B 8
expect_out 2 "a pinned front counts on its exit" rollover_active_exit_count ses_A

reset; both_bots; chat ses_A "" '[]'
expect_out 0 "an unknown/non-session id has no active exit count" rollover_active_exit_count not-a-session

# --- owner resolution -----------------------------------------------------
reset; both_bots; chat ses_ABCDEFGH1 "" '[]'
call sid_owner_resolve ses_ABCDEFGH1
want=$(printf 'primary\t%s\tses_ABCDEFGH1' "$OC/tg-chats.json")
ck "an exact session id resolves to its owner" \
  "$([ "$rc" -eq 0 ] && [ "$out" = "$want" ] && echo 0 || echo 1)"
expect 0 "a unique prefix resolves" sid_owner_resolve ses_ABCD
chat6 ses_ABCDEFGH2 "" '[]'
expect 1 "an ambiguous prefix is refused" sid_owner_resolve ses_ABCD
expect 1 "an unknown prefix is refused" sid_owner_resolve ses_NOPE

# --- owner wrappers -------------------------------------------------------
reset; both_bots; chat ses_A "" '[]'
json loop-ctl.json '{"stopped":true}'
expect 0 "sid_owner_stopped follows the resolved owner" sid_owner_stopped ses_A
json loop-ctl.json '{}'
expect 1 "sid_owner_stopped is false for a healthy owner" sid_owner_stopped ses_A
chat ses_A "" '["ses_A"]'
expect 0 "sid_owner_halted follows the resolved owner" sid_owner_halted ses_A

# --- rollover seeds (one-shot recovery) -----------------------------------
SEED="$OC/rollover-seeds"
seed() { # seed <sid> <at> <attempts> <sid-field>
  local at="$2" att="${3:-0}" sf="${4:-$1}"
  jq -n --arg sid "$sf" --argjson at "$at" --argjson att "$att" \
    '{sid:$sid, at:$at, attempts:$att}' > "$SEED/$1.json"
}
reset; both_bots; chat ses_S "" '[]'
seed ses_S "$NOW_MS" 0
expect 0 "a fresh one-attempt seed is pending" rollover_seed_pending ses_S
seed ses_S "$NOW_MS" 1
expect 1 "attempts>=1 is no longer pending" rollover_seed_pending ses_S
seed ses_S $((NOW_MS - 90000000)) 0
expect 1 "a seed older than 24h is not pending" rollover_seed_pending ses_S
seed ses_S "$NOW_MS" 0 ses_OTHER
expect 1 "a seed whose sid field disagrees is not pending" rollover_seed_pending ses_S
seed ses_S "$NOW_MS" 0
expect 1 "a non-session id is never a seed" rollover_seed_pending nope
expect 0 "the observed 429 inside the DOA window keeps it pending" rollover_seed_pending ses_S $((NOW_MS + 1000))
expect 1 "an observed 429 far after the seed ends the pending state" rollover_seed_pending ses_S $((NOW_MS + 3600000))
expect 1 "an observed 429 before the seed is impossible" rollover_seed_pending ses_S $((NOW_MS - 60000))
ROLLOVER_SEED_DOA_WINDOW_MS=999999999 expect 0 \
  "the DOA window is clamped up to 1h, not honored verbatim" rollover_seed_pending ses_S $((NOW_MS + 1800000))
expect 1 "the default DOA window is 10min" rollover_seed_pending ses_S $((NOW_MS + 1800000))

reset; both_bots; chat ses_S "" '[]'
seed ses_S "$NOW_MS" 0
expect 0 "sid_owner_seed_pending resolves the owner first" sid_owner_seed_pending ses_S
chat ses_S "" '["ses_S"]'
expect 1 "a halted owner is never armed for seed recovery" sid_owner_seed_pending ses_S

# --- wrappers guard empty input ------------------------------------------
reset; both_bots; chat ses_A "" '[]'
expect 1 "bot_sid_stopped rejects empty arguments" bot_sid_stopped "" "" ""
expect 1 "bot_sid_halted is false for a non-halted sid" bot_sid_halted primary "$OC/tg-chats.json" ses_A

# --- wiring locks ---------------------------------------------------------
ck "run-opencode arms resume-once only when no actionable rollover exists" \
  "$(grep -q 'rollover_pending_for "\$RESUME_SID" } \]' "$RUN" 2>/dev/null || grep -q '! rollover_pending_for "\$RESUME_SID"' "$RUN" && echo 0 || echo 1)"
ck "egress-watch ignores a stopped owner's 429 unless a seed is pending" \
  "$(grep -q 'sid_owner_stopped "\$sid"' "$WATCH" && grep -q 'sid_owner_seed_pending "\$sid"' "$WATCH" && echo 0 || echo 1)"
ck "the loop-pause guard consults rollover_request_actionable" \
  "$(grep -q 'if rollover_request_actionable "\$_rf"' "$YML" && echo 0 || echo 1)"
ck "a request for a stopped/halted/offline bot cannot suppress the pause" \
  "$(grep -q 'rollover_request_actionable' "$YML" && grep -q 'CI_LOOP_PAUSED' "$YML" && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "rollover-pending: PASS"; else echo "rollover-pending: FAIL"; fi
exit "$fail"
