package bridge

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/oboo/moho/internal/mihomo"
	"github.com/oboo/moho/internal/routes"
	"github.com/oboo/moho/internal/speed"
)

// importedSpeedCore answers as mihomo does for an imported config whose own
// nodes are top-level proxies, with a nested group Streaming → Japan.
type importedSpeedCore struct {
	mu    sync.Mutex
	nodes map[string]*mihomo.Proxy
	tests []speed.Target
	sweep []string
}

func (f *importedSpeedCore) asked() []speed.Target {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := slices.Clone(f.tests)
	slices.SortFunc(out, func(a, b speed.Target) int { return strings.Compare(a.Node+a.URL, b.Node+b.URL) })
	return out
}

func (f *importedSpeedCore) swept() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.sweep)
}

func (f *importedSpeedCore) answerDelay(name, url string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.tests = append(f.tests, speed.Target{Node: name, URL: url})
	p := f.nodes[name]
	if p == nil {
		return 0
	}
	now := time.Now()
	h := mihomo.History{Time: now, Delay: 50}
	p.History = append(p.History, h)
	if p.Extra == nil {
		p.Extra = map[string]mihomo.URLTests{}
	}
	p.Extra[url] = mihomo.URLTests{History: append(p.Extra[url].History, h)}
	return 50
}

type eventSink struct {
	mu     sync.Mutex
	events []string
}

func (s *eventSink) Emit(name, _ string) {
	s.mu.Lock()
	s.events = append(s.events, name)
	s.mu.Unlock()
}

func (s *eventSink) seen(name string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Contains(s.events, name)
}

