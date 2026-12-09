#!/usr/bin/env bash
# R3580: dynamic regression for `rebuild-baseline.sh`.
#
# This is the only script in the repo that `rm -rf`s most of a working tree and
# then `git push --force`s `main`. It runs under `if: always()`, so it is reached
# even when the sessions clone FAILED -- exactly the moment `SESSIONS_DIR` may be
# empty, relative, or pointing at the CI checkout itself. If the guards rot, the
# next failed clone silently resets and force-pushes the wrong repository.
#
# Everything below is a real invocation of the script against throwaway git
# repositories (bare remote included), so the guards are proven by their effect
# (files still there / remote refs untouched), not by matching source text.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/rebuild-baseline.sh"
YML="$HERE/../workflows/iterate.yml"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -f "$S" ] || { echo "FAIL  rebuild-baseline.sh exists"; echo "rebuild-baseline: FAIL"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "SKIP  git is required"; echo "rebuild-baseline: SKIP"; exit 0; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/rebuild-baseline.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/home"
# Isolate from the developer's global git config and from the enclosing CI
# checkout: nothing here may resolve to the real repository.
export GIT_CONFIG_NOSYSTEM=1
export HOME="$tmp/home"
git config --file "$HOME/.gitconfig" user.name t
git config --file "$HOME/.gitconfig" user.email t@example.invalid

run() { # run <SESSIONS_DIR-or-empty> -> sets OUT, RC
  if [ -z "${1-}" ]; then
    OUT=$(env -u SESSIONS_DIR HOME="$HOME" GIT_CONFIG_NOSYSTEM=1 \
            timeout 120 bash "$S" 2>&1); RC=$?
  else
    OUT=$(SESSIONS_DIR="$1" HOME="$HOME" GIT_CONFIG_NOSYSTEM=1 \
            timeout 120 bash "$S" 2>&1); RC=$?
  fi
}

# mk_repo <dir> <origin-url-or-empty> [commit:1|0]
# Builds a realistic sessions checkout with live state that a reset must remove,
# durable files that must survive, and a sentinel that proves nothing ran.
mk_repo() {
  local d="$1" o="$2" c="${3:-1}"
  mkdir -p "$d"
  git init -q -b main "$d" || return 1
  mkdir -p "$d/sessions" "$d/state" "$d/tasks" "$d/opencode/data" "$d/opencode/config"
  echo keep          > "$d/keep.txt"
  echo durable       > "$d/opencode/config/service-demo.env"
  echo session       > "$d/sessions/a.json"
  echo state         > "$d/state/b"
  echo task          > "$d/tasks/c"
  echo db            > "$d/opencode/data/db.sqlite"
  echo chats         > "$d/opencode/config/tg-chats.json"
  echo loop          > "$d/loop-state.md"
  echo sentinel      > "$d/SENTINEL"
  [ -n "$o" ] && git -C "$d" remote add origin "$o"
  if [ "$c" = "1" ]; then
    git -C "$d" add -A >/dev/null 2>&1
    git -C "$d" -c user.name=t -c user.email=t@example.invalid commit -qm init >/dev/null 2>&1
  fi
  return 0
}
mk_bare() { git init -q --bare "$1"; }
sha() { git -C "$1" rev-parse --verify -q "$2" 2>/dev/null || true; }

echo sentinel > "$tmp/outside-sentinel"

# ---------------------------------------------------------------- refusal gates
run ""
ck "empty SESSIONS_DIR is refused" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
ck "empty SESSIONS_DIR reports the reason" "$(grep -q 'SESSIONS_DIR is empty' <<<"$OUT" && echo 0 || echo 1)"
ck "refusal uses the ::error:: annotation" "$(grep -q '::error::rebuild-baseline:' <<<"$OUT" && echo 0 || echo 1)"

run "relative/sessions"
ck "relative SESSIONS_DIR is refused" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
ck "relative SESSIONS_DIR names the path" "$(grep -q 'is not absolute' <<<"$OUT" && echo 0 || echo 1)"

mkdir -p "$tmp/no-git"
echo sentinel > "$tmp/no-git/SENTINEL"
run "$tmp/no-git"
ck "checkout without .git is refused" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
ck "checkout without .git names the clone failure" "$(grep -q 'clone failed' <<<"$OUT" && echo 0 || echo 1)"
ck "refused checkout keeps its files" "$([ -f "$tmp/no-git/SENTINEL" ] && echo 0 || echo 1)"

# `.git` present but not a git dir: the dir test alone must not be enough.
mkdir -p "$tmp/broken-git/.git"
echo sentinel > "$tmp/broken-git/SENTINEL"
run "$tmp/broken-git"
ck ".git that is not a repo is refused" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
ck "broken .git reports not-a-work-tree" "$(grep -q 'is not a git work tree' <<<"$OUT" && echo 0 || echo 1)"
ck "broken .git keeps the working tree" "$([ -f "$tmp/broken-git/SENTINEL" ] && echo 0 || echo 1)"

bare="$tmp/opencode-sessions.git"
mk_bare "$bare"
before_main="$(sha "$bare" refs/heads/main)"

d="$tmp/no-origin"; mk_repo "$d" ""
run "$d"
ck "missing origin is refused" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
ck "missing origin names the wrong-repo guard" "$(grep -q 'not the sessions repo' <<<"$OUT" && echo 0 || echo 1)"
ck "missing origin wipes nothing" "$([ -f "$d/SENTINEL" ] && [ -f "$d/sessions/a.json" ] && echo 0 || echo 1)"

d="$tmp/wrong-origin"; mk_repo "$d" "https://github.com/someone/else.git"
run "$d"
ck "foreign origin is refused" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
ck "foreign origin is echoed in the error" "$(grep -q "origin is 'https://github.com/someone/else.git'" <<<"$OUT" && echo 0 || echo 1)"
ck "foreign origin wipes nothing" "$([ -f "$d/SENTINEL" ] && [ -f "$d/opencode/config/tg-chats.json" ] && echo 0 || echo 1)"
ck "foreign origin leaves the remote untouched" "$([ "$(sha "$bare" refs/heads/main)" = "$before_main" ] && echo 0 || echo 1)"

d="$tmp/empty-repo"; mk_repo "$d" "$bare" 0
run "$d"
ck "repo with no commits is refused" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
ck "no-commit repo fails at the detach step" "$(grep -q 'cannot detach HEAD' <<<"$OUT" && echo 0 || echo 1)"
ck "no-commit repo pushes nothing" "$([ -z "$(sha "$bare" refs/heads/main)" ] && echo 0 || echo 1)"

ck "refusals never touch anything outside SESSIONS_DIR" "$([ -f "$tmp/outside-sentinel" ] && echo 0 || echo 1)"

# ------------------------------------------------------------------ reset path
d="$tmp/good"; mk_repo "$d" "$bare"
run "$d"
ck "valid sessions repo is reset" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "reset reports the push (no silent success)" "$(grep -q 'baseline pushed (single commit)' <<<"$OUT" && echo 0 || echo 1)"
ck "reset reports the tag push" "$(grep -q 'baseline tag pushed' <<<"$OUT" && echo 0 || echo 1)"
# The reset is surgical: it removes the enumerated runtime/state paths, not the
# whole tree. Anything else (here SENTINEL) must survive -- a `rm -rf .` style
# rewrite would silently drop tracked files from the new baseline.
ck "reset keeps files outside the state paths" "$([ -f "$d/SENTINEL" ] && echo 0 || echo 1)"
ck "reset removed sessions/ state/ tasks/" \
   "$([ ! -d "$d/sessions" ] && [ ! -d "$d/state" ] && [ ! -d "$d/tasks" ] && echo 0 || echo 1)"
ck "reset removed loop-state.md" "$([ ! -f "$d/loop-state.md" ] && echo 0 || echo 1)"
ck "reset replaced opencode/data with .gitkeep" \
   "$([ -f "$d/opencode/data/.gitkeep" ] && [ ! -f "$d/opencode/data/db.sqlite" ] && echo 0 || echo 1)"
ck "reset removed the runtime chat registry" "$([ ! -f "$d/opencode/config/tg-chats.json" ] && echo 0 || echo 1)"
ck "reset kept non-runtime config" "$([ -f "$d/opencode/config/service-demo.env" ] && echo 0 || echo 1)"
ck "reset writes the ignore rules" "$(grep -qx 'sessions/' "$d/.gitignore" && grep -qx '!opencode/data/.gitkeep' "$d/.gitignore" && echo 0 || echo 1)"

ck "remote main is exactly one baseline commit" "$([ "$(git -C "$bare" rev-list --count main 2>/dev/null)" = "1" ] && echo 0 || echo 1)"
ck "remote main keeps non-state files" "$(git -C "$bare" ls-tree -r --name-only main 2>/dev/null | grep -qx 'SENTINEL' && echo 0 || echo 1)"
ck "remote main carries keep.txt (not an empty tree)" "$(git -C "$bare" ls-tree -r --name-only main 2>/dev/null | grep -qx 'keep.txt' && echo 0 || echo 1)"
ck "remote main carries the regenerated .gitkeep" "$(git -C "$bare" ls-tree -r --name-only main 2>/dev/null | grep -qx 'opencode/data/.gitkeep' && echo 0 || echo 1)"
main_sha="$(sha "$bare" refs/heads/main)"
ck "remote baseline tag matches the new main" "$([ -n "$main_sha" ] && [ "$(sha "$bare" refs/tags/baseline)" = "$main_sha" ] && echo 0 || echo 1)"
ck "local repo ends on main with a clean tree" \
   "$([ "$(git -C "$d" symbolic-ref --short HEAD 2>/dev/null)" = "main" ] && [ -z "$(git -C "$d" status --porcelain 2>/dev/null)" ] && echo 0 || echo 1)"

# ------------------------------------------------------------------ push failure
# A push that cannot succeed must fail the step: reporting success would leave
# the operator believing the reset landed while the remote still holds the old
# baseline. `sleep 4` between the five attempts bounds this at ~20s.
d="$tmp/push-fail"; mk_repo "$d" "$tmp/dead-opencode-sessions.git"
run "$d"
ck "unreachable origin fails the reset" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
ck "push failure is reported after all attempts" "$(grep -q 'failed after 5 attempts' <<<"$OUT" && echo 0 || echo 1)"
ck "push failure is not reported as success" "$(grep -q 'baseline pushed (single commit)' <<<"$OUT" && echo 1 || echo 0)"

# ------------------------------------------------------------- workflow wiring
ck "workflow runs rebuild-baseline.test.sh" "$(grep -qF 'rebuild-baseline.test.sh' "$YML" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "rebuild-baseline: FAIL"
  exit 1
fi
echo "rebuild-baseline: PASS"
