"""Exercise the test-only mixed inbound with synthetic VLESS Vision credentials on loopback only."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json, os, socket, subprocess, tempfile, threading, uuid
from pathlib import Path

root = Path(__file__).resolve().parents[1]
binary = Path(os.environ.get("SINGBOX_BIN", root / "dist/SingScope.app/Contents/Helpers/sing-box")).resolve(strict=True)
host = "127.0.0.1"


class Endpoint(BaseHTTPRequestHandler):
    def do_GET(self):
        assert self.path == "/test"
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"vision-ok")


with tempfile.TemporaryDirectory() as temp, ThreadingHTTPServer((host, 0), Endpoint) as target:
    threading.Thread(target=target.serve_forever, daemon=True).start()
    subprocess.run(["/usr/bin/openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048",
                    "-keyout", "key.pem", "-out", "cert.pem", "-days", "1", "-subj", "/CN=test.invalid"],
                   cwd=temp, check=True, stderr=subprocess.DEVNULL)
    with socket.socket() as a, socket.socket() as b:
        a.bind((host, 0))
        b.bind((host, 0))
        server, client = a.getsockname()[1], b.getsockname()[1]
    uid = str(uuid.uuid4())
    config = {"log": {"level": "warn"}, "inbounds": [{"type": "vless", "listen": host, "listen_port": server,
                            "users": [{"uuid": uid, "flow": "xtls-rprx-vision"}],
                            "tls": {"enabled": True, "certificate_path": "cert.pem", "key_path": "key.pem"}}],
              "outbounds": [{"type": "direct", "tag": "direct"}]}
    Path(temp, "server.json").write_text(json.dumps(config))
    proc = subprocess.Popen([binary, "run", "-c", "server.json"], cwd=temp)
    try:
        subprocess.run(["swift", "test", "--filter", "visionLoopback"], cwd=root, check=True, timeout=90,
                       env=dict(os.environ, SINGBOX_BIN=str(binary), SINGSCOPE_VISION_ID=uid,
                                SINGSCOPE_VISION_PORTS=f"{server},{client},{target.server_port}"))
        assert proc.poll() is None
    finally:
        proc.terminate()
        proc.wait(timeout=5)
        target.shutdown()
