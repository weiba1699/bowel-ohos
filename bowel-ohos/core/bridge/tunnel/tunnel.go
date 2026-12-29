// Package tunnel runs mihomo as a library inside the iOS packet tunnel
// extension. It reads the config.yaml the app wrote into the App Group
// folder, points the core's TUN at the utun descriptor the system gave the
// extension and serves the controller on a unix socket in the same folder.
//
// It is a package of its own so the extension links mihomo and the app does
// not: gomobile builds one framework for each.
package tunnel

import (
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/chi"
	"github.com/metacubex/chi/render"
	"github.com/metacubex/http"
	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/geodata"
	"github.com/metacubex/mihomo/component/iface"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/dns"
	"github.com/metacubex/mihomo/hub"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/hub/route"
	"github.com/metacubex/mihomo/listener"
	LC "github.com/metacubex/mihomo/listener/config"
	mt "github.com/metacubex/mihomo/tunnel"
	health "github.com/oboo/bowel-health"
	"github.com/oboo/moho/internal/mihomo"
	"github.com/oboo/moho/mobile/bridge/internal/localapi"
	"gopkg.in/yaml.v3"
)

var (
	plane      health.Plane
	mu         sync.Mutex
	running    bool
	tunFDPath  string // published by this session only, under mu
	idleTrim   *time.Timer
	generation atomic.Uint64 // each controller captures its Start, even across a fast restart
)

// SocketName is the controller's socket, in the App Group folder.
const SocketName = "c.sock"

const tunFDFile = "tun.fd"

// Start blocks until the core is up, or returns why it could not start.
// memLimitMB bounds the Go heap softly; 0 leaves it alone.
func Start(dir string, fd int32, memLimitMB int32) error {
	mu.Lock()
	defer mu.Unlock()
	if running {
		return fmt.Errorf("already running")
	}
	if memLimitMB > 0 {
		debug.SetMemoryLimit(int64(memLimitMB) << 20)
	}
	debug.SetGCPercent(50)

	// A previous :vpn process may have died without Stop. A saved number
	// conveys no ownership and must never be used to close a descriptor.
	fdPath := filepath.Join(dir, tunFDFile)
	if err := os.Remove(fdPath); err != nil && !os.IsNotExist(err) {
		return err
	}
	raw, err := os.ReadFile(filepath.Join(dir, "config.yaml"))
	if err != nil {
		return err
	}
	var cfg map[string]any
	if err := yaml.Unmarshal(raw, &cfg); err != nil {
		return err
	}
	tun, _ := cfg["tun"].(map[string]any)
	if tun == nil {
		return fmt.Errorf("config has no tun section")
	}
	if fd > 2 {
		if err := localapi.Configure(dir, cfg); err != nil {
			return err
		}
	}
	tun["file-descriptor"] = int(fd)
	patched, err := yaml.Marshal(cfg)
	if err != nil {
		return err
	}

	C.SetHomeDir(dir)
	sock := filepath.Join(dir, SocketName)
	_ = os.Remove(sock)
	generation.Add(1) // hub.Parse starts the controller goroutines before it returns.
	if err := hub.Parse(patched, hub.WithExternalControllerUnix(sock)); err != nil {
		return err
	}
	if idleTrim != nil {
		idleTrim.Stop()
		idleTrim = nil
	}
	running = true
	if fd > 2 {
		// ReCreateTun records a failed listener in LastTunConf, but hub.Parse
		// still returns nil. Never publish a failed dup or report it ready.
		if active := listener.GetTunConf(); !active.Enable || active.FileDescriptor != int(fd) {
			stopLocked()
			return fmt.Errorf("TUN listener did not start for fd %d", fd)
		}
		tunFDPath = fdPath
		if err := os.WriteFile(fdPath, []byte(strconv.Itoa(int(fd))), 0o600); err != nil {
			stopLocked()
			return err
		}
		plane.Store(health.StartWithCoreProbe(dir, &mu, probeTunnel, func(ctx context.Context) bool {
			return coreAPIReachable(ctx, dir)
		}))
	}
	return nil
}

// PlaneCall is used only by the extension. It never starts the UI bridge.
func PlaneCall(method, payload string) string { return plane.Call(method, payload) }

func coreAPIReachable(ctx context.Context, dir string) bool {
	// HarmonyOS policy routing puts this process's unbound TCP back into the
	// TUN once the VPN is up, including dials to 127.0.0.1:19090. Probe the
	// private Unix socket first, the same channel the app controller prefers.
	unix := mihomo.NewUnix(filepath.Join(dir, SocketName))
	defer unix.CloseIdleConnections()
	if version, err := unix.Version(ctx); err == nil && version.Version != "" {
		return true
	}
	key, err := localapi.Secret(dir)
	if err != nil {
		return false
	}
	client := mihomo.NewTCP(localapi.Address, key)
	defer client.CloseIdleConnections()
	version, err := client.Version(ctx)
	return err == nil && version.Version != ""
}

func init() {
	route.Register(registerReload)
}

