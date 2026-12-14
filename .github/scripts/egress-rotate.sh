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
  # R3558：zengate 探测代理只有一个 upstream/epoch，并发会串号。要并发 3 个就起
  # 3 个独立 slot（各自 PROBE_DIR + 端口）。任一 slot 起不来就退回已就绪数量；
  # 一个都没有则 fail closed（沿用 R3076：没有真实 200 预检不切换）。
  PROBE_SLOTS=0
  # R3787: slot ports are injectable so a dynamic fixture can isolate itself
  # from a live rotate/quota probe instead of copying this file and sed-ing
  # literal ports. Defaults are the historical 8091/18083.
  PROBE_PORT_BASE="${EGRESS_ROTATE_PROBE_PORT_BASE:-8091}"
  ZG_PORT_BASE="${EGRESS_ROTATE_ZG_PORT_BASE:-18083}"
  case "$PROBE_PORT_BASE" in ''|*[!0-9]*) PROBE_PORT_BASE=8091 ;; esac
  case "$ZG_PORT_BASE" in ''|*[!0-9]*) ZG_PORT_BASE=18083 ;; esac
  slot_probe_dir() { if [ "${1:-0}" = 0 ]; then printf '%s' "$EGRESS_STATE_DIR/probe"; else printf '%s' "$EGRESS_STATE_DIR/probe$1"; fi; }
  slot_probe_port() { if [ "${1:-0}" = 0 ]; then printf '%s' "$PROBE_PORT_BASE"; else printf '%s' "$((PROBE_PORT_BASE + $1))"; fi; }
  slot_zg_port() { if [ "${1:-0}" = 0 ]; then printf '%s' "$ZG_PORT_BASE"; else printf '%s' "$((ZG_PORT_BASE + $1))"; fi; }
  stop_probe_slots() {
    local i
    for ((i = 0; i < PROBE_SLOTS; i++)); do
      EGRESS_PROBE_DIR="$(slot_probe_dir "$i")" bash "$SCRIPT_DIR/egress-probe-server.sh" stop 2>/dev/null || true
    done
  }
  start_probe_slots() {
    local want="$1" i
    [ "$want" -ge 1 ] 2>/dev/null || want=1
    for ((i = 0; i < want; i++)); do
      ( EGRESS_PROBE_DIR="$(slot_probe_dir "$i")" EGRESS_PROBE_PORT="$(slot_probe_port "$i")" \
        EGRESS_ZENGATE_PORT="$(slot_zg_port "$i")" \
        bash "$SCRIPT_DIR/egress-probe-server.sh" start >/dev/null 2>&1 ) &
    done
    wait
    PROBE_SLOTS=0
    for ((i = 0; i < want; i++)); do
      if EGRESS_PROBE_DIR="$(slot_probe_dir "$i")" EGRESS_PROBE_PORT="$(slot_probe_port "$i")" \
         EGRESS_ZENGATE_PORT="$(slot_zg_port "$i")" bash "$SCRIPT_DIR/egress-probe-server.sh" ready >/dev/null 2>&1; then
        PROBE_SLOTS=$((PROBE_SLOTS + 1))
      else
        break
      fi
    done
    # 停掉“已启动但未计入”的高位 slot，保持 0..PROBE_SLOTS-1 连续可索引。
    for ((i = PROBE_SLOTS; i < want; i++)); do
      EGRESS_PROBE_DIR="$(slot_probe_dir "$i")" bash "$SCRIPT_DIR/egress-probe-server.sh" stop 2>/dev/null || true
    done
    [ "$PROBE_SLOTS" -ge 1 ]
  }
  if start_probe_slots "$EGRESS_ROTATE_PARALLEL"; then
    trap stop_probe_slots EXIT
    echo "rotate: preflight engine=zengate model=$EGRESS_PROBE_MODEL slots=$PROBE_SLOTS (real OpenCode, nonce-verified 200 per candidate)"
  else
    # Fail closed: switching to an unverified exit is exactly what produced the
    # 2026-11-29 path-200-then-429 storm. Keep the current egress and end the
    # round instead of silently falling back to a probe that cannot see quota.
    echo "rotate: error: zengate probe unavailable; refusing to hot-switch without a real 200 check" >&2
    exit 1
  fi