func waitImportedSpeed(t *testing.T, what string, cond func() bool) {
	t.Helper()
	for end := time.Now().Add(3 * time.Second); time.Now().Before(end); {
		if cond() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

// importedSpeedBridge is importedBridge using fullSub's routing with a fake
// core behind it, its top-level nodes JP-01 and JP-02 ready to be tested.
func importedSpeedBridge(t *testing.T) (*bridge, string, *importedSpeedCore, *eventSink) {
	t.Helper()
	x, id, _ := importedBridge(t)
	if err := x.setImportedRouting(context.Background(), id); err != nil {
		t.Fatal(err)
	}
	f := &importedSpeedCore{nodes: map[string]*mihomo.Proxy{
		"JP-01": {Name: "JP-01", Type: "Shadowsocks"},
		"JP-02": {Name: "JP-02", Type: "Shadowsocks"},
	}}
	answer := func(w http.ResponseWriter, v any) { _ = json.NewEncoder(w).Encode(v) }
	mux := http.NewServeMux()
	mux.HandleFunc("GET /proxies", func(w http.ResponseWriter, _ *http.Request) {
		f.mu.Lock()
		px := map[string]mihomo.Proxy{
			"Japan":     {Name: "Japan", Type: "URLTest", Now: "JP-02", All: []string{"JP-02", "JP-01"}},
			"Streaming": {Name: "Streaming", Type: "Selector", Now: "Japan", All: []string{"Japan", "JP-01", "DIRECT"}},
		}
		for name, p := range f.nodes {
			px[name] = *p
		}
		f.mu.Unlock()
		answer(w, map[string]any{"proxies": px})
	})
	mux.HandleFunc("GET /providers/proxies", func(w http.ResponseWriter, _ *http.Request) {
		answer(w, map[string]any{"providers": map[string]any{}})
	})
	mux.HandleFunc("GET /proxies/{name}/delay", func(w http.ResponseWriter, r *http.Request) {
		ms := f.answerDelay(r.PathValue("name"), r.URL.Query().Get("url"))
		answer(w, map[string]int{"delay": ms})
	})
	mux.HandleFunc("GET /providers/proxies/{provider}/healthcheck", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		f.sweep = append(f.sweep, r.PathValue("provider"))
		f.mu.Unlock()
		w.WriteHeader(http.StatusNoContent)
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	sink := &eventSink{}
	x.sink = sink
	x.version = "test"
	x.client = mihomo.NewTCP(strings.TrimPrefix(srv.URL, "http://"), "")
	x.vpn = "on"
	if err := x.refresh(context.Background()); err != nil {
		t.Fatal(err)
	}
	return x, id, f, sink
}

func importedGroupIn(t *testing.T, x *bridge, name string) importedGroup {
	t.Helper()
	rd := x.routing()
	if rd.Imported == nil {
		t.Fatal("no imported routing in routing()")
	}
	for _, g := range rd.Imported.Groups {
		if g.Name == name {
			return g
		}
	}
	t.Fatalf("no imported group %q", name)
	return importedGroup{}
}

func TestImportedTestGroupTestsLeafNodes(t *testing.T) {
	x, _, f, sink := importedSpeedBridge(t)
	if err := x.testGroup(context.Background(), "Streaming"); err != nil {
		t.Fatal(err)
	}
	url := x.set.Get().TargetsOf(routes.Default)[0].URL
	want := []speed.Target{{Node: "JP-01", URL: url}, {Node: "JP-02", URL: url}}
	waitImportedSpeed(t, "Streaming's leaf tests", func() bool { return len(f.asked()) >= len(want) })
	if got := f.asked(); !slices.Equal(got, want) {
		t.Errorf("tested %+v, want the nested groups' leaves %+v", got, want)
	}
	waitImportedSpeed(t, "the routing event after the tests", func() bool {
		if !sink.seen("routing") {
			return false
		}
		for _, g := range []string{"Japan", "Streaming"} {
			ig := importedGroupIn(t, x, g)
			for _, m := range ig.Members {
				if m.Name != "DIRECT" && !m.Tested {
					return false
				}
			}
		}
		return true
	})
	japan := importedGroupIn(t, x, "Japan")
	for _, m := range japan.Members {
		if !m.Tested || m.Delay != 50 {
			t.Errorf("Japan member %s = %+v, want tested with 50ms", m.Name, m)
		}
	}
	streaming := importedGroupIn(t, x, "Streaming")
	for _, m := range streaming.Members {
		if m.Name == "DIRECT" {
			continue
		}
		if !m.Tested || m.Delay != 50 {
			t.Errorf("Streaming member %s = %+v, want tested with 50ms", m.Name, m)
		}
	}
}

func TestImportedTestRouteTestsLeafNodes(t *testing.T) {
	x, _, f, sink := importedSpeedBridge(t)
	var routeID string
	for _, r := range x.routes() {
		if r.Name == "Streaming" {
			routeID = r.ID
		}
	}
	if routeID == "" {
		t.Fatal("no Streaming route")
	}
	if err := x.testRoute(context.Background(), routeID); err != nil {
		t.Fatal(err)
	}
	url := x.set.Get().TargetsOf(routeID)[0].URL
	want := []speed.Target{{Node: "JP-01", URL: url}, {Node: "JP-02", URL: url}}
	waitImportedSpeed(t, "the route's leaf tests", func() bool { return len(f.asked()) >= len(want) })
	if got := f.asked(); !slices.Equal(got, want) {
		t.Errorf("tested %+v, want the route group's leaves %+v", got, want)
	}
	waitImportedSpeed(t, "the routing event after the route's tests", func() bool { return sink.seen("routing") })
}

func TestImportedTestProviderTestsTopLevelNodes(t *testing.T) {
	x, id, f, sink := importedSpeedBridge(t)
	if err := x.testProvider(context.Background(), id); err != nil {
		t.Fatal(err)
	}
	url := x.set.Get().TargetsOf(routes.Default)[0].URL
	want := []speed.Target{{Node: "JP-01", URL: url}, {Node: "JP-02", URL: url}}
	waitImportedSpeed(t, "the config's top-level node tests", func() bool { return len(f.asked()) >= len(want) })
	if got := f.asked(); !slices.Equal(got, want) {
		t.Errorf("tested %+v, want the config's own nodes %+v", got, want)
	}
	waitImportedSpeed(t, "the provider check and routing event", func() bool {
		return slices.Contains(f.swept(), "p-"+id) && sink.seen("routing")
	})
}

func TestImportedTargetsSkipsBuiltinsAndCycles(t *testing.T) {
	px := map[string]mihomo.Proxy{
		"A":     {Name: "A", All: []string{"B", "JP-01", "DIRECT", "剩余流量：100G"}},
		"B":     {Name: "B", All: []string{"A", "JP-02"}},
		"JP-01": {Name: "JP-01"},
		"JP-02": {Name: "JP-02"},
	}
	got := importedTargets(px, "A", "https://test")
	want := []speed.Target{{Node: "JP-02", URL: "https://test"}, {Node: "JP-01", URL: "https://test"}}
	if !slices.Equal(got, want) {
		t.Errorf("targets = %+v, want %+v", got, want)
	}
}
