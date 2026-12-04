#!/usr/bin/env bash
# R3330：默认工作区必须统一落在 targets 根，且只能通过 opencode 的位置参数
# 传入（不能 cd 走，脚本里的 $GITHUB_WORKSPACE/.github/scripts/... 全靠进程 cwd）。
# 这里不只 grep 源码：把 WORK_DIR 决策块原样抽出来，在临时目录里真实执行，
# 覆盖「显式覆盖 / TARGETS_DIR / 硬默认 / 目录缺失 fail closed」四种情况。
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

[ -f "$SCRIPT" ]
ck "启动脚本存在" $?

grep -qF '# >>> default workspace (test: default-workspace.test.sh) >>>' "$SCRIPT"
ck "存在默认工作区决策块起始标记" $?
grep -qF '# <<< default workspace (test: default-workspace.test.sh) <<<' "$SCRIPT"
ck "存在默认工作区决策块结束标记" $?

BLOCK="$(sed -n '/# >>> default workspace (test: default-workspace.test.sh) >>>/,/# <<< default workspace (test: default-workspace.test.sh) <<</p' "$SCRIPT")"
[ -n "$BLOCK" ]
ck "决策块可抽取" $?

# resolve <workdir> [default_workspace] [targets_dir]
resolve() {
  local td="$1" dw="$2" tgtdir="$3"
  (
    set +eu
    GITHUB_WORKSPACE="$td/ci"
    mkdir -p "$GITHUB_WORKSPACE" "$td/custom" "$td/targets"
    if [ -n "$dw" ]; then export DEFAULT_WORKSPACE="$dw"; else unset DEFAULT_WORKSPACE; fi
    if [ -n "$tgtdir" ]; then export TARGETS_DIR="$tgtdir"; else unset TARGETS_DIR; fi
    eval "$BLOCK" >/dev/null 2>&1
    printf '%s' "$WORK_DIR"
  )
}

TD="$(mktemp -d)"
trap 'rm -rf "$TD"' EXIT

out="$(resolve "$TD" "$TD/custom" "$TD/targets")"
[ "$out" = "$TD/custom" ]
ck "DEFAULT_WORKSPACE 优先（=$out）" $?

out="$(resolve "$TD" "" "$TD/targets")"
[ "$out" = "$TD/targets" ]
ck "未显式覆盖时跟随 TARGETS_DIR（=$out）" $?

# R3331：本自检在 Prepare target workspace 之前运行，/home/runner/work/targets
# 还不存在；直接执行整个决策块会被 fail-closed 拦下，拿不到默认值。这里只执行
# 赋值行验证硬默认，目录缺失分支由下一条用例覆盖。
WORK_DIR_LINE="$(grep -m1 '^WORK_DIR=' "$SCRIPT")"
[ -n "$WORK_DIR_LINE" ]
ck "存在默认工作区赋值行" $?

out="$(env -u DEFAULT_WORKSPACE -u TARGETS_DIR bash -c 'set +eu; eval "$1"; printf "%s" "$WORK_DIR"' _ "$WORK_DIR_LINE")"
[ "$out" = "/home/runner/work/targets" ]
ck "无任何环境变量时硬默认 /home/runner/work/targets（=$out）" $?

out="$(resolve "$TD" "$TD/does-not-exist" "$TD/targets" 2>/dev/null)"
rc=$?
[ "$rc" -ne 0 ] && [ -z "$out" ]
ck "目标目录缺失时 fail closed，不回落公开 CI 仓（rc=$rc out=${out:-empty}）" $?

# 静态接线：目录参数必须紧跟在 opencode 的参数数组之后，且决策块在启动之前。
grep -qF 'opencode "${ARGS[@]}" "$WORK_DIR" --print-logs' "$SCRIPT"
ck "opencode 启动时把 WORK_DIR 作为位置参数传入" $?

BLOCK_LINE=$(grep -nF '# >>> default workspace (test: default-workspace.test.sh) >>>' "$SCRIPT" | head -1 | cut -d: -f1)
LAUNCH_LINE=$(grep -nF 'opencode "${ARGS[@]}" "$WORK_DIR" --print-logs' "$SCRIPT" | head -1 | cut -d: -f1)
[ -n "$BLOCK_LINE" ] && [ -n "$LAUNCH_LINE" ] && [ "$BLOCK_LINE" -lt "$LAUNCH_LINE" ]
ck "决策块位于启动之前（block=$BLOCK_LINE launch=$LAUNCH_LINE）" $?

! grep -qE '(^|[;[:space:]])cd[[:space:]]+"?\$\{?WORK_DIR' "$SCRIPT"
ck "不 cd 到工作区（进程 cwd 必须留在 CI 仓）" $?

if [ "$fail" -eq 0 ]; then
  echo "default-workspace: PASS ($total checks)"
else
  echo "default-workspace: FAIL"
fi
exit "$fail"
