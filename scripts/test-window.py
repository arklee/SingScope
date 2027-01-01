"""Verify the GUI model's controller requests on close and reopen without a system job."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os, subprocess, threading, time

requests = []
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        assert self.headers.get("Authorization") == "Bearer test"
        requests.append(self.path)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        if self.path == "/connections":
            self.wfile.write(b'{"uploadTotal":1,"downloadTotal":2,"connections":null}')
        elif self.path == "/traffic":
            try:
                for _ in range(50):
                    self.wfile.write(b'{"up":512,"down":1024}\n')
                    self.wfile.flush()
                    time.sleep(.1)
            except (BrokenPipeError, ConnectionResetError):
                pass

with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    subprocess.run(["swift", "test", "--filter", "windowSampling"], check=True, timeout=120,
                   cwd=Path(__file__).resolve().parents[1],
                   env=dict(os.environ, SINGSCOPE_WINDOW_PORT=str(server.server_port)))
    server.shutdown()
assert requests == ["/connections", "/traffic", "/connections"], requests
