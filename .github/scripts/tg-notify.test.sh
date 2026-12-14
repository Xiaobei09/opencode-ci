#!/usr/bin/env bash
# R2728/R2729/R2732/R2733/R2837: regression for the per-Bot card-ops switch in
# tg-notify.sh; the egress line now rides the round-end card instead of its own.
# Operator: "不是全局，是bot单独设置，设置本bot推不推" and
#           "我说的是ci结束/开始/tg限流这些全局信息的开关".
# Runs with a fake curl/PATH and a temp HOME; never contacts Telegram.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/tg-notify.sh"
wf="$HERE/../workflows/iterate.yml"
TD=$(mktemp -d)
trap 'rm -rf "$TD"' EXIT
mkdir -p "$TD/bin" "$TD/home/.config/opencode" "$TD/home/.opencode"
LOG="$TD/curl.log"
: > "$LOG"

cat > "$TD/bin/curl" <<'FAKE'
#!/usr/bin/env bash
url=""
mid=4242
for a in "$@"; do
  case "$a" in
    https://api.telegram.org/*) url="$a" ;;
    message_id=*) mid=${a#message_id=} ;;
  esac
done
tok=${url#https://api.telegram.org/bot}
tok=${tok%%/*}
method=sendMessage
case "$url" in */editMessageText) method=editMessageText ;; esac
printf '%s\n' "$tok" >> "$FAKE_LOG"
if [ "$method" = "editMessageText" ] && [ -n "${FAKE_EDIT_BODY:-}" ]; then
  printf '%s\n%s\n' "$FAKE_EDIT_BODY" 400
  exit 0
fi
case " ${FAKE_FAIL_TOKENS:-} " in
  *" $tok "*)
    if [ -n "${FAKE_FAIL_BODY:-}" ]; then
      printf '%s\n%s\n' "$FAKE_FAIL_BODY" 500
    else
      printf '%s\n%s\n' '{"ok":false,"description":"fake failure"}' 500
    fi
    ;;
  *)
    if [ "$method" = "editMessageText" ]; then
      if [ "${FAKE_EDIT_NOT_FOUND:-0}" = "1" ]; then
        printf '%s\n%s\n' '{"ok":false,"description":"Bad Request: message to edit not found"}' 400
      else
        printf '{"ok":true,"result":{"message_id":%s}}\n%s\n' "$mid" 200
      fi
    else
      printf '%s\n%s\n' '{"ok":true,"result":{"message_id":4242}}' 200
    fi
    ;;
esac
FAKE
chmod +x "$TD/bin/curl"

export PATH="$TD/bin:$PATH"
export HOME="$TD/home"
unset OPENCODE_CONFIG_DIR
export TG_NOTIFY_NO_SLEEP=1 TG_NOTIFY_MAX_ATTEMPTS=1 TG_NOTIFY_PREFERRED_ATTEMPTS=1
export TG_NOTIFY_PEER_LEDGER="$TD/peer.json"
export TG_BOT_TOKEN="111:primary-token" TG_PUSH_CHAT="8104398008"
export FAKE_LOG="$LOG"
export FAKE_FAIL_TOKENS=""

cat > "$HOME/.opencode/tg.env" <<'EOF'
TG_BOT_TOKEN=111:primary-token
TG_PUSH_CHAT=8104398008
EOF
cat > "$HOME/.config/opencode/tg-bot6.env" <<'EOF'
TG_BOT_TOKEN=666:bot6-token
TG_PUSH_CHAT=8104398008
EOF
cat > "$HOME/.config/opencode/tg-bot5.env" <<'EOF'
TG_BOT_TOKEN=555:bot5-token
TG_PUSH_CHAT=8104398008
EOF
cat > "$HOME/.config/opencode/tg-bots.json" <<EOF
{"bots":[
  {"id":"primary","label":"CI","envFile":"$HOME/.opencode/tg.env"},
  {"id":"bot5","label":"@opencodev2_bot","envFile":"$HOME/.config/opencode/tg-bot5.env"},
  {"id":"bot6","label":"@codecilbot","envFile":"$HOME/.config/opencode/tg-bot6.env"}
]}
EOF
OPS="$HOME/.config/opencode/card-ops.json"
setops() { printf '%s\n' "$1" > "$OPS"; }
setledger() {
  printf '%s\n' "$1" > "$TG_NOTIFY_PEER_LEDGER"
}
# Default: bot6 was used last; all bots default ON.
setledger '{"bot6":{"in":200,"seen":300},"bot5":{"in":100,"seen":100},"primary":{"in":50,"seen":50}}'
setops '{"bots":{"bot6":{"enabled":true}},"notifyBot":"bot6"}'

