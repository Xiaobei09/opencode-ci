#!/usr/bin/env bash
# R3488 (operator: "不合理，热切换也可以解决这个问题"): decide whether the round
# that just ended should be recovered by an in-run egress hot switch or by the
# existing round-end/relay path.
#
# Context: a `provider.auth` 403 with Cloudflare `Edge IP Restricted` is an
# egress-scoped hard block. R3072/R3073 ended the round and waited for the next
# runner (measured 2026-12-07: 14:39:09 error -> 14:47:29 recovery, 8m20s,
# almost all of it runner queue + restore + host boot). The same problem is
# fixable in-run: rotate the local proxy upstream and restart only OpenCode,
# keeping the workspace/session DB (the quota path already does this).
#
# This is the single, testable decision (no writes, no network). Caller:
# run-opencode.sh. Prints exactly one of:
#   manual                        explicit /proxy next request
#   provider-cooldown             bridge 20s cooldown watchdog (R3676/R3683)
#   provider-transport            provider.transport error (R3682)
#   quota                         verified quota/free-limit stop
#   provider-auth-403-edge-ip     provider.auth / HTTP 403 / Cloudflare 1034
#   ""                            no in-run switch: relay a fresh run
#
# Args: <egress-state-dir> <runner-temp-dir>

# R3685（运营者 2026-12-09：「为什么显示为手动换出口」）：桥写 request 时带
# `{"at":...,"reason":"..."}`。旧实现只要看到 request 文件就硬编码 manual，
# 于是冷却看门狗（provider-cooldown）和传输错误（provider-transport）都被
# Telegram 卡写成「手动换出口」。这里读 reason；缺失/非法时保持旧口径 manual。
hot_switch_request_reason() {
  local request="$1" reason
  [ -f "$request" ] || return 0
  reason=$(jq -r '.reason // empty' "$request" 2>/dev/null \
    | tr '[:upper:]' '[:lower:]')
  case "$reason" in
    ''|*[!a-z0-9-]*) printf '%s' "manual" ;;
    *) printf '%s' "${reason:0:40}" ;;
  esac
}

hot_switch_reason_for() {
  local egress_dir="${1:-}" runner_temp="${2:-}"

  # (a) Any bridge-requested switch (manual / cooldown / transport) wins over a
  # stop marker. The request file's reason decides the card label.
  if [ -n "$egress_dir" ] && [ -f "$egress_dir/hot-switch.request" ]; then
    hot_switch_request_reason "$egress_dir/hot-switch.request"
    return 0
  fi

  local stop="$egress_dir/stop"
  if [ -n "$egress_dir" ] && [ -f "$stop" ]; then
    # (b) Existing quota/free-limit behavior.
    if grep -qiE 'quota|free[- ]limit|FreeUsageLimitError|provider\.free-limit' "$stop" 2>/dev/null; then
      printf '%s' "quota"
      return 0
    fi
    # (c) R3488 provider auth / Cloudflare edge IP block. Match the specific
    # shapes the watcher and the TUI corral can write; do not match a bare
    # "403" (Telegram/git 403s must stay on the relay path).
    if grep -qiE 'provider[ .]auth|Provider request failed with HTTP 403|Edge IP Restricted|error code: 1034' "$stop" 2>/dev/null; then
      printf '%s' "provider-auth-403-edge-ip"
      return 0
    fi
    # R3801: the watcher's provider-wall stop is a fallback when writing
    # hot-switch.request failed. Match only the literal `provider.transport`;
    # the generic "three consecutive egress transport failures" stop keeps its
    # existing relay path.
    if grep -qF 'provider.transport' "$stop" 2>/dev/null; then
      printf '%s' "provider-transport"
      return 0
    fi
  fi

  # (d) auto-continue's END-ROUND-CI marker (quota wording only).
  if [ -n "$runner_temp" ] && [ -f "$runner_temp/round-end.json" ] \
     && grep -qiE 'quota|free[- ]limit|FreeUsageLimitError|provider\.free-limit' "$runner_temp/round-end.json" 2>/dev/null; then
    printf '%s' "quota"
    return 0
  fi

  # No in-run switch reason: let the workflow relay a fresh run.
  printf '%s' ""
}

# Ad-hoc: `hot-switch-reason.sh <egress-dir> <runner-temp>`.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  hot_switch_reason_for "${1:-}" "${2:-}"
  printf '\n'
fi
