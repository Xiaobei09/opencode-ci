#!/usr/bin/env bash
# R3574: never spend a round on stale code.
#
# A run is queued with the commit that existed at dispatch time. If a newer
# commit lands on main before the run starts (exactly what happens while the
# loop hardens itself), that run would burn a full round -- up to ~40 minutes --
# executing old scripts, and any fix pushed in the meantime would not apply.
#
# The guard runs in a tiny preflight job BEFORE the round (and before the lock):
#   1. resolve the current main tip;
#   2. if this run is already on that tip -> run the round;
#   3. if a successor is already queued/running on the tip -> stay idle;
#   4. otherwise dispatch one replacement at main and stay idle.
# Every uncertain path (API failure, missing jq, dispatch failure, bad input)
# fails OPEN: the round runs. A guard that stops the loop would be far worse
# than the waste it prevents.
#
# Contract: the verdict is written to $GUARD_OUT as `run=true` or `run=false`.
# Logs go to stdout. The script itself always exits 0 when it produced a
# verdict; a missing verdict makes the workflow fail open too.
set -uo pipefail

# decide <run-sha> <main-sha> <successor yes|no> -> run|skip|supersede
decide() {
  local run="${1:-}" main="${2:-}" succ="${3:-no}"
  local hex='^[0-9a-f]{7,40}$'
  if ! [[ $run =~ $hex ]] || ! [[ $main =~ $hex ]]; then
    printf 'run'; return 0
  fi
  if [ "$run" = "$main" ]; then
    printf 'run'; return 0
  fi
  if [ "$succ" = "yes" ]; then
    printf 'skip'; return 0
  fi
  printf 'supersede'
}

main() {
  local out="${GUARD_OUT:-}" run_sha="${GITHUB_SHA:-}" tip="" succ="no"
  local verdict="" dispatch_ok=0 list=""
  if [ -z "$out" ]; then
    echo "stale-run-guard: GUARD_OUT is not set; nothing to do" >&2
    return 2
  fi
  emit() { printf 'run=%s\n' "$1" > "$out"; }

  if [ "${SMOKE:-false}" = "true" ]; then
    echo "stale-run-guard: smoke run; skipping the stale-code check"
    emit true; return 0
  fi
  if [ -z "${GITHUB_REPOSITORY:-}" ] || ! command -v gh >/dev/null 2>&1; then
    echo "stale-run-guard: no gh/repository context; running the round (fail-open)"
    emit true; return 0
  fi

  tip=$(gh api "repos/$GITHUB_REPOSITORY/commits/main" --jq .sha 2>/dev/null || true)
  case "$tip" in
    ''|*[!0-9a-f]*)
      echo "::warning::stale-run-guard: cannot resolve the main tip; running the round (fail-open)"
      emit true; return 0 ;;
  esac

  if list=$(gh run list --workflow=iterate.yml --limit 30 --json headSha,status 2>/dev/null); then
    if printf '%s' "$list" | jq -e --arg s "$tip" \
        'map(select(.headSha == $s and (.status == "queued" or .status == "pending" or .status == "in_progress"))) | length > 0' \
        >/dev/null 2>&1; then
      succ="yes"
    fi
  fi

  verdict=$(decide "$run_sha" "$tip" "$succ")
  case "$verdict" in
    run)
      echo "stale-run-guard: run ${run_sha:0:8} is on the main tip ${tip:0:8}"
      emit true ;;
    skip)
      echo "::notice::stale-run-guard: run ${run_sha:0:8} is superseded by ${tip:0:8}; a successor is already queued, not starting a round"
      emit false ;;
    supersede)
      if gh workflow run iterate.yml --ref main >/dev/null 2>&1; then
        dispatch_ok=1
      fi
      if [ "$dispatch_ok" = "1" ]; then
        echo "::notice::stale-run-guard: run ${run_sha:0:8} is superseded by ${tip:0:8}; dispatched a replacement, not starting a stale round"
        emit false
      else
        echo "::warning::stale-run-guard: run ${run_sha:0:8} is stale but a replacement could not be dispatched; running the round anyway (fail-open)"
        emit true
      fi ;;
    *)
      echo "::warning::stale-run-guard: unexpected verdict '$verdict'; running the round (fail-open)"
      emit true ;;
  esac
}

# Sourced (tests) vs executed (workflow).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main
fi
