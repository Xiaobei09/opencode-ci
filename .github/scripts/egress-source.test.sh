#!/usr/bin/env bash
# R2896: hot-switch candidate source contract.
# candidates.tsv is written once by select-proxy.sh and read both by the initial
# pick and by egress-rotate.sh during an in-run hot switch. If the relay feed
# changes format (e.g. `IP:PORT#CC`) and the parser silently drops every row,
# hot switching degrades to direct-only with no error at all. Lock the wiring
# and the shipped parser with an offline fixture.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
LIB="$HERE/egress-lib.sh"
SEL="$HERE/select-proxy.sh"
ROT="$HERE/egress-rotate.sh"
WF="$ROOT/.github/workflows/iterate.yml"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

# 1) Wiring: CI sets the URL, the selector fetches that exact URL and appends
#    the parsed relays to the same candidate file the hot switch consumes.
grep -qE 'EGRESS_RELAY_DEFAULT_URL=.*zip\.cm\.edu\.kg/all\.txt' "$LIB"
ck "egress-lib: 默认候选入口指向 zip.cm.edu.kg/all.txt" $?
grep -qF "EGRESS_RELAY_URL: \${{ vars.EGRESS_RELAY_URL || '' }}" "$WF"
ck "workflow: 无仓库变量时留空，允许 TG 菜单偏好生效" $?
grep -qE '^[[:space:]]*EGRESS_RELAY_URL:' "$WF"
ck "workflow: EGRESS_RELAY_URL 可被仓库变量覆盖" $?
grep -qF 'egress_relay_url_from_pref()' "$LIB"
ck "egress-lib: 读取 /proxy source 偏好文件" $?
grep -qF '"$EGRESS_RELAY_URL"' "$SEL"
ck "select-proxy: 使用 EGRESS_RELAY_URL" $?
grep -qF -- "--noproxy '*'" "$SEL"
ck "select-proxy: 公共列表直连抓取（不经过本地 CONNECT 代理）" $?
grep -qF 'egress_append_relay_candidates "$EGRESS_STATE_DIR/relays.txt" "$EGRESS_CANDIDATES_FILE"' "$SEL"
ck "select-proxy: 解析结果写入 candidates.tsv" $?
grep -qF 'egress_shuffle_candidates_file "$EGRESS_CANDIDATES_FILE"' "$SEL"
ck "select-proxy: 候选队列乱序已接入" $?
grep -qF "EGRESS_CANDIDATE_SHUFFLE: \${{ vars.EGRESS_CANDIDATE_SHUFFLE || '1' }}" "$WF"
ck "workflow: 候选队列乱序默认开启，可被仓库变量关闭" $?
grep -qF "EGRESS_RELAY_SAMPLE_MODE: \${{ vars.EGRESS_RELAY_SAMPLE_MODE || 'full-random' }}" "$WF"
ck "R3163: workflow 默认全池均匀抽样，可被仓库变量覆盖" $?
grep -qF "EGRESS_RELAY_SAMPLE_SIZE: \${{ vars.EGRESS_RELAY_SAMPLE_SIZE || '220' }}" "$WF"
ck "R3163: workflow 抽样数量默认 220，可被仓库变量覆盖" $?
grep -qF 'done < <(egress_prioritize_candidates "$EGRESS_CANDIDATES_FILE"' "$ROT"
ck "egress-rotate: 热切换消费同一份 candidates.tsv" $?
grep -qF 'egress-source.test.sh' "$WF"
ck "workflow: 本门禁已接入 self-test" $?
grep -qF 'egress-rotate-batch.test.sh' "$WF"
ck "R3558: 并发轮换自测已接入 self-test" $?
grep -qF 'EGRESS_ROTATE_PARALLEL="${EGRESS_ROTATE_PARALLEL:-3}"' "$LIB"
ck "R3558: 热切换并发默认 3 且可覆盖" $?
grep -qF 'egress_priority_write "$ROTATE_PRIORITY_FILE" "${usable_keys[@]}"' "$ROT"
ck "R3558: 同批其余可用候选写入下一轮优先表" $?
ac=$(grep -c 'egress_priority_drop "$ROTATE_PRIORITY_FILE" "$key"' "$ROT" || true)
[ "$ac" -ge 1 ]
ck "R3558: 胜出者从下一轮优先表移除" $?

# R2949: the state file must record the engine that actually ran, not the
# requested mode. zengate start failures set PROBE_ENGINE=curl before selection;
# writing PREFLIGHT_MODE there makes the watcher misattribute curl diagnostics.
grep -qF 'PROBE_ENGINE=curl' "$SEL"
ck "select-proxy: zengate 启动失败时实际引擎回落 curl" $?
grep -qF 'egress_write_state "$SELECTED_KIND" "$SELECTED_UP" "$SELECTED_EGRESS" "$SELECTED_SOURCE" "${DIRECT_IP:-unknown}" "$PROBE_ENGINE"' "$SEL"
ck "select-proxy: 状态落盘写实际引擎 PROBE_ENGINE（非请求模式）" $?
grep -qF 'egress_write_state "$kind" "$up" "$egress" "$source" "$DIRECT_IP" "$PROBE_ENGINE"' "$ROT"
ck "egress-rotate: 状态落盘写实际引擎 PROBE_ENGINE" $?
# R3076（运营者：「检查一下热切换出口有没有200检查（依赖zengate）」）：
# path 预检对已耗尽额度的出口也返回 200，热切换必须默认用 zengate 真实 200。
grep -qF 'PROBE_ENGINE="${EGRESS_HOT_SWITCH_PREFLIGHT_MODE:-zengate}"' "$ROT"
ck "egress-rotate: 热切换默认 zengate 真实 200（不再默认 path）" $?
grep -qF 'EGRESS_HOT_SWITCH_PREFLIGHT_MODE: ${{ vars.EGRESS_HOT_SWITCH_PREFLIGHT_MODE || '\''zengate'\'' }}' "$WF"
ck "workflow: 热切换预检模式默认 zengate 可被仓库变量覆盖" $?
grep -qF 'refusing to hot-switch without a real 200 check' "$ROT"
ck "egress-rotate: zengate 不可用时 fail closed，不回落 path" $?
if grep -qF 'falling back to zero-message path preflight' "$ROT"; then
  ck "egress-rotate: 已移除 zengate 失败回退 path" 1
