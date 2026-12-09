#!/usr/bin/env bash
# Shared state for the egress switcher.
#
# The blacklist is intentionally under $HOME/.config/opencode so the whole-$HOME
# snapshot carries it across runs. It keeps two keys (R3154): the candidate
# entry (ip:port) for the cheap pre-probe skip, and the observed exit (IPv4
# exact, IPv6 prefix) once a probe has revealed it. Several relays can share one
# exit, and a relay can rotate the exit behind an unchanged entry, so the entry
# key alone cannot express "this IP already failed".
set -uo pipefail
# R2956/R2974（D8）：桥的 relaySourceDir() 对 HOME 做 trim 且纯空白回退 /root；
# 这里必须解析到同一个目录，否则（例如 HOME="   "）桥写 A、selector 读 B，
# 菜单偏好静默失效。未设置时也会在 set -u 下崩在下面的路径展开。
HOME="$(printf '%s' "${HOME:-}" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
[ -n "$HOME" ] || HOME=/root

EGRESS_STATE_DIR="${EGRESS_STATE_DIR:-${RUNNER_TEMP:-/tmp}/egress}"
EGRESS_BLACKLIST="${EGRESS_BLACKLIST:-$HOME/.config/opencode/egress-blacklist.json}"
# R3073: Cloudflare `Edge IP Restricted` (error 1034) can block the whole
# datacenter range, not one IP. Per-IP blacklisting alone then makes every run
# pay a full selection+startup before dying on the next fresh runner IP
# (2026-11-29 05:06-05:09: three consecutive direct IPs 403'd). This durable
# marker makes the selector skip direct entirely for a bounded window so the
# loop can fall through to relays instead of burning rounds on the blocked ASN.
EGRESS_DIRECT_BLOCK="${EGRESS_DIRECT_BLOCK:-$HOME/.config/opencode/egress-direct-block.json}"
# R2562 (operator): enable the persistent blacklist by default. Failed
# candidates are skipped for 6h so a new run does not immediately re-probe the
# same exhausted egress. Set EGRESS_BLACKLIST_ENABLED=0 only for diagnostics.
EGRESS_BLACKLIST_ENABLED="${EGRESS_BLACKLIST_ENABLED:-1}"
# R3154 (operator: "ipv6的黑名单要使用/24？"): IPv6 exit keys are normalized to
# a prefix, not the full /128. The default /24 is deliberately broad (it covers
# 256 /32s); set EGRESS_BLACKLIST_IPV6_PREFIX=64 to ban only one subscriber
# subnet. This only affects the exit key; candidate-entry keys stay exact.
EGRESS_BLACKLIST_IPV6_PREFIX="${EGRESS_BLACKLIST_IPV6_PREFIX:-24}"
EGRESS_UPSTREAM_FILE="$EGRESS_STATE_DIR/upstream"
EGRESS_EPOCH_FILE="$EGRESS_STATE_DIR/epoch"
EGRESS_CANDIDATES_FILE="$EGRESS_STATE_DIR/candidates.tsv"
EGRESS_STATE_FILE="${EGRESS_STATE_FILE:-$HOME/.config/opencode/exit-proxy.json}"
# Diagnostic/test isolation: EGRESS_STATE_FILE is NOT derived from
# EGRESS_STATE_DIR. A local selector test that overrides only the state dir
# still writes the real $HOME selection report (observed R2598: a test relay
# overwrote exit-proxy.json while the live upstream file stayed `direct`).
# Always set EGRESS_STATE_FILE together with EGRESS_STATE_DIR in tests.
EGRESS_USAGE="${EGRESS_USAGE:-$HOME/.config/opencode/egress-usage.json}"
# R2565: free quota was believed to be per egress IP; R2620 disproved the
# simple version (8 consecutive direct runs used 8 different IPs and still hit
# the same wall). The provider's 429 retry-after was still observed at ~12.9h
# and 48/48 recent 429s converged on the same 00:44:19 UTC reset, so avoiding a
# recently used relay for 24h remains a useful precaution even though it does
# not guarantee a fresh bucket. Successful relays are avoided for 24h without
# assuming that a fresh runner IP is a fresh bucket.
EGRESS_REUSE_WINDOW="${EGRESS_REUSE_WINDOW:-86400}"
EGRESS_LOCAL_PORT="${EGRESS_LOCAL_PORT:-8089}"
# R2567 (operator: is provider traffic really leaving through the selected
# proxy?): the old probe used www.cloudflare.com, which the local CONNECT proxy
# always sends direct, so a relay selection always looked like "direct" and the
# check could not prove where provider traffic went. Probe a provider-owned
# Cloudflare endpoint instead: opencode.ai is routed through the selected
# upstream by the same rules as the real inference requests.
EGRESS_TRACE_URL="${EGRESS_TRACE_URL:-https://opencode.ai/cdn-cgi/trace}"
# R3562: confirm a provider.auth 403 (Cloudflare `Edge IP Restricted`) with a
# request to the SAME inference endpoint the host uses. R3074 probed
# `/zen/v1/models`, but Cloudflare's edge rule is path-scoped: on 2026-12-09
# 02:36 the inference path kept returning 403 while `/zen/v1/models` kept
# returning 200 from the same exit, so every real 403 was logged as "stale TUI
# history" and the round never switched egress. A zero-message POST is rejected
# by the gateway with 400 (not metered as an inference message) on a healthy
# exit, so only a genuine 403 counts as exit-level evidence.
EGRESS_AUTH_PROBE_URL="${EGRESS_AUTH_PROBE_URL:-https://opencode.ai/inference/openai/v1/chat/completions}"
EGRESS_AUTH_PROBE_METHOD="${EGRESS_AUTH_PROBE_METHOD:-POST}"
EGRESS_AUTH_PROBE_BODY="${EGRESS_AUTH_PROBE_BODY:-{\"messages\":[]}}"
# R2896 (operator: "热切换入口来源：https://zip.cm.edu.kg/all.txt"): full URL
# override for the candidate pool. select-proxy.sh writes that pool into
# candidates.tsv; egress-rotate.sh consumes the same file for in-run switches.
# R2897: TG `/proxy source <URL>` writes the same preference file the bridge
# writes (/proxy hot pattern). Priority is menu > repo variable > default, so
# the workflow must leave EGRESS_RELAY_URL empty unless a repo variable is set;
# otherwise a hardcoded workflow default would shadow the menu forever.
EGRESS_RELAY_DEFAULT_URL="${EGRESS_RELAY_DEFAULT_URL:-https://zip.cm.edu.kg/all.txt}"
# R2949（D8）：与桥的 relaySourceDir() 同口径。两者一旦分叉，TG `/proxy source`
# 会写 A 路径而 select-proxy 读 B 路径，菜单偏好静默失效；显式环境变量仍优先。
# R2956（D8）：桥侧 relaySourceDir() 会 trim OPENCODE_CONFIG_DIR，空白值回退
# $HOME/.config/opencode。shell 也必须归一，否则菜单写入 A、selector 读 B，
# `/proxy source` 看似成功但下一轮仍抓旧列表。显式 EGRESS_RELAY_PREF_FILE 仍最高优先。
_egress_cfg="${OPENCODE_CONFIG_DIR:-}"
_egress_cfg="${_egress_cfg#"${_egress_cfg%%[![:space:]]*}"}"
_egress_cfg="${_egress_cfg%"${_egress_cfg##*[![:space:]]}"}"
[ -n "$_egress_cfg" ] || _egress_cfg="$HOME/.config/opencode"
EGRESS_RELAY_PREF_FILE="${EGRESS_RELAY_PREF_FILE:-$_egress_cfg/egress-relay-source.json}"
unset _egress_cfg

egress_relay_default_url() {
  if [ -n "${EGRESS_RELAY_SOURCE:-}" ]; then
    printf 'https://raw.githubusercontent.com/Xiaobei09/proxyip/main/data/valid/%s\n' "$EGRESS_RELAY_SOURCE"
  else
    printf '%s\n' "$EGRESS_RELAY_DEFAULT_URL"
  fi
}

# Read the TG menu preference. Reject anything but a single clean http(s) URL:
# this value is passed straight to curl, so whitespace/newlines must never come
# from a hand-edited preference file.
# R2998（D8/D3）：桥 normalizeRelaySourceUrl() 先 trim，再整串拒
# [\u0000-\u0020\u007f]，env URL 也走同一校验。selector 此前只拒 [[:space:]]，
# U+0001–U+0008 / U+000E–U+001F / U+007F 被接受；首尾空白的偏好 URL 被误拒；
# 仓库变量 EGRESS_RELAY_URL 完全不校验。三处都会让桥与 selector 的优先级分叉。
egress_normalize_relay_url() {
  local url="$1"
  # jq 先按 TS 语义裁剪首尾空白并检查原始 JSON 字符串（含 NUL），避免 bash
  # 命令替换吞掉 NUL 后把非法 URL 变成合法 URL。
  url=$(printf '%s' "$url" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
  [ -n "$url" ] || return 1
  # R3055（D8）：U+FEFF 不在 [[:space:]]/[[:cntrl:]] 内，桥按原始串整串拒收；
  # env URL 也必须同源拒收，避免「菜单/环境显示已设、selector 仍抓旧列表」。
  case "$url" in *$'\uFEFF'*) return 1 ;; esac
  # R2975（D8）：桥拒绝超过 512 的 URL；用 C locale 逐字节量，和 ASCII URL
  # 的 JS length 同口径。
  [ "$(LC_ALL=C printf '%s' "$url" | wc -c)" -le 512 ] || return 1
  # R2980（D8）：整串拒空白，不能逐行 grep 后把原文当单个 curl 参数。
  case "$url" in *[[:space:]]*) return 1 ;; esac
  # TS 还拒所有其它 C0 控制字符与 DEL；LC_ALL=C 下 [[:cntrl:]] 与之对齐。
  if printf '%s' "$url" | LC_ALL=C grep -q '[[:cntrl:]]'; then return 1; fi
  printf '%s\n' "$url" | grep -Eq '^https?://[^[:space:]]+$' || return 1
  printf '%s\n' "$url"
}

