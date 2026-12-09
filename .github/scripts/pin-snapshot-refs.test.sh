#!/usr/bin/env bash
# R3581: dynamic regression for `pin-snapshot-refs.sh`.
#
# Native snapshots record **tree** hashes in `session_message` rows while the
# snapshot gitdir keeps no ref to them, so a host `git gc` silently prunes file
# history (21 referenced objects were already missing when this was written).
# The pinner is the only thing keeping them reachable, and it is the only place
# that (a) hand-writes refs instead of `update-ref`, and (b) probes objects
# through a synthetic gitdir so a broken `objects/info/alternates` -- normal
# during the parallel env/targets restore -- cannot fatal the whole run.
#
# Each pin is scoped to the gitdir that actually holds the object, so every case
# below checks the right gitdir. Everything runs against real git objects, a
# real sqlite DB and real marker files; the marker/incremental path (R3220) is
# what keeps boot time near zero, so it is asserted rather than assumed.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
P="$HERE/pin-snapshot-refs.sh"
YML="$HERE/../workflows/iterate.yml"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -f "$P" ] || { echo "FAIL  pin-snapshot-refs.sh exists"; echo "pin-snapshot-refs: FAIL"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "SKIP  git is required"; echo "pin-snapshot-refs: SKIP"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "SKIP  python3 is required"; echo "pin-snapshot-refs: SKIP"; exit 0; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/pin-snapshot-refs.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"; mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1

SNAP="$HOME/.local/share/opencode/snapshot"
DB="$HOME/.local/share/opencode/opencode.db"
G1="$SNAP/proj1/wt1"
G2="$SNAP/proj2/wt2"
G3="$SNAP/proj3/wt3"
mkdir -p "$(dirname "$DB")" "$SNAP/proj1"

runp() { OUT=$(SNAP_ROOT="$SNAP" DB="$DB" HOME="$HOME" GIT_CONFIG_NOSYSTEM=1 \
               timeout 180 bash "$P" 2>&1); RC=$?; }
has_ref_in() { local g="$1" h="$2"; [ -f "$g/refs/opencode/$h" ] && [ "$(cat "$g/refs/opencode/$h")" = "$h" ]; }
mval() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$G1/opencode-pins.json" "$1" 2>/dev/null; }

# mkgitdir <path> -> echoes the tree hash it just wrote into that gitdir
mkgitdir() {
  git init -q --bare "$1" >/dev/null 2>&1 || return 1
  git --git-dir="$1" symbolic-ref HEAD refs/heads/main >/dev/null 2>&1
  local blob tree
  blob=$(printf 'payload for %s\n' "$1" | git --git-dir="$1" hash-object -w --stdin) || return 1
  tree=$(printf '100644 blob %s\tfile.txt\n' "$blob" | git --git-dir="$1" mktree) || return 1
  printf '%s' "$tree"
}

# makedb <db> <msgs-dir>: one session_message row per file, in filename order.
makedb() {
  python3 - "$1" "$2" <<'PY'
import os, sqlite3, sys
db, d = sys.argv[1], sys.argv[2]
try: os.unlink(db)
except OSError: pass
con = sqlite3.connect(db)
con.execute("create table session_message (id text primary key, data text)")
for name in sorted(os.listdir(d)):
    with open(os.path.join(d, name), encoding="utf-8") as fh:
        con.execute("insert into session_message (id, data) values (?, ?)", (name, fh.read()))
con.commit(); con.close()
PY
}

MSGS="$tmp/msgs"; mkdir -p "$MSGS"
msg() { printf '%s' "$2" > "$MSGS/$1.json"; }
snapmsg() { printf '{"role":"assistant","snapshot":{"start":%s}}\n' "$1"; }

# --------------------------------------------------------------- early exits
runp
ck "missing snapshot root exits quietly" "$([ "$RC" -eq 0 ] && [ -z "$OUT" ] && echo 0 || echo 1)"

mkdir -p "$SNAP"
runp
ck "missing DB exits quietly" "$([ "$RC" -eq 0 ] && [ -z "$OUT" ] && echo 0 || echo 1)"

# ------------------------------------------------------------ first full pin
T1="$(mkgitdir "$G1")" || { echo "FAIL  could not build fixture gitdir"; echo "pin-snapshot-refs: FAIL"; exit 1; }
# A sibling dir that is not a gitdir (no HEAD) must be ignored.
mkdir -p "$SNAP/proj1/notagit/objects"
# Pre-existing refs in opencode's own namespace must never be touched. (Git
# rejects a non-commit in refs/heads via update-ref, so write it by hand.)
mkdir -p "$G1/refs/heads" && printf '%s\n' "$T1" > "$G1/refs/heads/keep"
T2="$(mkgitdir "$G2")" || { echo "FAIL  could not build second fixture"; echo "pin-snapshot-refs: FAIL"; exit 1; }

msg 1 "$(snapmsg "\"$T1\"")"
msg 2 "$(snapmsg "\"$T1\"")"          # repeated reference to the same tree
msg 3 '{"snapshot":{"start":'          # malformed JSON
msg 4 "$(snapmsg '"deadbeef"')"        # not a 40-hex hash
msg 5 '{"role":"user","text":"hi"}'    # no snapshot at all
msg 6 "$(snapmsg "\"$(printf '%s' "$T2" | tr 'a-f' 'A-F')\"")"  # uppercase -> lowercase
makedb "$DB" "$MSGS"
runp
ck "first run exits 0" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "referenced tree is pinned in its own gitdir" "$(has_ref_in "$G1" "$T1" && echo 0 || echo 1)"
ck "uppercase hash is normalized before pinning" "$(has_ref_in "$G2" "$T2" && echo 0 || echo 1)"
ck "each pin stays in the gitdir that holds the object" \
   "$(has_ref_in "$G1" "$T2" && echo 1 || echo 0)"
