#!/usr/bin/env bash
# R3911: hard rolling run-time budget for the CI loop.
#
# Operator requirement: at most 60 minutes of active round time in any rolling
# 12-hour window. The existing BUDGET_SECONDS / 6h job cap only bounded ONE run;
# a relay chain could still run for days. This helper stores the completed and
# in-flight intervals in one repository variable and computes the exact overlap
# of every interval with the trailing window.
#
# State format: `token:start_epoch:end_epoch;...` in CI_RUN_BUDGET_LEDGER.
# A newly reserved round is stored with end=start+allowance (the full worst
# case), then finalized to its actual end. If the runner dies or is cancelled
# before finalize, the conservative reservation stays in the ledger and still
# counts against the cap.
#
# A round is only admitted when the remaining allowance is greater than the
# tail margin plus CI_RUN_BUDGET_MIN_START_SECONDS (default 600s). This keeps a
# nearly exhausted window from launching a job that would spend its setup time
# and immediately hit the deadline (which could overrun the ledger). Reserve
# additionally rejects a round when the absolute deadline has already passed
# at reserve time (--current, default --now): a very slow checkout/self-test
# phase fails closed as a clean budget hold instead of running with zero time.
#
# Usage:
#   run-budget.sh check    [--repo owner/repo] [--now epoch]
#   run-budget.sh reserve  [--repo owner/repo] [--now epoch] [--current epoch] [--token id]
#   run-budget.sh finalize [--repo owner/repo] [--now epoch] --token id --start epoch --end epoch
#
# Output is key=value on stdout; exits 0 on a decision, non-zero when the
# ledger cannot be read/validated/written (callers fail closed).
set -uo pipefail

CMD="${1:-}"
[ $# -gt 0 ] && shift

VAR="${CI_RUN_BUDGET_LEDGER_VAR:-CI_RUN_BUDGET_LEDGER}"
LIMIT="${CI_RUN_BUDGET_LIMIT_SECONDS:-3600}"
WINDOW="${CI_RUN_BUDGET_WINDOW_SECONDS:-43200}"
MARGIN="${CI_RUN_BUDGET_TAIL_MARGIN_SECONDS:-120}"
MIN_START="${CI_RUN_BUDGET_MIN_START_SECONDS:-600}"
REPO="${GITHUB_REPOSITORY:-}"
NOW_ARG="${CI_RUN_BUDGET_NOW:-}"
CUR_ARG=""
TOKEN="${CI_RUN_BUDGET_TOKEN:-}"
START_ARG=""
END_ARG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)  REPO="${2:-}"; shift 2 ;;
    --token) TOKEN="${2:-}"; shift 2 ;;
    --start) START_ARG="${2:-}"; shift 2 ;;
    --end)   END_ARG="${2:-}"; shift 2 ;;
    --now)   NOW_ARG="${2:-}"; shift 2 ;;
    --current) CUR_ARG="${2:-}"; shift 2 ;;
    *)
      echo "run-budget: unknown argument: $1" >&2
      exit 64
      ;;
  esac
done

case "$CMD" in
  check|reserve|finalize) ;;
  *)
    echo "run-budget: usage: $0 check|reserve|finalize [options]" >&2
    exit 64
    ;;
esac

case "$LIMIT" in ''|*[!0-9]*) LIMIT=3600 ;; esac
[ "$LIMIT" -gt 0 ] 2>/dev/null || LIMIT=3600
case "$WINDOW" in ''|*[!0-9]*) WINDOW=43200 ;; esac
[ "$WINDOW" -gt 0 ] 2>/dev/null || WINDOW=43200
case "$MARGIN" in ''|*[!0-9]*) MARGIN=120 ;; esac
# A tail margin >= the limit could never launch; clamp to limit-1 (0 when
# limit=1) so custom test/operator values still have a well-defined decision.
if [ "$MARGIN" -ge "$LIMIT" ]; then MARGIN=$((LIMIT - 1)); fi
case "$MIN_START" in ''|*[!0-9]*) MIN_START=600 ;; esac
# The minimum-start gate must never make a valid limit impossible to launch.
# Clamp it to limit-margin-1; tiny operator/test limits then degrade to the
# plain margin gate (min_start=0).
_min_max=$((LIMIT - MARGIN - 1))
[ "$_min_max" -lt 0 ] && _min_max=0
if [ "$MIN_START" -gt "$_min_max" ]; then MIN_START="$_min_max"; fi

