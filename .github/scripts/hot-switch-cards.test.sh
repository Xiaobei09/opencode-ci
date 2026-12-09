#!/usr/bin/env bash
# R3477: offline matrix for the hot-switch start/completion cards in
# run-opencode.sh.
#
# Operator: "这个应该是编辑上一个为下一个" -- the quota start card must be
# edited in place into the completion card, not followed by a second global
# notice. The start send returns the owning Bot and message_id; edit rc=2 means
# the card is gone (fall back to a fresh send), while a transient edit failure
# must not create a duplicate.
#
# The hot-switch block is extracted from run-opencode.sh (the script is not
# sourceable end-to-end) and exercised with a fake tg-notify, so this stays
# fast and network-free.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
RUNSH="$HERE/run-opencode.sh"
TD="$(mktemp -d)"
trap 'rm -rf "$TD"' EXIT
fail=0
total=0
ck() {
  total=$((total + 1))
  if [ "$2" = yes ]; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi
}

mkdir -p "$TD/bin" "$TD/home/.config/opencode" "$TD/send" "$TD/edit"
printf '%s\n' '{"kind":"relay","egress_ip":"1.2.3.4","direct_ip":"5.6.7.8"}' \
  > "$TD/home/.config/opencode/exit-proxy.json"

cat > "$TD/bin/tg-notify.sh" <<'EOS'
#!/usr/bin/env bash
set -u
text=$(cat)
printf '%s' "${TG_NOTIFY_CLASS:-}" > "$TD/class.txt"
if [ "${TG_NOTIFY_MODE:-send}" = edit ]; then
  n=$(cat "$TD/edit.n" 2>/dev/null || echo 0); n=$((n + 1)); printf '%s\n' "$n" > "$TD/edit.n"
  printf '%s' "$text" > "$TD/edit/$n.txt"
  printf '%s|%s\n' "${TG_NOTIFY_EDIT_BOT:-}" "${TG_NOTIFY_EDIT_MSG:-}" > "$TD/edit/$n.args"
  rc="${FAKE_EDIT_RC:-0}"
  case "$rc" in
    0) echo "telegram egress edited (attempt=1/3, http=200, chars=${#text}, msg=${TG_NOTIFY_EDIT_MSG}, via=${TG_NOTIFY_EDIT_BOT})" ;;
    2) echo "::warning::telegram egress cannot edit original message ${TG_NOTIFY_EDIT_MSG}: message to edit not found" >&2 ;;
    *) echo "::warning::telegram egress edit failed (curl=0, http=500): transient" >&2 ;;
  esac
  exit "$rc"
fi
n=$(cat "$TD/send.n" 2>/dev/null || echo 0); n=$((n + 1)); printf '%s\n' "$n" > "$TD/send.n"
printf '%s' "$text" > "$TD/send/$n.txt"
rc="${FAKE_SEND_RC:-0}"
if [ "$rc" != 0 ]; then
  echo "::warning::telegram egress via bot6 attempt 1/3 failed (curl=0, http=500): transient" >&2
  exit "$rc"
fi
echo "telegram egress sent (attempt=1/3, http=200, chars=${#text}, via=bot6, message_id=${FAKE_SEND_MSG:-4242})"
EOS
chmod +x "$TD/bin/tg-notify.sh"

# Extract only the marked block; the rest of run-opencode.sh has top-level code.
awk '/^# >>> hot switch cards/{f=1} f{print} f&&/^# <<< hot switch cards/{exit}' \
  "$RUNSH" > "$TD/cards.sh"
ck "R3477: run-opencode 带可提取的热切换卡片块" \
  "$([ -s "$TD/cards.sh" ] && grep -q 'notify_hot_switch_egress' "$TD/cards.sh" && echo yes)"
# R3491: the manual branch (outside the extracted block) must seed the elapsed
# anchor from the bridge's request timestamp before rotation removes the file.
ck "R3491: 手动切换轮换前用 request.at 作起点" \
  "$(grep -q 'hot_switch_request_at "\$EGRESS_DIR/hot-switch.request"' "$RUNSH" && echo yes)"

SCRIPT_DIR="$TD/bin"
GITHUB_WORKSPACE="$TD/ws"
HOME="$TD/home"
export SCRIPT_DIR GITHUB_WORKSPACE HOME TD
say() { printf '%s\n' "$*"; }
# shellcheck disable=SC1090
. "$TD/cards.sh"

