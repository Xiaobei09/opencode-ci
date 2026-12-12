#!/usr/bin/env python3
"""Local HTTP->HTTPS gateway with one independently switchable exit per port.

The canonical proxy (`egress-proxy.py`, port 8089) is a CONNECT tunnel: Bun
opens TLS end-to-end and the proxy only sees `host:port`, so every session in
one OpenCode process necessarily shares that one exit. This gateway is the
other half of the per-session split:

    session model provider `opencode`    -> HTTPS_PROXY 127.0.0.1:8089
    session model provider `opencode-x1` -> baseURL http://127.0.0.1:8101/...

Each listener owns one slot directory:

    <state-dir>/slots/<lane>/upstream   direct | relay:ip:port | http:host:port
    <state-dir>/slots/<lane>/epoch      changed on upstream switch

A request is forwarded to the real provider over TLS. The slot's upstream
decides how the TCP connection reaches the provider edge. Responses, including
SSE streams, are relayed as bytes.

R3793 (operator: the gateway's 429 is immediate, not quota): the provider edge
checks the ordered TLS cipher list of the upstream client. Python's `ssl`
context cannot set the TLS 1.3 suite order, so every gateway request used to
fail with the same `FreeUsageLimitError` while the same body over Bun/curl was
200. The upstream leg now uses curl with the exact Bun cipher lists; the HTTP
request is still the original one (headers/body/session id are relayed
byte-for-byte), and curl does not decode chunked/content-encoded responses.

Env:
    EGRESS_GATEWAY_SLOTS      8101:1[,8102:2]  (port:lane)
    EGRESS_STATE_DIR          /tmp/egress
    EGRESS_GATEWAY_HOST       opencode.ai
    EGRESS_GATEWAY_PORT       443
    EGRESS_GATEWAY_TLS_VERIFY 1 (0 only for local tests)
    EGRESS_GATEWAY_IDLE_TIMEOUT 900
    EGRESS_GATEWAY_CURL       curl (override for tests)
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE_DIR = os.environ.get("EGRESS_STATE_DIR", "/tmp/egress")
TARGET_HOST = os.environ.get("EGRESS_GATEWAY_HOST", "opencode.ai")
TARGET_PORT = int(os.environ.get("EGRESS_GATEWAY_PORT", "443"))
TLS_VERIFY = os.environ.get("EGRESS_GATEWAY_TLS_VERIFY", "1") != "0"
IDLE_TIMEOUT = int(os.environ.get("EGRESS_GATEWAY_IDLE_TIMEOUT", "900"))
CURL = os.environ.get("EGRESS_GATEWAY_CURL") or shutil.which("curl") or "curl"
# Bun/BoringSSL's ordered ClientHello lists (see opencode-free-tier-curl-200.md).
# Both lists must match exactly; reversing them or adding one cipher gets 429.
CIPHERS = os.environ.get(
    "EGRESS_GATEWAY_CIPHERS",
    "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:"
    "ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:"
    "ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:"
    "ECDHE-ECDSA-AES128-SHA:ECDHE-RSA-AES128-SHA:"
    "ECDHE-ECDSA-AES256-SHA:ECDHE-RSA-AES256-SHA:"
    "AES128-GCM-SHA256:AES256-GCM-SHA384:AES128-SHA:AES256-SHA",
)
TLS13_CIPHERS = os.environ.get(
    "EGRESS_GATEWAY_TLS13_CIPHERS",
    "TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256",
)
FALLBACK_UA = "opencode/latest/2.5.1/cli"

HOP_BY_HOP = {
    "connection",
    "proxy-connection",
    "keep-alive",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "expect",
    "host",
    "content-length",
}
# A response keeps Content-Length/Transfer-Encoding: the body is relayed
# byte-for-byte, so dropping the framing headers would corrupt chunked SSE.
RESPONSE_HOP_BY_HOP = {"connection", "proxy-connection", "keep-alive", "trailer", "upgrade"}


def log(lane, message):
    print(f"lane={lane} {message}", flush=True)


def parse_slots(raw):
    slots = []
    for item in str(raw or "").split(","):
        item = item.strip()
        if not item:
            continue
        if ":" in item:
            port_s, lane_s = item.split(":", 1)
        else:
            port_s, lane_s = item, item
        try:
            port = int(port_s)
            lane = int(lane_s)
        except ValueError:
            raise SystemExit(f"invalid EGRESS_GATEWAY_SLOTS entry: {item!r}")
        if not (1 <= port <= 65535) or lane < 1:
            raise SystemExit(f"invalid EGRESS_GATEWAY_SLOTS entry: {item!r}")
        slots.append((port, lane))
    if not slots:
        raise SystemExit("EGRESS_GATEWAY_SLOTS is empty")
    return slots


def slot_dir(lane):
    return os.path.join(STATE_DIR, "slots", str(lane))


def upstream_path(lane):
    return os.path.join(slot_dir(lane), "upstream")


def read_upstream(lane):
    try:
        with open(upstream_path(lane), encoding="utf-8") as f:
            return f.readline().strip()
    except OSError:
        return ""


def upstream_args(upstream):
    """Curl routing for one slot; never fall back to an implicit direct route."""
    if upstream == "direct":
        return ["--proxy", ""]
    if upstream.startswith("relay:"):
        hp = upstream[len("relay:") :]
        ip, port_s = hp.rsplit(":", 1)
        int(port_s)  # validate early, before spawning curl
        return [
            "--proxy",
            "",
            "--connect-to",
            f"{TARGET_HOST}:{TARGET_PORT}:{ip}:{port_s}",
        ]
    if upstream.startswith("http:"):
        hp = upstream[len("http:") :]
        return ["--proxy", f"http://{hp}"]
    raise OSError(f"invalid/missing upstream {upstream!r}; refusing implicit direct")


class GatewayServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, addr, handler, lane):
        super().__init__(addr, handler)
        self.lane = lane


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "opencode-egress-gateway/1"

    def log_message(self, fmt, *args):
        # Never let BaseHTTPRequestHandler print raw request lines: they may
        # contain query strings. Explicit connect/close lines below are enough.
        return

    @property
    def lane(self):
        return getattr(self.server, "lane", 0)

    def _json(self, status, body):
        data = json.dumps(body, ensure_ascii=False, sort_keys=True).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)
        self.close_connection = True

    def do_GET(self):
        if self.path.split("?", 1)[0] != "/__egress_health":
            # Provider discovery (`GET /models`, etc.) must use the same lane
            # as inference; otherwise the alias provider can look empty/404.
            self._proxy()
            return
        up = read_upstream(self.lane)
        ready = up == "direct" or up.startswith("relay:") or up.startswith("http:")
        self._json(
            200,
            {
                "ok": True,
                "lane": self.lane,
                "port": self.server.server_address[1],
                "upstream": up,
                "ready": ready,
                "target": f"{TARGET_HOST}:{TARGET_PORT}",
                "transport": "curl",
                "ciphers": "bun",
            },
        )

    def do_HEAD(self):
        self._proxy()

    def _read_chunked(self):
        body = bytearray()
        while True:
            line = self.rfile.readline(65536)
            if not line:
                break
            size_s = line.split(b";", 1)[0].strip()
            try:
                size = int(size_s, 16)
            except ValueError:
                raise OSError("invalid chunk size")
            if size == 0:
                # Consume trailers up to the terminating blank line.
                while True:
                    trailer = self.rfile.readline(65536)
                    if trailer in (b"\r\n", b"\n", b""):
                        break
                break
            body += self.rfile.read(size)
            self.rfile.read(2)
        return bytes(body)

    def _read_body(self):
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            return self._read_chunked()
        length_s = self.headers.get("Content-Length", "")
        if not length_s:
            return b""
        length = int(length_s)
        if length < 0 or length > 64 * 1024 * 1024:
            raise OSError(f"invalid Content-Length {length}")
        body = b""
        while len(body) < length:
            chunk = self.rfile.read(length - len(body))
            if not chunk:
                break
            body += chunk
        return body

    def do_POST(self):
        self._proxy()

    def do_PUT(self):
        self._proxy()

    def do_PATCH(self):
        self._proxy()

    def do_DELETE(self):
        self._proxy()

    def _proxy(self):
        lane = self.lane
        upstream = read_upstream(lane)
        proc = None
        body_path = None
        started = False
        try:
            body = self._read_body()
            route = upstream_args(upstream)

            authority = TARGET_HOST if TARGET_PORT == 443 else f"{TARGET_HOST}:{TARGET_PORT}"
            url = f"https://{authority}{self.path}"
            cmd = [
                CURL,
                "-q",
                "-sS",
                "-N",
                "--http1.1",
                "--raw",
                "--no-buffer",
                "--max-time",
                str(IDLE_TIMEOUT),
                "--ciphers",
                CIPHERS,
                "--tls13-ciphers",
                TLS13_CIPHERS,
                "--dump-header",
                "-",
                "--request",
                self.command,
                *route,
            ]
            if not TLS_VERIFY:
                cmd.append("-k")

            seen_ua = False
            for name, value in self.headers.items():
                if name.lower() in HOP_BY_HOP:
                    continue
                if name.lower() == "user-agent":
                    seen_ua = True
                cmd += ["-H", f"{name}: {value}"]
            if not seen_ua:
                cmd += ["-H", f"User-Agent: {FALLBACK_UA}"]

            if body:
                fd, body_path = tempfile.mkstemp(prefix="egress-gw-", suffix=".body")
                with os.fdopen(fd, "wb") as f:
                    f.write(body)
                cmd += ["--data-binary", f"@{body_path}"]
            elif self.command in ("POST", "PUT", "PATCH"):
                cmd += ["-H", "Content-Length: 0"]

            cmd.append(url)
            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                bufsize=0,
            )
            stdout_fd = proc.stdout.fileno()

            buf = b""
            while True:
                while b"\r\n\r\n" not in buf:
                    chunk = os.read(stdout_fd, 65536)
                    if not chunk:
                        break
                    buf += chunk
                if b"\r\n\r\n" not in buf:
                    err = b""
                    if proc.stderr is not None:
                        err = proc.stderr.read(4096)
                    raise OSError(
                        "empty provider response"
                        + (f": {err.decode('utf-8', 'replace').strip()}" if err else "")
                    )
                head, buf = buf.split(b"\r\n\r\n", 1)
                lines = head.split(b"\r\n")
                parts = lines[0].decode("latin1", "replace").split(" ", 2)
                status = int(parts[1]) if len(parts) > 1 else 502
                if 100 <= status < 200:
                    # Skip interim responses and parse the next header block.
                    continue
                reason = parts[2] if len(parts) > 2 else ""
                break

            sent = len(body)
            received = len(buf)
            started = True
            self.send_response_only(status, reason)
            for line in lines[1:]:
                if not line:
                    continue
                name, _, value = line.decode("latin1", "replace").partition(":")
                if name.strip().lower() in RESPONSE_HOP_BY_HOP:
                    continue
                self.send_header(name.strip(), value.strip())
            self.send_header("Connection", "close")
            self.end_headers()
            if buf:
                self.wfile.write(buf)
                self.wfile.flush()

            log(lane, f"connect target={TARGET_HOST} upstream={upstream} status={status}")
            while True:
                data = os.read(stdout_fd, 65536)
                if not data:
                    break
                received += len(data)
                self.wfile.write(data)
                self.wfile.flush()
            self.close_connection = True
            rc = proc.wait(timeout=5)
            if rc != 0:
                log(lane, f"curl exit={rc} target={TARGET_HOST} upstream={upstream}")
            log(lane, f"close target={TARGET_HOST} upstream={upstream} sent={sent} recv={received}")
        except (BrokenPipeError, ConnectionResetError):
            # The client closed the SSE stream first (normal after [DONE], and
            # expected when a turn is aborted). Not a gateway failure.
            log(lane, f"client closed target={TARGET_HOST} upstream={upstream}")
            self.close_connection = True
        except Exception as exc:  # noqa: BLE001
            log(lane, f"error target={TARGET_HOST} upstream={upstream!r} {exc}")
            if not started and not self.wfile.closed:
                try:
                    self.send_response(502)
                    self.send_header("Content-Type", "text/plain")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(b"egress gateway error\n")
                except OSError:
                    pass
            self.close_connection = True
        finally:
            if proc is not None:
                if proc.poll() is None:
                    try:
                        proc.kill()
                    except OSError:
                        pass
                for stream in (proc.stdout, proc.stderr):
                    if stream is not None:
                        try:
                            stream.close()
                        except OSError:
                            pass
                try:
                    proc.wait(timeout=1)
                except Exception:  # noqa: BLE001
                    pass
            if body_path is not None:
                try:
                    os.unlink(body_path)
                except OSError:
                    pass


def serve(port, lane, ready):
    try:
        server = GatewayServer(("127.0.0.1", port), Handler, lane)
    except OSError as exc:
        print(f"lane={lane} listen 127.0.0.1:{port} failed: {exc}", flush=True)
        ready.set()
        return
    print(
        f"lane={lane} listening 127.0.0.1:{port} "
        f"state={slot_dir(lane)} target={TARGET_HOST}:{TARGET_PORT}",
        flush=True,
    )
    ready.set()
    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        server.server_close()


def main():
    slots = parse_slots(os.environ.get("EGRESS_GATEWAY_SLOTS", "8101:1"))
    os.makedirs(STATE_DIR, exist_ok=True)
    threads = []
    ready = threading.Event()
    for port, lane in slots:
        t = threading.Thread(target=serve, args=(port, lane, ready), daemon=True)
        t.start()
        threads.append(t)
    ready.wait(5)
    if not any(t.is_alive() for t in threads):
        print("all gateway listeners failed", file=sys.stderr, flush=True)
        return 1
    try:
        for t in threads:
            t.join()
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