else
  PROBE_SLOTS=0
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
# R3558：热切换按批并发探测（默认 3）；一批里第一个可用候选胜出，其余可用候选
# 写进「下一轮优先表」，下一轮先检查它们。
egress_priority_init
EFF_PARALLEL="$EGRESS_ROTATE_PARALLEL"
if [ "$PROBE_ENGINE" = "zengate" ] && [ "$PROBE_SLOTS" -ge 1 ] && [ "$PROBE_SLOTS" -lt "$EFF_PARALLEL" ]; then
  EFF_PARALLEL="$PROBE_SLOTS"
fi
[ "$EFF_PARALLEL" -ge 1 ] 2>/dev/null || EFF_PARALLEL=1
echo "rotate: batch probing parallel=$EFF_PARALLEL (zengate slots=$PROBE_SLOTS) priority=$(wc -l < "$ROTATE_PRIORITY_FILE" 2>/dev/null || echo 0)"

# 在指定 slot 上后台跑一次预检。stdout→$5，meta→$4；pid 写入全局 ROTATE_PROBE_PID
# （不能放命令替换里，否则后台进程变成子 shell 的孩子，父进程 wait 不到）。
rotate_launch_probe() {
  local slot="$1" kind="$2" target="$3" meta="$4" out="$5" ptarget expected=""
  ptarget="$([ "$kind" = direct ] && echo '' || echo "$target")"
  local -a envs=()
  if [ "$PROBE_ENGINE" = "zengate" ] && [ "$PROBE_SLOTS" -ge 1 ]; then
    envs=(EGRESS_PROBE_DIR="$(slot_probe_dir "$slot")" EGRESS_ZENGATE_PORT="$(slot_zg_port "$slot")")
  fi
  case "$PROBE_ENGINE" in
    path)
      [ "$DIRECT_IP" != "unknown" ] && expected="$DIRECT_IP"
      if [ ${#envs[@]} -gt 0 ]; then
        env "${envs[@]}" EGRESS_PREFLIGHT_META="$meta" EGRESS_EXPECTED_IP="$expected" \
          bash "$SCRIPT_DIR/egress-preflight-path.sh" "$kind" "$ptarget" "$PREFLIGHT_TMO" > "$out" 2>/dev/null &
      else
        EGRESS_PREFLIGHT_META="$meta" EGRESS_EXPECTED_IP="$expected" \
          bash "$SCRIPT_DIR/egress-preflight-path.sh" "$kind" "$ptarget" "$PREFLIGHT_TMO" > "$out" 2>/dev/null &
      fi
      ;;
    zengate)
      if [ ${#envs[@]} -gt 0 ]; then
        env "${envs[@]}" EGRESS_PREFLIGHT_META="$meta" \
          bash "$SCRIPT_DIR/egress-preflight-zengate.sh" "$kind" "$ptarget" "$PREFLIGHT_TMO" > "$out" 2>/dev/null &
      else
        EGRESS_PREFLIGHT_META="$meta" \
          bash "$SCRIPT_DIR/egress-preflight-zengate.sh" "$kind" "$ptarget" "$PREFLIGHT_TMO" > "$out" 2>/dev/null &
      fi
      ;;
    *)
      if [ ${#envs[@]} -gt 0 ]; then
        env "${envs[@]}" EGRESS_PREFLIGHT_META="$meta" \
          bash "$SCRIPT_DIR/egress-preflight.sh" "$kind" "$ptarget" "$PREFLIGHT_TMO" > "$out" 2>/dev/null &
      else
        EGRESS_PREFLIGHT_META="$meta" \
          bash "$SCRIPT_DIR/egress-preflight.sh" "$kind" "$ptarget" "$PREFLIGHT_TMO" > "$out" 2>/dev/null &
      fi
      ;;
  esac
  ROTATE_PROBE_PID=$!
}

# R3785: 全量候选（当前 6978 条）逐条 fork 一次 jq 查黑名单，让收集阶段固定
# 花掉约 50s，成为热切换的主要耗时。这里在循环前把三个精确匹配集合各载入
# 一次，循环内只做 bash 关联数组查找。语义与逐条 helper 一致：只取未过期的
# 黑名单键；jq 失败时集合为空（fail-open，与 egress_bl_has 相同）；集合在
# 本次轮换内冻结（黑名单条目在扫描中途过期只会多拦一次，下次轮换恢复）。
_ROTATE_BL_KEYS=$(mktemp "$EGRESS_STATE_DIR/rotate-bl-keys.XXXXXX") || _ROTATE_BL_KEYS=""
declare -A ROTATE_BL_SET=() ROTATE_QUOTA_SET=() ROTATE_UNSTABLE_SET=()
if [ -n "$_ROTATE_BL_KEYS" ]; then
  egress_bl_active_keys "$_ROTATE_BL_KEYS"
  while IFS= read -r _rotate_key; do
    [ -n "$_rotate_key" ] && ROTATE_BL_SET["$_rotate_key"]=1
  done < "$_ROTATE_BL_KEYS"
  rm -f "$_ROTATE_BL_KEYS"
fi
while IFS= read -r _rotate_key; do
  [ -n "$_rotate_key" ] && ROTATE_QUOTA_SET["$_rotate_key"]=1
done < "$QUOTA_BLOCKED_FILE"
while IFS= read -r _rotate_key; do
  [ -n "$_rotate_key" ] && ROTATE_UNSTABLE_SET["$_rotate_key"]=1
done < "$UNSTABLE_BLOCKED_FILE"
rotate_key_blacklisted() { [ -n "${ROTATE_BL_SET["$1"]:-}" ]; }
rotate_key_quota() { [ -n "${ROTATE_QUOTA_SET["$1"]:-}" ]; }
rotate_key_unstable() { [ -n "${ROTATE_UNSTABLE_SET["$1"]:-}" ]; }
# R3876: canonical 轮换不能落到任何池 lane 正在使用的 upstream。lane 轮换的
# EGRESS_STATE_DIR 是 .../slots/<lane>，没有嵌套 slots/，所以这段天然只作用于
# canonical（以及其它根状态目录），不会把 lane 自己的出口再排除一遍。
declare -A ROTATE_LANE_UP=()
if [ -d "$EGRESS_STATE_DIR/slots" ]; then
  while IFS= read -r _rotate_lane_up; do
    [ -n "$_rotate_lane_up" ] && ROTATE_LANE_UP["$_rotate_lane_up"]=1
  done < <(cat "$EGRESS_STATE_DIR"/slots/*/upstream 2>/dev/null || true)
fi

# ---- 1) 收集候选（只做廉价过滤；优先表在前的先收集） ----------------------
EL_KIND=(); EL_TARGET=(); EL_SOURCE=(); EL_KEY=(); EL_UP=()
while IFS=$'\t' read -r kind target source; do
  [ -n "${kind:-}" ] || continue
  case "$kind" in
    direct) key="direct:$DIRECT_IP"; up="direct"; target="-" ;;
    relay)  key="relay:$target";     up="relay:$target" ;;
    http)   key="http:$target";      up="http:$target" ;;
    *) continue ;;
  esac

  [ "$up" = "$CUR_UP" ] && continue
  # R3876: canonical 与某个 lane 共用出口会让两条会话共享同一个 IP 额度，
  # 也会让远程修复通道和活跃流量互相拖累；候选阶段直接跳过。
  if [ -n "${ROTATE_LANE_UP["$up"]:-}" ]; then
    echo "rotate: skip lane-in-use $up"
    continue
  fi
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
  if [ "$REASON" = "quota" ] && rotate_key_quota "$key"; then
    echo "rotate: skip quota-limited $key (already tried this run)"
    skipped_quota=$((skipped_quota + 1))
    continue
  fi
  # R2551: 已在同一轮被判定出口轮换的 relay，不再浪费 preflight 预算。
  if rotate_key_unstable "$key"; then
    echo "rotate: skip unstable-egress $key (already rejected this run)"
    continue
  fi
  if rotate_key_blacklisted "$key"; then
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
  EL_KIND+=("$kind"); EL_TARGET+=("$target"); EL_SOURCE+=("$source"); EL_KEY+=("$key"); EL_UP+=("$up")
done < <(egress_prioritize_candidates "$EGRESS_CANDIDATES_FILE" "$ROTATE_PRIORITY_FILE" "$DIRECT_IP")

# ---- 2) 分批并发探测；批内按顺序消费，第一个可用者胜出 -------------------
n_el=${#EL_KEY[@]}
idx=0
while [ "$idx" -lt "$n_el" ]; do
  b_end=$((idx + EFF_PARALLEL))
  [ "$b_end" -gt "$n_el" ] && b_end=$n_el
  B_PID=(); B_OUT=(); B_META=(); B_STABLE=()
  for ((j = idx; j < b_end; j++)); do
    out="$EGRESS_STATE_DIR/rotate-preflight.$$.$j"
    meta="$out.meta"
    rm -f "$out" "$meta"
    rotate_launch_probe "$((j - idx))" "${EL_KIND[$j]}" "${EL_TARGET[$j]}" "$meta" "$out"
    B_PID[$j]="$ROTATE_PROBE_PID"; B_OUT[$j]="$out"; B_META[$j]="$meta"; B_STABLE[$j]=""
  done

  first_usable=-1
  usable_keys=()
  for ((j = idx; j < b_end; j++)); do
    pid="${B_PID[$j]:-}"
    [ -n "$pid" ] && { wait "$pid" 2>/dev/null || true; }
    out="${B_OUT[$j]}"; meta="${B_META[$j]}"
    raw=$(cat "$out" 2>/dev/null || true)
    ra=""; stable_egress=""
    if [ -f "$meta" ]; then
      ra=$(sed -n 's/^retry_after=//p' "$meta" 2>/dev/null | head -1)
      # path 预检把稳定出口写在 meta；zengate 的 relay/http 仍走下面的 trace。
      stable_egress=$(sed -n 's/^egress=//p' "$meta" 2>/dev/null | tail -1)
    fi
    rm -f "$out" "$meta"
    code=${raw%%$'\t'*}; why=${raw##*$'\t'}
    [ -n "$code" ] || code=000
    [ -n "$why" ] || why=transport
    kind="${EL_KIND[$j]}"; target="${EL_TARGET[$j]}"; key="${EL_KEY[$j]}"
    usable=1

    if [ "$code" = "200" ] && { [ "$why" = "ok" ] || [ "$why" = "path_ok" ]; }; then
      # R2551: 与 select-proxy 同一判据——relay 出口 IP 若轮换，preflight 的 200
      # 不能代表真实会话将使用的 IP，必须跳过，避免“200 后仍 429”。
      if [ "$PROBE_ENGINE" != "path" ] && { [ "$kind" = "relay" ] || [ "$kind" = "http" ]; }; then
        stable_file="$EGRESS_STATE_DIR/stable-rotate.$$.$j"
        if ! egress_trace_stable "$kind" "$target" 8 > "$stable_file"; then
          echo "rotate: candidate $kind $target passed preflight but egress rotates (saw ${EGRESS_TRACE_SEEN:-?}); skipping: preflight cannot validate the IP the real session will use"
          other_fails=$((other_fails + 1))
          unstable_block_add "$key"
          egress_bl_add "$key" "" "unstable-egress" "$TTL" || true
          usable=0
        else
          stable_egress=$(cat "$stable_file")
          rm -f "$stable_file"
        fi
      fi
      # R3161（D8）：relay/http 的稳定出口等于 runner 直连 IP 时，热切换并没有换
      # 出口；watcher 的启动复测会判成 silent direct 并停轮。跳过它继续扫下一个。
      if [ "$usable" = 1 ] && { [ "$kind" = "relay" ] || [ "$kind" = "http" ]; } \
         && egress_exit_equals_direct "$stable_egress" "$DIRECT_IP"; then
        echo "rotate: candidate $kind $target preflight 200 but egress=$stable_egress equals the runner direct IP; skipping: hot switch would not change the exit (watcher would stop as silent direct)"
        other_fails=$((other_fails + 1))
        unstable_block_add "$key"
        usable=0
      fi
      # R3154: apply the exit-scoped blacklist before committing the switch.
      if [ "$usable" = 1 ] && [ -n "$stable_egress" ] && egress_bl_has_egress "$stable_egress"; then
        echo "rotate: candidate $kind $target exits via blacklisted egress=$stable_egress; skipping"
        other_fails=$((other_fails + 1))
        unstable_block_add "$key"
        usable=0
      fi
      if [ "$usable" = 1 ] && [ "$REASON" = "quota" ] && [ -n "$stable_egress" ]; then
        _ek=$(egress_bl_egress_key "$stable_egress" 2>/dev/null || true)
        if [ -n "$_ek" ] && quota_blocked "$_ek"; then
          echo "rotate: candidate $kind $target exits via quota-limited egress=$_ek; skipping (already tried this run)"
          skipped_quota=$((skipped_quota + 1))
          unstable_block_add "$key"
          usable=0
        fi
      fi
      if [ "$usable" = 1 ]; then
        B_STABLE[$j]="$stable_egress"
        if [ "$first_usable" -lt 0 ]; then
          first_usable=$j
        else
          usable_keys+=("$key")
        fi
      fi
    else
      failed_egress=""
      if [ "$kind" = "direct" ]; then
        failed_egress="$DIRECT_IP"
      elif [ "$why" = "quota" ] || [ "$why" = "body_error" ] || [ "$why" = "edge_blocked" ]; then
        failed_egress=$(egress_candidate_ip "$kind" "$target" 2>/dev/null || true)
      fi
      # R3084: a quota 429 carries the provider's real reset window. Use the
      # longer of the 30m floor and Retry-After, exactly like select-proxy.sh.
      fail_ttl="$TTL"
      bl_reason="$why"
      if [ "$why" = "edge_blocked" ]; then
        # R3563: same 6h horizon and reason as the watcher's provider-auth ban,
        # so the exit (not just this entry) is skipped by later rotations.
        fail_ttl=21600
        bl_reason="provider-auth-403-edge-ip"
      fi
      if [ "$why" = "quota" ] && [ -n "$ra" ] && [ "$ra" -gt "$fail_ttl" ] 2>/dev/null; then
        fail_ttl="$ra"
      fi
      if [ "$why" = "rate_limit" ]; then
        # R3794: a transient 429 proves the exit is alive; cool only this entry
        # down for the hint (bounded), never for the run-scoped quota block.
        _short_max="${EGRESS_SHORT_RETRY_MAX:-300}"
        case "$_short_max" in ''|*[!0-9]*) _short_max=300 ;; esac
        fail_ttl=60
        if [ -n "$ra" ] && [ "$ra" -gt "$fail_ttl" ] 2>/dev/null \
           && [ "$ra" -le "$_short_max" ] 2>/dev/null; then
          fail_ttl="$ra"
        fi
      fi
      if [ "$why" = "quota" ]; then
        quota_fails=$((quota_fails + 1))
        quota_block_add "$key"
      else
        other_fails=$((other_fails + 1))
      fi
      egress_bl_add "$key" "$failed_egress" "$bl_reason" "$fail_ttl" || true
      if [ "$EGRESS_BLACKLIST_ENABLED" = "1" ]; then
        echo "rotate: candidate $kind $target failed code=$code reason=$why egress=${failed_egress:-?} (blacklist ${fail_ttl}s${ra:+ retry_after=${ra}s})"
      else
        echo "rotate: candidate $kind $target failed code=$code reason=$why egress=${failed_egress:-?} (blacklist disabled)"
      fi
    fi
  done

  if [ "$first_usable" -ge 0 ]; then
    j=$first_usable
    kind="${EL_KIND[$j]}"; target="${EL_TARGET[$j]}"; source="${EL_SOURCE[$j]}"; key="${EL_KEY[$j]}"; up="${EL_UP[$j]}"
    stable_egress="${B_STABLE[$j]}"
    egress=""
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
    # R3558：本批其余可用候选进入下一轮优先表；选中的从优先表移除。
    egress_priority_drop "$ROTATE_PRIORITY_FILE" "$key"
    if [ ${#usable_keys[@]} -gt 0 ]; then
      egress_priority_write "$ROTATE_PRIORITY_FILE" "${usable_keys[@]}" || true
      echo "rotate: queued ${#usable_keys[@]} extra usable candidate(s) for the next rotation: ${usable_keys[*]}"
    fi
    exit 0
  fi
  idx=$b_end
done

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
