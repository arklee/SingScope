"""Run an authenticated sing-box controller and a synthetic TCP stream, all on loopback."""
import http.client, json, os, secrets, socket, subprocess, tempfile, threading, time
from pathlib import Path

os.chdir(Path(__file__).resolve().parents[1])
host = "127.0.0.1"
core = Path(os.getenv("SINGBOX_BIN", ".build/sing-box")).resolve(strict=True)
secret = secrets.token_hex(24)

def listen():
    s = socket.socket()
    s.bind((host, 0))
    s.listen()
    return s

def read_exact(s, length):
    buf = b""
    while len(buf) < length:
        part = s.recv(length-len(buf))
        if not part:
            raise EOFError()
        buf += part
    return buf

def pump(src, dest):
    try:
        while True:
            src.sendall(b"x" * 8192)
            read_exact(dest, 8192)
            time.sleep(.03)
    except (EOFError, OSError):
        pass

with tempfile.TemporaryDirectory() as work, listen() as target:
    with listen() as a, listen() as b:
        api, port = a.getsockname()[1], b.getsockname()[1]
    config = {"inbounds":[{"type":"socks","listen":host,"listen_port":port}],
              "outbounds":[{"type":"direct","tag":"direct"}],
              "experimental":{"clash_api":{"external_controller":f"{host}:{api}","secret":secret}}}
    file = Path(work)/"config.json"
    file.write_text(json.dumps(config))
    proc = subprocess.Popen([core,"run","-c",file], cwd=work)
    try:
        for _ in range(100):
            if proc.poll() is not None:
                raise RuntimeError("core exited")
            try:
                client = socket.create_connection((host,port), timeout=3)
                break
            except ConnectionRefusedError:
                time.sleep(.05)
        else:
            raise TimeoutError()
        with client:
            client.sendall(bytes([5,1,0]))
            assert read_exact(client,2) == bytes([5,0])
            client.sendall(bytes([5,1,0,1])+socket.inet_aton(host)+target.getsockname()[1].to_bytes(2,"big"))
            assert read_exact(client,10)[:2] == bytes([5,0])
            target.settimeout(3)
            peer, _ = target.accept()
            with peer:
                threading.Thread(target=pump,args=(peer,client),daemon=True).start()
                subprocess.run(["swift","test","--filter","liveCore"],check=True,timeout=120,
                    env=dict(os.environ,SINGSCOPE_TEST_PORT=str(api),SINGSCOPE_TEST_SECRET=secret))
        # With no sampling during a burst, session totals should include even the
        # flows evicted from the native history. All traffic stays on loopback.
        def snapshot():
            conn = http.client.HTTPConnection(host, api, timeout=3)
            try:
                conn.request("GET", "/connections", headers={
                    "Authorization": f"Bearer {secret}", "X-SingScope-History": "initial"})
                response = conn.getresponse()
                assert response.status == 200
                return json.load(response)
            finally:
                conn.close()

        before = snapshot()
        for _ in range(210):
            with socket.create_connection((host, port), timeout=3) as fresh:
                fresh.sendall(bytes([5, 1, 0]))
                assert read_exact(fresh, 2) == bytes([5, 0])
                fresh.sendall(bytes([5,1,0,1])+socket.inet_aton(host)+target.getsockname()[1].to_bytes(2,"big"))
                assert read_exact(fresh,10)[:2] == bytes([5,0])
                peer, _ = target.accept()
                with peer:
                    peer.sendall(b"recovered")
                    assert read_exact(fresh, 9) == b"recovered"
        for _ in range(60):
            result = snapshot()
            if not result["connections"]:
                break
            time.sleep(.05)
        assert not result["connections"]
        def downloads(data):
            return sum(pair[0] for pair in data["appTotals"].values())
        assert downloads(result) - downloads(before) == 210 * 9
        assert len(result["closed"]) == 200, len(result["closed"])
        assert len({item["flow"]["id"] for item in result["closed"]}) == 200
        print("Recovered SOCKS transfer, same core PID", proc.pid)
        print("210 short flows accounted for, 200 distinct records retained")
    finally:
        proc.terminate()
        proc.wait(timeout=5)
