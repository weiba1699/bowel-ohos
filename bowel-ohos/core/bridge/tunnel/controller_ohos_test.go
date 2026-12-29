//go:build ohos_controller_test

package tunnel

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/oboo/moho/internal/mihomo"
)

func TestTunFDFailedStart(t *testing.T) {
	saveStopState(t)
	defer C.SetHomeDir(C.Path.HomeDir())
	dir := t.TempDir()
	path := filepath.Join(dir, tunFDFile)
	defer Stop()
	for _, cfg := range []string{"tun: [", "tun: {enable: false}\nprofile: {store-selected: false}\nrules: [\"MATCH,REJECT\"]\n"} {
		if err := os.WriteFile(path, []byte("27"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "config.yaml"), []byte(cfg), 0600); err != nil {
			t.Fatal(err)
		}
		// The fixture never opens a TUN. A parsed but disabled listener is
		// also a failure for the extension's nonzero descriptor.
		if err := Start(dir, 31, 0); err == nil || running {
			t.Fatalf("published inactive listener: running=%v err=%v", running, err)
		}
		if _, err := os.Stat(path); !os.IsNotExist(err) || tunFDPath != "" {
			t.Fatalf("stale or failed fd was published: %v", err)
		}
	}
}

// Run with the OHOS build's private controller module. No real TUN, network
// profiles or preset ports. Alternate immediate stop and verified startup.
func TestControllerImmediateRestart(t *testing.T) {
	saveStopState(t)
	defer C.SetHomeDir(C.Path.HomeDir())
	dir := t.TempDir()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := l.Addr().String()
	l.Close()
	cfg := fmt.Sprintf("tun: {enable: false}\nprofile: {store-selected: false}\nexternal-controller: %s\nrules: [\"MATCH,REJECT\"]\n", addr)
	if err := os.WriteFile(filepath.Join(dir, "config.yaml"), []byte(cfg), 0600); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	for i := 0; i < 12; i++ {
		if err := Start(dir, 0, 0); err != nil {
			t.Fatalf("start %d: %v", i, err)
		}
		if idleTrim != nil {
			t.Fatal("old idle trim survived restart")
		}
		if i%2 == 1 {
			clients := []*mihomo.Client{mihomo.NewTCP(addr, ""), mihomo.NewUnix(filepath.Join(dir, SocketName))}
			for index, c := range clients {
				ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
				_, err := c.Version(ctx)
				cancel()
				c.CloseIdleConnections()
				if err != nil {
					t.Fatalf("controller %d in round %d: %v", index, i, err)
				}
			}
		}
		Stop()
		check, err := net.Listen("tcp", addr)
		if err != nil {
			t.Fatalf("controller still held port after stop %d: %v", i, err)
		}
		check.Close()
	}
}
