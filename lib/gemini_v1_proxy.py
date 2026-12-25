#!/usr/bin/env python3
"""Minimal local HTTP/SSE proxy that rewrites Gemini /v1beta/ paths to /v1/.

Some Gemini-compatible gateways (e.g. New API instances like apimaster.ai) expose
native Gemini endpoints at /v1/models/<model>:streamGenerateContent instead of
/v1beta/models/<model>:streamGenerateContent, while `agy` hardcodes /v1beta/.

Usage:
    python3 gemini_v1_proxy.py <upstream_base_url> [--parent-pid PID]

Prints the listening base URL (e.g. http://127.0.0.1:54321) to stdout once ready.
"""

from __future__ import annotations

import argparse
import base64
import http.client
import http.server
import json
import os
import signal
import ssl
import sys
import threading
import time
import urllib.parse
import urllib.request

HOP_BY_HOP_REQUEST = {
    "host",
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "accept-encoding",
}

HOP_BY_HOP_RESPONSE = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "content-length",
}


def rewrite_path(raw_path: str, upstream_prefix: str) -> str:
    parsed = urllib.parse.urlsplit(raw_path)
    path = parsed.path or "/"
    prefix = upstream_prefix.rstrip("/")

    for ver in ("/v1beta", "/v1alpha"):
        if path == ver or path.startswith(ver + "/"):
            path = (prefix + path[len(ver):]) if prefix else path[len(ver):]
            break
    else:
        if prefix and not path.startswith(prefix + "/") and path != prefix:
            path = prefix + (path if path.startswith("/") else "/" + path)

    if not path.startswith("/"):
        path = "/" + path
    return urllib.parse.urlunsplit(("", "", path, parsed.query, ""))


def read_request_body(handler: http.server.BaseHTTPRequestHandler) -> bytes | None:
    te = handler.headers.get("Transfer-Encoding", "").lower()
    if "chunked" in te:
        chunks = []
        while True:
            line = handler.rfile.readline()
            if not line:
                break
            size_str = line.split(b";", 1)[0].strip()
            if not size_str:
                continue
            size = int(size_str, 16)
            if size == 0:
                # Consume trailing headers / CRLF
                while True:
                    trailer = handler.rfile.readline()
                    if not trailer or trailer in (b"\r\n", b"\n"):
                        break
                break
            chunks.append(handler.rfile.read(size))
            handler.rfile.read(2)  # trailing CRLF
        return b"".join(chunks)

    content_length = handler.headers.get("Content-Length")
    if content_length is not None:
        length = int(content_length)
        return handler.rfile.read(length) if length > 0 else b""
    return None


def open_upstream_connection(
    scheme: str,
    host: str,
    port: int,
    ssl_ctx: ssl.SSLContext | None,
) -> tuple[http.client.HTTPConnection, bool]:
    """Open an upstream connection, honoring HTTP(S)_PROXY and NO_PROXY."""
    if not urllib.request.proxy_bypass(host):
        proxies = urllib.request.getproxies()
        proxy_url = proxies.get(scheme) or proxies.get("https") or proxies.get("http")
        if proxy_url and proxy_url.startswith(("http://", "https://")):
            p = urllib.parse.urlsplit(proxy_url)
            if p.hostname:
                p_port = p.port or (443 if p.scheme == "https" else 80)
                tunnel_headers = {}
                if p.username is not None:
                    creds = f"{urllib.parse.unquote(p.username)}:{urllib.parse.unquote(p.password or '')}"
                    token = base64.b64encode(creds.encode("utf-8")).decode("ascii")
                    tunnel_headers["Proxy-Authorization"] = f"Basic {token}"
                if scheme == "https":
                    conn: http.client.HTTPConnection = http.client.HTTPSConnection(
                        p.hostname, p_port, timeout=300, context=ssl_ctx
                    )
                    conn.set_tunnel(host, port, headers=tunnel_headers or None)
                    return conn, False
                conn = http.client.HTTPConnection(p.hostname, p_port, timeout=300)
                return conn, True

    if scheme == "https":
        return http.client.HTTPSConnection(host, port, timeout=300, context=ssl_ctx), False
    return http.client.HTTPConnection(host, port, timeout=300), False


