#!/usr/bin/env bash
# R2939：bot 不指定会话（sessionMode=unbound）必须在宿主启动层也生效。
# 桥侧已把路由/循环/resume 全部短路；若启动脚本仍从历史 front 推导 --session 或
# 把它 arm 进 RESUME_ONCE_SIDS，宿主会打开一个 Bot 声称「没有指定」的会话，
# 造成日志与界面口径漂移。这里用静态判据锁住两处闸门（纯离线，不联网）。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/run-opencode.sh"
. "$HERE/fixtures/tg.sh"
. "$HERE/fixtures/session.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

grep -qF '.sessionMode // empty' "$SCRIPT"
ck "启动脚本读取 sessionMode 模式位" $?

grep -qF '[ "$UNBOUND" = "unbound" ]' "$SCRIPT"
ck "unbound 时不从 front 推导 --session" $?

grep -qF 'SID=""' "$SCRIPT"
ck "unbound 时清空 RESUME_SID 来源" $?

grep -qF '[ "$mode" = "unbound" ] && return 0' "$SCRIPT"
ck "resume_front_of 跳过 unbound 状态文件" $?

MODE_LINE=$(grep -nF '[ "$UNBOUND" = "unbound" ]' "$SCRIPT" | head -1 | cut -d: -f1)
SID_LINE=$(grep -nF 'SID=$(jq -r' "$SCRIPT" | head -1 | cut -d: -f1)
[ -n "$MODE_LINE" ] && [ -n "$SID_LINE" ] && [ "$MODE_LINE" -lt "$SID_LINE" ]
ck "模式闸在 front 读取之前（gate=$MODE_LINE read=$SID_LINE）" $?

# R2955（D8）：旧门禁只查 SID="" 与 resume_front_of，抓不到「SID 清空后仍从
# DB 挑最丰富历史会话 / 落到 --continue」。补静态行序 + 离线动态夹具。
grep -qF '[ "$UNBOUND" != "unbound" ]' "$SCRIPT"
ck "unbound 时跳过 DB 恢复探测" $?
UNBOUND_INIT=$(grep -nF 'UNBOUND=""' "$SCRIPT" | head -1 | cut -d: -f1)
SHORT_LINE=$(grep -nF 'if [ "$UNBOUND" = "unbound" ]; then' "$SCRIPT" | tail -1 | cut -d: -f1)
REC_LINE=$(grep -nF 'elif [ "${CI_RECOVERY:-0}" = "1" ]; then' "$SCRIPT" | head -1 | cut -d: -f1)
[ -n "$UNBOUND_INIT" ] && [ -n "$SHORT_LINE" ] && [ -n "$REC_LINE" ] && [ "$SHORT_LINE" -lt "$REC_LINE" ]
ck "unbound 短路早于 CI_RECOVERY / RECOVER 分支" $?

TD=$(mktemp -d)
trap 'rm -rf "$TD"' EXIT
mkdir -p "$TD/home/.config/opencode" "$TD/home/.local/share/opencode"
fx_session_sql "$TD/home/.local/share/opencode/opencode.db" \
  "CREATE TABLE session_message(session_id TEXT, body TEXT); INSERT INTO session_message VALUES('ses_old','x');" >/dev/null 2>&1
START=$(grep -nF 'SID=""' "$SCRIPT" | head -1 | cut -d: -f1)
END=$(grep -nF '# Option C (resume-once-v2 plugin)' "$SCRIPT" | head -1 | cut -d: -f1)

make_harness() {
  local mode="$1" out="$2"
  fx_tg_front "$TD/home/.config/opencode" - ses_old "\"sessionMode\":\"$mode\""
  {
    printf '%s\n' 'set -uo pipefail' 'say() { :; }'
    printf 'HOME=%q\n' "$TD/home"
    sed -n "${START},$((END - 1))p" "$SCRIPT"
    printf '%s\n' 'printf "ARGS=%s\nRESUME_SID=%s\nRECOVER=%s\n" "${ARGS[*]}" "$RESUME_SID" "$RECOVER"'
  } > "$out"
}

make_harness unbound "$TD/unbound.sh"
bash "$TD/unbound.sh" > "$TD/unbound.out" 2>&1
ub_rc=$?
[ "$ub_rc" -eq 0 ] \
  && grep -Fqx 'ARGS=--standalone' "$TD/unbound.out" \
  && grep -Fqx 'RESUME_SID=' "$TD/unbound.out" \
  && grep -Fqx 'RECOVER=' "$TD/unbound.out"
ck "R2955 动态: unbound 不绑历史会话/不 arm resume-once" $?
if [ "$ub_rc" -ne 0 ] || ! grep -Fqx 'ARGS=--standalone' "$TD/unbound.out"; then
  echo "  unbound harness output: $(head -5 "$TD/unbound.out")"
fi

# 对照：bound 模式仍必须按既有口径绑定历史会话，防止短路过宽。
make_harness bound "$TD/bound.sh"
bash "$TD/bound.sh" > "$TD/bound.out" 2>&1
bd_rc=$?
[ "$bd_rc" -eq 0 ] \
  && grep -Fqx 'ARGS=--standalone --session ses_old' "$TD/bound.out" \
  && grep -Fqx 'RESUME_SID=ses_old' "$TD/bound.out"
ck "R2955 动态: bound 模式仍绑定历史会话" $?

if [ "$fail" -eq 0 ]; then
  echo "unbound-startup: PASS ($total checks)"
else
  echo "unbound-startup: FAIL"
fi
exit "$fail"
