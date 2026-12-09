#!/usr/bin/env bash
# R3575: dynamic regression for the "no output at all" silence probe.
#
# `no-output-check.sh` is the DB-independent fallback: if the session DB is
# locked/missing or the host froze outside a turn, mtimes are the only evidence
# left. Its two failure modes are both expensive and silent:
#   - a false `stop` kills a healthy round (three in a row pause the loop);
#   - a false `ok` lets a frozen host burn the whole budget.
# Every diagnostics failure must stay fail-open.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CHECK="$HERE/no-output-check.sh"
WATCH="$HERE/egress-watch.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -x "$CHECK" ] || { echo "FAIL  probe is executable"; echo "no-output-check: FAIL"; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

NOW=1796793000
at() { touch -d "@$1" -- "$2"; }   # set mtime to an absolute epoch

run() { bash "$CHECK" "$@" 2>/dev/null; }

# --- fail-open ---------------------------------------------------------------
ck "no files at all is ok" \
  "$(run 900 "$NOW" | grep -q '^ok no-files' && echo 0 || echo 1)"
ck "only missing paths is ok" \
  "$(run 900 "$NOW" "$tmp/gone-a" "$tmp/gone-b" | grep -q '^ok no-files' && echo 0 || echo 1)"

# --- fresh -------------------------------------------------------------------
fresh="$tmp/fresh.log"; : > "$fresh"; at $((NOW - 10)) "$fresh"
ck "recent mtime is ok" \
  "$(run 900 "$NOW" "$fresh" | grep -q '^ok fresh 10s' && echo 0 || echo 1)"

stale="$tmp/stale.log"; : > "$stale"; at $((NOW - 5000)) "$stale"
ck "the newest file decides (stale + fresh = ok)" \
  "$(run 900 "$NOW" "$stale" "$fresh" | grep -q "^ok fresh 10s (newest=fresh.log" && echo 0 || echo 1)"
ck "the verdict names the newest file" \
  "$(run 900 "$NOW" "$stale" "$fresh" | grep -q 'newest=fresh.log' && echo 0 || echo 1)"

# --- silent ------------------------------------------------------------------
ck "no growth at all is stopped" \
  "$(run 900 "$NOW" "$stale" | grep -q '^stop no-output 5000s (newest=stale.log' && echo 0 || echo 1)"
ck "a fresh heartbeat next to a stale log keeps the round" \
  "$(run 900 "$NOW" "$stale" "$fresh" | grep -q '^ok ' && echo 0 || echo 1)"

edge="$tmp/edge.log"; : > "$edge"; at $((NOW - 900)) "$edge"
ck "age == threshold stops (>= boundary)" \
  "$(run 900 "$NOW" "$edge" | grep -q '^stop ' && echo 0 || echo 1)"
ck "one second under threshold is ok" \
  "$(run 901 "$NOW" "$edge" | grep -q '^ok fresh' && echo 0 || echo 1)"

future="$tmp/future.log"; : > "$future"; at $((NOW + 120)) "$future"
ck "future mtime is clamped to zero, never negative" \
  "$(run 900 "$NOW" "$future" | grep -q '^ok fresh 0s' && echo 0 || echo 1)"

# --- input guards ------------------------------------------------------------
ck "non-numeric threshold falls back to 900s" \
  "$(run "9o0" "$NOW" "$edge" | grep -q 'threshold=900s' && echo 0 || echo 1)"
ck "non-numeric now falls back to the wall clock" \
  "$(bash "$CHECK" 900 "abc" "$stale" 2>/dev/null | grep -q '^stop no-output' && echo 0 || echo 1)"
ck "missing argument list does not error out" \
  "$(bash "$CHECK" 900 "$NOW" 2>/dev/null | grep -q '^ok no-files' && echo 0 || echo 1)"

# --- wiring ------------------------------------------------------------------
ck "watcher keeps the round when the probe returns nothing" \
  "$(grep -qF 'check failed (${verdict:-empty}); keeping the round' "$WATCH" && echo 0 || echo 1)"
ck "watcher only judges silence after a full fresh window" \
  "$(grep -qF '[ $((now - WATCH_STARTED_AT)) -ge "$NO_OUTPUT_STOP_SECONDS" ]' "$WATCH" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "no-output-check: FAIL"
  exit 1
fi
echo "no-output-check: PASS"
