#!/usr/bin/env bash
# Offline regression for R3226: the run-end snapshot must stop leftover
# OpenCode processes before it pushes the final env-sync commit and packs the
# release.  Otherwise the bridge's interval timer can add a newer branch commit
# after the push, and the next restore falls back to the multi-GB clone.
#
# The process names are overridden so this test can never match a real
# OpenCode (which would kill the session running it).
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/stop-stale-bridges.sh"
TD="$(mktemp -d "${TMPDIR:-/tmp}/ssb-test.XXXXXX")"
# Never inspect or remove the real bridge's push lock from this test.
export ENV_SYNC_DIR="$TD/env-sync"
# Scope the liveness probe to this sandbox: every decoy below runs
# $TD/env-sync.sh, while a real env-sync.sh on the machine (the live round's
# interval push) must never be mistaken for the sandbox's lock owner.
export STOP_STALE_BRIDGES_ENV_SYNC_MATCH="$TD/env-sync\.sh( |$)"
PIDS=""
cleanup() {
  for pid in $PIDS; do
    kill -KILL "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true
  rm -rf "$TD"
}
trap cleanup EXIT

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

ck "helper is present" "$([ -f "$SCRIPT" ] && echo 1 || echo 0)"
ck "snapshot wrapper stops stragglers before snapshotctl" \
  "$(grep -Fq 'stop-stale-bridges.sh' "$HERE/snapshot-environment.sh" \
     && grep -Fq 'GITHUB_ACTIONS' "$HERE/snapshot-environment.sh" \
     && echo 1 || echo 0)"
ck "post-opencode phase stops daemons before claim recovery" \
  "$(awk '/stop-stale-bridges\.sh/ { s = NR }
          /recover-rollover-claims\.sh/ { r = NR }
          /start_snapshot\(\)/ { f = NR }
          END { exit !(s && r && f && s < r && s < f) }' \
        "$HERE/../workflows/iterate.yml" && echo 1 || echo 0)"
ck "production names are the real binaries, not shell argv" \
  "$(grep -Fq 'names=(opencode opencode-pty)' "$SCRIPT" \
     && grep -Fq 'pgrep -x' "$SCRIPT" \
     && echo 1 || echo 0)"

# Two fake "bridges": one main process and one pty daemon.  Linux `comm` is
# what pgrep -x matches, so the helper scripts rename themselves with prctl
# (copying /bin/sleep would not work: this image's sleep is a multicall binary
# that rejects an unknown argv[0]).
make_fake() {
  local name="$1"
  cat >"$TD/$name" <<PY
#!/usr/bin/env python3
import ctypes
import time
ctypes.CDLL("libc.so.6").prctl(15, b"$name", 0, 0, 0)
time.sleep(30)
PY
  chmod +x "$TD/$name"
}
make_fake ssb-test-main
make_fake ssb-test-pty
"$TD/ssb-test-main" &
p1=$!
"$TD/ssb-test-pty" &
p2=$!
PIDS="$p1 $p2"
sleep 0.5

dry="$(STOP_STALE_BRIDGES_NAMES='ssb-test-main ssb-test-pty' STOP_STALE_BRIDGES_DRY_RUN=1 bash "$SCRIPT")"
ck "dry run reports both fake bridges" \
  "$(printf '%s\n' "$dry" | grep -q "pid=$p1 " \
     && printf '%s\n' "$dry" | grep -q "pid=$p2 " \
     && echo 1 || echo 0)"
ck "dry run does not kill" \
  "$(kill -0 "$p1" 2>/dev/null && kill -0 "$p2" 2>/dev/null && echo 1 || echo 0)"

# GRACE=0 skips the poll loop: the fake children are still unreaped children
# of this shell, so kill -0 would report zombies for the whole grace window.
out="$(STOP_STALE_BRIDGES_NAMES='ssb-test-main ssb-test-pty' STOP_STALE_BRIDGES_GRACE=0 bash "$SCRIPT")"
ck "real run stops the leftovers" \
  "$(printf '%s\n' "$out" | grep -q 'stopping leftover' && echo 1 || echo 0)"
for pid in $PIDS; do
  wait "$pid" 2>/dev/null || true
done
all_gone=1
for pid in $PIDS; do
  kill -0 "$pid" 2>/dev/null && all_gone=0
done
ck "no fake bridge survives" "$([ "$all_gone" = 1 ] && echo 1 || echo 0)"

