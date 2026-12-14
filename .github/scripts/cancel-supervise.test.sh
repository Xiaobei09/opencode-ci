#!/usr/bin/env bash
# R3848: cancellation must not wait on a frozen host's supervisor.
#
# R3830 made the step entry process the script itself and gave it INT/TERM
# handlers, but the handlers only run when bash returns to the top level. The
# script used to wait for the host in a *front-end command substitution*:
#
#   HOST_SUPERVISE=$(supervise_host "$HOST_WRAPPER_PID" ...)
#
# While bash is waiting for that substitution it defers traps. When the host's
# event loop froze on 2026-12-14, supervise_host never returned, cancel_round
# never ran, and the runner again sat in its 5-minute force-kill window.
#
# This test extracts the real `supervise_host` function and the real
# `>>> cancel-safe supervise` block from run-opencode.sh, runs them in a
# harness against a "frozen" decoy host, sends TERM to the harness, and asserts
# the handler exits promptly and kills the decoy tree. No network, no OpenCode.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/run-opencode.sh"
fail=0
ck() {
  local msg="$1" rc="$2"
  if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/cancel-supervise.XXXXXX")"
host=""
watch=""
hp=""
cleanup() {
  [ -n "$hp" ] && kill -KILL "$hp" 2>/dev/null
  [ -n "$host" ] && kill -KILL "$host" 2>/dev/null
  [ -n "$watch" ] && kill -KILL "$watch" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT

fn="$(sed -n '/^supervise_host() {/,/^}/p' "$SCRIPT")"
block="$(sed -n '/^    # >>> cancel-safe supervise (test: cancel-supervise.test.sh) >>>$/,/^    # <<< cancel-safe supervise (test: cancel-supervise.test.sh) <<<$/p' "$SCRIPT")"
handler="$(sed -n '/^cancel_round() {/,/^}/p' "$SCRIPT")"

ck "run-opencode defines supervise_host" "$([ -n "$fn" ] && echo 0 || echo 1)"
ck "run-opencode defines cancel_round" "$([ -n "$handler" ] && echo 0 || echo 1)"
ck "the cancel-safe supervise block is marked for this test" "$([ -n "$block" ] && echo 0 || echo 1)"

# Structural half: the regression is exactly "foreground command substitution".
ck "supervise_host is not waited on in a command substitution" \
  "$(grep -qF 'HOST_SUPERVISE=$(supervise_host' "$SCRIPT" && echo 1 || echo 0)"
ck "the supervisor is started as a background job" \
  "$(printf '%s\n' "$block" | grep -qF '>"$SUPERVISE_OUT" &' && echo 0 || echo 1)"
ck "the script waits on the supervisor pid" \
  "$(printf '%s\n' "$block" | grep -qF 'wait "$SUPERVISE_PID"' && echo 0 || echo 1)"
ck "cancel_round also kills the supervisor pid" \
  "$(printf '%s\n' "$handler" | grep -qF '"${SUPERVISE_PID:-}"' && echo 0 || echo 1)"

# Behavioral half: build a harness from the real functions/block.
mkdir -p "$tmp/egress"
: > "$tmp/egress/watch.log"
: > "$tmp/egress/run.log"
sleep 300 & host=$!
sleep 300 & watch=$!
{
  printf '%s\n' '#!/usr/bin/env bash' 'set +e' 'say() { :; }'
  printf 'SCRIPT_DIR=%q\n' "$HERE"
  printf 'EGRESS_DIR=%q\n' "$tmp/egress"
  printf 'HOST_PID=%q\n' "$host"
  printf 'HOST_WRAPPER_PID=%q\n' "$host"
  printf 'WATCH_PID=%q\n' "$watch"
  printf '%s\n' "$handler"
  printf '%s\n' "$fn"
  printf '%s\n' "trap 'cancel_round INT' INT" "trap 'cancel_round TERM' TERM"
  printf '%s\n' "$block"
} > "$tmp/harness.sh"

start=$(date +%s)
bash "$tmp/harness.sh" >"$tmp/harness.out" 2>&1 &
hp=$!
sleep 1
kill -TERM "$hp" 2>/dev/null || true
for _ in $(seq 1 80); do
  kill -0 "$hp" 2>/dev/null || break
  sleep 0.1
done
alive=0
kill -0 "$hp" 2>/dev/null && alive=1
wait "$hp" 2>/dev/null
rc=$?
elapsed=$(( $(date +%s) - start ))

ck "a TERM interrupts wait and runs the handler (exit 130)" \
  "$([ "$rc" -eq 130 ] && echo 0 || echo 1)"
ck "the harness exits well before the runner's 5-minute window" \
  "$([ "$alive" -eq 0 ] && [ "$elapsed" -lt 8 ] && echo 0 || echo 1)"
ck "the frozen decoy host is gone" \
  "$(kill -0 "$host" 2>/dev/null && echo 1 || echo 0)"
ck "the watcher decoy is gone" \
  "$(kill -0 "$watch" 2>/dev/null && echo 1 || echo 0)"

echo
if [ "$fail" -ne 0 ]; then
  echo "cancel-supervise: FAIL"
  exit 1
fi
echo "cancel-supervise: PASS"
