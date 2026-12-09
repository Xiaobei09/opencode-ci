#!/usr/bin/env bash
# R3563: selection-time edge-block rejection.
#
# 2026-12-09 02:36 incident: Cloudflare's `Edge IP Restricted` rule is
# path-scoped. The candidate's trace (and the old `/zen/v1/models` probe)
# answered 200 while the inference path answered 403, so a blocked exit could
# still be selected and the round died on its first real turn. The path
# preflight now sends the same zero-message POST to the inference path and
# rejects a 403 candidate up front (still zero metered messages).
#
# Dynamic test: a local stub serves the trace and the inference path; the real
# preflight script must return `403<TAB>edge_blocked` for a blocked candidate
# and `200<TAB>path_ok` for a healthy one.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PREFLIGHT="$HERE/egress-preflight-path.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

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
    def _send(self, code, body=b""):
        self.send_response(code)
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        if self.path.endswith("/trace"):
            self._send(200, b"ip=1.2.3.4\n")
        elif self.path.endswith("/blocked"):
            self._send(403)
        else:
            self._send(200)
    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(n) if n else b""
        with open(log, "a") as f:
            f.write(f"{self.command} {self.path} {body.decode('utf-8', 'replace')}\n")
        if self.path.endswith("/blocked"):
            self._send(403)
        elif self.path.endswith("/healthy"):
            self._send(400)
        else:
            self._send(200)
    def log_message(self, *a):
        pass
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("127.0.0.1", port), H) as srv:
    srv.serve_forever()
PY
stub_pid=$!
trap 'kill "$stub_pid" 2>/dev/null; rm -rf "$tmp"' EXIT
for _ in $(seq 1 50); do
  curl -sS -o /dev/null --noproxy '*' "http://127.0.0.1:$port/trace" 2>/dev/null && break
  sleep 0.1
done

export EGRESS_STATE_DIR="$tmp/egress"
export EGRESS_USAGE="$tmp/egress-usage.json"
export EGRESS_BLACKLIST="$tmp/egress-blacklist.json"
export EGRESS_TRACE_URL="http://127.0.0.1:$port/trace"
export EGRESS_EXPECTED_IP="1.2.3.4"
export EGRESS_AUTH_PROBE_URL="http://127.0.0.1:$port/blocked"
export EGRESS_PREFLIGHT_META="$tmp/meta-blocked"

out=$(bash "$PREFLIGHT" direct "" 5 2>/dev/null)
ck "blocked inference path: preflight rejects with 403 edge_blocked" \
  "$([ "$out" = "$(printf '403\tedge_blocked')" ] && echo 0 || echo 1)"
ck "blocked inference path: meta records edge=blocked" \
  "$(grep -qx 'edge=blocked' "$EGRESS_PREFLIGHT_META" 2>/dev/null && echo 0 || echo 1)"
ck "blocked inference path: trace meta still says messages=0" \
  "$(grep -qx 'messages=0' "$EGRESS_PREFLIGHT_META" 2>/dev/null && echo 0 || echo 1)"
ck "blocked inference path: probe used POST with zero messages" \
  "$(grep -qF 'POST /blocked {"messages":[]}' "$REQ_LOG" 2>/dev/null && echo 0 || echo 1)"

export EGRESS_AUTH_PROBE_URL="http://127.0.0.1:$port/healthy"
export EGRESS_PREFLIGHT_META="$tmp/meta-healthy"
out=$(bash "$PREFLIGHT" direct "" 5 2>/dev/null)
ck "healthy inference path: preflight still passes with 200 path_ok" \
  "$([ "$out" = "$(printf '200\tpath_ok')" ] && echo 0 || echo 1)"
ck "healthy inference path: meta records edge=400" \
  "$(grep -qx 'edge=400' "$EGRESS_PREFLIGHT_META" 2>/dev/null && echo 0 || echo 1)"

# The old `/zen/v1/models` probe could stay 200 on a blocked exit; the new
# default must not point there.
ck "no probe default points at /zen/v1/models" \
  "$(! grep -qE 'PROBE_URL.*zen/v1/models' "$HERE/egress-lib.sh" && echo 0 || echo 1)"

# R3563: an edge-blocked candidate is exit-scoped. Both selection paths must
# record the exit IP and ban it under the same reason/horizon the watcher uses,
# otherwise another relay sharing that exit is retried immediately.
ck "select-proxy maps edge_blocked to the exit-scoped provider-auth reason" \
  "$(grep -qF '[ "$why" = "edge_blocked" ] && bl_reason="provider-auth-403-edge-ip"' "$HERE/select-proxy.sh" && echo 0 || echo 1)"
ck "rotate maps edge_blocked to the exit-scoped provider-auth reason" \
  "$(grep -qF 'bl_reason="provider-auth-403-edge-ip"' "$HERE/egress-rotate.sh" && echo 0 || echo 1)"
ck "rotate bans an edge-blocked candidate for the 6h horizon" \
  "$(grep -qF 'fail_ttl=21600' "$HERE/egress-rotate.sh" && echo 0 || echo 1)"

# The reason predicate is what makes the exit key land in the blacklist.
# shellcheck source=egress-lib.sh
. "$HERE/egress-lib.sh"
ck "provider-auth reason is exit-scoped" \
  "$(egress_bl_reason_is_exit_scoped 'provider-auth-403-edge-ip' && echo 0 || echo 1)"
ck "edge_blocked alone would NOT be exit-scoped (mapping is required)" \
  "$(! egress_bl_reason_is_exit_scoped 'edge_blocked' && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then
  echo "egress-preflight-edge: FAIL"
  exit 1
fi
echo "egress-preflight-edge: PASS"
