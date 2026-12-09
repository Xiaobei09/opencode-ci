#!/usr/bin/env bash
# R3579: dynamic regression for the "is any bot still outputting?" gate.
#
# `bot-sessions-active.sh` is the last check before the workflow pauses the
# whole loop. Its two failure modes are asymmetric:
#   - saying "active" when everything ended only costs one relayed round;
#   - saying "idle" when a bot is mid-turn pauses the loop under a live worker.
# The script documents "unreadable DB => never pause", but existence is not
# readability: a corrupt or exclusively-locked sqlite file makes every query
# return empty, which reads as "all sessions idle". R3579 adds the probe and
# pins it here, next to every real activity branch, on a real sqlite DB.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/bot-sessions-active.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -x "$S" ] || { echo "FAIL  script is executable"; echo "bot-sessions-active: FAIL"; exit 1; }
command -v sqlite3 >/dev/null 2>&1 || { echo "SKIP  sqlite3 is required"; echo "bot-sessions-active: SKIP"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP  jq is required"; echo "bot-sessions-active: SKIP"; exit 0; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
C="$T/cfg"
DB="$T/opencode.db"
NOW=$(date +%s%3N)
SID=ses_ABCDEFGH1234

reset() {
  rm -rf "$T/cfg" "$DB"
  mkdir -p "$C"
  printf '{"bots":[{"id":"primary"}]}\n' > "$C/tg-bots.json"
  printf '{"front":"%s"}\n' "$SID" > "$C/tg-chats.json"
  sqlite3 "$DB" <<'SQL'
CREATE TABLE session_v2(id TEXT, time_busy INTEGER, time_idle INTEGER, time_updated INTEGER, time_archived INTEGER);
CREATE TABLE session_message(id TEXT, session_id TEXT, type TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
SQL
}
sess() { sqlite3 "$DB" "INSERT INTO session_v2 VALUES('$1',$2,$3,$4,${5:-0});"; }
msg() { # msg <sid> <type> <ms> <data-json>
  sqlite3 "$DB" "INSERT INTO session_message VALUES('m'||abs(random()),'$1','$2',$3,$3,'$4');"
}
out=""; rc=0
run() { out=$(OPENCODE_CONFIG_DIR="$C" OPENCODE_DB="$DB" bash "$S" 2>&1); rc=$?; }

# --- fail-open guards -------------------------------------------------------
rm -rf "$C"; mkdir -p "$C"; run
ck "missing registry: never pause" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
printf 'not json' > "$C/tg-bots.json"; run
ck "invalid registry JSON: never pause" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
printf '{"bots":[]}\n' > "$C/tg-bots.json"; run
ck "registry without bots: never pause" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

reset; rm -f "$DB"; run
ck "missing database file: never pause" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

reset; printf 'not a sqlite database at all' > "$DB"; run
ck "corrupt database (unreadable): never pause" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "the corrupt-database reason is logged" \
  "$(grep -q 'not readable' <<< "$out" && echo 0 || echo 1)"

reset; printf 'not a sqlite database at all' > "$DB"
if sqlite3 "$DB" 'SELECT 1' >/dev/null 2>&1; then corrupt_query_ok=0; else corrupt_query_ok=1; fi
ck "the corrupt database still fails a direct query (probe is meaningful)" "$corrupt_query_ok"

# --- bound-session resolution ----------------------------------------------
reset; rm -f "$C/tg-chats.json"; run
ck "no bound session: this bot is inactive" "$(grep -q 'no resumable session' <<< "$out" && echo 0 || echo 1)"
ck "a single unbound bot allows the pause" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

reset; printf '{"bots":[{"id":"primary"}]}\n' > "$C/tg-token-invalid.json"; run
ck "a token-invalid bot cannot be active" \
  "$(grep -q 'token invalid' <<< "$out" && [ "$rc" -eq 1 ] && echo 0 || echo 1)"
rm -f "$C/tg-token-invalid.json"

reset; printf '{"pinned":"%s"}\n' "$SID" > "$C/tg-chats.json"
sess "$SID" $((NOW - 1000)) 1 $((NOW - 1000))
run
ck "pinned is used when front is missing" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

reset; printf '{"front":"ses_A; DROP TABLE session_v2;--"}\n' > "$C/tg-chats.json"; run
ck "an unsafe front never reaches SQL" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "the schema survived the unsafe front" \
  "$([ "$(sqlite3 "$DB" "SELECT count(*) FROM sqlite_master WHERE name='session_v2';")" = 1 ] && echo 0 || echo 1)"

# --- busy/idle truth table --------------------------------------------------
reset; sess "$SID" $((NOW - 1000)) 1 $((NOW - 1000)); run
ck "busy > idle with a recent update is ACTIVE (no pause)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "the report says ACTIVE and does not leak the full session id" \
  "$(grep -q 'ACTIVE' <<< "$out" && ! grep -q "$SID" <<< "$out" && grep -q 'ses_ABCD…' <<< "$out" && echo 0 || echo 1)"

reset; sess "$SID" $((NOW - 60000)) $((NOW - 120000)) $((NOW - 1000000)); run
ck "busy > idle with a stale update is not active" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

reset; sess "$SID" 1 $((NOW - 1000)) $((NOW - 1000)); msg "$SID" assistant $((NOW - 1000)) '{"time":{"completed":1}}'
run
ck "busy <= idle (natural end) is inactive even when fresh" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

reset; sess "$SID" $((NOW - 1000)) 1 $((NOW - 1000)) 1; run
ck "an archived session is inactive despite a busy turn" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

# --- streaming assistant fallback ------------------------------------------
reset; sess "$SID" 1 1 1; msg "$SID" assistant $((NOW - 1000)) '{}'
run
ck "an unfinished assistant message is ACTIVE (still streaming)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

reset; sess "$SID" 1 1 1; msg "$SID" assistant $((NOW - 1000000)) '{}'
run
ck "an unfinished assistant message older than the window is idle" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

reset; sess "$SID" 1 1 1; msg "$SID" assistant $((NOW - 1000)) '{"time":{"completed":1}}'
run
ck "a completed assistant message is idle" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

reset; sess "$SID" 1 1 1; msg "$SID" user $((NOW - 1000)) '{}'
run
ck "a recent user message without a running turn is idle" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

reset; run
ck "a session absent from the database is idle" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

# --- round-start / window ---------------------------------------------------
reset; sess "$SID" $((NOW - 60000)) 1 $((NOW - 60000))
OPENCODE_START_T0=$(( NOW / 1000 )) run
ck "activity before the round start is ignored" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

reset; sess "$SID" $((NOW - 60000)) 1 $((NOW - 60000))
OPENCODE_START_T0=$(( NOW / 1000 - 3600 )) run
ck "activity after the round start counts" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

reset; sess "$SID" $((NOW - 60000)) 1 $((NOW - 60000))
OPENCODE_START_T0=not-a-number run
ck "a malformed round start falls back to the window" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

reset; sess "$SID" $((NOW - 5000)) 1 $((NOW - 5000))
BOT_ACTIVE_WINDOW_SECONDS=1 run
ck "a tighter window makes old activity stale" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"

reset; sess "$SID" $((NOW - 5000)) 1 $((NOW - 5000))
BOT_ACTIVE_WINDOW_SECONDS=900 run
ck "the default window keeps it active" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# --- many bots --------------------------------------------------------------
reset
printf '{"bots":[{"id":"primary"},{"id":"bot6"}]}\n' > "$C/tg-bots.json"
printf '{"front":"ses_IDLE00000001"}\n' > "$C/tg-chats.json"
printf '{"front":"ses_BUSY00000002"}\n' > "$C/tg-chats-bot6.json"
sess ses_IDLE00000001 1 $((NOW - 1000)) $((NOW - 1000))
msg ses_IDLE00000001 assistant $((NOW - 1000)) '{"time":{"completed":1}}'
sess ses_BUSY00000002 $((NOW - 1000)) 1 $((NOW - 1000))
run
ck "one idle bot does not hide a second active bot" \
  "$([ "$rc" -eq 0 ] && grep -q 'bot6 ACTIVE' <<< "$out" && echo 0 || echo 1)"

reset; sess "$SID" 1 1 1; msg "$SID" assistant $((NOW - 1000)) '{"time":{"completed":1}}'; run
ck "all bots idle allows the pause" \
  "$([ "$rc" -eq 1 ] && grep -q 'pausing is allowed' <<< "$out" && echo 0 || echo 1)"

# --- wiring: the guard is consulted before the last-resort pause -----------
YML="$HERE/../workflows/iterate.yml"
ck "iterate.yml asks the guard before pausing the loop" \
  "$(grep -q 'bot-sessions-active.sh"; then' "$YML" && echo 0 || echo 1)"
ck "a true answer relays instead of pausing" \
  "$(grep -q 'relaying instead of pausing' "$YML" && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "bot-sessions-active: PASS"; else echo "bot-sessions-active: FAIL"; fi
exit "$fail"
