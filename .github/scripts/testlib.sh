#!/usr/bin/env bash
# R3787: minimal shared test harness for .github/scripts/*.test.sh.
#
# Scope is deliberately small: one assertion semantic, one temp-dir cleanup
# hook, and a summary format. Existing tests keep their local ck() variants
# until they are touched; new/refactored tests source this file so a PASS is
# always rc=0 and a suite always ends with "<name>: PASS|FAIL".
#
# Usage:
#   . "$HERE/testlib.sh"
#   td="$(testlib_tmpdir)"; trap testlib_cleanup EXIT
#   ck "message" "$?"
#   testlib_assert_eq "message" "$got" "$want"
#   testlib_finish "suite-name"
set -uo pipefail

fail=0
TESTLIB_CHECKS=0
TESTLIB_TMPDIRS=()

ck() {
  local name="$1" rc="$2" extra="${3:-}"
  TESTLIB_CHECKS=$((TESTLIB_CHECKS + 1))
  if [ "$rc" -eq 0 ]; then
    printf 'PASS  %s\n' "$name"
  else
    printf 'FAIL  %s%s\n' "$name" "${extra:+  $extra}"
    fail=$((fail + 1))
  fi
}

testlib_assert_eq() {
  local name="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then
    ck "$name" 0
  else
    ck "$name" 1 "(got=${got:-<empty>} want=${want:-<empty>})"
  fi
}

testlib_assert_contains() {
  local name="$1" needle="$2" haystack="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    ck "$name" 0
  else
    ck "$name" 1
  fi
}

testlib_assert_file_contains() {
  local name="$1" file="$2" needle="$3"
  if grep -qF -- "$needle" "$file" 2>/dev/null; then
    ck "$name" 0
  else
    ck "$name" 1
  fi
}

testlib_tmpdir() {
  local dir
  dir="$(mktemp -d "${TMPDIR:-/tmp}/testlib.XXXXXX")"
  TESTLIB_TMPDIRS+=("$dir")
  printf '%s' "$dir"
}

testlib_cleanup() {
  local dir
  for dir in "${TESTLIB_TMPDIRS[@]:-}"; do
    [ -n "$dir" ] && rm -rf "$dir"
  done
}

testlib_finish() {
  local suite="$1"
  if [ "$fail" -eq 0 ]; then
    printf '%s: PASS (%d checks)\n' "$suite" "$TESTLIB_CHECKS"
    exit 0
  fi
  printf '%s: FAIL (%d/%d checks)\n' "$suite" "$fail" "$TESTLIB_CHECKS"
  exit 1
}
