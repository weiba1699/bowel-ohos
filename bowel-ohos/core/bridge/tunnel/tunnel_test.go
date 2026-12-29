package tunnel

import (
	"context"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/oboo/bowel-health"

	"github.com/metacubex/chi"
	"github.com/metacubex/http"
	"github.com/metacubex/http/httptest"
	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/component/profile"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/listener"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/rules/common"
	mt "github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type stopInbound struct {
	C.InboundListener
	close func() error
}

func (s *stopInbound) Listen(C.Tunnel) error { return nil }
func (s *stopInbound) Close() error          { return s.close() }

type stopProvider struct {
	P.ProxyProvider
	closed int
}

func (p *stopProvider) Close() error { p.closed++; return nil }

type stopRuleProvider struct {
	P.RuleProvider
	closed int
}

func (p *stopRuleProvider) Close() error { p.closed++; return nil }

type stopMapper struct {
	resolver.Enhancer
	stored int
}

func (m *stopMapper) StoreFakePoolState() { m.stored++ }

type stopTracker struct {
	statistic.Tracker
	closed bool
}

func (*stopTracker) ID() string { return "stop-test-active" }
func (s *stopTracker) Close() error {
	s.closed = true
	return nil
}

type stopResolver struct {
	resolver.Resolver
	cleared, reset int
}

func (r *stopResolver) ClearCache()      { r.cleared++ }
func (r *stopResolver) ResetConnection() { r.reset++ }

func saveStopState(t *testing.T) {
	t.Helper()
	previousTun, previousDNS, previousMapper := listener.LastTunConf, resolver.DefaultResolver, resolver.DefaultHostMapper
	proxies, providers := mt.Proxies(), mt.Providers()
	rules, ruleProviders := mt.Rules(), mt.RuleProviders()
	gen, store := generation.Load(), profile.StoreSelected.Load()
	t.Cleanup(func() {
		mu.Lock()
		defer mu.Unlock()
		if idleTrim != nil {
			idleTrim.Stop()
			idleTrim = nil
		}
		running = false
		mt.OnSuspend()
		generation.Store(gen)
		profile.StoreSelected.Store(store)
		listener.LastTunConf, resolver.DefaultResolver, resolver.DefaultHostMapper = previousTun, previousDNS, previousMapper
		mt.UpdateProxies(proxies, providers)
		mt.UpdateRules(rules, nil, ruleProviders)
	})
}

func TestCoreAPIReachableUsesUnixSocket(t *testing.T) {
	dir := t.TempDir()
	listener, err := net.Listen("unix", filepath.Join(dir, SocketName))
	if err != nil {
		t.Fatal(err)
	}
	server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/version" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(`{"version":"test"}`))
	})}
	go func() { _ = server.Serve(listener) }()
	defer server.Close()
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	if !coreAPIReachable(ctx, dir) {
		t.Fatal("local unix controller was not treated as reachable")
	}
}

func TestPlaneFinalAfterTunnelStop(t *testing.T) {
	saveStopState(t)
	running = true
	plane.Store(health.Start(t.TempDir(), &mu, nil))
	defer Stop()
	deadline := time.Now().Add(time.Second)
	for {
		var report health.Report
		if err := json.Unmarshal([]byte(PlaneCall("planeHealth", "{}")), &report); err == nil && len(report.Events) > 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("no initial result")
		}
		time.Sleep(time.Millisecond)
	}
	Stop()
	Stop()
	mu.Lock()
	defer mu.Unlock()
	var final health.Report
	if err := json.Unmarshal([]byte(PlaneCall("planeFinal", "{}")), &final); err != nil || len(final.Events) != 1 || final.State != "" || final.TS != 0 || PlaneCall("planeFinal", "{}") != "{}" || PlaneCall("planeHealth", "{}") != "{}" {
		t.Fatal("expected one final event without a live report", final, err)
	}
}

