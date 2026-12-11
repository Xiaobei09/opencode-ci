#!/usr/bin/env bash
# R2631 (operator: "ci日志的格式很混乱"): moved out of iterate.yml.
# GitHub Actions echoes every inline `run:` block into the job log; these six
# blocks alone were most of a round's log. Keeping the logic in a file makes the
# log show only real output. Behavior is unchanged: the step invokes
# `bash -e <file>`, matching the previous default shell.
set +e
# R2665: shared actionable-rollover helper (same gate as the bridge). A request
# that is waiting on a stopped loop / halted session / offline Bot must not
# suppress quota-tail recovery.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/rollover-pending.sh"
# R2626 (operator: "改，给我一个菜单的选择按钮/界面"): capture the
# PREVIOUS run's selected egress before selection overwrites it. A
# pre-boot quota/429 tail is only recoverable in Option C when this
# run picked a genuinely different exit; same exit keeps
# skip=quota-error so we do not immediately burn another 429.
PREV_EXIT="$RUNNER_TEMP/exit-proxy.prev.json"
rm -f "$PREV_EXIT"
if [ -s "$HOME/.config/opencode/exit-proxy.json" ]; then
  cp "$HOME/.config/opencode/exit-proxy.json" "$PREV_EXIT" 2>/dev/null || true
fi
bash "$GITHUB_WORKSPACE/.github/scripts/select-proxy.sh" 2>&1 | tee "$RUNNER_TEMP/select-proxy.log"
rc=${PIPESTATUS[0]}
echo "select-proxy rc=$rc"
if [ "$rc" -ne 0 ]; then
  # Do not leave a stale selection behind: the next run must select
  # afresh, and the failure notification must not claim an egress.
  rm -f "$HOME/.config/opencode/exit-proxy.json" "$HOME/.config/opencode/exit-slots.json" \
        "$RUNNER_TEMP/exit-proxy.env" \
        "$RUNNER_TEMP/egress/upstream" "$RUNNER_TEMP/egress/candidates.tsv"
  rm -rf "$RUNNER_TEMP/egress/slots"
  # R2588/R2617：失败原因必须区分。direct quota 耗尽时探测拿到的是
  # 429；是否试过 relay 由 select-proxy 的 ERROR 行说明（当前默认
  # 不限量，所以通常是“no relay passed the path probe”）。
  sel_err=$(grep -aE '^\[egress-select\] ERROR: ' "$RUNNER_TEMP/select-proxy.log" 2>/dev/null | tail -1 | sed -E 's/^\[egress-select\] ERROR: //' | cut -c1-240)
  if printf '%s' "$sel_err" | grep -q 'direct free-quota exhausted'; then
    reason="${sel_err:-direct free-quota exhausted}"
    echo "::error::egress selection failed: $reason; ending this run so the next run can select a fresh egress"
  elif printf '%s' "$sel_err" | grep -q 'path probe'; then
    reason="${sel_err:-no candidate passed the path probe}"
    echo "::error::egress selection failed: $reason; ending this run so the next run can select a fresh egress"
  else
    reason="no egress candidate answered 200 (select-proxy rc=$rc)"
    echo "::error::egress selection failed: neither direct nor any relay answered 200; ending this run (no unverified egress)"
  fi
  echo "reason=$reason" >> "$GITHUB_OUTPUT"
  exit 1
fi
if [ ! -s "$HOME/.config/opencode/exit-proxy.json" ]; then
  echo "reason=egress selection reported success but exit-proxy state is missing" >> "$GITHUB_OUTPUT"
  echo "::error::egress selection reported success but exit-proxy state is missing; ending this run"
  exit 1
