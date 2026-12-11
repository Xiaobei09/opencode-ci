#!/usr/bin/env bash
# R3770: offline regression for the per-session egress gateway.
#
# The gateway is the only path for alias providers (`opencode-xN`). A silent
# regression here either sends a session out of its lane or makes the lane
# unusable (404 on GET /models, no SSE). This test starts a local TLS origin
# and two gateway listeners in one process, so it needs no provider quota and
# no external network:
#   * health is per lane and reports readiness from the slot upstream;
#   * GET /models is proxied (not the old 404);
#   * POST bodies are relayed byte-for-byte;
#   * SSE chunks arrive incrementally, not buffered until EOF;
#   * a missing upstream fails closed with 502 (never implicit direct).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec python3 - "$HERE/egress-gateway.py" <<'PY'
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

GATEWAY = sys.argv[1]
fail = 0
total = 0


def ck(name, ok, detail=""):
    global fail, total
    total += 1
    if ok:
        print(f"PASS  {name}")
    else:
        fail += 1
        print(f"FAIL  {name}{(': ' + str(detail)) if detail else ''}")


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class Origin(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        return

    def _send(self, status, body, ctype="application/json"):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def do_GET(self):
        if self.path.split("?", 1)[0] == "/sse":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()
            for i in range(3):
                self.wfile.write(f"data: {i}\n\n".encode())
                self.wfile.flush()
                time.sleep(0.15)
            self.close_connection = True
            return
        self._send(200, json.dumps({"path": self.path, "method": "GET"}).encode())

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        self._send(200, json.dumps({"path": self.path, "echo": body.decode("utf-8", "replace")}).encode())


def wait_health(port, lane, timeout=8.0):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/__egress_health", timeout=1) as r:
                j = json.loads(r.read())
                if j.get("ok") and j.get("lane") == lane:
                    return j
        except Exception as exc:  # noqa: BLE001
            last = exc
        time.sleep(0.1)
    raise RuntimeError(f"health never became ready on {port}: {last}")


def main():
    if not shutil.which("openssl"):
        print("FAIL  openssl is required to build the local TLS origin")
        return 1
    td = Path(tempfile.mkdtemp(prefix="egress-gateway-test."))
    proc = None
    origin = None
    try:
        cert = td / "cert.pem"
        key = td / "key.pem"
        subprocess.run(
            [
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", str(key), "-out", str(cert), "-days", "1",
                "-subj", "/CN=127.0.0.1",
                "-addext", "subjectAltName=IP:127.0.0.1",
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        origin = ThreadingHTTPServer(("127.0.0.1", 0), Origin)
        sctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        sctx.load_cert_chain(str(cert), str(key))
        origin.socket = sctx.wrap_socket(origin.socket, server_side=True)
        threading.Thread(target=origin.serve_forever, daemon=True).start()
        origin_port = origin.server_address[1]

        p1, p2 = free_port(), free_port()
        state = td / "state"
        (state / "slots" / "1").mkdir(parents=True)
        (state / "slots" / "2").mkdir(parents=True)
        (state / "slots" / "1" / "upstream").write_text("direct\n")
        (state / "slots" / "2" / "upstream").write_text("direct\n")
        env = dict(os.environ)
        env.update(
            {
                "EGRESS_GATEWAY_SLOTS": f"{p1}:1,{p2}:2",
                "EGRESS_STATE_DIR": str(state),
                "EGRESS_GATEWAY_HOST": "127.0.0.1",
                "EGRESS_GATEWAY_PORT": str(origin_port),
                "EGRESS_GATEWAY_TLS_VERIFY": "0",
            }
        )
        log = open(td / "gateway.log", "wb")
        proc = subprocess.Popen([sys.executable, GATEWAY], env=env, stdout=log, stderr=subprocess.STDOUT)

        j1 = wait_health(p1, 1)
        j2 = wait_health(p2, 2)
        ck("one process serves independent lanes", j1["port"] == p1 and j2["port"] == p2, (j1, j2))
        ck("health reports the slot upstream as ready", j1["ready"] is True and j2["ready"] is True, (j1, j2))

        with urllib.request.urlopen(f"http://127.0.0.1:{p1}/models?x=1", timeout=5) as r:
            body = json.loads(r.read())
        ck("GET /models is proxied on the lane (not 404)", body.get("path") == "/models?x=1", body)

        req = urllib.request.Request(
            f"http://127.0.0.1:{p1}/inference/openai/v1/chat/completions",
            data=b'{"model":"m","stream":false}',
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=5) as r:
            body = json.loads(r.read())
        ck("POST body reaches the provider unchanged", body.get("echo") == '{"model":"m","stream":false}', body)

        # SSE must be relayed chunk-by-chunk: read lines while the origin is
        # still sleeping between events. Buffering until EOF would deadlock the
        # 3s ceiling below or return one blob after the last sleep.
        with urllib.request.urlopen(f"http://127.0.0.1:{p1}/sse", timeout=5) as r:
            got = []
            t0 = time.time()
            for raw in r:
                line = raw.decode().strip()
                if line.startswith("data:"):
                    got.append(line)
                    if len(got) == 3:
                        break
            elapsed = time.time() - t0
        ck("SSE events arrive incrementally", got == ["data: 0", "data: 1", "data: 2"] and elapsed < 2.5, (got, elapsed))

        # Fail closed: removing the slot upstream must produce 502, not an
        # implicit direct connection.
        (state / "slots" / "1" / "upstream").unlink()
        try:
            urllib.request.urlopen(f"http://127.0.0.1:{p1}/models", timeout=5)
            status = 200
        except urllib.error.HTTPError as exc:
            status = exc.code
        ck("missing upstream fails closed with 502", status == 502, status)
        time.sleep(0.2)
        text = (td / "gateway.log").read_text(errors="replace")
        ck("failure is logged with the missing upstream", "invalid/missing upstream" in text, text[-300:])
    finally:
        if proc is not None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
        if origin is not None:
            origin.shutdown()
        shutil.rmtree(td, ignore_errors=True)

    print(f"\n{total - fail}/{total} passed")
    return 1 if fail else 0


sys.exit(main())
PY
