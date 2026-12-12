#!/usr/bin/env bash
# R2649 (operator: "在连续两次429后自动创建新会话，切换并且注入：
# 阅读（原会话id）对话历史，继续任务 的提示词").
# R2675 (operator: "没有429的会话不需要换会话，多条会话同时429连续两轮时只换
# 先429（时间戳）的那个"): the old writer queued a rollover for EVERY bound bot
# session, including sessions that never hit 429. The plugin log cannot identify
# them (session ids are truncated), so auto-continue records durable per-session
# evidence under ~/.config/opencode (full sid + first/last 429 timestamps + run
# id). This script joins that evidence with the sessions currently bound to a
# bot, counts quota rounds per session, and writes exactly ONE request.
# R2700 (operator: "改成1就换会话，重置为0，同时显示两个计数器"): switch as soon
# as a bound session has 429 evidence this round (streak >= 1); after writing the
# request reset that session's streak to 0. Still one request per round — the
# earliest first-429 session wins, the rest wait for later rounds.
# R2797 (operator: "还是没有429换会话/重启ci"): a rollover-created successor
# whose injected seed prompt immediately 429'd must NOT chain another rollover.
# That synthetic 429 (userInitiated=false) is the DOA signal; resume-once owns
# exactly one recovery attempt via ~/.config/opencode/rollover-seeds/<sid>.json.
# Legacy evidence without an explicit userInitiated field keeps the old behavior.
# R2814 (operator: "先修429换会话问题，全面排查"): "immediately" must be proven,
# not assumed from a 24h marker. The guard now requires the durable first429At
# to fall inside the seed's own first-turn window (and attempts<1). Otherwise a
# successor that ran healthily for hours is misclassified as DOA forever.
# R2915 (operator: "1个活跃会话：第一次429：换IP，如果直接第二次429，就换ip+会话；
# 多个活跃会话，谁先429（绝对时间戳）就换谁会话并且换IP"):
#   * the first 429 on a lone session only rotates the exit IP. The workflow's
#     egress stop/relay (or hot switch) already does that; this writer must NOT
#     switch the session yet;
#   * the SAME session's second consecutive 429 switches IP + session. The
#     per-session `streak` is recorded by auto-continue in the evidence file,
#     because a hot switch can produce several 429s inside one CI run before
#     this script is even called once. Legacy evidence without `streak` falls
#     back to the post-increment ROLLOVER_429_COUNTER;
#   * multiple ACTIVE sessions on one exit: whichever one 429s first (earliest
#     absolute first429At) switches immediately together with the IP rotation;
#     it does not need a second consecutive 429. Leftovers are deferred across
#     runs exactly as R2914 established. The single-session second-429 rule
#     applies only when exactly one active session remains on that exit.
# R3784 (operator: "429判定应该是单出口活跃会话数"): "multiple" means multiple
# ACTIVE sessions on the SAME exit, not across all exits. The bridge records
# each session's lane in exit-assign-<bot>.json (lane 0 = canonical); a session
# alone on its lane follows the single-session rule even when other lanes have
# active sessions. Only a shared lane switches on its first 429.
# 429 is session+IP scoped, NOT a provider-account cooldown: `retry_after` is
# observation only and never blocks a rollover/seed (R2914 part 2 is revoked).
# R2914 part 1 (durable deferred multi-candidate leftovers, one per round,
# invalidated by a healthy turn) is retained in full.
#
# The request lives under $HOME/.config/opencode so the environment snapshot
# (env-sync / release pack) carries it across the CI restart. It is intentionally
# NOT under /tmp, which does not survive a run.
#
# Usage: write-rollover-requests.sh [reason]
# Env:   ROLLOVER_REQUEST_DIR     (default $HOME/.config/opencode/rollover-requests)
#        QUOTA_429_EVIDENCE_PATH  (default $HOME/.config/opencode/quota-429-evidence.json)
#        QUOTA_429_STREAKS_PATH   (default $HOME/.config/opencode/quota-429-streaks.json)
#        GITHUB_RUN_ID            current run (evidence freshness)
#        ROLLOVER_429_COUNTER     post-increment 429 counter (single-session gate)
#        ROLLOVER_ON_429=0        disables writing entirely
set +eu

# R2668 follow-up: Actions logs are world-readable. Never echo a complete
# session id; keep the same 8-character prefix used by run-opencode.sh.
redact_sid() {
  printf '%s' "$1" | sed -E 's/^(ses_[A-Za-z0-9_-]{4})[A-Za-z0-9_-]+$/\1…/'
}

REASON="${1:-429-streak-1}"
if [ "${ROLLOVER_ON_429:-1}" = "0" ]; then
  echo "rollover disabled (ROLLOVER_ON_429=0)"
  echo "rollover_triggered=0"
  exit 0
fi

