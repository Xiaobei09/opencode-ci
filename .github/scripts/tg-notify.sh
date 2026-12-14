#!/usr/bin/env bash
# R2630: send one Telegram notice with retries and a real API response log.
#
# The old workflow ran curl once, sent stdout to /dev/null, and printed only a
# warning on failure. A transient Telegram 5xx/429/network error therefore lost
# the round-end notice silently, and a successful send left no evidence at all.
#
# Usage: tg-notify.sh <tag>   (message text on stdin)
#   tag  short label used in logs, e.g. round-end, loop-stop, egress
# Env:
#   TG_BOT_TOKEN, TG_PUSH_CHAT  primary Bot credentials; missing means "skipped"
#   TG_NOTIFY_MODE              "send" (default) or "edit". R2861: "edit"
#                               retitles the previous round-end card in place.
#                               Quota 429 cards always send a new card (R2864:
#                               an edit is silent on Telegram, so the operator
#                               stopped seeing later 429s in a window).
#   TG_NOTIFY_EDIT_BOT          Bot id that sent the original card (edit mode)
#   TG_NOTIFY_EDIT_MSG          Telegram message_id to edit (edit mode)
#   TG_NOTIFY_CLASS             retained for logs/back-compat ("quota" marks a
#                               provider-429 card; "egress" marked the old
#                               run-start proxy card, folded into round-end by
#                               R2837). R2732/R2733 route **all** global
#                               notices through the per-Bot switches.
# Exit:
#   0 = sent/edited, or intentionally skipped (no credentials / empty text /
#       all routes disabled by their own switches)
#   1 = all attempted routes failed
#   2 = edit target cannot be edited (deleted, bot disabled/unavailable); the
#       caller should send a fresh card instead of editing
#
# R2728/R2729/R2732: the bridge menu writes one **per-Bot** switch to
#   ${OPENCODE_CONFIG_DIR:-$HOME/.config/opencode}/card-ops.json
# The same file is read here. "📣 全局通知＋卡片自愈" controls this Bot only:
# ON  = this Bot self-heals its pin card and may send global notices
#       (CI round-end/relay incl. the egress tail, loop-stop, quota 429,
#       Telegram rate-limit);
# OFF = no self-heal for this Bot and it is never chosen as a sender.
# Other bots keep their own setting. A missing/corrupt file means ON.
set -uo pipefail

tag="${1:-notice}"
text=$(cat)
notify_class="${TG_NOTIFY_CLASS:-}"
CFG="${OPENCODE_CONFIG_DIR:-${HOME:-/root}/.config/opencode}"
OPS="$CFG/card-ops.json"
REG="$CFG/tg-bots.json"
# R3864: 与桥同源（TG_PEER_INBOUND_PATH）；TG_NOTIFY_PEER_LEDGER 保留为旧兼容名。
LEDGER="${TG_PEER_INBOUND_PATH:-${TG_NOTIFY_PEER_LEDGER:-/tmp/opencode/tg-peer-inbound.json}}"
MAX_ATTEMPTS="${TG_NOTIFY_MAX_ATTEMPTS:-3}"
PREFERRED_ATTEMPTS="${TG_NOTIFY_PREFERRED_ATTEMPTS:-2}"

if [ -z "${TG_BOT_TOKEN:-}" ] || [ -z "${TG_PUSH_CHAT:-}" ]; then
  echo "::warning::TG_BOT_TOKEN/TG_PUSH_CHAT missing; ${tag} notice skipped"
  exit 0
fi
if [ -z "$text" ]; then
  echo "::warning::${tag} notice text is empty; skipped"
  exit 0
fi

