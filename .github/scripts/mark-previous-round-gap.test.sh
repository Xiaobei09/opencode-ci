#!/usr/bin/env bash
# R3476: offline matrix for mark-previous-round-gap.sh.
#
# The relayed successor appends the round gap (previous OpenCode close ->
# current OpenCode open) to the egress line of the card already marked as
# "上一轮结束". A fake gh + fake tg-notify keep this fast and network-free.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/mark-previous-round-gap.sh"
TD="$(mktemp -d)"
export TD
trap 'rm -rf "$TD"' EXIT
fail=0
total=0
ck() {
  total=$((total + 1))
  if [ "$2" = yes ]; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi
}

mkdir -p "$TD/bin" "$TD/ws"
cat > "$TD/bin/gh" <<'EOS'
#!/usr/bin/env bash
set -u
cmd="$1 $2"
shift 2 || true
case "$cmd" in
  "variable get")
    cat "$TD/card.json" 2>/dev/null || exit 1
    ;;
  "variable set")
    name="$1"; shift
    body=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --body) body="$2"; shift 2 ;;
        --repo) shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s' "$body" > "$TD/$name.out"
    ;;
  *) exit 0 ;;
esac
EOS
chmod +x "$TD/bin/gh"

cat > "$TD/tg-notify.sh" <<'EOS'
#!/usr/bin/env bash
cat > "$TD/notify.txt"
printf '%s\n' "$*" > "$TD/notify.args"
env | grep -E '^TG_NOTIFY_(MODE|EDIT_BOT|EDIT_MSG)=' > "$TD/notify.env"
rc="${FAKE_EDIT_RC:-0}"
if [ "$rc" != 0 ]; then
  echo "fake edit failed rc=$rc" >&2
  exit "$rc"
fi
echo "telegram round-end edited (msg=4242, via=bot6)"
EOS
chmod +x "$TD/tg-notify.sh"

make_card() {
  local closed="$1" relayed="$2" gap="${3:-}" body="$4" b64
  b64=$(printf '%s' "$body" | base64 | tr -d '\n')
  jq -cn --arg bot bot6 --arg msg 4242 --arg run 111 --arg text "$b64" \
    --arg closed "$closed" --arg relayed "$relayed" --arg gap "$gap" \
    '{bot:$bot,msg:$msg,run:$run,text:$text,closed:$closed,relayed_by:$relayed,gap:$gap}' \
    > "$TD/card.json"
}

marked_body=$'🌐 direct · 出口 1.2.3.4 · 额度尾恢复\n🔄 CI 上一轮结束 · opencode 正常结束\nrun 111'

run_gap() {
  PATH="$TD/bin:$PATH" \
  GITHUB_REPOSITORY=owner/repo GITHUB_RUN_ID=222 \
  GITHUB_WORKSPACE="$TD/ws" TG_NOTIFY_BIN="$TD/tg-notify.sh" \
  ROUND_OPEN_T0="$1" \
    bash "$SCRIPT" > "$TD/out" 2>&1
}

# 93s -> 1m33s, appended to the first line only.
make_card 1000 222 "" "$marked_body"
rm -f "$TD/notify.txt"
run_gap 1093
rc=$?
ck "R3476: 正常编辑退出 0" "$([ "$rc" = 0 ] && echo yes)"
ck "R3476: 用时追加到出口行（1m33s）" \
  "$([ "$(head -1 "$TD/notify.txt")" = '🌐 direct · 出口 1.2.3.4 · 额度尾恢复 · 1m33s' ] && echo yes)"
ck "R3476: 标题行不变" \
  "$([ "$(sed -n '2p' "$TD/notify.txt")" = '🔄 CI 上一轮结束 · opencode 正常结束' ] && echo yes)"
ck "R3476: 其余行原样保留" \
  "$(grep -qx 'run 111' "$TD/notify.txt" && echo yes)"
ck "R3476: 只编辑原 Bot/原消息" \
  "$(grep -qx 'TG_NOTIFY_MODE=edit' "$TD/notify.env" \
     && grep -qx 'TG_NOTIFY_EDIT_BOT=bot6' "$TD/notify.env" \
     && grep -qx 'TG_NOTIFY_EDIT_MSG=4242' "$TD/notify.env" && echo yes)"
