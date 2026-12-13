# shellcheck shell=bash
# TG state fixtures: bot registry, per-bot chat state, loop control and the
# token-invalid list. Tests source this file directly; it is never a runtime
# helper.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

# fx_tg_bots <config_dir> [json|-]
#   no arg -> shared empty registry; "-" -> stdin; else compact JSON.
fx_tg_bots() {
  local dir="${1:?fx_tg_bots: config dir}" json="${2:-}"
  fx_dir "$dir" || return 1
  if [ "$#" -lt 2 ]; then
    fx_write "$dir/tg-bots.json" '{"bots":[]}'
    return
  fi
  fx_write "$dir/tg-bots.json" "$json"
}

# fx_tg_chat <config_dir> <bot|-> [json]
#   bot "-" / "primary" -> tg-chats.json; otherwise tg-chats-<bot>.json.
fx_tg_chat() {
  local dir="${1:?fx_tg_chat: config dir}" bot="${2:?-}" json="${3:--}"
  case "$bot" in
    -|primary) bot="" ;;
    *[!A-Za-z0-9_-]*) fx_die "invalid bot id: $bot"; return 2 ;;
  esac
  fx_dir "$dir" || return 1
  if [ -n "$bot" ]; then
    fx_write "$dir/tg-chats-$bot.json" "$json"
  else
    fx_write "$dir/tg-chats.json" "$json"
  fi
}

# fx_tg_front <config_dir> <bot|-> <sid> [extra-json-fields]
#   Most fixtures only bind a front session; this keeps that shape in the
#   domain library instead of a printf at every call site.
fx_tg_front() {
  local dir="${1:?fx_tg_front: config dir}" bot="${2:?-}" sid="${3:?fx_tg_front: sid}" \
        extra="${4:-}" json
  if [ -n "$extra" ]; then
    json="{\"front\":\"$sid\",$extra}"
  else
    json="{\"front\":\"$sid\"}"
  fi
  fx_tg_chat "$dir" "$bot" "$json"
}

# fx_tg_loop_ctl <config_dir> [json|-]
fx_tg_loop_ctl() {
  local dir="${1:?fx_tg_loop_ctl: config dir}" json="${2:-}"
  [ "$#" -ge 2 ] || json='{}'
  fx_dir "$dir" || return 1
  fx_write "$dir/loop-ctl.json" "$json"
}

# fx_tg_token_invalid <config_dir> [json|-]
fx_tg_token_invalid() {
  local dir="${1:?fx_tg_token_invalid: config dir}" json="${2:-}"
  [ "$#" -ge 2 ] || json='{"bots":[]}'
  fx_dir "$dir" || return 1
  fx_write "$dir/tg-token-invalid.json" "$json"
}

# fx_tg_bot_env <config_dir> <suffix> [token]   # suffix "6" -> tg-bot6.env
fx_tg_bot_env() {
  local dir="${1:?fx_tg_bot_env: config dir}" suffix="${2:?fx_tg_bot_env: suffix}" \
        token="${3:-234567:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB}"
  case "$suffix" in *[!A-Za-z0-9_-]*) fx_die "invalid bot suffix: $suffix"; return 2 ;; esac
  fx_write "$dir/tg-bot$suffix.env" "TG_BOT_TOKEN=$token"
}

# fx_tg_clear_state <config_dir>
# Removes only the per-run TG state files, leaving the bot registry alone.
fx_tg_clear_state() {
  local dir="${1:?fx_tg_clear_state: config dir}"
  rm -f "$dir"/tg-chats*.json "$dir"/loop-ctl.json "$dir"/tg-token-invalid.json
}
