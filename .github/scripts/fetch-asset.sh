#!/usr/bin/env bash
# fetch-asset.sh — download release assets with multi-range parallelism (R341).
#
# Usage: fetch-asset.sh <owner/repo> <tag> <name-glob> <outdir>
#
# Downloads every asset of <tag> whose name matches the shell glob <name-glob>
# into <outdir>. Byte content is identical to `gh release download`:
#   * small assets (< FETCH_ASSET_MIN bytes, default 32 MiB) use one streaming GET;
#   * larger assets are fetched as FETCH_ASSET_JOBS parallel byte-range requests
#     through the release asset API and reassembled in order, then size-checked.
# On any failure the asset falls back to plain `gh release download` so callers
# keep the previous single-stream behaviour if parallelism is unavailable.
# Exit status: 0 = every matched asset present, 1 = nothing matched or a fetch failed.
#
# R2773 (operator: "上一轮ci的环境还原耗时特别长"): every curl/gh call used to be
# unbounded. One half-open TCP connection could hold the whole CI restore open
# until a human cancelled the run. Each range request now has a hard timeout,
# the single-stream fallback is bounded too, and the whole invocation stops at
# FETCH_ASSET_DEADLINE (default 420s). The log names the asset and its size
# before the transfer starts so a 607MB env fallback is visible immediately.
set -u

REPO="${1:?usage: fetch-asset.sh <owner/repo> <tag> <name-glob> <outdir>}"
TAG="${2:?tag}"
PATTERN="${3:?name glob}"
OUT="${4:?outdir}"

mkdir -p "$OUT"
JOBS="${FETCH_ASSET_JOBS:-8}"
MIN_PARALLEL="${FETCH_ASSET_MIN:-33554432}"   # 32 MiB
DEADLINE_SECS="${FETCH_ASSET_DEADLINE:-420}"
MAX_TIME="${FETCH_ASSET_MAX_TIME:-60}"
SINGLE_TIMEOUT="${FETCH_ASSET_SINGLE_TIMEOUT:-240}"
case "$JOBS" in (*[!0-9]*|'') JOBS=8 ;; esac
[ "$JOBS" -ge 1 ] || JOBS=1
case "$MIN_PARALLEL" in (*[!0-9]*|'') MIN_PARALLEL=33554432 ;; esac
case "$DEADLINE_SECS" in (*[!0-9]*|'') DEADLINE_SECS=420 ;; esac
case "$MAX_TIME" in (*[!0-9]*|'') MAX_TIME=60 ;; esac
case "$SINGLE_TIMEOUT" in (*[!0-9]*|'') SINGLE_TIMEOUT=240 ;; esac

T0=$(date +%s)
remaining() {
  local left=$(( DEADLINE_SECS - ( $(date +%s) - T0 ) ))
  [ "$left" -gt 0 ] && printf '%s\n' "$left" || printf '0\n'
}

TOKEN="${GH_TOKEN:-}"
[ -n "$TOKEN" ] || TOKEN="$(gh auth token 2>/dev/null || true)"
AUTH_H="Authorization: Bearer $TOKEN"

meta="$(timeout --kill-after=10 30 gh api "repos/$REPO/releases/tags/$TAG" --jq '.assets[] | [.name, .id, .size] | @tsv' 2>/dev/null)" || exit 1
[ -n "$meta" ] || exit 1
# Tar must consume the pages in manifest order.  Sorting the listing by name
# (g<gen>.<section>.<NNN>.*) makes page 000 arrive first, so a streaming
# extractor can start while the later pages are still downloading instead of
# waiting for whichever order the release API happened to return.
meta="$(LC_ALL=C sort -t $'\t' -k1,1 <<< "$meta")"

