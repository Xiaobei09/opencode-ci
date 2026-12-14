#!/usr/bin/env bash
# R3688: offline regression for publish-logs.sh.
#
# The log bundle is the only copy of the round that outlives the runner. The
# failure modes that matter are silent: a missing member (no host log in the
# archive), a credential left in plain text, or a prune that deletes the newest
# bundle instead of the oldest. A fake `gh` records every call; tar/zstd run for
# real against fixture files. No network.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PUB="$HERE/publish-logs.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/publish-logs.XXXXXX")"
trap 'rm -rf "$TD"' EXIT
BIN="$TD/bin"; mkdir -p "$BIN"
CALLS="$TD/gh.calls"; : > "$CALLS"

cat > "$BIN/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$GH_CALLS"
case "$1 $2" in
  "release view")
    if printf '%s\n' "$*" | grep -q -- '--json'; then
      printf '%s\n' "${FAKE_ASSETS:-}" | sed '/^$/d'
      exit 0
    fi
    exit "${FAKE_TAG_EXISTS:-1}" ;;
  "release create"|"release upload"|"release delete-asset") exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$BIN/gh"

run_pub() {  # run_pub <home> <run_tmp> <outdir> [extra env...]
  local h="$1" rt="$2" out="$3"; shift 3
  env HOME="$h" RUNNER_TEMP="$rt" V2PLUGIN_LOG="$rt/v2plugin.log" \
      SESSIONS_REPO="owner/private-sessions" LOGS_TAG=logs LOGS_OUT="$out" \
      GITHUB_RUN_ID=123 GITHUB_RUN_ATTEMPT=7 GITHUB_SHA=deadbeef \
      GH_CALLS="$CALLS" PATH="$BIN:$PATH" "$@" \
      bash "$PUB" >/dev/null 2>&1
}

# R3864: 桥与 run-opencode 已改用 AC_TAP_PATH；这里只设它、不设旧名，
# 证明发布侧真的同源（而不是仍旧读死默认路径）。
run_pub_tap() {  # run_pub <home> <run_tmp> <outdir> [extra env...]
  local h="$1" rt="$2" out="$3"; shift 3
  env -u V2PLUGIN_LOG HOME="$h" RUNNER_TEMP="$rt" AC_TAP_PATH="$rt/tap-plugin.log" \
      SESSIONS_REPO="owner/private-sessions" LOGS_TAG=logs LOGS_OUT="$out" \
      GITHUB_RUN_ID=123 GITHUB_RUN_ATTEMPT=7 GITHUB_SHA=deadbeef \
      GH_CALLS="$CALLS" PATH="$BIN:$PATH" "$@" \
      bash "$PUB" >/dev/null 2>&1
}

# ---------------------------------------------------------------- fixtures
H="$TD/home"; RT="$TD/rt"; OUT="$TD/out"
mkdir -p "$H/.local/share/opencode/log" "$H/.opencode/log-archive" "$RT/egress" "$RT/step-gap"
printf 'sk-SECRET1234567890 and bot123456789:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAA and keep-me\n' \
  > "$H/.local/share/opencode/log/opencode.log"
printf 'bridge generation line\n' > "$RT/v2plugin.log"
printf 'tap-shared plugin log line\n' > "$RT/tap-plugin.log"
printf 'legacy override line\n' > "$RT/legacy-plugin.log"
printf 'old archive\n' | gzip -c > "$H/.opencode/log-archive/v2plugin-old.log.gz"
printf 'connect 2026-12-09T14:49:19Z target=opencode.ai:443\n' > "$RT/egress/proxy.log"
printf 'watch start run_log=...\n' > "$RT/egress/watch.log"
printf 'rotate: switched to relay 1.2.3.4\n' > "$RT/egress/hot-switch.log"
printf 'timestamp=2026-12-09T15:18:44.413Z level=DEBUG host stdout line\n' > "$RT/opencode-run.log"
printf 'file=gap-x verdict=inflight\n' > "$RT/step-gap/summary.log"
printf '14:42:30 session=ses_a seq=1 step-gap\n' > "$RT/step-gap/index.log"
printf 'session=ses_a seq=1 reason=step-gap\n' > "$RT/step-gap/gap-ses_a-1-1.txt"

: > "$CALLS"
FAKE_TAG_EXISTS=1 run_pub "$H" "$RT" "$OUT"
rc=$?
ck "打包上传成功退出 0" "$( [ "$rc" -eq 0 ] && echo 0 || echo 1 )"
ARCHIVE=$(ls "$OUT"/logs-*.tar.zst 2>/dev/null | head -1)
ck "生成 logs-*.tar.zst" "$( [ -n "$ARCHIVE" ] && echo 0 || echo 1 )"
MEMBERS=$(zstd -dc "$ARCHIVE" 2>/dev/null | tar -tf - 2>/dev/null | sort)
for m in host/opencode.log host/opencode-run.log bridge/v2plugin.log \
         bridge/log-archive/v2plugin-old.log.gz egress/proxy.log egress/watch.log \
         egress/hot-switch.log step-gap/summary.log step-gap/index.log \
         step-gap/gap-ses_a-1-1.txt meta.json; do
  ck "归档包含 $m" "$( printf '%s\n' "$MEMBERS" | grep -qxF "./$m" && echo 0 || echo 1 )"