checks=0
fail=0
ck() {
  local name="$1" cond="$2"
  checks=$((checks + 1))
  if [ "$cond" = "yes" ]; then
    echo "PASS  $name"
  else
    echo "FAIL  $name"
    fail=1
  fi
}

run() {
  : > "$LOG"
  out=$(printf 'quota 429 test\n' | TG_NOTIFY_CLASS="${1:-}" bash "$SCRIPT" round-end 2>&1)
  rc=$?
}

# Per-Bot ON: bot6 was used last -> bot6 token.
run quota
ck "R2729: 429 通知跟最近使用的 Bot（bot6）" "$(printf '%s' "$out" | grep -q 'via=bot6' && echo yes)"
ck "R2729: bot6 成功后不再打扰主 Bot" "$(grep -qx '666:bot6-token' "$LOG" && ! grep -qx '111:primary-token' "$LOG" && echo yes)"

# R3864: 同伴账本与桥同源（桥写 TG_PEER_INBOUND_PATH）；新名必须优先，
# 旧名 TG_NOTIFY_PEER_LEDGER 保留为兼容回退。
setops '{"bots":{"bot6":{"enabled":true},"bot5":{"enabled":true}},"notifyBot":"bot6"}'
setledger '{"bot6":{"in":400,"seen":400},"bot5":{"in":100,"seen":100}}'
printf '%s\n' '{"bot5":{"in":300,"seen":300},"bot6":{"in":100,"seen":100}}' > "$TD/peer-tap.json"
export TG_PEER_INBOUND_PATH="$TD/peer-tap.json"
run quota
ck "R3864: TG_PEER_INBOUND_PATH 优先于旧名（账本与桥同源）" \
  "$(printf '%s' "$out" | grep -q 'via=bot5' && echo yes)"
unset TG_PEER_INBOUND_PATH
run quota
ck "R3864: 未设新名时旧名 TG_NOTIFY_PEER_LEDGER 仍生效" \
  "$(printf '%s' "$out" | grep -q 'via=bot6' && echo yes)"

# Only bot6 OFF: latest bot5 is still allowed, so bot5 must be used.
setops '{"bots":{"bot6":{"enabled":false},"bot5":{"enabled":true}},"notifyBot":"bot6"}'
setledger '{"bot5":{"in":300,"seen":300},"bot6":{"in":200,"seen":200}}'
run quota
ck "R2729: 关掉 bot6 不影响 bot5 自己推" "$(printf '%s' "$out" | grep -q 'via=bot5' && echo yes)"
ck "R2729: bot5 已推时不再发 bot6/主 Bot" "$(grep -qx '555:bot5-token' "$LOG" && ! grep -q '666:bot6-token' "$LOG" && ! grep -q '111:primary-token' "$LOG" && echo yes)"

# Latest bot5 OFF, bot6 ON -> fall back to bot6, not primary.
setops '{"bots":{"bot5":{"enabled":false},"bot6":{"enabled":true}},"notifyBot":"bot6"}'
setledger '{"bot5":{"in":300,"seen":300},"bot6":{"in":200,"seen":200}}'
run quota
ck "R2729: 最近使用的 bot5 关了就换 bot6（不越级到主 Bot）" "$(printf '%s' "$out" | grep -q 'via=bot6' && echo yes)"
ck "R2729: 被关闭的 bot5 不产生请求" "$(! grep -qx '555:bot5-token' "$LOG" && echo yes)"