# R2729: per-Bot switch. A malformed/missing file means ON (same default as the
# bridge): a bad file must not silently disable the operator's 429 visibility.
# Precedence: bots[<id>].enabled -> legacy global enabled -> ON.
ops_bot_on() {
  local bot="$1" v
  [ -s "$OPS" ] || return 0
  if command -v jq >/dev/null 2>&1; then
    v=$(jq -r --arg b "$bot" '
      if (.bots[$b].enabled? | type) == "boolean" then (.bots[$b].enabled | tostring)
      elif (.enabled? | type) == "boolean" then (.enabled | tostring)
      else "true" end' "$OPS" 2>/dev/null || echo true)
    [ "$v" = "false" ] && return 1
    return 0
  fi
  # jq-less fallback: per-Bot JSON cannot be parsed safely with grep, and a
  # coarse "any enabled:false" test would let one Bot's OFF suppress every
  # route. Treat such a file as ON; only the legacy single-switch shape is
  # read coarsely.
  if grep -qE '"bots"[[:space:]]*:' "$OPS" 2>/dev/null; then
    return 0
  fi
  if grep -qE '"enabled"[[:space:]]*:[[:space:]]*false' "$OPS" 2>/dev/null; then
    return 1
  fi
  return 0
}

env_field() {
  # $1=env file, $2=field. Never logs the value.
  sed -n "s/^[[:space:]]*\(export[[:space:]]*\)\{0,1\}${2}=//p" "$1" 2>/dev/null \
    | head -1 | tr -d '\r' | sed -E "s/^[\"']//; s/[\"']$//"
}

load_candidate() {
  local bot="$1" envf="" token="" chat=""
  TOKEN=""
  CHAT=""
  LABEL="$bot"
  if [ "$bot" = "primary" ]; then
    TOKEN="${TG_BOT_TOKEN:-}"
    CHAT="${TG_PUSH_CHAT:-}"
  else
    if command -v jq >/dev/null 2>&1 && [ -s "$REG" ]; then
      envf=$(jq -r --arg id "$bot" '.bots[]? | select(.id == $id) | .envFile // empty' "$REG" 2>/dev/null | head -1)
    fi
    if [ -z "$envf" ]; then
      # jq-less / registry-less fallback. R2732: the old single guess
      # "tg-bot${bot}.env" produced "tg-botbot6.env" for the current id style
      # ("bot6"), so a runner without jq could not load any non-primary Bot.
      for cand in "$CFG/tg-${bot}.env" "$CFG/tg-bot${bot}.env" \
                  "$CFG/${bot}.env" "${HOME:-/root}/.opencode/tg-${bot}.env"; do
        if [ -f "$cand" ]; then
          envf="$cand"
          break
        fi
      done
    fi
    [ -n "$envf" ] || return 1
    case "$envf" in "~/"*) envf="${HOME:-/root}/${envf#\~/}" ;; esac
    [ -f "$envf" ] || return 1
    token=$(env_field "$envf" TG_BOT_TOKEN)
    chat=$(env_field "$envf" TG_PUSH_CHAT)
    [ -n "$token" ] || return 1
    [ -n "$chat" ] || chat="${TG_PUSH_CHAT:-}"
    [ -n "$chat" ] || return 1
    TOKEN="$token"
    CHAT="$chat"
  fi
  [ -n "$TOKEN" ] && [ -n "$CHAT" ]
}

