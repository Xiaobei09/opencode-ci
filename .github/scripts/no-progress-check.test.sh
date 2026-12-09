#!/usr/bin/env bash
# R3575: dynamic regression for the no-progress watchdog verdict.
#
# `no-progress-check.sh` is the external liveness probe: it is the only thing
# that ends a round whose host froze while `timeout` still has hours of budget
# (the 2026-11-29 outage: last DB write 10:57, next 11:41, no stop). It has two
# expensive failure modes and both are silent:
#   - a false `stop` kills a healthy round (and, with three in a row, pauses the
#     loop);
#   - a false `ok` lets a frozen host burn the whole budget.
#
# Every case below runs the real script against a real sqlite DB built to the
# columns the queries use. Diagnostics failures must always fail OPEN.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CHECK="$HERE/no-progress-check.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

if ! command -v sqlite3 >/dev/null 2>&1; then
  echo "SKIP  sqlite3 not available"
  echo "no-progress-check: PASS"
  exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

NOW=1796793000
ms() { printf '%s' $(( $1 * 1000 )); }

newdb() { # <path>
  rm -f "$1"
  sqlite3 "$1" "
    create table session_v2 (id text primary key, time_busy integer, time_idle integer);
    create table session_message (id text primary key, session_id text, type text,
                                  time_created integer, time_updated integer);
    create table session_part (id text primary key, message_id text, type text,
                               data text, time_updated integer);
  "
}

run() { bash "$CHECK" "$1" "${2:-900}" "${3:-$NOW}" 2>/dev/null; }

# --- fail-open paths ---------------------------------------------------------
ck "missing DB is ok" \
  "$(run "$tmp/absent.db" 900 | grep -q '^ok missing-db' && echo 0 || echo 1)"
printf 'not a database' > "$tmp/garbage.db"
ck "unreadable DB is ok (probe must never kill a round)" \
  "$(run "$tmp/garbage.db" 900 | grep -q '^ok ' && echo 0 || echo 1)"

# --- no active turn ----------------------------------------------------------
db="$tmp/idle.db"; newdb "$db"
sqlite3 "$db" "insert into session_v2 values ('s1', $(ms $((NOW - 5000))), $(ms $((NOW - 100))));"
ck "idle session is ok" \
  "$(run "$db" 900 | grep -q '^ok no-active-turn' && echo 0 || echo 1)"

db="$tmp/closed.db"; newdb "$db"
sqlite3 "$db" "insert into session_v2 values ('s1', $(ms $((NOW - 5000))), $(ms $((NOW - 4000))));"
sqlite3 "$db" "insert into session_message values ('m1','s1','idle', $(ms $((NOW - 4000))), $(ms $((NOW - 4000))));"
ck "a busy marker closed by an idle message is not active" \
  "$(run "$db" 900 | grep -q '^ok no-active-turn' && echo 0 || echo 1)"

# --- active turn, protected reasons -----------------------------------------
db="$tmp/tool.db"; newdb "$db"
sqlite3 "$db" "insert into session_v2 values ('s1', $(ms $((NOW - 5000))), null);"
sqlite3 "$db" "insert into session_message values ('m1','s1','user', $(ms $((NOW - 5000))), $(ms $((NOW - 5000))));"
sqlite3 "$db" "insert into session_part values ('p1','m1','tool', '{\"state\":{\"status\":\"running\"}}', $(ms $((NOW - 5000))));"
ck "a running tool is legitimate silence" \
  "$(run "$db" 900 | grep -q '^ok tool-running' && echo 0 || echo 1)"

db="$tmp/fresh.db"; newdb "$db"
sqlite3 "$db" "insert into session_v2 values ('s1', $(ms $((NOW - 5000))), null);"
sqlite3 "$db" "insert into session_message values ('m1','s1','user', $(ms $((NOW - 300))), $(ms $((NOW - 300))));"
ck "recent message writes are progress" \
  "$(run "$db" 900 | grep -q '^ok fresh' && echo 0 || echo 1)"

# --- frozen host -------------------------------------------------------------
db="$tmp/frozen.db"; newdb "$db"
sqlite3 "$db" "insert into session_v2 values ('s1', $(ms $((NOW - 3000))), null);"
sqlite3 "$db" "insert into session_message values ('m1','s1','user', $(ms $((NOW - 2000))), $(ms $((NOW - 2000))));"
sqlite3 "$db" "insert into session_part values ('p1','m1','text', '{}', $(ms $((NOW - 1500))));"
ck "stale active turn is stopped" \
  "$(run "$db" 900 | grep -q '^stop no-progress 1500s' && echo 0 || echo 1)"

db="$tmp/edge.db"; newdb "$db"
sqlite3 "$db" "insert into session_v2 values ('s1', $(ms $((NOW - 3000))), null);"
sqlite3 "$db" "insert into session_message values ('m1','s1','user', $(ms $((NOW - 900))), $(ms $((NOW - 900))));"
ck "age == threshold stops (>= boundary)" \
  "$(run "$db" 900 | grep -q '^stop ' && echo 0 || echo 1)"
ck "age one second under threshold is ok" \
  "$(run "$db" 901 | grep -q '^ok fresh' && echo 0 || echo 1)"

# --- input guards ------------------------------------------------------------
ck "non-numeric threshold falls back to the 900s default" \
  "$(run "$db" "9o0" | grep -q 'threshold=900s' && echo 0 || echo 1)"
ck "non-numeric now falls back to the wall clock" \
  "$(bash "$CHECK" "$tmp/frozen.db" 900 "abc" 2>/dev/null | grep -q '^stop no-progress' && echo 0 || echo 1)"

# --- wiring: the watcher must treat an empty verdict as "keep the round" -----
WATCH="$HERE/egress-watch.sh"
ck "watcher keeps the round when the probe returns nothing" \
  "$(grep -qF 'check failed (${verdict:-empty}); keeping the round' "$WATCH" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "no-progress-check: FAIL"
  exit 1
fi
echo "no-progress-check: PASS"
