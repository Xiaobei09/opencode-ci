#!/usr/bin/env bash
# R3582: dynamic regression for `prepare-recovery.sh`.
#
# Recovery mode is the last resort: it runs after the restore, before OpenCode,
# and it (a) deletes the session DB and every snapshot, (b) empties the targets
# workspace, and (c) rewrites every Bot state file to halt all old sessions.
# There is no undo -- the round is ephemeral by design. A bug here either leaks
# an old session into the clean room (recovery resumes poisoned history) or
# deletes the wrong directory (operator loses the workspace).
#
# Every case below is a real invocation against a throwaway HOME, a real sqlite
# DB, real Bot state files and a real targets dir; assertions are on effects.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
P="$HERE/prepare-recovery.sh"
YML="$HERE/../workflows/iterate.yml"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -f "$P" ] || { echo "FAIL  prepare-recovery.sh exists"; echo "prepare-recovery: FAIL"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP  jq is required"; echo "prepare-recovery: SKIP"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "SKIP  python3 is required"; echo "prepare-recovery: SKIP"; exit 0; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/prepare-recovery.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

H="$tmp/home"; CFG="$H/.config/opencode"; STATE="$H/.local/share/opencode"
TGT="$tmp/targets"; WK="$tmp/workspace"

# setup [model-json] : fresh fixtures for one invocation
setup() {
  rm -rf "$H" "$TGT"
  mkdir -p "$CFG/rollover-requests" "$STATE/snapshot/p/w" "$STATE/shell/x" \
           "$STATE/tool-output" "$TGT/sub" "$WK"
  echo work > "$TGT/file.txt"; echo deep > "$TGT/sub/deep.txt"
  jq -n '{bots:[{id:"primary"},{id:"bot6"}]}' > "$CFG/tg-bots.json"
  jq -n '{front:"ses_A",pinned:"ses_B",halted:["ses_C"],watch:["ses_D"],
          queue:[{q:1}],pinqueue:[{p:1}],qmap:[{m:1}],qpin:{a:1},qpinon:{b:2},
          bar:{c:3},lastmsgs:[{l:1}],pushask:[{k:1}],qpinhist:[{h:1}],
          chats:{"123":{"title":"keep"}},token:"SECRET"}' > "$CFG/tg-chats.json"
  jq -n '{front:"ses_E",pinned:"",halted:[],watch:[],queue:[],qmap:[],qpin:{},bar:{}}' \
    > "$CFG/tg-chats-bot6.json"
  jq -n '["ses_F"]' > "$CFG/loop-sessions.json"
  for f in loop-ctl loop-marker loop-guard halt-release quota-429-evidence quota-429-streaks; do
    jq -n '{x:1}' > "$CFG/$f.json"
  done
  jq -n '{"bot":"x"}' > "$CFG/inject-card-1.json"
  jq -n '{"req":1}' > "$CFG/rollover-requests/r1.json"
  printf '%s' '{"bot":"old"}' > "$CFG/ci-recovery.json"
  printf '%s' '{}' > "$CFG/ci-recovery.json.claimed-1"
  python3 - "$STATE/opencode.db" "${1-}" <<'PY'
import json, sqlite3, sys
db, model = sys.argv[1], sys.argv[2]
con = sqlite3.connect(db)
con.execute("create table session_v2 (id text primary key, model text)")
con.execute("insert into session_v2 values ('ses_A', ?)", (model,))
con.commit(); con.close()
PY
  printf '%s' 'wal' > "$STATE/opencode.db-wal"
}

runp() { # runp [extra env assignments...]
  OUT=$(env -i PATH="$PATH" HOME="$H" \
        TARGETS_DIR="$TGT" GITHUB_WORKSPACE="$WK" GITHUB_REPOSITORY="o/r" \
        SESSIONS_DIR="$tmp/sessions" "$@" timeout 120 bash "$P" 2>&1); RC=$?
}
jget() { jq -r "$2" "$1" 2>/dev/null; }

MODEL='{"id":"m1","providerID":"p1","variant":"high"}'

# ------------------------------------------------------------- unsafe bot id
setup "$MODEL"
runp CI_RECOVERY_BOT='evil;rm -rf /'
ck "unsafe bot id is refused" "$([ "$RC" -eq 1 ] && echo 0 || echo 1)"
ck "unsafe bot id writes no recovery request" "$([ ! -e "$CFG/ci-recovery.json" ] && echo 0 || echo 1)"
ck "unsafe bot id leaves the DB alone" "$([ -f "$STATE/opencode.db" ] && echo 0 || echo 1)"
ck "unsafe bot id leaves the workspace alone" "$([ -f "$TGT/file.txt" ] && echo 0 || echo 1)"

# --------------------------------------------------------------- full recovery
setup "$MODEL"
runp CI_RECOVERY_RUN=12345 CI_RECOVERY_REASON='bridge died'
ck "full recovery exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"

