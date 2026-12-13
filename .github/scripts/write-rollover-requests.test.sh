#!/usr/bin/env bash
# R3578: dynamic regression for the rollover-request writer.
#
# `write-rollover-requests.sh` turns durable 429 evidence into exactly ONE
# session-switch request per round. Both callers run it with `|| true`, so a
# silent wrong decision never fails the round it just corrupted:
#   - switching on a lone session's FIRST 429 ignores the operator's
#     "第一次429只换IP" rule and burns the session for nothing;
#   - waiting on a SECOND 429 when the Bot can consume the request deadlocks
#     the loop behind a switch that never happens (R2780: bot5 starved 1h23m);
#   - switching on a rollover successor's own synthetic 429 chains rollovers
#     forever (R2797);
#   - promoting a stale/deferred leftover resurrects an old sequence (R2914).
# Everything below is a real invocation against fake HOME JSON.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
W="$HERE/write-rollover-requests.sh"
YML="$HERE/../workflows/iterate.yml"
RUNSH="$HERE/run-opencode.sh"
. "$HERE/fixtures/tg.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -x "$W" ] || { echo "FAIL  writer is executable"; echo "write-rollover-requests: FAIL"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP  jq is required"; echo "write-rollover-requests: SKIP"; exit 0; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
H="$tmp/home"
OC="$H/.config/opencode"
DIR="$OC/rollover-requests"
SEEDS="$OC/rollover-seeds"
RUNID=48240000001
NOW=$(date +%s%3N)

mkroot() { rm -rf "$H"; mkdir -p "$OC" "$SEEDS"; }
reg() { fx_tg_bots "$OC" '{"bots":[{"id":"primary"},{"id":"bot6"}]}'; }
# chat <file> <front> <pinned> [mode] [on|off]
chat() {
  local file="$1" bot="-" body
  case "$file" in
    tg-chats-bot6.json) bot="bot6" ;;
    tg-chats.json) bot="-" ;;
  esac
  body=$(jq -n --arg f "$2" --arg p "$3" --arg m "${4:-}" --arg sw "${5:-on}" \
    '{front:$f, pinned:$p, halted:[]}
     + (if $m == "" then {} else {sessionMode:$m} end)
     + (if $sw == "off" then {rollover429:false} else {} end)')
  fx_tg_chat "$OC" "$bot" "$body"
}
# R3784: bridge-written per-session exit assignment (lane 0 = canonical).
assign() { # assign <file> <sid> <lane> [at]
  local file="$1" sid="$2" lane="$3" at="${4:-1000}"
  [ -s "$OC/$file" ] || printf '{"sessions":{}}\n' > "$OC/$file"
  jq --arg sid "$sid" --argjson lane "$lane" --argjson at "$at" \
    '.sessions[$sid] = {lane:$lane, provider:(if $lane == 0 then "opencode" else "opencode-x\($lane)" end), reason:"tick", at:$at}' \
    "$OC/$file" > "$OC/$file.tmp" && mv "$OC/$file.tmp" "$OC/$file"
}
# ev <sid> <first> <last> <streak> [user] [cont] [healthy] [run] [egress_ip]
ev() {
  jq -n --arg sid "$1" --argjson first "$2" --argjson last "$3" --argjson st "$4" \
        --argjson u "${5:-false}" --argjson c "${6:-false}" --argjson h "${7:-0}" \
        --arg run "${8:-$RUNID}" --arg eg "${9:-}" \
    '{sessions:{($sid):{run:$run, first429At:$first, last429At:$last, streak:$st,
                        userInitiated:$u, continuation:$c, healthyAt:$h,
                        egress_ip:$eg}}}' \
    > "$OC/quota-429-evidence.json"
}
# ev_keep appends a second session to the evidence file.
ev_keep() {
  local t="$tmp/ev.$$"
  jq --arg sid "$1" --argjson first "$2" --argjson last "$3" --argjson st "$4" \
     --argjson u "${5:-false}" --arg run "${6:-$RUNID}" \
    '.sessions[$sid] = {run:$run, first429At:$first, last429At:$last, streak:$st,
                        userInitiated:$u, continuation:false, healthyAt:0}' \
    "$OC/quota-429-evidence.json" > "$t" && mv "$t" "$OC/quota-429-evidence.json"
}
streaks() { printf '%s\n' "$1" > "$OC/quota-429-streaks.json"; }
reqs() { ls "$DIR" 2>/dev/null | grep -c '\.json$' || true; }
req_has() { [ -s "$DIR/$1.json" ] && jq -e "$2" "$DIR/$1.json" >/dev/null 2>&1; }