else
  ck "egress-rotate: 已移除 zengate 失败回退 path" 0
fi

# 2) Parse the real shipped function with an offline fixture: CRLF, #CC suffix,
#    surrounding spaces, duplicates, invalid rows. The new URL uses this exact
#    shape, so a regression here would silently empty the hot-switch pool.
TD=$(mktemp -d)
trap 'rm -rf "$TD"' EXIT
printf '1.2.3.4:443#TH\r\n5.6.7.8:8443#US\n1.2.3.4:443#TH\nbad-line\n  9.10.11.12:2053#CZ  \nnot-an-ip:443#XX\n' > "$TD/raw.txt"
: > "$TD/candidates.tsv"
HOME="$TD/home" EGRESS_STATE_DIR="$TD" EGRESS_RELAY_SAMPLE_MODE=head bash -c \
  '. "$1"; egress_append_relay_candidates "$2" "$3" 220' _ "$LIB" "$TD/raw.txt" "$TD/candidates.tsv"
ck "egress_append_relay_candidates: 可执行" $?
expect=$(printf 'relay\t1.2.3.4:443\tproxy-list\nrelay\t5.6.7.8:8443\tproxy-list\nrelay\t9.10.11.12:2053\tproxy-list')
actual=$(cat "$TD/candidates.tsv")
[ "$actual" = "$expect" ]; ck "parse: 去 #CC/CRLF/空格、去重、丢弃非法行" $?

# R3149 (operator: "修改出口候选队列为乱序"): the queue is shuffled in place.
# direct stays #1 (R2582); every relay is preserved; a fixed random source
# keeps the assertion deterministic instead of relying on chance.
TD_SH="$TD/shuffle"
mkdir -p "$TD_SH"
{
  printf 'relay\t10.0.0.1:443\tproxy-list\n'
  printf 'direct\t-\tdirect\n'
  for i in $(seq 2 41); do printf 'relay\t10.0.0.%s:443\tproxy-list\n' "$i"; done
} > "$TD_SH/candidates.tsv"
cp "$TD_SH/candidates.tsv" "$TD_SH/orig.tsv"
printf '0123456789%.0s' $(seq 1 256) > "$TD_SH/rand"
EGRESS_SHUFFLE_RANDOM_SOURCE="$TD_SH/rand" HOME="$TD/home" EGRESS_STATE_DIR="$TD_SH" \
  bash -c '. "$1"; egress_shuffle_candidates_file "$2"' _ "$LIB" "$TD_SH/candidates.tsv"
ck "R3149: egress_shuffle_candidates_file 可执行" $?
[ "$(head -1 "$TD_SH/candidates.tsv")" = $'direct\t-\tdirect' ]
ck "R3149: 乱序后 direct 仍在 #1" $?
[ "$(grep -v '^direct' "$TD_SH/candidates.tsv" | sort)" = "$(grep -v '^direct' "$TD_SH/orig.tsv" | sort)" ]
ck "R3149: 乱序保留全部候选（不丢行/不重复）" $?
[ "$(grep -v '^direct' "$TD_SH/candidates.tsv")" != "$(grep -v '^direct' "$TD_SH/orig.tsv")" ]
ck "R3149: relay 尾部顺序确实改变" $?
cp "$TD_SH/orig.tsv" "$TD_SH/candidates.tsv"
EGRESS_CANDIDATE_SHUFFLE=0 HOME="$TD/home" EGRESS_STATE_DIR="$TD_SH" \
  bash -c '. "$1"; egress_shuffle_candidates_file "$2"' _ "$LIB" "$TD_SH/candidates.tsv"
cmp -s "$TD_SH/orig.tsv" "$TD_SH/candidates.tsv"
ck "R3149: EGRESS_CANDIDATE_SHUFFLE=0 保留原顺序（诊断/夹具）" $?

# R3163（运营者：「全池均匀随机」）：候选必须从**全量**归一化池里均匀抽，
# 而不是只取列表头部。默认仍限 220 条以控制扫描预算；sample=0 保留全池，
# mode=head 仅为诊断保留旧行为。固定 random-source 让断言可复现。
TD_RAND="$TD/random"
mkdir -p "$TD_RAND"
{
  for i in $(seq 1 300); do
    printf '10.20.%s.%s:443#XX\n' "$((i / 256))" "$((i % 256))"
  done
} > "$TD_RAND/raw.txt"
printf '0123456789%.0s' $(seq 1 1024) > "$TD_RAND/rand"
pool_sorted=$(sed 's/#.*//' "$TD_RAND/raw.txt" | sort)
head25_src=$(sed 's/#.*//' "$TD_RAND/raw.txt" | head -n 25)
head25_sorted=$(printf '%s\n' "$head25_src" | sort)
rand_run() {
  local mode="$1" size="$2" out="$3"
  : > "$out"
  EGRESS_RELAY_SAMPLE_MODE="$mode" EGRESS_RELAY_SAMPLE_SIZE="$size" \
    EGRESS_SHUFFLE_RANDOM_SOURCE="$TD_RAND/rand" HOME="$TD/home" EGRESS_STATE_DIR="$TD_RAND" \
    bash -c '. "$1"; egress_append_relay_candidates "$2" "$3"' _ "$LIB" "$TD_RAND/raw.txt" "$out"
}
rand_run full-random 25 "$TD_RAND/sample25.tsv"
[ "$(wc -l < "$TD_RAND/sample25.tsv")" -eq 25 ]
ck "R3163: 全池抽样数量=25" $?
[ "$(grep -c '^relay' "$TD_RAND/sample25.tsv")" -eq 25 ]
ck "R3163: 抽样行格式仍为 relay<TAB>ip:port<TAB>source" $?
[ "$(cut -f2 "$TD_RAND/sample25.tsv" | sort -u | wc -l)" -eq 25 ]
ck "R3163: 抽样无重复" $?
[ -z "$(comm -23 <(cut -f2 "$TD_RAND/sample25.tsv" | sort) <(printf '%s\n' "$pool_sorted"))" ]
ck "R3163: 抽样全部来自全池" $?
if command -v shuf >/dev/null 2>&1; then
  [ "$(cut -f2 "$TD_RAND/sample25.tsv" | sort)" != "$head25_sorted" ]
  ck "R3163: 抽样不是列表头部（shuf 固定随机源）" $?
