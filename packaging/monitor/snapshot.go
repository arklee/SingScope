package clashapi

import (
	"github.com/go-chi/render"
	"github.com/gofrs/uuid/v5"
	"github.com/sagernet/sing-box/common/trafficcontrol"
	C "github.com/sagernet/sing-box/constant"
)

var scopeSession = uuid.Must(uuid.NewV4()).String()

// Only the native client opts in, on the same authenticated controller.
func scopeSnapshot(manager *trafficcontrol.Manager, after string) render.M {
	active, recent, totals := manager.ScopeSnapshot(after)
	var current []connectionObject
	var closed []render.M
	for _, c := range active {
		if c.OutboundType != C.TypeDNS {
			current = append(current, connectionObject(c))
		}
	}
	for _, c := range recent {
		closed = append(closed, render.M{"flow": connectionObject(c), "time": c.ClosedAt.UnixMilli()})
	}
	up, down := manager.Total()
	return render.M{
		"connections": current, "uploadTotal": up, "downloadTotal": down,
		"session": scopeSession, "closed": closed, "appTotals": totals,
	}
}
