#!/usr/bin/env bash
# R3587: dynamic regression for watch.log redaction (`redact_watch` / `log`).
#
# `watch.log` is copied verbatim into the public Actions log, and the watcher
# logs raw slices of provider/tunnel error lines (`${line:0:240}`). Those lines
# can echo a Telegram bot token, a Bearer header, an sk- key or a query-string
# credential. The existing coverage was zero: `redact_watch` is only reachable
# through `log()`, and tg-notify.test.sh exercises the *other* copy
# (`redact_notify_text`), so the two could drift apart with nothing noticing.
#
# This test evals the real functions and feeds a corpus of secret shapes,
# asserting the secret never survives, and that ordinary text is not mangled.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WATCH="$HERE/egress-watch.sh"
NOTIFY="$HERE/tg-notify.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/log-redact.XXXXXX")"
trap 'rm -rf "$TD"' EXIT

rw=$(sed -n '/^redact_watch()/,/^}/p' "$WATCH")
lg=$(sed -n '/^log()/,/^}/p' "$WATCH")
rn=$(sed -n '/^redact_notify_text()/,/^}/p' "$NOTIFY")
ck "egress-watch defines redact_watch" "$([ -n "$rw" ] && echo 0 || echo 1)"
ck "egress-watch defines log" "$([ -n "$lg" ] && echo 0 || echo 1)"
ck "tg-notify defines redact_notify_text" "$([ -n "$rn" ] && echo 0 || echo 1)"
if [ -z "$rw" ] || [ -z "$lg" ] || [ -z "$rn" ]; then
  echo "log-redaction: FAIL (functions missing)"
  exit 1
fi

# shellcheck source=egress-lib.sh
. "$HERE/egress-lib.sh"
eval "$rw"
eval "$rn"
export WATCH_LOG="$TD/watch.log"
eval "$lg"

wred() { printf '%s' "$1" | redact_watch; }
nred() { printf '%s' "$1" | redact_notify_text "$1" ""; }
leaks() { case "$1" in *"$2"*) echo 1 ;; *) echo 0 ;; esac; }

BOT='123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw1'
BEARER='ghp_abcdefghijklmnopqrstuvwxyz0123456789'
SK='sk-abcdefghijklmnopqrstuv'
SES='ses_AbCdEfGhIjKlMnOpQrStUvWxYz012345'
MSG='msg_AbCdEfGhIjKlMnOpQrStUvWxYz012345'

# ---------------------------------------------------------------- bot tokens
w=$(wred "failed https://api.telegram.org/bot$BOT/getMe")
ck "watch redacts a bot token inside a Telegram URL" "$(leaks "$w" "$BOT")"
ck "the URL keeps its shape after redaction" \
  "$(printf '%s' "$w" | grep -q '^failed https://api.telegram.org/bot<.*>/getMe$' && echo 0 || echo 1)"

w=$(wred "send failed for token $BOT")
ck "watch redacts a bare bot token" "$(leaks "$w" "$BOT")"

w=$(wred "target bot$BOT rejected")
ck "watch redacts a bot-prefixed token" "$(leaks "$w" "$BOT")"

n=$(nred "failed https://api.telegram.org/bot$BOT/getMe")
ck "notify redacts the same bot token" "$(leaks "$n" "$BOT")"

# ------------------------------------------------------------------- headers
w=$(wred "curl: Authorization: Bearer $BEARER")
ck "watch redacts a Bearer header value" "$(leaks "$w" "$BEARER")"
ck "the Bearer header name survives for debugging" \
  "$(printf '%s' "$w" | grep -q 'Authorization: Bearer' && echo 0 || echo 1)"

w=$(wred "Authorization: Bearer sk-abcdefghijklmnop")
ck "watch never prints a sk- key" "$(wred 'key sk-abcdefghijklmnopqrstuv' | grep -q 'sk-abcdefghijklmnop' && echo 1 || echo 0)"

# --------------------------------------------------------------- query creds
for pair in 'api_key=SECRET123' 'apikey=SECRET123' 'access_token=SECRET123' 'token=SECRET123' 'key=SECRET123' 'API_KEY=SECRET123'; do
  w=$(wred "GET https://relay.example/path?$pair&x=1")
  ck "watch redacts query credential ${pair%%=*}" "$(leaks "$w" 'SECRET123')"