out=""; rc=0
run_w() { out=$(HOME="$H" GITHUB_RUN_ID="$RUNID" bash "$W" "${1:-429-streak-1}" 2>&1); rc=$?; }
grep_out() { grep -q -- "$1" <<< "$out"; }

# --- disabled / no config --------------------------------------------------
mkroot
out=$(HOME="$H" ROLLOVER_ON_429=0 bash "$W" 2>&1); rc=$?
ck "ROLLOVER_ON_429=0 disables the writer" "$([ -e "$DIR" ] && echo 1 || echo 0)"
ck "disabled run reports rollover_triggered=0" "$(grep -q 'rollover_triggered=0' <<< "$out" && echo 0 || echo 1)"
rm -rf "$H"; mkdir -p "$H"
out=$(HOME="$H" bash "$W" 2>&1); rc=$?
ck "missing \$HOME/.config/opencode is a clean skip (exit 0)" "$([ "$rc" -eq 0 ] && grep -q 'skip' <<< "$out" && echo 0 || echo 1)"

# --- bound-session collection ---------------------------------------------
mkroot; reg; chat tg-chats.json "" "" unbound
ev ses_A 1000 1000 2; run_w
ck "unbound Bot contributes no bound session" "$(grep_out 'no bound session' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A "" "" off
ev ses_A 1000 1000 2; run_w
ck "rollover429=false Bot contributes no bound session" "$(grep_out 'no bound session' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json "ses_A/../evil" ""
run_w
ck "a front containing a path separator is refused (no traversal)" \
  "$(grep_out 'unsafe session id' && [ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json "" ses_P
ev ses_P 1000 1000 2; run_w
ck "pinned is used when front is empty" "$(req_has ses_P '.sid == "ses_P"' && echo 0 || echo 1)"

# --- fresh-evidence filtering ---------------------------------------------
mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2
jq '.sessions.ses_A.run = "some-old-run"' "$OC/quota-429-evidence.json" > "$tmp/x" && mv "$tmp/x" "$OC/quota-429-evidence.json"
run_w
ck "evidence from another workflow run is ignored" "$(grep_out 'no session with 429 evidence' && [ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2 true false 1500
run_w
ck "a healthy turn after the latest 429 cancels the switch" \
  "$(grep_out 'healthy turn after its latest 429' && [ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"

# --- single active session: first 429 only rotates the IP ------------------
mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 1 false false 0 "$RUNID" "203.0.113.9"; run_w
ck "single session, streak=1: no request is written" "$([ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"
ck "single session, streak=1: mode=single and waiting for the 2nd 429" \
  "$(grep_out 'rollover_mode=single' && grep_out 'waiting for the second consecutive 429 (1/2)' && echo 0 || echo 1)"
ck "single session, streak=1: decision log shows wait + exit + run" \
  "$(grep_out 'rollover_candidate: sid=ses_A…' \
     && grep_out 'healthy=0 exit=203.0.113.9 run=48240000001 action=wait reason=single-first-429' \
     && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 1
ROLLOVER_429_COUNTER=2 run_w
ck "a stale global counter cannot elevate a known streak=1" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'rollover_mode=single' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2; run_w
ck "single session, streak=2: exactly one request is written" "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"
ck "the request carries sid/ts/reason/run and the first 429" \
  "$(req_has ses_A '.sid == "ses_A" and .ts > 0 and .reason == "429-streak-1" and .first429At == 1000 and .run == "48240000001"' && echo 0 || echo 1)"
ck "streak=2 reports rollover_triggered=1" "$(grep_out 'rollover_triggered=1' && echo 0 || echo 1)"
ck "single session, streak=2: decision log shows rollover" \
  "$(grep_out 'action=rollover reason=single-second-429' && echo 0 || echo 1)"
