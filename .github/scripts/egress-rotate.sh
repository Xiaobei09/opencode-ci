#!/usr/bin/env bash
# R2884 (operator: "增加一个模式让换出口代替ci重启"): hot-switch engine for
# EGRESS_HOT_SWITCH=1. run-opencode.sh is the only caller: after a verified
# quota 429 (or a manual /proxy next) it rotates the local proxy's upstream and
# restarts only the OpenCode process inside the same CI run. The watcher still
# never rotates (R2562); outside this mode the workflow still selects exactly
# once per run. Do not wire this into egress-watch.sh.
#
# Move the local CONNECT proxy to the next candidate that passes the preflight.
# The current candidate is skipped first, so a quota-exhausted relay is not
# retried immediately. Hot switching defaults to the real-OpenCode (zengate)
# probe: a path-only 200 only proves the tunnel is up, not that the candidate
# can serve an inference turn.
#
# Usage: egress-rotate.sh [--reason quota|manual|transport|http|provider-auth-403-edge-ip]
#
# The candidate list is produced by select-proxy.sh:
#   <direct|relay|http>\t<target>\t<source>
# with target "-" for direct.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=egress-lib.sh
. "$SCRIPT_DIR/egress-lib.sh"

# R2511: rotate with the same model the real session uses (see
# egress_probe_model); a big-pickle probe can 200 while deepseek is exhausted.
export EGRESS_PROBE_MODEL="${EGRESS_PROBE_MODEL:-$(egress_probe_model)}"

REASON="${1:-quota}"
[ "$REASON" = "--reason" ] && REASON="${2:-quota}"
case "$REASON" in
  # R3084: the 30m floor only applies when the provider gives no reset hint.
  # A quota failure that carries Retry-After is extended to that window below,
  # matching select-proxy.sh's R2565 rule (observed reset ~12.9-23h); otherwise
  # the next run re-selects the same exhausted exit after 30m and burns a 429.
  quota)     TTL=1800 ;;
  transport) TTL=1800 ;;  # 30m for dead relays
  manual)    TTL=600 ;;   # operator asked to move; only failed candidates cool down
  # R3488: same 6h horizon as egress-watch's provider-auth blacklist; the reason
  # also matches egress_bl_reason_is_exit_scoped via *provider-auth*.
  provider-auth-403-edge-ip) TTL=21600 ;;
  *)         TTL=3600  ;;
esac

egress_bl_init
egress_bl_prune
mkdir -p "$EGRESS_STATE_DIR"
[ -f "$EGRESS_CANDIDATES_FILE" ] || { echo "rotate: no candidate list"; exit 1; }

PREFLIGHT_TMO="${EGRESS_PREFLIGHT_TIMEOUT:-20}"
# R3076（运营者：「检查一下热切换出口有没有200检查（依赖zengate）」）：
# 热切换必须验证候选出口能完成一次真实推理，而不是只验证隧道可达。path 预检
# 对已耗尽额度的出口同样返回 200；2026-11-29 06:19–06:27 连续 5 次热切换都只
# 做了 path 预检，切换后真实回合仍多次 429。这里默认改用 zengate（nonce 校验
# 的真实 200）。
# 初始选出口仍可用 path（第一回合本身就是额度测试），两者不再共用同一个开关。
# 诊断时可显式设 EGRESS_HOT_SWITCH_PREFLIGHT_MODE=path，但生产默认必须是 zengate。
PROBE_ENGINE="${EGRESS_HOT_SWITCH_PREFLIGHT_MODE:-zengate}"
case "$PROBE_ENGINE" in
  path|zengate|curl) ;;
  *)
    echo "rotate: error: unknown EGRESS_HOT_SWITCH_PREFLIGHT_MODE=$PROBE_ENGINE; refusing to switch without a known probe" >&2
    exit 64
    ;;
esac
if [ "$PROBE_ENGINE" = "zengate" ]; then
  # Match the selector's gateway timeout. The probe server's default is 20s,
  # which can cut off a slow but healthy provider answer and turn a usable exit
  # into a false transport failure during a hot switch.
  export EGRESS_PROBE_REQUEST_TIMEOUT_MS="${EGRESS_PROBE_REQUEST_TIMEOUT_MS:-45000}"
  if bash "$SCRIPT_DIR/egress-probe-server.sh" start; then
    trap 'bash "$SCRIPT_DIR/egress-probe-server.sh" stop' EXIT
    echo "rotate: preflight engine=zengate model=$EGRESS_PROBE_MODEL (real OpenCode, nonce-verified 200 per candidate)"
  else
    # Fail closed: switching to an unverified exit is exactly what produced the
    # 2026-11-29 path-200-then-429 storm. Keep the current egress and end the
    # round instead of silently falling back to a probe that cannot see quota.
    echo "rotate: error: zengate probe unavailable; refusing to hot-switch without a real 200 check" >&2
    exit 1
  fi