fi
# R2575 (D8): the state file alone is not enough. Run OpenCode consumes
# this env handoff to start the local proxy; without it the round used
# to fall back to a direct connection while selection looked green.
if [ ! -s "$RUNNER_TEMP/exit-proxy.env" ] \
   || ! grep -q '^HTTPS_PROXY=http://127\.0\.0\.1:' "$RUNNER_TEMP/exit-proxy.env"; then
  rm -f "$HOME/.config/opencode/exit-proxy.json" "$HOME/.config/opencode/exit-slots.json" \
        "$RUNNER_TEMP/exit-proxy.env" \
        "$RUNNER_TEMP/egress/upstream" "$RUNNER_TEMP/egress/candidates.tsv"
  rm -rf "$RUNNER_TEMP/egress/slots"
  echo "reason=egress selection reported success but the proxy handoff env is missing/incomplete" >> "$GITHUB_OUTPUT"
  echo "::error::egress selection reported success but $RUNNER_TEMP/exit-proxy.env is missing/incomplete; ending this run (no direct fallback)"
  exit 1
fi
# R3770: optional second exit for per-session provider aliases. This is
# additive and non-fatal: the canonical egress above is the remote-repair
# channel and must stay usable even when no second relay passes the probe.
if [ "${EGRESS_EXTRA_SLOTS:-1}" != "0" ]; then
  # Do not rely on `tee`'s exit status: this script runs under `bash -e`
  # (no pipefail), where a failed selector would otherwise look "selected".
  if bash "$GITHUB_WORKSPACE/.github/scripts/select-extra-egress.sh" \
       > "$RUNNER_TEMP/select-extra-egress.log" 2>&1; then
    cat "$RUNNER_TEMP/select-extra-egress.log"
    echo "extra egress: selected"
  else
    cat "$RUNNER_TEMP/select-extra-egress.log"
    echo "::warning::extra egress unavailable; canonical egress continues (see select-extra-egress.log)"
  fi
else
  echo "extra egress: disabled (EGRESS_EXTRA_SLOTS=0)"
fi

# R2626: compare the previous run's egress with this run's selection.
# "Different" means a different upstream (direct|relay:ip:port|
# http:host:port) OR a different observed egress IP. A missing
# previous file is NOT evidence of a change (fresh snapshot/manual
# first run) → keep the conservative skip=quota-error.
PREV_UP=""; PREV_EG=""
if [ -s "$PREV_EXIT" ]; then
  PREV_UP=$(jq -r '.upstream // empty' "$PREV_EXIT" 2>/dev/null || true)
  PREV_EG=$(jq -r '.egress_ip // empty' "$PREV_EXIT" 2>/dev/null || true)
fi
NEW_UP=$(jq -r '.upstream // empty' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null || true)
NEW_EG=$(jq -r '.egress_ip // empty' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null || true)
# R3153（D9）：`unknown` 是选路在无法探测出口 IP 时写的占位符，不是出口身份
# （select-proxy.sh / egress-rotate.sh 的 path preflight 分支都会写它）。
# 只有两侧都是真实 IP 且不同才证明换过出口；任一侧未知都不能开启额度尾恢复，
# 否则同一出口上的 pre-boot 429 会被立即重试，下一回合再吃一次 429。
egress_ip_known() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    ''|unknown) return 1 ;;
    *) return 0 ;;
  esac
}
EGRESS_CHANGED=0
if [ -n "$PREV_UP" ]; then
  if [ "$PREV_UP" != "$NEW_UP" ]; then
    EGRESS_CHANGED=1
  elif egress_ip_known "$PREV_EG" && egress_ip_known "$NEW_EG" && [ "$PREV_EG" != "$NEW_EG" ]; then
    EGRESS_CHANGED=1
  fi
fi
# R2626 menu preference (TG 循环/代理页 →「额度尾恢复」):
# auto = only after an egress change; off = always skip quota tails.
QR_MODE="auto"
QR_FILE="$HOME/.config/opencode/quota-recover.json"
if [ -f "$QR_FILE" ]; then
  QR_MODE=$(jq -r '.mode // "auto"' "$QR_FILE" 2>/dev/null || echo auto)