# All off -> explicit opt-out: skip with success, no Telegram request at all.
setops '{"bots":{"bot5":{"enabled":false},"bot6":{"enabled":false},"primary":{"enabled":false}},"notifyBot":"bot6"}'
run quota
ck "R2729: 所有 Bot 都关时不推 429（尊重本 Bot 设置）" "$(printf '%s' "$out" | grep -q 'all notice routes disabled' && echo yes)"
ck "R2729: 全部关闭时不发任何请求" "$([ ! -s "$LOG" ] && echo yes)"
ck "R2729: 全部关闭是主动跳过，不算失败" "$([ "$rc" = 0 ] && echo yes)"

# R2732: ordinary round-end/relay notices now follow the same per-Bot switch.
setops '{"bots":{"bot6":{"enabled":true},"bot5":{"enabled":false},"primary":{"enabled":false}},"notifyBot":"bot6"}'
setledger '{"bot6":{"in":200,"seen":300},"bot5":{"in":100,"seen":100}}'
run ""
ck "R2732: 普通结束/接力通知也跟随本 Bot 开关（bot6 开）" "$(printf '%s' "$out" | grep -q 'via=bot6' && echo yes)"
ck "R2732: 普通通知不会再无视开关硬发主 Bot" "$(! grep -qx '111:primary-token' "$LOG" && echo yes)"

# Ordinary notice with the last-used Bot OFF -> next enabled Bot.
setops '{"bots":{"bot6":{"enabled":false},"bot5":{"enabled":true},"primary":{"enabled":false}},"notifyBot":"bot6"}'
run ""
ck "R2732: 普通通知遇到本 Bot 关闭就换下一个已开启 Bot" "$(printf '%s' "$out" | grep -q 'via=bot5' && echo yes)"
ck "R2732: 关闭的 bot6 不产生普通通知请求" "$(! grep -qx '666:bot6-token' "$LOG" && echo yes)"

# Ordinary notice all off -> intentional skip, exit 0, no request.
setops '{"bots":{"bot5":{"enabled":false},"bot6":{"enabled":false},"primary":{"enabled":false}},"notifyBot":"bot6"}'
run ""
ck "R2732: 普通通知全部关闭时也不推" "$(printf '%s' "$out" | grep -q 'all notice routes disabled' && echo yes)"
ck "R2732: 普通通知全部关闭时不发请求且不算失败" "$([ ! -s "$LOG" ] && [ "$rc" = 0 ] && echo yes)"

# R2837 (operator: "精简 ci 本轮结束，🌐 … 改为 ci 本轮结束（尾部添加）"): the
# run-start egress card is gone. select-egress persists CI_EGRESS_TAIL and the
# round-end / loop-stop card appends it as its last line, so a round sends one
# global notice instead of two and the line still follows the per-Bot switch.
sel="$HERE/select-egress-step.sh"
wf="$HERE/../workflows/iterate.yml"
ck "R2837: 选代理结果不再单独发卡" \
  "$(! grep -q 'tg-notify.sh" egress' "$sel" && ! grep -q 'sendMessage' "$sel" && echo yes)"
ck "R2837: 选代理结果写入 CI_EGRESS_TAIL" \
  "$(grep -q 'CI_EGRESS_TAIL' "$sel" && echo yes)"
ck "R2837: 结束卡/停止卡尾部追加选代理结果" \
  "$([ "$(grep -c 'CI_EGRESS_TAIL' "$wf")" -ge 2 ] && echo yes)"

