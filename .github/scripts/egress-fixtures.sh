#!/usr/bin/env bash
# R3787: shared offline fixtures for egress dynamic tests.
#
# The two hot-switch dynamic suites used to inline their own fake probe-server
# and fake zengate. That is exactly the copy-paste surface that silently drifts:
# one test learns a new meta key or start-failure contract and the other keeps
# passing against the old stub. The stubs live once under fixtures/ and are
# copied into the test's temporary scripts dir by the helpers below.
#
# Usage (source after HERE is set):
#   . "$HERE/egress-fixtures.sh"
#   ef_write_fake_probe_server "$SCRIPTS/egress-probe-server.sh"
#   ef_write_fake_zengate "$SCRIPTS/egress-preflight-zengate.sh"
#   port=$(ef_free_port)
#   ef_wait_port "$port" 5
set -uo pipefail

EF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ef_free_port: print an unused TCP port on 127.0.0.1.
ef_free_port() {
  python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
}

# ef_wait_port <port> [timeout_seconds]
ef_wait_port() {
  local port="$1" timeout="${2:-5}" tries i
  case "$timeout" in ''|*[!0-9]*) timeout=5 ;; esac
  tries=$((timeout * 10))
  for ((i = 0; i < tries; i++)); do
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      exec 3>&- 3<&-
      return 0
    fi
    sleep 0.1
  done
  return 1
}

# ef_write_fake_probe_server <dest>
ef_write_fake_probe_server() {
  local dest="$1"
  cp "$EF_DIR/fixtures/fake-egress-probe-server.sh" "$dest"
  chmod +x "$dest"
}

# ef_write_fake_zengate <dest>
ef_write_fake_zengate() {
  local dest="$1"
  cp "$EF_DIR/fixtures/fake-egress-preflight-zengate.sh" "$dest"
  chmod +x "$dest"
}
