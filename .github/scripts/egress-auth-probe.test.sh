#!/usr/bin/env bash
# R3562: the auth/edge-block confirmation probe must hit the inference path.
#
# Incident (2026-12-09 02:36): the host kept failing `POST
# /inference/openai/v1/chat/completions` with Cloudflare `Edge IP Restricted`
# (HTTP 403), while the R3074 probe to `/zen/v1/models` returned 200 from the
# same exit. The watcher therefore logged every real 403 as "stale TUI history"
# and never blacklisted or hot-switched the egress. The probe now targets the
# inference endpoint with a zero-message POST (healthy -> 400), so a live 403
# is real evidence. Dynamic stub below locks the request shape and the verdict.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
LIB="$HERE/egress-lib.sh"
WATCH="$HERE/egress-watch.sh"
WF="$ROOT/.github/workflows/iterate.yml"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Keep lib state away from the real $HOME selection/blacklist files.
export EGRESS_STATE_DIR="$tmp/egress"
export EGRESS_USAGE="$tmp/egress-usage.json"
export EGRESS_BLACKLIST="$tmp/egress-blacklist.json"

port=$(python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)

REQ_LOG="$tmp/requests.log"
python3 - "$port" "$REQ_LOG" <<'PY' &
import http.server, socketserver, sys
port, log = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def _handle(self, code):
        n = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(n) if n else b""
        with open(log, "a") as f:
            f.write(f"{self.command} {self.path} {body.decode('utf-8', 'replace')}\n")
        self.send_response(code)
        self.send_header("content-length", "0")
        self.end_headers()
    def do_POST(self):
        if self.path.endswith("/blocked") or self.path.endswith("/incident-inference"):
            self._handle(403)
        elif self.path.endswith("/healthy"):
            self._handle(400)
        else:
            self._handle(200)
    def do_GET(self):
        if self.path.endswith("/blocked"):
            self._handle(403)
        else:
            # R3562 incident shape: Cloudflare's edge rule is path-scoped, so the
            # legacy `/zen/v1/models` probe answers 200 from a blocked exit.
            self._handle(200)
    def log_message(self, *a):
        pass
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("127.0.0.1", port), H) as srv:
    srv.serve_forever()
PY
stub_pid=$!
trap 'kill "$stub_pid" 2>/dev/null; rm -rf "$tmp"' EXIT
for _ in $(seq 1 50); do
  curl -sS -o /dev/null --noproxy '*' "http://127.0.0.1:$port/ok" 2>/dev/null && break
  sleep 0.1
done

# shellcheck source=egress-lib.sh
. "$LIB"
export EGRESS_LOCAL_PORT="$port"
export EGRESS_AUTH_PROBE_URL="http://127.0.0.1:$port/blocked"
blocked=$(egress_auth_probe_code)
ck "stub 403: probe returns 403" "$([ "$blocked" = "403" ] && echo 0 || echo 1)"
ck "stub 403: verdict=blocked" "$([ "$(egress_auth_probe_verdict "$blocked")" = "blocked" ] && echo 0 || echo 1)"

export EGRESS_AUTH_PROBE_URL="http://127.0.0.1:$port/healthy"
healthy=$(egress_auth_probe_code)
ck "stub 400 (zero-message healthy): probe returns 400" "$([ "$healthy" = "400" ] && echo 0 || echo 1)"
ck "stub 400: verdict=not-confirmed" "$([ "$(egress_auth_probe_verdict "$healthy")" = "not-confirmed" ] && echo 0 || echo 1)"
ck "empty/none verdict=not-confirmed" "$([ "$(egress_auth_probe_verdict "")" = "not-confirmed" ] && echo 0 || echo 1)"
ck "404 verdict=not-confirmed" "$([ "$(egress_auth_probe_verdict 404)" = "not-confirmed" ] && echo 0 || echo 1)"

# R3562 incident shape (2026-12-09 02:36): the SAME exit answers 200 on the
# legacy `/zen/v1/models` path but 403 on the inference path. The old probe
# therefore said "not-confirmed" and the round never switched; the inference
# probe must say "blocked". This is the regression that ties the test to the
# real incident instead of only testing the stub in isolation.
legacy=$(curl -sS -o /dev/null -w '%{http_code}' -m 5 --noproxy '' \
  -x "http://127.0.0.1:$port" "http://127.0.0.1:$port/zen/v1/models" 2>/dev/null)
ck "incident: legacy models probe still sees 200 on a blocked exit" \
  "$([ "$legacy" = "200" ] && echo 0 || echo 1)"
