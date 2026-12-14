#!/usr/bin/env bash
# R3589: dynamic regression for `write_quota_fork_request`.
#
# When a quota 429 is followed by a successful probe (200), the watcher asks the
# owning Bot to fork that exact conversation by dropping a JSON request file in
# a shared directory. Nothing tested this before: a wrong sid validation would
# let a malformed line inject a path, a stale `.tmp` would accumulate forever,
# and a missing field would make the Bot side silently ignore the request.
#
# The real function is eval'd with a recording `log` and a temp request dir;
# no network, no watcher.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WATCH="$HERE/egress-watch.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/quota-fork.XXXXXX")"
trap 'chmod -R u+w "$TD" 2>/dev/null; rm -rf "$TD"' EXIT

wf=$(sed -n '/^write_quota_fork_request()/,/^}/p' "$WATCH")
ck "egress-watch defines write_quota_fork_request" "$([ -n "$wf" ] && echo 0 || echo 1)"
if [ -z "$wf" ]; then
  echo "quota-fork: FAIL (function missing)"
  exit 1
fi

LOG="$TD/log"
log() { printf '%s\n' "$*" >> "$LOG"; }
export QUOTA_FORK_DIR="$TD/req"
export CUR_UP="relay-a"
export selected_egress="203.0.113.7"
export GITHUB_RUN_ID="4242"
eval "$wf"

reset_state() {
  chmod -R u+w "$TD" 2>/dev/null
  rm -rf "$QUOTA_FORK_DIR" "$LOG"
  mkdir -p "$QUOTA_FORK_DIR"
  : > "$LOG"
  export FORK_ON_QUOTA_200=1
  export QUOTA_FORK_DIR="$TD/req"
  export CUR_UP="relay-a"
  export selected_egress="203.0.113.7"
  export GITHUB_RUN_ID="4242"
}

SID='ses_AbCdEfGhIjKlMnOpQrStUvWx'
files() { find "$QUOTA_FORK_DIR" -maxdepth 1 -type f -name '*.json' 2>/dev/null | sort; }
tmps() { find "$QUOTA_FORK_DIR" -maxdepth 1 -type f -name '*.tmp' 2>/dev/null; }

# ------------------------------------------------------------------ happy path
reset_state
rc=0; write_quota_fork_request "$SID" '2026-12-09T06:00:00Z' || rc=$?
ck "a valid request returns 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "exactly one request file is written" "$([ "$(files | wc -l)" -eq 1 ] && echo 0 || echo 1)"
f=$(files | head -1)
ck "the temp file never survives" "$([ -z "$(tmps)" ] && echo 0 || echo 1)"
ck "the filename is <epoch-ms>-<sid>-<pid>.json" \
  "$(printf '%s' "$(basename "$f")" | grep -Eq "^[0-9]{13}-${SID}-[0-9]+\.json$" && echo 0 || echo 1)"
ck "the payload is valid JSON" "$(jq -e . "$f" >/dev/null 2>&1 && echo 0 || echo 1)"
ck "the reason names the probe that kept the round" \
  "$([ "$(jq -r .reason "$f")" = "quota-probe-200" ] && echo 0 || echo 1)"
ck "the session id is preserved verbatim" "$([ "$(jq -r .sid "$f")" = "$SID" ] && echo 0 || echo 1)"
ck "the message timestamp is preserved" \
  "$([ "$(jq -r .msg_at "$f")" = '2026-12-09T06:00:00Z' ] && echo 0 || echo 1)"
ck "the upstream that answered 429 is recorded" "$([ "$(jq -r .upstream "$f")" = 'relay-a' ] && echo 0 || echo 1)"
ck "the selected egress is recorded" "$([ "$(jq -r .egress "$f")" = '203.0.113.7' ] && echo 0 || echo 1)"
ck "the run id is recorded so the Bot can attribute it" "$([ "$(jq -r .run "$f")" = '4242' ] && echo 0 || echo 1)"
ck "ts is a numeric epoch in the payload" \
  "$(jq -e '(.ts | type) == "number" and .ts > 1000000000000' "$f" >/dev/null 2>&1 && echo 0 || echo 1)"
ck "the written request is logged with its file name" \
  "$(grep -q "quota fork request written (sid=$SID, file=$(basename "$f"), dir=$QUOTA_FORK_DIR)" "$LOG" && echo 0 || echo 1)"