ck "non-hash snapshot value is not pinned" "$([ ! -e "$G1/refs/opencode/deadbeef" ] && echo 0 || echo 1)"
ck "malformed/non-snapshot rows are skipped without a crash" "$(grep -qi 'traceback' <<<"$OUT" && echo 1 || echo 0)"
ck "non-gitdir sibling is ignored" "$([ ! -e "$SNAP/proj1/notagit/refs" ] && echo 0 || echo 1)"
ck "opencode's own refs are left byte-identical" \
   "$([ "$(cat "$G1/refs/heads/keep")" = "$T1" ] && echo 0 || echo 1)"
ck "run reports one pin per gitdir" "$([ "$(grep -c '+= 1 new ref(s)' <<<"$OUT")" -eq 2 ] && echo 0 || echo 1)"
ck "marker records version/max_rowid/count/refs" \
   "$([ "$(mval version)" = "1" ] && [ "$(mval max_rowid)" = "6" ] && [ "$(mval count)" = "6" ] && [ "$(mval refs)" = "1" ] && echo 0 || echo 1)"

# ------------------------------------------------------------- idempotency
cp "$G1/opencode-pins.json" "$tmp/marker.before"
runp
ck "second run with no new rows does nothing" "$([ "$RC" -eq 0 ] && [ -z "$OUT" ] && echo 0 || echo 1)"
ck "marker is unchanged on the skipped run" "$(cmp -s "$tmp/marker.before" "$G1/opencode-pins.json" && echo 0 || echo 1)"

# --------------------------------------------------------- incremental pin
T3="$(mkgitdir "$G3")" || { echo "FAIL  could not build third fixture"; echo "pin-snapshot-refs: FAIL"; exit 1; }
msg 7 "$(snapmsg "\"$T3\"")"
makedb "$DB" "$MSGS"
runp
ck "a new row pins the new tree" "$(has_ref_in "$G3" "$T3" && echo 0 || echo 1)"
ck "incremental run reports one new ref" "$(grep -q 'snapshot pins: 1 new ref(s) across' <<<"$OUT" && echo 0 || echo 1)"
ck "incremental run does not re-pin the old trees" "$([ ! -e "$G3/refs/opencode/$T1" ] && echo 0 || echo 1)"
ck "incremental marker advances max_rowid" "$([ "$(mval max_rowid)" = "7" ] && [ "$(mval count)" = "7" ] && echo 0 || echo 1)"

