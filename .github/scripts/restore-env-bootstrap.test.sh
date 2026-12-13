#!/usr/bin/env bash
# R3802: restore-env-bootstrap must mirror scripts/ like R3798 hot reload.
#
# The bootstrap copies config/* with `cp -a`; for a directory that merges, so a
# runtime script removed from main remains in live and can still be spawned by
# the stale name after a restore. Extract the real cleanup function and prove
# it removes stale top-level *.sh/*.mjs/*.py while leaving tests/, other files
# and nested dirs alone. A missing repo dir is a no-op (partial checkout must
# not wipe runtime); an existing but empty repo scripts dir fails closed.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
BOOT="$HERE/restore-env-bootstrap.sh"
fail=0
total=0
ck() {
  total=$((total + 1))
  if [ "$2" -eq 0 ]; then
    echo "PASS  $1"
  else
    echo "FAIL  $1"
    fail=1
  fi
}

fn=$(sed -n '/^scripts_mirror_cleanup()/,/^}/p' "$BOOT")
ck "bootstrap defines scripts_mirror_cleanup" "$([ -n "$fn" ] && echo 0 || echo 1)"
if [ -z "$fn" ]; then
  echo "restore-env-bootstrap: FAIL (function missing)" >&2
  exit 1
fi
eval "$fn"

ck "bootstrap calls the cleanup after the config copy" \
  "$(grep -qF 'scripts_mirror_cleanup "$ENV_SRC/config/scripts" "$HOME/.config/opencode/scripts"' "$BOOT" && echo 0 || echo 1)"
ck "cleanup failure aborts the bootstrap" \
  "$(grep -qF 'runtime script mirror cleanup failed' "$BOOT" && echo 0 || echo 1)"

TD="$(mktemp -d "${TMPDIR:-/tmp}/restore-bootstrap.XXXXXX")"
trap 'chmod -R u+w "$TD" 2>/dev/null; rm -rf "$TD"' EXIT
REPO="$TD/repo"
LIVE="$TD/live"
reset() {
  chmod -R u+w "$TD" 2>/dev/null || true
  rm -rf "$REPO" "$LIVE"
  mkdir -p "$REPO/scripts" "$LIVE/scripts/tests" "$LIVE/scripts/subdir"
}
mk() { mkdir -p "$(dirname "$1")"; printf 'x\n' > "$1"; }

# --- normal mirror ----------------------------------------------------------
reset
for f in keep.sh keep.mjs keep.py; do mk "$REPO/scripts/$f"; done
mk "$REPO/scripts/tests/keep.test.sh"
mk "$REPO/scripts/typecheck-core.d.ts"
for f in keep.sh keep.mjs keep.py stale.sh stale.mjs stale.py; do mk "$LIVE/scripts/$f"; done
mk "$LIVE/scripts/tests/stale.test.sh"
mk "$LIVE/scripts/tests/keep.test.sh"
mk "$LIVE/scripts/live-only.json"
mk "$LIVE/scripts/typecheck-core.d.ts"
mk "$LIVE/scripts/subdir/nested.sh"
scripts_mirror_cleanup "$REPO/scripts" "$LIVE/scripts"; rc=$?
ck "cleanup succeeds on a normal repo" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
for f in keep.sh keep.mjs keep.py; do
  ck "repo script remains: $f" "$([ -f "$LIVE/scripts/$f" ] && echo 0 || echo 1)"
done
for f in stale.sh stale.mjs stale.py; do
  ck "stale script removed: $f" "$([ ! -e "$LIVE/scripts/$f" ] && echo 0 || echo 1)"
done
ck "tests/ is not mirrored or pruned" \
  "$([ -f "$LIVE/scripts/tests/stale.test.sh" ] && echo 0 || echo 1)"
ck "non-script files are untouched" \
  "$([ -f "$LIVE/scripts/live-only.json" ] && [ -f "$LIVE/scripts/typecheck-core.d.ts" ] && echo 0 || echo 1)"
ck "nested dirs are untouched" \
  "$([ -f "$LIVE/scripts/subdir/nested.sh" ] && echo 0 || echo 1)"

# --- partial checkout: missing repo dir must keep live ----------------------
reset
mk "$LIVE/scripts/stale.sh"
scripts_mirror_cleanup "$TD/no-repo" "$LIVE/scripts"; rc=$?
ck "missing repo dir is a no-op" \
  "$([ "$rc" -eq 0 ] && [ -f "$LIVE/scripts/stale.sh" ] && echo 0 || echo 1)"

# --- corrupt checkout: existing but empty repo dir must fail closed ---------
reset
mk "$LIVE/scripts/stale.sh"
scripts_mirror_cleanup "$REPO/scripts" "$LIVE/scripts" 2>"$TD/err"; rc=$?
ck "empty repo scripts dir fails closed" \
  "$([ "$rc" -eq 1 ] && [ -f "$LIVE/scripts/stale.sh" ] && echo 0 || echo 1)"
ck "empty repo scripts dir says why" \
  "$(grep -q 'has no runtime scripts' "$TD/err" && echo 0 || echo 1)"

# --- missing live dir is not an error --------------------------------------
scripts_mirror_cleanup "$REPO/scripts" "$TD/no-live"; rc=$?
ck "missing live dir is a no-op" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

echo
if [ "$fail" -ne 0 ]; then
  echo "restore-env-bootstrap: FAIL" >&2
  exit 1
fi
echo "restore-env-bootstrap: all $total checks passed"