fi
rand_run head 25 "$TD_RAND/head25.tsv"
[ "$(cut -f2 "$TD_RAND/head25.tsv")" = "$head25_src" ]
ck "R3163: mode=head 保留旧头部行为（诊断）" $?
rand_run full-random 0 "$TD_RAND/all.tsv"
[ "$(wc -l < "$TD_RAND/all.tsv")" -eq 300 ]
ck "R3163: sample=0 保留全池 300 条" $?
[ "$(cut -f2 "$TD_RAND/all.tsv" | sort)" = "$pool_sorted" ]
ck "R3163: sample=0 全池集合不丢不重" $?
: > "$TD_RAND/default.tsv"
env -u EGRESS_RELAY_SAMPLE_MODE EGRESS_RELAY_SAMPLE_SIZE=25 \
  EGRESS_SHUFFLE_RANDOM_SOURCE="$TD_RAND/rand" HOME="$TD/home" EGRESS_STATE_DIR="$TD_RAND" \
  bash -c '. "$1"; egress_append_relay_candidates "$2" "$3"' _ "$LIB" "$TD_RAND/raw.txt" "$TD_RAND/default.tsv"
[ "$(cut -f2 "$TD_RAND/default.tsv" | sort)" != "$head25_sorted" ]
ck "R3163: 未设置 mode 时默认全池抽样" $?

# R3154（运营者：「黑名单是基于出口的吗？ipv6的黑名单要使用/24？」）：
# 失败单位是观测出口，而不是恰好到达它的 relay entry：多个 relay 可共用一个
# 出口，轮换型 relay 的 entry 不变而出口会变。保留 entry 键做预检前快速跳过，
# 同时在出口已知后检查出口键；IPv6 出口按 /24 归一（可用仓库变量收窄）。
grep -qF 'EGRESS_TRACE_URL="${EGRESS_TRACE_URL:-https://opencode.ai/cdn-cgi/trace}"' "$LIB"
ck "R3154: 出口探测使用 opencode.ai 的 Cloudflare trace 端点" $?
grep -qF 'egress_bl_has_egress "$stable_egress"' "$SEL"
ck "R3154: 初始选择按观测出口检查黑名单" $?
grep -qF 'egress_bl_has_egress "$stable_egress"' "$ROT"
ck "R3154: 热切换按观测出口检查黑名单" $?
grep -qF 'EGRESS_BLACKLIST_IPV6_PREFIX:-24' "$LIB"
ck "R3154: IPv6 出口黑名单默认 /24" $?
grep -qF "EGRESS_BLACKLIST_IPV6_PREFIX: \${{ vars.EGRESS_BLACKLIST_IPV6_PREFIX || '24' }}" "$WF"
ck "R3154: 仓库变量可覆盖 IPv6 黑名单前缀" $?

TD_BL="$TD/blacklist"
mkdir -p "$TD_BL" "$TD/blhome"
bl_run() {
  HOME="$TD/blhome" EGRESS_STATE_DIR="$TD_BL" EGRESS_BLACKLIST="$TD_BL/egress-blacklist.json" \
    bash -c '. "$1"; shift; "$@"' _ "$LIB" "$@"
}
bl_run_prefix() {
  local prefix="$1"; shift
  HOME="$TD/blhome" EGRESS_STATE_DIR="$TD_BL" EGRESS_BLACKLIST="$TD_BL/egress-blacklist.json" \
    EGRESS_BLACKLIST_IPV6_PREFIX="$prefix" \
    bash -c '. "$1"; shift; "$@"' _ "$LIB" "$@"
}
bl_run egress_bl_init
ck "R3154: 测试黑名单初始化" $?
bl_run egress_bl_add "relay:198.51.100.10:443" "203.0.113.9" "quota" 3600
ck "R3154: 记录 quota 失败" $?
bl_run egress_bl_has "relay:198.51.100.10:443"
ck "R3154: 原 entry 键仍保留（预检前快速跳过）" $?
bl_run egress_bl_has "203.0.113.9"
ck "R3154: IPv4 出口键确实落盘" $?
bl_run egress_bl_has_egress "203.0.113.9"
ck "R3154: 另一个 relay 到达同一 IPv4 出口会被命中" $?
if bl_run egress_bl_has_egress "203.0.113.10"; then
  ck "R3154: 不同 IPv4 出口不误伤" 1
else
  ck "R3154: 不同 IPv4 出口不误伤" 0
fi
bl_run egress_bl_add "relay:198.51.100.11:443" "2607:f130:0:140::bd1:9abf" "quota" 3600
bl_run egress_bl_has "2607:f100::/24"
ck "R3154: IPv6 出口键按 /24 落盘" $?
bl_run egress_bl_has_egress "2607:f130:0:196:216:3eff:fe00:1"
ck "R3154: 同一 /24 内的另一个 IPv6 出口被命中" $?
if bl_run egress_bl_has_egress "2607:f200::1"; then
  ck "R3154: 不同 IPv6 /24 不误伤" 1