# R3226: snapshotctl's run-end env-sync takes this lock. A push child killed
# with the bridge leaves it behind; without cleanup both run-end attempts exit
# 75 and the release carries the previous environment (next restore clones).
mkdir -p "$ENV_SYNC_DIR.lock"
"$TD/ssb-test-main" &
p3=$!
PIDS="$PIDS $p3"
sleep 0.5
out="$(STOP_STALE_BRIDGES_NAMES='ssb-test-main' STOP_STALE_BRIDGES_GRACE=0 \
       STOP_STALE_BRIDGES_ENV_SYNC_GRACE=0 bash "$SCRIPT")"
ck "orphaned env-sync lock is removed" \
  "$([ ! -d "$ENV_SYNC_DIR.lock" ] \
     && printf '%s\n' "$out" | grep -Fq 'removing orphaned env-sync lock' \
     && echo 1 || echo 0)"
wait "$p3" 2>/dev/null || true

# The child may still be in its pre-lock squash check. Waiting only when the
# lock exists would let that push land after the run-end push.
printf '#!/usr/bin/env bash\nsleep 2\n' >"$TD/env-sync.sh"
bash "$TD/env-sync.sh" &
psync_wait=$!
PIDS="$PIDS $psync_wait"
"$TD/ssb-test-main" &
p5=$!
PIDS="$PIDS $p5"
sleep 0.3
out="$(STOP_STALE_BRIDGES_NAMES='ssb-test-main' STOP_STALE_BRIDGES_GRACE=0 \
       STOP_STALE_BRIDGES_ENV_SYNC_GRACE=10 bash "$SCRIPT" 2>&1)"
ck "pre-lock env-sync is awaited, not overlapped" \
  "$(printf '%s\n' "$out" | grep -Fq 'waiting up to 10s' \
     && ! printf '%s\n' "$out" | grep -Fq 'still running' \
     && echo 1 || echo 0)"
wait "$psync_wait" 2>/dev/null || true
wait "$p5" 2>/dev/null || true

# A live push still owns its lock: removing it would let two syncs overlap.
mkdir -p "$ENV_SYNC_DIR.lock"
printf '#!/usr/bin/env bash\nsleep 30\n' >"$TD/env-sync.sh"
bash "$TD/env-sync.sh" &
psync=$!
PIDS="$PIDS $psync"
"$TD/ssb-test-main" &
p4=$!
PIDS="$PIDS $p4"
sleep 0.5
out="$(STOP_STALE_BRIDGES_NAMES='ssb-test-main' STOP_STALE_BRIDGES_GRACE=0 \
       STOP_STALE_BRIDGES_ENV_SYNC_GRACE=0 bash "$SCRIPT" 2>&1)"
ck "lock held by a live env-sync is left alone" \
  "$([ -d "$ENV_SYNC_DIR.lock" ] \
     && printf '%s\n' "$out" | grep -Fq 'env-sync still running' \
     && echo 1 || echo 0)"
kill -KILL "$psync" 2>/dev/null || true
wait "$psync" 2>/dev/null || true
wait "$p4" 2>/dev/null || true
rm -rf "$ENV_SYNC_DIR.lock"

# A daemon that exited on its own can leave only the lock behind; cleanup must
# not depend on finding a process to kill.
mkdir -p "$ENV_SYNC_DIR.lock"
out="$(STOP_STALE_BRIDGES_NAMES='ssb-test-absent' \
       STOP_STALE_BRIDGES_ENV_SYNC_GRACE=0 bash "$SCRIPT")"
ck "orphan lock is cleaned even with no daemon to stop" \
  "$([ ! -d "$ENV_SYNC_DIR.lock" ] \
     && printf '%s\n' "$out" | grep -Fq 'removing orphaned env-sync lock' \
     && echo 1 || echo 0)"

out="$(STOP_STALE_BRIDGES_NAMES='ssb-test-absent' bash "$SCRIPT")"
ck "no-match run is a quiet no-op" \
  "$(printf '%s\n' "$out" | grep -Fq '[stale-bridge] none' && echo 1 || echo 0)"

ck "bash -n stop-stale-bridges.sh" \
  "$(bash -n "$SCRIPT" >/dev/null 2>&1 && echo 1 || echo 0)"

echo "stop-stale-bridges: ${checks} checks, $([ "$fail" = 0 ] && echo PASS || echo FAIL)"
exit "$fail"
