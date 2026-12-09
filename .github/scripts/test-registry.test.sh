#!/usr/bin/env bash
# R3573: every test script must actually run in CI.
#
# The offline suite is only as good as its registration: adding
# `.github/scripts/foo.test.sh` and forgetting the `iterate.yml` step leaves a
# test that passes locally and never guards a round. That drift is invisible --
# exactly the class of failure this repo keeps paying for (a guard that exists
# but does not run).
#
# Pure and offline: parse the workflow once, compare with the directory listing.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$(cd "$HERE/../.." && pwd)/.github/workflows/iterate.yml"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

ck "workflow exists" "$([ -f "$WF" ] && echo 0 || echo 1)"

missing=""
for t in "$HERE"/*.test.sh; do
  name="$(basename "$t")"
  grep -qF "$name" "$WF" || missing="$missing $name"
done
ck "every test script is registered in iterate.yml${missing:+ (missing:${missing})}" \
  "$([ -z "$missing" ] && echo 0 || echo 1)"

# A registration that names a removed script would fail the workflow itself, but
# only when the round starts; catch it here instead.
dangling=""
for ref in $(grep -oE '[A-Za-z0-9._-]+\.test\.sh' "$WF" | sort -u); do
  [ -f "$HERE/$ref" ] || dangling="$dangling $ref"
done
ck "no registered test is missing from the repo${dangling:+ (dangling:${dangling})}" \
  "$([ -z "$dangling" ] && echo 0 || echo 1)"

# Each script must be executable by bash regardless of the checkout bit.
not_exec=""
for t in "$HERE"/*.test.sh; do
  head -1 "$t" | grep -q 'bash' || not_exec="$not_exec $(basename "$t")"
done
ck "every test script has a bash shebang${not_exec:+ (bad:${not_exec})}" \
  "$([ -z "$not_exec" ] && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "test-registry: FAIL"
  exit 1
fi
echo "test-registry: PASS"