# Registry tail: bot6/primary OFF but bot5 ON must still be reachable even
# though bot5 is neither last-used nor notifyBot.
setops '{"bots":{"bot6":{"enabled":false},"primary":{"enabled":false},"bot5":{"enabled":true}},"notifyBot":"bot6"}'
setledger '{"bot6":{"in":300,"seen":300}}'
run quota
ck "R2732: 最近/默认/主 Bot 都关闭时仍能找到注册表里开启的 bot5" "$(printf '%s' "$out" | grep -q 'via=bot5' && echo yes)"
ck "R2732: 注册表兜底不会请求已关闭的 Bot" "$(! grep -q '666:bot6-token' "$LOG" && ! grep -q '111:primary-token' "$LOG" && echo yes)"

# Primary OFF, latest primary, bot6 ON -> bot6 pushes.
setops '{"bots":{"primary":{"enabled":false},"bot6":{"enabled":true}},"notifyBot":"bot6"}'
setledger '{"primary":{"in":400,"seen":400},"bot6":{"in":200,"seen":200}}'
run quota
ck "R2729: 主 Bot 自己关了就由 bot6 推" "$(printf '%s' "$out" | grep -q 'via=bot6' && echo yes)"

# Preferred bot missing token -> next enabled route (primary).
setops '{"bots":{"bot6":{"enabled":true}}}'
setledger '{"bot6":{"in":200,"seen":300},"bot5":{"in":100,"seen":100}}'
mv "$HOME/.config/opencode/tg-bot6.env" "$TD/bot6.bak"
run quota
ck "R2729: 目标 Bot 缺 token 时回退下一个已开启的路由" "$(printf '%s' "$out" | grep -q 'via=primary' && echo yes)"
mv "$TD/bot6.bak" "$HOME/.config/opencode/tg-bot6.env"

# Preferred send fails -> primary fallback (primary default ON).
setops '{"bots":{"bot6":{"enabled":true}}}'
export FAKE_FAIL_TOKENS="666:bot6-token"
run quota
ck "R2729: 目标 Bot 发送失败时回退主 Bot" "$(printf '%s' "$out" | grep -q 'via=primary' && echo yes)"
ck "R2729: 回退失败路径有明确 warning" "$(printf '%s' "$out" | grep -q 'falling back' && echo yes)"

# R2946（D3 缺口）：Telegram 错误体里的空格与转义引号不得把 desc 吞掉。
# 失败时 warning 必须带原文 desc，否则运营者只能看到 http=400 瞎猜原因。
export FAKE_FAIL_TOKENS="666:bot6-token"
export FAKE_FAIL_BODY='{"ok": false, "description": "Bad Request: can \"parse\" entities"}'
run quota
ck "R2946: 带空格/转义引号的 Telegram desc 原文进 warning" \
  "$(printf '%s' "$out" | grep -q 'can "parse" entities' && echo yes)"
ck "R2946: desc 保真不影响按 Bot 回退" "$(printf '%s' "$out" | grep -q 'via=primary' && echo yes)"
# R2963（D3 门禁缺口）：edit_via 必须与 send_via 共用 desc 抽取，带空格/转义
# 引号的 `message is not modified` / `message to edit not found` 不得误判/误重试。
export FAKE_EDIT_BODY='{ "ok": false, "description": "Bad Request: message is not modified" }'
out=$(printf 'x\n' | TG_NOTIFY_MODE=edit TG_NOTIFY_EDIT_BOT=bot6 \
  TG_NOTIFY_EDIT_MSG=4242 bash "$SCRIPT" round-end 2>&1)
rc=$?
ck "R2963: edit 带空格的 not-modified 判为 unchanged(0)" \
  "$([ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'unchanged' && echo yes)"
export FAKE_EDIT_BODY='{"ok": false, "description": "Bad Request: message to edit not found \\"id\\""}'
out=$(printf 'x\n' | TG_NOTIFY_MODE=edit TG_NOTIFY_EDIT_BOT=bot6 \
  TG_NOTIFY_EDIT_MSG=4242 bash "$SCRIPT" round-end 2>&1)
rc=$?
ck "R2963: edit 带转义引号的 not-found 返回 2" "$([ "$rc" = 2 ] && echo yes)"
unset FAKE_EDIT_BODY

