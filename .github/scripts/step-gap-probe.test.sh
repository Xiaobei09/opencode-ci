#!/usr/bin/env bash
# R3520: offline matrix for step-gap-probe.sh.
#
# The probe is the live instrument for the 401.5–402.4s step gap: it must fire
# exactly when a completed step promised a continuation and none arrives, and be
# quiet for in-flight requests, fresh steps, finished turns and treated-start
# delays. A synthetic opencode DB keeps it fast and network-free.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PROBE="$HERE/step-gap-probe.sh"
. "$HERE/fixtures/session.sh"
TD="$(mktemp -d)"
trap 'rm -rf "$TD"' EXIT
fail=0
total=0
ck() {
  total=$((total + 1))
  if [ "$2" = yes ]; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi
}

DB="$TD/opencode.db"
NOW=1796700000
fx_session_db "$DB" gap
python3 - "$DB" "$NOW" <<'PY'
import json, sqlite3, sys
db, now = sys.argv[1], int(sys.argv[2])
con = sqlite3.connect(db)
con.execute("insert into kv values('automation:leader','{\"owner\":\"x\"}',0,0)")

def add(sid, seq, typ, age_s, data=None):
    ms = now * 1000 - age_s * 1000
    con.execute(
        "insert into session_message values(?,?,?,?,?,?,?)",
        (f"{sid}-{seq}", sid, typ, seq, ms, ms, json.dumps(data or {})),
    )

def tool(sid, seq, ordinal, status, age_s):
    ms = now * 1000 - age_s * 1000
    con.execute(
        "insert into session_part values(?,?,?,?,?,?,?,?)",
        (f"{sid}-{seq}", sid, ordinal, "tool", f"call_{sid}_{ordinal}", ms, ms,
         json.dumps({"type": "tool", "id": f"call_{sid}_{ordinal}", "name": "shell",
                     "state": {"status": status, "input": {"command": "SECRET_BODY_TOOL"}},
                     "time": {"created": ms, "completed": ms}})),
    )

# A: completed tool-calls step (tool done), 200s without a successor -> capture
add("ses_gap", 1, "user", 260, {"text": "SECRET_BODY_A"})
add("ses_gap", 2, "assistant", 200, {"time": {"created": now * 1000 - 205000, "completed": now * 1000 - 200000},
                                     "finish": "tool-calls", "tokens": {"input": 10, "output": 20}})
tool("ses_gap", 2, 1, "completed", 202)
# B: in-flight request (no completed) -> quiet
add("ses_flight", 1, "assistant", 300, {"time": {"created": now * 1000 - 300000}, "finish": None})
# B2: step "completed" but its tool part is still running -> quiet (long tool, not a gap)
add("ses_toolrun", 1, "assistant", 200, {"time": {"created": now * 1000 - 205000, "completed": now * 1000 - 200000},
                                         "finish": "tool-calls"})
tool("ses_toolrun", 1, 1, "running", 200)
# C: step completed 5s ago -> quiet
add("ses_fresh", 1, "assistant", 5, {"time": {"created": now * 1000 - 9000, "completed": now * 1000 - 5000},
                                     "finish": "tool-calls"})
# D: finished turn (stop) -> quiet
add("ses_stop", 1, "assistant", 500, {"time": {"created": now * 1000 - 520000, "completed": now * 1000 - 500000},
                                      "finish": "stop"})
# E: user message 400s with no assistant -> capture (no-start)
add("ses_user", 7, "user", 400, {"text": "SECRET_BODY_E"})
# F: stuck tool-calls step older than the active window start but session still
#    has a fresh message? (kept quiet because the last message is the fresh one)
add("ses_recovered", 1, "assistant", 400, {"time": {"created": now * 1000 - 410000, "completed": now * 1000 - 400000},
                                           "finish": "tool-calls"})
add("ses_recovered", 2, "user", 20, {"text": "继续"})
con.commit()
PY

OUT="$TD/out"
run() {
  STEP_GAP_DB="$DB" STEP_GAP_OUT="$OUT" STEP_GAP_NOW="$NOW" STEP_GAP_ONCE=1 \
    STEP_GAP_THRESHOLD=90 STEP_GAP_NO_START_THRESHOLD=180 STEP_GAP_RECAPTURE=30 \
    bash "$PROBE" > "$TD/probe.log" 2>&1
}

