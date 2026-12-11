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
decides how the TCP connection reaches the provider edge; TLS stays
end-to-end (this process does not terminate the provider connection, it only
acts as the client). Responses, including SSE streams, are relayed as bytes.

Env:
    EGRESS_GATEWAY_SLOTS      8101:1[,8102:2]  (port:lane)
    EGRESS_STATE_DIR          /tmp/egress
    EGRESS_GATEWAY_HOST       opencode.ai
    EGRESS_GATEWAY_PORT       443
    EGRESS_GATEWAY_TLS_VERIFY 1 (0 only for local tests)
    EGRESS_GATEWAY_IDLE_TIMEOUT 900
"""
import json
import os
import socket
import ssl
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE_DIR = os.environ.get("EGRESS_STATE_DIR", "/tmp/egress")
TARGET_HOST = os.environ.get("EGRESS_GATEWAY_HOST", "opencode.ai")
TARGET_PORT = int(os.environ.get("EGRESS_GATEWAY_PORT", "443"))
TLS_VERIFY = os.environ.get("EGRESS_GATEWAY_TLS_VERIFY", "1") != "0"
IDLE_TIMEOUT = int(os.environ.get("EGRESS_GATEWAY_IDLE_TIMEOUT", "900"))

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


def recv_headers(sock):
    data = b""
    while b"\r\n\r\n" not in data and len(data) < 65536:
        chunk = sock.recv(4096)
        if not chunk:
            break
        data += chunk
    if b"\r\n\r\n" in data:
        head, rest = data.split(b"\r\n\r\n", 1)
        return head + b"\r\n\r\n", rest
    return data, b""


def open_http_proxy(proxy_hp):
    """CONNECT to the provider through an HTTP proxy; return the raw tunnel."""
    ph, pp = proxy_hp.rsplit(":", 1)
    s = socket.create_connection((ph, int(pp)), timeout=15)
    req = (
        f"CONNECT {TARGET_HOST}:{TARGET_PORT} HTTP/1.1\r\n"
        f"Host: {TARGET_HOST}:{TARGET_PORT}\r\n"
        "Proxy-Connection: keep-alive\r\n\r\n"
    ).encode()
    s.sendall(req)
    head, rest = recv_headers(s)
    first = head.split(b"\r\n", 1)[0].decode("latin1", "replace")
    if not first.startswith("HTTP/1.1 200") and not first.startswith("HTTP/1.0 200"):
        try:
            s.close()
        except OSError:
            pass
        raise OSError(f"proxy CONNECT rejected: {first}")
    if rest:
        # A CONNECT response must not carry provider bytes before our request;
        # keep the socket but drop anything the proxy unexpectedly appended.
        pass
    return s


def open_provider(upstream):
    """Open a TCP tunnel to the provider according to the slot's upstream."""
    if upstream == "direct":
        return socket.create_connection((TARGET_HOST, TARGET_PORT), timeout=15), "direct"
    if upstream.startswith("relay:"):
        hp = upstream[len("relay:") :]
        ip, port_s = hp.rsplit(":", 1)
        return socket.create_connection((ip, int(port_s)), timeout=15), hp
    if upstream.startswith("http:"):
        hp = upstream[len("http:") :]
        return open_http_proxy(hp), hp
    raise OSError(f"invalid/missing upstream {upstream!r}; refusing implicit direct")


def tls_wrap(sock):
    if not TLS_VERIFY:
        ctx = ssl._create_unverified_context()
    else:
        ctx = ssl.create_default_context()
    return ctx.wrap_socket(sock, server_hostname=TARGET_HOST)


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
        provider = None
        try:
            body = self._read_body()
            raw, label = open_provider(upstream)
            provider = tls_wrap(raw)
            provider.settimeout(IDLE_TIMEOUT)

            headers = []
            for name, value in self.headers.items():
                if name.lower() in HOP_BY_HOP:
                    continue
                headers.append(f"{name}: {value}")
            request = (
                f"{self.command} {self.path} HTTP/1.1\r\n"
                f"Host: {TARGET_HOST}\r\n"
                f"Content-Length: {len(body)}\r\n"
                "Connection: close\r\n"
                + "\r\n".join(headers)
                + ("\r\n" if headers else "")
                + "\r\n"
            ).encode("latin1")
            provider.sendall(request)
            if body:
                provider.sendall(body)

            head, rest = recv_headers(provider)
            if not head:
                raise OSError("empty provider response")
            lines = head.split(b"\r\n")
            status_line = lines[0].decode("latin1", "replace")
            parts = status_line.split(" ", 2)
            status = int(parts[1]) if len(parts) > 1 else 502
            reason = parts[2] if len(parts) > 2 else ""

            sent = len(body)
            received = len(rest)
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
            if rest:
                self.wfile.write(rest)
                self.wfile.flush()

            log(lane, f"connect target={TARGET_HOST} upstream={label} status={status}")
            while True:
                data = provider.recv(65536)
                if not data:
                    break
                received += len(data)
                self.wfile.write(data)
                self.wfile.flush()
            self.close_connection = True
            log(lane, f"close target={TARGET_HOST} upstream={label} sent={sent} recv={received}")
        except Exception as exc:  # noqa: BLE001
            log(lane, f"error target={TARGET_HOST} upstream={upstream!r} {exc}")
            if not self.wfile.closed:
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
            if provider is not None:
                try:
                    provider.close()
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