// No VPN descriptor or real profile: exercise the same global registries
// as the embedded core, with only an ephemeral loopback listener.
func TestStopReleasesSessionOnce(t *testing.T) {
	saveStopState(t)
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	active := &stopTracker{}
	statistic.DefaultManager.Join(active)
	defer statistic.DefaultManager.Leave(active)
	p, rp, r, mapper := &stopProvider{}, &stopRuleProvider{}, &stopResolver{}, &stopMapper{}
	node := adapter.NewProxy(outbound.NewDirect())
	proxies := map[string]C.Proxy{"fixture": node, "GLOBAL": node, "DIRECT": node}
	providers := map[string]P.ProxyProvider{"fixture": p}
	rules := []C.Rule{common.NewMatch("fixture")}
	ruleProviders := map[string]P.RuleProvider{"fixture": rp}
	mt.UpdateProxies(proxies, providers)
	mt.UpdateRules(rules, map[string][]C.Rule{"sub": rules}, ruleProviders)
	resolver.DefaultResolver, resolver.DefaultHostMapper = r, mapper
	profile.StoreSelected.Store(true)
	listener.LastTunConf = LC.Tun{Enable: true, FileDescriptor: 12345}
	fdPath := filepath.Join(t.TempDir(), tunFDFile)
	if err := os.WriteFile(fdPath, []byte("12345"), 0o600); err != nil {
		t.Fatal(err)
	}
	tunFDPath = fdPath
	listener.PatchInboundListeners(map[string]C.InboundListener{"fixture": &stopInbound{close: l.Close}}, mt.Tunnel, true)
	mt.OnRunning()
	running = true
	Stop()
	if _, err := os.Stat(fdPath); !os.IsNotExist(err) || tunFDPath != "" {
		t.Fatalf("stopped session kept tun.fd: %v", err)
	}
	if err := os.WriteFile(fdPath, []byte("27"), 0o600); err != nil {
		t.Fatal(err)
	}
	Stop()
	if raw, err := os.ReadFile(fdPath); err != nil || string(raw) != "27" {
		t.Fatal("duplicate Stop removed replacement metadata")
	}
	if running || mt.Status() != mt.Suspend || listener.GetTunConf().Enable || listener.GetTunConf().FileDescriptor != 0 {
		t.Fatal("stopped tunnel kept the previous TUN configuration")
	}
	if active.closed || statistic.DefaultManager.Get(active.ID()) != active {
		t.Fatal("stopping listeners closed an established connection")
	}
	if p.closed != 1 || rp.closed != 1 || r.cleared != 1 || r.reset != 1 {
		t.Fatalf("provider stops=%d/%d, DNS clears=%d resets=%d", p.closed, rp.closed, r.cleared, r.reset)
	}
	if mapper.stored != 1 || resolver.DefaultHostMapper != mapper || !profile.StoreSelected.Load() {
		t.Fatal("stopping changed fake-IP or selection persistence")
	}
	if len(mt.Providers()) != 0 || len(mt.RuleProviders()) != 0 || mt.Rules() != nil || len(mt.Proxies()) != 2 {
		t.Fatal("stopped tunnel retained session tables")
	}
	for _, name := range []string{"DIRECT", "GLOBAL"} {
		if p := mt.Proxies()[name]; p == nil || p.Type() != C.Reject {
			t.Fatalf("late %s lookup must reject safely", name)
		}
	}
	if proxies["fixture"] != node || providers["fixture"] != p || rules[0] == nil || ruleProviders["fixture"] != rp {
		t.Fatal("stop mutated an in-flight reader's snapshot")
	}
	reused, err := net.Listen("tcp", l.Addr().String())
	if err != nil {
		t.Fatalf("immediate rebind after stop: %v", err)
	}
	defer reused.Close()
}

func TestStopGuardsConfigReload(t *testing.T) {
	saveStopState(t)
	dir := t.TempDir()
	defer C.SetHomeDir(C.Path.HomeDir())
	C.SetHomeDir(dir)
	path := filepath.Join(dir, "config.yaml")
	if err := os.WriteFile(path, []byte("tun: {enable: false, file-descriptor: 27, mtu: 1400}\nprofile: {store-selected: false}\nrules: [\"MATCH,REJECT\"]\n"), 0600); err != nil {
		t.Fatal(err)
	}
	body, err := json.Marshal(map[string]string{"path": path})
	if err != nil {
		t.Fatal(err)
	}

	// Mirror the pinned controller's authenticated group and mounted config router.
	controller := func() chi.Router {
		r := chi.NewRouter()
		r.Group(func(g chi.Router) {
			g.Use(func(next http.Handler) http.Handler {
				return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if r.Header.Get("Authorization") == "" {
						w.WriteHeader(401)
						return
					}
					next.ServeHTTP(w, r)
				})
			})
			g.Route("/configs", func(c chi.Router) {
				c.Put("/", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(202) })
			})
			registerReload(g)
		})
		return r
	}
	put := func(r chi.Router, url, data string, want int) {
		t.Helper()
		req := httptest.NewRequest(http.MethodPut, url, strings.NewReader(data))
		if want != 401 {
			req.Header.Set("Authorization", "test")
		}
		w := httptest.NewRecorder()
		r.ServeHTTP(w, req)
		if w.Code != want {
			t.Fatalf("PUT %s returned %d, want %d: %s", url, w.Code, want, w.Body.String())
		}
	}
	const url = "/configs?force=true"
	put(controller(), url, "{}", 202) // original endpoint outside the extension
	generation.Add(1)
	running = true
	r := controller()
	put(r, url, string(body), 401)
	put(r, "/configs/", `{"path":"relative"}`, 400)

	// ApplyConfig drops this extra listener synchronously, inside the reload.
	applied := false
	inbound := &stopInbound{close: func() error {
		applied = true
		if mu.TryLock() {
			mu.Unlock()
			t.Error("Stop could enter during ApplyConfig")
		}
		return nil
	}}
	listener.PatchInboundListeners(map[string]C.InboundListener{"old": inbound}, mt.Tunnel, true)
	// A delayed, TUN-disabled config must not retire the current external fd.
	listener.LastTunConf = LC.Tun{Enable: true, FileDescriptor: 31, MTU: 1500}
	put(r, url, string(body), 204)
	if got := listener.LastTunConf; !got.Enable || got.FileDescriptor != 31 || got.MTU != 1500 {
		t.Fatalf("reload replaced active TUN: %+v", got)
	}
	if !applied || len(mt.Rules()) != 1 || mt.Rules()[0].Adapter() != "REJECT" {
		t.Fatal("controller did not apply the new config")
	}
	Stop()
	put(r, url, string(body), 503)
	generation.Add(1)
	running = true
	put(r, "/configs/", string(body), 503) // the old router cannot write to a replacement
	if mt.Status() != mt.Suspend || len(mt.Rules()) != 0 || len(mt.Providers()) != 0 {
		t.Fatal("a late reload revived the stopped session")
	}
}