else
  ck "R3154: 不同 IPv6 /24 不误伤" 0
fi
[ "$(bl_run_prefix 64 egress_bl_egress_key '2607:f130:0:140::bd1:9abf')" = "2607:f130:0:140::/64" ]
ck "R3154: EGRESS_BLACKLIST_IPV6_PREFIX 可收窄到 /64" $?
[ "$(bl_run egress_bl_egress_key '::ffff:203.0.113.9')" = "203.0.113.9" ]
ck "R3154: IPv4-mapped IPv6 归一到 IPv4" $?
bl_run egress_bl_add "relay:198.51.100.12:443" "198.18.0.9" "transport" 60
if bl_run egress_bl_has_egress "198.18.0.9"; then
  ck "R3154: transport 失败不按出口误伤其它 relay" 1
else
  ck "R3154: transport 失败不按出口误伤其它 relay" 0
fi
bl_run egress_bl_has "relay:198.51.100.12:443"
ck "R3154: 条目级 transport 失败仍按 entry 记账" $?

# R3173（运营者：「从上游获取出口proxyip时，随机选择的220出口应该选择没有进黑名单的」）：
# 黑名单必须在抽样**之前**生效；否则黑名单条目白占 220 个名额，真正可用的
# 新鲜出口被挤掉。这里用固定 random-source 让抽样可复现，并同时覆盖 entry
# 键、裸出口键、过期条目和 EGRESS_BLACKLIST_ENABLED=0 的降级路径。
grep -qF 'egress_bl_active_keys "$keys"' "$LIB"
ck "R3173: 抽样前导出有效黑名单键" $?
grep -qF 'egress_filter_blacklisted_relays "$keys" > "$tmp"' "$LIB"
ck "R3173: 归一化池先过滤黑名单" $?
grep -qF 'egress_sample_lines "$limit" < "$tmp"' "$LIB"
ck "R3173: 抽样读取过滤后池子（非原始列表）" $?

TD_R3173="$TD/r3173"
mkdir -p "$TD_R3173/home/.config/opencode" "$TD_R3173/state"
{
  for i in $(seq 1 300); do printf '10.30.%s.%s:443#XX\n' "$((i / 256))" "$((i % 256))"; done
} > "$TD_R3173/raw.txt"
printf '0123456789%.0s' $(seq 1 1024) > "$TD_R3173/rand"
r3173_run() {
  local mode="$1" size="$2" out="$3"
  : > "$out"
  HOME="$TD_R3173/home" EGRESS_STATE_DIR="$TD_R3173/state" \
    EGRESS_BLACKLIST="$TD_R3173/state/egress-blacklist.json" \
    EGRESS_RELAY_SAMPLE_MODE="$mode" EGRESS_RELAY_SAMPLE_SIZE="$size" \
    EGRESS_SHUFFLE_RANDOM_SOURCE="$TD_R3173/rand" \
    bash -c '. "$1"; egress_bl_init; egress_bl_prune; egress_append_relay_candidates "$2" "$3"' \
    _ "$LIB" "$TD_R3173/raw.txt" "$out"
}
r3173_bl() {
  HOME="$TD_R3173/home" EGRESS_STATE_DIR="$TD_R3173/state" \
    EGRESS_BLACKLIST="$TD_R3173/state/egress-blacklist.json" \
    bash -c '. "$1"; shift; "$@"' _ "$LIB" "$@"
}
r3173_bl egress_bl_init
# 1..20 只进 entry 键；21 进 entry 键并带出 22 这个裸出口键（R3154 出口级）。
for i in $(seq 1 20); do r3173_bl egress_bl_add "relay:10.30.0.$i:443" "" "unstable-egress" 3600; done
r3173_bl egress_bl_add "relay:10.30.0.21:443" "10.30.0.22" "quota" 3600
for i in $(seq 1 22); do printf '10.30.0.%s:443\n' "$i"; done > "$TD_R3173/bad.txt"
[ "$(wc -l < "$TD_R3173/bad.txt")" -eq 22 ]
ck "R3173: 测试夹具黑名单条目就绪" $?

r3173_run full-random 220 "$TD_R3173/sample.tsv"
[ "$(wc -l < "$TD_R3173/sample.tsv")" -eq 220 ]
ck "R3173: 随机 220 抽样数量仍为 220（黑名单不占名额）" $?
[ "$(cut -f2 "$TD_R3173/sample.tsv" | sort -u | wc -l)" -eq 220 ]
ck "R3173: 抽样无重复" $?
if cut -f2 "$TD_R3173/sample.tsv" | grep -qFxf "$TD_R3173/bad.txt"; then
  ck "R3173: 随机 220 不含黑名单条目（entry + 裸出口键）" 1
else
  ck "R3173: 随机 220 不含黑名单条目（entry + 裸出口键）" 0
fi
[ -z "$(comm -23 <(cut -f2 "$TD_R3173/sample.tsv" | sort) <(sed 's/#.*//' "$TD_R3173/raw.txt" | sort))" ]
ck "R3173: 抽样仍全部来自上游全池" $?

r3173_run head 5 "$TD_R3173/head.tsv"
[ "$(cut -f2 "$TD_R3173/head.tsv")" = "$(printf '10.30.0.23:443\n10.30.0.24:443\n10.30.0.25:443\n10.30.0.26:443\n10.30.0.27:443')" ]
ck "R3173: mode=head 同样跳过黑名单条目" $?

# 过期条目和关闭黑名单时必须保留旧行为，不能把候选池误删空。
r3173_bl egress_bl_add "relay:10.30.0.60:443" "10.30.0.60" "quota" -10
r3173_run full-random 0 "$TD_R3173/all.tsv"
if grep -qxF '10.30.0.60:443' <(cut -f2 "$TD_R3173/all.tsv"); then
  ck "R3173: 过期黑名单条目不误删" 0