# R2964（D3 门禁缺口）：warning 的 desc 必须像 err 一样脱敏，不得把 token 写进日志。
export FAKE_FAIL_TOKENS="666:bot6-token"
export FAKE_FAIL_BODY='{"ok":false,"description":"Bad Request: token 123456789:abcdefghijklmnopqrstuvwxyzABCDEF rejected"}'
run quota
ck "R2964: desc 内 token 形态串被脱敏" \
  "$(printf '%s' "$out" | grep -q '<telegram-token>' && ! printf '%s' "$out" | grep -q '123456789:abcdefgh' && echo yes)"
unset FAKE_FAIL_BODY
export FAKE_FAIL_TOKENS=""

# R2987–R2989（D3）：直接对拍三个共享助手。sed 的 s/// 取最左匹配，旧式前导
# .* 会跳到最后一个键；retry_after 浮点必须向上取整；脱敏正则要覆盖第三方 token。
eval "$(sed -n '/^notify_desc()/,/^}$/p;/^notify_retry_after()/,/^}$/p;/^redact_notify_text()/,/^}$/p' "$SCRIPT")"
ck "R2987: 首个顶层 description 优先于嵌套/重复键" \
  "$([ "$(notify_desc '{"ok":false,"description":"Bad Request: outer","parameters":{"description":"inner secret"}}')" = 'Bad Request: outer' ] && echo yes)"
# R3020（D3）：JSON parser 默认对重复顶层键取最后值，会推翻 R2987「首个顶层
# description」判据，导致 warning/not-modified/not-found 分支走错。
ck "R3020: 重复顶层 description 取首个（与 R2987 同口径）" \
  "$([ "$(notify_desc '{"description":"first","description":"second"}')" = 'first' ] && echo yes)"
# R2996（D3）：嵌套对象出现在顶层 description 之前时，旧 sed 取首个键值对
# 会把内层 secret 当错误描述，通知降级/重试分支随之走错。
ck "R2996: 前置嵌套 description 不覆盖顶层错误描述" \
  "$([ "$(notify_desc '{"parameters":{"description":"inner secret"},"ok":false,"description":"Bad Request: outer"}')" = 'Bad Request: outer' ] && echo yes)"
# R3031（D3）：顶层 description 存在但为 null/对象时，旧实现打印空串后
# shell 落到 sed 回退抓内层串，edit_via 会把含 not-found 的内层文本当错误
# 描述走错分支。必须直接返回空且绝不回退。
ck "R3031: 顶层 description=null 不回退到内层 description" \
  "$([ -z "$(notify_desc '{"description":null,"parameters":{"description":"message to edit not found"}}')" ] && echo yes)"
ck "R3031: 顶层 description 为对象时同样不回退" \
  "$([ -z "$(notify_desc '{"description":{"text":"x"},"parameters":{"description":"message to edit not found"}}')" ] && echo yes)"
ck "R2996: 非 JSON body 仍走 sed 回退（保真不丢描述）" \
  "$([ "$(notify_desc '{"ok":false,"description":"Bad Request: fallback"')" = 'Bad Request: fallback' ] && echo yes)"
ck "R2988: retry_after 浮点向上取整并钳到 10" \
  "$([ "$(notify_retry_after '{"parameters":{"retry_after":3.9}}')" = 4 ] && [ "$(notify_retry_after '{"retry_after":12.1}')" = 10 ] && echo yes)"
ck "R2989: sk-/Bearer/URL token 与短 bot id 均脱敏" \
  "$(out=$(redact_notify_text 'sk-abcdefghijklmnop1234 Bearer abcdefghijklmnop1234 123456:abcdefghijklmnopqrstuvwxyzABCDEF ?key=s3cr3ts3cr3t' dummy); \
     case "$out" in *sk-abcdef*|*Bearer\ abcdef*) echo no;; *123456:abcdef*|*s3cr3ts3cr3t*) echo no;; *) echo yes;; esac)"