run
ck "首次扫描：发现 step-gap 空档" "$(grep -q 'ses_gap .* step-gap ' "$OUT/index.log" 2>/dev/null && echo yes || echo no)"
ck "首次扫描：发现 user 无响应空档" "$(grep -q 'ses_user .* no-start ' "$OUT/index.log" 2>/dev/null && echo yes || echo no)"
ck "在飞行中的请求不采集" "$(grep -q 'ses_flight' "$OUT/index.log" 2>/dev/null && echo no || echo yes)"
ck "工具仍在运行的步骤不采集（长命令不是步间空档）" "$(grep -q 'ses_toolrun' "$OUT/index.log" 2>/dev/null && echo no || echo yes)"
ck "刚完成的步骤不采集" "$(grep -q 'ses_fresh' "$OUT/index.log" 2>/dev/null && echo no || echo yes)"
ck "已结束的回合（finish=stop）不采集" "$(grep -q 'ses_stop' "$OUT/index.log" 2>/dev/null && echo no || echo yes)"
ck "被新消息接走的会话不采集" "$(grep -q 'ses_recovered' "$OUT/index.log" 2>/dev/null && echo no || echo yes)"
CAP=$(ls "$OUT"/gap-ses_gap-* 2>/dev/null | head -1)
ck "采集文件包含进程/线程/连接/DB 证据" \
  "$( [ -n "$CAP" ] && grep -q '\[threads' "$CAP" && grep -q '\[sockets\]' "$CAP" && grep -q '\[db last messages\]' "$CAP" && echo yes || echo no )"
# 代理日志是「空档开始时有失败请求/无请求」的唯一历史证据
printf 'epoch 1 target=opencode.ai status=200\n' > "$TD/proxy.log"
STEP_GAP_DB="$DB" STEP_GAP_OUT="$TD/out3" STEP_GAP_NOW=$((NOW + 500)) STEP_GAP_ONCE=1 \
  STEP_GAP_PROXY_LOG="$TD/proxy.log" bash "$PROBE" > /dev/null 2>&1
CAP3=$(ls "$TD"/out3/gap-ses_gap-* 2>/dev/null | head -1)
ck "采集文件带 egress 代理日志（判断空档开始是否发过请求）" \
  "$( [ -n "$CAP3" ] && grep -q 'target=opencode.ai' "$CAP3" && echo yes || echo no )"
ck "采集文件带 finish/tokens 时序（不是消息正文）" \
  "$( [ -n "$CAP" ] && grep -q 'finish=tool-calls' "$CAP" && grep -q 'tokens_out=20' "$CAP" && echo yes || echo no )"
# R3521：空档开始时到底发没发请求 —— 只看 tail 会漏掉（空档 400s，tail 只剩中段），
# 必须按 gap_start 切窗口。窗口内保留，窗口外不得混入。
printf 'connect 2026-12-08T03:16:45Z target=opencode.ai:443 upstream=relay:x:443\nclose 2026-12-08T03:16:46Z target=opencode.ai:443 upstream=relay:x:443 sent=2080 recv=317\nconnect 2026-12-08T03:25:45Z target=opencode.ai:443 upstream=relay:x:443\n' > "$TD/proxy-win.log"
STEP_GAP_DB="$DB" STEP_GAP_OUT="$TD/out4" STEP_GAP_NOW="$NOW" STEP_GAP_ONCE=1 \
  STEP_GAP_THRESHOLD=90 STEP_GAP_NO_START_THRESHOLD=180 STEP_GAP_PROXY_LOG="$TD/proxy-win.log" \
  bash "$PROBE" > /dev/null 2>&1
CAP4=$(ls "$TD"/out4/gap-ses_gap-* 2>/dev/null | head -1)
ck "采集切出空档开始窗口的代理行（证明开始时发过请求）" \
  "$( [ -n "$CAP4" ] && grep -q '\[proxy window around gap start\]' "$CAP4" && grep -q 'recv=317' "$CAP4" && echo yes || echo no )"
ck "窗口外（空档后段）的代理行不混入窗口节" \
  "$( [ -n "$CAP4" ] && awk '/\[proxy window around gap start\]/{f=1} /\[egress proxy log tail\]/{f=0} f' "$CAP4" | grep -q '03:25:45' && echo no || echo yes )"
ck "采集带 tcpinfo 累计字节节（两次采样可判有无字节流动）" \
  "$( [ -n "$CAP4" ] && grep -q '\[sockets tcpinfo\]' "$CAP4" && echo yes || echo no )"
# R3864: 插件日志与桥/run-opencode 同源（AC_TAP_PATH），STEP_GAP_PLUGIN_LOG
# 仍是显式覆盖名；采集文件必须取自被指定的那一份，不能读死默认路径。
printf '2026-12-14T00:00:00Z ses_gap plugin-tap-marker\n' > "$TD/plugin-tap.log"
STEP_GAP_DB="$DB" STEP_GAP_OUT="$TD/out7" STEP_GAP_NOW="$NOW" STEP_GAP_ONCE=1 \
  STEP_GAP_THRESHOLD=90 STEP_GAP_NO_START_THRESHOLD=180 AC_TAP_PATH="$TD/plugin-tap.log" \
  bash "$PROBE" > /dev/null 2>&1