done
EX="$TD/x"; mkdir -p "$EX"
zstd -dc "$ARCHIVE" 2>/dev/null | tar -C "$EX" -xf - 2>/dev/null
ck "bot token 已脱敏" "$( grep -q 'bot123456789:' "$EX/host/opencode.log" 2>/dev/null && echo 1 || echo 0 )"
ck "sk- 凭据已脱敏" "$( grep -q 'sk-SECRET' "$EX/host/opencode.log" 2>/dev/null && echo 1 || echo 0 )"
ck "非凭据正文保留（仍可复盘）" "$( grep -q 'keep-me' "$EX/host/opencode.log" 2>/dev/null && echo 0 || echo 1 )"
ck "meta.json 带 run/attempt" \
  "$( grep -q '"run_id": "123"' "$EX/meta.json" && grep -q '"run_attempt": "7"' "$EX/meta.json" && echo 0 || echo 1 )"
ck "release 不存在时先 create" "$( grep -q '^release create logs' "$CALLS" && echo 0 || echo 1 )"
ck "上传到独立 logs tag" "$( grep -q '^release upload logs .*logs-.*\.tar\.zst' "$CALLS" && echo 0 || echo 1 )"

# ------------------------------------------------- R3864: 插件日志路径同源
: > "$CALLS"
mkdir -p "$TD/out4"
FAKE_TAG_EXISTS=0 run_pub_tap "$H" "$RT" "$TD/out4"
ARCHIVE4=$(ls "$TD/out4"/logs-*.tar.zst 2>/dev/null | head -1)
ck "R3864: 只设 AC_TAP_PATH 也归档 bridge/v2plugin.log" \
  "$( [ -n "$ARCHIVE4" ] && echo 0 || echo 1 )"
TAP_BODY=$(zstd -dc "$ARCHIVE4" 2>/dev/null | tar -xO ./bridge/v2plugin.log 2>/dev/null)
ck "R3864: 归档内容取自 AC_TAP_PATH（不读默认路径）" \
  "$( printf '%s' "$TAP_BODY" | grep -qF 'tap-shared plugin log line' && echo 0 || echo 1 )"

# V2PLUGIN_LOG 仍是显式覆盖名（旧部署/历史脚本靠它改道），必须优先于 AC_TAP_PATH。
: > "$CALLS"
mkdir -p "$TD/out5"
FAKE_TAG_EXISTS=0 run_pub "$H" "$RT" "$TD/out5" \
  AC_TAP_PATH="$RT/tap-plugin.log" V2PLUGIN_LOG="$RT/legacy-plugin.log"
ARCHIVE5=$(ls "$TD/out5"/logs-*.tar.zst 2>/dev/null | head -1)
LEG_BODY=$(zstd -dc "$ARCHIVE5" 2>/dev/null | tar -xO ./bridge/v2plugin.log 2>/dev/null)
ck "R3864: V2PLUGIN_LOG 优先于 AC_TAP_PATH（旧名兼容）" \
  "$( printf '%s' "$LEG_BODY" | grep -qF 'legacy override line' \
     && ! printf '%s' "$LEG_BODY" | grep -qF 'tap-shared plugin log line' && echo 0 || echo 1 )"

# ---------------------------------------------------------------- prune
: > "$CALLS"
OLD=$'logs-20261201T000000Z-r1-a1.tar.zst\nlogs-20261202T000000Z-r2-a1.tar.zst\nlogs-20261203T000000Z-r3-a1.tar.zst\nlogs-20261209T170000Z-r9-a1.tar.zst'
FAKE_ASSETS="$OLD" LOGS_KEEP=2 run_pub "$H" "$RT" "$TD/out2"
ck "轮转保留最新 KEEP 份：删最旧两份" \
  "$( grep -q '^release delete-asset logs logs-20261201T000000Z-r1-a1.tar.zst' "$CALLS" \
     && grep -q '^release delete-asset logs logs-20261202T000000Z-r2-a1.tar.zst' "$CALLS" && echo 0 || echo 1 )"
ck "轮转不删较新的两份" \
  "$( if grep -q 'delete-asset logs logs-20261203T000000Z' "$CALLS" \
        || grep -q 'delete-asset logs logs-20261209T170000Z' "$CALLS"; then
       echo 1; else echo 0; fi )"

# ---------------------------------------------------------------- no logs
: > "$CALLS"
mkdir -p "$TD/empty-home" "$TD/empty-rt"
FAKE_TAG_EXISTS=0 run_pub "$TD/empty-home" "$TD/empty-rt" "$TD/out3"
rc=$?
ck "没有日志时安静退出 0" "$( [ "$rc" -eq 0 ] && echo 0 || echo 1 )"
ck "没有日志时不上传" "$( grep -q '^release upload' "$CALLS" && echo 1 || echo 0 )"

echo
if [ "$fail" -eq 0 ]; then
  echo "publish-logs.test: PASS ($total checks)"
else
  echo "publish-logs.test: FAIL ($total checks)"
  exit 1
fi
