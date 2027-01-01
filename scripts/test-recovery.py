"""Local Clash API fixture. Health URLs are checked as strings and never fetched."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import subprocess
import threading
from pathlib import Path
from urllib.parse import unquote, urlsplit, parse_qs


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        assert self.headers["Authorization"] == "Bearer fixture"
        parts = urlsplit(self.path)
        args = parse_qs(parts.query)
        tag = unquote(parts.path)
        if tag == "/dns/query":
            host = args["name"][0]
            assert host in ("offline.example", "dns.example")
            if host == "offline.example" and args["type"] == ["AAAA"]:
                body = b'{"Status":0,"Answer":[{"type":28}]}'
            else:
                body = b'{"Status":0}'
        else:
            host = urlsplit(args["url"][0]).hostname
            assert tag in ["/proxies/出口 1/delay", "/proxies/_singscope_direct_probe/delay"]
            assert host in ("online.example", "proxy.example", "offline.example", "dns.example")
            if host != "online.example" and not (host == "proxy.example" and "_singscope" in tag):
                self.send_error(503)
                return
            body = b'{"delay":10}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        subprocess.run(["swift", "test", "--filter", "controllerHealthScenarios"],
                       cwd=Path(__file__).resolve().parents[1], check=True, timeout=90,
                       env=dict(os.environ, SINGSCOPE_MOCK_PORT=str(server.server_port)))
    finally:
        server.shutdown()