CAP7=$(ls "$TD"/out7/gap-ses_gap-* 2>/dev/null | head -1)
ck "R3864: AC_TAP_PATH 指定的插件日志进入采集" \
  "$( [ -n "$CAP7" ] && grep -q 'plugin-tap-marker' "$CAP7" && echo yes || echo no )"
printf '2026-12-14T00:00:00Z ses_gap step-gap-explicit-marker\n' > "$TD/plugin-explicit.log"
STEP_GAP_DB="$DB" STEP_GAP_OUT="$TD/out8" STEP_GAP_NOW="$NOW" STEP_GAP_ONCE=1 \
  STEP_GAP_THRESHOLD=90 STEP_GAP_NO_START_THRESHOLD=180 AC_TAP_PATH="$TD/plugin-tap.log" \
  STEP_GAP_PLUGIN_LOG="$TD/plugin-explicit.log" \
  bash "$PROBE" > /dev/null 2>&1
CAP8=$(ls "$TD"/out8/gap-ses_gap-* 2>/dev/null | head -1)
ck "R3864: STEP_GAP_PLUGIN_LOG 显式覆盖优先于 AC_TAP_PATH" \
  "$( [ -n "$CAP8" ] && grep -q 'step-gap-explicit-marker' "$CAP8" \
     && ! grep -q 'plugin-tap-marker' "$CAP8" && echo yes || echo no )"
# 空档开始窗口内完全没有代理流量时，要明确写出来（= 本地等待，不是上游）
STEP_GAP_DB="$DB" STEP_GAP_OUT="$TD/out5" STEP_GAP_NOW="$NOW" STEP_GAP_ONCE=1 \
  STEP_GAP_THRESHOLD=90 STEP_GAP_NO_START_THRESHOLD=180 STEP_GAP_PROXY_LOG="$TD/proxy-win.log" \
  bash "$PROBE" > /dev/null 2>&1
sed -i 's/03:16:4/03:11:4/g' "$TD/proxy-win.log"
STEP_GAP_DB="$DB" STEP_GAP_OUT="$TD/out6" STEP_GAP_NOW="$NOW" STEP_GAP_ONCE=1 \
  STEP_GAP_THRESHOLD=90 STEP_GAP_NO_START_THRESHOLD=180 STEP_GAP_PROXY_LOG="$TD/proxy-win.log" \
  bash "$PROBE" > /dev/null 2>&1
CAP6=$(ls "$TD"/out6/gap-ses_gap-* 2>/dev/null | head -1)
ck "窗口内无流量时明确标记 no proxy traffic（= 本地等待）" \
  "$( [ -n "$CAP6" ] && grep -q 'no proxy traffic near gap start' "$CAP6" && echo yes || echo no )"
LEAK=$(cat "$OUT"/gap-* 2>/dev/null | grep -c 'SECRET_BODY' || true)
ck "采集文件不写消息正文（public 日志）" "$( [ "${LEAK:-0}" = 0 ] && echo yes || echo no )"

# 同一状态在 RECAPTURE 窗口内不重复采集
run
N=$(grep -c 'ses_gap ' "$OUT/index.log" 2>/dev/null || true)
ck "同一空档在 RECAPTURE 窗口内不重复采集" "$( [ "${N:-0}" = 1 ] && echo yes || echo no )"

# 超过窗口后允许再抓一次（同一 seq）
STEP_GAP_DB="$DB" STEP_GAP_OUT="$OUT" STEP_GAP_NOW=$((NOW + 31)) STEP_GAP_ONCE=1 \
  STEP_GAP_THRESHOLD=90 STEP_GAP_NO_START_THRESHOLD=180 STEP_GAP_RECAPTURE=30 \
  bash "$PROBE" > /dev/null 2>&1
N=$(grep -c 'ses_gap ' "$OUT/index.log" 2>/dev/null || true)
ck "超过 RECAPTURE 窗口后同一空档再抓一次" "$( [ "${N:-0}" = 2 ] && echo yes || echo no )"

# 每会话采集上限
for i in $(seq 1 10); do
  STEP_GAP_DB="$DB" STEP_GAP_OUT="$OUT" STEP_GAP_NOW=$((NOW + 40 + i * 31)) STEP_GAP_ONCE=1 \
    STEP_GAP_MAX_PER_SESSION=6 STEP_GAP_RECAPTURE=30 \
    bash "$PROBE" > /dev/null 2>&1
done
N=$(grep -c 'ses_gap ' "$OUT/index.log" 2>/dev/null || true)
ck "每会话采集数量有上限（不会刷爆磁盘）" "$( [ "${N:-0}" = 6 ] && echo yes || echo no )"