# R2963/R2964（D3）：send_via 与 edit_via 共用同一套 desc/retry_after 抽取与
# 脱敏。过去 edit_via 仍用紧凑 JSON 判据，带空格或转义引号的错误体会被吞掉，
# `message is not modified` / `message to edit not found` 判不出来而误重试；
# warning 直接打印 desc 也会把回显的 token 写进公开 Actions 日志。
notify_desc() {
  # R2987（D3）：sed 的 `.*` 贪婪会跳到最后一个 `"description"`，嵌套/重复键
  # 时取到内层值，判不出 not-modified/not-found。先把**首个**键换成唯一标记，
  # 再从标记后取值，避免丢弃匹配前缀（去掉前导 `.*` 会把 `{"ok":false,` 留下）。
  #
  # R2996（D3）：「首个」不等于「首个顶层」。当 parameters/errors 等嵌套对象
  # 出现在顶层 description 之前时，旧 sed 会把内层值当错误描述（可复现：
  # {"parameters":{"description":"inner"},"description":"outer"} -> inner），
  # 导致 not-modified/not-found/quota 判定走错分支。改为用 JSON parser 只取
  # 顶层键；解析失败才回退旧 sed，保留非 JSON body 的兼容行为。
  local body="$1" v
  v=$(printf '%s' "$body" | python3 -c '
import json
import sys

# R3020（D3）：json.loads 对重复顶层键取最后一个，而 R2987 判据是「首个
# 顶层 description」。重复键时取 second 会让 warning/not-modified/not-found
# 走错分支。object_pairs_hook 逐对象保留先出现的键，嵌套对象同样取首个。
def first_wins(pairs):
    out = {}
    for k, v in pairs:
        if k not in out:
            out[k] = v
    return out

try:
    data = json.loads(sys.stdin.read(), object_pairs_hook=first_wins)
except Exception:
    sys.exit(0)
if not isinstance(data, dict):
    sys.exit(0)
if "description" not in data:
    sys.exit(0)
value = data.get("description")
# R3031（D3）：顶层键存在但值是 null/对象/空串时，旧实现打印空串，shell
# 就落到 sed 回退抓内层 description（可复现：{"description":null,
# "parameters":{"description":"message to edit not found"}} -> 内层串），
# edit_via 会因此走错不可编辑分支。明确回传哨兵，禁止回退。
if not isinstance(value, str) or not value:
    sys.stdout.write("@NO_TOP_DESC@")
    sys.exit(0)
sys.stdout.write(value.replace("\\n", " ").replace("\\t", " "))
' 2>/dev/null) || v=""
  if [ "$v" = "@NO_TOP_DESC@" ]; then return 0; fi
  if [ -n "$v" ]; then printf '%s' "$v"; return 0; fi
  printf '%s' "$body" \
    | sed -E 's/"description"[[:space:]]*:[[:space:]]*"/@DESC@"/' \
    | sed -nE 's/.*@DESC@"(([^"\\]|\\.)*)".*/\1/p' \
    | head -1 \
    | sed -e 's/\\"/"/g' -e 's/\\\\/\\/g' -e 's/\\n/ /g' -e 's/\\t/ /g'
}
notify_retry_after() {
  local v
  # R2988（D3）：429 可能回 retry_after:3.9；旧判据只取整数 3，向下取整会
  # 提前重试再吃一次 429。抓小数并向上取整（上限仍由调用方钳到 10s）。
  v=$(printf '%s' "$1" \
    | sed -E 's/"retry_after"[[:space:]]*:[[:space:]]*/@RA@/' \
    | sed -nE 's/.*@RA@([0-9]+(\.[0-9]+)?).*/\1/p' | head -1)
  [ -n "$v" ] || return 0
  awk -v v="$v" 'BEGIN { n=int(v); if (v > n) n++; if (n > 10) n=10; print n }'
}
redact_notify_text() {
  local s="$1" tok="$2"
  s="${s//${tok}/***}"
  # R2989（D3）：旧形态只认 8–10 位 bot id 且只防 Telegram token；第三方 token
  # 被错误体回显时仍会进公开 Actions 日志。与 sessions 侧 log-safe.ts 同口径。
  # R2999（D3）：上一版阈值/字符集与 sessions 侧 log-safe.ts 的 redactSecrets()
  # 分叉（sk- 16 vs 12、Bearer 字符集少 ~+/、query key 大小写敏感且少了
  # apikey），第三方 token 回显仍会进公开日志。逐项对齐 TS，不放宽任何一侧。
  printf '%s' "$s" | sed -E \
    -e 's#/bot[0-9]{5,}:[A-Za-z0-9_-]{8,}#/bot<redacted>#g' \
    -e 's/\bbot[0-9]{5,}:[A-Za-z0-9_-]{8,}\b/bot<redacted>/g' \
    -e 's/[0-9]{6,12}:[A-Za-z0-9_-]{30,}/<telegram-token>/g' \
    -e 's/sk-[A-Za-z0-9_-]{12,}/<api-token>/g' \
    -e 's/\b(Bearer)[[:space:]]+[A-Za-z0-9._~+/-]{12,}=*/\1 <bearer-token>/g' \
    -e 's/([?&](api_key|apikey|access_token|token|key)=)[^&[:space:]\"\x27<>]{6,}/\1<token>/gI'
}

# Send with retries through one token. Returns 0 only on Telegram ok=true.
send_via() {
  local token="$1" chat="$2" max="$3" label="$4"
  local url="https://api.telegram.org/bot${token}/sendMessage"
  local attempt=1
  while [ "$attempt" -le "$max" ]; do
    local errf resp curl_rc code body err desc ra msg_id
    errf=$(mktemp)
    resp=$(curl -sS -m 20 -w $'\n%{http_code}' -X POST "$url" \
      --data-urlencode "chat_id=${chat}" \
      --data-urlencode "text=${text}" 2>"$errf")
    curl_rc=$?
    code=$(printf '%s\n' "$resp" | tail -1)
    body=$(printf '%s\n' "$resp" | sed '$d')
    err=$(tr '\n' ' ' < "$errf" 2>/dev/null | cut -c1-200)
    # Redact both the exact token and any bot-token-shaped fragment.
    err=$(redact_notify_text "$err" "$token")
    rm -f "$errf"

    if [ "$curl_rc" -eq 0 ] && [ "$code" = "200" ] \
       && printf '%s' "$body" | grep -qE '"ok"[[:space:]]*:[[:space:]]*true'; then
      # R2840/R2861: the caller persists this id so a successor can retitle the
      # card. R2864 quota cards send a new message every round instead.
      msg_id=$(printf '%s' "$body" | sed -nE 's/.*"message_id"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' | head -1)
      echo "telegram ${tag} sent (attempt=${attempt}/${max}, http=200, chars=${#text}, via=${label}${msg_id:+, message_id=${msg_id}})"
      return 0
    fi

    # D3: 发送错误 desc 必须原文进 warning。Telegram 的 400/429 响应常见
    # `"description": "..."`（冒号后有空格）以及描述里的 `\"`；旧判据只认
    # 紧凑无转义形态，会把失败退化成 curl=0/http=400，运营者无法判断是
    # HTML 非法还是键盘非法。纯 sed 实现，缺 jq 的回退路径同样生效。
    desc=$(redact_notify_text "$(notify_desc "$body")" "$token")
    echo "::warning::telegram ${tag} via ${label} attempt ${attempt}/${max} failed (curl=${curl_rc}, http=${code:-?}): ${desc:-${err:-no response}}"

    # Telegram returns parameters.retry_after on 429. Cap the wait so the job
    # cannot stall for minutes; otherwise back off 2s, 4s.
    ra=$(notify_retry_after "$body")
    if [ "${TG_NOTIFY_NO_SLEEP:-0}" = "1" ]; then
      :
    elif [ -n "$ra" ] && [ "$ra" -gt 0 ] 2>/dev/null; then
      [ "$ra" -gt 10 ] && ra=10
      sleep "$ra"
    elif [ "$attempt" -lt "$max" ]; then
      sleep $((attempt * 2))
    fi
    attempt=$((attempt + 1))
  done
  return 1
}

# R2840: rewrite one existing card. Same retry/backoff shape as send_via, but
# returns 0 on success/unchanged, 2 when the target is gone or cannot be
# edited (caller should send a fresh card), and 1 on transient failure (caller
# must not send a duplicate).
edit_via() {
  local token="$1" chat="$2" msg="$3" max="$4" label="$5"
  local url="https://api.telegram.org/bot${token}/editMessageText"
  local attempt=1
  while [ "$attempt" -le "$max" ]; do
    local errf resp curl_rc code body err desc ra
    errf=$(mktemp)
    resp=$(curl -sS -m 20 -w $'\n%{http_code}' -X POST "$url" \
      --data-urlencode "chat_id=${chat}" \
      --data-urlencode "message_id=${msg}" \
      --data-urlencode "text=${text}" 2>"$errf")
    curl_rc=$?
    code=$(printf '%s\n' "$resp" | tail -1)
    body=$(printf '%s\n' "$resp" | sed '$d')
    err=$(tr '\n' ' ' < "$errf" 2>/dev/null | cut -c1-200)
    err=$(redact_notify_text "$err" "$token")
    rm -f "$errf"

    if [ "$curl_rc" -eq 0 ] && [ "$code" = "200" ] \
       && printf '%s' "$body" | grep -qE '"ok"[[:space:]]*:[[:space:]]*true'; then
      echo "telegram ${tag} edited (attempt=${attempt}/${max}, http=200, chars=${#text}, msg=${msg}, via=${label})"
      return 0
    fi

    desc=$(redact_notify_text "$(notify_desc "$body")" "$token")
    case "$desc" in
      *"message is not modified"*)
        echo "telegram ${tag} unchanged (msg=${msg}, via=${label})"
        return 0
        ;;
      *"message to edit not found"*|*"message can't be edited"*|*"MESSAGE_ID_INVALID"*)
        echo "::warning::telegram ${tag} cannot edit original message ${msg} via ${label}: ${desc:-http=${code:-?}}"
        return 2
        ;;
    esac
    echo "::warning::telegram ${tag} edit via ${label} attempt ${attempt}/${max} failed (curl=${curl_rc}, http=${code:-?}): ${desc:-${err:-no response}}"

    ra=$(notify_retry_after "$body")
    if [ "${TG_NOTIFY_NO_SLEEP:-0}" = "1" ]; then
      :
    elif [ -n "$ra" ] && [ "$ra" -gt 0 ] 2>/dev/null; then
      [ "$ra" -gt 10 ] && ra=10
      sleep "$ra"
    elif [ "$attempt" -lt "$max" ]; then
      sleep $((attempt * 2))
    fi
    attempt=$((attempt + 1))
  done
  return 1
}