egress_relay_url_from_pref() {
  [ -s "$EGRESS_RELAY_PREF_FILE" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  local url
  # R2998：控制字符（尤其 NUL）必须在 jq 侧判定，不能等 bash 命令替换吞掉。
  # R3025（D8）：jq length 数 Unicode 码点、桥 s.length 数 UTF-16 码元，二者
  # 都与 selector 的 wc -c 字节口径不同；统一用 utf8bytelength，CJK/emoji
  # 不再出现「菜单显示换源成功、实际仍抓旧列表」。
  url=$(jq -r '
    (.url // "") as $u
    | ($u | gsub("^[\\s]+|[\\s]+$"; "")) as $t
    | if ($t | type) == "string"
         and ($t | utf8bytelength) <= 512
         and (($t | test("[\u0000-\u0020\u007f\uFEFF]") | not))
         and ($t | test("^https?://[^\\s]+$"))
      then $t else empty end
  ' "$EGRESS_RELAY_PREF_FILE" 2>/dev/null) || return 1
  egress_normalize_relay_url "$url"
}

_egress_relay_pref_url=$(egress_relay_url_from_pref || true)
if [ -n "$_egress_relay_pref_url" ]; then
  EGRESS_RELAY_URL="$_egress_relay_pref_url"
else
  # R2998：env URL 必须与偏好 URL 同口径；非法值回落默认，与 TS
  # effectiveRelaySource() 一致，不再把带控制字符的仓库变量直接交给 curl。
  _egress_relay_env_url=$(egress_normalize_relay_url "${EGRESS_RELAY_URL:-}" || true)
  if [ -n "$_egress_relay_env_url" ]; then
    EGRESS_RELAY_URL="$_egress_relay_env_url"
  else
    EGRESS_RELAY_URL="$(egress_relay_default_url)"
  fi
fi

# Both proxy lists use `IP:PORT#CC` rows (CC = country). Stripping the suffix
# inside one shared helper keeps initial selection and hot switching on exactly
# the same parse; a format change that silently yields zero relays would
# degrade every hot switch to direct-only.
egress_normalize_hostport() {
  tr -d '\r' < "$1" \
    | sed 's/#.*//' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
    | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]{1,5}$' \
    | awk '!seen[$0]++' || true
}

# R3163（运营者：「全池均匀随机」）：从**全量**归一化候选池中均匀抽 N 条，
# 而不是只取列表头部。GNU shuf -n 是无放回均匀抽样；没有 shuf 时退化为
# 随机键排序（仅诊断）。n=0 表示不抽样、保留全池。
egress_sample_lines() {
  local n="${1:-0}"
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  if command -v shuf >/dev/null 2>&1; then
    if [ -n "${EGRESS_SHUFFLE_RANDOM_SOURCE:-}" ]; then
      if [ "$n" -gt 0 ]; then
        shuf --random-source="$EGRESS_SHUFFLE_RANDOM_SOURCE" -n "$n"
      else
        shuf --random-source="$EGRESS_SHUFFLE_RANDOM_SOURCE"
      fi
    else
      if [ "$n" -gt 0 ]; then
        shuf -n "$n"
      else
        shuf
      fi
    fi
    return 0
  fi
  if [ "$n" -gt 0 ]; then
    awk 'BEGIN { srand() } { printf "%.17g\t%s\n", rand(), $0 }' \
      | LC_ALL=C sort -n -k1,1 \
      | cut -f2- \
      | head -n "$n"
  else
    awk 'BEGIN { srand() } { printf "%.17g\t%s\n", rand(), $0 }' \
      | LC_ALL=C sort -n -k1,1 \
      | cut -f2-
  fi
}

# egress_append_relay_candidates <raw-list> <candidates.tsv> [limit]
# R3163: limit defaults to EGRESS_RELAY_SAMPLE_SIZE (220). Mode defaults to
# full-random (uniform sample from the full normalized pool); mode=head keeps
# the old curated-head behavior for diagnosis. 0 = all entries.
# R3173: the pool is filtered against the blacklist BEFORE sampling, so the
# random 220 never spend slots on already-blacklisted relay entries.
egress_append_relay_candidates() {
  local raw="$1" out="$2" limit="${3:-${EGRESS_RELAY_SAMPLE_SIZE:-220}}"
  local mode="${EGRESS_RELAY_SAMPLE_MODE:-full-random}"
  local keys tmp
  case "$limit" in ''|*[!0-9]*) limit=220 ;; esac
  case "$mode" in head|full-random) ;; *) mode=full-random ;; esac
  keys=$(mktemp) || return 1
  tmp=$(mktemp) || { rm -f "$keys"; return 1; }
  egress_bl_active_keys "$keys"
  egress_normalize_hostport "$raw" | egress_filter_blacklisted_relays "$keys" > "$tmp"
  if [ "$mode" = "head" ]; then
    if [ "$limit" -gt 0 ]; then
      head -n "$limit" "$tmp" \
        | while IFS= read -r hp; do printf 'relay\t%s\tproxy-list\n' "$hp"; done >> "$out"
    else
      while IFS= read -r hp; do printf 'relay\t%s\tproxy-list\n' "$hp"; done < "$tmp" >> "$out"
    fi
  else
    # full-random: sample uniformly from the entire non-blacklisted pool.
    egress_sample_lines "$limit" < "$tmp" \
      | while IFS= read -r hp; do printf 'relay\t%s\tproxy-list\n' "$hp"; done >> "$out"
  fi
  rm -f "$keys" "$tmp"
}