case "$NOW_ARG" in
  ''|*[!0-9]*) NOW=$(date +%s) ;;
  *) NOW="$NOW_ARG" ;;
esac
case "$CUR_ARG" in
  ''|*[!0-9]*) CUR="$NOW" ;;
  *) CUR="$CUR_ARG" ;;
esac

if [ -z "$REPO" ]; then
  echo "error=missing_repo"
  exit 64
fi

if [ -z "$TOKEN" ]; then
  TOKEN="r${NOW}_$$"
fi
case "$TOKEN" in
  *[!A-Za-z0-9_.-]*|'')
    echo "error=invalid_token"
    exit 64
    ;;
esac

ERRF="$(mktemp "${TMPDIR:-/tmp}/run-budget.XXXXXX")" || {
  echo "error=mktemp_failed"
  exit 2
}
trap 'rm -f "$ERRF"' EXIT

# `gh variable get` prints "variable not found"/404 when the variable has
# never been created; that is an empty ledger. Any other API failure must not
# be mistaken for "no usage" (that would silently bypass the cap).
RAW=""
if out=$(gh variable get "$VAR" --repo "$REPO" 2>"$ERRF"); then
  RAW="$out"
else
  if grep -qiE 'not found|404|not Found' "$ERRF"; then
    RAW=""
  else
    cat "$ERRF" >&2
    echo "error=ledger_read_failed"
    exit 2
  fi
fi
RAW="$(printf '%s' "$RAW" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"