ck "the switched session's streak is reset to 0" \
  "$(jq -e '.sessions.ses_A.streak == 0' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"

# --- per-exit rule (R3784) -------------------------------------------------
# A 429 is session+exit scoped: an active session on ANOTHER exit must not turn
# a lone session's first 429 into an immediate switch.
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-bot6.json ses_B 5
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 1
run_w
ck "another exit's active session does not switch a lone first 429" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'rollover_mode=single' \
     && grep_out 'rollover_active=2' && grep_out 'rollover_active_exit=1' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-primary.json ses_A 5
assign exit-assign-bot6.json ses_B 5
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 1
run_w
ck "two active sessions sharing one exit switch on the first 429" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_A '.sid == "ses_A"' \
     && grep_out 'rollover_mode=multi' && grep_out 'rollover_active_exit=2' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-bot6.json ses_B 5
ev ses_A 1000 1000 2; ev_keep ses_B 2000 2000 1
run_w
ck "a lone exit still waits for its own second consecutive 429" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_A '.sid == "ses_A"' \
     && grep_out 'action=rollover reason=single-second-429' && echo 0 || echo 1)"

# --- legacy evidence (no streak field) uses the global counter ------------
mkroot; reg; chat tg-chats.json ses_A ""
jq -n --argjson t "$NOW" '{sessions:{ses_A:{run:"48240000001",first429At:1000,last429At:1000}}}' \
  > "$OC/quota-429-evidence.json"
ROLLOVER_429_COUNTER=1 run_w
ck "legacy evidence + counter=1 still waits" "$([ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"
ROLLOVER_429_COUNTER=2 run_w
ck "legacy evidence + counter=2 switches" "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

# --- multi-session: earliest 429 wins, the rest are deferred ---------------
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 1
run_w
ck "two active sessions: mode=multi" "$(grep_out 'rollover_mode=multi' && echo 0 || echo 1)"
ck "two active sessions: one request, for the earliest 429" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_A '.sid == "ses_A"' && echo 0 || echo 1)"
ck "the leftover session is marked deferred for a later round" \
  "$(jq -e '.sessions.ses_B.deferred == true' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"
ck "multi: decision log names the rollover and the deferred leftover" \
  "$(grep_out 'action=rollover reason=multi-earliest-429' \
     && grep_out 'action=defer reason=deferred-leftover' \
     && echo 0 || echo 1)"

# --- actionable filter: a stopped owner must not block an active one ------
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 2
printf '{"bots":{"primary":{"stopped":true,"sids":[]}}}\n' > "$OC/loop-ctl.json"
run_w
ck "a stopped earliest owner is skipped for the active session" \
  "$(grep_out 'skipping 1 waiting session(s)' && [ "$(reqs)" -eq 1 ] && req_has ses_B '.sid == "ses_B"' && echo 0 || echo 1)"
ck "the waiting session is still marked deferred" \
  "$(jq -e '.sessions.ses_A.deferred == true' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"
ck "stopped owner is visible as skip in the decision log" \
  "$(grep_out 'action=skip reason=owner-stopped-halted-offline' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 1
printf '{"stopped":true}\n' > "$OC/loop-ctl.json"
run_w
ck "no consumable owner: the request is kept as waiting, not triggered" \
  "$([ "$(reqs)" -eq 1 ] && grep_out 'rollover_waiting=1' && grep_out 'rollover_candidates_exit=2' && echo 0 || echo 1)"
ck "a waiting request does not reset the 429 counter" \
  "$(jq -e '.sessions.ses_A.streak == 1' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"
ck "waiting owner is visible as wait-owner in the decision log" \
  "$(grep_out 'action=wait-owner reason=owner-not-actionable' && echo 0 || echo 1)"

# R3791: stopped owners on DIFFERENT exits must not use the global candidate
# count. 2026-12-12 11:29: bot5 alone on lane 1 (stopped) + six canonical
# candidates -> the old POOL_N>=2 fallback switched that lone session on its
# FIRST 429. Same-exit count is 1, so it must wait for its own second 429.
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-primary.json ses_A 1
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 1
printf '{"stopped":true}\n' > "$OC/loop-ctl.json"
run_w
ck "stopped owners on different exits: lone exit waits for its second 429" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'rollover_mode=single' \
     && grep_out 'rollover_active_exit=0' && grep_out 'rollover_candidates_exit=1' \
     && grep_out 'waiting for the second consecutive 429 (1/2)' && echo 0 || echo 1)"