# Candidate order (R2732/R2733): every global notice (round-end/relay incl.
# the R2837 egress tail, loop-stop, quota 429, Telegram rate-limit) shares the
# same route list. Each candidate is checked against its own per-Bot switch in
# the send loop, so turning one Bot off does not affect the others.
# Bot ids end up in a file path (`tg-bot<id>.env`) and a jq argument, so reject
# anything outside the registry's id alphabet before using it as a route.
valid_bot() {
  local bot="$1"
  case "$bot" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  [ "${#bot}" -le 32 ]
}

# R2840 edit mode: use exactly the Bot that owns the original message. No
# fallback route -- sending via another Bot would create the duplicate card
# this mode exists to avoid.
if [ "${TG_NOTIFY_MODE:-send}" = "edit" ]; then
  edit_bot="${TG_NOTIFY_EDIT_BOT:-primary}"
  edit_msg="${TG_NOTIFY_EDIT_MSG:-}"
  if ! valid_bot "$edit_bot"; then
    echo "::warning::telegram ${tag} edit skipped: invalid bot id"
    exit 2
  fi
  case "$edit_msg" in
    ''|*[!0-9]*)
      echo "::warning::telegram ${tag} edit skipped: invalid message id"
      exit 2
      ;;
  esac
  if ! ops_bot_on "$edit_bot"; then
    echo "::notice::telegram ${tag} edit route ${edit_bot} disabled by its own card-ops switch; cannot update original card"
    exit 2
  fi
  if ! load_candidate "$edit_bot"; then
    echo "::warning::telegram ${tag} edit route ${edit_bot} unavailable (missing token/chat)"
    exit 2
  fi
  edit_via "$TOKEN" "$CHAT" "$edit_msg" "$MAX_ATTEMPTS" "$edit_bot"
  exit $?
