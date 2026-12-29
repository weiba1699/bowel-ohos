package bridge

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/oboo/moho/internal/mihomo"
	"github.com/oboo/moho/internal/monitor"
	"github.com/oboo/moho/internal/routes"
)

func TestClearLogsCall(t *testing.T) {
	bMu.Lock()
	was := b
	bMu.Unlock()
	defer func() {
		bMu.Lock()
		b = was
		bMu.Unlock()
	}()
	// No Start or setVPN: those start background work. These states only
	// need a monitor; clearLogs must not require a controller connection.
	for _, status := range []string{"off", "connecting", "on", "disconnecting", "error"} {
		t.Run(status, func(t *testing.T) {
			x := &bridge{mon: monitor.New(""), vpn: status}
			bMu.Lock()
			b = x
			bMu.Unlock()
			x.mon.Feed(mihomo.Log{Type: "info", Payload: "first"})
			x.mon.Feed(mihomo.Log{Type: "info", Payload: "second"})
			if out, err := Call("logs", "{}"); err != nil || out == "[]" {
				t.Fatalf("logs before clear = %q, %v", out, err)
			}
			for range 2 {
				out, err := Call("clearLogs", "{}")
				var cleared bool
				if err != nil || json.Unmarshal([]byte(out), &cleared) != nil || !cleared {
					t.Fatalf("clearLogs = %q, %v; want JSON true", out, err)
				}
				if out, err := Call("logs", "{}"); err != nil || out != "[]" {
					t.Fatalf("logs after clear = %q, %v; want []", out, err)
				}
			}
			x.mon.Feed(mihomo.Log{Type: "info", Payload: "third"})
			if got := x.mon.Logs(2); len(got) != 1 || got[0].Seq != 3 || got[0].Text != "third" {
				t.Fatalf("new logs after old cursor = %+v", got)
			}
			if x.vpn != status || x.client != nil {
				t.Fatalf("bridge state changed: vpn=%q client=%v", x.vpn, x.client)
			}
		})
	}
}

func TestDisconnectDuringControllerLookup(t *testing.T) {
	x := testBridge(t)
	x.mon = monitor.New("")
	dir, err := os.MkdirTemp("", "b") // Unix socket paths must be short.
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	x.dir = dir
	l, err := net.Listen("unix", filepath.Join(dir, socketName))
	if err != nil {
		t.Fatal(err)
	}
	pending := make(chan struct{})
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/version" {
			close(pending)
			<-r.Context().Done()
			return
		}
		http.NotFound(w, r)
	})}
	go srv.Serve(l)
	defer srv.Close()
	done := make(chan struct{})
	go func() {
		x.setVPN("on", "")
		close(done)
	}()
	select {
	case <-pending:
	case <-time.After(3 * time.Second):
		t.Fatal("controller lookup did not start")
	}
	x.setVPN("off", "")
	x.setVPN("connecting", "")
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("controller lookup did not stop")
	}
	x.mu.Lock()
	defer x.mu.Unlock()
	if x.client != nil || x.cancel != nil || x.idleTrim != nil || x.vpn != "connecting" {
		t.Fatal("late controller or memory trim survived reconnect")
	}
}

func TestDisconnectDiscardsLateRefresh(t *testing.T) {
	x := testBridge(t)
	pending, release := make(chan struct{}), make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		switch req.URL.Path {
		case "/proxies":
			_, _ = w.Write([]byte(`{"proxies":{}}`))
		case "/providers/proxies":
			close(pending)
			<-release
			_, _ = w.Write([]byte(`{"providers":{"p-a":{"proxies":[{"name":"old"}]}}}`))
		default:
			http.NotFound(w, req)
		}
	}))
	defer server.Close()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	x.client, x.cancel, x.vpn = mihomo.NewTCP(server.Listener.Addr().String(), ""), cancel, "on"
	x.version = "test"
	x.nodeHome, x.probedAt = map[string]string{"old": "p-a"}, map[string]time.Time{"old": time.Now()}
	x.impWaiting, x.routeBytes = importedWaiting{subs: []string{"old"}}, map[string]int64{"a": 17}
	finished := make(chan error, 1)
	go func() { finished <- x.refresh(context.Background()) }()
	select {
	case <-pending:
	case <-time.After(4 * time.Second):
		close(release)
		t.Fatal("refresh did not request providers")
	}
	x.setVPN("disconnecting", "")
	close(release)
	if err := <-finished; err != context.Canceled {
		t.Fatalf("late refresh = %v", err)
	}
	if ctx.Err() == nil || x.client != nil || x.proxies != nil || x.provNodes != nil || x.nodeHome != nil || x.probedAt != nil || x.impWaiting.subs != nil {
		t.Fatal("disconnected session retained data or was repopulated")
	}
	if x.routeBytes["a"] != 17 {
		t.Fatal("traffic history was discarded")
	}
}

// The core lists a provider's nodes, and their tests, only under the provider.
func TestRefreshKeepsNodeTests(t *testing.T) {
	dir, err := os.MkdirTemp("", "b")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, socketName)
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	const node = "东京 01"
	set, err := openSettings(dir)
	if err != nil {
		t.Fatal(err)
	}
	// The node's tests of the default route's main target, among its others.
	tests := map[string]any{
		set.Get().TargetsOf(routes.Default)[0].URL: map[string]any{"history": []any{map[string]any{"time": time.Now(), "delay": 88}}},
		"https://site.example":                     map[string]any{"history": []any{map[string]any{"time": time.Now(), "delay": 0}}},
	}
	answer := func(path string, v any) (string, http.HandlerFunc) {
		return path, func(w http.ResponseWriter, _ *http.Request) { _ = json.NewEncoder(w).Encode(v) }
	}
	mux := http.NewServeMux()
	mux.HandleFunc(answer("/proxies", map[string]any{"proxies": map[string]any{"默认": map[string]any{"name": "默认", "type": "Selector", "now": node}}}))
	mux.HandleFunc(answer("/providers/proxies", map[string]any{"providers": map[string]any{"p-a": map[string]any{
		"name":    "p-a",
		"proxies": []any{map[string]any{"name": node, "type": "Trojan", "extra": tests, "history": []any{map[string]any{"time": time.Now(), "delay": 88}, map[string]any{"time": time.Now(), "delay": 0}}}},
	}}}))
	srv := &http.Server{Handler: mux}
	go srv.Serve(l)
	t.Cleanup(func() { srv.Close() })

	x := &bridge{client: mihomo.NewUnix(sock), set: set, lastNode: map[string]string{}}
	if err := x.refresh(context.Background()); err != nil {
		t.Fatal(err)
	}
	n := nodeView(node, "a", x.proxies[node], readingOf(set.Get(), nil))
	if n.Delay != 88 || len(n.H) != 1 {
		t.Fatalf("node = %+v, want its test of 88 ms", n)
	}
	if n.Where.Country != "JP" {
		t.Fatalf("where = %+v, want JP from the name", n.Where)
	}
	if x.proxies["默认"].Now != node {
		t.Fatalf("the groups were lost: %+v", x.proxies)
	}
}