AWK_OUT="$(
  printf '%s' "$RAW" | awk \
    -v mode="$CMD" \
    -v raw="$RAW" \
    -v now="$NOW" \
    -v limit="$LIMIT" \
    -v window="$WINDOW" \
    -v margin="$MARGIN" \
    -v min_start="$MIN_START" \
    -v cur="$CUR" \
    -v tok_arg="$TOKEN" \
    -v st_arg="$START_ARG" \
    -v end_arg="$END_ARG" '
  function usage_at(t,    i, lo, c, sum) {
    sum = 0
    lo = t - window
    for (i = 1; i <= n; i++) {
      if (en[i] > lo) {
        c = en[i] - (st[i] > lo ? st[i] : lo)
        if (c > 0) sum += c
      }
    }
    return sum
  }
  function calc_next_at(    maxe, target, lo, hi, mid) {
    maxe = now
    for (i = 1; i <= n; i++) if (en[i] > maxe) maxe = en[i]
    target = limit - margin - min_start - 1
    if (target < 0) target = 0
    lo = now + 1
    hi = maxe + window + 1
    if (hi < lo) hi = lo
    while (lo < hi) {
      mid = int((lo + hi) / 2)
      if (usage_at(mid) <= target) hi = mid
      else lo = mid + 1
    }
    return lo
  }
  BEGIN {
    n = 0
    bad = 0
    runway_short = 0
    if (raw != "" && raw != "-") {
      m = split(raw, parts, ";")
      for (i = 1; i <= m; i++) {
        if (split(parts[i], f, ":") != 3) { bad = 1; continue }
        if (f[1] !~ /^[A-Za-z0-9_.-]+$/ || f[2] !~ /^[0-9]+$/ || f[3] !~ /^[0-9]+$/) {
          bad = 1; continue
        }
        s = f[2] + 0
        e = f[3] + 0
        if (e < s) { bad = 1; continue }
        n++
        tk[n] = f[1]
        st[n] = s
        en[n] = e
      }
    }
    if (bad) {
      print "error=invalid_ledger"
      exit 2
    }

    # Drop intervals whose end is already outside the trailing window.
    m = 0
    for (i = 1; i <= n; i++) {
      if (en[i] > now - window) {
        m++
        tk[m] = tk[i]
        st[m] = st[i]
        en[m] = en[i]
      }
    }
    n = m

    allowance = 0
    start_out = 0
    deadline = 0

    if (mode == "reserve") {
      used = usage_at(now)
      rem = limit - used
      if (rem < 0) rem = 0
      avail = (rem > margin + min_start) ? 1 : 0
      if (avail) {
        allowance = rem
        start_out = now
        deadline = now + rem - margin
        # A job whose pre-reserve setup (checkout/self-tests/clone) already
        # consumed the runway must not start restore/OpenCode and overrun the
        # ledger with setup time; fail closed as a normal budget hold. There is
        # no exact future time to advertise here (the running window slides
        # directly), so next_at stays 0 and the watchdog 10min tick retries.
        if (cur >= deadline) {
          avail = 0
          runway_short = 1
        }
      }
      if (avail) {
        # Worst-case reservation: counts as a full allowance until finalized.
        n++
        tk[n] = tok_arg
        st[n] = now
        en[n] = now + rem
        used = usage_at(now)
        rem = 0
      }
    } else if (mode == "finalize") {
      if (tok_arg == "" || st_arg == "" || end_arg == "" ||
          st_arg !~ /^[0-9]+$/ || end_arg !~ /^[0-9]+$/) {
        print "error=invalid_arguments"
        exit 64
      }
      found = 0
      for (i = 1; i <= n; i++) {
        if (tk[i] == tok_arg) {
          found = 1
          ne = end_arg + 0
          if (ne < st[i]) ne = st[i]
          # Record the actual end even when it overruns the worst-case
          # reservation: hiding cleanup overrun would let the next round start
          # before the 12h window really has capacity again.
          if (ne > st[i] + window) ne = st[i] + window
          en[i] = ne
          break
        }
      }
      if (!found) {
        # The reservation could be missing if a state write was lost or the
        # entry already aged out; record the measured interval conservatively
        # rather than dropping it.
        ns = st_arg + 0
        ne = end_arg + 0
        if (ne < ns) ne = ns
        if (ne > ns + window) ne = ns + window
        n++
        tk[n] = tok_arg
        st[n] = ns
        en[n] = ne
      }
      used = usage_at(now)
      rem = limit - used
      if (rem < 0) rem = 0
      avail = (rem > margin + min_start) ? 1 : 0
    } else {
      used = usage_at(now)
      rem = limit - used
      if (rem < 0) rem = 0
      avail = (rem > margin + min_start) ? 1 : 0
    }

    next_at = 0
    if (!avail && !runway_short) next_at = calc_next_at()

    out = ""
    for (i = 1; i <= n; i++) {
      if (out != "") out = out ";"
      out = out tk[i] ":" st[i] ":" en[i]
    }
    if (out == "") out = "-"

    print "available=" (avail ? "true" : "false")
    print "used=" used
    print "remaining=" rem
    print "next_at=" next_at
    print "limit=" limit
    print "window=" window
    print "margin=" margin
    print "min_start=" min_start
    if (mode == "reserve" && avail) {
      print "token=" tok_arg
      print "start=" start_out
      print "allowance=" allowance
      print "deadline=" deadline
    }
    print "ledger=" out
  }
  '
)" || {
  printf '%s\n' "$AWK_OUT"
  exit 2
}

field() {
  printf '%s\n' "$AWK_OUT" | sed -n "s/^$1=//p" | tail -1
}

AVAIL="$(field available)"
NEW_LEDGER="$(field ledger)"
if [ -z "$AVAIL" ] || [ -z "$NEW_LEDGER" ]; then
  printf '%s\n' "$AWK_OUT"
  echo "error=empty_decision"
  exit 2
fi

# check is read-only; reserve only writes when it actually hands out budget;
# finalize always persists the actual interval (and the pruning).
if [ "$CMD" = "finalize" ] || { [ "$CMD" = "reserve" ] && [ "$AVAIL" = "true" ]; }; then
  if ! gh variable set "$VAR" --body "$NEW_LEDGER" --repo "$REPO" >/dev/null 2>&1; then
    printf '%s\n' "$AWK_OUT"
    echo "error=ledger_write_failed"
    exit 2
  fi
fi

printf '%s\n' "$AWK_OUT"
exit 0