fi

CANDIDATES=()
add_candidate() {
  local bot="$1" c
  valid_bot "$bot" || return 0
  for c in "${CANDIDATES[@]}"; do
    [ "$c" = "$bot" ] && return 0
  done
  CANDIDATES+=("$bot")
}
# R2732: every global notice follows the same per-Bot switch, not only quota.
# Order: most recently used Bot -> configured notifyBot -> primary -> every
# other registered Bot. The registry tail matters when the last-used Bot is
# OFF: an enabled bot5 must still be reachable even if bot6/primary are OFF.
latest=""
if command -v jq >/dev/null 2>&1 && [ -s "$LEDGER" ]; then
  latest=$(jq -r 'to_entries | map(select((.value.in // 0) > 0)) | sort_by(.value.in) | last | .key // empty' "$LEDGER" 2>/dev/null || true)
fi
add_candidate "$latest"
configured="bot6"
if command -v jq >/dev/null 2>&1 && [ -s "$OPS" ]; then
  configured=$(jq -r '.notifyBot // "bot6"' "$OPS" 2>/dev/null | head -1 || true)
fi
# A hand-edited/invalid notifyBot falls back to the documented default rather
# than silently degrading to primary.
valid_bot "$configured" || configured="bot6"
add_candidate "$configured"
add_candidate "primary"
if [ -s "$REG" ]; then
  if command -v jq >/dev/null 2>&1; then
    while IFS= read -r id; do add_candidate "$id"; done \
      < <(jq -r '.bots[]?.id // empty' "$REG" 2>/dev/null || true)
  else
    # jq-less fallback for candidate discovery only; switch parsing is still
    # conservative (per-Bot files are treated as ON when they cannot be read).
    while IFS= read -r id; do add_candidate "$id"; done \
      < <(sed -nE 's/.*"id"[[:space:]]*:[[:space:]]*"([A-Za-z0-9_-]+)".*/\1/p' "$REG" 2>/dev/null || true)
  fi
