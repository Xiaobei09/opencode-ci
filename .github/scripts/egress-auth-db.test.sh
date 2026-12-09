#!/usr/bin/env bash
# R3564: session-DB fallback for the provider.auth 403 confirmation.
#
# R3074 protects against a resumed TUI repainting an OLD 403 card by requiring
# a live probe. R3562 made that probe path-correct, but any probe can still be
# inconclusive. The session DB is the authoritative record: it stores the
# ORIGINAL event timestamp, so a repaint of an older 403 can never look fresh,
# while a real 403 emitted during this run always matches.
#
# Dynamic tests below build a real sqlite DB and pin:
#   - fresh 403 row counted, old row / 401 row / missing DB ignored;
#   - the watcher-start floor (a pre-watch row stays ignored after a restart);
#   - the sliding window;
#   - numeric input guards (a crafted `since` cannot inject SQL).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WATCH="$HERE/egress-watch.sh"
WF="$(cd "$HERE/../.." && pwd)/.github/workflows/iterate.yml"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

if ! command -v sqlite3 >/dev/null 2>&1; then
  echo "SKIP  sqlite3 not available"
  echo "egress-auth-db: PASS"
  exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export EGRESS_STATE_DIR="$tmp/egress"
export EGRESS_USAGE="$tmp/egress-usage.json"
export EGRESS_BLACKLIST="$tmp/egress-blacklist.json"
# shellcheck source=egress-lib.sh
. "$HERE/egress-lib.sh"

now_ms=$(date +%s%3N)
now_s=$(( now_ms / 1000 ))
mkdb() {
  local db="$1"
  sqlite3 "$db" "create table session_message (id text, time_created integer, data text);"
}
insert() {
  local db="$1" at="$2" data="$3"
  sqlite3 "$db" "insert into session_message values ('m' || random(), $at, '$data');"
}
fresh403='{"error":{"type":"provider.auth","status":403,"message":"Provider request failed with HTTP 403"}}'
fresh401='{"error":{"type":"provider.auth","status":401,"message":"invalid api key"}}'

db_fresh="$tmp/fresh.db"; mkdb "$db_fresh"; insert "$db_fresh" $((now_ms - 3000)) "$fresh403"
db_old="$tmp/old.db";     mkdb "$db_old";   insert "$db_old"   $((now_ms - 3600000)) "$fresh403"
db_401="$tmp/401.db";     mkdb "$db_401";   insert "$db_401"   $((now_ms - 3000)) "$fresh401"

since=$(( now_ms - 300000 ))
ck "fresh provider.auth 403 row is counted" \
  "$([ "$(egress_auth_db_recent_403 "$db_fresh" "$since")" = "1" ] && echo 0 || echo 1)"
ck "one-hour-old 403 row is outside the window" \
  "$([ "$(egress_auth_db_recent_403 "$db_old" "$since")" = "0" ] && echo 0 || echo 1)"
ck "fresh 401 row is not counted (credentials, not an exit block)" \
  "$([ "$(egress_auth_db_recent_403 "$db_401" "$since")" = "0" ] && echo 0 || echo 1)"
ck "missing DB prints 0 instead of failing" \
  "$([ "$(egress_auth_db_recent_403 "$tmp/nope.db" "$since")" = "0" ] && echo 0 || echo 1)"

# SQL injection guard: a non-numeric since/limit is normalized, the table lives.
inj=$(egress_auth_db_recent_403 "$db_fresh" "1); drop table session_message; --" "1; drop")
ck "crafted since/limit cannot inject SQL" "$([ "$inj" = "0" ] && echo 0 || echo 1)"
ck "session_message survives the injection attempt" \
  "$(sqlite3 "$db_fresh" "select count(*) from session_message;" 2>/dev/null | grep -qx '1' && echo 0 || echo 1)"

# Pure verdict thresholds.
ck "verdict: 1 >= 1 -> blocked" \
  "$([ "$(egress_auth_db_verdict 1 1)" = "blocked" ] && echo 0 || echo 1)"
ck "verdict: 0 < 1 -> not-confirmed" \
  "$([ "$(egress_auth_db_verdict 0 1)" = "not-confirmed" ] && echo 0 || echo 1)"
ck "verdict: 2 < 3 -> not-confirmed" \
  "$([ "$(egress_auth_db_verdict 2 3)" = "not-confirmed" ] && echo 0 || echo 1)"

# Watcher-start floor: the anti-repaint property.
db_recent="$tmp/recent.db"; mkdb "$db_recent"; insert "$db_recent" $((now_ms - 120000)) "$fresh403"
ck "watch started 10min ago: 2min-old real 403 confirms" \
  "$(egress_auth_db_confirmed "$db_recent" $((now_s - 600)) "$now_s" 300 1 && echo 0 || echo 1)"
ck "watch started 1min ago: 2min-old repainted 403 is ignored" \
  "$(! egress_auth_db_confirmed "$db_recent" $((now_s - 60)) "$now_s" 300 1 && echo 0 || echo 1)"
db_veryfresh="$tmp/veryfresh.db"; mkdb "$db_veryfresh"; insert "$db_veryfresh" $((now_ms - 3000)) "$fresh403"
ck "watch started 1min ago: fresh 403 emitted during this run confirms" \
  "$(egress_auth_db_confirmed "$db_veryfresh" $((now_s - 60)) "$now_s" 300 1 && echo 0 || echo 1)"
ck "sliding window still applies (30s window excludes 2min-old row)" \
  "$(! egress_auth_db_confirmed "$db_recent" $((now_s - 600)) "$now_s" 30 1 && echo 0 || echo 1)"

# Wiring locks.
ck "watcher consults the session DB when the probe is inconclusive" \
  "$(grep -qF 'provider_auth_db_confirmed' "$WATCH" && echo 0 || echo 1)"
ck "watcher passes its own start time as the floor" \
  "$(grep -qF '"$WATCH_STARTED_AT" "$now"' "$WATCH" && echo 0 || echo 1)"
ck "watcher logs the DB-confirmed switch explicitly" \
  "$(grep -qF 'treating it as a real edge block' "$WATCH" && echo 0 || echo 1)"
ck "R3074 stale-repaint ignore path is still present when the DB misses" \
  "$(grep -qF 'ignoring 403 text without a live 403 probe' "$WATCH" && echo 0 || echo 1)"
ck "DB fallback can be disabled (EGRESS_AUTH_DB_CONFIRM)" \
  "$(grep -qF 'EGRESS_AUTH_DB_CONFIRM:-1' "$WATCH" && echo 0 || echo 1)"
ck "workflow registers egress-auth-db.test.sh" \
  "$(grep -qF 'egress-auth-db.test.sh' "$WF" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "egress-auth-db: FAIL"
  exit 1
fi
echo "egress-auth-db: PASS"