# R3149 (operator: "修改出口候选队列为乱序"): shuffle the candidate queue so
# consecutive runs do not probe the same relay list head. R3163 draws the relay
# sample uniformly from the full normalized pool before this shuffle.
# candidates.tsv is written once and reused by the in-run hot switch, so the
# order also decides which fallback exit a hot switch tries next. direct stays at the
# front: R2582 established that a fresh runner IP is the best first bucket and
# putting shared relays first reproduces "path 200, real turn 429". Set
# EGRESS_CANDIDATE_SHUFFLE=0 only for diagnostics/fixtures that assert order.
egress_shuffle_lines() {
  if command -v shuf >/dev/null 2>&1; then
    if [ -n "${EGRESS_SHUFFLE_RANDOM_SOURCE:-}" ]; then
      shuf --random-source="$EGRESS_SHUFFLE_RANDOM_SOURCE"
    else
      shuf
    fi
    return 0
  fi
  # Portable fallback for hosts without coreutils shuf. srand() without an
  # argument seeds from the current time; this path is diagnostic only.
  awk 'BEGIN { srand() } { printf "%.17g\t%s\n", rand(), $0 }' \
    | LC_ALL=C sort -n -k1,1 \
    | cut -f2-
}

# egress_shuffle_candidates_file <candidates.tsv>
egress_shuffle_candidates_file() {
  local file="$1" direct="" tmp
  [ -s "$file" ] || return 0
  [ "${EGRESS_CANDIDATE_SHUFFLE:-1}" = "0" ] && return 0
  direct=$(grep -m1 '^direct' "$file" 2>/dev/null || true)
  tmp="$file.shuffle.$$"
  {
    [ -n "$direct" ] && printf '%s\n' "$direct"
    grep -v '^direct' "$file" 2>/dev/null | egress_shuffle_lines || true
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$file"
}

egress_now() { date +%s; }
egress_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# R3073: whole-direct edge-block marker (see EGRESS_DIRECT_BLOCK above).
# egress_direct_edge_blocked -> 0 while the marker is active, 1 otherwise.
egress_direct_edge_blocked() {
  local now
  [ -s "$EGRESS_DIRECT_BLOCK" ] || return 1
  now=$(egress_now)
  jq -e --argjson now "$now" '(.until // 0) > $now' \
    "$EGRESS_DIRECT_BLOCK" >/dev/null 2>&1
}

# egress_mark_direct_edge_block <ttl-seconds> [reason]
egress_mark_direct_edge_block() {
  local ttl="${1:-21600}" reason="${2:-provider-auth-403-edge-ip}" until at tmp
  until=$(( $(egress_now) + ttl ))
  at=$(egress_iso)
  mkdir -p "$(dirname "$EGRESS_DIRECT_BLOCK")" 2>/dev/null || true
  tmp=$(mktemp "${EGRESS_DIRECT_BLOCK}.XXXXXX") || return 1
  if printf '{"version":1,"until":%s,"at":"%s","reason":"%s"}\n' \
       "$until" "$at" "$reason" > "$tmp"; then
    mv "$tmp" "$EGRESS_DIRECT_BLOCK"
    chmod 600 "$EGRESS_DIRECT_BLOCK" 2>/dev/null || true
  else
    rm -f "$tmp"
    return 1
  fi
}

# Latest model the agent actually used. The free tier is metered per model as
# well as per account: probing `big-pickle` while the session runs
# `deepseek-v4.1-flash-free` produced the operator-reported "preflight 200 then
# provider.free-limit" false positive. Read the newest assistant message from
# the restored DB so the probe hits the same quota bucket as the real session.
# Falls back to EGRESS_PROBE_MODEL_FALLBACK (big-pickle) when the DB is absent.
egress_probe_model() {
  local db="${OPENCODE_DB:-$HOME/.local/share/opencode/opencode.db}" m=""
  if [ -s "$db" ] && command -v sqlite3 >/dev/null 2>&1; then
    m=$(sqlite3 "$db" \
      "select json_extract(data,'\$.model.id') from session_message
        where type='assistant' and json_extract(data,'\$.model.id') is not null
        order by time_created desc limit 1;" 2>/dev/null | head -1)
  fi
  [ -n "$m" ] || m="${EGRESS_PROBE_MODEL_FALLBACK:-big-pickle}"
  printf '%s\n' "$m"
}

# Diagnostic helper: observed real prompt token sizes. Token size is NOT the
# free-tier meter — a 169k-token real request succeeded on a healthy IP while
# curl was already 429 from the same IP. The meter is message count, so a
# zengate probe (one message) can spend the last message on a nearly-empty IP.
# Kept for capacity diagnostics only; the selector no longer uses it.
egress_real_prompt_stats() {
  local db="${OPENCODE_DB:-$HOME/.local/share/opencode/opencode.db}" row avg="" max="" n="0"
  if [ -s "$db" ] && command -v sqlite3 >/dev/null 2>&1; then
    row=$(sqlite3 -separator ' ' "$db" \
      "select cast(avg(x) as int), max(x), count(*) from (
         select coalesce(json_extract(data,'\$.tokens.input'),0)
              + coalesce(json_extract(data,'\$.tokens.cache.read'),0)
              + coalesce(json_extract(data,'\$.tokens.cache.write'),0) x
           from session_message
          where type='assistant' and json_extract(data,'\$.tokens') is not null
            and json_extract(data,'\$.error.type') is null
            and time_created > (strftime('%s','now')-86400)*1000);" 2>/dev/null | head -1)
    read -r avg max n <<< "$row"
  fi
  if [ -n "${avg:-}" ] && [ "${n:-0}" -gt 0 ] 2>/dev/null; then
    printf 'avg=%s max=%s n=%s' "$avg" "$max" "$n"
  else
    printf 'unknown'
  fi
}

egress_bl_init() {
  mkdir -p "$EGRESS_STATE_DIR"
  [ "$EGRESS_BLACKLIST_ENABLED" = "1" ] || return 0
  mkdir -p "$(dirname "$EGRESS_BLACKLIST")"
  if [ ! -s "$EGRESS_BLACKLIST" ]; then
    printf '%s\n' '{"version":1,"entries":{}}' > "$EGRESS_BLACKLIST"
  fi
  chmod 600 "$EGRESS_BLACKLIST" 2>/dev/null || true
}

egress_bl_prune() {
  local now tmp
  [ "$EGRESS_BLACKLIST_ENABLED" = "1" ] || return 0
  now=$(egress_now)
  [ -s "$EGRESS_BLACKLIST" ] || return 0
  tmp=$(mktemp "${EGRESS_BLACKLIST}.XXXXXX") || return 0
  if jq --argjson now "$now" \
       '.entries |= with_entries(select((.value.until // 0) > $now))' \
       "$EGRESS_BLACKLIST" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$EGRESS_BLACKLIST"
    chmod 600 "$EGRESS_BLACKLIST" 2>/dev/null || true
  else
    rm -f "$tmp"
  fi
}

# egress_bl_has <key>
egress_bl_has() {
  local key="$1" now
  [ "$EGRESS_BLACKLIST_ENABLED" = "1" ] || return 1
  now=$(egress_now)
  jq -e --arg k "$key" --argjson now "$now" \
    '(.entries[$k].until // 0) > $now' "$EGRESS_BLACKLIST" >/dev/null 2>&1
}

# R3173（运营者：「从上游获取出口proxyip时，随机选择的220出口应该选择没有进黑名单的」）：
# 一次性导出当前仍有效的黑名单键（每行一个），供上游 220 抽样**之前**过滤。
# 不能在抽样之后才靠 select-proxy.sh 的 egress_bl_has 跳过：那样黑名单条目会
# 白占 220 个名额，池子里真正可用的新鲜出口反而被挤掉。jq 缺失/文件损坏时
# 退回空集合（不误删候选），与 egress_bl_has 的 fail-open 语义一致。
egress_bl_active_keys() {
  local out="$1"
  : > "$out"
  [ "$EGRESS_BLACKLIST_ENABLED" = "1" ] || return 0
  [ -s "$EGRESS_BLACKLIST" ] || return 0
  if ! jq -r --argjson now "$(egress_now)" \
       '.entries | to_entries[] | select((.value.until // 0) > $now) | .key' \
       "$EGRESS_BLACKLIST" > "$out" 2>/dev/null; then
    : > "$out"
  fi
}

# egress_filter_blacklisted_relays <keys-file>
# 从 stdin 读 host:port，丢弃两类黑名单行：
#   1. entry 键 relay:<host:port> —— 该候选自身失败过；
#   2. 裸 IP 键 —— R3154 的出口级黑名单（quota/429/403 等）；proxyip 上游
#      列表给的就是代理出口 IP:PORT，已进黑名单的出口不该占 220 抽样名额。
# 轮换型 relay 的真实出口仍要预检后才能确认，提交前由
# select-proxy.sh / egress-rotate.sh 的 egress_bl_has_egress 再拦一次（R3154）。
# 本过滤只负责「随机抽的 220 条本身不带黑名单条目」。
egress_filter_blacklisted_relays() {
  local keys="$1"
  if [ ! -s "$keys" ]; then
    cat
    return 0
  fi
  awk 'NR == FNR { bl[$0] = 1; next }
       {
         host = $0
         sub(/:.*/, "", host)
         if ("relay:" $0 in bl) next
         if (host in bl) next
         print
       }' "$keys" -
}

# egress_bl_egress_key <observed-egress-ip>
# Normalize an observed exit into the key used for exit-scoped blacklisting:
# IPv4 stays exact; IPv6 is reduced to EGRESS_BLACKLIST_IPV6_PREFIX (default
# /24) so a provider that rotates the low bits of one allocation cannot keep
# returning fresh-looking exits from the same banned range.
egress_bl_egress_key() {
  local ip="$1" prefix="${EGRESS_BLACKLIST_IPV6_PREFIX:-24}"
  [ -n "$ip" ] && [ "$ip" != "unknown" ] || return 1
  ip="${ip#[}"; ip="${ip%]}"; ip="${ip%%\%*}"
  case "$ip" in
    *:*) ;;
    *.*) printf '%s\n' "$ip"; return 0 ;;
    *) return 1 ;;
  esac
  case "$prefix" in ''|*[!0-9]*) prefix=24 ;; esac
  [ "$prefix" -ge 1 ] 2>/dev/null && [ "$prefix" -le 128 ] 2>/dev/null || prefix=24
  if command -v python3 >/dev/null 2>&1; then
    python3 -c '
