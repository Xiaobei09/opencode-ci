#!/usr/bin/env bash
# Post-restore bootstrap: repository code is authoritative for live code, while
# runtime JSON/state comes from the restored environment.  Extracted from the old
# restore-env.sh when the snapshot transport moved to snapshotctl.py.
set -euo pipefail
ENV_SRC="$SESSIONS_DIR/opencode"

# R3802: config/scripts is the only code directory still copied by merge. A
# runtime script deleted or renamed in main survives at CI boot (R3798 fixed
# only the hot-reload path), and the bridge can still spawn the stale name from
# a restored payload. Mirror the top-level *.sh/*.mjs/*.py set like R3798;
# tests/ and non-script files (typecheck shim, copy-audit baseline) are left
# untouched. A missing repo dir is a hard "keep" so this can never wipe live.
scripts_mirror_cleanup() {
  local repo="$1" live="$2" f n found=0
  [ -d "$repo" ] || return 0
  [ -d "$live" ] || return 0
  for f in "$repo"/*.sh "$repo"/*.mjs "$repo"/*.py; do
    [ -f "$f" ] && { found=1; break; }
  done
  if [ "$found" -ne 1 ]; then
    echo "::error::repo scripts dir has no runtime scripts ($repo); refusing to mirror" >&2
    return 1
  fi
  for f in "$live"/*.sh "$live"/*.mjs "$live"/*.py; do
    [ -f "$f" ] || continue
    n=$(basename "$f")
    [ -f "$repo/$n" ] && continue
    rm -f "$f" || { echo "::error::cannot remove stale script $f" >&2; return 1; }
  done
  return 0
}

# 2. The repository is the clean baseline and stays authoritative for the
#    bridge CODE. Copy it in (except the runtime-state files, which come from
#    the release) so code updates always take effect over a restored env.
#    ROUND 48（真缺陷修复）：跳过表原只列了 5 个文件，其余运行态文件仍被无条件
#    从仓库覆盖到运行态 ⇒ 每轮启动都会用**仓库里那份陈旧状态**盖掉刚从 release
#    还原的**实时状态**（实测：loop-sessions 被盖回 3 会话、漏掉已还原的
#    ses_<redacted>；inject-card 被盖回旧 session/旧计数；loop-guard 每次被盖回
#    problem:true）。把这些运行态文件一并纳入跳过表，改为「缺失才播种」（见下）。
if [ -d "$ENV_SRC/config" ]; then
  mkdir -p "$HOME/.config/opencode"
  for f in "$ENV_SRC"/config/*; do
    [ -e "$f" ] || continue
    case "$(basename "$f")" in
      tg-chats.json|tg-chats-bot*.json|tg-bots.json|loop-ctl.json|loop-marker.json|\
      loop-guard.json|loop-sessions.json|model-windows.json|abort-events.json|\
      inject-card-*.json|botname-*.json|service.json|tg-bot*.env|tg.env|\
      egress-blacklist.json|exit-proxy.json|egress-usage.json|\
      quota-recover.json|quota-recover-last.json|\
      v2lib|plugins|docs) continue ;;
    esac
    cp -a "$f" "$HOME/.config/opencode/" 2>/dev/null || true
  done
fi
scripts_mirror_cleanup "$ENV_SRC/config/scripts" "$HOME/.config/opencode/scripts" \
  || { echo "::error::runtime script mirror cleanup failed"; exit 1; }
# R2925+：代码目录整目录镜像（含 --delete）。旧版循环复制会留下上一代已删除
# 的模块、也不会清掉嵌套目录；而且只比 3 个文件，「所有副本一致」是绿的，
# 但版本可能一起停在旧轮次。这里以 git main 为唯一代码真源，覆盖两处 live。
for pair in \
  "$ENV_SRC/config/v2lib|$HOME/.config/opencode/v2lib" \
  "$ENV_SRC/config/v2lib|$HOME/.opencode/v2lib" \
  "$ENV_SRC/config/plugins|$HOME/.config/opencode/plugins" \
  "$ENV_SRC/config/docs|$HOME/.config/opencode/docs"; do
  src="${pair%%|*}"
  dst="${pair#*|}"
  [ -d "$src" ] || continue
  mkdir -p "$dst"
  rsync -a --delete "$src/" "$dst/" || { echo "::error::code mirror failed: $src -> $dst"; exit 1; }
  rm -rf "$dst/v2lib" 2>/dev/null || true
done
# First run only (no release yet): seed runtime state from the repo so the
# existing sessions are not dropped while migrating to release storage.
if [ ! -e "$HOME/.local/share/opencode/opencode.db" ] && [ -d "$ENV_SRC/data" ]; then
  mkdir -p "$HOME/.local/share/opencode"
  cp -a "$ENV_SRC/data/." "$HOME/.local/share/opencode/" 2>/dev/null || true
fi
if [ ! -f "$HOME/.config/opencode/tg-chats.json" ] && [ -f "$ENV_SRC/config/tg-chats.json" ]; then
  cp -a "$ENV_SRC/config/tg-chats.json" "$HOME/.config/opencode/" 2>/dev/null || true
fi
# ROUND 48：运行态文件一律「缺失才播种」（绝不覆盖 release 还原的实时状态）。
for j in loop-ctl.json loop-marker.json service.json \
         loop-guard.json loop-sessions.json model-windows.json \
         abort-events.json botname-sig.json; do
  [ -f "$HOME/.config/opencode/$j" ] || cp -a "$ENV_SRC/config/$j" "$HOME/.config/opencode/" 2>/dev/null || true
done
# Plugin libraries also resolve under ~/.opencode/v2lib.
# ROUND 19：**目标目录必然已存在**（由 env release 还原），此时裸 `cp -a src dst`
# 会把源目录**嵌套**进目标（→ ~/.opencode/v2lib/v2lib），而插件真正加载的
# ~/.opencode/v2lib/*.ts 保持旧内容 → **仓库代码改动在每次重启后都不生效**
# （与"repo 对桥代码权威"的注释相反，实测 mtime 停在旧的 env 还原时间）。
# 改为复制**目录内容**，并清掉历史嵌套产物。
mkdir -p "$HOME/.opencode"
if [ -d "$ENV_SRC/config/v2lib" ]; then
  cp -a "$ENV_SRC/config/v2lib/." "$HOME/.opencode/v2lib/" 2>/dev/null || true
  rm -rf "$HOME/.opencode/v2lib/v2lib" 2>/dev/null || true
fi
# ROUND 63: prove the repo→runtime code sync actually took effect.
# If it silently does not (nested `cp -a`, wrong path, stale extraction),
# the plugin boots the **snapshot's** old code and every repo fix looks
# like it did nothing — a failure mode that costs whole restart cycles
# to diagnose. Compare byte-for-byte and fail loudly instead.
# R2547: also log the success fingerprint. Without it a successful sync is
# invisible in the run log, so "did the new commit actually go live?" still
# needs a manual sha256sum.
# R2925+：全目录内容指纹（不只是 3 个样本文件）。任何新增/删除/篡改的 .ts
# 都会让 sha 不同，从而 fail closed。
v2lib_manifest() {
  ( cd "$1" 2>/dev/null && find . -type f -name '*.ts' -print0 | sort -z | xargs -0 sha256sum ) 2>/dev/null | sha256sum | cut -d' ' -f1
}
REPO_MANIFEST=$(v2lib_manifest "$ENV_SRC/config/v2lib")
sync_checked=0
for d in "$HOME/.config/opencode/v2lib" "$HOME/.opencode/v2lib"; do
  [ -f "$ENV_SRC/config/v2lib/auto-continue.ts" ] || break
  [ -d "$d" ] || continue
  if [ -d "$d/v2lib" ]; then
    echo "::error::nested v2lib copy at $d/v2lib — repo code would not be live"
    exit 1
  fi
  live_manifest=$(v2lib_manifest "$d")
  if [ -n "$REPO_MANIFEST" ] && [ "$live_manifest" != "$REPO_MANIFEST" ]; then
    echo "::error::v2lib full manifest mismatch at $d (repo=$REPO_MANIFEST live=$live_manifest); refusing to boot stale code"
    exit 1
  fi
  if ! cmp -s "$ENV_SRC/config/v2lib/auto-continue.ts" "$d/auto-continue.ts"; then
    echo "::error::v2lib code sync mismatch at $d/auto-continue.ts (repo != runtime)"
    exit 1
  fi
  if ! cmp -s "$ENV_SRC/config/v2lib/_v2compat.ts" "$d/_v2compat.ts"; then
    echo "::error::v2lib code sync mismatch at $d/_v2compat.ts (repo != runtime)"
    exit 1
  fi
  # R2572: halt-release.ts is imported by both tg-bridge.ts and auto-continue.ts.
  # If it is missing/stale at runtime, the bridge can fail to load (or keep using
  # the old state machine) while the rest of the sync looks green.
  if [ -f "$ENV_SRC/config/v2lib/halt-release.ts" ]; then
    if ! cmp -s "$ENV_SRC/config/v2lib/halt-release.ts" "$d/halt-release.ts"; then
      echo "::error::v2lib code sync mismatch at $d/halt-release.ts (repo != runtime)"
      exit 1
    fi
    echo "v2lib code sync ok: $d/halt-release.ts matches repo (sha=$(sha256sum "$d/halt-release.ts" | cut -c1-12))"
  fi
  # Option C (resume-once) is a separate plugin; a stale/missing copy must not
  # silently disable post-restart resume while the loop's own files look green.
  if [ -f "$ENV_SRC/config/v2lib/resume-once.ts" ]; then
    if ! cmp -s "$ENV_SRC/config/v2lib/resume-once.ts" "$d/resume-once.ts"; then
      echo "::error::v2lib code sync mismatch at $d/resume-once.ts (repo != runtime)"
      exit 1
    fi
    echo "v2lib code sync ok: $d/resume-once.ts matches repo (sha=$(sha256sum "$d/resume-once.ts" | cut -c1-12))"
  fi
  sync_checked=$((sync_checked + 1))
  echo "v2lib code sync ok: $d/auto-continue.ts matches repo (sha=$(sha256sum "$d/auto-continue.ts" | cut -c1-12))"
done
[ "$sync_checked" -gt 0 ] || echo "::warning::v2lib code sync not verified (source or runtime dir missing)"

# R2571: multi-bot entry lives in config/plugins (copied by the loop above). If
# that copy silently stops working, bot-id dedupe / duplicate-token diagnostics
# stay on the old code and only show up as 409 or duplicate replies in Telegram.
# Prove the entry is live, same as the v2lib fingerprint above.
if [ -f "$ENV_SRC/config/plugins/tg-bridge-v2.ts" ] && [ -f "$HOME/.config/opencode/plugins/tg-bridge-v2.ts" ]; then
  if cmp -s "$ENV_SRC/config/plugins/tg-bridge-v2.ts" "$HOME/.config/opencode/plugins/tg-bridge-v2.ts"; then
    echo "plugin code sync ok: tg-bridge-v2.ts matches repo (sha=$(sha256sum "$HOME/.config/opencode/plugins/tg-bridge-v2.ts" | cut -c1-12))"
  else
    echo "::error::plugin code sync mismatch at $HOME/.config/opencode/plugins/tg-bridge-v2.ts (repo != runtime)"
    exit 1
  fi
else
  echo "::warning::plugin code sync not verified (source or runtime entry missing)"
fi

# Option C entry: verify the copy independently of the bridge entry, otherwise a
# single-file copy failure disables one-shot resume with no visible symptom.
if [ -f "$ENV_SRC/config/plugins/resume-once-v2.ts" ]; then
  if [ -f "$HOME/.config/opencode/plugins/resume-once-v2.ts" ] \
     && cmp -s "$ENV_SRC/config/plugins/resume-once-v2.ts" "$HOME/.config/opencode/plugins/resume-once-v2.ts"; then
    echo "plugin code sync ok: resume-once-v2.ts matches repo (sha=$(sha256sum "$HOME/.config/opencode/plugins/resume-once-v2.ts" | cut -c1-12))"
  else
    echo "::error::plugin code sync mismatch at $HOME/.config/opencode/plugins/resume-once-v2.ts (repo != runtime)"
    exit 1
  fi
fi

if [ ! -d "$HOME/.config/opencode/plugins" ]; then
  echo "::warning::bridge plugins missing; continuing without them"
  exit 0
fi
# 3. Derived registry plus the secret env file, both kept outside the repo.
# R2501 (2026-10-23): **never clobber a restored registry** with the static template.
# The old unconditional `sed template > tg-bots.json` silently dropped every bot
# the operator had added (bot3/bot4) on every boot; after the 2026-10-21 factory
# reset that is exactly why bot4 received no updates. Seed only when missing, then
# merge the bots whose tokens this run received below.
REG="$HOME/.config/opencode/tg-bots.json"
if [ ! -s "$REG" ] && [ -f "$ENV_SRC/templates/tg-bots.json" ]; then
  sed "s#__HOME__#$HOME#g" "$ENV_SRC/templates/tg-bots.json" > "$REG"
fi
if [ ! -s "$REG" ]; then printf '{"bots":[{"id":"primary","label":"CI","envFile":"%s/.opencode/tg.env"}]}\n' "$HOME" > "$REG"; fi
chmod 600 "$REG" 2>/dev/null || true
# R3030（D2）：primary 的 token/chat 之前由 shell `printf` 原样写盘，控制字符
# （尤其换行）会伪造第二行 TG_BOT_TOKEN / TG_ALLOWED_CHAT：桥 parseEnvText
# 最后一行胜出，注册表去重却只看声明的 id，实际轮询凭据/白名单与登记表分叉。
# 与 Python 侧 R3022 共用同一控制字符集；在任何截断/写入之前 fail closed。
env_value_guard() {
  local key="$1" value="$2"
  # grep 按行处理，输入里的换行只会拆行而不会被 [[:cntrl:]] 命中；用与
  # Python 侧 ENV_CONTROL_RE 完全相同的 ord(c) 判据逐字符检查整串。
  if ! printf '%s' "$value" | python3 -c 'import sys; sys.exit(1 if any(ord(c) < 32 or ord(c) == 127 for c in sys.stdin.read()) else 0)'; then
    echo "::error::bot primary: $key contains control characters; env values must be single-line"
    exit 1
  fi
}
env_value_guard TG_BOT_TOKEN "${TG_BOT_TOKEN:-}"
env_value_guard TG_ALLOWED_CHAT "${TG_ALLOWED_CHAT:-}"
env_value_guard TG_PUSH_CHAT "${TG_PUSH_CHAT:-}"
if [ -n "${TG_BOT_TOKEN:-}" ]; then
  # R3048（D2）：旧写法 `: >` 先截断再逐行 append，中途 SIGKILL/写盘失败会
  # 留下空或半行 tg.env，而注册表 primary 条目照写 —— 下一轮桥读不到 token，
  # 且 tokenless 状态可能被 run-end snapshot 回推覆盖好凭据。与同文件 Python
  # write_env() 同口径：同目录临时文件 + 0600 + mv -f 原子替换；任一步失败
  # 清临时文件并 fail closed，旧 tg.env 一个字节都不动。
  tmp_env=$(mktemp "$HOME/.opencode/tg.env.tmp.XXXXXX") || {
    echo "::error::bot primary: cannot create temp env file"
    exit 1
  }
  if ! {
    printf 'TG_BOT_TOKEN=%s\n' "$TG_BOT_TOKEN"
    if [ -n "${TG_ALLOWED_CHAT:-}" ]; then printf 'TG_ALLOWED_CHAT=%s\n' "$TG_ALLOWED_CHAT"; fi
    if [ -n "${TG_PUSH_CHAT:-}" ]; then printf 'TG_PUSH_CHAT=%s\n' "$TG_PUSH_CHAT"; fi
  } > "$tmp_env"; then
    rm -f "$tmp_env"
    echo "::error::bot primary: failed to write temp env file"
    exit 1
  fi
  chmod 600 "$tmp_env" || {
    rm -f "$tmp_env"
    echo "::error::bot primary: failed to chmod temp env file"
    exit 1
  }
  mv -f "$tmp_env" "$HOME/.opencode/tg.env" || {
    rm -f "$tmp_env"
    echo "::error::bot primary: failed to replace tg.env"
    exit 1
  }
else
  # R2543：token 应跨 CI 保存。本轮若没有 secret，保留环境包恢复出来的
  # tg.env（旧行为会 `: >` 清空 token，主 Bot 直接失联）。
  [ -f "$HOME/.opencode/tg.env" ] || : > "$HOME/.opencode/tg.env"
  if [ ! -s "$HOME/.opencode/tg.env" ]; then
    echo "::warning::TG_BOT_TOKEN missing and no restored primary tg.env; primary bot will run without a token"
  fi
fi
chmod 600 "$HOME/.opencode/tg.env"
# bot env files + registry merge (2026-10-23): add bots **without touching code**.
# Sources, in order:
#   • TG_BOT3_TOKEN / TG_BOT4_TOKEN (legacy secrets, kept working)
#   • TG_BOTS_EXTRA: one JSON secret with an array of {id,label,token,allowedChat?,pushChat?}
#     — add/rotate any number of bots in one place.
#   • any pre-existing tg-bot<id>.env file (restored from the environment snapshot)
# Every token is written to a 0600 env file (R2543: now included in private
# environment packages so tokens survive across CI runs), then the registry
# is merged atomically instead of being overwritten. Entry discovery in the bridge entry
# additionally picks up tg-bot*.env files, so a single dropped file is enough.
export TG_BOTS_EXTRA="${TG_BOTS_EXTRA:-}"
python3 - <<'PY'
import json, os, re, tempfile
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

home = os.path.expanduser("~")
reg_path = f"{home}/.config/opencode/tg-bots.json"
allowed = os.environ.get("TG_ALLOWED_CHAT", "")
push = os.environ.get("TG_PUSH_CHAT", "")
# R3030（D2）：legacy TG_BOT3/4_TOKEN 与注册表 label 此前也经 write_env()
# 原样写盘，和 TG_BOTS_EXTRA 是同一类 env 注入。净化真源移到所有写盘之前，
# primary/legacy/extras 共用，避免「先写后校验」或某条路径漏检。
ENV_CONTROL_RE = re.compile(r"[\x00-\x1f\x7f]")

def env_value_safe(value, field, bid):
    s = str(value)
    if ENV_CONTROL_RE.search(s):
        print(f"::error::bot {bid}: {field} contains control characters; env values must be single-line")
        raise SystemExit(1)
    return s

# R2593（D4）：legacy TG_BOT3/4_TOKEN 曾无条件覆盖 env-sync 还原的 env 文件。
# 运营者用 /addbots 换的新 token 会在下一轮被旧 secret 顶回去（bot3 Unauthorized
# 就这么复现）。来源优先级改为：
#   · 还原的 env 文件 = 运营者最近一次 /addbots 的状态，默认保留；
#   · secret 与还原 token 不同时先做 getMe 校验：secret 明确可用才覆盖，
#     被 Telegram 拒绝或网络不可达时保留还原 token；
#   · TG_BOT_SECRET_OVERRIDE=1 强制 secret（运营者明确用 GitHub secret 轮换）；
#   · TG_TOKEN_PROBE=0 关闭校验（测试/离线环境）。
# TG_BOTS_EXTRA 是显式轮换入口，仍然无条��覆盖（见下方）。
secret_override = os.environ.get("TG_BOT_SECRET_OVERRIDE", "").strip().lower() in ("1", "true", "yes", "on")
probe_enabled = os.environ.get("TG_TOKEN_PROBE", "1").strip().lower() not in ("0", "false", "no", "off")

def probe_token(token):
    """getMe：('valid', bot_id) / ('invalid', desc) / ('unknown', why)。"""
    try:
        req = urllib.request.Request(f"https://api.telegram.org/bot{token}/getMe", method="GET")
        with urllib.request.urlopen(req, timeout=5) as r:
            j = json.loads(r.read(65536))
        if j.get("ok") and isinstance(j.get("result"), dict):
            return ("valid", str(j["result"].get("id") or ""))
        return ("invalid", str(j.get("description") or "not ok")[:80])
    except urllib.error.HTTPError as e:
        try:
            j = json.loads(e.read(65536))
            return ("invalid", str(j.get("description") or f"HTTP {e.code}")[:80])
        except Exception:
            return ("invalid", f"HTTP {e.code}")
    except Exception as e:
        return ("unknown", type(e).__name__)

def read_env_token(path):
    try:
        for line in open(path, encoding="utf-8"):
            if line.startswith("TG_BOT_TOKEN="):
                return line.split("=", 1)[1].strip()
    except OSError:
        return ""
    return ""

def read_json(p, default):
    try:
        with open(p, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return default

# R3004（D4）：注册表合并末尾会原子覆盖 reg_path。过去 read_json 把「文件
# 损坏/无权限/结构非法」一律吞成 {"bots": []}，于是损坏的注册表里那种
# envFile 不匹配 tg-bot*.env 自动发现规则的 bot 会被静默删除，日志只有
# 正常的 "bot registry: 1 bot(s)"。文件不存在仍是首次安装的正常路径；
# 文件存在但读不出来时必须 fail closed，绝不拿空表覆盖。
def read_registry(path):
    if not os.path.exists(path):
        return {"bots": []}
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except Exception as e:
        print(f"::error::bot registry unreadable: {path} ({e}); refusing to overwrite")
        raise SystemExit(1)
    if isinstance(data, list):
        data = {"bots": data}
    if not isinstance(data, dict) or not isinstance(data.get("bots", []), list):
        print(f"::error::bot registry has no bots array: {path}; refusing to overwrite")
        raise SystemExit(1)
    return data

data = read_registry(reg_path)
bots = [b for b in data.get("bots", []) if isinstance(b, dict) and str(b.get("id", "")).strip()]
by = {str(b["id"]).lower(): b for b in bots}

def put(bot):
    bid = re.sub(r"[^a-z0-9_-]", "", str(bot.get("id", "")).lower())
    if not bid or len(bid) > 24:
        return
    bot["id"] = bid
    # R2549（D4）：**合并**而非整条替换。旧实现 `by[bid] = bot` 会把恢复/早先写入的
    # `queueCardOwner: false` 丢掉；判据侧缺字段默认 True（见 tg-bridge registerBot），
    # 于是 bot3/bot4 token 一旦有效，两个 Bot 都会建队列置顶卡 → 同一聊天两条卡互相 400。
    # 保留既有字段，仅用本次显式提供的字段覆盖。
    merged = dict(by.get(bid) or {})
    merged.update(bot)
    # 防御：注册表是索引，不是凭据库；旧版本若误把 token 写进来，合并时清掉。
    merged.pop("token", None)
    # 非主 Bot 默认不拥有队列卡；显式值优先（TG_BOTS_EXTRA 可传 queueCardOwner）。
    if bid != "primary" and "queueCardOwner" not in merged:
        merged["queueCardOwner"] = False
    by[bid] = merged

def write_env(path, token, allowed_chat, push_chat, label=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(f"TG_BOT_TOKEN={token}\n")
        f.write(f"TG_ALLOWED_CHAT={allowed_chat}\n")
        f.write(f"TG_PUSH_CHAT={push_chat}\n")
        if label:
            f.write(f"TG_BOT_LABEL={label}\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)

put({"id": "primary", "label": by.get("primary", {}).get("label", "CI"), "envFile": f"{home}/.opencode/tg.env"})

legacy = []
for n in ("3", "4"):
    tok = os.environ.get(f"TG_BOT{n}_TOKEN", "").strip()
    bid = f"bot{n}"
    envp = f"{home}/.config/opencode/tg-bot{n}.env"
    legacy.append((n, bid, envp, tok, read_env_token(envp)))

# 冲突 token 一次性并行探测（最多 4 个），避免 restore 被串行 5s 超时拖慢。
to_probe = set()
for n, bid, envp, tok, env_tok in legacy:
    if tok and env_tok and tok != env_tok and not secret_override and probe_enabled:
        to_probe.add(tok)
        to_probe.add(env_tok)
probes = {}
if to_probe:
    with ThreadPoolExecutor(max_workers=min(8, len(to_probe))) as ex:
        for t, res in zip(to_probe, ex.map(probe_token, to_probe)):
            probes[t] = res

for n, bid, envp, tok, env_tok in legacy:
    if not tok:
        if os.path.isfile(envp):
            print(f"bot{n} env present (no CI secret this run)")
        else:
            print(f"::warning::TG_BOT{n}_TOKEN missing; bot{n} will run without a token")
            by.pop(bid, None)
        continue
    label = str(by.get(bid, {}).get("label") or bid)
    keep_env = False
    why = ""
    if env_tok and env_tok != tok and not secret_override:
        sk, sd = probes.get(tok, ("unknown", "probe disabled"))
        ek, ed = probes.get(env_tok, ("unknown", "probe disabled"))
        if not probe_enabled:
            keep_env, why = True, "token probe disabled"
        elif sk == "valid" and ek == "valid":
            # 两个都可用：同一 Bot = 轮换后的新旧 token，保留运营者最近一次
            # /addbots 的还原值；不同 Bot = 明确换号，尊重 secret。
            if sd and ed and sd != ed:
                keep_env, why = False, f"secret is a different bot ({sd} != {ed})"
            else:
                keep_env, why = True, "both valid; kept restored"
        elif sk == "valid":
            keep_env, why = False, f"restored token rejected ({ek}: {ed})"
        elif sk == "invalid":
            keep_env, why = True, f"secret rejected by Telegram ({sd})"
        else:
            keep_env, why = True, f"secret probe unavailable ({sd})"
    if keep_env:
        print(f"bot{n} token: kept restored env ({why}); set TG_BOT_SECRET_OVERRIDE=1 to force the secret")
        put({"id": bid, "label": label, "envFile": envp, "noFallback": True})
        continue
    # R3030：legacy token / allowed / push / 注册表 label 同样逐行写盘，统一净化。
    write_env(envp,
              env_value_safe(tok, "token", bid),
              env_value_safe(allowed, "allowedChat", bid),
              env_value_safe(push, "pushChat", bid),
              env_value_safe(label, "label", bid))
    put({"id": bid, "label": label, "envFile": envp, "noFallback": True})
    if env_tok and env_tok != tok:
        print(f"bot{n} secret env written (replaced restored token: {why or 'override'})")
    else:
        print(f"bot{n} secret env written")

# R3022/R3030：env 是逐行 KEY=VALUE；TG_BOTS_EXTRA 直接来自 JSON secret，
# 控制字符会伪造额外 env 行。净化真源已移到 Python 块开头，primary/legacy/
# extras 共用同一 fail-closed 判据，写盘前统一拒绝。
raw = os.environ.get("TG_BOTS_EXTRA", "").strip()
if raw:
    try:
        j = json.loads(raw)
        extras = j.get("bots", []) if isinstance(j, dict) else j
        if not isinstance(extras, list):
            raise ValueError("expected a JSON array or {bots:[...]}")
    except Exception as e:
        extras = []
        print(f"::warning::TG_BOTS_EXTRA ignored (invalid JSON): {e}")
    for item in extras:
        if not isinstance(item, dict) or not str(item.get("token", "")).strip():
            print("::warning::TG_BOTS_EXTRA entry skipped (missing id/token)")
            continue
        bid = re.sub(r"[^a-z0-9_-]", "", str(item.get("id", "")).lower())
        if not bid:
            print("::warning::TG_BOTS_EXTRA entry skipped (invalid id)")
            continue
        # R3118（D4）：put() 对 >24 字 id 静默 return，但旧顺序先 write_env 再
        # put，超长 id 会打出 "secret env written" 后从注册表消失，桥也因同一
        # 上限过滤自动发现 → Bot 永远不上线。写盘前先拒绝，且不留 env。
        if len(bid) > 24:
            print(f"::warning::TG_BOTS_EXTRA entry skipped (id too long: {len(bid)} > 24)")
            continue
        file_id = bid[3:] if bid.startswith("bot") and len(bid) > 3 else bid
        envp = os.path.expanduser(item.get("envFile") or f"{home}/.config/opencode/tg-bot{file_id}.env")
        label = env_value_safe(item.get("label") or bid, "label", bid)
        token = env_value_safe(str(item["token"]).strip(), "token", bid)
        allowed_chat = env_value_safe(str(item.get("allowedChat") or allowed), "allowedChat", bid)
        push_chat = env_value_safe(str(item.get("pushChat") or push), "pushChat", bid)
        write_env(envp, token, allowed_chat, push_chat, label)
        entry = {"id": bid, "label": label, "envFile": envp, "noFallback": True}
        # R2549：允许一次性接入多个 Bot 时显式指定队列卡归属；缺省由 put() 设为 False。
        if isinstance(item.get("queueCardOwner"), bool):
            entry["queueCardOwner"] = item["queueCardOwner"]
        put(entry)
        print(f"bot {bid} secret env written (TG_BOTS_EXTRA)")


# Pre-existing tg-bot*.env files (restored snapshot) join the registry automatically.
for d in (f"{home}/.config/opencode", f"{home}/.opencode"):
    try:
        names = sorted(os.listdir(d))
    except OSError:
        continue
    for n in names:
        m = re.match(r"^tg-bot([a-z0-9_-]{1,24})\.env$", n, re.I)
        if not m:
            continue
        sfx = m.group(1).lower()
        bid = sfx if sfx.startswith("bot") else f"bot{sfx}"
        if bid in by:
            continue
        envp = f"{d}/{n}"
        ok, label = False, bid
        try:
            for line in open(envp, encoding="utf-8"):
                if line.startswith("TG_BOT_TOKEN=") and line.split("=", 1)[1].strip():
                    ok = True
                if line.startswith("TG_BOT_LABEL=") and line.split("=", 1)[1].strip():
                    label = line.split("=", 1)[1].strip()
        except OSError:
            continue
        if ok:
            try:
                os.chmod(envp, 0o600)
            except OSError:
                pass
            put({"id": bid, "label": label, "envFile": envp, "noFallback": True})

# Drop entries whose env file vanished: a registered-but-tokenless bot just logs
# MISSING every boot and never answers (the recurring bot4 complaint).
keep = {}
for bid, b in by.items():
    p = b.get("envFile")
    if bid == "primary" or not p:
        keep[bid] = b
        continue
    try:
        txt = open(os.path.expanduser(p), encoding="utf-8").read()
    except OSError:
        print(f"bot registry: drop {bid} (env file missing: {p})")
        continue
    if "TG_BOT_TOKEN=" not in txt:
        print(f"bot registry: drop {bid} (no token in env file)")
        continue
    keep[bid] = b

# Same token must never be polled by two bots: Telegram returns 409 for both and
# the later one silently receives nothing (bot4 symptom on 2026-10-23: the
# TG_BOT3_TOKEN and TG_BOT4_TOKEN secrets hold the same value).
import hashlib
# R3034（D4）：dedup 丢弃条目过去只从注册表移除，凭据文件仍留在自动发现
# 目录里；下一次 restore / bridge 自动发现会把被丢弃的 bot 重新纳入候选，
# 造成「注册表不要这个轮询者、实际却可能选中它」的分叉。记录被丢弃条目的
# env 路径，dedup 完成后只清理自动发现目录 tg-bot*.env 的孤儿，且必须没有
# 任何保留条目引用它，避免删掉运营者持有的自定义凭据文件。
orphan_envs = set()
seen_tok = {}
seen_bid = {}
dedup = {}
# R3137（D4）：桥 readRegistry 在去重前把 primary 归一到首位（R3127），同 token /
# 同 bot id 冲突由 primary 胜出。restore 过去按注册表原序先到先得：primary 排在
# bot3 后面时会被丢掉，注册表留下一个 setup 必然丢弃的 bot3，primary 的
# label/pushChat 等元数据也一起丢失。这里与桥同口径，primary 先处理；其余条目
# 仍保持注册表顺序。
ordered = sorted(keep.items(), key=lambda kv: 0 if kv[0] == "primary" else 1)
for bid, b in ordered:
    p = b.get("envFile")
    tok = ""
    if p:
        try:
            for line in open(os.path.expanduser(p), encoding="utf-8"):
                if line.startswith("TG_BOT_TOKEN="):
                    tok = line.split("=", 1)[1].strip()
                    break
        except OSError:
            tok = ""
    if tok:
        h = hashlib.sha256(tok.encode()).hexdigest()
        if h in seen_tok:
            print(f"::warning::bot registry: drop {bid} (duplicate token of {seen_tok[h]}; set a distinct token secret)")
            if p:
                orphan_envs.add(os.path.expanduser(p))
            continue
        seen_tok[h] = bid
        # R2947（D4）：token 的数字前缀就是 Telegram bot id。与 add-bots.sh /
        # 桥的 R2571 单轮询者判据保持一致：换了 secret 但仍是同一个 bot 时，
        # 两个条目会同时 getUpdates → 双方 409、后启动的静默收不到消息。
        # R3137：primary 先处理（与桥 R3127 同口径），其余按注册表顺序保留。
        tid = tok.split(":", 1)[0].strip()
        if tid.isdigit():
            if tid in seen_bid and seen_bid[tid] != bid:
                print(f"::warning::bot registry: drop {bid} (Telegram bot id {tid} already polled by {seen_bid[tid]}; rotate the token under that id instead)")
                if p:
                    orphan_envs.add(os.path.expanduser(p))
                continue
            seen_bid[tid] = bid
    dedup[bid] = b
keep = dedup

# R3034（D4）：删除被丢弃条目的孤儿 env。只碰自动发现目录下、名字匹配
# tg-bot*.env 且没有被任何保留条目引用的文件；best-effort，失败不阻塞。
# 告警只带文件名不带 token，避免凭据进公开日志。
kept_envs = {os.path.expanduser(b.get("envFile") or "") for b in keep.values()}
discover_dirs = (f"{home}/.config/opencode", f"{home}/.opencode")
for p in sorted(orphan_envs):
    if not p or p in kept_envs or os.path.dirname(p) not in discover_dirs:
        continue
    if not re.fullmatch(r"tg-bot[a-z0-9_-]{1,24}\.env", os.path.basename(p), re.I):
        continue
    try:
        os.unlink(p)
        print(f"::warning::bot registry: removed orphan env {os.path.basename(p)} of dropped bot")
    except OSError:
        pass

out = {"bots": list(keep.values())}
fd, tmp = tempfile.mkstemp(prefix=".tg-bots.", dir=os.path.dirname(reg_path), text=True)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(out, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(tmp, 0o600)
os.replace(tmp, reg_path)
print(f"bot registry: {len(keep)} bot(s) -> {', '.join(keep)}")
PY
# Web search without an interactive prompt: CI sessions have no one to answer
# "choose a provider" (every search was cancelled with 'Web search cancelled').
# Exa is a public MCP endpoint and works without a key; pin it globally.
CFGJSON="$HOME/.config/opencode/opencode.json"
if [ ! -s "$CFGJSON" ]; then
  printf '{"$schema":"https://opencode.ai/config.json","websearch":{"provider":"exa"}}\n' > "$CFGJSON"
fi
if command -v jq >/dev/null 2>&1; then
  tmp=$(mktemp)
  jq '.websearch = ((.websearch // {}) + {provider: ((.websearch.provider) // "exa")})' "$CFGJSON" > "$tmp" 2>/dev/null && mv "$tmp" "$CFGJSON" || rm -f "$tmp"
fi
chmod 600 "$CFGJSON" 2>/dev/null || true
# R648：tar 不保留空目录，snapshot gitdir 的 refs/ 会在跨 run 还原时丢失；
# 随后 native snapshot 把 gitdir 判成 unreadable，产生 rebuilding/failed capture 风暴。
# 只给看起来像 gitdir 的二级目录补 refs/，不动对象/索引。
snap_root="$HOME/.local/share/opencode/snapshot"
if [ -d "$snap_root" ]; then
  find "$snap_root" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | while IFS= read -r d; do
    if [ -f "$d/HEAD" ] && [ -d "$d/objects" ]; then
      mkdir -p "$d/refs"
    fi
  done
fi
# R2763: DB 里 snapshot.start/end 引用的对象（tree）可能没有 ref（refs/ 为空），
# 对 gitdir 跑 gc 就会把文件历史剪掉。启动前把它们挂到 refs/opencode/*，
# 只增 ref、幂等；失败不阻塞启动。
if [ -f "$GITHUB_WORKSPACE/.github/scripts/pin-snapshot-refs.sh" ]; then
  bash "$GITHUB_WORKSPACE/.github/scripts/pin-snapshot-refs.sh" || \
    echo "::warning::snapshot pins failed; native snapshot history may be pruned"
fi
