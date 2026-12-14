#!/usr/bin/env bash
# R3520（运营者：「以后宿主总是开 debug，进一步抓出根本原因」）：步间空档的
# 活体采样器。
#
# 背景：会话在「上一步已结束」和「下一步的 assistant 行出现」之间会出现
# 401.5–402.4s 的空档，空档里**没有 socket、也没有任何 assistant 行**，INFO
# 日志完全看不见，所以只能在空档发生时抓现场。历史 DB 复算（73 例无用户消息、
# 上一步 finish=tool-calls 且工具已全部 completed）显示空档中位数 401.8s、
# 57/73 落在 401.5–402.5s：这是「上游 retry-after≈400s + 本地 ~2s」的形状，
# 与 `runner/retry.ts` 的 freshAssistant 重试路径吻合（失败尝试不建 assistant
# 行，等待结束后才建新行）。探针采集代理日志/线程 wchan/宿主日志，就是为了
# 把「有没有发过请求、在等定时器还是锁」钉死。本脚本周期性读只读 DB：
#
#   * 最后一条消息是 assistant 且 `finish=tool-calls`（本应继续下一步），
#     但 `time.completed` 已经过去 N 秒 → 采集（reason=step-gap）；
#   * 最后一条消息是 user，N 秒内没有任何 assistant 行 → 采集（reason=no-start，
#     阈值更高，避开桥的注入节流）。
#
# 采集内容只含**时序/进程/线程/连接**元数据，刻意不写消息正文（public 日志）。
# 输出落 $STEP_GAP_OUT（默认 $RUNNER_TEMP/step-gap），索引行由
# run-opencode.sh 的收尾 section 打印。
#
# R3521 复算（把「根因」钉到唯一代码路径）：
#   * 空档不在生成里：每条 assistant 行 created→firstToken 恒为 ~2.2s，
#     output/reasoning 都只有几十~几千 token，所以 400s 全花在「下一步开始之前」。
#   * 簇按宿主版本分界：302s 簇（n=39）止于 12-04（2.4.3/2.4.4），402s 簇（n=65）
#     始于 12-05（2.4.5，session_v2.version 的上线日）；602s=2×300+2 说明是可叠加的
#     多次固定等待。形状 = 「固定等待 T + ~2s 重试」，T 由 300s 变 400s。
#   * 空档内 session_message / session_inbox / job 全无新行，time_compacting 为空，
#     输入 token 无断崖 → 不是压缩、入队或后台任务。
#   * egress 代理按 (target,upstream) 配对（3129 对，0 未配对）：空档期最长 provider
#     隧道只有 215–231s，没有一条活到 300/400s；某 402s 空档中途 ~175s 完全没有
#     provider socket。→ 不是「开着 socket 等上游首字节」。
#   * 空档结束时刻跨会话错开（01:34:02/01:36:55/01:37:31…），没有全局解锁事件。
#   * 代码里唯一能睡几百秒的路径是 SessionRunnerRetry.wait（Effect.sleep），延时只
#     可能来自 ModelRetry.retryAfter（仅 RateLimit/ProviderInternal，上限 15min）。
#     失败尝试没有 stream event 就不建 assistant 行，RetryScheduled 也无处落库，
#     所以 DB 里 241 条 retry 记录最大只有 21.7s 却有 400s 空档。
#   因此本脚本额外切出「空档开始 ±窗口」的代理行与 tcpinfo 累计字节：空档开始时
#   有短请求随后静默，即可确认是上游 429/5xx 的 retry-after 等待。
#
# 只用 python3（runner 自带），不依赖 sqlite3 CLI。
set -uo pipefail