# Missing optional inputs must degrade to explicit placeholders, never to a
# dropped field: the Bot side reads all seven keys.
reset_state
write_quota_fork_request "$SID" ""
f=$(files | head -1)
ck "an empty msg_at becomes ?" "$([ "$(jq -r .msg_at "$f")" = '?' ] && echo 0 || echo 1)"
# Run the fallback in a child bash with the variables removed from its
# environment. `unset` in a subshell is not reliable in every CI shell (a
# readonly exported variable keeps the old value), and that turned these two
# assertions into environment tests instead of function tests.
(
  export -f log write_quota_fork_request
  env -u GITHUB_RUN_ID -u selected_egress \
    LOG="$LOG" QUOTA_FORK_DIR="$QUOTA_FORK_DIR" CUR_UP="$CUR_UP" \
    FORK_ON_QUOTA_200="${FORK_ON_QUOTA_200:-1}" \
    bash -c 'write_quota_fork_request "$1" "$2"' _ "$SID" "m1"
)
ck "the fallback request is a second file" "$([ "$(files | wc -l)" -eq 2 ] && echo 0 || echo 1)"
# R3846：文件名的字典序不等于写入顺序。名字是 <epoch-ms>-<sid>-<pid>.json，
# R3795 把 fallback 写入挪到子 bash 后，两次写入可能落在同一毫秒，先后就由
# 两个进程的 pid 字符串决定；实测 CI 上 `sort | tail -1` 选中的是**第一个**
# 请求（payload msg_at="?"），于是这两条断言拿旧请求去验「unset 变空串」。
# 按内容挑出 msg_at=m1 的那份请求，不再用名字排序猜。
f=$(for x in $(files); do
      [ "$(jq -r .msg_at "$x" 2>/dev/null || true)" = "m1" ] && printf '%s\n' "$x"
    done | head -1)
ck "the fallback request is found by msg_at" "$([ -n "$f" ] && echo 0 || echo 1)"
run_v=$(jq -r .run "$f" 2>/dev/null || true)
egress_v=$(jq -r .egress "$f" 2>/dev/null || true)
ck "an unset run id becomes an empty string" "$([ "$run_v" = '' ] && echo 0 || echo 1)"
[ "$run_v" = '' ] || echo "  payload: $(jq -c . "$f" 2>/dev/null || echo '<invalid>')"
ck "an unset egress becomes an empty string" "$([ "$egress_v" = '' ] && echo 0 || echo 1)"
[ "$egress_v" = '' ] || echo "  payload: $(jq -c . "$f" 2>/dev/null || echo '<invalid>')"

# Two real requests never overwrite each other (the ts+pid suffix differs).
reset_state
for i in 1 2 3; do write_quota_fork_request "$SID" "m$i"; done
ck "three requests produce three files" "$([ "$(files | wc -l)" -eq 3 ] && echo 0 || echo 1)"
ck "the three files carry distinct msg_at values" \
  "$([ "$(for x in $(files); do jq -r .msg_at "$x"; done | sort -u | wc -l)" -eq 3 ] && echo 0 || echo 1)"

# ------------------------------------------------------------------- opt-out
reset_state
export FORK_ON_QUOTA_200=0
rc=0; write_quota_fork_request "$SID" "m1" || rc=$?
ck "FORK_ON_QUOTA_200=0 writes nothing" "$([ -z "$(files)" ] && echo 0 || echo 1)"
ck "FORK_ON_QUOTA_200=0 is logged" \
  "$(grep -q 'quota fork disabled (FORK_ON_QUOTA_200=0)' "$LOG" && echo 0 || echo 1)"
ck "disabling the fork still returns 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ------------------------------------------------------------- sid rejection
# A line that cannot name a Bot session must never become a path component.
for bad in '' 'runtime' 'ses_' 'ses_ok/../etc' 'ses_a b' 'session=ses_AbC' 'xses_AbC' 'ses_AbC;rm -rf /' "$(printf 'ses_AbC\ttab')"; do
  reset_state
  rc=0; write_quota_fork_request "$bad" "m1" || rc=$?
  ck "rejects sid [${bad:0:14}] without writing" \
    "$([ -z "$(files)" ] && [ "$rc" -eq 0 ] && echo 0 || echo 1)"
done
ck "every rejected sid is explained in the log" \
  "$([ "$(grep -c 'quota fork skipped: quota line has no valid session=' "$LOG")" -eq 1 ] && echo 0 || echo 1)"

# --------------------------------------------------------------- bad target
reset_state
: > "$TD/not-a-dir"
export QUOTA_FORK_DIR="$TD/not-a-dir/sub"
rc=0; write_quota_fork_request "$SID" "m1" || rc=$?
ck "an unusable directory is logged" \
  "$(grep -q "quota fork request dir unavailable: $QUOTA_FORK_DIR" "$LOG" && echo 0 || echo 1)"
ck "an unusable directory never aborts the watcher" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# A read-only directory makes `mkdir -p` succeed but the write fail: the
# failure must be reported and the stray temp must be cleaned up.
reset_state
chmod 500 "$QUOTA_FORK_DIR"
rc=0; write_quota_fork_request "$SID" "m1" || rc=$?
chmod 700 "$QUOTA_FORK_DIR"
ck "an unwritable directory is reported as a write failure" \
  "$(grep -q "quota fork request write FAILED (sid=$SID, dir=$QUOTA_FORK_DIR)" "$LOG" && echo 0 || echo 1)"
ck "a write failure leaves no partial request" "$([ -z "$(files)" ] && echo 0 || echo 1)"
ck "a write failure leaves no temp file" "$([ -z "$(tmps)" ] && echo 0 || echo 1)"
ck "a write failure still returns 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "quota-fork: PASS ($total checks)"; else echo "quota-fork: FAIL ($total checks)"; fi
exit "$fail"
