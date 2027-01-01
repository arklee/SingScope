package trafficcontrol

import (
	"github.com/gofrs/uuid/v5"
	C "github.com/sagernet/sing-box/constant"
)

// The upstream cleanup hook can clear its history while our window is hidden.
// Keep the last 200 non-DNS flows independent of the lifetime of that list.
type scopeHistory struct {
	records     [200]TrackerMetadata
	next, count int
}

func (h *scopeHistory) push(c TrackerMetadata) {
	h.records[h.next] = c
	h.next = (h.next + 1) % len(h.records)
	if h.count < len(h.records) {
		h.count++
	}
}

func (h *scopeHistory) since(after string) []TrackerMetadata {
	var result []TrackerMetadata
	for n := 1; n <= h.count; n++ {
		entry := &h.records[(h.next+len(h.records)-n)%len(h.records)]
		if entry.ID.String() == after {
			break
		}
		result = append(result, *entry)
	}
	return result
}

// Called with closedConnectionsAccess held. Bound the session map even for tools
// generating a different executable path for every invocation.
func (m *Manager) scopeAccount(c *TrackerMetadata) {
	if c.OutboundType == C.TypeDNS {
		return
	}
	m.scopeHistory.push(*c)
	path := ""
	if p := c.Metadata.ProcessInfo; p != nil {
		if len(p.ProcessPaths) != 0 {
			path = p.ProcessPaths[0]
		} else if len(p.PackageNames) != 0 {
			path = p.PackageNames[0]
		}
	}
	if m.scopeTotals == nil {
		m.scopeTotals = make(map[string][2]int64)
	}
	if _, ok := m.scopeTotals[path]; !ok && len(m.scopeTotals) >= 2048 {
		path = ""
	}
	v := m.scopeTotals[path]
	v[0] += c.Download.Load()
	v[1] += c.Upload.Load()
	m.scopeTotals[path] = v
}

// Capture both sides of a close atomically. Serialize after releasing the lock.
func (m *Manager) ScopeSnapshot(after string) ([]TrackerMetadata, []TrackerMetadata, map[string][2]int64) {
	m.closedConnectionsAccess.Lock()
	defer m.closedConnectionsAccess.Unlock()
	var active []TrackerMetadata
	m.connections.Range(func(_ uuid.UUID, t Tracker) bool {
		active = append(active, *t.Metadata())
		return true
	})
	recent := m.scopeHistory.since(after)
	totals := make(map[string][2]int64, len(m.scopeTotals))
	for path, pair := range m.scopeTotals {
		totals[path] = pair
	}
	return active, recent, totals
}
