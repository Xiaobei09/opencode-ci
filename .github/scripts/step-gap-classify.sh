#!/usr/bin/env bash
# R3687（运营者：「判定是完全自动化的吗」）：把 step-gap 采集文件压成一行结论。
#
# 采集器（step-gap-probe.sh）只落原始事实，判定一直靠人读。这里补上唯一需要的
# 分类，不改探针、不改宿主行为：
#
#   sock=established + proxy=none   -> verdict=inflight
#       采集时宿主仍握着到 provider 的连接：请求已发出，在等上游/等流。
#   sock=none + proxy=traffic       -> verdict=egress-at-start
#       空档开始窗口里有到 opencode.ai:443 的代理流量，但采集时连接已关：
#       请求发出过，之后进入等待（retry-after / 停流）。
#   sock=none + proxy=none          -> verdict=no-egress-at-start
#       空档开始窗口里没有任何出网流量：等待发生在发送之前（本地限流/sleep）。
#   其余                            -> verdict=unknown
#
# 口径边界（刻意写清楚，避免把推断当铁证）：
#   * [sockets] 只统计宿主 pid 的连接；[proxy window] 是整个 egress 的窗口，
#     不区分会话，所以 egress-at-start 只能证明「这台机器在那个窗口发过请求」。
#   * 窗口是 [gap_start-10s, gap_start+40s]；发送晚于 +40s 会落到下一份采集，
#     同一空档的多份采集要合起来看（summary 会给出每份的 verdict）。
#
# 用法：step-gap-classify.sh <dir>
# 输出：每份采集一行 + 末尾一行 totals；目录不存在/无采集时安静退出 0。
set -uo pipefail

DIR="${1:-}"
[ -n "$DIR" ] && [ -d "$DIR" ] || exit 0

shopt -s nullglob
found=0
for f in "$DIR"/gap-*.txt; do
  [ -s "$f" ] || continue
  found=1
  awk -v file="$(basename "$f")" '
    BEGIN { sec = ""; sock = "unknown"; proxy = "unknown" }
    /^\[sockets\]$/ { sec = "sock"; next }
    /^\[proxy window around gap start\]$/ { sec = "proxy"; next }
    /^\[/ { if (sec != "") sec = ""; next }
    sec == "sock" {
      if ($0 ~ /ESTABLISHED/ && $0 ~ /:443([[:space:]]|$)/) sock = "established"
      else if (sock == "unknown" && ($0 ~ /^no sockets/ || $0 ~ /^no host pids/ || $0 ~ /^ss unavailable/)) sock = "none"
      next
    }
    sec == "proxy" {
      if ($0 ~ /no proxy traffic near gap start/) proxy = "none"
      else if ($0 ~ /no proxy log/) { if (proxy == "unknown") proxy = "unknown" }
      else if ($0 ~ /target=opencode\.ai:443/) proxy = "traffic"
      next
    }
    /^session=/ {
      for (i = 1; i <= NF; i++) {
        split($i, kv, "=")
        if (kv[1] == "session") sid = kv[2]
        else if (kv[1] == "seq") seq = kv[2]
        else if (kv[1] == "idle") idle = kv[2]
        else if (kv[1] == "reason") reason = kv[2]
        else if (kv[1] == "finish") finish = kv[2]
      }
    }
    END {
      if (sock == "established") verdict = "inflight"
      else if (sock == "none" && proxy == "traffic") verdict = "egress-at-start"
      else if (sock == "none" && proxy == "none") verdict = "no-egress-at-start"
      else verdict = "unknown"
      printf "file=%s %s %s %s reason=%s finish=%s sock=%s proxy=%s verdict=%s\n",
             file, sid, seq, idle, reason, finish, sock, proxy, verdict
    }
  ' "$f"
done

if [ "$found" = 0 ]; then
  exit 0
fi

# totals 按 verdict 计数，方便一眼看出这批空档的形状。
for f in "$DIR"/gap-*.txt; do
  [ -s "$f" ] || continue
  awk '
    BEGIN { sec = ""; sock = "unknown"; proxy = "unknown" }
    /^\[sockets\]$/ { sec = "sock"; next }
    /^\[proxy window around gap start\]$/ { sec = "proxy"; next }
    /^\[/ { if (sec != "") sec = ""; next }
    sec == "sock" {
      if ($0 ~ /ESTABLISHED/ && $0 ~ /:443([[:space:]]|$)/) sock = "established"
      else if (sock == "unknown" && ($0 ~ /^no sockets/ || $0 ~ /^no host pids/ || $0 ~ /^ss unavailable/)) sock = "none"
      next
    }
    sec == "proxy" {
      if ($0 ~ /no proxy traffic near gap start/) proxy = "none"
      else if ($0 ~ /target=opencode\.ai:443/) proxy = "traffic"
      next
    }
    END {
      if (sock == "established") v = "inflight"
      else if (sock == "none" && proxy == "traffic") v = "egress-at-start"
      else if (sock == "none" && proxy == "none") v = "no-egress-at-start"
      else v = "unknown"
      print v
    }
  ' "$f"
done | awk '{ n[$1]++ } END {
  printf "totals captures=%d inflight=%d egress-at-start=%d no-egress-at-start=%d unknown=%d\n",
         NR, n["inflight"] + 0, n["egress-at-start"] + 0, n["no-egress-at-start"] + 0, n["unknown"] + 0
}'