DB="${STEP_GAP_DB:-$HOME/.local/share/opencode/opencode.db}"
OUT="${STEP_GAP_OUT:-${RUNNER_TEMP:-/tmp}/step-gap}"
INTERVAL="${STEP_GAP_INTERVAL:-2}"
THRESHOLD="${STEP_GAP_THRESHOLD:-90}"
NO_START_THRESHOLD="${STEP_GAP_NO_START_THRESHOLD:-180}"
RECAPTURE="${STEP_GAP_RECAPTURE:-30}"
ACTIVE_WINDOW="${STEP_GAP_ACTIVE_WINDOW:-1200}"
MAX_PER_SESSION="${STEP_GAP_MAX_PER_SESSION:-6}"
MAX_TOTAL="${STEP_GAP_MAX_TOTAL:-40}"
ONCE="${STEP_GAP_ONCE:-0}"
NOW_OVERRIDE="${STEP_GAP_NOW:-}"
RUN_LOG="${STEP_GAP_RUN_LOG:-${RUNNER_TEMP:-/tmp}/opencode-run.log}"
HOST_LOG="${STEP_GAP_HOST_LOG:-$HOME/.local/share/opencode/log/opencode.log}"
# R3864: 与桥/run-opencode 同源（AC_TAP_PATH），避免采样器读死默认路径。
PLUGIN_LOG="${STEP_GAP_PLUGIN_LOG:-${AC_TAP_PATH:-/tmp/opencode/v2plugin.log}}"
mkdir -p "$OUT" 2>/dev/null || exit 0

scan() {
  STEP_GAP_DB="$DB" python3 - "$THRESHOLD" "$NO_START_THRESHOLD" "$ACTIVE_WINDOW" "${NOW_OVERRIDE:-}" <<'PY'
import json, os, sqlite3, sys, time

db = os.environ.get("STEP_GAP_DB", "")
threshold = float(sys.argv[1])
no_start = float(sys.argv[2])
window = float(sys.argv[3])
now = float(sys.argv[4]) if sys.argv[4] else time.time()
if not db or not os.path.exists(db):
    sys.exit(0)
try:
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=2)
except Exception:
    sys.exit(0)
cut = int((now - window) * 1000)
try:
    rows = con.execute(
        """select session_id, seq, type, time_created, data
             from session_message
            where session_id in (select distinct session_id from session_message where time_created > ?)
            order by session_id, seq""",
        (cut,),
    ).fetchall()
except Exception:
    sys.exit(0)
by = {}
for sid, seq, typ, tc, data in rows:
    by.setdefault(sid, []).append((seq, typ, tc, data))
for sid, msgs in by.items():
    seq, typ, tc, raw = msgs[-1]
    try:
        d = json.loads(raw)
    except Exception:
        d = {}
    if typ == "assistant":
        t = d.get("time") or {}
        completed = t.get("completed")
        finish = d.get("finish") or ""
        if completed is None:
            continue  # 请求在飞行中：这类慢调用不是「步间空档」
        idle = now - float(completed) / 1000.0
        if finish in ("tool-calls", "tool_calls", "tool_call") and idle >= threshold:
            # 工具还在跑（长构建/长命令）时下一步本来就不会开始；那不是步间
            # 空档，是工具等待。只有工具全部 completed 仍无后继步骤才是目标。
            running = False
            try:
                for (praw,) in con.execute(
                    "select data from session_part where message_id=(select id from session_message where session_id=? and seq=?) and type='tool'",
                    (sid, seq),
                ):
                    try:
                        st = (json.loads(praw).get("state") or {})
                    except Exception:
                        st = {}
                    if isinstance(st, dict) and st.get("status") in ("running", "pending"):
                        running = True
                        break
            except Exception:
                running = False
            if running:
                continue
            print(f"{sid}\t{seq}\tstep-gap\t{idle:.1f}\t{finish}")
    elif typ == "user":
        idle = now - float(tc) / 1000.0
        if idle >= no_start:
            print(f"{sid}\t{seq}\tno-start\t{idle:.1f}\tuser")
PY
}

host_pids() {
  local p cmd
  for p in $(pgrep -f 'opencode (serve --stdio|--standalone)' 2>/dev/null); do
    [ -r "/proc/$p/cmdline" ] || continue
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
    case "$cmd" in
      *step-gap-probe*) continue ;;
      *opencode*) printf '%s\n' "$p" ;;
    esac
  done | sort -nu | head -4
}

