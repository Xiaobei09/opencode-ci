#!/usr/bin/env bash
# R3585: dynamic regression for `fetch-asset.sh`.
#
# Every round's restore downloads the environment assets through this script.
# Until now its only coverage was six source-string greps in restore-guard: the
# range arithmetic, the reassembly order, the size check, the atomic publish and
# the single-stream fallback were never executed. A wrong chunk boundary or a
# silently short part is invisible until a restore feeds a truncated archive to
# tar -- i.e. the round dies in the step this script exists to make robust.
#
# Fully offline: a fake `gh` (release manifest + fallback download) and a fake
# `curl` (byte-range GET over a local file) sit on PATH. No network at all.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
FETCH="$HERE/fetch-asset.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/fetch-asset.XXXXXX")"
trap 'rm -rf "$TD"' EXIT
BIN="$TD/bin"; mkdir -p "$BIN"

# ------------------------------------------------------------------ fake gh
cat > "$BIN/gh" <<'STUB'
#!/usr/bin/env bash
set +e
case "$1" in
  auth)
    printf 'stub-token\n'
    exit 0 ;;
  api)
    [ "${FAKE_API_RC:-0}" = 0 ] || exit "${FAKE_API_RC:-1}"
    printf '%s' "${FAKE_META:-}"
    exit 0 ;;
  release)
    # gh release download <tag> --repo <repo> --pattern <name> --dir <dir>
    dir=""; pat=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --dir) dir="$2"; shift 2 ;;
        --pattern) pat="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    [ "${FAKE_SINGLE_OK:-1}" = 1 ] || exit 1
    [ -n "$dir" ] && [ -n "$pat" ] || exit 1
    [ -f "$FAKE_STORE/$pat" ] || exit 1
    mkdir -p "$dir"
    cp "$FAKE_STORE/$pat" "$dir/$pat"
    exit 0 ;;
esac
exit 1
STUB

# ---------------------------------------------------------------- fake curl
cat > "$BIN/curl" <<'STUB'
#!/usr/bin/env bash
set +e
range=""; out=""; url=""
printf '%s\n' "$*" >> "${FAKE_CURL_ARGV:-/dev/null}"
while [ $# -gt 0 ]; do
  case "$1" in
    -r) range="$2"; shift 2 ;;
    -o) out="$2"; shift 2 ;;
    -H|--retry|--connect-timeout|--speed-limit|--speed-time) shift 2 ;;
    https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
[ -n "$range" ] && [ -n "$out" ] || exit 2
s="${range%-*}"; e="${range#*-}"
printf '%s-%s\n' "$s" "$e" >> "${FAKE_CURL_LOG:-/dev/null}"
[ -n "${CURL_FAIL_AT_START:-}" ] && [ "$s" = "$CURL_FAIL_AT_START" ] && exit 22
len=$(( e - s + 1 ))
if [ -n "${CURL_SHORT_AT_START:-}" ] && [ "$s" = "$CURL_SHORT_AT_START" ]; then
  len=$(( len - 1 ))
fi
tail -c "+$(( s + 1 ))" "$FAKE_SRC" | head -c "$len" > "$out"
exit 0
STUB
chmod +x "$BIN/gh" "$BIN/curl"
export PATH="$BIN:$PATH"

STORE="$TD/store"; mkdir -p "$STORE"
head -c 4000 /dev/urandom > "$TD/big.src"
head -c 120 /dev/urandom > "$TD/small.src"
cp "$TD/big.src" "$STORE/big.bin"
cp "$TD/small.src" "$STORE/small.bin"

export FAKE_STORE="$STORE"
export FAKE_SRC="$TD/big.src"
# The runner may export a real GH_TOKEN; the test must prove the `gh auth token`
# fallback is what the requests carry, and must never leak the real token.
unset GH_TOKEN
unset FAKE_API_RC FAKE_META FAKE_SINGLE_OK CURL_FAIL_AT_START CURL_SHORT_AT_START
unset FETCH_ASSET_JOBS FETCH_ASSET_MIN FETCH_ASSET_DEADLINE FETCH_ASSET_MAX_TIME

setup() { # fresh outdir + logs + clean stub switches
  unset FAKE_API_RC FAKE_SINGLE_OK FAKE_META CURL_FAIL_AT_START CURL_SHORT_AT_START
  export OUT="$TD/out-$1"
  rm -rf "$OUT"
  export FAKE_CURL_LOG="$TD/curl-$1.log"
  export FAKE_CURL_ARGV="$TD/argv-$1.log"
  : > "$FAKE_CURL_LOG"; : > "$FAKE_CURL_ARGV"
}

run_fetch() {
  bash "$FETCH" "${REPO:-o/r}" "${TAG:-v1}" "$1" "$OUT" > "$TD/stdout" 2>&1
  rc=$?
}

