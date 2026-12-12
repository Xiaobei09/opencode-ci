#!/usr/bin/env bash
# R2938/R3792：宿主启动时必须给出 tg_file_send 的默认值。
# R3792 起运行期开关由桥的菜单（/filetool）写入 tg-file-tool.json，文件优先于
# 本默认值；env=0 仍是部署级硬闸。启动脚本仍是默认值的唯一可靠入口，这里用
# 纯静态判据锁住它，避免以后有人误删 export 或把它挪到 opencode 启动之后
# 导致「改一处漏两处」。热重载能重算工具面，但读不到这里设的进程环境值。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/run-opencode.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

grep -qF 'export TG_FILE_TOOL_ENABLED="${TG_FILE_TOOL_ENABLED:-1}"' "$SCRIPT"
ck "启动脚本默认开启工具，且允许显式回退 0" $?

! grep -qE '^[[:space:]]*unset[[:space:]]+TG_FILE_TOOL_ENABLED' "$SCRIPT"
ck "启动脚本不 unset 工具开关" $?

! grep -qE 'export[[:space:]]+TG_FILE_TOOL_ENABLED=0([[:space:]]|$)' "$SCRIPT"
ck "启动脚本没有硬编码关闭" $?

EXPORT_LINE=$(grep -nF 'export TG_FILE_TOOL_ENABLED=' "$SCRIPT" | head -1 | cut -d: -f1)
LAUNCH_LINE=$(grep -nE 'opencode "\$\{ARGS\[@\]\}"' "$SCRIPT" | head -1 | cut -d: -f1)
[ -n "$EXPORT_LINE" ] && [ -n "$LAUNCH_LINE" ] && [ "$EXPORT_LINE" -lt "$LAUNCH_LINE" ]
ck "开关 export 位于 opencode 启动之前（export=$EXPORT_LINE launch=$LAUNCH_LINE）" $?

grep -qF 'tg-file-tool.json' "$SCRIPT"
ck "注释说明菜单状态文件优先于启动默认值（R3792）" $?

grep -qF '部署级硬闸' "$SCRIPT"
ck "注释说明 TG_FILE_TOOL_ENABLED=0 仍是硬闸" $?

if [ "$fail" -eq 0 ]; then
  echo "tg-file-tool-env: PASS ($total checks)"
else
  echo "tg-file-tool-env: FAIL"
fi
exit "$fail"
