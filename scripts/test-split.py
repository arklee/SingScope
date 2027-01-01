"""Check real sing-box rule selection with loopback-only DNS fixtures and mock exits."""
from contextlib import ExitStack
import ipaddress
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import time

root = Path(__file__).resolve().parents[1]
binary = Path(os.environ.get("SINGBOX_BIN", root / "dist/SingScope.app/Contents/Helpers/sing-box")).resolve()
rules = Path(sys.argv[1]).resolve()
config = json.loads((root / "examples/cn-split.json").read_text())
for item in config["route"]["rule_set"]:
    if item["type"] == "local":
        item["path"] = str(rules / Path(item["path"]).name)
# These intentionally different answers make DNS choices observable at the
# mock SOCKS exits. No public server, real VLESS node or DNS service is used.
config["dns"]["servers"] = [
    {"type": "hosts", "tag": "system", "predefined": {"printer.lan": "192.168.1.1"}},
    {"type": "hosts", "tag": "cn-dns", "predefined": {
        "www.baidu.com": "8.8.8.8", "www.bilibili.com": "8.8.4.4"}},
    {"type": "hosts", "tag": "proxy-dns", "predefined": {
        "www.google.com": "8.8.8.8", "github.com": "1.1.1.1", "cdn.example.org": "223.5.5.5"}},
]
config["dns"]["strategy"] = "ipv4_only"
host = "127.0.0.1"

def listener():
    sock = socket.socket()
    sock.bind((host, 0))
    sock.listen()
    return sock

def read_exact(sock, size):
    data = bytearray()
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise EOFError()
        data.extend(chunk)
    return bytes(data)

def read_request(sock):
    kind = read_exact(sock, 1)[0]
    size = read_exact(sock, 1)[0] if kind == 3 else {1: 4, 4: 16}[kind]
    return read_exact(sock, size + 2)

def address(name):
    try:
        ip = ipaddress.ip_address(name)
        return bytes([1 if ip.version == 4 else 4]) + ip.packed
    except ValueError:
        return bytes([3, len(name)]) + name.encode()

with ExitStack() as stack:
    exits = {tag: stack.enter_context(listener()) for tag in ("edge", "direct")}
    config["outbounds"] = [{"type":"socks", "tag":tag, "server":host, "server_port":s.getsockname()[1]}
                           for tag, s in exits.items()]
    with listener() as sock:
        inlet = sock.getsockname()
    config["inbounds"] = [{"type":"mixed", "listen":host, "listen_port":inlet[1]}]
    core = subprocess.Popen([binary, "run", "-c", "stdin"], stdin=subprocess.PIPE)
    try:
        core.stdin.write(json.dumps(config).encode())
        core.stdin.close()
        for target, expected in [
            ("www.baidu.com", "direct"), ("www.bilibili.com", "direct"), ("www.google.com", "edge"),
            ("github.com", "edge"), ("cdn.example.org", "direct"), ("printer.lan", "direct"),
            ("223.5.5.5", "direct"), ("2400:3200::1", "direct"), ("192.168.0.7", "direct"),
            ("8.8.8.8", "edge"), ("2606:4700:4700::1111", "edge"),
        ]:
            for attempt in range(100):
                if core.poll() is not None:
                    raise RuntimeError("test core exited")
                try:
                    client = socket.create_connection(inlet, timeout=2)
                    break
                except ConnectionRefusedError:
                    time.sleep(.03)
            else:
                raise TimeoutError("loopback server did not start")
            with client:
                client.sendall(bytes([5, 1, 0]))
                assert read_exact(client, 2) == bytes([5, 0])
                client.sendall(bytes([5,1,0]) + address(target) + bytes([0,80]) + b"GET / HTTP/1.0\r\n\r\n")
                ready, _, _ = select.select(list(exits.values()), [], [], 5)
                assert ready == [exits[expected]], (target, expected, ready)
                peer, _ = ready[0].accept()
                with peer:
                    peer.settimeout(3)
                    ver, count = read_exact(peer, 2)
                    assert ver == 5 and 0 in read_exact(peer, count)
                    peer.sendall(bytes([5, 0]))
                    assert read_exact(peer, 3) == bytes([5, 1, 0])
                    read_request(peer)
                    peer.sendall(bytes([5,0,0,1,127,0,0,1,0,80]))
                    assert read_exact(client, 3) == bytes([5,0,0])
                    read_request(client)
                    assert read_exact(peer, 18) == b"GET / HTTP/1.0\r\n\r\n"
                    peer.sendall(expected.encode())
                    assert read_exact(client, len(expected)) == expected.encode()
                print(target, "->", expected, flush=True)
    finally:
        core.terminate()
        core.wait(timeout=6)
