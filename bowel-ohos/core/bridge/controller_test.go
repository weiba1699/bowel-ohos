package bridge

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/oboo/moho/internal/mihomo"
	"github.com/oboo/moho/mobile/bridge/internal/localapi"
)

func TestLocalControllerRefresh(t *testing.T) {
	x := testBridge(t)
	cfg := config(t, x)
	first, err := localapi.Secret(x.dir)
	if err != nil || cfg["secret"] != first || cfg["external-controller"] != localapi.Address || config(t, x)["secret"] != first {
		t.Fatal("config and installation key differ")
	}
	other, err := os.MkdirTemp(t.TempDir(), "other")
	if err != nil {
		t.Fatal(err)
	}
	if err = localapi.Configure(other, cfg); err != nil || cfg["secret"] == first {
		t.Fatal("installations share a key")
	}
	var handshake, write atomic.Int64
	var current atomic.Value
	current.Store(first)
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/version" {
			handshake.Add(1)
		} else {
			write.Add(1)
		}
		if r.Header.Get("Authorization") != "Bearer "+current.Load().(string) {
			w.WriteHeader(401)
			return
		}
		if r.URL.Path == "/version" {
			fmt.Fprint(w, `{"version":"test"}`)
			return
		}
		w.WriteHeader(204)
	}))
	defer s.Close()
	c := mihomo.NewController(t.Context(), func(ctx context.Context) (*mihomo.Client, error) {
		return dialController(ctx, x.dir, s.Listener.Addr().String())
	})
	if err = c.Ready(t.Context()); err != nil {
		t.Fatal(err)
	}
	current.Store(cfg["secret"])
	if err = writeFileAtomic(filepath.Join(x.dir, "controller.key"), []byte(cfg["secret"].(string)), 0600); err != nil {
		t.Fatal(err)
	}
	if err = c.Select(t.Context(), "main", "leaf"); err != nil || handshake.Load() != 2 || write.Load() != 2 {
		t.Fatalf("handshakes=%d writes=%d err=%v", handshake.Load(), write.Load(), err)
	}
	b, err := os.ReadFile(filepath.Join(x.dir, "control.txt"))
	if err != nil || strings.TrimSpace(string(b)) != "tcp" {
		t.Fatal("expected transport only in control.txt")
	}
}

func TestLocalHealthTargetIsIndependent(t *testing.T) {
	x := testBridge(t)
	bMu.Lock()
	was := b
	b = x
	bMu.Unlock()
	defer func() { bMu.Lock(); b = was; bMu.Unlock() }()
	if value, err := Call("getHealthTarget", "{}"); err != nil || value != `""` {
		t.Fatal("fresh installation unexpectedly has a target")
	}
	if _, err := Call("setHealthTarget", `{"input":"https://10.0.0.7#example.com"}`); err != nil {
		t.Fatal(err)
	}
	if value, err := Call("getHealthTarget", "{}"); err != nil || value != `"https://10.0.0.7:443/generate_204#example.com"` {
		t.Fatal("private target missing")
	}
	if value, err := Call("settings", "{}"); err != nil || strings.Contains(value, "10.0.0.7") {
		t.Fatal("target exposed as a portable setting")
	}
	if _, err := Call("setHealthTarget", `{"input":""}`); err != nil {
		t.Fatal(err)
	}
}

func TestMissingTargetKeepsController(t *testing.T) {
	x := testBridge(t)
	client := mihomo.NewUnix(filepath.Join(x.dir, "unused.sock"))
	defer client.CloseIdleConnections()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	x.client, x.cancel = client, cancel
	for _, state := range []string{"verifying", "target_missing", "on", "target_missing", "degraded"} {
		x.setVPN(state, "")
		if x.view().VPN != state || x.vpn != "on" || x.client != client || ctx.Err() != nil || x.pending != nil {
			t.Fatalf("plane %q changed the active control session", state)
		}
	}
	x.setVPN("rebuilding", "")
	if x.client != nil || ctx.Err() == nil || x.pending == nil {
		t.Fatal("rebuild retained the old controller")
	}
	x.setVPN("off", "")
}

func TestPendingControllerCancelledOnStop(t *testing.T) {
	x := testBridge(t)
	x.setVPN("connecting", "")
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Millisecond)
	defer cancel()
	if _, err := x.awaitController(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("did not wait for controller: %v", err)
	}
	old := x.pending
	x.setVPN("off", "")
	x.setVPN("connecting", "")
	select {
	case <-old.done:
	default:
		t.Fatal("waiters remained after stop")
	}
	if x.pending == old || old.client != nil {
		t.Fatal("superseded command moved into next startup")
	}
	x.setVPN("off", "")
}