clear_cards() {
  rm -rf "$TD/send" "$TD/edit" "$TD/send.n" "$TD/edit.n" "$TD/class.txt"
  mkdir -p "$TD/send" "$TD/edit"
  HS_STARTED_AT=""
  HS_ELAPSED_NOW=""
}
send_count() { find "$TD/send" -name '*.txt' 2>/dev/null | wc -l | tr -d ' '; }
edit_count() { find "$TD/edit" -name '*.txt' 2>/dev/null | wc -l | tr -d ' '; }

# Why labels stay in one place for both the start and completion card.
ck "R3477: 配额原因文案不变" "$([ "$(hot_switch_why quota)" = '配额 429' ] && echo yes)"
ck "R3477: 手动原因文案不变" "$([ "$(hot_switch_why manual)" = '手动换出口' ] && echo yes)"
ck "R3685: 冷却看门狗文案" "$([ "$(hot_switch_why provider-cooldown)" = '冷却看门狗' ] && echo yes)"
ck "R3685: 传输错误文案" "$([ "$(hot_switch_why provider-transport)" = '传输错误' ] && echo yes)"
ck "R3685: 未知原因原样显示" "$([ "$(hot_switch_why future-reason)" = 'future-reason' ] && echo yes)"

# R3491: 耗时格式与上一轮结束卡同口径；未知/时钟倒挂不输出。
ck "R3491: 耗时 0s / 59s / 1m00s / 1h00m" \
  "$([ "$(hot_switch_elapsed_text 1000 1000)" = '0s' ] \
     && [ "$(hot_switch_elapsed_text 1000 1059)" = '59s' ] \
     && [ "$(hot_switch_elapsed_text 1000 1060)" = '1m00s' ] \
     && [ "$(hot_switch_elapsed_text 1000 4600)" = '1h00m' ] && echo yes)"
ck "R3491: 耗时 3599s -> 59m59s" \
  "$([ "$(hot_switch_elapsed_text 1000 4599)" = '59m59s' ] && echo yes)"
ck "R3491: 未知/倒挂起始时间不输出耗时" \
  "$([ -z "$(hot_switch_elapsed_text "" 1000)" ] \
     && [ -z "$(hot_switch_elapsed_text abc 1000)" ] \
     && [ -z "$(hot_switch_elapsed_text 1000 999)" ] && echo yes)"

# R3491: 手动切换的起点取 request.at（桥写入的毫秒），没有 at 时退回文件 mtime；
# 文件不存在则返回空（完成卡省略耗时）。
req="$TD/req.json"
printf '%s' '{"at":1500000}' > "$req"
ck "R3491: 优先用 request.at（毫秒转秒）" \
  "$([ "$(hot_switch_request_at "$req")" = 1500 ] && echo yes)"
printf '%s' '{}' > "$req"; touch -d @1501 "$req"
ck "R3491: request 无 at 时退回文件 mtime" \
  "$([ "$(hot_switch_request_at "$req")" = 1501 ] && echo yes)"
rm -f "$req"
ck "R3491: request 不存在时返回空（完成卡省略耗时）" \
  "$([ -z "$(hot_switch_request_at "$req")" ] && echo yes)"

# Happy path: start send records Bot + message_id, completion edits that card.
clear_cards
notify_hot_switch_start "relay:old:443" quota
ck "R3477: 开始卡仍是一行" \
  "$([ "$(cat "$TD/send/1.txt")" = '🔄 热切换开始 · 配额 429 · relay:old:443' ] && echo yes)"
ck "R3477: 从发送回执记下 Bot 与 message_id" \
  "$([ "$HS_START_BOT" = bot6 ] && [ "$HS_START_MSG" = 4242 ] && echo yes)"
ck "R3491: 开始卡未显式带触发时间时以当前时刻兜底" \
  "$([ -n "$HS_STARTED_AT" ] && echo yes)"
ck "R3477: 开始卡走 egress 路由" "$([ "$(cat "$TD/class.txt")" = egress ] && echo yes)"
# R3491: 完成卡追加「耗时」，格式与上一轮结束卡一致（<60s / XmYYs / XhYYm）。
HS_STARTED_AT=1000
HS_ELAPSED_NOW=1093
notify_hot_switch_egress "relay:old:443" "relay:new:443" quota
ck "R3477: 完成时原地编辑同一张卡（不再发第二张）" \
  "$([ "$(send_count)" = 1 ] && [ "$(edit_count)" = 1 ] && echo yes)"