CFG="$HOME/.config/opencode"
DIR="${ROLLOVER_REQUEST_DIR:-$CFG/rollover-requests}"
EVIDENCE="${QUOTA_429_EVIDENCE_PATH:-$CFG/quota-429-evidence.json}"
STREAKS="${QUOTA_429_STREAKS_PATH:-$CFG/quota-429-streaks.json}"
SEED_DIR="${ROLLOVER_SEED_DIR:-$CFG/rollover-seeds}"
# R2914: a deferred candidate survives across runs, but not forever. The clock
# is the latest real 429 (evidence.last429At), so an outage that keeps hitting
# 429 stays eligible; a stale counter from days ago does not.
DEFERRED_TTL_MS="${ROLLOVER_DEFERRED_TTL_MS:-86400000}"
case "$DEFERRED_TTL_MS" in ''|*[!0-9]*) DEFERRED_TTL_MS=86400000 ;; esac
[ "$DEFERRED_TTL_MS" -gt 0 ] || DEFERRED_TTL_MS=86400000
# R2814: a seed marker only suppresses a rollover when the 429 is still the
# seed's own first turn. A successor that ran healthily for hours is not DOA.
# The window is generous enough for queue/startup delays but far below the old
# 24h marker lifetime that swallowed the 2026-11-18 20:37 normal quota 429.
SEED_DOA_WINDOW_MS="${ROLLOVER_SEED_DOA_WINDOW_MS:-600000}"
case "$SEED_DOA_WINDOW_MS" in ''|*[!0-9]*) SEED_DOA_WINDOW_MS=600000 ;; esac
[ "$SEED_DOA_WINDOW_MS" -gt 0 ] || SEED_DOA_WINDOW_MS=600000
[ "$SEED_DOA_WINDOW_MS" -le 3600000 ] || SEED_DOA_WINDOW_MS=3600000
# R2780: reuse the exact "can the bridge consume this request now?" gate so a
# stopped/halted/offline Bot cannot monopolize the one request per round.
_RO_PENDING="$(dirname "$0")/rollover-pending.sh"
[ -f "$_RO_PENDING" ] && . "$_RO_PENDING" 2>/dev/null || true
[ -d "$CFG" ] || { echo "rollover: no $CFG; skip"; echo "rollover_triggered=0"; exit 0; }
if ! mkdir -p "$DIR" 2>/dev/null; then
  echo "::warning::rollover: cannot create request dir $DIR"
  echo "rollover_triggered=0"
  exit 0
fi

TS=$(date +%s%3N)
RUN="${GITHUB_RUN_ID:-}"

# Collect only sessions currently bound to a Bot. Sessions that are not bound
# have nothing to switch, and sessions that left the registry (already switched)
# must not keep an old streak alive.
SIDS=$(
  for st in "$CFG"/tg-chats.json "$CFG"/tg-chats-*.json; do
    [ -f "$st" ] || continue
    # R3085（D9）：unbound Bot 的 front/pinned 只是历史记录，不参与换会话。
    if [ "$(jq -r '.sessionMode // empty' "$st" 2>/dev/null || true)" = "unbound" ]; then
      echo "rollover: skip $(basename "$st") (sessionMode=unbound)" >&2
      continue
    fi
    # R2650: the per-Bot toggle lives in that Bot's state file (missing = on).
    # A Bot turned off via the TG menu must not get a switch request at all.
    # NB: do NOT use jq's `//` here — `false // true` is true in jq.
    if [ "$(jq -r '.rollover429' "$st" 2>/dev/null || true)" = "false" ]; then
      echo "rollover: skip $(basename "$st") (rollover429=false)" >&2
      continue
    fi
    sid=$(jq -r '.front // empty' "$st" 2>/dev/null || true)
    case "$sid" in ses_*) ;; *) sid=$(jq -r '.pinned // empty' "$st" 2>/dev/null || true) ;; esac
    # R2651: only the exact session-id shape may become a filename. A corrupt
    # or forged `front` containing `/` or `..` would otherwise make the write
    # land outside the request directory.
    case "$sid" in
      ses_*) ;;
      *) continue ;;
    esac
    case "$sid" in
      *[!A-Za-z0-9_-]*) echo "rollover: skip unsafe session id $(printf '%s' "$sid" | cut -c1-8)…" >&2 ;;
      *) printf '%s\n' "$sid" ;;
    esac
  done | awk 'NF && !seen[$0]++'
)
if [ -z "$SIDS" ]; then
  echo "rollover: no bound session in $CFG; skip"
  echo "rollover_triggered=0"
  exit 0
fi

# Previous per-session streaks (durable across runs, like the evidence file).
PREV='{}'
if [ -f "$STREAKS" ]; then
  PREV=$(jq -c 'if type == "object" then . else {} end' "$STREAKS" 2>/dev/null || true)
fi
[ -n "$PREV" ] || PREV='{}'

# R2914: one tolerant snapshot for deferred promotion, healthy-turn filtering
# and the provider gate. A corrupt file reads as {} (never abort the round).
EVID_JSON='{}'
if [ -s "$EVIDENCE" ]; then
  EVID_JSON=$(jq -c 'if type == "object" then . else {} end' "$EVIDENCE" 2>/dev/null || true)
fi
[ -n "$EVID_JSON" ] || EVID_JSON='{}'