else
  ck "R3173: 过期黑名单条目不误删" 1
fi
( export EGRESS_BLACKLIST_ENABLED=0; r3173_run full-random 0 "$TD_R3173/disabled.tsv" )
if cut -f2 "$TD_R3173/disabled.tsv" | grep -qFxf "$TD_R3173/bad.txt"; then
  ck "R3173: EGRESS_BLACKLIST_ENABLED=0 保留旧行为（诊断）" 0
else
  ck "R3173: EGRESS_BLACKLIST_ENABLED=0 保留旧行为（诊断）" 1
fi

# 3) R2897: the shell must use the SAME priority as the bridge's
#    effectiveRelaySource(): menu preference > repo variable > default.
#    A mismatch here would make the TG command look like it worked while the
#    next CI run silently kept fetching the old list.
mkdir -p "$TD/home/.config/opencode"
PREF="$TD/home/.config/opencode/egress-relay-source.json"
printf '{"url":"https://menu.example/list.txt"}\n' > "$PREF"
resolve_url() {
  HOME="$TD/home" EGRESS_RELAY_URL="${1:-}" bash -c '. "$1"; printf "%s" "$EGRESS_RELAY_URL"' _ "$LIB"
}
[ "$(resolve_url)" = "https://menu.example/list.txt" ]
ck "menu 偏好优先于默认值" $?
[ "$(resolve_url https://env.example/list.txt)" = "https://menu.example/list.txt" ]
ck "menu 偏好优先于仓库变量（与桥同口径）" $?
rm -f "$PREF"
[ "$(resolve_url https://env.example/list.txt)" = "https://env.example/list.txt" ]
ck "无偏好时仓库变量生效" $?
[ "$(resolve_url)" = "https://zip.cm.edu.kg/all.txt" ]
ck "无偏好/无变量时回落到运营者指定入口" $?

# R2949: bridge writes the preference under OPENCODE_CONFIG_DIR when set; the
# selector must read that exact path. A mismatch makes `/proxy source` look
# successful while the next CI run keeps fetching the old list.
mkdir -p "$TD/altcfg"
printf '{"url":"https://altcfg.example/list.txt"}\n' > "$TD/altcfg/egress-relay-source.json"
resolve_alt() {
  HOME="$TD/home" OPENCODE_CONFIG_DIR="$TD/altcfg" EGRESS_RELAY_URL="https://env.example/list.txt" \
    bash -c '. "$1"; printf "%s" "$EGRESS_RELAY_URL"' _ "$LIB"
}
[ "$(resolve_alt)" = "https://altcfg.example/list.txt" ]
ck "OPENCODE_CONFIG_DIR 覆盖时 selector 读桥写入的同一偏好文件" $?

# R2956（D8）：桥会 trim OPENCODE_CONFIG_DIR、空白值回退 HOME；selector 必须
# 解析出同一路径，否则菜单偏好静默失效（当前 workflow 未设该变量，属边界门禁）。
resolve_trimmed() {
  HOME="$TD/home" OPENCODE_CONFIG_DIR="  $TD/altcfg  " EGRESS_RELAY_URL="https://env.example/list.txt" \
    bash -c '. "$1"; printf "%s" "$EGRESS_RELAY_URL"' _ "$LIB"
}
[ "$(resolve_trimmed)" = "https://altcfg.example/list.txt" ]
ck "OPENCODE_CONFIG_DIR 带首尾空白时仍读桥的同一偏好文件" $?
printf '{"url":"https://menu.example/list.txt"}\n' > "$PREF"
resolve_blank() {
  HOME="$TD/home" OPENCODE_CONFIG_DIR="   " EGRESS_RELAY_URL="https://env.example/list.txt" \
    bash -c '. "$1"; printf "%s" "$EGRESS_RELAY_URL"' _ "$LIB"
}
[ "$(resolve_blank)" = "https://menu.example/list.txt" ]
ck "OPENCODE_CONFIG_DIR 全空白时回退 HOME 偏好目录" $?

# R2974（D8）：桥 relaySourceDir() 对 HOME 也做 trim、纯空白回退 /root；selector
# 若解析出不同目录，桥写 A、selector 读 B，菜单偏好静默失效。
resolve_trimmed_home() {
  HOME="  $TD/home  " OPENCODE_CONFIG_DIR= EGRESS_RELAY_URL="https://env.example/list.txt" \
    bash -c '. "$1"; printf "%s" "$EGRESS_RELAY_URL"' _ "$LIB"
}
[ "$(resolve_trimmed_home)" = "https://menu.example/list.txt" ]
ck "HOME 带首尾空白时仍读桥的同一偏好目录" $?

# R2975（D8）：桥 normalizeRelaySourceUrl() 拒绝超过 512 字节的 URL；selector
# 若不设上限，就会按桥已判为无效的 URL 抓取（两侧优先级分叉）。
python3 -c 'import json; print(json.dumps({"url": "https://menu.example/" + "a" * 600}))' > "$PREF"
[ "$(resolve_url https://env.example/list.txt)" = "https://env.example/list.txt" ]
ck "超长偏好 URL 被忽略（与桥 MAX_URL=512 同口径）" $?

# R3025（D8）：jq length 数 Unicode 码点、桥原 s.length 数 UTF-16 码元，
# 二者都和 selector 的字节口径不同。CJK/emoji 超长偏好必须同样被忽略。
python3 -c 'import json; print(json.dumps({"url": "https://menu.example/" + "中" * 200}))' > "$PREF"
[ "$(resolve_url https://env.example/list.txt)" = "https://env.example/list.txt" ]
ck "CJK 超长偏好 URL 被忽略（与桥 UTF-8 字节上限同口径）" $?
python3 -c 'import json; print(json.dumps({"url": "https://menu.example/" + "😀" * 150}))' > "$PREF"
[ "$(resolve_url https://env.example/list.txt)" = "https://env.example/list.txt" ]
ck "emoji 超长偏好 URL 被忽略（与桥 UTF-8 字节上限同口径）" $?