ck "R3477: 编辑目标就是开始卡的 Bot/message_id" \
  "$([ "$(cat "$TD/edit/1.args")" = 'bot6|4242' ] && echo yes)"
ck "R3491: 编辑正文为完成行（含耗时）+ 出口行" \
  "$([ "$(cat "$TD/edit/1.txt")" = $'🔄 热切换完成 · 配额 429 · relay:old:443 → relay:new:443 · 耗时 1m33s\n🌐 出口 1.2.3.4 · 直连 5.6.7.8' ] && echo yes)"

# Edit target gone (deleted / Bot switched off): send a fresh completion card.
clear_cards
FAKE_EDIT_RC=2 notify_hot_switch_egress "relay:old:443" "relay:new:443" quota
ck "R3477: 原卡不可编辑时回落到新完成卡" \
  "$([ "$(edit_count)" = 1 ] && [ "$(send_count)" = 1 ] \
     && [ "$(cat "$TD/send/1.txt")" = $'🔄 热切换完成 · 配额 429 · relay:old:443 → relay:new:443\n🌐 出口 1.2.3.4 · 直连 5.6.7.8' ] && echo yes)"

# R3491: fallback send still carries the elapsed suffix.
clear_cards
HS_STARTED_AT=1000
HS_ELAPSED_NOW=1005
FAKE_EDIT_RC=2 notify_hot_switch_egress "relay:old:443" "relay:new:443" quota
ck "R3491: 回落新完成卡也带耗时" \
  "$([ "$(cat "$TD/send/1.txt")" = $'🔄 热切换完成 · 配额 429 · relay:old:443 → relay:new:443 · 耗时 5s\n🌐 出口 1.2.3.4 · 直连 5.6.7.8' ] && echo yes)"

# Transient edit failure: retried by tg-notify; never duplicate the notice.
clear_cards
FAKE_EDIT_RC=1 notify_hot_switch_egress "relay:old:443" "relay:new:443" quota
ck "R3477: 临时编辑失败不补发重复完成卡" \
  "$([ "$(edit_count)" = 1 ] && [ "$(send_count)" = 0 ] && echo yes)"

# Failed start send: no usable target, completion falls back to a send.
clear_cards
FAKE_SEND_RC=1 notify_hot_switch_start "relay:old:443" quota
ck "R3477: 开始卡发送失败不留编辑目标" \
  "$([ -z "$HS_START_BOT" ] && [ -z "$HS_START_MSG" ] && [ "$(send_count)" = 1 ] && echo yes)"
notify_hot_switch_egress "relay:old:443" "relay:new:443" quota
ck "R3477: 无编辑目标时仍发完成卡" "$([ "$(send_count)" = 2 ] && [ "$(edit_count)" = 0 ] && echo yes)"

# Manual switches: the bridge sends the start card, so CI has no target. It
# must keep the old single-completion behavior instead of editing blindly.
clear_cards
notify_hot_switch_egress "relay:old:443" "relay:new:443" manual
ck "R3477: 手动切换（无开始卡目标）照旧发完成卡" \
  "$([ "$(send_count)" = 1 ] && [ "$(edit_count)" = 0 ] \
     && grep -q '手动换出口' "$TD/send/1.txt" && echo yes)"

# Missing tg-notify is cosmetic: the switch must still proceed.
clear_cards
SCRIPT_DIR="$TD/empty"
GITHUB_WORKSPACE="$TD/empty"
mkdir -p "$TD/empty"
notify_hot_switch_start "relay:old:443" quota
rc=$?
notify_hot_switch_egress "relay:old:443" "relay:new:443" quota
rc2=$?
ck "R3477: 缺少 tg-notify.sh 时不打断热切换" "$([ "$rc" = 0 ] && [ "$rc2" = 0 ] && echo yes)"
SCRIPT_DIR="$TD/bin"
GITHUB_WORKSPACE="$TD/ws"

echo "hot-switch-cards: $((total - fail))/$total PASS"
[ "$fail" = 0 ]