# R2999（D3）：与 sessions log-safe.ts 的 redactSecrets() 逐项同口径。旧 shell
# 阈值 sk-16 / Bearer-16、字符集少 ~+/、query key 大小写敏感且少 apikey，
# 第三方短 token 会原样进公开 Actions 日志。
ck "R2999: sk-/Bearer 阈值与字符集和桥同口径" \
  "$(out=$(redact_notify_text 'sk-abcdefghijkl Bearer abc+def/ghi~jkl123' dummy); \
     case "$out" in *sk-abcdefghijkl*|*Bearer\ abc+def*) echo no;; *) echo yes;; esac)"
ck "R2999: query key 大小写不敏感且含 apikey" \
  "$(out=$(redact_notify_text '?apiKey=s3cr3ts3cr3t ?API_KEY=s3cr3ts3cr3t ?apikey=s3cr3ts3cr3t' dummy); \
     case "$out" in *s3cr3ts3cr3t*) echo no;; *) echo yes;; esac)"
ck "R2999: bot 形态短 token 也脱敏（与 TS /bot 规则同口径）" \
  "$(case "$(redact_notify_text '/bot12345:abcdefghijk' dummy)" in */bot12345:abcdefghijk*) echo no;; *) echo yes;; esac)"

# Corrupt switch file behaves like ON (same default as the bridge).
printf '{bad' > "$OPS"
run quota
ck "R2729: 开关文件损坏时按默认开处理" "$(printf '%s' "$out" | grep -q 'via=bot6' && echo yes)"

# Legacy R2728 global file: false is the fallback for bots without an entry.
setops '{"enabled":false,"notifyBot":"bot6"}'
run quota
ck "R2729: 旧全局关文件不再误推主 Bot" "$(printf '%s' "$out" | grep -q 'all notice routes disabled' && echo yes)"
setops '{"enabled":false,"bots":{"bot5":{"enabled":true}},"notifyBot":"bot6"}'
setledger '{"bot5":{"in":300,"seen":300}}'
run quota
ck "R2729: 旧全局关 + 单 Bot 显式开启时按该 Bot 推" "$(printf '%s' "$out" | grep -q 'via=bot5' && echo yes)"

# R2840/R2861: edit mode is still used to retitle the previous round-end card
# (mark-previous-round.sh). R2864 changed the quota path to send a new card
# every round, so this section only tests the script's edit primitive.
setops '{"bots":{"bot6":{"enabled":true}},"notifyBot":"bot6"}'
setledger '{"bot6":{"in":200,"seen":300}}'
run quota
ck "R2840: 发送结果带 message_id，供后继轮次改写" "$(printf '%s' "$out" | grep -q 'message_id=4242' && echo yes)"
: > "$LOG"
out=$(printf 'quota 429 test round 2\n' | TG_NOTIFY_MODE=edit TG_NOTIFY_EDIT_BOT=bot6 \
  TG_NOTIFY_EDIT_MSG=4242 bash "$SCRIPT" round-end 2>&1)
rc=$?
ck "R2840/R2861: edit 模式改写指定消息而不是新发" "$(printf '%s' "$out" | grep -q 'telegram round-end edited .*msg=4242, via=bot6' && echo yes)"
ck "R2840: 编辑只走原 Bot，不再打扰主 Bot" "$(grep -qx '666:bot6-token' "$LOG" && ! grep -q '111:primary-token' "$LOG" && echo yes)"
ck "R2840: 编辑成功退出 0" "$([ "$rc" = 0 ] && echo yes)"

# R2864 (operator: "改为直接发卡"): the CI quota path must send a new card every
# round instead of editing the first card (an edit is silent on Telegram).
ck "R2864: CI workflow 的配额轮不再使用 edit 模式" \
  "$(! grep -q 'TG_NOTIFY_MODE=edit' "$wf" && echo yes)"
: > "$LOG"
out=$(printf 'x\n' | FAKE_EDIT_NOT_FOUND=1 TG_NOTIFY_MODE=edit TG_NOTIFY_EDIT_BOT=bot6 \
  TG_NOTIFY_EDIT_MSG=4242 bash "$SCRIPT" round-end 2>&1)