// v1.19.33 mounts /configs before adding external routes to the same auth
// group. Serve both PUT spellings here so Start, reload and Stop share mu.
func registerReload(r chi.Router) {
	gen := generation.Load()
	if gen == 0 { // A controller started outside this package keeps its own routes.
		return
	}
	put := func(w http.ResponseWriter, req *http.Request) {
		status, err := reloadConfig(req, gen)
		if err != nil {
			render.Status(req, status)
			render.JSON(w, req, route.HTTPError{Message: err.Error()})
			return
		}
		render.NoContent(w, req)
	}
	r.Put("/configs", put)
	r.Put("/configs/", put)
}

func reloadConfig(r *http.Request, gen uint64) (int, error) {
	// Don't hold up Stop on a stalled request body. Parsing itself temporarily
	// updates mihomo globals, so protect it together with ApplyConfig.
	var req struct{ Path, Payload string }
	if err := render.DecodeJSON(r.Body, &req); err != nil {
		return http.StatusBadRequest, route.ErrBadRequest
	}
	mu.Lock()
	defer mu.Unlock()
	if !running || gen != generation.Load() || r.Context().Err() != nil {
		return http.StatusServiceUnavailable, fmt.Errorf("tunnel session unavailable")
	}
	var cfg *config.Config
	var err error
	switch {
	case req.Payload != "":
		cfg, err = executor.ParseWithBytes([]byte(req.Payload))
	case req.Path == "":
		cfg, err = executor.Parse()
	case !filepath.IsAbs(req.Path):
		return http.StatusBadRequest, fmt.Errorf("path is not a absolute path")
	case !C.Path.IsSafePath(req.Path):
		return http.StatusBadRequest, C.Path.ErrNotSafePath(req.Path)
	default:
		cfg, err = executor.ParseWithPath(req.Path)
	}
	if err != nil {
		return http.StatusBadRequest, err
	}
	// Only Start owns a fresh dup. A config written before re-tunnel can
	// still name the previous session, and even a changed MTU with the same
	// number would make ReCreateTun close and then reopen that closed fd.
	// Retain the exact comparison snapshot (GetTunConf applies defaults).
	if current := listener.LastTunConf; current.Enable && current.FileDescriptor > 2 {
		cfg.General.Tun = current
		cfg.General.Interface = dialer.DefaultInterface.Load()
	}
	executor.ApplyConfig(cfg, r.URL.Query().Get("force") == "true")
	if p := plane.Load(); p != nil {
		p.Reload()
	}
	return http.StatusNoContent, nil
}

// Stop runs only in the process that started this tunnel. The UI can detach
// from its controller while the VPN is still serving traffic.
func Stop() {
	mu.Lock()
	defer mu.Unlock()
	stopLocked()
}

func stopLocked() {
	if !running {
		return
	}
	running = false
	plane.Stop()
	if tunFDPath != "" {
		_ = os.Remove(tunFDPath)
		tunFDPath = ""
	}
	mt.OnSuspend()
	// The OHOS build serializes controller listen/close, including fast restarts.
	route.ReCreateServer(&route.Config{})
	executor.Shutdown()
	// Shutdown closes the TUN but leaves LastTunConf enabled. Reusing the
	// same numeric fd would otherwise make ReCreateTun skip the next open.
	listener.ReCreateTun(LC.Tun{}, nil)
	listener.PatchInboundListeners(nil, nil, true) // probe, self and extra ports
	listener.ReCreateHTTP(0, nil)
	listener.ReCreateSocks(0, nil)
	listener.ReCreateMixed(0, nil)
	stopProviders(mt.Providers())
	stopProviders(mt.RuleProviders())
	// Replace the tables rather than mutating snapshots held by readers. A
	// TCP/UDP worker past the suspend check can still dereference DIRECT or
	// GLOBAL without a nil check. Neither fallback should dial after Stop.
	reject := adapter.NewProxy(outbound.NewReject())
	mt.UpdateProxies(map[string]C.Proxy{"DIRECT": reject, "GLOBAL": reject}, nil)
	mt.UpdateRules(nil, nil, nil)
	dns.ReCreateServer("", nil, nil)
	if r := resolver.DefaultResolver; r != nil {
		r.ClearCache()
		r.ResetConnection()
	}
	iface.FlushCache()

	// :vpn normally exits promptly. If the process survives, reclaim idle
	// memory after the same grace period as the app, keeping fast restarts warm.
	var timer *time.Timer
	timer = time.AfterFunc(3*time.Second, func() {
		mu.Lock()
		if idleTrim != timer || running {
			mu.Unlock()
			return
		}
		idleTrim = nil
		geodata.ClearGeoSiteCache()
		geodata.ClearGeoIPCache()
		mu.Unlock()
		FreeMemory()
	})
	idleTrim = timer
}

// The concrete providers own health checks, refresh timers and file watchers.
// Leave established connections and the persistent selection/fake-IP store alone.
func stopProviders[T any](providers map[string]T) {
	for _, p := range providers {
		if c, ok := any(p).(io.Closer); ok {
			_ = c.Close()
		}
	}
}

// FreeMemory returns what the Go runtime can give back to the system. The
// extension calls it when the system warns about memory.
func FreeMemory() { debug.FreeOSMemory() }

// GoStats describes the Go runtime's memory, as "heapInuse sys goroutines"
// in KiB, KiB and a count.
func GoStats() string {
	var m runtime.MemStats
	runtime.ReadMemStats(&m)
	return fmt.Sprintf("%d %d %d %d", m.HeapInuse>>10, m.Sys>>10, runtime.NumGoroutine(), time.Now().UnixMilli())
}