import ipaddress, sys
try:
    addr = ipaddress.ip_address(sys.argv[1])
    if addr.version == 6 and addr.ipv4_mapped is not None:
        addr = addr.ipv4_mapped
    if addr.version == 4:
        print(addr)
    else:
        print(ipaddress.ip_network("%s/%s" % (addr, sys.argv[2]), strict=False))
except Exception:
    sys.exit(1)
' "$ip" "$prefix"
  else
    # No prefix calculator available: keeping the exact exit is still better
    # than not checking the exit at all, but it loses the /24 aggregation.
    printf '%s\n' "$ip"
  fi
}

# R3161（D8）：relay/http 的稳定出口若等于 runner 自己的直连 IP，切过去并不能
# 换到新的额度桶；egress-watch.sh 的启动/运行中复测会把它判成 silent direct 并
# 立即停轮。选择与热切换都必须在提交前跳过该候选，不能把已知会被复测拒绝的
# 路径写进状态。unknown/空值不构成“相同”证据，仍交给 watcher 实测。
egress_exit_equals_direct() {
  local egress="$1" direct="$2"
  [ -n "$egress" ] && [ -n "$direct" ] || return 1
  [ "$egress" != "unknown" ] && [ "$direct" != "unknown" ] || return 1
  [ "$egress" = "$direct" ]
}

# egress_bl_has_egress <observed-egress-ip>
egress_bl_has_egress() {
  local key
  key=$(egress_bl_egress_key "$1" 2>/dev/null) || return 1
  [ -n "$key" ] || return 1
  egress_bl_has "$key"
}

# egress_bl_reason_is_exit_scoped <reason>
# Only failures that belong to the exit identity are safe to ban for every
# candidate that reaches the same IP. A transport/probe failure belongs to the
# relay entry, not to the IP it happened to hit; banning the exit there could
# remove unrelated healthy relays.
egress_bl_reason_is_exit_scoped() {
  case "$1" in
    *quota*|*429*|*body_error*|*provider-auth*|*http_403*) return 0 ;;
    *) return 1 ;;
  esac
}