# R2980（D8）：jq -r 保留内嵌换行，grep -q 只要任一行命中就通过，整串原文
# 随后被当成单个 curl 参数；桥会拒。必须整串拒收，不能逐行匹配。
python3 -c 'import json; print(json.dumps({"url": "https://menu.example/list.txt\nhttps://evil.example/"}))' > "$PREF"
[ "$(resolve_url https://env.example/list.txt)" = "https://env.example/list.txt" ]
ck "内嵌换行偏好 URL 被忽略（整串拒空白）" $?

# R2981（D8）：桥原来只拒 \r\n\t，内嵌空格会被 new URL() 编码后照样认作 menu；
# shell 必须继续拒收两侧口径一致（桥侧判据由 egress-relay-source TS 用例锁定）。
python3 -c 'import json; print(json.dumps({"url": "https://menu.example/a b/list.txt"}))' > "$PREF"
[ "$(resolve_url https://env.example/list.txt)" = "https://env.example/list.txt" ]
ck "内嵌空格偏好 URL 被忽略（与桥同口径）" $?

# R2998（D2/D3）：桥 normalizeRelaySourceUrl() 整串拒
# [\u0000-\u0020\u007f] 且先 trim，env URL 同样校验。selector 只拒
# [[:space:]] 时，U+0001/U+001F/U+007F 会被接受，两侧优先级分叉。
for cp in 0001 0008 000e 001f 007f; do
  python3 -c 'import json,sys; print(json.dumps({"url": "https://menu.example/a" + chr(int(sys.argv[1],16)) + "b"}))' "$cp" > "$PREF"
  [ "$(resolve_url https://env.example/list.txt)" = "https://env.example/list.txt" ]
  ck "R2998: 偏好 URL 含 U+$cp 被忽略（与桥同口径）" $?
done
# R3041（D8）：TS 侧旧判据放行 Unicode 分隔符（NBSP/U+2000/U+3000 等），
# 菜单回「已改来源」但 jq 的 \s 与 selector 拒收，出口偏好静默失效。
# 桥侧判据由 egress-relay-source.test.ts 锁定；此处锁选择器继续整串拒绝。
for cp in 0085 00a0 1680 2000 200a 2028 2029 202f 205f 3000 feff; do
  python3 -c 'import json,sys; print(json.dumps({"url": "https://menu.example/a" + chr(int(sys.argv[1],16)) + "b"}))' "$cp" > "$PREF"
  [ "$(resolve_url https://env.example/list.txt)" = "https://env.example/list.txt" ]
  ck "R3041: 偏好 URL 含 U+$cp Unicode 空白被忽略（与桥同口径）" $?
done
# R3055（D8）：U+FEFF 是 JS trim() 会吞、jq `\s` 不认的码点。前缀 FEFF 在桥
# 侧被归一成合法菜单 URL，selector 若仍按原串拒收就会出现「显示已换源、实际
# 仍抓旧列表」。两侧都按原始串整串拒绝。
python3 -c 'import json; print(json.dumps({"url": "\ufeffhttps://menu.example/list.txt"}))' > "$PREF"
[ "$(resolve_url https://env.example/list.txt)" = "https://env.example/list.txt" ]
ck "R3055: 前缀 U+FEFF 偏好 URL 被忽略（与桥同口径）" $?
rm -f "$PREF"
[ "$(resolve_url $'https://env.example/a\uFEFFb')" = "https://zip.cm.edu.kg/all.txt" ]
ck "R3055: env URL 含 U+FEFF 被忽略（与桥同口径）" $?
python3 -c 'import json; print(json.dumps({"url": "  https://menu.example/list.txt  "}))' > "$PREF"
[ "$(resolve_url https://env.example/list.txt)" = "https://menu.example/list.txt" ]
ck "R2998: 偏好 URL 首尾空白按桥语义 trim 后生效" $?
rm -f "$PREF"
[ "$(resolve_url $'https://env.example/a\x01b')" = "https://zip.cm.edu.kg/all.txt" ]
ck "R2998: env URL 含控制字符被忽略（与桥同口径）" $?
[ "$(resolve_url '  https://env.example/list.txt  ')" = "https://env.example/list.txt" ]
ck "R2998: env URL 首尾空白 trim 后生效" $?

rm -f "$PREF"
grep -qF 'HOME="$(printf '"'"'%s'"'"' "${HOME:-}" | sed -E '"'"'s/^[[:space:]]+//; s/[[:space:]]+$//'"'"')"' "$LIB" \
  && grep -qF '[ -n "$HOME" ] || HOME=/root' "$LIB"
ck "egress-lib: HOME trim / 空白回退 /root 与桥同口径" $?
grep -qF '[ "$(LC_ALL=C printf '"'"'%s'"'"' "$url" | wc -c)" -le 512 ] || return 1' "$LIB"
ck "egress-lib: 偏好 URL 512 字节上限与桥 MAX_URL 同口径" $?
grep -qF 'case "$url" in *[[:space:]]*) return 1 ;; esac' "$LIB"
ck "egress-lib: 偏好 URL 整串空白拒收（非逐行 grep）" $?
grep -qF "grep -q '[[:cntrl:]]'" "$LIB" \
  && grep -qF '_egress_relay_env_url=$(egress_normalize_relay_url "${EGRESS_RELAY_URL:-}" || true)' "$LIB"
ck "egress-lib: C0/DEL 控制字符与 env URL 校验本体仍在" $?