capture() {
  local sid="$1" seq="$2" reason="$3" idle="$4" finish="$5"
  local file epoch pid t
  epoch=${NOW_OVERRIDE:-$(date +%s)}
  file="$OUT/gap-${sid}-${seq}-${epoch}.txt"
  {
    printf 'ts=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'session=%s seq=%s reason=%s idle=%ss finish=%s\n' "$sid" "$seq" "$reason" "$idle" "$finish"
    printf 'probe=step-gap-interval=%ss threshold=%ss no-start=%ss\n' "$INTERVAL" "$THRESHOLD" "$NO_START_THRESHOLD"
    printf '\n[db last messages]\n'
    STEP_GAP_DB="$DB" python3 - "$sid" "$seq" <<'PY'
import json, os, sqlite3, sys
db = os.environ["STEP_GAP_DB"]
sid, seq = sys.argv[1], int(sys.argv[2])
con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=2)
rows = con.execute(
    "select seq, type, time_created, time_updated, data from session_message where session_id=? order by seq",
    (sid,),
).fetchall()
for rseq, typ, tc, tu, raw in rows[-8:]:
    try:
        d = json.loads(raw)
    except Exception:
        d = {}
    t = d.get("time") or {}
    parts = []
    for key in ("created", "firstToken", "streamed", "completed"):
        if t.get(key) is not None:
            parts.append(f"{key}={t[key]}")
    toks = d.get("tokens") or {}
    print(
        f"  seq={rseq} type={typ} finish={d.get('finish') or '-'}"
        f" time_created={tc} time_updated={tu} {' '.join(parts)}"
        f" tokens_in={toks.get('input', '-')} tokens_out={toks.get('output', '-')}"
    )
PY
    printf '\n[process]\n'
    local any=0
    for pid in $(host_pids); do
      any=1
      printf 'pid=%s comm=%s state=%s threads=%s rss_kb=%s\n' "$pid" \
        "$(cat "/proc/$pid/comm" 2>/dev/null)" \
        "$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null)" \
        "$(ls "/proc/$pid/task" 2>/dev/null | wc -l)" \
        "$(awk '/VmRSS/{print $2}' "/proc/$pid/status" 2>/dev/null)"
    done
    [ "$any" = 1 ] || echo 'no opencode process found'
    printf '\n[threads (tid comm state wchan)]\n'
    for pid in $(host_pids); do
      for t in "/proc/$pid/task"/*; do
        [ -d "$t" ] || continue
        printf '  %s %s %s %s\n' "$(basename "$t")" \
          "$(cat "$t/comm" 2>/dev/null)" \
          "$(awk '{print $3}' "$t/stat" 2>/dev/null)" \
          "$(cat "$t/wchan" 2>/dev/null)"
      done
    done | head -80
    printf '\n[sockets]\n'
    if command -v ss >/dev/null 2>&1; then
      local pids
      pids=$(host_pids | paste -sd, -)
      if [ -n "$pids" ]; then
        ss -tnp 2>/dev/null | grep -E "pid=(${pids//,/\|})," | head -20 || echo 'no sockets from host pids'
      else
        echo 'no host pids'
      fi
    else
      echo 'ss unavailable'
    fi
    printf '\n[sockets tcpinfo]\n'
    if command -v ss >/dev/null 2>&1; then
      local pids_i
      pids_i=$(host_pids | paste -sd, -)
      if [ -n "$pids_i" ]; then
        # bytes_acked/bytes_received 是累计值：两次采样对比即可判断空档里到底有没有字节在动。
        ss -tnpi 2>/dev/null | grep -E "pid=(${pids_i//,/\|})," | head -16 | cut -c1-300 || echo 'no sockets from host pids'
      else
        echo 'no host pids'
      fi
    else
      echo 'ss unavailable'
    fi
    printf '\n[host children]\n'
    for pid in $(host_pids); do
      ps -o pid,ppid,stat,etime,wchan:28,args --ppid "$pid" 2>/dev/null | head -12
    done
    printf '\n[host log tail (session)]\n'
    if [ -s "$HOST_LOG" ]; then
      grep -a "sessionID=$sid" "$HOST_LOG" 2>/dev/null | tail -12 | cut -c1-400
    else
      echo 'no host log'
    fi
    printf '\n[plugin log tail (session)]\n'
    if [ -s "$PLUGIN_LOG" ]; then
      grep -a -e "$sid" -e "${sid:0:12}" "$PLUGIN_LOG" 2>/dev/null | tail -15 | cut -c1-400
    else
      echo 'no plugin log'
    fi
    printf '\n[run log tail]\n'
    if [ -s "$RUN_LOG" ]; then
      tail -20 "$RUN_LOG" 2>/dev/null | cut -c1-300
    else
      echo 'no run log'
    fi
    # R3521: tail -25 只覆盖「最近」，而空档是 400s 级别，抓到的往往是空档中段。
    # 关键的问题是「空档开始时到底发没发请求」，所以按时间戳切出空档开始的那个窗口：
    # 有行 → 空档开始时确实发过请求（随后静默 = 上游 retry-after/停流）；没有行 → 本地等待。
    printf '\n[proxy window around gap start]\n'
    _px="${STEP_GAP_PROXY_LOG:-${EGRESS_STATE_DIR:-}/proxy.log}"
    local _gs _lo _hi _hits
    _gs=$((epoch - ${idle%%.*}))
    _lo=$(date -u -d "@$((_gs - 10))" +%Y-%m-%dT%H:%M:%S 2>/dev/null || true)
    _hi=$(date -u -d "@$((_gs + 40))" +%Y-%m-%dT%H:%M:%S 2>/dev/null || true)
    if [ -s "$_px" ] && [ -n "$_lo" ] && [ -n "$_hi" ]; then
      _hits=$(awk -v lo="$_lo" -v hi="$_hi" 'NF > 1 { ts = $2; sub(/Z$/, "", ts); if (ts >= lo && ts <= hi) print }' "$_px" 2>/dev/null | head -40)
      if [ -n "$_hits" ]; then
        printf 'gap_start=%s window=%s..%s\n' "$(date -u -d "@$_gs" +%Y-%m-%dT%H:%M:%SZ)" "$_lo" "$_hi"
        printf '%s\n' "$_hits" | cut -c1-300
      else
        printf 'gap_start=%s window=%s..%s: no proxy traffic near gap start\n' \
          "$(date -u -d "@$_gs" +%Y-%m-%dT%H:%M:%SZ)" "$_lo" "$_hi"
      fi
    else
      echo 'no proxy log'
    fi
    printf '\n[egress proxy log tail]\n'
    if [ -s "$_px" ]; then
      tail -25 "$_px" 2>/dev/null | cut -c1-300
    else
      echo 'no proxy log'
    fi
    printf '\n[host log tail (global)]\n'
    if [ -s "$HOST_LOG" ]; then
      tail -25 "$HOST_LOG" 2>/dev/null | cut -c1-400
    else
      echo 'no host log'
    fi
    printf '\n[kv keys]\n'
    STEP_GAP_DB="$DB" python3 - <<'PY'
import os, sqlite3
try:
    con = sqlite3.connect(f"file:{os.environ['STEP_GAP_DB']}?mode=ro", uri=True, timeout=2)
    for key, n in con.execute("select key, length(value) from kv order by key limit 40"):
        print(f"  {key} bytes={n}")
except Exception as e:
    print(f"  unavailable: {e.__class__.__name__}")
PY
  } > "$file" 2>&1
  printf '%s session=%s seq=%s %s idle=%ss file=%s\n' \
    "$(date -u +%H:%M:%S)" "$sid" "$seq" "$reason" "$idle" "$(basename "$file")" >> "$OUT/index.log"
  printf '%s\t%s\n' "$epoch" "$seq" > "$OUT/.last-${sid}"
}

count_captures() { wc -l < "$OUT/index.log" 2>/dev/null | tr -cd '0-9'; }

touch "$OUT/index.log"
while true; do
  NOW_EPOCH=${NOW_OVERRIDE:-$(date +%s)}
  while IFS=$'\t' read -r sid seq reason idle finish; do
    [ -n "$sid" ] || continue
    last_file="$OUT/.last-${sid}"
    n_file="$OUT/.count-${sid}"
    n=$(tr -cd '0-9' < "$n_file" 2>/dev/null | head -c 6); n=${n:-0}
    [ "$n" -ge "$MAX_PER_SESSION" ] && continue
    total=$(count_captures); total=${total:-0}
    [ "$total" -ge "$MAX_TOTAL" ] && continue
    if [ -s "$last_file" ]; then
      read -r last_epoch last_seq < "$last_file" || true
      case "${last_epoch:-}" in ''|*[!0-9]*) last_epoch=0 ;; esac
      if [ "${last_seq:-}" = "$seq" ] && [ $((NOW_EPOCH - last_epoch)) -lt "$RECAPTURE" ]; then
        continue
      fi
    fi
    capture "$sid" "$seq" "$reason" "$idle" "$finish"
    printf '%s\n' $((n + 1)) > "$n_file"
  done < <(scan)
  [ "$ONCE" = 1 ] && break
  sleep "$INTERVAL"
done
exit 0
