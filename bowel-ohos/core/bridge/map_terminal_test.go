package bridge

import (
	"context"
	"testing"

	"github.com/oboo/moho/internal/core"
	"github.com/oboo/moho/internal/mihomo"
)

func TestImportedRouteTerminalExit(t *testing.T) {
	x, id, _ := importedBridge(t)
	if err := x.setImportedRouting(context.Background(), id); err != nil {
		t.Fatal(err)
	}
	for _, action := range []string{"REJECT", "REJECT-DROP", "DIRECT"} {
		x.mu.Lock()
		x.proxies = map[string]mihomo.Proxy{
			"Streaming": {Name: "Streaming", Now: "Japan"},
			"Japan":     {Name: "Japan", Now: action},
		}
		x.mu.Unlock()
		v := x.view()
		found := 0
		for _, route := range v.Routes {
			if route.Name != "Streaming" && route.Name != "Japan" {
				continue
			}
			found++
			if route.Terminal != action || route.Node != "" || route.Reject || route.Direct {
				t.Errorf("%s: %+v, want a terminal action without removing the group", action, route)
			}
		}
		if found != 2 || v.Exit != nil {
			t.Fatalf("%s: groups=%d exit=%+v", action, found, v.Exit)
		}
	}
	x.mu.Lock()
	x.proxies["Japan"] = mihomo.Proxy{Name: "Japan", Now: "JP-02"}
	x.provNodes = map[string][]string{id: {"JP-02" + core.NodeSep + id}}
	x.mu.Unlock()
	for _, route := range x.view().Routes {
		if route.Name == "Streaming" && (route.Terminal != "" || route.Node == "") {
			t.Fatalf("a real node must remain a geographical exit even without a measured location: %+v", route)
		}
	}
}