ranges_ok() { # exact set of ranges; xargs starts them in index order but the
  # log records completion order, so compare sorted by start offset.
  [ "$(sort -t- -k1,1n "$FAKE_CURL_LOG" 2>/dev/null)" = "$(printf '%s\n' "$1" | sort -t- -k1,1n)" ] && echo 0 || echo 1
}

# ------------------------------------------------------------ manifest arm
setup api
FAKE_API_RC=3
FAKE_META=""
export FAKE_API_RC FAKE_META
run_fetch '*.bin'
ck "a failed release-manifest query exits 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "a failed manifest query downloads nothing" "$([ -z "$(cat "$FAKE_CURL_LOG")" ] && echo 0 || echo 1)"

setup nomatch
FAKE_META=$'other.bin\t7\t120\n'
export FAKE_META
run_fetch 'env-*.tar.zst'
ck "no asset matching the glob exits 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "no match downloads nothing" "$([ -z "$(cat "$FAKE_CURL_LOG")" ] && echo 0 || echo 1)"
ck "no match creates no output file" "$([ -z "$(ls -A "$OUT" 2>/dev/null)" ] && echo 0 || echo 1)"

# -------------------------------------------------------- small asset path
setup small
FAKE_META=$'small.bin\t11\t120\n'
export FAKE_META
run_fetch '*.bin'
ck "a small asset succeeds through single-stream" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "small asset content is byte-identical" "$(cmp -s "$OUT/small.bin" "$TD/small.src" && echo 0 || echo 1)"
ck "small asset never uses the range fetcher" "$([ -z "$(cat "$FAKE_CURL_LOG")" ] && echo 0 || echo 1)"
ck "small asset log names the single-stream fallback" \
  "$(grep -q "single-stream fallback" "$TD/stdout" && echo 0 || echo 1)"
ck "small asset leaves no temp dir behind" \
  "$([ -z "$(find "$OUT" -maxdepth 1 -name '.single.*' -o -maxdepth 1 -name '.parts.*' | tr -d '\n')" ] && echo 0 || echo 1)"

setup smallfail
FAKE_META=$'small.bin\t11\t120\n'
FAKE_SINGLE_OK=0
export FAKE_META FAKE_SINGLE_OK
run_fetch '*.bin'
ck "a failed single-stream download exits 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "a failed single-stream leaves no output file" "$([ ! -e "$OUT/small.bin" ] && echo 0 || echo 1)"
ck "a failed single-stream is reported as a warning" \
  "$(grep -q '::warning::.*single-stream download failed' "$TD/stdout" && echo 0 || echo 1)"

# ------------------------------------------------ large asset: parallel path
setup big
FAKE_META=$'big.bin\t22\t4000\n'
FETCH_ASSET_MIN=500 FETCH_ASSET_JOBS=3
export FAKE_META FETCH_ASSET_MIN FETCH_ASSET_JOBS
run_fetch '*.bin'
ck "a large asset succeeds through parallel ranges" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "parallel ranges reassemble byte-identically" "$(cmp -s "$OUT/big.bin" "$TD/big.src" && echo 0 || echo 1)"
ck "three jobs split 4000 bytes into exact thirds" \
  "$(ranges_ok $'0-1333\n1334-2667\n2668-3999')"
ck "range requests stop at the last byte" \
  "$([ "$(sort -t- -k1,1n "$FAKE_CURL_LOG" | tail -1)" = '2668-3999' ] && echo 0 || echo 1)"
ck "every range request carries the bearer token" \
  "$([ "$(grep -c 'Authorization: Bearer stub-token' "$FAKE_CURL_ARGV")" -eq 3 ] && echo 0 || echo 1)"
ck "every range request asks for octet-stream" \
  "$([ "$(grep -c 'Accept: application/octet-stream' "$FAKE_CURL_ARGV")" -eq 3 ] && echo 0 || echo 1)"
ck "parallel completion is logged with the range count" \
  "$(grep -q 'via 3 parallel range(s)' "$TD/stdout" && echo 0 || echo 1)"
ck "parallel parts directory is removed" \
  "$([ -z "$(find "$OUT" -maxdepth 1 -name '.parts.*' | tr -d '\n')" ] && echo 0 || echo 1)"
ck "parallel download publishes no temporary file" \
  "$([ -z "$(find "$OUT" -maxdepth 1 -name '.big.bin.tmp.*' | tr -d '\n')" ] && echo 0 || echo 1)"
ck "the whole manifest success is summarised once" \
  "$(grep -q 'all matched assets ready' "$TD/stdout" && echo 0 || echo 1)"

# JOBS out of range falls back to the documented default of 8.
setup big8
FAKE_META=$'big.bin\t22\t4000\n'
FETCH_ASSET_MIN=500 FETCH_ASSET_JOBS=bogus
export FAKE_META FETCH_ASSET_MIN FETCH_ASSET_JOBS
run_fetch '*.bin'
ck "a non-numeric job count falls back to 8 ranges" \
  "$([ "$(wc -l < "$FAKE_CURL_LOG")" -eq 8 ] && echo 0 || echo 1)"