# egress_bl_add <key> <egress> <reason> <ttl-seconds>
# Always records the candidate key. Exit-scoped reasons also record the
# normalized exit key in the same atomic update, so another relay (or another
# address inside the same IPv6 prefix) is skipped after its probe.
egress_bl_add() {
  local key="$1" egress="$2" reason="$3" ttl="${4:-21600}" until at tmp ekey=""
  [ "$EGRESS_BLACKLIST_ENABLED" = "1" ] || return 0
  until=$(( $(egress_now) + ttl ))
  at=$(egress_iso)
  if egress_bl_reason_is_exit_scoped "$reason"; then
    ekey=$(egress_bl_egress_key "$egress" 2>/dev/null || true)
  fi
  tmp=$(mktemp "${EGRESS_BLACKLIST}.XXXXXX") || return 1
  if jq --arg k "$key" --arg ek "$ekey" --arg e "$egress" --arg r "$reason" \
        --argjson u "$until" --arg at "$at" \
        'def bump($x): .entries[$x] = ((.entries[$x] // {}) + {
           egress:$e, reason:$r, until:$u, at:$at,
           strikes:(((.entries[$x].strikes // 0) + 1))
         });
         bump($k)
         | if $ek != "" and $ek != $k then bump($ek) else . end' \
        "$EGRESS_BLACKLIST" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$EGRESS_BLACKLIST"
    chmod 600 "$EGRESS_BLACKLIST" 2>/dev/null || true
  else
    rm -f "$tmp"
    return 1
  fi
}

egress_bl_del() {
  local key="$1" tmp
  [ "$EGRESS_BLACKLIST_ENABLED" = "1" ] || return 0
  tmp=$(mktemp "${EGRESS_BLACKLIST}.XXXXXX") || return 0
  if jq --arg k "$key" 'del(.entries[$k])' "$EGRESS_BLACKLIST" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$EGRESS_BLACKLIST"
    chmod 600 "$EGRESS_BLACKLIST" 2>/dev/null || true
  else
    rm -f "$tmp"
  fi
}

# ---- run-scoped "do not re-probe" list (R3557) ---------------------------
# 热切换耗时 2m+ 的主因：出口轮换的 relay、出口等于直连的 relay、出口命中
# 黑名单/quota 的 relay 只能“先花一次真实预检”才知道出口 IP，而旧实现只
# `continue`，下一轮又重花一次。这里把它们记进 RUNNER_TEMP 下的跳过表，同一
# CI run 内后续轮换零成本跳过；新 run（新 RUNNER_TEMP）自然清空，不影响持久
# 黑名单。
UNSTABLE_BLOCKED_FILE="$EGRESS_STATE_DIR/unstable-blocked.txt"
unstable_blocked() { grep -Fxq "$1" "$UNSTABLE_BLOCKED_FILE" 2>/dev/null; }
unstable_block_add() {
  [ -n "${1:-}" ] || return 0
  unstable_blocked "$1" && return 0
  mkdir -p "$EGRESS_STATE_DIR" 2>/dev/null || true
  printf '%s\n' "$1" >> "$UNSTABLE_BLOCKED_FILE"
}

# ---- hot-switch batch probing + next-rotation priority (R3558) -----------
# 运营者：「做并发 3 个；如果不止一个可用，剩余的就放到下一轮优先列表，下一轮
# 优先检查这个」。热切换用 zengate 真实 200，而 zengate 探测代理只有一个
# upstream/epoch，并发会串号——所以并发靠 3 个独立 slot（各自 PROBE_DIR+端口）。
# 一批里第一个可用候选被选中，其余可用候选写进下一轮优先表；下一轮先检查它们。
EGRESS_ROTATE_PARALLEL="${EGRESS_ROTATE_PARALLEL:-3}"
case "$EGRESS_ROTATE_PARALLEL" in ''|*[!0-9]*) EGRESS_ROTATE_PARALLEL=3 ;; esac
[ "$EGRESS_ROTATE_PARALLEL" -ge 1 ] 2>/dev/null || EGRESS_ROTATE_PARALLEL=1
[ "$EGRESS_ROTATE_PARALLEL" -le 8 ] 2>/dev/null || EGRESS_ROTATE_PARALLEL=8

ROTATE_PRIORITY_FILE="${ROTATE_PRIORITY_FILE:-$EGRESS_STATE_DIR/rotate-priority.txt}"
EGRESS_ROTATE_PRIORITY_MAX="${EGRESS_ROTATE_PRIORITY_MAX:-20}"
case "$EGRESS_ROTATE_PRIORITY_MAX" in ''|*[!0-9]*) EGRESS_ROTATE_PRIORITY_MAX=20 ;; esac

egress_priority_init() {
  mkdir -p "$EGRESS_STATE_DIR" 2>/dev/null || true
  [ -f "$ROTATE_PRIORITY_FILE" ] || : > "$ROTATE_PRIORITY_FILE" 2>/dev/null || true
}

# egress_prioritize_candidates <candidates-file> <priority-file> <direct-ip>
# 输出重排后的候选行：优先表里仍存在的候选（按优先表顺序、去重）在前，其余保持
# 原顺序。优先表一行一个 key（`relay:host:port` / `http:...` / `direct:<ip>`）。
egress_prioritize_candidates() {
  local cand="$1" prio="$2" direct_ip="${3:-unknown}"
  [ -f "$cand" ] || return 0
  local -A line_of=()
  local -a order=()
  local kind target source key
  while IFS=$'\t' read -r kind target source; do
    [ -n "${kind:-}" ] || continue
    case "$kind" in
      direct) key="direct:$direct_ip" ;;
      relay)  key="relay:$target" ;;
      http)   key="http:$target" ;;
      *) continue ;;
    esac
    [ -n "${line_of[$key]:-}" ] && continue
    line_of[$key]=$(printf '%s\t%s\t%s' "$kind" "$target" "$source")
    order+=("$key")
  done < "$cand"
  local -A emitted=()
  if [ -f "$prio" ]; then
    while IFS= read -r key; do
      [ -n "$key" ] || continue
      [ -n "${emitted[$key]:-}" ] && continue
      [ -n "${line_of[$key]:-}" ] || continue
      printf '%s\n' "${line_of[$key]}"
      emitted[$key]=1
    done < "$prio"
  fi
  for key in "${order[@]}"; do
    [ -n "${emitted[$key]:-}" ] && continue
    printf '%s\n' "${line_of[$key]}"
    emitted[$key]=1
  done
}