else
  echo "rotate: preflight engine=$PROBE_ENGINE (diagnostic mode; path spends no provider message)"
fi

CUR_KIND=$(jq -r '.kind // "direct"' "$EGRESS_STATE_FILE" 2>/dev/null || echo direct)
CUR_UP=$(jq -r '.upstream // "direct"' "$EGRESS_STATE_FILE" 2>/dev/null || echo direct)
DIRECT_IP=$(jq -r '.direct_ip // empty' "$EGRESS_STATE_FILE" 2>/dev/null || true)
[ -n "$DIRECT_IP" ] || DIRECT_IP=$(egress_trace_direct)
[ -n "$DIRECT_IP" ] || DIRECT_IP="unknown"

case "$CUR_KIND" in
  direct) CUR_KEY="direct:$DIRECT_IP" ;;
  *)      CUR_KEY="$CUR_UP" ;;
esac

# R2546（运营者：没有登录账号、使用匿名，429 不可能是账号限制）：免费额度按
# **出口 IP** 计。实测 05:15:25 relay 126.217.78.118 → 429，05:15:34 换到
# 114.204.39.195，05:16:25 即 healthy turn（新 IP ⇒ 新额度）。因此同一轮内
# 绝不能反复探测已经 quota 的 IP：用 run-scoped 列表记住它们，每次 rotate 都
# 往后面的新鲜候选推进。新 run 的 RUNNER_TEMP/egress 是新目录，列表自动清空。
# transport 失败仍走原有黑名单/全量候选预算。
# R3091（运营者：「出口候选改为无上限」）：2026-11-29 的热切换在 4 个 quota
# 候选后直接放弃，而 candidates.tsv 里还有大量未尝试的出口。轮换必须和
# select-proxy.sh 一样默认不限候选（0=不限），不能再用 4 个的固定上限。
MAX_TRIES=${EGRESS_SELECT_MAX:-0}

QUOTA_BLOCKED_FILE="$EGRESS_STATE_DIR/quota-blocked.txt"
touch "$QUOTA_BLOCKED_FILE" 2>/dev/null || true
quota_blocked() { grep -Fxq "$1" "$QUOTA_BLOCKED_FILE" 2>/dev/null; }
quota_block_add() { quota_blocked "$1" || printf '%s\n' "$1" >> "$QUOTA_BLOCKED_FILE"; }

# R2551: 出口 IP 会轮换的 relay 对“preflight 200”没有意义（下一次 CONNECT
# 可能换到另一个已 quota 的 IP）。同一轮里记住它们，后续 rotate 不再重试。
# R3557：跳过表与 helper 上收到 egress-lib.sh（可被动态测试）；这里只确保文件存在。
touch "$UNSTABLE_BLOCKED_FILE" 2>/dev/null || true

# Mark the current egress as unusable for a while. For a relay/http candidate
# the key is the entry address; the preflight that just failed was the same one.
CUR_EGRESS=$(jq -r '.egress_ip // empty' "$EGRESS_STATE_FILE" 2>/dev/null || true)
if [ "$REASON" = "quota" ]; then
  quota_block_add "$CUR_KEY"
  # R3154: quota is scoped to the exit, not to the relay entry. Also block the
  # normalized exit key for this run so another relay reaching the same IP (or
  # IPv6 /24) is not probed and billed as if it were fresh.
  _cur_ek=$(egress_bl_egress_key "$CUR_EGRESS" 2>/dev/null || true)
  [ -n "$_cur_ek" ] && quota_block_add "$_cur_ek"
  echo "rotate: quota is anonymous/IP-scoped; skipping $CUR_KEY${_cur_ek:+ and exit $_cur_ek} for the rest of this run (run-scoped, not persistent)"
elif [ "$REASON" = "manual" ]; then
  echo "rotate: manual switch; current $CUR_KEY stays eligible (no blacklist)"
