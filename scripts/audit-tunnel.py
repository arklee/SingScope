"""Verify an expanded local pkg. Never run installer or load any launchd job."""
from pathlib import Path
import os, plistlib, subprocess, tempfile

root = Path(__file__).resolve().parents[1]
dist = root / "dist"
app = dist / "SingScope.app"
label = "local.arkli.SingScope.tunnel"
base = "/Library/PrivilegedHelperTools/" + label

def run(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT)

assert os.getuid() >= 501
with tempfile.TemporaryDirectory() as directory:
    for package, scripts in [("SingScope-Tunnel", "install"), ("Remove-SingScope-Tunnel", "remove")]:
        package_root = Path(directory) / scripts
        run("pkgutil", "--expand-full", dist / (package + ".pkg"), package_root)
        for script in (root / "packaging" / scripts).iterdir():
            run("/bin/sh", "-n", script)
            assert (package_root / "Scripts" / script.name).read_bytes() == script.read_bytes()
    install = Path(directory) / "install"
    assert 'install-location="' + base + '"' in (install / "PackageInfo").read_text()
    payload = install / "Payload"
    plist = plistlib.loads((payload / (label + ".plist")).read_bytes())
    path, uid, digest = plist["ProgramArguments"]
    assert (path, uid) == (base + "/TunnelDaemon", str(os.getuid()))
    assert plist["MachServices"] == {label: True}
    assert not plist.get("RunAtLoad") and not plist.get("KeepAlive")
    assert (payload / "sing-box").read_bytes() == (app / "Contents/Helpers/sing-box").read_bytes()
    for executable in ("TunnelDaemon", "sing-box"):
        run("codesign", "--verify", "--strict", payload / executable)
    match = 'certificate leaf =' if digest.startswith("leaf-") else 'cdhash'
    requirement = f'identifier "local.arkli.SingScope" and {match} H"{digest[-40:]}"'
    run("codesign", "--verify", "--deep", "--strict", "-R=" + requirement, app)
    assert subprocess.run([payload / "TunnelDaemon", uid, digest], timeout=3).returncode == 77
    print("OK: installer scripts, job, matching client, binaries, non-root refusal")