done
n=$(nred "GET https://relay.example/path?api_key=SECRET123&x=1")
ck "notify redacts the same query credential" "$(leaks "$n" 'SECRET123')"

# ------------------------------------------------------ session/message ids
w=$(wred "session=$SES")
ck "watch truncates a session id" "$(leaks "$w" "$SES")"
ck "the truncated session keeps a recognisable prefix" \
  "$(printf '%s' "$w" | grep -q 'ses_AbCd…' && echo 0 || echo 1)"

w=$(wred "msg=$MSG")
ck "watch truncates a message id" "$(leaks "$w" "$MSG")"

# --------------------------------------------------------- no false positives
keep='run 2026-12-09T06:40:00Z sha=deadbeef port 8080 ok bot5 enabled streak=2/3'
ck "ordinary log text is unchanged" "$([ "$(wred "$keep")" = "$keep" ] && echo 0 || echo 1)"
ck "an 8-digit number without a colon is not a token" \
  "$([ "$(wred 'id 12345678 ok')" = 'id 12345678 ok' ] && echo 0 || echo 1)"
ck "a short sk- lookalike is not mangled" \
  "$([ "$(wred 'name sk-short')" = 'name sk-short' ] && echo 0 || echo 1)"

# -------------------------------------------------------------- log() itself
: > "$WATCH_LOG"
log "provider transport error detected: Authorization: Bearer $BEARER"
log "session=$SES after $BOT"
body=$(cat "$WATCH_LOG")
ck "log() prefixes an ISO timestamp" \
  "$(grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z ' "$WATCH_LOG" && echo 0 || echo 1)"
ck "log() writes one line per call" "$([ "$(wc -l < "$WATCH_LOG")" -eq 2 ] && echo 0 || echo 1)"
ck "log() never writes the Bearer value" "$(leaks "$body" "$BEARER")"
ck "log() never writes the bot token" "$(leaks "$body" "$BOT")"
ck "log() never writes the full session id" "$(leaks "$body" "$SES")"

# A multi-line error blob is redacted line by line, not just at the first line.
: > "$WATCH_LOG"
log "tunnel error:
Authorization: Bearer $BEARER
session=$SES"
body=$(cat "$WATCH_LOG")
ck "a multi-line payload is redacted on every line" "$(leaks "$body" "$BEARER")"
ck "the second line of a payload loses the session id" "$(leaks "$body" "$SES")"

# ------------------------------------------------------- cross-implementation
# Both copies must redact every shared class; a drift in either direction is a
# leak in the surface that copy feeds (public log or Telegram notice).
shape="https://api.telegram.org/bot$BOT/getMe"
ck "both copies redact a Telegram URL token" \
  "$([ "$(leaks "$(wred "$shape")" "$BOT")" = 0 ] && [ "$(leaks "$(nred "$shape")" "$BOT")" = 0 ] && echo 0 || echo 1)"
shape="Authorization: Bearer $BEARER"
ck "both copies redact a Bearer value" \
  "$([ "$(leaks "$(wred "$shape")" "$BEARER")" = 0 ] && [ "$(leaks "$(nred "$shape")" "$BEARER")" = 0 ] && echo 0 || echo 1)"
shape='x sk-abcdefghijklmnopqrstuv'
ck "both copies redact an sk- key" \
  "$([ "$(leaks "$(wred "$shape")" 'sk-abcdefghijklmnop')" = 0 ] && [ "$(leaks "$(nred "$shape")" 'sk-abcdefghijklmnop')" = 0 ] && echo 0 || echo 1)"
shape='?token=SECRET123'
ck "both copies redact a query token" \
  "$([ "$(leaks "$(wred "$shape")" 'SECRET123')" = 0 ] && [ "$(leaks "$(nred "$shape")" 'SECRET123')" = 0 ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "log-redaction: PASS ($total checks)"; else echo "log-redaction: FAIL ($total checks)"; fi
exit "$fail"
