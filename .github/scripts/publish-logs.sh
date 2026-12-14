#!/usr/bin/env bash
# R3688（运营者：「日志能不能放会话仓库发布？」）：把本轮宿主/桥/出口日志发布到
# 私有会话仓库的独立 `logs` release。
#
# 为什么不塞进 `env` release：env-backup.sh 的 swap 每轮删除上一代
# （env/home/targets/meta），日志跟着代际走就只剩最后一轮。独立 tag + 按份数
# 轮转，才能保留一段可复盘的历史。
#
# 为什么不上传到 opencode-ci 的 artifact：该仓库是 public，artifact 对所有人
# 可读；这里包含宿主 debug 日志和桥日志，只应进私有仓库。
#
# 采集范围（存在才打包）：
#   host/opencode.log            宿主日志（logging.ts 已在 50MB 处就地裁剪）
#   host/opencode-run.log        宿主 --print-logs 的 stdout/stderr（崩溃栈）
#   bridge/v2plugin.log          当前代桥日志
#   bridge/log-archive/*.gz      历史代桥日志
#   egress/proxy.log             出口代理连接日志
#   egress/watch.log             出口监督器日志（轮换/配额/无进展看门狗）
#   egress/hot-switch.log        出口轮换日志
#   step-gap/*                   R3520 空档现场（summary/index/captures）
#
# 凭据处理：文本日志先过 scrub（bot token / Bearer / sk-），已压缩的历史归档
# 原样保留。会话 id 不截断——私有仓库里复盘需要能对上 DB。
#
# 失败策略：任何一步失败都只告警并 exit 0，绝不影响本轮（调用方还有
# continue-on-error）。
set -uo pipefail

REPO="${SESSIONS_REPO:-}"
TAG="${LOGS_TAG:-logs}"
KEEP="${LOGS_KEEP:-14}"
OUT="${LOGS_OUT:-${RUNNER_TEMP:-/tmp}/run-logs-out}"
HOME_DIR="${HOME:-/home/runner}"
RT="${RUNNER_TEMP:-/tmp}"
NAME="logs-$(date -u +%Y%m%dT%H%M%SZ)-r${GITHUB_RUN_ID:-0}-a${GITHUB_RUN_ATTEMPT:-1}"

log() { printf 'publish-logs: %s\n' "$*"; }

case "$KEEP" in ''|*[!0-9]*) KEEP=14 ;; esac
[ "$KEEP" -ge 1 ] 2>/dev/null || KEEP=1

[ -n "$REPO" ] || { log "SESSIONS_REPO unset; skipping"; exit 0; }
command -v gh >/dev/null 2>&1 || { log "gh unavailable; skipping"; exit 0; }

TD="$(mktemp -d "${TMPDIR:-/tmp}/publish-logs.XXXXXX")" || { log "mktemp failed; skipping"; exit 0; }
trap 'rm -rf "$TD"' EXIT
B="$TD/bundle"
mkdir -p "$B"

# 只处理凭据形状，不动 message/正文；历史 .gz 归档原样保留。
scrub() {
  sed -E \
    -e 's#(/bot)[0-9]{8,10}:[A-Za-z0-9_-]{30,}#\1<telegram-token>#g' \
    -e 's/(^|[^0-9A-Za-z_])bot[0-9]{8,10}:[A-Za-z0-9_-]{30,}/\1bot<telegram-token>/g' \
    -e 's/(^|[^0-9A-Za-z_])[0-9]{8,10}:[A-Za-z0-9_-]{30,}/\1<telegram-token>/g' \
    -e 's/(Bearer[[:space:]]+)[A-Za-z0-9._~+/-]{12,}=*/\1<bearer-token>/g' \
    -e 's/sk-[A-Za-z0-9_-]{12,}/<api-token>/g'
}

add() {  # add <src> <rel>
  local src="$1" rel="$2"
  [ -s "$src" ] || return 0
  mkdir -p "$B/$(dirname "$rel")" 2>/dev/null || true
  case "$src" in
    *.gz) cp "$src" "$B/$rel" 2>/dev/null || true ;;
    *) scrub < "$src" > "$B/$rel" 2>/dev/null || cp "$src" "$B/$rel" 2>/dev/null || true ;;
  esac
}