else
  egress_bl_add "$CUR_KEY" "$CUR_EGRESS" "$REASON" "$TTL" || true
  if [ "$EGRESS_BLACKLIST_ENABLED" = "1" ]; then
    echo "rotate: blacklisted $CUR_KEY ($REASON, ${TTL}s)"
  else
    echo "rotate: blacklist disabled; did not persist $CUR_KEY"
  fi
fi

tries=0
quota_fails=0
other_fails=0
skipped_quota=0
while IFS=$'\t' read -r kind target source; do
  [ -n "${kind:-}" ] || continue
  case "$kind" in
    direct) key="direct:$DIRECT_IP"; up="direct"; target="-" ;;
    relay)  key="relay:$target";     up="relay:$target" ;;
    http)   key="http:$target";      up="http:$target" ;;
    *) continue ;;
  esac

  [ "$up" = "$CUR_UP" ] && continue
  # R3152: select-proxy.sh omits direct while the durable whole-direct
  # edge-block marker is active, but candidates.tsv may already contain direct
  # (marker written later in this run by egress-watch, or by an earlier run
  # after selection). A hot switch must not move back onto the blocked ASN:
  # that probe burns a free message and the next real turn gets 403/1034 again.
  if [ "$kind" = "direct" ] && egress_direct_edge_blocked; then
    echo "rotate: skip direct (edge-block marker active: $(jq -r '.reason // "?"' "$EGRESS_DIRECT_BLOCK" 2>/dev/null) until=$(jq -r '.until // 0' "$EGRESS_DIRECT_BLOCK" 2>/dev/null))"
    continue
  fi
  # R2546: never re-probe an IP that already answered quota earlier in this run.
  if [ "$REASON" = "quota" ] && quota_blocked "$key"; then
    echo "rotate: skip quota-limited $key (already tried this run)"
    skipped_quota=$((skipped_quota + 1))
    continue
  fi
  # R2551: 已在同一轮被判定出口轮换的 relay，不再浪费 preflight 预算。
  if unstable_blocked "$key"; then
    echo "rotate: skip unstable-egress $key (already rejected this run)"
    continue
  fi
  if egress_bl_has "$key"; then
    echo "rotate: skip blacklisted $key"
    continue
  fi
  # R3154: direct's exit is known before the probe. Another candidate may have
  # blacklisted that IP (or its IPv6 prefix), and the run-scoped quota list may
  # already contain it. Relays get the same check after their probe.
  if [ "$kind" = "direct" ] && [ "$DIRECT_IP" != "unknown" ]; then
    if egress_bl_has_egress "$DIRECT_IP"; then
      echo "rotate: skip direct (exit $DIRECT_IP is blacklisted)"
      continue
    fi
    if [ "$REASON" = "quota" ]; then
      _ek=$(egress_bl_egress_key "$DIRECT_IP" 2>/dev/null || true)
      if [ -n "$_ek" ] && quota_blocked "$_ek"; then
        echo "rotate: skip direct (exit $_ek quota-limited this run)"
        skipped_quota=$((skipped_quota + 1))
        continue
      fi
    fi
  fi
  tries=$((tries + 1))
  # R3091: MAX_TRIES=0 means unlimited (same convention as select-proxy.sh).
  # Only a positive explicit budget may stop the scan.
  if [ "$MAX_TRIES" -gt 0 ] && [ "$tries" -gt "$MAX_TRIES" ]; then
    echo "rotate: candidate budget exhausted ($MAX_TRIES)"
    break
  fi

  preflight_target="$([ "$kind" = direct ] && echo '' || echo "$target")"
  stable_egress=""
  ra=""
  # R3084: capture the preflight meta for every engine. zengate/curl write the
  # provider's Retry-After there; without reading it a quota-limited candidate
  # is blacklisted for the fixed 30m TTL even when the provider says the reset
  # is many hours away.
  _meta="$EGRESS_STATE_DIR/rotate-preflight.$$"
  rm -f "$_meta"
  if [ "$PROBE_ENGINE" = "path" ]; then
    _expected=""
    [ "$DIRECT_IP" != "unknown" ] && _expected="$DIRECT_IP"
    out=$(EGRESS_PREFLIGHT_META="$_meta" EGRESS_EXPECTED_IP="$_expected" \
      bash "$SCRIPT_DIR/egress-preflight-path.sh" "$kind" "$preflight_target" "$PREFLIGHT_TMO" 2>/dev/null || true)
    stable_egress=$(sed -n 's/^egress=//p' "$_meta" 2>/dev/null | tail -1)
  elif [ "$PROBE_ENGINE" = "zengate" ]; then
    out=$(EGRESS_PREFLIGHT_META="$_meta" \
      bash "$SCRIPT_DIR/egress-preflight-zengate.sh" "$kind" "$preflight_target" "$PREFLIGHT_TMO" 2>/dev/null || true)
  else
    out=$(EGRESS_PREFLIGHT_META="$_meta" \
      bash "$SCRIPT_DIR/egress-preflight.sh" "$kind" "$preflight_target" "$PREFLIGHT_TMO" 2>/dev/null || true)
  fi
  ra=$(sed -n 's/^retry_after=//p' "$_meta" 2>/dev/null | head -1)
  rm -f "$_meta"
  code=${out%%$'\t'*}
  why=${out##*$'\t'}
  [ -n "$code" ] || code=000
  [ -n "$why" ] || why=transport

  if [ "$code" = "200" ] && { [ "$why" = "ok" ] || [ "$why" = "path_ok" ]; }; then
    # R2551: 与 select-proxy 同一判据——relay 出口 IP 若轮换，preflight 的 200
    # 不能代表真实会话将使用的 IP，必须跳过，避免“200 后仍 429”。
    # R2884: the path preflight already sampled 8 parallel traces and returned
    # the stable IP; only the message-spending engines need the extra check.
    if [ "$PROBE_ENGINE" != "path" ] && { [ "$kind" = "relay" ] || [ "$kind" = "http" ]; }; then
      if ! egress_trace_stable "$kind" "$target" 8 > "$EGRESS_STATE_DIR/stable-rotate.$$"; then
        echo "rotate: candidate $kind $target passed preflight but egress rotates (saw ${EGRESS_TRACE_SEEN:-?}); skipping: preflight cannot validate the IP the real session will use"
        other_fails=$((other_fails + 1))
        unstable_block_add "$key"
        egress_bl_add "$key" "" "unstable-egress" "$TTL" || true
        continue
      fi
      stable_egress=$(cat "$EGRESS_STATE_DIR/stable-rotate.$$")
      rm -f "$EGRESS_STATE_DIR/stable-rotate.$$"
    fi
    # R3161（D8）：relay/http 的稳定出口等于 runner 直连 IP 时，热切换并没有换
    # 出口；watcher 的启动复测会判成 silent direct 并停轮。跳过它继续扫下一个。
    if { [ "$kind" = "relay" ] || [ "$kind" = "http" ]; } \
       && egress_exit_equals_direct "$stable_egress" "$DIRECT_IP"; then
      echo "rotate: candidate $kind $target preflight 200 but egress=$stable_egress equals the runner direct IP; skipping: hot switch would not change the exit (watcher would stop as silent direct)"
      other_fails=$((other_fails + 1))
      # R3557：本轮后续轮换不再为同一 relay 重花一次真实预检。
      unstable_block_add "$key"
      continue
    fi
    # R3154: apply the exit-scoped blacklist before committing the switch.
    # Covers a relay whose entry key is clean but whose observed exit (or IPv6
    # prefix) was blacklisted through another candidate.
    if [ -n "$stable_egress" ] && egress_bl_has_egress "$stable_egress"; then
      echo "rotate: candidate $kind $target exits via blacklisted egress=$stable_egress; skipping"
      other_fails=$((other_fails + 1))
      # R3557：出口已被拉黑，但它属于哪个 relay 是刚探测才知道的；记住 relay，
      # 本轮后续轮换直接跳过，不再重探同一出口。
      unstable_block_add "$key"
      continue
    fi
    if [ "$REASON" = "quota" ] && [ -n "$stable_egress" ]; then
      _ek=$(egress_bl_egress_key "$stable_egress" 2>/dev/null || true)
      if [ -n "$_ek" ] && quota_blocked "$_ek"; then
        echo "rotate: candidate $kind $target exits via quota-limited egress=$_ek; skipping (already tried this run)"
        skipped_quota=$((skipped_quota + 1))
        # R3557：出口已被本轮 quota 记录，但 relay 入口本身还没记；记住它，
        # 避免下一轮又为同一出口花一次真实预检。
        unstable_block_add "$key"
        continue
      fi
    fi
    if ! egress_write_upstream "$up"; then
      echo "rotate: failed to write $EGRESS_UPSTREAM_FILE; keeping $CUR_UP"
      exit 1
    fi
    case "$kind" in
      # The path preflight observed the live runner IP; prefer it over a stale
      # or unknown direct_ip from the previous state file.
      direct)
        [ -n "$stable_egress" ] && DIRECT_IP="$stable_egress"
        egress="$DIRECT_IP"
        ;;
      relay|http) egress="$stable_egress" ;;
    esac
    [ -n "$egress" ] || egress="unknown"
    if ! egress_write_state "$kind" "$up" "$egress" "$source" "$DIRECT_IP" "$PROBE_ENGINE"; then
      # The proxy is already on the new upstream; restore the old one so a
      # half-written switch cannot leave the run with a state/upstream mismatch.
      echo "rotate: failed to write $EGRESS_STATE_FILE; restoring $CUR_UP and refusing switch"
      egress_write_upstream "$CUR_UP" || true
      exit 1
    fi
    egress_bl_del "$key"
    echo "rotate: switched to $kind $target egress=$egress (source=$source preflight=$PROBE_ENGINE$( [ -n "$stable_egress" ] && echo ', egress sticky over 8 parallel traces' ))"
    exit 0
  fi

  if [ "$kind" = "direct" ]; then
    failed_egress="$DIRECT_IP"
  elif [ "$why" = "quota" ] || [ "$why" = "body_error" ]; then
    failed_egress=$(egress_candidate_ip "$kind" "$target" 2>/dev/null || true)
  else
    failed_egress=""
  fi
  # R3084: a quota 429 carries the provider's real reset window. Use the
  # longer of the 30m floor and Retry-After, exactly like select-proxy.sh.
  fail_ttl="$TTL"
  if [ "$why" = "quota" ] && [ -n "$ra" ] && [ "$ra" -gt "$fail_ttl" ] 2>/dev/null; then
    fail_ttl="$ra"
  fi
  if [ "$why" = "quota" ]; then
    quota_fails=$((quota_fails + 1))
    quota_block_add "$key"
  else
    other_fails=$((other_fails + 1))
  fi
  egress_bl_add "$key" "$failed_egress" "$why" "$fail_ttl" || true
  if [ "$EGRESS_BLACKLIST_ENABLED" = "1" ]; then
    echo "rotate: candidate $kind $target failed code=$code reason=$why egress=${failed_egress:-?} (blacklist ${fail_ttl}s${ra:+ retry_after=${ra}s})"
  else
    echo "rotate: candidate $kind $target failed code=$code reason=$why egress=${failed_egress:-?} (blacklist disabled)"
  fi