printf '{"url":"file:///etc/passwd"}\n' > "$PREF"
[ "$(resolve_url https://env.example/list.txt)" = "https://env.example/list.txt" ]
ck "非法偏好被忽略，不污染 curl" $?

# R3074: the OpenCode TUI repaints the resumed session, including an older
# `Provider request failed with HTTP 403` card. That repaint must be confirmed
# by a zero-message probe before the watcher blacklists a healthy egress.
grep -qF 'provider_auth_probe()' "$HERE/egress-watch.sh"
ck "egress-watch: 403 先做零消息探针确认" $?
grep -qF 'ignoring 403 text without a live 403 probe' "$HERE/egress-watch.sh"
ck "egress-watch: TUI 历史 403 不再误拉黑出口" $?
# R3562: the confirmation probe must hit the inference path, not
# `/zen/v1/models` (which stayed 200 while the inference path was edge-blocked).
grep -qF 'egress_auth_probe_code' "$HERE/egress-watch.sh" \
  && grep -qF 'EGRESS_AUTH_PROBE_URL:-https://opencode.ai/inference/openai/v1/chat/completions' "$LIB"
ck "egress-watch: 探针走推理端点（零消息 POST，健康=400）" $?

# R3132 (D8): egress-preflight-path.sh used to capture egress_trace_stable with
# `$(...)`. That runs the function in a subshell, so EGRESS_TRACE_SEEN was lost
# and the documented `unstable` reason was unreachable: every rotating relay
# was mislabelled `transport`. Capture stdout through a file instead, and prove
# both the rotating and the stable case with a local trace fixture.
grep -qF 'egress_trace_stable "$KIND" "$TARGET" 8 > "$stable_file"' "$HERE/egress-preflight-path.sh"
ck "R3132: path 预检用文件捕获 trace 结果（保留 EGRESS_TRACE_SEEN）" $?
mkdir -p "$TD/trace"
cat > "$TD/trace/server.py" <<'PY'
import http.server, itertools, sys, threading
ips = itertools.cycle(["198.51.100.1", "203.0.113.2"])
flaky = 0
lock = threading.Lock()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        global flaky
        if self.path.startswith("/stable"):
            ip = "198.51.100.1"
        elif self.path.startswith("/flaky"):
            with lock:
                flaky += 1
                ip = "198.51.100.1" if flaky == 1 else ""
        else:
            with lock:
                ip = next(ips)
        body = (("ip=" + ip + "\n") if ip else "no-ip\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
TRACE_PORT=$((22000 + RANDOM % 8000))
python3 "$TD/trace/server.py" "$TRACE_PORT" >/dev/null 2>&1 &
TRACE_PID=$!
for _ in $(seq 1 50); do
  curl -sS -m 1 -o /dev/null "http://127.0.0.1:$TRACE_PORT/stable" 2>/dev/null && break
  sleep 0.1
done
ROT_OUT=$(EGRESS_TRACE_URL="http://127.0.0.1:$TRACE_PORT/rotate" \
  bash "$HERE/egress-preflight-path.sh" relay "127.0.0.1:$TRACE_PORT" 2 2>/dev/null || true)
[ "$ROT_OUT" = $'000\tunstable' ]
ck "R3132: 轮换出口预检报告 unstable（不是 transport）" $?
STABLE_OUT=$(EGRESS_TRACE_URL="http://127.0.0.1:$TRACE_PORT/stable" \
  bash "$HERE/egress-preflight-path.sh" relay "127.0.0.1:$TRACE_PORT" 2 2>/dev/null || true)
[ "$STABLE_OUT" = $'200\tpath_ok' ]
ck "R3132: 稳定出口预检仍报告 path_ok" $?

# R3141 (D8): 8 个并行 trace 中只有 1 个可达时，旧实现先过滤 unreachable，
# 把唯一 IP 判成稳定；selector 因此接受一个 7/8 连接失败的 relay，真实回合
# 连续 transport 失败后停轮。所有样本必须可达且同一 IP 才算稳定。
STABLE_FROM=$(HOME="$TD/home" EGRESS_STATE_DIR="$TD" \
  bash -c '. "$1"; egress_trace_stable_from "198.51.100.1,198.51.100.1"' _ "$LIB")
[ "$STABLE_FROM" = "198.51.100.1" ]
ck "R3141: 全部可达且同一 IP 才算稳定" $?
if HOME="$TD/home" EGRESS_STATE_DIR="$TD" bash -c \
  '. "$1"; egress_trace_stable_from "198.51.100.1,unreachable,unreachable,unreachable,unreachable,unreachable,unreachable,unreachable"' \
  _ "$LIB" >/dev/null 2>&1; then
  ck "R3141: 1/8 可达不得判稳定" 1
else
  ck "R3141: 1/8 可达不得判稳定" 0
fi
if HOME="$TD/home" EGRESS_STATE_DIR="$TD" bash -c \
  '. "$1"; egress_trace_stable_from "unreachable,unreachable"' _ "$LIB" >/dev/null 2>&1; then
  ck "R3141: 全部不可达不得判稳定" 1
else
  ck "R3141: 全部不可达不得判稳定" 0
fi
if HOME="$TD/home" EGRESS_STATE_DIR="$TD" bash -c \
  '. "$1"; egress_trace_stable_from "198.51.100.1,203.0.113.2"' _ "$LIB" >/dev/null 2>&1; then
  ck "R3141: 轮换 IP 仍不得判稳定" 1
else
  ck "R3141: 轮换 IP 仍不得判稳定" 0
fi
FLAKY_OUT=$(EGRESS_TRACE_URL="http://127.0.0.1:$TRACE_PORT/flaky" \
  bash "$HERE/egress-preflight-path.sh" relay "127.0.0.1:$TRACE_PORT" 2 2>/dev/null || true)
[ "$FLAKY_OUT" = $'000\ttransport' ]
ck "R3141: 1/8 可达的 relay 预检报告 transport（不是 path_ok）" $?
kill "$TRACE_PID" 2>/dev/null || true
wait "$TRACE_PID" 2>/dev/null || true

# R3557（运营者：「热切换耗时 2m+」）：出口轮换/出口等于直连/出口命中黑名单或
# quota 的 relay，只能“先花一次真实 zengate 预检”才知道它的出口 IP；旧实现探测
# 后只 `continue`，下一轮又为同一 relay 重花一次。跳过表已上收到 egress-lib.sh，
# 这里动态锁「记住即跳过、幂等、空值不入表、按 run 隔离」，并锁 rotate 三处接线。
UB="$TD/unstable"
mkdir -p "$UB"
HOME="$TD/home" EGRESS_STATE_DIR="$UB" bash -c '
  . "$1"
  unstable_blocked "relay:1.2.3.4:443" && exit 11
  unstable_block_add "relay:1.2.3.4:443"
  unstable_blocked "relay:1.2.3.4:443" || exit 12
  unstable_block_add "relay:1.2.3.4:443"
  [ "$(grep -Fxc "relay:1.2.3.4:443" "$UNSTABLE_BLOCKED_FILE")" = 1 ] || exit 13
  unstable_block_add ""
  [ "$(wc -l < "$UNSTABLE_BLOCKED_FILE")" = 1 ] || exit 14
  exit 0
' _ "$LIB"
ck "R3557: 跳过表记住即命中、幂等、空值不入表" $?

HOME="$TD/home" EGRESS_STATE_DIR="$TD/unstable2" bash -c '
  . "$1"
  unstable_blocked "relay:1.2.3.4:443"
' _ "$LIB"
[ $? -ne 0 ]
ck "R3557: 新 run（新状态目录）跳过表为空（按 run 隔离）" $?

[ "$(grep -c 'unstable_block_add "\$key"' "$ROT")" -ge 3 ]
ck "R3557: 探测后拒绝（直连/黑名单/quota）都记入跳过表" $?
grep -qF 'unstable_blocked() { grep -Fxq "$1" "$UNSTABLE_BLOCKED_FILE"' "$LIB"
ck "R3557: 跳过表 helper 在 egress-lib.sh（可动态测试）" $?
if grep -qF 'unstable_blocked() {' "$ROT"; then
  ck "R3557: rotate 不再自带 helper 定义" 1
else
  ck "R3557: rotate 不再自带 helper 定义" 0
fi

# R3787：动态 egress 夹具模块化。fake probe/zengate 只允许一份静态实现，
# 两个热切换套件都从 egress-fixtures.sh 取；端口靠生产 seam 注入，测试不再
# 复制 rotate 再 sed 字面量。
[ -f "$HERE/fixtures/fake-egress-probe-server.sh" ] \
  && [ -f "$HERE/fixtures/fake-egress-preflight-zengate.sh" ]
ck "R3787: fake probe/zengate 各只有一份静态夹具" $?
grep -qF 'ef_write_fake_probe_server()' "$HERE/egress-fixtures.sh" 2>/dev/null \
  && grep -qF 'ef_write_fake_zengate()' "$HERE/egress-fixtures.sh" 2>/dev/null
ck "R3787: egress-fixtures.sh 提供两个 mock 写入入口" $?
grep -qF 'egress-fixtures.sh' "$HERE/egress-quota-probe.test.sh" \
  && grep -qF 'ef_write_fake_zengate' "$HERE/egress-quota-probe.test.sh"
ck "R3787: quota-probe 夹具复用共享 egress mock" $?
grep -qF 'egress-fixtures.sh' "$HERE/egress-rotate-batch.test.sh" \
  && grep -qF 'ef_write_fake_probe_server' "$HERE/egress-rotate-batch.test.sh" \
  && grep -qF 'ef_write_fake_zengate' "$HERE/egress-rotate-batch.test.sh"
ck "R3787: rotate-batch 夹具复用共享 egress mock" $?
if grep -qF 'cat > "$TD/scripts/egress-probe-server.sh"' "$HERE/egress-rotate-batch.test.sh" \
   || grep -qF 'cat > "$SCRIPTS/egress-probe-server.sh"' "$HERE/egress-quota-probe.test.sh"; then
  ck "R3787: egress 测试不再内联 fake probe server" 1
else
  ck "R3787: egress 测试不再内联 fake probe server" 0
fi
grep -qF 'EGRESS_ROTATE_PROBE_PORT_BASE' "$ROT" \
  && grep -qF 'EGRESS_ROTATE_ZG_PORT_BASE' "$ROT"
ck "R3787: rotate 暴露 slot 端口基址（夹具不再复制+s//）" $?

# R3794（运营者：「直接429，不是几十秒后」）：短 Retry-After 的 429 是瞬时限流，
# 只能做 entry 级短冷却；若退回 6h/quota 黑名单，会把还活着的出口整批误杀。
grep -A8 'if \[ "\$why" = "rate_limit" \]; then' "$SEL" | grep -q 'ttl=60'
ck "R3794: select-proxy 给 rate_limit 60s 级 TTL" $?
grep -A10 'if \[ "\$why" = "rate_limit" \]; then' "$ROT" | grep -q 'fail_ttl=60'
ck "R3794: rotate 给 rate_limit 60s 级 TTL" $?
grep -qE 'reason="?rate_limit' "$HERE/egress-preflight-zengate.sh" \
  && grep -qE 'reason="?rate_limit' "$HERE/egress-preflight.sh" \
  && grep -qE 'reason="?rate_limit' "$HERE/egress-preflight-gateway.sh"
ck "R3794: 三个预检都把裸 429/短窗口归为 rate_limit" $?

echo "egress-source: $([ "$fail" -eq 0 ] && echo PASS || echo FAIL)"
exit "$fail"