ck "a lone exit is not marked deferred by other exits' candidates" \
  "$(jq -e '.sessions.ses_A.deferred == false and .sessions.ses_B.deferred == false' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"

# --- deferred leftovers ----------------------------------------------------
mkroot; reg; chat tg-chats.json ses_A ""
jq -n --argjson f "$((NOW - 5000))" --argjson l "$((NOW - 3000))" \
  '{sessions:{ses_A:{run:"old-run",first429At:$f,last429At:$l}}}' \
  > "$OC/quota-429-evidence.json"
jq -n --argjson f "$((NOW - 5000))" --argjson l "$((NOW - 3000))" \
      --argjson d "$((NOW - 2000))" \
  '{sessions:{ses_A:{streak:2,first429At:$f,last429At:$l,deferred:true,deferredAt:$d}}}' \
  > "$OC/quota-429-streaks.json"
run_w
ck "a deferred leftover is promoted without fresh evidence" \
  "$(grep_out 'rollover_mode=deferred' && [ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"
ck "deferred promotion is visible in the decision log" \
  "$(grep_out 'action=rollover reason=deferred-promotion' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
jq -n --argjson old "$((NOW - 90000000))" '{sessions:{ses_A:{run:"old-run",first429At:1000,last429At:$old}}}' > "$OC/quota-429-evidence.json"
jq -n --argjson old "$((NOW - 90000000))" \
  '{sessions:{ses_A:{streak:2,first429At:1000,last429At:$old,deferred:true,deferredAt:2500}}}' \
  > "$OC/quota-429-streaks.json"
run_w
ck "a deferred leftover older than the TTL is not promoted" \
  "$([ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"

# --- seed DOA: never chain a rollover ------------------------------------
seed() { jq -n --arg sid ses_A --argjson at "$1" --argjson att "${2:-0}" \
  '{sid:$sid, at:$at, attempts:$att}' > "$SEEDS/ses_A.json"; }

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 2 false; seed $((NOW - 60000)) 0
run_w
ck "a successor's own first-turn 429 does not chain another switch" \
  "$(grep_out 'synthetic 429 on rollover successor' && [ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 2 true; seed $((NOW - 60000)) 0
run_w
ck "a real user 429 is never treated as a synthetic seed 429" \
  "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 2 false; seed $((NOW - 60000)) 1
run_w
ck "a consumed seed (attempts>=1) no longer suppresses" "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 2 false; seed $((NOW - 90000000)) 0
run_w
ck "a seed older than 24h no longer suppresses" "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 300000)) $((NOW - 300000)) 2 false; seed $((NOW - 60000)) 0
run_w
ck "a first 429 long after the seed is a new sequence" "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

# --- tolerance -------------------------------------------------------------
mkroot; reg; chat tg-chats.json ses_A ""
printf '{bad json' > "$OC/quota-429-evidence.json"
run_w
ck "corrupt evidence is treated as empty, not fatal" \
  "$([ "$rc" -eq 0 ] && grep_out 'no session with 429 evidence' && echo 0 || echo 1)"
ck "corrupt evidence still persists a valid streaks file" \
  "$(jq -e '.sessions == {}' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2
printf 'not-json' > "$OC/quota-429-streaks.json"
run_w
ck "corrupt streaks do not block a valid switch" \
  "$([ "$rc" -eq 0 ] && [ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

# --- wiring: the writer can never fail the round --------------------------
ck "iterate.yml runs the writer with || true" \
  "$(grep -q 'write-rollover-requests.sh" "\$reason" 2>&1 || true' "$YML" && echo 0 || echo 1)"
ck "the hot-switch path also swallows writer failure" \
  "$(grep -q 'bash "$_RO_SH" "quota-hot-switch" 2>&1 || true' "$RUNSH" && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "write-rollover-requests: PASS"; else echo "write-rollover-requests: FAIL"; fi
exit "$fail"