rc=$?
ck "R2840: 原卡已删除时返回 2，让调用方补发" "$([ "$rc" = 2 ] && echo yes)"
ck "R2840: 原卡不可编辑时不会自行换 Bot 新发" "$(! grep -q '111:primary-token' "$LOG" && echo yes)"
setops '{"bots":{"bot6":{"enabled":false},"primary":{"enabled":true}},"notifyBot":"bot6"}'
: > "$LOG"
out=$(printf 'x\n' | TG_NOTIFY_MODE=edit TG_NOTIFY_EDIT_BOT=bot6 \
  TG_NOTIFY_EDIT_MSG=4242 bash "$SCRIPT" round-end 2>&1)
rc=$?
ck "R2840: 原 Bot 被关闭时返回 2" "$([ "$rc" = 2 ] && echo yes)"
ck "R2840: 原 Bot 被关闭时不产生编辑请求" "$([ ! -s "$LOG" ] && echo yes)"
setops '{"bots":{"bot6":{"enabled":true}},"notifyBot":"bot6"}'

# R2731: ids from the ledger/switch file reach a file path and jq args; reject
# anything outside the registry alphabet instead of trusting the JSON.
setops '{"bots":{"bot6":{"enabled":true}},"notifyBot":"bot6"}'
setledger '{"../../evil":{"in":999,"seen":999},"bot6":{"in":100,"seen":100}}'
run quota
ck "R2731: 账本里的非法 bot id 不作为路由" "$(printf '%s' "$out" | grep -q 'via=bot6' && echo yes)"
ck "R2731: 非法 id 不产生请求" "$(! grep -q 'evil' "$LOG" && echo yes)"

setops '{"bots":{"bot6":{"enabled":true}},"notifyBot":"../evil"}'
setledger '{}'
run quota
ck "R2731: 非法 notifyBot 回退默认 bot6" "$(printf '%s' "$out" | grep -q 'via=bot6' && echo yes)"
ck "R2731: 非法 notifyBot 不越级到主 Bot" "$(! grep -q '111:primary-token' "$LOG" && echo yes)"

# R2732: jq-less fallback. The old "tg-bot${bot}.env" guess turned the current
# id style into "tg-botbot6.env"; a runner without jq could not load any
# non-primary Bot and every notice silently fell back to primary.
NOJQ="$TD/nojq"
mkdir -p "$NOJQ"
for c in cat sed head tail tr cut grep mktemp rm sleep bash; do
  ln -s "$(command -v "$c")" "$NOJQ/$c"
done
cp "$TD/bin/curl" "$NOJQ/curl"
setops '{"bots":{"bot6":{"enabled":true}},"notifyBot":"bot6"}'
setledger '{"bot6":{"in":200,"seen":300}}'
: > "$LOG"
out=$(printf 'normal\n' | PATH="$NOJQ" TG_NOTIFY_NO_SLEEP=1 TG_NOTIFY_MAX_ATTEMPTS=1 \
  TG_NOTIFY_PREFERRED_ATTEMPTS=1 bash "$SCRIPT" round-end 2>&1)
rc=$?
ck "R2732: 无 jq 时仍能按 bot6 的 envFile 兜底加载 token" "$(printf '%s' "$out" | grep -q 'via=bot6' && echo yes)"
ck "R2732: 无 jq 时不会把 bot6 拼成 tg-botbot6.env" "$(printf '%s' "$out" | grep -q 'missing token/chat' && echo no || echo yes)"
ck "R2732: 无 jq 时确实调用了 bot6 token" "$(grep -qx '666:bot6-token' "$LOG" && echo yes)"

# Legacy global off is parsed coarsely without jq and must still skip.
setops '{"enabled":false}'
: > "$LOG"
out=$(printf 'normal\n' | PATH="$NOJQ" TG_NOTIFY_NO_SLEEP=1 TG_NOTIFY_MAX_ATTEMPTS=1 \
  TG_NOTIFY_PREFERRED_ATTEMPTS=1 bash "$SCRIPT" round-end 2>&1)