R="$CFG/ci-recovery.json"
ck "one recovery request is written" "$([ -f "$R" ] && echo 0 || echo 1)"
ck "request is private (0600)" "$([ "$(stat -c %a "$R")" = "600" ] && echo 0 || echo 1)"
ck "request names the owner bot" "$([ "$(jget "$R" .bot)" = "primary" ] && echo 0 || echo 1)"
ck "request remembers the old front" "$([ "$(jget "$R" .oldSid)" = "ses_A" ] && echo 0 || echo 1)"
ck "request carries the run id and url" \
   "$([ "$(jget "$R" .run)" = "12345" ] && [ "$(jget "$R" .runUrl)" = "https://github.com/o/r/actions/runs/12345" ] && echo 0 || echo 1)"
ck "request carries the failure reason into the prompt" \
   "$(jget "$R" .prompt | grep -q '失败原因：bridge died' && echo 0 || echo 1)"
ck "prompt tells the repairer to use the failed-run log" \
   "$(jget "$R" .prompt | grep -q 'gh run view 12345 --log-failed' && echo 0 || echo 1)"
ck "prompt names the workspace and sessions repo" \
   "$(jget "$R" .prompt | grep -q "$WK" && jget "$R" .prompt | grep -q "$tmp/sessions/opencode" && echo 0 || echo 1)"
ck "prompt forbids saving sessions/snapshots" \
   "$(jget "$R" .prompt | grep -q '不要保存会话或环境快照' && echo 0 || echo 1)"
ck "request inherits the exact old model" \
   "$([ "$(jget "$R" .model.id)" = "m1" ] && [ "$(jget "$R" .model.providerID)" = "p1" ] \
      && [ "$(jget "$R" .model.variant)" = "high" ] && echo 0 || echo 1)"
ck "request is marked clean/haltOthers/ephemeral" \
   "$([ "$(jget "$R" .clean)" = "true" ] && [ "$(jget "$R" .haltOthers)" = "true" ] && [ "$(jget "$R" .ephemeral)" = "true" ] && echo 0 || echo 1)"
ck "request timestamp is numeric" "$(jget "$R" .ts | grep -Eq '^[0-9]{13}$' && echo 0 || echo 1)"

A="$CFG/ci-recovery-active.json"
ck "active marker is written for sibling Bots" "$([ -f "$A" ] && echo 0 || echo 1)"
ck "active marker names bot and run" \
   "$([ "$(jget "$A" .bot)" = "primary" ] && [ "$(jget "$A" .run)" = "12345" ] && echo 0 || echo 1)"

ck "stale request and claimed files are removed first" \
   "$([ -z "$(find "$CFG" -maxdepth 1 -name 'ci-recovery.json.claimed-*' -print -quit)" ] && echo 0 || echo 1)"

# every known session is halted, in every Bot file (auto-continue reads the union)
halted_union='["ses_A","ses_B","ses_C","ses_D","ses_E","ses_F"]'
ck "primary halted list is the full union" \
   "$([ "$(jget "$CFG/tg-chats.json" '.halted|sort|tojson')" = "$halted_union" ] && echo 0 || echo 1)"
ck "other Bot file gets the same union" \
   "$([ "$(jget "$CFG/tg-chats-bot6.json" '.halted|sort|tojson')" = "$halted_union" ] && echo 0 || echo 1)"
ck "all mutable bindings/queues are cleared" \
   "$([ "$(jget "$CFG/tg-chats.json" .front)" = "" ] && [ "$(jget "$CFG/tg-chats.json" .pinned)" = "" ] \
      && [ "$(jget "$CFG/tg-chats.json" '.queue|length')" = "0" ] \
      && [ "$(jget "$CFG/tg-chats.json" '.pinqueue|length')" = "0" ] \
      && [ "$(jget "$CFG/tg-chats.json" '.watch|length')" = "0" ] \
      && [ "$(jget "$CFG/tg-chats.json" '.qmap|length')" = "0" ] \
      && [ "$(jget "$CFG/tg-chats.json" '.lastmsgs|length')" = "0" ] \
      && [ "$(jget "$CFG/tg-chats.json" '.pushask|length')" = "0" ] \
      && [ "$(jget "$CFG/tg-chats.json" '.qpinhist|length')" = "0" ] \
      && [ "$(jget "$CFG/tg-chats.json" '.qpin|length')" = "0" ] \
      && [ "$(jget "$CFG/tg-chats.json" '.qpinon|length')" = "0" ] \
      && [ "$(jget "$CFG/tg-chats.json" '.bar|length')" = "0" ] && echo 0 || echo 1)"
ck "durable config survives the clean" \
   "$([ "$(jget "$CFG/tg-chats.json" .token)" = "SECRET" ] && [ "$(jget "$CFG/tg-chats.json" '.chats["123"].title')" = "keep" ] && echo 0 || echo 1)"
