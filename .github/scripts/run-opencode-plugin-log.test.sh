#!/usr/bin/env bash
# R3864: 插件日志路径与桥同源。
#
# 桥/诊断读 AC_TAP_PATH；run-opencode 必须把该路径解析一次，export 给子进程，
# 并在 no-progress 监视、插件错误诊断、注入自检里复用同一个值。旧实现三处各
# 写默认值，CI 改道后诊断读不到数据。本测试锁解析/导出/关键引用，并动态执行
# 真实的解析两行：AC_TAP_PATH 优先、未设置时默认路径不变（离线，无网络）。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/run-opencode.sh"
fail=0
total=0
ck() {
  total=$((total + 1))
  if [ "$2" = yes ]; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi
}

grep -qF 'PLUGIN_LOG="${AC_TAP_PATH:-/tmp/opencode/v2plugin.log}"' "$SCRIPT"
ck "R3864: 解析一次 PLUGIN_LOG（AC_TAP_PATH 优先，默认路径不变）" \
  "$( [ $? -eq 0 ] && echo yes || echo no )"
[ "$(grep -c '^PLUGIN_LOG=' "$SCRIPT")" -eq 1 ]
ck "R3864: PLUGIN_LOG 在脚本里只有一个赋值点" \
  "$( [ $? -eq 0 ] && echo yes || echo no )"
grep -qF 'export AC_TAP_PATH="$PLUGIN_LOG"' "$SCRIPT"
ck "R3864: 解析结果 export 给桥/子进程" \
  "$( [ $? -eq 0 ] && echo yes || echo no )"
grep -qF '"$PLUGIN_LOG $EGRESS_DIR/proxy.log $RUN_LOG"' "$SCRIPT"
ck "R3864: no-progress 监视复用同一路径" \
  "$( [ $? -eq 0 ] && echo yes || echo no )"
grep -qF 'if [ -s "$PLUGIN_LOG" ]; then' "$SCRIPT"
ck "R3864: 插件错误诊断复用同一路径" \
  "$( [ $? -eq 0 ] && echo yes || echo no )"

# 动态执行真实的解析两行（不复制判据）：设置 AC_TAP_PATH 时原样采用并导出，
# 未设置时回落 `/tmp/opencode/v2plugin.log`。
RESOLVE=$(sed -n '/^PLUGIN_LOG="\${AC_TAP_PATH:-/,+1p' "$SCRIPT")
[ -n "$RESOLVE" ]
ck "R3864: 能提取到真实解析两行" "$( [ $? -eq 0 ] && echo yes || echo no )"
probe="$HERE/../.ci-tap-probe.log"
got=$(AC_TAP_PATH="$probe" bash -c 'set -euo pipefail
'"$RESOLVE"'
printf %s "$AC_TAP_PATH"' 2>/dev/null)
ck "R3864: AC_TAP_PATH 设置时解析并导出同一路径" \
  "$( [ "$got" = "$probe" ] && echo yes || echo no )"
got=$(env -u AC_TAP_PATH bash -c 'set -euo pipefail
'"$RESOLVE"'
printf %s "$AC_TAP_PATH"' 2>/dev/null)
ck "R3864: 未设置时默认路径不变" \
  "$( [ "$got" = "/tmp/opencode/v2plugin.log" ] && echo yes || echo no )"

echo
if [ "$fail" -eq 0 ]; then
  echo "run-opencode-plugin-log.test: PASS ($total checks)"
else
  echo "run-opencode-plugin-log.test: FAIL ($total checks)"
  exit 1
fi