def make_handler(scheme: str, host: str, port: int, upstream_prefix: str):
    ssl_ctx = ssl.create_default_context() if scheme == "https" else None
    debug = os.environ.get("GEMINI_PROXY_DEBUG") == "1"

    class ProxyHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:  # noqa: A002
            if debug:
                sys.stderr.write("[gemini-v1-proxy] " + (format % args) + "\n")
                sys.stderr.flush()

        def _forward(self) -> None:
            target_path = rewrite_path(self.path, upstream_prefix)
            body = read_request_body(self)

            headers = {}
            for k, v in self.headers.items():
                if k.lower() in HOP_BY_HOP_REQUEST:
                    continue
                headers[k] = v
            if body is not None:
                headers["Content-Length"] = str(len(body))
            headers["Connection"] = "close"

            conn = None
            try:
                conn, use_absolute_url = open_upstream_connection(scheme, host, port, ssl_ctx)
                req_target = f"{scheme}://{host}:{port}{target_path}" if use_absolute_url else target_path
                if debug:
                    sys.stderr.write(f"[gemini-v1-proxy] {self.command} {self.path} -> {target_path}\n")
                    sys.stderr.flush()
                conn.request(self.command, req_target, body=body, headers=headers)
                resp = conn.getresponse()

                try:
                    self.send_response(resp.status, resp.reason)
                    for k, v in resp.getheaders():
                        if k.lower() in HOP_BY_HOP_RESPONSE:
                            continue
                        self.send_header(k, v)
                    self.send_header("Transfer-Encoding", "chunked")
                    self.send_header("Connection", "close")
                    self.end_headers()

                    while True:
                        chunk = resp.read1(8192)
                        if not chunk:
                            break
                        self.wfile.write(f"{len(chunk):x}\r\n".encode("ascii"))
                        self.wfile.write(chunk)
                        self.wfile.write(b"\r\n")
                        self.wfile.flush()

                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError):
                    pass
            except Exception as exc:
                if debug:
                    sys.stderr.write(f"[gemini-v1-proxy] error: {exc!r}\n")
                    sys.stderr.flush()
                try:
                    msg = json.dumps({"error": {"message": f"proxy error: {exc}"}}).encode("utf-8")
                    self.send_response(502, "Bad Gateway")
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(msg)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(msg)
                    self.wfile.flush()
                except Exception:
                    pass
            finally:
                if conn is not None:
                    try:
                        conn.close()
                    except Exception:
                        pass
                self.close_connection = True

        do_GET = _forward
        do_POST = _forward
        do_PUT = _forward
        do_PATCH = _forward
        do_DELETE = _forward
        do_OPTIONS = _forward

    return ProxyHandler


def start_parent_watchdog(server: http.server.ThreadingHTTPServer, parent_pid: int) -> None:
    def _watch() -> None:
        while True:
            time.sleep(2)
            try:
                os.kill(parent_pid, 0)
            except OSError:
                server.shutdown()
                return

    t = threading.Thread(target=_watch, daemon=True)
    t.start()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("upstream", help="Upstream base URL, e.g. https://apimaster.ai/v1")
    parser.add_argument("--parent-pid", type=int, default=0)
    args = parser.parse_args()

    parsed = urllib.parse.urlsplit(args.upstream.strip())
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        print(f"[ERROR] Invalid upstream URL: {args.upstream}", file=sys.stderr)
        return 1

    scheme = parsed.scheme
    host = parsed.hostname
    port = parsed.port or (443 if scheme == "https" else 80)
    prefix = parsed.path.rstrip("/") or "/v1"

    handler = make_handler(scheme, host, port, prefix)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    server.daemon_threads = True

    def _stop(_signum, _frame) -> None:
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    if args.parent_pid > 0:
        start_parent_watchdog(server, args.parent_pid)

    local_port = server.server_address[1]
    print(f"http://127.0.0.1:{local_port}", flush=True)
    server.serve_forever()
    server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