# egress_priority_write <priority-file> <key...>
# 新一批可用候选在前，旧优先表去重补后，最多 EGRESS_ROTATE_PRIORITY_MAX 条。
# 原子写；写失败返回 1（只丢「下一轮优先」能力，不影响本次选择）。
egress_priority_write() {
  local out="$1"; shift
  local tmp cap
  mkdir -p "$(dirname "$out")" 2>/dev/null || true
  tmp=$(mktemp "${out}.XXXXXX") || return 1
  local -A seen=()
  local k n=0
  {
    for k in "$@"; do
      [ -n "$k" ] || continue
      [ -n "${seen[$k]:-}" ] && continue
      seen[$k]=1; printf '%s\n' "$k"; n=$((n + 1))
      [ "$n" -ge "$EGRESS_ROTATE_PRIORITY_MAX" ] && break
    done
    if [ "$n" -lt "$EGRESS_ROTATE_PRIORITY_MAX" ] && [ -f "$out" ]; then
      while IFS= read -r k; do
        [ -n "$k" ] || continue
        [ -n "${seen[$k]:-}" ] && continue
        seen[$k]=1; printf '%s\n' "$k"; n=$((n + 1))
        [ "$n" -ge "$EGRESS_ROTATE_PRIORITY_MAX" ] && break
      done < "$out"
    fi
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  cap=$(head -n "$EGRESS_ROTATE_PRIORITY_MAX" "$tmp" 2>/dev/null || true)
  printf '%s\n' "$cap" > "$tmp" 2>/dev/null || true
  mv "$tmp" "$out" 2>/dev/null || { rm -f "$tmp"; return 1; }
  chmod 600 "$out" 2>/dev/null || true
}

# egress_priority_drop <priority-file> <key>
egress_priority_drop() {
  local out="$1" key="$2" tmp
  [ -f "$out" ] || return 0
  grep -Fxq "$key" "$out" 2>/dev/null || return 0
  tmp=$(mktemp "${out}.XXXXXX") || return 0
  grep -vxF "$key" "$out" > "$tmp" 2>/dev/null || true
  mv "$tmp" "$out" 2>/dev/null || rm -f "$tmp"
}

# ---- successful-egress usage history -------------------------------------
# The failure blacklist is not enough to guarantee a fresh quota bucket: a
# relay can pass a tiny preflight, then the real (large-context) session sends
# a much larger request and hits the remainder of that IP's free budget. Keep a
# separate, longer-lived history of relays/IPs we actually selected so a new
# run prefers an unused egress.
egress_usage_init() {
  mkdir -p "$(dirname "$EGRESS_USAGE")"
  if [ ! -s "$EGRESS_USAGE" ]; then
    printf '%s\n' '{"version":1,"entries":{}}' > "$EGRESS_USAGE"
  fi
  chmod 600 "$EGRESS_USAGE" 2>/dev/null || true
}

egress_usage_prune() {
  local now tmp
  now=$(egress_now)
  [ -s "$EGRESS_USAGE" ] || return 0
  tmp=$(mktemp "${EGRESS_USAGE}.XXXXXX") || return 0
  if jq --argjson now "$now" --argjson win "$EGRESS_REUSE_WINDOW" \
       '.entries |= with_entries(select((.value.last_used // 0) > ($now - $win)))' \
       "$EGRESS_USAGE" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$EGRESS_USAGE"
    chmod 600 "$EGRESS_USAGE" 2>/dev/null || true
  else
    rm -f "$tmp"
  fi
}

# egress_usage_has_key <candidate-key>
egress_usage_has_key() {
  local key="$1" now
  now=$(egress_now)
  jq -e --arg k "$key" --argjson now "$now" --argjson win "$EGRESS_REUSE_WINDOW" \
    '(.entries[$k].last_used // 0) > ($now - $win)' "$EGRESS_USAGE" >/dev/null 2>&1
}

# egress_usage_has_ip <observed-egress-ip>
egress_usage_has_ip() {
  local ip="$1" now
  [ -n "$ip" ] && [ "$ip" != "unknown" ] || return 1
  now=$(egress_now)
  jq -e --arg ip "$ip" --argjson now "$now" --argjson win "$EGRESS_REUSE_WINDOW" \
    '[.entries[] | select(.egress == $ip and (.last_used // 0) > ($now - $win))] | length > 0' \
    "$EGRESS_USAGE" >/dev/null 2>&1
}

# egress_usage_add <candidate-key> <observed-egress-ip> <source>
egress_usage_add() {
  local key="$1" egress="$2" source="$3" now at tmp
  now=$(egress_now)
  at=$(egress_iso)
  tmp=$(mktemp "${EGRESS_USAGE}.XXXXXX") || return 1
  if jq --arg k "$key" --arg e "$egress" --arg s "$source" \
        --argjson now "$now" --arg at "$at" \
        '.entries[$k] = {egress:$e, source:$s, last_used:$now, at:$at}' \
        "$EGRESS_USAGE" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$EGRESS_USAGE"
    chmod 600 "$EGRESS_USAGE" 2>/dev/null || true
  else
    rm -f "$tmp"
    return 1
  fi
}

# Seed the previous run's selected relay into the history on first deployment
# (the usage file did not exist before R2565). Do not seed if the state is old.
egress_usage_seed_previous() {
  local up picked picked_epoch egress
  [ -s "$EGRESS_STATE_FILE" ] || return 0
  up=$(jq -r '.upstream // ""' "$EGRESS_STATE_FILE" 2>/dev/null || true)
  case "$up" in
    relay:*|http:*) ;;
    *) return 0 ;;
  esac
  picked=$(jq -r '.picked_at // ""' "$EGRESS_STATE_FILE" 2>/dev/null || true)
  [ -n "$picked" ] || return 0
  picked_epoch=$(date -u -d "$picked" +%s 2>/dev/null || echo 0)
  [ "$picked_epoch" -gt 0 ] || return 0
  [ $(( $(egress_now) - picked_epoch )) -le "$EGRESS_REUSE_WINDOW" ] || return 0
  egress=$(jq -r '.egress_ip // ""' "$EGRESS_STATE_FILE" 2>/dev/null || true)
  egress_usage_add "$up" "$egress" "previous-run" || true
}

egress_epoch_bump() {
  local e
  e=$(cat "$EGRESS_EPOCH_FILE" 2>/dev/null || echo 0)
  echo $((e + 1)) > "$EGRESS_EPOCH_FILE"
}

# egress_write_upstream <direct|relay:ip:port|http:host:port>
# The proxy reads this file on every CONNECT. Write atomically so it can never
# observe a partially written value (which would be an invalid upstream and,
# before R2567, silently fell back to direct).
egress_write_upstream() {
  local tmp="$EGRESS_UPSTREAM_FILE.tmp.$$"
  printf '%s\n' "$1" > "$tmp" || return 1
  mv -f "$tmp" "$EGRESS_UPSTREAM_FILE" || { rm -f "$tmp"; return 1; }
  egress_epoch_bump
}

