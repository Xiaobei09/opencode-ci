#!/usr/bin/env bash
# R3567: stop only the host THIS round started.
#
# The watcher used to end a round with `pkill -f 'opencode --standalone'`, which
# matches EVERY such host on the machine. On 2026-12-09 a sibling test's watcher
# killed the live CI round exactly this way; the round then exited rc=143 and
# the log claimed "hit the absolute run deadline".
#
# run-opencode.sh now records `<wrapper-pid> <child-pid>` in
# $EGRESS_STATE_DIR/host.pid, and `kill_host` reaps those pids first. The old
# pattern survives only as a fallback when no recorded host is alive (old
# watcher / crash before the file was written).
#
# Dynamic evidence below starts two REAL decoy hosts with the same argv, records
# one of them, and proves only the recorded one dies. The fallback is exercised
# with a recording `pkill` shim so the test can never kill an unrelated host.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WATCH="$HERE/egress-watch.sh"
RUN_OPENCODE="$HERE/run-opencode.sh"
# shellcheck source=egress-lib.sh
. "$HERE/egress-lib.sh"
WF="$(cd "$HERE/../.." && pwd)/.github/workflows/iterate.yml"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

tmp="$(mktemp -d)"
fakes=""
cleanup() {
  [ -n "$fakes" ] && kill -KILL $fakes 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT

export HOST_PID_FILE="$tmp/host.pid"
mkdir -p "$tmp/bin"
printf '#!/bin/sh\nprintf "pkill %%s\\n" "$*" >> "%s/pkill.log"\nexit 0\n' "$tmp" > "$tmp/bin/pkill"
chmod +x "$tmp/bin/pkill"
export PATH="$tmp/bin:$PATH"

kill_host_fn=$(sed -n '/^kill_host()/,/^}/p' "$WATCH")
if [ -z "$kill_host_fn" ]; then
  ck "watcher defines kill_host" 1
  echo "egress-host-kill: FAIL"; exit 1
fi
ck "watcher defines kill_host" 0
eval "$kill_host_fn"
# kill_host logs its decisions; capture them so the test can assert them.
log() { printf '%s\n' "$*" >> "$tmp/watch.log"; }

start_fake_host() { # echoes pid of a decoy with the production argv shape
  # Redirect ALL stdio: a background child that inherits the caller's stdout
  # keeps the `$(...)` pipe open, so command substitution would block until the
  # decoy exits (it sleeps 300s) -- the exact hang this test hit once.
  bash -c 'exec -a "opencode --standalone" sleep 300' </dev/null >/dev/null 2>&1 &
  printf '%s' "$!"
}
alive() { kill -0 "$1" 2>/dev/null; }

f1=$(start_fake_host); fakes="$f1"
f2=$(start_fake_host); fakes="$fakes $f2"
sleep 0.5
ck "both decoy hosts are running" "$(alive "$f1" && alive "$f2" && echo 0 || echo 1)"

# --- recorded host: only that pid is stopped --------------------------------
printf '%s\n' "$f1" > "$HOST_PID_FILE"
kill_host TERM
sleep 0.5
ck "recorded host is terminated" "$(! alive "$f1" && echo 0 || echo 1)"
ck "unrecorded host with the same argv survives" "$(alive "$f2" && echo 0 || echo 1)"
ck "pid path does not fall back to the pattern" \
  "$([ ! -f "$tmp/pkill.log" ] && echo 0 || echo 1)"

# --- R3571: the recorded start time must match before anything is signalled --
f3=$(start_fake_host); fakes="$fakes $f3"
sleep 0.3
printf '%s 0 %s 0\n' "$f3" "$(egress_pid_start_time "$f3")" > "$HOST_PID_FILE"
kill_host TERM
sleep 0.4
ck "matching start time still stops the recorded host" \
  "$(! alive "$f3" && echo 0 || echo 1)"

f4=$(start_fake_host); fakes="$fakes $f4"
sleep 0.3
printf '%s 0 %s 0\n' "$f4" "$(( $(egress_pid_start_time "$f4") + 1 ))" > "$HOST_PID_FILE"
kill_host TERM
sleep 0.4
ck "recycled pid with a different start time survives" \
  "$(alive "$f4" && echo 0 || echo 1)"
ck "recycled pid is named in the log" \
  "$(grep -qF 'was reused' "$tmp/watch.log" 2>/dev/null && echo 0 || echo 1)"

# --- recorded host, KILL escalation -----------------------------------------
printf '%s\n' "$f2" > "$HOST_PID_FILE"
kill_host KILL
sleep 0.5
ck "recorded host is killed on escalation" "$(! alive "$f2" && echo 0 || echo 1)"

# --- dead recorded pid: nothing of this round is running -> NO pattern kill --
sleep 0.1 & dead_pid=$!
wait "$dead_pid" 2>/dev/null
printf '%s\n' "$dead_pid" > "$HOST_PID_FILE"
: > "$tmp/pkill.log"
kill_host TERM
sleep 0.2
ck "dead recorded host does not trigger the pattern kill" \
  "$([ ! -s "$tmp/pkill.log" ] && echo 0 || echo 1)"
ck "dead recorded host is logged, not silently ignored" \
  "$(grep -qF 'has no live pid' "$tmp/watch.log" 2>/dev/null && echo 0 || echo 1)"

# --- the startup placeholder (0 0) behaves exactly the same -----------------
printf '0 0 0 0\n' > "$HOST_PID_FILE"
: > "$tmp/pkill.log"
kill_host KILL
sleep 0.2
ck "startup placeholder does not trigger the pattern kill" \
  "$([ ! -s "$tmp/pkill.log" ] && echo 0 || echo 1)"

# --- legacy run (no record file at all): the fallback still ends the round --
rm -f "$HOST_PID_FILE"
: > "$tmp/pkill.log"
kill_host TERM
sleep 0.2
ck "legacy run without a record file falls back to the pattern" \
  "$(grep -qF 'opencode --standalone' "$tmp/pkill.log" 2>/dev/null && echo 0 || echo 1)"

# --- wiring locks ------------------------------------------------------------
ck "run-opencode records the host pid file" \
  "$(grep -qF '"$EGRESS_DIR/host.pid"' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "run-opencode records kernel start times with the pids" \
  "$(grep -qF 'host_start_time "$HOST_WRAPPER_PID"' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "run-opencode records both wrapper and child pid" \
  "$(grep -qF 'printf '\''%s %s\n'\'' "$HOST_WRAPPER_PID"' "$RUN_OPENCODE" && echo 0 || echo 1)"
ck "watcher stop path uses kill_host instead of raw pkill" \
  "$([ "$(grep -cF "pkill -TERM -f 'opencode --standalone'" "$WATCH")" = "0" ] &&
     [ "$(grep -cF "pkill -KILL -f 'opencode --standalone'" "$WATCH")" = "0" ] &&
     [ "$(grep -cF 'kill_host TERM' "$WATCH")" -ge 2 ] && echo 0 || echo 1)"
ck "fallback is confined to kill_host" \
  "$([ "$(grep -nF 'pkill "-$sig" -f' "$WATCH" | head -1 | cut -d: -f1)" \
       -gt "$(grep -nF 'kill_host()' "$WATCH" | head -1 | cut -d: -f1)" ] && echo 0 || echo 1)"
ph_line=$(grep -nF "printf '0 0" "$RUN_OPENCODE" | head -1 | cut -d: -f1)
host_line=$(grep -nF 'timeout --signal=TERM' "$RUN_OPENCODE" | head -1 | cut -d: -f1)
ck "run-opencode writes the record placeholder before launching the host" \
  "$([ -n "$ph_line" ] && [ -n "$host_line" ] && [ "$ph_line" -lt "$host_line" ] && echo 0 || echo 1)"
ck "workflow registers egress-host-kill.test.sh" \
  "$(grep -qF 'egress-host-kill.test.sh' "$WF" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "egress-host-kill: FAIL"
  exit 1
fi
echo "egress-host-kill: PASS"