# DB 不存在时安静退出
STEP_GAP_DB="$TD/missing.db" STEP_GAP_OUT="$TD/out2" STEP_GAP_ONCE=1 bash "$PROBE" > /dev/null 2>&1
rc=$?
ck "DB 不存在时安静退出（不阻断本轮）" "$( [ "$rc" -eq 0 ] && echo yes || echo no )"

# 宿主启动参数：debug 默认开启且可用 env 覆盖，探针在启动前接线
RUNSH="$HERE/run-opencode.sh"
grep -qF 'OPENCODE_LOG_LEVEL="${OPENCODE_LOG_LEVEL:-debug}"' "$RUNSH"
ck "宿主默认 --log-level debug（可用 OPENCODE_LOG_LEVEL 覆盖）" "$( [ $? -eq 0 ] && echo yes || echo no )"
grep -qF -- '--log-level "$OPENCODE_LOG_LEVEL"' "$RUNSH"
ck "log level 真的接到 opencode 启动命令" "$( [ $? -eq 0 ] && echo yes || echo no )"
grep -qF 'start_step_gap_probe' "$RUNSH"
ck "run-opencode 启动活体探针" "$( [ $? -eq 0 ] && echo yes || echo no )"

# R3687: 判定器把采集文件压成一行结论（sock/proxy -> verdict）。fixtures 覆盖
# 「已发出在飞」「窗口内发过」「起点无出网」「证据不全」四种形状。
CLS="$HERE/step-gap-classify.sh"
CD="$TD/classify"
mkdir -p "$CD"
cat > "$CD/gap-a.txt" <<'EOF'
session=ses_a seq=1 reason=step-gap idle=90.0s finish=tool-calls
[sockets]
ESTABLISHED 0 1 10.0.0.1:5000 128.1.186.57:443 users:(("opencode",pid=1,fd=1))
[sockets tcpinfo]
ESTABLISHED 0 1 10.0.0.1:5000 128.1.186.57:443
[proxy window around gap start]
gap_start=2026-12-09T14:49:20Z window=2026-12-09T14:49:10..2026-12-09T14:50:00: no proxy traffic near gap start
EOF
cat > "$CD/gap-b.txt" <<'EOF'
session=ses_b seq=2 reason=step-gap idle=120.0s finish=tool-calls
[sockets]
no sockets from host pids
[proxy window around gap start]
gap_start=2026-12-09T14:49:20Z window=2026-12-09T14:49:10..2026-12-09T14:50:00
connect 2026-12-09T14:49:19Z target=opencode.ai:443 upstream=128.1.186.57:443
EOF
cat > "$CD/gap-c.txt" <<'EOF'
session=ses_c seq=3 reason=step-gap idle=150.0s finish=tool-calls
[sockets]
no sockets from host pids
[proxy window around gap start]
gap_start=2026-12-09T14:49:20Z window=2026-12-09T14:49:10..2026-12-09T14:50:00: no proxy traffic near gap start
EOF
cat > "$CD/gap-d.txt" <<'EOF'
session=ses_d seq=4 reason=step-gap idle=180.0s finish=tool-calls
[db last messages]
  seq=4 type=assistant
EOF
CV=$(bash "$CLS" "$CD" 2>/dev/null)
ck "判定器：ESTABLISHED -> verdict=inflight" \
  "$( grep -q 'gap-a.txt.*verdict=inflight' <<<"$CV" && echo yes || echo no )"
ck "判定器：无 socket + 窗口有流量 -> verdict=egress-at-start" \
  "$( grep -q 'gap-b.txt.*verdict=egress-at-start' <<<"$CV" && echo yes || echo no )"
ck "判定器：无 socket + 窗口无流量 -> verdict=no-egress-at-start" \
  "$( grep -q 'gap-c.txt.*verdict=no-egress-at-start' <<<"$CV" && echo yes || echo no )"
ck "判定器：证据不全 -> verdict=unknown" \
  "$( grep -q 'gap-d.txt.*verdict=unknown' <<<"$CV" && echo yes || echo no )"
ck "判定器：totals 行按 verdict 计数" \
  "$( grep -q 'totals captures=4 inflight=1 egress-at-start=1 no-egress-at-start=1 unknown=1' <<<"$CV" && echo yes || echo no )"
ck "判定器：目录不存在时安静退出 0" \
  "$( out=$(bash "$CLS" "$TD/no-such-dir" 2>/dev/null); rc=$?; [ -z "$out" ] && [ "$rc" -eq 0 ] && echo yes || echo no )"

echo
if [ "$fail" -eq 0 ]; then
  echo "step-gap-probe.test: PASS ($total checks)"
else
  echo "step-gap-probe.test: FAIL ($total checks)"
  exit 1
fi