fi
[ "$QR_MODE" = "off" ] || QR_MODE="auto"
# R2656/R2665 (operator: "与额度尾恢复不同时触发（排斥），优先429换会话"):
# An **actionable** rollover still wins for the session that will be replaced:
# run-opencode.sh excludes that session from Option C arming. It no longer
# disables quota-tail recovery globally. A request that is merely waiting
# (loop stopped / session halted / Bot offline) cannot run in this run; treating
# it as pending deadlocks both mechanisms, because the bridge keeps the request
# and quota-tail recovery stays off forever.
# ROLLOVER_PENDING is kept for boot-log/TG visibility only.
ROLLOVER_PENDING=0
ROLLOVER_DIR="$HOME/.config/opencode/rollover-requests"
if [ -d "$ROLLOVER_DIR" ]; then
  while IFS= read -r _rf; do
    if rollover_request_actionable "$_rf"; then
      ROLLOVER_PENDING=1
      break
    fi
  done < <(find "$ROLLOVER_DIR" -maxdepth 1 -name 'ses_*.json' -mmin -1440 2>/dev/null)
fi
QR_ENABLED=0
if [ "$EGRESS_CHANGED" = "1" ] && [ "$QR_MODE" = "auto" ]; then
  case "${CI_QUOTA_TAIL_RECOVER:-1}" in
    0|false|no|off|OFF|False|No) QR_ENABLED=0 ;;
    *) QR_ENABLED=1 ;;
  esac
fi
# Consumed by the Run OpenCode step (and then by the Option C plugin).
echo "RESUME_ONCE_QUOTA_RECOVER=$QR_ENABLED" >> "$GITHUB_ENV"
echo "R2626/R2665 quota-tail recover: prev=${PREV_UP:-none}/${PREV_EG:-?} new=${NEW_UP:-?}/${NEW_EG:-?} changed=$EGRESS_CHANGED mode=$QR_MODE enabled=$QR_ENABLED actionable_rollover=$ROLLOVER_PENDING"
# R2837 (operator: "精简 ci 本轮结束，🌐 … 改为 ci 本轮结束（尾部添加）"):
# the selected-egress line is no longer a separate run-start card. Persist it
# and let the round-end / loop-stop card append it as its last line: one global
# notice per round instead of two. It still follows each Bot's switch because
# it now rides the round card through tg-notify.sh.
# R2734 (operator: "进一步精简提示，现在很多废话"): show the result the
# operator acts on — exit kind, egress IP, and (only when proxied) direct IP —
# not the local proxy address or raw key=value fields (the 🌐 出口代理 panel
# keeps full details).
# R2520's "same keys as exitProxySummary()" no longer applies to this card.
KIND=$(jq -r '.kind // "direct"' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null)
UP=$(jq -r '.upstream // "direct"' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null)
EIP=$(jq -r '.egress_ip // "?"' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null)
# R2740 (operator: "继续精简提示，现在很多废话"): when the exit is direct,
# 出口 and 直连 are the same IP, so show it once. Only a proxied exit needs
# the separate direct IP for comparison.
MSG="🌐 ${KIND}"
[ -n "$UP" ] && [ "$UP" != "$KIND" ] && MSG="$MSG (${UP})"
MSG="$MSG · 出口 ${EIP}"
if [ "$KIND" != "direct" ]; then
  MSG="$MSG · 直连 $(jq -r '.direct_ip // "?"' "$HOME/.config/opencode/exit-proxy.json" 2>/dev/null)"
fi
# R2626: visible proof that this run may recover a pre-boot quota
# tail once (only when the egress actually changed).
[ "$QR_ENABLED" = "1" ] && MSG="$MSG · 额度尾恢复"
# R2665: only the session with an actionable rollover is skipped; waiting
# requests no longer disable recovery for every Bot.
[ "$ROLLOVER_PENDING" = "1" ] && MSG="$MSG · 换会话待处理"
if [ -n "${GITHUB_ENV:-}" ]; then
  printf 'CI_EGRESS_TAIL=%s\n' "$MSG" >> "$GITHUB_ENV"
fi
echo "R2837 egress tail -> round-end card: $MSG"
if [ -n "${PRE_OPENCODE_T0:-}" ]; then
  echo "setup timing: pre-opencode $(( $(date +%s) - PRE_OPENCODE_T0 ))s (target <60s: checkout+restore+install+select)"
fi
exit 0
