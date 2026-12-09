#!/usr/bin/env bash
# R3574: offline regression for the stale-run guard.
#
# The guard decides whether a queued run should start a round, stay idle because
# a successor already exists, or dispatch one replacement at main. Every
# uncertain path must fail OPEN (run the round); a guard that stops the loop is
# worse than the wasted round it prevents. No network: `gh` is faked.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
GUARD="$HERE/stale-run-guard.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
# shellcheck source=stale-run-guard.sh
. "$GUARD"

OLD=1111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
TIP=2222222bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

ck "identical commits run the round" \
  "$([ "$(decide "$TIP" "$TIP" no)" = "run" ] && echo 0 || echo 1)"
ck "stale commit with a queued successor stays idle" \
  "$([ "$(decide "$OLD" "$TIP" yes)" = "skip" ] && echo 0 || echo 1)"
ck "stale commit without a successor is superseded" \
  "$([ "$(decide "$OLD" "$TIP" no)" = "supersede" ] && echo 0 || echo 1)"
ck "unresolvable main tip runs the round" \
  "$([ "$(decide "$OLD" "" no)" = "run" ] && echo 0 || echo 1)"
ck "non-hex input runs the round" \
  "$([ "$(decide "not-a-sha" "$TIP" no)" = "run" ] && echo 0 || echo 1)"
ck "short input runs the round" \
  "$([ "$(decide "123" "$TIP" no)" = "run" ] && echo 0 || echo 1)"

# --- end-to-end with a fake gh ------------------------------------------------
cat > "$tmp/bin/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
  "api repos/"*) echo "$TIP"; exit 0 ;;
  "run list") printf '%s\n' "${LIST_JSON:-[]}"; exit 0 ;;
  "workflow run") [ "${DISPATCH_OK:-1}" = "1" ] && exit 0 || exit 1 ;;
esac
exit 0
EOS
chmod +x "$tmp/bin/gh"

run_guard() { # <run-sha> <successor-yes|no> [dispatch-ok]
  : > "$tmp/gh.log"
  rm -f "$tmp/out"
  GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$1" SMOKE=false \
    TIP="$TIP" DISPATCH_OK="${3:-1}" \
    LIST_JSON="$( [ "$2" = yes ] && printf '[{"headSha":"%s","status":"queued"}]' "$TIP" || printf '[]' )" \
    GH_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" GUARD_OUT="$tmp/out" \
    bash "$GUARD" >/dev/null 2>&1
  cat "$tmp/out" 2>/dev/null
}

ck "on-tip run executes without dispatching" \
  "$([ "$(run_guard "$TIP" no)" = "run=true" ] && ! grep -q 'workflow run' "$tmp/gh.log" && echo 0 || echo 1)"
ck "superseded run with a queued successor does not dispatch" \
  "$([ "$(run_guard "$OLD" yes)" = "run=false" ] && ! grep -q 'workflow run' "$tmp/gh.log" && echo 0 || echo 1)"
ck "stale run dispatches exactly one replacement" \
  "$([ "$(run_guard "$OLD" no)" = "run=false" ] && [ "$(grep -c 'workflow run' "$tmp/gh.log")" = "1" ] && echo 0 || echo 1)"
ck "replacement dispatch targets main" \
  "$(grep -q 'workflow run iterate.yml --ref main' "$tmp/gh.log" && echo 0 || echo 1)"
ck "failed dispatch falls back to running the round" \
  "$([ "$(run_guard "$OLD" no 0)" = "run=true" ] && echo 0 || echo 1)"

# smoke must never be skipped: it is the operator's manual probe
: > "$tmp/gh.log"; rm -f "$tmp/out"
GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$OLD" SMOKE=true \
  TIP="$TIP" GH_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" GUARD_OUT="$tmp/out" \
  bash "$GUARD" >/dev/null 2>&1
ck "smoke run skips the check entirely" \
  "$([ "$(cat "$tmp/out" 2>/dev/null)" = "run=true" ] && ! grep -q 'api repos' "$tmp/gh.log" && echo 0 || echo 1)"

# unresolvable tip must fail open
: > "$tmp/gh.log"; rm -f "$tmp/out"
GITHUB_REPOSITORY=owner/repo GITHUB_SHA="$OLD" SMOKE=false TIP="" \
  LIST_JSON='[]' GH_LOG="$tmp/gh.log" PATH="$tmp/bin:$PATH" GUARD_OUT="$tmp/out" \
  bash "$GUARD" >/dev/null 2>&1
ck "unresolvable tip fails open" \
  "$([ "$(cat "$tmp/out" 2>/dev/null)" = "run=true" ] && echo 0 || echo 1)"

# wiring locks: the workflow must gate the round on this guard
WF="$(cd "$HERE/../.." && pwd)/.github/workflows/iterate.yml"
ck "workflow defines the preflight job" \
  "$(grep -q '^  preflight:' "$WF" && echo 0 || echo 1)"
ck "iterate job needs the preflight verdict" \
  "$(grep -q 'needs: preflight' "$WF" && echo 0 || echo 1)"
ck "iterate job is gated on the verdict (not-false = fail-open)" \
  "$(grep -q "needs.preflight.outputs.run != 'false'" "$WF" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "stale-run-guard: FAIL"
  exit 1
fi
echo "stale-run-guard: PASS"