ck "second Bot front is cleared" "$([ "$(jget "$CFG/tg-chats-bot6.json" .front)" = "" ] && echo 0 || echo 1)"

ck "loop and quota state is removed" \
   "$([ ! -e "$CFG/loop-ctl.json" ] && [ ! -e "$CFG/loop-sessions.json" ] && [ ! -e "$CFG/loop-marker.json" ] \
      && [ ! -e "$CFG/loop-guard.json" ] && [ ! -e "$CFG/halt-release.json" ] \
      && [ ! -e "$CFG/quota-429-evidence.json" ] && [ ! -e "$CFG/quota-429-streaks.json" ] && echo 0 || echo 1)"
ck "inject cards and rollover requests are removed" \
   "$([ -z "$(find "$CFG" -maxdepth 1 -name 'inject-card-*.json' -print -quit)" ] && [ ! -d "$CFG/rollover-requests" ] && echo 0 || echo 1)"
ck "session DB plus WAL is deleted" \
   "$([ ! -e "$STATE/opencode.db" ] && [ ! -e "$STATE/opencode.db-wal" ] && echo 0 || echo 1)"
ck "snapshots/shell/tool-output are deleted" \
   "$([ ! -e "$STATE/snapshot" ] && [ ! -e "$STATE/shell" ] && [ ! -e "$STATE/tool-output" ] && echo 0 || echo 1)"
ck "targets workspace is emptied but kept" \
   "$([ -d "$TGT" ] && [ -z "$(ls -A "$TGT")" ] && echo 0 || echo 1)"

# ------------------------------------------------------------- idempotency
runp CI_RECOVERY_RUN=12345 CI_RECOVERY_REASON='bridge died'
ck "a second run still exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "a second run keeps exactly one request" \
   "$([ "$(find "$CFG" -maxdepth 1 -name 'ci-recovery.json*' ! -name '*.claimed-*' | wc -l)" = "1" ] && echo 0 || echo 1)"
ck "a second run keeps the halt union intact" \
   "$([ "$(jget "$CFG/tg-chats.json" '.halted|sort|tojson')" = "$halted_union" ] && echo 0 || echo 1)"
ck "a second run has no old front left to remember" "$([ "$(jget "$R" .oldSid)" = "" ] && echo 0 || echo 1)"

# ------------------------------------------------------------------ overrides
setup "$MODEL"
runp CI_RECOVERY_BOT=bot6
ck "CI_RECOVERY_BOT picks that Bot" "$([ "$(jget "$R" .bot)" = "bot6" ] && echo 0 || echo 1)"
ck "override reads the old front from that Bot's own file" \
   "$([ "$(jget "$R" .oldSid)" = "ses_E" ] && echo 0 || echo 1)"

setup "$MODEL"
runp
ck "no run id switches the prompt to manual mode" \
   "$(jget "$R" .prompt | grep -q '手动启动' && echo 0 || echo 1)"
ck "no run id yields an empty runUrl" "$([ "$(jget "$R" .runUrl)" = "" ] && echo 0 || echo 1)"
ck "no reason still produces a usable request" \
   "$(jget "$R" .prompt | grep -q '失败原因：CI failure (no reason supplied)' && echo 0 || echo 1)"

setup "$MODEL"
rm -f "$CFG/tg-bots.json"
runp
ck "missing registry falls back to the primary Bot" "$([ "$(jget "$R" .bot)" = "primary" ] && echo 0 || echo 1)"

# --------------------------------------------------------------- bad model
setup 'not-json'
runp
ck "unparseable stored model degrades to null" \
   "$([ "$RC" -eq 0 ] && [ "$(jget "$R" '.model|tojson')" = "null" ] && echo 0 || echo 1)"

# ---------------------------------------------------------- broken Bot file
setup "$MODEL"
printf '%s' '{ this is not json' > "$CFG/tg-chats-bot6.json"
runp
ck "an unreadable Bot file only warns" \
   "$([ "$RC" -eq 0 ] && grep -q 'could not clean' <<<"$OUT" && echo 0 || echo 1)"
ck "the unreadable Bot file is left as-is" \
   "$([ "$(cat "$CFG/tg-chats-bot6.json")" = '{ this is not json' ] && echo 0 || echo 1)"
ck "the readable Bot file is still cleaned and halted" \
   "$([ "$(jget "$CFG/tg-chats.json" '.halted|length')" = "5" ] && echo 0 || echo 1)"

# ------------------------------------------------------------ workflow wiring
ck "workflow runs prepare-recovery.test.sh" "$(grep -qF 'prepare-recovery.test.sh' "$YML" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "prepare-recovery: FAIL"
  exit 1
fi
echo "prepare-recovery: PASS"