# egress_write_state <kind> <upstream> <egress_ip> <source> <direct_ip> [preflight_mode]
# preflight_mode is diagnostic: "path" means the selection made no quota claim
# (zero inference messages), "zengate" means a real probe 200 was observed.
egress_write_state() {
  local kind="$1" upstream="$2" egress="$3" source="$4" direct="$5" mode="${6:-unknown}"
  local dir tmp
  dir="$(dirname "$EGRESS_STATE_FILE")"
  # R2575 (D8): a failed write used to leave an empty/partial exit-proxy.json
  # while the caller carried on. Write atomically and let the caller fail
  # closed: no state file means no egress proof for the next step.
  mkdir -p "$dir" || return 1
  tmp="$EGRESS_STATE_FILE.tmp.$$"
  jq -n \
    --arg proxy "127.0.0.1:${EGRESS_LOCAL_PORT}" \
    --arg scheme "http" \
    --arg upstream "$upstream" \
    --arg kind "$kind" \
    --arg egress "$egress" \
    --arg direct "$direct" \
    --arg source "$source" \
    --arg mode "$mode" \
    --arg at "$(egress_iso)" \
    '{proxy:$proxy, scheme:$scheme, upstream:$upstream, kind:$kind,
      egress_ip:$egress, direct_ip:$direct, latency_s:"",
      source:$source, preflight_mode:$mode, picked_at:$at}' > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$EGRESS_STATE_FILE" || { rm -f "$tmp"; return 1; }
  chmod 600 "$EGRESS_STATE_FILE" 2>/dev/null || true
  return 0
}