ck "incident: legacy 200 would keep the exit (old bug reproduced)" \
  "$([ "$(egress_auth_probe_verdict "$legacy")" = "not-confirmed" ] && echo 0 || echo 1)"
export EGRESS_AUTH_PROBE_URL="http://127.0.0.1:$port/incident-inference"
incident=$(egress_auth_probe_code)
ck "incident: inference probe sees the same exit as 403" \
  "$([ "$incident" = "403" ] && echo 0 || echo 1)"
ck "incident: inference 403 -> verdict=blocked (exit switches)" \
  "$([ "$(egress_auth_probe_verdict "$incident")" = "blocked" ] && echo 0 || echo 1)"

# R3563: the same probe is reused at selection time for the candidate's own
# path (direct / relay / http), so a path-scoped edge block is rejected before
# a round burns on it.
export EGRESS_AUTH_PROBE_URL="http://127.0.0.1:$port/blocked"
direct_code=$(egress_auth_probe_code direct)
ck "direct kind: 403 from the runner's own egress is visible" \
  "$([ "$direct_code" = "403" ] && echo 0 || echo 1)"
ck "direct kind: 403 -> blocked (candidate rejected)" \
  "$([ "$(egress_edge_probe_verdict "$direct_code")" = "blocked" ] && echo 0 || echo 1)"

http_code=$(egress_auth_probe_code http "127.0.0.1:$port")
ck "http kind: probe goes through the candidate proxy" \
  "$([ "$http_code" = "403" ] && echo 0 || echo 1)"

export EGRESS_AUTH_PROBE_URL="http://127.0.0.1:$port/healthy"
ck "direct kind: healthy zero-message 400 -> ok" \
  "$([ "$(egress_edge_probe_verdict "$(egress_auth_probe_code direct)")" = "ok" ] && echo 0 || echo 1)"
ck "http kind: healthy 400 -> ok" \
  "$([ "$(egress_edge_probe_verdict "$(egress_auth_probe_code http "127.0.0.1:$port")")" = "ok" ] && echo 0 || echo 1)"
ck "relay kind: uses --connect-to so TLS SNI/Host stays opencode.ai" \
  "$(grep -qF -- '--connect-to "opencode.ai:443:' "$LIB" && echo 0 || echo 1)"
ck "selector preflight rejects edge-blocked candidates" \
  "$(grep -qF '403\tedge_blocked' "$HERE/egress-preflight-path.sh" && echo 0 || echo 1)"
ck "preflight keeps its own probe timeout budget" \
  "$(grep -qF 'egress_auth_probe_code "$KIND" "$TARGET" "$TMO"' "$HERE/egress-preflight-path.sh" && echo 0 || echo 1)"

# Request shape: POST with the zero-message body, through the proxy port.
line=$(grep -F '/healthy' "$REQ_LOG" | tail -1)
ck "probe uses POST" "$(printf '%s' "$line" | grep -q '^POST ' && echo 0 || echo 1)"
ck "probe sends zero-message JSON body" "$(printf '%s' "$line" | grep -qF '{"messages":[]}' && echo 0 || echo 1)"

# Defaults and wiring.
ck "default probe URL is the inference chat path" \
  "$(grep -qF 'EGRESS_AUTH_PROBE_URL="${EGRESS_AUTH_PROBE_URL:-https://opencode.ai/inference/openai/v1/chat/completions}"' "$LIB" && echo 0 || echo 1)"
ck "default probe method is POST" \
  "$(grep -qF 'EGRESS_AUTH_PROBE_METHOD="${EGRESS_AUTH_PROBE_METHOD:-POST}"' "$LIB" && echo 0 || echo 1)"
ck "no probe default points at /zen/v1/models" \
  "$(! grep -qE 'EGRESS_AUTH_PROBE_URL.*zen/v1/models' "$LIB" "$WATCH" && echo 0 || echo 1)"
ck "watcher delegates to egress_auth_probe_code" \
  "$(grep -qF 'egress_auth_probe_code' "$WATCH" && echo 0 || echo 1)"
ck "watcher decision uses egress_auth_probe_verdict" \
  "$(grep -qF 'egress_auth_probe_verdict' "$WATCH" && echo 0 || echo 1)"
ck "R3074 stale-repaint protection kept (only live 403 stops)" \
  "$(grep -qF 'ignoring 403 text without a live 403 probe' "$WATCH" && echo 0 || echo 1)"
ck "workflow registers egress-auth-probe.test.sh" \
  "$(grep -qF 'egress-auth-probe.test.sh' "$WF" && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "egress-auth-probe: FAIL"
  exit 1
fi
echo "egress-auth-probe: PASS"