fi

echo "telegram ${tag} routing (class=${notify_class:-global}): ${CANDIDATES[*]}"
used_tokens=""
attempted=0
disabled=0
for bot in "${CANDIDATES[@]}"; do
  if ! ops_bot_on "$bot"; then
    echo "::notice::telegram ${tag} route ${bot} disabled by its own card-ops switch; skipping"
    disabled=$((disabled + 1))
    continue
  fi
  attempted=$((attempted + 1))
  if ! load_candidate "$bot"; then
    echo "::warning::telegram ${tag} route ${bot} unavailable (missing token/chat); trying next"
    continue
  fi
  # A restored registry may point two ids at the same Bot; do not send twice.
  key="${TOKEN}|${CHAT}"
  case " ${used_tokens} " in
    *" ${key} "*) continue ;;
  esac
  used_tokens="${used_tokens} ${key}"
  if [ "$bot" = "primary" ]; then
    if send_via "$TOKEN" "$CHAT" "$MAX_ATTEMPTS" "$bot"; then
      exit 0
    fi
  else
    if send_via "$TOKEN" "$CHAT" "$PREFERRED_ATTEMPTS" "$bot"; then
      exit 0
    fi
    echo "::warning::telegram ${tag} preferred route ${bot} failed; falling back"
  fi
done

if [ "$attempted" -eq 0 ] && [ "$disabled" -gt 0 ]; then
  echo "telegram ${tag} skipped (class=${notify_class:-global}; all notice routes disabled by their own card-ops switch)"
  exit 0
fi

echo "::warning::could not send ${tag} notice to telegram after all routes"
exit 1
