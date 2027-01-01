"""Build the bundled core without changing files in the upstream checkout."""
import json
from pathlib import Path

root = Path(__file__).resolve().parents[1]
out = root / ".build" / "monitor-overlay"
out.mkdir(parents=True, exist_ok=True)
files = {}


def extend(original, additions, changes):
    upstream = Path(original).resolve()
    content = upstream.read_text()
    for marker, insert in changes:
        if content.count(marker) != 1:
            raise SystemExit(f"Unsupported sing-box source: review {original} around {marker!r}")
        content = content.replace(marker, marker + insert)
    updated = out / upstream.name
    updated.write_text(content)
    files[str(upstream)] = str(updated)
    files[str(upstream.parent / "singscope_monitor.go")] = str(root / "packaging" / "monitor" / additions)


extend("common/trafficcontrol/manager.go", "manager.go", [
    ("type Manager struct {", "\n\tscopeTotals map[string][2]int64\n\tscopeHistory scopeHistory"),
    ("m.closedConnections.PushBack(metadataCopy)", "\n\tm.scopeAccount(&metadataCopy)"),
])
extend("experimental/clashapi/connections.go", "snapshot.go", [
    ('if r.Header.Get("Upgrade") != "websocket" {', '''
            if after := r.Header.Get("X-SingScope-History"); after != "" {
                render.JSON(w, r, scopeSnapshot(trafficManager, after))
                return
            }'''),
])
(out / "overlay.json").write_text(json.dumps({"Replace": files}))
