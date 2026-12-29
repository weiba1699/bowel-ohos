package bridge

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/oboo/moho/internal/locate"
	"github.com/oboo/moho/internal/mihomo"
	"github.com/oboo/moho/internal/routes"
	"gopkg.in/yaml.v3"
)

func probeConfig() map[string]any {
	return map[string]any{
		"listeners":          []any{map[string]any{"name": "moho-probe", "type": "mixed"}},
		"skip-auth-prefixes": []string{"127.0.0.1/8"},
	}
}

func saveConfig(t *testing.T, dir string, cfg map[string]any) {
	t.Helper()
	out, err := yaml.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "config.yaml"), out, 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestExitSelectorTimeoutBoundsWholePass(t *testing.T) {
	x := testBridge(t)
	var dials atomic.Int32
	c := mihomo.NewController(t.Context(), func(ctx context.Context) (*mihomo.Client, error) {
		if !x.mu.TryLock() {
			t.Error("bridge mutex held during dial")
		} else {
			x.mu.Unlock()
		}
		dials.Add(1)
		<-ctx.Done()
		return nil, ctx.Err()
	})
	x.client, x.vpn = c, "on"
	x.proxies = map[string]mihomo.Proxy{}
	for _, r := range x.routes() {
		if r.Direct || r.Reject {
			continue
		}
		node := "sample-" + r.ID
		x.proxies[routes.Group(r)] = mihomo.Proxy{Now: node}
		x.proxies[node] = mihomo.Proxy{History: []mihomo.History{{Delay: 10}}}
	}
	start := time.Now()
	x.locateExits()
	if dials.Load() != 2 || len(x.probedAt) != 1 || !x.youProbed.IsZero() || x.locating.Load() || time.Since(start) > probeTimeout {
		t.Fatalf("stalled selector retried across routes: dials=%d probes=%v elapsed=%v", dials.Load(), x.probedAt, time.Since(start))
	}
	t.Logf("%d route entries, %d selector attempts in %v", len(x.proxies)/2, dials.Load(), time.Since(start))
	if x.client != c || x.vpn != "on" {
		t.Fatal("location failure changed tunnel state")
	}
}

func TestExitRetryIsThrottledAndSessionScoped(t *testing.T) {
	var calls atomic.Int32
	c := mihomo.NewController(t.Context(), func(context.Context) (*mihomo.Client, error) {
		calls.Add(1)
		return nil, errors.New("synthetic unavailable")
	})
	x := &bridge{client: c, loc: locate.New("")}
	p := mihomo.Proxy{History: []mihomo.History{{Delay: 10}}}
	const node = "sample"
	for range 2 {
		x.probeNode(t.Context(), c, node, p)
	}
	if calls.Load() != 1 {
		t.Fatalf("same refresh caused %d dials", calls.Load())
	}
	x.probedAt[node] = time.Now().Add(-15 * time.Second)
	x.probeNode(t.Context(), c, node, p)
	if calls.Load() != 2 {
		t.Fatal("subsequent refresh still suppressed after transient failure")
	}
	x.client, x.probedAt = nil, nil
	if _, err := x.probeNode(t.Context(), c, node, p); !errors.Is(err, context.Canceled) || x.probedAt != nil || calls.Load() != 2 {
		t.Fatalf("retired session repopulated throttle: %v, %v", err, x.probedAt)
	}
}

func TestExitViewUsesRecoveredMeasurement(t *testing.T) {
	x := testBridge(t)
	r, err := x.route(routes.Default)
	if err != nil {
		t.Fatal(err)
	}
	const node = "relay-01"
	x.proxies = map[string]mihomo.Proxy{routes.Group(r): {Now: node}}
	if exit := x.view().Exit; exit == nil || exit.Name != node || exit.Source == "实测" {
		t.Fatalf("exit before geolocation: %+v", exit)
	}
	path := filepath.Join(t.TempDir(), "locations.json")
	b, _ := json.Marshal(map[string]any{node: map[string]any{
		"source": locate.SourceProbe, "at": time.Now(), "ip": "192.0.2.10", "place": placeData{Country: "JP"},
	}})
	if err := os.WriteFile(path, b, 0o600); err != nil {
		t.Fatal(err)
	}
	x.loc = locate.New(path)
	if exit := x.view().Exit; exit == nil || exit.Name != node || exit.Source != "实测" || exit.IP != "192.0.2.10" || exit.Where.Country != "JP" {
		t.Fatalf("exit after geolocation: %+v", exit)
	}
}

func TestProbeListenerNeedsPassword(t *testing.T) {
	x := &bridge{dir: t.TempDir()}
	cfg := probeConfig()
	if err := x.lockProbe(cfg); err != nil {
		t.Fatal(err)
	}
	if _, open := cfg["skip-auth-prefixes"]; open {
		t.Fatal("127.0.0.1 would skip the password")
	}
	saveConfig(t, x.dir, cfg)
	login := x.probeLogin()
	first, _ := login.Password()
	if login.Username() != probeUser || len(first) != 32 {
		t.Fatalf("login = %v", login)
	}

	// A new tunnel gets a new password.
	next := probeConfig()
	if err := x.lockProbe(next); err != nil {
		t.Fatal(err)
	}
	saveConfig(t, x.dir, next)
	second, _ := x.probeLogin().Password()
	if second == first {
		t.Fatal("the password did not change for a new tunnel")
	}

	// A reload keeps the one the running core started with.
	x.client = mihomo.NewUnix(filepath.Join(x.dir, socketName))
	again := probeConfig()
	if err := x.lockProbe(again); err != nil {
		t.Fatal(err)
	}
	saveConfig(t, x.dir, again)
	if kept, _ := x.probeLogin().Password(); kept != second {
		t.Fatal("a reload changed the password of the running core")
	}
}