# egress_trace_relay <ip:port> [timeout]
# `--connect-to` keeps TLS SNI/Host = opencode.ai while the TCP connection goes
# to the relay, exactly like the real inference traffic.
egress_trace_relay() {
  local hp="$1" tmo="${2:-10}" ip port
  ip=${hp%:*}; port=${hp##*:}
  curl -sS -m "$tmo" --noproxy '*' --connect-to "opencode.ai:443:$ip:$port" \
    "$EGRESS_TRACE_URL" 2>/dev/null \
    | awk -F= '/^ip=/{print $2; exit}'
}

# egress_trace_http <host:port> [timeout]
egress_trace_http() {
  local hp="$1" tmo="${2:-10}"
  curl -sS -m "$tmo" -x "http://$hp" \
    "$EGRESS_TRACE_URL" 2>/dev/null \
    | awk -F= '/^ip=/{print $2; exit}'
}

# egress_trace_direct [timeout]
egress_trace_direct() {
  curl -sS -m "${1:-10}" --noproxy '*' \
    "$EGRESS_TRACE_URL" 2>/dev/null \
    | awk -F= '/^ip=/{print $2; exit}'
}

# R2551（运营者：zengate 显示 200 后仍 429，会不会没走代理出口？）：
# 部分 relay 每次 CONNECT 会从不同出口 IP 出去（实测 58.27.117.24 在
# 210.19.219.99 与入口 IP 之间轮换，10 次 trace 为 4/6）。preflight 只验证
# 它那一次连接所用的 IP；真实会话的下一条连接可能换成另一个已 quota 的 IP，
# 于是出现“zengate 200 后仍 429”，错误卡显示的 egress 也会指错 IP。
# 选择/轮换在 preflight 成功后必须再 trace samples 次，全部一致才接受，并把
# 该稳定 IP 写入状态。退出码 0 + stdout=稳定 IP；1=不可达或 IP 轮换。
# 观测序列放在 EGRESS_TRACE_SEEN（调用方不要用 $(...) 包裹，否则丢失）。
EGRESS_TRACE_SEEN=""
# 把逗号分隔的观测序列归并：所有样本都必须可达，且只有一个唯一 IP 才算稳定。
# R3141（D8）：旧实现先过滤 `unreachable`，7/8 个 CONNECT 失败、只有 1 个样本
# 返回 IP 时仍判稳定；selector 会接受一个实际几乎不可用的 relay，真实回合连续
# transport 失败后停轮。任一 `unreachable` 都必须失败（由调用方归因为 transport）。
egress_trace_stable_from() {
  local vals="$1" uniq
  case ",$vals," in
    *,unreachable,*) return 1 ;;
  esac
  uniq=$(printf '%s\n' "$vals" | tr ',' '\n' | grep -v '^$' | sort -u)
  [ -n "$uniq" ] || return 1
  [ "$(printf '%s\n' "$uniq" | wc -l)" -eq 1 ] || return 1
  printf '%s\n' "$uniq"
}
egress_trace_stable() {
  local kind="$1" target="${2:-}" samples="${3:-8}" tmo="${EGRESS_TRACE_TIMEOUT:-6}"
  local i ip vals="" f tmpdir pids=() uniq
  EGRESS_TRACE_SEEN=""
  case "$kind" in
    direct)
      ip=$(egress_trace_direct "$tmo")
      [ -n "$ip" ] || { EGRESS_TRACE_SEEN="unreachable"; return 1; }
      EGRESS_TRACE_SEEN="$ip"
      printf '%s\n' "$ip"
      return 0
      ;;
    relay|http) ;;
    *) return 1 ;;
  esac
  # 并行采样：轮换型 relay 在同一次成功 preflight 后，仍可能在后续 CONNECT
  # 换 IP；顺序 3 次采样有约 28% 概率恰好全落在同一侧（实测 58.27.117.24
  # 4:6 轮换）。并行 8 个新连接能稳定暴露轮换（实测两个 IP 必现）。
  tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/egress-trace.XXXXXX") || return 1
  for i in $(seq 1 "$samples"); do
    (
      if [ "$kind" = "relay" ]; then
        egress_trace_relay "$target" "$tmo"
      else
        egress_trace_http "$target" "$tmo"
      fi
    ) > "$tmpdir/$i" 2>/dev/null &
    pids+=("$!")
  done
  for i in "${pids[@]}"; do wait "$i" 2>/dev/null || true; done
  for f in "$tmpdir"/*; do
    ip=$(cat "$f" 2>/dev/null || true)
    if [ -z "$ip" ]; then
      vals="${vals:+$vals,}unreachable"
    else
      vals="${vals:+$vals,}$ip"
    fi
  done
  rm -rf "$tmpdir"
  EGRESS_TRACE_SEEN="$vals"
  uniq=$(egress_trace_stable_from "$vals") || return 1
  printf '%s\n' "$uniq"
}

# egress_candidate_ip <direct|relay|http> <target>
# Best-effort observed exit IP for a candidate. Used for diagnostics and for
# recording what an unavailable entry actually pointed at.
egress_candidate_ip() {
  local kind="$1" target="${2:-}"
  case "$kind" in
    direct) egress_trace_direct ;;
    relay)  egress_trace_relay "$target" ;;
    http)   egress_trace_http "$target" ;;
  esac
}

# egress_auth_probe_code [kind] [target] [timeout]
# HTTP status of the auth/edge-block confirmation probe (empty on network
# failure). Kinds:
#   local  (default) same local proxy the host uses (watcher confirmation);
#   direct the runner's own egress;
#   relay  candidate relay via `--connect-to` (same SNI/Host as real turns);
#   http   candidate HTTP proxy.
# The URL/method/body are overridable so tests can point them at a local stub.
egress_auth_probe_code() {
  local kind="${1:-local}" target="${2:-}" tmo="${3:-${EGRESS_AUTH_PROBE_TIMEOUT:-10}}" code=""
  case "$kind" in
    local)
      code=$(curl -sS -o /dev/null -w '%{http_code}' \
        --connect-timeout 5 -m "$tmo" --noproxy '' \
        -x "http://127.0.0.1:${EGRESS_LOCAL_PORT}" \
        -X "$EGRESS_AUTH_PROBE_METHOD" \
        -H 'content-type: application/json' \
        --data-binary "$EGRESS_AUTH_PROBE_BODY" \
        "$EGRESS_AUTH_PROBE_URL" 2>/dev/null) || true
      ;;
    direct)
      code=$(curl -sS -o /dev/null -w '%{http_code}' \
        --connect-timeout 5 -m "$tmo" --noproxy '*' \
        -X "$EGRESS_AUTH_PROBE_METHOD" \
        -H 'content-type: application/json' \
        --data-binary "$EGRESS_AUTH_PROBE_BODY" \
        "$EGRESS_AUTH_PROBE_URL" 2>/dev/null) || true
      ;;
    relay)
      [ -n "$target" ] || { printf '000'; return 0; }
      code=$(curl -sS -o /dev/null -w '%{http_code}' \
        --connect-timeout 5 -m "$tmo" --noproxy '*' \
        --connect-to "opencode.ai:443:${target%:*}:${target##*:}" \
        -X "$EGRESS_AUTH_PROBE_METHOD" \
        -H 'content-type: application/json' \
        --data-binary "$EGRESS_AUTH_PROBE_BODY" \
        "$EGRESS_AUTH_PROBE_URL" 2>/dev/null) || true
      ;;
    http)
      [ -n "$target" ] || { printf '000'; return 0; }
      code=$(curl -sS -o /dev/null -w '%{http_code}' \
        --connect-timeout 5 -m "$tmo" --noproxy '' \
        -x "http://$target" \
        -X "$EGRESS_AUTH_PROBE_METHOD" \
        -H 'content-type: application/json' \
        --data-binary "$EGRESS_AUTH_PROBE_BODY" \
        "$EGRESS_AUTH_PROBE_URL" 2>/dev/null) || true
      ;;
    *) printf '000'; return 0 ;;
  esac
  printf '%s' "$code"
}

# egress_auth_probe_verdict <code>
# Only a live 403 proves the exit itself is edge-blocked. 400 is the healthy
# zero-message answer, 200/404/empty mean "not confirmed" (e.g. a stale 403
# repainted in the TUI), so they keep the current egress.
egress_auth_probe_verdict() {
  case "${1:-}" in
    403) printf 'blocked' ;;
    *)   printf 'not-confirmed' ;;
  esac
}

# egress_edge_probe_verdict <code>
# Selection-time wording: a 403 means "this candidate must not be selected".
egress_edge_probe_verdict() {
  case "${1:-}" in
    403) printf 'blocked' ;;
    *)   printf 'ok' ;;
  esac
}

# egress_auth_db_recent_403 <db> <since-ms> [limit]
# Count (bounded by <limit>) of REAL provider.auth 403 messages created at or
# after <since-ms>. The session DB row keeps the original event timestamp, so a
# TUI repaint of an older 403 card cannot match (R3074's stale-screen trap).
# Prints 0 when the DB or sqlite3 is unavailable; never fails the caller.
egress_auth_db_recent_403() {
  local db="$1" since="${2:-0}" limit="${3:-1}" out=""
  # Fail closed: malformed bounds must never widen the query into "everything".
  case "$since" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
  case "$limit" in ''|*[!0-9]*|0) printf '0'; return 0 ;; esac
  [ -f "$db" ] || { printf '0'; return 0; }
  command -v sqlite3 >/dev/null 2>&1 || { printf '0'; return 0; }
  out=$(sqlite3 -readonly "$db" \
    "select count(*) from (select 1 from session_message where time_created >= $since and data like '%\"type\":\"provider.auth\"%' and data like '%\"status\":403%' limit $limit);" \
    2>/dev/null || true)
  case "$out" in ''|*[!0-9]*) out=0 ;; esac
  printf '%s' "$out"
}

# egress_auth_db_verdict <count> <min>
# Pure decision: a fresh real 403 row proves the exit is blocked even when the
# live probe is inconclusive (path-scoped rule or a probe-specific blind spot).
egress_auth_db_verdict() {
  local count="${1:-0}" min="${2:-1}"
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  case "$min" in ''|*[!0-9]*|0) min=1 ;; esac
  if [ "$count" -ge "$min" ]; then printf 'blocked'; else printf 'not-confirmed'; fi
}

# egress_auth_db_confirmed <db> <watch-started-epoch-s> [now] [window-s] [min]
# True when a real provider.auth 403 was created after BOTH the watcher start
# and the sliding window. The watcher-start floor is what makes this safe for a
# hot restart: a resume repaint of a 403 that predates this watcher can never
# match, while a fresh 403 emitted during this run does.
egress_auth_db_confirmed() {
  local db="$1" watch_started="${2:-0}" now="${3:-$(egress_now)}" window="${4:-300}" min="${5:-1}"
  local since floor count
  case "$watch_started" in ''|*[!0-9]*) watch_started=0 ;; esac
  case "$now" in ''|*[!0-9]*) now=$(egress_now) ;; esac
  case "$window" in ''|*[!0-9]*) window=300 ;; esac
  since=$(( watch_started * 1000 ))
  floor=$(( (now - window) * 1000 ))
  [ "$floor" -gt "$since" ] && since="$floor"
  count=$(egress_auth_db_recent_403 "$db" "$since" "$min")
  [ "$(egress_auth_db_verdict "$count" "$min")" = "blocked" ]
}

# egress_auth_status_from_line <line>
# Classify a provider failure line by its HTTP status. Returns 401 / 403 when
# recognizable, empty otherwise. Both shapes the host emits are covered:
#   - TUI card:   Provider request failed with HTTP 403 (POST https://...)
#   - structured: {"error":{"type":"provider.auth","status":403,...}}
# A 401 and a 403 mean opposite things for the egress (credential vs exit
# block), so classification lives in one pure function instead of duplicated
# patterns that can drift apart.
egress_auth_status_from_line() {
  local line="${1:-}"
  case "$line" in
    *"HTTP 401"*|*'"status":401'*|*'"status": 401'*) printf '401' ;;
    *"HTTP 403"*|*'"status":403'*|*'"status": 403'*) printf '403' ;;
    *) : ;;
  esac
}

# egress_pid_start_time <pid>
# Print the kernel start time of <pid> (field 22 of /proc/<pid>/stat), which is
# unique per incarnation: a recycled pid has a different value. Empty when the
# pid is empty/0/non-numeric, /proc is unavailable, or the field cannot be read,
# so callers stay fail-closed instead of killing a process they cannot identify.
# The comm field can contain spaces and parentheses, so cut through the LAST `)`;
# the remaining fields start at kernel field 3 (state), making starttime the 20th.
egress_pid_start_time() {
  local pid="${1:-}" stat rest
  case "$pid" in ''|0|*[!0-9]*) return 0 ;; esac
  stat=$(cat "/proc/$pid/stat" 2>/dev/null) || return 0
  rest=${stat##*\)}
  # shellcheck disable=SC2086  # intentional field split of the fixed-width tail
  set -- $rest
  printf '%s' "${20:-}"
}