rc=$?
ck "R2732: 无 jq 时旧全局关仍能主动跳过" "$(printf '%s' "$out" | grep -q 'all notice routes disabled' && [ "$rc" = 0 ] && echo yes)"
ck "R2732: 无 jq 旧全局关不发请求" "$([ ! -s "$LOG" ] && echo yes)"

# R2861 (operator: "ci结束时发ci结束提示，重启后改为 🌐 relay..... /
# 🔄 CI 上一轮结束 ..."): the finishing run persists its card target; the
# relayed successor edits that card in place instead of sending a new notice.
mark="$HERE/mark-previous-round.sh"
ck "R2861: 接力启动步骤调用上一轮卡改写脚本" \
  "$(grep -q 'name: Mark previous round card as relayed' "$wf" \
     && grep -q 'mark-previous-round.sh' "$wf" && echo yes)"
ck "R2861: 只对 relay 启动、非 smoke 的轮次改写" \
  "$(grep -A12 'name: Mark previous round card as relayed' "$wf" \
     | grep -q "github.event.inputs.relay == 'true'" && echo yes)"
ck "R2861: 轮末持久化 CI_LAST_ROUND_CARD（bot/msg/run/text）" \
  "$(grep -q 'CI_LAST_ROUND_CARD' "$wf" \
     && grep -q "arg bot \"\$sent_bot\"" "$wf" \
     && grep -q "arg msg \"\$sent_msg\"" "$wf" && echo yes)"
ck "R2861: 新卡首行 relay、标题上一轮结束" \
  "$(grep -q '🌐 relay · run' "$mark" \
     && grep -q '🔄 CI 上一轮结束' "$mark" && echo yes)"
ck "R2861: 已标记的卡不重复编辑" \
  "$(grep -q 'already marked as relayed' "$mark" && echo yes)"
ck "R2861: 原卡不可编辑时清理变量且不影响本轮" \
  "$(grep -q 'gh variable delete CI_LAST_ROUND_CARD' "$mark" \
     && grep -q 'exit 0' "$mark" && echo yes)"
ck "R2861: 离线用例覆盖改写/幂等/删除/缺卡" \
  "$([ -x "$HERE/mark-previous-round.test.sh" ] \
     && grep -q '已标记的卡不再重复编辑' "$HERE/mark-previous-round.test.sh" \
     && grep -q '原卡不可编辑' "$HERE/mark-previous-round.test.sh" \
     && grep -q '没有上一轮卡' "$HERE/mark-previous-round.test.sh" && echo yes)"
gap="$HERE/mark-previous-round-gap.sh"
ck "R3476: 开引擎前追加上一轮关闭到本轮打开的用时" \
  "$(grep -q 'name: Mark previous round gap' "$wf" \
     && grep -q 'mark-previous-round-gap.sh' "$wf" \
     && grep -q 'ROUND_OPEN_T0=' "$wf" && echo yes)"
ck "R3476: 轮末持久化上一轮 OpenCode 关闭时刻" \
  "$(grep -q 'arg closed' "$wf" \
     && grep -qF 'closed:($closed | tonumber? // 0)' "$wf" && echo yes)"
ck "R3476: 用时格式/幂等/缺字段均有离线用例" \
  "$([ -x "$gap" ] && [ -x "$HERE/mark-previous-round-gap.test.sh" ] \
     && grep -q '1m33s' "$HERE/mark-previous-round-gap.test.sh" \
     && grep -q '已标记 gap 的卡不再重复编辑' "$HERE/mark-previous-round-gap.test.sh" \
     && grep -q '旧卡没有关闭时刻时静默跳过' "$HERE/mark-previous-round-gap.test.sh" && echo yes)"

echo "tg-notify: $([ "$fail" = 0 ] && echo PASS || echo FAIL) ($checks checks)"
exit "$fail"
