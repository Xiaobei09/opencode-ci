#!/usr/bin/env bash
# R3476 (operator: "增加用时显示（从上一轮opencode关闭到本轮opencode打开）"):
# append the round-to-round gap to the previous round card's egress line.
#
# The finishing run persists `closed` (POST_OPENCODE_T0) in
# CI_LAST_ROUND_CARD. Its relayed successor marks the card as "上一轮结束" as
# soon as it is alive, then this step runs immediately before the successor's
# OpenCode launch. At that point `ROUND_OPEN_T0` is the boundary the operator
# asked for: previous OpenCode close -> this run's OpenCode open.
#
# Output shape (the card is edited in place, no new Telegram notification):
#
#   🌐 direct · 出口 1.2.3.4 · 1m33s
#   🔄 CI 上一轮结束 · opencode 正常结束
#   ...
#
# This is cosmetic: any failure is a warning and exit 0. It must never stop the
# loop or fail an otherwise healthy round.
set -uo pipefail
# Older callers may pass `bash -e`; a tg-notify 429 must downgrade to a warning
# instead of aborting before the rc handling below.
set +e

repo="${GITHUB_REPOSITORY:-}"
run_id="${GITHUB_RUN_ID:-?}"
TG_NOTIFY_BIN="${TG_NOTIFY_BIN:-${GITHUB_WORKSPACE:-.}/.github/scripts/tg-notify.sh}"
now="${ROUND_OPEN_T0:-${OPENCODE_START_T0:-}}"

warn() { echo "::warning::$*"; }

if [ -z "$repo" ]; then
  warn "GITHUB_REPOSITORY missing; previous round gap not marked"
  exit 0
fi
if ! command -v jq >/dev/null 2>&1; then
  warn "jq missing; previous round gap not marked"
  exit 0
fi
case "$now" in
  ''|*[!0-9]*)
    warn "round open timestamp missing/invalid; previous round gap not marked"
    exit 0
    ;;
esac

card=$(gh variable get CI_LAST_ROUND_CARD --repo "$repo" 2>/dev/null || true)
if [ -z "$card" ]; then
  echo "no previous round card; nothing to mark"
  exit 0
fi

bot=$(printf '%s' "$card" | jq -r '.bot // empty' 2>/dev/null || true)
msg=$(printf '%s' "$card" | jq -r '.msg // empty' 2>/dev/null || true)
closed=$(printf '%s' "$card" | jq -r '.closed // empty' 2>/dev/null || true)
relayed_by=$(printf '%s' "$card" | jq -r '.relayed_by // empty' 2>/dev/null || true)
prior_gap=$(printf '%s' "$card" | jq -r '.gap // empty' 2>/dev/null || true)
b64=$(printf '%s' "$card" | jq -r '.text // empty' 2>/dev/null || true)

case "$bot" in ''|*[!A-Za-z0-9_-]*) echo "previous round card has no usable Bot; gap skipped"; exit 0 ;; esac
case "$msg" in ''|*[!0-9]*) echo "previous round card has no usable message id; gap skipped"; exit 0 ;; esac
[ -n "$b64" ] || { echo "previous round card has no text; gap skipped"; exit 0; }
case "$closed" in
  ''|*[!0-9]*)
    echo "previous round card has no OpenCode close time; gap skipped"
    exit 0
    ;;
esac
# Only touch a card this run actually marked. A manual/duplicate run must not
# rewrite a card that belongs to another successor.
if [ "$relayed_by" != "$run_id" ]; then
  echo "previous round card was not marked by this run; gap skipped"
  exit 0
fi
if [ "$prior_gap" ]; then
  echo "previous round gap already marked ($prior_gap); skipped"
  exit 0
fi

if [ "$closed" -le 0 ]; then
  echo "previous round card has no OpenCode close time; gap skipped"
  exit 0
fi

elapsed=$((now - closed))
if [ "$elapsed" -lt 0 ]; then
  echo "previous round close time is in the future; gap skipped"
  exit 0
fi
# Same human format as the bridge's formatDetailElapsed: <60s, XmYYs, XhYYm.
if [ "$elapsed" -lt 60 ]; then
  gap="${elapsed}s"
elif [ "$elapsed" -lt 3600 ]; then
  gap="$(printf '%dm%02ds' $((elapsed / 60)) $((elapsed % 60)))"
else
  gap="$(printf '%dh%02dm' $((elapsed / 3600)) $(((elapsed % 3600) / 60)))"
fi

body=$(printf '%s' "$b64" | base64 -d 2>/dev/null) || {
  warn "previous round card text is not valid base64; gap skipped"
  exit 0
}
headline=$(printf '%s\n' "$body" | head -1)
case "$headline" in
  🌐\ *) ;;
  *)
    echo "previous round card has no egress headline; gap skipped"
    exit 0
    ;;
esac
# Crash-safe idempotence: if the Telegram edit succeeded but the variable write
# did not, the next invocation sees the duration already on the headline.
case "${headline##* · }" in
  *[!0-9smh]*|'') ;;
  [0-9]*s|[0-9]*m[0-9][0-9]s|[0-9]*h[0-9][0-9]m)
    echo "previous round headline already carries a duration; gap skipped"
    exit 0
    ;;
esac

new=$(printf '%s\n' "$body" | awk -v gap="$gap" 'NR == 1 { print $0 " · " gap; next } { print }')

out=$(printf '%s' "$new" \
  | TG_NOTIFY_MODE=edit TG_NOTIFY_EDIT_BOT="$bot" TG_NOTIFY_EDIT_MSG="$msg" \
    TG_NOTIFY_CLASS="${TG_NOTIFY_CLASS:-}" \
    bash "$TG_NOTIFY_BIN" round-end 2>&1)
rc=$?
printf '%s\n' "$out"

if [ "$rc" = 0 ]; then
  new_b64=$(printf '%s' "$new" | base64 | tr -d '\n')
  updated=$(printf '%s' "$card" | jq -c --arg text "$new_b64" --arg gap "$gap" --arg run "$run_id" \
    '.text = $text | .gap = $gap | .gap_by = $run' 2>/dev/null || true)
  if [ -n "$updated" ]; then
    gh variable set CI_LAST_ROUND_CARD --body "$updated" --repo "$repo" >/dev/null 2>&1 \
      || warn "could not persist the marked previous round gap"
  fi
  exit 0
fi

echo "::warning::could not mark previous round gap (rc=$rc); leaving the card unchanged"
exit 0