ck "R3476: 写回文本、gap 与 gap_by" \
  "$(jq -e '.gap == "1m33s" and .gap_by == "222"' "$TD/CI_LAST_ROUND_CARD.out" >/dev/null \
     && [ "$(jq -r '.text' "$TD/CI_LAST_ROUND_CARD.out" | base64 -d | head -1)" \
          = '🌐 direct · 出口 1.2.3.4 · 额度尾恢复 · 1m33s' ] \
     && echo yes)"

# Idempotent: a second pass must not append a second duration.
cp "$TD/CI_LAST_ROUND_CARD.out" "$TD/card.json"
rm -f "$TD/notify.txt"
run_gap 1200
rc=$?
ck "R3476: 已标记 gap 的卡不再重复编辑" "$([ "$rc" = 0 ] && [ ! -f "$TD/notify.txt" ] && echo yes)"
ck "R3476: 跳过时日志说明 already marked" "$(grep -q 'already marked' "$TD/out" && echo yes)"

# Crash-safe idempotence: duration on the headline even if `.gap` was lost.
make_card 1000 222 "" $'🌐 direct · 出口 1.2.3.4 · 1m33s\n🔄 CI 上一轮结束 · opencode 正常结束'
rm -f "$TD/notify.txt"
run_gap 1200
rc=$?
ck "R3476: 首行已有用时不重复追加" "$([ "$rc" = 0 ] && [ ! -f "$TD/notify.txt" ] && echo yes)"

# Only the run that marked the card may append the gap.
make_card 1000 999 "" "$marked_body"
rm -f "$TD/notify.txt"
run_gap 1093
rc=$?
ck "R3476: 非本 run 标记的卡不改写" "$([ "$rc" = 0 ] && [ ! -f "$TD/notify.txt" ] && echo yes)"

# Missing close time (older card) -> silent no-op.
make_card "" 222 "" "$marked_body"
rm -f "$TD/notify.txt"
run_gap 1093
rc=$?
ck "R3476: 旧卡没有关闭时刻时静默跳过" \
  "$([ "$rc" = 0 ] && [ ! -f "$TD/notify.txt" ] && grep -q 'no OpenCode close time' "$TD/out" && echo yes)"

# Persisted `closed: 0` means the finishing run lacked POST_OPENCODE_T0.
make_card 0 222 "" "$marked_body"
rm -f "$TD/notify.txt"
run_gap 1093
rc=$?
ck "R3476: closed=0 不显示几十年的假时长" \
  "$([ "$rc" = 0 ] && [ ! -f "$TD/notify.txt" ] && grep -q 'no OpenCode close time' "$TD/out" && echo yes)"

# Format boundaries.
make_card 1000 222 "" "$marked_body"
rm -f "$TD/notify.txt"
run_gap 1059
ck "R3476: <60s 用秒" "$([ "$(head -1 "$TD/notify.txt")" = '🌐 direct · 出口 1.2.3.4 · 额度尾恢复 · 59s' ] && echo yes)"

make_card 1000 222 "" "$marked_body"
rm -f "$TD/notify.txt"
run_gap 4600
ck "R3476: >=1h 用 XhYYm" "$([ "$(head -1 "$TD/notify.txt")" = '🌐 direct · 出口 1.2.3.4 · 额度尾恢复 · 1h00m' ] && echo yes)"

# Clock skew must not print a negative duration.
make_card 2000 222 "" "$marked_body"
rm -f "$TD/notify.txt"
run_gap 1999
ck "R3476: 时钟倒挂不写负时长" "$([ ! -f "$TD/notify.txt" ] && grep -q 'in the future' "$TD/out" && echo yes)"

# Telegram edit failure is cosmetic and must never fail the round.
make_card 1000 222 "" "$marked_body"
rm -f "$TD/notify.txt"
FAKE_EDIT_RC=1 run_gap 1093
rc=$?
ck "R3476: 编辑失败仍退出 0（不影响本轮）" "$([ "$rc" = 0 ] && echo yes)"

echo "mark-previous-round-gap: $((total - fail))/$total PASS"
[ "$fail" = 0 ]