# Rebuild from the current bound set only: a session without 429 evidence in
# THIS run gets no entry (streak broken), regardless of older evidence.
NEW=$(jq -cn --argjson ts "$TS" --arg run "$RUN" '{updatedAt:$ts,run:$run,sessions:{}}')
while IFS= read -r sid; do
  [ -n "$sid" ] || continue
  # Evidence is fresh only when it was written by the current workflow run.
  EV=$(jq -c --arg sid "$sid" --arg run "$RUN" \
    '.sessions[$sid]? // empty | select((.run // "") == $run)' "$EVIDENCE" 2>/dev/null || true)
  if [ -n "$EV" ]; then
    EV_FIRST=$(printf '%s' "$EV" | jq -r '.first429At // 0' 2>/dev/null || echo 0)
    EV_LAST=$(printf '%s' "$EV" | jq -r '.last429At // 0' 2>/dev/null || echo 0)
    # R2915: auto-continue counts consecutive 429s per session. Within one hot
    # switch CI run this is the only per-session count that advances; the global
    # CI_429_STREAK is evaluated after the run and may still be 0.
    EV_STREAK=$(printf '%s' "$EV" | jq -r '.streak // 0' 2>/dev/null || echo 0)
    EV_USER=$(printf '%s' "$EV" | jq -r '.userInitiated == true' 2>/dev/null || echo false)
    # R2893: a rollover/CI-recovery prompt is not a real user turn, but its 429
    # is the work currently in flight. Persist it so the request may bypass a
    # stopped Bot's loop gate (halt still wins).
    EV_CONT=$(printf '%s' "$EV" | jq -r '.continuation == true' 2>/dev/null || echo false)
    # R2797: distinguish "explicitly synthetic" (false) from legacy evidence
    # that predates R2795 and has no userInitiated field at all.
    EV_USER_KNOWN=$(printf '%s' "$EV" | jq -r 'has("userInitiated")' 2>/dev/null || echo false)
    # R3142: the plugin writes continuation on every fresh evidence entry. An
    # explicit false is authoritative (a healthy turn started a new quota
    # sequence); only legacy evidence without the field may inherit PREV.
    EV_CONT_KNOWN=$(printf '%s' "$EV" | jq -r 'has("continuation")' 2>/dev/null || echo false)
    # R2914: the same session produced a healthy turn after its latest 429 ->
    # the quota sequence is over for it; never spend a switch on it.
    EV_HEALTHY=$(printf '%s' "$EV" | jq -r '.healthyAt // 0' 2>/dev/null || echo 0)
    case "$EV_FIRST" in ''|*[!0-9]*) EV_FIRST=0 ;; esac
    case "$EV_LAST" in ''|*[!0-9]*) EV_LAST=0 ;; esac
    case "$EV_HEALTHY" in ''|*[!0-9]*) EV_HEALTHY=0 ;; esac
    case "$EV_STREAK" in ''|*[!0-9]*) EV_STREAK=0 ;; esac
    if [ "$EV_LAST" -gt 0 ] && [ "$EV_HEALTHY" -ge "$EV_LAST" ]; then
      UPDATED=$(printf '%s' "$NEW" | jq -c --arg sid "$sid" 'del(.sessions[$sid])' 2>/dev/null)
      [ -n "$UPDATED" ] && NEW="$UPDATED"
      echo "rollover: skip $(redact_sid "$sid") (healthy turn after its latest 429; no switch needed)" >&2
    else
      UPDATED=$(printf '%s' "$NEW" | jq -c --argjson prev "$PREV" --arg sid "$sid" --argjson first "$EV_FIRST" --argjson last "$EV_LAST" --argjson evstreak "$EV_STREAK" --argjson user "$EV_USER" --argjson cont "$EV_CONT" --argjson known "$EV_USER_KNOWN" --argjson contknown "$EV_CONT_KNOWN" --arg run "$RUN" '
        (($prev.sessions // {})[$sid] // {}) as $p
        | .sessions[$sid] = {
            # R2915: the plugin records the authoritative consecutive count, so
            # never advance it just because the writer runs twice in one run
            # (hot switch + round end). For legacy evidence without `streak`,
            # count a new last429At once and otherwise keep the previous count.
            streak:
              (if $evstreak > 0 then $evstreak
               elif $last > ($p.last429At // 0) then ([ ($p.streak // 0) + 1, 1 ] | max)
               else ([ ($p.streak // 0), 1 ] | max)
               end),
            streakKnown: ($evstreak > 0 or ($p.streakKnown // false)),
            # R3162（D9）：健康回合后插件已把 first429At 重置为新序列；写入器
            # 不能再和上一序列的 PREV 取 min。证据的首个 429 晚于 PREV 的最后
            # 一个 429，只可能是新序列，必须直接采用；否则多活跃会话按
            # first429At 排序会选错会话（选到已恢复的那个），请求里的
            # first429At 也会污染通知去重与 seed 首回合窗口。
            first429At:
              (if $first > ($p.last429At // 0) then $first
               else ([ ($p.first429At // 0), $first ] | map(select(. > 0)) | min // 0)
               end),
            last429At: ([ ($p.last429At // 0), $last ] | map(select(. > 0)) | max // 0),
            # R3142: fresh evidence with explicit identity fields is the
            # authority. R3112 resets userInitiated/continuation when a healthy
            # turn ends the previous quota sequence; OR-ing PREV here resurrected
            # the old sequence and let a synthetic 429 bypass /loop stop. Keep
            # the OR only for legacy evidence that predates these fields.
            userInitiated: (if $known then $user else (($p.userInitiated // false) or $user) end),
            continuation: (if $contknown then $cont else (($p.continuation // false) or $cont) end),
            userInitiatedKnown: (($p.userInitiatedKnown // false) or $known),
            deferred: (($p.deferred // false) == true),
            deferredAt: ($p.deferredAt // 0),
            sourceRun: $run
          }' 2>/dev/null)
      [ -n "$UPDATED" ] && NEW="$UPDATED"
    fi
  else
    UPDATED=$(printf '%s' "$NEW" | jq -c --arg sid "$sid" 'del(.sessions[$sid])' 2>/dev/null)
    [ -n "$UPDATED" ] && NEW="$UPDATED"
  fi
done <<< "$SIDS"

# R2914: promote the leftovers of an earlier multi-session round even when this
# run produced no fresh 429 evidence for them (typically the Bot was stopped).
# Guard rails keep the original invariant intact:
#   * only sessions still bound to a Bot (the `SIDS` set);
#   * the durable 429 evidence entry must still exist - deleting the evidence
#     file intentionally ends the sequence (old-run ordinary evidence alone
#     never gets a `deferred` flag in the first place);
#   * no healthy turn after the latest 429 (per-session recovery);
#   * latest 429 no older than DEFERRED_TTL_MS.
if [ "$PREV" != "{}" ] && [ "$EVID_JSON" != "{}" ]; then
  MERGED=$(printf '%s' "$NEW" | jq -c \
    --argjson prev "$PREV" --argjson ev "$EVID_JSON" --arg sids "$SIDS" \
    --argjson now "$TS" --argjson ttl "$DEFERRED_TTL_MS" '
      ($sids | split("\n") | map(select(length > 0))) as $bound
      | reduce (
          (($prev.sessions // {}) | to_entries[])
          | .key as $sid | .value as $p
          | select(($p.deferred // false) == true)
          | select($bound | index($sid))
          | ((($ev.sessions // {})[$sid] // {})) as $e
          | (($e.first429At // 0) | tonumber) as $first
          | (($e.last429At // 0) | tonumber) as $last
          | (($e.healthyAt // 0) | tonumber) as $healthy
          | select($last > 0)
          | select($healthy < $last)
          | select(($now - $last) <= $ttl)
          | {sid: $sid, entry: {
              streak: ([($p.streak // 1), 1] | max),
              # R3162（D9）：deferred 合并与主线同口径：证据的首个 429 晚于
              # PREV 的最后 429 就是新序列，直接采用，不能与旧序列取 min。
              first429At:
                (if $first > ($p.last429At // 0) then $first
                 else ([($p.first429At // 0), $first] | map(select(. > 0)) | min // 0)
                 end),
              last429At: ([($p.last429At // 0), $last] | map(select(. > 0)) | max // 0),
              # R3142: a deferred candidate can outlive the sequence that made
              # it deferred. If the evidence carries explicit identity fields,
              # trust the (possibly reset) evidence instead of OR-ing PREV.
              userInitiated: (if ($e | has("userInitiated")) then ($e.userInitiated == true) else (($p.userInitiated // false) or ($e.userInitiated == true)) end),
              continuation: (if ($e | has("continuation")) then ($e.continuation == true) else (($p.continuation // false) or ($e.continuation == true)) end),
              userInitiatedKnown: (($p.userInitiatedKnown // false) or ($e | has("userInitiated"))),
              deferred: true,
              deferredAt: ($p.deferredAt // $now),
              sourceRun: ($e.run // $p.sourceRun // "")
            }}
        ) as $d (.; if .sessions[$d.sid] then . else .sessions[$d.sid] = $d.entry end)
    ' 2>/dev/null || true)
  if [ -n "$MERGED" ]; then
    NEW="$MERGED"
    DEFERRED_N=$(printf '%s' "$NEW" | jq -r '[.sessions[] | select(.deferred == true)] | length' 2>/dev/null || echo 0)
    case "$DEFERRED_N" in ''|*[!0-9]*) DEFERRED_N=0 ;; esac
    [ "$DEFERRED_N" -gt 0 ] && echo "rollover: $DEFERRED_N deferred candidate(s) carried from an earlier round"
  fi
fi

# R2700/R2769: streak >= 1 means the session has fresh 429 evidence. Order by
# the earliest first-429 (sid only as a deterministic tie-break). Exactly one
# request per invocation even when several sessions have 429 evidence.
CANDIDATES=$(printf '%s' "$NEW" | jq -c '
  [ .sessions | to_entries[]
    | select((.value.streak | type) == "number" and .value.streak >= 1)
    | select((.value.first429At | type) == "number" and .value.first429At > 0)
    | {sid: .key, first: .value.first429At, user: (.value.userInitiated == true),
       continuation: (.value.continuation == true),
       userKnown: (.value.userInitiatedKnown == true),
       deferred: (.value.deferred == true)} ]
  | sort_by([.first, .sid])' 2>/dev/null || true)
[ -n "$CANDIDATES" ] || CANDIDATES='[]'
CANDIDATE_N=$(printf '%s' "$CANDIDATES" | jq -r 'length' 2>/dev/null || echo 0)
case "$CANDIDATE_N" in ''|*[!0-9]*) CANDIDATE_N=0 ;; esac

# R2797: do not chain a rollover from the synthetic 429 produced by the previous
# rollover's seed prompt. Legacy evidence (no explicit userInitiated) keeps the
# old behavior: it may still switch. A real-user 429 (user=true) always may.
if [ -d "$SEED_DIR" ] && [ "$CANDIDATE_N" -gt 0 ]; then
  _NOW_MS=$(date +%s%3N)
  _FILTERED='[]'
  while IFS=$'\t' read -r _sid _first _user _known _cont _defer; do
    [ -n "$_sid" ] || continue
    _skip=0
    case "$_sid" in
      ses_*[!A-Za-z0-9_-]*|ses_) _skip=0 ;;
      ses_*)
        if [ "$_known" = "true" ] && [ "$_user" != "true" ]; then
          _seed="$SEED_DIR/$_sid.json"
          if [ -s "$_seed" ]; then
            _seed_at=$(jq -r '.at // 0' "$_seed" 2>/dev/null || echo 0)
            case "$_seed_at" in ''|*[!0-9]*) _seed_at=0 ;; esac
            _seed_attempts=$(jq -r '.attempts // 0' "$_seed" 2>/dev/null || echo 0)
            case "$_seed_attempts" in ''|*[!0-9]*) _seed_attempts=0 ;; esac
            case "$_first" in ''|*[!0-9]*) _first=0 ;; esac
            # R2814: only an **unconsumed** seed whose first 429 happened in the
            # seed's own turn may suppress the switch. first429At is durable and
            # survives across runs; request time would drift after a pause.
            if [ "$_seed_at" -gt 0 ] \
               && [ $((_NOW_MS - _seed_at)) -le 86400000 ] \
               && [ "$_seed_attempts" -lt 1 ] \
               && [ "$_first" -gt 0 ] \
               && [ "$_first" -ge $((_seed_at - 10000)) ] \
               && [ $((_first - _seed_at)) -le "$SEED_DOA_WINDOW_MS" ]; then
              _skip=1
            fi
          fi
        fi
        ;;
    esac
    if [ "$_skip" = 1 ]; then
      echo "rollover: skip $(redact_sid "$_sid") (synthetic 429 on rollover successor's first turn; resume-once owns the one-shot retry)" >&2
      continue
    fi
    _FILTERED=$(printf '%s' "$_FILTERED" | jq -c \
      --arg sid "$_sid" --argjson first "$_first" --argjson user "$_user" --argjson cont "$_cont" --argjson known "$_known" --argjson defer "$_defer" \
      '. + [{sid:$sid,first:$first,user:$user,continuation:$cont,userKnown:$known,deferred:$defer}]' 2>/dev/null) \
      || _FILTERED='[]'
  done <<< "$(printf '%s' "$CANDIDATES" | jq -r '.[] | [.sid, (.first|tostring), (.user|tostring), (.userKnown|tostring), (.continuation|tostring), (.deferred|tostring)] | @tsv' 2>/dev/null)"
  CANDIDATES="$_FILTERED"
  CANDIDATE_N=$(printf '%s' "$CANDIDATES" | jq -r 'length' 2>/dev/null || echo 0)
  case "$CANDIDATE_N" in ''|*[!0-9]*) CANDIDATE_N=0 ;; esac
fi

# R2780 (2026-11-18): bot6 was stopped with the earliest-429 session, so every
# round wrote a request the bridge could only keep waiting in. The active bot5
# session (later 429) never got its own request and kept hitting quota for
# 1h23m. Prefer the earliest session whose owner can consume the switch NOW;
# if none can, keep the legacy waiting request so it survives until the Bot
# resumes.
CANDIDATES_ACTIONABLE='[]'
if declare -F rollover_sid_actionable >/dev/null 2>&1; then
  while IFS=$'\t' read -r _sid _first _user _cont _defer; do
    [ -n "$_sid" ] || continue
    case "$_first" in ''|*[!0-9]*) _first=0 ;; esac
    [ "$_user" = "true" ] || _user=false
    [ "$_cont" = "true" ] || _cont=false
    [ "$_defer" = "true" ] || _defer=false
    if rollover_sid_actionable "$_sid" false "$_user" "$_cont"; then
      CANDIDATES_ACTIONABLE=$(printf '%s' "$CANDIDATES_ACTIONABLE" | jq -c \
        --arg sid "$_sid" --argjson first "$_first" --argjson user "$_user" --argjson cont "$_cont" --argjson defer "$_defer" \
        '. + [{sid:$sid,first:$first,user:$user,continuation:$cont,deferred:$defer}]' 2>/dev/null) \
        || CANDIDATES_ACTIONABLE='[]'
    fi
  done <<< "$(printf '%s' "$CANDIDATES" | jq -r '.[] | [.sid, (.first|tostring), (.user|tostring), (.continuation|tostring), (.deferred|tostring)] | @tsv' 2>/dev/null)"
else
  # Older/partial checkout without rollover-pending.sh: preserve the legacy
  # behavior (treat every candidate as actionable) instead of marking all as
  # waiting forever.
  CANDIDATES_ACTIONABLE="$CANDIDATES"
fi
ACTIONABLE_N=$(printf '%s' "$CANDIDATES_ACTIONABLE" | jq -r 'length' 2>/dev/null || echo 0)
case "$ACTIONABLE_N" in ''|*[!0-9]*) ACTIONABLE_N=0 ;; esac

POOL="$CANDIDATES"
POOL_N="$CANDIDATE_N"
CHOSEN_ACTIONABLE=0
if [ "$ACTIONABLE_N" -gt 0 ]; then
  POOL="$CANDIDATES_ACTIONABLE"
  POOL_N="$ACTIONABLE_N"
  CHOSEN_ACTIONABLE=1
  if [ "$CANDIDATE_N" -gt "$ACTIONABLE_N" ]; then
    echo "rollover: skipping $((CANDIDATE_N - ACTIONABLE_N)) waiting session(s) (stopped/halted/offline owner); active 429 session takes the switch"
  fi
fi

# R2915/R3784 (operator: "429判定应该是单出口活跃会话数"): the single-vs-multi
# decision counts ACTIVE sessions on the SAME EXIT (lane), not every active
# session. 429 is session + exit-IP scoped: with >=2 active sessions sharing an
# exit, the first 429 switches that session immediately (the shared IP is
# already burned for the others); a session alone on its exit keeps the
# single-session rule (first 429 rotates that exit's IP, the same session's
# second consecutive 429 switches). Stopped/halted/offline/other-exit sessions
# must not turn a lone exit into the multi branch.
if declare -F rollover_active_session_count >/dev/null 2>&1; then
  ACTIVE_N=$(rollover_active_session_count)
else
  # Older/partial checkout without rollover-pending.sh: bound sessions are the
  # best available activity signal.
  ACTIVE_N=$(printf '%s\n' "$SIDS" | awk 'NF { n++ } END { print n + 0 }')
fi
case "$ACTIVE_N" in ''|*[!0-9]*) ACTIVE_N=0 ;; esac
echo "rollover_active=$ACTIVE_N"

COUNTER="${ROLLOVER_429_COUNTER:-0}"
case "$COUNTER" in ''|*[!0-9]*) COUNTER=0 ;; esac

MODE=none
CHOSEN=""
ACTIVE_EXIT=0
if [ "$POOL_N" -ge 1 ]; then
  POOL_SID=$(printf '%s' "$POOL" | jq -r '.[0].sid // empty' 2>/dev/null || true)
  POOL_DEFERRED=$(printf '%s' "$POOL" | jq -r '.[0].deferred == true' 2>/dev/null || echo false)
  if [ -n "$POOL_SID" ] && declare -F rollover_active_exit_count >/dev/null 2>&1; then
    ACTIVE_EXIT=$(rollover_active_exit_count "$POOL_SID")
  else
    # Older/partial checkout without rollover-pending.sh: keep the old global
    # count instead of turning every exit into the single-session branch.
    ACTIVE_EXIT="$ACTIVE_N"
  fi
  case "$ACTIVE_EXIT" in ''|*[!0-9]*) ACTIVE_EXIT=0 ;; esac
  echo "rollover_active_exit=$ACTIVE_EXIT"
  # R3791: with no ACTIVE owner on that exit (ACTIVE_EXIT=0), the multi fallback
  # must count candidates on the SAME exit, not every candidate in the round.
  # 2026-12-12 11:29 incident: bot5 was stopped and alone on lane 1, while six
  # other candidates sat on canonical. The old `POOL_N>=2` fallback treated that
  # as multi and switched the lone session on its FIRST 429. Same-exit count 1
  # falls through to the single-session second-429 rule; >=2 keeps the R2780
  # durable waiting request for a genuinely shared (but currently stopped) exit.
  POOL_EXIT_N=0
  if [ -n "$POOL_SID" ] && declare -F _ro_exit_lane_for >/dev/null 2>&1; then
    POOL_LANE=$(_ro_exit_lane_for "$POOL_SID")
    while IFS= read -r _exit_sid; do
      [ -n "$_exit_sid" ] || continue
      [ "$(_ro_exit_lane_for "$_exit_sid")" = "$POOL_LANE" ] && POOL_EXIT_N=$((POOL_EXIT_N + 1))
    done < <(printf '%s' "$CANDIDATES" | jq -r '.[].sid // empty' 2>/dev/null)
  else
    # Older/partial checkout without rollover-pending.sh: keep the old global
    # fallback instead of changing the waiting-request behavior.
    POOL_EXIT_N="$POOL_N"
  fi
  case "$POOL_EXIT_N" in ''|*[!0-9]*) POOL_EXIT_N=0 ;; esac
  echo "rollover_candidates_exit=$POOL_EXIT_N"
  # R2914: a deferred leftover was already selected in an earlier multi round;
  # the counter gate does not apply again, otherwise it would wait forever when
  # this run has no fresh 429 (e.g. the Bot stayed stopped).
  if [ "$POOL_DEFERRED" = "true" ]; then
    MODE=deferred
    CHOSEN="$POOL_SID"
    [ -n "$CHOSEN" ] && echo "rollover: promoting the deferred 429 session from an earlier multi round"
  elif [ "$ACTIVE_EXIT" -ge 2 ] \
       || { [ "$ACTIVE_EXIT" -eq 0 ] && [ "$POOL_EXIT_N" -ge 2 ]; }; then
    # R3784: another active session shares this exit -> the first 429 on this
    # exit switches immediately; there is no need to wait for a second 429.
    # ACTIVE_EXIT=0 means every owner is stopped/halted/offline: keep the R2780
    # durable waiting request only when several candidates share THIS exit;
    # candidates on other exits must not promote a lone session to multi.
    MODE=multi
    CHOSEN="$POOL_SID"
    [ -n "$CHOSEN" ] && echo "rollover: ${ACTIVE_EXIT} active sessions on this exit (${POOL_EXIT_N} candidates); first 429 switches that session + IP (next round)"
  else
    MODE=single
    POOL_STREAK=$(printf '%s' "$NEW" | jq -r --arg sid "$POOL_SID" '.sessions[$sid].streak // 0' 2>/dev/null || echo 0)
    case "$POOL_STREAK" in ''|*[!0-9]*) POOL_STREAK=0 ;; esac
    POOL_KNOWN=$(printf '%s' "$NEW" | jq -r --arg sid "$POOL_SID" '.sessions[$sid].streakKnown // false' 2>/dev/null || echo false)
    # R2915 (operator: "第一次429：换IP；直接第二次429：换ip+会话"):
    # a lone session only switches on its SECOND consecutive 429. The first 429
    # is already handled by the workflow's egress rotation (relay or hot switch).
    # The plugin's per-session streak is authoritative. The post-increment global
    # counter is only a fallback for legacy evidence that predates `streak`
    # (otherwise a stale global counter could switch a fresh first 429).
    EFFECTIVE_STREAK="$POOL_STREAK"
    if [ "$POOL_KNOWN" != "true" ] && [ "$EFFECTIVE_STREAK" -lt "$COUNTER" ]; then
      EFFECTIVE_STREAK="$COUNTER"
    fi
    if [ "$EFFECTIVE_STREAK" -ge 2 ]; then
      CHOSEN="$POOL_SID"
      [ -n "$CHOSEN" ] && echo "rollover: single 429 session; consecutive=$EFFECTIVE_STREAK/2 reached, switching IP+session in the new round"
    else
      echo "rollover: single 429 session; first 429 already rotates the exit IP, waiting for the second consecutive 429 ($EFFECTIVE_STREAK/2)"
    fi
  fi
fi
echo "rollover_candidates=$CANDIDATE_N"
echo "rollover_actionable=$ACTIONABLE_N"
echo "rollover_mode=$MODE"

# R2915: no account-level provider cooldown gate. `retry_after` is observation
# only; 429 is session+IP scoped and the round relay already rotated the IP.
TRIGGERED=0
WAITING=0
if [ -n "$CHOSEN" ]; then
  case "$CHOSEN" in
    ses_*) ;;
    *) CHOSEN="" ;;
  esac
fi
# R3691 (operator: "为什么 botX 没换"): observation-only decision log, one line
# per candidate. The existing mode/count lines cannot explain a wait/skip (the
# evidence is overwritten every round), so this line keeps sid/streak/health/
# exit/run and the resolved action in the round log. It changes no state and
# never affects the request written below.
if [ "$CANDIDATE_N" -gt 0 ]; then
  printf '%s' "$CANDIDATES" | jq -r \
    --argjson new "$NEW" \
    --argjson ev "$EVID_JSON" \
    --arg chosen "$CHOSEN" \
    --arg mode "$MODE" \
    --argjson chosen_actionable "$CHOSEN_ACTIONABLE" \
    --argjson actionable "$CANDIDATES_ACTIONABLE" '
      ($actionable | map(.sid)) as $act
      | .[]
      | .sid as $sid
      | ($new.sessions[$sid] // {}) as $n
      | ($ev.sessions[$sid] // {}) as $e
      | ($n.streak // 0) as $streak
      | (if $sid == $chosen then
           (if $chosen_actionable == 1 then "rollover" else "wait-owner" end)
         elif ($act | index($sid)) == null then "skip"
         elif $mode == "single" then "wait"
         else "defer" end) as $action
      | (if $sid == $chosen then
           (if $chosen_actionable != 1 then "owner-not-actionable"
            elif $mode == "single" then "single-second-429"
            elif $mode == "multi" then "multi-earliest-429"
            elif $mode == "deferred" then "deferred-promotion"
            else "chosen" end)
         elif ($act | index($sid)) == null then "owner-stopped-halted-offline"
         elif $mode == "single" then "single-first-429"
         elif $mode == "multi" or $mode == "deferred" then "deferred-leftover"
         else $mode end) as $reason
      | "rollover_candidate: sid=\($sid[0:8])… streak=\($streak) first429=\($n.first429At // 0) last429=\($n.last429At // 0) healthy=\($e.healthyAt // 0) exit=\($e.egress_ip // "-") run=\($e.run // "-") action=\($action) reason=\($reason)"
    ' 2>/dev/null || true
fi
if [ -n "$CHOSEN" ]; then
  FILE="$DIR/$CHOSEN.json"
  TMP="$FILE.tmp.$$"
  CHOSEN_USER=$(printf '%s' "$NEW" | jq -r --arg sid "$CHOSEN" '.sessions[$sid].userInitiated == true' 2>/dev/null || echo false)
  [ "$CHOSEN_USER" = "true" ] || CHOSEN_USER=false
  CHOSEN_CONT=$(printf '%s' "$NEW" | jq -r --arg sid "$CHOSEN" '.sessions[$sid].continuation == true' 2>/dev/null || echo false)
  [ "$CHOSEN_CONT" = "true" ] || CHOSEN_CONT=false
  CHOSEN_FIRST=$(printf '%s' "$NEW" | jq -r --arg sid "$CHOSEN" '.sessions[$sid].first429At // 0' 2>/dev/null || echo 0)
  case "$CHOSEN_FIRST" in ''|*[!0-9]*) CHOSEN_FIRST=0 ;; esac
  if jq -n \
      --arg sid "$CHOSEN" \
      --argjson ts "$TS" \
      --argjson first "$CHOSEN_FIRST" \
      --arg reason "$REASON" \
      --arg run "$RUN" \
      --argjson user "$CHOSEN_USER" \
      --argjson cont "$CHOSEN_CONT" \
      '{sid:$sid,ts:$ts,first429At:$first,reason:$reason,run:$run,userInitiated:$user,continuation:$cont}' > "$TMP" 2>/dev/null \
     && mv -f "$TMP" "$FILE" 2>/dev/null; then
    if [ "$CHOSEN_ACTIONABLE" = "1" ]; then
      TRIGGERED=1
      # R2700 (operator: "重置为0"): reset the switched session's counter to 0;
      # the remaining sessions wait for later rounds instead of all switching at once.
      # R2914: the chosen one is no longer deferred; the leftover candidates are
      # marked below so they survive the next run.
      NEW=$(printf '%s' "$NEW" | jq -c --arg sid "$CHOSEN" '
        .sessions[$sid].streak = 0
        | .sessions[$sid].deferred = false
        | .sessions[$sid].deferredAt = 0' 2>/dev/null || printf '%s' "$NEW")
      echo "rollover request written: $(redact_sid "$CHOSEN") (reason=$REASON, dir=$DIR)"
    else
      # R2780: the owner is stopped/halted/offline. Keep the request durable so
      # it switches when the Bot resumes, but do NOT report it as a completed
      # switch or reset the 429 counter.
      WAITING=1
      echo "rollover request kept for waiting session: $(redact_sid "$CHOSEN") (reason=$REASON, dir=$DIR)"
    fi
  else
    rm -f "$TMP" 2>/dev/null || true
    echo "::warning::rollover request write failed: $(redact_sid "$CHOSEN") (dir=$DIR)"
  fi
fi

# R2914: pin the leftovers as deferred. Only candidates from this round are
# touched (a seed-DOA filtered or healthy session must never be resurrected).
# R2915: a selected-but-not-written candidate (write failure) keeps every
# candidate deferred for the next attempt; there is no provider cooldown path.
MARK_ALL=0
MARK_EXCEPT=""
if [ -n "$CHOSEN" ] && { [ "$TRIGGERED" = "1" ] || [ "$WAITING" = "1" ]; }; then
  MARK_EXCEPT="$CHOSEN"
elif [ -n "$CHOSEN" ]; then
  MARK_ALL=1
fi
if [ "$CANDIDATE_N" -gt 0 ] && { [ "$MARK_ALL" = "1" ] || [ -n "$MARK_EXCEPT" ]; }; then
  NEW=$(printf '%s' "$NEW" | jq -c --argjson ts "$TS" --argjson cands "$CANDIDATES" \
    --argjson all "$MARK_ALL" --arg exclude "$MARK_EXCEPT" '
      ($cands | map(.sid)) as $cs
      | .sessions |= with_entries(
          .key as $k
          | if ($cs | index($k)) == null then .
          elif ($all == 1) or ($k != $exclude) then
            .value.deferred = true
            | .value.deferredAt = ((.value.deferredAt // 0) as $d | if $d > 0 then $d else $ts end)
          else
            .value.deferred = false
            | .value.deferredAt = 0
          end
        )' 2>/dev/null || printf '%s' "$NEW")
fi

# Persist the per-session counters even when nothing was selected: the next
# quota round rebuilds from fresh evidence, so a round without 429 clears it.
TMP_S="$STREAKS.tmp.$$"
if printf '%s\n' "$NEW" > "$TMP_S" 2>/dev/null && mv -f "$TMP_S" "$STREAKS" 2>/dev/null; then
  :
else
  rm -f "$TMP_S" 2>/dev/null || true
  echo "::warning::rollover: cannot persist $STREAKS"
fi

if [ "$TRIGGERED" = "1" ]; then
  echo "rollover_triggered=1"
else
  if [ "$WAITING" = "1" ]; then
    echo "rollover: request queued for a waiting session; switch happens after the Bot resumes"
    echo "rollover_waiting=1"
  elif [ "$CANDIDATE_N" -gt 0 ]; then
    echo "rollover: $CANDIDATE_N session(s) with 429 evidence but no switch this round (mode=$MODE)"
  else
    echo "rollover: no session with 429 evidence this round; nothing to switch"
  fi
  echo "rollover_triggered=0"
fi