ck "the 8-range reassembly is still byte-identical" "$(cmp -s "$OUT/big.bin" "$TD/big.src" && echo 0 || echo 1)"

# A range failure must fall back, not publish a truncated file.
setup rangeFail
FAKE_META=$'big.bin\t22\t4000\n'
FETCH_ASSET_MIN=500 FETCH_ASSET_JOBS=3 CURL_FAIL_AT_START=1334
export FAKE_META FETCH_ASSET_MIN FETCH_ASSET_JOBS CURL_FAIL_AT_START
run_fetch '*.bin'
unset CURL_FAIL_AT_START
ck "one failed range still succeeds via single-stream" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "the fallback file is byte-identical, not a truncated mix" "$(cmp -s "$OUT/big.bin" "$TD/big.src" && echo 0 || echo 1)"
ck "a failed range is reported as a warning" \
  "$(grep -q '::warning::.*parallel fetch failed' "$TD/stdout" && echo 0 || echo 1)"

# A short range (curl exits 0 but writes fewer bytes) must be caught by the
# size check and retried single-stream.
setup shortRange
FAKE_META=$'big.bin\t22\t4000\n'
FETCH_ASSET_MIN=500 FETCH_ASSET_JOBS=3 CURL_SHORT_AT_START=0
export FAKE_META FETCH_ASSET_MIN FETCH_ASSET_JOBS CURL_SHORT_AT_START
run_fetch '*.bin'
unset CURL_SHORT_AT_START
ck "a short range is detected and retried single-stream" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "a short range never leaves the wrong file under the final name" "$(cmp -s "$OUT/big.bin" "$TD/big.src" && echo 0 || echo 1)"

setup shortBothFail
FAKE_META=$'big.bin\t22\t4000\n'
FETCH_ASSET_MIN=500 FETCH_ASSET_JOBS=3 CURL_SHORT_AT_START=0 FAKE_SINGLE_OK=0
export FAKE_META FETCH_ASSET_MIN FETCH_ASSET_JOBS CURL_SHORT_AT_START FAKE_SINGLE_OK
run_fetch '*.bin'
unset CURL_SHORT_AT_START FAKE_SINGLE_OK
ck "a short range with no fallback exits 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "a short range with no fallback publishes nothing" "$([ ! -e "$OUT/big.bin" ] && echo 0 || echo 1)"

# ------------------------------------------------------------- deadline arm
setup deadline
FAKE_META=$'small.bin\t11\t120\n'
FETCH_ASSET_DEADLINE=0
export FAKE_META FETCH_ASSET_DEADLINE
run_fetch '*.bin'
unset FETCH_ASSET_DEADLINE
ck "an exhausted deadline exits 1" "$([ "$rc" -eq 1 ] && echo 0 || echo 1)"
ck "an exhausted deadline is reported with its seconds" \
  "$(grep -q 'deadline 0s reached before' "$TD/stdout" && echo 0 || echo 1)"
ck "an exhausted deadline downloads nothing" "$([ ! -e "$OUT/small.bin" ] && echo 0 || echo 1)"

# ------------------------------------------------------------ mixed assets
setup mixed
FAKE_META=$'big.bin\t22\t4000\nsmall.bin\t11\t120\n'
FETCH_ASSET_MIN=500 FETCH_ASSET_JOBS=4 FAKE_SINGLE_OK=1
export FAKE_META FETCH_ASSET_MIN FETCH_ASSET_JOBS FAKE_SINGLE_OK
run_fetch '*.bin'
ck "a mixed manifest fetches every asset" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "mixed: the large asset is parallel and intact" "$(cmp -s "$OUT/big.bin" "$TD/big.src" && echo 0 || echo 1)"
ck "mixed: the small asset is intact" "$(cmp -s "$OUT/small.bin" "$TD/small.src" && echo 0 || echo 1)"
ck "mixed: four jobs cover 4000 bytes exactly once" \
  "$(ranges_ok $'0-999\n1000-1999\n2000-2999\n3000-3999')"

# A non-numeric size cannot be range-fetched; it takes the single stream.
setup badsize
FAKE_META=$'small.bin\t11\tnotanumber\n'
FETCH_ASSET_MIN=1
export FAKE_META FETCH_ASSET_MIN
run_fetch '*.bin'
ck "a non-numeric size falls back to single-stream" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "a non-numeric size still yields the right bytes" "$(cmp -s "$OUT/small.bin" "$TD/small.src" && echo 0 || echo 1)"

# The glob must actually filter: the manifest can list sibling assets.
setup glob
FAKE_META=$'small.bin\t11\t120\nnotes.txt\t12\t20\n'
FETCH_ASSET_MIN=1
export FAKE_META FETCH_ASSET_MIN
run_fetch '*.bin'
ck "the glob selects only the matching asset" "$([ -f "$OUT/small.bin" ] && [ ! -e "$OUT/notes.txt" ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "fetch-asset: PASS ($total checks)"; else echo "fetch-asset: FAIL ($total checks)"; fi
exit "$fail"