done < "$EGRESS_CANDIDATES_FILE"

# No alternative passed. The egress we were already using is still the best
# choice we have, so keep it. A quota switch must NOT undo the persistent
# blacklist that egress-watch.sh / the gateway preflight already wrote: the
# supervisor is about to fall back to the relay path, and the next run must not
# immediately re-select the exhausted exit. A manual switch changes nothing
# about the current exit's blacklist state. Only transport/http rotation (the
# old diagnostic path) unblacklists the current entry to avoid no route.
if [ "$REASON" = "quota" ]; then
  echo "rotate: no candidate passed the preflight; keeping current egress $CUR_KEY (quota-blocked for the next run; quota_fails=$quota_fails other_fails=$other_fails skipped_quota=$skipped_quota)"
elif [ "$REASON" = "manual" ]; then
  echo "rotate: no candidate passed the preflight; keeping current egress $CUR_KEY (manual switch; blacklist unchanged; other_fails=$other_fails skipped_quota=$skipped_quota)"
else
  egress_bl_del "$CUR_KEY"
  echo "rotate: no candidate passed the preflight; keeping current egress and unblacklisting $CUR_KEY (quota_fails=$quota_fails other_fails=$other_fails skipped_quota=$skipped_quota)"
fi
echo "rotate: quota-blocked this run: $(paste -sd, "$QUOTA_BLOCKED_FILE" 2>/dev/null || echo none)"
echo "rotate: unstable-egress this run: $(paste -sd, "$UNSTABLE_BLOCKED_FILE" 2>/dev/null || echo none)"
if [ "$quota_fails" -gt 0 ] && [ "$other_fails" -eq 0 ]; then
  exit 2
fi
# R2546: every remaining candidate was already quota-limited earlier this run.
# The watcher must still count this as an all-quota rotation (not a transport
# rotation failure) so the 3-strike stop/relay semantics stay correct.
if [ "$quota_fails" -eq 0 ] && [ "$other_fails" -eq 0 ] && [ "$skipped_quota" -gt 0 ]; then
  echo "rotate: all remaining candidates were already quota-limited this run"
  exit 2
fi
exit 1