fetch_parallel() {  # name id size -> 0 ok / 1 failed
  local name="$1" id="$2" size="$3" chunk parts nchunks t0 left mt
  parts="$OUT/.parts.$$.$name"
  rm -rf "$parts"; mkdir -p "$parts"
  chunk=$(( (size + JOBS - 1) / JOBS )); [ "$chunk" -ge 1 ] || chunk=1
  nchunks=$(( (size + chunk - 1) / chunk ))
  left=$(remaining)
  [ "$left" -gt 0 ] || { echo "::error::[fetch-asset] deadline ${DEADLINE_SECS}s reached before $name" >&2; return 1; }
  mt="$MAX_TIME"; [ "$mt" -gt "$left" ] && mt="$left"
  [ "$mt" -ge 10 ] || mt=10
  t0=$(date +%s)
  echo "[fetch-asset] $name: start ($size bytes, $nchunks range(s), ${mt}s cap each, deadline ${DEADLINE_SECS}s)" >&2
  # R2793（运营者：「还原环境时间特别长」）：多 range 下载原来是完全静默的。
  # run 44225119086 在 `[targets] still running 75s` 时被取消，日志无法区分
  # “慢速下载”与“卡死”。每 10s 打一次已落盘字节水位，每个 range 完成也打一行；
  # restore-workspace 的心跳会附带最后一行，因此进度能直接出现在 job log 里。
  local prog_pid=""
  # R3220: the monitor used to `sleep 10` in one chunk.  Killing it while it
  # slept left the `sleep` orphan holding the caller's stdout/stderr pipes, so
  # snapshot's `run()` (and every shell pipe, e.g. `| tail`) waited ~9s for EOF
  # after a download that itself took 1-2s.  With four fetch-asset calls per
  # restore that was ~36s of pure restore latency.  Sleep in short ticks and
  # only print every 10s, which bounds the orphan to <=0.2s and keeps the same
  # progress cadence in the job log.
  (
    tick=0
    while :; do
      # Redirect the short sleep itself: even if this shell is killed between
      # fork and exec, the orphan holds /dev/null, never the caller's pipes.
      sleep 0.2 </dev/null >/dev/null 2>&1
      tick=$((tick + 1))
      [ "$tick" -ge 50 ] || continue
      tick=0
      got=$(du -sb "$parts" 2>/dev/null | cut -f1)
      [ -n "$got" ] || got=0
      echo "[fetch-asset] $name: progress $((got / 1048576))/$((size / 1048576)) MiB"
    done
  ) 2>/dev/null &
  prog_pid=$!
  # R3220: kill the monitor's current `sleep` before the monitor itself.  A
  # child that outlives the subshell is reparented and keeps the inherited
  # pipes open, which is what made the caller wait for EOF even after the
  # download had finished.
  stop_progress() {
    [ -n "${prog_pid:-}" ] || return 0
    pkill -TERM -P "$prog_pid" 2>/dev/null || true
    kill "$prog_pid" 2>/dev/null || true
    wait "$prog_pid" 2>/dev/null || true
    prog_pid=""
  }
  if seq 0 $(( nchunks - 1 )) \
       | SIZE="$size" CHUNK="$chunk" REPO="$REPO" ID="$id" PARTS="$parts" AUTH_H="$AUTH_H" MAX_TIME="$mt" NAME="$name" NCHUNKS="$nchunks" \
         xargs -P "$JOBS" -I CX bash -c '
             i=CX; s=$(( i * CHUNK )); [ "$s" -lt "$SIZE" ] || exit 0
             e=$(( s + CHUNK - 1 )); [ "$e" -lt "$SIZE" ] || e=$(( SIZE - 1 ))
             timeout --signal=TERM --kill-after=5 "$MAX_TIME" \
               curl -sfL --retry 1 --connect-timeout 10 \
               --speed-limit 10240 --speed-time 20 \
               -H "$AUTH_H" -H "Accept: application/octet-stream" \
               -r "$s-$e" "https://api.github.com/repos/$REPO/releases/assets/$ID" \
               -o "$PARTS/part-$(printf %04d "$i")"
             rc=$?
             [ "$rc" = 0 ] && echo "[fetch-asset] $NAME: range $((i + 1))/$NCHUNKS done"
             exit "$rc"
           '; then
    stop_progress
    # R3225: publish the completed page with rename(2).  Streaming restore
    # waits for this exact name before feeding it to tar; a half-written
    # output must never be visible under the final name.
    tmp="$OUT/.$name.tmp.$$"
    if cat "$parts"/part-* > "$tmp" 2>/dev/null \
       && [ "$(stat -c%s "$tmp" 2>/dev/null || echo 0)" = "$size" ] \
       && mv -f "$tmp" "$OUT/$name"; then
      echo "[fetch-asset] $name: $size bytes via $nchunks parallel range(s) in $(( $(date +%s) - t0 ))s" >&2
      rm -rf "$parts"
      return 0
    fi
    rm -f "$tmp"
  fi
  stop_progress
  rm -rf "$parts" "$OUT/$name" 2>/dev/null
  echo "::warning::[fetch-asset] parallel fetch failed/timed out for $name (falling back to single stream)" >&2
  return 1
}

fail=0
matched=0
while IFS=$'\t' read -r name id size; do
  [ -n "$name" ] || continue
  # shellcheck disable=SC2254  # $PATTERN is intentionally an unquoted glob here
  case "$name" in $PATTERN) ;; *) continue ;; esac
  matched=1
  got=0
  if [ -n "$id" ] && [ -n "$size" ] && [ -z "${size//[0-9]/}" ] && [ "$size" -ge "$MIN_PARALLEL" ]; then
    fetch_parallel "$name" "$id" "$size" && got=1
  fi
  if [ "$got" != 1 ]; then
    left=$(remaining)
    if [ "$left" -le 0 ]; then
      echo "::error::[fetch-asset] deadline ${DEADLINE_SECS}s reached before single-stream $name" >&2
      fail=1
      continue
    fi
    st="$SINGLE_TIMEOUT"; [ "$st" -gt "$left" ] && st="$left"
    echo "[fetch-asset] $name: single-stream fallback (${st}s cap)" >&2
    # Keep the same atomic publish as the parallel path so a streaming reader
    # never observes a partial fallback download under the final name.
    single="$OUT/.single.$$"
    mkdir -p "$single"
    if timeout --signal=TERM --kill-after=15 "$st" \
         gh release download "$TAG" --repo "$REPO" --pattern "$name" --dir "$single" --clobber >/dev/null 2>&1 \
       && [ -f "$single/$name" ] \
       && mv -f "$single/$name" "$OUT/$name"; then
      rm -rf "$single"
      echo "[fetch-asset] $name: single-stream download ok ($size bytes) in $(( $(date +%s) - T0 ))s total" >&2
    else
      rm -rf "$single"
      echo "::warning::[fetch-asset] $name: single-stream download failed/timed out (${st}s cap)" >&2
      fail=1
    fi
  fi
done <<< "$meta"

[ "$matched" = 1 ] || exit 1
if [ "$fail" = 0 ]; then
  echo "[fetch-asset] $TAG: all matched assets ready in $(( $(date +%s) - T0 ))s" >&2
fi
exit "$fail"