# ------------------------------------------------------- missing objects
msg 8 "$(snapmsg '"1234567890abcdef1234567890abcdef12345678"')"
makedb "$DB" "$MSGS"
runp
ck "a hash whose object is gone is skipped, not fatal" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "missing object gets no ref" "$([ ! -e "$G1/refs/opencode/1234567890abcdef1234567890abcdef12345678" ] && echo 0 || echo 1)"
ck "marker still advances past the skipped row" "$([ "$(mval max_rowid)" = "8" ] && echo 0 || echo 1)"

# ------------------------------------------- broken alternate during restore
# R2764: restore-env and restore-targets run in parallel, so the worktree
# .git/objects the alternate points at may not exist yet. A plain
# `git --git-dir cat-file` fatals on that; the synthetic probe must not.
rm -rf "$G1/refs/opencode" "$G1/opencode-pins.json"
mkdir -p "$G1/objects/info"
printf '%s\n' "$tmp/definitely-not-restored-yet/objects" > "$G1/objects/info/alternates"
runp
ck "broken objects/info/alternates does not break the run" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "objects are still pinned despite the broken alternate" "$(has_ref_in "$G1" "$T1" && echo 0 || echo 1)"
ck "no cat-file failure is reported" "$(grep -q 'cat-file' <<<"$OUT" && echo 1 || echo 0)"

# --------------------------------------------------- packed-refs is a ref too
# A host `git pack-refs` moves refs/opencode/* into packed-refs and deletes the
# loose files. Counting only loose files would make the marker look pruned and
# re-scan the whole DB on every boot.
{
  echo '# pack-refs with: peeled fully-peeled sorted'
  echo "$T1 refs/opencode/$T1"
} > "$G1/packed-refs"
rm -f "$G1/refs/opencode/$T1"
runp
ck "packed refs satisfy the marker (no re-scan)" "$([ "$RC" -eq 0 ] && [ -z "$OUT" ] && echo 0 || echo 1)"
ck "packed refs are not recreated as loose files" "$([ ! -e "$G1/refs/opencode/$T1" ] && echo 0 || echo 1)"

# --------------------------------------------------- pruned refs are restored
printf '%s\n' '# pack-refs with: peeled fully-peeled sorted' > "$G1/packed-refs"
runp
ck "a pruned ref is re-pinned on the next boot" "$(has_ref_in "$G1" "$T1" && echo 0 || echo 1)"
ck "re-pin is reported" "$(grep -q 'snapshot pins: 1 new ref(s) across' <<<"$OUT" && echo 0 || echo 1)"

# --------------------------------------------- DB rollback forces full replay
python3 - "$DB" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("delete from session_message where rowid > 1")
con.commit(); con.close()
PY
runp
ck "DB rollback does not crash" "$([ "$RC" -eq 0 ] && echo 0 || echo 1)"
ck "DB rollback rewrites the marker to the smaller counts" \
   "$([ "$(mval count)" = "1" ] && [ "$(mval max_rowid)" = "1" ] && echo 0 || echo 1)"
ck "DB rollback keeps existing pins" "$(has_ref_in "$G1" "$T1" && echo 0 || echo 1)"

# ------------------------------------------- unknown marker version -> replay
printf '%s' '{"version":2,"max_rowid":999,"count":999,"refs":999}' > "$G1/opencode-pins.json"
runp
ck "an unknown marker version is not trusted" \
   "$([ "$RC" -eq 0 ] && [ "$(mval version)" = "1" ] && [ "$(mval max_rowid)" = "1" ] && echo 0 || echo 1)"

# -------------------------------------------------------------- DB failures
printf '%s' 'not a sqlite database' > "$DB"
runp
ck "a corrupt DB only warns and never fails the boot" \
   "$([ "$RC" -eq 0 ] && grep -q 'snapshot pins: DB read failed' <<<"$OUT" && echo 0 || echo 1)"

# ------------------------------------------------------------ workflow wiring
ck "workflow runs pin-snapshot-refs.test.sh" "$(grep -qF 'pin-snapshot-refs.test.sh' "$YML" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "pin-snapshot-refs: FAIL"
  exit 1
fi
echo "pin-snapshot-refs: PASS"