add "$HOME_DIR/.local/share/opencode/log/opencode.log" host/opencode.log
add "$RT/opencode-run.log" host/opencode-run.log
# R3864: 与桥/run-opencode 同源（AC_TAP_PATH）；V2PLUGIN_LOG 保留为显式覆盖。
add "${V2PLUGIN_LOG:-${AC_TAP_PATH:-/tmp/opencode/v2plugin.log}}" bridge/v2plugin.log
for f in "$HOME_DIR"/.opencode/log-archive/*.gz; do
  [ -s "$f" ] && add "$f" "bridge/log-archive/$(basename "$f")"
done
add "$RT/egress/proxy.log" egress/proxy.log
add "$RT/egress/watch.log" egress/watch.log
add "$RT/egress/hot-switch.log" egress/hot-switch.log
# R3848: a frozen event loop is sampled with SIGUSR2 before the host is killed.
for f in "$RT"/egress/node-report/host-report*; do
  [ -s "$f" ] && add "$f" "host/$(basename "$f")"
done
add "$RT/step-gap/summary.log" step-gap/summary.log
add "$RT/step-gap/index.log" step-gap/index.log
for f in "$RT"/step-gap/gap-*.txt; do
  [ -s "$f" ] && add "$f" "step-gap/$(basename "$f")"
done

n=$(find "$B" -type f 2>/dev/null | wc -l)
if [ "${n:-0}" -eq 0 ]; then
  log "no logs found; skipping"
  exit 0
fi

{
  echo '{'
  printf '  "run_id": "%s",\n' "${GITHUB_RUN_ID:-}"
  printf '  "run_attempt": "%s",\n' "${GITHUB_RUN_ATTEMPT:-}"
  printf '  "sha": "%s",\n' "${GITHUB_SHA:-}"
  printf '  "created_at": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '  "hostname": "%s",\n' "$(hostname 2>/dev/null || echo unknown)"
  printf '  "note": "per-round host/bridge/egress logs; bot/Bearer/sk- patterns scrubbed"\n'
  echo '}'
} > "$B/meta.json" 2>/dev/null || true

mkdir -p "$OUT" 2>/dev/null || { log "cannot create $OUT; skipping"; exit 0; }
if command -v zstd >/dev/null 2>&1; then
  ext=zst
  tar -C "$B" -I 'zstd -3 -q -T0' -cf "$OUT/$NAME.tar.zst" . 2>/dev/null || { log "tar/zstd failed; skipping"; exit 0; }
else
  ext=gz
  tar -C "$B" -czf "$OUT/$NAME.tar.gz" . 2>/dev/null || { log "tar/gzip failed; skipping"; exit 0; }
fi
ARCHIVE="$OUT/$NAME.tar.$ext"
BYTES=$(stat -c%s "$ARCHIVE" 2>/dev/null || echo '?')

if ! gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  gh release create "$TAG" --repo "$REPO" --title "run logs" \
    --notes "Per-round host/bridge/egress logs; auto-pruned to the newest ${KEEP} bundles." \
    >/dev/null 2>&1 || true
fi
if ! gh release upload "$TAG" "$ARCHIVE" --repo "$REPO" --clobber >/dev/null 2>&1; then
  log "WARN: upload failed (local copy kept at $ARCHIVE)"
  exit 0
fi
log "uploaded $NAME.tar.$ext ($BYTES bytes) to $REPO@$TAG"

# 轮转：按名字里的 UTC 时间排序，只留最新 KEEP 份。删除失败只告警。
gh release view "$TAG" --repo "$REPO" --json assets --jq '.assets[].name' 2>/dev/null \
  | grep -E '^logs-[0-9]{8}T[0-9]{6}Z-r[0-9]+-a[0-9]+\.tar\.(zst|gz)$' \
  | sort | head -n -"$KEEP" 2>/dev/null \
  | while IFS= read -r old; do
      [ -n "$old" ] || continue
      gh release delete-asset "$TAG" "$old" --repo "$REPO" -y >/dev/null 2>&1 \
        && log "pruned $old"
    done
exit 0
