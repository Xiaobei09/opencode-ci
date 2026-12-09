#!/usr/bin/env bash
# R3226: stop leftover OpenCode processes before the run-end snapshot.
#
# The run-end snapshot assumes the bridge has exited: it pushes the final
# env-sync commit and then packs $HOME from the same state.  An OpenCode step
# can return while an `opencode` daemon (and its pty helper) is still alive,
# though.  The orphan keeps the interval env-sync timer running, so a new
# branch commit can land after the run-end push.  The release packed afterwards
# no longer matches the branch tip, and the next run pays a full env-sync clone
# (~40s) instead of using the release.  Worse, the orphan writes to $HOME while
# the archive is being captured.
#
# Stop them before snapshotctl starts.  TERM first so state can be flushed, KILL
# only after a short grace period.  The bridge runs env-sync.sh as a separate
# child, so a push that was in flight keeps running; wait for it to release the
# lock, and drop the lock if that child died with the daemon.  Otherwise the
# run-end push exits 75 twice and the release carries the previous environment.
#
# Test hook: STOP_STALE_BRIDGES_NAMES overrides the process names.  The normal
# run always uses the real names; the offline test uses it so it can never kill
# the developer's OpenCode.
set -u

DRY_RUN="${STOP_STALE_BRIDGES_DRY_RUN:-0}"
GRACE_SECONDS="${STOP_STALE_BRIDGES_GRACE:-5}"

# The bridge spawns env-sync.sh as a child, so a push that was in flight when
# its parent stopped is usually still running. Let it finish before snapshotctl
# takes the lock for the run-end push: an interval push that lands after the
# run-end push would make the freshly packed release stale again. The child can
# still be in its pre-lock squash check, so wait for the process, not just the
# lock. If the child was killed with its parent, no owner remains: remove the
# orphaned lock so both run-end attempts are not rejected with rc=75.
# Test hook (same spirit as STOP_STALE_BRIDGES_NAMES): scope the liveness probe
# to the sandbox. Without it the offline test sees any real `env-sync.sh` on the
# machine -- e.g. the live round's interval push -- and reports "still running"
# for a lock that belongs to nobody, which is a false failure (2026-12-09).
ENV_SYNC_PATTERN="${STOP_STALE_BRIDGES_ENV_SYNC_MATCH:-(^|/)env-sync\.sh( |\$)}"
env_sync_alive() { pgrep -f "$ENV_SYNC_PATTERN" >/dev/null 2>&1; }
settle_env_sync() {
  local work lock grace deadline
  work="${ENV_SYNC_DIR:-/tmp/opencode/env-sync-repo}"
  lock="$work.lock"
  grace="${STOP_STALE_BRIDGES_ENV_SYNC_GRACE:-30}"
  deadline=$(( $(date +%s) + grace ))
  if env_sync_alive; then
    echo "[stale-bridge] waiting up to ${grace}s for in-flight env-sync"
    while env_sync_alive; do
      [ "$(date +%s)" -ge "$deadline" ] && break
      sleep 0.2
    done
  fi
  if env_sync_alive; then
    echo "[stale-bridge] env-sync still running after ${grace}s; leaving its lock" >&2
  elif [ -d "$lock" ]; then
    echo "[stale-bridge] removing orphaned env-sync lock $lock"
    rm -rf "$lock"
  fi
}

if [ -n "${STOP_STALE_BRIDGES_NAMES:-}" ]; then
  read -r -a names <<<"$STOP_STALE_BRIDGES_NAMES"
else
  # comm (not the full command line): a shell whose argv happens to contain
  # the word "opencode" must never be matched.
  names=(opencode opencode-pty)
fi

pids=""
for name in "${names[@]}"; do
  found="$(pgrep -x "$name" 2>/dev/null || true)"
  for pid in $found; do
    [ "$pid" = "$$" ] && continue
    case " $pids " in
      *" $pid "*) continue ;;
    esac
    pids="$pids $pid"
  done
done

if [ -z "${pids// /}" ]; then
  echo "[stale-bridge] none"
  settle_env_sync
  exit 0
fi

if [ "$DRY_RUN" = "1" ]; then
  for pid in $pids; do
    cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | cut -c1-160)"
    printf '[stale-bridge] would stop pid=%s cmd=%s\n' "$pid" "${cmd:-?}"
  done
  exit 0
fi

echo "[stale-bridge] stopping leftover process(es):$pids"
# shellcheck disable=SC2086
kill -TERM $pids 2>/dev/null || true

deadline=$(( $(date +%s) + GRACE_SECONDS ))
while :; do
  alive=""
  for pid in $pids; do
    kill -0 "$pid" 2>/dev/null && alive="$alive $pid"
  done
  [ -z "${alive// /}" ] && break
  [ "$(date +%s)" -ge "$deadline" ] && break
  sleep 0.2
done

if [ -n "${alive// /}" ]; then
  echo "[stale-bridge] TERM grace expired; kill -KILL:$alive" >&2
  # shellcheck disable=SC2086
  kill -KILL $alive 2>/dev/null || true
fi
echo "[stale-bridge] done"

settle_env_sync

# The snapshot must proceed even if a zombie cannot be reaped here; the
# process is no longer writing to $HOME after TERM/KILL.
exit 0
