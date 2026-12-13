#!/usr/bin/env bash
# R3830: cancellation must reach the live host immediately.
#
# A `run:` step is executed as `bash -e <temp-wrapper>` and the runner sends
# SIGINT/SIGTERM only to that wrapper. When the wrapper is a plain foreground
# `bash run-opencode.sh`, the signal stops at the wrapper (it waits for the
# child), while the background `timeout`/OpenCode tree keeps running and keeps
# the step's stdout pipe open. The server then waits the full 5-minute
# cancellation timeout. Observed on 2026-12-13: two menu restarts took 4m55s.
#
# This test pins both halves of the fix: the step uses `exec` so the script is
# the entry process, and the script's INT/TERM handler kills the recorded host
# tree and exits promptly. The handler body is extracted from the real script
# and executed against a decoy process; no network, no OpenCode.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$ROOT/.github/scripts/run-opencode.sh"
WF="$ROOT/.github/workflows/iterate.yml"

checks=0
fail=0
ck() {
  local name="$1" cond="$2"
  checks=$((checks + 1))
  if [ "$cond" = 1 ]; then
    echo "PASS  $name"
  else
    echo "FAIL  $name"
    fail=1
  fi
}

ck "Run OpenCode step execs the script (entry process is the script itself)" \
  "$(grep -qF 'run: exec bash -e "$GITHUB_WORKSPACE/.github/scripts/run-opencode.sh"' "$WF" && echo 1 || echo 0)"

ck "run-opencode.sh installs an INT handler" \
  "$(grep -qF "trap 'cancel_round INT' INT" "$SCRIPT" && echo 1 || echo 0)"

ck "run-opencode.sh installs a TERM handler" \
  "$(grep -qF "trap 'cancel_round TERM' TERM" "$SCRIPT" && echo 1 || echo 0)"

body="$(sed -n '/^cancel_round() {/,/^}/p' "$SCRIPT")"
ck "cancel_round handler is present in the real script" \
  "$([ -n "$body" ] && echo 1 || echo 0)"

# Execute the real handler body in a subshell against a decoy "host". The
# handler must kill it and return 130 within a couple of seconds.
sleep 60 &
decoy=$!
start=$(date +%s)
(
  say() { :; }
  # Consumed by the extracted handler through eval.
  export HOST_PID=$decoy HOST_WRAPPER_PID="" WATCH_PID="" GATEWAY_PID=""
  export PROXY_PID="" HOT_RELOAD_PID="" STEP_GAP_PID="" POOL_PID=""
  eval "$body"
  cancel_round INT
) >/dev/null 2>&1
rc=$?
elapsed=$(( $(date +%s) - start ))

ck "handler exits with the cancellation code (130)" \
  "$([ "$rc" -eq 130 ] && echo 1 || echo 0)"

ck "handler returns under 5s instead of the runner's 5-minute window" \
  "$([ "$elapsed" -lt 5 ] && echo 1 || echo 0)"

if kill -0 "$decoy" 2>/dev/null; then
  ck "handler kills the recorded host tree" 0
  kill -KILL "$decoy" 2>/dev/null || true
else
  ck "handler kills the recorded host tree" 1
fi
wait "$decoy" 2>/dev/null || true

echo
if [ "$fail" -ne 0 ]; then
  echo "cancel-signal: FAIL ($checks checks)"
  exit 1
fi
echo "cancel-signal: PASS ($checks checks)"
